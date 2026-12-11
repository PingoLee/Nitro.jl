## `write_timeout` now bounds a write to a stalled client on Windows too

- **Version**: Unreleased
- **Nitro ref**: #1021 step 9 (the fix is #1021 step 2, #1024); `src/core/h1write.jl`
  (`_H1_WRITE_PIECE_BYTES`); `test/h1server_tests.jl`
- **Recorded**: 2026-12-11
- **Severity**: behavior change (a fix). No app code changes; recorded so a reader of the log knows
  the Windows caveat in `serve`'s docstring is gone.

### What changed

On Windows, `serve(write_timeout = …)` did not bound a write the client stopped reading, and
`serve`'s docstring said so: HTTP.jl's server wrote a body in one call, and Winsock accepts a stream
send of any size whole into the kernel while the socket holds less than `SO_SNDBUF` unsent bytes,
so the write returned at once and the deadline had nothing to end. A client that never read a large
response held its connection open past `write_timeout`.

`serve` now runs Nitro's own HTTP/1.1 server (#1021), which writes a body over 1 MiB in 1 MiB pieces
under the one write deadline of the response, so a write to a stalled client waits once the socket
buffer is full, and the deadline ends it. On `windows-latest`, at 1 and 2 threads, the test closes
such a connection at the deadline, mid-body. A streamed body (`Res.file` over its threshold, a
mounted file over `stream_threshold`, `Res.sse`, `Res.stream`) was already written in 64 KiB chunks
and is unchanged.

The meaning of `write_timeout` is unchanged on every OS: one deadline per in-memory response, one
per chunk of a streamed one.

### How to find the calls to migrate

No grep: no app code changes. A deployment on Windows that relied on a reverse proxy to bound slow
readers keeps working; the proxy is still the recommended front (see *Behind a Reverse Proxy* in the
docs).

### Migrate your app

```julia
# Nothing to change. The same call now bounds a stalled reader on Windows as on Linux:
serve(app; write_timeout = 30)
```
