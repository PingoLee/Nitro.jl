# Workers.admin_routes (#1100): the queue's operations as JSON routes, for the app to mount behind its
# own authorization. Sidekiq Web's model without the pages.
#
# Every answer is built from the fields named here, never by dropping keys from what the task API
# returns, so a field added to that API later does not reach a client on its own.

# A page of `GET /tasks`, and how many ids `include_ids` shows of a queue at most.
const _ADMIN_DEFAULT_LIMIT = 100
const _ADMIN_MAX_LIMIT = 500
const _ADMIN_MAX_IDS = 100

"""
    admin_routes(app; middleware, unguarded = false, include_result = false, include_ids = false,
                 names = "workers-admin", key = :workers, runtime = nothing) -> Vector{RouteDefinition}

Routes that list, inspect and cancel background tasks, as JSON
([#1100](https://github.com/PingoLee/Nitro.jl/issues/1100)).

!!! danger "Whoever passes the guard has authority over every user's tasks"
    Every route acts as [`System`](@ref Nitro.Workers.System): it sees and cancels the tasks of all users. Put the
    authorization you would put in front of a database console on it. With cookie sessions, the `POST`
    needs CSRF protection too.

Nothing is mounted by calling this. Mount the routes yourself, under the prefix you choose:

```julia
admin = Workers.admin_routes(app; middleware = [
    BearerAuth(validator), GuardMiddleware(role_required("operator"))])

urlpatterns(app, "", include_routes("/admin/workers", admin))
```

| Route | Name | Answer |
|---|---|---|
| `GET /tasks?status=&after=&limit=` | `workers-admin-tasks` | `tasks`, one page ordered by id, and `next`: the `after` of the next page, or `null` |
| `GET /tasks?recent=true&status=&limit=` | the same | `tasks`, the newest by `created_at`, newest first; `next` is `null` |
| `GET /tasks/<str:id>` | `workers-admin-task` | one task, with its `error` |
| `POST /tasks/<str:id>/cancel` | `workers-admin-task-cancel` | `id` and `status` |
| `GET /queues` | `workers-admin-queues` | [`runtime_status`](@ref): this process's queues and load |
| `GET /queues/<str:name>` | `workers-admin-queue` | one queue: whether it runs (`running`), how much is `executing` and `pending`, and `oldest_pending_at`: when the task waiting longest was submitted, or `null` |

Each route declares the JSON of its `200` (`path(…; returns = …)`), so the OpenAPI document and
`Nitro.describe` have it, `include_result` and `include_ids` included.

`recent = true` is not a page: it answers at most `limit` tasks, with no cursor. To read every task,
page by id.

# The names

`names` is the prefix of the routes' names, for `url` and the OpenAPI document. A name belongs to one
path in an app, so an app that mounts these routes twice gives each its own prefix. `names = nothing`
leaves them unnamed.

# The guard

- `middleware` runs on every route here, ahead of the handler and after any `include_routes` group's.
  Without it, or with an empty list, this throws an `ArgumentError`.
- `unguarded = true` is for an app whose guard is somewhere else, such as the `include_routes` group
  the routes go in. It is a separate keyword so that a review can search for it.
- **Nitro checks that there is a layer, not that it restricts anyone.** `[RateLimiter()]` is accepted.
  Check it with a request that must be refused, or read `Nitro.describe(app)`.

# What the answers hold

- `id` and `owner` are shown: an operator needs them. An id is `"<owner>::<key>"`, so both can
  identify a user.
- `error` is only on the route for one task. It is the stored text, after the store's error redactor.
- `include_result = true` adds `result` to the route for one task. It is left out by default because
  it is whatever the job returned.
- `include_ids = true` adds `pending_ids` and `executing_ids` to the route for one queue, at most
  $(_ADMIN_MAX_IDS) of each, and `ids_truncated` when there were more. By default it answers counts.
- A job's arguments and a task's watchers are never shown.
- `executing` is what runs in **this process**. For an [`External`](@ref) queue it is what the store records
  as running, in any consumer, like `running` in [`queue_depth`](@ref).
- `pending` is counted in the store, before `executing` is read, so a task that starts in between is
  in both counts for that answer. A record that no longer decodes is in the count and not in the ids.

Times are UTC.

**The server's log can hold task ids, and so user ids.** The access log writes a request's path, which
here has the task's id. With the PormG store, a stored row that no longer decodes is logged with its
id when it is read; it is left out of the list, and its own route is a `500` with no detail.

# Errors

| Status | When |
|---|---|
| `400` | `status` is not one of `PENDING`, `RUNNING`, `COMPLETED`, `FAILED`, `CANCELLED`; `limit` is not a number from 1 to $(_ADMIN_MAX_LIMIT) (default $(_ADMIN_DEFAULT_LIMIT)); `after` holds a NUL character, or is given with `recent = true` |
| `404` | no such task, or no such queue |
| `409` | the task to cancel already finished, or changed while it was being cancelled |
| `503` | the app has no worker runtime installed |

Each is an [`ApiError`](@ref) or an error Nitro converts, so `App(error_response = …)` renders them.

A cancel answers `200` once the task is recorded as cancelled. A callback that is running stops only
when it polls [`cancel_requested`](@ref cancel_requested(::TaskInfo)).

# Ids in a path

Percent-encode the id (`URIs.escapeuri(id)`). An id with a slash works as `%2F`, and so do one with
other characters: Nitro splits the path before it decodes it. A reverse proxy that decodes `%2F`
before it forwards the request makes such an id a `404`; nginx does that when `proxy_pass` has a path.
"""
function admin_routes(app::App; middleware::Union{Nothing, AbstractVector} = nothing, unguarded::Bool = false,
                      include_result::Bool = false, include_ids::Bool = false,
                      names::Union{Nothing, AbstractString} = "workers-admin",
                      key::Symbol = DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime} = nothing)
    guarded = middleware !== nothing && !isempty(middleware)
    guarded || unguarded || throw(ArgumentError(
        "Workers.admin_routes needs `middleware = [...]` with your authorization: these routes read and " *
        "cancel every user's tasks. If the guard is elsewhere, such as the include_routes group they " *
        "are mounted in, say so with `unguarded = true`."))
    guarded && unguarded && throw(ArgumentError(
        "Workers.admin_routes got both `middleware` and `unguarded = true`; give one of them."))

    names !== nothing && isempty(names) && throw(ArgumentError(
        "Workers.admin_routes got an empty `names`; pass a prefix, or `nothing` to leave the routes unnamed."))

    # Resolved per request, as every `(app, …)` call does: the routes are declared before the
    # runtime is installed, and a restart installs another one.
    rt() = _resolve_runtime(app; key, runtime)

    list_tasks(req::Request, status::Union{Nothing, String} = nothing, after::Union{Nothing, String} = nothing,
               limit::Int = 100, recent::Bool = false) = Res.json(_admin_task_page(rt(), status, after, limit, recent))
    show_task(req::Request, id::String) = Res.json(_admin_task(rt(), id, include_result))
    # The request is unnamed: a handler that receives it may read a body, and the OpenAPI report would say so.
    cancel(::Request, id::String) = Res.json(_admin_cancel(rt(), id))
    list_queues(req::Request) = Res.json(_admin_queues(rt()))
    show_queue(req::Request, name::String) = Res.json(_admin_queue(rt(), name, include_ids))

    # A list per route, so no two routes share one a caller could change.
    layers() = guarded ? collect(Any, middleware) : nothing
    named(suffix) = names === nothing ? nothing : string(names, "-", suffix)
    return RouteDefinition[
        path("/tasks", list_tasks; method = "GET", name = named("tasks"), middleware = layers(), returns = _AdminTaskPage),
        path("/tasks/<str:id>", show_task; method = "GET", name = named("task"), middleware = layers(),
             returns = include_result ? _AdminTaskWithResult : _AdminTask),
        path("/tasks/<str:id>/cancel", cancel; method = "POST", name = named("task-cancel"), middleware = layers(),
             returns = _AdminCancelled),
        path("/queues", list_queues; method = "GET", name = named("queues"), middleware = layers(), returns = _AdminQueues),
        path("/queues/<str:name>", show_queue; method = "GET", name = named("queue"), middleware = layers(),
             returns = include_ids ? _AdminQueueWithIds : _AdminQueue),
    ]
end

# What each route declares it answers (#1230). `lib/NitroOpenAPI/test/admin_routes.jl` compares real
# answers with them, so a field added below without its type here fails there.
const _AdminTaskRow = @NamedTuple{id::String, owner::Union{Nothing, String}, status::TaskStatus, progress::Float64,
    queue_name::Union{Nothing, String}, created_at::DateTime, started_at::Union{Nothing, DateTime}}
const _AdminTaskPage = @NamedTuple{tasks::Vector{_AdminTaskRow}, next::Union{Nothing, String}}
_with_fields(::Type{NamedTuple{N, T}}, ::Type{NamedTuple{M, U}}) where {N, T, M, U} =
    NamedTuple{(N..., M...), Tuple{fieldtypes(T)..., fieldtypes(U)...}}
const _AdminTask = _with_fields(_AdminTaskRow, @NamedTuple{completed_at::Union{Nothing, DateTime}, error::Union{Nothing, String}})
const _AdminTaskWithResult = _with_fields(_AdminTask, @NamedTuple{result::Any})
const _AdminCancelled = @NamedTuple{id::String, status::TaskStatus}
const _AdminQueues = @NamedTuple{queues::Vector{@NamedTuple{queue::String, concurrency::Int}}, external_queues::Vector{String},
    max_concurrent_runs::Union{Nothing, Int}, counted_runs::Int, active_runs::Int, abandoned_runs::Int, cleanup_scheduler_running::Bool}
const _AdminQueue = @NamedTuple{queue::String, external::Bool, running::Bool, concurrency::Union{Nothing, Int},
    executing::Int, pending::Int, oldest_pending_at::Union{Nothing, DateTime}}
const _AdminQueueWithIds = _with_fields(_AdminQueue,
    @NamedTuple{pending_ids::Vector{String}, executing_ids::Vector{String}, ids_truncated::Bool})

# Compared with the enum's own names: `Symbol(text)` would intern whatever a client sends (#306).
_admin_status(::Nothing) = nothing
function _admin_status(text::String)
    for status in instances(TaskStatus)
        string(status) == text && return status
    end
    throw(ApiError(400, "status must be one of " * join(string.(instances(TaskStatus)), ", ")))
end

# What both task routes show.
_admin_task_fields(t::Dict{Symbol, Any}) =
    (; id = t[:id], owner = t[:owner], status = t[:status], progress = t[:progress],
       queue_name = t[:queue_name], created_at = t[:created_at], started_at = t[:started_at])

function _admin_task_page(runtime::WorkerRuntime, status, after, limit::Int, recent::Bool)
    1 <= limit <= _ADMIN_MAX_LIMIT ||
        throw(ApiError(400, "limit must be from 1 to $(_ADMIN_MAX_LIMIT)"))
    after !== nothing && _no_such_id(after) && throw(ApiError(400, "after is not a task id"))
    if recent
        after === nothing || throw(ApiError(400, "recent has no pages, so it takes no after"))
        newest = recent_tasks(runtime, limit; status = _admin_status(status))
        return (; tasks = map(_admin_task_fields ∘ _listed, newest), next = nothing)
    end
    tasks = get_all_tasks(System(), _admin_status(status); runtime, after, limit)
    next = length(tasks) == limit ? last(tasks)[:id] : nothing
    return (; tasks = map(_admin_task_fields, tasks), next)
end

_admin_task_missing() = throw(ApiError(404, "no such task"))

function _admin_task(runtime::WorkerRuntime, id::String, include_result::Bool)
    t = get_task_status(id, System(); runtime)
    haskey(t, :id) || _admin_task_missing()
    shown = (; _admin_task_fields(t)..., completed_at = t[:completed_at], error = t[:error])
    return include_result ? (; shown..., result = t[:result]) : shown
end

function _admin_cancel(runtime::WorkerRuntime, id::String)
    outcome = cancel_task(id, System(); runtime)
    problem = Base.get(outcome, :error, nothing)
    problem === nothing && return (; id, status = string(CANCELLED))
    Base.get(outcome, :status, nothing) == "NOT_FOUND" && _admin_task_missing()
    # `cancel_task`'s own fixed text: it names a status, never the task or its owner.
    throw(ApiError(409, String(problem)))
end

function _admin_queues(runtime::WorkerRuntime)
    s = runtime_status(System(); runtime)
    return (; s.queues, s.external_queues, s.max_concurrent_runs, s.counted_runs, s.active_runs,
              s.abandoned_runs, s.cleanup_scheduler_running)
end

function _admin_queue(runtime::WorkerRuntime, name::String, include_ids::Bool)
    _external_placement(runtime, name) === nothing || return _admin_external_queue(runtime, name, include_ids)
    queue = _queue_object(runtime, name)
    concurrency = if queue === nothing
        # A declared queue has no queue object until its first submission. It exists, and another
        # process may have left work in the store for it.
        declared = runtime_status(System(); runtime).queues
        i = findfirst(entry -> entry.queue == name, declared)
        i === nothing && throw(ApiError(404, "no such queue"))
        declared[i].concurrency
    else
        queue.concurrency
    end
    # What waits first and what executes second, as in `get_queue_status`.
    depth = _queue_depth(runtime, name)
    waiting = include_ids ? _admin_ids(runtime, name, PENDING) : _ADMIN_NO_IDS
    doing = queue === nothing ? (ids = String[], running = false) : _executing_now(runtime, queue)
    counts = (; queue = name, external = false, doing.running, concurrency, executing = length(doing.ids),
                depth.pending, depth.oldest_pending_at)
    include_ids || return counts
    executing = (ids = first(doing.ids, _ADMIN_MAX_IDS), truncated = length(doing.ids) > _ADMIN_MAX_IDS)
    return _admin_with_ids(counts, (; ids = filter(!in(doing.ids), waiting.ids), waiting.truncated), executing)
end

# An external queue is run by other processes, so the store is all there is to read.
function _admin_external_queue(runtime::WorkerRuntime, name::String, include_ids::Bool)
    depth = _queue_depth(runtime, name)
    counts = (; queue = name, external = true, running = depth.running > 0, concurrency = nothing,
                executing = depth.running, depth.pending, depth.oldest_pending_at)
    include_ids || return counts
    waiting = _admin_ids(runtime, name, PENDING; external = true)
    return _admin_with_ids(counts, waiting, _admin_ids(runtime, name, RUNNING; external = true))
end

const _ADMIN_NO_IDS = (ids = String[], truncated = false)

# One page of ids, asked one longer than it shows: that is how it knows there were more.
function _admin_ids(runtime::WorkerRuntime, name::String, status::TaskStatus; external::Bool = false)
    page = get_all_tasks(runtime.store, System(); status, queue_name = name, limit = _ADMIN_MAX_IDS + 1)
    truncated = length(page) > _ADMIN_MAX_IDS
    ids = String[t.id for t in page if !external || t.external]
    return (; ids = first(ids, _ADMIN_MAX_IDS), truncated)
end

_admin_with_ids(counts, pending, executing) =
    (; counts..., pending_ids = pending.ids, executing_ids = executing.ids,
       ids_truncated = pending.truncated || executing.truncated)
