---
name: nitro-usage
description: >-
  Write, refactor, or debug application code that runs on Nitro.jl — Django-style routing and path
  converters, handlers and the request object, Res/render response builders, typed extractors and
  validation, auth guards and middleware order, sessions and CSRF, static/SPA serving, background
  workers, and the serve() bootstrap.
---

# Nitro.jl — Application Usage Guide

## Purpose

Use this skill whenever you write, refactor, or debug code in a project that **depends on**
Nitro.jl — a Julia web framework with Django-style routing, Go-style threading, Express-style
response builders, and Spring-style typed binding.

**Audience: you are a Nitro consumer.** Changing Nitro's own `src/`, `ext/`, in-repo `docs/`, or
`test/`? Read [`CONTRIBUTING.md`](../../../CONTRIBUTING.md)
and the area rule file instead — this skill teaches the public surface, not the internals.

Default posture:

- Routes are declared, never registered imperatively — `path()` / `urlpatterns()` /
  `include_routes()` only.
- Responses go through a builder so status and content type are explicit.
- Anything the client controls is *extracted and validated* before it reaches business logic.
- Authorization is a guard on the route, not an `if` inside the handler.

## Supporting files (load on demand)

This skill keeps the common path lean. Read the sibling file **only when the task needs it**:

- **[`reference.md`](reference.md)** — exhaustive tables: every path converter, extractor, response
  constructor in both namespaces, `req.*` property, middleware constructor with its keyword
  arguments, guard, `serve()` keyword, and the Workers API. Load when you need an exact signature or
  default.

---

## 1. Project layout

Nitro apps follow the Django separation: route declarations in one place, handler logic in modules.
`Nitro.newapp("MyApp")` writes this layout; start from it rather than by hand.

```
main.jl                     # the program: `julia --project main.jl`, or the file a JuliaC build compiles
dev.jl                      # the same main() with hot reload; needs Revise in the global environment
src/
├── MyApp.jl                # the module: `const app = App(mod = @__MODULE__)` and its main()
├── Config.jl               # AppConfig and load_config(root): config/settings.toml, then variables, read inside main()
├── Routes.jl               # every path() declaration
└── Handlers/
    └── ProductHandlers.jl  # handler logic, one module per domain
db/                         # outside src/ — PormG models, if used
openapi.json                # what the routes take and answer; test/runtests.jl fails when it is stale
```

Route declarations belong exclusively in `src/Routes.jl` (or sub-files under `src/Routes/`).
Compose groups with `include_routes(prefix, routes)`.

---

## 2. Routing

```julia
using Nitro

const app = App(mod = @__MODULE__)       # the application handle: every routing/serving call takes it first

routes = [
    path("/api/products",            ProductHandlers.list_products,  method="GET"),
    path("/api/products/<int:id>",   ProductHandlers.get_product,    method="GET", name="product-detail"),
    path("/api/products",            ProductHandlers.create_product, method="POST",
         middleware=[GuardMiddleware(login_required())]),   # route-scoped middleware
    path("/api/products/<int:id>",   ProductHandlers.update_product, methods=["PUT", "PATCH"]),
]

urlpatterns(app, "", routes)             # register at the root — the prefix argument is REQUIRED
urlpatterns(app, "/api", api_routes)     # or under a prefix
include_routes("v2/", v2_routes)         # compose a sub-router into a route vector
include_routes("/api", api_routes; middleware=[BearerAuth(validator)])   # group middleware (#439)
```

**Middleware order: global (`serve`) → group (`include_routes(...; middleware)`, outer group
first) → route (`path(...; middleware)`) → handler**, each list top-down. Group layers are shared
instances (one `SessionMiddleware` = one store, one janitor). They never run on a 404/405, so
rate limiting, `ExtractIP` and access logging stay global.

**A middleware is `handler -> (req -> response)` and returns a `Response`**: the handler's
own response, a new one (never a mutated copy of the inner one), or its own from `Res.*`. Whatever
leaves the global chain as anything else (a `String`, a `Dict`, `nothing`) is a logged `500`.
Under `serve(serialize = false)` a handler's raw value is fine *inside* the chain, as long as some
middleware turns it into a response.

There is **no `urlpatterns(app, routes)` without a prefix** — the app comes first, then the
prefix, `""` for root. Registration is a separate step from starting the server: declare routes,
call `urlpatterns(app, …)`, *then* call `serve(app; …)`.

**Use the explicit `App` form everywhere**: `urlpatterns`, `serve`/`terminate`,
`staticfiles`/`spafiles`/`dynamicfiles`, `worker_startup`, `url`, `configcookies` and
`set_cookie!`/`get_cookie` all take the app first; `path()` and `include_routes()` build values
and take none. The argument-less forms (`urlpatterns("", routes)`, `serve()`) bind to a hidden
process-wide app; they still work, but new code and tests do not use them, and one file never
mixes the two.

**Path converters — there are exactly five**: `<int:…>`, `<str:…>`, `<float:…>`, `<bool:…>`,
`<uuid:…>`. An unknown converter name throws at `path()` time, not at request time.

`path()` keywords: `method` (default `"GET"`), `methods` (a vector, overrides `method`), `name` (for
reverse lookup with `url(app, name; params…)`), `middleware` (route-scoped), `returns` (the JSON it answers).

**Declare what a route answers** with the type the handler gives to `Res.json`: `returns = Order` is a
`200`; `returns = (201 => Order, 409 => Problem)` gives the statuses; `204 => Nothing` has no body.
`NitroOpenAPI` writes it into `openapi.json`, from which a frontend generates its types.
**Nitro does not enforce `returns` while serving**: a handler that answers something else is served as it
is. So test it, in the app's tests only:

```julia
resp = internalrequest(app, Request("GET", "/api/orders/7"))
@test NitroOpenAPI.response_mismatches(app, "order-detail", resp) == []    # by the route's `name`
```

After any change to the routes or their types, write the file again and read the diff:
`WRITE_OPENAPI=1 julia --project -e 'using Pkg; Pkg.test()'` in an app made by `Nitro.newapp`, or
`NitroOpenAPI.write("openapi.json", app; title, version)`.

**Never** use `@get` / `@post` / `@route` macros or `get()` / `post()` functions — they do not exist
in Nitro. Neither does `serveparallel()`. If you find them in an Oxygen.jl example, they were removed
on purpose.

---

## 3. Handlers and the request object

A handler takes `req::Request` first, then path parameters in declaration order, typed to match
the converter. `Request` and `Response` are Nitro's own types (`Nitro.Request`, `Nitro.Response`;
not HTTP.jl's), and a handler typed `HTTP.Request` is refused at registration. When an
app also uses HTTP.jl's client, write `import HTTP` rather than `using HTTP`: both packages export
`Cookie` and `Form` bound to different things, so `using Nitro, HTTP` leaves those names ambiguous,
and `import HTTP` keeps every HTTP.jl call qualified (`HTTP.get(…)`).

```julia
module ProductHandlers
using Nitro

function get_product(req::Request, id::Int)
    product = find_product(id)
    isnothing(product) && return Res.status(404)
    return Res.json(product)
end
end
```

Read the request through these exported **functions** — the request has no `context`,
and Nitro's own per-request values are a typed state behind them:

| Accessor | Gives you |
|----------|-----------|
| `getparams(req)` | Path parameters, percent-decoded once; `nothing` before the router runs |
| `getquery(req)` | Query-string parameters |
| `getjson(req)` | Parsed JSON body (cached per request); `nothing` unless the request's `Content-Type` is JSON |
| `getform(req)` | Parsed urlencoded form body (cached) |
| `getpost(req)` | Text fields of a multipart body (Django `request.POST`, cached) |
| `getfiles(req)` | File parts of a multipart body (Django `request.FILES`, cached) |
| `payload(req)` | Merged input — `params > post > form > json > query` |
| `getsession(req)` | Session dict, when `SessionMiddleware` is in the pipeline |
| `getuser(req)` | The authenticated user, when an auth middleware ran (`setuser!(req, user)` in your own) |
| `getsessionid(req)` / `getcsrftoken(req)` | The session id; the masked CSRF token for the page |
| `getip(req)` | Client IP, when `ExtractIP` is in the pipeline (`getpeerip(req)` for the socket peer) |
| `cancel_requested(req)` / `cancel_reason(req)` | Whether a long handler should stop: `:client_disconnected`, `:shutdown`, or `:none` (§9) |

The body and param accessors — `getparams`, `getquery`, `getjson`, `getform`, `getpost`,
`getfiles`, `payload` — are **cached per request**, so reading one twice is free; don't hand-roll
your own caching. (`getparams` deliberately refuses to cache the pre-router `nothing`.)
`getsession`, `getuser` and `getip` read a typed field of the request's state, cheap for the same
reason. Treat what they return as read-only; pass your own values down a request through
`Nitro.extensions(req)[:key]` (a `Dict{Symbol,Any}`; assert the type where you read it). Read a
header with `Nitro.header(req, "Accept")` — the header verbs are public, not exported.

**There is no `req.params` / `req.json` / `req.session` property sugar** — those shorthands were
removed in #151 and `req.<prop>` now raises `FieldError`. `req.method`, `req.body`,
`req.headers` and `req.target` are the request's fields; there is no `req.context` (keep your own
values in `Nitro.extensions(req)`). `req.body` is the body's bytes: read it with `text(req)`, not
`String(req.body)`, which takes the vector and empties it for every later reader.

`getjson`/`getform` are the *cached accessors*; the bare `json(req)` / `formdata(req)` body parsers
re-parse on every call, take keyword arguments, and also accept a `Response`. `getfiles` and
`getpost` are filtered views of a multipart body — `multipart(req)` returns files and text fields
together and is not a substitute for either.

**Testing a handler.** A handler's unit test calls the handler with a request built by
`Nitro.test_request(app, method, target; headers, body, context, user)` (public, not exported):
the request the app's pipeline would hand the handler, with the app's context and field cap, and
no middleware, guard, session or route match run, so path parameters are passed as arguments.
`context` replaces the context for that request only; `setcontext!(req, ctx)` does the same on a
request you built, beside `setuser!`/`setsession!`/`setip!`. Never assign `req.state.scope`: it
is internal, and its scope is shared by every request of the pipeline. To test a route with its
middleware and guards, run a `Request` through `internalrequest(app, req)` instead. It skips the
`serve(middleware = …)` list: build that list in one function and pass it to both. A streamed body is
read with `Nitro.body_read!`. The *Testing* page of the docs has a route-guard table to copy.

```julia
req  = Nitro.test_request(app, "POST", "/api/products";
                          headers = ["Content-Type" => "application/json"],
                          body = """{"name":"widget"}""",
                          context = AppConfig(custom = AppSettings()), user = Dict("sub" => "user-1"))
resp = ProductHandlers.create_product(req)
@test resp.status == 201
```

---

## 4. Responses

**`Res` is the response-building namespace.** These six are what application handlers use:

```julia
Res.json(Dict("id" => 1, "name" => "Widget"))        # 200 application/json
Res.json(payload; status=201)
Res.json(prebuilt_bytes)                             # already-serialized JSON, sent verbatim
Res.html("<h1>$(escape(title))</h1>")                # text/html -- ONLY with escaped input
Res.send("plain body")                               # text/plain
Res.send(sheet; content_type="text/css")             # any other textual type
Res.send(bytes)                                      # application/octet-stream
Res.status(404)                                      # bare status, empty body
Res.redirect("/login")                               # 302; pass status=307 to keep method+body
Res.file("logo.png")                                 # inline -- what a browser renders
Res.file("report.pdf"; disposition="attachment")     # forced download
```

The bare names `text`, `json` and `binary` are **request-body parsers**, not builders —
`json(req)`, `json(req, T)`, `text(res)`. One name, one direction.

> **The XSS rule — three sinks.** (1) `Res.html(...)`. (2) `Res.send(...; content_type=...)` naming
> a markup or script type. (3) A template rendered by `mustache(...)` / `otera(...)`, which builds
> through a **content-sniffing** helper. Both engines HTML-escape `{{x}}` by default; the raw forms
> are the danger: `{{{x}}}`, `{{&x}}`, Otera's `{{ x |> safe }}`, and `autoescape = false`. Everything
> else — raw `String` returns, a bare `Res.send`, `Res.json` — is served as `text/plain` or
> `application/json` with no content-sniffing, so an attacker-influenced value can never be
> reclassified as HTML. Escape before sinks 1 and 2, and never feed user data to a template's raw
> form. Nowhere else needs escaping.

Returning a raw `Dict` or `String` from a handler works (auto-formatted to JSON / `text/plain`) and
is **safe**, but prefer a builder so status and content type are explicit rather than inferred.

**WebSockets.** A `method = "WEBSOCKET"` route's handler takes `ws::WebSocket` — Nitro's own type,
not `HTTP.WebSockets.WebSocket` — and calls its functions qualified: `Nitro.WebSockets.send(ws, msg)`,
`Nitro.WebSockets.receive(ws)`, `ping`, `pong`, `close(ws)`, `for msg in ws`. A connection that ends
without a normal close throws `WebSocketError`. Only a client (a test's) uses `HTTP.WebSockets.open`.

**Two defaults worth knowing**, because both differ from what older code did: `Res.file` serves
**inline** unless you ask for a disposition, and `Res.redirect` is **302**, not 307.

---

## 5. Typed extraction and validation

For anything beyond a scalar path parameter, bind the request to a struct instead of reaching into
dicts. This is Nitro's Spring-style binding layer.

```julia
struct ProductCreate
    name::String
    category::String
    price::Float64
end

function create_product(req::Request, body::Json{ProductCreate})
    product = body.payload          # `.payload` is how every extractor unwraps
    return Res.json(save(product); status=201)
end
```

Available extractors: `Path{T}`, `Query{T}`, `Header{T}`, `Json{T}`, `JsonFragment{T}`, `Form{T}`,
`Body`, `Cookie`, `Session`, `Files{...}`, `MultipartForm{T}`, `Claims{T}`. Full binding rules in
[`reference.md`](reference.md). Six that bite (#306, #327, #1167):

- **JSON needs a JSON `Content-Type`.** `Json{T}`/`JsonFragment{T}` answer **415** to anything
  else, including no header; `getjson`/`payload` ignore such a body. Send
  `Content-Type: application/json` from clients *and* from tests.
- **Never a `Symbol` from input.** `x::Symbol` or a `Symbol` field in a bound struct is refused when
  the route is declared. Use an `@enum` (binds by integer or name) or a `String` + allow-list.
- **A list in a query string or a form is a repeated key**, `ids=1&ids=20`, for a `Vector{T}`. Never
  `ids=[1,20]`, `ids=1,20` or `ids[]=1`.
- **Floats are finite.** `NaN`/`inf`/`1e999` are a 400 everywhere.
- **At most `max_fields` (1000) fields per query string, form or multipart body, and at most
  `max_json_fields` (10,000) object keys per JSON document**, nested ones included. Set both on
  `serve`; over either is a 400 (#1101).
- **`Session{T}` reads only a session store** as the app context (`serve(context = MemoryStore{…}())`);
  a `Dict` or config context binds no session.

**Validation** goes on the type: a `Nitro.validate(::T)` method runs for every extractor that binds
a `T`. A stricter check for one route is a wrapper type with a `validate` of its own.

```julia
Nitro.validate(p::ProductCreate) = p.price > 0

path("/api/products", function(req, body::Json{ProductCreate})
    return Res.json(save(body.payload); status=201)
end, method="POST")
```

A failing predicate raises `ValidationError` and Nitro answers 400 — do not catch it to build your
own response. For a custom body, set `App(error_response = (req, info) -> Response)` once: it renders
every error Nitro converts, and the default refusals of the auth middleware, the guards,
`Claims{T}`, `CSRFMiddleware`, `CrossOriginProtection` and `RateLimiter` (#1096). It runs for every
rate-limited request, so keep it cheap; Nitro adds `Retry-After` and the CSRF cookie itself.
A 404/405 miss is not one of them: for one envelope everywhere, set `not_found` and
`method_not_allowed` too.

**Stop a handler with an HTTP error by throwing `ApiError`** (#1096): `throw(ApiError(404, "no such
order"))` answers `{"message": "no such order"}`, and `throw(ApiError(409, Dict("code" => "locked")))`
answers that payload as JSON. Status 400 to 599; a 5xx is logged at `@error`, a 4xx at `@debug`, with
the status only. A header the answer needs goes on the error, and is added after the body is rendered:
`throw(ApiError(503, "busy"; headers = ["Retry-After" => "30"]))`. Throw it from a handler, or code a handler calls; a
**middleware or guard returns a `Response`** instead, because what it throws is answered above the
chain, without CORS headers or the session cookie. A `BearerAuth` validator that throws one is a 401.

```julia
import JSON

function error_envelope(req::Request, info)          # info: status, kind, message, payload (JSON text or nothing)
    details = info.payload === nothing ? nothing : JSON.JSONText(info.payload)
    message = info.kind === :api_error ? info.message : ""   # a :validation message is for developers
    return Res.json((; error = (; kind = info.kind, message, details)); status = info.status)
end
app = App(mod = @__MODULE__, error_response = error_envelope)
```

**Declare an extractor by its type, never by a default.** A default that builds or
configures one (`body = Json{T}()`, `theme = Cookie("ui-theme", String)`,
`c = Claims(T; denied = f)`) is refused at registration. Their homes: the type,
`path(…; cookie_names = (theme = "ui-theme",))`, and `App(; claims_unauthorized, claims_denied)` /
`path(…; claims_denied = f)`. No extractor constructor takes a validator (`Json(T, f)`,
`Json{T}(f)`, `Claims(T, f)` were removed in #992): a check is `validate(::T)`, or a wrapper type
with its own `validate`. A plain default must be a literal or a `const` (`page::Int = 1`); a
computed one is refused too. Keyword parameters bind from the query like positional ones:
`h(req; page::Int = 1)`.

> **Mass assignment.** Binding a request body straight to a struct that carries privileged fields
> (`is_admin`, `role`, `user_id`, ownership keys) lets a client set them. Use a separate input struct
> without those fields and assign them server-side.

---

## 6. Auth: middleware authenticates, guards authorize

```julia
using Sockets, Nitro.Auth      # `ip"…"`; `jwt_validator`

serve(app; middleware=[
    ExtractIP(forwarded_header=:x_forwarded_for, trusted_proxies=[ip"127.0.0.1"]),
    SessionMiddleware(store=MemoryStore()),
    BearerAuth(jwt_validator(secret; issuer="myapp", audience="api", profile=:strict)),
    CSRFMiddleware(ENV["CSRF_SECRET"]),
])

# Route-scoped authorization:
path("/api/admin/users", AdminHandlers.list_users, method="GET",
     middleware=[GuardMiddleware(login_required(), role_required("admin"))])
```

**The error contract — the decisions are not negotiable, the response bodies are:**

| Status | Meaning | Produced by |
|--------|---------|-------------|
| `401` | Unauthenticated | Auth middleware — including a validator that *throws* |
| `403` | Authenticated but not authorized | Guards |
| `302` | Browser redirect to login | `login_required()` |

Guards: `login_required(; redirect_url, session_key, denied)`, `role_required(role; role_key, denied)`,
`permission_required(permission; permissions_key, denied)`,
`claim_required(claim, value; kind=:equals|:contains, denied)`, `kid_required(allowed; denied)`.
`role_required` and `permission_required` are thin aliases over `claim_required`.

An app with one error shape everywhere sets `App(error_response = (req, info) -> Response)` and passes no
factory: it builds the default refusals too, with the reason below as `info.kind`. It never decides
whether to refuse. `login_required`'s redirect and a custom guard's own response do not go through it.

For one place that answers differently, a factory `(req, reason) -> Response` wins over it:
`BearerAuth(v; unauthorized = f)` / `CookieAuthMiddleware(v; unauthorized = f)` and
`denied = f` on every guard above. A `Claims{T}` parameter's are
`App(; claims_unauthorized = f, claims_denied = g)` for the whole app, overridable per route with
`path(…; claims_denied = g)`. Reasons are `:missing_credentials`, `:invalid_credentials`,
`:forbidden`, `:login_required` — never finer. The factory must return a response (anything else
is a `500`, never an admission). Do not write an outer middleware that rewrites Nitro's `401`/`403`.

A **custom guard** passed to `GuardMiddleware` follows the same fail-closed rule: return `nothing`
to admit or a `Response` to deny. Anything else (`false`, a `Dict`, a status `Int`) is a
`500`, never an admission.

The authenticated principal is a `Principal` — an immutable, dict-like wrapper over *verified* claims
with typed `id` and `kid` fields. Read it with `getprincipal(req)` (`nothing` when no token
authenticated the request); `getuser(req)` is whatever the validator returned, which with a
`user_validator` is your own user object.

> **Authentication is not authorization.** A route that loads a record by a client-supplied id must
> verify the caller *owns* it. `login_required()` alone is an IDOR waiting to happen.

---

## 7. Sessions and CSRF

```julia
SessionMiddleware(
    store      = MemoryStore(),   # REQUIRED -- there is no default store (#171)
    max_age    = 86400,     # sliding: every write moves the expiry
    absolute_max_age = 7 * 86400,  # hard cap from creation, however active; `nothing` = off (#362)
    secure     = true,      # keep true in production
    httponly   = true,      # never lower this
    samesite   = "Lax",
    rotate_on_auth = true,  # regenerates the session id on login — leave on
)
```

The session cookie is named `__Host-nitro_session` by default (#329): the strongest name its
attributes allow, so a sibling subdomain or a plain-HTTP hop cannot plant its own session id on
the victim. With a `domain` or a non-`/` `path` it becomes `__Secure-nitro_session`, and plain
`nitro_session` only with `secure=false`. Do not pass `cookie_name` unless you must; an explicit
`__Host-`/`__Secure-` name the attributes cannot carry is an `ArgumentError` at construction. The
cookie holds only a random id, so `SessionMiddleware` takes no `secret_key`. Passing one is a
`MethodError`, and a `config::CookieConfig` carrying one is an `ArgumentError`
([#339](https://github.com/PingoLee/Nitro.jl/issues/339)).

Read and write through `getsession(req)`. Call `regenerate_session!(req, store)` on any privilege
change you perform manually. It returns `nothing`, and rotates nothing, when a concurrent request
logged the session out first (#361). Rotation keeps the session's absolute clock, except for a
logout: `empty!(getsession(req))` + `regenerate_session!` starts a fresh one (#362).
`CSRFMiddleware(secret)` is required for cookie-authenticated
mutations; its cookie is deliberately **not** `httponly` so the SPA can read and echo the token in
the `X-CSRF-Token` header (or a `_csrf` form field / JSON key).

**`SessionMiddleware` must be outside `CSRFMiddleware`** — global, and listed first. The token's
HMAC covers the session id (`getsessionid(req)`), so a token minted for one visitor
cannot be replayed for another. With no session id present the gate **fails closed**: no token is
issued and every unsafe request gets `403`, with a warning naming the ordering rule — there is no
unbound fallback.

**Put `CSRFMiddleware` in the global pipeline, or on a group — never on a single route.** Tokens
are issued to the page that renders the form, so a `CSRFMiddleware` scoped to a `method="POST"`
route never issues one and refuses every request it sees. Scope guards per route; scope CSRF per
app, or per browser **group** (#439): `include_routes("", browser_routes; middleware =
[SessionMiddleware(...), CSRFMiddleware(secret)])`, with every form page and the `/api/csrf`
token endpoint inside the group, keeps a bearer API out of sessions and CSRF entirely. Global placement costs no
session per request (#431). A new visitor gets a token only when a handler calls
**`csrf_token!(req)`**, which returns the token for a hidden `_csrf` field or a JSON body, masked
afresh on every call (BREACH, #436): never compare two tokens with `==`. The raw token in the
cookie (before the first `.`) is accepted too, for an SPA that reads `document.cookie`. A
visitor whose session is saved anyway (it already exists, or the request wrote to or rotated it)
gets one unasked. An SPA shell (`spafiles`, or the proxy) runs no handler, so give the app a
`GET /api/csrf` endpoint returning `csrf_token!(req)`. The app fetches it at boot, after login
or logout, and on a `403` (then retries once): the token dies with its session, and the cookie
expires `ttl` seconds after the last `csrf_token!` (seven days by default, the session's default
`absolute_max_age`; keep `ttl` at least as long as your session lifetimes, #441). A handler that
rotates the session calls `csrf_token!` **after** `regenerate_session!`, because a rotation retires the client's earlier token. `csrf_token!` throws
`ArgumentError` outside `CSRFMiddleware` or without a session.

**Bearer-only requests skip the token check (#438)**: `Authorization: Bearer <token>` (any case)
**and no `Cookie` header at all**. A browser never attaches that header cross-site, so with no
cookie there is nothing to forge, and a bearer API can share the global pipeline with a cookie UI.
Any cookie, even an unrelated one, keeps the check on. CSRF does not authenticate the token;
`BearerAuth` still must. Opt out with `CSRFMiddleware(secret; exempt_bearer = false)`.

**Tokenless alternative: `CrossOriginProtection` (#437)** — Go 1.25's check. Unsafe requests pass
on `Sec-Fetch-Site: same-origin|none`; with no `Sec-Fetch-Site`, only if `Origin` host:port equals
`Host`; with neither header (non-browser) they pass; `trusted_origins` (exact origins, the
`WebSocketOrigins` parser) and `exempt_paths` (whole segments) exempt the rest. Everything else,
`same-site` included, is `403`. No token, no session, so no SPA bootstrap endpoint; it composes
with `CSRFMiddleware` or replaces it. Reads `Host`, never `X-Forwarded-Host`: the proxy must keep
the public `Host`.

The cookie is `__Host-csrf_token` by default, so a sibling subdomain cannot overwrite it. Browsers
accept that prefix only on a `Secure`, `Path=/`, `Domain`-less cookie, and `CSRFMiddleware` throws
an `ArgumentError` at construction rather than let the browser discard the cookie silently. For
plain-HTTP development pass `cookie_name="csrf_token"` with `secure=false`. The CSRF secret may be
a `String` or a `SecretString`.

**Cookies.** Configure the key on the app you serve, from the environment:
`configcookies(app; secret_key = SecretString(ENV["COOKIE_SECRET"]))`. The key must be **at least
32 random bytes** — anything shorter, or anything that is not a string, is an `ArgumentError` — and
is held as a `SecretString`, so no config or middleware prints it. With a key set, every
`set_cookie!`/`get_cookie` encrypts and decrypts, and an encrypted value is **bound to its cookie
name and to its `Max-Age`/`Expires`**, which the server enforces; a cookie with neither never
expires server-side. A cookie that does not open — tampered, expired, another key, copied from
another cookie — reads as the **default**, never a 500. `get_cookie(req, …)` and
`set_cookie!(req, res, …)` without `app` use the cookie config of the `App` **serving the request**
(#308), read from the request (#1073); there is no `set_cookie!(res, …)` with neither. A key set only on the global
app (`configcookies(secret_key = …)` without `app`) does not reach an explicit `App`. Cookie names match **exactly**. Never keep *who the user is* in a cookie — use the session
or a JWT with `exp`.

---

## 8. Static files and SPA

```julia
staticfiles(app, "public", "static")   # serve ./public at /static
spafiles(app, "dist", "/"; except = ["/api"])   # history-mode fallback; an unknown /api path stays a 404
dynamicfiles(app, "build", "media")    # re-read from disk per request
```

`staticfiles` snapshots file contents at startup; `dynamicfiles` reads per request. Use `spafiles`
for a Vue/React/Quasar build so client-side routes fall back to `index.html`, and list the API's prefix in
`except`: without it a wrong `GET /api/…` is a 200 with the page. `mountdir` is
canonicalized, so `"static"`, `"/static"` and `"static/"` name the same mount.

**Mounts do not serve everything in the folder.** Hidden entries (any path component starting with
`.`, relative to the folder — so `.env` and all of `.git/`), symlinks resolving outside the folder,
filenames the router reads as patterns (`*`/`**` shadow sibling URLs; a `{`/`}` name is parsed as a
path parameter), and non-regular
files are refused; the mount logs what it skipped at startup. All of this is evaluated **once, at
mount time** — `dynamicfiles` re-reads file *contents* per request, not the rules. **Do not mount a
directory untrusted users can write to** (an uploads folder): put it behind a reverse proxy, or serve
it from a handler that authorizes each request. See `docs/design/static-serving-boundary.md`. `include_hidden=true` and
`allow_symlink_escape=true` opt out per mount and widen what is publicly reachable. To serve a
dotted directory, mount it as its own root — `staticfiles(app, "public/.well-known", ".well-known")` —
since the rule tests components *below* the folder, never the folder's own name. Only files present
at startup get a route, so a directory that gains files at runtime needs a handler, not a mount.

---

## 9. Background work

Task submission **requires** a `user_id`; read and manage APIs take it optionally, and passing a
non-empty one enforces watcher-based access:

```julia
app = App(mod = @__MODULE__)
serve(app; middleware=[
    worker_startup(app; queues=["reports"], store=persistent_store, recover_zombies=true),
])

# Returns the STORED id ("<user_id>::report-42"), not the key you passed.
task_id = submit_task(app, "report-42", () -> build_report(id), Owner(user_id))
status  = get_task_status(app, task_id, Owner(user_id))
cancel_task(app, task_id, Owner(user_id))
```

Every task API takes a required `TaskAuthority`: `Owner(user_id)` to act as that identity, or the
named `System()` bypass. Omitting it is a `MethodError`, not a silent bypass — and a bare `String`
is not an authority either. `System()` is for a deliberate admin path, never the default for a
user-scoped route. Keep the returned id (or rebuild it with `scoped_task_key`) — under the default
`:user` scope it is namespaced by owner, which is what stops one user reading or cancelling
another's task by guessing a resource-derived key. For persistence,
`pormg_nitro_worker(db_key="workers")` needs `using PormG` in the **application** so the extension
loads.

**Computation longer than a few milliseconds does not belong in a handler.** Julia cannot preempt a
task: a handler that computes without waiting holds its `:default` thread until it returns, and
once every default thread is held, every other request waits for one. Measured with 8 default
threads, 8 handlers each computing for 200 ms took a minimal route from about 100k requests per
second to 1.5k, with a p99 of 192 ms: the handlers' own run time. Waiting on a database, an HTTP
call or a file is not computing; it already gives the thread back. For real computation:

- **Move it to a queue whose concurrency leaves threads free, and answer `202`.** The queue bounds
  how many run at once, so the other requests keep their threads however many are submitted. A
  full queue refuses the next submit with `WorkerCapacityError`, which Nitro answers `503`.

  ```julia
  serve(app; middleware = [worker_startup(app;
      queues = ["compute" => max(Threads.nthreads(:default) - 2, 1)])])

  function start_fit(req::Request, id::Int)
      task_id = submit_queued_task(app, "compute", "fit-$(id)",
                                   task_info -> fit_model(id), Owner(user_id))
      return Res.json(Dict("task_id" => task_id); status = 202)
  end
  ```

- **Work that must survive a restart, or must not share the web process's CPU, memory or crashes, goes on
  an `External` queue**, which a second process runs. Both processes call one setup function; the job is
  named and takes a typed argument, never a closure; the store is a database
  (`pormg_nitro_worker`), since the in-memory one is refused:

  ```julia
  @kwdef struct FitArgs; dataset_id::Int; end

  function setup_workers!(app)
      declare_queues!(app, ["heavy" => External(on_lease_expiry = :requeue)])
      register_job!(app, "fit_model", FitArgs) do task_info, args
          fit(args.dataset_id; on_batch = () -> checkpoint!(task_info))
      end
  end

  # web process: setup_workers!(app), then worker_startup(app; store) with no `queues`; in a handler:
  submit_queued_task(app, "heavy", "fit-42", Job("fit_model", FitArgs(dataset_id = 42)), Owner(user_id))

  # consumer.jl, `julia -t 5,2 --project consumer.jl`: two interactive threads or it refuses to start
  setup_workers!(app)
  consume!(app; store = pormg_nitro_worker(db_key = "db"), queues = ["heavy" => 4], log_runs = true)
  ```

  A run can happen twice (a consumer that died, a deploy), so the job must be safe to repeat: for an
  email or a charge, record in the same database that it was done, or send an idempotency key. A deploy
  repeats a run whose job was told of the stop, or that had not started, whatever the queue's policy, and gives its
  attempt back. A job that returns without asking is `COMPLETED`. `max_attempts` counts expired leases, which a long job
  with no `checkpoint!` still meets at a deploy (#1240). After a consumer that died, you choose: if it should
  not, use `on_lease_expiry = :fail`. Keep `checkpoint!` in its loops: that is how a cancel and a
  deploy reach it. Progress and a cancel cross the processes at each heartbeat, every 20 seconds by default:
  for a live progress bar pass `consume!(…; heartbeat = Second(2))`, not a shorter `lease`.

- **Or call `yield()` every 1–2 ms** inside a loop that has to stay in the handler. It does not
  reduce the CPU the work takes, but it bounds how long a cheap request waits behind it. **Julia
  1.13.0 through 1.13.3 have one caveat, fixed in 1.13.4:** a task parked in `sleep` can stay
  behind the yielding loop until it ends, but only while no other timer is alive in the process
  (#586). `serve()`
  holds such a timer on those versions (#598), so a running server is covered. Code that runs
  yielding loops while no server is up can hold `keepalive = Timer(typemax(Int32))` itself.

**A handler that runs long should stop when nobody waits for it.** Nothing can stop a handler
from outside, so it asks (#466). `cancel_requested(req)` turns `true` when the client closes or
resets the connection, or when `terminate` begins the drain. `cancel_reason(req)` says which. It
is the same function a worker callback polls as `cancel_requested(task_info)`.

```julia
function export_report(req::Request)
    rows = Row[]
    for page in 1:npages
        if cancel_requested(req)
            cancel_reason(req) === :shutdown && return Res.status(503)   # a deploy: retry
            return Res.status(499)                                       # the client left
        end
        append!(rows, fetch_page(page))
    end
    return Res.json(rows)
end
```

- **Cheap enough for a hot loop.** The socket is probed at most every 10 ms. A check in between
  is a context lookup, a clock read and two atomic loads, and allocates nothing. A handler that
  never checks pays nothing.
- **A check is not a yield.** It gives up no thread, so a computing loop still needs the queue or
  `yield()` above. Check where you would yield.
- **Call it from the handler's own task.** Each check reads the request's state, which is not safe to
  read while another task writes to it. Do not poll `req` from a task you spawn.
- **It cannot see** a pipelined next request's later disconnect, or a peer that vanished without
  a FIN or reset. A client that half-closes after sending reads as gone, as in Go. An
  `internalrequest` has no connection, so only `:shutdown` fires.

---

## 10. Bootstrap

Explicit startup only: **load config → resolve secrets → run initializers → build routes and
middleware → `serve(context=…)`.**

```julia
Base.@kwdef struct AppSettings                # yours: a default, or none for what must be given
    page_size::Int = 50
    mail_key::SecretString
end
const AppConfig = Nitro.Settings{AppSettings} # Nitro's blocks, and yours under `custom`

config = Nitro.load_settings(AppConfig, joinpath(root, "config", "settings.toml");
                             env_names = ("custom.mail_key" => "MAIL_KEY",))

urlpatterns(app, "", Routes.routes(config))   # register routes FIRST

serve(app; settings = config.server,          # host and port; the app is serve's ONLY positional argument
      middleware = (worker_startup(app; settings = config.workers, queues = ["reports"]),),
      context = config)                       # reach it from a handler with getcontext(req, AppConfig)
```

`load_settings` fills the structs' defaults, then the file, then its `[dev]`/`[test]`/`[prod]` tables for the
environment (`[prod.server]`), then variables: `HOST` and `PORT` are built in, and `env_names` adds yours. It reports
every problem at once, by name and never with a value. The file goes to git, so **it holds no secret**: a secret is a
`SecretString` field with no default, from a variable. **A block starts nothing by itself**: pass each one to its call.
`serve` prints what was set, and warns about a block that nothing uses. An explicit keyword wins over the block.

Inside a package, all of this runs in `main()`, never in the module body: a module body runs once,
in the precompile worker, so anything it connects or starts is gone at run time. The program is
`main.jl` at the project root, as `Nitro.newapp` writes it: its `(@main)` calls `MyApp.main()`
inside a `try`, and on failure prints one line, `Nitro.startup_failure_text(e)`, on `Core.stderr`
and returns `1`. In a compiled executable an exception that escapes `@main` is printed field by
field, secrets included, and `serve` only sanitizes its own errors, not the start-up code before
it. Never interpolate a secret into an `error(...)` or `ArgumentError` message thrown at start-up:
the line keeps those messages verbatim.

There is **no `Nitro.config`**. The config is a value the application loads and passes on; inject it through the app
context, never a hidden global. Config must be swappable in tests without mutating framework state:
a handler's unit test passes its own with `Nitro.test_request(app, …; context = cfg)` (§3).

**The environment name, though, is Nitro's.** `current_env()` returns `"dev"`, `"prod"` or
`"test"`, resolved from `NITRO_ENV`, then `GENIE_ENV`, then `"dev"`, and validated — an
unrecognised value throws at `serve()`. Do not write your own `get(ENV, "APP_ENV", "dev")`:

```julia
config = Nitro.load_settings(AppConfig, path; env = current_env())   # the default; it selects the file's tables
```

With PormG, **name the environment at the `load` call**: outside a REPL PormG refuses a
`load`/`load_many`/`register_connection` with none, rather than guess. Name it as the boot
`Nitro.newapp` writes does — `env = something(sync_pormg_env!(), current_env())`: a set
`PORMG_ENV`, else `NITRO_ENV`/`GENIE_ENV`, else `"dev"` — and keep a `connection.yml` block for
each environment you run in (`prod:` for `NITRO_ENV=prod`); `default_env:` is not read. A bare
`env = current_env()` would silently override a `PORMG_ENV` the deployment set. An environment set in `NITRO_ENV`/`GENIE_ENV` is
also published to `ENV["PORMG_ENV"]` as a default, so a `load` with no `env=` gets it when it is
set; the `"dev"` fallback is **not** published. Set `NITRO_ENV` **before** `using`, as with
`RAILS_ENV`/`MIX_ENV`.

**Load and bind PormG in `main()`, include models in the module body.** `include("../db/models.jl")`
defines the `models` module; `main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)` calls
`PormG.Configuration.load_many(["db"]; root, env)` and then
`PormG.Models.set_models(models, joinpath(root, "db"))`. Do not put `@import_models` in a
package's module body with `load_many` in `main()`: it registers the models as it includes them,
PormG refuses that before their folder is loaded, and a precompile is never a REPL — the package
does not precompile. Loading in the module body instead would read `db/connection.yml`, password
included, at precompile time, and a JuliaC image keeps it.

**`db/models.jl` ends with a `Models.@models` line naming every model.** That line is the model set
`set_models` registers, and `set_models` refuses a module without one (`ModelDefinitionError`).
Bind each model with a typed global, the form PormG's template writes:

```julia
# db/models.jl
module models

import PormG.Models

Product::Models.ModelType = Models.Model("products",
    id   = Models.IDField(),
    name = Models.CharField(max_length = 100),
)

Models.@models Product

end
```

**Find `db/` from `root`, not from `pkgdir` alone.** In a JuliaC executable `pkgdir` and
`@__DIR__` name the temporary copy of the project the image was built from, gone at run time. So
`main.jl` passes `root = get(ENV, "APP_ROOT", pwd())`: set `APP_ROOT` to the folder that holds
`db/`, or start the program there. Called from the REPL, `MyApp.main()` keeps the `pkgdir` default.

**Close the pools when the server stops**, if the app serves and terminates in one process (a test,
a re-serve): add `pormg_nitro_pools(keys = ["db"])` to `serve`'s middleware. It closes them after
`terminate` has stopped accepting and the requests in flight have finished, never during the
drain. A key that is not loaded is an error when it is built, so build it after `load_many`.

**Warm the first request in the package's precompile workload**, or it pays the compile. Without
one, a small app's first requests took about 1.5 s. Describe the server in one function, `build`, and give the same
one to `main` and to the workload, since a different middleware tuple is a different server type and the
first request compiles it again. `Nitro.newapp` writes this (#1238): add routes and global middleware to its
`build`, never to `main` alone.

**PormG's queries are compiled in a package beside the app**, `MyAppPrecompile/`, a `path` dependency the app loads
with `using MyAppPrecompile`. It calls `PormG.precompile_workload(; adapter = :sqlite)` (`:postgres` for Postgres.jl
and LibPQ), so an edit of the app does not compile them again. Its `using` line stands inside PrecompileTools'
`@recompile_invalidations begin … end`, which compiles again what those packages lose by being loaded together.
**When you add a dependency to the app, add it there too**, to its `Project.toml` and that `using` line, with the same
`[sources]` and `[compat]`: DataFrames or a second driver that only the app loads makes the first query compile for
many seconds. **Load one database driver per process**, the one the app uses. The recipe for an existing app: *Deployment → The first database query*.

The app's own workload:

```julia
using PrecompileTools: @compile_workload

function build(app, config, store)             # registers the routes, returns serve's keywords
    urlpatterns(app, "", Routes.urlpatterns())
    return (; settings = config.server, context = config,
              middleware = (worker_startup(app; settings = config.workers, queues = ["reports"], store),))
end

# in `main`: serve(app; build(app, config, pormg_nitro_worker(db_key = "db"))..., secret_key = …)

@compile_workload Nitro.precompile_app(AppConfig(custom = AppSettings(mail_key = SecretString("x"^32)));
                                       databases = ("db",),
                                       requests = (Nitro.precompile_request("GET", "/health"),)) do app, config
    build(app, config, pormg_nitro_worker(db_key = "db", create_table = false))
end
```

- `precompile_app` runs `build` on an `App` of its own. It compiles every route without calling it, the server for that
  exact middleware, and the `requests`, which may need no database and no worker. It does nothing while an executable is built.
- **`databases` registers each PormG key offline for the call**, a key that never connects (`"db" => :sqlite` names an
  adapter). Build a PormG store **inside the `do` block**, with `create_table = false`: the call's own arguments are
  evaluated before the key exists. `pormg_nitro_session` and `pormg_nitro_refresh` take it too.
- `build` runs at precompile time, so neither it nor a middleware it builds may connect or read `ENV`. What needs a secret
  takes it as an argument: `main` passes the real one, the workload a placeholder of the same type.
- Another shape: call `Nitro.precompile_routes`, `Nitro.precompile_server` and `Nitro.precompile_request` yourself. The
  recipe and its rules: *Deployment → Warming your own server shape*.

`current_env()` **reports**; it must never **gate**. Selecting a config file, log verbosity, seed
data: fine. Deciding whether a cookie gets `Secure`, whether CSRF is enforced, or whether error
detail is rendered: no — those must fail closed on their own switch, because the environment
variable is the thing most likely to be missing on the box that matters. Nitro ships no
`isdev()`/`isprod()`/`istest()` for exactly this reason.

Errors never leak: a throwing handler returns a generic `{"message": "500: Internal Server Error"}`
(or what `App(error_response = …)` builds, which is never given the exception).
`serve(...; show_errors=true)` (the default) controls **server-side logging only** — turning it off
does not harden the response, it just blinds your logs. Keep it on.

Client input errors are **400**, not 500: a malformed or missing scalar path/query parameter, and any
extractor or `validate` failure, return `{"message": "400: Bad Request"}` and are logged at `@debug`
with no stack trace. Only a genuine handler fault is a 500. So a path converter is a *binding*
declaration, not a routing filter — `/user/abc` against `<int:id>` is a 400, not a 404 — and a scalar
query parameter with no default is **required**: omitting it is a 400, not `nothing`.

---

## Anti-patterns

| Anti-pattern | Preferred |
|--------------|-----------|
| `@get "/x" function ...` / `get("/x", handler)` | `path("/x", handler, method="GET")` |
| `serveparallel()` | `serve()` — already multithreaded via `Threads.@spawn` |
| `html(...)` / `js(...)` / `css(...)` / `xml(...)` / `text(...)` / `binary(...)` | `Res.html(...)` / `Res.send(...; content_type=...)` — the bare names are request parsers |
| Unescaped interpolation into `Res.html()` or `Res.send(...; content_type=...)` | Escape first; or return JSON and render client-side |
| `req.context[:session]`, `req.context[:user] = u`, `req.context[:k] = v` (there is no `context`) | `getsession(req)` (likewise `getuser`, `getip`, `getparams`), `setuser!(req, u)`, `Nitro.extensions(req)[:k] = v` |
| `using Nitro, HTTP` | `using Nitro` and `import HTTP`, with HTTP.jl's calls qualified (#1060) |
| Reaching into `getjson(req)["field"]` for a typed body | `Json{T}` extractor + `validate` |
| Reading `getprincipal(req)["claim"]` (an `Any`) for typed token claims | `Claims{T}` extractor — verified claims only, `401` without a token, `403` when they do not bind |
| Binding a request body to a struct with `is_admin` / `user_id` | A separate input struct; assign privileged fields server-side |
| `if user.role == "admin"` inside a handler | `role_required("admin")` guard on the route |
| `login_required()` on a route that loads a record by client id | Also verify ownership — otherwise IDOR |
| `submit_task(key, cb)` without an authority | `submit_task(key, cb, Owner(user_id))` |
| A handler that computes for more than a few milliseconds | `submit_queued_task` to a bounded queue and answer `202`, or `yield()` every 1–2 ms — Julia cannot preempt it |
| A long handler that runs to the end after its client left, or past a deploy's drain | Poll `cancel_requested(req)` and stop; branch on `cancel_reason(req)` (`:client_disconnected`, `:shutdown`) |
| Counting on the worker drain when systemd or Docker stops the process | A signal skips it (#1224): put work that must survive a restart on an `External` queue, and pass `worker_startup(app; cancel_left_pending = true)` so the next start closes the `PENDING` tasks an in-process queue left (one process per store) |
| Polling `get_task_status(key, …)` with the key you submitted | Poll with the id `submit_task` returned, or `scoped_task_key(key, Owner(user_id))` |
| Mutating a `Response` returned by inner middleware | `add_response_headers(resp, extra)` |
| A global mutable config object | A typed struct passed via `serve(context=…)` |
| `show_errors=false` "for security" | Leave it on — the client response is already generic |
