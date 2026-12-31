# Middleware API

A middleware is a function `handle -> req -> resp`, and a middleware list accepts one directly.
Several of the factories below instead return a [`LifecycleMiddleware`](@ref Nitro.Core.Types.LifecycleMiddleware) — a request function bundled with `on_startup`/`on_shutdown`/`on_stopped` hooks
that `serve()` and `terminate()` run, so the middleware can own a background task or a connection
pool for as long as the server is up. `serve()`, `path()` and `urlpatterns()` take either form; only code composing
a chain by hand needs the `.middleware` field. The type is not exported, so construct one as
`Nitro.LifecycleMiddleware(...)`. A hook that throws is logged and the rest still run. A failure
of Nitro's own hook runner does not skip the hooks after it either: the lifecycle finishes, and
`serve()` or `terminate()` raises the failure then.

**A middleware returns a `Response`.** Nitro checks that once, where the global middleware
chain hands its result to the framework's own outer layers (the error handling, `SecurityHeaders`,
the access log, the transport). A value that is anything else is answered with a `500`
(`{"message": "500: Internal Server Error"}`, or what the app's `error_response` builds). One `@error` record names the value's type and the
matched route's pattern, never the value. Inside the chain nothing is checked, so under
`serve(serialize = false)` route and global middleware still receive a handler's raw value and
may turn it into a response. Nitro's own layers that add headers to the response (`Cors`,
`SessionMiddleware`, `CSRFMiddleware`, `RateLimiter`, `SecurityHeaders`) pass such a value through
untouched. The one exception is a `WEBSOCKET` handler under
`serialize = false`, which has already taken the connection: whatever it returns
(usually `nothing`) is not an error.

**A middleware that throws** is handled the same way as a handler that throws, as long as
`catch_errors=true` (the default for both `serve()` and `internalrequest()`). Unless the app has an
[`error_response`](@ref "Your own error bodies"), each body is
`{"message": "<status>: <reason phrase>"}`, fixed per status, and never carries the error's own
message. An `ApiError` is the exception: its message or payload is written for the client.

| Error | `kind` | Status | Logged | What can replace the response |
|---|---|---|---|---|
| [`ApiError`](@ref) | `:api_error` | its own, `400` to `599` | `@debug` for a `4xx`, `@error` for a `5xx`; its status only, never its message or payload | `error_response` |
| `ValidationError` | `:validation` | `400` | `@debug` | `error_response` |
| `UnsupportedMediaTypeError` | `:unsupported_media_type` | `415` | `@debug` | `error_response` |
| a [streamed body](@ref stream-body) over the route's `max_body_bytes`, or its text fields over 8 MiB | `:body_too_large` | `413` | `@debug` | `error_response` |
| a streamed body not received within `read_timeout` | `:body_timeout` | `408` | `@debug` | `error_response` |
| a streamed body that ended early: the client left, or its chunked framing is malformed | `:body_incomplete` | `400` | `@debug` | `error_response` |
| `RefreshTokenError` (a refused refresh token, see [Authentication](auth.md)) | `:refresh_token` | `401` | `@debug`, with the refusal's `reason` only, never the token | `error_response` |
| `AuthorizationError` | `:authorization` | `403` | `@debug`, without the error's message, which can name a caller-chosen queue or task key | `error_response` |
| `WorkerUnavailableError` (an App-first worker call on an `App` with no worker runtime installed) | `:worker_unavailable` | `503` | `@warn`, without a backtrace | `error_response` |
| `WorkerCapacityError` (a worker limit reached) | `:worker_capacity` | `503`, or `429` for a per-owner quota | `@debug` | `error_response` |
| any other exception | `:internal` | `500` | `@error`, with its backtrace | `error_response` |
| a middleware that returned something else than a `Response`; a request a route's middleware sent to a route with other middleware; a handler not registered with `path` | `:internal` | `500` | `@error`, with the route | `error_response` |
| no usable credential: `BearerAuth`, `CookieAuthMiddleware`, `Claims{T}` | `:missing_credentials` | `401` | no | `unauthorized` or `claims_unauthorized`, then `error_response` |
| the validator refused the credential, or threw | `:invalid_credentials` | `401` | no | `unauthorized`, then `error_response` |
| a claim or kid guard, or a `Claims{T}` that did not bind | `:forbidden` | `403` | no; `Claims{T}`, `@debug` | `denied` or `claims_denied`, then `error_response` |
| `CSRFMiddleware` | `:csrf` | `403` | no | `error_response` |
| `CrossOriginProtection` | `:cross_origin` | `403` | no | `error_response` |
| `RateLimiter`, over the limit | `:rate_limited` | `429` | no | `error_response` |
| `RateLimiter`, no address, a full client store, or a failure of its own | `:rate_limiter_unavailable` | `503` | `@warn` once per process for the first two, `@error` for the last | `error_response` |
| no route matched | none | `404` | no | `App(not_found = …)` |
| the route exists for other methods | none | `405` | no | `App(method_not_allowed = …)` |
| `login_required` | none | `302` | no | its `denied` |
| a target the server cannot read as a path; a refused WebSocket handshake | none | `400`; `400`, `403`, `426` or `503` | see [Deployment](../tutorial/deployment.md) | nothing |
| before any middleware: a body over `max_body_bytes`; `max_concurrent_requests` reached | none | `413`; `503` | see [Deployment](../tutorial/deployment.md) | nothing |

The access log records the status either way. An `InterruptException` is not converted; it
propagates.

**What the error log record carries.** Its `exception` is `(e, backtrace)`, where `e` is a
`Nitro.Errors.LoggedException` and not the exception that was thrown. It has two fields: `type`,
the original's type name (`:MethodError`), and `text`, what `showerror` printed for it. Its `show`
prints the same `text`, without colour. So a JSON or structured log sink records exactly what the console shows,
and never the arguments of a `MethodError` or the value in a `TypeError`. Those can hold
a request's query string, a parsed body or a token. Every other log
line Nitro writes with an exception carries the same type. On a request's path, that means the
warnings that `AccessLog` and `access_log_skip` log when a hook or the sink throws, a failed
[`Res.sse`](@ref) producer, a failed streamed response body, and a rate limiter whose decision
threw. Off it, it means a background janitor's failed tick (the session prune of
[`SessionMiddleware`](@ref) or [`SessionPruner`](@ref), the rate limiter's sweep, `AccessLog`'s
retention prune), the serve task's failure, a shutdown that threw, and the eager-Revise hooks. A
prune that runs your own store's code can throw an error whose fields hold a session id; the log
gets its `showerror` text, not those fields. Every worker log line is covered too: see the
[Workers](../tutorial/workers.md) guide.

The `ERROR: ` record of a `500` also says which request failed. `method` is the request's method, or
`"other"` when it is not a standard one. `route` is the pattern the route was registered with, as the
router stores it (`/items/{id}` for `path("/items/<int:id>")`), never the path or the query, which
are the client's. It is `nothing` when no route matched, and when a global middleware threw before
the request was routed; a middleware of the route itself still names its route.

A [`Claims`](@ref) refusal is not on this list because it is not converted at all: the `401` or
`403` its denial factory built is the route's response, served under `catch_errors=false` and
`serialize=false` too, the way a guard's `403` is.

There is one difference: a handler's `500` still passes back out through every middleware, but a
middleware's `500` is produced *above* the chain. It therefore carries no headers from layers the exception skipped,
such as `Cors` or the session cookie, so a cross-origin browser client sees a CORS failure
rather than the `500` itself. The same holds for an `ApiError`, whatever its status: **throw it from
a handler, and return a `Response` from a middleware or a guard**.

An auth validator is a third case. `BearerAuth` and `CookieAuthMiddleware` treat any exception their
validator throws as a refused token, so an `ApiError` thrown there is a `401`, not its own status.

### Your own error bodies

`App(error_response = f)` builds the answer to every error in the table above, whether a handler, an
extractor or a middleware threw it, and to every default refusal of the guards, the auth middleware,
`Claims`, `CSRFMiddleware`, `CrossOriginProtection` and `RateLimiter`. `f(req, info)` returns the `Response`; `info` is a
[`Nitro.ErrorInfo`](@ref Nitro.Core.Errors.ErrorInfo) with the status, the kind of error, and the text
or payload meant to be shown. It never carries the exception, which can quote the request.

```julia
using Nitro
using JSON

function error_envelope(req::Request, info)
    # An `ApiError`'s text is written for the client. A `ValidationError`'s is written for
    # developers: it can name a parameter, a Julia type or a `serve` setting.
    message = info.kind === :api_error ? info.message : ""
    details = info.payload === nothing ? nothing : JSON.JSONText(info.payload)   # JSON text, as is
    return Res.json((; error = (; kind = info.kind, message, details)); status = info.status)
end

app = App(mod = @__MODULE__, error_response = error_envelope)

urlpatterns(app, "",
    path("/orders/<int:id>", (req::Request, id::Int) -> throw(ApiError(409, Dict("code" => "locked", "order" => id)))),
)
```

`GET /orders/7` answers `409` with
`{"error":{"kind":"api_error","message":"","details":{"code":"locked","order":7}}}`, and
`GET /orders/x` answers `400` with
`{"error":{"kind":"validation","message":"","details":null}}`.

An `ApiError` can carry the headers its answer needs, which Nitro adds after `f` returns, so `f`
cannot lose them:

```julia
throw(ApiError(401, "sign in first"; headers = ["WWW-Authenticate" => "Bearer"]))
```

A header `f` set itself keeps `f`'s value, except `Set-Cookie`, which is added beside it. `f` is not told
about them. They go on a copy, so `f` may return one shared `const` response.

The error is logged first, exactly as without a renderer. If `f` throws, or returns anything but a
`Response`, Nitro logs that once at `@error`, with the request's method and route pattern, and sends its
own body for the error. `f` belongs to its
app: a handler that calls `internalrequest(other_app, req)` gets the other app's answer.

**Refusals.** `f` also builds the `401` of `BearerAuth` and `CookieAuthMiddleware`, the `403` of
`claim_required`, `role_required`, `permission_required` and `kid_required`, and both answers of a
`Claims{T}` parameter. `info.kind` is then the reason a denial factory is told: `:missing_credentials`,
`:invalid_credentials` or `:forbidden`. On `BearerAuth`'s `401` Nitro adds the `WWW-Authenticate`
challenge, unless `f` set one. `info.message` is `""` and `info.payload` is `nothing`; which
claim failed is not told.

- A factory given for one place wins: `unauthorized`, `denied`, `claims_unauthorized` or
  `claims_denied` ([Your own error contract](@ref)). Then comes `error_response`, then Nitro's default.
- `f` decides what the refusal looks like, never whether the request is refused. The handler does not
  run even if `f` throws, returns something that is not a `Response`, or returns a `200`.
- `CSRFMiddleware` (`:csrf`), `CrossOriginProtection` (`:cross_origin`) and `RateLimiter`
  (`:rate_limited` for its `429`, `:rate_limiter_unavailable` for its `503`) have no factory; `f` is the
  way to change their body. The headers they need are added after `f` returns: the fresh token cookie
  of a CSRF `403`, and the limiter's `Retry-After` and `X-RateLimit-…`, which replace any `f` set under a name Nitro sends.
- `f` runs for **every** request the rate limiter refuses, so keep it cheap. It can run before the
  session and the user are known.
- A refusal is a response of the route, so it passes back out through `Cors` and `SessionMiddleware`
  as before, and it is not logged. It is rendered under `catch_errors = false` and `serialize = false`
  too, which stop only the conversion of exceptions.

`f` is not called for:

- a `404` or `405` miss: set those with `App(not_found = …, method_not_allowed = …)`;
- `login_required`, whose answer is a redirect. Give it a `denied` for anything else;
- the response a guard or a middleware of your own returns. Build that one in your format yourself;
- a WebSocket handshake the route itself refuses (a middleware in front of it is rendered as usual), whose client reads the status and not the body;
- what the server answers before any middleware runs: a `413` for a body over the cap, and
  `serve(max_concurrent_requests = …)`'s `503`.

#### One envelope for the whole app

Three settings cover every error an app's own code and middleware can answer with: `error_response`,
and the two misses. Here the same function builds all three:

```julia
using Nitro
using JSON, Dates

# The one place that knows the format.
envelope(status, code, message = nothing, details = nothing) =
    Res.json((; error = (; code, message, details)); status)

function app_error(req::Request, info)
    message = info.kind === :api_error && info.message != "" ? info.message : nothing
    details = info.payload === nothing ? nothing : JSON.JSONText(info.payload)
    return envelope(info.status, info.kind, message, details)
end

const NOT_FOUND          = envelope(404, :not_found)              # one value, shared by every miss
const METHOD_NOT_ALLOWED = envelope(405, :method_not_allowed)     # Nitro adds `Allow` on a copy

struct NewOrder
    item::String
    quantity::Int
end

show_order(req::Request, id::Int) =
    id == 7 ? Res.json((; id)) : throw(ApiError(404, "no such order"))

create_order(req::Request, body::Json{NewOrder}) = Res.json((; item = body.payload.item); status = 201)

function build_app(validator)
    app = App(mod = @__MODULE__, error_response = app_error,
              not_found = NOT_FOUND, method_not_allowed = METHOD_NOT_ALLOWED)
    auth = BearerAuth(validator)
    urlpatterns(app, "/orders",
        path("/<int:id>", show_order; method = "GET", middleware = [auth]),
        path("/", create_order; method = "POST", middleware = [auth]),
        path("/<int:id>", (req, id::Int) -> Res.status(204); method = "DELETE",
             middleware = [auth, GuardMiddleware(role_required("admin"))]),
        path("/quote", req -> Res.json((; price = 10)); method = "GET",
             middleware = [RateLimiter(rate_limit = 1, window = Minute(1))]),
    )
    return app
end
```

Every refusal now has one shape: `{"error":{"code":…,"message":…,"details":…}}`. No guard, no
middleware and no handler had to be told about it.

The authorization guards (`GuardMiddleware` and friends) are on
[Authorization And Secrets](@ref); the session middleware is on [Cookies And Sessions API](@ref).

## Ordering Global Middleware

`serve(app; middleware = [...])` runs its list top-down: the first entry is the outermost layer,
which sees the request first and the response last. Group middleware (`include_routes`) and route
middleware (`path`) run after the whole global list, and never on a request no route matches, so
what must see every request stays global. The order below satisfies every constraint Nitro's
layers have; leave out the ones you do not use:

| Order | Layer | Why it sits here |
|--:|---|---|
| 1 | `ExtractIP` | Resolves the client address `getip(req)` returns. Everything that reads it on the way in (the rate limiter, your own layers) must come after it. |
| 2 | `AccessLog` | Records every request that reaches it, including the ones a layer below refuses (a `429`, a CSRF `403`), with the address `ExtractIP` resolved. It reads that address after the request was handled, so it may also come before `ExtractIP`. |
| 3 | `RateLimiter` | Refuses a flood before any session is loaded or body parsed. |
| 4 | `Cors` | Answers a preflight (`OPTIONS`) itself, before routing and before anything that needs credentials, since a preflight carries none. On every other request it adds its headers to whatever comes back from below, a `401` or `403` included, so a browser can read the refusal. |
| 5 | `SessionMiddleware` | Loads the session the layers below read. |
| 6 | `CSRFMiddleware` or `CrossOriginProtection` | `CSRFMiddleware` checks a token signed with the session id, so it must be inside `SessionMiddleware`. `CrossOriginProtection` needs no session; put it in the same place. |
| 7 | your own global layers | They run with the address, the session and the CSRF check already done. |

Authentication (`BearerAuth`, `CookieAuthMiddleware`) and the guards usually go on a route group
or a route rather than the global list, which keeps public routes public. A
[`LifecycleMiddleware`](@ref Nitro.Core.Types.LifecycleMiddleware) whose request function passes
the request through untouched, such as the one `worker_startup` returns, can go anywhere: only its
start and stop hooks do anything.

## Authentication Middleware

```@docs
BearerAuth
CookieAuthMiddleware
```

## Headers, CORS And CSRF

**Put `Cors` in the global list.** A preflight is an `OPTIONS` request, and a route usually has no
`OPTIONS` method, so the request is a route miss: the router answers `405` and route or group
middleware never runs. A `Cors` placed on a route or a group therefore adds its headers to that
route's responses but never answers its preflight, and a browser refuses the cross-origin request.
To limit CORS to some paths, keep `Cors` global and give it `paths`; a preflight to a path
outside them gets the router's `405`, the correct refusal for a path that did not opt in.

```@docs
Cors
SecurityHeaders
CSRFMiddleware
csrf_token!
Nitro.Core.Middleware.CSRFMiddleware_.issue_csrf_token!
Nitro.Core.Middleware.CSRFMiddleware_.validate_csrf_token
CrossOriginProtection
```

## Rate Limiting And Client IP

```@docs
RateLimiter
Nitro.Core.Middleware.RateLimiterMiddleware.FixedRateLimiter
Nitro.Core.Middleware.RateLimiterMiddleware.SlidingRateLimiter
ExtractIP
extract_ip
getpeerip
```

## WebSocket Origins

```@docs
WebSocketOrigins
```

## Access Log

```@docs
AccessLog
AccessRecord
route_missed
```

## Lifecycle Middleware

```@docs
Nitro.Core.Types.LifecycleMiddleware
Nitro.Core.Types.startup
Nitro.Core.Types.shutdown
Nitro.Core.Types.stopped
```
