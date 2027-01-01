# The queue's concurrency is read when the queue is MINTED and never again: it is fixed for the
# queue's life, and `_declare_queues!` refuses to change a declared one, so there is nothing later to
# read. A name nobody declared runs one at a time (`allow_undeclared_queues`).
#
# Read INSIDE `queue_lock`, in the same critical section as the mint: `_declare_queues!` checks for
# a live queue under that lock, so a declaration racing an undeclared first submit either sees the
# queue this mints, or is seen by it -- never neither, which would record one `k` and run another.
# The same holds for an `External(…)` declaration (#514): a submit that found no placement a moment
# ago is refused here, under the lock, rather than minting an in-process queue for a name that now
# runs in a consumer process. It runs before the record is written, so the refusal writes nothing.
function _get_or_create_queue(runtime::WorkerRuntime, queue_name::String)
    lock(get_queue_lock(runtime)) do
        haskey(runtime.external_queues, queue_name) && throw(ArgumentError(
            "queue '$queue_name' was declared External(…) while this submit was in flight; retry it"))
        return get!(get_worker_queues(runtime), queue_name) do
            WorkerQueue(; concurrency=something(_declared_concurrency(runtime, queue_name), 1))
        end
    end
end

# One entry per busy processor, so `get_queue_status` reports every id a queue is executing.
_mark_queue_task_started!(runtime::WorkerRuntime, queue::WorkerQueue, task_id::String) =
    lock(() -> push!(queue.current_tasks, task_id), get_queue_lock(runtime))

# Removes ONE entry for `task_id`, the calling processor's: a stale item and its successor can
# execute on two processors at once under the same key, and each must leave the other's entry.
function _mark_queue_task_finished!(runtime::WorkerRuntime, queue::WorkerQueue, task_id::String)
    lock(get_queue_lock(runtime)) do
        i = findfirst(==(task_id), queue.current_tasks)
        i === nothing || deleteat!(queue.current_tasks, i)
    end
    return nothing
end

# `active_tasks` and `active_task_infos` are keyed by task id, but what they describe is a
# RUN. A previous run that finishes late must not delete the handles of the run that replaced
# it: `recover_zombie_tasks!` decides zombie-ness from exactly `isnothing(get_active_task(...))`
# (`api.jl`), so an unfenced teardown makes a live successor look dead and the next sweep marks
# it FAILED — a worse outcome than the stale write `run_id` was added to stop (#108).
#
# `get_active_task_info` answers with the object the executing run itself registered, on every
# backend, so the probe reads whichever run currently owns the key (#167).
#
# **Probe and delete in ONE critical section.** With separate `active_lock` acquisitions a
# successor could register between the probe and the deletes, and the predecessor would delete
# handles it had just been told it did not own.
#
# The `live === nothing` branch is safe because of [`register_run!`](@ref), not because of any
# ordering convention: a handle and its info are published together, so that branch cannot find a
# handle to delete. There is deliberately no "register the info first" rule to remember — the
# window is not observable from outside the runtime, so no test could hold such a convention.
#
# The `live.run_id == task_info.run_id` branch is honest for a second reason from the same
# function: `register_run!` refuses to publish over a foreign run (#198), and `_claim_run!` only
# calls it under the lock every supersede holds. So an info naming this run was put there by this
# run — never by a stale predecessor that overwrote a live successor a moment ago, which is the
# case where this match would have deleted handles belonging to someone else.
function _deregister_run!(runtime::WorkerRuntime, task_info::TaskInfo)
    lock(runtime.active_lock) do
        live = Base.get(runtime.active_task_infos, task_info.id, nothing)
        if live === nothing || live.run_id == task_info.run_id
            delete!(runtime.active_tasks, task_info.id)
            delete!(runtime.active_task_infos, task_info.id)
        end
    end
    return nothing
end

# Every terminal transition goes through the store's compare-and-set, so whichever writer
# gets there first wins and the losers write nothing.
#
# Reading the status and then deciding does NOT work across processes, and reading it via
# `get_task_info(runtime, ·)` does not work even in principle: that prefers the live in-memory
# object of the very task being finished, so the "was I cancelled?" guard would be inspecting this
# process's own copy and could never observe a cancellation recorded elsewhere (#88).
function _finish_task!(runtime::WorkerRuntime, task_info::TaskInfo, to::TaskStatus;
                       error::Union{Nothing, String}=nothing,
                       result=UNSUPPLIED,
                       progress::Union{Nothing, Real}=nothing,
                       exception_type::Symbol=:none)
    finished_at = current_time_utc()
    run_seconds = _run_seconds(task_info)
    record, counted = lock_tasks(runtime, task_info.id) do
        # `run_id` is what makes this write ADDRESSED rather than merely atomic: a compare-and-set
        # on the status alone names only a task id, and a task id outlives the run writing under
        # it (#108).
        claimed = try_transition!(runtime.store, task_info.id, (PENDING, RUNNING), to;
                                  run_id=task_info.run_id,
                                  error, completed_at=finished_at, result, progress)

        # Whether or not we won, THIS RUN is done — and only this run's handles may go.
        _deregister_run!(runtime, task_info)

        if !claimed
            # Someone else reached a terminal state first — a cancellation, here or in
            # another process. Their record stands; report it rather than ours.
            latest = get_task_info(runtime.store, task_info.id)
            latest === nothing && return task_info, nothing
            # A record of THIS run that is already COMPLETED: only the run writes that status, so an
            # earlier write of its own committed and then threw (#1015). It was not counted then, and
            # it is the outcome that stands, whatever this write was going to say.
            ours = latest.run_id == task_info.run_id && latest.status == COMPLETED && to != CANCELLED
            return latest, ours ? COMPLETED : nothing
        end

        # Mirror onto the caller's object so an in-process reader holding it agrees with
        # what was just written.
        error === nothing || (task_info.error = error)
        result === UNSUPPLIED || (task_info.result = result)
        progress === nothing || (@atomic task_info.progress = Float64(progress))
        task_info.completed_at = finished_at
        task_info.status = to
        return task_info, to
    end
    # After the write and outside the stripe (`metrics.jl`). The raw token, not `cancel_reason`,
    # which would probe the linked request's connection.
    counted === nothing || _record_run!(runtime, _finished(task_info, counted, run_seconds,
        counted == CANCELLED ? (@atomic task_info.cancel_reason) : :none,
        counted == FAILED ? exception_type : :none))
    return record
end

# Claim the start of a run: read the record durably, verify it still belongs to the run the caller
# carries, and publish the run's handles -- as ONE critical section under the key's stripe of the
# store's `TaskLocks`. Returns the run's `TaskInfo` when the handles were published and `nothing`
# when this run must not start. The contract callers rely on: `try`/`finally _deregister_run!` is
# entered if and only if `register_run!` succeeded.
#
# Four decisions, none of which may be undone:
#
# **The DURABLE read** (`get_task_info(runtime.store, ·)`, never the live-preferring one). A run
# start is a CLAIMING call. Re-running a key whose record is terminal while its previous run is
# still executing is reachable -- cancellation is cooperative -- and a live-preferring read there
# hands the new run its PREDECESSOR's `TaskInfo`; its start CAS then fails its own `run_id` fence
# and the task sits `PENDING` forever (#167). That rule decides WHICH RECORD to read. It is silent
# about WHOSE RUN the reader is.
#
# **The identity check, fenced on the CARRIED `run_id`** (#191). Reading durably does not
# authenticate the reader: a queued item can outlive its run (`cancel_task` makes the record
# terminal while the item is still buffered, a re-submit replaces it with a fresh run), and a
# stale item that reads the SUCCESSOR's record would run the superseded callback against it --
# storing its value as the successor's result while the successor's own item loses its `(PENDING,)`
# claim. The identity therefore comes in from `_register_or_watch!`, which minted it, and is
# compared BEFORE the publish: `register_run!` makes `task_info` the oracle for every fence this run
# performs afterwards (`_deregister_run!`, `_finish_task!`, `_cancel_task!`, `_snapshot_runs`,
# `_run_settled`), so a run that registers a record it does not own has ADOPTED the successor's
# identity for all of them.
#
# It drops no work: `_register_or_watch!` mints a `run_id` only on its `replace_task!` branch and
# each such call yields at most one item or one spawn, so run -> item is 1:1 and a mismatch proves
# a successor exists whose own submit will run it -- or, if its `put!` lost a teardown race, will
# record it terminal instead, or failing both is logged as an orphan (#182 territory).
#
# **Everything under the key's `lock_tasks` stripe** (#198). With the check and the publish as two
# steps and no lock between them, a supersede can land in the gap -- `cancel_task` plus a
# re-submit, which need only that stripe -- and a run that had just verified its ownership then
# publishes over the LIVE SUCCESSOR's entries. Its `finally` deletes them on a fence that now
# matches, leaving a genuinely-running job with no handle: `recover_zombie_tasks!` reads exactly
# that as death and writes FAILED over it, and `cancel_task` can no longer reach its live object.
#
# Every supersede holds the key's stripe (`_register_or_watch!`), and the eviction that makes the
# successor own the slot -- `replace_task!(runtime, ·)` -- happens under it. So a run that reads
# and verifies its ownership under the same stripe finds the slot empty or its own BY
# CONSTRUCTION; no supersede can interleave. The slot, the record and the supersede are all about
# ONE key, which is why a per-key stripe is enough (#711). This is the process-local half of what
# workers §6 says about that lock: it cannot make a read-then-durable-write atomic across
# processes, which is why the run's durable write (`try_transition!`, below in each caller) stays a
# `run_id`-fenced CAS outside this section. What it CAN do is serialise this process's run-handle
# caches against this process's supersede path -- and those caches have no other writer for the
# key. The lock order it adds, stripe -> `active_lock`, is the one `_finish_task!` ->
# `_deregister_run!` already uses.
#
# `register_run!` being a compare-and-set as well is the guard on that argument: under this lock a
# refusal is unreachable in production, so a hit means out-of-band state (the test-only
# registrars) or a refactor that moved the read back outside the lock. That is why it is a
# `@warn` where the identity failure is a `@debug` -- the second is a normal race outcome, the
# first is an invariant that has stopped holding.
#
# **The `PENDING` pre-check.** The only status a record can hold under this run's `run_id` before
# the run starts, other than `PENDING`, is `CANCELLED` -- a `cancel_task` or an abandoned queue
# item (#182) that claimed it first. Declining here rather than at the start CAS means a cancelled
# run never publishes handles at all, on either path.
#
# `nothing` on every decline, never the record: handing the caller the SUCCESSOR's record under
# this run's name would let a value escape under the wrong run's identity (#191).
# No caller reads the return except to test it against `nothing`.
function _claim_run!(runtime::WorkerRuntime, task_key::String, run_id::UUID)
    return lock_tasks(runtime, task_key) do
        task_info = get_task_info(runtime.store, task_key)
        task_info === nothing && return nothing

        if task_info.run_id != run_id
            @debug "Run superseded before it started; not running it" task_key run_id record_run=task_info.run_id
            return nothing
        end

        task_info.status == PENDING || return nothing

        if !register_run!(runtime, task_key, task_info, current_task())
            @warn "Nitro: run-handle slot for a task is held by a foreign run at claim time; " *
                  "declining the run. This is unreachable through the public API -- something " *
                  "registered a live TaskInfo outside `_claim_run!`." task_key run_id
            return nothing
        end

        return task_info
    end
end

_complete_task!(runtime::WorkerRuntime, task_info::TaskInfo, result) =
    _finish_task!(runtime, task_info, COMPLETED; result, progress=100.0)

# Carry the progress the task had reached. A serializing store writes only the columns it
# is given, so omitting it would reset a failed job's "got to 47% and died" to zero there
# while the in-memory store kept it — a store-parity gap and a diagnostic loss.
#
# `exception_type` is the name of what was thrown, for the log line of `log_runs` alone.
_fail_task!(runtime::WorkerRuntime, task_info::TaskInfo, message::String, exception_type::Symbol=:none) =
    _finish_task!(runtime, task_info, FAILED; error=message, progress=task_info.progress, exception_type)

# The message is RENDERED from the run's own token, never passed in: a `message` parameter is what
# would let the async and the queued path record two strings for one event (#183).
#
# In practice the text this stores is a drain's, or a linked request's. A real `cancel_task` claims
# CANCELLED *before* setting the token, so the run's own write here loses its CAS and stores
# nothing; likewise a timeout (terminal FAILED) and a supersede (fails the `run_id` fence).
#
# The reason is read through `_settled_cause`, not `cancel_reason` (#909): the attempt loop reaches
# here from a durable read that found the record CANCELLED (a `cancel_task`, which claims the record
# before it sets the token, or a cancel from another process), so the token can still be unset and
# a linked run's request is checked -- and that check must not throw out of the loop.
_cancel_task!(runtime::WorkerRuntime, task_info::TaskInfo) =
    _finish_task!(runtime, task_info, CANCELLED;
                  error=_cancel_message(_settled_cause(task_info)), progress=task_info.progress)

# Record a queued task that a teardown will never run (#182).
#
# Closing a queue's channel stops new SUBMISSIONS; it does not stop the processor, which would keep
# `take!`-ing whatever is already buffered until the channel raises. Left at that, a teardown
# would START runs that were never in the drain's snapshot: no cancellation token, no wait, and a
# `RUNNING` record published into a runtime that is being torn down. Discarding the backlog
# silently is not the alternative -- those records strand at `PENDING`, and `recover_zombie_tasks!`
# only ever looks at `RUNNING`, so nothing would reap them. Sidekiq and River both stop FETCHING
# first and then settle what is left; this is the settling half.
#
# CANCELLED rather than FAILED: nothing failed, and `FAILED` is what the zombie sweep writes, so
# reusing it would merge two causes under one status. The run never started, so there is no handle,
# no `register_run!`, and no token to set.
#
# **Fenced on the ITEM's `run_id`, and a CAS from `PENDING` only.** This is a terminal write, so
# workers §6 addresses it to a RUN, never to a task id. Re-reading the record and fencing on what
# comes back would be no fence at all -- it would agree with whatever currently owns the key, which
# is exactly the successor this must not cancel. A queued item can outlive its run: `cancel_task`
# makes the record terminal while the item is still buffered, a re-submit then replaces it with a
# fresh run, and that successor may be about to start on the async path where no queue item is
# abandoning anything.
#
# `item.run_id` is what `_register_or_watch!` minted for this item, so no read can drift from it.
# The CAS also makes this idempotent, which it must be: `shutdown!` drains the buffer itself AND
# the processor checks `draining` for anything it had already taken, so one item can reach here
# twice and the second call writes nothing.
function _abandon_queued_item!(runtime::WorkerRuntime, item::QueueItem)
    # First, before a store write that can throw: the item will never run, so it lets go of its
    # request now (#906, `QueueItem.parent`).
    @atomic item.parent = nothing
    return _abandon_unstarted!(runtime, item.task_key, item.run_id)
end

# The write itself, shared with a `submit_task` run that has not started (`_abandon_unstarted_runs!`).
_abandon_unstarted!(runtime::WorkerRuntime, task_id::String, run_id::UUID) =
    try_transition!(runtime.store, task_id, (PENDING,), CANCELLED;
                    run_id, error=_cancel_message(:shutdown), completed_at=current_time_utc())

# Count an item `_abandon_queued_item!` recorded. Its callers do it, once they are out of the stripe.
_record_abandoned!(runtime::WorkerRuntime, item::QueueItem) =
    _record_run!(runtime, _FinishedRun(item.queue_name, item.job_name, item.run_id, CANCELLED,
                                       nothing, nothing, :shutdown, :none))

function _execute_queued_task(runtime::WorkerRuntime, item::QueueItem)
    # The durable read, the #191 identity check against the ITEM's carried `run_id`, and the
    # handle publish, as one critical section under the key's stripe -- see `_claim_run!` for why
    # each of those is the way it is. `nothing` means this run must not start: the record is
    # gone, it belongs to a successor, or it was cancelled before it was dequeued.
    #
    # Every way out of this function gives back the run's capacity reservation (#324), exactly
    # once -- `_release_run!` is idempotent by `run_id` -- except a timed-out callback, which keeps
    # it until it actually returns (`_RunHandoff`, `execution.jl`).
    #
    # The request link (#906) is TAKEN off the item before anything else, so the item has let go
    # of it on every way out below: a declined claim or a throwing store drops it with this frame,
    # and a run holds it on its run object only until its `finally`.
    parent = _take_parent!(item)
    task_info = try
        _claim_run!(runtime, item.task_key, item.run_id)
    catch
        _release_run!(runtime, item.run_id)
        rethrow()
    end
    task_info === nothing && (_release_run!(runtime, item.run_id); return nothing)
    # A queued callback abandoned by its deadline also counts against the RUNTIME cap until
    # it returns: the processor moves on to the next item, so without this each queue could add
    # one still-running callback per timeout, with nothing bounding them.
    handoff = Ref(_RunHandoff(() -> _release_run!(runtime, item.run_id),
                              () -> _count_abandoned!(runtime, item.run_id)))

    # From here `task_info` is a snapshot of THIS run's record -- on `InMemoryWorkerStore` the
    # very object the registry holds, on `PormGWorkerStore` a fresh deserialization of its row.
    # A snapshot, not the record: `progress` and `watchers` can move on before the claim below.
    # Progress is harmless -- the run overwrites it itself. A concurrent grant lands on this
    # object through `add_watcher!`'s mirror, since the handles are already published.
    # Authorization survives either way, because `_visible_record` re-reads the durable record
    # whenever the cached one denies.

    # Starting is a CLAIMED transition, never an unconditional write (#142). `set_task!` has no
    # precondition, so it would overwrite a `cancel_task` that already claimed PENDING ->
    # CANCELLED; the callback would then run and `_complete_task!`'s own CAS succeed from RUNNING,
    # reporting COMPLETED for a task whose caller had been told "Task cancelled". Silent, and not
    # fixable by locking -- the two writes are strictly sequential. The CAS *is* the write, so
    # there is no `set_task!` after it.
    started = current_time_utc()

    # The handles are already published -- `_claim_run!` did it BEFORE this claim of RUNNING,
    # not after, and the order matters. `recover_zombie_tasks!` decides a run is dead from exactly
    # `status == RUNNING && isnothing(get_active_task(id))` and does not hold anything that
    # excludes this function, so a store that reads RUNNING before the handle exists is a window
    # in which a sweep marks a genuinely-live run FAILED -- and the run's real result is then
    # discarded by its own losing CAS. Registering while the record is still PENDING is harmless:
    # that sweep only looks at RUNNING.
    #
    # `try`/`finally`, so this run's handles are released on EVERY exit -- including the two
    # that no terminal write covers: a store exception escaping the claim below (the processor
    # logs it and drops the item, `_spawn_queue_processor`), and the `0:max_attempts` loop
    # falling through when `retry_on_failure=true` with a negative `max_retries`, which
    # `TaskOptions` does not reject. `shutdown!` deliberately KEEPS the handles of runs that have
    # not settled, so a leaked registration could never settle: every later teardown on this
    # runtime would burn its whole `drain_timeout` and then warn about a run that ended long
    # ago (#176).
    #
    # `_deregister_run!` is fenced on `run_id` and idempotent, so this is a no-op on every path
    # `_finish_task!` already covered.
    try
        if parent !== nothing
            # Before the start claim, so the callback's first check already sees the request, as
            # `_execute_task_async` does (#662).
            @atomic task_info.parent = parent
            # A cause the request settled while the item sat in the buffer (#906): nothing has run,
            # so the item is recorded CANCELLED with that reason instead of being started. The
            # write is `_finish_task!`'s run-fenced CAS from `PENDING`, taken INSTEAD of the RUNNING
            # claim below, so the two never race; a concurrent `cancel_task` is the same CAS, and
            # whichever lands first stands. A request that completed while the item waited settled
            # no cause, so the item runs: completion never cancels.
            #
            # The REQUEST's reason, not the run's whole token: a cause of the run's own (a drain's
            # `:shutdown` set after the claim published the handles) takes the path an unlinked
            # item takes, a start that stops at the callback's first check. `cancel_reason` then
            # settles the request's cause on the run's token, so the record's `cancel_reason` reads
            # it and the stored text is that cause's -- unless the run's own token already holds a
            # cause (a drain's `:shutdown`), which wins, first cause first.
            #
            # The dequeue check may run the request's disconnect probe here, outside the attempt
            # loop, so it goes through `_settled_cause` (#909): a probe that throws counts as no
            # cause, and the run starts.
            if _settled_cause(parent) !== :none
                _settled_cause(task_info)
                return _cancel_task!(runtime, task_info)
            end
        end

        # Fenced on the ITEM's identity, never on the record's. `_claim_run!` already proved
        # the two are equal, so this is the same VALUE -- but not the same provenance, and
        # provenance is the rule: workers §6 asks that a fence value come from before the window
        # it guards, and `item.run_id` visibly does while `task_info.run_id` requires the reader
        # to first reconstruct the claim's invariant. It is also what survives a refactor that
        # moves or weakens that check.
        if !try_transition!(runtime.store, task_info.id, (PENDING,), RUNNING;
                            run_id=item.run_id, started_at=started)
            # Cancelled, or the record moved on between the claim and this CAS -- a cross-process
            # cancel, or a supersede that landed after the claim released the lock. (A stale or
            # already-cancelled item never reaches here -- the claim declined it.) The `finally`
            # hands the handles back -- fenced, so we cannot tear down a successor's (#108).
            return task_info
        end

        task_info.status = RUNNING
        task_info.started_at = started

        return _run_attempts!(runtime, task_info, item.callback, item.options, handoff)
    finally
        _deregister_run!(runtime, task_info)
        # Drop the request link once the run is over, cancelled at dequeue included -- see the
        # same clear in `_execute_task_async` for why a finished record must not keep it.
        parent === nothing || (@atomic task_info.parent = nothing)
        _handed_off(handoff[]) || _release_run!(runtime, item.run_id)
    end
end

# The attempt loop of a run that is already RUNNING and owns its handles, shared by the queued
# executor, the async one, and a consumer process's run of a claimed row (#514), whose outcome
# differs only in what "complete" and "cancelled" write.
#
# `handoff` is a `Ref` because each attempt mints a fresh `_RunHandoff` (a timed-out attempt keeps
# its own) and the caller's `finally` must read the LAST one. `on_complete(task_info, result)` and
# `on_cancel(task_info)` are the two outcomes a consumer redirects to a hand-back; the defaults are
# the in-process terminal writes. Every other outcome -- a terminal failure, the last failed
# attempt -- is `_fail_task!` for both.
#
# The attempt's `try` covers the CALLBACK ONLY (#918). With the completing write inside it, a store
# that threw there would read as the callback failing, and `retry_on_failure` would run a callback
# that had already returned again: its email, charge or file once per attempt. A callback that
# returned is never run again by this loop; `_record_outcome!` writes its outcome under its own
# catch, and `on_complete_failed(task_info, exception)` is the third outcome a caller redirects.
# Both paths record `FAILED` once (`_record_unstored_outcome!`): the default here, and a consumer's
# redirect (#1007), which differs only in what a row is left to when that write throws too (the
# consumer's lease, not the zombie sweep). A consumer must not rethrow and leave the row to its
# lease: an `on_lease_expiry = :requeue` queue would then run the callback again.
function _run_attempts!(runtime::WorkerRuntime, task_info::TaskInfo, callback::Function,
                        options::TaskOptions, handoff::Base.RefValue{_RunHandoff};
                        on_complete::Function = (info, result) -> _complete_task!(runtime, info, result),
                        on_cancel::Function = info -> _cancel_task!(runtime, info),
                        on_complete_failed::Function = (info, e) -> _record_unstored_outcome!(runtime, info, e),
                        retries_write::Function = _not_cancelled)
    max_attempts = options.retry_on_failure ? options.max_retries : 0
    @atomic task_info.run_clock = time_ns()       # one run, whatever the attempts (#10)
    for retry_count in 0:max_attempts
        local result
        try
            handoff[] = _RunHandoff(handoff[])       # a fresh one per attempt
            result = timeout_call(callback, task_info; timeout=options.timeout, handoff=handoff[])
        catch error
            # A callback woken by the process's EXIT is not a failed run (#807). Exit runs every
            # finalizer, live `Timer`s included, and a `Timer`'s wakes a callback parked in `sleep`
            # with `EOFError` (#772) -- on the spawned path, the direct `timeout = 0` path and a
            # consumer's run alike, since all three end up here. Recording that FAILED would be wrong
            # twice over: the run did not fail, the process ended under it, and the record is a
            # store write (a database one, on PormG) while thread 1 tears the process down.
            #
            # So write nothing, read nothing and log nothing: checked FIRST, before the store read
            # below. The run stays `RUNNING`, which is what a process that dies mid-run leaves anyway,
            # and the two mechanisms built for that reclaim it -- the next start's
            # `recover_zombie_tasks!`, or, for an `External` queue, lease expiry and its policy.
            # Same predicate, and same reasoning, as `_run_sse_producer` (#777). `task_info` is
            # returned as the fall-through below returns it; nothing reads it at exit.
            process_exiting() && return task_info

            unwrapped = _unwrap_exception(error)

            # NOT dead code, however redundant it looks. `_fail_task!` below would lose
            # its CAS against an already-CANCELLED record anyway -- but without this
            # branch a cancelled task with `retry_on_failure` falls through to the
            # backoff `sleep` and RE-RUNS. This is what short-circuits the retry loop.
            #
            # An `InterruptException` is NOT a cancellation here. Nitro injects none, so one only
            # arrives when the callback itself threw it -- and nothing set a cancel reason for it,
            # so recording it as a cancellation would be a lie about who stopped the job (#127).
            latest_info = get_task_info(runtime, task_info.id)
            if latest_info !== nothing && latest_info.status == CANCELLED
                return on_cancel(task_info)
            end

            # A `checkpoint!` that found this run's token set (#513). Recorded through the
            # same CAS as every other cancellation, so a cause that already decided the record
            # (a `cancel_task`, a supersede) keeps it, and a drain's `:shutdown` is stored as
            # one. Never retried: the token is never reset, so a retry would start cancelled.
            # Only when the token IS set: one the callback built itself is an ordinary failure,
            # for the reason the `InterruptException` note above gives.
            #
            # This check, `_backoff_wait`'s and the one after the backoff are the executor's, made
            # from inside this `catch`, so they read a linked request through `_settled_cause`
            # (#909): a probe that throws there is no cause, not an exception that escapes the loop
            # and strands the record.
            if unwrapped isa TaskCancelledError && _settled_cause(task_info) !== :none
                return on_cancel(task_info)
            end

            # A timeout is terminal on the first attempt. Retrying it cannot help and can
            # harm: nothing stops the attempt that timed out, so `max_retries = 3` would
            # put four copies of the callback on the thread pool at once, sharing one
            # `task_info` and one set of external side effects (#127). The token is not
            # reset between attempts either, so a retry would start pre-cancelled.
            #
            # So are the three `is_unrecoverable` exceptions (#367), recorded FAILED and
            # never rethrown -- see that function's site table (src/errors.jl). A rethrow
            # here would reach the processor's catch-all below, which logs and DROPS the item,
            # leaving its record RUNNING until a zombie sweep. And so is a named job whose name
            # or arguments this process cannot bind (`JobError`, #514): every retry would bind
            # the same text against the same registry and fail the same way.
            if unwrapped isa TaskTimeoutError || unwrapped isa JobError || is_unrecoverable(unwrapped)
                return _fail_task!(runtime, task_info, _store_error_text(runtime.store, unwrapped), nameof(typeof(unwrapped)))
            end

            if retry_count == max_attempts
                return _fail_task!(runtime, task_info, _store_error_text(runtime.store, unwrapped), nameof(typeof(unwrapped)))
            end

            # Cancellation-aware backoff. The check above reads CANCELLED before the wait and never
            # after, and nothing interrupts a plain `sleep`, so a cancel landing inside a 2/4/8s
            # window would re-invoke the user callback on a task that was already cancelled. The
            # wait ends at the deadline or when the token is set, whichever comes first. It parks
            # rather than polls (#568).
            _backoff_wait(task_info, 2.0 ^ (retry_count + 1))

            # The token is process-local, so a cancel issued on another node sets nothing here. One
            # durable read per ATTEMPT covers that.
            if _settled_cause(task_info) !== :none
                return on_cancel(task_info)
            end
            resumed = get_task_info(runtime.store, task_info.id)
            if resumed !== nothing && resumed.status == CANCELLED
                return on_cancel(task_info)
            end
            continue                                  # the next attempt
        end
        # Outside the attempt's `try`: the callback returned. Neither the handoff nor the slot is
        # touched here -- the attempt's handoff is already settled, and the caller's `finally`
        # reads the same last one it did before.
        return _record_outcome!(runtime, task_info, result, on_complete, on_complete_failed, retries_write)
    end

    return task_info
end

# The waits between the attempts of a completing write that throws (#1015): three attempts in all,
# about one blink of a store. Not configurable: nobody has asked for a knob.
const _COMPLETING_WRITE_WAITS = (0.1, 1.0)

# Write the outcome of a callback that RETURNED (#918), under a catch of its own, so a store that
# throws here can never be read as the callback failing and retried. The callback is never run
# again; only the WRITE is retried (#1015).
#
# - `process_exiting()` first, for the reason `_run_attempts!`'s catch gives (#807): no write, no
#   retry, no log, and the record stays `RUNNING` as a crash would leave it.
# - The three `is_unrecoverable` exceptions are recorded `FAILED` and never rethrown, on every path,
#   the consumer's included, as `_run_attempts!`'s terminal arm does for a callback's (#367). See
#   that function's site table (src/errors.jl). Never retried.
# - Anything else is tried again, up to `_COMPLETING_WRITE_WAITS` more times, after a wait that a
#   cancel or a drain ends early (`_backoff_wait`). A consumer passes a `retries_write` that goes on
#   through its own drain (#1240): the run is done, its lease is still renewed, and the alternative is
#   to record a finished job `FAILED` because one write blinked during a deploy. The most common cause is a store that blinked (a
#   dropped connection, a failover), which a second write gets through. A deterministic failure (a
#   result the store cannot serialize) costs those waits and ends the same way: core cannot tell the
#   two apart without naming the store's types, and a bounded retry need not.
#   One `Warn` line per retried write, with the attempt and the exception type's NAME, as the stored
#   message has it (`_unstored_outcome_message`): not `loggable(e)`, whose text is the exception's
#   message, which a store's error can fill with stored values. The last failure is logged in full
#   by `on_complete_failed`.
# - A retry after a write that committed and THEN threw loses `_finish_task!`'s `run_id`-fenced CAS
#   from `(PENDING, RUNNING)`. Every store answers a lost CAS with `false` (the contract's
#   `try_transition!`), and `_finish_task!` then returns the stored record without throwing, so the
#   retry returns the `COMPLETED` record that stands, and nothing is logged as a failure.
# - What is left after the last attempt, or after a cancel or a drain cut the wait short, is
#   `on_complete_failed`'s to decide. It runs inside the `catch`, because the unstored-outcome
#   path reads `catch_backtrace()`. That is also why the wait is inside the `catch`.
function _record_outcome!(runtime::WorkerRuntime, task_info::TaskInfo, result,
                          on_complete::Function, on_complete_failed::Function,
                          retries_write::Function = _not_cancelled)
    attempt = 1
    while true
        try
            return on_complete(task_info, result)
        catch error
            process_exiting() && return task_info
            unwrapped = _unwrap_exception(error)
            is_unrecoverable(unwrapped) && return _record_unstored_outcome!(runtime, task_info, unwrapped)
            if attempt <= length(_COMPLETING_WRITE_WAITS)
                @warn "Nitro.Workers: a run's completing write failed; retrying it" task_id = task_info.id attempt exception_type = nameof(typeof(unwrapped))
                _write_wait(task_info, _COMPLETING_WRITE_WAITS[attempt], retries_write)
                process_exiting() && return task_info
                if retries_write(task_info)
                    attempt += 1
                    continue
                end
            end
            return on_complete_failed(task_info, unwrapped)
        end
    end
end

_not_cancelled(task_info::TaskInfo)::Bool = _settled_cause(task_info) === :none

# The wait between two of those writes. `_backoff_wait` does not wait at all once a cause is set, so a
# run whose writes go on under one sleeps plainly. Exit's own wake (`EOFError`, #772) is the caller's
# `process_exiting()` to see.
function _write_wait(task_info::TaskInfo, seconds::Float64, retries_write::Function)
    (_settled_cause(task_info) === :none || !retries_write(task_info)) && return _backoff_wait(task_info, seconds)
    try
        sleep(seconds)
    catch e
        e isa EOFError || rethrow()
    end
    return nothing
end

# The stored error of a run whose callback returned but whose outcome the store refused (#918).
# One fixed sentence and the exception type's NAME -- never its message, which can quote stored
# values (the reason `_store_error_text` runs a redactor), and never the full type, which can carry
# a value as a parameter (`loggable` names the type the same way).
_unstored_outcome_message(e) =
    string("The callback returned, but its outcome could not be stored (", nameof(typeof(e)), ")")

# Record `FAILED` once for a callback that returned but whose completing write threw (#918), after
# `_record_outcome!` has retried that write (#1015). This write is not retried itself. It is
# `_finish_task!`'s `run_id`-fenced CAS from `(PENDING, RUNNING)`, so when a completing write
# committed and THEN threw, this one loses and the `COMPLETED` record stands.
#
# When this write throws too, the record is left `RUNNING` and nothing escapes: the run is over,
# its caller's `finally` deregisters its handle, and `recover_zombie_tasks!` reads exactly that as a
# dead run. Everything is caught, the three unrecoverable exceptions included, for #367's reason:
# nothing waits on an executor, so a rethrow only fails a detached task or reaches the queue
# processor's "aborted outside task execution" catch (#909 closed the same shape).
#
# A consumer run (#1007) takes the same path, so the guarantee holds whenever the store takes one
# write. When it refuses both, the row is still under the consumer's lease, which is what reclaims
# it: `left_for` names that in the log line ("its lease to expire"), where an in-process run is left
# for the zombie sweep. Positional, not a keyword, so the call stays a plain static one.
function _record_unstored_outcome!(runtime::WorkerRuntime, task_info::TaskInfo, error,
                                   left_for::String = "the zombie sweep")
    @error "Nitro.Workers: a run's callback returned, but its outcome could not be stored; recording it FAILED" task_id = task_info.id exception = (loggable(error), catch_backtrace())
    try
        return _fail_task!(runtime, task_info, _unstored_outcome_message(error), nameof(typeof(error)))
    catch failure
        process_exiting() && return task_info
        @error "Nitro.Workers: a run's outcome could not be stored, nor its failure; leaving it RUNNING for $left_for" task_id = task_info.id exception = (loggable(failure), catch_backtrace())
        return task_info
    end
end

# Park for `seconds`, or until `task_info`'s cancellation token is set (#568). It parks once on an
# `Event`, woken by a `Timer` at the deadline and by `_request_cancel!` through `cancel_waker` (see
# that field for why a cancel cannot slip between the publish and the wait). Do not poll the token
# instead: every 50 ms is twenty wake-ups a second per run backing off, for up to 14 s per run at
# the default retries.
#
# Both checks read a linked request through `_settled_cause` (#909), like the attempt loop it serves.
function _backoff_wait(task_info::TaskInfo, seconds::Float64)
    _settled_cause(task_info) !== :none && return nothing
    woken = Base.Event()
    @atomic task_info.cancel_waker = woken
    timer = Timer(_ -> notify(woken), seconds)
    try
        _settled_cause(task_info) !== :none || wait(woken)
    finally
        close(timer)
        @atomic task_info.cancel_waker = nothing
    end
    return nothing
end

# Top `queue_name`'s processors back up to its concurrency, and return the queue.
#
# Called on every submit (and by `start!` for each declared name), which is also what restarts a
# processor that died: a processor that exits removes itself, and the next submit spawns its
# replacement. Under `queue_lock`, so two submitters cannot both spawn the last slot.
function _start_queue_processor(runtime::WorkerRuntime, queue_name::String)
    queue = _get_or_create_queue(runtime, queue_name)

    lock(get_queue_lock(runtime)) do
        # A dead queue's processors are never topped up. `shutdown!` drops the queue from the
        # registry, so a submit that raced the teardown and still holds it would otherwise spawn a
        # processor that breaks at once on the closed channel.
        (@atomic queue.draining) && return nothing
        filter!(t -> !istaskdone(t), queue.processors)
        while length(queue.processors) < queue.concurrency
            push!(queue.processors, _spawn_queue_processor(runtime, queue, queue_name))
        end
    end

    return queue
end

# One processor: `take!` an item, run it, repeat until the channel is closed. A queue with
# concurrency `k` runs `k` of these over one channel, so items START in FIFO order and at most `k`
# execute at once (#513).
#
# `_spawn_detached`, not `Threads.@spawn` (#209). This matters more than on the async path, not
# less: the processors are spawned by whoever submits FIRST into an unstarted queue
# (`submit_queued_task` -> `_start_queue_processor`), and they then run for the life of the
# process. Inheriting that caller's scope would pin every item this queue ever executes --
# including ones submitted hours later, by anyone -- to a transaction connection that was returned
# to the pool long ago.
function _spawn_queue_processor(runtime::WorkerRuntime, queue::WorkerQueue, queue_name::String)
    qlock = get_queue_lock(runtime)
    return _spawn_detached() do
        me = current_task()
        try
            while true
                item = try
                    take!(queue.channel)
                catch error
                    if error isa InvalidStateException
                        break
                    end
                    rethrow(error)
                end
                # The process is exiting (#807): start nothing. A run woken by the exit returns
                # without a record (`_run_attempts!`), which lands this processor back here with
                # the backlog still buffered -- and claiming the next item would be a store write
                # to `RUNNING`, plus a callback started, while thread 1 tears the process down.
                # The item stays `PENDING`, as a crash would leave it.
                process_exiting() && break
                # The item has left the buffer, so its slot is free for the next submit
                # (#324). Its OWNER's reservation lasts until the run ends.
                _release_queue_slot!(queue)

                # While abandoned queued callbacks fill the runtime cap, hold this item rather
                # than start another beside them (#324). That is what stops a queue of timing-out
                # callbacks from piling up threads one per deadline. It is keyed on those
                # callbacks ALONE -- `_abandoned_saturated` says why not on async load -- and it
                # pauses the PROCESSOR, never a submitter: new submits still fail fast once the
                # buffer fills. The held item is parked on `queue.held`, where `shutdown!` collects
                # it; a teardown also ends the pause, and the item is then abandoned below like any
                # other.
                if _abandoned_saturated(runtime)
                    lock(() -> push!(queue.held, item), qlock)
                    _await_unsaturated(runtime, queue)
                    lock(qlock) do
                        i = findfirst(x -> x === item, queue.held)
                        i === nothing || deleteat!(queue.held, i)
                    end
                end

                # BEFORE `_mark_queue_task_started!` and before `_execute_queued_task`'s
                # `_claim_run!`, so once `draining` is visible no further run starts,
                # publishes a handle into the runtime being torn down, and claims RUNNING with
                # nothing waiting on it (#182). A processor that read `false` a moment before
                # `shutdown!` set it can still register after `_snapshot_runs` -- the window is
                # narrowed, not closed, exactly as workers §5 says of the zombie sweep.
                #
                # `shutdown!` drains the buffer itself, so what this actually catches is the
                # narrow case that loop cannot reach: an item this processor had ALREADY taken
                # when the teardown began. `_abandon_queued_item!` is idempotent, so the two
                # abandoners cannot fight over one item.
                if (@atomic queue.draining)
                    try
                        _abandon_queued_item!(runtime, item) && _record_abandoned!(runtime, item)
                    catch error
                        @error "Worker queue item abandoned but not recorded during teardown" exception=(loggable(error), catch_backtrace()) queue_name=queue_name task_key=item.task_key
                    end
                    _release_run!(runtime, item.run_id)    # after the `catch`: never skipped
                    continue
                end

                _mark_queue_task_started!(runtime, queue, item.task_key)
                try
                    _execute_queued_task(runtime, item)
                catch error
                    # One bad item must never take the processor down. This loop is the only
                    # thing draining its share of the queue and nothing restarts it until the next
                    # submission, so an escaping exception strands every item behind it. Callback
                    # failures are already converted to FAILED inside _execute_queued_task;
                    # reaching here means the *store* threw — a failed metadata read, say. Log it,
                    # drop the item, keep draining.
                    @error "Worker queue item aborted outside task execution" exception=(loggable(error), catch_backtrace()) queue_name=queue_name task_key=item.task_key
                finally
                    _mark_queue_task_finished!(runtime, queue, item.task_key)
                end
            end
        finally
            lock(qlock) do
                i = findfirst(t -> t === me, queue.processors)
                i === nothing || deleteat!(queue.processors, i)
            end
        end
    end
end
