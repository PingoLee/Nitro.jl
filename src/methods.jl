# This is where methods are coupled to a global state

"""
    resetstate()

Reset all the internal state variables
"""
function resetstate()
    # prevent context reset when created at compile-time
    if (@__MODULE__) == Nitro
        CONTEXT[] = Nitro.Core.App()
        Nitro.Workers.reset_runtime!()
    end
end

# Whether this process is a juliac executable, trimmed or not (#752). Both build scripts, JuliaC's
# and the one Julia 1.12 bundles, define `Main._main`: the C entry point that calls the app's
# `main` with no exception handler around it. So it is defined in every juliac executable, and
# under the JIT or a PackageCompiler sysimage only if the application defines it itself.
#
# It is read at run time on purpose. A flag frozen while the image is built cannot come from
# `__init__`, which a non-incremental build defers to the image's start-up. Nor can it come from
# `generating_output(false)` alone, which is also true while PackageCompiler runs a sysimage's
# `script`. docs/design/juliac-trim.md has the measurements, in "The signal for 'a juliac
# executable'" (inside §3.8). If JuliaC renamed `_main`, this
# would read `false`; `bench/juliac/fatal_check.sh` on a `--trim=no` build is what notices.
_juliac_executable() = isdefined(Main, :_main)

# Called from the outermost `catch` of both `serve` forms below, so `rethrow` still sees the
# exception being handled. In a juliac executable, trimmed or not, the runtime prints an exception
# that escapes `main` by walking its raw fields, secrets included (#749, #752). There the exception
# is swapped for a value-free one. `_trimmed()` stays in the gate so a trimmed image that registered
# a route keeps the swap whatever `_juliac_executable` reads. `rethrow(x)` keeps the original
# backtrace, whose frames carry no values. Unrecoverable errors (an interrupt, a stack overflow)
# carry nothing either and pass unchanged, as does everything under the JIT, where an app can
# still catch, say, the `Nitro.AddressInUseError` of a port already in use.
function _rethrow_value_free(@nospecialize(e))
    if (Nitro.Core.Types._trimmed() || _juliac_executable()) &&
       !Nitro.Core.Errors.is_unrecoverable(e)
        rethrow(Nitro.Core.Errors._value_free(e))
    end
    rethrow()
end

# A blocking `serve`'s own cleanup: stop the run THIS call claimed, and nothing else (#834).
# `won[]` is that run's generation, set by `Core.serve` the moment its claim succeeds, and `0`
# when the call was refused before claiming: the run then belongs to another call, which the
# refusal leaves alone. Do not read ownership off the phase BEFORE the call: two blocking calls
# could both read it as idle, and the loser's `finally` would then stop the winner's healthy
# server. Returns whether this call claimed a run.
function _blocking_serve_cleanup!(app::App, won::Base.RefValue{UInt64})::Bool
    iszero(won[]) && return false
    try
        Nitro.Core._terminate_run(app, won[])
    catch e
        # This path's contract is already "Ctrl-C is the quiet exit". `terminate` rethrows an
        # interrupt raised inside a shutdown hook or the drain (#185), but only AFTER completing the
        # teardown, so there is nothing left to clean up, and an exception out of a `finally`
        # REPLACES whatever was propagating: a second Ctrl-C here would overwrite the interrupt
        # `startserver` is already carrying, or print a stacktrace over a clean shutdown. Anything
        # else is a real teardown failure and stays loud.
        e isa InterruptException || rethrow()
    end
    return true
end

"""
    serve(; middleware=(), host="127.0.0.1", port=8080, settings=nothing, kwargs...) -> Union{H1Server, Nothing}

Start the Nitro HTTP server with the registered routes. Runs until `terminate()`
(or `Ctrl-C`); pass `async=true` to return as soon as the server is listening, its startup
hooks done, and serve in the background.

Nitro serves with its own HTTP/1.1 server, on Reseau's sockets. Returns the running server
([`Nitro.H1Server`](@ref)) in `async=true` mode: `close`, `isopen` and `wait` work on it, and
`server.port` is the port it bound (useful with `port = 0`). In blocking mode it returns
`nothing`, since the server has already shut down by the time control returns and a shut-down
handle is not useful. The returned handle is safe to display: its `show` prints only the port
and whether it is closing, so secrets captured in the handler closures — cookie/JWT
`secret_key`, API keys, DB credentials — are never printed by an accidental REPL auto-display,
`@show`, string interpolation, or logging. (`dump` bypasses `show` and still walks raw fields;
that is explicit introspection, not accidental disclosure.)

# Keyword arguments
- `middleware=()`: global middleware applied to every request, outermost first. A `Tuple`
  (`middleware = (Cors(), SessionMiddleware(store))`) or a `Vector`. They behave the same, but
  only a `Tuple` keeps the pipeline's type known before it runs, which an application compiled
  with `juliac --trim` needs (#572); a `Vector` of mixed middleware is converted once at
  startup, dynamically. It sees
  `req.target` in the form the router matches (#341): an absolute-form target
  (`http://host/users`) arrives reduced to its path and query (`/users`), and a path with an
  empty or dot segment (`//admin/…`, `/a/../admin/…`) is answered `400` before any middleware
  runs. Its path is also in one canonical percent-encoding (#351): `/%61dmin/users`,
  `/files/%70rivate/x` and `/files/priv%61te/x` arrive as `/admin/users` and
  `/files/private/x`, and `caf%c3%a9` or a raw `café` as `caf%C3%A9`. So a
  `startswith(req.target, "/admin/")` test sees every request that a route, a static mount or
  a path parameter will read as `/admin/…`. Guards on the route or router remain the place to
  authorize.
- `host="127.0.0.1"`, `port=8080`: listen address. Keep `host` on loopback when a
  reverse proxy terminates TLS in front of Nitro. The listener is plaintext **HTTP/1.x only**
  (#375): a client that opens with the cleartext HTTP/2 (h2c) preface is answered
  `505 HTTP Version Not Supported` and disconnected. There is no keyword to change that:
  `allow_h2c` is refused with an `ArgumentError`, whatever its value (#1037). Put
  HTTP/2 and TLS at the proxy, and have it speak HTTP/1.1 upstream.
- `settings=nothing`: a [`Nitro.ServerSettings`](@ref Nitro.Core.SettingsLoader.ServerSettings), the
  `[server]` block of the application's settings (#162), which gives `host` and `port`. A `host` or
  `port` given to this call wins over it, also when it equals the default. With a
  [`Nitro.Settings`](@ref Nitro.Core.SettingsLoader.Settings) as `context`, `serve` prints what was
  set and from where, names only, and warns about a block that was set and that this app did not use.
  `show_banner = false` silences the summary, not the warning.
- `async=false`: when `true`, return the running server instead of blocking.
- Every request runs on its own `Threads.@spawn` task in Julia's default thread pool; there is
  no option to turn it off (#525). This is what lets `--threads` reach your handlers: Nitro's
  server runs its accept loop and every connection task on the separate *interactive* pool, which
  `--threads=N` (N > 1) gives one thread, and a handler left on its connection task would run
  there whatever `-t` says. The spawn also measured faster with no interactive thread
  (`--threads=N,0`). For handlers that are not thread-safe, start the process with
  `--threads=1`. See "Running in Production" in the docs.
- `serialize=true`: auto-format handler return values into responses (see `Res`).
- `catch_errors=true`: convert an error thrown by a handler **or by middleware** into a
  generic `500 Internal Server Error` and log it with its backtrace. A `ValidationError` becomes
  a `400` instead and is recorded at `@debug` only; an `InterruptException` from middleware
  propagates rather than becoming a response. **Stack traces are never sent to the
  client** — the body is always `{"message": "500: Internal Server Error"}`. Applies only with
  `serialize=true`.
- `show_errors=true`: gate **server-side** error logging only (not the client
  response). Leave it `true` in production so failures are recorded in your logs;
  `false` merely silences those logs and does *not* harden the already-generic response.
- `access_log=true`: emit one log line per request. By default only the request
  **path** is logged — query strings are redacted so tokens, API keys, and OAuth
  `code`/`state` carried in URLs never reach the logs. The line costs about 20 µs of CPU per
  request, almost all of it inside the logger (`ConsoleLogger` formats each record), and it is
  written on the request's own task. On a no-middleware `/plaintext` benchmark (`-t 8`) that is
  a fifth to a third of the throughput, depending on load (#443); on a route that does real work
  it is a far smaller share. When throughput matters more than a console line, pass `access_log = false` and use the
  structured [`AccessLog`](@ref), which captures on the request and writes in batches off it.
  Unlike this line, it sheds records when its buffer is full, and says so in a warning.
- `access_log_query=false`: set `true` to log the full target including the query
  string. Only enable when you are certain no secrets travel in query strings.
- `access_log_skip=nothing`: a `(req, resp) -> Bool` called once the response is known; return
  `true` to write no line for that request. To quiet scanner probes no route answered:
  `access_log_skip = (req, resp) -> route_missed(req)` (see [`route_missed`](@ref)). The same
  hook shape as `AccessLog(sink; skip = …)`.
- `security_headers=nothing`: a [`SecurityHeaders`](@ref) value to put on **every** response,
  including the ones Nitro builds outside your middleware: the `400` for a malformed target, the
  `404` outside `prefix`, the `500` for a middleware exception, and the `413`/`503` refusals of
  `max_body_bytes`/`max_concurrent_requests`. `SecurityHeaders()` in `middleware` reaches only
  what comes back through the router. Opt-in. The server's own refusals of a malformed request
  (a `400`, `408`, `414`, `431`, `501` or `505` before any middleware) and the bare `500` under
  `catch_errors = false` carry it too.
- `prefix=nothing`: strip a global URL prefix (e.g. `"/api"`) before routing. It matches whole
  path segments: `/api`, `/api/users` and `/api?x=1` are served (as `/`, `/users` and `/?x=1`),
  while `/apiadmin/users` is a `404`, not `/admin/users`. Everything outside the prefix is a
  `404` before any of your middleware runs, and the target global middleware sees keeps its
  leading `/`.
  Trailing slashes are dropped (`"/api/"` is `"/api"`). The prefix is matched against the
  request-target in its canonical form, so write it as clients send it: ASCII, percent-encoded,
  and with no `?`, `#`, whitespace, empty or dot segments. Its escapes are canonicalized like
  the request's (`"/caf%c3%a9"` is `"/caf%C3%A9"`). Anything else, including `""` and `"/"`,
  is an `ArgumentError`.
- `revise=:none`: `:lazy`/`:eager` enable Revise-based hot reload (dev only). An application
  compiled with `juliac --trim` refuses both.
- `secret_key`, `httponly`, `secure`, `samesite`: override cookie defaults for this run.
- `shutdown_timeout=10.0`: seconds `terminate` waits for in-flight requests to drain
  before force-closing what remains. `0` skips the graceful phase entirely. A handler that
  polls `cancel_requested(req)` sees the drain begin (`cancel_reason(req) === :shutdown`) and
  can finish inside it.
- `max_body_bytes=64*1024*1024`: ceiling on a buffered request body. A request declaring or
  sending more is answered **413** before any middleware runs, and its connection is closed.
  Pass `nothing` to buffer without a ceiling (#17). A route's own `path(…; max_body_bytes = n)`
  takes its place for that route (#1026), and on a route with `stream_body = true` a body with no
  declared length is refused while the handler reads it. Two limits of the check are worth knowing: it
  does **not** cover WebSocket frames, which leave HTTP entirely at upgrade and are bounded by
  `Nitro.WebSocket`'s own frame cap (16 MiB); and it is a floor, not a replacement for
  `client_max_body_size` at your reverse proxy, which rejects oversized uploads before they
  reach Julia at all.
- `spool_dir=nothing`: where a route with `path(…; stream_body = true)` writes the uploaded files it
  does not keep in memory (#1026); `nothing` means `tempdir()`. It must exist and be writable. Each
  server creates a directory of its own in it, `nitro-spool-<random>` (`0700`, its files `0600`), on
  the first such file, and `terminate` removes it. A process ended by a signal, `SIGTERM` included,
  leaves its directory behind.
  Give it a real disk: a `tmpfs` holds the files in memory.
- `max_fields=1000`: ceiling on the number of fields in one request, per source: query
  parameters, urlencoded form fields, and multipart parts. A request over it is answered **400**
  before those fields are hashed into a `Dict` (#327). `0` means unlimited. Django's
  `DATA_UPLOAD_MAX_NUMBER_FIELDS`, same default. It also applies to `internalrequest` against the
  app, and to a parser called outside any request (`DEFAULT_MAX_FIELDS`).
- `max_json_fields=10_000`: the same ceiling for a JSON body: its object keys, counted over the whole
  document, nested objects included (#1101). A body over it is answered **400** before it is parsed,
  with a `@debug` record that names this setting. `0` means unlimited. A JSON body does not count
  against `max_fields`, nor the other way round. JSON the application stored itself (a session, a
  job's arguments) is not capped.
- `max_concurrent_requests=nothing`: ceiling on how many requests this server holds at once
  (#298). `nothing` means no limit. When it is set, a request arriving with that many already in
  flight is answered **503** with `Retry-After: 1` **before its body is read**, and its
  connection is then closed. Nothing else bounds this: `--threads` limits how many requests
  *compute* at once, not how many are open, because a request waiting on a slow body yields its
  thread. So this is the only setting that bounds the request-body memory held at once — at
  most `max_concurrent_requests × max_body_bytes`, which no GC target can reclaim because it is
  live. Count with the largest cap a route sets, when one is higher (`path(…; max_body_bytes = n)`);
  a route with `0` has no bound. A request holds its slot while its body is read, its handler runs, and its response is
  written to the socket — including a streamed `Res.file`, which is sent in chunks but holds its
  slot until the last one is written. A response with no length (`Res.sse`) gives the slot back
  once it starts streaming, as does a `Res.stream` response. A WebSocket holds its slot for its
  whole lifetime unless `max_upgraded_connections` is set. A request refused **413** over
  `max_body_bytes` gives its slot back as soon as it is refused, before Nitro reads and discards
  any of the rest of its body (up to 2 MiB, none when it declares more than about 3 MiB) and
  writes the `413`.

  The slot bounds how many, not for how long. With `read_timeout` unset, a client that sends a
  head and then trickles its body holds a slot as long as it likes, and without `write_timeout`
  so does one that stops reading its response — so a handful of slow clients can hold every
  slot. Behind a proxy that buffers requests and responses (nginx's default), neither happens;
  **exposed directly, set both timeouts alongside the cap.** The refusal happens before any middleware runs, so it produces no
  access-log line (one warning is logged the first time).
- `max_upgraded_connections=nothing`: a separate budget for open WebSockets (#376), like Kestrel's
  `MaxConcurrentUpgradedConnections`. `nothing` means no limit, and then a WebSocket keeps its
  `max_concurrent_requests` slot for its whole lifetime. When it is set, an upgrade takes one of
  these slots before the handshake and, once the `101` is sent, gives its request slot back — so
  a few hundred idle sockets no longer starve ordinary requests into `503`s. An upgrade that finds
  the budget full is answered **503** with `Retry-After: 1` and no `101`. Because the WebSocket is
  the route's handler, that refusal comes after the middleware chain: it gets an access-log line,
  and a request auth refuses never takes a slot. The budget also bounds the per-socket reader
  tasks `Nitro.WebSocket` starts; it bounds how many sockets are open, not the memory each one holds. A
  handshake that carried a request body keeps its request slot, since the body stays reachable for
  the socket's life.
- `handler_timeout=nothing`: seconds a request's handler may run before `cancel_reason(req)` reads
  **`:timeout`** (#661). `nothing` means no deadline, and then nothing about it runs per request:
  no clock read, no timer, nothing written to the request. The clock starts when the request's
  head has been read, before its body is read, so a client trickling its body cannot push the
  handler's deadline out; `read_timeout` bounds that body read on its own. It **asks** the handler
  to stop, as the other causes do: nothing is thrown into it, and a handler that never checks runs
  to the end. A handler that returns after its deadline still has its response written, and a
  `@debug` record names the route and the overrun. The four timeouts below bound the socket; this
  is the one that bounds the handler. A task the handler spawns sees it through
  `cancel_token(req)`, and a background job through `submit_task(…; parent = cancel_token(req))`.
  It is not applied to `internalrequest`, nor to a WebSocket handler once its `101` is sent:
  that handler is the socket's loop, not a request.
- `reuseaddr`: `SO_REUSEADDR` on the listening socket. Defaults to `true` on Linux/macOS, where it
  allows rebinding a port still in `TIME_WAIT`, and to **`false` on Windows**, where
  `SO_REUSEADDR` instead lets a second process bind a port another is actively listening
  on — turning a port conflict into two servers silently splitting the traffic.
- `read_header_timeout=15`: seconds a connection has to deliver a complete request head. Past
  it the server answers **408** and closes the connection, which bounds a client that trickles
  header bytes (Slowloris) or goes silent. It bounds the **head only**: once the head is parsed
  the deadline is re-armed for the body (at `read_timeout`, or cleared when that is unset), so a
  slow upload is not cut by it (Go's `ReadHeaderTimeout` semantics). On a keep-alive
  connection it starts when the next request's first byte arrives; the wait before that byte is
  `idle_timeout`'s. On a fresh connection it runs from accept, so a socket opened and left
  silent is answered 408 and closed. See `DEFAULT_READ_HEADER_TIMEOUT_SECONDS` for why 15
  (#531).
- `idle_timeout=120`: seconds a keep-alive connection waits for the first byte of its next
  request before it is closed, silently. `read_timeout` takes its place when `idle_timeout` is
  `0`; with both `0` an idle connection is kept until the client closes it. Behind nginx or an
  AWS ALB, whose idle upstream connections time out at 60 seconds, keep it above that so the
  proxy is the side that closes first.

  These two are enforced by one task per server that checks every open connection **once a
  second**, so each fires up to 1 s after it passes, never before: a 15 s head timeout closes
  between 15 and 16 s (#1068). That is what lets a keep-alive request leave the socket's timer
  untouched, which at `--threads=N,1` was about a tenth of the throughput of a route that does no
  work. The two below, and the fallbacks to `read_timeout` above, are exact.
- `read_timeout`, `write_timeout`: **off** by default.
  `read_timeout` is one deadline for the body *and* every read the handler makes, counted from
  the end of the head, and answers **408** when it fires. On a route with `stream_body = true` it
  counts from the first read, and still covers the whole body: size it for the largest upload.
  `write_timeout`
  limits each write to the socket. A streamed body — `Res.file(req, path)` of a file over 8 MiB
  or with `stream = true`, a mounted file over `stream_threshold` — is written in 64 KiB chunks,
  so it bounds each chunk: a long download is cut only when the client takes longer than
  `write_timeout` to accept one of them. For `Res.sse` and `Res.stream` it bounds each write. On a
  WebSocket it bounds each 64 KiB sent, the automatic answers to a ping and a close included: past
  it the connection is closed and `send` throws a `WebSocketError` (#1149). An
  in-memory body with a length (`Res.json`, `Res.send`, a buffered `Res.file`) is written under
  one deadline per response, so there it bounds the whole body — size it for the largest such
  response to the slowest client. That holds on Windows too: a body over 1 MiB is written in
  1 MiB pieces, so a client that stops reading is cut at the deadline (#1021).

  Every timeout is in seconds (any real `>= 0`); `0` or `nothing` disables it. Each also takes a
  `_ns` spelling in integer nanoseconds (`read_header_timeout_ns = …`), and passing one suppresses
  the seconds default. An invalid value is an `ArgumentError` at this call, before anything
  starts. These are a floor, not a replacement for your reverse proxy's own timeouts — see
  *Behind a Reverse Proxy* in the docs.

`reuseaddr` and the four timeouts, in either spelling, are the server's socket options. Any keyword
not listed here is an `ArgumentError` at this call, before anything starts, and the message names it
(#963). That includes HTTP.jl's `invokelatest` (use `revise = :lazy` or `:eager` instead),
`readtimeout` (use `read_timeout`), `queuesize`, and `handler` (wrap requests with `middleware`,
stream a body with `Res.stream`, take a raw connection with a `WEBSOCKET` route).

Calling `serve` on an app that is **already serving** throws an `ArgumentError`: the second
call would overwrite the running server's handle and strand its port. Terminate that app
first, or give the second listener its own `App`. The same refusal holds while the app is still
**starting** under another `serve` call, and while it is **stopping**: `terminate` frees the
port as soon as its drain begins, but a `serve` of the same app is refused until `terminate` has
returned, so the old run's last teardown hooks can never release what the new run is using
(#812). Another `App` in the same process is not affected.

A `terminate` called while `serve` is still running its startup hooks cancels the start (#834):
the listener is never handed over, every hook that ran is torn down, and `serve` returns
`nothing`, in blocking and `async = true` mode alike.

**The port opens only once every startup hook has returned (#799).** `serve` runs each
`LifecycleMiddleware`'s `on_startup` first and then starts the listener, so a connection that
succeeds reaches an app whose hooks are done: a worker runtime running, a janitor started,
whatever the hooks compile already compiled. A hook that blocks keeps the port closed until it
returns. If the listener then fails to start (the address is in use, say), every hook that ran
gets its `on_shutdown` and `on_stopped` before `serve` throws, and the app can be served again.

**Ctrl-C is honored at both points it can land (#185).** An interrupt inside a startup hook lets
the remaining hooks finish, then runs every hook's `on_shutdown` and `on_stopped` and rethrows,
with no listener ever opened — so the app is left not-serving and `serve` can simply be retried.
An interrupt out of the blocking wait (`async = false`) is the documented way to stop the server,
and tears it down before returning.

**That holds in a REPL; outside one, Julia decides what Ctrl-C does (#426).** In an interactive
REPL, a press stops an idle blocking `serve` cleanly, `on_shutdown` and `on_stopped` hooks
included, after any number of served requests, over closed or kept-alive connections. Under load
the press can still abort, because Julia hands it to the REPL only when no other task is
runnable. With no interactive thread (`--threads=N,0`) handlers and background tasks share thread
1, and a press under load is less predictable still: in measured runs it sometimes ended the REPL session (#491).

Outside a REPL:

- A script run as `julia app.jl` is ended by the first press, and by the `SIGTERM` a supervisor sends
  (systemd, Docker). Julia runs `atexit` hooks, but not Nitro's `on_shutdown` or `on_stopped`, so the
  workers are not drained (#1224).
- Under `julia -e`, the press can reach no task at all.
- Code that calls `Base.exit_on_sigint(false)` can see `fatal: error thrown and no exception
  handler available` once a request has been served. A finished connection task is the last to
  have parked on thread 1, and Julia hands the press on only to a REPL.

When `on_shutdown` and `on_stopped` hooks must run, stop the server with `terminate` rather than
Ctrl-C: serve with `async = true`, keep the main task alive yourself, and call `terminate(app)`
from your own code.

**What the socket path costs (#453).** The server runs every connection on Julia's
`:interactive` thread pool, which `julia -t N` sizes at one thread, so anything a request does on
its connection task is serialized across the whole server. Nitro does only what it must there:
parse the head, read the body, and spawn the request onto the default pool. The middleware
chain, the handler, and writing the response all run on the spawned task. What remains on the
interactive thread is the head and body reads and the cost of waking a thread for the spawn;
`julia -t 6,2` gives the pool a second thread within the same total, and `julia -t 8,0` removes
it, so the connection tasks share the default pool (see "Running in Production" for what each
trades). The default console access log costs more than the socket path on a trivial route (see
`access_log`). To measure your own deployment, run `bench/socket/run.sh`.

IP-based controls (rate limiting, audit logging) key on the socket peer address. Behind a
reverse proxy,
configure `ExtractIP`/`RateLimiter` with both `trusted_proxies` and the
`forwarded_header` your proxy writes so per-client limits work.

See also `terminate`, `RateLimiter`, and `ExtractIP`.
"""
function serve(; async::Bool = false, kwargs...)
    # `async` is a named keyword, not read out of the kwargs bag, so this layer stays statically
    # typed (#571) -- same for the `App` form below. (Inside the body: a comment between the
    # docstring and `function` detaches the docstring.)
    # The run this call claims, if any (#834): a refused `serve()` claims none, so its `finally`
    # leaves alone the healthy server that caused the refusal, and a call that did claim still
    # cleans up when a throw lands after its handle was installed.
    app = CONTEXT[]
    won = Ref(zero(UInt64))
    try
        try
            # Returns the running server when async; `nothing` in blocking mode (the server is
            # already down by then, so the handle would be useless), and in either mode when
            # `terminate` cancelled the start (#834). The handle is safe to display: its `show`
            # prints only the port, never the secrets captured in handler closures.
            return Nitro.Core.serve(app; async, _won_run = won, kwargs...)
        finally
            # close server on exit if we aren't running asynchronously
            if !async
                try
                    _blocking_serve_cleanup!(app, won)
                finally
                    # Only reset state on exit if this call ran a server, isn't asynchronous, and
                    # is running interactively.
                    !iszero(won[]) && isinteractive() && resetstate()
                end
            end
        end
    catch e
        # Outside the `finally`, so a teardown failure that replaced the original is covered
        # too. This is the outermost Nitro frame an error leaves `serve` through (#749).
        _rethrow_value_free(e)
    end
end


"""
    worker_startup(; kwargs...)

Create a lifecycle middleware that starts `Nitro.Workers` when `serve()` starts and
shuts the worker runtime down when the server terminates. This is the argument-less form over the
global app, and it runs **`default_runtime()`** — the runtime the bare task API
(`submit_task(key, …)`, `get_task_status(id, …)`) uses — so the two agree
([#322](https://github.com/PingoLee/Nitro.jl/issues/322)).

It therefore refuses `store = …`, a `runtime = …` other than `default_runtime()`, and a different
runtime already installed on the global app, each with an `ArgumentError`: the bare task API
could never see that runtime, so a submission would silently skip its policy. To choose a
backend, use the App-first form, `worker_startup(app; store = …)`, with App-first task calls.
"""
function worker_startup(; kwargs...)
    app = CONTEXT[]
    fix = "The bare task API always runs on `default_runtime()`, so it could never see that " *
          "runtime. Use `worker_startup(app; …)` with App-first calls (`submit_task(app, …)`)."
    haskey(kwargs, :store) && throw(ArgumentError(
        "bare `worker_startup(store = …)` is not supported. $fix"))
    default = Nitro.Workers.default_runtime()
    requested = get(kwargs, :runtime, nothing)
    (requested === nothing || requested === default) || throw(ArgumentError(
        "bare `worker_startup(runtime = …)` accepts only `default_runtime()`. $fix"))
    installed = Nitro.Workers.worker_runtime(app;
                                             key = get(kwargs, :key, Nitro.Workers.DEFAULT_EXTENSION_KEY))
    (installed === nothing || installed === default) || throw(ArgumentError(
        "the global app already has a different worker runtime installed, and bare " *
        "`worker_startup()` would shut it down to install `default_runtime()`. $fix"))
    return Nitro.Workers.startup(app; merge(values(kwargs), (runtime = default,))...)
end


### Core Routing Functions (Internal plumbing for path() and urlpatterns()) ###

function route(methods::Vector{String}, path::Union{String,HOFRouter}, func::Function)
    for method in methods
        Nitro.Core.register(CONTEXT[], method, path, func)
    end
end

# This variation supports the do..block syntax
route(func::Function, methods::Vector{String}, path::Union{String,HOFRouter}) = route(methods, path, func)


"""
    staticfiles(folder::String, mountdir::String="static"; headers::Vector=[], loadfile::Nullable{Function}=nothing,
                include_hidden::Bool=false, allow_symlink_escape::Bool=false,
                etag=:weak_stat, cache_control=nothing, cache=:eager,
                stream_threshold=8*1024*1024, cache_max_bytes=64*1024*1024)

Mount the servable files inside `folder` under `mountdir`, reading each one **once at startup** —
fast to serve, but a change on disk needs a restart. Use [`dynamicfiles`](@ref) to re-read per
request, or [`spafiles`](@ref) for a single-page app.

`mountdir` is normalized: surrounding whitespace and `/` are stripped, so `"static"`, `"/static"`,
`"static/"` and `"/static/"` are the same mount, and `""`, `"/"` and whitespace all mount at the router
root.

It is also **validated**, and throws `ArgumentError` at mount time rather than registering a mount
that cannot work. A segment is refused when it would register as a router pattern (`*`, `**`, or one
containing `{`/`}`) — the rule that applies to filenames, so a mount cannot claim URLs a
file may not — or when it is not a legal URL path segment (outside RFC 3986 `pchar`). A prefix is
written the way it appears in a URL, so `"my static"` and `"café"` are refused while
`"my%20static"` and `"caf%C3%A9"` mount and serve. Its escapes are canonicalized like every request
path (#351), so `"caf%c3%a9"` is the same prefix, and every client spelling of it reaches the mount,
a raw `café` included. A relative dot-segment (`.`, `..`) is refused too, because clients strip it
before sending.

Returns `Vector{Pair{String,String}}` — `route => filepath` for everything it registered, in
registration order. An `index.html` contributes two pairs naming the *same* file: its own route and
the bare directory route (`/docs/index.html` also registers `/docs`, and a top-level one registers
`/`). Use `first.(result)` for the routes alone.

Not every file in `folder` is served. These are refused:

- **Hidden entries** — any path component starting with `.` *relative to `folder`*, so `.env` and
  everything under `.git/`. A symlink is judged by what it resolves to as well as by its own name.
- **Symlinks resolving outside `folder`**, so `data.csv -> /etc/passwd` is not served.
- **Filenames the router reads as patterns** — `*` and `**` are wildcards that would shadow sibling
  URLs, and a name containing `{` or `}` is parsed as a path parameter and throws at registration,
  which would stop the server booting.
- **Anything that is not a regular file** — symlinked directories, FIFOs, devices.

A filename that needs percent-encoding is **not** refused — it is served at its **encoded route**.
`café.txt` mounts at `/static/caf%C3%A9.txt` and `my file.txt` at `/static/my%20file.txt`, which are
the URLs a conforming client sends. Nitro puts every request path in that one canonical encoding
before routing (#351), so `caf%c3%a9.txt` and a raw `café.txt` reach the same file. The returned pair carries
the encoded route and the raw filesystem path, so **do not re-derive one from the other** — read the
route from `first(pair)` rather than rebuilding it from the filename.

Only characters that RFC 3986 forbids in a path segment are encoded, so a name that already works
keeps its exact URL: `report(1).txt`, `a+b.txt`, `v1.2~beta.txt`, `a:b.txt` and `a@b.txt` are all
unchanged. The one cost: a **literal `%`** in a filename is itself encoded, so
`my%20file.txt` moves to `/static/my%2520file.txt` (it has to — otherwise one URL would name both
that file and the encoded form of `my file.txt`). A client sending raw UTF-8 bytes still reaches
`café.txt`: the request path is canonicalized to `caf%C3%A9.txt` before routing (#351).

`include_hidden=true` serves dotfiles and `allow_symlink_escape=true` serves escaping symlinks; both
widen what is publicly reachable, so set them deliberately. Note they interact: with
`allow_symlink_escape=true`, a link pointing at a dotfile *outside* the folder is served regardless
of `include_hidden`, because the hidden rule is only meaningful relative to the mount.

These rules are evaluated once, at mount time. A directory whose contents untrusted users can change
belongs behind a reverse proxy — see `docs/design/static-serving-boundary.md`.

To serve a directory that is itself dotted, mount it as its own root — the rule tests components
*below* `folder`, never `folder`'s own name:

```julia
staticfiles("public/.well-known", ".well-known")
```

Note this registers only the files present at startup; anything written later (an ACME
`acme-challenge` token, say) needs its own route.

# Caching, validators and memory

| Keyword | Default | Effect |
|---|---|---|
| `etag` | `:weak_stat` | `W/"<size>-<mtime>"`. Also `:strong` (sha256 of the body served), a `String` used verbatim, or `nothing` for no `ETag` |
| `cache_control` | `nothing` | emitted verbatim when given. **No default is invented** — hashed build output wants a year and an unhashed `index.html` wants zero, and guessing high pins a client to a stale asset |
| `cache` | ``:eager`` | `:eager` reads at mount and holds; `:lazy` reads on first request into a byte-bounded LRU; `:none` re-reads per request |
| `stream_threshold` | 8 MiB | a file larger than this is streamed in chunks rather than buffered, so peak memory is a buffer and not the file. `0` disables streaming |
| `cache_max_bytes` | 64 MiB | the `:lazy` budget, in bytes across the whole mount |

The mount answers conditional GETs (`If-None-Match` / `If-Modified-Since` → `304`) and byte ranges
(`Range` → `206`, an unsatisfiable one → `416`). [`Res.file`](@ref) gives a handler the same thing.

**Validators describe the bytes actually sent.** Under `:eager` and `:lazy` those are a snapshot,
so a change on disk is not picked up and the `ETag` does not move either; under `:none` both track
the file. A mount never re-`stat`s to *detect* a change — which files exist is decided once, at
mount time.

**`etag = :strong` costs what it measures.** It hashes the body it is about to send, so under
`:eager` that is once per file at mount, but under `:none` — and for an entry too large for the
`:lazy` budget — it is a full hash **on every request**. `dynamicfiles(dir; etag = :strong)` over a
100 MB file hashes 100 MB per request. `:weak_stat` is the default for this reason.

**The mount serves `GET` and `HEAD`.** Another method on a mounted file is a `405` whose `Allow`
lists `GET, HEAD` plus any application route at that path. A path naming no mounted file gets
what the router answers there, apart from the mount itself: a `405` with that path's `Allow` when
an application route serves it under another method, otherwise a `404` (#284).

"""
staticfiles(
    folder::String,
    mountdir::String="static";
    headers::Vector=[],
    loadfile::Nullable{Function}=nothing,
    include_hidden::Bool=false,
    allow_symlink_escape::Bool=false,
    etag = :weak_stat,
    cache_control::Union{Nothing,AbstractString}=nothing,
    cache::Symbol=:eager,
    stream_threshold::Integer=Nitro.Core.Constants.FILE_STREAM_THRESHOLD,
    cache_max_bytes::Integer=Nitro.Core.MOUNT_CACHE_MAX_BYTES
) = Nitro.Core.staticfiles(CONTEXT[], CONTEXT[].service.router, folder, mountdir; headers, loadfile, include_hidden, allow_symlink_escape, etag, cache_control, cache, stream_threshold, cache_max_bytes)


"""
    spafiles(folder::String, mountdir::String="static"; headers::Vector=[], loadfile::Nullable{Function}=nothing,
             include_hidden::Bool=false, allow_symlink_escape::Bool=false, except=String[])

Mount `folder` for a Single Page Application. In addition to registering its servable files, this
registers a catch-all route under `mountdir` that serves `index.html` for any unmatched request,
enabling SPA History Mode routing.

`except` lists the paths that hold no client route, such as an API's. An unmatched request there, or anywhere below,
gets what the router answers without the mount, a `404` or a `405`, and not the page:

```julia
spafiles(app, "dist", "/"; except = ["/api"])
```

Each path is written from the app's root, as in [`path`](@ref), and matches whole segments: `"/api"` covers `/api` and
`/api/x`, not `/apiary`. A file of `folder` is still served there. A path that is not below `mountdir` is an
`ArgumentError`.

`mountdir` is normalized: surrounding whitespace and `/` are stripped, so `"static"`, `"/static"`,
`"static/"` and `"/static/"` are the same mount, and `""`, `"/"` and whitespace all mount at the router
root.

It is also **validated**, and throws `ArgumentError` at mount time rather than registering a mount
that cannot work. A segment is refused when it would register as a router pattern (`*`, `**`, or one
containing `{`/`}`) — the rule that applies to filenames, so a mount cannot claim URLs a
file may not — or when it is not a legal URL path segment (outside RFC 3986 `pchar`). A prefix is
written the way it appears in a URL, so `"my static"` and `"café"` are refused while
`"my%20static"` and `"caf%C3%A9"` mount and serve. Its escapes are canonicalized like every request
path (#351), so `"caf%c3%a9"` is the same prefix, and every client spelling of it reaches the mount,
a raw `café` included. A relative dot-segment (`.`, `..`) is refused too, because clients strip it
before sending.

Returns `Vector{Pair{String,String}}` — `route => filepath` for everything it registered, in
registration order. An `index.html` contributes two pairs naming the *same* file: its own route and
the bare directory route (`/docs/index.html` also registers `/docs`, and a top-level one registers
`/`). Use `first.(result)` for the routes alone.

Which files are servable — and the `include_hidden` / `allow_symlink_escape` opt-outs — is described
in [`staticfiles`](@ref); the same rules apply here. Three SPA-specific consequences:

- The history-mode fallback is registered **only if `index.html` itself is servable.** If it is
  refused (an escaping symlink, say), the fallback is skipped and a warning is logged, rather than
  serving through the mount rules on every unmatched path. Servability is decided by looking the
  file up in what the mount registered, so the fallback serves exactly the bytes the mount chose.
- The fallback route (`/<prefix>/**`) is **not** in the returned vector. It is a catch-all rather
  than a mounted file, and it has no filepath of its own to pair with.
- Because the fallback answers any unmatched path under the mount, a file that *was* refused reads
  as `index.html` with a 200 rather than a 404. That is not a leak, but it can be confusing in logs.
  A filename needing percent-encoding is not in that class: it is mounted at its encoded
  route, so `/<prefix>/caf%C3%A9.txt` serves the asset rather than silently resolving to the app
  shell ([#121](https://github.com/PingoLee/Nitro.jl/issues/121)).

# Caching, validators and memory

| Keyword | Default | Effect |
|---|---|---|
| `etag` | `:weak_stat` | `W/"<size>-<mtime>"`. Also `:strong` (sha256 of the body served), a `String` used verbatim, or `nothing` for no `ETag` |
| `cache_control` | `nothing` | emitted verbatim when given. **No default is invented** — hashed build output wants a year and an unhashed `index.html` wants zero, and guessing high pins a client to a stale asset |
| `cache` | ``:eager`` | `:eager` reads at mount and holds; `:lazy` reads on first request into a byte-bounded LRU; `:none` re-reads per request |
| `stream_threshold` | 8 MiB | a file larger than this is streamed in chunks rather than buffered, so peak memory is a buffer and not the file. `0` disables streaming |
| `cache_max_bytes` | 64 MiB | the `:lazy` budget, in bytes across the whole mount |

The mount answers conditional GETs (`If-None-Match` / `If-Modified-Since` → `304`) and byte ranges
(`Range` → `206`, an unsatisfiable one → `416`). [`Res.file`](@ref) gives a handler the same thing.

**Validators describe the bytes actually sent.** Under `:eager` and `:lazy` those are a snapshot,
so a change on disk is not picked up and the `ETag` does not move either; under `:none` both track
the file. A mount never re-`stat`s to *detect* a change — which files exist is decided once, at
mount time.

**`etag = :strong` costs what it measures.** It hashes the body it is about to send, so under
`:eager` that is once per file at mount, but under `:none` — and for an entry too large for the
`:lazy` budget — it is a full hash **on every request**. `dynamicfiles(dir; etag = :strong)` over a
100 MB file hashes 100 MB per request. `:weak_stat` is the default for this reason.

**The mount serves `GET` and `HEAD`.** Another method on a mounted file is a `405` whose `Allow`
lists `GET, HEAD` plus any application route at that path. A path naming no mounted file gets
what the router answers there, apart from the mount itself: a `405` with that path's `Allow` when
an application route serves it under another method, otherwise a `404` (#284). History mode is the
exception for `GET` and `HEAD`: a miss gets the app shell, even at a path an application route
answers under another method, unless `except` covers it.

"""
spafiles(
    folder::String,
    mountdir::String="static";
    headers::Vector=[],
    loadfile::Nullable{Function}=nothing,
    include_hidden::Bool=false,
    allow_symlink_escape::Bool=false,
    etag = :weak_stat,
    cache_control::Union{Nothing,AbstractString}=nothing,
    cache::Symbol=:eager,
    stream_threshold::Integer=Nitro.Core.Constants.FILE_STREAM_THRESHOLD,
    cache_max_bytes::Integer=Nitro.Core.MOUNT_CACHE_MAX_BYTES,
    except::AbstractVector{<:AbstractString}=String[]
) = Nitro.Core.spafiles(CONTEXT[], CONTEXT[].service.router, folder, mountdir; headers, loadfile, include_hidden, allow_symlink_escape, etag, cache_control, cache, stream_threshold, cache_max_bytes, except)


"""
    dynamicfiles(folder::String, mountdir::String="static"; headers::Vector=[], loadfile::Nullable{Function}=nothing,
                 include_hidden::Bool=false, allow_symlink_escape::Bool=false,
                 etag=:weak_stat, cache_control=nothing, cache=:none,
                 stream_threshold=8*1024*1024, cache_max_bytes=64*1024*1024)

Mount the servable files inside `folder` under `mountdir`, re-reading each one **on every request**
so changes on disk are picked up without a restart. Use [`staticfiles`](@ref) to snapshot at startup
instead.

`mountdir` is normalized: surrounding whitespace and `/` are stripped, so `"static"`, `"/static"`,
`"static/"` and `"/static/"` are the same mount, and `""`, `"/"` and whitespace all mount at the router
root.

It is also **validated**, and throws `ArgumentError` at mount time rather than registering a mount
that cannot work. A segment is refused when it would register as a router pattern (`*`, `**`, or one
containing `{`/`}`) — the rule that applies to filenames, so a mount cannot claim URLs a
file may not — or when it is not a legal URL path segment (outside RFC 3986 `pchar`). A prefix is
written the way it appears in a URL, so `"my static"` and `"café"` are refused while
`"my%20static"` and `"caf%C3%A9"` mount and serve. Its escapes are canonicalized like every request
path (#351), so `"caf%c3%a9"` is the same prefix, and every client spelling of it reaches the mount,
a raw `café` included. A relative dot-segment (`.`, `..`) is refused too, because clients strip it
before sending.

Returns `Vector{Pair{String,String}}` — `route => filepath` for everything it registered, in
registration order. An `index.html` contributes two pairs naming the *same* file: its own route and
the bare directory route (`/docs/index.html` also registers `/docs`, and a top-level one registers
`/`). Use `first.(result)` for the routes alone.

Which files are servable — and the `include_hidden` / `allow_symlink_escape` opt-outs — is described
in [`staticfiles`](@ref); the same rules apply here. They are evaluated **once, at mount time**: this
re-reads file *contents* per request, not the directory listing or the rules. Only files present at
startup get a route, so a directory that gains files at runtime needs a handler, not a mount.

That makes this the wrong tool for a directory untrusted users can write to — a file swapped for a
symlink after startup is not re-checked. Put a reverse proxy in front of such a directory; see
`docs/design/static-serving-boundary.md`.

# Caching, validators and memory

| Keyword | Default | Effect |
|---|---|---|
| `etag` | `:weak_stat` | `W/"<size>-<mtime>"`. Also `:strong` (sha256 of the body served), a `String` used verbatim, or `nothing` for no `ETag` |
| `cache_control` | `nothing` | emitted verbatim when given. **No default is invented** — hashed build output wants a year and an unhashed `index.html` wants zero, and guessing high pins a client to a stale asset |
| `cache` | ``:none`` | `:eager` reads at mount and holds; `:lazy` reads on first request into a byte-bounded LRU; `:none` re-reads per request |
| `stream_threshold` | 8 MiB | a file larger than this is streamed in chunks rather than buffered, so peak memory is a buffer and not the file. `0` disables streaming |
| `cache_max_bytes` | 64 MiB | the `:lazy` budget, in bytes across the whole mount |

The mount answers conditional GETs (`If-None-Match` / `If-Modified-Since` → `304`) and byte ranges
(`Range` → `206`, an unsatisfiable one → `416`). [`Res.file`](@ref) gives a handler the same thing.

**Validators describe the bytes actually sent.** Under `:eager` and `:lazy` those are a snapshot,
so a change on disk is not picked up and the `ETag` does not move either; under `:none` both track
the file. A mount never re-`stat`s to *detect* a change — which files exist is decided once, at
mount time.

**`etag = :strong` costs what it measures.** It hashes the body it is about to send, so under
`:eager` that is once per file at mount, but under `:none` — and for an entry too large for the
`:lazy` budget — it is a full hash **on every request**. `dynamicfiles(dir; etag = :strong)` over a
100 MB file hashes 100 MB per request. `:weak_stat` is the default for this reason.

**The mount serves `GET` and `HEAD`.** Another method on a mounted file is a `405` whose `Allow`
lists `GET, HEAD` plus any application route at that path. A path naming no mounted file gets
what the router answers there, apart from the mount itself: a `405` with that path's `Allow` when
an application route serves it under another method, otherwise a `404` (#284).

"""
dynamicfiles(
    folder::String,
    mountdir::String="static";
    headers::Vector=[],
    loadfile::Nullable{Function}=nothing,
    include_hidden::Bool=false,
    allow_symlink_escape::Bool=false,
    etag = :weak_stat,
    cache_control::Union{Nothing,AbstractString}=nothing,
    cache::Symbol=:none,
    stream_threshold::Integer=Nitro.Core.Constants.FILE_STREAM_THRESHOLD,
    cache_max_bytes::Integer=Nitro.Core.MOUNT_CACHE_MAX_BYTES
) = Nitro.Core.dynamicfiles(CONTEXT[], CONTEXT[].service.router, folder, mountdir; headers, loadfile, include_hidden, allow_symlink_escape, etag, cache_control, cache, stream_threshold, cache_max_bytes)

"""
    getexternalurl()

Return the external URL of the service
"""
function getexternalurl() :: String
    external_url = CONTEXT[].service.external_url[]
    if isnothing(external_url)
        error("getexternalurl() is only available when the service is running")
    end
    return external_url
end

"""
    url(name; kwargs...)

Build a URL path for a named route registered through `path(..., name="...")`.
Keyword arguments fill the route parameters, percent-escaped.

A value the route itself would not accept throws an `ArgumentError`, never a URL: `""`, `"."`
and `".."` for any parameter, and for a converter parameter anything that does not parse as
its type (`url("user-detail"; id = "abc")` for `<int:id>`). An empty leading segment would
otherwise build a scheme-relative `//host` URL, an open redirect once passed to `Res.redirect`.
"""
function url(name::String; kwargs...)
    return Nitro.Core.Routing.url(CONTEXT[], name; kwargs...)
end

"""
    internalrequest(req::Nitro.Request; middleware=(), serialize::Bool=true, catch_errors=true, context=missing, security_headers=nothing)
    internalrequest(app::App, req::Nitro.Request; kwargs...)

Sends an internal request to the server, allowing for communication between different parts of the application.

!!! warning "A privileged call that skips your global middleware"
    `internalrequest` runs only the `middleware` you pass **to this call**. It does not run the
    global list given to `serve(middleware = …)`, so authentication, sessions, CSRF and rate
    limiting installed there do **not** apply. Route and router middleware, and the guards
    attached through them, still run. Once `serve(prefix = …)` has run, its prefix applies too,
    so include it in the target. `serve(security_headers = …)` does not carry over either: pass
    `security_headers` to this call to get the same framework layer.

    The request's client IP is `127.0.0.1` unless it already carries one (`setip!`), and a
    request object reused across calls keeps whatever address the previous call left. So a route
    that trusts loopback, or is protected only by global middleware, is reachable through it.
    **Never build the target from client input**: a handler that does lets its caller reach those
    routes too.

Errors go through the same error handling `serve` uses. With `catch_errors=true` (the default), an
exception thrown by a handler **or by middleware** is logged with its backtrace and comes back as
the generic `500` response, instead of being raised. A `ValidationError` comes back as a `400`,
recorded at `@debug` only. An `InterruptException` from middleware is still raised. Pass `catch_errors=false` to have the exception raised to the caller,
which is usually what a test asserting on it wants.

!!! warning "A streamed response body is yours to close"
    This runs the whole pipeline **minus the socket layer**, so it never reaches the write path
    that drains and closes a streaming body. A handler using `Res.file(req, path)` on a file over
    8 MiB (or with `stream = true`), or a mounted file above `stream_threshold`, therefore hands back a response whose body is an
    **open cursor**. Drain it with `Nitro.body_read!` until it returns `0`, or call
    `Nitro.body_close!` — otherwise the file handle stays open, which on Windows also blocks
    deleting the file. Over a real socket this never applies: the write path always closes.
"""
internalrequest(req::Nitro.Request; middleware::Union{Tuple,Vector}=(), serialize::Bool=true, catch_errors=true, context=missing,
                security_headers=nothing) =
    Nitro.Core.internalrequest(CONTEXT[], req; middleware, serialize, catch_errors, context, security_headers)

"""
    router(prefix::String = ""; 
                tags::Vector{String} = Vector{String}(), 
                middleware::Nullable{Vector} = nothing)

Create a new router instance.

# Arguments
- `prefix::String`: A string to be prefixed to all routes in this router.
- `tags::Vector{String}`: A vector of strings to tag the router with. Nitro stores them and reads
them nowhere.
- `middleware::Nullable{Vector}`: Optional middleware to be applied to all routes in the router.
  It runs top-down in list order, after global middleware and before each route's own.

# Returns
A router instance that can be used to define and manage a set of related routes.
"""
function router(prefix::String = ""; 
                tags::Vector{String} = Vector{String}(), 
                middleware::Nullable{Vector} = nothing)

    return Nitro.Core.router(CONTEXT[], prefix; tags, middleware)
end

"""
    urlpatterns(prefix, routes...)
    urlpatterns(prefix, routes::Vector{RouteDefinition})

Register routes on the global app, each under `prefix`. The same as
`urlpatterns(app, prefix, routes...)` with the argument-less singleton as `app`.
"""
urlpatterns(prefix::String, routes::Nitro.Core.Routing.RouteDefinition...) = 
    Nitro.Core.Routing.urlpatterns(CONTEXT[], prefix, routes...)

urlpatterns(prefix::String, routes::Vector{Nitro.Core.Routing.RouteDefinition}) =
    Nitro.Core.Routing.urlpatterns(CONTEXT[], prefix, routes)




### Cookie functions ###

"""
    configcookies(defaults::Dict)
    configcookies(; kwargs...)

Configure global cookie defaults for the application. Returns `nothing`.

`secret_key` may be an `AbstractString` or a [`SecretString`](@ref); either way it is stored as a
`SecretString`. Anything else -- bytes, a `Base.SecretBuffer` -- is an `ArgumentError`.
"""
function configcookies(defaults::Dict)
    CONTEXT[].service.cookies[] = Nitro.Core.load_cookie_settings!(defaults)
    # Not the config: returning it would put the key in front of every REPL auto-display (#307).
    return nothing
end

function configcookies(; kwargs...)
    configcookies(Dict(string(k) => v for (k, v) in kwargs))
end

# The argument-less `get_cookie(req, …)` reads the SERVING app's cookie config, not the GLOBAL app's
# (#308). So a key configured on the global app (`configcookies(secret_key = …)`, no `app`) while an
# explicit `App` is served leaves cookies unencrypted without a word. Say so, once, where the mix is
# visible. Never names the key.
#
# `secret_key` is the one `serve` keyword this reads, passed on its own rather than as the kwargs
# bag (#571): a `get` on a `Base.Pairs` of unknown keys is a call `juliac --trim` cannot resolve.
function _warn_shadowed_cookie_key(app::App, secret_key)
    app === CONTEXT[] && return nothing
    isnothing(CONTEXT[].service.cookies[].secret_key) && return nothing
    isnothing(app.service.cookies[].secret_key) || return nothing
    isnothing(secret_key) || return nothing
    @warn "Nitro: a cookie secret_key is configured on the GLOBAL app (`configcookies(secret_key = …)`), " *
          "but the App being served has none, so its cookies are NOT encrypted. `get_cookie(req, …)` " *
          "and `set_cookie!(req, res, …)` use the configuration of the app serving the request (#308) " *
          "-- configure this one with `configcookies(app; secret_key = …)` or " *
          "`serve(app; secret_key = …)`. (An app that sets no cookies can ignore this.)" maxlog = 1
    return nothing
end

"""
    get_cookie(req::Nitro.Request, name::String, default::Any=nothing; kwargs...)

Get a cookie value from an Nitro request, using the cookie configuration of the [`App`](@ref)
**whose pipeline is running this request** (#308) -- or the global app for a request no pipeline
has run (one a test or a script built). Decrypts automatically when that app has a `secret_key`;
an encrypted cookie that does not open reads as `default`. The same as
`get_cookie(app, req, name, default; kwargs...)` with that app.

The serving app travels on the request (#1073), so a task the handler hands `req` to reads the
same app. Its write-side counterpart is `set_cookie!(req, res, name, value; …)`.
"""
function get_cookie(req::Nitro.Request, name::String, default::Any=nothing; kwargs...)
    return get_cookie(_serving_app(req), req, name, default; kwargs...)
end

"""
    set_cookie!(req::Nitro.Request, res::Nitro.Response, name::String, value::Any; kwargs...)

Append a `Set-Cookie` for `name` to `res` with the cookie configuration of the [`App`](@ref)
**whose pipeline is running `req`** -- or the global app for a request no pipeline has run (one a
test or a script built). Encrypts when that app has a `secret_key`. The same as
`set_cookie!(app, res, name, value; kwargs...)` with that app, and the write-side counterpart of
`get_cookie(req, …)`.

The serving app travels on the request (#1073), so a task the handler hands `req` to writes with
the same app's configuration.
"""
set_cookie!(req::Nitro.Request, res::Nitro.Response, name::String, value::Any; kwargs...) =
    set_cookie!(_serving_app(req), res, name, value; kwargs...)

# The app whose pipeline is running `req` (#308, #1073): the scope the pipeline stored on the
# request, or the global app for a request no pipeline has run.
function _serving_app(req::Nitro.Request)::App
    serving = Nitro.Core._state(req).scope.app
    return serving === nothing ? CONTEXT[] : serving::App
end



### Terminate Function ###

"""
    terminate(context::App; timeout = nothing)
    terminate(; timeout = nothing)

Stop the running server: run every `LifecycleMiddleware` shutdown hook and close the listener.
(There is no middleware cache to drop: each pipeline owns its own, so the next `serve()` starts
cold.) It stops the run that is current when it is called, whatever phase that run is in, and
returns once the app is idle (#834):

- **Serving:** the stop described below.
- **Still starting** (a `serve` is running its `on_startup` hooks): the start is cancelled. The
  startup broadcast runs to its end, every hook that ran gets its `on_shutdown` and `on_stopped`,
  the listener is not handed over (if the cancel lands during the bind itself, the listener that
  just opened is force-closed, cutting anything it accepted), and that `serve` returns `nothing`.
  `terminate` waits for all of it.
- **Already stopping** (another `terminate` is running): it waits for that one to finish rather
  than running the teardown a second time.
- **Idle:** a no-op.

Until `terminate` returns, a `serve` of the same app is refused with an `ArgumentError`, though
the port is already free (#812). Call `serve` again once it has returned.

Called from inside a `LifecycleMiddleware` hook, `terminate` still cancels or stops the run but
never waits for it, since the run it would wait for is the one running that hook: from
`on_startup`, it aborts the start. The same holds on any task a hook spawns, which inherits that
context. A task that does *not* come from a hook, and that a hook waits on, must not call
`terminate` for the same app: it would wait for the hook, and the hook for it.

Shutdown is a **bounded graceful drain**, modeled on Go's `http.Server.Shutdown(ctx)`. Once the
`on_shutdown` hooks have run, the listening socket is released — the port is free from the
moment the drain begins — then Nitro waits up to `timeout` seconds for in-flight requests to
finish and force-closes whatever remains.

Nothing can stop a running handler, so from the moment `terminate` is entered, before any
shutdown hook runs, every in-flight request reads `cancel_reason(req) === :shutdown`. A handler
that polls it can wind down within the drain instead of being cut at its end.

`timeout` defaults to the server's own `serve(shutdown_timeout = …)`, itself defaulting to
`Nitro.Core.SHUTDOWN_TIMEOUT_SECONDS` (10 seconds). `timeout = 0` skips the graceful phase.

**This budget is not the whole exit time.** Every `LifecycleMiddleware` shutdown hook runs *before*
the drain begins, and a hook may block: `worker_startup`'s drains in-flight background tasks for up
to `WORKER_DRAIN_TIMEOUT_SECONDS` (5 seconds) of its own. Every `on_stopped` hook runs *after* the
drain, once the listener is closed (#161) — `pormg_nitro_pools`' waits up to its `drain_seconds`
per pool for leased connections, and `AccessLog`'s up to 5 seconds for its writer to hand the
buffered records, the drain's included, to its sink. All three are consecutive, so size them
together against a container's stop grace period.

**Long-lived connections are always cut at the timeout.** A WebSocket, SSE, or `Res.stream` handler
holds its connection for its whole lifetime, so the drain can never wait it out. If such a
handler has to finish cleanly, give it a shutdown signal of its own — an `Event` or `Channel`
notified from a `LifecycleMiddleware`'s `on_shutdown`, which runs *before* the drain begins.

!!! warning
    Do not call `terminate()` from inside a request handler. The handler's own connection is
    what the drain is waiting on, so the graceful phase is guaranteed to reach its timeout.

!!! note "Ctrl-C during shutdown"
    An interrupt raised inside a shutdown hook or during the drain does not abandon the teardown:
    every remaining hook still runs, the lifecycle state is still cleared, and the listener is
    still closed — an interrupted drain escalates straight to a force-close, cutting in-flight
    requests rather than waiting out the remaining budget. `terminate` then rethrows the
    `InterruptException` (#185).

The other way it throws is a failure of Nitro's own hook runner, past the catch around a hook (a
bug in Nitro, not in the hook). It skips nothing either: every remaining hook, the listener
close and every `on_stopped` still run, and `terminate` raises the first such failure at the end
(#892). An interrupt in the same teardown is raised instead, and the failure is logged.

See also `serve`.
"""
terminate(context::App; timeout::Nullable{Real} = nothing) =
    Nitro.Core.terminate(context; timeout)
terminate(; timeout::Nullable{Real} = nothing) = terminate(CONTEXT[]; timeout)


### Setup Docs Strings ###


# `serve` and `terminate` are not propagated here. They carry their docstrings directly (above),
# because a copy leaves the original on `Nitro.Core` where Documenter counts it as a docstring
# missing from the manual (#186). `staticfiles`/`dynamicfiles`/`spafiles` carry their own
# docstrings above, and `Nitro.Core` has none for them, so propagating would replace real docs.
for method in [:internalrequest]
    eval(quote
        @doc (@doc(Nitro.Core.$method)) $method
    end)
end





# ── The explicit `App` surface (#31) ────────────────────────────────────────────────────
#
# Everything above this line is the SINGLETON convenience layer: one-argument-shorter forms
# that read and write the process-wide `CONTEXT[]`. Every one of them is defined HERE, in
# `Nitro`, which means it SHADOWS the same-named function `using .Core` brings in from
# `Nitro.Core`. So without these forwards `Core`'s `(ctx, …)` methods are unreachable through
# `using Nitro`: a function that takes an `App` needs its method here.
#
# Each forward is deliberately thin: it adds the `App` method to the `Nitro`-level function
# and hands straight to the implementation. No behavior is defined here.
#
# `route` is absent on purpose -- it is plumbing for `path`/`urlpatterns`, not public API
# (nitro-core §3). `resetstate` is absent because it is singleton-shaped by definition: the
# `App` equivalent is constructing a new `App`.

"""
    serve(app::App; kwargs...)

Serve `app`. Same keywords as [`serve()`](@ref); see [`App`](@ref) for the handle.

Unlike the singleton form this never calls `resetstate()` on exit — that resets the global
context, which has nothing to do with `app`. A blocking call still terminates the listener
it started.
"""
function serve(app::App; async::Bool = false, secret_key = nothing, kwargs...)
    _warn_shadowed_cookie_key(app, secret_key)
    # Same as the singleton form above: only the run this call claimed is its to stop (#834).
    won = Ref(zero(UInt64))
    try
        try
            return Nitro.Core.serve(app; async, secret_key, _won_run = won, kwargs...)
        finally
            async || _blocking_serve_cleanup!(app, won)
        end
    catch e
        # Same as the singleton form above: value-free in a juliac executable (#749, #752).
        _rethrow_value_free(e)
    end
end

"""
    Nitro.precompile_server(app::App; kwargs...) -> Bool
    Nitro.precompile_server(; kwargs...) -> Bool

Compile, without running, what a server built by `serve(app; kwargs...)` runs for each
connection and request: Nitro's HTTP/1.1 server for the app's pipeline type (its accept,
connection and request tasks, the connection loop, the response write for every body type, and the
drain). Call it from your package's precompile workload with the keywords you pass to `serve`, so
the package image keeps that code and a fresh process's first request does not compile it: about
1.5 s on Julia 1.13 for a server with its own `middleware` (#827). Nothing is served, no socket is
opened and no lifecycle hook is registered.

Public, not exported: call it as `Nitro.precompile_server`.

```julia
server_options() = (; middleware = (MyAuth(),), security_headers = SecurityHeaders())
run() = serve(app; server_options()..., port = 8080)

@compile_workload begin
    Nitro.precompile_server(app; server_options()...)
end
```

The keywords that decide the pipeline's type are read: `middleware`, `serialize`, `catch_errors`, `show_errors`, `access_log`, `access_log_query`, `access_log_skip`
and `security_headers`. Every other keyword `serve` takes is accepted and ignored, so one
`NamedTuple` serves both calls. A keyword `serve` refuses is refused here too, with the same
`ArgumentError`, so the two calls cannot accept different keywords. **They must match the ones given to `serve`:** with a different
middleware stack, or a flag given to one call and not the other, the workload compiles a type no
server runs, nothing fails, and the first request compiles the loop again.

Returns `true` when every signature compiled, and `false`, as `precompile` does, when one no
longer applies. With `revise = :lazy` or `:eager`, a development shape, nothing is compiled and
the call returns `false`. A default `serve(app)` needs no call: Nitro's own workload warms that shape.
The argument-less form uses the global application context.
"""
function precompile_server(app::App; revise::Symbol = :none, kwargs...)::Bool
    # Refused as `serve` refuses it, so a typo is not read as a development shape.
    revise in (:none, :lazy, :eager) ||
        throw(ArgumentError("Invalid `revise` value :$revise. Expected one of :none, :lazy, or :eager."))
    revise === :none || return false
    # Nitro's HTTP/1.1 loop, for the pipeline `serve` hands it.
    return Nitro.Core._precompile_h1(typeof(Nitro.Core._pipeline_for(app; kwargs...)))
end
precompile_server(; kwargs...)::Bool = precompile_server(CONTEXT[]; kwargs...)

"""
    Nitro.precompile_routes(app::App) -> Bool
    Nitro.precompile_routes() -> Bool

Compile every route registered on `app` for the requests the server builds, without calling any
of them (#972). For each route it compiles the route's handler with `format_response` folded in
(what the serializer calls), the handler as written, and the route's own middleware chain, each
for `Request`, the one request type the transport serves.

Call it in an application's precompile workload, after the routes are registered, so a route's
first request does not compile its leaf. It never runs a handler, so it also reaches routes the
workload cannot request, such as one that needs a database connection:

```julia
@compile_workload begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", routes...)
    Nitro.precompile_routes(app)
    Nitro.precompile_server(app; middleware = (workers, ready))
end
```

What it compiles is what inference reaches from those signatures. Code behind a dynamic call
inside a handler (an untyped value, a call through a container of functions) is not, and still
compiles at the first request that reaches it.

Returns `true` when every signature compiled, and `false`, as `precompile` does, when one no longer
applies; it never throws. Public, not exported: call it as `Nitro.precompile_routes`. The
argument-less form uses the global application context.
"""
function precompile_routes(app::App)::Bool
    T = Nitro.Core.Types
    # The endpoints first, then the loop: `ok` updated inside the walk's closure would be boxed
    # (`test/closure_boxing_tests.jl`).
    endpoints = T.RouteEndpoint[]
    _each_route_leaf(app.service.router.routes) do handler
        endpoint = handler isa T.DeclaredMethodHandler ? handler.handler : handler
        endpoint isa T.RouteEndpoint || return nothing         # a `RetiredHeadHandler`: no leaf
        push!(endpoints, endpoint)
        formatted = endpoint.formatted
        formatted === nothing || push!(endpoints, formatted)
        return nothing
    end
    for record in values(T.snapshot(app.service.route_chains))
        push!(endpoints, record.endpoint)
    end
    ok = true
    for endpoint in endpoints
        ok &= _precompile_endpoint(endpoint, T.Request)
    end
    return ok
end
precompile_routes()::Bool = precompile_routes(CONTEXT[])

"""
    Nitro.precompile_app(build, args...; requests = (), routes = true, databases = ()) -> Bool

Compile, in a package's precompile workload, the server that `build` describes
([#1238](https://github.com/PingoLee/Nitro.jl/issues/1238)). `build(app, args...)` registers the routes on
`app` and returns the keywords of `serve`. `main` serves what it returns and the workload compiles it, so the
two cannot drift apart:

```julia
function build(app, config, store)
    urlpatterns(app, "", Routes.urlpatterns())
    return (; settings = config.server, context = config,
              middleware = (worker_startup(app; settings = config.workers, queues = ["reports"], store),))
end

function main(; root = pkgdir(@__MODULE__))
    config = load_config(root)
    serve(app; build(app, config, pormg_nitro_worker())...)
end

@compile_workload Nitro.precompile_app(AppConfig(custom = AppSettings()); databases = ("db",)) do app, config
    build(app, config, pormg_nitro_worker(create_table = false))
end
```

It runs `build` on an `App` of its own, then [`Nitro.precompile_routes`](@ref) and
[`Nitro.precompile_server`](@ref) with what `build` returned. It opens no socket and runs no lifecycle hook.

- **`build` may not connect or read the environment**: it runs while the package precompiles. Give it
  placeholders of the types `main` uses. When it throws, the error names the exception's type and never shows its
  text, which can quote a value.
- **`requests`** are run through the app's routes as [`internalrequest`](@ref) runs them, without the global
  middleware, and with the `context` that `build` returned. Build them with [`Nitro.precompile_request`](@ref). Name
  only routes that need no database and no worker.
- **`routes = false`** skips `precompile_routes`, for an application whose many routes make each precompilation slow.
- **`databases`** names the PormG keys that `build` needs, such as `("db",)`, or `("db" => :sqlite,)` for an adapter
  other than `:postgres`. Each is registered offline, a key PormG never connects, before `build` runs, and removed
  afterwards. A key that is already loaded is left alone. **A store of a key is built inside `build`, or inside the
  `do` block**, as above: the call's own arguments are evaluated before the key exists. Needs PormG loaded.

Returns `true` when everything compiled. Returns `false` when a signature no longer applies, and does nothing and
returns `false` while an executable or a system image is built. Public, not exported. The three functions it calls
stay public, for an application that needs another shape.
"""
function precompile_app(build, args...; requests = (), routes::Bool = true, databases = ())::Bool
    _building_image() && return false
    registered = String[]
    try
        if !isempty(databases)
            isempty(methods(_register_offline!)) && throw(ArgumentError(
                "precompile_app: `databases` needs PormG loaded: run `using PormG` first"))
            _register_offline!(registered, databases)
        end
        app = App()
        options = _run_build(build, app, args)
        ok = !routes || precompile_routes(app)
        ok &= precompile_server(app; options...)
        for req in requests
            internalrequest(app, req; context = get(options, :context, missing))
        end
        return ok
    finally
        isempty(registered) || _unregister_offline!(registered)
    end
end

# Thrown outside the `catch`, so that no "caused by" prints the original, whose text can quote a value.
function _run_build(build, app::App, args::Tuple)::NamedTuple
    thrown = try
        options = build(app, args...)
        options isa NamedTuple && return options
        nothing
    catch e
        e isa InterruptException && rethrow()
        nameof(typeof(e))
    end
    thrown === nothing && throw(ArgumentError(
        "precompile_app: `build` must return the keywords of `serve`, as a NamedTuple such as `(; middleware = (…,))`"))
    throw(ArgumentError("precompile_app: `build` threw an exception of type $thrown. It runs while the package precompiles, so it may " *
                        "not connect or read the environment. Its text is withheld, because it can quote a value: call " *
                        "`build` in a REPL to see it"))
end

# Whether Julia writes a heap image now, an executable or a sysimage: output that is not incremental, as a
# package image is. `incremental` alone is 0 in an ordinary session too.
_building_image()::Bool = _heap_image(ccall(:jl_generating_output, Cint, ()) == 1, Base.JLOptions().incremental != 0)
_heap_image(generating::Bool, incremental::Bool)::Bool = generating && !incremental

# What a `RouteEndpoint` calls: `obj(req)`, which the JIT dispatches on `obj`'s type.
_precompile_endpoint(e::Nitro.Core.Types.RouteEndpoint, request::Type)::Bool = precompile(e.obj, (request,))

# Every leaf's handler in the route tree below `node`: the node's own leaves, then its exact,
# pattern, wildcard and `**` children.
function _each_route_leaf(f::F, node) where {F}
    for leaf in node.methods
        f(leaf.handler)
    end
    for child in node.exact
        _each_route_leaf(f, child)
    end
    for child in node.conditional
        _each_route_leaf(f, child)
    end
    node.wildcard === nothing || _each_route_leaf(f, node.wildcard)
    node.doublestar === nothing || _each_route_leaf(f, node.doublestar)
    return nothing
end

"""
    worker_startup(app::App; queues=String[], store=nothing, runtime=nothing, kwargs...)

The App-first form: a lifecycle middleware for `serve(app; middleware = [...])` that runs `app`'s
worker runtime. Pass `store = …` to choose a backend, or `runtime = …` to adopt one you built.

**The runtime is installed when this is called, not when the server starts**
([#322](https://github.com/PingoLee/Nitro.jl/issues/322)). So `worker_store(app)` is available
straight after building the middleware, before `serve()` runs any hook, which is the moment to
install policy on it. (`serve()` runs its startup hooks before it opens the listener (#799), so
no request can reach the app before the hook has started the runtime either.)

```julia
app = App(mod = @__MODULE__)
workers = worker_startup(app; queues = ["reports"], store = persistent_store)
set_queue_authorizer!(worker_store(app), my_authorizer)
serve(app; middleware = (workers,))
```

**The `store = …` and `runtime = …` forms have a concrete return type**
([#845](https://github.com/PingoLee/Nitro.jl/issues/845)), so a caller's `serve(app; middleware =
…)` that includes them is resolved when it is compiled rather than dispatched at run time,
provided the other layers' types are known too. Passed as a `Tuple`, the middleware also gives
the listener `serve` builds a known type, and in a JuliaC executable that is what lets the
listener be compiled into the image instead of on the first request. `worker_startup(app)` with
neither keyword reuses whatever runtime is installed under `key`, over any store type, so its
type is known only at run time. To get the inferring form, name the backend you mean with
`store` or `runtime`; a store other than the installed runtime's replaces that runtime (see
below).

The startup hook still does the running part: the zombie sweep, each queue's processors (as many
as its declared concurrency), and the retention scheduler. The shutdown hook drains and uninstalls, and a later
`serve` reinstalls the same runtime. Passing both `store` and `runtime` throws here.

`settings` takes a [`Nitro.WorkerSettings`](@ref Nitro.Core.SettingsLoader.WorkerSettings), the
`[workers]` block of the application's settings (#162): `settings = config.workers` gives
`cleanup_interval_hours`, `cleanup_retain_days` and, in hours, `zombie_min_age`. A keyword given here
wins over the block, `zombie_min_age = nothing` included. It starts nothing by itself. It also records
that `app` uses the block, so `serve` does not warn about it.

`log_runs = true` writes one line per run this process finishes, and `false` turns that off. Left out,
a runtime passed as `runtime = …` keeps what it was built with. The fields are on
[`WorkerRuntime`](@ref Nitro.Workers.WorkerRuntime).

Because building it installs, **build it once**. Calling `worker_startup(app; store = s2)` again
while `app` is serving with another store replaces the running runtime at that moment: the old one
is shut down and drained, even if the `serve` you meant to pass it to never happens. Rebuilding
with the same store object is a no-op.
"""
worker_startup(app::App; kwargs...) = Nitro.Workers.startup(app; kwargs...)

"""
    getexternalurl(app::App) -> String

The URL `app` is serving on. Throws if it is not running.
"""
function getexternalurl(app::App) :: String
    external_url = app.service.external_url[]
    isnothing(external_url) && error("getexternalurl is only available while the app is serving")
    return external_url
end

url(app::App, name::String; kwargs...) = Nitro.Core.Routing.url(app, name; kwargs...)

internalrequest(app::App, req::Nitro.Request; middleware::Union{Tuple,Vector}=(), serialize::Bool=true,
                catch_errors=true, context=missing, security_headers=nothing) =
    Nitro.Core.internalrequest(app, req; middleware, serialize, catch_errors, context, security_headers)

router(app::App, prefix::String = "";
       tags::Vector{String} = Vector{String}(),
       middleware::Nullable{Vector} = nothing) =
    Nitro.Core.router(app, prefix; tags, middleware)

"""
    urlpatterns(app::App, prefix, routes...)
    urlpatterns(app::App, prefix, routes::Vector{RouteDefinition})

Register a group of [`RouteDefinition`](@ref)s on `app`, each under the URL `prefix` (`""` for
none). This is the Django `urlpatterns` list: build the routes with [`path`](@ref), and compose
modules' route lists with [`include_routes`](@ref).

```julia
urlpatterns(app, "/api/v1",
    path("/users", list_users),
    path("/users/<int:id>", get_user; name = "user-detail"),
)
```
"""
urlpatterns(app::App, prefix::String, routes::Nitro.Core.Routing.RouteDefinition...) =
    Nitro.Core.Routing.urlpatterns(app, prefix, routes...)

urlpatterns(app::App, prefix::String, routes::Vector{Nitro.Core.Routing.RouteDefinition}) =
    Nitro.Core.Routing.urlpatterns(app, prefix, routes)

staticfiles(app::App, folder::String, mountdir::String="static"; kwargs...) =
    Nitro.Core.staticfiles(app, app.service.router, folder, mountdir; kwargs...)

spafiles(app::App, folder::String, mountdir::String="static"; kwargs...) =
    Nitro.Core.spafiles(app, app.service.router, folder, mountdir; kwargs...)

dynamicfiles(app::App, folder::String, mountdir::String="static"; kwargs...) =
    Nitro.Core.dynamicfiles(app, app.service.router, folder, mountdir; kwargs...)

"""
    configcookies(app::App, defaults::Dict)
    configcookies(app::App; kwargs...)

Set `app`'s cookie defaults. The only one of these forms that MUTATES the app. Returns `nothing`.
"""
function configcookies(app::App, defaults::Dict)
    app.service.cookies[] = Nitro.Core.load_cookie_settings!(defaults)
    return nothing
end

configcookies(app::App; kwargs...) =
    configcookies(app, Dict(string(k) => v for (k, v) in kwargs))

"""
    get_cookie(app::App, req::Nitro.Request, name::String, default::Any=nothing; kwargs...)

Read cookie `name` from `req` with `app`'s cookie configuration. `encrypted` defaults to whether
`app` has a `secret_key`; an encrypted cookie that does not open — tampered, expired, sealed under
another key or for another cookie name — reads as `default`. Keyword arguments are those of
[`Nitro.Cookies.get_cookie`](@ref).
"""
function get_cookie(app::App, req::Nitro.Request, name::String, default::Any=nothing; kwargs...)
    secret_key = app.service.cookies[].cookie_key
    # `encrypted` defaults to whatever the app's config implies.
    encrypted = Base.get(kwargs, :encrypted, !isnothing(secret_key))
    return Nitro.Core.get_cookie(req, name, default; secret_key=secret_key, encrypted=encrypted, kwargs...)
end

"""
    set_cookie!(app::App, res::Nitro.Response, name::String, value::Any; kwargs...)

Append a `Set-Cookie` for `name` to `res` with `app`'s cookie defaults, encrypting when `app` has
a `secret_key`. Keyword arguments are those of [`Nitro.Cookies.set_cookie!`](@ref).
"""
set_cookie!(app::App, res::Nitro.Response, name::String, value::Any; kwargs...) =
    Nitro.Core.set_cookie!(res, name, value; config=app.service.cookies[], kwargs...)
