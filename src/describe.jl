# Nitro.describe(app): what an app's routes are, read from what was registered (#1102).
#
# `register_route` keeps each route's `RouteDefinition` in the app's `route_table`; everything here is
# derived from it when `describe` is called, so a request and `serve` pay nothing for it. It returns
# data: nothing is served, and no schema is generated.
module Describe

using ..Types
using ..Types: RouteRecord, LifecycleMiddleware, Extractor, Context, FormFile
using ..AppContext: App
using ..Constants: GET, WEBSOCKET
using ..Extractors: Path, Query, Header, Json, JsonFragment, Form, Body, Cookie, Session, Files, MultipartForm,
                    Claims, extracttype, binds_by_keyword, _SU
using ..Reflection: kw_constructible, required_keywords
# Registration's own reading of a handler, run again for the description.
using ..Core: parse_func_params, RouteOptions, _cookie_name
using ..Middleware.GuardsMiddleware: GuardLayer, LoginGuard, ClaimGuard, KidGuard, _claim_contains
using ..Middleware.AuthMiddleware: BearerLayer, CookieAuthLayer

export describe, describe_fields, describe_guard, RouteInfo, ParameterInfo, FieldInfo, AccessRule

"""
    Nitro.AccessRule

One thing a caller must satisfy to reach a route, as [`Nitro.describe`](@ref Nitro.Core.Describe.describe)
reports it. Two fields:

- `kind::Symbol`: `:authentication`, `:login`, `:claim`, `:claims`, `:kid` or `:custom`.
- `text::String`: what it asks for.

| `kind` | From | `text` |
|---|---|---|
| `:authentication` | `BearerAuth` as it is by default | `"bearer token"` |
| `:authentication` | `BearerAuth` with another `scheme` or `header` | `"Token token in the X-Api-Key header"` |
| `:authentication` | `CookieAuthMiddleware` | `"auth cookie"` |
| `:login` | `login_required` | `"logged-in user"` |
| `:claim` | `claim_required`, `role_required`, `permission_required` | `"role is admin"`, `"permissions contains edit"` |
| `:claims` | a `Claims{T}` parameter of the handler | `"verified token claims as ApiClaims"` |
| `:kid` | `kid_required` | the allowed key ids |
| `:custom` | any other guard given to `GuardMiddleware` | [`Nitro.describe_guard`](@ref Nitro.Core.Describe.describe_guard)'s answer |

Public, not exported.
"""
struct AccessRule
    kind::Symbol
    text::String
end

Base.show(io::IO, r::AccessRule) = print(io, r.kind, ": ", r.text)

"""
    Nitro.ParameterInfo

One value a route binds from the request, as [`Nitro.describe`](@ref Nitro.Core.Describe.describe)
reports it:

- `name::String`: the name the client sends. For a whole body it is the handler's own parameter name,
  which the client never sees.
- `source::Symbol`: where it comes from, below.
- `type::Type`: the Julia type it binds to.
- `required::Bool`: whether a request without it is refused.
- `has_default::Bool`: whether the handler or the struct declares a default. Its value is never
  reported, since it can be a secret.
- `struct_type::Union{Nothing, Type}`, `field::Union{Nothing, Symbol}`: for a field of the `T` in `Path{T}`,
  `Query{T}` or `Header{T}`, that `T` and the field's name in it. Both are `nothing` for anything else.

| `source` | From | One entry for |
|---|---|---|
| `:path`, `:query` | a plain parameter; `Path{T}`, `Query{T}` | each parameter; each field of `T` |
| `:header` | `Header{T}` | each field of `T` |
| `:cookie` | `Cookie{T}` | the cookie, by its name on the wire |
| `:json` | `Json{T}` | the body |
| `:json_fragment` | `JsonFragment{T}` | one key of a JSON object |
| `:form`, `:multipart` | `Form{T}`, `MultipartForm{T}` | the body |
| `:files` | `Files{FormFile}`, `Files{Vector{FormFile}}` | the file field of that name; every file sent, whatever its field |
| `:text` | `Body{T}` | the body, read as text |
| `:custom` | an extractor of your own | what it reads, which Nitro does not know |

A `Path`, `Query` or `Header` of a dictionary takes any name, so it is one entry with the dictionary's
type, neither required nor with a default. A plain parameter typed as a dictionary is always one of the two. [`Nitro.describe_fields`](@ref Nitro.Core.Describe.describe_fields) gives the fields of a body's `type`.

Public, not exported.
"""
struct ParameterInfo
    name::String
    source::Symbol
    type::Type
    required::Bool
    has_default::Bool
    struct_type::Union{Nothing, Type}
    field::Union{Nothing, Symbol}
end
ParameterInfo(name, source, type, required, has_default) =
    ParameterInfo(name, source, type, required, has_default, nothing, nothing)

Base.show(io::IO, p::ParameterInfo) =
    print(io, p.source, " ", p.name, "::", p.type, p.required ? "" : "?")

"""
    Nitro.FieldInfo

One field of a struct a request is bound to, as
[`Nitro.describe_fields`](@ref Nitro.Core.Describe.describe_fields) reports it:

- `name::String`: the name the client sends, after a rename. `field::Symbol`: the struct's own name for it.
- `type::Type`: the field's type.
- `required::Bool`, `has_default::Bool`: as in [`Nitro.ParameterInfo`](@ref Nitro.Core.Describe.ParameterInfo).
- `nested::Bool`: the `nested` to describe this field's own type with, when that is a struct.

Public, not exported.
"""
struct FieldInfo
    name::String
    field::Symbol
    type::Type
    required::Bool
    has_default::Bool
    nested::Bool
end

Base.show(io::IO, f::FieldInfo) = print(io, f.name, "::", f.type, f.required ? "" : "?")

"""
    Nitro.RouteInfo

One route of an app, as [`Nitro.describe`](@ref Nitro.Core.Describe.describe) reports it:

- `method::String`: the method it was declared with, `"WEBSOCKET"` and `"*"` included.
- `pattern::String`: the full pattern it is registered under, prefixes included, as the router stores
  it: `/items/{id}` for `path("/items/<int:id>")`. An error log record's `route` has the same form.
- `name::Union{Nothing, String}`: the `name` given to `path`.
- `doc::Union{Nothing, String}`: the handler's docstring, or `nothing` when it has none (an anonymous
  function never has).
- `access::Vector{AccessRule}`: what a caller must satisfy, in the order it is checked, the rules of
  the enclosing `include_routes` groups first.
- `other_layers::Int`: how many more layers of route and group middleware it has. Nitro does not know
  whether one of those restricts access.
- `parameters::Vector{ParameterInfo}`: what the handler binds from the request, in its order.
  `Session{T}` and `Context` are not there, since no client sends them. `Claims{T}` is in `access`.
- `body::Symbol`: `:declared` when a parameter reads the body, `:none` when the handler cannot read it
  (it takes no request, leaves that argument unnamed, or is a `WEBSOCKET` one), and `:unknown` when it receives the
  request and may read it itself. Middleware can read a body too, and is not counted.
- `head::Bool`: whether this `GET` route also answers `HEAD`.
- `max_body_bytes::Union{Nothing, Int}`: the route's own body cap, `0` for none, or `nothing` when it
  uses the server's.
- `stream_body::Bool`: whether the route was declared `stream_body = true`, so its handler reads the
  body, which must be `multipart/form-data`.
- `returns::Vector{Pair{Int, Type}}`: the JSON answers declared with `path(…; returns = …)`, sorted by
  status, `Nothing` for no body. Empty when none is declared. Nitro does not check them.

Public, not exported.
"""
struct RouteInfo
    method::String
    pattern::String
    name::Union{Nothing, String}
    doc::Union{Nothing, String}
    access::Vector{AccessRule}
    other_layers::Int
    parameters::Vector{ParameterInfo}
    body::Symbol
    head::Bool
    max_body_bytes::Union{Nothing, Int64}
    stream_body::Bool
    returns::Vector{Pair{Int, Type}}
end

function Base.show(io::IO, r::RouteInfo)
    print(io, r.method, r.head ? "+HEAD " : " ", r.pattern)
    r.name === nothing || print(io, " (", r.name, ")")
    isempty(r.parameters) || print(io, " <", join(r.parameters, ", "), ">")
    isempty(r.access) || print(io, " [", join(r.access, "; "), "]")
    r.other_layers == 0 || print(io, " +", r.other_layers, " other middleware")
    cap = r.max_body_bytes
    cap === nothing || print(io, cap == 0 ? " (no body cap)" : " (body up to $cap bytes)")
    r.stream_body && print(io, " (streamed body)")
    isempty(r.returns) || print(io, " -> ", join((string(s, " ", T) for (s, T) in r.returns), ", "))
    return nothing
end

"""
    Nitro.describe_guard(guard) -> String

What [`Nitro.describe`](@ref Nitro.Core.Describe.describe) says a guard of your own asks for. The
default is `"custom guard"`. Add a method for the guard's type to say more:

```julia
owns_order(req::Request) = ...                                   # the guard
Nitro.describe_guard(::typeof(owns_order)) = "owner of the order"
```

The text is shown to whoever reads the description, so keep secrets out of it. Public, not exported.
"""
describe_guard(@nospecialize(guard)) = "custom guard"

"""
    Nitro.describe(app::App) -> Vector{Nitro.RouteInfo}

What `app`'s routes are, in the order they were registered: method, pattern, name, what the handler
says it is for, what it binds from the request, what a caller must satisfy to reach it, and what it
declares it answers (`path(…; returns = …)`).

```julia
julia> Nitro.describe(app)
3-element Vector{Nitro.Core.Describe.RouteInfo}:
 GET+HEAD /api/orders/{id} (order-detail) <path id::Int64, query lang::String?> [authentication: bearer token]
 DELETE /api/orders/{id} <path id::Int64> [authentication: bearer token; claim: role is admin]
 GET+HEAD /health
```

It is built from what was registered each time it is called, and nothing is served. Read it as what
the routes declare, not as proof of who can reach them:

- **The middleware given to `serve(middleware = …)` is not in it.** Authentication installed there
  covers every route, and no route's `access` shows it.
- **Middleware Nitro does not know is counted, not described** (`other_layers`). Your own
  authentication layer is one of these.
- **A handler that reads the request itself is not looked into.** `getquery(req)` or `getjson(req)` in
  a handler adds no parameter; `body` is then `:unknown`.
- **Static mounts are not listed**: `staticfiles`, `spafiles` and `dynamicfiles` register files, not
  routes you declared.

A `GET` route answers `HEAD` too, which is its `head` field, unless the app has a `HEAD` route of its
own there, which is then listed. A `WEBSOCKET` route is listed as `"WEBSOCKET"`. A route registered
again with the same method and path replaces the earlier one, as in the router.

No secret is in the result: of an auth middleware it says only which kind it is, never its validator,
key or cookie name, and of a parameter's default only that there is one. A claim value that is not a string, a symbol, a number or a `Bool` is shown as
its type's name. Role names and allowed key ids are shown.

Public, not exported.
"""
function describe(app::App)::Vector{RouteInfo}
    service = app.service
    table = service.route_table
    records = Base.lock(table.lock) do
        sort!(reduce(vcat, values(table.records); init = RouteRecord[]); by = r -> r.order)
    end
    heads = Base.lock(() -> copy(service.head_routes), service.head_routes_lock)
    return RouteInfo[_route_info(r, r.method == GET && get(heads, r.shape, :none) === :auto) for r in records]
end

function _route_info(record::RouteRecord, head::Bool)
    definition = record.definition
    access, other = AccessRule[], 0
    for layer in something(definition.middleware, ())
        layer isa LifecycleMiddleware && (layer = layer.middleware)
        rules = _access_rules(layer)
        rules === nothing ? (other += 1) : append!(access, rules)
    end
    parameters, body = _parameters(record, access)
    return RouteInfo(record.method, record.pattern, definition.name, _handler_doc(definition.handler),
                     access, other, parameters, body, head, definition.max_body_bytes, definition.stream_body,
                     copy(definition.returns))
end

# What the handler binds, read the way registration read it. A `Claims{T}` is pushed on `access`.
function _parameters(record::RouteRecord, access::Vector{AccessRule})
    definition = record.definition
    options = RouteOptions(definition.cookie_names, definition.claims_unauthorized, definition.claims_denied,
                           definition.max_body_bytes, definition.stream_body)
    details = parse_func_params(record.pattern, definition.handler; type_hints = definition.type_hints, options)
    out = ParameterInfo[]
    for p in details.info.sig
        T = p.type
        name = String(p.name)
        if T <: Context || T <: Session
            continue
        elseif T <: Claims
            push!(access, AccessRule(:claims, string("verified token claims as ", extracttype(T))))
        elseif T <: Cookie
            # An absent cookie binds `nothing` as the payload, so it is never required.
            push!(out, ParameterInfo(_cookie_name(p, options, name), :cookie, extracttype(T), false, false))
        elseif T <: Union{Path, Query, Header}
            _push_fields!(out, name, T <: Path ? :path : T <: Query ? :query : :header, extracttype(T))
        elseif T <: Extractor
            payload = extracttype(T)
            push!(out, ParameterInfo(name, _body_source(T), payload, !(payload <: Vector{FormFile}), false))
        elseif p.name in details.pathnames
            push!(out, ParameterInfo(name, :path, T, true, p.hasdefault))
        else
            push!(out, ParameterInfo(name, :query, T, !p.hasdefault, p.hasdefault))
        end
    end
    body = any(p -> p.source in _BODY_SOURCES, out) ? :declared :
           record.method == WEBSOCKET ? :none :
           any(p -> p.source === :custom, out) || _receives_request(definition.handler) ? :unknown : :none
    return out, body
end

function _push_fields!(out::Vector{ParameterInfo}, name::String, source::Symbol, @nospecialize(T))
    _has_fields(T) || return push!(out, ParameterInfo(name, source, T, false, false))
    for f in describe_fields(T, source)
        push!(out, ParameterInfo(f.name, source, f.type, f.required, f.has_default, T, f.field))
    end
    return out
end

const _BODY_SOURCES = (:json, :json_fragment, :form, :multipart, :files, :text)
_body_source(@nospecialize(T)) =
    T <: Json ? :json : T <: JsonFragment ? :json_fragment : T <: Form ? :form :
    T <: MultipartForm ? :multipart : T <: Files ? :files : T <: Body ? :text : :custom

# Whether a request can reach the handler's own code: as its first argument, unless every method of
# that arity leaves it unnamed (`h(_, id)`, `h(::Request)`), or as the `request` keyword.
function _receives_request(handler::Function)
    ms = collect(methods(handler))
    any(m -> :request in Base.kwarg_decl(m), ms) && return true
    arity = maximum(m -> m.nargs, ms)
    return arity > 1 && any(m -> m.nargs == arity && Base.method_argnames(m)[2] !== Symbol("#unused#"), ms)
end

# A struct bound field by field, as opposed to a scalar, a dictionary or an array.
_has_fields(@nospecialize(T)) =
    T isa DataType && isconcretetype(T) && isstructtype(T) && T !== FormFile && !(T <: Union{AbstractDict, AbstractArray, Tuple}) &&
    _SU.structlike(_SU.DefaultStyle(), T) && fieldcount(T) > 0

"""
    Nitro.describe_fields(T, source::Symbol; nested = false) -> Vector{Nitro.FieldInfo}

The fields a request binds when `source` is read as a `T`: the name the client sends, the type, and
whether it can be left out. `source` is that of a [`Nitro.ParameterInfo`](@ref Nitro.Core.Describe.ParameterInfo).
It is empty for a type that is not bound field by field: a number, a `Date`, a `Dict`, a `Vector`.

```julia
@kwdef struct NewOrder
    item::String
    count::Int = 1
    note::Union{String, Nothing}
end

julia> Nitro.describe_fields(NewOrder, :json)
3-element Vector{Nitro.Core.Describe.FieldInfo}:
 item::String
 count::Int64?
 note::Union{Nothing, String}?
```

A field can be left out when the struct declares a default for it or its type admits `nothing` (or
`missing`, except in a multipart form). Two rules depend on the source:

- **A JSON rename is honored in JSON only**: `StructUtils` field tags change the name in `:json`, and
  an ignored field is not listed. `Query{T}`, `Form{T}` and the others use the field's own name.
- **A `@kwdef` default does not apply everywhere in a JSON body.** It does in the body's own struct, and in a `@kwdef`
  struct that is a field of one or is inside a `Vector`, a `Dict` or a `Union` with `Nothing` or `Missing`, at any depth.
  The JSON parser builds a plain struct and everything in it, and there a field with no value is refused. Pass
  `nested = true` for a struct reached that way: when the field's own `nested` says so, or through any other container
  or `Union`. A `:json_fragment` is walked by Nitro, plain structs included, except one inside a `Vector` that holds no
  `@kwdef` struct.

A type with its own `StructUtils` construction (`make`, `lift`) binds as that code decides, and Nitro cannot see it
here. Public, not exported.
"""
function describe_fields(::Type{T}, source::Symbol; nested::Bool = false)::Vector{FieldInfo} where {T}
    source in (:path, :query, :header, :json, :json_fragment, :form, :multipart) || throw(ArgumentError(
        "describe_fields: `$(repr(source))` is not a source that binds a struct field by field"))
    _has_fields(T) || return FieldInfo[]
    parsed_as_json = source === :json || (source === :json_fragment && nested)
    by_keyword = !nested && (parsed_as_json ? binds_by_keyword(T) : kw_constructible(T))
    parsed_as_json && !by_keyword && return _parser_fields(T, source)
    needed = by_keyword ? required_keywords(T) : fieldnames(T)
    out = FieldInfo[]
    for name in fieldnames(T)
        FT = fieldtype(T, name)
        has_default = by_keyword && name ∉ needed
        optional = has_default || Nothing <: FT || (Missing <: FT && source !== :multipart)
        push!(out, FieldInfo(String(name), name, FT, !optional, has_default, false))
    end
    return out
end

# What JSON.jl itself builds: field tags rename or ignore, and only a `StructUtils` default counts.
function _parser_fields(@nospecialize(T), source::Symbol)
    style = _SU.DefaultStyle()
    tags, defaults, noarg = _SU.fieldtags(style, T), _SU.fielddefaults(style, T), _SU.noarg(style, T)
    out = FieldInfo[]
    for name in fieldnames(T)
        tag = get(tags, name, (;))
        # `Json{T}` parses under JSON.jl's style, which reads the tags under `json` when there are any.
        source === :json && (tag = get(tag, :json, tag))
        get(tag, :ignore, false) && continue
        FT = fieldtype(T, name)
        has_default = haskey(defaults, name)
        optional = has_default || noarg || Nothing <: FT || Missing <: FT
        push!(out, FieldInfo(String(get(tag, :name, name)), name, FT, !optional, has_default, true))
    end
    return out
end

# The rules a middleware layer enforces, or `nothing` for one Nitro does not know.
_access_rules(@nospecialize(layer)) = nothing
_access_rules(layer::BearerLayer) = (AccessRule(:authentication,
    lowercase(layer.header) == "authorization" && lowercase(layer.scheme) == "bearer" ? "bearer token" :
    "$(isempty(layer.scheme) ? "" : layer.scheme * " ")token in the $(layer.header) header"),)
_access_rules(::CookieAuthLayer) = (AccessRule(:authentication, "auth cookie"),)
_access_rules(layer::GuardLayer) = AccessRule[_guard_rule(g) for g in layer.guards]

_guard_rule(@nospecialize(guard)) = AccessRule(:custom, String(describe_guard(guard)))
_guard_rule(::LoginGuard) = AccessRule(:login, "logged-in user")
_guard_rule(guard::KidGuard) = AccessRule(:kid, join(sort!(collect(guard.allowed)), ", "))
_guard_rule(guard::ClaimGuard) = AccessRule(:claim, string(guard.claim,
    guard.matches === _claim_contains ? " contains " : " is ", _claim_text(guard.value)))

# A claim value is any object the app chose. Only plain values are printed.
_claim_text(value::Union{AbstractString, Symbol, Number}) = string(value)
_claim_text(value) = string("a ", nameof(typeof(value)))

# The docstring as it was written, read from the handler's own module. Not `Base.Docs.doc`, which
# answers a sentence of its own for a function with no docstring and renders Markdown.
function _handler_doc(handler::Function)::Union{Nothing, String}
    name = nameof(handler)
    startswith(String(name), "#") && return nothing
    meta = Base.Docs.meta(parentmodule(handler); autoinit = false)
    meta === nothing && return nothing
    docs = get(meta, Base.Docs.Binding(parentmodule(handler), name), nothing)
    docs === nothing && return nothing
    parts = String[strip(join(docs.docs[sig].text)) for sig in docs.order]
    filter!(!isempty, parts)
    return isempty(parts) ? nothing : join(parts, "\n\n")
end

end # module Describe
