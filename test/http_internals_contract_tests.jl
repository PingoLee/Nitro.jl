@testitem "HTTP internals contract" tags=[:core] setup=[NitroCommon] begin
using Test
import Nitro
import Sockets

# ── Canary for Nitro's coupling to private, undocumented surface ──────────────────
#
# Since #1049 step 5b Nitro reaches into no HTTP.jl internal: its request, response, headers and
# bodies are its own types, and HTTP.jl is the oracle of the differential tests only. What is left
# here is Reseau's surface, which Nitro's own HTTP/1.1 server reaches into from:
#   • src/core/transport.jl — the WebSocket Origin rule (#374), Nitro's own since #1049 step 2,
#       splits `host:port` and checks an IPv6 literal through Reseau's private `HostResolvers`
#       helpers; and the disconnect probe (`_peer_gone`, #466) reads Reseau internals on the
#       loop's own socket.
#   • src/core/h1write.jl — the loop's write of a large body in rooted pieces through Reseau's
#       `TCP._write_rooted!` (#1021 step 2).
#   • src/core/h1server.jl — `_h1_address_in_use` reads Reseau's `HostResolvers.OpError` around a
#       bind's EADDRINUSE, so a taken port is `Nitro.AddressInUseError` (#1021 step 9, #1049 step 2).
#   • test/h1server_tests.jl (test-only) — reads `SO_REUSEADDR` back from the loop's listening
#       socket through Reseau's `TCP.Listener` fields and `SocketOps.get_sockopt_int` (#1040), and
#       the TCP keepalive options back from an accepted connection's socket the same way.
#
# #1049 step 5b deleted the HTTP.jl type rows with the code that reached them: `_request_nocopy`,
# the `Request` fields, `RequestContext` and `_request_context_metadata!`, the `EmptyBody` /
# `BytesBody` hierarchy and `BytesBody.data`'s non-consuming read, and `HTTP.Response`'s field order
# behind `Res._new_response`. Three became tests of Nitro's own code: the field-for-field build of
# `_new_response` (test/response_type_tests.jl), a header name stored as spelled
# (test/header_verbs_tests.jl), and `getproperty` on a request (#151, test/request_state_tests.jl).
# The bodyless-status rule is a differential test against HTTP.jl's (test/h1server_tests.jl). #1021
# step 9 had deleted the server rows the same way, and #1049 step 4 `SSEStream`'s.

# None of these are part of Reseau's public, SemVer-guaranteed API, so a 1.x bump can rename or
# remove them WITHOUT a breaking-version signal. The compat pin (`Reseau = "~1.7"`) caps that
# exposure to 1.7 patch releases; this testset is the canary — if an upgrade moves the ground, it
# fails HERE, loud and naming the missing symbol, instead of deep inside request handling.

@testset "the WebSocket Origin rule's Reseau helpers (src/core/transport.jl `_origin_allowed_default`, #1049 step 2)" begin
    # The Origin rule is Nitro's since #1049 step 2 (held to HTTP.jl's by
    # test/ws_origin_differential_tests.jl), and it splits and joins `host:port` and checks an IPv6
    # literal through Reseau's private helpers, as HTTP.jl's rule did. Under the `~1.7` pin a rename
    # or a change of meaning fails here, rather than as a refused or admitted upgrade.
    H = Nitro.Core.Reseau.HostResolvers
    @test hasmethod(H.split_host_port, Tuple{String})
    @test hasmethod(H.join_host_port, Tuple{SubString{String}, Int})
    @test hasmethod(H._parse_ipv6_literal, Tuple{SubString{String}})
    @test H.split_host_port("app.example.com:443") == ("app.example.com", "443")
    @test H.split_host_port("[::1]:8080") == ("::1", "8080")
    @test H.split_host_port("app:") == ("app", "")
    @test_throws Exception H.split_host_port("app")
    @test H.join_host_port(SubString("::1"), 443) == "[::1]:443"
    @test H.join_host_port(SubString("app"), 80) == "app:80"
    @test H._parse_ipv6_literal(SubString("::1")) !== nothing
    @test H._parse_ipv6_literal(SubString("fe80::1%eth0")) === nothing
    @test H._parse_ipv6_literal(SubString("1.2.3.4")) === nothing
end

@testset "H1 body write surface (src/core/h1write.jl `_h1_write_pieces!`, #1021 step 2)" begin
    # The loop writes a large body in rooted pieces through the function Reseau's own `write(conn,
    # buf)` calls with the whole buffer; under the `~1.7` pin, a rename fails here, not only on a
    # body over 1 MiB.
    R = Nitro.Core.Reseau
    @test hasmethod(R.TCP._write_rooted!, Tuple{R.TCP.Conn, Ptr{UInt8}, Int, Any})
end

@testset "a taken port's error (src/core/h1server.jl `_h1_address_in_use`, #1021 step 9)" begin
    # `serve` on a port in use raises `Nitro.AddressInUseError` (#1049 step 2; HTTP.jl's type until
    # then). The loop recognizes the bind failure by Reseau's shape for it: a `HostResolvers.OpError` whose
    # `err` is the bind's `SystemError` with EADDRINUSE. A rename or a new wrapper fails here.
    R = Nitro.Core.Reseau
    @test hasfield(R.HostResolvers.OpError, :err)
    held = Sockets.listen(Sockets.IPv4("127.0.0.1"), 0)
    try
        port = Int(Sockets.getsockname(held)[2])
        err = try
            close(R.TCP.listen("tcp", "127.0.0.1:$port"; backlog = 16, reuseaddr = false))
            nothing
        catch e
            e
        end
        @test err isa R.HostResolvers.OpError
        @test err isa R.HostResolvers.OpError && err.err isa Base.SystemError &&
              Int(err.err.errnum) == Int(Base.Libc.EADDRINUSE)
        @test Nitro.Core._h1_address_in_use(err)
        @test !Nitro.Core._h1_address_in_use(ErrorException("not a bind"))
    finally
        close(held)
    end
end

@testset "disconnect probe surface (src/core/transport.jl `_peer_gone`, #466)" begin
    # `cancel_reason(req)` asks the kernel whether the client left, through Reseau internals that
    # no HTTP.jl release covers: hence the direct `Reseau = "~1.7"` pin. A rename here would not
    # fail loudly at every request, only when a handler polls, so each link is pinned by name.
    # test/request_cancellation_tests.jl is the behavioral net (FIN, RST, still connected).
    R = Nitro.Core.Reseau
    # The connection holds Reseau's socket itself (#1021 step 3), and hands it to the request's token
    # in the request's `_H1Peer`, so the probe reaches it with no HTTP.jl in between. (Until #1021
    # step 9 `serve`'s half reached it through HTTP.jl's `Stream.tracked.conn`.)
    @test fieldtype(Nitro.Core.H1Conn, :tcp) === R.TCP.Conn
    @test fieldtype(Nitro.Core._H1Peer, :tcp) === R.TCP.Conn
    # Since #1021 step 5 the peer also carries the connection for a WebSocket upgrade; the probe
    # still reads only the socket.
    @test fieldtype(Nitro.Core._H1Peer, :conn) === Nitro.Core.Types.AbstractH1Conn
    @test Nitro.Core._H1Peer <: fieldtype(Nitro.Core.CancelToken, :peer)
    @test hasmethod(Nitro.Core._peer_gone, Tuple{R.TCP.Conn})
    @test hasmethod(Nitro.Core._peer_gone, Tuple{Nitro.Core._H1Peer})
    @test hasmethod(Nitro.Core._peer_gone, Tuple{Nitro.Core.H1Conn})
    fd = fieldtype(R.TCP.Conn, :fd)
    @test fieldtype(fd, :pfd) === R.IOPoll.FD
    @test hasmethod(R.IOPoll._with_fd_ref, Tuple{Function, R.IOPoll.FD})
    @test R.IOPoll.NetClosingError <: Exception
    @test R.SocketOps.MSG_PEEK isa Cint
    @test hasmethod(R.SocketOps.recv_from!,
                    Tuple{fieldtype(R.IOPoll.FD, :sysfd), Ptr{UInt8}, Csize_t, Cint})
    @test hasmethod(R.SocketOps.last_error, Tuple{})
end

@testset "the listening socket's options, read back (test/h1server_tests.jl, #1040)" begin
    # Test-only: `src/` does not read a socket option. test/h1server_tests.jl reads `SO_REUSEADDR`
    # back from the socket `serve` listens on, to show `serve(reuseaddr = …)` reaches it, through
    # Reseau internals no release covers: the handle's listener, its poll FD's socket, and Reseau's
    # `getsockopt` wrapper. A rename fails here, naming the link, rather than as a wrong reading.
    R = Nitro.Core.Reseau
    @test fieldtype(Nitro.Core.H1Server{Nothing}, :listener) === R.TCP.Listener
    @test fieldtype(fieldtype(R.TCP.Listener, :fd), :pfd) === R.IOPoll.FD
    @test hasmethod(R.SocketOps.get_sockopt_int, Tuple{fieldtype(R.IOPoll.FD, :sysfd), Cint, Cint})
    @test R.SocketOps.SOL_SOCKET isa Cint
    @test R.SocketOps.SO_REUSEADDR isa Cint
    # The keepalive item reads an accepted connection's options: `H1Conn.tcp` (pinned above),
    # `TCP.Conn.fd.pfd`, and the option names, at the levels `TCP.set_keepalive!` sets them.
    @test fieldtype(fieldtype(R.TCP.Conn, :fd), :pfd) === R.IOPoll.FD
    @test R.SocketOps.SO_KEEPALIVE isa Cint
    @test R.SocketOps.IPPROTO_TCP isa Cint
    @test R.SocketOps.TCP_KEEPIDLE isa Cint
    @test R.SocketOps.TCP_KEEPINTVL isa Cint
    @test R.SocketOps.TCP_KEEPCNT isa Cint
end

# Stand-ins for what `HTTP.peeraddr` returns — Reseau's `SocketAddrV4`/`SocketAddrV6`, whose
# `ip` field is an octet tuple. Defined at test-item top level because `struct` is illegal
# inside a `@testset` local scope.
struct _FakeAddr4;   ip::NTuple{4, UInt8};  port::UInt16; end
struct _FakeAddr6;   ip::NTuple{16, UInt8}; port::UInt16; end
struct _FakeAddrOdd; ip::String;            port::UInt16; end

@testset "_socketaddr_ip converts what Reseau reports, and the fallback fails closed" begin
    # Since #1021 step 9 the loop reads the peer off Reseau's accepted connection (`H1Conn`) through
    # `_socketaddr_ip`, and falls back to `_UNKNOWN_PEER` when it has none; `_peer_ip`, which read
    # it through HTTP.jl's `peeraddr` and caught its failures, went with HTTP.jl's server.
    peer(lookup) = try
        addr = lookup(nothing)
        addr === nothing ? Nitro.Core._UNKNOWN_PEER : Nitro.Core._socketaddr_ip(addr)
    catch
        Nitro.Core._UNKNOWN_PEER
    end
    mapped = (0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00, 0x00,0x00, 0xff,0xff, 203,0,113,7)
    real6  = (0x20,0x01, 0x0d,0xb8, 0,0,0,0, 0,0,0,0, 0,0,0,0x01)

    @test peer(_ -> _FakeAddr4((203, 0, 113, 7), 0x1234)) === Sockets.IPv4("203.0.113.7")
    # `peeraddr` keeps a dual-stack listener's `::ffff:` form; `_ipaddr_from_bytes` still
    # demotes it, so #66's one-spelling-per-host holds through the new source.
    @test peer(_ -> _FakeAddr6(mapped, 0x1234)) === Sockets.IPv4("203.0.113.7")
    @test peer(_ -> _FakeAddr6(UInt8.(real6), 0x1234)) === Sockets.IPv6("2001:db8::1")

    # The three ways to come back without an address must never fail the request — and must
    # FAIL CLOSED (#404). The fallback was loopback, which `trusted_proxies = [ip"127.0.0.1"]`
    # trusts; the unspecified address is something no connection has and no policy trusts.
    fallback = Nitro.Core._UNKNOWN_PEER
    @test fallback === Sockets.IPv4("0.0.0.0")
    @test peer(_ -> nothing) === fallback                         # no live connection
    @test peer(_ -> throw(ArgumentError("client stream"))) === fallback  # API changed under us
    @test peer(_ -> _FakeAddrOdd("x", 0x1234)) === fallback        # an address shape we don't know
end

@testset "_ipaddr_from_bytes gives one canonical spelling per host (#66)" begin
    # The socket peer reaches Nitro as raw bytes, and ONE IPv4 host can arrive in two
    # shapes: four bytes from an AF_INET socket, or sixteen in the `::ffff:0:0/96` block
    # when a dual-stack AF_INET6 listener reports an IPv4 client. #66 decided that the
    # demotion happens HERE, at the transport boundary, rather than in `ExtractIP` — which
    # is what makes it apply to a pipeline with no `ExtractIP` installed at all, and what
    # keeps `getip == getpeerip` holding when no forwarding header was read.
    v4       = UInt8[203, 0, 113, 7]
    mapped   = UInt8[0,0,0,0, 0,0,0,0, 0,0, 0xff,0xff, 203, 0, 113, 7]   # ::ffff:203.0.113.7
    loopback = UInt8[0,0,0,0, 0,0,0,0, 0,0, 0xff,0xff, 127, 0,   0, 1]   # ::ffff:127.0.0.1
    real_v6  = UInt8[0x20,0x01, 0x0d,0xb8, 0,0,0,0, 0,0,0,0, 0,0,0,0x01] # 2001:db8::1
    compat   = UInt8[0,0,0,0, 0,0,0,0, 0,0,0,0, 203, 0, 113, 7]          # ::203.0.113.7

    # Four bytes: unchanged, and still the common case.
    @test Nitro.Core._ipaddr_from_bytes(v4) === Sockets.IPv4("203.0.113.7")

    # Sixteen mapped bytes: demoted. This is the assertion #66 turns on — against the
    # unpatched code it returns IPv6("::ffff:203.0.113.7") and fails.
    got = Nitro.Core._ipaddr_from_bytes(mapped)
    @test got isa Sockets.IPv4
    @test got === Sockets.IPv4("203.0.113.7")

    # The loopback spelling matters on its own: `trusted_proxies=[ip"127.0.0.1"]` is the
    # single most common proxy configuration there is.
    @test Nitro.Core._ipaddr_from_bytes(loopback) === Sockets.IPv4("127.0.0.1")

    # A genuine IPv6 address is untouched.
    v6 = Nitro.Core._ipaddr_from_bytes(real_v6)
    @test v6 isa Sockets.IPv6
    @test v6 === Sockets.IPv6("2001:db8::1")

    # The deprecated IPv4-COMPATIBLE form (`::a.b.c.d`, no `ffff`) is deliberately NOT
    # demoted — it is not a reliable indicator of an IPv4 peer. `_norm` in
    # src/middleware/extract_ip.jl refuses it for the same reason; the two must stay in step.
    compat_addr = Nitro.Core._ipaddr_from_bytes(compat)
    @test compat_addr isa Sockets.IPv6
    @test compat_addr === Sockets.IPv6("::203.0.113.7")

    # DRIFT GUARD. #66 deliberately did NOT share one helper between this function and
    # `_canonical`/`_norm` in src/middleware/extract_ip.jl: Core must not depend upward on a
    # middleware module for a one-line predicate. The price of that decision is two copies of
    # the `::ffff:0:0/96` rule, and the only thing keeping them honest is this assertion.
    # Without it, widening one copy leaves the whole suite green while a direct dual-stack
    # client and the same host via X-Forwarded-For diverge again — #66, silently reopened.
    canonical = Nitro.Middleware.ExtractIPMiddleware._canonical
    for b in (v4, mapped, loopback, real_v6, compat)
        acc = foldl((a, x) -> (a << 8) | UInt128(x), b; init = UInt128(0))
        parsed = length(b) == 4 ? Sockets.IPv4(b...) : Sockets.IPv6(acc)
        @test Nitro.Core._ipaddr_from_bytes(b) === canonical(parsed)
    end
end


end

@testitem "A served request's peer is the real socket peer (#410)" tags=[:core, :network] setup=[NitroCommon] begin
    using Test
    using HTTP
    using Nitro
    import Sockets

    # The unit tests above drive `_socketaddr_ip` with stand-ins. This one goes through a real
    # socket, so it pins that the loop reads an address off Reseau's accepted connection: the
    # case where an unreadable peer would send every client down the `0.0.0.0` fallback without
    # any unit test noticing. (Until #1021 step 9 it pinned HTTP.jl's `peeraddr` on the stream.)
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/peer", req -> string("some ", getpeerip(req))))
    port = get_free_port()
    serve(app; host = HOST, port = port, async = true, show_errors = false, show_banner = false)
    try
        r = HTTP.get("http://$HOST:$port/peer")
        @test r.status == 200
        @test String(r.body) == "some 127.0.0.1"
    finally
        terminate(app)
    end
end
