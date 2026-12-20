## `serve`, `precompile_server`: a keyword `serve` does not document is refused, and `invokelatest`, `queuesize` and `readtimeout` with it

- **Version**: Unreleased
- **Nitro ref**: #963 ; `src/core/lifecycle.jl` (`serve`, `preprocesskwargs`, `_LISTEN_KWARGS`,
  `_SERVE_OWN_KWARGS`, `_refuse_unforwarded`), `src/methods.jl` (`precompile_server`);
  `test/server_lifecycle_tests.jl`, `test/precompilation_test.jl`
- **Recorded**: 2026-12-02
- **Severity**: behavior change. A `serve` or `Nitro.precompile_server` call that passes a keyword
  outside the documented set now throws an `ArgumentError` at the call, before anything starts.

### What changed

`serve` used to hand every keyword it did not know to `HTTP.listen!`. So each HTTP.jl minor release
could widen what `serve` accepted, with no Nitro change: HTTP.jl 2.16 added `invokelatest`, and
`serve(app; invokelatest = true)` started to work, and changed how handlers are called.

Now `serve` forwards to its listener (HTTP.jl's `listen!` at this step, Nitro's own HTTP/1.1
server since #1021 in the same train) only the keywords its docstring documents as forwarded:

- `reuseaddr`;
- `read_header_timeout`, `read_timeout`, `idle_timeout`, `write_timeout`, and their `_ns`
  spellings (`read_header_timeout_ns`, …).

Any other keyword that is not one of `serve`'s own is an `ArgumentError`. The message names the
keyword and lists the forwarded ones. It is raised before the `App` is changed and before a port is
bound, so the fixed call serves normally. In particular:

- **`invokelatest`** is refused. `serve(revise = :lazy)` or `:eager` owns code that changes while
  the server runs, and a `juliac --trim` build reduces `invokelatest` to a plain call, so it would
  do nothing there.
- **`queuesize`** is refused. It was warned about and dropped; HTTP.jl v2 has no request queue.
- **`readtimeout`**, HTTP.jl's deprecated alias, is refused in favor of `read_timeout`.

`Nitro.precompile_server(app; …)` refuses the same keywords, so a workload and the server it warms
cannot accept different ones. Its other behavior is unchanged: `serve`'s own keywords that do not
shape the server's type (`host`, `port`, `secret_key`, …) are still accepted and ignored.

### How to find the calls to migrate

```bash
rg -n 'serve\(' -A8 <app>/src | rg -n 'invokelatest|queuesize|readtimeout'
```

Then check every `serve(` and `precompile_server(` call, including keywords splatted from a
`NamedTuple` (`serve(app; server_options()...)`), for any keyword `serve`'s docstring does not
list. Each one now throws at start-up, so a test that starts the server finds them too.

### Migrate your app

```julia
# ✗ before
serve(app; port = 8080, queuesize = 100, readtimeout = 30, invokelatest = true)

# ✓ after
serve(app; port = 8080, read_timeout = 30)           # queuesize: drop it
serve(app; port = 8080, read_timeout = 30, revise = :lazy)   # development only, with Revise loaded
```
