# Bigger Applications — Multiple Files

As your application grows you will spread logic across many files. Nitro uses the same
**Handlers / Routes** separation that Django popularised: view-logic lives in handler
modules, URL declarations live in a single routes file.

## Start from `Nitro.newapp`

`Nitro.newapp` writes the layout below and the boot that runs it, the way Django's
`startproject` does. It is public but not exported, so call it qualified:

```julia
julia> using Nitro, PormG

julia> Nitro.newapp("MyApp"; path = "myapp")
```

With PormG loaded it runs PormG's interactive `PormG.setup` to write `db/connection.yml`, then adds
the database driver for the adapter you chose. That is `SQLite` for SQLite. For PostgreSQL it is the
driver you name at `setup`'s driver prompt: `Postgres` (Postgres.jl) or `LibPQ`. An empty answer
means LibPQ, PormG's default, unless `PORMG_POSTGRES_DRIVER` names the other one. For MySQL no driver
is added, and a warning says so: add MySQL.jl yourself. Postgres.jl gives
more throughput under a server. LibPQ is needed for `passfile`, `service`, Unix-socket hosts, or the
full `sslmode` set. Pass `pormg = false` for an app with an in-memory worker store and no database.
`path` must not exist yet, or must be an empty directory.

```
$ cd myapp
$ julia --project -e 'using Pkg; Pkg.instantiate()'
$ export API_SECRET_KEY=$(openssl rand -hex 32)   # at least 32 bytes
$ julia --project main.jl
```

`main.jl` is the program: it calls `MyApp.main()` and catches a failed start-up, and it is the
file a JuliaC build compiles (see *The entry point `newapp` writes* below).

### Give your coding assistant Nitro's skills

Nitro ships the instructions an AI coding assistant needs to write code on it, as **skills**:
`nitro-usage` (routing, handlers, extractors, auth, sessions, workers), `add-route` (a new endpoint
end to end), `deploy-checklist` (a pre-production audit) and `nitro-upgrade` (moving the app to a
newer Nitro). Copy them into the app from its directory:

```julia
julia> using Nitro

julia> Nitro.install_ai_skills()      # or Nitro.install_ai_skills("path/to/myapp")
```

It writes `.github/skills/<name>/`, which any assistant can read, and a discovery stub per skill in
`.claude/skills/<name>/SKILL.md`, which is where Claude Code looks (it then offers `/nitro-usage`
and the others). It deletes nothing and never edits your `AGENTS.md` or `CLAUDE.md`. When neither
mentions the skills, it prints the line to add. Run it again after each Nitro upgrade, so the
skills match the version you run. It lists files an older version left behind as `stale`. It
updates only the skills it installed itself (each holds a `.nitro-installed` marker file): a skill
of the same name your app wrote, `add-route` for example, is left untouched and listed under
`conflicts`.

## Recommended project layout

```
myapp/
├── Project.toml            # Nitro and PormG by URL, plus the database driver
├── Manifest.toml           # written by the first Pkg.instantiate()
├── .gitignore              # excludes db/connection.yml: it holds the database password
├── main.jl                 # the entry point: `julia --project main.jl`, or a JuliaC build
├── dev.jl                  # the same app with hot reload: `julia --project dev.jl`
├── openapi.json            # what the routes take and answer (see An OpenAPI Document)
├── config/
│   └── settings.toml       # host, port, and your own settings: no secrets, it goes to git
├── db/
│   ├── connection.yml      # written by PormG.setup
│   └── models.jl           # your PormG models
├── MyAppPrecompile/        # a package of its own that compiles PormG's queries: add each new dependency here too
├── src/
│   ├── MyApp.jl            # the module and its main() boot
│   ├── Config.jl           # AppConfig, filled by load_config(root) from settings.toml and variables
│   ├── Routes.jl           # all path() declarations
│   └── Handlers/
│       └── HealthHandlers.jl
└── test/
    └── runtests.jl         # one internalrequest test, and one that openapi.json is current
```

The `src/` tree is a Julia package. Its module body only defines code: the `using` lines, the
`App` and the `include`s. Everything that connects or starts runs in `main()`, shown in full
under *The boot `newapp` writes* below. As the app grows, add a handler module per domain
(`ProductHandlers.jl`, `OrderHandlers.jl`) and declare its routes in `Routes.jl`.

---

## Setting up PormG models

PormG models live in `db/models.jl`, outside `src/`, as a module named `models`. `include` that
file in the module body: it creates a plain Julia module you can alias and pass down to handlers
via `import`. Including only defines code, so it belongs in the module body.

**Loading and binding do not.** `PormG.Configuration.load_many` reads `db/connection.yml`, password
included, and `PormG.Models.set_models` binds the models to the connection it loaded. A package's
module body runs once, when it is precompiled, and loading the cached package does not run it
again: PormG's configuration set up there does not exist at runtime, and a JuliaC image would
carry the file's contents. Keep both calls in `main()`, where `newapp` puts the first and shows
the second.

This is also why the module body does not use PormG's `@import_models`. It registers the models
as it includes them, and PormG refuses to register models whose folder no `load` has loaded yet,
outside a REPL. A precompile is never a REPL, so a package with `@import_models` in its module
body and `load_many` in `main()` fails to precompile.

Inside `db/models.jl`, bind each model with a typed global, and end the module with a
`Models.@models` line naming every model: that line is the model set `set_models` registers, and `set_models` refuses a module that
has none. PormG's own template, which `PormG.setup` writes, says the same:

```julia
# db/models.jl
module models

import PormG.Models

Product::Models.ModelType = Models.Model("products",
    id    = Models.IDField(),
    name  = Models.CharField(max_length = 100),
    price = Models.DecimalField(max_digits = 10, decimal_places = 2),
)

Models.@models Product

end
```

The package's module then includes that file and binds it in `main()`:

```julia
# src/MyApp.jl
module MyApp

using Nitro, PormG, SQLite

const app = App(mod = @__MODULE__)

# Include the model file: defines a module named `models`, bound to nothing yet
include("../db/models.jl")

# Alias for convenience: handlers do `import ..appM`
const appM = models

include("Handlers/ProductHandlers.jl")
include("Handlers/OrderHandlers.jl")
include("Routes.jl")

function main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)
    # At runtime: load db/, then bind the models to it.
    env = something(sync_pormg_env!(), current_env())
    PormG.Configuration.load_many(["db"]; root, env)
    PormG.Models.set_models(models, joinpath(root, "db"))
    # ...the rest of main() as `newapp` wrote it
end

end # module
```

Handlers import the alias and use `appM.Product.objects` for queries:

```julia
# src/Handlers/ProductHandlers.jl
module ProductHandlers

using Nitro
using PormG
import ..appM   # the alias defined in MyApp.jl

export list_products, get_product

function list_products(req::Request)
    query = appM.Product.objects
    return Res.json(list(query))
end

function get_product(req::Request, id::Int)
    query = appM.Product.objects
    query.filter("id" => id)
    result = list(query)
    isempty(result) && return Res.json(Dict("error" => "not found"); status=404)
    return Res.json(first(result))
end

end # module
```

---

## Defining handlers

Handler functions live in plain Julia modules — one file per domain area.

```julia
# src/Handlers/MathHandlers.jl
module MathHandlers

using Nitro

export multiply, divide

function multiply(req::Request, a::Float64, b::Float64)
    return Res.json(a * b)
end

function divide(req::Request, a::Float64, b::Float64)
    a == 0 && return Res.json(Dict("error" => "divisor cannot be zero"); status=400)
    return Res.json(a / b)
end

end # module
```

---

## Declaring routes

All `path()` calls are collected in `Routes.jl`. This is the only place that
wires handler functions to URL patterns.

```julia
# src/Routes.jl
module Routes

using Nitro: path, RouteDefinition
import ..MathHandlers
import ..ProductHandlers

urlpatterns() = RouteDefinition[
    path("/api/math/multiply/<float:a>/<float:b>", MathHandlers.multiply, method="GET"),
    path("/api/math/divide/<float:a>/<float:b>",   MathHandlers.divide,   method="GET"),

    path("/api/products",               ProductHandlers.list_products,  method="GET"),
    path("/api/products/<int:id>",      ProductHandlers.get_product,    method="GET"),
    path("/api/products",               ProductHandlers.create_product, method="POST"),
]

end # module
```

`urlpatterns` is a function, so the list is built when `main()` registers it. The module takes only
`path` and `RouteDefinition` from Nitro: under a blanket `using Nitro`, defining its own
`urlpatterns` would silently shadow Nitro's.

---

## Splitting routes across files with `include_routes`

For larger apps, split `urlpatterns` into per-domain files and compose them with
`include_routes`.

```
src/
└── Routes/
    ├── math_routes.jl
    └── product_routes.jl
```

```julia
# src/Routes/math_routes.jl  (included into `Routes`)
import ..MathHandlers

const math_routes = [
    path("/multiply/<float:a>/<float:b>", MathHandlers.multiply, method="GET"),
    path("/divide/<float:a>/<float:b>",   MathHandlers.divide,   method="GET"),
]
```

```julia
# src/Routes.jl
module Routes

using Nitro: path, include_routes, RouteDefinition
include("Routes/math_routes.jl")
include("Routes/product_routes.jl")

urlpatterns() = vcat(
    include_routes("/api/math",     math_routes),
    include_routes("/api/products", product_routes),
)

end # module
```

The prefix passed to `include_routes` is prepended to every path in the included list,
so `/multiply/<float:a>/<float:b>` becomes `/api/math/multiply/<float:a>/<float:b>`.

`include_routes` returns a `Vector{RouteDefinition}`, not a single route, so compose several
groups with `vcat` — nesting them in a plain `[...]` would build a vector of vectors, which
`urlpatterns()` does not accept.

---

## The boot `newapp` writes

This is `src/MyApp.jl` exactly as `Nitro.newapp("MyApp")` writes it when you choose SQLite. A test
generates the app and compares the file with this page, so the two cannot drift apart.

<!-- newapp:src/MyApp.jl -->
```julia
module MyApp

using Nitro, PormG, SQLite
using MyAppPrecompile    # PormG's queries, compiled: a package added above goes there too
using PrecompileTools: @compile_workload

const app = App(mod = @__MODULE__)

# Once db/models.jl defines models, include them here for the handlers (`import ..appM`).
# Including only defines them: `main` binds them to the connection.
#   include("../db/models.jl")
#   const appM = models

include("Config.jl")
using .Config: AppConfig, AppSettings, load_config

include("Handlers/HealthHandlers.jl")
include("Routes.jl")

"""
    main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)

Boot the app and serve it. `load_config` reads `config/settings.toml`, then `HOST` and `PORT`, and
`API_SECRET_KEY` must hold at least 32 bytes; keyword arguments go to `serve` (tests pass
`async = true`).

`root` is the folder that holds `config/` and `db/`. `main.jl` passes `APP_ROOT`, else the
working directory: in a JuliaC executable `pkgdir` names the folder it was built from.
"""
function main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)
    # The environment `PORMG_ENV` names, else `NITRO_ENV` (or `GENIE_ENV`), else "dev": the
    # config's, and the block PormG reads in `root`/db/connection.yml
    env = something(sync_pormg_env!(), current_env())
    config = load_config(root; env)    # here, not in the module body, which runs only at precompile time
    PormG.Configuration.load_many(["db"]; root, env)
    # Once the models are included above, bind them to that connection:
    #   PormG.Models.set_models(models, joinpath(root, "db"))
    urlpatterns(app, "", Routes.urlpatterns())
    serve(app; server_options(app, config, pormg_nitro_worker(db_key = "db"))...,
          secret_key = SecretString(ENV["API_SECRET_KEY"]), kwargs...)
end

# What `serve` gets besides the cookie secret, for `main` and for the workload below. Add
# global middleware here: a server's code is compiled for its exact middleware, so a stack only
# `main` had would be compiled during the first request. A Tuple, not a Vector: a Tuple keeps
# that type known before the first request.
server_options(app, config, store) = (;
    settings = config.server,    # host and port
    context = config,            # a handler reads it with getcontext(req, AppConfig)
    middleware = (
        pormg_nitro_pools(keys = ["db"]),
        worker_startup(app; settings = config.workers, queues = ["reports"], store),
    ),
)

# Compiles the server and the routes while the package precompiles, so the first request does
# not. It runs on an App of its own: nothing here may serve, connect, start a task or read a
# secret or a file, since what a module body does at precompile time is gone at run time. So the
# config is built here, not loaded: give each setting that has no default a placeholder, such as
# `AppSettings(mail_key = SecretString("x"^32))`. Only its type matters.
# `"db"` is registered offline, a key PormG never connects. PormG registers no key while a JuliaC
# executable is built, hence the `if`.
if Base.JLOptions().incremental != 0
    @compile_workload begin
        PormG.Configuration.register_offline("db")
        try
            workload_app = App(mod = @__MODULE__)
            urlpatterns(workload_app, "", Routes.urlpatterns())
            Nitro.precompile_routes(workload_app)      # every route, none called
            config = AppConfig(custom = AppSettings())
            options = server_options(workload_app, config, Nitro.Workers.InMemoryWorkerStore())
            Nitro.precompile_server(workload_app; options...)      # binds no port
            internalrequest(workload_app, Nitro.precompile_request("GET", "/health"))
        finally
            PormG.Configuration.unregister_connection("db")
        end
    end
end

end # module
```
<!-- /newapp -->

`src/Config.jl` holds the app's typed configuration: Nitro's blocks, and a struct of your own under `custom`.
`load_config` fills it when `main` starts:

<!-- newapp:src/Config.jl -->
```julia
module Config

using Nitro: Nitro, SecretString, current_env

export AppConfig, AppSettings, load_config

# The app's own settings: `[custom]` in config/settings.toml. Replace the example with yours.
Base.@kwdef struct AppSettings
    page_size::Int = 50
    # A secret is a `SecretString`, which prints as `****`, and has no default: a missing one must
    # stop the start-up. Name its variable below, and give the workload in the app's module one.
    #   mail_key::SecretString
end

# Nitro's blocks (`config.server`, `config.workers`), and the app's own (`config.custom`).
const AppConfig = Nitro.Settings{AppSettings}

# The defaults, then config/settings.toml, then the environment's tables in it, then variables.
# `HOST` and `PORT` are built in. Every problem is reported at once, by name and without its value.
load_config(root::AbstractString; env::AbstractString = current_env()) =
    Nitro.load_settings(AppConfig, joinpath(root, "config", "settings.toml"); env,
        env_names = (
            #   "custom.mail_key" => "MAIL_KEY",
        ))

end # module
```
<!-- /newapp -->

`config/settings.toml` holds the values that change between machines:

<!-- newapp:config/settings.toml -->
```toml
# The values that change between machines. This file goes to git: NO SECRETS HERE.
# A secret comes from a variable, which src/Config.jl names. `HOST` and `PORT` win over [server].
# A block only holds values. It starts nothing, and the code passes it on.

[server]
host = "127.0.0.1"
port = 8000

# Not set: Nitro's defaults apply. Remove the "# " to change them.
# [workers]
# cleanup_interval_hours = 24
# cleanup_retain_days = 7
# zombie_min_age_hours = 12      # only when several processes share one task table

# The fields of AppSettings, in src/Config.jl.
# [custom]
# page_size = 50

# Only in prod (`NITRO_ENV=prod`). The rest of [server] still applies. [dev] and [test] work the same way.
# [prod.server]
# port = 8080
```
<!-- /newapp -->

Line by line:

- `using Nitro, PormG, SQLite`: `SQLite` is the driver for the adapter in `db/connection.yml`. A
  PostgreSQL app loads `Postgres` or `LibPQ` instead, whichever `postgres_driver:` in that file
  names (LibPQ when it names none).
- `const app = App(mod = @__MODULE__)`: the application handle that every routing and serving call
  takes. `mod = @__MODULE__` is what `serve(revise = …)` tracks.
- `env = something(sync_pormg_env!(), current_env())` is the environment PormG reads
  `connection.yml` in, and the one whose tables `load_config` applies from `settings.toml`. [`sync_pormg_env!`](@ref) publishes `NITRO_ENV` (or `GENIE_ENV`) to
  `PORMG_ENV` when one is set, and returns `PORMG_ENV`, so a `PORMG_ENV` the deployment set
  still wins. With none of the three set, it is [`current_env`](@ref)'s `"dev"`. It has to be
  named, because outside a REPL PormG refuses a `load` with no environment rather than guess one,
  and with it named, `default_env:` in `connection.yml` is not read. Set `NITRO_ENV=prod` in
  production. `PormG.setup` writes a `dev:`, a `prod:` and a `test:` block: check that `prod:` names
  the production database, and on PostgreSQL create the `test:` one (`<name>_test`) before the first
  test run that uses it.
- `main(; root = pkgdir(@__MODULE__), …)`: `root` is the folder that holds `config/` and `db/`. Called from the
  REPL, it defaults to the package's own directory, so `MyApp.main()` works from any working
  directory. `main.jl` passes another one, for the reason given under *The entry point `newapp`
  writes* below.
- `load_many(["db"]; root, env)`: PormG parses `root/db/connection.yml` and validates it; the
  first query connects. The connection key stays `"db"`.
- `set_models(models, joinpath(root, "db"))` binds the models you included to that connection,
  once there are any. Until then the line stays commented out.
- `server_options(app, config, store)` is what `serve` gets besides the cookie secret. `main` calls it
  with the app it serves, the loaded config and the database's worker store, and the workload at the end
  of the file calls it with an app, a config and a store of its own. See [Warming the first request](@ref).
- `settings = config.server` gives `serve` its host and port, and `settings = config.workers` gives
  `worker_startup` its housekeeping. A block only holds values, so each goes to the call that uses it. At
  start-up `serve` prints what was set, and warns about a block that is set and that nothing uses.
- `worker_startup(app; …, store)` with `pormg_nitro_worker(db_key = "db")`: background tasks are
  stored in the database, on the same connection. See [Workers](workers.md).
- `urlpatterns(app, "", Routes.urlpatterns())` registers the routes. The prefix comes first, and
  `""` is the root.
- `config = load_config(root; env)` reads `config/settings.toml` and then the variables, `HOST` and `PORT`
  among them. It runs in `main` because a module body runs only while the package precompiles, on whichever
  machine does that. A key that is no setting, a value of the wrong type or a `PORT` that is no number stops
  the start-up with a message that names it and not its value.
  Add your own fields to `AppSettings`; [Application Config Example](app_config.md) has the whole story.
- `serve(app; …)` is keyword-only. `context = config` makes the config the app's context, so a handler
  reads it with `getcontext(req, AppConfig)`, as in `getcontext(req, AppConfig).custom.page_size`. `API_SECRET_KEY` must hold at least 32 bytes. Keyword arguments to `main` go through to `serve`, which is how a test starts the
  server with `async = true`.
- `pormg_nitro_pools(keys = ["db"])` closes the database pools when the server stops. See
  *Closing the database pools on `terminate`* below.

Global middleware goes in the `middleware` tuple of `server_options`, after `pormg_nitro_pools` and
next to `worker_startup`, and runs before every route, whichever handler it targets. `serve` also accepts a
`Vector`, but converts it at run time, so the type of the request pipeline is not known before
the first request; a `Tuple` keeps it known. In a JuliaC executable that decides whether the
server's listener is compiled into the image or on the first request, provided every layer has a
known type, as `worker_startup(app; store = …)` does. In
[one measured app](https://github.com/PingoLee/Nitro.jl/issues/744#issuecomment-6612245023), the
first request to most routes that do not touch the database took about 1.7 s with the `Vector`
and under 7 ms with the `Tuple` (`health`: 1,660 ms against 0.8 ms):

```julia
server_options(app, config, store) = (;
    settings = config.server,
    context = config,
    middleware = (
        pormg_nitro_pools(keys = ["db"]),
        worker_startup(app; settings = config.workers, queues = ["reports"], store),
        SessionMiddleware(store = MemoryStore()),
        RateLimiter(),
    ),
)
```

### Closing the database pools on `terminate`

PormG closes every pool when the process exits. The boot above also closes them when the *server*
stops (a test that serves and terminates, or an app that re-serves in the same process), through
[`pormg_nitro_pools`](@ref Nitro.pormg_nitro_pools). It closes them after `terminate` has stopped
accepting and the requests still in flight have finished, not while they run, and in the reverse
of the order given. The next query reopens a closed pool.

The worker runtime stops first wherever the pools are listed: it drains in `terminate`'s
shutdown phase, before the server stops accepting, and the pools close only after that. They are
first in the list so that they also close after any other listed layer that releases something
when the server stops, because `terminate` runs those in the reverse of the list order. An app
that loads more keys names them all, and a key that is not loaded is an error when the
middleware is built, before `serve`. So build it after `load_many`, as `main` does:

```julia
PormG.Configuration.load_many(["db", "db_audit"]; root, env)
serve(app; middleware = (pormg_nitro_pools(keys = ["db", "db_audit"]), workers), …)
```

## The entry point `newapp` writes

`main.jl` is the program. `julia --project main.jl` runs it, and it is the file a JuliaC build
compiles into an executable. The same test pins it to this page:

<!-- newapp:main.jl -->
```julia
# The program: `julia --project main.jl` runs it, and a JuliaC build compiles it into an
# executable. In an executable an exception that escapes `@main` is printed field by field,
# secrets included, so a failed start-up is caught here and reported without its values.
using MyApp, Nitro

function (@main)(args::Vector{String})::Cint
    try
        # The folder that holds config/ and db/. Not `pkgdir`: in a JuliaC executable that is the
        # temporary copy of the project it was built from, gone by the time it runs.
        MyApp.main(; root = get(ENV, "APP_ROOT", pwd()))
    catch e
        e isa InterruptException && rethrow()
        # Not `@error "…" exception = e`: a trimmed image cannot show an arbitrary
        # exception, and an untrimmed one would print its values.
        println(Core.stderr, "start-up failed: ", Nitro.startup_failure_text(e))
        return Cint(1)
    end
    return Cint(0)
end
```
<!-- /newapp -->

`dev.jl` is the same program for development, with hot reload ([Development Hot Reload](hot_reload.md)):

<!-- newapp:dev.jl -->
```julia
# Development: `julia --project dev.jl` serves the app with hot reload. Edit a handler, and the
# next request runs the new code. `main` runs once, so a new route, new middleware or a changed
# struct needs a restart. Production runs main.jl, which never loads Revise.
if Base.find_package("Revise") === nothing
    println(stderr, "dev.jl needs Revise. Add it once to your global environment: " *
                    "julia -e 'using Pkg; Pkg.add(\"Revise\")'")
    exit(1)
end

using Revise      # before the app, so that Revise tracks the app's files
using MyApp

MyApp.main(; root = get(ENV, "APP_ROOT", pwd()), revise = :lazy)
```
<!-- /newapp -->

- `(@main)` is what Julia runs after the file is loaded, as a script or as an executable's entry.
  It returns the exit code.
- `root = get(ENV, "APP_ROOT", pwd())`: an executable cannot use `pkgdir`. JuliaC builds from a
  temporary copy of the project and deletes it afterwards, and `pkgdir` (like `@__DIR__`) still
  names that copy when the executable runs. So the program takes the folder that holds `config/` and `db/` from
  `APP_ROOT`, else from the working directory: start it from the app's directory, or set
  `APP_ROOT`.
- The `try` covers the whole life of the server, and the `catch` prints one line and exits with
  `1`. In a compiled executable an exception that escapes `main` is printed field by field, so a
  password or a key it holds would reach the log.
  [`Nitro.startup_failure_text`](@ref Nitro.Core.Errors.startup_failure_text) names the exception
  without its values. `serve` already does this for its own errors, but what `main` runs before it
  (`load_config`, `load_many`, `worker_startup`, `urlpatterns`) is outside `serve`. Never put a secret into the
  message of an `error(...)` or an `ArgumentError` you throw at start-up: those messages are
  printed verbatim. The *Compiling with juliac* section of [Deployment](deployment.md) has the
  details.

---

## Warming the first request

A Julia process compiles each code path the first time it runs, so without a precompile workload
the first requests to a new server pay for it. The `@compile_workload` block at the end of
`src/MyApp.jl` compiles those paths while the package precompiles, with three public helpers:

- `Nitro.precompile_routes` compiles every route's handler and middleware, and calls none of them.
- `Nitro.precompile_server` compiles the server for the options `main` serves with. It binds no port.
- `internalrequest` runs one request, `GET /health`, through the app.

First `GET /health` of a fresh process, for the app `newapp` writes (medians of three, Julia 1.13.5):

| Workload | `pormg = false` | with PormG, on SQLite |
|---|--:|--:|
| none | 414 ms | 428 ms |
| the routes only, no `precompile_server` | not measured | 203 ms |
| the generated one | 1.2 ms | 1.5 ms |

PormG's queries are compiled in a package of their own, which the app loads. This is
`MyAppPrecompile/src/MyAppPrecompile.jl` as `newapp` writes it:

<!-- newapp:MyAppPrecompile/src/MyAppPrecompile.jl -->
```julia
# Compiles once what a new process would otherwise compile at its first use: PormG's common queries, and the code
# that loading these packages together makes Julia discard.
#
# Load here every package that MyApp loads, and add each new one to both projects. A package loaded only
# by MyApp (DataFrames, a second driver) can undo this, and the first query then compiles for seconds.
# Editing MyApp does not compile this package again. Changing a dependency does.
module MyAppPrecompile

using PrecompileTools: @compile_workload, @recompile_invalidations

# Loading a package makes Julia discard compiled code of the ones before it. This compiles that code again.
@recompile_invalidations begin
    using Nitro, PormG, SQLite
end

if Base.JLOptions().incremental != 0    # not while a JuliaC executable is built
    @compile_workload begin
        PormG.precompile_workload(; adapter = :sqlite)
    end
end

end # module
```
<!-- /newapp -->

What to keep in mind as the app grows:

- **Add global middleware in `server_options`**, never in `main` alone. A server's code is compiled
  for its exact middleware, so a stack the workload did not see is compiled during the first request.
- **Whatever `server_options` and `Routes.urlpatterns` build is built while the package precompiles.**
  Neither may open a connection or read the environment. A middleware of your own connects in its
  `on_startup` hook.
- **The workload builds a config and never loads one**: the file and the variables may be absent while the
  package compiles. Give each setting that has no default a placeholder there, such as
  `AppSettings(mail_key = SecretString("x"^32))`. A setting that decides *which* middleware is used must be the
  same in both, or the workload compiles another server.
- **PormG's common queries are warmed in a package of their own**, `MyAppPrecompile/`, so that editing the app does
  not compile them again. **Add every package the app loads to it as well**: one that only the app loads, such as
  DataFrames or a second driver, can bring back a first query of many seconds. A
  query of an unusual shape, or one that reads rows into a type of yours, still compiles a little the
  first time it runs: [The first database query](@ref) says what to add for it.
- **Other `serve` options go in `server_options` too**, such as `access_log = false` or
  `security_headers`: some of them change what is compiled.
- **Add a request of your own** to warm a route that needs neither the database nor a worker, such as
  one with a `Json{T}` body: [Warming your own routes](@ref) shows how. [Warming your own server
  shape](@ref) has the rules in full.

A middleware that needs a secret reads it from the config. The compiled code depends on the types only, so the
placeholder gives the code the server runs. It has 32 bytes because `jwt_validator` refuses a shorter key:

```julia
# in src/Config.jl:
Base.@kwdef struct AppSettings
    jwt_secret::SecretString
end
# ... and in `load_config`: env_names = ("custom.jwt_secret" => "JWT_SECRET",)

# in src/MyApp.jl:
server_options(app, config, store) = (;
    settings = config.server,
    context = config,
    middleware = (
        pormg_nitro_pools(keys = ["db"]),
        worker_startup(app; settings = config.workers, queues = ["reports"], store),
        BearerAuth(jwt_validator(config.custom.jwt_secret)),      # `using Nitro.Auth`
    ),
)

# in the workload:
config = AppConfig(custom = AppSettings(jwt_secret = SecretString("x"^32)))
```

Routes that need a setting take the config the same way: `Routes.urlpatterns(config)`, called in both places.

## Middleware layers

Nitro supports middleware at three levels: **global** (via `serve()`), **group** (via the
`middleware=` keyword on `include_routes()`), and **route-level** (via the `middleware=` keyword
on `path()`).

Execution order is always:

```
global middleware → group middleware (outer group first) → route middleware → handler
```

Each list runs top-down, in the order written. The route is chosen between the global list and
the rest. A middleware that rewrites the method or the path
(`X-HTTP-Method-Override`, a legacy alias) therefore belongs in the global list, where the
rewritten request still gets its new route's guards. See
[Rewriting the method or the target](extension_points.md#Rewriting-the-method-or-the-target).

### Global middleware

```julia
serve(app; middleware=(SessionMiddleware(store=MemoryStore()), RateLimiter()))
```

### Route-level middleware

Apply middleware to individual routes by passing a `middleware=` vector to `path()`.

```julia
const routes = [
    # public — no extra middleware
    path("/api/products", ProductHandlers.list_products, method="GET"),

    # protected — requires authentication. Guards reach a route through `GuardMiddleware`;
    # they are not middleware themselves.
    path("/api/products", ProductHandlers.create_product,
         method="POST", middleware=[GuardMiddleware(login_required())]),

    path("/api/products/<int:id>", ProductHandlers.delete_product,
         method="DELETE",
         middleware=[GuardMiddleware(login_required(), role_required("admin"))]),
]
```

### Group middleware

`include_routes` can give a whole group of routes the same middleware
([#439](https://github.com/PingoLee/Nitro.jl/issues/439)). It runs on every route in the group,
ahead of each route's own list. The common use is an app that serves a browser UI and a
bearer-token API: sessions and CSRF belong on the browser routes only.

```julia
browser = include_routes("", [
    path("/login", AuthHandlers.login_form, method="GET"),
    path("/login", AuthHandlers.login, method="POST"),
    path("/account", AccountHandlers.show, method="GET",
         middleware=[GuardMiddleware(login_required())]),
]; middleware=[SessionMiddleware(store=store), CSRFMiddleware(csrf_secret)])

api = include_routes("/api", [
    path("/products", ProductHandlers.list_products, method="GET"),
    path("/products", ProductHandlers.create_product, method="POST"),
]; middleware=[BearerAuth(validator)])

urlpatterns(app, "", vcat(browser, api))
```

A `POST /login` meets `SessionMiddleware`, then `CSRFMiddleware`, then its handler. `GET /account`
meets the same two, then its own `GuardMiddleware`. A `POST /api/products` never meets the
session or the CSRF check.

Groups nest. An `include_routes` around another puts its own list first:

```julia
admin = include_routes("/admin", admin_routes; middleware=[GuardMiddleware(role_required("admin"))])
api   = include_routes("/api", vcat(public_routes, admin); middleware=[BearerAuth(validator)])
# GET /api/admin/users: BearerAuth → the admin guard → the route's own list → handler
```

Every route in a group shares the same middleware **instances**. One `SessionMiddleware` keeps
one store, and its prune janitor starts once when `serve()` starts. Do not list the same layer at
two levels, such as globally and in a group: the lifecycle is registered once, but the layer
itself runs once per list it appears in, on every request.

Group middleware runs only on a request that matched one of the group's routes. A request that
matches nothing (404), or matches a path but not its method (405), never reaches it. Keep layers
that must see every request, such as rate limiting, access logging or `ExtractIP`, in the global
list.

### Per-route middleware and global middleware

Global middleware — the `middleware=(...)` you pass to [`serve`](@ref) — runs on **every**
request, including requests that match no route (404) and requests whose path matches but
whose method does not (405).  A route cannot opt out of it.

Passing `middleware=[]` on a `path()` call means "this route adds no middleware of its own".
It does **not** bypass the global chain:

```julia
# Global middleware still runs here — `middleware=[]` only means "no *extra* middleware",
# which is the same as omitting the kwarg. Prefer omitting it.
path("/health", HealthHandlers.ping, method="GET")
```

If a health-check endpoint must respond even when a dependency the global middleware needs is
unavailable, make that middleware tolerate the failure — for example by skipping its work for
specific paths — rather than expecting the route to escape it.

---

## Internal requests

Use `internalrequest` to call one of your own endpoints from within another
handler — for example, to reuse validation logic or chain computations:

```julia
import ..app   # the handle src/MyApp.jl defines before it includes the handlers

function process_and_fetch(req::Request, id::Int)
    # call another endpoint inside the same server. `/api/products` sits behind the `api`
    # group's BearerAuth above, which still runs, so pass the caller's credentials along.
    inner = internalrequest(app, Request("GET", "/api/products/$id",
                                              ["Authorization" => Nitro.header(req, "Authorization", "")]))
    data  = JSON3.read(inner.body)
    # ... further processing
    return Res.json(data)
end
```

!!! warning "An internal request skips your global middleware"
    `internalrequest` runs only the middleware you pass to that call, not the global list given
    to `serve(app; middleware = …)`. Authentication, sessions, CSRF and rate limiting installed
    globally do not apply to it. Group and route middleware still run. Unless the request
    already carries a client IP, it is `127.0.0.1`.

    Build the target yourself, as above, from values you have already validated (`id` is an
    `Int` here). A handler that passes a client-supplied path to `internalrequest` lets that
    client reach every route guarded only by global middleware, as loopback.
---

## Testing a handler

A handler is a function of a request, so its unit test calls it with one. Build that request with
`Nitro.test_request(app, method, target; headers, body, context, user)`: it is the request the
app's pipeline would hand the handler, carrying the app's context and field cap, without running
the pipeline. No middleware, guard or session runs, and no route is matched, so a handler that
takes path parameters is called with them as arguments.

```julia
# test/runtests.jl
using Test, Nitro, MyApp

@testset "MathHandlers.multiply" begin
    req = Nitro.test_request(MyApp.app, "GET", "/api/math/multiply/3/4")
    resp = MyApp.MathHandlers.multiply(req, 3.0, 4.0)    # path parameters are arguments
    @test resp.status == 200
    @test Nitro.json(resp) == 12.0
end

# `AppConfig` stands for your app's typed config struct, the one `serve(context = …)` takes
# (see App Configuration).
@testset "a handler that reads the app's config and the user" begin
    req = Nitro.test_request(MyApp.app, "POST", "/api/products";
                             headers = ["Content-Type" => "application/json"],
                             body = """{"name":"widget","category":"tools"}""",
                             context = MyApp.AppConfig(custom = MyApp.AppSettings()),  # what getcontext(req, AppConfig) reads
                             user = Dict("sub" => "user-1"))          # what getuser(req) reads
    resp = MyApp.ProductHandlers.create_product(req)
    @test resp.status == 201
end
```

`context` replaces the app's context for that one request; leave it out and the handler reads the
app's own, as a served request would. On a request you built yourself, `setcontext!(req, ctx)`,
`setuser!(req, user)`, `setsession!(req, session)` and `setip!(req, ip)` set the same pieces one by
one. `setcontext!` changes that request only: the app and its other requests keep their context.

To test a route as a client reaches it, with its group and route middleware and its guards, run a
`Request` through `internalrequest(app, req)`, as in [Internal requests](@ref) above,
and check the response it returns. [Testing](testing.md) covers that, streamed responses, and a table
that checks who may call each route.

!!! note "Replacing a hand-built request scope"
    A test helper that assigned `req.state.scope = Nitro.Core.Constants.RequestScope(…)` to give a
    request a context reached into Nitro's internals, which change without an upgrade note. Replace
    it with `setcontext!(req, ctx)`, or build the request with `Nitro.test_request`.
