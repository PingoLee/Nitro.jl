# Application And Server

[`App`](@ref) is the application handle. Every routing, serving and cookie function takes one as
its first argument, and each also has an argument-less form bound to a process-wide default app —
convenient in a script, but prefer an explicit `App` in library code and tests.

```@docs
App
Nitro.newapp
Nitro.install_ai_skills
serve
terminate
internalrequest
getexternalurl
resetstate
Nitro.Core.Constants.SHUTDOWN_TIMEOUT_SECONDS
Nitro.Core.Constants.DEFAULT_READ_HEADER_TIMEOUT_SECONDS
Nitro.Core.Constants.DEFAULT_IDLE_TIMEOUT_SECONDS
Nitro.Core.Constants.DEFAULT_MAX_BODY_BYTES
Nitro.Core.Constants.DEFAULT_MAX_FIELDS
Nitro.Core.Constants.DEFAULT_MAX_JSON_FIELDS
```

## The Server Handle

`serve(app; async = true)` returns the running server, a `Nitro.H1Server`. The name is public but
not exported, so write it qualified. Most code needs only `terminate(app)` and never names the
handle. Name it when you keep it in a typed field, for example to read the port a test bound:

```julia
mutable struct Running
    app::App
    server::Union{Nothing, Nitro.H1Server}
end

running = Running(app, nothing)
running.server = serve(app; port = 0, async = true)
port = running.server.port
```

```@docs
Nitro.H1Server
```

## Settings

Nitro's common settings and an application's own struct, filled from a TOML file and the environment. The names are public
but not exported, so write them qualified. [Application Config Example](../tutorial/app_config.md) shows them together.

```@docs
Nitro.Core.SettingsLoader.Settings
Nitro.Core.SettingsLoader.load_settings
Nitro.Core.SettingsLoader.ServerSettings
Nitro.Core.SettingsLoader.WorkerSettings
```

## Warming a Server in a Precompile Workload

A server with its own `middleware` compiles its connection loop on its first request.
Calling `Nitro.precompile_app` from your package's workload, with the function that describes the server
`main` serves, caches that code in the package image. The recipe is in
[Warming your own server shape](@ref). `Nitro.precompile_server` is the part that compiles the server alone. A workload that also runs requests through
`internalrequest` builds them with `Nitro.precompile_request`, so they have the type a served
request has; see [Warming your own routes](@ref). `Nitro.precompile_routes` compiles every
registered route's handler without calling it, which reaches the routes a workload cannot request,
such as one that needs a database.

```@docs
Nitro.precompile_app
Nitro.precompile_server
Nitro.precompile_request
Nitro.precompile_routes
```

## Start-up Failures in a Compiled Executable

In an executable built by `juliac`, an exception that escapes `main` is printed field by field,
secrets included. `serve` replaces what leaves it with a value-free `LoggedException`, and an
executable's `@main` prints `Nitro.startup_failure_text(e)` for anything else. The recipe is in
[Compiling with juliac](@ref "Compiling with juliac (experimental)").

```@docs
Nitro.Core.Errors.startup_failure_text
Nitro.Core.Errors.LoggedException
Nitro.Core.Errors.AddressInUseError
```

## Environment Resolution

```@docs
current_env
sync_pormg_env!
```

## Describing an App's Routes

`Nitro.describe(app)` returns what is registered on an app: each route's method, pattern, name, its
handler's docstring, what it binds from the request, and what a caller must satisfy to reach it. Use it to review who can call what,
or to compare the routes of two versions of an app:

```julia
"Cancel an order that has not shipped."
cancel_order(req::Request, id::Int) = Res.status(204)

owns_order(req::Request) = nothing      # your own guard
Nitro.describe_guard(::typeof(owns_order)) = "owner of the order"

urlpatterns(app, "/api",
    path("/orders/<int:id>", cancel_order; method = "DELETE",
         middleware = [BearerAuth(validator), GuardMiddleware(role_required("clerk"), owns_order)]))

route = only(Nitro.describe(app))
route.doc                     # "Cancel an order that has not shipped."
string.(route.access)         # ["authentication: bearer token", "claim: role is clerk", "custom: owner of the order"]
```

`parameters` has one entry for each value the handler binds: its name, where it comes from, its type and
whether a request can leave it out. A default is reported as existing, never by its value:

```julia
string.(route.parameters)     # ["path id::Int64"]
route.body                    # :unknown, since the handler receives the request and could read it
```

For a body, [`Nitro.describe_fields`](@ref Nitro.Core.Describe.describe_fields) gives the fields of its struct as the
binder sees them, after a JSON rename. Name the request `_` in a handler that does not use it, and
`body` is `:none`.

It reports what the routes declare, not what a request meets: middleware given to
`serve(middleware = …)` is not in it, and a layer Nitro does not know is only counted. To check that a
route refuses a caller, send it a request with [`internalrequest`](@ref Nitro.internalrequest).

```@docs
Nitro.Core.Describe.describe
Nitro.Core.Describe.RouteInfo
Nitro.Core.Describe.ParameterInfo
Nitro.Core.Describe.describe_fields
Nitro.Core.Describe.FieldInfo
Nitro.Core.Describe.AccessRule
Nitro.Core.Describe.describe_guard
```
