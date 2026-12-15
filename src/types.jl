module Types
"""
This module holds Structs that are used throughout the application
"""

using HTTP
import URIs
using Sockets
using JSON
using Dates
using Base: @kwdef
using DataStructures: CircularDeque
using ..Util
# For `StreamedFileBody` (src/routeendpoint.jl): Nitro's own file body, `Res.SeekableFileBody`.
import ..Res
using ..Util: BoundedLRU, _count_one, _locked, _trimmed_request_failure
using ..Errors: ValidationError, StoreInterfaceError, ValidatorFault, SessionStoreFault,
    implements_contract_method, store_contract_error, is_unrecoverable, loggable, LoggedException
using ..Crypto: SecretString, CookieKey, _cookie_secret

export Nullable, Context,
    LifecycleMiddleware, startup, shutdown, stopped, require_fixed_period,
    Param, isrequired, LazyRequest, headers, pathparams, queryvars, jsonbody, formbody, textbody, multipartbody,
    CookieConfig, Cookie, Session, SessionPayload,
    AbstractSessionStore, get_session, set_session!, update_session!, rotate_session!,
    delete_session!, cleanup_expired_sessions!, session_store_full, is_expired,
    MemoryStore, Extractor, missing_session_methods,
    RouteDefinition, Principal

const Nullable{T} = Union{T, Nothing}

# The supertype of Nitro's own HTTP/1.1 server, `H1Server{P}` (src/core/h1server.jl, #1021). Here,
# not beside the server, because `AppContext` (src/context.jl) is included before `src/core/` and
# its `ServerHandle` must name it. Internal, not exported; the one subtype is `H1Server`, the server
# `serve` runs since #1021 step 9, and the handle's calls on it go through the trimmed build's shims
# (docs/design/juliac-trim.md §3.3). (`Types.Server`, an alias of `HTTP.Server`, went with step 9.)
abstract type AbstractH1Server end

# The supertype of Nitro's own HTTP/1.1 connection, `H1Conn` (src/core/h1conn.jl), for the same
# reason: a request's `_H1Peer` (src/core/request.jl, included before `H1Conn` is defined) carries
# the connection a WebSocket upgrade takes (#1021 step 5). Internal; the one subtype is `H1Conn`, and
# its one reader asserts it back (`_ws_transport`).
abstract type AbstractH1Conn end

# The one router type an `App` holds: Nitro's own route tree (#966), concrete (#625;
# docs/design/juliac-trim.md §3.1). The miss answers are `App(not_found = …, method_not_allowed = …)`,
# read by `_route_miss` and `_method_not_allowed` (src/core/pipeline.jl).
include("routetree.jl")

# What `App(not_found = …, method_not_allowed = …)` holds. `HTTP.Response{B}` is a `UnionAll` over
# its body type, so a field typed `HTTP.Response` was abstract, and it admitted a single-use body.
# These are the three bodies HTTP.jl keeps as given and calls stateless, safe to send any number of
# times (`_response_body_arg`, HTTP.jl 2.9 src/http_core.jl, JuliaWeb/HTTP.jl#1333). Every miss
# answers with this one value, and every send reads the same body (the loop's write never mutates
# what it sends, nitro-core §4), so a cursor body such as
# `HTTP.BytesBody`, or a streaming one, would be drained by the first miss and every later one
# would send nothing against the stored `content_length`. A three-member union is split by
# inference, so the miss path stays resolvable (docs/design/juliac-trim.md §3.1).
const MissResponse = Union{HTTP.Response{HTTP.EmptyBody}, HTTP.Response{String},
                           HTTP.Response{Vector{UInt8}}}

"""
    miss_response(keyword::Symbol, value) -> MissResponse

`value` as a `MissResponse`: as it is when it already is one, with its body copied into a
`String` or `Vector{UInt8}` when that body is another string or byte vector (a `SubString`, a
`view`), both stateless. Anything else throws an `ArgumentError` naming `keyword`: a cursor or
streaming body is refused rather than read into bytes, because buffering it here would hide which
body the application meant to send.
"""
function miss_response(keyword::Symbol, @nospecialize(value))::MissResponse
    value isa MissResponse && return value
    if value isa HTTP.Response
        body = value.body
        body isa AbstractString && return _with_miss_body(value, String(body))
        body isa AbstractVector{UInt8} && return _with_miss_body(value, Vector{UInt8}(body))
    end
    throw(ArgumentError(
        "`App($keyword = …)` must be an `HTTP.Response` with a resendable body: `HTTP.EmptyBody` " *
        "(`HTTP.Response(404)`), a `String` or a `Vector{UInt8}`, which is what `Res.json` and " *
        "`Res.send` build. Got a `$(typeof(value))`. A cursor or streaming body such as " *
        "`HTTP.BytesBody` is refused: every miss shares it, so only the first would send it."))
end

# `content_length` is the new body's own byte count, so the stored length can never disagree with
# what every miss sends.
_with_miss_body(res::HTTP.Response, body::Union{String, Vector{UInt8}}) = HTTP.Response{typeof(body)}(
    res.status, res.reason, copy(res.headers), copy(res.trailers), body, Int64(sizeof(body)),
    res.proto_major, res.proto_minor, res.close, res.request, res.request_url,
    res.previous, res.redirect_count,
)

# The two fixed miss answers `App(not_found = …, method_not_allowed = …)` configures, carried
# together to the sites that serve them: the pipeline's innermost layer (src/core/pipeline.jl),
# the static mounts (src/core/staticfiles.jl) and `RetiredHeadHandler`. Built once per site, never
# per request.
struct MissResponses
    not_found          :: MissResponse
    method_not_allowed :: MissResponse
end

abstract type Extractor{T} end
"""
    AbstractSessionStore{K, V}

The storage contract behind `SessionMiddleware`. `MemoryStore` ships in core and
`PormGSessionStore` in `NitroPormGExt`; an application may add its own. `K` is the session-id type
and `V` the payload type — the middleware pins both to `AbstractSessionStore{String, Dict{String,Any}}`.

# Required

| Method | Contract |
|---|---|
| `Base.get(store, session_id, default)` | The stored [`SessionPayload`](@ref), or `default` when absent |
| `set_session!(store, session_id, data; ttl::Int)` | Persist `data` under a fixed-point expiry, **created now**; returns `data` |
| `update_session!(store, session_id, data; ttl::Int)` | Overwrite an **existing, unexpired** session, **keeping its `created`**; `false` and no write otherwise |
| `rotate_session!(store, old_id, new_id, data; ttl::Int)` | Move an **existing, unexpired** session to `new_id`, **carrying its `created`**; `false` and no write otherwise |
| `delete_session!(store, session_id)` | Remove one session |

`Base.get` is easy to miss and is genuinely mandatory: both the generic `get_session` and the
middleware's own load path call it directly. Each of the five has a fallback on this abstract type
raising `StoreInterfaceError`, and [`missing_session_methods`](@ref) lists what a type still owes:

```julia
@test isempty(missing_session_methods(MySessionStore))
```

`update_session!` and `rotate_session!` are separate from `set_session!` because they must
disagree with it about a session that has gone. `SessionMiddleware` writes an existing session back
with `update_session!` (#318), and `regenerate_session!` moves it to a new id with
`rotate_session!` (#361), so a request that is still running when a concurrent logout deletes its
session can neither re-create it nor copy it into a fresh id. Make the existence check and the
write **one** atomic step — an `UPDATE … WHERE` in SQL, one lock hold in memory. A check followed
by a separate write re-opens the race.

Stamp a session's `created` and `expires` from **the same clock**, as `set_session!` writes them
from one `now`. `SessionMiddleware` recognises a new anonymous session it has not seen again by its
stored lifetime, `expires - created`, being exactly its `unconfirmed_max_age` (#440). A store that
took `created` from a database clock and `expires` from the application's would never confirm
one.

# Optional

`cleanup_expired_sessions!(store)` prunes expired rows and **defaults to a no-op**. That is the one
asymmetry with `AbstractWorkerStore`, whose sixteen data-and-policy methods are all required, and it
is deliberate: expiry here is enforced on the *read* path — `get_session` refuses a payload whose
`expires` has passed — so a store that never prunes wastes rows but never serves a stale session.
Implement it for any store whose rows outlive the process.

(This paragraph used to cite `shutdown!` as the required worker-store method a backend could forget
and thereby leak live tasks. That has not been true since #167 moved every running resource onto
`WorkerRuntime`: a worker store owns nothing that runs, so there is no teardown method on it to
require or to forget.)

[`session_store_full`](@ref)`(store)` says whether the store has reached a size bound of its own,
and **defaults to `false`**. `SessionMiddleware` asks it before saving a new *anonymous* session and
skips the save when it answers `true` (#440); a session with a signed-in identity, an existing
session and a rotation are never refused. Implement it for a store whose rows a flood of anonymous
traffic could otherwise grow without bound. It runs on the request path, so answer from a cached
count, never a query per call.

`storesession!` and `prunesessions!` are the framework's entry points and delegate here; a store may
override those instead if it has a cheaper path.
"""
abstract type AbstractSessionStore{K, V} end

"""
    Principal(claims; id=nothing, kid=nothing, source=:claim)

The normalized authenticated principal that Nitro auth middleware attaches at
`req.context[:user]` (readable as `getuser(req)`).

Behaves as a **read-only** claims dictionary — `principal["sub"]`, `get`, `haskey`,
iteration, and JSON serialization all read through to the verified claims — with
normalized identity available as typed fields:

- `id::Nullable{String}` — the resolved identity: the configured identity claim
  (default `"sub"`), or the verified key id when identity derives from `kid`.
  `nothing` when the token carries no identity claim (e.g. service/capability
  tokens) — the request is still authenticated.
- `claims::Dict{String,Any}` — the verified token claims.
- `kid::Nullable{String}` — the **keyset-verified** key id, or `nothing`. Only ever
  populated when the token was verified against a keyset; a `kid` header on a
  single-secret token is an unverified label and is never exposed here.
- `source::Symbol` — where `id` came from: `:claim` or `:kid`.

A `Principal` is immutable: it is a verified security artifact. Use `Dict(principal)`
for a mutable copy, or a `user_validator` to build an enriched application user.
"""
struct Principal <: AbstractDict{String, Any}
    id::Nullable{String}
    claims::Dict{String, Any}
    kid::Nullable{String}
    source::Symbol
end

function Principal(claims::AbstractDict; id=nothing, kid=nothing, source::Symbol=:claim)
    normalized = claims isa Dict{String, Any} ? claims :
        Dict{String, Any}(string(key) => value for (key, value) in pairs(claims))
    return Principal(
        id === nothing ? nothing : string(id),
        normalized,
        kid === nothing ? nothing : String(kid),
        source,
    )
end

# Read-only dict interface, delegating to the verified claims. `get`/`haskey` have no
# generic AbstractDict fallback, so these delegations are load-bearing for the guards'
# `get(user, key, nothing)` calls. Deliberately no `setindex!`/`delete!`/`pop!`.
Base.iterate(principal::Principal) = iterate(getfield(principal, :claims))
Base.iterate(principal::Principal, state) = iterate(getfield(principal, :claims), state)
Base.length(principal::Principal) = length(getfield(principal, :claims))
Base.get(principal::Principal, key, default) = get(getfield(principal, :claims), key, default)
Base.get(f::Base.Callable, principal::Principal, key) = get(f, getfield(principal, :claims), key)
Base.getindex(principal::Principal, key) = getindex(getfield(principal, :claims), key)
Base.haskey(principal::Principal, key) = haskey(getfield(principal, :claims), key)
Base.keys(principal::Principal) = keys(getfield(principal, :claims))
Base.values(principal::Principal) = values(getfield(principal, :claims))

# What an auth validator may hand back as the request's user, and what `login_required` counts
# as logged in (#313). ONE predicate for the auth middleware, `jwt_validator` and the guard, so
# they cannot disagree about who is authenticated.
#
# Not an identity: `nothing`/`missing` (the documented "reject"); any `Bool`, because a
# predicate's answer is not a user — `BearerAuth(t -> t == API_KEY)` authenticated a WRONG key
# as `false` before #313, and `true` names nobody either; an empty string; and an empty dict,
# including a `Principal` with no claims AND no `id`. Everything else is, deliberately including
# `0` (a real user id in some schemas), a non-empty `Principal` whose `id` is `nothing` (how a
# service token authenticates), and a claim-less `Principal` that does carry an `id` (a
# keyset-verified signer under `identity_from = :kid` is a principal whatever its payload).
#
# The argument is usually `Any` (a validator's result, a session's login marker), so the method is
# compiled once, unspecialized, and the call to it is static. The concrete string and dict types
# come first so that their `isempty` is static too (docs/design/juliac-trim.md §3.11); any other
# `AbstractString` or `AbstractDict` takes one dynamic call under the JIT, which a trimmed image
# refuses.
function _is_identity(@nospecialize(x))::Bool
    (x === nothing || x === missing || x isa Bool) && return false
    x isa String && return !isempty(x)
    x isa Principal && return x.id !== nothing || !isempty(x)
    x isa Dict{String, Any} && return !isempty(x)
    x isa JSON.Object{String, Any} && return !isempty(x)
    (x isa AbstractString || x isa AbstractDict) && return _is_nonempty_abstract(x)
    return true
end

@noinline function _is_nonempty_abstract(@nospecialize(x))::Bool
    _trimmed() && throw(ArgumentError(
        "Nitro: a trimmed image reads an identity as a String or a Dict{String,Any}; got a $(nameof(typeof(x)))"))
    return !isempty(x)
end

@kwdef struct Param{T}
    name::Symbol
    type::Type{T} = T
    default::Nullable{T} = nothing
    hasdefault::Bool = false
end

Param(name::Symbol, type::Type{T}, default, hasdefault::Bool) where {T} =
    Param{T}(name, type, default === missing ? nothing : default, hasdefault)

isrequired(param::Param) = !param.hasdefault

# The keyword parameters bound for one request (#987), as the last element of the tuple a route's
# parameter parser returns. `NT` is a concrete `NamedTuple`, one type per route: every keyword is
# always present, a missing one bound to its literal default at registration, so the keyword call in
# `Handlers._invoke` is static. Internal, not exported.
struct BoundKeywords{NT <: NamedTuple}
    values::NT
end

function get_session(store::AbstractSessionStore{K, V}, session_id::K) where {K, V}
    payload = _store_call(Base.get, store, session_id, nothing)
    if isnothing(payload)
        return nothing
    end

    if payload isa SessionPayload{V}
        if is_expired(payload)
            return nothing
        end
        return _copy_session_value(payload.data)
    end

    return payload
end

# The session key `SessionMiddleware(session_auth_hash = …)` stamps at login (#391): the hook's
# value for the signed-in user, as it was when the session was authenticated. Django keeps the
# same thing under `_auth_user_hash`. A plain `String`, so every store -- `PormGSessionStore`'s
# JSON column included -- round-trips it unchanged.
const SESSION_AUTH_HASH_KEY = "_nitro_auth_hash"

# Whether `data`, a session whose identity is `marker`, still carries the hash the app's
# `session_auth_hash` hook gives that user now (#391). One predicate for `SessionMiddleware` and
# `Auth.session_user_validator`, so the two readers cannot disagree about which sessions a
# "sign out everywhere" ended. `false` when the hook says the user is gone (`nothing`), and when
# the session was never stamped -- it was authenticated before the hook was switched on, and
# nothing vouches for it. Plain `==`: both sides are server-side values the client never sees
# or supplies, so there is no timing oracle to close.
function _session_auth_hash_current(data::AbstractDict, marker, hook::Function)::Bool
    expected = _session_auth_hash_of(hook, marker)
    expected === nothing && return false
    stored = get(data, SESSION_AUTH_HASH_KEY, nothing)
    return stored isa AbstractString && stored == expected
end

# The app's `session_auth_hash` value for `marker`, as a plain `String` (#391), or `nothing` when
# the user is gone. Any string will do -- a `SubString` from `split` included. The hook is
# application code handed the session's identity, which is session data, and its most likely
# accidental throw, a `MethodError`, renders its arguments; so did the `TypeError` of the result
# assert this replaced, which held the returned value. Either reached the error boundary's `@error`
# (#602), so a throw or a result that is neither a string nor `nothing` becomes a value-free
# `ValidatorFault` -- still a 500, so a session is never accepted unchecked. The fault is raised
# here, after `_call_auth_hash_hook` returns, never from inside its `catch`: that would leave the
# original on the task's exception stack (#595).
function _session_auth_hash_of(hook::Function, marker)::Nullable{String}
    ok, value = _call_auth_hash_hook(hook, marker)
    ok || throw(ValidatorFault(
        "the `session_auth_hash` hook threw or returned something other than a string or `nothing`"))
    return value
end

function _call_auth_hash_hook(hook::Function, marker)::Tuple{Bool, Nullable{String}}
    try
        value = hook(marker)
        value === nothing && return (true, nothing)
        value isa AbstractString || return (false, nothing)
        return (true, String(value))
    catch e
        is_unrecoverable(e) && rethrow()
        return (false, nothing)
    end
end

# Required-method fallbacks. `Base.get` is not piracy: the store argument is our own type.
#
# Every non-store parameter is left untyped so a backend's own method is strictly more specific in
# every slot and can never be ambiguous with these. `store_contract_error` then separates "this
# backend implemented nothing" from "the caller passed the wrong arguments to a conforming store".
@noinline Base.get(store::AbstractSessionStore, session_id, default) =
    store_contract_error(Base.get, AbstractSessionStore, 1, store, session_id, default)

@noinline function set_session!(store::AbstractSessionStore, session_id, data; ttl::Int = 3600)
    store_contract_error(set_session!, AbstractSessionStore, 1, store, session_id, data)
end

"""
    update_session!(store::AbstractSessionStore, session_id, data; ttl::Int) -> Bool

Overwrite the session `session_id` with `data` and a fresh expiry `ttl` seconds from now, **only
if** that session still exists and has not expired. Returns `true` when it wrote, and `false` when
there was nothing to update. On `false` the store is left unchanged; it never creates a row.

This is the write `SessionMiddleware` uses for a session the request **loaded**. `set_session!`
upserts, so a request that was still running when a concurrent logout deleted its session used to
bring the session back: the stolen id survived the logout meant to kill it, and the browser was
logged back in (#318). With update-only semantics that write is dropped, and the middleware does
not re-set the cookie. This is Django's `UpdateError` → `SessionInterrupted`.

The session keeps its `created` instant: an update slides the expiry, never the absolute lifetime
(#362).

Required. Implement the check and the write as one atomic step — see
[`AbstractSessionStore`](@ref).
"""
@noinline function update_session!(store::AbstractSessionStore, session_id, data; ttl::Int = 3600)
    store_contract_error(update_session!, AbstractSessionStore, 1, store, session_id, data)
end

"""
    rotate_session!(store::AbstractSessionStore, old_id, new_id, data; ttl::Int) -> Bool

Move the session `old_id` to `new_id`, **only if** `old_id` still exists and has not expired:
store `data` under `new_id` with a fresh expiry `ttl` seconds from now, and remove `old_id`.
Returns `true` when it moved the session, and `false` when there was nothing to move. On `false`
the store is left unchanged; it never creates `new_id`.

This is what [`regenerate_session!`](@ref Nitro.Core.Cookies.regenerate_session!) uses. It used to be `set_session!(new_id, data)` then
`delete_session!(old_id)`, which never checked that `old_id` was still there. A request that had
loaded a session, and rotated it after a concurrent logout deleted it, copied the logged-out
identity into a fresh id, and `SessionMiddleware` handed the client that new cookie (#361). That is
the resurrection `update_session!` closed for the plain write-back (#318), reached through the
rotation path instead.

Required. The existence check, the write and the removal must be **one** atomic step, as for
`update_session!`: one lock hold in memory; in SQL, one statement or a sequence whose single
guarded `DELETE … WHERE key = old AND expires > now` decides by its row count.

The new id keeps the old session's `created` instant (#362): rotation renames a session, it does
not start a new one, so the absolute lifetime `SessionMiddleware` enforces bounds the whole chain of
ids. Restarting the clock would let any endpoint that rotates keep a stolen session alive for good.
Return `false` only
when the old session is gone or expired. A store failure must **throw**; `false` tells the caller
the session was logged out, and it drops the rotation and the write.
"""
@noinline function rotate_session!(store::AbstractSessionStore, old_id, new_id, data; ttl::Int = 3600)
    store_contract_error(rotate_session!, AbstractSessionStore, 1, store, old_id, new_id, data)
end

@noinline function delete_session!(store::AbstractSessionStore, session_id)
    store_contract_error(delete_session!, AbstractSessionStore, 1, store, session_id)
end

# A store call that is handed the session id -- a bearer credential -- or the session data (#612).
# Whatever it throws can hold either: the `MethodError` `store_contract_error` raises over the real
# arguments, or a store's own error quoting the key. Reaching the error boundary's `@error`, that
# wrote them to the log. So the exception is dropped here and `_store_call` raises a value-free
# `SessionStoreFault` naming its type after `_try_store` returns, never from inside the `catch`,
# which would leave the original on the task's exception stack (#595). A `StoreInterfaceError`
# passes: it carries only types, and it is what tells a store author which method is missing.
struct _StoreFaulted
    type::Symbol
end

# `Vararg{Any,N}`, not a bare `args...`: an untyped vararg that is only splatted compiles one
# `Vararg{Any}` method and calls `f` dynamically -- +48 bytes on every `Base.get` of a
# `MemoryStore`, +208 on every write. Naming `N` makes Julia specialize on the argument types, and
# the call costs exactly what the direct call does (pinned in session_middleware_tests).
function _try_store(f::F, args::Vararg{Any,N}; kwargs...) where {F,N}
    try
        return f(args...; kwargs...)
    catch e
        (e isa StoreInterfaceError || is_unrecoverable(e)) && rethrow()
        # The type's NAME: a full type can carry a value as a parameter (`Val{secret}`).
        return _StoreFaulted(nameof(typeof(e)))
    end
end

function _store_call(f::F, args::Vararg{Any,N}; kwargs...) where {F,N}
    result = _try_store(f, args...; kwargs...)
    result isa _StoreFaulted &&
        throw(SessionStoreFault("the session store's `$(nameof(f))` threw an exception of type " *
                                "`$(result.type)`"))
    return result
end

# The session and its id as `SessionMiddleware` stores them, at their concrete types for the calls
# that follow (docs/design/juliac-trim.md §3), and checked rather than asserted for the reason
# `_store_bool` below gives: a `TypeError` would hold the session or the id (#612). Another value
# is a `SessionStoreFault` naming its type only; it failed before as well, in the store call.
function _stored_session(x)::Dict{String,Any}
    x isa Dict{String,Any} && return x
    throw(SessionStoreFault("the request's session is a `$(nameof(typeof(x)))` other than the " *
                            "`Dict{String,Any}` a session store holds"))
end
function _stored_session_id(x)::String
    x isa String && return x
    throw(SessionStoreFault("the request's session id is a `$(nameof(typeof(x)))`, not a String"))
end

# The contract's `Bool`, checked rather than asserted: the `TypeError` of a `::Bool` assert holds
# the returned value, which can be the session (#612). Typed `::Bool`, so inference does not carry
# `Any` out of a call whose arguments come from `req.context`.
function _store_bool(f::F, result)::Bool where {F}
    result isa Bool && return result
    throw(SessionStoreFault("the session store's `$(nameof(f))` returned a value of type " *
                            "`$(nameof(typeof(result)))`, not a Bool"))
end

"""
    SESSION_STORE_INTERFACE

The *required* half of the [`AbstractSessionStore`](@ref) contract as data, read by
[`missing_session_methods`](@ref) and by the fallbacks above. `cleanup_expired_sessions!` is absent
on purpose — it is optional, and its default is the no-op below.
"""
const SESSION_STORE_INTERFACE = (Base.get, set_session!, update_session!, rotate_session!,
                                 delete_session!)

"""
    cleanup_expired_sessions!(store::AbstractSessionStore)

Prune expired sessions. **Optional** — this default does nothing and returns `nothing`.

Optionality used to be encoded in `prunesessions!` (`src/cookies.jl`), which called this and
swallowed any `MethodError` whose `.f` was this function. That was two bugs in one: a conforming
store whose cleanup body happened to raise such a `MethodError` internally had it silently
discarded, and the contract's optionality was discoverable only by reading the rescuer. Stating it
as a default method puts it in the type system, where `methods` and `which` can see it.

See [`AbstractSessionStore`](@ref) for why this one is optional while every `AbstractWorkerStore`
method is required.
"""
cleanup_expired_sessions!(store::AbstractSessionStore) = nothing

"""
    session_store_full(store::AbstractSessionStore) -> Bool

Whether `store` has reached a size bound of its own, so that `SessionMiddleware` should stop saving
**new anonymous** sessions into it (#440). **Optional** — this default answers `false`: no bound.

The middleware asks only when it is about to insert a session that ends its request with no
identity. A `true` answer skips that save and its cookie, and the request still succeeds. Sessions
that end signed in, existing sessions and rotations are never refused, so a full store logs nobody
out. It **can** keep a visitor with no cookie from signing in through a form whose CSRF token is
bound to the session: the anonymous session that token needs is not saved, so the token never
verifies. Only a sign-in that needs no session beforehand (a token or JSON login without
session-bound CSRF) is unaffected. `pormg_nitro_session(max_sessions = N)` implements it;
`MemoryStore` does not need to, since it is an LRU bounded by `max_sessions` already.

It is called on the request path: answer from a cached count, never a query per call.
"""
session_store_full(store::AbstractSessionStore) = false

"""
    missing_session_methods(S::Type{<:AbstractSessionStore}) -> Vector{Symbol}

The **required** [`AbstractSessionStore`](@ref) methods `S` has not implemented. Empty means `S` is
conforming. `cleanup_expired_sessions!` is never reported: it is optional.

```julia
@test isempty(missing_session_methods(MySessionStore))
```
"""
function missing_session_methods(S::Type{<:AbstractSessionStore})
    names = Symbol[]
    for f in SESSION_STORE_INTERFACE
        if !implements_contract_method(f, S, AbstractSessionStore, 1)
            push!(names, nameof(f))
        end
    end
    return names
end

# ── Refresh-token store contract (#231) ─────────────────────────────────────────

"""
    AbstractRefreshTokenStore

The storage contract behind `Nitro.Auth`'s refresh-token rotation (`issue_refresh_token`,
`rotate_refresh_token`, `revoke_refresh_token`). `MemoryRefreshTokenStore` ships in `Nitro.Auth`;
an application may add its own.

**Data access only**, like [`AbstractSessionStore`](@ref) and the worker store: a store records,
consumes, revokes and prunes, and never decides anything. When to rotate, that a stale token coming
back revokes its whole family, and which error a refusal raises are all the rotation functions'
policy, so every store gets the same rules.

A store holds one row per **family**: the chain of tokens one sign-in produced through rotation.
The row keeps the family's **current** token, its `jti` (the token's unique id), its subject and its
expiry. Each token carries its family id as a signed claim, so any token of a family that comes back
is checked against that row. If it is not the current one, it was rotated away already, and two
parties hold the lineage. That is a reuse, and it stays detectable for as long as the family lives,
however many refreshes other clients make.

# Required

| Method | Contract |
|---|---|
| `record_refresh_token!(store, record::RefreshTokenRecord; new_family::Bool)` | Make `record` its family's current token. With `new_family = true` the family must be **absent**, and is created. With `false` it must be **present, with no current token** (one `consume_refresh_token!` just took it), **and** `record.subject` must equal the family's subject. A family never changes hands. `rotate_refresh_token` checks the subject before it records, and the store refusing a mismatch too is load-bearing: it keeps a token for another subject out of the family whatever the caller does. Returns `true`, or `false` with no write otherwise |
| `consume_refresh_token!(store, family::String, jti::String; at::Int)` | **One atomic step**: if `jti` is the family's current token and has not expired, clear the current token and return the [`RefreshTokenRecord`](@ref); otherwise return a [`RefreshTokenMiss`](@ref): `:unknown` (no such family), `:reused` (`jti` is not the current token), `:expired` |
| `revoke_refresh_family!(store, family::String)` | Remove the family, idempotently. Afterwards its tokens are `:unknown` and nothing can be recorded into it |
| `prune_refresh_tokens!(store; at::Int)` | Drop families whose every token has expired by `at` |

`at` is Unix seconds, UTC.

`consume_refresh_token!` is the compare-and-swap that rotation stands on. If the check and the
clear are two steps (a read, then an `UPDATE`), two concurrent rotations of one token can both pass
the check, and both callers get a fresh token. Make it one step: one lock hold in memory, an
`UPDATE … SET current_jti = NULL WHERE family = \$1 AND current_jti = \$2 AND expires_at > \$3
RETURNING …` in SQL. The expiry belongs in the condition: rotation does not check it again, and
`decode_jwt` admits a token for 30 seconds past its `exp`. When the update touches no row, read
the family once more to tell `:unknown` (no row), `:reused` (another `current_jti`) and `:expired`
apart.

A family must outlive its current token's predecessors: keep it until the **latest** `expires_at`
of any token it was given, not the current one's, so an old token is still recognized as a reuse.

**Between a consume and its record, only the record runs.** `rotate_refresh_token` signs the
successor first, then consumes, then records, so no signing failure can strike in that window. A
failure there still costs the family: with no current token, the client's legitimate retry reads as
a reuse and revokes it. So the one store call that follows a consume, `record_refresh_token!` with
`new_family = false`, should be as unlikely to fail as the store can make it: no extra round trip,
lookup or validation that `consume_refresh_token!` could have done first. A persistent store keeps
this order too, and must not move work of its own between the two.

A store that loses a family (eviction, a missing row) must **fail closed**. Its tokens read as
`:unknown`, never as live, and a record into it is refused.

[`missing_refresh_store_methods`](@ref) lists what a type still owes:

```julia
@test isempty(missing_refresh_store_methods(MyRefreshStore))
```
"""
abstract type AbstractRefreshTokenStore end

"""
    RefreshTokenRecord(jti, family, subject, expires_at::Int)

A family's current refresh token as an [`AbstractRefreshTokenStore`](@ref) records it: its unique
id `jti`, its `family`, the `subject` it was issued to, and the instant it expires (`exp`, Unix
seconds, UTC).

Its `show` prints neither the `jti` nor the family: a jti names a live credential, so it stays out
of logs, like the token itself.
"""
struct RefreshTokenRecord
    jti::String
    family::String
    subject::String
    expires_at::Int
end

Base.show(io::IO, r::RefreshTokenRecord) =
    print(io, "RefreshTokenRecord(<redacted>; expires_at = ", r.expires_at, ")")

"""
The reasons [`consume_refresh_token!`](@ref) can refuse a token.
"""
const REFRESH_MISS_REASONS = (:unknown, :reused, :expired)

"""
    RefreshTokenMiss(reason::Symbol)

Why [`consume_refresh_token!`](@ref) did not hand back a record:

- `:unknown`: the store has no such family: it was never issued here, or it was revoked, pruned
  or evicted;
- `:reused`: the family is live, but the token is not its current one. It was rotated away
  already, so it has been presented twice;
- `:expired`: the current token's `expires_at` has passed.

It carries no family: the caller already holds it, signed, in the token it presented.
"""
struct RefreshTokenMiss
    reason::Symbol

    function RefreshTokenMiss(reason::Symbol)
        reason in REFRESH_MISS_REASONS || throw(ArgumentError(
            "RefreshTokenMiss: reason must be one of $(REFRESH_MISS_REASONS), got :$reason"))
        return new(reason)
    end
end

# The fallbacks pass ONLY the store to `store_contract_error`, never the jti, the family or the
# record: the `MethodError` it raises for a near-miss signature renders its arguments, and a jti
# names a live credential.

"""
    record_refresh_token!(store, record::RefreshTokenRecord; new_family::Bool) -> Bool

Make `record` its family's current token. See [`AbstractRefreshTokenStore`](@ref).
"""
@noinline record_refresh_token!(store::AbstractRefreshTokenStore, record; new_family::Bool) =
    store_contract_error(record_refresh_token!, AbstractRefreshTokenStore, 1, store)

"""
    consume_refresh_token!(store, family::String, jti::String; at::Int) -> Union{RefreshTokenRecord, RefreshTokenMiss}

Atomically take the family's current token if it is `jti`, or say why not. See
[`AbstractRefreshTokenStore`](@ref).
"""
@noinline consume_refresh_token!(store::AbstractRefreshTokenStore, family, jti; at::Int) =
    store_contract_error(consume_refresh_token!, AbstractRefreshTokenStore, 1, store)

"""
    revoke_refresh_family!(store, family::String) -> Nothing

Revoke every token in `family`, past and future. See [`AbstractRefreshTokenStore`](@ref).
"""
@noinline revoke_refresh_family!(store::AbstractRefreshTokenStore, family) =
    store_contract_error(revoke_refresh_family!, AbstractRefreshTokenStore, 1, store)

"""
    prune_refresh_tokens!(store; at::Int) -> Nothing

Drop the families whose every token has expired by `at`. See [`AbstractRefreshTokenStore`](@ref).
"""
@noinline prune_refresh_tokens!(store::AbstractRefreshTokenStore; at::Int) =
    store_contract_error(prune_refresh_tokens!, AbstractRefreshTokenStore, 1, store)

const REFRESH_STORE_INTERFACE = (record_refresh_token!, consume_refresh_token!,
                                 revoke_refresh_family!, prune_refresh_tokens!)

"""
    missing_refresh_store_methods(S::Type{<:AbstractRefreshTokenStore}) -> Vector{Symbol}

The [`AbstractRefreshTokenStore`](@ref) methods `S` has not implemented. Empty means `S` is
conforming. All four are required.
"""
function missing_refresh_store_methods(S::Type{<:AbstractRefreshTokenStore})
    names = Symbol[]
    for f in REFRESH_STORE_INTERFACE
        if !implements_contract_method(f, S, AbstractRefreshTokenStore, 1)
            push!(names, nameof(f))
        end
    end
    return names
end

"""
Normalize a cookie `Domain`: trimmed, lowercased, and only `[A-Za-z0-9.-]`. The ONE domain
validator (#329): `CookieConfig`, `format_cookie`, `set_cookie!(domain = …)` and
`load_cookie_settings!` all use it. It lives here rather than in `Cookies` because
`CookieConfig`'s constructor needs it and `types.jl` loads first. Two of those paths used to
reject only a space and `:`, so a `;` injected attributes into the `Set-Cookie` header.
"""
function _normalize_domain(val::Any) :: String
    if !isa(val, AbstractString)
        throw(ArgumentError("domain: expected String, got $(typeof(val))"))
    end

    d = strip(String(val))
    if isempty(d)
        throw(ArgumentError("domain: cannot be empty"))
    end

    if !occursin(r"^[A-Za-z0-9\.-]+$", d) || occursin(':', d)
        throw(ArgumentError("domain: contains invalid characters: \"$val\""))
    end

    return lowercase(d)
end

"""
    CookieConfig(; secret_key, httponly, secure, samesite, path, domain, maxage, expires, max_cookie_size)

Cookie defaults: what `configcookies` stores on an `App`, and what `set_cookie!`/`get_cookie`
take as `config`.

`secret_key` is held as a [`SecretString`](@ref) whatever it was passed as (#307): an
`AbstractString` is wrapped, a `SecretString` is kept, and anything else -- bytes, a
`Base.SecretBuffer` -- is an `ArgumentError`. So neither a `CookieConfig` nor anything that
captures one (a middleware closure, a `LifecycleMiddleware`) prints the key.

`domain` is validated and normalized (trimmed, lowercased, `[A-Za-z0-9.-]` only) when the config
is built, so an invalid one fails at startup rather than on the first response.

A config with a `secret_key` also holds the AES key derived from it, in an internal `cookie_key`
field (#545). It is derived once here rather than on every encrypted cookie, and is masked in
`show` like the secret.
"""
struct CookieConfig
    secret_key::Nullable{SecretString}
    httponly::Bool
    secure::Bool
    samesite::String
    path::String
    domain::Nullable{String}
    maxage::Nullable{Int}
    expires::Nullable{DateTime}
    max_cookie_size::Nullable{Int}
    # Derived from `secret_key`, never passed in -- which is why this struct writes its keyword
    # constructor by hand instead of `@kwdef`, which would make it one more keyword.
    cookie_key::Nullable{CookieKey}

    # Every construction path -- the keyword form below, `configcookies`, `serve(secret_key = …)`
    # -- lands in one of these two, so this is where a key becomes a `SecretString` (see
    # `_cookie_secret`) and where its AES key is derived (`_derived_cookie_key`), once each.
    function CookieConfig(secret_key, httponly, secure, samesite, path, domain, maxage, expires,
                          max_cookie_size)
        sealed = _cookie_secret(secret_key)
        return new(sealed, httponly, secure, samesite, path,
                   domain === nothing ? nothing : _normalize_domain(domain), maxage,
                   expires, max_cookie_size, _derived_cookie_key(sealed))
    end

    # `base` with a new key and new flags, the rest carried over: what `serve` builds from the
    # `App`'s config (`_serve_cookies`). Internal, not a documented form. `base`'s `domain` was
    # normalized and its other fields converted to their types when `base` was built, so neither
    # is redone: normalizing a normalized domain returns it unchanged.
    #
    # It exists for `juliac --trim` (#856). The general form above, called with `base`'s five
    # `Nullable` fields, has 2^5 combinations of argument types: past the compiler's union-split
    # limit, so the call is static only if the compiler happens to inline the constructor. Julia
    # 1.13 did; 1.14 does not, and a trimmed `serve` then fails with a `MethodError`. Here `base`
    # is concrete and only `secret_key` can be a `Union`, so the call is split statically on any
    # version. `test/cookies_tests.jl` pins that.
    function CookieConfig(base::CookieConfig, secret_key, httponly, secure, samesite)
        sealed = _cookie_secret(secret_key)
        return new(sealed, httponly, secure, samesite, base.path, base.domain, base.maxage,
                   base.expires, base.max_cookie_size, _derived_cookie_key(sealed))
    end
end

_derived_cookie_key(::Nothing) = nothing
_derived_cookie_key(sealed::SecretString) = CookieKey(sealed)

CookieConfig(; secret_key = nothing, httponly = true, secure = true, samesite = "Lax", path = "/",
             domain = nothing, maxage = nothing, expires = nothing, max_cookie_size = nothing) =
    CookieConfig(secret_key, httponly, secure, samesite, path, domain, maxage, expires, max_cookie_size)

"""
    Cookie{T}

Handler-parameter extractor that reads one request cookie and parses it as `T`.

```julia
path("/prefs", function(req, theme::Cookie{String})
    Res.json(Dict("theme" => something(theme.value, "light")))
end)
```

HTTP.jl also exports a `Cookie`, so in a module that has `using HTTP` too, write `Nitro.Cookie`
or import it explicitly (`using Nitro: Cookie`).

The cookie is looked up by the **parameter name** (`theme` above). To read a cookie under
another name, including one that is not a legal Julia identifier, map the parameter to it where
the route is declared, with `path(…; cookie_names = …)`:

```julia
prefs(req, theme::Cookie{String}) = Res.json(Dict("theme" => something(theme.value, "light")))

path("/prefs", prefs; cookie_names = (theme = "ui-theme",))
```

A `cookie_names` entry that names no `Cookie` or `Session` parameter of the handler is refused when
the route is registered, and so is a `Cookie(name, T)` default: the name goes in `cookie_names`.

A check on the value goes on its type, [`validate`](@ref Nitro.Core.Extractors.validate)`(x::T)`,
as for every other extractor; no `Cookie` constructor takes a validator (#992). A present cookie
that fails it is a `ValidationError` (400); the validator does not run when the cookie is absent.

`value` is `nothing` when the request carries no such cookie; a present cookie that does not
parse as `T` is a `ValidationError` (400). When the app has a cookie `secret_key` configured
(see `configcookies`), the value is decrypted before parsing, so a cookie written by
`set_cookie!` round-trips; one that does not open — tampered, expired, sealed under another key
or for another cookie name — is `nothing` as well, never a 500. The raw value is not
percent-decoded.
"""
struct Cookie{T} <: Extractor{T}
    name::String
    value::Nullable{T}

    function Cookie(name::String, val_or_type::Any)
        if val_or_type isa Type
            return new{val_or_type}(name, nothing)
        else
            return new{typeof(val_or_type)}(name, val_or_type)
        end
    end

    # Also allow explicit type specification
    Cookie{T}(name::String, value::Nullable{T}=nothing) where T = new{T}(name, value)
end

"""
    Session{T}

Handler-parameter extractor that resolves the request's session id to a stored value of type `T`.

```julia
path("/profile", function(req, session::Session{User})
    isnothing(session.payload) && return Res.status(401)
    Res.json(Dict("name" => session.payload.name))
end)

serve(context = store)   # the store the extractor reads from
```

The session id comes from the cookie named `"session"`, whatever the parameter is called
(decrypted when a cookie `secret_key` is configured). To read it from another cookie, map the
parameter at registration: `path("/profile", profile; cookie_names = (session = "sid",))`. The
id is looked up in the **app context**, which must be an
[`AbstractSessionStore`](@ref)`{String}` such as `MemoryStore{String, User}`; it is read through
`get_session`, so an expired entry counts as absent.

`payload` is `nothing` when there is no cookie, no context, no entry, the entry has expired, the
stored value is not a `T`, or the store throws an ordinary exception.

**Any other context is not read**, and Nitro logs one warning naming its type. A plain `Dict` used
to be indexed directly by the cookie's value, which let a client select any entry of a context
that was really the app's configuration (#327).

This is the store-on-the-context shape. Behind `SessionMiddleware`, read the session with
`getsession` instead. Without `SessionMiddleware` nothing prunes the store: add a `SessionPruner`.
"""
struct Session{T} <: Extractor{T}
    name::String
    payload::Nullable{T}
    type::Type{T}

    function Session(name::String, val_or_type::Any)
        if val_or_type isa Type
            return new{val_or_type}(name, nothing, val_or_type)
        else
            return new{typeof(val_or_type)}(name, val_or_type, typeof(val_or_type))
        end
    end

    Session{T}(name::String, payload::Nullable{T}=nothing) where T = new{T}(name, payload, T)
end

"""
    SessionPayload(data, expires::DateTime, created::DateTime)

A stored session as a store's `Base.get` hands it back: its `data`, its sliding `expires` (moved
forward by every write), and the fixed instant it was `created` (#362). All three are UTC.

`created` is set once, when the session is first stored, and survives every later
`update_session!` and `rotate_session!`. It is what `SessionMiddleware(absolute_max_age = …)`
measures a session's absolute lifetime from, so a store that reset it on each write would let a
session live forever. It is required, with no two-argument form: a store that could not report it
would silently switch the cap off.
"""
struct SessionPayload{T}
    data::T
    expires::DateTime
    created::DateTime
end

"""
    is_expired(payload::SessionPayload, at::DateTime = Dates.now(Dates.UTC)) -> Bool

Whether `payload` has expired as of `at`. **The boundary counts as expired**: a payload whose
`expires` is exactly `at` is refused, so a session is served only while `expires` is strictly in
the future.

This is the single definition of session expiry (#173). It used to be written out at six call
sites -- five spelled `<=` and the `Session{T}` extractor spelled `<`, so a payload landing on
exactly the current millisecond was served by the extractor and refused by every store. The
window was one millisecond wide and nothing was exploitable, but expiry is a security-adjacent
predicate and a seventh site would have drifted the same way.

Pass `at` explicitly when sweeping a whole store, so the clock is read once rather than once per
entry -- [`cleanup_expired_sessions!`](@ref) does exactly this. It is also what makes the
boundary itself testable: every read path reads the clock internally, so `expires == now` cannot
otherwise be staged.

Implementing [`AbstractSessionStore`](@ref)? Call this rather than comparing `expires` yourself.

```julia
now = Dates.now(Dates.UTC)
payload = SessionPayload(Dict{String,Any}("user_id" => 7), now + Dates.Hour(1), now)
is_expired(payload)                            # false
is_expired(payload, payload.expires)           # true -- the boundary is expired
```
"""
is_expired(payload::SessionPayload, at::DateTime = Dates.now(Dates.UTC)) = payload.expires <= at

"""
The `max_sessions` a [`MemoryStore`](@ref) is built with when none is given (#317). Around
200 B of payload per anonymous session plus the LRU's own bookkeeping puts a full store in the
tens of megabytes: enough headroom for any single-process deployment that should be using a
`MemoryStore` at all, and small enough that a flood cannot take the process down.
"""
const DEFAULT_MAX_SESSIONS = 100_000

# A thread-safe, size-bounded in-memory store for sessions. `data` is an LRU (#317): it used to be
# a plain `Dict` with no bound, which pruning shrank only by EXPIRED rows -- so a cookieless loop
# grew it by one 24 h session per request until the process ran out of memory, and the janitor's
# O(N) sweep then held `lock` for seconds per tick. `lock` is the store's ONE lock and guards every
# access to `data`, single calls included: a `BoundedLRU` has no lock of its own (#850), and even a
# read moves an entry in its recency list.
struct MemoryStore{K, V} <: AbstractSessionStore{K, V}
    data::BoundedLRU{K, SessionPayload{V}, typeof(_count_one)}
    lock::Base.ReentrantLock
    max_sessions::Int
    warned_full::Threads.Atomic{Bool}

    function MemoryStore{K, V}(; max_sessions::Integer = DEFAULT_MAX_SESSIONS) where {K, V}
        max_sessions > 0 ||
            throw(ArgumentError("MemoryStore: max_sessions must be positive, got $max_sessions"))
        n = Int(max_sessions)
        return new{K, V}(BoundedLRU{K, SessionPayload{V}}(n), Base.ReentrantLock(), n,
                         Threads.Atomic{Bool}(false))
    end
end

"""
    MemoryStore(; max_sessions = 100_000)
    MemoryStore{K, V}(; max_sessions = 100_000)

Build a `MemoryStore{String, Dict{String,Any}}` -- the exact type parameters
`SessionMiddleware` pins its `store` keyword to, so this is the store to reach for
when you just want in-process sessions:

```julia
serve(middleware = [SessionMiddleware(store = MemoryStore())])
```

**For development or a single process.** Sessions live in this process only: they are lost on
restart and not shared between processes. Use a persistent store (`pormg_nitro_session()`)
behind more than one worker.

**Bounded.** It holds at most `max_sessions` sessions. Once full, admitting a new session evicts
the **least recently used** one (reading a session counts as using it), and the store logs one
warning the first time it fills. Under a flood of new sessions that means idle users are logged
out rather than the process running out of memory (#317). Raise `max_sessions` if you really hold
more live sessions than that. A non-positive value is an `ArgumentError`.

Each call builds a **separate** store. There is no shared default (#171) -- two `App`s that each
want their own session table simply call this twice.
"""
MemoryStore(; max_sessions::Integer = DEFAULT_MAX_SESSIONS) =
    MemoryStore{String, Dict{String,Any}}(; max_sessions)

# Once per store, not per insert: at capacity EVERY new session evicts one, and a warning per
# eviction would be a second flood riding on the first.
function _warn_memorystore_full(store::MemoryStore)
    Threads.atomic_xchg!(store.warned_full, true) && return nothing
    # The advice names the PormG store's own bound (#440): a database store is unbounded unless
    # given one, so a flood this store absorbs by evicting would otherwise move to disk.
    @warn "MemoryStore is full: each new session now evicts the least recently used one. " *
          "Raise `max_sessions`, or use a persistent store such as " *
          "`pormg_nitro_session(max_sessions = …)` -- a database store is unbounded unless you " *
          "give it a `max_sessions`." max_sessions = store.max_sessions
    return nothing
end

function Base.get(store::MemoryStore, key, default)
    lock(store.lock) do
        return Base.get(store.data, key, default)
    end
end

# DEEP, not `copy` (#318). A shallow copy of a session dict still shares its nested values, so the
# docs' own cart pattern -- `getsession(req)["cart"] = Int[]`, then `push!` -- had every concurrent
# request of one session mutating ONE vector: lost appends, `ConcurrencyViolationError`, and a
# nested `Dict` corrupted badly enough that every later request on the session threw. A stored
# value must never be reachable from a request, in either direction.
#
# A trimmed image cannot `deepcopy` a dict of `Any` values, so it copies the `Dict{String,Any}`
# sessions `SessionMiddleware` stores through the walk over JSON values, which refuses a value of any
# other type (#748, docs/design/juliac-trim.md §3.11). The JIT keeps `deepcopy`.
function _copy_session_value(value)
    if _trimmed() && value isa Dict{String, Any}
        return _json_copy(value)::Dict{String, Any}
    elseif value isa AbstractDict || value isa AbstractArray
        return deepcopy(value)
    end
    return value
end

function get_session(store::MemoryStore{K, V}, key::K) where {K, V}
    lock(store.lock) do
        payload = Base.get(store.data, key, nothing)
        if isnothing(payload)
            return nothing
        end

        if is_expired(payload)
            return nothing
        end

        return _copy_session_value(payload.data)
    end
end

# Stores a deep copy (#318). `regenerate_session!` hands over the request's LIVE session dict and
# the handler goes on mutating it, so storing it by reference let one request edit a stored
# payload while another request was deep-copying it on load.
function set_session!(store::MemoryStore{K, V}, key::K, value::V; ttl::Int = 3600) where {K, V}
    stored = _copy_session_value(value)
    full = lock(store.lock) do
        now = Dates.now(Dates.UTC)
        store.data[key] = SessionPayload(stored, now + Dates.Second(ttl), now)
        return length(store.data) >= store.max_sessions
    end
    full && _warn_memorystore_full(store)
    return value
end

# The existence check and the write in ONE lock hold: a separate `get` then `set_session!`
# re-opens the window a concurrent `delete_session!` resurrects through (#318).
function update_session!(store::MemoryStore{K, V}, key::K, value::V; ttl::Int = 3600) where {K, V}
    stored = _copy_session_value(value)
    return lock(store.lock) do
        payload = Base.get(store.data, key, nothing)
        (payload === nothing || is_expired(payload)) && return false
        # `created` is kept: the expiry slides, the absolute lifetime does not (#362).
        store.data[key] = SessionPayload(stored, Dates.now(Dates.UTC) + Dates.Second(ttl),
                                         payload.created)
        return true
    end
end

# Check, insert and delete in ONE lock hold (#361). A concurrent logout's `delete_session!` either
# runs first -- and this finds nothing to move -- or after, when it deletes an id that no longer
# exists. Never between, which is what used to copy a logged-out session into a fresh id.
#
# Delete, then insert: at capacity, inserting first would make the LRU evict some OTHER visitor's
# session to make room for a moment in which the store holds both ids. A rotation never grows the
# store, so it never warns about it being full either.
function rotate_session!(store::MemoryStore{K, V}, old_key::K, new_key::K, value::V;
                         ttl::Int = 3600) where {K, V}
    stored = _copy_session_value(value)
    return lock(store.lock) do
        payload = Base.get(store.data, old_key, nothing)
        (payload === nothing || is_expired(payload)) && return false
        delete!(store.data, old_key)
        # Carries `created`: a rotation renames the session, it does not start a new one (#362).
        store.data[new_key] = SessionPayload(stored, Dates.now(Dates.UTC) + Dates.Second(ttl),
                                             payload.created)
        return true
    end
end

function delete_session!(store::MemoryStore{K, V}, key) where {K, V}
    lock(store.lock) do
        # Deleting an id that is not there is routine -- a session that was never stored (#317),
        # or one a concurrent logout or rotation already removed -- and a no-op (`BoundedLRU`).
        delete!(store.data, key)
    end
    return nothing
end

function cleanup_expired_sessions!(store::MemoryStore{K, V}) where {K, V}
    current_time = Dates.now(Dates.UTC)
    lock(store.lock) do
        # Collect first, delete after. `data` is a `BoundedLRU` (#850), whose iteration any
        # mutation invalidates: a `delete!` mid-sweep throws `ConcurrencyViolationError` rather
        # than skip an entry. Iterating does not refresh recency, so the sweep leaves the
        # eviction order as it found it. The rate limiter's sweep
        # (src/middleware/rate_limiter.jl) is two-pass too.
        expired = K[]
        for (key, payload) in store.data
            if is_expired(payload, current_time)
                push!(expired, key)
            end
        end
        for key in expired
            delete!(store.data, key)
        end
    end
    return nothing
end

# ── Copy-on-write table (atomic publish, lock-free reads) ───────────────────────
# A `String`-keyed table read on the request hot path and written rarely, off it. One
# instantiation: `custommiddleware :: CopyOnWriteDict{RouteMiddleware}`, route key
# ("METHOD|path", see `genkey`) → `(router middleware, route middleware)`. Written at route
# registration via `publish!` (LAST-writer-wins): re-running `urlpatterns` for a path must
# install the new middleware. "Registration" is not necessarily startup-only: under
# `revise=:lazy`, `Revise.revise()` runs on a request-handling task (src/core/lifecycle.jl), so
# re-registration can land while OTHER request tasks are inside `compose` reading this table.
#
# (There used to be a second instantiation, `middleware_cache :: CopyOnWriteDict{Function}`,
# shared by every pipeline on the `App`. #255 replaced it with a per-pipeline
# [`ChainCache`](@ref) below, which is why `cache!`, `cache_if_current!`, `delete!` and
# `empty!` are gone from this type: nothing invalidates or clears this table any more.)
#
# Shape: copy-on-write behind an atomic reference, NOT a lock around the read. A reader
# takes one acquire-load of `entries` and works on that snapshot; a writer copies the
# current table under `lock`, inserts, and release-stores the copy. No `Dict` reachable by
# a reader is ever mutated by *this module* — that is the entire safety argument. Julia's
# `Dict` tolerates concurrent *readers*, but never a reader concurrent with `setindex!`: a
# `rehash!` swaps the backing `slots`/`keys`/`vals` arrays underneath the reader, yielding
# a wrong lookup (one route's middleware served for another), a `BoundsError`, or a segfault.
#
# Scope of the guarantee, stated honestly: `@atomic` makes the *publish* unwritable, but
# nothing makes a returned *snapshot* unwritable. `App` is public, so app code can
# reach `ctx.service.custommiddleware` and `setindex!` a snapshot, reintroducing this bug with
# no error. `snapshot`'s "immutable by convention" is a convention, enforced by review rather
# than by the type.
#
# Why not simply lock the read: `compose` snapshots this table on EVERY request that reaches it,
# not just during a warmup window — it is the emptiness test, and the generation stamp the
# `ChainCache` is checked against. Every request runs on `Threads.@spawn`, so a lock would
# serialize the whole server through one `ReentrantLock` to protect writes that happen at
# registration time.
#
# The snapshot's IDENTITY is load-bearing, not just its contents: every write release-stores a
# freshly allocated `Dict`, so `===` between two snapshots answers "has anything been
# registered since?" That is the generation stamp `ChainCache` uses. A write path that mutated
# the published `Dict` in place would therefore break the chain cache as well as the readers.
#
# Cost of the trade: each write copies the whole table, so registering R routes is O(R^2)
# insertions in aggregate and discards R intermediate tables. One-time and off the
# steady-state path. The O(R^2) shape is the durable fact; a wall-clock number here would only
# rot. If a route table ever gets big enough for this to matter, the answer is to build the
# table once at route-registration time, not to abandon copy-on-write.
#
# `entries` is `@atomic`, so a plain `d.entries = ...` raises ConcurrencyViolationError:
# the type makes the unsynchronized publish that caused #68 unwritable. Bare *reads*
# are still legal (and only `:monotonic`) — always go through `snapshot`.
#
# Deliberately NOT `<: AbstractDict`. Subtyping would inherit `AbstractDict`-generic
# fallbacks that touch the live table with no synchronization and never go through
# `snapshot` — `get!` and `filter!` mutate it, `merge` and `copy` read it. It would also
# widen the method-ambiguity surface Aqua checks. Two operations, and no `getindex`, is
# the point. For the same reason there is no `Base.isempty`: spelling `snapshot` at a call
# site is the signal that the read is a point-in-time view.
#
# Relation to `_Writer`/`_Run` in src/middleware/access_log.jl: same generation-swap idea,
# specialized rather than departed from. `access_log` publishes a plain `run` field via the
# separate `active` atomic the reader must load anyway, so its publish rides free. Here
# there is one reference and no gate, so atomicizing that reference directly is the whole
# mechanism.
#
# The value type stays a parameter although one instantiation remains: `RouteMiddleware` is
# defined further down this file (it names `Nullable`, and its docstring belongs with the other
# route types), and the tests pin the container's semantics at a second `V` so they do not
# silently depend on the one in use.
#
# The key type is fixed to `String`, and #250 considered and declined parameterizing it: the only
# table keys on `genkey`, and a request reads it by key only on a chain-cache MISS (the hit path
# reads nothing but the snapshot's identity and `isempty`), so a tuple key here would buy
# nothing per request and would cost a wider signature everywhere. The per-request key that did
# cost a `String` is `ChainCache`'s, and that one is a tuple — see `ChainKey`.
mutable struct CopyOnWriteDict{V}
    @atomic entries :: Dict{String, V}
    const lock      :: Base.ReentrantLock
end

CopyOnWriteDict{V}() where {V} = CopyOnWriteDict{V}(Dict{String, V}(), Base.ReentrantLock())

"""
    snapshot(d::CopyOnWriteDict{V}) -> Dict{String, V}

Reader fast path: one acquire-load, allocation-free. The returned `Dict` is immutable by
convention — never `setindex!`/`delete!` it. The `:acquire` pairs with the `:release` in
[`publish!`](@ref), so a value is fully constructed by the time a reader can observe it.

Deliberately non-parametric in the signature: one method covers every instantiation and
still infers the concrete `Dict{String,V}` from a concrete argument.
"""
@inline snapshot(d::CopyOnWriteDict) = @atomic :acquire d.entries

"""
    publish!(d::CopyOnWriteDict{V}, key::String, value::V) -> V

**Last writer wins.** Publish `key => value`, replacing any existing entry; return `value`.
Use where re-registration must take effect — `custommiddleware`, where re-running
`urlpatterns` for a path installs the new per-route middleware.

Every publish release-stores a **new** `Dict`, which is what moves every pipeline's
[`ChainCache`](@ref) to a new generation: a chain composed before this call can no longer be
served, with no separate invalidation step (#255). Route middleware still goes through
`publish_route_middleware!` (src/routerhof.jl), the one sanctioned write site, so the
`RouteMiddleware` arity check stays in one place.

A reader holding an earlier snapshot keeps seeing the earlier value until it takes a new
one; that is the copy-on-write contract, not a bug. A request already mid-chain finishes
against the generation it started with.

Takes the lock and copies the whole table.
"""
function publish!(d::CopyOnWriteDict{V}, key::String, value::V) where {V}
    return lock(d.lock) do
        current = @atomic :monotonic d.entries
        updated = _grown_copy(current)
        updated[key] = value
        @atomic :release d.entries = updated
        return value
    end
end

# Copy sized for exactly one more entry. Not a rehash-avoidance trick — the rehash happens
# either way. It forces a tighter growth curve (16→32→64→…) than `setindex!`'s own policy
# (16→64→256…), so each generation's backing array stays right-sized: cheaper copies and
# measurably less garbage across a warmup. It also right-sizes the odd generation where
# `copy` preserved an over-large capacity. Shared by `publish!` and `cache_chain!`, which key
# on different types.
function _grown_copy(current::Dict{K, V}) where {K, V}
    updated = copy(current)
    sizehint!(updated, length(current) + 1)
    return updated
end

"""
    Context{T}

Handler-parameter extractor for the application context: the value passed as
`serve(context = …)` (or `internalrequest(…; context = …)`), wrapped with its type written down.

```julia
function health(req::HTTP.Request, ctx::Context{AppConfig})
    Res.json(Dict("env" => ctx.payload.env))
end

serve(context = config)
```

Declaring the type is what keeps the handler body type-stable, so prefer this over the untyped
`getcontext(req)`. Where only the request is at hand (inside middleware, or in
a helper), use the typed `getcontext(req, T)`.
"""
struct Context{T}
    payload::T
end



"""
    require_fixed_period(name::String, p::Period) -> Period

Validate a `Period` keyword that will be slept on or compared against a wall-clock duration.

Two checks, and both exist because the obvious `Dates.value(p) > 0` catches neither:

- **Calendar periods are rejected.** `Dates.value` is unit-relative, so `Dates.value(Month(1))`
  is `1` and sails past a positivity test — then `sleep(Month(1))` throws a `MethodError`
  (`Month` has no fixed length, so it cannot convert to `Second`). In a background task that
  throw lands *outside* the caller's control: the task dies at its first tick and the feature
  is silently off for the life of the process. `Dates.toms` is not a usable test either — it
  happily returns an *average* month for `Month(1)`.
- **Periods that round to a zero-length sleep are rejected**, since they would spin. Note this
  is a ~500 µs floor rather than exactly 1 ms: `Dates.toms` rounds to nearest, so
  `Microsecond(999)` survives as 1 ms while `Nanosecond(500)` does not.

Throwing here puts the error on the constructor call that is actually wrong, which is the same
reason `build_ip_extractor` validates trust configuration at construction rather than at
`serve()` (src/middleware/rate_limiter.jl).
"""
function require_fixed_period(name::String, p::Dates.Period)
    p isa Dates.FixedPeriod || throw(ArgumentError(
        "$name must be a fixed-length Period (Week, Day, Hour, Minute, Second, Millisecond, " *
        "Microsecond, Nanosecond), got $(typeof(p)). Calendar periods (Month, Quarter, Year) " *
        "have no fixed length, so they can neither be slept on nor compared against a " *
        "wall-clock duration — a background task using one dies on its first tick."))
    Dates.toms(p) > 0 || throw(ArgumentError(
        "$name must be at least 1 millisecond, got $p."))
    return p
end

"""
    LifecycleMiddleware(; middleware, on_startup = nothing, on_shutdown = nothing,
                        on_stopped = nothing)

A middleware that owns a resource for as long as the server runs — a background task, a
connection, a buffer to flush. Bundles the request function with the hooks that start and stop
whatever sits behind it.

This is a **return type users meet**, not something most apps construct: `RateLimiter`,
`AccessLog`, `SessionMiddleware`, `SessionPruner` and `worker_startup` all hand one back.

# Fields

- `middleware::Function` — the request function, `handle -> req -> resp`. This is the part the
  chain actually runs.
- `on_startup::Union{Function,Nothing}` — called once by `serve()`, with no arguments,
  **before** the listener opens (#799). Its return value is discarded.
- `on_shutdown::Union{Function,Nothing}` — called once by `terminate()`, with no arguments,
  **before** the HTTP drain: the listener is still accepting, and requests are still running.
- `on_stopped::Union{Function,Nothing}` — called once by `terminate()`, with no arguments,
  **after** the listener has closed and the drain has finished or been forced (#161).

A `serve()` whose start fails after its startup hooks ran (a startup interrupt, or a listener
that will not bind) calls each hook's `on_shutdown` and then `on_stopped` too, with no listener
ever opened and no request served.

All three hooks are optional; `nothing` means "nothing to do", which is why a middleware with no
resource to own can still be one of these rather than a bare function (`RateLimiter`'s
`:sliding_window` strategy is exactly that case).

# Which teardown hook

`on_shutdown` is for what the drain should *see*: a background task told to stop, a stream told
to wind down, a queue told to take no more work. `on_stopped` is for what a request may still be
**using** while the drain runs — a database pool, a final flush. Releasing such a resource in
`on_shutdown` cuts off the requests the drain is waiting for, and a request served during the
drain may re-acquire it. This is Spring's phased shutdown: the web server stops, then the beans
it served from are destroyed; and Go's `db.Close()` after `srv.Shutdown()` returns.
[`pormg_nitro_pools`](@ref Nitro.pormg_nitro_pools) is the in-tree user.

`on_stopped` is best effort in one case: when the drain hits its timeout, the connections are
force-closed, but a handler task still running is not stopped, and it can reach the resource
after `on_stopped` released it.

It never runs against the next run of the same app. The port is released when the drain
*starts*, but `serve()` refuses that app with an `ArgumentError` until `terminate()` has returned,
its last `on_stopped` included (#812).

Like `on_shutdown`, it runs only when `terminate()` does: not on a hard kill, and not when Ctrl-C
ends a script run as `julia app.jl` (see the Ctrl-C note on `serve`). Its time adds to the exit
time, after `shutdown_timeout`.

The struct is parameterized on the four fields' types, `LifecycleMiddleware{M,S,D,P}`, so each
value has a concrete type. `LifecycleMiddleware` without parameters is still the type to test
against and to collect in (`x isa LifecycleMiddleware`, `LifecycleMiddleware[]`).

# A middleware list accepts either form

```julia
serve(app, middleware = [RateLimiter(), SessionMiddleware(store = store)])
path("/api", handler, middleware = [RateLimiter()])
```

Only code composing a chain **by hand** needs the request function, and then it is the
`.middleware` field:

```julia
wrapped = SessionMiddleware(store = store).middleware(handler)
```

The type is not exported, so spell it `Nitro.LifecycleMiddleware` if you construct one:

```julia
serve(app, middleware = [Nitro.LifecycleMiddleware(
    middleware  = handle -> (req -> handle(req)),
    on_startup  = () -> @info("up"),
    on_shutdown = () -> @info("down"))])
```

# Ordering, and the idempotency requirement

Startup runs route-owned entries (declared via `path`/`urlpatterns`) before serve-owned ones
(declared via `serve(middleware = ...)`), each in registration order. Teardown is the exact
reverse — **LIFO**, matching Spring's `SmartLifecycle`, OTP supervisors and `defer`/`atexit`.
So a middleware may rely on anything registered before it still being up during its own
`on_shutdown`. The `on_stopped` broadcast visits the entries in that same LIFO order, and it begins
only after every `on_shutdown` has returned.

**Which task runs `on_startup`.** Outside a REPL, when thread 1 is the interactive thread (the
default `julia -t N` layout), `serve` runs the startup broadcast on one task of the default pool
and waits for it, so a supervisor's `SIGTERM` never finds thread 1 compiling a hook (#824). In a
REPL, and when every thread is a default one (`--threads=1`, `--threads=N,0`), the hooks run on
the task that called `serve`. Either way they run one after another, in the order above. Outside a
REPL a hook therefore does not run on the calling task. It cannot read that task's task-local
storage. An `@async` it starts, or a `Timer(cb)`, stays on a default-pool thread rather than on
thread 1. A lock that the caller of `serve` holds deadlocks the hook if the hook takes it. In a
script that calls `Base.exit_on_sigint(false)`, Ctrl-C during start-up waits for the hooks to return
instead of interrupting one that hangs.

The one exception is **promotion**: hand the *same* object to both `serve(middleware = ...)`
and a route, and route ownership wins — it moves to the end of the route-owned half. Since
`terminate()` unwinds the serve-owned half first and the route-owned half second, a promoted
object is torn down **after every serve-owned entry** — including ones that started *before* it,
which LIFO would have torn down after it. For that object, in that one cycle, the guarantee above
is inverted: middleware it was registered after may already be down when its own `on_shutdown`
runs. Later cycles are settled, because `terminate()` clears only the serve-owned half. See
`register_route_lifecycle!` (`src/routerhof.jl`).

**The hooks must be idempotent across a `serve(); terminate(); serve()` cycle.** Route-owned
entries are registered once and survive `terminate()`, so a second `serve()` calls `on_startup`
again on the same object. A hook that spawns unconditionally leaks one task per restart. Give
each activation its own state and have `on_shutdown` retire it — see `_janitor`
(`src/middleware/janitor.jl`) for the per-activation token every periodic janitor in Nitro shares,
or `AccessLog` for the per-activation run struct.

A hook that throws is logged and swallowed, and the rest of the sequence still runs — see
[`startup`](@ref), [`shutdown`](@ref) and [`stopped`](@ref). Ctrl-C is the one throw that is not discarded: the
sequence still runs to completion, and `serve()`/`terminate()` then re-raise the interrupt
once (#185). A failure of Nitro's own hook runner, past the catch around the hook, no longer
skips the hooks after it either (#892): the rest of the sequence runs (on the way down, the
listener close and every `on_stopped` too), and `serve()`/`terminate()` then raise the first such
failure. If an interrupt is being re-raised, it is raised instead and the failure is logged.
"""
struct LifecycleMiddleware{M<:Function, S<:Union{Function,Nothing}, D<:Union{Function,Nothing},
                           P<:Union{Function,Nothing}}
    # The middleware function itself (handles incoming requests)
    middleware :: M
    # A hook that's called when the server starts up (optional)
    on_startup :: S
    # A hook that's called when the server is shutdown, before the drain (optional)
    on_shutdown :: D
    # A hook that's called after the listener has closed and the drain is over (optional, #161)
    on_stopped :: P
end

# Parameterized on the four functions' types (#719), so a `serve(middleware = (…))` tuple holding
# one is concrete: the global fold reaches `.middleware` without a dynamic call, and `serve` can take
# the hooks' pointers in a trimmed build (`serve_lifecycle_entry`, src/routeendpoint.jl). The bare
# name is still the type every `isa` and `Vector{LifecycleMiddleware}` means.
LifecycleMiddleware(; middleware::Function, on_startup::Union{Function,Nothing} = nothing,
                    on_shutdown::Union{Function,Nothing} = nothing,
                    on_stopped::Union{Function,Nothing} = nothing) =
    LifecycleMiddleware(middleware, on_startup, on_shutdown, on_stopped)
# The three-field positional form the struct had before `on_stopped` (#161), so adding the hook
# changes no existing constructor call.
LifecycleMiddleware(middleware::Function, on_startup::Union{Function,Nothing},
                    on_shutdown::Union{Function,Nothing}) =
    LifecycleMiddleware(middleware, on_startup, on_shutdown, nothing)

# SECURITY (#307): the default `show` prints each closure WITH its captures -- `repr` of a closure
# is `var"#3#4"{String}("the-key")` -- and every `LifecycleMiddleware` Nitro builds closes over a
# config, a store or a secret. `@info … middleware = mw` would publish them. Print the shape only.
# (`dump` still walks raw fields; that is explicit introspection, not accidental disclosure.)
function Base.show(io::IO, lm::LifecycleMiddleware)
    print(io, "LifecycleMiddleware(on_startup = ", lm.on_startup === nothing ? "nothing" : "<hook>",
          ", on_shutdown = ", lm.on_shutdown === nothing ? "nothing" : "<hook>",
          ", on_stopped = ", lm.on_stopped === nothing ? "nothing" : "<hook>", ")")
end
Base.show(io::IO, ::MIME"text/plain", lm::LifecycleMiddleware) = show(io, lm)

# Report an interrupt caught by `startup`/`shutdown`, and hand it back to the broadcast site.
#
# Logged HERE, once per occurrence, because a broadcast re-raises only the FIRST one it collects:
# an interrupt from a later hook in the same sequence would otherwise vanish completely. No
# backtrace — an interrupt's stack is wherever the signal happened to land, which says nothing
# about the hook. One shared site so the two callers' wording cannot drift apart.
function _report_interrupt(e::InterruptException, which::String)
    @warn "Nitro: interrupt during LifecycleMiddleware.$which — the rest of the lifecycle " *
          "sequence still runs, then the interrupt is re-raised."
    return e
end

"""
    startup(lf::LifecycleMiddleware) -> Union{Nothing, InterruptException}

Run `lf.on_startup` if it has one. Called by `serve()` for every registered
[`LifecycleMiddleware`](@ref); apps do not normally call it.

A `nothing` hook is a no-op. A **throwing** hook is logged and swallowed, never rethrown: one
middleware failing to start must not abort the server and leave the middlewares already started
without their paired `on_shutdown`. The hook's own return value is discarded — `startup` returns
`nothing`, or the interrupt described below.

`InterruptException` is the one exception that is neither swallowed nor rethrown here: it is
**deferred**. `startup` logs it and *returns* it, and `startserver` (`src/core/lifecycle.jl`)
finishes broadcasting over the remaining hooks, unwinds them (each hook's `on_shutdown` and
`on_stopped`; the listener has not opened yet, #799), and re-raises the interrupt once. Ctrl-C
during startup is honored without stranding the sequence (#185).

If Nitro's own runner fails past this catch (a bug in Nitro, not in the hook), the hooks after it
still start, and `serve()` raises the first such failure once they all have, after unwinding them
(#892).

!!! note "Why not `e isa InterruptException && rethrow()`"
    That idiom (`src/utilities/misc.jl`, `src/middleware/janitor.jl`) is for *leaf* catch-alls,
    where rethrowing kills one operation and nothing else. `startup`/`shutdown` are *sequencers*,
    broadcast over every registered hook, so an escape from this frame abandons the rest of the
    sequence — on the teardown path it would skip `close(service)` outright and leave the server
    listening. Same intent, different mechanism: report and defer instead of rethrowing in place.

A hook that `fetch`es an interrupted task raises `TaskFailedException`, not `InterruptException`,
and is deliberately **not** unwrapped — the same narrowness the leaf idiom has.
"""
function startup(lf::LifecycleMiddleware)::Union{Nothing,InterruptException}
    isnothing(lf.on_startup) && return nothing
    try
        lf.on_startup()
    catch error
        error isa InterruptException && return _report_interrupt(error, "on_startup")
        # `loggable`, never the hook's exception (#651): the worker hook's boot sweep rethrows a
        # store's database error, whose `.cause` can quote a task row. Same in `shutdown` below.
        @error "Error in LifecycleMiddleware.on_startup: " exception=(loggable(error), catch_backtrace())
        _trimmed_failure("LifecycleMiddleware.on_startup", error)  # a trimmed build drops the record (#846)
    end
    # NOT the hook's value. The docstring has always said it is discarded, but this frame used to
    # return it anyway — `_janitor`'s `on_startup` hands back a `Task`, which leaked through here
    # into a slot that now means "was this hook interrupted?".
    return nothing
end

"""
    shutdown(lf::LifecycleMiddleware) -> Union{Nothing, InterruptException}

Run `lf.on_shutdown` if it has one. Called by `terminate()` for every registered
[`LifecycleMiddleware`](@ref), in the reverse of startup order; apps
do not normally call it.

A `nothing` hook is a no-op. A **throwing** hook is logged and swallowed, never rethrown — one
middleware failing to stop must not prevent the rest from being torn down. The hook's own return
value is discarded.

`InterruptException` is **deferred** the same way [`startup`](@ref) defers it: `shutdown` logs it
and returns it, and `terminate()` completes **both** shutdown broadcasts, clears the serve-owned
lifecycle list, closes the listener — escalating an interrupted drain to
a force-close — runs the [`stopped`](@ref) broadcast, and only then re-raises it. If more than one hook is interrupted, each is logged
and the first is re-raised; the rest are dropped, since an `InterruptException` carries nothing to
tell them apart (#185).

If Nitro's own runner fails past this catch (a bug in Nitro, not in the hook), the rest of the
teardown still runs, the listener close and every `on_stopped` included, and `terminate()` raises
the first such failure at its end. An interrupt being re-raised wins, and the failure is logged
(#892).
"""
function shutdown(lf::LifecycleMiddleware)::Union{Nothing,InterruptException}
    isnothing(lf.on_shutdown) && return nothing
    try
        lf.on_shutdown()
    catch error
        error isa InterruptException && return _report_interrupt(error, "on_shutdown")
        @error "Error in LifecycleMiddleware.on_shutdown: " exception=(loggable(error), catch_backtrace())
        _trimmed_failure("LifecycleMiddleware.on_shutdown", error)  # a trimmed build drops the record (#846)
    end
    return nothing  # not the hook's value — see `startup`
end

"""
    stopped(lf::LifecycleMiddleware) -> Union{Nothing, InterruptException}

Run `lf.on_stopped` if it has one. Called by `terminate()` for every registered
[`LifecycleMiddleware`](@ref), in the same LIFO order as [`shutdown`](@ref), **after** the
listener has closed and the drain is over (#161); apps do not normally call it.

The contract is `shutdown`'s: a `nothing` hook is a no-op, a throwing hook is logged and
swallowed, the hook's value is discarded, and an `InterruptException` is logged and *returned*,
so `terminate()` finishes the broadcast before re-raising it. A failure of Nitro's own runner
skips no later `on_stopped` hook either: `terminate()` raises it once they have all run (#892).
"""
function stopped(lf::LifecycleMiddleware)::Union{Nothing,InterruptException}
    isnothing(lf.on_stopped) && return nothing
    try
        lf.on_stopped()
    catch error
        error isa InterruptException && return _report_interrupt(error, "on_stopped")
        @error "Error in LifecycleMiddleware.on_stopped: " exception=(loggable(error), catch_backtrace())
        _trimmed_failure("LifecycleMiddleware.on_stopped", error)  # a trimmed build drops the record (#846)
    end
    return nothing  # not the hook's value — see `startup`
end


# ─── Lazy Request Accessors ───────────────────────────────────────────

# The request's own type is a parameter (#460): `HTTP.Request` is a `UnionAll` over its body type,
# so a field declared `::HTTP.Request` was abstract, and every accessor below (`pathparams`,
# `queryvars`, `headers`, the body readers) dispatched on it at run time. Julia 1.13 hid that
# where it inlined the param binder's strategies into the parser and forwarded the concrete
# request through the `LazyRequest` it had just built; where it did not inline, and on 1.14, the
# call was dynamic, and `juliac --trim` rejects it. Every `::LazyRequest` signature still matches.
struct LazyRequest{R<:HTTP.Request}
    req::R
end

LazyRequest(; request::HTTP.Request) = LazyRequest(request)

function Base.getproperty(request::LazyRequest, sym::Symbol)
    if sym === :request
        return getfield(request, :req)
    end
    return getfield(request, sym)
end

# ── Per-request accessor cache (#38) ──────────────────────────────────────────
#
# `pathparams`, `queryvars` and `headers` were the only request accessors with no
# memoization: each one re-decoded and rebuilt its whole `Dict` on every call, and the
# param binder calls them once *per bound parameter*, so a handler with three query
# params re-parsed the same unchanged target three times. `getjson`/`getform` have
# been memoized all along; this closes the gap.
#
# Deliberately reaches `getfield(req, :context)` — the raw `HTTP.RequestContext` —
# rather than `req.context`. The property accessor calls `_request_context_metadata!`,
# which *creates* the backing `Dict{Symbol,Any}` on first touch, so a plain cache
# probe would allocate the very thing it is trying to save. `RequestContext`'s own
# `haskey`/`getindex`/`setindex!` short-circuit on `metadata === nothing`, so a miss
# on an untouched request costs nothing.
#
# `haskey` + `getindex` rather than `get(ctx, key, nothing)` so a legitimately-cached value
# is never confused with a miss.
#
# `pathparams` is the one accessor that must NOT cache a `nothing`. It reads
# `req.context[:params]`, a slot the ROUTER fills -- and middleware runs *before* the router.
# A pre-router read -- a guard doing `getparams(req)["user_id"]`, or anything touching `payload(req)`,
# which merges path params in -- would otherwise memoize `nothing` for the rest of the request,
# and the path binder would then index into `nothing` and turn every parameterized route into
# a 500. "Unrouted" is a transient state of the request, not a property of it, so it is
# returned uncached until the router has actually run.
#
# `payload(req)` needs its own handling on top of this and does not get it for free here: it
# merges a *copy* of the params, so refusing to cache the `nothing` is not enough to keep its
# merged map correct. `Core.request_input` carries that rule.
#
# Note also that the FIRST non-`nothing` value wins for the rest of the request. Nothing
# rewrites `req.context[:params]` after the router has set it -- there is one `NitroRouter`
# per `App` and routers do not nest -- but a future layer that did would not be
# picked up here.
#
# A throwing builder caches nothing and rethrows on the next touch. That is correct and
# load-bearing: `queryvars` raises `ValidationError` on malformed percent-encoding, and
# a memoized *value* would be the wrong shape for an error the caller turns into a 400.
const REQUEST_PATHPARAMS_CACHE_KEY = :__nitro_request_pathparams
const REQUEST_QUERY_CACHE_KEY      = :__nitro_request_query
const REQUEST_HEADERS_CACHE_KEY    = :__nitro_request_headers
const REQUEST_MULTIPART_CACHE_KEY  = :__nitro_request_multipart

@inline function request_cache!(builder::Function, req::HTTP.Request, key::Symbol)
    ctx = getfield(req, :context)
    haskey(ctx, key) && return ctx[key]
    value = builder()
    ctx[key] = value
    return value
end

# Percent-decoding happens exactly ONCE, here at the boundary where the raw request becomes a
# map. Everything downstream — `parseparam`, `parsetype`, `struct_builder` — is pure type
# conversion and must never unescape again.
#
# The two sources arrive in *different* states, which is why only one of them decodes:
#   - The router (`src/routetree.jl`) takes each parameter from the segment as split, without
#     unescaping, so path parameters are still encoded and this accessor owes them the single
#     decode. Pinned by `test/route_tree_differential_tests.jl`.
#   - `URIs.queryparams` already decodes, so `queryvars` must NOT decode again (#70).
#
# `:params` is absent for a request that never went through the router, and
# callers (`Core.merge_request_input!`, `payload(req)`) rely on that passthrough — so the `nothing`
# is preserved rather than normalized to an empty Dict.
#
# Inference NARROWS here: `:params` is read from a `Dict{Symbol,Any}` metadata table and infers
# `Any`, while this returns `Union{Nothing,Dict{String,String}}`. `raw_pathparams[name]` in
# `create_param_parser` therefore infers `String` instead of `Any` — one dynamic dispatch fewer
# on the request path, not a new instability. Do not "restore" the old shape.
#
# The decode cannot be done in place, so a value that needs one costs a new Dict (see #558 below
# for the values that do not) — but the map is built ONCE per request and cached by the
# `pathparams` wrapper below (#38), which makes `getparams(req)` a live handle rather than a
# snapshot: mutating it is visible to every later read. Treat it as read-only and
# use `req.context` to pass values down a request. `getjson`/`getform` have always behaved
# this way; this accessor and `queryvars` were the outliers.
#
# `URIs.unescapeuri` THROWS on a malformed escape (`EOFError` for a trailing "%", `ArgumentError`
# for "%ZZ"). That is client input, so it must be a 400 -- and the decode now runs here, outside
# `parseparam_checked`, which is what used to convert it. Wrapping it keeps #18's guarantee that
# a malformed scalar param is a client error rather than a 500 with a logged backtrace.
# The offending value is deliberately not interpolated: `.msg` is app-reachable and a path
# segment can carry a token.
# The decode failure itself IS attached as `.cause`. Unlike the body and scalar wrap sites this one
# carries almost nothing -- `unescapeuri` fails inside `parse(UInt8, "ZZ"; base=16)` (the two hex
# digits) or as a message-free `EOFError` -- but the rule is uniform: since #130 none of `showerror`,
# `show` or `JSON.lower` renders a cause by default, at any of the four sites that attach one.
#
# Most segments carry no escape, and `unescapeuri` returns a value with no `%` unchanged, so for
# them the decoded map has exactly the router's contents. That map is returned AS the decoded one
# instead of copied pair by pair -- a second `Dict` per parametrized request, 576 bytes for one
# parameter (#558). It is the router's own per-request `PathParams` (`Types.route_lookup` builds a
# fresh one per call), so `getparams(req)` and `req.context[:params]` are then the same object; the
# read-only rule above covers both. Never an empty one: an exact route's params are the shared
# `Types.EMPTY_PARAMS`, which the router does not store but which must not reach an app as a
# mutable handle if it ever were.
#
# The `isa PathParams` test is the boundary where the router's map becomes typed. It is read out
# of the `Dict{Symbol,Any}` metadata table, so before it every use of the map
# below was a dynamic call: iterating it, the decode, the UTF-8 check, the store and both error
# messages, 36 `juliac --trim` errors on every route with a path parameter
# (docs/design/juliac-trim.md §3.5). Every writer of `:params` Nitro knows stores a `PathParams`:
# the router's terminal (`_dispatch_resolved`, `_route_call`), from `_gethandler`. Anything else was put there by
# application code, and `_pathparams_foreign` decodes it as before.
function _pathparams_uncached(req::HTTP.Request)
    raw = Base.get(req.context, :params, nothing)
    raw === nothing && return nothing
    raw isa PathParams || return _pathparams_foreign(raw)
    !isempty(raw) && _pathparams_verbatim(raw) && return raw
    return _decode_pathparams(raw)
end

# A `:params` that is not the router's `PathParams`: a middleware that wrote its own map. It is decoded
# the way it always was, through the same loop, but with a dynamic call that only this request
# pays. A trimmed image refuses it instead (`_trimmed()` folds this branch away there): that call
# is the one the boundary above exists to remove.
@noinline function _pathparams_foreign(@nospecialize(raw))
    _trimmed() && throw(ArgumentError("Nitro: req.context[:params] holds a value that is not a Dict{String,String}"))
    return _decode_pathparams(raw)
end

function _decode_pathparams(raw)
    decoded = Dict{String,String}()
    for (k, v) in raw
        value = try
            URIs.unescapeuri(v)
        catch e
            e isa InterruptException && rethrow()
            throw(ValidationError("Malformed percent-encoding in path parameter '$k'", e))
        end
        # `unescapeuri` does not validate what the bytes decode TO: "%80" yields an invalid
        # UTF-8 `String` with no error. Nothing downstream throws on it — it propagates all the
        # way into the response, and `Res.json` will happily emit a body containing that raw byte -- an invalid
        # UTF-8 body. Refusing it here is the boundary declining to admit a value the framework
        # would go on to serialize incorrectly. `queryvars` applies the identical rule.
        isvalid(value) || throw(ValidationError("Invalid UTF-8 in path parameter '$k'"))
        decoded[k] = value
    end
    return decoded
end

# True when decoding would change nothing and refuse nothing: no value carries a `%`, and every
# value is already valid UTF-8 (a raw byte >= 0x80 in the target arrives undecoded and still has
# to be refused). Anything else takes the copying loop above, which owns both error messages.
function _pathparams_verbatim(raw::Dict{String,String})
    for v in values(raw)
        (occursin('%', v) || !isvalid(v)) && return false
    end
    return true
end
# Upper bound on how much of a client-supplied query-parameter NAME may be echoed into a
# `ValidationError.msg`, which is reachable from the `@debug` line in `handlerequest` (#72).
# Same shape as `MAX_REGEX_PARAM_LENGTH` in `src/utilities/misc.jl`: a cap defined beside the
# guard it serves, so the reason travels with it.
const MAX_QUERY_KEY_REPORT = 64

# The raw (still percent-encoded) query of a request-target: everything after the first `?`, up
# to a `#` -- RFC 3986's delimiting, which is what `URIs.URI(target).query` returned, but without
# parsing the authority. An absolute-form target with a malformed authority
# (`GET http://h:abc/items?a=1`) is ROUTED -- HTTP.jl's router never parses the authority -- yet
# `URIs.URI` throws on it, so every route that read its query answered a 500 with a logged
# backtrace (#326).
function _target_query(target::AbstractString) :: String
    i = findfirst(c -> c === '?' || c === '#', target)
    (i === nothing || target[i] === '#') && return ""
    rest = SubString(target, nextind(target, i))
    j = findfirst(==('#'), rest)
    return j === nothing ? String(rest) : String(SubString(rest, 1, prevind(rest, j)))
end

# Same guard, same reason: `URIs.queryparams` decodes internally and throws on a malformed
# escape, so `?q=%ZZ` was a 500 here too (pre-existing -- this accessor's decode was never
# inside `parseparam_checked` either). Both accessors now owe their caller a well-formed map
# or a `ValidationError`; neither leaks a raw decode failure into the server-error path.
# Same `.cause` rule as `pathparams` above (#130): attached, never rendered by default.
function _queryvars_uncached(req::HTTP.Request)
    # No URI parse, so nothing here can fail on the shape of the target itself (#326); the
    # guard below covers what can -- the percent-decoding of the query.
    query = _target_query(req.target)
    # Before the parse, and outside the guard: too many fields is a refused request (#327).
    Util.BodyParsers._check_field_count(query, "The query string")
    vars = try
        URIs.queryparams(query)
    catch e
        e isa InterruptException && rethrow()
        throw(ValidationError("Malformed percent-encoding in query string", e))
    end
    # Same UTF-8 rule as `pathparams` — the two accessors must not disagree about what counts
    # as a well-formed value, which is the whole point of #70.
    for (k, v) in vars
        isvalid(v) && continue
        # #132: unlike `pathparams`, whose `k` is a ROUTE-DECLARED name, this key is
        # percent-decoded client input -- and `.msg` is on a log path since #72
        # (`@debug "Request rejected (400 Bad Request)" message=error.msg`). Interpolating it
        # raw let `?a%0AFAKE=%80` put a literal newline into a log field.
        #
        # `repr` rather than `isvalid(k)`: a control character IS valid UTF-8, so a UTF-8 check
        # alone leaves the newline. `repr` escapes control characters and invalid bytes alike,
        # which makes the escaping a property of this boundary rather than of whichever logger
        # the app happened to install -- `ConsoleLogger` escapes through `show` today, a
        # structured JSON logger interpolating the value need not. The cap bounds how much one
        # request can write into one log line; a key that long is not a useful diagnostic anyway.
        name = ncodeunits(k) > MAX_QUERY_KEY_REPORT ? "(name too long)" : repr(k)
        throw(ValidationError("Invalid UTF-8 in query parameter $name"))
    end
    return vars
end
# HTTP.jl v2 canonicalizes header field names to Title-Case (e.g. "Content-Type").
# Header names are case-insensitive per RFC 9110, and downstream consumers (the
# `Header` extractor's `struct_builder`, cookie lookups) match against lowercase
# keys, so normalize to lowercase here for stable, case-insensitive access.
_headers_uncached(req::HTTP.Request) = Dict(lowercase(String(k)) => String(v) for (k, v) in req.headers)

# The cached public accessors. The return annotations are not decoration: the cache
# round-trips through a `Dict{Symbol,Any}`, so without them every cached read would come
# back as `Any` and hand back the type instability #37 just removed from this path.
function pathparams(req::HTTP.Request) :: Nullable{Dict{String,String}}
    ctx = getfield(req, :context)
    haskey(ctx, REQUEST_PATHPARAMS_CACHE_KEY) &&
        return ctx[REQUEST_PATHPARAMS_CACHE_KEY] :: Dict{String,String}
    decoded = _pathparams_uncached(req)
    # See the note above: `nothing` here means the router has not run yet, so caching it
    # would poison every later read on this request.
    decoded === nothing && return nothing
    ctx[REQUEST_PATHPARAMS_CACHE_KEY] = decoded
    return decoded
end

queryvars(req::HTTP.Request) =
    request_cache!(req, REQUEST_QUERY_CACHE_KEY) do
        _queryvars_uncached(req)
    end :: Dict{String,String}

headers(req::HTTP.Request) =
    request_cache!(req, REQUEST_HEADERS_CACHE_KEY) do
        _headers_uncached(req)
    end :: Dict{String,String}

jsonbody(req::HTTP.Request; kwargs...) = json(req; kwargs...)
formbody(req::HTTP.Request)           = formdata(req)
textbody(req::HTTP.Request)           = text(req)
# Parsed once per request (#539) and shared by every reader: `getfiles`, `getpost`, `payload`,
# and the `Files{…}` and `MultipartForm{T}` extractors -- so a handler binding two of them reads
# and copies the upload once, not once per parameter. The parts' bytes are therefore shared
# too; a binder, `getfiles` or `getpost` hands out its own containers, never the cached ones. `multipart(req)` stays
# the uncached parser.
multipartbody(req::HTTP.Request) =
    request_cache!(req, REQUEST_MULTIPART_CACHE_KEY) do
        multipart(req)
    end :: Dict{String, Union{FormFile, Vector{FormFile}, String, Vector{String}}}

pathparams(request::LazyRequest) = pathparams(request.req)
queryvars(request::LazyRequest) = queryvars(request.req)
headers(request::LazyRequest) = headers(request.req)

jsonbody(request::LazyRequest; kwargs...) = jsonbody(request.req; kwargs...)
formbody(request::LazyRequest) = formbody(request.req)
textbody(request::LazyRequest) = textbody(request.req)
multipartbody(request::LazyRequest) = multipartbody(request.req)

# ─── Routing ──────────────────────────────────────────────────────────

"""
    RouteDefinition

One route, as returned by `path`: the `pattern` (already converted from the Django-style
`<int:id>` to the router's `{id}` form), the `handler`, the HTTP `methods` it answers, an
optional reverse-lookup `name` (see `url`), optional route `middleware`, the `type_hints`
parsed from the pattern's converters (`<int:id>` → `id => Int`), and the `cookie_names`,
`claims_unauthorized` and `claims_denied` options `path` takes.

A `RouteDefinition` registers nothing on its own. Pass it to `urlpatterns`, or collect several
in a `Vector` and prefix them with `include_routes`.
"""
@kwdef struct RouteDefinition
    pattern::String
    handler::Function
    methods::Vector{String} = String[]
    name::Nullable{String} = nothing
    middleware::Nullable{Vector} = nothing
    type_hints::Dict{Symbol, Type} = Dict{Symbol, Type}()
    # `path(…; cookie_names = (param = "cookie-name",))`, as a parameter => cookie name map (#988).
    cookie_names::Dict{Symbol, String} = Dict{Symbol, String}()
    # `path(…; claims_unauthorized, claims_denied)`: this route's `Claims{T}` denial factories, in
    # place of the `App`'s (#988). `nothing` defers to the `App`.
    claims_unauthorized::Nullable{Function} = nothing
    claims_denied::Nullable{Function} = nothing
end

"""
    NamedRoute

What `url` needs to reverse a named route: the full registered `path` (`{param}` placeholders)
and the converter `type_hints` a value must satisfy to fill each one (#328). Internal.

`literals` and `params` are `path` split once, at registration (#557): `literals[i]` is the text
in front of placeholder `params[i]`, and `literals[end]` the text after the last one, so `url`
joins pieces instead of running a regex `replace` over the pattern per call. Both are derived
from `path`, so equality and hashing leave them out.
"""
struct NamedRoute
    path::String
    type_hints::Dict{Symbol, Type}
    literals::Vector{String}
    params::Vector{Symbol}
end

Base.:(==)(a::NamedRoute, b::NamedRoute) = a.path == b.path && a.type_hints == b.type_hints
Base.hash(r::NamedRoute, h::UInt) = hash(r.type_hints, hash(r.path, hash(:NamedRoute, h)))

RouteDefinition(pattern::String, handler::Function, methods::Vector{String}, name, middleware, type_hints) =
    RouteDefinition(; pattern, handler, methods, name, middleware, type_hints)

RouteDefinition(path::String, method::String, handler::Function, middleware::Vector{Function}, name::Nullable{String}) =
    RouteDefinition(; pattern=path, handler, methods=[method], name, middleware, type_hints=Dict{Symbol, Type}())

"""
    RouteMiddleware

One route's middleware, as `ctx.service.custommiddleware` stores it: `(router-level,
route-level)`, each present or absent (#76).

The field used to be declared `CopyOnWriteDict{Tuple}`. Unparameterized `Tuple` is **abstract**,
so `buildmiddleware`'s destructure (src/routerhof.jl) inferred `Any` in both slots — followed by
two `append!` calls on values of unknown type. At the time that was not a once-per-route cost:
any pipeline with global middleware — `serve(middleware = [...])`,
`internalrequest(...; middleware = [...])`, and every `revise=:lazy|:eager` session — ran
`buildmiddleware` on **every request, forever** (#68). So it was steady-state dynamic dispatch
on the hot path for the normal production configuration, which is what put it under the "no
`Any` in the request hot path" rule rather than under cosmetics. (Since #255 every pipeline
caches its chains, and since #718 `buildmiddleware` runs once per route, at registration — the
narrowing still stands, it is just off the request path now.)

Exactly two shapes are ever stored, from the only two write sites, and both go through
`publish_route_middleware!`:

  - `register_route` (src/routing.jl)      → `(nothing, route middleware)`
  - `(inner::InnerRouter)` (src/routerhof.jl) → `(router middleware, route middleware)`

Naming that type also **enforces the 2-arity**, which `Tuple` left entirely unchecked — a
three-slot or one-slot write is now a conversion error at the publish site instead of a
`MethodError` inside the destructure on some later request. That is a correctness property, and
it is worth more here than the inference is.

!!! note "What did NOT change: storage layout"
    `RouteMiddleware` is itself non-concrete — `isconcretetype` and `Base.allocatedinline` are
    both `false`, because each slot is a `Union` — so `Dict{String,RouteMiddleware}` still
    stores boxed values, exactly as `Dict{String,Tuple}` did. The win is entirely at the
    destructure, which is what the benchmark and `test/custommiddleware_tests.jl` measure. Do
    not read this narrowing as an inline-storage change; it is not one.

See [`NO_ROUTE_MIDDLEWARE`](@ref) for the lookup default.
"""
const RouteMiddleware = Tuple{Nullable{Vector{Function}}, Nullable{Vector{Function}}}

"""
    NO_ROUTE_MIDDLEWARE

The `get` default for a route absent from `custommiddleware` — "no middleware of either kind".

!!! note "#76's issue body is wrong about why this exists, and the correction is worth keeping"
    It argues that `get(table, key, (nothing, nothing))` would infer a `Union`, because
    `Tuple{Nothing,Nothing}` "is not a subtype of the pair type". **Julia's tuple types are
    covariant**, so `Tuple{Nothing,Nothing} <: RouteMiddleware` is in fact true, and a bare
    literal default infers exactly the same
    `Tuple{Union{Nothing,Vector{Function}}, Union{Nothing,Vector{Function}}}` this constant
    does. Measured, not argued. The narrowing's real win is the other end — before #76 the
    same destructure inferred `Tuple{Any, Any}`.

What the constant is still worth: it pins the miss path to whatever
[`RouteMiddleware`](@ref) is *declared* to be, rather than to a literal that happens to be a
subtype of today's declaration. Narrow the pair further later — say, to non-optional slots —
and a `(nothing, nothing)` literal would quietly widen the lookup's inferred type back out
while every test stayed green; this cannot, because it would stop constructing.
"""
const NO_ROUTE_MIDDLEWARE = RouteMiddleware((nothing, nothing))

"""
    ChainKey

A [`ChainCache`](@ref) key: `(method, route path)` — the same two strings `genkey` joins into
`"METHOD|path"` for `custommiddleware`, kept apart (#250).

Joining them was the one allocation a cache hit paid: a fresh `String` per request, on every
app with per-route middleware. Both halves already exist as strings when `compose` needs the key
— `req.method` (or the literal `"GET"` for an auto-`HEAD` leaf) and HTTP.jl's stored `Leaf.path`
— so a tuple of them costs nothing to build, and hashing it hashes the same bytes the joined
string would have.

Not a collision fix, and not claimed as one: `("A|/b", "/c")` and `("A", "/b|/c")` are distinct
here but join to the same `genkey`, and the chain cached under either is still *composed* from
`custommiddleware[genkey(...)]`. That needs a method containing `|` — a legal HTTP token
character that no real method uses — and it predates this key.
"""
const ChainKey = Tuple{String, String}

"""
    ChainCacheState(source, chains)

One generation of a [`ChainCache`](@ref): the `custommiddleware` snapshot `source`, and the
composed chains built **from that snapshot**. Immutable, so a reader that loaded it can never see
a chain paired with the wrong table.
"""
struct ChainCacheState
    source :: Dict{String, RouteMiddleware}
    chains :: Dict{ChainKey, Function}
end

"""
    ChainCache()

One pipeline's looked-up route chains (#255). `compose` (src/routerhof.jl) creates one per
pipeline, so it lives exactly as long as the pipeline does: the server's lifetime under `serve`,
one call under `internalrequest`.

Since #718 a chain is folded once, at registration, and shared by every pipeline (a
`RouteEndpoint`, recorded in `service.route_chains`); a route with no middleware of its own caches
`NO_ROUTE_CHAIN`. What this cache saves is the per-request lookup: the `genkey` string and two table
reads. It was a cache of folds when each pipeline folded its own chains.

# Why per pipeline, and why that makes the key complete

Before #718 a chain was `foldlayers(handler, router mw, route mw)`, with `handler` baking in
`catch_errors`/`show_errors`/`serialize` for one pipeline's lifetime and the other two coming from
one `custommiddleware` snapshot. So *(this pipeline, that snapshot, method, path)* determined the
chain, and a cache owned by the pipeline and stamped with the snapshot was complete **by
construction**. It still is: the recorded chain is now a function of *(that snapshot, method,
path)* alone. (Global middleware is no longer part of a cached chain: since #291 it wraps route
selection itself, folded once per pipeline.)

The `App`-wide `middleware_cache` this replaced had to rebuild that completeness argument in its
key, and could not: `cachetag` carried the three serializer booleans (#79), but global
middleware has no stable identity to key on, so every pipeline *with* global middleware —
`serve(middleware = [...])`, every `revise=:lazy|:eager` session — could not cache at all and
rebuilt its chain on every request, forever. Per-call tokens in a shared key would have fixed that
for `serve` and leaked an entry per `internalrequest` call; a pipeline-owned cache is thrown away
with the pipeline instead.

# Invalidation is a read-time check, not a write-time one

[`cached_chain`](@ref) returns a chain only when the stored generation's `source` is the **very
object** (`===`) the request just snapshotted. Every `publish!` to `custommiddleware` allocates a
new table, so after any registration no earlier chain can be served — there is nothing to
delete, and no ordering between the registration and a racing warmup to get right. That replaced
two mechanisms and a proof: publish-then-`delete!` in `publish_route_middleware!` (#71) and
`cache_if_current!`'s lock-ordering argument (#81).

The identity compare is sound because both sides are live when it runs: the state holds its
`source`, and the request holds its snapshot, so neither address can be reused by a new table.

# Why the world age is NOT part of the stamp

Composing a chain *calls* each middleware factory, so it is fair to ask whether a Revise edit to a
factory — which redefines its method without re-running `urlpatterns` — needs to invalidate the
cache. Under `serve` it cannot matter: a new task inherits its parent's world age, so every
request task runs in the world the listener was started in, and `compose` dispatches factories in
that fixed world whether it caches or not. Measured on the pre-#255 code, which recomposed on
every request: an edited factory served the old middleware under `serve` all the same.
(`ReviseHandler`'s `invokelatest` sits *inside* the chain, which is why edits to functions the
middleware calls do take effect — and still do, since the chain calls them by name.)

A world stamp was tried during #255's review and removed: it changed nothing under `serve`,
recomposed on every world bump in REPL- and test-driven pipelines, and leaned on the internal
`Base.tls_world_age`.

`internalrequest` rebuilds its pipeline per call, so it no longer reuses a chain across calls. It
already pays ~12 µs of pipeline construction per call; one fold on top is noise.
"""
mutable struct ChainCache
    @atomic state :: ChainCacheState
    const lock    :: Base.ReentrantLock
end

# Every new cache starts from this one shared state. Its `source` is a `Dict` no
# `custommiddleware` snapshot can ever be `===` to — each `CopyOnWriteDict` allocates its own —
# so an empty cache misses on every request until the first `cache_chain!`, which never writes
# into a state it did not just allocate. Sharing it rather than allocating per cache matters
# because `internalrequest` builds a pipeline, and so a cache, on every call: 3 allocations
# each, on apps with no per-route middleware that will never use the cache at all.
const EMPTY_CHAIN_STATE = ChainCacheState(Dict{String, RouteMiddleware}(), Dict{ChainKey, Function}())

ChainCache() = ChainCache(EMPTY_CHAIN_STATE, Base.ReentrantLock())

"""
    cached_chain(c::ChainCache, source::Dict{String,RouteMiddleware}, key::ChainKey) -> Union{Function, Nothing}

The chain cached for `key` **in the generation built from `source`**, or `nothing`. One
acquire-load, then a lookup on a table no writer mutates — allocation-free, which
test/middleware_cache_tests.jl pins (#250).

`source` must be the `custommiddleware` snapshot the caller takes for this request. A chain
cached under any other generation is not returned, however recently it was cached — that check
is the entire staleness guarantee, see [`ChainCache`](@ref).
"""
@inline function cached_chain(c::ChainCache, source::Dict{String, RouteMiddleware}, key::ChainKey)
    state = @atomic :acquire c.state
    state.source === source || return nothing
    return get(state.chains, key, nothing)
end

"""
    cache_chain!(c::ChainCache, table::CopyOnWriteDict{RouteMiddleware},
                 source::Dict{String,RouteMiddleware}, key::ChainKey, chain::F) where {F<:Function} -> Bool

Record `chain`, built from the snapshot `source` of `table`, under `key`. Returns whether it
published.

- **Same generation** (`source` is the one already stored): first writer wins. A chain that is
  already cached keeps its identity and nothing is copied.
- **Different generation**: start a fresh generation holding only this chain — but only if
  `source` is still `table`'s *current* snapshot. A slow request that composed against an older
  table must not throw away a newer generation other requests are already filling.

Neither rule is what keeps a stale chain from being *served*; [`cached_chain`](@ref)'s identity
check does that on its own. These two only decide how much gets rebuilt, which is why this can be
checked without holding `table`'s lock: a registration landing just after the check leaves a
generation nobody will match, and the next request replaces it.

Takes the lock and, on the same-generation path, copies that generation's chain table.

`chain::F`, not `chain::Function`, for `juliac --trim` (#861): this method only captures `chain`,
so typed `::Function` it was compiled for the abstract type. Its closure's type was then a
`UnionAll`, and a `lock(f, l)` that forwards to a keyword body (the 1.14 alpha nightlies', and
1.15's: JuliaLang/julia#64651 moved the cancellation work off the 1.14 branch) left the call
dynamic on every routed request's cache miss. With the closure concrete that call resolves;
`_locked` is used here too, so the two sites a trimmed build reported lock the same way.
"""
function cache_chain!(c::ChainCache, table::CopyOnWriteDict{RouteMiddleware},
                      source::Dict{String, RouteMiddleware}, key::ChainKey,
                      chain::F)::Bool where {F<:Function}
    return _locked(c.lock) do
        state = @atomic :monotonic c.state
        if state.source === source
            haskey(state.chains, key) && return false
            chains = _grown_copy(state.chains)
        else
            snapshot(table) === source || return false
            chains = Dict{ChainKey, Function}()
        end
        chains[key] = chain
        @atomic :release c.state = ChainCacheState(source, chains)
        return true
    end
end

"""
    ROUTE_RESOLUTION_KEY

`req.context` key carrying the [`RouteResolution`](@ref) `compose` produced for this request
(#80). Internal — never part of the handler-facing context surface, which is `:route`,
`:params` and HTTP.jl's own keys.
"""
const ROUTE_RESOLUTION_KEY = :__nitro_route_resolution

"""
    ROUTE_MISS_KEY

`req.context` key set to the `(method, target)` that missed where Nitro answers "no route here":
the router's 404/405, a static mount's miss, the `serve(prefix = …)` strip's 404, and
OriginForm's 400 (#401). Internal; read it through
`route_missed(req)`. It is a positive marker on purpose: `:route` is only written when the
terminal handler runs, so its absence also covers a request a guard or middleware refused on a
real route, and an access log must not mistake those for probes.
"""
const ROUTE_MISS_KEY = :__nitro_route_miss

"""
    REQUEST_FORWARDED_PROTO_KEY

`req.context` key carrying the request scheme (`"http"` or `"https"`) a **trusted** proxy reported
in `X-Forwarded-Proto` (#374) or `Forwarded: proto=` (#383). Written only by `ExtractIP(forwarded_proto = …)` for a hop that
matches its `trusted_proxies`, and read by the WebSocket upgrade's Origin check. Internal — absent
means "no trusted proxy said", and the transport's own scheme applies.
"""
const REQUEST_FORWARDED_PROTO_KEY = :__nitro_forwarded_proto

"""
    REQUEST_WS_ORIGINS_KEY

`req.context` key carrying the `WebSocketOriginPolicy` a `WebSocketOrigins` middleware
installed (#382). Every such layer REPLACES it as the request passes inward, so the one closest to
the route wins. Read once by the WebSocket upgrade's Origin check, and consulted only after the
same-origin rule has said no. Internal — absent means same-origin only.
"""
const REQUEST_WS_ORIGINS_KEY = :__nitro_ws_origins

"""
    REQUEST_WS_TAKEN_KEY

`req.context` key set to `true` once a WebSocket upgrade has taken the request's connection (its
handshake answer, `101` or a refusal, is on the wire). The handler's return value then reaches no
client, so the serializer's check that a middleware returned a response (`_not_a_response`) lets it
pass without logging, as `serve` did when it read the started stream (#1021 step 9). Internal.
"""
const REQUEST_WS_TAKEN_KEY = :__nitro_ws_taken

"""
    WebSocketOriginPolicy(origins)

The cross-origin pages a WebSocket upgrade admits besides its own origin (#382), stored as
canonical serialized origins (RFC 6454): `scheme://host:port`, scheme and host lowercased, the
port always explicit. Built only from a list that `_parse_origin` accepted, so membership is an
exact comparison of two canonical strings — never a substring, suffix or pattern match. An empty
list is valid and means same-origin only, which is how a route narrows a wider outer policy back.

Internal; applications build one through `WebSocketOrigins`.
"""
struct WebSocketOriginPolicy
    origins :: Set{String}
    function WebSocketOriginPolicy(origins::AbstractVector{<:AbstractString})
        canonical = Set{String}()
        for origin in origins
            parsed, problem = _parse_origin(origin)
            parsed === nothing && throw(ArgumentError(
                "WebSocketOrigins: $(repr(String(origin))) is not an origin: $problem. An origin " *
                "is exactly what a browser sends in `Origin`: `https://app.example.com`, or " *
                "`https://app.example.com:8443` on a non-default port."))
            push!(canonical, parsed)
        end
        return new(canonical)
    end
end

# The one parser for both sides of the comparison — an allow-list entry at construction, and the
# `Origin` header of each handshake — so the two cannot disagree about what "the same origin" is.
# Strict and fail-closed: `(canonical, "")` or `(nothing, reason)`. Hand-rolled over the serialized
# origin grammar, `scheme "://" host [":" port]`, because HTTP.jl exports no URL parser and the
# lenient one it pulls in (`URIs`) neither lowercases nor refuses a path.
function _parse_origin(raw::AbstractString)::Tuple{Nullable{String}, String}
    s = String(raw)
    s == "*" && return (nothing, "`*` would admit every site, which is exactly what the check " *
                                 "exists to stop; list the pages you trust")
    # `isascii` BEFORE anything that case-folds: this also parses a request's `Origin` header,
    # whose bytes a client chose, and `lowercase` throws `InvalidCharError` on malformed UTF-8 --
    # a 500 where the contract is a fail-closed "no" (#437; the #383 class).
    isascii(s) || return (nothing, "it is not ASCII; write the host in its punycode (`xn--`) " *
                                    "form, which is what a browser sends")
    lowercase(s) == "null" && return (nothing, "`null` is the Origin of sandboxed frames, " *
                                                "`file:` pages and some redirects, so any site can produce it")
    any(c -> c <= ' ' || c == '\x7f', s) && return (nothing, "it contains whitespace or a control character")
    sep = findfirst("://", s)
    sep === nothing && return (nothing, "it has no `scheme://`")
    scheme = lowercase(s[1:prevind(s, first(sep))])
    if scheme == "ws" || scheme == "wss"
        return (nothing, "a browser sends the PAGE's scheme, never `$scheme`; use " *
                         "`$(scheme == "wss" ? "https" : "http")://`")
    end
    (scheme == "http" || scheme == "https") || return (nothing, "only `http` and `https` pages send an Origin")
    rest = s[nextind(s, last(sep)):end]
    isempty(rest) && return (nothing, "it has no host")
    any(c -> c in ('/', '?', '#'), rest) &&
        return (nothing, "an origin has no path, query or fragment (drop any trailing `/`)")
    '@' in rest && return (nothing, "an origin has no user or password")
    host, port = if startswith(rest, '[')
        bracket = findfirst(==(']'), rest)
        bracket === nothing && return (nothing, "its IPv6 address has no closing `]`")
        ip = _try_ipv6(rest[2:prevind(rest, bracket)])
        ip === nothing && return (nothing, "its IPv6 address does not parse")
        tail = rest[nextind(rest, bracket):end]
        (isempty(tail) || startswith(tail, ':')) || return (nothing, "unexpected text after `]`")
        ("[" * string(ip) * "]", isempty(tail) ? nothing : tail[2:end])
    else
        count(==(':'), rest) <= 1 || return (nothing, "an IPv6 host must be written in brackets")
        colon = findfirst(==(':'), rest)
        colon === nothing ? (lowercase(rest), nothing) : (lowercase(rest[1:prevind(rest, colon)]), rest[nextind(rest, colon):end])
    end
    isempty(host) && return (nothing, "it has no host")
    if !startswith(host, '[')
        all(c -> isletter(c) || isdigit(c) || c in ('.', '-', '_'), host) ||
            return (nothing, "its host contains a character no hostname has")
        # A browser serializes the host it loaded the page from, after WHATWG URL normalization.
        # Two spellings it never sends would otherwise be accepted here and silently never match:
        # an empty label (`app..example.com`, and the trailing dot of `app.example.com.`, which is
        # a DIFFERENT origin from `app.example.com`), and an IPv4 address in any form but four
        # plain decimals (`0x7f.1`, `127.1`, `0177.0.0.1` reach the browser as `127.0.0.1`).
        labels = split(host, '.')
        any(isempty, labels) && return (nothing, "its host has an empty label (a leading, " *
                                                 "doubled or trailing `.`)")
        last_label = labels[end]
        # WHATWG reads the last label as a number when it is all digits, or `0x` + hex digits.
        if all(isdigit, last_label) || (startswith(last_label, "0x") && all(isxdigit, last_label[3:end]))
            (length(labels) == 4 && all(l -> all(isdigit, l) && length(l) <= 3 &&
                                             (l == "0" || l[1] != '0') && parse(Int, l) <= 255, labels)) ||
                return (nothing, "an IPv4 host must be four plain decimals, as a browser sends it " *
                                 "(`127.0.0.1`, not `127.1` or `0x7f.0.0.1`)")
        end
    end
    # `nothing`: no port written, so the scheme's default. A `:` with nothing after it is not that.
    port_number = if port === nothing
        scheme == "https" ? 443 : 80
    else
        (!isempty(port) && all(isdigit, port)) || return (nothing, "its port is not a number")
        n = tryparse(Int, port)
        (n === nothing || !(1 <= n <= 65535)) && return (nothing, "its port is out of range")
        n
    end
    return ("$scheme://$host:$port_number", "")
end

# `Sockets` has `parse` but no `tryparse` for an address; it throws `ArgumentError` on bad input.
# It is also lenient — `""` parses as `::`, `1::2::3` as `1::2:0:0`, `:1` as `0:1::`, a bare
# `1.2.3.4` as `::102:304`, and `00000::1` as `::1` — so the RFC 4291 text shape is checked first:
# hex groups of 1–4 digits, one optional embedded dotted-quad IPv4 as the last group, at most one
# `::`, a lone `:` at neither end, and eight groups exactly unless `::` stands in for some.
# A `::` standing in for ONE group (`1:2:3:4:5:6:7::`) passes this and is then refused by
# `Sockets.parse`; a browser never sends it, since WHATWG compresses only runs of two or more.
function _try_ipv6(s::AbstractString)::Nullable{Sockets.IPv6}
    (!isempty(s) && occursin(':', s) && all(c -> isxdigit(c) || c == ':' || c == '.', s) &&
     count("::", s) <= 1 && !occursin(":::", s)) || return nothing
    (startswith(s, ':') && !startswith(s, "::")) && return nothing
    (endswith(s, ':') && !endswith(s, "::")) && return nothing
    groups = filter(!isempty, split(s, ':'))
    width = 0
    for (i, g) in enumerate(groups)
        if occursin('.', g)
            (i == length(groups) && endswith(s, g)) || return nothing
            octets = split(g, '.')
            (length(octets) == 4 && all(o -> !isempty(o) && length(o) <= 3 && all(isdigit, o) &&
                                            (o == "0" || o[1] != '0') && parse(Int, o) <= 255, octets)) ||
                return nothing
            width += 2
        else
            length(g) <= 4 || return nothing
            width += 1
        end
    end
    (occursin("::", s) ? width <= 7 : width == 8) || return nothing
    try
        return parse(Sockets.IPv6, s)
    catch e
        e isa ArgumentError || rethrow()
        return nothing
    end
end

# Whether a handshake's `Origin` is one the policy lists. An Origin that does not parse is never
# listed. The caller has already let a missing `Origin` through and tried same-origin first.
_origin_listed(policy::WebSocketOriginPolicy, origin::AbstractString)::Bool =
    (canonical = first(_parse_origin(origin)); canonical !== nothing && canonical in policy.origins)

"""
    RouterEntry(router, misses)

The pipeline's innermost layer, which hands a request to the router terminal,
`_dispatch_resolved` (src/core/pipeline.jl). A named type rather than a closure so that the
handler a route chain continues into can be named; see [`PipelineHandler`](@ref).
"""
struct RouterEntry <: Function
    router :: NitroRouter
    misses :: MissResponses
end

"""
    Serializer{H}(catch_errors, show_errors, enabled, handle)

The layer `DefaultSerializer` builds around `handle` (src/core/framework_middleware.jl). Its
settings are runtime `Bool`s, so its type does not depend on them (#572).
"""
struct Serializer{H} <: Function
    catch_errors :: Bool
    show_errors  :: Bool
    enabled      :: Bool
    handle       :: H
end

"""
    PipelineHandler

The handler `compose` wraps in every pipeline `setupmiddleware` builds: the serializer around the
router terminal. One concrete type for every pipeline of every app, whatever its flags, which is
what lets a route chain built at registration continue into it through [`RouteNext`](@ref) (#718).
"""
const PipelineHandler = Serializer{RouterEntry}

"""
    PipelineRoutes(source, next)

What one pipeline's `compose` hands every request it stashes a [`RouteResolution`](@ref) for,
built once per pipeline: `source`, the app's live `custommiddleware` table, for a rerouted leaf's
entry (#291), and `next`, the pipeline's handler, where a route chain's [`RouteNext`](@ref)
continues (#718). Mutable so the stash holds it by reference: carried by value, the handler was a
48-byte box on every request, and the stash one size class larger.
"""
mutable struct PipelineRoutes
    const source   :: CopyOnWriteDict{RouteMiddleware}
    const has_next :: Bool
    const next     :: PipelineHandler     # inline and concrete: read on every chained request
end

PipelineRoutes(source::CopyOnWriteDict{RouteMiddleware}, next::PipelineHandler) =
    PipelineRoutes(source, true, next)

# Outside a pipeline (a stash a test builds, or `compose` over a handler that is not a
# `PipelineHandler`) there is no handler to continue into. `next` must still hold a value, so it is
# this one, and `has_next` says not to call it.
PipelineRoutes(source::CopyOnWriteDict{RouteMiddleware}, ::Nothing) =
    PipelineRoutes(source, false, NO_PIPELINE_HANDLER)
const NO_PIPELINE_HANDLER = Serializer(false, false, false,
    RouterEntry(nitro_router(), MissResponses(HTTP.Response(404), HTTP.Response(405))))

"""
    RouteResolution(router, method, target, handler, route, params, mw_method, table, pipeline)

One request's route lookup, handed from `compose` (src/routerhof.jl) to the innermost layer of
the pipeline (`_dispatch_resolved`, src/core/pipeline.jl) so the route is resolved **once**
(#80).

`compose` has to resolve the route (`RouterHOF._gethandler`, the route tree's lookup with an
exact-route fast path, #445) before it can build a middleware-cache key, and used to keep
only `leaf.path` from it — discarding the handler and the `Params()` dict, which
`(r::Router)(req)` then recomputed at the bottom of the chain. That is two
`_router_request_path` + `split`, two trie walks and two `Dict{String,String}` per request, on
every app that registers per-route middleware. This struct is what carries the first lookup down
to where the second one used to happen.

# The guard is `(router, method, target)` — every input the lookup read

`_dispatch_resolved` honours this hand-off only when all three still match. That set is not a
judgement call: the lookup (`_gethandler`, and upstream `gethandler` behind it) resolves from
exactly `r.routes`, `req.method` and `req.target`, so re-checking those three is what makes "reuse the lookup" indistinguishable
from "do the lookup again". A `router` mismatch falls through to a fresh lookup
(`_route_unresolved`), which is always correct; a `method` or `target` mismatch is the rewrite case below, and is not.

**`router`** — because the stash lives on the *request*, while the invariant that makes it safe
lives on the *`App`*. A single `HTTP.Request` object can be passed to `internalrequest` more
than once, and nothing stops the second call naming a **different `App`** — or the same
`CONTEXT[]` after `resetstate()` replaced it. Those have their own `custommiddleware` and their
own router, so "the tables only grow" says nothing about them. Without this field, App A's
resolution is honoured by App B: B serves A's handler, skipping B's own route middleware, and
an `App` that never registered the path at all answers `200` instead of `404`.

The identity check assumes **one `Router` per `App`**, which is how `Service` is constructed
(`router = nitro_router()` per instance). `Service` is exported and its `router` field is still a
keyword, so two `App`s deliberately built around one shared router but separate
`custommiddleware` tables would defeat it and reinstate the misroute. Nothing in `src/`, `test/` or `docs/` does that; it is
recorded here so the assumption is written down rather than inferred. Found in review;
regression: the cross-`App` items in test/custommiddleware_tests.jl, at both the
`_dispatch_resolved` and the `internalrequest` level. (The `resetstate()` variant is the same
mechanism — the dispatching router is not the one that stashed — and is deliberately *not* a
test; the note at that testset says why.)

!!! note "`router` is the concrete `NitroRouter`, so `RouteResolution` needs no type parameter"
    Until #625 this field was the `UnionAll` HTTP.jl router type. A `struct RouteResolution{R}` was
    measured then and rejected: through a built `setupmiddleware` chain both shapes came out at
    exactly 40 allocations and 1936 bytes per served request, because `Service.router` was
    abstract too. Since #625 every `App` holds the one concrete `NitroRouter` (see its
    definition at the top of this file), so this field is concrete without a parameter, and a
    router of any other type does not fit in it.

**`method`** and **`target`** — `gethandler` matches on both, and both are mutable fields. Since
#291 `compose` resolves the route *after* global middleware, so a global
`X-HTTP-Method-Override` or path-alias layer has already run by the time this is written and
never trips the guard. Only **group-, router- and route-level** middleware sit between
`compose`'s lookup and the terminal, so a mismatch here means one of those rewrote the request
after its chain was chosen. (`PrefixStripMiddleware` and `OriginFormMiddleware` fold outside
`compose` too, src/core/pipeline.jl.)

A mismatch is **not** simply re-resolved, and that is the #291 fix. The chain that already ran
was chosen for the stashed route; the rewritten request may reach a different leaf whose own
guards never ran. So the terminal re-resolves and serves the new leaf only when the entry the
running chain was built from — `genkey(mw_method, route)` in `table` — is exactly what that leaf
requires, or the leaf has no group, router or route middleware. Otherwise it refuses with a
`500`. See `_route_rerouted` (src/core/pipeline.jl). The entry itself is not stashed: that would
cost a `genkey` string on every matched request, which #250 removed from the cache-hit path, to
serve a case that is rare by construction.

What the new leaf requires is read from a **fresh** snapshot of `pipeline.source`, the live
table, not from `table`. The
router is live, so a route registered while this request sat in route middleware (Revise, a
runtime `include_routes`) can be the leaf the rewrite reaches, and `table` predates its entry —
reading "no entry" there would serve it unguarded. Across generations the check stays
fail-closed: an entry no registration touched is the same tuple in both tables, and one that was
replaced compares unequal.

**`===` on `String` compares contents, not addresses** — Julia's strings are egal by value, so
the method and target checks ask "is this still what I resolved against?" rather than "is it
the same object". That is the right question, and it is why a rewrite to a *byte-identical*
target correctly keeps the hand-off: same target, same route, nothing to redo. Still cheap —
the pointer-equal case, which is every request nothing rewrote, short circuits before comparing
contents. The `router` check is a true identity compare, which is what it should be.

# Staleness within one `App`

`compose` overwrites this entry on every request it matches — cache hit or miss alike, on both
branches of the chain-cache lookup — so a later pass that re-resolves the same
`(router, method, target)` always installs the fresh handler. Re-registration is therefore
handled by construction, not by invalidation, which is why a pipeline's cached chain
([`ChainCache`](@ref)) can stay cached while the handler it reaches changes.

That leaves passes that write **no** stash, and those do not rely on an argument at all:
`compose` calls `_clear_resolution!` (src/routerhof.jl) on every path that reached `gethandler`
and did not stash — a 404 or a 405. (A non-`Function` leaf used to clear too; since #291 it
stashes like any other match, see `compose`.) Ran the lookup ⟹ wrote or cleared,
no third outcome, so a stale hand-off is structurally impossible rather than argued away.

It was argued away, once, and the argument was wrong. The claim was that a pass writing no
stash is unreachable after a match, because registering replaces a leaf rather than
removing one. The tree's `_insert_route!` matches an existing leaf with
`eq = (x, y) -> x == "*" || x == y`, so a method-specific registration **replaces a
wildcard-method one**, removing the route for every other method — and `path(…; method = "*")`
reaches it from ordinary Nitro code. `_clear_resolution!`'s docstring carries the reproduction.

One invariant of that shape survives, because `compose`'s **emptiness fast path** returns before
`gethandler` and so cannot clear: a request can only take it if every earlier pass took it too,
since `custommiddleware` never shrinks — nothing in `src/` removes a key from it, and
`CopyOnWriteDict` no longer has a `delete!` or `empty!` at all (#255). That one holds.

**And all of it is scoped per router, which is the other half.** Reading the old version as
unconditional is how the cross-`App` defect above got written; the `router` field is what
confines a stash to the router this reasoning is about.

"""
struct RouteResolution
    router     :: NitroRouter
    method     :: String
    target     :: String
    handler    :: Function
    route      :: String
    params     :: Dict{String,String}
    mw_method  :: String                           # the method the running chain is keyed on
    table      :: Dict{String,RouteMiddleware}     # the snapshot that chain was built from
    pipeline   :: PipelineRoutes                   # the live table, and where `RouteNext` goes (#718)
end

# A stash written outside a pipeline (tests drive the terminal directly) has no chain to continue.
RouteResolution(router, method, target, handler, route, params, mw_method, table,
                source::CopyOnWriteDict{RouteMiddleware}) =
    RouteResolution(router, method, target, handler, route, params, mw_method, table,
                    PipelineRoutes(source, nothing))

"""
    DeclaredMethodHandler(method, handler)

A router leaf that is reached by requests whose method is not the one its route was declared
with. It calls `handler` unchanged and remembers the declared `method`, because the route's
middleware is published under that method (`genkey(method, path)`) and HTTP.jl's `gethandler`
returns the leaf's handler but not the leaf's own method. `compose` (src/routerhof.jl) reads
`method` back from here after the lookup, and keys both the middleware table and the cached chain
on it. Keyed on `req.method` instead, the lookup finds nothing and the route's guards never run.

Three leaves are registered this way:

| Declared | Reached by | Keyed on |
|---|---|---|
| `GET` (the auto-`HEAD`, #277) | `HEAD` | `GET` |
| `"*"` | any method | `*` |
| `WEBSOCKET` | `GET` | `WEBSOCKET` |

`WEBSOCKET` is not a method on the wire; `registerhandler` resolves it to `GET` (#282). Every other leaf is registered bare and keys on `req.method`, which then is
its declared method.

The auto-`HEAD` passes the request on as-is, still saying `req.method == "HEAD"`, and the write
path drops the body (src/core/transport.jl). An explicit `HEAD` route replaces that leaf with a bare
one and keys on `HEAD` as it always did.

`register_route!` stores this leaf as-is: the route tree wraps nothing (#625, #966). A wrapped leaf would hide this type, and with it the method
`compose` keys on.

Subtypes `Function` so the `RouteResolution` hand-off stores it as-is, without the wrapper
closure `compose` gives a non-`Function` leaf. `method` is a `String` for every `F`, so `compose`
reads it without widening.
"""
struct DeclaredMethodHandler{F<:Function} <: Function
    method  :: String
    handler :: F
end

(h::DeclaredMethodHandler)(req::HTTP.Request) = h.handler(req)

include("routeendpoint.jl")
include("jsonvalue.jl")

end # module Types
