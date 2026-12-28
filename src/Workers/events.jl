# One task's status as a stream of Server-Sent Events, until the task ends (#11).

# How often a stream looks at its task: from memory while the run is live in this process, and from
# the store otherwise.
const _EVENTS_LIVE_SECONDS = 0.25
const _EVENTS_STORE_SECONDS = 1.0
# The longest a stream stays silent. Proxies close a silent connection, and a write is the only way to
# notice a client that left.
const _EVENTS_PING_SECONDS = 15.0
# How long queued bytes may wait unread before the stream gives up on its reader. A middleware that
# replaced the response leaves a stream nobody reads, and nothing else would tell it.
const _EVENTS_UNREAD_SECONDS = 2 * _EVENTS_PING_SECONDS

# What a stream knows of its task, and nothing else of it. `live`: read from memory.
struct _TaskView
    state::TaskState
    live::Bool
end

_finished_status(status::TaskStatus) = status == COMPLETED || status == FAILED || status == CANCELLED

# `_visible_record`'s rules, without the `result` (#323): the live object only when it authorizes, else
# the store, whose record authorizes only its own run. A refusal and a missing task both cost one read.
#
# A finished live object is not used: its fields are written one after another, and a re-submit can
# already have replaced its record. The store has the final state whole.
function _view_task(runtime::WorkerRuntime, authority::TaskAuthority, task_id::String)
    _no_such_id(task_id) && return nothing
    live = get_active_task_info(runtime, task_id)
    if live !== nothing && _is_authorized(authority, live) && !_finished_status(live.status)
        return _TaskView(_task_state(live), true)
    end
    stored = get_task_state(runtime.store, task_id, authority)
    stored === nothing && return nothing
    if live !== nothing && live.run_id == stored.run_id && !_finished_status(stored.status)
        # Granted in another process: allowed by the store, and the live run has the fresh progress.
        return _TaskView(TaskState((stored.run_id, stored.status, Float64(@atomic live.progress), stored.error)), false)
    end
    return _TaskView(stored, false)
end

# Names one final state of one run: what a browser sends back when it reconnects. A hash, because
# `run_id` is internal, and because any process of the app must compute the same one.
function _final_event_id(task_id::String, state)
    text = string("nitro-task-end\0", task_id, '\0', state.run_id, '\0', state.status)
    return bytes2hex(sha256(text))[1:32]
end

_json_progress(p::Float64) = isfinite(p) ? p : nothing
_task_event(state) = SSEEvent(JSON.json((; status = string(state.status), progress = _json_progress(state.progress)));
                              event = "task")
function _end_event(task_id::String, state, include_error::Bool)
    status = string(state.status)
    data = include_error ? JSON.json((; status, error = state.error)) : JSON.json((; status))
    return SSEEvent(data; event = "end", id = _final_event_id(task_id, state))
end
_gone_event() = SSEEvent("{\"status\":\"NOT_FOUND\"}"; event = "end")

_seconds_since(t0::UInt64) = (time_ns() - t0) / 1e9

# The producer. It ends when the task does, when the client leaves, when the server stops, or when the
# store fails. Only the first writes an `end`: after the others, a browser reconnects and goes on.
function _stream_task(events, runtime::WorkerRuntime, authority::TaskAuthority, task_id::String,
                      first_view::_TaskView, include_error::Bool;
                      ping_seconds::Float64 = _EVENTS_PING_SECONDS, unread_seconds::Float64 = _EVENTS_UNREAD_SECONDS)
    view::Union{Nothing, _TaskView} = first_view
    sent = nothing
    wrote_at = drained_at = time_ns()
    while true
        if view === nothing
            write(events, _gone_event())
            return nothing
        end
        state = view.state
        # The progress goes out before the end, so a run that finishes between two looks still
        # delivers its last value.
        if (state.run_id, state.status, state.progress) !== sent
            write(events, _task_event(state))
            sent = (state.run_id, state.status, state.progress)
            wrote_at = time_ns()
        elseif _seconds_since(wrote_at) >= ping_seconds
            write(events.bytes, ": ping\n\n")
            wrote_at = time_ns()
        end
        if _finished_status(state.status)
            write(events, _end_event(task_id, state, include_error))
            return nothing
        end

        Res.pause(events, view.live ? _EVENTS_LIVE_SECONDS : _EVENTS_STORE_SECONDS) || return nothing
        process_exiting() && return nothing
        if bytesavailable(events.bytes.buffer) == 0
            drained_at = time_ns()
        elseif _seconds_since(drained_at) >= unread_seconds
            return nothing
        end
        view = try
            _view_task(runtime, authority, task_id)
        catch e
            (e isa InterruptException || process_exiting()) && rethrow()
            # The type alone: a store's error can quote what it stores.
            @warn "Nitro.Workers: a task stream ended because its task could not be read" exception_type = nameof(typeof(e))
            return nothing
        end
    end
end

# -- Places -------------------------------------------------------------------

# One place of the runtime and one of the owner, taken together or not at all.
function _take_stream_place!(runtime::WorkerRuntime, authority::TaskAuthority)
    streams, own = runtime.task_streams, runtime.max_task_streams_per_owner
    lock(streams.lock)
    try
        if authority isa Owner
            mine = get(streams.by_owner, authority.user_id, 0)
            own === nothing || mine < own || throw(ApiError(429,
                "You have too many task streams open; close some and try again"; headers = ["Retry-After" => "5"]))
        end
        streams.open < runtime.max_task_streams ||
            throw(ApiError(503, "Too many task streams are open; try again later"; headers = ["Retry-After" => "5"]))
        authority isa Owner && (streams.by_owner[authority.user_id] = mine + 1)
        streams.open += 1
    finally
        unlock(streams.lock)
    end
    return nothing
end

function _free_stream_place!(runtime::WorkerRuntime, authority::TaskAuthority)
    streams = runtime.task_streams
    lock(streams.lock)
    try
        streams.open -= 1
        if authority isa Owner
            left = streams.by_owner[authority.user_id] - 1
            left == 0 ? delete!(streams.by_owner, authority.user_id) : (streams.by_owner[authority.user_id] = left)
        end
    finally
        unlock(streams.lock)
    end
    return nothing
end

# Runs `start` holding a place. What it starts gives the place back; when it throws, nothing runs.
function _start_in_place(start::F, runtime::WorkerRuntime, authority::TaskAuthority) where {F}
    _take_stream_place!(runtime, authority)
    try
        return start()
    catch
        _free_stream_place!(runtime, authority)
        rethrow()
    end
end

"""
    task_events(app, req, task_id, authority::TaskAuthority; include_error = false,
                key = :workers, runtime = nothing) -> Response
    task_events(req, task_id, authority::TaskAuthority; include_error = false,
                runtime = default_runtime()) -> Response

The response that shows one task live, as Server-Sent Events, until it ends
([#11](https://github.com/PingoLee/Nitro.jl/issues/11)). Return it from a handler of your own, so the
route, its guard and the [`Owner`](@ref) stay yours:

```julia
events(req::Request, id::String) = Workers.task_events(app, req, id, Owner(getuser(req).id))
```

What the browser receives:

- `task`, with `{"status": "RUNNING", "progress": 42.0}`: at once, and again after each change. Only the
  latest value is sent, so a fast task skips some.
- `end`, with `{"status": "COMPLETED"}`: the final status, and then the response ends. A task deleted
  while it is watched, or that `authority` may no longer see, ends with `"NOT_FOUND"`.

**The browser reconnects by itself after an `end`**, so its code should close the `EventSource` there.
One that does not is answered `204` when it comes back with the `end`'s id, which stops it, unless the
task was submitted again: then it gets the new run.

- **A task that does not exist and one `authority` may not see get the same `404`**, before the stream
  opens. The authority is checked again at every read.
- **The result is never sent.** The stored error text is sent, on `end`, only with
  `include_error = true`: it can hold internal details ([`set_error_redactor!`](@ref)).
- **Where the news comes from.** A run in this process is looked at every 250 ms, in memory. Any other
  task is read from the store once per second and per stream, without its result. A run in another
  process shows the progress that process stored: a consumer does at each heartbeat, and another web
  process only at the end.
- **A place per stream.** A runtime serves `max_task_streams` at once, 1,000 by default, and answers
  `503` past it. One [`Owner`](@ref) has at most `max_task_streams_per_owner` of them, 100 by default,
  and gets a `429` past that ([`WorkerRuntime`](@ref)). A client that left is noticed when a write
  fails: within about 30 s when its connection was closed, and only when the operating system gives up
  on the connection, which can take many minutes, when it vanished from the network. A store read that
  never returns keeps its place too, so give the database a statement timeout.
- A stream ends, with no `end` event, when the server stops or the store fails. The browser then
  reconnects.

A client leaving does not stop the task. A `HEAD` gets the headers only. Throws a
`WorkerUnavailableError` (a `503`) when the app has no runtime installed.
"""
function task_events(req::Request, task_id::AbstractString, authority::TaskAuthority;
                     include_error::Bool = false, runtime::WorkerRuntime = default_runtime())
    id = String(task_id)
    view = _view_task(runtime, authority, id)
    view === nothing && throw(ApiError(404, "Task not found"))

    # The client's text is only compared, never stored or logged.
    if _finished_status(view.state.status) &&
       Messages.header(req, "Last-Event-ID") == _final_event_id(id, view.state)
        return Res.status(204)
    end
    if req.method == "HEAD"
        head = Res.sse(req)
        close(head.body::Res.SSEStream)
        return head
    end

    return _start_in_place(runtime, authority) do
        response = Res.sse(req)
        events = response.body::Res.SSEStream
        # Detached, unlike `Res.sse(producer, req)`: the handler's scope, an open transaction in it
        # included, must not follow a task that outlives the handler (#209). `req` is not captured.
        errormonitor(_spawn_detached(() -> try
            Res._run_sse_producer(e -> _stream_task(e, runtime, authority, id, view, include_error), events)
        finally
            _free_stream_place!(runtime, authority)
        end))
        return response
    end
end

task_events(ctx::App, req::Request, task_id::AbstractString, authority::TaskAuthority;
            include_error::Bool = false, key::Symbol = DEFAULT_EXTENSION_KEY,
            runtime::Union{Nothing, WorkerRuntime} = nothing) =
    task_events(req, task_id, authority; include_error, runtime = _resolve_runtime(ctx; key, runtime))
