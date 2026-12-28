"""
    NitroOpenAPI

An OpenAPI 3.1 description of a Nitro app, derived from what is registered on it
([#1102](https://github.com/PingoLee/Nitro.jl/issues/1102)).

- [`NitroOpenAPI.document`](@ref) returns it as plain data.
- [`NitroOpenAPI.write`](@ref) writes it to a file as JSON.
- [`NitroOpenAPI.report`](@ref) lists what it could not describe.
- [`NitroOpenAPI.response_mismatches`](@ref) compares a response with what its route declares, in a test.

It serves nothing, and it reads the app only through Nitro's public names. None of them is exported.
"""
module NitroOpenAPI

using Dates: Date, DateTime, Time, TimeType
using JSON: JSON
using Nitro: Nitro, App, FormFile
using UUIDs: UUID

public document, write, report, response_mismatches

# A struct's schema is shared under `components`, one for each way the struct can bind: `source` and
# `nested` are the arguments `Nitro.describe_fields` takes. One more `source`, `:response`, is what the
# app writes. The key stands in the document as the value of `\$ref` until every schema is known, and
# only then gets its name.
struct SchemaKey
    type::Type
    source::Symbol
    nested::Bool
end
Base.:(==)(a::SchemaKey, b::SchemaKey) = a.type == b.type && a.source === b.source && a.nested == b.nested
Base.hash(k::SchemaKey, h::UInt) = hash(k.type, hash(k.source, hash(k.nested, h)))

struct Build
    schemas::Dict{SchemaKey, Any}
    pending::Vector{SchemaKey}
    notes::Vector{String}
end

const Data = Dict{String, Any}

# ── The document ──────────────────────────────────────────────────────────────────────────────────

"""
    NitroOpenAPI.document(app; title, version, description = nothing, servers = String[],
                          cookie_name = nothing, responses = Dict(), operations = Dict(),
                          error_body = nothing, no_body = String[]) -> Dict{String, Any}

The OpenAPI 3.1 document of what is registered on `app`, as dictionaries, vectors, strings, numbers
and booleans. The same app gives an equal document.

- `title`, `version`: of your API, which `info` requires.
- `description`: of your API.
- `servers`: base URLs, with the prefix a reverse proxy adds.
- `cookie_name`: the cookie `CookieAuthMiddleware` reads. `Nitro.describe` does not tell it, so without
  this keyword the routes behind one say so in their text only.
- `responses`: your own responses, by route name, each a dictionary from status to an OpenAPI Response
  Object, for what `path(…; returns = …)` cannot say. For a status both declare, this one is used. A name
  that no route has is an `ArgumentError`.
- `operations`: what you add to an operation, by route name, each a dictionary in the form of an OpenAPI
  Operation Object: `tags`, `deprecated`, an example, a parameter the handler reads by hand. It is **merged
  last** into what was derived, by the rules below, and its content is not checked. A name that no route has
  is an `ArgumentError`, and a name several methods share applies to each.
- `error_body`: the type of your app's error bodies, which then describes the `default` response of every
  operation. Without it that response is "Not described.", since Nitro's own refusals do not all have the
  same body.
- `no_body`: the names of the `POST`, `PUT` and `PATCH` routes whose handler receives the request and reads
  no body. Nitro cannot see that, so [`NitroOpenAPI.report`](@ref) lists every such route that is not named here.
  A name that no route has, whose route binds a body, or that has a `requestBody` in `operations`, is an
  `ArgumentError`.

```julia
NitroOpenAPI.document(app; title = "Orders", version = "1.2.0", operations = Dict(
    "order-detail" => Dict("tags" => ["orders"],
                           "responses" => Dict("404" => Dict("description" => "No such order")))))
```

How `operations` is merged:

- **a dictionary into a dictionary**: key by key, at any depth. Above, the `404` keeps the schema that
  `returns` gave it;
- **`parameters`**: each one into the derived parameter with the same `in` and `name`, or added at the end;
- **`description`**: takes the place of the docstring's text. The access rules and the size limit stay after it;
- **anything else replaces what was derived**, any other list included: `tags`, `security`, a schema's
  `required`. A `nothing` is written as `null`, and removes nothing.

What is derived:

- **Paths, methods and parameters**, and one schema under `components` for each struct a body binds or a
  response holds: two when the struct is not written as it is read. A
  `GET` route's own `HEAD` is left out. A `WEBSOCKET` route, a `"*"` method and a wildcard path have no
  OpenAPI form, and are left out and reported.
- **Responses** from `path(…; returns = …)`, as the JSON that `Res.json` writes for the type. Nothing is
  inferred from a handler's code, and Nitro does not check the declaration while serving.
- **Security** for a bearer token, and for an auth cookie whose name is given. Every other rule, such as a
  role or a guard of yours, is a sentence in the operation's description.
- **A route's own size limit**, `path(…; max_body_bytes = n)`, as a sentence in the operation's description.
  The limit given to `serve` is not in it.
- **Text** from the handler's docstring: its first paragraph is the summary. A field's docstring is the
  description of its property, or of its parameter, when the struct has a docstring too: Julia records them
  together.

Check [`NitroOpenAPI.report`](@ref) for what could not be described. **The document names every route,
parameter and access rule of the app**, so think before you publish it.
"""
document(app::App; kw...)::Data = first(_build(app; kw...))

"""
    NitroOpenAPI.report(app; kw...) -> Vector{String}

What [`NitroOpenAPI.document`](@ref) leaves out or leaves open, one sentence each: a route with no OpenAPI
form, a type with no schema, a handler that may read a body Nitro does not know about. It takes the
keywords of `document`, except that `title` and `version` are optional.
"""
report(app::App; title = "", version = "", kw...)::Vector{String} = last(_build(app; title, version, kw...))

"""
    NitroOpenAPI.write(path, app; kw...) -> path

Write [`NitroOpenAPI.document`](@ref) to the file `path` as JSON, with sorted keys and a final newline. The
same app gives the same bytes, so a test can compare a committed file with a fresh one. What
[`NitroOpenAPI.report`](@ref) lists is logged as one warning. It takes the keywords of `document`.
"""
function write(path::AbstractString, app::App; kw...)
    doc, notes = _build(app; kw...)
    text = JSON.json(_sorted(doc); pretty = 2)
    open(io -> print(io, text, "\n"), path, "w")
    isempty(notes) || @warn "The OpenAPI document leaves something out" path notes
    return path
end

# JSON.jl writes a `Dict` in its own order. `JSON.Object` keeps the order it was built in.
_sorted(x) = x
_sorted(x::AbstractVector) = Any[_sorted(v) for v in x]
_sorted(x::AbstractDict) = JSON.Object{String, Any}(k => _sorted(x[k]) for k in sort!(collect(keys(x))))

const METHODS = ("GET", "PUT", "POST", "DELETE", "OPTIONS", "HEAD", "PATCH", "TRACE")

function _build(app::App; title::AbstractString, version::AbstractString,
                description::Union{Nothing, AbstractString} = nothing, servers = String[],
                cookie_name::Union{Nothing, AbstractString} = nothing, responses::AbstractDict = Data(),
                operations::AbstractDict = Data(), error_body::Union{Nothing, Type} = nothing, no_body = String[])
    b = Build(Dict{SchemaKey, Any}(), SchemaKey[], String[])
    routes = Nitro.describe(app)
    names = Dict{String, Int}()
    foreach(r -> r.name === nothing || (names[r.name] = get(names, r.name, 0) + 1), routes)
    responses = _by_route_name("responses", responses, names)
    operations = _by_route_name("operations", operations, names)
    servers, no_body = _string_list("servers", servers), _string_list("no_body", no_body)
    for name in no_body
        haskey(names, name) || throw(ArgumentError("`no_body` has \"$name\", and no route has that name"))
        any(r -> r.name == name && r.body === :declared, routes) &&
            throw(ArgumentError("`no_body` has \"$name\", and that route binds a body"))
        haskey(_given_for(operations, name), "requestBody") &&
            throw(ArgumentError("`no_body` has \"$name\", and `operations` gives that route a `requestBody`"))
    end

    paths, templates, schemes = Data(), Dict{Vector{String}, String}(), Data()
    for route in routes
        where_ = "$(route.method) $(route.pattern)"
        if !(route.method in METHODS)
            push!(b.notes, "$where_: left out, OpenAPI has no operation for this method")
            continue
        elseif occursin('*', route.pattern)
            push!(b.notes, "$where_: left out, OpenAPI has no wildcard path")
            continue
        end
        template, renamed = _template!(templates, route.pattern)
        added = _given_for(operations, route.name)
        answered = haskey(added, "requestBody") || route.name in no_body      # what its handler reads is answered
        text = get(added, "description", nothing) isa String ? pop!(added, "description") : nothing
        operation = _operation(b, route, where_, renamed, cookie_name, schemes, answered, text)
        operation["responses"] = _responses(b, route, where_, _given_for(responses, route.name), error_body)
        if route.name !== nothing
            operation["operationId"] = names[route.name] == 1 ? route.name : "$(route.name)-$(lowercase(route.method))"
        end
        get!(Data, paths, template)[lowercase(route.method)] = _add_to_operation!(operation, added)
    end

    info = Data("title" => String(title), "version" => String(version))
    description === nothing || (info["description"] = String(description))
    doc = Data("openapi" => "3.1.0", "info" => info, "paths" => paths)
    isempty(servers) || (doc["servers"] = Any[Data("url" => url) for url in servers])
    components = Data()
    _finish_schemas!(b)
    schema_names = _schema_names(b.schemas)
    # Requests last: a schema that serves both directions is written as the request's.
    keys_ = sort!(collect(keys(b.schemas)); by = k -> k.source !== :response)
    isempty(keys_) || (components["schemas"] = Data(schema_names[key] => b.schemas[key] for key in keys_))
    isempty(schemes) || (components["securitySchemes"] = schemes)
    isempty(components) || (doc["components"] = components)
    return _named(doc, schema_names), unique!(b.notes)
end

# What the caller says under one route's name, copied into the document's types.
_given_for(given::Dict{String, Any}, name::Union{Nothing, String}) =
    name === nothing ? Data() : _plain(get(given, name, Data()))

_plain(x::AbstractDict) = Data(string(k) => _plain(v) for (k, v) in x)
_plain(x::Union{AbstractVector, Tuple}) = Any[_plain(v) for v in x]
_plain(x::Union{Symbol, AbstractString}) = String(x)
_plain(x) = x

# Two paths that differ only in a parameter's name are one path to OpenAPI, and two routes of
# different methods can be declared so. The first name wins; the names of the later one are mapped to it.
function _template!(templates::Dict{Vector{String}, String}, pattern::String)
    # `{id:regex}` is a brace with a constraint of its own.
    pattern = replace(pattern, r"\{([^}:]+):[^}]*\}" => s"{\1}")
    braces = r"\{([^}]+)\}"
    template = get!(templates, String.(split(replace(pattern, braces => "{}"), '/')), pattern)
    renamed = Dict{String, String}(String(own[1]) => String(first_[1])
                                   for (own, first_) in zip(eachmatch(braces, pattern), eachmatch(braces, template)))
    return template, renamed
end

# ── One operation ─────────────────────────────────────────────────────────────────────────────────

function _operation(b::Build, route, where_::String, renamed, cookie_name, schemes::Data, body_answered::Bool,
                    text::Union{Nothing, String})
    operation = Data()
    summary, about = _texts(route.doc)
    summary === nothing || (operation["summary"] = summary)
    # The app's text takes the docstring's place. What follows is not text: the guards decide it, so it stays.
    text === nothing || (about = filter!(!isempty, [text]))

    # Every rule must hold, so they are one requirement.
    requirement, needs = Data(), String[]
    for rule in route.access
        if rule.kind === :authentication && rule.text == "bearer token"
            schemes["bearer"] = Data("type" => "http", "scheme" => "bearer")
            requirement["bearer"] = Any[]
        elseif rule.kind === :authentication && rule.text == "auth cookie" && cookie_name !== nothing
            schemes["cookie"] = Data("type" => "apiKey", "in" => "cookie", "name" => String(cookie_name))
            requirement["cookie"] = Any[]
        else
            rule.text == "auth cookie" &&
                push!(b.notes, "$where_: reads an auth cookie; pass `cookie_name` to describe it as security")
            push!(needs, rule.kind === :kid ? "a token signed with the key $(rule.text)" : rule.text)
        end
    end
    isempty(needs) || push!(about, "Requires: $(join(needs, "; ")).")
    # A sentence and no `413`: a streamed route's refusal is the app's to shape, or never comes when the
    # handler reads nothing (#1187).
    something(route.max_body_bytes, 0) > 0 && push!(about, "The request body may be at most $(route.max_body_bytes) bytes.")
    isempty(requirement) || (operation["security"] = Any[requirement])
    isempty(about) || (operation["description"] = join(about, "\n\n"))

    parameters = _parameters(b, route, where_, renamed)
    isempty(parameters) || (operation["parameters"] = parameters)
    body = _request_body(b, route, where_)
    body === nothing || (operation["requestBody"] = body)
    route.body === :unknown && route.method in ("POST", "PUT", "PATCH") && !body_answered &&
        push!(b.notes, "$where_: the handler receives the request, and may read a body or a parameter that is not described")
    return operation
end

# `added` is what the caller of `document` declares for this route, and wins.
function _responses(b::Build, route, where_::String, added::Data, error_body)
    out = copy(added)
    for (status, T) in route.returns
        haskey(out, string(status)) || (out[string(status)] = _response(b, T, "$where_: response $status"))
    end
    haskey(out, "default") || (out["default"] = error_body === nothing ? Data("description" => "Not described.") :
        merge!(_response(b, error_body, "`error_body`"), Data("description" => "An error.")))
    return out
end

function _response(b::Build, @nospecialize(T), what::String)
    T === Nothing && return Data("description" => "No body.")
    return Data("description" => "A JSON body.", "content" => Data("application/json" => Data("schema" => _body_schema(b, T, what))))
end

# The docstring's first paragraph and the rest. A leading call signature, as `f(req, id)`, is dropped.
function _texts(doc::Union{Nothing, String})
    doc === nothing && return nothing, String[]
    paragraphs = String[strip(p) for p in split(doc, r"\n[ \t]*\n")]
    filter!(!isempty, paragraphs)
    !isempty(paragraphs) && occursin(r"^[\w.!]+\([^\n]*\)( *(::|->)[^\n]*)?$", first(paragraphs)) && popfirst!(paragraphs)
    isempty(paragraphs) && return nothing, String[]
    return replace(popfirst!(paragraphs), r"\s*\n\s*" => " "), paragraphs
end

# OpenAPI ignores a header parameter with one of these names.
const IGNORED_HEADERS = ("accept", "content-type", "authorization")

function _parameters(b::Build, route, where_::String, renamed)
    out, seen = Any[], Dict{Tuple{String, String}, Data}()
    for p in route.parameters
        p.source in (:path, :query, :header, :cookie) || continue
        source = String(p.source)
        entry = Data("name" => p.source === :path ? get(renamed, p.name, p.name) : p.name, "in" => source)
        # A dictionary from an extractor takes every value sent; a plain parameter has one, as JSON text.
        if p.type <: AbstractDict && !p.required && !p.has_default
            if p.source !== :query
                push!(b.notes, "$where_: `$(p.name)` takes every $source value, which OpenAPI cannot say")
                continue
            end
            # Any name at all: a form-style object, exploded.
            entry["schema"] = Data("type" => "object", "additionalProperties" => _text_schema(b, valtype(p.type), "$where_: query"))
        elseif p.source === :header && lowercase(p.name) in IGNORED_HEADERS
            push!(b.notes, "$where_: the header `$(p.name)` is left out, since OpenAPI ignores a parameter of that name")
            continue
        else
            # A cookie may be sealed, so its text is not the type's own.
            entry["schema"] = p.source === :cookie ? Data("type" => "string") :
                              p.source === :query ? _repeated_schema(b, p.type, p.required, "$where_: $source parameter `$(p.name)`") :
                              _text_schema(b, p.type, "$where_: $source parameter `$(p.name)`")
        end
        p.required && (entry["required"] = true)
        p.field === nothing || _describe!(entry, p.struct_type, p.field)
        key = (entry["name"], source)
        if haskey(seen, key)       # two extractors that read the same name
            p.required && (seen[key]["required"] = true)
            haskey(entry, "description") && get!(seen[key], "description", entry["description"])
            continue
        end
        seen[key] = entry
        push!(out, entry)
    end
    return out
end

function _request_body(b::Build, route, where_::String)
    contents = Dict{String, Vector{Any}}()
    required = false
    for p in route.parameters
        what = "$where_: body `$(p.name)`"
        if p.source === :json
            media, schema = "application/json", _json_schema(b, p.type, :json, false, what)
        elseif p.source === :json_fragment
            media = "application/json"
            # A fragment is bound field by field, which takes no union, list or set of its own, only one in a field.
            U = _nonnull(p.type)
            value = U isa Union || U <: Union{AbstractVector, AbstractSet} ? _open(b, p.type, what) : _json_schema(b, p.type, :json_fragment, false, what)
            schema = Data("type" => "object", "required" => Any[p.name], "properties" => Data(p.name => value))
        elseif p.source === :form
            media = "application/x-www-form-urlencoded"
            schema = p.type <: AbstractDict ?
                Data("type" => "object", "additionalProperties" => _text_schema(b, valtype(p.type), what)) :
                _struct_schema(b, p.type, :form, false, what)
        elseif p.source === :multipart
            media, schema = "multipart/form-data", _struct_schema(b, p.type, :multipart, false, what)
        elseif p.source === :files
            media = "multipart/form-data"
            schema = p.type <: AbstractVector ?
                Data("type" => "object", "description" => "Every file sent is read, whatever its field.") :
                Data("type" => "object", "required" => Any[p.name], "properties" => Data(p.name => _file_schema()))
        elseif p.source === :text
            media, schema = "text/plain", _text_schema(b, p.type, what)
        else
            p.source === :custom && push!(b.notes, "$where_: `$(p.name)` is read by an extractor of the app, and is not described")
            continue
        end
        push!(get!(() -> Any[], contents, media), schema)
        required |= p.required
    end
    isempty(contents) && return nothing
    length(contents) == 1 || push!(b.notes, "$where_: binds more than one kind of body ($(join(sort!(collect(keys(contents))), ", "))), and no request can satisfy that")
    return Data("required" => required, "content" => Data(
        media => Data("schema" => length(schemas) == 1 ? only(schemas) : Data("allOf" => schemas)) for (media, schemas) in contents))
end

# ── Schemas ───────────────────────────────────────────────────────────────────────────────────────

_nonnull(@nospecialize(T)) = Base.typesplit(Base.typesplit(T, Nothing), Missing)

# An unknown type has the schema that accepts anything, and a line in the report.
function _open(b::Build, @nospecialize(T), what::String)
    push!(b.notes, "$what: no schema for the type $T, so any value is described as accepted")
    return Data()
end

_file_schema() = Data("contentMediaType" => "application/octet-stream")

# A scalar, whose schema is the same wherever it is sent; `nothing` for any other type.
function _scalar(@nospecialize(T))::Union{Nothing, Data}
    T === String && return Data("type" => "string")
    T === Bool && return Data("type" => "boolean")
    T === Char && return Data("type" => "string", "minLength" => 1, "maxLength" => 1)
    T === UUID && return Data("type" => "string", "format" => "uuid")
    T === Date && return Data("type" => "string", "format" => "date")
    # Not `date-time`: that format requires an offset, and `DateTime` refuses one.
    T === DateTime && return Data("type" => "string", "pattern" => raw"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?$")
    T === Time && return Data("type" => "string", "pattern" => raw"^\d{2}:\d{2}:\d{2}(\.\d{1,3})?$")
    T === Int64 && return Data("type" => "integer", "format" => "int64")
    T === Int32 && return Data("type" => "integer", "format" => "int32")
    T === BigInt && return Data("type" => "integer")
    T in (Int8, Int16, UInt8, UInt16, UInt32) &&
        return Data("type" => "integer", "minimum" => Int(typemin(T)), "maximum" => Int(typemax(T)))
    T in (UInt64, UInt128) && return Data("type" => "integer", "minimum" => 0)
    T === Int128 && return Data("type" => "integer")
    T === Float64 && return Data("type" => "number", "format" => "double")
    T === Float32 && return Data("type" => "number", "format" => "float")
    T === Float16 && return Data("type" => "number")
    T isa DataType && T <: Enum && isconcretetype(T) &&
        return Data("type" => "string", "enum" => Any[string(Symbol(x)) for x in instances(T)])
    return nothing
end

# A value sent as text: a path, query, header or form value, or a text body. Nitro reads a type that is
# not a scalar as JSON inside that text.
function _text_schema(b::Build, @nospecialize(T), what::String)
    T === Any && return Data("type" => "string")
    U = _nonnull(T)
    scalar = _scalar(U)
    scalar === nothing || return scalar
    (U isa DataType && (U <: AbstractVector || U <: AbstractDict || !isempty(Nitro.describe_fields(U, :json)))) ||
        return _open(b, T, what)
    return Data("type" => "string", "contentMediaType" => "application/json",
                "contentSchema" => _json_schema(b, U, :json, true, what))
end

# A value of the query string or of a form, where a `Vector` is one key sent once per value: what an array
# means to OpenAPI there by default. No key is sent for an empty list, so a required one has a value.
function _repeated_schema(b::Build, @nospecialize(T), required::Bool, what::String)
    U = _nonnull(T)
    U isa Type && U !== Union{} && !(U isa Union) && U <: Vector || return _text_schema(b, T, what)
    out = Data("type" => "array", "items" => _text_schema(b, eltype(U), "$what, in a list"))
    required && (out["minItems"] = 1)
    return out
end

# A value inside JSON. `source` and `nested` say who binds it, as `Nitro.describe_fields` defines them.
function _json_schema(b::Build, @nospecialize(T), source::Symbol, nested::Bool, what::String)
    T === Any && return Data()
    if T isa Union
        U = _nonnull(T)
        if U isa Union
            _binds_every_member(U) || return _open(b, T, what)
            members = Any[_scalar(M) for M in Base.uniontypes(U)]
            U === T || push!(members, Data("type" => "null"))
            return Data("anyOf" => members)
        end
        U === Union{} && return _open(b, T, what)
        inner = _json_schema(b, U, source, nested, what)
        return isempty(inner) ? inner : Data("anyOf" => Any[inner, Data("type" => "null")])
    end
    scalar = _scalar(T)
    scalar === nothing || return scalar
    if T isa DataType && T <: Union{AbstractVector, AbstractSet, AbstractDict} && !_binds_collection(T)
        return _open(b, T, what)
    elseif T isa DataType && T <: AbstractSet
        # Bound from a JSON array, as `Res.json` writes it (#1200). No `uniqueItems`: `[1, 2, 2]` binds. JSON.jl
        # builds every set, so what is inside one is always `nested`.
        return Data("type" => "array", "items" => _json_schema(b, eltype(T), source, true, "$what, in a set"))
    elseif T isa DataType && T <: AbstractVector
        # Nitro walks a `Vector` for the `@kwdef` structs in it; JSON.jl builds any other list, and a plain struct
        # in one, even in a fragment, whose other plain structs Nitro walks.
        inside = nested || !(T <: Vector) || (source === :json_fragment && !_walked(eltype(T)))
        return Data("type" => "array", "items" => _json_schema(b, eltype(T), source, inside, "$what, in a list"))
    elseif T isa DataType && T <: AbstractDict
        keytype(T) in (String, Any) || return _open(b, T, what)
        inside = nested || (source === :json && !(T <: Dict))
        values = _json_schema(b, valtype(T), source, inside, "$what, in a dictionary")
        return Data("type" => "object", "additionalProperties" => isempty(values) ? true : values)
    end
    return _struct_schema(b, T, source, nested, what)
end

# Whether a body binds the collection `T` at all: JSON.jl builds no abstract type and no range, and reads the
# elements of a list of `Pair`s as the entries of an object.
_binds_collection(@nospecialize(T)) =
    isconcretetype(T) && !(T <: AbstractRange) && (T <: AbstractDict || !(_nonnull(eltype(T)) <: Pair))

# Whether Nitro walks a list of `E` itself: `E` is a `@kwdef` struct, or a container or a nullable of one.
# The fields of a struct Nitro binds by keyword are never `nested`, and those of any other always are.
function _walked(@nospecialize(E))::Bool
    U = _nonnull(E)
    (U === Union{} || U isa Union) && return false
    U <: Vector && return _walked(eltype(U))
    U <: Dict && return _walked(valtype(U))
    fields = Nitro.describe_fields(U, :json)
    return !isempty(fields) && !any(f -> f.nested, fields)
end

# Whether a body binds every member of the union `U`, `Nothing` and `Missing` apart. JSON.jl picks one
# member by the kind of the value and tries no other, so two types read from a string refuse each other's
# text (a `String` takes any), and two numbers do unless they are among `Bool`, `Int64` and `Float64`. A
# struct or a container in a union is not promised either. The tests send each value of such a union.
function _binds_every_member(U::Union)
    members = Base.uniontypes(U)
    all(M -> _scalar(M) !== nothing, members) || return false
    numbers = filter(M -> M <: Number, members)
    texts = filter(M -> !(M <: Number) && M !== String, members)
    return length(texts) <= 1 && (length(numbers) <= 1 || all(in((Bool, Int64, Float64)), numbers))
end

# A struct: a reference to its shared schema, or the schema itself for a `NamedTuple`, which has no name.
function _struct_schema(b::Build, @nospecialize(T), source::Symbol, nested::Bool, what::String)
    source in (:json, :json_fragment) && T isa Type && T <: FormFile && return _open(b, T, what)
    isempty(Nitro.describe_fields(T, source; nested)) && return _open(b, T, what)
    T <: NamedTuple && return _object(b, SchemaKey(T, source, nested))
    return _shared(b, SchemaKey(T, source, nested && !_same_nested(T, source)))
end

function _shared(b::Build, key::SchemaKey)
    if !haskey(b.schemas, key)
        b.schemas[key] = nothing
        push!(b.pending, key)
    end
    return Data("\$ref" => key)
end

# Whether `T` binds alike inside a container and outside one, so that one schema serves both.
function _same_nested(@nospecialize(T), source::Symbol)
    outer, inner = Nitro.describe_fields(T, source), Nitro.describe_fields(T, source; nested = true)
    return length(outer) == length(inner) && all(zip(outer, inner)) do (o, i)
        o.name == i.name && o.required == i.required && (o.nested == i.nested || _scalar(_nonnull(o.type)) !== nothing)
    end
end

function _object(b::Build, key::SchemaKey)
    fields = Nitro.describe_fields(key.type, key.source; nested = key.nested)
    properties = Data()
    for f in fields
        what = "$(key.type), field `$(f.name)`"
        properties[f.name] =
            key.source === :form ? _repeated_schema(b, f.type, f.required, what) :
            key.source === :multipart ? _multipart_schema(b, f.type, what) :
            _json_schema(b, f.type, key.source, f.nested || key.nested, what)
        _describe!(properties[f.name], key.type, f.field)
    end
    out = Data("type" => "object", "properties" => properties)
    required = Any[f.name for f in fields if f.required]
    isempty(required) || (out["required"] = required)
    return out
end

# A multipart form binds a file, a text value or a list of either, never JSON. Nitro refuses any other
# field when the route is registered, so what is open here is a type of the app's own.
function _multipart_schema(b::Build, @nospecialize(T), what::String)
    U = _nonnull(T)
    U === FormFile && return _file_schema()
    U isa DataType && U <: Vector &&
        return Data("type" => "array", "items" => _multipart_schema(b, eltype(U), "$what, in a list"))
    scalar = U isa Union ? nothing : String <: U ? Data("type" => "string") : _scalar(U)
    return scalar === nothing ? _open(b, T, what) : scalar
end

# The schema of each struct reached so far, and of the ones those reach. A struct is entered before its
# fields are read, so one that holds itself refers to itself.
function _finish_schemas!(b::Build)
    while !isempty(b.pending)
        key = popfirst!(b.pending)
        b.schemas[key] = key.source === :response ? _written_object(b, key) : _object(b, key)
    end
end

# `Order`, or `shop.Order` for each of two types of that name. How it binds is a suffix, so that adding
# a route does not rename a schema another route uses. Requests are named first and alone, for the same
# reason: a response takes the name of an equal request schema, or one that no request uses.
function _schema_names(schemas::Dict{SchemaKey, Any})::Dict{SchemaKey, String}
    shared = _shared_with_requests(schemas)
    requests = filter(k -> k.source !== :response, collect(keys(schemas)))
    base = _base_names(unique!([k.type for k in requests]), Set{String}())
    others = unique!([k.type for k in keys(schemas) if !haskey(base, k.type)])
    merge!(base, _base_names(others, Set(values(base))))
    names = Dict(k => base[k.type] * _suffix(k) for k in requests)
    for k in keys(schemas)
        k.source === :response && !haskey(shared, k) || continue
        names[k] = base[k.type] * (haskey(schemas, SchemaKey(k.type, :json, false)) ? "-response" : "")
    end
    allunique(values(names)) || error("two types of the app have the same full name, so their schemas cannot be told apart")
    foreach(((response, request),) -> names[response] = names[request], shared)
    return names
end

function _base_names(types::Vector, used::Set{String})
    short = Dict{Any, String}(T => _type_name(T, false) for T in types)
    taken = Dict{String, Int}(name => 1 for name in used)
    foreach(name -> taken[name] = get(taken, name, 0) + 1, values(short))
    return Dict{Any, String}(T => taken[name] == 1 ? name : _type_name(T, true) for (T, name) in short)
end

_suffix(k::SchemaKey) = (k.source === :json ? "" : k.source === :json_fragment ? "-fragment" : "-$(k.source)") *
                        (k.nested ? "-nested" : "")

function _type_name(@nospecialize(T), qualified::Bool)
    T isa Union && return join((_type_name(U, qualified) for U in Base.uniontypes(T)), "_or_")
    name = T isa Type ? string(nameof(T)) : string(T)
    qualified && T isa Type && (name = join([filter(!=(:Main), collect(fullname(parentmodule(T)))); name], "."))
    T isa DataType && (name = join([name; [_type_name(P, qualified) for P in T.parameters]], "_"))
    return replace(name, r"[^A-Za-z0-9._-]" => "_")
end

include("operations.jl")
include("written.jl")
include("mismatches.jl")
include("fielddocs.jl")

# The document with each reference pointing at its schema's name.
_named(x, names) = x
_named(x::Vector, names) = Any[_named(v, names) for v in x]
_named(x::Data, names) = Data(k => v isa SchemaKey ? "#/components/schemas/" * names[v] : _named(v, names) for (k, v) in x)

end # module NitroOpenAPI
