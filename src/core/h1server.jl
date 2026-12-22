# ── Nitro's HTTP/1.1 server: the handle, its tasks and the connection loop (#1021 step 2) ───────
# Included into `module Core` by src/core.jl, after h1write.jl.
#
# `_listen_h1(pipeline, host, port; …)` serves a pipeline `setupmiddleware` built (the one `serve`
# builds: `_pipeline_for`) on Reseau, with Nitro's parser and write path. It is the server `serve`
# runs since #1021 step 9, in place of HTTP.jl's (#964, #967): replaced outright, with no keyword
# that selects either.
#
# The tasks are the #1017 spike's, each body a named struct that subtypes
# `Function`: `precompile` can name it, and `juliac --trim` compiles what `Task(f)` calls only when
# `f` is a `Function` (a plain struct left the spike's tasks out of the image, and the executable
# never listened, while the verifier's count FELL). Placement is HTTP.jl's and Nitro's
# (concurrency.instructions.md §2): the accept loop and each connection on `:interactive`, and one
# task per request on `:default`, unconditionally, which runs the pipeline and writes the response
# (#453). With `read_header_timeout` or `idle_timeout` set (the default), a third, one per server, on
# `:interactive`: the sweeper, which closes the connections past those timeouts once a second
# (`H1SweepTask`, #1068).
#
# Admission and lifecycle are `serve`'s (#1021 step 3): the `max_concurrent_requests` and
# `max_upgraded_connections` caps with their refusals and hand-backs, `handler_timeout`, the run's
# shutdown signal, the disconnect probe behind `cancel_reason(req)` (row 9, on the connection's
# socket), and the bounded drain `terminate` runs (`_shutdown_server`, through `_graceful_close` and
# `_force_close` below, ported from HTTP.jl 2.16's `close` and `forceclose`). The server takes the
# listener's slot in `serve`'s start-up order (`_listener_start`, src/core/lifecycle.jl), with
# `app.service.server[]` holding it, so the start-up hooks, the banner, `terminate` and the drain are
# the ones `serve` has always run.

# A running `_listen_h1` server, serving pipeline type `P`. `in_flight` and `upgraded` are the two
# admission counts (#298 and #376). Public as `Nitro.H1Server` (#1038), not exported; its fields
# other than `port` are internal.
"""
    Nitro.H1Server

The handle `serve(app; async = true)` returns: Nitro's running HTTP/1.1 server. Public, not
exported; name it qualified, for example in a typed field (`server::Nitro.H1Server`).

- `close(server)` drains it: it stops accepting, closes its idle connections and waits for the
  active ones to finish. Prefer [`terminate(app)`](@ref Nitro.terminate), which also runs the shutdown hooks and
  bounds the drain by `shutdown_timeout`.
- `isopen(server)` is `false` from the moment a shutdown begins.
- `wait(server)` returns once the server stops accepting.
- `server.port` is the port it bound, which is how code that serves on port `0` reads the
  ephemeral port.

Displaying it prints only the port and whether it is closing, never the pipeline and the secrets
it captures. The type has a parameter, the pipeline's type; `Nitro.H1Server` alone names every
server.
"""
mutable struct H1Server{P} <: Types.AbstractH1Server
    const listener::Reseau.TCP.Listener
    const pipeline::P
    const opts::H1Options
    const port::Int
    const conns::Set{H1Conn}
    const lock::ReentrantLock
    const accept_task::Base.RefValue{Task}
    const in_flight::Threads.Atomic{Int64}
    const upgraded::Threads.Atomic{Int64}
    @atomic closing::Bool
    # The sweeper (#1068): its task, assigned only when it runs (`_h1_swept`), and the repeating
    # `Timer` it parks on between ticks, which the stop path (`_h1_stop_sweeper!`) closes.
    const sweep_task::Base.RefValue{Task}
    const sweep_timer::Union{Nothing, Timer}
end

# The port and the state only: the pipeline captures the app's secrets (the rule `App`'s `show`
# follows). So displaying the handle `serve(async = true)` returns never prints them.
Base.show(io::IO, s::H1Server) = print(io, "H1Server(port = ", s.port, ", closing = ", (@atomic s.closing), ")")
Base.show(io::IO, ::MIME"text/plain", s::H1Server) = show(io, s)

# HTTP.jl's `isopen(::Server)`: false from the moment a shutdown begins.
Base.isopen(s::H1Server)::Bool = !(@atomic s.closing)

# HTTP.jl's `wait(::Server)`: until the accept loop ends, rethrowing its failure (a
# `TaskFailedException`, which `_shutdown_server` treats as expected).
Base.wait(s::H1Server)::Nothing = (wait(s.accept_task[]); nothing)

# The disconnect probe (#466, row 9) on Nitro's own connection: the `MSG_PEEK` on Reseau's socket.
# The request's token holds the socket itself (`CancelToken.peer`), so this is for a caller that
# holds the connection.
_peer_gone(c::H1Conn)::Bool = _peer_gone(c.tcp)

# `Threads.@spawn`'s steps, for a callable that is not a closure.
function _h1_spawn(f::Function, pool::Symbol)::Task
    task = Task(f)
    task.sticky = false
    Threads._spawn_set_thrpool(task, pool)
    schedule(task)
    return task
end

# A server task that failed: one log record, and in a trimmed image the value-free line (#846). Not
# `errormonitor`, whose printing a trimmed image cannot verify.
@noinline function _h1_task_failed(what::String, @nospecialize(err))::Nothing
    @error "Nitro: the HTTP/1.1 server's $(what) task failed" exception = (loggable(err), catch_backtrace())
    Types._trimmed_failure("the HTTP/1.1 server's " * what * " task", err)
    return nothing
end

struct H1AcceptTask{P} <: Function
    server::H1Server{P}
end
function (t::H1AcceptTask)()
    try
        _h1_accept_loop(t.server)
    catch err
        _h1_task_failed("accept", err)
        # A server that no longer accepts says so, and stops the kernel completing handshakes into a
        # backlog nobody reads, where clients would hang.
        @atomic t.server.closing = true
        try
            close(t.server.listener)
        catch
        end
        rethrow()
    end
    return nothing
end

struct H1ConnTask{P} <: Function
    server::H1Server{P}
    tcp::Reseau.TCP.Conn
end
(t::H1ConnTask)() = (_h1_serve_conn(t.server, t.tcp); nothing)

# ── The sweeper: `read_header_timeout` and `idle_timeout`, once a second (#1068) ────────────────
#
# The connection's task writes its head or idle deadline into `H1Conn.deadline_ns` instead of
# changing Reseau's timer heap (h1conn.jl, *Deadlines*). This task, one per server, on
# `:interactive` like the server's other two (concurrency.instructions.md §2), wakes every
# `_H1_SWEEP_S` and closes each connection past its deadline (`_h1_sweep!`). It holds no request
# and runs no user code: one pass over the open connections a second, under the server's lock.
#
# It parks on one plain repeating `Timer` (`H1Server.sweep_timer`), which the stop path closes:
# `terminate` ends it at once, and the `EOFError` a closed `Timer` raises in `wait` ends it quietly,
# at process exit too, where nothing is under `errormonitor` to print it (#772). Not a `Timer(cb)`
# waking an `Event`, as a janitor parks (concurrency §3): that callback's task would park on the
# same thread once a second as well, and a Ctrl-C landing there is lost (the heartbeat parks on a
# plain `Timer` too). A failed tick costs that tick: the first failure is logged, later ones are
# not, and the next tick runs.
#
# **A Ctrl-C that lands here stops the server.** This task parks on thread 1 once a second (the
# interactive thread at `N,1`, a default one at `N,0`), and an interrupt is thrown into the task
# that parked there last (#369), so it is often this one. Swallowing it, as a janitor does, ate
# the press, and the server ran on; rethrowing it reached `serve` only in a REPL, whose
# `task_done_hook` hands it on (#426), and was lost in a headless process (#372's item caught
# both). So it does what a failed accept loop does (`H1AcceptTask`): mark the server closing and
# close the listener. The accept loop then ends, the blocking `serve`'s `wait` returns, and its
# `finally` runs the shutdown, as for a press that landed in `serve` itself.
const _H1_SWEEP_S = 1.0

struct H1SweepTask{P} <: Function
    server::H1Server{P}
end

function (t::H1SweepTask)()
    s = t.server
    timer = s.sweep_timer::Timer
    logged = false
    try
        while true
            wait(timer)   # an `EOFError` once the stop path closes it
            (@atomic s.closing) && break
            try
                _h1_sweep!(s, Int64(time_ns()))
            catch err
                err isa InterruptException && rethrow()
                logged || _h1_sweep_failed(err)
                logged = true
            end
        end
    catch err
        if err isa InterruptException
            _h1_sweep_interrupted!(s)
        elseif !(err isa EOFError)
            _h1_task_failed("sweeper", err)
        end
    finally
        close(timer)
    end
    return nothing
end

# A Ctrl-C landed in the sweeper (above): stop accepting, as a failed accept loop does, so the task
# blocked in `serve` sees its server end and runs the shutdown.
@noinline function _h1_sweep_interrupted!(s::H1Server)::Nothing
    @atomic s.closing = true
    _h1_close_listener!(s)
    return nothing
end

@noinline function _h1_sweep_failed(@nospecialize(err))::Nothing
    @error "Nitro: a sweep of the HTTP/1.1 server's connection timeouts failed; it runs again every second, and further failures are not logged" exception = (loggable(err), catch_backtrace())
    Types._trimmed_failure("the HTTP/1.1 server's timeout sweep", err)
    return nothing
end

"""
    _h1_sweep!(server, now_ns) -> Int

Close each connection whose head or idle deadline (`H1Conn.deadline_ns`) is past `now_ns`, and return
how many. It reads the server's connections as `_h1_close_idle!` does, under the server's lock.

**Which connections it may close: those whose deadline field is non-zero and past, from any state
but `CLOSED`.** The field is what says no request is in progress: the loop writes it when it starts
waiting for a head (`NEW`, `IDLE`, or `ACTIVE` while it reads a pipelined request's head) or between
requests (`IDLE`), and zeroes it as soon as a head is read, before the connection becomes `ACTIVE`
for that request. So the handler, the body read and the response always
run with it at `0`, and a connection whose request arrives in the same tick is not touched. It
claims a connection by the drain's compare-and-swap to `CLOSED`, so the sweeper, the drain and the
connection's own loop (whose move to `ACTIVE`, once a head is read, finds `CLOSED` and returns)
agree on exactly one owner. After the claim the field is read again. If it changed, the loop moved
on between the two reads, and the claim is given back.

Then it sets an already-passed Reseau read deadline instead of closing the socket. The blocked read
fails exactly as a passed deadline fails it, so the connection's own loop answers it: a `408` and a
lingering close for a head, a quiet close for an idle wait. Those are the closes these timeouts
caused before #1068, by the same code.

One narrow race is left, and it is the one an exact deadline has too. A head that arrives after the
deadline has passed, in the microseconds between the claim and the second read, is closed (or
answered `408`) instead of served.
"""
function _h1_sweep!(s::H1Server, now_ns::Int64)::Int
    swept = 0
    lock(s.lock)
    try
        for c in s.conns
            d = @atomic :monotonic c.deadline_ns
            (d == 0 || now_ns < d) && continue
            state = @atomic c.state
            state == _H1_CLOSED && continue
            (@atomicreplace c.state state => _H1_CLOSED).success || continue
            if (@atomic :monotonic c.deadline_ns) != d
                @atomicreplace c.state _H1_CLOSED => state
                continue
            end
            try
                # An already-passed instant: Reseau marks the read expired and wakes it, the state its
                # own timer leaves when a deadline passes.
                _H1_TCP.set_read_deadline!(c.tcp, Int64(1))
            catch err
                # Closed underneath: its loop has ended, or is ending.
                err isa InterruptException && rethrow()
            end
            swept += 1
        end
    finally
        unlock(s.lock)
    end
    return swept
end

# Stop the sweeper and wait for it: its tick is one pass over the connections, so the wait is short.
# The callers have set `closing` first. A no-op when it never ran, or already stopped. The task
# catches everything it raises (above), so the wait does not throw.
function _h1_stop_sweeper!(s::H1Server)::Nothing
    isassigned(s.sweep_task) || return nothing
    close(s.sweep_timer::Timer)
    wait(s.sweep_task[])
    return nothing
end

# A request's admission (`nothing` with no cap) and its armed deadline (`nothing` without
# `handler_timeout`), carried together: one concrete type, so the request's own type is the only
# union the hand-off splits on (two of them would make eight specializations, past what the compiler
# splits, and the call dynamic).
struct _H1Lifecycle
    adm::Nullable{_Admission}
    deadline::Nullable{CancelToken}
    peer::_H1Peer
end

struct H1RequestTask{P, Q} <: Function
    server::H1Server{P}
    conn::H1Conn
    req::Q
    rq::_H1Request
    life::_H1Lifecycle
end
(t::H1RequestTask)()::Bool = _h1_handle(t.server.pipeline, t.conn, t.req, t.rq, t.server.opts, t.life)

"""
    _listen_h1(pipeline, host, port; timeouts, limits, max_body_bytes, rejection_headers,
               max_concurrent_requests, max_upgraded_connections, handler_timeout_ns,
               shutting_down, reuseaddr, backlog, route_caps, spool_dir) -> H1Server

Bind `host:port` (`0` for an ephemeral port) and serve `pipeline` on it. Internal; `serve` is the
form that runs its lifecycle around it (`_listener_start`, src/core/lifecycle.jl). The keywords and their defaults are `serve`'s: `H1Timeouts()`, the parser's
`HTTP1Limits()`, `DEFAULT_MAX_BODY_BYTES` (`0` for no cap), no rejection headers, no request cap,
no WebSocket budget, no handler deadline (`0` each), a shutdown signal that never fires,
`reuseaddr` off on Windows, HTTP.jl's backlog of 128. `keepalive`, internal and not a `serve`
keyword, is the TCP keepalive set on each accepted connection (`H1Options`), Go's by default.
`route_caps` finds a route's own body cap (`_route_caps`, #1026), off by default, and `spool_dir` is
where a streamed body's files go.
"""
function _listen_h1(pipeline::P, host::AbstractString, port::Integer;
                    timeouts::H1Timeouts = H1Timeouts(), limits::HTTP1Limits = HTTP1Limits(),
                    max_body_bytes::Integer = DEFAULT_MAX_BODY_BYTES,
                    rejection_headers::Vector{Pair{String,String}} = Pair{String,String}[],
                    max_concurrent_requests::Integer = 0, max_upgraded_connections::Integer = 0,
                    handler_timeout_ns::Integer = 0,
                    shutting_down::Constants.ShutdownSignal = Constants.NEVER_SHUTTING_DOWN,
                    reuseaddr::Bool = !Sys.iswindows(), backlog::Integer = 128,
                    keepalive::NTuple{3,Int} = _H1_KEEPALIVE,
                    route_caps::H1RouteCaps = _NO_ROUTE_CAPS,
                    spool_dir::SpoolDir = SpoolDir()) where {P}
    max_body_bytes >= 0 || throw(ArgumentError("max_body_bytes must be >= 0 (0 = no cap)"))
    (max_concurrent_requests >= 0 && max_upgraded_connections >= 0 && handler_timeout_ns >= 0) ||
        throw(ArgumentError("max_concurrent_requests, max_upgraded_connections and " *
                            "handler_timeout_ns must be >= 0 (0 = off)"))
    opts = H1Options(timeouts, limits, Int64(max_body_bytes), rejection_headers,
                     Int64(max_concurrent_requests), Int64(max_upgraded_connections),
                     Int64(handler_timeout_ns), shutting_down, keepalive, route_caps, spool_dir)
    return _h1_start(pipeline, String(host), Int(port), opts, reuseaddr, Int(backlog))
end

# Whether a listen failed because the address is taken: EADDRINUSE from the bind, bare or wrapped in
# Reseau's `HostResolvers.OpError`, the one errno HTTP.jl's `_is_address_in_use_systemerror` checks.
function _h1_address_in_use(@nospecialize(err))::Bool
    inner = err isa Reseau.HostResolvers.OpError ? err.err : err
    return inner isa Base.SystemError && Int(inner.errnum) == Int(Base.Libc.EADDRINUSE)
end

# The positional form, for a caller that wants no keyword call (a trimmed entry point).
function _h1_start(pipeline::P, host::String, port::Int, opts::H1Options, reuseaddr::Bool, backlog::Int) where {P}
    address = occursin(':', host) && !startswith(host, '[') ? string('[', host, "]:", port) : string(host, ':', port)
    listener = try
        _H1_TCP.listen("tcp", address; backlog, reuseaddr)
    catch err
        # A port already in use is `Nitro.AddressInUseError` (#1049 step 2; HTTP.jl's own type
        # until then), so an app catches it by type. Reseau reports it as an `OpError` around the
        # bind's `SystemError` (pinned in test/reseau_internals_contract_tests.jl). Anything else
        # propagates as Reseau raised it.
        _h1_address_in_use(err) && throw(Errors.AddressInUseError(address))
        rethrow()
    end
    # Narrowed to the concrete address types: `addr` is declared to return the abstract `SocketAddr`,
    # whose `port` a trimmed image cannot read.
    bound = _H1_TCP.addr(listener)
    actual = bound isa _H1_TCP.SocketAddrV4 ? Int(bound.port) :
             bound isa _H1_TCP.SocketAddrV6 ? Int(bound.port) : port
    swept = _h1_swept(opts.timeouts)
    server = H1Server{P}(listener, pipeline, opts, actual, Set{H1Conn}(), ReentrantLock(), Ref{Task}(),
                         Threads.Atomic{Int64}(0), Threads.Atomic{Int64}(0), false, Ref{Task}(),
                         swept ? Timer(_H1_SWEEP_S; interval = _H1_SWEEP_S) : nothing)
    server.accept_task[] = _h1_spawn(H1AcceptTask{P}(server), :interactive)
    swept && (server.sweep_task[] = _h1_spawn(H1SweepTask{P}(server), :interactive))
    return server
end

# ── Shutdown: HTTP.jl 2.16's `close` and `forceclose` (http_server.jl, MIT) ─────────────────────
#
# `_shutdown_server` (src/context.jl) bounds these two exactly as it bounds HTTP.jl's, so the order,
# the timeouts and the log records of a `terminate` are the same for both servers.

function _h1_close_listener!(s::H1Server)::Nothing
    try
        close(s.listener)
    catch err
        err isa InterruptException && rethrow()
    end
    return nothing
end

# HTTP.jl `_close_idle_conns!`: close the connections between requests, and those that have sent no
# complete head for more than 5 s since the accept (`NEW`); leave the active ones to finish. `true`
# once no connection is left. A closed connection leaves the set when its own task ends, which the
# close makes happen (its read fails), so the drain polls.
#
# Each close is claimed first, by a compare-and-swap to `_H1_CLOSED` (#1027): a connection that has
# just answered and is going idle as the drain starts is claimed back by its own loop, which then
# closes it with a lingering close (`_h1_conn_loop`), so exactly one of the two closes it. What the
# drain closes was idle with nothing buffered, so a plain close loses nothing.
function _h1_close_idle!(s::H1Server)::Bool
    now_s = floor(Int64, time())
    lock(s.lock)
    try
        isempty(s.conns) && return true
        for c in s.conns
            state = @atomic c.state
            closable = state == _H1_IDLE || (state == _H1_NEW && c.accepted_s < now_s - _H1_NEW_GRACE_S)
            if closable && (@atomicreplace c.state state => _H1_CLOSED).success
                try
                    close(c.tcp)
                catch err
                    err isa InterruptException && rethrow()
                end
            end
        end
        return isempty(s.conns)
    finally
        unlock(s.lock)
    end
end

# The graceful half (HTTP.jl `close(::Server)`): stop accepting (the listener first, so the port is
# free at once), wait for the accept loop to end, then close idle connections until none is left,
# polling from 1 ms, doubling up to 0.5 s. An active connection finishes its response and then
# closes, since its loop reads `closing` before the next request; a request arriving on it is never
# read. `_shutdown_server` bounds the wait.
function AppContext._graceful_close(s::H1Server)::Nothing
    @atomic s.closing = true
    _h1_close_listener!(s)
    # The drain closes idle connections now, and `NEW` ones after its grace: the sweeper has nothing
    # left to enforce.
    _h1_stop_sweeper!(s)
    wait(s)
    poll_s = 0.001
    while true
        _h1_close_idle!(s) && break
        sleep(poll_s)
        poll_s < 0.5 && (poll_s = min(poll_s * 2, 0.5))
    end
    _close_spool_dir!(s.opts.spool_dir)
    return nothing
end

# The forced half (HTTP.jl `forceclose`): stop accepting and close every connection, requests in
# progress included. A handler blocked on its own socket unwinds; one blocked elsewhere runs on, and
# `_shutdown_server` does not wait for it.
function AppContext._force_close(s::H1Server)::Nothing
    @atomic s.closing = true
    _h1_close_listener!(s)
    _h1_stop_sweeper!(s)
    lock(s.lock)
    try
        for c in s.conns
            try
                close(c.tcp)
            catch err
                err isa InterruptException && rethrow()
            end
            stream = @atomic c.stream
            stream === nothing || _stream_abandon!(stream)
        end
    finally
        unlock(s.lock)
    end
    # Also what a handler that runs on still holds: nothing of a stopped server stays on disk (#1026).
    _close_spool_dir!(s.opts.spool_dir)
    wait(s)
    return nothing
end

"""
    close(server::H1Server)

Drain the server, as `HTTP.close` drains HTTP.jl's: stop accepting, close the connections waiting
for their next request, and wait for the active ones to finish their response. Unbounded in time;
`terminate` runs it under `shutdown_timeout` (`_shutdown_server`), and force-closes what is left.
"""
Base.close(s::H1Server)::Nothing = AppContext._graceful_close(s)

# The connections being served, for a caller (a test, a workload) waiting for them to end.
function _h1_open_connections(s::H1Server)::Int
    lock(s.lock)
    try
        return length(s.conns)
    finally
        unlock(s.lock)
    end
end

@noinline _h1_accept_failed(@nospecialize(err))::Nothing =
    (@error "Nitro: the HTTP/1.1 server's accept failed; retrying" exception = loggable(err) maxlog = 10; nothing)

# HTTP.jl `_serve_listener!`: a failed accept (`EMFILE` above all) backs off from 5 ms, doubling up
# to 1 s, and a closed listener ends the loop.
function _h1_accept_loop(s::H1Server{P})::Nothing where {P}
    backoff = 0.005
    while true
        tcp = try
            _H1_TCP.accept(s.listener)
        catch err
            err isa InterruptException && rethrow()
            ((@atomic s.closing) || !isopen(s.listener) || err isa Reseau.IOPoll.NetClosingError ||
             err isa EOFError) && return nothing
            # As HTTP.jl: a `SystemError` (EMFILE above all) is logged and retried after the
            # back-off; anything else ends the loop, and the accept task reports it.
            err isa SystemError || rethrow()
            _h1_accept_failed(err)
            sleep(backoff)
            backoff = min(2 * backoff, 1.0)
            continue
        end
        backoff = 0.005
        _h1_spawn(H1ConnTask{P}(s, tcp), :interactive)
    end
end

@noinline _h1_keepalive_failed(@nospecialize(err))::Nothing =
    (@debug "Nitro: TCP keepalive could not be set; the connection is served without it" exception = loggable(err) maxlog = 1; nothing)

# The connection's TCP keepalive (`Constants.H1_KEEPALIVE_*`, Go's 15 s / 15 s / 9), best effort as
# Go's `newTCPConn` sets it: a platform that lacks a knob (Reseau surfaces the kernel's
# `SystemError`), or a refused value, leaves the connection served on the kernel's timing, and says
# so once at `@debug`. `true` when it was set. Reseau's `TCP.set_keepalive!` is public API.
function _h1_keepalive!(tcp::Reseau.TCP.Conn, (idle, interval, count)::NTuple{3,Int})::Bool
    try
        _H1_TCP.set_keepalive!(tcp; idle_secs = idle, interval_secs = interval, count = count)
        return true
    catch err
        err isa InterruptException && rethrow()
        _h1_keepalive_failed(err)
        return false
    end
end

# One connection, from accept to close.
function _h1_serve_conn(s::H1Server{P}, tcp::Reseau.TCP.Conn)::Nothing where {P}
    registered = false
    conn = nothing
    try
        # Before the connection is registered, so whoever finds it in `s.conns` finds it set.
        _h1_keepalive!(tcp, s.opts.keepalive)
        c = H1Conn(tcp)
        conn = c
        lock(s.lock)
        try
            push!(s.conns, c)
            registered = true
        finally
            unlock(s.lock)
        end
        (@atomic s.closing) && return nothing
        _h1_conn_loop(s, c)
    catch err
        err isa InterruptException && rethrow()
        # A peer that went away, a deadline that passed: the connection ends, quietly. Anything
        # else is a fault in this loop, and says so.
        (_h1_peer_gone(err) || _h1_timed_out(err)) ||
            _h1_task_failed("connection", err)
    finally
        if registered
            lock(s.lock)
            try
                delete!(s.conns, conn::H1Conn)
            finally
                unlock(s.lock)
            end
        end
        try
            close(tcp)
        catch err
            err isa InterruptException && rethrow()
        end
    end
    return nothing
end

"""
    _h1_conn_loop(server, conn)

HTTP.jl 2.16's `_serve_h1_conn!`, over Nitro's parser and write path:

1. the head deadline, then the head (`parse_request_head!`); a refusal answers its status and
   closes, a passed deadline answers `408`, a stream that ends inside the head `400`, and one that
   ends before the connection's first byte closes with no response (#1089);
2. the request (`_h1_request!`): admission, the body, the request on a task of its own;
3. the deadlines cleared; the connection closes if the request or the response says so, or the
   server is closing, with a lingering close (#1027): the client may have sent more already;
4. the idle deadline, and the next request: bytes already buffered (a pipelined request) are the
   next request's, read without waiting, and the connection never goes `IDLE` in between.
"""
function _h1_conn_loop(s::H1Server{P}, c::H1Conn)::Nothing where {P}
    opts = s.opts
    t = opts.timeouts
    cap = _h1_head_capacity(opts.limits)
    while true
        if @atomic s.closing
            # Input already read and not served (a request that arrived as the drain began) is
            # never served; the response before it is not lost to a reset (#1027).
            c.lo <= c.hi && _h1_close_lingering!(c)
            return nothing
        end
        _h1_header_deadline!(c, t)
        head = try
            # A peer that closes before its first byte sent no request, so it gets no 400 (#1089,
            # HTTP.jl#1576): a TCP health check, an unused preconnect, a port scan. Only a
            # connection's first head can arrive here with nothing buffered: every later one was
            # read by the idle wait below, which already ends quietly on a zero-byte read. Under
            # the head deadline, so a peer that stays silent is still answered 408.
            c.lo > c.hi && _h1_fill!(c, cap) == 0 && return nothing
            _h1_read_head!(c, opts.limits)
        catch err
            _h1_timed_out(err) || rethrow()
            _h1_write_error!(c, 408)
            return nothing
        end
        # The head is in (or refused): out of the sweep before the connection is `ACTIVE`, so a
        # non-zero deadline always means a head or an idle wait, never a request (#1068).
        _h1_swept(t) && _h1_set_swept!(c, Int64(0))
        # The drain closed this connection as idle while its head arrived, or the sweeper timed it
        # out: the socket is gone, or its read deadline has passed.
        (@atomicswap c.state = _H1_ACTIVE) == _H1_CLOSED && return nothing
        if head isa _H1Abort
            _h1_write_error!(c, head.status)
            return nothing
        end
        keep = _h1_request!(s, c, head)
        _h1_clear_deadlines!(c, t)
        # A close the client did not ask to wait for (`Connection: close`, HTTP/1.0, a response that
        # closes): it may have pipelined more. A refusal has lingered already, and a peer that left
        # skips it (`quiet_close`).
        keep || (_h1_close_lingering!(c); return nothing)
        # The drain began while this request was served: close, still `ACTIVE`, so the drain waits
        # for the lingering close instead of closing the socket under it.
        (@atomic s.closing) && (_h1_close_lingering!(c); return nothing)
        # A pipelined request already buffered is in progress: straight to its head, never `IDLE`
        # (the drain closes an `IDLE` connection at once, which would reset it).
        c.lo <= c.hi && continue
        # Idle FIRST, then the closing check: the drain sets `closing` and then reads the state, so
        # one of the two always sees the other (both seq_cst), and no connection going idle is
        # missed. If the drain began in between, claim the connection back: if the claim fails the
        # drain is closing it, idle with nothing buffered; if it succeeds, the lingering close.
        @atomic c.state = _H1_IDLE
        if @atomic s.closing
            (@atomicreplace c.state _H1_IDLE => _H1_ACTIVE).success && _h1_close_lingering!(c)
            return nothing
        end
        _h1_shrink!(c)
        _h1_idle_deadline!(c, t)
        if c.lo > c.hi
            n = try
                _h1_fill!(c, cap)
            catch err
                (_h1_peer_gone(err) || _h1_timed_out(err)) || rethrow()
                return nothing
            end
            n <= 0 && return nothing
        end
    end
end

"""
    _h1_request!(server, conn, head) -> Bool

One accepted head, as the HTTP.jl-era `stream_handler` served it:

1. the handler's clock starts (`handler_timeout`, #661), before the body read, as the HTTP.jl-era `stream_handler`'s
   does, so a trickled body cannot push the deadline out;
2. the request slot (`max_concurrent_requests`, #298), taken BEFORE the body is read, which is what
   bounds the bodies held at once; over the cap the request is answered `503` and the connection
   closes;
3. the body deadline, then the body, whole, under its route's `max_body_bytes` or the server's
   (`_h1_body_rule`, #1026; `413`, the slot given back
   first, #894), chunked included, with `100 Continue` when asked for. On a `stream_body` route only
   the declared length is checked: the handler reads the body (src/core/streambody.jl);
4. the request (`_transport_request`, with the peer IP and the socket for the disconnect probe),
   its admission under `max_upgraded_connections` (the state's `admission`, #376) and its eager token
   under `handler_timeout`, then the request on a task of its own, which runs the pipeline and
   writes the response;
5. the slot given back once the response is written (exactly once: `_release_request_slot!`).

Returns whether the connection stays open. With every cap off (`serve`'s default) step 1 and 2 are
one branch each on an `Int64`, and nothing is allocated for them.
"""
function _h1_request!(s::H1Server{P}, c::H1Conn, head::HTTP1Head)::Bool where {P}
    opts = s.opts
    started_ns = opts.handler_timeout_ns > 0 ? time_ns() : zero(UInt64)
    # Allocated BEFORE the slot is taken, so nothing stands between the acquire and the `try`.
    adm = _h1_capped(opts) ? _Admission(false, s.in_flight, s.upgraded, opts.max_upgraded_connections, false) :
                             nothing
    if opts.max_concurrent_requests > 0
        if !_try_acquire_slot!(s.in_flight, opts.max_concurrent_requests)
            _h1_reject_over_capacity!(c, head, opts)
            return false
        end
        @atomic (adm::_Admission).held = true
    end
    try
        limit, streams = _h1_body_rule(head, opts)
        stream = streams ? _h1_streamed_body(c, head, opts, limit) : nothing
        # A streamed body's clock starts at its first read (`_stream_begin!`).
        stream === nothing && _h1_body_deadline!(c, opts.timeouts)
        # Every refusal below gives the slot back BEFORE it writes: the answer and the lingering close
        # after it (up to `Constants.H1_LINGER_NS`, #1027) hold no body, and under HTTP.jl's server (before #1021 step 9) the slot
        # is already free when HTTP.jl writes its 400 or 408 (the HTTP.jl-era `stream_handler`'s `finally` runs
        # first), as it is before a 413's swallow (#894).
        body = try
            stream === nothing ? _h1_read_body!(c, head, opts, limit) : Types.EMPTY_BODY
        catch err
            _h1_timed_out(err) || rethrow()
            adm === nothing || _release_request_slot!(adm)
            _h1_write_error!(c, 408)
            return false
        end
        if body isa _H1Abort
            adm === nothing || _release_request_slot!(adm)
            if body.status == 413
                _h1_reject_oversized!(c, head, opts, limit, body.drain)
            else
                _h1_write_error!(c, body.status)
            end
            return false
        end
        req = if stream === nothing
            trailers = head.framing == HTTP1_FRAMING_CHUNKED ? _h1_take_trailers!(c) : nothing
            _transport_request(head.method, head.target, head.headers, trailers, body, head.host,
                               head.major, head.minor, head.close)
        else
            _streamed_request(head.method, head.target, head.headers, head.host, head.major, head.minor,
                              head.close)
        end
        st = _state(req)
        stream === nothing || (st.stream = stream)
        st.ip = c.ip
        # The socket for a cancellation token's disconnect probe, the request's end (`_cancel_state`,
        # `_ended`), and the connection for a WebSocket upgrade: one field, written once.
        peer = _H1Peer(c, c.tcp)
        st.peer = peer
        # Only the WebSocket branch reads it, and only a WebSocket budget gives it work (#376).
        if opts.max_upgraded_connections > 0
            a = adm::_Admission
            a.body_buffered = Types._holds_body(req)
            st.admission = a
        end
        deadline = opts.handler_timeout_ns > 0 ?
            _arm_deadline!(req, peer, opts.shutting_down, started_ns + UInt64(opts.handler_timeout_ns)) :
            nothing
        c.requests += 1
        stream === nothing &&
            return _h1_run_request!(s, c, req, _H1Request(head), _H1Lifecycle(adm, deadline, peer))
        @atomic c.stream = stream
        try
            return _h1_run_request!(s, c, req, _H1Request(head), _H1Lifecycle(adm, deadline, peer))
        finally
            @atomic c.stream = nothing
        end
    finally
        adm === nothing || _release_request_slot!(adm)
    end
end

# The body of a request to a `stream_body` route, left on the connection for its handler (#1026), or
# `nothing` for the ordinary read: no body bytes are coming, or the declared length is over the cap,
# which that read refuses.
function _h1_streamed_body(c::H1Conn, head::HTTP1Head, opts::H1Options,
                           limit::Int64)::Nullable{Types.StreamedBody}
    declared = head.content_length
    chunked = head.framing == HTTP1_FRAMING_CHUNKED
    chunked || (declared > 0 && !(limit > 0 && declared > limit)) || return nothing
    return Types.StreamedBody(c, opts.spool_dir, opts.limits, chunked, chunked ? zero(Int64) : declared,
                              limit, opts.timeouts.read_ns, head.expect_continue)
end

# The request on a task of its own (`:default`), as HTTP.jl-era `parallel_stream_handler` runs it, and the
# connection waits for it: requests on one connection are answered in order.
function _h1_run_request!(s::H1Server{P}, c::H1Conn, req::Q, rq::_H1Request, life::_H1Lifecycle)::Bool where {P, Q}
    task = _h1_spawn(H1RequestTask{P, Q}(s, c, req, rq, life), :default)
    return fetch(task)::Bool
end

"""
    _h1_handle(pipeline, conn, req, rq, opts, life) -> Bool

The request's task: the pipeline, then the write, on this task (#453). A pipeline that throws
(no error boundary: `serve(catch_errors = false)`) is logged as the HTTP.jl-era `stream_handler`'s
`_report_escaped!` logs it and answered `500`, and the connection closes. A write that fails
because the peer left ends the connection quietly. (HTTP.jl's server answered `400` for an
`HTTP.ParseError`, which its own request reader threw. Here the request was read by Nitro's parser
before the pipeline ran, and nothing in `src/` calls a function of HTTP.jl that throws one, so the
branch went in #1049 step 2.)

Under `handler_timeout` the deadline is disarmed when the pipeline returns, and a late return is
still answered with what it produced (#661), as the HTTP.jl-era `stream_handler` did. Under a request cap, a
streaming body with no declared length hands its slot back before its write
(`_releases_slot_early`, #298).
"""
function _h1_handle(pipeline::P, c::H1Conn, req::Q, rq::_H1Request, opts::H1Options,
                    life::_H1Lifecycle)::Bool where {P, Q}
    adm = life.adm
    deadline = life.deadline
    stream = @atomic c.stream       # a body the handler reads (#1026)
    # A request that asks to upgrade keeps a copy of its head, made before any middleware runs: what
    # the handshake is checked against (`_ws_head_request`). On this task, not the connection's, and
    # only for such a request, so every other request pays one header scan.
    Messages.hasheader(req, "Upgrade") && (c.ws_head = _ws_snapshot(req))
    try
        result = try
            pipeline(req)
        catch err
            err isa InterruptException && rethrow()
            # A WebSocket's close is not logged, as under HTTP.jl's server (before #1021 step 9) (`_report_escaped!`).
            # A streamed body's failure is the client's (#1026), and reaches here with
            # `catch_errors = false`: its own status, and no record a client could write at will.
            of_client = err isa Errors.BodyReadError
            err isa WebSockets.WebSocketError || of_client || _h1_report_escaped(err)
            # The slot first, as under HTTP.jl's server (before #1021 step 9), where it is free before HTTP.jl writes the 500.
            adm === nothing || _release_request_slot!(adm)
            stream === nothing || _stream_seal!(stream)
            # A connection a WebSocket took gets nothing more written on it.
            c.upgraded || _h1_write_error!(c, of_client ? Errors.body_read_status(err) : 500)
            return false
        end
        # The handler is done (#661): no `:timeout` after this point.
        deadline === nothing || _deadline_returned!(deadline, req)
        # A WebSocket took the connection (#1021 step 5): its handshake, and its session, were the
        # response. Nothing more is written, and the connection closes.
        c.upgraded && return false
        # What the handler did not read is not the next request: the response ends the connection.
        stream === nothing || _stream_seal!(stream) || (rq = _H1Request(rq.is_head, rq.http10, rq.close, true))
        return try
            if !(result isa Response)
                _h1_send!(nothing, c, rq, opts)
            elseif adm === nothing || (stream !== nothing && _stream_owns_files(stream))
                # Not early (`_h1_send_admitted!`) while files are on disk: the slot is what bounds them.
                _h1_send!(result, c, rq, opts)
            else
                _h1_send_admitted!(result, c, rq, opts, adm)
            end
        catch err
            err isa InterruptException && rethrow()
            gone = _h1_peer_gone(err)
            # A peer that left sends nothing more: the close needs no lingering (#1027).
            gone && (c.quiet_close = true)
            (gone || _h1_timed_out(err)) || _h1_report_escaped(err)
            false
        end
    finally
        # A pipeline that threw skipped `_deadline_returned!`; disarm here too, so a token a task
        # still holds never reads `:timeout` afterwards. Idempotent, and only with a deadline.
        deadline === nothing || _disarm_deadline!(deadline)
        # After the write, since the response may have been read from one of them.
        if stream !== nothing
            _stream_seal!(stream)
            _stream_release!(stream)
        end
        # A `cancel_token(req)` a task still holds reads `:completed` from now on, on every path,
        # as an `internalrequest`'s does (#662): this request has no `HTTP.Stream` whose
        # `write_closed` would say so, and its peer's `ended` does instead (`_ended`).
        # One made after it, by a task that asks only then, is born ended for the same reason: the
        # socket the probe would ask is the connection's, which carries the next request now, and
        # under HTTP.jl's server (before #1021 step 9) such a token reads its stream's `write_closed`. No lookup in the request's state or
        # write here: a release store on the request's own peer.
        @atomic :release life.peer.ended = true
    end
end

# ── A WebSocket on Nitro's loop (#1021 step 5) ─────────────────────────────────────────────────
#
# `_upgrade_websocket!` (src/core/transport.jl) takes the connection through these, as it takes an
# `HTTP.Stream` under HTTP.jl's server (before #1021 step 9). They run on the request's task while the connection's task waits for
# it, so the connection is the handler's alone.

# The head as the client sent it: a copy, as HTTP.jl's `stream.message` was the head it parsed.
_ws_snapshot(req::Request)::Request =
    _transport_request(req.method, req.target, copy(req.headers), nothing, Types.EMPTY_BODY, req.host,
                       0x01, 0x01, false)
_ws_head_request(c::H1Conn)::Request = c.ws_head

# The handshake's answer goes straight to the socket, and the loop writes nothing after it; the
# connection closes without lingering once the handler returns (the close handshake, or the refusal,
# was the end of the exchange).
function _ws_commit!(c::H1Conn, ::Int, bytes::Vector{UInt8})::Reseau.TCP.Conn
    c.upgraded = true
    c.quiet_close = true
    write(c.tcp, bytes)
    return c.tcp
end

# The bytes the loop had already read past the head: the client's first frames, when it sent them
# with the handshake.
function _ws_buffered!(c::H1Conn)::Vector{UInt8}
    c.lo > c.hi && return UInt8[]
    buffered = c.buf[c.lo:c.hi]
    c.lo = c.hi + 1
    return buffered
end

# The body read deadline the loop armed stays armed through the handler, which for a WebSocket is
# the session: clear it now.
function _ws_clear_deadlines!(c::H1Conn)::Nothing
    try
        _H1_TCP.set_deadline!(c.tcp, Int64(0))
    catch err
        err isa InterruptException && rethrow()
    end
    return nothing
end

# The handler's deadline bounds the handshake, not the session (#661). Under `serve`,
# `_websocket(state)` reads the 101 off the stream; the loop's token has no stream, so the deadline
# is disarmed here, and `_deadline_returned!` then sees none.
function _ws_disarm_deadline!(req::Request, ::H1Conn)::Nothing
    state = _state(req).cancel
    state === nothing || _disarm_deadline!(state)
    return nothing
end

# The write under a request cap: a streaming body with no declared length (an `SSEStream`) gives its
# slot back before a write that can last as long as the client stays connected (#298,
# `_send_response!`'s rule, and only for a response that carries a body). A streamed file declares
# its length and keeps its slot until its last chunk is written, as under HTTP.jl's server (before #1021 step 9) (#1021 step 4).
function _h1_send_admitted!(produced::Response, c::H1Conn, rq::_H1Request, opts::H1Options,
                            adm::_Admission)::Bool
    !rq.is_head && _h1_body_allowed(produced.status) && _releases_slot_early(produced) &&
        _release_request_slot!(adm)
    return _h1_send!(produced, c, rq, opts)
end

# `_report_escaped!`'s record, for a failure that left the pipeline or the write: once, as
# `loggable(err)`, never the live exception (#613), and the value-free line in a trimmed image
# (#846). Called from inside the `catch`, so `catch_backtrace()` is the failure's. Not inlined, and
# not specialized on the caught value, so the request task's own code stays free of dynamic calls.
@noinline function _h1_report_escaped(@nospecialize(err))::Nothing
    @error("Request failed outside the error handler", exception = (loggable(err), catch_backtrace()))
    Types._trimmed_failure("a request", err)
    return nothing
end

# The same record with whether the response's head was already on the wire, as `_report_escaped!`
# writes it: a streamed body that failed (`_h1_send_streamed!`, #1021 step 4).
@noinline function _h1_report_escaped(@nospecialize(err), head_sent::Bool)::Nothing
    @error("Request failed outside the error handler", exception = (loggable(err), catch_backtrace()),
           head_sent = head_sent)
    Types._trimmed_failure("a request", err)
    return nothing
end

# The response body types `Types.with_body` dispatches over: the members of `Messages.Body`.
const _H1_BODY_TYPES = (String, Vector{UInt8}, EmptyBody, RangeBody, Types.StreamedFileBody,
                        Types.SSEBody, Types.StreamBody)

"""
    _precompile_h1(::Type{P}) -> Bool

Compile, without running, what `_listen_h1` runs for pipeline type `P`: the accept, connection and
request tasks, the connection loop, the request's admission, the write for every body type, and
the drain. `false`, as `precompile`
returns, when a signature no longer applies. Called by Nitro's own workload for the default shape
(src/precompile.jl, beside a live round trip, `_h1_precompile_workload`) and by the public
`precompile_server(app; …)` for an app's own pipeline type (#1021 step 7).
"""
function _precompile_h1(::Type{P})::Bool where {P}
    ok = precompile(Tuple{H1AcceptTask{P}})
    ok &= precompile(_h1_accept_loop, (H1Server{P},))
    ok &= precompile(Tuple{H1ConnTask{P}})
    ok &= precompile(_h1_serve_conn, (H1Server{P}, Reseau.TCP.Conn))
    ok &= precompile(_h1_keepalive!, (Reseau.TCP.Conn, NTuple{3,Int}))
    ok &= precompile(_h1_conn_loop, (H1Server{P}, H1Conn))
    ok &= precompile(_h1_start, (P, String, Int, H1Options, Bool, Int))
    ok &= precompile(_h1_request!, (H1Server{P}, H1Conn, HTTP1Head))
    ok &= precompile(_h1_route_rule, (H1RouteCaps, HTTP1Head, Int64))
    ok &= precompile(_h1_run_request!, (H1Server{P}, H1Conn, Request, _H1Request, _H1Lifecycle))
    ok &= precompile(Tuple{H1RequestTask{P, Request}})
    ok &= precompile(_h1_handle, (P, H1Conn, Request, _H1Request, H1Options, _H1Lifecycle))
    ok &= precompile(_h1_send!, (Nothing, H1Conn, _H1Request, H1Options))
    ok &= precompile(_h1_send!, (Response, H1Conn, _H1Request, H1Options))
    ok &= precompile(_h1_send_admitted!, (Response, H1Conn, _H1Request, H1Options, _Admission))
    for B in _H1_BODY_TYPES
        ok &= precompile(_h1_send_body!, (B, Response, H1Conn, _H1Request, H1Options))
    end
    # The lingering close (#1027), and the drain `terminate` runs, through the handle
    # (`_shutdown_server`).
    ok &= precompile(_h1_close_lingering!, (H1Conn,))
    ok &= precompile(_h1_close_idle!, (H1Server{P},))
    ok &= precompile(AppContext._graceful_close, (H1Server{P},))
    ok &= precompile(AppContext._force_close, (H1Server{P},))
    # The sweeper (#1068): its task, a tick, and its stop.
    ok &= precompile(Tuple{H1SweepTask{P}})
    ok &= precompile(_h1_sweep!, (H1Server{P}, Int64))
    ok &= precompile(_h1_sweep_interrupted!, (H1Server{P},))
    ok &= precompile(_h1_stop_sweeper!, (H1Server{P},))
    return ok
end
