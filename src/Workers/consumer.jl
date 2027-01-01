# ── The consumer process (#514) ──────────────────────────────────────────────────────────────
#
# `consume!` is the entry point of a process that runs an app's `External(…)` queues: it claims
# their runs from the shared store under a lease, runs them, and keeps the leases alive. The web
# process only records the submits. Design record: docs/design/workers-external-consumer.md §5–§7.
#
# Three kinds of task, and what each owns:
#
# * the CLAIM LOOP (`:default`, detached): claims while a queue has a free slot, and parks on
#   `wake` when there is nothing to claim. It is the only task that claims, so a slot count it
#   reads cannot be raised behind its back.
# * one RUN TASK per claimed run (`:default`, detached): binds the named job and runs the shared
#   attempt loop. Its outcome is a terminal write, or a hand-back (`release_claim!`) when a stop it was
#   told of (`:shutdown`) or a lost lease (`:lease_lost`) ended it, which leaves it wanted.
# * the HEARTBEAT (`:interactive`): one `renew_leases!` per tick for every run the process holds,
#   then, every third of the lease, `requeue_expired!`. On the interactive thread because a
#   CPU-bound job holds a `:default` thread without yielding (#467), and a starved heartbeat turns
#   a healthy run into a stolen one.
#   It is the one Nitro loop placed there on purpose (concurrency §3), and it is pinned to an
#   interactive thread other than thread 1, where a SIGTERM runs the drain on top of whatever
#   thread 1 is doing (#636, `_heartbeat_thread`).
#
# Nothing here runs the unleased zombie sweep. Every row a web process runs in-process has no
# `claimed_by` and no handle in THIS process, so the sweep would fail the web's live jobs (§3).

# One run this process holds. `info` is the claimed run's own object: its cancel token is how the
# heartbeat and the drain reach the job, and its `progress` is what the heartbeat persists.
# `lease_until` is the expiry this process last wrote, at the claim and then at each renewal the
# store kept. Only the heartbeat reads or moves it, to say how late a renewal was (#666).
mutable struct _HeldRun
    const info::TaskInfo
    const queue::String
    const claimed_at::Float64          # `time()` when the claim returned
    lease_until::DateTime
end

mutable struct ConsumerHandle{S <: AbstractWorkerStore}
    const app::App
    # Used for its store and for the terminal writes it fences (`_finish_task!`); it is never
    # started, so it has no queue, no processor and no cleanup scheduler.
    const runtime::WorkerRuntime{S}
    const consumer_id::String
    const queues::Vector{Pair{String, Int}}       # name => this process's concurrency
    const placements::Dict{String, External}
    # Every external queue the app declares, not only the consumed ones: `requeue_expired!`
    # fails a leased row whose queue it has no policy for.
    const policies::Dict{String, LeasePolicy}
    const lease_seconds::Float64
    const heartbeat_seconds::Float64   # between two renewals, at most a third of the lease (#1231)
    const poll_seconds::Float64
    const drain_timeout::Float64
    # The recycle bounds (§7): past either, or idle under `exit_when_idle`, the consumer stops
    # claiming and exits once the runs it holds have finished.
    const max_runs::Union{Nothing, Int}
    const max_rss_mb::Union{Nothing, Float64}
    const exit_when_idle::Bool

    # Under `lock`. `held` is what the heartbeat renews and the drain cancels. `busy` is each
    # queue's occupied slots, and outlives a `held` entry when a deadline abandoned a callback:
    # the run is recorded and no longer renewed, but its callback still holds a thread
    # (`_RunHandoff`), so the slot stays taken until it returns.
    const lock::ReentrantLock
    const held::Dict{UUID, _HeldRun}
    const busy::Dict{String, Int}
    const poisoned::Set{String}
    @atomic held_count::Int          # `length(held)`, readable without the lock by the drain's wait

    # A clock no later than the one a claim in flight stamps its lease from, published before the
    # store is called and cleared once the run is in `held`. Until then no heartbeat snapshot has
    # the run, while its row is already RUNNING under that lease, so the tick's adjudication must
    # not read a clock past it (#666, `_heartbeat_tick!`). Only the claim loop writes it.
    @atomic claim_clock::Union{Nothing, DateTime}

    const wake::Base.Event            # the claim loop's park: its timer, a freed slot, a stop
    # The heartbeat's park: it waits on `beat_timer` itself, which `_wake_heartbeat!` closes for
    # the end of the drain and the last straggler, and `beat_wake` latches a wake that lands
    # between two parks. Not an `Event` woken by a `Timer(cb)`, as the claim loop is: that
    # callback task inherits the heartbeat's stickiness and sticks to whichever thread first
    # schedules it, often thread 1, which the heartbeat is pinned off (#636).
    @atomic beat_wake::Bool
    @atomic beat_timer::Union{Nothing, Timer}
    const stop_requested::Base.Event  # what `consume!` waits on
    @atomic stop_flag::Bool           # set with it, for the park that never enters the scheduler
    # `consume!`'s main task waits for a stop outside the scheduler (`_park_until_stop!`, #677).
    # Off for `require_interactive = false`, which is the tests' and the benches' path, on Windows,
    # and when libuv's loop could not be moved off thread 1 (`_start_io_thread!`).
    const parks_off_scheduler::Bool
    @atomic stopping::Bool            # no more claims
    # The drain clears it when it ends. The heartbeat then runs on until the last held run settles
    # (`_keeps_beating`), so a run a timed-out drain left going keeps its lease in a live process.
    @atomic beating::Bool
    @atomic drained::Bool             # the drain has begun; a second caller waits for it
    @atomic finished::Bool            # the drain has ended, however it ended
    @atomic runs_started::Int         # runs `_start_run!` accepted, what `max_runs` counts
    # An adjudication (`requeue_expired!`) has succeeded since the start. `exit_when_idle` waits
    # for it: an idle exit after a failed one would leave a crashed predecessor's expired run
    # unclaimed until the next start.
    @atomic adjudicated::Bool
    # `time_ns()` when the last adjudication began, however it ended. The start's writes it before
    # the heartbeat exists, and then only the heartbeat reads or writes it (`_adjudication_due`).
    adjudicated_ns::UInt64
    # The bound that began a recycle, and then the one that ended it: `:none` until a recycle
    # begins, and `exit_reason` stays `:stopped` unless a recycle ran to its end, so a stop that
    # cut one short reads as a stop.
    @atomic recycle_reason::Symbol
    @atomic exit_reason::Symbol
    claim_task::Union{Nothing, Task}
    heartbeat_task::Union{Nothing, Task}
    # Held for the consumer's lifetime on the Julia versions `_needs_wake_guard` names, closed by
    # the drain. See `_consumer_wake_guard`.
    const wake_guard::Union{Nothing, Timer}
    # Stops the log flush, `nothing` when the output is no file (`_start_consumer_log_flush!`).
    log_flush_stop::Union{Nothing, Function}
end

const CONSUMER_DEFAULT_LEASE = Dates.Second(60)

# JuliaLang/julia#63882 (#586): on Julia 1.13.0-rc3 through 1.13.3, a task parked on a `Timer`
# does not wake while every `:default` thread runs a `yield()`ing loop, as long as its timer is the
# only live libuv handle. A consumer parks both its loops on one-shot `Timer`s, and its jobs are
# exactly those loops when they follow the "yield every few ms" advice. A consumer never calls
# `serve`, so it does not get `serve`'s guard: it holds its own never-firing `Timer`, under the same
# gate (`_needs_wake_guard`), so the gate's upper bound, 1.13.4, is one line for both.
_consumer_wake_guard() = (_WAKE_GUARD_FORCED[] || _needs_wake_guard()) ? Timer(typemax(Int32)) : nothing

# An interrupt, however a store wrapped it. PormG hands back a Ctrl-C that landed inside a query as
# a `DatabaseError` whose `cause` is the `InterruptException`, so a bare `isa` test would log the
# press as a failed tick and lose the stop request. Every catch below asks this instead.
_is_interrupt(e) = e isa InterruptException ||
    (hasproperty(e, :cause) && getproperty(e, :cause) isa InterruptException)

_positive_seconds(x::Real, what::String) = (isfinite(x) && x > 0) ? Float64(x) :
    throw(ArgumentError("`$what` must be a positive duration, got $x"))
_positive_seconds(p::Dates.Period, what::String) = _positive_seconds(Dates.toms(p) / 1000, what)

# Three chances to renew before a lease runs out: a longer heartbeat would leave fewer (#1231).
function _heartbeat_seconds(heartbeat, lease_seconds::Float64)
    third = lease_seconds / 3
    heartbeat === nothing && return third
    seconds = _positive_seconds(heartbeat, "heartbeat")
    seconds <= third || throw(ArgumentError(
        "`heartbeat` must be at most a third of the lease ($(round(third; digits = 3)) s for a lease " *
        "of $lease_seconds s), so a late renewal still comes before the lease runs out, got $heartbeat"))
    return seconds
end

# Unique per process start: a restarted consumer must not renew the previous one's leases.
_default_consumer_id() = string(first(gethostname(), 128), ":", getpid(), ":", first(string(uuid4()), 8))

"""
    consume!(app::App; store, queues, lease = Second(60), heartbeat = <a third of lease>,
             consumer_id = <host:pid:random>, drain_timeout = WORKER_DRAIN_TIMEOUT_SECONDS,
             poll_interval = Second(1),
             max_runs = nothing, max_rss_mb = nothing, exit_when_idle = false,
             log_runs = false) -> Symbol

Run `app`'s `External(…)` queues in **this** process, until it is told to stop
([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). It is the consumer's entry point: the
same app code as the web process, the same setup function, and no `serve`.

```julia
# consumer.jl, started with `julia -t 5,2 --project consumer.jl`
using MyApp, Nitro, Nitro.Workers
app = MyApp.build_app()
MyApp.setup_workers!(app)                  # declare_queues! + register_job!, as the web process does
consume!(app; store = pormg_nitro_worker(), queues = ["heavy" => 4])
```

`queues` lists the queues this process runs, each with **this process's** concurrency: `"heavy"
=> 4` runs up to four of its runs at once here, and two consumers with `4` run eight. Each queue
must be declared `External(…)` on `app`.

What it does:

- **Claims** each queue's oldest runs from the shared store, under a **lease** of `lease`, while
  it has a free slot, and checks again every `poll_interval` when there is nothing to claim.
- **Runs** each one as its named job, with the queue's `External(…; options)`.
- **Keeps the leases alive** from a heartbeat on the interactive thread, every `heartbeat` (a third
  of the lease unless you set it), and persists each run's `update_progress!` with it. A shorter
  `heartbeat` moves progress and delivers a cancel sooner under the same lease, for one small store
  write per tick while it holds a run. It must be positive and at most a third of the lease. A
  healthy run whose heartbeat is late by more than the lease, for instance through a garbage-collection pause that long, can be taken
  back and run again: **the lease must exceed the worst pause your jobs cause**, and a fresh
  process's first claim, which compiles its whole path and can take seconds on a loaded host.
- **On SQLite, leave a `:default` thread free.** PormG runs every SQLite statement on one `:default` task,
  the heartbeat's renewal included, so CPU-bound jobs that fill every `:default` thread without yielding
  let healthy leases expire, and their runs then run twice. Run fewer jobs than
  `Threads.nthreads(:default)`. On PostgreSQL the renewal stays on the interactive thread.
- **Adjudicates expired leases** by each queue's `on_lease_expiry`, once before the first claim and
  then every third of the lease, whatever the `heartbeat`, so a crashed consumer's runs are
  re-queued or failed.
- **Tells a job why it must stop.** A run whose lease is no longer this process's reads, at its
  next [`checkpoint!`](@ref), the reason from the store: `:user` for a `cancel_task`,
  `:lease_lost` when its lease was taken back and the run will happen again, `:superseded`
  otherwise. Cancellation reaches a consumer at the next heartbeat, not at once.

**Stopping.** A supervisor's `SIGTERM`, a `SIGINT` (Ctrl-C), or an interrupt in a REPL drains the
consumer: it stops claiming, sets `:shutdown` on every run it holds, keeps renewing their leases
for up to `drain_timeout` seconds, and returns. What becomes of a run that ends in that window depends on
whether its job was told of the stop ([#1240](https://github.com/PingoLee/Nitro.jl/issues/1240)):

- **It stopped early**: [`checkpoint!`](@ref) ended it, or it asked `cancel_requested` or `cancel_reason`,
  was told, and returned. It is **handed back** to its queue, so the next consumer runs it again. The attempt
  its claim took is given back too, so a deploy never uses up `max_attempts`, and one `@info` line names the task
  and its queue.
- **It returned without having asked**: it ran to its end, and is recorded `COMPLETED`.
- **It threw an error of its own**: that is a failure, as at any other time.

A run the stop reaches before it starts is handed back unrun. A run still going when `consume!` returns **in a
process that lives on**, as in a
REPL, keeps being renewed until it returns, and is settled then by the same rules: it finishes under a live
lease, and no other consumer runs it at the same time. A run that never returns keeps its lease,
and the heartbeat, for as long as the process lives. A run still going when the process
exits keeps its lease until it expires, and is then re-queued or failed by its queue's policy. On
Windows a terminate is a hard kill that runs no hook, so there a stopped consumer's runs wait for
their leases to expire, as after a crash.

**Refused before anything starts** (`ArgumentError`): no `queues`; a queue `app` does not declare
`External(…)`; a store without the claim capability or one no other process can read
(`InMemoryWorkerStore`); and **a process with fewer than two interactive threads**: start it
with `julia -t k,2`. The heartbeat runs on the second, where a job cannot take its thread. The
first, thread 1, must stay idle: on a `SIGTERM`, Julia runs the drain on top of whatever thread 1
is doing at that instant, and a heartbeat caught there mid-compile or mid-renewal hung the drain
([#636](https://github.com/PingoLee/Nitro.jl/issues/636)). So, outside Windows, `consume!` holds
thread 1 outside Julia's scheduler while it waits, and moves libuv's event loop, for the rest of
the process, to a thread of its own (`Base.Experimental.make_io_thread`): a signal caught inside the
scheduler hung the drain too ([#677](https://github.com/PingoLee/Nitro.jl/issues/677)). **Thread 1 runs no task until
`consume!` returns**, so start the app's own background tasks with `Threads.@spawn`, never `@async`
or `Timer(callback)` from the script's top level, which are tied to thread 1 and would not run.

**Recycling** ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). A process's memory rises to
its heaviest run's peak and stays there until a full collection runs, which an idle consumer,
allocating little, may not trigger for a long time. A long-lived consumer can be told to make way for
a fresh one:

- `max_runs = n`: after it has started `n` runs;
- `max_rss_mb = m`: once the process's **peak** resident memory, `Sys.maxrss()`, passes `m`
  MiB. It is checked when a run finishes and before each claim pass. **The peak never goes down**: once
  a run has taken the process past `m`, the consumer recycles after the runs it holds, even if a
  garbage collection has since given that memory back to the OS. So `m` bounds the heaviest run
  so far, not the current size. A bound the process is already past when `consume!` is called is
  refused, since it would end every start before its first run;
- `exit_when_idle = true`: when every queue answers "nothing to claim" **and** it holds no run,
  so never under a running job, nor after a claim that failed. Checked only once expired leases
  have been adjudicated, so a crashed predecessor's run whose lease has expired is back in its
  queue first. While the store keeps failing, it waits rather than exits.

Past a bound it **stops claiming and waits for the runs it holds to finish**: no `:shutdown`, no
`drain_timeout`, their leases still renewed. A callback a deadline abandoned counts as still
running until it returns, as under `exit_when_idle`. Then `consume!` returns, the script ends, and a
supervisor starts a fresh process. A stop request during that wait drains as above.
`consume!(app; …, max_runs = 1, exit_when_idle = true)` is the **one-shot** consumer an external
scheduler starts for rare heavy jobs: it runs one, or none if there is nothing to run, and exits.

**Seeing what it ran.** `log_runs = true` writes one `@info` line per run it finishes, with the queue,
the job name, the status, the wait and the run time ([`WorkerRuntime`](@ref) lists the fields). A
consumer serves no HTTP, so this line is how its runs are seen: [`queue_metrics`](@ref) in the web
process counts only what the web process finished. A run it hands back to its queue has no line.

When the output goes to a file, which Julia buffers, it is written out about once a second and each time a
run ends, so a hard kill loses little of it.

It returns why it ended: `:max_runs`, `:max_rss`, `:idle`, or `:stopped` for a stop request,
which includes one that cut a recycle short.

A consumer never runs the zombie sweep: the web process's in-process runs look exactly like
zombies from here.
"""
function consume!(app::App; store::AbstractWorkerStore, queues::AbstractVector,
                  lease::Union{Real, Dates.Period} = CONSUMER_DEFAULT_LEASE,
                  heartbeat::Union{Nothing, Real, Dates.Period} = nothing,
                  consumer_id::AbstractString = _default_consumer_id(),
                  drain_timeout::Real = WORKER_DRAIN_TIMEOUT_SECONDS,
                  poll_interval::Union{Real, Dates.Period} = Dates.Second(1),
                  max_runs::Union{Nothing, Integer} = nothing,
                  max_rss_mb::Union{Nothing, Real} = nothing,
                  exit_when_idle::Bool = false,
                  log_runs::Bool = false)
    # The keywords are named, not forwarded (#607): `_start_consumer`'s `require_interactive =
    # false` turns off the interactive-thread refusal, and only the tests and the heartbeat bench
    # may reach it.
    c = _start_consumer(app; store, queues, lease, heartbeat, consumer_id, drain_timeout, poll_interval,
                        max_runs, max_rss_mb, exit_when_idle, log_runs)
    # A supervisor's SIGTERM, and a SIGINT outside a REPL, end the process through `exit`, which
    # runs the `atexit` hooks but never returns to the wait below (probed on 1.12 and 1.13: a hook
    # can still spawn and wait on tasks on other threads). So the drain is registered here, at call
    # time, never in a module body. After a normal return it finds the drain done and returns.
    atexit(() -> _drain!(c))
    return _await_consumer!(c)
end

# Everything `consume!` does after the start, apart from the `atexit` hook: wait for a stop
# request, drain, and say why it ended. Separate so the in-process tests run the same path.
function _await_consumer!(c::ConsumerHandle)
    try
        _park_until_stop!(c)
    finally
        _drain!(c)
    end
    return @atomic c.exit_reason
end

# How often the park below looks at the stop flag: the most a stop request waits to be seen.
const _PARK_POLL_MICROSECONDS = UInt32(50_000)

# Where `consume!`'s main task waits for a stop (#677). A SIGTERM runs the `atexit` drain on thread
# 1, at whatever instruction thread 1 is on (#636). A main task parked in `wait` leaves thread 1 in
# the scheduler, and thread 1 is the one thread that runs libuv's loop. A signal that lands while
# that loop runs a timer callback (the jobs' `sleep`, the claim loop's poll) starts the drain
# holding the libuv lock and that `Timer`'s lock. The drain's first `timedwait` then runs the loop
# again, which takes that `Timer`'s lock and spins for ever. Every other thread waits on the libuv
# lock behind it, so no timer fires again, and the drain and its runs both stop: the drain logged
# that it began, then nothing. Thread 1 asleep in the scheduler is not safe either: a probe that
# moved the loop off it, but still parked in `wait`, hung inside `pthread_cond_wait`.
#
# So thread 1 never enters the scheduler while it waits: it sleeps in the OS, in a GC-safe call, and
# reads a flag, while the loop runs on a thread of its own (`_start_io_thread!`). It polls, against
# the "park, do not poll" rule (concurrency §3), because a park is the hazard. A SIGTERM then always
# lands in `usleep`, holding nothing, and a Ctrl-C still arrives as an `InterruptException` when the
# call returns (probed on 1.12.7 and 1.13.2). A bare-Julia probe in the consumer's shape hung 8
# times in 300 parked in `wait`, and 0 in 300 parked as here. The cost is that thread 1 runs no task
# while `consume!` waits, so a task sticky to it, an `@async` or a `Timer(cb)` started from the main
# task, waits until `consume!` returns. Thread 1 is an interactive thread, so a non-sticky
# `:interactive` task shares the heartbeat's thread rather than landing on an idle thread 1.
#
# What it does not cover: after a normal stop (a recycle, `exit_when_idle`), the drain runs on
# thread 1 inside the scheduler, so a SIGTERM during that drain can still land where this one did.
function _park_until_stop!(c::ConsumerHandle)
    # Only on thread 1, the thread a signal's exit takes over. Anywhere else the scheduler is safe,
    # and a park outside it would hold a thread the tasks need.
    off = c.parks_off_scheduler && Threads.threadid() == 1
    # The park and a `wait` look the same from outside; the two-process test reads this record.
    @debug "Nitro.Workers: consumer parks" consumer_id = c.consumer_id off_scheduler = off
    if !off
        wait(c.stop_requested)
        return nothing
    end
    while !(@atomic c.stop_flag)
        @ccall gc_safe = true usleep(_PARK_POLL_MICROSECONDS::UInt32)::Cint
    end
    return nothing
end

# Outside a threaded region, only thread 1 runs libuv's blocking loop: parked outside the scheduler,
# it would leave every `Timer`, `sleep` and socket wait in the process unwoken. The park above is
# safe only with the loop on another thread, which `Base.Experimental.make_io_thread` starts (1.12
# and 1.13): an adopted thread in the `:foreign` pool, which runs no task and changes no pool's
# thread count. Once per process, since the loop moves for good: a second caller gets the first
# one's answer. `false` when the thread cannot be started, or has not joined within a few seconds,
# and the consumer then waits in the scheduler. Parking with the loop still on thread 1
# would stop every timer in the process, the heartbeat's included.
const _IO_THREAD_LOCK = ReentrantLock()
const _IO_THREAD_STATE = Ref{Union{Nothing, Bool}}(nothing)   # `nothing` until it is tried

function _start_io_thread!()
    @lock _IO_THREAD_LOCK begin
        state = _IO_THREAD_STATE[]
        state === nothing || return state
        return _IO_THREAD_STATE[] = _try_io_thread()
    end
end

function _try_io_thread()
    isdefined(Base.Experimental, :make_io_thread) || return false
    try
        before = Threads.maxthreadid()
        Base.Experimental.make_io_thread()
        # It returns before the thread exists. Joining is all that can be observed: the thread
        # takes the loop (`jl_set_io_loop_tid`) as its next step, and the main task parks only
        # after the first claim pass, long after.
        timedwait(() -> Threads.maxthreadid() > before, 5.0; pollint = 0.01) === :ok && return true
        @warn "Nitro.Workers: libuv's loop had not moved off thread 1 within 5 s, so the consumer " *
              "waits in the scheduler, where a SIGTERM can hang its drain (#677)"
    catch e
        @warn "Nitro.Workers: could not move libuv's loop off thread 1, so the consumer waits in the " *
              "scheduler, where a SIGTERM can hang its drain (#677)" exception = (loggable(e), catch_backtrace())
    end
    return false
end

function _start_consumer(app::App; store::AbstractWorkerStore, queues::AbstractVector,
                         lease::Union{Real, Dates.Period} = CONSUMER_DEFAULT_LEASE,
                         heartbeat::Union{Nothing, Real, Dates.Period} = nothing,
                         consumer_id::AbstractString = _default_consumer_id(),
                         drain_timeout::Real = WORKER_DRAIN_TIMEOUT_SECONDS,
                         poll_interval::Union{Real, Dates.Period} = Dates.Second(1),
                         max_runs::Union{Nothing, Integer} = nothing,
                         max_rss_mb::Union{Nothing, Real} = nothing,
                         exit_when_idle::Bool = false,
                         log_runs::Bool = false,
                         require_interactive::Bool = true)
    isempty(queues) && throw(ArgumentError(
        "consume! needs at least one queue to run, like `queues = [\"heavy\" => 4]`"))
    specs = _queue_specs(queues)
    declared = Dict{String, External}(_app_external_queues(app))
    placements = Dict{String, External}()
    for (name, _) in specs
        placement = Base.get(declared, name, nothing)
        placement === nothing && throw(ArgumentError(
            "queue \"$name\" is not declared External(…) on this app. Call the setup function that " *
            "declares it, `declare_queues!(app, [\"$name\" => External(…)])`, before `consume!`: " *
            "the web process and the consumer must read their placements from one place"))
        placements[name] = placement
    end
    _check_external_store(store, Pair{String, External}[name => p for (name, p) in placements])
    if require_interactive && Threads.nthreads(:interactive) < 2
        throw(ArgumentError(
            "consume! needs two interactive threads: start the consumer with `julia -t k,2`. Its " *
            "lease heartbeat needs one of its own, which a CPU-bound job would otherwise starve " *
            "until healthy runs lose their leases, and thread 1 must stay idle, because a SIGTERM " *
            "runs the drain on top of whatever thread 1 is doing, which can hang it"))
    end
    drain_timeout >= 0 || throw(ArgumentError("`drain_timeout` must be >= 0, got $drain_timeout"))
    lease_seconds = _positive_seconds(lease, "lease")
    heartbeat_seconds = _heartbeat_seconds(heartbeat, lease_seconds)
    poll_seconds = _positive_seconds(poll_interval, "poll_interval")
    _check_consumer_id(consumer_id)
    max_runs === nothing || max_runs >= 1 ||
        throw(ArgumentError("`max_runs` must be at least 1, or `nothing` for no bound, got $max_runs"))
    max_rss_mb === nothing || (isfinite(max_rss_mb) && max_rss_mb > 0) ||
        throw(ArgumentError("`max_rss_mb` must be a positive number of MiB, or `nothing` for no bound, got $max_rss_mb"))
    # A bound the process is already past would end every start before its first run, and a
    # restarting supervisor would then restart it for ever.
    if max_rss_mb !== nothing && _rss_mb() > max_rss_mb
        throw(ArgumentError("`max_rss_mb = $max_rss_mb` is below this process's peak resident " *
                            "memory before its first run ($(round(Int, _rss_mb())) MiB), so the consumer would exit " *
                            "without running anything. Raise it above the process's floor"))
    end

    # Not declared on it, since this runtime submits nothing, but its rows are there from the start.
    runtime = WorkerRuntime(store; log_runs)
    _seed_metrics!(runtime.metrics, first.(specs))
    c = ConsumerHandle(app, runtime, String(consumer_id), specs, placements,
                       Dict{String, LeasePolicy}(name => p.policy for (name, p) in declared),
                       lease_seconds, heartbeat_seconds, poll_seconds, Float64(drain_timeout),
                       max_runs === nothing ? nothing : Int(max_runs),
                       max_rss_mb === nothing ? nothing : Float64(max_rss_mb), exit_when_idle,
                       ReentrantLock(), Dict{UUID, _HeldRun}(), Dict{String, Int}(), Set{String}(), 0,
                       nothing, Base.Event(true), false, nothing, Base.Event(), false,
                       # The loop moves before the first claim, long before the main task parks.
                       require_interactive && !Sys.iswindows() && _start_io_thread!(),
                       false, true, false, false, 0, false, time_ns(), :none, :stopped, nothing, nothing,
                       _consumer_wake_guard(), nothing)

    # Every start has a stop on every path (#427): a claim loop that fails to start must not
    # leave the heartbeat it started renewing nothing for ever, nor the guard open.
    try
        thread = _heartbeat_thread()
        # Before the first claim, so a consumer that finds nothing to do still adjudicates its
        # crashed predecessor's run (§3). On the heartbeat's thread, not this one: this task runs
        # on thread 1, which a SIGTERM's exit path takes over wherever it is (#636), and a first
        # store call compiles and takes the store's locks.
        if thread === nothing
            _consumer_requeue!(c)
        else
            # Unwrapped, so a failure reads as the inline call's would (only an interrupt a store
            # wrapped gets past `_consumer_requeue!`'s own catch).
            try
                wait(_spawn_pinned(() -> _consumer_requeue!(c), thread))
            catch e
                throw(_unwrap_exception(e))
            end
        end

        c.heartbeat_task = errormonitor(thread === nothing ?
            _spawn_detached(() -> _heartbeat_loop(c); pool = Threads.nthreads(:interactive) > 0 ? :interactive : :default) :
            _spawn_pinned(() -> _heartbeat_loop(c), thread))
        _start_consumer_log_flush!(c)
        c.claim_task = errormonitor(_spawn_detached(() -> _claim_loop(c)))
    catch
        _stop_consumer_log_flush!(c)
        @atomic c.beating = false
        _wake_heartbeat!(c)
        c.wake_guard === nothing || close(c.wake_guard)
        rethrow()
    end
    @info "Nitro.Workers: consumer started" consumer_id = c.consumer_id queues = c.queues lease_seconds heartbeat_seconds max_runs max_rss_mb exit_when_idle
    return c
end

# A consumer calls no `serve`, so `serve`'s flush of a log that goes to a file (#1199) never starts here:
# this one writes it out once a second, for as long as the consumer runs. It runs on `:default`, off
# thread 1 (concurrency §2), so jobs that hold every `:default` thread hold it back too. That is why
# `_run_claimed!` also flushes when a run ends: what a run logged is in the file before its slot goes to
# the next one, which may be the one that gets the process killed.
function _start_consumer_log_flush!(c::ConsumerHandle)
    (_trimmed() || !_logs_to_file()) && return nothing     # a trimmed image prints no records
    start, stop = _janitor(flush_logs, Dates.Second(1), "Workers", "consumer log flush", "interval";
                           on_interrupt = () -> _request_stop!(c))
    c.log_flush_stop = stop
    start()
    return nothing
end

function _stop_consumer_log_flush!(c::ConsumerHandle)
    stop = c.log_flush_stop
    stop === nothing && return nothing
    c.log_flush_stop = nothing
    stop()
    flush_logs()
    return nothing
end

# -- Claiming --

function _request_stop!(c::ConsumerHandle)
    @atomic c.stop_flag = true
    notify(c.stop_requested)
    return nothing
end

# -- Recycling (§7) --
#
# Not a drain: a recycle stops the claims and lets the held runs finish, with no cancel token and
# no timeout, and the heartbeat keeps their leases. The drain that `consume!` runs afterwards then
# finds nothing held. The first bound reached names the recycle; a later one changes nothing.
# Nothing held and no slot taken, read under the lock `_start_run!` holds while it registers a
# run: a run being registered is either counted here or sees `stopping` and is given back.
_settled(c::ConsumerHandle) =
    lock(() -> isempty(c.held) && all(==(0), values(c.busy)), c.lock)

function _begin_recycle!(c::ConsumerHandle, reason::Symbol)
    # A drain that has begun owns the stop; a bound reached during it is not a recycle.
    (@atomic c.drained) && return nothing
    (@atomicreplace c.recycle_reason :none => reason).success || return nothing
    @atomic c.stopping = true
    notify(c.wake)
    @info "Nitro.Workers: consumer recycling: no more claims; it exits once its runs finish" consumer_id = c.consumer_id reason runs_held = (@atomic c.held_count)
    _finish_recycle_if_settled!(c)
    return nothing
end

# Called whenever a slot frees, and once when a recycle begins. Settled, not merely nothing held:
# a callback a deadline abandoned is no longer held, but it still runs on a thread and keeps its
# slot, and a recycle that exited under it would end the process on top of it. The same condition
# `exit_when_idle` reads. Only a recycle that ran to its end sets `exit_reason`, so a stop request
# that cut it short still reads `:stopped`.
function _finish_recycle_if_settled!(c::ConsumerHandle)
    reason = @atomic c.recycle_reason
    (reason === :none || (@atomic c.drained)) && return nothing
    _settled(c) || return nothing
    @atomic c.exit_reason = reason
    _request_stop!(c)
    return nothing
end

# The tests set `_RSS_OVERRIDE_MB` to move the reading across a bound without allocating a
# process's peak; `NaN` reads the real one.
const _RSS_OVERRIDE_MB = Ref(NaN)
_rss_mb() = isnan(_RSS_OVERRIDE_MB[]) ? Sys.maxrss() / 2^20 : _RSS_OVERRIDE_MB[]

function _check_rss!(c::ConsumerHandle)
    bound = c.max_rss_mb
    bound === nothing && return false
    _rss_mb() > bound || return false
    _begin_recycle!(c, :max_rss)
    return true
end

function _free_slot(c::ConsumerHandle, queue::String, k::Int)
    return lock(c.lock) do
        !(queue in c.poisoned) && Base.get(c.busy, queue, 0) < k
    end
end

# Every run frees its slot here, at once or, when a deadline abandoned its callback, when that
# callback returns: so this is where a recycle learns the consumer has settled.
function _release_slot!(c::ConsumerHandle, queue::String)
    lock(c.lock) do
        n = Base.get(c.busy, queue, 0)
        c.busy[queue] = max(n - 1, 0)
    end
    notify(c.wake)
    _finish_recycle_if_settled!(c)
    return nothing
end

function _claim_loop(c::ConsumerHandle)
    while !(@atomic c.stopping)
        # The `try` is inside the `while` (#169): one bad pass costs a poll interval, never the
        # loop. A dead claim loop under a live heartbeat would be a consumer that never claims
        # again and never exits, which a supervisor reads as healthy.
        try
            # Before each pass, not only when a run ends: a consumer whose start-up already passed
            # the bound must not take a run it would then hold past it.
            _check_rss!(c) && break
            claimed = false
            answered = true
            for (queue, k) in c.queues
                (@atomic c.stopping) && break
                _free_slot(c, queue, k) || continue
                run, ok = try
                    run, ok, claim_s = _claim_one(c, queue)
                    run === nothing || _start_run!(c, run, queue; claim_s)
                    run, ok
                finally
                    # `_start_run!` cleared it with the run registered; this is every other path.
                    @atomic c.claim_clock = nothing
                end
                answered &= ok
                claimed |= run !== nothing
            end
            # Claimed something: look again at once, there may be more. Otherwise park until a
            # slot frees, the poll interval passes, or a stop.
            claimed && continue
            # Idle means every queue answered "nothing to claim", nothing is held, and no slot is
            # still taken by a callback a deadline abandoned (`busy` outlives `held`). This loop
            # is the only one that starts runs, so that stays true until it claims again. It also
            # waits for one successful adjudication, so a crashed predecessor's expired run is
            # back in its queue before "nothing to claim" is believed.
            if c.exit_when_idle && answered && (@atomic c.adjudicated) && _settled(c)
                _begin_recycle!(c, :idle)
                break
            end
            timer = Timer(_ -> notify(c.wake), c.poll_seconds)
            try
                (@atomic c.stopping) || wait(c.wake)
            finally
                close(timer)
            end
        catch e
            if _is_interrupt(e)
                @warn "Nitro.Workers: an interrupt (Ctrl-C) reached the consumer's claim loop; draining"
                _request_stop!(c)
                return nothing
            end
            @error "Nitro.Workers: a consumer's claim pass failed; retrying after the poll interval" exception = (loggable(e), catch_backtrace())
            # Parked like the normal path, so a drain cuts it short. Inside its own `try`: an
            # interrupt here must still become a stop request, not end the task.
            try
                timer = Timer(_ -> notify(c.wake), c.poll_seconds)
                try
                    (@atomic c.stopping) || wait(c.wake)
                finally
                    close(timer)
                end
            catch e2
                _is_interrupt(e2) || rethrow()
                _request_stop!(c)
                return nothing
            end
        end
    end
    return nothing
end

# The claimed run, or `nothing`; whether the store answered; and how long the call took, for
# `_start_run!`'s log. A claim that threw says nothing about whether the queue is empty, so
# `exit_when_idle` must not read it as idle. Before the store is called, a clock no later than the
# one the lease is stamped from is published in `claim_clock`, for the heartbeat.
function _claim_one(c::ConsumerHandle, queue::String)::Tuple{Union{Nothing, TaskInfo}, Bool, Float64}
    # Published first, read second, so the clock the lease is stamped from is never earlier than
    # the one a heartbeat can see (`_heartbeat_tick!`).
    published = current_time_utc()
    @atomic c.claim_clock = published
    # `max`: a wall clock stepped back between the two reads must not stamp an earlier lease.
    clock = max(current_time_utc(), published)
    t0 = time()
    try
        run = claim_next!(c.runtime.store, queue, c.consumer_id; lease_seconds = c.lease_seconds, now = clock)
        return (run, true, time() - t0)
    catch e
        _is_interrupt(e) && throw(InterruptException())
        if e isa ClaimPoisonedError
            # Stop, never retry (§11): the store fails at most one undecodable row per call, so a
            # retry loop would fail the whole backlog one row at a time. The other queues go on.
            lock(() -> push!(c.poisoned, queue), c.lock)
            @error "Nitro.Workers: this consumer stopped claiming from a queue: two of its head " *
                   "rows in one claim did not decode, so the cause is probably not the rows. " *
                   "Inspect them before restarting the consumer" queue consumer_id = c.consumer_id exception_type = e.exception_type
            # The queue leaves the claim rotation, so this refusal does not keep the consumer
            # from being idle.
            return (nothing, true, time() - t0)
        else
            @error "Nitro.Workers: a claim failed; retrying on the next poll" queue exception = (loggable(e), catch_backtrace())
        end
        return (nothing, false, time() - t0)
    end
end

function _start_run!(c::ConsumerHandle, run::TaskInfo, queue::String; claim_s::Float64 = 0.0)
    lease_until = something(run.lease_expires_at, current_time_utc() + _lease_period(c.lease_seconds))
    # Under the same lock the drain snapshots `held` with, and checking `stopping` there: a run
    # claimed while the drain began is either in the snapshot, or given straight back here. The
    # claim's clock is cleared under it too, so a heartbeat that read no clock in flight before
    # its snapshot finds this run in that snapshot (`_heartbeat_tick!`).
    accepted = lock(c.lock) do
        # A run given back keeps the bound until its hand-back is done: the claim loop's
        # `finally` clears it then.
        (@atomic c.stopping) && return false
        @atomic c.claim_clock = nothing
        c.held[run.run_id] = _HeldRun(run, queue, time(), lease_until)
        @atomic c.held_count = length(c.held)
        c.busy[queue] = Base.get(c.busy, queue, 0) + 1
        return true
    end
    # When the claim returned past its own lease (#666), `claim_s` against the lease says so.
    @debug "Nitro.Workers: consumer claimed a run" consumer_id = c.consumer_id task_id = run.id run_id = run.run_id queue lease_until claim_s = round(claim_s; digits = 3) accepted at = Dates.now(Dates.UTC)
    accepted || return (_hand_back!(c, run, queue); nothing)
    errormonitor(_spawn_detached(() -> _run_claimed!(c, run, queue)))
    # Counted once the run is held, so the recycle it begins waits for it.
    started = @atomic c.runs_started += 1
    c.max_runs !== nothing && started >= c.max_runs && _begin_recycle!(c, :max_runs)
    return nothing
end

# -- Running a claimed run --

# A run that this process's stop, or the loss of its lease, ended early is still wanted: it goes back
# to its queue rather than to a terminal state (§7). Read through `_settled_cause`, never the public
# `cancel_reason`, which records that the JOB was told (`told`, #1240).
_gives_back(info::TaskInfo) = _settled_cause(info) in (:shutdown, :lease_lost)

# The same for a job that RETURNED. Under a stop, one that was never told of it ran to its end, and its
# result is stored; one that was told may have returned early, and only running it again is safe. A lost
# lease gives back either way: the run is another's by now, and the write loses its fence.
function _gives_back_result(info::TaskInfo)
    cause = _settled_cause(info)
    return cause === :lease_lost || (cause === :shutdown && (@atomic info.told))
end

function _hand_back!(c::ConsumerHandle, info::TaskInfo, queue::String)
    t0 = time()
    try
        # Outside `lock_tasks`, as every claim operation must be (workers §2).
        released = release_claim!(c.runtime.store, info.id, info.run_id)
        # A hand-back has no bound (#1240), so this line is how a job that goes back at every deploy is
        # noticed. Whoever finishes the run counts it.
        released && @info "Nitro.Workers: a run was handed back to its queue" task_id = info.id queue
        @debug "Nitro.Workers: consumer hand-back" consumer_id = c.consumer_id task_id = info.id released elapsed_s = round(time() - t0; digits = 3) at = Dates.now(Dates.UTC)
    catch e
        _is_interrupt(e) && throw(InterruptException())
        @error "Nitro.Workers: a consumer could not hand a run back; its lease will expire instead" task_id = info.id exception = (loggable(e), catch_backtrace())
    end
    return info
end

function _run_claimed!(c::ConsumerHandle, run::TaskInfo, queue::String)
    placement = c.placements[queue]
    handoff = Ref(_RunHandoff(() -> _release_slot!(c, queue)))
    t0 = time()
    try
        if _gives_back(run)
            # The drain reached this run before its task started: give it back without running it.
            _hand_back!(c, run, queue)
        elseif run.job_name === nothing
            # Only a named job can be submitted to an external queue (#514), so a row without one
            # was written by something else. Recorded, never left to bounce between consumers.
            _fail_task!(c.runtime, run, "External run has no named job, so no consumer can run it")
        else
            callback = _job_run(c.app, something(run.job_name), something(run.job_args, "null"))
            _run_attempts!(c.runtime, run, callback, placement.options, handoff;
                on_complete = (info, result) -> _gives_back_result(info) ? _hand_back!(c, info, queue) :
                                                                    _complete_task!(c.runtime, info, result),
                on_cancel = info -> _gives_back(info) ? _hand_back!(c, info, queue) :
                                                        _cancel_task!(c.runtime, info),
                # A completing write that threw: the callback returned, so once `_record_outcome!`
                # has retried the write (#1015, the in-process path's retry) it is recorded FAILED
                # once, through the `run_id`-fenced write an in-process run takes (#918, #1007).
                # Left to the lease instead, an `on_lease_expiry = :requeue` queue would run the
                # callback again. When that write throws too, the row stays under this process's
                # lease, as a crash would leave it, and the log line says both writes failed. An
                # unrecoverable exception (a Ctrl-C), wrapped or not, takes `_record_outcome!`'s own
                # arm, on this path as on the in-process one (#367, #917).
                on_complete_failed = (info, e) -> _record_unstored_outcome!(c.runtime, info, e,
                                                                            "its lease to expire"),
                # This consumer's own stop does not cut those retries short (#1240).
                retries_write = info -> _settled_cause(info) in (:none, :shutdown))
        end
    catch e
        _is_interrupt(e) && throw(InterruptException())
        # A store write that threw outside the outcome's own handling (the completing write's
        # failure is recorded above, #1007). The lease is still this process's and will run out,
        # and `requeue_expired!` then decides the run by its queue's policy.
        @error "Nitro.Workers: a consumer run ended without a recorded outcome; its lease will expire" task_id = run.id exception = (loggable(e), catch_backtrace())
    finally
        # Whether the job saw a stop, and why: a drain that hangs after it began (#677) shows here
        # whether its run ever returned.
        @debug "Nitro.Workers: consumer run ended" consumer_id = c.consumer_id task_id = run.id cancel_reason = _settled_cause(run) told = (@atomic run.told) elapsed_s = round(time() - t0; digits = 3) at = Dates.now(Dates.UTC)
        emptied = lock(c.lock) do
            delete!(c.held, run.run_id)
            @atomic c.held_count = length(c.held)
            isempty(c.held)
        end
        # The last straggler of a drain that timed out: the heartbeat stops now, not a tick later.
        emptied && !(@atomic c.beating) && _wake_heartbeat!(c)
        flush_logs()              # `_start_consumer_log_flush!` says why here
        # The bound first: freeing the slot wakes the claim loop, which must already see it. The
        # release also finishes a recycle this run was the last of; a handed-off slot is released,
        # and the recycle finished, when the abandoned callback returns.
        _check_rss!(c)
        _handed_off(handoff[]) || _release_slot!(c, queue)
    end
    return nothing
end

# -- The heartbeat --

# Until the drain ends, and then until the last run it left going returns (#607). In a REPL the
# process outlives `consume!`, and so do those runs: unrenewed, their leases would expire, and
# another consumer would run them again while they still run here.
_keeps_beating(c::ConsumerHandle) = (@atomic c.beating) || (@atomic c.held_count) > 0

# Where the heartbeat runs: the last interactive thread, pinned (#636). Thread 1 is where a
# SIGTERM runs the `atexit` drain, on top of whatever task thread 1 was running, and that task
# never resumes. A heartbeat there was found compiling, so the drain never started, and holding
# the store's write lock mid-renewal, so the drain's hand-backs waited for it until they timed
# out. `nothing` without a second interactive thread, which only `require_interactive = false`
# reaches: the tests and the benches.
_heartbeat_thread() = (n = Threads.nthreads(:interactive)) >= 2 ? n : nothing

# Wakes the heartbeat early: latched, then the park's timer closed. The two sides order
# themselves through the atomics, so a wake is never lost: either this sees the timer the
# heartbeat parks on and closes it, or the heartbeat, publishing that timer first, sees the latch.
function _wake_heartbeat!(c::ConsumerHandle)
    @atomic c.beat_wake = true
    timer = @atomic c.beat_timer
    timer === nothing || close(timer)
    return nothing
end

# One park: until the tick's timer fires or `_wake_heartbeat!` closes it. The task waits on the
# `Timer` itself, so its wake is scheduled straight onto the heartbeat's own thread; no callback
# task exists to land on thread 1.
function _heartbeat_park!(c::ConsumerHandle)
    timer = Timer(c.heartbeat_seconds)
    @atomic c.beat_timer = timer
    try
        (@atomicswap c.beat_wake = false) && return nothing
        _keeps_beating(c) || return nothing
        try
            wait(timer)
        catch e
            # A closed timer is a wake, not an error.
            e isa EOFError || rethrow()
        end
    finally
        close(timer)
    end
    return nothing
end

function _heartbeat_loop(c::ConsumerHandle)
    interrupted = false
    while _keeps_beating(c)
        try
            _heartbeat_park!(c)
            # A park the process's EXIT ended is not a wake (#881). Exit finalizes every live
            # `Timer`, this park's included, and the wait returns with `EOFError` (#772), as it
            # does for a `_wake_heartbeat!`. Ticking then would renew leases, a store write (a
            # database one, on PormG) while thread 1 tears the process down. So stop, writing and
            # closing nothing: the runs left unrenewed expire, and their queues' policies decide
            # them, as after a crash. Same predicate as the attempt loop and the queue processor
            # (#807). It returns rather than breaks, past the wake guard, a `Timer` that exit
            # finalizes anyway.
            process_exiting() && return nothing
            _keeps_beating(c) || break
            _heartbeat_tick!(c)
        catch e
            if _is_interrupt(e)
                # A Ctrl-C lands on thread 1, which a pinned heartbeat never runs on (#636), but
                # an unpinned one can (`require_interactive = false`), and a store can hand one
                # back wrapped. It is a stop request: start the drain and keep renewing until it
                # ends, since the drain is what needs the leases alive (§6).
                interrupted || @warn "Nitro.Workers: an interrupt (Ctrl-C) reached the consumer's " *
                                     "lease heartbeat; draining. Runs that stop are handed back to their queues"
                interrupted = true
                _request_stop!(c)
                continue
            end
            @error "Nitro.Workers: a consumer heartbeat failed; retrying on the next one" exception = (loggable(e), catch_backtrace())
        end
    end
    # After a drain that timed out, this loop outlives the drain, so it closes the wake guard
    # itself: it is the last of the two loops the guard is for. Closing twice is harmless.
    c.wake_guard === nothing || close(c.wake_guard)
    return nothing
end

# The adjudication keeps its own pace, a third of the lease, under a shorter `heartbeat` (#1231): an
# expired lease is another consumer's, and looking for one more often finds nothing sooner than its
# expiry. The tick nearest that third takes it, hence the half heartbeat; under the default every tick
# is due. Paced by the monotonic clock, which a stepped wall clock does not move.
_adjudication_due(c::ConsumerHandle) =
    (time_ns() - c.adjudicated_ns) / 1e9 >= c.lease_seconds / 3 - c.heartbeat_seconds / 2

function _heartbeat_tick!(c::ConsumerHandle)
    store = c.runtime.store
    # The tick's adjudication reads the clock HERE, before the renewal (#623). A renewal stamps
    # its leases from the time it was called, and a slow one, a first call that compiles under
    # load or a store waiting on a lock, can return after the lease it wrote has already run out.
    # Adjudicating against a reading taken after it would then take back this process's own runs
    # while they still ran. Against this earlier one, a lease this tick renewed is never expired yet.
    # The renewal keeps its own, later reading, so its lease is as long as it can be: what a slow
    # renewal still risks is another process's adjudicator, the case the lease length exists for.
    now = current_time_utc()
    # Then a claim in flight, then the snapshot, in that order (#666). A claim's row is RUNNING
    # under its lease before the run is in `held`, and a first claim that compiles, or one
    # waiting on the store, can return after that lease has run out: a tick whose snapshot missed
    # the run would take it back from this very process while it was still claiming it. Each run in no
    # snapshot is one of three: in flight at this read (claiming, or being handed back after a
    # claim the drain refused), so `claiming` is at or before the clock its lease was stamped
    # from and bounds the adjudication below; registered before it, which
    # `_start_run!` does under the lock that clears the clock, so it IS in the snapshot; or
    # published after it, so its lease was stamped from a clock read after `now` (`_claim_one`
    # publishes first and reads its clock second) and cannot be expired at `now`.
    claiming = @atomic c.claim_clock
    held = lock(() -> collect(values(c.held)), c.lock)
    # Two lines per tick when debug logging is on for Nitro (#623): one as it begins, and one with
    # how many runs it renewed, how many the store kept and how long each store call took. That
    # tells a heartbeat that never ticked from a renewal that blocked on the store, which shows as
    # a begin with no end.
    tick_start = time()
    # A claim in flight bounds it only once the claim has outlasted its own lease: the lease it
    # stamped, `claiming + lease` at the earliest, is not expired at that instant (an expiry is
    # strictly before the adjudication's clock), and every other expired lease is still taken.
    # A millisecond less, so a store that rounds the stored expiry down cannot tie it.
    adjudicate_at = claiming === nothing ? now :
        min(now, claiming + _lease_period(c.lease_seconds) - Dates.Millisecond(1))
    claiming_s = claiming === nothing ? 0.0 : Dates.value(now - claiming) / 1000
    renew_s = 0.0
    # How much of the renewal was the JIT: tells a first call compiling from a store waiting on a
    # lock. Process-wide, and it counts only while `Base.cumulative_compile_timing(true)` is on,
    # which the two-process test's child turns on; otherwise it reads 0.
    renew_compile_s = 0.0
    kept_count = -1
    @debug "Nitro.Workers: consumer heartbeat tick begins" consumer_id = c.consumer_id held = length(held) thread = Threads.threadid() at = Dates.now(Dates.UTC)
    # Each step on its own, as in the drain (#608): a failed renewal, or one run's failed lookup,
    # must not hold back the other runs' signals nor this tick's adjudication.
    if !isempty(held)
        # A renewal that comes after the lease this process last wrote has run out: another
        # process's adjudicator may already have taken the run back (#623, #666).
        for h in held
            h.lease_until < now || continue
            @debug "Nitro.Workers: consumer renewal is late" consumer_id = c.consumer_id task_id = h.info.id late_s = Dates.value(now - h.lease_until) / 1000 since_claim_s = round(time() - h.claimed_at; digits = 3) at = Dates.now(Dates.UTC)
        end
        renewals = LeaseRenewal[LeaseRenewal((h.info.id, h.info.run_id, Float64(@atomic h.info.progress)))
                                for h in held]
        # Renew first, adjudicate second: a heartbeat that was itself late must not take back its
        # own leases before it renews them. The adjudication reads `now`, for the reason above.
        # The renewal's own clock is read here and handed to the store, so a kept lease's expiry
        # is known exactly.
        renewed_at = current_time_utc()
        kept = try
            t0 = time()
            ct0 = first(Base.cumulative_compile_time_ns())
            k = Set{UUID}(renew_leases!(store, c.consumer_id, renewals; lease_seconds = c.lease_seconds, now = renewed_at))
            renew_s = time() - t0
            renew_compile_s = (first(Base.cumulative_compile_time_ns()) - ct0) / 1e9
            kept_count = length(k)
            k
        catch e
            _is_interrupt(e) && throw(InterruptException())
            @error "Nitro.Workers: a consumer's lease renewal failed; retrying on the next heartbeat" runs = length(renewals) exception = (loggable(e), catch_backtrace())
            nothing
        end
        # A failed renewal says nothing about which runs were lost, so nothing is looked up.
        if kept !== nothing
            lease_until = renewed_at + _lease_period(c.lease_seconds)
            for h in held
                if h.info.run_id in kept
                    h.lease_until = lease_until
                    continue
                end
                try
                    reason = _lost_claim_reason(store, h.info)
                    # The take-back itself (#666), which otherwise shows only as `held` falling.
                    @debug "Nitro.Workers: a run this consumer holds is no longer its own" consumer_id = c.consumer_id task_id = h.info.id reason late_s = Dates.value(now - h.lease_until) / 1000 since_claim_s = round(time() - h.claimed_at; digits = 3) at = Dates.now(Dates.UTC)
                    reason === nothing || _request_cancel!(h.info, reason)
                catch e
                    _is_interrupt(e) && throw(InterruptException())
                    @error "Nitro.Workers: a consumer could not read why a run's renewal missed; retrying on the next heartbeat" task_id = h.info.id exception = (loggable(e), catch_backtrace())
                end
            end
        end
    end
    # Once the drain has ended, the heartbeat only keeps the runs it left going alive (#607): a
    # consumer that returned claims nothing and adjudicates nothing.
    t0 = time()
    (@atomic c.beating) && _adjudication_due(c) && _consumer_requeue!(c, adjudicate_at)
    @debug "Nitro.Workers: consumer heartbeat tick" consumer_id = c.consumer_id held = length(held) thread = Threads.threadid() kept = kept_count renew_s = round(renew_s; digits = 3) renew_compile_s = round(renew_compile_s; digits = 3) requeue_s = round(time() - t0; digits = 3) claiming_s = round(claiming_s; digits = 3) tick_s = round(time() - tick_start; digits = 3) at = Dates.now(Dates.UTC)
    return nothing
end

# Why a run this process holds is no longer its own to run, read from the stored record (§6):
#
# | stored record                                   | reason        |
# |-------------------------------------------------|---------------|
# | this run, `CANCELLED`                           | the cancel's own reason (`:user` for `cancel_task`) |
# | another run, same `created_at` (re-queued, re-claimed) | `:lease_lost` |
# | another run, a new `created_at` (re-submitted)  | `:superseded` |
# | gone (released or pruned)                       | `:superseded` |
# | this run, another terminal state                | `:superseded` |
#
# `nothing` when the record still says this run is RUNNING: the renew missed for a reason that
# did not change the record, and the next tick renews it.
function _lost_claim_reason(store::AbstractWorkerStore, info::TaskInfo)
    rec = get_task_info(store, info.id)
    rec === nothing && return :superseded
    if rec.run_id == info.run_id
        rec.status == RUNNING && return nothing
        if rec.status == CANCELLED
            reason = _cancel_reason_from_error(rec.error)
            return reason === :none ? :superseded : reason
        end
        return :superseded
    end
    return rec.created_at == info.created_at ? :lease_lost : :superseded
end

function _consumer_requeue!(c::ConsumerHandle, now::DateTime = current_time_utc())
    c.adjudicated_ns = time_ns()
    try
        tally = _requeue_and_record!(c.runtime, now; policies = c.policies)
        @atomic c.adjudicated = true
        if tally.requeued + tally.failed > 0
            @info "Nitro.Workers: expired leases adjudicated" consumer_id = c.consumer_id requeued = tally.requeued failed = tally.failed unknown_queue = tally.unknown_queue
        end
    catch e
        _is_interrupt(e) && throw(InterruptException())
        @error "Nitro.Workers: a consumer's lease adjudication failed; retrying at the next one" exception = (loggable(e), catch_backtrace())
    end
    return nothing
end

# -- Stopping --

# The drain (§7): stop claiming, set `:shutdown` on every held run, and wait up to `drain_timeout`
# for them. Each run that ends in the window settles itself: handed back if its job was told of the stop,
# recorded if it ran to its end (`_gives_back_result`). Runs still going when it ends keep the heartbeat
# renewing their leases until they return, and settle themselves then (#607); a process that exits first takes them with it, and their leases expire. It runs
# once: a second caller -- the `atexit` hook after a normal return, or a stop while it runs --
# waits for the first. It never throws (#427): every failure is logged and the stop still completes.
function _drain!(c::ConsumerHandle)
    if !(@atomicreplace c.drained false => true).success
        # Bounded: if the first drain cannot finish -- a second signal landed on the very task
        # running it, so the `atexit` hook runs on top of it -- the process must still exit.
        try
            timedwait(() -> (@atomic c.finished), c.drain_timeout + 10; pollint = 0.05)
        catch
        end
        return nothing
    end
    try
        try
            @atomic c.stopping = true
            notify(c.wake)
            snapshot = lock(() -> collect(values(c.held)), c.lock)
            # Where a drain got to, when debug logging is on (#623): a drain the `atexit` hook ran
            # on top of an interrupted task has been seen to hang before its first `@info`.
            @debug "Nitro.Workers: consumer drain begins" consumer_id = c.consumer_id runs = length(snapshot) task = string(current_task()) at = Dates.now(Dates.UTC)
            for h in snapshot
                _request_cancel!(h.info, :shutdown)
                # One per run, after its token is set: a drain that hangs after "begins" (#677)
                # shows here whether it got as far as its wait.
                @debug "Nitro.Workers: consumer drain: shutdown requested" consumer_id = c.consumer_id task_id = h.info.id at = Dates.now(Dates.UTC)
            end
            # The predicate reads an atomic, never the lock: it runs on a timer, and a run task
            # holds the lock to deregister itself, which is how it settles.
            timedwait(() -> (@atomic c.held_count) == 0, c.drain_timeout; pollint = 0.05)
            left = @atomic c.held_count
            @debug "Nitro.Workers: consumer drain wait ended" consumer_id = c.consumer_id runs_left = left at = Dates.now(Dates.UTC)
            if left > 0
                @warn "Nitro.Workers: the consumer's drain timed out with runs still going. The " *
                      "heartbeat keeps renewing their leases until they return; if the process " *
                      "exits first, the leases expire and their queues' policies decide" consumer_id = c.consumer_id runs = left
            end
        catch e
            if _is_interrupt(e)
                @warn "Nitro.Workers: a second interrupt reached the consumer's drain; stopping without waiting further"
            else
                @error "Nitro.Workers: the consumer's drain failed; stopping anyway" exception = (loggable(e), catch_backtrace())
            end
        end
    finally
        # Each step on its own, so none of them can keep the next from running.
        @atomic c.beating = false
        _wake_heartbeat!(c)
        notify(c.wake)
        hb = c.heartbeat_task
        try
            # Not for a heartbeat that still renews runs the drain left going: it ends when they do.
            hb === nothing || timedwait(() -> istaskdone(hb) || (@atomic c.held_count) > 0, 5.0; pollint = 0.05)
            claim = c.claim_task
            claim === nothing || timedwait(() -> istaskdone(claim), 5.0; pollint = 0.05)
            @info "Nitro.Workers: consumer stopped" consumer_id = c.consumer_id reason = (@atomic c.exit_reason) runs_still_renewed = (@atomic c.held_count)
        catch e
            _is_interrupt(e) || @error "Nitro.Workers: the consumer's stop did not finish cleanly" exception = (loggable(e), catch_backtrace())
        end
        _stop_consumer_log_flush!(c)
        # Last, once both loops are done parking: they are what it guards. A heartbeat still
        # renewing closes it itself when it ends.
        (hb === nothing || istaskdone(hb)) && c.wake_guard !== nothing && close(c.wake_guard)
        @atomic c.finished = true
    end
    return nothing
end
