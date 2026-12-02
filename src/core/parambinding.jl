# ── Parameter binding ───────────────────────────────────────────────────────────
# The per-parameter strategy structs (#37) and `create_param_parser`.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

# ── Per-parameter binding strategies (#37) ────────────────────────────────────
#
# One concrete callable struct per parameter kind, built once at registration.
# These were closures over `param`, a loop variable drawn from `info.sig::Vector{Param}`.
# `Param` is a `UnionAll`, so that element type is abstract, so each closure's captured
# field was abstract too — calling one cost a dynamic dispatch, and entering its
# `where T` body cost a second. Carrying the parameter's type as the *struct's* type
# parameter makes `param`, `param.type` and `param.default` concrete fields, so both
# dispatches resolve statically and the whole strategy list can live in a concrete
# `Tuple` (see `create_param_parser`). This is the shape `axum` reaches with
# `FromRequestParts` + per-arity tuple impls; the abstract-vector-of-resolvers it
# replaces is Spring's `HandlerMethodArgumentResolver`, which only survives on JIT
# devirtualization the Julia runtime does not do. nitro-core §7.
#
# The three scalar strategies below hand `parseparam_checked` that parameter `T`, never the
# `param.type` field (#460). The field is declared `::Type{T}`, and a call that takes its value
# as the type argument is static only while the compiler folds the read to a constant: Julia
# 1.13 does, 1.14 does not (there `Type{T}` is not a dispatch type), so the call went dynamic
# and the parser inferred `Any`. The static parameter is the same type known at compile time.
#
# `App` is a concrete struct, so carrying it by value costs no indirection.

"""
    RouteOptions(cookie_names, claims_unauthorized, claims_denied)

The binding options a route declares through `path` (#988), carried to `register`: the
`cookie_names` map (parameter => cookie name), and the route's own `Claims{T}` denial factories,
`nothing` where the `App`'s apply. Internal.
"""
struct RouteOptions
    cookie_names::Dict{Symbol, String}
    claims_unauthorized::Nullable{Function}
    claims_denied::Nullable{Function}
end
RouteOptions() = RouteOptions(Dict{Symbol, String}(), nothing, nothing)

# Carries no `App` (#31): the app context now travels on the request, so this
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
# types are parameters, so the call to a factory on a denial stays static, as it was when a
# parameter with no default folded them to constants; a `Function` field would make it dynamic,
# which `juliac --trim` refuses (the #747 shape).
struct ClaimsStrategy{T, U, D}
    param::Param{T}
    unauthorized::U
    denied::D
end
(s::ClaimsStrategy)(lr::LazyRequest) = extract(s.param, lr, s.unauthorized, s.denied)

# The cookie a `Cookie{T}`/`Session{T}` parameter reads (#988): the route's `cookie_names` entry,
# else the name its default gives, else the parameter's own name (`Cookie`) or `"session"`
# (`Session`).
function _cookie_name(param::Param, options::RouteOptions, fallback::String)::String
    mapped = get(options.cookie_names, param.name, nothing)
    mapped === nothing || return mapped
    return Extractors.cookie_param_name(param, fallback)
end

# Each `Claims{T}` denial factory, resolved on its own (#988): the parameter's default, when it
# names one of its own; else the route's `path(…; claims_unauthorized, claims_denied)`; else the
# `App`'s, which default to the built-in `401`/`403`.
function claims_strategy(ctx::App, param::Param, options::RouteOptions)
    own_unauthorized, own_denied = Extractors.claims_factories(param)
    unauthorized = own_unauthorized !== Util._claims_unauthorized ? own_unauthorized :
                   something(options.claims_unauthorized, ctx.claims_unauthorized)
    denied = own_denied !== Util._claims_forbidden ? own_denied :
             something(options.claims_denied, ctx.claims_denied)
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

# Selected only when `param.hasdefault`, so an absent key means "use the declared
# default". Returns `Union{T,Nothing}` by construction — that union is the declared
# optionality of the parameter, not an inference failure.
struct QueryParamStrategy{T}
    param::Param{T}
    name::String
end
function (s::QueryParamStrategy{T})(lr::LazyRequest) where {T}
    raw_queryparams = Types.queryvars(lr)
    haskey(raw_queryparams, s.name) || return s.param.default
    return parseparam_checked(T, raw_queryparams[s.name], s.name, :query)
end

struct RequiredQueryParamStrategy{T}
    param::Param{T}
    name::String
end
function (s::RequiredQueryParamStrategy{T})(lr::LazyRequest) where {T}
    raw_queryparams = Types.queryvars(lr)
    # A required query parameter that was not sent is a client error. This used to be a
    # bare `raw_queryparams[name]`, whose `KeyError` surfaced as a 500.
    haskey(raw_queryparams, s.name) ||
        throw(ValidationError("Missing required query parameter '$(s.name)'"))
    return parseparam_checked(T, raw_queryparams[s.name], s.name, :query)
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
    return function(req::HTTP.Request)
        # Positional, not `LazyRequest(request = req)`: a keyword call on the hot path is static
        # only where the compiler resolves it (#856). `lr` is a `LazyRequest{typeof(req)}`.
        lr = LazyRequest(req)
        return map(s -> s(lr), strats)
    end
end

function create_param_parser(ctx::App, func_details)
    info = func_details.info
    pathparams = func_details.pathnames
    queryparams = func_details.querynames
    options = get(func_details, :options, RouteOptions())::RouteOptions

    strategies = Any[]

    for param in info.sig
        name = param.name
        str_name = String(name)
        # Order matters: `Session` and `Cookie` are both `<: Extractor`, so they must be
        # tested before the generic extractor branch.
        if param.type <: Context
            push!(strategies, ContextStrategy())
        elseif param.type <: Session
            push!(strategies, SessionStrategy(param, ctx, _cookie_name(param, options, "session")))
        elseif param.type <: Cookie
            push!(strategies, CookieStrategy(param, ctx, _cookie_name(param, options, str_name)))
        elseif param.type <: Claims
            push!(strategies, claims_strategy(ctx, param, options))
        elseif param.type <: Extractor
            push!(strategies, ExtractorStrategy(param))
        elseif name in pathparams
            push!(strategies, PathParamStrategy(param, str_name))
        elseif name in queryparams
            push!(strategies, param.hasdefault ? QueryParamStrategy(param, str_name) :
                                                 RequiredQueryParamStrategy(param, str_name))
        end
    end

    return _make_param_parser(Tuple(strategies))
end
