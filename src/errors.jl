module Errors
## In this module, we export commonly used exceptions across the package

import JSON
using ..Messages: Response, Headers, mkheaders, _eqfold, _valid_field_name, _valid_field_value

export ValidationError, CookieError, AuthorizationError, StoreInterfaceError, UnsupportedMediaTypeError,
    WorkerUnavailableError, WorkerCapacityError, ClaimPoisonedError, RefreshTokenError, ApiError

"""
    ValidationError(msg::String)
    ValidationError(msg::String, cause::Exception)

The exception Nitro raises when a request is rejected as **client input**: an extractor could not
bind the body, a scalar path or query parameter would not parse, a percent-escape was malformed, or
a `validate` method returned `false`. `handle_error` turns it into a fixed `400 Bad Request`; no
detail from this value ever reaches the response body.

`msg` names the parameter, its source, and the expected type or the rejecting validator, and
**never the submitted value** (#72). It is safe to log.

`cause` is the underlying exception, when there was one. It is **not** safe to log or serialize:
those exceptions quote their input, so a rejected JSON body puts the submitted password in there.
All three of Nitro's output paths mask it — `showerror`, `show`, and `JSON.lower` — which keeps
`@error … exception=err`, Julia's own exception display, and `Res.json(err)` value-free by
construction rather than by convention. Each renders the cause's *type* and never its message.
`detail` says which field of a struct was missing or did not convert, as `items[2].name is missing`,
when Nitro knows: it is looked for only while debug logging is on, and is `nothing` otherwise. Like
`msg` it holds no submitted value, and it is for the log only: neither the JSON form nor
[`ErrorInfo`](@ref) carries it.

Reaching the cause itself is opt-in, per call:

```julia
sprint(showerror, err)                            # "Validation Error: <msg>" -- safe
sprint(io -> showerror(io, err; cause = true))    # ...plus "Caused by: <cause>"
Nitro.Errors.cause_report(err)                    # the same, as a String
```

Those two forms are for a REPL session while debugging — never a log sink, a response body, or a
bug report (#130).

!!! warning
    Redaction covers display and JSON, not reflection: `dump`, `getfield` and `err.cause` still
    reach the raw exception, and serializers other than JSON (ProtoBuf, template engines) see the
    underlying struct. This guards against *accidental* disclosure only.
"""
struct ValidationError <: Exception
    msg::String
    cause::Union{Nothing, Exception}
    detail::Union{Nothing, String}
    ValidationError(msg::String) = new(msg, nothing, nothing)
    ValidationError(msg::String, cause::Exception) = new(msg, cause, nothing)
    ValidationError(e::ValidationError, detail::String) = new(e.msg, e.cause, detail)
end

# The 2-arg form is what Base's exception display, `sprint(showerror, e)` and -- under a
# `ConsoleLogger` -- `@error … exception=e` all reach, so it is the form that has to be value-free.
# `.cause` is the wrapped underlying exception, and those quote their input: a JSON parse
# `ArgumentError` echoes the offending bytes verbatim, so rendering it here would put a submitted
# password into every app that displays the error (#130). Rendering is per-call opt-in. There is
# deliberately no global switch and no environment variable -- Django's `DEBUG` and Express's
# `NODE_ENV` are the cautionary precedent: a process-wide flag is the thing that is on in production
# once. `current_env()` (#55) does not change this: it REPORTS the environment, for configuration
# and the startup banner, and deliberately does not gate anything here.
function Base.showerror(io::IO, e::ValidationError; cause::Bool = false)
    print(io, "Validation Error: $(e.msg)")
    # Bind the field to a local: the kwarg and the field deliberately share the name `cause`, which
    # reads well at the call site but is a typo hazard inside the body.
    c = e.cause
    if cause && !isnothing(c)
        print(io, "\nCaused by: ")
        # Propagate the opt-in down the chain -- a silently truncated chain is worse than none.
        # Nothing in `src/` nests a `ValidationError` today (every wrap site rethrows one
        # unwrapped), but an application can, and the renderer must not quietly stop.
        c isa ValidationError ? showerror(io, c; cause = true) : showerror(io, c)
    end
    return nothing
end

# The cause's TYPE is what every masked path renders in place of the cause itself -- the one
# genuinely useful bit that survives, since `ArgumentError` vs `EOFError` vs `BoundsError` already
# narrows a 400 considerably.
#
# `string(typeof(...))` rather than `nameof(...)`: it keeps type parameters and, when the type is
# not reachable from `Main`, the module qualifier, so an app's own `MyPkg.Error` is usually
# distinguishable from someone else's `Error`. "Usually" is the honest word -- `string` renders in
# `Main`'s context, so `using MyPkg: Error` collapses it back to the bare name. Every cause Nitro
# itself attaches is a Base/Core type, so Nitro's own output is stable either way.
#
# A type's NAME cannot carry submitted bytes. Its PARAMETERS could in principle -- Julia admits
# `Symbol` and isbits values as type parameters, so a hypothetical `SymErr{:hunter2}` would render
# that symbol. Nothing Nitro wraps is value-parameterized (`ArgumentError`, `EOFError`,
# `BoundsError`, `MethodError`, `UndefKeywordError`, JSON.jl's errors), and reaching it would take
# an exception type parameterized on a `Symbol` built from client input. Worth knowing before
# someone introduces one.
_cause_typename(e::ValidationError) = isnothing(e.cause) ? nothing : string(typeof(e.cause))

# `showerror` is not the only way this value renders. A logger that treats `exception=` as an
# ordinary value -- `SimpleLogger`, for one -- reaches `show` instead, and the default struct `show`
# prints every field, so `ValidationError("...", ArgumentError("<payload>"))` would leak the whole
# cause. Mask it the same way `SecretString` masks its own (src/crypto.jl,
# #25): keep the constructor-call shape, name the cause's type, elide what it carries.
function Base.show(io::IO, e::ValidationError)
    print(io, "ValidationError(", repr(e.msg))
    t = _cause_typename(e)
    isnothing(t) || print(io, ", ", t, "(…)")
    print(io, ")")
    return nothing
end
Base.show(io::IO, ::MIME"text/plain", e::ValidationError) = show(io, e)

# Serialization mask, parallel to the `show` mask above -- the same pairing `SecretString` uses
# (src/crypto.jl, #25), and for the same reason: `show` and JSON are INDEPENDENT output paths, and
# masking only the first leaves the worse one open. JSON.jl reflects struct fields, so without this
# `Res.json(err)`, `format_response(::Any)` for a raw struct return, and any structured log sink
# that JSON-encodes a containing struct would ship `{"cause":{"msg":"<the submitted password>"}}`,
# the first two to the CLIENT, in a response body. JSON.jl routes every value through
# `StructUtils.lower` before writing, so this single method covers the value bare, as a struct
# field, and nested in a Dict/Vector/Tuple.
#
# `msg` stays serialized on purpose: a mask that swallowed the whole struct would satisfy every
# "does not contain the secret" assertion while breaking the app-level error envelope this exists
# to serve.
JSON.lower(e::ValidationError) =
    isnothing(e.cause) ? (; msg = e.msg) : (; msg = e.msg, cause = _cause_typename(e))

"""
    cause_report(e::ValidationError) -> String

Render `e` **together with its `.cause` chain**, for interactive diagnosis only.

!!! danger "The returned string can contain the submitted payload"
    `.cause` is the underlying exception Nitro wrapped, and those exceptions quote their input: a
    JSON parse `ArgumentError` echoes the offending bytes, so a rejected `Json{Login}` body puts the
    submitted password in this string. That is exactly why `showerror(io, ::ValidationError)` -- the
    2-arg form Base, `sprint(showerror, e)` and `@error … exception=e` all reach -- renders no cause,
    and why `show` and `JSON.lower` mask it (#130).

    Print it at a REPL while debugging. **Never** log it, never put it in a response body, never
    paste it into an issue. Nitro itself never calls this function, so a single
    `rg -n cause_report` over an application is the whole audit.

Unexported on purpose -- reach it as `Nitro.Errors.cause_report(err)`. Adding it to this module's
`export` list would push a "never log this" function into every application's top-level namespace,
because `src/core.jl` re-exports `Errors` wholesale.
"""
cause_report(e::ValidationError) = sprint(io -> showerror(io, e; cause = true))

"""
    ApiError(status::Integer, message::AbstractString; headers = nothing)
    ApiError(status::Integer, payload; headers = nothing)

Stop a handler with an HTTP error (#1096): `throw(ApiError(404, "no such order"))`. The error
boundary answers it with `status`, which must be from 400 to 599, and this JSON body:

- `ApiError(status, message)`: `{"message": message}`;
- `ApiError(status, payload)`: `payload` as JSON, unchanged. It is serialized here, in the
  constructor, so a payload that has no JSON form fails where it is thrown, and changing the object
  afterwards changes nothing.

```julia
function show_order(req::Request, id::Int)
    order = find_order(id)
    order === nothing && throw(ApiError(404, "no such order"))
    order.locked && throw(ApiError(409, Dict("code" => "order_locked", "order" => id)))
    return Res.json(order)
end
```

`App(error_response = …)` renders it, and every other error the boundary converts, in the
application's own shape instead ([`Nitro.ErrorInfo`](@ref Nitro.Core.Errors.ErrorInfo)).

`headers` are the headers the answer needs besides its body, as pairs or anything else a `Response`
takes:

```julia
throw(ApiError(401, "sign in first"; headers = ["WWW-Authenticate" => "Bearer"]))
throw(ApiError(503, "try again soon"; headers = ["Retry-After" => "30"]))
```

Nitro adds them after the body is built, so a renderer cannot lose them; a header the renderer set
itself keeps the renderer's value, and a `Set-Cookie` is added beside any other. `Content-Type`,
`Content-Length`, `Transfer-Encoding` and `Connection` belong to the body and the connection, so they
are an `ArgumentError`, as is a name or a value a header cannot hold.

It is an answer the application chose, so its log record has the status and no backtrace: at `@debug`
for a `4xx`, a refusal, and at `@error` for a `5xx`, a failure of the server. `show`, `showerror` and
JSON print the status and whether there are a payload and headers, never the message, the payload or a
header's name or value: each can hold a user's data or a credential.

Throw it from a handler, or from code a handler calls. **A guard or a middleware returns a
`Response` instead**: what a middleware throws is converted above the middleware chain, so the
answer has no CORS headers and no session cookie. A validator given to `BearerAuth` or
`CookieAuthMiddleware` that throws one is a failed validation, a `401`, like any other exception
there.
"""
struct ApiError <: Exception
    status::Int
    message::String
    payload::Union{Nothing, String}     # JSON text
    headers::Union{Nothing, Headers}    # `nothing` for none, so an error without them allocates none

    ApiError(status::Integer, message::AbstractString; headers = nothing) =
        new(_api_status(status), String(message), nothing, _api_headers(headers))
    ApiError(status::Integer, payload; headers = nothing) =
        new(_api_status(status), "", JSON.json(payload), _api_headers(headers))
end

const _API_REFUSED_HEADERS = ("Content-Type", "Content-Length", "Transfer-Encoding", "Connection")

# The error's own copy, checked. A message names the header, never its value, and not even the name
# when that is what is wrong: it can hold anything.
_api_headers(::Nothing) = nothing
function _api_headers(items)::Union{Nothing, Headers}
    headers = Headers(mkheaders(items))
    isempty(headers) && return nothing
    for (name, value) in headers
        _valid_field_name(name) || throw(ArgumentError(
            "ApiError: a header name is not valid; it must be a token such as `Retry-After`"))
        for refused in _API_REFUSED_HEADERS
            _eqfold(name, refused) && throw(ArgumentError(
                "ApiError: `$refused` belongs to the response's body or connection; it cannot be set here"))
        end
        _valid_field_value(value) || throw(ArgumentError(
            "ApiError: the value of header `$name` holds a control character"))
    end
    return headers
end

function _api_status(status::Integer)::Int
    400 <= status <= 599 || throw(ArgumentError(
        "ApiError: status must be an HTTP error status, from 400 to 599; got $status"))
    return Int(status)
end

function Base.show(io::IO, e::ApiError)
    print(io, "ApiError(", e.status, e.payload === nothing ? "" : ", payload withheld",
          e.headers === nothing ? ")" : ", headers withheld)")
    return nothing
end
Base.show(io::IO, ::MIME"text/plain", e::ApiError) = show(io, e)
Base.showerror(io::IO, e::ApiError) = show(io, e)
# The same mask for the JSON path, as for `ValidationError` above.
JSON.lower(e::ApiError) = (; status = e.status, has_payload = e.payload !== nothing,
                             has_headers = e.headers !== nothing)

"""
The kinds an [`ErrorInfo`](@ref) can carry: one per error type the boundary knows, then the default
refusals, named as the `reason` their denial factories are called with.
"""
const ERROR_KINDS = (:api_error, :validation, :unsupported_media_type, :authorization,
                     :refresh_token, :worker_unavailable, :worker_capacity,
                     :body_too_large, :body_timeout, :body_incomplete, :internal,
                     :missing_credentials, :invalid_credentials, :forbidden,
                     :csrf, :cross_origin, :rate_limited, :rate_limiter_unavailable)

"""
    Nitro.ErrorInfo

What `App(error_response = (req, info) -> Response)` is told about the error it renders (#1096).
Four fields:

- `status::Int`: the HTTP status Nitro answers this error with.
- `kind::Symbol`: which error it is, from a closed set:

  | `kind` | The error | `status` |
  |---|---|---|
  | `:api_error` | an [`ApiError`](@ref) | its own |
  | `:validation` | a `ValidationError`: an extractor, a path or query parameter, a `validate` | `400` |
  | `:unsupported_media_type` | an `UnsupportedMediaTypeError` | `415` |
  | `:authorization` | an `AuthorizationError` | `403` |
  | `:refresh_token` | a `RefreshTokenError` | `401` |
  | `:worker_unavailable` | a `WorkerUnavailableError` | `503` |
  | `:worker_capacity` | a `WorkerCapacityError` | `503`, or `429` for a per-owner quota |
  | `:body_too_large` | a body read by the handler (`path(…; stream_body = true)`) passed its cap, or its text fields the memory limit | `413` |
  | `:body_timeout` | such a body did not arrive within `read_timeout` | `408` |
  | `:body_incomplete` | such a body ended early, or its chunked framing is malformed | `400` |
  | `:internal` | anything else | `500` |
  | `:missing_credentials` | `BearerAuth` or `CookieAuthMiddleware` found no usable credential; a `Claims` parameter had no token | `401` |
  | `:invalid_credentials` | the validator of `BearerAuth` or `CookieAuthMiddleware` refused the credential | `401` |
  | `:forbidden` | a claim or kid guard refused the caller, or a `Claims` parameter did not bind | `403` |
  | `:csrf` | `CSRFMiddleware` refused a request without a valid token | `403` |
  | `:cross_origin` | `CrossOriginProtection` refused a request from another origin | `403` |
  | `:rate_limited` | `RateLimiter`: the client is over its limit | `429` |
  | `:rate_limiter_unavailable` | `RateLimiter` could not decide, or its client store is full | `503` |

  The last seven are refusals, not exceptions. The first three of them carry the same names as the
  `reason` a denial factory (`unauthorized`, `denied`) is called with, and a factory given for one place
  wins over the renderer.

- `message::String`: the message of an `ApiError` or a `ValidationError`, and `""` for every other
  kind. An `AuthorizationError`'s can name a queue or task key the caller chose, and a `500`'s can
  hold anything. Which claim or credential a refusal was about is not told either. A `ValidationError`'s message never holds the submitted value, but it is written for
  developers: it can name a parameter, a Julia type or a `serve` setting. Whether a client sees it is
  the application's decision.
- `payload::Union{Nothing, String}`: an `ApiError`'s payload as JSON text, or `nothing`. Put it in an
  envelope without parsing it with `JSON.JSONText(info.payload)`.

The exception itself, its cause and its backtrace are deliberately not here: they can quote the
request (#72, #613). They are in the log.

Public, not exported.
"""
struct ErrorInfo
    status::Int
    kind::Symbol
    message::String
    payload::Union{Nothing, String}
end

# An `info` an application logs must not print what `ApiError`'s own `show` withholds.
Base.show(io::IO, info::ErrorInfo) =
    print(io, "ErrorInfo(", info.status, ", ", repr(info.kind), ")")

struct CookieError <: Exception
    msg::String
end

function Base.showerror(io::IO, e::CookieError)
    print(io, "Cookie Error: $(e.msg)")
end

struct AuthorizationError <: Exception
    msg::String
end

function Base.showerror(io::IO, e::AuthorizationError)
    print(io, "Authorization Error: $(e.msg)")
end

"""
The reasons a [`RefreshTokenError`](@ref) can carry.
"""
const REFRESH_REFUSAL_REASONS = (:invalid, :unknown, :revoked, :reused, :expired)

"""
    RefreshTokenError(reason::Symbol)

What `Nitro.Auth.rotate_refresh_token` and `revoke_refresh_token` throw when they refuse a refresh
token (#231). `reason` is one of:

- `:invalid`: the token did not verify. This covers a bad signature, an expired `exp`, a missing
  `jti`/`fam`/`sub`, a `token_use` other than `"refresh"`, an issuer or audience mismatch, and a
  subject that disagrees with the store;
- `:unknown`: the store has no live family for it. It was never issued here, or its family was
  revoked (a logout or a detected reuse), pruned or evicted;
- `:revoked`: its family was revoked while this rotation was under way, by a concurrent reuse, a
  logout or a `revoke_refresh_subject` (#902), so the next token was not issued;
- `:reused`: the token is not its family's current one: it was rotated away already. **Its whole
  family has just been revoked**, so the legitimate client's current token is refused too. That is
  the point of reuse detection (RFC 9700 §4.14.2): the server cannot tell the thief from the
  client, so it ends both;
- `:expired`: the store's current token expired (the token was inside `decode_jwt`'s clock skew),
  or its family is past its absolute lifetime, the `fam_exp` that `issue_refresh_token(…; max_age)`
  signed into it (#902). Either way the user signs in again.

Uncaught, it is answered like any other refused credential: a fixed `401` with no body detail,
logged at `@debug` with `reason` only and no backtrace. Catch it to answer in your own shape (for
example OAuth's `invalid_grant`), or to record a `:reused` as a security event.

The error carries the reason only, never the token, its `jti` or its family.
"""
struct RefreshTokenError <: Exception
    reason::Symbol

    function RefreshTokenError(reason::Symbol)
        reason in REFRESH_REFUSAL_REASONS || throw(ArgumentError(
            "RefreshTokenError: reason must be one of $(REFRESH_REFUSAL_REASONS), got :$reason"))
        return new(reason)
    end
end

Base.showerror(io::IO, e::RefreshTokenError) =
    print(io, "RefreshTokenError: refresh token refused (:", e.reason, ")")

"""
    Nitro.AddressInUseError(address::String)

What [`serve`](@ref Nitro.serve) throws when it cannot bind because the address is already in use.
`address` is the bind target, `host:port` (an IPv6 host in brackets). Nitro's HTTP/1.1 server raises
it for the bind's `EADDRINUSE`.

Public, not exported: catch it as `e isa Nitro.AddressInUseError`. In a juliac executable `serve`
throws a [`LoggedException`](@ref Nitro.Core.Errors.LoggedException) in its place, whose `type` is
`:AddressInUseError`.
"""
struct AddressInUseError <: Exception
    address::String
end

AddressInUseError(address::AbstractString) = AddressInUseError(String(address))

Base.showerror(io::IO, e::AddressInUseError) = print(io, "address already in use: ", e.address)

"""
    AuthDenial(response::Response)

A refusal that a denial factory has already built, thrown from where a response cannot be
returned: an extractor runs before the handler, and it can only throw. `Claims{T}` (#527) throws
one when the request has no token principal, or one whose claims do not bind. The route's handler
closure (`registerhandler`, `src/core/registration.jl`) catches it and serves `response` as it is,
whatever `catch_errors` and `serialize` are set to (#594), so the app's `unauthorized`/`denied`
factory decides the status and the body. It is logged at `@debug`, with no backtrace and no body.
Thrown from anywhere else it is a server fault, a `500`.

Deliberately **not exported**: an application builds the response, never this.
"""
struct AuthDenial <: Exception
    response::Response
end

Base.showerror(io::IO, e::AuthDenial) = print(io, "Auth Denial: ", e.response.status)

"""
    ValidatorFault(msg::String)

What Nitro raises in place of an exception thrown by an application callback that is handed
request or session data. It replaces the exceptions of two kinds of callback:

- **An extractor's validator** (#595), when it throws something other than a `ValidationError` or
  returns something other than a `Bool`. It receives the bound value (a client's deserialized
  body, a token's claims). `msg` names the parameter, the bound type and the validator.
- **`SessionMiddleware`'s `validator` and `session_auth_hash`** (#602), when one throws, or the
  hook returns something other than a string or `nothing`. They receive the session id, which is
  a bearer credential, and the session data or the identity found in it. `msg` names the hook.

The most likely accidental throw, a `MethodError`, renders its arguments, so letting the original
reach `handlerequest`'s `@error` would write them to the log. The original is dropped, and `msg` never
carries a value. One type serves both, because nothing tells them apart: neither is answered any
differently from another handler fault.

It is a server bug, not a rejection, so it is answered like any other handler fault: the fixed
`500` body, logged at `@error` with a backtrace.

Deliberately **not exported**: an application never raises or catches this.
"""
struct ValidatorFault <: Exception
    msg::String
end

Base.showerror(io::IO, e::ValidatorFault) = print(io, "Validator Fault: ", e.msg)

"""
    SessionStoreFault(msg::String)

What Nitro raises in place of an exception thrown by a session store call that is handed the
session id, which is a bearer credential, or the session data (#612): `Base.get`, `set_session!`,
`update_session!` and `rotate_session!`, from `SessionMiddleware`, `regenerate_session!` and
`get_session`. It is also raised when `update_session!`, `rotate_session!` or
`session_store_full` returns something other than a `Bool`.

The original could hold either value. `store_contract_error` raises a `MethodError` over the call's
real arguments when a store's method does not match the call, the `TypeError` of a return assert
holds the returned value (which can be the session), and a store's own error can quote the key. So
the original is dropped, and `msg` names the store method and the **type name** of what it threw or
returned, never a value, as in `SessionMiddleware`'s `_end_session!`. A
`StoreInterfaceError` is not replaced: it carries only types, and it tells a store author which
method is missing.

A store is a contract implementer rather than a callback, which is why this is not a
`ValidatorFault`. Inside `SessionMiddleware` it is answered the same way: the fixed `500` body,
logged at `@error` with a backtrace. A handler that calls `regenerate_session!` or `get_session`
itself sees it thrown; catch it as `Nitro.Errors.SessionStoreFault`, since the store's own
exception does not reach the caller.

Deliberately **not exported**: an application never raises it.
"""
struct SessionStoreFault <: Exception
    msg::String
end

Base.showerror(io::IO, e::SessionStoreFault) = print(io, "Session Store Fault: ", e.msg)

"""
    BodyReadError(kind)

A streamed request body (`path(…; stream_body = true)`, #1026) that could not be read to its end.
The error boundary answers it by its `kind`: `:body_too_large` (`413`), `:body_timeout` (`408`), or
`:body_incomplete` (`400`: the client left, or its chunked framing is malformed). Every case is the
client's, so none is logged above `@debug`. It holds nothing from the request.

Internal, not exported: an application learns of it from `ErrorInfo.kind`.
"""
struct BodyReadError <: Exception
    kind::Symbol
end

body_read_status(e::BodyReadError)::Int =
    e.kind === :body_too_large ? 413 : e.kind === :body_timeout ? 408 : 400

Base.showerror(io::IO, e::BodyReadError) = print(io, "BodyReadError: ",
    e.kind === :body_too_large ? "the request body, or what its fields hold in memory, is over the limit" :
    e.kind === :body_timeout ? "the request body did not arrive within `read_timeout`" :
                               "the request body ended before it was complete")

"""
    SpoolFault(msg)

An uploaded file could not be written to `serve(spool_dir = …)`: a full disk, above all (#1026). It
replaces the file system's own exception, whose message holds the path, and is the server's fault, so
it is a logged `500` even where an extractor turns other failures into a `400`. Internal.
"""
struct SpoolFault <: Exception
    msg::String
end
Base.showerror(io::IO, e::SpoolFault) = print(io, "SpoolFault: ", e.msg)

"""
    LoggedException

What Nitro puts in a log record's `exception` in place of the exception itself (#613), built by
`loggable(e)`. Two fields, both safe to keep:

- `type::Symbol` -- the exception type's **name**, `nameof(typeof(e))`: `:MethodError`, `:ArgumentError`.
  It is the name, not the type, because a full type can carry a value as a parameter (`Val{secret}`).
- `text::String` -- `sprint(showerror, e)`, what `ConsoleLogger` printed for the original.

`show` and `showerror` both print `text`. That is the whole point. `ConsoleLogger` renders an
exception with `showerror`, which prints a `MethodError`'s arguments and a `TypeError`'s value as
**types**. A sink that `show`s the record instead (a JSON or structured logger) would print the live
object, values included: a parsed body or a token in a `MethodError`'s arguments. With this type
every sink sees what the console sees. The text is uncoloured, because it is rendered once, ahead of
the sink.

It is done at the log line, not at each callback. That is the one choke point that also covers
application handlers, which Nitro cannot wrap. It does not make `showerror` value-free: an
exception whose own message quotes a value still prints it, there as on the console, so a fault
that must not even name a value is replaced earlier (`ValidatorFault`, `SessionStoreFault`).

Every Nitro log record that carries an exception carries one of these, everywhere in `src/` (#658).
That covers the error boundary (`handlerequest`), the `AccessLog` and `access_log_skip` hook
warnings, a failed `Res.sse` producer, a failed streamed response body, the peer-address lookup and
the rate limiters' `decide` (#648). It covers every worker log line (#651): zombie recovery, the
retention scheduler, the teardown paths, the external consumer, and `LifecycleMiddleware`'s
`startup` and `shutdown`, into which the worker hook's boot sweep rethrows a store's error. And it
covers the lines off the request path (#658): a periodic janitor's failed tick (the session prune
and `AccessLog`'s retention prune, both of which can run an app's own store code, and the rate
limiter's sweep), the serve task's failure, a shutdown or force-close that threw, the eager-Revise
hooks, and `mountable_files` skipping an unreadable directory. The source scan in
`test/middleware/log_exposure_tests.jl` enforces the rule, so a new site that logs the live object
fails there. The PormG stores use it for PormG's own database errors.

It is also what `serve` throws in a juliac executable in place of the exception that left it
(#749, #752; see [`startup_failure_text`](@ref Nitro.Core.Errors.startup_failure_text)).

**Public, not exported**, together with its two fields: a log filter that dispatched on the
original exception type matches on `.type` instead, and so does an executable's `@main` that
catches what leaves `serve` (`e.type === :AddressInUseError`). The constructor is not part of
that contract.
"""
struct LoggedException <: Exception
    type::Symbol
    text::String
end

# ── Logs that go to a file (#1199) ──────────────────────────────────────────────────────────────────
#
# Julia buffers `stdout` and `stderr` when they are files, and `ConsoleLogger` never flushes. A server does
# not exit, so its last lines stayed in memory, and a kill lost the record that would explain it. Nitro
# flushes after each error record it writes (`@error`, below) and once a second while a server runs
# (`_start_log_flush!`, src/core/lifecycle.jl).

# A file is the only output Julia holds back: a pipe, a terminal and a socket are written at once. With
# `--color=yes` Julia wraps each stream in an `IOContext`, a file too.
_is_file(io) = io isa IOStream || io isa IOContext{IOStream}
_logs_to_file() = _is_file(stdout) || _is_file(stderr)

"""
    flush_logs() -> nothing

Write out what `stdout` and `stderr` hold, when they are files. A failure (a full disk) is dropped: there is
nowhere to report it, and a log that cannot be written must not take a request or the server down. Internal.
"""
function flush_logs()::Nothing
    @inline _flush_file(stdout)
    @inline _flush_file(stderr)
    return nothing
end
# Two `isa` branches, not a method per type: the globals are untyped, and `juliac --trim` refuses a call it cannot
# resolve. A stream that is no file is left alone.
function _flush_file(io::IO)
    try
        io isa IOStream && flush(io)
        io isa IOContext{IOStream} && flush(io)
    catch e
        is_unrecoverable(e) && rethrow()
    end
    return nothing
end

# `@error`, then a flush. Every module of `src/` that logs errors imports this one over Base's, so a site needs
# nothing more and a new one cannot forget it. Expanded with the caller's line and module, as Base's is.
macro error(args...)
    record = esc(Expr(:macrocall, GlobalRef(Base.CoreLogging, Symbol("@error")), __source__, args...))
    return :($record; flush_logs(); nothing)
end

Base.showerror(io::IO, e::LoggedException) = print(io, e.text)
Base.show(io::IO, e::LoggedException) = print(io, e.text)

function loggable(e)::LoggedException
    e isa LoggedException && return e
    text = try
        sprint(showerror, e; context = :limit => true)
    catch err
        is_unrecoverable(err) && rethrow()    # #254: an interrupt is never turned into log text
        "$(nameof(typeof(e))) (its `showerror` threw)"
    end
    return LoggedException(nameof(typeof(e)), text)
end

"""
    _value_free(e) -> LoggedException

What `serve` throws in place of `e` in a juliac executable, trimmed (#749) or not (#752). There,
an exception that escapes `main` is printed by the runtime's `jl_static_show`, which walks the
object's raw fields and calls no `show` method, so no masking `show` applies: a `MethodError` over
the middleware chain would print the CSRF secret and the JWT keyset in clear. A `LoggedException` has
two plain fields, and this one is built without the original's values. Both of its fields are safe
for the static printer to walk.

- `type` is `nameof(typeof(e))`, as for `loggable`.
- `text` is the message of an `ArgumentError` or an `ErrorException` whose `msg` is a `String`,
  so Nitro's own start-up refusals still read in full, and the address of an
  [`AddressInUseError`](@ref Nitro.Core.Errors.AddressInUseError), which is how a failed bind
  reaches `serve`. For every other exception
  it is a fixed line that names only the type.

Unlike `loggable`, it never calls `showerror`, which a trimmed image cannot dispatch for an
arbitrary exception. It has the same limit as `loggable`: a message that quotes a value still
prints that value. Internal; `serve` and `startup_failure_text` are its callers.
"""
function _value_free(@nospecialize(e))::LoggedException
    e isa LoggedException && return e
    type = nameof(typeof(e))
    msg = e isa ArgumentError ? e.msg : e isa ErrorException ? e.msg :
          e isa AddressInUseError ? string("address already in use: ", e.address) : nothing
    text = msg isa String ? string(type, ": ", msg) :
        string(type, " (its contents are withheld: a compiled executable prints an uncaught exception's raw fields)")
    return LoggedException(type, text)
end

"""
    Nitro.startup_failure_text(e) -> String

One line that says what `e` was, built without its values, for an executable's `@main` to print
when start-up fails. In a `juliac` executable an exception that escapes `main` is printed field by
field, `SecretString` contents included, so the entry point catches it and prints this instead
(docs/src/tutorial/deployment.md has the recipe).

The line is the exception type's name, then:
- the message of an `ArgumentError` or an `ErrorException` whose `msg` is a `String`, which
  covers Nitro's own start-up refusals;
- the address of an [`AddressInUseError`](@ref Nitro.Core.Errors.AddressInUseError), a port
  already in use;
- the `text` of a [`LoggedException`](@ref Nitro.Core.Errors.LoggedException), which is what `serve`
  throws in a juliac executable (#752);
- for anything else, a fixed note that the contents are withheld.

It never calls `showerror` or `show`, which a trimmed image cannot dispatch for an arbitrary
exception, so it is safe in a trimmed and an untrimmed executable alike. A message that quotes a
value still prints that value: Nitro's own messages do not.

Public, not exported: call it as `Nitro.startup_failure_text(e)`.
"""
startup_failure_text(@nospecialize(e))::String = _value_free(e).text

public LoggedException, startup_failure_text, AddressInUseError, ErrorInfo

"""
    UnsupportedMediaTypeError(msg::String)

The exception Nitro raises when a request's body has the wrong `Content-Type` for the extractor
that binds it (#327): a `Json{T}`/`JsonFragment{T}` parameter needs `application/json` or an
`application/*+json` type, a `MultipartForm{T}` needs `multipart/form-data`, and a `Form{T}` needs
`application/x-www-form-urlencoded` (#345). A missing `Content-Type` is the wrong type too, except
for `Form{T}`, which still reads an untyped body as a form. `handle_error` answers it with a fixed
`415 Unsupported Media Type`, and it is logged at `@debug` only, like a `ValidationError`.

Why a JSON body sent as `text/plain` is refused rather than parsed: `text/plain`,
`application/x-www-form-urlencoded` and `multipart/form-data` are the CORS "simple" types, so a
cross-site page can send any of them — or no type at all — without a preflight. An API that
reads JSON regardless of the type accepts a forged cross-site request exactly as it accepts its
own client's. Express's `json()` and Spring's `@RequestBody` refuse it the same way.

`msg` names the parameter and the type it needs, never the `Content-Type` the client sent.
"""
struct UnsupportedMediaTypeError <: Exception
    msg::String
end

function Base.showerror(io::IO, e::UnsupportedMediaTypeError)
    print(io, "Unsupported Media Type: $(e.msg)")
end

"""
    WorkerUnavailableError(msg::String)

The exception an App-first worker call raises when its `App` has **no worker runtime installed**
([#322](https://github.com/PingoLee/Nitro.jl/issues/322)): `submit_task(app, …)`,
`get_task_status(app, …)` and the rest of the `Nitro.Workers` task API that takes an `App` first.

Those calls never fall back to `default_runtime()`. That runtime has none of the app's policy
(no queue authorizer, no error redactor, no retention), so a request that arrived before
`worker_startup(app)` had installed the app's runtime would silently skip the app's authorization.

`handle_error` answers it with a fixed `503 Service Unavailable`. It is logged at `@warn`
without a backtrace: the message is fixed text naming the extension key and the fix, and carries
no request data. That keeps a misconfiguration visible without a stack trace per request. A
`503` is also the honest answer for the one legitimate way to reach it: a request landing
between `terminate()` uninstalling the runtime and a later `serve()` reinstalling it.
"""
struct WorkerUnavailableError <: Exception
    msg::String
end

function Base.showerror(io::IO, e::WorkerUnavailableError)
    print(io, "Worker Unavailable: $(e.msg)")
end

"""
    WorkerCapacityError(kind::Symbol, msg::String)

The exception a worker submission raises when accepting it would exceed a limit
([#324](https://github.com/PingoLee/Nitro.jl/issues/324)). Nothing is written when it is thrown:
no record, no queued item, and a previous run of the same key is not displaced.

| `kind` | Limit | `handle_error` answers |
|---|---|---|
| `:runtime` | `WorkerRuntime(store; max_concurrent_runs)`, async runs in flight (64 by default) | `503 Service Unavailable` |
| `:queue` | a declared queue's buffer (100 items by default), or an `External(…; max_pending)` queue's backlog in the store | `503 Service Unavailable` |
| `:owner` | `WorkerRuntime(store; max_runs_per_owner)`, one owner's live runs (off by default) | `429 Too Many Requests` |

A submission to a full queue fails fast rather than blocking the request in `put!`, where one owner
could fill the queue and hang every other user's request. The first two are
the server's capacity, hence `503`. The third is this caller's quota, hence `429`. Either way it
is logged at `@debug` only, with no backtrace.
"""
struct WorkerCapacityError <: Exception
    kind::Symbol
    msg::String

    function WorkerCapacityError(kind::Symbol, msg::String)
        kind in (:runtime, :queue, :owner) ||
            throw(ArgumentError("WorkerCapacityError kind must be :runtime, :queue or :owner, got :$kind"))
        return new(kind, msg)
    end
end

function Base.showerror(io::IO, e::WorkerCapacityError)
    print(io, "Worker Capacity ($(e.kind)): $(e.msg)")
end

"""
    ClaimPoisonedError(queue_name::String, exception_type::Type)

What `claim_next!` throws when a **second** head row of `queue_name` does not decode in one call
([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). The first one is failed out of the way,
so a single bad row does not block the queue. A second one says the cause is probably not the rows
(a decode regression, say), and failing a whole backlog would be irreversible, so the store writes
nothing more and throws this instead.

A consumer must **stop claiming from that queue** on it, not retry: the limit is one failed row per
call, so a retry loop would still fail the whole backlog, one row at a time. It is its own type so a
consumer can match on it rather than on message text. It carries the exception's type and never its
message, which may quote stored application data.
"""
struct ClaimPoisonedError <: Exception
    queue_name::String
    exception_type::Type
end

function Base.showerror(io::IO, e::ClaimPoisonedError)
    print(io, "ClaimPoisonedError: a second head row of queue '$(e.queue_name)' does not decode ",
          "($(e.exception_type)); refusing to fail more of the queue, since the cause is probably ",
          "not the rows themselves")
end


"""
    StoreInterfaceError(f::Function, store_type::Type)

The exception a pluggable store backend raises when it is handed a call it never implemented.

Nitro has two store contracts — `AbstractWorkerStore` for the worker queue and
`AbstractSessionStore` for sessions — and both are open for third-party backends. Each
required method carries a fallback defined on the *abstract* type; reaching that fallback means the
concrete store did not define the method, so this is thrown instead of letting the call fail far
downstream with a bare `MethodError` that names neither the contract nor the missing piece.

The message names the method, the offending store type, and where the contract is documented.

# Not a substitute for `MethodError`

The fallbacks are typed at the contract's *documented* argument types, never `args...`. A call whose
positional arguments do not match the contract at all therefore still raises an ordinary
`MethodError` — a caller-side mistake keeps reporting as one, rather than being mislabelled as a
missing backend method.
"""
struct StoreInterfaceError <: Exception
    f::Function
    store_type::Type
end

"""
    implements_contract_method(f, S::Type, abstract_store_type::Type, store_index::Int) -> Bool

Whether `S` itself contributed a method of `f` — that is, a method whose store-position parameter
is something narrower than `abstract_store_type` and that `S` satisfies.

This is what both store contracts use to answer "did this backend implement the method", and it
deliberately asks about *presence*, not about signature compatibility. Checking the exact call
signature instead sounds stricter and is worse: a contract method is written
`(::MyStore{K,V}, ::K, ::V)` as often as `(::MyStore, ::String, ::Any)`, and a probe pinned to
either shape reports the other as missing.

`store_index` is 1-based over the *arguments*. Every contract method takes the store first today,
so it is 1, but the probe does not assume that: a callback-first method would pass 2.

It errs toward **over**-reporting, never under-reporting, which is the safe direction for a
conformance check: a method typed on a union that reaches outside the contract's hierarchy —
`f(::Union{MyStore, Nothing}, …)` — satisfies dispatch but is not counted here, so such a backend
sees a spurious name in `missing_store_methods`. Narrowing the search to the contract's own
hierarchy is what makes the opposite mistake impossible, and a false "you are conforming" is the
one that turns the check into theater.
"""
function implements_contract_method(f::Function, S::Type, abstract_store_type::Type, store_index::Int)
    for m in methods(f)
        params = Base.unwrap_unionall(m.sig).parameters
        length(params) >= store_index + 1 || continue
        # Re-apply the method's `where` clause before testing. A method written
        # `(::MemoryStore{K,V}, ::K, ::V) where {K,V}` has FREE type variables in its unwrapped
        # store parameter, and `MemoryStore{String,Dict} <: MemoryStore{K,V}` is not true of a
        # free `K`/`V` -- so an unwrapped test reports every parametric backend as missing.
        P = Base.rewrap_unionall(params[store_index + 1], m.sig)
        P isa Type || continue
        P === abstract_store_type && continue
        # `P` must sit INSIDE the contract's own hierarchy. Without this, any method of `f` that
        # happens to accept `S` counts -- which is harmless for the functions Nitro owns, but
        # `Base.get` is part of the session contract and belongs to Base. One unrelated package
        # defining a `Base.get` broad enough to accept a store would make every store report as
        # conforming: a false NEGATIVE, which is the failure mode that turns a conformance check
        # into theater.
        P <: abstract_store_type || continue
        S <: P && return true
    end
    return false
end

"""
    store_contract_error(f, abstract_store_type, store_index, args...)

Decide, at the moment a contract fallback is reached, whether this is a missing backend method or
a caller-side mistake — and raise the honest one.

A fallback is defined on the abstract store type with every other parameter left at `Any`. That
width is required: a fallback pinned to the contract's exact argument types is *ambiguous* with a
backend that types one of its own parameters more loosely (`::AbstractString` where the contract
says `::String` — which is how Nitro's own public API is written), and Julia may then resolve the
call to the fallback instead of to the store's method. Ambiguity is a far worse failure than an
imprecise error message.

The cost of that width is that the fallback also catches a caller who passed the wrong positional
type to a perfectly conforming store. Hence this check: if the store's type contributed a method
of its own, the arguments are what did not match, so an ordinary `MethodError` carrying the real
arguments is raised. Only a store that implemented nothing gets `StoreInterfaceError`.
"""
@noinline function store_contract_error(f::Function, abstract_store_type::Type, store_index::Int, args...)
    store = args[store_index]
    if implements_contract_method(f, typeof(store), abstract_store_type, store_index)
        throw(MethodError(f, args))
    end
    throw(StoreInterfaceError(f, typeof(store)))
end

function Base.showerror(io::IO, e::StoreInterfaceError)
    name = nameof(e.f)
    println(io, "StoreInterfaceError: `", e.store_type, "` does not implement `", name,
                "`, which its store contract requires.")
    print(io, "Define a method `", name, "(::", e.store_type, ", ...)`. ",
              "The full contract is in the docstring of the abstract store type ",
              "(`?AbstractWorkerStore`, `?AbstractSessionStore` or `?AbstractRefreshTokenStore`); ",
              "`missing_store_methods` / `missing_session_methods` / `missing_refresh_store_methods` ",
              "list everything a type is ",
              "still missing; `missing_claim_methods` lists the worker store's optional claim ",
              "capability, which only a store backing an external queue needs.")
end


"""
    is_unrecoverable(e) -> Bool

True for the exceptions that are **not failures of the guarded operation** — the conditions the
runtime raises about *itself*. A `try`/`catch` on a request path exists to turn a failure into a
response; these three are not failures, so swallowing one reports a broken process as a routine
outcome and keeps serving:

- `StackOverflowError` — Julia's own report is *"program state may be corrupted, so further
  execution might be unreliable"*, and on some Windows hosts the process does not survive it
  at all (#301). `JSON.parse` raises it on a deeply-nested value: measured on a
  `Threads.@spawn` task, which is the stack every Nitro request runs on, at nesting depth
  ~3100 — ~3.1 KB of unclosed `[[[…`, which is a **4.1 KB** bearer token once base64url
  encoded, inside nginx's and Apache's default header limits. Request input does not get
  there: every request-data parse goes through `BodyParsers._parse_json_bounded`, which
  rejects nesting past `MAX_JSON_DEPTH` (512) as malformed JSON before the parser recurses
  (#314). Catching the overflow is not the defence; bounding the input is.
- `OutOfMemoryError` — same class, one resource over.
- `InterruptException` — a catch that eats it makes Ctrl-C a no-op.

### Which sites use this, and which deliberately do not

The criterion is **"a request can make this block raise one of the three"**. In practice that
means the guarded expression reaches `JSON.parse`, which is the only recursive parser on
Nitro's request path. Its depth is bounded (#314), so request input alone should not
overflow it — the rethrows below stay as the backstop for what the bound does not cover: a
regression in the bound, an `OutOfMemoryError`, an interrupt, and the application code several
of these sites call (a user's `validate_token`, a user's session store):

| site | guarded expression |
|---|---|
| `src/middleware/auth_middleware.jl` ×2 | the user's `validate_token` (reaches `decode_jwt` → `JSON.parse`) |
| `src/utilities/bodyparsers.jl` ×5 | `_parse_json_bounded` — plus `URIs.queryparams`, which does NOT recurse and rides along so the parsers in one file cannot drift apart: `formdata(req)` turns a decode error into a `ValidationError` (#1164), `formdata(res)` into an empty form; the fifth is `json(req, T)`'s wrap into a `ValidationError` (#326). `multipart` needs none: it catches only the multipart parser's own exception types, and rethrows everything else (#965) |
| `src/utilities/misc.jl` ×5 | `_app_rendered`'s call of the app's `error_response` (#1096); `parseparam`'s `_parse_json_bounded(str, T)` fall-through — reached by **any** scalar path/query parameter, since `parse(Int, str)` fails first and lands there — plus `parsebody_union`'s member loop, the same shape for `Body{T}` (#345) |
| `src/extractors.jl` ×8 | `safe_extract`'s `f()` (the extractor body, i.e. the parsers above), the app's session store, `Claims{T}`'s bind and the three in its refusal diagnosis (#527), and `validator_verdict`'s call of an app validator with `global_validate_identity`'s method lookup for its fault (#595) |
| `src/middleware/csrf_middleware.jl` ×2 | `getform`/`getjson` |
| `src/middleware/session_middleware.jl` ×2 | `_end_session!`'s delete through the app's session store, and `_validator_marker`'s call of the app's `validator` (#602) |
| `src/types.jl` ×1 | `_call_auth_hash_hook`'s call of the app's `session_auth_hash` (#602) |
| `src/middleware/access_log.jl` ×3 | `AccessLog`'s app hooks on the request task (#649): `_skips` (the `skip` hook), `_annotate` (the `annotate` hook), and `_capture!`, which `_annotate` runs inside and which would otherwise swallow its rethrow one frame up |
| `ext/NitroPormGExt.jl` | directly (#904): a Ctrl-C during a query leaves PormG as the bare `InterruptException` (PormG #1723). **Every catch in the ext that guards a PormG statement** opens with `is_unrecoverable(e) && rethrow()`, and **every PormG statement in the ext runs inside such a catch** (#917): a method with no catch of its own opens one, unless it is only ever called inside another. `test/extensions/pormg_catch_policy_tests.jl` holds both to it. Among them: the PormG stores' reads of their own stored JSON (#344) -- the session query and decode in `Base.get(::PormGSessionStore, …)`, which `SessionMiddleware` calls per request; `_parse_stored_json` for a task's `result`/`watchers`; `_listed_task`, which would otherwise swallow what `_parse_stored_json` rethrows one frame up; and `_claim_row!`'s decode of the head row a consumer claims (#514) -- and the session prune, which runs on the janitor (group 2 below) and swallows every other failure |
| `src/Workers/jobs.jl` ×2 | a named job's arguments (#514): `_encode_job`'s serialize-and-bind-back at submit, and `NamedJobRun`'s bind of the stored JSON when the run starts. Both reach `JSON.parse` through `stored_json_bind` (`json_bind` without the request field cap, since arguments are stored data), and the run-side one turns every other failure into a terminal `JobError` |
| `src/Workers/types.jl` ×1 | `_settled_cause`: every check of a linked run's request (`parent`) that the executor makes outside the callback, each of which may run the request's disconnect probe: a queued item's dequeue check (#906), the attempt loop's checks between attempts (the `TaskCancelledError` test, `_backoff_wait`, the check after the backoff) and `_cancel_task!`'s message (#909). Every other failure counts as no cause, so the run goes on to its own outcome; a callback's own check (the public `cancel_reason`) still throws, and the attempt loop records that as the attempt's failure |

`src/extractors.jl`'s `safe_extract` is the load-bearing one: without it the parsers' own rethrow is
a no-op for `Json{T}`/`JsonFragment{T}` routes, because it would be caught one frame later and
relabelled a `ValidationError` → 400.

The sites that keep the narrower `e isa InterruptException && rethrow()` do so for **three
different reasons**, and conflating them is how this list rots:

1. **Nothing recursive is reachable.** `src/types.jl` `_pathparams_uncached` and
   `_queryvars_uncached` (`unescapeuri`, `queryparams`), `src/utilities/fileutil.jl`
   `mount_remainder`, `src/utilities/misc.jl` `_log_target_path` (`URIs.URI`), and
   `src/core/h1conn.jl` `_h1_swallow!` (`readbytes!`, the 413's pre-response swallow). All scan-based; no request
   input makes them overflow, so widening them would be churn.
2. **Not a request path — a background task, where the caught failure has no request to fail.**
   `_janitor_loop` (`src/middleware/janitor.jl`) and the Workers retention scheduler's
   `_cleanup_scheduler_loop` — with the two catches in `_recover_zombie_tasks!` that its tick
   reaches (`src/Workers/api.jl`) — are supervisor loops: they call application-supplied store
   code, so by the argument below they would otherwise qualify. They stay narrow because the
   #190 janitor discipline is that one bad tick must not kill the janitor, and a dead sweeper is
   worse than a swallowed tick. The interrupt their per-tick catches rethrow lands in an **outer
   handler that ends the loop with a `@warn`** rather than killing the task (#369). In a
   background task a rethrow reaches nobody who can act on it, and swallowing it and looping on
   makes the loop the task every later Ctrl-C lands in. The reasoning is canonical next to
   `_cleanup_scheduler_loop`. Its third per-tick catch, around `_requeue_expired_tick!` (#514),
   is the same shape, and so is `_warn_stranded_external`'s catch on `start!`, whose failure
   costs a warning and never the start, and the two of `_cancel_left_pending!` (#1224), which runs there too. A consumer process's loops (`src/Workers/consumer.jl`,
   #514) are this group too: `_claim_loop`, `_claim_one`, `_heartbeat_loop`, `_consumer_requeue!`
   and the run task's `_run_claimed!`/`_hand_back!` catch-alls. They rethrow only the interrupt.
   The loops' outer handlers turn it into a drain request rather than a `@warn` and an exit,
   because the heartbeat must keep renewing while the drain runs. `_drain!`'s catch is
   shutdown code and swallows everything (#427). `pormg_nitro_pools`' per-key close
   (`ext/NitroPormGExt.jl`, #161) runs after the drain, with no request left to fail: one key
   that cannot be closed costs a logged error and never the keys after it, and the interrupt goes
   on to `stopped`, which defers it like any hook's. `src/response.jl`'s `_run_sse_producer` (#160) is the same
   discipline one level down: the producer task nothing waits on, where the expected failure is
   the client disconnecting. After the interrupt rethrow it ends quietly when
   `process_exiting()` says the failure is the exit's own wake (#777), before it classifies
   anything. `AccessLog`'s writer (`_run`/`_flush!` in
   `src/middleware/access_log.jl`, #649) is this group too: the app's sink failing with an
   overflow costs one dropped batch, and an interrupt ends the drain with a `@warn`, the janitor's
   shape. `_run_lifecycle` (`src/routeendpoint.jl`, #892) belongs here too: under the JIT it
   catches what escapes Nitro's own hook runner, rethrows the interrupt for the broadcast's caller
   to defer (#185), and hands anything else back to be raised once the lifecycle is done, so an
   overflow is still raised, only later, as `_lifecycle_call` already carries one in a trimmed
   build. Do not "fix" these to match the table above.
3. **The error boundary itself — the place the other two are MEANT to arrive.** `ErrorBoundary` in
   `src/core/framework_middleware.jl` (#256) wraps the whole middleware chain so that what this
   predicate lets through gets logged and answered with a 500. Widening it would send
   `StackOverflowError`/`OutOfMemoryError` straight back to the server as the bare 500 it exists to
   replace (Nitro's loop logs it once, `_h1_report_escaped`). Only the interrupt goes past it. The
   console access log's `_console_skips` (`src/core/framework_middleware.jl`, #649) keeps the same
   narrow form for the same reason: it runs OUTSIDE the boundary, so the app's `access_log_skip`
   hook overflowing is logged as a warning rather than rethrown into the server.

Group 1 also holds `_gc_target_bytes` in
`src/core/lifecycle.jl` (a `ccall`, #299).

The drain of Nitro's own HTTP/1.1 loop (`_h1_close_listener!`, `_h1_close_idle!` and
`AppContext._force_close` in `src/core/h1server.jl`) is shutdown code too: each catch wraps one
socket `close`, rethrows only the interrupt, and swallows the rest. A socket that will not close
costs nothing the drain can act on, and must not stop it closing the others. The lingering close
(`Messages._linger_drain!` in `src/messages.jl`, which the loop's `_h1_close_lingering!` (#1027) and
a WebSocket's `_close_transport!` (#1079) both run) is group 1: one catch around a half-close, a
read-deadline setter, a bounded wait for the WebSocket's read task and a `readbytes!` loop that
discards bytes, scan-based. It rethrows only the interrupt, since a reset, a passed deadline or a
socket `_force_close` closed underneath all mean the same thing there: the linger is over, and the
connection closes.

The precompile workload's live round trip on Nitro's own HTTP/1.1 loop (`src/precompile.jl`) is
group 2's argument at build time: no request, no caller that could act on the failure, and a failure
that costs warmth, never correctness. Its one catch rethrows only the interrupt, so a Ctrl-C during
`Pkg.precompile` still stops it, and logs anything else at `@debug` while precompilation goes on.

`src/middleware/extract_ip.jl` uses the predicate despite belonging to group 1.

Three catch-alls sit outside every group because they swallow nothing: `_endpoint_thunk`
(`src/routeendpoint.jl`, #718), `_lifecycle_call` (the same file, #719) and `_handing_back`
(`src/context.jl`), the far side of a trimmed build's `ccall`s, where an exception must not unwind
through the foreign frame. Each returns what
it caught as a value, and the caller's side throws it again, as itself, so an interrupt or an
overflow reaches the catch it would have reached from a direct call. For `_lifecycle_call` the
caller, `_run_lifecycle`, throws only an interrupt at once: any other failure of Nitro's own hook
runner is kept by the broadcast and thrown, as itself, once the rest of the lifecycle has run
(#892). Under the JIT `_run_lifecycle` calls the runner directly, in its own narrow catch: it
rethrows the interrupt, which the broadcast's caller defers (#185), and logs anything else with
its backtrace before handing it back the same way. It is not a request path, so it stays narrow.

### The executors' per-attempt catch uses the predicate and deliberately does NOT rethrow

The per-attempt `catch` in both worker executors — `_execute_task_async` (`src/Workers/api.jl`)
and `_execute_queued_task` (`src/Workers/queue.jl`) — treats the three as **terminal**, in the
same arm as `TaskTimeoutError` and a named job's `JobError` (#514): no retry, recorded `FAILED`
through `_fail_task!`, never rethrown (#367).

- **Not retried**: a retry re-runs a callback that has just overflowed the stack or exhausted
  memory, and on some Windows hosts the overflow ends the process (#301). An interrupt is the
  operator's Ctrl-C (under `julia -t 1` it can land on any task) or the callback's own. Neither is
  a transient failure.
- **Not rethrown**: nothing is waiting to receive it. The async run is a detached task, and the
  queue processor's catch-all logs and drops the item. Either way the record would stay
  `RUNNING` until a zombie sweep marked it failed with no hint of why, where `FAILED` with the
  exception's type is the honest record. It is group 2's argument one level down: a background
  task, where the failure has no request to fail.
- **One exception, checked before all of it**: when `process_exiting()` says the failure is the
  exit's own wake, the catch (`_run_attempts!`, shared by both executors and a consumer's run)
  returns without a read, a write or a log (#807). There the record staying `RUNNING` *is* the
  honest one: the process ended under the run, which then sits where a crash would have left it.
- **The completing write has its own catch, outside the attempt's `try`** (`_record_outcome!` in
  `src/Workers/queue.jl`, #918), so a store that throws while recording a callback that returned is
  never read as the callback failing and retried. It applies the predicate the same way, after the
  same `process_exiting()` check: the three are recorded `FAILED` and never rethrown, on all three
  paths. Anything else goes to the caller's `on_complete_failed`: in process,
  `_record_unstored_outcome!` records `FAILED` once and, should that write throw too, catches
  everything and leaves the record `RUNNING` for the zombie sweep. A consumer calls the same
  function (#1007), and there a row whose failure write threw too is left to its lease.

Those three groups plus the sites in the table are every `e isa InterruptException && rethrow()`
in `src/`; `grep -rn 'isa InterruptException && rethrow()' src/` is the audit, and a hit it
returns that no group names is a site that owes this list a line. (Sites are named by function
rather than line where the file churns; the grep is the source of truth for where they are.)

Use it as a **predicate with a lexical `rethrow()`**, never wrapped in a helper that rethrows for
you — the no-argument `rethrow()` preserves the original backtrace, which is what
`handlerequest`'s `exception=(error, catch_backtrace())` ends up logging:

```julia
catch e
    is_unrecoverable(e) && rethrow()
    nothing
end
```

### Why a deny-list, when `decode_jwt` argues for an allow-list

`src/Auth/jwt.jl` catches `ArgumentError` and rethrows the rest, and says why: *"Naming the
exceptions to rethrow means keeping that list correct forever; naming the one to catch cannot
rot."* That is right **there** and does not generalize. The expression `decode_jwt` guards is
Nitro's own code — a closed set, so an allow-list is expressible. The call sites here guard
**arbitrary application code** (a user's `validate_token`, a user's session store) or a parser
whose full error surface is a dependency's business. There is no closed set to name, so an
allow-list would turn every ordinary failure into a 500 — a far bigger break of the contract than
the one this predicate prevents. The deny-list is not the weaker choice at these sites; it is the only
representable one.

Deliberately **not exported**: this is internal vocabulary, imported explicitly per call site.
"""
@inline is_unrecoverable(e) =
    e isa InterruptException || e isa StackOverflowError || e isa OutOfMemoryError

"""
    process_exiting() -> Bool

`true` once the process has run its last `atexit` hook and is about to run its finalizers: the
window in which a failure in a background task is the exit's doing, not the task's (#777).

Exit runs **every** finalizer, reachable objects' included, and a `Timer`'s wakes whatever waits on
it with `EOFError` (#772). So a task parked in `sleep` at exit wakes, on another thread, with an
exception it did nothing to earn, while thread 1 tears the process down. A catch-all that logs
that is noise at best, and at worst it compiles and prints code during teardown, which can crash
the process (#772). A catch site in a background task that runs application code
checks this first and ends quietly. The janitors do not need it: they park on a `Base.Event`, which
no finalizer wakes (`src/middleware/janitor.jl`). A Workers callback is application code with the
same exposure: its executors' attempt loop checks it before it reads or writes the run's record
(#807), so a run the process exits under stays `RUNNING` rather than being recorded `FAILED`
during teardown. A consumer's lease heartbeat checks it after every park (#881): exit wakes the
heartbeat's `Timer` too, and a renewal then would be a store write during teardown.

It reads `Base._atexit_hooks_finished`, which `Base._atexit` sets after the last hook and before
it returns to the runtime that runs the finalizers: Base's documented order, *atexit hooks run
before object finalizers*. That global is internal, so `test/sse_tests.jl` pins that it exists and
is a `Bool`. A Julia that renames it fails that test, not this read inside a catch. A Nitro-owned
`atexit` hook setting a flag of its own would carry the same meaning, but it needs an `__init__`
and makes a dynamic call into Nitro at exit, which a `juliac --trim` executable would have to be
shown to survive. Reading Base's flag needs neither.

Call sites: `_run_sse_producer` (`src/response.jl`), `_run_attempts!` and the queue
processor in `_spawn_queue_processor` (`src/Workers/queue.jl`), and `_heartbeat_loop`
(`src/Workers/consumer.jl`). Deliberately **not exported**.
"""
process_exiting()::Bool = Base._atexit_hooks_finished

end
