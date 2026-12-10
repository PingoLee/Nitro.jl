# ── Request accessors ───────────────────────────────────────────────────────────
# Per-request caches and the exported `get*` accessor surface.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

const REQUEST_JSON_CACHE_KEY = :__nitro_request_json
const REQUEST_FORM_CACHE_KEY = :__nitro_request_form
const REQUEST_INPUT_CACHE_KEY = :__nitro_request_input
const REQUEST_FILES_CACHE_KEY = :__nitro_request_files
const REQUEST_POST_CACHE_KEY = :__nitro_request_post
const REQUEST_CONTEXT_KEY = :__nitro_app_context

# One implementation, in `Types` (#38): it probes the raw `HTTP.RequestContext` instead
# of `req.context`, so a cache miss no longer allocates the metadata `Dict` just to look
# for a key that is not there. The body-parser caches below (`getjson`, `getform`, …)
# get that saving for free by sharing it.
using .Types: request_cache!

function merge_request_input!(merged::Dict{String,Any}, source)
    if source isa AbstractDict
        for (key, value) in pairs(source)
            merged[string(key)] = value
        end
    end
    return merged
end

# `getparams(req)` is `nothing` until the router populates it, and `merge_request_input!` above
# silently skips a non-`AbstractDict` source — so a merge performed before the router ran
# produces an input map with the path params missing, and caching that unconditionally hands
# every later reader the truncated version. A middleware calling the public `payload(req)`, or
# a guard reading `payload(req)["tenant"]`, was enough to do it.
#
# That fails *silently* with wrong data rather than loudly, which is the worse shape, so the
# cached merge is invalidated exactly once: if the value was built while path params were
# absent and they have since appeared, it is rebuilt and then pinned. `pathparams` solves the
# same transient-state problem by refusing to cache the `nothing` (see `src/types.jl`); this
# one cannot, because a route with *no* path parameters leaves `getparams(req) === nothing`
# permanently, and gating on that would disable this cache for every such route.
const REQUEST_INPUT_ROUTED_KEY = :__nitro_request_input_routed

function request_input(req::HTTP.Request) :: Dict{String,Any}
    ctx = getfield(req, :context)
    params = Types.pathparams(req)
    if haskey(ctx, REQUEST_INPUT_CACHE_KEY) &&
       (params === nothing || haskey(ctx, REQUEST_INPUT_ROUTED_KEY))
        return ctx[REQUEST_INPUT_CACHE_KEY] :: Dict{String,Any}
    end
    merged = Dict{String,Any}()
    merge_request_input!(merged, Types.queryvars(req))
    # Only the parsers the `Content-Type` admits (#553). Each accessor applies the same check to
    # the same header and answers `nothing` or an empty `Dict` when it fails, so skipping them
    # changes nothing in the merge -- it saves building, and caching, the empty answers.
    content_type = HTTP.header(req, "Content-Type", "")
    Util.BodyParsers.is_json_media_type(content_type) && merge_request_input!(merged, getjson(req))
    Util.BodyParsers.is_form_media_type(content_type) && merge_request_input!(merged, getform(req))
    Util.BodyParsers.is_multipart_form_media_type(content_type) &&
        merge_request_input!(merged, getpost(req))
    merge_request_input!(merged, params)
    ctx[REQUEST_INPUT_CACHE_KEY] = merged
    params === nothing || (ctx[REQUEST_INPUT_ROUTED_KEY] = true)
    return merged
end

"""
    getparams(req::HTTP.Request) -> Dict{String, String}

Returns the path parameters for the request, **percent-decoded exactly once**.

HTTP.jl's router hands over raw, still-encoded segments; the single decode happens in
`Types.pathparams`, which every path-parameter consumer goes through — this accessor, scalar
handler parameters, and the `Path{T}` extractor. They therefore all observe the same value.
Query parameters ([`getquery`](@ref)) are decoded once by `HTTP.queryparams` for the same
reason. See #70.

Returns the **same `Dict` for the lifetime of the request** — it is decoded once and cached
(#38), so the result is a live handle, not a snapshot. Mutating it *does* change what a later
call returns, and is visible to [`payload`](@ref) and to every parameter binding that has not
run yet. Treat it as read-only; pass values down a request through `req.context` instead. When
no value needed decoding it is the router's own map, the one in `req.context[:params]`, so a
mutation shows there too (#558).

This matches [`getjson`](@ref) and [`getform`](@ref), which have always been memoized this
way. It used to return a fresh `Dict` per call, which meant a handler with N path parameters
re-decoded the whole table N times.

A malformed escape (`/x/%ZZ`, a trailing `%`) or a sequence decoding to invalid UTF-8 raises
`ValidationError`, which the error handler reports as `400 Bad Request` — not a `500`.
"""
getparams(req::HTTP.Request) = Types.pathparams(req)

"""
    getquery(req::HTTP.Request) -> Dict{String, String}

Returns the query parameters for the request.

Parsed once per request and cached (#38), so this returns the **same `Dict`** on every call —
a live handle, not a snapshot. Treat it as read-only: a mutation is visible to
[`payload`](@ref) and to any query-parameter binding that has not run yet.
"""
getquery(req::HTTP.Request) = Types.queryvars(req)

"""
    getjson(req::HTTP.Request) -> Any

Returns the parsed JSON request body, or `nothing` when the body is empty or malformed —
including a body nested deeper than 512 arrays/objects, which is rejected before it is parsed
(#314) — or when the request's `Content-Type` is not JSON (`application/json` or
`application/*+json`; a missing header counts as not JSON). A cross-site page can send
`text/plain` or no type without a CORS preflight, so a body that does not declare itself JSON is
not read as JSON (#327) -- and so [`payload`](@ref) and `CSRFMiddleware`'s JSON token lookup,
which read through this accessor, do not see it either.

Parsed **once per request and cached**, so reading it twice is free and both reads return the
same object — a live handle, not a snapshot. This is the accessor handler code wants.

Contrast [`json(req)`](@ref), the body *parser*: it re-reads and re-parses the body on every
call, takes `kwargs`, has a typed `json(req, T)` form, and also works on an `HTTP.Response`.
The relationship mirrors `getparams(req)` (cached, decoded) versus `req.context[:params]` (raw).
"""
getjson(req::HTTP.Request) = request_cache!(req, REQUEST_JSON_CACHE_KEY) do
    Util.BodyParsers.is_json_media_type(HTTP.header(req, "Content-Type", "")) || return nothing
    Types.jsonbody(req)
end

"""
    getform(req::HTTP.Request) -> Dict{String, String}

Returns the parsed urlencoded form body, or an empty `Dict` when the body is empty, is not
form-encoded, or declares a `Content-Type` other than `application/x-www-form-urlencoded` (#345).
An untyped body is still read. A `multipart/form-data` body is **not** parsed here — use [`getpost`](@ref) and
[`getfiles`](@ref) for those.

Parsed **once per request and cached**, like [`getjson`](@ref). [`formdata(req)`](@ref) is the
uncached parser underneath it.
"""
getform(req::HTTP.Request) = request_cache!(req, REQUEST_FORM_CACHE_KEY) do
    Types.formbody(req)
    # Asserted, as `queryvars` is (#983): the cache returns `Any`, so `length(getform(req))` was
    # a dynamic call.
end :: Dict{String,String}

"""
    getfiles(req::HTTP.Request) -> Dict{String, Union{FormFile, Vector{FormFile}}}

Returns the **file parts** of a `multipart/form-data` body — Django's `request.FILES`. Text
fields are excluded; read those with [`getpost`](@ref).

Returns an empty `Dict` for a non-multipart or unparseable body. The body is parsed once per
request and shared with `getpost`, `payload` and the `Files`/`MultipartForm` extractors, so
reading any of them costs one parse (#539) -- and they share the parts' bytes, so treat a
`FormFile`'s `data` as read-only.

Note this is a *filtered view*: [`multipart(req)`](@ref) returns files and text fields
together, so it is not a drop-in substitute.
"""
getfiles(req::HTTP.Request) = request_cache!(req, REQUEST_FILES_CACHE_KEY) do
    parsed = Types.multipartbody(req)
    # Its own vectors, not the parse's (#539): the `Files`/`MultipartForm` extractors read that
    # parse too, so a `push!` here must not show up in a parameter bound after it.
    # A loop, not a filtered generator, and the result asserted (#983): a generator's filter does
    # not narrow the value in its mapped expression, so `setindex!` was a call on a `Union` with
    # `String` in it, and the cache returns `Any`. The JIT dispatched both at run time; a
    # `juliac --trim` image had compiled neither, and answered 500.
    files = Dict{String, Union{FormFile, Vector{FormFile}}}()
    for (k, v) in parsed
        if v isa FormFile
            files[k] = v
        elseif v isa Vector{FormFile}
            files[k] = copy(v)
        end
    end
    files
end :: Dict{String, Union{FormFile, Vector{FormFile}}}

"""
    getpost(req::HTTP.Request) -> Dict{String, Union{String, Vector{String}}}

Returns the **text fields** of a `multipart/form-data` body — Django's `request.POST`. File
parts are excluded; read those with [`getfiles`](@ref).

Returns an empty `Dict` for a non-multipart or unparseable body. The body is parsed once per
request and shared with `getfiles`, `payload` and the `Files`/`MultipartForm` extractors, so
reading any of them costs one parse (#539).

Note this is a *filtered view*: [`multipart(req)`](@ref) returns files and text fields
together, so it is not a drop-in substitute.
"""
getpost(req::HTTP.Request) = request_cache!(req, REQUEST_POST_CACHE_KEY) do
    parsed = Types.multipartbody(req)
    # Its own vectors, as in `getfiles` (#539): `payload` merges these values, and a `push!`
    # through either must not reach a `MultipartForm{T}` field bound after it. A loop and an
    # asserted result, as in `getfiles` (#983).
    post = Dict{String, Union{String, Vector{String}}}()
    for (k, v) in parsed
        if v isa String
            post[k] = v
        elseif v isa Vector{String}
            post[k] = copy(v)
        end
    end
    post
end :: Dict{String, Union{String, Vector{String}}}

# HTTP.jl v1 shipped `queryparams(::Request)` / `queryparams(::Response)`; v2 only provides
# the URIs `queryparams(::AbstractString)` / `(::URI)`. Re-add the message overloads (which
# Nitro re-exports) so existing call sites keep working. A `Response` resolves its query
# from the linked request, returning `nothing` when there is none.
HTTP.queryparams(req::HTTP.Request) = Types.queryvars(req)
function HTTP.queryparams(res::HTTP.Response)
    linked = res.request
    return linked === nothing ? nothing : Types.queryvars(linked)
end

"""
    getsession(req::HTTP.Request) -> Union{Dict{String,Any}, Nothing}

Returns the session dictionary from the request context, or `nothing` when the request has none.

The session is always a `Dict{String,Any}`: it is what `SessionMiddleware` stores, and
[`setsession!`](@ref) accepts nothing else (#1001). So a handler's `getsession(req)["cart"]` or
`length(getsession(req))` is a static call, which a `juliac --trim` image needs.
"""
function getsession(req::HTTP.Request)
    session = Base.get(req.context, :session, nothing)
    session isa Union{Dict{String,Any}, Nothing} && return session
    _foreign_context(:session, session)
end

# A value of another type under `:session`, `:ip` or `:peer_ip`: only a direct write to
# `req.context` can store one, since the setters take nothing else (#1001). Refused by its type's
# name, never with the value, which can be a session (#612).
@noinline function _foreign_context(key::Symbol, @nospecialize(value))
    throw(ArgumentError("Nitro: `req.context[:$key]` holds a value of type " *
                        "`$(nameof(typeof(value)))`; store it with `setsession!`/`setip!`, " *
                        "which take a `Dict{String,Any}` and an `IPv4`/`IPv6`"))
end

"""
    setsession!(req::HTTP.Request, val::Dict{String,Any})

Assigns the session dictionary to the request context. Any other value, a `Dict{String,Int}` or a
`Symbol`-keyed dictionary included, is a `MethodError`: build the session as
`Dict{String,Any}("user_id" => id)` (#1001).
"""
setsession!(req::HTTP.Request, val::Dict{String,Any}) = (req.context[:session] = val)

# `f(getsession(req), args...)`: the session at its concrete type, or `nothing`, so Nitro's own
# readers make a static call on it (docs/design/juliac-trim.md §3).
with_session(f::F, req::HTTP.Request, args::Vararg{Any,N}) where {F,N} = f(getsession(req), args...)

"""
    getuser(req::HTTP.Request) -> Any

Returns the authenticated user attached to the request context by an auth middleware, or
`nothing` when the request is unauthenticated.

**The type is deliberately open.** `BearerAuth`/`CookieAuthMiddleware` store whatever their
validator returned: `jwt_validator` without a `user_validator` stores the [`Principal`](@ref),
but with one it stores the *application's* user object and the `Principal` moves to
`req.context[:auth_claims]`. A custom validator may return any identity at all, with one
restriction: `nothing`, `missing`, a `Bool`, `""` and an empty dict are *not* identities. The
auth middleware answers those with a `401` and never stores them here. Guards
(`login_required`, `role_required`, …) do their own normalization; this accessor does not —
in particular the claim guards fall through to `req.context[:auth_claims]` when what is
stored here is not dict-like, so a struct user still authorizes on its verified claims.

`SessionMiddleware` populates the session, not the user — see [`getsession`](@ref).
"""
getuser(req::HTTP.Request) = Base.get(req.context, :user, nothing)

"""
    getprincipal(req::HTTP.Request) -> Union{Principal, Nothing}

Returns the verified token [`Principal`](@ref) that authenticated the request, or `nothing`.

Where [`getuser`](@ref) returns whatever the validator returned, this returns the token's own
`Principal`, in both flows. When a `user_validator` put the application's user object at
`req.context[:user]`, the token's `Principal` rides at `req.context[:auth_claims]` — and that slot
is read **first**, because the app's object may itself be a `Principal` (an enriched copy, say)
that was never verified against anything. Otherwise it is `req.context[:user]`, where
`jwt_validator` stores it when there is no `user_validator`. The auth middleware keeps the two
slots describing one authentication, so neither can be left over from another layer.

```julia
function import_batch(req)
    kid = getprincipal(req).kid   # the keyset-verified key id
    ...
end
```

`principal.kid` is set only when the token was verified against a [`JWTKeyset`](@ref Nitro.Auth.JWTKeyset)
— a `kid` header on a single-secret token is an unverified label and is never exposed — and
`principal.id` is the resolved identity. `nothing` means no token principal: an unauthenticated
request, a session-only one, or a custom validator that returned some other identity. Behind
[`kid_required`](@ref) the result is never `nothing`.
"""
function getprincipal(req::HTTP.Request)::Nullable{Principal}
    claims = Base.get(req.context, :auth_claims, nothing)
    claims isa Principal && return claims
    user = Base.get(req.context, :user, nothing)
    return user isa Principal ? user : nothing
end

"""
    getip(req::HTTP.Request) -> Union{IPv4, IPv6, Nothing}

Returns the caller's IP address from the request context, if present: an `IPv4` or an `IPv6`,
since that is all `serve` seeds and [`setip!`](@ref) accepts (#1001).

The address is **canonical**: a dual-stack listener that reports an IPv4 client as
`::ffff:203.0.113.7` is seeded as `203.0.113.7`, so one host has one spelling whether it arrived
directly or through a proxy (#66). Canonicalization happens where `serve` reads the socket, not in
middleware, so it applies with or without `ExtractIP` in the pipeline — and, for the same reason,
it is a guarantee about what *Nitro* seeds. A custom middleware calling `setip!` can write
any address it likes, including a non-canonical one.

If `serve` cannot read the socket peer at all, it seeds the unspecified address `0.0.0.0`
and logs once. That address is never a trusted proxy, so no forwarding header is believed for
such a request (#404).
"""
function getip(req::HTTP.Request)
    ip = _peek_ip(req)
    ip === nothing || return ip
    _refuse_foreign_address(req, :ip)
end

# `req.context[:ip]` as an address, or `nothing` (#1009): total, never throws, no `try`. A value of
# another type -- only a direct write to `req.context` can store one -- reads as `nothing`, the
# same as no address. The accessors add #1001's refusal on top; the readers that run after the
# response is built (the console access line, `AccessLog`'s capture) call this directly, so such a
# value neither escapes them as a throw nor reaches them as `Any`. With `_peek_peer_ip`, one place
# decides what counts as an address; the only other read of the keys is the accessors' refusal
# below, which runs once a peek has said `nothing`.
@inline function _peek_ip(req::HTTP.Request)::Union{IPv4, IPv6, Nothing}
    v = Base.get(req.context, :ip, nothing)
    v isa IPv4 && return v
    v isa IPv6 && return v
    return nothing
end

# `req.context[:peer_ip]` the same way. Absent, it falls back to `_peek_ip`, as `getpeerip` falls
# back to `getip`; present but foreign, it is `nothing`, not the client address.
@inline function _peek_peer_ip(req::HTTP.Request)::Union{IPv4, IPv6, Nothing}
    haskey(req.context, :peer_ip) || return _peek_ip(req)
    v = req.context[:peer_ip]
    v isa IPv4 && return v
    v isa IPv6 && return v
    return nothing
end

# The accessors' half: a peek that read `nothing` saw either no address or a foreign value, and
# only the second is refused. Out of line, so the accessors' fast path stays small.
@noinline function _refuse_foreign_address(req::HTTP.Request, key::Symbol)::Nothing
    v = Base.get(req.context, key, nothing)
    v === nothing && return nothing
    _foreign_context(key, v)
end

"""
    setip!(req::HTTP.Request, val::Union{IPv4, IPv6})

Assigns the caller's IP address to the request context. Any other value, a `String` included, is a
`MethodError`: parse it first, `setip!(req, parse(IPAddr, s))` with `using Sockets: IPAddr`
(#1001).
"""
setip!(req::HTTP.Request, val::Union{IPv4, IPv6}) = (req.context[:ip] = val)

"""
    getpeerip(req::HTTP.Request) -> Union{IPv4, IPv6, Nothing}

Returns the address of the socket that actually connected, as opposed to the client address
`getip` reports.

The two differ only when `ExtractIP` resolved the client from a forwarding header: the first
`ExtractIP` in the chain records the socket peer here before overwriting `getip(req)`, and a later
one never overwrites it (#330). Without `ExtractIP` in the pipeline the two are the same value,
because `serve` seeds the request context from the real TCP connection — in the same canonical
form `getip` documents, since the seed is where that form is decided.

Use it to tell a proxied request from a direct one when auditing — that distinction is what makes
an access log usable after an incident, since a forged forwarding header changes `getip` but can
never change the socket peer. Note that a custom middleware calling `setip!` directly, rather
than through `ExtractIP`, overwrites `getip` without recording a peer here.
"""
function getpeerip(req::HTTP.Request)
    haskey(req.context, :peer_ip) || return getip(req)
    peer = _peek_peer_ip(req)
    peer === nothing || return peer
    _refuse_foreign_address(req, :peer_ip)
end

"""
    route_missed(req::HTTP.Request) -> Bool

`true` when Nitro answered the request with "no route here": the router's 404 or 405, a static
mount's miss, the `404` for a path outside `serve(prefix = …)`, or the `400` for a request-target
no route could ever match (`//x`, dot segments). Meaningful once the response is known, so read it
in a post-response hook, such as `AccessLog`'s or `access_log_skip`'s `skip`:

```julia
AccessLog(sink; skip = (req, resp) -> route_missed(req))   # keep scanner probes out
```

It is `false` for everything else, **including** a request a guard or middleware refused on a
real route, and one refused before the router ran. Only a request the router looked up and found
nothing for is a miss, so an access log filtered on it never drops a denied login (#401). A route
that returns 404 itself is not a miss either.

The miss belongs to the method and target that missed. A middleware that gets a 404, rewrites
`req.target` (a trailing-slash or locale fallback) and is then served by a route reads as
**not** missed.
"""
function route_missed(req::HTTP.Request)::Bool
    # `isa` first: the key holds the `(method, target)` tuple Nitro writes, and the comparison is
    # then static (`req.context` is a `Dict{Symbol,Any}`; docs/design/juliac-trim.md §3). Nothing
    # else could equal that tuple, so the answer is the same.
    miss = Base.get(req.context, Types.ROUTE_MISS_KEY, nothing)
    return miss isa Tuple{String,String} && miss == (req.method, req.target)
end

# Set at each place Nitro answers "no route" (see `Types.ROUTE_MISS_KEY`). It records WHICH request
# shape missed rather than a bare `true`, so a re-dispatch to a target a route then serves is not
# left reading as a miss -- without clearing anything on the matched path, which every request
# takes. Only a miss allocates the tuple.
_mark_route_miss!(req::HTTP.Request) =
    (req.context[Types.ROUTE_MISS_KEY] = (req.method, req.target); nothing)

"""
    getcontext(req::HTTP.Request) -> Union{Any, Nothing}

Returns the application context payload for the request — the object passed to
`serve(context = ...)` — or `nothing` when no context was configured.

This is the request-side counterpart to declaring a `Context{T}` handler parameter:
it lets handlers and the business logic they call reach the typed application config
from `req` alone, without threading a `Context` argument through every signature.

```julia
serve(context = AppConfig(...))

function handler(req)
    cfg = getcontext(req)        # ::AppConfig (untyped at the call site)
    cfg.host
end
```

Use [`getcontext(req, T)`](@ref) when you want the value statically typed as `T`.

!!! warning "Prefer the typed form on the request path"
    The server's app context is stored as `Ref{Any}` and can be reassigned after route
    registration by `serve(context = ...)`, so its payload type is genuinely unknown
    when a route is registered and this accessor can only return `Any`. Every field
    access on the result is therefore a dynamic `getfield`, once per request — the one
    remaining `Any` on the parameter-binding path after #37.

    `internalrequest(context = ...)` no longer reassigns that `Ref` — it stamps the
    override onto the request instead, because writing the process-shared cell raced
    the multithreaded `serve` pipeline (#31). It is not a source of type instability
    here either way: the carrier is `Ref{Any}` regardless of who set it.

    In a handler or middleware that runs per request, reach for
    `getcontext(req, AppConfig)` instead: the `::T` assertion is a function barrier,
    so everything downstream of it infers concretely (nitro-core §7). Keep this
    untyped form for scripts, tests, and one-off inspection. Making the type static
    rather than asserted means parameterizing the context carrier itself, which is
    [#31](https://github.com/PingoLee/Nitro.jl/issues/31).
"""
function getcontext(req::HTTP.Request)
    ctx = request_app_context(req)
    return ctx isa Context ? ctx.payload : nothing
end

# The app-context CARRIER for this request — the `Context{T}` wrapper itself, not its
# payload — or `missing` when none was configured.
#
# `missing` rather than `nothing` on purpose: this is the request-side replacement for
# reading `App.app_context[]`, whose empty value is `Ref{Any}(missing)`
# (src/context.jl). Keeping the sentinel identical is what lets the parameter-binding
# strategies and `extract` switch over without touching their own emptiness tests.
#
# THIS IS THE SINGLE SOURCE OF TRUTH for which app context a request sees (#31). Nothing
# downstream of the pipeline's outermost layer may read `ctx.app_context[]` again: that cell
# is process-shared, `serve()` dispatches on `Threads.@spawn` (nitro-core §2), and
# `internalrequest(context = ...)` used to swap it mid-flight — so a concurrent request got
# stamped with another caller's tenant config. Read the request instead; it cannot race.
request_app_context(req::HTTP.Request) = Base.get(req.context, REQUEST_CONTEXT_KEY, missing)

"""
    getcontext(req::HTTP.Request, ::Type{T}) -> T

Returns the application context payload typed as `T`, so field access is statically
typed (`getcontext(req, AppConfig).host`). Throws an `ArgumentError` when no context
was configured, and a `TypeError` when the payload is not a `T`.

**This is the form to use on the request path.** The `::T` assertion is a function
barrier: it converts the single `Any` the context carrier forces (see
[`getcontext(req)`](@ref)) into a concrete type, so the handler body and everything it
calls infer normally instead of dispatching dynamically on every field access.

```julia
function handler(req)
    cfg = getcontext(req, AppConfig)   # ::AppConfig, statically
    cfg.host                           # concrete getfield, not a dynamic lookup
end
```
"""
function getcontext(req::HTTP.Request, ::Type{T}) where {T}
    ctx = request_app_context(req)
    ctx isa Context || throw(ArgumentError(
        "No application context on request; pass `context = ...` to `serve()`."))
    return ctx.payload::T
end

"""
    payload(req::HTTP.Request) -> Dict{String, Any}

Returns a merged dictionary containing the JSON body, form data, multipart text
fields, and query parameters from the incoming request.

Only the body parser the request's `Content-Type` admits is read (#553): [`getjson`](@ref) for
JSON, [`getform`](@ref) for a urlencoded or untyped body, [`getpost`](@ref) for
`multipart/form-data`. The others would answer `nothing` or an empty `Dict` for that type.
"""
function payload(req::HTTP.Request)::Dict{String, Any}
    return request_input(req)
end

# ── Cooperative cancellation (#466, #661, #662) ─────────────────────────────────────────────────

const REQUEST_CANCEL_STATE_KEY = :__nitro_request_cancel_state

# How often `cancel_reason(req)` may ask the kernel whether the client is still there. Between two
# probes a check is a lookup in `req.context`, a clock read and a few atomic loads, so a handler can
# poll it in a hot loop.
# 10 ms is well under any client's patience and well over a `recv` syscall's cost.
const CANCEL_PROBE_INTERVAL_NS = UInt64(10_000_000)

# Per request. Created on the first `cancel_reason`/`cancel_requested`/`cancel_token` call, or by
# `stream_handler` before the body read when `serve(handler_timeout = …)` is set (#661), and never
# otherwise: a handler that never asks, on a server without a deadline, pays nothing.
#
# Every field is atomic or `const`. Reaching the state through `req` means a lookup in
# `req.context`, an unsynchronized `Dict`: hence "call `cancel_reason(req)` from the handler's
# task". Holding the state itself (`cancel_token(req)`, #662) needs no such lookup, so any task
# may read it.
# Nitro's own HTTP/1.1 loop (#1021 step 3): what a request's token probes (the connection's socket),
# and whether the request has been answered. One per request, written once under `_H1_CONN_KEY`.
# The loop sets `ended` once the response is written, on every path (`_h1_handle`), so a token
# made before that and one made after both read `:completed` without a second write to
# `req.context`: an operation that showed in the loop's 8,1 c=500 throughput (step 3's cost).
#
# `conn` is the connection itself, for a WebSocket upgrade, which takes it (#1021 step 5:
# `_ws_transport`, `_ws_commit!`, `_ws_buffered!`). Typed abstractly because `H1Conn` is defined
# after this file; its one reader asserts it back to `H1Conn`. The probe reads `tcp`, concrete, so
# the token's path never touches `conn`.
mutable struct _H1Peer
    const conn    :: Types.AbstractH1Conn
    const tcp     :: Reseau.TCP.Conn
    @atomic ended :: Bool
end
_H1Peer(conn::Types.AbstractH1Conn, tcp::Reseau.TCP.Conn) = _H1Peer(conn, tcp, false)

"""
    Nitro.CancelToken

What [`cancel_token`](@ref) returns: a request's cancellation token. Public so a signature can name
it (`parent::Union{Nothing, Nitro.CancelToken}`), not exported, and opaque: `cancel_requested` and
`cancel_reason` are its whole interface, and its fields are not API.

It shows as its state alone, `CancelToken(reason = :none, deadline = :armed, ended = false)`. It
never prints the request it belongs to, whose headers can carry a cookie or a bearer token.
"""
mutable struct CancelToken
    # The first cause, or `:none`. Written only by `_settle_cancel!`, a CAS: first cause wins.
    @atomic reason        :: Symbol
    @atomic next_probe_ns :: UInt64
    # The handler's deadline as a `time_ns()` value, `0` for none (#661). Written when the state is
    # created and once more, to `0`, when the handler returns (`_disarm_deadline!`): the deadline
    # bounds the handler, not what outlives it (a streamed body's producer, a spawned task).
    @atomic deadline_ns   :: UInt64
    # Set by `internalrequest` once its pipeline has returned: the end of a request with no stream.
    # A request `serve` serves ends at its stream's `write_closed`, which HTTP sets when the response
    # is written (`_ended`), so that path writes nothing here. Nitro's own HTTP/1.1 loop (#1021) has
    # no stream: its end is its `_H1Peer`'s `ended`, which the loop sets once the response is written.
    @atomic ended         :: Bool
    # The signal of the server run that is handling this request (`RequestScope`), captured when
    # the state is created: the run's signal, not whatever scope a later call happens to run in.
    const shutting_down   :: Constants.ShutdownSignal
    # What the disconnect probe asks (#466): the request's `HTTP.Stream` under `serve`, the
    # request's `_H1Peer` (the connection's Reseau socket and the request's end) under Nitro's own
    # HTTP/1.1 loop (#1021 step 3, which holds no stream; `_peer_gone` has a method for each), and
    # `nothing` for a request with no socket of its own (`internalrequest`). A small union of
    # concrete types; the `HTTP.Stream` member goes when `serve` switches to the new loop (#1021
    # step 9).
    const peer            :: Union{Nothing, HTTP.Stream, _H1Peer}
end

CancelToken(shutting_down::Constants.ShutdownSignal, peer::Union{Nothing, HTTP.Stream, _H1Peer},
             deadline_ns::UInt64 = zero(UInt64)) =
    CancelToken(:none, zero(UInt64), deadline_ns, false, shutting_down, peer)

# The state, never the request: the default `show` walks `peer.message`, whose headers carry the
# client's cookies and `Authorization` (the same rule as `App`'s and the server handle's `show`). A
# read with no side effect: the settled reason, not a check that could settle one.
function Base.show(io::IO, token::CancelToken)
    deadline = (@atomic token.deadline_ns) == 0 ? :none : :armed
    print(io, "CancelToken(reason = ", repr(@atomic token.reason), ", deadline = ", repr(deadline),
          ", ended = ", _ended(token), ")")
    return nothing
end
Base.show(io::IO, ::MIME"text/plain", token::CancelToken) = show(io, token)

# Not `request_cache!`: `internalrequest` clears a finished run's state from a reused request by
# storing `nothing` under the key (`RequestContext` has no `delete!`), and anything but a state
# there means "none yet".
#
# The peer is the request's `HTTP.Stream` under `serve`, or its `_H1Peer` under Nitro's own HTTP/1.1
# loop (#1021 step 3), which writes it under `_H1_CONN_KEY` on every request: one `Dict` write, as
# `serve`'s `:stream` is. A request the loop has already answered has `ended` set in that peer, so
# its token is born `:completed` (`_ended`), with nothing written here to say so.
function _cancel_state(req::HTTP.Request)::CancelToken
    ctx = req.context
    existing = Base.get(ctx, REQUEST_CANCEL_STATE_KEY, nothing)
    existing isa CancelToken && return existing
    state = CancelToken(Constants.REQUEST_SCOPE[].shutting_down, _request_peer(ctx))
    ctx[REQUEST_CANCEL_STATE_KEY] = state
    return state
end

# `req.context` key under which Nitro's own HTTP/1.1 loop (#1021 step 3) hands the request its
# `_H1Peer`: the connection's Reseau socket, for the disconnect probe behind a lazily created token,
# the request's end, so a token created after the response reads `:completed`, as one under
# `serve` does from its stream's `write_closed`, and the connection a WebSocket upgrade takes
# (#1021 step 5). Internal.
const _H1_CONN_KEY = :__nitro_h1_conn

function _request_peer(ctx)::Union{Nothing, HTTP.Stream, _H1Peer}
    stream = Base.get(ctx, :stream, nothing)
    stream isa HTTP.Stream && return stream
    peer = Base.get(ctx, _H1_CONN_KEY, nothing)
    peer isa _H1Peer && return peer
    return nothing
end

# First cause wins, as for a worker run: a client that left before the deploy stays
# `:client_disconnected`.
function _settle_cancel!(state::CancelToken, reason::Symbol)::Symbol
    @atomicreplace state.reason :none => reason
    return @atomic state.reason
end

# Whether the request is over: its response written (served), or its pipeline returned
# (`internalrequest`).
#
# A WebSocket is NOT over at its `101`: HTTP.jl closes the stream's write side before it calls the
# handler (`WebSockets.upgrade`), and the handler then runs for the socket's whole life. Reading
# `write_closed` alone made every WebSocket handler "ended" from its first frame: blind to
# `:shutdown`, and its token `:completed` while it ran. A WebSocket request ends when
# `_upgrade_websocket!` returns, which sets `ended`.
function _ended(state::CancelToken)::Bool
    (@atomic state.ended) && return true
    stream = state.peer
    # Nitro's own loop: the request's end is its peer's.
    stream isa _H1Peer && return @atomic :acquire stream.ended
    # No socket: `ended` above is the whole answer.
    stream isa HTTP.Stream || return false
    (@atomic :acquire stream.write_closed) || return false
    return !_upgraded(stream)
end

# Whether the stream was handed to a WebSocket. Read only once `write_closed` has been observed
# with acquire: HTTP.jl assigns `stream.response` before its release store of `write_closed`, and
# does not assign it again, so the read is ordered and cannot race. Both orderings this and `_ended`
# rest on are pinned in test/http_internals_contract_tests.jl, so an HTTP bump that moves them fails
# there.
_upgraded(stream::HTTP.Stream)::Bool = (resp = stream.response; resp !== nothing && resp.status == 101)

# A request whose stream became a WebSocket (#661): its handler is the socket's loop, which
# `handler_timeout` does not bound. Go's `http.TimeoutHandler` likewise refuses to be hijacked.
function _websocket(state::CancelToken)::Bool
    stream = state.peer
    # Nitro's own loop: an upgrade disarms the deadline itself (`_ws_disarm_deadline!`), so this
    # reads only `serve`'s stream.
    return stream isa HTTP.Stream && (@atomic :acquire stream.write_closed) && _upgraded(stream)
end

# `internalrequest`'s end of the request (#662), for a token a task still holds.
_mark_ended!(state::CancelToken) = (@atomic state.ended = true; nothing)

# The handler has returned (#661): no `:timeout` from here on. Returns the deadline it disarmed,
# `0` if there was none, so the caller can tell a late return.
_disarm_deadline!(state::CancelToken)::UInt64 = @atomicswap state.deadline_ns = zero(UInt64)

# The request's own view: its causes, never `:completed`. `cancel_reason(req)` reads it, and so does
# a Workers run linked with `submit_task(…; parent = cancel_token(req))`.
#
# Once the request has ended nothing new settles, so a cause is reported only if it came before
# the response, which is what makes the token's `:completed` exact. The end gate re-reads the
# reason rather than answering `:none`: a cause the handler settled between this call's first load
# and the end is ordered before the stream's `write_closed` release, so the acquire in `_ended`
# makes it visible here, and a token never reads `:completed` and then a cause. One window is left:
# a check that passed the gate just before the end can settle `:shutdown` just after it.
#
# In order: the run's shutdown, the deadline, then the throttled probe, which shares the deadline's
# clock read. "First cause wins" is the first cause a CHECK observes, in that order: nothing
# watches between checks.
function _request_reason(state::CancelToken)::Symbol
    reason = @atomic state.reason
    reason === :none || return reason
    _ended(state) && return @atomic state.reason
    Constants.shutdown_started(state.shutting_down) && return _settle_cancel!(state, :shutdown)
    deadline = @atomic state.deadline_ns
    peer = state.peer
    deadline == zero(UInt64) && peer === nothing && return :none
    now = time_ns()
    if deadline != zero(UInt64) && now >= deadline && !_websocket(state)
        return _settle_cancel!(state, :timeout)
    end
    peer === nothing && return :none
    # A CAS claims the interval, so several tasks polling one token (the handler, the tasks it
    # spawned, a linked run) make one probe per interval between them, not one each.
    armed = @atomic state.next_probe_ns
    now < armed && return :none
    (@atomicreplace state.next_probe_ns armed => now + CANCEL_PROBE_INTERVAL_NS).success || return :none
    _peer_gone(peer) && return _settle_cancel!(state, :client_disconnected)
    return :none
end

"""
    cancel_reason(req::HTTP.Request) -> Symbol

Why the server would like this request's handler to stop, or `:none`:

| Reason | What happened |
|---|---|
| `:client_disconnected` | The client closed or reset the connection; nobody will read the response |
| `:shutdown` | `terminate` has begun: the server is draining, and will force-close what is left after `shutdown_timeout` |
| `:timeout` | The handler ran past `serve(handler_timeout = …)`, counted from the end of the request head |

Nitro cannot stop a handler: Julia tasks cannot be killed, and throwing into a running one is
unsafe (#127). This is the cooperative alternative. A handler that runs long checks it, and
stops on its own:

```julia
function export_report(req)
    rows = Row[]
    for page in 1:npages
        if cancel_requested(req)
            # A deploy, or the deadline: the client is still there, so tell it to retry.
            cancel_reason(req) in (:shutdown, :timeout) && return Res.status(503)
            # The client left: nobody reads this status, but the access log records it.
            return Res.status(499)
        end
        append!(rows, fetch_page(page))
    end
    return Res.json(rows)
end
```

**The first cause a check observes wins**, and a reason never resets. Nothing watches between
checks: one check looks at the shutdown, then the deadline, then the client, so a client that left
before the deadline but was never checked in between reads `:timeout`.

**Cheap enough to poll in a loop.** Whether the client is still there is asked of the kernel
(a non-blocking peek at the socket) at most once every 10 ms. Between probes, a check is a lookup
in `req.context`, a clock read and a few atomic loads, and allocates nothing. Nothing runs for a
handler that never asks, and the deadline adds no timer: a check compares the clock with it.

**What it cannot see:**
- A client that half-closes its side (`shutdown(SHUT_WR)`) after sending reads as disconnected.
  Go's `net/http` treats it the same way.
- A pipelined next request on the same connection, already sent, hides a later disconnect.
- A connection that died without a FIN or a reset (a cable pulled) looks alive until the kernel
  gives up on it.
- `internalrequest` has no connection and no deadline, so only `:shutdown` can fire.
- A WebSocket handler, once its `101` is sent, sees `:shutdown` only: the socket is the handler's
  own to read, so the probe leaves it alone, and the deadline does not bound a socket's loop. The
  handler learns the client left when a read or a write on the socket fails.

**Once the response is written, nothing new is reported:** the connection may already be carrying
the next request, and the handler is done. A cause that came before the response still reads.
The request's own view never says that the request completed; a task that needs to know holds
[`cancel_token(req)`](@ref cancel_token), whose reason turns `:completed`.

**Call it from the handler's own task.** Every check reads `req.context`, as the other
per-request accessors do, and `req.context` is not safe to read while another task writes to it:
another accessor's first call, or `setsession!`, does. A task you spawn takes
[`cancel_token(req)`](@ref cancel_token) instead.

The same function answers for a background job: `cancel_reason(task_info::TaskInfo)` reports
why a worker run was asked to stop. See `Nitro.Workers.cancel_reason`.
"""
cancel_reason(req::HTTP.Request)::Symbol = _request_reason(_cancel_state(req))

"""
    cancel_requested(req::HTTP.Request) -> Bool

`true` once the client has disconnected, the server has begun shutting down, or the handler's
deadline has passed: exactly `cancel_reason(req) !== :none`. See `cancel_reason(req)` for what
each cause means, what the check costs, and what it cannot see.
"""
cancel_requested(req::HTTP.Request)::Bool = cancel_reason(req) !== :none

"""
    cancel_token(req::HTTP.Request) -> Nitro.CancelToken

The request's cancellation token, a [`Nitro.CancelToken`](@ref Nitro.Core.CancelToken), for a
task the handler spawns or a background job it submits. Read it with the same two functions,
`cancel_requested(token)` and `cancel_reason(token)`. The token is opaque: those two functions are
its whole interface.

```julia
function search(req)
    token = cancel_token(req)
    shards = [Threads.@spawn search_shard(s, token) for s in SHARDS]
    return Res.json(reduce(vcat, fetch.(shards)))
end

function search_shard(shard, token)
    hits = Hit[]
    for page in pages(shard)
        cancel_requested(token) && break      # the client left, a deploy, or the deadline
        append!(hits, page)
    end
    return hits
end
```

**Any task may hold it.** `cancel_reason(req)` reads `req.context`, which only the handler's own
task may touch. The token is a value of its own, every field atomic or constant, so a spawned task
polls it while the handler goes on using the request.

**It reports the request's causes, then `:completed`.** It reads what `cancel_reason(req)` reads
(`:client_disconnected`, `:shutdown`, `:timeout`) and, once the response has been written with
none of them, `:completed`: nobody waits for this work any more. A cause that came first keeps
reading. `cancel_reason(req)` itself never says `:completed`. Go cancels a request's context when
the handler returns, and that is Go's best-known footgun: work meant to outlive the request must
remember not to take that context (`context.WithoutCancel` exists for it). ASP.NET Core's
`RequestAborted` fires on a disconnect only. Nitro keeps the handler's own view to the causes and
puts the completion signal on the token, which only code that asked for it holds.

**A Workers run can be linked to it.** `submit_task(…; parent = cancel_token(req))` and
`submit_queued_task(…; parent = cancel_token(req))` cancel the run with the request's cause
(`:client_disconnected`, `:timeout`, `:shutdown`), never with `:completed`: a job submitted by a
handler that then returns keeps running. A queued item whose request settled a cause while it
waited in the buffer is recorded `CANCELLED` without starting. See
[`Nitro.Workers.submit_task`](@ref) and [`Nitro.Workers.submit_queued_task`](@ref).

Creating the token costs what the first `cancel_reason(req)` call costs; a request whose handler
never asks for one pays nothing.
"""
cancel_token(req::HTTP.Request)::CancelToken = _cancel_state(req)

"""
    cancel_reason(token) -> Symbol

Why the request behind `token`, from [`cancel_token`](@ref), would like its work to stop: one of
`cancel_reason(req)`'s causes, `:completed` once the response was written with none of them, or
`:none`. Safe to call from any task.
"""
function cancel_reason(token::CancelToken)::Symbol
    reason = _request_reason(token)
    reason === :none || return reason
    return _ended(token) ? :completed : :none
end

"""
    cancel_requested(token) -> Bool

Exactly `cancel_reason(token) !== :none`, for a token from [`cancel_token`](@ref). Safe to call
from any task.
"""
cancel_requested(token::CancelToken)::Bool = cancel_reason(token) !== :none
