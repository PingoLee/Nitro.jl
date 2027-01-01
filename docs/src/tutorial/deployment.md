# Running in Production

This page is about the Julia process itself: how many threads to give it, how much memory to
tell its garbage collector it has, and what its first requests cost. What sits in *front* of that
process — TLS, static assets, body caps, the real client IP — is covered in
[Behind a Reverse Proxy](reverse_proxy.md).

## HTTP/1.x only

`serve` listens in plaintext and speaks **HTTP/1.x only**. A client that opens a connection with
the cleartext HTTP/2 (h2c) preface is answered `505 HTTP Version Not Supported` and disconnected.
No browser speaks h2c, so
the only clients this turns away are ones configured for it on purpose. HTTP/2 and TLS belong at
the reverse proxy, which should talk HTTP/1.1 to Nitro. nginx's `proxy_pass` never speaks HTTP/2
upstream (keep the `proxy_http_version 1.1` from [Behind a Reverse Proxy](reverse_proxy.md): its
default is 1.0, which loses keep-alive). Proxies and platforms that can be told to use HTTP/2
upstream need that turned off: Caddy's `versions h2c` transport option, an Envoy cluster with
HTTP/2 protocol options, Cloud Run's "end-to-end HTTP/2".

h2c is refused rather than served because Nitro's own server speaks HTTP/1.1 only: its parser
refuses any other version at the request line. A client that
needs HTTP/2 gets it from the proxy ([#375](https://github.com/PingoLee/Nitro.jl/issues/375)).

## Threads

`serve()` runs every request on its own `Threads.@spawn` task in Julia's default thread pool. There
is no event loop and no cluster of worker processes; the thread count is how many requests can
**compute** at once. (How many can be *in flight* at once is a different number, bounded only if
you set `serve(max_concurrent_requests = …)`; see [Sizing it](@ref) below.) Start the server with
it set:

```bash
julia --threads=auto --project -e 'using MyApp; MyApp.start_server()'
```

A bare `julia` starts with **one** default thread, so a CPU-bound handler holds up every other
request until it returns. The startup banner prints what you got, along with the GC target
covered in [Memory and GC](@ref) below — check it on the target machine, not on your laptop:

```
 Nitro <version>  (8 threads + 1 interactive, GC target 2.8 GiB)
```

The thread count is the default pool, where handlers run. Since 1.12, Julia also starts one
*interactive* thread, in a pool of its own: `--threads=8` means 8 default threads **and** 1
interactive one. Nitro's server runs its accept loop and every connection's task there, reading
each request's head and body before handing it on. Nitro then starts every request on its own task in the
default pool, so no handler runs on the interactive thread.

A process with no GC target prints `GC target: none`. When the environment is `prod`
(`NITRO_ENV=prod`), `serve` also logs a warning about it at startup, even with
`show_banner = false`, so it reaches your log alerting. Nothing refuses to start and nothing is
set for you: the banner and the warning only report what the process was started with.

`--threads=auto` means one thread per CPU (on Linux and Windows, per CPU the process's affinity
mask allows). Julia also sizes its parallel
GC to the same number unless you pass `--gcthreads`, so the thread count reaches the collector as
well as the handlers. Pin an explicit number (`--threads=8`) when the process shares its host.
Leave `--gcthreads` at that default on a host of its own: Julia's collector stops every handler
while it marks the heap, so the more threads share the marking, the shorter that pause. Lower it
only when the CPUs it would use belong to something else.

### Every request gets its own task

The per-request task is not optional: `serve` has no keyword to turn it off. Go can serve a
connection's requests on that connection's goroutine and still use every core, because goroutines
run on all of them; the server's connection tasks run only on the interactive pool, so in Julia the
per-request task is what reaches the other threads. Without it the whole server would handle
requests on the interactive pool alone (**one** thread unless `--threads=N,M` raised it), however
many default threads `--threads` gave it.

It pays with no interactive pool (`--threads=N,0`, below) too, where the connection tasks already
run on every default thread: on the machine measured below, skipping it at `--threads=8,0` served
4–9% fewer requests per second, with a higher p99.

If your handlers are not thread-safe, say so for the whole process: start it with `--threads=1`.

### The interactive thread

For N above 1, `--threads=N` is short for `--threads=N,1`: the second number is the interactive
pool. (`--threads=1` gives it none.) Every request passes through that pool once, for the server to
read it and start its task, so at a high enough request rate the one
interactive thread is the bottleneck while the default threads wait for work. Handler cost decides
where that happens. A route that does real work (a database query, a template) runs into the
default pool's limit first, and the interactive thread changes nothing. Small, fast responses at
tens of thousands of requests per second hit the interactive thread first.

`--threads=N,0` removes the interactive pool. The server then runs its connection tasks in the
default pool, spread over every thread, the way Go places goroutines. On one machine, with the
server pinned to 4 cores (8 logical CPUs) and serving a minimal route (`bench/socket/run.sh` and
`bench/socket/contention.sh`, Julia 1.12.7 and 1.13.1 alike):

| | `--threads=8` (`8,1`) | `--threads=6,2` | `--threads=8,0` |
|---|---|---|---|
| Requests per second at saturation | 1× | about 1.4× | about 1.7× |
| p99 at a fixed rate well below saturation | about 1–2 ms | lowest, under 1.5 ms | about 2.5–4 ms |
| A cheap route while CPU-bound handlers or jobs fill the default threads | delayed | delayed most | delayed |

The last row is what the interactive thread does **not** do. Nitro starts every handler on the
default pool whatever the layout, so the interactive thread can accept a connection and read its
head while the default threads are busy, but the handler then waits for a default thread like any
other. A cheap health check behind handlers that each compute for 50 ms took as long at `8,1` as
at `8,0`, and longest at `6,2`, which has the fewest default threads to compute on. The same
holds for background jobs: [Workers](workers.md) runs them on the default pool too.

So:

- **Throughput-bound** (load tests show the default threads idle while throughput stops climbing):
  try `--threads=N,0`, with N the number of CPUs the process may use, and measure. Expect one to
  three milliseconds more at p99.
- **Latency-bound**: keep the interactive pool and give it a second thread within the same total,
  `--threads=N-2,2`. That had the lowest p99 in nearly every fixed-rate run.
- **CPU-bound handlers or jobs**: no layout protects the other requests from them, because Julia
  does not preempt a task that computes without yielding (measured in
  [Handlers that compute](@ref) below). Bound them instead, so some default
  threads stay free for requests: run CPU-heavy Workers jobs through a declared queue with a
  concurrency below the default thread count, such as `queues = ["compute" => max(N - 2, 1)]`
  (`submit_queued_task`), which runs at most that many at once and buffers up to 100 behind them
  (see [CPU-Bound Jobs](@ref)), or put a `yield()` inside a long loop (on Julia 1.13.0
  through 1.13.2, see the caveat in [Handlers that compute](@ref)).
  `max_concurrent_runs` does not make jobs wait: past it, `submit_task` refuses them.

**Stopping it.** `--threads=N,0` is a production layout, for a process stopped by its supervisor.
It is a worse one to press Ctrl-C at. In a REPL, Julia throws the interrupt into the task that last
waited on thread 1. With an interactive thread, thread 1 runs no handlers and none of Nitro's
background loops, and in the runs above the press behaved the same every time: ignored while the
server was saturated, then the next press, once idle, stopped `serve` cleanly. At `--threads=8,0`
thread 1 also runs handlers and background tasks (the session janitor, the Workers retention
scheduler), and the same press under load stopped `serve` at once in some runs, needed a second
press in most, and ended the whole Julia session in 2 of 10. Develop at the default layout, and
stop a production server with `terminate` or its process supervisor rather than Ctrl-C (see
`serve`'s docstring).

**A `SIGTERM` during start-up.** A supervisor can stop a process before it is ready, in a rolling
restart or after a failed readiness probe. Julia ends a script on `SIGTERM` by running its `atexit`
hooks on thread 1, on top of whatever thread 1 was running, and a frame caught compiling there can
leave the exit hung: a served PormG app stopped during its Workers boot sweep never exited (#824).
So outside a REPL, whenever thread 1 is the interactive thread (the default layout), `serve` runs
the `on_startup` hooks on the default pool and thread 1 only waits for them. The exit does not stop
a hook, which goes on running while the process ends and may log an error from a pool the exit has
closed. At `--threads=N,0`
and `--threads=1` every thread is a default one, and the hooks still run on thread 1. Give the
supervisor a short stop timeout that ends in `SIGKILL`: [A deadline for the stop](@ref stop-deadline). One thing this does not change: the server's connection tasks still run on the interactive
thread, where an unwarmed server shape compiles their loop on its first request (#827). (The listener now opens only after the
hooks have returned, so an answered request does mean start-up has finished, #799.)

### Handlers that compute

A task gives up its thread only when it waits: on I/O, a lock, a `sleep` or a `yield()`. Julia
does not preempt one, so a handler that computes for 200 ms holds its default thread for
200 ms. Waiting on a database, another service or a file is not computing; those handlers give
their thread back while they wait and are not what this section is about. Measured
([#589](https://github.com/PingoLee/Nitro.jl/issues/589#issuecomment-6458357081)): on the same
8 default threads, 32 PormG queries each waiting 200 ms on PostgreSQL left the minimal route at
96% of its idle rate, where 8 handlers computing for 200 ms took it to 1.4%. A database wait
needs no queue; the connection pool, not the thread count, bounds how many run at once.
Those numbers are for PormG's default PostgreSQL driver, LibPQ, which parks the request task on
the socket while the query runs. PormG's Postgres.jl driver does the same, measured the same way
([run 3b](https://github.com/PingoLee/Nitro.jl/issues/589#issuecomment-6495113599)): the same
32 waits left the route at 99.9% and completed at 160 per second, where 8 held threads would
allow 40. A driver that waits inside a blocking call instead, such as a synchronous `ccall`
that returns only with the result, holds its default thread for the whole query exactly as
computing does: measure it before relying on this, and treat it like the CPU work below, which
does need the queue.

Size that pool for the requests that hold a connection at once, not for the database's cores.
PormG grows a pool up to 10 × its configured `pool_size`, and on its Postgres.jl driver a ceiling
below the requests holding a connection makes the rest queue for one: throughput drops and the
median latency rises ([#589, *Run 4b*](https://github.com/PingoLee/Nitro.jl/issues/589#issuecomment-6476507622)).
The answer that holds for a Go server on `pgx`, a pool about the size of the database's cores,
does not carry over.

On the machine above (`--threads=8`, so 8 default threads), `bench/socket/stall.sh` kept k
requests computing 200 ms each in flight while a load generator held 50 connections on a minimal
route, and measured that route. The same 200 ms of work was run three ways in Nitro: computing in
the handler, the same loop calling `yield()` every 2 ms, and moved to a Workers queue of
concurrency 6 with the handler answering `202`. Go's `net/http`, which preempts a computing
goroutine, ran the first shape on the same CPUs for reference. Each cell is the minimal route's
requests per second and p99. The queue column is from a second run the same day, after a fix to
the benchmark's own job counter; its k = 0 baseline was 102k and 2.4 ms.

| k | In the handler | `yield()` every 2 ms | Workers queue of 6, `202` | Go, in the handler |
|---|---|---|---|---|
| 0 | 100k, 2.6 ms | | | 238k, 3.4 ms |
| 1 | 99k, 2.7 ms | 99k, 2.6 ms | 101k, 2.5 ms | 228k, 3.4 ms |
| 4 | 96k, 2.9 ms | 95k, 3.0 ms | 98k, 3.0 ms | 156k, 1.8 ms |
| 6 | 60k, 4.0 ms | 70k, 4.0 ms | 61k, 3.8 ms | 93k, 3.1 ms |
| 7 | 18k, 9.7 ms | 32k, 7.4 ms | 61k, 3.7 ms | 57k, 5.7 ms |
| 8 | 1.5k, 192 ms | 16k, 10.5 ms | 60k, 4.0 ms | 26k, 19.9 ms |
| 16 | 221, 804 ms | 7.6k, 36 ms | 60k, 3.9 ms | 3.4k, 64 ms |

- **The knee is the default thread count.** With a few computing handlers the other requests
  barely notice. Near 8, a cheap request waits for a computing handler to finish, so its p99
  becomes the handlers' own run time: 192 ms behind 200 ms handlers. (The 8 CPUs here are 4
  cores' hyperthreads, which is why the drop begins at 6.) `--threads=8,0` measured the same:
  1.6k requests per second and a p99 of 213 ms at k = 8.
- **So the threshold is your latency budget.** The longest a handler may compute without yielding
  is the delay you accept for *every other* request on a busy server. For an API answering in
  milliseconds, that is a few milliseconds of computation. Measured against Go on an
  aggregation handler ([#590](https://github.com/PingoLee/Nitro.jl/issues/590)): at k = 8, a
  call of about 1 ms cost the minimal route throughput but no stall (p99 3.7 ms, the same as
  Go's). Nitro stopped matching Go between 11 and 33 ms per call: Go preempts the long calls,
  so its p99 levels off near 18 ms, while Nitro's becomes the call time. In a later run, not
  interleaved with Go's, the same loop calling `yield()` every 2 ms matched Go's throughput at
  k = 8 with a lower p99.
- **Past it, move the work to a queue** whose concurrency leaves threads free, and answer `202`
  with the task id ([CPU-Bound Jobs](@ref)). Only 6 jobs ever ran at once, so the minimal route
  kept about 60k requests per second at every k. The cost moves to the jobs: past what the queue
  can run, they wait in its buffer, and once the buffer is full (100 by default) a submit throws
  `WorkerCapacityError`, which Nitro answers `503`. At k = 16, half the submissions were refused.
- **Or `yield()` every 1–2 ms** in a loop that has to stay in the handler. It does not make the
  work cheaper, so throughput still falls, but it bounds the wait: a p99 of 10.5 ms at k = 8,
  lower than Go's 19.9 ms (Go preempts a goroutine after about 10 ms).
- **One caveat on Julia 1.13.0 through 1.13.3, fixed in 1.13.4**
  ([#586](https://github.com/PingoLee/Nitro.jl/issues/586), reported upstream as
  [JuliaLang/julia#63882](https://github.com/JuliaLang/julia/issues/63882)).
  - **The stall:** in a repro with every default thread in a yielding loop for 1.5 s, a task
    parked in `sleep(0.001)` woke only when the loops ended. On 1.12.7 and on the 1.14
    development branch it woke a few milliseconds late.
  - **When it happens:** only while no other timer is alive in the process. Any second live
    `Timer` removes it, even one that never fires. New requests are not affected: the `yield()`
    column above did not change on 1.13.2.
  - **Nitro works around it while serving.** On 1.13.0-rc3 through 1.13.3, `serve`
    holds one `Timer` that never fires, and `terminate` closes it: one handle, nothing per
    request. `bench/socket/wake.sh` measured a Nitro server with no other timer on 1.13.2
    ([#598](https://github.com/PingoLee/Nitro.jl/issues/598)). It kept one handler parked in a
    10 ms `sleep` loop while 8 handlers yielded every 1 ms for 1.5 s. Without the guard the
    parked handler woke 1.48 s late in 3 runs of 3. With `serve`'s guard it woke 10–23 ms
    late, against 2–8 ms on 1.12.7 with no load beside it.
  - **Julia 1.13.4 fixes it.** The same measurement on 1.13.4, with no guard at all, has the
    parked handler waking 3–8 ms late, so `serve` holds no guard there
    ([#609](https://github.com/PingoLee/Nitro.jl/issues/609#issuecomment-6959347406)).
  - **What is still exposed, on 1.13.0 through 1.13.3:** a task that sleeps while no server is
    up, such as a script that runs yielding loops before or after `serve`. It can hold the same
    guard itself: `keepalive = Timer(typemax(Int32))`, and `close(keepalive)` when done.

**With many connections, short computations starve some of them.** The knee above is about
long handlers. Short ones cause another effect, at saturation with many clients. #618 measured
it on the machine above (`--threads=8`): 500 keep-alive clients, one request at a time each,
against a handler that computes for about 2 ms. Every 8 s run was measured per connection
([#618](https://github.com/PingoLee/Nitro.jl/issues/618#issuecomment-6240980412), Julia 1.12.7):

| Server | Requests/s | p50 | p99 | Slowest request | Requests from the least-served connection in 8 s |
|---|---|---|---|---|---|
| Nitro | 3,668 | 15 ms | 3.3 s | 8.1 s | 1 |
| HTTP.jl `listen!` + one `Threads.@spawn` per request, no Nitro | 3,560 | 16 ms | 3.3 s | 8.1 s | 1 |
| Go `net/http` | 5,091 | 96 ms | 161 ms | 265 ms | 75 |

- **The cause is the order in which runnable tasks run.** Timestamps in the bare HTTP.jl server
  located the wait. For the slowest 1% of requests, 99.7% of it came after the connection had
  read the request: between the spawn and the request task's first instruction. Julia's scheduler does not run runnable tasks first in, first out.
  A task that has waited can stay behind tasks made runnable after it for most of a run.
  [A reduction](https://github.com/PingoLee/Nitro.jl/issues/618#issuecomment-6242851277) with
  plain tasks and no HTTP shows the same thing on 1.12.7, 1.13.2 and 1.13.3, and on the
  development branch. Nitro adds nothing to it: bare HTTP.jl shows the same distribution.
  The garbage collector is not the cause either: collections took 3–5% of the time, and the
  longest pause was 38 ms.
- **1.13.2 has the same shape.** The p99 is 2.6 s, the slowest request is still 8.1 s, and
  some connections still complete one request.
- **It needs handlers that hold their thread.** On a route that computes nothing, the same 500
  clients were served evenly, with a p99 of 18–32 ms. In the task-level reduction, handlers
  that `sleep` 2 ms instead of computing were served evenly too, with a p99 of 9 ms. A waiting
  task holds no thread, so no backlog builds.
- **The thread layout does not remove it.** `8,0`, `8,1` and `6,2` all kept a slowest request
  of 8.1 s.
- **What to do: keep the computation off the request task.** A handler that hands its work to a
  Workers queue and answers `202` ([CPU-Bound Jobs](@ref)) holds its thread for microseconds.
  That is the computation-free case above. This is inferred from that case; a queue at c = 500
  was not measured.
- **Why `serve` does not queue requests itself.** A fixed set of tasks taking requests from one
  first-in, first-out channel removes the tail: on the route above its slowest request took
  192 ms, at the same throughput. Elsewhere it costs too much. On a minimal route it gave 9–23%
  less throughput, depending on the thread layout. With handlers that wait on I/O, it serves
  only as many requests at once as it has tasks. In the task-level reduction, 128 tasks served
  37k requests per second where one spawn per request served 138k
  ([#618](https://github.com/PingoLee/Nitro.jl/issues/618#issuecomment-6547617178)). The order
  belongs in Julia's scheduler, so `serve` keeps one spawn per request.

**Every app has one such handler: the login.** One `check_password` at the default cost
computes without yielding for about 0.1 s (pbkdf2_sha256, 720,000 iterations) or 0.2 s
(bcrypt, cost 12). The same run with k logins in flight instead of `/cpu` (Julia 1.12.7,
[#587](https://github.com/PingoLee/Nitro.jl/issues/587)):

| k | pbkdf2: `/plaintext` rps, p99 | bcrypt: `/plaintext` rps, p99 |
|---|---|---|
| 0 | 99.7k, 2.3 ms | 99.7k, 2.3 ms |
| 4 | 92.6k, 3.5 ms | 93.9k, 2.6 ms |
| 8 | 2.1k, 122 ms | 1.3k, 237 ms |
| 16 | 291, 880 ms | 172, 1.6 s |

Eight sign-ins at once stalled the whole API while they ran, and so would eight guesses from a
credential-stuffing client. A `RateLimiter` on the login route bounds what one client can impose,
not what many impose together. **So Nitro bounds the checks itself**, the way the queue bounds
jobs: at most `password_concurrency()` hash at once (`nthreads(:default) - 2` by default), and
the rest wait parked ([Passwords](passwords.md#A-login-is-a-handler-that-computes)). The same
run on a quiet box, with the bound on, with it turned off, and with `/cpu_job` (the Workers queue
of 6), all interleaved in one session (Julia 1.12.7, medians of three rounds; a different day
from the table above, so compare within this table):

| k | pbkdf2, unbounded | pbkdf2, bounded | bcrypt, unbounded | bcrypt, bounded | `/cpu_job`, queue of 6 |
|---|---|---|---|---|---|
| 8 | 2.2k, 121 ms | 53k, 4.7 ms | 1.2k, 238 ms | 55k, 4.2 ms | 57k, 4.3 ms |
| 16 | 275, 1.15 s | 52k, 4.8 ms | 150, 2.7 s | 55k, 4.3 ms | 57k, 4.2 ms |

With the bound, the other routes keep 91–97% of the queue's throughput at both k, against 0.3–4%
without it. Logins pay for it. At k = 16 they ran at 44 per second (pbkdf2) and 24 (bcrypt)
instead of 57 and 32, and a sign-in past the bound waits for a permit: at k = 8 a login's median
went from 145 to 184 ms (pbkdf2) and from 263 to 336 ms (bcrypt). The wait is fairer, though:
at k = 16 a login's p99 was lower with the bound than without it (675 ms against 870 ms for
pbkdf2, 1.2 s against 2.1 s for bcrypt). `set_password_concurrency!` moves that
trade. The bound covers logins only: a Workers queue sized the same way takes its own threads
on top of it, so an app running both at full load should size the two together.

No setting in Nitro bounds a computing handler: `read_timeout` and `write_timeout` are socket
deadlines, and nothing can stop a task from outside. A handler can stop itself when its client
leaves or the server shuts down ([Long-Running Handlers](@ref)). The `AccessLog` middleware
records each request's `duration_ms`, which is where a slow handler shows up.

**Nitro's own primitives hold a thread too, in proportion to the body.** Parsing or building a
body is computing.
[#588](https://github.com/PingoLee/Nitro.jl/issues/588) measured one call each, on one thread on
Julia 1.12.7:

- JSON (`getjson`, `Json{T}`, `Res.json`) takes 0.4–1.1 ms at 100 KB and 4–11 ms at 1 MB, and
  grows linearly from there.
- Parsing a 10 MB multipart upload takes about 6 ms.
- A buffered `Res.file` of a 100 MiB file is a single 53 ms `read`.

Below the knee, the hold itself is not what other requests feel; the garbage collector is. #588's
stall pass kept 1–4 of these operations in flight on an 8-thread server. A minimal route lost
22–76% of its throughput, against at most 6% for a handler computing 200 ms without allocating.
Two things made the difference:

- **Allocation.** A large body allocates in proportion to its size, so collections come more
  often: 21–41% of the time went to GC, against about 7% with no large bodies. Only allocating
  less moves that.
- **Waiting for a safepoint.** A collection first stops every thread, and a thread inside a call
  that never reaches a safepoint keeps all the others waiting until the call returns. With four in
  flight, a buffered 100 MiB `Res.file` made each collection wait 43 ms and took the minimal
  route's p99 from 3 ms to 75 ms. A 64 MiB multipart upload made each collection wait 20 ms, for a
  p99 of 51 ms.

What Nitro does about each operation:

- **Large files stream by default.** `Res.file(req, path)` sends a file over 8 MiB in 64 KiB
  chunks, as static mounts do above `stream_threshold`. A chunk reads in about 6 µs, and the
  collector's wait stays under 0.1 ms. A streamed download gives its thread up whenever the client
  is slower than the server: eight downloads capped at 200 MiB/s each kept the minimal route at
  90% of its throughput. `stream = false` brings back the whole-file read for the cases that need
  the bytes in memory.
- **A multipart upload is copied out in chunks**, with a safepoint every 1 MiB. HTTP.jl's boundary
  scan, which comes first, still has no safepoint: about 33 ms for 64 MiB. Until that changes, a
  large upload delays every collection while it is scanned. If that is too much for your latency
  budget, lower `serve(max_body_bytes = …)` to the largest upload you need.
- **JSON** reaches safepoints as it allocates (0.4–3.5 ms per collection in the same run). Its cost
  is the allocation, and the default `max_json_fields` cap refuses a body with more than 10,000 keys
  before parsing it.

Past the knee, a large body behaves like any other computing handler: the rule above applies.

### Long-Running Handlers

Nothing can stop a handler from outside. Julia tasks cannot be killed, and throwing into one that
is running is unsafe ([#127](https://github.com/PingoLee/Nitro.jl/issues/127)). So a handler that
runs long (a report, an export, a long poll) is asked to stop and decides for itself, as a
[background job](workers.md) is. `cancel_requested(req)` turns `true`, and `cancel_reason(req)`
says why, when:

- **`:client_disconnected`**: the client closed or reset the connection, so nobody will read the
  response.
- **`:shutdown`**: `terminate` has begun. The server is draining and will force-close whatever is
  still running after `shutdown_timeout`.
- **`:timeout`**: the handler ran past `serve(handler_timeout = …)`. Off by default.

```julia
function export_report(req)
    rows = Row[]
    for page in 1:npages
        if cancel_requested(req)
            # A deploy, or the deadline: the client is still there, so tell it to retry.
            cancel_reason(req) in (:shutdown, :timeout) && return Res.status(503)
            # The client left: nobody reads this status, but the access log records it.
            return Res.status(499)
        end
        append!(rows, fetch_page(page))
    end
    return Res.json(rows)
end
```

Without the check, the handler runs to the end and writes a response nobody reads. During a
deploy it is force-closed at the end of `shutdown_timeout` instead of finishing its own way.

**What a check costs.** Nitro probes the socket (a non-blocking peek, on the handler's own thread)
at most once every 10 ms. A check in between is a lookup in the request's context, a clock read
and two atomic loads, and allocates nothing, so polling in a hot loop is fine. A handler that
never checks pays nothing: no task is started for it and nothing is written to its request. The
probe never runs on the interactive thread.

**A check is not a yield.** It answers a question and gives up no thread. A loop that computes
still holds its thread until it returns ([Handlers that compute](@ref)). Check where you would
yield, or call both.

**A deadline for handlers.** `serve(app; handler_timeout = 30)` gives every handler 30 seconds,
counted from the moment the request's head has been read, before its body is read: the body's end
is a moment the client chooses, and a client trickling its body must not push the deadline out.
`read_timeout` bounds that body read on its own; the four socket timeouts (`read_header_timeout`,
`read_timeout`, `idle_timeout`, `write_timeout`) bound the connection and never the handler, which is
what this one does. Past it, `cancel_reason(req)` reads `:timeout`. Nothing is thrown: a handler
that never checks runs to the end, and a handler that returns late still has its response written,
with a `@debug` record naming the route and the overrun. Go's `http.TimeoutHandler` answers `503` on
the handler's behalf instead; in Nitro that would be a second task writing a response the handler
is still producing. Unset, the deadline costs nothing per request: no clock read, no timer, nothing
written to the request. **The first cause a check observes wins**, and a reason never resets: a
`terminate` after the handler saw `:timeout` still reads `:timeout`. Nothing watches between checks,
and one check looks at the shutdown, then the deadline, then the client, so a client that left
before the deadline but was not checked in between reads `:timeout`. A WebSocket handler is not
bounded by the deadline once its `101` is sent: it is the socket's loop, not a request.

**Work the handler hands off.** `cancel_reason(req)` reads the request's context, which only the
handler's own task may touch. A task the handler spawns takes the request's token instead,
`cancel_token(req)`, and reads it with the same two functions from any task:

```julia
function search(req)
    token = cancel_token(req)
    parts = [Threads.@spawn search_shard(s, token) for s in shards]
    return Res.json(reduce(vcat, fetch.(parts)))
end

search_shard(shard, token) =
    [hit for page in pages(shard) if !cancel_requested(token) for hit in page]
```

The token reads the request's causes and one more: `:completed`, once the response has been written
with none of them, which tells a task still running that nobody waits for its answer.
`cancel_reason(req)` never says `:completed`: once the response is written it reports nothing new.
That split is deliberate. Go cancels a request's context when the handler returns, and it is Go's
best-known footgun: work meant to outlive the request has to remember not to take that context
(`context.WithoutCancel`). ASP.NET Core's `RequestAborted` fires on a disconnect only. Nitro keeps
the request's own view to the causes and puts the completion signal on the token, which only code
that asked for it holds.

A background job can be linked the same way, with `submit_task(…; parent = cancel_token(req))`: it
stops with the request's cause, never with its completion. See
[Stopping a job with the request that started it](@ref).

**What it cannot see:**
- A client that sends its request and then half-closes its side (`shutdown(SHUT_WR)`) reads as
  disconnected. Go's `net/http` treats it the same way.
- A pipelined next request, already sent on the same connection, hides a later disconnect.
- A connection that died without a FIN or a reset (a cable pulled, a NAT that dropped it) looks
  alive until the kernel gives up on it.
- Once the response is written, the client is no longer probed: the connection may already
  carry the next request.
- An `internalrequest` has no connection, so only `:shutdown` can fire.

Check from the handler's own task. Each check reads the request's context, as the other
per-request accessors do, and that context is not safe to read while another task writes to it.
Do not poll `req` from a task you spawn while the handler goes on using it.

## Memory and GC

Set a heap-size hint on every server process, and size it on purpose:

```bash
julia --threads=auto --heap-size-hint=3G --project -e 'using MyApp; MyApp.start_server()'
```

### What Julia does without one

The garbage collector steers by a target heap size. Unless something sets that target, **there
isn't one**: on Julia 1.12 and 1.13, with no hint and no container limit, the GC's ceiling is
2 PiB. How soon
it collects is then governed only by its own growth heuristics, and nothing about the machine
tells it to try harder as memory runs out. A server whose live data is a few GB can keep growing
until the kernel's OOM killer ends it, and on a host shared with other services that killer may
pick one of *them* first.

Three things set the target, and the first one present wins:

| Source | Example | Notes |
|---|---|---|
| `--heap-size-hint` | `--heap-size-hint=3G` | Accepts `K`, `M`, `G`, `T`, or `%` |
| `JULIA_HEAP_SIZE_HINT` | `Environment=JULIA_HEAP_SIZE_HINT=3G` | Same syntax, read when the flag is absent. The only option when you do not control the command line |
| A cgroup memory limit | systemd `MemoryMax=`, `docker run --memory`, a Kubernetes `resources.limits.memory` | Read **automatically** when neither of the above is set |

So a container or a systemd unit with a memory limit already gets a sensible GC target without a
hint. `%` is also measured against that limit: inside a 4 GiB cgroup, `--heap-size-hint=75%` means
3 GiB, whatever the host has. `julia --help` and the Julia manual say "physical memory", but the
implementation uses the cgroup limit when there is one; reported upstream as
[JuliaLang/julia#63337](https://github.com/JuliaLang/julia/issues/63337).

### What the process costs at rest

A Julia server holds a few hundred MiB before it holds any request data: the runtime, its
system image, LLVM's compiler, and the compiled code of every package it loaded. Measured
resident memory (RSS), on Julia 1.12.7, Linux x86-64, `--threads=8`, rounded to
5 MiB:

| Process | At rest | After one request per route | After 60 s of load |
|---|---|---|---|
| `julia`, no packages loaded | 245 MiB | — | — |
| HTTP.jl serving three routes, Nitro not loaded | 380 MiB | 405 MiB | — |
| Nitro `serve()`, no middleware | 450 MiB | 465 MiB | 490 MiB |
| Nitro `serve()` with PormG loaded | 625 MiB | 645 MiB | 650 MiB |

These are floors, not totals: your own code, your other dependencies (a database driver, a
template engine), and the data your handlers hold come on top. The load was `oha` at 50
connections against a small JSON route; `bench/socket/rss.sh` reproduces the table on your
machine. PormG was loaded without a database connection, so a live driver adds to its row.

Two things the table says about sizing:

- **The floor does not grow with traffic.** The rise after load is the first requests' compiled
  code and the GC's working room, and it stops there: the same load rose about 30 MiB above the
  warm reading whether it ran for 60 seconds or for 180. Memory that keeps climbing under steady
  load is your data, not the floor; see [After an unexplained kill](@ref).
- **`--threads` does not multiply it.** The same server measured within 15 MiB at
  `--threads=1` and `--threads=8`. Threads add request *capacity*; what they cost in memory is the
  data the extra concurrent requests hold, which is the next section.

### Sizing it

The GC reserves **250 MiB** of the hint for memory it does not manage (LLVM, C libraries), aims the
heap at the remainder, and starts collecting hard at about 80% of that. Two consequences:

- **Too low is worse than none.** When the target sits below your live set, every collection
  finds nothing to free and the next allocation triggers another one. The process does not
  crash; it stops making progress. Measured on Julia 1.12: a job with ~190 MiB of live data under
  `--heap-size-hint=400M` (a working target of ~120 MiB) ran 1,246 full collections and did not
  finish, where the same job with no hint took 14 seconds.
- **Size it from peak concurrent load, not idle memory.** Every in-flight request holds its own
  live data, and `--threads` does **not** limit how many are in flight. The server starts a task per
  connection and one per request, and a task waiting on a slow body yields its thread to the
  next request. So unless you cap it, the bound is open connections, not threads. With the 64 MiB
  `serve(max_body_bytes = …)` default, 200 concurrent uploads can hold ~12.8 GB of request bodies
  before any handler allocates anything. That memory is **live**, so no hint reclaims it.

A workable starting point: the hint at the steady-state RSS you observe under realistic load plus
headroom, and at least 250 MiB below whatever limit the host or cgroup enforces. That
steady state starts from the floor above, so a container limit of 512 MiB is too small for any
Nitro process, and one of 1 GiB leaves only about half of it for your code and data.

### Bounding requests in flight

Three settings look related to request memory, and only one of them bounds how much of it is live
at once:

| Setting | Bounds | Does not bound |
|---|---|---|
| `--heap-size-hint` | When the GC works hard | Live data — the GC cannot free a body a request is still holding |
| `serve(max_body_bytes = …)`, or `path(…; max_body_bytes = …)` for one route | One request's body | How many of them are held at once |
| `serve(max_concurrent_requests = …)` | How many requests are held at once | The size of each — that is `max_body_bytes`, and body memory is at most the product of the two |

`max_concurrent_requests` is off by default, like Go's `net/http`. Set it to a number of requests
your memory can hold at once, `max_body_bytes` each, with the hint's headroom left over:

```julia
# 3 GiB of hint, uploads up to 16 MiB: at most 64 × 16 MiB = 1 GiB of bodies in flight
serve(app; max_body_bytes = 16 * 1024^2, max_concurrent_requests = 64)
```

If one route takes larger bodies than the rest (`path(…; max_body_bytes = …)`), count with that
route's cap: every request in flight can be one of those, and none has been authenticated when its
body is read. A route with [`stream_body = true`](@ref stream-body) is the exception: it reads the body
after its middleware, and keeps at most about 8 MiB of it in memory.

A request that arrives with the limit already in flight is answered `503` with `Retry-After: 1`
before its body is read, and its connection is then closed. A request holds its slot while its
body is read, its handler runs and its response is written to the socket. That includes a streamed
`Res.file`: it is sent in 64 KiB chunks, so it holds one chunk of memory rather than the file, but
it keeps its slot until the last chunk is written — a slow client downloading a large file holds a
slot for the whole transfer. Only a response with no length — `Res.sse` and `Res.stream` — gives its
slot back once it starts streaming, because it has no end the server controls and can stay open for
hours.

A request whose body is over the `max_body_bytes` that applies to it gives its slot back as soon as it is refused, so it
holds no slot while Nitro discards the rest of its body. Before answering `413`, Nitro
reads and discards up to 2 MiB of the rest of that body, for at most 5 seconds, and stops as soon
as the body has ended: a client that has already sent it all is answered at once. A connection
closed with data still unread is reset, and a reset can cost the client the `413` it was sent.
Reading first lets a client that sends its whole body before reading the response get its
status. After the response the server reads and discards up to 1 MiB more, for at most 500 ms, before
it closes (a lingering close, #1027). A body that declares more than about
3 MiB, past both of those, is answered at once with nothing read: such a client usually gets a
reset whatever is read first, and reading it would only hold the refusal open. So is a client
that sent `Expect: 100-continue` and is still waiting for permission to send its body.
Behind a proxy that enforces its own body limit, none of this reaches Nitro.

A **WebSocket** holds its slot for its whole lifetime too, unless you give WebSockets a budget of
their own. A few hundred idle chat or notification sockets would otherwise fill the cap while using
almost no memory, and every ordinary request would get a `503`:

```julia
# Up to 64 ordinary requests in flight, and up to 1000 open WebSockets besides
serve(app; max_concurrent_requests = 64, max_upgraded_connections = 1000)
```

With `max_upgraded_connections` set, an upgrade takes a slot of that budget before the handshake
and gives its request slot back once the `101` is sent — the split ASP.NET Core's Kestrel makes
between `MaxConcurrentConnections` and `MaxConcurrentUpgradedConnections`. When the budget is full
the upgrade is answered `503` with `Retry-After: 1`, and no `101`. That refusal comes from the
route's handler, after your middleware, so it appears in the access log and a request your auth
refuses never takes a slot. A handshake that carried a request body is the exception: the body stays reachable from the handler for the socket's life, so
that socket keeps its request slot as well.

The budget bounds how many sockets are open, not what each one holds. An idle socket costs little,
but a message a client sends is buffered whole, up to 16 MiB per message, however many fragments
it arrives in (a larger one closes the socket with 1009), which Nitro does not currently lower. The
messages your handler has not read yet queue up to 64 MiB before the socket is closed with 1008, so
a handler that falls behind a fast client lets that one socket grow to that size.

A WebSocket has no idle deadline, so a client that vanishes without closing it (powered off, or
behind a NAT that dropped the mapping) is found by TCP keepalive. Nitro sets Go's timing on every
connection it accepts, 15 s idle, then a probe every 15 s, dropped after 9 unanswered, so such a
socket and its slot go after about 150 s instead of the kernel's two hours.

The cap bounds how many requests are held, not for how long. With `read_timeout` off (the default),
a client that sends a head and then trickles its body holds a slot as long as it likes, and without
`write_timeout` so does one that stops reading its response; a handful of such clients can hold
every slot, and everyone else gets `503`s. Behind nginx with its default request and response
buffering, Nitro never sees a slow client. **Exposed directly, set both timeouts with the cap:**

```julia
serve(app; max_concurrent_requests = 64, read_timeout = 60, write_timeout = 30)
```

`write_timeout` bounds each write to the socket, which is not the same unit for every response. A
streamed file — `Res.file(req, path)` over 8 MiB or with `stream = true`, or a mounted file over
`stream_threshold` — writes
once per 64 KiB chunk, so however large the file, only a client that takes longer than
`write_timeout` to accept one chunk is cut — about 2 KiB/s at `write_timeout = 30`. An
`Res.sse` stream writes once per event, so only an event that stalls is cut. A WebSocket message is
sent in 64 KiB pieces under the same rule, and so are the server's automatic answers: past the
timeout the socket is closed and `send` throws a `WebSocketError`. Without it, one client that stops
reading holds up every `send` to it, and so a whole broadcast that sends to clients in turn. An
in-memory response
with a length (`Res.json`, `Res.send`, a buffered `Res.file`) goes out on HTTP/1.1 as **one** write
at the end, so for it the timeout bounds the whole transfer: size it for your largest such response
to your slowest client.

In front of Nitro, nginx's `max_conns` on the `upstream` block's `server` line is the proxy-side
equivalent. Open-source nginx has no queue behind it, so requests over its limit get a `502`
rather than waiting.

### [Uploads on disk](@id stream-body-disk)

A route with [`stream_body = true`](@ref stream-body) writes each uploaded file over 1 MiB to
`serve(spool_dir = …)`, which defaults to `tempdir()`. Each server creates a directory of its own in
it, `nitro-spool-<random>`, on the first such upload. That directory is `0700` and its files are
`0600`. Plan for these:

- **Space.** One request can write up to its route's `max_body_bytes`, and only
  `max_concurrent_requests` bounds how many do so at once. A disk that fills up answers that upload
  with a `500` and one `@error`; the partial file is removed.
- **Not a `tmpfs`.** On many distributions `/tmp` is one, and in a container it often is. Files there
  are memory, and count against the container's limit. `stat -f -c %T /tmp` prints the type. Give
  `spool_dir` a directory on a real disk, and preferably on the file system that holds the files you
  keep, so that `mv` is a rename.
- **Files left by a stopped process.** Nitro removes each file with its request, and the directory in
  `terminate()`. A process ended by a signal does not get there, and that includes the `SIGTERM` of an
  ordinary `systemctl restart`: its directory stays, with the files of the uploads that were in
  progress. Nitro does not remove it at the next start, because another live process may be using the
  same `spool_dir`. Give each service a `spool_dir` of its own and empty it before the start, for
  instance `ExecStartPre=/usr/bin/find /var/lib/myapp/spool -mindepth 1 -delete`.
- **The proxy has its own limit and its own copy.** nginx answers `413` over `client_max_body_size`
  (1 MiB by default), so raise it for that location. It also writes the whole request body to its own
  disk before it calls Nitro, so the client is refused only after sending everything.
  `proxy_request_buffering off;` on that location passes the body through as it arrives. A slow
  client then holds a Nitro request slot for the whole upload, so set `read_timeout` and
  `max_concurrent_requests` with it.

### Sizing the database pool

On a route that waits on a database, how many requests are in flight at once decides the
database pool's queue. The faster a server reads and admits requests, the more of them it lets in
at once. When more are in flight than the pool can open connections for, the rest wait inside the
pool, and a database route can serve fewer requests per second than it would with fewer of them
waiting. PormG's PostgreSQL pool opens up to ten times its `pool_size` (its
`POOL_EXPANSION_FACTOR`), so `pool_size: 10` means up to 100 connections.

[#1068](https://github.com/PingoLee/Nitro.jl/issues/1068) measured a benchmark app with 500 clients
at `--threads=8,1`, with PormG on its Postgres.jl driver. Raising `pool_size` from 10 to 32 raised
its database routes' throughput by 16–44%. Bounding the requests in flight with
`serve(max_concurrent_requests = 20)`, at `pool_size: 10`, held the database to 20 connections. Two
of the three database routes then served 8% and 29% more requests per second than unbounded, the
third 1% fewer, and their p99 fell from about 50 ms to 5 ms.

So size `pool_size` to the concurrency you expect, within your database's `max_connections`. Use
`max_concurrent_requests` for this only when the app is database-bound, and size it to what the
database serves well at once. Past the cap a request is answered `503` and its connection
closed, and in the same measurement a cap of 20 cost the routes that never touch the database
20–29% of their throughput.

### systemd

A hint and a cgroup limit do different jobs. The **hint** tells the GC where to aim. The **cgroup**
is the wall: it bounds the whole process, including memory the GC never sees, and it confines an
out-of-memory kill to this unit instead of letting the kernel choose a victim host-wide.

```ini
# /etc/systemd/system/myapp.service
[Service]
Environment=NITRO_ENV=prod
Environment=JULIA_HEAP_SIZE_HINT=3G
ExecStart=/usr/local/bin/julia --threads=auto --project=/srv/myapp -e 'using MyApp; MyApp.start_server()'
MemoryMax=4G
TimeoutStopSec=15
Restart=on-failure
```

Keep the hint below `MemoryMax=`, with room for everything outside the Julia heap.

`systemctl stop` and `restart` send `SIGTERM`, which ends the process without running `terminate`. An application with
background tasks needs to plan for that: [When a signal stops the server](@ref).

!!! warning "The hint is a target, not a limit"
    Neither the hint nor the cgroup makes Julia throw an `OutOfMemoryError` when the heap outgrows
    it. The GC collects harder and then keeps allocating: the source calls the target "a
    suggestion" that it "will go above … rather than halting". A genuine leak still ends in a
    `SIGKILL` from the kernel, with no Julia backtrace, **whether or not a hint is set**. Verified
    on Julia 1.12: a leaking process with `--heap-size-hint=400M` inside a 700 MiB cgroup exited
    137, with nothing printed.

    What the hint removes is the *other* cause of that kill: a heap that grew because nothing asked
    the GC to collect, not because the live data needed the room.

### [A deadline for the stop](@id stop-deadline)

In rare cases a Julia process that gets a `SIGTERM` never exits. The signal's exit runs on top of whatever thread 1
was doing, and it can wait for a lock that the interrupted code holds
([JuliaLang/julia#63988](https://github.com/JuliaLang/julia/issues/63988)). In one set of runs at
`--threads=2`, about half of them under load, 2 stops in 47 hung ([#1224](https://github.com/PingoLee/Nitro.jl/issues/1224)). Only a
`SIGKILL` ends such a process. A stop is most likely to hang while the process is still starting (2 of 26 tries in one
test), so a quick rollback needs the deadline most. The supervisor has to send that `SIGKILL`, and soon: systemd waits 90 seconds by default, and a
restart is down for all of them.

**Set the timeout yourself, a little above what a healthy stop takes.** What that is depends on how the process stops:

| The process | A healthy stop takes up to | Start from |
|---|---|---|
| `serve`, stopped by a signal | its `atexit` hooks: yours, and PormG closing its pools. No drain runs | 15 s |
| `serve`, stopped by your own code calling `terminate(app)` | the Workers `drain_timeout` plus `shutdown_timeout`: 5 s + 10 s by default | 30 s |
| a [consumer](@ref Running-A-Consumer), stopped by a signal | its `drain_timeout`, plus up to 10 s to end its own tasks | `drain_timeout` + 15 s |

Then measure yours: time `systemctl stop myapp` a few times while the application is busy, and leave a margin. Too short
is worse for a consumer than for a server. A consumer killed in its drain hands nothing back, and its runs wait for
their leases to expire.

| Supervisor | Setting | Default |
|---|---|---|
| systemd | `TimeoutStopSec=15` in `[Service]` | 90 s |
| Docker | `docker run --stop-timeout 15`, or `docker stop -t 15` | 10 s |
| Compose | `stop_grace_period: 15s` on the service | 10 s |
| Kubernetes | `terminationGracePeriodSeconds: 15` in the pod's `spec` | 30 s |

Each sends `SIGTERM`, waits that long, then sends `SIGKILL`. In a container, check the opposite too: Docker's 10 seconds
are too few for a consumer with a longer drain, or for a `terminate` with both default timeouts. In Kubernetes the time
of a `preStop` hook counts against the same period.

### [Logs that go to a file](@id log-files)

Send the output to a pipe or to the journal, not straight into a file. Under systemd that is the default
(`StandardOutput=journal`). From a script, use a pipe:

```bash
julia --project=/srv/myapp main.jl 2>&1 | cat >> /var/log/myapp.log
```

Julia writes to a pipe or a terminal at once, but it keeps output to a **file** in a buffer (`> app.log`,
`nohup`, `StandardError=append:…`). Nitro writes that buffer out after each error record of its own, and
about once a second while the server runs. A [consumer](@ref Running-A-Consumer) does the same, and also each time
a run ends. A hard kill (`SIGKILL`, the kernel's out-of-memory killer, a
crash) can still lose:

- up to the last second of access lines, `@info` and `@warn` records, and anything your handlers print;
- your own `@error` records in that second. Call `flush(stderr)` after one that must survive;
- in a consumer, what a job logged while jobs that never yield held every `:default` thread.

A clean stop loses nothing.

### After an unexplained kill

The process vanished, the application log just stops, and there is no stack trace. Confirm it was
memory first. (If the output goes to a file, its last second can be missing: [above](@ref log-files).) The
kernel recorded it:

```bash
systemctl status myapp          # "Failed with result 'oom-kill'" when the cgroup limit fired
journalctl -k | grep -i oom     # the kernel's own record, naming the killed process
```

Then work out which of the two causes it was:

1. **If no hint and no cgroup limit were set**, add both and reproduce. If the process now holds
   steady, the heap was growing because nothing bounded it, and the fix is the configuration
   above.
2. **If it still dies, the live data really is growing.** A kill leaves nothing behind, so collect
   the evidence while the process is still alive. `GC.enable_logging(true)` prints a line for
   every collection. A periodic `@info` of `Base.gc_live_bytes()` and `Sys.maxrss()` shows which
   one is climbing: live bytes rising means something is holding references (a cache, a session
   store, a module-level collection); RSS rising while live bytes stay flat points outside the
   Julia heap.

## Cold start

Julia compiles a method the first time it runs with a given set of argument types, so the first
request a fresh process serves pays for compiling the code it reaches. On a default
`serve()` with one plain route (Julia 1.13.2, `bench/juliac/app.jl`), the first request takes
about **50 ms**, most of it the access log's first line; with `access_log = false` it is about
10 ms. Pass your own `middleware` to `serve` and the first request costs about
**1.5 seconds** more, unless your package warms it (below): Nitro's server compiles its
connection loop for each pipeline type, and that type changes with the middleware stack. That cost is
paid once per process; every route your app adds then pays its own, smaller share the first time
it is hit.

Nitro already ships what it can: its `PrecompileTools` workload (`src/precompile.jl`) runs the
router, the serializer, the typed extractors and static and SPA mounts while the package
precompiles. It also compiles the server a default `serve()` runs (its accept, connection and
request tasks, the connection loop and the response write) and serves it once over loopback while
Nitro's package image is built, so that code is cached with Nitro itself. A default `serve()` means
no `middleware`; flags such as the access log do not change the shape. What Nitro's workload cannot
reach is the connection loop of a server with any other middleware stack, and your application's
handlers.

### Warming your own server shape

When your application is a package, its own precompile workload can cache the loop for the server
it really runs. [`Nitro.precompile_server`](@ref) takes the same keywords as `serve`, builds the
pipeline `serve` would build from them, and compiles the server's accept, connection and request
tasks, its connection loop and its response write for that type. It binds no socket and runs no
request:

```julia
module MyApp

using Nitro
using PrecompileTools: @compile_workload

const app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/health", req -> "ok"))

# One set of keywords for `serve` and for the workload, so the two cannot differ.
server_options() = (; middleware = (MyAuth(), MyAudit()), security_headers = SecurityHeaders())

run(; port = 8080) = serve(app; server_options()..., host = "0.0.0.0", port)

@compile_workload begin
    Nitro.precompile_server(app; server_options()...)
end

end
```

It accepts every keyword `serve` takes and ignores the ones that do not change the handler's type
(`host`, `port`, `secret_key`, the timeouts, the limits), so one `NamedTuple` serves both calls.
It returns `true` when every signature compiled, and `false`, as `precompile` does, when one no
longer applies.

**The keywords must match `serve`'s.** A middleware that differs, or a flag such as
`security_headers` given to one call and not the other, gives the workload a different type than
the server has: nothing fails, and the first request pays the 1.5 seconds again. Building both
calls from one function, as above, is what keeps them in step. Each middleware is constructed
while your package precompiles, so it must not open a connection or read the environment when
it is built. A middleware of your own connects in its `on_startup` hook; one that needs a secret, such
as `BearerAuth`, takes it as an argument of `server_options`, with a placeholder of the same type in the
workload ([Warming the first request](@ref) has the example). `revise = :lazy` or `:eager` changes the
type too and is not worth warming: with it the call compiles nothing and returns `false`.

### The first database query

PormG ships its query code compiled, but Julia discards that code when a package loaded in the same process adds
methods it depends on. Two of Nitro's own dependencies do, and so do DataFrames and a second database driver. The
first query of each new process then compiles for 12 to 28 seconds.

**Load one database driver per process**, the one your application uses. Loading a second one makes Julia discard
compiled code, and the first query can then take up to 30 seconds. An application that runs on SQLite in development and
on PostgreSQL in production can choose the driver by configuration and load only that one; using the same database in
both is simpler still. If a process really needs two, such as a copy from one database to another, load both in the
package described below. PormG's guide has
[the measurements](https://pingolee.github.io/PormG.jl/dev/backends/#Loading-more-than-one-driver).

The remedy is a small package beside the application that loads what the application loads and compiles that code
there. `Nitro.newapp` writes it, and PrecompileTools documents the pattern as a local
["Startup" package](https://julialang.github.io/PrecompileTools.jl/stable/#Tutorial:-local-%22Startup%22-packages).
It does two things:

- `PormG.precompile_workload` compiles PormG's common queries.
- `@recompile_invalidations`, around the `using` line, compiles again what those packages lose by being loaded
  together, whichever package it belongs to. That is what makes the first use of DataFrames fast.

First queries of a fresh process, in seconds (medians of five, Julia 1.13.5, PormG 0.13.0):

| The application also loads | SQLite: `first()`, `create()` | the same, no package | Postgres.jl: `first()`, `create()` | the same, no package |
|---|--:|--:|--:|--:|
| nothing else | 0.01, 0.03 | 14.6, 2.5 | 0.07, 0.03 | 12.3, 0.2 |
| DataFrames | 0.01, 0.03 | 25.5, 6.0 | 0.07, 0.03 | 19.6, 6.1 |

A first `groupby`, `combine` and `show` with DataFrames took 0.04 seconds, against 2.3 to 2.6 with no package.

The session store and the worker store run on the same code, so their first calls are fast too.

**To add it to an application you already have**, called `MyApp` here:

1. Write `MyAppPrecompile/src/MyAppPrecompile.jl` in the application's folder:

   ```julia
   module MyAppPrecompile

   using PrecompileTools: @compile_workload, @recompile_invalidations

   @recompile_invalidations begin
       using Nitro, PormG, SQLite
       using DataFrames, HTTP       # every other package the application loads
   end

   if Base.JLOptions().incremental != 0    # not while a JuliaC executable is built
       @compile_workload begin
           PormG.precompile_workload(; adapter = :sqlite)     # :postgres for Postgres.jl and LibPQ.jl, or :mysql
       end
   end

   end
   ```

2. Write `MyAppPrecompile/Project.toml` with a `name`, a new `uuid` (`using UUIDs; uuid4()`) and a `version`, and
   copy the application's `[deps]`, `[sources]` and `[compat]` for the packages above.
3. In the application's `Project.toml`, add `MyAppPrecompile` with that `uuid` to `[deps]`, and
   `MyAppPrecompile = {path = "MyAppPrecompile"}` to `[sources]`.
4. Say `using MyAppPrecompile` in the application's module, and remove any `PormG.precompile_workload` call from the
   application's own workload.

If the application **already has a workload of its own**, the rest of it stays where it is, and still runs at every edit.
In an application that asks each of its routes there, an edit went from 82 to 53 seconds on SQLite and from 83 to 34 on
Postgres.jl, not to the 6 to 8 below. If it **chooses its driver with a preference**, set the same preference for
`MyAppPrecompile`: a package reads only its own.

**Add each new dependency there too**, to its `Project.toml` and its `using` line. Nitro's commit is now pinned in both
projects, so move both when you upgrade. A package that only the application
loads can undo all of it, silently, the macro's part included. With DataFrames loaded by the application alone, the
first query took 25 seconds again on SQLite and 19 on Postgres.jl.

**What it costs.** The package is compiled when it is installed and again when a dependency changes: about 40 seconds,
or 70 with DataFrames. `@recompile_invalidations` is 14 to 25 of those, and nearly doubles the size of the compiled
package (57 MiB with DataFrames). Editing the application does not compile it again: with DataFrames an edit took 6
to 8 seconds, as it did with no such package. With PormG's line in the application's own workload it took 47. Loading
the package adds 0.3 to 2.0 seconds to `using`.

**If you copy `Project.toml` alone into a container image to install the dependencies first**, copy the
`MyAppPrecompile` folder with it: the project does not resolve without it.

What still compiles at its first use, a fraction of a second each time, is what no other package can know: a read into
a type of your own (`list(MyRow)`), a `bulk_insert` of one, and a query of an unusual shape, such as a subquery or a
window function. Render those in the same block with `PormG.precompile_queries`, which takes your own queries.
PormG's guide has [the example](https://pingolee.github.io/PormG.jl/dev/backends/).

### Warming your own routes

`precompile_server` compiles the server, not your handlers. To cache a route's first request too,
run it from the workload through `internalrequest`, and build the request with
[`Nitro.precompile_request`](@ref):

```julia
@compile_workload begin
    Nitro.precompile_server(app; server_options()...)
    for req in (Nitro.precompile_request("GET", "/health"),
                Nitro.precompile_request("POST", "/items";
                                         headers = ["Content-Type" => "application/json"],
                                         body = """{"name":"widget","quantity":3}"""))
        Nitro.internalrequest(app, req)
    end
end
```

`precompile_request` builds the request with the function the transport uses, so it is exactly
what a socket delivers: its body adopted as bytes (no body is the one shared empty vector), and no
trailers. Since `Request` is one concrete type, `Request("POST", "/items", headers, body)` compiles
the same code.

A route whose first request needs a database connection stays out of that loop: the workload
runs while your package precompiles, where no connection should be opened. Such a route can still
have its handler compiled, without being called, by [`Nitro.precompile_routes`](@ref) (#972):

```julia
@compile_workload begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", routes...)          # the table `serve` will serve, database routes too
    Nitro.precompile_routes(app)
    Nitro.precompile_server(app; server_options()...)
end
```

It compiles every registered route's handler, with the response formatting Nitro folds into it,
and the route's own middleware chain, for the request types the server builds. Nothing runs, so
nothing connects. A middleware or store the routes need is built the way `serve` builds it, with
the same types: a database-backed session store can take a placeholder in the workload, as long as
it is the same store type. The routes need not be on the `App` you serve; a route registered with
the same handler and middleware compiles to the same code.

What it compiles is what inference reaches from the handler. A call the compiler cannot resolve
inside it, such as a write of an untyped value or a call into a library that dispatches on run-time
types, still compiles at the first request that reaches it. `precompile_routes` returns `false`
when a signature no longer applies, so a workload can check it:
`Nitro.precompile_routes(app) || error("a route no longer precompiles")`.

### The PormG stores

The PormG worker and session stores (`pormg_nitro_worker`, `pormg_nitro_session`) run PormG's common queries, so the
package in [The first database query](@ref) warms them too. With it, the first session read of a process took 0.25 to
0.4 seconds and the first `submit_task` 0.7 to 1.0; without it, 12.5 to 15 seconds and 1.0 to 3.2. What is left is
what needs the connection: `ensure_table!`'s locked check that the table exists (and its `CREATE TABLE` the first
time), the upgrade probes of a table an older Nitro created, and reading a row back. Nothing to add to your workload
for them.

### Warming at deploy time

Whatever no workload reached is compiled by the first request that needs it, which matters
wherever a fresh process takes traffic at once: a deploy, a restart after a crash, an autoscaled replica.
Two more remedies, in order of effort:

- **Warm it before it takes traffic.** Start the new process, request your important routes
  from the same host (a health check that touches them, or a short script), and only then let
  the proxy or the orchestrator route to it — a Kubernetes readiness probe, or starting the new
  unit before stopping the old one. Each route compiles once per process, so this costs seconds
  at startup and nothing after. An open port already means the startup hooks have returned:
  `serve` runs every `on_startup` before it starts listening, so a worker runtime, a session
  janitor or a pool a hook sets up is in place before the first connection. It does not mean the
  routes are compiled, so point the probe at a route, not at the bare port.
- **Build a system image** with [PackageCompiler.jl](https://github.com/JuliaLang/PackageCompiler.jl),
  giving it a precompile script that exercises your routes over a real socket. The compiled code
  is then in the image the process starts from, including the paths the workload above
  cannot reach. It costs a build step, an image to rebuild whenever a dependency changes, and a
  larger file to ship.

Either way, measure the first request on the target machine; a laptop with a warm package cache
says little about a fresh container.

## SIGPIPE must be ignored

A Nitro server needs the process to ignore `SIGPIPE`. The socket layer writes with plain
`write(2)`, which raises `SIGPIPE` when the client has already reset the connection. When the signal
is ignored, the write fails with `EPIPE` instead, and Nitro ends that one connection quietly. When it
is not, the whole process exits (status 141) the first time a client goes away in the middle of a
response.

You get this for free in the usual setups. `julia` itself and a `juliac --output-exe` executable
handle signals by default, and Julia's runtime ignores `SIGPIPE` when it does.

It is your job in these setups, where Julia leaves the process's signals alone:

- `julia --handle-signals=no`;
- a host program that embeds Julia with signal handling off;
- a library built with `juliac --output-lib`, which JuliaC builds with `handle-signals=no` unless
  told otherwise.

In each, ignore the signal once at start-up, before `serve`. Do it from the host (`signal(SIGPIPE,
SIG_IGN);` in C) or from Julia:

```julia
const SIGPIPE = Cint(13)                               # Linux and macOS; Windows has no SIGPIPE
ccall(:signal, Ptr{Cvoid}, (Cint, Ptr{Cvoid}), SIGPIPE, Ptr{Cvoid}(1))   # 1 is SIG_IGN
```

For a JuliaC library you can instead build with `--jl-option handle-signals=yes`, if the host can
let Julia install its own signal handlers. Nitro does not change the process's signal disposition
itself: it is process-wide, and a library that changes it behind its host's back surprises the host.
Suppressing the signal per socket, where it belongs, is proposed upstream in
[Reseau.jl#250](https://github.com/JuliaServices/Reseau.jl/issues/250).

## Compiling with juliac (experimental)

Julia can compile an application into a standalone executable with `juliac` (on 1.13, the
[JuliaC.jl](https://github.com/JuliaLang/JuliaC.jl) app), and
`--trim` drops every method the program cannot reach. Nitro is working towards `--trim=safe`, but
it does not build a Nitro app cleanly today. What is left, and how it is measured, is recorded in
`docs/design/juliac-trim.md` in the repository. This section covers how to build and ship an
untrimmed executable, and then the rules that hold whatever the build reports. An executable
(`--output-exe`) ignores `SIGPIPE` as `julia` does; a library (`--output-lib`) does not, see
[SIGPIPE must be ignored](@ref).

### Deploying an untrimmed executable (`--trim=no`)

**When it is worth it.** An untrimmed executable starts much faster than the same app under the
JIT, and holds less memory at rest. [#744](https://github.com/PingoLee/Nitro.jl/issues/744#issuecomment-7308251539)
measured it on a PormG + PostgreSQL app, with Julia 1.13, JuliaC 0.3.12 and 8 threads:

| | executable (`--trim=no`) | the same app under the JIT |
|---|--:|--:|
| launch to listening socket | 4.4 s | 25.9 s |
| RSS at rest | about 605 MiB | about 950 MiB |

Once warm, throughput was the same on the routes that query the database, and 5–7% higher on the
others. Every route answered correctly. The first request to a route is a different matter: it costs
what the app's precompile workload left uncompiled, **in both builds**, because both start from
the same package image. Warm it as *Warming your own server shape* and *Warming your own routes*
describe above; [`Nitro.precompile_routes`](@ref) (#972) reaches the routes a workload cannot
request, such as the database ones.
The full method is on #744.

**What `--trim=no` keeps.** Nothing is trimmed, so the compiler stays in the binary. That is why a
dependency that generates code at run time, such as PormG, still works. It is also why the
executable alone is about 640 MB. `--trim=safe` does not build a Nitro app today
(`docs/design/juliac-trim.md`).

**The entry point.** The program is a `(@main)` function that catches what escapes and prints
`Nitro.startup_failure_text`, as shown further down this section. `main.jl` from `Nitro.newapp`
is one. Two more things matter for a deployed executable:

- **Tell it where the app lives.** In an executable, `pkgdir` and `@__DIR__` name the temporary
  copy of the project JuliaC built from, which is gone at run time. Pass the folder that holds
  `config/`, `db/` (with its `connection.yml`) and any static files in an environment variable. The generated
  `main.jl` reads `APP_ROOT`, else the working directory. That folder is the *deploy root*: it
  ships next to the executable, never inside it.
- **Pass `serve`'s `middleware` as a `Tuple`**, as the generated `main.jl` does. The listener's
  type then infers from `main`, so the server's connection loop for it is compiled into the image. A
  `Vector` is converted at run time, so the listener's type is known only then, and its loop is
  compiled at run time instead.

**The build.** `juliac` is the [JuliaC.jl](https://github.com/JuliaLang/JuliaC.jl) app
(`pkg> app add JuliaC`, under Julia 1.13). Instantiate the project's environment first. Then, from
the folder the build should write to:

```bash
export JULIA_CPU_TARGET=x86-64-v3
systemd-run --user --scope -p MemoryHigh=12G -p MemoryMax=14G -p MemorySwapMax=7G \
    juliac --project /srv/build/myapp --output-exe myapp --bundle /srv/build/myapp-bundle \
           --trim=no --experimental /srv/build/myapp/main.jl
```

- **`--bundle <dir>`** writes a self-contained directory, with the executable at
  `<dir>/bin/myapp`. Leave it out for the unbundled form below.
- **`JULIA_CPU_TARGET`:** `native` builds for the build machine's own CPU. `x86-64-v3` runs on
  any Haswell-or-newer x86-64 server. **Do not leave it unset on a 16 GB machine.** JuliaC then
  builds for every target in Julia's own list, and that build was OOM-killed twice on #744.
- **Memory:** the build peaks at about 12 GiB. On a machine that also runs other things, build
  inside the memory-limited scope above, or on a CI runner sized for it. Inside that scope, the
  `x86-64-v3` build of the measured app took about 5.5 minutes (331 s), peaked at 12 GiB, and
  used about 3 GiB of swap, with no OOM kill.
- **Never pass `--verbose`:** it prints the whole environment, secrets included.

**Secrets stay out of the build.** Read configuration and secrets when the executable starts,
never while it is built: `ENV` and `config/settings.toml` read in `main`, and `db/connection.yml` loaded by `main` from the deploy
root. Do not load them in the module body, which runs while the image is built and would put
them in it (see *Setting up PormG models* in [Bigger Applications](bigger_applications.md)).
#744 and [#975](https://github.com/PingoLee/Nitro.jl/issues/975) checked that the measured
image holds none of them. Run the same check on your own bundle, once per secret. It prints
nothing when the secret is absent:

```bash
grep -a -r -l -F -- "$JWT_SECRET" /srv/build/myapp-bundle
```

**Shipping it.** There are two forms.

- **Bundled (recommended):** copy the whole directory to the server, for example with
  `cp -a /srv/build/myapp-bundle /srv/myapp-bundle` or `rsync -a`. It needs no Julia.
  - **Measured on #975:** the bundle was 967,565,834 bytes (about 970 MB), in 690 files and 57
    symlinks.
  - **How it ran:** copied to another directory and started under `env -i` with only its
    environment variables set, it served every route of the measured app. Under `strace` it
    opened nothing under `~/.julia` or the Julia install.
  - **What `ldd` showed:** `ldd /srv/myapp-bundle/bin/myapp` resolved every non-system library
    inside the bundle (`RUNPATH $ORIGIN/../lib:$ORIGIN/../lib/julia`). The executable needs only
    the system's libc, libm, libdl, libpthread and librt.
- **Unbundled:** the executable links the build machine's Julia install by absolute path. It also
  reads files from that install (its OpenSSL libraries and stdlib caches) and an artifact from the
  build machine's depot (TZJData's time-zone database, under `~/.julia/artifacts`).
  - **What the server needs:** **the same Julia build at the same absolute path** (a release
    tarball unpacked to, say, `/opt/julia-1.13.4`, outside juliaup), and that artifact at the same
    path.
  - **When to rebuild:** whenever that Julia changes.
  - **What was checked:** this was read from `ldd` and the binary on #975. The unbundled form has
    not been run on another machine.

Start it from the unit in *systemd* above. Keep that unit, change its `ExecStart`, and add the
deploy root, the thread count and an environment file that holds the secrets:

```ini
Environment=APP_ROOT=/srv/myapp
Environment=JULIA_NUM_THREADS=8,1
EnvironmentFile=/etc/myapp/secrets.env
ExecStart=/srv/myapp-bundle/bin/myapp
```

**One build per OS and CPU target:** an executable runs only on the operating system it was
built on, and on CPUs that have its `JULIA_CPU_TARGET`.

**What it does not change:**
- the reverse proxy in front;
- HTTP/1.x only;
- the memory and GC guidance above, which applies to the executable as it does to the JIT.

### Errors and logs in an executable

**A fatal error in a juliac executable prints its raw fields.** Under the JIT, an exception that
escapes your program is printed through `showerror` and the `show` methods. Nitro gives those
methods a masked form for every secret it holds: a [`SecretString`](@ref) prints `****`. An
executable built by `juliac`, trimmed or not (`--trim=no`), has no such display. The runtime prints
the exception by walking its fields, so any key, password or token the exception reaches is
written to `stderr` in clear, which in production usually means a log collector.

In a juliac executable, trimmed or not, `serve` handles its own part of this. An error that
leaves `serve` (a middleware that fails while the pipeline is built, or a port already in use) is
rethrown as a value-free [`Nitro.Errors.LoggedException`](@ref Nitro.Core.Errors.LoggedException).
It keeps the original's type name in `type` and, in `text`, the message of an `ArgumentError` or an
`ErrorException` (so Nitro's own refusals still read in full) or the address of a port already in
use. The backtrace is kept too, and nothing else. A port already in use is therefore caught as
`e isa Nitro.Errors.LoggedException && e.type === :AddressInUseError`, not as
[`Nitro.AddressInUseError`](@ref Nitro.Core.Errors.AddressInUseError). Under the JIT, `serve`
rethrows the original exception unchanged.

Your own start-up code runs before `serve` and outside its frames, so the entry point still
catches what escapes. Print [`Nitro.startup_failure_text`](@ref Nitro.Core.Errors.startup_failure_text)
of it on `Core.stderr`, and exit non-zero. The line is built the same way whether `serve` already
replaced the exception or your own code threw it. It keeps the type's name, and the message of an
`ArgumentError` or an `ErrorException` verbatim. So never interpolate a secret into your own
`error(...)` or `ArgumentError(...)` message (`error("cannot reach $(db_url)")` prints the URL,
password included):

```julia
using Nitro

const app = App()
urlpatterns(app, "", path("/hello", req -> Res.send("Hello"); method = "GET"))

function (@main)(args::Vector{String})::Cint
    try
        # load the config, resolve the secrets, run the initializers, then:
        serve(app; host = "0.0.0.0", port = 8080)
    catch e
        e isa InterruptException && rethrow()
        println(Core.stderr, "start-up failed: ", Nitro.startup_failure_text(e))
        return Cint(1)
    end
    return Cint(0)
end
```

An app written by `Nitro.newapp` already has this entry point, as `main.jl` (see
[Bigger Applications](bigger_applications.md)). Its `main` takes the folder that holds `config/`
and `db/` as `root`, and `main.jl` passes `APP_ROOT`, else the working directory: an executable cannot find it
with `pkgdir` or `@__DIR__`, which name the temporary copy of the project JuliaC built from.

Use `Core.stderr` and `Nitro.startup_failure_text`, not `@error "…" exception = e`: a trimmed
image cannot dispatch the logging machinery or `showerror` on an arbitrary exception, and an
untrimmed one would print what `showerror` prints, values included. `startup_failure_text` calls
neither. It gives the type's name only (`nameof`), never `typeof(e)` itself, because a type can
carry a value as a parameter.

The routes are registered at top level, so under `juliac` they run while the image is built and
`main` only serves. Keep the whole life of the server inside the `try`: with `serve(app; async =
true)`, a later `wait` on the server rethrows what the server task raised, and outside the `try`
that is printed raw.

How `serve` knows it runs in an executable: both juliac build scripts define `Main._main`, the C
entry point that calls your `main`. Do not define a global `_main` in `Main` yourself, or `serve`
treats a JIT session as an executable too, and replaces the exceptions that leave it there.

**A trimmed executable prints no log records at all**, Nitro's or your own. Under `--trim`, JuliaC
compiles every `@debug`, `@info`, `@warn` and `@error` out of the image, and installing a logger
does not bring them back. Where Nitro catches a failure that would otherwise go unseen, it writes
one line to `Core.stderr` beside the record, naming the exception's type and nothing else. That
covers a lifecycle hook that throws, `pormg_nitro_pools` failing to close a pool, the shutdown
drain and its force-close, a listener that fails to close, and a blocking `serve` whose server task
dies. A failed `on_stopped`, for example, prints:

```
Nitro: LifecycleMiddleware.on_stopped failed: ArgumentError
```

If Nitro's own hook runner fails, rather than your hook, the line reads
`Nitro: the on_stopped hook runner failed: ArgumentError`. The hooks after it still run, and
`terminate` (or `serve`) raises the failure once they have.

These lines follow the build, not `Main._main`: an untrimmed executable keeps its log records and
writes none of them. A failure your own code must report in a trimmed build has to be written to
`Core.stderr` the same way.

A request that fails is still answered with its `500`, and in a trimmed build the server also
writes a line for it (unless `serve(…; show_errors = false)`; a 400, 403, 415 or 503 writes none,
as it writes no `@error`), but **once per exception type and route**, not once per request:
otherwise a client that can make a route fail could fill the terminal. The line names the type and the route's
registered pattern, in the router's `{id}` spelling, never the request's target, a header, the body
or the exception's message:

```
Nitro: a request failed: KeyError on route /items/{id}
```

A route that later fails with another exception type gets a line of its own. After 256 distinct
type and route pairs, the server writes one last line saying that further failures are not listed,
and stays silent from then on. Treat a line as a reason to reproduce the failure under the JIT, where
the full record, backtrace included, still goes to the logger.
