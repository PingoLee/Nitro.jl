# Struct binding for `Query{T}`, `Form{T}`, `Header{T}`, `Path{T}` and `JsonFragment{T}`
# (`Reflection.struct_builder`), and the rule that no request string ever becomes a `Symbol`.
#
# #306: `struct_builder` began with `Dict(Symbol(k) => v for (k, v) in params)` over the whole
# client map, so every key a client sent -- including keys `T` does not have -- was interned
# before binding ran. Julia never frees an interned `Symbol`: a million unique junk keys grew
# the process by ~47 MB for good, on an unauthenticated route. The binder now walks `T`'s
# fields, and every typed JSON parse of client input uses Nitro's read style, which matches an
# enum by name without interning the string.

@testitem "struct_builder binds by field name (#306)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using JSON
using UUIDs
using Dates
using Nitro
using Nitro: App, Nullable, ValidationError
# HTTP.jl v2 exports its own `Form` (and friends); take the extractors from Nitro explicitly.
using Nitro: Query, Form, Header, JsonFragment
using Nitro.Core.Reflection: struct_builder

@enum Tier bronze = 1 silver = 2 gold = 3

struct Plain
    name::String
    count::Int
end
struct PlainOptional
    name::String
    note::Nullable{String}
end
@kwdef struct Opts
    page::Int = 1
    limit::Nullable{Int} = nothing
    id::Nullable{UUID} = nothing
    since::Nullable{Date} = nothing
    tier::Tier = bronze
end
@kwdef struct Inner
    city::String = "nowhere"
    zip::Int = 0
end
@kwdef struct Outer
    name::String
    inner::Inner = Inner()
    tags::Vector{String} = String[]
end
struct Hdr
    accept::String
end

const UID = "5e0bd8b6-4a3b-4f8b-9a55-6a1f2c3d4e5f"

@testset "unit: fields are looked up by name, unknown keys ignored" begin
    @test struct_builder(Plain, Dict("name" => "a", "count" => "3", "junk" => "z")) == Plain("a", 3)
    @test struct_builder(PlainOptional, Dict("name" => "a")) == PlainOptional("a", nothing)
    @test_throws ValidationError struct_builder(Plain, Dict("name" => "a"))
end

@testset "unit: @kwdef fields bind Nullable, UUID, Date and enums (by name or integer)" begin
    # Each of these was a 400 on the `@kwdef` path before #306: `parse(Union{Nothing,Int}, "5")`
    # has no method, and `isstructtype(UUID)`/`isstructtype(Date)` sent them into a recursive
    # `struct_builder` call on a `String`.
    o = struct_builder(Opts, Dict("limit" => "5", "id" => UID, "since" => "2024-01-02", "tier" => "gold"))
    @test o.page == 1
    @test o.limit == 5
    @test o.id == UUID(UID)
    @test o.since == Date(2024, 1, 2)
    @test o.tier == gold
    @test struct_builder(Opts, Dict("tier" => "2")).tier == silver
    @test struct_builder(Opts, Dict{String,String}()) == Opts()
    @test_throws ArgumentError struct_builder(Opts, Dict("tier" => "platinum"))
end

@testset "unit: a JSON object nests, and nested @kwdef defaults apply" begin
    frag = JSON.parse("""{"name":"n","inner":{"zip":"12"},"tags":["a","b"]}""")
    o = struct_builder(Outer, frag)
    @test o.name == "n"
    @test o.inner == Inner("nowhere", 12)
    @test o.tags == ["a", "b"]
end

@testset "unit: a dictionary target is built directly" begin
    @test struct_builder(Dict{String,Int}, Dict("a" => "1", "b" => "2")) == Dict("a" => 1, "b" => 2)
end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/q", (req, q::Query{Opts}) -> Res.json(q.payload)),
    path("/f", (req, f::Form{Plain}) -> Res.json(f.payload); method = "POST"),
    path("/h", (req, h::Header{Hdr}) -> h.payload.accept),
    path("/frag", (req, outer::JsonFragment{Outer}) -> Res.json(outer.payload); method = "POST"),
)
getreq(t, headers = Pair{String,String}[]) = internalrequest(app, Request("GET", t, headers))
post(t, body, ct) = internalrequest(app, Request("POST", t, ["Content-Type" => ct], body))

@testset "routes: each extractor binds by field" begin
    r = getreq("/q?limit=7&tier=silver&id=$UID&unknown=1")
    @test r.status == 200
    b = JSON.parse(Nitro.text(r))
    @test b["limit"] == 7
    @test b["tier"] == "silver"
    @test b["id"] == UID

    r = post("/f", "name=x&count=4&extra=1", "application/x-www-form-urlencoded")
    @test r.status == 200
    @test JSON.parse(Nitro.text(r)) == Dict("name" => "x", "count" => 4)

    r = getreq("/h", ["Accept" => "text/csv"])
    @test r.status == 200
    @test Nitro.text(r) == "text/csv"

    r = post("/frag", """{"outer":{"name":"n","inner":{"city":"c"}}}""", "application/json")
    @test r.status == 200
    b = JSON.parse(Nitro.text(r))
    @test b["inner"] == Dict("city" => "c", "zip" => 0)

    @test getreq("/q?tier=platinum").status == 400
    @test post("/f", "name=x", "application/x-www-form-urlencoded").status == 400
end
end

@testitem "client strings are never interned (#306)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using JSON
using Nitro
using Nitro: App, Query, Form, Header, Json, JsonFragment
using Random

# `jl_symbol_lookup` is an exported C entry point of libjulia, not public Julia API: it
# answers "is this string already an interned Symbol?" without interning it. There is no
# public way to ask, and it is exactly the question #306 is about. A fresh random hex string
# (no NUL, so `Cstring` is safe) cannot have been interned by anything else.
interned(s::String) = ccall(:jl_symbol_lookup, Ptr{Cvoid}, (Cstring,), s) != C_NULL
# `RandomDevice`, not the default RNG: `@testset` reseeds the default RNG to the same seed on
# entry, so the first `rand` of every testset repeats -- and the positive control below interns
# exactly that string.
fresh() = "nitro306_" * bytes2hex(rand(Random.RandomDevice(), UInt8, 12))

@testset "positive control: the probe sees an interned string" begin
    k = fresh()
    @test !interned(k)
    Symbol(k)
    @test interned(k)
end

@enum Shade light = 1 dark = 2
@kwdef struct QueryTarget
    q::String = ""
    shade::Shade = light
end
struct FormTarget
    name::String
end
struct HeaderTarget
    accept::String
end
@kwdef struct FragTarget
    name::String = ""
end
struct JsonTarget
    shade::Shade
end
@kwdef struct JsonKw
    shade::Shade = light
end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/q", (req, x::Query{QueryTarget}) -> "ok"),
    path("/f", (req, x::Form{FormTarget}) -> "ok"; method = "POST"),
    path("/h", (req, x::Header{HeaderTarget}) -> "ok"),
    path("/frag", (req, fragment::JsonFragment{FragTarget}) -> "ok"; method = "POST"),
    path("/json", (req, x::Json{JsonTarget}) -> "ok"; method = "POST"),
    path("/jsonkw", (req, x::Json{JsonKw}) -> "ok"; method = "POST"),
    path("/scalar/{shade}", (req, shade::Shade) -> "ok"),
    path("/bare", function (req)
        try
            json(req, JsonTarget)
            return "bound"
        catch
            return "refused"
        end
    end; method = "POST"),
)
send(method, t; headers = Pair{String,String}[], body = "") =
    internalrequest(app, Request(method, t, headers, body))
const JSON_CT = ["Content-Type" => "application/json"]

@testset "unknown keys" begin
    k = fresh()
    @test send("GET", "/q?q=a&$k=1").status == 200
    @test !interned(k)

    k = fresh()
    @test send("POST", "/f"; body = "name=a&$k=1",
               headers = ["Content-Type" => "application/x-www-form-urlencoded"]).status == 200
    @test !interned(k)

    k = fresh()
    @test send("GET", "/h"; headers = ["Accept" => "x", uppercase(k) => "1", k * "_b" => "2"]).status == 200
    @test !interned(k)
    @test !interned(uppercase(k))
    @test !interned(k * "_b")

    k = fresh()
    @test send("POST", "/frag"; headers = JSON_CT,
               body = """{"fragment":{"name":"a","$k":1},"$(k)_top":2}""").status == 200
    @test !interned(k)
    @test !interned(k * "_top")

    k = fresh()
    @test send("POST", "/json"; headers = JSON_CT, body = """{"shade":"dark","$k":1}""").status == 200
    @test !interned(k)
end

@testset "enum values" begin
    k = fresh()
    @test send("GET", "/q?shade=$k").status == 400
    @test !interned(k)

    k = fresh()
    @test send("GET", "/scalar/$k").status == 400
    @test !interned(k)

    k = fresh()
    @test send("POST", "/json"; headers = JSON_CT, body = """{"shade":"$k"}""").status == 400
    @test !interned(k)

    k = fresh()
    @test send("POST", "/jsonkw"; headers = JSON_CT, body = """{"shade":"$k"}""").status == 400
    @test !interned(k)

    k = fresh()
    r = send("POST", "/bare"; headers = JSON_CT, body = """{"shade":"$k"}""")
    @test Nitro.text(r) == "refused"
    @test !interned(k)

    # And a valid name still binds on every path.
    @test send("GET", "/q?shade=dark").status == 200
    @test send("GET", "/scalar/dark").status == 200
    @test send("GET", "/scalar/2").status == 200
    @test send("POST", "/json"; headers = JSON_CT, body = """{"shade":"dark"}""").status == 200
    @test send("POST", "/jsonkw"; headers = JSON_CT, body = """{"shade":"dark"}""").status == 200
    @test Nitro.text(send("POST", "/bare"; headers = JSON_CT, body = """{"shade":"dark"}""")) == "bound"
end
end

@testitem "Symbol is refused at registration (#306)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Nullable, Query, Form, Json, Body, Cookie, Session, Context
using Nitro.Core.Types: Extractor
using Nitro.Core.Util.BodyParsers: interns_client_strings, interns_client_strings_cached
using Random

@enum Shade light = 1 dark = 2
struct WithSymbol
    tag::Symbol
end
struct WithSymbolDict
    counts::Dict{Symbol,Int}
end
struct WithEnumDict
    counts::Dict{Shade,Int}
end
struct Safe
    name::String
    shade::Shade
    tags::Vector{String}
    counts::Dict{String,Shade}
end
mutable struct Node
    value::Int
    next::Union{Nothing,Node}
end
# A third-party-style extractor: Nitro does not bind it, so its payload type is not checked.
struct Opaque{T} <: Extractor{T}
    payload::Union{T,Nothing}
end

interned(s::String) = ccall(:jl_symbol_lookup, Ptr{Cvoid}, (Cstring,), s) != C_NULL

@testset "interns_client_strings" begin
    for T in (Symbol, Nullable{Symbol}, Vector{Symbol}, Set{Symbol}, Dict{Symbol,Int},
              Dict{String,Symbol}, Tuple{Int,Symbol}, Tuple{Vararg{Symbol}},
              NamedTuple{(:a,),Tuple{Symbol}}, WithSymbol, WithSymbolDict, WithEnumDict,
              Vector{WithSymbol})
        @test interns_client_strings(T)
        @test interns_client_strings_cached(T)  # the memo `json(req, T)` reads (#498)
    end
    for T in (Any, Int, Float64, String, Shade, Nullable{Shade}, Vector{Shade}, Dict{String,Shade},
              Dict{String,Any}, Tuple{Vararg{Int}}, Safe, Node, Vector)
        @test !interns_client_strings(T)
        @test !interns_client_strings_cached(T)
    end
end

@testset "a Symbol-binding parameter is refused when the route is declared" begin
    refused(route) = (app = App(mod = @__MODULE__);
                      @test_throws ArgumentError urlpatterns(app, "", route))
    refused(path("/p/{x}", (req, x::Symbol) -> "x"))
    refused(path("/q", (req, x::Nullable{Symbol} = nothing) -> "x"))
    refused(path("/b", (req, b::Body{Symbol}) -> "x"; method = "POST"))
    refused(path("/c", (req, c::Cookie{Symbol}) -> "x"))
    refused(path("/qs", (req, q::Query{WithSymbol}) -> "x"))
    refused(path("/j", (req, j::Json{Vector{Symbol}}) -> "x"; method = "POST"))
    refused(path("/f", (req, f::Form{WithSymbolDict}) -> "x"; method = "POST"))
    refused(path("/je", (req, j::Json{WithEnumDict}) -> "x"; method = "POST"))

    app = App(mod = @__MODULE__)
    err = try
        urlpatterns(app, "", path("/p/{x}", (req, x::Symbol) -> "x"))
        nothing
    catch e
        e
    end
    @test occursin("'x'", err.msg)
    @test occursin("@enum", err.msg)
end

@testset "everything that does not bind a Symbol from input still registers" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/ok/{shade}", (req, shade::Shade) -> string(shade)),
        path("/safe", (req, s::Json{Safe}) -> "x"; method = "POST"),
        path("/session", (req, s::Session{WithSymbol}) -> "x"),
        path("/opaque", (req, o::Opaque{WithSymbol}) -> "x"; method = "POST"),
    )
    @test internalrequest(app, Request("GET", "/ok/dark")).status == 200
end

@testset "json(req, T) refuses a Symbol-binding T without interning" begin
    k = "nitro306_" * bytes2hex(rand(Random.RandomDevice(), UInt8, 12))
    req = Request("POST", "/", ["Content-Type" => "application/json"], """{"tag":"$k"}""")
    @test_throws ArgumentError json(req, WithSymbol)
    @test_throws ArgumentError json(req, Dict{Symbol,String})
    @test !interned(k)
end
end

@testitem "non-finite floats are rejected (#327)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Query, Form, Json, JsonFragment, Body, Cookie, MultipartForm, Nullable

# `parse(Float64, s)` accepts "NaN", "nan", "inf" and "-Infinity" and reads "1e999" as Inf; JSON
# has no NaN but reads an oversized number as a BigFloat/BigInt, which converts to Inf. `NaN >
# balance` and `NaN <= balance` are both false, so a "reject if amount > balance" check lets it
# through. Every path a client float takes is covered here.
@kwdef struct Amount
    amount::Float64 = 0.0
end
struct JAmount
    amount::Float64
end
struct J32
    amount::Float32
end
struct JOpt
    amount::Nullable{Float64}
end
struct MAmount
    amount::Float64
end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/conv/<float:amount>", (req, amount::Float64) -> string(amount)),
    path("/scalar", (req, amount::Float64) -> string(amount)),
    path("/query", (req, q::Query{Amount}) -> string(q.payload.amount)),
    path("/form", (req, f::Form{Amount}) -> string(f.payload.amount); method = "POST"),
    path("/json", (req, j::Json{JAmount}) -> string(j.payload.amount); method = "POST"),
    path("/json32", (req, j::Json{J32}) -> string(j.payload.amount); method = "POST"),
    path("/jsonopt", (req, j::Json{JOpt}) -> string(j.payload.amount); method = "POST"),
    path("/jsonkw", (req, j::Json{Amount}) -> string(j.payload.amount); method = "POST"),
    path("/fragment", (req, amount::JsonFragment{Amount}) -> string(amount.payload.amount); method = "POST"),
    path("/body", (req, b::Body{Float64}) -> string(b.payload); method = "POST"),
    path("/cookie", (req, amount::Cookie{Float64}) -> string(amount.value)),
    path("/multipart", (req, m::MultipartForm{MAmount}) -> string(m.payload.amount); method = "POST"),
)
send(r) = internalrequest(app, r)
get_(t; headers = Pair{String,String}[]) = send(Request("GET", t, headers))
post(t, ct, body) = send(Request("POST", t, ["Content-Type" => ct], body))
const JSON_T = "application/json"
const FORM = "application/x-www-form-urlencoded"

@testset "scalar, converter, query and form: $bad" for bad in ("NaN", "nan", "inf", "-Infinity", "1e999")
    @test get_("/conv/$bad").status == 400
    @test get_("/scalar?amount=$bad").status == 400
    @test get_("/query?amount=$bad").status == 400
    @test post("/form", FORM, "amount=$bad").status == 400
    @test post("/body", "text/plain", bad).status == 400
    @test post("/fragment", JSON_T, """{"amount":{"amount":"$bad"}}""").status == 400
    # `Cookie{Float64}` answers a non-finite value like any other it cannot parse: a 400.
    @test get_("/cookie"; headers = ["Cookie" => "amount=$bad"]).status == 400
    # `get_cookie` with a numeric default reads it as absent, as it does an unparsable one.
    req = Request("GET", "/", ["Cookie" => "amount=$bad"])
    @test Nitro.get_cookie(req, "amount", 1.0) === 1.0
end

@testset "typed JSON: an oversized number is not Inf" begin
    for path in ("/json", "/jsonopt", "/jsonkw")
        @test post(path, JSON_T, """{"amount":1e999}""").status == 400
        @test post(path, JSON_T, """{"amount":-1e999}""").status == 400
        @test post(path, JSON_T, """{"amount":$("9"^400)}""").status == 400
    end
    @test post("/json32", JSON_T, """{"amount":1e39}""").status == 400
    # JsonFragment: the untyped parse keeps 1e999 a BigFloat; the field binder must not lower it to Inf.
    @test post("/fragment", JSON_T, """{"amount":{"amount":1e999}}""").status == 400
end

@testset "multipart" begin
    boundary = "----nitro327"
    body(v) = "--$boundary\r\nContent-Disposition: form-data; name=\"amount\"\r\n\r\n$v\r\n--$boundary--\r\n"
    ct = "multipart/form-data; boundary=$boundary"
    @test post("/multipart", ct, body("inf")).status == 400
    @test post("/multipart", ct, body("nan")).status == 400
    @test post("/multipart", ct, body("2.5")).status == 200
end

@testset "finite values still bind everywhere" begin
    @test Nitro.text(get_("/conv/3.14")) == "3.14"
    @test Nitro.text(get_("/scalar?amount=-2.5")) == "-2.5"
    @test Nitro.text(get_("/query?amount=1e10")) == "1.0e10"
    @test Nitro.text(post("/form", FORM, "amount=0.5")) == "0.5"
    @test Nitro.text(post("/json", JSON_T, """{"amount":1.5}""")) == "1.5"
    @test Nitro.text(post("/json32", JSON_T, """{"amount":1.5}""")) == "1.5"
    @test Nitro.text(post("/jsonopt", JSON_T, """{"amount":null}""")) == "nothing"
    @test Nitro.text(post("/jsonkw", JSON_T, "{}")) == "0.0"
    @test Nitro.text(post("/fragment", JSON_T, """{"amount":{"amount":7}}""")) == "7.0"
    @test Nitro.text(post("/body", "text/plain", "4.25")) == "4.25"
    @test Nitro.text(get_("/cookie"; headers = ["Cookie" => "amount=1.25"])) == "1.25"
end
end

@testitem "review follow-ups: float unions, NaN keywords, and the JWT claim segment (#327)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Query, Body, MultipartForm, Nullable

# A union of float types is `<: AbstractFloat` (and `<: Number`), so it landed on the float-only
# parse method -- whose `parse` on a union recurses in Base's `tryparse` until the stack
# overflows: a 500 flagged "program state may be corrupted", on every request.
@test Nitro.parseparam(Union{Float32, Float64}, "1.5") === 1.5f0
@test_throws ValidationError Nitro.parseparam(Union{Float32, Float64}, "nan")

@kwdef struct UnionAmount
    amount::Union{Float32, Float64} = 0.0
end
struct MUnion
    amount::Union{Float32, Float64}
end
app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/scalar", (req, amount::Union{Float32, Float64}) -> string(amount)),
    path("/query", (req, q::Query{UnionAmount}) -> string(q.payload.amount)),
    path("/body", (req, b::Body{Union{Float32, Float64}}) -> string(b.payload); method = "POST"),
    path("/multipart", (req, m::MultipartForm{MUnion}) -> string(m.payload.amount); method = "POST"),
    path("/conv/<float:amount>", (req, amount::Float64) -> string(amount)),
)
send(r) = internalrequest(app, r)
@test send(Request("GET", "/scalar?amount=2.5")).status == 200
@test send(Request("GET", "/scalar?amount=inf")).status == 400
@test send(Request("GET", "/query?amount=2.5")).status == 200
@test send(Request("POST", "/body", ["Content-Type" => "text/plain"], "2.5")).status == 200
boundary = "----nitro327union"
mp = "--$boundary\r\nContent-Disposition: form-data; name=\"amount\"\r\n\r\n2.5\r\n--$boundary--\r\n"
@test send(Request("POST", "/multipart", ["Content-Type" => "multipart/form-data; boundary=$boundary"], mp)).status == 200
# The `<float:>` route always matches, so a non-finite value is exactly a 400.
@test send(Request("GET", "/conv/nan")).status == 400

# `json(req, T)` refuses every truthy `allownan`, and a caller `style`.
struct Reading
    value::Float64
end
req = Request("POST", "/", ["Content-Type" => "application/json"], """{"value":NaN}""")
@test_throws ArgumentError json(req, Reading; allownan = true)
@test_throws ArgumentError json(req, Reading; allownan = 1)
@test_throws ArgumentError json(req, Reading; style = Nitro.Core.Util.BodyParsers.NITRO_READ_STYLE)

# A JWT claim segment is size-bounded already; the field cap would turn a valid token with many
# claims into a `ValidationError` where `decode_jwt` promises an `AuthError`. Not capped.
claims = "{" * join(("\"c$i\":$i" for i in 1:1500), ",") * "}"
segment = Nitro.Crypto.base64url_encode(Vector{UInt8}(claims))
@test length(Nitro.Auth._jwt_segment_json(segment)) == 1500
end

@testitem "review follow-ups: NamedTuple targets and the cached type walk (#306)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Query, Form
using Nitro.Core.Util.BodyParsers: interns_client_strings, interns_client_strings_cached,
                                   INTERNS_CLIENT_STRINGS

memoized_for(T) = haskey((@atomic :acquire INTERNS_CLIENT_STRINGS.snapshot).known, T)

# StructTypes built a NamedTuple target; the field-driven binder's positional `T(args...)` has
# no method for one, so `Query{@NamedTuple{...}}` answered 400 until this.
const NT = @NamedTuple{a::Int, b::String}
app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/q", (req, q::Query{NT}) -> string(q.payload)),
    path("/f", (req, f::Form{NT}) -> string(f.payload); method = "POST"),
)
r = internalrequest(app, Request("GET", "/q?a=1&b=x"))
@test r.status == 200
@test Nitro.text(r) == string((a = 1, b = "x"))
r = internalrequest(app, Request("POST", "/f", ["Content-Type" => "application/x-www-form-urlencoded"], "a=2&b=y"))
@test r.status == 200
@test Nitro.text(r) == string((a = 2, b = "y"))

# `json(req, T)` walks `T` once, not on every call.
struct Walked
    a::Vector{Dict{String, Int}}
end
@test interns_client_strings_cached(Walked) === false
@test memoized_for(Walked)
@test interns_client_strings_cached(Walked) === false
# A hit reads one atomic snapshot and takes no lock (#498): it used to queue on a process-wide
# `ReentrantLock`, and allocate for the closures around it. Min of 5 runs (#511).
@testset let lookup = allocs(() -> interns_client_strings_cached(Walked))
    @test lookup.bytes == 0
end
# ...and `json(req, T)` is what consults it.
struct ViaJson
    a::Int
end
@test !memoized_for(ViaJson)
@test json(Request("POST", "/", ["Content-Type" => "application/json"], """{"a":1}"""), ViaJson).a == 1
@test memoized_for(ViaJson)

# The walk asks `eltype`, which a type may define as a method of its own: the memo is keyed on the
# world counter, so a method defined after the first answer is seen, as the uncached walk sees it.
struct Bag <: AbstractVector{Int}; end
@test !interns_client_strings_cached(Bag)
Core.eval(@__MODULE__, :(Base.eltype(::Type{Bag}) = Symbol))
@test interns_client_strings(Bag)
@test interns_client_strings_cached(Bag)

# Many tasks missing on fresh types at once, each publishing its own copy of the snapshot. Whether
# a publication is actually lost is up to the scheduler; this pins that every answer is right
# however they interleave.
@testset "concurrent first answers agree with the uncached walk" begin
    types = [Core.eval(@__MODULE__, isodd(i) ?
                 :(struct $(Symbol("Walk", i)); tag::Vector{Symbol}; end; $(Symbol("Walk", i))) :
                 :(struct $(Symbol("Walk", i)); tag::Vector{String}; end; $(Symbol("Walk", i))))
             for i in 1:32]
    expected = interns_client_strings.(types)
    @test count(expected) == 16
    for _ in 1:4
        answers = fetch.([Threads.@spawn(interns_client_strings_cached(T)) for T in types for _ in 1:4])
        @test answers == repeat(expected; inner = 4)
    end
end
end

@testitem "Body{T} binds only raw text; a struct T is refused at registration (#345)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Dates
using UUIDs
using Nitro
using Nitro: App, Nullable, Body, Json
using Nitro.Core.Util.BodyParsers: binds_from_text

# `Body{T}` for a struct went through `parseparam`'s JSON fallback, which reads the body as JSON
# whatever its Content-Type -- a `text/plain` body a cross-site page can send without a CORS
# preflight bound exactly like the app's own JSON client. #327 closed that path for `Json{T}`.
struct Transfer345
    to::String
    amount::Int
end
@enum Tier345 bronze = 1 gold = 2
# An app type opts in by defining `Base.parse`.
struct Cents345
    n::Int
end
Base.parse(::Type{Cents345}, s::String) = Cents345(parse(Int, s))

@testset "binds_from_text" begin
    for T in (Any, String, Char, Regex, Int, Float64, Bool, BigInt, Tier345, Date, DateTime, UUID,
              Cents345, Nullable{Int}, Union{Float32, Float64}, Union{Missing, String})
        @test binds_from_text(T)
    end
    for T in (Transfer345, Vector{Int}, Vector{Any}, Dict{String, Any}, Tuple{Int},
              NamedTuple{(:a,), Tuple{Int}}, Nullable{Transfer345}, Union{Int, Vector{Int}},
              Nothing, Union{Nothing, Missing},
              # Base declares `parse` for these abstract types, but it throws on each of them.
              Integer, Real, AbstractFloat, Signed)
        @test !binds_from_text(T)
    end
end

@testset "a struct or container Body{T} is refused when the route is declared" begin
    refused(route) = (app = App(mod = @__MODULE__);
                      @test_throws ArgumentError urlpatterns(app, "", route))
    refused(path("/t", (req, t::Body{Transfer345}) -> "x"; method = "POST"))
    refused(path("/v", (req, v::Body{Vector{Any}}) -> "x"; method = "POST"))
    refused(path("/d", (req, d::Body{Dict{String, Any}}) -> "x"; method = "POST"))
    refused(path("/n", (req, n::Body{Nullable{Transfer345}}) -> "x"; method = "POST"))

    app = App(mod = @__MODULE__)
    err = try
        urlpatterns(app, "", path("/t", (req, transfer::Body{Transfer345}) -> "x"; method = "POST"))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("'transfer'", err.msg)
    @test occursin("Json{", err.msg)
end

@testset "raw scalars still register and bind from any Content-Type" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/s", (req, b::Body{String}) -> b.payload; method = "POST"),
        path("/a", (req, b::Body{Any}) -> string(b.payload); method = "POST"),
        path("/f", (req, b::Body{Float64}) -> string(b.payload); method = "POST"),
        path("/u", (req, b::Body{Union{Float32, Float64}}) -> string(b.payload); method = "POST"),
        path("/b", (req, b::Body{Bool}) -> string(b.payload); method = "POST"),
        path("/e", (req, b::Body{Tier345}) -> string(b.payload); method = "POST"),
        path("/date", (req, b::Body{Date}) -> string(b.payload); method = "POST"),
        path("/c", (req, b::Body{Cents345}) -> string(b.payload.n); method = "POST"),
        path("/nc", (req, b::Body{Nullable{Cents345}}) -> string(b.payload.n); method = "POST"),
        # The replacement for a struct body: same value, and it demands a JSON Content-Type.
        path("/j", (req, t::Json{Transfer345}) -> t.payload.to; method = "POST"),
    )
    send(route, body; ct = "text/plain") =
        internalrequest(app, Request("POST", route, ["Content-Type" => ct], body))
    @test Nitro.text(send("/s", "hello")) == "hello"
    @test Nitro.text(send("/a", "hello")) == "hello"
    @test Nitro.text(send("/f", "2.5")) == "2.5"
    @test Nitro.text(send("/u", "2.5")) == "2.5"
    @test Nitro.text(send("/b", "true")) == "true"
    @test Nitro.text(send("/e", "gold")) == "gold"
    @test Nitro.text(send("/date", "2026-09-24")) == "2026-09-24"
    @test Nitro.text(send("/c", "150")) == "150"

    # No JSON fall-through behind an admitted type (#345 review): `parseparam` retried a failed
    # `parse` as JSON, so a type admitted for its own `Base.parse` bound field by field from a JSON
    # body sent as `text/plain` -- skipping whatever that `parse` checks.
    @test send("/c", """{"n":150}""").status == 400
    @test Nitro.text(send("/nc", "7")) == "7"
    @test send("/nc", """{"n":150}""").status == 400
    @test send("/f", "[2.5]").status == 400
    @test send("/f", "Infinity").status == 400

    body = """{"to":"mallory","amount":1000}"""
    @test send("/j", body).status == 415
    @test Nitro.text(send("/j", body; ct = "application/json")) == "mallory"
end
end

@testitem "the generated binder binds exactly what the reflective walk did (#537)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using JSON
using Nitro
using Nitro: App, Nullable, ValidationError
using Nitro: Query, Form, Header, Path, JsonFragment
using Nitro.Core.Reflection: struct_builder, bind_value, kw_construct, kw_constructible, dict_builder

# `struct_builder` as it was before #537, verbatim: the reference every result below must equal.
function reference_builder(::Type{T}, source::AbstractDict) :: T where {T}
    T <: AbstractDict && return dict_builder(T, source)
    if kw_constructible(T)
        kwargs = Pair{Symbol, Any}[]
        for name in fieldnames(T)
            key = String(name)
            haskey(source, key) || continue
            push!(kwargs, name => bind_value(fieldtype(T, name), source[key]))
        end
        return kw_construct(T, kwargs)
    end
    args = Any[]
    for name in fieldnames(T)
        key = String(name)
        ftype = fieldtype(T, name)
        if haskey(source, key)
            push!(args, bind_value(ftype, source[key]))
        elseif Nothing <: ftype
            push!(args, nothing)
        elseif Missing <: ftype
            push!(args, missing)
        else
            throw(ValidationError("Missing required field '$name'"))
        end
    end
    T <: NamedTuple && return T(Tuple(args))
    return T(args...)
end

# Declared defaults (one of them a non-`nothing` default on a `Nullable` field, which a static
# null-fill would get wrong), required fields, fields only a null can fill, and the positional
# shapes.
Base.@kwdef struct KwDefaults
    a::Int = 0
    b::String = "d"
    c::Nullable{Int} = 1
end
Base.@kwdef struct KwRequired
    a::Int
    b::Union{Nothing, String}
    c::Union{Missing, Int}
end
Base.@kwdef struct KwMixed
    a::Int
    b::String = "d"
    c::Nullable{Int} = nothing
end
struct PlainABC
    a::Int
    b::Union{Nothing, String}
    c::Union{Missing, Int}
end
struct PlainRequired
    a::Int
    b::String
    c::Nullable{Int}
end
const NTABC = @NamedTuple{a::Int, b::String, c::Nullable{Int}}
Base.@kwdef struct KwEmpty end
Base.@kwdef struct Leaf
    x::Int = 5
end
Base.@kwdef struct Nested
    a::Int = 0
    leaf::Leaf = Leaf()
end

# A parametric struct, an `Any` field, an inner constructor that validates (`a = -1` is refused
# by it, not by binding), and defaults that read another field (`b` and `c` from a required `a`).
Base.@kwdef struct KwParam{X}
    a::X = zero(X)
    b::Any = "any"
    c::Nullable{Int} = nothing
end
struct PlainValidated
    a::Int
    b::String
    c::Nullable{Int}
    PlainValidated(a, b, c) = a >= 0 ? new(a, b, c) : throw(ArgumentError("a must be >= 0"))
end
Base.@kwdef struct KwDependent
    a::Int
    b::String = string(a)
    c::Int = a + 1
end

const TYPES = (KwDefaults, KwRequired, KwMixed, PlainABC, PlainRequired, NTABC,
               KwParam{Int}, PlainValidated, KwDependent)
const VALUES = Dict("a" => "1", "b" => "s", "c" => "3")
subsets(keys) = [[k for (i, k) in enumerate(keys) if (m >> (i - 1)) & 1 == 1] for m in 0:(2^length(keys) - 1)]
# Every presence pattern, plus an unknown key, plus a value that does not bind.
sources() = vcat([Dict{String, String}(k => VALUES[k] for k in ks) for ks in subsets(["a", "b", "c"])],
                 [Dict("a" => "1", "b" => "s", "c" => "3", "zzz" => "1"), Dict("a" => "x", "b" => "s", "c" => "3"),
                  Dict("a" => "-1", "b" => "s", "c" => "3")])

outcome(f) = try
    (:ok, f())
catch e
    (:err, typeof(e), e isa ValidationError ? e.msg : sprint(showerror, e))
end

@testset "unit: every type, every presence pattern" begin
    for T in TYPES, source in sources()
        @test (T, source, outcome(() -> struct_builder(T, source))) ==
              (T, source, outcome(() -> reference_builder(T, source)))
    end
    @test struct_builder(KwEmpty, Dict("a" => "1")) === reference_builder(KwEmpty, Dict("a" => "1"))
    # A JSON object for a struct field still recurses, defaults applying at every level.
    for source in (Dict{String, Any}("a" => 2, "leaf" => Dict{String, Any}("x" => 9)),
                   Dict{String, Any}("leaf" => Dict{String, Any}()), Dict{String, Any}())
        @test (source, struct_builder(Nested, source)) == (source, reference_builder(Nested, source))
    end
    # A target the generated binders do not take fails as it always did.
    @test outcome(() -> struct_builder(Tuple{Int, String}, Dict("1" => "1"))) ==
          outcome(() -> reference_builder(Tuple{Int, String}, Dict("1" => "1")))
end

# Through each extractor that binds with `struct_builder`, from a real request.
seen = Ref{Any}(nothing)
routename(T) = T === NTABC ? "NTABC" : string(nameof(T))
app = App(mod = @__MODULE__)
for T in TYPES
    n = routename(T)
    @eval urlpatterns(app, "",
        path($("/q/$n"), (req, x::Query{$T}) -> (seen[] = x.payload; "ok")),
        path($("/f/$n"), (req, x::Form{$T}) -> (seen[] = x.payload; "ok"); method = "POST"),
        path($("/h/$n"), (req, x::Header{$T}) -> (seen[] = x.payload; "ok")),
        path($("/j/$n"), (req, frag::JsonFragment{$T}) -> (seen[] = frag.payload; "ok"); method = "POST"),
        path($("/p/$n/{a}/{b}/{c}"), (req, x::Path{$T}) -> (seen[] = x.payload; "ok")))
end
form(source) = join(("$k=$v" for (k, v) in source), "&")
function via(T, kind, source)
    n = routename(T)
    seen[] = nothing
    res = if kind === :query
        internalrequest(app, Request("GET", "/q/$n?" * form(source)))
    elseif kind === :form
        internalrequest(app, Request("POST", "/f/$n", ["Content-Type" => "application/x-www-form-urlencoded"], form(source)))
    elseif kind === :header
        internalrequest(app, Request("GET", "/h/$n", collect(source)))
    elseif kind === :json
        internalrequest(app, Request("POST", "/j/$n", ["Content-Type" => "application/json"],
                                          JSON.json(Dict("frag" => source))))
    else
        internalrequest(app, Request("GET", "/p/$n/$(source["a"])/$(source["b"])/$(source["c"])"))
    end
    return res.status == 200 ? (:ok, seen[]) : (:refused, res.status)
end
expected(T, source) = (o = outcome(() -> reference_builder(T, source)); first(o) === :ok ? o : (:refused, 400))

@testset "routes: Query, Form, Header, JsonFragment and Path bind what the reference does" begin
    for T in TYPES, source in sources(), kind in (:query, :form, :header, :json)
        @test (T, kind, source, via(T, kind, source)) == (T, kind, source, expected(T, source))
    end
    for T in TYPES, source in (VALUES, Dict("a" => "x", "b" => "s", "c" => "3"))
        @test (T, :path, source, via(T, :path, source)) == (T, :path, source, expected(T, source))
    end
end

# The reflective walk paid a `String` per field, a boxed `Pair` per value and a keyword call built
# from a runtime vector. With every field present the generated binder makes a static call:
# under the suite's flags 5 allocations here against the walk's 22. The bound sits between them;
# `reference_builder` is the positive control.
@testset let full = Dict("a" => "1", "b" => "s", "c" => "3"),
             generated = allocs(() -> struct_builder(KwDefaults, full)),
             reflective = allocs(() -> reference_builder(KwDefaults, full))
    @test reflective.count >= 15
    @test generated.count <= 10
end
# The positional binder too, so a plain struct cannot fall back to the walk unnoticed: 3
# allocations against the walk's 8 under the suite's flags.
@testset let full = Dict("a" => "1", "b" => "s", "c" => "3"),
             generated = allocs(() -> struct_builder(PlainRequired, full)),
             reflective = allocs(() -> reference_builder(PlainRequired, full))
    @test reflective.count >= 6
    @test generated.count <= 5
end
end

@testitem "a float parameter parses with no runtime method lookup (#631)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro

# The float method reached the generic fallback through `invoke` with a `UnionAll` signature,
# which is resolved at run time on every call: 19 allocations for `parseparam(Float64, "1.5")`
# against none for `Int`. It now calls the fallback's body by name. The old `invoke` is the
# positive control, so a bound of 0 cannot pass by measuring nothing.
fallback_by_invoke(T, s) = invoke(Nitro.parseparam, Tuple{Type{T}, String} where {T}, T, s)
@test allocs(() -> fallback_by_invoke(Float64, "1.5")).count >= 10
@test allocs(() -> Nitro.parseparam(Float64, "1.5")).count == 0
@test allocs(() -> Nitro.parseparam(Float32, "1.5")).count == 0

# What the float method is for stays exactly as it was: the value, the finite-only rule (#327),
# a float union handed to the union method, and the JSON fall-through for text `parse` refuses.
@test Nitro.parseparam(Float64, "1.5") === 1.5
@test Nitro.parseparam(Float32, "-2.25") === -2.25f0
@test_throws ArgumentError Nitro.parseparam(Float64, "NaN")
@test_throws ArgumentError Nitro.parseparam(Float64, "1e999")
@test Nitro.parseparam(Union{Float32, Float64}, "1.5") === 1.5f0
@test_throws ValidationError Nitro.parseparam(Union{Float32, Float64}, "inf")
@test_throws ArgumentError Nitro.parseparam(Float64, "abc")   # the bounded JSON parse refuses it
end

@testitem "a repeated key fills a list, in the query string and in a form (#1167)" tags=[:core, :security] setup=[NitroCommon] begin
using Test, Dates
using Nitro
using Nitro: parseparam

@enum Tone low high
const NONE = Int[]
const WANTED = [7, 8]
@kwdef struct Filters1167
    ids::Vector{Int} = [9]
    tags::Vector{String} = String[]
    page::Int = 1
    maybe::Nullable{Vector{Int}} = nothing
end
struct Plain1167
    ids::Vector{Int}
    maybe::Nullable{Vector{Tone}}
end
struct Scalars1167
    a::Int
    b::String
end

seen = Ref{Any}(nothing)
keep(x) = (seen[] = x; "ok")
app = App()
urlpatterns(app, "",
    path("/bare",    (req, ids::Vector{Int}) -> keep(ids)),
    path("/default", (req, ids::Vector{Int} = WANTED) -> keep(ids)),
    path("/keyword", (req; ids::Vector{Int} = NONE, page::Int = 1) -> keep((ids, page))),
    path("/null",    (req, ids::Nullable{Vector{Int}} = nothing) -> keep(ids)),
    path("/strings", (req, tags::Vector{String}) -> keep(tags)),
    path("/dates",   (req, d::Vector{Date}) -> keep(d)),
    path("/tones",   (req, t::Vector{Tone}) -> keep(t)),
    path("/nested",  (req, m::Vector{Vector{Int}}) -> keep(m)),
    path("/scalar",  (req, id::Int) -> keep(id)),
    path("/dict",    (req, q::Query{Dict{String, String}}) -> keep(q.payload)),
    path("/raw",     (req) -> keep((getquery(req), payload(req)))),
    path("/path/{ids}", (req, ids::Vector{Int}) -> keep(ids)),
    path("/query",   (req, q::Query{Filters1167}) -> keep(q.payload)),
    path("/plain",   (req, q::Query{Plain1167}) -> keep(q.payload)),
    path("/named",   (req, q::Query{@NamedTuple{ids::Vector{Int}, page::Int}}) -> keep(q.payload)),
    path("/form",    (req, f::Form{Filters1167}) -> keep(f.payload); method = "POST"),
    path("/pform",   (req, f::Form{Plain1167}) -> keep(f.payload); method = "POST"),
    path("/json",    (req, j::Json{Filters1167}) -> keep(j.payload); method = "POST"))
get(target) = (seen[] = nothing; internalrequest(app, Request("GET", target)).status)
post(target, body; type = "application/x-www-form-urlencoded") =
    (seen[] = nothing; internalrequest(app, Request("POST", target, ["Content-Type" => type], body)).status)

@testset "a parameter" begin
    @test get("/bare?ids=3&x=1&ids=1&ids=2") == 200 && seen[] == [3, 1, 2] && seen[] isa Vector{Int}
    @test get("/bare?ids=3") == 200 && seen[] == [3]
    @test get("/bare") == 400 && get("/bare?x=1") == 400
    @test get("/default") == 200 && seen[] == [7, 8]
    @test get("/default?ids=1") == 200 && seen[] == [1]
    @test get("/keyword?ids=1&ids=2&page=4") == 200 && seen[] == ([1, 2], 4)
    @test get("/keyword") == 200 && seen[] == (Int[], 1)
    @test get("/null") == 200 && seen[] === nothing
    @test get("/null?ids=5&ids=6") == 200 && seen[] == [5, 6]
    @test get("/dates?d=2026-01-02&d=2026-01-01") == 200 && seen[] == [Date(2026, 1, 2), Date(2026, 1, 1)]
    @test get("/tones?t=high&t=0") == 200 && seen[] == [high, low]
    # An element is read as a scalar parameter of its type, which for a list is JSON text.
    @test get("/nested?m=[1,2]&m=[]") == 200 && seen[] == [[1, 2], Int[]]
end

@testset "a text is taken as it was sent" begin
    @test get("/strings?tags=[%22a%22]&tags=&tags=x%26y+z&tags=1,2") == 200
    @test seen[] == ["[\"a\"]", "", "x&y z", "1,2"]
end

@testset "one bad value is a 400, wherever it is" begin
    for q in ("ids=1&ids=x", "ids=x&ids=1", "ids=1&ids=&ids=2", "ids", "ids=1.5", "ids=[1,20]", "ids=1,20", "ids[]=1")
        @test get("/bare?$q") == 400
        @test get("/plain?$q") == 400
        @test post("/pform", q) == 400
        q == "ids[]=1" || q == "ids" || @test post("/form", q) == 400
    end
    # The map keeps the last value only, so the ones before it have a check of their own.
    for q in ("tags=%FF&tags=ok", "tags=ok&tags=S3CR3T%FF&tags=ok")
        @test get("/strings?$q") == 400 && get("/query?$q") == 400 && post("/form", q) == 400
        for run in (() -> Nitro.Core.Reflection.repeated_values(Nitro.Types.formpairs(Request("POST", "/", [], q)), "tags", "form field"),)
            err = try run(); nothing catch e; e end
            @test err isa ValidationError && err.msg == "Invalid UTF-8 in form field \"tags\""
        end
    end
end

@testset "Query{T} and Form{T}" begin
    for send in (q -> get("/query?$q"), q -> post("/form", q))
        @test send("ids=3&tags=b&ids=1&tags=a&page=2") == 200
        @test seen[].ids == [3, 1] && seen[].tags == ["b", "a"] && seen[].page == 2 && seen[].maybe === nothing
        @test send("page=2&page=3&maybe=4") == 200                  # a scalar field keeps the last value
        @test seen[].ids == [9] && isempty(seen[].tags) && seen[].page == 3 && seen[].maybe == [4]
        @test send("") == 200 && seen[].ids == [9]
        @test send("ids=1&ids=2&tags=a&page=3&maybe=5&maybe=6") == 200 && seen[].ids == [1, 2] && seen[].maybe == [5, 6]
    end
    for send in (q -> get("/plain?$q"), q -> post("/pform", q))
        @test send("ids=1&ids=2") == 200 && seen[].ids == [1, 2] && seen[].maybe === nothing
        @test send("ids=1&maybe=high&maybe=low") == 200 && seen[].maybe == [high, low]
        @test send("maybe=high") == 400
    end
    @test get("/named?ids=1&ids=2&page=3") == 200 && seen[] == (ids = [1, 2], page = 3)
end

@testset "what does not change" begin
    @test get("/scalar?id=1&id=2") == 200 && seen[] == 2
    @test get("/dict?a=1&a=2") == 200 && seen[] == Dict("a" => "2")
    @test get("/raw?ids=1&ids=2") == 200 && seen[][1] == Dict("ids" => "2") && seen[][2]["ids"] == "2"
    @test get("/path/[1,20]") == 200 && seen[] == [1, 20]
    @test get("/path/1?ids=2") == 400
    @test post("/json", "{\"ids\":[1,2],\"tags\":[\"a\"]}"; type = "application/json") == 200 && seen[].ids == [1, 2]
    capped = internalrequest(app, Request("GET", "/bare?" * join(("ids=$i" for i in 1:1001), '&')))
    @test capped.status == 400
end

@testset "a body with no `=` is an empty form, list or not" begin
    # `getform` returns before it counts or decodes such a body, so its pairs must not be read: the first
    # was a 500, and the last was split into a million pairs, past the field cap.
    for body in ("100%", "a%ZZ&b", "%FF", "abc", repeat("a&", 1_000_000))
        @test post("/form", body) == 200 && seen[].ids == [9] && isempty(seen[].tags)
        @test post("/pform", body) == 400                           # `ids` is required there
    end
    pieces() = post("/form", repeat("a&", 1_000_000))
    @test pieces() == 200 && (@allocated pieces()) < 20_000_000
end

@testset "a struct without a list never reads the pairs" begin
    R = Nitro.Core.Reflection
    @test R.has_list_field(Filters1167) && R.has_list_field(Plain1167)
    @test R.has_list_field(@NamedTuple{ids::Vector{Int}})
    # A `Dict` is a struct with vectors inside, and not a struct of fields here.
    @test !any(R.has_list_field, (Scalars1167, Dict{String, Vector{Int}}, @NamedTuple{a::Int}))
    @test R.list_eltype.((Vector{Int}, Nullable{Vector{Int}}, Union{Vector{Int}, Missing})) == (Int, Int, Int)
    @test all(T -> R.list_eltype(T) === nothing, (Int, Any, Nothing, String, Set{Int}, Dict{String, Int},
                                                 Union{Int, Vector{Int}}, Union{Vector{Int}, Vector{String}}))
end
end

# A default is read once, at registration, so a mutable one was the same object in every request (#1201).
@testitem "a handler that changes a default changes nothing for the next request (#1201)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro

mutable struct Box1201
    n::Int
end
struct Holder1201            # cannot be reassigned, and holds something that can change
    items::Vector{Int}
end
const NO_IDS = Int[]
const TAGS = ["a"]
const GRID = [[1], [2]]
const LOOKUP = Dict("a" => [1])
const BOX = Box1201(1)
const HOLDER = Holder1201([1])
const MAYBE = [1]
@kwdef struct Fresh1201
    ids::Vector{Int} = Int[]
end
struct Optional1201
    ids::Nullable{Vector{Int}}
end

app = App()
urlpatterns(app, "",
    path("/ids",    (req, ids::Vector{Int} = NO_IDS) -> (push!(ids, 0); Res.json(ids))),
    path("/kw",     (req; ids::Vector{Int} = NO_IDS) -> (push!(ids, 0); Res.json(ids))),
    path("/tags",   (req, tags::Vector{String} = TAGS) -> (push!(tags, "x"); Res.json(tags))),
    path("/maybe",  (req, ids::Nullable{Vector{Int}} = MAYBE) -> (push!(ids, 0); Res.json(ids))),
    path("/grid",   (req, grid::Vector{Vector{Int}} = GRID) -> (push!(grid[1], 0); Res.json(grid))),
    path("/dict",   (req, d::Dict{String, Vector{Int}} = LOOKUP) -> (push!(d["a"], 0); Res.json(d))),
    path("/box",    (req, b::Box1201 = BOX) -> Res.json(b.n += 1)),
    path("/holder", (req, h::Holder1201 = HOLDER) -> (push!(h.items, 0); Res.json(h.items))),
    path("/query",  (req, q::Query{Fresh1201}) -> (push!(q.payload.ids, 0); Res.json(q.payload.ids))),
    path("/header", (req, h::Header{Fresh1201}) -> (push!(h.payload.ids, 0); Res.json(h.payload.ids))),
    path("/form",   (req, f::Form{Fresh1201}) -> (push!(f.payload.ids, 0); Res.json(f.payload.ids)); method = "POST"),
    path("/json",   (req, j::Json{Fresh1201}) -> (push!(j.payload.ids, 0); Res.json(j.payload.ids)); method = "POST"),
    path("/part",   (req, f::JsonFragment{Fresh1201}) -> (push!(f.payload.ids, 0); Res.json(f.payload.ids)); method = "POST"),
    path("/multi",  (req, m::MultipartForm{Fresh1201}) -> (push!(m.payload.ids, 0); Res.json(m.payload.ids)); method = "POST"))
body(res) = (res.status == 200 || error("status $(res.status)"); String(copy(Vector{UInt8}(res.body))))
get(target) = body(internalrequest(app, Request("GET", target)))
post(target, type, text) = body(internalrequest(app, Request("POST", target, ["Content-Type" => type], text)))

@testset "a parameter's default" begin
    for (target, answer) in ("/ids" => "[0]", "/kw" => "[0]", "/tags" => "[\"a\",\"x\"]", "/maybe" => "[1,0]",
                             "/grid" => "[[1,0],[2]]", "/dict" => "{\"a\":[1,0]}", "/box" => "2", "/holder" => "[1,0]")
        @test [get(target) for _ in 1:3] == fill(answer, 3)
    end
    @test isempty(NO_IDS) && TAGS == ["a"] && GRID == [[1], [2]] && LOOKUP == Dict("a" => [1]) &&
          BOX.n == 1 && HOLDER.items == [1] && MAYBE == [1]
    @test get("/ids?ids=3&ids=4") == "[3,4,0]" && get("/grid?grid=[7]") == "[[7,0]]"
    @test internalrequest(app, Request("GET", "/ids?ids=x")).status == 400
end

@testset "a struct's field default is evaluated for each request" begin
    boundary = "--b\r\nContent-Disposition: form-data; name=\"other\"\r\n\r\nx\r\n--b--\r\n"
    for send in (() -> get("/query"), () -> get("/header"), () -> post("/form", "application/x-www-form-urlencoded", "x=1"),
                 () -> post("/json", "application/json", "{}"), () -> post("/part", "application/json", "{\"f\":{}}"),
                 () -> post("/multi", "multipart/form-data; boundary=b", boundary))
        @test [send() for _ in 1:3] == fill("[0]", 3)
    end
end

@testset "a default that cannot change is bound as it is" begin
    C = Nitro.Core
    strategy(T, v) = C._query_strategy(Nitro.Types.Param(name = :x, type = T, default = v, hasdefault = true), "x")
    lr = Nitro.Types.LazyRequest(Request("GET", "/"))
    for (T, v) in ((Int, 1), (String, "asc"), (Symbol, :asc), (Nullable{Vector{Int}}, nothing), (BigInt, big(1)),
                   (Tuple{Int, String}, (1, "a")))
        s = strategy(T, v)
        @test !(s isa C.CopiedDefaultStrategy) && s(lr) === v
    end
    s = strategy(String, "asc")
    s(lr)
    @test (@allocated s(lr)) == 0
    @test strategy(Vector{Int}, NO_IDS) isa C.CopiedDefaultStrategy
    @test @inferred(strategy(Vector{Int}, NO_IDS)(lr)) == Int[]
end
end

# A fragment used to take a JSON object only, so one whose type is a list refused every request; and a `Tuple`, whose
# fields are numbered, stopped its route from being declared with a `MethodError`.
@testitem "Json{T} and JsonFragment{T} of a list, a set and a tuple" tags=[:core, :routing] setup=[NitroCommon] begin
using Test
using Nitro: Json, JsonFragment, Query, Form, Header, MultipartForm

@kwdef struct Line
    name::String
    count::Int = 1
end
Base.:(==)(a::Line, b::Line) = a.name == b.name && a.count == b.count
struct PlainLine
    name::String
end
Nitro.validate(x::Vector{Line}) = length(x) < 3

const SEEN = Ref{Any}(nothing)
const JS = ["Content-Type" => "application/json"]
# `invokelatest`: the handler was defined by `@eval` a moment ago.
status(app, body) = (SEEN[] = nothing; Base.invokelatest(internalrequest, app, Request("POST", "/x", JS, body)).status)
function whole(T)
    app = App()
    urlpatterns(app, "", path("/x", @eval((req, x::Json{$T}) -> (SEEN[] = x.payload; "ok")); method = "POST"))
    return app
end
function part(T)
    app = App()
    urlpatterns(app, "", path("/x", @eval((req, x::JsonFragment{$T}) -> (SEEN[] = x.payload; "ok")); method = "POST"))
    return app
end

@testset "$T binds $text, whole and as a fragment" for (T, text, value, refused) in (
        (Vector{Int}, "[1,2]", [1, 2], ("[\"a\"]", "null", "3")),
        (Vector{Int}, "[]", Int[], ("[null]",)),
        (Vector{Line}, """[{"name":"a"},{"name":"b","count":2}]""", [Line("a", 1), Line("b", 2)], ("""[{"count":2}]""", "[1]")),
        (Vector{PlainLine}, """[{"name":"a"}]""", [PlainLine("a")], ("[{}]",)),
        (Vector{Union{Nothing, Line}}, """[null,{"name":"a"}]""", Union{Nothing, Line}[nothing, Line("a", 1)], ("[{}]",)),
        (Set{Int}, "[1,2,2]", Set([1, 2]), ("[\"a\"]", "3")),
        (Matrix{Int}, "[[1,2],[3,4]]", [1 3; 2 4], ("[[1,2],[3]]",)),
        (Tuple{Int, Int}, "[1,2]", (1, 2), ("[1]", "[1,\"a\"]", "null")),
        (NTuple{3, Float64}, "[1.5,2,3]", (1.5, 2.0, 3.0), ("[]",)),
        (Tuple{Int, String}, "[1,\"a\"]", (1, "a"), ("[\"a\",1]",)),
        (Tuple{Line, Int}, """[{"name":"a","count":4},2]""", (Line("a", 4), 2), ("""[{"count":4},2]""",)))
    w, p = whole(T), part(T)
    @test status(w, text) == 200 && SEEN[] isa T && SEEN[] == value
    @test status(p, """{"x":$text,"other":1}""") == 200 && SEEN[] isa T && SEEN[] == value
    for bad in refused
        @test status(w, bad) == 400
        @test status(p, """{"x":$bad}""") == 400
    end
    @test status(p, "{}") == 400
    @test status(p, text) == 400                              # the array itself, with no key
end

@testset "a fragment takes the array and nothing else" begin
    # Nor the text of one, nor an object, whose order nothing promises.
    for T in (Vector{Int}, Set{Int}, Tuple{Int, Int}), bad in ("\"[1,2]\"", """{"a":1,"b":2}""")
        @test status(part(T), """{"x":$bad}""") == 400
    end
    # And a struct still takes an object only.
    for bad in ("[\"a\"]", """"{\\"name\\":\\"a\\"}\"""", "null")
        @test status(part(Line), """{"x":$bad}""") == 400
    end
    @test status(part(Line), """{"x":{"name":"a"}}""") == 200
end

@testset "`Nitro.validate` runs on the list" begin
    lines(n) = "[" * join(("""{"name":"a"}""" for _ in 1:n), ",") * "]"
    @test status(part(Vector{Line}), """{"x":$(lines(2))}""") == 200
    @test status(part(Vector{Line}), """{"x":$(lines(3))}""") == 400
end

@testset "two fragments of one body" begin
    app = App()
    urlpatterns(app, "", path("/x", (req, customer::JsonFragment{Line}, items::JsonFragment{Vector{Line}}) ->
        string(customer.payload.name, length(items.payload)); method = "POST"))
    res = internalrequest(app, Request("POST", "/x", JS, """{"customer":{"name":"c"},"items":[{"name":"a"},{"name":"b"}]}"""))
    @test res.status == 200 && String(copy(Vector{UInt8}(res.body))) == "c2"
end

@testset "$X{Tuple} is refused by name when the route is declared" for X in (Query, Header, Form, MultipartForm)
    err = try
        urlpatterns(App(), "", path("/x", @eval((req, pair::$X{Tuple{Int, Int}}) -> "ok"); method = "POST"))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError && occursin("'pair' of route /x", err.msg) && occursin("no field names", err.msg)
end
end
