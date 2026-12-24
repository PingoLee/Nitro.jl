# The check for tests (#1141): one response against what its route declares. It builds the schema the
# document would have and walks it, so it has no rules of its own about types. Included into `NitroOpenAPI`.

"""
    NitroOpenAPI.response_mismatches(app, name, response; method = nothing, error_body = nothing) -> Vector{String}

**For tests.** How `response` differs from what the route called `name` declares with
`path(…; returns = …)`, one sentence each. Empty means that it matches:

```julia
resp = internalrequest(app, Request("GET", "/api/orders/7"))
@test isempty(NitroOpenAPI.response_mismatches(app, "order-detail", resp))
```

It reports a status the route does not declare, a content type other than JSON, a missing field, a field
that is not declared, and a value of another type, by the schema [`NitroOpenAPI.document`](@ref) writes.
That schema lets a client meet new fields; here one more field is a difference, since the declaration is
out of date.

- `method`: needed only when several methods share the name.
- `error_body`: as in `document`. With it, a status of 400 or more that is not declared is compared with
  this type instead of being reported.

**A message never holds a value of the response**, which can be private: it names the field and the
expected type. A key of a dictionary can be data, so it is written `*`.

Nitro never calls this while serving. It builds the schema at each call, so keep it out of a handler.
"""
function response_mismatches(app::App, name::AbstractString, response::Nitro.Response;
                             method::Union{Nothing, AbstractString} = nothing,
                             error_body::Union{Nothing, Type} = nothing)::Vector{String}
    routes = filter(r -> r.name == name && (method === nothing || r.method == uppercase(method)), Nitro.describe(app))
    isempty(routes) && throw(ArgumentError("no route is called \"$name\"" * (method === nothing ? "" : " with the method $method")))
    length(routes) == 1 || throw(ArgumentError(
        "\"$name\" has several methods, so pass one as `method`: $(join((r.method for r in routes), ", "))"))

    b = Build(Dict{SchemaKey, Any}(), SchemaKey[], String[])
    declared = _responses(b, only(routes), "", Data(), error_body)
    _finish_schemas!(b)
    status = string(response.status)
    if !haskey(declared, status)
        error_body !== nothing && response.status >= 400 || return ["status $status: the route does not declare it"]
        status = "default"
    end
    content = get(declared[status], "content", nothing)
    body = try
        Nitro.text(response)
    catch e
        e isa InterruptException && rethrow()
        return ["body: streamed, so it cannot be compared"]
    end
    content === nothing && return isempty(body) ? String[] : ["body: expected none"]
    media = lowercase(strip(first(split(Nitro.header(response, "Content-Type"), ';'))))
    media == "application/json" || return ["content type: expected application/json"]
    value = try
        JSON.parse(body)
    catch e
        e isa InterruptException && rethrow()
        return ["body: expected JSON, and it does not parse"]
    end
    out = String[]
    _compare!(out, b, content["application/json"]["schema"], value, "body")
    return unique!(out)
end

# The kinds of a parsed value, as JSON Schema names them. `1.0` is an integer there.
_is_kind(kind::String, @nospecialize(v)) =
    kind == "null" ? v === nothing : kind == "boolean" ? v isa Bool : kind == "string" ? v isa AbstractString :
    kind == "integer" ? v isa Real && !(v isa Bool) && isinteger(v) : kind == "number" ? v isa Real && !(v isa Bool) :
    kind == "array" ? v isa AbstractVector : v isa AbstractDict

function _compare!(out::Vector{String}, b::Build, schema::Data, @nospecialize(v), at::String)
    haskey(schema, "\$ref") && return _compare!(out, b, b.schemas[schema["\$ref"]], v, at)
    if haskey(schema, "anyOf")
        options = schema["anyOf"]
        any(s -> isempty(_compare!(String[], b, s, v, at)), options) && return out
        # Of `Order` or `null`, only the first can be meant by a value that is there.
        others = filter(s -> get(s, "type", "") != "null", options)
        length(others) == 1 && v !== nothing && return _compare!(out, b, only(others), v, at)
        return push!(out, "$at: expected $(_expected(b, schema))")
    end
    haskey(schema, "type") || return out           # the open schema
    _is_kind(schema["type"], v) && _within(schema, v) || return push!(out, "$at: expected $(_expected(b, schema))")
    if v isa AbstractVector
        for (i, item) in enumerate(v)
            prefix = get(schema, "prefixItems", nothing)
            prefix === nothing ? _compare!(out, b, get(schema, "items", Data()), item, "$at[]") :
                                 _compare!(out, b, prefix[i], item, "$at[$i]")
        end
    elseif v isa AbstractDict && haskey(schema, "properties")
        properties = schema["properties"]
        for name in get(schema, "required", Any[])
            haskey(v, name) || push!(out, "$at.$name: missing, expected $(_expected(b, properties[name]))")
        end
        for (key, x) in v
            haskey(properties, key) ? _compare!(out, b, properties[key], x, "$at.$key") : push!(out, _undeclared(at, key))
        end
    elseif v isa AbstractDict && schema["additionalProperties"] isa Data
        foreach(x -> _compare!(out, b, schema["additionalProperties"], x, "$at.*"), values(v))
    end
    return out
end

# A field nobody declared is named when it reads like one. Anything else can be data: a handler that
# answers a dictionary by e-mail address where a struct is declared.
_undeclared(at::String, key::AbstractString) = occursin(r"^[A-Za-z_][A-Za-z0-9_-]{0,63}$", key) ?
    "$at.$key: not declared" : "$at: a field that is not declared, whose name is left out"

# The limits of a scalar and the length of a list.
function _within(schema::Data, @nospecialize(v))
    haskey(schema, "enum") && return v in schema["enum"]
    format = get(schema, "format", "")
    if v isa AbstractString
        haskey(schema, "pattern") && return occursin(Regex(schema["pattern"]), v)
        format == "uuid" && return tryparse(UUID, v) !== nothing
        format == "date" && return occursin(r"^\d{4}-\d{2}-\d{2}$", v) && tryparse(Date, v) !== nothing
        return get(schema, "minLength", 0) <= length(v) <= get(schema, "maxLength", typemax(Int))
    elseif v isa Real
        format == "int64" && return typemin(Int64) <= v <= typemax(Int64)
        format == "int32" && return typemin(Int32) <= v <= typemax(Int32)
        return get(schema, "minimum", -Inf) <= v <= get(schema, "maximum", Inf)
    elseif v isa AbstractVector
        return get(schema, "minItems", 0) <= length(v) <= get(schema, "maxItems", typemax(Int))
    end
    return true
end

function _expected(b::Build, schema::Data)::String
    haskey(schema, "\$ref") && return "an object ($(_type_name(schema["\$ref"].type, false)))"
    haskey(schema, "anyOf") && return join((_expected(b, s) for s in schema["anyOf"]), " or ")
    haskey(schema, "type") || return "any value"
    haskey(schema, "enum") && return "one of $(join(schema["enum"], ", "))"
    text = schema["type"]
    haskey(schema, "format") && (text *= " ($(schema["format"]))")
    haskey(schema, "pattern") && (text *= " matching $(schema["pattern"])")
    haskey(schema, "minItems") && (text *= " of $(schema["minItems"]) items")
    haskey(schema, "maximum") ? (text *= " from $(schema["minimum"]) to $(schema["maximum"])") :
        haskey(schema, "minimum") && (text *= " of at least $(schema["minimum"])")
    haskey(schema, "maxLength") && (text *= " of one character")
    return text
end
