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
