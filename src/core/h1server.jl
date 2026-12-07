# ── Nitro's HTTP/1.1 server: the handle, its tasks and the connection loop (#1021 step 2) ───────
# Included into `module Core` by src/core.jl, after h1write.jl.
#
# `_listen_h1(pipeline, host, port; …)` serves a pipeline `setupmiddleware` built (the one `serve`
# builds: `_pipeline_for`) on Reseau, with Nitro's parser and write path. **It is reachable only
# from tests and bench/, never from `serve`**, until #1021 step 9 switches `serve` over; that is not
# an opt-in keyword, since no application can select it.
#
# The tasks are the spike's (bench/spike_server/), each body a named struct that subtypes
# `Function`: `precompile` can name it, and `juliac --trim` compiles what `Task(f)` calls only when
# `f` is a `Function` (a plain struct left the spike's tasks out of the image, and the executable
# never listened, while the verifier's count FELL). Placement is HTTP.jl's and Nitro's
# (concurrency.instructions.md §2): the accept loop and each connection on `:interactive`, and one
# task per request on `:default`, unconditionally, which runs the pipeline and writes the response
# (#453).
#
# What this handle does NOT do yet, and #1021 step 3 adds: the `max_concurrent_requests` and
# `max_upgraded_connections` caps, `handler_timeout`, the shutdown signal and the disconnect probe
# behind `cancel_reason(req)` (row 9, onto `H1Conn`), the graceful drain and `terminate`, and the
# listener's slot in `serve`'s start-up order with `app.service.server[]` holding this handle.
# `close` here stops accepting and closes idle connections; an active one finishes its response.

"""
    H1Server{P}

A running `_listen_h1` server, serving pipeline type `P`. `close` stops it accepting and closes
its idle connections; `port` is the port it bound.
"""
mutable struct H1Server{P}
    const listener::Reseau.TCP.Listener
    const pipeline::P
    const opts::H1Options
    const port::Int
    const conns::Set{H1Conn}
    const lock::ReentrantLock
    const accept_task::Base.RefValue{Task}
    @atomic closing::Bool
end

Base.show(io::IO, s::H1Server) = print(io, "H1Server(port = ", s.port, ", closing = ", (@atomic s.closing), ")")
Base.isopen(s::H1Server) = !(@atomic s.closing)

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

struct H1RequestTask{P, Q} <: Function
    server::H1Server{P}
    conn::H1Conn
    req::Q
    rq::_H1Request
end
(t::H1RequestTask)()::Bool = _h1_handle(t.server.pipeline, t.conn, t.req, t.rq, t.server.opts)

"""
    _listen_h1(pipeline, host, port; timeouts, limits, max_body_bytes, rejection_headers,
               reuseaddr, backlog) -> H1Server

Bind `host:port` (`0` for an ephemeral port) and serve `pipeline` on it. Internal: tests and bench/
only (see the top of this file). The keywords and their defaults are `serve`'s: `H1Timeouts()`,
the parser's `HTTP1Limits()`, `DEFAULT_MAX_BODY_BYTES` (`0` for no cap), no rejection headers,
`reuseaddr` off on Windows.
"""
function _listen_h1(pipeline::P, host::AbstractString, port::Integer;
                    timeouts::H1Timeouts = H1Timeouts(), limits::HTTP1Limits = HTTP1Limits(),
                    max_body_bytes::Integer = DEFAULT_MAX_BODY_BYTES,
                    rejection_headers::Vector{Pair{String,String}} = Pair{String,String}[],
                    reuseaddr::Bool = !Sys.iswindows(), backlog::Integer = 128) where {P}
    max_body_bytes >= 0 || throw(ArgumentError("max_body_bytes must be >= 0 (0 = no cap)"))
    opts = H1Options(timeouts, limits, Int64(max_body_bytes), rejection_headers)
    return _h1_start(pipeline, String(host), Int(port), opts, reuseaddr, Int(backlog))
end

# The positional form, for a caller that wants no keyword call (a trimmed entry point).
function _h1_start(pipeline::P, host::String, port::Int, opts::H1Options, reuseaddr::Bool, backlog::Int) where {P}
    address = occursin(':', host) && !startswith(host, '[') ? string('[', host, "]:", port) : string(host, ':', port)
    listener = _H1_TCP.listen("tcp", address; backlog, reuseaddr)
    # Narrowed to the concrete address types: `addr` is declared to return the abstract `SocketAddr`,
    # whose `port` a trimmed image cannot read.
    bound = _H1_TCP.addr(listener)
    actual = bound isa _H1_TCP.SocketAddrV4 ? Int(bound.port) :
             bound isa _H1_TCP.SocketAddrV6 ? Int(bound.port) : port
    server = H1Server{P}(listener, pipeline, opts, actual, Set{H1Conn}(), ReentrantLock(), Ref{Task}(), false)
    server.accept_task[] = _h1_spawn(H1AcceptTask{P}(server), :interactive)
    return server
end

"""
    close(server::H1Server)

Stop accepting, and close the connections waiting for their next request. A connection in the
middle of a request finishes its response, then closes. No drain and no deadline on the in-flight
requests: that is `terminate`'s, in #1021 step 3.
"""
function Base.close(s::H1Server)::Nothing
    (@atomicswap s.closing = true) && return nothing
    try
        close(s.listener)
    catch err
        err isa InterruptException && rethrow()
    end
    lock(s.lock)
    try
        for c in s.conns
            (@atomic c.idle) || continue
            try
                close(c.tcp)
            catch err
                err isa InterruptException && rethrow()
            end
        end
    finally
        unlock(s.lock)
    end
    return nothing
end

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

# One connection, from accept to close.
function _h1_serve_conn(s::H1Server{P}, tcp::Reseau.TCP.Conn)::Nothing where {P}
    registered = false
    conn = nothing
    try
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
   closes, a passed deadline answers `408`, a stream that ends inside the head `400`;
2. the body deadline, then the body, whole, under `max_body_bytes` (`413`), chunked included, with
   `100 Continue` when asked for;
3. the request (`_transport_request`, with the peer IP) on a task of its own, which runs the
   pipeline and writes the response;
4. the deadlines cleared; the connection closes if the request or the response says so, or the
   server is closing;
5. the idle deadline, and the next request: bytes already buffered (a pipelined request) are the
   next request's, read without waiting.
"""
function _h1_conn_loop(s::H1Server{P}, c::H1Conn)::Nothing where {P}
    opts = s.opts
    t = opts.timeouts
    cap = _h1_head_capacity(opts.limits)
    while true
        (@atomic s.closing) && return nothing
        _h1_header_deadline!(c, t)
        head = try
            _h1_read_head!(c, opts.limits)
        catch err
            _h1_timed_out(err) || rethrow()
            _h1_write_error!(c, 408)
            return nothing
        end
        @atomic c.idle = false
        if head isa _H1Abort
            _h1_write_error!(c, head.status)
            return nothing
        end
        _h1_body_deadline!(c, t)
        body = try
            _h1_read_body!(c, head, opts)
        catch err
            _h1_timed_out(err) || rethrow()
            _h1_write_error!(c, 408)
            return nothing
        end
        if body isa _H1Abort
            if body.status == 413
                _h1_reject_oversized!(c, head, opts, body.drain)
            else
                _h1_write_error!(c, body.status)
            end
            return nothing
        end
        trailers = head.framing == HTTP1_FRAMING_CHUNKED ? _h1_take_trailers!(c) : HTTP.Headers()
        req = _transport_request(head.method, head.target, head.headers, trailers, body, head.host,
                                 head.major, head.minor, head.close, HTTP.RequestContext())
        setip!(req, c.ip)
        c.requests += 1
        keep = _h1_run_request!(s, c, req, _H1Request(head))
        _h1_clear_deadlines!(c, t)
        keep || return nothing
        # Idle FIRST, then the closing check: `close` sets `closing` and then reads `idle`, so one of
        # the two always sees the other (both seq_cst), and no connection going idle is missed.
        @atomic c.idle = true
        (@atomic s.closing) && return nothing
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

# The request on a task of its own (`:default`), as `parallel_stream_handler` runs it, and the
# connection waits for it: requests on one connection are answered in order.
function _h1_run_request!(s::H1Server{P}, c::H1Conn, req::Q, rq::_H1Request)::Bool where {P, Q}
    task = _h1_spawn(H1RequestTask{P, Q}(s, c, req, rq), :default)
    return fetch(task)::Bool
end

"""
    _h1_handle(pipeline, conn, req, rq, opts) -> Bool

The request's task: the pipeline, then the write, on this task (#453). A pipeline that throws
(no error boundary: `serve(catch_errors = false)`) is logged as `stream_handler`'s
`_report_escaped!` logs it and answered `500` (`400` for an `HTTP.ParseError`, the status
HTTP.jl derives for it), and the connection closes. A write that fails because the peer left
ends the connection quietly.
"""
function _h1_handle(pipeline::P, c::H1Conn, req::Q, rq::_H1Request, opts::H1Options)::Bool where {P, Q}
    try
        result = try
            pipeline(req)
        catch err
            err isa InterruptException && rethrow()
            _h1_report_escaped(err)
            _h1_write_error!(c, err isa HTTP.ParseError ? 400 : 500)
            return false
        end
        return try
            result isa HTTP.Response ? Types.with_response(_h1_send!, result, c, rq, opts) :
                                       _h1_send!(nothing, c, rq, opts)
        catch err
            err isa InterruptException && rethrow()
            (_h1_peer_gone(err) || _h1_timed_out(err)) || _h1_report_escaped(err)
            false
        end
    finally
        # A `cancel_token(req)` a task still holds reads `:completed` from now on, on every path,
        # as an `internalrequest`'s does (#662): this request has no `HTTP.Stream` whose
        # `write_closed` would say so. The deadline and disconnect causes are #1021 step 3's.
        state = Base.get(req.context, REQUEST_CANCEL_STATE_KEY, nothing)
        state isa CancelToken && _mark_ended!(state)
    end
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

# The response body types `Types.with_response` dispatches over.
const _H1_BODY_TYPES = (String, Vector{UInt8}, HTTP.EmptyBody, HTTP.BytesBody{Vector{UInt8}},
                        HTTP.BytesBody{Types.RangeBytes}, Types.StreamedFileBody, HTTP.SSEStream)

"""
    _precompile_h1(::Type{P}) -> Bool

Compile, without running, what `_listen_h1` runs for pipeline type `P`: the accept, connection and
request tasks, the connection loop, and the write for every body type. `false`, as `precompile`
returns, when a signature no longer applies. Called from bench/ in #1021 step 2; step 7 puts it in
Nitro's workload and behind `precompile_server`.
"""
function _precompile_h1(::Type{P})::Bool where {P}
    ok = precompile(Tuple{H1AcceptTask{P}})
    ok &= precompile(_h1_accept_loop, (H1Server{P},))
    ok &= precompile(Tuple{H1ConnTask{P}})
    ok &= precompile(_h1_serve_conn, (H1Server{P}, Reseau.TCP.Conn))
    ok &= precompile(_h1_conn_loop, (H1Server{P}, H1Conn))
    ok &= precompile(_h1_start, (P, String, Int, H1Options, Bool, Int))
    for Q in (Types.EmptyRequest, Types.BytesRequest)
        ok &= precompile(_h1_run_request!, (H1Server{P}, H1Conn, Q, _H1Request))
        ok &= precompile(Tuple{H1RequestTask{P, Q}})
        ok &= precompile(_h1_handle, (P, H1Conn, Q, _H1Request, H1Options))
    end
    ok &= precompile(_h1_send!, (Nothing, H1Conn, _H1Request, H1Options))
    for B in _H1_BODY_TYPES
        ok &= precompile(_h1_send!, (HTTP.Response{B}, H1Conn, _H1Request, H1Options))
    end
    return ok
end
