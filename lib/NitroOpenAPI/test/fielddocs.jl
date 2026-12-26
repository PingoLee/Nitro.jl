# Field docstrings (#1141). Included by `runtests.jl`, after `responses.jl`.
module Documented
using JSON
"A parcel."
JSON.StructUtils.@defaults struct Parcel
    "Grams, packing included."
    weight::Int
    """
    Where it goes.

    One line.
    """
    address::String = "" &(name = "sendTo",)
    plain::Int = 0
    "The parcel it was split from."
    parent::Union{Parcel, Nothing} = nothing
end
"A box of anything."
struct Box{T}
    "What is inside."
    content::T
end
"Which orders to list."
@kwdef struct Filter
    "First day, inclusive."
    since::String
    limit::Int = 20
end
"Who is asking."
struct Tenant
    "Whose data."
    tenant::String
end
"Which item."
struct Key
    "The item's number."
    key::Int
end
struct Twin
    since::String
end
struct Bare
    "Not recorded: the struct has no docstring."
    n::Int
end
end

@testset "a field's docstring is its property's description, in requests and responses" begin
    using .Documented: Parcel, Box, Bare
    app = App()
    urlpatterns(app, "", path("/json", (_, x::Json{Parcel}) -> "x"; method = "POST", returns = Parcel),
        path("/form", (_, x::Form{Parcel}) -> "x"; method = "POST", returns = Box{Int}), path("/bare", _ -> "x"; returns = Bare))
    schemas = doc_of(app)["components"]["schemas"]
    text(schema, name) = get(schemas[schema]["properties"][name], "description", nothing)
    # The first line fails when Julia keeps the text somewhere else.
    @test text("Parcel", "weight") == "Grams, packing included."
    for schema in ("Parcel", "Parcel-response")
        @test text(schema, "weight") == "Grams, packing included."
        @test text(schema, "sendTo") == "Where it goes.\n\nOne line."     # under the name on the wire
        @test text(schema, "plain") === nothing
        @test text(schema, "parent") == "The parcel it was split from."
    end
    @test text("Parcel-form", "address") == "Where it goes.\n\nOne line."
    @test text("Box_Int64", "content") == "What is inside."
    @test text("Bare", "n") === nothing
end

@testset "a field's docstring is its parameter's description" begin
    using .Documented: Filter, Tenant, Key, Twin
    app = App()
    urlpatterns(app, "",
        path("/orders", (_, x::Query{Filter}, page::Int = 1) -> "x"),
        path("/tenant", (_, x::Header{Tenant}) -> "x"),
        path("/items/<int:id>", (_, id::Int) -> "x"),
        path("/items/<int:key>", (_, x::Path{Key}) -> "x"; method = "DELETE"),
        path("/twin", (_, x::Query{Twin}, y::Query{Filter}) -> "x"),
        path("/any", (_, x::Query{Dict{String, String}}) -> "x"))
    parameters(path, method = "get") = Dict(p["name"] => get(p, "description", nothing) for p in doc_of(app)["paths"][path][method]["parameters"])
    @test parameters("/orders") == Dict("since" => "First day, inclusive.", "limit" => nothing, "page" => nothing)
    @test parameters("/tenant") == Dict("tenant" => "Whose data.")
    # The document's one name for the segment, and the text of the struct's field.
    @test parameters("/items/{id}", "delete") == Dict("id" => "The item's number.")
    # Two structs that read one name: the first text there is.
    @test parameters("/twin")["since"] == "First day, inclusive."
    @test parameters("/any") == Dict("x" => nothing)
end

@testset "metadata of another shape is no text, not an error" begin
    @test NitroOpenAPI._field_doc(Documented.Parcel, :nope) === nothing
    @test NitroOpenAPI._field_doc(Int, :n) === nothing
    @test NitroOpenAPI._field_doc(@NamedTuple{n::Int}, :n) === nothing
    meta = Base.Docs.meta(Documented; autoinit = false)
    entry = meta[Base.Docs.Binding(Documented, :Parcel)].docs[Union{}]
    kept = entry.data[:fields]
    try
        for other in (nothing, 1, Dict(:weight => 1), Dict("weight" => "text"))
            entry.data[:fields] = other
            @test NitroOpenAPI._field_doc(Documented.Parcel, :weight) === nothing
        end
        delete!(entry.data, :fields)
        @test NitroOpenAPI._field_doc(Documented.Parcel, :weight) === nothing
    finally
        entry.data[:fields] = kept
    end
    @test NitroOpenAPI._field_doc(Documented.Parcel, :weight) == "Grams, packing included."
end
