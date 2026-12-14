## `serve(async = true)` returns Nitro's own server handle, not an `HTTP.Server`

- **Version**: Unreleased
- **Nitro ref**: #1021 step 9, #1038 (`public`, `src/Nitro.jl`); `src/core/h1server.jl` (`H1Server`),
  `src/context.jl` (`ServerHandle`),
  `src/methods.jl`
- **Recorded**: 2026-12-11
- **Severity**: breaking, only for an app that used the returned value as an `HTTP.Server`: its
  fields, `HTTP.forceclose`, or a method typed `::HTTP.Server`. `close`, `isopen`, `wait` and
  displaying it work as before.

### What changed

`serve(app; async = true)` returned the running `HTTP.Server`. `serve` now runs Nitro's own HTTP/1.1
server (#1021), and returns its handle, public as `Nitro.H1Server` (not exported: write it
qualified, as in a typed field `server::Nitro.H1Server`, #1038). The blocking form still returns
`nothing`.

What keeps working on the handle:
- **`close(server)`** stops accepting, closes idle connections and waits for active requests to
  finish, as `close(::HTTP.Server)` did (HTTP.jl 2.16's graceful close, ported). Prefer
  `terminate(app)`, which also runs the shutdown hooks and bounds the drain by `shutdown_timeout`.
- **`isopen(server)`**: `false` from the moment a shutdown begins.
- **`wait(server)`**: until the server stops accepting.
- **Display:** `show` prints only `H1Server(port = 8080, closing = false)`, never the pipeline and
  the secrets it captures, as Nitro's `show` for its `HTTP.Server` did.
- **`server.port`** is the port it bound, which is how a test that serves on port `0` reads the
  ephemeral port.

What does not: HTTP.jl's `Server` fields (`server.listener`, `server.handler`, `server.bound_address`,
`server.conns`, …), `HTTP.forceclose(server)` (use `terminate(app)`, which force-closes what is left
once `shutdown_timeout` passes), and dispatch on `::HTTP.Server`. `Nitro.Server`, an alias of
`HTTP.Server` that `Nitro.Core` exported (`Nitro` itself never did), is gone with it.

### How to find the calls to migrate

```bash
rg -n '(HTTP|Nitro|Core)\.(Server|forceclose)\b|\.(listener|bound_address|handler)\b' <app>/src <app>/test
rg -n 'serve\(.*async *= *true' <app>/src <app>/test
```

The second grep lists every place that holds a handle; only those that then touch it as an
`HTTP.Server` need a change.

### Migrate your app

```julia
# ✗ before
server = serve(app; port = 0, async = true)
port = Int(server.bound_address.port)     # an HTTP.Server field
HTTP.forceclose(server)

# ✓ after
server = serve(app; port = 0, async = true)
port = server.port
terminate(app)                            # drains, runs the shutdown hooks, force-closes past shutdown_timeout
```
