module Reflection
using Base: @kwdef
using JSON
using ..Types
using ..Errors: ValidationError
using ..Util: parseparam, TypeMemo, memoized, reset!
using ..Util.BodyParsers: NITRO_READ_STYLE

export splitdef, struct_builder, extract_struct_info

"""
Helper function to access the underlying value of any global references
"""
function getargvalue(arg)
    return isa(arg, GlobalRef) ? getfield(arg.mod, arg.name) : arg
end

"""
Return all parameter name & types and keyword argument names from a function
"""
function getsignames(f::Function; start=2)
    return getsignames(methods(f), start=start)
end

"""
Return parameter name & types and keyword argument names from a list of methods
"""
function getsignames(func_methods::Base.MethodList; start=2)
    arg_names = Vector{Symbol}()
    arg_types = Vector{Type}()
    kwarg_names = Vector{Symbol}()

    # track position & types of parameters in the function signature
    positions = Dict{Symbol, Int}()
    for m in func_methods
        argnames = Base.method_argnames(m)[start:end]
        argtypes = fieldtypes(m.sig)[start:end]
        for (i, (argname, type)) in enumerate(zip(argnames, argtypes))
            if argname ∉ arg_names
                push!(arg_names, argname)
                push!(arg_types, type)
                positions[argname] = i
            end
        end
        for kwarg in Base.kwarg_decl(m)
            if kwarg ∉ kwarg_names && kwarg != :...
                push!(kwarg_names, kwarg)
            end
        end
    end
    return arg_names, arg_types, kwarg_names
end

function walkargs(predicate::Function, expr)
    if isdefined(expr, :args)
        for arg in expr.args
            if predicate(arg) || walkargs(predicate, arg)
                return true
            end
        end
    end
    return false
end
# ── Handler signatures without default VALUES (#984 spike) ──────────────────────────────────────
#
# Julia keeps no default values as data: `f(a, b = 1)` lowers to `f(a) = f(a, 1)` and `f(a, b)`,
# and the `1` exists only as code in the shorter method. Nitro used to read that code and compute
# what it found (`reconstruct`, an IR interpreter since #973). This spike never needs the value:
# whether a parameter HAS a default comes from the methods themselves (arities for positionals,
# `Base.kwarg_decl` for keywords, the keyword sorter for a required keyword), and an absent
# parameter is left out of the call, so Julia applies its own default.
#
# What it still reads of lowered code is MATCHED, never run: the keyword sorter's
# `UndefKeywordError(:name)` (a required keyword), and a default that builds an extractor, so a
# configured one can be refused at registration. Callees and type arguments are looked up as
# constant global reads; nothing is called.

"""
    ExtractorDefault(configured)

A default that builds an extractor, as matched in lowered code. `configured` is true when the call
passes anything besides the payload type: a validator, a `Claims` denial factory, a cookie name.
"""
struct ExtractorDefault
    configured::Bool
end

# The value of a constant global binding a lowered expression names, without running anything: an
# SSA value is followed to its statement, a `GlobalRef` read when it is a constant, and
# `Base.getproperty(Mod, :x)` (a qualified name, `Nitro.Json`) read the same way. Anything else is
# `nothing`.
function _resolve_ref(@nospecialize(x), code::Vector{Any})
    x isa Core.SSAValue && return _resolve_ref(code[x.id], code)
    if x isa GlobalRef
        isdefined(x.mod, x.name) && isconst(x.mod, x.name) || return nothing
        return getglobal(x.mod, x.name)
    end
    if x isa Expr && x.head === :call && length(x.args) == 3 &&
       _resolve_ref(x.args[1], code) === Base.getproperty
        m = _resolve_ref(x.args[2], code)
        s = x.args[3]
        (m isa Module && s isa QuoteNode && s.value isa Symbol) || return nothing
        (isdefined(m, s.value) && isconst(m, s.value)) || return nothing
        return getglobal(m, s.value)
    end
    return nothing
end

_is_extractor_type(@nospecialize(x)) = x isa Type && x <: Extractor

# The extractor a lowered value builds, if any: `X(T)` and `X{T}()` are plain; `X(T, f)`,
# `X{T}(f)` and every keyword form (`Claims{T}(; denied = …)`, through `Core.kwcall`) configure it.
function _extractor_build(@nospecialize(x), code::Vector{Any})::Union{ExtractorDefault, Nothing}
    x isa Core.SSAValue && (x = code[x.id])
    (x isa Expr && x.head === :call) || return nothing
    callee = x.args[1]
    nargs = length(x.args) - 1
    keyword = false
    if _resolve_ref(callee, code) === Core.kwcall
        length(x.args) >= 3 || return nothing
        keyword = true
        callee = x.args[3]
        nargs = length(x.args) - 3
    end
    c = callee isa Core.SSAValue ? code[callee.id] : callee
    if c isa Expr && c.head === :call && length(c.args) >= 2 &&
       _resolve_ref(c.args[1], code) === Core.apply_type
        _is_extractor_type(_resolve_ref(c.args[2], code)) || return nothing
        return ExtractorDefault(keyword || nargs > 0)
    end
    _is_extractor_type(_resolve_ref(c, code)) || return nothing
    return ExtractorDefault(keyword || nargs != 1)
end

# The default argument each forwarding method passes, by parameter name, with the lowered code it
# sits in: a shorter positional method calls `#self#` (positional defaults), and a method that calls
# the keyword body passes it the keyword defaults first, in `kwarg_decl` order. An argument that is
# one of the method's own parameters (a slot) is passed through, not a default, and is skipped.
function _forwarded_defaults(f::Function, full::Method, kwall::Vector{Symbol})
    out = Dict{Symbol, Tuple{Any, Vector{Any}}}()
    posnames = Base.method_argnames(full)[2:end]
    body = isempty(kwall) ? nothing : Base.bodyfunction(full)
    for m in methods(f)
        code = Base.uncompressed_ast(m).code
        n = length(code)
        n >= 2 || continue
        ret = code[n]
        (ret isa Core.ReturnNode && isdefined(ret, :val) && ret.val isa Core.SSAValue) || continue
        call = code[ret.val.id]
        (call isa Expr && call.head === :call) || continue
        callee = call.args[1]
        args = call.args[2:end]
        if callee isa Core.SlotNumber && callee.id == 1
            names, vals = posnames, args
        elseif body !== nothing && _resolve_ref(callee, code) === body && length(args) > length(kwall)
            nk = length(kwall)
            names = vcat(kwall, posnames)
            vals = vcat(args[1:nk], args[nk+2:end])
        else
            continue
        end
        for (name, v) in zip(names, vals)
            v = _deref(v, code)
            (v isa Core.SlotNumber || v isa Core.Argument) && continue
            out[name] = (v, code)
        end
    end
    # A keyword whose positional method never reaches the body -- one declared after a required
    # keyword, whose absence throws first -- has its default only in the keyword sorter:
    # `Core.isdefined(nt, :name)`, `goto L if not`, and at `L` the default, assigned (`_5 = 4`) when
    # it is a value, or computed from `L` on.
    for km in methods(Core.kwcall, Tuple{NamedTuple, typeof(f), Vararg{Any}})
        code = Base.uncompressed_ast(km).code
        for (i, st) in enumerate(code)
            (st isa Expr && st.head === :call && length(st.args) == 3) || continue
            _resolve_ref(st.args[1], code) === Core.isdefined || continue
            q = st.args[3]
            (q isa QuoteNode && q.value isa Symbol) || continue
            name = q.value
            haskey(out, name) && continue
            i < length(code) || continue
            br = code[i + 1]
            (br isa Core.GotoIfNot && br.cond == Core.SSAValue(i)) || continue
            target = code[br.dest]
            v = target isa Expr && target.head === :(=) ? target.args[2] : Core.SSAValue(br.dest)
            out[name] = (v, code)
        end
    end
    return out
end

# Follows an SSA value through what lowering puts between a default and the call that passes it:
# a statement that is a plain value (`%1 = 4`), and a read of a slot assigned exactly once
# (`_3 = %1`). Stops at a call, which stays an SSA value for `_extractor_build`, and at a slot assigned
# more than once (control flow), which stays a slot and so is not a default this can read.
function _deref(@nospecialize(v), code::Vector{Any})
    for _ in 1:length(code)
        if v isa Core.SSAValue
            st = code[v.id]
            st isa Expr && return v
            v = st
        elseif v isa Core.SlotNumber
            rhs = Any[st.args[2] for st in code if st isa Expr && st.head === :(=) && st.args[1] == v]
            length(rhs) == 1 || return v
            v = only(rhs)
        else
            return v
        end
    end
    return v
end

# The defaults that build an extractor, by parameter name.
function _extractor_defaults(forwarded)
    out = Dict{Symbol, ExtractorDefault}()
    for (name, (v, code)) in forwarded
        d = _extractor_build(v, code)
        d === nothing || (out[name] = d)
    end
    return out
end

# The literal-only alternative (#984 spike, `DEFAULTS_MODE = :literal`): a default is read only when
# the forwarder passes it as a literal (a number, a string, a `Bool`, `nothing`), a `QuoteNode`
# (`:asc`), or a `GlobalRef` to a constant binding (`DEFAULT_LIMIT`, `missing`, `Inf`). Anything
# computed is an SSA value in the forwarder and has no entry here, so registration refuses it.
# Nothing is evaluated: a literal is the value itself, a constant is one global read.
struct NotLiteral end
function _literal_defaults(forwarded)
    out = Dict{Symbol, Any}()
    for (name, (v, code)) in forwarded
        if v isa QuoteNode
            out[name] = v.value
        elseif v isa GlobalRef
            isdefined(v.mod, v.name) && isconst(v.mod, v.name) && (out[name] = getglobal(v.mod, v.name))
        elseif !(v isa Expr || v isa Core.SSAValue || v isa Core.SlotNumber || v isa Core.Argument ||
                 v isa Core.NewvarNode || v isa Core.GotoNode)
            out[name] = v
        end
    end
    return out
end

"""
    required_keywords(f) :: Vector{Symbol}

The keywords of `f` declared without a default, matched in its keyword sorter's lowered code: Julia
compiles `h(req; id)` to a sorter that throws `UndefKeywordError(:id)` when `id` is not passed. The
statement is recognized, not run. (The alternative, catching that error from the call itself the
way `kw_construct` does, works too; it is not used here because it cannot tell the route a keyword
is required until a request has already been dispatched to it.)
"""
function required_keywords(f::Function)::Vector{Symbol}
    out = Symbol[]
    for km in methods(Core.kwcall, Tuple{NamedTuple, typeof(f), Vararg{Any}})
        for s in Base.uncompressed_ast(km).code
            (s isa Expr && s.head === :call && length(s.args) == 2) || continue
            c = s.args[1]
            (c isa GlobalRef && c.mod === Core && c.name === :UndefKeywordError) || continue
            a = s.args[2]
            name = a isa QuoteNode ? a.value : a
            name isa Symbol && name ∉ out && push!(out, name)
        end
    end
    return out
end

# Keywords Nitro passes itself; they are never bound from the request.
const _INJECTED_KEYWORDS = (:request, :context)


# Return the more specific type
function select_type(t1::Type, t2::Type)
    # case 1: only t1 is any
    if t1 == Any && t2 != Any
        return t2

    # case 2: only t2 is any
    elseif t2 == Any && t1 != Any
        return t1

    # case 3: Niether / Both types are Any, chose the more specific type
    else
        if t1 <: t2
            return t1
        elseif t2 <: t1
            return t2
        else
            # if the types are the same, return the first type
            return t1
        end
    end
end

# Merge two parameter objects, defaultint to the original params value
function mergeparams(p1::Param, p2::Param) :: Param
    return Param(
        name    = p1.name,
        type    = select_type(p1.type, p2.type),
        default = coalesce(p1.default, p2.default),
        hasdefault = p1.hasdefault || p2.hasdefault
    )
end

"""
    splitdef(f::Function; start = 1)

The parameters of handler `f`, without their default values (#984 spike). Positional parameters
come from its longest method; one past the shortest method's arity has a default. Keywords come from
`Base.kwarg_decl`, their types from the keyword body's signature, and a keyword the sorter refuses
when absent (`required_keywords`) has no default. `request` and `context` are left out: Nitro
passes them itself. `extractor_defaults` maps a parameter to the extractor its default builds, as
matched in lowered code, so registration can refuse a configured one.
"""
function splitdef(f::Function; start=1)
    ms = collect(methods(f))
    full = ms[argmax([m.nargs for m in ms])]
    minargs = minimum(m.nargs for m in ms)
    argnames = Base.method_argnames(full)
    argtypes = fieldtypes(full.sig)

    params = Vector{Param}()
    for i in 2:length(argnames)
        push!(params, Param(name = argnames[i], type = argtypes[i], hasdefault = i > minargs))
    end

    kwall = Symbol[k for k in Base.kwarg_decl(full) if !endswith(String(k), "...")]
    keyword_args = Vector{Param}()
    if !isempty(kwall)
        body_types = fieldtypes(first(methods(Base.bodyfunction(full))).sig)
        required = required_keywords(f)
        for (i, name) in enumerate(kwall)
            name in _INJECTED_KEYWORDS && continue
            push!(keyword_args, Param(name = name, type = body_types[1 + i],
                                      hasdefault = name ∉ required))
        end
    end

    args = params[start:end]
    sig = vcat(args, keyword_args)
    forwarded = _forwarded_defaults(f, full, kwall)
    return (
        name = full.name,
        args = args,
        kwargs = keyword_args,
        sig = sig,
        sig_map = Dict{Symbol,Param}(param.name => param for param in sig),
        extractor_defaults = _extractor_defaults(forwarded),
        literal_defaults = _literal_defaults(forwarded),
    )
end

"""
Used to extract the function signature from regular Julia Structs: names and types of every
constructor's parameters and keywords, merged by name. No defaults are read.
"""
function splitdef(t::DataType; start=1)
    names, types, kwnames = getsignames(methods(t); start = 2)
    sig = Param[Param(name = n, type = T) for (n, T) in zip(names, types)]
    append!(sig, Param[Param(name = k, type = Any) for k in kwnames if k ∉ names])
    sig = sig[start:end]
    sig_map = Dict{Symbol,Param}()
    for param in sig
        sig_map[param.name] = haskey(sig_map, param.name) ? mergeparams(sig_map[param.name], param) : param
    end
    return (name = nameof(t), args = sig, kwargs = Param[], sig = sig, sig_map = sig_map)
end


# Function to extract field names, types, and default values
function extract_struct_info(T::Type)
    field_names = fieldnames(T)
    type_map = Dict(name => fieldtype(T, name) for name in field_names)
    return (names=field_names, map=type_map)
end

const KW_CONSTRUCTIBLE = TypeMemo()
# #984 spike: `NITRO_SPIKE_DEFAULTS=literal` runs a whole process (the test suite) in the literal-only
# mode. Read at load, in `__init__`, never in the module body (CONTRIBUTING: no runtime side effects
# in module bodies).
function __init__()
    reset!(KW_CONSTRUCTIBLE)
    DEFAULTS_MODE[] = Symbol(get(ENV, "NITRO_SPIKE_DEFAULTS", "omit"))
    return nothing
end

"""
    kw_constructible(T) :: Bool

Whether `T` has a keyword constructor accepting every one of its fields -- what `Base.@kwdef`
defines -- so a binder can build it by keyword and let absent fields take their defaults.
Memoized per type (`TypeMemo`).
"""
kw_constructible(::Type{T}) where {T} = memoized(_kw_constructible, KW_CONSTRUCTIBLE, T)
_kw_constructible(::Type{T}) where {T} = hasmethod(T, Tuple{}, fieldnames(T))

"""
    struct_builder(::Type{T}, source::AbstractDict) :: T

Build a `T` from a map the client supplied: the query string (`Query{T}`), a form body
(`Form{T}`), the headers (`Header{T}`), the path parameters (`Path{T}`), or one object of a JSON
body (`JsonFragment{T}`).

The walk is over **`T`'s fields, never the map's keys** (#306). Each field is looked up by its name
as a `String`, so a key the client sent that is not a field is never touched. Building
`Dict(Symbol(k) => v ...)` over the client's map, as this used to, interned every key it held,
and Julia never frees an interned `Symbol`: a login form flooded with unique junk keys grew the
process by ~47 MB per million keys, for good.

Each present value binds through `bind_value`, the same rules scalar path and query
parameters follow. A `@kwdef` struct is built by keyword, so an absent field takes its declared
default; a plain struct is built positionally, and an absent field binds `nothing` or `missing`
if its type admits one. Any other absent field is a `ValidationError` naming the field. A target
that is itself a dictionary type keeps every key and binds each value the same way.

The binding is generated per type (#537): one unrolled step per field, with its key a literal and
its type folded, so nothing about `T` is looked up per request. A plain struct ends in a static
`T(v1, …, vn)`. A `@kwdef` struct with every field present ends in a static `T(; a = v1, …)`.
With a field absent, the present ones go to `kw_construct`, which leaves declared defaults to the
constructor exactly as before: which fields are absent is known only per request, and a default
can only apply by omitting its keyword.
"""
function struct_builder(::Type{T}, source::AbstractDict) :: T where {T}
    T <: AbstractDict && return dict_builder(T, source)
    kw_constructible(T) && return bind_by_keyword(T, source)
    return bind_positionally(T, source)
end

# What the generated binders need of `T`: a concrete struct whose fields have names. Anything
# else (a `Tuple`, an abstract type) takes the reflective walk, which fails for it exactly as
# it always has.
_generated_binder_target(T) = T isa DataType && !isabstracttype(T) && all(n -> n isa Symbol, fieldnames(T))

@generated function bind_by_keyword(::Type{T}, source::AbstractDict) where {T}
    _generated_binder_target(T) || return :(reflective_struct_builder(T, source, true))
    names = fieldnames(T)
    keys = map(String, names)
    types = fieldtypes(T)
    present = [Symbol(:present_, i) for i in eachindex(names)]
    lookups = [:($(present[i]) = haskey(source, $(keys[i]))) for i in eachindex(names)]
    all_present = isempty(names) ? true : foldl((a, b) -> :($a && $b), present)
    # Keyword values evaluate left to right, so the fields bind in declaration order, as before.
    kws = [Expr(:kw, names[i], :(bind_value($(types[i]), source[$(keys[i])]))) for i in eachindex(names)]
    pushes = [:($(present[i]) && push!(kwargs, $(QuoteNode(names[i])) => bind_value($(types[i]), source[$(keys[i])])))
              for i in eachindex(names)]
    return quote
        $(lookups...)
        $all_present && return T(; $(kws...))
        kwargs = Pair{Symbol, Any}[]
        $(pushes...)
        return kw_construct(T, kwargs)
    end
end

@generated function bind_positionally(::Type{T}, source::AbstractDict) where {T}
    _generated_binder_target(T) || return :(reflective_struct_builder(T, source, false))
    names = fieldnames(T)
    values = [Symbol(:value_, i) for i in eachindex(names)]
    steps = map(eachindex(names)) do i
        key, FT = String(names[i]), fieldtype(T, names[i])
        absent = Nothing <: FT ? nothing :
                 Missing <: FT ? missing :
                 :(throw(ValidationError($("Missing required field '$(names[i])'"))))
        :($(values[i]) = haskey(source, $key) ? bind_value($FT, source[$key]) : $absent)
    end
    # A `NamedTuple` from a tuple of its values, as in `reflective_struct_builder`.
    construct = T <: NamedTuple ? :(T(($(values...),))) : :(T($(values...)))
    return quote
        $(steps...)
        return $construct
    end
end

# The walk `struct_builder` did for every type before #537, kept for the targets the generated
# binders do not take.
function reflective_struct_builder(::Type{T}, source::AbstractDict, by_keyword::Bool) :: T where {T}
    if by_keyword
        kwargs = Pair{Symbol, Any}[]
        for name in fieldnames(T)
            key = String(name)
            haskey(source, key) || continue
            push!(kwargs, name => bind_value(fieldtype(T, name), source[key]))
        end
        return kw_construct(T, kwargs)
    end
    args = Any[]
    for name in fieldnames(T)
        key = String(name)
        ftype = fieldtype(T, name)
        if haskey(source, key)
            push!(args, bind_value(ftype, source[key]))
        elseif Nothing <: ftype
            push!(args, nothing)
        elseif Missing <: ftype
            push!(args, missing)
        else
            throw(ValidationError("Missing required field '$name'"))
        end
    end
    # A `NamedTuple` is built from a tuple of its values, not positionally (`T(args...)` has no
    # method for it); `Query{@NamedTuple{a::Int, b::String}}` bound this way before #306.
    T <: NamedTuple && return T(Tuple(args))
    return T(args...)
end

# A dictionary target keeps the client's keys, so they are only ever converted to the key type,
# never interned: `convert(Symbol, ::String)` has no method, and a `Symbol`-keyed target is
# refused at registration anyway (#306).
function dict_builder(::Type{T}, source::AbstractDict) :: T where {T <: AbstractDict}
    out = T()
    for (k, v) in source
        out[k] = bind_value(valtype(T), v)
    end
    return out
end

"""
    bind_value(::Type{FT}, value) :: FT

Bind one client-supplied value to a field of type `FT`:

- a string goes through `parseparam`, so a field binds exactly as a scalar path or query
  parameter of the same type would: `Nullable{T}`, enums (by integer or by name), `UUID`,
  `Date`, and JSON for anything `parse` does not cover. A JSON string `"24"` still binds an
  `Int` field;
- a value that already is an `FT` (a JSON number for a number field, `nothing` for a
  `Nullable` field, anything for an `Any` field) is taken as is;
- a JSON object for a struct field recurses into [`struct_builder`](@ref), so `@kwdef`
  defaults apply at every level;
- anything else is converted by `StructUtils.make` under Nitro's read style.
"""
function bind_value(::Type{FT}, value) where {FT}
    value isa FT && return value
    value isa AbstractString && return parseparam(FT, String(value))
    if value isa AbstractDict
        RT = Base.nonnothingtype(FT)
        RT isa DataType && isstructtype(RT) && return struct_builder(RT, value)
    end
    return JSON.StructUtils.make(FT, value, NITRO_READ_STYLE)
end

"""
    kw_construct(T, kwargs) :: T

Build a `@kwdef` struct from the keyword arguments of the fields that were present, the way
JSON.jl treats an absent field: the declared default, else the null the field's type admits,
else a `ValidationError`.
"""
function kw_construct(::Type{T}, kwargs::Vector{Pair{Symbol, Any}}) :: T where {T}
    # The keyword constructor applies every default itself, so a field it reports as undefined
    # has none -- fill in the null if its type takes one and try again. Each pass adds a field
    # that was not there before, so this runs at most `fieldcount(T)` times.
    while true
        try
            return T(; kwargs...)
        catch e
            e isa UndefKeywordError || rethrow()
            name = e.var
            # Only a keyword of `T`'s own constructor that we did not pass -- anything else was
            # thrown from deeper inside a default expression and is not ours to answer.
            (name in fieldnames(T) && !any(p -> p.first === name, kwargs)) || rethrow()
            ftype = fieldtype(T, name)
            if Nothing <: ftype
                push!(kwargs, name => nothing)
            elseif Missing <: ftype
                push!(kwargs, name => missing)
            else
                throw(ValidationError("Missing required field '$name'"))
            end
        end
    end
end


end
