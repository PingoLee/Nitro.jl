# The `task_events` streams open now (#11). `lock` is a leaf: no store or app code runs under it.
mutable struct _TaskStreams
    const lock::ReentrantLock
    open::Int
    const by_owner::Dict{String, Int}    # the owners with a stream open, and nobody else
end
_TaskStreams() = _TaskStreams(ReentrantLock(), 0, Dict{String, Int}())

# One live run in `WorkerRuntime.reservations`. The task's key and job name are what a teardown needs to
# record a run that has not started (#1210): such a run is in no other table.
struct _Reservation
    owner::String
    kind::Symbol
    task_id::String
    job_name::Union{Nothing, String}
end
_Reservation(r::_Reservation, kind::Symbol) = _Reservation(r.owner, kind, r.task_id, r.job_name)

"""
    WorkerRuntime(store::AbstractWorkerStore; max_concurrent_runs=64, max_runs_per_owner=nothing,
                  allow_undeclared_queues=false, log_runs=false, max_task_streams=1000,
                  max_task_streams_per_owner=100, queues=String[])

The live half of the worker subsystem: the declared queues and their processor `Task`s, the
cleanup scheduler, and the process-local handles for runs executing **right now**.

# Limits ([#324](https://github.com/PingoLee/Nitro.jl/issues/324))

Worker runs execute on the `:default` thread pool, the same pool that serves HTTP, so an
unbounded runtime lets one caller take the server down by submitting fresh keys. Each limit
refuses a submission **before anything is written**, with a [`WorkerCapacityError`](@ref):

- `max_concurrent_runs` (default `64`): async runs (`submit_task`) in flight at once, runtime-wide.
  Past it, `:runtime`, a `503`. `nothing` removes the cap. **It is an I/O-shaped number**: 64
  callbacks that mostly wait on a database or an HTTP call cost little, but 64 that compute fill
  every `:default` thread many times over, and request handlers run on those threads too. Put
  CPU-bound work on a queue with a concurrency instead (below). A run counts until its callback
  actually returns, including one abandoned by `TaskOptions(timeout=…)`, because it still holds a
  thread. A **queued** callback abandoned by its deadline counts too. When abandoned queued
  callbacks alone fill the cap, the queues hold their next item rather than start another beside
  them; ordinary async load never holds a queue.
- **A queue's concurrency** ([#513](https://github.com/PingoLee/Nitro.jl/issues/513)):
  `queues = ["email", "compute" => 6]` runs at most six `"compute"` items at once, and a bare name
  means one at a time. That is the bulkhead for CPU-bound jobs (Sidekiq's per-queue concurrency,
  River's `MaxWorkers`): the class never takes more than `k` threads, except for callbacks a deadline
  abandoned (below), which hold their thread until they return, and which a `checkpoint!` makes stop.
  A queue's running items
  count toward `max_runs_per_owner` but **not** toward `max_concurrent_runs`. Counting them there
  would let async load stall every queue, and an async callback that waits on an item it queued
  would deadlock at the cap. A submit past `k` waits in the queue's buffer.
- `max_runs_per_owner` (default `nothing`, off): one owner's live runs across both submit paths,
  queued or executing. Past it, `:owner`, a `429`. It counts this runtime's runs only; it is not
  a deployment-wide quota.
- Every queue refuses a submit once its buffer is full (`:queue`, a `503`), rather than blocking
  the submitting request in `put!`.
- **Queue names must be declared**: here through `queues`, or through `start!(…; queues)` /
  `worker_startup(app; queues)`. A submit to any other name is an `AuthorizationError` (a `403`)
  unless `allow_undeclared_queues = true`, which runs an undeclared name at concurrency 1. Each
  queue name mints its processor tasks for the life of the runtime, so accepting any name would let
  a handler that takes the name from request data mint one per name. Declaring a name twice with two
  different concurrencies is an `ArgumentError`; a queue's concurrency is fixed once declared.

- `max_task_streams` (default `1000`): how many [`task_events`](@ref) streams may be open at once. Past
  it, a `503`. `0` refuses them all.
- `max_task_streams_per_owner` (default `100`): how many of those one [`Owner`](@ref) may have, so one
  user cannot take every place. Past it, a `429`; `nothing` removes the limit. `System()` has none. The
  default is far above a person with several tabs: a closed tab can keep its place for about 30 s, so
  reloading a page counts more than once.

The declared set bounds which processors this runtime will run. It is a resource bound, not
authorization: who may submit to a declared queue is still the store's queue authorizer.

# Seeing what ran

[`queue_metrics`](@ref) counts the finished runs and their times. `log_runs = true`
([#10](https://github.com/PingoLee/Nitro.jl/issues/10)) also writes one `@info` line for each run this
process finishes: the queue, the job name, the final status, the wait and the run time in seconds, why
it was cancelled, the type of the exception that failed it, and its `run_id`. It holds no task id,
owner, argument, result or error text.

The limits are fixed at construction. `default_runtime()`'s are the defaults above, so an app that
needs other values builds its own runtime and passes it as `worker_startup(app; runtime = …)`.

An [`AbstractWorkerStore`](@ref) owns none of this, only the durable records
([#167](https://github.com/PingoLee/Nitro.jl/issues/167)). A storage backend therefore cannot leak
a scheduler or a processor by forgetting a teardown method
([#29](https://github.com/PingoLee/Nitro.jl/issues/29)), because it never owns any.

That is the split Sidekiq draws between its `Launcher` and Redis, and Go's River between
`river.Client` and `riverpgxv5`. The dividing question is:

> The store is asked **"what does the record say?"**. The runtime is asked **"what is this process
> doing right now?"**.

# One store may back several runtimes

Two `App`s sharing one `PormGWorkerStore` get their own queues and scheduler each, and
`uninstall!` on one cannot stop the other's processors. That is the reason lifecycle belongs to an
object rather than to the store or to a process-wide singleton — the application-context model
`CONTRIBUTING.md` (*Design lineage*) names as the tiebreaker.

Policy stays on the store: the queue and watch authorizers and the error redactor are about the
data and the tenant, so two runtimes over one store correctly share one security posture.

# Fields

| Field | What it holds |
|---|---|
| `store` | The backend. Concrete via the type parameter, so store calls stay statically dispatched |
| `worker_queues` / `queue_lock` | `WorkerQueue` per queue name, each owning a `Channel` and up to its concurrency of processor `Task`s |
| `cleanup_scheduler` | The retention sweep, or `nothing` |
| `active_tasks` / `active_task_infos` / `active_lock` | Process-local run handles. Keyed by task id, but each entry describes one **run**. [`shutdown!`](@ref) drains against these and keeps whatever outlives the wait (#176) |
| `max_concurrent_runs` / `max_runs_per_owner` / `allow_undeclared_queues` | The limits above, fixed at construction |
| `declared_queues` / `initial_queues` / `warned_queues` | The queue names a submit may use and each one's concurrency (under `queue_lock`), the constructor's declarations, which `reset_runtime!` restores, and the undeclared names already logged (bounded) |
| `reservations` / `owner_runs` / `async_runs` / `abandoned_runs` / `reservation_lock` | One entry per live run, keyed by `run_id` and tagged `:async`, `:async_abandoned`, `:queued` or `:abandoned`, and the counts the limits read. `reservation_lock` is a leaf: nothing else is locked, and no store or app code runs, while it is held |
| `abandoned_released` | A `Threads.Condition` on `reservation_lock` that a queue processor holding an item parks on while abandoned callbacks fill the cap, notified by whatever can end that hold (#568) |

`active_task_infos` is the live-`TaskInfo` cache, and it lives here for **both** backends, as one
mechanism: "the live object" and "the record" are different things, even on `InMemoryWorkerStore`,
where they happen to be the same object. There the identity holds because a run registers the very
object it read from the store, which *is* `store.task_registry[id]`, not because one read is an
alias for the other.
"""
struct WorkerRuntime{S <: AbstractWorkerStore}
    store::S

    worker_queues::Dict{String, WorkerQueue}
    queue_lock::ReentrantLock

    cleanup_scheduler::Ref{Union{Nothing, CleanupScheduler}}

    active_tasks::Dict{String, Task}
    active_task_infos::Dict{String, TaskInfo}
    active_lock::ReentrantLock

    # #324. Plain fields, one type parameter: `DEFAULT_RUNTIME` stays concretely typed.
    max_concurrent_runs::Union{Nothing, Int}
    max_runs_per_owner::Union{Nothing, Int}
    allow_undeclared_queues::Bool
    initial_queues::Vector{Pair{String, Int}}
    declared_queues::Dict{String, Int}               # name => concurrency (#513)
    external_queues::Dict{String, External}          # name => placement in a consumer process (#514)
    warned_queues::Set{String}                       # undeclared names already warned about

    # By `run_id`. `kind` is `:async` (a `submit_task` run), `:queued` (a queued
    # item, queued or executing), or `:abandoned` (a queued callback its deadline gave up on,
    # still holding a thread). `:async_abandoned` is the same for a `submit_task` run: it changes no
    # count, since that run is in `async_runs` already, and only `runtime_status` reads it (#1100).
    reservations::Dict{UUID, _Reservation}
    owner_runs::Dict{String, Int}
    async_runs::Base.RefValue{Int}       # :async + :abandoned -- what `max_concurrent_runs` admits against
    abandoned_runs::Base.RefValue{Int}   # :abandoned alone -- what holds the queues
    reservation_lock::ReentrantLock
    abandoned_released::Threads.Condition   # on `reservation_lock`; see `_await_unsaturated`

    metrics::_RunMetrics                 # what `queue_metrics` answers, and `log_runs` (#10)
    max_task_streams::Int
    max_task_streams_per_owner::Union{Nothing, Int}
    task_streams::_TaskStreams

    function WorkerRuntime(store::S;
                           max_concurrent_runs::Union{Nothing, Integer} = 64,
                           max_runs_per_owner::Union{Nothing, Integer} = nothing,
                           allow_undeclared_queues::Bool = false,
                           log_runs::Bool = false,
                           max_task_streams::Integer = 1000,
                           max_task_streams_per_owner::Union{Nothing, Integer} = 100,
                           queues::AbstractVector = String[]) where {S <: AbstractWorkerStore}
        for (name, value) in ((:max_concurrent_runs, max_concurrent_runs), (:max_runs_per_owner, max_runs_per_owner))
            value === nothing || value >= 1 ||
                throw(ArgumentError("`$name` must be at least 1 or `nothing`, got $value"))
        end
        max_task_streams >= 0 || throw(ArgumentError("`max_task_streams` must not be negative, got $max_task_streams"))
        max_task_streams_per_owner === nothing || max_task_streams_per_owner >= 0 || throw(ArgumentError(
            "`max_task_streams_per_owner` must not be negative, got $max_task_streams_per_owner"))
        initial = _queue_specs(queues)
        reservation_lock = ReentrantLock()
        return new{S}(
            store,
            Dict{String, WorkerQueue}(),
            ReentrantLock(),
            Ref{Union{Nothing, CleanupScheduler}}(nothing),
            Dict{String, Task}(),
            Dict{String, TaskInfo}(),
            ReentrantLock(),
            max_concurrent_runs === nothing ? nothing : Int(max_concurrent_runs),
            max_runs_per_owner === nothing ? nothing : Int(max_runs_per_owner),
            allow_undeclared_queues,
            initial,
            Dict{String, Int}(initial),
            Dict{String, External}(),
            Set{String}(),
            Dict{UUID, _Reservation}(),
            Dict{String, Int}(),
            Ref(0),
            Ref(0),
            reservation_lock,
            Threads.Condition(reservation_lock),
            _RunMetrics(first.(initial), log_runs),
            Int(max_task_streams),
            max_task_streams_per_owner === nothing ? nothing : Int(max_task_streams_per_owner),
            _TaskStreams(),
        )
    end
end

# ============================================================================
# Capacity (#324)
# ============================================================================

# One `queues` entry, normalized: a bare name is concurrency 1, `name => k` is concurrency `k`
# (#513). Configuration, not the request path, so the loose element type is fine here; it is
# narrowed to `Pair{String, Int}` before anything stores it.
_queue_spec(name::AbstractString) = _queue_spec(name => 1)
function _queue_spec(spec::Pair)
    name, k = spec
    name isa AbstractString || throw(ArgumentError(
        "a queue declaration is a name or `name => concurrency`; got a $(typeof(name)) name in $(repr(spec))"))
    _refuse_nul(name, "a queue name")
    k isa External && throw(ArgumentError(
        "queue \"$name\" is `External(…)`: declare it with `declare_queues!(app, [...])`, in the " *
        "setup function both the web process and the consumer call, not here"))
    k isa Integer && !(k isa Bool) || throw(ArgumentError(
        "queue \"$name\": the concurrency must be an integer, got $(repr(k))"))
    k >= 1 || throw(ArgumentError("queue \"$name\": the concurrency must be at least 1, got $k"))
    return String(name) => Int(k)
end
_queue_spec(other) = throw(ArgumentError(
    "a queue declaration is a name or `name => concurrency`, like `[\"email\", \"compute\" => 4]`; " *
    "got $(repr(other))"))

# The whole `queues` list, normalized, with a name listed twice under two concurrencies refused.
# The same name twice with one concurrency is harmless, and is kept once.
function _queue_specs(queues::AbstractVector)
    specs = Pair{String, Int}[]
    seen = Dict{String, Int}()
    for entry in queues
        name, k = _queue_spec(entry)
        previous = Base.get(seen, name, nothing)
        if previous === nothing
            seen[name] = k
            push!(specs, name => k)
        elseif previous != k
            throw(ArgumentError("queue \"$name\" is declared twice, with concurrency $previous and $k"))
        end
    end
    return specs
end

# `declare_queues!`'s list (#514): the in-process declarations, normalized as `_queue_specs` does,
# and the `name => External(…)` placements beside them. A name is one or the other, and the same
# name twice must carry the same setting, exactly as for a concurrency.
function _placement_specs(queues::AbstractVector)
    in_process = Any[]
    external = Pair{String, External}[]
    for entry in queues
        if entry isa Pair && last(entry) isa External
            name = first(entry)
            name isa AbstractString && !isempty(name) || throw(ArgumentError(
                "an External(…) queue needs a non-empty name; got $(repr(name))"))
            _refuse_nul(name, "a queue name")
            placement = last(entry)
            i = findfirst(p -> first(p) == name, external)
            if i === nothing
                push!(external, String(name) => placement)
            elseif last(external[i]) != placement
                throw(ArgumentError("queue \"$name\" is declared twice, with two different External(…) settings"))
            end
        else
            push!(in_process, entry)
        end
    end
    specs = _queue_specs(in_process)
    for (name, _) in specs
        any(p -> first(p) == name, external) && throw(ArgumentError(
            "queue \"$name\" is declared both in-process and External(…); a queue runs in one place"))
    end
    return specs, external
end

# Declare queue names a submit may use, with their concurrency or their external placement.
# `start!(…; queues)` and `startup` call it; the second one does so when the middleware is BUILT,
# so the startup window cannot refuse a declared queue.
#
# Re-declaring a name with ANOTHER setting is refused rather than applied: a queue's processors
# may already be running at the old `k`, and `startup` declares the same list twice (at build time
# and again from `on_startup`), so the only consistent rule is that a declaration is fixed once made.
# Every name is checked before any is written, so a refused call declares nothing.
_declare_queues!(runtime::WorkerRuntime, queues::AbstractVector) =
    _declare_queues!(runtime, _placement_specs(queues)...)

function _declare_queues!(runtime::WorkerRuntime, specs::Vector{Pair{String, Int}},
                          external::Vector{Pair{String, External}})
    lock(runtime.queue_lock) do
        _check_queue_declarations_locked(runtime, specs, external)
        for (name, k) in specs
            runtime.declared_queues[name] = k
        end
        for (name, placement) in external
            runtime.external_queues[name] = placement
        end
    end
    _seed_metrics!(runtime.metrics, first.(specs))
    _seed_metrics!(runtime.metrics, first.(external))
    return runtime
end

# Refuse `specs` if any name already has another concurrency on `runtime`: in its declarations, or
# in a live queue. The second case is a queue minted UNDECLARED (`allow_undeclared_queues`, which
# runs at 1) that a later `start!` declares at another `k` -- recording the new `k` would leave a
# declaration the running queue silently ignores. `start!` and `startup` also call this BEFORE they
# install a runtime, so a refused declaration neither installs one nor displaces the old one.
function _check_queue_declarations(runtime::WorkerRuntime, specs::Vector{Pair{String, Int}},
                                   external::Vector{Pair{String, External}} = Pair{String, External}[])
    lock(() -> _check_queue_declarations_locked(runtime, specs, external), runtime.queue_lock)
    return nothing
end

function _check_queue_declarations_locked(runtime::WorkerRuntime, specs::Vector{Pair{String, Int}},
                                          external::Vector{Pair{String, External}} = Pair{String, External}[])
    for (name, placement) in external
        (haskey(runtime.declared_queues, name) || haskey(runtime.worker_queues, name)) && throw(ArgumentError(
            "queue \"$name\" already runs in-process on this runtime; it cannot be declared External(…)"))
        declared = Base.get(runtime.external_queues, name, placement)
        declared == placement || throw(ArgumentError(
            "queue \"$name\" is already declared External(…) on this runtime with other settings; " *
            "it cannot be re-declared with $placement"))
    end
    for (name, k) in specs
        haskey(runtime.external_queues, name) && throw(ArgumentError(
            "queue \"$name\" is already declared External(…) on this runtime; it cannot also run in-process"))
        declared = Base.get(runtime.declared_queues, name, k)
        declared == k || throw(ArgumentError(
            "queue \"$name\" is already declared on this runtime with concurrency $declared; " *
            "it cannot be re-declared with $k"))
        live = Base.get(runtime.worker_queues, name, nothing)
        live === nothing || live.concurrency == k || throw(ArgumentError(
            "queue \"$name\" is already running on this runtime with concurrency " *
            "$(live.concurrency) (it was first used undeclared); it cannot be declared with $k"))
    end
    return nothing
end

# The concurrency a submit to `name` runs at, or `nothing` when the name may not be used.
# `allow_undeclared_queues` runs an undeclared name one at a time.
function _declared_concurrency(runtime::WorkerRuntime, name::String)
    k = lock(() -> Base.get(runtime.declared_queues, name, nothing), runtime.queue_lock)
    k === nothing && runtime.allow_undeclared_queues && return 1
    return k
end

# The `External(…)` placement of `name`, or `nothing` when it runs in-process or is undeclared.
_external_placement(runtime::WorkerRuntime, name::String) =
    lock(() -> Base.get(runtime.external_queues, name, nothing), runtime.queue_lock)

# The lease policy of every external queue, which `requeue_expired!` adjudicates leases by.
_external_policies(runtime::WorkerRuntime) = lock(runtime.queue_lock) do
    Dict{String, LeasePolicy}(name => p.policy for (name, p) in runtime.external_queues)
end

_queue_declared(runtime::WorkerRuntime, name::String) =
    _external_placement(runtime, name) !== nothing || _declared_concurrency(runtime, name) !== nothing

const _UNDECLARED_QUEUE_WARNINGS = 16

# A refused undeclared queue is logged ONCE per name, at `@warn`, for at most
# `_UNDECLARED_QUEUE_WARNINGS` names per runtime. The refusal itself is an `AuthorizationError`,
# whose 403 is logged at `@debug` without its message, and an undeclared name is usually a
# deployment mistake (an app that relied on queues being minted on first use) that would
# otherwise surface as 403s nothing logs. Bounded because the name can come from request data;
# truncated and `repr`-escaped for the same reason.
function _warn_undeclared_queue(runtime::WorkerRuntime, name::String)
    fresh = lock(runtime.queue_lock) do
        name in runtime.warned_queues && return false
        length(runtime.warned_queues) >= _UNDECLARED_QUEUE_WARNINGS && return false
        push!(runtime.warned_queues, name)
        return true
    end
    fresh && @warn "Nitro.Workers: refused a submit to an undeclared queue; declare it in " *
                   "`worker_startup(app; queues = [...])`, or build the runtime with " *
                   "`allow_undeclared_queues = true`" queue = repr(first(name, 64))
    return nothing
end

# A slot in `queue`'s buffer, as a compare-and-set loop on its counter -- no lock, because the
# caller holds a `lock_tasks` stripe, and `queue_lock` is never taken inside one (`TaskLocks`).
function _reserve_queue_slot!(queue::WorkerQueue)
    while true
        n = @atomic queue.reserved
        n >= queue.capacity && return false
        (@atomicreplace queue.reserved n => n + 1).success && return true
    end
end

# Floored at zero: a hand-made `put!` (tests do it, white-box) takes a slot nobody reserved, and a
# counter driven negative would let the next submissions reserve more than the buffer holds.
function _release_queue_slot!(queue::WorkerQueue)
    while true
        n = @atomic queue.reserved
        n <= 0 && return nothing
        (@atomicreplace queue.reserved n => n - 1).success && return nothing
    end
end

# Count run `run_id` against the runtime's limits, or throw `WorkerCapacityError` having counted
# nothing. `reservation_lock` is a LEAF: no store call, no app hook, no log inside it.
function _reserve_run!(runtime::WorkerRuntime, task_info::TaskInfo, owner::String, async::Bool)
    lock(runtime.reservation_lock) do
        cap = runtime.max_concurrent_runs
        if async && cap !== nothing && runtime.async_runs[] >= cap
            throw(WorkerCapacityError(:runtime,
                "the worker runtime is already running its maximum of $cap concurrent tasks"))
        end
        held = Base.get(runtime.owner_runs, owner, 0)
        quota = runtime.max_runs_per_owner
        if quota !== nothing && held >= quota
            throw(WorkerCapacityError(:owner, "this identity already has its maximum of $quota live tasks"))
        end
        runtime.reservations[task_info.run_id] =
            _Reservation(owner, async ? :async : :queued, task_info.id, task_info.job_name)
        runtime.owner_runs[owner] = held + 1
        async && (runtime.async_runs[] += 1)
    end
    return nothing
end

# Give back what `_reserve_run!` counted for `run_id`. IDEMPOTENT by construction: every count moves
# only by popping the run's own entry, so a second release -- or a release after `reset_runtime!`
# cleared the table -- finds nothing and changes nothing.
function _release_run!(runtime::WorkerRuntime, run_id::UUID)
    lock(runtime.reservation_lock) do
        entry = pop!(runtime.reservations, run_id, nothing)
        entry === nothing && return false
        owner, kind = entry.owner, entry.kind
        left = runtime.owner_runs[owner] - 1
        left <= 0 ? delete!(runtime.owner_runs, owner) : (runtime.owner_runs[owner] = left)
        kind === :queued || (runtime.async_runs[] -= 1)
        if kind === :abandoned
            runtime.abandoned_runs[] -= 1
            notify(runtime.abandoned_released)
        end
        return true
    end
end

# The reservation for a run about to be minted, in the order that keeps a refusal side-effect free:
# the queue slot (atomics only) first, then the owner and runtime counts, and the queue slot is
# handed back if those refuse. `queue === nothing` is the async path.
function _reserve_capacity!(runtime::WorkerRuntime, queue::Union{Nothing, WorkerQueue},
                            task_info::TaskInfo, owner::String)
    if queue !== nothing && !_reserve_queue_slot!(queue)
        throw(WorkerCapacityError(:queue, "the queue is full; retry once it drains"))
    end
    try
        _reserve_run!(runtime, task_info, owner, queue === nothing)
    catch
        queue === nothing || _release_queue_slot!(queue)
        rethrow()
    end
    return nothing
end

# A queued run abandoned by its deadline keeps a thread until its callback returns, so from
# then on it counts against `max_concurrent_runs` like an async run (`:queued -> :abandoned`), and
# `_release_run!` gives both counts back with the owner's when the callback returns. A no-op if the
# reservation is already gone (the callback returned first) or is not a queued one.
function _count_abandoned!(runtime::WorkerRuntime, run_id::UUID)
    lock(runtime.reservation_lock) do
        entry = Base.get(runtime.reservations, run_id, nothing)
        (entry === nothing || entry.kind !== :queued) && return nothing
        runtime.reservations[run_id] = _Reservation(entry, :abandoned)
        runtime.async_runs[] += 1
        runtime.abandoned_runs[] += 1
        return nothing
    end
    return nothing
end

# The same moment for a `submit_task` run (#1100): it holds its `async_runs` slot until the callback
# returns whatever the tag, so only the tag changes. It must not become `:abandoned`: that count is
# what holds the queues, and async load never does (`_abandoned_saturated`).
function _mark_async_abandoned!(runtime::WorkerRuntime, run_id::UUID)
    lock(runtime.reservation_lock) do
        entry = Base.get(runtime.reservations, run_id, nothing)
        (entry === nothing || entry.kind !== :async) && return nothing
        runtime.reservations[run_id] = _Reservation(entry, :async_abandoned)
        return nothing
    end
    return nothing
end

# Whether the queue processors must hold their next item: when abandoned QUEUED callbacks
# alone fill the runtime cap. Deliberately not the total async load. Keyed on that, one owner filling
# the async slots would stall every tenant's queues, and async callbacks that wait on a queued item
# they submitted would deadlock outright at the cap: queues run independently of async load. This
# bounds only what a queue itself piles up: one abandoned callback per deadline, which nothing else
# would stop.
function _abandoned_saturated(runtime::WorkerRuntime)
    cap = runtime.max_concurrent_runs
    cap === nothing && return false
    return lock(() -> runtime.abandoned_runs[] >= cap, runtime.reservation_lock)
end

# Park a queue processor until `_abandoned_saturated` clears or `queue` starts draining (#568). It
# parks rather than polls, since an abandoned callback can keep its thread for as long as it
# likes. Every write that can end the wait notifies `abandoned_released` under
# `reservation_lock`: an abandoned run's release (`_release_run!`), a reset, and a teardown, which
# sets `draining` first. `draining` is atomic and not under the lock, so it is re-read under the
# lock on every wake; a teardown that set it after that read notifies only once it can take the
# lock, which is after this task is already parked.
function _await_unsaturated(runtime::WorkerRuntime, queue::WorkerQueue)
    cap = runtime.max_concurrent_runs
    cap === nothing && return nothing
    lock(runtime.reservation_lock) do
        while runtime.abandoned_runs[] >= cap && !(@atomic queue.draining)
            wait(runtime.abandoned_released)
        end
    end
    return nothing
end

function _release_capacity!(runtime::WorkerRuntime, queue::Union{Nothing, WorkerQueue}, run_id::UUID)
    queue === nothing || _release_queue_slot!(queue)
    _release_run!(runtime, run_id)
    return nothing
end

"""
    worker_store(runtime::WorkerRuntime) -> AbstractWorkerStore

The backend this runtime reads and writes records through.
"""
worker_store(runtime::WorkerRuntime) = runtime.store

get_worker_queues(runtime::WorkerRuntime) = runtime.worker_queues
get_queue_lock(runtime::WorkerRuntime) = runtime.queue_lock
get_cleanup_scheduler(runtime::WorkerRuntime) = runtime.cleanup_scheduler

# The task locks are the STORE's, so two runtimes over one store contend on the same stripe and
# `_register_or_watch!` stays mutually exclusive per key (#711).
lock_tasks(callback::Function, runtime::WorkerRuntime, task_id::String) =
    lock_tasks(callback, runtime.store, task_id)

# ============================================================================
# Process-local run handles
# ============================================================================

function get_active_task(runtime::WorkerRuntime, task_id::String)
    lock(runtime.active_lock) do
        return Base.get(runtime.active_tasks, task_id, nothing)
    end
end

"""
    register_run!(runtime::WorkerRuntime, task_id::String, task_info::TaskInfo, task::Task) -> Bool

Publish a run's live `TaskInfo` **and** its `Task` handle as one atomic step — **unless the slot
already holds a different run**, in which case nothing is written and the return is `false`.

The two must not be published separately, and the reason is `_deregister_run!`: it decides
whose handles it may drop by comparing `run_id` on the *info*, so the info is the fence's only
oracle. A run that had published its handle but not yet its oracle would be invisible to the fence,
and a predecessor finishing in that window would delete the **successor's** handle — which
`recover_zombie_tasks!` reads as death, marking a genuinely running task `FAILED` (#167). That is
the #108 defect the fence exists to prevent, arriving through the back door.

Ordering the two writes correctly would also prevent it, but only by convention, and the window is
not observable from outside the runtime — so a test cannot hold the convention in place. Publishing
both under one `active_lock` makes "a handle never exists without its info" structural instead, and
`_deregister_run!`'s `live === nothing` branch sound by construction rather than by inspection.

# A compare-and-set, not an assignment (#198)

The same fence has a second precondition: the info in the slot must be the run that currently
owns the key, or `_deregister_run!` matching on it proves nothing. An unconditional assignment
cannot keep that true. A run that verified its ownership (#191) and was then superseded before it
published would overwrite the successor's live entries with its own, and its `finally` would then
delete them on a fence that now matches — leaving a genuinely-running job with no handle, which
the zombie sweep marks `FAILED` and `cancel_task` can no longer reach.

So this refuses to publish over a foreign `run_id`. Re-publishing one's **own** run is allowed and
idempotent; an empty slot accepts anything. The refusal is a *guard*: what rules the case out is
`_claim_run!` (`src/Workers/queue.jl`), which performs the durable read, the identity check and
this publish under the key's `lock_tasks` stripe — the one every supersede of that key holds and
evicts under — so a production run always finds the slot empty or its own. What the CAS adds is
that the fence stays honest even for a publish that did not come through the claim: the test-only
registrars, or a refactor that moves the read back outside the lock. Either way the slot never
names a run the record does not.
"""
function register_run!(runtime::WorkerRuntime, task_id::String, task_info::TaskInfo, task::Task)
    lock(runtime.active_lock) do
        live = Base.get(runtime.active_task_infos, task_id, nothing)
        (live === nothing || live.run_id == task_info.run_id) || return false
        runtime.active_task_infos[task_id] = task_info
        runtime.active_tasks[task_id] = task
        return true
    end
end

function register_active_task!(runtime::WorkerRuntime, task_id::String, task::Task)
    lock(runtime.active_lock) do
        runtime.active_tasks[task_id] = task
    end
    return task
end

function deregister_active_task!(runtime::WorkerRuntime, task_id::String)
    lock(runtime.active_lock) do
        delete!(runtime.active_tasks, task_id)
    end
    return nothing
end

function get_active_task_info(runtime::WorkerRuntime, task_id::String)
    lock(runtime.active_lock) do
        return Base.get(runtime.active_task_infos, task_id, nothing)
    end
end

function register_active_task_info!(runtime::WorkerRuntime, task_id::String, task_info::TaskInfo)
    lock(runtime.active_lock) do
        runtime.active_task_infos[task_id] = task_info
    end
    return task_info
end

function deregister_active_task_info!(runtime::WorkerRuntime, task_id::String)
    lock(runtime.active_lock) do
        delete!(runtime.active_task_infos, task_id)
    end
    return nothing
end

# ============================================================================
# Reads that prefer the live object
# ============================================================================

"""
    get_task_info(runtime::WorkerRuntime, task_id::String) -> Union{Nothing, TaskInfo}

The record as a **reader** should see it: the live object if a run is executing here, the durable
record otherwise.

A worker writes the store at RUNNING-start and again on completion, so between those a durable read
reports stale progress. Preferring the live object is what makes `get_task_status` report a
callback's `update_progress!` without a round-trip.

`get_task_info(runtime.store, task_id)` is the **durable** read, and the two are not
interchangeable. The rule:

> A call about to **claim** a run reads the store. A call that is **reporting** reads the runtime.

Run-start must read durable. Re-running a key whose record is terminal while its previous run is
still executing is reachable — cancellation is cooperative, so `cancel_task` writes `CANCELLED`
while the callback keeps going — and a live-preferring read there hands the new run its
*predecessor's* `TaskInfo`. Its `try_transition!` then fails its own `run_id` fence
([#108](https://github.com/PingoLee/Nitro.jl/issues/108)) and the task sits `PENDING` forever with
nothing left to drain it. A store that caches live objects behind its own `get_task_info` has the
same defect, whatever this method does (#167).
"""
function get_task_info(runtime::WorkerRuntime, task_id::String)
    live = get_active_task_info(runtime, task_id)
    live === nothing || return live
    return get_task_info(runtime.store, task_id)
end

"""
    get_all_tasks(runtime::WorkerRuntime, authority::TaskAuthority;
                  status, queue_name, after=nothing, limit=nothing) -> Vector{TaskInfo}

The store's listing with live progress overlaid onto whichever rows are running here.

`after` / `limit` page it by keyset on the id; see *Paging* on [`AbstractWorkerStore`](@ref).
They reach the store only when one of them is set, so an unpaged call still works against a
backend that does not take them.

The filtering and the authorization gate stay in the store — the overlay writes only volatile
fields (`status`, `progress`, `result`, `error`, and the two timestamps), and `_is_authorized` reads
only `id` and `watchers`, so running afterwards cannot widen what a caller sees.

When the live object *is* the stored record — `InMemoryWorkerStore`, where the registry holds the
same objects — the overlay is skipped rather than assigning each field to itself.

The overlay also applies only when the live object is the **same run** as the listed record
(matching `run_id`, [#323](https://github.com/PingoLee/Nitro.jl/issues/323)). That, not the identity
guard, is what keeps one run's state off another's record. Within ONE runtime the in-memory cache
and registry cannot disagree for an id: a run registers the very object `get_task_info(store, ·)`
returned, and [`replace_task!`](@ref) on a re-run evicts the live entry in the same breath. But two
runtimes over one store each hold their own cache, and `replace_task!` through one does not evict
the other's. Without the `run_id` check, listing through the runtime still running the predecessor
would overwrite the successor's stored record with the predecessor's state. On a serializing backend
the two objects always differ, and the ones being written are fresh ones this call just
deserialized, owned by nobody else.
"""
function get_all_tasks(runtime::WorkerRuntime, authority::TaskAuthority;
                       status::Union{Nothing, TaskStatus}=nothing,
                       queue_name::Union{Nothing, String}=nothing,
                       after::Union{Nothing, String}=nothing,
                       limit::Union{Nothing, Int}=nothing)
    tasks = if _check_page(after, limit)
        get_all_tasks(runtime.store, authority; status, queue_name, after, limit)
    else
        get_all_tasks(runtime.store, authority; status, queue_name)
    end
    return _overlay_live!(runtime, tasks)
end

# The newest records (`recent_tasks`, #1230), with the same overlay as the listing.
recent_tasks(runtime::WorkerRuntime, limit::Int; status::Union{Nothing, TaskStatus}=nothing) =
    _overlay_live!(runtime, recent_tasks(runtime.store, limit; status))

# The live state of the runs executing here, written onto freshly listed records: `get_all_tasks`'
# docstring above says which, and why no other.
function _overlay_live!(runtime::WorkerRuntime, tasks::Vector{TaskInfo})
    live = lock(runtime.active_lock) do
        isempty(runtime.active_task_infos) ? nothing : copy(runtime.active_task_infos)
    end
    live === nothing && return tasks

    for task_info in tasks
        running = Base.get(live, task_info.id, nothing)
        (running === nothing || running === task_info) && continue
        # Only the SAME run's live object may overlay a record (#323). The live cache can hold a
        # predecessor still executing after a re-run replaced the record -- in another process,
        # or in another runtime over the same store -- and overlaying it would copy that run's
        # status, progress and result onto its successor. On `InMemoryWorkerStore` the listed
        # objects ARE the stored records, so that would not just misreport the successor: it would
        # overwrite it, permanently. `_visible_record` applies the same rule to single reads.
        running.run_id == task_info.run_id || continue
        task_info.status = running.status
        @atomic task_info.progress = running.progress
        task_info.result = running.result
        task_info.error = running.error
        task_info.started_at = running.started_at
        task_info.completed_at = running.completed_at
    end

    return tasks
end

"""
    replace_task!(runtime::WorkerRuntime, task_id::String, task_info::TaskInfo)

Publish a new run's whole record, and evict the run it displaced from the live caches.

The eviction is what keeps `get_task_info(runtime, ·)` honest. The live caches are keyed by task
id, but each entry describes one **run** — and `replace_task!` is precisely the moment a run stops
owning its key. Leaving the predecessor behind opens a window between this write and the successor's
[`register_run!`](@ref) in which the live slot holds a run that no longer owns the record, usually
a terminal one: a concurrent `cancel_task` then refuses to cancel a live successor
("already finished"), a concurrent submit concludes the key is finished and replaces the record
again, and `get_task_status` reports the predecessor's terminal status for a task that is pending.

This is the mirror image of `_deregister_run!`'s fence, not a contradiction of it. There, a
*predecessor* must not tear down a *successor*'s handles; here a successor displaces a predecessor,
which is safe because the store has already been told the successor owns the key. Both rules say
the same thing: the live entry belongs to whichever run currently owns the record.

The predecessor's cancellation token is set by the caller *before* this runs, and its callback
holds its own reference to the object, so evicting the cache entry does not lose the request.
"""
function replace_task!(runtime::WorkerRuntime, task_id::String, task_info::TaskInfo)
    replace_task!(runtime.store, task_id, task_info)

    lock(runtime.active_lock) do
        live = Base.get(runtime.active_task_infos, task_id, nothing)
        if live !== nothing && live.run_id != task_info.run_id
            # Both, together: `_deregister_run!` assumes the two caches agree about which run
            # owns the key, and a half-evicted pair would strand the handle until the successor
            # finished.
            delete!(runtime.active_task_infos, task_id)
            delete!(runtime.active_tasks, task_id)
        end
    end

    return task_info
end

"""
    add_watcher!(runtime::WorkerRuntime, task_id::String, user_id::String) -> Bool

Grant through the store, then mirror onto the live object if a run is executing here.

Durable record first: a crash between the two leaves the row correct, and the row is what a read
falls back to. Without the mirror, a grant made while a task runs would stay invisible on this
process until the task terminated, because reads prefer the live object.

Performs **no authorization** — see workers §2. The authorized path is `submit_task(...; watchers)`.
"""
function add_watcher!(runtime::WorkerRuntime, task_id::String, user_id::String)
    add_watcher!(runtime.store, task_id, user_id) || return false

    lock(runtime.active_lock) do
        live = Base.get(runtime.active_task_infos, task_id, nothing)
        if live !== nothing && !(user_id in live.watchers)
            # Copy-on-write for the same reason as the in-memory store's `add_watcher!`: readers
            # of the live object hold no lock.
            live.watchers = vcat(live.watchers, user_id)
        end
    end

    return true
end

# ============================================================================
# Teardown
# ============================================================================

"""
    DrainEntry

One in-flight run as [`shutdown!`](@ref) found it: the key, the run that owned that key at
snapshot time, its live `TaskInfo`, and the `Task` handle registered for it.

`run_id` and `info` are `nothing` only for a handle registered without one — which
[`register_run!`](@ref) makes unreachable for a real run, and which in practice means the
test-only `register_active_task!`. Both halves are captured under one `active_lock` acquisition,
so an entry can never name a handle from one run and an info from another — and since
`register_run!` refuses to publish over a different live run (#198), the info it captures is the
run that actually owns the key, not one that overwrote it.
"""
struct DrainEntry
    id::String
    run_id::Union{Nothing, UUID}
    info::Union{Nothing, TaskInfo}
    task::Task
end

# Capture the in-flight runs in ONE critical section, so a handle and its info cannot come from
# different runs.
#
# The run that is CALLING the drain is deliberately skipped. `shutdown!` is reachable from inside a
# worker callback -- `resetstate()` (`src/methods.jl`) goes through `reset_runtime!`, and an app
# callback may call `terminate()` -- and such a run cannot finish while it is blocked here, nor
# deregister itself. Waiting for it is a guaranteed full-timeout stall followed by a warning naming
# the very run that was doing the waiting.
#
# TWO probes, because one does not cover it. `task === current_task()` catches a run whose callback
# runs directly on its registered handle, which happens only when `TaskOptions(timeout = 0)`
# disables the deadline. With a deadline -- the default -- `timeout_call` runs the callback on a
# CHILD task and the registered handle is the parent parked in its wait, so the identity check
# misses. `CURRENT_RUN_KEY` (`types.jl`) is the task-local marker that survives that indirection.
function _snapshot_runs(runtime::WorkerRuntime)
    me = current_task()
    my_run = Base.get(task_local_storage(), CURRENT_RUN_KEY, nothing)
    return lock(runtime.active_lock) do
        entries = Vector{DrainEntry}()
        for (task_id, task) in runtime.active_tasks
            task === me && continue
            info = Base.get(runtime.active_task_infos, task_id, nothing)
            run_id = info === nothing ? nothing : info.run_id
            run_id !== nothing && run_id == my_run && continue
            push!(entries, DrainEntry(task_id, run_id, info, task))
        end
        return entries
    end
end

# Has this run stopped being this runtime's problem?
#
# **The info clause is what terminates every production wait.** A real run clears BOTH caches
# through `_deregister_run!` -- inside `_finish_task!`, and again in the `finally` around each
# execute path -- and it does that *before* its task completes. So for a run registered by
# `register_run!`, clause 2 always fires first and `istaskdone` never gets to decide. That holds
# for both shapes:
#
#   - The ASYNC path registers the run's OWN spawned task (`_execute_task_async`).
#   - The QUEUED path registers `current_task()` -- one of the long-lived, SHARED queue processors
#     (`_execute_queued_task`). `istaskdone` on that is true only once the processor has finished
#     this item, drained every item still buffered behind it, and broken out of `take!`, so here
#     the info clause is not merely first but *necessary*: narrowing this predicate to
#     `istaskdone` alone would turn every queue teardown into a full-timeout stall.
#
# **`istaskdone` is the backstop, not the probe.** It decides only for a handle whose info nothing
# will ever remove -- the `register_active_task!` / `register_active_task_info!` pair, which has no
# production caller and exists for tests. There clause 2 is permanently false (the info is present
# and still names this run), so without `istaskdone` such an entry could never settle and every
# teardown would ride the ceiling. It also gates the delete in `_release_settled_handles!`, which
# is where it does its real work.
#
# The info clause reads "this run no longer owns its key", not "the callback returned" -- a run
# displaced mid-drain by a re-run (`replace_task!` evicts both caches) settles here while its
# callback is still going. That is correct: the drain no longer owns that run, and in the
# queued case cannot even find its handle.
function _run_settled(runtime::WorkerRuntime, entry::DrainEntry)
    istaskdone(entry.task) && return true
    return lock(runtime.active_lock) do
        live = Base.get(runtime.active_task_infos, entry.id, nothing)
        return live === nothing || live.run_id != entry.run_id
    end
end

# Release the handles of runs that actually finished, and ONLY those.
#
# Two properties, both required; dropping either is a regression.
#
# **Fenced on `run_id`**, because this runs after a wait measured in seconds. A snapshotted run A
# can finish, and a re-run publish run B under the same key, entirely inside the drain window --
# and an id-keyed `delete!` would then evict the LIVE SUCCESSOR's handle, which
# `recover_zombie_tasks!` reads as death. That is the #108/#167 defect `_deregister_run!` exists to
# prevent, through a far wider window.
#
# **`active_tasks` only.** `active_task_infos` is what `cancel_task` resolves a live object
# through, so clearing it would make a run that outlives a teardown uncancellable. A real run
# deregisters BOTH itself, through `_deregister_run!`, before its task completes; what actually
# reaches this loop is the leftover half of a handle registered with no run behind it.
#
# `live === nothing` is safe to delete for the same reason it is in `_deregister_run!`:
# `register_run!` publishes a handle and its info together, so no live run can be holding a handle
# whose info is absent. And `live.run_id == entry.run_id` is a real match rather than a coincidence
# for the same reason too: `register_run!` never publishes over a foreign run (#198), so an info
# naming this run was put there by this run, not by a stale predecessor that arrived later.
function _release_settled_handles!(runtime::WorkerRuntime, snapshot::Vector{DrainEntry})
    lock(runtime.active_lock) do
        for entry in snapshot
            istaskdone(entry.task) || continue
            live = Base.get(runtime.active_task_infos, entry.id, nothing)
            if live === nothing || live.run_id == entry.run_id
                delete!(runtime.active_tasks, entry.id)
            end
        end
    end
    return nothing
end

# Record every `submit_task` run that has not started as CANCELLED, before the drain looks for the runs
# to wait for (#1210). A submit reserves the run and spawns its task, and the task registers its handle
# as its first step; until the scheduler gets to it, only the reservation says the run exists. Without
# this the drain does not see it, answers "all settled", and the job runs into a finished teardown.
#
# The same write as an abandoned queue item, `_abandon_unstarted!`, so the same two answers when it is
# late: a run that has started is no longer PENDING and is left to the drain, which finds its handle,
# because `_claim_run!` publishes that under this same stripe. A run this cancels never starts:
# `_claim_run!` declines a record that is not PENDING. A submit still inside its own stripe has not
# written its record yet, and taking the stripe waits for it.
#
# `false` when a record could not be written: that run may still start.
function _abandon_unstarted_runs!(runtime::WorkerRuntime)::Bool
    started = lock(() -> Set{UUID}(info.run_id for info in values(runtime.active_task_infos)), runtime.active_lock)
    unstarted = lock(runtime.reservation_lock) do
        [run_id => r for (run_id, r) in runtime.reservations if r.kind === :async && run_id ∉ started]
    end
    recorded = true
    for (run_id, r) in unstarted
        try
            lock_tasks(() -> _abandon_unstarted!(runtime, r.task_id, run_id), runtime, r.task_id) || continue
            _release_run!(runtime, run_id)
            _record_run!(runtime, _FinishedRun(nothing, r.job_name, run_id, CANCELLED, nothing, nothing, :shutdown, :none))
        catch error
            # One record that cannot be written must not keep the rest from theirs, nor the drain below.
            recorded = false
            @error "Nitro.Workers: a run that had not started could not be recorded as cancelled during teardown" exception=(loggable(error), catch_backtrace()) task_id=r.task_id
        end
    end
    return recorded
end

"""
    shutdown!(runtime::WorkerRuntime; drain_timeout = WORKER_DRAIN_TIMEOUT_SECONDS) -> Bool

Release everything this process is running: stop the cleanup scheduler, close and discard the
declared queues — recording work that has not started as `CANCELLED` rather than executing it —
then **drain** the runs still executing here, asking them to stop, waiting up to `drain_timeout`
seconds, and releasing the handles of the ones that finished.

Returns `true` when every run that was in flight settled, `false` when the wait ran out and
something was still going. (An expired wait can still return `true`: a run that settles between the
deadline and the check counts, and then nothing is warned about either.) Abandoned backlog items
never affect that value — they are terminal by the time this returns, so they are settled by
definition; the return is about *runs*. A `submit_task` run that has not started is settled the same
way, and makes the value `false` only when the store would not record it, since it may then still start.

**A concrete method on a concrete type.** There is no abstract dispatch here and no fallback, so
there is nothing a backend author can forget (#29). A store contributes nothing to teardown
because it owns nothing that runs.

The queue registry is **emptied, not just drained.** A queue whose channel is closed is dead, but
`_get_or_create_queue` uses `get!` — leaving the entry behind would hand a reused runtime the dead
queue, spawn a processor that immediately breaks, and then throw on `put!`. Emptying makes the
teardown total, so a runtime can be shut down and started again.

`active_task_infos` is deliberately **not** cleared: `cancel_task` resolves the live `TaskInfo`
through it, so clearing it would make a run that outlives a teardown uncancellable. Nothing leaks
by leaving it — each run removes its own entry when it finishes. [`reset_runtime!`](@ref) does
clear it, because a reset is total where a teardown is not.

# The drain (#176)

Nothing stops a running Julia task — cancellation here is a token a callback polls — so a drain is
a *request* plus a bounded wait, never a kill. In order:

1. Every in-flight run's `cancel_requested` token is set, **before** the wait rather than after
   it, so a cooperative callback has the whole window in which to notice and return.
2. `timedwait` polls until each snapshotted run has either finished or stopped owning its key.
3. If anything is still unsettled after that, a `@warn` names it and the wait is not retried.

A run that did **not** settle keeps its handle registered. `recover_zombie_tasks!` decides liveness
from exactly `get_active_task`, so dropping the handle would make a still-executing run look dead to
the next `start!(recover_zombies = true)`, which would mark it `FAILED` and discard the real result
when the run's own fenced terminal write lost. Leaving the handle in place is not a leak:
`_finish_task!` removes it when the callback eventually returns.

**That only helps a runtime that is reused.** `uninstall!` empties the extension slot, so a
`serve → terminate → serve` cycle with `store = …` builds a *new* `WorkerRuntime` whose
`active_tasks` is empty by construction, and a run abandoned by the previous cycle is swept. For
that shape the drain itself — finishing the run before teardown returns — is the whole protection.
Reuse means `worker_startup(runtime = …)`, `install!(ctx, runtime)`, or a direct
`shutdown!`-then-reuse.

`drain_timeout = 0` skips both the tokens and the wait and drops every handle. It still reports
honestly — `false` when it abandoned a live run — because the return value means *was everything
settled*, not *did I try*. It does **not** opt out of the backlog handling below; see #182.

# What this does NOT bound

`drain_timeout` bounds the drain, not the call. `stop_cleanup_scheduler!` waits on the scheduler
task with no deadline of its own, and that happens first. A scheduler task that died earlier is
logged there, not rethrown, so the teardown below it always runs
([#193](https://github.com/PingoLee/Nitro.jl/issues/193)).

# A queue's backlog is abandoned, not executed (#182)

Closing a queue's channel stops new *submissions*; it does not stop the **processor**, which would
go on `take!`-ing whatever is already buffered and start runs that were never in the drain's
snapshot: no token, no wait, and a `RUNNING` record published into a runtime being torn down. So a
teardown stops fetching first, the way Sidekiq's quiet-then-`-t` and River's `Client.Stop` both do.

Every queued task still buffered when this is called is recorded **`CANCELLED`** with
`"Cancelled by worker shutdown"` — the same string an in-flight run parked in its retry backoff
gets, so one teardown produces one vocabulary. The write is a compare-and-set from `PENDING`
fenced on `run_id`, so a key re-run since it was queued keeps its successor's record.

`CANCELLED` rather than silence, because silence is not free: an abandoned record sits at
`PENDING` and `recover_zombie_tasks!` only sweeps `RUNNING`, so nothing would ever reap it.
`CANCELLED` rather than `FAILED`, because nothing failed and `FAILED` is what the zombie sweep
writes — reusing it would put two causes under one status again.

**A `submit_task` run that has not started gets the same record** (#1210). A submit reserves its run and
spawns a task, and until that task is scheduled the run has no handle to drain. It is cancelled by the
same write, so it never starts. If it starts first, it is drained like any other. A submit that arrives
during or after this call is a new run on a runtime that can be reused, and it runs.

**This happens at `drain_timeout = 0` too.** That keyword means *do not wait*; abandoning the
backlog costs no wait, so declining the wait is not a request to execute the backlog on the way
out.

# What a drained run records

The drain itself writes no terminal state — that would race the run's own write, the #88/#108
failure mode — so the outcome is whatever the run reaches on its own:

| The run was… | It records |
|---|---|
| running its callback, which returns on the token | `COMPLETED`, carrying whatever it returned |
| running its callback, which throws | `FAILED` with that message (or a retry, if one is left) |
| **between retries**, parked in the cancellation-aware backoff | **`CANCELLED`**, error `"Cancelled by worker shutdown"` |

That third row surprises people, so it is stated rather than implied: setting this very token
wakes a run parked in the retry backoff, so a drain landing inside one ends the run as cancelled.
Reaching a terminal state there is the useful behaviour — the alternative is a job that restarts
during teardown.

**The message names the shutdown** (#183). The drain sets the token with reason `:shutdown`
([`CANCEL_REASONS`](@ref)) and `_cancel_task!` renders the stored text from it, so a teardown is
distinguishable from a person's `cancel_task` — which is the only thing that records `"Cancelled by
user"`. Alerting that reads `CANCELLED` as "a person did this" should filter on the message.

A callback that wants to do something *other* than stop — checkpoint, say — can read
[`cancel_reason`](@ref cancel_reason(::TaskInfo)) and branch on `:shutdown`.

**The run calling this is excluded.** `_snapshot_runs` skips it (see `CURRENT_RUN_KEY`), so a
`shutdown!` invoked from inside a callback neither waits for nor reports on its own run — and can
return `true` while that one run is still going. It has to: that run cannot finish while it is
blocked here.
"""
function shutdown!(runtime::WorkerRuntime; drain_timeout::Real = WORKER_DRAIN_TIMEOUT_SECONDS)
    drain_timeout < 0 && throw(ArgumentError(
        "drain_timeout must be >= 0 (got $(drain_timeout)); 0 releases without waiting"))

    scheduler_ref = runtime.cleanup_scheduler
    scheduler = scheduler_ref[]
    if !isnothing(scheduler)
        # This wait carries no deadline, so it sits OUTSIDE `drain_timeout`'s budget. It is short
        # in practice -- idle, the scheduler task is parked in one `wait` that the stop wakes
        # (#369); busy, it is in a retention sweep and, with a `zombie_min_age`, a bounded zombie
        # sweep (#266), both store calls -- but `drain_timeout` is not
        # a bound on this function's total time. A scheduler
        # whose task already died is logged in there and does NOT throw out of here (#193), so
        # everything below still runs.
        stop_cleanup_scheduler!(scheduler)
        scheduler_ref[] = nothing
    end

    # Stop the queues taking work, and collect whatever was still buffered so it can be recorded
    # as abandoned rather than executed on the way out (#182). Three steps, in this order:
    #
    #   1. `draining = true` -- covers the one item a processor may have ALREADY taken. It has to
    #      be set before the close, or that item slips through into `_execute_queued_task`.
    #   2. `close` -- `put!` on a closed channel throws, so nothing more can arrive.
    #   3. collect -- anything that raced in before the close is in the buffer, and nothing can be
    #      added after it. Closing before collecting is what makes that airtight; the reverse
    #      order leaves a window for a submit between the collect and the close.
    abandoned_items = lock(runtime.queue_lock) do
        pending = Vector{QueueItem}()
        for queue in values(runtime.worker_queues)
            @atomic queue.draining = true
            # A processor parked in `_await_unsaturated` re-reads `draining` only when woken
            # (#568). Here, beside the write, so nothing later in this block can skip it.
            # `reservation_lock` is a leaf, so taking it under `queue_lock` is allowed.
            lock(() -> notify(runtime.abandoned_released), runtime.reservation_lock)
            if isopen(queue.channel)
                close(queue.channel)
            end

            # `take!` until the channel says it is empty, NEVER `while isready(...)`.
            # `isready` is `n_avail > 0`, and `n_avail` counts tasks blocked in `put!` as well as
            # buffered items -- so on a full `Channel(100)` with one submitter waiting it reports
            # 101 with 100 to take, and the last `take!` throws `InvalidStateException` on the
            # now-empty closed channel. That exception escapes this whole `lock` block: the
            # collected items are discarded (stranding every one of them `PENDING`, which is the
            # outcome this function exists to prevent), the registry is never emptied, and the
            # #176 drain below never runs at all. A closed queue with a blocked submitter is
            # exactly the state a busy deploy tears down. The processor racing us for the last
            # item reaches the same throw by a different route.
            #
            # `_spawn_queue_processor`'s own loop has the same shape, for the same
            # reason: on a closed channel, `take!` drains what is buffered and then raises.
            while true
                item = try
                    take!(queue.channel)
                catch error
                    error isa InvalidStateException || rethrow()
                    break
                end
                push!(pending, item)
            end
            # ...and the items processors have already taken but are holding back while abandoned
            # queued callbacks fill the cap (#324), one per processor at most. Left in place: each
            # processor removes its own, and its own abandon on waking finds the record already
            # terminal.
            append!(pending, queue.held)

            # The processors themselves are not waited for here: each one is either about to see
            # `draining` or the closed channel, or is executing an item, which is a run the drain
            # below snapshots like any other. Each removes itself on the way out, and a missing
            # entry is fine.
            empty!(queue.processors)
            empty!(queue.current_tasks)
        end
        empty!(runtime.worker_queues)
        return pending
    end

    # OUTSIDE `queue_lock`, deliberately. These are store writes, and the queue processor takes
    # a key's stripe (`_finish_task!`) and then `queue_lock` (its own `finally`); holding
    # `queue_lock` across a store write here is that pair in the opposite order. Each item under
    # its own key's stripe, the shape `recover_zombie_tasks!` uses for a sweep: the abandon is a
    # fact about one key, so never take one lock for the batch (#711).
    #
    # Unconditional -- this runs at `drain_timeout = 0` too. That keyword means "do not WAIT", and
    # abandoning the backlog costs no wait; letting a teardown silently execute a queue's backlog
    # is not something anyone opted into by declining to wait for in-flight runs.
    for item in abandoned_items
        try
            abandoned = lock_tasks(() -> _abandon_queued_item!(runtime, item), runtime, item.task_key)
            abandoned && _record_abandoned!(runtime, item)
        catch error
            @error "Worker queued task abandoned but not recorded during teardown" exception=(loggable(error), catch_backtrace()) task_key=item.task_key
        end
        # After the `catch`, so a store failure above cannot skip it: the run will never
        # start, so its owner's reservation (#324) ends here either way.
        _release_run!(runtime, item.run_id)
    end

    # A `submit_task` run whose task has not been scheduled yet, for the same reasons and at every
    # `drain_timeout` (#1210). BEFORE the snapshot below: a run that wins the race and starts has its
    # handle registered by then, so one of the two always sees it.
    recorded = _abandon_unstarted_runs!(runtime)

    if iszero(drain_timeout)
        # No tokens, no wait, every handle dropped. Setting tokens without waiting would be pure
        # harm -- it asks live callbacks to abandon work on the way out of a teardown that was
        # never going to wait for the answer.
        #
        # The return value still has to be honest, though: it means "was everything settled when
        # this returned", and dropping a live run's handle does not settle it. So this reports
        # `false` exactly when it abandoned something -- the same thing `_shutdown_server`
        # (`src/context.jl`) does on its own `iszero(timeout)` force-close branch.
        abandoned = _snapshot_runs(runtime)
        settled = all(entry -> _run_settled(runtime, entry), abandoned)
        lock(runtime.active_lock) do
            empty!(runtime.active_tasks)
        end
        return settled && recorded
    end

    snapshot = _snapshot_runs(runtime)
    isempty(snapshot) && return recorded

    # Ask first, THEN wait. The token is the only thing that can make a callback stop, so setting
    # it after the wait -- the shape `timeout_call` uses, where by then there is nothing left to
    # wait for -- would tell a cooperative callback to stop at the exact moment we stopped caring.
    #
    # A direct field write, NOT `cancel_task`: no store write, no authorization question, no
    # status change. This is a request aimed at the callback, not a claim about the record.
    for entry in snapshot
        entry.info === nothing && continue
        _request_cancel!(entry.info, :shutdown)
    end

    # No lock is held across the wait, and none may be. `active_lock` would deadlock against
    # `_deregister_run!`, which is how a run settles; `queue_lock` is re-acquired by the queue
    # processor's own `finally`, so holding it would block the very completion being waited for.
    # The predicate runs inside a `Timer` callback, so it stays cheap and total and touches no
    # store. The BOUND is what makes a pathological case a stall rather than a deadlock -- which
    # is why `drain_timeout` must stay finite.
    settled = timedwait(() -> all(e -> _run_settled(runtime, e), snapshot),
                        Float64(drain_timeout); pollint = 0.05) === :ok

    if !settled
        # Re-read rather than trusting the expiry: a run can settle in the moment between
        # `timedwait` giving up and this line. Reporting `false` and warning about an empty list
        # would be an operator-facing warning that names nothing, so a late settle is promoted to
        # a clean drain here rather than being rounded down.
        stragglers = [entry.id for entry in snapshot if !_run_settled(runtime, entry)]
        settled = isempty(stragglers)
    end

    if !settled
        @warn "Nitro: worker runs did not drain within $(drain_timeout)s — their handles stay " *
              "registered, so zombie recovery will not declare them dead, and their callbacks " *
              "keep a thread until they return. A callback that must honour a shutdown has to " *
              "poll `cancel_requested(task_info)`. Tune with `shutdown!(runtime; " *
              "drain_timeout = …)` or `worker_startup(...; drain_timeout = …)`." task_ids=stragglers
    end

    _release_settled_handles!(runtime, snapshot)
    return settled && recorded
end

"""
    clear_records!(store) -> nothing

Discard every task record. **Optional, and the default is a no-op.**

The default goes in the safe direction on purpose. For a durable backend the registry is rows that
outlive the process, so wiping them on a reset would be a destructive delete of live data rather
than a teardown — a backend that never implements this gets *"my reset did not wipe"*, never *"my
reset deleted production"*. Persistent backends prune through `cleanup_tasks!` on their own
retention policy instead.

It is a method each backend may define, not a `store isa InMemoryWorkerStore` check in the reset:
a reset reaches into the backend's own registry, so the *how* has to live in the backend.
"""
clear_records!(::AbstractWorkerStore) = nothing

"""
    reset_runtime!(runtime = default_runtime(); drain_timeout = 0) -> runtime

Tear the runtime down and return it to a freshly-constructed state, discarding the store's task
records if the backend is volatile.

[`shutdown!`](@ref) does the process-local half. This adds the three things a *reset* means and a
teardown does not: the live-`TaskInfo` cache is cleared, the run handles are dropped
unconditionally, and [`clear_records!`](@ref) is called — a no-op unless the backend opts in.

**`drain_timeout` defaults to `0` here, unlike everywhere else**, and that asymmetry is the point
of the word *reset*. A teardown promises to leave a surviving run cancellable and visible to
`recover_zombie_tasks!`; a reset promises the opposite — it erases the live cache and, on a
volatile backend, the records themselves. Waiting for a run to report an outcome that is about to
be deleted buys nothing, and would make every test `finally` and every `resetstate()`
(`src/methods.jl`) pay a drain window for it. Pass `drain_timeout` explicitly to reset *after*
letting in-flight work finish.
"""
function reset_runtime!(runtime::WorkerRuntime=default_runtime(); drain_timeout::Real = 0)
    shutdown!(runtime; drain_timeout)

    lock(runtime.active_lock) do
        empty!(runtime.active_task_infos)
        # `shutdown!` does not guarantee this: with a non-zero `drain_timeout` it deliberately
        # KEEPS the handles of runs that outlived the wait (#176). A reset is total, so it drops
        # them regardless -- otherwise a reset runtime could still report a run as live.
        empty!(runtime.active_tasks)
    end

    # The reservation table describes runs a reset just forgot. Later releases from runs that
    # outlived it find nothing and change nothing, so no count can go negative. The declared
    # queues go back to the constructor's set: `start!`'s declarations belong to the run the reset
    # ended.
    lock(runtime.reservation_lock) do
        empty!(runtime.reservations)
        empty!(runtime.owner_runs)
        runtime.async_runs[] = 0
        runtime.abandoned_runs[] = 0
        notify(runtime.abandoned_released)
    end
    lock(runtime.queue_lock) do
        empty!(runtime.declared_queues)
        merge!(runtime.declared_queues, Dict(runtime.initial_queues))
        empty!(runtime.external_queues)
    end
    _reset_metrics!(runtime.metrics, first.(runtime.initial_queues))

    clear_records!(runtime.store)
    return runtime
end

# ============================================================================
# App integration
# ============================================================================

# Deliberately `Ref(WorkerRuntime(...))` rather than `Ref{WorkerRuntime}(...)`: the former infers
# `RefValue{WorkerRuntime{InMemoryWorkerStore}}`, so `default_runtime()` has a concrete return type
# and the store calls behind it devirtualize. A widened `Ref` would make every default-argument
# `submit_task` a dynamic dispatch on the request path — the nitro-core §7 hard stop. Choosing a
# different backend is `install!`'s job, not this slot's.
const DEFAULT_RUNTIME = Ref(WorkerRuntime(InMemoryWorkerStore()))

"""
    default_runtime() -> WorkerRuntime

The process-wide runtime used when no `runtime=` is passed and no app has one installed.
"""
default_runtime() = DEFAULT_RUNTIME[]

"""
    default_store() -> AbstractWorkerStore

The backend behind [`default_runtime`](@ref).
"""
default_store() = DEFAULT_RUNTIME[].store

"""
    worker_runtime(ctx::App; key=:workers) -> Union{Nothing, WorkerRuntime}

The runtime installed on `ctx`, or `nothing`.
"""
function worker_runtime(ctx::App; key::Symbol=DEFAULT_EXTENSION_KEY)
    return get_extension(ctx, key, nothing)
end

"""
    worker_store(ctx::App; key=:workers) -> Union{Nothing, AbstractWorkerStore}

The backend of the runtime installed on `ctx`, or `nothing`.

This is how an app reaches its store to install policy, as in
`set_queue_authorizer!(worker_store(app), f)`.
"""
function worker_store(ctx::App; key::Symbol=DEFAULT_EXTENSION_KEY)
    runtime = worker_runtime(ctx; key)
    return runtime isa WorkerRuntime ? runtime.store : nothing
end

"""
    install!(ctx::App; key=:workers, store=InMemoryWorkerStore(), drain_timeout=WORKER_DRAIN_TIMEOUT_SECONDS) -> WorkerRuntime
    install!(ctx::App, runtime::WorkerRuntime; key=:workers, drain_timeout=WORKER_DRAIN_TIMEOUT_SECONDS) -> WorkerRuntime

Put a runtime in `ctx`'s extension slot. The `store=` form builds one over that backend.

The slot holds the **runtime**, not the store, because `uninstall!` is the teardown entry point and
the thing in the slot has to be the thing that owns teardown.

Registration only — nothing is started here. `start!` does that.

**A `WorkerRuntime` belongs to exactly one slot.** Displacing one shuts it down, so installing the
same runtime object into a second `App` and then displacing it there leaves the first app holding a
runtime whose queues are closed and whose scheduler is stopped, with nothing to say so. To share a
backend across apps, give each its own runtime over the same store — which is the supported pattern
and the one that makes `uninstall!` on one app leave the other running.

`drain_timeout` is handed to the displaced runtime's [`shutdown!`](@ref). Displacement is exactly
the teardown-then-restart-in-one-process shape #176 is about — `start!` runs
`recover_zombie_tasks!` against the *same store* microseconds later — so it drains by default like
every other teardown. It costs nothing when nothing is in flight.
"""
function install!(ctx::App; key::Symbol=DEFAULT_EXTENSION_KEY,
                  store::AbstractWorkerStore=InMemoryWorkerStore(),
                  drain_timeout::Real=WORKER_DRAIN_TIMEOUT_SECONDS)
    return install!(ctx, WorkerRuntime(store); key, drain_timeout)
end

function install!(ctx::App, runtime::WorkerRuntime; key::Symbol=DEFAULT_EXTENSION_KEY,
                  drain_timeout::Real=WORKER_DRAIN_TIMEOUT_SECONDS)
    # Displacing a runtime tears it down. The slot IS the ownership handle, so a runtime the app
    # no longer points at is unreachable — and an unreachable runtime with a live scheduler and
    # live queue processors is the #29 leak with one more level of indirection. `uninstall!`
    # cannot clean it up afterwards either: it only ever sees the occupant.
    existing = worker_runtime(ctx; key)
    if existing isa WorkerRuntime && existing !== runtime
        shutdown!(existing; drain_timeout)
    end

    set_extension!(ctx, key, runtime)
    return runtime
end

"""
    uninstall!(ctx::App; key=:workers, drain_timeout=WORKER_DRAIN_TIMEOUT_SECONDS)

Shut the installed runtime down and drop it from `ctx`.

This is what `worker_startup`'s `on_shutdown` calls, so `drain_timeout` is the knob that decides
how long a served app waits for in-flight background work on the way out — and `terminate` runs
every lifecycle shutdown hook *before* it closes the listener, so this budget and
`serve(shutdown_timeout = …)` add up. `0` releases immediately, without waiting.
"""
function uninstall!(ctx::App; key::Symbol=DEFAULT_EXTENSION_KEY,
                    drain_timeout::Real=WORKER_DRAIN_TIMEOUT_SECONDS)
    runtime = worker_runtime(ctx; key)
    if runtime isa WorkerRuntime
        shutdown!(runtime; drain_timeout)
    end
    delete_extension!(ctx, key)
    return nothing
end
