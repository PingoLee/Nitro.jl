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

"""
    NoDefault

Placeholder `reconstruct` leaves in a signature slot that has no default it can evaluate at
registration time — a default that refers to another parameter (`b = a + 1`). It holds the slot
so later defaults keep their positions; `extract_defaults` treats it like a bare argument.
"""
struct NoDefault end

"""
    UnevaluableDefault(message, builds_extractor, control_flow = false)

Placeholder for a default expression that threw when evaluated at registration time, or that
refers to another parameter. `builds_extractor` is whether the expression may construct an
`Extractor` (see `builds_extractor`): registration refuses such a parameter (#423), because
without its default it would silently bind as a required query parameter named after the
argument — a route that answers 400 to every request, or one whose validator never runs.

`control_flow` marks a default whose value depends on a conditional that could not be followed
when the route was registered: a condition that is not evaluable there or not a `Bool`, a loop, or
a `try` (#974). Registration refuses such a parameter whether or not it builds an extractor, since
which branch the default takes is unknown.
"""
struct UnevaluableDefault
    message::String
    builds_extractor::Bool
    control_flow::Bool
end
UnevaluableDefault(message::AbstractString, builds_extractor::Bool) =
    UnevaluableDefault(String(message), builds_extractor, false)

"""
    NotInterpretable(what)

What `_interpret` throws for a node it does not evaluate: one that stands for something other
than a value (a parameter, an SSA value), or an expression other than a call or a closure's
construction. A default holding one is unevaluable at registration, like one that throws.
"""
struct NotInterpretable <: Exception
    what::String
end

Base.showerror(io::IO, e::NotInterpretable) =
    print(io, "it contains ", e.what, ", which is not evaluated when a route is registered")

# The lowered-IR nodes that do not stand for their own value.
const _IR_NODES = Union{Symbol, Core.SlotNumber, Core.SSAValue, Core.Argument, Core.GotoNode,
                        Core.GotoIfNot, Core.ReturnNode, Core.PiNode, Core.PhiNode, Core.PhiCNode,
                        Core.UpsilonNode, Core.NewvarNode, Core.EnterNode, LineNumberNode}

_describe(x::Core.SlotNumber) = "a parameter or local variable (slot $(x.id))"
_describe(x::Symbol) = "the bare name `$x`"
_describe(@nospecialize(x)) = "a `$(nameof(typeof(x)))` node"

"""
    _interpret(x)

Evaluate a lowered default expression, after `rebuild!` and `_substitute_self`, by walking it —
never with `eval` (#971). There, a default is a tree of calls over `GlobalRef`s, `QuoteNode`s and
literals: `Json{Item}(f)` is a call of `Core.apply_type(Json, Item)` on `f`.

- a `GlobalRef` is read with `getglobal`, a `QuoteNode` is its value, any other non-IR value is a
  literal;
- a `:call` evaluates its callee and its arguments, then calls it;
- a `:new` builds a closure, which is how a closure written in a default is lowered:
  `slot = %new(closure type, captures...)`. Only a concrete `Function` subtype with one value
  per field, and the field types are checked;
- a `:copyast` (a quoted expression, `:(a + b)`) is a copy of its expression;
- anything else (`:foreigncall`, `:static_parameter`, `:method`, …) throws `NotInterpretable`.

The reads and the calls go through `invokelatest`, so they see the latest world, as `eval` did.

Evaluating with `eval` meant evaluating into `Nitro.Core.Reflection`, which is a closed module
while another package precompiles: every default threw there, so a route registered from a
precompile workload, or in a module body serialized into a package image, bound differently from
the same route registered at run time. Evaluating in the handler's own module would not have
fixed it in general: that module is closed too when the handler comes from a third package.
"""
_interpret(x::GlobalRef) = Base.invokelatest(getglobal, x.mod, x.name)
_interpret(x::QuoteNode) = x.value
_interpret(x::_IR_NODES) = throw(NotInterpretable(_describe(x)))
function _interpret(x::Expr)
    if x.head === :call
        f = _interpret(x.args[1])
        args = Any[_interpret(arg) for arg in @view x.args[2:end]]
        return Base.invokelatest(f, args...)
    elseif x.head === :new
        return _new_closure(_interpret(x.args[1]), Any[_interpret(arg) for arg in @view x.args[2:end]])
    elseif x.head === :copyast
        # A quoted expression, `:(a + b)`: each evaluation gets its own copy.
        value = _interpret(x.args[1])
        return value isa Expr ? copy(value) : value
    end
    throw(NotInterpretable("a `$(x.head)` expression"))
end
_interpret(@nospecialize(x)) = x

function _new_closure(@nospecialize(T), fields::Vector{Any})
    (T isa DataType && T <: Function && isconcretetype(T) && fieldcount(T) == length(fields)) ||
        throw(NotInterpretable("a `new` of $T, which is not a closure with $(length(fields)) captures"))
    # `jl_new_structv` checks every value against its field's type, as `new` does.
    return ccall(:jl_new_structv, Any, (Any, Ptr{Any}, UInt32), T, fields, length(fields))
end

# `_interpret(x)`, or `_UNRESOLVED` when it throws or does not evaluate `x`.
const _UNRESOLVED = NotInterpretable("an unresolved callee")
function _resolve_callee(@nospecialize(x))
    return try
        _interpret(x)
    catch
        _UNRESOLVED
    end
end

"""
    builds_extractor(expr) -> Bool

Whether a rebuilt default expression may construct an `Extractor`, decided from its callee alone:
`Query{T}(…)` lowers to `(Core.apply_type(Query, T))(…)`, `Json(T, …)` to `(Json)(T, …)`, and a
keyword call `X(…; k = v)` to `Core.kwcall(nt, X, …)`, whose callee is its third argument. The
callee is resolved with `_interpret`, never with `eval` (#971), and the call itself is not made.

**A callee it cannot resolve counts as an extractor** — one that refers to another parameter
(`q = f(1)`), to a name that is not defined, or to anything `_interpret` does not evaluate. The
answer only decides whether registration refuses an unevaluable default (#423), and the
alternative is binding the parameter as a required query parameter, silently.
"""
function builds_extractor(@nospecialize(expr))::Bool
    expr isa Expr || return false
    if expr.head === :call
        callee = _resolve_callee(expr.args[1])
        if callee === Core.kwcall
            length(expr.args) >= 3 || return true
            callee = _resolve_callee(expr.args[3])
        end
    elseif expr.head === :new
        callee = _resolve_callee(expr.args[1])
    else
        return false    # constructs nothing
    end
    return callee === _UNRESOLVED || (callee isa Type && callee <: Extractor)
end

# The first line of an error's message: a `MethodError` goes on to list every candidate method.
_first_line(e) = String(first(split(sprint(showerror, e), '\n')))

# The recorded failure of the first slot `expr` reads, if any.
function _slot_failure(@nospecialize(expr), failures::Dict{Core.SlotNumber, String})
    expr isa Core.SlotNumber && return get(failures, expr, nothing)
    expr isa Expr || return nothing
    for arg in expr.args
        failure = _slot_failure(arg, failures)
        isnothing(failure) || return failure
    end
    return nothing
end

# Substitutes SSA values and assigned slots back into a lowered expression, recursively.
#
# A callable struct rather than a local `rebuild!` with five methods: the local function called
# itself, so its closure captured its own binding before that binding existed, and Julia boxed it
# (#364).
struct _Rebuilder
    statements  :: Dict{Core.SSAValue, Any}
    assignments :: Dict{Core.SlotNumber, Any}
    no_values   :: Symbol
end

(r::_Rebuilder)(values::AbstractVector) = r.(values)

function (r::_Rebuilder)(expr::Expr)
    expr.args = r.(expr.args)
    return expr
end

(r::_Rebuilder)(ssa::Core.SSAValue) = r(r.statements[ssa])

function (r::_Rebuilder)(slot::Core.SlotNumber)
    value = get(r.assignments, slot, r.no_values)
    # `===`: a slot's value may be `missing`, and `missing == x` is not a `Bool` (#974).
    return value === r.no_values ? slot : r(value)
end

(r::_Rebuilder)(@nospecialize(value)) = value

# Replaces `#self#` (`SlotNumber(1)`) in a default expression with the function instance, so a
# default that reaches a closure's captured variable -- `Core.getfield(#self#, :maxlim)` in a
# handler built by a factory -- can be evaluated. Returns a copy; `self === nothing` is a no-op.
_substitute_self(@nospecialize(x), ::Nothing) = x
function _substitute_self(@nospecialize(x), self)
    x isa Core.SlotNumber && x.id == 1 && return QuoteNode(self)
    x isa Expr || return x
    return Expr(x.head, (_substitute_self(arg, self) for arg in x.args)...)
end

# The slots `x` reads, following SSA values to their statements. Read on the lowered code as it
# was, before the walk: `rebuild!` puts a slot's value in its place, and rewrites the statements it
# rebuilds. A top-level function rather than a local closure, which would capture itself and be
# boxed (#364).
function _slots_read!(slots::Set{Core.SlotNumber}, @nospecialize(x), statements::Dict{Core.SSAValue, Any})
    if x isa Core.SlotNumber
        push!(slots, x)
    elseif x isa Core.SSAValue
        _slots_read!(slots, statements[x], statements)
    elseif x isa Expr
        for arg in x.args
            _slots_read!(slots, arg, statements)
        end
    end
    return slots
end

# Whether the lowered call `sig` forwards to the method with the defaults filled in: `#self#` is its
# callee, or one of its arguments in a call to a keyword body. `has_sig_expr` also accepts a method
# body whose last call reads a capture, `Core.getfield(#self#, :x)`; nothing in such a body is a
# default, so none of it is run at registration (#974).
function _forwards_defaults(sig::Expr, statements::Dict{Core.SSAValue, Any})::Bool
    callee = sig.args[1]
    callee isa Core.SlotNumber && callee.id == 1 && return true
    # The callee may be hoisted into an SSA value, as `Main.:>` is; a closure's keyword body is
    # reached through `Core.getfield(#self#, …)` too, but as a call's result, not as the callee.
    resolved = callee isa Core.SSAValue ? statements[callee] : callee
    resolved isa GlobalRef && resolved.mod === Core && resolved.name === :getfield && return false
    for arg in @view sig.args[2:end]
        arg isa Core.SlotNumber && arg.id == 1 && return true
    end
    return false
end

"""
    reconstruct(info::Core.CodeInfo; self = nothing) -> Vector{Any}

The arguments of the lowered call `info` forwards to, with every default value evaluated — one
entry per argument, in order. A slot that has no evaluable default stays a `Core.SlotNumber`,
becomes a `NoDefault`, or an `UnevaluableDefault`; none is ever dropped, because
`extract_defaults` maps the entries to parameter names **by position**.

The callee is the function's self-reference and is left out — unless it is `#self#` itself
(`SlotNumber(1)`), which `extract_defaults` uses as the divider between keyword and positional
values. The self-reference is identified by *position*, never by name (#423): lowered names are
gensyms whose shape changes between Julia versions — 1.12 names a closure written inside `f`'s
default arguments `#f##0#f##1`, which a name-prefix test mistook for `f` itself, so the default
was discarded.

`self` is the function instance, when there is one: inside a default expression `#self#` is
replaced by it, so a default that uses a closure's captured variable evaluates. The callee and
the divider are left alone.

Every value is computed by `_interpret`, which walks the expression and touches no module, so a
default evaluates the same whichever module is open — during another package's precompile as at
run time (#971).

**The statements are walked in control-flow order** (#974), the way the method would run them, up
to the call to the full method. A conditional default (`n = flag ? 100 : 20`, `if`/`else`, `&&`,
`||`) lowers to a `GotoIfNot` and a slot assigned on each side; its condition is evaluated with
`_interpret` and only the branch it takes runs, so only that branch is bound and an untaken branch
has no side effects. A condition that cannot be evaluated or is not a `Bool`, a backward jump (a
loop) and a `try` stop the walk. Every argument that reads a slot assigned at or after the
statement where it stopped (the loop's head, for a loop) then becomes an `UnevaluableDefault` with
`control_flow` set, which registration refuses: a statement the walk never decided may still
assign that slot. When no argument reads one -- the conditional's value is discarded, as in
`n = (a > 0 && log(); 5)` -- the first argument that carries a default of its own is refused
instead, with a message that says the conditional is in it or a later default, so a default whose
control flow cannot be followed never registers.

A method whose last call is not a forwarder (see `_forwards_defaults`) is not walked at all.
"""
function reconstruct(info::Core.CodeInfo; self = nothing)
    code = info.code

    # Every statement by SSA value: `rebuild!` substitutes an SSA value by its expression, so all of
    # them are recorded up front, whichever branch the walk then takes.
    statements = Dict{Core.SSAValue, Any}()
    # The slots the lowered code assigns: locals, and the slot a conditional assigns on each side.
    # A parameter's own slot is never assigned in this method.
    assigned = Set{Core.SlotNumber}()
    # Where each slot is assigned, by statement index.
    assignment_sites = Pair{Int, Core.SlotNumber}[]
    # The function signature is the last call to `#self#`: an earlier one reads a capture.
    sig_index = 0
    for (index, expr) in enumerate(code)
        statements[Core.SSAValue(index)] = expr
        expr isa Expr || continue
        if expr.head === :(=)
            lhs = expr.args[1]
            if lhs isa Core.SlotNumber
                push!(assigned, lhs)
                push!(assignment_sites, index => lhs)
            end
        elseif expr.head === :call && any(arg -> arg isa Core.SlotNumber && arg.id == 1, expr.args)
            sig_index = index
        end
    end

    assignments = Dict{Core.SlotNumber, Any}()
    # Why a slot's value could not be computed, and the expression that failed, for a default
    # that reads it. Read only for a slot that ends with no value: `rebuild!` puts a slot's value
    # in its place, so a failure recorded before or after a successful assignment is never seen.
    # (A ternary used to assign both branches here, one after the other; since #974 only the
    # branch its condition takes runs.)
    slot_failures = Dict{Core.SlotNumber, String}()
    failed_values = Dict{Core.SlotNumber, Any}()

    # create a unique flag for each call to mark missing values
    NO_VALUES = gensym()

    rebuild! = _Rebuilder(statements, assignments, NO_VALUES)

    # The slots each signature argument reads, collected before the walk rewrites any statement.
    sig = code[sig_index]::Expr
    arg_slots = [_slots_read!(Set{Core.SlotNumber}(), arg, statements) for arg in @view sig.args[2:end]]

    # Why the walk could not follow the control flow, if it could not, and the first statement
    # whose outcome it left undecided.
    flow_failure = nothing
    flow_start = 0
    pc = _forwards_defaults(sig, statements) ? 1 : sig_index
    steps = 0
    while 1 <= pc <= length(code) && pc != sig_index
        # Bounded by the statement count: a forward-only walk visits each statement at most once.
        steps += 1
        if steps > length(code)
            flow_failure, flow_start = "it contains a loop", 1
            break
        end
        expr = code[pc]
        next = pc + 1
        if expr isa Core.GotoIfNot
            condition = try
                _interpret(_substitute_self(rebuild!(expr.cond), self))
            catch e
                flow_failure, flow_start = "its condition could not be evaluated: " * _first_line(e), pc
                break
            end
            if !(condition isa Bool)
                flow_failure, flow_start = "its condition is a `$(typeof(condition))`, not a `Bool`", pc
                break
            end
            condition || (next = expr.dest)
        elseif expr isa Core.GotoNode
            next = expr.label
        elseif expr isa Core.ReturnNode
            break
        elseif expr isa Core.EnterNode
            flow_failure, flow_start = "it contains a `try`", pc
            break
        elseif expr isa Expr && expr.head == :(=)
            (lhs, rhs) = expr.args
            value = rhs
            try
                value = _substitute_self(rebuild!(rhs), self)
                assignments[lhs] = _interpret(value)
            catch e
                slot_failures[lhs] = _first_line(e)
                failed_values[lhs] = value
            end
        end
        if next <= pc
            flow_failure, flow_start = "it contains a loop", next
            break
        end
        pc = next
    end

    # Recursively build an expression of the actual type of each argument in the function signature
    evaled_sig = rebuild!(statements[Core.SSAValue(sig_index)])

    (callee, args...) = evaled_sig.args
    default_values = Any[]
    callee isa Core.SlotNumber && callee.id == 1 && push!(default_values, callee)

    # The arguments a control-flow failure refuses: those reading a slot a statement the walk
    # never decided may assign; failing that, the first that carries a default of its own (it reads
    # no slot, or reads an assigned one -- not a parameter, and not the `#self#` divider).
    refused = falses(length(args))
    if !isnothing(flow_failure)
        # A loop, not a generator: a closure over `flow_start`, which the walk reassigns, would box
        # it (#364).
        undecided = Set{Core.SlotNumber}()
        for (index, slot) in assignment_sites
            index >= flow_start && push!(undecided, slot)
        end
        for position in eachindex(arg_slots)
            refused[position] = !isdisjoint(arg_slots[position], undecided)
        end
        if !any(refused)
            # A default inlined in the call has no statement to order against the failure, so the
            # one named may come before the conditional; the message says so.
            first_default = findfirst(slots -> isempty(slots) || !isdisjoint(slots, assigned), arg_slots)
            if !isnothing(first_default)
                refused[first_default] = true
                flow_failure = "this default, or one after it, holds control flow whose value is " *
                               "discarded, and " * flow_failure
            end
        end
    end

    for (position, arg) in enumerate(args)
        if refused[position]
            push!(default_values, UnevaluableDefault(flow_failure, false, true))
            continue
        end
        if arg isa Expr
            rebuilt = try
                _substitute_self(rebuild!(arg), self)
            catch
                push!(default_values, NoDefault())
                continue
            end
            if walkargs(x -> isa(x, Core.SlotNumber), rebuilt)
                # Refers to another parameter, or to a local value that could not be computed, so
                # there is nothing to evaluate it against.
                failure = _slot_failure(rebuilt, slot_failures)
                push!(default_values, builds_extractor(rebuilt) ?
                    UnevaluableDefault("it refers to another parameter, or to a local value that " *
                                       "could not be computed" *
                                       (isnothing(failure) ? "" : " ($failure)") *
                                       ", and a default is evaluated once, when the route is " *
                                       "registered", true) :
                    NoDefault())
                continue
            end
            try
                push!(default_values, _interpret(rebuilt))
            catch e
                push!(default_values, UnevaluableDefault(_first_line(e), builds_extractor(rebuilt)))
            end
        elseif arg isa Core.SlotNumber && haskey(failed_values, arg)
            # The default's value is a local whose assignment failed -- `body = (v = Json{T}(f); v)`.
            # Judged by that assignment's expression, so an extractor is refused rather than lost.
            # A required keyword (`request = throw(UndefKeywordError(:request))`) stays a slot.
            push!(default_values, builds_extractor(failed_values[arg]) ?
                UnevaluableDefault(slot_failures[arg], true) : arg)
        else
            push!(default_values, arg)
        end
    end

    return default_values
end

"""
Returns true if the CodeInfo object has a function signature

Most funtion signatures follow this general pattern
- The second to last expression is used as the function signature
- The last argument is a Return node 

Below are a couple different examples of this in pattern in action:

# Standard function signature

CodeInfo(
1 ─ %1 = (#self#)(req, a, path, qparams, 23)
└──      return %1
)

# Extractor example (as a default value)

CodeInfo(
1 ─      #22 = %new(Main.RunTests.ExtractorTests.:(var"#22#37"))
│   %2 = #22
│   %3 = Main.RunTests.ExtractorTests.Header(Main.RunTests.ExtractorTests.Sample, %2)
│   %4 = (#self#)(req, %3)
└──      return %4
)

# This kind of function signature happens when a keyword argument is defined without at default value

CodeInfo(
1 ─ %1  = "default"
│         c = %1
│   %3  = true
│         d = %3
│   %5  = Core.UndefKeywordError(:request)
│   %6  = Core.throw(%5)
│         request = %6
│   %8  = Core.getfield(#self#, Symbol("#8#9"))
│   %9  = c
│   %10 = d
│   %11 = request
│   %12 = (%8)(%9, %10, %11, #self#, a, b)
└──       return %12
)
"""
function has_sig_expr(c::Core.CodeInfo) :: Bool

    statements_length = length(c.code)

    # prevent index out of bounds
    if statements_length < 2
        return false
    end

    # check for our pattern of a function signature followed by a return statement
    last_expr = c.code[statements_length]
    second_to_last_expr = c.code[statements_length - 1]
    
    if last_expr isa Core.ReturnNode && second_to_last_expr isa Expr && second_to_last_expr.head == :call
        # recursivley search expression to see if we have a SlotNumber(1) in the args
        return walkargs(second_to_last_expr) do arg
            return isa(arg, Core.SlotNumber) && arg.id == 1
        end    
    end

    return false
end

"""
    extract_defaults(info, param_names, kwarg_names; self = nothing) -> (param_defaults, kwarg_defaults, unevaluable)

Given a list of CodeInfo objects, extract any default values assigned to parameters & keyword
arguments. `unevaluable` maps each argument whose default exists but could not be evaluated at
registration time to its `UnevaluableDefault`; such an argument has no entry in the
defaults.
"""
function extract_defaults(info::Vector{Core.CodeInfo}, param_names::Vector{Symbol}, kwarg_names::Vector{Symbol};
                          self = nothing)

    # These store the mapping between parameter names and their default values
    param_defaults = Dict()
    kwarg_defaults = Dict()
    unevaluable = Dict{Symbol, UnevaluableDefault}()

    # skip parsing if no parameters or keyword arguments are found
    if isempty(param_names) && isempty(kwarg_names)
        return param_defaults, kwarg_defaults, unevaluable
    end

    # Records one value against its argument name, by position.
    function record!(defaults, names, values)
        for (index, value) in enumerate(values)
            if value isa UnevaluableDefault
                unevaluable[names[index]] = value
            elseif !(value isa Core.SlotNumber || value isa NoDefault)
                defaults[names[index]] = getargvalue(value)
            end
        end
    end

    for c in info

        # skip code info objects that don't have a function signature
        if !has_sig_expr(c)
            continue
        end

        # rebuild the function signature with the default values included
        sig_args = reconstruct(c; self)

        param_values = []
        kwarg_values = []

        seen_self = false
        for arg in sig_args
            if isa(arg, Core.SlotNumber) && arg.id == 1
                seen_self = true
            else 
                if seen_self 
                    push!(param_values, arg)
                else
                    push!(kwarg_values, arg)
                end
            end
        end

        record!(param_defaults, param_names, param_values)
        record!(kwarg_defaults, kwarg_names, kwarg_values)
    end 

    # Another method of the same function may have evaluated the default after all.
    filter!(((name, _),) -> !haskey(param_defaults, name) && !haskey(kwarg_defaults, name), unevaluable)

    return param_defaults, kwarg_defaults, unevaluable
end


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
Used to extract the function signature from regular Julia functions.
"""
function splitdef(f::Function; start=1)
    method_defs = methods(f)
    func_name = first(method_defs).name
    return splitdef(Base.code_lowered(f), methods(f), func_name, start=start, self=f)
end


"""
Used to extract the function signature from regular Julia Structs.
This function merges the signature map at the end, because it's common
for structs to have multiple constructors with the same parameter names as both
keyword args and regular args.
"""
function splitdef(t::DataType; start=1)
    results = splitdef(Base.code_lowered(t), methods(t), nameof(t), start=start)
    sig_map = Dict{Symbol,Param}()
    for param in results.sig
        # merge parameters with the same name
        if haskey(sig_map, param.name)
            sig_map[param.name] = mergeparams(sig_map[param.name], param)
        # add unique parameter to the map
        else
            sig_map[param.name] = param
        end
    end
    merge!(results.sig_map, sig_map)
    return results
end


function splitdef(info::Vector{Core.CodeInfo}, method_defs::Base.MethodList, func_name::Symbol; start=1, self=nothing)

    # Extract parameter names and types
    param_names, param_types, kwarg_names = getsignames(method_defs)

    # Extract default values
    param_defaults, kwarg_defaults, unevaluable = extract_defaults(info, param_names, kwarg_names; self)

    # Create a list of Param objects from parameters
    params = Vector{Param}()
    for (name, type) in zip(param_names, param_types)
        if haskey(param_defaults, name)
            # inferr the type of the parameter based on the default value
            param_default = param_defaults[name]
            inferred_type = type == Any ? typeof(param_default) : type
            push!(params, Param(name=name, type=inferred_type, default=param_default, hasdefault=true))
        else
            push!(params, Param(name=name, type=type))
        end
    end

    # Create a list of Param objects from keyword arguments
    keyword_args = Vector{Param}()
    for name in kwarg_names
        # Don't infer the type of the keyword argument, since julia doesn't support types on kwargs
        if haskey(kwarg_defaults, name)
            push!(keyword_args, Param(name=name, type=Any, default=kwarg_defaults[name], hasdefault=true))
        else
            push!(keyword_args, Param(name=name, type=Any))
        end
    end

    sig_params = vcat(params, keyword_args)[start:end]

    return (
        name = func_name,
        args = params[start:end],
        kwargs = keyword_args[start:end],
        sig = sig_params,
        sig_map = Dict{Symbol,Param}(param.name => param for param in sig_params),
        unevaluable = unevaluable
    )
end


# Function to extract field names, types, and default values
function extract_struct_info(T::Type)
    field_names = fieldnames(T)
    type_map = Dict(name => fieldtype(T, name) for name in field_names)
    return (names=field_names, map=type_map)
end

const KW_CONSTRUCTIBLE = TypeMemo()
__init__() = reset!(KW_CONSTRUCTIBLE)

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