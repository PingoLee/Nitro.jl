# ── Request accessors ───────────────────────────────────────────────────────────
# Per-request caches and the exported `get*` accessor surface.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

# Every accessor below reads or writes a field of the request's `RequestState` (#1049 step 5a;
# src/requeststate.jl), where it used to read a key of HTTP.jl's request context.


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
function request_input(req::Request) :: Dict{String,Any}
    st = _state(req)
    params = Types.pathparams(req)
    cached = st.input
    if cached !== nothing && (params === nothing || st.input_routed)
        return cached
    end
    merged = Dict{String,Any}()
    merge_request_input!(merged, Types.queryvars(req))
    # Only the parsers the `Content-Type` admits (#553). Each accessor applies the same check to
    # the same header and answers `nothing` or an empty `Dict` when it fails, so skipping them
    # changes nothing in the merge -- it saves building, and caching, the empty answers.
    content_type = Messages.header(req, "Content-Type", "")
    # A route that streams its body takes `multipart/form-data` (#1026). The client chose the type, so
    # another one is its 415, not the 500 the parsers below would throw.
    if Constants.body_mode(req) != Constants.BODY_ORDINARY &&
       (Util.BodyParsers.is_json_media_type(content_type) || Util.BodyParsers.is_form_media_type(content_type))
        throw(UnsupportedMediaTypeError("this route streams its body (`stream_body = true`), which must be multipart/form-data"))
    end
    Util.BodyParsers.is_json_media_type(content_type) && merge_request_input!(merged, getjson(req))
    Util.BodyParsers.is_form_media_type(content_type) && merge_request_input!(merged, getform(req))
    Util.BodyParsers.is_multipart_form_media_type(content_type) &&
        merge_request_input!(merged, getpost(req))
    merge_request_input!(merged, params)
    st.input = merged
    params === nothing || (st.input_routed = true)
    return merged
end

"""
    getparams(req::Request) -> Dict{String, String}

Returns the path parameters for the request, **percent-decoded exactly once**.

HTTP.jl's router hands over raw, still-encoded segments; the single decode happens in
`Types.pathparams`, which every path-parameter consumer goes through — this accessor, scalar
handler parameters, and the `Path{T}` extractor. They therefore all observe the same value.
Query parameters ([`getquery`](@ref)) are decoded once by `URIs.queryparams` for the same
reason. See #70.

Returns the **same `Dict` for the lifetime of the request** — it is decoded once and cached
(#38), so the result is a live handle, not a snapshot. Mutating it *does* change what a later
call returns, and is visible to [`payload`](@ref) and to every parameter binding that has not
run yet. Treat it as read-only; pass values down a request through
[`Nitro.extensions`](@ref Nitro.Core.Types.extensions) instead. When no value needed decoding it
is the router's own map, so a mutation shows there too (#558).

This matches [`getjson`](@ref) and [`getform`](@ref), which have always been memoized this
way. It used to return a fresh `Dict` per call, which meant a handler with N path parameters
re-decoded the whole table N times.

A malformed escape (`/x/%ZZ`, a trailing `%`) or a sequence decoding to invalid UTF-8 raises
`ValidationError`, which the error handler reports as `400 Bad Request` — not a `500`.
"""
getparams(req::Request) = Types.pathparams(req)

"""
    getquery(req::Request) -> Dict{String, String}

Returns the query parameters for the request.

Parsed once per request and cached (#38), so this returns the **same `Dict`** on every call —
a live handle, not a snapshot. Treat it as read-only: a mutation is visible to
[`payload`](@ref) and to any query-parameter binding that has not run yet.
"""
getquery(req::Request) = Types.queryvars(req)

"""
    getjson(req::Request) -> Any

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
call, takes `kwargs`, has a typed `json(req, T)` form, and also works on a `Response`.
"""
function getjson(req::Request)
    st = _state(req)
    st.json_cached && return st.json
    value = Util.BodyParsers.is_json_media_type(Messages.header(req, "Content-Type", "")) ?
            Types.jsonbody(req) : nothing
    st.json = value
    st.json_cached = true
    return value
end

"""
    getform(req::Request) -> Dict{String, String}

Returns the parsed urlencoded form body, or an empty `Dict` when the body is empty, is not
form-encoded, or declares a `Content-Type` other than `application/x-www-form-urlencoded` (#345).
An untyped body is still read. A `multipart/form-data` body is **not** parsed here — use [`getpost`](@ref) and
[`getfiles`](@ref) for those.

Parsed **once per request and cached**, like [`getjson`](@ref). [`formdata(req)`](@ref) is the
uncached parser underneath it.
"""
function getform(req::Request)::Dict{String,String}
    st = _state(req)
    cached = st.form
    cached === nothing || return cached
    form = Types.formbody(req)
    st.form = form
    return form
end

"""
    getfiles(req::Request) -> Dict{String, Union{FormFile, Vector{FormFile}}}

Returns the **file parts** of a `multipart/form-data` body — Django's `request.FILES`. Text
fields are excluded; read those with [`getpost`](@ref).

Returns an empty `Dict` for a non-multipart or unparseable body. The body is parsed once per
request and shared with `getpost`, `payload` and the `Files`/`MultipartForm` extractors, so
reading any of them costs one parse (#539) -- and they share the files, so treat a `FormFile`'s
`data` as read-only, and a file that one of them has `mv`d as moved for all.

Note this is a *filtered view*: [`multipart(req)`](@ref) returns files and text fields
together, so it is not a drop-in substitute.
"""
function getfiles(req::Request)::Dict{String, Union{FormFile, Vector{FormFile}}}
    st = _state(req)
    cached = st.files
    cached === nothing || return cached
    parsed = Types.multipartbody(req)
    # Its own vectors, not the parse's (#539): the `Files`/`MultipartForm` extractors read that
    # parse too, so a `push!` here must not show up in a parameter bound after it.
    # A loop, not a filtered generator (#983): a generator's filter does not narrow the value in
    # its mapped expression, so `setindex!` was a call on a `Union` with `String` in it. The JIT
    # dispatched it at run time; a `juliac --trim` image had not compiled it, and answered 500.
    files = Dict{String, Union{FormFile, Vector{FormFile}}}()
    for (k, v) in parsed
        if v isa FormFile
            files[k] = v
        elseif v isa Vector{FormFile}
            files[k] = copy(v)
        end
    end
    st.files = files
    return files
end

"""
    getpost(req::Request) -> Dict{String, Union{String, Vector{String}}}

Returns the **text fields** of a `multipart/form-data` body — Django's `request.POST`. File
parts are excluded; read those with [`getfiles`](@ref).

Returns an empty `Dict` for a non-multipart or unparseable body. The body is parsed once per
request and shared with `getfiles`, `payload` and the `Files`/`MultipartForm` extractors, so
reading any of them costs one parse (#539).

Note this is a *filtered view*: [`multipart(req)`](@ref) returns files and text fields
together, so it is not a drop-in substitute.
"""
function getpost(req::Request)::Dict{String, Union{String, Vector{String}}}
    st = _state(req)
    cached = st.post
    cached === nothing || return cached
    parsed = Types.multipartbody(req)
    # Its own vectors, as in `getfiles` (#539): `payload` merges these values, and a `push!`
    # through either must not reach a `MultipartForm{T}` field bound after it. A loop, as in
    # `getfiles` (#983).
    post = Dict{String, Union{String, Vector{String}}}()
    for (k, v) in parsed
        if v isa String
            post[k] = v
        elseif v isa Vector{String}
            post[k] = copy(v)
        end
    end
    st.post = post
    return post
end

# `queryparams(::Request)`, beside URIs.jl's `queryparams(::AbstractString)` / `(::URI)`: a
# request's query as a `Dict`, the per-request cache `getquery` reads. (HTTP.jl's `Response` linked
# the request that produced it, so a `queryparams(::Response)` read that request's query; Nitro's
# `Response` carries no request, since #1049 step 5b, and has no such method.)
URIs.queryparams(req::Request) = Types.queryvars(req)

"""
    getsession(req::Request) -> Union{Dict{String,Any}, Nothing}

Returns the session dictionary of the request, or `nothing` when the request has none.

The session is always a `Dict{String,Any}`: it is what `SessionMiddleware` stores, and
[`setsession!`](@ref) accepts nothing else (#1001). So a handler's `getsession(req)["cart"]` or
`length(getsession(req))` is a static call, which a `juliac --trim` image needs.
"""
getsession(req::Request)::Union{Dict{String,Any}, Nothing} = _state(req).session

"""
    setsession!(req::Request, val::Dict{String,Any})

Assigns the request's session dictionary. Any other value, a `Dict{String,Int}` or a
`Symbol`-keyed dictionary included, is a `MethodError`: build the session as
`Dict{String,Any}("user_id" => id)` (#1001).
"""
setsession!(req::Request, val::Dict{String,Any}) = (_state(req).session = val)

"""
    getsessionid(req::Request) -> Union{String, Nothing}

The id of the request's session, as `SessionMiddleware` loaded or minted it, or `nothing` without
`SessionMiddleware`. After [`regenerate_session!`](@ref) it is the new id. `CSRFMiddleware` binds
its tokens to it, so a value you hand the client bound to the visitor can be bound the same way.

Treat it as a credential: it is what the session cookie carries. Never log it or send it back.
"""
getsessionid(req::Request)::Union{String, Nothing} = _state(req).session_id

"""
    keep_session!(req::Request) -> Nothing

Asks `SessionMiddleware` to save the request's session even when nothing in it changed, so a new
visitor's session is stored and its cookie sent (#317). `CSRFMiddleware` calls it when it issues
a token bound to the session. It only sets a flag; without `SessionMiddleware` it has no effect.
"""
keep_session!(req::Request) = (_state(req).session_modified = true; nothing)

"""
    getcsrftoken(req::Request) -> Union{String, Nothing}

The masked CSRF token `CSRFMiddleware` exposes to the handler: the client's verified token under a
fresh mask, or the one [`csrf_token!`](@ref) last issued in this request. `nothing` without
`CSRFMiddleware`, or when the client sent no valid token and nothing called `csrf_token!`.
Masked, so it is a new string on every request; every mask of one token is valid (#436).
Prefer `csrf_token!(req)` when the page needs a token whatever the client sent.
"""
getcsrftoken(req::Request)::Union{String, Nothing} = _state(req).csrf_token

# `f(getsession(req), args...)`: the session at its concrete type, or `nothing`, so Nitro's own
# readers make a static call on it (docs/design/juliac-trim.md §3).
with_session(f::F, req::Request, args::Vararg{Any,N}) where {F,N} = f(getsession(req), args...)

"""
    getuser(req::Request) -> Any

Returns the authenticated user an auth middleware attached to the request (or a custom one, with
[`setuser!`](@ref)), or `nothing` when the request is unauthenticated.

**The type is deliberately open.** `BearerAuth`/`CookieAuthMiddleware` store whatever their
validator returned: `jwt_validator` without a `user_validator` stores the [`Principal`](@ref),
but with one it stores the *application's* user object and the `Principal` moves to the
request's verified claims, which [`getprincipal`](@ref) reads. A custom validator may return any
identity at all, with one restriction: `nothing`, `missing`, a `Bool`, `""` and an empty dict are
*not* identities. The
auth middleware answers those with a `401` and never stores them here. Guards
(`login_required`, `role_required`, …) do their own normalization; this accessor does not —
in particular the claim guards fall through to the verified claims when what is
stored here is not dict-like, so a struct user still authorizes on its verified claims.

`SessionMiddleware` populates the session, not the user — see [`getsession`](@ref).
"""
getuser(req::Request) = _user(_state(req))

# The field is `Any` (the application's own identity), so this is the one read of it, and every
# Nitro caller narrows the result with `isa` (nitro-core §7).
_user(st::Types.RequestState) = st.user

"""
    setuser!(req::Request, user) -> user

Attaches `user` as the request's authenticated identity, what [`getuser`](@ref) returns and the
guards (`login_required`, `role_required`, …) read. For a custom authentication middleware; the
built-in `BearerAuth` and `CookieAuthMiddleware` set the same slot themselves. `nothing` clears it.

The guards treat whatever is set here as vouched for: set it only after verifying the caller.
It leaves the verified token claims alone ([`getprincipal`](@ref)), as a direct write did.
"""
setuser!(req::Request, user) = (_state(req).user = user)

"""
    getprincipal(req::Request) -> Union{Principal, Nothing}

Returns the verified token [`Principal`](@ref) that authenticated the request, or `nothing`.

Where [`getuser`](@ref) returns whatever the validator returned, this returns the token's own
`Principal`, in both flows. When a `user_validator` put the application's user object at
the request's user, the token's `Principal` rides with the verified claims — and that slot
is read **first**, because the app's object may itself be a `Principal` (an enriched copy, say)
that was never verified against anything. Otherwise it is the request's user, where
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
function getprincipal(req::Request)::Nullable{Principal}
    st = _state(req)
    claims = st.auth_claims
    claims isa Principal && return claims
    user = st.user
    return user isa Principal ? user : nothing
end

"""
    getip(req::Request) -> Union{IPv4, IPv6, Nothing}

Returns the caller's IP address attached to the request, if any: an `IPv4` or an `IPv6`,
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
getip(req::Request)::Union{IPv4, IPv6, Nothing} = _peek_ip(req)

# The request's `ip` and `peer_ip` (#1009). Both fields are typed `Union{Nothing, IPv4, IPv6}`
# (#1049 step 5a), so there is no foreign value left to read as `nothing` or to refuse (#1001):
# `setip!` takes nothing else, and nothing else writes them. The readers that run after the
# response is built (the console access line, `AccessLog`'s capture) call these directly.
@inline _peek_ip(req::Request)::Union{IPv4, IPv6, Nothing} = _state(req).ip

# Absent, the peer falls back to the client address, as `getpeerip` falls back to `getip`.
@inline function _peek_peer_ip(req::Request)::Union{IPv4, IPv6, Nothing}
    st = _state(req)
    peer = st.peer_ip
    return peer === nothing ? st.ip : peer
end

"""
    setip!(req::Request, val::Union{IPv4, IPv6})

Assigns the caller's IP address to the request. Any other value, a `String` included, is a
`MethodError`: parse it first, `setip!(req, parse(IPAddr, s))` with `using Sockets: IPAddr`
(#1001).
"""
setip!(req::Request, val::Union{IPv4, IPv6}) = (_state(req).ip = val)

"""
    getpeerip(req::Request) -> Union{IPv4, IPv6, Nothing}

Returns the address of the socket that actually connected, as opposed to the client address
`getip` reports.

The two differ only when `ExtractIP` resolved the client from a forwarding header: the first
`ExtractIP` in the chain records the socket peer here before overwriting `getip(req)`, and a later
one never overwrites it (#330). Without `ExtractIP` in the pipeline the two are the same value,
because `serve` seeds the request from the real TCP connection — in the same canonical
form `getip` documents, since the seed is where that form is decided.

Use it to tell a proxied request from a direct one when auditing — that distinction is what makes
an access log usable after an incident, since a forged forwarding header changes `getip` but can
never change the socket peer. Note that a custom middleware calling `setip!` directly, rather
than through `ExtractIP`, overwrites `getip` without recording a peer here.
"""
getpeerip(req::Request)::Union{IPv4, IPv6, Nothing} = _peek_peer_ip(req)

"""
    route_missed(req::Request) -> Bool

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
function route_missed(req::Request)::Bool
    miss = _state(req).route_miss
    return miss !== nothing && miss == (req.method, req.target)
end

# Set at each place Nitro answers "no route" (see `RequestState`'s `route_miss`). It records WHICH request
# shape missed rather than a bare `true`, so a re-dispatch to a target a route then serves is not
# left reading as a miss -- without clearing anything on the matched path, which every request
# takes. Only a miss allocates the tuple.
_mark_route_miss!(req::Request) =
    (_state(req).route_miss = (req.method, req.target); nothing)

"""
    getcontext(req::Request) -> Union{Any, Nothing}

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
function getcontext(req::Request)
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
# THIS IS THE SINGLE SOURCE OF TRUTH for which app context a request sees (#31): the context cell
# of the pipeline running it (`RequestScope.app_context`, #1073). That is the app's own cell, which
# only `serve`'s startup writes, before any request of the run, or a cell `internalrequest(context
# = …)` made for that one call. `internalrequest` used to swap the APP's cell mid-flight, so a
# concurrent request got another caller's tenant config; it never writes the app's cell now. A
# request no pipeline has run reads `missing`.
request_app_context(req::Request) = _state(req).scope.app_context[]

"""
    setcontext!(req::Request, ctx) -> ctx

Gives `req` the app context `ctx`, what [`getcontext`](@ref) returns for it: the same value
`serve(context = …)` takes, which `getcontext(req, T)` then reads as a `T`. For a handler's unit
test, beside [`setuser!`](@ref), [`setsession!`](@ref) and [`setip!`](@ref), and for a middleware
that hands a request on with a context of its own. [`Nitro.test_request`](@ref Nitro.Core.test_request) calls it.

**It changes this request only** (#1095). A request's context lives in its pipeline's scope, which
every request of that pipeline shares, and holds the app's own context cell. `setcontext!` never
writes that cell: it gives `req` a scope of its own, with the same app, field caps and shutdown
signal and a new cell holding `ctx`. Every other request of the app, and the app itself, keep
reading the app's context.

A pipeline the request enters afterwards stores its own scope: [`internalrequest`](@ref Nitro.internalrequest) and a
served run read the app's context (or `internalrequest`'s `context = …`), not this one.
"""
function setcontext!(req::Request, ctx)
    st = _state(req)
    old = st.scope
    st.scope = Constants.RequestScope(old.app, old.max_fields, old.max_json_fields, old.shutting_down,
                                      _context_cell(ctx), old.show_errors)
    return ctx
end

# A new context cell holding `ctx`, wrapped as `serve(context = …)` wraps it: the one way a cell of
# a request's own is made, for `setcontext!` and for `internalrequest(context = …)` (#31). Never
# the app's cell, which only `serve` writes.
_context_cell(ctx)::Base.RefValue{Any} = Ref{Any}(Context(ctx))

"""
    getcontext(req::Request, ::Type{T}) -> T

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
function getcontext(req::Request, ::Type{T}) where {T}
    ctx = request_app_context(req)
    ctx isa Context || throw(ArgumentError(
        "No application context on request; pass `context = ...` to `serve()`."))
    return ctx.payload::T
end

"""
    payload(req::Request) -> Dict{String, Any}

Returns a merged dictionary containing the JSON body, form data, multipart text
fields, and query parameters from the incoming request.

Only the body parser the request's `Content-Type` admits is read (#553): [`getjson`](@ref) for
JSON, [`getform`](@ref) for a urlencoded or untyped body, [`getpost`](@ref) for
`multipart/form-data`. The others would answer `nothing` or an empty `Dict` for that type.
"""
function payload(req::Request)::Dict{String, Any}
    return request_input(req)
end

# ── Cooperative cancellation (#466, #661, #662) ─────────────────────────────────────────────────

# How often `cancel_reason(req)` may ask the kernel whether the client is still there. Between two
# probes a check is a read of the request's state, a clock read and a few atomic loads, so a handler can
# poll it in a hot loop.
# 10 ms is well under any client's patience and well over a `recv` syscall's cost.
const CANCEL_PROBE_INTERVAL_NS = UInt64(10_000_000)


# The state, never the request: the default `show` could walk the peer's connection, and a request
# carries the client's cookies and `Authorization` (the same rule as `App`'s and the server handle's
# `show`). A
# read with no side effect: the settled reason, not a check that could settle one.
function Base.show(io::IO, token::CancelToken)
    deadline = (@atomic token.deadline_ns) == 0 ? :none : :armed
    print(io, "CancelToken(reason = ", repr(@atomic token.reason), ", deadline = ", repr(deadline),
          ", ended = ", _ended(token), ")")
    return nothing
end
Base.show(io::IO, ::MIME"text/plain", token::CancelToken) = show(io, token)

# The request's token, in its state's `cancel` field, created on first use. `internalrequest`
# clears a finished run's token from a reused request by setting the field back to `nothing`.
#
# The peer is the request's `_H1Peer`, which the loop (#1021 step 3) puts in the state's `peer`
# field on every request: the connection's Reseau socket, for the disconnect probe behind a lazily
# created token, the request's end, so a token created after the response reads `:completed`, and
# the connection a WebSocket upgrade takes (#1021 step 5). A request the loop has already answered
# has `ended` set in that peer, so its token is born `:completed` (`_ended`), with nothing written
# here to say so.
function _cancel_state(req::Request)::CancelToken
    st = _state(req)
    existing = st.cancel
    existing === nothing || return existing
    # The signal of the run whose pipeline holds the request (#1073), read off the request rather
    # than a task-local: the handler's task and any task it hands `req` to read the same one.
    state = CancelToken(st.scope.shutting_down, st.peer)
    st.cancel = state
    return state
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
# A WebSocket is NOT over at its `101`: the handler then runs for the socket's whole life, and the
# loop marks its peer ended only once `_h1_handle` returns. A WebSocket request ends when
# `_upgrade_websocket!` returns, which sets `ended`. (Under HTTP.jl's server, until #1021 step 9,
# the stream's `write_closed` was set at the 101, which is why this used to need care.)
function _ended(state::CancelToken)::Bool
    (@atomic state.ended) && return true
    peer = state.peer
    # The request's end is its peer's; with no socket, `ended` above is the whole answer.
    peer isa _H1Peer && return @atomic :acquire peer.ended
    return false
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
    # A WebSocket's deadline was disarmed at its 101 (`_ws_disarm_deadline!`), so it never gets here.
    if deadline != zero(UInt64) && now >= deadline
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
    cancel_reason(req::Request) -> Symbol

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
(a non-blocking peek at the socket) at most once every 10 ms. Between probes, a check is a read
of the request's state, a clock read and a few atomic loads, and allocates nothing. Nothing runs for a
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

**Call it from the handler's own task.** Every check reads the request's state, as the other
per-request accessors do, and that state is not safe to read while another task writes to it:
another accessor's first call, or `setsession!`, does. A task you spawn takes
[`cancel_token(req)`](@ref cancel_token) instead.

The same function answers for a background job: `cancel_reason(task_info::TaskInfo)` reports
why a worker run was asked to stop. See `Nitro.Workers.cancel_reason`.
"""
cancel_reason(req::Request)::Symbol = _request_reason(_cancel_state(req))

"""
    cancel_requested(req::Request) -> Bool

`true` once the client has disconnected, the server has begun shutting down, or the handler's
deadline has passed: exactly `cancel_reason(req) !== :none`. See `cancel_reason(req)` for what
each cause means, what the check costs, and what it cannot see.
"""
cancel_requested(req::Request)::Bool = cancel_reason(req) !== :none

"""
    cancel_token(req::Request) -> Nitro.CancelToken

The request's cancellation token, a [`Nitro.CancelToken`](@ref Nitro.Core.Types.CancelToken), for a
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

**Any task may hold it.** `cancel_reason(req)` reads the request's state, which only the handler's own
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
cancel_token(req::Request)::CancelToken = _cancel_state(req)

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
