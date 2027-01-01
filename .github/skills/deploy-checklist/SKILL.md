---
name: deploy-checklist
description: >-
  Pre-production checklist for Nitro.jl apps: env/secrets, Project.toml deps,
  extensions, nginx SPA proxy, tests, and optional formatting. Use before deploy
  or when the user asks to prepare for production.
---

# Production Deploy Checklist

Run this as a **read-only audit** first; implement fixes only when the user asks or blocking issues are found.

Applies to **applications built on Nitro.jl**. For changes to the Nitro package itself, focus on steps 2, 4, and 6 (deps, CI, tests).

Read `nitro-config.instructions.md` for config ownership rules before recommending structure changes.

## 1. Environment and secrets

- [ ] Production config does not rely on committed secrets.
- [ ] `config/settings.toml` is deployed with the app and holds no secret, and the start-up summary names the expected environment and no unused block.
- [ ] Session/crypto secrets (`SECRET_KEY`, cookie keys, JWT secrets) come from environment or a non-committed local file.
- [ ] Error handling is production-safe. Nitro **never** sends stack traces to clients:
      a handler that throws returns a generic `{"message": "500: Internal Server Error"}`
      (via `catch_errors=true`, the default). The `serve(...; show_errors=true)` kwarg
      (default `true`) gates only **server-side** error logging, *not* the client response.
      Keep it `true` in production so failures are recorded in your logs — setting
      `show_errors=false` does not harden the response (it is already generic); it only
      silences your own error logs.
- [ ] **A `juliac` executable's `@main` catches what escapes and prints only
      `Nitro.startup_failure_text(e)` on `Core.stderr`**, trimmed or not. An uncaught exception
      in an executable is printed field by field, secrets included. `serve` sanitizes its own
      errors there, but not the app's start-up code before it. The line keeps an
      `ErrorException`/`ArgumentError` message verbatim, so no secret is interpolated into one.
      The recipe is in the deployment guide, under *Compiling with juliac*; an app from
      `Nitro.newapp` already has it, as `main.jl`.
- [ ] **The process ignores `SIGPIPE`.** `julia` and a `juliac --output-exe` executable already
      do. Under `--handle-signals=no`, an embedding host, or `juliac --output-lib` (JuliaC's
      default there is `handle-signals=no`), the host ignores it at start-up, or a client that
      resets mid-response kills the process (exit 141). The recipe is in the deployment guide,
      under *SIGPIPE must be ignored*.
- [ ] **A JuliaC executable finds `db/` from `APP_ROOT`** (or is started in the folder that
      holds it): the generated `main.jl` passes `root = get(ENV, "APP_ROOT", pwd())`, because
      in an executable `pkgdir` names the temporary build copy, which is gone. Set it in the
      unit file / Dockerfile, and confirm the image does not carry `db/connection.yml`: the
      models are included in the module body and loaded only in `main()`.
- [ ] **If you ship a JuliaC `--trim=no` bundle: it was built with `--bundle` for the server's
      CPU target, inside a memory-limited scope, and `grep -a -r -l -F` for each secret on the
      bundle prints nothing.** Set `JULIA_CPU_TARGET` (`x86-64-v3` or `native`), never JuliaC's
      default list on a 16 GB box, and never `--verbose`; the unbundled form needs the build
      machine's Julia at the same path. The recipe is in the deployment guide, under
      *Deploying an untrimmed executable*.
- [ ] **`NITRO_ENV` is set on the target box**, to one of `dev` / `prod` / `test`. Unset
      resolves to `dev`, and `serve()` *rejects* anything outside that set, a
      `staging` value included. Confirm it from the unit file /
      Dockerfile / compose, not from a shell you happen to be in.
- [ ] If the app uses PormG: the environment it connects with is the one you expect.
      Every `PormG.Configuration.load*` and `register_connection` call names one — the
      generated boot passes `env = something(sync_pormg_env!(), current_env())`, a set
      `PORMG_ENV`, else `NITRO_ENV`, else `"dev"` — because outside a REPL PormG refuses a
      call with no `env=` and no `PORMG_ENV`, and with `env=` given `default_env:` in
      `connection.yml` is not read. So `connection.yml` has a block for the target's
      environment (`prod:` for `NITRO_ENV=prod`). The banner's `Environment:` line is the
      environment PormG loaded only when the box sets no `PORMG_ENV` of its own: check the
      unit file / Dockerfile / compose for one.
- [ ] No security control is keyed off `current_env()`. Cookie `Secure`, CSRF, and auth
      must fail closed on their own switch, not on the environment name (which is the
      value most likely to be missing). See `docs/src/tutorial/environment.md`.
- [ ] Worker and DB connection strings use the correct env for the target (`nitro-config.instructions.md`).

Report missing env vars by name; do not invent secret values.

## 2. Dependencies and extensions

- [ ] `Project.toml` `[deps]` has no test-only packages required at runtime.
- [ ] `[extensions]` and `[weakdeps]` correctly wire `NitroPormGExt` (or other weak deps) when the app uses them.
- [ ] `[compat]` bounds are sensible for production pins.

## 3. Nitro runtime pipeline

- [ ] Routes registered with `urlpatterns(app, prefix, routes)` **before** `serve(app; …)`; the app
      is `serve`'s only positional argument, everything else (`middleware=[...]`) is a keyword.
      Pipeline order: global middleware → defaults → router (`nitro-core.instructions.md`).
- [ ] `SessionMiddleware` / `CSRFMiddleware` present for stateful cookie apps.
- [ ] `spafiles` or static config matches how the frontend is served in production.
- [ ] Access logging is privacy-safe. `serve(...; access_log=true)` (default on) logs the
      request **path only** — query strings are redacted so reset tokens, API keys, and
      OAuth `code`/`state` carried in URLs never reach the logs. Enable
      `serve(...; access_log_query=true)` only when you are certain no secrets travel in
      query strings.
- [ ] A server exposed directly, with no buffering proxy in front, sets `read_timeout` and
      `write_timeout` together with `max_concurrent_requests`: without the timeouts a few slow
      clients hold every slot.
- [ ] Worker `worker_startup(app; store=..., recover_zombies=...)` configured if background queues are used, with every task call App-first (`submit_task(app, …)`) — an `App` with no runtime installed is a 503 (`workers.instructions.md`).
- [ ] **Process sizing is set on the unit, not left to defaults.** The start command passes
      `--threads` (a bare `julia` serves on **one** thread), and the GC has a target: a
      `--heap-size-hint` / `JULIA_HEAP_SIZE_HINT`, or a cgroup limit (`MemoryMax=`, container
      memory limit), which Julia reads automatically. With neither, the GC has no memory-derived
      ceiling at all. The hint must sit above peak live data **plus 250 MiB** (an undersized hint
      thrashes rather than crashing) and below any `MemoryMax=`. Neither turns an OOM kill into a
      Julia backtrace. See `docs/src/tutorial/deployment.md`.
- [ ] **The stop has a deadline.** A Julia process can, rarely, hang on `SIGTERM`, so the unit sets a short
      stop timeout that ends in `SIGKILL`: `TimeoutStopSec=15` (systemd waits 90 s by default),
      `stop_grace_period`, `--stop-timeout` or `terminationGracePeriodSeconds`. For a consumer it is
      above its `drain_timeout` by 15 s. The recipe is in the deployment guide, under *A deadline for the
      stop*.
- [ ] **The memory limit clears the process floor.** A Nitro `serve()` sits at 450–500 MiB RSS
      before it holds any request data, and PormG adds roughly 175 MiB more (Julia 1.12; the
      measured table, and `bench/socket/rss.sh` to reproduce it, are in
      `docs/src/tutorial/deployment.md`). The floor is flat under load and does not scale with
      `--threads`, so a 512 MiB container is too small for any Nitro app; size from the floor plus
      the app's own data, not from a laptop's idle reading.
- [ ] **The cold start is planned.** The first request to each route compiles code the
      precompile workload cannot reach. Either warm the new process (request its key routes
      before the proxy or readiness probe sends it traffic) or ship a PackageCompiler sysimage.

## 4. Reverse proxy (when requested)

If the user uses nginx (or similar) in front of Nitro:

- [ ] `proxy_pass` to the Nitro listen address (e.g. `http://127.0.0.1:8080`).
- [ ] **SPA history fallback through a named location**, so a file-shaped miss is a `404` and not
      the app shell: `location / { try_files $uri @spa; }` with `location @spa` returning `404`
      when the last segment has an extension and rewriting to `/index.html` otherwise. A bare
      `try_files $uri /index.html` answers `/wp-login.php` with `200` and the shell, which a
      scanner records as a hit. The two shorter regex forms are wrong: a top-level
      `location ~ \.[^/]+$` captures `/api/report.csv` and `/assets/*`, and the same regex nested
      in `location /` wins over `location ~ /\.` and serves `/.env`.
- [ ] WebSocket upgrade headers if the app uses Nitro websockets.

**Hostile traffic.** One line each; the reasoning is in the tutorial's *Hostile and scanner
traffic* section (`docs/src/tutorial/reverse_proxy.md`), not here:

- [ ] `limit_req` at the **server** level (zone and `limit_req_status 429` at http level). A
      location with its own `limit_req` inherits none from above, so it repeats the line.
- [ ] Catch-all `default_server` blocks on 80 (`return 444`) and 443 (`ssl_reject_handshake on`),
      so the bare-IP and unknown-`Host` scans never reach the app. On Debian/Ubuntu, disable the
      stock `sites-enabled/default` or strip its `default_server`, or `nginx -t` refuses the config.
- [ ] `server_tokens off`.
- [ ] No `error_page` hands a Nitro response to a location that proxies it to Nitro again — one
      request, two handler runs.
- [ ] Ban with fail2ban or CrowdSec reading the proxy's **access** log, not in the app. The stock
      `nginx-botsearch` jail reads the error log, where `try_files … =404` and `return 404` write
      nothing; point its `logpath` at the access log.
- [ ] HSTS from the proxy **or** `serve(app; security_headers = SecurityHeaders(hsts = …))`, never
      both. At the proxy use `add_header … always`, and repeat it in every location that has an
      `add_header` of its own.
- [ ] **Client IP / rate limiting behind a proxy.** `ExtractIP` and `RateLimiter`
      ignore every forwarding header by **default** — they cannot be trusted from
      arbitrary clients. Behind a reverse proxy this means every client collapses onto
      the proxy's socket IP and shares one rate-limit bucket. Restore per-client limits
      by declaring **both** the trust boundary and the one header your proxy writes:
      `RateLimiter(...; forwarded_header=:x_forwarded_for, trusted_proxies=[ip"127.0.0.1"])` (`ip"…"` needs `using Sockets`).
      Setting either alone is an `ArgumentError` at startup, by design. Only the header
      you name is read, so a proxy that forgets to strip `CF-Connecting-IP` cannot be
      used to bypass an `X-Forwarded-For` setup.
- [ ] **The proxy must _set_ that header, not pass it through.** `X-Real-IP`,
      `CF-Connecting-IP` and `True-Client-IP` are single-valued and believed as written
      (nginx: `proxy_set_header X-Real-IP $remote_addr`). `X-Forwarded-For` is a chain
      and is walked right-to-left with trusted hops peeled, so client-prepended entries
      are never reached. Strip the headers you don't use anyway — Nitro does not need
      it, but log tooling generally does.
- [ ] **Dynamic proxy addresses → CIDR.** `trusted_proxies` accepts ranges
      (`"10.244.0.0/16"`, `"2400:cb00::/32"`) mixed freely with `IPAddr` values, for k8s
      ingress pods or published CDN prefixes. A catch-all (`"0.0.0.0/0"`) is rejected.
- [ ] **Audit both addresses.** `getip(req)` is the resolved client; `getpeerip(req)` is
      the socket peer, which no header can forge. Log both to tell a proxied request
      from a direct one after an incident.
- [ ] The socket peer IP is resolved for **both** plain HTTP and direct-TLS listeners;
      if a Nitro/HTTP upgrade ever breaks that resolution it logs a loud, rate-limited
      error and records the peer as `0.0.0.0`. That fails closed — the unspecified
      address is never a trusted proxy, so no forwarded header is believed — but every
      affected request then shares one rate-limit bucket and one audit-log address, so
      watch for it.

Provide a minimal config snippet only when asked; do not overwrite existing infra files without confirmation.

## 5. Tests

```bash
julia --project -e 'using Pkg; Pkg.test()'
```

- [ ] Full suite passes on the branch intended for deploy.
- [ ] Worker/auth tests run if those subsystems are enabled in production.

## 6. Code quality (optional)

If `JuliaFormatter` is in the project environment:

```bash
julia --project -e 'using JuliaFormatter; format("src"); format("test")'
```

Skip if the formatter is not a dependency — do not add it solely for deploy.

## Output format

1. **Blocking** — must fix before deploy (secrets in repo, failing tests, missing CSRF for cookie mutations).
2. **Advisory** — should fix soon (compat gaps, missing health checks).
3. **OK** — items verified.

Offer to apply fixes inline when blocking items exist.
