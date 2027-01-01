# Nitro.jl

Nitro is a Julia web framework with its own HTTP/1.1 server, on Reseau's sockets. It does not depend on HTTP.jl (#1049); an application that calls an HTTP client adds one itself.

The current public routing contract is centered on `path()`, `urlpatterns()`, and `include_routes()`. `serve()` is the primary server entry point and always runs each request on its own thread-pool task, so start Julia with `--threads=auto` and a `--heap-size-hint` in production (see [Running in Production](docs/src/tutorial/deployment.md)).

## Installation

Nitro is not in Julia's General registry yet
([#1064](https://github.com/PingoLee/Nitro.jl/issues/1064) tracks the registration), so `add Nitro`
will not find it — install it by URL:

```julia
pkg> add https://github.com/PingoLee/Nitro.jl
```

That tracks the `main` branch, which carries changes not yet released. For an application, pin a
release by the commit its tag points at (a tag can be moved, a commit cannot):
`pkg> add https://github.com/PingoLee/Nitro.jl#<40-character commit SHA>`, with the SHA from
`git ls-remote https://github.com/PingoLee/Nitro.jl 'refs/tags/v0.11.0^{}'`. Moving to a newer release
is covered in [Upgrading Nitro](docs/src/upgrading.md).

Nitro holds [Reseau](https://github.com/JuliaServices/Reseau.jl), the socket library its server
runs on, to one minor series (`Reseau = "~1.7"` in its `Project.toml`): the server uses Reseau
internals that no semantic version covers. If your application, or a package it uses, needs a
Reseau outside that series, Pkg cannot resolve the environment, and its error names Reseau. Pin the
other package to a version that accepts Reseau 1.7, or wait for (or ask for) Nitro to move its pin.
Nitro moves it on purpose, with an entry in its upgrade log (`Nitro.upgrade_guide`).

## Quick Start

```julia
using Nitro

function greet(req::Request)
    return Res.json(Dict("message" => "hello world"))
end

urlpatterns("",
    path("/greet", greet, method="GET"),
)

serve()
```

## Routing

Nitro uses Django-style centralized route registration.

```julia
using Nitro
using UUIDs

function list_users(req::Request)
    return Res.json(Dict("users" => ["alice", "bob"]))
end

function get_user(req::Request, id::Int)
    return Res.json(Dict("id" => id))
end

function get_key(req::Request, key::UUID)
    return Res.json(Dict("key" => string(key)))
end

urlpatterns("/api",
    path("/users", list_users, method="GET"),
    path("/users/<int:id>", get_user, method="GET"),
    path("/keys/<uuid:key>", get_key, method="GET"),
)

serve()
```

Supported converters are `<int:name>`, `<str:name>`, `<float:name>`, `<bool:name>`, and `<uuid:name>`.

### Modular Routes

```julia
using Nitro

function profile(req)
    return Res.send("profile")
end

function settings(req)
    return Res.send("settings")
end

user_routes = [
    path("/profile", profile, method="GET"),
    path("/settings", settings, method="GET"),
]

urlpatterns("",
    include_routes("/user", user_routes)...,
)

serve()
```

## Request Ergonomics

Nitro reads the request through exported accessor functions. Each one is parsed once per
request and cached, so calling it twice is free:

- `getparams(req)` for path parameters
- `getquery(req)` for query parameters
- `getjson(req)` for JSON request bodies (`nothing` on empty or malformed JSON, or when the request's `Content-Type` is not JSON)
- `getform(req)` for form-encoded request bodies (`Dict()` on empty or non-form bodies)
- `getfiles(req)` for the file parts of a multipart body (Django `request.FILES`)
- `getpost(req)` for the text fields of a multipart body (Django `request.POST`)
- `payload(req)` for a merged `Dict{String,Any}` view of params, form, JSON, and query data
- `getsession(req)` for session state injected by middleware
- `getuser(req)` for the authenticated principal injected by session or bearer auth middleware
- `getip(req)` for the caller IP

They are plain functions, not property sugar: `req.params` and friends do **not** exist. An
earlier version installed them as `Base.getproperty` overrides, which replaced HTTP.jl's own
method for the whole Julia process — run `Nitro.upgrade_guide(from = v"<your pin>")`, or read the
[`upgrading/`](upgrading/) log, if you are migrating.

```julia
using Nitro

function show_request(req::Request, id::Int)
    return Res.json(Dict(
        "id" => id,
        "params" => getparams(req),
        "query" => getquery(req),
        "json" => getjson(req),
        "input" => payload(req),
        "session" => getsession(req),
        "ip" => string(getip(req)),
    ))
end

urlpatterns("",
    path("/items/<int:id>", show_request, method="GET"),
)

serve()
```

For direct handler access, use `getjson(req)`, `getform(req)`, and `payload(req)`. `LazyRequest` still exists for extractors and app-level wrappers, but handler code no longer needs to wrap `Request` just to parse a body.

### Genie Migration

If you are migrating simple Genie handlers, the rough mapping is:

- `params(:id)` or route params -> `getparams(req)["id"]`
- query string lookups -> `getquery(req)["key"]`
- parsed JSON body -> `getjson(req)`
- parsed form body -> `getform(req)`
- a single merged view for simple CRUD handlers -> `payload(req)`

For complex validation or typed conversion, prefer Nitro extractors over manually pulling values out of `payload(req)`.

## App Context

Application configuration belongs in your app, not in Nitro globals. Pass typed config through `serve(context=...)`.
`Nitro.load_settings` fills such a struct from a TOML file and the environment, beside Nitro's own blocks for the server
and the workers: see [Application Config](https://pingolee.github.io/Nitro.jl/tutorial/app_config/).

```julia
using Nitro

struct AppConfig
    app_name::String
    environment::String
end

function health(req::Request, ctx::Context{AppConfig})
    return Res.json(Dict(
        "app" => ctx.payload.app_name,
        "environment" => ctx.payload.environment,
    ))
end

urlpatterns("",
    path("/health", health, method="GET"),
)

config = AppConfig("nitro-app", "dev")
serve(context=config)
```

Recommended bootstrap flow:

1. Load config in your app.
2. Run app initializers.
3. Build route modules with `path()` and `urlpatterns()`.
4. Attach worker lifecycle middleware if your app uses `Nitro.Workers`.
5. Start Nitro with `serve(context=app_config)`.

## Development Hot Reload

Nitro supports optional hot reload through `Revise.jl`.

The important rule is simple:

- development: load `Revise` before `Nitro`
- production: do not load `Revise`

Example for a simple app:

```julia
using Revise
using Nitro

urlpatterns("",
    path("/health", req -> Res.json(Dict("ok" => true)), method="GET"),
)

serve(revise=:lazy)
```

Valid `revise` values are:

- `:none` disables hot reload
- `:lazy` checks for revisions before each request
- `:eager` waits for file change notifications and revises in the background

Passing any other value raises an `ArgumentError`.

For production, start Nitro normally:

```julia
using Nitro

serve()
```

If you use a package wrapper around Nitro, such as an application module with a `start_server()` function,
that wrapper should expose a `revise` keyword and forward it to `serve(...)`.

For example:

```julia
function start_server(; revise=:none, async=false)
    serve(; revise=revise, async=async)
end
```

Then an end user can run the app in development like this:

```julia
using Revise
using MyApp

MyApp.start_server(revise=:lazy)
```

This is the recommended setup for package-based Nitro applications.

## Worker Startup

`Nitro.Workers` already provides task submission APIs. For app bootstrapping, use the public
startup helpers instead of reaching into the worker internals.

```julia
using Nitro

queues = ["reports", "agendamento"]

urlpatterns("",
    path("/health", req -> Res.json(Dict("ok" => true)), method="GET"),
)

serve(
    context=my_config,
    middleware=[
        worker_startup(
            queues=queues,
            cleanup_interval_hours=24,
            cleanup_retain_days=7,
        ),
    ],
)
```

If you need to prepare workers outside server startup, use `Nitro.Workers.start!(app; ...)`
with an `App` directly.

## Session Middleware

`SessionMiddleware` manages server-side session state and now exposes cookie security settings directly.

```julia
using Nitro

function login(req::Request)
    getsession(req)["user_id"] = 42
    return Res.json(Dict("logged_in" => true))
end

function profile(req::Request)
    session = getsession(req)
    user_id = isnothing(session) ? nothing : get(session, "user_id", nothing)
    return isnothing(user_id) ? Res.send("Unauthorized", status=401) : Res.json(Dict("user_id" => user_id))
end

urlpatterns("",
    path("/login", login, method="POST"),
    path("/profile", profile, method="GET"),
)

store = MemoryStore()          # in-process sessions; `store` is required

serve(middleware=[
    SessionMiddleware(
        store=store,
        max_age=3600,
        secure=false,          # local HTTP only; with secure=true the cookie is __Host-nitro_session
        httponly=true,
        samesite="Lax",
    ),
])
```

Use `secure=false` for local HTTP development only. Keep `secure=true` in production.

`SessionMiddleware` accepts any `AbstractSessionStore`, not just the built-in in-memory store. Both `SessionMiddleware` and `BearerAuth` converge on `getuser(req)`, so guards can stay agnostic to whether auth came from a server-side session or a JWT.

## Auth Helpers

`Nitro.Auth` contains higher-level security primitives without coupling Nitro core to a database layer.

```julia
using Nitro
using Nitro.Auth

# At least 32 random bytes (RFC 7518 §3.2) — generate once with
# `bytes2hex(Nitro.Crypto.secure_random_bytes(32))`, then read it from the environment.
secret = ENV["JWT_SECRET"]

token = encode_jwt(Dict("sub" => "42", "role" => "admin", "exp" => trunc(Int, time()) + 3600), secret)
validator = jwt_validator(secret)

function profile(req::Request)
    return Res.json(Dict("user" => getuser(req)))
end

urlpatterns("",
    path("/profile", profile, method="GET", middleware=[BearerAuth(validator)]),
)
```

The module also exposes `set_auth_cookie!`, `clear_auth_cookie!`, `make_password`, `check_password`, and `validate_claims`.

## Middleware Order

Nitro applies middleware in this order:

1. Global prefix middleware
2. Custom middleware
3. Default serializer/error middleware
4. Router dispatch

That order matters for auth, session loading, rate limiting, and any request mutation middleware.

## Response Helpers

`Res` is the **only** response-building namespace:

- `Res.json` — `application/json`; a `Vector{UInt8}` is sent verbatim as pre-serialized JSON
- `Res.html` — `text/html`
- `Res.send` — `text/plain` by default; pass `content_type=` for any other type, or a
  `Vector{UInt8}` for `application/octet-stream`
- `Res.status` — bare status code, empty body
- `Res.file` — serves **inline**; pass `disposition="attachment"` to force a download
- `Res.redirect` — **302**; pass `status=307` to preserve the request method and body

The bare names `text`, `json` and `binary` are *request body parsers*, not response builders.

## Documentation

The docs site is built from the files in `docs/src`. The API reference in `docs/src/api/` and the docs homepage in `docs/src/index.md` follow the same public contract as this README.
