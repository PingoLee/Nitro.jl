# Nitro's own HTTP/1.1 server (#1021 step 2): the connection loop and the write path, against
# HTTP.jl's server as the oracle, over real sockets. `serve` ran HTTP.jl's server until #1021 step 9;
# since then the oracle is test-only, started here directly with HTTP.jl's public `HTTP.serve!`
# around the same pipeline, never through `serve`.
#
# The same `App`'s pipeline is served twice: by HTTP.jl 2.16's server (`HTTP.serve!` over
# `_pipeline_for(app; …)`) and by `_listen_h1` over the same pipeline, the one `serve` builds. The same raw bytes go to
# both, and what comes back is compared byte for byte: status lines, headers in order, bodies, and
# where each closes. Where the two must differ, the difference is listed with its reason
# (`H1_LOOP_DIFFERS`, and the corpus verdicts in `HTTPJL_DIVERGES`, where Nitro's parser is the
# stricter by decision on #1021).
#
# Nothing is excluded from the comparison for being volatile: HTTP.jl's server writes no `Date` and
# no `Server` header, and neither does Nitro's, so the bytes are deterministic on both sides.

@testsetup module H1Fixtures
using Nitro
import HTTP
using Test
using Sockets
using Random
const NC = Nitro.Core
const H1_HELPERS = joinpath(pkgdir(Nitro), "test", ".helpers")
include(joinpath(H1_HELPERS, "h1", "raw_client.jl"))
include(joinpath(H1_HELPERS, "http1", "verdict.jl"))
include(joinpath(H1_HELPERS, "http1", "corpus_smuggling.jl"))
include(joinpath(H1_HELPERS, "http1", "httpjl_diverges.jl"))
# The converters between Nitro's messages and HTTP.jl's (#1049 step 5b): the oracle server runs the
# pipeline through them (`http_handler`).
include(joinpath(H1_HELPERS, "http_oracle.jl"))

export NC, HTTP, free_port, h1_exchange, h1_statuses, fixture_app, serve_both, stop_both, stop_h1, both, CORPUS_SMUGGLING,
       HTTPJL_DIVERGES, input_bytes, Refused, H1_LOOP_DIFFERS, FIXTURE_FILE, FIXTURE_BYTES

# A file under the static mount's streaming threshold, so both servers answer it from memory
# (the bytes, a `RangeBody` view for a range). A streamed file has its own differential below
# (#1021 step 4).
const FIXTURE_BYTES = Vector{UInt8}(codeunits(join(("line $i of the fixture file" for i in 1:40), '\n')))
const FIXTURE_FILE = "fixture.txt"

"An `App` with one route per response shape the differential covers."
function fixture_app(dir::String)
    write(joinpath(dir, FIXTURE_FILE), FIXTURE_BYTES)
    app = Nitro.App()
    Nitro.urlpatterns(app, "",
        Nitro.path("/json", req -> Nitro.Res.json(Dict("a" => 1, "b" => [1, 2, 3])); method = "GET"),
        Nitro.path("/text", req -> "plain text"; method = "GET"),
        Nitro.path("/echo", req -> Nitro.text(req); method = "POST"),
        Nitro.path("/form", req -> Nitro.Res.json(Nitro.formdata(req)); method = "POST"),
        Nitro.path("/multipart", req -> Nitro.Res.json(sort!(collect(keys(Nitro.multipart(req))))); method = "POST"),
        Nitro.path("/nocontent", req -> Nitro.Res.status(204); method = "GET"),
        Nitro.path("/big", req -> Nitro.Res.send(repeat("x", 10_000)); method = "GET"),
        Nitro.path("/empty", req -> Nitro.Res.status(200); method = "GET"),
        Nitro.path("/ws", ws -> nothing; method = "WEBSOCKET"),
        # A response that closes the connection itself, with its own lowercase `connection` header:
        # the framing headers are written in HTTP.jl's spelling and order.
        Nitro.path("/closing", req -> (r = Response(200, ["connection" => "keep-alive", "X-A" => "1"], "closing");
                                       r.close = true; r); method = "GET"),
        # An HTTP/1.0 response to an HTTP/1.1 request (H1_LOOP_DIFFERS).
        Nitro.path("/http10resp", req -> (r = Response(200, "ten"); r.proto_minor = 0x00; r); method = "GET"),
    )
    Nitro.staticfiles(app, dir, "static")
    return app
end

"A loopback port nothing listens on, for `serve`, which takes no port 0."
function free_port()
    # From the OS's entropy, not the test RNG, which every item starts from one fixed seed (#764):
    # two parallel runs would otherwise try the same ports in the same order.
    port = 0
    for _ in 1:20
        port = rand(Random.RandomDevice(), 20000:60000)
        try
            close(Sockets.listen(Sockets.localhost, port))
            break
        catch
        end
    end
    return port
end

"""
    serve_both(app; max_body_bytes, read_header_timeout, idle_timeout) -> (http_port, h1)

Serve `app`'s pipeline with HTTP.jl's server (the test-only oracle, `HTTP.serve!`, #1021 step 9) and
with `_listen_h1` (Nitro), at the same limits and timeouts, each on its own loopback port. The
oracle is kept in `ORACLES` under the loop's port, so `stop_both` can close it.
"""
const ORACLES = Dict{Int,Any}()

function serve_both(app; max_body_bytes::Int = 4096, read_header_timeout::Real = 5.0,
                    idle_timeout::Real = 5.0)
    port = free_port()
    pipeline = NC._pipeline_for(app; access_log = nothing)
    oracle = HTTP.serve!(http_handler(pipeline), "127.0.0.1", port; max_body_bytes, read_header_timeout,
                         idle_timeout, allow_h2c = false)
    h1 = NC._listen_h1(pipeline, "127.0.0.1", 0;
                       timeouts = NC.H1Timeouts(read_header_ns = round(Int64, read_header_timeout * 1e9),
                                                idle_ns = round(Int64, idle_timeout * 1e9)),
                       max_body_bytes)
    ORACLES[h1.port] = oracle
    return port, h1
end

# A test's cleanup: the drain, bounded (#1021 step 3). `close` waits for every active connection with
# no limit, so a regression that left one stuck would hang the item until the watchdog, not fail it.
stop_h1(h1) = (NC.AppContext._shutdown_server(h1; timeout = 10.0); nothing)

function stop_both(app, h1)
    stop_h1(h1)
    oracle = pop!(ORACLES, h1.port, nothing)
    oracle === nothing || HTTP.forceclose(oracle)
    Nitro.Core.terminate(app)
    return nothing
end

"The same exchange with both servers: `(HTTP.jl's transcript, Nitro's)`."
both(port::Int, h1, parts; kw...) = (h1_exchange(port, parts; kw...), h1_exchange(h1.port, parts; kw...))

"""
Where Nitro's loop answers differently from HTTP.jl's on purpose: case or exchange id => why.
"""
const _ORACLE_413 =
    "HTTP.jl's server answers a body over `max_body_bytes` with its own bodyless 413; Nitro answers it with " *
    "`serve`'s 413, whose body names the limit (`_h1_reject_oversized!`, as `stream_handler` did)"
const H1_LOOP_DIFFERS = Dict{String,String}(
    "HTTP/1.0 response, pipelined" =>
        "a response the handler made HTTP/1.0 without keep-alive: HTTP.jl writes `Connection: close` on a copy " *
        "of its headers and keeps the connection open, so the next request is answered after a response that " *
        "said close; Nitro closes, as the header says (RFC 9112 §9.6)",
    # The oracle is HTTP.jl's request-handler server (`HTTP.serve!`) since #1021 step 9, and it answers
    # these itself, the way HTTP.jl does, where Nitro's `serve` used to answer them through Nitro's own
    # stream handler. The loop still sends what `serve` sent before the switch.
    "413 declared" => _ORACLE_413,
    "413 chunked" => _ORACLE_413,
    "100-continue over the cap" => _ORACLE_413,
    "cl/int64-max-no-body" => _ORACLE_413,
    "HEAD empty" =>
        "HTTP.jl's writer puts `Content-Length: 0` on a HEAD response whose body is empty; Nitro's `serve` wrote " *
        "no length there before the switch (the GET's own length, here none), and the loop keeps that",
    "nothing sent" =>
        "a connection closed before its first byte: the oracle, HTTP.jl 2.16, answers 400; Nitro closes without " *
        "a response (#1089), as HTTP.jl does from 2.17.0 (JuliaWeb/HTTP.jl#1576)",
)
# (Before #1021 step 9 this list also held `expect/100-continue-http10`: HTTP.jl's stream server sent
# `HTTP/1.0 100 Continue` to an HTTP/1.0 client, which RFC 9110 §10.1.1 forbids. HTTP.jl's
# request-handler server, the oracle now, does not, so the two agree there.)
end # module H1Fixtures

@testitem "HTTP/1.1 server: the same bytes as HTTP.jl's server on typical requests (#1021 step 2)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
dir = mktempdir()
app = fixture_app(dir)
port, h1 = serve_both(app)
try
    H = "Host: localhost\r\n"
    form = "a=1&b=two"
    boundary = "XyZ"
    mp = "--$boundary\r\nContent-Disposition: form-data; name=\"f1\"\r\n\r\nv1\r\n" *
         "--$boundary\r\nContent-Disposition: form-data; name=\"f2\"; filename=\"a.txt\"\r\n" *
         "Content-Type: text/plain\r\n\r\nfile body\r\n--$boundary--\r\n"
    exchanges = [
        "json, keep-alive then close"  => ["GET /json HTTP/1.1\r\n$(H)\r\n", "GET /json HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "pipelined pair"               => ["GET /json HTTP/1.1\r\n$(H)\r\nGET /text HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "keep-alive, half-closed"      => ["GET /text HTTP/1.1\r\n$(H)\r\n"],
        "echo"                         => ["POST /echo HTTP/1.1\r\n$(H)Content-Length: 5\r\nConnection: close\r\n\r\nhello"],
        "form"                         => ["POST /form HTTP/1.1\r\n$(H)Content-Type: application/x-www-form-urlencoded\r\nContent-Length: $(sizeof(form))\r\nConnection: close\r\n\r\n$form"],
        "multipart"                    => ["POST /multipart HTTP/1.1\r\n$(H)Content-Type: multipart/form-data; boundary=$boundary\r\nContent-Length: $(sizeof(mp))\r\nConnection: close\r\n\r\n$mp"],
        "static file"                  => ["GET /static/$FIXTURE_FILE HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "static range"                 => ["GET /static/$FIXTURE_FILE HTTP/1.1\r\n$(H)Range: bytes=5-20\r\nConnection: close\r\n\r\n"],
        "static suffix range"          => ["GET /static/$FIXTURE_FILE HTTP/1.1\r\n$(H)Range: bytes=-7\r\nConnection: close\r\n\r\n"],
        "static unsatisfiable range"   => ["GET /static/$FIXTURE_FILE HTTP/1.1\r\n$(H)Range: bytes=99999-\r\nConnection: close\r\n\r\n"],
        "static HEAD"                  => ["HEAD /static/$FIXTURE_FILE HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "404"                          => ["GET /nope HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "405"                          => ["DELETE /json HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "413 declared"                 => ["POST /echo HTTP/1.1\r\n$(H)Content-Length: 5000\r\n\r\n", repeat("y", 5000)],
        "413 chunked"                  => ["POST /echo HTTP/1.1\r\n$(H)Transfer-Encoding: chunked\r\n\r\n", "1388\r\n" * repeat("y", 5000) * "\r\n0\r\n\r\n"],
        "HEAD json"                    => ["HEAD /json HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "HEAD empty"                   => ["HEAD /empty HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "204"                          => ["GET /nocontent HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "big body"                     => ["GET /big HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "HTTP/1.0, closes"             => ["GET /json HTTP/1.0\r\n\r\n"],
        "HTTP/1.0 keep-alive"          => ["GET /json HTTP/1.0\r\nConnection: keep-alive\r\n\r\nGET /text HTTP/1.0\r\n\r\n"],
        "HTTP/1.0 static file"         => ["GET /static/$FIXTURE_FILE HTTP/1.0\r\nConnection: keep-alive\r\n\r\n"],
        "chunked echo"                 => ["POST /echo HTTP/1.1\r\n$(H)Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"],
        "100-continue"                 => ["POST /echo HTTP/1.1\r\n$(H)Content-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n", "hello"],
        "100-continue over the cap"    => ["POST /echo HTTP/1.1\r\n$(H)Content-Length: 99999\r\nExpect: 100-continue\r\n\r\n"],
        "bad request line"             => ["GET\r\n\r\n"],
        "417"                          => ["GET /json HTTP/1.1\r\n$(H)Expect: nonsense\r\n\r\n"],
        "partial head, then EOF"       => ["GET /json HTTP/1.1\r\nHost: loc"],
        "nothing sent"                 => String[],
        "closing response"             => ["GET /closing HTTP/1.1\r\n$(H)\r\n"],
        "closing response to HEAD"     => ["HEAD /closing HTTP/1.1\r\n$(H)\r\n"],
        "HTTP/1.0 response, pipelined" => ["GET /http10resp HTTP/1.1\r\n$(H)\r\nGET /json HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
    ]
    for (name, parts) in exchanges
        a, b = both(port, h1, parts; gap = 0.05)
        if haskey(H1_LOOP_DIFFERS, name)
            @test (name, :still_differs, a != b) == (name, :still_differs, true)
        else
            @test (name, b) == (name, a)
        end
    end
finally
    stop_both(app, h1)
end
end

@testitem "HTTP/1.1 server: bodies over the 1 MiB write piece, byte for byte with HTTP.jl (#1021 step 2)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
# A body over `_H1_WRITE_PIECE_BYTES` goes out in pieces (src/core/h1write.jl): each body type the
# write takes (a `String`, a `Vector{UInt8}`, a buffered file's `Vector` and its `RangeBytes`
# view), framed by length and chunked. A period of 251 bytes, which no piece size divides, so a
# piece sent twice, skipped or misplaced changes the bytes.
n = 2 * NC._H1_WRITE_PIECE_BYTES + 12_345
pattern = UInt8[UInt8(i % 251) for i in 0:(n - 1)]
dir = mktempdir()
write(joinpath(dir, "large.bin"), pattern)
app = Nitro.App()
big_string = String(copy(pattern))
Nitro.urlpatterns(app, "",
    Nitro.path("/string", req -> Response(200, big_string); method = "GET"),
    Nitro.path("/vector", req -> Response(200, copy(pattern)); method = "GET"),
    Nitro.path("/chunked", req -> Response(200, ["Transfer-Encoding" => "chunked"], big_string); method = "GET"),
)
Nitro.staticfiles(app, dir, "static")
port, h1 = serve_both(app)
try
    H = "Host: localhost\r\nConnection: close\r\n"
    for (name, request) in [
            "String body"         => "GET /string HTTP/1.1\r\n$(H)\r\n",
            "Vector body"         => "GET /vector HTTP/1.1\r\n$(H)\r\n",
            "chunked String body" => "GET /chunked HTTP/1.1\r\n$(H)\r\n",
            "buffered file"       => "GET /static/large.bin HTTP/1.1\r\n$(H)\r\n",
            "range of it"         => "GET /static/large.bin HTTP/1.1\r\n$(H)Range: bytes=100-$(n - 50)\r\n\r\n",
        ]
        a, b = both(port, h1, [request])
        @test (name, sizeof(b) > n - 200) == (name, true)
        @test (name, b == a) == (name, true)
    end
finally
    stop_both(app, h1)
end
end

@testitem "HTTP/1.1 server: corpus 1 sent as raw bytes, against HTTP.jl and the corpus verdict (#1021 step 2)" tags=[:core, :network, :security] setup=[NitroCommon, H1Fixtures] begin
using Test
dir = mktempdir()
app = fixture_app(dir)
port, h1 = serve_both(app; read_header_timeout = 2.0, idle_timeout = 2.0)
try
    for c in CORPUS_SMUGGLING
        bytes = input_bytes(c)
        a, b = both(port, h1, [bytes])
        if haskey(HTTPJL_DIVERGES, c.id)
            # Nitro's parser is the stricter where HTTP.jl diverges: the last answer is the corpus's
            # refusal status, whatever HTTP.jl answered.
            tail = c.expected.tail
            if tail isa Refused
                st = h1_statuses(b)
                @test (c.id, isempty(st) ? 0 : last(st)) == (c.id, tail.status)
            end
        elseif haskey(H1_LOOP_DIFFERS, c.id)
            @test (c.id, :still_differs, a != b) == (c.id, :still_differs, true)
        else
            @test (c.id, b) == (c.id, a)
        end
    end
finally
    stop_both(app, h1)
end
end

@testitem "HTTP/1.1 server: 100-continue, chunked trailers, the header cap, WEBSOCKET 501 (#1021 step 2)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
using Sockets
const SHARED = Response(200, ["Content-Type" => "text/plain"], "shared")   # nitro-core §4
app = Nitro.App()
Nitro.urlpatterns(app, "",
    Nitro.path("/echo", req -> Nitro.text(req); method = "POST"),
    Nitro.path("/trailers", req -> Nitro.Res.json(Dict(k => v for (k, v) in req.trailers)); method = "POST"),
    Nitro.path("/shared", req -> SHARED; method = "GET"),
    Nitro.path("/ws", ws -> nothing; method = "WEBSOCKET"),
)
h1 = NC._listen_h1(NC._pipeline_for(app; access_log = nothing), "127.0.0.1", 0; max_body_bytes = 1024)
try
    H = "Host: localhost\r\n"
    @testset "100 Continue is sent before the body is read, and only when asked for" begin
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            write(sock, "POST /echo HTTP/1.1\r\n$(H)Content-Length: 5\r\nExpect: 100-continue\r\n\r\n")
            interim = String(read(sock, sizeof("HTTP/1.1 100 Continue\r\n\r\n")))
            @test interim == "HTTP/1.1 100 Continue\r\n\r\n"
            write(sock, "hello")
            @test startswith(String(readavailable(sock)), "HTTP/1.1 200 OK")
        finally
            close(sock)
        end
        reply = h1_exchange(h1.port, ["POST /echo HTTP/1.1\r\n$(H)Content-Length: 5\r\nConnection: close\r\n\r\nhello"])
        @test !occursin("100 Continue", reply) && endswith(reply, "\r\n\r\nhello")
        # Over the cap: refused before any read, and no 100, so the client never sends the body.
        reply = h1_exchange(h1.port, ["POST /echo HTTP/1.1\r\n$(H)Content-Length: 4096\r\nExpect: 100-continue\r\n\r\n"])
        @test h1_statuses(reply) == [413]
    end
    @testset "a chunked body's trailers reach the request" begin
        reply = h1_exchange(h1.port, ["POST /trailers HTTP/1.1\r\n$(H)Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n" *
                                      "3\r\nabc\r\n0\r\nX-Checksum: 42\r\n\r\n"])
        @test h1_statuses(reply) == [200]
        @test endswith(reply, "{\"X-Checksum\":\"42\"}")
    end
    @testset "100 header lines are accepted, 101 refused with 431" begin
        hdrs(n) = join(("X-H$i: v\r\n" for i in 1:n))
        # `Host` and `Connection` count: 98 + 2 lines, then 99 + 2.
        @test h1_statuses(h1_exchange(h1.port, ["GET /shared HTTP/1.1\r\n$(H)$(hdrs(98))Connection: close\r\n\r\n"])) == [200]
        @test h1_statuses(h1_exchange(h1.port, ["GET /shared HTTP/1.1\r\n$(H)$(hdrs(99))Connection: close\r\n\r\n"])) == [431]
    end
    @testset "a shared response is sent again, whole (nitro-core §4)" begin
        reply = h1_exchange(h1.port, ["GET /shared HTTP/1.1\r\n$(H)\r\nGET /shared HTTP/1.1\r\n$(H)\r\nGET /shared HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"])
        @test h1_statuses(reply) == [200, 200, 200]
        @test count("shared", reply) == 3
        @test SHARED.body == "shared" && !SHARED.close
    end
    @testset "a WEBSOCKET route upgrades (#1021 step 5)" begin
        upgrade = "GET /ws HTTP/1.1\r\n$(H)Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" *
                  "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        # The handler returns at once, so the session closes: the 101 with RFC 6455's example
        # accept key, then nothing else on the connection.
        reply = h1_exchange(h1.port, [upgrade])
        @test h1_statuses(reply) == [101]
        @test occursin("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n", reply)
    end
finally
    stop_h1(h1)
end
end

@testitem "HTTP/1.1 server: timeouts, a client that leaves mid-body, close() (#1021 step 2)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
using Sockets
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/echo", req -> Nitro.text(req); method = "POST"),
                           Nitro.path("/ok", req -> "ok"; method = "GET"))
pipeline = NC._pipeline_for(app; access_log = nothing)
H = "Host: localhost\r\n"
wait_for(f; limit = 10.0) = timedwait(f, limit; pollint = 0.01) === :ok
h1 = NC._listen_h1(pipeline, "127.0.0.1", 0;
                   timeouts = NC.H1Timeouts(read_header_ns = 300_000_000, idle_ns = 300_000_000))
try
    @testset "a head that never ends is answered 408 at the head deadline" begin
        t0 = time()
        reply = h1_exchange(h1.port, ["GET /ok HTTP/1.1\r\n$(H)"]; halfclose = false)
        @test h1_statuses(reply) == [408]
        @test occursin("Connection: close", reply)
        @test time() - t0 < 5
    end
    @testset "a fresh connection that sends nothing is answered 408" begin
        @test h1_statuses(h1_exchange(h1.port, String[]; halfclose = false)) == [408]
    end
    # #1089, as HTTP.jl#1576: a connection that ends before its first byte sent no request.
    @testset "a fresh connection that closes without a byte gets no response" begin
        @test h1_exchange(h1.port, String[]) == ""
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)
    end
    @testset "a full request, then a half-close, is answered 200" begin
        reply = h1_exchange(h1.port, ["GET /ok HTTP/1.1\r\n$(H)\r\n"])
        @test h1_statuses(reply) == [200]
        @test endswith(reply, "ok")
    end
    @testset "a head that started, then a half-close, is still answered 400" begin
        reply = h1_exchange(h1.port, ["G"])
        @test h1_statuses(reply) == [400]
        @test occursin("Connection: close", reply)
    end
    @testset "an idle keep-alive connection is closed at the idle deadline, without a word" begin
        t0 = time()
        reply = h1_exchange(h1.port, ["GET /ok HTTP/1.1\r\n$(H)\r\n"]; halfclose = false)
        @test h1_statuses(reply) == [200]
        @test endswith(reply, "ok")
        @test time() - t0 < 5
    end
    @testset "the head deadline does not bound the body (read_timeout off)" begin
        head = "POST /echo HTTP/1.1\r\n$(H)Content-Length: 5\r\nConnection: close\r\n\r\n"
        reply = h1_exchange(h1.port, [head, "hello"]; gap = 0.6, halfclose = false)
        @test h1_statuses(reply) == [200] && endswith(reply, "hello")
    end
    @testset "a client that leaves mid-body costs nothing lasting" begin
        sock = Sockets.connect(Sockets.localhost, h1.port)
        write(sock, "POST /echo HTTP/1.1\r\n$(H)Content-Length: 1000\r\n\r\n" * repeat("z", 10))
        sleep(0.1)
        close(sock)
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)
        @test h1_statuses(h1_exchange(h1.port, ["GET /ok HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"])) == [200]
    end
finally
    stop_h1(h1)
end

@testset "read_timeout bounds the body: 408" begin
    s = NC._listen_h1(pipeline, "127.0.0.1", 0; timeouts = NC.H1Timeouts(read_ns = 300_000_000))
    try
        head = "POST /echo HTTP/1.1\r\n$(H)Content-Length: 5\r\n\r\n"
        reply = h1_exchange(s.port, [head, "he"]; halfclose = false)
        @test h1_statuses(reply) == [408]
    finally
        stop_h1(s)
    end
end

@testset "write_timeout bounds a write the client does not read" begin
    # A 64 MiB body to a client that never reads, a 0.3 s write deadline, the idle and read timeouts
    # off. The loop writes a body in pieces of at most `_H1_WRITE_PIECE_BYTES`: on Windows one large
    # send is accepted whole into the kernel and returns at once, so the write never waited and the
    # deadline had nothing to end, while the connection went on to wait for a next request for ever.
    big = repeat("w", 64 * 1024 * 1024)
    app2 = Nitro.App()
    Nitro.urlpatterns(app2, "", Nitro.path("/big", req -> big; method = "GET"))
    s = NC._listen_h1(NC._pipeline_for(app2; access_log = nothing), "127.0.0.1", 0;
                      timeouts = NC.H1Timeouts(write_ns = 300_000_000, idle_ns = 0))
    try
        sock = Sockets.connect(Sockets.localhost, s.port)
        t0 = time()
        write(sock, "GET /big HTTP/1.1\r\n$(H)\r\n")   # and never read
        # Registered first, or the wait below proves nothing: it polls once at once, and a count of 0
        # read before the connection task has registered passes it. That is how the earlier form of
        # this test passed on windows-latest at 1 thread in 0.1 s, under the 0.3 s deadline, while
        # the same connection at 2 threads stayed open for the whole 20 s (CI on c2b2e4f).
        @test wait_for(() -> NC._h1_open_connections(s) == 1)
        closed = wait_for(() -> NC._h1_open_connections(s) == 0; limit = 20.0)
        elapsed = time() - t0
        @test closed
        # Not before the deadline: it is armed after the head is read, so the close comes at least
        # `write_timeout` after the request was sent.
        @test elapsed >= 0.3
        if closed
            # Closed by the write deadline, mid-body: the client gets less than the response. With
            # the idle and read timeouts off, and the client still connected, nothing else ends a
            # connection in the middle of a response. (Read only once the server has closed, so
            # this ends at its EOF; a reset is an end too.)
            received = 0
            try
                while !eof(sock)
                    received += length(readavailable(sock))
                end
            catch err
                err isa Base.IOError || rethrow()
            end
            @test received < sizeof(big)
        end
        close(sock)
    finally
        stop_h1(s)
    end
end

@testset "close() stops accepting and closes idle connections" begin
    s = NC._listen_h1(pipeline, "127.0.0.1", 0)
    sock = Sockets.connect(Sockets.localhost, s.port)
    write(sock, "GET /ok HTTP/1.1\r\n$(H)\r\n")
    first = String(readavailable(sock))
    @test startswith(first, "HTTP/1.1 200")
    @test wait_for(() -> NC._h1_open_connections(s) == 1)
    close(s)
    @test !isopen(s)
    @test wait_for(() -> NC._h1_open_connections(s) == 0)
    @test eof(sock)
    close(sock)
    @test wait_for(() -> istaskdone(s.accept_task[]))
    @test_throws Base.IOError Sockets.connect(Sockets.localhost, s.port)
end
end

@testitem "HTTP/1.1 server: a pipeline that throws is answered 500 and logged once (#1021 step 2)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/boom", req -> error("boom"); method = "GET"))
logger = Test.TestLogger(min_level = Base.CoreLogging.Error)
# The server is started INSIDE the logger: a task inherits its logger when it is created, and the
# request task descends from the accept task `_listen_h1` starts.
reply = Base.CoreLogging.with_logger(logger) do
    h1 = NC._listen_h1(NC._pipeline_for(app; access_log = nothing, catch_errors = false), "127.0.0.1", 0)
    try
        h1_exchange(h1.port, ["GET /boom HTTP/1.1\r\nHost: localhost\r\n\r\n"])
    finally
        stop_h1(h1)
    end
end
@test h1_statuses(reply) == [500]
@test occursin("Connection: close", reply)
records = lock(() -> copy(logger.logs), logger.lock)
failed = filter(r -> r.message == "Request failed outside the error handler", records)
@test length(failed) == 1
# The record carries `loggable(err)`, never the live exception (#613).
@test only(failed).kwargs[:exception][1] isa Nitro.Core.Errors.LoggedException
end

@testitem "serve's handle is public as Nitro.H1Server, not exported (#1038)" tags=[:core, :network] setup=[NitroCommon] begin
# `serve(app; async = true)` returns Nitro's own handle (#1021 step 9). It is public at the package
# root, as `Nitro.CancelToken` is, so an app can name it in a typed field without reaching into
# `Nitro.Core`, and it is not exported, so `using Nitro` does not bring a protocol-specific name.
using Test
@test Base.ispublic(Nitro, :H1Server)
@test !Base.isexported(Nitro, :H1Server)
# `names` lists a module's public names, not only its exports (Julia 1.11+), as it lists `CancelToken`:
# the name is in it, and `using Nitro` still does not bring it in.
@test :H1Server in names(Nitro)
# A fresh module's `using Nitro` binds `serve` and not `H1Server`. Read in the latest world: the
# `using` is evaluated after this item started, and bindings are partitioned by world age.
let m = Module()
    Core.eval(m, :(using Nitro))
    @test Base.invokelatest(isdefined, m, :serve)
    @test !Base.invokelatest(isdefined, m, :H1Server)
end
@test Nitro.H1Server === Nitro.Core.H1Server

# The docs' typed-field example (docs/src/api/app.md): the field holds what `serve` returns.
mutable struct Running
    server::Union{Nothing, Nitro.H1Server}
end
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/", req -> "ok"; method = "GET"))
running = Running(nothing)
try
    running.server = Nitro.serve(app; host = HOST, port = 0, async = true, show_banner = false,
                                 access_log = nothing)
    @test running.server isa Nitro.H1Server
    @test isopen(running.server) && running.server.port > 0
finally
    Nitro.terminate(app)
end
@test !isopen(running.server)
end

@testitem "WEBSOCKET routes answer 501 to an internalrequest, which has no raw connection (#1021 step 2)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
import HTTP
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/ws", ws -> nothing; method = "WEBSOCKET"))
upgrade = ["Upgrade" => "websocket", "Connection" => "Upgrade", "Sec-WebSocket-Version" => "13",
           "Sec-WebSocket-Key" => "dGhlIHNhbXBsZSBub25jZQ=="]
@test Nitro.internalrequest(app, Request("GET", "/ws", upgrade)).status == 501
# Not an upgrade: the documented 426/400, as before (#384).
@test Nitro.internalrequest(app, Request("GET", "/ws")).status == 426
end

@testitem "HTTP/1.1 server: the lingering close, on every path where the client may still be sending (#1027)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
using Sockets

# A connection closed with unread input is reset by the kernel, and a reset can make the client drop
# a response it had received but not read (Windows does so at once). Nitro's loop half-closes, then
# reads and discards until the client's EOF or its bounds (`_h1_close_lingering!`), then closes.
H = "Host: localhost\r\n"
wait_for(f; limit = 10.0) = timedwait(f, limit; pollint = 0.005) === :ok

"`/ok` counts itself; `/slow` answers after 0.3 s, so a test can see its connection registered."
function linger_app(hits::Threads.Atomic{Int})
    app = Nitro.App()
    Nitro.urlpatterns(app, "",
        Nitro.path("/ok", req -> (Threads.atomic_add!(hits, 1); "ok"); method = "GET"),
        Nitro.path("/slow", req -> (sleep(0.3); "slow"); method = "GET"))
    return app
end

"""
Read everything until the server's end, from before the first write: `(bytes, how, at)`, where `how`
is `:eof` for a clean close and `:reset` for a failed read, and `at` is when the read ended.
"""
function start_reader(sock)
    seen = IOBuffer()
    at = Ref(0.0)
    task = @async try
        while true
            chunk = readavailable(sock)
            isempty(chunk) && break
            write(seen, chunk)
        end
        at[] = time()
        (String(take!(seen)), :eof)
    catch
        at[] = time()
        (String(take!(seen)), :reset)
    end
    yield()
    return task, at
end
read_result(task) = wait_for(() -> istaskdone(task); limit = 15.0) ? fetch(task) : ("", :timeout)

"The one connection a loop serves, once it is registered."
function the_conn(h1)
    wait_for(() -> NC._h1_open_connections(h1) == 1) || return nothing
    lock(h1.lock) do
        isempty(h1.conns) ? nothing : first(h1.conns)
    end
end

"Write `chunk` until the connection fails or `stop[]`, `pause` seconds apart."
function start_sender(sock, chunk; stop::Threads.Atomic{Bool}, pause::Real = 0.0)
    return @async try
        while !stop[]
            write(sock, chunk)
            pause > 0 && sleep(pause)
        end
    catch
    end
end

@testset "pipelined after Connection: close: the first response, then EOF" begin
    # Two shapes. In one write, both requests reach the server's own read buffer with the first
    # read, so the kernel holds nothing unread when it closes. Written while the first is still
    # being served, the second waits in the kernel's receive buffer, which is the close that resets.
    for (label, first_req, later) in (
            ("Connection: close, one write", "GET /ok HTTP/1.1\r\n$(H)Connection: close\r\n\r\n", false),
            ("HTTP/1.0, one write", "GET /ok HTTP/1.0\r\n\r\n", false),
            ("Connection: close, the next request written while the first is served",
             "GET /slow HTTP/1.1\r\n$(H)Connection: close\r\n\r\n", true))
        hits = Threads.Atomic{Int}(0)
        app = linger_app(hits)
        port = free_port()
        try
            Nitro.serve(app; host = "127.0.0.1", port, async = true, show_banner = false, access_log = nothing)
            sock = Sockets.connect(Sockets.localhost, port)
            try
                reader, _ = start_reader(sock)
                # The client keeps its side open, as a pipelining client does.
                next_req = "GET /ok HTTP/1.1\r\n$(H)\r\n"
                if later
                    write(sock, first_req)
                    sleep(0.1)                              # the `/slow` handler holds 0.3 s
                    write(sock, next_req)
                else
                    write(sock, first_req * next_req)
                end
                reply, how = read_result(reader)
                body = later ? "slow" : "ok"
                whole = count("HTTP/1.", reply) == 1 && endswith(reply, "\r\n\r\n" * body)
                @testset "$label" begin
                    @test hits[] == (later ? 0 : 1)        # the pipelined request is never served
                    # The response in full, then a clean close, on every OS: the loop's lingering close
                    # (#1027). HTTP.jl's server, which `serve` ran until #1021 step 9, reset the
                    # connection when the next request was written while the first was served.
                    @test whole
                    @test how === :eof
                end
            finally
                close(sock)
            end
        finally
            Nitro.Core.terminate(app)
        end
    end
end

hits = Threads.Atomic{Int}(0)
pipeline = NC._pipeline_for(linger_app(hits); access_log = nothing)

@testset "a client that keeps sending is cut off at the byte cap" begin
    h1 = NC._listen_h1(pipeline, "127.0.0.1", 0)
    sock = Sockets.connect(Sockets.localhost, h1.port)
    stop = Threads.Atomic{Bool}(false)
    try
        reader, _ = start_reader(sock)
        write(sock, "GET /slow HTTP/1.1\r\n$(H)Connection: close\r\n\r\n")
        c = the_conn(h1)                                   # reached: registered, the handler sleeping
        @test c isa NC.H1Conn
        start_sender(sock, zeros(UInt8, 64 * 1024); stop)  # as fast as the socket takes it
        reply, _ = read_result(reader)
        @test startswith(reply, "HTTP/1.1 200") && endswith(reply, "\r\n\r\nslow")
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)   # ended
        if c isa NC.H1Conn
            @test c.linger_end == NC.Messages._LINGER_BYTES
            @test c.lingered >= NC.Constants.H1_LINGER_BYTES
        end
    finally
        stop[] = true
        close(sock)
        stop_h1(h1)
    end
end

@testset "a client that keeps sending slowly is cut off at the time cap" begin
    h1 = NC._listen_h1(pipeline, "127.0.0.1", 0)
    sock = Sockets.connect(Sockets.localhost, h1.port)
    stop = Threads.Atomic{Bool}(false)
    try
        reader, eof_at = start_reader(sock)
        write(sock, "GET /slow HTTP/1.1\r\n$(H)Connection: close\r\n\r\n")
        c = the_conn(h1)
        @test c isa NC.H1Conn
        # 1 KiB every 20 ms: about 25 KiB in the 500 ms cap, far below the byte cap.
        start_sender(sock, zeros(UInt8, 1024); stop, pause = 0.02)
        reply, how = read_result(reader)
        # The half-close: the client reads the response and the server's FIN at once.
        @test how === :eof
        @test startswith(reply, "HTTP/1.1 200") && endswith(reply, "\r\n\r\nslow")
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)
        lingered_s = time() - eof_at[]
        @test lingered_s >= 0.4                           # the cap, not an early close
        @test lingered_s < 3.0                            # and not past it
        if c isa NC.H1Conn
            @test c.linger_end == NC.Messages._LINGER_TIME
            @test 0 < c.lingered < NC.Constants.H1_LINGER_BYTES
        end
    finally
        stop[] = true
        close(sock)
        stop_h1(h1)
    end
end

@testset "a client that closes after the response ends the linger at its EOF" begin
    h1 = NC._listen_h1(pipeline, "127.0.0.1", 0)
    sock = Sockets.connect(Sockets.localhost, h1.port)
    try
        reader, _ = start_reader(sock)
        write(sock, "GET /slow HTTP/1.1\r\n$(H)Connection: close\r\n\r\n")
        c = the_conn(h1)
        @test c isa NC.H1Conn
        reply, how = read_result(reader)
        @test how === :eof && endswith(reply, "\r\n\r\nslow")
        t0 = time()
        close(sock)
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)
        @test time() - t0 < 0.4                           # the client's EOF, not the time cap
        c isa NC.H1Conn && @test c.linger_end == NC.Messages._LINGER_EOF
    finally
        close(sock)
        stop_h1(h1)
    end
end

@testset "a 413 over the swallow budget still reaches the client" begin
    # A declared body past `_MAX_SWALLOW_BYTES` is not swallowed: the refusal is written at once,
    # while the client is still sending. Both servers then half-close and drain (HTTP.jl's
    # `_drain_before_close!` for an unread body; the loop's lingering close).
    app = linger_app(Threads.Atomic{Int}(0))
    Nitro.urlpatterns(app, "", Nitro.path("/up", req -> "never"; method = "POST"))
    port = free_port()
    stop = Threads.Atomic{Bool}(false)
    try
        Nitro.serve(app; host = "127.0.0.1", port, async = true, show_banner = false, access_log = nothing,
                    max_body_bytes = 1024)
        sock = Sockets.connect(Sockets.localhost, port)
        try
            reader, _ = start_reader(sock)
            declared = 8 * 1024 * 1024
            @test declared > NC._MAX_SWALLOW_BYTES
            write(sock, "POST /up HTTP/1.1\r\n$(H)Content-Length: $(declared)\r\n\r\n")
            start_sender(sock, zeros(UInt8, 64 * 1024); stop)
            reply, _ = read_result(reader)
            @test startswith(reply, "HTTP/1.1 413")
            @test occursin("exceeds the configured limit", reply)
        finally
            stop[] = true
            close(sock)
        end
        @test wait_for(() -> open_connections(app) == 0)
    finally
        stop[] = true
        Nitro.Core.terminate(app)
    end
end
end

@testitem "HTTP/1.1 server: a streamed file and an SSE stream, byte for byte with HTTP.jl (#1021 step 4)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
using Random

# The two bodies the loop writes over its own connection since #1021 step 4, held to `serve`'s
# bytes: a mounted file over its `stream_threshold` (Nitro's `SeekableFileBody`, in FIXED framing,
# 64 KiB chunks) and an `SSEStream` (CHUNKED, the head with the first event).
H = "Host: localhost\r\n"
dir = mktempdir()
big = rand(Random.RandomDevice(), UInt8, 1_500_000)
write(joinpath(dir, "big.bin"), big)
app = Nitro.App()
function three_events(req)
    return Nitro.Res.sse(req) do events
        for i in 1:3
            write(events, Nitro.SSEEvent("event-$i"; event = "e", id = string(i)))
            sleep(0.05)
        end
    end
end
Nitro.urlpatterns(app, "", Nitro.path("/sse", three_events; method = "GET"),
                  Nitro.path("/sse", three_events; method = "HEAD"))
Nitro.staticfiles(app, dir, "files"; stream_threshold = 64 * 1024)
port, h1 = serve_both(app)
try
    # The validators the mount computes per request, from the file: the same for both servers.
    first_reply = h1_exchange(port, ["GET /files/big.bin HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"])
    etag = match(r"(?i)\r\nETag: ([^\r]+)\r\n", first_reply)[1]
    exchanges = [
        "whole file"           => ["GET /files/big.bin HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "one range"            => ["GET /files/big.bin HTTP/1.1\r\n$(H)Range: bytes=70000-200000\r\nConnection: close\r\n\r\n"],
        "suffix range"         => ["GET /files/big.bin HTTP/1.1\r\n$(H)Range: bytes=-100\r\nConnection: close\r\n\r\n"],
        "unsatisfiable range"  => ["GET /files/big.bin HTTP/1.1\r\n$(H)Range: bytes=9999999-\r\nConnection: close\r\n\r\n"],
        "HEAD"                 => ["HEAD /files/big.bin HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
        "304"                  => ["GET /files/big.bin HTTP/1.1\r\n$(H)If-None-Match: $(etag)\r\nConnection: close\r\n\r\n"],
        "412"                  => ["GET /files/big.bin HTTP/1.1\r\n$(H)If-Match: \"other\"\r\nConnection: close\r\n\r\n"],
        "keep-alive, then 304" => ["GET /files/big.bin HTTP/1.1\r\n$(H)Range: bytes=0-9\r\n\r\nGET /files/big.bin HTTP/1.1\r\n$(H)If-None-Match: $(etag)\r\nConnection: close\r\n\r\n"],
        "HTTP/1.0"             => ["GET /files/big.bin HTTP/1.0\r\n\r\n"],
        "SSE HEAD"             => ["HEAD /sse HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"],
    ]
    for (name, parts) in exchanges
        expected, got = both(port, h1, parts)
        @test (name, got) == (name, expected)
    end
    @test endswith(first_reply, String(copy(big)))
    # SSE: frame boundaries depend on when the writer reads, on both servers, so the head is compared
    # exactly and the body once de-chunked; each frame must be well formed.
    function dechunk(s)
        body = IOBuffer()
        i = 1
        while true
            j = findnext("\r\n", s, i)
            n = parse(Int, s[i:first(j)-1]; base = 16)
            n == 0 && return (String(take!(body)), s[last(j)+1:end])
            write(body, s[last(j)+1:last(j)+n])
            @test s[last(j)+n+1:last(j)+n+2] == "\r\n"
            i = last(j) + n + 3
        end
    end
    for _ in 1:2
        expected, got = both(port, h1, ["GET /sse HTTP/1.1\r\n$(H)Connection: close\r\n\r\n"])
        he, hg = findfirst("\r\n\r\n", expected), findfirst("\r\n\r\n", got)
        @test hg !== nothing && he !== nothing
        @test got[1:last(hg)] == expected[1:last(he)]
        @test occursin("\r\nTransfer-Encoding: chunked\r\n", got)
        be, te = dechunk(expected[last(he)+1:end])
        bg, tg = dechunk(got[last(hg)+1:end])
        @test bg == be == join(("event: e\nid: $i\ndata: event-$i\n\n" for i in 1:3))
        @test tg == te == "\r\n"
    end
finally
    stop_both(app, h1)
end
end

@testitem "HTTP/1.1 server: a body read's allocations are pinned, fixed-length and chunked (#1040)" tags=[:core, :network] setup=[NitroCommon] begin
# The loop's body read (`_h1_read_body!`, src/core/h1conn.jl) allocates per request with a body, so
# a regression there costs every such request and nothing else would fail: #535 pinned HTTP.jl's
# read, and #1021 step 9 removed it with HTTP.jl's server. This pins the loop's, for a fixed-length
# and a chunked body of the same size.
#
# The request's bytes are put in the connection's read buffer, as `_h1_fill!` leaves them when the
# whole request has arrived, so the read never touches the socket and the count is the read's own,
# not the network's. The connection itself is a real loopback accept, since `H1Conn` holds a
# Reseau socket. The head is parsed once, outside the measurement; each call reads the body again
# from the same buffered bytes. A chunked read ends with `_h1_take_trailers!`, which the loop calls
# after every chunked body, so each call starts from a fresh decoder.
#
# Each read allocates the body once: its bound is the body, plus the read's own overhead, plus half a
# body of margin. A chunked read sizes its body by the bytes already received before it decodes into
# it (`_h1_read_chunked_body!`), so a body that arrived whole costs one allocation, plus the fresh
# decoder every chunked body gets and its trailer vector. It used to grow by `append!` from empty,
# three buffers at this size (4,096, 10,752 and 24,384 bytes), about 3.2 bodies. One more copy of
# the body (12 KiB) breaks either bound, and the positive controls below show it does. Calibrated at
# `-O0` (as CI runs) and at the default, under `--check-bounds=yes` (as `Pkg.test` forces): 12,408
# bytes (fixed) and 12,760 (chunked) at both; the chunked read measured 39,720 before.
using Test
using Nitro
import Sockets
const NC = Nitro.Core
const U = NC.Util
const R = NC.Reseau

const BODY = 12 * 1024          # head and body fit the 16 KiB read buffer (`_H1_READ_BUFFER_BYTES`)
const CHUNK = 4 * 1024
const FIXED_CEILING = BODY + 512 + BODY ÷ 2
const CHUNKED_CEILING = BODY + 512 + BODY ÷ 2
const payload = UInt8[UInt8('a' + i % 26) for i in 0:BODY-1]
const fixed = Vector{UInt8}(codeunits("POST /f HTTP/1.1\r\nHost: x\r\nContent-Length: $BODY\r\n\r\n"))
append!(fixed, payload)
const chunked = Vector{UInt8}(codeunits("POST /c HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"))
for i in 1:CHUNK:BODY
    append!(chunked, codeunits(string(CHUNK; base = 16) * "\r\n"))
    append!(chunked, view(payload, i:i+CHUNK-1))
    append!(chunked, codeunits("\r\n"))
end
append!(chunked, codeunits("0\r\n\r\n"))
@test length(chunked) <= NC._H1_READ_BUFFER_BYTES

const limits = U.HTTP1Limits()
const opts = NC.H1Options(NC.H1Timeouts(), limits, Int64(0), Pair{String,String}[])
listener = R.TCP.listen("tcp", "127.0.0.1:0"; backlog = 4, reuseaddr = false)
client = Sockets.connect(Sockets.IPv4(127, 0, 0, 1), Int(R.TCP.addr(listener).port))
tcp = R.TCP.accept(listener)
try
    conn = NC.H1Conn(tcp)
    # The request's bytes in the read buffer, as a whole request leaves them.
    function buffer!(wire)
        copyto!(conn.buf, 1, wire, 1, length(wire))
        conn.lo, conn.hi = 1, length(wire)
        return nothing
    end
    buffer!(fixed)
    fixed_head = NC._h1_read_head!(conn, limits)::U.HTTP1Head
    @test fixed_head.framing == U.HTTP1_FRAMING_LENGTH && fixed_head.content_length == BODY
    buffer!(chunked)
    chunked_head = NC._h1_read_head!(conn, limits)::U.HTTP1Head
    @test chunked_head.framing == U.HTTP1_FRAMING_CHUNKED

    function read_fixed()
        conn.lo, conn.hi = 1 + fixed_head.consumed, length(fixed)
        return NC._h1_read_body!(conn, fixed_head, opts)
    end
    function read_chunked()
        conn.lo, conn.hi = 1 + chunked_head.consumed, length(chunked)
        body = NC._h1_read_body!(conn, chunked_head, opts)
        NC._h1_take_trailers!(conn)
        return body
    end
    buffer!(fixed)
    @test read_fixed() == payload
    buffer!(chunked)
    @test read_chunked() == payload
    @test conn.lo == length(chunked) + 1          # the whole chunked body, terminator included

    buffer!(fixed)
    @testset let fixed_read = allocs(read_fixed), copied = allocs(() -> copy(read_fixed()))
        @test fixed_read.bytes <= FIXED_CEILING
        @test copied.bytes > FIXED_CEILING               # positive control: one more copy breaks it
    end
    buffer!(chunked)
    @testset let chunked_read = allocs(read_chunked), copied = allocs(() -> copy(read_chunked()))
        @test chunked_read.bytes <= CHUNKED_CEILING
        @test copied.bytes > CHUNKED_CEILING             # positive control
    end
finally
    close(tcp)
    close(client)
    close(listener)
end
end

@testitem "HTTP/1.1 server: serve's reuseaddr reaches the listening socket (#1040)" tags=[:core, :network] setup=[NitroCommon] begin
# `serve(reuseaddr = …)` is handed to Reseau's `TCP.listen` (`_h1_start`, src/core/h1server.jl).
# Read back from the socket the loop listens on, so a keyword dropped on the way fails here: the
# contract test pins the Reseau internals this reads (test/reseau_internals_contract_tests.jl).
#
# Reseau never sets `SO_REUSEADDR` on a Windows TCP listener, whatever `reuseaddr` says: there it
# would mean "bind over a live listener", not "rebind a port in TIME_WAIT", which Windows allows
# without it (Reseau's `TCP.listen`; Go and libuv do the same). So the option reads set exactly
# when `reuseaddr` is true and the platform is not Windows. `serve`'s default is
# `reuseaddr = !Sys.iswindows()` (`preprocesskwargs`).
using Test
using Nitro
const NC = Nitro.Core
const SO = NC.Reseau.SocketOps
reuse_set(srv) = SO.get_sockopt_int(srv.listener.fd.pfd.sysfd, SO.SOL_SOCKET, SO.SO_REUSEADDR) != 0
for (kw, expected) in (((; reuseaddr = true), !Sys.iswindows()),
                       ((; reuseaddr = false), false),
                       ((;), !Sys.iswindows()))
    app = Nitro.App()
    Nitro.urlpatterns(app, "", Nitro.path("/", req -> "ok"; method = "GET"))
    srv = Nitro.serve(app; host = HOST, port = 0, async = true, show_banner = false,
                      access_log = nothing, kw...)
    try
        @test srv isa NC.H1Server
        @test (kw, reuse_set(srv)) == (kw, expected)
    finally
        Nitro.terminate(app)
    end
end
end

@testitem "HTTP/1.1 server: accepted connections carry Go's TCP keepalive, best effort" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
# Each accepted connection gets `SO_KEEPALIVE` with Go's timing, 15 s idle / 15 s interval / 9 probes
# (`_h1_keepalive!` in src/core/h1server.jl, `Constants.H1_KEEPALIVE_*`), in place of the kernel's
# (Linux: 7200 s / 75 s / 9), so a peer that vanishes without a FIN is dropped after about 150 s,
# not 2 h. Read back from the accepted socket the way the `reuseaddr` item reads the listener's
# (`SocketOps.get_sockopt_int`, the Reseau internals pinned in test/reseau_internals_contract_tests.jl).
# The option names are Reseau's per platform: Darwin spells the idle knob `TCP_KEEPALIVE`, and
# Windows has the `TCP_KEEP*` names since Windows 10 1709 / Server 2016, readable with `getsockopt`.
#
# The keepalive is best effort, as Go's is: a `set_keepalive!` that throws leaves the connection
# served on the kernel's timing, logged once at `@debug`. `count = 0` forces that failure on every
# platform (Reseau refuses it before any `setsockopt`), through `_listen_h1`'s internal `keepalive`.
using Test
import Sockets
const SO = NC.Reseau.SocketOps

# The one connection the server holds, once it is registered: the keepalive is set before that.
function accepted(srv)
    deadline = time() + 10
    while time() < deadline
        c = lock(() -> isempty(srv.conns) ? nothing : first(srv.conns), srv.lock)
        c === nothing || return c
        sleep(0.01)
    end
    error("no connection was registered")
end
tcp_opt(c, level, name) = Int(SO.get_sockopt_int(c.tcp.fd.pfd.sysfd, level, name))

@testset "what `serve` sets, read back from the accepted socket" begin
    app = Nitro.App()
    Nitro.urlpatterns(app, "", Nitro.path("/", req -> "ok"; method = "GET"))
    srv = Nitro.serve(app; host = HOST, port = 0, async = true, show_banner = false, access_log = nothing)
    client = Sockets.connect(Sockets.IPv4(127, 0, 0, 1), srv.port)
    try
        c = accepted(srv)
        @test tcp_opt(c, SO.SOL_SOCKET, SO.SO_KEEPALIVE) != 0
        @test tcp_opt(c, SO.IPPROTO_TCP, SO.TCP_KEEPIDLE) == 15
        @test tcp_opt(c, SO.IPPROTO_TCP, SO.TCP_KEEPINTVL) == 15
        @test tcp_opt(c, SO.IPPROTO_TCP, SO.TCP_KEEPCNT) == 9
        @test (NC.Constants.H1_KEEPALIVE_IDLE_S, NC.Constants.H1_KEEPALIVE_INTERVAL_S,
               NC.Constants.H1_KEEPALIVE_COUNT) == (15, 15, 9)
    finally
        close(client)
        Nitro.terminate(app)
    end
end

@testset "a keepalive that cannot be set leaves the connection served" begin
    app = Nitro.App()
    Nitro.urlpatterns(app, "", Nitro.path("/", req -> "ok"; method = "GET"))
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    # The server is started INSIDE the logger, so its accept and connection tasks inherit it.
    replies = Base.CoreLogging.with_logger(logger) do
        h1 = NC._listen_h1(NC._pipeline_for(app; access_log = nothing), "127.0.0.1", 0;
                           keepalive = (15, 15, 0))
        try
            [h1_exchange(h1.port, ["GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"])
             for _ in 1:2]
        finally
            stop_h1(h1)
        end
    end
    @test [h1_statuses(r) for r in replies] == [[200], [200]]
    records = lock(() -> copy(logger.logs), logger.lock)
    failed = filter(r -> startswith(string(r.message), "Nitro: TCP keepalive could not be set"), records)
    # Two connections failed; `maxlog = 1` keeps it to one record per logger.
    @test length(failed) == 1
    @test only(failed).level == Base.CoreLogging.Debug
    @test only(failed).kwargs[:exception] isa Nitro.Core.Errors.LoggedException
    Nitro.Core.terminate(app)
end
end

@testitem "HTTP/1.1 server: the bodyless-status rule is HTTP.jl's (#671, #1049)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using HTTP
    # The loop never writes or drains a body for a status RFC 9110 gives no content (1xx, 204, 304):
    # draining one of those, an open-ended body would pin the request, connection and producer tasks
    # (#160). The rule (`_h1_body_allowed`, src/core/h1write.jl) is ported from HTTP.jl, the oracle,
    # and held to it here, past 100..599 too: `Res.sse(req; status::Int)` takes any `Int`. (The contract
    # test pinned it until #1049 step 5b.)
    @test isdefined(HTTP, :_body_allowed_for_status)
    @test all(s -> Nitro.Core._h1_body_allowed(s) == HTTP._body_allowed_for_status(s), 0:999)
end

@testitem "HTTP/1.1 server: read_header_timeout and idle_timeout on the once-a-second sweep (#1068)" tags=[:core, :network, :slow] setup=[NitroCommon, H1Fixtures] begin
using Test
using Sockets
# The sweep wakes every `_H1_SWEEP_S` on a `Timer`, so a timeout fires between its deadline and one
# sweep later; `SLACK` is the scheduling on top (the Timer's wake, the loop's close), generous
# because CI runs at -O0 on shared runners. "Never early" is checked with a small tolerance for the
# client's own clock reads.
SWEEP = NC._H1_SWEEP_S
SLACK = 0.75
EARLY = 0.05
H = "Host: localhost\r\n"
wait_for(f; limit = 10.0) = timedwait(f, limit; pollint = 0.01) === :ok
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/ok", req -> "ok"; method = "GET"))
pipeline = NC._pipeline_for(app; access_log = nothing)
# Read one response to `GET /ok` off `sock`.
function read_ok!(sock)
    got = UInt8[]
    while !endswith(String(copy(got)), "\r\n\r\nok")
        chunk = readavailable(sock)
        isempty(chunk) && break
        append!(got, chunk)
    end
    return String(got)
end
h1 = NC._listen_h1(pipeline, "127.0.0.1", 0;
                   timeouts = NC.H1Timeouts(read_header_ns = 1_000_000_000, idle_ns = 1_000_000_000))
try
    @test isassigned(h1.sweep_task) && !istaskdone(h1.sweep_task[])
    @testset "an idle keep-alive connection closes within idle_timeout + 1 s, quietly (trial $trial)" for trial in 1:3
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            write(sock, "GET /ok HTTP/1.1\r\n$(H)\r\n")
            @test startswith(read_ok!(sock), "HTTP/1.1 200")
            t0 = time()
            rest = read(sock)            # until the server closes it
            dt = time() - t0
            @test isempty(rest)
            @test 1.0 - EARLY <= dt <= 1.0 + SWEEP + SLACK
        finally
            close(sock)
        end
    end
    @testset "a slow head is answered 408 within read_header_timeout + 1 s" begin
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            t0 = time()
            write(sock, "GET /ok HTTP/1.1\r\n")   # and never the rest
            reply = String(read(sock))
            dt = time() - t0
            @test h1_statuses(reply) == [408]
            @test occursin("Connection: close", reply)
            @test 1.0 - EARLY <= dt <= 1.0 + SWEEP + SLACK
        finally
            close(sock)
        end
    end
    @testset "a pipelined head that stalls is answered 408 within read_header_timeout + 1 s" begin
        # One whole request and the start of the next in one write: the loop reads the second head
        # straight after the first response, without going `IDLE`, so the connection is `ACTIVE`
        # while that head stalls. The head's timeout must still fire.
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            t0 = time()
            write(sock, "GET /ok HTTP/1.1\r\n$(H)\r\nGET /ok HTTP/1.1\r\n")
            reply = String(read(sock))
            dt = time() - t0
            @test h1_statuses(reply) == [200, 408]
            @test 1.0 - EARLY <= dt <= 1.0 + SWEEP + SLACK
        finally
            close(sock)
        end
    end
    @testset "a fresh connection that sends nothing is answered 408 within read_header_timeout + 1 s" begin
        t0 = time()
        reply = h1_exchange(h1.port, String[]; halfclose = false)
        dt = time() - t0
        @test h1_statuses(reply) == [408]
        @test 1.0 - EARLY <= dt <= 1.0 + SWEEP + SLACK
    end
    @testset "with the defaults' shape, a keep-alive request arms no Reseau read deadline" begin
        # The point of #1068: the head and idle deadlines live in the connection's field, so Reseau's
        # timer heap is not touched per request. Before #1068 the idle wait armed `idle_timeout` here.
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            for _ in 1:3
                write(sock, "GET /ok HTTP/1.1\r\n$(H)\r\n")
                @test startswith(read_ok!(sock), "HTTP/1.1 200")
            end
            conn = nothing
            @test wait_for(() -> begin
                lock(h1.lock) do
                    for c in h1.conns
                        (@atomic c.state) == NC._H1_IDLE && (conn = c)
                    end
                end
                conn !== nothing
            end)
            @test (@atomic conn.deadline_ns) > Int64(time_ns())
            @test (@atomic conn.tcp.fd.pfd.pd.rd_ns) == 0
            @test (@atomic conn.tcp.fd.pfd.pd.wd_ns) == 0
        finally
            close(sock)
        end
    end
finally
    stop_h1(h1)
end
end

@testitem "HTTP/1.1 server: the sweep never closes a connection whose request arrived first (#1068)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
using Sockets
# The sweep is driven by hand here, with a `now_ns` past every deadline, so "the deadline has
# passed" does not depend on timing. The server's own sweeper runs too, but the deadlines are 60 s
# away, so it finds nothing on its own.
H = "Host: localhost\r\n"
wait_for(f; limit = 10.0) = timedwait(f, limit; pollint = 0.01) === :ok
release = Channel{Nothing}(1)
entered = Channel{Nothing}(1)
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/ok", req -> "ok"; method = "GET"),
                           Nitro.path("/hold", req -> (put!(entered, nothing); take!(release); "held"); method = "GET"))
pipeline = NC._pipeline_for(app; access_log = nothing)
function read_until!(sock, suffix)
    got = UInt8[]
    while !endswith(String(copy(got)), suffix)
        chunk = readavailable(sock)
        isempty(chunk) && break
        append!(got, chunk)
    end
    return String(got)
end
only_conn(s) = lock(s.lock) do
    length(s.conns) == 1 ? first(s.conns) : nothing
end
h1 = NC._listen_h1(pipeline, "127.0.0.1", 0;
                   timeouts = NC.H1Timeouts(read_header_ns = 60_000_000_000, idle_ns = 60_000_000_000))
try
    @testset "a request in progress (ACTIVE) is not touched, whatever the clock says" begin
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            write(sock, "GET /hold HTTP/1.1\r\n$(H)\r\n")
            take!(entered)
            c = only_conn(h1)
            @test c !== nothing && (@atomic c.state) == NC._H1_ACTIVE
            @test NC._h1_sweep!(h1, typemax(Int64)) == 0
            put!(release, nothing)
            @test startswith(read_until!(sock, "\r\n\r\nheld"), "HTTP/1.1 200")
            # Still open, and served again.
            write(sock, "GET /ok HTTP/1.1\r\n$(H)\r\n")
            @test startswith(read_until!(sock, "\r\n\r\nok"), "HTTP/1.1 200")
        finally
            close(sock)
        end
    end
    @testset "a head that arrives after the idle deadline passed, before the sweep, is served" begin
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            write(sock, "GET /ok HTTP/1.1\r\n$(H)\r\n")
            @test startswith(read_until!(sock, "\r\n\r\nok"), "HTTP/1.1 200")
            @test wait_for(() -> (c = only_conn(h1); c !== nothing && (@atomic c.state) == NC._H1_IDLE))
            c = only_conn(h1)
            idle_dl = @atomic c.deadline_ns
            @test idle_dl > 0
            # The first bytes of the next head: the loop leaves the idle wait and writes the head's
            # deadline, later than the idle one, while the connection is still `IDLE`.
            write(sock, "GET /ok HTTP/1.1\r\n")
            @test wait_for(() -> (@atomic c.deadline_ns) != idle_dl)
            @test (@atomic c.state) == NC._H1_IDLE
            # A sweep at an instant past the idle deadline, but not the head's: nothing to close.
            @test NC._h1_sweep!(h1, idle_dl + 1) == 0
            write(sock, "$(H)\r\n")
            @test startswith(read_until!(sock, "\r\n\r\nok"), "HTTP/1.1 200")
        finally
            close(sock)
        end
    end
    @testset "an idle connection past its deadline is closed by the sweep, quietly" begin
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            write(sock, "GET /ok HTTP/1.1\r\n$(H)\r\n")
            @test startswith(read_until!(sock, "\r\n\r\nok"), "HTTP/1.1 200")
            @test wait_for(() -> (c = only_conn(h1); c !== nothing && (@atomic c.state) == NC._H1_IDLE))
            @test NC._h1_sweep!(h1, typemax(Int64)) == 1
            @test isempty(read(sock))
            @test wait_for(() -> NC._h1_open_connections(h1) == 0)
        finally
            close(sock)
        end
    end
    @testset "a slow head past its deadline is answered 408 by the sweep" begin
        @test wait_for(() -> NC._h1_open_connections(h1) == 0)
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            write(sock, "GET /ok HTTP/1.1\r\n")
            @test wait_for(() -> (c = only_conn(h1); c !== nothing && (@atomic c.deadline_ns) > 0))
            @test NC._h1_sweep!(h1, typemax(Int64)) == 1
            @test h1_statuses(String(read(sock))) == [408]
        finally
            close(sock)
        end
    end
finally
    stop_h1(h1)
end
end

@testitem "HTTP/1.1 server: the sweeper's life: started only for a swept timeout, stopped by terminate (#1068)" tags=[:core, :network] setup=[NitroCommon, H1Fixtures] begin
using Test
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/ok", req -> "ok"; method = "GET"))
pipeline = NC._pipeline_for(app; access_log = nothing)
@testset "no sweeper with both swept timeouts off ($(label))" for (label, t) in (
        ("all off", NC.H1Timeouts(read_header_ns = 0, idle_ns = 0)),
        ("only read_timeout and write_timeout", NC.H1Timeouts(read_header_ns = 0, idle_ns = 0,
                                                              read_ns = 1_000_000_000, write_ns = 1_000_000_000)))
    s = NC._listen_h1(pipeline, "127.0.0.1", 0; timeouts = t)
    try
        @test !isassigned(s.sweep_task)
        @test h1_statuses(h1_exchange(s.port, ["GET /ok HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"])) == [200]
    finally
        stop_h1(s)
    end
end
@testset "one sweeper for either swept timeout ($(label))" for (label, t) in (
        ("read_header_timeout", NC.H1Timeouts(read_header_ns = 1_000_000_000, idle_ns = 0)),
        ("idle_timeout", NC.H1Timeouts(read_header_ns = 0, idle_ns = 1_000_000_000)))
    s = NC._listen_h1(pipeline, "127.0.0.1", 0; timeouts = t)
    try
        @test isassigned(s.sweep_task) && !istaskdone(s.sweep_task[])
    finally
        stop_h1(s)
    end
    @test istaskdone(s.sweep_task[])
end
@testset "serve's defaults run the sweeper, and terminate stops it" begin
    app2 = Nitro.App()
    Nitro.urlpatterns(app2, "", Nitro.path("/ok", req -> "ok"; method = "GET"))
    server = Nitro.serve(app2; host = "127.0.0.1", port = 0, async = true, show_banner = false, access_log = nothing)
    try
        @test server isa Nitro.H1Server
        @test isassigned(server.sweep_task)
        task = server.sweep_task[]
        @test !istaskdone(task)
        @test task.sticky == false
    finally
        Nitro.terminate(app2)
    end
    @test istaskdone(server.sweep_task[])
    @test !istaskfailed(server.sweep_task[])
end
@testset "the forced close stops it too" begin
    s = NC._listen_h1(pipeline, "127.0.0.1", 0)
    NC.AppContext._force_close(s)
    @test istaskdone(s.sweep_task[]) && !istaskfailed(s.sweep_task[])
end
@testset "a Ctrl-C that lands in the sweeper stops the server, as one in the accept task does" begin
    # Thrown the way Julia delivers an interrupt to a parked task. The sweeper parks on its `Timer`
    # for a second between microsecond ticks: wait until it is in that `Timer`'s wait queue. Not
    # merely `task.queue !== nothing`: a task spawned and not yet started sits in the scheduler's
    # queue too, and an exception thrown there fails it before its body runs (seen at -O0, 1 thread).
    wait_for(f; limit = 10.0) = timedwait(f, limit; pollint = 0.01) === :ok
    s = NC._listen_h1(pipeline, "127.0.0.1", 0)
    try
        task = s.sweep_task[]
        @test wait_for(() -> istaskstarted(task) && task.queue === s.sweep_timer.cond.waitq)
        schedule(task, InterruptException(); error = true)
        @test wait_for(() -> istaskdone(task))
        @test !istaskfailed(task)
        @test !isopen(s)
        @test wait_for(() -> istaskdone(s.accept_task[]))
        @test !istaskfailed(s.accept_task[])
    finally
        stop_h1(s)
    end
end
end

@testitem "HTTP/1.1 server: chunk framing is bounded, and write_timeout bounds the interim answers (#1149)" tags=[:core, :network, :security] setup=[NitroCommon, H1Fixtures] begin
using Test
import Sockets
const U = NC.Util
const R = NC.Reseau
H = "Host: localhost\r\nTransfer-Encoding: chunked\r\n"
padded(n) = ("1;" * "x"^200 * "\r\na\r\n")^n

@testset "a buffered body" begin
    app = Nitro.App()
    Nitro.urlpatterns(app, "", Nitro.path("/echo", req -> string(length(Nitro.text(req))); method = "POST"))
    h1 = NC._listen_h1(NC._pipeline_for(app; access_log = nothing), "127.0.0.1", 0; max_body_bytes = 100_000)
    ask(body) = h1_exchange(h1.port, ["POST /echo HTTP/1.1\r\n$(H)Connection: close\r\n\r\n" * body])
    try
        reply = ask("1\r\na\r\n"^20_000 * "0\r\n\r\n")
        @test h1_statuses(reply) == [200] && endswith(reply, "\r\n\r\n20000")
        @test h1_statuses(ask(padded(2_000) * "0\r\n\r\n")) == [400]
    finally
        stop_h1(h1)
    end
end

"A connection accepted from a client that has not read or written anything yet."
function with_conn(f, args...)
    listener = R.TCP.listen("tcp", "127.0.0.1:0"; backlog = 4, reuseaddr = false)
    client = Sockets.connect(Sockets.IPv4(127, 0, 0, 1), Int(R.TCP.addr(listener).port))
    tcp = R.TCP.accept(listener)
    try
        f(NC.H1Conn(tcp, args...), client)
    finally
        close(tcp); close(client); close(listener)
    end
end

@testset "the discarded rest of a refused body" begin
    with_conn() do conn, client
        writer = @async try write(client, padded(8_000)) catch; 0 end     # 1.6 MB, under the budget
        done = @async NC._h1_swallow_chunked!(conn, U.HTTP1Limits(), NC._MAX_SWALLOW_BYTES)
        # Refused after some 350 chunks: it returns while the client is still sending, and no last
        # chunk ever comes.
        @test timedwait(() -> istaskdone(done), 10.0; pollint = 0.01) === :ok
        @test !U.chunked_done(conn.decoder)
    end
end

@testset "a client that stops reading cannot hold a 100 Continue" begin
    opts = NC.H1Options(NC.H1Timeouts(), U.HTTP1Limits(), Int64(0), Pair{String,String}[])
    expecting(client, conn) = begin
        write(client, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n")
        NC._h1_read_head!(conn, opts.limits)::U.HTTP1Head
    end
    for (timeout, ended) in ((300_000_000, :ok), (0, :timed_out))       # off: it waits, as before
        with_conn(Int64(timeout)) do conn, client
            head = expecting(client, conn)
            # Fill the socket, so the next write has to wait. More than once: a write that waits can
            # leave free room behind, enough for the 25 bytes of a `100 Continue`.
            junk, stalls = zeros(UInt8, 1024 * 1024), 0
            while stalls < 4
                R.TCP.set_write_deadline!(conn.tcp, Int64(time_ns()) + 200_000_000)
                try
                    write(conn.tcp, junk)
                catch e
                    e isa R.IOPoll.DeadlineExceededError || rethrow()
                    stalls += 1
                end
            end
            R.TCP.set_write_deadline!(conn.tcp, Int64(0))
            read = @async try NC._h1_read_body!(conn, head, opts) catch e; e end
            @test timedwait(() -> istaskdone(read), 1.5; pollint = 0.01) === ended
            ended === :ok && @test istaskdone(read) && NC._h1_timed_out(fetch(read))
        end
    end
    # The deadline goes with the interim answer: one left behind would fail the next write.
    with_conn(Int64(100_000_000)) do conn, client
        head = expecting(client, conn)
        body = @async NC._h1_read_body!(conn, head, opts)
        sleep(0.3)
        @test write(conn.tcp, "later") == 5
        write(client, "hello")
        @test fetch(body) == codeunits("hello")
    end
end
end
