# ── Route registration ──────────────────────────────────────────────────────────
# Handler introspection and route-tree registration (`Types.register_route!`) for `path()`/`urlpatterns()`.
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

    function resolve_param(@nospecialize(param::Param))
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

    # `Param[…]`, and `@nospecialize` on what takes one parameter: else each type a handler binds compiles this again.
    args = Param[resolve_param(param) for param in info.args]
    kwargs = Param[resolve_param(param) for param in info.kwargs]
    sig = Param[resolve_param(param) for param in info.sig]

    return (
        name=info.name,
        args=args,
        kwargs=kwargs,
        sig=sig,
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
function refuse_client_symbols(route::String, @nospecialize(param::Param))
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
function refuse_json_body_type(route::String, @nospecialize(param::Param))
    param.type <: Body || return nothing
    T = extracttype(param.type)
    Util.BodyParsers.binds_from_text(T) && return nothing
    throw(ArgumentError(
        "Parameter '$(param.name)' of route $route is a Body{$T}, but Body{T} binds only the raw " *
        "body text (a String, a number, a Bool, an @enum, or a type with Base.parse) (#345). " *
        "Declare it Json{$T}, which requires a JSON Content-Type, or read raw bytes with binary(req)."))
end

"""
    refuse_multipart_field(route, param)

Throw an `ArgumentError` at registration when `param` is a `MultipartForm{T}` with a field that no form can
fill (#1185): each request that sent it would be a `400`. A default does not excuse it, since the field is
then one the client can never set.
"""
function refuse_multipart_field(route::String, param::Param)
    param.type <: MultipartForm || return nothing
    T = extracttype(param.type)
    isconcretetype(T) && isstructtype(T) && Extractors.binds_own_multipart(param.type) || return nothing
    for name in fieldnames(T)
        FT = fieldtype(T, name)
        Extractors.binds_multipart(FT) || throw(ArgumentError(
            "Parameter '$(param.name)' of route $route is a MultipartForm{$T}, whose field '$name' is a $FT, and " *
            "a multipart form cannot fill one (#1185). It fills a String, a concrete number type, a Bool, an " *
            "@enum, a Date, a UUID, a type with Base.parse, a FormFile, a Vector of any of those, or one of " *
            "them with Nothing."))
    end
    return nothing
end

"""
    refuse_tuple_of_fields(route, param)

Throw an `ArgumentError` at registration when `param` binds its `T` field by field and `T` is a `Tuple`, whose
fields have no names to look up: no request could bind it. `Json{T}` and `JsonFragment{T}` read a JSON array.
"""
function refuse_tuple_of_fields(route::String, param::Param)
    param.type <: Union{Path, Query, Header, Form, MultipartForm} || return nothing
    extracttype(param.type) <: Tuple || return nothing
    throw(ArgumentError(
        "Parameter '$(param.name)' of route $route is a $(param.type), which binds a struct field by field, and a " *
        "Tuple has no field names. Declare a struct or a NamedTuple."))
end

"""
    refuse_whole_body(route, param)

Throw an `ArgumentError` at registration when `param` needs the whole body and the route is declared
`stream_body = true` (#1026): every body extractor but the two over `multipart/form-data`. Here and not
in `path`, which does not see the handler's signature.
"""
function refuse_whole_body(route::String, param::Param)
    param.type <: Union{Files, MultipartForm, Claims} && return nothing
    throw(ArgumentError(
        "Parameter '$(param.name)' of route $route is a $(nameof(param.type)), which needs the whole " *
        "body, and the route is declared `stream_body = true`. Declare it Files{…} or " *
        "MultipartForm{T}, or drop `stream_body`."))
end

# A default that is a `const` holding an extractor (`theme = THEME`, with
# `const THEME = Cookie("ui-theme", String)`): the lowered code reads a global rather than building
# one, so `Reflection._extractor_build` does not match it, but it is refused the same way -- as
# configured when the instance carries a cookie name, as an undeclared extractor otherwise. Without
# this an untyped parameter would take the instance's type and bind with its configuration dropped.
# No other extractor can carry configuration: none takes a validator (#992).
_const_extractor_default(@nospecialize(v)) = nothing
function _const_extractor_default(v::Extractor)
    configured = v isa Cookie || v isa Session
    return Reflection.ExtractorDefault(Base.typename(typeof(v)).wrapper, configured)
end

"""
    refuse_default_configuration(route, info)

Throw an `ArgumentError` at registration for a parameter default that builds an extractor Nitro
would have to read (#984). Nitro does not read default values beyond literals, so:

- a default that CONFIGURES an extractor -- a cookie name (`Cookie("ui-theme", T)`,
  `Session("sid", T)`), `Claims` denial factories (`Claims(T; denied = …)`), or arguments no
  constructor takes, such as a validator (`Json(T, f)`, `Json{T}(f)`, removed in #992) -- would be
  silently ignored. It is refused, and the message gives the typed spelling (#988). The default is
  never run, so the refusal names the typed spelling rather than surfacing a `MethodError`;
- an UNTYPED parameter whose default builds any extractor would bind as a query parameter named
  after it. It is refused too: the type has to be declared.

A typed parameter whose default only names the extractor (`body::Json{T} = Json{T}()`) is harmless,
since an extractor parameter is always bound, and is allowed. Detection matches the lowered code of
the default (`Reflection._extractor_build`); nothing is called.
"""
function refuse_default_configuration(route::String, info)
    for param in info.sig
        d = something(get(info.extractor_defaults, param.name, nothing),
                      _const_extractor_default(get(info.literal_defaults, param.name, nothing)),
                      Some(nothing))
        # An extractor parameter whose default is anything but the extractor named plainly -- a
        # helper call, `strict_body()` -- would have its configuration dropped, silently.
        computed = isnothing(d) || haskey(info.tainted_defaults, param.name)
        if computed && param.hasdefault && param.type <: Extractor && !(param.type <: Context)
            name = param.name
            group = get(info.tainted_defaults, name, nothing)
            group === nothing || throw(tainted_default_error(route, group))
            throw(ArgumentError(
                "The default of parameter '$name' of route $route is computed, and Nitro does not " *
                "run a default (#984), so what it configures would be dropped. Declare the parameter " *
                "without a default, `$name::$(param.type)`, and put its configuration on the type " *
                "(`Nitro.validate(x::T) = …`) or where the route is declared (`cookie_names`, " *
                "`claims_unauthorized`, `claims_denied`)."))
        end
        isnothing(d) && continue
        name = param.name
        if d.configured
            X = nameof(d.type)
            spelling = if d.type <: Claims
                "declare `$name::Claims{T}` and set the denial factories on the app, " *
                "`App(claims_unauthorized = …, claims_denied = …)`, or for this route, " *
                "`path(…; claims_unauthorized = …, claims_denied = …)`. A check on the claims goes " *
                "on the type, `Nitro.validate(c::T) = …`"
            elseif d.type <: Session
                "declare `$name::Session{T}`, which reads the session id from the cookie " *
                "\"session\", and name another cookie where the route is declared, " *
                "`path(…; cookie_names = ($name = \"sid\",))`"
            elseif d.type <: Cookie
                "declare `$name::Cookie{T}`, which reads the cookie named after the parameter, and " *
                "map another name where the route is declared, " *
                "`path(…; cookie_names = ($name = \"ui-theme\",))`. A check on the value goes on " *
                "the type, `Nitro.validate(x::T) = …`"
            else
                "declare the type, `$name::$X{T}`, and put the check on the type, " *
                "`Nitro.validate(x::T) = …`. A stricter check for one route is a wrapper type " *
                "with a `validate` of its own"
            end
            throw(ArgumentError(
                "The default of parameter '$name' of route $route configures a $X extractor (a " *
                "validator, a cookie name or denial factories). Nitro does not read what a default " *
                "configures (#984): $spelling."))
        elseif !(param.type <: Extractor)
            X = nameof(d.type)
            throw(ArgumentError(
                "The default of parameter '$name' of route $route builds a $X extractor, but the " *
                "parameter is not declared as one, so it would bind as a query parameter named " *
                "'$name'. Declare the type instead of the default (#984): `$name::$X{T}`."))
        end
    end
    return nothing
end

# A forwarder that runs a statement before passing its values (`Reflection._runs_unused_statements`):
# lowering does not say which of the defaults it supplies ran it, so the refusal names them all.
function tainted_default_error(route::String, group::Vector{Symbol})
    names = join(("'$n'" for n in group), ", ")
    return ArgumentError(
        "A default of route $route runs code before passing its value: one of the defaults of " *
        "$names (Julia's lowering does not say which). Nitro reads a default only when it is a " *
        "literal (`20`, `\"asc\"`, `nothing`) or a `const`, and never runs one at registration " *
        "(#984). Write the value, name a `const`, or bind a `Query{T}` whose `@kwdef` field carries " *
        "the default.")
end

"""
    apply_literal_defaults(route, info)

Give every parameter that has a default its value, read only when the default is a literal (`20`,
`"asc"`, `nothing`), a quoted symbol (`:asc`) or a `const` (#984): `Reflection._literal_defaults`
reads it from the lowered code without running anything. Any other default -- a call, a closure,
control flow -- is refused here, naming the route and the parameter. An untyped parameter takes the
literal's type. Extractor and `Context` parameters are always bound, so their defaults
are not consulted.
"""
function apply_literal_defaults(route::String, info)
    function resolve(@nospecialize(p::Param))
        (p.hasdefault && !(p.type <: Extractor) && !(p.type <: Context)) || return p
        group = get(info.tainted_defaults, p.name, nothing)
        group === nothing || throw(tainted_default_error(route, group))
        v = get(info.literal_defaults, p.name, Reflection.NotLiteral())
        v isa Reflection.NotLiteral && throw(ArgumentError(
            "The default of parameter '$(p.name)' of route $route is computed (a call, a closure or " *
            "control flow). Nitro reads a default only when it is a literal (`20`, `\"asc\"`, " *
            "`nothing`) or a `const`, and never runs one at registration (#984). " *
            "Write the value, name a `const`, or bind a `Query{T}` whose `@kwdef` field carries the " *
            "default."))
        T = p.type === Any ? typeof(v) : p.type
        value = try
            convert(T, v)
        catch e
            e isa MethodError || e isa InexactError || rethrow()
            throw(ArgumentError(
                "The default of parameter '$(p.name)' of route $route, a $(typeof(v)), does not " *
                "convert to its declared type $T"))
        end
        return Param(name = p.name, type = T, default = value, hasdefault = true)
    end
    args = Param[resolve(p) for p in info.args]
    kwargs = Param[resolve(p) for p in info.kwargs]
    sig = vcat(args, kwargs)
    return (name = info.name, args = args, kwargs = kwargs, sig = sig)
end

# The field names an extractor's `T` binds, or none for a type that has no definite fields.
# `fieldnames(Any)` throws, so without this `Body{Any}`/`Json{Any}` could not be registered (#327). A `Tuple`
# is concrete, and its field names are numbers.
bound_fieldnames(T) = isconcretetype(T) && !(T <: Tuple) ? fieldnames(T) : ()

"""
    refuse_unmatched_cookie_names(route, info, cookie_names)

Throw an `ArgumentError` at registration for a `path(…; cookie_names = …)` entry that names no
`Cookie{T}` or `Session{T}` parameter of the handler (#988), positional or keyword: a typo there
would otherwise leave the parameter reading its default cookie, silently.
"""
function refuse_unmatched_cookie_names(route::String, info, cookie_names::Dict{Symbol, String})
    isempty(cookie_names) && return nothing
    cookie_params = Symbol[p.name for p in info.sig if p.type <: Cookie || p.type <: Session]
    for (name, cookie) in cookie_names
        if name ∉ cookie_params
            known = isempty(cookie_params) ? "it has none" :
                    "it has " * join(("`$p`" for p in cookie_params), ", ")
            throw(ArgumentError(
                "cookie_names of route $route maps '$name' to the cookie \"$cookie\", but '$name' " *
                "is not a Cookie{T} or Session{T} parameter of the handler ($known)"))
        end
    end
    return nothing
end

function parse_func_params(route::String, func::Function; type_hints::Dict{Symbol, Type}=Dict{Symbol, Type}(),
                           options::RouteOptions = RouteOptions())
    info = splitdef(func, start=2)
    refuse_default_configuration(route, info)
    info = apply_literal_defaults(route, info)

    hasBraces = r"({)|(})"
    route_params = Vector{Symbol}()
    for value in URIs.splitpath(route)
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

    # Positional parameters and keywords alike (#987): a keyword binds from the request by its name,
    # from the path then the query, exactly like a positional one.
    for param in info.sig
        refuse_client_symbols(route, param)
        refuse_json_body_type(route, param)
        refuse_tuple_of_fields(route, param)
        refuse_multipart_field(route, param)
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
                options.stream_body && refuse_whole_body(route, param)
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

# There is no `method = "STREAM"`: a handler that writes on the raw connection loses every header the
# middleware chain adds, and an `HTTP.Stream` exists only inside HTTP.jl's server. A registration that
# asks for one, by method or by a handler typed on `HTTP.Stream`, is refused with the replacement,
# rather than registered as something else.
const _STREAM_REMOVED = "`method = \"STREAM\"` routes were removed (#1021 step 6): return " *
    "`Res.stream(producer, req)` from a `GET` (or `POST`) route instead; the producer writes the body, and " *
    "the middleware chain applies to it. See `Nitro.upgrade_guide()`, entry \"`Res.stream` replaces " *
    "`STREAM` routes\"."

function _refuse_stream_route(httpmethod::String, arg_type::Type)::Nothing
    uppercase(httpmethod) == "STREAM" && throw(ArgumentError(_STREAM_REMOVED))
    _is_http_jl_type(arg_type, :Stream) && throw(ArgumentError(_STREAM_REMOVED))
    return nothing
end

# A handler typed on HTTP.jl's `Request`. Nitro's request is its own type, so such a handler would
# never match: it is refused at registration, with the
# replacement, rather than failing with a `MethodError` on its first request. Matched by the type's
# name and its package's, so Nitro does not need HTTP.jl to recognise it. A refusal, not a shim.
const _HTTP_REQUEST_REFUSED = "this handler's first argument is typed `HTTP.Request`, which Nitro no " *
    "longer passes (#1049 step 5b): type it `Request` (`Nitro.Request`), or leave it untyped. See " *
    "`Nitro.upgrade_guide()`, entry \"Nitro's own `Request`, `Response` and `Headers` replace HTTP.jl's\"."

# Whether `T` is HTTP.jl's type of that name, matched by the type's name and its package's: Nitro
# does not depend on HTTP.jl at run time, so it cannot name the type itself.
function _is_http_jl_type(@nospecialize(T), name::Symbol)::Bool
    T === Union{} && return false
    U = Base.unwrap_unionall(T)
    U isa DataType || return false
    return nameof(U) === name && nameof(Base.moduleroot(parentmodule(U))) === :HTTP
end

function _refuse_http_request_handler(arg_type::Type)::Nothing
    _is_http_jl_type(arg_type, :Request) && throw(ArgumentError(_HTTP_REQUEST_REFUSED))
    return nothing
end

function register(ctx::App, httpmethod::String, route::Union{String,HOFRouter}, func::Function; type_hints::Dict{Symbol, Type}=Dict{Symbol, Type}(),
                  options::RouteOptions = RouteOptions())
    _refuse_stream_route(httpmethod, Union{})
    route = Util._canonical_route(parse_route(httpmethod, route))
    func_details = parse_func_params(route, func; type_hints, options)
    registerhandler(ctx, ctx.service.router, httpmethod, route, func, func_details, options.max_body_bytes,
                    options.stream_body)
end

function register_internal(ctx::App, router::Types.NitroRouter, httpmethod::String, route::Union{String,HOFRouter}, func::Function; type_hints::Dict{Symbol, Type}=Dict{Symbol, Type}())
    _refuse_stream_route(httpmethod, Union{})
    route = Util._canonical_route(parse_route(httpmethod, route))
    func_details = parse_func_params(route, func; type_hints)
    registerhandler(ctx, router, httpmethod, route, func, func_details)
end

# `router` is a `NitroRouter`, which carries no middleware of its own (#625), so
# `register_route!` stores every leaf as-is and a `DeclaredMethodHandler` stays visible to `compose`.
function registerhandler(ctx::App, router::Types.NitroRouter, httpmethod::String, route::String, func::Function, func_details::NamedTuple,
                         max_body_bytes::Nullable{Int64} = nothing, stream_body::Bool = false)
    # The leaf's cap (#1026), on the auto-`HEAD` too: it runs the same handler.
    body_cap = max_body_bytes === nothing ? Types.NO_BODY_CAP : max_body_bytes
    max_body_bytes === nothing || _warn_if_caps_off(ctx, httpmethod, route, "max_body_bytes")
    if stream_body
        _warn_if_caps_off(ctx, httpmethod, route, "stream_body")
        ctx.service.streams_body[] = true
    end
    method = first(methods(func))
    no_args = method.nargs == 1

    info = func_details.info
    has_req_kwarg = :request in Base.kwarg_decl(method)
    has_ctx_kwarg = :context in Base.kwarg_decl(method)
    has_path_params = !isempty(info.sig)

    arg_type = first_arg_type(method, httpmethod)
    _refuse_stream_route(httpmethod, arg_type)
    _refuse_http_request_handler(arg_type)
    func_handle = select_handler(arg_type, has_ctx_kwarg, has_req_kwarg, has_path_params; no_args=no_args)
    parse_params = create_param_parser(ctx, func_details)

    if isempty(info.sig)
        handle = function(req::Request)
            func_handle(req, func)
        end
    elseif any(p -> p.type <: Claims, info.sig)
        # A `Claims{T}` refusal is a response the app's denial factory already built, thrown as an
        # `AuthDenial` because an extractor can only throw (#527). It is served HERE, as this
        # route's response, so `catch_errors` and `serialize` do not decide whether the app's
        # 401/403 reaches the client (#594): with `serialize=false` there is no `handlerequest` to
        # convert it. A guard returns its 403 the same way rather than throwing. It still leaves
        # through `format_response` and every middleware.
        #
        # Only a route that binds a `Claims` pays for the `try`; nothing else throws an `AuthDenial`.
        handle = function(req::Request)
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
        handle = function(req::Request)
            params = parse_params(req)
            func_handle(req, func; parameters=params)
        end
    end

    # The route's one erasure point for its handler (#718), wrapped once here so every shape below
    # -- the plain leaf, a `DeclaredMethodHandler`, the auto-`HEAD` -- carries the same endpoint.
    # It carries the handler with `format_response` folded in as well, which the serializer calls.
    handle = Types.leaf_endpoint(handle)

    resolved_methods = [get(METHOD_ALIASES, httpmethod, httpmethod)]

    # `HEAD` on the app's own router goes through the precedence table below (#277). Every caller
    # passes that router today, the static mounts' `"*"` routes included; another `NitroRouter`
    # would keep the plain registration.
    owns_head = router === ctx.service.router
    if owns_head && httpmethod == HEAD
        _register_head!(ctx, router, route, handle, :explicit, body_cap, stream_body)
        return nothing
    end

    # No request carries `*` or `WEBSOCKET`, so the leaf carries the declared method
    # for `compose` to key this route's middleware on (#282). See `DeclaredMethodHandler`.
    leaf = _is_declared_only(httpmethod) ? DeclaredMethodHandler(httpmethod, handle) : handle

    for resolved_httpmethod in resolved_methods
        Types.register_route!(router, resolved_httpmethod, route, leaf, body_cap, stream_body)
    end

    # Literal `GET` only. `WEBSOCKET` also resolves to `GET` above, but a handler that upgrades the
    # connection has no meaningful `HEAD`.
    if owns_head && httpmethod == GET
        _register_head!(ctx, router, route, DeclaredMethodHandler(GET, handle), :auto, body_cap,
                        stream_body)
    elseif owns_head && httpmethod == WEBSOCKET
        # This replaces the `GET` leaf. An auto-`HEAD` left behind by an earlier `GET` at the same
        # path (Revise, a re-run `urlpatterns`) would keep serving that old handler.
        misses = Types.MissResponses(ctx.not_found, ctx.method_not_allowed)
        _register_head!(ctx, router, route, RetiredHeadHandler(router, misses), :retired)
    end
    return nothing
end

# A server that started with no route cap never looks one up (`_route_caps`, src/core/h1conn.jl), so a
# cap declared while it runs would be ignored without a word, and so would a `stream_body`: its body
# arrives in memory, read before the middleware, as on any other route.
function _warn_if_caps_off(ctx::App, httpmethod::String, route::String, option::String)::Nothing
    isopen(ctx.service) && !ctx.service.route_caps_on[] &&
        @warn("A route's $option applies from the next start: no route had one when the server started",
              method = httpmethod, route)
    return nothing
end

# The declared methods no request carries. A leaf registered under one is reached by other
# methods, so it must say which method its middleware is keyed on.
_is_declared_only(httpmethod::String)::Bool =
    httpmethod == "*" || httpmethod == WEBSOCKET

"""
    RetiredHeadHandler(router, misses)

The `HEAD` leaf that takes an auto-`HEAD`'s place after a `WEBSOCKET` route replaced
the `GET` leaf beside it (#277). The route tree cannot remove a leaf, so this one answers `405` in
its place, with `Allow` (#281). The `405` is the app's own `method_not_allowed` (#625).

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
(h::RetiredHeadHandler)(req::Request) =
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
`serve` before it changes anything. Such a leaf comes from a direct `Types.register_route!` on the app's
router, which the routing rules already exclude (nitro-core §3); it would be refused with a `500`
on every request it matched, so `serve` refuses to start instead.
"""
function _refuse_foreign_leaves(router::Types.NitroRouter)::Nothing
    leaf = _first_foreign_leaf(router.routes)
    leaf === nothing && return nothing
    throw(ArgumentError(
        "The app's router holds `$(leaf.method) $(leaf.path)`, which was not registered through " *
        "Nitro (a direct `register_route!`?). Declare every route with `path()` and register it " *
        "with `urlpatterns()` or `include_routes()`."))
end

function _first_foreign_leaf(node::Types.RouteNode)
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
        found = _first_foreign_leaf(child::Types.RouteNode)
        found === nothing || return found
    end
    return nothing
end

"""
    _route_shape(route) -> String

The identity the route tree gives `route`'s leaf. A variable with no pattern is a wildcard
node there, the same as `*`, so `/a/{id}` and `/a/{x}` share one leaf. A variable with a pattern
is keyed on its pattern alone. Mirrors `Types.register_route!`'s split and `_ROUTE_VARIABLE`.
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
- `:retired` — a `WEBSOCKET` route replaced the `GET` leaf. Only an auto `HEAD` is
  replaced, by a [`RetiredHeadHandler`](@ref) answering `405`, since the tree has no way to
  remove a leaf.

The tree warns whenever a leaf is replaced. Replacing a leaf this table added itself (`:auto` or
`:retired`) is expected, so it is silenced; the `GET` replacement that triggers it has already
warned. Two explicit `HEAD` routes on one shape still warn.
"""
function _register_head!(ctx::App, router::Types.NitroRouter, route::String, handler::Function, claim::Symbol,
                         body_cap::Int64 = Types.NO_BODY_CAP, stream_body::Bool = false)
    shape = _route_shape(route)
    Base.lock(ctx.service.head_routes_lock) do
        owner = get(ctx.service.head_routes, shape, nothing)
        claim === :auto && owner === :explicit && return nothing
        claim === :retired && owner !== :auto && return nothing
        ctx.service.head_routes[shape] = claim
        if owner === :auto || owner === :retired
            Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                Types.register_route!(router, HEAD, route, handler, body_cap, stream_body)
            end
        else
            Types.register_route!(router, HEAD, route, handler, body_cap, stream_body)
        end
        return nothing
    end
end
