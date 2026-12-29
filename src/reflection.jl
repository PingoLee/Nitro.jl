module Reflection
using JSON
using ..Types
using ..Errors: ValidationError
using ..Util: parseparam, TypeMemo, memoized, memoized_type, reset!
using ..Util.BodyParsers: NITRO_READ_STYLE, _throw_field_utf8, binds_from_text

export splitdef, struct_builder, extract_struct_info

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


# ── Handler signatures: literal-only defaults (#984) ────────────────────────────────────────────
#
# Julia keeps no default values as data: `f(a, b = 1)` lowers to `f(a) = f(a, 1)` and `f(a, b)`,
# and the `1` exists only as code in the shorter method. Do not read that code and COMPUTE what it
# holds: that takes an interpreter of lowered IR, control flow included.
#
# So nothing in a default is computed. Whether a parameter HAS a default comes from the methods
# themselves: arities for positionals, `Base.kwarg_decl` for keywords, and the keyword sorter for a
# required keyword. A default's VALUE is read only when the forwarding method passes it as a
# literal, a `QuoteNode` or a `GlobalRef` to a constant (`_literal_defaults`); registration refuses
# anything else. Every argument is still passed, so the handler call stays static.
#
# What is read of lowered code is MATCHED, never run: the forwarders' literal arguments, the keyword
# sorter's `UndefKeywordError(:name)` (a required keyword), and a default that builds an extractor,
# so registration can refuse it. Callees and type arguments are looked up as constant global reads;
# nothing is called.

"""
    ExtractorDefault(type, configured)

A default that builds an extractor, as matched in lowered code: the extractor `type` it names
(`Json`, `Cookie`, `Claims`, …, possibly a `UnionAll`), and whether the call `configured` it, that is
passes anything besides the payload type: a `Claims` denial factory, a cookie name, or arguments no
constructor takes (a validator, `Json(T, f)`).
"""
struct ExtractorDefault
    type::Type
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

# The extractor a lowered value builds, if any: `X(T)` and `X{T}()` are plain; `X(T, f)`, `X{T}(f)`
# and every keyword form (`Claims{T}(; denied = …)`, through `Core.kwcall`) configure it. `X(T, f)`
# and `X{T}(f)` have no method; the call is never run, so it is still refused here with the typed
# spelling rather than left to fail as a `MethodError`.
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
        X = _resolve_ref(c.args[2], code)
        _is_extractor_type(X) || return nothing
        return ExtractorDefault(X, keyword || nargs > 0)
    end
    X = _resolve_ref(c, code)
    _is_extractor_type(X) || return nothing
    # `Json(T)` names the payload type as its one argument; a concrete alias (`const StrictBody =
    # Json{T}`, a `DataType`) names it already, so `StrictBody()` is the plain form.
    return ExtractorDefault(X, keyword || nargs != (X isa UnionAll ? 1 : 0))
end

# The default argument each forwarding method passes, by parameter name, with the lowered code it
# sits in: a shorter positional method calls `#self#` (positional defaults), and a method that calls
# the keyword body passes it the keyword defaults first, in `kwarg_decl` order. An argument that is
# one of the method's own parameters (a slot) is passed through, not a default, and is skipped.
function _forwarded_defaults(f::Function, full::Method, kwall::Vector{Symbol})
    out = Dict{Symbol, Tuple{Any, Vector{Any}, Bool}}()
    groups = Dict{Symbol, Vector{Symbol}}()
    posnames = Base.method_argnames(full)[2:end]
    body = isempty(kwall) ? nothing : _keyword_body(f, full)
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
        # A shorter method that calls `#self#` forwards defaults; the full method calling itself
        # is recursion (`h(req, n) = … h(req, n + 1)`), not a forwarder.
        if callee isa Core.SlotNumber && callee.id == 1 && m.nargs < full.nargs
            names, vals = posnames, args
        elseif body !== nothing && _callee_value(callee, code, f) === body && length(args) > length(kwall)
            nk = length(kwall)
            names = vcat(kwall, posnames)
            vals = vcat(args[1:nk], args[nk+2:end])
        else
            continue
        end
        # A forwarder that runs a statement feeding nothing it passes -- `(check(x) || error(); 1)`
        # lowers to the check, then a call passing the literal `1` -- holds a computed default even
        # though the value it passes is a literal: binding the literal would skip the statement.
        # Every default it supplies is then marked computed, so `_literal_defaults` reads none of
        # them; the extractor match still sees each value, so a configured one is refused as such.
        tainted = _runs_unused_statements(code, ret.val.id)
        supplied = Symbol[]
        for (name, v) in zip(names, vals)
            v = _deref(v, code)
            (v isa Core.SlotNumber || v isa Core.Argument) && continue
            out[name] = (v, code, tainted)
            push!(supplied, name)
        end
        # Which default runs the statement is not recorded in lowered code, so a tainted
        # forwarder's refusal names every default it supplies.
        tainted && foreach(name -> (groups[name] = supplied), supplied)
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
            out[name] = (v, code, false)
        end
    end
    return out, groups
end

# The keyword body function of `f`, whose signature carries the keywords' declared types. For a
# top-level function, `Base.bodyfunction` finds it by name. A closure -- a handler defined inside a
# function, or with a capture -- keeps it in a FIELD instead: its positional method's call is
# `Core.getfield(#self#, Symbol("#h#1"))(defaults..., #self#, args...)`, so that field of `f` is
# read. Reading a field runs nothing.
function _keyword_body(f::Function, full::Method)
    body = Base.bodyfunction(full)
    body === nothing || return body
    code = Base.uncompressed_ast(full).code
    ret = code[end]
    (ret isa Core.ReturnNode && isdefined(ret, :val) && ret.val isa Core.SSAValue) || return nothing
    call = code[ret.val.id]
    (call isa Expr && call.head === :call) || return nothing
    return _callee_value(call.args[1], code, f)
end

# The value a lowered callee names: a constant global (`_resolve_ref`), or a field of the handler
# closure itself, `Core.getfield(#self#, :name)`. Nothing is called.
function _callee_value(@nospecialize(x), code::Vector{Any}, f::Function)
    x isa Core.SSAValue && (x = code[x.id])
    if x isa Expr && x.head === :call && length(x.args) == 3 &&
       _resolve_ref(x.args[1], code) === Core.getfield &&
       x.args[2] isa Core.SlotNumber && x.args[2].id == 1 && x.args[3] isa QuoteNode
        name = x.args[3].value
        (name isa Symbol && hasfield(typeof(f), name)) || return nothing
        return getfield(f, name)
    end
    return _resolve_ref(x, code)
end

# Whether the forwarding method `code` runs a statement that feeds nothing its final call (at
# `callidx`) passes. Allowed besides the call and its return: the statements its callee and
# arguments are built from (followed through SSA values), plain values (a `GlobalRef`, a literal),
# and a slot assigned one of those. A call, a `new`, or any control flow is a computation.
function _runs_unused_statements(code::Vector{Any}, callidx::Int)::Bool
    used = falses(length(code))
    stack = Int[callidx]
    while !isempty(stack)
        i = pop!(stack)
        used[i] && continue
        used[i] = true
        _push_feeders!(stack, code[i], code)
    end
    for (i, st) in enumerate(code)
        used[i] && continue
        st isa Core.ReturnNode && continue
        _plain(st) && continue
        st isa Core.NewvarNode && continue
        if st isa Expr && st.head === :(=) && st.args[1] isa Core.SlotNumber
            rhs = st.args[2]
            (_plain(rhs) || (rhs isa Core.SSAValue && used[rhs.id])) && continue
        end
        return true
    end
    return false
end

# The statements `x` reads: an SSA value's statement, and every assignment to a slot it reads (a
# value passed through a local, `_3 = %new(…)`, then `_3`).
function _push_feeders!(stack::Vector{Int}, @nospecialize(x), code::Vector{Any})
    if x isa Core.SSAValue
        push!(stack, x.id)
    elseif x isa Core.SlotNumber
        for (j, st) in enumerate(code)
            st isa Expr && st.head === :(=) && st.args[1] == x && push!(stack, j)
        end
    elseif x isa Expr
        for a in (x.head === :(=) ? x.args[2:end] : x.args)
            _push_feeders!(stack, a, code)
        end
    end
    return stack
end

# A value lowering writes inline: a literal, a quoted value or a global read.
_plain(@nospecialize(x)) = !(x isa Expr || x isa Core.SSAValue || x isa Core.GotoNode ||
                             x isa Core.GotoIfNot || x isa Core.EnterNode || x isa Core.ReturnNode ||
                             x isa Core.PhiNode || x isa Core.SlotNumber || x isa Core.Argument)

# Follows an SSA value through what lowering puts between a default and the call that passes it:
# a statement that is a plain value (`%1 = 4`), and a read of a slot assigned exactly once
# (`_3 = %1`). Stops at a call, which stays an SSA value for `_extractor_build`, and at a slot assigned
# more than once (control flow), which stays a slot and so is not a default this can read.
function _deref(@nospecialize(v), code::Vector{Any})
    through_slot = false
    for _ in 1:length(code)
        if v isa Core.SSAValue
            st = code[v.id]
            st isa Expr && return v
            v = st
        elseif v isa Core.SlotNumber
            # The walk may pass through ONE slot, the local that holds this parameter's default.
            # A second is a default that names another parameter (`b = a`, an ordered keyword
            # default, lowers to `_4 = _3`): its value is `a`'s in this call, known only per
            # request, so it stays a slot and is not read.
            through_slot && return v
            through_slot = true
            rhs = _single_assignment(v, code)
            rhs isa _NoSingleAssignment && return v
            v = rhs
        else
            return v
        end
    end
    return v
end

# The value assigned to `slot`, when the code assigns it exactly once; else the marker. A loop
# rather than a comprehension, which would capture `slot` in a closure (the #364 boxing scan).
struct _NoSingleAssignment end
function _single_assignment(slot::Core.SlotNumber, code::Vector{Any})
    found = _NoSingleAssignment()
    n = 0
    for st in code
        if st isa Expr && st.head === :(=) && st.args[1] == slot
            n += 1
            found = st.args[2]
        end
    end
    return n == 1 ? found : _NoSingleAssignment()
end

# The defaults that build an extractor, by parameter name.
function _extractor_defaults(forwarded)
    out = Dict{Symbol, ExtractorDefault}()
    for (name, (v, code, _)) in forwarded
        d = _extractor_build(v, code)
        d === nothing || (out[name] = d)
    end
    return out
end

# Literal-only defaults (#984): a default is read only when the forwarder passes it as a literal (a
# number, a string, a `Bool`, `nothing`), a `QuoteNode` (`:asc`), or a `GlobalRef` to a constant
# binding (`DEFAULT_LIMIT`, `missing`, `Inf`). Anything computed is an SSA value in the forwarder
# and has no entry here, so registration refuses it. Nothing is evaluated: a literal is the value
# itself, a constant is one global read.
struct NotLiteral end
function _literal_defaults(forwarded)
    out = Dict{Symbol, Any}()
    for (name, (v, code, tainted)) in forwarded
        tainted && continue   # the forwarder runs more than the value it passes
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
required_keywords(f::Function)::Vector{Symbol} = _required_keywords(typeof(f))
# The same of a type's keyword constructor, as `@kwdef` defines it (#1102).
required_keywords(::Type{T}) where {T} = _required_keywords(Type{T})

function _required_keywords(@nospecialize(F::Type))::Vector{Symbol}
    out = Symbol[]
    for km in methods(Core.kwcall, Tuple{NamedTuple, F, Vararg{Any}})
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

The parameters of handler `f` (#984). Positional parameters come from its longest method; one past
the shortest method's arity has a default. Keywords come from `Base.kwarg_decl`, their types from
the keyword body's signature, and a keyword the sorter refuses when absent (`required_keywords`) has
no default. `request` and `context` are left out: Nitro passes them itself. `kwargs` is never cut by
`start`, which counts positional parameters only (#980).

No default value is computed. `literal_defaults` maps a parameter to its default when that is a
literal, a quoted symbol or a constant (`_literal_defaults`), and `extractor_defaults` to the
extractor its default builds, as matched in lowered code; registration
(`apply_literal_defaults`, `refuse_default_configuration`) refuses everything else.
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
        body = _keyword_body(f, full)
        # No body found is unexpected; the keywords then bind as `Any`.
        body_types = body === nothing ? ntuple(_ -> Any, length(kwall) + 1) :
                     fieldtypes(first(methods(body)).sig)
        required = required_keywords(f)
        for (i, name) in enumerate(kwall)
            name in _INJECTED_KEYWORDS && continue
            push!(keyword_args, Param(name = name, type = body_types[1 + i],
                                      hasdefault = name ∉ required))
        end
    end

    args = params[start:end]
    sig = vcat(args, keyword_args)
    forwarded, tainted_groups = _forwarded_defaults(f, full, kwall)
    return (
        name = full.name,
        args = args,
        kwargs = keyword_args,
        sig = sig,
        extractor_defaults = _extractor_defaults(forwarded),
        literal_defaults = _literal_defaults(forwarded),
        tainted_defaults = tainted_groups,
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
const TAKES_FORM_TEXT = TypeMemo()
const BINDS_BY_KEYWORD = TypeMemo()
const REACHES_KEYWORD = TypeMemo()
function __init__()
    reset!(KW_CONSTRUCTIBLE)
    reset!(TAKES_FORM_TEXT)
    reset!(BINDS_BY_KEYWORD)
    reset!(REACHES_KEYWORD)
end

"""
    kw_constructible(T) :: Bool

Whether `T` has a keyword constructor accepting every one of its fields -- what `Base.@kwdef`
defines -- so a binder can build it by keyword and let absent fields take their defaults.
Memoized per type (`TypeMemo`).
"""
kw_constructible(::Type{T}) where {T} = memoized(_kw_constructible, KW_CONSTRUCTIBLE, T)
_kw_constructible(@nospecialize(T)) = hasmethod(T, Tuple{}, fieldnames(T))

"""
    takes_form_text(T) :: Bool

Whether one text value of a multipart form binds a field of type `T`, a type with one member (#1185): the
text itself, or what `binds_from_text` names. Never a struct or a container, which `parseparam` would read
as JSON. Memoized: `binds_from_text` searches the method table.
"""
takes_form_text(::Type{T}) where {T} = memoized(_takes_form_text, TAKES_FORM_TEXT, T)
_takes_form_text(@nospecialize(T)) = String <: T || binds_from_text(T)

# StructUtils is reached through JSON, whose typed-parse API is built on it, so it is not a dependency
# of Nitro's own.
const _SU = JSON.StructUtils

"""
    binds_by_keyword(T) :: Bool

Whether a JSON object binds to `T` through its keyword constructor: a struct that has one and does not
speak StructUtils (field tags or defaults), which JSON.jl honors itself. Asked for every `Json{T}`
request and every field of a keyword-bound struct, so memoized per type (#493): uncached, the
`hasmethod` behind `kw_constructible` costs ~1 µs, three times the parse of a small body.
"""
binds_by_keyword(::Type{T}) where {T} = memoized(_binds_by_keyword, BINDS_BY_KEYWORD, T)
function _binds_by_keyword(@nospecialize(T)) :: Bool
    # A `Tuple` is a struct type whose fields have no names, which `hasmethod` cannot be asked about.
    T isa DataType && isstructtype(T) && !(T <: Tuple) || return false
    style = _SU.DefaultStyle()
    isempty(_SU.fieldtags(style, T)) && isempty(_SU.fielddefaults(style, T)) || return false
    return _kw_constructible(T)
end

"""
    reaches_keyword(T) :: Bool

Whether Nitro walks a JSON value for `T` itself, so that the `@kwdef` defaults in it apply: `T` binds by
keyword, or is a `Vector`, a `Dict` or a `Union` with `Nothing`/`Missing` of such a type, at any depth.
The search does not enter a struct's fields. Any other `T` is JSON.jl's to build.

Memoized per type, and compiled once for all of them: it is asked about every type a body binds, and a
specialization for each one is time added to that type's first request.
"""
reaches_keyword(@nospecialize(T)) :: Bool = memoized_type(_reaches_keyword, REACHES_KEYWORD, T)
_reaches_keyword(@nospecialize(T)) :: Bool = _binds_by_keyword(T) || _holds_keyword(T)

function _holds_keyword(@nospecialize(T)) :: Bool
    if T isa Union
        inner = non_null(T)
        inner isa Union && return false       # two other types: JSON.jl's rules
    elseif T isa DataType && T <: Vector
        inner = eltype(T)
    elseif T isa DataType && T <: Dict
        inner = valtype(T)
    else
        return false
    end
    return _holds_keyword(inner) || (_binds_by_keyword(inner) && _built_by_fields(inner))
end

non_null(@nospecialize(T)) = Base.typesplit(Base.typesplit(T, Nothing), Missing)

# Whether StructUtils builds a `T` field by field, with no construction of the application's: a `make`
# or `lift` for the type decides what a value inside a container binds, and must go on deciding it.
struct _NoOwnMake end
function _built_by_fields(@nospecialize(T)) :: Bool
    style = NITRO_READ_STYLE
    fieldcount(T) > 0 && _SU.structlike(style, T) && !_SU.noarg(style, T) && !_SU.dictlike(style, T) && !_SU.arraylike(style, T) ||
        return false
    makes(X) = Set{Method}(methods(_SU.make, Tuple{Any, Type{X}, Any}))
    return makes(T) == makes(_NoOwnMake)
end

"""
    struct_builder(::Type{T}, source::AbstractDict) :: T

Build a `T` from a map the client supplied: the query string (`Query{T}`), a form body
(`Form{T}`), the headers (`Header{T}`), the path parameters (`Path{T}`), or one object of a JSON
body (`JsonFragment{T}`).

The walk is over **`T`'s fields, never the map's keys** (#306). Each field is looked up by its name
as a `String`, so a key the client sent that is not a field is never touched. Building
`Dict(Symbol(k) => v ...)` over the client's map would intern every key it holds, and Julia never
frees an interned `Symbol`: a login form flooded with unique junk keys would grow the process by ~47
MB per million keys, for good.

Each present value binds through `bind_value`, the same rules scalar path and query
parameters follow. A `@kwdef` struct is built by keyword, so an absent field takes its declared
default; a plain struct is built positionally, and an absent field binds `nothing` or `missing`
if its type admits one. Any other absent field is a `ValidationError` naming the field. A target
that is itself a dictionary type keeps every key and binds each value the same way.

The binding is generated per type (#537): one unrolled step per field, with its key a literal and
its type folded, so nothing about `T` is looked up per request. A `Vector` field takes every value of a
repeated key when `source` is a `RepeatedFields`, which only `Query{T}` and `Form{T}` pass (#1167). A plain struct ends in a static
`T(v1, …, vn)`. A `@kwdef` struct with every field present ends in a static `T(; a = v1, …)`. With a
field absent, the present ones go to `kw_construct`, which leaves declared defaults to the
constructor: which fields are absent is known only per request, and a default can only apply by
omitting its keyword.
"""
function struct_builder(::Type{T}, source::AbstractDict) :: T where {T}
    T <: AbstractDict && return dict_builder(T, source)
    kw_constructible(T) && return bind_by_keyword(T, source)
    return bind_positionally(T, source)
end

"""
    list_eltype(T) -> Union{Type, Nothing}

The element type when `T` is a list the query string or a form fills from a repeated key (#1167): a
`Vector{E}`, or one that also admits `nothing` or `missing`. `nothing` for any other type.
"""
function list_eltype(@nospecialize(T))
    U = Base.typesplit(Base.typesplit(T, Nothing), Missing)
    return U !== Union{} && !(U isa Union) && U <: Vector ? eltype(U) : nothing
end

# A query string or a form for a struct with a list field: `last` is what every other field reads, one
# value per key, and `pairs` is every value in the order sent.
struct RepeatedFields <: AbstractDict{String, String}
    last::Dict{String, String}
    pairs::Vector{Pair{String, String}}
    source::String      # what a refusal calls a field: "query parameter", "form field"
end
Base.haskey(r::RepeatedFields, key::String) = haskey(r.last, key)
Base.getindex(r::RepeatedFields, key::String) = r.last[key]
Base.length(r::RepeatedFields) = length(r.last)
Base.iterate(r::RepeatedFields, state...) = iterate(r.last, state...)

# Every value sent for `key`, in order. The `Dict` was checked for UTF-8 and holds only the last value,
# so the others are checked here.
function repeated_values(pairs::Vector{Pair{String, String}}, key::String, source::String)
    values = String[]
    for (k, v) in pairs
        k == key || continue
        isvalid(v) || _throw_field_utf8(source, key)
        push!(values, v)
    end
    return values
end

function bind_list(::Type{E}, r::RepeatedFields, key::String) where {E}
    out = E[]
    for value in repeated_values(r.pairs, key, r.source)
        push!(out, parseparam(E, value))
    end
    return out
end

# How the generated binders read one field that is present. Any source but a `RepeatedFields` gets the
# plain expression, so a struct without a list costs what it did.
function _field_expr(source::Type, @nospecialize(FT), key::String)
    E = source <: RepeatedFields ? list_eltype(FT) : nothing
    return E === nothing ? :(bind_value($FT, source[$key])) : :(bind_list($E, source, $key))
end

# What the generated binders need of `T`: a concrete struct whose fields have names. Anything
# else (a `Tuple`, an abstract type) takes the reflective walk, which fails for it.
_generated_binder_target(T) = T isa DataType && !isabstracttype(T) && all(n -> n isa Symbol, fieldnames(T))

"""
    has_list_field(T) :: Bool

Whether the struct `T` has a field that a repeated key fills. A constant per type, so a struct without
one takes the plain path at no cost.
"""
@generated has_list_field(::Type{T}) where {T} =
    !(T <: AbstractDict) && _generated_binder_target(T) && any(F -> list_eltype(F) !== nothing, fieldtypes(T))

@generated function bind_by_keyword(::Type{T}, source::AbstractDict) where {T}
    _generated_binder_target(T) || return :(reflective_struct_builder(T, source, true))
    names = fieldnames(T)
    keys = map(String, names)
    types = fieldtypes(T)
    present = [Symbol(:present_, i) for i in eachindex(names)]
    lookups = [:($(present[i]) = haskey(source, $(keys[i]))) for i in eachindex(names)]
    all_present = isempty(names) ? true : foldl((a, b) -> :($a && $b), present)
    # Keyword values evaluate left to right, so the fields bind in declaration order.
    kws = [Expr(:kw, names[i], _field_expr(source, types[i], keys[i])) for i in eachindex(names)]
    pushes = [:($(present[i]) && push!(kwargs, $(QuoteNode(names[i])) => $(_field_expr(source, types[i], keys[i]))))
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
        :($(values[i]) = haskey(source, $key) ? $(_field_expr(source, FT, key)) : $absent)
    end
    # A `NamedTuple` from a tuple of its values, as in `reflective_struct_builder`.
    construct = T <: NamedTuple ? :(T(($(values...),))) : :(T($(values...)))
    return quote
        $(steps...)
        return $construct
    end
end

# The walk for the targets the generated binders do not take.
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
    # method for it), as for `Query{@NamedTuple{a::Int, b::String}}`.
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
- a JSON array for a `Vector` that holds a `@kwdef` struct (`reaches_keyword`) binds each element by
  these rules, so its defaults apply too;
- anything else is converted by `StructUtils.make` under Nitro's read style.
"""
function bind_value(::Type{FT}, value) where {FT}
    value isa FT && return value
    value isa AbstractString && return parseparam(FT, String(value))
    if value isa AbstractDict
        RT = Base.nonnothingtype(FT)
        RT isa DataType && isstructtype(RT) && return struct_builder(RT, value)
    end
    if value isa AbstractVector && reaches_keyword(FT)
        VT = non_null(FT)
        VT <: Vector && return bind_elements(eltype(VT), value)
    end
    return JSON.StructUtils.make(FT, value, NITRO_READ_STYLE)
end

"""
    bind_fragment(::Type{T}, value) :: T

Bind the value of a `JsonFragment{T}`: a JSON array for a `T` that is itself a list, a set or a tuple binds as a
field of that type does (`bind_value`), and any other `T` takes a JSON object.
"""
function bind_fragment(::Type{T}, value) where {T}
    T <: Union{AbstractArray, AbstractSet, Tuple} && value isa AbstractVector && return bind_value(T, value)
    return struct_builder(T, value)
end

function bind_elements(::Type{E}, values::AbstractVector) where {E}
    out = E[]
    for value in values
        push!(out, bind_value(E, value))
    end
    return out
end

"""
    kw_build(T, kwargs) :: T

[`kw_construct`](@ref), with a shortcut for a body that sent every field: the static call
`T(; a = v1, …)`, as `bind_by_keyword` makes it. A runtime keyword call costs about 1 µs, which a list
pays for each of its elements. Behind a barrier, on an instance (see `json_bind`), so that it is
compiled only for a type that receives such a body.
"""
function kw_build(::Type{T}, kwargs::Vector{Pair{Symbol, Any}}) :: T where {T}
    length(kwargs) == fieldcount(T) && return Base.inferencebarrier(FullBuild{T}())(kwargs) :: T
    return kw_construct(T, kwargs)
end

struct FullBuild{T} end
@generated function (::FullBuild{T})(kwargs::Vector{Pair{Symbol, Any}}) :: T where {T}
    names, types = fieldnames(T), fieldtypes(T)
    v = [Symbol(:value_, i) for i in eachindex(names)]
    reads = Any[:($(v[i]) = _keyword_value(kwargs, $(QuoteNode(names[i])), $i)) for i in eachindex(names)]
    typed = foldr((a, b) -> :($a && $b), Any[:($(v[i]) isa $(types[i])) for i in eachindex(names)]; init = true)
    kws = Any[Expr(:kw, names[i], :($(v[i])::$(types[i]))) for i in eachindex(names)]
    return quote
        $(reads...)
        $typed && return T(; $(kws...))
        return kw_construct(T, kwargs)
    end
end

# The value of `name`, which is at `i` when the client sent the fields in the order they are declared.
function _keyword_value(kwargs::Vector{Pair{Symbol, Any}}, name::Symbol, i::Int)
    kwargs[i].first === name && return kwargs[i].second
    return kwargs[findfirst(p -> p.first === name, kwargs)::Int].second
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
