# Application Config Example

Nitro reads your settings and does not own them. `Nitro.load_settings` fills one typed value from a file and the environment:
Nitro's common blocks, and a struct of yours under `custom`. You pass it on yourself, block by block, to the calls that use it.

Three rules follow from that:

- **Settings are values, never switches.** A block in the file starts nothing. Workers run because your code calls
  `worker_startup`. Routes, permissions and the order of the middleware stay in code.
- **There is no global configuration.** The value lives in the `App`'s context, and a handler reads it there.
- **Nothing happens when a module loads.** Call `load_settings` in `main`, never in a module body, which runs only
  while the package precompiles.

## The Shape

```julia
# src/Config.jl
module Config

using Nitro: Nitro, SecretString

export AppConfig, load_config

Base.@kwdef struct ShopSettings
    page_size::Int = 50
    mail_key::SecretString                 # no default: required
end

const AppConfig = Nitro.Settings{ShopSettings}

load_config(root) = Nitro.load_settings(AppConfig, joinpath(root, "config", "settings.toml");
                                        env_names = ("custom.mail_key" => "MAIL_KEY",))

end
```

```toml
# config/settings.toml: values that change between machines. Secrets come from the environment.
[server]
host = "127.0.0.1"
port = 8000

[workers]
cleanup_retain_days = 30

[custom]                       # the fields of ShopSettings
page_size = 50

[prod.server]                  # only in prod; the rest of [server] still applies
port = 8080
```

```julia
# src/MyApp.jl
function main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)
    config = load_config(root)
    urlpatterns(app, "", Routes.urlpatterns())
    serve(app; settings = config.server, context = config,
          middleware = (worker_startup(app; settings = config.workers, queues = ["reports"]),), kwargs...)
end
```

`config.server.port` and `config.custom.page_size` have known types. Pass the folder in, as `root` does here: in a
compiled executable `pkgdir` names a folder that is gone.

## The Blocks

| Block | Fields | The call that reads it |
|---|---|---|
| `[server]`, a [`Nitro.ServerSettings`](@ref Nitro.Core.SettingsLoader.ServerSettings) | `host`, `port` | `serve(app; settings = config.server)` |
| `[workers]`, a [`Nitro.WorkerSettings`](@ref Nitro.Core.SettingsLoader.WorkerSettings) | `cleanup_interval_hours`, `cleanup_retain_days`, `zombie_min_age_hours` | `worker_startup(app; settings = config.workers)` |
| `[custom]` | your struct's | your code |

A block you leave out keeps the defaults of its call. **A keyword given at the call wins over the block**, also when it
equals the default: `serve(app; settings = config.server, port = 0)` in a test takes a free port.

Worker queues are not in the file. Handlers submit to a queue by its name, so a file that dropped one would break a route.
Databases stay in `db/connection.yml`. Trusted proxies and CORS origins belong to the middleware that reads them, so until
Nitro has a block for them, put them in `custom`.

If you want a layout of your own, `load_settings(MySettings, …)` takes any struct with a keyword constructor, Nitro's
blocks among its fields or not. Such a value has no built-in `HOST` and `PORT`, and `serve` prints no summary for it.

## Where A Value Comes From

Each layer wins over the one before it:

1. **The defaults** in the structs.
2. **The file.**
3. **The file's tables for the environment**: in prod, `[prod.server]` is merged over `[server]`, key by key. The
   environment is [`current_env()`](environment.md), and only `dev`, `test` and `prod` can have tables. A file needs none.
4. **Variables.** `HOST` and `PORT` are built in. Name the others in `env_names`, as `"path.to.field" => "VARIABLE"`.
   There is no prefix rule: the list is the whole answer to "which variables does this application read?". A path may name
   one key of a `Dict` field: `"custom.api_keys.partner" => "PARTNER_KEY"`.

A table changes only the fields it sets. With `server = Nitro.ServerSettings(port = 8010)` as a default in a struct of your
own, a file that sets only `server.host` keeps 8010.

Another format works too, because `load_settings` takes any dictionary:
`load_settings(AppConfig, YAML.load_file(path); …)`.

### Types

- **The file keeps TOML's types.** `port = "8080"` is an error. An integer is accepted for a `Float64` field.
- **A variable is text, and is parsed**: an integer, a float, `true`/`false`/`1`/`0`, a string, a secret, a date, or a list
  separated by commas.
- **A variable that is set and empty counts as set.** An empty `SecretString` is refused.
- Fields can be nested structs, a `Vector` of any of these, a `Dict{String, …}`, or a `Union` of one of them with
  `Nothing`. Declare every struct with `Base.@kwdef`.

## When Something Is Wrong

Every problem is reported at once, by path, and never with a value:

```
ArgumentError: settings (config/settings.toml, prod): 3 problems
  - `server.prot` is not a setting. Did you mean `server.port`?
  - `custom.page_size` must be an integer, and the file has a string
  - `custom.mail_key` is required, and nothing sets it
```

The tables of the other environments are checked too, so a mistake in `[prod.server]` shows on your machine.

Put your own checks in [`Nitro.validate`](@ref validate), the hook the extractors use. It runs on every struct of the
final value:

```julia
Nitro.validate(s::ShopSettings) = 1 <= s.page_size <= 500
```

## What Is Set, And What Is Used

With a `Nitro.Settings` as its `context`, `serve` prints what was set and from where. Names only, never a value:

```
Settings: config/settings.toml [prod]
  server     host, port (from PORT)                      in use
  workers    cleanup_retain_days                         not in use
  custom     page_size, mail_key (from MAIL_KEY)
  databases  db
```

A block can be set in the file and not passed to its call. The application would then run on other values than the file
says, so `serve` warns before it listens:

```
[workers] is set (cleanup_retain_days) in config/settings.toml and not in use: call worker_startup(app; settings = config.workers, …)
```

The warning never stops the server. `show_banner = false` silences the summary and not the warning.

## Secrets

Every secret is a [`SecretString`](secrets.md#Keeping-Secrets-Out-of-Logs-and-REPL-Output) with **no default**, so a
missing one stops the start-up. [Managing Secrets](secrets.md) is the canonical page for *why*.

The settings file goes to git, so keep secrets out of it and name a variable in `env_names`. A secret found in the file
is accepted, and the summary says that it came from there.

!!! danger "Never commit a fallback for a secret"
    `mail_key::SecretString = SecretString("dev-secret")` looks convenient and is the single most common way
    a known key reaches production: the variable is simply absent on one box and nothing reports
    it. [Managing Secrets](secrets.md) states the rule — for local development put a
    non-checked-in value in `.env`, never a literal in the source.

    This applies to CI too. A suite that needs the app to boot sets the variables in its own
    environment; it does not get them from a default baked into the config module.

!!! warning "Do not gate security on the environment name"
    `current_env()` selects *which table to load*. It must not decide whether a security
    control is on. Declare the field in its secure state, `session_secure::Bool = true`, and let a file or a
    variable relax it explicitly, rather than testing `current_env() == "prod"`. An
    environment variable that is missing on a production box is the normal failure, and a
    control keyed off it fails open. See
    [What this is *not* for](environment.md#What-this-is-*not*-for).

### Reading A Secret Back Out

`SecretString` is deliberately **not** an `AbstractString`, so it cannot flow into a string
operation or a log line unnoticed. What takes a key takes one directly: `serve(app; secret_key = …)`,
`configcookies`, `CSRFMiddleware`, `CookieAuthMiddleware`, `JWTKeyset`, `encode_jwt` and `jwt_validator`. For
anything else, unwrap with `reveal` at the call itself rather than storing a revealed copy in the config.

Because `reveal` is the only unwrap point, `grep -rn "reveal("` over the app audits every place the
raw secret is touched. The masking rules, and what they do and do not cover, are in
[Managing Secrets](secrets.md#Keeping-Secrets-Out-of-Logs-and-REPL-Output).

## Reading The Config In A Handler

Declare a `Context` parameter. The type is written down, so the handler's body infers concretely:

```julia
function health(req::Request, ctx::Context{AppConfig})
    return Res.json((; page_size = ctx.payload.custom.page_size))
end
```

When you only have the request, inside middleware or in a helper called from several handlers, use the
**typed** accessor:

```julia
cfg = getcontext(req, AppConfig)   # ::AppConfig — do this on the request path
cfg.custom.page_size
```

not the untyped one:

```julia
cfg = getcontext(req)              # ::Any — every field access dispatches dynamically
```

Nitro stores the context payload in a `Ref{Any}` because `serve(context = ...)` can
reassign it after routes are registered, so its type is not known when a route is
built. The `::T` in `getcontext(req, T)` is a function barrier that recovers the type
for everything downstream of it. On a hot path that difference is one dynamic
`getfield` per access, per request.

## In A Test Or A Precompile Workload

Build the value in code. It needs no file and no variable, and has the same type:

```julia
config = Nitro.Settings(custom = ShopSettings(mail_key = SecretString("test")))
```

## The First Load

The code that fills your structs is compiled for them, the first time `load_settings` runs. That takes from a tenth of a
second to a few seconds, and grows with the number of fields. One line after `load_config` moves it to the precompilation
of your package:

```julia
load_config(root::AbstractString) = Nitro.load_settings(AppConfig, joinpath(root, "config", "settings.toml");
                                                        env_names = ("custom.mail_key" => "MAIL_KEY",))
precompile(load_config, (String,))
```

It compiles the call and does not run it, so the file and the variables may be absent while the package compiles.
[`Nitro.newapp`](@ref) writes the line for you.

`load_settings` also runs in an executable built with `juliac --trim`. Give it a path there, not a dictionary.

## Limits

- **A default computed from another field keeps its old value.** With `root::String = "/srv"` and
  `logs::String = root * "/logs"` in a nested struct, a file that sets only `root` leaves `logs` at `/srv/logs`.
- **A default's expression and an inner constructor can run more than once**, so neither should have side effects.
- **An inner constructor that validates can see a value the file's nested tables are not applied to yet.** Put a check that
  involves a nested struct in `Nitro.validate`, which sees only the final value.

## Recommended Bootstrap Order

1. `load_config(root)`, which stops the start-up with every problem listed.
2. Initialize external packages such as `PormG`.
3. Build routes, middleware and worker hooks from the config.
4. `serve(app; settings = config.server, context = config)`.

## From A Genie App

- `config/env/*.jl` values -> tables of `config/settings.toml`, `[prod.…]` where they differ.
- `config/secrets.yml` -> variables named in `env_names`.
- `db/connection.yml` -> stays as it is; PormG reads it.
- Your own settings -> the struct in `custom`.
