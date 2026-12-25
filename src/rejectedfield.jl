# Which field of a struct a refused request got wrong, for the debug record of the refusal (src/utilities/misc.jl).
#
# Asked by `safe_extract` (src/extractors.jl) after a bind has failed, and only while debug logging is on: it
# reads the input a second time. It reuses `describe_fields` for what a source requires, and the extractor's own
# bind for whether one value converts, so it does not restate a rule.
#
# An answer is a path and a reason, `items[2].name is missing`. It is written to the log, so it holds nothing the
# client sent: field names come from the struct, a list position is a number counted from 1, and a dictionary's
# key is `[*]`. When no single field explains the refusal the answer is `nothing`.
module RejectedField

import JSON
using ..Constants: json_field_cap
using ..Describe: describe_fields
using ..Errors: is_unrecoverable
using ..Reflection: bind_value, list_eltype, reaches_keyword, non_null, repeated_values, RepeatedFields,
    binds_by_keyword, _built_by_fields, _SU
using ..Types: LazyRequest
using ..Util: parseparam
using ..Util.BodyParsers: _parse_json_bounded, _body_view
using ..Extractors: getjson
import ..Extractors: rejected_json, rejected_fragment, rejected_text, json_bind

function rejected_json(@nospecialize(T), request::LazyRequest)
    value = _parse_json_bounded(_body_view(request.request.body); max_fields = json_field_cap(request.request),
                                dicttype = Dict{String, Any})
    return _walk(T, value, "", :json, false)
end

function rejected_fragment(@nospecialize(T), request::LazyRequest, name::String)
    body = getjson(request.request)
    body isa AbstractDict || return nothing
    haskey(body, name) || return "$name is missing"
    return _walk(T, body[name], name, :json_fragment, false)
end

# A query string or a form: one level of fields, each with a text value or a list of them.
function rejected_text(@nospecialize(T), source::AbstractDict, kind::Symbol)
    for field in describe_fields(T, kind)
        if !haskey(source, field.name)
            field.required && return "$(field.name) is missing"
            continue
        end
        E = source isa RepeatedFields ? list_eltype(field.type) : nothing
        if E === nothing
            _fails(() -> bind_value(field.type, source[field.name])) && return _mismatch(field.name, field.type)
        else
            for (i, value) in enumerate(repeated_values(source.pairs, field.name, source.source))
                _fails(() -> parseparam(E, value)) && return _mismatch("$(field.name)[$i]", E)
            end
        end
    end
    return nothing
end

# The first field under `value` that a `T` does not take. `nested` is `describe_fields`' own: whether JSON.jl
# builds this struct, which then has no `@kwdef` defaults.
function _walk(@nospecialize(T), @nospecialize(value), path::String, source::Symbol, nested::Bool)
    U = value === nothing ? T : non_null(T)
    if value isa AbstractVector && U isa DataType && U <: Vector
        inside = nested || (source === :json_fragment && !reaches_keyword(U))
        for (i, element) in enumerate(value)
            found = _walk(eltype(U), element, "$path[$i]", source, inside)
            found === nothing || return found
        end
        return nothing
    elseif value isa AbstractDict && U isa DataType && U <: Dict
        for element in values(value)
            found = _walk(valtype(U), element, "$path[*]", source, nested)
            found === nothing || return found
        end
        return nothing
    elseif value isa AbstractDict && _walks_fields(U, nested)
        for field in describe_fields(U, source; nested)
            at = isempty(path) ? field.name : "$path.$(field.name)"
            if haskey(value, field.name)
                found = _walk(field.type, value[field.name], at, source, nested || field.nested)
                found === nothing || return found
            elseif field.required
                return "$at is missing"
            end
        end
        # Every field is right by itself, so it is the constructor that refuses. Asked only of a struct with
        # nothing nested in it: the others would each bind their whole subtree again.
        any(v -> v isa Union{AbstractDict, AbstractVector}, values(value)) && return nothing
    end
    isempty(path) && return nothing
    return _fails(() -> _bind(T, value, source)) ? _mismatch(path, T) : nothing
end

# Whether the fields of `T` are read under their own names by rules Nitro knows: not when a field tag renames or
# converts one, or the application builds the type itself.
_walks_fields(@nospecialize(T), nested::Bool) =
    T isa DataType && isstructtype(T) && ((!nested && binds_by_keyword(T)) ||
        (isempty(_SU.fieldtags(_SU.DefaultStyle(), T)) && _built_by_fields(T)))

_bind(@nospecialize(T), @nospecialize(value), source::Symbol) =
    source === :json ? json_bind(T, JSON.json(value)) : bind_value(T, value)

_mismatch(path::String, @nospecialize(T)) = "$path does not convert to $T"

function _fails(bind::Function)::Bool
    try
        bind()
        return false
    catch e
        is_unrecoverable(e) && rethrow()
        return true
    end
end

end # module RejectedField
