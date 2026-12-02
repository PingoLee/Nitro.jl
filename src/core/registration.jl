# ── Route registration ──────────────────────────────────────────────────────────
# Handler introspection and `HTTP.register!` wiring for `path()`/`urlpatterns()`.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

function parse_route(::String, route::String)::String
    return route
end

function parse_route(http_method::String, router::OuterRouter)::String
    inner_router::InnerRouter = router()
    return inner_router(http_method)
end

function parse_route(http_method::String, router::InnerRouter)::String
    return router(http_method)
end

function pathparam_type(route::String, param::Param, type_hints::Dict{Symbol, Type})::Type
    hinted_type = get(type_hints, param.name, nothing)

    if isnothing(hinted_type)
        return param.type
    elseif param.type == Any
        return hinted_type
    elseif param.type <: hinted_type || hinted_type <: param.type
        return Reflection.select_type(param.type, hinted_type)
    elseif hinted_type == Int && param.type <: Integer && param.type != Bool
        return param.type
    elseif hinted_type == Float64 && param.type <: AbstractFloat
        return param.type
    elseif hinted_type == String && param.type <: AbstractString
        return param.type
    else
        throw(ArgumentError(
            "Path parameter $(param.name) uses route converter type $(hinted_type), " *
            "but the handler declares $(param.type) for route: $route"
        ))
    end
end

function merge_pathparam_type_hints(route::String, info::NamedTuple, route_params::Vector{Symbol}, type_hints::Dict{Symbol, Type})
    if isempty(route_params) || isempty(type_hints)
        return info
    end

    route_param_names = Set(route_params)

    function resolve_param(param::Param)
        if !(param.name in route_param_names)
            return param
        end

        resolved_type = pathparam_type(route, param, type_hints)
        if resolved_type == param.type
            return param
        end

        default_value = if !isnothing(param.default) && !(param.default isa resolved_type)
            convert(resolved_type, param.default)
        else
            param.default
        end

        return Param(
            name=param.name,
            type=resolved_type,
            default=default_value,
            hasdefault=param.hasdefault,
        )
    end

    args = [resolve_param(param) for param in info.args]
    sig = [resolve_param(param) for param in info.sig]
    sig_map = Dict{Symbol, Param}(param.name => param for param in sig)

    return (
        name=info.name,
        args=args,
        kwargs=info.kwargs,
        sig=sig,
        sig_map=sig_map,
    )
end

# The extractors that bind client input with Nitro's own parsers. `Session` reads a server-side
# store, `Files` binds `FormFile`s, `Context` is the app's own value, and a third-party extractor
# (`ProtoBuffer{T}`, whose generated `OneOf` carries a `name::Symbol`) binds with its own decoder --
# none of them turns a client string into a `Symbol` through Nitro, so none is checked. `Claims` is
# checked (#527): a token's claims are verified, but a verified token still carries whatever
# strings its holder got signed -- a `sub`, a name, a tenant -- so they are client-signed, not
# client-free.
const CLIENT_BOUND_EXTRACTOR = Union{Path, Query, Header, Json, JsonFragment, Form, Body, Cookie, MultipartForm, Claims}

"""
    refuse_client_symbols(route, param)

Throw an `ArgumentError` at registration when binding `param` from the request could build a
`Symbol` from a client string (#306). Julia never frees an interned `Symbol`, so such a parameter
would let any client grow the process's memory for good, one request at a time.
"""
function refuse_client_symbols(route::String, param::Param)
    # `Context{T}` is not an `Extractor`; its `T` is the app's own config, never bound from input.
    param.type <: Context && return nothing
    T = if param.type <: Extractor
        param.type <: CLIENT_BOUND_EXTRACTOR || return nothing
        extracttype(param.type)
    else
        param.type
    end
    Util.BodyParsers.interns_client_strings(T) || return nothing
    throw(ArgumentError(
        "Parameter '$(param.name)' of route $route would build a Symbol from request input, " *
        "which Julia never frees (#306). Declare an @enum, or a String checked against an allow-list."))
end

"""
    refuse_json_body_type(route, param)

Throw an `ArgumentError` at registration when `param` is a `Body{T}` whose `T` is not bound from
the raw body text -- a struct or a container (#345). Such a `T` could only be bound by parsing the
body as JSON whatever its `Content-Type`, which accepts a cross-site `text/plain` request as
readily as the app's own JSON client. `Json{T}` binds the same value and requires the request to
declare JSON.
"""
function refuse_json_body_type(route::String, param::Param)
    param.type <: Body || return nothing
    T = extracttype(param.type)
    Util.BodyParsers.binds_from_text(T) && return nothing
    throw(ArgumentError(
        "Parameter '$(param.name)' of route $route is a Body{$T}, but Body{T} binds only the raw " *
        "body text (a String, a number, a Bool, an @enum, or a type with Base.parse) (#345). " *
        "Declare it Json{$T}, which requires a JSON Content-Type, or read raw bytes with binary(req)."))
end

"""
    refuse_unevaluable_extractor_defaults(route, info)

Throw an `ArgumentError` at registration when a handler parameter's default may build an
extractor, or the parameter is declared as one, but the default could not be evaluated -- it
threw, or it refers to another parameter (#423). Without it, the parameter would bind with no
default: an untyped one as a required query parameter named after the argument, so the route
answered 400 to every request; a typed one without the validator its default attached. A default
whose callee cannot be resolved may build one (`Reflection.builds_extractor`, #971).

A default whose conditional could not be followed at registration -- its condition is not
evaluable there or not a `Bool`, or it loops, or it holds a `try` -- is refused whatever it builds,
positional or keyword (#974): which branch it takes is unknown, so binding it any way would be a
guess, and binding it as a required parameter would be silent.
"""
function refuse_unevaluable_extractor_defaults(route::String, info)
    # `info.sig` holds the keywords too; `info.kwargs` is cut by `start` like the positionals.
    for param in info.sig
        failed = get(info.unevaluable, param.name, nothing)
        (isnothing(failed) || !failed.control_flow) && continue
        throw(ArgumentError(
            "The default of parameter '$(param.name)' of route $route could not be evaluated when " *
            "the route was registered: $(failed.message). A default is evaluated once, then, " *
            "following only the branches its conditions take, so its control flow must be " *
            "decidable at registration (#974)"))
    end
    for param in info.args
        failed = get(info.unevaluable, param.name, nothing)
        isnothing(failed) && continue
        (failed.builds_extractor || param.type <: Extractor) || continue
        throw(ArgumentError(
            "The default of parameter '$(param.name)' of route $route may build an extractor, but it " *
            "could not be evaluated when the route was registered (#423): $(failed.message)"))
    end
    return nothing
end

# The field names an extractor's `T` binds, or none for a type that has no definite fields.
# `fieldnames(Any)` throws, so `Body{Any}`/`Json{Any}` could not even be registered (#327).
bound_fieldnames(T) = isconcretetype(T) ? fieldnames(T) : ()

"""
    refuse_unmatched_cookie_names(route, info, cookie_names)

Throw an `ArgumentError` at registration for a `path(…; cookie_names = …)` entry that names no
`Cookie{T}` or `Session{T}` parameter of the handler (#988): a typo there would otherwise leave the
parameter reading its default cookie, silently. Also refused: an entry for a parameter whose
default already names its cookie (`Cookie("ui-theme", T)`), since the two would disagree.
"""
function refuse_unmatched_cookie_names(route::String, info, cookie_names::Dict{Symbol, String})
    isempty(cookie_names) && return nothing
    cookie_params = Symbol[p.name for p in info.args if p.type <: Cookie || p.type <: Session]
    for (name, cookie) in cookie_names
        if name ∉ cookie_params
            known = isempty(cookie_params) ? "it has none" :
                    "it has " * join(("`$p`" for p in cookie_params), ", ")
            throw(ArgumentError(
                "cookie_names of route $route maps '$name' to the cookie \"$cookie\", but '$name' " *
                "is not a Cookie{T} or Session{T} parameter of the handler ($known)"))
        end
        param = info.args[findfirst(p -> p.name === name, info.args)]
        d = param.default
        if param.hasdefault && (d isa Cookie || d isa Session) && !isempty(d.name)
            throw(ArgumentError(
                "Parameter '$name' of route $route names its cookie twice: its default reads " *
                "\"$(d.name)\" and cookie_names maps it to \"$cookie\". Keep cookie_names and " *
                "declare the parameter without a default, `$name::$(param.type)`"))
        end
    end
    return nothing
end

function parse_func_params(route::String, func::Function; type_hints::Dict{Symbol, Type}=Dict{Symbol, Type}(),
                           options::RouteOptions = RouteOptions())
    info = splitdef(func, start=2)
    refuse_unevaluable_extractor_defaults(route, info)

    hasBraces = r"({)|(})"
    route_params = Vector{Symbol}()
    for value in HTTP.URIs.splitpath(route)
        if contains(value, hasBraces)
            variable = replace(value, hasBraces => "") |> strip
            push!(route_params, Symbol(variable))
        end
    end

    info = merge_pathparam_type_hints(route, info, route_params, type_hints)

    pathnames = Vector{Symbol}()
    querynames = Vector{Symbol}()
    headernames = Vector{Symbol}()
    cookienames = Vector{Symbol}()
    bodynames = Vector{Symbol}()

    path_params = []
    query_params = []
    header_params = []
    cookie_params = []
    body_params = []

    for param in info.args
        refuse_client_symbols(route, param)
        refuse_json_body_type(route, param)
        if param.type <: Context
            continue
        elseif param.type <: Extractor
            innner_type = extracttype(param.type)
            if param.type <: Path
                append!(pathnames, bound_fieldnames(innner_type))
                push!(path_params, param)
            elseif param.type <: Query
                append!(querynames, bound_fieldnames(innner_type))
                push!(query_params, param)
            elseif param.type <: Header
                append!(headernames, bound_fieldnames(innner_type))
                push!(header_params, param)
            elseif param.type <: Session
                push!(cookienames, param.name)
                push!(cookie_params, param)
            elseif param.type <: Cookie
                push!(cookienames, param.name)
                push!(cookie_params, param)
            else
                append!(bodynames, bound_fieldnames(innner_type))
                push!(body_params, param)
            end
        elseif param.name in route_params
            push!(pathnames, param.name)
            push!(path_params, param)
        else
            push!(querynames, param.name)
            push!(query_params, param)
        end
    end

    refuse_unmatched_cookie_names(route, info, options.cookie_names)

    if !isempty(route_params)
        missing_params = [
            route_param
            for route_param in route_params
            if !any(path_param -> path_param == route_param, pathnames)
        ]
        if !isempty(missing_params)
            throw(ArgumentError("Your request handler is missing path parameters: {$(join(missing_params, ", "))} defined in this route: $route"))
        end
    end

    return (
        info=info, pathparams=path_params,
        pathnames=pathnames, queryparams=query_params,
        querynames=querynames, headers=header_params,
        headernames=headernames, cookies=cookie_params,
        cookienames=cookienames, bodyargs=body_params,
        bodynames=bodynames, options=options,
    )
end

function register(ctx::App, httpmethod::String, route::Union{String,HOFRouter}, func::Function; type_hints::Dict{Symbol, Type}=Dict{Symbol, Type}(),
                  options::RouteOptions = RouteOptions())
    route = Util._canonical_route(parse_route(httpmethod, route))
    func_details = parse_func_params(route, func; type_hints, options)
    registerhandler(ctx, ctx.service.router, httpmethod, route, func, func_details)
end

function register_internal(ctx::App, router::Types.NitroRouter, httpmethod::String, route::Union{String,HOFRouter}, func::Function; type_hints::Dict{Symbol, Type}=Dict{Symbol, Type}())
    route = Util._canonical_route(parse_route(httpmethod, route))
    func_details = parse_func_params(route, func; type_hints)
    registerhandler(ctx, router, httpmethod, route, func, func_details)
end

# `router` is a `NitroRouter`, which carries no HTTP.jl-level middleware (#625), so
# `HTTP.register!` stores every leaf as-is and a `DeclaredMethodHandler` stays visible to `compose`.
function registerhandler(ctx::App, router::Types.NitroRouter, httpmethod::String, route::String, func::Function, func_details::NamedTuple)
    method = first(methods(func))
    no_args = method.nargs == 1

    info = func_details.info
    has_req_kwarg = :request in Base.kwarg_decl(method)
    has_ctx_kwarg = :context in Base.kwarg_decl(method)
    has_path_params = !isempty(info.args)

    arg_type = first_arg_type(method, httpmethod)
    func_handle = select_handler(arg_type, has_ctx_kwarg, has_req_kwarg, has_path_params; no_args=no_args)
    parse_params = create_param_parser(ctx, func_details)

    if isempty(info.sig)
        handle = function(req::HTTP.Request)
            func_handle(req, func)
        end
    elseif any(p -> p.type <: Claims, info.sig)
        # A `Claims{T}` refusal is a response the app's denial factory already built, thrown as an
        # `AuthDenial` because an extractor can only throw (#527). It is served HERE, as this
        # route's response, so `catch_errors` and `serialize` do not decide whether the app's
        # 401/403 reaches the client (#594): `handlerequest` converted it only under
        # `catch_errors=true`, and with `serialize=false` there is no `handlerequest` at all. A
        # guard returns its 403 the same way rather than throwing. It still leaves through
        # `format_response` and every middleware, the position the `catch_errors=true` path gave it.
        #
        # Only a route that binds a `Claims` pays for the `try`; nothing else throws an `AuthDenial`.
        handle = function(req::HTTP.Request)
            params = try
                parse_params(req)
            catch e
                e isa Errors.AuthDenial || rethrow()
                # Not logged here: `extract` already wrote one `@debug` line naming the reason.
                return e.response
            end
            func_handle(req, func; parameters=params)
        end
    else
        handle = function(req::HTTP.Request)
            params = parse_params(req)
            func_handle(req, func; parameters=params)
        end
    end

    # The route's one erasure point for its handler (#718), wrapped once here so every shape below
    # -- the plain leaf, a `DeclaredMethodHandler`, the auto-`HEAD` -- carries the same endpoint.
    # It carries the handler with `format_response` folded in as well, which the serializer calls.
    handle = Types.leaf_endpoint(handle)

    resolved_methods = if httpmethod == STREAM
        [GET, POST]
    else
        [get(METHOD_ALIASES, httpmethod, httpmethod)]
    end

    # `HEAD` on the app's own router goes through the precedence table below (#277). Every caller
    # passes that router today, the static mounts' `"*"` routes included; another `NitroRouter`
    # would keep the plain registration.
    owns_head = router === ctx.service.router
    if owns_head && httpmethod == HEAD
        _register_head!(ctx, router, route, handle, :explicit)
        return nothing
    end

    # No request carries `*`, `STREAM` or `WEBSOCKET`, so the leaf carries the declared method
    # for `compose` to key this route's middleware on (#282). See `DeclaredMethodHandler`.
    leaf = _is_declared_only(httpmethod) ? DeclaredMethodHandler(httpmethod, handle) : handle

    for resolved_httpmethod in resolved_methods
        HTTP.register!(router, resolved_httpmethod, route, leaf)
    end

    # Literal `GET` only. `STREAM` and `WEBSOCKET` also resolve to `GET` above, but a handler
    # that writes to the raw stream or upgrades the connection has no meaningful `HEAD`.
    if owns_head && httpmethod == GET
        _register_head!(ctx, router, route, DeclaredMethodHandler(GET, handle), :auto)
    elseif owns_head && (httpmethod == STREAM || httpmethod == WEBSOCKET)
        # These replace the `GET` leaf. An auto-`HEAD` left behind by an earlier `GET` at the same
        # path (Revise, a re-run `urlpatterns`) would keep serving that old handler.
        misses = Types.MissResponses(ctx.not_found, ctx.method_not_allowed)
        _register_head!(ctx, router, route, RetiredHeadHandler(router, misses), :retired)
    end
    return nothing
end

# The declared methods no request carries. A leaf registered under one is reached by other
# methods, so it must say which method its middleware is keyed on.
_is_declared_only(httpmethod::String)::Bool =
    httpmethod == "*" || httpmethod == STREAM || httpmethod == WEBSOCKET

"""
    RetiredHeadHandler(router, misses)

The `HEAD` leaf left where an auto-`HEAD` used to be, after a `STREAM`/`WEBSOCKET` route replaced
the `GET` leaf beside it (#277). HTTP.jl cannot remove a leaf, so this one answers `405` in its
place, with `Allow` (#281). The `405` is the app's own `method_not_allowed` (#625).

It is a distinct type so [`_allowed_methods`](@ref) can leave `HEAD` out of that `Allow`: the
router does resolve `HEAD` to this leaf, but the leaf refuses it.

Subtypes `Function` so the `RouteResolution` hand-off stores it as-is, without the wrapper
closure `compose` gives a non-`Function` leaf.
"""
struct RetiredHeadHandler <: Function
    router :: Types.NitroRouter
    misses :: Types.MissResponses
end

# A method miss like the router's own 405, so `route_missed` must say so (#401) -- the router
# resolved `HEAD` to this leaf, so it never took the miss path that would have marked it.
(h::RetiredHeadHandler)(req::HTTP.Request) =
    (_mark_route_miss!(req); _method_not_allowed(h.router, h.misses, req))

# A leaf Nitro registered: a `RouteEndpoint` (#718), alone or in a `DeclaredMethodHandler`, or the
# `RetiredHeadHandler` the `HEAD` table leaves behind. `_call_leaf` refuses anything else.
_nitro_leaf(@nospecialize(handler))::Bool =
    handler isa Types.RouteEndpoint ||
    handler isa Types.DeclaredMethodHandler{Types.RouteEndpoint} ||
    handler isa RetiredHeadHandler

"""
    _refuse_foreign_leaves(router)

Throw if `router` holds a leaf Nitro did not register (#718), naming its method and path. Run by
`serve` before it changes anything. Such a leaf comes from a direct `HTTP.register!` on the app's
router, which the routing rules already exclude (nitro-core §3); it would be refused with a `500`
on every request it matched, so `serve` refuses to start instead.
"""
function _refuse_foreign_leaves(router::Types.NitroRouter)::Nothing
    leaf = _first_foreign_leaf(router.routes)
    leaf === nothing && return nothing
    throw(ArgumentError(
        "The app's router holds `$(leaf.method) $(leaf.path)`, which was not registered through " *
        "Nitro (a direct `HTTP.register!`?). Declare every route with `path()` and register it " *
        "with `urlpatterns()` or `include_routes()`."))
end

function _first_foreign_leaf(node::HTTP.Handlers.Node)
    for leaf in node.methods
        _nitro_leaf(leaf.handler) || return leaf
    end
    for child in node.exact
        found = _first_foreign_leaf(child)
        found === nothing || return found
    end
    for child in node.conditional
        found = _first_foreign_leaf(child)
        found === nothing || return found
    end
    for child in (node.wildcard, node.doublestar)
        child === nothing && continue
        found = _first_foreign_leaf(child::HTTP.Handlers.Node)
        found === nothing || return found
    end
    return nothing
end

"""
    _route_shape(route) -> String

The identity HTTP.jl's route tree gives `route`'s leaf. A variable with no pattern is a wildcard
node there, the same as `*`, so `/a/{id}` and `/a/{x}` share one leaf. A variable with a pattern
is keyed on its pattern alone. Mirrors `HTTP.Handlers.register!`'s split and `VARREGEX`.
"""
function _route_shape(route::String)::String
    shape = map(split(route, '/'; keepempty = false)) do seg
        m = Base.match(r"^{([^:{}]+)(?::(.*))?}$", seg)
        m === nothing ? String(seg) : m.captures[2] === nothing ? "*" : string("{:", m.captures[2], "}")
    end
    return join(shape, '/')
end

"""
    _register_head!(ctx, router, route, handler, claim)

Register `handler` as `route`'s `HEAD` leaf, resolving who owns it (#277). `claim` is:

- `:explicit` — a `HEAD` route. It always wins, in either registration order.
- `:auto` — the [`DeclaredMethodHandler`](@ref) a `GET` route adds, keyed on `GET`. Skipped while
  an explicit `HEAD` owns the shape.
- `:retired` — a `STREAM`/`WEBSOCKET` route replaced the `GET` leaf. Only an auto `HEAD` is
  replaced, by a [`RetiredHeadHandler`](@ref) answering `405`, since HTTP.jl has no way to
  remove a leaf.

HTTP.jl warns whenever a leaf is replaced. Replacing a leaf this table added itself (`:auto` or
`:retired`) is expected, so it is silenced; the `GET` replacement that triggers it has already
warned. Two explicit `HEAD` routes on one shape still warn, as before.
"""
function _register_head!(ctx::App, router::Types.NitroRouter, route::String, handler::Function, claim::Symbol)
    shape = _route_shape(route)
    Base.lock(ctx.service.head_routes_lock) do
        owner = get(ctx.service.head_routes, shape, nothing)
        claim === :auto && owner === :explicit && return nothing
        claim === :retired && owner !== :auto && return nothing
        ctx.service.head_routes[shape] = claim
        if owner === :auto || owner === :retired
            Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                HTTP.register!(router, HEAD, route, handler)
            end
        else
            HTTP.register!(router, HEAD, route, handler)
        end
        return nothing
    end
end
