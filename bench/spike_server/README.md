# The stage 2 spike: a minimal HTTP/1.1 server on Reseau (#1017)

> **Unused since #1021 step 2.** The bench entries (`bench/juliac/app_spike.jl`,
> `bench/juliac/realapp/main_spike.jl`, `bench/socket/server.jl`'s `spike` modes) now run Nitro's own
> server, `Nitro.Core._listen_h1`, through `bench/h1_server/` (`H1Bench`), under the same names.
> `SpikeServer` stays as a reference until #1021 step 9 deletes it. `realapp_tp.sh` and
> `gc_probe.jl` in this directory are still the harness, and now compare HTTP.jl with Nitro's server.

`SpikeServer` (`src/SpikeServer.jl`) is the measurement #967 asked for before stage 2 of #964: a minimal HTTP/1.1
server on Reseau, serving the pipeline Nitro's `serve` builds, measured against HTTP.jl's server on
the same app. **It is not an implementation and is not meant to merge.** Nothing here is written to
last, nothing in `src/` changes, and it binds `127.0.0.1` only. It has no hardening of any kind.

## How it plugs in

`serve(app; handler = h)` calls `h(pipeline)` once with the pipeline it built
(`_serve_listener`, `src/core/lifecycle.jl`). `SpikeServer.capture(port; app)` is such an `h`. It starts
the spike's listener on `127.0.0.1:port` with that pipeline, and returns a stream handler for
HTTP.jl's own listener that answers `503`. Pass `port = 0` to `serve`, so that listener binds an
ephemeral port nobody uses. Everything `serve` does still happens: the lifecycle, the startup
hooks, the middleware, the App's configuration.

```julia
push!(LOAD_PATH, "bench/spike_server")      # its own project, stacked on the active one
using SpikeServer
serve(app; host = "127.0.0.1", port = 0, async = true, handler = SpikeServer.capture(8080; app))
# serve(read_header_timeout = 0, idle_timeout = 0)'s counterpart:
serve(app; port = 0, handler = SpikeServer.capture(8080; app, timeouts = false))
```

It is a package so that its connection loop is in a package image, as HTTP.jl's is in Nitro's
(#827). The entries below load it from its own project stacked on `LOAD_PATH`, so no shared bench
environment changes; `bench/spike_server/Manifest.toml` is not needed for that and is not tracked.

The entries that use it:

| Entry | What it serves | Run |
|---|---|---|
| `bench/socket/server.jl`, `MODE=spike` / `MODE=spike_notimeouts` | the socket bench's routes (`/plaintext`, …), as `MODE=nitro` / `nitro_notimeouts` | `bench/socket/run.sh "nitro spike"`; `MODE=spike bench/socket/first_request.sh` |
| `bench/juliac/realapp/main_spike.jl` | the #744 realapp, unchanged, with `RealAppSpike` (below) loaded | `JIT_ENTRY=main_spike bench/juliac/realapp/measure.sh check jit` |
| `bench/juliac/app_spike.jl` | the minimal juliac app | `ENTRY=app_spike bench/juliac/build.sh unsafe-warn` |

## Precompilation

The spike gets what HTTP.jl's side gets, no more:

| HTTP.jl's side | The spike's side |
|---|---|
| Nitro's workload compiles HTTP.jl's listener for a default `serve` (`_precompile_listener`, src/precompile.jl), by signature | `SpikeServer`'s workload serves two requests over loopback, one with a body and one without, through a throwaway `App` at `serve`'s defaults, then closes the listener and waits for every task it started. Each blocking step has a 30 s deadline, as Reseau's own workload has, so a loopback that does not answer fails the precompile instead of hanging it |
| `Nitro.precompile_server(app; middleware = …)` compiles HTTP.jl's listener for an app's own server type, by signature (#827) | `SpikeServer.precompile_spike(app; middleware = …)` does the same for the spike's start task, accept loop, connection loop and request task, and the response write for every body type |
| The realapp's workload calls `precompile_server(wapp; middleware = (workers, ready))` | `RealAppSpike` (`bench/juliac/realapp/spike/`), loaded only by `main_spike.jl`, calls `precompile_spike` with the same arguments |

Two things made it possible:

- **The tasks the spike starts run callable structs** (`StartTask`, `AcceptTask`, `ConnTask`,
  `HandleTask`), not closures, so their types can be named in `precompile`. Nitro names the body
  its own spawn runs (`_handle_reporting`) for the same reason.
- **`precompile_spike` builds the pipeline with `_serve_listener_for`**, the function
  `precompile_server` reads, with a `handler` that records it, so its type is the one `serve` builds.

`precompile_spike` also compiles HTTP.jl's listener for the spike's `Stub` handler, because `serve`
still opens that listener on an ephemeral port. That is the seam's cost, not the spike's, and a
stage 2 server would not pay it.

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

The realapp's throughput harness, `realapp_tp.sh`, runs one fresh process per side and thread
layout per round, rotating the order, with the server and the client pinned to disjoint cores as
`run.sh` pins them. Run it behind `bench/socket/quiet.sh`:
`SECRETS=… AUTH_HEADER=… bench/socket/quiet.sh realapp bench/spike_server/realapp_tp.sh 3 6s`.

**The streaming harness (#1021 step 4)**, `stream_bench.sh`, measures the two bodies the spike
answered 500, on `serve` and on Nitro's loop: N SSE clients (`sse_client.jl`, events per second
delivered and the produce-to-receive latency, read off the producer's `time_ns()` on each event)
and streamed files through oha (a 64 MiB file at c = 8 and 64, a 2 MiB one at c = 50), against
`stream_server.jl`. One fresh server per side, layout and round, the order alternating by round,
pinned as `run.sh` pins: `bench/socket/quiet.sh stream bench/spike_server/stream_bench.sh 3`.

`GC_PROBE=1` loads `gc_probe.jl` with `julia -L` before either entry script, so both sides run the
same probe and neither entry changes. The harness takes the server's GC counters right before and
right after every measured run (`realapp-tp-<stamp>-gc.tsv`). Each collection's pause, with
whether it was full, goes to a `.gc.log` beside each server log, bracketed by the run's labels. So
a tail can be set against the collections that landed in its window.

## What the request and response types needed (#967, point 2)

Nothing new. The request is the `HTTP.Request` that `_transport_request` builds, unchanged, and the
response is read through `Types.with_response`, unchanged. Only two things are tied to
`HTTP.Stream`:

- the write path: `_write_response_body!` takes a stream, and HTTP.jl's `closewrite` writes the
  head, so the spike writes both itself;
- `req.context[:stream]`, which the disconnect probe (#466) reads.

## Hard parts it ran into (#967, point 4)

- **Keep-alive on HTTP/1.0.** The first version wrote `Connection: close` on every HTTP/1.0
  response. HTTP.jl writes it only when the response closes the connection. A diff of the response
  heads caught it, and no route's status did.
- **Deadline order.** Comparing the timeouts' cost (#947) means making HTTP.jl's four deadline
  calls per request in HTTP.jl's order, because the cost is in each change of deadline.
- **Where it starts.** `serve` calls the handler before the start-up hooks and before its own
  listener exists. A server that binds a socket itself has to wait for `app.service.server[]`
  before it binds. A stage 2 server needs a place of its own in `serve`'s order.
- **Reporting a dead task under `--trim`.** `errormonitor` costs 9 rows of the trim count
  (`app_spike` read 15 with it and 6 without), all in its printing. The spike writes one
  `Core.stderr` line and rethrows instead.
- **HTTP.jl's field checks are internals.** They are pure and reusable, but `_`-prefixed. A stage 2
  either copies them under a differential test, as the multipart parser was copied (#965), or keeps
  HTTP.jl pinned with `~` for them. #1021 step 1 took the first road: the spike now reads each head
  with Nitro's own parser (`Util.parse_request_head!`), resuming over its growing buffer, and no
  longer calls HTTP.jl's checks.
- **Buffers grow with the bytes that arrive**, never with a `Content-Length` the client claims.
- **The first request under the JIT.** The connection loop and the request task are specialized
  on the app's pipeline type, so a server outside Nitro's package image compiles them on its first
  request: about 560 ms in the first run, against 20–55 ms for HTTP.jl. With the workload and
  `precompile_spike` above, the first request compiles only what HTTP.jl's compiles (the route's
  own leaf; `--trace-compile` shows the same statements on both sides, route by route). A stage 2
  server has to be in Nitro's workload, and needs a `precompile_server` counterpart for apps with
  their own middleware.
- **A task's body in a trimmed image.** `juliac --trim` compiles what `Task(f)` will call only when
  `f` is a `Function`. A closure is one; the callable structs the spike first used to make its
  tasks nameable were not, so the trimmed executable built, reported fewer rows (4), and never
  listened. They subtype `Function` now. A stage 2 server that names its task bodies for
  precompilation has the same constraint, and a smoke request against the trimmed executable is
  what catches it, not the count.
- **A live workload and JuliaC.** A JuliaC build that finds no usable package image loads the
  package from source in the process that generates its output, so a workload that opens sockets
  runs there, and it segfaulted the build. The workload runs only while the package's own image is
  built (`Base.JLOptions().incremental == 1`). Nitro's workload never binds a socket, for a related
  reason (src/precompile.jl).
- **Not attempted, and owed by a real implementation:** chunked bodies, `100-continue`, pipelined
  requests in flight, `408`/`431` classification, the drain and the admission caps.
