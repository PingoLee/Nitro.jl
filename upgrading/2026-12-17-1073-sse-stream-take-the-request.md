## `Res.sse` and `Res.stream` take the request

- **Version**: Unreleased
- **Nitro ref**: #1073; `src/response.jl` (`sse`, `stream`, `pause`), `src/messages.jl`
  (`ByteStream`); `test/sse_tests.jl`, `test/streaming_tests.jl`
- **Recorded**: 2026-12-17
- **Severity**: breaking. `Res.sse()`, `Res.sse(producer)`, `Res.stream()` and
  `Res.stream(producer)` throw a `MethodError`.

### What changed

The four builders take the request being answered:

- `Res.sse(req; status, headers, max_len)` and `Res.sse(producer, req; …)`;
- `Res.stream(req; status, headers, max_len)` and `Res.stream(producer, req; …)`.

With a `do` block the producer is the first argument, so the call reads `Res.sse(req) do events`.

The stream keeps the shutdown signal of the server run serving `req`, and `Res.pause(events, s)`
reads it from there, so `terminate` still wakes a paced producer at once (#815). The producer used
to find that signal through a task-local binding, `REQUEST_SCOPE`, which its task inherited from the
handler's. #1073 removed the binding, because entering it with `@with` cost five allocations on
every request, and put what it carried on the request. The producer now finds its run through what
it was handed, as a Go goroutine reaches its request's context only through `r.Context()`.

**A spawned task inherits nothing from the handler any more.** Not the run's shutdown signal, not
the serving app, not the `serve(max_fields = …)` field cap. It gets them from the request it is
handed (`cancel_token(req)`, `getjson(req)`, `get_cookie(req, …)`) or from the stream
(`Res.pause`). A parser called with text and no request, such as `json_bind(T, text)`, uses
`DEFAULT_MAX_FIELDS` (1000), whatever the app's cap.

### What does not change

- The responses: headers, framing, `max_len`, and how a producer that returns, throws or loses its
  client ends the stream.
- `Res.pause`'s contract. A stream built from a request no pipeline has run (one a test made) holds
  no run's signal, and `pause` is then a `sleep` that also checks `isopen`, as outside a request
  before.

### Who this affects

Every handler that returns `Res.sse(…)` or `Res.stream(…)`, and tests that build either.

### How to find the calls to migrate

```bash
rg -n 'Res\.(sse|stream)\(' <app>/src <app>/test
```

Every hit whose argument list does not start with the request (or a producer, then the request)
is the case to fix.

### Migrate your app

| Before | After |
|---|---|
| `Res.sse() do events … end` | `Res.sse(req) do events … end` |
| `Res.sse(; status = 201) do events … end` | `Res.sse(req; status = 201) do events … end` |
| `Res.sse(producer)` | `Res.sse(producer, req)` |
| `response = Res.sse()` | `response = Res.sse(req)` |
| `Res.stream(; headers = h) do body … end` | `Res.stream(req; headers = h) do body … end` |
| `Res.stream(producer)` | `Res.stream(producer, req)` |

A test that builds a stream with no request in reach passes one it makes:
`Res.sse(Request("GET", "/events"))`.
