# Workers

`Nitro.Workers` provides an in-process task runtime for work that should not block the request/response path.

Use it when a request needs to trigger work that may take longer than you want to keep the client waiting, such as:

- generating reports
- importing data files
- sending webhook batches
- refreshing cached aggregates
- keeping one kind of job in order, or bounding how many of them run at once

It is not a separate worker service or distributed job system. The runtime lives inside the same Nitro server process and is tied to the server lifecycle.

## What Workers Are For

Without workers, a handler like this keeps the HTTP request open until the slow work finishes:

```julia
using Nitro

function slow_report(req::Request)
    sleep(10)
    return Res.json(Dict("status" => "done"))
end
```

That is fine for very short work, but it becomes a poor fit when the job takes seconds or minutes.

With `Nitro.Workers`, the handler can submit the work and return immediately:

```julia
using Nitro
using Nitro.Workers

app = App(mod = @__MODULE__)

function start_report(req::Request)
    task_id = submit_task(app, "report-42", task_info -> begin
        sleep(10)
        return Dict("report_id" => 42, "status" => "ready")
    end, Owner("user-1"))

    return Res.json(Dict("task_id" => task_id); status=202)
end
```

The client gets a task id right away and can poll for status later.

Every call in this guide passes the [`App`](@ref) first. That is how a task call finds the worker
runtime `worker_startup(app)` installed, with the store and the policy you gave it. An App with no
runtime installed is refused with `WorkerUnavailableError` (a `503` over HTTP); it is never quietly
served by some other runtime ([#322](https://github.com/PingoLee/Nitro.jl/issues/322)).

!!! warning "The returned id is not the key you passed in"
    `submit_task` and `submit_queued_task` namespace the key by its owner, so the
    id above is `"user-1::report-42"`, not `"report-42"`. Always poll and cancel with the
    **returned** value. See [Task Keys And Deduplication Scope](@ref).

## Immediate vs Queued Tasks

Nitro supports two worker patterns.

### `submit_task`

Use `submit_task(...)` when jobs can run independently.

- suitable for parallel work
- deduplicates by `task_key`, within one user by default
- subject to the queue authorizer under the name `DEFAULT_QUEUE_NAME` (`"default"`)
- useful for imports, exports, notifications, and one-off background processing

```julia
task_id = submit_task(app, "refresh-dashboard", () -> begin
    sleep(2)
    return "ok"
end, Owner("user-1"))
```

### `submit_queued_task`

Use `submit_queued_task(...)` when jobs of one kind must not all run at once: either strictly one
at a time, or at most `k` at a time.

- starts jobs in the order they were submitted
- runs at most the queue's **concurrency** at once; a bare queue name is one at a time
- useful for per-customer jobs, report pipelines, jobs that must not overlap, and CPU-bound work

```julia
task_id = submit_queued_task(app, "reports", "report-42", task_info -> begin
    sleep(2)
    return Dict("queue" => "reports", "task" => task_info.id)
end, Owner("user-1"))
```

Different queues can still run independently.

A queue name must be **declared** before anything is submitted to it: list it in
`worker_startup(app; queues=[...])` (or `start!(app; queues=[...])`). A submit to any other name is
refused with `AuthorizationError`, a `403`, because every queue name gets processor tasks that
live as long as the runtime. See [Worker Limits](@ref).

A declared name is either a bare string, which runs one job at a time in order, or `name => k`,
which runs up to `k` jobs at once:

```julia
worker_startup(app; queues = ["reports", "compute" => max(Threads.nthreads(:default) - 2, 1)])
```

Jobs on `"compute"` still start in submission order, but finish in whatever order they finish. A
queue's concurrency is fixed once it is declared; declaring the same name again with another `k`
is an `ArgumentError`. See [CPU-Bound Jobs](@ref) for why this is the tool for heavy work.

This was `submit_sequential_task` until a queue could run more than one job
([#513](https://github.com/PingoLee/Nitro.jl/issues/513)).

## Named Jobs

A closure cannot leave the process that built it. A **named job** can: it is registered on the
`App` under a name, with a typed argument struct, and submitted as `Job(name, args)` in place of
the closure ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). The arguments are stored
with the task as JSON and bound back to the declared type when the run starts.

```julia
@kwdef struct FitArgs
    dataset_id::Int
    epochs::Int = 10
end

# Called once at startup, before `serve`: never from a module body.
function setup_workers!(app)
    register_job!(app, "fit_model", FitArgs) do task_info, args
        fit(args.dataset_id; epochs = args.epochs, on_batch = () -> checkpoint!(task_info))
    end
end

setup_workers!(app)
serve(app; middleware = [worker_startup(app; queues = ["heavy" => 2])])

# in a handler
task_id = submit_queued_task(app, "heavy", "fit-42", Job("fit_model", FitArgs(dataset_id = 42)), Owner(uid))
```

**Argument types evolve additively only.** Once a queue runs in a separate worker process, a job
queued by one version of your app may be run by the next one during a rolling deploy. Follow the
rule from the first named job, so that moving a queue out of process never needs a type change.
The new type must still bind the JSON the old one wrote:

- **add** fields, each **with a default** (`@kwdef`, as `epochs` above);
- **never rename, remove or retype** a field.

A run whose arguments do not bind is recorded `FAILED` with a `JobError` that names the job and
the argument type, so you can see which deploy broke the contract. It is never retried, because a
retry would bind the same text and fail the same way. The error never quotes the argument values.
The same applies when the process running the job has no registration for its name.

What is checked, and where:

| Check | When | Outcome |
|---|---|---|
| The queue authorizer allows the caller, and the queue is declared | submit, first | `AuthorizationError`, as for a closure |
| The name is registered on this `App` | submit | `ArgumentError`, nothing written |
| `args` is an instance of the registered type | submit | `ArgumentError`, nothing written |
| `args` serializes through the store's JSON path (depth limit 512) and binds back to the type, like a `Json{T}` body but with no field cap, since the arguments are your own data | submit | `ArgumentError`, nothing written; the message names the type, never the values |
| The stored arguments bind to the type registered **when the run starts** | run | `FAILED` with a `JobError`, never retried |
| A name registered twice, empty, or longer than 255 characters; a type that is not a concrete struct or holds a `Symbol`; a handler with no `(task_info, args)` method | `register_job!` | `ArgumentError` |

Named jobs work on any queue and with `submit_task`, and they share a queue with closures. A `Job`
is submitted through its `App` (`submit_task(app, …)`), because the `App` owns the registry: two
`App`s in one process do not share job names. Closures stay fully supported for work that will
only ever run in this process. Prefer the named form for anything you might later want to run
in a separate worker process, where a closure cannot go.

## External Queues

A queue's **placement** says where its runs execute. By default that is this process. A queue
declared `External(…)` runs in a **separate consumer process** instead, which isolates the web
process from the job's CPU, its garbage collection, its memory and its crashes
([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). The web process only records the
submit in the shared store; a consumer claims the run from there, under a lease, and runs it.

Placement is configuration. Declare the queues with `declare_queues!`, in the same setup
function as the jobs, which the web process and the consumer both call:

```julia
function setup_workers!(app)
    declare_queues!(app, ["email", "heavy" => External(on_lease_expiry = :requeue)])
    register_job!(app, "fit_model", FitArgs) do task_info, args
        fit(args.dataset_id; epochs = args.epochs, on_batch = () -> checkpoint!(task_info))
    end
end

setup_workers!(app)
serve(app; middleware = [worker_startup(app; store = pormg_nitro_worker())])

# in a handler: the same call as for an in-process queue
task_id = submit_queued_task(app, "heavy", "fit-42", Job("fit_model", FitArgs(dataset_id = 42)), Owner(uid))
```

The consumer is a second process running the same app code, with no `serve`; see
[Running A Consumer](#Running-A-Consumer) below.

**Delivery is at-least-once, so the job must be idempotent.** A consumer that dies mid-run leaves
a claim whose lease expires, and `on_lease_expiry` decides what happens then. It has no default,
because only you know whether your job may run twice:

- `:requeue` runs it again, until its lease has expired `max_attempts` times (default 3), then records it
  `FAILED`. Choose it only for a job that is safe to repeat.

  A job that returned is not run again just because the store refused to record its result. The
  consumer then records the run `FAILED` once, as an in-process run is recorded. But if the store
  refuses that write too, the run is left to its lease, as a dead consumer's would be, and `:requeue`
  runs it again. That is one more reason a `:requeue` job must be idempotent.
- `:fail` records it `FAILED` on the first expiry. Choose it for a job with a side effect that is worse
  repeated than lost, such as an email or a charge.

  **A stop makes the job run again only if the job itself stopped early.** A deploy that sends the consumer a
  `SIGTERM` records a job that runs to its end as `COMPLETED`, and hands back one that `checkpoint!` stopped, or
  that asked `cancel_requested` and returned. So a job that must not be cut in the middle does not call
  `checkpoint!`. If it outlives the consumer's `drain_timeout`, its lease expires and it is recorded `FAILED`.

  **That is still not exactly-once.** A crash between the side effect and the stored result loses track of it. A
  job that must never repeat has to check for itself: record in the same database that the email was sent, or
  give the payment provider an idempotency key.

**Choosing `max_attempts`.** It is there to stop a job that kills its consumer, so keep it small. Only an expired
lease counts: a crash, a `SIGKILL`, and a job that ignores the stop for longer than `drain_timeout`. A hand-back at a
deploy gives its attempt back. Two consequences to plan for:

- **A long job with no `checkpoint!` still uses an attempt at each deploy**, because its lease has to expire. Give it
  a `checkpoint!` in its loop, or a `drain_timeout` longer than the job. Otherwise choose `max_attempts` above the
  number of deploys it can live through.
- **A job longer than the time between two deploys goes back each time**, and never finishes or fails. Nothing bounds
  that. The consumer writes one line at each hand-back, with the task id and the queue, and `oldest_pending_at` in
  [`queue_depth`](@ref Nitro.Workers.queue_depth) grows. Save the job's position as it goes, or split it.

A re-queued run goes back to its original place in the queue, so it can overtake runs submitted
after it: an external queue is not a strict FIFO across a consumer crash.

What changes for a submit to an external queue:

| | In-process queue | `External(…)` queue |
|---|---|---|
| A closure | runs | `ArgumentError`: register the job and submit `Job(name, args)` |
| `options = TaskOptions(…)` on the submit | applies | `ArgumentError`: set them on the declaration, `External(…; options)`, which the consumer reads |
| The backlog bound | the queue's buffer (100) | `External(…; max_pending = 100)` by default, counted in the store; `nothing` removes it |
| `max_runs_per_owner` | this process's live runs | the same, plus the external runs the identity submitted (either scope), counted in the store |

Both store counts are read before the insert, so concurrent submits can overshoot them by a few
rows: they bound runaway callers, they are not exact quotas. A full queue or owner is the same
`WorkerCapacityError` (`503`, `429`) as in-process.

**Impossible configurations fail at start**, not as a run that never happens:

- `External()` without `on_lease_expiry` is an `ArgumentError` when it is built.
- An external queue on `InMemoryWorkerStore` (the default) is refused by `start!` and
  `worker_startup`: no other process can see that store, so no consumer could ever claim the run.
  Use a persistent store such as `pormg_nitro_worker()`. Tests and a precompile workload that have no
  database declare the same queues in-process instead, with a keyword on the setup function:

  ```julia
  function setup_workers!(app; external = true)
      declare_queues!(app, ["heavy" => (external ? External(on_lease_expiry = :requeue) : 1)])
      # … the same register_job! calls
  end
  ```
- An `External(…)` passed to `worker_startup(app; queues)` is refused, with a pointer to
  `declare_queues!`, so the two processes read their placements from one place.

The web process also adjudicates expired leases on its retention tick, as a fallback for a queue
whose consumers are all gone. It looks only at the queues its own runtime declares external, so
two apps sharing a store, or an old web process during a deploy that adds a queue, never fail each
other's runs. That tick runs every `cleanup_interval_hours` (24 by default), so a deployment that
relies on it should shorten the interval.

### Running A Consumer

The consumer process loads the same app, calls the same setup function, and runs `consume!`
instead of `serve`. Start it with **two interactive threads** (`-t k,2`), and `consume!` refuses
to start with fewer:

- **The second runs the lease heartbeat**, where the jobs it renews cannot starve it.
- **The first, thread 1, stays idle.** When a supervisor sends `SIGTERM`, Julia runs the
  consumer's drain on top of whatever thread 1 is doing at that instant. A heartbeat caught there
  in the middle of a renewal or a compile could hang the drain, or leave its run claimed.
- **While `consume!` waits, thread 1 runs no task at all.** Outside Windows, `consume!` holds it
  outside Julia's scheduler, because a `SIGTERM` that caught the scheduler itself mid-step hung
  the drain too, and moves libuv's event loop to an extra thread of its own, for the rest of the
  process. Start the consumer's own background tasks with `Threads.@spawn`. An `@async` or
  a `Timer(callback)` created by the script's top level is tied to thread 1, and does not run
  until `consume!` returns.

```julia
# consumer.jl, started with `julia -t 5,2 --project consumer.jl`
using MyApp, Nitro, Nitro.Workers
app = MyApp.build_app()
MyApp.setup_workers!(app)
consume!(app; store = pormg_nitro_worker(), queues = ["heavy" => 4])
```

- **`"heavy" => 4` is this process's concurrency**, not a re-declaration: it runs up to four of
  the queue's runs here. Two consumers with `4` run eight, and the web process's declaration says
  only *where* the queue runs.
- **The lease** (`lease = Second(60)` by default) is how long a run stays claimed without a
  renewal. The heartbeat renews every third of it, or more often if you set `heartbeat`. **It must exceed the longest pause your jobs
  can cause**: a stop-the-world garbage collection stops the heartbeat too, and a run whose lease
  runs out is taken back and re-run (or failed, under `:fail`) even though it was healthy.
- **On SQLite, start the consumer with more `:default` threads than the jobs it runs at once**: `-t 5,2`
  for the four of `"heavy" => 4`, counting all its queues together. The interactive thread keeps the
  *heartbeat* on time, but the renewal is a database statement, and PormG runs every SQLite statement on
  one `:default` task. Jobs that compute without yielding on every `:default` thread hold the renewal
  back, their leases expire while they are healthy, and they run twice. Jobs that call `checkpoint!` or
  `yield()` often are safe too (see [CPU-Bound Jobs](@ref)). On PostgreSQL the renewal runs on the
  interactive thread, with either of PormG's drivers.
- **On SQLite, keep a job's transaction shorter than its lease.** A SQLite database has one writer at a
  time, so while a job's transaction is open the renewal waits, and so does every write of the web
  process. Commit a long import in batches, or run it on PostgreSQL. If it must be one transaction, make the
  lease longer than it.
- **The heartbeat** (`heartbeat`, a third of the lease by default) is how often the consumer renews its
  leases, stores the progress of its runs and learns of a cancel. For a live progress bar or a quick
  cancel, shorten it and keep the lease long: `consume!(app; …, heartbeat = Second(2))` reacts within 2
  seconds and still survives a pause of up to a minute. It costs one small `UPDATE` per run held, per
  heartbeat, and none while the consumer is idle. A heartbeat above a third of the lease is refused.
- **Cancellation reaches a job at its next `checkpoint!`**, after the next heartbeat. `cancel_reason(task_info)` tells the job why: `:user` for a `cancel_task`,
  `:shutdown` when the consumer is stopping, `:lease_lost` when its lease was taken back and the
  run **will happen again** (stop, and do not assume the work is lost).
- **Progress** set with `update_progress!` is written to the store with each renewal, so the web
  process's `get_task_status` sees it, and a progress bar moves once per heartbeat: every 20
  seconds by default.
- **Store policy is per store object**, and each process builds its own store. An error redactor
  (`set_error_redactor!`) set only in the web process does not reach the consumer, which then
  stores a failed run's full error text. Set the store's hooks where both processes run them: in
  the setup function, on the store each one passes in.

**Stopping.** A supervisor's `SIGTERM`, or Ctrl-C, drains the consumer: it stops claiming, tells
every run it holds `:shutdown`, keeps their leases alive for up to `drain_timeout` seconds
(5 by default), and exits. What a run that ends in that window becomes depends on whether its job was told of the stop:

| The job | The run |
|---|---|
| was stopped by `checkpoint!`, or asked `cancel_requested` or `cancel_reason`, was told, and returned | **handed back** to its queue: the next consumer runs it again, and the attempt is given back |
| returned without having asked | `COMPLETED`, with its result |
| threw an error of its own | `FAILED`, or retried as its `TaskOptions` say |

A run the stop reaches before it starts is handed back unrun. So ask for the token only when you mean to stop. Delivery is
still at-least-once, and a job on a `:requeue` queue must be idempotent. Give jobs a `checkpoint!` in their loops, and make
the drain timeout at least as long as the longest gap between two checkpoints. When the drain times out in a
process that keeps running, as in a REPL where `consume!` returns to the prompt, the runs still
going keep their leases renewed until they return, and are settled then by the same table: they finish under a
live lease, and no other consumer starts them again meanwhile. A run that never returns keeps its
lease for as long as that process lives. A run still going at
exit is not renewed again, since the heartbeat writes nothing while the process tears down: it keeps
the lease it last got until that expires, and is then re-queued or failed by its queue's policy. On
Windows, terminating a process runs no shutdown code at all, so a stopped consumer's runs wait for
their leases to expire, exactly as after a crash.

**Seeing its runs.** `log_runs = true` writes one line per run the consumer finishes, which is how to
see them: a consumer serves no HTTP, so nothing can ask it for
[`queue_metrics`](@ref Nitro.Workers.queue_metrics). In a [log that goes to a file](@ref log-files), the line is
written when the run ends.

A consumer never runs the zombie sweep: from its point of view, every run the web process
executes in-process looks like a zombie.

### Recycling And One-Shot Consumers

A process's memory rises to its heaviest run's peak and **stays there until a full garbage
collection runs**, and an idle consumer allocates so little that one may not come for a long time.

When a collection does run, much of that memory can go back to the OS. In
`bench/consumer/rss_recycle.jl`, a run that held 1 GiB of small objects took the process from
about 450 MiB to 2.1 GiB, and `GC.gc(true)` brought it back to about 500 MiB, on Julia 1.12 and
1.13 alike. How much comes back depends on the heap: live data interleaved with garbage keeps more.

Two measures follow from that:
- calling `GC.gc(true)` at the end of a heavy job is cheap and often enough;
- **recycling** the process is the measure that always works.

A long-lived consumer can be told to step aside for a fresh process, which its supervisor then
starts:

```julia
consume!(app; store, queues = ["heavy" => 4], max_runs = 500, max_rss_mb = 2048)
```

- **`max_runs = n`**: after it has started `n` runs.
- **`max_rss_mb = m`**: once the process's **peak** resident memory (`Sys.maxrss()`) passes `m`
  MiB. It is checked when a run finishes and before each claim pass.
  - **The peak never goes down.** Once a run has taken the process past `m`, the consumer recycles
    after the runs it holds, **even if a collection has since given the memory back**. In the bench
    above, `Sys.maxrss()` stayed at 2.1 GiB with the current size back at 500 MiB. So `m` bounds
    the heaviest run so far, not the process's current size. Pick it as "no process that has once
    grown past `m` keeps running", and use `max_runs` for a periodic recycle.
  - Set `m` above the process's floor (several hundred MiB for a loaded app): `consume!` refuses a
    bound the process is already past, since it would exit before its first run.
- **`exit_when_idle = true`**: when every queue answers "nothing to claim" **and** it holds no run,
  so never under a running job, nor after a claim that failed. It checks only once it has
  adjudicated expired leases, so a crashed predecessor's run whose lease has expired is back in its
  queue, and claimable, before the consumer believes the queue is empty. While the store keeps
  failing, it waits (logging each failed attempt) rather than exiting: a missed exit costs a
  process, a wrong one costs the run's whole schedule slot.

**A recycle waits; a drain cancels.**
- Past a bound, the consumer stops claiming and lets the runs it holds **finish**: no `:shutdown`
  token, no `drain_timeout`, and their leases stay renewed. A callback its deadline abandoned
  still counts as running until it returns. Then `consume!` returns, and the script
  ends.
- A `SIGTERM` or Ctrl-C during that wait drains as described above.
- `consume!` returns why it ended: `:max_runs`, `:max_rss`, `:idle`, or `:stopped` for a stop
  request, including one that cut a recycle short.

**One-shot consumers for rare, heavy jobs.** A queue that runs a few heavy jobs a day should not
keep a consumer process, with its memory floor, alive around the clock. Start one when a run is
due, let it run one, and let it exit:

```julia
# consumer_oneshot.jl
using MyApp, Nitro, Nitro.Workers
app = MyApp.build_app()
MyApp.setup_workers!(app)
consume!(app; store = pormg_nitro_worker(), queues = ["heavy" => 1],
         max_runs = 1, exit_when_idle = true)
```

It runs `requeue_expired!` first, takes one run if there is one, runs it to completion, and exits.
With nothing to run, it exits at once. Start it from a scheduler, shortly after the time the job
is submitted. With **systemd**:

```ini
# /etc/systemd/system/myapp-heavy.service
[Unit]
Description=MyApp one-shot consumer for the heavy queue

[Service]
Type=oneshot
WorkingDirectory=/srv/myapp
ExecStart=/usr/bin/julia -t 4,2 --project=. consumer_oneshot.jl
# A heavy run may take hours: no start timeout. A stop drains, so allow drain_timeout and more.
TimeoutStartSec=infinity
TimeoutStopSec=60

# /etc/systemd/system/myapp-heavy.timer
[Unit]
Description=Start the heavy queue's one-shot consumer twice a day

[Timer]
OnCalendar=*-*-* 03:05,15:05
Persistent=true

[Install]
WantedBy=timers.target
```

Enable it with `systemctl enable --now myapp-heavy.timer`. A `Type=oneshot` service whose
previous start is still running is not started again, so a long run never overlaps the next one.

With **Kubernetes**, the same thing is a `CronJob`:

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: myapp-heavy
spec:
  schedule: "5 3,15 * * *"
  concurrencyPolicy: Forbid            # never two one-shot consumers at once
  jobTemplate:
    spec:
      backoffLimit: 0                  # a failed run is the queue's business, not the Job's
      template:
        spec:
          restartPolicy: Never
          terminationGracePeriodSeconds: 60
          containers:
            - name: consumer
              image: registry.example.com/myapp:latest
              command: ["julia", "-t", "4,2", "--project=/app", "/app/consumer_oneshot.jl"]
```

If the cluster runs KEDA, a `ScaledJob` on the queue's pending count does the same thing without a
fixed schedule.

### Switching A Queue's Placement

**Switching a queue's placement is a deploy step.** A queue's declaration is fixed for the life of
a runtime, so the switch is a restart with the new setup function:

- **In-process to external:** the old web process's teardown cancels the runs still buffered in
  its queue (`"Cancelled by worker shutdown"`), as every teardown does, and runs that were already
  executing get the drain timeout. After the restart, new submits go external. Drain the queue
  first if those runs matter.
- **External to in-process:** stop the consumers once the queue is empty. `start!` warns, with a
  count, about runs still waiting for a consumer on a queue it now runs in-process; only a consumer
  can run them.

## Start Workers With The Server

The recommended app-level entrypoint is the exported `worker_startup(app; ...)` middleware.

Add it to the `serve(app; middleware=[...])` list so Nitro starts the worker runtime on server startup and shuts it down when `terminate(app)` stops the server. A signal does not:
see [When a signal stops the server](@ref).

```julia
using Nitro
using Nitro.Workers

app = App(mod = @__MODULE__)

function create_report(req::Request, id::String)
    task_id = submit_queued_task(app, "reports", "report-" * id, task_info -> begin
        sleep(3)
        return Dict("report_id" => id, "status" => "ready")
    end, Owner("user-1"))

    return Res.json(Dict("task_id" => task_id); status=202)
end

function report_status(req::Request, task_id::String)
    status = get_task_status(app, task_id, Owner("user-1"))
    # "NOT_FOUND" covers a task that does not exist AND one this caller may not see -- the
    # same answer on purpose, so a 404 either way never tells a client which ids exist.
    status[:status] == "NOT_FOUND" && return Res.json(Dict("error" => "unknown task"); status=404)
    return Res.json(status)
end

urlpatterns(app, "",
    path("/reports/<str:id>", create_report, method="POST"),
    path("/tasks/<str:task_id>", report_status, method="GET"),
)

serve(app;
    middleware=[
        worker_startup(app;
            queues=["reports"],
            cleanup_interval_hours=24,
            cleanup_retain_days=7,
            recover_zombies=true, # Automatically fails tasks stuck in RUNNING on process crashes
            drain_timeout=5,      # Seconds to wait for in-flight tasks on shutdown; 0 to skip
        ),
    ],
)
```

This is the simplest setup for most Nitro applications.

**`worker_startup(app; …)` installs the runtime when it is called, not when the server starts.**
So `worker_store(app)` is available as soon as the middleware is built, before `serve` runs any
hook, which is where to install policy:

```julia
workers = worker_startup(app; queues=["reports"])
set_queue_authorizer!(worker_store(app), my_queue_authorizer)
serve(app; middleware=[workers])
```

The startup hook does the running part (the zombie sweep, the queue processors, the retention
scheduler), and the shutdown hook drains and uninstalls. A later `serve` puts the same runtime
back.

!!! note "The argument-less forms share `default_runtime()`"
    `worker_startup()` with no `App` runs `default_runtime()`, the same runtime the bare task calls
    (`submit_task(key, …)`, `get_task_status(id, …)`) use, so the two agree. It therefore refuses
    `store = …` and any other `runtime = …`: the bare task API could never see that runtime. To
    choose a backend, use the `App` forms throughout.

## Manual Startup

If your app needs explicit bootstrap control, call `Nitro.Workers.start!` yourself. Pass the
same app you serve. Starting workers on an app you never serve gives you queues nothing submits
to.

```julia
using Nitro

runtime = Nitro.Workers.start!(
    app;
    queues=["reports", "imports"],
    cleanup_enabled=true,
    cleanup_interval_hours=24,
    cleanup_retain_days=7,
)
```

That is useful in custom bootstraps, test setup, or app wrappers that manage the Nitro context
directly. `start!` returns a [`WorkerRuntime`](#The-Store-And-The-Runtime) — hold it if you want
to pass `runtime=` explicitly rather than letting each call resolve one from the app.

## The Store And The Runtime

Workers are two objects, and which one you reach for follows from one question:

| | Answers | Holds |
|---|---|---|
| **Store** (`AbstractWorkerStore`) | *"what does the record say?"* | Task rows, watcher lists, and the policy hooks — the queue and watch authorizers, the error redactor |
| **Runtime** (`WorkerRuntime`) | *"what is this process doing right now?"* | The declared queues and their processor tasks, the cleanup scheduler, and the handles of runs executing here |

You choose a **store** when you choose a backend, and that is the only place `store=` appears:
`worker_startup(app; store=...)`, `Workers.start!(app; store=...)`, `install!(app; store=...)`.
Everything else takes `runtime=`, or resolves one from the `App` you pass as the first argument.

```julia
# App-first: nothing to pass. This is what a handler should do.
task_id = submit_task(app, "report-42", run_report, Owner("user-1"))

# Explicit handle, for tests and library code.
runtime = Nitro.Workers.start!(app; queues=["reports"])
task_id = submit_task("report-42", run_report, Owner("user-1"); runtime=runtime)
```

The split means a backend cannot leak background work by forgetting to tear it down, because it
never owns any — `shutdown!` takes a runtime, and there is nothing for a store to implement. It
also means **one store can back several runtimes**: two apps sharing a database get their own
queues and scheduler each, and `uninstall!` on one cannot stop the other's processors.

Policy stays on the store, so those two apps correctly share one security posture:

```julia
set_queue_authorizer!(worker_store(app), my_queue_authorizer)
```

### Teardown drains, within a bound

`shutdown!` — which `uninstall!` calls, and the `worker_startup` middleware when `terminate(app)` stops the server —
asks every run still executing to stop, then waits up to `drain_timeout` seconds for them. It
returns `true` if they all finished and `false` if the wait expired.

```julia
serve(app; middleware=[worker_startup(app; queues=["reports"], drain_timeout=5)])
```

Nothing can *stop* a Julia task, so the request half is the cancellation token — the same one
`cancel_task` sets. A callback that polls it finishes inside the window; one that does not is
abandoned when the window closes, keeps its thread until it returns, and logs a warning naming it.

**Set `drain_timeout=0` for the old release-immediately behaviour.** That skips both the token and
the wait.

!!! warning "The worker drain and the HTTP drain add up"
    `terminate()` runs every lifecycle shutdown hook — `worker_startup`'s among them — *before* it
    closes the listener and drains in-flight requests. So worst-case process exit is
    `drain_timeout` **plus** `serve(shutdown_timeout = …)`, 15 seconds with both defaults. Size
    them together against your container's stop grace period.

    Ctrl-C during that window does not abandon the teardown: the remaining shutdown hooks still
    run, the drain escalates straight to a force-close, and `terminate()` rethrows the interrupt
    once the listener is actually closed.

Three things worth knowing:

- A run abandoned past the deadline **keeps its handle registered**, so `recover_zombie_tasks!`
  will not declare it dead — but that only helps a runtime that is *reused*. `worker_startup(app)`
  reuses its runtime across a `serve → terminate → serve` cycle in one process. A new process
  starts with empty handles; there, finishing the run inside the drain is the only thing that
  saves it.
- **A queue's unstarted backlog is abandoned, not executed.** Closing the channel stops
  new submissions; the teardown also stops the processor taking work, and records every task still
  queued as `CANCELLED` with `"Cancelled by worker shutdown"`. A teardown never *starts* a job, which would get neither the token nor the wait.
  Resubmit them when the process comes back — they have a terminal status, so a re-submit under
  the same key builds a fresh run rather than joining a ghost.

  This happens even at `drain_timeout=0`: that setting means "do not wait", and abandoning a
  backlog costs no wait.
- **A `submit_task` run that has not started yet is cancelled the same way**, with the same text. On a
  busy server a submitted job can wait for a free thread. Requests still in flight can submit jobs after
  the worker drain has finished, because `terminate()` drains the workers first. Those jobs do run.

The drain claims no terminal state for a **running** task — that write would race the run's own —
so a drained run records whatever it reaches on its own:

| The run was… | It records |
|---|---|
| submitted or queued, never started | `CANCELLED`, error `"Cancelled by worker shutdown"` |
| running its callback, which returns on the token | `COMPLETED`, carrying whatever it returned |
| running its callback, which throws | `FAILED` with that message (or a retry, if one is left) |
| parked **between retries**, in the cancellation-aware backoff | `CANCELLED`, error `"Cancelled by worker shutdown"` |

The third row is easy to miss: setting this same token wakes a run parked in the retry
backoff, so a shutdown landing inside one ends the run as cancelled. Reaching a terminal state
there is the useful outcome — better than a job restarting during teardown.

**A run the process exits under records nothing.** That covers a callback still running when the
drain gives up, and one with no drain at all. If Julia's exit wakes the callback (exit finalizes
every live `Timer`, so a `sleep` throws `EOFError`), the run neither fails nor retries, and no store
write happens while the process tears down. Its record stays `RUNNING`, as it would after a crash.
Two things reclaim it: the next start's zombie sweep (`recover_zombies = true`) for an in-process
queue, and lease expiry, under the queue's policy, for an `External` one. With
`recover_zombies = false`, nothing does: run `recover_zombie_tasks!` yourself at startup. A queued
task the process never got to stays `PENDING`, and nothing reclaims it unless you ask: see
[When a signal stops the server](@ref).

The error text names the shutdown, so alerting that treats `CANCELLED` as "a person did this" can
filter on it. That is the same string on both submit paths, and `"Cancelled by user"` now means a
person and nothing else — see [Why a cancellation happened](@ref) below. A callback that wants to
do something other than stop can branch on `cancel_reason(task_info)`; one that just wants a
partial result recognisable downstream returns it:

```julia
submit_task(app, "import", task_info -> begin
    for chunk in chunks
        # Returns COMPLETED carrying a result the caller can recognise as partial.
        cancel_requested(task_info) && return (done=done, total=total, truncated=true)
        process(chunk)
    end
    return "done"
end, Owner("user-1"))
```

### When a signal stops the server

**A `SIGTERM`, or Ctrl-C outside a REPL, ends the process without the drain above.** `SIGTERM` is how systemd,
Docker and Kubernetes stop a service, so an ordinary restart skips it
([#1224](https://github.com/PingoLee/Nitro.jl/issues/1224)). No job is told to stop, and with a persistent store the
records stay as they were:

| The task was… | Its record | After the next start |
|---|---|---|
| running | `RUNNING` | `FAILED`, by the zombie sweep |
| waiting to start, in an in-process queue | `PENDING` | still `PENDING`: the queue was in memory, and nothing will run it. `CANCELLED` with `cancel_left_pending = true` |

An `atexit` hook that calls `terminate(app)` is not a way around this today. The hook runs on top of the main task, and
in our runs the teardown waited out the whole `shutdown_timeout` and then failed.

- **Work that must survive a restart belongs in an [external queue](@ref "External Queues").** Its tasks wait in the
  store, and its consumer does drain on `SIGTERM`.
- **Close the tasks an earlier process left waiting** with `cancel_left_pending = true`. Without it, a client that
  polls one sees `PENDING` for good, and submitting the same key again joins the old record and runs nothing:

  ```julia
  worker_startup(app; queues = ["reports"], store = persistent_store, cancel_left_pending = true)
  ```

  At start-up the tasks become `CANCELLED`, with the text a drain writes, `"Cancelled by worker shutdown"`, and the
  same key can be submitted again. They are not run: a closure cannot be, once its process has ended. Tasks of an
  external queue, and tasks this process submitted, are left alone. A crash or a `SIGKILL` leaves the same records,
  and this closes them too.

  **Set it only when one process uses the store.** A record does not say which process has it in its queue, so the
  sweep would also cancel what another live one is about to run. A deploy that starts the new version before it stops
  the old one counts as two.

## Polling Task Status

Worker jobs are identified by the task id **returned by the submit call** — not by the
`task_key` you passed in. Hold onto that value (or rebuild it with `scoped_task_key`) and
use it for every read and cancel.

### `get_task_status`

Returns a dictionary with fields such as:

- `:id`
- `:owner` — the owning user id, or `nothing` for a `:global` task
- `:status`
- `:progress`
- `:result`
- `:error`
- `:created_at`
- `:started_at`
- `:completed_at`
- `:queue_name`

Every read takes an **authority** saying who is asking — see
[User Access Control](#User-Access-Control) below.

```julia
task_id = submit_task(app, "report-42", () -> build_report(), Owner("user-1"))
status = get_task_status(app, task_id, Owner("user-1"))

# Equivalent, when the returned id was not kept:
status = get_task_status(app, scoped_task_key("report-42", Owner("user-1")), Owner("user-1"))
```

### `get_all_tasks`

Returns the tasks the given authority may see, optionally filtered by worker status.
For an `Owner` that is the tasks they own plus any they have been granted; for
`System()` it is every task.

```julia
my_tasks = get_all_tasks(app, Owner("user-1"))
my_running = get_all_tasks(app, Owner("user-1"), RUNNING)
every_task = get_all_tasks(app, System())
```

The unpaged call materializes the whole listing, and the task table only grows between retention
sweeps. A task that never finishes is never swept at all. On a large table, read it a page at a
time instead. Pass `limit`, then pass the last entry's `:id` as `after` to get the next page:

```julia
page = get_all_tasks(app, System(); limit = 500)
while !isempty(page)
    foreach(show_row, page)
    length(page) < 500 && break           # a short page is the last one
    page = get_all_tasks(app, System(); limit = 500, after = last(page)[:id])
end
```

A paged result is ordered by `:id`, not by `:created_at`, because the page boundary is a cursor
on the id. The cursor is keyset rather than an offset, so rows that change status while you page
do not shift later pages. The same `after` / `limit` keywords work with an `Owner` and with a
status filter.

An empty result always means "no tasks": if the store cannot read the table, `get_all_tasks`
throws, paged or not. With the PormG store, one record that no longer decodes (for example a
`result` that was edited by hand into invalid JSON) is left out of the listing, and a warning
naming its task id is logged. The rest of the listing is still returned.

### `get_queue_status`

Queue-wide introspection for a declared queue, reporting:

- `:current_tasks`, the ids being executed (at most `:concurrency` of them)
- `:concurrency`, the most it runs at once
- pending count and the ids of everything pending
- queue state
- total load

It loads every waiting task to list the ids. To know only how many wait and since when, use the
[admin routes](#Admin-routes), which count them in the store.

**It is an admin surface and takes `System()` only** — an `Owner` is a `MethodError`:

```julia
queue = get_queue_status(app, "reports", System())
```

Queue depth and the running tasks are facts about a *queue*, not about any one user, and
the pending-id list carries owners in the `"<owner>::<key>"` prefix. Accepting an `Owner`
and filtering that list would produce something that looks user-scoped while still
reporting another tenant's queue depth. Put it behind the same authorization you would put
in front of Sidekiq Web or a Hangfire dashboard, and keep it off user-facing routes.

To show a user their own pending work, build it from a scoped read instead:

```julia
mine_pending = get_all_tasks(app, Owner("user-1"), PENDING)
```

!!! note "`is_task_running` was removed"
    It took no user id at all, so any caller who could name an id learned whether it was
    live. Use `get_task_status(app, task_id, Owner(user_id))[:status] in ("PENDING", "RUNNING")`,
    which answers the same question with authorization applied. Note `:status` is a
    `String`, not the `TaskStatus` enum.

### `runtime_status`

How loaded this process's worker runtime is: its queues and their concurrency, the external queues,
the run limit and how much of it is taken, the runs in progress, the abandoned ones, and whether the
cleanup scheduler runs. It takes `System()` only, and it **never reads the store**, so a health check
stays cheap and still answers while the database is down:

```julia
using Nitro.Workers

function health(req::Request)
    w = runtime_status(app, System())
    # An abandoned run is a callback still running past its deadline. Each one holds a thread, and
    # enough of them stop the queues.
    limit = w.max_concurrent_runs
    stuck = limit !== nothing && w.abandoned_runs >= limit
    return Res.json(Dict("status" => stuck ? "degraded" : "ok",
                         "active_runs" => w.active_runs,
                         "abandoned_runs" => w.abandoned_runs);
                    status = stuck ? 503 : 200)
end

urlpatterns(app, "", path("/health", health))
```

The numbers hold no task id or owner, but they do say how busy the server is, so keep them out of a
public health check if that matters to you. An app with no worker runtime installed answers `503`.
The backlog is not in it: that is in the store. [`queue_depth`](@ref Nitro.Workers.queue_depth) counts it,
and [`get_queue_status`](@ref) lists it.

### `queue_metrics`

What this process's finished runs add up to, per queue: how many completed, failed and were
cancelled, how long they waited from the submit to the start, and how long they ran. Like
`runtime_status`, it takes `System()` only and **never reads the store**.

How much is **waiting** is [`queue_depth`](@ref Nitro.Workers.queue_depth): one row per queue with its
pending and running tasks and when the oldest pending one was submitted. It **reads the store on every
call**, and throws when the store cannot be read, so it never shows a backlog of zero by mistake.

Nitro gives you the numbers, and your app decides how to publish them. This route writes both in the
text format Prometheus reads:

```julia
using Dates, Nitro.Workers

escaped(s) = replace(s, "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n")

function write_histogram(io, name, queue, h)
    for (bound, n) in zip(RUN_TIME_BUCKETS, h.buckets)
        println(io, name, "_bucket{queue=\"", queue, "\",le=\"", bound, "\"} ", n)
    end
    println(io, name, "_bucket{queue=\"", queue, "\",le=\"+Inf\"} ", h.count)
    println(io, name, "_sum{queue=\"", queue, "\"} ", h.sum)
    println(io, name, "_count{queue=\"", queue, "\"} ", h.count)
end

function metrics(req::Request)
    rows, io = queue_metrics(app, System()), IOBuffer()
    println(io, "# TYPE worker_runs_total counter")
    for q in rows, status in (:completed, :failed, :cancelled)
        println(io, "worker_runs_total{queue=\"", escaped(q.queue), "\",status=\"", status, "\"} ", getfield(q, status))
    end
    for (name, times) in ("worker_wait_seconds" => :wait, "worker_run_seconds" => :run)
        println(io, "# TYPE ", name, " histogram")
        foreach(q -> write_histogram(io, name, escaped(q.queue), getfield(q, times)), rows)
    end
    # From the store, read here: a store that is down fails the scrape instead of showing zeros.
    depths, at = queue_depth(app, System()), now(UTC)
    println(io, "# TYPE worker_queue_pending gauge")
    foreach(d -> println(io, "worker_queue_pending{queue=\"", escaped(d.queue), "\"} ", d.pending), depths)
    println(io, "# TYPE worker_queue_oldest_pending_seconds gauge")
    for d in depths
        age = d.oldest_pending_at === nothing ? 0.0 : max(0.0, Dates.value(at - d.oldest_pending_at) / 1000)
        println(io, "worker_queue_oldest_pending_seconds{queue=\"", escaped(d.queue), "\"} ", age)
    end
    return Res.send(String(take!(io)); content_type = "text/plain; version=0.0.4; charset=utf-8")
end
```

Mount it behind a guard, since queue names and volumes describe your business:

```julia
urlpatterns(app, "", include_routes("/ops", [path("/metrics", metrics)];
    middleware = [BearerAuth(validator), GuardMiddleware(role_required("metrics"))]))
```

What to know when reading them:

- **The run counters start at zero with the process, and each process has its own.** Scrape every web
  process, and let the monitoring system add them up. Behind a load balancer, a scrape reaches one of them.
- **The two gauges are the store's**, so every process that shares it reports the same backlog. Take their
  maximum over the processes, never their sum.
- **A run is counted by the process that recorded how it ended**, once, however many retries it took.
  A run handed back to its queue has not ended.
- **The wait of an external run that was requeued or handed back goes from the first submit to the last
  start.** It includes the earlier attempts, and the time a lost lease took to expire.
- **Runs of an external queue are in its consumer's numbers, not in the web process's**, and a consumer
  serves no HTTP. Start it with `consume!(app; …, log_runs = true)`: it then writes one line per
  finished run, with the queue, the job name, the status, the wait and the run time. The same keyword
  on `worker_startup` does it in the web process. The line has no task id, owner or error text.
- The runs of `submit_task` are under the name `"(submit_task)"`. Every declared queue has a row from
  the start. With `allow_undeclared_queues`, the first 200 other names get a row, and the rest share
  `"(other)"`.

### Admin routes

`Workers.admin_routes(app; middleware = [...])` gives the calls above as JSON routes: list and inspect
tasks, cancel one, and see the queues. Nothing is mounted until you do it:

```julia
admin = Workers.admin_routes(app; middleware = [
    BearerAuth(validator), GuardMiddleware(role_required("operator"))])

urlpatterns(app, "", include_routes("/admin/workers", admin))
```

**Whoever passes that guard sees and cancels every user's tasks.** The routes act as `System()`, so
`middleware` is required and an empty list is refused. If the guard is on the group you mount them
in, write `unguarded = true`:

```julia
operators = [SessionMiddleware(store = store), CSRFMiddleware(secret),
             GuardMiddleware(login_required(), is_operator)]

urlpatterns(app, "", include_routes("/admin/workers",
    Workers.admin_routes(app; unguarded = true); middleware = operators))
```

That example has `CSRFMiddleware` for a reason: with cookie sessions, the browser sends the cookie on a
request another site made, and one of the routes is a `POST` that cancels a task. A bearer token has
no such problem.

`GET /queues/<name>` says how much of a queue is waiting (`pending`), how much runs (`executing`), and
`oldest_pending_at`, when the task that has waited longest was submitted. The store counts what waits, so a
long backlog costs no more memory than a short one. What runs is counted in the process that answers, or in
the store for an external queue. For the runs of all your processes, use
[`queue_depth`](@ref Nitro.Workers.queue_depth).

`GET /tasks` pages by id, so its first page belongs to the owner whose id sorts first. For what ran just now, ask for
`GET /tasks?recent=true`: the newest tasks by `created_at`, at most `limit`, with no next page.

The routes have names, `workers-admin-tasks` and so on, and declare what they answer, so an
[OpenAPI document](openapi.md) describes them with nothing to add. An app that mounts them twice, for two
runtimes, gives the second another prefix: `admin_routes(app; key = :reports, names = "reports-admin", …)`.

A task's result is left out, and its error is only on the route for that task. `include_result = true`
and `include_ids = true` show more. Task ids and owners are always there. The access log
records request paths, so it records the ids an operator looks up. The routes, the
answers and the error statuses are in [`admin_routes`](@ref Nitro.Workers.admin_routes).

## Cancellation And Retries

Tasks can be cancelled by id — again, the id the submit call returned:

```julia
cancel_task(app, task_id, Owner("user-1"))
```

!!! warning "Cancellation is cooperative — the callback has to notice"
    `cancel_task` records the terminal state atomically and sets a **cancellation token** on
    the run. It does not, and cannot, stop a running callback. `cancel_task` returns
    `"Task cancelled"` and the status reads `CANCELLED` the moment the state is claimed —
    while the callback carries on until it either notices or finishes.

    Poll the token. It is the whole mechanism:

    ```julia
    submit_task(app, "import", task_info -> begin
        for chunk in chunks
            cancel_requested(task_info) && return "cancelled"
            process(chunk)
            update_progress!(task_info, 100 * done / total)
        end
    end, Owner("user-1"))
    ```

    Nitro never throws an exception into the worker task: `schedule(t, exc; error=true)` does not check whether `t` is running, and
    injecting into a task executing on another thread aborts the whole process in
    `jl_finish_task`. Java withdrew `Thread.stop()` and .NET withdrew `Thread.Abort()` for
    the same reason; Go, Sidekiq and River have always been cooperative. A framework that
    runs in one process has no isolation boundary to kill across, which is how Celery and
    Oban get away with a hard stop.

    **`cancel_requested` is process-local.** With `PormGWorkerStore` and more than one
    process, a cancel issued on another node writes the database row and never touches this
    node's `TaskInfo`, so the check above will not fire. Poll the durable record instead,
    sparingly — it is a database round-trip:

    ```julia
    get_task_status(app, task_info.id, System())[:status] == "CANCELLED" && return "cancelled"
    ```

    **A callback owns every resource it acquired, unconditionally.** Nothing reaches the
    Julia task from outside, so a `try`/`finally` runs when the callback *returns* — and a
    callback that never polls never returns, so its `finally` never runs. This matters most
    for child processes, which nothing reaches either:

    ```julia
    submit_task(app, "convert", task_info -> begin
        p = run(`ffmpeg -i input.mov output.mp4`; wait = false)
        try
            while process_running(p)
                cancel_requested(task_info) && break
                sleep(0.2)        # the poll interval IS the cancellation latency
            end
            return process_running(p) ? "cancelled" : "converted"
        finally
            if process_running(p)
                kill(p)           # SIGTERM
                wait(p)           # kill() is asynchronous — without this the child
            end                   # may outlive the callback that spawned it
        end
    end, Owner("user-1"))
    ```

    Writing this as a bare `wait(p)` inside the `try` would now block forever: there is no
    longer anything that can interrupt it. The loop is what makes the `finally` reachable.
    The same applies to any OS resource the callback owns — a file lock, a socket, a temp
    directory.

### Why a cancellation happened

Several different things set that token, a rolling restart as well as a person clicking *cancel*, and
each run they stop reads as `CANCELLED`. `cancel_reason(task_info)` reports which one it was:

| `cancel_reason` | Who asked | What the record says |
|---|---|---|
| `:user` | `cancel_task` | `CANCELLED`, error `"Cancelled by user"` |
| `:shutdown` | a teardown drain (`shutdown!`, `uninstall!`, server stop) | `CANCELLED`, error `"Cancelled by worker shutdown"` — or nothing at all, if the callback returned normally |
| `:timeout` | an expired `TaskOptions(timeout=…)` | `FAILED`, error `"Timeout of Ns exceeded"` — a deadline is never recorded as a cancellation |
| `:superseded` | re-running a key whose previous run is still executing | nothing: the record already belongs to the new run |
| `:client_disconnected` | the client of the request the run is linked to left (see below) | `CANCELLED`, error `"Cancelled: the client of its request disconnected"`, once the callback stops at a `checkpoint!` |
| `:none` | nobody — it was not cancelled | — |

A run linked to a request also reads that request's `:timeout` (its `serve(handler_timeout = …)`
passed) and `:shutdown` (`terminate` began) as its own; see below. Those are recorded as the
cancellations they are, `CANCELLED` with `"Cancelled by timeout"` or `"Cancelled by worker
shutdown"` once the callback stops at a `checkpoint!`: the `FAILED` row above is the run's own
`TaskOptions(timeout=…)`, which has already thrown.

`cancel_requested(task_info)` is exactly `cancel_reason(task_info) !== :none`, so polling either
costs the same: two atomic reads, plus, for a run linked to a request that is still open, the
request's own check (a clock read, and at most one socket peek every 10 ms). Use the reason when a
callback should react *differently* to a
deploy than to a person:

```julia
submit_task(app, "import", task_info -> begin
    for chunk in chunks
        if cancel_requested(task_info)
            # A shutdown means we are coming back: checkpoint so the next process resumes.
            cancel_reason(task_info) === :shutdown && return checkpoint(done)
            return "cancelled"
        end
        process(chunk)
    end
    return "done"
end, Owner("user-1"))
```

**The first cause wins.** A job someone cancelled a second before a deploy still reports `:user` —
the person did stop it, and the shutdown merely arrived afterwards.

Like the token itself, the reason is **process-local**: a cancel issued on another node reads as
`:none` here, and a cross-process callback has to poll the durable record instead.

### Stopping a job with the request that started it

A handler that submits a job and then waits for its result can link the two, so the job stops when
nobody is waiting for it any more. Pass the request's token,
[`cancel_token(req)`](@ref cancel_token), as `parent`:

```julia
function report(req)
    id = submit_task(app, "report", task_info -> build_report(task_info), Owner(user_id(req));
                     parent = cancel_token(req))
    return Res.json(wait_for_result(app, id))
end
```

When the client disconnects, the handler's `serve(handler_timeout = …)` passes, or `terminate`
begins, the run's `cancel_reason` reads `:client_disconnected`, `:timeout` or `:shutdown` the next
time it checks, and a callback that stops at a `checkpoint!` is recorded `CANCELLED`. The link is
checked where the run already checks its token, not pushed into it: a callback that never checks
never stops, and one parked in its retry backoff sees it when the backoff ends.

**A request that completes cancels nothing.** A handler that submits a job and answers `202` at once
leaves the job running, which is what it meant. Only a cause that came before the response reaches
the run. That is the opposite of Go's default, where a request's context is cancelled when the
handler returns and work meant to outlive it must be detached with `context.WithoutCancel`.

`submit_queued_task` takes `parent` too, for work sent to a declared queue:

```julia
id = submit_queued_task(app, "compute", "render", task_info -> render_scene(task_info),
                        Owner(user_id(req)); parent = cancel_token(req))
```

A queued item can wait in the buffer behind other work, so it gets one more check, when a processor
takes it. **If the request has settled a cause by then, the item never starts:** it is recorded
`CANCELLED` with the request's reason and its callback is never called, because the request has
already been asked to stop and nothing ran. A disconnect that check does not observe lets the item
start, and the run sees it at its first check instead. An item whose request completed while it
waited runs as usual.

A buffered item keeps its request alive until a processor takes it, so a backlog of linked items
holds one request each. The item lets go of the request as soon as it leaves the buffer: a run
holds the link until it ends, and an abandoned item drops it at once. An `External(…)` queue
refuses `parent` with an `ArgumentError`, because its runs execute in a consumer process, which
has no request to poll.

Tasks can also retry on failure by passing `TaskOptions`. `retry_on_failure` retries a callback
that **threw**, never one that returned. If the callback returned but the store refused the write
that records its outcome, Nitro tries that write again, never the callback: three attempts in all,
about 0.1 s and then 1 s apart, logging one warning per retried write. A store that blinked (a
dropped connection, a failover) then records the task `COMPLETED`. If the last attempt fails too,
or the task is cancelled or the worker drains during a wait, the task is recorded `FAILED` once,
with the message *"The callback returned, but its outcome could not be stored
(`<ExceptionType>`)"*, and the callback is not run again. A run on an `External(…)` queue gets the
same retries and the same record from its consumer.

```julia
submit_task(
    app,
    "fragile-import",
    () -> begin
        error("temporary failure")
    end,
    Owner("user-1");
    options=TaskOptions(retry_on_failure=true, max_retries=3, timeout=300),
)
```

!!! warning "`timeout` bounds the wait, not the work"
    When the deadline expires Nitro sets the cancellation token, records the task `FAILED`
    with `"Timeout of Ns exceeded"`, and logs a warning naming the task. The callback keeps
    running — and keeps a thread — until it returns. This is the same contract as Java's
    `Future.get(timeout)` and Go's `context.WithTimeout`: both accept an abandoned unit of
    work rather than an unsafe kill.

    Worker callbacks share the `:default` thread pool with the per-request tasks `serve`
    spawns, so `Threads.nthreads()` abandoned CPU-bound callbacks will wedge the web server.
    A callback that can outrun its deadline **must** poll `cancel_requested(task_info)`, or call
    `checkpoint!(task_info)`, which throws once the token is set; the logged warning is the only
    other signal you get.

    **A timeout is never retried.** `retry_on_failure` covers genuine failures. Retrying a
    timeout cannot help — nothing stopped the attempt that timed out, so `max_retries=3`
    would put four copies of the callback on the pool at once, sharing one `task_info` and
    one set of external side effects.

    **Neither is a `StackOverflowError`, an `OutOfMemoryError` or an `InterruptException`.**
    They report on the process, not the job: a retry would re-run a callback that has just
    overflowed the stack or exhausted memory. The task is recorded `FAILED` with the
    exception's type, on the first attempt.


## Progress Updates

If your callback accepts `task_info`, you can update progress while the job runs.

`TaskInfo.progress` is an atomic field, so assigning it raises `ConcurrencyViolationError`.
Write it through `update_progress!`, which is the only supported path:

```julia
task_id = submit_task(app, "report-99", task_info -> begin
    update_progress!(task_info, 10)
    sleep(1)
    update_progress!(task_info, 60)
    sleep(1)
    update_progress!(task_info, 100)
    return "done"
end, Owner("user-1"))
```

Clients can then poll `get_task_status(app, task_id, Owner("user-1"))` and read `:progress`.

Polling from the browser is the simplest thing that works, but it scales badly: every client asks
every second whether anything changed, and the answer is usually no. To push instead, keep the
polling on the server and stream the changes over Server-Sent Events — there is a worked endpoint,
with its three limits, in [Streaming And Server-Sent Events](@ref). The most important of those
limits belongs here too: **`update_progress!` writes the in-process `TaskInfo` and not the store**,
so intermediate progress is only visible to code running in the same process as the task. The
durable row receives progress at a terminal transition. A run of an [external queue](@ref External-Queues) is
the exception: its consumer stores the progress each time it renews the lease, for every process to read.

## Worker Limits

Worker runs execute on the same thread pool that serves HTTP, so an unbounded runtime lets one
caller starve the server simply by submitting fresh keys. Every runtime therefore enforces limits,
and a submit that would exceed one is refused **before anything is written** (no record, no queued
item) with a `WorkerCapacityError` ([#324](https://github.com/PingoLee/Nitro.jl/issues/324)):

| Limit | Default | Refused as |
|---|---|---|
| Async runs (`submit_task`) in flight at once, runtime-wide | `max_concurrent_runs = 64` | `:runtime`, a `503` |
| Items one queue runs at once | its declared concurrency, `1` for a bare name | not refused: the item waits in the buffer |
| A queue's buffer | 100 items per queue | `:queue`, a `503` |
| One owner's live runs, queued or executing, on both paths | `max_runs_per_owner = nothing` (off) | `:owner`, a `429` |
| Queue names | only those declared through `queues` | `AuthorizationError`, a `403` |

A full queue refuses at once and never blocks the submitting request, so one owner who fills it
cannot hang every other user's request. The client can retry.

A run counts against the cap until its callback **actually returns**. That includes a callback
abandoned by `TaskOptions(timeout=…)`, because the deadline ends the wait, not the work, and the
callback still holds a thread. A queued callback abandoned that way counts too, and when such
abandoned callbacks **alone** fill the cap, the queues **hold** their next item rather than start
another beside them. Ordinary async load never holds a queue, so an async run that waits on a
queued item it submitted cannot deadlock at the cap. Submitters are never held: a full queue still
refuses at once.

A queue's running items count toward `max_runs_per_owner`, but **not** toward
`max_concurrent_runs`. The two are separate bulkheads: counting queued runs against the async cap
would let async load stall every queue, which is exactly the deadlock above.

**`max_concurrent_runs = 64` is sized for I/O.** Sixty-four callbacks that mostly wait on a
database or an HTTP call cost little. Sixty-four that compute fill every `:default` thread many
times over, and request handlers run on those same threads. Do not lower it to protect the server
from heavy jobs; give the heavy jobs a queue instead, as below.

### CPU-Bound Jobs

Julia's tasks are cooperative, and Julia does not preempt them: a callback that computes without
yielding holds its thread until it returns. Worker callbacks and request handlers share the
`:default` thread pool, and Julia has no task priorities, so a burst of CPU-bound jobs delays every
request. With 64 such jobs in flight, a `/health` probe was measured at a p99 of about 4 seconds,
in every thread layout ([#512](https://github.com/PingoLee/Nitro.jl/pull/512)).

A request handler that computes has the same problem, and a queue like the one below is also how
it gets out of it: submit the work, answer `202`, and let the client poll. The measurements,
handlers against a queue against `yield()`, are in [Handlers that compute](@ref).

Bound the work, which is the only in-process lever. Submit CPU-bound jobs to a queue whose
concurrency leaves threads free:

```julia
const CPU_JOBS = Threads.nthreads(:default) - 2      # keep two threads for handlers

serve(app; middleware = [worker_startup(app; queues = ["compute" => max(CPU_JOBS, 1)])])

submit_queued_task(app, "compute", "model-$(id)", task_info -> fit_model(id), Owner(uid))
```

However many are submitted, at most `CPU_JOBS` run at once, and the rest wait in the queue's
buffer. The one way past that bound is a deadline: a callback abandoned by `TaskOptions(timeout = …)`
frees its place in the queue but keeps computing on its thread until it returns, so give a
deadlined CPU-bound job a `checkpoint!`, below, which is what makes the deadline stop it.

Inside a long job, call `checkpoint!(task_info)` every few milliseconds of work. It yields, so a
request waiting for that thread gets it, and then throws `TaskCancelledError` if the run has been
asked to stop. The executor records that as the cancellation it was, never as a failure, and never
retries it:

```julia
submit_queued_task(app, "compute", "model-$(id)", task_info -> begin
    model = init_model(id)
    for (i, batch) in enumerate(batches(id))
        train!(model, batch)              # a few milliseconds of computation
        checkpoint!(task_info)            # yield; stop here if cancelled, timed out or draining
        update_progress!(task_info, 100 * i / nbatches(id))
    end
    return summarize(model)
end, Owner(uid))
```

It is the cooperative half: a job that never calls it gives its thread back only when it returns.
It also makes `TaskOptions(timeout = …)` and a deploy's drain effective for that job, since both
work by setting the token `checkpoint!` reads. A call costs about a microsecond, so calling it
every millisecond of work costs about 0.1%. Neither the queue bound nor `checkpoint!` bounds garbage
collection: a job that allocates heavily still causes stop-the-world pauses that stop handlers too.
Only a separate process isolates that.

The limits are set when a runtime is built, so choose them by building one:

```julia
runtime = WorkerRuntime(persistent_store;
                        max_concurrent_runs = 16,       # size to your threads and your workload
                        max_runs_per_owner = 5,         # opt-in fairness between users
                        queues = ["reports"],           # declared up front
                        allow_undeclared_queues = false)
serve(app; middleware = [worker_startup(app; runtime = runtime, queues = ["reports"])])
```

`max_runs_per_owner` counts this runtime's runs only; several processes sharing a store each count
their own. `nothing` turns either cap off. `default_runtime()` uses the defaults above.

## Task Keys And Deduplication Scope

Task ids are also deduplication keys, so their scope decides who can collide with whom.
Watcher membership is what grants the right to read a task's `:result` and to cancel it —
which means a key that two users can both produce is a key that leaks between them.

### `:user` scope (the default)

The key is namespaced by its owner, so `submit_task` returns `"<user_id>::<task_key>"`:

```julia
a = submit_task(app, "export_report_42", cb, Owner("user-a"))   # "user-a::export_report_42"
b = submit_task(app, "export_report_42", cb, Owner("user-b"))   # "user-b::export_report_42"
```

Two independent tasks. Deduplication still collapses one user's repeat submissions onto
their own running job, but nothing crosses the user boundary. This is what you want for
keys derived from resource ids, which are rarely secret.

Rebuild the id with `scoped_task_key` if you did not keep the return value:

```julia
scoped_task_key("export_report_42", Owner("user-a"))   # "user-a::export_report_42"
```

An `Owner` id may not contain `::`, and may not end in `:`. Both rules exist so that two
different `(user, key)` pairs can never resolve to the same id — without the second,
`(":report", "alice")` and `("report", "alice:")` would collide on `"alice:::report"`. A
colon anywhere else in the owner (`"google:12345"`) is fine.

### `:global` scope

Opt in when one expensive job really should be shared across users — a cache warm, a
nightly rollup, a tenant-wide index rebuild:

```julia
task_id = submit_task(app, "warm-price-cache", cb, Owner(user_id); scope=:global)
```

The key is stored verbatim, so any user can name it. A caller who is **not already a
watcher** is refused with `AuthorizationError`, whether the task is still running (joining
it would hand over read and cancel rights) or already finished (re-running it would discard
the owner's stored result). An HTTP route answers that refusal with a `403`. To allow
sharing, install a watch authorizer — see [Queue And Watch Authorization](@ref).

**Derive `:global` keys from system data, never from request input.** The first submitter of a
key becomes its only watcher, so a user who can guess a key (`"warm-price-cache"`,
`"report-2026-09-25"`) can submit it first and lock everyone else out until retention deletes
the finished record, 7 days by default. An administrator can reclaim a squatted key as soon as
its task has finished:

```julia
release_task!(app, "warm-price-cache", System())   # deletes the finished record; the next submit starts fresh
```

A `:global` key may not contain `::`. That keeps the two namespaces disjoint: without the
restriction, submitting `"victim::export_42"` globally would produce exactly the id
`victim`'s own `:user`-scoped `"export_42"` resolves to, and squat it.

### Picking keys

Use stable keys when duplicate work should collapse into one job:

- `refresh-dashboard`
- `report-2026-03-17`
- `customer-42-sync`

Use unique keys when every request must create a distinct job.

## Database Persistence

By default, Nitro.jl uses an `InMemoryWorkerStore` to hold worker tasks in memory. If your server restarts, volatile tasks are lost.

To make your queues **durable and survive server restarts**, you can configure the database-backed `PormGWorkerStore` using the `NitroPormGExt` extension.

### 1. Configure the PormG connection
Configure PormG with the connection key you want workers to use:

```julia
using Nitro
using PormG

PormG.Configuration.load("workers"; env = something(sync_pormg_env!(), current_env()))
```

The default key is `"db"`. Use a different `db_key` when your worker database uses another PormG connection, for example `db_key="db_bs"`.

### 2. Bootstrap the worker store
Create the task table and indexes, then keep the returned store for worker calls or startup middleware:

```julia
using Nitro
using Nitro.Workers

persistent_store = pormg_nitro_worker(db_key="workers")
```

Task metadata will now be persisted to that database, while live running threads are managed safely in memory to prevent serialization issues.

A task's return value is stored as JSON, and may nest at most **512** levels, the same limit Nitro puts on request JSON. A callback that returns something deeper does not complete. Its completing write throws an `ArgumentError` before the row changes. That holds however deep the value goes, because the depth is checked on the value before it is serialized. The write fails the same way on each of its three attempts, so the task is then recorded `FAILED` with *"The callback returned, but its outcome could not be stored (ArgumentError)"*, about a second later, instead of holding a result nothing could read back. `retry_on_failure` does not run the callback again, because it already returned: return a flatter value. `InMemoryWorkerStore` serializes nothing and has no such limit.

!!! note "Worker runs are detached from the submitter's dynamic scope"
    Nitro spawns every worker task — the async run, each queue's processors, and the
    cleanup scheduler — under a **fresh dynamic scope** rather than the caller's. PormG tracks
    transaction state in a `ScopedValue`, and `Threads.@spawn` inherits those, so without the
    detach a run would execute its own run-start write on the submitting transaction's
    connection: rolled back with your block if it got there first, or writing on a connection
    already returned to the pool if your block committed first. That was never store-specific —
    a callback that queries PormG had the same problem on `InMemoryWorkerStore`, with no Nitro
    store write involved at all.

    **The consequence: a callback sees the *default* of every `ScopedValue`, not your binding.**
    A background run outlives the request that queued it, so this is the intended semantics —
    but anything scope-carried that a callback needs must be captured into the closure
    explicitly.

    **The logger is the one exception, on purpose.** `with_logger` is itself scope-carried, so a
    blanket detach would cut worker `@warn`/`@error` out of a logger an app had configured that
    way. A logger is not a pooled connection — nothing goes stale — so it is captured at the
    submit site and re-established inside the run.

!!! warning "Still submit after the transaction block closes"
    The detach removes the corruption, not the ordering problem. `submit_task` writes the task
    record **synchronously, on your task** — so inside your transaction — while the run it
    spawns reads that record on a *different* connection. Until your block commits, the run
    cannot see its own record, declines the claim, and silently does nothing; the row then
    commits and sits at `PENDING` forever, where zombie recovery (which looks only at `RUNNING`)
    will never reach it. On SQLite that read may instead hit a busy/locked error, in which case
    the store logs a warning and the run dies on the exception — same stuck `PENDING` row, with
    a log line to find it by.

    So submit **after** the block closes, and pass the committed row's id rather than the row:

    ```julia
    id = PormG.run_in_transaction("db") do
        write_audit_row()          # returns the id
    end
    submit_task(app, "report_42", () -> render(id), Owner(uid))
    ```

    The same applies to `worker_startup` / `startup` / `start!` and to the first
    `submit_queued_task` into a queue that is not yet running — each spawns a task that
    lives for the rest of the process.

    On PostgreSQL, a submit that fails inside your block has aborted your transaction as well. If you
    catch its error and carry on, the end of the block raises `TransactionError` and keeps none of
    the block's writes.

    A task call inside a transaction opened on a **different** connection still raises PormG's
    `TransactionError`: the *submitting* call runs on your task, so it is governed by your
    transaction even though the run it spawns is not.

!!! note "Multiple processes sharing one database"
    Because the store persists across restarts, it invites deployments where several
    processes share one database — two app instances behind a load balancer, or a web
    process plus a worker process. Writes that must not lose a concurrent update go
    through the store as single atomic operations rather than read-modify-write: watcher
    grants use a compare-and-set on the stored document, and cancellation uses a
    conditional status transition. An ordinary state save (`set_task!`) never writes the
    watcher list at all, so a task finishing in one process cannot drop a grant another
    process just added.

    **A terminal transition names a *run*, not just a task.** Re-running a finished key
    replaces the record, and the previous run may still be in flight — so the conditional
    transition compares a per-run id alongside the status, and a write from a run that no
    longer owns the record changes nothing
    ([#108](https://github.com/PingoLee/Nitro.jl/issues/108)). Booting through
    `pormg_nitro_worker` adds the `run_id` column to an existing table for you; run
    [`upgrade_guide`](@ref Nitro.upgrade_guide) for the `ALTER TABLE` if you provision the table
    yourself.

    The store's task locks (`Nitro.Workers.TaskLocks`, one `ReentrantLock` per stripe of task
    ids) are **process-local**: they order writes to one task within one process and give you
    nothing across processes. Do not build a read-modify-write on top of them and assume it is
    safe; use the atomic store operations, or add one.

!!! warning "Nitro owns the format of the `watchers` column"
    `nitro_task.watchers` holds a JSON array written by `JSON.json`, and its exact byte
    form is load-bearing in two places: the watcher compare-and-set matches the stored
    document, and user-scoped listing matches the JSON-quoted user id as a substring.

    Do not rewrite that column by hand, from a migration, or from another language. A row
    reformatted with different spacing or escaping — `["alice", "bob"]` rather than
    `["alice","bob"]` — makes the compare-and-set exhaust its retries and raise on the next
    grant, and can make a row silently drop out of a user's task list. Change watchers only
    through the worker API.

### 3. Start workers with the persistent store
Pass the store into the worker startup middleware:

```julia
serve(app;
    middleware=[
        worker_startup(app;
            queues=["reports"],
            store=persistent_store,
            recover_zombies=true,
        ),
    ],
)
```

For direct calls, prefer the App-first form — it resolves the runtime `worker_startup` installed,
so there is nothing to thread through:

```julia
task_id = submit_task(app, "report-42", run_report, Owner("user-1"))
status = get_task_status(app, task_id, Owner("user-1"))
```

Outside a request — a test, a script, a bootstrap — hold the runtime `start!` hands back and pass
it as `runtime=`. Note that this is the *runtime*, not the store: a store cannot run anything.

```julia
runtime = Nitro.Workers.start!(app; queues=["reports"], store=persistent_store)
task_id = submit_task("report-42", run_report, Owner("user-1"); runtime=runtime)
status = get_task_status(task_id, Owner("user-1"); runtime=runtime)
```

## What A Failed Task Stores

When a task fails, Nitro renders the exception your callback threw and stores the text in
`TaskInfo.error`. With `PormGWorkerStore` that is a `TEXT` column, read back by
`get_task_status` and kept until the retention sweep removes the row.

**Exceptions quote their input.** If your callback parses user-submitted data, the parser's
`ArgumentError` echoes the offending bytes — and those bytes are what gets stored:

```julia
submit_task(app, "import", () -> begin
    # If `payload` is user-supplied, this exception carries it into the store.
    parse(Int, payload)
end, Owner(user_id))
```

Nitro is not the one putting user data in that message, so it cannot know which parts are
sensitive. What it does do is bound the text and give you a hook.

### The length cap

Stored error text is truncated to `MAX_STORED_ERROR_CHARS` characters, with a marker naming
the original length. Truncation is by character, never by byte, so a multi-byte message
cannot be cut into invalid UTF-8. `format_error` itself is unbounded — the cap applies to
what is *stored*.

### The redaction hook

`set_error_redactor!` installs a function that rewrites the text before it is stored:

```julia
# Keep the exception type, drop everything it quoted.
set_error_redactor!(worker_store(app), (exc, rendered) -> string(nameof(typeof(exc))))

# Or redact selectively, leaving ordinary failures diagnosable.
set_error_redactor!(worker_store(app), function(exc, rendered)
    exc isa MyApp.UserDataError ? "UserDataError (details withheld)" : rendered
end)
```

The hook receives the **full** rendering, before truncation, so it decides about the whole
message rather than a prefix; the cap is applied to whatever it returns. A redactor that
throws does not lose the failure — the task still reports `FAILED`, and the stored text
degrades to the exception type alone.

### Retention

`worker_startup` runs a cleanup scheduler by default (`cleanup_enabled=true`,
`cleanup_interval_hours=24`), so finished rows — error text included — are pruned on the
retention window rather than kept forever. A sweep that throws — a transient store error,
say — is logged and retried on the next interval: it neither stops the scheduler nor makes
`shutdown!` throw. A tick that retires rows logs
`"Nitro.Workers: task retention sweep complete"` at `@info` with `deleted` and `retain_days`. A
tick with nothing to retire logs the same line at `@debug`. If you set `cleanup_enabled=false`, you
own retention, and stored error text lives as long as the row does. That also turns off the
periodic zombie sweep, which runs on the same tick when `zombie_min_age` is set (see *Startup
Zombie Task Recovery* below).

!!! warning "Treat `TaskInfo.error` as attacker-influenceable"
    It is free text derived from an exception your own code raised. The safest posture is to
    keep user data out of exception messages in task callbacks; the hook above is the
    fallback for when you cannot.

## User Access Control

To support multitenant backends, Nitro.jl workers include built-in authorization mechanisms.

### Who is asking: `Owner` and `System`

Every task API takes a **`TaskAuthority`**, and it is required — there is no arity that
omits it:

- **`Owner("user-123")`** — acts as that identity. It is a validated id: it may not be
  empty, contain `::`, or end in `:`, so an identity you can grant is always one that can
  be constructed again later to use the grant.
- **`System()`** — the explicit bypass. Unscoped: every task, every result.

`System()` is deliberately more to type than `Owner(...)`. Before, the bypass was an
*omitted* argument, which made the unsafe call the shorter one and left a call site that
had simply forgotten to scope indistinguishable from one that meant not to. Now the
bypass is a value you name, greppable in review and in a security audit.

```julia
using Nitro.Errors: AuthorizationError

task_id = submit_task(app, "my-task", heavy_job, Owner("user-123"))

status = get_task_status(app, task_id, Owner("user-123"))     # ok
get_task_status(app, task_id, Owner("intruder-99"))           # :status => "NOT_FOUND", as for a missing id
get_task_status(app, task_id, System())                       # ok — admin path, unscoped

get_task_status(app, task_id)                                 # MethodError, not a bypass
get_task_status(app, task_id, "user-123")                     # MethodError — not an authority
```

A task the caller may not see is answered **exactly** like a task that does not exist, by
`get_task_status` and `cancel_task` alike: `Dict(:error => "Task not found", :status =>
"NOT_FOUND")`. Map it to a `404`. Raising `AuthorizationError` there instead, as Nitro once
did, told any authenticated user which ids exist, and ids are usually derived from resource
ids, so they are guessable. `AuthorizationError` remains for the **submit** paths, where a
refusal reveals nothing the caller did not already name, and Nitro answers it with a `403`.

### Where authority comes from

Two sources, and they are not equal:

1. **The task id.** Under the default `:user` scope the id is `"<owner>::<key>"`, so
   ownership is *derived*, not stored — `owner_of` reads it back. Nothing can
   revoke it: not a lost watcher entry, not a concurrent write from another process.
2. **The `watchers` list.** Additional grants layered on top. The submitter is added
   automatically.

A `:global` task is stored under its verbatim key and therefore has **no owner half**. For
those, `watchers` remains the entire gate — including for the creator. That asymmetry is
deliberate: deriving ownership adds an authority source for `:user` ids without removing
one for `:global` ids.

Because watcher membership is still the gate for `:global` tasks, a user does not become a
watcher of a task they did not create just by naming its key. Under `:user` scope they
cannot name it at all; under `:global` scope they are refused unless a watch authorizer
says otherwise.

### Granting access to a second identity

The identity that *submits* a task is not always the identity that *polls* it. A browser
may upload under a deliberately short-lived credential while your own backend, holding a
different long-lived one, drives the progress bar — and extending the browser's credential
to cover the whole job is the thing that split exists to prevent.

Pass `watchers` at submit time:

```julia
task_id = submit_task(app, "import-42", run_import, Owner("browser-client");
                      watchers = [Owner("backend-service")])

# The backend can now poll and cancel, under its own identity:
get_task_status(app, task_id, Owner("backend-service"))
```

The grant is made **at submit time, by the owner**. That is the moment the owner is already
resolved and authorized, so there is no second authorization question to answer — and no
post-hoc public grant call that would become another route into the watcher list.

Two things to know before you use it:

- **A grantee can cancel, not just read.** `cancel_task` gates on the same list, so a grant
  hands over the owner's rights minus ownership. There is no read-only grant.
- **Grants do not survive a record reset.** Re-running a *finished* key replaces the record
  and resets its watchers to the resubmitter, so pass `watchers` again on each such
  resubmission. Granting an identity that is already a watcher is a no-op.

## Queue And Watch Authorization

Two independent hooks, installed on the store.

### Queue authorization
Restrict who may submit to a queue:

```julia
function my_queue_authorizer(queue_name::String, user_id::String)::Bool
    # Only admins can push tasks to the maintenance queue
    if queue_name == "maintenance"
        return user_id == "admin-user"
    end
    return true
end

set_queue_authorizer!(worker_store(app), my_queue_authorizer)
```

This runs on **both** submit paths. `submit_queued_task` passes the queue it was given;
`submit_task` has no declared queue, so it passes `DEFAULT_QUEUE_NAME` (`"default"`),
following the convention every comparable queue uses. An authorizer written as an allowlist
must therefore permit `"default"`, or `submit_task` is closed to everyone:

```julia
set_queue_authorizer!(worker_store(app), (queue_name, user_id) ->
    queue_name == DEFAULT_QUEUE_NAME || queue_name in queues_for(user_id))
```

### Watch authorization
Decide who may join or reuse a `:global` task key someone else already owns:

```julia
# Decide from data already in memory — see the warning below.
set_watch_authorizer!(worker_store(app), function(task_key, watchers, user_id)
    return ORG_OF[first(watchers)] == ORG_OF[user_id]
end)
```

Without this hook, cross-user submission of an existing `:global` key is refused. `watchers`
is a copy, so mutating it has no effect. It is never empty: for a key that does not exist yet,
which the hook sees when a `watchers=` grant is checked, it is the submitter alone.

!!! warning "The hook runs under the task's lock"
    Every submit, run start, finish, cancel and zombie verdict on that task id takes the same
    lock, and so do the other ids that share its stripe, so blocking inside the hook stalls all
    of them. Make it a pure in-memory predicate: no database queries, no calls into the worker
    API (a `submit_task` or `cancel_task` on another id would take that id's lock too, and two
    such hooks deadlock each other, so a call that takes another id's lock throws
    `ConcurrencyViolationError` instead), and never `fetch` a spawned task that touches the same store —
    the child cannot take a `ReentrantLock` its parent holds, and any id it touches may share
    that stripe, so that deadlocks. Resolve
    org/tenant membership into memory before installing the hook.

!!! note "Re-running a finished shared key resets its watchers"
    A terminal task is replaced, not resumed, so the new submitter becomes the only watcher.
    Everyone else holding that id starts getting `"NOT_FOUND"` until the hook
    re-approves them — and a pure status-polling route never re-submits, so it cannot
    re-approve itself. Give shared ids a short life, or re-submit rather than only poll.

## Startup Zombie Task Recovery (Option B)

To protect databases from stuck `RUNNING` tasks when a server or worker process crashes unexpectedly, Nitro.jl implements **automatic startup recovery**.
* When the server starts up (via the `worker_startup(app; ...)` middleware), it sweeps the database store for all tasks marked as `RUNNING`.
* For each task, it checks if there is a live, in-memory execution thread running in the current process.
* If there is no live execution (meaning the task is a "zombie" orphaned by a previous crash), it marks the task status as `FAILED` with the error: `"Worker process terminated unexpectedly mid-execution."`
* By default, automatic recovery is enabled (`recover_zombies=true`).

The sweep is process-local: it asks whether *this* runtime holds a live handle for the task. Since
the teardown drain (see *Teardown drains, within a bound*, above) keeps
the handle of a run it could not finish, restarting a **reused** runtime does not mark such a run
`FAILED`. A restart that builds a *new* runtime still sweeps it, because handles never cross
runtimes — which is also why a genuine crash is still recovered.

The sweep reads only three columns of each `RUNNING` record (its id, run id and start time),
through the store method `list_running_task_refs`. It never deserializes a task's `result` or
`watchers`, so a record with a malformed blob is still recovered rather than hiding every other
zombie behind it. It reads them `ZOMBIE_SWEEP_BATCH` (500) at a time, keyset-paged on the id, so a
large crash backlog is worked through in bounded steps rather than loaded whole. Pass
`batch_size` to `recover_zombie_tasks!` to change that. If a read fails, the sweep logs the error
and stops for this boot, keeping what it already recovered. If a *write* throws (a connection
dropped mid-update, say), the sweep logs `"zombie recovery failed mid-sweep"` with its counts and
rethrows, which fails `start!`: after a failed write, the sweep cannot know whether that
transition landed. That log line, like every worker log line that carries an exception, carries a
`Nitro.Errors.LoggedException` in place of the store's error: its type name and the text the
console shows, never the object. A database error's object can hold the server's full message, and
on PostgreSQL a constraint violation's `DETAIL` quotes the task row.
Startup carries on either way. A custom store that does not implement `list_running_task_refs`
still works: the default derives it from `get_all_tasks`, at the cost of a full read of each record.

The boot sweep logs at `@info` before it starts and again when it finishes. The finishing line
is emitted **every time**, including when it recovered nothing. The periodic re-sweep, described
in the warning below, is quieter. A boot sweep logs:

```
[ Info: Nitro.Workers: scanning for zombie tasks
│   zombie_min_age = nothing
└   batch_size = 500
[ Info: Nitro.Workers: zombie recovery complete
│   candidates = 3
│   recovered = 2
│   spared_live = 1
│   too_recent = 0
│   lost_race = 0
└   leased = 0
```

The sweep runs after the startup banner and before the first request is served. If a boot
announces itself and then goes quiet, look for these two lines. A "scanning" line with no
"complete" line means the sweep is still working, or is stuck. Only counts are logged, never a
task's `result` or `error`. `lost_race` counts records that another writer finished, cancelled or
re-ran between the sweep's read and its write. The sweep leaves those alone. `leased` counts runs
that a separate consumer process holds under a lease. Their liveness is the lease, not a handle in
this process, so the sweep never judges them. It stays `0` unless the store backs a queue run by a
consumer process.

!!! warning "Several processes sharing one store: set `zombie_min_age`"
    "No live handle" is a fact about *this* process only. A node that boots while another node's
    task is genuinely mid-run sees that task as a zombie and marks it `FAILED`. Bound the sweep to
    claims too old to belong to any live run:

    ```julia
    worker_startup(app; queues = ["reports"], store = persistent_store,
                   zombie_min_age = Hour(2))   # longer than any task legitimately runs
    ```

    Records claimed more recently are left `RUNNING` for a later sweep. A record with no
    `started_at` is always adjudicated. The default, `nothing`, bounds nothing, which suits a
    single process: its crashed tasks are recovered on the very next start.

    With a bound, the sweep also re-runs on every tick of the retention scheduler, so a claim
    deferred at boot is recovered once it ages past the window. After a crash and a quick
    restart, those tasks leave `RUNNING` within `zombie_min_age + cleanup_interval_hours`, rather
    than at some later boot. The re-sweep rides the retention tick, so `cleanup_enabled = false`
    turns it off, and so does `recover_zombies = false`. Without a bound there is no re-sweep:
    run on a timer, an unbounded sweep would fail another process's live runs on every tick.

    The periodic sweep logs the way the retention sweep does. It emits `"zombie recovery
    complete"` at `@info` only when it recovered something, and at `@debug` otherwise. The
    unconditional pair above belongs to the boot sweep.

## When Not To Use Workers

Do not use `InMemoryWorkerStore` for jobs that must survive server restarts. For durable in-process queues, always configure the `PormGWorkerStore` extension.

Even with database persistence, keep in mind that `Nitro.Workers` is an in-process runner. Move to a dedicated external queue cluster (like Celery or Sidekiq) if you need:
- cross-machine execution or horizontal scaling across separate nodes
- extremely heavy CPU-bound job queues that should not compete with your web server thread pool
  even when bounded, or that allocate enough for their garbage collection to stall it

That last point is load-bearing rather than advisory. Worker callbacks run on the `:default` thread pool — the same pool `serve` spawns every request into — and nothing can stop one: a cancelled or timed-out CPU-bound callback holds its thread until it returns of its own accord. `Threads.nthreads()` of those and the web server has no thread left to answer on. Bound them with a queue's concurrency ([CPU-Bound Jobs](@ref)), make every long callback call `checkpoint!(task_info)` or poll `cancel_requested(task_info)`, or run the work out of process.

## Summary

Use `Nitro.Workers` when you need lightweight or persistent background execution for Nitro requests.

- use `worker_startup(app; ...)` to bootstrap workers with the server, and pass the same `app` first to every task call
- use `PormGWorkerStore` to persist task state to your database
- pass an `Owner(...)` on submission and on every read; `System()` is the named, unscoped bypass
- use `submit_task(...)` for parallel jobs
- use `submit_queued_task(...)` for ordered queue processing, on a queue name declared in `queues`
- use `register_job!` and `Job(name, args)` for work that may one day run out of process, and only ever add fields, with defaults, to an argument type
- expect `WorkerCapacityError` (a 503, or a 429 for a per-owner quota) when a limit is reached, and size `max_concurrent_runs` to your workload
- read and cancel with the id the submit call **returned**, not the `task_key` you passed
- call `checkpoint!(task_info)` (or poll `cancel_requested(task_info)`) in any long-running callback — `cancel_task` and `timeout` do nothing without it
- use `scope=:global` only when a job is genuinely shared, and pair it with `set_watch_authorizer!`
- use `get_task_status(...)` and `get_queue_status(...)` to monitor work
- use `TaskOptions(...)` for retries and timeouts
