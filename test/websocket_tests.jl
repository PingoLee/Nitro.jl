@testitem "WebSocket" tags=[:handler, :network, :slow] setup=[NitroCommon] begin
using Test
using HTTP
using HTTP.WebSockets: send, receive
using Nitro

# The server's half is `Nitro.WebSocket` (#1021 step 5) on both servers; the client is HTTP.jl's.
const wsend = Nitro.WebSockets.send

function echo_with(prefix)
    return function (ws::Nitro.WebSocket)
        try
            for msg in ws
                wsend(ws, "$(prefix)$msg")
            end
        catch e
            e isa Nitro.WebSocketError || rethrow(e)
        end
    end
end

function ws_app()
    app = App()
    urlpatterns(app, "",
        path("/ws", echo_with("Received message: "), method="WEBSOCKET"),
        path("/router/ws", echo_with("Received message: "), method="WEBSOCKET"),
        path("/ws/{x}", function(ws, x::Int)
            try
                for msg in ws
                    wsend(ws, "Received message from $x: $msg")
                end
            catch e
                e isa Nitro.WebSocketError || rethrow(e)
            end
        end, method="WEBSOCKET"),
        # WebSocket handler registered via GET method (detected by first arg type)
        path("/ws/get", echo_with("Received message: "), method="GET"),
    )
    return app
end

@testset "Websocket Tests ($kind)" for kind in SERVER_KINDS
    app = ws_app()
    port = get_free_port()
    serve_fn(kind)(app; port=port, host=HOST, async=true, show_errors=false, show_banner=false,
                   access_log=nothing)
    try
        for (target, expected) in (("/ws", "Received message: Test message"),
                                   ("/router/ws", "Received message: Test message"),
                                   ("/ws/9", "Received message from 9: Test message"),
                                   ("/ws/get", "Received message: Test message"))
            @testset "$target" begin
                HTTP.WebSockets.open("ws://$HOST:$port$target") do ws
                    send(ws, "Test message")
                    @test receive(ws) == expected
                end
            end
        end
    finally
        terminate(app)
    end
end

println()
end

@testitem "WebSocket Origin behind a TLS-terminating proxy (#374)" tags=[:handler, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets
using Base.CoreLogging: with_logger
const Logging = Base.CoreLogging   # `Logging` is not a test dependency; the levels live here
using Nitro
using Nitro: path, ExtractIP

# Every server here runs on a private `App`, so none of them touches the global router the
# item above serves; each is terminated in its own `finally`.

# A browser behind a proxy that terminates TLS: the page is https, the proxy reaches Nitro over
# plain TCP from loopback, and it forwards `Host`, `Origin` and the scheme it saw.
const PUBLIC_HOST = "app.example.com"
const WS_KEY = "dGhlIHNhbXBsZSBub25jZQ=="

function _ws_context()
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ws", function(ws::Nitro.WebSocket)
            try
                for _ in ws end            # until the client goes away
            catch e
                e isa Nitro.WebSocketError || rethrow()
            end
        end, method = "WEBSOCKET"),
        path("/ok", req -> "ok"),
    ])
    return ctx
end

_serve(kind, ctx, port; kw...) = core_serve_fn(kind)(ctx; port, host = HOST, async = true,
                                                     show_banner = false, show_errors = false,
                                                     access_log = nothing, kw...)

# A raw handshake rather than `WebSockets.open`: the client has to send a `Host` that is not the
# address it connects to, which is exactly what a proxy does. Returns the status line.
function _handshake(port; origin = nothing, proto = nothing, forwarded = nothing)
    lines = ["GET /ws HTTP/1.1", "Host: $PUBLIC_HOST", "Upgrade: websocket",
             "Connection: Upgrade", "Sec-WebSocket-Key: $WS_KEY", "Sec-WebSocket-Version: 13"]
    origin    === nothing || push!(lines, "Origin: $origin")
    proto     === nothing || push!(lines, "X-Forwarded-Proto: $proto")
    forwarded === nothing || push!(lines, "Forwarded: $forwarded")
    sock = Sockets.connect(Sockets.localhost, port)
    try
        write(sock, join(lines, "\r\n") * "\r\n\r\n")
        flush(sock)
        reader = @async try readline(sock) catch e; read_failed(e) end
        timedwait(() -> istaskdone(reader), 15.0; pollint = 0.05)
        return istaskdone(reader) ? fetch(reader) : "(no reply within 15s)"
    finally
        close(sock)
    end
end

upgraded(line) = startswith(line, "HTTP/1.1 101")
forbidden(line) = startswith(line, "HTTP/1.1 403")

const TRUSTED   = ExtractIP(forwarded_proto = :x_forwarded_proto, trusted_proxies = [ip"127.0.0.1"])
const UNTRUSTED = ExtractIP(forwarded_proto = :x_forwarded_proto, trusted_proxies = ["10.0.0.0/8"])

@testset "a trusted proxy's scheme decides the same-origin check ($kind)" for kind in SERVER_KINDS
    ctx, port = _ws_context(), get_free_port()
    _serve(kind, ctx, port; middleware = [TRUSTED])
    try
        # THE BUG: this was a 403 for every browser behind a TLS-terminating proxy.
        @test upgraded(_handshake(port; origin = "https://$PUBLIC_HOST", proto = "https"))
        # Traefik's spelling on an upgrade.
        @test upgraded(_handshake(port; origin = "https://$PUBLIC_HOST", proto = "wss"))
        # The scheme still has to match once it is known — the reason the fix is not "ignore it".
        @test forbidden(_handshake(port; origin = "http://$PUBLIC_HOST", proto = "https"))
        # And it never admits another site: it only chooses which scheme of OUR host counts.
        @test forbidden(_handshake(port; origin = "https://evil.example", proto = "https"))
        # No report from the proxy: the transport decides, as before.
        @test forbidden(_handshake(port; origin = "https://$PUBLIC_HOST"))
        @test upgraded(_handshake(port; origin = "http://$PUBLIC_HOST"))
        # Scheme-only trust must not break ordinary requests either.
        @test HTTP.get("http://$HOST:$port/ok"; retry = false).status == 200
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "a scheme from an untrusted peer is ignored ($kind)" for kind in SERVER_KINDS
    ctx, port = _ws_context(), get_free_port()
    _serve(kind, ctx, port; middleware = [UNTRUSTED])
    try
        @test forbidden(_handshake(port; origin = "https://$PUBLIC_HOST", proto = "https"))
        @test upgraded(_handshake(port; origin = "http://$PUBLIC_HOST", proto = "https"))
    finally
        Nitro.Core.terminate(ctx)
    end
end

# #383: the same check, with the scheme in RFC 7239 `Forwarded` -- over the wire, so the header
# reaches `ExtractIP` the way HTTP.jl's parser hands it over.
@testset "a trusted proxy's Forwarded proto= decides the same-origin check (#383) ($kind)" for kind in SERVER_KINDS
    trusted   = ExtractIP(forwarded_proto = :forwarded, trusted_proxies = [ip"127.0.0.1"])
    untrusted = ExtractIP(forwarded_proto = :forwarded, trusted_proxies = ["10.0.0.0/8"])
    ctx, port = _ws_context(), get_free_port()
    _serve(kind, ctx, port; middleware = [trusted])
    try
        https_origin = "https://$PUBLIC_HOST"
        @test upgraded(_handshake(port; origin = https_origin,
                                  forwarded = "for=203.0.113.7;proto=https"))
        # The client's own prepended element is not the one that counts.
        @test forbidden(_handshake(port; origin = https_origin,
                                   forwarded = "for=9.9.9.9;proto=https, for=203.0.113.7;proto=http"))
        # Nor does X-Forwarded-Proto, which this configuration does not read.
        @test forbidden(_handshake(port; origin = https_origin, proto = "https"))
    finally
        Nitro.Core.terminate(ctx)
    end
    ctx, port = _ws_context(), get_free_port()
    _serve(kind, ctx, port; middleware = [untrusted])
    try
        @test forbidden(_handshake(port; origin = "https://$PUBLIC_HOST", forwarded = "proto=https"))
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "without ExtractIP, HTTP.jl's transport rule is unchanged ($kind)" for kind in SERVER_KINDS
    ctx, port = _ws_context(), get_free_port()
    _serve(kind, ctx, port)
    try
        @test forbidden(_handshake(port; origin = "https://$PUBLIC_HOST", proto = "https"))
        @test upgraded(_handshake(port; origin = "http://$PUBLIC_HOST"))
        @test upgraded(_handshake(port))                  # no Origin: not a browser
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "a refusal is one warning and the real status, never an error with a backtrace ($kind)" for kind in SERVER_KINDS
    statuses = Channel{Int}(16)
    record = handle -> req -> begin
        resp = handle(req)
        resp isa HTTP.Response && put!(statuses, resp.status)
        resp
    end
    logger = Test.TestLogger(min_level = Logging.Debug)
    ctx, port = _ws_context(), get_free_port()
    # `show_errors = true`: the setting under which the refusal used to reach `@error`. The server's
    # tasks are spawned inside `with_logger`, so they inherit this logger.
    with_logger(logger) do
        _serve(kind, ctx, port; show_errors = true, middleware = [record])
    end
    refused(r) = r.level == Logging.Debug && r.message == "WebSocket upgrade refused"
    # The server's tasks append under the logger's own lock; read under it too.
    records() = @lock logger.lock copy(logger.logs)
    try
        @test forbidden(_handshake(port; origin = "https://evil.example"))
        @test forbidden(_handshake(port; origin = "https://evil.example"))
        # What a middleware on the way out sees is what the client got — the access log used to
        # record a 500 that was never sent.
        @test timedwait(() -> Base.n_avail(statuses) >= 2, 10.0; pollint = 0.05) === :ok
        @test [take!(statuses) for _ in 1:Base.n_avail(statuses)] == [403, 403]
        # HTTP writes the 403 before it throws, so the client can read it before the log lands.
        @test timedwait(() -> count(refused, records()) >= 2, 10.0; pollint = 0.05) === :ok
        logs = records()
        warns = filter(r -> r.level == Logging.Warn && occursin("WebSocket", string(r.message)), logs)
        @test length(warns) == 1
        @test all(r -> occursin("forwarded_proto", string(r.message)), warns)
        @test !any(r -> r.level >= Logging.Error, logs)
        @test !any(r -> haskey(r.kwargs, :exception), logs)
        details = filter(refused, logs)
        @test !isempty(details) && details[1].kwargs[:status] == 403
        @test !isempty(details) && details[1].kwargs[:origin] == "https://evil.example"
    finally
        Nitro.Core.terminate(ctx)
    end
end

end

@testitem "A request to a WebSocket route that is not an upgrade is 426 or 400, never 200 (#384)" tags=[:handler, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets
using Base.CoreLogging: with_logger
const Logging = Base.CoreLogging   # `Logging` is not a test dependency; the levels live here
using Nitro
using Nitro: path

const WS_KEY = "dGhlIHNhbXBsZSBub25jZQ=="

function _ws_context()
    ctx = Nitro.Core.App()
    handler = function (ws::Nitro.WebSocket)
        try
            for _ in ws end
        catch e
            e isa Nitro.WebSocketError || rethrow()
        end
    end
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ws", handler, method = "WEBSOCKET"),
        # Detected by the handler's first argument, not by the declared method.
        path("/ws/get", handler, method = "GET"),
        # A `"*"` route whose handler takes a `WebSocket` receives every method.
        path("/ws/any", handler, method = "*"),
    ])
    return ctx
end

# A raw request, so each handshake header can be left out on purpose. Returns the status, the
# response headers (lowercased names), the head lines as read, and `why`: `""` for a head read up
# to the blank line that ends it, otherwise why it was not (#504) -- `read_failed`'s marker for a
# reset, a timeout, or a close before the blank line. Lines that arrived first are kept either
# way, and `status` is 0 unless a status line did. Assert on `outcome`, so a red names the reason
# rather than reading `0 == 426`.
function _raw(port; target = "/ws", method = "GET", upgrade = "websocket", connection = "Upgrade",
              key = WS_KEY, version = "13", limit = 15.0)
    lines = ["$method $target HTTP/1.1", "Host: $HOST:$port"]
    upgrade    === nothing || push!(lines, "Upgrade: $upgrade")
    connection === nothing || push!(lines, "Connection: $connection")
    key        === nothing || push!(lines, "Sec-WebSocket-Key: $key")
    version    === nothing || push!(lines, "Sec-WebSocket-Version: $version")
    sock = Sockets.connect(Sockets.localhost, port)
    try
        head = String[]
        # Reading starts before the write, as `raw_exchange`'s does, so a head that arrives just
        # before a reset is in this process rather than in a kernel buffer the reset can discard.
        reader = @async try
            while true
                eof(sock) && return "(closed before the head ended)"
                line = readline(sock)
                isempty(line) && return ""
                push!(head, line)
            end
        catch e
            read_failed(e)
        end
        yield()
        try
            write(sock, join(lines, "\r\n") * "\r\n\r\n")
            flush(sock)
        catch
            # The server already hung up; the reader reports what it said first, and why.
        end
        why = timedwait(() -> istaskdone(reader), limit; pollint = 0.05) === :ok ?
              fetch(reader) : "(no head within $(limit)s)"
        # A snapshot under its own name: `head` is captured by the reader, which may still be
        # running after a timeout, so rebinding it would hand the caller the reader's array.
        seen = copy(head)
        words = isempty(seen) ? SubString{String}[] : split(seen[1])
        status = length(words) >= 2 ? something(tryparse(Int, words[2]), 0) : 0
        headers = Dict(lowercase(strip(k)) => strip(v)
                       for (k, v) in (split(h, ':'; limit = 2) for h in seen[2:end] if occursin(':', h)))
        return (; status, headers, head = seen, why)
    finally
        close(sock)
    end
end

# What a test asserts on: the status and why the head ended, side by side.
outcome(r) = (r.status, r.why)

@testset "426, 400 and 101 on the wire ($kind)" for kind in SERVER_KINDS
    statuses = Channel{Int}(32)
    record = handle -> req -> begin
        resp = handle(req)
        resp isa HTTP.Response && put!(statuses, resp.status)
        resp
    end
    logger = Test.TestLogger(min_level = Logging.Debug)
    ctx, port = _ws_context(), get_free_port()
    with_logger(logger) do
        core_serve_fn(kind)(ctx; port, host = HOST, async = true, show_banner = false,
                            show_errors = true, access_log = nothing, middleware = [record])
    end
    records() = @lock logger.lock copy(logger.logs)
    try
        # THE BUG: a plain GET was `200 "false"`. Both route shapes, through the real client.
        for target in ("/ws", "/ws/get")
            r = HTTP.get("http://$HOST:$port$target"; status_exception = false, retry = false)
            @test r.status == 426
            @test HTTP.header(r, "Upgrade") == "websocket"
            @test HTTP.headercontains(r, "Connection", "upgrade")
            @test String(r.body) != "false"
        end

        # `Upgrade` without `Connection: upgrade` — nginx without `Connection "upgrade"` — is not
        # an upgrade request at all (RFC 9110 §7.8), so it is the proxy case, not a malformed one.
        r = _raw(port; connection = nothing)
        @test outcome(r) == (426, "")
        @test get(r.headers, "upgrade", "") == "websocket"
        @test outcome(_raw(port; upgrade = nothing)) == (426, "")
        @test outcome(_raw(port; connection = "keep-alive")) == (426, "")

        # A version this server does not speak: 426 naming the one it does (RFC 6455 §4.4).
        r = _raw(port; version = "8")
        @test outcome(r) == (426, "")
        @test get(r.headers, "sec-websocket-version", "") == "13"

        # An upgrade that is declared but malformed: 400.
        @test outcome(_raw(port; key = nothing)) == (400, "")
        @test outcome(_raw(port; key = "not-a-key")) == (400, "")
        @test outcome(_raw(port; version = nothing)) == (400, "")
        @test outcome(_raw(port; version = "")) == (400, "")
        # A declared upgrade on another method is malformed (only GET upgrades); a POST that does
        # not ask to upgrade is the ordinary 426.
        @test outcome(_raw(port; target = "/ws/any", method = "POST")) == (400, "")
        # ... even with a version that would earn a GET the 426: only GET upgrades.
        @test outcome(_raw(port; target = "/ws/any", method = "POST", version = "8")) == (400, "")
        @test outcome(_raw(port; target = "/ws/any", method = "POST", upgrade = nothing)) == (426, "")

        # Header tokens are case-insensitive, and a valid handshake still upgrades.
        @test outcome(_raw(port; upgrade = "WebSocket", connection = "keep-alive, Upgrade")) == (101, "")
        @test outcome(_raw(port)) == (101, "")

        # What a middleware on the way out sees is what the client got. (The two 101s are not
        # counted: a finished session reaches it as the serializer's placeholder, see streaming.md.)
        @test timedwait(() -> Base.n_avail(statuses) >= 13, 10.0; pollint = 0.05) === :ok
        seen = [take!(statuses) for _ in 1:Base.n_avail(statuses)]
        @test count(==(426), seen) == 7
        @test count(==(400), seen) == 6

        # One first-sighting warning per case, detail at debug level, never an error.
        logs = records()
        warns = filter(r -> r.level == Logging.Warn && occursin("WebSocket", string(r.message)), logs)
        @test length(warns) == 3
        @test any(r -> occursin("Connection: upgrade", string(r.message)), warns)
        @test !any(r -> r.level >= Logging.Error, logs)
        @test !any(r -> haskey(r.kwargs, :exception), logs)
        details = filter(r -> r.level == Logging.Debug && r.message == "WebSocket upgrade refused", logs)
        @test sort(unique([d.kwargs[:status] for d in details])) == [400, 426]
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "in-process, with no stream at all" begin
    ctx = _ws_context()
    for target in ("/ws", "/ws/get")
        resp = Nitro.Core.internalrequest(ctx, HTTP.Request("GET", target))
        @test resp.status == 426
        @test HTTP.header(resp, "Upgrade") == "websocket"
    end
end

# #504. `_raw` used to read the head behind `catch; String[]` and map an empty head to status 0, so
# a reset, a timeout and a silent close were all `(0, Dict())`, and head lines read before a reset
# were thrown away. A bare listener (no Nitro) sends the same partial head and then ends the
# connection each way; `_raw` must keep the lines and tell the endings apart. Against the old shape
# every case below is `(0, Dict())`.
@testset "_raw keeps a partial head and says why it ended (#504)" begin
    partial = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
    function ending(reply; abort, linger = 0.5)
        server = Sockets.listen(Sockets.localhost, 0)
        port = Int(getsockname(server)[2])
        task = @async try
            conn = accept(server)
            # A clean close reads the request first: closing over unread input is itself a reset
            # on Linux. An abort does not (see `abort_with_reset!`).
            abort || readuntil(conn, "\r\n\r\n")
            isempty(reply) || (write(conn, reply); flush(conn))
            sleep(linger)
            abort ? abort_with_reset!(conn) : close(conn)
        finally
            close(server)
        end
        r = _raw(port; limit = 10.0)
        wait(task)
        return r
    end

    reset = ending(partial; abort = true)
    @test reset.status == 101
    @test reset.head == ["HTTP/1.1 101 Switching Protocols", "Upgrade: websocket"]
    @test startswith(reset.why, "(read failed:")

    closed = ending(partial; abort = false)
    @test closed.status == 101
    @test closed.head == reset.head
    @test closed.why == "(closed before the head ended)"

    silent = ending(""; abort = false)
    @test outcome(silent) == (0, "(closed before the head ended)")
    @test isempty(silent.head)

    # A head that never ends: the timeout marker, the lines still kept.
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(getsockname(server)[2])
    release = Base.Event()
    task = @async try
        conn = accept(server)
        write(conn, partial); flush(conn)
        wait(release)
        close(conn)
    finally
        close(server)
    end
    stalled = try
        _raw(port; limit = 1.0)
    finally
        notify(release)
    end
    wait(task)
    @test stalled.why == "(no head within 1.0s)"
    @test stalled.head == reset.head
end

end

@testitem "WebSocketOrigins admits a listed cross-origin page, and nothing else (#382)" tags=[:handler, :network, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets
using Nitro
using Nitro: path, ExtractIP, WebSocketOrigins

const PUBLIC_HOST = "api.example.com"
const WS_KEY = "dGhlIHNhbXBsZSBub25jZQ=="
const SPA = "https://app.example.com"

hold = function (ws::Nitro.WebSocket)
    try
        for _ in ws end
    catch e
        e isa Nitro.WebSocketError || rethrow()
    end
end

# `/ws` inherits whatever the server-wide middleware lists; `/ws/own` lists its own page, and
# `/ws/strict` narrows back to same-origin only.
function _ws_context()
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ws", hold, method = "WEBSOCKET"),
        path("/ws/own", hold, method = "WEBSOCKET",
             middleware = [WebSocketOrigins(["https://other.example.com"])]),
        path("/ws/strict", hold, method = "WEBSOCKET", middleware = [WebSocketOrigins(String[])]),
        # A middleware that rewrites the request's `Origin` to a listed one. The check reads the
        # head HTTP parsed off the wire, so this must not widen anything.
        path("/ws/rewritten", hold, method = "WEBSOCKET",
             middleware = [handle -> req -> (HTTP.setheader(req, "Origin" => SPA); handle(req))]),
    ])
    # A router-level list, between the server-wide one and the route.
    scoped = Nitro.Core.RouterHOF.router(ctx, "/r";
                                         middleware = [WebSocketOrigins(["https://other.example.com"])])
    Nitro.Core.register(ctx, "WEBSOCKET", scoped("/ws"), hold)
    return ctx
end

_serve(kind, ctx, port; kw...) = core_serve_fn(kind)(ctx; port, host = HOST, async = true,
                                                     show_banner = false, show_errors = false,
                                                     access_log = nothing, kw...)

# A raw handshake: the client sends a public `Host`, as a proxy would. Returns the status line.
function _handshake(port; target = "/ws", origin = nothing, proto = nothing)
    lines = ["GET $target HTTP/1.1", "Host: $PUBLIC_HOST", "Upgrade: websocket",
             "Connection: Upgrade", "Sec-WebSocket-Key: $WS_KEY", "Sec-WebSocket-Version: 13"]
    origin === nothing || push!(lines, "Origin: $origin")
    proto  === nothing || push!(lines, "X-Forwarded-Proto: $proto")
    sock = Sockets.connect(Sockets.localhost, port)
    try
        write(sock, join(lines, "\r\n") * "\r\n\r\n")
        flush(sock)
        reader = @async try readline(sock) catch e; read_failed(e) end
        timedwait(() -> istaskdone(reader), 15.0; pollint = 0.05)
        return istaskdone(reader) ? fetch(reader) : "(no reply within 15s)"
    finally
        close(sock)
    end
end

upgraded(line) = startswith(line, "HTTP/1.1 101")
forbidden(line) = startswith(line, "HTTP/1.1 403")

@testset "without the middleware, a cross-origin page is refused as before ($kind)" for kind in SERVER_KINDS
    ctx, port = _ws_context(), get_free_port()
    _serve(kind, ctx, port)
    try
        @test forbidden(_handshake(port; origin = SPA))
        @test upgraded(_handshake(port; origin = "http://$PUBLIC_HOST"))
        # A route-level list still applies on its own route.
        @test upgraded(_handshake(port; target = "/ws/own", origin = "https://other.example.com"))
        @test forbidden(_handshake(port; target = "/ws/own", origin = SPA))
        # ... and so does a router-level one.
        @test upgraded(_handshake(port; target = "/r/ws", origin = "https://other.example.com"))
        @test forbidden(_handshake(port; target = "/r/ws", origin = SPA))
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "a server-wide list admits exactly its origins ($kind)" for kind in SERVER_KINDS
    ctx, port = _ws_context(), get_free_port()
    _serve(kind, ctx, port; middleware = [WebSocketOrigins([SPA, "http://localhost:5173"])])
    try
        # THE FEATURE: an SPA on another origin can open its socket.
        @test upgraded(_handshake(port; origin = SPA))
        @test upgraded(_handshake(port; origin = "https://APP.example.com:443"))
        @test upgraded(_handshake(port; origin = "http://localhost:5173"))
        # Same-origin and a non-browser client are unaffected.
        @test upgraded(_handshake(port; origin = "http://$PUBLIC_HOST"))
        @test upgraded(_handshake(port))
        # Exact on scheme, host and port — never a prefix, suffix or look-alike.
        for other in ("http://app.example.com", "https://app.example.com:8443",
                      "https://evil-app.example.com", "https://app.example.com.evil.example",
                      "https://sub.app.example.com", "http://localhost:5174", "null",
                      "https://evil.example")
            @test forbidden(_handshake(port; origin = other))
        end
        # The layer closest to the route wins: `/ws/own` REPLACES the server-wide list ...
        @test upgraded(_handshake(port; target = "/ws/own", origin = "https://other.example.com"))
        @test forbidden(_handshake(port; target = "/ws/own", origin = SPA))
        # ... and an empty one narrows a route back to same-origin only.
        @test forbidden(_handshake(port; target = "/ws/strict", origin = SPA))
        @test upgraded(_handshake(port; target = "/ws/strict", origin = "http://$PUBLIC_HOST"))
        # A router-level list replaces the server-wide one for its routes.
        @test upgraded(_handshake(port; target = "/r/ws", origin = "https://other.example.com"))
        @test forbidden(_handshake(port; target = "/r/ws", origin = SPA))
        # Rewriting `req`'s `Origin` to a listed page does not admit the page that really asked.
        @test forbidden(_handshake(port; target = "/ws/rewritten", origin = "https://evil.example"))
        @test upgraded(_handshake(port; target = "/ws/rewritten", origin = SPA))
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "it composes with a trusted proxy's scheme ($kind)" for kind in SERVER_KINDS
    ctx, port = _ws_context(), get_free_port()
    trusted = ExtractIP(forwarded_proto = :x_forwarded_proto, trusted_proxies = [ip"127.0.0.1"])
    _serve(kind, ctx, port; middleware = [trusted, WebSocketOrigins([SPA])])
    try
        @test upgraded(_handshake(port; origin = SPA, proto = "https"))
        @test upgraded(_handshake(port; origin = "https://$PUBLIC_HOST", proto = "https"))
        # The listed origin does not depend on the scheme the proxy reports: it is matched as
        # written, against the list.
        @test upgraded(_handshake(port; origin = SPA))
        @test forbidden(_handshake(port; origin = "http://app.example.com", proto = "https"))
    finally
        Nitro.Core.terminate(ctx)
    end
end

end

@testitem "Under serialize = false, a WebSocket handler's return value is not a missing response (#1021 step 9)" tags=[:handler, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
const Logging = Base.CoreLogging   # `Logging` is not a test dependency; the levels live here
using .Logging: with_logger

# A WebSocket handler is the socket's loop: once its handshake is on the wire nothing more is
# written, so what it returns reaches no client. Under `serialize = false` the check that every
# layer returns a response (`_not_a_response`) used to see that through the started `HTTP.Stream`;
# the loop marks the request instead (`REQUEST_WS_TAKEN_KEY`). Without the mark, every WebSocket
# session ended with an `@error` about a value that is not an HTTP.Response.
logger = Test.TestLogger(min_level = Logging.Debug)
ctx, port = App(), get_free_port()
echoed = Channel{String}(1)
urlpatterns(ctx, "", path("/ws", function (ws::Nitro.WebSocket)
    for msg in ws
        Nitro.WebSockets.send(ws, msg)
    end
    return nothing
end; method = "WEBSOCKET"))
with_logger(logger) do
    serve(ctx; port, host = HOST, async = true, show_banner = false, serialize = false, access_log = nothing)
end
try
    HTTP.WebSockets.open("ws://$HOST:$port/ws") do ws
        HTTP.WebSockets.send(ws, "hi")
        put!(echoed, HTTP.WebSockets.receive(ws))
    end
    @test take!(echoed) == "hi"
finally
    terminate(ctx)
end
# The session is over once `terminate` returns (the drain waits for the handler), so the log is final.
lock(logger.lock) do
    errors = filter(r -> r.level >= Logging.Error, logger.logs)
    @test isempty(errors)
    isempty(errors) || foreach(r -> println(r.message), errors)
end
end
