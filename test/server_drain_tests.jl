# The drain `terminate` runs, against both servers (#1021 step 3): `serve`'s HTTP.jl listener, and
# Nitro's own HTTP/1.1 loop in the listener's slot (`Nitro._serve_h1`). One body per behavior,
# `for kind in SERVER_KINDS`: the two must agree on what a client sees.
#
# Every wait asserts what it waits for, and waits for the state to be REACHED before it waits for
# it to end: a count read before a connection registered once passed a test for the wrong reason
# (PR #1024's `write_timeout` check on Windows).

@testsetup module DrainFixtures

using Test
using Nitro
using Sockets

export hold_app, start_reader, reader_result, refused, warned, read_all, DRAIN_WARNING

const HOST = "127.0.0.1"

# The record `_shutdown_server` writes when it has to force-close (src/context.jl).
const DRAIN_WARNING = "did not drain within"

"""
    hold_app(entered, release) -> App

`/hold` notifies `entered`, then holds its request until `release` is notified, and answers
`held`; `/ok` counts itself in `ok_hits` and answers `ok`. A request on `/hold` keeps its connection
`ACTIVE` on either server.
"""
function hold_app(entered::Base.Event, release::Base.Event; ok_hits::Threads.Atomic{Int} = Threads.Atomic{Int}(0))
    app = Nitro.App()
    Nitro.urlpatterns(app, "",
        Nitro.path("/hold", req -> (notify(entered); wait(release); Nitro.Res.send("held")); method = "GET"),
        Nitro.path("/ok", req -> (Threads.atomic_add!(ok_hits, 1); Nitro.Res.send("ok")); method = "GET"))
    return app
end

"""
    start_reader(sock) -> Task

Read everything the server sends on `sock` until it closes, from BEFORE the first write, so a reset
that follows the server's bytes cannot discard them (#490). The task returns the bytes, followed by
`"(read failed)"` when the read ended in an error (a reset) rather than a clean close.
"""
function start_reader(sock)
    seen = IOBuffer()
    t = @async try
        while true
            chunk = readavailable(sock)
            isempty(chunk) && break
            write(seen, chunk)
        end
        String(take!(seen))
    catch
        String(take!(seen)) * "(read failed)"
    end
    yield()
    return t
end

# The reader's result once the server closed, or `"(no close within …)"`.
reader_result(t::Task, limit::Real = 15.0) =
    timedwait(() -> istaskdone(t), Float64(limit); pollint = 0.02) === :ok ? fetch(t) :
                                                                              "(no close within $(limit) s)"

"""
    refused(port) -> Bool

Whether a new connection to `port` is refused. A connection that is accepted instead (the listener
not yet closed) is closed at once, so it never holds the drain.
"""
function refused(port::Integer)::Bool
    sock = try
        Sockets.connect(HOST, port)
    catch e
        e isa Base.IOError && return true
        rethrow()
    end
    close(sock)
    return false
end

# Whether `logs` carries the force-close warning.
warned(logs) = any(r -> occursin(DRAIN_WARNING, string(r.message)), logs)

# One request on a fresh keep-alive connection, its response read through `marker`.
function read_all(sock, marker; limit = 10.0)
    timer = Timer(_ -> close(sock), limit)
    try
        return readuntil(sock, marker; keep = true)
    catch e
        return "(read failed)"
    finally
        close(timer)
    end
end

end # module DrainFixtures

@testitem "Server drain: in-flight, idle, forced and mid-drain requests, on both servers (#1021 step 3)" tags=[:core, :network] setup=[NitroCommon, DrainFixtures] begin
using Test
using Nitro
using Sockets

serve_with(kind, app, port; kw...) =
    serve_fn(kind)(app; host = HOST, port, async = true, show_banner = false, access_log = nothing, kw...)

# The terminate, on a task of its own, under a logger that keeps its warnings.
function terminate_logged(app; kw...)
    logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
    task = Threads.@spawn Base.CoreLogging.with_logger(() -> terminate(app; kw...), logger)
    return task, logger
end

@testset "an in-flight request finishes during terminate ($kind)" for kind in SERVER_KINDS
    entered, release = Base.Event(), Base.Event()
    app = hold_app(entered, release)
    port = get_free_port()
    sock = nothing
    stopping = nothing
    try
        serve_with(kind, app, port; shutdown_timeout = 30)
        sock = Sockets.connect(HOST, port)
        reader = start_reader(sock)
        write(sock, "GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
        # Reached: the handler holds the request.
        @test timedwait(() -> entered.set, 20.0; pollint = 0.01) === :ok
        stopping, logger = terminate_logged(app)
        # The drain has begun: the listener is down and a new connection is refused, while the
        # request is still held.
        @test timedwait(() -> !isopen(app.service), 10.0; pollint = 0.01) === :ok
        @test timedwait(() -> refused(port), 10.0; pollint = 0.05) === :ok
        @test !istaskdone(stopping)
        notify(release)
        # Ended: the held request's whole response, then the close.
        reply = reader_result(reader)
        @test startswith(reply, "HTTP/1.1 200")
        @test endswith(reply, "held")
        @test timedwait(() -> istaskdone(stopping), 10.0; pollint = 0.02) === :ok
        @test !istaskfailed(stopping)
        @test !warned(logger.logs)                        # drained on its own, not forced
        @test app.service.server[] === nothing
    finally
        notify(release)
        stopping === nothing || wait(stopping)
        sock === nothing || close(sock)
        terminate(app)
    end
end

@testset "an idle keep-alive connection is closed at once ($kind)" for kind in SERVER_KINDS
    entered, release = Base.Event(), Base.Event()
    app = hold_app(entered, release)
    port = get_free_port()
    sock = nothing
    try
        serve_with(kind, app, port; shutdown_timeout = 30)
        sock = Sockets.connect(HOST, port)
        write(sock, "GET /ok HTTP/1.1\r\nHost: x\r\n\r\n")
        reply = read_all(sock, "\r\n\r\nok")
        @test startswith(reply, "HTTP/1.1 200")
        # Reached: the server tracks the connection, kept alive and now between requests.
        @test timedwait(() -> open_connections(app) == 1, 10.0; pollint = 0.01) === :ok
        # The server itself, read after `terminate` has released the handle.
        srv = app.service.server[].server
        tracked() = srv isa Nitro.Core.H1Server ? Nitro.Core._h1_open_connections(srv) :
                                                  length(Nitro.HTTP._server_conns(srv))
        reader = start_reader(sock)
        # A 30 s budget that an idle connection must not use: it is closed at once.
        elapsed = @elapsed terminate(app)
        @test elapsed < 3.0
        # Ended: the client reads a clean close, and no further byte, and the server tracks nothing.
        @test reader_result(reader, 5.0) == ""
        @test timedwait(() -> tracked() == 0, 5.0; pollint = 0.01) === :ok
    finally
        sock === nothing || close(sock)
        terminate(app)
    end
end

@testset "a request that outlives shutdown_timeout is force-closed ($kind)" for kind in SERVER_KINDS
    entered, release = Base.Event(), Base.Event()
    app = hold_app(entered, release)
    port = get_free_port()
    sock = nothing
    try
        serve_with(kind, app, port; shutdown_timeout = 30)
        sock = Sockets.connect(HOST, port)
        reader = start_reader(sock)
        write(sock, "GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
        @test timedwait(() -> entered.set, 20.0; pollint = 0.01) === :ok
        t0 = time()
        stopping, logger = terminate_logged(app; timeout = 0.5)
        # Ended within its bound, past the grace period, and it says it forced the close.
        @test timedwait(() -> istaskdone(stopping), 10.0; pollint = 0.02) === :ok
        elapsed = time() - t0
        @test 0.4 <= elapsed < 5.0
        @test !istaskfailed(stopping)
        @test warned(logger.logs)
        # The client's connection is cut, with no response: the handler is still holding it.
        reply = reader_result(reader, 5.0)
        @test !occursin("HTTP/1.1", reply)
    finally
        notify(release)
        sock === nothing || close(sock)
        terminate(app)
    end
end

@testset "a request that arrives mid-drain is answered as serve answers it ($kind)" for kind in SERVER_KINDS
    entered, release = Base.Event(), Base.Event()
    ok_hits = Threads.Atomic{Int}(0)
    app = hold_app(entered, release; ok_hits)
    port = get_free_port()
    sock = nothing
    stopping = nothing
    try
        serve_with(kind, app, port; shutdown_timeout = 30)
        sock = Sockets.connect(HOST, port)
        reader = start_reader(sock)
        write(sock, "GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
        @test timedwait(() -> entered.set, 20.0; pollint = 0.01) === :ok
        stopping, logger = terminate_logged(app)
        @test timedwait(() -> !isopen(app.service), 10.0; pollint = 0.01) === :ok
        # A new connection: refused, the listener is down.
        @test timedwait(() -> refused(port), 10.0; pollint = 0.05) === :ok
        # The next request on the kept-alive connection: never read. The held one is answered,
        # then the connection closes (HTTP.jl's `_server_shutting_down` check, and the loop's).
        write(sock, "GET /ok HTTP/1.1\r\nHost: x\r\n\r\n")
        notify(release)
        reply = reader_result(reader)
        @test timedwait(() -> istaskdone(stopping), 10.0; pollint = 0.02) === :ok
        @test !warned(logger.logs)
        # The next request is never served, on either server, on every OS.
        @test ok_hits[] == 0
        @test !occursin("\r\n\r\nok", reply)
        @test count("HTTP/1.1 ", reply) <= 1
        # The held response reaches the client in full, then a clean close. Nitro's loop closes with
        # a lingering close (#1027): it half-closes, then reads and discards the unread next request
        # until the client's EOF or its bounds, so the kernel has nothing unread to reset the
        # connection over, on every OS.
        #
        # HTTP.jl's server closes with the next request still unread in its receive buffer (its
        # `_server_shutting_down` return does not drain), so the kernel resets the connection. On
        # Linux the client has read the response by then, and the reply ends in "(read failed)".
        # On Windows it is a race between the client's read and Winsock's reset, which drops what
        # is still queued: CI on PR #1028 saw the response lost at 1 thread and delivered at 2
        # (`broken = Sys.iswindows()` was an Unexpected Pass there). So on Windows HTTP.jl's half
        # accepts either outcome, the response or a failed read, never another answer, as step 3's
        # item did, until #1021 step 9 removes HTTP.jl's server.
        held = startswith(reply, "HTTP/1.1 200") && count("HTTP/1.1 ", reply) == 1 && occursin("held", reply)
        if kind === :h1 || !Sys.iswindows()
            @test held
            kind === :h1 && @test endswith(reply, "held")   # a clean close, no reset after it
        else
            @test held || reply == "(read failed)"
        end
    finally
        notify(release)
        stopping === nothing || wait(stopping)
        sock === nothing || close(sock)
        terminate(app)
    end
end
end

@testitem "A cancellation token made after the response reads :completed, on both servers (#1021 step 3)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP

# A handler that keeps its request and asks nothing: the token is made only after the response, by
# the test, as a task the handler spawned could. Under `serve` it reads the stream's `write_closed`;
# on Nitro's loop the request is marked answered (its `_H1Peer`'s `ended`), since the socket the probe
# would ask now carries the connection's next request.
kept = Ref{Any}(nothing)
keep(req) = (kept[] = req; Res.send("kept"))
@testset "$kind" for kind in SERVER_KINDS
    app = App()
    urlpatterns(app, "", path("/keep", keep; method = "GET"))
    port = get_free_port()
    try
        serve_fn(kind)(app; host = HOST, port, async = true, show_banner = false, access_log = nothing)
        kept[] = nothing
        @test HTTP.get("http://$HOST:$port/keep"; status_exception = false).status == 200
        @test kept[] isa HTTP.Request
        req = kept[]
        @test timedwait(() -> cancel_reason(cancel_token(req)) === :completed, 10.0; pollint = 0.01) === :ok
        @test cancel_reason(req) === :none                # the request's own view never reads it
        # A later shutdown is not this request's: it ended before it.
        terminate(app)
        @test cancel_reason(cancel_token(req)) === :completed
    finally
        terminate(app)
    end
end
end

@testitem "Nitro's HTTP/1.1 loop: the WebSocket budget exists, and a request's slot comes back (#1021 step 3)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP
using Sockets
const NC = Nitro.Core

# What a handler finds of its admission under `max_upgraded_connections` (#376), whose only reader
# is the WebSocket upgrade (on Nitro's loop since #1021 step 5; the budget's behavior is
# test/server_lifecycle_tests.jl's, on both servers).
seen = Channel{Any}(Inf)
function admission(req)
    adm = get(req.context, NC._ADMISSION_KEY, nothing)
    put!(seen, adm === nothing ? nothing : (adm.upgraded_limit, adm.body_buffered, (@atomic adm.held)))
    return Res.send("ok")
end
app = App()
urlpatterns(app, "", path("/adm", admission; method = "GET"), path("/adm", admission; method = "POST"),
            path("/ws", ws -> nothing; method = "WEBSOCKET"))
port = get_free_port()
try
    srv = Nitro._serve_h1(app; host = HOST, port, async = true, show_banner = false, access_log = nothing,
                          max_concurrent_requests = 1, max_upgraded_connections = 2)
    @test srv isa NC.H1Server
    @test app.service.server[].server === srv

    @test HTTP.get("http://$HOST:$port/adm"; status_exception = false).status == 200
    @test take!(seen) == (2, false, true)               # the limit, no body, the request slot held
    @test HTTP.post("http://$HOST:$port/adm", [], "body"; status_exception = false).status == 200
    @test take!(seen) == (2, true, true)                # a buffered body is recorded

    # A WebSocket handshake takes a slot of the budget and upgrades; its handler returns at once, so
    # the session ends, and both slots come back.
    handshake = "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade, close\r\n" *
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    reply = raw_exchange(port, [handshake])
    @test startswith(reply, "HTTP/1.1 101")
    @test timedwait(() -> srv.upgraded[] == 0, 10.0; pollint = 0.01) === :ok
    @test timedwait(() -> srv.in_flight[] == 0, 10.0; pollint = 0.01) === :ok
    @test HTTP.get("http://$HOST:$port/adm"; status_exception = false).status == 200
    @test take!(seen) == (2, false, true)
    @test timedwait(() -> srv.in_flight[] == 0, 10.0; pollint = 0.01) === :ok
finally
    terminate(app)
end

# Without the budget the key is absent, as under `serve`.
app2 = App()
urlpatterns(app2, "", path("/adm", admission; method = "GET"))
port2 = get_free_port()
try
    Nitro._serve_h1(app2; host = HOST, port = port2, async = true, show_banner = false, access_log = nothing,
                    max_concurrent_requests = 1)
    @test HTTP.get("http://$HOST:$port2/adm"; status_exception = false).status == 200
    @test take!(seen) === nothing
finally
    terminate(app2)
end
end

@testitem "The drain with an open WebSocket: force-closed at shutdown_timeout, on both servers (#1021 step 5)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP

# A handler that reads until the socket goes away and never asks `cancel_reason`: the drain cannot
# end it gracefully, so `shutdown_timeout` force-closes its connection, and the handler returns.
entered = Threads.Atomic{Int}(0)
returned = Threads.Atomic{Int}(0)
function hold(ws::Nitro.WebSocket)
    Threads.atomic_add!(entered, 1)
    try
        for _ in ws end
    catch e
        e isa Nitro.WebSocketError || rethrow()
    finally
        Threads.atomic_add!(returned, 1)
    end
end
@testset "$kind" for kind in SERVER_KINDS
    entered[] = 0
    returned[] = 0
    app = App()
    urlpatterns(app, "", path("/ws", hold; method = "WEBSOCKET"))
    port = get_free_port()
    client = nothing
    try
        serve_fn(kind)(app; host = HOST, port, async = true, show_banner = false, access_log = nothing,
                       show_errors = false, shutdown_timeout = 1)
        client = Threads.@spawn try
            HTTP.WebSockets.open("ws://$HOST:$port/ws") do ws
                HTTP.WebSockets.send(ws, "hi")
                HTTP.WebSockets.receive(ws)          # until the server goes away
            end
            :closed
        catch e
            :closed
        end
        # The state is reached before its end is waited for: the session is open.
        @test timedwait(() -> entered[] == 1, 20.0; pollint = 0.02) === :ok
        t0 = time()
        terminate(app)
        elapsed = time() - t0
        @test 0.8 <= elapsed < 10.0                 # the drain waited, then forced the close
        @test timedwait(() -> returned[] == 1, 10.0; pollint = 0.02) === :ok
        @test timedwait(() -> istaskdone(client), 10.0; pollint = 0.02) === :ok
        @test !isopen(app.service)
    finally
        terminate(app)
        client === nothing || timedwait(() -> istaskdone(client), 10.0)
    end
end
end
