"""
    SpikeServer

The stage 2 spike (#1017, #967): a minimal HTTP/1.1 server on Reseau, serving the pipeline Nitro's
`serve` builds, so it can be measured against HTTP.jl's server on the same app. A measurement, not
an implementation: nothing here is written to last, and it binds `127.0.0.1` only.

It owns the listener, the connection loop, the read buffer, the head's line scan and the response
write. It reuses HTTP.jl's pure field checks (request line, header names and values, `Host`,
`Content-Length`, the field fold), so it checks what HTTP.jl checks and is not faster for checking
less. The request is built with Nitro's own `_transport_request` (#921), so the pipeline receives
the same `EmptyRequest`/`BytesRequest` it receives from HTTP.jl.

Use it through `serve`'s `handler` keyword, which `serve` calls once with the pipeline it built:

    serve(app; port = 0, handler = SpikeServer.capture(8080; app))

It is a package (bench/spike_server/Project.toml) so that its connection loop is in a package image,
as HTTP.jl's is in Nitro's (#827): the workload at the end of this file serves two requests over
loopback with a throwaway `App`, and `precompile_spike(app; kwargs...)` compiles the loop for an
app's own pipeline type, as `Nitro.precompile_server` does for HTTP.jl's.

`serve` still does everything it does (the lifecycle, the startup hooks, the middleware), and its
own HTTP.jl listener binds an ephemeral port nobody uses. See README.md for what it leaves out.
"""
module SpikeServer

# Through Nitro, so an environment with only Nitro in it (the realapp's) can load this file.
using Nitro
using PrecompileTools: @setup_workload, @compile_workload
const NC = Nitro.Core
const HTTP = NC.HTTP
const IPv4 = NC.IPv4
const IPv6 = NC.IPv6
const TCP = HTTP.TCP
const IOPoll = NC.Reseau.IOPoll

# `serve`'s defaults, so neither side is cheaper for checking less (#1017).
const MAX_LINE_BYTES = 64 * 1024                # HTTP.jl `_HTTP1_DEFAULT_MAX_LINE_BYTES`
const MAX_HEADER_BYTES = 1024 * 1024            # HTTP.jl `listen!`'s `max_header_bytes`
const MAX_BODY_BYTES = Int64(64 * 1024 * 1024)  # Nitro `DEFAULT_MAX_BODY_BYTES`
const READ_HEADER_TIMEOUT_NS = Int64(15_000_000_000)   # Nitro `DEFAULT_READ_HEADER_TIMEOUT_SECONDS`
const IDLE_TIMEOUT_NS = Int64(120_000_000_000)         # Nitro `DEFAULT_IDLE_TIMEOUT_SECONDS`
const READ_BUFFER_BYTES = 16 * 1024             # HTTP.jl `_ConnReader`'s buffer
const COALESCE_BYTES = 4096                     # HTTP.jl `_FIXED_BODY_COALESCE_BYTES`

"""
    capture(port; app, timeouts = true) -> handler

A `serve(handler = …)` value: called once by `serve` with its pipeline, it starts the spike's
listener on `127.0.0.1:port` and returns a stream handler for HTTP.jl's own listener, which answers
`503` to anything that reaches it. `timeouts = false` makes no deadline calls, as
`serve(read_header_timeout = 0, idle_timeout = 0)` does on HTTP.jl.

`serve` calls the handler BEFORE it runs the start-up hooks and opens its own listener (#835), so
the spike waits for `app`'s server handle, which `serve` sets once its listener is up, and only then
binds. A request therefore never reaches the spike before the app has started, as on HTTP.jl.
"""
capture(port::Integer; app::Nitro.App, timeouts::Bool = true) = Capture(Int(port), app, timeouts)

# Every task the spike starts runs a callable struct, not a closure, so that its type can be named
# in `precompile_spike` (a `@spawn` closure's type has no name to give `precompile`). Nitro names
# the body its spawn runs for the same reason (`_handle_reporting`, `_precompile_listener`).
# Each one subtypes `Function`: `juliac --trim` compiles what `Task(f)` will call only when `f` is a
# `Function`, as a closure is; a plain struct left the spike's tasks out of the image, and the
# trimmed executable never listened.
struct Capture
    port::Int
    app::Nitro.App
    timeouts::Bool
end

# What HTTP.jl's own listener calls. Its type does not depend on the pipeline's, so the listener
# `serve` still opens is one type for every app served by the spike.
struct Stub <: Function end   # `parallel_stream_handler` takes a `Function`
function (::Stub)(stream::HTTP.Stream)
    HTTP.setstatus(stream, 503)
    HTTP.startwrite(stream)
    return nothing
end

function (c::Capture)(pipeline::P) where {P}
    spawn!(StartTask{P}(c.app, pipeline, c.port, c.timeouts), :default)
    return Stub()
end

# `Threads.@spawn`'s steps, for a callable that is not a closure.
function spawn!(f, pool::Symbol)::Task
    task = Task(f)
    task.sticky = false
    Threads._spawn_set_thrpool(task, pool)
    schedule(task)
    return task
end

struct StartTask{P} <: Function
    app::Nitro.App
    pipeline::P
    port::Int
    timeouts::Bool
end
function (t::StartTask)()
    try
        while t.app.service.server[] === nothing
            sleep(0.001)
        end
        start!(t.pipeline, t.port, t.timeouts)
    catch err
        failed("start", err)
        rethrow()
    end
    return nothing
end

"""
    start!(pipeline, port, timeouts; quiet = false) -> (listener, accept task)

Bind `127.0.0.1:port` (`0` for an ephemeral port, as the workload uses) and start the accept loop.
"""
function start!(pipeline::P, port::Int, timeouts::Bool; quiet::Bool = false) where {P}
    # Loopback only, by construction: there is no address argument.
    listener = TCP.listen(TCP.loopback_addr(port); backlog = 128, reuseaddr = true)
    # The accept task and every connection task on the `:interactive` pool, as HTTP.jl's
    # `_spawn_interactive` puts them, so the comparison holds the thread layout fixed.
    task = spawn!(AcceptTask{P}(listener, pipeline, timeouts), :interactive)
    quiet || @info "spike: listening" port interactive = Threads.nthreads(:interactive) timeouts
    return listener, task
end

# `errormonitor`'s job, without its printing machinery, which a trimmed image cannot verify (it
# added 9 rows to the verifier's count of a spike-served app): a task that fails says so in one line.
# One `String`, written once, and `err` unspecialized: `println` over a `Vararg{Any}`, or a call
# specialized on a caught exception (`Any`), is a row the verifier cannot resolve
# when the package comes from its image.
failed(what::String, @nospecialize(err)) =
    write(Core.stderr, "spike: the " * what * " task failed: " * String(nameof(typeof(err))) * "\n")

struct AcceptTask{P} <: Function
    listener::TCP.Listener
    pipeline::P
    timeouts::Bool
end
function (t::AcceptTask)()
    try
        accept_loop(t.listener, t.pipeline, t.timeouts)
    catch err
        failed("accept", err)
        rethrow()
    end
    return nothing
end

# Connections being served, so the precompile workload can wait for its own to end.
const OPEN_CONNS = Threads.Atomic{Int}(0)

function accept_loop(listener::TCP.Listener, pipeline::P, timeouts::Bool) where {P}
    while true
        conn = try
            TCP.accept(listener)
        catch err
            err isa InterruptException && rethrow()
            isopen(listener) || return nothing
            @error "spike: accept failed; retrying" exception = err
            sleep(0.005)
            continue
        end
        Threads.atomic_add!(OPEN_CONNS, 1)
        spawn!(ConnTask{P}(conn, pipeline, timeouts), :interactive)
    end
end

struct ConnTask{P} <: Function
    conn::TCP.Conn
    pipeline::P
    timeouts::Bool
end
function (t::ConnTask)()
    try
        serve_conn(t.conn, t.pipeline, t.timeouts)
    finally
        Threads.atomic_sub!(OPEN_CONNS, 1)
    end
    return nothing
end

mutable struct Conn
    const conn::TCP.Conn
    const buf::Vector{UInt8}     # read buffer: bytes lo:hi are received and not yet consumed
    lo::Int
    hi::Int
    const out::Vector{UInt8}     # the response head (and a small body), reused per connection
    const ip::Union{IPv4, IPv6}
end

struct ClientError <: Exception
    status::Int
end

# One connection: read a head, read its `Content-Length` body, run the pipeline on a request task,
# write the response there, and keep the connection alive. HTTP.jl's deadline calls in HTTP.jl's
# order (`_serve_h1_conn!`): the header deadline at the top, the body deadline (`read_timeout`, 0 by
# default) after the head, both cleared after the response, the idle deadline before the next read.
function serve_conn(conn::TCP.Conn, pipeline::P, timeouts::Bool) where {P}
    addr = TCP.remote_addr(conn)
    ip = addr === nothing ? IPv4("127.0.0.1") : NC._socketaddr_ip(addr)
    st = Conn(conn, Vector{UInt8}(undef, READ_BUFFER_BYTES), 1, 0, UInt8[], ip)
    try
        while true
            timeouts && TCP.set_read_deadline!(conn, Int64(time_ns()) + READ_HEADER_TIMEOUT_NS)
            req = try
                read_request(st)
            catch err
                err isa ClientError || rethrow()
                write_error!(st, (err::ClientError).status)
                return nothing
            end
            req === nothing && return nothing             # the peer closed between requests
            timeouts && TCP.set_read_deadline!(conn, Int64(0))
            keep = run_request!(st, req, pipeline)
            timeouts && TCP.set_deadline!(conn, Int64(0))
            keep || return nothing
            timeouts && TCP.set_read_deadline!(conn, Int64(time_ns()) + IDLE_TIMEOUT_NS)
            if st.lo > st.hi
                fill!(st) == 0 && return nothing
            end
        end
    catch err
        err isa InterruptException && rethrow()
        # A peer that went away, a deadline that passed: the connection ends. Anything else is a
        # bug in the spike, and says so.
        if !(err isa IOPoll.DeadlineExceededError || err isa IOPoll.NetClosingError ||
             err isa EOFError || err isa Base.IOError || err isa SystemError ||
             err isa NC.Reseau.SocketOps.SocketError)
            @error "spike: connection failed" exception = (err, catch_backtrace())
        end
    finally
        try
            close(conn)
        catch
        end
    end
    return nothing
end

# Read more bytes after `hi`, compacting first when the unread bytes do not start at 1. Returns the
# count read, 0 at end of stream.
function fill!(st::Conn)::Int
    buf = st.buf
    if st.lo > st.hi
        st.lo = 1
        st.hi = 0
    elseif st.lo > 1
        n = st.hi - st.lo + 1
        copyto!(buf, 1, buf, st.lo, n)
        st.lo = 1
        st.hi = n
    end
    if st.hi == length(buf)
        length(buf) >= MAX_HEADER_BYTES + 4 && throw(ClientError(431))
        resize!(buf, min(2 * length(buf), MAX_HEADER_BYTES + 4))
    end
    n = readbytes!(st.conn, view(buf, st.hi+1:length(buf)), length(buf) - st.hi; all = false)
    st.hi += n
    return n
end

# The index of the `\r\n\r\n` that ends the head, searching `buf[from:hi]`, or 0.
function head_end(buf::Vector{UInt8}, from::Int, hi::Int)::Int
    i = from
    @inbounds while i + 3 <= hi
        if buf[i] == 0x0d && buf[i+1] == 0x0a && buf[i+2] == 0x0d && buf[i+3] == 0x0a
            return i
        end
        i += 1
    end
    return 0
end

# Read one request: its head, then its body. `nothing` when the peer closed before a new request.
function read_request(st::Conn)::Union{Nothing, NC.Types.EmptyRequest, NC.Types.BytesRequest}
    # How far past `lo` the search has already looked; relative, because `fill!` may compact.
    off = 0
    local e
    while true
        e = head_end(st.buf, st.lo + off, st.hi)
        e != 0 && break
        off = max(0, st.hi - st.lo + 1 - 3)
        st.hi - st.lo + 1 > MAX_HEADER_BYTES && throw(ClientError(431))
        if fill!(st) == 0
            st.hi < st.lo && return nothing
            throw(ClientError(400))
        end
    end
    head_lo, head_hi = st.lo, e - 1               # the head's lines, without the blank line
    st.lo = e + 4
    head_hi - head_lo + 1 + 4 > MAX_HEADER_BYTES && throw(ClientError(431))
    method, target, major, minor, headers = parse_head(st.buf, head_lo, head_hi)
    major == 0x01 || throw(ClientError(505))
    # Chunked request bodies are out of the spike: refused as needing a length.
    HTTP.hasheader(headers, "Transfer-Encoding") && throw(ClientError(411))
    # `Expect` is out of the spike, `100-continue` included: refused rather than ignored.
    HTTP.hasheader(headers, "Expect") && throw(ClientError(417))
    content_length = try
        HTTP._parse_content_length(headers)
    catch
        throw(ClientError(400))
    end
    host = try
        HTTP._validate_request_host!(headers, method, major, minor)
    catch
        throw(ClientError(400))
    end
    close = HTTP._should_close_connection(headers, major, minor)
    body = content_length > 0 ? read_body!(st, content_length) : UInt8[]
    return NC._transport_request(method, target, headers, HTTP.Headers(), body, host, major, minor,
                                 close, HTTP.RequestContext())
end

# Parse the request line and the header lines in `buf[lo:hi]` with HTTP.jl's own field checks.
function parse_head(buf::Vector{UInt8}, lo::Int, hi::Int)
    # The request line.
    eol = line_end(buf, lo, hi)
    eol - lo > MAX_LINE_BYTES && throw(ClientError(400))
    line = String(buf[lo:eol-1])
    method, target, major, minor = try
        HTTP._parse_request_line(line)
    catch
        throw(ClientError(400))
    end
    headers = HTTP.Headers()
    i = eol + 2
    while i <= hi
        eol = line_end(buf, i, hi)
        eol - i > MAX_LINE_BYTES && throw(ClientError(400))
        sep = findnext(==(UInt8(':')), buf, i)
        (sep === nothing || sep >= eol) && throw(ClientError(400))
        key = String(buf[i:sep-1])
        (HTTP._valid_header_field_name(key)) || throw(ClientError(400))
        vlo, vhi = sep + 1, eol - 1
        @inbounds while vlo <= vhi && (buf[vlo] == 0x20 || buf[vlo] == 0x09); vlo += 1; end
        @inbounds while vhi >= vlo && (buf[vhi] == 0x20 || buf[vhi] == 0x09); vhi -= 1; end
        normalized = HTTP._normalize_header_field_value(String(buf[vlo:vhi]))
        normalized === nothing && throw(ClientError(400))
        push!(headers, HTTP.canonical_header_key(key) => normalized)
        i = eol + 2
    end
    HTTP._fold_received_fields!(headers, HTTP._h1_separate_field)
    return method, target, major, minor, headers
end

# The index of the `\r` of the CRLF that ends the line starting at `i`; `hi + 1` for the last line.
# A bare `\n` (or a bare `\r`) in a line is refused, as HTTP.jl's `_readline_crlf` does.
function line_end(buf::Vector{UInt8}, i::Int, hi::Int)::Int
    j = i
    @inbounds while j <= hi
        b = buf[j]
        if b == 0x0d
            (j + 1 <= hi && buf[j+1] == 0x0a) && return j
            j == hi && return j            # cannot happen: the head ends before `\r\n\r\n`
            throw(ClientError(400))
        end
        b == 0x0a && throw(ClientError(400))
        j += 1
    end
    return hi + 1
end

# A `Content-Length` body. The buffer grows with the bytes received, never with the client's
# claim, as Nitro's own transport does (a large `Content-Length` with few bytes reserves nothing).
function read_body!(st::Conn, n::Int64)::Vector{UInt8}
    n > MAX_BODY_BYTES && throw(ClientError(413))
    body = Vector{UInt8}(undef, Int(min(n, Int64(64 * 1024))))
    got = 0
    have = st.hi - st.lo + 1
    if have > 0
        take = Int(min(Int64(have), n))
        take > length(body) && resize!(body, take)
        copyto!(body, 1, st.buf, st.lo, take)
        st.lo += take
        got = take
    end
    while got < n
        if got == length(body)
            resize!(body, Int(min(n, Int64(2 * length(body)))))
        end
        k = readbytes!(st.conn, view(body, got+1:length(body)), length(body) - got; all = false)
        k == 0 && throw(ClientError(400))
        got += k
    end
    length(body) == got || resize!(body, got)
    return body
end

# The pipeline on a request task of its own, as Nitro's `parallel_stream_handler` runs it, and the
# response written there, as Nitro's `_send_response!` writes it (on the request's task, #453).
# Returns whether the connection stays open.
function run_request!(st::Conn, req::Q, pipeline::P)::Bool where {Q, P}
    NC.setip!(req, st.ip)
    task = spawn!(HandleTask{Q, P}(st, req, pipeline), :default)
    return fetch(task)::Bool
end

struct HandleTask{Q, P} <: Function
    st::Conn
    req::Q
    pipeline::P
end
(t::HandleTask)()::Bool = handle(t.st, t.req, t.pipeline)

function handle(st::Conn, req, pipeline::P)::Bool where {P}
    result = pipeline(req)
    if result isa HTTP.Response
        return NC.Types.with_response(send!, result, st, req)
    end
    return send!(nothing, st, req)
end

# Write `produced`'s head and body to the connection, reading the body without consuming it
# (nitro-core §4): `BytesBody.data`, the `String` or the vector as they are. Nothing is written to
# `produced` itself, so it needs no hand-off copy: HTTP.jl's server stores request state on the
# response it is given, which is why Nitro's transport copies it first (`_handoff_copy`).
function send!(produced::Union{Nothing, HTTP.Response}, st::Conn, req)::Bool
    resp = produced === nothing ? HTTP.Response(200) : produced
    try
        body = resp.body
        if !(body isa Union{String, Vector{UInt8}, HTTP.EmptyBody, HTTP.BytesBody})
            # A streamed file or an SSE stream: out of the spike.
            write_error!(st, 500)
            return false
        end
        is_head = req.method == "HEAD"
        bytes = body_bytes(body)
        status = resp.status
        allows = HTTP._body_allowed_for_status(status)
        # As HTTP.jl's stream writer: `Connection: close` is written when the RESPONSE closes; a
        # request that closes (an HTTP/1.0 one, say) ends the connection without saying so.
        resp_close = resp.close || HTTP.headercontains(resp.headers, "Connection", "close")
        closing = req.close || resp_close
        out = st.out
        empty!(out)
        reason = isempty(resp.reason) ? HTTP._status_text(status) : resp.reason
        append!(out, codeunits(resp.proto_minor == 0x00 && resp.proto_major == 0x01 ? "HTTP/1.0 " : "HTTP/1.1 "))
        append!(out, codeunits(string(status)))
        push!(out, UInt8(' '))
        append!(out, codeunits(reason))
        append!(out, codeunits("\r\n"))
        for (k, v) in resp.headers
            (k == "Content-Length" || k == "Transfer-Encoding" || k == "Connection") && continue
            HTTP._valid_header_field_name(k) || (write_error!(st, 500); return false)
            nv = HTTP._normalize_header_field_value(v)
            nv === nothing && (write_error!(st, 500); return false)
            append!(out, codeunits(k)); append!(out, codeunits(": "))
            append!(out, codeunits(nv)); append!(out, codeunits("\r\n"))
        end
        n = resp.content_length >= 0 ? Int(resp.content_length) : length(bytes)
        if allows || (status == 304 && HTTP.hasheader(resp.headers, "Content-Length"))
            append!(out, codeunits("Content-Length: ")); append!(out, codeunits(string(n)))
            append!(out, codeunits("\r\n"))
        end
        resp_close && append!(out, codeunits("Connection: close\r\n"))
        append!(out, codeunits("\r\n"))
        if allows && !is_head && n > 0
            if n <= COALESCE_BYTES
                append!(out, bytes)
                write(st.conn, out)
            else
                write(st.conn, out)
                write(st.conn, bytes)
            end
        else
            write(st.conn, out)
        end
        return !closing
    finally
        produced === nothing || NC._release_response_body!(produced.body)
    end
end

body_bytes(b::String) = codeunits(b)
body_bytes(b::Vector{UInt8}) = b
body_bytes(::HTTP.EmptyBody) = UInt8[]
body_bytes(b::HTTP.BytesBody) = b.data

# A refusal before or instead of a response: no body, and the connection closes.
function write_error!(st::Conn, status::Int)::Nothing
    try
        write(st.conn, string("HTTP/1.1 ", status, " ", HTTP._status_text(status),
                              "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
    catch
    end
    return nothing
end

# ── Precompilation (#1017, follow-up run) ─────────────────────────────────────────────────────

# The pipeline `serve(app; kwargs...)` would hand the spike, built by the same function
# `Nitro.precompile_server` reads (`_serve_listener_for`), so its type is the one `serve` builds.
# `handler` is the one keyword it sets: a recorder that keeps the pipeline and returns the `Stub`,
# as `Capture` does, so the HTTP.jl listener it returns is the type `serve` opens too.
struct Recorder
    pipeline::Base.RefValue{Any}
end
(r::Recorder)(pipeline) = (r.pipeline[] = pipeline; Stub())

function pipeline_for(app::Nitro.App; kwargs...)
    rec = Recorder(Ref{Any}(nothing))
    listener, stub = NC._serve_listener_for(app; kwargs..., handler = rec)
    return rec.pipeline[], listener, stub
end

# The body types `Types.with_response` dispatches over, as `_precompile_listener` lists them.
const BODY_TYPES = (String, Vector{UInt8}, HTTP.EmptyBody, HTTP.BytesBody{Vector{UInt8}},
                    HTTP.BytesBody{NC.Types.RangeBytes}, NC.Types.StreamedFileBody, HTTP.SSEStream)

"""
    precompile_spike(app; kwargs...) -> Bool

Compile, without running, what the spike runs for `serve(app; kwargs..., handler = capture(…))`:
its start task, accept loop, connection loop and request task, specialized on that server's
pipeline type, and the response write for every body type. `Nitro.precompile_server(app; …)` is
the HTTP.jl side's counterpart, and this takes the same keywords. Nothing is served, no socket is
opened and no task is started. Returns `false`, as `precompile` does, when a signature no longer
applies.

It also compiles HTTP.jl's listener for the `Stub` handler, through Nitro's own
`_precompile_listener`: `serve` still opens that listener on an ephemeral port nobody uses, so it is
the cost of how the spike plugs in (the seam), not of the spike, and a stage 2 server would not pay
it.
"""
function precompile_spike(app::Nitro.App; kwargs...)::Bool
    pipeline, listener, stub = pipeline_for(app; kwargs...)
    return precompile_spike_types(typeof(pipeline)) & NC._precompile_listener(listener, stub)
end

function precompile_spike_types(::Type{P})::Bool where {P}
    ok = precompile(Tuple{StartTask{P}})
    ok &= precompile(start!, (P, Int, Bool))
    ok &= precompile(Tuple{AcceptTask{P}})
    ok &= precompile(accept_loop, (TCP.Listener, P, Bool))
    ok &= precompile(Tuple{ConnTask{P}})
    ok &= precompile(serve_conn, (TCP.Conn, P, Bool))
    for Q in (NC.Types.EmptyRequest, NC.Types.BytesRequest)
        ok &= precompile(run_request!, (Conn, Q, P))
        ok &= precompile(Tuple{HandleTask{Q, P}})
        ok &= precompile(handle, (Conn, Q, P))
        ok &= precompile(send!, (Nothing, Conn, Q))
        for B in BODY_TYPES
            ok &= precompile(send!, (HTTP.Response{B}, Conn, Q))
        end
    end
    return ok
end

# The workload: two requests over loopback, one with a body and one without, through a throwaway
# `App` served at `serve`'s defaults (the shape Nitro's own workload warms for HTTP.jl), then the
# listener closed and every task it started waited for. Each blocking step has a deadline, as
# Reseau's own workload has (`6_precompile_workload.jl`), so a loopback that does not answer fails
# the precompile instead of hanging it. Nothing it starts outlives it: the client and the listener
# are closed in `finally`, the accept task ends when the listener closes, and the connection task
# when the second request's `Connection: close` is answered (`OPEN_CONNS` back to 0).
const WORKLOAD_TIMEOUT_NS = Int64(30_000_000_000)

_workload_get(req) = Nitro.Res.send("ok")
_workload_post(req) = Nitro.Res.send(string(length(req.body)))

function _workload_wait(done, what::String)
    Base.timedwait(done, WORKLOAD_TIMEOUT_NS / 1e9; pollint = 0.001) === :ok ||
        error("SpikeServer workload: timed out waiting for ", what)
    return nothing
end

# Read one response's head and its `Content-Length` body from `client` into `buf`.
function _workload_response!(client::TCP.Conn, buf::Vector{UInt8})::String
    empty!(buf)
    chunk = Vector{UInt8}(undef, 4096)
    while true
        text = String(copy(buf))
        e = findfirst("\r\n\r\n", text)
        if e !== nothing
            m = match(r"\r\nContent-Length: (\d+)\r\n"i, text)
            m === nothing && error("SpikeServer workload: a response without Content-Length")
            length(buf) >= last(e) + parse(Int, m.captures[1]) && return text
        end
        n = readbytes!(client, chunk, length(chunk); all = false)
        n == 0 && error("SpikeServer workload: the connection closed early")
        append!(buf, view(chunk, 1:n))
    end
end

function _workload()
    app = Nitro.App()
    Nitro.urlpatterns(app, "",
                      Nitro.path("/w", _workload_get; method = "GET"),
                      Nitro.path("/w", _workload_post; method = "POST"))
    precompile_spike(app) || error("SpikeServer.precompile_spike: a signature no longer applies")
    pipeline, _, _ = pipeline_for(app)
    listener, task = start!(pipeline, 0, true; quiet = true)
    try
        port = Int((TCP.addr(listener)::TCP.SocketAddrV4).port)
        client = TCP.connect("tcp", string("127.0.0.1:", port); timeout_ns = WORKLOAD_TIMEOUT_NS)
        try
            TCP.set_deadline!(client, Int64(time_ns()) + WORKLOAD_TIMEOUT_NS)
            buf = UInt8[]
            write(client, "GET /w HTTP/1.1\r\nHost: localhost\r\n\r\n")
            startswith(_workload_response!(client, buf), "HTTP/1.1 200") ||
                error("SpikeServer workload: GET was not answered 200")
            write(client, "POST /w HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n" *
                          "Connection: close\r\n\r\nhello")
            startswith(_workload_response!(client, buf), "HTTP/1.1 200") ||
                error("SpikeServer workload: POST was not answered 200")
        finally
            close(client)
        end
    finally
        close(listener)
        _workload_wait(() -> istaskdone(task), "the accept task")
        _workload_wait(() -> OPEN_CONNS[] == 0, "the connection task")
    end
    return nothing
end

# Only while this package's own image is built (`incremental`). A JuliaC build that finds no
# usable image loads the package from source in the process that generates its output, and the
# workload's sockets and tasks segfaulted that build.
if Base.JLOptions().incremental == 1
    @setup_workload begin
        @compile_workload begin
            # The access log is on at `serve`'s defaults; its two lines are not wanted in the output.
            Base.CoreLogging.with_logger(_workload, Base.CoreLogging.NullLogger())
        end
    end
end

end # module
