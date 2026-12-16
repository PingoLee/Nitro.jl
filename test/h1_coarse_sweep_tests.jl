# bench/h1-conn-budget (MEASUREMENT BRANCH ONLY): V-coarse's precision check. A header or idle
# deadline the sweeper enforces may close up to one sweep period (1 s) late, never early.

@testitem "bench/h1-conn-budget: V-coarse closes idle and silent connections within the timeout + 1 s" tags=[:core, :network, :slow] setup=[NitroCommon] begin
using Test
using Sockets
const NC = Nitro.Core
# Scheduling slack on top of the sweep period: the sweeper's `sleep(1.0)` wakes on libuv's clock.
const SLACK = 0.25
prev = NC._H1_CONN_VARIANT[]
NC._H1_CONN_VARIANT[] = :coarse
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/p", req -> Nitro.Res.send("ok"); method = "GET"))
h1 = NC._listen_h1(NC._pipeline_for(app; access_log = nothing), "127.0.0.1", 0;
                   timeouts = NC.H1Timeouts(read_header_ns = 2_000_000_000, idle_ns = 2_000_000_000))
NC._H1_CONN_VARIANT[] = prev
try
    @test h1.variant === :coarse
    @testset "idle: closed between idle_timeout and idle_timeout + 1 s (trial $trial)" for trial in 1:3
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            write(sock, "GET /p HTTP/1.1\r\nHost: x\r\n\r\n")
            got = UInt8[]
            while !endswith(String(copy(got)), "\r\n\r\nok")
                append!(got, readavailable(sock))
            end
            t0 = time()
            rest = read(sock)            # until the server closes it
            dt = time() - t0
            @test isempty(rest)
            @test 2.0 - 0.05 <= dt <= 2.0 + 1.0 + SLACK
        finally
            close(sock)
        end
    end
    @testset "header: a silent connection's 408 between read_header_timeout and + 1 s" begin
        sock = Sockets.connect(Sockets.localhost, h1.port)
        try
            t0 = time()
            reply = String(read(sock))
            dt = time() - t0
            @test startswith(reply, "HTTP/1.1 408")
            @test 2.0 - 0.05 <= dt <= 2.0 + 1.0 + SLACK
        finally
            close(sock)
        end
    end
    @testset "a request served right after a sweep is still served" begin
        # A head that arrives in the same sweep tick as its idle deadline: served or closed, never
        # answered wrongly. Many short-lived keep-alive pairs, each a fresh deadline.
        for _ in 1:20
            sock = Sockets.connect(Sockets.localhost, h1.port)
            try
                for _ in 1:2
                    write(sock, "GET /p HTTP/1.1\r\nHost: x\r\n\r\n")
                    got = UInt8[]
                    while !endswith(String(copy(got)), "\r\n\r\nok")
                        append!(got, readavailable(sock))
                    end
                    @test startswith(String(got), "HTTP/1.1 200")
                end
            finally
                close(sock)
            end
        end
    end
finally
    NC.AppContext._shutdown_server(h1; timeout = 10.0)
end
end
