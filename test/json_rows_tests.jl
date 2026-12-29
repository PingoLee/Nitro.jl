# An array of two or more dimensions takes nested JSON arrays whose rows all have the same length. The refusal is
# `_SU.makearray` for Nitro's read style (src/utilities/bodyparsers.jl), which names two things JSON.jl and StructUtils
# do not document, so the first item also fails when a release of either goes around it.
@testitem "Nested arrays bind a Matrix only when every row has the same length" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro

struct Grid
    cells::Matrix{Float64}
end
@kwdef struct KwGrid
    cells::Matrix{Int} = zeros(Int, 1, 1)
end
# A type of a fixed size, as StaticArrays declares its own.
struct Two2 <: AbstractMatrix{Int}
    cells::NTuple{4, Int}
end
Base.size(::Two2) = (2, 2)
Base.getindex(m::Two2, i::Int, j::Int) = m.cells[i + 2(j - 1)]
const SU = Nitro.Core.Util.BodyParsers._SU
SU.fixedsizearray(::Type{Two2}) = true
SU.discover_dims(style, ::Type{Two2}, source) = (2, 2)
SU.arrayfromdata(::Type{Two2}, cells::Memory, dims::Tuple) = Two2(Tuple(cells))

seen = Ref{Any}()
app = App()
json_route(target, T) = urlpatterns(app, "", path(target, @eval((req, x::Json{$T}) -> ($seen[] = x.payload; "ok")); method = "POST"))
ask(method, target, body = "") = (seen[] = nothing;
    internalrequest(app, Request(method, target, ["Content-Type" => "application/json"], body)).status)

@testset "Json{$T}" for (i, (T, good, bad)) in enumerate((
        (Matrix{Int}, ["[[1,2],[3,4]]" => [1 3; 2 4], " [ [1 , 2] ,[3,4] ] " => [1 3; 2 4], "[]" => zeros(Int, 0, 0), "[[],[]]" => zeros(Int, 0, 2)],
            ["[[1,2],[3]]", "[[1],[2,3]]", "[[1],[]]", "[[],[1]]", "[[1,2],3]", "[[1,2],{\"a\":1}]", "[1,2]", "{\"a\":[1]}", "5", "[[1,2],[3,4]"]),
        (Array{Int, 3}, ["[[[1,2],[3,4]],[[5,6],[7,8]]]" => reshape(1:8, 2, 2, 2), "[[],[]]" => zeros(Int, 0, 0, 2)],
            ["[[[1,2],[3]],[[4,5],[6,7]]]", "[[[1,2],[3,4]],[[5,6]]]", "[[[1]],[]]", "[[[1,2]],[3]]"]),
        (Matrix{String}, ["[[\"a\",\"b\"]]" => ["a"; "b";;]], ["[[\"a\",\"b\"],[\"c\"]]"]),
        # What is inside a cell has its own length.
        (Matrix{Vector{Int}}, ["[[[1],[2,3]],[[],[4]]]" => [[[1], [2, 3]] [Int[], [4]]]], ["[[[1],[2,3]],[[]]]"]),
        (Vector{Matrix{Int}}, ["[[[1],[2]],[[3,4]]]" => [[1 2], [3; 4;;]]], ["[[[1],[2]],[[3,4],[5]]]"]),
        (Two2, ["[[1,2],[3,4]]" => [1 3; 2 4]], ["[[1,2],[3]]", "[[1,2]]", "[[1,2],[3,4],[5,6]]"]),
        (Vector{Vector{Int}}, ["[[1,2],[3]]" => [[1, 2], [3]], "[[],[1]]" => [Int[], [1]]], ["[[1,2],3]"])))
    json_route("/t$i", T)
    for (text, value) in good
        @test ask("POST", "/t$i", text) == 200
        @test seen[] == value && seen[] isa T
    end
    @test all(text -> ask("POST", "/t$i", text) == 400, bad)
end

@testset "in a struct, a fragment, `json(req, T)`, a query and verified claims" begin
    even, uneven = "[[1,2],[3,4]]", "[[1,2],[3]]"
    json_route("/grid", Grid)
    json_route("/kwgrid", KwGrid)
    urlpatterns(app, "",
        path("/fragment", (req, x::JsonFragment{KwGrid}) -> "ok"; method = "POST"),
        path("/json", req -> (json(req, Matrix{Int}); "ok"); method = "POST"),
        path("/query", (req, m::Matrix{Int}) -> "ok"), path("/fields", (req, q::Query{KwGrid}) -> "ok"))
    for (rows, status) in (even => 200, uneven => 400)
        @test ask("POST", "/grid", "{\"cells\":$rows}") == ask("POST", "/kwgrid", "{\"cells\":$rows}") == status
        @test ask("POST", "/fragment", "{\"x\":{\"cells\":$rows}}") == status
        @test ask("GET", "/query?m=$rows") == ask("GET", "/fields?cells=$rows") == status
    end
    @test ask("POST", "/json", even) == 200 && ask("POST", "/json", uneven) != 200
    bind(rows) = Nitro.Core.Extractors.claims_bind(KwGrid, Dict{String, Any}("cells" => rows))
    @test bind(Any[Any[1, 2], Any[3, 4]]).cells == [1 3; 2 4]
    @test_throws ArgumentError bind(Any[Any[1, 2], Any[3]])
end

@testset "a refusal makes no array, and does not repeat the body" begin
    # Shaped by its first row alone, this body of 5 kB would be an array of 8 MB.
    body = "[[" * join(fill("1", 1000), ",") * "]" * ",[]"^1000 * "]"
    bind() = try Nitro.Core.Extractors.json_bind(Matrix{Int}, body); nothing catch e; e end
    refused = bind()
    @test refused isa ArgumentError && !occursin("1,1", refused.msg)
    @test (@allocated bind()) < 1_000_000
end
end
