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

struct CookieStrategy{T}
    param::Param{T}
    ctx::App
end
(s::CookieStrategy)(lr::LazyRequest) =
    extract(s.param, lr, s.ctx.service.cookies[].cookie_key)

struct SessionStrategy{T}
    param::Param{T}
    ctx::App
end
(s::SessionStrategy)(lr::LazyRequest) =
    extract(s.param, lr, s.ctx.service.cookies[].cookie_key, request_app_context(lr.request))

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

# Selected only when `param.hasdefault`. An absent key is `ABSENT` (#984 spike): the call leaves
# the argument out and Julia applies the handler's own default, whose value Nitro never reads.
# Returns `Union{T,Absent}` by construction — that union is the declared optionality of the
# parameter, not an inference failure.
struct QueryParamStrategy{T}
    param::Param{T}
    name::String
end
function (s::QueryParamStrategy{T})(lr::LazyRequest) where {T}
    raw_queryparams = Types.queryvars(lr)
    haskey(raw_queryparams, s.name) || return ABSENT
    return parseparam_checked(T, raw_queryparams[s.name], s.name, :query)
end

# The literal-only alternative (#984 spike): an absent key binds the default read at registration,
# so every argument is passed and the call stays static.
struct LiteralQueryParamStrategy{T}
    name::String
    default::T
end
function (s::LiteralQueryParamStrategy{T})(lr::LazyRequest) where {T}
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

# The handler's bound keywords, as one strategy that returns them together (#984 spike): `M` is the
# call assembly `_invoke` uses (`KW_CALL_MODE`, chosen at registration), `names` their names.
#
# `NT` is the keywords' DECLARED `NamedTuple` type, `Union{T, Absent}` for an optional one. Built from
# the tuple the strategies return, a `NamedTuple` would take that tuple's RUNTIME type, which differs
# with which keywords the request carried, so `BoundKeywords` would be a different type per request
# and the static split in `_invoke` would be reached by dynamic dispatch. Converting into `NT` keeps
# one concrete type per route.
struct KeywordsStrategy{M, NT <: NamedTuple, S <: Tuple}
    strats::S
end
(s::KeywordsStrategy{M, NT})(lr::LazyRequest) where {M, NT} =
    BoundKeywords{M}(NT(map(f -> f(lr), s.strats)))
_keywords_strategy(::Val{M}, ::Type{NT}, strats::S) where {M, NT <: NamedTuple, S <: Tuple} =
    KeywordsStrategy{M, NT, S}(strats)

# What a strategy returns, declared: the optional query strategy's union, the others' own type.
_bound_type(::QueryParamStrategy{T}) where {T} = Union{T, Absent}
_bound_type(::RequiredQueryParamStrategy{T}) where {T} = T
_bound_type(::LiteralQueryParamStrategy{T}) where {T} = T
_literal_strategy(param::Param{T}, name::String) where {T} = LiteralQueryParamStrategy{T}(name, param.default)
_bound_type(s) = Core.Compiler.return_type(s, Tuple{LazyRequest})

function create_param_parser(ctx::App, func_details)
    info = func_details.info
    strategies = Any[_param_strategy(ctx, func_details, param) for param in info.args]
    if !isempty(info.kwargs)
        kw = Tuple(_param_strategy(ctx, func_details, param) for param in info.kwargs)
        names = Tuple(param.name for param in info.kwargs)
        optional = count(p -> p.hasdefault, info.kwargs)
        mode = DEFAULTS_MODE[] === :literal ? :all :
               KW_CALL_MODE[] === :split && optional <= KW_SPLIT_MAX ? :split : :naive
        NT = NamedTuple{names, Tuple{map(_bound_type, kw)...}}
        push!(strategies, _keywords_strategy(Val(mode), NT, kw))
    end
    return _make_param_parser(Tuple(strategies))
end

function _param_strategy(ctx::App, func_details, param::Param)
    pathparams = func_details.pathnames
    queryparams = func_details.querynames
    strategies = Any[]
    begin
        name = param.name
        str_name = String(name)
        # Order matters: `Session` and `Cookie` are both `<: Extractor`, so they must be
        # tested before the generic extractor branch.
        if param.type <: Context
            push!(strategies, ContextStrategy())
        elseif param.type <: Session
            push!(strategies, SessionStrategy(param, ctx))
        elseif param.type <: Cookie
            push!(strategies, CookieStrategy(param, ctx))
        elseif param.type <: Extractor
            push!(strategies, ExtractorStrategy(param))
        elseif name in pathparams
            push!(strategies, PathParamStrategy(param, str_name))
        elseif name in queryparams
            push!(strategies, !param.hasdefault ? RequiredQueryParamStrategy(param, str_name) :
                              DEFAULTS_MODE[] === :literal ?
                                  _literal_strategy(param, str_name) :
                                  QueryParamStrategy(param, str_name))
        end
    end
    length(strategies) == 1 || throw(ArgumentError("no binding for parameter '$(param.name)'"))
    return only(strategies)
end
