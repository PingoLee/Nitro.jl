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
    @test text(from_http(r)) == "hello world"

    r = HTTP.get("$localhost/add?a=5&b=10")
    @test r.status == 200
    @test text(from_http(r)) == "15"

    # test default value which should be 3
    r = HTTP.get("$localhost/add?a=3")
    @test r.status == 200
    @test text(from_http(r)) == "6"


    r = HTTP.get("$localhost/add/extractor?a=5&b=10")
    @test r.status == 200
    @test text(from_http(r)) == "15"

    # test default value which should be 3
    r = HTTP.get("$localhost/add/extractor?a=3")
    @test r.status == 200
    @test text(from_http(r)) == "6"

end

# Call the stop() function from the TestPackage
stop()

end
@testitem "Nitro.precompile_server warms the loop serve runs, for the same keywords (#827, #1021 steps 7 and 9)" tags=[:core, :network, :middleware] setup=[NitroCommon] begin
using Test
using Nitro

# The loop `serve` runs is specialized on its pipeline's type (`H1Server{P}`), and Nitro's workload
# and `precompile_server` compile it for `typeof(_pipeline_for(app; kw...))`. That cache is used only
# if the server `serve(app; kw...)` starts holds exactly that type, and a drift would fail nothing:
# the first request would just compile the loop again. So each shape is served for real and
# compared, the default one (Nitro's own workload) first. (Until #1021 step 9 this compared HTTP.jl's
# listener type, `HTTP.Server{F}`, the same way.)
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
        server = serve(app; kw..., host = HOST, port = 0, async = true, show_banner = false)
        try
            @test typeof(server) === Nitro.Core.H1Server{P}
        finally
            terminate(app)
        end
    end
end
# A middleware stack is a different type from the default one: that is the whole reason the helper
# exists, and if it ever stopped being one, Nitro's own workload would cover every app.
app = App()
@test typeof(Nitro.Core._pipeline_for(app; middleware = (audit,))) !== typeof(Nitro.Core._pipeline_for(app))
@test_throws "`security_headers` must be a `SecurityHeaders(...)`" Nitro.precompile_server(
    app; security_headers = ["X-A" => "b"])
# A development shape is not warmed, and says so rather than warming the `:none` one.
@test Nitro.precompile_server(app; middleware = (audit,), revise = :lazy) === false
@test_throws "Invalid `revise` value :lazzy" Nitro.precompile_server(app; revise = :lazzy)
# It refuses what `serve` refuses (#963), so a workload and the server it warms cannot accept
# different keywords; `handler` included, which `serve` no longer takes (#1021 step 9). The socket
# keywords are accepted, as `serve` accepts them.
for refused in (:invokelatest, :queuesize, :readtimeout, :made_up_option, :handler)
    @test_throws "`$refused`" Nitro.precompile_server(app; NamedTuple{(refused,)}((true,))...)
end
# `allow_h2c` too, by name and whatever its value (#1037): `false` was accepted until then.
for v in (false, true)
    @test_throws ArgumentError Nitro.precompile_server(app; allow_h2c = v)
    @test_throws "no longer takes `allow_h2c`" Nitro.precompile_server(app; allow_h2c = v)
end
@test Nitro.precompile_server(app; reuseaddr = true, read_header_timeout = 1, read_timeout = 2,
                              idle_timeout = 3, write_timeout_ns = 4) === true
@test Base.ispublic(Nitro, :precompile_server)
@test !Base.isexported(Nitro, :precompile_server)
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
    @test p(Request("GET", "/x")).status == 200
    @test seen == ["a", "b"]

    # The Vector form is still accepted, in the same order; it is folded from a dynamic Tuple.
    empty!(seen)
    @test internalrequest(app, Request("GET", "/x"); middleware = [a, b]).status == 200
    @test seen == ["a", "b"]

    # A middleware that returns no function fails when the pipeline is built, not per request.
    broken = handler -> nothing
    @test_throws TypeError setupmiddleware(app; middleware = (broken,))
    @test_throws TypeError setupmiddleware(app; middleware = [broken])

    # A `LifecycleMiddleware` member runs its `.middleware`.
    empty!(seen)
    lm = Nitro.Core.LifecycleMiddleware(middleware = tag("lm"))
    @test internalrequest(app, Request("GET", "/x"); middleware = (lm, a)).status == 200
    @test seen == ["lm", "a"]
end

@testset "a disabled layer adds nothing" begin
    # No security headers without `security_headers`, and the empty set adds none either.
    for sh in (nothing, SecurityHeaders(content_type_options = nothing, frame_options = nothing,
                                         referrer_policy = nothing))
        res = setupmiddleware(app; security_headers = sh)(Request("GET", "/x"))
        @test res.status == 200
        @test !Nitro.hasheader(res, "X-Frame-Options")
        @test !Nitro.hasheader(res, "X-Content-Type-Options")
    end
    @test Nitro.hasheader(setupmiddleware(app; security_headers = SecurityHeaders())(
        Request("GET", "/x")), "X-Frame-Options")

    # `serialize = false`: nothing formats the handler's `"x"`, so it reaches the pipeline's
    # response boundary as it is, and the boundary answers a 500 (test/response_type_tests.jl).
    @test (@test_logs (:error, r"not a Response") setupmiddleware(app; serialize = false)(
        Request("GET", "/x"))).status == 500

    # `catch_errors = false`: a throw propagates rather than becoming a 500.
    boom = handler -> (req -> error("boom"))
    @test_throws ErrorException setupmiddleware(app; middleware = (boom,), catch_errors = false)(
        Request("GET", "/x"))
    @test setupmiddleware(app; middleware = (boom,), show_errors = false)(
        Request("GET", "/x")).status == 500

    # No prefix: the target is not stripped.
    @test setupmiddleware(app)(Request("GET", "/x")).status == 200
    app.service.prefix[] = "/api"
    try
        p = setupmiddleware(app)
        @test p(Request("GET", "/api/x")).status == 200
        @test p(Request("GET", "/x")).status == 404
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
    path("/x", (req::Request) -> (seen["POST"] = typeof(req); "post"); method = "POST"),
    path("/x", (req::Request) -> (seen["GET"] = typeof(req); "get"); method = "GET"))
port = get_free_port()
serve(app; host = HOST, port, async = true, show_banner = false, access_log = nothing)
try
    @test HTTP.post("http://$HOST:$port/x", ["Content-Type" => "application/json"], "{}").status == 200
    @test HTTP.get("http://$HOST:$port/x").status == 200
finally
    terminate(app)
end

@testset "a body: the served POST's type, `Request`" begin
    req = Nitro.precompile_request("POST", "/x"; headers = ["Content-Type" => "application/json"],
                                   body = "{}")
    @test typeof(req) === seen["POST"]
    @test seen["POST"] === Request          # one request type since #1049 step 5b
    @test length(req.body) == 2 && String(copy(req.body)) == "{}"
    @test Nitro.header(req, "Content-Type") == "application/json"
end

@testset "no body: the served GET's type, `Request`, with the shared empty body" begin
    @test typeof(Nitro.precompile_request("GET", "/x")) === seen["GET"]
    @test seen["GET"] === Request
    # An empty body is no body, as the transport reads it: the one shared empty vector.
    @test Nitro.precompile_request("POST", "/x"; body = "").body === Nitro.Core.Types.EMPTY_BODY
    @test Nitro.precompile_request("POST", "/x"; body = UInt8[]).body === Nitro.Core.Types.EMPTY_BODY
end

@testset "the request shares nothing with the caller" begin
    bytes = Vector{UInt8}("{}")
    hs = Headers(["Content-Type" => "application/json"])
    req = Nitro.precompile_request("POST", "/x"; headers = hs, body = bytes)
    @test typeof(req) === Request && !isempty(req.body)
    bytes[1] = UInt8('[')
    Nitro.setheader!(hs, "Content-Type" => "text/plain")
    @test String(copy(req.body)) == "{}"
    @test Nitro.header(req, "Content-Type") == "application/json"
end

@testset "it runs through internalrequest" begin
    res = Nitro.internalrequest(app, Nitro.precompile_request("POST", "/x"; body = "{}"))
    @test res.status == 200 && text(res) == "post"
end

@test Base.ispublic(Nitro, :precompile_request)
@test !Base.isexported(Nitro, :precompile_request)
end
