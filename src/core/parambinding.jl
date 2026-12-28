# ── Parameter binding ───────────────────────────────────────────────────────────
# The per-parameter strategy structs (#37) and `create_param_parser`.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

# ── Per-parameter binding strategies (#37) ────────────────────────────────────
#
# One concrete callable struct per parameter kind, built once at registration.
# Not closures over `param`, a loop variable drawn from `info.sig::Vector{Param}`:
# `Param` is a `UnionAll`, so that element type is abstract, so each closure's captured
# field is abstract too — calling one costs a dynamic dispatch, and entering its
# `where T` body costs a second. Carrying the parameter's type as the *struct's* type
# parameter makes `param`, `param.type` and `param.default` concrete fields, so both
# dispatches resolve statically and the whole strategy list can live in a concrete
# `Tuple` (see `create_param_parser`). This is the shape `axum` reaches with
# `FromRequestParts` + per-arity tuple impls; the alternative, an abstract vector of
# resolvers, is Spring's `HandlerMethodArgumentResolver`, which only survives on JIT
# devirtualization the Julia runtime does not do. nitro-core §7.
#
# The three scalar strategies below hand `parseparam_checked` that parameter `T`, never the
# `param.type` field (#460). The field is declared `::Type{T}`, and a call that takes its value
# as the type argument is static only while the compiler folds the read to a constant: Julia
# 1.13 does, 1.14 does not (there `Type{T}` is not a dispatch type), so the call goes dynamic
# and the parser infers `Any`. The static parameter is the same type known at compile time.
#
# `App` is a concrete struct, so carrying it by value costs no indirection.

"""
    RouteOptions(cookie_names, claims_unauthorized, claims_denied, max_body_bytes, stream_body)

The binding options a route declares through `path` (#988), carried to `register`: the
`cookie_names` map (parameter => cookie name), and the route's own `Claims{T}` denial factories,
`nothing` where the `App`'s apply, its body cap (#1026), `nothing` for the server's, and whether its
handler reads the body. Internal.
"""
struct RouteOptions
    cookie_names::Dict{Symbol, String}
    claims_unauthorized::Nullable{Function}
    claims_denied::Nullable{Function}
    max_body_bytes::Nullable{Int64}
    stream_body::Bool
end
RouteOptions() = RouteOptions(Dict{Symbol, String}(), nothing, nothing, nothing, false)

# Carries no `App` (#31): the app context travels on the request, so this
# strategy is stateless and reads the same carrier every other consumer does. Returns the
# `Context{T}` WRAPPER, not the payload — the bound parameter is declared `ctx::Context{T}`
# and the handler unwraps it itself.
struct ContextStrategy end
(::ContextStrategy)(lr::LazyRequest) = request_app_context(lr.request)

struct ExtractorStrategy{T}
    param::Param{T}
end
(s::ExtractorStrategy)(lr::LazyRequest) = extract(s.param, lr)

# `name` is the cookie the parameter reads, resolved once at registration (`_cookie_name`, #988).
struct CookieStrategy{T}
    param::Param{T}
    ctx::App
    name::String
end
(s::CookieStrategy)(lr::LazyRequest) =
    extract(s.param, lr, s.ctx.service.cookies[].cookie_key, s.name)

struct SessionStrategy{T}
    param::Param{T}
    ctx::App
    name::String
end
(s::SessionStrategy)(lr::LazyRequest) =
    extract(s.param, lr, s.ctx.service.cookies[].cookie_key, request_app_context(lr.request), s.name)

# The `Claims{T}` denial factories, resolved once at registration (`claims_strategy`, #988). Their
# types are parameters, so the call to a factory on a denial stays static; a `Function` field would
# make it dynamic, which `juliac --trim` refuses (the #747 shape).
struct ClaimsStrategy{T, U, D}
    param::Param{T}
    unauthorized::U
    denied::D
end
(s::ClaimsStrategy)(lr::LazyRequest) = extract(s.param, lr, s.unauthorized, s.denied)

# The cookie a `Cookie{T}`/`Session{T}` parameter reads (#988): the route's `cookie_names` entry,
# else the parameter's own name (`Cookie`) or `"session"` (`Session`).
function _cookie_name(param::Param, options::RouteOptions, fallback::String)::String
    return get(options.cookie_names, param.name, fallback)
end

# Each `Claims{T}` denial factory, resolved on its own (#988): the route's
# `path(…; claims_unauthorized, claims_denied)`, else the `App`'s, which default to the built-in
# `401`/`403`.
function claims_strategy(ctx::App, param::Param, options::RouteOptions)
    unauthorized = something(options.claims_unauthorized, ctx.claims_unauthorized)
    denied = something(options.claims_denied, ctx.claims_denied)
    return ClaimsStrategy(param, unauthorized, denied)
end

struct PathParamStrategy{T}
    param::Param{T}
    name::String
end
function (s::PathParamStrategy{T})(lr::LazyRequest) where {T}
    raw_pathparams = Types.pathparams(lr)
    # The lookup is deliberately OUTSIDE any guard. A route brace always has a matching
    # handler parameter (enforced at registration, see `parse_func_params` above) and the
    # router always populates it, so a miss here is a framework bug rather than client
    # input — it must stay a 500 with a real stack trace, not be laundered into a 400.
    return parseparam_checked(T, raw_pathparams[s.name], s.name, :path)
end

# Selected only when `param.hasdefault`. The default is the literal read at registration
# (`apply_literal_defaults`, #984), already converted to `T`, so an absent key binds it and the
# strategy returns a `T` either way: the parser is concretely typed, and every argument of the
# handler call is passed.
struct QueryParamStrategy{T}
    name::String
    default::T
end
function (s::QueryParamStrategy{T})(lr::LazyRequest) where {T}
    raw_queryparams = Types.queryvars(lr)
    haskey(raw_queryparams, s.name) || return s.default
    return parseparam_checked(T, raw_queryparams[s.name], s.name, :query)::T
end

struct RequiredQueryParamStrategy{T}
    param::Param{T}
    name::String
end
function (s::RequiredQueryParamStrategy{T})(lr::LazyRequest) where {T}
    raw_queryparams = Types.queryvars(lr)
    # A required query parameter that was not sent is a client error. A bare
    # `raw_queryparams[name]` would throw a `KeyError`, which surfaces as a 500.
    haskey(raw_queryparams, s.name) ||
        throw(ValidationError("Missing required query parameter '$(s.name)'"))
    return parseparam_checked(T, raw_queryparams[s.name], s.name, :query)
end

# A `Vector{E}` parameter: every value of a repeated key, in the order sent (#1167). Chosen from the
# declared type at registration, so a route without a list never reads the pairs. The two mirror the
# scalar strategies above: an absent key binds the default, or is a 400.
struct QueryListStrategy{T, E}
    name::String
    default::T
end
function (s::QueryListStrategy{T, E})(lr::LazyRequest) where {T, E}
    haskey(Types.queryvars(lr), s.name) || return s.default
    return _query_list(E, lr, s.name)::T
end

struct RequiredQueryListStrategy{T, E}
    name::String
end
function (s::RequiredQueryListStrategy{T, E})(lr::LazyRequest) where {T, E}
    haskey(Types.queryvars(lr), s.name) ||
        throw(ValidationError("Missing required query parameter '$(s.name)'"))
    return _query_list(E, lr, s.name)::T
end

function _query_list(::Type{E}, lr::LazyRequest, name::String) where {E}
    out = E[]
    for value in Reflection.repeated_values(Types.querypairs(lr), name, "query parameter")
        push!(out, parseparam_checked(E, value, name, :query))
    end
    return out
end

# A default a handler could change (`ids::Vector{Int} = NO_IDS`, #1201). It is read once, when the route
# is registered, so binding it as it is would give every request the same array. Each request that leaves
# the parameter out gets a copy. Chosen at registration (`_changeable`), so a route whose defaults
# cannot be changed keeps the two strategies above and pays nothing. `sent` binds a parameter that was sent.
struct CopiedDefaultStrategy{T, S}
    sent::S
    name::String
    default::T
end
function (s::CopiedDefaultStrategy{T})(lr::LazyRequest) where {T}
    haskey(Types.queryvars(lr), s.name) || return _own_copy(s.default)::T
    return s.sent(lr)::T
end

# A `const` can hold anything its parameter's type does, a list of lists or an application's mutable
# struct included, and a shallow copy would still share what is inside. So the copy is deep, except
# for the common list, whose elements cannot change: there `copy` gives the same result for less.
_own_copy(v::Vector{E}) where {E} = isbitstype(E) || E === String ? copy(v) : deepcopy(v)
_own_copy(v) = deepcopy(v)

# Whether any part of `v` can be changed in place. `String`, `Symbol`, `BigInt` and `BigFloat` are mutable to
# Julia's runtime and values to everyone else. The walk ends at the first mutable part, so it cannot loop.
function _changeable(@nospecialize(v))::Bool
    (isbits(v) || v isa Union{String, Symbol, BigInt, BigFloat, Type, Module}) && return false
    ismutable(v) && return true
    return any(i -> isdefined(v, i) && _changeable(getfield(v, i)), 1:nfields(v))
end

function _query_strategy(param::Param{T}, name::String) where {T}
    E = Reflection.list_eltype(T)
    if param.hasdefault && !_changeable(param.default)
        return E === nothing ? QueryParamStrategy{T}(name, param.default) : QueryListStrategy{T, E}(name, param.default)
    end
    sent = E === nothing ? RequiredQueryParamStrategy(param, name) : RequiredQueryListStrategy{T, E}(name)
    return param.hasdefault ? CopiedDefaultStrategy{T, typeof(sent)}(sent, name, param.default) : sent
end

# The function barrier that makes the whole thing pay off. `strats` is assembled
# dynamically above, so at the assembly site its static type is only `Tuple`. Taking it
# as an explicit type parameter forces a specialization per concrete tuple type, so the
# returned closure captures it *concretely* — and `map` over a concrete tuple is
# unrolled, statically dispatched, and returns a concrete `Tuple` with no heap vector
# and no boxing. Building the closure inline at the call site would leave the field
# abstract and undo every gain above; keep this barrier.
#
# Arity degrades gracefully rather than cliff-edging: past roughly 32 elements Julia
# stops unrolling `map` and falls back to a generic (still correct) path, so a
# pathological handler loses the optimization instead of blowing up compile time.
function _make_param_parser(strats::S) where {S<:Tuple}
    return function(req::Request)
        # Positional, not `LazyRequest(request = req)`: a keyword call on the hot path is static
        # only where the compiler resolves it (#856). `lr` is a `LazyRequest{typeof(req)}`.
        lr = LazyRequest(req)
        return map(s -> s(lr), strats)
    end
end

# The handler's keyword parameters, bound together (#987): one strategy that returns them as a
# `BoundKeywords`, the last element of the parsed tuple, which `Handlers._invoke` passes as the
# call's keywords. `NT` is the keywords' `NamedTuple` type, fixed at registration from what each
# strategy returns, so the value has one concrete type per route and the keyword call is static.
struct KeywordsStrategy{NT <: NamedTuple, S <: Tuple}
    strats::S
end
(s::KeywordsStrategy{NT})(lr::LazyRequest) where {NT} = Types.BoundKeywords(NT(map(f -> f(lr), s.strats)))
_keywords_strategy(::Type{NT}, strats::S) where {NT <: NamedTuple, S <: Tuple} =
    KeywordsStrategy{NT, S}(strats)

# What a strategy returns, declared: its parameter's type. An extractor strategy returns the
# extractor the parameter declares (`Json{T}`, `Cookie{T}`, …); the context strategy, inferred.
_bound_type(::QueryParamStrategy{T}) where {T} = T
_bound_type(::RequiredQueryParamStrategy{T}) where {T} = T
_bound_type(::QueryListStrategy{T}) where {T} = T
_bound_type(::RequiredQueryListStrategy{T}) where {T} = T
_bound_type(::CopiedDefaultStrategy{T}) where {T} = T
_bound_type(::PathParamStrategy{T}) where {T} = T
_bound_type(::ExtractorStrategy{T}) where {T} = T
_bound_type(::CookieStrategy{T}) where {T} = T
_bound_type(::SessionStrategy{T}) where {T} = T
_bound_type(::ClaimsStrategy{T}) where {T} = T
_bound_type(s) = Base.promote_op(s, LazyRequest)

function create_param_parser(ctx::App, func_details)
    info = func_details.info
    strategies = Any[_param_strategy(ctx, func_details, param) for param in info.args]
    if !isempty(info.kwargs)
        kw = Tuple(_param_strategy(ctx, func_details, param) for param in info.kwargs)
        names = Tuple(param.name for param in info.kwargs)
        NT = NamedTuple{names, Tuple{map(_bound_type, kw)...}}
        push!(strategies, _keywords_strategy(NT, kw))
    end
    return _make_param_parser(Tuple(strategies))
end

# The strategy that binds one parameter, positional or keyword alike.
function _param_strategy(ctx::App, func_details, param::Param)
    options = get(func_details, :options, RouteOptions())::RouteOptions
    name = param.name
    str_name = String(name)
    # Order matters: `Session`, `Cookie` and `Claims` are all `<: Extractor`, so they must be
    # tested before the generic extractor branch.
    if param.type <: Context
        return ContextStrategy()
    elseif param.type <: Session
        return SessionStrategy(param, ctx, _cookie_name(param, options, "session"))
    elseif param.type <: Cookie
        return CookieStrategy(param, ctx, _cookie_name(param, options, str_name))
    elseif param.type <: Claims
        return claims_strategy(ctx, param, options)
    elseif param.type <: Extractor
        return ExtractorStrategy(param)
    elseif name in func_details.pathnames
        return PathParamStrategy(param, str_name)
    elseif name in func_details.querynames
        return _query_strategy(param, str_name)
    end
    # `parse_func_params` sorts every parameter into one of the branches above.
    throw(ArgumentError("no binding for parameter '$name'"))
end
