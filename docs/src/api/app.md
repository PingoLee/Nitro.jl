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

## Warming a Server in a Precompile Workload

A server with its own `middleware` compiles its connection loop on its first request.
Calling `Nitro.precompile_server` from your package's workload, with the keywords you pass to
`serve`, caches that code in the package image. The recipe is in
[Warming your own server shape](@ref). A workload that also runs requests through
`internalrequest` builds them with `Nitro.precompile_request`, so they have the type a served
request has; see [Warming your own routes](@ref). `Nitro.precompile_routes` compiles every
registered route's handler without calling it, which reaches the routes a workload cannot request,
such as one that needs a database.

```@docs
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
