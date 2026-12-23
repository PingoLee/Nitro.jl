# What a runtime's finished runs added up to (#10): counts and two time histograms per queue, for
# `queue_metrics`, and one optional log line per finished run.
#
# A run is recorded by the process that wrote its final status, after that write, and outside the
# key's `lock_tasks` stripe: the logger is application code, and it can block.

"""
    RUN_TIME_BUCKETS

The upper bounds, in seconds, of the buckets of a [`DurationHistogram`](@ref): from 10 ms to 1 h.
"""
const RUN_TIME_BUCKETS = (0.01, 0.05, 0.1, 0.5, 1.0, 5.0, 10.0, 30.0, 60.0, 300.0, 900.0, 3600.0)

# The two rows of `queue_metrics` that are not queues. A real queue with one of these names is
# reported under `_OTHER_QUEUES`, so neither row ever mixes with it.
const _SUBMIT_TASK_RUNS = "(submit_task)"
const _OTHER_QUEUES = "(other)"

# How many undeclared queue names get a row of their own. The rest are counted together, so names
# built from input (`allow_undeclared_queues`) cannot grow the table without bound.
const _MAX_UNDECLARED_ROWS = 200

"""
    DurationHistogram

How long something took, over the finished runs of one queue. Times are in seconds.

- `count::Int`: how many times were recorded.
- `sum::Float64`: their total.
- `buckets::Vector{Int}`: one entry per bound of [`RUN_TIME_BUCKETS`](@ref), each the number of times
  **at or under** that bound. They are cumulative, as Prometheus wants them, so a time over the last
  bound is only in `count`.
"""
struct DurationHistogram
    count::Int
    sum::Float64
    buckets::Vector{Int}
end

"""
    QueueMetrics

One row of [`queue_metrics`](@ref).

- `queue::String`: the queue, or one of two rows that are not queues: `"$(_SUBMIT_TASK_RUNS)"`, the
  runs of [`submit_task`](@ref), and `"$(_OTHER_QUEUES)"`, the runs whose queue has no row of its own.
- `completed::Int`, `failed::Int`, `cancelled::Int`: finished runs, by their final status.
- `wait::DurationHistogram`: from the submit to the start, for the runs that started. For a run of an
  [`External`](@ref) queue that was requeued or handed back, it goes from the first submit to the last
  start, so it includes the earlier attempts and the time their leases took to expire.
- `run::DurationHistogram`: from the start to the end, retries and the waits between them included.
"""
struct QueueMetrics
    queue::String
    completed::Int
    failed::Int
    cancelled::Int
    wait::DurationHistogram
    run::DurationHistogram
end

# -- What the runtime keeps ---------------------------------------------------

mutable struct _Durations
    count::Int
    sum::Float64
    buckets::Vector{Int}     # not cumulative; a time over the last bound is in none
end
_Durations() = _Durations(0, 0.0, zeros(Int, length(RUN_TIME_BUCKETS)))

mutable struct _QueueTally
    completed::Int
    failed::Int
    cancelled::Int
    wait::_Durations
    run::_Durations
end
_QueueTally() = _QueueTally(0, 0, 0, _Durations(), _Durations())

# `lock` is a leaf, and only arithmetic runs under it: no store call, no application code, no log.
mutable struct _RunMetrics
    const lock::ReentrantLock
    const rows::Dict{String, _QueueTally}
    undeclared::Int
    @atomic log_runs::Bool
end
function _RunMetrics(declared, log_runs::Bool)
    m = _RunMetrics(ReentrantLock(), Dict{String, _QueueTally}(), 0, log_runs)
    _reset_metrics!(m, declared)
    return m
end

function _reset_metrics!(m::_RunMetrics, declared)
    @lock m.lock begin
        empty!(m.rows)
        m.undeclared = 0
        m.rows[_SUBMIT_TASK_RUNS] = _QueueTally()
    end
    _seed_metrics!(m, declared)
    return nothing
end

# A declared queue has a row from its declaration on, at zero, and does not use up the bound.
function _seed_metrics!(m::_RunMetrics, names)
    @lock m.lock begin
        for name in names
            _reserved_row(name) || get!(_QueueTally, m.rows, name)
        end
    end
    return nothing
end

_reserved_row(name::String) = name == _SUBMIT_TASK_RUNS || name == _OTHER_QUEUES

# The row a run of `queue` is counted in. Under `m.lock`.
function _row!(m::_RunMetrics, queue::Union{Nothing, String})
    queue === nothing && return m.rows[_SUBMIT_TASK_RUNS]
    if !_reserved_row(queue)
        row = Base.get(m.rows, queue, nothing)
        row === nothing || return row
        if m.undeclared < _MAX_UNDECLARED_ROWS
            m.undeclared += 1
            return m.rows[queue] = _QueueTally()
        end
    end
    return get!(_QueueTally, m.rows, _OTHER_QUEUES)
end

function _add!(d::_Durations, seconds::Float64)
    d.count += 1
    d.sum += seconds
    i = findfirst(>=(seconds), RUN_TIME_BUCKETS)
    i === nothing || (d.buckets[i] += 1)
    return nothing
end

# -- Recording ----------------------------------------------------------------

# One finished run, as it is counted and logged. No task id, owner, argument, result or error text:
# this is what a log line shows, and none of those may reach one.
struct _FinishedRun
    queue::Union{Nothing, String}        # `nothing` for `submit_task`
    job_name::Union{Nothing, String}
    run_id::Union{Nothing, UUID}
    status::TaskStatus
    wait::Union{Nothing, Float64}        # `nothing`: it never started
    run::Union{Nothing, Float64}         # `nothing`: it never started, or it ran in another process
    cancel_reason::Symbol                # `:none` unless it was cancelled
    exception_type::Symbol               # `:none` unless a callback or a store threw
end

# From the two clocks a record carries. They can be two machines' clocks, so the difference can be
# negative; a run never waited less than nothing.
_wait_seconds(created_at::DateTime, started_at::Union{Nothing, DateTime}) =
    started_at === nothing ? nothing : max(0.0, Dates.value(started_at - created_at) / 1000)

# From this process's monotonic clock, which `_run_attempts!` read when the run started.
function _run_seconds(info::TaskInfo)
    t0 = @atomic info.run_clock
    return t0 == 0 ? nothing : (time_ns() - t0) / 1e9
end

_finished(info::TaskInfo, status::TaskStatus, run::Union{Nothing, Float64},
          cancel_reason::Symbol = :none, exception_type::Symbol = :none) =
    _FinishedRun(info.queue_name, info.job_name, info.run_id, status,
                 _wait_seconds(info.created_at, info.started_at), run, cancel_reason, exception_type)

# Count a run whose final status this process just wrote, and log it when `log_runs` is on. Never
# throws, not even an interrupt: the outcome is already stored, and an exception here would read as the
# callback or its completing write failing, and the run would be recorded again.
function _record_run!(runtime, run::_FinishedRun)
    m = runtime.metrics
    try
        @lock m.lock begin
            row = _row!(m, run.queue)
            if run.status == COMPLETED
                row.completed += 1
            elseif run.status == FAILED
                row.failed += 1
            else
                row.cancelled += 1
            end
            run.wait === nothing || _add!(row.wait, run.wait)
            run.run === nothing || _add!(row.run, run.run)
        end
        (@atomic m.log_runs) && _log_run(run)
    catch
        # Nothing to do with it: logging is what may have thrown.
    end
    return nothing
end

_none_as_nothing(s::Symbol) = s === :none ? nothing : s
_rounded(x::Union{Nothing, Float64}) = x === nothing ? nothing : round(x; digits = 3)

function _log_run(run::_FinishedRun)
    @info "Nitro.Workers: run finished" queue = something(run.queue, _SUBMIT_TASK_RUNS) job = run.job_name status = string(run.status) wait_s = _rounded(run.wait) run_s = _rounded(run.run) cancel_reason = _none_as_nothing(run.cancel_reason) exception_type = _none_as_nothing(run.exception_type) run_id = run.run_id
    return nothing
end

# -- Reading ------------------------------------------------------------------

_snapshot(d::_Durations) = DurationHistogram(d.count, d.sum, cumsum(d.buckets))
_snapshot(name::String, t::_QueueTally) =
    QueueMetrics(name, t.completed, t.failed, t.cancelled, _snapshot(t.wait), _snapshot(t.run))
