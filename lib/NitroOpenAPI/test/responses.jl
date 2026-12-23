# What a route declares it answers (#1141). Included by `runtests.jl`, whose `valid` and types it uses.
using Random

module Written
using Dates, Logging
import JSON
const SU = JSON.StructUtils
@kwdef struct Defaults
    a::Int = 1
    b::Union{String, Nothing} = nothing
    c::Union{Int, Missing}
    any::Any = nothing
end
JSON.@omit_null struct NoNull
    a::Union{Int, Nothing}
    b::Union{Vector{Int}, Missing}
    c::Union{JSON.Null, Int}
    any::Any
    s::String
end
JSON.@omit_empty struct NoEmpty
    a::Union{Int, Nothing}
    s::String
    v::Vector{Int}
    d::Dict{String, Int}
    n::Int
    sym::Symbol
end
SU.@tags struct Tagged
    item_id::Int &(name = "itemId",)
    b::Union{Int, Nothing} &(json = (name = "b_1",), db = (name = "no",))
    secret::String &(ignore = true,)
    hidden::String &(json = (ignore = true,),)
    day::Date &(dateformat = "yyyy/mm/dd",)
    maybe::Union{Date, Nothing} &(dateformat = "dd/mm/yyyy",)
end
struct Empty end
struct Mixed
    t::Tuple{Int, String}
    s::Set{Int}
    m::Matrix{Int}
    pairs::Vector{Pair{String, Int}}
    r::Rational{Int}
    z::Complex{Float64}
    u::Union{Int, String, Nothing}
    ints::Dict{Int, Bool}
    e::Empty
    v::VersionNumber
    x::Regex
    big::BigFloat
    sub::SubString{String}
    level::Logging.LogLevel
    T::DataType
end
mutable struct Node
    value::Int
    next::Union{Node, Nothing}
end
# Written by code of the app: nothing can be said of them.
struct Money
    cents::Int
end
SU.lower(m::Money) = string(m.cents / 100)
struct Wallet
    total::Money
    n::Int
end
struct Gone
    n::Int
end
SU.lower(::JSON.JSONStyle, ::Gone) = JSON.Omit()
struct Walked
    n::Int
end
SU.applyeach(st::JSON.JSONStyle, f, x::Walked) = (f("other", x.n); nothing)
struct Alike
    n::Int
    kids::Vector{Alike}
end
end # module Written
using .Written: Defaults, NoNull, NoEmpty, Tagged, Mixed, Node, Money, Wallet, Gone, Walked, Alike

# A random value of a type, with the values at the edges of each scalar.
const SHORT = 3
make(r, ::Type{Any}, d) = rand(r, Any[nothing, 1, "x", [1], Dict("k" => 1)])
make(r, ::Type{Bool}, d) = rand(r, Bool)
make(r, ::Type{BigInt}, d) = big(rand(r, Int))^2
make(r, ::Type{BigFloat}, d) = big(rand(r)) * 1e3
make(r, T::Type{<:Integer}, d) = rand(r, (typemin(T), typemax(T), zero(T), rand(r, T)))
make(r, T::Type{<:AbstractFloat}, d) = rand(r, (zero(T), T(-0.5), floatmax(T), nextfloat(zero(T)), rand(r, T)))
make(r, ::Type{String}, d) = rand(r, ("", "a", "é\n\"", randstring(r, 5)))
make(r, ::Type{SubString{String}}, d) = SubString("hello", 2, 3)
make(r, ::Type{Symbol}, d) = rand(r, (Symbol(""), :abc))
make(r, ::Type{Char}, d) = rand(r, ('a', '"', 'é', '\n'))
make(r, ::Type{UUID}, d) = UUIDs.uuid4(r)
make(r, ::Type{Date}, d) = Date(2026, 1, 31) + Day(rand(r, -9999:9999))
make(r, ::Type{DateTime}, d) = DateTime(2026) + rand(r, (Millisecond(0), Millisecond(5), Millisecond(120), Millisecond(rand(r, 1:10^9))))
make(r, ::Type{Time}, d) = Time(10, 20, 30) + rand(r, (Nanosecond(0), Nanosecond(1), Microsecond(10), Millisecond(500)))
make(r, ::Type{VersionNumber}, d) = v"1.2.3-a"
make(r, ::Type{Regex}, d) = r"a+"
make(r, ::Type{Written.Logging.LogLevel}, d) = Written.Logging.Info
make(r, ::Type{DataType}, d) = Int
make(r, T::Type{<:Enum}, d) = rand(r, instances(T))
make(r, T::Type{<:Rational}, d) = rand(r, -5:5) // 7
make(r, T::Type{<:Complex}, d) = complex(rand(r), 1.0)
make(r, ::Type{Vector{T}}, d) where {T} = T[make(r, T, d + 1) for _ in 1:(d > SHORT ? 0 : rand(r, 0:3))]
make(r, ::Type{Matrix{T}}, d) where {T} = T[make(r, T, d + 1) for _ in 1:2, _ in 1:3]
make(r, ::Type{Set{T}}, d) where {T} = Set(make(r, Vector{T}, d))
make(r, ::Type{Dict{K, V}}, d) where {K, V} = Dict{K, V}(make(r, K, d) => make(r, V, d + 1) for _ in 1:rand(r, 0:2))
make(r, ::Type{Pair{K, V}}, d) where {K, V} = Pair{K, V}(make(r, K, d), make(r, V, d + 1))
make(r, T::Type{<:Tuple}, d) = Tuple(make(r, F, d + 1) for F in fieldtypes(T))
make(r, T::Type{<:NamedTuple}, d) = T(Tuple(make(r, F, d + 1) for F in fieldtypes(T)))
function make(r, T::Type, d)
    T isa Union && return d > SHORT && Nothing <: T ? nothing : make(r, rand(r, Base.uniontypes(T)), d)
    fieldcount(T) == 0 && return T()
    return T((make(r, F, d + 1) for F in fieldtypes(T))...)
end

answers(T; kw...) = one(_ -> "x"; returns = T, name = "r", kw...)
body_schema(doc, status = "200") = doc["paths"]["/x"]["post"]["responses"][status]["content"]["application/json"]["schema"]
target(s, doc) = haskey(s, "\$ref") ? doc["components"]["schemas"][last(split(s["\$ref"], '/'))] : s

# The main test: every value `Res.json` writes matches the schema of its type.
const WRITTEN = (SCALARS..., BigFloat, Symbol, Any, Union{Int, Nothing}, Union{Int, String, Missing}, Union{Color, Nothing},
    Vector{Int}, Vector{Union{Int, Nothing}}, Matrix{Int}, Set{String}, Dict{String, Order}, Dict{Int, Int}, Dict{Symbol, Any},
    Vector{Pair{String, Int}}, Pair{String, Int}, Tuple{}, Tuple{Int, String}, Tuple{Int, Union{Int, Nothing}}, Rational{Int}, Complex{Float64},
    Leaf, Order, Cart, PlainCart, Tree, Renamed, Page{Leaf}, Page{Union{Leaf, Nothing}}, Union{Leaf, Order}, Vector{Order}, Odd,
    @NamedTuple{n::Int, o::Union{Order, Nothing}}, @NamedTuple{at::Time},
    Defaults, NoNull, NoEmpty, Tagged, Mixed, Node, Written.Empty)
@testset "a response: what Res.json writes for $T, the schema accepts" for T in WRITTEN
    app, rng = answers(T), Xoshiro(1141)
    doc = doc_of(app)
    @test !any(contains("not known"), report_of(app))
    schema = body_schema(doc)
    T === Any || @test !isempty(schema)
    texts = unique!([Nitro.text(Nitro.Res.json(make(rng, T, 0))) for _ in 1:200])
    wrong = filter(text -> !valid(schema, JSON.parse(text), doc), texts)
    isempty(wrong) || @error "written, and refused by the schema" T first(wrong) schema
    @test isempty(wrong)
    # Not by accepting anything: a required field is always there, and one that is not is missing from some value.
    object = target(schema, doc)
    values_ = filter(v -> v isa AbstractDict, JSON.parse.(texts))
    if haskey(object, "properties") && !(T isa Union)
        @test all(v -> issubset(keys(v), keys(object["properties"])), values_)
        for name in keys(object["properties"])
            always = all(v -> haskey(v, name), values_)
            @test always == (name in get(object, "required", []))
            always && @test !valid(schema, delete!(copy(first(values_)), name), doc)
        end
    end
end

@testset "a type written by code of the app is open, and reported" begin
    for T in (Money, Gone, Walked, JSON.JSONText, Real, Vector{Real}, Vector{UInt8})
        app = answers(T)
        @test contains(only(report_of(app)), "is not known")
        @test get(body_schema(doc_of(app)), "items", Dict()) == Dict()
    end
    doc = doc_of(answers(Wallet))
    schema = target(body_schema(doc), doc)
    @test schema["properties"]["total"] == Dict() && schema["required"] == ["n"]
    @test valid(schema, JSON.parse(JSON.json(Wallet(Money(150), 1))), doc)
    # Bytes inside a value are a list of numbers; alone, they are JSON already written.
    @test body_schema(doc_of(answers(@NamedTuple{raw::Vector{UInt8}})))["properties"]["raw"]["type"] == "array"
end

@testset "one schema for both directions when they are equal, and requests keep their names" begin
    function names(routes...)
        app = App()
        urlpatterns(app, "", (path("/$i", h; method = "POST", returns) for (i, (h, returns)) in enumerate(routes))...)
        doc = doc_of(app)
        ref(s) = last(split(s["\$ref"], '/'))
        request(i) = ref(doc["paths"]["/$i"]["post"]["requestBody"]["content"]["application/json"]["schema"])
        response(i) = ref(doc["paths"]["/$i"]["post"]["responses"]["200"]["content"]["application/json"]["schema"])
        return (; schemas = Set(keys(doc["components"]["schemas"])), request, response, doc)
    end
    leaf, order, none = (_, x::Json{Leaf}) -> "x", (_, x::Json{Order}) -> "x", _ -> "x"
    n = names(leaf => Leaf)
    @test n.schemas == Set(["Leaf"]) && n.request(1) == n.response(1) == "Leaf"
    n = names(order => Order)
    @test n.schemas == Set(["Order", "Order-response"]) && n.request(1) == "Order" && n.response(1) == "Order-response"
    @test n.doc["components"]["schemas"]["Order"]["required"] == ["item"]
    @test n.doc["components"]["schemas"]["Order-response"]["required"] == ["item", "count", "note"]
    @test names(none => Order).schemas == Set(["Order"])
    # One that refers to itself, and one that differs only in a struct it holds.
    @test names(((_, x::Json{Alike}) -> "x") => Alike).schemas == Set(["Alike"])
    n = names(((_, x::Json{Page{Order}}) -> "x") => Page{Order})
    @test n.schemas == Set(["Page_Order", "Order-nested", "Page_Order-response", "Order"])
    # A response of another type with the same name takes the long one.
    n = names(order => Other.Order, none => Order)
    @test n.request(1) == "Order" && n.response(1) == "Other.Order" && n.response(2) == "Order-response"
    @test names(none => Other.Order, none => Order).schemas == Set(["Other.Order", "Order"])
end

@testset "statuses, `responses` and `error_body`" begin
    app = answers((200 => Order, 204 => Nothing, 404 => Leaf))
    r = doc_of(app)["paths"]["/x"]["post"]["responses"]
    @test Set(keys(r)) == Set(["200", "204", "404", "default"])
    @test r["204"] == Dict("description" => "No body.") && r["default"] == Dict("description" => "Not described.")
    mine = Dict("description" => "mine")
    doc = doc_of(app; responses = Dict("r" => Dict(200 => mine, 409 => mine)))
    r = doc["paths"]["/x"]["post"]["responses"]
    @test r["200"] == r["409"] == mine && haskey(r["404"], "content")
    @test !haskey(doc["components"]["schemas"], "Order")       # what is replaced leaves nothing behind

    urlpatterns(app, "", path("/y", _ -> "x"))
    doc = doc_of(app; error_body = @NamedTuple{message::String})
    for (route, method) in (("/x", "post"), ("/y", "get"))
        default = doc["paths"][route][method]["responses"]["default"]
        @test default["description"] == "An error."
        @test default["content"]["application/json"]["schema"]["required"] == ["message"]
    end
    @test doc_of(app; error_body = Leaf, responses = Dict("r" => Dict("default" => mine)))["paths"]["/x"]["post"]["responses"]["default"] == mine
    @test contains(only(report_of(app; error_body = Money)), "`error_body`")
end
