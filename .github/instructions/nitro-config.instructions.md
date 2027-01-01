---
description: Nitro.jl app configuration — no framework singleton, typed app config, bootstrap order, secrets
---

# Nitro.jl Configuration & Bootstrap

When designing configuration, bootstrapping applications, or proposing developer ergonomics for **Nitro.jl**, follow these rules:

## 1. Config ownership
- **Nitro ships the common blocks, the application owns the rest.** `Nitro.Settings{T}` holds Nitro's own blocks
  (`server`, `workers`) and the application's struct `T` under `custom`. A block belongs in Nitro only when Nitro uses it, it
  changes between dev and prod, and exactly one call reads it.
- **Settings are values, never switches.** A block in the file starts nothing. The code passes it to the call that uses it, and
  `serve` warns about a block that is set and not in use.
- **No global `Nitro.config` singleton**: Do not add a Genie-style mutable framework-wide config object.
- **Typed app config**: the application's settings are its own structs, in `custom` or in a struct that is all its own.

## 2. Bootstrap flow
- **Explicit startup only**: load config → resolve secrets/env → run initializers → build routes/middleware → `serve(context=...)`.
- **Use app context for shared config**: Inject through Nitro app context, not hidden globals.
- **No implicit auto-loading** that obscures startup order.

## 3. Separation of concerns
- **Framework config stays small**: host/port, cookies, middleware composition, request handling.
- **App config stays in the app**: auth, PormG, feature flags and business rules, in the application's struct.
- **Do not move app-specific config into Nitro `src/`**. `load_settings` is generic: it knows Nitro's blocks and no
  application's.

## 4. Environment strategy
- Environment **files** (`config/env/dev.jl`, etc.) are an **app** convention, not core Nitro.
  Environment **resolution** is core Nitro as of [#55](https://github.com/PingoLee/Nitro.jl/issues/55):
  `current_env()` ([`src/environment.jl`](../../src/environment.jl)) resolves and validates
  `NITRO_ENV` (then `GENIE_ENV`, then `"dev"`) against a closed set, and `NitroPormGExt`
  publishes it to `ENV["PORMG_ENV"]` as a default — **only when `NITRO_ENV`/`GENIE_ENV` is
  actually set** ([#331](https://github.com/PingoLee/Nitro.jl/issues/331)). The `"dev"` fallback
  is never published, because at the `PORMG_ENV` level it would outrank a `default_env:` someone
  wrote in `connection.yml`. Apps consume the name; they no longer derive it. `current_env()`
  **reports** and must never **gate** — see `src/errors.jl`.
- **Secrets must not be committed**; use env vars or non-committed local config.
- Allow env vars to override file-based app config for deployment.

## 5. PormG and external integrations
- PormG connection settings and model loading are **app-owned** or live in `ext/NitroPormGExt.jl`.
- Keep Nitro core database-agnostic; integration hooks stay generic.

## 6. Developer experience
- Document one recommended app bootstrap pattern in docs when touching tutorials.
- Config must be swappable in tests without mutating framework-global state.
- **Multiple Nitro apps in one process is supported — build on `App`, not the singleton
  ([#31](https://github.com/PingoLee/Nitro.jl/issues/31)).** `App` is the public application
  handle (`src/context.jl`): its own router, middleware, cookie config, lifecycle hooks and app
  context. `serve`, `terminate`, `internalrequest`, `urlpatterns`, `url`, `router`, `staticfiles`,
  `spafiles`, `dynamicfiles`, `configcookies`, `get_cookie`, `set_cookie!`, `getexternalurl`
  and `worker_startup` all take one as their first argument. `path` and `include_routes` do
  **not** — they build route definitions, and `urlpatterns(app, …)` is what binds them.

  ```julia
  app = App(mod = @__MODULE__)
  urlpatterns(app, "", Routes.urlpatterns(config))
  serve(app; port = 8080, context = config)
  ```

  **Pass `mod = @__MODULE__` at the call site.** It is what `serve(revise = :lazy|:eager)`
  tracks, and a `@__MODULE__` *default* would expand inside Nitro rather than in your module —
  which is why `App` does not have one.

  The process-wide `CONTEXT[]` singleton (`src/Nitro.jl`, `src/methods.jl`) still backs the
  argument-less forms and is the single-app convenience layer. Prefer an explicit `App` in new
  code and in tests: it is what lets two apps coexist, and it keeps a test off shared state that
  `resetstate()` would otherwise have to scrub. `instance()` is **gone** — it re-included the
  whole package from disk; `App` replaces it outright.
