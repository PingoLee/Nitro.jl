module Workers

using Dates
using UUIDs: UUID, uuid4
using Base: @kwdef
import Base.Threads: ReentrantLock, lock

using ..Core: App, LifecycleMiddleware
# Extended, not owned: the request token's methods live on the same functions (#466).
import ..Core: cancel_requested, cancel_reason
# The request's cancellation state, what `cancel_token(req)` returns: a run's `parent` (#662).
using ..Core: CancelToken, _request_reason
using ..Core.AppContext: set_extension!, get_extension, delete_extension!, _needs_wake_guard, _WAKE_GUARD_FORCED
using ..Core: AuthorizationError, WorkerUnavailableError, WorkerCapacityError,
    ClaimPoisonedError
using ..Core.Errors: implements_contract_method, store_contract_error
# The per-attempt catch in the two executors treats these as terminal (#367); see the site
# table in `is_unrecoverable`'s docstring.
using ..Core.Errors: is_unrecoverable
# Every log record in this module that carries an exception carries `loggable(e)`, never `e`
# (#651). A store rethrows its own database error, and on PostgreSQL that object's `.cause` holds
# the server's DETAIL, which can quote a task row; a sink that `show`s the record would print it.
using ..Core.Errors: loggable, @error
# A callback woken by the process's exit is not a failed run (#807); see `_run_attempts!`.
using ..Core.Errors: process_exiting
# A consumer's log that goes to a file (#1199, consumer.jl).
using ..Core.Errors: flush_logs, _logs_to_file
using ..Core.Types: _trimmed
using ..Core.Middleware.JanitorMiddleware: _janitor
# Named jobs (#514): arguments are written through the store's JSON path and bound back with the
# binder `Json{T}` uses, minus the request field cap: they are stored data, not a request body.
using ..Core.Util.BodyParsers: _json_for_storage, interns_client_strings, MAX_JSON_DEPTH
using ..Core.Extractors: stored_json_bind
# The admin routes (#1100) are ordinary routes, built with the public routing and response API.
using ..Core.SettingsLoader: SettingsLoader, WorkerSettings      # the `[workers]` block (#162)
using ..Core.Constants: NotGiven, NOT_GIVEN, DEFAULT_CLEANUP_INTERVAL_HOURS, DEFAULT_CLEANUP_RETAIN_DAYS
using ..Core: path, RouteDefinition, Request, Res, ApiError
# The live status of one task (#11): `events.jl`.
using ..Core: Messages
using ..Core.Res: SSEEvent
import JSON
using SHA: sha256

const DEFAULT_EXTENSION_KEY = :workers

include("Workers/types.jl")
include("Workers/metrics.jl")
include("Workers/registry.jl")
include("Workers/runtime.jl")
include("Workers/jobs.jl")
include("Workers/execution.jl")
include("Workers/queue.jl")
include("Workers/api.jl")
include("Workers/consumer.jl")
include("Workers/admin.jl")
include("Workers/events.jl")

export TaskStatus, PENDING, RUNNING, COMPLETED, FAILED, CANCELLED,
    TaskInfo, TaskOptions, CleanupScheduler,
    AbstractWorkerStore, InMemoryWorkerStore, missing_store_methods, missing_claim_methods,
    # The live half: the runtime and its lifecycle (#167)
    WorkerRuntime, default_runtime, worker_runtime, reset_runtime!, shutdown!,
    get_cleanup_scheduler,
    install!, uninstall!, worker_store, default_store,
    start!, startup, recover_zombie_tasks!,
    submit_task, submit_queued_task, get_task_status, cancel_task, release_task!,
    Job, register_job!, JobError,
    External, declare_queues!, consume!,
    update_progress!, cancel_requested, cancel_reason, CANCEL_REASONS, TaskTimeoutError,
    checkpoint!, TaskCancelledError,
    get_all_tasks, cleanup_old_tasks,
    start_cleanup_scheduler, stop_cleanup_scheduler!, get_queue_status, runtime_status, RuntimeStatus,
    queue_metrics, QueueMetrics, DurationHistogram, RUN_TIME_BUCKETS, queue_depth, QueueDepth,
    admin_routes, task_events,
    format_error, MAX_STORED_ERROR_CHARS, WORKER_DRAIN_TIMEOUT_SECONDS, ZOMBIE_SWEEP_BATCH,
    scoped_task_key, owner_of, DEFAULT_QUEUE_NAME,
    TaskAuthority, Owner, System, UNSUPPLIED,
    # The application-facing policy hooks. The rest of the store contract is NOT exported (#323).
    get_queue_authorizer, set_queue_authorizer!,
    get_error_redactor, set_error_redactor!,
    get_watch_authorizer, set_watch_authorizer!

# NOT exported, and reached qualified (`Nitro.Workers.get_task_info`) or imported by name:
#
# * The store's data-access contract -- `get_task_info`, `set_task!`, `replace_task!`,
#   `add_watcher!`, `try_transition!`, `delete_task!`, `try_delete_task!`, `cleanup_tasks!`,
#   `clear_records!`, `list_running_task_refs`, `RunningTaskRef`,
#   `list_left_pending_refs`, `PendingTaskRef`, `queue_backlog`, `QueueBacklog`,
#   `recent_tasks`, `get_task_state`, `TaskState`,
#   `task_locks`, `TaskLocks`, and the optional claim capability `claim_next!`, `renew_leases!`,
#   `release_claim!`, `requeue_expired!`, `count_external_runs`, `LeaseRenewal`, `LeasePolicy`
#   (#514) -- and the live-run internals
#   `get_active_task`, `get_active_task_info`, `register_run!`. A backend implements them and Nitro
#   calls them; an application has no business calling them. Do not export them: it makes the unsafe
#   call the shorter one (#323). `get_task_info(rt, id)` hands out a full record, `result` included,
#   with no authority check, and `add_watcher!(rt, id, uid)` grants read + cancel with none: a
#   post-hoc grant (#96) and an unchecked read (#48) that the task API must not offer.
# * The queue internals `WorkerQueue`, `QueueItem`, `get_worker_queues`, `get_queue_lock`:
#   anything that enqueues without going through `submit_queued_task` bypasses its authorizer.
# * `register_active_task!` / `register_active_task_info!` and their deregistrars. They have no
#   production callers, and writing one dict without the other is exactly the state
#   `register_run!` exists to make unbuildable (#167). Reach them qualified, from tests.

# When this process loaded Nitro, for `_cancel_left_pending!`: a record created since then is not an earlier
# process's. Set here and not in the module body, which runs only when the package is precompiled.
const _LOADED_AT = Ref(DateTime(0))
__init__() = (_LOADED_AT[] = current_time_utc(); nothing)

end
