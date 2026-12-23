# Per-queue counts and times of finished runs (#10): `queue_metrics`, and the `log_runs` line.
@testsetup module RunMetrics

using Test, Dates, Nitro, Nitro.Workers
const _W = Nitro.Workers

export row, counts, settled, eventually, with_global_log, finished_lines

row(rt, queue) = only(q for q in queue_metrics(System(); runtime = rt) if q.queue == queue)
counts(rt, queue) = (q = row(rt, queue); (q.completed, q.failed, q.cancelled, q.wait.count, q.run.count))
eventually(f) = timedwait(f, 20.0; pollint = 0.01) === :ok
settled(rt, id) = eventually(() -> _W.get_task_info(rt.store, id).status ∉ (PENDING, RUNNING) &&
                                   _W.get_active_task_info(rt, id) === nothing)

# A run's task has no scope, so it logs to the global logger and not to a `with_logger` one.
function with_global_log(f, logger)
    old = Base.CoreLogging.global_logger(logger)
    try
        return f()
    finally
        Base.CoreLogging.global_logger(old)
    end
end
finished_lines(sink) = [r for r in copy(sink.logs) if r.message == "Nitro.Workers: run finished"]

end # module RunMetrics

@testitem "Workers -- metrics: rows, buckets and the bound on names (#10)" tags=[:core, :workers] setup=[NitroCommon, RunMetrics] begin
using Test, Dates, UUIDs, Nitro, Nitro.Workers
using Nitro.Workers: _FinishedRun, _record_run!, _wait_seconds, _MAX_UNDECLARED_ROWS
const _W = Nitro.Workers

done(q; status = COMPLETED, wait = 0.0, run = 0.0) =
    _FinishedRun(q, nothing, uuid4(), status, wait, run, :none, :none)

@testset "declared queues are there at zero, and buckets are cumulative" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["b", "a" => 2])
    @test [q.queue for q in queue_metrics(System(); runtime = rt)] == ["(submit_task)", "a", "b"]
    @test counts(rt, "a") == (0, 0, 0, 0, 0)

    for s in (0.005, 0.01, 0.02, 3600.0, 3600.5)
        _record_run!(rt, done("a"; run = s))
    end
    h = row(rt, "a").run
    @test h.count == 5
    @test h.sum ≈ 7200.535
    @test length(h.buckets) == length(RUN_TIME_BUCKETS)
    # A bound includes the time equal to it, and a time over the last bound is only in `count`.
    @test h.buckets == [2; fill(3, length(RUN_TIME_BUCKETS) - 2); 4]
    @test RUN_TIME_BUCKETS[1] == 0.01 && RUN_TIME_BUCKETS[end] == 3600.0
    @test issorted(RUN_TIME_BUCKETS)
end

@testset "a wait is never negative, and a run that never started has no times" begin
    t = DateTime(2026, 1, 1)
    @test _wait_seconds(t, t - Second(5)) == 0.0
    @test _wait_seconds(t, t + Millisecond(1500)) == 1.5
    @test _wait_seconds(t, nothing) === nothing
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["a"])
    _record_run!(rt, done("a"; status = CANCELLED, wait = nothing, run = nothing))
    @test counts(rt, "a") == (0, 0, 1, 0, 0)
end

@testset "undeclared names are bounded, and declared ones are not in the bound" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); allow_undeclared_queues = true, queues = ["declared"])
    for i in 1:(_MAX_UNDECLARED_ROWS + 30)
        _record_run!(rt, done("q$i"))
    end
    @test length(queue_metrics(System(); runtime = rt)) == _MAX_UNDECLARED_ROWS + 3
    @test row(rt, "(other)").completed == 30
    # A name that has its row keeps it, and a queue declared later still gets one.
    _record_run!(rt, done("q1"))
    @test row(rt, "q1").completed == 2
    _W._declare_queues!(rt, ["late"])
    _record_run!(rt, done("late"))
    @test row(rt, "late").completed == 1
    @test row(rt, "(other)").completed == 30
end

@testset "a queue named like a row of ours does not mix with it" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["(submit_task)", "(other)"])
    _record_run!(rt, done("(submit_task)"))
    _record_run!(rt, done("(other)"))
    _record_run!(rt, done(nothing))
    @test row(rt, "(submit_task)").completed == 1
    @test row(rt, "(other)").completed == 2
end

@testset "who may ask, and what comes back" begin
    app = App()
    @test_throws Nitro.Workers.WorkerUnavailableError queue_metrics(app, System())
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["a"])
    Workers.install!(app, rt)
    @test queue_metrics(app, System()) isa Vector{QueueMetrics}
    @test_throws MethodError queue_metrics(app, Owner("ana"))
    @test all(isconcretetype, fieldtypes(QueueMetrics))
    @test all(isconcretetype, fieldtypes(DurationHistogram))
    # A copy: what a caller does to it does not reach the counts.
    row(rt, "a").run.buckets[1] = 99
    @test row(rt, "a").run.buckets[1] == 0
    _record_run!(rt, done("a"))
    reset_runtime!(rt)
    @test counts(rt, "a") == (0, 0, 0, 0, 0)
end
end

@testitem "Workers -- metrics: every way a run ends in this process (#10)" tags=[:core, :workers] setup=[NitroCommon, RunMetrics, SharedClaimStore] begin
using Test, Dates, Nitro, Nitro.Workers
const _W = Nitro.Workers
const ana = Owner("ana")

@testset "completed, failed, retried and past its deadline" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q" => 2])
    ok = submit_queued_task("q", "ok", t -> (sleep(0.06); 1), ana; runtime = rt)
    bad = submit_queued_task("q", "bad", t -> error("no"), ana; runtime = rt)
    @test settled(rt, ok) && settled(rt, bad)
    @test eventually(() -> counts(rt, "q") == (1, 1, 0, 2, 2))
    @test row(rt, "q").run.sum >= 0.05

    # Two attempts and the wait between them are one run.
    tries = Threads.Atomic{Int}(0)
    id = submit_task("retry", t -> Threads.atomic_add!(tries, 1) == 0 ? error("once") : 2, ana;
                     runtime = rt, options = TaskOptions(retry_on_failure = true, max_retries = 1))
    @test settled(rt, id)
    @test tries[] == 2
    @test eventually(() -> counts(rt, "(submit_task)") == (1, 0, 0, 1, 1))
    @test row(rt, "(submit_task)").run.sum >= 1.9          # the 2 s backoff is in it

    slow = submit_task("slow", t -> while true; checkpoint!(t); sleep(0.01); end, ana;
                       runtime = rt, options = TaskOptions(timeout = 1))
    @test settled(rt, slow)
    @test eventually(() -> counts(rt, "(submit_task)") == (1, 1, 0, 2, 2))
    shutdown!(rt)
end

@testset "cancelled: waiting has no times, running has both, and neither counts twice" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"])
    started = Base.Event()
    running = submit_queued_task("q", "a", t -> (notify(started); while true; checkpoint!(t); sleep(0.01); end), ana; runtime = rt)
    waiting = submit_queued_task("q", "b", t -> 1, ana; runtime = rt)
    wait(started)
    @test cancel_task(waiting, ana; runtime = rt)[:status] == "Task cancelled"
    @test counts(rt, "q") == (0, 0, 1, 0, 0)
    @test cancel_task(running, ana; runtime = rt)[:status] == "Task cancelled"
    @test counts(rt, "q") == (0, 0, 2, 1, 1)
    # The callback returns and its own final write loses.
    @test eventually(() -> _W.get_active_task_info(rt, running) === nothing)
    cancel_task(running, ana; runtime = rt)
    after = submit_queued_task("q", "c", t -> 1, ana; runtime = rt)
    @test settled(rt, after)
    @test eventually(() -> counts(rt, "q") == (1, 0, 2, 2, 2))
    shutdown!(rt)
end

@testset "a teardown counts what it abandons, once" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"])
    started = Base.Event()
    submit_queued_task("q", "a", t -> (notify(started); while true; checkpoint!(t); sleep(0.01); end), ana; runtime = rt)
    foreach(i -> submit_queued_task("q", "w$i", t -> 1, ana; runtime = rt), 1:3)
    wait(started)
    @test shutdown!(rt; drain_timeout = 10)
    @test eventually(() -> counts(rt, "q") == (0, 0, 4, 1, 1))
end

@testset "a completing write that committed and then threw is one completed run" begin
    store = SharedStore()
    rt = WorkerRuntime(store; queues = ["q"])
    blinked = Ref(false)
    store.after_transition_hook[] = (id, to, won) ->
        (to == COMPLETED && won && !blinked[]) && (blinked[] = true; error("reply lost"))
    id = submit_queued_task("q", "a", t -> 1, ana; runtime = rt)
    @test settled(rt, id)
    @test blinked[]
    @test eventually(() -> counts(rt, "q") == (1, 0, 0, 1, 1))
    shutdown!(rt)
end

@testset "a run another process ended counts nothing here" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"])
    go, started = Base.Event(), Base.Event()
    id = submit_queued_task("q", "a", t -> (notify(started); wait(go); 1), ana; runtime = rt)
    wait(started)
    # What a cancel in another process writes.
    @test _W.try_transition!(rt.store, id, (RUNNING,), CANCELLED;
                             run_id = _W.get_task_info(rt.store, id).run_id, error = "elsewhere")
    notify(go)
    @test eventually(() -> _W.get_active_task_info(rt, id) === nothing)
    after = submit_queued_task("q", "b", t -> 1, ana; runtime = rt)
    @test settled(rt, after)
    @test eventually(() -> counts(rt, "q") == (1, 0, 0, 1, 1))
    shutdown!(rt)
end

@testset "a zombie the sweep fails" begin
    store = InMemoryWorkerStore()
    rt = WorkerRuntime(store; queues = ["q"])
    t = _W.TaskInfo("ana::z"; queue_name = "q")
    t.status = RUNNING
    t.started_at = t.created_at + Second(2)
    _W.replace_task!(store, t.id, t)
    @test recover_zombie_tasks!(; runtime = rt) == 1
    @test counts(rt, "q") == (0, 1, 0, 1, 0)               # it ran in a process that is gone
    @test row(rt, "q").wait.sum == 2.0
    recover_zombie_tasks!(; runtime = rt)
    @test counts(rt, "q") == (0, 1, 0, 1, 0)
end
end

@testitem "Workers -- metrics: expired leases over each kind of store (#10)" tags=[:extension, :pormg, :workers] setup=[NitroCommon, RunMetrics, SharedClaimStore] begin
using Test, Dates, Nitro, Nitro.Workers, PormG, SQLite
using Nitro.Workers: LeasePolicy, _requeue_and_record!
const _W = Nitro.Workers

function expired!(store, id, queue)
    t = _W.TaskInfo(id; queue_name = queue, external = true, job_name = "work", job_args = "{}")
    _W.replace_task!(store, id, t)
    return _W.claim_next!(store, queue, "consumer"; lease_seconds = 1)
end
function adjudicate(store)
    rt = WorkerRuntime(store)
    expired!(store, "ana::fails", "fail")
    expired!(store, "ana::again", "requeue")
    later = _W.current_time_utc() + Hour(1)
    policies = Dict("fail" => LeasePolicy(:fail), "requeue" => LeasePolicy(:requeue))
    tally = _requeue_and_record!(rt, later; policies)
    @test (tally.requeued, tally.failed) == (1, 1)
    @test _requeue_and_record!(rt, later; policies).failed == 0
    return rt
end

key = "nitro_metrics_10"
PormG.register_connection(key, joinpath(mktempdir(), "$key.sqlite"); adapter = "SQLite", env = "test", change_data = true)
try
    for store in (InMemoryWorkerStore(), pormg_nitro_worker(db_key = key))
        rt = adjudicate(store)
        # A run that goes back to its queue has not ended, so its queue has no row at all.
        @test [q.queue for q in queue_metrics(System(); runtime = rt)] == ["(submit_task)", "fail"]
        @test counts(rt, "fail") == (0, 1, 0, 1, 0)
    end
    # A store with only the public method says how many it failed, and not which.
    rt = adjudicate(SharedStore())
    @test counts(rt, "(other)") == (0, 1, 0, 0, 0)
finally
    PormG.close_pool!(key)
    delete!(PormG.config, key)
end
end

@testitem "Workers -- metrics: a consumer's runs (#10)" tags=[:core, :workers] setup=[NitroCommon, RunMetrics, SharedClaimStore] begin
using Test, Dates, Nitro, Nitro.Workers
using Nitro.Workers: _start_consumer, _drain!, _hand_back!
const _W = Nitro.Workers
const ana = Owner("ana")

@kwdef struct Work
    mode::String = "ok"
end
function work(t, w::Work)
    w.mode == "fail" && error("a stored text")
    w.mode == "loop" && while true; checkpoint!(t); sleep(0.01); end
    return 1
end
function setup!(app)
    declare_queues!(app, ["heavy" => External(on_lease_expiry = :requeue, max_attempts = 2)])
    register_job!(work, app, "work", Work)
    return app
end

store = SharedStore()
web = setup!(App())
web_rt = WorkerRuntime(store)
start!(web; runtime = web_rt, cleanup_enabled = false, recover_zombies = false)
c = _start_consumer(setup!(App()); store, queues = ["heavy" => 2], poll_interval = 0.05, drain_timeout = 5,
                    log_runs = true, require_interactive = false)
sink = Test.TestLogger()
try
    with_global_log(sink) do
        ok = submit_queued_task(web, "heavy", "ok", Job("work", Work()), ana)
        bad = submit_queued_task(web, "heavy", "bad", Job("work", Work(mode = "fail")), ana)
        @test eventually(() -> counts(c.runtime, "heavy") == (1, 1, 0, 2, 2))
        loop = submit_queued_task(web, "heavy", "loop", Job("work", Work(mode = "loop")), ana)
        @test eventually(() -> _W.get_task_info(store, loop).status == RUNNING)
        _drain!(c)
        # Handed back to its queue: the run has not ended.
        @test eventually(() -> _W.get_task_info(store, loop).status == PENDING)
    end
    @test counts(c.runtime, "heavy") == (1, 1, 0, 2, 2)
    # The web process only submitted them. Its row says so.
    @test all(q -> q.completed + q.failed + q.cancelled == 0, queue_metrics(web, System()))

    lines = finished_lines(sink)
    @test sort([l.kwargs[:status] for l in lines]) == ["COMPLETED", "FAILED"]
    @test all(l -> l.kwargs[:queue] == "heavy" && l.kwargs[:job] == "work", lines)

    # At the attempt bound a hand-back is recorded FAILED instead, and that is an end.
    loop = "ana::loop"
    run = _W.claim_next!(store, "heavy", "someone"; lease_seconds = 30)
    @test run.id == loop && run.attempt == 2
    _hand_back!(c, run, "heavy")
    @test _W.get_task_info(store, loop).status == FAILED
    @test counts(c.runtime, "heavy") == (1, 2, 0, 3, 2)
    _hand_back!(c, run, "heavy")
    @test counts(c.runtime, "heavy") == (1, 2, 0, 3, 2)
finally
    _drain!(c)
    shutdown!(web_rt)
end
end

@testitem "Workers -- log_runs: the line, its default and a logger that misbehaves (#10)" tags=[:core, :workers] setup=[NitroCommon, RunMetrics] begin
using Test, Dates, Nitro, Nitro.Workers
const _W = Nitro.Workers
const ana = Owner("ana-owner")

@testset "one line per run, with nothing of the task in it" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"], log_runs = true)
    sink = Test.TestLogger()
    with_global_log(sink) do
        a = submit_queued_task("q", "secret-key", t -> "secret-result", ana; runtime = rt)
        b = submit_task("secret-key2", t -> throw(ArgumentError("secret-text")), ana; runtime = rt)
        @test settled(rt, a) && settled(rt, b)
        started = Base.Event()
        c = submit_task("secret-key3", t -> (notify(started); while true; checkpoint!(t); sleep(0.01); end), ana; runtime = rt)
        wait(started)
        cancel_task(c, ana; runtime = rt)
        @test eventually(() -> length(finished_lines(sink)) == 3)
    end
    by = Dict(l.kwargs[:status] => l.kwargs for l in finished_lines(sink))
    @test all(l -> l.level == Base.CoreLogging.Info, finished_lines(sink))
    @test Set(keys(by["COMPLETED"])) ==
          Set([:queue, :job, :status, :wait_s, :run_s, :cancel_reason, :exception_type, :run_id])
    @test by["COMPLETED"][:queue] == "q"
    @test by["COMPLETED"][:exception_type] === nothing && by["COMPLETED"][:cancel_reason] === nothing
    @test by["COMPLETED"][:wait_s] >= 0 && by["COMPLETED"][:run_s] >= 0
    @test by["FAILED"][:queue] == "(submit_task)"
    @test by["FAILED"][:exception_type] === :ArgumentError
    @test by["CANCELLED"][:cancel_reason] === :user
    text = join((string(l.message, " ", l.kwargs) for l in finished_lines(sink)), "\n")
    @test !occursin("secret", text) && !occursin("ana-owner", text)
    shutdown!(rt)
end

@testset "off unless asked, and worker_startup changes it only when told" begin
    logs(rt) = @atomic rt.metrics.log_runs
    @test !logs(WorkerRuntime(InMemoryWorkerStore()))
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"], log_runs = true)
    app = App()
    worker_startup(app; runtime = rt)
    @test logs(rt)
    worker_startup(app; runtime = rt, log_runs = false)
    @test !logs(rt)
    worker_startup(app; runtime = rt, log_runs = true)
    @test logs(rt)
    Workers.uninstall!(app)

    quiet = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"])
    sink = Test.TestLogger()
    with_global_log(sink) do
        @test settled(quiet, submit_queued_task("q", "a", t -> 1, ana; runtime = quiet))
        @test eventually(() -> counts(quiet, "q") == (1, 0, 0, 1, 1))
    end
    @test isempty(finished_lines(sink))
    shutdown!(quiet)
end

# A logger is the application's code. It gets the line with the outcome already stored and the task's
# lock free, and one that throws fails neither the run nor the count.
struct Awkward <: Base.CoreLogging.AbstractLogger
    seen::Channel{Any}
    rt::Any
    id::String
end
Base.CoreLogging.min_enabled_level(::Awkward) = Base.CoreLogging.Info
Base.CoreLogging.shouldlog(::Awkward, args...) = true
Base.CoreLogging.catch_exceptions(::Awkward) = false
function Base.CoreLogging.handle_message(l::Awkward, level, message, args...; kw...)
    message == "Nitro.Workers: run finished" || return nothing
    free = Threads.@spawn _W.lock_tasks(() -> true, l.rt, l.id)
    put!(l.seen, (timedwait(() -> istaskdone(free), 5.0) === :ok, _W.get_task_info(l.rt.store, l.id).status))
    error("a logger that throws")
end

@testset "a logger that throws, or takes the task's lock" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"], log_runs = true)
    logger = Awkward(Channel{Any}(8), rt, "ana-owner::a")
    with_global_log(logger) do
        id = submit_queued_task("q", "a", t -> 7, ana; runtime = rt)
        @test take!(logger.seen) == (true, COMPLETED)
        @test settled(rt, id)
        @test _W.get_task_info(rt.store, id).result == 7
        next = submit_queued_task("q", "b", t -> 8, ana; runtime = rt)
        take!(logger.seen)
        @test settled(rt, next)
    end
    @test eventually(() -> counts(rt, "q") == (2, 0, 0, 2, 2))
    @test !isready(logger.seen)
    shutdown!(rt)
end
end

@testitem "Workers -- metrics: the Prometheus route in the docs (#10)" tags=[:core, :workers] setup=[NitroCommon, RunMetrics] begin
using Test, Dates, Nitro, Nitro.Workers
using Nitro.Workers: _FinishedRun, _record_run!
const _W = Nitro.Workers

page = replace(read(joinpath(pkgdir(Nitro), "docs", "src", "tutorial", "workers.md"), String), "\r\n" => "\n")
section = split(split(page, "### `queue_metrics`\n")[2], "\n### ")[1]
recipe = match(r"```julia\n(.*?)```"s, section)[1]

app = App()
rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["mail", "a\"b\\c"])
Workers.install!(app, rt)
for s in (0.02, 2.0)
    _record_run!(rt, _FinishedRun("mail", nothing, nothing, COMPLETED, 0.0, s, :none, :none))
end
waiting = _W.TaskInfo("ana::w"; queue_name = "mail")
waiting.created_at = _W.current_time_utc() - Minute(2)
_W.replace_task!(rt.store, waiting.id, waiting)
include_string(@__MODULE__, recipe)
urlpatterns(app, "", path("/metrics", metrics))
r = internalrequest(app, Request("GET", "/metrics"))
@test r.status == 200
@test startswith(Nitro.header(r, "Content-Type"), "text/plain; version=0.0.4")
lines = split(Nitro.text(r), "\n"; keepempty = false)
@test "worker_runs_total{queue=\"mail\",status=\"completed\"} 2" in lines
@test "worker_run_seconds_bucket{queue=\"mail\",le=\"0.05\"} 1" in lines
@test "worker_run_seconds_bucket{queue=\"mail\",le=\"5.0\"} 2" in lines
@test "worker_run_seconds_bucket{queue=\"mail\",le=\"+Inf\"} 2" in lines
@test "worker_run_seconds_sum{queue=\"mail\"} 2.02" in lines
@test "worker_run_seconds_count{queue=\"mail\"} 2" in lines
@test "worker_runs_total{queue=\"a\\\"b\\\\c\",status=\"failed\"} 0" in lines
@test "worker_queue_pending{queue=\"mail\"} 1" in lines
@test "worker_queue_pending{queue=\"a\\\"b\\\\c\"} 0" in lines
@test "worker_queue_oldest_pending_seconds{queue=\"a\\\"b\\\\c\"} 0.0" in lines
age = only(filter(startswith("worker_queue_oldest_pending_seconds{queue=\"mail\"} "), lines))
@test 120 <= parse(Float64, last(split(age))) < 180
# The text format: one TYPE line per metric, before its samples, and every sample `name{labels} number`.
@test count(startswith("# TYPE "), lines) == 5
sample = r"^[a-z_]+\{queue=\"(?:[^\"\\]|\\[\\\\\"n])*\"(?:,(?:le|status)=\"[^\"]+\")?\} [0-9.e+-]+$"
@test all(l -> startswith(l, "# TYPE ") || occursin(sample, l), lines)
end
