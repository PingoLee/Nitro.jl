## Nitro no longer brings HTTP.jl: add it yourself if you use its client

- **Version**: Unreleased
- **Nitro ref**: #1049 step 6; `Project.toml` (`HTTP` moved from `[deps]` to `[extras]`),
  `test/no_http_in_runtime_tests.jl`, `test/reseau_internals_contract_tests.jl`
- **Recorded**: 2026-12-16
- **Severity**: breaking for an application that uses HTTP.jl without listing it in its own
  `Project.toml`. An application that only serves with Nitro does not change.

### What changed

HTTP.jl is not a dependency of Nitro any more. Nitro serves with its own HTTP/1.1 server (on
Reseau's sockets), its `Request`, `Response` and `Headers` are its own types (#1049 step 5b), and
the helpers it took from HTTP.jl are ported. HTTP.jl stays in Nitro's `[extras]` as a test
dependency only: the oracle its differential tests compare against, and their client.

So **installing Nitro no longer installs HTTP.jl**, and `using HTTP` (or `import HTTP`) in an
application that did not add HTTP.jl itself fails with `Package HTTP not found in current path`.
That is any application that calls HTTP.jl's client (`HTTP.get`, `HTTP.request`,
`HTTP.WebSockets.open`), parses with it, or still names one of its types.

### What does not change

- Serving: `serve`, the routes, the middleware, the responses and the wire.
- An application that never wrote `using HTTP`/`import HTTP`.

### Who this affects

An application or its tests that load HTTP.jl while `HTTP` is not in their own `Project.toml`
`[deps]` (or, for tests, `[extras]` and `[targets]`), because it came along with Nitro.

### How to find the calls to migrate

```bash
rg -n 'using HTTP|import HTTP' <app>/src <app>/test
grep -n '^HTTP = ' <app>/Project.toml
```

A hit in the first command with none in the second is the case to fix.

### Migrate your app

| Before | After |
|---|---|
| `HTTP.get(url)` in the app, `HTTP` not in its `[deps]` | `pkg> add HTTP` in the app's environment, and `import HTTP` beside `using Nitro` (#1060) |
| HTTP.jl's client used only in the app's tests | add `HTTP` to the app's `[extras]` and its `test` target |
| `req::HTTP.Request`, `HTTP.Response(…)`, `HTTP.header(…)` on Nitro's values | Nitro's own types and `Nitro.header` & co.: see the entry "Nitro's own `Request`, `Response` and `Headers` replace HTTP.jl's" (#1049 step 5b) |
