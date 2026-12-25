# What the app itself adds to an operation, by route name (#1183): the `operations` keyword, and the
# checks it shares with the other keywords that name routes. Included into `NitroOpenAPI`.

# A keyword that is a dictionary by route name, with its names as strings.
function _by_route_name(keyword::String, given::AbstractDict, names)::Dict{String, Any}
    out = Dict{String, Any}(string(name) => value for (name, value) in given)
    for name in sort!(collect(keys(out)))
        haskey(names, name) || throw(ArgumentError("`$keyword` has \"$name\", and no route has that name"))
        out[name] isa AbstractDict || throw(ArgumentError(
            "`$keyword` must give \"$name\" a dictionary, got a $(typeof(out[name]))"))
    end
    return out
end

# A keyword that is a list of strings. One string alone would be read letter by letter.
_string_list(keyword::String, given) = String[string(x) for x in given]
_string_list(keyword::String, given::AbstractString) =
    throw(ArgumentError("`$keyword` takes a list, so write [\"$given\"]"))

# `added` into `operation`, in place. `added` is the caller's own copy, already in the document's types.
function _add_to_operation!(operation::Data, added::Data)
    parameters = pop!(added, "parameters", nothing)
    _merge!(operation, added)
    own = get(operation, "parameters", nothing)
    if own isa Vector && parameters isa Vector
        foreach(p -> _add_parameter!(own, p), parameters)
    elseif parameters !== nothing
        operation["parameters"] = parameters
    end
    return operation
end

# Two dictionaries are merged key by key, at any depth. Anything else, a list included, replaces what was there.
function _merge!(into::Data, added::Data)
    for (key, value) in added
        own = get(into, key, nothing)
        into[key] = own isa Data && value isa Data ? _merge!(own, value) : value
    end
    return into
end

# OpenAPI identifies a parameter by its place and its name, and a header's name has no case.
_parameter_id(p) = nothing
function _parameter_id(p::Data)
    place, name = get(p, "in", nothing), get(p, "name", nothing)
    place isa String && name isa String || return nothing
    return place, place == "header" ? lowercase(name) : name
end

function _add_parameter!(own::Vector, added)
    id = _parameter_id(added)
    at = id === nothing ? nothing : findfirst(p -> _parameter_id(p) == id, own)
    at === nothing ? push!(own, added) : _merge!(own[at], added)
    return own
end
