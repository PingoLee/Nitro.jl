@testitem "Precompilation" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro: text

# Load in the custom pacakge & trigger any precompilation
push!(LOAD_PATH, joinpath(@__DIR__, ".TestPackage"))
using TestPackage

port = get_free_port()
localhost = "http://$HOST:$port"

# call the start function from the TestPackage
start(;async=true, host=HOST, port=port, show_banner=false, access_log=nothing)

@testset "TestPackage" begin

    r = HTTP.get("$localhost")
    @test r.status == 200
    @test text(r) == "hello world"

    r = HTTP.get("$localhost/add?a=5&b=10")
    @test r.status == 200
    @test text(r) == "15"

    # test default value which should be 3
    r = HTTP.get("$localhost/add?a=3")
    @test r.status == 200
    @test text(r) == "6"


    r = HTTP.get("$localhost/add/extractor?a=5&b=10")
    @test r.status == 200
    @test text(r) == "15"

    # test default value which should be 3
    r = HTTP.get("$localhost/add/extractor?a=3")
    @test r.status == 200
    @test text(r) == "6"

end

# Call the stop() function from the TestPackage
stop()

end
@testitem "The precompile workload warms the listener a default serve builds (#450)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using Nitro

# src/precompile.jl compiles the transport layer for `_default_serve_listener`'s types. HTTP.jl
# specializes its connection loop on the listener's type and every closure in the chain is typed
# by what it captures, so the warmed code is only used if a default `serve` builds EXACTLY that
# type. A changed default (a new layer, a kwarg whose type moves) would otherwise leave the
# workload caching a shape no server runs, with nothing failing. Arguments that do not reach the
# chain (`host`, `port`, `async`, `show_banner`) are the only ones passed.
app = App()
urlpatterns(app, "", path("/x", req -> "x"))
server = serve(app; host = HOST, port = get_free_port(), async = true, show_banner = false)
try
    listener, request_handler = Nitro.Core._default_serve_listener(app)
    @test typeof(server.handler) == typeof(listener)
    # HTTP's connection loop is specialized on the server's type, so the workload names it as
    # `Server{typeof(listener)}` (#827); a server built some other way would miss that cache.
    @test typeof(server) === Nitro.Core.HTTP.Server{typeof(listener)}
    # And the workload's `precompile` calls are not silently refused: `precompile` returns `false`
    # rather than throwing when a signature does not apply, e.g. if HTTP changes `Stream`'s
    # parameters, and the workload would then cache nothing.
    # `_precompile_listener` ANDs every one of them, HTTP's `precompile_server` included (#868).
    @test Nitro.Core._precompile_listener(listener, request_handler) === true
finally
    terminate(app)
end
end
@testitem "Nitro.precompile_server warms the listener serve builds for the same keywords (#827)" tags=[:core, :network, :middleware] setup=[NitroCommon] begin
using Test
using Nitro

# An app warms a non-default server from its own workload with `Nitro.precompile_server(app;
# kw...)`. The cache is only used if `serve(app; kw...)` builds EXACTLY the handler type the helper
# compiled, and a drift between `_serve_listener_for` and `serve` would fail nothing: the first
# request would just compile the loop again. So each shape is served for real and compared.
# Two distinct closure types; `tag` captures its argument, so the layer's type carries it.
tag(name) = handle -> (req -> (name; handle(req)))
audit = handle -> (req -> handle(req))
shapes = [
    "a Tuple of two middleware" => (; middleware = (tag("t"), audit)),
    "a Vector, security headers and a skip hook" =>
        (; middleware = [audit], security_headers = SecurityHeaders(),
           access_log_skip = (req, resp) -> false),
    "flags that do not change the type" =>
        (; middleware = (audit,), serialize = false, access_log = false, show_errors = false),
    # `_serve_listener` calls a custom `handler` on the pipeline, so its type is the listener's.
    "a custom handler" => (; middleware = (audit,), handler = pipeline -> (stream -> nothing)),
]
for (label, kw) in shapes
    @testset "$label" begin
        app = App()
        urlpatterns(app, "", path("/x", req -> "x"))
        listener, _ = Nitro.Core._serve_listener_for(app; kw...)
        # The keywords `serve` takes that do not shape the type are accepted and ignored, so one
        # `NamedTuple` serves both calls.
        @test Nitro.precompile_server(app; kw..., host = HOST, port = 1, secret_key = "ignored",
                                      max_body_bytes = 10, shutdown_timeout = 1) === true
        server = serve(app; kw..., host = HOST, port = get_free_port(), async = true,
                       show_banner = false)
        try
            @test typeof(server.handler) === typeof(listener)
            @test typeof(server) === Nitro.Core.HTTP.Server{typeof(listener)}
        finally
            terminate(app)
        end
    end
end

# A middleware stack is a different type from the default one: that is the whole reason the helper
# exists, and if it ever stopped being one, Nitro's own workload would cover every app.
app = App()
@test typeof(first(Nitro.Core._serve_listener_for(app; middleware = (audit,)))) !==
      typeof(first(Nitro.Core._default_serve_listener(app)))
# And the default keywords give the default shape, which Nitro's own workload already warms.
@test typeof(first(Nitro.Core._serve_listener_for(app))) ===
      typeof(first(Nitro.Core._default_serve_listener(app)))
@test_throws "`security_headers` must be a `SecurityHeaders(...)`" Nitro.precompile_server(
    app; security_headers = ["X-A" => "b"])
# A development shape is not warmed, and says so rather than warming the `:none` one.
@test Nitro.precompile_server(app; middleware = (audit,), revise = :lazy) === false
@test_throws "Invalid `revise` value :lazzy" Nitro.precompile_server(app; revise = :lazzy)
# It refuses what `serve` refuses (#963), so a workload and the server it warms cannot accept
# different keywords. The forwarded ones are accepted, as `serve` accepts them.
for refused in (:invokelatest, :queuesize, :readtimeout, :made_up_option)
    @test_throws "`$refused`" Nitro.precompile_server(app; NamedTuple{(refused,)}((true,))...)
end
@test Nitro.precompile_server(app; reuseaddr = true, read_header_timeout = 1, read_timeout = 2,
                              idle_timeout = 3, write_timeout_ns = 4, allow_h2c = false) === true
@test Base.ispublic(Nitro, :precompile_server)
@test !Base.isexported(Nitro, :precompile_server)
end
@testitem "Nitro's own loop is warmed for the pipeline it is handed (#1021 step 7)" tags=[:core, :network, :middleware] setup=[NitroCommon] begin
using Test
using Nitro

# The loop is specialized on its pipeline's type (`H1Server{P}`), and Nitro's workload and
# `precompile_server` compile it for `typeof(_pipeline_for(app; kw...))`. That cache is used only if
# the server `_serve_h1(app; kw...)` starts holds exactly that type, so each shape is served for real
# and compared, the default one (Nitro's own workload) first.
tag(name) = handle -> (req -> (name; handle(req)))
audit = handle -> (req -> handle(req))
shapes = [
    "the default shape" => (;),
    "a Tuple of two middleware" => (; middleware = (tag("t"), audit)),
    "a Vector, security headers and a skip hook" =>
        (; middleware = [audit], security_headers = SecurityHeaders(),
           access_log_skip = (req, resp) -> false),
    "flags that do not change the type" =>
        (; middleware = (audit,), serialize = false, access_log = false, show_errors = false),
]
for (label, kw) in shapes
    @testset "$label" begin
        app = App()
        urlpatterns(app, "", path("/x", req -> "x"))
        P = typeof(Nitro.Core._pipeline_for(app; kw...))
        # `precompile` returns `false` rather than throwing when a signature stops applying, so the
        # loop's half is checked on its own as well as inside `precompile_server`.
        @test Nitro.Core._precompile_h1(P) === true
        @test Nitro.precompile_server(app; kw..., host = HOST, port = 1, shutdown_timeout = 1) === true
        server = Nitro._serve_h1(app; kw..., host = HOST, port = 0, async = true, show_banner = false)
        try
            @test typeof(server) === Nitro.Core.H1Server{P}
        finally
            terminate(app)
        end
    end
end
# A custom `handler` wraps HTTP.jl's listener and says nothing about the loop's pipeline: the loop's
# half ignores it rather than refusing the call.
app = App()
@test Nitro.precompile_server(app; middleware = (audit,), handler = pipeline -> (stream -> nothing)) === true
end
@testitem "The app-wide pipeline has one inferable type whatever the flags (#572)" tags=[:core, :middleware] begin
using Test
using Nitro
using Nitro.Core: setupmiddleware, internalrequest
import HTTP

# `juliac --trim` (docs/design/juliac-trim.md §3.2) needs the pipeline `setupmiddleware` builds to
# be a type the compiler can predict from the argument types alone. Two ways that used to fail:
# the layers were folded with `reduce(|>, [...])` over a heterogeneous vector, and each runtime
# flag chose between `[layer]` and `[]`, so five flags meant up to 32 shapes.
app = App()
urlpatterns(app, "", path("/x", req -> "x"))

@testset "the default shape infers" begin
    @test @inferred(setupmiddleware(app)) isa Function
    @test @inferred(setupmiddleware(app; middleware = ())) isa Function
end

@testset "the flags change behavior, not the type" begin
    ref = typeof(setupmiddleware(app))
    for serialize in (true, false), catch_errors in (true, false), show_errors in (true, false),
        access_log in (true, false), access_log_query in (true, false),
        security_headers in (nothing, SecurityHeaders()), prefix in (nothing, "/api")

        app.service.prefix[] = prefix
        p = setupmiddleware(app; serialize, catch_errors, show_errors, access_log,
                            access_log_query, security_headers)
        @test typeof(p) == ref
    end
    app.service.prefix[] = nothing
end

@testset "a Tuple of middleware is folded with its types, top-down (#312)" begin
    seen = String[]
    tag(name) = handler -> (req -> (push!(seen, name); handler(req)))
    a, b = tag("a"), tag("b")
    p = @inferred setupmiddleware(app; middleware = (a, b))
    @test p(HTTP.Request("GET", "/x")).status == 200
    @test seen == ["a", "b"]

    # The Vector form is still accepted, in the same order; it is folded from a dynamic Tuple.
    empty!(seen)
    @test internalrequest(app, HTTP.Request("GET", "/x"); middleware = [a, b]).status == 200
    @test seen == ["a", "b"]

    # A middleware that returns no function fails when the pipeline is built, not per request.
    broken = handler -> nothing
    @test_throws TypeError setupmiddleware(app; middleware = (broken,))
    @test_throws TypeError setupmiddleware(app; middleware = [broken])

    # A `LifecycleMiddleware` member runs its `.middleware`.
    empty!(seen)
    lm = Nitro.Core.LifecycleMiddleware(middleware = tag("lm"))
    @test internalrequest(app, HTTP.Request("GET", "/x"); middleware = (lm, a)).status == 200
    @test seen == ["lm", "a"]
end

@testset "a disabled layer adds nothing" begin
    # No security headers without `security_headers`, and the empty set adds none either.
    for sh in (nothing, SecurityHeaders(content_type_options = nothing, frame_options = nothing,
                                         referrer_policy = nothing))
        res = setupmiddleware(app; security_headers = sh)(HTTP.Request("GET", "/x"))
        @test res.status == 200
        @test !HTTP.hasheader(res, "X-Frame-Options")
        @test !HTTP.hasheader(res, "X-Content-Type-Options")
    end
    @test HTTP.hasheader(setupmiddleware(app; security_headers = SecurityHeaders())(
        HTTP.Request("GET", "/x")), "X-Frame-Options")

    # `serialize = false`: nothing formats the handler's `"x"`, so it reaches the pipeline's
    # response boundary as it is, and the boundary answers a 500 (test/response_type_tests.jl).
    @test (@test_logs (:error, r"not an HTTP.Response") setupmiddleware(app; serialize = false)(
        HTTP.Request("GET", "/x"))).status == 500

    # `catch_errors = false`: a throw propagates rather than becoming a 500.
    boom = handler -> (req -> error("boom"))
    @test_throws ErrorException setupmiddleware(app; middleware = (boom,), catch_errors = false)(
        HTTP.Request("GET", "/x"))
    @test setupmiddleware(app; middleware = (boom,), show_errors = false)(
        HTTP.Request("GET", "/x")).status == 500

    # No prefix: the target is not stripped.
    @test setupmiddleware(app)(HTTP.Request("GET", "/x")).status == 200
    app.service.prefix[] = "/api"
    try
        p = setupmiddleware(app)
        @test p(HTTP.Request("GET", "/api/x")).status == 200
        @test p(HTTP.Request("GET", "/x")).status == 404
    finally
        app.service.prefix[] = nothing
    end
end
end

@testitem "Nitro.precompile_request builds the request type the transport serves (#921)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

# A workload's request must reach the code a served request reaches: the body parsing, the typed
# extractors and the route's handler all specialize on the request's body type, and
# `internalrequest` sends any type the transport does not build through an inference barrier
# (`_run_pipeline`, src/core/pipeline.jl). So the helper is compared against requests REALLY
# served over a socket, not only against the aliases: if the transport's type ever changed, this
# fails, where a check against `BytesRequest` alone would keep passing.
seen = Dict{String, Type}()
app = App()
urlpatterns(app, "",
    path("/x", (req::HTTP.Request) -> (seen["POST"] = typeof(req); "post"); method = "POST"),
    path("/x", (req::HTTP.Request) -> (seen["GET"] = typeof(req); "get"); method = "GET"))
port = get_free_port()
serve(app; host = HOST, port, async = true, show_banner = false, access_log = nothing)
try
    @test HTTP.post("http://$HOST:$port/x", ["Content-Type" => "application/json"], "{}").status == 200
    @test HTTP.get("http://$HOST:$port/x").status == 200
finally
    terminate(app)
end

@testset "a body: the served POST's type, a BytesRequest" begin
    req = Nitro.precompile_request("POST", "/x"; headers = ["Content-Type" => "application/json"],
                                   body = "{}")
    @test typeof(req) === seen["POST"]
    @test seen["POST"] === Nitro.Core.Types.BytesRequest
    @test req.content_length == 2 && String(copy(req.body.data)) == "{}"
    @test HTTP.header(req, "Content-Type") == "application/json"
end

@testset "no body: the served GET's type, an EmptyRequest" begin
    @test typeof(Nitro.precompile_request("GET", "/x")) === seen["GET"]
    @test seen["GET"] === Nitro.Core.Types.EmptyRequest
    # An empty body is no body, as the transport reads it.
    @test typeof(Nitro.precompile_request("POST", "/x"; body = "")) === Nitro.Core.Types.EmptyRequest
    @test typeof(Nitro.precompile_request("POST", "/x"; body = UInt8[])) === Nitro.Core.Types.EmptyRequest
end

@testset "the request shares nothing with the caller" begin
    bytes = Vector{UInt8}("{}")
    hs = HTTP.Headers(["Content-Type" => "application/json"])
    req = Nitro.precompile_request("POST", "/x"; headers = hs, body = bytes)
    @test typeof(req) === Nitro.Core.Types.BytesRequest
    bytes[1] = UInt8('[')
    HTTP.setheader(hs, "Content-Type" => "text/plain")
    @test String(copy(req.body.data)) == "{}"
    @test HTTP.header(req, "Content-Type") == "application/json"
end

@testset "it runs through internalrequest" begin
    res = Nitro.internalrequest(app, Nitro.precompile_request("POST", "/x"; body = "{}"))
    @test res.status == 200 && text(res) == "post"
end

@test Base.ispublic(Nitro, :precompile_request)
@test !Base.isexported(Nitro, :precompile_request)
end
