# The stage 2 spike: a minimal HTTP/1.1 server on Reseau (#1017)

`SpikeServer.jl` is the measurement #967 asked for before stage 2 of #964: a minimal HTTP/1.1
server on Reseau, serving the pipeline Nitro's `serve` builds, measured against HTTP.jl's server on
the same app. **It is not an implementation and is not meant to merge.** Nothing here is written to
last, nothing in `src/` changes, and it binds `127.0.0.1` only. It has no hardening of any kind.

## How it plugs in

`serve(app; handler = h)` calls `h(pipeline)` once with the pipeline it built
(`_serve_listener`, `src/core/lifecycle.jl`). `SpikeServer.capture(port)` is such an `h`. It starts
the spike's listener on `127.0.0.1:port` with that pipeline, and returns a stream handler for
HTTP.jl's own listener that answers `503`. Pass `port = 0` to `serve`, so that listener binds an
ephemeral port nobody uses. Everything `serve` does still happens: the lifecycle, the startup
hooks, the middleware, the App's configuration.

```julia
include("bench/spike_server/SpikeServer.jl")
serve(app; host = "127.0.0.1", port = 0, async = true, handler = SpikeServer.capture(8080))
# serve(read_header_timeout = 0, idle_timeout = 0)'s counterpart:
serve(app; port = 0, handler = SpikeServer.capture(8080; timeouts = false))
```

The entries that use it:

| Entry | What it serves | Run |
|---|---|---|
| `bench/socket/server.jl`, `MODE=spike` / `MODE=spike_notimeouts` | the socket bench's routes (`/plaintext`, …), as `MODE=nitro` / `nitro_notimeouts` | `bench/socket/run.sh "nitro spike"` |
| `bench/juliac/realapp/main_spike.jl` | the #744 realapp, unchanged | `JIT_ENTRY=main_spike.jl bench/juliac/realapp/measure.sh check jit` |
| `bench/juliac/app_spike.jl` | the minimal juliac app | `ENTRY=app_spike bench/juliac/build.sh unsafe-warn` |

## What it does

- **Listener and connections from Reseau** (`HTTP.TCP`, which is `Reseau.TCP`): `TCP.listen` on
  the loopback address, `TCP.accept`, and `readbytes!`/`write` on the connection.
- **The thread layout HTTP.jl's server has:** the accept task and one task per connection on the
  `:interactive` pool, and each request's pipeline on a `Threads.@spawn` task of its own, as
  Nitro's `parallel_stream_handler` runs it. The response is written on that request task, as
  Nitro's `_send_response!` writes it (#453).
- **One connection loop:**
  1. read a request head into a reused 16 KiB buffer, which grows up to the 1 MiB head limit;
  2. read a body framed by `Content-Length`. The body buffer grows with the bytes received, never
     with the client's claim;
  3. build the request with Nitro's `_transport_request` (#921), so the pipeline receives the
     `EmptyRequest`/`BytesRequest` HTTP.jl's path builds, and set its IP from the socket's peer;
  4. run the pipeline, and write the response;
  5. keep the connection alive unless the request or the response closes it.
- **The checks HTTP.jl makes on a head,** by calling HTTP.jl's own pure field checks:
  `_parse_request_line`, `_valid_header_field_name`, `_normalize_header_field_value`,
  `canonical_header_key`, `_fold_received_fields!`, `_parse_content_length` and
  `_validate_request_host!`. It also applies the same limits: a 64 KiB line, a 1 MiB head and
  Nitro's 64 MiB body. What the spike owns is the buffer, the line scan, the loop and the write.
- **The write is non-consuming** (nitro-core §4): the head is built into a buffer reused per
  connection, and the body is the `String`, the vector or `BytesBody.data` as it is. A body of
  4 KiB or less goes out in the same write as the head, as HTTP.jl coalesces it. Nothing is
  written to the response the pipeline returned, so it needs no `_handoff_copy`.
- **HTTP.jl's deadline calls, in HTTP.jl's order**, with `serve`'s defaults (#947):
  1. the header deadline (15 s) at the top of the loop;
  2. the body deadline cleared after the head (`read_timeout` is 0);
  3. both deadlines cleared after the response;
  4. the idle deadline (120 s) before the next read.

  `timeouts = false` makes none of them.

## What it leaves out

Each of these exists on the HTTP.jl side.

| Left out | What the spike does instead | Costs the HTTP.jl side time per request? |
|---|---|---|
| Chunked request bodies | `411` and close | no (only when used) |
| `Expect` (`100-continue` included) | `417` and close | no |
| More than one request in flight on a connection | requests are read one after another; bytes already buffered are the next request | no |
| TLS, HTTP/2 (h2c is off in Nitro anyway), WebSockets, SSE, streamed file bodies | a streaming response body is answered `500` | no |
| The disconnect probe behind `cancel_reason(req)` (#466) | none: `req.context[:stream]` is not set | no: it runs only when a handler asks |
| The handler deadline, `serve(handler_timeout = …)` (#661) | none | no: off by default |
| The drain on shutdown, `max_concurrent_requests`, `max_upgraded_connections` | none | the caps are off by default |
| The access log | none | off in every bench run on both sides |
| Error classification: a `408` on a header timeout, `431` vs `400` in every case HTTP.jl distinguishes | most refusals are `400` and close | no |

## Hard parts it already shows (#967, point 4)

See the #1017 comment for what the minimal loop ran into.
