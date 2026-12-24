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
        path("/toolarge", req -> throw(Nitro.Core.Errors.BodyReadError(:body_too_large))),
        path("/slowbody", req -> throw(Nitro.Core.Errors.BodyReadError(:body_timeout))),
        path("/cutshort", req -> throw(Nitro.Core.Errors.BodyReadError(:body_incomplete))),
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
    (Request("GET", "/toolarge"), 413, :body_too_large, "413: Content Too Large"),
    (Request("GET", "/slowbody"), 408, :body_timeout, "408: Request Timeout"),
    (Request("GET", "/cutshort"), 400, :body_incomplete, "400: Bad Request"),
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
    # The refusals are reached in the two items below, which check their own sets against this one.
    @test Set(c[3] for c in CASES) == setdiff(Set(ERROR_KINDS),
        (:missing_credentials, :invalid_credentials, :forbidden,
         :csrf, :cross_origin, :rate_limited, :rate_limiter_unavailable))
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
    # The renderer builds that 401 (it is a default refusal), and is told nothing of the `ApiError`.
    seen = Nitro.ErrorInfo[]
    app = App(error_response = (req, info) -> (push!(seen, info); Res.send("x"; status = info.status)))
    urlpatterns(app, "", path("/ok", req -> "ok"))
    mw = BearerAuth(token -> throw(ApiError(503, SECRET)))
    resp = CL.with_logger(CL.NullLogger()) do
        internalrequest(app, Request("GET", "/ok", ["Authorization" => "Bearer t"]); middleware = [mw])
    end
    @test resp.status == 401
    @test (only(seen).status, only(seen).kind, only(seen).message, only(seen).payload) == (401, :invalid_credentials, "", nothing)
    @test !occursin(SECRET, text(resp))
end
end

@testitem "App(error_response): the default refusals (#1096)" tags=[:core, :middleware, :auth, :security] setup=[NitroCommon] begin
using Test, JSON
using Nitro
using Nitro.Core.Errors: ERROR_KINDS

const SECRET = "S3NT1NEL"
const CL = Base.CoreLogging

@kwdef struct TeamClaims
    team::String
end
@kwdef struct VipClaims
    sub::String
end
Nitro.validate(c::VipClaims) = c.sub == "vip"

# The token's text decides: `ok` is a user without rights, anything else is refused, `boom` throws.
validator(t) = t == "ok" ? Nitro.Principal(Dict{String,Any}("sub" => "u1", "role" => "user")) :
               t == "boom" ? error(SECRET) : nothing
bearer(t) = ["Authorization" => "Bearer $t"]
const RAN = Ref(0)
ran(req) = (RAN[] += 1; "in")

const SEEN = Nitro.ErrorInfo[]
styled(req, info) = (push!(SEEN, info);
    Response(info.status, ["X-Rendered" => "1"], "R|$(info.kind)|$(info.message)|$(info.payload === nothing)"))
factory(req, reason) = Response(418, "F|$reason")

# name => (middleware for the factory keywords, handler, route options, request headers)
guarded(g; kw...) = GuardMiddleware(g(; kw...))
const AUTH = BearerAuth(validator)
const CASES = (
    (name = "bearer, none", mw = kw -> [BearerAuth(validator; kw...)], key = :unauthorized, headers = Pair{String,String}[],
     status = 401, kind = :missing_credentials, body = "Unauthorized: Missing or invalid Authorization header"),
    (name = "bearer, bad", mw = kw -> [BearerAuth(validator; kw...)], key = :unauthorized, headers = bearer("no"),
     status = 401, kind = :invalid_credentials, body = "Unauthorized: Invalid or expired token"),
    (name = "bearer, validator throws", mw = kw -> [BearerAuth(validator; kw...)], key = :unauthorized, headers = bearer("boom"),
     status = 401, kind = :invalid_credentials, body = "Unauthorized: Invalid or expired token"),
    (name = "cookie, none", mw = kw -> [CookieAuthMiddleware(validator; kw...)], key = :unauthorized, headers = Pair{String,String}[],
     status = 401, kind = :missing_credentials, body = "Unauthorized: Missing or invalid authentication cookie"),
    (name = "cookie, bad", mw = kw -> [CookieAuthMiddleware(validator; kw...)], key = :unauthorized, headers = ["Cookie" => "auth_token=no"],
     status = 401, kind = :invalid_credentials, body = "Unauthorized: Invalid or expired token"),
    (name = "role", mw = kw -> [AUTH, GuardMiddleware(role_required("admin"; kw...))], key = :denied, headers = bearer("ok"),
     status = 403, kind = :forbidden, body = "Forbidden"),
    (name = "permission", mw = kw -> [AUTH, GuardMiddleware(permission_required("edit"; kw...))], key = :denied, headers = bearer("ok"),
     status = 403, kind = :forbidden, body = "Forbidden"),
    (name = "kid", mw = kw -> [AUTH, GuardMiddleware(kid_required("k1"; kw...))], key = :denied, headers = bearer("ok"),
     status = 403, kind = :forbidden, body = "Forbidden"),
)
const CLAIMS = (
    (name = "claims, no token", handler = (req, c::Claims{TeamClaims}) -> ran(req), mw = nothing, key = :claims_unauthorized,
     headers = Pair{String,String}[], status = 401, kind = :missing_credentials, body = "Unauthorized"),
    (name = "claims, do not bind", handler = (req, c::Claims{TeamClaims}) -> ran(req), mw = [AUTH], key = :claims_denied,
     headers = bearer("ok"), status = 403, kind = :forbidden, body = "Forbidden: "),
    (name = "claims, refused by validate", handler = (req, c::Claims{VipClaims}) -> ran(req), mw = [AUTH], key = :claims_denied,
     headers = bearer("ok"), status = 403, kind = :forbidden, body = "Forbidden: a validator rejected the claims"),
)

function ask(app, headers; kw...)
    logger = Test.TestLogger(min_level = CL.Debug)
    r = CL.with_logger(() -> internalrequest(app, Request("GET", "/x", headers); kw...), logger)
    return r, logger.logs
end
rendered(logs) = join((string(l.message, " ", sprint(show, l.kwargs)) for l in logs), "\n")
newapp(renderer; kw...) = renderer ? App(; error_response = styled, kw...) : App(; kw...)
# Every setting of the two flags: a refusal is a response, so neither decides whether it is rendered.
const FLAGS = ((;), (; catch_errors = false), (; serialize = false))

function check(app, c, renderer, given; kw...)
    empty!(SEEN); RAN[] = 0
    r, logs = ask(app, c.headers; kw...)
    @test RAN[] == 0
    if given
        @test r.status == 418 && text(r) == "F|$(c.kind)" && isempty(SEEN)
    elseif renderer
        @test r.status == c.status && text(r) == "R|$(c.kind)||true"
        @test Nitro.header(r, "X-Rendered") == "1"
        info = only(SEEN)
        @test (info.status, info.kind, info.message, info.payload) == (c.status, c.kind, "", nothing)
    else
        @test r.status == c.status && startswith(text(r), c.body) && isempty(SEEN)
        # `BearerAuth` alone adds a header, its challenge.
        challenge = !startswith(c.name, "bearer") ? [] : ["WWW-Authenticate" =>
            (c.kind === :missing_credentials ? "Bearer" : "Bearer error=\"invalid_token\"")]
        @test r.headers == challenge
    end
    @test isempty(filter(l -> l.level >= CL.Info, logs))       # a refusal is not logged
    @test !occursin(SECRET, string(text(r), rendered(logs), SEEN))
end

@testset "$(c.name): renderer=$renderer factory=$given" for c in CASES, renderer in (false, true), given in (false, true)
    app = newapp(renderer)
    mw = c.mw(given ? (; c.key => factory) : (;))
    urlpatterns(app, "", path("/x", ran; middleware = mw))
    foreach(kw -> check(app, c, renderer, given; kw...), FLAGS)
end

@testset "$(c.name): renderer=$renderer factory=$given" for c in CLAIMS, renderer in (false, true), given in (:no, :app, :route)
    app = newapp(renderer; (given === :app ? (; c.key => factory) : (;))...)
    urlpatterns(app, "", path("/x", c.handler; middleware = c.mw, (given === :route ? (; c.key => factory) : (;))...))
    foreach(kw -> check(app, c, renderer, given !== :no; kw...), FLAGS)
end

@testset "BearerAuth's own 401 carries a challenge, and nothing else does" begin
    challenges(r) = [v for (k, v) in r.headers if lowercase(k) == "www-authenticate"]
    function refusals(layer; header = "Authorization", scheme = "Bearer", app = App())
        urlpatterns(app, "", path("/x", ran; middleware = [layer]))
        return [first(ask(app, h)) for h in (Pair{String,String}[], [header => "$scheme no"])]
    end
    plain = ["Bearer"]
    invalid = ["Bearer error=\"invalid_token\""]

    @testset "the scheme and the header decide it" begin
        @test challenges.(refusals(BearerAuth(validator))) == [plain, invalid]
        @test challenges.(refusals(BearerAuth(validator; header = "authorization"))) == [plain, invalid]
        # The configured spelling is used, and `error` is defined for `Bearer` alone.
        @test challenges.(refusals(BearerAuth(validator; scheme = "bearer"); scheme = "bearer")) ==
              [["bearer"], ["bearer error=\"invalid_token\""]]
        @test challenges.(refusals(BearerAuth(validator; scheme = "Token"); scheme = "Token")) == [["Token"], ["Token"]]
        for scheme in ("", "Two Words", "Tok\r\nX-Evil: 1", "caf\u00e9", "a,b")
            rs = refusals(BearerAuth(validator; scheme); scheme = "Bearer")
            @test all(r -> r.status == 401 && isempty(r.headers), rs)
        end
        rs = refusals(BearerAuth(validator; header = "X-Api-Key", scheme = "Key"); header = "X-Api-Key", scheme = "Key")
        @test all(r -> r.status == 401 && isempty(r.headers), rs)
    end

    @testset "a rendered 401 gets it, on a copy; the renderer's own stays" begin
        shared = Response(401, ["X-App" => "1"], "mine")
        app = App(error_response = (req, info) -> shared)
        first_pair = refusals(BearerAuth(validator); app)
        second_pair = [first(ask(app, h)) for h in (Pair{String,String}[], bearer("no"))]
        @test challenges.(first_pair) == challenges.(second_pair) == [plain, invalid]
        @test shared.headers == ["X-App" => "1"]
        own = App(error_response = (req, info) -> Response(401, ["www-authenticate" => "Mine"], "x"))
        @test challenges.(refusals(BearerAuth(validator); app = own)) == [["Mine"], ["Mine"]]
        broken = App(error_response = (req, info) -> error("broke"))
        @test challenges.(refusals(BearerAuth(validator); app = broken)) == [plain, invalid]
    end

    @testset "the app's own factory is left alone" begin
        shared = Response(401, "app")
        @test all(r -> r === shared, refusals(BearerAuth(validator; unauthorized = (req, reason) -> shared)))
    end

    @testset "layers do not share it, and cookie auth, Claims and login_required send none" begin
        layers = (BearerAuth(validator), BearerAuth(validator; scheme = "Token"))
        @test [challenges(refusals(l)[1]) for l in layers] == [plain, ["Token"]]
        @test isempty(Nitro.Core.Middleware.AuthMiddleware.INVALID_HEADER.headers)
        @test isempty(Nitro.Core.Middleware.AuthMiddleware.EXPIRED_TOKEN.headers)
        others = ([CookieAuthMiddleware(validator)] => ran, [GuardMiddleware(login_required())] => ran,
                  [] => (req, c::Claims{TeamClaims}) -> ran(req))
        for renderer in (false, true), (mw, handler) in others
            app = newapp(renderer)
            urlpatterns(app, "", path("/x", handler; middleware = mw))
            r, _ = ask(app, ["Cookie" => "auth_token=no"])
            @test r.status in (401, 302) && isempty(challenges(r))
        end
    end

    @testset "without a renderer every refusal is one shared response, built with the layer" begin
        for headers in (Pair{String,String}[], bearer("no"))
            refuse = BearerAuth(validator)(ran)
            @test refuse(Request("GET", "/x", headers)) === refuse(Request("GET", "/x", headers))
        end
    end
end

@testset "every refusal kind is documented and reached" begin
    kinds = Set(c.kind for c in (CASES..., CLAIMS...))
    @test kinds == Set((:missing_credentials, :invalid_credentials, :forbidden)) && kinds ⊆ ERROR_KINDS
end

@testset "a renderer that fails never admits the request" begin
    renderers = ("throws" => (req, info) -> error(SECRET), "a Dict" => (req, info) -> Dict("password" => SECRET),
                 "nothing" => (req, info) -> nothing)
    for c in (CASES..., CLAIMS...), (_, f) in renderers, kw in FLAGS
        app = App(error_response = f)
        urlpatterns(app, "", haskey(c, :handler) ? path("/x", c.handler; middleware = c.mw) :
                                                   path("/x", ran; middleware = c.mw((;))))
        RAN[] = 0
        r, logs = ask(app, c.headers; kw...)
        @test RAN[] == 0 && r.status == c.status && startswith(text(r), c.body)
        mine = only(filter(l -> l.level >= CL.Info, logs))
        @test mine.level == CL.Error && mine.kwargs[:kind] === c.kind
        @test !haskey(mine.kwargs, :type) || !occursin(SECRET, rendered([mine]))
    end
    # A `200` is sent as built, and the handler still does not run.
    for c in (CASES..., CLAIMS...)
        app = App(error_response = (req, info) -> Response(200, "fine"))
        urlpatterns(app, "", haskey(c, :handler) ? path("/x", c.handler; middleware = c.mw) :
                                                   path("/x", ran; middleware = c.mw((;))))
        RAN[] = 0
        r, _ = ask(app, c.headers)
        @test RAN[] == 0 && text(r) == "fine"
    end
end

@testset "show_errors = false silences the renderer's failure, on a refusal too" begin
    app = App(error_response = (req, info) -> error("broke"))
    urlpatterns(app, "", path("/x", ran; middleware = [BearerAuth(validator)]))
    for (show_errors, n) in ((true, 1), (false, 0))
        logger = Test.TestLogger(min_level = CL.Info)
        r = CL.with_logger(() -> Nitro.Core.setupmiddleware(app; show_errors)(Request("GET", "/x")), logger)
        @test r.status == 401 && length(logger.logs) == n
    end
end

@testset "one guard, two apps: the app running the request renders" begin
    shared = [AUTH, GuardMiddleware(role_required("admin"))]
    apps = [App(error_response = (req, info) -> Response(info.status, "one")),
            App(error_response = (req, info) -> Response(info.status, "two")), App()]
    for app in apps
        urlpatterns(app, "", path("/x", ran; middleware = shared))
    end
    @test [text(ask(app, bearer("ok"))[1]) for app in apps] == ["one", "two", "Forbidden"]
    outer = App(error_response = (req, info) -> Response(info.status, "outer"))
    got = String[]
    urlpatterns(outer, "", path("/x", req -> (push!(got, text(internalrequest(apps[2], req))); "in");
                                middleware = [AUTH]))
    ask(outer, bearer("ok"))
    @test got == ["two"]
end

@testset "what never reaches the renderer" begin
    app = App(error_response = styled)
    urlpatterns(app, "",
        path("/login", ran; middleware = [GuardMiddleware(login_required())]),
        path("/login-url", ran; middleware = [GuardMiddleware(login_required(redirect_url = "/sign-in"))]),
        path("/login-denied", ran; middleware = [GuardMiddleware(login_required(denied = factory))]),
        path("/own", ran; middleware = [GuardMiddleware(req -> Response(403, "mine"))]))
    empty!(SEEN)
    go(t) = internalrequest(app, Request("GET", t))
    @test go("/login").status == 302 && go("/login-url").status == 302
    @test Nitro.header(go("/login-url"), "Location") == "/sign-in"
    @test text(go("/login-denied")) == "F|login_required" && text(go("/own")) == "mine"
    @test isempty(SEEN)
end

@testset "a rendered refusal keeps the CORS headers and the session cookie" begin
    app = App(error_response = styled)
    write_session = h -> (req -> (getsession(req)["n"] = 1; h(req)))
    urlpatterns(app, "", path("/x", ran; middleware = [write_session, AUTH]))
    mw = [Cors(allowed_origins = ["https://a.example"]), SessionMiddleware(store = MemoryStore())]
    r = internalrequest(app, Request("GET", "/x", ["Origin" => "https://a.example"]); middleware = mw)
    @test text(r) == "R|missing_credentials||true"
    @test Nitro.header(r, "Access-Control-Allow-Origin") == "https://a.example"
    @test !isempty(Nitro.header(r, "Set-Cookie"))
end

@testset "the renderer and a factory cannot read the claim through the exception stack" begin
    depth = Int[]
    look(r) = (push!(depth, length(current_exceptions())); r)
    for c in CLAIMS[2:3], kw in ((; error_response = (req, info) -> look(Response(403, ""))),
                                 (; claims_denied = (req, reason) -> look(Response(403, ""))))
        app = App(; kw...)
        urlpatterns(app, "", path("/x", c.handler; middleware = c.mw))
        ask(app, c.headers)
    end
    @test depth == [0, 0, 0, 0]
end

@testset "a refusal without a renderer allocates nothing more, and nothing prints a renderer" begin
    U = Nitro.Core.Util
    app = App()
    req = Request("GET", "/x")
    Nitro.Core.setupmiddleware(app)(req)             # gives the request the app's scope
    default = Response(403, "Forbidden")
    U._refused(default, req, :forbidden)
    @test U._refused(default, req, :forbidden) === default
    @test allocs(() -> U._refused(default, req, :forbidden)).count == 0
    g = role_required("admin")
    @test allocs(() -> g(req)).count == 0
    sapp = App(error_response = let s = SECRET; (req, info) -> Response(403, s) end)
    urlpatterns(sapp, "", path("/x", ran; middleware = [AUTH, GuardMiddleware(g)]))
    @test !occursin(SECRET, string(repr(sapp), repr(AUTH), repr(g), repr(Nitro.describe(sapp))))
end
end

@testitem "App(error_response): CSRF, cross-origin and rate limit (#1096)" tags=[:core, :middleware, :security, :csrf] setup=[NitroCommon] begin
using Test, JSON, Dates, Sockets
using Nitro
using Nitro: csrf_token!, setip!
using Nitro.Core.Errors: ERROR_KINDS

const LEAK = "S3NT1NEL"
const CL = Base.CoreLogging
const CSRF_SECRET = "csrf-renderer-secret-0123456789abcdef"
const RAN = Ref(0)
ran(req) = (RAN[] += 1; "in")

const SEEN = Nitro.ErrorInfo[]
styled(req, info) = (push!(SEEN, info);
    Response(info.status, ["X-Rendered" => "1"], "R|$(info.kind)|$(info.message)|$(info.payload === nothing)"))
const FLAGS = ((;), (; catch_errors = false), (; serialize = false))
rate_names(r) = Set(lowercase(k) for (k, _) in r.headers if startswith(lowercase(k), "x-ratelimit-") || lowercase(k) == "retry-after")
cookies(r) = [v for (k, v) in r.headers if lowercase(k) == "set-cookie"]
cookie(r, name) = (l = only(filter(startswith("$name="), cookies(r))); String(split(split(l, ';')[1], '='; limit = 2)[2]))

function ask(app, req, mw; kw...)
    logger = Test.TestLogger(min_level = CL.Info)
    # Not `internalrequest`, which gives the request an address: one case has none.
    r = CL.with_logger(() -> Nitro.Core.setupmiddleware(app; middleware = mw, kw...)(req), logger)
    return r, logger.logs
end
client(ip) = (req = Request("GET", "/x"); setip!(req, ip); req)
A, B = ip"192.0.2.1", ip"192.0.2.2"
limiter(; kw...) = RateLimiter(; rate_limit = 1, window = Minute(1), auto_extract_ip = false, kw...)

# Each case answers (middleware, refused request); the limiter's have spent the quota first.
function spent(lf)
    lf.middleware(req -> Response(200))(client(A))
    return lf
end
const CASES = (
    (name = "csrf", make = () -> (CSRFMiddleware(CSRF_SECRET), Request("POST", "/x")), status = 403, kind = :csrf,
     body = "{\"error\":\"Invalid CSRF token\"}", rate = Set{String}()),
    (name = "cross-origin", make = () -> (CrossOriginProtection(), Request("POST", "/x", ["Sec-Fetch-Site" => "cross-site"])),
     status = 403, kind = :cross_origin, body = "{\"error\":\"Cross-origin request refused\"}", rate = Set{String}()),
    ((name = "$strategy, over the limit", make = () -> (spent(limiter(; strategy)), client(A)), status = 429, kind = :rate_limited,
      body = nothing, rate = Set(["x-ratelimit-limit", "x-ratelimit-remaining", "x-ratelimit-reset", "retry-after"]))
     for strategy in (:fixed_window, :sliding_window))...,
    ((name = "$strategy, store full", make = () -> (spent(limiter(; strategy, max_clients = 1)), client(B)), status = 503,
      kind = :rate_limiter_unavailable, body = "Service Unavailable", rate = Set(["retry-after"]))
     for strategy in (:fixed_window, :sliding_window))...,
    ((name = "$strategy, no address", make = () -> (limiter(; strategy), Request("GET", "/x")), status = 503,
      kind = :rate_limiter_unavailable, body = "Service Unavailable", rate = Set{String}())
     for strategy in (:fixed_window, :sliding_window))...,
)
function app_for(f)
    app = f === nothing ? App() : App(error_response = f)
    urlpatterns(app, "", path("/x", ran; method = "GET"), path("/x", ran; method = "POST"))
    return app
end

@testset "$(c.name)" for c in CASES
    for kw in FLAGS
        mw, req = c.make()
        empty!(SEEN); RAN[] = 0
        plain, _ = ask(app_for(nothing), req, [mw]; kw...)
        @test plain.status == c.status && RAN[] == 0 && isempty(SEEN) && isempty(cookies(plain))
        c.body === nothing ? (@test !isempty(text(plain))) : (@test text(plain) == c.body)
        @test rate_names(plain) == c.rate

        mw, req = c.make()
        r, logs = ask(app_for(styled), req, [mw]; kw...)
        @test r.status == c.status && RAN[] == 0 && text(r) == "R|$(c.kind)||true"
        @test Nitro.header(r, "X-Rendered") == "1" && rate_names(r) == c.rate && isempty(cookies(r))
        info = only(SEEN)
        @test (info.status, info.kind, info.message, info.payload) == (c.status, c.kind, "", nothing)

        # A renderer that fails still refuses, with Nitro's own answer.
        for f in ((req, info) -> error(LEAK), (req, info) -> Dict("password" => LEAK), (req, info) -> nothing)
            mw, req = c.make()
            r, logs = ask(app_for(f), req, [mw]; kw...)
            @test r.status == c.status && RAN[] == 0 && text(r) == text(plain) && rate_names(r) == c.rate
            @test count(l -> l.level == CL.Error && get(l.kwargs, :kind, nothing) === c.kind, logs) == 1
        end
        # A `200` is sent as built, and the handler still does not run.
        mw, req = c.make()
        r, _ = ask(app_for((req, info) -> Response(200, "fine")), req, [mw]; kw...)
        @test text(r) == "fine" && RAN[] == 0 && rate_names(r) == c.rate
    end
end

@testset "every refusal kind is reached" begin
    kinds = Set(c.kind for c in CASES)
    @test kinds == Set((:csrf, :cross_origin, :rate_limited, :rate_limiter_unavailable)) && kinds ⊆ ERROR_KINDS
end

@testset "the limiter's own headers win, and fail_open renders nothing" begin
    lying(req, info) = Response(info.status, ["Retry-After" => "999999", "x-ratelimit-remaining" => "50"], "no")
    r, _ = ask(app_for(lying), client(A), [spent(limiter())])
    @test r.status == 429 && Nitro.header(r, "X-RateLimit-Remaining") == "0"
    @test 1 <= parse(Int, Nitro.header(r, "Retry-After")) <= 60
    @test count(((k, _),) -> lowercase(k) in ("retry-after", "x-ratelimit-remaining"), r.headers) == 2
    empty!(SEEN)
    for (mw, req) in ((limiter(fail_open = true), Request("GET", "/x")), (spent(limiter(max_clients = 1, fail_open = true)), client(B)))
        r, _ = ask(app_for(styled), req, [mw])
        @test r.status == 200 && isempty(SEEN)
    end
end

@testset "CSRF: a stale token gets the app's body and a working cookie ($name)" for (name, f) in (
        ("styled", styled), ("public cache", (req, info) -> Response(403, ["Cache-Control" => "public, max-age=60"], "no")),
        ("a 200", (req, info) -> Response(200, "fine")), ("throws", (req, info) -> error(LEAK)))
    app = app_for(f)
    urlpatterns(app, "", path("/form", req -> csrf_token!(req); method = "GET"))
    mw = [SessionMiddleware(cookie_name = "sid", store = MemoryStore{String, Dict{String,Any}}()), CSRFMiddleware(CSRF_SECRET)]
    first_visit = internalrequest(app, Request("GET", "/form"); middleware = mw)
    token, tokcookie = text(first_visit), cookie(first_visit, "__Host-csrf_token")
    post(sid, tc, t) = internalrequest(app, Request("POST", "/x",
        ["Cookie" => "sid=$sid; __Host-csrf_token=$tc", "X-CSRF-Token" => t]); middleware = mw)
    # The session is gone, so the genuine token is stale.
    RAN[] = 0
    refused = post("33333333-3333-4333-8333-333333333333", tokcookie, token)
    @test RAN[] == 0 && length(cookies(refused)) == 2
    @test occursin("private", Nitro.header(refused, "Cache-Control")) || occursin("no-store", Nitro.header(refused, "Cache-Control"))
    @test !occursin("public", Nitro.header(refused, "Cache-Control"))
    fresh = cookie(refused, "__Host-csrf_token")
    @test post(cookie(refused, "sid"), fresh, String(split(fresh, '.')[1])).status == 200 && RAN[] == 1
    # A blind POST, which echoes nothing, is still given no token.
    blind = internalrequest(app, Request("POST", "/x", ["Cookie" => "__Host-csrf_token=$tokcookie"]); middleware = mw)
    @test !any(startswith("__Host-csrf_token="), cookies(blind)) && RAN[] == 1
end

# A renderer that rotates and then fails (#1096) is answered with Nitro's own body, but the session id
# has changed all the same.
@testset "CSRF: a renderer that rotates the session still leaves a working token ($name)" for (name, after) in (
        ("returns", () -> Response(403, "no")), ("then throws", () -> error(LEAK)), ("then returns no Response", () -> nothing))
    store = MemoryStore{String, Dict{String,Any}}()
    app = app_for((req, info) -> (Nitro.regenerate_session!(req, store); after()))
    urlpatterns(app, "", path("/form", req -> csrf_token!(req); method = "GET"))
    mw = [SessionMiddleware(cookie_name = "sid", store = store), CSRFMiddleware(CSRF_SECRET)]
    v = internalrequest(app, Request("GET", "/form"); middleware = mw)
    post(sid, tc, t) = internalrequest(app, Request("POST", "/x",
        ["Cookie" => "sid=$sid; __Host-csrf_token=$tc", "X-CSRF-Token" => t]); middleware = mw)
    RAN[] = 0
    refused = post("33333333-3333-4333-8333-333333333333", cookie(v, "__Host-csrf_token"), text(v))
    @test refused.status == 403 && RAN[] == 0
    fresh = cookie(refused, "__Host-csrf_token")
    @test post(cookie(refused, "sid"), fresh, String(split(fresh, '.')[1])).status == 200 && RAN[] == 1
end

@testset "CSRF: the token cookie is private even when the session is not written" begin
    # No `SessionMiddleware` here to mark the response: the binding is set by hand.
    app = app_for((req, info) -> Response(403, ["Cache-Control" => "public, max-age=60"], "no"))
    bind = h -> (req -> (Nitro.Core._state(req).session_id = "33333333-3333-4333-8333-333333333333"; h(req)))
    stale = Response(200)
    token = Nitro.Core.Middleware.CSRFMiddleware_.issue_csrf_token!(stale, CSRF_SECRET; binding = "another-session")
    req = Request("POST", "/x", ["Cookie" => "__Host-csrf_token=$(cookie(stale, "__Host-csrf_token"))", "X-CSRF-Token" => token])
    r, _ = ask(app, req, [bind, CSRFMiddleware(CSRF_SECRET)])
    @test length(cookies(r)) == 1
    @test occursin("private", Nitro.header(r, "Cache-Control")) && !occursin("public", Nitro.header(r, "Cache-Control"))
end

@testset "one shared const response, many refusals at once" begin
    shared = Response(403, ["X-App" => "1"], "no")
    app = app_for((req, info) -> shared)
    mw = [SessionMiddleware(cookie_name = "sid", store = MemoryStore{String, Dict{String,Any}}()), CSRFMiddleware(CSRF_SECRET)]
    urlpatterns(app, "", path("/form", req -> csrf_token!(req); method = "GET"))
    v = internalrequest(app, Request("GET", "/form"); middleware = mw)
    token, tc = text(v), cookie(v, "__Host-csrf_token")
    lost = "33333333-3333-4333-8333-333333333333"
    pipe_csrf = Nitro.Core.setupmiddleware(app; middleware = mw)
    pipe_rate = Nitro.Core.setupmiddleware(app; middleware = [spent(limiter())])
    tasks = map(1:200) do i
        Threads.@spawn isodd(i) ?
            pipe_csrf(Request("POST", "/x", ["Cookie" => "sid=$lost; __Host-csrf_token=$tc", "X-CSRF-Token" => token])) :
            pipe_rate(client(A))
    end
    rs = fetch.(tasks)
    @test all(r -> r.status == 403 && text(r) == "no", rs)
    @test shared.headers == ["X-App" => "1"]
    @test all(r -> length(cookies(r)) == 2 && isempty(rate_names(r)), rs[1:2:end])
    @test all(r -> isempty(cookies(r)) && length(rate_names(r)) == 4 && length(r.headers) == 5, rs[2:2:end])
    # No client was handed another's session or token.
    @test allunique(cookie(r, "sid") for r in rs[1:2:end]) && allunique(cookie(r, "__Host-csrf_token") for r in rs[1:2:end])
end

@testset "a refusal without a renderer goes through at no cost" begin
    RL = Nitro.Core.Middleware.RateLimiterMiddleware
    app = app_for(nothing)
    req = client(A)
    Nitro.Core.setupmiddleware(app)(req)
    default = Response(429, ["Retry-After" => "5"], "slow down")
    RL._refuse(default, req, :rate_limited)
    @test RL._refuse(default, req, :rate_limited) === default
    @test allocs(() -> RL._refuse(default, req, :rate_limited)).count == 0
end
end

@testitem "App(error_response): the fixed 500s, the log fields and the docs (#1096)" tags=[:core, :middleware] setup=[NitroCommon] begin
using Test, JSON
using Nitro
using Nitro.Core.Errors: ERROR_KINDS

const CL = Base.CoreLogging
const PAGE = replace(read(joinpath(pkgdir(Nitro), "docs", "src", "api", "middleware.md"), String), "\r\n" => "\n")
struct ForeignLeaf end
(::ForeignLeaf)(req) = Response(200, "foreign")

styled(req, info) = Response(info.status, "R|$(info.kind)|$(info.message)|$(info.payload === nothing)")
const FIXED = "{\"message\":\"500: Internal Server Error\"}"
reroute(h) = req -> (req.method = "DELETE"; h(req))

# Each answers (app, request, middleware) for one of the four answers that are no exception.
function broken(site, f)
    app = f === nothing ? App() : App(error_response = f)
    mw = Function[]
    if site === :not_a_response
        urlpatterns(app, "", path("/x/<int:id>", (req, id::Int) -> "in"; method = "GET"))
        push!(mw, h -> (req -> (h(req); 42)))
    elseif site === :rerouted
        guard = GuardMiddleware(role_required("admin"))
        urlpatterns(app, "", path("/x/<int:id>", (req, id::Int) -> "in"; method = "GET", middleware = [reroute]),
                             path("/x/<int:id>", (req, id::Int) -> "deleted"; method = "DELETE", middleware = [guard]))
    elseif site === :foreign_leaf
        Nitro.Core.Types.register_route!(app.service.router, "GET", "/x/{id}", ForeignLeaf())
    end
    return app, Request("GET", "/x/7?token=S3NT1NEL"), mw
end
function ask(app, req, mw; kw...)
    logger = Test.TestLogger(min_level = CL.Info)
    r = CL.with_logger(() -> internalrequest(app, req; middleware = mw, kw...), logger)
    return r, logger.logs
end

@testset "$site is an :internal error the renderer answers" for site in (:not_a_response, :rerouted, :foreign_leaf)
    r, plain_logs = ask(broken(site, nothing)...)
    @test r.status == 500 && text(r) == FIXED && length(plain_logs) == 1
    for kw in ((;), (; catch_errors = false))
        r, logs = ask(broken(site, styled)...; kw...)
        @test r.status == 500 && text(r) == "R|internal||true"
        @test [l.message for l in logs] == [l.message for l in plain_logs]     # still logged, once
    end
    # A renderer that fails here too is called once, and Nitro's own body is sent.
    for bad in ((req, info) -> error("broke"), (req, info) -> 42)
        calls = Ref(0)
        r, logs = ask(broken(site, (req, info) -> (calls[] += 1; bad(req, info)))...)
        @test r.status == 500 && text(r) == FIXED && calls[] == 1 && length(logs) == 2
    end
end

@testset "a chain that was never built" begin
    # Nothing in Nitro publishes an entry without its chain, so the answer is asked for directly.
    unbuilt = Nitro.Core.RouterHOF._unbuilt_chain
    for (f, body) in ((nothing, "500: Internal Server Error"), (styled, "R|internal||true"))
        app = f === nothing ? App() : App(error_response = f)
        req = Request("GET", "/x")
        Nitro.Core.setupmiddleware(app)(req)
        r = @test_logs (:error, r"without its chain") unbuilt(req, "GET", "/x")
        @test r.status == 500 && text(r) == body
    end
end

@testset "a renderer's failure says which request it was" begin
    for (f, handler) in (((req, info) -> error("broke"), (req, id::Int) -> throw(ApiError(409, "no"))),
                         ((req, info) -> 42, (req, id::Int) -> throw(ApiError(409, "no"))))
        app = App(error_response = f)
        urlpatterns(app, "", path("/items/<int:id>", handler; method = "GET"))
        r, logs = ask(app, Request("GET", "/items/7?token=S3NT1NEL"), Function[])
        record = only(logs)
        @test r.status == 409 && startswith(record.message, "App(error_response")
        @test record.kwargs[:method] == "GET" && record.kwargs[:route] == "/items/{id}"
        @test !occursin("S3NT1NEL", sprint(show, record.kwargs))
    end
    # Before routing there is no route, and a method the client made up is not repeated.
    app = App(error_response = (req, info) -> 42)
    r, logs = ask(app, Request("S3NT1NEL", "/items/7"), [h -> (req -> throw(ApiError(409, "no")))])
    @test only(logs).kwargs[:route] === nothing && only(logs).kwargs[:method] == "other"
end

@testset "the table on the Middleware page has every kind, with its status" begin
    rows = [strip.(split(l, '|')[2:end-1]) for l in split(PAGE, '\n') if startswith(l, "| ") && count('|', l) == 6]
    documented = Dict{String, Vector{String}}()
    for row in rows
        startswith(row[2], "`:") && push!(get!(documented, strip(row[2], ['`', ':']), String[]), row[3])
    end
    @test Set(keys(documented)) == Set(string.(ERROR_KINDS))
    for (kind, status) in (:csrf => 403, :cross_origin => 403, :rate_limited => 429, :rate_limiter_unavailable => 503,
                           :forbidden => 403, :missing_credentials => 401, :invalid_credentials => 401, :internal => 500)
        @test all(contains("`$status`"), documented[string(kind)])
    end
end

@testset "the example: one envelope for every error" begin
    section = PAGE[findfirst("#### One envelope for the whole app", PAGE)[1]:end]
    guide = Module(:EnvelopeGuide)
    include_string(guide, String(match(r"```julia\n(.*?)\n```"s, section)[1]), "middleware.md, one envelope")
    validator(t) = t in ("user", "admin") ? Nitro.Principal(Dict{String,Any}("sub" => "u", "role" => t)) : nothing
    app = Base.invokelatest(getglobal(guide, :build_app), validator)
    go(method, target, token = nothing, body = "") = internalrequest(app, Request(method, target,
        [(token === nothing ? () : ("Authorization" => "Bearer $token",))..., "Content-Type" => "application/json"], body))
    @test go("GET", "/orders/7", "user").status == 200
    @test go("GET", "/orders/quote").status == 200
    for (resp, status, code, message) in (
            (go("GET", "/orders/8", "user"), 404, "api_error", "no such order"),
            (go("GET", "/orders/x", "user"), 400, "validation", nothing),
            (go("POST", "/orders", "user", "{\"item\":1}"), 400, "validation", nothing),
            (go("GET", "/orders/7"), 401, "missing_credentials", nothing),
            (go("GET", "/orders/7", "nobody"), 401, "invalid_credentials", nothing),
            (go("DELETE", "/orders/7", "user"), 403, "forbidden", nothing),
            (go("GET", "/orders/quote"), 429, "rate_limited", nothing),
            (go("GET", "/nowhere"), 404, "not_found", nothing),
            (go("PUT", "/orders/7", "user"), 405, "method_not_allowed", nothing))
        @test resp.status == status
        body = JSON.parse(text(resp))
        @test collect(keys(body)) == ["error"] && Set(keys(body["error"])) == Set(["code", "message", "details"])
        @test (body["error"]["code"], body["error"]["message"]) == (code, message)
    end
    @test Nitro.header(go("PUT", "/orders/7", "user"), "Allow") != ""
    @test Nitro.header(go("GET", "/orders/quote"), "Retry-After") != ""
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
