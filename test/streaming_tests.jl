@testitem "Res.stream: the bytes, the framing and the middleware headers, on both servers (#1021 step 6)" tags=[:handler, :network, :slow] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets
using Nitro

# `Res.stream` replaced `method = "STREAM"` routes (#1021 step 6). It is a real response, so the
# middleware chain applies to it: the headers `Cors`, `SecurityHeaders` and a session add are on the
# wire, which a `STREAM` handler's writes on the raw stream lost.

chunks(req) = Res.stream(; headers = ["Content-Type" => "text/plain"]) do body
    for c in ("a", "b", "c")
        write(body, c)
    end
end
bytes(req) = Res.stream() do body
    write(body, UInt8[0x00, 0x01, 0xff])
    write(body, 0x7f)
end
# A producer slower than the client: each chunk goes out as it is written.
paced(req) = Res.stream() do body
    for i in 1:3
        write(body, string(i))
        Res.pause(body, 0.05) || break
    end
end
fails_at_once(req) = Res.stream(body -> error("boom before any byte"))
fails_later(req) = Res.stream() do body
    write(body, "partial")
    sleep(0.05)
    error("boom after the first chunk")
end
const SECRET_HEADER = "X-Route-Header"
tagged = handle -> req -> Nitro.Core.add_response_headers(handle(req), [SECRET_HEADER => "seen"])
with_cookie = handle -> req -> Nitro.Core.add_response_headers(handle(req), ["Set-Cookie" => "sid=abc; Path=/; HttpOnly"])

function stream_app()
    app = App()
    urlpatterns(app, "",
        path("/chunks", chunks; method = "GET"),
        path("/chunks", chunks; method = "POST"),
        path("/bytes", bytes; method = "GET"),
        path("/paced", paced; method = "GET"),
        path("/fails-at-once", fails_at_once; method = "GET"),
        path("/fails-later", fails_later; method = "GET"),
        path("/tagged", chunks; method = "GET", middleware = [tagged, with_cookie]),
    )
    return app
end

# The raw bytes of one exchange, for the framing.
function raw(port, request)
    sock = Sockets.connect(Sockets.localhost, port)
    try
        write(sock, request)
        out = IOBuffer()
        reader = @async try
            while !eof(sock)
                write(out, readavailable(sock))
            end
        catch
        end
        timedwait(() -> istaskdone(reader), 15.0; pollint = 0.02)
        return String(take!(out))
    finally
        close(sock)
    end
end

@testset "$kind" for kind in SERVER_KINDS
    app = stream_app()
    port = get_free_port()
    local_url = "http://$HOST:$port"
    serve_fn(kind)(app; port, host = HOST, async = true, show_errors = false, show_banner = false,
                   access_log = nothing,
                   middleware = [Cors(allowed_origins = ["https://app.example.com"]), SecurityHeaders()])
    try
        @testset "the bytes" begin
            r = HTTP.get("$local_url/chunks"; headers = ["Connection" => "close"])
            @test r.status == 200
            @test String(r.body) == "abc"
            @test HTTP.header(r, "Content-Type") == "text/plain"
            @test HTTP.header(r, "Cache-Control") == "no-cache"
            @test HTTP.header(r, "X-Accel-Buffering") == "no"
            @test String(HTTP.post("$local_url/chunks").body) == "abc"
            r = HTTP.get("$local_url/bytes")
            @test r.body == UInt8[0x00, 0x01, 0xff, 0x7f]
            @test HTTP.header(r, "Content-Type") == "application/octet-stream"
            @test String(HTTP.get("$local_url/paced").body) == "123"
        end
        @testset "chunked over HTTP/1.1, the bytes as they come to HTTP/1.0" begin
            wire = raw(port, "GET /chunks HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(wire, "HTTP/1.1 200")
            @test occursin(r"\r\nTransfer-Encoding: chunked\r\n"i, wire)
            @test !occursin(r"\r\nContent-Length:"i, wire)
            @test endswith(wire, "0\r\n\r\n")
            wire10 = raw(port, "GET /chunks HTTP/1.0\r\nHost: x\r\n\r\n")
            @test startswith(wire10, "HTTP/1.1 200")
            @test !occursin(r"Transfer-Encoding"i, wire10)
            @test endswith(wire10, "\r\n\r\nabc")
        end
        @testset "the middleware chain applies (the point of the change)" begin
            r = HTTP.get("$local_url/tagged"; headers = ["Origin" => "https://app.example.com"])
            @test String(r.body) == "abc"
            @test HTTP.header(r, "Access-Control-Allow-Origin") == "https://app.example.com"
            @test HTTP.header(r, "X-Content-Type-Options") == "nosniff"
            @test HTTP.header(r, SECRET_HEADER) == "seen"
            @test occursin("sid=abc", HTTP.header(r, "Set-Cookie"))
        end
        @testset "a producer that throws" begin
            # Before any byte: the producer's failure closes the body, so the response is the head
            # and an empty body, as for `Res.sse` (the failure is logged once, without the bytes).
            r = HTTP.get("$local_url/fails-at-once"; status_exception = false, retry = false)
            @test r.status == 200
            @test isempty(r.body)
            # After its first chunk: what it wrote, then the end of the body.
            wire = raw(port, "GET /fails-later HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            @test startswith(wire, "HTTP/1.1 200")
            @test occursin("partial", wire)
            @test endswith(wire, "0\r\n\r\n")
        end
        @testset "HEAD gets the head only" begin
            r = HTTP.head("$local_url/chunks")
            @test r.status == 200
            @test isempty(r.body)
        end
    finally
        terminate(app)
    end
end
end

@testitem "Res.stream: a client that leaves stops the producer, and the drain ends a paced one, on both servers (#1021 step 6)" tags=[:handler, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets
using Nitro

take_within(ch, secs, timed_out = :timed_out) =
    timedwait(() -> isready(ch), secs) === :ok ? take!(ch) : timed_out
started = Threads.Atomic{Int}(0)
stopped = Channel{Symbol}(Inf)
# Writes until the client goes away: the next write after it throws, and the producer ends.
endless(req) = Res.stream() do body
    Threads.atomic_add!(started, 1)
    try
        while true
            write(body, repeat("x", 1024))
            sleep(0.01)
        end
    finally
        put!(stopped, isopen(body) ? :open : :closed)
    end
end
# Paced with `Res.pause`, which `terminate` wakes at once.
pacer(req) = Res.stream() do body
    Threads.atomic_add!(started, 1)
    while Res.pause(body, 30)
        write(body, ".")
    end
    put!(stopped, :paused_out)
end

@testset "$kind" for kind in SERVER_KINDS
    started[] = 0
    app = App()
    urlpatterns(app, "", path("/endless", endless; method = "GET"), path("/pacer", pacer; method = "GET"))
    port = get_free_port()
    serve_fn(kind)(app; port, host = HOST, async = true, show_errors = false, show_banner = false,
                   access_log = nothing, shutdown_timeout = 10)
    try
        sock = Sockets.connect(Sockets.localhost, port)
        write(sock, "GET /endless HTTP/1.1\r\nHost: x\r\n\r\n")
        @test timedwait(() -> started[] == 1, 15.0; pollint = 0.02) === :ok
        @test occursin("HTTP/1.1 200", String(readavailable(sock)))
        close(sock)
        @test take_within(stopped, 15.0) === :closed

        client = Threads.@spawn try
            HTTP.get("http://$HOST:$port/pacer"; retry = false, readtimeout = 30)
        catch e
            e
        end
        @test timedwait(() -> started[] == 2, 15.0; pollint = 0.02) === :ok
        t0 = time()
        terminate(app)
        @test take_within(stopped, 10.0) === :paused_out
        @test time() - t0 < 5.0                 # woken at once, well before shutdown_timeout
        @test timedwait(() -> istaskdone(client), 10.0) === :ok
    finally
        terminate(app)
    end
end
end

@testitem "Res.stream: write_timeout bounds each write, on both servers (#1021 step 6)" tags=[:handler, :network] setup=[NitroCommon] begin
using Test
using Sockets
using Nitro

take_within(ch, secs, timed_out = :timed_out) =
    timedwait(() -> isready(ch), secs) === :ok ? take!(ch) : timed_out
began = Threads.Atomic{Int}(0)
ended = Channel{Symbol}(Inf)
# Writes 64 KiB as fast as it is taken, for up to 60 s.
flood(req) = Res.stream() do body
    Threads.atomic_add!(began, 1)
    chunk = zeros(UInt8, 64 * 1024)
    t0 = time()
    try
        while time() - t0 < 60
            write(body, chunk)
            yield()
        end
        put!(ended, :ran_out)
    catch e
        put!(ended, isopen(body) ? :threw_open : :cut)
        rethrow()
    end
end

@testset "$kind" for kind in SERVER_KINDS
    began[] = 0
    app = App()
    urlpatterns(app, "", path("/flood", flood; method = "GET"))
    port = get_free_port()
    serve_fn(kind)(app; port, host = HOST, async = true, show_errors = false, show_banner = false,
                   access_log = nothing, write_timeout = 0.5)
    sock = nothing
    try
        # A client that sends the request and never reads: the socket buffers fill, the next write
        # waits, and `write_timeout` ends it.
        sock = Sockets.connect(Sockets.localhost, port)
        write(sock, "GET /flood HTTP/1.1\r\nHost: x\r\n\r\n")
        @test timedwait(() -> began[] == 1, 15.0; pollint = 0.02) === :ok
        t0 = time()
        @test take_within(ended, 20.0) === :cut
        @test time() - t0 < 15.0
    finally
        sock === nothing || close(sock)
        terminate(app)
    end
end
end

@testitem "A STREAM route is refused at registration, naming Res.stream (#1021 step 6)" tags=[:handler, :core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

app = App()
err = try
    urlpatterns(app, "", path("/raw", stream -> nothing; method = "STREAM"))
    nothing
catch e
    e
end
@test err isa ArgumentError
@test occursin("Res.stream", sprint(showerror, err))
@test occursin("upgrade_guide", sprint(showerror, err))
# Lower case too: no request carries it either way.
@test_throws ArgumentError Nitro.Core.register(app, "stream", "/raw2", stream -> nothing)
# A handler typed on the raw stream, under any method.
@test_throws ArgumentError urlpatterns(app, "", path("/typed", (s::HTTP.Stream) -> nothing; method = "GET"))
end
