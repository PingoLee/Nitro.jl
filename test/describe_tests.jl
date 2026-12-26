# `Nitro.describe(app)` (#1102): the registered routes as data, and no secret in it or in the
# printing of a guard or an auth middleware.
@testitem "Nitro.describe: routes, docs and access rules (#1102)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro, Nitro.Auth

"Show one order."
show_order(req, id::Int) = "x"
undocumented(req) = "x"
undocumented_id(req, id::Int) = "x"

"""
    many(req)

First.
"""
many(req) = "x"
"Second."
many(req, id::Int) = "x"

const SECRET = "S3NT1NEL-a-signing-key-of-32-bytes"
own_guard(req) = nothing
quiet_guard(req) = nothing
Nitro.describe_guard(::typeof(own_guard)) = "owner of the order"
validator = jwt_validator(SECRET)
other(handle) = req -> handle(req)

rules(r) = [(a.kind, a.text) for a in r.access]
at(app, method, pattern) = only(filter(r -> r.method == method && r.pattern == pattern, Nitro.describe(app)))

@testset "public, not exported" begin
    for n in (:describe, :describe_fields, :describe_guard, :RouteInfo, :ParameterInfo, :FieldInfo, :AccessRule)
        @test Base.ispublic(Nitro, n) && !Base.isexported(Nitro, n)
    end
    @test all(isconcretetype(T) || T in (Union{Nothing,String}, Union{Nothing,Int64}) for T in fieldtypes(Nitro.RouteInfo))
end

app = App()
@test isempty(Nitro.describe(app))
group = include_routes("/orders", [
    path("/<int:id>", show_order; method = "GET", name = "order"),
    path("/<int:id>", undocumented_id; method = "DELETE", middleware = [other,
         GuardMiddleware(login_required(), role_required("admin"), permission_required("edit")),
         GuardMiddleware(kid_required(["b", "a"]), own_guard, quiet_guard, claim_required("tier", 3),
                         claim_required("org", (key = SECRET,)))]),
]; middleware = [BearerAuth(validator)])
urlpatterns(app, "/api", group)
urlpatterns(app, "",
    path("/anon", req -> "x"; methods = ["GET", "POST"]),
    path("/cookie", undocumented; middleware = [CookieAuthMiddleware(validator; secret_key = SECRET)]),
    path("/limited", undocumented; middleware = [RateLimiter()]),
    path("/ws", (ws::Nitro.WebSocket) -> nothing; method = "WEBSOCKET"))

@testset "what each route says" begin
    @test [(r.method, r.pattern) for r in Nitro.describe(app)] == [
        ("GET", "/api/orders/{id}"), ("DELETE", "/api/orders/{id}"), ("GET", "/anon"), ("POST", "/anon"),
        ("GET", "/cookie"), ("GET", "/limited"), ("WEBSOCKET", "/ws")]
    r = at(app, "GET", "/api/orders/{id}")
    @test r.name == "order" && r.doc == "Show one order." && r.head
    @test rules(r) == [(:authentication, "bearer token")] && r.other_layers == 0
    r = at(app, "DELETE", "/api/orders/{id}")
    @test r.name === nothing && r.doc === nothing && !r.head
    # The group's rules first, then the route's, in the order they run.
    @test rules(r) == [(:authentication, "bearer token"), (:login, "logged-in user"),
        (:claim, "role is admin"), (:claim, "permissions contains edit"), (:kid, "a, b"),
        (:custom, "owner of the order"), (:custom, "custom guard"), (:claim, "tier is 3"),
        (:claim, "org is a NamedTuple")]
    @test r.other_layers == 1
    @test at(app, "GET", "/anon").doc === nothing
    # A docstring per method: all of them, as written, in the order they were defined.
    @test Nitro.Core.Describe._handler_doc(many) == "many(req)\n\nFirst.\n\nSecond."
    @test rules(at(app, "GET", "/cookie")) == [(:authentication, "auth cookie")]
    # A `LifecycleMiddleware` is a layer too, and not one that is known to restrict access.
    @test at(app, "GET", "/limited").other_layers == 1
    @test !at(app, "WEBSOCKET", "/ws").head
    @test sprint(show, at(app, "GET", "/api/orders/{id}")) ==
          "GET+HEAD /api/orders/{id} (order) <path id::Int64> [authentication: bearer token]"
end

@testset "a route registered again replaces the earlier one, as in the router" begin
    a = App()
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        urlpatterns(a, "", path("/x/<int:id>", (req, id::Int) -> "old"), path("/y", req -> "y"))
        urlpatterns(a, "", path("/x/<str:key>", (req, key::String) -> "new"; name = "new"))
        @test [(r.pattern, r.name) for r in Nitro.describe(a)] == [("/y", nothing), ("/x/{key}", "new")]
        @test text(internalrequest(a, Request("GET", "/x/1"))) == "new"
        # An explicit HEAD is a route of its own; a WEBSOCKET takes the GET leaf.
        urlpatterns(a, "", path("/y", req -> "h"; method = "HEAD"))
        @test !at(a, "GET", "/y").head && at(a, "HEAD", "/y") isa Nitro.RouteInfo
        urlpatterns(a, "", path("/x/<str:key>", (ws::Nitro.WebSocket, key::String) -> nothing; method = "WEBSOCKET"))
        @test [r.method for r in Nitro.describe(a) if startswith(r.pattern, "/x")] == ["WEBSOCKET"]
    end
end

@testset "a caller's list changed after registration changes nothing" begin
    a, layers = App(), Any[BearerAuth(validator)]
    urlpatterns(a, "", path("/x", req -> "x"; middleware = layers))
    empty!(layers)
    @test rules(only(Nitro.describe(a))) == [(:authentication, "bearer token")]
end

@testset "a static mount is not listed" begin
    a, dir = App(), mktempdir()
    write(joinpath(dir, "a.txt"), "a")
    staticfiles(a, dir, "static")
    @test isempty(Nitro.describe(a))
end

@testset "no secret, printed or described" begin
    closes_over = let s = SECRET; (req, reason) -> Res.send(s; status = 401) end
    layers = (BearerAuth(let s = SECRET; t -> t == s ? "a" : nothing end; unauthorized = closes_over),
              BearerAuth(validator), CookieAuthMiddleware(validator; secret_key = SECRET, unauthorized = closes_over),
              login_required(denied = closes_over), claim_required("k", SECRET; denied = closes_over),
              kid_required(["a"]; denied = closes_over), role_required("r"; denied = closes_over),
              GuardMiddleware(login_required(denied = closes_over), let s = SECRET; req -> (s; nothing) end))
    for layer in layers
        @test layer isa Function
        @test occursin(r"^\w+\(…\)$", repr(layer))
        logger = Test.TestLogger()
        Base.CoreLogging.with_logger(() -> @info("layer", layer), logger)
        logged = sprint(io -> show(io, only(logger.logs).kwargs))
        for shown in (repr(layer), string(layer), sprint(show, MIME"text/plain"(), layer), logged,
                      repr([layer]))
            @test !occursin(SECRET, shown)
        end
    end
    # The handler a layer wraps, which is what a route's chain holds.
    for layer in (layers[1:3]..., layers[end])
        @test !occursin(SECRET, repr(layer(identity)))
    end
    @test !occursin(SECRET, repr(Nitro.describe(app)))
    @test !occursin(SECRET, sprint(show, MIME"text/plain"(), Nitro.describe(app)))
end
end

@testitem "Nitro.describe: what a route binds from the request (#1102)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro, Nitro.Auth
using Nitro: Context
using Dates: Dates
import JSON
const SU = JSON.StructUtils

const SECRET = "S3NT1NEL-default"
struct Plain
    a::Int
    b::Union{Int, Nothing}
    c::Union{Int, Missing}
end
@kwdef struct Kw
    a::Int
    b::String = SECRET
    c::Union{Int, Nothing}
    d::Union{Int, Missing}
end
SU.@tags struct Tagged
    a::Int &(name = "a-1",)
    b::Int &(json = (name = "b_1",),)
    c::Union{Int, Nothing} &(ignore = true,)
end
SU.@defaults struct Defaulted
    a::Int
    b::Int = 5
end
@kwdef struct Outer
    kw::Kw
    list::Vector{Kw} = Kw[]
end
struct PlainOuter
    kw::Kw
end
struct Within{T}
    v::T
end
@kwdef struct Upload
    title::String = "x"
    note::Union{String, Nothing} = "y"
    maybe::Union{Int, Missing}
    file::FormFile
end
struct ApiClaims
    org::Int
end
struct Mine{T} <: Nitro.Core.Extractor{T}
    payload::T
end

function info(handler, pattern = "/x"; method = "POST", kw...)
    a = App()
    urlpatterns(a, "", path(pattern, handler; method, kw...))
    return only(Nitro.describe(a))
end
row(p) = (p.name, p.source, p.type, p.required, p.has_default)
rows(args...; kw...) = map(row, info(args...; kw...).parameters)
fields(T, source; kw...) = [(f.name, f.required, f.has_default) for f in Nitro.describe_fields(T, source; kw...)]

# The status of a route whose one parameter has type `P`. The handler is built by `eval`, since Julia
# erases a static parameter from a closure's own signature.
function post_status(P::Type, request)
    a, handler = App(), Core.eval(@__MODULE__, :((req, x::$P) -> "ok"))
    Base.invokelatest() do
        urlpatterns(a, "", path("/x", handler; method = "POST"))
        internalrequest(a, request).status
    end
end
field_value(f) = f.type === FormFile ? nothing : f.type === String ? "s" : 7
function bind_status(::Type{T}, source, nested, sent) where {T}
    body = Dict{String, Any}(f.name => field_value(f) for f in sent)
    js, form = ["Content-Type" => "application/json"], join(("$k=$v" for (k, v) in body), "&")
    multipart = join("--B\r\nContent-Disposition: form-data; name=\"$(f.name)\"$(f.type === FormFile ? "; filename=\"f\"" : "")\r\n\r\n$(field_value(f))\r\n" for f in sent) * "--B--\r\n"
    parameter, request =
        source === :query ? (Query{T}, Request("POST", "/x?" * form)) :
        source === :form ? (Form{T}, Request("POST", "/x", ["Content-Type" => "application/x-www-form-urlencoded"], form)) :
        source === :multipart ? (MultipartForm{T}, Request("POST", "/x", ["Content-Type" => "multipart/form-data; boundary=B"], multipart)) :
        source === :json && nested ? (Json{Within{T}}, Request("POST", "/x", js, JSON.json(Dict("v" => body)))) :
        source === :json ? (Json{T}, Request("POST", "/x", js, JSON.json(body))) :
        nested ? (JsonFragment{@NamedTuple{v::Vector{Within{T}}}}, Request("POST", "/x", js, JSON.json(Dict("x" => Dict("v" => [Dict("v" => body)]))))) :
        (JsonFragment{T}, Request("POST", "/x", js, JSON.json(Dict("x" => body))))
    return post_status(parameter, request)
end

@testset "scalars, from the path and the query" begin
    h(req, id::Int, q::String, n = 5; page::Int = 1, sort::String) = "x"
    @test rows(h, "/x/<int:id>") == [("id", :path, Int, true, false), ("q", :query, String, true, false),
        ("n", :query, Int, false, true), ("page", :query, Int, false, true), ("sort", :query, String, true, false)]
    # The converter's type, for a parameter with none of its own.
    @test rows((req, id) -> "x", "/x/<int:id>") == [("id", :path, Int, true, false)]
end

@testset "extractors" begin
    h(req, q::Query{Kw}, hd::Header{Plain}, theme::Cookie{String}, s::Session{String}, c::Context{Int}) = "x"
    @test rows(h; cookie_names = (theme = "ui-theme",)) == [
        ("a", :query, Int, true, false), ("b", :query, String, false, true),
        ("c", :query, Union{Int, Nothing}, false, false), ("d", :query, Union{Int, Missing}, false, false),
        ("a", :header, Int, true, false), ("b", :header, Union{Int, Nothing}, false, false),
        ("c", :header, Union{Int, Missing}, false, false), ("ui-theme", :cookie, String, false, false)]
    @test rows((req, p::Path{@NamedTuple{id::Int}}) -> "x", "/x/<int:id>") == [("id", :path, Int, true, false)]
    # Which struct and field a parameter came from (#1184): only for an extractor bound field by field.
    from(args...; kw...) = [(p.name, p.struct_type, p.field) for p in info(args...; kw...).parameters]
    @test from(h; cookie_names = (theme = "ui-theme",)) == [
        ("a", Kw, :a), ("b", Kw, :b), ("c", Kw, :c), ("d", Kw, :d), ("a", Plain, :a), ("b", Plain, :b), ("c", Plain, :c),
        ("ui-theme", nothing, nothing)]
    @test from((req, id::Int, n = 5; q::Query{Dict{String, Int}}, b::Json{Kw}) -> "x", "/x/<int:id>") ==
          [("id", nothing, nothing), ("n", nothing, nothing), ("q", nothing, nothing), ("b", nothing, nothing)]
    @test rows((req, q::Query{Dict{String, Int}}) -> "x") == [("q", :query, Dict{String, Int}, false, false)]
    @test rows((req, q::Dict{String, Int}) -> "x") == [("q", :query, Dict{String, Int}, true, false)]
    for (h, source, T, required) in (
            ((req, b::Json{Kw}) -> "x", :json, Kw, true), ((req, b::Json{Vector{Int}}) -> "x", :json, Vector{Int}, true),
            ((req, b::JsonFragment{Kw}) -> "x", :json_fragment, Kw, true), ((req, b::Form{Kw}) -> "x", :form, Kw, true),
            ((req, b::Body{String}) -> "x", :text, String, true), ((req, b::MultipartForm{Upload}) -> "x", :multipart, Upload, true),
            ((req, b::Files{FormFile}) -> "x", :files, FormFile, true),
            ((req, b::Files{Vector{FormFile}}) -> "x", :files, Vector{FormFile}, false))
        r = info(h)
        @test map(row, r.parameters) == [("b", source, T, required, false)] && r.body === :declared
    end
    r = info((req, m::Mine{Int}) -> "x")
    @test map(row, r.parameters) == [("m", :custom, Int, true, false)] && r.body === :unknown
    # The verified token is not client input.
    r = info((req, c::Claims{ApiClaims}) -> "x"; middleware = [BearerAuth(t -> nothing)])
    @test isempty(r.parameters)
    @test [(a.kind, a.text) for a in r.access] ==
          [(:authentication, "bearer token"), (:claims, "verified token claims as $ApiClaims")]
end

@testset "which body a handler can read" begin
    @test info(() -> "x").body === :none
    @test info((_, id::Int) -> "x", "/x/<int:id>").body === :none
    @test info((::Request) -> "x").body === :none
    @test info(req -> "x").body === :unknown
    @test info((; request) -> "x").body === :unknown
    @test info((ws::Nitro.WebSocket) -> nothing; method = "WEBSOCKET").body === :none
    # One of two methods of the arity reads the request, so Nitro cannot say.
    two(_, id::Int) = "x"
    two(req, id::String) = text(req)
    @test info(two, "/x/<id>").body === :unknown
end

@testset "a route that streams its body says so" begin
    r = info((_, b::MultipartForm{Upload}) -> "x"; stream_body = true, max_body_bytes = 5)
    @test r.stream_body && r.body === :declared && map(row, r.parameters) == [("b", :multipart, Upload, true, false)]
    @test sprint(show, r) == "POST /x <multipart b::$Upload> (body up to 5 bytes) (streamed body)"
    @test info(req -> "x"; stream_body = true).stream_body
    @test !info(req -> "x").stream_body
end

@testset "returns: what a route declares it answers (#1141)" begin
    declared(returns; kw...) = info(req -> "x"; returns, kw...).returns
    @test info(req -> "x").returns == Pair{Int, Type}[]
    @test declared(Plain) == [200 => Plain] && declared(201 => Plain) == [201 => Plain]
    @test declared((404 => Kw, 200 => Vector{Plain})) == [200 => Vector{Plain}, 404 => Kw]
    @test declared([204 => Nothing]; method = "DELETE") == [204 => Nothing]
    @test declared(Union{Plain, Nothing}) == [200 => Union{Plain, Nothing}]
    @test isconcretetype(fieldtype(Nitro.RouteDefinition, :returns))
    @test sprint(show, info(req -> "x"; returns = (200 => Int, 204 => Nothing))) == "POST /x -> 200 Int64, 204 Nothing"

    # A group keeps it, for each method.
    a = App()
    urlpatterns(a, "/api", include_routes("/v1", [path("/x", req -> "x"; methods = ["GET", "PUT"], returns = Plain)]))
    @test [r.returns for r in Nitro.describe(a)] == [[200 => Plain], [200 => Plain]]
    # What `describe` hands out is a copy.
    push!(first(Nitro.describe(a)).returns, 500 => Kw)
    @test [r.returns for r in Nitro.describe(a)] == [[200 => Plain], [200 => Plain]]

    refused(returns, text; kw...) = @test_throws text path("/x", req -> "x"; returns, kw...)
    for status in (199, 600, 100, true, "200", 200.0)
        refused(status => Plain, "200 to 599")
    end
    refused((200 => Plain, 200 => Kw), "200 is declared twice")
    refused(200 => "Plain", "must be given a type")
    refused(200, "must be a type")
    refused(Dict(200 => Plain), "must be a type")
    refused((Plain, Kw), "expected a `status => type` pair")
    refused(204 => Plain, "204 has no body")
    refused(304 => Plain, "304 has no body")
    refused(Plain, "WEBSOCKET"; method = "WEBSOCKET")
end

@testset "a bearer layer that reads another header or scheme says so" begin
    text_of(; kw...) = only(info(req -> "x"; middleware = [BearerAuth(t -> nothing; kw...)]).access).text
    @test text_of(header = "authorization", scheme = "bearer") == "bearer token"
    @test text_of(scheme = "Token") == "Token token in the Authorization header"
    @test text_of(header = "X-Api-Key") == "Bearer token in the X-Api-Key header"
end

@testset "a default's value is in nothing that is shown" begin
    h(req, a::String = SECRET; b::String = SECRET) = "x"
    for r in (info(h), info((req, q::Query{Kw}) -> "x"), info((req, q::Json{Kw}) -> "x"))
        @test !occursin(SECRET, repr(r)) && !occursin(SECRET, JSON.json(r.parameters; allownan = true))
    end
    @test sprint(show, info(h)) == "POST /x <query a::String?, query b::String?>"
end

@testset "describe_fields says what the binders do: $T from $source" for (T, source, nested) in (
        (Plain, :query, false), (Kw, :query, false), (Plain, :form, false), (Kw, :form, false), (Tagged, :form, false),
        (Plain, :json, false), (Kw, :json, false), (Tagged, :json, false), (Defaulted, :json, false),
        (Kw, :json, true), (Plain, :json_fragment, false), (Kw, :json_fragment, false),
        (Kw, :json_fragment, true), (Tagged, :json_fragment, true), (Upload, :multipart, false))
    described = Nitro.describe_fields(T, source; nested)
    status(sent) = bind_status(T, source, nested, sent)
    @test status(described) == 200
    @test status(filter(f -> f.required, described)) == 200
    for f in described
        @test status(filter(!=(f), described)) == (f.required ? 400 : 200)
    end
end

@testset "describe_fields: names, defaults and nesting" begin
    @test fields(Tagged, :json) == [("a-1", true, false), ("b_1", true, false)]
    @test [f.field for f in Nitro.describe_fields(Tagged, :json)] == [:a, :b]
    @test fields(Tagged, :query) == [("a", true, false), ("b", true, false), ("c", false, false)]
    @test fields(Tagged, :json_fragment; nested = true) == [("a-1", true, false), ("b", true, false)]
    @test fields(Defaulted, :json) == [("a", true, false), ("b", false, true)]
    @test [f.nested for f in Nitro.describe_fields(Outer, :json)] == [false, false]
    @test [f.nested for f in Nitro.describe_fields(PlainOuter, :json)] == [true]
    @test fields(Kw, :json) == [("a", true, false), ("b", false, true), ("c", false, false), ("d", false, false)]
    @test fields(Kw, :json; nested = true)[2] == ("b", true, false)
    for T in (Int, String, Dict{String, Int}, Vector{Int}, FormFile, Dates.Date, Base.UUID, Any, Tuple{Int})
        @test isempty(Nitro.describe_fields(T, :json))
    end
    @test_throws ArgumentError Nitro.describe_fields(Kw, :cookie)
    # The nested rule against the real binder: the default counts directly and in a list, and not in a plain struct.
    bind(T, body) = post_status(Json{T}, Request("POST", "/x", ["Content-Type" => "application/json"], body))
    @test bind(Outer, """{"kw": {"a": 1}}""") == 200
    @test bind(Outer, """{"kw": {"a": 1}, "list": [{"a": 1}]}""") == 200
    @test bind(PlainOuter, """{"kw": {"a": 1}}""") == 400
    # A fragment is walked by Nitro, plain structs too, except in a list of them.
    fragment(T, value) = post_status(JsonFragment{T}, Request("POST", "/x", ["Content-Type" => "application/json"], """{"x": $value}"""))
    @test fragment(Dict{String, Kw}, """{"k": {"a": 1}}""") == 200
    @test fragment(@NamedTuple{kw::Union{Kw, Nothing}}, """{"kw": {"a": 1}}""") == 200
    @test fragment(PlainOuter, """{"kw": {"a": 1}}""") == 200
    @test fragment(@NamedTuple{list::Vector{Kw}}, """{"list": [{"a": 1}]}""") == 200
    @test fragment(@NamedTuple{list::Vector{PlainOuter}}, """{"list": [{"kw": {"a": 1}}]}""") == 400
end
end
