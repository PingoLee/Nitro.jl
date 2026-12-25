module Routing

"""
Django-style centralized URL dispatch for Nitro/Nitro.

Provides `path()`, `urlpatterns()`, and `include_routes()` for centralized,
declarative route definition with typed path converters.

## Example

```julia
using Nitro

# Define handlers
function list_users(req)
    Res.json(Dict("users" => []))
end

function get_user(req, id::Int)
    Res.json(Dict("id" => id))
end

# Register routes
urlpatterns(CONTEXT[], "/api/v1",
    path("/users", list_users, method=GET),
    path("/users/<int:id>", get_user, method=GET),
)
```
"""

import URIs
using UUIDs: UUID

using ..AppContext: App
using ..Types: Nullable, RouteDefinition, RouteRecord, NamedRoute
using ..Util: join_url_path, parseparam, _canonical_route, _check_denial_factory, _claims_function
using ..Cookies: _validate_cookie_name
using ..Errors: is_unrecoverable
using ..RouterHOF: genkey, process_middleware, publish_route_middleware!, _has_layers

export path, urlpatterns, include_routes, convert_django_path

const ROUTE_PARAM_REGEX = r"{(\w+)}"

# ─── Path Converter Registry ─────────────────────────────────────────

const CONVERTERS = Dict{String, Type}(
    "int"   => Int,
    "str"   => String,
    "float" => Float64,
    "bool"  => Bool,
    "uuid"  => UUID,
)

# ─── Path Converter Parser ───────────────────────────────────────────

"""
    convert_django_path(pattern::String) -> (nitro_path, type_hints)

Convert a Django-style path pattern (`<int:id>`) into Nitro's `{id}` format,
returning the converted path and a `Dict{Symbol,Type}` of type hints.
"""
function convert_django_path(pattern::String)
    type_hints = Dict{Symbol, Type}()
    converter_regex = r"<(\w+):(\w+)>"
    
    nitro_path = replace(pattern, converter_regex => function(match)
        m = Base.match(converter_regex, match)
        converter_name = m.captures[1]
        param_name = m.captures[2]
        
        if haskey(CONVERTERS, converter_name)
            type_hints[Symbol(param_name)] = CONVERTERS[converter_name]
        else
            throw(ArgumentError(
                "Unknown path converter: '$converter_name'. " *
                "Available: $(join(keys(CONVERTERS), ", "))"
            ))
        end
        
        return "{$param_name}"
    end)
    
    return (nitro_path, type_hints)
end

# ─── path() — Define a single route ──────────────────────────────────

"""
    path(pattern, handler; method="GET", methods=nothing, name=nothing, middleware=nothing,
         max_body_bytes=nothing, stream_body=false, returns=nothing)

Define a single route using Django-style path syntax.

Path converters: `<int:name>`, `<str:name>`, `<float:name>`, `<bool:name>`, `<uuid:name>`.

A `"GET"` route also answers `HEAD` through the same handler and middleware, unless a `HEAD` route
is registered explicitly for the same path. That route wins whatever the registration order.

`middleware` runs top-down in list order, after global middleware and the middleware of any
[`include_routes`](@ref) group the route is in, so authenticate
before you authorize: `middleware = [BearerAuth(validator), GuardMiddleware(login_required())]`.

`cookie_names` maps a `Cookie{T}` or `Session{T}` parameter to the cookie it reads, for a name that
is not the default: a `Cookie{T}` parameter reads the cookie named after it, and a `Session{T}`
parameter the session id in the cookie `"session"`. A cookie name that is not a Julia identifier
needs it:

```julia
prefs(req, theme::Cookie{String}) = Res.json(Dict("theme" => something(theme.value, "light")))
path("/prefs", prefs; cookie_names = (theme = "ui-theme",))
```

A name in `cookie_names` that matches no `Cookie` or `Session` parameter of the handler is refused
when the route is registered.

`claims_unauthorized` and `claims_denied` replace, for this route, the
[`App`](@ref Nitro.Core.AppContext.App)'s denial factories of its
[`Claims`](@ref Nitro.Core.Extractors.Claims) parameters: each a function
`(req, reason) -> Response`. One left out falls back to the `App`'s. (A parameter default
that carries its own, `c = Claims(T; denied = …)`, is refused at registration.)

`max_body_bytes` is this route's request-body cap, in place of the one
[`serve`](@ref Nitro.serve) applies to every route, higher or lower; `0` means no cap (#1026). `nothing`, the
default, keeps the server's. The server picks it from the request line and headers, so a declared
length over the cap is answered `413` before any of the body is read:

```julia
path("/exports", upload; method = "POST", max_body_bytes = 512 * 1024^2)
```

- It is chosen **before any middleware runs**, authentication included, so a higher cap lets a client
  that has not logged in send that much, held in memory. Set `serve(max_concurrent_requests = …)`
  with it.
- The path the client sent decides, canonicalized and with `serve`'s `prefix` removed. Middleware
  that rewrites `req.target` afterwards does not change the cap. A request that matches no route
  gets the server's.
- A `GET` route's cap covers the `HEAD` it answers. A `WEBSOCKET` route takes none: its handshake
  has no body.
- Whether any route has a cap is settled when the server starts. If none had, one registered while
  it runs applies from the next start, and a warning says so.
- `internalrequest` reads no body from a connection, so no cap applies there.

`stream_body = true` makes the handler read the body, not the server: a large upload is never held
in memory, and a client that a guard refuses has not sent it (#1026).

```julia
path("/exports", upload; method = "POST", stream_body = true, max_body_bytes = 2 * 1024^3,
     middleware = [GuardMiddleware(login_required())])
```

- The middleware runs first. The body is read when something asks for it: `multipart(req)`,
  `getfiles`, `getpost`, a `Files{…}` or a `MultipartForm{T}` parameter. A client that
  sent `Expect: 100-continue` is told to go on only then.
- `multipart/form-data` only. `text`, `json`, `binary` and `formdata` throw, and `req.body` is
  undefined. A `Json`, `JsonFragment`, `Form` or `Body` parameter is refused when the route is
  registered, and so is a `WEBSOCKET` route.
- A file over 1 MiB is held on disk, in `serve(spool_dir = …)`, and **removed when the request ends**:
  `mv` it to keep it. See [`FormFile`](@ref).
- The text fields and the small files share 8 MiB of memory, of which files take at most 6. Past that a
  file goes to disk whatever its size, and a text field over the 8 MiB is refused with `413`.
- A body the handler did not read to its end closes the connection.
- `CSRFMiddleware` takes the token from its header only.
- As for `max_body_bytes`, the path the client sent decides, and a route registered while the server
  runs may need a restart (a warning says so).

`returns` declares the JSON the route answers, for [`Nitro.describe`](@ref Nitro.Core.Describe.describe) and
the OpenAPI document (#1141). A type is the body of a `200`; a pair gives the status, and a tuple or
vector of pairs several. `Nothing` means no body:

```julia
path("/orders/<int:id>", show_order; returns = Order)
path("/orders", create_order; method = "POST", returns = 201 => Order)
path("/orders/<int:id>", delete_order; method = "DELETE", returns = (204 => Nothing, 409 => Conflict))
```

- **It is a declaration. Nitro does not check it while serving**, and a request costs the same with it.
- It covers JSON bodies only, and every method of the route.
- Refused here: a status outside 200-599, a status given twice, something that is not a type, a body on
  a `204` or `304` (HTTP allows none), and any `returns` on a `WEBSOCKET` route.
"""
function path(pattern::String, @nospecialize(handler::Function);   # else each handler compiles this body again (#1181)
    method::String = "GET",
    methods::Nullable{Vector{String}} = nothing,
    name::Nullable{String} = nothing,
    middleware::Nullable{Vector} = nothing,
    cookie_names::NamedTuple = NamedTuple(),
    claims_unauthorized = nothing,
    claims_denied = nothing,
    max_body_bytes = nothing,
    stream_body::Bool = false,
    returns = nothing)

    nitro_path, type_hints = convert_django_path(pattern)
    http_methods = !isnothing(methods) ? methods : [method]
    body_cap = _route_body_cap(max_body_bytes)
    body_cap === nothing || !any(m -> uppercase(m) == "WEBSOCKET", http_methods) || throw(ArgumentError(
        "path(\"$pattern\"; max_body_bytes = …) is on a WEBSOCKET route, whose handshake has no body. " *
        "`Nitro.WebSocket` caps each message it receives on its own."))
    stream_body && any(m -> uppercase(m) == "WEBSOCKET", http_methods) && throw(ArgumentError(
        "path(\"$pattern\"; stream_body = true) is on a WEBSOCKET route, whose handshake has no body."))
    returns === nothing || !any(m -> uppercase(m) == "WEBSOCKET", http_methods) || throw(ArgumentError(
        "path(\"$pattern\"; returns = …) is on a WEBSOCKET route, which answers no JSON body."))

    return RouteDefinition(;
        pattern = nitro_path, handler, methods = http_methods, name, middleware, type_hints,
        cookie_names = _cookie_names(cookie_names),
        claims_unauthorized = _route_factory(claims_unauthorized, :claims_unauthorized),
        claims_denied = _route_factory(claims_denied, :claims_denied), max_body_bytes = body_cap, stream_body,
        returns = _route_returns(returns))
end

# `path(max_body_bytes = n)`, checked where the route is declared: `nothing` for the server's cap,
# else an integer of bytes, `0` for none. A `Bool` is an `Integer` in Julia and never a size.
_route_body_cap(::Nothing) = nothing
function _route_body_cap(n)::Int64
    (n isa Integer && !(n isa Bool) && 0 <= n <= typemax(Int64)) || throw(ArgumentError(
        "`max_body_bytes` of a route must be an integer >= 0 bytes (0 = no cap) or `nothing` for the " *
        "server's, got $(repr(n))"))
    return Int64(n)
end

# `path(returns = …)` as the pairs `RouteDefinition` holds, by status.
_route_returns(::Nothing) = Pair{Int, Type}[]
_route_returns(T::Type) = _route_returns((200 => T,))
_route_returns(p::Pair) = _route_returns((p,))
_route_returns(x) = throw(ArgumentError(
    "`returns` of a route must be a type, a `status => type` pair, or a tuple or vector of pairs, got a $(typeof(x))"))
function _route_returns(declared::Union{Tuple, AbstractVector})
    out = Pair{Int, Type}[]
    for p in declared
        p isa Pair || throw(ArgumentError("`returns` of a route: expected a `status => type` pair, got a $(typeof(p))"))
        status, T = p
        (status isa Integer && 200 <= status <= 599) || throw(ArgumentError(
            "`returns` of a route: a status must be an integer from 200 to 599, got $(repr(status))"))
        T isa Type || throw(ArgumentError("`returns` of a route: $status must be given a type, got a $(typeof(T))"))
        status in (204, 304) && T !== Nothing && throw(ArgumentError(
            "`returns` of a route: a $status has no body, so declare `$status => Nothing`"))
        any(q -> first(q) == status, out) && throw(ArgumentError("`returns` of a route: $status is declared twice"))
        push!(out, Int(status) => T)
    end
    return sort!(out; by = first)
end

# `cookie_names = (theme = "ui-theme",)` as the map `RouteDefinition` holds. Each value must be a
# cookie name a client can send, checked here so a typo fails where the route is declared.
function _cookie_names(names::NamedTuple)::Dict{Symbol, String}
    out = Dict{Symbol, String}()
    for (param, cookie) in pairs(names)
        cookie isa AbstractString || throw(ArgumentError(
            "cookie_names: the cookie name for parameter '$param' must be a String, got $(typeof(cookie))"))
        out[param] = try
            _validate_cookie_name(String(cookie))
        catch e
            e isa ArgumentError || rethrow()
            throw(ArgumentError("cookie_names: the cookie name for parameter '$param' is not valid: $(e.msg)"))
        end
    end
    return out
end

_route_factory(::Nothing, ::Symbol) = nothing
_route_factory(f, keyword::Symbol) = _check_denial_factory(_claims_function(f, keyword), keyword)

# ─── urlpatterns() — Group routes under a prefix ─────────────────────

# Documented on the public `Nitro.urlpatterns` (src/methods.jl), which shadows this one (#186).
function urlpatterns(ctx::App, prefix::String, routes::RouteDefinition...)
    for route_def in routes
        register_route(ctx, prefix, route_def)
    end
end

function urlpatterns(ctx::App, prefix::String, routes::Vector{RouteDefinition})
    for route_def in routes
        register_route(ctx, prefix, route_def)
    end
end

# ─── include_routes() — Modular route inclusion ──────────────────────

"""
    include_routes(prefix, routes; middleware = nothing) -> Vector{RouteDefinition}

Prepend a sub-prefix to each route for modular URL inclusion.

`middleware` is the group's own list (#439). It runs on every route in the group, ahead of the
route's own `middleware`, so a request meets `serve`'s global list, then the group's, then the
route's, each top-down:

```julia
browser = include_routes("", [
    path("/login", login_form, method = "GET"),
    path("/login", login, method = "POST"),
]; middleware = [SessionMiddleware(store = store), CSRFMiddleware(secret)])

api = include_routes("/api", [
    path("/products", list_products, method = "GET"),
]; middleware = [BearerAuth(validator)])

urlpatterns(app, "", vcat(browser, api))
```

Groups nest: an outer `include_routes` puts its list ahead of the inner one's. Every route shares
the same middleware *instances*, so one `SessionMiddleware` keeps one store and one janitor, and
is registered with `serve`'s lifecycle once.

Group middleware runs only on a request that matched one of the group's routes. A `404` or `405`
never reaches it, so keep layers that must see every request, such as rate limiting or access
logging, in `serve(middleware = ...)`.
"""
function include_routes(prefix::String, routes::Vector{RouteDefinition};
                        middleware::Nullable{Vector} = nothing)
    return [
        RouteDefinition(;
            pattern = join_url_path(prefix, r.pattern),
            r.handler, r.methods, r.name, middleware = _group_middleware(middleware, r.middleware),
            r.type_hints, r.cookie_names, r.claims_unauthorized, r.claims_denied, r.max_body_bytes,
            r.stream_body, r.returns
        )
        for r in routes
    ]
end

function include_routes(prefix::String, routes::RouteDefinition...;
                        middleware::Nullable{Vector} = nothing)
    return include_routes(prefix, collect(routes); middleware)
end

# The group's layers ahead of the route's own. An empty group leaves the route's list exactly as it
# was, `nothing` included: `register_route` publishes nothing for a route with no layers, which
# keeps `compose`'s app-wide no-middleware fast path alive. A fresh vector per route, so no two
# routes share a list one of them could mutate -- the middleware INSTANCES are shared on purpose.
function _group_middleware(group::Nullable{Vector}, own::Nullable{Vector})::Nullable{Vector}
    (group === nothing || isempty(group)) && return own
    return own === nothing ? collect(Any, group) : vcat(collect(Any, group), own)
end


function register_named_route!(ctx::App, name::String, full_path::String,
                               type_hints::Dict{Symbol, Type} = Dict{Symbol, Type}())
    route = NamedRoute(full_path, copy(type_hints), split_route_pattern(full_path)...)
    return Base.lock(ctx.service.named_routes_lock) do
        existing = get(ctx.service.named_routes, name, nothing)
        if isnothing(existing)
            ctx.service.named_routes[name] = route
        elseif existing.path != full_path
            throw(ArgumentError(
                "Duplicate route name: '$name' is already registered for '$(existing.path)'"
            ))
        elseif existing != route
            # Same path, different converters (`<int:id>` for GET, `{id}` for POST): `url` could
            # not know which rule a value must satisfy, so one name cannot reverse both.
            throw(ArgumentError(
                "Duplicate route name: '$name' is already registered for '$full_path' " *
                "with different path converters"
            ))
        end

        return full_path
    end
end

"""
    check_route_value(pattern, param_name, raw, type_hints)

Refuse a value `url` must not substitute into `pattern` (#328), with the rule Django's `reverse()`
applies: a value the route itself would not accept.

- `""`, `"."` and `".."` are never a path segment. `/`, `?` and `#` are percent-escaped, but these
  pass through escaping unchanged: an empty value at the front would turn `/{org}/{page}` into
  `//evil.example`, a scheme-relative URL and so an open redirect once handed to `Res.redirect`,
  and `..` would produce a dot-segment that a client or proxy resolves away.
- Under a converter (`<int:id>`), the value must parse through `parseparam` as the converter's
  type — the parser the router binds that segment with. It is the *converter* that is checked,
  not the handler's annotation: a handler that narrows `<int:id>` to `id::UInt8`, or types a
  converter-less `{id}` as `Int`, can still answer a URL `url` built with a 400. A plain
  `{param}` has no converter, so only the first rule applies.

The value is left out of the message, as `parseparam`'s own errors leave it out.
"""
function check_route_value(pattern::String, param_name::Union{Symbol, AbstractString}, raw::String,
                           type_hints::Dict{Symbol, Type})
    if raw in ("", ".", "..")
        throw(ArgumentError(
            "Route parameter '$param_name' for route '$pattern' cannot be empty, '.' or '..'"
        ))
    end

    T = get(type_hints, Symbol(param_name), String)
    T === String && return nothing
    try
        parseparam(T, raw)
    catch e
        is_unrecoverable(e) && rethrow()
        throw(ArgumentError(
            "Route parameter '$param_name' for route '$pattern' does not match its $(nameof(T)) converter"
        ))
    end
    return nothing
end

# `pattern` split around its `{param}` placeholders, once, when the name registers (#557):
# `literals[i]` precedes `params[i]` and `literals[end]` follows the last one.
function split_route_pattern(pattern::String)
    literals = String[]
    params = Symbol[]
    from = 1
    for m in eachmatch(ROUTE_PARAM_REGEX, pattern)
        push!(literals, pattern[from:prevind(pattern, m.offset)])
        push!(params, Symbol(m.captures[1]::SubString{String}))
        from = m.offset + ncodeunits(m.match)
    end
    push!(literals, pattern[from:end])
    return literals, params
end

function build_named_route(route::NamedRoute, kwargs)
    pattern = route.path
    io = IOBuffer(; sizehint = ncodeunits(pattern) + 16)
    for (i, param_name) in pairs(route.params)
        write(io, route.literals[i])
        if !haskey(kwargs, param_name)
            throw(ArgumentError("Missing route parameter '$param_name' for route '$pattern'"))
        end

        # `string` hands any AbstractString back as is (an InlineString, a LazyString), and the
        # check takes a `String`.
        raw = convert(String, string(kwargs[param_name]))::String
        check_route_value(pattern, param_name, raw, route.type_hints)
        write(io, URIs.escapeuri(raw))
    end
    write(io, route.literals[end])

    # Checked once every placeholder is filled: a missing value outranks an extra one.
    for key in keys(kwargs)
        key in route.params || throw_unknown_route_params(pattern, route.params, kwargs)
    end

    return String(take!(io))
end

@noinline function throw_unknown_route_params(pattern::String, params::Vector{Symbol}, kwargs)
    extra_params = sort!([string(key) for key in keys(kwargs) if !(key in params)])
    throw(ArgumentError(
        "Unknown route parameters for route '$pattern': $(join(extra_params, ", "))"
    ))
end

"""
    url(ctx, name; kwargs...)

Build a URL path for a named route by substituting `{param}` placeholders from
the registered route pattern. Each value is checked by `check_route_value` first.
"""
function url(ctx::App, name::String; kwargs...)
    route = Base.lock(ctx.service.named_routes_lock) do
        get(ctx.service.named_routes, name, nothing)
    end

    if isnothing(route)
        throw(ArgumentError("Unknown route name: '$name'"))
    end

    return build_named_route(route, kwargs)
end


# ─── Internal: Register a single RouteDefinition ─────────────────────

"""
Register a single RouteDefinition by calling the parent Core.register().
We use `parentmodule` to late-bind to the `register` function, avoiding
circular dependency issues at include-time.
"""
function register_route(ctx::App, prefix::String, route_def::RouteDefinition)
    # Canonical BEFORE any key is built from it (#351): the router registers the canonical
    # spelling, and `compose` reads the route middleware back by the route it matched.
    full_path = _canonical_route(join_url_path(prefix, route_def.pattern))

    if !isnothing(route_def.name)
        register_named_route!(ctx, route_def.name, full_path, route_def.type_hints)
    end
    
    # Set up per-route middleware if defined.
    #
    # `!isempty` matters as much as `!isnothing`: publishing a `(nothing, Function[])` entry for
    # `middleware=[]` contributes zero layers but makes `custommiddleware` permanently non-empty,
    # which disables `compose`'s per-request emptiness fast path for the WHOLE application —
    # every request would then pay a chain-cache lookup for nothing. `middleware=[]` means "this
    # route adds none of its own", which is indistinguishable from omitting the kwarg.
    if _has_layers(route_def.middleware)
        processed_mw = process_middleware(ctx, route_def.middleware)
        for method in route_def.methods
            key = genkey(method, full_path)
            publish_route_middleware!(ctx, key, (nothing, processed_mw))
        end
    end
    
    # Call Core.register via the parent module
    core = parentmodule(Routing)
    for method in route_def.methods
        core.register(ctx, method, full_path, route_def.handler; type_hints=route_def.type_hints,
                      options = core.RouteOptions(route_def.cookie_names, route_def.claims_unauthorized,
                                                  route_def.claims_denied, route_def.max_body_bytes,
                                                  route_def.stream_body))
        _record_route!(ctx, core, method, full_path, route_def)
    end
end

# Keep the definition for `Nitro.describe` (#1102), once the router has the route. The table follows
# the route tree's rule for which leaf a registration replaces (`_insert_route!`): the first one on
# that shape with the same method, or with `"*"`. A `WEBSOCKET` route is a `GET` leaf there.
function _record_route!(ctx::App, core::Module, method::String, full_path::String, route_def::RouteDefinition)
    shape = core._route_shape(full_path)::String
    leaf_method(m) = get(core.METHOD_ALIASES, m, m)
    definition = route_def.middleware === nothing ? route_def :
        RouteDefinition(; route_def.pattern, route_def.handler, route_def.methods, route_def.name,
                        middleware = copy(route_def.middleware), route_def.type_hints,
                        route_def.cookie_names, route_def.claims_unauthorized, route_def.claims_denied,
                        route_def.max_body_bytes, route_def.stream_body, route_def.returns)
    table = ctx.service.route_table
    Base.lock(table.lock) do
        records = get!(Vector{RouteRecord}, table.records, shape)
        replaced = findfirst(r -> r.method == "*" || leaf_method(r.method) == leaf_method(method), records)
        record = RouteRecord(method, full_path, shape, table.count += 1, definition)
        replaced === nothing ? push!(records, record) : (records[replaced] = record)
    end
    return nothing
end


end # module Routing
