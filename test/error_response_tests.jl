@testitem "ApiError: the type (#1096)" tags=[:core, :security] setup=[NitroCommon] begin
using Test, JSON
using Nitro

const SECRET = "S3NT1NEL"

@testset "the status is an HTTP error's, and the payload is serialized at once" begin
    @test ApiError(404, "x").status === 404
    @test ApiError(UInt16(599), SubString("abc", 1, 2)).message == "ab"
    for bad in (200, 302, 399, 600, 0, -1)
        @test_throws ArgumentError ApiError(bad, "x")
        @test_throws ArgumentError ApiError(bad, Dict("a" => 1))
    end
    payload = Dict("code" => "taken")
    e = ApiError(409, payload)
    payload["code"] = "changed"
    @test JSON.parse(e.payload)["code"] == "taken"
    @test e.message == ""
    @test all(isconcretetype(T) || T in (Union{Nothing,String}, Union{Nothing,Headers}) for T in fieldtypes(ApiError))
end

@testset "headers: accepted, copied, checked" begin
    given = ["Retry-After" => "30"]
    for e in (ApiError(503, "x"; headers = given), ApiError(503, Dict("a" => 1); headers = given))
        @test e.headers isa Headers && e.headers == ["Retry-After" => "30"]
    end
    e = ApiError(503, "x"; headers = given)
    push!(given, "X-Late" => "1")
    own = Headers(["X-A" => "1"])
    e2 = ApiError(503, "x"; headers = own)
    Nitro.setheader!(own, "X-A" => "2")
    @test length(e.headers) == 1 && Nitro.header(e2.headers, "X-A") == "1"
    @test ApiError(401, "x"; headers = "WWW-Authenticate" => "Bearer").headers == ["WWW-Authenticate" => "Bearer"]
    # None is `nothing`, given or not: an error without headers holds no empty collection.
    @test ApiError(404, "x").headers === ApiError(404, Dict()).headers === ApiError(404, "x"; headers = []).headers === nothing

    refused(h) = try ApiError(503, "x"; headers = h); nothing catch err; err end
    for name in ("Content-Type", "content-length", "TRANSFER-ENCODING", "Connection")
        for form in ("x", Dict("a" => 1))
            @test_throws ArgumentError ApiError(503, form; headers = [name => "v"])
        end
    end
    for (name, value) in (("Bad Name", SECRET), ("", SECRET), ("X:Y", SECRET), ("X-é", SECRET), ("X\r\nY", SECRET),
                          ("X-A", "$SECRET\r\nSet-Cookie: a=b"), ("X-A", "$SECRET\n"), ("X-A", "\0$SECRET"), ("X-A", "$SECRET\x7f"))
        err = refused([name => value])
        @test err isa ArgumentError && !occursin(SECRET, err.msg)
    end
    @test refused(["X-A" => "tab\there, and bytes over 0x7f: é"]) === nothing
end

@testset "nothing prints the message, the payload or a header" begin
    for (e, text) in (ApiError(404, SECRET) => "ApiError(404)",
                      ApiError(409, Dict("k" => SECRET)) => "ApiError(409, payload withheld)",
                      ApiError(401, SECRET; headers = ["X-$SECRET" => SECRET]) => "ApiError(401, headers withheld)",
                      ApiError(401, Dict("k" => SECRET); headers = ["X-A" => SECRET]) =>
                          "ApiError(401, payload withheld, headers withheld)")
        @test sprint(showerror, e) == repr(e) == string(e) == text
        @test sprint(show, MIME"text/plain"(), e) == text
        @test !occursin(SECRET, JSON.json(e))
    end
    info = Nitro.ErrorInfo(409, :api_error, SECRET, SECRET)
    @test !occursin(SECRET, repr(info))
    app = App(error_response = let s = SECRET; (req, info) -> Res.send(s) end)
    @test !occursin(SECRET, repr(app)) && !occursin(SECRET, repr(app.error_response))
end

@testset "the export: what a module that already has the name sees" begin
    @test Base.isexported(Nitro, :ApiError)
    @test Base.ispublic(Nitro, :ErrorInfo) && !Base.isexported(Nitro, :ErrorInfo)
    # A module that defines its own keeps it: a definition shadows a `using`d name.
    own = Module(:OwnApiError)
    Core.eval(own, :(using Nitro; struct ApiError <: Exception; code::Int; end; f() = ApiError(7).code))
    @test Base.invokelatest(getglobal(own, :f)) == 7
    # Two packages exporting it: the bare name does not resolve, and the qualified one does.
    other = Module(:OtherPackage)
    Core.eval(other, :(export ApiError; struct ApiError <: Exception end))
    both = Module(:UsingBothPackages)
    Core.eval(both, :(using Nitro))
    Core.eval(both, Expr(:const, :(OtherPackage = $other)))
    Core.eval(both, :(using .OtherPackage))
    @test_throws UndefVarError Core.eval(both, :ApiError)
    @test Core.eval(both, :(Nitro.ApiError)) === ApiError
end

@testset "App checks the renderer when it is built" begin
    @test App().error_response === nothing
    @test_throws ArgumentError App(error_response = 1)
    @test_throws ArgumentError App(error_response = req -> Res.send("x"))
    @test_throws ArgumentError App(error_response = (req, info::Int) -> Res.send("x"))
    @test App(error_response = (req::Request, info::Nitro.ErrorInfo) -> Res.send("x")) isa App
    @test isconcretetype(typeof(App(error_response = (r, i) -> Res.send("x"))))
    @test typeof(App(error_response = (r, i) -> Res.send("x"))) === typeof(App())
end
end

@testitem "ApiError and App(error_response): the boundary (#1096)" tags=[:core, :middleware, :security] setup=[NitroCommon] begin
using Test, JSON
using Nitro
using Nitro.Core.Errors: ERROR_KINDS

const SECRET = "S3NT1NEL"
const CL = Base.CoreLogging

@kwdef struct ErrBody
    id::Int
end
@kwdef struct ErrStrict
    n::Int
end
Nitro.validate(b::ErrStrict) = b.n > 0

const RAN = Ref(0)
function routes!(app)
    urlpatterns(app, "",
        path("/json", (req, b::Json{ErrBody}) -> (RAN[] += 1; "ok"), method = "POST"),
        path("/strict", (req, b::Json{ErrStrict}) -> "ok", method = "POST"),
        path("/items/<int:id>", (req, id::Int) -> string(id)),
        path("/message", req -> throw(ApiError(404, "no \"such\" order"))),
        path("/payload", req -> throw(ApiError(409, Dict("code" => "taken")))),
        path("/unknown", req -> error(SECRET)),
        path("/denied", req -> throw(Nitro.Errors.AuthorizationError(SECRET))),
        path("/refresh", req -> throw(Nitro.Errors.RefreshTokenError(:reused))),
        path("/noworker", req -> throw(Nitro.Errors.WorkerUnavailableError(SECRET))),
        path("/quota", req -> throw(Nitro.Errors.WorkerCapacityError(:owner, SECRET))),
        path("/full", req -> throw(Nitro.Errors.WorkerCapacityError(:queue, SECRET))),
        path("/ok", req -> "ok"),
    )
    return app
end

const SEEN = Nitro.ErrorInfo[]
function envelope(req, info)
    push!(SEEN, info)
    details = info.payload === nothing ? nothing : JSON.JSONText(info.payload)
    return Res.json((; error = (; kind = info.kind, message = info.message, details)); status = info.status)
end

plain = routes!(App(mod = @__MODULE__))
styled = routes!(App(mod = @__MODULE__, error_response = envelope))

const JH = ["Content-Type" => "application/json"]
const CASES = (
    (Request("POST", "/json", JH, "{nope"), 400, :validation, "400: Bad Request"),
    (Request("POST", "/json", JH, "{\"id\":\"x\"}"), 400, :validation, "400: Bad Request"),
    (Request("POST", "/strict", JH, "{\"n\":0}"), 400, :validation, "400: Bad Request"),
    (Request("POST", "/json", ["Content-Type" => "text/csv"], "a"), 415, :unsupported_media_type, "415: Unsupported Media Type"),
    (Request("GET", "/items/abc"), 400, :validation, "400: Bad Request"),
    (Request("GET", "/message"), 404, :api_error, "no \"such\" order"),
    (Request("GET", "/unknown"), 500, :internal, "500: Internal Server Error"),
    (Request("GET", "/denied"), 403, :authorization, "403: Forbidden"),
    (Request("GET", "/refresh"), 401, :refresh_token, "401: Unauthorized"),
    (Request("GET", "/noworker"), 503, :worker_unavailable, "503: Service Unavailable"),
    (Request("GET", "/quota"), 429, :worker_capacity, "429: Too Many Requests"),
    (Request("GET", "/full"), 503, :worker_capacity, "503: Service Unavailable"),
)

function records(f; level = CL.Debug)
    logger = Test.TestLogger(min_level = level)
    r = CL.with_logger(f, logger)
    return r, logger.logs
end
# Everything a sink could print of a record.
rendered(logs) = join((string(l.message, " ", sprint(show, l.kwargs)) for l in logs), "\n")

@testset "without a renderer: Nitro's own bodies ($(r.target))" for (r, status, _, message) in CASES
    resp = CL.with_logger(() -> internalrequest(plain, r), CL.NullLogger())
    @test resp.status == status
    @test text(resp) == JSON.json(Dict("message" => message))
    @test Nitro.header(resp, "Content-Type") == "application/json; charset=utf-8"
end

@testset "with one: every kind reaches it ($(r.target))" for (r, status, kind, _) in CASES
    empty!(SEEN)
    resp = CL.with_logger(() -> internalrequest(styled, r), CL.NullLogger())
    @test resp.status == status
    @test JSON.parse(text(resp))["error"]["kind"] == String(kind)
    info = only(SEEN)
    @test info.status == status && info.kind === kind && info.payload === nothing
    kind in (:validation, :api_error) ? @test(!isempty(info.message)) : @test(info.message == "")
    @test !occursin(SECRET, string(info.message, info.payload, text(resp)))
end

@testset "the kinds are the documented set, and each is reached" begin
    @test Set(c[3] for c in CASES) == Set(ERROR_KINDS)
    doc = string(@doc Nitro.ErrorInfo)
    @test all(k -> occursin("`:$k`", doc), ERROR_KINDS)
end

@testset "an ApiError payload" begin
    r = Request("GET", "/payload")
    @test text(internalrequest(plain, r)) == "{\"code\":\"taken\"}"
    @test Nitro.header(internalrequest(plain, r), "Content-Type") == "application/json; charset=utf-8"
    body = JSON.parse(text(internalrequest(styled, r)))
    @test body["error"]["details"]["code"] == "taken"     # nested JSON, not a string of JSON
    @test RAN[] == 0
end

@testset "an ApiError's headers" begin
    wants = ["Retry-After" => "30", "Set-Cookie" => "a=1", "X-Both" => "error"]
    throws(app) = urlpatterns(app, "",
        path("/m", req -> throw(ApiError(503, "later"; headers = wants))),
        path("/p", req -> throw(ApiError(429, Dict("code" => "slow"); headers = wants))))
    quiet(app, t; kw...) = CL.with_logger(() -> internalrequest(app, Request("GET", t); kw...), CL.NullLogger())
    values(r, name) = [v for (k, v) in r.headers if lowercase(k) == lowercase(name)]

    bare = App(); throws(bare)
    for (t, body) in ("/m" => "{\"message\":\"later\"}", "/p" => "{\"code\":\"slow\"}")
        r = quiet(bare, t)
        @test text(r) == body && values(r, "Content-Type") == ["application/json; charset=utf-8"]
        @test values(r, "Retry-After") == ["30"] && values(r, "Set-Cookie") == ["a=1"]
    end

    # A renderer that returns one shared response: nothing accumulates on it, or reaches it.
    shared = Response(500, ["X-Shared" => "1"], "shared")
    sapp = App(error_response = (req, info) -> shared); throws(sapp)
    for _ in 1:3
        r = quiet(sapp, "/m")
        @test values(r, "Retry-After") == ["30"] && values(r, "Set-Cookie") == ["a=1"] && text(r) == "shared"
    end
    @test shared.headers == ["X-Shared" => "1"]

    # The renderer's own value stays, in any case; its cookie and the error's are both sent.
    both = App(error_response = (req, info) ->
        Response(info.status, ["x-both" => "renderer", "Set-Cookie" => "b=2"], "")); throws(both)
    r = quiet(both, "/m")
    @test values(r, "X-Both") == ["renderer"] && values(r, "Set-Cookie") == ["b=2", "a=1"]
    @test values(r, "Retry-After") == ["30"]

    # A renderer that fails: Nitro's body, with the headers.
    for f in ((req, info) -> error("renderer broke"), (req, info) -> Dict("a" => 1))
        broken = App(error_response = f); throws(broken)
        r = quiet(broken, "/m")
        @test r.status == 503 && text(r) == "{\"message\":\"later\"}" && values(r, "Retry-After") == ["30"]
    end

    # Thrown by a middleware: converted by the outer boundary, headers included.
    mw = h -> (req -> throw(ApiError(401, "x"; headers = ["WWW-Authenticate" => "Bearer"])))
    @test values(quiet(bare, "/m"; middleware = [mw]), "WWW-Authenticate") == ["Bearer"]
end

@testset "a success, a miss and a wrong method are the same with a renderer" begin
    for r in (Request("GET", "/ok"), Request("GET", "/absent"), Request("POST", "/ok"))
        a, b = internalrequest(plain, r), internalrequest(styled, r)
        @test (a.status, text(a)) == (b.status, text(b))
    end
end

@testset "an ApiError is one @debug record, with its status only" begin
    for app in (plain, styled)
        app2 = routes!(App(error_response = app === plain ? nothing : envelope))
        urlpatterns(app2, "", path("/secret", req -> throw(ApiError(422, Dict("password" => SECRET)))),
                    path("/secret-message", req -> throw(ApiError(422, SECRET))))
        for target in ("/secret", "/secret-message")
            resp, logs = records(() -> internalrequest(app2, Request("GET", target)))
            @test resp.status == 422
            mine = filter(l -> occursin("refused by the application", string(l.message)), logs)
            @test length(mine) == 1 && only(mine).level == CL.Debug
            @test only(mine).kwargs[:status] == 422
            @test !occursin(SECRET, rendered(logs))
            @test isempty(filter(l -> l.level >= CL.Info, logs))
        end
    end
end

@testset "a 5xx ApiError is one @error record, with its status only" begin
    for app in (App(), App(error_response = envelope))
        urlpatterns(app, "", path("/down", req -> throw(ApiError(503, SECRET))),
                    path("/broken", req -> throw(ApiError(500, Dict("password" => SECRET)))),
                    path("/last-4xx", req -> throw(ApiError(499, SECRET))))
        for (target, status) in (("/down", 503), ("/broken", 500))
            resp, logs = records(() -> internalrequest(app, Request("GET", target)); level = CL.Info)
            @test resp.status == status
            @test only(logs).level == CL.Error
            @test NamedTuple(only(logs).kwargs) == (; status)
            @test !occursin(SECRET, rendered(logs))
        end
        _, logs = records(() -> internalrequest(app, Request("GET", "/last-4xx")); level = CL.Info)
        @test isempty(logs)
    end
    # `serve(show_errors = false)` silences it, as it does an unexpected exception.
    resp, logs = records(() -> Nitro.Core.Util.handlerequest(() -> throw(ApiError(503, SECRET)), true; show_errors = false))
    @test resp.status == 503 && isempty(logs)
end

@testset "the original error is logged once, before the renderer runs" begin
    order = String[]
    app = App(error_response = (req, info) -> (@info("rendering"); Res.json("m" => 1, status = info.status)))
    urlpatterns(app, "", path("/boom", req -> error("boom")))
    _, logs = records(() -> internalrequest(app, Request("GET", "/boom")); level = CL.Info)
    @test [string(l.message) for l in logs] == ["ERROR: ", "rendering"]
end

@testset "the renderer cannot reach the exception" begin
    seen = Ref{Any}(nothing)
    app = App(error_response = (req, info) -> (seen[] = length(current_exceptions()); Res.send("x"; status = 500)))
    urlpatterns(app, "", path("/boom", req -> error(SECRET)))
    boom_mw = h -> (req -> error(SECRET))
    CL.with_logger(CL.NullLogger()) do
        internalrequest(app, Request("GET", "/boom"));                              @test seen[] == 0
        seen[] = nothing
        internalrequest(app, Request("GET", "/boom"); middleware = [boom_mw]);      @test seen[] == 0
    end
    @test fieldnames(Nitro.ErrorInfo) == (:status, :kind, :message, :payload)
end

@testset "a middleware that throws, global or on the route" begin
    boom_mw = h -> (req -> throw(ApiError(418, "teapot")))
    urlpatterns(styled, "", path("/route-mw", req -> "ok"; middleware = [boom_mw]))
    for resp in (internalrequest(styled, Request("GET", "/ok"); middleware = [boom_mw]),
                 internalrequest(styled, Request("GET", "/route-mw")))
        @test resp.status == 418
        @test JSON.parse(text(resp))["error"]["message"] == "teapot"
    end
    # Converted above the chain: a layer outside the throw adds nothing to the answer. A handler's
    # passes back out through it.
    tag = h -> (req -> (r = h(req); Nitro.setheader!(r, "X-Layer" => "1"); r))
    @test Nitro.header(internalrequest(styled, Request("GET", "/ok"); middleware = [tag, boom_mw]), "X-Layer") == ""
    @test Nitro.header(internalrequest(styled, Request("GET", "/message"); middleware = [tag]), "X-Layer") == "1"
end

@testset "a renderer that fails: logged once, and Nitro's own body" begin
    threw = App(error_response = (req, info) -> error("renderer broke"))
    dict = App(error_response = (req, info) -> Dict("password" => SECRET))
    for app in (threw, dict)
        routes!(app)
        for (target, status, body) in (("/message", 404, "{\"message\":\"no \\\"such\\\" order\"}"),
                                       ("/items/x", 400, "{\"message\":\"400: Bad Request\"}"),
                                       ("/unknown", 500, "{\"message\":\"500: Internal Server Error\"}"))
            resp, logs = records(() -> internalrequest(app, Request("GET", target)); level = CL.Error)
            @test resp.status == status && text(resp) == body
            mine = filter(l -> occursin("error_response", string(l.message)), logs)
            @test length(mine) == 1
            @test length(logs) == (status == 500 ? 2 : 1)
            @test !occursin(SECRET, rendered(mine))
            app === threw && @test only(mine).kwargs[:exception][1] isa Nitro.Errors.LoggedException
        end
    end
    # An interrupt is not a failure of the renderer: it leaves the pipeline.
    stop = routes!(App(error_response = (req, info) -> throw(InterruptException())))
    @test_throws InterruptException internalrequest(stop, Request("GET", "/message"))
end

@testset "a renderer that reads the malformed body" begin
    app = routes!(App(error_response = (req, info) ->
        Res.json((; parsed = getjson(req) === nothing); status = info.status)))
    resp = internalrequest(app, Request("POST", "/json", JH, "{nope"))
    @test resp.status == 400 && text(resp) == "{\"parsed\":true}"
end

@testset "two apps: each error is rendered by the app that ran the request" begin
    inner = App(error_response = (req, info) -> Res.send("inner"; status = info.status))
    urlpatterns(inner, "", path("/x", req -> throw(ApiError(404, "x"))))
    bare = App()
    urlpatterns(bare, "", path("/x", req -> throw(ApiError(404, "x"))))
    outer = App(error_response = (req, info) -> Res.send("outer"; status = info.status))
    got = String[]
    urlpatterns(outer, "",
        path("/nested", req -> begin
            push!(got, text(internalrequest(inner, Request("GET", "/x"))))
            push!(got, text(internalrequest(bare, Request("GET", "/x"))))
            throw(ApiError(400, "y"))
        end),
        # The same request object, handed to the other app and back.
        path("/x", req -> (push!(got, text(internalrequest(inner, req))); throw(ApiError(400, "y")))))
    @test text(internalrequest(outer, Request("GET", "/nested"))) == "outer"
    @test text(internalrequest(outer, Request("GET", "/x"))) == "outer"
    @test got == ["inner", "{\"message\":\"x\"}", "inner"]
end

@testset "catch_errors and serialize: what a ValidationError does" begin
    for app in (plain, styled)
        @test_throws ApiError internalrequest(app, Request("GET", "/message"); catch_errors = false)
        for target in ("/message", "/items/abc")
            E = target == "/message" ? ApiError : ValidationError
            @test_throws E internalrequest(app, Request("GET", target); serialize = false)
        end
    end
end

@testset "an auth validator that throws an ApiError has refused the token: 401" begin
    called = Ref(false)
    app = App(error_response = (req, info) -> (called[] = true; Res.send("x"; status = 500)))
    urlpatterns(app, "", path("/ok", req -> "ok"))
    mw = BearerAuth(token -> throw(ApiError(503, SECRET)))
    resp = CL.with_logger(CL.NullLogger()) do
        internalrequest(app, Request("GET", "/ok", ["Authorization" => "Bearer t"]); middleware = [mw])
    end
    @test resp.status == 401 && !called[]
    @test !occursin(SECRET, text(resp))
end
end

@testitem "App(error_response): over a socket (#1096)" tags=[:core, :network] setup=[NitroCommon] begin
using Test, JSON
import HTTP
using Nitro

app = App(mod = @__MODULE__, error_response = (req, info) ->
    Res.json((; kind = info.kind, message = info.message); status = info.status))
urlpatterns(app, "", path("/gone", req -> throw(ApiError(410, "gone"))),
                     path("/later", req -> throw(ApiError(503, "later"; headers = ["Retry-After" => "30"]))),
                     path("/items/<int:id>", (req, id::Int) -> "ok"))
port = get_free_port()
serve(app; host = "127.0.0.1", port, async = true, show_banner = false, access_log = nothing)
try
    get_(t; method = "GET") = HTTP.request(method, "http://127.0.0.1:$port$t"; status_exception = false, retry = false)
    r = get_("/gone")
    @test r.status == 410 && JSON.parse(String(r.body))["message"] == "gone"
    r = get_("/later")
    @test r.status == 503 && HTTP.header(r, "Retry-After") == "30"
    r = get_("/items/x")
    @test r.status == 400 && JSON.parse(String(r.body))["kind"] == "validation"
    r = get_("/gone"; method = "HEAD")
    @test r.status == 410 && isempty(r.body)
finally
    terminate(app)
end
end
