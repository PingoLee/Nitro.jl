using Test, Nitro, NitroOpenAPI
using Dates, UUIDs
import JSON
import Base.CoreLogging

const SU = JSON.StructUtils
include("sample.jl")

quietly(f) = CoreLogging.with_logger(f, CoreLogging.NullLogger())
doc_of(app; kw...) = NitroOpenAPI.document(app; title = "T", version = "1", kw...)
report_of(app; kw...) = NitroOpenAPI.report(app; kw...)
function one(handler, pattern = "/x"; method = "POST", kw...)
    app = App()
    urlpatterns(app, "", path(pattern, handler; method, kw...))
    return app
end

# ── A validator of the JSON Schema words the package writes, and an error for any other word ──
const WORDS = Set(["type", "properties", "required", "items", "additionalProperties", "anyOf", "allOf", "enum", "format",
                   "pattern", "minLength", "maxLength", "minimum", "maximum", "\$ref", "description",
                   "contentMediaType", "contentSchema", "prefixItems", "minItems", "maxItems"])
is_type(t, v) = t == "null" ? v === nothing : t == "boolean" ? v isa Bool : t == "string" ? v isa AbstractString :
    t == "integer" ? v isa Integer && !(v isa Bool) : t == "number" ? v isa Real && !(v isa Bool) :
    t == "array" ? v isa AbstractVector : t == "object" ? v isa AbstractDict : error("unknown type $t")
function valid(s, v, doc)
    s isa Bool && return s
    issubset(keys(s), WORDS) || error("unknown word in $(collect(keys(s)))")
    haskey(s, "\$ref") && return valid(doc["components"]["schemas"][last(split(s["\$ref"], '/'))], v, doc)
    haskey(s, "type") && !is_type(s["type"], v) && return false
    haskey(s, "anyOf") && !any(x -> valid(x, v, doc), s["anyOf"]) && return false
    haskey(s, "allOf") && !all(x -> valid(x, v, doc), s["allOf"]) && return false
    haskey(s, "enum") && !(v in s["enum"]) && return false
    if v isa AbstractString
        haskey(s, "pattern") && !occursin(Regex(s["pattern"]), v) && return false
        get(s, "minLength", 0) <= length(v) <= get(s, "maxLength", typemax(Int)) || return false
        get(s, "format", "") == "uuid" && tryparse(UUID, v) === nothing && return false
        get(s, "format", "") == "date" && !occursin(r"^\d{4}-\d{2}-\d{2}$", v) && return false
        if haskey(s, "contentSchema")
            inner = try JSON.parse(v) catch; return false end
            return valid(s["contentSchema"], inner, doc)
        end
    elseif v isa Real && !(v isa Bool)
        get(s, "minimum", -Inf) <= v <= get(s, "maximum", Inf) || return false
        get(s, "format", "") == "int64" && !(typemin(Int64) <= v <= typemax(Int64)) && return false
        get(s, "format", "") == "int32" && !(typemin(Int32) <= v <= typemax(Int32)) && return false
    elseif v isa AbstractVector
        get(s, "minItems", 0) <= length(v) <= get(s, "maxItems", typemax(Int)) || return false
        haskey(s, "prefixItems") && !all(((x, y),) -> valid(x, y, doc), zip(s["prefixItems"], v)) && return false
        haskey(s, "items") && !all(x -> valid(s["items"], x, doc), v) && return false
    elseif v isa AbstractDict
        all(k -> haskey(v, k), get(s, "required", [])) || return false
        known = get(s, "properties", Dict())
        for (k, x) in v
            valid(haskey(known, k) ? known[k] : get(s, "additionalProperties", true), x, doc) || return false
        end
    end
    return true
end

@enum Color red green
struct Leaf
    n::Int
end
@kwdef struct Order
    item::String
    count::Int = 1
    note::Union{String, Nothing}
end
@kwdef struct Cart
    first::Order
    rest::Vector{Order} = Order[]
    extra::Union{Order, Nothing} = nothing
end
struct PlainCart
    first::Order
end
struct Tree
    kids::Vector{Tree}
end
# A plain struct is the JSON parser's to build, and so is a `@kwdef` struct in it, unless a fragment walks it.
struct PlainList
    rest::Vector{Order}
end
@kwdef struct Lists
    rest::Vector{Union{Order, Nothing}} = []
    carts::Vector{PlainCart} = []
    by::Dict{String, Vector{Order}} = Dict()
end
SU.@tags struct Renamed
    item_id::Int &(name = "itemId",)
    secret::Union{String, Nothing} &(json = (ignore = true,),)
end
struct Page{T}
    rows::Vector{T}
end
module Other
struct Order
    id::Int
end
end
struct Odd
    t::Tuple{Int, Int}
end

# `Order` has `@kwdef` defaults, which count in a list Nitro walks and not in a set.
struct Sets
    ids::Set{Int}
    orders::Set{Order}
end
const SETS = (Sets, Set{Int}, Set{Union{Int, Nothing}}, Set{Leaf}, Set{Order}, Set{Vector{Int}}, BitSet, Vector{Set{Int}}, Dict{String, Set{Int}}, Union{Set{Int}, Nothing})
const VALUES = Any[nothing, true, 0, 1, 7, -1, 300, 3_000_000_000, 1.5, "", "a", "red", "blue", "5", "ab",
    "2026-01-31", "2026-01-31T10:20:30", "2026-01-31T10:20:30.5", "2026-01-31T10:20:30Z", "10:20:30",
    "0a1b2c3d-0a1b-4c2d-8e3f-0a1b2c3d4e5f", [], [1, 2], [2, 2], [[1, 2], [3]], ["a"], [nothing], [Dict("item" => "x")], [Dict("item" => "x", "count" => 1)], Dict("k" => [1]),
    Dict("ids" => [1, 1], "orders" => [Dict("item" => "x")]), Dict("ids" => [], "orders" => [Dict("item" => "x", "count" => 1)]), Dict(), Dict("n" => 1), Dict("n" => "x"), Dict("a" => 1),
    Dict("item" => "x"), Dict("item" => "x", "count" => 2, "note" => nothing), Dict("item" => "x", "count" => nothing),
    Dict("item" => "x", "count" => 1, "unknown" => 3), Dict("first" => Dict("item" => "x")),
    Dict("first" => Dict("item" => "x", "count" => 1), "rest" => [Dict("item" => "x")]),
    Dict("first" => Dict("item" => "x", "count" => 1), "rest" => [Dict("item" => "x", "count" => 1)]),
    Dict("first" => Dict("item" => "x"), "extra" => Dict("item" => "x")),
    Dict("first" => Dict("item" => "x", "count" => 1), "extra" => Dict("item" => "x", "count" => 1)),
    Dict("rest" => [Dict("item" => "x"), nothing]), Dict("rest" => [Dict("item" => "x")]), Dict("rest" => [Dict("item" => "x", "count" => 1)]),
    Dict("carts" => [Dict("first" => Dict("item" => "x"))]), Dict("carts" => [Dict("first" => Dict("item" => "x", "count" => 1))]),
    Dict("by" => Dict("k" => [Dict("item" => "x")])), Dict("by" => Dict("k" => [Dict("count" => 1)])),
    Dict("kids" => [Dict("kids" => [])]), Dict("kids" => [Dict("kid" => [])]),
    Dict("itemId" => 1), Dict("item_id" => 1), Dict("rows" => [Dict("n" => 1)]), Dict("rows" => [Dict("m" => 1)]),
    Dict("n" => true), Dict("n" => "red"), Dict("n" => nothing), Dict("rows" => [1, "a"]), Dict("a" => "x"),
    Dict("k" => Dict("item" => "x")), Dict("k" => Dict("item" => "x", "count" => 1)), [Dict("item" => "x")], [Dict("item" => "x", "count" => 1)]]

const SCALARS = (String, Bool, Int64, Int32, Int8, UInt8, UInt16, UInt64, Int128, BigInt, Float64, Float32, Char, Date, DateTime, Time, UUID, Color)

# Unions whose members are all bound: `String`, one more type read from a string, and the numbers.
const UNIONS = (Union{Int, String}, Union{Bool, String}, Union{Bool, Int}, Union{Int, Float64}, Union{Bool, Int, Float64, String},
                Union{Int32, String}, Union{UInt8, String}, Union{Date, String}, Union{Int, Date}, Union{Int, Color}, Union{Bool, Int, UUID, String},
                Union{Int, String, Nothing}, Union{Int, String, Missing}, Union{Bool, Date, Nothing})
struct Mixed
    n::Union{Int, String}
end
@kwdef struct KwMixed
    n::Union{Bool, Color, Nothing} = nothing
    rows::Vector{Union{Int, String}} = []
end

# Every value the schema accepts must bind. The other direction holds for the values in `refused`:
# the binders take more than a schema should promise, such as "5" for an `Int`.
@testset "a JSON body: what the schema accepts, Json{$T} binds" for T in (SCALARS..., Any, Vector{Int}, Vector{Union{Int, Nothing}},
        Dict{String, Int}, Dict{String, Any}, Union{Int, Nothing}, Union{Color, Nothing}, Leaf, Order, Cart, PlainCart, PlainList, Lists, Tree, Renamed, Page{Leaf}, Page{Union{Leaf, Nothing}},
        Vector{Order}, Dict{String, Order}, Vector{PlainCart}, Union{Order, Nothing}, @NamedTuple{n::Int}, @NamedTuple{first::Order}, UNIONS...,
        Vector{Union{Int, String}}, Dict{String, Union{Bool, String}}, Mixed, KwMixed, SETS...)
    app = one(@eval (req, x::Json{$T}) -> "ok")
    @test isempty(report_of(app))
    doc = doc_of(app)
    schema = doc["paths"]["/x"]["post"]["requestBody"]["content"]["application/json"]["schema"]
    accepted = refused = 0
    for v in VALUES
        r = internalrequest(app, Request("POST", "/x", ["Content-Type" => "application/json"], JSON.json(v)))
        ok = valid(schema, v, doc)
        ok && r.status != 200 && @error "the schema accepts what the binder refuses" T v
        @test !ok || r.status == 200
        ok ? (accepted += 1) : (refused += r.status == 400)
    end
    @test accepted > 0
    T in (Any, Dict{String, Any}) || @test refused > 0
end

# `Res.json` writes a set as an array and `Json{T}` reads one; its schema was the fields Julia keeps in a `Set` (#1200).
@testset "a set is an array of its elements, in a request as in a response" begin
    schema(T) = (app = one(@eval (_, x::Json{$T}) -> "ok");
        (doc_of(app)["paths"]["/x"]["post"]["requestBody"]["content"]["application/json"]["schema"], report_of(app)))
    integer = Dict("type" => "integer", "format" => "int64")
    for T in (Set{Int}, BitSet, Vector{Int})
        @test schema(T) == (Dict("type" => "array", "items" => integer), String[])
    end
    @test schema(@NamedTuple{ids::Set{Int}})[1]["properties"]["ids"] == Dict("type" => "array", "items" => integer)
    # No `uniqueItems`, which would refuse a body that binds.
    repeated = one((_, x::Json{Set{Int}}) -> string(length(x.payload)))
    r = internalrequest(repeated, Request("POST", "/x", ["Content-Type" => "application/json"], "[1,2,2]"))
    @test r.status == 200 && String(copy(Vector{UInt8}(r.body))) == "2"
    # A whole fragment that is a union, a number or a text is refused, so nothing is promised.
    for T in (Union{Nothing, Leaf}, Union{Nothing, Vector{Int}}, Int, String)
        @test occursin("no schema for the type", only(report_of(one(@eval (_, x::JsonFragment{$T}) -> "ok"))))
    end
    # A collection no body binds is any value, with a line in the report, and not a promise.
    for T in (AbstractSet{Int}, AbstractVector{Int}, AbstractDict{String, Int}, UnitRange{Int}, Vector{Pair{String, Int}},
              Matrix{Int}, Dict{Int, Int})
        described, notes = schema(T)
        @test described == Dict() && occursin("no schema for the type", only(notes))
    end
end

@testset "a union: `anyOf` its members, and only when each one is bound" begin
    schema(T) = (app = one(@eval (_, x::Json{$T}) -> "ok");
        (doc_of(app)["paths"]["/x"]["post"]["requestBody"]["content"]["application/json"]["schema"], report_of(app)))
    kinds(T) = Set(s["type"] for s in schema(T)[1]["anyOf"])
    @test kinds(Union{Int, String}) == Set(["integer", "string"]) && isempty(schema(Union{Int, String})[2])
    @test kinds(Union{Int, String, Nothing}) == Set(["integer", "string", "null"])
    @test length(schema(Union{Bool, Int, Float64, String})[1]["anyOf"]) == 4
    # Each of these refuses a value of one of its members, or is not promised: any value, and a line in the report.
    for T in (Union{Date, DateTime}, Union{Date, UUID}, Union{Char, Color}, Union{Bool, Int32}, Union{Int8, UInt16},
              Union{Int, Leaf}, Union{String, Leaf, Nothing}, Union{Leaf, Order}, Union{Vector{Int}, Vector{String}},
              Union{String, Dict{String, Int}}, Union{Int, Vector{Int}})
        described, notes = schema(T)
        @test described == Dict() && occursin("no schema for the type", only(notes))
    end
    bare = one((_, x::JsonFragment{Union{Int, String}}) -> "ok")
    @test length(report_of(bare)) == 1
end

@testset "a fragment: what the schema accepts, JsonFragment{$T} binds" for T in (Order, Cart, PlainCart, PlainList, Lists, Renamed, Dict{String, Int}, Dict{String, Order},
        Mixed, KwMixed, Dict{String, Union{Int, String}}, Dict{String, Set{Int}}, Sets,
        Vector{Int}, Set{Int}, Vector{Vector{Int}}, Vector{Order}, Vector{PlainCart}, Vector{Union{Order, Nothing}})
    app = one(@eval (req, x::JsonFragment{$T}) -> "ok")
    @test isempty(report_of(app))
    doc = doc_of(app)
    schema = doc["paths"]["/x"]["post"]["requestBody"]["content"]["application/json"]["schema"]
    n = 0
    for v in VALUES
        body = Dict("x" => v)
        r = internalrequest(app, Request("POST", "/x", ["Content-Type" => "application/json"], JSON.json(body)))
        ok = valid(schema, body, doc)
        @test !ok || r.status == 200
        n += ok
    end
    @test n > 0 && !valid(schema, Dict(), doc)
end

percent(text) = join("%" * string(b; base = 16, pad = 2) for b in codeunits(text))
as_text(v) = v isa AbstractString ? v : JSON.json(v)
# The text of a query or a form is read as the schema's type, as a client library does.
as_sent(s, text) = get(s, "type", "") in ("integer", "number", "boolean") ? (try JSON.parse(text) catch; text end) : text
const LISTS = (Vector{Int}, Vector{String}, Vector{Color}, Vector{Date}, Vector{Leaf}, Vector{Vector{Int}}, Union{Vector{Int}, Nothing})

@testset "a list: what the schema accepts, $T binds from a repeated key" for T in LISTS
    Filled, Optional = @NamedTuple{x::T}, @NamedTuple{x::Union{T, Nothing}}
    query, form = one(@eval (_, x::$T) -> "ok"), one(@eval (_, f::Form{$Filled}) -> "ok")
    optional = one(@eval (_, q::Query{$Optional}) -> "ok")
    sent = "application/x-www-form-urlencoded"
    at_query(app) = (doc = doc_of(app); (only(doc["paths"]["/x"]["post"]["parameters"])["schema"], doc))
    at_form(app) = (doc = doc_of(app); (doc["paths"]["/x"]["post"]["requestBody"]["content"][sent]["schema"]["properties"]["x"], doc))
    by_query(app, body) = internalrequest(app, Request("POST", "/x?" * body)).status
    by_form(app, body) = internalrequest(app, Request("POST", "/x", ["Content-Type" => sent], body)).status
    for (app, (schema, doc), send) in ((query, at_query(query), by_query), (form, at_form(form), by_form), (optional, at_query(optional), by_query))
        @test isempty(report_of(app)) && schema["type"] == "array"
        n = 0
        for v in VALUES, texts in ([as_text(v)], [as_text(v), as_text(v)], v isa AbstractVector ? as_text.(v) : ["7", as_text(v)])
            ok = valid(schema, Any[as_sent(schema["items"], t) for t in texts], doc)
            status = send(app, join(("x=" * percent(t) for t in texts), '&'))
            ok && status != 200 && @error "the schema accepts what the binder refuses" T texts
            @test !ok || status == 200
            n += ok
        end
        @test n > 0
    end
end

@testset "a query parameter: what the schema accepts, $T binds" for T in (SCALARS..., Dict{String, Int}, Order, Union{Int, Nothing})
    app = one(@eval (_, x::$T) -> "ok")
    @test isempty(report_of(app))
    doc = doc_of(app)
    parameter = only(doc["paths"]["/x"]["post"]["parameters"])
    @test parameter["required"] && parameter["in"] == "query"
    n = 0
    for text in (as_text(v) for v in VALUES)
        r = internalrequest(app, Request("POST", "/x?x=" * percent(text)))
        s = parameter["schema"]
        ok = valid(s, as_sent(s, text), doc)
        ok && r.status != 200 && @error "the schema accepts what the binder refuses" T text
        @test !ok || r.status == 200
        n += ok
    end
    @test n > 0
end

@testset "form and multipart bodies" begin
    f = @NamedTuple{a::Int, b::Union{String, Nothing}}
    op = doc_of(one(@eval (req, x::Form{$f}) -> "ok"))["paths"]["/x"]["post"]["requestBody"]
    @test op["content"]["application/x-www-form-urlencoded"]["schema"] == Dict("type" => "object", "required" => ["a"],
        "properties" => Dict("a" => Dict("type" => "integer", "format" => "int64"), "b" => Dict("type" => "string")))
    doc = doc_of(one((req, x::Form{Order}, y::Form{Dict{String, String}}) -> "ok"))
    schema = doc["paths"]["/x"]["post"]["requestBody"]["content"]["application/x-www-form-urlencoded"]["schema"]
    @test schema["allOf"][1] == Dict("\$ref" => "#/components/schemas/Order-form")
    file = Dict("contentMediaType" => "application/octet-stream")
    m = @NamedTuple{one::FormFile, many::Vector{FormFile}, tags::Vector{String}, n::Union{Int, Nothing}}
    schema = doc_of(one(@eval (req, x::MultipartForm{$m}) -> "ok"))["paths"]["/x"]["post"]["requestBody"]["content"]["multipart/form-data"]["schema"]
    @test schema["required"] == ["one", "many", "tags"]
    @test schema["properties"]["one"] == file && schema["properties"]["many"] == Dict("type" => "array", "items" => file)
    body = doc_of(one((req, doc::Files{FormFile}) -> "ok"))["paths"]["/x"]["post"]["requestBody"]
    @test body["required"] && body["content"]["multipart/form-data"]["schema"]["properties"]["doc"] == file
    @test !doc_of(one((req, doc::Files{Vector{FormFile}}) -> "ok"))["paths"]["/x"]["post"]["requestBody"]["required"]
    @test haskey(doc_of(one((req, x::Body{String}) -> "ok"))["paths"]["/x"]["post"]["requestBody"]["content"], "text/plain")
end

@testset "a multipart field: what the schema accepts, $T binds" for T in (SCALARS..., Any, Union{Color, Nothing})
    f = @NamedTuple{x::T}
    app = one(@eval (_, x::MultipartForm{$f}) -> "ok")
    doc = doc_of(app)
    schema = doc["paths"]["/x"]["post"]["requestBody"]["content"]["multipart/form-data"]["schema"]["properties"]["x"]
    @test isempty(report_of(app)) && haskey(schema, "type")
    n = 0
    for text in (as_text(v) for v in VALUES)
        ok = valid(schema, as_sent(schema, text), doc)
        parsed = Dict{String, Any}("x" => text)
        binds = try (Nitro.Core.Extractors.multipart_bind("x", T, parsed); true) catch; false end
        ok && !binds && @error "the schema accepts what the binder refuses" T text
        @test !ok || binds
        n += ok
    end
    @test n > 0
    # A list of them is an array of the same schema, and what its items accept, the list binds.
    lists = @NamedTuple{x::Vector{T}}
    app = one(@eval (_, x::MultipartForm{$lists}) -> "ok")
    list = doc_of(app)["paths"]["/x"]["post"]["requestBody"]["content"]["multipart/form-data"]["schema"]["properties"]["x"]
    @test isempty(report_of(app)) && list == Dict("type" => "array", "items" => schema)
    for text in (as_text(v) for v in VALUES)
        valid(schema, as_sent(schema, text), doc) || continue
        @test length(Nitro.Core.Extractors.multipart_bind("x", Vector{T}, Dict{String, Any}("x" => [text, text]))) == 2
    end
end

@testset "paths, methods and parameters" begin
    app = App()
    urlpatterns(app, "",
        path("/a/<int:id>", (_, id::Int) -> "x"; method = "GET"),
        path("/a/<str:key>", (_, key::String; q::Int = 1) -> "x"; method = "DELETE"),
        path("/any", (_) -> "x"; method = "*"),
        path("/ws", (ws::Nitro.WebSocket) -> nothing; method = "WEBSOCKET"),
        path("/q", (_, x::Query{@NamedTuple{a::Int}}, y::Query{Dict{String, Int}}, h::Header{@NamedTuple{accept::String, token::String}}, theme::Cookie{Int}, a::Int) -> "x"))
    doc = doc_of(app)
    # One path to OpenAPI: two names for one segment would make the document invalid. No HEAD twin.
    @test Set(keys(doc["paths"])) == Set(["/a/{id}", "/q"]) && Set(keys(doc["paths"]["/a/{id}"])) == Set(["get", "delete"])
    @test [(p["name"], p["in"], get(p, "required", false)) for p in doc["paths"]["/a/{id}"]["delete"]["parameters"]] ==
          [("id", "path", true), ("q", "query", false)]
    @test [(p["name"], p["in"]) for p in doc["paths"]["/q"]["get"]["parameters"]] ==
          [("a", "query"), ("y", "query"), ("token", "header"), ("theme", "cookie")]
    notes = report_of(app)
    @test length(notes) == 3 && any(startswith("* /any: left out"), notes) && any(startswith("WEBSOCKET /ws: left out"), notes)
end

@testset "schemas: names, recursion and what has none" begin
    app = App()
    urlpatterns(app, "",
        path("/1", (_, x::Json{Order}) -> "x"; method = "POST"), path("/2", (_, x::Json{Other.Order}) -> "x"; method = "POST"),
        path("/3", (_, x::Json{Vector{Order}}) -> "x"; method = "POST"), path("/4", (_, x::Json{Page{Leaf}}) -> "x"; method = "POST"),
        path("/5", (_, x::Json{Tree}) -> "x"; method = "POST"), path("/6", (_, x::Json{Odd}) -> "x"; method = "POST"),
        path("/7", (_, x::Json{Union{Int, String}}) -> "x"; method = "POST"), path("/8", (_, x::Json{PlainList}) -> "x"; method = "POST"))
    doc = doc_of(app)
    schemas = doc["components"]["schemas"]
    # Two types of one name are told apart. A `@kwdef` default counts inside a list, and not inside a plain struct.
    @test Set(keys(schemas)) == Set(["Order", "Order-nested", "Other.Order", "Page_Leaf", "Leaf", "Tree", "Odd", "PlainList"])
    body(i) = doc["paths"]["/$i"]["post"]["requestBody"]["content"]["application/json"]["schema"]
    @test body(3)["items"] == body(1) && schemas["Order"]["required"] == ["item"]
    @test schemas["PlainList"]["properties"]["rest"]["items"] == Dict("\$ref" => "#/components/schemas/Order-nested")
    @test schemas["Order-nested"]["required"] == ["item", "count"]
    @test schemas["Tree"]["properties"]["kids"]["items"] == Dict("\$ref" => "#/components/schemas/Tree")
    @test schemas["Odd"]["properties"]["t"] == Dict() && occursin("no schema for the type", only(report_of(app)))
    @test length(doc["paths"]["/7"]["post"]["requestBody"]["content"]["application/json"]["schema"]["anyOf"]) == 2
end

@testset "security and text" begin
    denies = token -> nothing
    own(req) = nothing
    Nitro.describe_guard(::typeof(own)) = "owner of the order"
    app = App()
    urlpatterns(app, "",
        path("/b", (_) -> "x"; middleware = [BearerAuth(denies), GuardMiddleware(role_required("admin"), own)]),
        path("/c", (_) -> "x"; middleware = [CookieAuthMiddleware(denies)]),
        path("/k", (_) -> "x"; middleware = [BearerAuth(denies; header = "X-Api-Key")]))
    doc = doc_of(app; cookie_name = "auth")
    @test doc["components"]["securitySchemes"] == Dict("bearer" => Dict("type" => "http", "scheme" => "bearer"),
        "cookie" => Dict("type" => "apiKey", "in" => "cookie", "name" => "auth"))
    @test doc["paths"]["/b"]["get"]["security"] == [Dict("bearer" => [])]
    @test doc["paths"]["/b"]["get"]["description"] == "Requires: role is admin; owner of the order."
    @test doc["paths"]["/c"]["get"]["security"] == [Dict("cookie" => [])] && isempty(report_of(app; cookie_name = "auth"))
    # A token in another header is not HTTP bearer authentication.
    @test !haskey(doc["paths"]["/k"]["get"], "security") && occursin("X-Api-Key", doc["paths"]["/k"]["get"]["description"])
    @test !haskey(doc_of(app)["paths"]["/c"]["get"], "security") && occursin("cookie_name", only(report_of(app)))
    op = NitroOpenAPI.document(Sample.build(); Sample.OPTIONS...)["paths"]["/api/products/{id}"]["get"]
    @test op["summary"] == "Show one product." && op["description"] == "Discontinued products are included."
end

@testset "responses, and what a handler may read" begin
    app = App()
    urlpatterns(app, "", path("/x", req -> "x"; methods = ["POST", "PUT"], name = "both"))
    r = Dict(200 => Dict(:description => "ok"))
    doc = doc_of(app; responses = Dict("both" => r))
    @test all(m -> doc["paths"]["/x"][m]["responses"] == Dict("default" => Dict("description" => "Not described."),
                                                              "200" => Dict("description" => "ok")), ("post", "put"))
    @test [doc["paths"]["/x"][m]["operationId"] for m in ("post", "put")] == ["both-post", "both-put"]
    @test_throws ArgumentError doc_of(app; responses = Dict("nope" => r))
    @test length(report_of(app)) == 2 && all(contains("may read a body"), report_of(app))
end

@testset "a route declared to read no body" begin
    app = App()
    urlpatterns(app, "",
        path("/orders/<int:id>/cancel", (req, id::Int) -> "x"; method = "POST", name = "cancel"),
        path("/orders/<int:id>/ship", (req, id::Int) -> "x"; method = "POST", name = "ship"),
        path("/orders/<int:id>/hold", (::Request, id::Int) -> "x"; method = "POST"),
        path("/orders", (req, order::Json{Order}) -> "x"; method = "POST", name = "create"))
    # The note stays for a route that says nothing, and an unnamed request argument needs no word.
    @test length(report_of(app)) == 2
    @test occursin("/ship", only(report_of(app; no_body = ["cancel"])))
    @test isempty(report_of(app; no_body = ["cancel", "ship"]))
    @test doc_of(app; no_body = ["cancel", "ship"]) == doc_of(app)
    @test_throws "no route has that name" report_of(app; no_body = ["nope"])
    @test_throws "that route binds a body" report_of(app; no_body = ["create"])
    both = App()
    urlpatterns(both, "", path("/x", req -> "x"; methods = ["POST", "PUT", "PATCH"], name = "all"))
    @test length(report_of(both)) == 3 && isempty(report_of(both; no_body = ["all"]))
end

@testset "the file: stable bytes, one warning, and stale when a route changes" begin
    dir = mktempdir()
    a, b = joinpath(dir, "a.json"), joinpath(dir, "b.json")
    logger = Test.TestLogger()
    CoreLogging.with_logger(() -> Sample.write_to(a), logger)
    @test length(logger.logs) == 1 && any(contains("WEBSOCKET /api/watch"), only(logger.logs).kwargs[:notes])
    quietly(() -> Sample.write_to(b))
    @test read(a) == read(b) && endswith(read(a, String), "}\n")
    # The committed file is what the app gives now. Git may have checked it out with CRLF.
    @test replace(read(joinpath(@__DIR__, "openapi.json"), String), "\r\n" => "\n") == read(a, String)
    changed = Sample.build()
    urlpatterns(changed, "", path("/new", (_) -> "x"))
    quietly(() -> NitroOpenAPI.write(b, changed; Sample.OPTIONS...))
    @test read(a) != read(b)
    @test JSON.parse(read(a, String)) == NitroOpenAPI.document(Sample.build(); Sample.OPTIONS...)
end

include("responses.jl")
include("operations.jl")
include("mismatches.jl")
include("fielddocs.jl")
include("admin_routes.jl")

# The parts of the OpenAPI 3.1 schema this output can break, checked by hand: every operation has
# responses with descriptions, each `{name}` of a path has its parameter, ids are unique, and refs resolve.
@testset "structure" begin
    doc = NitroOpenAPI.document(Sample.build(); Sample.OPTIONS...)
    @test doc["openapi"] == "3.1.0" && issubset(["title", "version"], keys(doc["info"]))
    ids = String[]
    for (template, item) in doc["paths"], (method, op) in item
        @test startswith(template, "/") && method in ("get", "put", "post", "delete", "options", "head", "patch", "trace")
        @test !isempty(op["responses"]) && all(r -> haskey(r, "description"), values(op["responses"]))
        parameters = get(op, "parameters", [])
        @test allunique((p["name"], p["in"]) for p in parameters)
        @test Set(p["name"] for p in parameters if p["in"] == "path") == Set(m[1] for m in eachmatch(r"\{([^}]+)\}", template))
        @test all(p -> haskey(p, "schema") && (p["in"] != "path" || p["required"]), parameters)
        @test all(s -> all(haskey(doc["components"]["securitySchemes"], k) for k in keys(s)), get(op, "security", []))
        haskey(op, "operationId") && push!(ids, op["operationId"])
    end
    @test allunique(ids)
    refs(x) = x isa AbstractDict ? reduce(vcat, (k == "\$ref" ? [v] : refs(v) for (k, v) in x); init = String[]) :
              x isa AbstractVector ? reduce(vcat, map(refs, x); init = String[]) : String[]
    @test !isempty(refs(doc)) && all(r -> haskey(doc["components"]["schemas"], last(split(r, '/'))), refs(doc))
    @test all(contains(r"^[a-zA-Z0-9._-]+$"), keys(doc["components"]["schemas"]))
end
