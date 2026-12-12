@testitem "Cleartext HTTP/2 (h2c) is refused" tags=[:core, :network, :security] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Nitro: path

# #375. Nitro serves HTTP/1.1 only. Its parser reads the cleartext HTTP/2 preface as a request
# line, `PRI * HTTP/2.0`, and refuses it at the version: `505 HTTP Version Not Supported`, then
# closes. No HTTP/2 frame is ever read or written. (Under HTTP.jl's server, until #1021 step 9,
# Nitro passed `allow_h2c = false` and the preface got a 400 for its missing `Host`.)

const H2_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

function _h2c_context()
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ok", req -> "ok"; method = "GET"),
        path("/echo", req -> String(req.body); method = "POST"),
    ])
    return ctx
end

_serve(ctx, port; kw...) = Nitro.Core.serve(ctx; port, host = HOST, async = true,
                                            show_banner = false, show_errors = false,
                                            access_log = nothing, kw...)

# The exchanges below go through `raw_exchange` (NitroCommon): everything the server sends until
# it closes the connection, or a bare marker after `limit` seconds. An unpatched server answers
# the preface with nothing at all: it waits for the client's SETTINGS frame, so the marker — not
# a hang — is what the refusal assertions fail on.

@testset "the prior-knowledge preface gets an HTTP/1.1 505 and a closed connection" begin
    ctx = _h2c_context()
    port = get_free_port()
    _serve(ctx, port)
    try
        # A server speaking h2 would answer with a binary SETTINGS frame, never an HTTP/1.1
        # status line; `raw_exchange` returning at all means the server closed the connection.
        reply = raw_exchange(port, [H2_PREFACE]; limit = 10.0)
        @test startswith(reply, "HTTP/1.1 505")
        # The same preface followed by the client's SETTINGS frame, as a real h2c client sends it.
        settings = UInt8[0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]
        reply = raw_exchange(port, [vcat(Vector{UInt8}(codeunits(H2_PREFACE)), settings)]; limit = 10.0)
        @test startswith(reply, "HTTP/1.1 505")
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "HTTP.jl's own h2c client gets no response" begin
    ctx = _h2c_context()
    port = get_free_port()
    _serve(ctx, port)
    try
        client = HTTP.Client()
        try
            outcome = try
                HTTP.get("http://$HOST:$port/ok"; protocol = :h2, retry = false,
                         client, connect_timeout = 10, request_timeout = 10)
            catch err
                err
            end
            @test !(outcome isa HTTP.Response)
            # ...and fails on the wire, not because a keyword above stopped being accepted.
            @test !(outcome isa ArgumentError || outcome isa MethodError)
        finally
            close(client)
        end
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "HTTP/1.1 is unaffected, including a request that starts like the preface" begin
    ctx = _h2c_context()
    port = get_free_port()
    _serve(ctx, port)
    try
        @test HTTP.get("http://$HOST:$port/ok"; retry = false).status == 200
        # `POST` shares its first byte with `PRI`: HTTP.jl's probe used to read it and the next
        # byte before handing the connection to HTTP/1.1. Kept as a plain HTTP/1.1 check.
        reply = raw_exchange(port, ["POST /echo HTTP/1.1\r\nHost: $HOST\r\n" *
                                    "Content-Length: 5\r\nConnection: close\r\n\r\nhello"]; limit = 10.0)
        @test startswith(reply, "HTTP/1.1 200")
        @test endswith(reply, "hello")
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "`handler` is refused at the call (#1021 step 9)" begin
    # `serve(handler = …)` took an HTTP.jl stream handler, which cannot run on Nitro's loop.
    ctx = _h2c_context()
    @test_throws "no longer takes `handler`" _serve(ctx, get_free_port(); handler = mw -> mw)
    @test isnothing(ctx.service.server[])
end

@testset "`allow_h2c` is refused at the call, whatever its value, before anything starts (#1037)" begin
    # It was HTTP.jl's keyword (#375). Nitro's loop never speaks h2c, so `true` asked for something
    # Nitro does not do and `false` changed nothing; both are refused by name.
    ctx = _h2c_context()
    for v in (true, false, 1)
        err = try
            _serve(ctx, get_free_port(); allow_h2c = v)
            nothing
        catch e
            e
        end
        isnothing(err) && Nitro.Core.terminate(ctx)   # a regression: stop what it started
        @test err isa ArgumentError
        @test occursin("no longer takes `allow_h2c`", sprint(showerror, err))
        @test isnothing(ctx.service.server[])
    end

    # Without it, the server refuses h2c as before.
    port = get_free_port()
    srv = _serve(ctx, port)
    try
        @test srv isa Nitro.Core.H1Server
        @test startswith(raw_exchange(port, [H2_PREFACE]; limit = 10.0), "HTTP/1.1 505")
    finally
        Nitro.Core.terminate(ctx)
    end
    # Nothing about h2c reaches the listener's keywords any more (#1021 step 9).
    @test !haskey(Nitro.Core.preprocesskwargs(pairs((;))), :allow_h2c)
end

end
