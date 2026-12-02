module Handlers
using HTTP
using ..Types: Nullable, Absent, BoundKeywords
using ..Constants: SPECIAL_METHODS, TYPE_ALIASES
# `getcontext` and `_upgrade_websocket!` are forward declarations in src/core.jl, above this
# file's include -- the stub block exists precisely so submodules can bind Core names at include
# time.
using ...Core: getcontext, _upgrade_websocket!

export select_handler, first_arg_type

# Union type of supported Handlers
const HandlerArgType = Union{HTTP.Request, HTTP.WebSockets.WebSocket, HTTP.Stream}


# ── Call assembly (#984 spike) ──────────────────────────────────────────────────────────────────
#
# `parameters` holds the bound positional values, then, when the handler has bound keywords, one
# `BoundKeywords`. A value that is `Absent` is left out of the call, so Julia applies the handler's
# own default and Nitro never reads it. Only the LAST positional can be absent (registration refuses
# an optional query positional anywhere else), so leaving it off is one branch on its type.

# `func(args...; extra...)`, without a keyword call when there are no keywords.
@inline _call(func::F, args::Tuple, extra::NamedTuple) where {F} =
    isempty(extra) ? func(args...) : func(args...; extra...)

@inline function _call_pos(func::F, arg, pos::Tuple, extra::NamedTuple) where {F}
    isempty(pos) && return _call(func, (arg,), extra)
    p = last(pos)
    p isa Absent && return _call(func, (arg, Base.front(pos)...), extra)
    return _call(func, (arg, Base.front(pos)..., p), extra)
end

@inline function _invoke(func::F, arg, params::Tuple, extra::NamedTuple) where {F}
    isempty(params) && return _call(func, (arg,), extra)
    k = last(params)
    k isa BoundKeywords && return _call_kw(func, arg, Base.front(params), k, extra)
    return _call_pos(func, arg, params, extra)
end

# Naive: the present keywords go into a `Vector{Pair{Symbol,Any}}` and are splatted. Which keywords
# a request carries is known only per request, so this keyword call is dynamic -- the shape
# `kw_construct` already has for a `@kwdef` struct with a field absent.
function _call_kw(func::F, arg, pos::Tuple, k::BoundKeywords{:naive}, extra::NamedTuple) where {F}
    present = Pair{Symbol, Any}[]
    for (name, v) in pairs(k.values)
        v isa Absent || push!(present, name => v)
    end
    return _call_pos(func, arg, pos, merge((; present...), extra))
end

# All (the literal-only alternative): no keyword is ever absent, so every one is passed, statically.
@inline _call_kw(func::F, arg, pos::Tuple, k::BoundKeywords{:all}, extra::NamedTuple) where {F} =
    _call_pos(func, arg, pos, merge(k.values, extra))

# Split: one branch per keyword that can be absent, so each leaf is a keyword call whose names are
# known at compile time. 2^k leaves for k optional keywords, which is why registration caps `k`
# (`KW_SPLIT_MAX`) and falls back to `:naive` above it. A keyword that cannot be absent (a required
# one) adds no branch.
@generated function _call_kw(func::F, arg, pos::Tuple, k::BoundKeywords{:split, NamedTuple{names, T}},
                             extra::NamedTuple) where {F, names, T}
    n = length(names)
    vars = [Symbol(:v, i) for i in 1:n]
    loads = [:($(vars[i]) = getfield(k.values, $i)) for i in 1:n]
    leaf(present) = begin
        nt = isempty(present) ? :(NamedTuple()) :
             Expr(:tuple, [Expr(:(=), names[i], vars[i]) for i in present]...)
        :(return _call_pos(func, arg, pos, merge($nt, extra)))
    end
    tree(i, present) = if i > n
        leaf(present)
    elseif !(Absent <: fieldtype(T, i))
        tree(i + 1, [present; i])
    else
        :(if $(vars[i]) isa Absent
              $(tree(i + 1, present))
          else
              $(tree(i + 1, [present; i]))
          end)
    end
    return quote
        $(loads...)
        $(tree(1, Int[]))
    end
end

""" 
Determine how to call each handler based on the arguments it takes.

These branches are hardcoded because this invoker code is called on each and every 
request. This is a performance critical path and should be as fast as possible.

`parameters` is a `Tuple`, not a `Vector` (#37): `create_param_parser` builds it as a
concrete tuple so that `func(arg, parameters...)` splats statically-typed values into a
statically-known arity. Widening this back to `Vector` reintroduces the `Vector{Any}`
boxing on every parameterized request — nitro-core §7.
"""
function get_invoker_strategy(has_ctx_kwarg::Bool, has_req_kwarg::Bool, has_path_params::Bool, no_args::Bool)
    if no_args
        if has_req_kwarg && has_ctx_kwarg
            return function (func::Function, _::HandlerArgType, req::HTTP.Request, _::Nullable{Tuple})
                func(; request=req, context=getcontext(req))
            end
        elseif has_req_kwarg
            return function (func::Function, _::HandlerArgType, req::HTTP.Request, _::Nullable{Tuple})
                func(; request=req)
            end
        elseif has_ctx_kwarg
            return function (func::Function, _::HandlerArgType, req::HTTP.Request, _::Nullable{Tuple})
                func(; context=getcontext(req))
            end
        else
            return function (func::Function, _::HandlerArgType, _::HTTP.Request, _::Nullable{Tuple})
                func()
            end
        end
    elseif has_path_params
        if has_req_kwarg && has_ctx_kwarg
            return function (func::Function, arg::HandlerArgType, req::HTTP.Request, parameters::Nullable{Tuple})
                _invoke(func, arg, parameters, (; request=req, context=getcontext(req)))
            end
        elseif has_req_kwarg
            return function (func::Function, arg::HandlerArgType, req::HTTP.Request, parameters::Nullable{Tuple})
                _invoke(func, arg, parameters, (; request=req))
            end
        elseif has_ctx_kwarg
            return function (func::Function, arg::HandlerArgType, req::HTTP.Request, parameters::Nullable{Tuple})
                _invoke(func, arg, parameters, (; context=getcontext(req)))
            end
        else
            return function (func::Function, arg::HandlerArgType, _::HTTP.Request, parameters::Nullable{Tuple})
                _invoke(func, arg, parameters, NamedTuple())
            end
        end
    else
        if has_req_kwarg && has_ctx_kwarg
            return function (func::Function, arg::HandlerArgType, req::HTTP.Request, _::Nullable{Tuple})
                func(arg; request=req, context=getcontext(req))
            end
        elseif has_req_kwarg
            return function (func::Function, arg::HandlerArgType, req::HTTP.Request, _::Nullable{Tuple})
                func(arg; request=req)
            end
        elseif has_ctx_kwarg
            return function (func::Function, arg::HandlerArgType, req::HTTP.Request, _::Nullable{Tuple})
                func(arg; context=getcontext(req))
            end
        else
            return function (func::Function, arg::HandlerArgType, _::HTTP.Request, _::Nullable{Tuple})
                func(arg)
            end
        end
    end
end



"""
    select_handler(::Type{T})

This base case, returns a handler for `HTTP.Request` objects.
"""
function select_handler(::Type{T}, has_ctx_kwarg::Bool, has_req_kwarg::Bool, has_path_params::Bool; no_args=false) where {T}
    invoker = get_invoker_strategy(has_ctx_kwarg, has_req_kwarg, has_path_params, no_args)
    function (req::HTTP.Request, func::Function; parameters::Nullable{Tuple}=nothing)
        invoker(func, req, req, parameters)
    end
end

"""
    select_handler(::Type{HTTP.Stream})

Returns a handler for `HTTP.Stream` types
"""
function select_handler(::Type{HTTP.Stream}, has_ctx_kwarg::Bool, has_req_kwarg::Bool, has_path_params::Bool; no_args=false)
    invoker = get_invoker_strategy(has_ctx_kwarg, has_req_kwarg, has_path_params, no_args)
    function (req::HTTP.Request, func::Function; parameters::Nullable{Tuple}=nothing)
        invoker(func, req.context[:stream], req, parameters)
    end
end

"""
    select_handler(::Type{HTTP.WebSockets.WebSocket})

Returns a handler for `HTTP.WebSockets.WebSocket`types
"""
function select_handler(::Type{HTTP.WebSockets.WebSocket}, has_ctx_kwarg::Bool, has_req_kwarg::Bool, has_path_params::Bool; no_args=false)
    invoker = get_invoker_strategy(has_ctx_kwarg, has_req_kwarg, has_path_params, no_args)
    function (req::HTTP.Request, func::Function; parameters::Nullable{Tuple}=nothing)
        # The handshake, the proxy-aware Origin check, the 426/400 for a request that is not a
        # valid upgrade (#384) and a refusal's logging live in core/transport.jl (#374).
        _upgrade_websocket!(ws -> invoker(func, ws, req, parameters), req)
    end
end

"""
first_arg_type(method::Method, httpmethod::String)

Determine the type of the first argument of a given method.
If the `httpmethod` is in `Constants.SPECIAL_METHODS`, the function will return the 
corresponding type from `TYPE_ALIASES` if it exists, or `Type{HTTP.Request}` as a default.
Otherwise, it will return the type of the second field of the method's signature.
"""
function first_arg_type(method::Method, httpmethod::String) :: Type
    if httpmethod in SPECIAL_METHODS
        return get(TYPE_ALIASES, httpmethod, HTTP.Request)
    else
        # either grab the first argument type or default to HTTP.Request
        field_types = fieldtypes(method.sig)
        return length(field_types) < 2 ? HTTP.Request : field_types[2]
    end
end


end