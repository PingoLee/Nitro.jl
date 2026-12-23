@testitem "Request body size limit" tags=[:core, :network, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets
using Nitro

# The ceiling under test. Small on purpose: every assertion here is about the *boundary*, and
# driving 64 MiB through a loopback socket to prove an integer comparison would make this the
# slowest item in the suite for no extra coverage. `DEFAULT_MAX_BODY_BYTES` itself is asserted
# once, by value, at the bottom.
const LIMIT = 1024

urlpatterns("",
    path("/echo", function(req::Request)
        return Dict("n" => length(Nitro.binary(req)))
    end, methods=["POST"]),
)

port = get_free_port()
localhost = "http://$HOST:$port"
serve(port=port, host=HOST, async=true, show_errors=false, show_banner=false,
      access_log=nothing, max_body_bytes=LIMIT)

const CRLF = "\r\n"

# Raw socket driver. HTTP.jl's client normalizes away exactly what this item cares about --
# whether a `100 Continue` interim was emitted, and whether the server closed the connection -- so
# the boundary cases speak HTTP/1.1 directly.
#
# The response is read by FRAMING it (blocking byte reads up to the header terminator, then
# exactly `Content-Length` bytes) rather than by polling. Two things make the obvious approaches
# wrong here: Julia's `TCPSocket` only fills its internal buffer once a read has been initiated,
# so a `bytesavailable` poll reads zero forever; and `eof(sock)` blocks indefinitely on a
# connection the server is deliberately keeping alive. Framing is deterministic under both.
function read_http_response(sock)
    terminator = Vector{UInt8}(CRLF * CRLF)
    head = UInt8[]
    while !(length(head) >= 4 && head[end-3:end] == terminator)
        push!(head, read(sock, UInt8))
    end
    headtext = String(head)
    m = match(r"(?im)^content-length:[ \t]*(\d+)", headtext)
    body = m === nothing ? "" : String(read(sock, parse(Int, m.captures[1])))
    return headtext * body
end

function raw_exchange(payload::String)
    sock = Sockets.connect(HOST, port)
    try
        write(sock, payload)
        return read_http_response(sock)
    finally
        close(sock)
    end
end

function chunked_request(n::Int, c::String)
    return string("POST /echo HTTP/1.1", CRLF, "Host: ", HOST, ":", port, CRLF,
                  "Transfer-Encoding: chunked", CRLF, "Content-Type: text/plain", CRLF, CRLF,
                  string(n, base=16), CRLF, repeat(c, n), CRLF, "0", CRLF, CRLF)
end

@testset "Under the limit is untouched" begin
    r = HTTP.post("$localhost/echo", [], repeat("a", LIMIT - 1))
    @test r.status == 200
    # The byte count, not just the status: a cap that truncated instead of rejecting would still
    # answer 200 here, and that is the failure mode worth naming.
    @test occursin("\"n\":$(LIMIT - 1)", String(r.body))
end

@testset "Exactly at the limit is accepted" begin
    r = HTTP.post("$localhost/echo", [], repeat("a", LIMIT))
    @test r.status == 200
    @test occursin("\"n\":$LIMIT", String(r.body))
end

@testset "Declared Content-Length over the limit is 413" begin
    r = HTTP.post("$localhost/echo", [], repeat("a", LIMIT + 1); status_exception=false)
    @test r.status == 413
    @test lowercase(HTTP.header(r, "Connection", "")) == "close"
    # That this assertion can run at all is the point of the bounded swallow in
    # `_reject_oversized_body!`. Closing the socket with the client's bytes still unread sends an
    # RST, and an RST discards the 413 that was already in the send buffer -- the client then sees
    # a connection reset and cannot tell "too large" from "server crashed".
end

@testset "Chunked over the limit is 413 -- the pre-check cannot see it" begin
    # A chunked request declares `content_length == -1`, so the Content-Length fast path is
    # structurally unable to fire. This is the case that proves the incremental counter, rather
    # than the header check, is what actually enforces the ceiling.
    reply = raw_exchange(chunked_request(LIMIT + 512, "b"))
    @test startswith(reply, "HTTP/1.1 413")
    @test occursin(r"(?i)connection:\s*close", reply)
end

@testset "Chunked under the limit arrives whole" begin
    n = LIMIT - 64
    reply = raw_exchange(chunked_request(n, "c"))
    @test startswith(reply, "HTTP/1.1 200")
    @test occursin("\"n\":$n", reply)
end

@testset "Expect: 100-continue is refused before the body is sent" begin
    # The cheap rejection path: the declared-length check runs before any read, and `100 Continue`
    # is emitted by the first read -- so a client that asks permission never gets it and never
    # spends the bytes. Regression guard against reordering that check after the read, and against
    # letting the swallow run on a client that has not sent anything yet (which would invite the
    # very body just refused).
    payload = string("POST /echo HTTP/1.1", CRLF, "Host: ", HOST, ":", port, CRLF,
                     "Content-Length: ", LIMIT + 1, CRLF, "Expect: 100-continue", CRLF, CRLF)
    reply = raw_exchange(payload)
    @test startswith(reply, "HTTP/1.1 413")
    @test !occursin("100 Continue", reply)
end

@testset "Keep-alive survives an under-limit request" begin
    # The `EmptyBody` and fixed-length fast paths both skip a read that HTTP otherwise relies on to
    # mark the body consumed. If either got that wrong, `startwrite` would force
    # `Connection: close` on every ordinary request and this connection could not carry a second.
    sock = Sockets.connect(HOST, port)
    try
        payload = string("POST /echo HTTP/1.1", CRLF, "Host: ", HOST, ":", port, CRLF,
                         "Content-Length: 4", CRLF, "Content-Type: text/plain", CRLF, CRLF, "abcd")
        # A bodyless GET drives the `EmptyBody` branch, which skips the read ENTIRELY. That is only
        # safe because `EmptyBody` reports itself fully consumed; if it did not, `startwrite` would
        # force `Connection: close` here and the socket could not carry the POST that follows.
        bodyless = string("GET /echo HTTP/1.1", CRLF, "Host: ", HOST, ":", port, CRLF, CRLF)
        for _ in 1:2
            write(sock, bodyless)
            reply = read_http_response(sock)
            # Assert the response ARRIVED, not just that a header is absent. `read_http_response`
            # frames on Content-Length, so a malformed reply here would desync the socket and
            # surface as a failure in the POST below instead of at its real cause.
            @test startswith(reply, "HTTP/1.1")
            @test !occursin(r"(?i)connection:\s*close", reply)

            write(sock, payload)
            reply = read_http_response(sock)
            @test startswith(reply, "HTTP/1.1 200")
            @test occursin("\"n\":4", reply)
            @test !occursin(r"(?i)connection:\s*close", reply)
        end
    finally
        close(sock)
    end
end

terminate()

@testset "max_body_bytes=nothing buffers without a ceiling" begin
    port2 = get_free_port()
    serve(port=port2, host=HOST, async=true, show_errors=false, show_banner=false,
          access_log=nothing, max_body_bytes=nothing)
    try
        # Comfortably past the ceiling the previous server enforced -- the point is that no ceiling
        # applies at all, not that this particular size is special.
        n = LIMIT * 64
        r = HTTP.post("http://$HOST:$port2/echo", [], repeat("d", n))
        @test r.status == 200
        @test occursin("\"n\":$n", String(r.body))
    finally
        terminate()
    end
end

@testset "Invalid configuration is refused at serve()" begin
    # Matched on MESSAGE, not on `ArgumentError` alone. `serve` raises that type for at least four
    # unrelated causes -- already serving, bad `revise`, bad `shutdown_timeout`, and these -- so a
    # bare type check discriminates nothing. Worse, these assertions would be coupled: if the first
    # regressed, `serve` would not throw but would START and leak a server on the singleton
    # `CONTEXT[]`, and the second call would then trip `serve`'s own "already serving" guard and
    # pass as an `ArgumentError` for entirely the wrong reason, hiding half the regression.
    @test_throws "max_body_bytes" serve(port=get_free_port(), host=HOST, async=true,
                                        show_banner=false, max_body_bytes=-1)

    # `handler` is refused whatever else is passed (#1021 step 9): it took an HTTP.jl stream
    # handler, which read the body itself, and cannot run on Nitro's loop.
    @test_throws "no longer takes `handler`" serve(port=get_free_port(), host=HOST, async=true,
                                                   show_banner=false, max_body_bytes=4096,
                                                   handler=mw -> (stream -> nothing))
end

@testset "The default is the fork's own ceiling" begin
    # 64 MiB is not a Nitro invention -- it is `HTTP._SERVER_DEFAULT_MAX_BODY_BYTES`, the cap HTTP.jl
    # enforces on its `serve!` path. If it ever moves its number, this is the line that says whether
    # to follow it.
    @test Nitro.DEFAULT_MAX_BODY_BYTES == 64 * 1024 * 1024
    @test Nitro.DEFAULT_MAX_BODY_BYTES == HTTP._SERVER_DEFAULT_MAX_BODY_BYTES
end

end

@testitem "A refusal skips the swallow past both drain budgets (#894)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro

# The line past which a refused request's declared body is not swallowed before the 413 or 503:
# Nitro's swallow budget plus the 1 MiB HTTP.jl drained after the response (JuliaWeb/HTTP.jl#1494),
# kept as the loop's line since #1021 step 9. The refusals themselves (the 413's swallow, the 503)
# are exercised on Nitro's loop in test/server_lifecycle_tests.jl and test/h1server_tests.jl; the
# testsets that drove HTTP.jl's stream refusals directly (`_send_rejection!` under `HTTP.listen!`)
# went with that code.
const Core_ = Nitro.Core
const SKIP = Int64(Core_._SWALLOW_SKIP_ABOVE_BYTES)

@testset "the line is the two budgets added" begin
    @test SKIP == Core_._MAX_SWALLOW_BYTES + 1024 * 1024
    @test Core_._swallow_declared(Int64(-1))        # chunked declares nothing: keeps the swallow
    @test Core_._swallow_declared(Int64(0))
    @test Core_._swallow_declared(SKIP)
    @test !Core_._swallow_declared(SKIP + 1)
    @test !Core_._swallow_declared(typemax(Int64))
end

end

@testitem "A route's own max_body_bytes (#1026)" tags=[:core, :network, :security] setup=[NitroCommon] begin
using Test
using Nitro
using Sockets

const NC = Nitro.Core
const T = NC.Types
const SERVER_CAP = 256
const BIG = 4096
const SMALL = 16

echo_length(req::Request) = Res.send(string(ncodeunits(String(copy(req.body)))))

function capped_app()
    app = App()
    urlpatterns(app, "",
        path("/plain", echo_length; method = "POST"),
        path("/exports", echo_length; methods = ["POST", "PUT"], max_body_bytes = BIG),
        path("/login", echo_length; method = "POST", max_body_bytes = SMALL),
        path("/items/<int:id>", (req, id::Int) -> echo_length(req); method = "POST", max_body_bytes = BIG),
        path("/any", echo_length; method = "POST", max_body_bytes = 0),
        path("/page", echo_length; method = "GET", max_body_bytes = SMALL))
    urlpatterns(app, "/group", include_routes("/in", [
        path("/exports", echo_length; method = "POST", max_body_bytes = BIG)]))
    return app
end

function with_server(f, app; kwargs...)
    server = serve(app; host = "127.0.0.1", port = 0, async = true, show_banner = false, access_log = nothing,
                   max_body_bytes = SERVER_CAP, kwargs...)
    try
        f(Int(server.port))
    finally
        terminate(app)
    end
end

# One response, framed by its Content-Length (none for a HEAD). `(status, body, headers' text)`.
function read_response(sock; head_only = false)
    head = readuntil(sock, "\r\n\r\n")
    n = match(r"(?i)content-length: *(\d+)", head)
    body = head_only || n === nothing ? "" : String(read(sock, parse(Int, n[1])))
    return parse(Int, split(head, ' ')[2]), body, head
end

declared(method, target, n; extra = "") =
    "$method $target HTTP/1.1\r\nHost: h\r\nContent-Length: $n\r\n$extra\r\n"
fixed(method, target, n) = declared(method, target, n) * "a"^n
# In chunks of at most 100 bytes, so a cap is crossed partway through the body.
function chunked(method, target, n)
    io = IOBuffer()
    print(io, "$method $target HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n")
    while n > 0
        k = min(n, 100)
        print(io, string(k; base = 16), "\r\n", "a"^k, "\r\n")
        n -= k
    end
    print(io, "0\r\n\r\n")
    return String(take!(io))
end

function send(port, wire; kw...)
    sock = Sockets.connect("127.0.0.1", port)
    try
        write(sock, wire)
        # The request is over. Before a 413 the server discards what the client is still sending, for
        # up to 5 s; the end of the stream ends that at once.
        closewrite(sock)
        return read_response(sock; kw...)
    finally
        close(sock)
    end
end

@testset "each route has its cap, declared and chunked" begin
    with_server(capped_app()) do port
        for (method, target, cap) in [("POST", "/plain", SERVER_CAP), ("POST", "/exports", BIG), ("PUT", "/exports", BIG),
                                      ("POST", "/login", SMALL), ("POST", "/items/7", BIG),
                                      ("POST", "/group/in/exports", BIG),
                                      # The spellings the pipeline matches to `/exports`.
                                      ("POST", "/%65xports", BIG), ("POST", "/exports?x=1", BIG),
                                      ("POST", "/exports/", BIG), ("POST", "http://h/exports", BIG)]
            for wire in (fixed, chunked)
                status, body, _ = send(port, wire(method, target, cap))
                @test (method, target, status, body) == (method, target, 200, string(cap))
                status, body, head = send(port, wire(method, target, cap + 1))
                @test (method, target, status) == (method, target, 413)
                @test occursin("limit of $cap bytes", body)
                @test occursin(r"(?i)connection: *close", head)
            end
        end
        # `0`: no cap, as `serve`'s.
        for wire in (fixed, chunked)
            @test send(port, wire("POST", "/any", 4 * BIG))[1:2] == (200, string(4 * BIG))
        end
    end
end

@testset "what matches no route takes the server's cap" begin
    with_server(capped_app()) do port
        for (method, target, answer) in [("POST", "/nowhere", 404), ("DELETE", "/exports", 405),
                                         ("POST", "/items", 404), ("POST", "/exportsx", 404),
                                         ("POST", "/%zz", 400), ("POST", "/a/../exports", 400),
                                         ("POST", "//exports", 400)]
            for wire in (fixed, chunked)
                @test (target, send(port, wire(method, target, SERVER_CAP))[1]) == (target, answer)
                @test (target, send(port, wire(method, target, SERVER_CAP + 1))[1]) == (target, 413)
            end
        end
    end
end

@testset "under a prefix" begin
    with_server(capped_app(); prefix = "/api") do port
        for wire in (fixed, chunked)
            @test send(port, wire("POST", "/api/exports", BIG))[1:2] == (200, string(BIG))
            @test send(port, wire("POST", "/%61pi/exports", BIG))[1:2] == (200, string(BIG))
            @test send(port, wire("POST", "/api/login", SMALL + 1))[1] == 413
            # Outside the prefix is outside every route.
            @test send(port, wire("POST", "/exports", SERVER_CAP + 1))[1] == 413
            @test send(port, wire("POST", "/exports", SERVER_CAP))[1] == 404
            @test send(port, wire("POST", "/apiexports", SERVER_CAP + 1))[1] == 413
        end
    end
end

@testset "100 Continue" begin
    with_server(capped_app()) do port
        expect = "Expect: 100-continue\r\n"
        # Withheld: refused on the head alone, with not one byte of the body sent.
        for (target, n) in [("/login", SMALL + 1), ("/exports", BIG + 1), ("/plain", SERVER_CAP + 1)]
            @test send(port, declared("POST", target, n; extra = expect))[1] == 413
        end
        # Sent, for a body over the server's cap and under the route's.
        sock = Sockets.connect("127.0.0.1", port)
        try
            write(sock, declared("POST", "/exports", BIG; extra = expect))
            @test startswith(readuntil(sock, "\r\n\r\n"), "HTTP/1.1 100")
            write(sock, "a"^BIG)
            @test read_response(sock)[1:2] == (200, string(BIG))
        finally
            close(sock)
        end
    end
end

@testset "one connection, a different cap per request" begin
    with_server(capped_app()) do port
        for wire in (fixed, chunked)
            sock = Sockets.connect("127.0.0.1", port)
            try
                for (target, n) in [("/exports", BIG), ("/login", SMALL), ("/plain", SERVER_CAP), ("/exports", BIG)]
                    write(sock, wire("POST", target, n))
                    @test read_response(sock)[1:2] == (200, string(n))
                end
                # The large cap of the request before does not carry over.
                write(sock, wire("POST", "/login", SMALL + 1))
                closewrite(sock)
                @test read_response(sock)[1] == 413
            finally
                close(sock)
            end
        end
    end
end

@testset "HEAD follows its GET" begin
    with_server(capped_app()) do port
        @test send(port, fixed("GET", "/page", SMALL + 1))[1] == 413
        @test send(port, fixed("HEAD", "/page", SMALL); head_only = true)[1] == 200
        @test send(port, fixed("HEAD", "/page", SMALL + 1); head_only = true)[1] == 413
    end
end

@testset "the cap is the one of the target the client sent" begin
    # Global middleware that rewrites the target runs after the body was read.
    rewrite(handler) = req -> (req.target = "/exports"; handler(req))
    with_server(capped_app(); middleware = [rewrite]) do port
        @test send(port, fixed("POST", "/plain", SERVER_CAP))[1:2] == (200, string(SERVER_CAP))
        @test send(port, fixed("POST", "/plain", SERVER_CAP + 1))[1] == 413
    end
end

@testset "the records name the cap that applied" begin
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug, respect_maxlog = false)
    Base.CoreLogging.with_logger(logger) do
        with_server(capped_app()) do port
            send(port, fixed("POST", "/login", SMALL + 1))
            send(port, fixed("POST", "/plain", SERVER_CAP + 1))
        end
    end
    limits(text) = [r.kwargs[:limit] for r in logger.logs if startswith(string(r.message), text)]
    @test limits("Refusing request bodies") == [SMALL, SERVER_CAP]
    @test limits("Request body exceeds") == [SMALL, SERVER_CAP]
end

@testset "an app with no route cap looks nothing up" begin
    app = App()
    urlpatterns(app, "", path("/plain", echo_length; method = "POST"))
    @test !NC._route_caps(app.service.router, nothing).on
    @test NC._route_caps(capped_app().service.router, nothing).on
    # Every kind of node is searched.
    for pattern in ["/a", "/a/{id}", "/a/{n:[0-9]+}", "/a/**", "/a/*/b"]
        router = T.nitro_router()
        T.register_route!(router, "GET", "/plain", identity)
        @test !T._has_body_cap(router.routes)
        T.register_route!(router, "GET", pattern, identity, Int64(1))
        @test T._has_body_cap(router.routes)
    end

    opts = NC.H1Options(NC.H1Timeouts(), NC.Util.HTTP1Limits(), Int64(SERVER_CAP), Pair{String,String}[])
    wire = Vector{UInt8}(declared("POST", "/plain", 4))
    head = NC.Util.parse_request_head!(NC.Util.HTTP1HeadScanner(), wire, 1, length(wire), opts.limits)
    limit(head, opts) = first(NC._h1_body_rule(head, opts))
    @test limit(head, opts) == SERVER_CAP
    allocated(head, opts) = @allocated first(NC._h1_body_rule(head, opts))
    allocated(head, opts)
    @test allocated(head, opts) == 0
end

@testset "a cap declared while the server runs" begin
    late = path("/late", echo_length; method = "POST", max_body_bytes = SMALL)
    warning = (:warn, r"applies from the next start")
    # No route had one at the start: the warning, and the server's cap until the next start.
    app = App()
    urlpatterns(app, "", path("/plain", echo_length; method = "POST"))
    with_server(app) do port
        @test_logs warning match_mode = :any urlpatterns(app, "", late)
        @test send(port, fixed("POST", "/late", SMALL + 1))[1] == 200
    end
    with_server(port -> (@test send(port, fixed("POST", "/late", SMALL + 1))[1] == 413), app)
    # Some route had one: it applies at once.
    other = capped_app()
    with_server(other) do port
        @test_logs min_level = Base.CoreLogging.Warn urlpatterns(other, "", late)
        @test send(port, fixed("POST", "/late", SMALL + 1))[1] == 413
    end
    # Before a start there is nothing to warn about.
    @test_logs min_level = Base.CoreLogging.Warn urlpatterns(App(), "", late)
end

@testset "what path() accepts" begin
    h(req) = Res.send("")
    cap(n) = path("/x", h; max_body_bytes = n).max_body_bytes
    @test cap(nothing) === nothing
    @test cap(0) === Int64(0)
    @test cap(UInt8(9)) === Int64(9)
    for bad in (-1, 1.0, true, "1", big(2)^70)
        @test_throws "max_body_bytes" cap(bad)
        @test_throws ArgumentError cap(bad)
    end
    ws(ws::Nitro.WebSocket) = nothing
    @test_throws "WEBSOCKET" path("/ws", ws; method = "WEBSOCKET", max_body_bytes = 5)
    @test path("/ws", ws; method = "WEBSOCKET").max_body_bytes === nothing
end

@testset "describe and internalrequest" begin
    app = capped_app()
    routes = Dict((r.method, r.pattern) => r for r in Nitro.describe(app))
    @test routes[("POST", "/exports")].max_body_bytes == BIG
    @test routes[("POST", "/plain")].max_body_bytes === nothing
    @test endswith(string(routes[("POST", "/exports")]), "(body up to $BIG bytes)")
    @test endswith(string(routes[("POST", "/any")]), "(no body cap)")
    # No connection, so no cap.
    resp = internalrequest(app, Request("POST", "/login", [], "a"^(SMALL + 1)))
    @test resp.status == 200
end

end

@testitem "A refusal does not wait for a body the client has already sent (#1026)" tags=[:core, :network, :security] setup=[NitroCommon] begin
using Test
using Nitro
using Sockets

const NC = Nitro.Core
const CAP = 16
# The swallow before a refusal is bounded by 5 s, which is what a client waited out when it had sent
# its whole body and kept the connection open. Half of it leaves room for a slow machine.
const TIMEOUT_S = NC._SWALLOW_TIMEOUT_NS / 1e9
const PROMPT_S = TIMEOUT_S / 2

# Sends `parts` with a pause between them, and returns the status and how long the answer took from
# the last byte. The connection stays open throughout, as a keep-alive client's does.
function exchange(port, parts...)
    sock = Sockets.connect("127.0.0.1", port)
    try
        for (i, part) in enumerate(parts)
            i == 1 || sleep(0.1)
            write(sock, part)
        end
        started = time()
        head = readuntil(sock, "\r\n\r\n")
        return parse(Int, split(head, ' ')[2]), time() - started
    finally
        close(sock)
    end
end

declared(n) = "POST /in HTTP/1.1\r\nHost: x\r\nContent-Length: $n\r\n\r\n"
const CHUNKED = "POST /in HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"
chunk(n) = string(string(n, base = 16), "\r\n", "a"^n, "\r\n")
const LAST = "0\r\n\r\n"

const REQUESTS = [
    "declared, one write"                 => (declared(17) * "a"^17,),
    "declared, the body after the head"   => (declared(17), "a"^10, "a"^7),
    "declared, 200 kB"                    => (declared(200_000), "a"^200_000),
    "chunked, one write"                  => (CHUNKED * chunk(17) * LAST,),
    "chunked, the end after the cap"      => (CHUNKED * chunk(17), chunk(5), LAST),
    "chunked, trailers"                   => (CHUNKED * chunk(17), "0\r\nX-Sum: 1\r\n\r\n"),
    "chunked, 200 kB"                     => (CHUNKED, chunk(200_000), LAST),
    "chunked, malformed after the cap"    => (CHUNKED * chunk(17), "zz\r\n"),
]

# `f(port, entered, release)`: `/hold` notifies the first when it runs, and returns after the second.
function with_server(f; kwargs...)
    entered, release = Base.Event(), Base.Event()
    app = App()
    urlpatterns(app, "",
        path("/in", req -> Res.send("ok"); methods = ["GET", "POST"]),
        path("/hold", req -> (notify(entered); wait(release); Res.send("held")); method = "GET"))
    server = serve(app; host = "127.0.0.1", port = 0, async = true, show_banner = false, access_log = nothing,
                   max_body_bytes = CAP, kwargs...)
    try
        f(Int(server.port), entered, release)
    finally
        notify(release)
        terminate(app)
    end
end

@testset "413 over the body cap" begin
    with_server() do port, _, _
        for (what, parts) in REQUESTS
            status, took = exchange(port, parts...)
            @testset "$what" begin
                @test status == 413
                @test took < PROMPT_S
            end
        end
    end
end

@testset "503 over max_concurrent_requests" begin
    with_server(; max_concurrent_requests = 1) do port, entered, release
        holder = Sockets.connect("127.0.0.1", port)
        write(holder, "GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
        wait(entered)
        for (what, parts) in vcat(REQUESTS, ["no body" => ("GET /in HTTP/1.1\r\nHost: x\r\n\r\n",)])
            status, took = exchange(port, parts...)
            @testset "$what" begin
                @test status == 503
                @test took < PROMPT_S
            end
        end
        notify(release)
        @test occursin("200", readuntil(holder, "\r\n\r\n"))
        close(holder)
    end
end

@testset "a client that stops sending is waited for, up to the timeout" begin
    with_server() do port, _, _
        stalled = [(declared(17) * "a"^10,), (CHUNKED * chunk(17),)]
        for (status, took) in fetch.([Threads.@spawn(exchange(port, parts...)) for parts in stalled])
            @test status == 413
            @test TIMEOUT_S - 0.5 < took < TIMEOUT_S + 5
        end
    end
end

@testset "a client that never stops sending is cut off at the byte budget" begin
    with_server() do port, _, _
        sock = Sockets.connect("127.0.0.1", port)
        piece = chunk(64 * 1024)
        sent = Ref(0)
        started = time()
        writer = Threads.@spawn try
            write(sock, CHUNKED)
            while time() - started < TIMEOUT_S
                write(sock, piece)
                sent[] += ncodeunits(piece)
            end
        catch e
            e isa Base.IOError || rethrow()
        end
        head = readuntil(sock, "\r\n\r\n")
        @test occursin(" 413 ", head)
        @test time() - started < PROMPT_S
        close(sock)
        wait(writer)
        @test sent[] >= NC._MAX_SWALLOW_BYTES
    end
end
end
