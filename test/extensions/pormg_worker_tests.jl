@testitem "PormG worker store" tags=[:extension, :pormg, :workers] setup=[NitroCommon] begin

using Test
using Dates
using JSON
using UUIDs
using TimeZones: ZonedDateTime, FixedTimeZone
using Nitro
using Nitro.Workers
# The store contract and the run/queue internals stopped being exported in #323; this suite
# exercises them directly, so it names them.
using Nitro.Workers: get_task_info, set_task!, replace_task!, add_watcher!, try_transition!,
    delete_task!, try_delete_task!, cleanup_tasks!, list_running_task_refs, RunningTaskRef,
    lock_tasks, task_locks, get_active_task, get_active_task_info, register_run!, get_worker_queues,
    claim_next!, renew_leases!, release_claim!, requeue_expired!, count_external_runs,
    LeaseRenewal, LeasePolicy
using Nitro.Errors: AuthorizationError, ClaimPoisonedError

# A named job's argument type (#514), with the field a later deploy added under a default.
@kwdef struct JobArgsV2
    dataset_id::Int
    epochs::Int = 10
end

# The ONE answer a read or cancel gives both for a missing task and for one the caller may not
# see (#323), on this backend exactly as on the in-memory one.
is_not_found(d) = d == Dict{Symbol, Any}(:error => "Task not found", :status => "NOT_FOUND")

# Poll until a task settles, and let a timeout report as ONE failure.
#
# The bare `@test timedwait(...) == :ok` this replaces left every following assertion about the
# terminal record running anyway -- and those are all downstream of the same cause, so one lost
# race surfaced as three or four unrelated-looking failures. CI showed exactly that on #226: a
# `timed_out` at the poll, then `persisted[:result] == nothing` immediately below it, on a
# branch that touches no worker code.
#
# Returns whether it settled, so the caller can skip precisely the assertions that are only
# meaningful once it did -- with a plain `if`, never `@test_skip`. `SKIPS_OK` in
# `test/harness_manifest.jl` is deliberately empty and `harness_tests.jl` fails on any skip,
# including the `skip=true` / `broken=true` keyword forms.
#
# This is a REPORTING fix, not the fix for #226. The race that made these polls time out was in
# the mock itself; see `MockDB`.
_settled(predicate::Function; timeout::Real = 5.0) = timedwait(predicate, timeout) === :ok

# These tests exercise the real NitroPormGExt.PormGWorkerStore when PormG is
# available in the active test environment. The mock model below replaces only
# the database layer; store methods come from ext/NitroPormGExt.jl.

# Operator names this mock DIAGNOSES SPECIFICALLY. Spelling one of these without the `@` is the
# drift #180 is about, so it gets its own message rather than being lumped in with any other
# unmodelled key. Ported from `pormg_session_tests.jl`, which grew the guard first (#208).
#
# Deliberately a subset of the real `PormGsuffix` (`PormG/src/constants.jl`), which also carries
# `istartswith`, `iendswith`, the negated `n*` family, the unaccent forms and the JSON
# predicates. Nothing is weakened by the gap: an unlisted suffix still throws, just with the
# generic "unmodelled filter key" text instead of the `@`-prefix diagnosis. Widen it when the
# ext starts using one of those.
const PORMG_OPERATOR_NAMES = Set([
    "gte", "gt", "lte", "lt", "ne", "isnull", "in", "nin",
    "contains", "icontains", "startswith", "endswith", "range",
])

# Every filter key the mock knows how to evaluate. Anything else is a query the mock is not
# actually exercising, and must say so. These are exactly the keys `ext/NitroPormGExt.jl`
# builds -- adding one here without the matching branch below is how the guard rots.
const MODELLED_FILTER_KEYS = Set([
    "id", "id__@gt", "id__@in", "run_id", "status", "status__@in", "queue_name", "queue_name__@in",
    "completed_at__@lte", "completed_at__@isnull",
    "watchers", "id__@startswith", "watchers__@contains", "watchers__@startswith",
    # The claim capability (#514).
    "external", "claimed_by", "lease_expires_at__@lt",
])

# The claim and named-job columns (#514), as a row built by hand before them reads them: with the
# default the boot-time ALTER gives an existing row. Any other missing column is still a KeyError,
# so a row that lost a column the ext always writes keeps failing loudly.
const MOCK_COLUMN_DEFAULTS = Dict{String, Any}(
    "external" => false, "attempt" => 0, "claimed_by" => nothing, "lease_expires_at" => nothing,
    "job_name" => nothing, "job_args" => nothing)
_mock_col(row::Dict{String, Any}, c::String) = haskey(row, c) ? row[c] : MOCK_COLUMN_DEFAULTS[c]

# Columns the mock can ORDER BY. `claim_next!` orders by `created_at` then `id` (#514); every
# other read orders by `id` alone.
const MOCK_ORDER_COLUMNS = Set(["id", "created_at"])

function _reject_filter_key(k::String)
    parts = split(k, "__")
    suffix = String(parts[end])
    if length(parts) > 1 && !startswith(suffix, "@") && suffix in PORMG_OPERATOR_NAMES
        error("MockTaskQuerySet: filter key '$k' is missing PormG's `@` operator prefix. " *
              "Real PormG throws `FilterError` here (\"requires '@' prefix\"), so against a " *
              "database this spelling matches nothing and the store's query silently does not " *
              "constrain -- the #180 defect class. Use " *
              "'$(join(parts[1:end-1], "__"))__@$(suffix)'.")
    end
    error("MockTaskQuerySet: unmodelled filter key '$k' -- teach the mock about it, or the " *
          "query under test is not actually being exercised.")
end

# One database: the state every queryset the owning model mints SHARES, plus the lock that
# makes sharing safe. A queryset is minted per `m.objects` access; the data behind it is not.
#
# The lock is not decoration, and its GRANULARITY is the whole design. `PormGWorkerStore` leaves
# its data methods unlocked on purpose: `try_transition!` and `add_watcher!` are compare-and-set
# through a single filtered `UPDATE`, correct precisely because a real database makes each
# STATEMENT atomic -- `ext/NitroPormGExt.jl` says so in as many words ("the compare and the
# write are one statement"). A mock built on bare `Dict`s offered no such guarantee, so each of
# those statements degraded into an unguarded read-modify-write and this file flaked at `-t 2`
# with a different subset of testsets failing each run (#226).
#
# So: the lock is held for the duration of ONE terminal operation and never across two. That is
# what SQLite's serialized mode gives, and it restores the atomicity the ext is written against
# WITHOUT making `read -> decide -> write` sequences atomic -- which would quietly make the
# #88 / #108 / #167 assertions vacuous, since those exist to test exactly the window between two
# statements.
#
# It is a LEAF lock: nothing is acquired while holding it and no callback runs under it. That,
# and only that, is what makes an order inversion unrepresentable -- NOT any claim about
# a key's `lock_tasks` stripe being held on the way in. It frequently is not: `get_task_status` and
# `get_all_tasks` reach the store through no `lock_tasks` at all, and #226 was precisely a
# lock-free polling read interleaving with a worker task that did hold it. Anyone who reads a
# "production always locks first" guarantee into this will conclude the lock below is redundant.
struct MockDB
    # One table PER CONNECTION, not one table. A single-table mock cannot express #203 at
    # all: "created the table on `tasks`, then read and wrote every row on `db`" is not a
    # statement about anything unless there are two tables to tell apart, so no assertion
    # written against such a mock could have failed on code that dropped `.db(db_key)`.
    tables::Dict{String, Dict{String, Dict{String, Any}}}   # db key -> task id -> row
    # Every filter a query actually RAN with, shared across a `.db(k).filter(a).filter(b)`
    # chain and across every queryset the owning model mints. Without it a test can only
    # check the rows that came back, never that the query carried the run-id fence, the
    # scope prefix or the status set it was supposed to (#208).
    seen::Vector{Dict{String, Any}}
    lock::ReentrantLock
    # Run once, just before the next `delete()` applies: another process's write landing in
    # the window between a retention sweep's read and its delete (#379), or a failure there.
    # One-shot, so a hook can install the next one.
    before_delete::Base.RefValue{Any}
    # `select_for_update` reads (#514): for each one that ran, whether it ran inside the store's
    # transaction seam and with which options. The mock has no row locks to take, so this is how
    # a test sees that `claim_next!` asked for one, and asked inside its transaction.
    locks::Vector{Any}
    in_tx::Base.RefValue{Bool}
end

MockDB(db_keys::String...) = MockDB(
    Dict{String, Dict{String, Dict{String, Any}}}(
        k => Dict{String, Dict{String, Any}}() for k in (isempty(db_keys) ? ("db",) : db_keys)),
    Dict{String, Any}[],
    ReentrantLock(),
    Ref{Any}(nothing), Any[], Ref(false))

# Around an existing table set (`RacingWatcherModel` wraps one it was handed).
MockDB(tables::Dict{String, Dict{String, Dict{String, Any}}}, seen::Vector{Dict{String, Any}},
       lock::ReentrantLock) = MockDB(tables, seen, lock, Ref{Any}(nothing), Any[], Ref(false))

mutable struct MockTaskQuerySet
    mdb::MockDB
    db_key::Union{Nothing, String}                          # `nothing` until `.db(key)` runs
    # Per-queryset, and deliberately NOT under the lock: `model.objects` mints a fresh queryset
    # on every access, so an accumulating chain is confined to the task that built it.
    filters::Dict{String, Any}
    # `.values(cols...)`, or `nothing` for every column. Like PormG's `_values!`, the last call
    # wins. A projected read hands back ONLY these keys, which is what makes "the recovery scan
    # never parses `result`" observable: a row whose blob is not JSON is harmless to it (#236).
    projection::Union{Nothing, Vector{String}}
    # `.order_by(cols...)` and `.limit(n)`: the keyset page shape (#237), and the claim order
    # (#514). Applied by the READ ops only. PormG refuses a `delete()` carrying either, and so does
    # this mock.
    order::Union{Nothing, Vector{String}}
    limit::Union{Nothing, Int}
    # `.select_for_update(; kw...)`'s options, recorded when a read runs (see `MockDB.locks`).
    for_update::Any
end

MockTaskQuerySet(mdb::MockDB, db_key, filters::Dict{String, Any}) =
    MockTaskQuerySet(mdb, db_key, filters, nothing, nothing, nothing, nothing)

# The key a `Qor(...)` is recorded under in `filters`: a vector of reconstructed pairs, ANY of
# which may match. One per query -- that is all the ext builds.
const MOCK_OR_KEY = "__or__"

# Read a `PormG.Qor` back into the `"col__@op" => value` pairs it was built from.
#
# This couples the mock to three fields of PormG's `OperObject` (`operator`, `values`,
# `column.field`), the same three its own SQL builder reads. That is the price of a paged Owner
# listing being ONE `Qor` query rather than two legs, and the ext says why that shape is required
# (collation; see "Keyset paging" in `ext/NitroPormGExt.jl`). An unfamiliar member fails loudly
# rather than matching nothing.
function _mock_or_pairs(q)
    pairs = Pair{String, Any}[]
    for o in getfield(q, :or)
        (hasproperty(o, :operator) && hasproperty(o, :values) && hasproperty(o, :column) &&
         hasproperty(o.column, :field)) ||
            error("MockTaskQuerySet: unmodelled Qor member $(typeof(o)) -- teach the mock about it.")
        op = o.operator
        push!(pairs, (op == "=" ? String(o.column.field) : "$(o.column.field)__@$(op)") => o.values)
    end
    return pairs
end

_mock_lock(qs::MockTaskQuerySet) = getfield(qs, :mdb).lock

# The one place a connection is resolved. Every terminal op goes through here, so a query
# that never called `.db(key)` fails loudly instead of silently reading the default table.
function _selected_table(qs::MockTaskQuerySet)
    key = getfield(qs, :db_key)
    key === nothing && error("MockTaskQuerySet: query ran without selecting a connection -- " *
        "every task query must go through `_task_objects(store)` (`.db(store.db_key)`), " *
        "not `m.objects` directly. See #203.")
    tables = getfield(qs, :mdb).tables
    haskey(tables, key) || error("MockTaskQuerySet: no table registered for db key '$key' -- " *
        "PormG throws `InvalidConfigurationError` for a key that was never loaded. Build the " *
        "model as `MockTaskModel(\"$key\")` if the test means to use that connection.")
    return tables[key]
end

# The ONE place `seen` is recorded and rows are matched. MUST be called with the database lock
# held: it reads the shared table, appends to the shared `seen` vector, and hands back the LIVE
# row objects so `update` and `delete` can mutate them inside the same critical section.
#
# `seen` is appended exactly once per call and every terminal op calls this exactly once. That
# is load-bearing, not tidiness: the `_filters_seen` assertions below are exact-count and
# positional, so a second push per operation would break them.
function _filtered_rows_locked(qs::MockTaskQuerySet)
    filters = getfield(qs, :filters)

    # Validate EVERY key BEFORE looking at any row, and before resolving the connection.
    # Checking inside the row loop -- which is where this started -- makes the guard vanish on
    # an empty table, and an empty table is precisely the state a retention sweep runs against
    # once it has worked. It also let an earlier non-matching key `break` out before an
    # unmodelled one was ever reached.
    for (k, v) in filters
        if k == MOCK_OR_KEY
            for (inner, _) in v
                inner in MODELLED_FILTER_KEYS || _reject_filter_key(inner)
            end
        else
            k in MODELLED_FILTER_KEYS || _reject_filter_key(k)
        end
        # PormG refuses a Tuple for `__@in` (a `FilterError` since 0.11; a `MethodError`
        # from `_get_pair_to_oper` when #379 was found). This mock used to accept one, which is how
        # `cleanup_tasks!` passed a Tuple for years, threw on every real sweep, and stayed green
        # here (#379).
        endswith(k, "__@in") && !(v isa AbstractVector) &&
            error("MockTaskQuerySet: '$k' was given a $(typeof(v)); PormG accepts only a " *
                  "Vector for `__@in` and refuses anything else.")
    end

    # Recorded AFTER validation, so `_filters_seen` holds only filters a query could actually
    # run with -- otherwise an assertion written against it alone could be satisfied by a query
    # that threw. Recorded here rather than in `filter` because accumulation means only the
    # terminal op knows the whole of it.
    push!(getfield(qs, :mdb).seen, copy(filters))

    # AFTER the filter-key check: a misspelled filter is the more specific diagnosis, and the
    # `@test_throws` in "the mock refuses what PormG refuses" drive `m.objects` directly.
    table = _selected_table(qs)
    rows = Dict{String, Any}[]

    for row in values(table)
        matches = true
        for (k, v) in filters
            matches = k == MOCK_OR_KEY ? any(((ik, iv),) -> _mock_matches(row, ik, iv), v) :
                                         _mock_matches(row, k, v)
            matches || break
        end
        matches && push!(rows, row)
    end

    return rows
end

# One filter term against one row. Shared by the ANDed terms and by each `Qor` member, so the two
# cannot evaluate the same key differently.
function _mock_matches(row::Dict{String, Any}, k::String, v)
    if k == "id"
        return row["id"] == v
    elseif k == "id__@in"
        # A retention sweep's page: the ids it read, re-checked for eligibility as it deletes.
        return row["id"] in v
    elseif k == "id__@gt"
        # The keyset cursor (#237). Julia's codepoint order is SQLite's default BINARY collation;
        # the ext never compares ids in Julia, so a collation that differs would not change what
        # this models.
        return row["id"] > v
    elseif k == "run_id"
        # The run half of try_transition!'s compare — see #108. Without this branch
        # the mock would `error` on every fenced transition.
        return row["run_id"] == v
    elseif k == "status"
        return row["status"] == v
    elseif k == "status__@in"
        return row["status"] in v
    elseif k == "queue_name"
        return row["queue_name"] == v
    elseif k == "queue_name__@in"
        # The web tick's lease scan (#514): only the queues its runtime declares external.
        return row["queue_name"] in v
    elseif k == "completed_at__@lte"
        return row["completed_at"] !== nothing && row["completed_at"] <= v
    elseif k == "completed_at__@isnull"
        return (row["completed_at"] === nothing) == v
    elseif k == "watchers"
        # Exact match on the serialized document — the compare half of
        # add_watcher!'s CAS. Without this branch the filter fell through and
        # matched on `id` alone, so the CAS always appeared to win.
        return row["watchers"] == v
    elseif k == "id__@startswith"
        return startswith(row["id"], v)
    elseif k == "watchers__@startswith"
        # The submitter count (#514): a prefix of the serialized list, as LIKE 'x%' reads it.
        return startswith(row["watchers"], v)
    elseif k == "watchers__@contains"
        # Substring match on the serialized JSON, like the real backend.
        return occursin(v, row["watchers"])
    elseif k == "external"
        return _mock_col(row, "external") == v
    elseif k == "claimed_by"
        return _mock_col(row, "claimed_by") == v
    elseif k == "lease_expires_at__@lt"
        # NULL compares as unknown in SQL, so an unleased row never matches.
        lease = _mock_col(row, "lease_expires_at")
        return lease !== nothing && lease < v
    end
    # Unreachable: `_filtered_rows_locked` rejected every key not in `MODELLED_FILTER_KEYS`
    # before reaching here. Kept as the belt to that braces, so adding a key to the constant
    # without a branch here fails loudly.
    _reject_filter_key(k)
end

# `ORDER BY` then `LIMIT`, for the read ops. Sorting a fresh vector of live rows, never the table.
function _ordered_limited!(qs::MockTaskQuerySet, rows::Vector{Dict{String, Any}})
    order = getfield(qs, :order)
    if order !== nothing
        for c in order
            c in MOCK_ORDER_COLUMNS ||
                error("MockTaskQuerySet: unmodelled order_by '$c' -- teach the mock about it.")
        end
        sort!(rows; by = r -> Tuple(r[c] for c in order))
    end
    lim = getfield(qs, :limit)
    lim === nothing || length(rows) <= lim || resize!(rows, lim)
    return rows
end

# Rows handed OUT are snapshots. A live row stays readable field-by-field after the lock is
# dropped, while another thread's `update` writes it field-by-field -- a torn read inside
# `_from_db_record` that locking the table alone would not prevent.
#
# `copy` is shallow, and that is an exact snapshot ONLY because every column this mock stores is
# an immutable scalar (String, Float64, DateTime, nothing) -- `watchers` is the serialized JSON
# string, not a vector. Put a mutable value in a column and this quietly becomes an alias again.
_snapshot(row::Dict{String, Any}) = copy(row)

function _snapshot(qs::MockTaskQuerySet, row::Dict{String, Any})
    cols = getfield(qs, :projection)
    cols === nothing && return _snapshot(row)
    return Dict{String, Any}(c => (haskey(MOCK_COLUMN_DEFAULTS, c) ? _mock_col(row, c) : row[c])
                             for c in cols)
end

# A read that asked for `FOR UPDATE` records it, with whether it ran inside the transaction seam.
function _record_lock!(qs::MockTaskQuerySet)
    opts = getfield(qs, :for_update)
    opts === nothing && return nothing
    mdb = getfield(qs, :mdb)
    push!(mdb.locks, (in_tx = mdb.in_tx[], opts = opts))
    return nothing
end

# The mock's VALUE refusals are PormG's own (#791): every column a `create` or `update` writes
# goes through `PormG.validate_value` (PingoLee/PormG.jl#1239), the write path's per-field checks,
# against the real `nitro_task` model -- an unknown column, NULL in a NOT NULL one, a wrong type, a
# string over `max_length`, a NUL in text (PormG#951). `MOCK_VALUE_MODEL` is bound to an offline key
# below. The query-SHAPE refusals (no connection, an unmodelled filter, an unfiltered update...)
# are the mock's own, above and below: `validate_value` checks values, not queries. One gap, where
# the mock is laxer than PormG: `validate_value` applies `create`'s rules, which allow the primary
# key, so the mock's `update` accepts a primary-key write a real `update` refuses.
function _mock_validate_values(pairs)
    for (k, v) in pairs
        PormG.validate_value(MOCK_VALUE_MODEL, k, v)
    end
end

function Base.getproperty(qs::MockTaskQuerySet, name::Symbol)
    if name === :filter
        return function(args...)
            pairs = Pair{String, Any}[]
            for a in args
                if a isa Pair{String}
                    push!(pairs, a)
                elseif a isa PormG.SQLTypeQor
                    haskey(getfield(qs, :filters), MOCK_OR_KEY) &&
                        error("MockTaskQuerySet: only one Qor per query is modelled.")
                    push!(pairs, MOCK_OR_KEY => _mock_or_pairs(a))
                else
                    error("MockTaskQuerySet: unmodelled filter argument $(typeof(a)).")
                end
            end
            # ACCUMULATE onto this object and return it, exactly as PormG's `_filter!`
            # does (`push!(q.filter, …)`; see its "Calls ACCUMULATE (ANDed)" note).
            #
            # This used to return a fresh queryset with a copied filter dict, which made
            # `base.filter(A)` and `base.filter(B)` independent. Against real PormG they
            # are not: the second call ANDs onto the first. A mock that branches where the
            # real thing accumulates turns an intersection bug into a passing test.
            filters = getfield(qs, :filters)
            for (k, v) in pairs
                filters[k] = v
            end
            return qs
        end
    elseif name === :db
        return function(db_key::String)
            # PormG's `_db!` assigns `q.connect_key` and returns the SAME object -- the
            # mutate-and-return-self shape `filter` above uses, not a fresh queryset.
            #
            # This used to be `(_db_key) -> qs`: the key was accepted and thrown away, so
            # `_task_objects(store)` was indistinguishable from `store.model.objects` and
            # deleting `.db(store.db_key)` from the ext kept this whole file green (#203).
            setfield!(qs, :db_key, db_key)
            return qs
        end
    elseif name === :values
        return function(cols::String...)
            # Mutate-and-return-self, like `filter` and `db`.
            setfield!(qs, :projection, collect(String, cols))
            return qs
        end
    elseif name === :order_by
        return function(cols::String...)
            setfield!(qs, :order, collect(String, cols))   # last call wins, as in PormG
            return qs
        end
    elseif name === :select_for_update
        f = function(; kw...)
            setfield!(qs, :for_update, NamedTuple(kw))
            return qs
        end
        return f
    elseif name === :limit
        return function(n::Int)
            setfield!(qs, :limit, n)
            return qs
        end
    elseif name === :list
        return function()
            return lock(_mock_lock(qs)) do
                _record_lock!(qs)
                Dict{String,Any}[_snapshot(qs, r) for r in _ordered_limited!(qs, _filtered_rows_locked(qs))]
            end
        end
    elseif name === :first
        return function()
            return lock(_mock_lock(qs)) do
                _record_lock!(qs)
                rows = _ordered_limited!(qs, _filtered_rows_locked(qs))
                isempty(rows) ? nothing : _snapshot(qs, first(rows))
            end
        end
    elseif name === :count
        # `SELECT COUNT(*)` over the filtered rows: the submit-time bounds of an external queue
        # (#514). Exact here, as it is in one statement on a real database.
        return function()
            return lock(_mock_lock(qs)) do
                length(_filtered_rows_locked(qs))
            end
        end
    elseif name === :create
        return function(pairs::Pair{String,<:Any}...)
            _mock_validate_values(pairs)
            row = Dict{String,Any}()
            for (k, v) in pairs
                row[k] = v
            end
            return lock(_mock_lock(qs)) do
                _selected_table(qs)[row["id"]] = row
                # A snapshot like every other read. The ext discards this return value, so
                # nothing observes the difference -- which is exactly why this should not be the
                # one method that leaks a live row out from under the lock.
                _snapshot(row)
            end
        end
    elseif name === :update
        return function(pairs::Pair{String,<:Any}...)
            # PormG refuses an unfiltered update outright (`UnsafeMutationError`). A store bug
            # that lost its `.filter(...)` and rewrote every row used to read as a pass here.
            isempty(getfield(qs, :filters)) &&
                error("MockTaskQuerySet: update() requires a filter -- refusing to update " *
                      "every row, as PormG does.")
            _mock_validate_values(pairs)
            # Return the affected-row count, matching PormG's Django-style `update`.
            # It used to return `nothing`, which would make every compare-and-set in
            # the store read as a failure — or, worse, as an untested success.
            # The compare (`_filtered_rows_locked`) and the set (`row[k] = v`) happen in ONE
            # lock hold, because that is what an UPDATE ... WHERE is -- and it is the premise
            # `try_transition!` and `add_watcher!` build their compare-and-set on. Holding the
            # lock any WIDER than this would be wrong: the window between a store's read and its
            # update is the thing #88 and #108 exist to test.
            return lock(_mock_lock(qs)) do
                touched = 0
                for row in _filtered_rows_locked(qs)
                    for (k, v) in pairs
                        row[k] = v
                    end
                    touched += 1
                end
                touched
            end
        end
    elseif name === :delete
        # Bound to a local instead of returned directly: Julia 1.13's parser drops the
        # parameter block of a keyword-only `return function(; kw=default)` written inside
        # a `function ... end` body, lowering it to `function kw = default` and erroring
        # with `invalid assignment location`. 1.12 parses it fine. `f = function(; …)` then
        # `return f` parses correctly on both.
        delete_fn = function(; allow_delete_all::Bool=false)
            # PormG's real guard: an unfiltered delete throws unless opted into explicitly.
            (!allow_delete_all && isempty(getfield(qs, :filters))) &&
                error("MockTaskQuerySet: delete() must have a filter -- pass " *
                      "allow_delete_all = true to delete every row, as PormG requires.")
            # PormG's `UnsafeMutationError`: a paged delete is refused, not silently widened.
            (getfield(qs, :order) !== nothing || getfield(qs, :limit) !== nothing) &&
                error("MockTaskQuerySet: delete() refuses order_by/limit, as PormG does.")
            hook = getfield(qs, :mdb).before_delete
            h, hook[] = hook[], nothing
            h === nothing || h()
            return lock(_mock_lock(qs)) do
                table = _selected_table(qs)
                count = 0
                for row in _filtered_rows_locked(qs)
                    delete!(table, row["id"])
                    count += 1
                end
                (count, Dict{String, Integer}("nitro_task" => count))
            end
        end
        return delete_fn
    else
        return getfield(qs, name)
    end
end

# Iterating a queryset is NOT supported, and saying so beats the plausible-looking
# implementation that used to be here. That one called `_filtered_rows` per STEP: it re-ran the
# whole filter for every element and appended a fresh `seen` entry for every element, so the
# exact-count `_filters_seen` assertions would have broken the moment anything used it. Nothing
# does -- the ext's two `for row in` sites iterate the Vectors `.list()` returns, and no test
# iterates a queryset. Fail loudly rather than look supported, exactly as this file already does
# for an unmodelled filter key.
Base.iterate(::MockTaskQuerySet, args...) =
    error("MockTaskQuerySet: a queryset is not iterable -- call `.list()` and iterate that. " *
          "A per-step re-filter would also append one `_filters_seen` entry per row.")

struct MockTaskModel
    mdb::MockDB
end

# Every connection this model may be queried on. A test that exercises routing names both
# (`MockTaskModel("db", "tasks")`); the no-argument form is the single connection every test
# that does not care about routing uses.
MockTaskModel(db_keys::String...) = MockTaskModel(MockDB(db_keys...))

function Base.getproperty(m::MockTaskModel, name::Symbol)
    if name === :objects
        # No connection selected yet -- exactly what PormG's `model.objects` hands back.
        # `.db(key)` is what picks one.
        return MockTaskQuerySet(getfield(m, :mdb), nothing, Dict{String,Any}())
    elseif name === :_table
        # The DEFAULT connection's table: what every assertion that does not care about
        # routing means, kept as an alias rather than rewritten at ~30 call sites.
        #
        # LIVE, not a snapshot -- `_tables` carries identity assertions and the routing testsets
        # write rows through it directly. So a direct read through these aliases is only valid
        # once the runtime is quiesced or the task under test has reached a terminal state. That
        # holds at every existing call site; preserve it when adding one, or go through
        # `.objects` and take the lock.
        return getfield(m, :mdb).tables["db"]
    elseif name === :_tables
        return getfield(m, :mdb).tables
    elseif name === :_filters_seen
        return getfield(m, :mdb).seen
    end
    return getfield(m, name)
end

# A model that fails the next `fail_next[]` reads and then behaves normally.
#
# The failure has to be *transient* to be a meaningful test: `_register_or_watch!`
# reads the row, and then `set_task!` reads it again before writing. A mock that
# failed every read would make the write throw too, so the submit would abort for
# the wrong reason and the test would pass against the unpatched code. Failing
# exactly one read reproduces the real hazard — a connection blip that makes
# `get_task_info` report an existing row as absent, skipping the cross-user gate.
struct FlakyReadQuerySet
    inner::MockTaskQuerySet
    fail_next::Ref{Int}
    fail_ids::Set{String}
    # #791: the next N reads raise `OperationalError`, PormG's transient class, which the store's
    # `with_read_retry` retries; `fail_next` raises a plain error, which it does not. `reads` counts
    # every guarded read, so a test can tell one read from a read and its retry.
    blips::Ref{Int}
    reads::Ref{Int}
end

function _flaky_guard(qs::FlakyReadQuerySet)
    inner = getfield(qs, :inner)
    fail_next = getfield(qs, :fail_next)
    fail_ids = getfield(qs, :fail_ids)
    blips = getfield(qs, :blips)
    reads = getfield(qs, :reads)

    # Under the database lock, for two reasons. `fail_ids` is mutated by the test task while the
    # queue processor is live (see `fail_id!` below), so the membership test races it. And the
    # counted branch is a read-decide-decrement -- "exactly one read fails" is an assertion a
    # lost update would quietly break. This is a SEPARATE hold from the `inner.first()` that
    # follows, not a nested one: the guard models a failed connection, which is its own event
    # and not part of the read it precedes.
    lock(getfield(inner, :mdb).lock) do
        reads[] += 1
        if blips[] > 0
            blips[] -= 1
            throw(PormG.OperationalError("sqlite", ErrorException("simulated dropped connection");
                                         message = "database is locked"))
        end
        # Targeted: fail only reads filtered to a specific task id, so a test can
        # break one row's read without disturbing the writes around it.
        id = Base.get(getfield(inner, :filters), "id", nothing)
        if id !== nothing && id in fail_ids
            error("simulated database read failure for '$id'")
        end

        # Counted: fail the next N reads whatever they touch.
        if fail_next[] > 0
            fail_next[] -= 1
            error("simulated transient database read failure")
        end
    end
    return nothing
end

function Base.getproperty(qs::FlakyReadQuerySet, name::Symbol)
    inner = getfield(qs, :inner)
    fail_next = getfield(qs, :fail_next)
    fail_ids = getfield(qs, :fail_ids)

    blips = getfield(qs, :blips)
    reads = getfield(qs, :reads)

    if name === :db
        return (key::String) -> FlakyReadQuerySet(inner.db(key), fail_next, fail_ids, blips, reads)
    elseif name in (:filter, :values, :order_by, :limit, :select_for_update)
        # Every chaining builder is re-wrapped. Falling through to `inner` would hand back the bare
        # queryset, and the `.list()` after a projection or a page would bypass the guard.
        return (args...; kw...) -> FlakyReadQuerySet(getproperty(inner, name)(args...; kw...), fail_next, fail_ids, blips, reads)
    elseif name === :first
        return function()
            _flaky_guard(qs)
            return inner.first()
        end
    elseif name === :list
        return function()
            _flaky_guard(qs)
            return inner.list()
        end
    end
    return getproperty(inner, name)
end

struct FlakyReadModel
    mdb::MockDB
    # Assigned directly by the test task (`flaky.fail_next[] = 1`). That is safe WITHOUT the
    # lock only because every testset doing so is sequential -- nothing is in flight at that
    # point. `fail_ids` is the opposite case and has helpers below.
    fail_next::Ref{Int}
    fail_ids::Set{String}
    # The two #791 knobs, `FlakyReadQuerySet`'s; set by the test task while nothing is in flight.
    blips::Ref{Int}
    reads::Ref{Int}
end

FlakyReadModel(db_keys::String...) =
    FlakyReadModel(MockDB(db_keys...), Ref(0), Set{String}(), Ref(0), Ref(0))

# The test-side writers to `fail_ids`. Guarding only the READ in `_flaky_guard` would be a
# no-op: these fire either side of a `timedwait` with a queued task in flight, so the `Set` is
# genuinely mutated while the processor is testing membership in it.
fail_id!(m::FlakyReadModel, id::String) =
    lock(() -> push!(getfield(m, :fail_ids), id), getfield(m, :mdb).lock)
unfail_id!(m::FlakyReadModel, id::String) =
    lock(() -> delete!(getfield(m, :fail_ids), id), getfield(m, :mdb).lock)

function Base.getproperty(m::FlakyReadModel, name::Symbol)
    if name === :objects
        return FlakyReadQuerySet(
            MockTaskQuerySet(getfield(m, :mdb), nothing, Dict{String,Any}()),
            getfield(m, :fail_next),
            getfield(m, :fail_ids),
            getfield(m, :blips),
            getfield(m, :reads),
        )
    elseif name === :_table
        return getfield(m, :mdb).tables["db"]
    elseif name === :_tables
        return getfield(m, :mdb).tables
    elseif name === :_filters_seen
        return getfield(m, :mdb).seen
    end
    return getfield(m, name)
end

# A model that simulates another process appending a watcher in the window between our
# read and our UPDATE.
#
# Deterministic on purpose. A thread-based race would be the obvious way to test this and
# the wrong one: it passes or fails on scheduler luck, behaves differently at
# `nthreads` 1 and 2 (CI runs both), and cannot prove the retry path ran at all. Injecting
# the competing write exactly once, at exactly the vulnerable moment, forces the CAS to
# match zero rows and take its retry — the whole point of #88's fix.
struct RacingWatcherQuerySet
    inner::MockTaskQuerySet
    inject_next::Ref{Int}
    intruder::String
end

function Base.getproperty(qs::RacingWatcherQuerySet, name::Symbol)
    inner = getfield(qs, :inner)
    inject_next = getfield(qs, :inject_next)
    intruder = getfield(qs, :intruder)

    if name === :db
        return (key::String) -> RacingWatcherQuerySet(inner.db(key), inject_next, intruder)
    elseif name === :filter
        return (args...) -> RacingWatcherQuerySet(inner.filter(args...), inject_next, intruder)
    elseif name === :update
        return function(pairs::Pair{String,<:Any}...)
            # Only a watchers CAS is worth racing, and only once.
            is_watcher_cas = any(p -> first(p) == "watchers", pairs) &&
                             haskey(getfield(inner, :filters), "watchers")
            # Under the lock: this is the ONE other place a row is written, so leaving it out
            # would make "rows are only touched under the lock" false the day it lands, however
            # single-threaded this particular testset is.
            #
            # A SEPARATE hold from the `inner.update` below, deliberately. The intruder's write
            # is a different statement that lands FIRST -- that is the whole point -- and fusing
            # the two would make the CAS see its own injection and never take its retry.
            if is_watcher_cas
                lock(getfield(inner, :mdb).lock) do
                    # Read, decide and decrement in ONE hold -- the same read-modify-write
                    # `_flaky_guard` locks `fail_next` for. Testing the counter outside the hold
                    # and decrementing inside it would let two injections both pass the test and
                    # drive it to -1.
                    #
                    # Nested rather than an early `return`: inside a `do` block a `return` exits
                    # the closure, not `update`, so `inner.update` below still runs -- but that
                    # is exactly the Julia footgun a later rewrite of `lock(l) do ... end` into
                    # `lock(l); try ... finally unlock(l) end` would silently invert, skipping
                    # the CAS on every retry. Six lines nest for free; do not trade them back.
                    if inject_next[] > 0
                        inject_next[] -= 1
                        # The competing write lands first, so our compare value is now stale.
                        # `_selected_table`, not the raw tables dict: the intruder must land on
                        # the SAME connection the store is querying, or the CAS would never
                        # see it.
                        for row in values(_selected_table(inner))
                            current = JSON.parse(row["watchers"])
                            intruder in current && continue
                            row["watchers"] = JSON.json(vcat(current, intruder))
                        end
                    end
                end
            end
            return inner.update(pairs...)
        end
    end
    return getproperty(inner, name)
end

struct RacingWatcherModel
    mdb::MockDB
    inject_next::Ref{Int}
    intruder::String
end

RacingWatcherModel(table::Dict{String, Dict{String, Any}}, inject_next::Ref{Int}, intruder::String) =
    RacingWatcherModel(
        MockDB(Dict{String, Dict{String, Dict{String, Any}}}("db" => table),
               Dict{String, Any}[], ReentrantLock()),
        inject_next, intruder)

function Base.getproperty(m::RacingWatcherModel, name::Symbol)
    if name === :objects
        return RacingWatcherQuerySet(
            MockTaskQuerySet(getfield(m, :mdb), nothing, Dict{String,Any}()),
            getfield(m, :inject_next),
            getfield(m, :intruder),
        )
    elseif name === :_table
        return getfield(m, :mdb).tables["db"]
    elseif name === :_tables
        return getfield(m, :mdb).tables
    elseif name === :_filters_seen
        return getfield(m, :mdb).seen
    end
    return getfield(m, name)
end

# A model that lands another process's write at one exact point of a store method (#379): right
# after a `.first()` read returns a row (`:after_first`), just before `replace_task!`'s UPDATE
# (`:before_replace_update`), or in place of the next `.create` (`:on_create`, which may throw
# what the driver would). Each hook is one-shot and runs under the
# database lock with the connection's table, for the reason `RacingWatcherQuerySet` gives:
# deterministic, and it proves the window was actually hit.
struct InterloperQuerySet
    inner::MockTaskQuerySet
    hooks::Dict{Symbol, Any}
end

function _run_hook!(qs::InterloperQuerySet, name::Symbol)
    inner = getfield(qs, :inner)
    lock(getfield(inner, :mdb).lock) do
        hook = pop!(getfield(qs, :hooks), name, nothing)
        hook === nothing || hook(_selected_table(inner))
    end
    return nothing
end

function Base.getproperty(qs::InterloperQuerySet, name::Symbol)
    inner = getfield(qs, :inner)
    hooks = getfield(qs, :hooks)
    if name === :db
        return (key::String) -> InterloperQuerySet(inner.db(key), hooks)
    elseif name in (:filter, :values, :order_by, :limit, :select_for_update)
        # Re-wrapped, so a hook still fires at the end of a longer chain -- `claim_next!`'s read
        # is `.filter(...).order_by(...).select_for_update(...).first()` (#514).
        return (args...; kw...) -> InterloperQuerySet(getproperty(inner, name)(args...; kw...), hooks)
    elseif name === :first
        return function()
            row = inner.first()
            row === nothing || _run_hook!(qs, :after_first)
            return row
        end
    elseif name === :list
        return function()
            rows = inner.list()
            # `requeue_expired!`'s read of the expired leases (#514): a renew landing between
            # it and the fenced write.
            haskey(getfield(inner, :filters), "lease_expires_at__@lt") &&
                _run_hook!(qs, :after_expired_read)
            return rows
        end
    elseif name === :create
        return function(pairs::Pair{String,<:Any}...)
            _run_hook!(qs, :on_create)
            return inner.create(pairs...)
        end
    elseif name === :update
        return function(pairs::Pair{String,<:Any}...)
            cols = Set(first(p) for p in pairs)
            # `replace_task!` is the one UPDATE that writes `run_id` AND `watchers`, so this lands
            # between exactly ITS read and its UPDATE, whatever other reads the calling path made
            # first. (The claim operations write `run_id` too since #514, never `watchers`.)
            ("run_id" in cols && "watchers" in cols) && _run_hook!(qs, :before_replace_update)
            # `claim_next!`'s fenced write: the one UPDATE that takes a PENDING row to a consumer.
            ("claimed_by" in cols && get(getfield(inner, :filters), "status", nothing) == "PENDING") &&
                _run_hook!(qs, :before_claim_update)
            # A transition to CANCELLED: `cancel_task`'s claim, the window a consumer's claim can
            # land in (#514).
            any(p -> first(p) == "status" && last(p) == "CANCELLED", pairs) &&
                _run_hook!(qs, :before_cancel_update)
            # Any write of a status, by the status written (`:before_status_RUNNING`, ...), and any
            # write of a column (`:before_set_watchers`, ...): where a test throws what the driver
            # would, at the one statement it is about (#917).
            for p in pairs
                first(p) == "status" && _run_hook!(qs, Symbol(:before_status_, last(p)))
                _run_hook!(qs, Symbol(:before_set_, first(p)))
            end
            return inner.update(pairs...)
        end
    end
    return getproperty(inner, name)
end

struct InterloperModel
    mdb::MockDB
    hooks::Dict{Symbol, Any}
end

InterloperModel() = InterloperModel(MockDB(), Dict{Symbol, Any}())

function Base.getproperty(m::InterloperModel, name::Symbol)
    if name === :objects
        return InterloperQuerySet(MockTaskQuerySet(getfield(m, :mdb), nothing, Dict{String,Any}()),
                                  getfield(m, :hooks))
    elseif name === :_table
        return getfield(m, :mdb).tables["db"]
    end
    return getfield(m, name)
end

# A stored column whose bytes cannot even be read: the synthetic stand-in for an overflow or OOM
# raised while decoding, which cannot safely be produced for real in-process (#254, #301). The
# depth scan reads code units first, so this throws where a real overflow would have come from.
struct ExplodingText <: AbstractString
    exc::Exception
end
Base.ncodeunits(::ExplodingText) = 2
Base.codeunit(::ExplodingText) = UInt8
Base.codeunit(t::ExplodingText, ::Int) = throw(t.exc)
Base.isvalid(::ExplodingText, ::Int) = true
Base.iterate(t::ExplodingText, ::Int = 1) = throw(t.exc)

# Every query raises `exc`, as the session tests' `ThrowingMockModel` does: for a Ctrl-C on every
# task-store call (#904).
struct ThrowingTaskModel
    exc::Exception
end
function Base.getproperty(m::ThrowingTaskModel, name::Symbol)
    name === :objects && return m
    name === :db && return (_db_key::String) -> m
    return (args...; kwargs...) -> throw(getfield(m, :exc))
end

function _load_pormg_worker_store_type()
    try
        @eval using PormG
    catch
        return nothing
    end

    ext = Base.get_extension(Nitro, :NitroPormGExt)
    return isnothing(ext) ? nothing : getproperty(ext, :PormGWorkerStore)
end

const RealPormGWorkerStore = _load_pormg_worker_store_type()

# -- A stand-in PormG connection, for the #202 guard and the delete refusals ------
#
# Mirrors `FakeSessionPool` in `pormg_session_tests.jl`; see the rationale there. A real `Settings`
# around a fake pool under a test-only key, where nothing should reach a driver; the factory's
# bootstrap runs on a real SQLite file instead (#791). Only `fetch` is overridden, on our own
# concrete type, so it is more specific than PormG's method rather than piracy.
struct FakeTaskPool <: PormG.PormGSQLite
    sql::Vector{String}
end

# `change_data` is the switch a real `connection.yml` sets, which PormG's `delete()` reads before
# any SQL (#379, #398). `db_def_folder = key`: the default folder is "db" for every key.
fake_task_settings(conn::FakeTaskPool, key::String; change_data::Bool = false) =
    PormG.Configuration.Settings(connections = conn, change_data = change_data, db_def_folder = key)

PormG.ConnectionPool.fetch(c::FakeTaskPool, sql::String; kwargs...) =
    (push!(c.sql, sql); nothing)

# Connections that only RENDER: `delete(; show_query = :dict, connection = …)` builds the statement
# a dialect would run without touching a database, which is all the #398 shape pin needs.
struct ShapeSQLite <: PormG.PormGSQLite end
struct ShapePostgres <: PormG.PormGPostgres end
PormG.backend_sqlite_version(::ShapeSQLite) = 3045000

# A connection whose `nitro_task` has the `run_id` column or does not, and that answers the way a
# real driver does (#366): a statement naming a missing column throws, and so does an `ALTER` adding
# one that is already there. `FakeTaskPool` answers every statement, so it cannot tell a probe from
# a migration, or say which of them failed.
#
# The UNQUALIFIED `SELECT "run_id" FROM "nitro_task"` is modelled as SQLite really runs it: as the
# string literal 'run_id', which succeeds whether the column exists or not (SQLite's default
# double-quoted-string fallback; checked against the SQLite that SQLite.jl bundles, 3.53.4). It is
# the natural spelling of the probe, and it falls through to the success arm below on purpose -- a
# regression to it leaves a pre-#108 table unmigrated here.
#
# Only the exact qualified spelling the ext uses counts as a probe. Another correct spelling would
# fall through to "succeeds" and fail these tests; that is accepted, because the spelling IS the fix.
mutable struct FakeSchemaPool <: PormG.PormGSQLite
    sql::Vector{String}
    has_run_id::Bool
    # The `ALTER` throws this whatever the schema says -- a lock timeout, a permission error.
    alter_error::Union{Nothing, Exception}
    # The probe throws this whatever the schema says -- a Ctrl-C.
    probe_error::Union{Nothing, Exception}
    # Another process adds the column between our probe and our `ALTER`.
    concurrent_add::Bool
    # The claim and named-job columns (#514) this table has. They are modelled with the same
    # probe/ALTER semantics as `run_id`, minus the fault injection above, which stays `run_id`'s.
    claim_columns::Set{String}
end

const CLAIM_COLUMNS = ("external", "attempt", "claimed_by", "lease_expires_at")
# Step 2's named-job columns, added after the claim columns shipped.
const JOB_COLUMNS = ("job_name", "job_args")
const ADDED_COLUMNS = (CLAIM_COLUMNS..., JOB_COLUMNS...)

# A table "has run_id" means a current table unless said otherwise: it has every added column too.
FakeSchemaPool(has_run_id::Bool; alter_error=nothing, probe_error=nothing,
               concurrent_add::Bool=false,
               claim_columns = has_run_id ? Set(ADDED_COLUMNS) : Set{String}()) =
    FakeSchemaPool(String[], has_run_id, alter_error, probe_error, concurrent_add,
                   Set{String}(claim_columns))

function PormG.ConnectionPool.fetch(c::FakeSchemaPool, sql::String; kwargs...)
    push!(c.sql, sql)
    if startswith(sql, "ALTER TABLE \"nitro_task\" ADD COLUMN \"run_id\"")
        c.concurrent_add && (c.has_run_id = true)
        c.alter_error === nothing || throw(c.alter_error)
        c.has_run_id && error("duplicate column name: run_id")
        c.has_run_id = true
    elseif occursin("\"nitro_task\".\"run_id\"", sql)
        c.probe_error === nothing || throw(c.probe_error)
        c.has_run_id || error("no such column: nitro_task.run_id")
    else
        for col in ADDED_COLUMNS
            if startswith(sql, "ALTER TABLE \"nitro_task\" ADD COLUMN \"$col\"")
                col in c.claim_columns && error("duplicate column name: $col")
                push!(c.claim_columns, col)
            elseif occursin("\"nitro_task\".\"$col\"", sql)
                col in c.claim_columns || error("no such column: nitro_task.$col")
            end
        end
    end
    return nothing
end

# The extension module itself, for the private `task_model` accessor the #202 guard drives.
const PormGExt = Base.get_extension(Nitro, :NitroPormGExt)

# The model the mock's values are validated against (`_mock_validate_values`, #791), bound to an
# offline key for the whole file and removed at its end. Its own key, never "db": the file's
# other fixtures register and remove "db" around single assertions. Held for the whole item
# because `validate_value` reads the key's settings on every call (a per-call registration would
# race under the threaded fixtures), and not in a `finally` because the item defines `const`s and
# types at top level, which a `try` block refuses. An error that escapes a `@testset` therefore
# leaks it; the key is offline, so a later query that fell back to it fails loudly rather than
# reaching a database.
const MOCK_VALUE_KEY = "nitro-791-mock-values-task"
haskey(PormG.config, MOCK_VALUE_KEY) &&
    error("test-only PormG connection key is already registered: $MOCK_VALUE_KEY")
PormG.Configuration.register_offline(MOCK_VALUE_KEY)
const MOCK_VALUE_MODEL = PormGExt.task_model(MOCK_VALUE_KEY)

# `_bind_model!` goes through `PormG.Models.bind!`, which refuses a key no configuration is loaded
# under (#791). A test that only BUILDS a model or store registers the key offline for the build:
# SQL renders, nothing connects, and the binding outlives the entry. A key something else already
# loaded is left alone, and only the keys registered here are removed -- `PormG.config` is global,
# and a leaked entry would become PormG's sole-connection fallback for every later item.
function with_offline_keys(f, keys::String...)
    added = String[]
    try
        for k in keys
            haskey(PormG.config, k) && continue
            PormG.Configuration.register_offline(k; adapter = :sqlite)
            push!(added, k)
        end
        return f()
    finally
        foreach(PormG.Configuration.unregister_connection, added)
    end
end

# `claim_next!` runs in a transaction (#514), through a seam on the store's model. The mocks have
# no transactions, so their method runs the body directly -- and marks the database as inside one
# for its duration, which is what `MockDB.locks` records against each `FOR UPDATE` read.
function _mock_transaction(f::Function, mdb::MockDB)
    mdb.in_tx[] && error("MockDB: nested claim transaction -- the ext opens exactly one per attempt")
    mdb.in_tx[] = true
    try
        return f()
    finally
        mdb.in_tx[] = false
    end
end
PormGExt._store_transaction(f::Function, m::Union{MockTaskModel, InterloperModel, FlakyReadModel},
                            ::String) = _mock_transaction(f, getfield(m, :mdb))
# No transactions at all: the body runs, and its first query throws (#917).
PormGExt._store_transaction(f::Function, ::ThrowingTaskModel, ::String) = f()

# FAIL, do not skip (#128). This branch used to be
# `@test_skip "PormG is not available, ..."`, which the Test stdlib reports as
# `Broken 1` -- one line in a 3,500-assertion summary, with the run still exiting 0.
# Everything below this point (~112 assertions across 24 testsets, the only coverage
# the SHIPPED `ext/NitroPormGExt.jl` store ever gets) silently did not run.
#
# `PormG` is a declared `[targets].test` dependency, so it is present under every
# supported way of invoking this suite. Its absence is an environment bug, not a
# configuration this file should accommodate -- see the bootstrap guard in
# `test/runtests.jl`, which refuses the run before any item starts. This assertion is
# the defence in depth behind it, for a REPL or a direct `NitroTestRunner` call
# that never goes through `test/runtests.jl`.
if RealPormGWorkerStore === nothing
    error("PormG is not available, so NitroPormGExt.PormGWorkerStore cannot be loaded. " *
          "PormG is a declared `[targets].test` dependency: this is a broken test " *
          "environment, not a valid configuration, and failing here is deliberate (#128). " *
          "Run `bash scripts/worktree_setup.sh` in a worktree, unset a stale " *
          "`NITRO_TEST_REDISPATCH`, or re-provision with `Pkg.test()`.")
else
    @testset "PormGWorkerStore interface and persistence" begin
        store = RealPormGWorkerStore(model=MockTaskModel())
        rt_store = WorkerRuntime(store)

        @test store isa AbstractWorkerStore
        @test store.db_key == "db"

        # The shipped persistent backend satisfies the whole contract. This is the check a
        # third-party store (#9's Redis backend, say) runs in its own suite, and it is the only
        # thing standing between "PormG forgot a method" and an opaque `MethodError` raised while
        # serving a live task -- which is exactly how the missing `shutdown!` went unnoticed.
        @test isempty(missing_store_methods(RealPormGWorkerStore))

        # The session half of the same contract used to be checked here, because this was the
        # only file that loaded the extension -- `pormg_session_tests.jl` exercised a local
        # replica rather than the shipped type. Since #180 it drives the shipped
        # `PormGSessionStore` and owns that assertion.

        @testset "create and read task" begin
            info = TaskInfo("task-1"; queue_name="reports")
            push!(info.watchers, "user-x")
            set_task!(store, "task-1", info)

            @test store.model._table["task-1"]["started_at"] === nothing
            @test store.model._table["task-1"]["completed_at"] === nothing

            retrieved = get_task_info(store, "task-1")
            @test retrieved !== nothing
            @test retrieved.id == "task-1"
            @test retrieved.status == PENDING
            @test retrieved.queue_name == "reports"
            @test "user-x" in retrieved.watchers
            @test retrieved.started_at === nothing
            @test retrieved.completed_at === nothing
        end

        @testset "update task progress" begin
            retrieved = get_task_info(store, "task-1")
            retrieved.status = RUNNING
            update_progress!(retrieved, 50.0)
            retrieved.started_at = Dates.now(Dates.UTC)
            set_task!(store, "task-1", retrieved)

            updated = get_task_info(store, "task-1")
            @test updated.status == RUNNING
            @test updated.progress == 50.0
            @test updated.started_at isa DateTime
        end

        @testset "active task handle cache belongs to the runtime, not the store (#167)" begin
            # It used to be a `PormGWorkerStore` field with no `InMemoryWorkerStore` counterpart,
            # which is how #166 came to treat the two backends' live-object handling as
            # equivalent when it was not. The store must now contribute no method at all.
            for gone in (get_active_task, get_active_task_info,
                         Nitro.Workers.register_active_task!,
                         Nitro.Workers.deregister_active_task!,
                         Nitro.Workers.register_active_task_info!,
                         Nitro.Workers.deregister_active_task_info!)
                @test !hasmethod(gone, Tuple{RealPormGWorkerStore, String})
            end
            @test !hasmethod(shutdown!, Tuple{RealPormGWorkerStore})

            mock_task = @async sleep(0.01)
            Nitro.Workers.register_active_task!(rt_store, "task-1", mock_task)

            @test get_active_task(rt_store, "task-1") === mock_task
            # A live `Task` can never reach the row, because no field on this store holds one.
            @test !haskey(store.model._table["task-1"], "sys_task")

            Nitro.Workers.deregister_active_task!(rt_store, "task-1")
            @test get_active_task(rt_store, "task-1") === nothing
            wait(mock_task)
        end

        @testset "cleanup deletes only completed tasks older than retain days" begin
            store2 = RealPormGWorkerStore(model=MockTaskModel())

            info1 = TaskInfo("task-active")
            info1.status = RUNNING
            set_task!(store2, "task-active", info1)

            info2 = TaskInfo("task-recent")
            info2.status = COMPLETED
            info2.completed_at = Dates.now(Dates.UTC) - Dates.Day(2)
            set_task!(store2, "task-recent", info2)

            info3 = TaskInfo("task-expired")
            info3.status = COMPLETED
            info3.completed_at = Dates.now(Dates.UTC) - Dates.Day(10)
            set_task!(store2, "task-expired", info3)

            @test cleanup_tasks!(store2, 7) == 1

            @test get_task_info(store2, "task-active") !== nothing
            @test get_task_info(store2, "task-recent") !== nothing
            @test get_task_info(store2, "task-expired") === nothing
            @test cleanup_tasks!(store2, 7) == 0

            # ...and the sweep got there by ASKING for that, not by the rows happening to
            # line up. Checking only the survivors cannot tell a correct three-part
            # predicate from a `delete` that lost one of its legs and was rescued by the
            # fixture (#208).
            pruned = filter(f -> haskey(f, "completed_at__@lte"), store2.model._filters_seen)
            @test !isempty(pruned)
            @test all(f -> haskey(f, "status__@in"), pruned)
            @test all(f -> haskey(f, "completed_at__@isnull") && f["completed_at__@isnull"] == false,
                      pruned)
            # Stringified, as `cleanup_tasks!` builds them -- and terminal statuses only,
            # which is the leg that keeps a RUNNING row with an old `completed_at` alive.
            @test all(f -> Set(f["status__@in"]) ==
                           Set(string.((COMPLETED, FAILED, CANCELLED))), pruned)
        end

        @testset "get_all_tasks lists with user watchers constraint" begin
            store3 = RealPormGWorkerStore(model=MockTaskModel())

            info_a = TaskInfo("task-a")
            push!(info_a.watchers, "user-a")
            set_task!(store3, "task-a", info_a)

            info_b = TaskInfo("task-b")
            push!(info_b.watchers, "user-b")
            set_task!(store3, "task-b", info_b)

            tasks_a = get_all_tasks(store3, Owner("user-a"))
            @test length(tasks_a) == 1
            @test tasks_a[1].id == "task-a"

            tasks_b = get_all_tasks(store3, Owner("user-b"))
            @test length(tasks_b) == 1
            @test tasks_b[1].id == "task-b"

            @test length(get_all_tasks(store3, System())) == 2

            # The narrowing query carried both legs, with the exact spellings the docstring
            # on `_authority_rows` promises: the `::`-terminated id prefix, and the
            # JSON-QUOTED watcher id. Row assertions alone cannot see either -- `"bob"`
            # unquoted would still return the right rows here and match `["bobby"]` in
            # production (#208).
            seen3 = store3.model._filters_seen
            @test any(f -> Base.get(f, "id__@startswith", nothing) == "user-a::", seen3)
            @test any(f -> Base.get(f, "watchers__@contains", nothing) == "\"user-a\"", seen3)
            # `System()` narrows nothing: its leg is a bare `.list()`.
            @test any(isempty, seen3)
        end

        @testset "watcher and status writes survive a concurrent writer (#88)" begin
            store_cas = RealPormGWorkerStore(model=MockTaskModel())

            base = TaskInfo("alice::job")
            push!(base.watchers, "alice")
            replace_task!(store_cas, base.id, base)

            @testset "set_task! does not carry a stale watcher list" begin
                add_watcher!(store_cas, "alice::job", "bob")

                # The #88 mechanism, exactly: another process appended "bob" since this
                # one last read the row, and now this one saves a state transition. It
                # used to rewrite every column, dropping "bob". A transition happens on
                # every start/progress/finish, so this was the dominant loss path —
                # far more frequent than two appends racing each other.
                stale = TaskInfo("alice::job")
                push!(stale.watchers, "alice")
                stale.status = COMPLETED
                set_task!(store_cas, "alice::job", stale)

                persisted = get_task_info(store_cas, "alice::job")
                @test persisted.status == COMPLETED       # the state DID land
                @test "bob" in persisted.watchers         # ...and the grant survived it
            end

            @testset "replace_task! is the one call that may reset watchers" begin
                fresh = TaskInfo("alice::job")
                push!(fresh.watchers, "carol")
                replace_task!(store_cas, "alice::job", fresh)
                @test get_task_info(store_cas, "alice::job").watchers == ["carol"]
            end

            @testset "add_watcher! retries rather than clobbering a racing append" begin
                # Deterministic rather than threaded: a racing mock injects a competing
                # watcher between our read and our UPDATE, so the CAS predicate matches
                # zero rows and the retry loop is forced. This behaves identically at
                # nthreads 1 and 2, unlike a spawn-based race.
                table = Dict{String, Dict{String, Any}}()
                racer = RacingWatcherModel(table, Ref(1), "intruder")
                store_race = RealPormGWorkerStore(model=racer)

                t = TaskInfo("alice::raced")
                push!(t.watchers, "alice")
                replace_task!(store_race, t.id, t)

                @test add_watcher!(store_race, "alice::raced", "bob") == true

                got = get_task_info(store_race, "alice::raced").watchers
                # Both survive: the retry re-read the value the racer left behind and
                # appended to *that*, instead of overwriting an append it never saw.
                @test "intruder" in got
                @test "bob" in got
                @test "alice" in got
            end

            @testset "a NUL in a task's error text does not lose its write (PormG#951)" begin
                # A task's error is its own exception message, which can quote request data.
                # PormG 0.8 refuses a NUL in any bound text value, so storing it raw would make
                # the terminal write raise and drop the failure record. The premise first: the
                # mock refuses what PormG refuses -- by PormG's own rule, `validate_value` (#791)
                # -- or the two asserts below prove nothing.
                m = MockTaskModel()
                @test_throws PormG.InvalidValueError m.objects.db("db").create(
                    "id" => "x", "error" => "a\0b")
                @test_throws "contains a NUL character" m.objects.db("db").create(
                    "id" => "x", "error" => "a\0b")

                store_n = RealPormGWorkerStore(model=MockTaskModel())
                rt_store_n = WorkerRuntime(store_n)
                t = TaskInfo("alice::nul")
                t.error = "bad item \0name"
                # Both write paths that carry `error`: the whole-row write ...
                replace_task!(store_n, t.id, t)
                @test get_task_info(store_n, t.id).error == "bad item �name"
                # ... and the terminal transition.
                @test try_transition!(store_n, t.id, (PENDING,), FAILED;
                                      run_id=t.run_id, error="boom \0 here") == true
                stored = get_task_info(store_n, t.id)
                @test stored.status == FAILED
                @test stored.error == "boom � here"
                reset_runtime!(rt_store_n)
            end

            @testset "try_transition! fires only from the expected status" begin
                store_t = RealPormGWorkerStore(model=MockTaskModel())
                rt_store_t = WorkerRuntime(store_t)
                t = TaskInfo("alice::cas")
                replace_task!(store_t, t.id, t)

                @test try_transition!(store_t, "alice::cas", (PENDING, RUNNING), CANCELLED;
                                      run_id=t.run_id, error="Cancelled") == true
                @test get_task_info(store_t, "alice::cas").status == CANCELLED
                # A task that finished elsewhere cannot be re-transitioned, and the
                # failed attempt writes nothing.
                @test try_transition!(store_t, "alice::cas", (PENDING, RUNNING), COMPLETED;
                                      run_id=nothing) == false
                @test get_task_info(store_t, "alice::cas").status == CANCELLED
                @test try_transition!(store_t, "absent", (PENDING,), CANCELLED;
                                      run_id=nothing) == false

                # The fence and the status precondition rode the SAME filter -- the whole
                # point of #108 is that they are one statement, not a read then a write.
                # A row assertion cannot distinguish that from a `run_id` term dropped
                # against a single-run fixture (#208).
                fenced = filter(f -> haskey(f, "run_id"), store_t.model._filters_seen)
                @test !isempty(fenced)
                @test all(f -> haskey(f, "status__@in") && haskey(f, "id"), fenced)
                @test all(f -> f["run_id"] == string(t.run_id), fenced)
                # `run_id=nothing` is the named opt-out: it omits the term rather than
                # filtering on a missing value.
                @test any(f -> haskey(f, "status__@in") && !haskey(f, "run_id"),
                          store_t.model._filters_seen)
            end
        end

        @testset "a stale run's terminal write cannot land on its successor (#108)" begin
            # Store parity for the probe in `test/workers_tests.jl`. The fence lives in a WHERE
            # clause here rather than in a Julia comparison, so it has to be exercised against
            # the query builder -- a backend that dropped the term would pass every in-memory
            # test in the suite and still reintroduce #108 for its own users.
            store_r = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_r = WorkerRuntime(store_r)

            a = TaskInfo("alice::report")
            a.status = RUNNING
            replace_task!(store_r, a.id, a)

            b = TaskInfo("alice::report")
            replace_task!(store_r, b.id, b)
            @test b.run_id != a.run_id

            @test try_transition!(store_r, a.id, (PENDING, RUNNING), COMPLETED;
                                  run_id=a.run_id, result="stale") == false
            persisted = get_task_info(store_r, a.id)
            @test persisted.status == PENDING
            @test persisted.result === nothing
            @test persisted.run_id == b.run_id

            @test try_transition!(store_r, b.id, (PENDING, RUNNING), COMPLETED;
                                  run_id=b.run_id, result="fresh") == true
            @test get_task_info(store_r, b.id).result == "fresh"
        end

        @testset "try_delete_task! removes only the run it names, in one statement (#323)" begin
            store_d = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_d = WorkerRuntime(store_d)

            a = TaskInfo("warm-cache")
            a.status = COMPLETED
            replace_task!(store_d, a.id, a)
            empty!(store_d.model._filters_seen)

            # Another run's id, or a status outside `from`: nothing is deleted.
            @test try_delete_task!(store_d, a.id, (COMPLETED, FAILED, CANCELLED);
                                   run_id=Nitro.Workers.uuid4()) == false
            @test try_delete_task!(store_d, a.id, (PENDING, RUNNING); run_id=a.run_id) == false
            @test get_task_info(store_d, a.id) !== nothing
            @test try_delete_task!(store_d, "absent", (COMPLETED,); run_id=nothing) == false

            # The run that is there, in a status in `from`: deleted, exactly once.
            @test try_delete_task!(store_d, a.id, (COMPLETED, FAILED, CANCELLED); run_id=a.run_id) == true
            @test get_task_info(store_d, a.id) === nothing
            @test try_delete_task!(store_d, a.id, (COMPLETED,); run_id=a.run_id) == false

            # The fence rode the delete's own filter, as `try_transition!`'s does. That filter is a
            # fence only because PormG >= 0.7 writes it on the target row, which PostgreSQL
            # re-checks under a row lock (PormG#765); 0.6 put it in a subquery that was not (#379).
            fenced = filter(f -> haskey(f, "run_id"), store_d.model._filters_seen)
            @test length(fenced) == 4
            @test all(f -> haskey(f, "status__@in") && haskey(f, "id"), fenced)

            # And `release_task!` drives it end to end on this backend.
            b = TaskInfo("warm-cache-2")
            b.status = FAILED
            replace_task!(store_d, b.id, b)
            @test release_task!(b.id, System(); runtime=rt_store_d) ==
                  Dict{Symbol, Any}(:status => "Task released")
            @test get_task_info(store_d, b.id) === nothing
        end

        @testset "a guarded delete spares its neighbours, and an empty `from` sends nothing (#379)" begin
            m = MockTaskModel()
            store_f = RealPormGWorkerStore(model=m)
            a = TaskInfo("fence-a"); a.status = COMPLETED; replace_task!(store_f, a.id, a)
            b = TaskInfo("fence-b"); b.status = COMPLETED; replace_task!(store_f, b.id, b)

            @test try_delete_task!(store_f, a.id, (COMPLETED,); run_id=a.run_id) == true
            @test get_task_info(store_f, a.id) === nothing
            @test get_task_info(store_f, b.id) !== nothing

            # An empty `from` matches no status, so nothing is deleted -- and nothing is sent:
            # `status__@in => []` is not a query PormG gives a meaning to.
            n_seen = length(m._filters_seen)
            @test try_delete_task!(store_f, b.id, (); run_id=nothing) == false
            @test length(m._filters_seen) == n_seen
            @test get_task_info(store_f, b.id) !== nothing
        end

        @testset "cleanup_tasks! re-checks eligibility as it deletes, in bounded pages (#379, #398)" begin
            m = MockTaskModel()
            mdb = getfield(m, :mdb)
            store_p = RealPormGWorkerStore(model=m)
            old = now(UTC) - Day(30)
            stale_row(id, run_id) = Dict{String,Any}(
                "id" => id, "run_id" => run_id, "status" => "COMPLETED",
                "progress" => 100.0, "result" => "", "error" => "",
                "created_at" => old, "started_at" => old, "completed_at" => old,
                "watchers" => "[]", "queue_name" => "default")

            # Another process re-runs `rerun` between the sweep's read and its delete. The re-run
            # is PENDING with no `completed_at`; the delete re-applies the read's eligibility to the
            # row it writes, so it no longer matches.
            m._table["rerun"] = stale_row("rerun", "run-old")
            m._table["gone"] = stale_row("gone", "run-gone")
            mdb.before_delete[] = () -> begin
                row = m._table["rerun"]
                row["run_id"] = "run-new"; row["status"] = "PENDING"; row["completed_at"] = nothing
            end
            @test cleanup_tasks!(store_p, 7) == 1
            @test haskey(m._table, "rerun") && m._table["rerun"]["run_id"] == "run-new"
            @test !haskey(m._table, "gone")

            # A re-run that already FINISHED in that window is terminal again, so a delete that
            # re-checked only the status would take it. Its `completed_at` is newer than the sweep's
            # cutoff, and that is what spares it: the fence is eligibility, not the run.
            empty!(m._table)
            m._table["refinished"] = stale_row("refinished", "run-old")
            mdb.before_delete[] = () -> begin
                row = m._table["refinished"]
                row["run_id"] = "run-new"; row["completed_at"] = now(UTC)
            end
            @test cleanup_tasks!(store_p, 7) == 0
            @test haskey(m._table, "refinished") && m._table["refinished"]["run_id"] == "run-new"

            # A large sweep is paged, not one statement per row nor one unbounded statement.
            empty!(m._table)
            n = 2 * PormGExt._CLEANUP_PAGE + 3
            for i in 1:n
                m._table["old-$i"] = stale_row("old-$i", "run-$i")
            end
            empty!(m._filters_seen)
            @test cleanup_tasks!(store_p, 7) == n
            @test isempty(m._table)
            deletes = filter(f -> haskey(f, "id__@in"), m._filters_seen)
            @test length(deletes) == 3
            @test sum(f -> length(f["id__@in"]), deletes) == n
            # Each page's delete carries the read's whole eligibility, not only the ids it read.
            @test all(f -> haskey(f, "completed_at__@lte") && f["completed_at__@isnull"] == false &&
                           Set(f["status__@in"]) == Set(string.((COMPLETED, FAILED, CANCELLED))),
                      deletes)
            # ...and READ a page at a time, past a keyset cursor: the first sweep after #379 met
            # the whole backlog the Tuple bug left behind.
            @test count(f -> haskey(f, "id__@gt"), m._filters_seen) == 2

            # A page that fails costs the rest of the sweep, not the count of what already went.
            for i in 1:n
                m._table["old-$i"] = stale_row("old-$i", "run-$i")
            end
            mdb.before_delete[] = () -> (mdb.before_delete[] = () -> error("connection reset"))
            @test cleanup_tasks!(store_p, 7) == PormGExt._CLEANUP_PAGE

            # A Ctrl-C leaves BARE, so the retention scheduler's `e isa InterruptException` sees
            # it. The sweep's catch-all used to swallow it.
            mdb.before_delete[] = () -> throw(InterruptException())
            @test_throws InterruptException cleanup_tasks!(store_p, 7)
        end

        @testset "the mock refuses a Tuple for `__@in`, as PormG does (#379)" begin
            # The meta-test for the guard in `_filtered_rows_locked`: without it, the cleanup
            # assertions above could pass against the Tuple that made every real sweep throw.
            m = MockTaskModel()
            @test_throws "accepts only a Vector" m.objects.db("db").filter(
                "status__@in" => ("COMPLETED",)).list()
            @test m.objects.db("db").filter("status__@in" => ["COMPLETED"]).list() == []
        end

        @testset "a real model's guarded delete keeps delete()'s refusals (#379, #398)" begin
            # `try_delete_task!` goes through PormG's `delete()`, which refuses a read-only
            # connection and a model outside the open transaction's connection before any SQL runs.
            # #379's hand-written DELETE had to re-apply both; this pins that they still hold.
            key = "nitro-test-task-fence"
            haskey(PormG.config, key) &&
                error("test-only PormG connection key is already registered: $key")
            for writable in (false, true)
                pool = FakeTaskPool(String[])
                PormG.config[key] = fake_task_settings(pool, key; change_data = writable)
                try
                    model = getproperty(PormGExt, :task_model)(key)
                    store_real = RealPormGWorkerStore(model=model, db_key=key)
                    if writable
                        PormG.with_tx_context(FakeTaskPool(String[]), nothing) do
                            @test_throws PormG.TransactionError try_delete_task!(
                                store_real, "x", (COMPLETED,); run_id=nothing)
                        end
                    else
                        @test_throws PormG.WritesDisabledError try_delete_task!(
                            store_real, "x", (COMPLETED,); run_id=nothing)
                    end
                    @test isempty(pool.sql)
                finally
                    delete!(PormG.config, key)
                end
            end
        end

        @testset "the guarded deletes render every predicate on the target row (#379, #398)" begin
            # What keeps #379 closed is PormG writing a delete's filters on the row it deletes
            # (PormG#765), so PostgreSQL re-checks them after a lock wait. The race needs a real
            # database; the SHAPE does not. This renders the filters `try_delete_task!` and a
            # `cleanup_tasks!` page build, on both dialects: a PormG that went back to
            # `WHERE "id" IN (SELECT …)` -- a regressed pin, or a widened `[compat]` -- fails here,
            # where the mocks above would stay green. PormG 0.6 renders exactly that subquery.
            key = "nitro-test-task-shape"
            haskey(PormG.config, key) &&
                error("test-only PormG connection key is already registered: $key")
            PormG.config[key] = PormG.Configuration.Settings(
                connections = ShapeSQLite(), change_data = true, db_def_folder = key)
            try
                model = getproperty(PormGExt, :task_model)(key)
                cutoff = DateTime(2026, 1, 1)
                shapes = (
                    ("try_delete_task!", ["id", "run_id", "status"],
                     ["guard-id-value", "guard-run-value", "COMPLETED"],
                     () -> model.objects.filter("id" => "guard-id-value", "run_id" => "guard-run-value",
                                                "status__@in" => ["COMPLETED"])),
                    ("cleanup_tasks! page", ["id", "completed_at", "status"],
                     ["page-id-a", "page-id-b", "COMPLETED", "FAILED", "CANCELLED"],
                     () -> model.objects.filter("id__@in" => ["page-id-a", "page-id-b"],
                                                "completed_at__@lte" => cutoff,
                                                "completed_at__@isnull" => false,
                                                "status__@in" => ["COMPLETED", "FAILED", "CANCELLED"])),
                )
                for conn in (ShapeSQLite(), ShapePostgres()), (name, cols, inputs, build) in shapes
                    @testset "$(nameof(typeof(conn))): $name" begin
                        d = build().delete(; show_query = :dict, connection = conn)
                        sql = d[:sql_text]
                        # The target row itself, not a self-subquery over it.
                        @test startswith(sql, "DELETE FROM \"nitro_task\" AS \"Tb\" WHERE ")
                        @test !occursin("SELECT", sql)
                        @test all(c -> occursin("\"Tb\".\"$c\"", sql), cols)
                        # Bound, never spliced -- checked against what went IN, not only against
                        # what came out as a parameter: a value PormG spliced would be missing from
                        # the parameter list, where a check over that list alone never looks.
                        values = String[string(v) for p in d[:parameters]
                                        for v in (p isa AbstractVector ? p : (p,))]
                        @test all(v -> v in values && !occursin(v, sql), inputs)
                        # And the PostgreSQL leg really rendered PostgreSQL.
                        conn isa ShapePostgres && @test occursin("\$1", sql)
                    end
                end
            finally
                delete!(PormG.config, key)
            end
        end

        @testset "replace_task! writes a record deleted between its read and its write (#379)" begin
            m = InterloperModel()
            store_v = RealPormGWorkerStore(model=m)
            finished = TaskInfo("alice::rerun"); finished.status = COMPLETED
            replace_task!(store_v, finished.id, finished)

            # Another process releases the finished record just after our read. The UPDATE then
            # matched 0 rows and used to be ignored: no record, and a re-run that never ran.
            m.hooks[:before_replace_update] = table -> delete!(table, "alice::rerun")
            fresh = TaskInfo("alice::rerun"); push!(fresh.watchers, "alice")
            replace_task!(store_v, fresh.id, fresh)

            @test !haskey(m.hooks, :before_replace_update)   # the window was actually hit
            stored = get_task_info(store_v, fresh.id)
            @test stored !== nothing
            @test stored.run_id == fresh.run_id
            @test stored.status == PENDING
            @test stored.watchers == ["alice"]
        end

        @testset "replace_task! updates the row a concurrent creator inserted first (#379)" begin
            m = InterloperModel()
            store_c = RealPormGWorkerStore(model=m)
            rival = TaskInfo("alice::dup"); push!(rival.watchers, "rival")
            integrity() = PormG.IntegrityError("sqlite",
                                               ErrorException("UNIQUE constraint failed: nitro_task.id"))

            # Absent at our read; another process's insert wins, and ours hits the primary key.
            m.hooks[:on_create] = table -> begin
                table[rival.id] = Dict{String, Any}(PormGExt._to_db_record(rival))
                throw(integrity())
            end
            ours = TaskInfo("alice::dup"); push!(ours.watchers, "alice")
            replace_task!(store_c, ours.id, ours)
            @test !haskey(m.hooks, :on_create)
            stored = get_task_info(store_c, ours.id)
            @test stored.run_id == ours.run_id                # last writer wins, as for an UPDATE
            @test stored.watchers == ["alice"]

            # An integrity failure with no row behind it is a real constraint problem, not a
            # lost race -- it propagates instead of being retried into a generic error.
            m.hooks[:on_create] = _ -> throw(integrity())
            other = TaskInfo("alice::broken")
            @test_throws PormG.IntegrityError replace_task!(store_c, other.id, other)
            @test get_task_info(store_c, other.id) === nothing
        end

        @testset "set_task! does not resurrect a record deleted under it (#379)" begin
            # The deliberate asymmetry with `replace_task!` above: a STATE save that finds its row
            # gone is a released or pruned run, and recreating the row would undo the release.
            m = InterloperModel()
            store_r = RealPormGWorkerStore(model=m)
            run = TaskInfo("alice::released"); run.status = RUNNING
            replace_task!(store_r, run.id, run)

            m.hooks[:after_first] = table -> delete!(table, "alice::released")
            run.status = COMPLETED
            set_task!(store_r, run.id, run)
            @test !haskey(m.hooks, :after_first)
            @test get_task_info(store_r, run.id) === nothing
        end

        @testset "a re-run whose record vanishes mid-replace still runs (#379)" begin
            # The request-path half of the fix: `submit_task` re-running a finished key used to
            # return normally while `_claim_run!` found no record and dropped the run silently.
            m = InterloperModel()
            store_e = RealPormGWorkerStore(model=m)
            rt_e = WorkerRuntime(store_e)
            owner = Owner("alice")
            try
                id = submit_task("rerun-e2e", () -> "first", owner; runtime=rt_e)
                @test _settled(() -> get_task_status(id, owner; runtime=rt_e)[:status] == "COMPLETED")

                m.hooks[:before_replace_update] = table -> delete!(table, id)
                @test submit_task("rerun-e2e", () -> "second", owner; runtime=rt_e) == id
                @test !haskey(m.hooks, :before_replace_update)
                @test _settled(() -> begin
                    s = get_task_status(id, owner; runtime=rt_e)
                    get(s, :status, nothing) == "COMPLETED" && get(s, :result, nothing) == "second"
                end)
            finally
                reset_runtime!(rt_e)
            end
        end

        @testset "replace_task! publishes a new run id; set_task! leaves it alone (#108)" begin
            store_s = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_s = WorkerRuntime(store_s)

            original = TaskInfo("alice::split")
            replace_task!(store_s, original.id, original)

            stale = TaskInfo("alice::split")
            stale.status = RUNNING
            set_task!(store_s, stale.id, stale)

            stored = get_task_info(store_s, "alice::split")
            @test stored.run_id == original.run_id
            @test stored.status == RUNNING

            replace_task!(store_s, stale.id, stale)
            @test get_task_info(store_s, "alice::split").run_id == stale.run_id
        end

        @testset "cancel_task mirrors the claim onto the live record (#127 follow-up)" begin
            # The discriminating test for this, and it only discriminates HERE. The in-memory
            # store's CAS mutates the very object its registry holds, so an in-memory version
            # of this passes whether or not the mirror exists. `PormGWorkerStore` writes the
            # ROW while `get_task_info` prefers the live `active_task_infos` object -- so once
            # `cancel_task` stopped deregistering that object (#127), a cancelled task kept
            # reporting RUNNING here until its callback returned.
            store_m = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_m = WorkerRuntime(store_m)

            live = TaskInfo("alice::job")
            push!(live.watchers, "alice")
            live.status = RUNNING
            replace_task!(store_m, live.id, live)
            Nitro.Workers.register_active_task_info!(rt_store_m, live.id, live)

            @test cancel_task("alice::job", Owner("alice"); runtime=rt_store_m)[:status] ==
                  "Task cancelled"

            # The live object -- still registered, because the callback has not returned.
            @test get_active_task_info(rt_store_m, "alice::job") === live
            @test live.status == CANCELLED
            @test cancel_requested(live)

            # ...so every read path agrees with the row instead of contradicting it.
            @test get_task_info(store_m, "alice::job").status == CANCELLED
            @test get_task_info(store_m, "alice::job").status == CANCELLED
            @test get_task_status("alice::job", Owner("alice"); runtime=rt_store_m)[:status] ==
                  "CANCELLED"

            # And the consequence that made it more than cosmetic: a stale RUNNING record
            # made `_register_or_watch!` treat a re-submit as a join, silently never re-running.
            @test haskey(cancel_task("alice::job", Owner("alice"); runtime=rt_store_m), :error)
        end

        @testset "a completing task cannot overwrite a cancellation from elsewhere (#88)" begin
            store_x = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_x = WorkerRuntime(store_x)

            live = TaskInfo("alice::job")
            push!(live.watchers, "alice")
            live.status = RUNNING
            replace_task!(store_x, live.id, live)
            # This process is running the task, so `get_task_info` serves THIS object.
            Nitro.Workers.register_active_task_info!(rt_store_x, live.id, live)

            # Another process cancels: it writes the row and never touches our live object.
            @test try_transition!(store_x, "alice::job", (PENDING, RUNNING), CANCELLED;
                                  run_id=live.run_id, error="Cancelled") == true

            # Our callback now returns normally. The old guard read `get_task_info`, which
            # handed back our own live object still saying RUNNING, so the cancellation was
            # invisible and the completion overwrote it: the canceller was told "cancelled"
            # while the row said COMPLETED and served the result.
            Nitro.Workers._complete_task!(rt_store_x, live, "the-result")

            persisted = get_task_info(store_x, "alice::job")
            @test persisted.status == CANCELLED
            @test persisted.result != "the-result"
        end

        @testset "a failing task cannot overwrite a cancellation from elsewhere (#88)" begin
            store_f = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_f = WorkerRuntime(store_f)

            live = TaskInfo("alice::flaky")
            push!(live.watchers, "alice")
            live.status = RUNNING
            replace_task!(store_f, live.id, live)
            Nitro.Workers.register_active_task_info!(rt_store_f, live.id, live)

            try_transition!(store_f, "alice::flaky", (PENDING, RUNNING), CANCELLED;
                            run_id=live.run_id, error="Cancelled")
            # `_fail_task!` had no cancellation guard at all, not even the ineffective one.
            Nitro.Workers._fail_task!(rt_store_f, live, "boom")

            persisted = get_task_info(store_f, "alice::flaky")
            @test persisted.status == CANCELLED
            @test persisted.error == "Cancelled"
        end

        @testset "zombie recovery cannot clobber a result claimed elsewhere (#88)" begin
            store_z = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_z = WorkerRuntime(store_z)

            t = TaskInfo("alice::job")
            push!(t.watchers, "alice")
            t.status = RUNNING
            replace_task!(store_z, t.id, t)

            # `get_active_task` is process-local, so this node sees another node's
            # genuinely-running task as a zombie. Meanwhile that node finishes it.
            @test try_transition!(store_z, "alice::job", (PENDING, RUNNING), COMPLETED;
                                  run_id=t.run_id,
                                  result="real-result", progress=100.0) == true

            # The sweep now claims rather than saves a stale decision, so it writes
            # nothing: it used to overwrite both the status AND the result column.
            @test recover_zombie_tasks!(; runtime=rt_store_z) == 0
            persisted = get_task_info(store_z, "alice::job")
            @test persisted.status == COMPLETED
            @test persisted.result == "real-result"
        end

        @testset "zombie recovery reads a projection, so a malformed blob cannot blind it (#236)" begin
            m = MockTaskModel()
            store_b = RealPormGWorkerStore(model=m)
            rt_b = WorkerRuntime(store_b)

            for id in ("alice::good", "alice::bad")
                t = TaskInfo(id)
                push!(t.watchers, "alice")
                t.status = RUNNING
                replace_task!(store_b, id, t)
            end
            bad_run = get_task_info(store_b, "alice::bad").run_id
            # Corrupt both blobs the full deserializer parses, behind the store's back -- the
            # way an app-side write or a hand edit would leave them. Direct table access is safe
            # here: nothing is in flight.
            m._table["alice::bad"]["result"] = "{not json"
            m._table["alice::bad"]["watchers"] = "also not json"

            # The listing parses every row. It used to swallow the one that failed into an EMPTY
            # result, so a sweep built on it saw no candidates at all -- the good zombie stranded
            # alongside the bad one. It now drops only that row (#267), and the sweep below still
            # does not depend on it: a skipped row is a zombie the listing cannot see.
            listed = @test_logs (:warn, r"does not decode") match_mode=:any get_all_tasks(store_b, System(); status=RUNNING)
            @test [t.id for t in listed] == ["alice::good"]

            refs = list_running_task_refs(store_b)
            @test refs isa Vector{RunningTaskRef}
            @test sort([r.id for r in refs]) == ["alice::bad", "alice::good"]
            @test only(filter(r -> r.id == "alice::bad", refs)).run_id == bad_run

            @test recover_zombie_tasks!(; runtime=rt_b) == 2
            @test m._table["alice::good"]["status"] == "FAILED"
            @test m._table["alice::bad"]["status"] == "FAILED"
        end

        @testset "a RUNNING row whose run_id does not parse is skipped, not guessed at (#236)" begin
            m = MockTaskModel()
            store_u = RealPormGWorkerStore(model=m)
            t = TaskInfo("alice::unfenceable")
            t.status = RUNNING
            replace_task!(store_u, t.id, t)
            m._table[t.id]["run_id"] = "not-a-uuid"

            refs = @test_logs (:warn, r"run_id does not parse") list_running_task_refs(store_u)
            @test isempty(refs)

            # An unreadable start time is not a reason to skip -- the row can still be fenced --
            # and certainly not a reason to fail the scan, which would stop the sweep there on
            # every boot. It reads as unstamped.
            t2 = TaskInfo("alice::garbled-start")
            t2.status = RUNNING
            replace_task!(store_u, t2.id, t2)
            m._table[t2.id]["started_at"] = "not a timestamp"
            refs = @test_logs (:warn, r"run_id does not parse") (:warn, r"started_at does not parse") match_mode=:any list_running_task_refs(store_u)
            @test only(refs).id == t2.id
            @test only(refs).started_at === nothing
        end

        @testset "a failed recovery read is logged and costs the sweep, not the boot (#236)" begin
            flaky = FlakyReadModel()
            store_f = RealPormGWorkerStore(model=flaky)
            rt_f = WorkerRuntime(store_f)
            t = TaskInfo("alice::stranded")
            t.status = RUNNING
            replace_task!(store_f, t.id, t)

            flaky.fail_next[] = 1
            # The listing used to swallow this into "no candidates", indistinguishable from a
            # clean sweep. It now surfaces as an @error, and startup still carries on.
            recovered = @test_logs (:warn, r"failed to list running tasks") (:error, r"zombie recovery could not read") match_mode=:any recover_zombie_tasks!(; runtime=rt_f)
            @test recovered == 0
            @test flaky._table[t.id]["status"] == "RUNNING"

            # The failure was transient, so the next sweep recovers it.
            @test recover_zombie_tasks!(; runtime=rt_f) == 1
        end

        @testset "a transient read failure is retried; inside a transaction it is not (#791)" begin
            flaky = FlakyReadModel()
            store_r = RealPormGWorkerStore(model = flaky)
            t = TaskInfo("alice::blip")
            replace_task!(store_r, t.id, t)
            quietly(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())

            # One dropped connection, then the read succeeds: the row is found, not lost to a blip.
            # Unpatched, the `OperationalError` was rethrown out of the read.
            flaky.reads[] = 0; flaky.blips[] = 1
            got = quietly(() -> get_task_info(store_r, t.id))
            @test got isa TaskInfo && got.id == t.id
            @test flaky.reads[] == 2

            # Every attempt fails: the last error is logged and rethrown, as any failed read is.
            retries = getproperty(PormGExt, :_READ_RETRY_ATTEMPTS)
            flaky.reads[] = 0; flaky.blips[] = 1 + retries
            @test_throws PormG.OperationalError quietly(() -> get_task_info(store_r, t.id))
            @test flaky.reads[] == 1 + retries

            # Not PormG's transient class: read once, never retried.
            flaky.reads[] = 0; flaky.fail_next[] = 1
            @test_throws "simulated transient database read failure" quietly(() -> get_task_info(store_r, t.id))
            @test flaky.reads[] == 1

            # Inside an application's open transaction (#209): once, unretried, and the error
            # propagates as itself, not as PormG's `TransactionError`, so the application's block
            # rolls back and it retries the block.
            flaky.reads[] = 0; flaky.blips[] = 1
            PormG.with_tx_context(FakeTaskPool(String[]), nothing) do
                @test_throws PormG.OperationalError quietly(() -> get_task_info(store_r, t.id))
            end
            @test flaky.reads[] == 1
            flaky.blips[] = 0

            # The authorization read before it retries the same way: a blip there must not fail a
            # status poll that the full read would have survived.
            flaky.reads[] = 0; flaky.blips[] = 1
            @test quietly(() -> getproperty(PormGExt, :_may_read_durable)(store_r, Owner("bob"), t.id)) == false
            @test flaky.reads[] == 2
        end

        # Walk a paged listing to the end, the way the public docstring tells an app to.
        function _walk_pages(fetch::Function, limit::Int)
            ids, pages, after = String[], Vector{String}[], nothing
            while true
                page = [t.id for t in fetch(after, limit)]
                push!(pages, page)
                append!(ids, page)
                (isempty(page) || length(page) < limit) && return ids, pages
                after = last(page)
            end
        end

        @testset "a paged Owner listing is the complete union, in id order (#237)" begin
            m = MockTaskModel()
            store_o = RealPormGWorkerStore(model=m)
            # Interleaved by id so that owned-only, watched-only and both-legs rows alternate:
            # '-' < ':' < '~' in codepoint order. A per-leg LIMIT merged in Julia is the shape
            # #237 warned about, and it drops rows exactly when the two legs interleave like this.
            rows = [
                ("a-global",  String["alice"]),          # watched only (a :global key)
                ("alice::1",  String["alice"]),          # both legs
                ("alice::2",  String[]),                 # owned only (grant list lost)
                ("alice~w",   String["carol", "alice"]), # watched only
                # FETCHED but not authorized: its one watcher serializes to `["x\",\"alice"]`,
                # which contains `"alice"`, so the SQL superset matches and the gate drops it.
                # A page it lands on must be topped up from past the cursor, not returned short --
                # a short page reads as the end, and would hide everything after it.
                ("b-decoy",   String["x\",\"alice"]),
                ("bob::1",    String["bob"]),            # neither: must never appear
                ("c-global",  String["alice"]),          # watched only
            ]
            for (id, watchers) in rows
                t = TaskInfo(id)
                append!(t.watchers, watchers)
                replace_task!(store_o, id, t)
            end
            expected = ["a-global", "alice::1", "alice::2", "alice~w", "c-global"]

            unpaged = [t.id for t in get_all_tasks(store_o, Owner("alice"))]
            @test sort(unpaged) == expected

            for limit in (1, 2, 3, 10)
                ids, pages = _walk_pages((after, n) -> get_all_tasks(store_o, Owner("alice"); after, limit=n), limit)
                @test ids == expected
                @test all(p -> length(p) <= limit, pages)
            end

            # ONE query per page, carrying the union as a Qor and the cursor as `id > after`, not
            # the unpaged path's two legs.
            empty!(m._filters_seen)
            get_all_tasks(store_o, Owner("alice"); after="alice::1", limit=2)
            @test length(m._filters_seen) == 1
            @test haskey(only(m._filters_seen), MOCK_OR_KEY)
            @test only(m._filters_seen)["id__@gt"] == "alice::1"
        end

        @testset "a paged System listing round-trips with its filters (#237)" begin
            store_s = RealPormGWorkerStore(model=MockTaskModel())
            for i in 1:7
                t = TaskInfo("sys::$i")
                t.status = isodd(i) ? RUNNING : PENDING
                replace_task!(store_s, t.id, t)
            end
            ids, _ = _walk_pages((after, n) -> get_all_tasks(store_s, System(); status=RUNNING, after, limit=n), 2)
            @test ids == ["sys::1", "sys::3", "sys::5", "sys::7"]
            @test_throws ArgumentError get_all_tasks(store_s, System(); limit=0)
        end

        @testset "a page the recovery scan skips a row from is topped up, not cut short (#237)" begin
            m = MockTaskModel()
            store_k = RealPormGWorkerStore(model=m)
            for i in 1:4
                t = TaskInfo("k::$i")
                t.status = RUNNING
                replace_task!(store_k, t.id, t)
            end
            m._table["k::2"]["run_id"] = "not-a-uuid"

            # A short page means "nothing left", so the skipped row has to be made up from past
            # the cursor. Otherwise the sweep would stop at k::3 and strand k::4.
            page = @test_logs (:warn, r"run_id does not parse") list_running_task_refs(store_k; limit=2)
            @test [r.id for r in page] == ["k::1", "k::3"]
            rest = list_running_task_refs(store_k; after="k::3", limit=2)
            @test [r.id for r in rest] == ["k::4"]
        end

        # Everything `f` logged, rendered by a real logger. `SimpleLogger` prints an `exception=`
        # kwarg with `show`, which includes the exception's message string. A leak assertion has
        # to read the RENDERED text, because what reaches the operator's log is the defect, not
        # what the record holds.
        function _rendered_logs(f::Function)
            io = IOBuffer()
            value = Base.CoreLogging.with_logger(f, Base.CoreLogging.SimpleLogger(io, Base.CoreLogging.Debug))
            return String(take!(io)), value
        end

        @testset "a caller who may not see a task is refused before its record decodes (#565)" begin
            m = MockTaskModel()
            store_v = RealPormGWorkerStore(model=m)
            rt_v = WorkerRuntime(store_v)
            t = TaskInfo("alice::report")
            t.status = COMPLETED
            t.result = Dict("n" => 1)
            push!(t.watchers, "alice", "bob")
            replace_task!(store_v, t.id, t)
            # A `result` no full read can decode: whoever reaches `_from_db_record` throws on it,
            # and a caller refused from the watcher projection never does.
            m._table["alice::report"]["result"] = "{\"token\": sk_SECRET_565}"

            _, (stranger, missing_id, cancel) = _rendered_logs() do
                (get_task_status("alice::report", Owner("mallory"); runtime=rt_v),
                 get_task_status("alice::absent", Owner("mallory"); runtime=rt_v),
                 cancel_task("alice::report", Owner("mallory"); runtime=rt_v))
            end
            # A foreign id now answers exactly as a missing one, as #323 requires; it used to throw.
            @test is_not_found(stranger)
            @test is_not_found(missing_id)
            @test is_not_found(cancel)
            @test m._table["alice::report"]["status"] == "COMPLETED"

            # The owner and the grantee still read the whole record, so for them it still throws.
            for who in ("alice", "bob")
                thrown = nothing
                _rendered_logs() do
                    try
                        get_task_status("alice::report", Owner(who); runtime=rt_v)
                    catch e
                        thrown = e
                    end
                end
                @test thrown isa ErrorException && occursin("does not decode", thrown.msg)
            end

            # Decodable again: the grantee is served after the projection, and so is `System()`.
            m._table["alice::report"]["result"] = "{\"n\":2}"
            @test get_task_status("alice::report", Owner("bob"); runtime=rt_v)[:result]["n"] == 2
            @test get_task_status("alice::report", System(); runtime=rt_v)[:result]["n"] == 2
            # So is a result stored before request JSON had to be valid UTF-8 (#1165).
            m._table["alice::report"]["result"] = "{\"n\":2,\"name\":\"\\ud800\"}"
            @test get_task_status("alice::report", Owner("bob"); runtime=rt_v)[:result]["name"] == "\ud800"
            m._table["alice::report"]["result"] = "{\"n\":2}"

            # The projection decides on the watcher column alone, and one that cannot be read authorizes
            # nobody: not a stranger, and not the grantee it used to name. Both get a missing task's answer.
            m._table["alice::report"]["watchers"] = "not json"
            for who in ("mallory", "bob")
                logged, answer = _rendered_logs(() -> get_task_status("alice::report", Owner(who); runtime=rt_v))
                @test answer == missing_id
                @test occursin("do not decode", logged) && !occursin("not json", logged)
            end
        end

        @testset "one undecodable row is skipped, not the whole listing (#267)" begin
            m = MockTaskModel()
            store_d = RealPormGWorkerStore(model=m)
            for id in ("alice::1", "alice::2", "alice::3", "alice::4")
                t = TaskInfo(id)
                push!(t.watchers, "alice")
                replace_task!(store_d, id, t)
            end
            # A JSON parse error quotes a window of text from just before the failure position, so
            # the secret IS the unparseable token: the window then carries all of it. Placed a few
            # bytes further on, only a fragment is quoted and the assertion below passes against
            # the leaking code -- that is how this test was first written.
            m._table["alice::2"]["result"] = "{\"token\": sk_SECRET_267}"
            # A bad watcher blob on a row alice owns. Ownership alone would authorize her, so
            # this pins the skip, not the gate.
            m._table["alice::4"]["watchers"] = "not json"
            # A row the gate genuinely cannot decide: bob owns it, and its truncated watcher blob
            # still CONTAINS `"alice"`, so alice's SQL superset fetches it. With no parseable
            # watcher list it must be dropped before the gate, never waved through it.
            t_bob = TaskInfo("bob::grant")
            push!(t_bob.watchers, "bob")
            replace_task!(store_d, t_bob.id, t_bob)
            m._table["bob::grant"]["watchers"] = "[\"bob\", \"alice\""

            for authority in (System(), Owner("alice"))
                logs, listed = _rendered_logs(() -> get_all_tasks(store_d, authority))
                @test sort([t.id for t in listed]) == ["alice::1", "alice::3"]
                @test occursin("does not decode", logs)
                @test occursin("alice::2", logs)
                @test !occursin("SECRET", logs)
            end

            # A paged walk crosses the bad rows rather than stopping at them: a skipped row is
            # made up from past the cursor, so no page comes back short before the end.
            for limit in (1, 2, 10)
                logs, (ids, _) = _rendered_logs(() -> _walk_pages((after, n) -> get_all_tasks(store_d, System(); after, limit=n), limit))
                @test ids == ["alice::1", "alice::3"]
                @test !occursin("SECRET", logs)
            end

            # A single-row read has nothing to skip to, so it still throws, and its warning is
            # held to the same rule. So is the exception itself: `get_task_info` rethrows, and a
            # request handler's error logger (`src/utilities/misc.jl`) prints the message in full.
            # The value-free error must also not carry JSON.jl's original as its cause on the
            # exception stack, which an uncaught task failure prints.
            thrown, stack_depth = nothing, 0
            logs, _ = _rendered_logs() do
                try
                    get_task_info(store_d, "alice::2")
                catch e
                    thrown, stack_depth = e, length(Base.current_exceptions())
                end
            end
            @test thrown isa ErrorException
            @test occursin("alice::2", thrown.msg) && occursin("`result`", thrown.msg)
            @test !occursin("SECRET", sprint(showerror, thrown))
            @test stack_depth == 1
            @test occursin("alice::2", logs)
            @test !occursin("SECRET", logs)

            # Same for the watcher blob, which is parsed and then shaped.
            _, thrown_w = _rendered_logs(() -> try get_task_info(store_d, "alice::4") catch e; e end)
            @test thrown_w isa ErrorException && occursin("`watchers`", thrown_w.msg)
        end

        @testset "a stored result is depth-bounded both ways (#344)" begin
            nested(k) = (v = Any[]; for _ in 2:k; v = Any[v]; end; v)   # `k` levels of arrays
            m = MockTaskModel()
            store_j = RealPormGWorkerStore(model=m)

            t = TaskInfo("alice::deep")
            replace_task!(store_j, t.id, t)
            # The completing write refuses a result too deep to read back, before the row moves.
            @test_throws ArgumentError try_transition!(store_j, t.id, (PENDING, RUNNING), COMPLETED;
                                                       run_id=t.run_id, result=nested(513))
            @test get_task_info(store_j, t.id).status == PENDING
            @test isempty(m._table[t.id]["result"])
            # ...and so does a whole-record write carrying one.
            t.result = nested(513)
            @test_throws ArgumentError set_task!(store_j, t.id, t)
            @test isempty(m._table[t.id]["result"])

            # At the bound it is stored and read back intact.
            @test try_transition!(store_j, t.id, (PENDING, RUNNING), COMPLETED;
                                  run_id=t.run_id, result=nested(512)) == true
            back = get_task_info(store_j, t.id).result
            depth = 0
            while back isa AbstractVector && !isempty(back)
                depth += 1
                back = only(back)
            end
            @test depth + 1 == 512

            # A row stored deeper before the bound existed "does not decode", like any bad row:
            # a single read throws the value-free error, a listing skips it.
            m._table[t.id]["result"] = JSON.json(nested(513))
            thrown = try get_task_info(store_j, t.id) catch e; e end
            @test thrown isa ErrorException && occursin("does not decode", thrown.msg)
            logs, listed = _rendered_logs(() -> get_all_tasks(store_j, System()))
            @test isempty(listed)
            @test occursin("does not decode", logs)
        end

        @testset "the depth is decided before the result is serialized (#367)" begin
            # As the session store's twin testset: the serializer recurses once per level and
            # used to overflow before the #344 scan of its output ran. A tripwire 600 levels down
            # stands in for the overflow (#254, #301); the walk refuses at 513 and never reaches it.
            struct ResultTripwire end
            JSON.lower(::ResultTripwire) = throw(StackOverflowError())
            deep = foldl((v, _) -> Any[v], 2:600; init=Any[ResultTripwire()])
            @test_throws StackOverflowError JSON.json(deep)     # what the write used to raise

            m = MockTaskModel()
            store_t = RealPormGWorkerStore(model=m)
            t = TaskInfo("alice::tripwire")
            replace_task!(store_t, t.id, t)
            # The completing write, which `_finish_task!` makes...
            @test_throws ArgumentError try_transition!(store_t, t.id, (PENDING, RUNNING), COMPLETED;
                                                       run_id=t.run_id, result=deep)
            @test get_task_info(store_t, t.id).status == PENDING
            @test isempty(m._table[t.id]["result"])
            # ...and a whole-record write carrying the same result.
            t.result = deep
            @test_throws ArgumentError set_task!(store_t, t.id, t)
            @test isempty(m._table[t.id]["result"])
        end

        @testset "a result too deep to store fails the run once, and never re-runs it (#918)" begin
            # The completing write's own refusal, end to end: the callback returned, so a retry
            # would only run it again to fail the same way. Recorded FAILED once, naming the type,
            # after the write's own three attempts (#1015), which all fail the same way.
            nested(k) = (v = Any[]; for _ in 2:k; v = Any[v]; end; v)
            m = MockTaskModel()
            store_dp = RealPormGWorkerStore(model=m)
            rt_dp = WorkerRuntime(store_dp)
            owner = Owner("alice")
            ran = Threads.Atomic{Int}(0)
            try
                id = submit_task("deep-e2e", () -> (Threads.atomic_add!(ran, 1); nested(513)), owner;
                                 runtime=rt_dp, options=TaskOptions(retry_on_failure=true, max_retries=2))
                @test _settled(() -> m._table[id]["status"] in ("FAILED", "COMPLETED"); timeout=20)
                rec = get_task_info(store_dp, id)
                @test rec.status == FAILED
                @test rec.error == "The callback returned, but its outcome could not be stored (ArgumentError)"
                @test isempty(m._table[id]["result"])
                @test ran[] == 1
            finally
                reset_runtime!(rt_dp)
            end
        end

        @testset "a completing write retried after it committed loses the CAS, and COMPLETED stands (#1015)" begin
            # `_record_outcome!` retries a completing write that threw (#1015). When that write had
            # committed before it threw, the retry is the same run's write again: PormG's fenced
            # UPDATE matches no row and `try_transition!` answers `false`, as the in-memory store
            # does, so `_finish_task!` returns the stored record and nothing is logged as a failure.
            W = Nitro.Workers
            m = InterloperModel()
            s = RealPormGWorkerStore(model = m)
            done = TaskInfo("alice::committed-1015")
            replace_task!(s, done.id, done)
            rt = WorkerRuntime(s)
            attempts = Threads.Atomic{Int}(0)
            committed_then_threw = function (i, r)
                n = Threads.atomic_add!(attempts, 1) + 1
                out = W._complete_task!(rt, i, r)
                n == 1 && throw(ErrorException("the commit's reply was lost"))
                return out
            end
            logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
            try
                rec = Base.CoreLogging.with_logger(logger) do
                    W._record_outcome!(rt, done, "done", committed_then_threw,
                                       (i, e) -> W._record_unstored_outcome!(rt, i, e))
                end
                @test attempts[] == 2
                @test rec.status == COMPLETED
                @test m._table[done.id]["status"] == "COMPLETED"
                # The lost CAS itself: `false`, no exception, nothing written.
                @test try_transition!(s, done.id, (PENDING, RUNNING), FAILED; run_id = done.run_id) === false
                @test m._table[done.id]["status"] == "COMPLETED"
                @test count(l -> occursin("completing write failed; retrying", string(l.message)), logger.logs) == 1
                @test !any(l -> l.level >= Base.CoreLogging.Error, logger.logs)
            finally
                reset_runtime!(rt)
            end
        end

        @testset "a Ctrl-C leaves every task-store call bare (#904)" begin
            # The task store's catches logged and rethrew PormG's wrapped interrupt (before PormG
            # 0.12, #1723), and one frame up a narrow catch missed it: zombie recovery's
            # `e isa InterruptException`, around `list_running_task_refs`, read it as a failed
            # tick. Each rethrows the Ctrl-C bare, and logs nothing.
            ctrl_c = InterruptException()
            store_i = RealPormGWorkerStore(model=ThrowingTaskModel(ctrl_c))
            t = TaskInfo("alice::ctrl-c")
            calls = (
                () -> get_task_info(store_i, t.id),
                () -> Nitro.Workers._may_read_durable(store_i, Owner("bob"), t.id),
                () -> set_task!(store_i, t.id, t),
                () -> delete_task!(store_i, t.id),
                () -> get_all_tasks(store_i, System()),
                () -> get_all_tasks(store_i, Owner("alice"); limit = 10),
                () -> list_running_task_refs(store_i),
                () -> cleanup_tasks!(store_i, 7),
            )
            logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
            Base.CoreLogging.with_logger(logger) do
                for call in calls
                    @test_throws InterruptException call()
                end
            end
            # A Ctrl-C is not a store failure: none of them logs "failed to …" on the way out.
            @test isempty(logger.logs)
        end

        @testset "a Ctrl-C leaves the store methods with no catch of their own bare too (#917)" begin
            # #904 fixed every CATCH in the ext; the methods with none handed PormG's wrapped
            # interrupt up as it came, and several callers in src/Workers match only a bare
            # `InterruptException`. Each method below opens the same policy catch.
            ctrl_c = InterruptException()
            throwing() = RealPormGWorkerStore(model=ThrowingTaskModel(ctrl_c))
            store_i = throwing()
            t = TaskInfo("alice::ctrl-c-917"; queue_name = "heavy", external = true)
            now917 = DateTime(2026, 1, 1)
            policies = Dict("heavy" => LeasePolicy(:requeue))
            row = Dict{String, Any}("id" => t.id, "run_id" => string(t.run_id))
            direct = (
                () -> try_transition!(store_i, t.id, (PENDING,), RUNNING; run_id = t.run_id),
                () -> try_delete_task!(store_i, t.id, (PENDING,); run_id = t.run_id),
                () -> claim_next!(store_i, "heavy", "c1"; lease_seconds = 60),
                () -> PormGExt._fail_undecodable_head!(store_i, row, now917, ErrorException),
                () -> renew_leases!(store_i, "c1", [LeaseRenewal((t.id, t.run_id, 0.0))]; lease_seconds = 60),
                () -> release_claim!(store_i, t.id, t.run_id; policy = LeasePolicy(:requeue)),
                () -> count_external_runs(store_i, [PENDING]),
                () -> requeue_expired!(store_i, now917; policies),
                () -> PormGExt.PormGSessionStore(model = ThrowingTaskModel(ctrl_c), max_sessions = 10),
            )
            logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
            Base.CoreLogging.with_logger(logger) do
                for call in direct
                    @test_throws InterruptException call()
                end
            end
            # Nothing logs the interrupt as a store failure. The one record is
            # `_fail_undecodable_head!`'s own warning, which it writes before its statement runs.
            @test [r.message for r in logger.logs] ==
                  ["PormGWorkerStore: failing an external task whose stored record does not decode, so its queue can move"]

            # The two whose statement follows a read that succeeds: the watcher CAS, and the
            # claim's fenced write.
            m = InterloperModel()
            s = RealPormGWorkerStore(model = m)
            replace_task!(s, t.id, t)
            m.hooks[:before_set_watchers] = _ -> throw(ctrl_c)
            @test_throws InterruptException add_watcher!(s, t.id, "bob")
            m.hooks[:before_claim_update] = _ -> throw(ctrl_c)
            @test_throws InterruptException claim_next!(s, "heavy", "c1"; lease_seconds = 60, now = now917)

            # One per path in #917's table: where the wrapped interrupt was handed, and that the
            # bare `InterruptException` reaches that caller.
            W = Nitro.Workers
            # The completion write: `_complete_task!` -> `try_transition!`, whose caller
            # `_record_outcome!` records an unrecoverable exception FAILED, by its type. The
            # wrapper took the other arm, and the record named `StatementError`.
            rt = WorkerRuntime(throwing())
            @test_throws InterruptException W._complete_task!(rt, t, "done")
            reset_runtime!(rt)
            m1 = InterloperModel()
            s1 = RealPormGWorkerStore(model = m1)
            done = TaskInfo("alice::complete-917")
            replace_task!(s1, done.id, done)
            rt1 = WorkerRuntime(s1)
            m1.hooks[:before_status_COMPLETED] = _ -> throw(ctrl_c)
            try
                Base.CoreLogging.with_logger(Test.TestLogger()) do
                    W._record_outcome!(rt1, done, "done", (i, r) -> W._complete_task!(rt1, i, r),
                                       (i, e) -> W._record_unstored_outcome!(rt1, i, e))
                end
                @test m1._table[done.id]["status"] == "FAILED"
                @test occursin("(InterruptException)", m1._table[done.id]["error"])
            finally
                reset_runtime!(rt1)
            end

            # The queued start CAS in `_execute_queued_task`, after its claiming read succeeded.
            m2 = InterloperModel()
            s2 = RealPormGWorkerStore(model = m2)
            queued = TaskInfo("alice::queued-917"; queue_name = "reports")
            replace_task!(s2, queued.id, queued)
            rt2 = WorkerRuntime(s2)
            ran = Threads.Atomic{Bool}(false)
            m2.hooks[:before_status_RUNNING] = _ -> throw(ctrl_c)
            try
                item = W.QueueItem(queued.id, queued.run_id, () -> (ran[] = true; "done"), TaskOptions())
                @test_throws InterruptException W._execute_queued_task(rt2, item)
                @test ran[] == false
            finally
                reset_runtime!(rt2)
            end

            # The periodic zombie sweep's fenced write: `_recover_zombie_tasks!` rethrows only a
            # bare interrupt, and used to log the wrapper as a failed sweep and keep ticking.
            m3 = InterloperModel()
            s3 = RealPormGWorkerStore(model = m3)
            zombie = TaskInfo("alice::zombie-917")
            zombie.status = RUNNING
            zombie.started_at = now917
            replace_task!(s3, zombie.id, zombie)
            rt3 = WorkerRuntime(s3)
            m3.hooks[:before_status_FAILED] = _ -> throw(ctrl_c)
            try
                @test_throws InterruptException W._recover_zombie_tasks!(rt3, nothing, 10; periodic = true)
            finally
                reset_runtime!(rt3)
            end

            # The requeue tick: `_requeue_expired_tick!` -> `requeue_expired!`, under the
            # retention tick's `e isa InterruptException` catch.
            rt4 = WorkerRuntime(throwing())
            rt4.external_queues["heavy"] = W.External(on_lease_expiry = :requeue)
            try
                @test_throws InterruptException W._requeue_expired_tick!(rt4)
                # `_warn_stranded_external` -> `count_external_runs`, whose caller logged the
                # wrapper as a failed count and went on with the start.
                logs = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
                Base.CoreLogging.with_logger(logs) do
                    @test_throws InterruptException W._warn_stranded_external(rt4, ["heavy" => 1])
                end
                @test isempty(logs.logs)
            finally
                reset_runtime!(rt4)
            end

            # `cancel_task` -> `try_transition!` on the request path, where the wrapper became a
            # logged 500 at the error boundary.
            m5 = InterloperModel()
            s5 = RealPormGWorkerStore(model = m5)
            owner = Owner("u-917")
            id5 = scoped_task_key("job", owner)
            replace_task!(s5, id5, TaskInfo(id5))
            m5.hooks[:before_cancel_update] = _ -> throw(ctrl_c)
            rt5 = WorkerRuntime(s5)
            try
                @test_throws InterruptException cancel_task(id5, owner; runtime = rt5)
            finally
                reset_runtime!(rt5)
            end
        end

        @testset "an unrecoverable error while decoding propagates (#254, #344)" begin
            parse_stored = getproperty(PormGExt, :_parse_stored_json)
            for exc in (InterruptException(), StackOverflowError(), OutOfMemoryError())
                # From the shaping step and from the parse itself: not relabelled "does not decode".
                @test_throws typeof(exc) parse_stored(_ -> throw(exc), "{}", "result", "alice::x")
                @test_throws typeof(exc) parse_stored(identity, ExplodingText(exc), "result", "alice::x")

                # And through a listing, which used to skip the row and so swallow it again.
                m = MockTaskModel()
                store_u = RealPormGWorkerStore(model=m)
                t = TaskInfo("alice::boom")
                replace_task!(store_u, t.id, t)
                m._table[t.id]["result"] = ExplodingText(exc)
                Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                    @test_throws typeof(exc) get_all_tasks(store_u, System())
                    @test_throws typeof(exc) get_task_info(store_u, t.id)
                end
            end
            # An ordinary failure is still the value-free decode error.
            thrown = try parse_stored(_ -> error("shape"), "{}", "result", "alice::x") catch e; e end
            @test thrown isa ErrorException && occursin("does not decode", thrown.msg)
        end

        @testset "an unpaged listing rethrows a failed read instead of reporting none (#267)" begin
            flaky = FlakyReadModel()
            store_f = RealPormGWorkerStore(model=flaky)
            t = TaskInfo("alice::kept")
            push!(t.watchers, "alice")
            replace_task!(store_f, t.id, t)

            # An empty listing means "no tasks". A read that failed must not say that.
            for authority in (System(), Owner("alice"))
                flaky.fail_next[] = 1
                logs, _ = _rendered_logs() do
                    @test_throws "simulated transient database read failure" get_all_tasks(store_f, authority)
                end
                @test occursin("failed to list tasks", logs)
                # The failure was transient, so the next listing is whole.
                @test [x.id for x in get_all_tasks(store_f, authority)] == ["alice::kept"]
            end
        end

        @testset "schema drift still fails a listing loudly, not row by row (#267)" begin
            m = MockTaskModel()
            store_old = RealPormGWorkerStore(model=m)
            t = TaskInfo("alice::old")
            push!(t.watchers, "alice")
            replace_task!(store_old, t.id, t)
            # A table missing the column is table-wide. Skipping every row over it would
            # rebuild the empty listing #267 removed, one warning per row.
            delete!(m._table["alice::old"], "run_id")
            _rendered_logs() do
                @test_throws r"predates #108" get_all_tasks(store_old, System())
                @test_throws r"predates #108" get_all_tasks(store_old, System(); limit=10)
            end
        end

        @testset "recovery walks the backlog in batches and spares a live run (#237)" begin
            m = MockTaskModel()
            store_r = RealPormGWorkerStore(model=m)
            rt_r = WorkerRuntime(store_r)
            for i in 1:5
                t = TaskInfo("z::$i")
                t.status = RUNNING
                replace_task!(store_r, t.id, t)
            end
            live = @async sleep(0.05)
            Nitro.Workers.register_active_task!(rt_r, "z::3", live)
            try
                empty!(m._filters_seen)
                @test recover_zombie_tasks!(; runtime=rt_r, batch_size=2) == 4
                @test m._table["z::3"]["status"] == "RUNNING"
                @test all(m._table["z::$i"]["status"] == "FAILED" for i in (1, 2, 4, 5))
                # Paged: the scan ran more than once, and every read after the first carried a cursor.
                scans = filter(f -> Base.get(f, "status", nothing) == "RUNNING", m._filters_seen)
                @test length(scans) == 3
                @test !haskey(first(scans), "id__@gt")
                @test all(haskey(f, "id__@gt") for f in scans[2:end])
            finally
                wait(live)
                reset_runtime!(rt_r)
            end
        end

        @testset "zombie_min_age adjudicates only claims old enough to be dead (#239)" begin
            for (label, backend) in (("in-memory", InMemoryWorkerStore()),
                                     ("pormg", RealPormGWorkerStore(model=MockTaskModel())))
                @testset "$label" begin
                    now_utc = Dates.now(Dates.UTC)
                    for (id, started) in (("age::old", now_utc - Hour(3)),
                                          ("age::young", now_utc - Minute(1)),
                                          ("age::unstamped", nothing))
                        t = TaskInfo(id)
                        t.status = RUNNING
                        t.started_at = started
                        replace_task!(backend, id, t)
                    end
                    status_of(id) = get_task_info(backend, id).status

                    # Through `start!`, so the keyword is plumbed and not merely accepted. Only
                    # the old claim, and the one nothing shows is recent, are adjudicated: a node
                    # booting beside a peer's hour-long run no longer declares it dead.
                    app = Nitro.Core.App()
                    rt = start!(app; store=backend, zombie_min_age=Hour(1), cleanup_enabled=false)
                    try
                        @test status_of("age::old") == FAILED
                        @test status_of("age::unstamped") == FAILED
                        @test status_of("age::young") == RUNNING

                        # The default bounds nothing, exactly as before #239.
                        @test recover_zombie_tasks!(; runtime=rt) == 1
                        @test status_of("age::young") == FAILED
                    finally
                        reset_runtime!(rt)
                    end
                end
            end

            # A claim's age is only as honest as the timestamp it is read from. PostgreSQL hands
            # back a `ZonedDateTime` in the SESSION's zone, and the parser used to copy its
            # wall-clock fields and drop the offset -- so under `PGTZ=America/Sao_Paulo` every
            # `started_at` read three hours OLDER than it was, and a peer's minute-old claim cleared
            # a two-hour bound. Exactly the false positive `zombie_min_age` exists to prevent.
            brt = FixedTimeZone("BRT", -3 * 3600)
            parse_db = getproperty(PormGExt, :_parse_db_datetime)
            @test parse_db(ZonedDateTime(DateTime(2026, 1, 1, 13, 0, 0), brt; from_utc=true)) ==
                  DateTime(2026, 1, 1, 13, 0, 0)

            m = MockTaskModel()
            store_tz = RealPormGWorkerStore(model=m)
            t = TaskInfo("tz::young")
            t.status = RUNNING
            replace_task!(store_tz, t.id, t)
            just_now = Dates.now(Dates.UTC) - Minute(1)
            m._table[t.id]["started_at"] = ZonedDateTime(just_now, brt; from_utc=true)
            rt_tz = WorkerRuntime(store_tz)
            @test recover_zombie_tasks!(; runtime=rt_tz, zombie_min_age=Hour(2)) == 0
            @test m._table[t.id]["status"] == "RUNNING"

            @test_throws ArgumentError recover_zombie_tasks!(; runtime=WorkerRuntime(InMemoryWorkerStore()),
                                                              zombie_min_age=Hour(-1))
            # Refused where the middleware is built, not later from the startup hook.
            @test_throws ArgumentError Nitro.Workers.startup(Nitro.Core.App(); zombie_min_age=Minute(-5))
        end

        @testset "the retention tick recovers a claim the boot sweep deferred (#266)" begin
            for (label, backend) in (("in-memory", InMemoryWorkerStore()),
                                     ("pormg", RealPormGWorkerStore(model=MockTaskModel())))
                @testset "$label" begin
                    # Claimed just now: a crash followed by a quick restart.
                    t = TaskInfo("tick::young")
                    t.status = RUNNING
                    t.started_at = Dates.now(Dates.UTC)
                    replace_task!(backend, t.id, t)
                    status_of(id) = get_task_info(backend, id).status

                    app = Nitro.Core.App()
                    # 3s, so the RUNNING precondition survives a first compile of `start!`.
                    rt = start!(app; store=backend, zombie_min_age=Second(3),
                                cleanup_interval_hours=0.00005)
                    try
                        # The boot sweep defers it; before #266 nothing came back for it.
                        @test status_of("tick::young") == RUNNING
                        @test timedwait(() -> status_of("tick::young") == FAILED, 10.0) == :ok
                    finally
                        reset_runtime!(rt)
                    end
                end
            end
        end

        @testset "a cross-process grantee still sees live progress (#96)" begin
            store_p = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_p = WorkerRuntime(store_p)

            live = TaskInfo("alice::upload")
            push!(live.watchers, "alice")
            live.status = RUNNING
            replace_task!(store_p, live.id, live)
            Nitro.Workers.register_active_task_info!(rt_store_p, live.id, live)

            add_watcher!(store_p, "alice::upload", "backend-service")
            empty!(live.watchers)
            push!(live.watchers, "alice")        # force the live copy stale again
            update_progress!(live, 73)           # ...and let it run on

            # The grantee is authorized by the durable row, but must be *served* the live
            # record — otherwise the backend driving the progress bar, which is the whole
            # motivating case, reads a bar frozen at whatever was last flushed.
            granted = get_task_status("alice::upload", Owner("backend-service"); runtime=rt_store_p)
            @test granted[:progress] == 73.0
            @test granted[:progress] == get_task_status("alice::upload", Owner("alice"); runtime=rt_store_p)[:progress]
        end

        @testset "a failed task keeps the progress it reached (#88)" begin
            store_pr = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_pr = WorkerRuntime(store_pr)

            t = TaskInfo("alice::flaky")
            push!(t.watchers, "alice")
            t.status = RUNNING
            replace_task!(store_pr, t.id, t)
            Nitro.Workers.register_active_task_info!(rt_store_pr, t.id, t)
            update_progress!(t, 47)

            Nitro.Workers._fail_task!(rt_store_pr, t, "boom")

            # A serializing store writes only the columns it is given, so omitting
            # progress would reset "got to 47% then died" to zero here while the
            # in-memory store kept it.
            @test get_task_info(store_pr, "alice::flaky").progress == 47.0
        end

        @testset "a grant made elsewhere is honoured despite a stale live record (#96)" begin
            store_s = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_s = WorkerRuntime(store_s)

            live = TaskInfo("alice::upload")
            push!(live.watchers, "alice")
            live.status = RUNNING
            replace_task!(store_s, live.id, live)
            Nitro.Workers.register_active_task_info!(rt_store_s, live.id, live)

            # Another process grants access. It writes the row; our live object, which
            # `get_task_info` serves, knows nothing about it. This is #96's own motivating
            # deployment: submitted on one node, polled from another.
            @test add_watcher!(store_s, "alice::upload", "backend-service") == true
            empty!(live.watchers)
            push!(live.watchers, "alice")          # force the live copy stale

            # Listing reads the row and admits the grantee...
            @test only(get_all_tasks(store_s, Owner("backend-service"))).id == "alice::upload"
            # ...and so must the point reads, or the grant works or not by which node answered.
            @test get_task_status("alice::upload", Owner("backend-service"); runtime=rt_store_s)[:id] == "alice::upload"
            # A genuine stranger is still refused after the durable re-check.
            @test is_not_found(get_task_status("alice::upload", Owner("stranger"); runtime=rt_store_s))
        end

        @testset "watchers= grants persist through the store (#96)" begin
            store_grant = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_grant = WorkerRuntime(store_grant)

            task_id = submit_task("import-42", () -> "imported", Owner("browser-client");
                                  watchers=[Owner("backend-service")], runtime=rt_store_grant)
            @test timedwait(() -> get_task_status(task_id, Owner("browser-client"); runtime=rt_store_grant)[:status] == "COMPLETED", 5.0) == :ok

            # The grant has to survive serialization and round-trip back out of the store.
            # (This is a #96 test, not a #88 regression test: within one process the saved
            # object already carries both watchers, so it would pass against the unpatched
            # `set_task!` too. The non-vacuous #88 cases are above and in workers_tests.jl.)
            @test get_task_status(task_id, Owner("backend-service"); runtime=rt_store_grant)[:result] == "imported"
            @test only(get_all_tasks(store_grant, Owner("backend-service"))).id == task_id
            @test is_not_found(get_task_status(task_id, Owner("stranger"); runtime=rt_store_grant))
        end

        @testset "add_watcher! reaches a running task's live info" begin
            store_live = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_live = WorkerRuntime(store_live)

            running = TaskInfo("alice::live")
            push!(running.watchers, "alice")
            running.status = RUNNING
            replace_task!(store_live, running.id, running)
            # get_task_info serves this object for an active task, so a grant written
            # only to the row would stay invisible until the task terminated.
            Nitro.Workers.register_active_task_info!(rt_store_live, running.id, running)

            @test add_watcher!(store_live, "alice::live", "bob") == true
            @test "bob" in get_task_info(store_live, "alice::live").watchers
            @test get_task_status("alice::live", Owner("bob"); runtime=rt_store_live)[:id] == "alice::live"
        end

        @testset "the narrowed query still returns owned AND granted tasks" begin
            # `_authority_rows` narrows with two SQL filters — an id prefix for owned
            # tasks and a watchers substring for granted ones. Both are supersets on
            # purpose: the Julia predicate afterwards can discard an extra row, but it
            # cannot recover one the query dropped. So the risk being covered here is
            # a row going MISSING, not an extra one slipping through.
            store_narrow = RealPormGWorkerStore(model=MockTaskModel())

            # Owned: reachable only by the id prefix (its watcher entry is wiped).
            owned = TaskInfo("alice::mine")
            set_task!(store_narrow, owned.id, owned)

            # Granted: a :global id, so there is no prefix to match — reachable only
            # through the watchers filter.
            granted = TaskInfo("shared-global")
            push!(granted.watchers, "alice")
            set_task!(store_narrow, granted.id, granted)

            # Someone else's, matching neither filter.
            other = TaskInfo("bob::theirs")
            push!(other.watchers, "bob")
            set_task!(store_narrow, other.id, other)

            ids = Set(t.id for t in get_all_tasks(store_narrow, Owner("alice")))
            @test ids == Set(["alice::mine", "shared-global"])

            # A prefix that is not delimiter-terminated must not match: "ali" is not
            # an owner of "alice::mine", and `owner_of` would never say it was.
            @test isempty(get_all_tasks(store_narrow, Owner("ali")))

            # The watchers filter matches the JSON-quoted id, so a longer name that
            # merely starts with the same characters cannot collide.
            bobby = TaskInfo("global-bobby")
            push!(bobby.watchers, "bobby")
            set_task!(store_narrow, bobby.id, bobby)
            @test isempty(get_all_tasks(store_narrow, Owner("bob")) |>
                          ts -> filter(t -> t.id == "global-bobby", ts))

            @test length(get_all_tasks(store_narrow, System())) == 4
        end

        @testset "get_all_tasks filters by queue_name in the DB query" begin
            # Regression: get_queue_status used to fetch ALL pending tasks and filter
            # in Julia, causing an O(total_pending) scan. Now the queue_name is pushed
            # to the query so only the relevant rows are returned.
            store4 = RealPormGWorkerStore(model=MockTaskModel())

            for i in 1:3
                t = TaskInfo("reports-$(i)"; queue_name="reports")
                t.status = PENDING
                set_task!(store4, t.id, t)
            end
            for i in 1:2
                t = TaskInfo("invoices-$(i)"; queue_name="invoices")
                t.status = PENDING
                set_task!(store4, t.id, t)
            end

            reports = get_all_tasks(store4, System(); status=PENDING, queue_name="reports")
            @test length(reports) == 3
            @test all(t.queue_name == "reports" for t in reports)

            invoices = get_all_tasks(store4, System(); status=PENDING, queue_name="invoices")
            @test length(invoices) == 2
            @test all(t.queue_name == "invoices" for t in invoices)

            @test length(get_all_tasks(store4, System(); status=PENDING)) == 5
        end

        @testset "get_all_tasks overlays live progress for active tasks" begin
            # A RUNNING task only flushes to the DB at start and on completion, so its
            # stored progress is stale. get_all_tasks must overlay the in-memory info
            # so the list endpoint reports the same live progress as get_task_status.
            store5 = RealPormGWorkerStore(model=MockTaskModel())
            rt_store5 = WorkerRuntime(store5)

            info = TaskInfo("task-live"; queue_name="reports")
            info.status = RUNNING
            update_progress!(info, 0.0)
            set_task!(store5, info.id, info)  # DB row stuck at 0.0

            # The live object of THE SAME RUN, as a real run registers it: the object it read
            # from the store, so its `run_id` is the row's (`_claim_run!` checks exactly that).
            # This fixture used to mint an independent `TaskInfo`, i.e. a different run, which the
            # overlay then happily applied -- the #323 defect of serving one run's live state as
            # another's. Since the overlay is run-fenced, the fixture has to say which run it is.
            live = TaskInfo("task-live"; queue_name="reports")
            live.run_id = info.run_id
            live.status = RUNNING
            update_progress!(live, 73.0)
            Nitro.Workers.register_active_task_info!(rt_store5, live.id, live)

            listed = only(get_all_tasks(rt_store5, System(); status=RUNNING))
            @test listed.progress == 73.0

            # ...and a live object of ANOTHER run under the same id overlays nothing (#323).
            other = TaskInfo("task-live"; queue_name="reports")
            other.status = CANCELLED
            update_progress!(other, 99.0)
            Nitro.Workers.register_active_task_info!(rt_store5, other.id, other)
            stale = only(get_all_tasks(rt_store5, System(); status=RUNNING))
            @test stale.progress == 0.0
            @test stale.status == RUNNING
            Nitro.Workers.register_active_task_info!(rt_store5, live.id, live)

            # The overlay is the RUNTIME's, so the raw store listing still reports the row --
            # which is what makes run-start and zombie recovery able to read durable state.
            @test only(get_all_tasks(store5, System(); status=RUNNING)).progress == 0.0

            # After the task terminates the cache entry is gone and the DB value wins.
            Nitro.Workers.deregister_active_task_info!(rt_store5, live.id)
            @test only(get_all_tasks(rt_store5, System(); status=RUNNING)).progress == 0.0
        end

        @testset "_from_db_record raises on unknown status string" begin
            # Regression: previously an unrecognised status string would silently leave
            # task.status at its constructor default (PENDING), masking schema drift.
            ext = Base.get_extension(Nitro, :NitroPormGExt)
            from_db = getproperty(ext, :_from_db_record)

            good_row = Dict{String,Any}(
                "id" => "t1", "run_id" => string(UUIDs.uuid4()),
                "status" => "COMPLETED", "progress" => 100.0,
                "result" => "", "error" => "", "created_at" => Dates.now(Dates.UTC),
                "started_at" => nothing, "completed_at" => nothing,
                "watchers" => "[]", "queue_name" => "",
            )
            @test from_db(good_row).status == COMPLETED

            bad_row = merge(good_row, Dict{String,Any}("id" => "t2", "status" => "RETRYING"))
            @test_throws ErrorException from_db(bad_row)
        end

        @testset "_from_db_record reads run_id back, and refuses a pre-#108 row" begin
            ext = Base.get_extension(Nitro, :NitroPormGExt)
            from_db = getproperty(ext, :_from_db_record)

            run_id = UUIDs.uuid4()
            row = Dict{String,Any}(
                "id" => "t1", "run_id" => string(run_id),
                "status" => "RUNNING", "progress" => 0.0,
                "result" => "", "error" => "", "created_at" => Dates.now(Dates.UTC),
                "started_at" => nothing, "completed_at" => nothing,
                "watchers" => "[]", "queue_name" => "",
            )

            # The load-bearing assertion. `TaskInfo(id)` mints a fresh run_id in its
            # constructor, so a deserializer that forgot to overwrite it would pass every
            # other test in this file while making it impossible for any worker to finish
            # its own task -- every fence would compare against an id nothing holds (#108).
            @test from_db(row).run_id == run_id

            # A table that predates the column fails loudly and names the fix, rather than
            # silently keeping the invented run_id.
            legacy = delete!(copy(row), "run_id")
            @test_throws ErrorException from_db(legacy)
        end

        @testset "watch authorizer round-trips through the store (#19)" begin
            store6 = RealPormGWorkerStore(model=MockTaskModel())

            # Absent by default; the denial that follows from that is exercised
            # end-to-end in the testset below, not here.
            @test get_watch_authorizer(store6) === nothing

            hook = (task_key, watchers, user_id) -> user_id in watchers
            @test set_watch_authorizer!(store6, hook) === hook
            @test get_watch_authorizer(store6) === hook

            # Independent of the queue authorizer slot.
            queue_hook = (queue_name, user_id) -> true
            set_queue_authorizer!(store6, queue_hook)
            @test get_watch_authorizer(store6) === hook
            @test get_queue_authorizer(store6) === queue_hook

            @test set_watch_authorizer!(store6, nothing) === nothing
            @test get_watch_authorizer(store6) === nothing
        end

        @testset "the cross-user gate holds end-to-end on PormGWorkerStore (#19)" begin
            # The accessor test above only proves the hook slot round-trips. This runs
            # the real submit path against the persistent store, which is where the
            # gate actually has to hold.
            store_e2e = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_e2e = WorkerRuntime(store_e2e)
            release = Base.Event()
            attacker_calls = Ref(0)

            try
                owner_id = submit_task("shared-export", () -> begin
                    wait(release)
                    return "victim-secret"
                end, Owner("victim"); scope=:global, runtime=rt_store_e2e)
                @test owner_id == "shared-export"

                @test_throws AuthorizationError submit_task("shared-export", () -> begin
                    attacker_calls[] += 1
                    return "attacker-data"
                end, Owner("attacker"); scope=:global, runtime=rt_store_e2e)

                notify(release)
                ok = _settled(() -> get_task_status(owner_id, Owner("victim"); runtime=rt_store_e2e)[:status] == "COMPLETED")
                @test ok

                # Everything below is about the TERMINAL record, so it is all downstream of the
                # poll above. This is the exact cascade CI reported on #226.
                if ok
                    # Terminal state: replacing the row would destroy the owner's result.
                    @test_throws AuthorizationError submit_task("shared-export", () -> begin
                        attacker_calls[] += 1
                        return "attacker-data"
                    end, Owner("attacker"); scope=:global, runtime=rt_store_e2e)

                    persisted = get_task_status(owner_id, Owner("victim"); runtime=rt_store_e2e)
                    @test persisted[:result] == "victim-secret"
                    @test persisted[:watcher_count] == 1
                    @test attacker_calls[] == 0
                end

                # user scope keeps the two users on separate rows entirely
                a = submit_task("report", () -> "a", Owner("user-a"); runtime=rt_store_e2e)
                b = submit_task("report", () -> "b", Owner("user-b"); runtime=rt_store_e2e)
                @test a == "user-a::report"
                @test b == "user-b::report"
                @test is_not_found(get_task_status(a, Owner("user-b"); runtime=rt_store_e2e))
            finally
                notify(release)
                reset_runtime!(rt_store_e2e)
            end
        end

        @testset "stored error text is bounded and redactable in the TEXT column (#140)" begin
            # The persistent store is the whole reason #140 matters: `error` is a TEXT column that
            # outlives the process, so this asserts against the raw stored row rather than the
            # `get_task_status` view.
            sentinel = "tok-91fe3c"
            store_err = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_err = WorkerRuntime(store_err)
            owner = Owner("user-err")

            try
                @test get_error_redactor(store_err) === nothing

                long_tail = repeat("x", MAX_STORED_ERROR_CHARS * 2)
                capped_id = submit_task("capped", () -> throw(ArgumentError(long_tail)), owner; runtime=rt_store_err)
                capped_ok = _settled(() -> get_task_status(capped_id, owner; runtime=rt_store_err)[:status] == "FAILED")
                @test capped_ok

                # The row exists either way -- `_register_or_watch!` writes it synchronously
                # inside `submit_task` -- so a timeout here does not raise, it just leaves
                # `error` empty and fails all three assertions below for one reason (#226).
                if capped_ok
                    column = store_err.model._table[capped_id]["error"]
                    @test length(column) <= MAX_STORED_ERROR_CHARS + 64
                    @test isvalid(column)
                    @test occursin("truncated", column)
                end

                set_error_redactor!(store_err, (exc, rendered) -> string(nameof(typeof(exc))))
                redacted_id = submit_task("redacted", () -> throw(ArgumentError("bad token: $(sentinel)")), owner; runtime=rt_store_err)
                redacted_ok = _settled(() -> get_task_status(redacted_id, owner; runtime=rt_store_err)[:status] == "FAILED")
                @test redacted_ok

                # POSITIVE first: the sentinel really is in the raw rendering, so the negative
                # assertion below is not passing for the wrong reason. This one is about
                # `format_error` alone, so it is NOT downstream of the poll and stays outside
                # the guard -- a timeout must not silently take the positive control with it.
                @test occursin(sentinel, format_error(ArgumentError("bad token: $(sentinel)")))
                # NEGATIVE: and it never reaches the column.
                if redacted_ok
                    @test store_err.model._table[redacted_id]["error"] == "ArgumentError"
                    @test !occursin(sentinel, store_err.model._table[redacted_id]["error"])
                end
            finally
                reset_runtime!(rt_store_err)
            end
        end

        @testset "a queued item whose request timed out while buffered: CANCELLED at dequeue (#906, #910)" begin
            # The dequeue check's CANCELLED is `_finish_task!`'s run-fenced CAS from PENDING, which
            # on this store is an UPDATE of the row. Read the ROW back, not a cached object: the
            # stored reason text, no start stamp, and a callback that never ran.
            m = MockTaskModel()
            store_dq = RealPormGWorkerStore(model=m)
            rt_dq = WorkerRuntime(store_dq; queues = ["dq"])
            owner = Owner("user-dq")
            gate = Base.Event()
            entered = Threads.Atomic{Bool}(false)
            ran = Threads.Atomic{Int}(0)
            try
                blocker = submit_queued_task("dq", "blocker", _ -> (entered[] = true; wait(gate); :done),
                                             owner; runtime=rt_dq)
                @test timedwait(() -> entered[], 30.0) == :ok
                # A request whose handler deadline has passed: its first check settles `:timeout`.
                expired = Nitro.CancelToken(Nitro.Core.Constants.ShutdownSignal(), nothing,
                                            time_ns() - UInt64(1))
                id = submit_queued_task("dq", "timed-out", _ -> (Threads.atomic_add!(ran, 1); :ran),
                                        owner; runtime=rt_dq, parent=expired)
                notify(gate)
                @test timedwait(() -> get_task_status(id, owner; runtime=rt_dq)[:status] == "CANCELLED", 10.0) == :ok
                @test timedwait(() -> get_task_status(blocker, owner; runtime=rt_dq)[:status] == "COMPLETED", 10.0) == :ok
                row = m._table[id]
                @test row["status"] == "CANCELLED"
                @test row["error"] == "Cancelled by timeout"
                @test row["started_at"] === nothing
                @test ran[] == 0
            finally
                notify(gate)
                reset_runtime!(rt_dq)
            end
        end

        @testset "the runtime tears a persistent backend down (#29, #167)" begin
            store_td = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_td = WorkerRuntime(store_td; queues = ["td-queue"])
            owner = Owner("user-td")

            try
                # `shutdown!` used to have a no-op fallback on AbstractWorkerStore and this
                # backend never overrode it, so `uninstall!` left the cleanup scheduler issuing
                # DELETEs against nitro_task and the queue processors blocking on `take!` after
                # the app had stopped -- another set leaked on every bootstrap/teardown cycle.
                # #166 made the method required; #167 removed the ability to own the resources
                # at all, so there is no longer anything for this backend to implement.
                @test !hasmethod(shutdown!, Tuple{RealPormGWorkerStore})

                task_id = submit_queued_task("td-queue", "one", () -> "done", owner; runtime=rt_store_td)
                @test timedwait(() -> get_task_status(task_id, owner; runtime=rt_store_td)[:status] == "COMPLETED", 5.0) == :ok

                scheduler = start_cleanup_scheduler(; interval_hours=1, retain_days=7, runtime=rt_store_td)
                @test get_cleanup_scheduler(rt_store_td)[] === scheduler

                channel = get_worker_queues(rt_store_td)["td-queue"].channel
                @test isopen(channel)

                # Stand in for a run still in flight. A FINISHED run deregisters itself, so the
                # caches are empty by then -- registering directly is both deterministic and the
                # exact state a mid-flight shutdown finds. It parks rather than polling the
                # token, so it is the case the drain cannot win: the wait expires.
                #
                # It used to be `current_task()`, which no longer stands in for anything:
                # `_snapshot_runs` skips the caller's own run on purpose (#176), so registering
                # the test's own task would exercise the re-entrancy guard instead of the drain.
                #
                # The record is written RUNNING, not left at the constructor's PENDING. That is
                # what makes the zombie-sweep assertion below mean anything: the sweep only reads
                # rows whose stored status is RUNNING, so a PENDING stand-in would come back `0`
                # whether or not the handle survived, and prove nothing.
                in_flight_info = TaskInfo("in-flight")
                in_flight_info.status = RUNNING
                replace_task!(store_td, in_flight_info.id, in_flight_info)

                release_td = Base.Event()
                in_flight_handle = Threads.@spawn wait(release_td)
                Nitro.Workers.register_active_task!(rt_store_td, "in-flight", in_flight_handle)
                Nitro.Workers.register_active_task_info!(rt_store_td, "in-flight", in_flight_info)
                @test !isempty(rt_store_td.active_tasks)
                @test !isempty(rt_store_td.active_task_infos)
                @test get_task_info(store_td, "in-flight").status == RUNNING

                # Teardown DRAINS now (#176). This testset asserted `isempty(active_tasks)` back
                # when `shutdown!` released unconditionally; that assertion encoded the contract
                # #176 changed, so it moves with the contract rather than the fix bending around
                # it.
                drained = shutdown!(rt_store_td; drain_timeout=0.2)

                @test get_cleanup_scheduler(rt_store_td)[] === nothing
                @test istaskdone(scheduler.task)
                @test !isopen(channel)
                @test isempty(get_worker_queues(rt_store_td))

                # The run outlived the wait, so its handle STAYS -- on this backend exactly as in
                # memory. That is the whole of #176: `recover_zombie_tasks!` reads liveness from
                # this handle and nothing else, so dropping it is what used to make a genuinely
                # running task look dead and get marked FAILED on the next start. The sweep is
                # the assertion that matters, because it is the thing that used to do the damage.
                @test drained == false
                @test get_active_task(rt_store_td, "in-flight") === in_flight_handle
                @test recover_zombie_tasks!(; runtime=rt_store_td) == 0
                @test get_task_info(store_td, "in-flight").status == RUNNING

                # Release the stand-in. (A *real* run clears its own handle through
                # `_finish_task!`; this one has no run behind it, so asserting that here would
                # only be asserting the test's own cleanup. The in-memory suite covers it with a
                # genuine submission.)
                notify(release_td)
                wait(in_flight_handle)

                # `active_task_infos` must SURVIVE, which is the opposite of what "finish the
                # teardown" suggests: `cancel_task` resolves the live TaskInfo through
                # `get_active_task_info`, so clearing it would make a run that outlives a
                # teardown uncancellable. This used to be a rule each backend had to obey
                # separately -- and in-memory obeyed it only by accident, aliasing a registry
                # `shutdown!` happened not to empty. It is one line in one function now.
                @test haskey(rt_store_td.active_task_infos, "in-flight")
                @test get_active_task_info(rt_store_td, "in-flight") isa TaskInfo

                # The durable rows survive: they outlive the process by design, and that is the
                # whole reason to use this store rather than the in-memory one.
                @test haskey(store_td.model._table, task_id)

                # ...and `reset_runtime!` is no longer a complete no-op on a persistent store. It
                # runs the teardown while still declining to delete the durable rows, which would
                # be a destructive delete of live data rather than a reset.
                second = submit_queued_task("td-queue", "two", () -> "again", owner; runtime=rt_store_td)
                @test timedwait(() -> get_task_status(second, owner; runtime=rt_store_td)[:status] == "COMPLETED", 5.0) == :ok
                reset_runtime!(rt_store_td)
                @test isempty(get_worker_queues(rt_store_td))
                @test isempty(rt_store_td.active_tasks)
                @test haskey(store_td.model._table, second)
            finally
                reset_runtime!(rt_store_td)
            end
        end

        @testset "one transient read failure denies the key instead of granting it (#19)" begin
            # Regression: get_task_info used to log a failed read and return `nothing`,
            # which _register_or_watch! reads as "no such task" — so a single connection
            # blip skipped the cross-user gate and let the caller take over the row.
            flaky = FlakyReadModel()
            store_fail = RealPormGWorkerStore(model=flaky)
            rt_store_fail = WorkerRuntime(store_fail)

            victim = TaskInfo("shared-export")
            victim.status = COMPLETED
            victim.result = "victim-secret"
            victim.completed_at = Dates.now(Dates.UTC)
            push!(victim.watchers, "victim")
            set_task!(store_fail, "shared-export", victim)

            # A failed read must surface, not masquerade as an absent row.
            flaky.fail_next[] = 1
            @test_throws ErrorException get_task_info(store_fail, "shared-export")

            # Exactly one read fails: the one _register_or_watch! makes. set_task!'s
            # own probe then succeeds, which is what made this reachable.
            flaky.fail_next[] = 1
            @test_throws ErrorException submit_task(
                "shared-export", () -> "attacker-data", Owner("attacker"); scope=:global, runtime=rt_store_fail)

            # The victim's row survived intact and is still theirs.
            flaky.fail_next[] = 0
            persisted = get_task_status("shared-export", Owner("victim"); runtime=rt_store_fail)
            @test persisted[:result] == "victim-secret"
            @test persisted[:watcher_count] == 1
            @test is_not_found(get_task_status("shared-export", Owner("attacker"); runtime=rt_store_fail))
        end

        @testset "a failed read of one queued item does not kill the processor (#19)" begin
            # Regression on the rethrow above: _execute_queued_task reads task
            # metadata BEFORE registering the active-info cache entry, so that read
            # hits the DB. An escaping exception unwound the processor's `while true`
            # loop, leaving the queue undrained and every item behind it stranded.
            flaky = FlakyReadModel()
            store_q = RealPormGWorkerStore(model=flaky)
            rt_store_q = WorkerRuntime(store_q; queues = ["qfail"])
            gate = Base.Event()

            # One callback shared by all three submits, defined before the processor
            # is spawned. `_invoke_task_callback` gates on `applicable`, which is
            # world-age sensitive, so a closure first defined after the processor
            # task started is invisible to it — unrelated to what this test asserts.
            run_step = task_info -> begin
                endswith(task_info.id, "k1") && wait(gate)
                return "ran-" * task_info.id
            end

            try
                first_id = submit_queued_task("qfail", "k1", run_step, Owner("u"); runtime=rt_store_q)
                second_id = submit_queued_task("qfail", "k2", run_step, Owner("u"); runtime=rt_store_q)
                @test first_id == "u::k1"
                @test second_id == "u::k2"

                # Break only k2's read, then let k1 finish so the processor picks k2 up.
                fail_id!(flaky, second_id)
                notify(gate)

                @test timedwait(() -> get_task_status(first_id, Owner("u"); runtime=rt_store_q)[:status] == "COMPLETED", 5.0) == :ok

                # k2 is dropped, but the processor must still be alive and draining.
                queue = get_worker_queues(rt_store_q)["qfail"]
                @test length(queue.processors) == 1
                @test !istaskdone(only(queue.processors))

                unfail_id!(flaky, second_id)
                third_id = submit_queued_task("qfail", "k3", run_step, Owner("u"); runtime=rt_store_q)
                @test timedwait(() -> get_task_status(third_id, Owner("u"); runtime=rt_store_q)[:status] == "COMPLETED", 5.0) == :ok
                @test get_task_status(third_id, Owner("u"); runtime=rt_store_q)[:result] == "ran-u::k3"
            finally
                notify(gate)
                reset_runtime!(rt_store_q)
            end
        end

        @testset "user-scoped ids round-trip through the DB record (#19)" begin
            # Scoped ids embed the owner and contain the delimiter; both halves must
            # survive serialization unchanged. (The VARCHAR(100)->(255) widening is not
            # covered here: MockTaskModel is a bare Dict and enforces no column length.)
            store7 = RealPormGWorkerStore(model=MockTaskModel())

            scoped = scoped_task_key("export_report_42", Owner("user-a"))
            @test scoped == "user-a::export_report_42"

            info = TaskInfo(scoped; queue_name="reports")
            push!(info.watchers, "user-a")
            set_task!(store7, scoped, info)

            retrieved = get_task_info(store7, scoped)
            @test retrieved !== nothing
            @test retrieved.id == scoped
            @test retrieved.watchers == ["user-a"]

            # The other user's same-key task is a distinct row.
            other = scoped_task_key("export_report_42", Owner("user-b"))
            other_info = TaskInfo(other; queue_name="reports")
            push!(other_info.watchers, "user-b")
            set_task!(store7, other, other_info)

            @test length(get_all_tasks(store7, System())) == 2
            @test only(get_all_tasks(store7, Owner("user-a"))).id == scoped
            @test only(get_all_tasks(store7, Owner("user-b"))).id == other
        end

        @testset "a re-run does not inherit its predecessor's live TaskInfo (#167)" begin
            # A record can be terminal while its RUN is still executing, because
            # cancellation is cooperative (#127): `cancel_task` claims CANCELLED and the
            # callback keeps going until it returns. Re-running the key in that window used
            # to hand the NEW run the PREVIOUS run's `TaskInfo`, because this store's
            # `get_task_info` preferred the live cache and `replace_task!` never refreshed
            # it. The new run's `try_transition!` then failed its own #108 run fence and the
            # task sat PENDING forever with nothing left to drain it.
            store_rr = RealPormGWorkerStore(model=MockTaskModel())
            rt_store_rr = WorkerRuntime(store_rr)
            owner = Owner("user-rr")
            gate = Base.Event()

            try
                # Deliberately does NOT poll `cancel_requested`: we need the run to outlive
                # the terminal write on its own record.
                first_id = submit_task("rerun", _ -> (wait(gate); "first"), owner; runtime=rt_store_rr)
                @test timedwait(() -> get_task_status(first_id, owner; runtime=rt_store_rr)[:status] == "RUNNING", 5.0) == :ok

                cancel_task(first_id, owner; runtime=rt_store_rr)
                @test get_task_status(first_id, owner; runtime=rt_store_rr)[:status] == "CANCELLED"
                # The predecessor is still executing, so its live entry is still published.
                @test get_active_task_info(rt_store_rr, first_id) !== nothing

                second_id = submit_task("rerun", _ -> "second", owner; runtime=rt_store_rr)
                @test second_id == first_id   # same key, same scoped id, new run

                @test timedwait(() -> get_task_status(second_id, owner; runtime=rt_store_rr)[:status] == "COMPLETED", 5.0) == :ok
                @test get_task_status(second_id, owner; runtime=rt_store_rr)[:result] == "second"
            finally
                notify(gate)
                reset_runtime!(rt_store_rr)
            end
        end

        @testset "the run-handle caches behave identically on both backends (#167)" begin
            # #166 hit a real cancellation regression by treating `PormGWorkerStore`'s
            # `active_task_infos` and `InMemoryWorkerStore`'s registry-aliased
            # `get_active_task_info` as equivalent. They were not, and nothing asserted it --
            # the live-object tests existed for PormG only and had no in-memory twin. They are
            # one mechanism now, so this body runs unchanged over both.
            for (label, backend) in (("in-memory", InMemoryWorkerStore()),
                                     ("pormg", RealPormGWorkerStore(model=MockTaskModel())))
                rt = WorkerRuntime(backend)
                owner = Owner("user-parity")

                try
                    # -- register / get / deregister round-trip
                    handle = @async sleep(0.01)
                    info = TaskInfo("alice::parity")
                    Nitro.Workers.register_active_task!(rt, info.id, handle)
                    Nitro.Workers.register_active_task_info!(rt, info.id, info)
                    @test get_active_task(rt, info.id) === handle
                    @test get_active_task_info(rt, info.id) === info

                    # -- a reader sees the LIVE object, so fresh progress needs no round-trip
                    replace_task!(backend, info.id, info)
                    update_progress!(info, 61.0)
                    @test get_task_info(rt, info.id).progress == 61.0

                    # -- ...while the store read stays DURABLE. On the in-memory backend the
                    #    record IS the live object, so both answers agree there by identity
                    #    rather than by an overlay; on PormG the row is still at 0.0.
                    durable = get_task_info(backend, info.id)
                    @test durable !== nothing
                    @test (label == "in-memory") == (durable === info)

                    # -- the listing overlay reaches the live value on both
                    listed = only(t for t in get_all_tasks(rt, System()) if t.id == info.id)
                    @test listed.progress == 61.0

                    # -- a grant written while the task runs reaches the live watcher list
                    @test add_watcher!(rt, info.id, "grantee")
                    @test "grantee" in get_active_task_info(rt, info.id).watchers

                    # -- `_deregister_run!` is RUN-fenced: a stale run cannot evict its
                    #    successor's handles (#108). `successor` replaces the slot, then the
                    #    predecessor's late teardown must be a no-op.
                    successor = TaskInfo("alice::parity")
                    @test successor.run_id != info.run_id
                    Nitro.Workers.register_active_task_info!(rt, successor.id, successor)
                    Nitro.Workers._deregister_run!(rt, info)
                    @test get_active_task(rt, info.id) === handle
                    @test get_active_task_info(rt, info.id) === successor

                    # ...and the successor's own teardown does release them.
                    Nitro.Workers._deregister_run!(rt, successor)
                    @test get_active_task(rt, info.id) === nothing
                    @test get_active_task_info(rt, info.id) === nothing

                    wait(handle)
                finally
                    reset_runtime!(rt)
                end
            end
        end

        @testset "lock_tasks provides mutual exclusion per task id for PormGWorkerStore" begin
            # Regression: lock_tasks was a no-op for PormGWorkerStore, leaving
            # _register_or_watch! and cancel_task unprotected against concurrent writers.
            store5 = RealPormGWorkerStore(model=MockTaskModel())

            counter = Ref(0)
            n = 20
            tasks = map(1:n) do _
                Threads.@spawn lock_tasks(store5, "user::same") do
                    v = counter[]
                    sleep(0.001)
                    counter[] = v + 1
                end
            end
            foreach(wait, tasks)

            @test counter[] == n
        end

        @testset "a section on one task id does not wait for another id's (#711)" begin
            # The ceiling #548 measured: one store-wide lock held across every round trip. The
            # locks are per id now, so a held section blocks its own id and nothing else.
            store6 = RealPormGWorkerStore(model=MockTaskModel())
            locks = task_locks(store6)
            @test task_locks(store6) === locks
            a = "user::a"
            b = first(k for k in ("user::b$i" for i in 1:1000)
                      if Nitro.Workers._stripe_index(locks, k) != Nitro.Workers._stripe_index(locks, a))

            held, release = Base.Event(), Base.Event()
            holder = Threads.@spawn lock_tasks(store6, a) do
                notify(held)
                wait(release)
            end
            try
                wait(held)
                other = Threads.@spawn lock_tasks(() -> :ran, store6, b)
                @test timedwait(() -> istaskdone(other), 10.0) === :ok
                @test fetch(other) === :ran
                same = Threads.@spawn lock_tasks(() -> :ran, store6, a)
                sleep(0.2)
                @test !istaskdone(same)
                notify(release)
                @test fetch(same) === :ran
            finally
                notify(release)
                wait(holder)
            end
        end

        @testset "the mock database is serialized, so concurrent queries cannot lose a write (#226)" begin
            # The guard for #226. `PormGWorkerStore` leaves its data methods unlocked because a
            # real database makes each statement atomic; this mock is what stands in for that
            # database in every testset above, and it used to offer no such guarantee. At `-t 2`
            # the worker task and the polling loop genuinely interleaved inside it, and a
            # different subset of this file failed on each run.
            #
            # The assertions are chosen to be TRUE and cheap at one thread and only VIOLABLE at
            # two. Be precise about that: at `-t 1` Julia's tasks are cooperative and none of
            # `create`/`first`/`update` yields, so the racers run strictly serially and this
            # testset is UNFALSIFIABLE there rather than merely passing. CI runs both legs; the
            # `-t 2` leg is the one holding this. `seen` gains one entry per filtering op, so
            # the total is `ntasks * nops * 2` whatever the interleaving; the id set and the
            # final statuses are likewise interleaving-independent. Against the unlocked mock at
            # `-t 2` the `seen` vector either threw `ConcurrencyViolationError` on a concurrent
            # resize or came back short, and the table lost rows to a concurrent rehash.
            #
            # Deliberately NOT asserted: the ORDER of `seen`, which rows a concurrent `.list()`
            # returned, or anything about timing. None of those is a property the lock
            # guarantees, so each would be the next flake rather than a regression guard.
            #
            # Driven against `MockTaskModel` directly, not through a store, so a failure names
            # the mock rather than the ext.
            ntasks, nops = 4, 40
            expected_ids = Set("t$t-op$i" for t in 1:ntasks for i in 1:nops)

            for _ in 1:8
                m = MockTaskModel()
                barrier = Base.Event()
                racers = map(1:ntasks) do t
                    Threads.@spawn begin
                        wait(barrier)   # maximise the overlap rather than hope for it
                        for i in 1:nops
                            id = "t$t-op$i"
                            m.objects.db("db").create(
                                "id" => id, "run_id" => "run-$t", "status" => "PENDING",
                                "progress" => 0.0, "result" => "", "error" => "",
                                "created_at" => DateTime(2026, 1, 1), "started_at" => nothing,
                                "completed_at" => nothing, "watchers" => "[]",
                                "queue_name" => "default")
                            m.objects.db("db").filter("id" => id).first()
                            m.objects.db("db").filter("id" => id).update("status" => "RUNNING")
                        end
                    end
                end
                notify(barrier)
                foreach(wait, racers)

                # `create` records no filter; `first` and `update` record exactly one each.
                @test length(m._filters_seen) == ntasks * nops * 2
                @test Set(keys(m._table)) == expected_ids
                # Every row was updated by the one task that owns it, so a lost write shows.
                @test all(r -> r["status"] == "RUNNING", values(m._table))
            end
        end

        @testset "teardown abandons a queued item identically on both backends (#182, #183)" begin
            # workers §6: parity is ASSERTED, not inferred. `_abandon_queued_item!` adds no store
            # method, so the in-memory and serializing backends "obviously" agree -- which is the
            # exact reasoning that produced #166's cancellation regression. The discriminating
            # half is here: PormG goes through its column mapping and a filtered update, so the
            # `(PENDING,)` from-set and the `run_id` WHERE term have to be expressed as real query
            # terms rather than as an in-memory field check. `MockTaskModel` errors loudly on an
            # unmodelled filter key, so a regression in either term fails here. (It is a Dict, not
            # SQL -- this does not exercise column types or PormG's UTC canonicalization.)
            store_ab = RealPormGWorkerStore(model=MockTaskModel())
            rt_ab = WorkerRuntime(store_ab)

            record = TaskInfo("alice::queued-at-teardown"; queue_name="reports")
            push!(record.watchers, "alice")
            replace_task!(store_ab, record.id, record)
            item = Nitro.Workers.QueueItem(record.id, record.run_id,
                                           task_info -> "never", TaskOptions())

            before = Nitro.Workers.current_time_utc()
            @test Nitro.Workers._abandon_queued_item!(rt_ab, item) == true

            persisted = get_task_info(store_ab, record.id)
            @test persisted.status == CANCELLED
            # The #183 string, read back out of the stored record rather than off a live object.
            @test persisted.error == "Cancelled by worker shutdown"
            # Bounded, not merely non-`nothing`: exact equality is not available, but a window is,
            # and "it is set to something" would pass on a stamp carried over from another write.
            @test persisted.completed_at !== nothing
            @test before <= persisted.completed_at <= Nitro.Workers.current_time_utc()

            # Idempotent through the DB CAS too -- `shutdown!` and the processor's `draining`
            # branch can both reach one item.
            @test Nitro.Workers._abandon_queued_item!(rt_ab, item) == false

            # And run-fenced through the DB's WHERE term: a key re-run while the item sat buffered
            # belongs to its successor, and cancelling by id would kill a run about to start.
            fenced = TaskInfo("alice::fenced-at-teardown"; queue_name="reports")
            push!(fenced.watchers, "alice")
            replace_task!(store_ab, fenced.id, fenced)
            stale = Nitro.Workers.QueueItem(fenced.id, fenced.run_id,
                                            task_info -> "never", TaskOptions())

            successor = TaskInfo("alice::fenced-at-teardown"; queue_name="reports")
            push!(successor.watchers, "alice")
            replace_task!(store_ab, successor.id, successor)

            @test Nitro.Workers._abandon_queued_item!(rt_ab, stale) == false
            still_live = get_task_info(store_ab, fenced.id)
            @test still_live.status == PENDING
            @test still_live.run_id == successor.run_id
        end

        @testset "run-start is fenced on the carried run identity on both backends (#191)" begin
            # workers §6: parity is ASSERTED, not inferred. The fix adds no store method, so the
            # two backends "obviously" agree -- the exact reasoning that produced #166's
            # cancellation regression. The body runs unchanged over both, so a divergence fails
            # rather than hiding behind "it looked equivalent".
            #
            # What makes PormG the discriminating half here is precisely one thing:
            # `get_task_info(store, ·)` returns a FRESH object built by `_from_db_record`, so the
            # `run_id` both checks below compare is one that survived a serialize/deserialize
            # round trip rather than being read off the very object the in-memory registry
            # aliases. That is what #191's checklist says to verify rather than assume. Break
            # `_from_db_record`'s `run_id` and the SURVIVING item fails its own check here,
            # pormg-only.
            #
            # It deliberately does NOT claim to exercise the `run_id` WHERE term in
            # `try_transition!`: after the fix a stale item returns before reaching the CAS, so
            # that term is covered by the #108/#182 testsets above, not by this one.
            for (label, backend) in (("in-memory", InMemoryWorkerStore()),
                                     ("pormg", RealPormGWorkerStore(model=MockTaskModel())))
                rt_fence = WorkerRuntime(backend)
                owner = Owner("alice")
                ran = String[]
                stale_cb = task_info -> (push!(ran, "STALE"); "stale")
                live_cb = task_info -> (push!(ran, "LIVE"); "live")
                # Named per backend, so a one-sided failure says WHICH one broke. The whole
                # point of a parity body is that the two halves can disagree.
                @testset "$label" begin
                    try
                        key = scoped_task_key("run-fence", owner)

                        predecessor_run = Nitro.Workers._register_or_watch!(rt_fence, key, owner; queue_name="reports")
                        stale = Nitro.Workers.QueueItem(key, predecessor_run, stale_cb, TaskOptions())
                        @test cancel_task(key, owner; runtime=rt_fence)[:status] == "Task cancelled"

                        successor_run = Nitro.Workers._register_or_watch!(rt_fence, key, owner; queue_name="reports")
                        @test successor_run != predecessor_run
                        surviving = Nitro.Workers.QueueItem(key, successor_run, live_cb, TaskOptions())

                        # The record the stale item reads back belongs to the successor. On PormG
                        # that is a fresh object built by `_from_db_record`; on the in-memory store
                        # it is the registry's own. Either way the item must decline.
                        @test Nitro.Workers._execute_queued_task(rt_fence, stale) === nothing
                        @test ran == String[]

                        pending = get_task_info(backend, key)
                        @test pending.status == PENDING
                        @test pending.run_id == successor_run
                        @test pending.started_at === nothing
                        @test get_active_task_info(rt_fence, key) === nothing

                        # The surviving run still starts and completes, so the fence does not strand
                        # the key on either backend.
                        Nitro.Workers._execute_queued_task(rt_fence, surviving)
                        @test ran == ["LIVE"]
                        done = get_task_info(backend, key)
                        @test done.status == COMPLETED
                        @test done.result == "live"
                        @test done.run_id == successor_run

                        # The async path carries the identity the same way, and on PormG reads it
                        # back through the same `_from_db_record` round trip.
                        async_key = scoped_task_key("run-fence-async", owner)
                        async_ran = Threads.Atomic{Bool}(false)
                        async_predecessor = Nitro.Workers._register_or_watch!(rt_fence, async_key, owner)
                        cancel_task(async_key, owner; runtime=rt_fence)
                        async_successor = Nitro.Workers._register_or_watch!(rt_fence, async_key, owner)
                        wait(Nitro.Workers._execute_task_async(rt_fence, async_key,
                                                               task_info -> (async_ran[] = true; "stale"),
                                                               TaskOptions(), async_predecessor))
                        @test async_ran[] == false
                        async_record = get_task_info(backend, async_key)
                        @test async_record.status == PENDING
                        @test async_record.run_id == async_successor
                    finally
                        reset_runtime!(rt_fence)
                    end
                end
            end
        end

        @testset "register_run! refuses a foreign live run on both backends (#198)" begin
            # workers §6: parity is ASSERTED. The caches are runtime-owned, so the CAS is one
            # shared body rather than two store methods -- which is exactly the "obviously
            # equivalent" reasoning the rule warns about. What PormG discriminates: every
            # `TaskInfo` the runtime sees is a FRESH deserialization, so the `run_id` the CAS
            # compares has survived a round trip rather than being read off the object the
            # in-memory registry aliases. Same body as `workers_tests.jl`'s #198 group, over both.
            for (label, backend) in (("in-memory", InMemoryWorkerStore()),
                                     ("pormg", RealPormGWorkerStore(model=MockTaskModel())))
                rt_cas = WorkerRuntime(backend)
                owner = Owner("alice")
                handles = Task[]
                ran = Threads.Atomic{Bool}(false)
                never = task_info -> (ran[] = true; "never")
                @testset "$label" begin
                    try
                        # The issue's interleaving: P read its record (T0), a cancel and a
                        # re-submit minted S which registered and claimed RUNNING (T1), and
                        # only then does P publish (T2).
                        key = scoped_task_key("cas", owner)
                        predecessor_run = Nitro.Workers._register_or_watch!(rt_cas, key, owner; queue_name="reports")
                        p_info = get_task_info(backend, key)
                        @test p_info.run_id == predecessor_run
                        @test cancel_task(key, owner; runtime=rt_cas)[:status] == "Task cancelled"

                        successor_run = Nitro.Workers._register_or_watch!(rt_cas, key, owner; queue_name="reports")
                        s_info = get_task_info(backend, key)
                        @test s_info.run_id == successor_run
                        s_handle = @async sleep(0.05)
                        push!(handles, s_handle)
                        @test register_run!(rt_cas, key, s_info, s_handle) == true
                        @test try_transition!(backend, key, (PENDING,), RUNNING; run_id=successor_run) == true

                        p_handle = @async nothing
                        push!(handles, p_handle)
                        @test register_run!(rt_cas, key, p_info, p_handle) == false
                        @test register_run!(rt_cas, key, s_info, s_handle) == true
                        Nitro.Workers._deregister_run!(rt_cas, p_info)

                        @test get_active_task(rt_cas, key) === s_handle
                        @test get_active_task_info(rt_cas, key) === s_info
                        @test recover_zombie_tasks!(; runtime=rt_cas) == 0
                        @test get_task_info(backend, key).status == RUNNING
                        @test cancel_task(key, owner; runtime=rt_cas)[:status] == "Task cancelled"
                        @test cancel_reason(s_info) == :user
                        @test cancel_reason(p_info) == :none

                        # A foreign run in the slot at claim time is declined on both paths.
                        # On PormG the record read inside the claim is a fresh object; the
                        # CAS compares its `run_id` against the foreign info's.
                        key2 = scoped_task_key("cas-claim", owner)
                        run2 = Nitro.Workers._register_or_watch!(rt_cas, key2, owner; queue_name="reports")
                        foreign = TaskInfo(key2)
                        Nitro.Workers.register_active_task_info!(rt_cas, key2, foreign)
                        item = Nitro.Workers.QueueItem(key2, run2, never, TaskOptions())
                        @test (@test_logs (:warn, r"foreign run") Nitro.Workers._execute_queued_task(rt_cas, item)) === nothing
                        @test_logs (:warn, r"foreign run") wait(Nitro.Workers._execute_task_async(rt_cas, key2, never, TaskOptions(), run2))
                        @test ran[] == false
                        pending = get_task_info(backend, key2)
                        @test pending.status == PENDING
                        @test pending.run_id == run2
                        @test get_active_task_info(rt_cas, key2) === foreign
                        @test get_active_task(rt_cas, key2) === nothing
                    finally
                        foreach(wait, handles)
                        reset_runtime!(rt_cas)
                    end
                end
            end
        end

        @testset "a user's cancel records \"Cancelled by user\" in the row (#183)" begin
            # The other half of the parity claim: `cancel_task`'s durable write now renders the
            # `:user` message, and `PormGWorkerStore` writes it to a column while preferring the
            # live object on read. Both have to agree, or the in-memory backend passes and the
            # persistent one reports a different string to an operator reading the table.
            store_u = RealPormGWorkerStore(model=MockTaskModel())
            rt_u = WorkerRuntime(store_u)

            live = TaskInfo("alice::cancelled-by-a-person")
            push!(live.watchers, "alice")
            live.status = RUNNING
            replace_task!(store_u, live.id, live)
            Nitro.Workers.register_active_task_info!(rt_u, live.id, live)

            @test cancel_task(live.id, Owner("alice"); runtime=rt_u)[:status] == "Task cancelled"

            @test cancel_reason(live) === :user
            @test live.error == "Cancelled by user"                       # the live mirror
            @test get_task_info(store_u, live.id).error == "Cancelled by user"   # the row
        end

        @testset "every task query runs on the store's db_key, not a default (#203)" begin
            # Until #203 the mock modelled `.db(key)` as a passthrough that discarded the key,
            # so `_task_objects(store)` and `store.model.objects` were the same thing and
            # deleting the routing call from the ext kept all 43 testsets in this file green.
            # `PormGWorkerStore`'s routing was pinned by nothing.
            #
            # Two tables and a DECOY: the wrong-connection read finds a row under the same id
            # on `db` and hands it back, so a routing regression names itself instead of just
            # reporting "missing".
            m = MockTaskModel("db", "tasks")
            store_r = RealPormGWorkerStore(model=m, db_key="tasks")

            @test store_r.db_key == "tasks"

            decoy = Dict{String,Any}(
                "id" => "alice::routed", "run_id" => "decoy-run", "status" => "COMPLETED",
                "progress" => 100.0, "result" => "\"decoy\"", "error" => "",
                "created_at" => now(UTC), "started_at" => nothing, "completed_at" => nothing,
                "watchers" => JSON.json(["mallory"]), "queue_name" => "decoy",
            )
            m._tables["db"]["alice::routed"] = decoy

            # create
            info = TaskInfo("alice::routed"; queue_name="reports")
            push!(info.watchers, "alice")
            replace_task!(store_r, info.id, info)
            @test haskey(m._tables["tasks"], "alice::routed")
            @test m._tables["db"]["alice::routed"] === decoy          # untouched
            @test m._tables["db"]["alice::routed"]["queue_name"] == "decoy"

            # read -- the decoy is what a dropped `.db` would return
            fetched = get_task_info(store_r, "alice::routed")
            @test fetched.queue_name == "reports"

            # update
            info.status = RUNNING
            set_task!(store_r, info.id, info)
            @test m._tables["tasks"]["alice::routed"]["status"] == "RUNNING"
            @test m._tables["db"]["alice::routed"]["status"] == "COMPLETED"

            # watcher CAS -- assert the CAS itself won, or a `false` return that still left
            # "bob" on the row would read as a pass.
            @test add_watcher!(store_r, "alice::routed", "bob") == true
            @test occursin("bob", m._tables["tasks"]["alice::routed"]["watchers"])
            @test !occursin("bob", m._tables["db"]["alice::routed"]["watchers"])

            # fenced transition
            @test try_transition!(store_r, "alice::routed", (PENDING, RUNNING), COMPLETED;
                                  run_id=info.run_id)
            @test m._tables["tasks"]["alice::routed"]["status"] == "COMPLETED"
            # The decoy started life COMPLETED, so its status proves nothing here -- its
            # run_id does: the fenced write never reached this connection.
            @test m._tables["db"]["alice::routed"]["run_id"] == "decoy-run"

            # list
            listed = get_all_tasks(store_r, Owner("alice"))
            @test length(listed) == 1
            @test first(listed).queue_name == "reports"

            # delete
            delete_task!(store_r, "alice::routed")
            @test !haskey(m._tables["tasks"], "alice::routed")
            @test m._tables["db"]["alice::routed"] === decoy          # still untouched
        end

        @testset "cleanup_tasks! prunes the store's connection only (#203)" begin
            m = MockTaskModel("db", "tasks")
            store_c = RealPormGWorkerStore(model=m, db_key="tasks")

            old = now(UTC) - Day(30)
            for tbl in ("db", "tasks")
                m._tables[tbl]["stale"] = Dict{String,Any}(
                    "id" => "stale", "run_id" => "", "status" => "COMPLETED",
                    "progress" => 100.0, "result" => "", "error" => "",
                    "created_at" => old, "started_at" => old, "completed_at" => old,
                    "watchers" => "[]", "queue_name" => "default",
                )
            end

            @test cleanup_tasks!(store_c, 1) == 1
            @test !haskey(m._tables["tasks"], "stale")
            @test haskey(m._tables["db"], "stale")    # the other connection is not ours to prune

            # The routed sweep still carried all three legs. `cleanup_tasks!` swallows its
            # own exceptions (`@warn` + `return 0`), so a mock complaint here would surface
            # only as a wrong count -- the recorded filter is what says the predicate was
            # right rather than merely survivable (#208).
            @test any(f -> haskey(f, "completed_at__@lte") && haskey(f, "status__@in") &&
                           haskey(f, "completed_at__@isnull"), m._filters_seen)
        end

        @testset "the mock refuses a query with no connection selected (#203)" begin
            # A meta-test on the guard itself. Without it the assertions above are theatre:
            # they would pass just as well against a mock that ignored `.db` entirely, which
            # is precisely the state this file was in before #203.
            m = MockTaskModel("db", "tasks")

            @test_throws "without selecting a connection" m.objects.filter("id" => "x").first()
            @test_throws "without selecting a connection" m.objects.filter("id" => "x").list()
            @test_throws "no table registered for db key" m.objects.db("nope").filter("id" => "x").first()

            # ...and the routed form works, so the guard is not simply refusing everything.
            @test m.objects.db("tasks").filter("id" => "x").first() === nothing
        end

        @testset "the mock refuses what PormG refuses (#208)" begin
            # The guard that makes this file able to detect the next #180. Driven through
            # `m.objects` directly, never through a store method: `cleanup_tasks!` and
            # `get_task_info` wrap their queries in `try`/`catch` blocks that WARN AND
            # SWALLOW, so a store-level call would hide exactly the complaint under test.
            m = MockTaskModel()

            # 1. `@`-less operator spellings. PormG accepts only the `@` form; the mock used
            #    to treat the bare one as an alias, so a store change that dropped an `@`
            #    stayed green here and matched nothing against a database.
            @test_throws "missing PormG's `@` operator prefix" m.objects.db("db").filter(
                "completed_at__lte" => now(UTC)).list()
            @test_throws "missing PormG's `@` operator prefix" m.objects.db("db").filter(
                "id__startswith" => "alice::").list()
            @test_throws "missing PormG's `@` operator prefix" m.objects.db("db").filter(
                "watchers__contains" => "\"alice\"").list()
            @test_throws "unmodelled filter key" m.objects.db("db").filter("nonsense" => 1).first()

            # 2. The check runs on an EMPTY table. Inside the row loop -- where it started --
            #    the guard vanishes exactly when the sweep has been working.
            @test isempty(m._tables["db"])

            # ...and it does not short-circuit past a later bad key when an earlier one
            # would not have matched.
            @test_throws "unmodelled filter key" m.objects.db("db").filter(
                "id" => "no-such-row", "nonsense" => 1).list()

            # 3. Unfiltered mutation. PormG refuses both; `delete` has one named hatch.
            m._tables["db"]["doomed"] = Dict{String,Any}(
                "id" => "doomed", "run_id" => "", "status" => "COMPLETED",
                "progress" => 100.0, "result" => "", "error" => "",
                "created_at" => now(UTC), "started_at" => nothing, "completed_at" => now(UTC),
                "watchers" => "[]", "queue_name" => "default",
            )
            @test_throws "requires a filter" m.objects.db("db").update("status" => "FAILED")
            @test_throws "must have a filter" m.objects.db("db").delete()
            @test m._tables["db"]["doomed"]["status"] == "COMPLETED"   # nothing was written

            # The hatch, so the guard is pinned as a guard rather than as "delete never
            # works without a filter".
            @test m.objects.db("db").delete(allow_delete_all=true) ==
                  (1, Dict{String,Integer}("nitro_task" => 1))
            @test isempty(m._tables["db"])

            # 4. Filter recording is shared across a chain and across querysets.
            m2 = MockTaskModel()
            m2.objects.db("db").filter("id" => "a").filter("status" => "PENDING").list()
            m2.objects.db("db").filter("queue_name" => "reports").list()
            @test length(m2._filters_seen) == 2
            @test m2._filters_seen[1] == Dict{String,Any}("id" => "a", "status" => "PENDING")
            @test m2._filters_seen[2] == Dict{String,Any}("queue_name" => "reports")
            # A copy, not the live dict: a later `.filter` on the same queryset must not
            # rewrite what an earlier query was recorded as having run with.
            qs = m2.objects.db("db").filter("id" => "b")
            qs.list()
            qs.filter("status" => "RUNNING").list()
            @test m2._filters_seen[3] == Dict{String,Any}("id" => "b")
        end

        @testset "the task model is BOUND to its store's connection (#202)" begin
            # `_define_task_model()` used to build a bare `PormG.Models.Model` that never went
            # through `set_models`, so `connect_key` was `nothing`. Before PormG 0.8 the
            # transaction-scope check gated on the MODEL's key and never consulted the query's
            # `.db()` override, so while any transaction was open on the calling task EVERY
            # `nitro_task` query threw `InvalidConfigurationError` -- `submit_task` inside an
            # app's own `run_in_transaction` block, for instance. PormG#838 moved the check onto
            # the pool the query runs on, and the half below pins that premise. The binding is
            # kept for a different reason, pinned below too: `model.objects` resolves by the
            # model before `.db()` is reached (#532, see `_bind_model!`).
            #
            # Mirrors the session-side guard in `pormg_session_tests.jl`; the two stores had the
            # identical gap and #202 closes both.
            with_offline_keys("db", "tasks") do
                @test getproperty(PormGExt, :task_model)().connect_key == "db"
                @test getproperty(PormGExt, :task_model)("tasks").connect_key == "tasks"

                # One model per store, never a shared singleton -- `connect_key` names exactly
                # one connection, so two stores on different keys could not share an object.
                @test getproperty(PormGExt, :task_model)() !== getproperty(PormGExt, :task_model)()
            end

            key = "nitro-test-task-tx"
            haskey(PormG.config, key) &&
                error("test-only PormG connection key is already registered: $key")
            conn = FakeTaskPool(String[])
            PormG.config[key] = fake_task_settings(conn, key)
            try
                bound = getproperty(PormGExt, :task_model)(key)
                unbound = getproperty(PormGExt, :task_model)(key)
                unbound.connect_key = nothing

                # Outside a transaction the guard returns immediately for both -- which is
                # precisely why this defect never showed up in the suite. Its second argument is
                # the pool the query EXECUTES on, which for the store is what
                # `.db(store.db_key)` resolves: `conn`.
                check = PormG.Configuration.ensure_transaction_scope
                @test check(unbound, conn) === nothing
                @test check(bound, conn) === nothing

                # `with_tx_context` is PormG's own seam onto the `ScopedValue` that
                # `run_in_transaction` sets, so the guard runs without a live driver. On the
                # store's own pool both pass -- before PormG 0.8 `unbound` threw here.
                PormG.with_tx_context(conn, nothing) do
                    @test check(unbound, conn) === nothing
                    @test check(bound, conn) === nothing
                end
                # On another pool the store's query is refused, binding or not.
                PormG.with_tx_context(FakeTaskPool(String[]), nothing) do
                    @test_throws PormG.TransactionError check(bound, conn)
                end

                # The store a factory builds carries a model bound to its key. The factory itself
                # creates its table through `ensure_table!`, which needs a real database (#791):
                # its binding is asserted in the real-SQLite bootstrap item below. Here, the model
                # it builds and hands the store.
                store_b = RealPormGWorkerStore(model = getproperty(PormGExt, :task_model)(key), db_key = key)
                @test store_b.db_key == key
                @test store_b.model.connect_key == key

                # What the binding is FOR since PormG 0.8 (#532). Every store query starts with
                # `model.objects`, and PormG's `getproperty` runs `ensure_model_initialized`
                # there, before `.db()` is reached. Only a bound model takes its fast path; an
                # unbound one runs the self-heal scan on every query. The unbound result is not
                # asserted: that path can re-run `set_models` on any loaded package carrying a
                # `__pormg_init_path__` marker, which no test should set off.
                @test PormG.Models.ensure_model_initialized(bound) === true
                @test PormG.Models.ensure_model_initialized(store_b.model) === true
                @test PormG.Models.ensure_model_initialized(RealPormGWorkerStore(db_key=key).model) === true
            finally
                delete!(PormG.config, key)
            end
            @test !haskey(PormG.config, key)

            # The constructor's OWN model-building branch. Every other store in this file
            # passes `model=`, and both factories build the model themselves and pass it in
            # too, so without this the `isnothing(model)` arm of `PormGWorkerStore` has no
            # coverage at all -- regressing it to `task_model()` would leave a store at
            # `db_key="tasks"` carrying a model bound to `"db"` and the suite would stay green.
            # The binding needs the key loaded (#791), and nothing here queries, so an offline
            # entry is enough.
            with_offline_keys("db", "tasks") do
                @test RealPormGWorkerStore(db_key="tasks").model.connect_key == "tasks"
                @test RealPormGWorkerStore().model.connect_key == "db"
            end

            # A key nothing loaded is refused when the store builds its model, with PormG's own
            # error naming the key, before any SQL runs (#791).
            unloaded = "nitro-791-task-unloaded"
            @test !haskey(PormG.config, unloaded)
            err = try RealPormGWorkerStore(db_key=unloaded); nothing catch e; e end
            @test err isa PormG.InvalidConfigurationError
            @test occursin(unloaded, sprint(showerror, err))
        end

        @testset "the run_id migration probes before it alters (#366)" begin
            ensure! = getproperty(PormGExt, :_ensure_run_id_column!)
            is_alter(s) = startswith(s, "ALTER TABLE")

            # A table that already has the column, which is every boot since #108 -- the first
            # one included, because CREATE TABLE emits it. The ALTER used to run first here and
            # fail, and LibPQ logs a failed statement at `error` before it throws, so every
            # Postgres boot printed a DuplicateColumn error that the `catch` could not take back.
            current = FakeSchemaPool(true)
            @test ensure!(current) === nothing
            @test !any(is_alter, current.sql)
            @test length(current.sql) == 1

            # The same through the whole upgrade path an existing table takes (#791): an up-to-date
            # table is probed and altered nowhere. That a NEW table gets the column from the model,
            # so a new database never takes this path at all, is asserted on a real SQLite file in
            # "PormG worker store: the table bootstrap on a real SQLite file (#791)" below.
            booted = FakeSchemaPool(true)
            getproperty(PormGExt, :_upgrade_task_table!)(booted)
            @test !any(is_alter, booted.sql)

            # A pre-#108 table is still migrated, probed first, and backfilled with the nil UUID.
            legacy = FakeSchemaPool(false)
            @test ensure!(legacy) === nothing
            @test legacy.has_run_id
            alters = filter(is_alter, legacy.sql)
            @test length(alters) == 1
            @test occursin("NOT NULL DEFAULT '00000000-0000-0000-0000-000000000000'", only(alters))
            @test findfirst(is_alter, legacy.sql) > 1

            # Losing the race to another process migrating the same table is not a failure: the
            # ALTER's duplicate-column error is followed by a probe that finds the column.
            raced = FakeSchemaPool(false; concurrent_add=true)
            @test ensure!(raced) === nothing
            @test raced.has_run_id
            @test length(raced.sql) == 3 && count(is_alter, raced.sql) == 1   # probe, ALTER, probe

            # A genuine ALTER failure still surfaces, as the ALTER's own error, not the probe's.
            # Before #366 the check after a failed ALTER was the unqualified form, which SQLite
            # answers with a literal -- so on SQLite this failure was swallowed.
            denied = FakeSchemaPool(false;
                alter_error=ErrorException("permission denied for table nitro_task"))
            @test_throws "permission denied" ensure!(denied)
            @test !denied.has_run_id
            @test length(denied.sql) == 3   # the re-probe ran before the rethrow

            # A Ctrl-C during the probe propagates instead of reading as "missing" and running the
            # ALTER, bare (#904; PormG 0.12 raises it bare, #1723).
            interrupted = FakeSchemaPool(true;
                probe_error=InterruptException())
            @test_throws InterruptException ensure!(interrupted)
            @test !any(is_alter, interrupted.sql)

            # The same for a Ctrl-C during the ALTER: it propagates without the re-probe, which
            # would otherwise run one more statement after the user asked to stop.
            ialter = FakeSchemaPool(false;
                alter_error=InterruptException())
            @test_throws InterruptException ensure!(ialter)
            @test length(ialter.sql) == 2   # probe, ALTER -- no re-probe
        end

        # -- The claim capability (#514) ----------------------------------------------------

        # The store contract's conformance body for claims, run over BOTH backends: a capability
        # implemented differently by the two is a store that silently behaves differently
        # (workers §6). Rows are seeded through `replace_task!`, the way a submit writes them.
        claim_backends() = (("in-memory", InMemoryWorkerStore()),
                            ("pormg", RealPormGWorkerStore(model=MockTaskModel())))
        function seed_claimable!(s, id; queue = "heavy", external = true, created = DateTime(2026, 1, 1))
            t = TaskInfo(id; queue_name = queue, external)
            t.created_at = created
            replace_task!(s, id, t)
            return t
        end

        @testset "claims conform on both backends (#514)" begin
            @test isempty(missing_claim_methods(RealPormGWorkerStore))
            # The shared validators run before any query on this backend too.
            s0 = RealPormGWorkerStore(model = MockTaskModel())
            @test_throws ArgumentError claim_next!(s0, "", "c1"; lease_seconds = 60)
            @test_throws ArgumentError claim_next!(s0, "heavy", "c1"; lease_seconds = 1e-4)
            t0 = DateTime(2026, 1, 1)
            now1 = t0 + Minute(1)
            for (label, s) in claim_backends()
                @testset "$label" begin
                    claim(c = "c1"; now = now1, lease = 60) =
                        claim_next!(s, "heavy", c; lease_seconds = lease, now)
                    @test claim() === nothing                                  # empty

                    # Ignored: in-process rows of the same queue, other queues, and anything not
                    # PENDING.
                    seed_claimable!(s, "in-proc"; external = false)
                    seed_claimable!(s, "other-q"; queue = "light")
                    running = seed_claimable!(s, "running")
                    @test try_transition!(s, "running", (PENDING,), RUNNING; run_id = running.run_id)
                    @test claim() === nothing

                    # Oldest first, `id` breaking a tie inside one clock tick.
                    seed_claimable!(s, "b"; created = t0 + Second(1))
                    a2 = seed_claimable!(s, "a2")
                    a1 = seed_claimable!(s, "a1")
                    c1 = claim()
                    @test c1.id == "a1"
                    @test c1.status == RUNNING
                    @test c1.claimed_by == "c1"
                    @test c1.lease_expires_at == now1 + Second(60)
                    @test c1.attempt == 1
                    @test c1.started_at == now1
                    @test c1.created_at == t0
                    @test c1.run_id != a1.run_id                               # a new run
                    durable = get_task_info(s, "a1")
                    @test (durable.run_id, durable.claimed_by, durable.attempt, durable.lease_expires_at,
                           durable.status, durable.external) ==
                          (c1.run_id, "c1", 1, now1 + Second(60), RUNNING, true)
                    if label == "in-memory"
                        # A new OBJECT: the old one keeps the old identity, so its holder's
                        # fences fail rather than pass.
                        @test c1 !== a1
                        @test a1.status == PENDING
                    end
                    # The previous run's write loses its fence; the claimed run's wins.
                    @test !try_transition!(s, "a1", (PENDING, RUNNING), COMPLETED; run_id = a1.run_id)
                    @test claim().id == "a2"
                    @test claim().id == "b"
                    @test claim() === nothing

                    # Renew: only this consumer's live runs, with progress persisted.
                    later = now1 + Minute(1)
                    renewals = [LeaseRenewal(("a1", c1.run_id, 25.0)),
                                LeaseRenewal(("a1", a1.run_id, 1.0)),           # stale run
                                LeaseRenewal(("nope", UUIDs.uuid4(), 0.0))]     # no such task
                    @test renew_leases!(s, "c1", renewals; lease_seconds = 120, now = later) == [c1.run_id]
                    durable = get_task_info(s, "a1")
                    @test durable.lease_expires_at == later + Second(120)
                    @test durable.progress == 25.0
                    @test isempty(renew_leases!(s, "c2", renewals[1:1]; lease_seconds = 1, now = later))
                    # No fence on the lease being in the future: a late renew is harmless.
                    @test renew_leases!(s, "c1", renewals[1:1]; lease_seconds = 1,
                                        now = later + Hour(5)) == [c1.run_id]

                    # Release: a new PENDING run that keeps its place and its attempt count.
                    @test !release_claim!(s, "a1", a1.run_id; policy = LeasePolicy(:requeue))
                    @test release_claim!(s, "a1", c1.run_id; policy = LeasePolicy(:requeue))
                    durable = get_task_info(s, "a1")
                    @test durable.status == PENDING
                    @test !(durable.run_id in (a1.run_id, c1.run_id))
                    @test (durable.claimed_by, durable.lease_expires_at, durable.started_at) ==
                          (nothing, nothing, nothing)
                    @test durable.attempt == 1
                    @test durable.progress == 0.0
                    @test durable.created_at == t0
                    @test !release_claim!(s, "a1", c1.run_id; policy = LeasePolicy(:requeue))  # already handed back
                    # A run a process executes as its own is never handed back: from PENDING,
                    # nothing would ever pick it up again.
                    inproc = get_task_info(s, "in-proc")
                    @test try_transition!(s, "in-proc", (PENDING,), RUNNING; run_id = inproc.run_id)
                    @test !release_claim!(s, "in-proc", inproc.run_id; policy = LeasePolicy(:requeue))
                    @test get_task_info(s, "in-proc").status == RUNNING
                    again = claim("c2")
                    @test again.id == "a1"
                    @test again.attempt == 2

                    # A re-submit is a new submission: it does not inherit the claim or its count.
                    replace_task!(s, "a1", TaskInfo("a1"; queue_name = "heavy", external = true))
                    durable = get_task_info(s, "a1")
                    @test (durable.status, durable.claimed_by, durable.lease_expires_at, durable.attempt) ==
                          (PENDING, nothing, nothing, 0)
                end
            end
        end

        @testset "requeue_expired! adjudicates each lease by its queue's policy (#514)" begin
            t0 = DateTime(2026, 1, 1)
            expiry = t0 + Minute(5)
            policies = Dict("rq" => LeasePolicy(:requeue; max_attempts = 2), "fq" => LeasePolicy(:fail))
            for (label, s) in claim_backends()
                @testset "$label" begin
                    claim!(q; now = t0) = claim_next!(s, q, "c1"; lease_seconds = 60, now)
                    seed_claimable!(s, "rq-1"; queue = "rq"); rq1 = claim!("rq")
                    seed_claimable!(s, "rq-2"; queue = "rq2tmp")
                    # Two claims, so its attempt count is at the bound when its lease runs out.
                    rq2 = claim!("rq2tmp")
                    @test release_claim!(s, "rq-2", rq2.run_id; policy = LeasePolicy(:requeue))
                    rq2 = claim!("rq2tmp")
                    @test rq2.attempt == 2
                    seed_claimable!(s, "fq-1"; queue = "fq"); fq1 = claim!("fq")
                    seed_claimable!(s, "gone-1"; queue = "gone"); claim!("gone")
                    seed_claimable!(s, "fresh"; queue = "rq"); fresh = claim!("rq"; now = expiry)
                    unleased = TaskInfo("unleased"; queue_name = "rq")
                    replace_task!(s, "unleased", unleased)
                    @test try_transition!(s, "unleased", (PENDING,), RUNNING; run_id = unleased.run_id)

                    # `rq2tmp` stands in for an `rq` row at its bound: same policy, by name.
                    pol = merge(policies, Dict("rq2tmp" => policies["rq"]))
                    @test requeue_expired!(s, expiry; policies = pol) ==
                          (requeued = 1, failed = 3, unknown_queue = 1, lost_race = 0)

                    r = get_task_info(s, "rq-1")
                    @test r.status == PENDING
                    @test r.run_id != rq1.run_id
                    @test (r.claimed_by, r.lease_expires_at, r.started_at) == (nothing, nothing, nothing)
                    @test r.attempt == 1
                    @test r.created_at == t0                       # back in its original place
                    r = get_task_info(s, "rq-2")
                    @test r.status == FAILED
                    @test occursin("after 2 attempt(s)", r.error)
                    r = get_task_info(s, "fq-1")
                    @test r.status == FAILED
                    @test occursin("on_lease_expiry = :fail", r.error)
                    @test r.completed_at == expiry
                    r = get_task_info(s, "gone-1")
                    @test r.status == FAILED
                    @test occursin("no process declares", r.error)
                    # Not expired, and not leased at all: neither is this sweep's.
                    @test get_task_info(s, "fresh").run_id == fresh.run_id
                    @test get_task_info(s, "fresh").status == RUNNING
                    @test get_task_info(s, "unleased").status == RUNNING

                    # Idempotent: a second pass finds nothing left to decide.
                    @test requeue_expired!(s, expiry; policies = pol) ==
                          (requeued = 0, failed = 0, unknown_queue = 0, lost_race = 0)
                end
            end
        end

        @testset "requeue_expired! under :skip leaves a queue it has no policy for alone (#603)" begin
            t0 = DateTime(2026, 1, 1)
            expiry = t0 + Minute(5)
            for (label, s) in claim_backends()
                @testset "$label" begin
                    seed_claimable!(s, "mine"; queue = "fq")
                    claim_next!(s, "fq", "c1"; lease_seconds = 60, now = t0)
                    seed_claimable!(s, "theirs"; queue = "elsewhere")
                    theirs = claim_next!(s, "elsewhere", "c2"; lease_seconds = 60, now = t0)

                    @test_throws "must be :fail or :skip" requeue_expired!(s, expiry;
                        policies = Dict("fq" => LeasePolicy(:fail)), on_unknown_queue = :ignore)
                    # No policies at all: nothing is read, nothing is decided.
                    @test requeue_expired!(s, expiry; policies = Dict{String, LeasePolicy}(),
                                           on_unknown_queue = :skip) ==
                          (requeued = 0, failed = 0, unknown_queue = 0, lost_race = 0)
                    @test requeue_expired!(s, expiry; policies = Dict("fq" => LeasePolicy(:fail)),
                                           on_unknown_queue = :skip) ==
                          (requeued = 0, failed = 1, unknown_queue = 0, lost_race = 0)
                    @test get_task_info(s, "mine").status == FAILED
                    r = get_task_info(s, "theirs")
                    @test (r.status, r.run_id, r.claimed_by) == (RUNNING, theirs.run_id, "c2")
                    # The default still fails it closed.
                    @test requeue_expired!(s, expiry; policies = Dict("fq" => LeasePolicy(:fail))) ==
                          (requeued = 0, failed = 1, unknown_queue = 1, lost_race = 0)
                    @test get_task_info(s, "theirs").status == FAILED
                end
            end
        end

        @testset "the zombie sweep leaves a leased run alone on both backends (#514)" begin
            for (label, s) in claim_backends()
                @testset "$label" begin
                    seed_claimable!(s, "leased")
                    leased = claim_next!(s, "heavy", "c1"; lease_seconds = 60)
                    zombie = TaskInfo("zombie")
                    replace_task!(s, "zombie", zombie)
                    @test try_transition!(s, "zombie", (PENDING,), RUNNING; run_id = zombie.run_id)
                    refs = Dict(r.id => r for r in list_running_task_refs(s))
                    @test refs["leased"].claimed_by == "c1"
                    @test refs["zombie"].claimed_by === nothing
                    @test recover_zombie_tasks!(; runtime = WorkerRuntime(s)) == 1
                    @test get_task_info(s, "zombie").status == FAILED
                    @test get_task_info(s, "leased").status == RUNNING
                    @test get_task_info(s, "leased").run_id == leased.run_id
                end
            end
        end

        @testset "claim_next! reads FOR UPDATE SKIP LOCKED inside its transaction, and fences its write (#514)" begin
            m = MockTaskModel()
            s = RealPormGWorkerStore(model = m)
            a1 = seed_claimable!(s, "a1")
            claimed = claim_next!(s, "heavy", "c1"; lease_seconds = 60)
            @test only(getfield(m, :mdb).locks) == (in_tx = true, opts = (skip_locked = true,))
            # The claiming UPDATE is fenced on the run it READ, in its own WHERE.
            @test Dict{String, Any}("id" => "a1", "run_id" => string(a1.run_id), "status" => "PENDING") in
                  m._filters_seen
            @test m._table["a1"]["run_id"] == string(claimed.run_id)
        end

        @testset "a rival claim between the read and the fence costs a row, not a double claim (#514)" begin
            m = InterloperModel()
            s = RealPormGWorkerStore(model = m)
            seed_claimable!(s, "a1")
            seed_claimable!(s, "a2"; created = DateTime(2026, 1, 1) + Second(1))
            # Another consumer takes a1 after our read, before our write.
            m.hooks[:before_claim_update] = table -> begin
                table["a1"]["run_id"] = string(UUIDs.uuid4())
                table["a1"]["status"] = "RUNNING"
                table["a1"]["claimed_by"] = "rival"
            end
            ours = claim_next!(s, "heavy", "c1"; lease_seconds = 60)
            @test ours.id == "a2"
            @test m._table["a1"]["claimed_by"] == "rival"           # untouched by our lost write
            @test m._table["a2"]["claimed_by"] == "c1"

            # A head row that keeps changing run under us is not reported as an empty queue.
            m2 = InterloperModel()
            s2 = RealPormGWorkerStore(model = m2)
            seed_claimable!(s2, "hot")
            requeue_under_us = table -> begin
                table["hot"]["run_id"] = string(UUIDs.uuid4())       # still PENDING, a new run
                m2.hooks[:before_claim_update] = requeue_under_us
            end
            m2.hooks[:before_claim_update] = requeue_under_us
            @test_throws "lost races" claim_next!(s2, "heavy", "c1"; lease_seconds = 60)
            pop!(m2.hooks, :before_claim_update, nothing)
        end

        @testset "a head row that does not decode is failed out of the queue's way (#514)" begin
            m = MockTaskModel()
            s = RealPormGWorkerStore(model = m)
            seed_claimable!(s, "poison")
            seed_claimable!(s, "next"; created = DateTime(2026, 1, 1) + Second(1))
            secret = "poison-secret-91ab"
            m._table["poison"]["result"] = "{not json $secret"
            logs, ours = Test.collect_test_logs() do
                claim_next!(s, "heavy", "c1"; lease_seconds = 60)
            end
            @test ours.id == "next"
            @test m._table["poison"]["status"] == "FAILED"
            @test !occursin(secret, m._table["poison"]["error"])
            @test !any(r -> occursin(secret, string(r.message, " ", r.kwargs)), logs)
            # The warning says what kind of failure it was, never what it quoted.
            @test only(filter(r -> occursin("does not decode", r.message), logs)).kwargs[:exception_type] <: Exception

            # Two heads that do not decode, in one call: the cause is not the rows, so the claim
            # stops instead of failing the queue's whole backlog, which could not be undone.
            m2 = MockTaskModel()
            s2 = RealPormGWorkerStore(model = m2)
            for (i, id) in enumerate(("bad-1", "bad-2", "good"))
                seed_claimable!(s2, id; created = DateTime(2026, 1, 1) + Second(i))
            end
            m2._table["bad-1"]["result"] = "{broken"
            m2._table["bad-2"]["result"] = "{broken"
            # Its own type, so a consumer matches on it rather than on the message (#514 step 3),
            # and the message names the exception type, never what the row held.
            err = try claim_next!(s2, "heavy", "c1"; lease_seconds = 60); nothing catch e; e end
            @test err isa ClaimPoisonedError
            @test err.queue_name == "heavy" && err.exception_type <: Exception
            @test occursin("refusing to fail more", sprint(showerror, err))
            @test !occursin("broken", sprint(showerror, err))
            @test m2._table["bad-1"]["status"] == "FAILED"
            @test m2._table["bad-2"]["status"] == "PENDING"
            @test m2._table["good"]["status"] == "PENDING"
        end

        @testset "release_claim! enforces the queue's attempt bound in the store (#514)" begin
            t0 = DateTime(2026, 1, 1)
            bounded = LeasePolicy(:requeue; max_attempts = 2)
            for (label, s) in claim_backends()
                @testset "$label" begin
                    claim!() = claim_next!(s, "heavy", "c1"; lease_seconds = 60, now = t0)
                    seed_claimable!(s, "b1")
                    first_run = claim!()
                    @test first_run.attempt == 1
                    # Below the bound: back to PENDING, as before.
                    @test release_claim!(s, "b1", first_run.run_id; policy = bounded, now = t0)
                    @test get_task_info(s, "b1").status == PENDING
                    second_run = claim!()
                    @test second_run.attempt == 2
                    # At the bound: FAILED, by the store, whatever the consumer would have done.
                    @test release_claim!(s, "b1", second_run.run_id; policy = bounded, now = t0 + Minute(1))
                    durable = get_task_info(s, "b1")
                    @test durable.status == FAILED
                    @test durable.error == "Handed back on queue 'heavy' after 2 attempt(s) " *
                                           "(max_attempts = 2); not re-queued"
                    @test durable.completed_at == t0 + Minute(1)
                    @test claim!() === nothing
                    # The fence still holds: a run already gone writes nothing.
                    @test !release_claim!(s, "b1", second_run.run_id; policy = bounded)

                    # `:fail` is about a LOST lease; a hand-back is not one, so it never fails here.
                    seed_claimable!(s, "f1")
                    fail_policy = LeasePolicy(:fail; max_attempts = 1)
                    for _ in 1:3
                        run = claim!()
                        @test run.id == "f1"
                        @test release_claim!(s, "f1", run.run_id; policy = fail_policy)
                    end
                    @test get_task_info(s, "f1").status == PENDING
                    @test get_task_info(s, "f1").attempt == 3
                end
            end
        end

        @testset "count_external_runs counts external submissions only (#514)" begin
            t0 = DateTime(2026, 1, 1)
            for (label, s) in claim_backends()
                @testset "$label" begin
                    function seed!(id, watchers; queue = "heavy", external = true)
                        t = TaskInfo(id; queue_name = queue, external)
                        t.created_at = t0
                        append!(t.watchers, watchers)
                        replace_task!(s, id, t)
                    end
                    seed!("u1::a", ["u1"])
                    seed!("u1::b", ["u1"])
                    seed!("u2::c", ["u2"])
                    seed!("u1::d", ["u1"]; queue = "other")
                    seed!("u1::local", ["u1"]; external = false)
                    # A `:global` id has no owner half; its submitter is still its first watcher.
                    seed!("shared", ["u1"])
                    # A grant is NOT counted against the grantee: any submit may grant anyone,
                    # so counting it would let one user exhaust another's quota.
                    seed!("u3::granted", ["u3", "u2"])
                    claimed = claim_next!(s, "other", "c1"; lease_seconds = 60, now = t0)
                    @test claimed.id == "u1::d"

                    @test count_external_runs(s, [PENDING]) == 5
                    @test count_external_runs(s, [PENDING]; queue_name = "heavy") == 5
                    @test count_external_runs(s, [PENDING, RUNNING]; queue_name = "other") == 1
                    @test count_external_runs(s, [RUNNING]) == 1
                    @test count_external_runs(s, [PENDING, RUNNING]; submitter = "u1") == 4
                    @test count_external_runs(s, [PENDING]; submitter = "u1") == 3
                    @test count_external_runs(s, [PENDING]; queue_name = "heavy", submitter = "u2") == 1
                    @test count_external_runs(s, [PENDING]; submitter = "u3") == 1
                    # Matched as a whole id: "u" submitted nothing here, though "u1" starts with it.
                    @test count_external_runs(s, [PENDING, RUNNING]; submitter = "u") == 0
                    @test count_external_runs(s, [COMPLETED]) == 0
                end
            end
        end

        @testset "cancel_task follows a consumer's claim through the PormG store (#514)" begin
            # The in-memory half is in workers_tests.jl. This one runs the retry against the
            # serialized record, so `external` and `created_at` must round-trip for it to work.
            m = InterloperModel()
            s = RealPormGWorkerStore(model = m)
            owner = Owner("u-pc")
            id = scoped_task_key("job", owner)
            seed_claimable!(s, id)
            read_run = get_task_info(s, id).run_id
            claimed_run = string(UUIDs.uuid4())
            m.hooks[:before_cancel_update] = table -> begin
                table[id]["run_id"] = claimed_run
                table[id]["status"] = "RUNNING"
                table[id]["claimed_by"] = "consumer-1"
            end
            @test cancel_task(id, owner; runtime = WorkerRuntime(s)) ==
                  Dict{Symbol, Any}(:status => "Task cancelled")
            @test m._table[id]["status"] == "CANCELLED"
            @test m._table[id]["run_id"] == claimed_run && claimed_run != string(read_run)
        end

        @testset "a renew and a requeue racing for one lease: exactly one wins (#514)" begin
            t0 = DateTime(2026, 1, 1)
            pol = Dict("heavy" => LeasePolicy(:requeue))
            # The renew lands between the requeue's read and its write: the requeue's fence
            # re-checks the expiry and loses, and the run stays the consumer's.
            m = InterloperModel()
            s = RealPormGWorkerStore(model = m)
            seed_claimable!(s, "a1")
            claimed = claim_next!(s, "heavy", "c1"; lease_seconds = 60, now = t0)
            m.hooks[:after_expired_read] = table -> (table["a1"]["lease_expires_at"] = t0 + Hour(1))
            @test requeue_expired!(s, t0 + Minute(5); policies = pol) ==
                  (requeued = 0, failed = 0, unknown_queue = 0, lost_race = 1)
            @test m._table["a1"]["status"] == "RUNNING"
            @test m._table["a1"]["run_id"] == string(claimed.run_id)
            # The other order: the requeue wins, and the consumer's renew then matches nothing.
            m._table["a1"]["lease_expires_at"] = t0 + Minute(1)
            @test requeue_expired!(s, t0 + Minute(5); policies = pol).requeued == 1
            @test isempty(renew_leases!(s, "c1", [LeaseRenewal(("a1", claimed.run_id, 0.0))];
                                        lease_seconds = 60, now = t0 + Minute(5)))
        end

        @testset "the claim queries render their predicates on the target row (#514)" begin
            # A shape pin, like the guarded deletes': the race needs a real database, the SQL
            # does not. PostgreSQL's claim read must skip a row another claimer holds, and every
            # fence must sit in the statement's own WHERE so a lock wait re-checks it.
            keys = ("nitro-test-claim-sqlite" => ShapeSQLite(), "nitro-test-claim-pg" => ShapePostgres())
            for (key, _) in keys
                haskey(PormG.config, key) &&
                    error("test-only PormG connection key is already registered: $key")
            end
            try
                for (key, conn) in keys
                    PormG.config[key] = PormG.Configuration.Settings(
                        connections = conn, change_data = true, db_def_folder = key)
                end
                for (key, conn) in keys
                    pg = conn isa ShapePostgres
                    model = getproperty(PormGExt, :task_model)(key)
                    @testset "$(nameof(typeof(conn))): claim read" begin
                        d = PormG.inspect_query(PormGExt._claim_candidates(model.objects, "claim-queue-value");
                                                connection = conn)
                        sql = d[:sql_text]
                        @test occursin("FOR UPDATE SKIP LOCKED", sql) == pg
                        @test !occursin("FOR UPDATE", sql) || pg
                        order = sql[findfirst("ORDER BY", sql)[1]:end]
                        @test findfirst("created_at", order)[1] < findfirst("\"id\"", order)[1]
                        @test all(c -> occursin("\"$c\"", sql), ("queue_name", "external", "status"))
                        params = String[string(p) for p in d[:parameters]]
                        @test "claim-queue-value" in params && !occursin("claim-queue-value", sql)
                        pg && @test occursin("\$1", sql)
                    end
                    fences = (
                        ("claim", ["id", "run_id", "status"],
                         () -> model.objects.filter("id" => "fence-id-value", "run_id" => "fence-run-value",
                                                    "status" => "PENDING")),
                        ("requeue", ["id", "run_id", "status", "lease_expires_at"],
                         () -> model.objects.filter("id" => "fence-id-value", "run_id" => "fence-run-value",
                                                    "status" => "RUNNING",
                                                    "lease_expires_at__@lt" => DateTime(2026, 1, 1))),
                    )
                    for (name, cols, build) in fences
                        @testset "$(nameof(typeof(conn))): $name fence" begin
                            d = build().update("status" => "FAILED"; show_query = :dict)
                            sql = d[:sql_text]
                            @test startswith(sql, "UPDATE \"nitro_task\"")
                            @test !occursin("SELECT", sql)
                            @test all(c -> occursin("\"$c\"", sql), cols)
                            @test !occursin("fence-run-value", sql)       # bound, never spliced
                        end
                    end
                end
            finally
                for (key, _) in keys
                    delete!(PormG.config, key)
                end
            end
        end

        @testset "the claim columns are added on boot, each probed first (#514)" begin
            is_alter(s) = startswith(s, "ALTER TABLE")
            pre = FakeSchemaPool(true; claim_columns = Set{String}())
            getproperty(PormGExt, :_upgrade_task_table!)(pre)
            @test pre.claim_columns == Set(ADDED_COLUMNS)
            alters = filter(is_alter, pre.sql)
            @test length(alters) == 6
            for (col, ddl) in ("external" => "BOOLEAN NOT NULL DEFAULT FALSE",
                               "attempt" => "INTEGER NOT NULL DEFAULT 0",
                               "claimed_by" => "VARCHAR(255)",
                               "lease_expires_at" => "DATETIME",
                               "job_name" => "VARCHAR(255)",
                               "job_args" => "TEXT")
                i = findfirst(==("ALTER TABLE \"nitro_task\" ADD COLUMN \"$col\" $ddl"), pre.sql)
                @test i !== nothing
                # Probed before it was altered.
                @test i !== nothing && occursin("\"nitro_task\".\"$col\"", pre.sql[i - 1])
            end
            # The claim indexes come after the columns they cover.
            claim_at = findfirst(s -> occursin("nitro_task_claim_idx", s), pre.sql)
            lease_at = findfirst(s -> occursin("nitro_task_lease_idx", s), pre.sql)
            @test claim_at !== nothing && lease_at !== nothing
            @test claim_at !== nothing && claim_at > maximum(findall(is_alter, pre.sql))

            # A fresh database gets them from the model through `ensure_table!` and alters nothing:
            # asserted on a real SQLite file in the bootstrap item below (#791).

            # A row written before #514 reads back with the defaults the ALTER gave it.
            legacy_row = Dict{String, Any}(
                "id" => "legacy", "run_id" => string(UUIDs.uuid4()), "status" => "PENDING",
                "progress" => 0.0, "result" => "", "error" => "", "created_at" => DateTime(2026, 1, 1),
                "started_at" => nothing, "completed_at" => nothing, "watchers" => "[]",
                "queue_name" => "heavy")
            t = getproperty(PormGExt, :_from_db_record)(legacy_row)
            @test (t.external, t.claimed_by, t.lease_expires_at, t.attempt) == (false, nothing, nothing, 0)
            # SQLite hands a BOOLEAN back as an integer.
            t = getproperty(PormGExt, :_from_db_record)(merge(legacy_row, Dict{String, Any}("external" => 1)))
            @test t.external
        end

        @testset "the named-job columns: added on boot, written as submission identity (#514)" begin
            is_alter(s) = startswith(s, "ALTER TABLE")
            # A table from step 1: the claim columns, not the job columns. Exactly two ALTERs.
            step1 = FakeSchemaPool(true; claim_columns = Set(CLAIM_COLUMNS))
            getproperty(PormGExt, :_upgrade_task_table!)(step1)
            @test step1.claim_columns == Set(ADDED_COLUMNS)
            @test filter(is_alter, step1.sql) == ["ALTER TABLE \"nitro_task\" ADD COLUMN \"job_name\" VARCHAR(255)",
                                                  "ALTER TABLE \"nitro_task\" ADD COLUMN \"job_args\" TEXT"]
            for col in JOB_COLUMNS
                i = findfirst(s -> startswith(s, "ALTER TABLE \"nitro_task\" ADD COLUMN \"$col\""), step1.sql)
                @test i !== nothing && occursin("\"nitro_task\".\"$col\"", step1.sql[i - 1])
            end

            # A row written before them is a closure's.
            legacy = getproperty(PormGExt, :_from_db_record)(Dict{String, Any}(
                "id" => "legacy", "run_id" => string(UUIDs.uuid4()), "status" => "PENDING",
                "progress" => 0.0, "result" => "", "error" => "", "created_at" => DateTime(2026, 1, 1),
                "started_at" => nothing, "completed_at" => nothing, "watchers" => "[]", "queue_name" => ""))
            @test (legacy.job_name, legacy.job_args) == (nothing, nothing)

            # The row round-trips both fields.
            named = TaskInfo("u::fit"; queue_name = "q", job_name = "fit", job_args = "{\"dataset_id\":1}")
            row = getproperty(PormGExt, :_to_db_record)(named)
            @test (row["job_name"], row["job_args"]) == ("fit", "{\"dataset_id\":1}")
            back = getproperty(PormGExt, :_from_db_record)(row)
            @test (back.job_name, back.job_args) == ("fit", "{\"dataset_id\":1}")

            # `replace_task!` writes them; `set_task!` never does, on either backend.
            for (label, s) in (("in-memory", InMemoryWorkerStore()),
                               ("pormg", RealPormGWorkerStore(model = MockTaskModel())))
                @testset "$label" begin
                    replace_task!(s, "u::fit", TaskInfo("u::fit"; job_name = "fit", job_args = "{\"dataset_id\":1}"))
                    stale = TaskInfo("u::fit"; job_name = "other", job_args = "{}")
                    stale.status = RUNNING
                    set_task!(s, "u::fit", stale)
                    stored = get_task_info(s, "u::fit")
                    @test stored.status == RUNNING
                    @test (stored.job_name, stored.job_args) == ("fit", "{\"dataset_id\":1}")
                    # A re-submit over the existing row (the UPDATE branch on PormG) replaces them:
                    # with another job's, then with a closure's `nothing`.
                    replace_task!(s, "u::fit", TaskInfo("u::fit"; job_name = "other", job_args = "{\"x\":2}"))
                    @test (get_task_info(s, "u::fit").job_name, get_task_info(s, "u::fit").job_args) == ("other", "{\"x\":2}")
                    replace_task!(s, "u::fit", TaskInfo("u::fit"))
                    @test (get_task_info(s, "u::fit").job_name, get_task_info(s, "u::fit").job_args) == (nothing, nothing)
                    # A claim carries them to the new run of the same submission.
                    claimable = TaskInfo("u::ext"; queue_name = "heavy", external = true,
                                         job_name = "fit", job_args = "{\"dataset_id\":2}")
                    replace_task!(s, "u::ext", claimable)
                    run = claim_next!(s, "heavy", "c1"; lease_seconds = 60)
                    @test run !== nothing && (run.job_name, run.job_args) == ("fit", "{\"dataset_id\":2}")
                end
            end
        end

        @testset "named jobs run the same on both backends (#514)" begin
            for (label, s) in (("in-memory", InMemoryWorkerStore()),
                               ("pormg", RealPormGWorkerStore(model = MockTaskModel())))
                @testset "$label" begin
                    app = App()
                    rt = WorkerRuntime(s; queues = ["q" => 1])
                    start!(app; runtime = rt, cleanup_enabled = false, recover_zombies = false)
                    try
                        register_job!(app, "fit", JobArgsV2) do task_info, args
                            return args.dataset_id * 100 + args.epochs
                        end
                        owner = Owner("u")
                        id = submit_queued_task(app, "q", "fit", Job("fit", JobArgsV2(dataset_id = 4, epochs = 2)), owner)
                        @test _settled(() -> get_task_status(app, id, System())[:status] == "COMPLETED")
                        @test get_task_status(app, id, System())[:result] == 402
                        stored = get_task_info(s, id)
                        @test (stored.job_name, stored.job_args) == ("fit", "{\"dataset_id\":4,\"epochs\":2}")

                        # What an older deploy stored, without `epochs`, binds with its default.
                        old = submit_queued_task("q", "old", Nitro.Workers._job_run(app, "fit", "{\"dataset_id\":7}"),
                                                 owner; runtime = rt)
                        @test _settled(() -> get_task_status(app, old, System())[:status] == "COMPLETED")
                        @test get_task_status(app, old, System())[:result] == 710

                        # What does not bind is FAILED, naming the job and the type, quoting nothing.
                        bad = submit_queued_task("q", "bad", Nitro.Workers._job_run(app, "fit", "{\"dataset_id\":\"SECRET\"}"),
                                                 owner; runtime = rt)
                        @test _settled(() -> get_task_status(app, bad, System())[:status] == "FAILED")
                        err = get_task_status(app, bad, System())[:error]
                        @test occursin("\"fit\"", err) && occursin("JobArgsV2", err) && !occursin("SECRET", err)
                    finally
                        uninstall!(app; drain_timeout = 0)
                    end
                end
            end
        end

        @testset "a run does not inherit the submitter's PormG transaction (#209)" begin
            # The store-side half of the scope detach. `test/workers_tests.jl` proves the
            # mechanism against a plain `ScopedValue`; this proves it against the actual value
            # the hazard is about -- PormG's `_tx_context`, reached through its own public
            # `with_tx_context` seam, so no live driver is needed.
            #
            # Before #209 the spawned run inherited this context, so `_claim_run!`'s durable
            # read and the run-start CAS -- both BEFORE any callback code -- resolved onto the
            # submitter's transaction connection, and kept writing on it after the block
            # committed and returned it to the pool.
            store_tx = RealPormGWorkerStore(model=MockTaskModel())
            rt_tx = WorkerRuntime(store_tx)
            conn = FakeTaskPool(String[])
            seen = Channel{Tuple{Bool, Int}}(1)
            try
                PormG.with_tx_context(conn, nothing) do
                    # The submitter really is inside a transaction...
                    @test PormG.Configuration.in_transaction_context() == true
                    @test PormG.Configuration.current_transaction_depth() == 1

                    submit_task("tx-scope", () -> begin
                        put!(seen, (PormG.Configuration.in_transaction_context(),
                                    PormG.Configuration.current_transaction_depth()))
                        return "done"
                    end, Owner("user-tx"); runtime=rt_tx)
                end

                @test timedwait(() -> isready(seen), 5.0) == :ok
                in_tx, depth = take!(seen)
                # ...and the run it spawned is not.
                @test in_tx == false
                @test depth == 0
            finally
                reset_runtime!(rt_tx)
            end
        end
    end
end

# The session store's #646 shape over task rows: a constraint violation's DETAIL line quotes
# the row (the task id, which carries its owner, and its arguments), and PormG keeps that text in
# its error's `.cause`. A failed query's warning logs neither.
struct LeakyQueryModel
    exc::Exception
end

function Base.getproperty(m::LeakyQueryModel, name::Symbol)
    name === :objects && return m
    name === :db && return (_db_key::String) -> m
    return (args...; kwargs...) -> throw(getfield(m, :exc))
end

@testset "a failed task query's warning never quotes the row (#646)" begin
    detail = "duplicate key value violates unique constraint \"nitro_task_pkey\"\n" *
             "DETAIL:  Key (id)=(S3NT1NEL-owner::job) already exists.\n" *
             "DETAIL:  Failing row contains (S3NT1NEL-owner::job, {\"card\":\"S3NT1NEL-arg\"})."
    function rendered(l)
        out = string(l.message, sprint(show, l.kwargs))
        ex = get(l.kwargs, :exception, nothing)
        ex isa Tuple && (ex = ex[1])
        ex isa Exception && (out *= sprint(showerror, ex) * sprint(dump, ex))
        return out
    end
    calls = (
        s -> set_task!(s, "S3NT1NEL-owner::job", TaskInfo("S3NT1NEL-owner::job")),
        s -> delete_task!(s, "S3NT1NEL-owner::job"),
        s -> cleanup_tasks!(s, 1),
        s -> list_running_task_refs(s),
    )
    wrapped = PormG.IntegrityError("postgresql", ErrorException(detail); sqlstate = "23505",
                                   constraint = "nitro_task_pkey", table = "nitro_task",
                                   message = "duplicate key value violates unique constraint")
    for exc in (ErrorException(detail), wrapped), call in calls
        s = RealPormGWorkerStore(model=LeakyQueryModel(exc))
        logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
        Base.CoreLogging.with_logger(logger) do
            try
                call(s)
            catch
            end
        end
        record = only(logger.logs)
        @test !occursin("S3NT1NEL", rendered(record))
        if exc isa PormG.DatabaseError
            @test record.kwargs[:sqlstate] == "23505"
            @test occursin("nitro_task_pkey", rendered(record))
        else
            @test record.kwargs[:exception_type] === :ErrorException
        end
    end

    PormG.Configuration.unregister_connection(MOCK_VALUE_KEY)
end

end

# #845 on the PormG backend: `pormg_nitro_worker` returns a concrete store type, and with it
# `worker_startup(app; store = …)` infers, so `serve` is a static call from the caller. A real
# SQLite file, because the factory creates its table on the connection it resolves; nothing serves.
@testitem "PormG worker store: worker_startup infers (#845)" tags=[:extension, :pormg, :workers] setup=[NitroCommon] begin

using Test
using Nitro
using PormG
using SQLite

key = "nitro_worker_infers_845"
PormG.register_connection(key, joinpath(mktempdir(), "workers.sqlite"); adapter = "SQLite", env = "test",
                          change_data = true, change_db = true)
try
    factory(k) = pormg_nitro_worker(db_key = k)
    S = Base.infer_return_type(factory, (String,))
    @test isconcretetype(S)
    store = factory(key)
    @test typeof(store) === S

    build_store(app, s) = worker_startup(app; queues = ["q"], store = s)
    serve_with(app, s) = serve(app; async = true, middleware = (worker_startup(app; queues = ["q"], store = s),))
    @test isconcretetype(Base.infer_return_type(build_store, (App, S)))
    @test isempty(kwcalls(serve_with, (App, S)))
    @test invokes(serve_with, (App, S), serve)
finally
    # Closes the pool the factory opened, then drops the entry: a leaked entry could be picked up
    # by a later test item, since PormG falls back to the sole loaded connection for an unbound model.
    PormG.Configuration.unregister_connection(key)
end

end

# The table bootstrap on a REAL SQLite file (#791), as the session store's item does: `ensure_table!`
# runs its own transaction and reads the live schema, so no recording fake can stand in for it. The
# schema is read back with SQLite itself. Every key keeps `change_db` at its default, false.
@testitem "PormG worker store: the table bootstrap on a real SQLite file (#791)" tags=[:extension, :pormg, :workers] setup=[NitroCommon] begin

using Test
using Dates
using Nitro
using PormG
using SQLite
using Nitro.Workers: get_task_info, TaskInfo, PENDING

const ext = Base.get_extension(Nitro, :NitroPormGExt)

function schema(path::String, table::String)
    db = SQLite.DB(path)
    try
        columns = Set{String}(String(r.name) for r in
            SQLite.DBInterface.execute(db, "PRAGMA table_info(\"$table\")"))
        indexes = Set{String}(String(r.name) for r in SQLite.DBInterface.execute(db,
            "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = '$table' AND sql IS NOT NULL"))
        return (; columns, indexes)
    finally
        close(db)
    end
end

function sqlite_exec(path::String, statements::String...)
    db = SQLite.DB(path)
    try
        foreach(s -> SQLite.DBInterface.execute(db, s), statements)
    finally
        close(db)
    end
end

function with_sqlite_key(f, key::String; prepare = nothing)
    haskey(PormG.config, key) && error("test-only PormG connection key is already registered: $key")
    path = joinpath(mktempdir(), "$key.sqlite")
    prepare === nothing || prepare(path)
    PormG.register_connection(key, path; adapter = "SQLite", env = "test", change_data = true)
    try
        return f(path)
    finally
        PormG.Configuration.unregister_connection(key)
    end
end

const CURRENT_COLUMNS = Set(["id", "run_id", "status", "progress", "result", "error", "created_at",
    "started_at", "completed_at", "watchers", "queue_name", "external", "claimed_by",
    "lease_expires_at", "attempt", "job_name", "job_args"])
const CURRENT_INDEXES = Set(["nitro_task_recent_idx", "nitro_task_started_at_idx", "nitro_task_completed_at_idx",
    "nitro_task_claim_idx", "nitro_task_lease_idx"])

# The composite indexes' columns, in order, as SQLite reports them.
function index_columns(path::String, index::String)
    db = SQLite.DB(path)
    try
        return String[String(r.name) for r in SQLite.DBInterface.execute(db, "PRAGMA index_info(\"$index\")")]
    finally
        close(db)
    end
end

@testset "a missing table is created from the model, all five indexes included" begin
    with_sqlite_key("nitro_task_create_791") do path
        key = "nitro_task_create_791"
        @test !PormG.config[key].change_db
        @test ext._ensure_task_table!(key, ext.task_model(key)) === :created
        s = schema(path, "nitro_task")
        @test s.columns == CURRENT_COLUMNS
        # The one-column names are PormG's derived ones (#1341), which are the old fixed names; the
        # composite ones come from the model's `Index` meta, under their fixed names.
        @test s.indexes == CURRENT_INDEXES
        @test index_columns(path, "nitro_task_claim_idx") == ["queue_name", "status", "external", "created_at"]
        @test index_columns(path, "nitro_task_lease_idx") == ["status", "lease_expires_at"]
        @test index_columns(path, "nitro_task_recent_idx") == ["created_at", "id"]
        @test ext._ensure_task_table!(key, ext.task_model(key)) === :exists
        @test schema(path, "nitro_task") == s
    end
end

@testset "the factory hands its db_key to the store it returns, bound" begin
    with_sqlite_key("nitro_task_conn_791") do path
        key = "nitro_task_conn_791"
        store = pormg_nitro_worker(db_key = key)
        @test store.db_key == key
        @test store.model.connect_key == key
        @test PormG.Models.ensure_model_initialized(store.model) === true
        @test schema(path, "nitro_task").columns == CURRENT_COLUMNS
    end
end

@testset "a table an older Nitro created boots as before" begin
    # The oldest shape: before `run_id` (#108) and before the claim and named-job columns (#514),
    # with only the two timestamp indexes, and one row in it. `ensure_table!` reports `:exists`, so
    # the upgrade path adds the seven columns, the claim indexes after them, and `recent_tasks`'s (#1230).
    prepare(path) = sqlite_exec(path,
        """CREATE TABLE "nitro_task" ("id" TEXT(255) PRIMARY KEY NOT NULL, "status" TEXT(20) NOT NULL,
           "progress" REAL NOT NULL DEFAULT 0.0, "result" TEXT NOT NULL DEFAULT '',
           "error" TEXT NOT NULL DEFAULT '', "created_at" DATETIME NOT NULL, "started_at" DATETIME NULL,
           "completed_at" DATETIME NULL, "watchers" TEXT NOT NULL DEFAULT '[]',
           "queue_name" TEXT(100) NOT NULL)""",
        """CREATE INDEX "nitro_task_started_at_idx" ON "nitro_task" ("started_at")""",
        """CREATE INDEX "nitro_task_completed_at_idx" ON "nitro_task" ("completed_at")""",
        """INSERT INTO "nitro_task" ("id", "status", "created_at", "queue_name")
           VALUES ('u::legacy', 'PENDING', '2026-01-01T00:00:00.000+00:00', 'heavy')""")
    with_sqlite_key("nitro_task_legacy_791"; prepare) do path
        key = "nitro_task_legacy_791"
        store = pormg_nitro_worker(db_key = key)
        s = schema(path, "nitro_task")
        @test s.columns == CURRENT_COLUMNS
        @test s.indexes == CURRENT_INDEXES
        @test index_columns(path, "nitro_task_claim_idx") == ["queue_name", "status", "external", "created_at"]
        # The row written before the upgrade reads back with the defaults each ALTER gave it.
        t = get_task_info(store, "u::legacy")
        @test t isa TaskInfo
        @test t.status == PENDING
        @test string(t.run_id) == "00000000-0000-0000-0000-000000000000"   # the ALTER's nil-UUID default (#108)
        @test (t.external, t.claimed_by, t.lease_expires_at, t.attempt) == (false, nothing, nothing, 0)
        @test (t.job_name, t.job_args) == (nothing, nothing)
    end
end

@testset "inside an open transaction on its connection the factory refuses, before any DDL" begin
    with_sqlite_key("nitro_task_tx_791") do path
        key = "nitro_task_tx_791"
        @test_throws PormG.TransactionError PormG.run_in_transaction(key) do
            pormg_nitro_worker(db_key = key)
        end
        @test isempty(schema(path, "nitro_task").columns)
    end
end

end
