# No fallback to `default_runtime()` (#322): it carries none of the app's policy -- no queue
# authorizer, no error redactor, no retention -- so an App-first call on an App with nothing
# installed would silently skip the app's authorization. That state is reachable in ordinary ways:
# a bare `worker_startup()` paired with App-first calls, or a `start!` that threw before
# installing. An App with no runtime is refused; `worker_startup(app)` installs one when it is
# BUILT.
function _resolve_runtime(ctx::App; key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing)
    if !isnothing(runtime)
        return runtime
    end

    installed = worker_runtime(ctx; key)
    installed isa WorkerRuntime && return installed
    throw(WorkerUnavailableError(
        "no worker runtime is installed on this App under key :$key. Add `worker_startup(app)` " *
        "to `serve(app; middleware = [...])`, or call `install!(app)` / `start!(app)` first."))
end

"""
    recover_zombie_tasks!(; runtime::WorkerRuntime=default_runtime(),
                          zombie_min_age::Union{Nothing, Dates.Period}=nothing,
                          batch_size::Int=ZOMBIE_SWEEP_BATCH) -> Int

Sweeps the store and transitions any tasks in `RUNNING` state that do not have an active local
thread executing them into a `FAILED` state. Returns how many it transitioned.

# `zombie_min_age`: only adjudicate claims old enough to be dead

With `zombie_min_age = Hour(1)` the sweep considers only records whose run claimed them **more
than an hour ago** (`started_at` older than `now - zombie_min_age`). Younger ones are left
`RUNNING` for a later sweep. A record with no `started_at` is always considered: nothing shows
it is recent, and Nitro's own claims always stamp one.

`nothing`, the default, bounds nothing ([#239](https://github.com/PingoLee/Nitro.jl/issues/239)).

**Set it in a multi-process deployment.** The liveness check below is process-local, so a node
that boots while another node's task is genuinely mid-run sees that task as a zombie and marks it
`FAILED`. The run-id fence (#88, #108) spares only a task that *finishes* between the read and the
write, not one that keeps running. An age bound turns "no local handle" back into evidence of
death: choose a window longer than any task legitimately runs, and a claim older than that cannot
belong to a live run anywhere.

The bound deliberately points this way, at **old** claims, and not the other way (only adjudicate
recent ones). A lower bound would leave every genuinely stranded old record `RUNNING` forever.
That is exactly the backlog [#237](https://github.com/PingoLee/Nitro.jl/issues/237) is about,
and it is invisible to retention, which retires only records with a `completed_at`.

A task stranded by a crash is recovered only by a sweep that runs after its claim is
`zombie_min_age` old, so a restart that comes right after the crash defers that crash's tasks.
With a bound set, [`start!`](@ref) therefore also re-runs this sweep on every tick of the
retention scheduler ([#266](https://github.com/PingoLee/Nitro.jl/issues/266)). A deferred claim
is recovered at most `zombie_min_age + cleanup_interval_hours` after it was made, not at some
later boot. That periodic sweep needs `cleanup_enabled = true`, since it rides the retention
tick, and it never runs without a bound. An unbounded sweep on a timer would mark another
node's live runs `FAILED` on every tick. It would also gain a single process nothing, because
that process's boot sweep already took everything. Once a claim is older than the window, it is
exactly as safe to adjudicate from a tick as from a boot, because the same process-local caveat
applies to both.

The default stays `nothing` because a single process loses nothing with it: its crashed tasks
are recovered on the very next start.

Nothing else needs to grow for this. Once the sweep marks a record `FAILED` it carries a
`completed_at`, and the retention sweep retires it like any other finished task. `cleanup_tasks!`
does not need a `RUNNING` escape hatch.

It walks the `RUNNING` records `batch_size` at a time, by keyset on the id
([#237](https://github.com/PingoLee/Nitro.jl/issues/237)), so no step of it materializes the
whole backlog. That backlog is exactly what a crash leaves: every task in flight at a `SIGKILL`
stays `RUNNING`, and nothing but this sweep ever retires it. Each batch is adjudicated before the
next is read. Each record's verdict is taken under that task's lock, which is what orders it
against a run registering in this process; nothing is held across the listing, so submissions and
runs of other tasks proceed while the sweep works through a backlog
([#711](https://github.com/PingoLee/Nitro.jl/issues/711)).

It logs twice at `@info` ([#238](https://github.com/PingoLee/Nitro.jl/issues/238)).
`"Nitro.Workers: scanning for zombie tasks"` goes out before its first read, and
`"Nitro.Workers: zombie recovery complete"` goes out when it finishes, **always**, including when
it recovered nothing. The completion line carries `candidates`, `recovered`, `spared_live`,
`too_recent`, `lost_race` and `leased`. If a read fails, an `@error` with the same counts replaces the
completion line, and the sweep returns what it had recovered so far. A write that throws is
logged the same way and then rethrown. Every field is a count; no task's `result` or `error` is
ever logged.

The sweep runs after the startup banner and before the first request is served, so when a boot
seems to hang after announcing itself, these two lines are the first thing to look for. That
unconditional pair belongs to this call, the boot sweep. The periodic sweep on the retention tick
logs the way the retention sweep does: `@info` only when it recovered something, `@debug`
otherwise, and `@error` on a failure, which costs that tick and nothing else.

Reads the **durable** records, not the live-overlaid listing: this is a decision about durable
state, and `get_active_task` is the whole liveness criterion either way. It reads them through
[`list_running_task_refs`](@ref), which asks only for the id, run id, start time and claimant of each
`RUNNING` record, never through the listing API. The listing deserializes every record in full, so
going through it would cost the whole backlog's results, and a record whose `result` no longer
decodes would never be recovered ([#236](https://github.com/PingoLee/Nitro.jl/issues/236)).

A teardown does not manufacture zombies out of tasks that are still executing: `shutdown!` drains,
and keeps the handle of a run it could not finish (#176). One window is left: handles never cross
runtimes, so a restart that builds a **new** `WorkerRuntime` over the same store sees the previous
runtime's abandoned runs as dead. That is also what makes a genuine process crash recoverable, and
why this stays process-local rather than trying to be authoritative.

**A leased run is never this sweep's** ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)).
A run a consumer process claimed has no handle in any process but that consumer's, so the
criterion above would fail every run a consumer is executing. Its liveness is its lease instead,
and [`requeue_expired!`](@ref) adjudicates it once the lease expires. The sweep reads `claimed_by`
off each ref, skips those runs, and counts them as `leased`.
"""
function recover_zombie_tasks!(; runtime::WorkerRuntime=default_runtime(),
                               zombie_min_age::Union{Nothing, Dates.Period}=nothing,
                               batch_size::Int=ZOMBIE_SWEEP_BATCH)
    return _recover_zombie_tasks!(runtime, zombie_min_age, batch_size; periodic=false)
end

# `periodic` changes the LOGGING and nothing the sweep decides. The boot sweep's `@info` pair is
# unconditional (#238); the retention tick's re-sweep (#266) logs like the retention sweep beside
# it, because an unconditional pair on a caller-supplied interval is noise. A write failure ends
# either sweep; only the boot one rethrows it after logging.
function _recover_zombie_tasks!(runtime::WorkerRuntime, zombie_min_age::Union{Nothing, Dates.Period},
                                batch_size::Int; periodic::Bool)
    batch_size >= 1 || throw(ArgumentError("`batch_size` must be at least 1, got $batch_size"))
    _check_zombie_min_age(zombie_min_age)
    # One cutoff for the whole sweep, taken before the first read: a claim is "old enough" against
    # the moment the sweep began, however long the backlog takes to walk.
    cutoff = zombie_min_age === nothing ? nothing : current_time_utc() - zombie_min_age

    # First, before any read (#238). The boot sweep runs at every `start!`, AFTER the banner has
    # announced the server and before the first request can be served, so without this line a hang
    # here reads as a server that said it was up and then went silent. The sweep holds no lock
    # across the listing (#711), so this line separates "never started" from "working through the
    # backlog".
    if periodic
        @debug "Nitro.Workers: scanning for zombie tasks" zombie_min_age batch_size
    else
        @info "Nitro.Workers: scanning for zombie tasks" zombie_min_age batch_size
    end
    tally = _ZombieTally()
    cursor = nothing
    while true
        # A failed read costs this sweep, never the boot that runs it. It is logged, and batches
        # already adjudicated keep their outcome (#236).
        page = try
            list_running_task_refs(runtime.store; after=cursor, limit=batch_size)
        catch e
            e isa InterruptException && rethrow()
            @error "Nitro.Workers: zombie recovery could not read the RUNNING tasks; stopping early" _tally_kwargs(tally)... exception=(loggable(e), catch_backtrace())
            return tally.recovered
        end
        try
            _recover_zombie_page!(tally, runtime, page, cutoff)
        catch e
            # A WRITE that throws escapes. Unlike a failed read, it leaves the sweep not knowing
            # whether that transition landed, which is not a state to boot past quietly. The tally
            # is logged first, so the log shows how far the sweep got (#238).
            e isa InterruptException && rethrow()
            @error "Nitro.Workers: zombie recovery failed mid-sweep" _tally_kwargs(tally)... exception=(loggable(e), catch_backtrace())
            # The periodic sweep stops here instead (#266). The rethrow exists so a boot does
            # not carry on quietly, and a tick carries on either way: its caller would only
            # log this same exception a second time, on every tick of a persistent fault.
            periodic && return tally.recovered
            rethrow()
        end
        # Short means exhausted: an implementation returns fewer than `limit` only when
        # nothing is left. A LONGER page is the default method's whole remainder, and the
        # next read past it comes back empty.
        if length(page) < batch_size
            # UNCONDITIONAL, `recovered = 0` included: silence must not be ambiguous
            # between "ran and found nothing" and "never got there" (#238). Counts only --
            # never a task's `result` or `error`, which are application data. The periodic
            # re-sweep (#266) is the exception, and says so only when it recovered something.
            if !periodic || tally.recovered > 0
                @info "Nitro.Workers: zombie recovery complete" _tally_kwargs(tally)...
            else
                @debug "Nitro.Workers: zombie recovery complete" _tally_kwargs(tally)...
            end
            return tally.recovered
        end
        cursor = last(page).id
    end
end

# What the sweep did, for its log line. Every field is a count.
mutable struct _ZombieTally
    candidates::Int     # RUNNING records read
    recovered::Int      # transitioned to FAILED
    spared_live::Int    # this process holds a live handle for the run
    too_recent::Int     # claimed inside `zombie_min_age` (#239): left for a later sweep, not absent
    lost_race::Int      # the fenced transition was refused: it finished, or was re-run, meanwhile
    leased::Int         # a consumer process holds it under a lease (#514): `requeue_expired!`'s call
end
_ZombieTally() = _ZombieTally(0, 0, 0, 0, 0, 0)

_tally_kwargs(t::_ZombieTally) = (candidates=t.candidates, recovered=t.recovered,
                                  spared_live=t.spared_live, too_recent=t.too_recent,
                                  lost_race=t.lost_race, leased=t.leased)

# A ref from a store that leaves out `claimed_by` has no such field; it describes an unleased run.
_ref_claimed_by(ref) = hasproperty(ref, :claimed_by) ? ref.claimed_by : nothing

_check_zombie_min_age(age) =
    age === nothing || age >= zero(age) ||
        throw(ArgumentError("`zombie_min_age` must not be negative, got $age"))

# Count a run the sweep just failed (#10). The ref has no queue, so the record is read back; a read
# that fails, or that finds another run by now, leaves the run under the row for the rest. It ran in
# a process that is gone, so there is no run time.
function _record_zombie!(runtime::WorkerRuntime, ref)
    record = try
        get_task_info(runtime.store, String(ref.id))
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    ours = record !== nothing && record.run_id == ref.run_id
    _record_run!(runtime, ours ? _finished(record, FAILED, nothing) :
        _FinishedRun(_OTHER_QUEUES, nothing, ref.run_id, FAILED, nothing, nothing, :none, :none))
    return nothing
end

# One batch. Its transitions move rows out of `RUNNING` at ids at or below the cursor, so they
# cannot disturb the next page, which starts strictly past it.
function _recover_zombie_page!(tally::_ZombieTally, runtime::WorkerRuntime, page::AbstractVector,
                               cutoff::Union{Nothing, DateTime})
    for task in page
        tally.candidates += 1
        # A run a consumer process holds under a lease (#514). Its liveness is the lease, not a
        # handle in THIS process, so the criterion below would call every such run dead -- in the
        # web process, every run a consumer is executing. `requeue_expired!` adjudicates it
        # instead, once the lease has actually expired. First, so it is never counted as anything
        # else; and still counted, so the log says how many runs were someone else's.
        if _ref_claimed_by(task) !== nothing
            tally.leased += 1
            continue
        end
        # Too recent to call dead: see `zombie_min_age`. Checked in Julia over the projected
        # `started_at` rather than in SQL, so a row it excludes is still SEEN, and the sweep can
        # say how many it left for later.
        if !(cutoff === nothing || task.started_at === nothing || task.started_at <= cutoff)
            tally.too_recent += 1
            continue
        end
        # The verdict and its write under the key's stripe, one key at a time (#711). That is
        # what keeps this process's own runs safe: `_claim_run!` publishes a run's handle under
        # the same stripe before its RUNNING claim, so a row this sweep reads as RUNNING either
        # has its handle by now or belongs to no run here. A sweep-wide lock would buy nothing
        # more, and would hold every submit in the process for the length of the backlog.
        verdict = lock_tasks(runtime, String(task.id)) do
            isnothing(get_active_task(runtime, task.id)) || return :spared_live
            # `get_active_task` is process-local, so in a multi-process deployment this
            # sweep sees another node's genuinely-running task as a zombie. Claiming the
            # transition rather than saving a decision means that if the task finishes
            # (or is cancelled) between the read and the write, the real outcome stands
            # and this sweep writes nothing — the same rule every other terminal write
            # follows (#88).
            # Addressed to the run this sweep actually inspected. Between the read above
            # and this write the key may have been re-run (#108), and declaring someone else's
            # live run dead is the same defect as clobbering its result.
            won = try_transition!(runtime.store, task.id, (RUNNING,), FAILED;
                                  run_id=task.run_id,
                                  error="Worker process terminated unexpectedly mid-execution.",
                                  completed_at=current_time_utc())
            return won ? :recovered : :lost_race
        end
        if verdict === :spared_live
            tally.spared_live += 1
        elseif verdict === :recovered
            tally.recovered += 1
            _record_zombie!(runtime, task)
        else
            tally.lost_race += 1
        end
    end
    return tally
end

function recover_zombie_tasks!(ctx::App; key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing,
                               zombie_min_age::Union{Nothing, Dates.Period}=nothing,
                               batch_size::Int=ZOMBIE_SWEEP_BATCH)
    return recover_zombie_tasks!(; runtime=_resolve_runtime(ctx; key, runtime), zombie_min_age, batch_size)
end

# Record as CANCELLED the tasks an earlier process left `PENDING` (#1224): the queue that held them was in its
# memory, so nothing will run them, and a submit of the same key would join the dead record. Opt-in, because
# nothing in the record says whether another LIVE process still holds it: no claimant, no lease, and
# `zombie_min_age` bounds how long a run takes, not how long a task waits.
#
# Two guards keep this process's own tasks out of it:
#   * the runtime's reservations. `_mint_run!` reserves a run before it writes the record, and the reservation
#     ends with the run, so under the key's stripe a record of this runtime always finds it. That covers a submit
#     racing the sweep and a runtime served twice, whatever the clock does.
#   * `_LOADED_AT`, for another runtime of this process over the same store. A record whose time cannot be read
#     is spared too. A clock ahead on the machine that wrote it delays the clean-up to a later start.
#
# The status and text are a teardown's (`_abandon_unstarted!`), so the cause reads back as `:shutdown`, and its CAS
# from `PENDING`, fenced on the run, is what makes a stale page harmless.
#
# A failed read costs the sweep and not the start; a failed write is logged and rethrown, as in the zombie sweep.
function _cancel_left_pending!(runtime::WorkerRuntime; batch_size::Int=ZOMBIE_SWEEP_BATCH)::Int
    candidates = cancelled = 0
    cursor = nothing
    while true
        page = try
            list_left_pending_refs(runtime.store; after=cursor, limit=batch_size)
        catch e
            e isa InterruptException && rethrow()
            @error "Nitro.Workers: could not read the tasks an earlier process left PENDING; stopping early" candidates cancelled exception=(loggable(e), catch_backtrace())
            return cancelled
        end
        for ref in page
            candidates += 1
            (ref.created_at === nothing || ref.created_at >= _LOADED_AT[]) && continue
            won = try
                lock_tasks(runtime, ref.id) do
                    lock(() -> haskey(runtime.reservations, ref.run_id), runtime.reservation_lock) && return false
                    return _abandon_unstarted!(runtime, ref.id, ref.run_id)
                end
            catch e
                e isa InterruptException && rethrow()
                @error "Nitro.Workers: could not cancel a task an earlier process left PENDING" candidates cancelled exception=(loggable(e), catch_backtrace())
                rethrow()
            end
            won || continue
            cancelled += 1
            _record_run!(runtime, _FinishedRun(ref.queue_name, ref.job_name, ref.run_id, CANCELLED, nothing, nothing,
                                               :shutdown, :none))
        end
        if length(page) < batch_size
            @info "Nitro.Workers: cancelled the tasks an earlier process left PENDING" candidates cancelled
            return cancelled
        end
        cursor = last(page).id
    end
end

# `store` selects a BACKEND and builds a runtime over it; `runtime` adopts one that already
# exists. Passing both is a contradiction rather than a precedence puzzle, so it is refused.
#
# The `store`-alone case is the method below, which returns `WorkerRuntime{S}`. This one takes
# what is left: both (refused), `runtime` alone (`install!` returns its argument, so that infers
# too), and neither, which reuses whatever runtime is installed, of any store type. That last
# case is genuinely `WorkerRuntime` with `S` unknown, which is why `worker_startup(app)` alone
# does not infer and the `store`/`runtime` forms do (#845).
function _start_runtime_for!(ctx::App, key::Symbol,
                             store::Union{Nothing, AbstractWorkerStore},
                             runtime::Union{Nothing, WorkerRuntime},
                             drain_timeout::Real)
    if !isnothing(store) && !isnothing(runtime)
        throw(ArgumentError(
            "pass `store` (build a runtime over this backend) or `runtime` (use this one), not both"))
    end
    !isnothing(runtime) && return install!(ctx, runtime; key, drain_timeout)
    # Here `store === nothing`: a store with no runtime dispatches to the method below.
    existing = worker_runtime(ctx; key)
    return existing isa WorkerRuntime ? existing : install!(ctx; key, drain_timeout)
end

# Narrowed on the store's own type (#845), so `worker_startup(app; store = s)` infers: its
# `on_startup` closure captures what this returns, and with `S` open there every caller's
# `serve(app; middleware = (workers, …))` was a dynamic call.
function _start_runtime_for!(ctx::App, key::Symbol, store::S, runtime::Nothing,
                             drain_timeout::Real) where {S <: AbstractWorkerStore}
    # Reuse the installed runtime when it already wraps this very backend, so repeated
    # `start!(app; store = s)` stays idempotent. Minting a fresh runtime each time would
    # displace the previous one mid-flight -- and a displaced runtime that nobody shut down
    # is the #29 leak, rebuilt one level up.
    reused = _reusable_runtime(worker_runtime(ctx; key), store)
    reused === nothing || return reused
    return install!(ctx, WorkerRuntime(store); key, drain_timeout)
end

# The installed runtime when it wraps this very `store`, else `nothing`. Shared by
# `_start_runtime_for!` and `_runtime_to_reuse`, so the runtime a start is checked against and
# the one it then reuses cannot disagree. Testing `WorkerRuntime{S}` rather than the UnionAll is
# what narrows the result, and it refuses nothing the identity test would accept: the only
# constructor is `WorkerRuntime(store::S) = new{S}(…)`, so a runtime whose store `===` this one
# is a `WorkerRuntime{S}` already.
function _reusable_runtime(existing, store::S) where {S <: AbstractWorkerStore}
    return existing isa WorkerRuntime{S} && existing.store === store ? existing : nothing
end

# The runtime `_start_runtime_for!` would START, when it would reuse one rather than build it --
# `nothing` otherwise. Mirrors its branches, so a queue declaration can be checked against that
# runtime BEFORE anything is installed: a refused `start!` must not have displaced the runtime it
# was refused on (#513).
function _runtime_to_reuse(ctx::App, key::Symbol,
                           store::Union{Nothing, AbstractWorkerStore},
                           runtime::Union{Nothing, WorkerRuntime})
    runtime === nothing || return runtime
    existing = worker_runtime(ctx; key)
    store === nothing || return _reusable_runtime(existing, store)
    return existing isa WorkerRuntime ? existing : nothing
end

# Shape first (`_queue_specs`), then conflicts with the runtime about to be started, both before
# `_start_runtime_for!` installs anything. A freshly built runtime has no declarations to conflict
# with, so there is nothing more to check for it.
function _checked_queue_specs(ctx::App, key::Symbol, store, runtime, queues::AbstractVector)
    # The same refusal `_start_runtime_for!` makes, first, so `store` + `runtime` together reports
    # as that rather than as whatever the declarations happen to conflict with.
    if !isnothing(store) && !isnothing(runtime)
        throw(ArgumentError(
            "pass `store` (build a runtime over this backend) or `runtime` (use this one), not both"))
    end
    # The keyword's own list first, so an `External(…)` passed there is refused as that, with a
    # pointer at `declare_queues!`, before the app's declarations are merged in.
    _queue_specs(queues)
    specs, external = _placement_specs(Any[_app_placements(ctx)..., queues...])
    target = _runtime_to_reuse(ctx, key, store, runtime)
    target === nothing || _check_queue_declarations(target, specs, external)
    _check_external_store(_target_store(ctx, key, store, runtime), external)
    return specs, external
end

# The store `_start_runtime_for!` would start a runtime over, or `nothing` when it would build a
# fresh default runtime, whose store is a new `InMemoryWorkerStore`.
function _target_store(ctx::App, key::Symbol, store::Union{Nothing, AbstractWorkerStore},
                       runtime::Union{Nothing, WorkerRuntime})
    runtime === nothing || return runtime.store
    store === nothing || return store
    existing = worker_runtime(ctx; key)
    return existing isa WorkerRuntime ? existing.store : nothing
end

# Refused at start, never later (#514): an external queue whose runs no consumer process could
# ever claim. `nothing` is the default in-memory store a fresh runtime would get.
function _check_external_store(store::Union{Nothing, AbstractWorkerStore},
                               external::Vector{Pair{String, External}})
    isempty(external) && return nothing
    names = join(("\"$(first(p))\"" for p in external), ", ")
    if store !== nothing && !supports_claims(store)
        throw(ArgumentError(
            "the External(…) queue(s) $names need a store with the claim capability, and " *
            "$(typeof(store)) lacks $(join(missing_claim_methods(typeof(store)), ", "))"))
    end
    if store === nothing || !_visible_across_processes(store)
        what = store === nothing ? "a new InMemoryWorkerStore" : string(typeof(store))
        throw(ArgumentError(
            "the External(…) queue(s) $names need a store another process can read, and this " *
            "runtime's is $what, which lives in this process's memory: a run submitted there " *
            "would never be claimed. Pass a persistent store, such as `pormg_nitro_worker(…)`"))
    end
    return nothing
end

# -- The app's queue declarations (#514) --

# Per App, in its extension slot like the job registry and for the same reasons: the declarations
# are made by the app's setup function, before any runtime is installed, and must outlive the
# runtime `uninstall!` drops on every `terminate`. They are also what a consumer process reads,
# and it installs no runtime at all.
struct QueueDeclarations
    specs::Vector{Pair{String, Int}}
    external::Vector{Pair{String, External}}
    lock::ReentrantLock
end
QueueDeclarations() = QueueDeclarations(Pair{String, Int}[], Pair{String, External}[], ReentrantLock())

const QUEUE_DECLARATIONS_KEY = :workers_queues

function _queue_declarations(ctx::App)
    return lock(ctx.service.extensions_lock) do
        decl = get_extension(ctx, QUEUE_DECLARATIONS_KEY, nothing)
        decl isa QueueDeclarations && return decl
        fresh = QueueDeclarations()
        set_extension!(ctx, QUEUE_DECLARATIONS_KEY, fresh)
        return fresh
    end
end

# A snapshot of the app's declarations, as one `queues`-shaped list.
function _app_placements(ctx::App)
    decl = get_extension(ctx, QUEUE_DECLARATIONS_KEY, nothing)
    decl isa QueueDeclarations || return Any[]
    return lock(() -> Any[decl.specs..., decl.external...], decl.lock)
end

# The app's `External(…)` declarations, which `consume!` reads.
function _app_external_queues(ctx::App)
    decl = get_extension(ctx, QUEUE_DECLARATIONS_KEY, nothing)
    decl isa QueueDeclarations || return Pair{String, External}[]
    return lock(() -> copy(decl.external), decl.lock)
end

"""
    declare_queues!(app::App, queues::AbstractVector; key = :workers) -> App

Declare the queues `app` submits to, and where each one runs
([#514](https://github.com/PingoLee/Nitro.jl/issues/514)):

```julia
function setup_workers!(app)                       # called by the web process AND the consumer
    declare_queues!(app, ["email", "compute" => 4, "heavy" => External(on_lease_expiry = :requeue)])
    register_job!(app, "fit_model", FitArgs) do task_info, args
        fit(args)
    end
end
```

- A bare name, or `name => k`, runs **in-process**, at most `k` items at once, exactly as
  `worker_startup(app; queues)` declares it.
- `name => External(…)` runs in a **separate consumer process**: this process only records the
  submit, and a consumer claims it from the shared store. See [`External`](@ref).

The declarations belong to the app, not to a runtime, so they can be made before
`worker_startup(app; …)` builds one, they survive a `terminate` and re-serve, and a consumer
process, which serves nothing, reads the same ones. `worker_startup(app; queues)` and
`start!(app; queues)` merge their own `queues` with them. If a runtime is already installed under
`key`, it learns the new declarations at once.

A name is declared once, with one setting: declaring it again with the same one is a no-op, and
with another one is an `ArgumentError`, as is declaring it both in-process and external. Every
name is checked before any is recorded, so a refused call declares nothing. An external queue on a
store no other process can read (`InMemoryWorkerStore`), or one without the claim capability, is
refused too, here when a runtime is installed and otherwise when one starts.
"""
function declare_queues!(ctx::App, queues::AbstractVector; key::Symbol=DEFAULT_EXTENSION_KEY)
    new_specs, new_external = _placement_specs(queues)
    decl = _queue_declarations(ctx)
    lock(decl.lock) do
        specs, external = _placement_specs(Any[decl.specs..., decl.external..., new_specs..., new_external...])
        runtime = worker_runtime(ctx; key)
        if runtime isa WorkerRuntime
            _check_external_store(runtime.store, new_external)
            _declare_queues!(runtime, new_specs, new_external)
        end
        # Recorded only once nothing refused it.
        copy!(decl.specs, specs)
        copy!(decl.external, external)
    end
    return ctx
end

# Declare `specs` and `external` on `runtime` together with the app's declarations as they stand
# NOW, under the declarations' lock, and return what was declared. `_checked_queue_specs` merged a
# snapshot taken before the runtime was installed; a `declare_queues!` that ran in between found no
# runtime, so it recorded its queues on the App alone. Under this lock it either ran first, and is
# merged here, or runs after, and finds the runtime installed. Lock order: the declarations' lock,
# then `queue_lock`, as in `declare_queues!`.
#
# It runs AFTER the install, so it is the one refusal that can come too late to leave nothing
# installed: only a declaration that lands between the pre-install check and here, and conflicts,
# reaches it. Do not rely on `_checked_queue_specs` alone to have seen every declaration.
function _declare_with_app!(ctx::App, runtime::WorkerRuntime, specs::Vector{Pair{String, Int}},
                            external::Vector{Pair{String, External}})
    decl = _queue_declarations(ctx)
    return lock(decl.lock) do
        merged_specs, merged_external = _placement_specs(Any[decl.specs..., decl.external..., specs..., external...])
        _check_external_store(runtime.store, merged_external)
        _declare_queues!(runtime, merged_specs, merged_external)
        return merged_specs, merged_external
    end
end

# A queue the web now runs in-process may still hold rows queued for a consumer before the switch
# (#514's switch procedure). They stay claimable by a consumer still running, and nothing here
# runs them, so the operator is told, with the count, at every start. Never fatal: a read failure
# costs the warning, not the start.
function _warn_stranded_external(runtime::WorkerRuntime, specs::Vector{Pair{String, Int}})
    (isempty(specs) || !supports_claims(runtime.store)) && return nothing
    for (queue_name, _) in specs
        try
            stranded = count_external_runs(runtime.store, [PENDING]; queue_name)
            stranded > 0 && @warn "Nitro.Workers: a queue declared in-process still holds runs " *
                "queued for a consumer process; only a consumer can run them" queue = queue_name stranded
        catch e
            e isa InterruptException && rethrow()
            @error "Nitro.Workers: could not count a queue's external runs at start" queue = queue_name exception = (loggable(e), catch_backtrace())
        end
    end
    return nothing
end

"""
    start!(ctx::App; queues, cleanup_enabled, ..., store=nothing, runtime=nothing,
           drain_timeout=WORKER_DRAIN_TIMEOUT_SECONDS) -> WorkerRuntime

Install a runtime on `ctx` and start it: sweep zombies, spawn each declared queue's processors,
and start (or stop) the cleanup scheduler.

`queues` declares the queue names [`submit_queued_task`](@ref) may use, each with a concurrency:
`queues = ["email", "compute" => 6]` runs `"email"` one item at a time and up to six `"compute"`
items at once ([#513](https://github.com/PingoLee/Nitro.jl/issues/513)). Give CPU-bound work a
queue with a concurrency below `Threads.nthreads(:default)`, so the threads it cannot take stay
free for request handlers. A name already declared on this runtime cannot be re-declared with a
different concurrency (an `ArgumentError`).

The app's own [`declare_queues!`](@ref) declarations are merged in, under the same rule. An
`External(…)` queue among them gets **no processor** here: a consumer process runs it, and this
process only records its submits ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). An
external queue on a store no other process can read, or one without the claim capability, is
refused before anything is installed. Runs left waiting for a consumer on a queue now declared
in-process are reported with one `@warn`. With `cleanup_enabled`, the cleanup scheduler also
adjudicates the expired leases of this runtime's own external queues on each tick (`requeue_expired!`),
as a fallback for a queue whose consumers are gone; another queue's are left to its consumers.

Returns the `WorkerRuntime` — that is the handle to pass as `runtime=` to the task API.

`drain_timeout` reaches only [`install!`](@ref)'s displacement path: starting over a runtime that
is already installed tears the old one down first, and that teardown drains like any other (#176).

`zombie_min_age` bounds the zombie sweep to claims older than that period. Leave it `nothing` for
a single process; **set it when several processes share one store**. The reasoning, and the
trade, are on [`recover_zombie_tasks!`](@ref) (#239). With a bound set and `recover_zombies`
on, the cleanup scheduler also re-runs that bounded sweep on every tick, so a claim deferred at
boot is recovered once it ages past the window. Without `cleanup_enabled` there is no tick, and
so no re-sweep (#266). A later `start!` that reuses the runtime also reuses its running
scheduler, so it cannot change that scheduler's `zombie_min_age`, `cleanup_interval_hours` or
`cleanup_retain_days`, and a `recover_zombies = false` there does not stop an already-running
re-sweep. Call `stop_cleanup_scheduler!` first.

`cancel_left_pending = true` records as `CANCELLED` the tasks an earlier process left `PENDING`, by
[`submit_task`](@ref) or in an in-process queue ([#1224](https://github.com/PingoLee/Nitro.jl/issues/1224)). That
queue was in memory, so nothing will ever run them, and submitting the same key again would join the old record.
Tasks of an `External(…)` queue and tasks submitted by this process are left alone. **Set it only when no other
process uses the store**, a new version started before the old one has stopped included: it would cancel what that
process still has in its queues. It is off by default for that reason.
"""
function start!(ctx::App;
    queues::AbstractVector=String[],
    cleanup_enabled::Bool=true,
    cleanup_interval_hours::Real=DEFAULT_CLEANUP_INTERVAL_HOURS,
    cleanup_retain_days::Int=DEFAULT_CLEANUP_RETAIN_DAYS,
    recover_zombies::Bool=true,
    zombie_min_age::Union{Nothing, Dates.Period}=nothing,
    cancel_left_pending::Bool=false,
    key::Symbol=DEFAULT_EXTENSION_KEY,
    store::Union{Nothing, AbstractWorkerStore}=nothing,
    runtime::Union{Nothing, WorkerRuntime}=nothing,
    drain_timeout::Real=WORKER_DRAIN_TIMEOUT_SECONDS,
)
    # Checked first, so a malformed or conflicting `queues` is refused before anything is installed,
    # displaced or swept.
    queue_specs, external = _checked_queue_specs(ctx, key, store, runtime, queues)
    resolved = _start_runtime_for!(ctx, key, store, runtime, drain_timeout)

    if recover_zombies
        recover_zombie_tasks!(; runtime=resolved, zombie_min_age)
    end
    cancel_left_pending && _cancel_left_pending!(resolved)

    # Declared before its processors start: these are the names a submit may use (#324), and the
    # concurrency each one runs at (#513). An external queue gets no processor here: a consumer
    # process runs it (#514).
    queue_specs, _ = _declare_with_app!(ctx, resolved, queue_specs, external)
    for (queue_name, _) in queue_specs
        _start_queue_processor(resolved, queue_name)
    end
    _warn_stranded_external(resolved, queue_specs)

    if cleanup_enabled
        # `recover_zombies = false` turns the sweep off, periodic half included (#266) -- for a
        # scheduler started here. One already running is returned as is; see the docstring.
        start_cleanup_scheduler(; interval_hours=cleanup_interval_hours, retain_days=cleanup_retain_days,
                                zombie_min_age=recover_zombies ? zombie_min_age : nothing, runtime=resolved)
    else
        stop_cleanup_scheduler!(resolved)
    end

    return resolved
end

# The `zombie_min_age` of a `worker_startup` call: the explicit keyword, else the block's hours (#162).
# In a field of a declared type: the block's is a period or `nothing`, decided at run time, and a
# closure that captured it bare would have no inferred type, nor would `serve`'s pipeline around it.
struct _ZombieAge{P <: Union{Nothing, Dates.Period}}
    period::P
end
_zombie_age(given::Union{Nothing, Dates.Period}, _) = _ZombieAge(given)
_zombie_age(::NotGiven, ::Nothing) = _ZombieAge(nothing)
function _zombie_age(::NotGiven, settings::WorkerSettings)
    hours = settings.zombie_min_age_hours
    return _ZombieAge{Union{Nothing, Dates.Millisecond}}(
        hours === nothing ? nothing : Dates.Millisecond(round(Int, hours * 3_600_000)))
end

function startup(ctx::App;
    queues::AbstractVector=String[],
    cleanup_enabled::Bool=true,
    # `NOT_GIVEN`, so that an explicit keyword wins over `settings`, `nothing` and the default
    # included (#162).
    cleanup_interval_hours::Union{NotGiven, Real}=NOT_GIVEN,
    cleanup_retain_days::Union{NotGiven, Int}=NOT_GIVEN,
    recover_zombies::Bool=true,
    zombie_min_age::Union{NotGiven, Nothing, Dates.Period}=NOT_GIVEN,
    cancel_left_pending::Bool=false,
    key::Symbol=DEFAULT_EXTENSION_KEY,
    store::Union{Nothing, AbstractWorkerStore}=nothing,
    runtime::Union{Nothing, WorkerRuntime}=nothing,
    drain_timeout::Real=WORKER_DRAIN_TIMEOUT_SECONDS,
    log_runs::Union{Nothing, Bool}=nothing,
    settings=nothing,
)
    # Refused here, where the middleware is built, not from the startup hook once serving began.
    # Every check runs BEFORE the install below, so a refused call leaves nothing installed. A
    # negative `drain_timeout` would otherwise install fine and then throw from `uninstall!` in
    # `on_shutdown`, leaving a runtime nothing ever tears down.
    settings === nothing || settings isa WorkerSettings ||
        throw(SettingsLoader._wrong_block("worker_startup", "workers", "WorkerSettings", typeof(settings)))
    # New names, not the keywords reassigned: `on_startup` below captures them (#364).
    interval_hours = SettingsLoader._setting(cleanup_interval_hours, settings, Val(:cleanup_interval_hours),
                                             DEFAULT_CLEANUP_INTERVAL_HOURS)
    retain_days = SettingsLoader._setting(cleanup_retain_days, settings, Val(:cleanup_retain_days),
                                          DEFAULT_CLEANUP_RETAIN_DAYS)
    age = _zombie_age(zombie_min_age, settings)
    _check_zombie_min_age(age.period)
    drain_timeout >= 0 || throw(ArgumentError(
        "drain_timeout must be >= 0 (got $(drain_timeout)); 0 releases without waiting"))
    # Checked here so a malformed or conflicting declaration is refused when the middleware is
    # built, before the install below, not from `on_startup`, whose exception is only logged.
    queue_specs, external = _checked_queue_specs(ctx, key, store, runtime, queues)

    # Installed NOW, when the middleware is built, not in `on_startup` (#322), so App-first calls
    # made before `serve()` -- installing a queue authorizer on `worker_store(app)`, above all --
    # find it.
    # `_start_runtime_for!` also refuses `store` + `runtime` together here, at boot, instead of
    # from a hook whose exception is only logged. Only the INSTALL is here: the zombie sweep, the
    # queue processors and the scheduler start in `on_startup`.
    installed = _start_runtime_for!(ctx, key, store, runtime, drain_timeout)
    # `nothing` leaves alone what a runtime the caller built was built with.
    log_runs === nothing || (@atomic installed.metrics.log_runs = log_runs)
    # Declared now too, not only by `start!` in the hook (#324): a submit made before the hook
    # runs -- from an earlier startup hook, or before `serve()` -- would otherwise be refused as an
    # undeclared queue.
    # A new name, not `queue_specs` reassigned: `on_startup` below captures it, and a captured
    # variable that is assigned twice is a `Core.Box` (#364).
    declared_specs, _ = _declare_with_app!(ctx, installed, queue_specs, external)

    # Nothing refused the call, so this App uses the block: `serve` warns about one that is set and
    # not used (#162).
    settings === nothing || SettingsLoader._mark_used!(ctx, :workers)

    passthrough = function(handle::Function)
        return function(req)
            return handle(req)
        end
    end

    # A function of the age, so the call below splits on its two types instead of dispatching.
    start_with = min_age -> begin
        # `runtime = installed`, never `store = store`: the store form mints a runtime whenever
        # the slot holds a different one, and after `terminate`'s `uninstall!` the slot is empty.
        # Re-serving must put back THIS runtime, the one policy may already hang off.
        start!(ctx;
            queues=declared_specs,
            cleanup_enabled=cleanup_enabled,
            cleanup_interval_hours=interval_hours,
            cleanup_retain_days=retain_days,
            recover_zombies=recover_zombies,
            zombie_min_age=min_age,
            cancel_left_pending=cancel_left_pending,
            key=key,
            runtime=installed,
            drain_timeout=drain_timeout,
        )
        return nothing
    end
    on_startup = () -> start_with(age.period)

    on_shutdown = () -> begin
        # `terminate` runs this BEFORE it closes the listener, so this drain and
        # `serve(shutdown_timeout = …)` are consecutive, not concurrent — the two budgets add
        # into the process's worst-case exit time (#176).
        uninstall!(ctx; key, drain_timeout)
        return nothing
    end

    return LifecycleMiddleware(; middleware=passthrough, on_startup, on_shutdown)
end

"""
    scoped_task_key(task_key, owner::Owner; scope=:user) -> String

Resolve the caller-supplied `task_key` to the id a task is actually stored under.

Task ids double as deduplication keys, so their scope decides who can collide with
whom:

- `:user` (the default) prefixes the key with its owner, so two users submitting
  `"export_42"` get two independent tasks and neither can reach the other's.
- `:global` stores the key verbatim, giving system-wide deduplication. A caller who
  is not already a watcher of an existing global key is refused unless the store's
  watch authorizer allows it — see [`set_watch_authorizer!`](@ref).

`submit_task` and `submit_queued_task` return the resolved id; pass *that* to
`get_task_status` and `cancel_task` along with the [`TaskAuthority`](@ref) the call acts
under. Use this function when the return value was not kept.

Throws `ArgumentError` for an unknown `scope`, for a `task_key` with a NUL character, or when a
`:global` `task_key` contains
`$(TASK_KEY_DELIMITER)` — that would let a caller submit `"victim$(TASK_KEY_DELIMITER)report"`
globally and squat the id `victim`'s own `:user`-scoped `"report"` resolves to. Together
with the two rules [`Owner`](@ref) enforces on construction, that keeps the invariant that
**a `:user` id and a `:global` id can never be the same string**.

Why `Owner` bars both `$(TASK_KEY_DELIMITER)` *and* a trailing `:`: a `:user`-scoped
`task_key` *may* contain the delimiter, and barring it in the owner alone is not enough,
since `(":report", "alice")` and `("report", "alice:")` would both resolve to
`"alice:::report"`. That is the *only* such collision — matching
`u₁ ‖ :: ‖ k₁ == u₂ ‖ :: ‖ k₂` with neither owner containing `::` forces `u₂ == u₁ * ":"`
— so rejecting a trailing `:` closes it completely, and a colon anywhere else in an owner
(`"google:12345"`) stays legal. [`owner_of`](@ref) is the inverse those rules make total.
"""
function scoped_task_key(task_key::AbstractString, owner::Owner; scope::Symbol=:user)
    _refuse_nul(task_key, "a task_key")
    if scope === :global
        if occursin(TASK_KEY_DELIMITER, task_key)
            throw(ArgumentError(
                "a :global task_key must not contain '$TASK_KEY_DELIMITER': it would collide with the :user-scoped id namespace"))
        end
        return String(task_key)
    elseif scope !== :user
        throw(ArgumentError("scope must be :user or :global, got :$scope"))
    end

    # The owner half needs no check here, in either scope: `Owner` validated it on construction, so
    # no id is admitted that no `Owner` could later be built from.
    return string(owner.user_id, TASK_KEY_DELIMITER, task_key)
end

function _authorize_queue!(store::AbstractWorkerStore, queue_name::String, owner::Owner)
    authorizer = get_queue_authorizer(store)
    # The hook's `(queue_name, user_id)::Bool` contract is app-facing.
    if authorizer !== nothing && !(Base.invokelatest(authorizer, queue_name, owner.user_id)::Bool)
        throw(AuthorizationError("User '$(owner.user_id)' is not authorized to submit tasks to queue '$queue_name'"))
    end
    return nothing
end

# Watcher membership is what grants read and cancel rights, so joining an existing
# task the caller does not already watch is an authorization decision, not a
# bookkeeping one. Denied unless the store opts in.
function _watch_allowed(store::AbstractWorkerStore, task_key::String, watchers::Vector{String}, user_id::String)
    authorizer = get_watch_authorizer(store)
    authorizer === nothing && return false
    return Base.invokelatest(authorizer, task_key, watchers, user_id)::Bool
end

# What a caller who may not see a task is told, and what a caller asking for a task that does not
# exist is told -- ONE value for both (#323). Any difference, such as an `AuthorizationError` for a
# foreign id, lets an authenticated user probe `"<victim>::<key>"` ids (usually derived from
# resource ids, so guessable) and learn who ran what.
_not_found() = Dict{Symbol, Any}(:error => "Task not found", :status => "NOT_FOUND")

# The record `authority` may be served for `task_id`, or `nothing` -- which the callers answer with
# `_not_found()`, so "not yours" and "not there" are indistinguishable (#323).
#
# **Live first, and only if it authorizes.** Pollers read the live object for fresh progress
# without a round-trip. But that cache is per process, so a grant issued *elsewhere* is not in it --
# #96's whole motivating case is a task submitted on one node and polled from another. So a live
# object that denies is not the answer; the durable record decides.
#
# **The durable record authorizes only ITS OWN run.** The live object can be a predecessor still
# executing after a re-run replaced the record (cancellation is cooperative), and re-running a key
# resets its watcher list. Authorizing the predecessor's object against the successor's watchers
# would serve one identity's run on another identity's grant (#323). So when the runs differ, the
# durable record is what gets served; the live object is served only when it is the same run, which
# keeps a cross-process grantee's progress bar live, as #96 requires.
#
# **One durable read on every refusal path.** A missing id and a foreign id both reach the store
# exactly once and stop there, so they do not differ in ROUND-TRIPS -- a second read only on the
# "exists but not yours" path would be the same oracle, as a gross timing difference.
#
# **Authorized before it is decoded** (#565). A full read decodes the row, `result` included, so a
# foreign id with a large result would cost a decode a missing id does not: measurable over many
# probes, and a foreign row whose stored `result` no longer decodes would throw where a missing id
# answers NOT_FOUND. `_may_read_durable` refuses first where the store can tell cheaply -- the
# PormG store reads the watcher column alone -- so a refusal reads that projection and stops, for a
# foreign id and a missing one alike. A caller the id does not name pays the projection and then
# the full read: a grantee, and every reader of a `:global` task, whose id names no owner. The
# owner, whom the id alone authorizes, pays only the full read.
function _visible_record(runtime::WorkerRuntime, authority::TaskAuthority, task_id::String)
    _no_such_id(task_id) && return nothing
    live = get_active_task_info(runtime, task_id)
    live !== nothing && _is_authorized(authority, live) && return live

    _may_read_durable(runtime.store, authority, task_id) || return nothing
    # `get_task_info(store, ·)` is the DURABLE read -- no store caches live objects (#167).
    durable = get_task_info(runtime.store, task_id)
    (durable === nothing || !_is_authorized(authority, durable)) && return nothing
    return live !== nothing && live.run_id == durable.run_id ? live : durable
end

# A `watchers=` grant is authorized by the *owner* — but a `:global` task has no owner
# half in its id, and there the store's watch authorizer IS the whole access policy. Left
# ungated, any admitted watcher could hand access to an identity the authorizer explicitly
# refuses, which is transitive expansion the app never approved. So `:global` grants go
# through the same gate a direct join would.
#
# `:user`-scoped grants need no such check: the id names its owner, and an owner sharing
# their own task is exactly what the feature is for.
function _authorize_grant!(store::AbstractWorkerStore, task_key::String,
                           watchers::Vector{String}, grant::Owner)
    owner_of(task_key) === nothing || return nothing        # :user scope — owner's call
    grant.user_id in watchers && return nothing             # already admitted
    if !_watch_allowed(store, task_key, copy(watchers), grant.user_id)
        throw(AuthorizationError(
            "User '$(grant.user_id)' is not authorized to watch task '$task_key'"))
    end
    return nothing
end

# Returns the new run's `run_id` when the caller should START it, and `nothing` when the caller
# merely joined an existing one as a watcher.
#
# **This is the only place a run's identity is known for certain, because it is where the run is
# minted**, so every fence downstream carries it from here rather than re-deriving it. Both submit
# paths do: `submit_queued_task` puts it on the `QueueItem`, `submit_task` hands it to
# `_execute_task_async`.
#
# Three writes depend on that. A teardown abandoning the backlog records a terminal state
# ADDRESSED TO THE RUN that queued the item rather than to its key (#182, workers §6), and both
# execution paths check it before registering their run handles and fence their start claim on it
# (#191). Deriving any of them by re-reading the record does not work: by then the record may
# belong to a successor, so the abandon would cancel a run about to start and the start claim
# would agree with a run that is not the caller's.
#
# `queue` is the declared queue the new run will be enqueued on, or `nothing` for an async run.
# It decides which capacity the run reserves (#324) -- a slot in that queue's buffer, or one of the
# runtime's concurrent async runs -- on top of its owner's quota. Only a run that is MINTED here
# reserves; joining a live one costs nothing. The caller owns giving it back.
function _register_or_watch!(runtime::WorkerRuntime, task_key::String, owner::Owner;
                             queue_name::Union{Nothing, String}=nothing,
                             grants::AbstractVector{Owner}=Owner[],
                             queue::Union{Nothing, WorkerQueue}=nothing,
                             job_name::Union{Nothing, String}=nothing,
                             job_args::Union{Nothing, String}=nothing,
                             external::Union{Nothing, External}=nothing)
    uid = owner.user_id
    return lock_tasks(runtime, task_key) do
        # The DURABLE read, not the live-preferring one, by the rule in `get_task_info`: this is
        # a CLAIMING call -- it decides whether to build a new run and replace the record. It
        # consults only `status` and `watchers`, both of which the row carries authoritatively,
        # since `add_watcher!` writes the row first.
        task_info = get_task_info(runtime.store, task_key)

        # Gates both branches below: joining a live task grants the caller the
        # owner's read/cancel rights, and replacing a finished one destroys the
        # owner's stored result. `copy` keeps an app callback off the live list.
        #
        # There is no stale-cache re-read here, unlike the read paths: the record above already
        # IS the durable one, so a second read could only return the same answer.

        if task_info !== nothing && !_is_authorized(owner, task_info)
            if !_watch_allowed(runtime.store, task_key, copy(task_info.watchers), uid)
                throw(AuthorizationError(
                    "User '$uid' is not authorized to join or reuse task '$task_key'"))
            end
        end

        # Snapshot the watcher list ONCE, before anything is written, and show every grant the
        # same value: a hook written as `all(w -> same_org(w, uid), watchers)` must not see the list
        # change between one grant and the next, nor differ per backend because one store hands out
        # the record it mutates.
        #
        # And the value is the list the record WILL have once the submitter is in it, never an
        # empty one (#323). Against `String[]`, an `all(...)` hook is vacuously true and the
        # documented `ORG_OF[first(watchers)]` throws `BoundsError` -- a 500. Which list that is
        # follows the same status test as the branch
        # below: joining a live run keeps its watchers and adds the submitter; a new or replaced
        # record starts from the submitter alone, because `replace_task!` resets the list.
        joining = task_info !== nothing && task_info.status in (RUNNING, PENDING)
        seen = joining ? copy(task_info.watchers) : String[]
        uid in seen || push!(seen, uid)

        # Authorize every grant before applying any. Otherwise a refusal partway through
        # throws with the earlier grants already durably written — and a submit that
        # raised would still have handed out access.
        for grant in grants
            _authorize_grant!(runtime.store, task_key, seen, grant)
        end

        if joining
            # Atomic and idempotent in the store. Never compose this out of get + push! +
            # set_task! under `lock_tasks` (#88): that lock is process-local for a
            # database-backed store, so the read-modify-write is last-write-wins across processes.
            add_watcher!(runtime, task_key, uid)
            for grant in grants
                add_watcher!(runtime, task_key, grant.user_id)
            end
            return nothing
        end

        # A bound counts every record of its queue, so its count and the write it admits must
        # not interleave with another key's submit in this process. The key's stripe does not
        # cover that (#711); the admission lock does, and only on the path that counts.
        if _admission_counts(runtime, external)
            return _lock_admission(runtime.store) do
                _mint_run!(runtime, task_key, uid, grants, queue, queue_name, job_name, job_args, external)
            end
        end
        return _mint_run!(runtime, task_key, uid, grants, queue, queue_name, job_name, job_args, external)
    end
end

# Whether minting this run reads a count `_admit_external!` bounds, and so needs the admission lock.
_admission_counts(runtime::WorkerRuntime, external::Union{Nothing, External}) =
    external !== nothing && (external.max_pending !== nothing || runtime.max_runs_per_owner !== nothing)

# Mint a new run of `task_key` and publish it: `_register_or_watch!`'s replace branch, under the
# key's stripe and, when a bound counts, the admission lock. Returns the new `run_id`.
function _mint_run!(runtime::WorkerRuntime, task_key::String, uid::String, grants::AbstractVector{Owner},
                    queue::Union{Nothing, WorkerQueue}, queue_name::Union{Nothing, String},
                    job_name::Union{Nothing, String}, job_args::Union{Nothing, String},
                    external::Union{Nothing, External})
    # Re-running a finished key replaces the record and resets its watchers to the
    # resubmitter — the one place a whole record, watchers included, is written.
    # The record we are about to discard may still have a live run behind it. `run_id`
    # stops that run from writing (#108); this is the only thing that can reclaim the
    # thread it is sitting on. In-process only -- a run hosted on another node is
    # unreachable from here and will keep going until its callback returns.
    #
    # The new run reserves its capacity FIRST (#324), before the predecessor is asked to
    # stop and before the record is replaced, so a refused submit changes nothing: no record,
    # and no superseded run.
    #
    # An external run (#514) reserves nothing here: no process-local run will ever release it,
    # because a consumer process runs it. It is admitted against counts the store keeps instead.
    task_info = TaskInfo(task_key; queue_name, external = external !== nothing, job_name, job_args)
    if external === nothing
        _reserve_capacity!(runtime, queue, task_info, uid)
    else
        _admit_external!(runtime, external, something(queue_name), uid)
    end
    try
        previous = get_active_task_info(runtime, task_key)
        previous === nothing || _request_cancel!(previous, :superseded)

        push!(task_info.watchers, uid)
        for grant in grants
            grant.user_id in task_info.watchers || push!(task_info.watchers, grant.user_id)
        end
        # Through the RUNTIME: publishing a successor also evicts the run it displaced from
        # the live caches, so nothing later reads a run that no longer owns this key.
        replace_task!(runtime, task_key, task_info)
    catch
        # A store write that throws leaves no run to release it later.
        external === nothing && _release_capacity!(runtime, queue, task_info.run_id)
        rethrow()
    end
    return task_info.run_id
end

# The submit-time bounds of an external queue (#514), read from the store, because the runs they
# bound are claimed and executed by other processes and hold nothing in this one. Called under the
# key's `lock_tasks` stripe and the admission lock, where the run is about to be minted, so joining
# a live run is never refused by them; `count_external_runs` is a plain read, the one
# claim-capability method allowed there. The admission lock makes them exact against this
# process's own submits; against other processes' they are approximate: they bound the backlog
# against runaway callers (the #324 class), they are not quotas.
function _admit_external!(runtime::WorkerRuntime, placement::External, queue_name::String, uid::String)
    cap = placement.max_pending
    if cap !== nothing && count_external_runs(runtime.store, [PENDING]; queue_name) >= cap
        throw(WorkerCapacityError(:queue,
            "the external queue already holds its maximum of $cap pending runs; retry once it drains"))
    end
    quota = runtime.max_runs_per_owner
    if quota !== nothing
        # This process's own live runs of the owner, plus the external runs it submitted, wherever
        # they run -- by submitter, so a `:global` submit counts and a grant from someone else does
        # not. A consumer applies no owner limit at claim time: this is where the owner is bounded.
        held = lock(() -> Base.get(runtime.owner_runs, uid, 0), runtime.reservation_lock)
        if held + count_external_runs(runtime.store, [PENDING, RUNNING]; submitter = uid) >= quota
            throw(WorkerCapacityError(:owner, "this identity already has its maximum of $quota live tasks"))
        end
    end
    return nothing
end

# A migratable task on the `:default` pool, not `@async` (#30). `@async` creates a **sticky** task,
# pinned for life to the thread that created it -- here, a request-handling thread -- so a CPU-bound
# callback that never yields would starve every other task on that thread, including the requests
# the server's per-request spawn had scheduled there, which is exactly the stall workers exist to
# prevent. This is the model nitro-core §2 asks for and the one the server uses per request (#39).
#
# What makes migration safe is that nothing injects an exception into this task (#127):
# `schedule(…, error=true)` against a task executing on another thread aborts the process.
#
# Nothing in `src/Workers/` that runs here depends on thread affinity. Every lock is a
# `ReentrantLock`, which keys on `current_task()`, so a migrating task keeps what it holds, and
# `TaskInfo.progress` is `@atomic`. An **app** callback using the `buffers[Threads.threadid()]`
# pattern is unsound.
#
# The cost, stated plainly: a cancelled or timed-out callback that never polls `cancel_requested`
# holds one of `Threads.nthreads()` `:default`-pool slots -- the same pool serving HTTP -- until it
# returns. See the timeout warning in `docs/src/tutorial/workers.md`.
#
# `run_id` is POSITIONAL and REQUIRED, never a defaulted keyword: the unfenced call must not be
# the shorter one to write (#48, #108). It is the identity `_register_or_watch!` minted for this
# run, and it is the only thing that makes the read below this run's own.
#
# `parent` is the request the run is linked to (`submit_task(…; parent)`, #662), set on the claimed
# run object before the callback starts, so every check the run makes sees it, and cleared when the
# run ends, so a finished record does not keep the request alive.
function _execute_task_async(runtime::WorkerRuntime, task_key::String, callback::Function, options::TaskOptions, run_id::UUID,
                             parent::Union{Nothing, CancelToken} = nothing)
    # `_spawn_detached`, not `Threads.@spawn`: the run must not inherit the submitter's dynamic
    # scope, or `_claim_run!` below writes on the submitter's open PormG transaction (#209).
    task = _spawn_detached() do
        # The durable read, the #191 identity check against the CARRIED `run_id`, and the handle
        # publish, as one critical section under the key's stripe -- `_claim_run!` (`queue.jl`)
        # owns the rationale. Runs INSIDE the spawned task, because the handle it publishes is
        # `current_task()`.
        #
        # This path is DIFFERENTLY exposed to a supersede than the queued one, not simply
        # less: its window is shorter in wall-clock -- a lock release, a scheduling hand-off, and
        # on `PormGWorkerStore` a database round-trip, against a queued item that can sit in a
        # `Channel(100)` behind a long job for minutes -- but its CONSEQUENCE is worse. Where a
        # concurrency-1 queue serializes a stale item against its successor on its single
        # processor, here both runs are spawned tasks by construction, so nothing serializes them
        # and the interleaving in which one steals the other's handles is the ordinary case rather
        # than an edge. A queue with concurrency `k > 1` (#513) is in the same position, since two
        # of its processors can hold the two items at once. A concurrent `cancel_task` plus
        # re-submit needs only the key's `lock_tasks` stripe -- which is exactly why the claim
        # takes it (#191, #198).
        #
        # Every way out gives back the run's capacity reservation (#324) exactly once, except a
        # timed-out callback, which keeps it until it actually returns (`_RunHandoff`).
        task_info = try
            _claim_run!(runtime, task_key, run_id)
        catch
            _release_run!(runtime, run_id)
            rethrow()
        end
        task_info === nothing && (_release_run!(runtime, run_id); return nothing)
        # Before the start claim, so the callback's first check already sees the request (#662).
        parent === nothing || (@atomic task_info.parent = parent)
        handoff = Ref(_RunHandoff(() -> _release_run!(runtime, run_id),
                                  () -> _mark_async_abandoned!(runtime, run_id)))

        # Starting is a CLAIMED transition, never an unconditional `set_task!` (#142):
        # `_execute_queued_task` (`queue.jl`) says why.
        started = current_time_utc()

        # The handles are already published -- `_claim_run!` did it BEFORE this claim of RUNNING,
        # not after; `_execute_queued_task` says why that order matters to `recover_zombie_tasks!`.
        #
        # `try`/`finally`, so this run's handles are released on EVERY exit, including the ones no
        # terminal write covers; `_execute_queued_task` names them and what a leaked handle costs
        # (#176). Here a store exception escaping the claim below simply fails the spawned task.
        #
        # `_deregister_run!` is fenced on `run_id` and idempotent, so this is a no-op on every
        # path `_finish_task!` already covered.
        try
            # The CARRIED identity, not the one read back a moment ago -- see the matching
            # comment in `_execute_queued_task` (#191).
            if !try_transition!(runtime.store, task_key, (PENDING,), RUNNING;
                                run_id=run_id, started_at=started)
                # Cancelled, or the record moved on between the read and this CAS. The `finally`
                # hands the handles back -- fenced, so we cannot tear down a successor's (#108).
                return task_info
            end

            task_info.status = RUNNING
            task_info.started_at = started

            # The attempt loop is shared with the queued executor and a consumer process (#514).
            return _run_attempts!(runtime, task_info, callback, options, handoff)
        finally
            _deregister_run!(runtime, task_info)
            # Drop the request link once the run is over. On `InMemoryWorkerStore` the claimed run
            # object IS the stored record, kept until the retention sweep, and the token holds the
            # request's peer, which is its connection, so a finished linked run would pin one
            # connection per record. Any cause the link delivered is already settled on
            # `task_info.cancel_reason`, so `cancel_reason(task_info)` reads the same after this.
            parent === nothing || (@atomic task_info.parent = nothing)
            _handed_off(handoff[]) || _release_run!(runtime, run_id)
        end
    end

    # No handle registration here, and none may be added. The body registers `current_task()` --
    # the very same Task object -- as part of claiming its start (through `register_run!`), and it
    # may complete and deregister BEFORE this line runs: registering here would then publish a
    # finished task that nothing will ever clean up. On the early-return path above it would
    # register a handle for a run that never started. Either is a permanent leak that makes
    # `recover_zombie_tasks!` skip a later genuinely-dead run under the same key, since that sweep
    # asks only whether an entry exists.
    return task
end

"""
    submit_task(task_key, callback, owner::Owner; scope=:user, watchers=Owner[],
                options=TaskOptions(), runtime=default_runtime(), parent=nothing)
    submit_task(app, task_key, callback_or_job, owner::Owner; scope, watchers, options, key, runtime, parent)

Run `callback` on its own task and return the id it was stored under.

On an `App`, a [`Job`](@ref)`(name, args)` registered with [`register_job!`](@ref) can stand in
for the callback ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). Its arguments are
checked and encoded before anything is written, and recorded on the task as JSON.

`scope` decides how `task_key` is namespaced — see [`scoped_task_key`](@ref). The
returned id is what `get_task_status` and `cancel_task` expect; under the default
`:user` scope it is *not* the `task_key` that was passed in.

Unqueued tasks are still submissions, so the store's queue authorizer applies under
the name `$(DEFAULT_QUEUE_NAME)`.

# Granting a second identity access

`watchers` grants additional identities read, list and cancel access to the task, because
the identity that *submits* a task is not always the identity that *polls* it: a browser
may upload under a deliberately short-lived credential while the application's own backend,
holding a different long-lived one, drives the progress bar
([#96](https://github.com/PingoLee/Nitro.jl/issues/96)).

```julia
task_id = submit_task("import-42", cb, Owner("browser-client");
                      watchers = [Owner("backend-service")])
```

The grant is deliberately made **at submit time, by the owner**, rather than by a later
`add_watcher!(task_id, …)` call. Submitting is the moment the owner is already resolved and
authorized, so there is no separate authorization question to answer — and a post-hoc
public grant would be a second way to reach the watcher list, which is exactly the surface
[#19](https://github.com/PingoLee/Nitro.jl/issues/19) closed.

A granted identity gets the **same rights as the owner minus ownership**: read, list, and
**cancel**, since `cancel_task` gates on the same list. If that is more authority than you
want to hand out, do not grant it — there is no read-only grant today.

Re-running a *finished* key replaces the record and resets its watchers, so grants must be
passed again on each such resubmission. Granting an identity that is already a watcher —
including the owner — is a no-op.

# Linking a run to the request that submitted it

`parent = cancel_token(req)` makes the run stop with the request
([#662](https://github.com/PingoLee/Nitro.jl/issues/662)): once the client disconnects, the
handler's `serve(handler_timeout = …)` passes, or `terminate` begins, the run's
[`cancel_reason`](@ref cancel_reason(::TaskInfo)) reads that cause (`:client_disconnected`,
`:timeout`, `:shutdown`) at its next check, and a run that stops at a [`checkpoint!`](@ref) is
recorded `CANCELLED`. It is the shape for a handler that waits on a job it submitted:

```julia
function report(req)
    id = submit_task(app, "report", task_info -> build_report(task_info), Owner(user_id(req));
                     parent = cancel_token(req))
    return Res.json(wait_for_result(app, id))       # the client leaving stops the job too
end
```

**A request's completion never cancels a linked run.** A handler that submits a job and returns
`202` leaves it running, which is what such a handler means. Go's request context is cancelled when
the handler returns, so Go code must remember to detach work meant to outlive it
(`context.WithoutCancel`); here that is the default, and only a cause that came **before** the
response reaches the run.

The link is checked, not pushed: it is read where the run already checks its token, so a callback
that never checks never stops, as with every other cause. Joining a run already in flight under the
same key (see above) does not link it. A run every watcher shares (a `:global` key, or one with
`watchers`) stops with its submitter's request, and the others then read it `CANCELLED`: link only a
run whose result belongs to that request.
"""
function submit_task(task_key::AbstractString, callback::Function, owner::Owner; scope::Symbol=:user, watchers::AbstractVector{Owner}=Owner[], options::TaskOptions=TaskOptions(), runtime::WorkerRuntime=default_runtime(),
                     parent::Union{Nothing, CancelToken}=nothing)
    return _submit_task(runtime, task_key, _ClosureRun(callback), owner, scope, watchers, options, parent)
end

# A named job has no registry without its App (#514), so only the App-first form takes one.
submit_task(::AbstractString, ::Job, ::Owner; kwargs...) = _throw_job_needs_app("submit_task")

function submit_task(ctx::App, task_key::AbstractString, job::Job, owner::Owner; scope::Symbol=:user, watchers::AbstractVector{Owner}=Owner[], options::TaskOptions=TaskOptions(), key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing,
                     parent::Union{Nothing, CancelToken}=nothing)
    resolved = _resolve_runtime(ctx; key, runtime)
    return _submit_task(resolved, task_key, _PendingJob(_job_registry(ctx), job), owner, scope, watchers, options, parent)
end

# The body of both `submit_task` forms. `work` is resolved by `_prepare_run` AFTER the authorizer
# and the key checks, so a caller the queue authorizer refuses learns nothing about the job, and
# a named job's encoding (#514) costs nothing until the submit is allowed. It runs before the
# record is written, so a refused job writes nothing and reserves nothing.
function _submit_task(runtime::WorkerRuntime, task_key::AbstractString, work, owner::Owner,
                      scope::Symbol, watchers::AbstractVector{Owner}, options::TaskOptions,
                      parent::Union{Nothing, CancelToken})
    _authorize_queue!(runtime.store, DEFAULT_QUEUE_NAME, owner)

    key = scoped_task_key(task_key, owner; scope)
    callback, job_name, job_args = _prepare_run(work)
    # The run identity is PLUMBED here, exactly as `submit_queued_task` plumbs it onto the
    # `QueueItem`, and is needed just as much (#191). A durable read is a LOOKUP, not a fence --
    # #167 says which record to read, never that reading it authenticates the reader. And a short
    # window is no argument: it is a lock release plus a scheduling hand-off, not a buffer wait,
    # and it is unbounded under thread pressure.
    run_id = _register_or_watch!(runtime, key, owner; grants=watchers, job_name, job_args)
    if run_id !== nothing
        try
            _execute_task_async(runtime, key, callback, options, run_id, parent)
        catch
            _release_run!(runtime, run_id)   # no run was spawned to give the reservation back
            rethrow()
        end
    end
    return key
end

function submit_task(ctx::App, task_key::AbstractString, callback::Function, owner::Owner; scope::Symbol=:user, watchers::AbstractVector{Owner}=Owner[], options::TaskOptions=TaskOptions(), key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing,
                     parent::Union{Nothing, CancelToken}=nothing)
    return submit_task(task_key, callback, owner; scope, watchers, options, runtime=_resolve_runtime(ctx; key, runtime), parent)
end

"""
    submit_queued_task(queue_name, task_key, callback, owner::Owner; scope=:user,
                       watchers=Owner[], options=TaskOptions(), runtime=default_runtime(), parent=nothing)
    submit_queued_task(app, queue_name, task_key, callback_or_job, owner::Owner; scope, watchers, options, key, runtime, parent)

Queue `callback` on the declared queue `queue_name` and return the id it was stored under. On an
`App`, a [`Job`](@ref) can stand in for the callback, as on [`submit_task`](@ref); closures and
named jobs share any queue.

A queue runs at most its declared concurrency of items at once, starting them in the order they
were submitted: `start!(app; queues = ["email", "compute" => 6])` runs `"email"` strictly one at a
time and up to six `"compute"` items side by side
([#513](https://github.com/PingoLee/Nitro.jl/issues/513)). A submit past that waits in the
queue's buffer; a submit to a full buffer is refused with
`WorkerCapacityError(:queue, …)`. That bound is what makes a queue the place for CPU-bound
work, where [`submit_task`](@ref)'s runtime-wide `max_concurrent_runs` is sized for I/O.

Identical to [`submit_task`](@ref) in how `scope` namespaces `task_key` and in what the
return value is for; the difference is the queue's bound and order, and that the queue
authorizer sees the real `queue_name`.

# Linking a run to the request that submitted it

`parent = cancel_token(req)` links the item to its request exactly as on [`submit_task`](@ref)
([#906](https://github.com/PingoLee/Nitro.jl/issues/906)): once the client disconnects, the
handler's `serve(handler_timeout = …)` passes, or `terminate` begins, a running item's
[`cancel_reason`](@ref cancel_reason(::TaskInfo)) reads that cause at its next check, and a run that
stops at a [`checkpoint!`](@ref) is recorded `CANCELLED`. A request that completes cancels nothing.

```julia
function render(req)
    id = submit_queued_task(app, "compute", "render", task_info -> render_scene(task_info),
                            Owner(user_id(req)); parent = cancel_token(req))
    return Res.json(wait_for_result(app, id))       # the client leaving stops the job too
end
```

**A queued item is checked once more, when a processor takes it.** If its request has settled a
cause by then (`:client_disconnected`, `:timeout`, `:shutdown`), the item is recorded `CANCELLED`
with that reason and its callback is not called: its request has already been asked to stop, and
nothing ran. The check is the request's own, so a disconnect it does not observe (the probe runs at
most once every 10 ms per request, and a connection that died without a FIN looks alive) lets the
item start, and the run then sees the cause at its first check. An item whose request *completed*
while it waited runs as usual.

A buffered item keeps its request alive until a processor takes it, then hands the link to the run,
which drops it when it ends. A teardown abandoning the item, or a submit whose item never reached
the buffer, drops it at once. An `External(…)` queue refuses `parent` with an `ArgumentError`: its
runs execute in a consumer process, which has no request to poll.
"""
function submit_queued_task(queue_name::AbstractString, task_key::AbstractString, callback::Function, owner::Owner; scope::Symbol=:user, watchers::AbstractVector{Owner}=Owner[], options::TaskOptions=TaskOptions(), runtime::WorkerRuntime=default_runtime(),
                            parent::Union{Nothing, CancelToken}=nothing)
    return _submit_queued_task(runtime, queue_name, task_key, _ClosureRun(callback), owner, scope, watchers, options, parent)
end

submit_queued_task(::AbstractString, ::AbstractString, ::Job, ::Owner; kwargs...) =
    _throw_job_needs_app("submit_queued_task")

function submit_queued_task(ctx::App, queue_name::AbstractString, task_key::AbstractString, job::Job, owner::Owner; scope::Symbol=:user, watchers::AbstractVector{Owner}=Owner[], options::TaskOptions=TaskOptions(), key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing,
                            parent::Union{Nothing, CancelToken}=nothing)
    resolved = _resolve_runtime(ctx; key, runtime)
    return _submit_queued_task(resolved, queue_name, task_key, _PendingJob(_job_registry(ctx), job), owner, scope, watchers, options, parent)
end

# The body of both `submit_queued_task` forms; see `_submit_task`.
function _submit_queued_task(runtime::WorkerRuntime, queue_name::AbstractString, task_key::AbstractString,
                             work, owner::Owner, scope::Symbol,
                             watchers::AbstractVector{Owner}, options::TaskOptions,
                             parent::Union{Nothing, CancelToken})
    queue_id = String(queue_name)

    _authorize_queue!(runtime.store, queue_id, owner)

    key = scoped_task_key(task_key, owner; scope)

    # Only a DECLARED queue name gets a queue (#324). Minting one per name would give every name
    # a processor task that lives as long as the runtime, so a handler taking the name from request
    # data would mint one per distinct name. Checked before `_start_queue_processor`, so a refused
    # name never mints anything; after `scoped_task_key`, so a malformed key still reports as that.
    if !_queue_declared(runtime, queue_id)
        _warn_undeclared_queue(runtime, queue_id)
        throw(AuthorizationError(
            "Queue '$queue_id' is not declared on this worker runtime; declare it with " *
            "`start!(app; queues = [...])` / `worker_startup(app; queues = [...])`"))
    end

    # A declared name was checked when it was declared; this is for `allow_undeclared_queues`.
    _refuse_nul(queue_id, "a queue name")

    # An external queue (#514): the run is recorded here and executed by a consumer process, so
    # there is no queue to mint, no processor, and no item to hand over. After the declared check,
    # so a caller the authorizer refuses learns nothing about the queue.
    placement = _external_placement(runtime, queue_id)
    if placement !== nothing
        # A consumer process runs the item, far from the request, so there is nothing to poll (#906).
        parent === nothing || throw(ArgumentError(
            "queue '$queue_id' is External(…): its runs execute in a consumer process, which has no " *
            "request to poll, so a submit cannot pass `parent`. Link only a queue this process runs"))
        work isa _ClosureRun && throw(ArgumentError(
            "queue '$queue_id' is External(…): its runs execute in a consumer process, which cannot " *
            "run a closure. Register the job with `register_job!(app, name, ArgsType)` and submit " *
            "`Job(name, args)` through the App-first `submit_queued_task(app, …)`"))
        options == TaskOptions() || throw(ArgumentError(
            "queue '$queue_id' is External(…): a consumer process runs it with the queue's own " *
            "options, so a submit cannot pass `options`. Set them on the declaration, " *
            "`External(…; options = TaskOptions(…))`"))
        _, job_name, job_args = _prepare_run(work)
        _register_or_watch!(runtime, key, owner; queue_name=queue_id, grants=watchers, job_name,
                            job_args, external=placement)
        return key
    end

    callback, job_name, job_args = _prepare_run(work)

    # One lookup, not two, and BEFORE the record is written, because the new run reserves its slot
    # in THIS queue's buffer while the record is claimed (#324). A second `_get_or_create_queue`
    # could return a DIFFERENT object: `shutdown!` empties the registry, so a teardown landing
    # between the two lookups would mint a fresh queue with an open channel and no processor. The
    # `put!` would then succeed and the task would sit PENDING with nothing draining it -- a silent
    # hang in place of the loud `InvalidStateException` a closed channel raises. A teardown landing
    # while the record is written stays loud: the `put!` below hits the closed channel.
    #
    # Outside `lock_tasks`, deliberately: `queue_lock` is never taken inside a stripe (`TaskLocks`).
    # A stripe is held across store statements, so a thread waiting for `queue_lock` inside one would
    # hold up every key that hashes to it, and code that takes the two in the other order would
    # deadlock with it.
    queue = _start_queue_processor(runtime, queue_id)
    run_id = _register_or_watch!(runtime, key, owner; queue_name=queue_id, grants=watchers, queue, job_name, job_args)
    if run_id !== nothing
        item = QueueItem(key, run_id, callback, options, parent, queue_id, job_name)

        # A teardown landing between resolving the queue and handing it the item makes this
        # `put!` throw, and the record written a moment ago by `_register_or_watch!` is then
        # `PENDING` with nothing that will ever run it -- the same orphan #182 removes from the
        # buffered backlog, arriving through the one door closing the channel leaves open.
        #
        # The exception still propagates -- the caller has to learn the submission failed, which
        # is the whole argument for the loud close over a silent hang -- but the record is made
        # terminal rather than left behind.
        #
        # The `put!` itself cannot BLOCK: the slot reserved above guarantees room in the
        # buffer (#324). A full queue refuses the submit instead of parking the request here.
        try
            put!(queue.channel, item)
        catch error
            # Unconditionally, whatever went wrong: the item never reached the buffer. Nor will it
            # run, so it lets go of its request here too (#906, `QueueItem.parent`). A FULL buffer
            # never gets this far: `_register_or_watch!` refuses it before any item exists.
            @atomic item.parent = nothing
            _release_capacity!(runtime, queue, run_id)
            error isa InvalidStateException || rethrow()
            try
                _abandon_queued_item!(runtime, item) && _record_abandoned!(runtime, item)
            catch abandon_error
                # Never let bookkeeping replace the caller's exception: the `put!` failure is
                # what they must see, and a store that is also down would otherwise mask it.
                @error "Worker task orphaned by a teardown could not be recorded" exception=(loggable(abandon_error), catch_backtrace()) task_key=key
            end
            rethrow()
        end
    end
    return key
end

function submit_queued_task(ctx::App, queue_name::AbstractString, task_key::AbstractString, callback::Function, owner::Owner; scope::Symbol=:user, watchers::AbstractVector{Owner}=Owner[], options::TaskOptions=TaskOptions(), key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing,
                            parent::Union{Nothing, CancelToken}=nothing)
    return submit_queued_task(queue_name, task_key, callback, owner; scope, watchers, options, runtime=_resolve_runtime(ctx; key, runtime), parent)
end

"""
    get_task_status(task_id, authority::TaskAuthority; runtime=default_runtime()) -> Dict{Symbol, Any}

The task `task_id` as `authority` may see it.

A task that does not exist and a task `authority` may not see get the **same** answer,
`Dict(:error => "Task not found", :status => "NOT_FOUND")`, so a route should turn that into a
`404` either way ([#323](https://github.com/PingoLee/Nitro.jl/issues/323)). It never raises
`AuthorizationError`: that difference would let any authenticated user probe another user's task ids.
"""
function get_task_status(task_id::AbstractString, authority::TaskAuthority; runtime::WorkerRuntime=default_runtime())
    task_info = _visible_record(runtime, authority, String(task_id))
    task_info === nothing && return _not_found()

    return Dict{Symbol, Any}(
        :id => task_info.id,
        :owner => owner_of(task_info.id),
        :status => string(task_info.status),
        :progress => task_info.progress,
        :result => task_info.result,
        :error => task_info.error,
        :created_at => task_info.created_at,
        :started_at => task_info.started_at,
        :completed_at => task_info.completed_at,
        :watcher_count => length(task_info.watchers),
        :queue_name => task_info.queue_name,
    )
end

function get_task_status(ctx::App, task_id::AbstractString, authority::TaskAuthority; key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing)
    return get_task_status(task_id, authority; runtime=_resolve_runtime(ctx; key, runtime))
end

"""
    cancel_task(task_id, authority::TaskAuthority; runtime=default_runtime()) -> Dict{Symbol, Any}

Ask `task_id` to stop, as `authority`.

Like [`get_task_status`](@ref), a task `authority` may not see is answered exactly as a missing
one, with `:status => "NOT_FOUND"` ([#323](https://github.com/PingoLee/Nitro.jl/issues/323)).
"""
function cancel_task(task_id::AbstractString, authority::TaskAuthority; runtime::WorkerRuntime=default_runtime())
    id = String(task_id)
    cancelled = Ref{Union{Nothing, _FinishedRun}}(nothing)
    answer = lock_tasks(runtime, id) do
        # Several rounds, only for an EXTERNAL submission a consumer process claimed, released or
        # requeued between this read and the claim below (#514). Each of those publishes a new
        # run of the same submission under a fresh `run_id`, so the fenced claim loses -- and the
        # cancel the caller asked for would be lost with it, answered as a re-submit it was not.
        # Every round starts again from `_visible_record`, so it re-authorizes against the record
        # it is about to cancel. The key's stripe already orders every in-process writer of its
        # `run_id` against this, so for a submission this process runs itself there is only ever
        # one round.
        for _ in 1:_CANCEL_CLAIM_ROUNDS
            outcome = _cancel_once(runtime, authority, id, cancelled)
            outcome === nothing || return outcome
        end
        return Dict{Symbol, Any}(
            :error => "Task is being claimed by consumers faster than it can be cancelled; try again")
    end
    # The cancel wrote the final status, so it is what counts the run. Outside the stripe (`metrics.jl`).
    run = cancelled[]
    run === nothing || _record_run!(runtime, run)
    return answer
end

# How many times `cancel_task` re-reads a submission whose run changed under it (#514).
const _CANCEL_CLAIM_ROUNDS = 8

# Is `latest` a later run of the SAME submission `read` was a run of -- claimed, handed back or
# requeued -- rather than a re-submit of the key? Only an external submission gets new runs
# without a new submission, and a re-submit is a new `TaskInfo` with its own `created_at`. Gating on
# `external` keeps a submission an app runs in-process out of the retry: there a changed `run_id` is
# always a re-submit, whatever the clock resolution says.
_same_submission(read::TaskInfo, latest::TaskInfo) =
    read.external && latest.external && read.created_at == latest.created_at

# One round of `cancel_task`: its answer, or `nothing` to go round again on a newer run. A round that
# cancels leaves the run in `cancelled`, for the caller to count.
function _cancel_once(runtime::WorkerRuntime, authority::TaskAuthority, task_id::String,
                      cancelled::Base.RefValue{Union{Nothing, _FinishedRun}})
    # The record served here is the one the fenced claim below addresses: when a live
    # predecessor and a durable successor disagree, `_visible_record` hands back the run the
    # caller is authorized on, so the claim can never cancel a run on another run's grant.
    task_info = _visible_record(runtime, authority, task_id)
    task_info === nothing && return _not_found()

    if task_info.status in (COMPLETED, FAILED, CANCELLED)
        return Dict{Symbol, Any}(:error => "Task already finished with status $(task_info.status)")
    end

    # Claim the transition *before* asking anything to stop. The status precondition
    # and the write are one atomic step in the store, so a task finishing
    # concurrently — in this process or another one sharing the database — either
    # loses the race and stays cancelled, or wins it and we report the truth.
    # A read, a decision, and a full-record save under `lock_tasks` would not do (#88):
    # that lock does not span processes.
    #
    # Fencing this on `run_id` is an AUTHORIZATION rule, not merely bookkeeping.
    # `_visible_record` above decided against the watcher list of the run we read,
    # and re-running a finished key RESETS that list (`replace_task!`). Cancelling the
    # successor on the predecessor's grant would be an authorization the app never issued
    # — reachable across processes, since `lock_tasks` is process-local for a
    # database-backed store (#108).
    cancelled_at = current_time_utc()
    claimed = try_transition!(runtime.store, task_info.id, (PENDING, RUNNING), CANCELLED;
                              run_id=task_info.run_id,
                              error=_cancel_message(:user), completed_at=cancelled_at)

    if !claimed
        # DURABLE: reaching here means the row is no longer in `(PENDING, RUNNING)`, or
        # failed the run fence. A live object still reporting RUNNING would render as
        # "already finished with status RUNNING" -- a sentence the CAS above just disproved.
        latest = get_task_info(runtime.store, task_info.id)
        latest === nothing && return _not_found()
        if latest.run_id != task_info.run_id
            # A consumer took, gave back or lost the claim since we read it (#514): still the
            # run the caller asked to cancel, as far as they can tell. Go round again.
            _same_submission(task_info, latest) && return nothing
            # Distinguished on purpose: reporting the successor's status here would say
            # "Task already finished with status PENDING", which is nonsense.
            return Dict{Symbol, Any}(
                :error => "Task was re-submitted; the run you asked to cancel has already ended")
        end
        return Dict{Symbol, Any}(:error => "Task already finished with status $(latest.status)")
    end

    # Ask the callback to stop, through its token. Never `schedule(worker_task,
    # InterruptException(), error=true)`: that does not check whether the task is running, and
    # injecting into a task executing on another thread aborts the process in
    # `jl_finish_task` (#127).
    #
    # `get_active_task_info`, NOT `get_task_info(runtime, ·)`: the latter falls back to the
    # store's record, which for a database-backed store is a throwaway object the callback
    # does not hold, so the write would be a silent no-op. The `run_id` guard keeps the
    # request off a successor run (#108).
    #
    # Nothing is deregistered here: the callback keeps going until it polls the token.
    # Leaving the handles in place keeps `get_active_task` honest for
    # `recover_zombie_tasks!` and keeps `get_task_info(runtime, ·)` serving live progress
    # for a task that is still producing it. `_finish_task!` tears them down whether or
    # not it wins its CAS, so nothing leaks.
    live = get_active_task_info(runtime, task_info.id)
    here = live !== nothing && live.run_id == task_info.run_id
    # The live object, when there is one: the run can have started since `task_info` was read.
    cancelled[] = here ? _finished(live, CANCELLED, _run_seconds(live), :user) :
                         _finished(task_info, CANCELLED, nothing, :user)
    if here
        # AFTER the durable claim above, which is why that write renders `:user` directly
        # rather than reading the token back. The two can legitimately disagree: if a drain
        # had already asked (`:shutdown`) without claiming anything, this CAS loses and the
        # token keeps `:shutdown` while the record says "Cancelled by user". Both are true of
        # what they describe -- the token says who asked FIRST, the record says who CLAIMED
        # it -- and the claim is the half an operator reads.
        _request_cancel!(live, :user)

        # Mirror the claim onto the live record. This is a REQUIREMENT, because the live object
        # stays registered: `PormGWorkerStore.try_transition!` writes only the database row,
        # while `_visible_record` and `get_task_info(runtime, ·)` serve the live object -- so
        # without this `get_task_status` would keep reporting RUNNING for a cancelled task
        # until its callback returned. `InMemoryWorkerStore` needs no mirror, because its CAS
        # mutates the very object the registry holds, so leaving this out would make the two
        # backends disagree.
        #
        # It also makes a callback's own `task_info.status == CANCELLED` poll work under PormG.
        live.status = CANCELLED
        live.error = _cancel_message(:user)
        live.completed_at = cancelled_at
    end

    return Dict{Symbol, Any}(:status => "Task cancelled")
end

function cancel_task(ctx::App, task_id::AbstractString, authority::TaskAuthority; key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing)
    return cancel_task(task_id, authority; runtime=_resolve_runtime(ctx; key, runtime))
end

const _TERMINAL_STATUSES = (COMPLETED, FAILED, CANCELLED)

"""
    release_task!(task_id, ::System; runtime=default_runtime()) -> Dict{Symbol, Any}

Delete a **finished** task's record now, so the next submitter of its key starts fresh instead
of being refused. Returns `Dict(:status => "Task released")`, or a dict with `:error`.

This is how an administrator reclaims a squatted `:global` key
([#323](https://github.com/PingoLee/Nitro.jl/issues/323)). A `:global` id has no owner half, so
the first submitter of a predictable key (`"warm-price-cache"`, `"report-2026-09-25"`) becomes
its only watcher, and until retention deletes the record, 7 days after it finished by default,
every other user is refused unless a watch authorizer lets them in. **Derive `:global` keys from
system data, never from request input**, and use this when one is squatted anyway.

**Admin only: it takes `System()`, and an `Owner` is a `MethodError`**, like
[`get_queue_status`](@ref). Deleting a finished record discards its result, which is the owner's.

A task that has not finished is refused. Cancel it first. The delete is fenced on the run it
inspected ([`try_delete_task!`](@ref Nitro.Workers.try_delete_task!)), so if another process
re-runs the key in between, its fresh record survives and this reports what it found instead.

A run of the released key that is still executing in this process (a cancelled callback that
has not returned yet) keeps its live handle until it returns, and a reader in this process may
still be served that run meanwhile. Its terminal write finds no record and stores nothing.
"""
function release_task!(task_id::AbstractString, ::System; runtime::WorkerRuntime=default_runtime())
    id = String(task_id)
    _no_such_id(id) && return _not_found()
    return lock_tasks(runtime, id) do
        # The DURABLE read: this decides whether to destroy a record, which is a claiming call
        # (workers §2), and the live object may be a predecessor of what the row now holds.
        task_info = get_task_info(runtime.store, id)
        task_info === nothing && return _not_found()

        if !(task_info.status in _TERMINAL_STATUSES)
            return Dict{Symbol, Any}(
                :error => "Task is still $(task_info.status); cancel it before releasing it")
        end

        # Fenced on the run this call inspected, so a successor published by another process in
        # the meantime (`lock_tasks` does not span processes) is not deleted -- it would never run.
        if !try_delete_task!(runtime.store, id, _TERMINAL_STATUSES; run_id=task_info.run_id)
            latest = get_task_info(runtime.store, id)
            latest === nothing && return _not_found()
            return Dict{Symbol, Any}(
                :error => "Task changed while it was being released; it is now $(latest.status)")
        end
        return Dict{Symbol, Any}(:status => "Task released")
    end
end

function release_task!(ctx::App, task_id::AbstractString, authority::System; key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing)
    return release_task!(task_id, authority; runtime=_resolve_runtime(ctx; key, runtime))
end

"""
    get_all_tasks(authority, status=nothing; runtime=default_runtime(), after=nothing, limit=nothing)
        -> Vector{Dict{Symbol, Any}}

The tasks `authority` may see, optionally only those in `status`, sorted by `:created_at`.

Pass `limit` to read a large listing a page at a time instead of materializing it whole
([#237](https://github.com/PingoLee/Nitro.jl/issues/237)). A paged result is ordered by `:id`,
**not** by `:created_at`, because the page boundary is a cursor on the id. Pass the last entry's
`:id` as `after` to get the next page. A page shorter than `limit` is the last one.

```julia
page = get_all_tasks(System(); limit = 500)
while !isempty(page)
    foreach(handle, page)
    length(page) < 500 && break
    page = get_all_tasks(System(); limit = 500, after = last(page)[:id])
end
```

An empty result always means "no tasks": a store that cannot be read **throws**, paged or not
([#267](https://github.com/PingoLee/Nitro.jl/issues/267)). A persistent store may leave out a
record it can no longer decode, and it logs that record's id when it does.
"""
function get_all_tasks(authority::TaskAuthority, filter_status::Union{Nothing, TaskStatus}=nothing;
                       runtime::WorkerRuntime=default_runtime(),
                       after::Union{Nothing, String}=nothing, limit::Union{Nothing, Int}=nothing)
    paged = _check_page(after, limit)
    tasks = Dict{Symbol, Any}[_listed(t) for t in get_all_tasks(runtime, authority; status=filter_status, after, limit)]
    # A page keeps the store's id order. Re-sorting it here would be wrong twice: by
    # `created_at` it breaks the "last `:id` is the cursor" rule, and even by id a Julia sort need
    # not agree with the collation the database paged under.
    paged || sort!(tasks, by=task -> task[:created_at])
    return tasks
end

_listed(task_info::TaskInfo) = Dict{Symbol, Any}(
    :id => task_info.id,
    :owner => owner_of(task_info.id),
    :status => string(task_info.status),
    :progress => task_info.progress,
    :watcher_count => length(task_info.watchers),
    :created_at => task_info.created_at,
    :started_at => task_info.started_at,
    :queue_name => task_info.queue_name,
)

function get_all_tasks(ctx::App, authority::TaskAuthority, filter_status::Union{Nothing, TaskStatus}=nothing;
                       key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing,
                       after::Union{Nothing, String}=nothing, limit::Union{Nothing, Int}=nothing)
    return get_all_tasks(authority, filter_status; runtime=_resolve_runtime(ctx; key, runtime), after, limit)
end

function cleanup_old_tasks(days::Int=7; runtime::WorkerRuntime=default_runtime())
    return cleanup_tasks!(runtime.store, days)
end

function cleanup_old_tasks(ctx::App, days::Int=7; key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing)
    return cleanup_old_tasks(days; runtime=_resolve_runtime(ctx; key, runtime))
end

"""
    get_queue_status(queue_name, ::System; runtime=default_runtime()) -> Dict{Symbol, Any}

Queue-wide introspection: depth, whether its processors are running, its concurrency, the ids
it is executing, and the ids of everything pending on `queue_name`.

`:current_tasks` is a `Vector{String}` with one entry per busy processor, so at most
`:concurrency` of them.

**This is an admin surface, and it takes `System()` only.** Queue depth and `:current_tasks`
are global facts about a queue, not facts about any one user, and `:pending_tasks`
enumerates ids that carry their owner in the `"<owner>::<key>"` prefix
([#19](https://github.com/PingoLee/Nitro.jl/issues/19)). Handing it an `Owner` and filtering the id
list would produce something that *looks* user-scoped while still reporting another
tenant's queue depth, which is the shape [#87](https://github.com/PingoLee/Nitro.jl/issues/87)
exists to stop. An `Owner` is a `MethodError` here on purpose.

Mount it behind the same authorization you would put in front of Sidekiq Web, Oban Web or
a Hangfire dashboard — all-or-nothing, and not on a user-facing route. If you want to show
a user *their* place in a queue, build that from `get_all_tasks(Owner(uid), PENDING)`,
which reports only what they may see.

`:pending_tasks` is read from the store, so a store that cannot be read makes this **throw**
rather than report an empty queue ([#267](https://github.com/PingoLee/Nitro.jl/issues/267)).
It loads every waiting task to list the ids. [`admin_routes`](@ref)' `GET /queues/<name>` counts
them in the store instead.

The waiting ids are read first and the executing ones second, and an id found in both is reported
as executing. So a task that starts between the two reads is not missing from the answer. One that
is submitted, or that finishes, between them may or may not be in it.

An `External(…)` queue ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)) is answered from
the store alone, with the same keys plus `:external => true`: `:current_tasks` are its runs a
consumer holds (`RUNNING`), `:running` is whether there is one, and `:concurrency` is `nothing`,
because each consumer process sets its own.
"""
function get_queue_status(queue_name::AbstractString, ::System; runtime::WorkerRuntime=default_runtime())
    # An external queue (#514) has no queue object here: its state is the store's. Read outside
    # `queue_lock`, since every answer below comes from the store.
    name = String(queue_name)
    _external_placement(runtime, name) === nothing || return _external_queue_status(runtime, name)

    queue = _queue_object(runtime, name)
    queue === nothing && return Dict{Symbol, Any}(:error => "Queue not found")

    # The store first and the executing ids second, in that order: a processor puts an id in
    # `current_tasks` before it claims the record `RUNNING`, so a task that starts between the two
    # reads is in the second one. The other order would lose it from both.
    waiting = String[task.id for task in get_all_tasks(runtime, System(); status=PENDING, queue_name=name)]
    executing = _executing_now(runtime, queue)
    current_tasks = executing.ids
    pending_tasks = isempty(current_tasks) ? waiting : filter!(!in(current_tasks), waiting)
    processing = !isempty(current_tasks)
    return Dict{Symbol, Any}(
        :queue_name => name,
        :running => executing.running,
        :concurrency => queue.concurrency,
        :current_tasks => current_tasks,
        :pending_count => executing.buffered,
        :pending_tasks => pending_tasks,
        :status_text => processing ? "Processing" : (isempty(pending_tasks) ? "Idle" : "Queued"),
        :total_load => length(pending_tasks) + length(current_tasks),
    )
end

# `queue_lock` is what a submit to any queue takes, so neither of these holds it across a store call.
_queue_object(runtime::WorkerRuntime, name::String) =
    lock(() -> Base.get(get_worker_queues(runtime), name, nothing), get_queue_lock(runtime))

# What this process is doing for `queue`: the ids it executes, whether a processor is alive, and how
# many items its buffer holds.
_executing_now(runtime::WorkerRuntime, queue::WorkerQueue) = lock(get_queue_lock(runtime)) do
    (; ids = copy(queue.current_tasks), running = any(t -> !istaskdone(t), queue.processors),
       buffered = Base.n_avail(queue.channel))
end

function _external_queue_status(runtime::WorkerRuntime, name::String)
    listed(status) = [task.id for task in get_all_tasks(runtime, System(); status, queue_name=name)
                      if task.external]
    pending_tasks = listed(PENDING)
    current_tasks = listed(RUNNING)
    processing = !isempty(current_tasks)
    return Dict{Symbol, Any}(
        :queue_name => name,
        :external => true,
        :running => processing,
        :concurrency => nothing,
        :current_tasks => current_tasks,
        :pending_count => length(pending_tasks),
        :pending_tasks => pending_tasks,
        :status_text => processing ? "Processing" : (isempty(pending_tasks) ? "Idle" : "Queued"),
        :total_load => length(pending_tasks) + length(current_tasks),
    )
end

function get_queue_status(ctx::App, queue_name::AbstractString, authority::System; key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing)
    return get_queue_status(queue_name, authority; runtime=_resolve_runtime(ctx; key, runtime))
end

"""
    RuntimeStatus

What [`runtime_status`](@ref) answers: how loaded this process's worker runtime is.

- `queues::Vector{@NamedTuple{queue::String, concurrency::Int}}`: the queues that run in this
  process, declared or opened by a submission, sorted by name.
- `external_queues::Vector{String}`: the names of the [`External`](@ref) queues, sorted. A consumer
  process runs them, and each one sets its own concurrency.
- `max_concurrent_runs::Union{Nothing, Int}`: the runtime's limit, or `nothing` for none.
- `counted_runs::Int`: the runs that limit counts, which are `submit_task` runs and abandoned ones.
  At `max_concurrent_runs`, `submit_task` answers a `WorkerCapacityError`. A queue's own runs are not
  in it.
- `active_runs::Int`: the runs in progress, queued and unqueued. A run waiting in a queue is not one.
- `abandoned_runs::Int`: callbacks still running after their run ended at its deadline. **Each one
  holds a thread until it returns**, and Nitro cannot stop it. They are not in `active_runs`. When
  the abandoned callbacks of queued runs alone reach `max_concurrent_runs`, the queues stop starting
  work.
- `cleanup_scheduler_running::Bool`: whether finished tasks are being retired
  ([`start_cleanup_scheduler`](@ref)).

It holds no task id, owner or argument.
"""
struct RuntimeStatus
    queues::Vector{@NamedTuple{queue::String, concurrency::Int}}
    external_queues::Vector{String}
    max_concurrent_runs::Union{Nothing, Int}
    counted_runs::Int
    active_runs::Int
    abandoned_runs::Int
    cleanup_scheduler_running::Bool
end

"""
    runtime_status(app, ::System; key=:workers, runtime=nothing) -> RuntimeStatus
    runtime_status(::System; runtime=default_runtime()) -> RuntimeStatus

Which queues this process has, and how full its worker runtime is, as a [`RuntimeStatus`](@ref)
([#1100](https://github.com/PingoLee/Nitro.jl/issues/1100)).

**It never reads the store.** It costs a few short locks, so a health check can call it on every
probe, and it answers while the database is down. The other side of that: it says nothing about the
backlog, which is in the store. Use [`queue_depth`](@ref) for that.

It takes `System()` only: these are facts about the process, not about one user, and an `Owner` is a
`MethodError`. It describes **this process**: another web process, or a consumer, has its own
runtime. In a process that runs [`consume!`](@ref), `abandoned_runs` does not count the consumer's
own timed-out callbacks.

The numbers are read one after another, not at one instant, so under load they can disagree by a run
that started or ended in between.

Throws a `WorkerUnavailableError` (a `503`) when the app has no runtime installed.
"""
function runtime_status(::System; runtime::WorkerRuntime=default_runtime())
    # Three locks, one after another and never nested: `reservation_lock` is a leaf, and nothing
    # orders `queue_lock` against `active_lock`. No store call, app code or log in any of them.
    queues, external = lock(runtime.queue_lock) do
        found = Dict{String, Int}(runtime.declared_queues)
        # An undeclared queue (`allow_undeclared_queues`) exists only as its queue object.
        for (name, queue) in runtime.worker_queues
            found[name] = queue.concurrency
        end
        return found, collect(String, keys(runtime.external_queues))
    end
    counted, abandoned = lock(runtime.reservation_lock) do
        n = count(entry -> entry.kind === :abandoned || entry.kind === :async_abandoned,
                  values(runtime.reservations))
        return runtime.async_runs[], n
    end
    active = lock(() -> length(runtime.active_tasks), runtime.active_lock)
    scheduler = runtime.cleanup_scheduler[]
    return RuntimeStatus(
        [(; queue = name, concurrency = queues[name]) for name in sort!(collect(String, keys(queues)))],
        sort!(external), runtime.max_concurrent_runs, counted, active, abandoned,
        scheduler !== nothing && !istaskdone(scheduler.task))
end

runtime_status(ctx::App, authority::System; key::Symbol=DEFAULT_EXTENSION_KEY,
               runtime::Union{Nothing, WorkerRuntime}=nothing) =
    runtime_status(authority; runtime=_resolve_runtime(ctx; key, runtime))

"""
    queue_metrics(app, ::System; key=:workers, runtime=nothing) -> Vector{QueueMetrics}
    queue_metrics(::System; runtime=default_runtime()) -> Vector{QueueMetrics}

What this process's finished runs added up to, per queue, as [`QueueMetrics`](@ref) rows sorted by
name ([#10](https://github.com/PingoLee/Nitro.jl/issues/10)): how many completed, failed and were
cancelled, and how long they waited and ran.

- **The numbers start at zero with the process**, and each process has its own. They are counters: a
  monitoring system sums them over processes and takes rates.
- **It never reads the store**, so it answers while the database is down. The backlog is in the
  store, and is not here: see [`queue_depth`](@ref).
- It takes `System()` only: these are facts about the process, not about one user.

A run is counted once, by the process that recorded its final status, whatever its retries. So a run
a consumer process finishes is counted in the consumer, and is not in the web process's rows. A
consumer has no route to read them by; `log_runs = true` on [`consume!`](@ref) writes a line per run.

Every declared queue has a row from the start. The runs of [`submit_task`](@ref) are the row
`"$(_SUBMIT_TASK_RUNS)"`. At most $(_MAX_UNDECLARED_ROWS) undeclared queues get a row, and the runs of the rest are
the row `"$(_OTHER_QUEUES)"`, with those whose queue is not known.

There is no wait or run time for a run that never started, and no run time for one that ran in
another process. No row holds a task id, an owner, an argument, a result or an error.

Throws a `WorkerUnavailableError` (a `503`) when the app has no runtime installed.
"""
function queue_metrics(::System; runtime::WorkerRuntime=default_runtime())
    m = runtime.metrics
    return lock(m.lock) do
        QueueMetrics[_snapshot(name, m.rows[name]) for name in sort!(collect(String, keys(m.rows)))]
    end
end

queue_metrics(ctx::App, authority::System; key::Symbol=DEFAULT_EXTENSION_KEY,
              runtime::Union{Nothing, WorkerRuntime}=nothing) =
    queue_metrics(authority; runtime=_resolve_runtime(ctx; key, runtime))

"""
    QueueDepth

One row of [`queue_depth`](@ref).

- `queue::String`: the queue's name.
- `external::Bool`: whether it is an [`External`](@ref) queue, which consumer processes run.
- `pending::Int`: tasks waiting to start.
- `running::Int`: tasks the store records as running, in any process. [`admin_routes`](@ref) answers
  `executing` for one queue, which for a queue of this process is only the runs in it.
- `oldest_pending_at::Union{Nothing, DateTime}`: when the task waiting longest was submitted, in UTC, or
  `nothing` when none waits.
"""
struct QueueDepth
    queue::String
    external::Bool
    pending::Int
    running::Int
    oldest_pending_at::Union{Nothing, DateTime}
end

"""
    queue_depth(app, ::System; key=:workers, runtime=nothing) -> Vector{QueueDepth}
    queue_depth(::System; runtime=default_runtime()) -> Vector{QueueDepth}

How much waits and runs in each queue this runtime knows, as [`QueueDepth`](@ref) rows sorted by name
([#10](https://github.com/PingoLee/Nitro.jl/issues/10)): the declared queues, the ones a submission
opened, and the [`External`](@ref) ones.

- **It reads the store on every call**, a few counts per queue, unlike [`queue_metrics`](@ref) and
  [`runtime_status`](@ref). Call it as often as a monitoring system scrapes, not on every request.
- **A store that cannot be read makes it throw.** It never reports a zero it did not count.
- The numbers are the store's, so every process that shares it gets the same ones for a queue. Report
  them from one process, or take the maximum and not the sum.
- For an external queue only the tasks submitted to its consumers count, as in [`admin_routes`](@ref).
- The runs of [`submit_task`](@ref) have no queue, and are not here.

`pending` is read before `running`, so a task that starts in between is in both. It takes `System()`
only: a queue's depth is about every user's tasks, and an `Owner` is a `MethodError`.

Throws a `WorkerUnavailableError` (a `503`) when the app has no runtime installed.
"""
function queue_depth(::System; runtime::WorkerRuntime=default_runtime())
    known = runtime_status(System(); runtime)
    names = sort!(vcat(String[q.queue for q in known.queues], known.external_queues))
    return QueueDepth[_queue_depth(runtime, name) for name in names]
end

queue_depth(ctx::App, authority::System; key::Symbol=DEFAULT_EXTENSION_KEY,
            runtime::Union{Nothing, WorkerRuntime}=nothing) =
    queue_depth(authority; runtime=_resolve_runtime(ctx; key, runtime))

# Which records count for a queue, for `queue_depth` and the admin routes alike. An external queue's
# are the ones a consumer can claim; a queue of this process counts every record under its name.
function _queue_depth(runtime::WorkerRuntime, name::String)
    external = _external_placement(runtime, name) !== nothing
    b = queue_backlog(runtime.store, name; external = external ? true : nothing)
    return QueueDepth(name, external, b.pending, b.running, b.oldest_pending)
end

"""
    start_cleanup_scheduler(; interval_hours=24, retain_days=7, zombie_min_age=nothing,
                            runtime=default_runtime()) -> CleanupScheduler

Start the runtime's background housekeeping. Every `interval_hours` it retires finished tasks
older than `retain_days` (`cleanup_old_tasks`).

With `zombie_min_age` set, each tick first re-runs the bounded zombie sweep
([`recover_zombie_tasks!`](@ref) with that bound), so a claim the boot sweep deferred as too
recent is recovered once it ages past the window, instead of waiting for a later boot
([#266](https://github.com/PingoLee/Nitro.jl/issues/266)). With `nothing`, the default, the tick
does not sweep zombies at all: an unbounded sweep on a timer would mark another process's live
runs `FAILED` on every tick. [`start!`](@ref) passes its own `zombie_min_age` here when
`recover_zombies` is on.

The two sweeps fail independently. A throw costs that sweep one tick, never the other sweep and
never the scheduler. Each logs at `@info` only when it did something.

The scheduler runs on the `:default` thread pool and, between ticks, waits once rather than
polling ([#369](https://github.com/PingoLee/Nitro.jl/issues/369)). While Julia has an
interactive thread, the default for `julia` and `julia -t auto` since 1.12, a Ctrl-C at the
REPL therefore reaches `serve` and not this task. Under `julia -t 1` every task shares one thread,
and under `julia -t N,0` thread 1 is a default thread, so it can land here. The scheduler then
logs a warning and stops normally, rather than dying with an unhandled error or swallowing that
press and every later one. Retention is off until the scheduler is started again.

The bound works by age alone, so choose it as you would for the boot sweep: longer than any task
legitimately runs. `Second(0)` passes validation but bounds nothing, which on a timer is exactly
the unbounded periodic sweep described above.

The zombie sweep runs while requests are being served. It locks one task at a time, for its
verdict on that task, so submissions and runs of other tasks do not wait for the scan
([#711](https://github.com/PingoLee/Nitro.jl/issues/711)). Each tick re-reads every `RUNNING`
record, including other processes' live runs, which it counts `too_recent` and leaves alone. At
the daily default that cost is negligible; a short `interval_hours` pays it on every tick.

Idempotent while a scheduler is running: a second call returns the running one, and its
arguments, `zombie_min_age` included, are ignored. Stop it with `stop_cleanup_scheduler!`
first to change them.
"""
function start_cleanup_scheduler(; interval_hours::Real=24, retain_days::Int=7,
                                 zombie_min_age::Union{Nothing, Dates.Period}=nothing,
                                 runtime::WorkerRuntime=default_runtime())
    # Refused at the call, not from inside the loop, where a throw would only be logged per tick.
    _check_zombie_min_age(zombie_min_age)
    scheduler_ref = get_cleanup_scheduler(runtime)
    existing = scheduler_ref[]
    if !isnothing(existing) && !istaskdone(existing.task)
        return existing
    end

    stop_signal = Channel{Nothing}(1)
    wake = Base.Event(true)
    interval_seconds = max(interval_hours * 3600, 0.01)
    # `_spawn_detached` -- the `:default` pool, NOT sticky -- and that placement is what keeps a
    # Ctrl-C away (#369), more than the wait below is. With `exit_on_sigint(false)` (every REPL)
    # Julia throws SIGINT into whichever task PARKED LAST on thread 1, and under the default layout
    # (since 1.12) thread 1 is the interactive thread, which a `:default`-pool task never runs on.
    # Probed on 1.12.7: a sticky task parked there takes the interrupt even when it does not poll,
    # the moment it is the last to park; a `:default`-pool one never does. Do not pin it on the
    # argument that it "runs no user code": its sweep is `cleanup_tasks!` on a caller-supplied
    # store, a database DELETE for `PormGWorkerStore`, which is exactly the shape
    # src/middleware/janitor.jl refuses to pin to a request thread. Nothing injects into this task
    # (#127), so migrating it is free.
    #
    # Idle, it is parked in ONE `wait(wake)` per tick, woken once by the tick's `Timer` or by
    # `stop_cleanup_scheduler!`. Not `timedwait`, which POLLS at its 0.1s default -- 864,000
    # wake-ups a day for a daily job, each one re-parking it. The `Timer` callback inherits this
    # task's non-stickiness and pool (`Timer(cb, t)` copies the creator's `sticky`), so it is off
    # thread 1 as well. It is stopped by closing `stop_signal` and notifying `wake`, never by an
    # interrupt.
    #
    # It stays hand-rolled rather than going through `_janitor` (src/middleware/janitor.jl) on
    # purpose: it is channel-signalled and waited-on (`stop_cleanup_scheduler!` joins it, with no
    # deadline), which is the second shape #190 explicitly refused to fold into that helper. What
    # it must share with that helper's callers is the discipline (#195):
    #
    #   * `errormonitor`, because nothing waits on this task until teardown. Without it a throw
    #     that escapes the loop is stored in the `Task` and surfaces HOURS later, out of the
    #     teardown's `wait` (#193) -- causally unrelated-looking to the 03:00 fault that actually
    #     killed the sweep.
    #   * the `try` INSIDE the `while`. `cleanup_old_tasks` is `cleanup_tasks!` on a
    #     caller-supplied store -- for `PormGWorkerStore` a database DELETE -- so a connection
    #     blip, a lock timeout or a migration running against the table all throw. A throw must
    #     cost one tick, never the scheduler: this is the component whose entire job is bounding
    #     the task table, and with the `try` hoisted out (or absent) one transient error leaves
    #     rows accumulating for the life of the process (#169, #190).
    #   * detached, not a bare `Threads.@spawn` (#209). The scheduler is started from `start!`,
    #     which an app may well call inside its own bootstrap transaction, and it then issues a
    #     store DELETE on every tick for the life of the process. The inherited dynamic scope is
    #     dropped.
    task = errormonitor(_spawn_detached() do
        _cleanup_scheduler_loop(runtime, stop_signal, wake, interval_seconds, retain_days, zombie_min_age)
    end)

    scheduler = CleanupScheduler(task, stop_signal, wake)
    scheduler_ref[] = scheduler
    return scheduler
end

# The scheduler's loop, named for the reason `_janitor_loop` is (src/middleware/janitor.jl): the
# placement of its `try`s and of its interrupt handler is the whole point, and a named function
# keeps them readable and lets a test drive the loop without going through the spawn.
#
# ── An interrupt that lands here anyway (#369) ──
#
# Only reachable when there IS no interactive thread (`julia -t 1`, `julia -t N,0`): then thread 1
# runs background tasks too, and whichever parked on it last takes the Ctrl-C. The answer is to
# STOP, say so, and return normally. Each alternative was ruled out:
#
#   * Rethrow: the task dies with an `Unhandled Task ERROR`, `serve` keeps
#     running, and teardown logs "already died". The interrupt reaches nobody who can act on it.
#   * Swallow and keep looping: the loop re-parks, is the last task to park again, and takes the
#     NEXT Ctrl-C too -- probed, three presses in a row were all eaten and the main task never saw
#     one. Ctrl-C could then never stop the server.
#   * Forward it to the task blocked in `serve`: that is `schedule(t, exc; error=true)`, the
#     injection #127 forbids because it aborts the process when `t` is running on another thread,
#     and a runtime does not know which `App`'s serve task, if any, it belongs to.
#
# Ending the task means it is no longer parked anywhere, so the next press goes elsewhere.
# Retention stops until the scheduler is started again, and the `@warn` says so. The per-tick
# `rethrow` guards below stay: they route an interrupt that lands INSIDE a sweep to this same
# handler.
function _cleanup_scheduler_loop(runtime::WorkerRuntime, stop_signal::Channel{Nothing},
                                 wake::Base.Event, interval_seconds::Real, retain_days::Int,
                                 zombie_min_age::Union{Nothing, Dates.Period})
    try
        while true
            timer = Timer(_ -> notify(wake), interval_seconds)
            try
                # Closed counts as stopped. Checked before parking: a stop that landed during the
                # previous sweep has already set `wake`, so this `wait` would return at once
                # anyway -- checking first just skips the round trip.
                isopen(stop_signal) && wait(wake)
            finally
                close(timer)
            end
            isopen(stop_signal) || break
            # Zombies FIRST, and in a `try` of their own (#266). A failed write is logged and
            # absorbed inside the periodic sweep; this `try` is the backstop for anything else, so
            # a failed sweep costs this tick's sweep and never the retention pass below, which is
            # the scheduler's original job. First, because a
            # record it fails carries a fresh `completed_at` and so is never retired on the same
            # tick either way; the order is only about which failure the log reports first.
            #
            # Gated on a bound, never unconditional: see the docstring. Each verdict takes its key's
            # `lock_tasks` stripe, as the boot sweep does, and this runtime's own runs are spared by
            # `get_active_task`, because `_claim_run!` publishes a run's handle under that stripe
            # before its RUNNING claim.
            if zombie_min_age !== nothing
                try
                    _recover_zombie_tasks!(runtime, zombie_min_age, ZOMBIE_SWEEP_BATCH; periodic=true)
                catch e
                    e isa InterruptException && rethrow()
                    @error "Nitro.Workers: periodic zombie sweep failed" exception=(loggable(e), catch_backtrace())
                end
            end
            # Expired leases next, in their own `try` too (#514): the fallback adjudicator for an
            # external queue whose last consumer is gone, since each consumer also runs it on its
            # own heartbeat. Only this runtime's external queues, and a no-op on a runtime with none.
            try
                _requeue_expired_tick!(runtime)
            catch e
                e isa InterruptException && rethrow()
                @error "Nitro.Workers: periodic lease adjudication failed" exception=(loggable(e), catch_backtrace())
            end
            try
                deleted = cleanup_old_tasks(retain_days; runtime=runtime)
                # A success line too (#238), so a quiet log means "nothing to retire" rather than
                # "never ran". It is `@info` only when the tick did something: the default cadence
                # is daily, but the interval is caller-supplied, and an unconditional line at a short
                # interval is noise. The boot-time zombie sweep is the one that logs
                # unconditionally -- it runs once, in the window where silence cost an incident.
                # Its periodic re-run above follows this rule, not that one.
                if deleted isa Integer && deleted > 0
                    @info "Nitro.Workers: task retention sweep complete" deleted retain_days
                else
                    @debug "Nitro.Workers: task retention sweep complete" deleted retain_days
                end
            catch e
                # Rethrow guard, per the idiom in src/utilities/misc.jl and
                # src/middleware/janitor.jl: a catch-all that eats `InterruptException` makes
                # Ctrl-C during a sweep a no-op.
                e isa InterruptException && rethrow()
                @error "Nitro.Workers: task retention sweep failed" exception=(loggable(e), catch_backtrace())
            end
        end
    catch e
        e isa InterruptException || rethrow()
        @warn "Nitro.Workers: an interrupt (Ctrl-C) reached the task retention scheduler " *
              "instead of the server. The scheduler has stopped, so finished tasks are not " *
              "retired until it is started again. Press Ctrl-C again to stop the server. Outside " *
              "a REPL, that press can end the process without running its shutdown hooks."
    end
    return nothing
end

# `requeue_expired!`, with the runs it failed counted (#10): this process wrote their final status. In
# a `finally`, because a sweep that throws half-way has already failed the runs before that.
function _requeue_and_record!(runtime::WorkerRuntime, now::DateTime; policies::AbstractDict{String, LeasePolicy},
                              on_unknown_queue::Symbol = :fail)
    failed = _ExpiredRun[]
    try
        return _requeue_expired_runs!(failed, runtime.store, now; policies, on_unknown_queue)
    finally
        for r in failed
            _record_run!(runtime, _FinishedRun(r.queue, r.job_name, r.run_id, FAILED, r.wait, nothing, :none, :none))
        end
    end
end

# One `requeue_expired!` over this runtime's external queues, logged like the retention pass:
# `@info` only when it adjudicated something. It throws on a read failure; the caller's `try` owns
# that, as it does for the other two passes. `:skip`, not the consumer's fail-closed `:fail`: a
# queue this runtime does not declare may be another app's on the same store, or one a newer
# deploy added, so its expired runs are left to the consumers that declare it.
function _requeue_expired_tick!(runtime::WorkerRuntime)
    policies = _external_policies(runtime)
    (isempty(policies) || !supports_claims(runtime.store)) && return nothing
    tally = _requeue_and_record!(runtime, current_time_utc(); policies, on_unknown_queue = :skip)
    if tally.requeued + tally.failed > 0
        @info "Nitro.Workers: expired leases adjudicated" requeued = tally.requeued failed = tally.failed unknown_queue = tally.unknown_queue lost_race = tally.lost_race
    else
        @debug "Nitro.Workers: expired leases adjudicated" requeued = tally.requeued failed = tally.failed unknown_queue = tally.unknown_queue lost_race = tally.lost_race
    end
    return tally
end

function start_cleanup_scheduler(ctx::App; interval_hours::Real=24, retain_days::Int=7,
                                 zombie_min_age::Union{Nothing, Dates.Period}=nothing,
                                 key::Symbol=DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime}=nothing)
    return start_cleanup_scheduler(; interval_hours, retain_days, zombie_min_age, runtime=_resolve_runtime(ctx; key, runtime))
end

function stop_cleanup_scheduler!(scheduler::CleanupScheduler)
    # `close`, not `put!`. Nothing ever `take!`s this signal -- the scheduler only checks `isopen`
    # on it -- so a `Channel(1)` that already holds the token would block the next `put!` forever,
    # and an `isopen && !isready` guard is a check-then-act that two concurrent teardowns can both
    # pass (`uninstall!` and `reset_runtime!` both reach here through `shutdown!`). Closing is
    # idempotent and needs no guard, and so is the `notify`.
    #
    # Close THEN notify, in that order: the loop re-checks `isopen` after every wake, so the
    # notify only has to get it out of `wait` once the close is already visible (#369). A notify
    # that arrives before the loop parks is held by the autoreset `Event`, not lost.
    close(scheduler.stop_signal)
    notify(scheduler.wake)
    # `wait` on a task that has already FAILED rethrows its exception as a `TaskFailedException`,
    # and it must not escape (#193): `shutdown!` calls this first, ahead of the queue close, the
    # #182 backlog abandon and the #176 drain, so a scheduler that had died at 03:00 would make the
    # 17:00 teardown throw, skip the entire drain, and leave the slot populated for the next
    # `start_cleanup_scheduler` to respawn over a runtime that was never torn down. The loop does
    # not die from a sweep failure (#195), so this is a backstop. Only `TaskFailedException` is
    # caught -- it is the one that means "the task was already dead". An `InterruptException`
    # delivered to the WAITING task is not that, and still propagates.
    try
        wait(scheduler.task)
    catch e
        e isa TaskFailedException || rethrow()
        @error "Nitro.Workers: the retention scheduler had already died; teardown continues" exception=(loggable(e), catch_backtrace())
    end
    return nothing
end

function stop_cleanup_scheduler!(runtime::WorkerRuntime=default_runtime())
    scheduler_ref = get_cleanup_scheduler(runtime)
    scheduler = scheduler_ref[]
    if !isnothing(scheduler)
        stop_cleanup_scheduler!(scheduler)
        scheduler_ref[] = nothing
    end
    return nothing
end
