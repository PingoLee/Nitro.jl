## `serve(handler = …)` is removed

- **Version**: Unreleased
- **Nitro ref**: #1021 step 9; `src/core/lifecycle.jl` (`_serve_with`, `_unforwarded_error`), `src/methods.jl`
- **Recorded**: 2026-12-11
- **Severity**: breaking, for an app that passed `handler` to `serve` or `precompile_server`. It is
  refused with an `ArgumentError` at the call, before anything starts.

### What changed

`serve` used to take a `handler` keyword: a function called once with the assembled pipeline that
returned an **HTTP.jl stream handler** (`stream -> …`), which then ran in place of Nitro's own
`stream_handler` on HTTP.jl's server. It was documented only as a constraint in `serve`'s docstring
(with a custom `handler`, `max_body_bytes`, `max_concurrent_requests`, `max_upgraded_connections`
and `handler_timeout` threw, because only Nitro's own stream handler enforced them). No docs page or
example used it.

`serve` now runs Nitro's own HTTP/1.1 server (#1021), which has no `HTTP.Stream` to hand a stream
handler, so there is nothing for `handler` to replace. Passing it throws:

```text
ArgumentError: `serve` no longer takes `handler` (#1021 step 9): Nitro serves through its own HTTP/1.1
loop, and an HTTP.jl stream handler cannot run on it. Use `middleware` to wrap requests, `Res.stream`
for a streamed body, and a `WEBSOCKET` route for a raw connection.
```

`Nitro.precompile_server(app; handler = …)` refuses it the same way, since it takes `serve`'s
keywords.

What an app loses is access to the raw `HTTP.Stream` around every request. What each use of it maps
to:
- **Wrapping every request** (timing, logging, a header): a global `middleware`, which sees the
  request and the response, or `AccessLog`.
- **Writing the response body as it goes:** `Res.stream(producer)` (#1021 step 6) or `Res.sse`.
- **Taking the socket over** for another protocol: a `WEBSOCKET` route.
- **Capturing the pipeline to serve it elsewhere** (a bench harness did this): there is no
  replacement; `serve` owns its server.

### How to find the calls to migrate

```bash
rg -n 'handler *=' <app>/src <app>/test | rg -v 'handler_timeout|error_handler'
```

### Migrate your app

```julia
# ✗ before: a stream handler around Nitro's pipeline, to time every request
timed(pipeline) = stream -> begin
    t = time()
    Nitro.Core.stream_handler(pipeline)(stream)
    @info "served" seconds = time() - t
end
serve(app; handler = timed)

# ✓ after: a middleware sees every request and its response
timed_mw(handle) = req -> begin
    t = time()
    resp = handle(req)
    @info "served" seconds = time() - t
    resp
end
serve(app; middleware = (timed_mw,))
```
