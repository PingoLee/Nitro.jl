# Nitro.jl

Nitro is a Julia web framework with its own HTTP/1.1 server, on Reseau's sockets. It does not
depend on HTTP.jl; an application that calls an HTTP client adds one itself.

The public API documented here is:

- `App(mod = @__MODULE__)` for the application handle, which `urlpatterns`, `serve`, `terminate`,
  the static mounts and the cookie calls take as their first argument (`path()` and
  `include_routes()` build values and take none)
- `serve(app)` for starting the server
- `terminate(app)` for graceful shutdown — a bounded drain of in-flight requests, tuned with
  `serve(app; shutdown_timeout=…)` or `terminate(app; timeout=…)`
- `serve(app; revise=:lazy)` and `serve(app; revise=:eager)` for optional development hot reload
  with `Revise.jl`
- `path()`, `urlpatterns(app, …)`, and `include_routes()` for route registration
- `getparams(req)`, `getquery(req)`, `getjson(req)`, `getform(req)`, `getfiles(req)`,
  `getpost(req)`, `payload(req)`, `getsession(req)`, `getuser(req)`, and `getip(req)` for
  reading the request
- `serve(app; context=...)` for typed application configuration
- `worker_startup(app; …)` and `Nitro.Workers` for in-process task execution
- `Nitro.Auth` for JWT, auth cookies, password hashing, and auth validator helpers

## Minimal Example

```julia
using Nitro

const app = App(mod = @__MODULE__)

function greet(req::Request)
    return Res.json(Dict("message" => "hello world"))
end

urlpatterns(app, "",
    path("/greet", greet, method="GET"),
)

serve(app)
```

## Centralized Routing

```julia
using Nitro
using UUIDs

const app = App(mod = @__MODULE__)

function list_users(req::Request)
    return Res.json(Dict("users" => ["alice", "bob"]))
end

function get_user(req::Request, id::Int)
    return Res.json(Dict("id" => id))
end

function get_key(req::Request, key::UUID)
    return Res.json(Dict("key" => string(key)))
end

api_routes = [
    path("/users", list_users, method="GET"),
    path("/users/<int:id>", get_user, method="GET"),
    path("/keys/<uuid:key>", get_key, method="GET"),
]

urlpatterns(app, "/api", api_routes)
serve(app)
```

Supported converters are `<int:name>`, `<str:name>`, `<float:name>`, `<bool:name>`, and `<uuid:name>`.

### Modular Route Inclusion

```julia
using Nitro

const app = App(mod = @__MODULE__)

function dashboard(req)
    return Res.send("dashboard")
end

function admin(req)
    return Res.send("admin")
end

admin_routes = [
    path("/dashboard", dashboard, method="GET"),
    path("/admin", admin, method="GET"),
]

urlpatterns(app, "",
    include_routes("/panel", admin_routes)...,
)

serve(app)
```

## Request Accessors

Nitro reads a `Request` through exported accessor functions. Each parses once per request
and caches the result, so calling one twice is free and both calls return the same object:

```julia
using Nitro

const app = App(mod = @__MODULE__)

function inspect_request(req::Request, id::Int)
    return Res.json(Dict(
        "id" => id,
        "params" => getparams(req),
        "query" => getquery(req),
        "json" => getjson(req),
        "input" => payload(req),
        "session" => getsession(req),
        "user" => getuser(req),
        "ip" => string(getip(req)),
    ))
end

urlpatterns(app, "",
    path("/items/<int:id>", inspect_request, method="GET"),
)

serve(app)
```

For direct handler access, use `getjson(req)`, `getform(req)`, and `payload(req)`. `LazyRequest` remains useful for extractors, but ordinary handlers should usually stay on plain `Request`.

### Genie Migration Notes

- route params -> `getparams(req)`
- query string -> `getquery(req)`
- parsed JSON body -> `getjson(req)`
- parsed form body -> `getform(req)`
- merged request data for simple handlers -> `payload(req)`

Use extractors when you need typed validation instead of a merged dictionary.

## App Context Pipeline

Keep config in the application layer and pass it into Nitro at startup.
`Nitro.load_settings` fills such a struct from a TOML file and the environment, beside Nitro's own blocks for the server
and the workers: see [Application Config Example](tutorial/app_config.md).

```julia
using Nitro

const app = App(mod = @__MODULE__)

struct AppConfig
    app_name::String
    environment::String
end

function config_handler(req::Request, ctx::Context{AppConfig})
    return Res.json(Dict(
        "app" => ctx.payload.app_name,
        "environment" => ctx.payload.environment,
    ))
end

urlpatterns(app, "",
    path("/config", config_handler, method="GET"),
)

config = AppConfig("nitro-docs", "dev")
serve(app; context=config)
```

Recommended bootstrap pattern:

1. Load config in the app layer.
2. Resolve environment variables and secrets.
3. Build routes and middleware.
4. Start Nitro with `serve(app; context=...)`.

## Session Middleware

```julia
using Nitro

const app = App(mod = @__MODULE__)

function login(req::Request)
    getsession(req)["user_id"] = 42
    return Res.json(Dict("logged_in" => true))
end

function profile(req::Request)
    session = getsession(req)
    user_id = isnothing(session) ? nothing : get(session, "user_id", nothing)
    if isnothing(user_id)
        return Res.send("Unauthorized", status=401)
    end
    return Res.json(Dict("user_id" => user_id))
end

urlpatterns(app, "",
    path("/login", login, method="POST"),
    path("/profile", profile, method="GET"),
)

store = MemoryStore()          # in-process sessions; `store` is required

serve(app; middleware=[
    SessionMiddleware(
        store=store,
        max_age=3600,
        httponly=true,
        samesite="Lax",
    ),
])
```

The cookie is `Secure` by default. See [when `secure=false` is needed](tutorial/cookies/sessions.md#Plain-HTTP-in-development)
in development over plain HTTP.

## Middleware Execution Order

Middleware runs in this order:

1. Global prefix middleware
2. Custom middleware
3. Default serializer/error middleware
4. Router dispatch

Place IP extraction before rate limiting and session/auth middleware before guards that rely on `getuser(req)`.
