# A field's docstring as the description of its property (#1141) or its parameter (#1184). Included into `NitroOpenAPI`.
#
# Julia has no public reader for these: they are in the metadata `Base.Docs` keeps for the struct's
# docstring. Anything that does not have the shape Julia 1.13 gives it means "no text", never an error;
# `test/fielddocs.jl` is what notices a change.

function _describe!(schema::Data, @nospecialize(T), field::Symbol)
    text = _field_doc(T, field)
    text === nothing || (schema["description"] = text)
    return schema
end

function _field_doc(@nospecialize(T), field::Symbol)::Union{Nothing, String}
    T isa DataType && !(T <: Union{Tuple, NamedTuple}) || return nothing
    mod, name = parentmodule(T), nameof(T)
    text = try
        meta = Base.Docs.meta(mod; autoinit = false)
        # The entry with no signature is the struct's own; the others are its constructors'.
        get(meta[Base.Docs.Binding(mod, name)].docs[Union{}].data[:fields], field, nothing)
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    text isa AbstractString || return nothing
    text = strip(text)
    return isempty(text) ? nothing : String(text)
end
