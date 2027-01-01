# `load_settings` must run in a `juliac --trim` executable (#1248), and no test here builds one. This file
# holds what that depends on, as inference shows it: which fields have no default, and that no call in the
# loader is dynamic. The executable is bench/juliac/settings.jl.

@testitem "load_settings: which fields are required, as inference answers it (#1248)" tags=[:core] setup=[NitroCommon] begin
using Test, Nitro
using Nitro: SecretString
const S = Nitro.Core.SettingsLoader

@kwdef struct Leaf; x::Int; y::Int = 1; end
@kwdef struct Deep; leaf::Leaf; n::Int = 2; end
@kwdef struct Top
    a::Int = 1
    key::SecretString
    leaf::Leaf = Leaf(x = 3)                  # a default that is itself a struct with a required field
    deep::Deep
    note::Union{Nothing, String} = nothing
    logs::String = string(a, "/logs")
end
@kwdef struct AllDefaults; leaf::Leaf = Leaf(x = 1); n::Int = 1; end
@kwdef struct FromEnv; a::String = ENV["NITRO_TEST_NEVER_SET_1248"]; end
@kwdef struct Checked; lo::Int = 1; hi::Int; Checked(lo, hi) = lo < hi ? new(lo, hi) : error("no"); end
@kwdef struct Param{T}; a::T; b::Int = 1; end
struct ByHand; a::Int; b::Int; end
ByHand(; a, b = a + 1) = ByHand(a, b)
struct Positional; a::Int; end

const WHY = "`Core.Compiler.return_type` no longer tells which fields have no default. `load_settings` asks it " *
            "(`_required` and `_is_buildable` in src/settings.jl), so a required setting would be missed or a " *
            "default ignored. Look for a change in Julia's inference, $VERSION"
answer(::Val{names}) where {names} = names

for (T, want) in (Top => (:key, :deep), Leaf => (:x,), Deep => (:leaf,), AllDefaults => (), FromEnv => (),
                  Checked => (:hi,), Param{Int} => (:a,), ByHand => (:a,))
    got = answer(S._required(T))
    got == want || @error WHY type = T got want
    @test got == want
    # In the code, not at run time: a trimmed executable has no inference to ask.
    folded = only(Base.return_types(S._required, (Type{T},)))
    folded === Val{want} || @error WHY type = T inferred = folded want
    @test folded === Val{want}
    S._is_buildable(T) || @error WHY type = T
    @test S._is_buildable(T)
end
@test !S._is_buildable(Positional)
end

@testitem "load_settings: no dynamic call, as inference shows it (#1248)" tags=[:core] setup=[NitroCommon] begin
using Test, Nitro, Dates
using Nitro: SecretString, Settings
const S = Nitro.Core.SettingsLoader

@kwdef struct L3; x::Int; y::Int = 1; end
@kwdef struct L2; l3::L3; z::Float32 = 1.5f0; end
@kwdef struct L1; l2::L2; b::UInt8 = 0x01; end
@kwdef struct Mail; from::String = "a@example.org"; key::SecretString; end
@kwdef struct Optional                 # enough of them that no call can be split by their types
    a::Union{Nothing, String} = nothing
    b::Union{Nothing, Int} = nothing
    c::Union{Nothing, Float64} = nothing
    d::Union{Nothing, Bool} = nothing
    e::Union{Nothing, SecretString} = nothing
    f::Union{Nothing, Vector{String}} = nothing
end
@kwdef struct Shop
    name::String
    page_size::Int = 50
    ratio::Float64 = 0.5
    open::Bool = true
    tags::Vector{String} = ["a"]
    keys::Dict{String, SecretString} = Dict{String, SecretString}()
    note::Union{Nothing, String} = nothing
    day::Date = Date(2027)
    list::Vector{L3} = L3[]
    map::Dict{String, L3} = Dict{String, L3}()
    title::String = "shop " * name
    mail::Mail
    l1::L1
    optional::Optional = Optional()
end
const AppConfig = Settings{Shop}

# Every method of the loader, of these structs and of this item that `f` reaches, and the calls in them that
# the compiler did not resolve. Code of Base and of TOML is not followed: the verifier is who reads that.
function unresolved_calls(f, types)
    seen, dynamic = Set{Core.MethodInstance}(), String[]
    todo = Any[Base.method_instance(f, types)]
    while !isempty(todo)
        mi = pop!(todo)
        mi isa Core.CodeInstance && (mi = mi.def)
        mi isa Core.MethodInstance && !(mi in seen) && mi.def isa Method && mi.def.module in (S, @__MODULE__) || continue
        push!(seen, mi)
        for (code, _) in Base.code_typed_by_type(mi.specTypes; optimize = true), st in code.code
            call = st isa Expr && st.head === :(=) ? st.args[2] : st
            call isa Expr || continue
            if call.head === :invoke
                push!(todo, call.args[1])
            elseif call.head === :call
                g = call.args[1]
                g isa GlobalRef && (g = getglobal(g.mod, g.name))
                g isa Union{Core.Builtin, Core.IntrinsicFunction} || push!(dynamic, "$(mi.def.name): $call")
            end
        end
    end
    return length(seen), dynamic
end

# The walk sees a dynamic call when there is one.
@noinline opaque(x) = x
outer(r::Base.RefValue{Any}) = opaque(r[] + 1)
@test !isempty(last(unresolved_calls(outer, (Base.RefValue{Any},))))

reached, dynamic = unresolved_calls(S._load, (Type{AppConfig}, Dict{String, Any}, String, String, Vector{Pair{String, String}}))
@test reached > 50
isempty(dynamic) || @error "A call in `load_settings` is dynamic, and a trimmed executable stops there (#1248)" first(dynamic, 5)
@test isempty(dynamic)
for (f, types) in ((S._read_file, (String,)), (S._shown_path, (String,)), (S._asked, (Tuple{Pair{String, String}},)))
    @test isempty(last(unresolved_calls(f, types)))
end
end

@testitem "load_settings: defaults, constructors and refusals (#1248)" tags=[:core] setup=[NitroCommon] begin
using Test, Nitro, Dates
using Nitro: load_settings, Settings

@kwdef struct Paths; root::String = "/srv"; logs::String = root * "/logs"; n::Int = 1; end
@kwdef struct Between; lo::Int = 1; name::String = "r"; hi::Int = 9; Between(lo, name, hi) = lo < hi ? new(lo, name, hi) : error("no"); end
@kwdef struct Menu; label::String; items::Vector{Menu} = Menu[]; end
@kwdef struct Numbers; u::UInt8 = 1; wide::Int128 = 1; day::Date = Date(2027); end
@kwdef struct Kinds; s::String = ""; f::Float64 = 1; r::Rational{Int} = 1//2; b::Bool = true; big::BigInt = 1; end
@kwdef struct SymbolKeys; d::Dict{Symbol, Int} = Dict{Symbol, Int}(); end
@kwdef struct Nothing_ end

toml(text) = (p = joinpath(mktempdir(), "settings.toml"); write(p, text); p)
load(T, text; kw...) = withenv(() -> load_settings(T, toml(text); env = "dev", kw...), "HOST" => nothing, "PORT" => nothing)
message(f) = try f(); "no error" catch e; e isa ArgumentError ? e.msg : rethrow() end

@testset "a default computed from another field follows the file" begin
    for (T, text) in (Paths => "root = \"/a\"\n", Settings{Paths} => "[custom]\nroot = \"/a\"\n")
        c = load(T, text)
        p = c isa Settings ? c.custom : c
        @test (p.root, p.logs, p.n) == ("/a", "/a/logs", 1)
    end
    @test load(Paths, "logs = \"/l\"\n").root == "/srv"
end
@testset "a constructor that checks fields together sees them together" begin
    b = load(Between, "lo = 20\nhi = 30\n")
    @test (b.lo, b.name, b.hi) == (20, "r", 30)
    @test occursin("its constructor threw ErrorException", message(() -> load(Between, "lo = 20\n")))
end
@testset "a struct that holds a list of itself, and one with no field" begin
    m = load(Menu, "label = \"a\"\n[[items]]\nlabel = \"b\"\n[[items.items]]\nlabel = \"c\"\n")
    @test m.items[1].items[1].label == "c"
    @test occursin("`items[1].label` is required", message(() -> load(Menu, "label = \"a\"\n[[items]]\n")))
    @test load(Nothing_, "") === Nothing_()
end
@testset "a number the field cannot hold is named, in another environment's table too" begin
    @test occursin("`u` must be an integer", message(() -> load(Numbers, "u = 300\n")))
    @test occursin("`prod.u` must be an integer", message(() -> load(Numbers, "[prod]\nu = -1\n")))
    @test occursin("`wide` must be an integer", message(() -> load(Numbers, "wide = $(big(2)^200)\n")))
    n = load(Numbers, "u = 255\nwide = 99999999999999999999999\n")
    @test (n.u, n.wide) == (0xff, 99999999999999999999999)
end
@testset "a wrong type is reported once, under the table that has it" begin
    for (field, value) in ("s" => "1", "f" => "\"x\"", "r" => "\"x\"", "b" => "1", "big" => "1.5"), table in ("", "[dev]\n", "[prod]\n")
        text = message(() -> load(Kinds, "$table$field = $value\n"))
        path = isempty(table) ? field : string(table[2:end-2], ".", field)
        @test occursin("1 problem\n  - `$path` must be", text)
    end
    # A file's integer is taken for a float, and for no other kind of number.
    @test occursin("1 problem\n  - `prod.r` must be a number", message(() -> load(Kinds, "[prod]\nr = 1\n")))
end
@testset "a message names a type without its module" begin
    text = message(() -> load(Numbers, "day = \"x\"\n"))
    @test occursin("`day` must be a value of type Date, and the file has a string", text)
    text = message(() -> withenv(() -> load(Numbers, ""; env_names = ("day" => "T_DAY",)), "T_DAY" => "x"))
    @test occursin("does not hold a value of type Date", text)
end
@testset "a `Dict` whose keys are not strings is refused by name" begin
    @test load(SymbolKeys, "").d == Dict{Symbol, Int}()
    text = message(() -> load(SymbolKeys, "[d]\na = 1\n"))
    @test occursin("1 problem", text) && occursin("`d` cannot be filled: a table's keys are strings", text)
    @test occursin("Dict{Symbol, Int64}", text)
end
end
