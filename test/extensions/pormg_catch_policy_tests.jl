@testitem "PormG ext: every catch follows the wrapped-interrupt policy (#904)" tags=[:extension] begin

using Test

# PormG hands a Ctrl-C during a query back wrapped, as a `DatabaseError` whose `cause` is the
# `InterruptException`. `is_unrecoverable` alone does not see through that, and #904 was two
# catches that therefore read a Ctrl-C as "no session" and as a failed prune. The fix is one
# predicate and one rethrow shape, defined beside `_interrupted` in the ext:
#
#     _unrecoverable(e) && rethrow(_bare(e))
#
# This reads the source, so the NEXT catch someone adds is held to it too: a catch either opens
# with that line or says, with the marker, that it guards no PormG statement.

const EXT = joinpath(pkgdir(Nitro), "ext", "NitroPormGExt.jl")
const MARKER = "# not a PormG statement (#904)"
lines = readlines(EXT)
code(l) = (s = strip(l); isempty(s) || startswith(s, '#')) ? nothing : s
# The code lines that match `pattern`, as `(line number, stripped text)`.
function code_lines(pattern)
    out = Tuple{Int, String}[]
    for (i, l) in enumerate(lines)
        s = code(l)
        s !== nothing && occursin(pattern, s) && push!(out, (i, String(s)))
    end
    return out
end

@testset "is_unrecoverable is used only through _unrecoverable" begin
    uses = code_lines("is_unrecoverable")
    allowed(s) = startswith(s, "import Nitro.Core.Errors:") ||
                 startswith(s, "_unrecoverable(e) = _interrupted(e) || is_unrecoverable(e)")
    stray = [i for (i, s) in uses if !allowed(s)]
    @test isempty(stray)
    isempty(stray) || @info "is_unrecoverable outside the predicate" lines = stray
    # The definition is there, once.
    @test count(((_, s),) -> startswith(s, "_unrecoverable(e) ="), uses) == 1
end

@testset "no catch rethrows or rebuilds a wrapped interrupt by hand" begin
    old = first.(code_lines(r"_interrupted\(\w+\) && (rethrow|throw)\("))
    @test isempty(old)
    isempty(old) || @info "an old interrupt shape remains" lines = old
end

@testset "every catch opens with the policy line, or carries the marker" begin
    offenders = Int[]
    ncatch = 0
    for (i, l) in enumerate(lines)
        s = code(l)
        s === nothing && continue
        m = match(r"^catch(?:\s+(\w+))?$", s)
        m === nothing && continue
        ncatch += 1
        var = m.captures[1]
        # The catch line and the comment lines up to its first statement may carry the marker.
        marked = occursin(MARKER, l)
        first_stmt = nothing
        for j in (i + 1):length(lines)
            t = strip(lines[j])
            isempty(t) && continue
            if startswith(t, '#')
                marked |= occursin(MARKER, t)
                continue
            end
            first_stmt = t
            break
        end
        policy = var === nothing ? nothing : "_unrecoverable($var) && rethrow(_bare($var))"
        (marked || first_stmt == policy) || push!(offenders, i)
    end
    @test ncatch > 0                      # the scan found the ext's catches at all
    @test isempty(offenders)
    isempty(offenders) || @info "catches without the policy line or the marker" lines = offenders
end

# The methods with NO catch of their own handed PormG's wrapper up as it came (#917), and a caller
# in src/Workers that matches only a bare `InterruptException` missed it. So every PormG statement
# in the ext must run inside a `try` whose catch opens with the policy line.
#
# "Runs a statement" is a property call to one of PormG's terminal verbs, `x.update(…)`,
# `PormG.ConnectionPool.fetch(…)` and the like: the shapes the ext writes its queries in. What the
# rule misses: a statement reached through a variable holding the bound method, through a helper
# whose name hides the verb, or under a verb PormG adds later.
#
# A helper that runs a statement with no catch is allowed only when every call to it is itself
# inside a policy catch, or inside another such helper: the allowlist is checked, not trusted.
const VERBS = Set([:update, :delete, :create, :first, :list, :count, :run_in_transaction, :fetch,
                   :ensure_table!, :update_or_create, :get_or_create, :bulk_insert, :bulk_update])
policy_line(var) = Expr(:&&, Expr(:call, :_unrecoverable, var),
                        Expr(:call, :rethrow, Expr(:call, :_bare, var)))
function first_statement(block)
    block isa Expr && block.head === :block || return block
    for x in block.args
        x isa LineNumberNode || return x
    end
    return nothing
end
is_verb_call(ex) = ex isa Expr && ex.head === :call && ex.args[1] isa Expr && ex.args[1].head === :. &&
                   ex.args[1].args[2] isa QuoteNode && ex.args[1].args[2].value in VERBS
# Calls `f(name, guarded)` for every verb call (name = the verb) and every plain call (name = the
# callee), `guarded` saying whether it sits in the body of a policy `try` with no other `try`
# between: a `try` whose catch does not open with the policy line could swallow the interrupt
# before the outer one sees it, so its body is unguarded again. A closure counts as guarded where
# it is written, not where it runs; the ext spawns none from inside a catch.
function each_call(f, ex, guarded::Bool)
    ex isa Expr || return
    if ex.head === :try
        var = ex.args[2]
        policy = var isa Symbol && first_statement(ex.args[3]) == policy_line(var)
        each_call(f, ex.args[1], policy)
        foreach(a -> each_call(f, a, guarded), ex.args[2:end])
        return
    end
    if is_verb_call(ex)
        f(ex.args[1].args[2].value, guarded, true)
    elseif ex.head === :call && ex.args[1] isa Symbol
        f(ex.args[1], guarded, false)
    end
    foreach(a -> each_call(f, a, guarded), ex.args)
end
definition_name(sig) = sig isa Expr && sig.head in (:where, :(::)) ? definition_name(sig.args[1]) :
                       sig isa Expr && sig.head === :call ? sig.args[1] : sig
# A short-form definition's left side: `f(x)`, `f(x) where T`, `f(x)::T`.
is_signature(lhs) = lhs isa Expr && (lhs.head in (:call, :where) ||
                                     (lhs.head === :(::) && is_signature(lhs.args[1])))
function each_definition(f, ex)
    ex isa Expr || return
    if ex.head === :function || (ex.head === :(=) && is_signature(ex.args[1]))
        f(definition_name(ex.args[1]), ex.args[2])
        return
    end
    foreach(a -> each_definition(f, a), ex.args)
end

# Reached only from inside a policy catch, each by the callers named.
const ONLY_INSIDE_A_CATCH = Dict(
    :_create_task_row! => "`_write_task!`",
    :_update_task_row! => "`_write_task!`",
    :_replace_task_row! => "`_write_task!`",
    :_authority_rows => "`get_all_tasks`, `list_running_task_refs`",
    :_keyset_collect! => "`get_all_tasks`",
    :_store_transaction => "`claim_next!`",
    :_upgrade_session_table! => "`_ensure_session_table!`",
    :_upgrade_task_table! => "`_ensure_task_table!`",
    # The stores' statements, one function each so the precompile workload renders the same ones (#1055).
    :_session_get => "`Base.get(::PormGSessionStore, …)`",
    :_session_upsert => "`set_session!`",
    :_session_update => "`update_session!`",
    :_session_delete => "`delete_session!`",
    :_expired_sessions_delete => "`cleanup_expired_sessions!`",
    :_task_get => "`get_task_info`",
    :_claim_update => "`_claim_row!`",
    :_cleanup_delete => "`cleanup_tasks!`",
)

@testset "every PormG statement runs inside a policy catch (#917)" begin
    ast = Meta.parseall(read(EXT, String); filename = EXT)
    uncaught = Set{Symbol}()          # definitions with a verb call outside any policy try
    nstatement = 0
    each_definition(ast) do name, body
        each_call(body, false) do callee, guarded, verb
            verb || return
            nstatement += 1
            guarded || push!(uncaught, Symbol(name))
        end
    end
    @test nstatement > 0                  # the scan found the ext's statements at all
    stray = setdiff(uncaught, keys(ONLY_INSIDE_A_CATCH))
    @test isempty(stray)
    isempty(stray) || @info "methods running a PormG statement outside a policy catch" methods = collect(stray)

    # Each allowlisted helper is called only inside a policy try, or by another allowlisted one.
    unguarded_calls = Tuple{Symbol, Symbol}[]
    each_definition(ast) do name, body
        Symbol(name) in keys(ONLY_INSIDE_A_CATCH) && return
        each_call(body, false) do callee, guarded, verb
            !verb && callee in keys(ONLY_INSIDE_A_CATCH) && !guarded &&
                push!(unguarded_calls, (Symbol(name), callee))
        end
    end
    @test isempty(unguarded_calls)
    isempty(unguarded_calls) || @info "allowlisted helpers called outside a policy catch" calls = unguarded_calls
    # Nothing on the list that no longer runs a statement uncaught: the list stays exact.
    @test isempty(setdiff(keys(ONLY_INSIDE_A_CATCH), uncaught))
end

end
