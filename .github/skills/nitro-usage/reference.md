# Nitro.jl — API Reference

Exhaustive signatures and defaults for application authors. Load this from
[`SKILL.md`](SKILL.md) only when you need an exact keyword or default; the common path is covered
there.

Everything here is the **public** surface exported by `using Nitro`. Internals (`HOFRouter`,
`register_internal`, `LazyRequest`) are not covered and are not stable.

---

## Routing

```julia
path(pattern::String, handler::Function;
     method::String     = "GET",
     methods            = nothing,        # Vector{String}; overrides `method`
     name               = nothing,        # for reverse lookup via url()
     middleware         = nothing,        # Vector; route-scoped
     cookie_names       = (;),            # (param = "cookie-name",) for Cookie{T}/Session{T}
     claims_unauthorized = nothing,       # this route's Claims{T} factories; nothing = the App's
     claims_denied      = nothing,
     max_body_bytes     = nothing,        # this route's body cap; nothing = serve's, 0 = none
     stream_body        = false,          # middleware first, then a multipart body, large files on disk
     returns            = nothing)        # the JSON it answers: Order, 201 => Order, (200 => Order, 404 => Problem)
```

`returns` is what `Nitro.describe` and the OpenAPI document say the route answers. A type alone is a `200`,
`Nothing` is no body. It is a declaration: **Nitro does not check it while serving**. JSON bodies only.
Refused at `path()`: a status outside 200-599 or given twice, a non-type, a body on `204`/`304`, a
`WEBSOCKET` route.

`max_body_bytes` raises or lowers the request-body cap for one route (an upload), over `serve`'s 64 MiB
default. The server picks it from the path the client sent, **before any middleware, authentication
included**: with a large one, set `serve(max_concurrent_requests = …)` too. Refused on a `WEBSOCKET`
route; not applied by `internalrequest`.

`stream_body = true` is for large uploads: middleware and guards run **before** the body is read, and a
file over 1 MiB goes to `serve(spool_dir = …)` (default `tempdir()`; not a `tmpfs`). `multipart/form-data`
only, through `multipart`, `getfiles`, `getpost`, `Files{…}` or `MultipartForm{T}`; other body extractors are
refused at registration, `text`/`json`/`binary`/`formdata` throw, `req.body` is undefined. Read files with
`open(f)`/`read(f)`, never `f.data`, and **`mv(f, dest)` the ones to keep before returning or queueing a
job**: the rest are removed with the request. CSRF tokens come from the header only. To hash or store an upload
as it arrives with no spool file: `for part in Nitro.MultipartReader(req)`, each part an `IO` with `name`,
`filename` (`nothing` for text) and `content_type`; trust nothing until the loop ends, and never mix it
with `multipart(req)`.

A `cookie_names` key that names no `Cookie{T}`/`Session{T}` parameter of the handler is refused at
registration, and so is a value that is not a valid cookie name.

```julia
urlpatterns(app::App, prefix::String, routes...)       # prefix is REQUIRED — "" for root
urlpatterns(app::App, prefix::String, routes::Vector{RouteDefinition})
include_routes(prefix::String, routes::Vector{RouteDefinition}; middleware = nothing)
include_routes(prefix::String, routes::RouteDefinition...;       middleware = nothing)
# middleware (#439): the group's list, prepended to each route's own. global -> group (outer
# first) -> route -> handler. Shared instances; never runs on a 404/405.
url(app::App, name::String; kwargs...)                 # reverse lookup by route name
# Each app-first call also has an argument-less form bound to a hidden process-wide app
# (`urlpatterns(prefix, routes)`, `url(name; …)`). It still works; new code does not use it.
```

### Path converters

Exactly five. An unknown name throws at `path()` time.

| Converter | Julia type | Example |
|-----------|-----------|---------|
| `<int:id>` | `Int` | `/products/<int:id>` |
| `<str:slug>` | `String` | `/posts/<str:slug>` |
| `<float:rate>` | `Float64` | `/fx/<float:rate>` |
| `<bool:flag>` | `Bool` | `/toggle/<bool:flag>` |
| `<uuid:key>` | `UUID` | `/tokens/<uuid:key>` |

---

## The request object

Exported accessor **functions** over the request — `Nitro.Request` has no `context`,
so these are the only way to Nitro's per-request values. The param and body accessors (`getparams`,
`getquery`, `getjson`, `getform`, `getpost`, `getfiles`, `payload`) parse once per request and
cache, returning a live handle — treat it as read-only. `getsession`, `getsessionid`, `getuser`,
`getprincipal`, `getcsrftoken` and `getip` read a typed field of the request's state; the
writers are `setsession!`, `setuser!` (custom auth middleware), `setip!` and `keep_session!` (save
the session even unchanged). Your own per-request values go in `Nitro.extensions(req)`, a
`Dict{Symbol,Any}` (public, not exported). Headers: `Nitro.header(req, "Accept")` and
`Nitro.hasheader` / `headers` / `headercontains` / `setheader!` / `appendheader!` — public, not
exported, answering as HTTP.jl's functions of the same names.

| Accessor | Type | Notes |
|----------|------|-------|
| `getparams(req)` | `Dict` or `nothing` | Path parameters, percent-decoded once; `nothing` before the router runs |
| `getquery(req)` | `Dict` | Query-string parameters |
| `getjson(req)` | parsed JSON or `nothing` | **Cached** per request; `nothing` unless the `Content-Type` is JSON (#327) |
| `getform(req)` | `Dict` | urlencoded body — **cached**; bad percent-encoding or UTF-8 is a 400 (#1164) |
| `getpost(req)` | `Dict{String, Union{String, Vector{String}}}` | Multipart *text* fields (Django `request.POST`) — **cached** |
| `getfiles(req)` | `Dict{String, Union{FormFile, Vector{FormFile}}}` | Multipart *file* parts (Django `request.FILES`) — **cached** |
| `payload(req)` | `Dict{String,Any}` | Merged: `params > post > form > json > query` |
| `getsession(req)` | `Dict{String,Any}` or `nothing` | Needs `SessionMiddleware` |
| `getuser(req)` | anything, or `nothing` | Set by an auth middleware; a `Principal` only when `jwt_validator` ran without a `user_validator`. For the verified token principal, use `getprincipal` |
| `getprincipal(req)` | `Principal` or `nothing` | The verified token principal, whatever `user_validator` returned; `.kid` is set only for a keyset-verified token. `nothing` = unauthenticated, session-only, or a custom validator's non-`Principal` identity |
| `getip(req)` | `IPv4`/`IPv6` or `nothing` | Needs `ExtractIP`; `getpeerip(req)` for the socket peer (same types) |
| `getcontext(req)` / `getcontext(req, T)` | app context | The object passed to `serve(context = …)`; use the typed form on the request path |
| `setsession!(req, v)` / `setip!(req, v)` | — | The two writers. `v` is a `Dict{String,Any}` / an `IPv4` or `IPv6`, nothing else (a `MethodError`): write `Dict{String,Any}("user_id" => id)`, and parse an address first |

**There are no `req.<property>` shorthands.** `req.params`, `req.json`, `req.session` and the rest
are not fields: `req.<prop>` raises
`FieldError`.

The request's fields: `req.method`, `req.target`, `req.headers` (a `Nitro.Headers`; read one with
`Nitro.header(req, name)`), `req.body` (the bytes: read text with `text(req)`, since
`String(req.body)` takes the vector and empties it), `req.host`, `req.proto_major`/`proto_minor`
and `req.close`. There is no `req.version` and no `req.context`. Pass values
down a request through `Nitro.extensions(req)`.

---

## Responses

### `Res` — the response builders

```julia
Res.json(data;                status::Int=200, headers::Vector=[])
Res.json(data::Vector{UInt8}; status::Int=200, headers::Vector=[])   # already-serialized JSON
Res.html(content::String;     status::Int=200, headers::Vector=[])
Res.send(body::String;        status::Int=200, headers::Vector=[],
         content_type::String="text/plain; charset=utf-8")
Res.send(body::Vector{UInt8}; status::Int=200, headers::Vector=[],
         content_type::String="application/octet-stream")
Res.status(code::Int;         headers::Vector=[])
Res.file(path::String;        status::Int=200, headers::Vector=[], filename=nothing,
         disposition::Union{Nothing,String}=nothing, loadfile=nothing)
Res.redirect(url::String;     status::Int=302, headers::Vector=[])
```

| Call | Content-Type | Notes |
|------|-------------|-------|
| `Res.html(s)` | `text/html` | **markup sink, escape first** |
| `Res.send(s)` | `text/plain` | |
| `Res.send(s; content_type=c)` | `c` | **markup sink when `c` is a markup/script type** |
| `mustache(...)` / `otera(...)` | sniffed, or `mime_type=` | **markup sink** — `{{x}}` escapes by default; `{{{x}}}`, `{{&x}}`, `\|> safe` and `autoescape = false` do not |
| `Res.send(b)` | octet-stream | `Vector{UInt8}`; **also a markup sink with `content_type=`** |
| `Res.json(x)` | `application/json` | any value; `Vector{UInt8}` is sent verbatim |
| `Res.file(p)` | sniffed from path | **inline**; `loadfile=` hook |
| `Res.file(p; disposition="attachment")` | sniffed | forced download; `filename=` alone implies attachment |
| `Res.status(n)` | — | empty body |
| `Res.redirect(u)` | — | **302**; `status=307` preserves method + body |

Caller-supplied `headers` are applied **last** and override the defaults, `Content-Type` included.

Only `Res.file` sets `Content-Length` explicitly; the others leave it to the server, which computes it
from the body when it writes the response.

### Request body parsers (same names, opposite direction)

`text(req)`, `json(req)`, `json(req, T)`, `binary(req)`, `formdata(req)`, `multipart(req)`, and the
`Response` forms of each. These bare names are **parsers only** — response building lives in
`Res`.

They differ from the `get*` accessors above in that they **re-parse on every call**, accept keyword
arguments, and also take a `Response`. In a handler reach for `getjson(req)` / `getform(req)`;
reach for `json(req; …)` when you need a one-off parse with options. `multipart(req)` returns files
and text fields *together*, so it is not a substitute for `getfiles` or `getpost`.

---

## Extractors

Declared as a handler parameter. Unwrap with `.payload`.

| Extractor | Binds from |
|-----------|-----------|
| `Path{T}` | Path parameters |
| `Query{T}` | Query string |
| `Header{T}` | Request headers |
| `Json{T}` | Whole JSON body |
| `JsonFragment{T}` | One named object *inside* the JSON body (parameter name = key) |
| `Form{T}` | urlencoded form body |
| `Body` | Raw body |
| `Cookie` | A cookie: the one named after the parameter, or the name `path(…; cookie_names = (param = "ui-theme",))` gives |
| `Session` | The app context, which must be an `AbstractSessionStore{String}` (e.g. `MemoryStore`), keyed by the session id in the cookie `"session"` (or the one `cookie_names` gives); any other context binds no session |
| `Files{FormFile}` / `Files{Vector{FormFile}}` | Multipart file parts |
| `MultipartForm{T}` | Mixed multipart — text fields *and* files into one struct. A text field is a `String`, a number, a `Bool`, an `@enum`, a `Date`/`DateTime`/`Time`, a `UUID`, a type with `Base.parse`, or a `Vector` of any of those from a repeated field; a field of another type is refused at registration |

Declared by the parameter's type, and checked by the type:

```julia
Nitro.validate(p::Person) = p.age >= 18      # every extractor that binds a Person runs it

function handler(req, body::Json{Person}) ... end
```

A default that builds an extractor (`body = Json(Person)`) is refused at registration (#984). No
extractor constructor takes a validator (`Json(T, f)` and `Json{T}(f)` were removed in #992); a
stricter check for one route is a wrapper type with its own `validate`.

`T` must be constructible from its fields in declaration order (a plain `struct`) or by keyword (a
`@kwdef struct`, which also honors field defaults for absent keys). In a JSON body the defaults of a
nested `@kwdef` struct apply too, as a field or inside a `Vector`, a `Dict` or a nullable `Union`, but not
inside a plain `struct`: declare the outer type with `@kwdef`. A failing `validate` raises
`ValidationError` → HTTP 400.

Scalar parameters, positional or keyword, bind from the path then the query by name. A default must
be a literal (`20`, `"asc"`, `nothing`) or a `const`; a computed one is refused at
registration. A keyword without a default is required (400 when absent).

### Binding rules that hold for every extractor

- **Fields are looked up by name**, from `T`'s field list (never the client's keys). Each binds
  like a scalar parameter of its type: `Nullable{T}`, `UUID`, `Date`, an `@enum` by integer
  **or** name. StructTypes customizations (`StructTypes.names`) are not consulted (#306).
- **A list is a repeated key** in the query string and in a form: `ids=1&ids=20` fills a `Vector{T}`
  parameter, or a `Vector{T}` field of `Query{T}`/`Form{T}`, in order. `ids=[1,20]` and `ids=1,20` are
  a 400 for a `Vector{Int}`; `ids[]=1` is another key. No key gives the default, else 400. A path
  parameter still takes a JSON array (#1167).
- **No `Symbol` from request input.** A `::Symbol` parameter, `Body{Symbol}`, or a `Symbol`
  (or `Vector{Symbol}`, `Dict{Symbol,…}`, enum-keyed `Dict`) field of a bound struct is refused
  when the route is declared (`ArgumentError`): Julia never frees an interned `Symbol`. Use an
  `@enum` or a `String` checked against an allow-list (#306).
- **Content types are enforced.** `Json{T}`/`JsonFragment{T}` need `Content-Type:
  application/json` or `application/*+json` — anything else, including none, is **415**.
  `MultipartForm{T}` needs `multipart/form-data`, also 415. `getjson(req)` and `payload(req)`
  ignore a body that does not declare JSON (#327).
- **Text is valid UTF-8.** Invalid bytes, or a lone `\ud800` escape in JSON, are a 400 for every
  extractor (`getjson(req)` gives `nothing`, a JWT is a 401); so is a multipart text part that declares
  a charset other than UTF-8. `text(req)`, `binary(req)` and files stay raw (#1165).
- **Floats must be finite.** `NaN`, `inf`, `1e999` are a 400 on every path (#327).
- **Field count is capped**: `serve(max_fields = 1000)` per source (query, form, multipart parts),
  `serve(max_json_fields = 10_000)` for the object keys of a JSON document → 400 over it; `0` lifts
  either (#327, #1101).
- `json(req, T)` raises a `ValidationError` for a body that does not bind — a 400 in a handler
  (#326).
- A validation message names the parameter, its type and the validator (`Module.name`), never a
  value or a source path, so returning `err.msg` is safe.

### Errors a handler raises (#1096)

```julia
ApiError(status, message::AbstractString)   # body {"message": message}
ApiError(status, payload)                   # body: payload as JSON; status 400–599 in both
ApiError(status, x; headers = ["Retry-After" => "30"])   # added after rendering; not Content-Type/-Length, Transfer-Encoding, Connection
App(error_response = (req, info::Nitro.ErrorInfo) -> Response)   # renders every converted error
```

`info.status`, `info.kind` (`:api_error`, `:validation`, `:unsupported_media_type`, `:authorization`, `:body_too_large`,
`:body_timeout`, `:body_incomplete` (the last three: a `stream_body` route),
`:refresh_token`, `:worker_unavailable`, `:worker_capacity`, `:internal`; for a default refusal `:missing_credentials`, `:invalid_credentials`,
`:forbidden`, `:csrf`, `:cross_origin`, `:rate_limited`, `:rate_limiter_unavailable`), `info.message` (text for
`:api_error` and `:validation`, else `""`), `info.payload` (JSON text or `nothing`). Not called for a
404/405 miss, `login_required`'s redirect, a custom guard's own response, a refused WebSocket
handshake, nor what the server answers before the middleware (`413`, the request-cap `503`). A factory (`unauthorized`, `denied`, `claims_…`) wins over it.

---

## Listing the routes (#1102)

`Nitro.describe(app)` returns a `Vector{Nitro.RouteInfo}`: `method`, `pattern`, `name`, `doc` (the
handler's docstring), `access` (`Nitro.AccessRule(kind, text)` in run order), `other_layers`, `head`,
`max_body_bytes`, `stream_body`, `returns`,
`parameters` (`Nitro.ParameterInfo`: `name`, `source`, `type`, `required`, `has_default`, and `struct_type` with `field` for a field of a `Query{T}`, `Header{T}` or `Path{T}`) and `body`
(`:declared`, `:none`, `:unknown`). `Nitro.describe_fields(T, source)` gives the fields of a body's struct.
For an OpenAPI 3.1 file, `NitroOpenAPI.write(path, app; title, version, error_body = Problem)`, a separate package in `lib/NitroOpenAPI`, for tests and scripts. Its responses come from `returns`, and a field's
docstring becomes its description, in a body or as a parameter, when the struct has one too. `NitroOpenAPI.report(app)` lists what it could not describe.
A `POST` whose handler takes the request and reads no body is listed too: answer with `no_body = ["route-name"]`.
`operations = Dict("route-name" => Dict("tags" => […], "deprecated" => true, "responses" => Dict("409" => Dict("description" => "…"))))`
adds to an operation: merged last into what was derived, `parameters` by `in` and `name`, any other list replaced. `responses` replaces a whole status.
A `GET` that reads `getquery(req)` by hand is not reported: `[r.pattern for r in Nitro.describe(app) if r.body === :unknown]` finds it.
`NitroOpenAPI.response_mismatches(app, name, response; method, error_body)` compares one response with the declaration.
`serve(middleware = …)` is not in it, and a layer Nitro does not know is only counted, so an empty
`access` does not prove a route is public. A guard of your own says what it asks for with
`Nitro.describe_guard(::typeof(my_guard)) = "…"`.

## Middleware

Order in the pipeline is top-down: global middleware → framework defaults → router.

```julia
ExtractIP(; forwarded_header::Symbol = :none,   # :x_forwarded_for | :x_real_ip |
                                                #   :cf_connecting_ip | :true_client_ip |
                                                #   :forwarded (RFC 7239 for=)
            forwarded_proto::Symbol = :none,    # :x_forwarded_proto | :forwarded (proto=)
            trusted_proxies = nothing)          # trusted_proxies: IPAddr and/or CIDR strings.
                                                # Either header needs trusted_proxies, and
                                                # trusted_proxies needs at least one header.

RateLimiter(; strategy::Symbol = :fixed_window, # or :sliding_window
              kwargs...)                        # forwarded to the strategy
# Returns a LifecycleMiddleware for BOTH strategies (#172) -- `strategy` picks the
# algorithm, never the return type. A middleware list accepts it as-is; only
# hand-composition needs `.middleware`:
#     RateLimiter(rate_limit=100).middleware(handler)
# :fixed_window owns a background sweep that reaps buckets whose window has ended (never
# earlier), started by serve() and stopped by terminate(). :sliding_window has no task, so
# both of its hooks are `nothing`, which startup()/shutdown() treat as a no-op.
# Both cap their store at max_clients (default 10_000) and never evict a live bucket (#403):
# when full, expired buckets are reaped inline, then a NEW client gets 503 + Retry-After
# (admitted unrecorded under fail_open=true). Raise max_clients for more distinct clients
# per window.
# Period keywords (window, cleanup_period) must be fixed-length;
# Month/Quarter/Year are an ArgumentError.

Cors(; allowed_origins   = ["*"],                # else exact origins: no path, no pattern (#1143)
       allowed_headers   = ["*"],
       allowed_methods   = ["GET","POST","OPTIONS"],
       allow_credentials = false,
       max_age           = nothing,
       extra_headers     = Pair{String,String}[],
       paths             = nothing)             # Vector{String} or predicate Function

BearerAuth(validate_token::Function;
           header       = "Authorization",
           scheme       = "Bearer",
           cookie_name  = nothing,      # a String: also read the token from that cookie
                                        # when no header carries one
           unauthorized = <401>)        # (req, reason) -> Response; see Error contract

CookieAuthMiddleware(validate_token::Function;
                     cookie_name  = "auth_token",
                     secret_key   = nothing,         # String or SecretString, >= 32 bytes
                     unauthorized = <401>)           # (req, reason) -> Response

CSRFMiddleware(secret::Union{AbstractString, SecretString};  # >= 32 bytes; needs SessionMiddleware OUTSIDE it
               cookie_name = "__Host-csrf_token",   # prefix => Secure + Path=/ + no Domain
               header_name = "X-CSRF-Token",
               form_field  = "_csrf",
               ttl::Int    = 604800,                # 7 days = SessionMiddleware absolute_max_age (#441)
               config      = Nitro.CookieConfig(httponly=false, secure=true,
                                                samesite="Lax", path="/", maxage=ttl),
               exempt_bearer::Bool = true)          # #438: see below
# Tokens are HMAC'd over (raw_token | getsessionid(req)). No session id => no token
# issued and 403 on every unsafe method. Throws ArgumentError if a __Host-/__Secure- name is
# paired with a config browsers would reject.
# Lazy (#431): a token is issued only when a handler calls csrf_token!(req), or when the
# session is saved anyway (it already existed, or the request wrote to / rotated it). A
# cookieless request nobody asked a token for creates no token and no session.
# exempt_bearer (#438): an unsafe request with `Authorization: Bearer <token>` (scheme in any
# case, one token68) and NO Cookie header at all skips the token check -- nothing ambient to
# forge. Any cookie keeps the check on. It does not validate the token; BearerAuth does.

CrossOriginProtection(; trusted_origins::Vector{String} = String[],   # exact origins; bad => ArgumentError
                        exempt_paths::Vector{String}    = String[])   # whole segments, must start with `/`
# #437, Go 1.25 net/http.CrossOriginProtection. Unsafe methods only: Sec-Fetch-Site same-origin|none
# passes, any other value 403; no Sec-Fetch-Site => Origin host:port must equal Host (scheme
# ignored); neither header => pass (not a browser); trusted Origin / exempt path => pass.
# No session, no token. Host header only, never X-Forwarded-Host.

csrf_token!(req) -> String   # the token to embed (hidden `_csrf` field, JSON for an SPA),
                             # MASKED: a new string every call, all of them valid (#436, BREACH).
                             # The cookie's raw half is accepted too. getcsrftoken(req)
                             # is masked as well; issue_csrf_token! returns a masked token.
                             # The middleware sets (or refreshes) the matching cookie. Call it
                             # AFTER regenerate_session!: rotation retires the earlier token.
                             # ArgumentError outside CSRFMiddleware or with no session.

SessionMiddleware(; store,                           # REQUIRED -- no default (#171)
                    cookie_name      = nothing,      # => __Host-nitro_session (#329); see below
                    max_age::Int     = 86400,        # sliding: each write moves the expiry
                    absolute_max_age = 7 * 86400,    # cap from creation (#362); nothing = off;
                                                     # > 100 years is an ArgumentError
                    prune_interval   = Minute(10),   # background janitor period (#36)
                    secure           = true,
                    httponly         = true,
                    samesite         = "Lax",
                    path             = "/",
                    domain           = nothing,
                    rotate_on_auth   = true,
                    auth_key         = "user_id",
                    validator        = nothing,      # identity fallback when auth_key is absent
                    session_auth_hash = nothing,     # identity -> string|nothing; sign out
                                                     # everywhere (#391), see below
                    config           = Nitro.CookieConfig(…))   # or the attributes above, not both
# No `secret_key`: the cookie is a random id, so there is nothing to encrypt. Passing one is a
# MethodError; a `config` carrying one is an ArgumentError (#339).
# A session older than `absolute_max_age` is absent, however active. Rotation keeps its clock;
# a rotated session left empty and anonymous (a logout) starts a fresh one. Every write and the
# cookie Max-Age stop at the deadline, so readers that skip the middleware enforce it too.
# Returns a LifecycleMiddleware, not a bare function: expired sessions are pruned by a
# background janitor that starts on serve() and stops on terminate(). A middleware list
# accepts it as-is; only hand-composition needs `.middleware`:
#     SessionMiddleware(store=store).middleware(handler)
# Pruning never runs on the request path; there is no `prune_probability`.
# `prune_interval` must be a fixed-length Period; Month/Quarter/Year are an ArgumentError.
# Default cookie_name follows the attributes: secure + path "/" + no domain => __Host-nitro_session;
# secure with a domain or another path => __Secure-nitro_session; secure=false => nitro_session.
# An explicit __Host-/__Secure- name the attributes cannot carry is an ArgumentError.
# session_auth_hash (#391): stamped into the session ("_nitro_auth_hash") at login, compared on
# every load of a signed-in session; a mismatch, a missing stamp, or `nothing` deletes it and the
# request continues anonymous. Bump a per-user counter the hook reads => every session of that
# user ends. Rotation never re-stamps; `rehash_session!(req)` does (keep THIS session through a
# password change). Turning it on signs everyone out once. A `validator` must read the session
# data it is handed, not the store. Give `Auth.session_user_validator` the same hook.

SessionPruner(store; interval = Minute(10))
# Janitor only, pass-through middleware. For apps that reach sessions through the Session{T}
# extractor without installing SessionMiddleware -- that path never prunes on its own.

GuardMiddleware(guards::Function...)

AccessLog(sink::Function; capacity::Integer=10_000, batch::Integer=500, …)
```

**Behind a reverse proxy**, `ExtractIP` and `RateLimiter` ignore every forwarding header by
default — every client otherwise collapses onto the proxy's IP and shares one bucket. Declare
**both** `trusted_proxies=[…]` (IPAddr and/or CIDR strings) and the single `forwarded_header` your
proxy writes; setting either alone is an `ArgumentError` at construction. Only the named header is
read, `X-Forwarded-For` and `Forwarded` (`:forwarded`, RFC 7239 `for=`) are walked right-to-left
with trusted hops peeled, and the socket peer stays available via `getpeerip(req)`. For WebSocket
routes behind TLS termination, `forwarded_proto` names the scheme header: `:x_forwarded_proto` takes
the leftmost value, and `:forwarded` takes the `proto=` of the element that named the client.

---

## Guards

By default a guard returns `403` when the caller is authenticated but not authorized, and
`login_required` returns `302` for browsers. Every guard takes `denied`, a
`(req, reason) -> Response` factory that replaces that default.

```julia
login_required(;      redirect_url::Nullable{String} = nothing,  # nothing => "/login"
                      session_key::String = "user_id", denied = nothing)  # not both
role_required(role::String;             role_key::String = "role",
                                        session_key::String = "user_id", denied = <403>)
permission_required(permission::String; permissions_key::String = "permissions",
                                        session_key::String = "user_id", denied = <403>)
claim_required(claim::String, value;    kind::Symbol = :equals,   # or :contains
                                        session_key::String = "user_id", denied = <403>)
kid_required(allowed; denied = <403>)   # reads getprincipal(req).kid
```

`role_required` and `permission_required` are thin aliases over `claim_required`. `login_required`'s
`denied` replaces the redirect, so passing both it and `redirect_url` is an `ArgumentError`.

**A custom guard** is `req -> nothing` to admit or `req -> Response` to deny. Anything else
(`false`, a `Dict`, a status `Int`) is an `ArgumentError` and therefore a `500`: a guard fails
closed, never open (#519).

`Principal` — immutable, dict-like wrapper over *verified* claims, with typed `id` and `kid` and a
`source` of `:claim` or `:kid`. Claims read dict-style; JSON serialization is exactly the claims
object. A `kid` header on a single-secret token is never trusted — only keyset-verified kids count.

### Error contract

These are the **defaults**. Each one is replaceable per site: `unauthorized` on the auth
middleware, `denied` on every guard, and for `Claims{T}`, `App(; claims_unauthorized,
claims_denied)` app-wide with `path(…; claims_unauthorized, claims_denied)` per route. Without a factory,
`App(error_response = …)` builds the `401`s and `403`s (not the `302`), with the reason as `info.kind`.

| Default | Meaning | `reason` passed to the factory |
|--------|---------|--------------------------------|
| `401` | Unauthenticated — auth middleware, including a validator that **throws** | `:missing_credentials` (no usable credential), `:invalid_credentials` (the validator refused it or threw) |
| `403` | Authenticated but not authorized — guards | `:forbidden` |
| `302` | `login_required` browser redirect | `:login_required` |

A factory must accept `(req, reason)`; a one-argument function is an `ArgumentError` at
construction. It must return a `Response`; anything else is a `500`, never an admission.
It may return a shared `const` response, but must never mutate one. The full contract is
`docs/src/tutorial/authentication.md`, *Your own error contract*.

---

## `serve()`

`serve(app; …)`: the app is the only positional argument, everything else is a keyword. Register
routes with `urlpatterns(app, …)` first.

| Keyword | Default | Notes |
|---------|---------|-------|
| `host` | `"127.0.0.1"` | Use `"0.0.0.0"` in containers |
| `port` | `8080` | |
| `middleware` | `[]` | Global pipeline, applied top-down |
| `async` | `false` | `true` returns immediately (tests, REPL) |
| `serialize` | `true` | Auto-format raw handler returns |
| `catch_errors` | `true` | Generic 500 body; never leaks stack traces |
| `show_errors` | `true` | **Server-side logging only** — off does not harden the response |
| `show_banner` | `true` | |
| `access_log` | `true` | Logs the path only |
| `access_log_query` | `false` | Turning on logs query strings — leaks tokens in URLs |
| `context` | `missing` | Your typed app config; read with `getcontext(req)` |
| `prefix` | `nothing` | Global path prefix |
| `shutdown_timeout` | `10.0` | Seconds `terminate()` drains in-flight requests before force-closing; `0` skips the graceful phase. A handler polling `cancel_requested(req)` sees `:shutdown` when the drain begins |
| `reuseaddr` | platform | `true` on Linux/macOS, `false` on Windows (where `SO_REUSEADDR` lets another process hijack a live port) |
| `external_url` | `nothing` | Advertised base URL |
| `revise` | `:none` | `:lazy` / `:eager` with the Revise extension |
| `secret_key`, `httponly`, `secure`, `samesite` | `nothing` | Cookie defaults. `secret_key` is a `String` or `SecretString` of ≥ 32 bytes, validated before `serve` changes anything |

Lifecycle: `terminate(app; timeout=…)`, `internalrequest(app, req; …)` (in-process request, no
socket), `resetstate()` (the hidden global app only). `App(mod = @__MODULE__)` is the handle every
call above takes; several can coexist, and each test builds its own.

`terminate` is a **bounded** graceful shutdown: the listener is released immediately, in-flight
requests get up to `timeout` seconds (default 10, or `serve(shutdown_timeout=…)`), then whatever is
left is force-closed. From the moment `terminate` is entered, before any shutdown hook runs, every
in-flight request reads `cancel_reason(req) === :shutdown` (#466), so a handler that polls it can
finish inside the drain. Long-lived WebSocket/SSE/`Res.stream` handlers hold their connection for their
whole lifetime and are therefore always cut at the timeout unless they stop themselves: poll
`cancel_requested(req)` where `req` is in hand, or notify them from a `LifecycleMiddleware`'s
`on_shutdown`, which runs before the drain. A `LifecycleMiddleware`'s `on_stopped` runs after it,
once the listener is closed and the drain is over: the place to release what a request could still
have been using, such as a database pool (`pormg_nitro_pools`). Calling `serve()` on a context
that is already serving throws; terminate THAT app first, or give the second listener its own `App`.

---

## Static and SPA serving

```julia
staticfiles(app::App, folder::String,  mountdir::String="static"; headers=[], loadfile=nothing,
            include_hidden::Bool=false, allow_symlink_escape::Bool=false,
            etag=:weak_stat, cache_control=nothing, cache::Symbol=:eager,
            stream_threshold=8*1024*1024, cache_max_bytes=64*1024*1024)
spafiles(app::App, folder::String,     mountdir::String="static"; except=String[], …)   # and the same keywords
dynamicfiles(app::App, folder::String, mountdir::String="static"; …)   # the same, with cache=:none
```

`staticfiles` snapshots contents at startup (fast, needs a restart to pick up changes).
`dynamicfiles` re-reads per request. `spafiles` adds the history-mode fallback to `index.html`.
Under an `except` path, written from the app's root and matched by whole segments, a miss is the router's own
404 or 405.

**Caching.** `cache_control` is sent as given, and there is no default. File names with a content hash
can be kept for a year; the page that names them must be checked every time:

```julia
staticfiles(app, "dist/assets", "assets"; cache_control = "public, immutable, max-age=31536000")
spafiles(app, "dist", "/"; except = ["/api"], cache_control = "no-cache")
```

| Keyword | Values |
|---|---|
| `etag` | `:weak_stat` (size and time), `:strong` (hash of the body; costs a hash per request under `cache=:none`), a `String`, or `nothing` |
| `cache` | `:eager` reads at startup, `:lazy` on first request into a cache of `cache_max_bytes`, `:none` on every request |
| `stream_threshold` | a larger file is sent in chunks; `0` turns that off |

**What a mount refuses.** Evaluated **once, at mount time**, for all three — `dynamicfiles` re-reads
file *contents* per request, not the rules. A directory untrusted users can write to belongs behind a
proxy, not behind these checks (`docs/design/static-serving-boundary.md`):

| Refused | Opt-out |
|---|---|
| Hidden entries: any path component starting with `.`, **relative to the mounted folder** (`.env`, all of `.git/`). Interior dots (`file.min.js`) are unaffected | `include_hidden=true` |
| Symlinks resolving outside the folder (Windows directory junctions included) | `allow_symlink_escape=true` |
| Filenames the router reads as patterns: `*`/`**` (route-tree wildcards — they shadow sibling URLs) and any name containing `{` or `}` (parsed as a path parameter, which threw at registration and stopped `serve()` booting) | none |
| Anything that is not a regular file — symlinked directories, FIFOs, devices | none |

The folder's own name is never tested, so `staticfiles(app, "public/.well-known", ".well-known")` works.
Enumeration is `Nitro.Core.Util.mountable_files(root; include_hidden, allow_symlink_escape)`.
All three mount functions return `Vector{Pair{String,String}}` — `route => filepath`, in registration
order; `first.(result)` gives the routes alone. `spafiles` registers its history-mode fallback only
if `index.html` is itself servable, decided by looking that file up in what the mount registered
rather than by re-probing the filesystem — so the fallback serves exactly the bytes the mount chose.
The fallback route (`/<prefix>/**`) is not in the returned vector. Only files present at startup get
a route.

**`mountdir` is canonicalized to path segments**, so surrounding whitespace and `/` are stripped:
`"static"`, `"/static"`, `"static/"` and `"/static/"` are the same mount, and `""`, `"/"` and
whitespace all mount at the router root. An `index.html` also claims its bare directory route —
`/docs/index.html` registers `/docs` too, and a top-level one registers `/`.

**`mountdir` is validated too**, and throws `ArgumentError` at mount time. A segment is refused when
it is a router pattern (`*`, `**`, `{`/`}` — the filename rule above, so a mount cannot claim URLs a
file may not), a relative dot-segment (`.`, `..`, which clients strip before sending), or contains
anything outside RFC 3986 `pchar`. The router compares path segments byte for byte and never
percent-decodes, so `"my static"` is refused while `"my%20static"` mounts and serves — the encoded
spelling is the one a conforming client sends. Triplets are validated, never re-encoded: `"%2f"`
stays `"%2f"`. Note only `" "`, `"?"` and control characters were *strictly* unreachable; `"café"`,
`"a#b"`, `"a|b"` and friends did serve a raw-byte client (curl), so refusing them is a real
capability change, and the encoded spelling is a different byte string that will not answer that
client.

---

## Workers

```julia
Owner(user_id)                                                # a validated identity; rejects "", "::", trailing ":"
System()                                                      # the named, unscoped bypass
owner_of(task_id)                                             # "user-a" | nothing (:global has no owner)

submit_task(task_key, callback::Function, owner::Owner;       # RETURNS the stored id
            scope::Symbol = :user,                            # :user namespaces the key by owner
            watchers::Vector{Owner} = Owner[],                # grant a 2nd identity read/list/cancel
            options::TaskOptions = TaskOptions(), runtime = default_runtime())
get_task_status(task_id, authority::TaskAuthority; runtime = default_runtime())
cancel_task(task_id,     authority::TaskAuthority; runtime = default_runtime())
get_all_tasks(authority::TaskAuthority, filter_status = nothing; runtime = default_runtime())
# The authority is REQUIRED on all three — omitting it is a MethodError, not a bypass.

scoped_task_key(task_key, owner::Owner; scope = :user)        # "user-a::report_42"
worker_startup(app; queues, store, recover_zombies)           # a middleware; installs on `app` when built (#322)

# `store=` selects a BACKEND and appears only on worker_startup / start! / startup / install!.
# Every call above takes `runtime=`, or an `App` first argument that resolves one (#167):
submit_task(app, task_key, callback, owner)                   # preferred in a handler
set_queue_authorizer!(worker_store(app), f)                   # policy stays on the store
set_queue_authorizer!(store, authorizer)                      # (queue, user_id) -> Bool
set_watch_authorizer!(store, authorizer)                      # (task_key, watchers, user_id) -> Bool
runtime_status(app, System())                                 # queues, runs in progress, abandoned runs; reads no store, so fit for /health
queue_metrics(app, System())                                  # finished runs per queue, with wait and run time histograms; this process only, reads no store
queue_depth(app, System())                                    # pending, running and oldest pending per queue, External ones included; reads the store on every call, and throws if it cannot
Workers.task_events(app, req, task_id, Owner(user_id))        # one task live, as SSE, until it ends: return it from a guarded GET handler instead of letting the browser poll
worker_startup(app; cancel_left_pending = true)               # at start-up, CANCELLED for in-process tasks an earlier process left PENDING; only when one process uses the store
worker_startup(app; log_runs = true)                          # one @info line per finished run; same keyword on consume!, where it is the only view of its runs
Workers.admin_routes(app; middleware = [auth, guard])         # JSON routes over every user's tasks; mount with include_routes. An empty list throws. Named `workers-admin-…`: a second mount passes `names = "…"`. `GET /tasks?recent=true` = the newest
pormg_nitro_worker(; db_key = "db")                           # needs `using PormG`
pormg_nitro_refresh(; db_key = "db")                          # needs `using PormG`; refresh tokens that survive a restart. Run RefreshTokenPruner(store) beside it
pormg_nitro_pools(; keys, drain_seconds = 5.0)                # needs `using PormG`; closes the pools in `on_stopped`, after terminate's drain
update_progress!(task_info, value)                            # NEVER assign .progress directly
```

Every one of these also has an `(app::App, …)` method — use it to avoid the global
singleton in tests. Submission registers the submitting `user_id` as a watcher; passing a non-empty
`user_id` to a read/manage call enforces watcher access and raises `AuthorizationError` when denied.
Omitting it is a deliberate system/public-endpoint bypass.

**`submit_task` returns the stored id, which under the default `:user` scope is
`"<user_id>::<task_key>"` — not the key you passed.** Read and cancel with the returned value.
`scope=:global` stores the key verbatim for cross-user deduplication; a caller who is not already a
watcher is then refused unless `set_watch_authorizer!` allows it. The queue authorizer runs on
`submit_task` too, under `DEFAULT_QUEUE_NAME` (`"default"`).

---

## Cookies, crypto, and secrets

`configcookies`, `get_cookie`, `set_cookie!`, `regenerate_session!(req, store; ttl=3600)` (returns
the new id, or `nothing` if a concurrent logout got there first, #361), `rehash_session!(req)`
(re-stamp under `session_auth_hash`, #391), `SecretString`, `reveal`.

```julia
configcookies(app; secret_key = SecretString(ENV["COOKIE_SECRET"]))   # returns nothing
set_cookie!(app, res, "cart", "item-17"; maxage = 86400)   # encrypted: a key is configured
get_cookie(app, req, "cart", "")                           # "" when absent OR when it does not open
```

- **Key:** a `String` or `SecretString` of **≥ 32 random bytes**, read from the environment; stored
  as a `SecretString`. Shorter, empty, bytes or a `Base.SecretBuffer` → `ArgumentError`.
  Generate once: `bytes2hex(Nitro.Crypto.secure_random_bytes(32))`.
- **Encrypted value:** AES-256-GCM under an HKDF-derived key, **bound to the cookie name** (a value
  set as `language` does not open as `session_user`) and to its `Max-Age` (wins) or `Expires`,
  which the server enforces. Neither set → no server-side expiry; `configcookies(maxage = …)`
  bounds every cookie. Changing the key invalidates every cookie.
- **A cookie that does not open reads as the default** (`nothing` for `Cookie{T}`), logged at
  `@debug` with the name only. Encrypting with no key at all is still a `CookieError`.
- **Which app:** `get_cookie(req, …)` and `set_cookie!(req, res, …)` without `app` use the `App`
  whose pipeline is running `req` (it travels on the request, so a task handed `req` reads the same
  app), and the global app for a request no pipeline has run.
  `set_cookie!(res, …)`, with neither an app nor a request, does not exist. A key set on the global app
  does not reach an explicit `App`; `serve(app)` warns once when that is the setup.
- **Parsing:** cookie names match **exactly**; the first occurrence wins; a request's `Set-Cookie`
  is ignored (only a `Response` is read from `Set-Cookie`). `Domain` must be `[A-Za-z0-9.-]`.
- **Values:** `set_cookie!` refuses a `SecretString` value — pass `reveal(x)` if a secret really
  belongs in a cookie. Keep identity in the session or a JWT with `exp`, never in a cookie.

Wrap anything sensitive in `SecretString`: it is masked in `show`/`repr`/logs **and** serializes to
`"****"` through `Res.json` and struct returns (#25). `reveal` is the only unwrap.

---

## Response reuse — safe in Nitro, unsafe outside it

A module-level `const` `Response` can be returned from many requests. Nitro's write path reads a
response's body without consuming it, so shared responses are an **endorsed** pattern (see
`docs/design/response-body-lifecycle.md`). Two rules follow for application code:

- **Never mutate a `Response` you got back from an inner middleware layer** — it may be a shared
  `const`, and Nitro is multithreaded. Use `add_response_headers(resp, extra)` or
  `own_response_headers(resp)`; never `append!` / `setheader!` / `set_cookie!` on a returned response.
