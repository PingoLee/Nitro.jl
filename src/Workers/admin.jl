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
                 key = :workers, runtime = nothing) -> Vector{RouteDefinition}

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

| Route | Answer |
|---|---|
| `GET /tasks?status=&after=&limit=` | `tasks`, one page ordered by id, and `next`: the `after` of the next page, or `null` |
| `GET /tasks/<str:id>` | one task, with its `error` |
| `POST /tasks/<str:id>/cancel` | `id` and `status` |
| `GET /queues` | [`runtime_status`](@ref): this process's queues and load |
| `GET /queues/<str:name>` | one queue: whether it runs, and how much is executing and pending |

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

Times are UTC.

**The server's log can hold task ids, and so user ids.** The access log writes a request's path, which
here has the task's id. With the PormG store, a stored row that no longer decodes is logged with its
id when it is read; it is left out of the list, and its own route is a `500` with no detail.

# Errors

| Status | When |
|---|---|
| `400` | `status` is not one of `PENDING`, `RUNNING`, `COMPLETED`, `FAILED`, `CANCELLED`; `limit` is not a number from 1 to $(_ADMIN_MAX_LIMIT) (default $(_ADMIN_DEFAULT_LIMIT)) |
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
                      key::Symbol = DEFAULT_EXTENSION_KEY, runtime::Union{Nothing, WorkerRuntime} = nothing)
    guarded = middleware !== nothing && !isempty(middleware)
    guarded || unguarded || throw(ArgumentError(
        "Workers.admin_routes needs `middleware = [...]` with your authorization: these routes read and " *
        "cancel every user's tasks. If the guard is elsewhere, such as the include_routes group they " *
        "are mounted in, say so with `unguarded = true`."))
    guarded && unguarded && throw(ArgumentError(
        "Workers.admin_routes got both `middleware` and `unguarded = true`; give one of them."))

    # Resolved per request, as every `(app, …)` call does: the routes are declared before the
    # runtime is installed, and a restart installs another one.
    rt() = _resolve_runtime(app; key, runtime)

    list_tasks(req::Request, status::Union{Nothing, String} = nothing, after::Union{Nothing, String} = nothing,
               limit::Int = 100) = Res.json(_admin_task_page(rt(), status, after, limit))
    show_task(req::Request, id::String) = Res.json(_admin_task(rt(), id, include_result))
    cancel(req::Request, id::String) = Res.json(_admin_cancel(rt(), id))
    list_queues(req::Request) = Res.json(_admin_queues(rt()))
    show_queue(req::Request, name::String) = Res.json(_admin_queue(rt(), name, include_ids))

    # A list per route, so no two routes share one a caller could change.
    layers() = guarded ? collect(Any, middleware) : nothing
    return RouteDefinition[
        path("/tasks", list_tasks; method = "GET", middleware = layers()),
        path("/tasks/<str:id>", show_task; method = "GET", middleware = layers()),
        path("/tasks/<str:id>/cancel", cancel; method = "POST", middleware = layers()),
        path("/queues", list_queues; method = "GET", middleware = layers()),
        path("/queues/<str:name>", show_queue; method = "GET", middleware = layers()),
    ]
end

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

function _admin_task_page(runtime::WorkerRuntime, status, after, limit::Int)
    1 <= limit <= _ADMIN_MAX_LIMIT ||
        throw(ApiError(400, "limit must be from 1 to $(_ADMIN_MAX_LIMIT)"))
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
    q = get_queue_status(name, System(); runtime)
    if haskey(q, :error)
        # A declared queue has no queue object until its first submission. It exists, and another
        # process may have left work in the store for it.
        declared = runtime_status(System(); runtime).queues
        i = findfirst(entry -> entry.name == name, declared)
        i === nothing && throw(ApiError(404, "no such queue"))
        pending = String[t.id for t in get_all_tasks(runtime, System(); status = PENDING, queue_name = name)]
        return _admin_queue_answer(name, false, false, declared[i].concurrency, pending, String[], include_ids)
    end
    return _admin_queue_answer(name, Base.get(q, :external, false)::Bool, q[:running]::Bool, q[:concurrency],
                               q[:pending_tasks], q[:current_tasks], include_ids)
end

function _admin_queue_answer(name::String, external::Bool, running::Bool, concurrency::Union{Nothing, Int},
                             pending::Vector{String}, executing::Vector{String}, include_ids::Bool)
    counts = (; name, external, running, concurrency, executing = length(executing), pending = length(pending))
    include_ids || return counts
    return (; counts..., pending_ids = first(pending, _ADMIN_MAX_IDS), executing_ids = first(executing, _ADMIN_MAX_IDS),
              ids_truncated = max(length(pending), length(executing)) > _ADMIN_MAX_IDS)
end
