@testitem "The middleware chain returns a response (ResponseBoundary)" tags=[:core, :middleware] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
import Nitro: App, path, urlpatterns

# `compose` wraps the global middleware chain in `RouterHOF.ResponseBoundary`, so what comes out
# of user code is held to the contract (`handle -> req -> resp`) once, and every framework layer
# outside it reads a `Response` rather than `Any` (docs/design/juliac-trim.md §3.7). A value
# that breaks the contract is answered with a 500 here. Before, the access log or `SecurityHeaders`
# threw on it (a bodyless 500), with neither installed it went out as an empty 200, and
# `internalrequest` threw a `MethodError`.

returning(v) = handler -> (req -> (handler(req); v))
const SENTINEL = "s3cret-value"

function served_app(; route_mw = Function[])
    app = App()
    urlpatterns(app, "", path("/x", req -> Res.send("ok"); method = "GET", middleware = route_mw))
    return app
end

# What one in-process request returns, with the error records it logged.
function logged(f)
    logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
    r = Base.CoreLogging.with_logger(f, logger)
    return r, logger.logs
end

@testset "the whole pipeline is typed Response" begin
    app = served_app()
    for serialize in (true, false)
        p = Nitro.Core.setupmiddleware(app; serialize)
        # One concrete type since #1049 step 5b (`HTTP.Response{B}` was a `UnionAll` over its body).
        @test only(Base.return_types(p, (Request,))) === Response
    end
    boundary = Nitro.Core.RouterHOF.compose(app.service, ())(req -> Res.send("x"))
    @test boundary isa Nitro.Core.RouterHOF.ResponseBoundary
    @test only(Base.return_types(boundary, (Request,))) === Response
end

@testset "a response passes through untouched" begin
    shared = Res.send("shared")
    app = served_app()
    r = Nitro.internalrequest(app, Request("GET", "/x"); middleware = [handler -> (req -> shared)])
    @test r === shared
end

@testset "anything else is a 500, logged by type and route, never by value" begin
    for (where, v) in Iterators.product((:global, :route), ("$SENTINEL", Dict("k" => SENTINEL), nothing, 42))
        app = where === :route ? served_app(route_mw = [returning(v)]) : served_app()
        mw = where === :global ? [returning(v)] : Function[]
        r, logs = logged() do
            Nitro.internalrequest(app, Request("GET", "/x?token=$SENTINEL"); middleware = mw)
        end
        @test r.status == 500
        @test String(r.body) == "{\"message\":\"500: Internal Server Error\"}"
        entry = only(logs)
        @test entry.level == Base.CoreLogging.Error
        @test occursin("not a Response", entry.message)
        @test entry.kwargs[:type] == typeof(v)
        @test entry.kwargs[:route] == "/x"
        @test !occursin(SENTINEL, sprint(show, entry.kwargs))
        @test !occursin(SENTINEL, entry.message)
    end
    # No route matched: the record says so rather than naming the request's target.
    app = served_app()
    r, logs = logged() do
        Nitro.internalrequest(app, Request("GET", "/$SENTINEL"); middleware = [handler -> (req -> 1)])
    end
    @test r.status == 500
    @test only(logs).kwargs[:route] === nothing
    @test !occursin(SENTINEL, sprint(show, only(logs).kwargs))
end

@testset "serialize = false: middleware still sees the handler's raw value" begin
    app = App()
    urlpatterns(app, "", path("/d", req -> Dict("a" => 1); method = "GET"))
    seen = Ref{Any}(nothing)
    # The Oxygen-era pattern: no serializer, a global middleware that formats.
    formatter = handler -> (req -> (v = handler(req); seen[] = v; Res.json(v)))
    r = Nitro.internalrequest(app, Request("GET", "/d"); serialize = false, middleware = [formatter])
    @test seen[] == Dict("a" => 1)
    @test r.status == 200 && String(r.body) == "{\"a\":1}"
    # Without one, the raw value reaches the boundary.
    r, logs = logged() do
        Nitro.Core.setupmiddleware(app; serialize = false)(Request("GET", "/d"))
    end
    @test r.status == 500
    @test only(logs).kwargs[:type] == Dict{String, Int}
end
end

@testitem "The middleware chain returns a response — over a socket" tags=[:core, :middleware, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
import Nitro: App, path, urlpatterns

function serving(f, app; kw...)
    port = get_free_port()
    logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
    Base.CoreLogging.with_logger(logger) do
        serve(app; host = HOST, port = port, async = true, show_banner = false, kw...)
    end
    @test timedwait(() -> Base.isopen(app.service), 10.0) === :ok
    try
        r = HTTP.get("http://$HOST:$port/x"; status_exception = false, retry = false, readtimeout = 10)
        f(r, logger.logs)
    finally
        terminate(app)
    end
end

@testset "a global middleware's String is a 500 with a body, whatever the outer layers" begin
    for access_log in (true, false), security_headers in (nothing, SecurityHeaders())
        app = App()
        urlpatterns(app, "", path("/x", req -> Res.send("ok"); method = "GET"))
        serving(app; middleware = [handler -> (req -> "text")], access_log, security_headers) do r, logs
            @test r.status == 500
            @test String(r.body) == "{\"message\":\"500: Internal Server Error\"}"
            security_headers === nothing || @test HTTP.hasheader(r, "X-Frame-Options")
            @test count(l -> occursin("not a Response", l.message), logs) == 1
            @test !any(l -> occursin("outside the error handler", l.message), logs)
        end
    end
end
end

@testitem "Types.with_body — every body Nitro builds takes a static branch" tags=[:core, :middleware] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

# `with_body` (src/routeendpoint.jl) is the closed dispatch on a response's body (#1049 step 5b;
# `with_response` on HTTP.jl's `Response{B}` before it) that lets the write path call each body's
# code statically. `Response` is one concrete type whose `body` is `Messages.ResponseBody`, a closed
# `Union` of seven members, past the four inference splits: code that dispatches on `resp.body`
# without `with_body` makes a dynamic call, which a trimmed image refuses. So every body a Nitro
# builder produces must be a member, and every member a branch: this fails when either drifts.

const T = Nitro.Core.Types
const MS = Nitro.Core.Messages
const LISTED = (String, Vector{UInt8}, MS.EmptyBody, MS.RangeBody, T.StreamedFileBody, T.SSEBody,
                T.StreamBody)

# A function that dispatches on the body, as the write path does.
nbytes(b::Union{String, Vector{UInt8}}, r) = sizeof(b)
nbytes(b::MS.RangeBody, r) = length(b.data)
nbytes(::MS.EmptyBody, r) = 0
nbytes(::MS.AbstractBody, r) = -1
through_with_body(r::Response) = T.with_body(nbytes, r)

@testset "each body is a member and a branch, and only those" begin
    for B in LISTED
        @test B in Base.uniontypes(MS.ResponseBody)
    end
    @test Set(Base.uniontypes(MS.ResponseBody)) == Set(LISTED)
    # Through `with_body` every branch is static, and each hands `f` the body at its own type.
    @test isempty(dynamic_calls(through_with_body, (Response,)))
    rb = MS.RangeBody(view(UInt8[1, 2, 3, 4], 2:3))
    @test [T.with_body((b, r) -> typeof(b), r) for r in (Res.send("x"), Res.send(UInt8[1]),
           Response(204), Response(206, rb))] == [String, Vector{UInt8}, MS.EmptyBody, MS.RangeBody]
end

@testset "every Nitro builder's body is listed" begin
    dir = mktempdir()
    file = joinpath(dir, "a.txt")
    write(file, "hello world")
    req = Request("GET", "/a.txt")
    ranged = Request("GET", "/a.txt", ["Range" => "bytes=0-3"])
    built = Any[
        Res.send("x"), Res.json(Dict("a" => 1)), Res.json(UInt8[0x7b, 0x7d]), Res.html("<p>"),
        Res.status(204), Res.redirect("/"), Res.file(file), Res.file(req, file), Res.file(ranged, file),
        Res.file(req, file; stream = true), Res.file(ranged, file; stream = true), Res.sse(req), Res.stream(req),
        Nitro.Core.format_response("x"), Nitro.Core.format_response(Dict("a" => 1)),
        Response(404), Response(200, "x"),
        # A `loadfile` that returns some other byte array or string (#741's review).
        Res.file(file; loadfile = p -> codeunits(read(p, String))),
        Res.file(file; loadfile = p -> view(read(p), 1:5)),
        Res.file(file; loadfile = p -> SubString(read(p, String), 1, 5)),
        Res.file(req, file; loadfile = p -> codeunits(read(p, String))),
        Res.file(req, file; loadfile = p -> view(read(p), 1:5)),
        Res.file(ranged, file; loadfile = p -> view(read(p), 1:5)),
    ]
    try
        for r in built
            @test typeof(r.body) in LISTED
        end
    finally
        for r in built
            r.body isa Union{T.StreamedFileBody, T.SSEBody, T.StreamBody} && MS.body_close!(r.body)
        end
    end
end

@testset "loadfile: the same bytes, copied only when they are not a Vector{UInt8}" begin
    dir = mktempdir()
    file = joinpath(dir, "a.txt")
    write(file, "hello world")
    req = Request("GET", "/a.txt")
    bytes = Vector{UInt8}("hello world")
    @test Res.file(file; loadfile = _ -> bytes).body === bytes
    # Through `_servecontent` the whole content is the vector itself since #1049 step 5b (an
    # `HTTP.BytesBody` over it before).
    @test Res.file(req, file; loadfile = _ -> bytes).body === bytes
    for (load, want) in ((_ -> view(bytes, 1:5), b"hello"), (_ -> codeunits("hey"), b"hey"))
        r = Res.file(file; loadfile = load)
        @test r.body isa Vector{UInt8} && r.body == want
        @test parse(Int, Nitro.header(r, "Content-Length")) == length(want)
        rr = Res.file(req, file; loadfile = load)
        @test rr.body isa Vector{UInt8} && rr.body == want
    end
    r = Res.file(file; loadfile = _ -> SubString("hello", 1, 3))
    @test r.body isa String && r.body == "hel"
end

@testset "the server's body types are the ones the list was checked against" begin
    # The server writes the bodies in `_H1_BODY_TYPES` (src/core/h1server.jl, which its precompile list
    # walks), and releases the streamed ones (`_release_response_body!`, one method over the closed
    # `Union` since #1049 step 5b): a new body type is added to `ResponseBody`, `with_body`, that tuple
    # and LISTED above in the same change (#1021 step 9; before it, HTTP.jl's path counted
    # `_write_response_body!`'s methods here).
    @test Set(Nitro.Core._H1_BODY_TYPES) == Set(LISTED)
    @test length(methods(Nitro.Core._release_response_body!)) == 1
end

@testset "SecurityHeaders: static, a new response" begin
    SH = Nitro.Core.SecurityHeadersMiddleware
    # One `Response` type for every body since #1049 step 5b: the layer compiles once.
    @test isempty(dynamic_calls(SH._with_security_headers, (Response, Vector{Pair{String, String}})))
    @test isempty(dynamic_calls(SecurityHeaders()(req -> Res.send("x")), (Request,)))
    for inner in (Res.send("x"), Res.json(UInt8[0x7b, 0x7d]), Response(204))
        before = copy(inner.headers)
        out = SecurityHeaders()(req -> inner)(Request("GET", "/"))
        @test typeof(out.body) === typeof(inner.body) && out.body === inner.body
        @test out !== inner && inner.headers == before
        @test Nitro.hasheader(out, "X-Frame-Options")
    end
    # Anything that is not a response passes through: a router's own `SecurityHeaders()` can see a
    # handler's raw value under `serialize = false`, before the boundary does.
    @test SecurityHeaders()(req -> "raw")(Request("GET", "/")) == "raw"
end
end

@testitem "Nitro's own middleware reaches the response and the session at concrete types" tags=[:core, :middleware] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
import JSON

# The request-time middleware an app installs (`Cors`, `SessionMiddleware`, `CSRFMiddleware`,
# `RateLimiter`, the guards): what each read back from the inner layer or from `req.context` was
# `Any`, and every use of it was a dynamic call under the JIT and one `juliac --trim` rejects
# (docs/design/juliac-trim.md §3). These pin the typed paths, and the pass-through for a value
# that is not a response.

const M = Nitro.Core.Middleware
const T = Nitro.Core.Types
const R = Request

@testset "no dynamic call on the typed paths" begin
    cors = Cors(allowed_origins = ["https://a.example"])(req -> Res.send("x"))
    @test isempty(dynamic_calls(cors, (R,)))
    @test isempty(dynamic_calls(M.CORSMiddleware._with_cors_headers, (Any, Vector{Pair{String,String}})))
    # One `Response` type for every body since #1049 step 5b.
    @test isempty(dynamic_calls(M.RateLimiterMiddleware._with_rate_headers, (Response, Int, Int, Int)))
    @test isempty(dynamic_calls(M.RateLimiterMiddleware._expires_at,
                                (Tuple{Int, Nitro.Core.Dates.DateTime}, Nitro.Core.Dates.Second)))
    for body in (Dict{String,String}, JSON.Object{String,Any}, Any)
        @test isempty(dynamic_calls(M.CSRFMiddleware_._field_token, (body, String)))
    end
    @test isempty(dynamic_calls(M.CSRFMiddleware_._binding, (R,)))
    @test isempty(dynamic_calls(M.CSRFMiddleware_._session_persists, (R, Union{Nothing,String}, String)))
    @test isempty(dynamic_calls(M.GuardsMiddleware._request_claims, (R, String)))
end

@testset "a value that is not a response passes through untouched" begin
    raw = req -> "a raw value"
    req() = (r = Request("GET", "/"); setip!(r, Nitro.Core.Sockets.IPv4("127.0.0.1")); r)
    @test Cors(allowed_origins = ["https://a.example"])(raw)(req()) == "a raw value"
    @test RateLimiter(strategy = :fixed_window, rate_limit = 10).middleware(raw)(req()) == "a raw value"
    # Session and CSRF pass a raw value through only while no cookie of theirs is due: before,
    # each raised a `MethodError` on any raw value.
    session = SessionMiddleware(store = MemoryStore()).middleware
    csrf = CSRFMiddleware("typed-paths-csrf-secret-not-for-production-0123456789")
    @test session(raw)(req()) == "a raw value"
    @test session(csrf(raw))(req()) == "a raw value"
end

@testset "a cookie due on a raw value fails loudly, naming the type only" begin
    req() = Request("GET", "/")
    caught(f) = try f(); nothing catch e; e end
    session = SessionMiddleware(store = MemoryStore()).middleware
    writes = req -> (getsession(req)["k"] = "secret-session-value"; "secret raw value")
    err = caught(() -> session(writes)(req()))
    @test err isa ArgumentError && occursin("SessionMiddleware", err.msg) && occursin("String", err.msg)
    @test !occursin("secret", err.msg)
    csrf = CSRFMiddleware("typed-paths-csrf-secret-not-for-production-0123456789")
    asks = req -> (csrf_token!(req); "secret raw value")
    err = caught(() -> session(csrf(asks))(req()))
    @test err isa ArgumentError && occursin("CSRFMiddleware", err.msg)
    @test !occursin("secret", err.msg)
end

@testset "a session of another type cannot reach the store (#612, #1049)" begin
    # The request state's `session` is a typed field since #1049 step 5a: a handler cannot swap in
    # a session the store would refuse. What converts is stored as a `Dict{String,Any}`; what does
    # not is refused at the write, so neither `SessionMiddleware` nor `regenerate_session!` (which
    # still check the type, `_stored_session`) ever meets one.
    @test fieldtype(Nitro.Core.Types.RequestStateCold, :session) === Union{Nothing, Dict{String,Any}}
    req = Request("GET", "/")
    Nitro.Core._state(req).session = Dict("user_id" => 424242)
    @test Nitro.Core._state(req).session isa Dict{String,Any}
    @test_throws MethodError (Nitro.Core._state(req).session = Dict(:user_id => 424242))
    @test_throws Nitro.Core.Errors.SessionStoreFault Nitro.Core.Types._stored_session(Dict(:k => 1))
end

@testset "a JSON CSRF token that is not a string is no token" begin
    json(body) = (r = Request("POST", "/", ["Content-Type" => "application/json"], body); r)
    @test M.CSRFMiddleware_._presented_token(json("{\"_csrf\": \"abc\"}"), "X-CSRF-Token", "_csrf") == "abc"
    @test M.CSRFMiddleware_._presented_token(json("{\"_csrf\": 123}"), "X-CSRF-Token", "_csrf") === nothing
end

@testset "the session reads: Nitro's shape only (#1001, #1049)" begin
    req = Request("GET", "/")
    @test Nitro.Core.with_session(s -> s, req) === nothing
    d = Dict{String,Any}("user_id" => 1)
    Nitro.Core._state(req).session = d
    @test Nitro.Core.with_session(s -> s, req) === d
    # A `Symbol`-keyed session used to keep the JIT's dynamic call; `setsession!` refuses it, and
    # since #1049 step 5a so does the request state's typed field, at the write.
    @test_throws MethodError (Nitro.Core._state(req).session = Dict{Symbol,Any}(:user_id => 424242))
    @test Nitro.Core.with_session(s -> s, req) === d
    # Past `_session_persists`'s early answers (a new session, unrotated), so the answer is
    # whether the session holds data, read through `with_session`.
    Nitro.Core._state(req).session_new = true
    for (session, holds) in ((Dict{String,Any}(), false), (Dict{String,Any}("a" => 1), true))
        Nitro.Core._state(req).session = session
        @test M.CSRFMiddleware_._session_persists(req, "id", "id") === holds
    end
end
end

@testitem "Res._new_response stores what Response's keyword constructor stores (#446, #1049)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
# `Res._new_response` builds every `Res` and `format_response` response through `Response`'s
# positional field constructor, skipping the keyword form's header normalize-and-copy (#446). Until
# #1049 step 5b the contract test pinned that against `HTTP.Response`'s field order; the type is
# Nitro's own now, so the keyword constructor is the oracle: a field that one starts defaulting
# differently (say, `content_length` for a String) fails here.
for body in ("héllo", Vector{UInt8}("bytes"), "")
    h = Nitro.Headers(1)
    push!(h, "Content-Type" => "text/plain")
    ours = Nitro.Core.Res._new_response(201, h, body)
    theirs = Response(201, body; headers = copy(h))
    for f in fieldnames(Response)
        a, b = getfield(ours, f), getfield(theirs, f)
        @test (f, a isa Nitro.Headers ? collect(a) : a) == (f, b isa Nitro.Headers ? collect(b) : b)
    end
    # No trailers: none is allocated for a builder's response.
    @test ours.trailers === nothing
end
@test_throws ArgumentError Nitro.Core.Res._new_response(-1, Nitro.Headers(), "")
@test fieldnames(Response) == (:status, :reason, :headers, :trailers, :body, :content_length,
                               :proto_major, :proto_minor, :close)
@test isconcretetype(Response) && isconcretetype(Request) && isconcretetype(Nitro.Headers)
end

@testitem "HTTP.jl's message types are refused, never converted (#1049 step 5b)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
import Nitro: App, path, urlpatterns

# Nitro's `Request` and `Response` are its own since #1049 step 5b (design decision 7). A handler
# typed on HTTP.jl's request would never be called with one, so registration refuses it, naming
# the replacement; matched by name, so `src/` needs no HTTP.jl to recognise it.
@test Request !== HTTP.Request && Response !== HTTP.Response
for typed in ((req::HTTP.Request, id::Int) -> "x", (req::HTTP.Request{HTTP.EmptyBody}, id::Int) -> "x")
    err = try
        urlpatterns(App(), "", path("/t/<int:id>", typed; method = "GET"))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("Nitro.Request", err.msg) && occursin("HTTP.Request", err.msg)
end
# Nitro's own request, or none at all, registers as before.
app = App()
urlpatterns(app, "", path("/ok", (req::Request) -> "ok"; method = "GET"),
                     path("/bare", req -> "bare"; method = "GET"))
@test text(internalrequest(app, Request("GET", "/ok"))) == "ok"
@test text(internalrequest(app, Request("GET", "/bare"))) == "bare"

# A handler that returns HTTP.jl's response is a refusal too, at the serializer: a 500, logged by
# type, never its fields serialized as a JSON body.
urlpatterns(app, "", path("/http", req -> HTTP.Response(200, "from HTTP.jl"); method = "GET"))
logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
r = Base.CoreLogging.with_logger(logger) do
    internalrequest(app, Request("GET", "/http"))
end
@test r.status == 500
@test !occursin("from HTTP.jl", text(r))
@test Nitro.Core.Util._is_http_jl_response(HTTP.Response{String})
@test !Nitro.Core.Util._is_http_jl_response(Response)
end
