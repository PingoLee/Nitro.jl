---
description: Workers module — persistent stores, user_id/watchers, queue authorizers, zombie recovery
---

# Nitro.jl Workers Module

This rule applies when changing the Workers queue, `NitroPormGExt` worker storage, or worker tests.

## 1. Context & Architecture

The worker system supports both volatile in-memory queues and persistent database stores with access control.

### Two objects: the store and the runtime

Split in [#167](https://github.com/PingoLee/Nitro.jl/issues/167). One question decides which one a
change belongs to: **the store answers *"what does the record say?"*; the runtime answers *"what is
this process doing right now?"***.

- **`AbstractWorkerStore`** (`src/Workers/registry.jl`): data access plus policy hooks, 16 required
  methods, plus an **optional** five-method claim capability (`CLAIM_STORE_INTERFACE`, checked by
  `missing_claim_methods`) that only a store backing a queue run by a separate consumer process
  needs ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). It owns **nothing that runs** —
  no queue, no scheduler, no `Task` handle — which is what makes the #29 leak unrepresentable
  rather than merely fixed.
- **`WorkerRuntime`** (`src/Workers/runtime.jl`): the declared queues and their processor tasks,
  the cleanup scheduler, and `active_tasks` / `active_task_infos`. `shutdown!` takes one. It is
  parametric on the store type so `rt.store` stays concrete.
- **One store may back several runtimes.** Two `App`s over one `PormGWorkerStore` get their own
  queues and scheduler, and `uninstall!` on one cannot stop the other's processors. Policy stays on
  the store, so they correctly share one security posture.
- **`InMemoryWorkerStore`**: Volatile, thread-safe store in `src/Workers/registry.jl`. Its records
  *are* the objects callbacks hold, so it is the one backend that implements `clear_records!`.
- **`PormGWorkerStore`**: Persistent store in `ext/NitroPormGExt.jl`.
- **Volatile execution handles**: running `Task` objects and the live `TaskInfo` cache live on the
  **runtime**, in `active_tasks` / `active_task_infos`. Entries are keyed by task id but describe one
  **run** — only the run that registered one may tear it down (see §6).
- **Queue authorization hooks**: Optional `queue_authorizer(queue_name, user_id)::Bool`, consulted on
  **both** submit paths — `submit_task` has no declared queue, so it passes `DEFAULT_QUEUE_NAME`.
- **Watch authorization hooks**: Optional `watch_authorizer(task_key, watchers, user_id)::Bool`,
  consulted only when a caller submits a key that already exists and that they do not already watch.
- **Watchers**: Task submissions register the submitting `user_id` as a watcher. Read/manage APIs validate watcher access when `user_id` is supplied. Watcher membership is the *only* gate on reading a
  result and cancelling, so it is never granted implicitly — see §2.

## 2. Task API

**Every task API takes a required `TaskAuthority`.** `Owner("user_123")` is a validated identity;
`System()` is the explicit, unscoped bypass. There is no arity that omits it — a call that forgets
to scope is a `MethodError`, not a silent bypass
([#48](https://github.com/PingoLee/Nitro.jl/issues/48)). Never re-introduce an optional or
defaulted authority argument, and never let a `String` stand in for one: `user_id=nothing` **and**
`user_id=""` were both full bypasses, and the empty-string case was reachable by reading a missing
claim into an empty string.

**The submit call returns the id, and it is not the `task_key` you passed.** Task ids double as
deduplication keys, so `scope` decides who can collide with whom
([#19](https://github.com/PingoLee/Nitro.jl/issues/19)).

```julia
# scope=:user (the default) — id is "user_123::report_42"; no cross-user collision is possible
task_id = submit_task("report_42", () -> work(), Owner("user_123"))
task = get_task_status(task_id, Owner("user_123"))
cancel_task(task_id, Owner("user_123"))
user_tasks = get_all_tasks(Owner("user_123"))

# Rebuild the id when the return value was not kept
task_id == scoped_task_key("report_42", Owner("user_123"))

# scope=:global — verbatim key, system-wide dedup. A caller who is not already a watcher is
# refused (AuthorizationError) whether the task is live or finished, unless a watch authorizer
# allows it. Finished counts: replacing the record would discard the owner's result.
shared = submit_task("warm-cache", () -> work(), Owner("user_123"); scope=:global)

# The bypass, only when the app intentionally allows it — and greppable because it is named:
public_status = get_task_status(task_id, System())
```

**Grant a second identity at submit time, never after.** `submit_task(...; watchers=[Owner("svc")])`
is the supported way to let a different identity poll or cancel a task
([#96](https://github.com/PingoLee/Nitro.jl/issues/96)) — the owner is already resolved and
authorized there, so no second authorization question arises. Do not add a public post-hoc
`add_watcher!(task_id, ...)`: that would be a second route into the watcher list, which is the
surface [#19](https://github.com/PingoLee/Nitro.jl/issues/19) closed. The store-level
`add_watcher!` performs no authorization and is not that API. A grantee gets read, list **and**
cancel, because `cancel_task` gates on the same list.

**Authority comes from the id; `watchers` only adds to it.** `owner_of(id)` reads the owner half
back out of a `:user` id, so ownership is derived and unclobberable — a lost watcher append or a
full-row write from another process cannot evict an owner from their own task. A `:global` id has
no owner half, so for those `watchers` remains the entire gate, including for the creator. Keep
that asymmetry: it is what makes deriving ownership purely additive.

Never hand-build a scoped id by string concatenation. `Owner` rejects a `user_id` that is empty,
contains `::`, **or ends in `:`**, and `scoped_task_key` rejects a `:global` `task_key` that
contains `::`. Those rules together are what make `(user, key) → id` injective, keep the two
scopes' id spaces disjoint, and make `owner_of` a total inverse; drop any one and two distinct
pairs collide.

### Linking a run to its request — `parent`

`submit_task(…; parent = cancel_token(req))` ([#662](https://github.com/PingoLee/Nitro.jl/issues/662))
and `submit_queued_task(…; parent = cancel_token(req))`
([#906](https://github.com/PingoLee/Nitro.jl/issues/906)) link a run to the request that submitted
it. The run reads the request's cause (`:client_disconnected`, `:timeout`, `:shutdown`) as its own
at its next `cancel_requested`/`checkpoint!`. The rules that hold the link together:

- **Completion never cancels.** The run reads the request's own view, never the token's
  `:completed`: a handler that submits a job and returns `202` leaves it running. Do not "fix" that
  into Go's cancel-on-return.
- **A queued item is checked again when a processor takes it.** If its request settled a cause
  while the item sat in the buffer, the item is recorded `CANCELLED` with that reason, through the
  run-fenced CAS from `PENDING`, and its callback never starts. A cause of the run's own (a drain's
  `:shutdown` set after the claim) does not count here: that item starts and stops at its first
  check, like an unlinked one.
- **A buffered item holds its request's token until a processor takes it**, which hands the link
  to the run; the run drops it when it ends. Every other exit (a declined claim, a cancel at
  dequeue, a teardown abandoning the item, a submit that never reached the buffer) drops it at once.
- **`External(…)` queues refuse `parent`** with an `ArgumentError`: the run happens in another
  process, which a request token cannot reach.
- **A check the executor makes outside the callback cannot fail the run**
  ([#909](https://github.com/PingoLee/Nitro.jl/issues/909)). Reading the request can run its
  disconnect probe, which rethrows a socket error other than the peer leaving. The dequeue check,
  the attempt loop's checks between attempts and the cancel message read it through
  `_settled_cause`, which counts a non-fatal throw as no cause. The callback's own check is the
  public `cancel_reason` and still throws, which fails that attempt.

### Reporting progress — never assign the field

`TaskInfo.progress` is declared `@atomic`. Plain assignment from a callback throws
`ConcurrencyViolationError`:

```julia
# ✗ throws — violates the @atomic field
task_info.progress = 50

# ✓ the only supported write
update_progress!(task_info, 50)     # 0–100 scale, returns the task
```

The workers tutorial used to show the assignment form
([#54](https://github.com/PingoLee/Nitro.jl/issues/54)); it was corrected alongside the #19 fix. Do
not copy the assignment form from anywhere it survives, and fix it where you find it.

### The rest of the exported surface

`Workers` exports considerably more than the four functions above. The ones worth knowing before
you add anything:

| API | Purpose |
|-----|---------|
| `submit_queued_task` | Execution on a declared queue: items start in FIFO order, at most the queue's concurrency `k` at once (`queues = ["email", "compute" => 6]`; a bare name is `k = 1`). Was `submit_sequential_task` until [#513](https://github.com/PingoLee/Nitro.jl/issues/513). A queue's runs count toward `max_runs_per_owner`, never `max_concurrent_runs` |
| `get_task_status`, `cancel_task` | Read and cancel. A task the authority may not see answers **exactly** like a missing one (`:status => "NOT_FOUND"`), never `AuthorizationError` — that difference was a task-existence oracle ([#323](https://github.com/PingoLee/Nitro.jl/issues/323)). `AuthorizationError` is left to the submit paths, and `handle_error` answers it with a 403 |
| `release_task!` | **Admin only**, takes `System()`: deletes a *finished* record through the fenced `try_delete_task!`, so a squatted `:global` key can be reused |
| `WorkerRuntime(store; max_concurrent_runs = 64, max_runs_per_owner = nothing, allow_undeclared_queues = false, queues)`, `WorkerCapacityError` | Limits ([#324](https://github.com/PingoLee/Nitro.jl/issues/324)). A submit past a limit is refused **before anything is written** — `:runtime`/`:queue` a 503, `:owner` a 429 — and a full queue never blocks in `put!`. Only declared queue names get a queue (else `AuthorizationError`). A run holds its reservation until its callback *returns*, a timed-out one included (`_RunHandoff`, one per attempt); a timed-out *queued* callback then counts against the runtime cap, and queues hold their next item only while such abandoned callbacks *alone* fill it (never on async load: an async run waiting on a queued item would deadlock). Every other exit releases the reservation exactly once, by `run_id`. `reservation_lock` is a leaf, and `queue_lock` is never taken inside a `lock_tasks` stripe |
| *(not exported)* `get_task_info`, `add_watcher!`, `set_task!`, `replace_task!`, `try_transition!`, `try_delete_task!`, `delete_task!`, `cleanup_tasks!`, `clear_records!`, `list_running_task_refs`, `RunningTaskRef`, `task_locks`, `TaskLocks`, `get_active_task[_info]`, `register_run!`, `WorkerQueue`, `QueueItem`, `get_worker_queues`, `get_queue_lock` | The store contract and the run/queue internals. Backends extend them qualified; they perform no authorization, so they must not become application API again (#323) |
| *(not exported)* `claim_next!`, `renew_leases!`, `release_claim!`, `requeue_expired!`, `count_external_runs`, `LeaseRenewal`, `LeasePolicy`; *(exported)* `missing_claim_methods` | The optional claim capability (#514). Each of the first four is one fenced store statement, never a read-modify-write under `lock_tasks`, and **never called under `lock_tasks`** (a SQLite claim transaction takes the database write lock). `count_external_runs` is a plain read, the one the submit path calls under `lock_tasks` (the key's stripe plus the admission lock, #711). `release_claim!` takes the queue's `policy` and records a run `FAILED` at its attempt bound, so the bound holds for any consumer, not only a well-behaved one |
| `External`, `declare_queues!` | A queue's placement (#514). `declare_queues!(app, [...])` writes the **App's** declarations (extension slot `:workers_queues`), which `worker_startup`/`start!` merge and a consumer reads; an `External(…)` passed anywhere else is refused with a pointer to it. An external queue gets no processor and no channel; its submit records an `external = true` row and **reserves nothing in this runtime**, because no local run would ever release it — `max_pending` and `max_runs_per_owner` are counted in the store instead (`_admit_external!`). It refuses a closure and a submit's own `options` (those live on `External(…; options)`). A store with no claim capability, or one `_visible_across_processes` says no consumer can read (`InMemoryWorkerStore`), is refused before anything is installed |
| `scoped_task_key`, `DEFAULT_QUEUE_NAME` | Resolve a `(task_key, user_id, scope)` to its stored id; the queue name `submit_task` authorizes against |
| `get_queue_status` | Queue-wide introspection — **admin only**, takes `System()`; an `Owner` is a `MethodError` |
| `update_progress!` | The only safe write to `TaskInfo.progress` |
| `cleanup_old_tasks`, `start_cleanup_scheduler`, `stop_cleanup_scheduler!` | Retention |
| `shutdown!`, `reset_runtime!` | Teardown — takes a `WorkerRuntime`, never a store. Both take `drain_timeout`; `shutdown!` defaults to `WORKER_DRAIN_TIMEOUT_SECONDS`, `reset_runtime!` to `0` |
| `WorkerRuntime`, `default_runtime`, `worker_runtime`, `install!`, `uninstall!`, `worker_store`, `default_store` | Lifecycle and resolution. An App-first call on an App with no runtime throws `WorkerUnavailableError` (a 503) and never falls back to `default_runtime()`, which carries none of the app's policy; `worker_startup(app; …)` installs when it is *built*, ahead of the listener; the bare `worker_startup()` runs `default_runtime()` and refuses `store=`/`runtime=` ([#322](https://github.com/PingoLee/Nitro.jl/issues/322)) |

**`runtime=` is the public keyword; `store=` only selects a backend.** Every read and submit call
takes `runtime::WorkerRuntime=default_runtime()`, or resolves one from an `App` first argument.
`store=` survives on exactly four entry points — `install!`, `start!`, `startup`, `worker_startup`
— because that is where a backend is *chosen*. A `store=` on a submission call would be a lie: a
store cannot run anything.

**A new backend implements no teardown method at all.** `shutdown!` is a concrete method on
`WorkerRuntime`, so there is no fallback to forget — which is what closes
[#29](https://github.com/PingoLee/Nitro.jl/issues/29) as a *class* rather than an instance. Two
optional store methods exist, and neither is a `WORKER_STORE_INTERFACE` row, so `missing_store_methods`
never lists them:

- `clear_records!`: volatile backends only. `reset_runtime!` calls it, and the default must stay a
  no-op so a reset can never delete durable rows.
- `list_running_task_refs`: the zombie-recovery scan
  ([#236](https://github.com/PingoLee/Nitro.jl/issues/236)). The default derives it from
  `get_all_tasks`, which is correct but deserializes every `RUNNING` record in full. A serializing
  backend implements it as a projection of `id`, `run_id` and `started_at`. It must **rethrow** a
  read failure: an empty result means "nothing to recover", so a swallowed error would pass for a
  clean sweep.

**`get_all_tasks` rethrows a failed read too, paged or not; it skips an undecodable row alone**
([#267](https://github.com/PingoLee/Nitro.jl/issues/267)). The unpaged PormG listing used to
swallow every error into `TaskInfo[]`, so one bad `result` blob emptied the admin and user
listings. A row that does not decode is now dropped by itself, before the authority gate. Schema
drift (no `run_id` column) is not a bad row, and it still throws. JSON.jl quotes the stored text
around a parse failure, so its message carries part of a `result` or a session payload. Two
guarantees keep that text out of logs, and both stay:
- **At the source**, `_parse_stored_json` replaces the parse error with a value-free one, thrown
  *after* the `catch` so the original is not on the exception stack. That is what protects the
  rethrow path, because a request handler's error logger prints a message in full.
- **At each warning**, the listing, `get_task_info` and the session decode log the exception type
  and task id, never the message.

**`get_task_info(store, id)` is the DURABLE read.** A store must not cache live objects. Serving a
running callback's own object to a reader is `get_task_info(runtime, id)`, and the split is
load-bearing: run-start reads durably, because a live-preferring read there hands a re-run its
predecessor's `TaskInfo` and the `run_id` fence then strands it at `PENDING` forever. That was a
real `PormGWorkerStore` defect (#167). The rule: **a call about to *claim* a run reads the store; a
call that is *reporting* reads the runtime.**

## 3. Database Persistence

Configure PormG, then bootstrap the store:

```julia
# db_key defaults to "db"; "workers" below is an explicit override, not the default.
persistent_store = pormg_nitro_worker(db_key="workers")
app = App(mod = @__MODULE__)
serve(app; middleware=[worker_startup(app; queues=["reports"], store=persistent_store, recover_zombies=true)])
```

## 4. Queue And Watch Authorization

Two independent store hooks. Both are `Ref{Any}` slots invoked through `Base.invokelatest`; a
`nothing` authorizer disables the queue check and **denies** every cross-user watch.

```julia
# Gates submission. Runs on both submit paths — submit_task passes DEFAULT_QUEUE_NAME
# ("default"), so an allowlist authorizer must permit it or submit_task is closed to everyone.
function my_queue_authorizer(queue_name::String, user_id::String)::Bool
    queue_name == "maintenance" && return user_id == "admin-user"
    return true
end
set_queue_authorizer!(persistent_store, my_queue_authorizer)

# Gates joining or reusing an existing key the caller does not already watch.
# `watchers` is a copy. The hook runs under the key's `lock_tasks` stripe, which
# every submit, run start, finish, cancel and zombie verdict on that key takes,
# and which a share of the other keys hash to (#711) — so make it a pure
# in-memory predicate. No DB queries, no worker-API calls (one on another key
# throws `ConcurrencyViolationError`: a section is about one key, #717), and never `fetch` a
# spawned task that touches the same store: the child cannot take a
# ReentrantLock its parent holds, and any key it touches may hash to that
# stripe, so that deadlocks.
set_watch_authorizer!(persistent_store, function(task_key, watchers, user_id)
    return ORG_OF[first(watchers)] == ORG_OF[user_id]
end)
```

The hook is store-wide, not per-scope: it fires on *any* collision with an existing key.
In practice the id rules above make that unreachable for `:user` ids — a foreign caller
cannot produce one — so it governs `:global` keys and app-written records only. Re-running
a finished key replaces the record, so its watcher list resets to the submitter and
previously-authorized sharers must be re-approved.

A new backend must implement `get_watch_authorizer` / `set_watch_authorizer!` alongside the queue
pair — see §6.

## 5. Zombie Task Recovery

On startup, `RUNNING` tasks without a live in-memory `Task` are marked `FAILED` when `recover_zombies=true`.

**Except a leased run** ([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). A run a consumer
process claimed carries `claimed_by`, and its liveness is its lease, not a handle in any process
but that consumer's, so the criterion above would fail every run a consumer is executing. The sweep
reads `claimed_by` off each `RunningTaskRef`, skips those runs **first**, and counts them as
`leased`. `requeue_expired!` is the only thing that adjudicates them. Do not "simplify" the skip
into the SQL: like `zombie_min_age`'s filter, it runs in Julia so a skipped row is still counted.

The web process runs `requeue_expired!` on its retention tick, in a `try` of its own between the
periodic zombie sweep and retention, with its runtime's external policies and
`on_unknown_queue = :skip` (`_requeue_expired_tick!`). It is the fallback for a queue whose
consumers are all gone, and a no-op on a runtime with no external queue. **It never adjudicates a
queue its runtime does not declare**: that queue may belong to another app on the same store, or
to a newer deploy, so failing its runs closed is the consumers' call (they keep the default
`:fail`). It is safe from any number of processes because every
outcome is fenced on the expiry, so it needs no bound the way the zombie sweep does.

Since [#176](https://github.com/PingoLee/Nitro.jl/issues/176) that criterion is correct rather than
conditionally correct: a teardown no longer manufactures zombies out of runs that are still
executing. The window is narrower, not gone — run handles are per-runtime, so a restart that builds
a **new** `WorkerRuntime` over the same store still sweeps the previous one's abandoned runs. That
is also what keeps a genuine process crash recoverable.

**The sweep is bounded, and paged listings are keyset in SQL**
([#236](https://github.com/PingoLee/Nitro.jl/issues/236),
[#237](https://github.com/PingoLee/Nitro.jl/issues/237)). It reads `list_running_task_refs`, a
three-column projection, never the listing, and walks it `ZOMBIE_SWEEP_BATCH` records at a time.
No lock is held across the listing: each record's verdict (the live-handle check and the fenced
write) takes that key's `lock_tasks` stripe, which is all that orders it against a run registering
in this process ([#711](https://github.com/PingoLee/Nitro.jl/issues/711)).

Paging is keyset on the id (`id > after ORDER BY id LIMIT n`), never offset: the sweep moves every
row it adjudicates out of `RUNNING`, so an offset page would skip rows.

A database backend pages **in SQL and never re-sorts in Julia**. `ORDER BY` and `>` share the
column's collation, which on a non-C PostgreSQL collation is not Julia's codepoint order. That is
why the paged `Owner` listing is one `Qor` query and not the unpaged path's two legs merged in
Julia.

A paged method returns fewer than `limit` only when nothing is left. A row it skips, whether
through the authority gate, an undecodable blob, or an unparseable `run_id`, is made up from past
the cursor.

**A `RUNNING` row whose `run_id` does not parse is skipped forever, by decision**
([#267](https://github.com/PingoLee/Nitro.jl/issues/267)). It gets an ids-only warning on every
boot, and retention never retires it. Only a hand edit or an app-side write produces one, since
pre-#108 rows are backfilled with the nil UUID, which parses. Do not "fix" it with an unfenced
(`run_id = nothing`) FAILED write. `lock_tasks` is process-local, so if another process has
already failed the row and the key was re-run, the stale unfenced write fails the live successor,
which is the #108 defect. The operator repairs the row.

**`zombie_min_age` bounds OLD claims in, never recent ones**
([#239](https://github.com/PingoLee/Nitro.jl/issues/239)). It is a keyword on `start!` / `startup`
/ `recover_zombie_tasks!`, `nothing` by default. The sweep then adjudicates only records whose
`started_at` is older than `now - zombie_min_age`; a NULL `started_at` is always eligible. The
opposite bound ("only recent claims") would strand every old record `RUNNING` forever, and retention
never retires those, since it needs a `completed_at`.

The filter runs **in Julia over the projected `started_at`**, not in SQL, so a row it excludes is
still seen and counted. Do not "optimize" it into the query without keeping that count.

**With a bound, the retention tick re-runs the sweep; without one, it never does**
([#266](https://github.com/PingoLee/Nitro.jl/issues/266)). `start!` passes `zombie_min_age` to
`start_cleanup_scheduler` when `recover_zombies` is on, and every tick then runs the bounded
sweep **before** retention, each in its own `try`, so a throw costs one sweep one tick. That is
what picks up the claims the boot sweep counted `too_recent`, within `zombie_min_age +
cleanup_interval_hours`. It needs `cleanup_enabled`, because there is no separate interval or
second janitor.

Do not make the tick's sweep unconditional. Liveness is process-local, so an unbounded sweep on a
timer marks another process's live runs `FAILED` on every tick, and a single process gains nothing
from it, since its boot sweep already took everything. It is safe in the running runtime because
`_claim_run!` publishes a run's handle before its RUNNING claim, so this runtime's own runs are
always `spared_live`.

**The boot sweep's completion line is unconditional**
([#238](https://github.com/PingoLee/Nitro.jl/issues/238)). `"Nitro.Workers: scanning for zombie
tasks"` goes out before the first read, and `"… zombie recovery complete"` goes out after, with
`recovered = 0` included. On a read failure, an `@error` carrying the same counts replaces it. The
sweep runs after the banner and before the first request, which is the window where silence cost an
incident, so never make that line conditional. Counts only, never a `result` or `error` payload.

The **periodic** re-sweep (#266) is the one exception, and it follows the retention tick's rule
instead: `@info` only when `recovered > 0`, `@debug` otherwise, and `@error` on failure. An
unconditional pair on a caller-supplied interval is noise. `_recover_zombie_tasks!`'s `periodic`
flag changes only the logging: the log levels, plus a write failure being logged once and then
absorbed rather than rethrown. The tick carries on either way, so a rethrow would only log it
twice. Keep the flag out of every adjudication, so the two sweeps cannot drift apart in what they
decide.

## 6. Developer Rules

> **Strict core isolation**: Never import `PormG` or run DB queries in `src/Workers`. Database logic belongs in `ext/NitroPormGExt.jl`.

- **`lock_tasks` is process-local, so never build a read-modify-write on it.** For a
  database-backed store it is a `ReentrantLock` stripe of the store's `TaskLocks`: two processes
  sharing one database each take their own and neither sees the other
  ([#88](https://github.com/PingoLee/Nitro.jl/issues/88)). A write that must not lose a concurrent
  update belongs in the store as a single atomic *intent* operation — `add_watcher!` (a
  compare-and-set on the stored document) and `try_transition!` (a conditional status change) are
  the pattern. Composing `get_task_info` + mutate + `set_task!` under the lock is exactly the bug.
- **`lock_tasks` orders one task id, never the store**
  ([#711](https://github.com/PingoLee/Nitro.jl/issues/711)). A store holds a `TaskLocks` and
  returns it from `task_locks`; Nitro implements `lock_tasks(callback, store, task_id)` once, and
  takes the id's stripe. What it orders is in-process and per id: one writer of a record's
  `run_id`, a run's handle registered against the record it claimed, no zombie verdict between a
  claim and its handle. A store-wide lock held across database statements capped a process at
  ≈ 1 / (3 × round trip) cycles a second (#548), so a section is about **one** key: never a
  second key inside it, never `queue_lock` inside one, and never widen a section back to a batch
  (the zombie sweep and the shutdown abandon take one key's stripe per item). The first is
  enforced: `lock_tasks` on another key inside a section throws `ConcurrencyViolationError`
  before taking anything, even when the two keys share a stripe, so a nesting refactor fails its
  first test rather than deadlocking by hash in production
  ([#717](https://github.com/PingoLee/Nitro.jl/issues/717)). The marker is `task_local_storage`,
  not a `ScopedValue` — a spawned child does not hold its parent's lock. The one count
  across keys, an external queue's submit-time bounds, takes `TaskLocks.admission` inside the
  key's stripe, around the count and the write it admits (`_mint_run!`), only when a bound is set.
- **`set_task!` writes state; `replace_task!` writes the whole record.** `set_task!` must never
  write `watchers`, **`run_id`**, or the claim fields (`external`, `claimed_by`,
  `lease_expires_at`, `attempt`, #514) — none is volatile state, and carrying them on every
  transition is how grants got clobbered. `replace_task!` has exactly one caller: re-running a
  finished key, which by design resets the watcher list and the claim fields, and publishes the new
  **submission's** identity.
  - **A new run of the SAME submission is published by the claim operations**, never by
    `replace_task!` (#514): `claim_next!`, `release_claim!` and `requeue_expired!` each mint a
    fresh `run_id` in the same fenced statement as the write it identifies, and keep `created_at` and the watchers. `claim_next!` raises the attempt count, `release_claim!` gives that one back, and
    `requeue_expired!` keeps it. `run_id` is still minted only by the `TaskInfo`
    constructor; a store that keeps objects (`InMemoryWorkerStore`) installs a **new** object
    (`_successor_run`) rather than assigning `run_id` on the claimed one, which would hand the new
    identity to whoever holds the old object.
  - **A write that finds its row gone splits the two** ([#379](https://github.com/PingoLee/Nitro.jl/issues/379)).
    `replace_task!` must still leave the record written: a row deleted between its read and its
    write is created, and a create that loses to a concurrent insert updates that row instead. A
    0-row UPDATE there used to be ignored, so the re-run had no record and silently never ran.
    `set_task!` must do the opposite and leave a vanished row gone, because a state save that
    recreated it would undo a `release_task!` or a retention prune.
- **A guarded delete is a fence only because PormG ≥ 0.7 writes its filters on the target row**
  ([#379](https://github.com/PingoLee/Nitro.jl/issues/379),
  [#398](https://github.com/PingoLee/Nitro.jl/issues/398)). After a lock wait, PostgreSQL's READ
  COMMITTED re-checks a statement's own `WHERE` against the row a concurrent UPDATE left, and only
  that clause. PormG 0.6's `delete()` wrapped its filters in `WHERE "id" IN (SELECT "id" … WHERE
  <filters>)`, evaluated once on the old snapshot, so a `run_id`/`status` guard there was ignored
  exactly when it mattered: a key re-run in that window lost its fresh `PENDING` row. The ext
  worked around it with a hand-written DELETE until
  [PormG#765](https://github.com/PingoLee/PormG.jl/issues/765) put the filters on the row, and now
  `try_delete_task!` and `cleanup_tasks!` go through `.filter(...).delete()` again. **The
  `[compat]` bound is what holds the fence** — an older PormG re-opens #379. SQLite serializes
  writers and no mock can stage the race, so the suite pins the *shape* instead: the worker tests
  render both deletes on both dialects and fail on a `WHERE "id" IN (SELECT …)`. A sweep that reads before
  it deletes re-applies its read's *eligibility* in the delete (`cleanup_tasks!`: the ids it read,
  plus the same cutoff and terminal statuses), which spares a re-run whether or not it has
  finished — not the `run_id` it read, which needs an OR-leg per row.
- **A terminal write is addressed to a RUN, not to a task id.** A task id outlives the run writing
  under it: re-running a finished key builds a fresh record while the previous run may still be in
  flight, and a status-only precondition cannot tell the two apart
  ([#108](https://github.com/PingoLee/Nitro.jl/issues/108)). `try_transition!` therefore takes a
  **required** `run_id` — `nothing` is the named opt-out, never a default — and so does the runtime
  handle teardown: only the run that owns the runtime's `active_tasks[id]` may deregister it,
  because `recover_zombie_tasks!` reads liveness from exactly that entry. One `TaskInfo` object is
  one run; a re-run is a new object, never a mutated one — and so is a claim, a hand-back or a
  lease requeue of an external submission (#514).
  - **`cancel_task` retries across a claim, and only across a claim.** A consumer claiming,
    releasing or requeueing an external submission between the cancel's read and its CAS mints a
    new run of the same submission, and the cancel must still land on it. The retry is gated on
    `_same_submission` — both records `external`, same `created_at` — and restarts from
    `_visible_record`, so it re-authorizes. Never widen the gate to non-external records: there a
    changed `run_id` is a re-submit, and `created_at` has millisecond resolution.
  - **A write that fences on a run it just re-read is not fenced.** `_abandon_queued_item!` (#182)
    writes a terminal state for a task that never started, and re-reading the record to get a
    `run_id` would agree with whatever currently owns the key — precisely the successor the fence
    exists to spare. So `QueueItem` carries the `run_id` `_register_or_watch!` minted for it. The
    rule generalises: a fence value must come from *before* the window it guards, never from
    inside it.
- **`shutdown!` drains, within a bound, and releases only what settled**
  ([#176](https://github.com/PingoLee/Nitro.jl/issues/176)). It sets every in-flight run's
  cancellation token **first**, waits up to `drain_timeout` seconds, then deletes the handles of
  runs that finished — **fenced on `run_id`**, because that window is seconds wide and a re-run can
  publish a successor inside it; an id-keyed delete there is the #108/#167 defect through a wider
  door. A run that outlives the wait **keeps its handle**, which is what stops
  `recover_zombie_tasks!` declaring a live run dead; `_finish_task!` reclaims it when the callback
  returns. The sweep touches `active_tasks` only — `active_task_infos` stays populated, or a run
  outliving a teardown would be uncancellable.
  - **A teardown stops the queues FETCHING before it drains the runs**
    ([#182](https://github.com/PingoLee/Nitro.jl/issues/182)). Closing a channel only stops
    submissions; the processor kept working through the buffer, so a teardown started runs that
    were never in the snapshot — no token, no wait, `RUNNING` rows nothing awaited. `shutdown!` now
    sets `queue.draining`, closes, **collects the buffer**, and records every collected item
    `CANCELLED` / `"Cancelled by worker shutdown"`. Three rules hold it together:
    - **`draining` lives on the `WorkerQueue`, never on the `WorkerRuntime`.** A runtime-level
      flag would need resetting for the documented shutdown-then-reuse case, and the reset races a
      concurrent submit. `shutdown!` empties the registry, so a reused runtime mints queues that
      are not draining *by construction*.
    - **Set `draining` → close → collect, in that order.** `put!` on a closed channel throws, so
      collecting after the close is airtight; collecting first leaves a window for a submit.
    - **The abandon write happens OUTSIDE `queue_lock`.** It is a store write, and the processor
      takes a key's stripe (`_finish_task!`) and then `queue_lock` (its `finally`) — holding
      `queue_lock` across a store write is that pair inverted. Each item under its own key's
      `lock_tasks` stripe, never one lock for the batch (#711).

    It is **unconditional, including at `drain_timeout = 0`**: that keyword means *do not wait*,
    and abandoning a backlog costs no wait. It is the one respect in which `0` is no longer
    byte-for-byte pre-#176. The return value is unaffected — it still means *did every in-flight
    run settle*, and abandoned items are terminal before it returns.
  - **In `_run_settled`, the info clause is what terminates every production wait; `istaskdone` is
    a backstop.** A real run clears both caches through `_deregister_run!` *before* its task
    completes, so for anything `register_run!` published, clause 2 always fires first — on the
    async path as much as the queued one. On the queued path it is also *necessary*, since
    the registered handle is the shared queue processor and `istaskdone` on that is false until the
    whole backlog has drained; narrowing the predicate to `istaskdone` alone stalls every
    queue teardown for the full window. `istaskdone` decides only for a handle whose info
    nothing will ever remove — the test-only `register_active_task!` + `register_active_task_info!`
    pair, where clause 2 is permanently false — and it is what gates the delete in
    `_release_settled_handles!`.
  - **`reset_runtime!` defaults to `drain_timeout = 0`**, unlike every other teardown entry point.
    A reset erases the live cache and the volatile records, so waiting for an outcome it is about
    to delete buys nothing — and it keeps `resetstate()` and every test `finally` off the drain
    path.
  - **The drain's budget is not the call's.** `stop_cleanup_scheduler!` waits without a deadline
    and runs first. Say so rather than implying `drain_timeout` bounds teardown. A queue's
    buffered backlog is **not** part of the wait: since #182 teardown sets `draining`, closes the
    channel and collects what was buffered, and `_abandon_queued_item!` settles each item
    `CANCELLED` (cause `:shutdown`, fenced on the item's `run_id`) without starting it. Only runs
    already executing are drained. Keep that order — `draining` before `close` before collect —
    or an item a processor already took slips into `_execute_queued_task`.
  - **Hold no lock across the wait.** `active_lock` deadlocks against `_deregister_run!`, which is
    how a run settles; `queue_lock` is re-acquired by the processor's own `finally`. The predicate
    runs in a `Timer` callback, so it must stay cheap, total, and store-free.
- Add abstract stubs in `src/Workers/registry.jl` — **for data and policy only.** Anything that
  runs, schedules, or holds a `Task` belongs on `WorkerRuntime`, where there is one implementation
  and no way for a backend to get it wrong.
- Implement in `InMemoryWorkerStore` **and** `PormGWorkerStore` — a hook implemented in only one of
  them is a store that silently behaves differently, which for the authorizer pair means a silently
  different security posture. Assert cross-backend parity in a shared test body rather than by
  inspection: #166's cancellation regression came from two backends whose live-object handling
  looked equivalent and was not.
- **Nothing may inject an exception into a worker task.** `schedule(t, exc; error=true)` does
  not check whether `t` is running, and injecting into a task executing on another thread aborts
  the process in `jl_finish_task` — which is what blocked worker bodies from moving to
  `Threads.@spawn` ([#127](https://github.com/PingoLee/Nitro.jl/issues/127),
  [#30](https://github.com/PingoLee/Nitro.jl/issues/30)). Cancellation is a **token** the callback
  polls (`cancel_requested`). Four things set it — `cancel_task` (`:user`), an expired
  `TaskOptions(timeout=…)` (`:timeout`), `_register_or_watch!` displacing a still-executing
  predecessor on a re-run (`:superseded`), and a teardown drain (`:shutdown`, the `shutdown!`
  bullet above, #176) — and since
  [#183](https://github.com/PingoLee/Nitro.jl/issues/183) the token **carries which**. Never
  reintroduce the injection, and do not add a public setter for the token: `cancel_task` is the
  authorized path, and a second route into it would bypass both the authorization check and the
  status CAS — those four are not that route, because none of them takes a caller-supplied
  identity. The token is process-local and never reset — a re-run gets a fresh `TaskInfo`.
  - **The reason IS the token — `@atomic cancel_reason::Symbol`, `:none` for "not cancelled".**
    Not a second field beside a `Bool`, because two atomics need every setter to write
    reason-before-flag or a reader sees a set token with no cause, and a convention across four
    sites plus every future one is not a shape a test can hold. `cancel_requested(t)` is exactly
    `cancel_reason(t) !== :none`.
  - **`_request_cancel!` is the only writer, it is private, and the FIRST cause wins.** It is a
    CAS off `:none`, not an assignment: a drain fires on every in-flight run at once, so
    last-write-wins would make a shutdown the likeliest final writer and would overwrite a
    person's cancel. Keep it unexported — a public setter for the reason would be exactly the
    second route into the token the bullet above forbids.
  - **`_cancel_task!` renders the stored message from the reason and takes no `message`.** That
    parameter is what let `api.jl` and `queue.jl` record different text for one event; deleting it
    is why they cannot diverge again. Add a new cause to `CANCEL_REASONS` and `_cancel_message`
    together, never a new string at a call site.
- **A drain writes no terminal state of its own, but it still decides one.** `cancel_task` claims
  `CANCELLED` before setting the token and an expired deadline throws; a drain claims nothing,
  because a terminal write there would race the run's own — the #88/#108 failure mode. What the run
  then records is its own doing: `COMPLETED` with whatever it returns, `FAILED` if it throws with
  no retry left, **or `CANCELLED` if the token lands while it is parked in the retry backoff**,
  which polls the same token. Reaching a terminal state there is right — better than a job
  restarting mid-teardown — and since #183 the record says so: the drain sets `:shutdown`, so that
  run stores `"Cancelled by worker shutdown"` on **both** submit paths. Do not "fix" the race by
  pre-claiming a status from the drain; the provenance rides on the token, which is what #183 did.
  - Before #183 this stored `"Cancelled by user"` on the async path and `"Cancelled"` on the
    sequential one — and the string naming a user was reachable *only* from a shutdown, since
    every other cause either claims the record first or loses the `run_id` fence, leaving the
    run's own write to lose its CAS. Worth remembering when reading pre-#183 records: there, a
    `CANCELLED` task whose error says "by user" was almost certainly a deploy.
- **A timeout bounds the wait, not the work, and is never retried.** Nothing stops the attempt
  that timed out, so retrying it runs a second copy of the callback beside the first against one
  `task_info`. `TaskTimeoutError` is terminal on the first attempt.
- **Never serialize running `Task` objects** to the database.
- **A consumer process (`consume!`, `src/Workers/consumer.jl`, #514) gives work back; it does not
  cancel it.** A run that ends on `:shutdown` (the consumer's drain) after its job was told of it, or on `:lease_lost` (its lease was
  taken back, and another run of it will happen), is still wanted, so it goes back to its queue through `release_claim!`,
  and its return value is discarded. A job that returned without having been told of the stop ran to its end, and is
  recorded `COMPLETED`. Only a cause someone asked
  for (`:user`, `:timeout`) or a failure is terminal. The rules that hold it together:
  - **One attempt loop, three callers.** The queued executor, the async one and the consumer all
    run `_run_attempts!` (`src/Workers/queue.jl`); the consumer only redirects `on_complete` and
    `on_cancel` to a hand-back. Do not grow a third copy of the loop for a consumer-only case.
  - **Claim operations are never called under `lock_tasks`**, the hand-back included: a SQLite
    claim transaction takes the database write lock.
  - **No unleased zombie sweep, ever.** Every in-process run of a web process looks like a zombie
    from a consumer (RUNNING, no lease, no handle here), so `consume!` has no `recover_zombies`
    keyword and never calls `recover_zombie_tasks!`. Expired leases are `requeue_expired!`'s.
  - **The heartbeat reads WHY a renew missed** (`_lost_claim_reason`): the cancel's own reason for
    a `CANCELLED` record, `:lease_lost` for another run of the same submission (same
    `created_at`), `:superseded` otherwise. `:lease_lost` is never used for a person's cancel.
  - **A queue's options live on `External(…; options)`**, never on the submit: a claimed row
    carries no `TaskOptions`.
  - **A consumer stops claiming a queue on `ClaimPoisonedError`, and never retries it**: the store
    fails one undecodable row per call, so a retry loop would fail the backlog one row at a time.
