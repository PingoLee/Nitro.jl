# The refresh-token store contract as a function any store can be run through (#231): what
# `missing_refresh_store_methods` cannot see, which is whether the methods keep their promises, and
# whether they keep them when two requests arrive at once.
#
# No dependency on `Test`: it returns sentences, and the caller asserts that there are none. Every
# sentence is fixed text or an exception's type, never a family id, a jti or a subject.

# What one run holds: the store, a prefix no other run shares, and what went wrong so far.
struct _RefreshStoreRun{S <: AbstractRefreshTokenStore}
    store::S
    prefix::String
    failed::Vector{String}
end

_expect!(run::_RefreshStoreRun, ok::Bool, promise::String) = (ok || push!(run.failed, promise); nothing)

# `name` made unique to this run, so it never meets a row of the application or of another run.
_named(run::_RefreshStoreRun, name::String) = string(run.prefix, name)

_check_record(run::_RefreshStoreRun, jti, family, expires_at = 1_000; subject = "s") =
    RefreshTokenRecord(_named(run, jti), _named(run, family), _named(run, subject), expires_at)
_create(run, args...; kw...) = record_refresh_token!(run.store, _check_record(run, args...; kw...); new_family = true) === true
_succeed(run, args...; kw...) = record_refresh_token!(run.store, _check_record(run, args...; kw...); new_family = false) === true
_consume(run, family, jti; at = 0) = consume_refresh_token!(run.store, _named(run, family), _named(run, jti); at)
_revoke(run, family) = (revoke_refresh_family!(run.store, _named(run, family)); nothing)
_revoke_all(run, subject) = revoke_refresh_subject!(run.store, _named(run, subject))
_missed(outcome, reason::Symbol) = outcome isa RefreshTokenMiss && outcome.reason === reason

"""
    failed_refresh_store_checks(store::AbstractRefreshTokenStore; rounds = 20, tasks = 8) -> Vector{String}

Run the [`AbstractRefreshTokenStore`](@ref) contract against `store` and return the promises it
broke, one sentence each. Empty means that every check passed:

```julia
@test isempty(failed_refresh_store_checks(MyRefreshStore(connection)))
```

It calls the five methods directly, as `rotate_refresh_token` does, and checks what each returns and
what it leaves behind: the refusals, the reuse of an old token, the expiry, the revocations and the
prune. Then it stages the **races**: `tasks` tasks at once on one family, `rounds` times over, where
a store that reads and then writes lets two of them win. A method that is missing is reported first,
and nothing else runs.

- **Run it on the database you deploy on, with several threads** (`julia -t 4`). SQLite has one
  writer at a time, and a race that a single thread never interleaves is a race it does not see. An
  empty answer means that nothing broke in these rounds, not that nothing can.
- **It writes to the store**, under ids no other family has, and removes what it wrote. Its tokens
  expire in 1970, and its prunes ask for no later instant, so a prune drops no live family. Still,
  give it a test database, and one run at a time: a run would prune another's families.
- An exception is a failed check, reported by its type only. An interrupt is thrown on.

The sentences name no token, family or subject.
"""
function failed_refresh_store_checks(store::AbstractRefreshTokenStore; rounds::Integer = 20, tasks::Integer = 8)::Vector{String}
    rounds >= 1 || throw(ArgumentError("failed_refresh_store_checks: `rounds` must be at least 1, got $rounds"))
    tasks >= 2 || throw(ArgumentError("failed_refresh_store_checks: `tasks` must be at least 2, got $tasks"))
    missing_methods = missing_refresh_store_methods(typeof(store))
    isempty(missing_methods) || return String["$name is not implemented" for name in missing_methods]

    failed = String[]
    checks = (("recording", _check_recording), ("consuming", _check_consuming), ("rotating", _check_rotating),
              ("revoking a family", _check_revoking), ("revoking a subject", _check_revoking_subject),
              ("pruning", _check_pruning), ("comparing ids", _check_ids),
              ("racing consumes", run -> _race_consumes(run, Int(rounds), Int(tasks))),
              ("racing records", run -> _race_records(run, Int(rounds), Int(tasks))),
              ("racing a revocation", run -> _race_revocations(run, Int(rounds), Int(tasks))))
    for (what, check) in checks
        run = _RefreshStoreRun(store, _refresh_id(), failed)
        try
            check(run)
        catch e
            e = e isa TaskFailedException ? e.task.result : e
            is_unrecoverable(e) && throw(e)
            push!(failed, "$what: threw $(nameof(typeof(e)))")
        end
        _forget!(run)
    end
    return unique!(failed)
end

# Every subject and family the checks use. A store that fails here has said so in a check already.
function _forget!(run::_RefreshStoreRun)
    for subject in ("s", "other", "a_b", "aXb", "S")
        try
            _revoke_all(run, subject)
        catch e
            is_unrecoverable(e) && rethrow()
        end
    end
    return nothing
end

# -- One call at a time --

function _check_recording(run::_RefreshStoreRun)
    _expect!(run, _create(run, "a1", "A"), "a new family is recorded, and the answer is `true`")
    _expect!(run, !_create(run, "a2", "A", 5_000), "a family that exists is refused with `new_family = true`")
    _expect!(run, !_succeed(run, "a2", "A", 5_000), "a successor is refused while the family has a current token")
    _expect!(run, !_succeed(run, "x1", "X"), "a successor is refused for a family that does not exist")
    _expect!(run, _missed(_consume(run, "X", "x1"), :unknown), "a refused record creates no family")
    _expect!(run, _missed(_consume(run, "A", "a1"; at = 1_000), :expired), "a refused record does not change the family's expiry")
    _expect!(run, _consume(run, "A", "a1") isa RefreshTokenRecord, "a refused record leaves the current token in place")
    return nothing
end

function _check_consuming(run::_RefreshStoreRun)
    _create(run, "a1", "A")
    _expect!(run, _missed(_consume(run, "Z", "a1"), :unknown), "a token of no known family is `:unknown`")
    _expect!(run, _missed(_consume(run, "A", "never"), :reused), "a token that is not the current one is `:reused`")
    _expect!(run, _missed(_consume(run, "A", "a1"; at = 1_001), :expired), "a token past its expiry is `:expired`")
    _expect!(run, _missed(_consume(run, "A", "a1"; at = 1_000), :expired), "a token is `:expired` at the very second it expires")
    taken = _consume(run, "A", "a1"; at = 999)
    _expect!(run, taken isa RefreshTokenRecord, "the current token is consumed until its expiry, whatever was refused before")
    _expect!(run, taken isa RefreshTokenRecord && taken.jti == _named(run, "a1") && taken.family == _named(run, "A") &&
                  taken.subject == _named(run, "s") && taken.expires_at == 1_000,
             "the consumed record is the one that was recorded")
    _expect!(run, _missed(_consume(run, "A", "a1"), :reused), "a consumed token is `:reused`")
    return nothing
end

function _check_rotating(run::_RefreshStoreRun)
    _create(run, "a1", "A", 5_000)
    _consume(run, "A", "a1")
    _expect!(run, !_succeed(run, "a2", "A"; subject = "other"), "a successor for another subject is refused")
    _expect!(run, _missed(_consume(run, "A", "a2"), :reused), "a successor refused for its subject is not recorded")
    _expect!(run, _succeed(run, "a2", "A", 1_500), "the successor of a consumed token is recorded")
    _expect!(run, !_succeed(run, "a3", "A"), "a second successor is refused")
    _expect!(run, _missed(_consume(run, "A", "a1"), :reused), "a token that was rotated away is `:reused`")
    _expect!(run, _missed(_consume(run, "A", "a2"; at = 1_500), :expired), "the successor's own expiry applies")
    # The first token lives longer than the second: until then, its return is still a reuse.
    prune_refresh_tokens!(run.store; at = 4_999)
    _expect!(run, _missed(_consume(run, "A", "a1"; at = 4_999), :reused),
             "a family is kept until the latest expiry of any token it was given")
    prune_refresh_tokens!(run.store; at = 5_000)
    _expect!(run, _missed(_consume(run, "A", "a1"), :unknown), "a family is pruned once its every token has expired")
    return nothing
end

function _check_revoking(run::_RefreshStoreRun)
    _create(run, "a1", "A"); _create(run, "b1", "B"); _create(run, "c1", "C")
    _consume(run, "B", "b1")
    _revoke(run, "A"); _revoke(run, "B")
    _expect!(run, _missed(_consume(run, "A", "a1"), :unknown), "a revoked family's token is `:unknown`")
    _expect!(run, !_succeed(run, "a2", "A"), "nothing is recorded into a revoked family")
    _expect!(run, !_succeed(run, "b2", "B"), "a rotation whose family was revoked after its consume is refused")
    _revoke(run, "A")                                  # throws, if it is not idempotent
    _revoke(run, "never")
    _expect!(run, _consume(run, "C", "c1") isa RefreshTokenRecord, "revoking a family leaves the subject's others")
    return nothing
end

function _check_revoking_subject(run::_RefreshStoreRun)
    _create(run, "a1", "A"); _create(run, "b1", "B"); _create(run, "o1", "O"; subject = "other")
    _consume(run, "B", "b1")                           # between its consume and its record
    _expect!(run, _revoke_all(run, "s") === 2, "revoking a subject answers how many families it removed")
    _expect!(run, _missed(_consume(run, "A", "a1"), :unknown), "a revoked subject's tokens are `:unknown`")
    _expect!(run, !_succeed(run, "b2", "B"), "a rotation whose subject was revoked after its consume is refused")
    _expect!(run, _revoke_all(run, "s") === 0, "revoking a subject with no family answers 0")
    _expect!(run, _consume(run, "O", "o1") isa RefreshTokenRecord, "revoking a subject leaves the other subjects")
    _expect!(run, _create(run, "n1", "N") && _consume(run, "N", "n1") isa RefreshTokenRecord,
             "a sign-in after the subject was revoked works")
    return nothing
end

function _check_pruning(run::_RefreshStoreRun)
    _create(run, "a1", "A", 1_000); _create(run, "b1", "B", 1_001); _create(run, "c1", "C", 1_000)
    _consume(run, "C", "c1")
    prune_refresh_tokens!(run.store; at = 999)
    _expect!(run, _missed(_consume(run, "C", "c1"), :reused), "a prune keeps a family that has not expired")
    prune_refresh_tokens!(run.store; at = 1_000)
    _expect!(run, _missed(_consume(run, "A", "a1"), :unknown), "a prune drops a family at the second it expires")
    _expect!(run, _missed(_consume(run, "C", "c1"), :unknown), "a prune drops an expired family that has no current token")
    _expect!(run, _consume(run, "B", "b1") isa RefreshTokenRecord, "a prune keeps a family that expires later")
    return nothing
end

# Ids are compared as bytes. A database whose collation ignores case would take one token for another, and a
# subject matched as a pattern would sign out someone else.
function _check_ids(run::_RefreshStoreRun)
    _create(run, "jti", "F"); _create(run, "u1", "U1"; subject = "a_b"); _create(run, "u2", "U2"; subject = "aXb")
    _create(run, "u3", "U3"; subject = "S")
    _expect!(run, _missed(_consume(run, "F", "JTI"), :reused), "a token's id is compared with its case")
    _expect!(run, _missed(_consume(run, "f", "jti"), :unknown), "a family's id is compared with its case")
    _expect!(run, _revoke_all(run, "a_b") === 1 && _consume(run, "U2", "u2") isa RefreshTokenRecord,
             "a subject is matched whole, never as a pattern")
    _expect!(run, _revoke_all(run, "s") === 1 && _consume(run, "U3", "u3") isa RefreshTokenRecord,
             "a subject is compared with its case")
    return nothing
end

# -- Races --

# `n` calls of `f(i)` let go together, and what each returned. An exception of one leaves through `fetch`.
function _at_once(f::Function, n::Int)
    gate = Base.Event()
    running = [Threads.@spawn (wait(gate); f(i)) for i in 1:n]
    notify(gate)
    foreach(t -> timedwait(() -> istaskdone(t), 60.0; pollint = 0.001), running)
    all(istaskdone, running) || error("a racing call did not return within 60 s")
    return map(fetch, running)
end

function _race_consumes(run::_RefreshStoreRun, rounds::Int, tasks::Int)
    for round in 1:rounds
        family = "R$round"
        _create(run, "r1", family)
        outcomes = _at_once(_ -> _consume(run, family, "r1"), tasks)
        won = count(o -> o isa RefreshTokenRecord, outcomes)
        _expect!(run, won == 1, "of several consumes of one token at once, exactly one gets the record")
        _expect!(run, count(o -> _missed(o, :reused), outcomes) == tasks - won,
                 "a consume that lost to another at once is `:reused`")
    end
    return nothing
end

function _race_records(run::_RefreshStoreRun, rounds::Int, tasks::Int)
    for round in 1:rounds
        family = "R$round"
        created = _at_once(i -> _create(run, "r$i", family), tasks)
        _expect!(run, count(created) == 1, "of several records of one new family at once, exactly one is accepted")
        first_ = findfirst(created)
        first_ === nothing && continue
        _expect!(run, _consume(run, family, "r$first_") isa RefreshTokenRecord, "the record that was accepted is the one that is stored")
        succeeded = _at_once(i -> _succeed(run, "n$i", family), tasks)
        _expect!(run, count(succeeded) == 1, "of several successors at once, exactly one is accepted")
        next = findfirst(succeeded)
        next === nothing && continue
        _expect!(run, _consume(run, family, "n$next") isa RefreshTokenRecord, "the successor that was accepted is the one that is stored")
    end
    return nothing
end

# A revocation wins whatever it meets: before a consume, between a consume and its record, after both.
function _race_revocations(run::_RefreshStoreRun, rounds::Int, tasks::Int)
    for round in 1:rounds, by_subject in (false, true)
        families = ["R$round-$by_subject-$i" for i in 1:(tasks - 1)]
        foreach(f -> _create(run, "r1", f), families)
        # Half of them are caught between the two calls already.
        half = families[1:2:end]
        foreach(f -> _consume(run, f, "r1"), half)
        answers = _at_once(tasks) do i
            i == tasks && return by_subject ? _revoke_all(run, "s") : (foreach(f -> _revoke(run, f), families); nothing)
            f = families[i]
            f in half || _consume(run, f, "r1")
            _succeed(run, "r2", f)
            return nothing
        end
        by_subject && _expect!(run, last(answers) === length(families),
                               "revoking a subject counts each family once, rotations under way included")
        gone = all(f -> _missed(_consume(run, f, "r2"), :unknown) && !_succeed(run, "r3", f), families)
        _expect!(run, gone, by_subject ? "after a subject is revoked, no rotation that was under way keeps a family alive" :
                                         "after a family is revoked, no rotation that was under way keeps it alive")
    end
    return nothing
end
