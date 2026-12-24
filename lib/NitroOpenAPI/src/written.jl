# What `Res.json` writes (#1141). Included into `NitroOpenAPI`.
#
# A response is described from its type by the rules of `JSON.json`'s writer, which are not those of a
# request: every field is written, a default included, and `nothing` is `null`. The rules below follow
# `json!` and `StructUtils.applyeach` in the order they decide; `test/responses.jl` holds them to it.

const SU = JSON.StructUtils
const STYLE = JSON.JSONWriteStyle()
const NULL = Data("type" => "null")

# Code of the app that decides what is written: a method of JSON.jl's hooks that neither package owns.
_own_method(f, @nospecialize(types)) = !(parentmodule(which(f, types)) in (JSON, SU))
_own_writer(@nospecialize(T)) =
    _own_method(SU.lower, Tuple{typeof(STYLE), T}) || _own_method(SU.lower, Tuple{T}) ||
    _own_method(SU.lower, Tuple{typeof(STYLE), T, @NamedTuple{}}) ||
    _own_method(SU.applyeach, Tuple{typeof(STYLE), typeof(identity), T})

_unknown(b::Build, @nospecialize(T), what::String) =
    (push!(b.notes, "$what: what is written for the type $T is not known, so any value is described"); Data())

# The body of a response whose handler calls `Res.json` with a `T`.
function _body_schema(b::Build, @nospecialize(T), what::String)
    # `Res.json` sends bytes as they are, as JSON already written.
    any(U -> U === Vector{UInt8}, Base.uniontypes(T)) && return _unknown(b, T, what)
    return _written(b, T, what)
end

function _written(b::Build, @nospecialize(T), what::String)::Data
    T === Any && return Data()
    if T isa Union
        # The value's own type decides, so each member is described on its own.
        members = filter(U -> !(U in (Nothing, Missing, JSON.Null)), Base.uniontypes(T))
        schemas = unique!(Any[_written(b, U, what) for U in members])
        any(isempty, schemas) && return Data()
        length(members) == length(Base.uniontypes(T)) || push!(schemas, copy(NULL))
        return length(schemas) == 1 ? only(schemas) : Data("anyOf" => schemas)
    end
    T in (Nothing, Missing, JSON.Null) && return copy(NULL)
    (T isa DataType && (isconcretetype(T) || T <: Type || (T <: Tuple && !Base.isvatuple(T)))) || return _unknown(b, T, what)
    (T in (JSON.Omit, JSON.JSONText) || T <: JSON.LazyValue || _own_writer(T)) && return _unknown(b, T, what)
    T === Time && return Data("type" => "string", "pattern" => raw"^\d{2}:\d{2}:\d{2}(\.\d{1,9})?$")
    scalar = _scalar(T)
    scalar === nothing || return scalar
    T <: Union{AbstractString, JSON.StringLike} && return Data("type" => "string")
    T === BigFloat && return Data("type" => "number")
    T <: Rational && return _written(b, @NamedTuple{num::fieldtype(T, :num), den::fieldtype(T, :den)}, what)
    T <: Complex && return _written(b, @NamedTuple{re::fieldtype(T, :re), im::fieldtype(T, :im)}, what)
    T <: Number && return _unknown(b, T, what)
    if T <: Pair || (T <: AbstractVector && eltype(T) <: Pair) || T <: AbstractDict
        V = T <: Pair ? fieldtype(T, 2) : T <: AbstractDict ? valtype(T) : fieldtype(eltype(T), 2)
        values = _written(b, V, "$what, in a dictionary")
        return Data("type" => "object", "additionalProperties" => isempty(values) ? true : values)
    elseif T <: Tuple
        n = fieldcount(T)
        out = Data("type" => "array", "minItems" => n, "maxItems" => n)
        n == 0 || (out["prefixItems"] = Any[_written(b, F, "$what, in a tuple") for F in fieldtypes(T)])
        return out
    elseif T <: AbstractArray && ndims(T) > 0
        # A matrix is a list of its columns.
        inner = _written(b, eltype(T), "$what, in a list")
        return foldl((items, _) -> Data("type" => "array", "items" => items), 1:ndims(T); init = inner)
    elseif T <: AbstractSet
        return Data("type" => "array", "items" => _written(b, eltype(T), "$what, in a list"))
    elseif SU.dictlike(STYLE, T) || SU.arraylike(STYLE, T)
        return _unknown(b, T, what)
    elseif !SU.structlike(STYLE, T)
        return Data("type" => "string")          # written as `string(x)`
    end
    key = SchemaKey(T, :response, false)
    T <: NamedTuple && return _written_object(b, key)
    return _shared(b, key)
end

function _written_object(b::Build, key::SchemaKey)
    T = key.type
    no_null, no_empty = JSON.omit_null(STYLE, T), JSON.omit_empty(STYLE, T)
    properties, required = Data(), Any[]
    for name in fieldnames(T)
        tags = SU.fieldtags(STYLE, T, name)
        get(tags, :ignore, false) && continue
        F, wire = fieldtype(T, name), string(get(tags, :name, name))
        what = "$T, field `$wire`"
        null = Nothing <: F || Missing <: F
        # A `null` that is left out is an absent field, never `null`.
        (no_null || no_empty) && null && (F = _nonnull(F))
        F === Union{} && continue
        properties[wire] =
            haskey(tags, :dateformat) && _nonnull(F) <: TimeType ?
                _written(b, F <: TimeType ? String : Union{String, Nothing}, what) :
            haskey(tags, :lower) ? _unknown(b, F, what) : _written(b, F, what)
        _describe!(properties[wire], T, name)
        # Code of the app may answer `JSON.Omit()`, which drops the field.
        left_out = (null && (no_null || no_empty)) || (no_empty && _can_be_empty(F)) ||
                   haskey(tags, :lower) || any(U -> U === JSON.Omit || _own_writer(U), Base.uniontypes(F))
        left_out || push!(required, wire)
    end
    out = Data("type" => "object", "properties" => properties)
    isempty(required) || (out["required"] = required)
    return out
end

# What `omit_empty` can drop, read after `lower`.
_can_be_empty(@nospecialize(F)) = any(Base.uniontypes(F)) do U
    !isconcretetype(U) || U <: Union{AbstractString, Symbol, Regex, AbstractDict, AbstractArray, AbstractSet} ||
        (U <: Union{Tuple, NamedTuple} && fieldcount(U) == 0)
end

# ── One schema for both directions ────────────────────────────────────────────────────────────────

# The request schema each response one is equal to, references included. Two structs that refer to each
# other are equal together or not at all, so every pair starts as equal and is dropped at a difference.
function _shared_with_requests(schemas::Dict{SchemaKey, Any})
    alike = Set((r, q) for r in keys(schemas) if r.source === :response
                       for q in (SchemaKey(r.type, :json, false), SchemaKey(r.type, :json, true)) if haskey(schemas, q))
    while true
        different = filter(((r, q),) -> !_alike(schemas[r], schemas[q], alike), alike)
        isempty(different) && break
        setdiff!(alike, different)
    end
    out = Dict{SchemaKey, SchemaKey}()
    foreach(((r, q),) -> (q.nested && haskey(out, r)) || (out[r] = q), alike)
    return out
end

_alike(x, y, _) = isequal(x, y)
_alike(x::SchemaKey, y::SchemaKey, alike) = (x, y) in alike
_alike(x::Vector, y::Vector, alike) = length(x) == length(y) && all(((a, b),) -> _alike(a, b, alike), zip(x, y))
_alike(x::Data, y::Data, alike) = keys(x) == keys(y) && all(k -> _alike(x[k], y[k], alike), keys(x))
