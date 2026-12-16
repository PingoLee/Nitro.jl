#!/usr/bin/env julia
#
# smoke_test.jl — verify Nitro loads and serves, with nothing test-only.
#
# Why this exists.
#
# The `test/` suite needs its whole test environment: the `[extras]` / `[targets].test`
# packages (PormG, Aqua, ProtoBuf, Revise, ...). When one of them cannot load on a given
# Julia version, `Pkg.test()` fails before executing a single assertion — and Nitro then
# has zero verification on that version, even though nothing in `src/` is at fault.
#
# That is not hypothetical. ReTestItems, the suite's runner until #754, could not run on
# Julia 1.13 until v1.35.3, nor on 1.14-DEV (#112). The runner is Nitro's own now, but any
# test-only dependency can lag a release the same way.
#
# So this script deliberately depends on NOTHING test-only. It is Nitro plus the stdlib,
# which is exactly the surface a consuming application has: since #1049 step 6 HTTP.jl is not a
# dependency of Nitro's runtime, so the requests below go over a raw socket. It answers the
# question the suite cannot: *does Nitro actually work on this Julia?*
#
# It is a smoke test, not a substitute for the suite. It should stay small and stay
# green; when the test environment loads on the version again, the real suite takes over
# and this keeps serving as the fast "does it load and serve" check.
#
# Run:  julia --project=. .github/scripts/smoke_test.jl

using Test
using Sockets
using Nitro
using Nitro: path

const HOST = "127.0.0.1"

"""
    http_get(port, target) -> (status, body)

One `GET` over a raw socket, `Connection: close`, read to the end: the status code and the body.
No client library, so the script needs nothing but Nitro and the stdlib.
"""
function http_get(port::Int, target::String)
    sock = Sockets.connect(HOST, port)
    try
        write(sock, "GET $target HTTP/1.1\r\nHost: $HOST:$port\r\nConnection: close\r\n\r\n")
        text = String(read(sock))
        head, body = split(text, "\r\n\r\n"; limit = 2)
        status = parse(Int, split(first(split(head, "\r\n")), ' ')[2])
        return status, String(body)
    finally
        close(sock)
    end
end

"""Bind port 0, read what the OS assigned, release it. Racy in principle, fine here:
this script runs one server, alone, in a CI job."""
function free_port()
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(server)[2])
    close(server)
    return port
end

@testset "Nitro smoke test on Julia $(VERSION)" begin

    # ── 1. The package loads ──────────────────────────────────────────────────
    # Not a formality on a new Julia. Nitro extends `URIs.queryparams` for its request
    # (src/core/request.jl) and treats type inference as an API property -- exactly the kind of
    # thing a compiler or Base change breaks. Reaching this line at all means load-time wiring
    # survived. (It used to also `@eval` a `Base.getproperty(::HTTP.Request, ::Symbol)` from
    # `__init__`; #151 deleted that, and `Core.__init__` with it.)
    @testset "loads and exposes its public surface" begin
        @test isdefined(Nitro, :serve)
        @test isdefined(Nitro, :path)
        @test isdefined(Nitro, :json)
        @test Nitro.Core.App() isa Nitro.Core.App
    end

    # ── 2. The request accessors still work ───────────────────────────────────
    # On Nitro's own request type (#1049 step 5b): its state, and the body parsers over its bytes.
    @testset "request accessors" begin
        req = Request("GET", "/x?a=1&b=2", ["X-Trace" => "abc"])
        @test getquery(req) == Dict("a" => "1", "b" => "2")
        # `getjson` reads only a body that declares itself JSON (#327).
        req2 = Request("POST", "/x", ["Content-Type" => "application/json"], "{\"n\":7}")
        @test getjson(req2)["n"] == 7
        # #151: the property shorthands are gone; a request's property is its field.
        @test_throws FieldError getproperty(req2, :json)
        @test only(methods(Base.getproperty, (Request, Symbol))).module === Base
    end

    # ── 3. Routing + the response write path, over a real socket ──────────────
    # Nitro's own HTTP/1.1 loop and its non-consuming write, over Reseau's sockets: "a request came
    # back with the right body" is a real assertion about version compatibility, not a tautology.
    @testset "serves over a real socket" begin
        ctx = Nitro.Core.App()
        Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
            path("/ping", req -> "pong"),
            # Typed converter bound to a declared handler argument. Registration itself
            # validates that the signature matches the pattern, so this line exercises
            # the reflection machinery (`splitdef`/`parse_func_params`) before a request
            # is ever made.
            path("/echo/<int:n>", (req, n::Int) -> Nitro.Res.json(Dict("n" => n))),
        ])

        port = free_port()
        Nitro.Core.serve(ctx; port, host = HOST, async = true,
                         show_banner = false, show_errors = false, access_log = nothing)
        try
            status, body = http_get(port, "/ping")
            @test status == 200
            @test body == "pong"

            # Typed path converter -> handler -> JSON response builder.
            status2, body2 = http_get(port, "/echo/42")
            @test status2 == 200
            @test occursin("42", body2)

            # A value the converter cannot bind is a 400, not a 404 — the converter is a
            # binder, not a routing filter. Cheap to assert and it pins that distinction.
            @test first(http_get(port, "/echo/abc")) == 400

            # An unrouted path must 404 rather than hang or 500.
            @test first(http_get(port, "/nope")) == 404
        finally
            Nitro.Core.terminate(ctx)
        end

        # The listener must actually be released — a version where shutdown regressed
        # would leave the port bound and this would throw.
        probe = Sockets.listen(Sockets.localhost, port)
        close(probe)
        @test true
    end
end
