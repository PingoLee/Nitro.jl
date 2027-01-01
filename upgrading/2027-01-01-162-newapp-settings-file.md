## `Nitro.newapp` — the generated app reads `config/settings.toml`, and its `AppConfig` is a `Nitro.Settings`

- **Version**: Unreleased
- **Nitro ref**: #162 ; `src/newapp.jl`, `ext/NitroPormGExt.jl` (`_newapp_pormg`), `src/settings.jl`;
  `docs/src/tutorial/app_config.md`, `docs/src/tutorial/bigger_applications.md`
- **Recorded**: 2027-01-01
- **Severity**: behavior change (the generated app). Nitro's own API is unchanged, and an app that
  `newapp` wrote earlier keeps working as it is. Only an app that wants the new layout has edits to make.

### What changed

`newapp` used to write an `AppConfig` struct with `env`, `host` and `port`, and a `load_config(env)` that
read `HOST` and `PORT`. It now writes:

- `config/settings.toml`, with `[server]` set (host `127.0.0.1`, port `8000`, as before) and the other
  blocks commented out. It goes to git and holds no secret.
- `src/Config.jl` with the app's own struct, `AppSettings`, and `AppConfig = Nitro.Settings{AppSettings}`.
  `load_config(root)` reads the file and then the variables. `HOST` and `PORT` work as before.
- `main(; root = pkgdir(@__MODULE__), …)` with and without PormG, because both now read a file. `main.jl`
  and `dev.jl` pass `APP_ROOT`, else the working directory. So **an app without PormG must now be started
  from its own folder too, or with `APP_ROOT` set.**

`serve` prints what was set and from where, and warns about a block that is set and that nothing uses.

### How to find the calls to migrate

In an app `newapp` wrote before this change:

```
grep -rn 'struct AppConfig\|config\.host\|config\.port\|config\.env' src/
```

No hit means there is nothing to do. A hit is the old layout, which still works.

### Migrate your app

```julia
# ✗ before (src/Config.jl and src/MyApp.jl)
struct AppConfig
    env::String
    host::String
    port::Int
    mail_key::SecretString
end
config = load_config()
serve(app; host = config.host, port = config.port, context = config, …)
getcontext(req, AppConfig).mail_key

# ✓ after
Base.@kwdef struct AppSettings
    mail_key::SecretString
end
const AppConfig = Nitro.Settings{AppSettings}
load_config(root) = Nitro.load_settings(AppConfig, joinpath(root, "config", "settings.toml");
                                        env_names = ("custom.mail_key" => "MAIL_KEY",))
config = load_config(root)
serve(app; settings = config.server, context = config, …)
getcontext(req, AppConfig).custom.mail_key
```

Generate a throwaway app with `Nitro.newapp("MyApp")`, and copy its `config/settings.toml`,
`src/Config.jl` and `main` from it. `config.env` has no field of its own any more: call `current_env()`.
