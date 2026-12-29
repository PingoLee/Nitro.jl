# A teardown and a `submit_task` run that has not started (#1210). The run has reserved its place and written its
# record, and its task has not been scheduled, so no handle exists for the drain to find.
@testitem "Workers -- shutdown! cancels a submitted run that has not started, on both stores (#1210)" tags=[:workers, :extension, :pormg, :slow] setup=[NitroCommon] begin
using Test
using Nitro

# One thread, and nothing between the submit and the teardown that gives it up: the run's task cannot be scheduled
# before `shutdown!` begins. So the order is fixed, and the test needs no timing.
script = raw"""
using Nitro, PormG, SQLite
using Nitro.Workers
using Nitro.Workers: get_task_info, scoped_task_key, CANCELLED, COMPLETED
const TEXT = "Cancelled by worker shutdown"
check(ok, what) = ok || error("child: $what")

function run(store, drain_timeout)
    runtime = WorkerRuntime(store)
    started = Ref(false)
    key = submit_task("job$drain_timeout", () -> (started[] = true), Owner("visitor"); runtime)
    check(!started[] && isempty(runtime.active_tasks), "the run started before the teardown")
    check(shutdown!(runtime; drain_timeout), "shutdown! did not answer true")
    record = get_task_info(store, key)
    check(record.status == CANCELLED && record.error == TEXT && record.completed_at !== nothing, "record $(record.status)")
    check(record.started_at === nothing, "a run that never started has a start time")
    foreach(_ -> yield(), 1:100)       # its task gets its turn now, and declines
    check(!started[] && get_task_info(store, key).status == CANCELLED, "the job ran after the teardown")
    check(isempty(runtime.reservations) && runtime.async_runs[] == 0, "the reservation leaked")
    counts = only(filter(m -> m.cancelled > 0, queue_metrics(System(); runtime)))
    check(counts.cancelled == 1, "counted $(counts.cancelled) cancelled runs")
    # The runtime can be used again, under the same key.
    again = submit_task("job$drain_timeout", () -> 7, Owner("visitor"); runtime)
    timedwait(() -> get_task_info(store, again).status == COMPLETED, 60.0; pollint = 0.01) === :ok || error("child: the re-run did not complete")
end

path = joinpath(mktempdir(), "tasks.sqlite")
PormG.register_connection("teardown", path; adapter = "SQLite", env = "test", change_data = true)
for store in (InMemoryWorkerStore(), pormg_nitro_worker(db_key = "teardown")), timeout in (10, 0)
    run(store, timeout)
end
println("teardown ok")
"""
log = tempname()
cmd = `$(Base.julia_cmd()) --code-coverage=none -t 1,0 --project=$(Base.active_project()) -e $script`
proc = run(pipeline(ignorestatus(cmd); stdout = log, stderr = log); wait = false)
if timedwait(() -> process_exited(proc), 300.0; pollint = 0.1) === :timed_out
    kill(proc, Base.SIGKILL)
    wait(proc)
end
out = read(log, String)
ok = success(proc) && occursin("teardown ok", out)
ok || println(out)
@test ok
end

@testitem "Workers -- shutdown! and a run that starts first, a successor, and a store that fails (#1210)" tags=[:workers] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro.Workers
using Nitro.Workers: get_task_info, replace_task!, TaskInfo, PENDING, CANCELLED, COMPLETED, RUNNING
const W = Nitro.Workers

# Forwards to a store, and fails the terminal write of one key.
struct FailingStore1210{S <: W.AbstractWorkerStore} <: W.AbstractWorkerStore
    inner::S
    key::String
end
W.task_locks(s::FailingStore1210) = W.task_locks(s.inner)
W.try_transition!(s::FailingStore1210, id::String, from, to; kw...) =
    id == s.key ? error("the database is gone") : W.try_transition!(s.inner, id, from, to; kw...)

# A submit up to its spawn: the record and the reservation, and no task.
reserve(runtime, key) = W._register_or_watch!(runtime, key, Owner("u"))

@testset "a run that started is left to the drain" begin
    store = InMemoryWorkerStore(); runtime = WorkerRuntime(store)
    entered, seen = Base.Event(), Ref(:none)
    key = submit_task("busy", info -> (notify(entered); while !cancel_requested(info); sleep(0.005); end; seen[] = cancel_reason(info); "done"),
                      Owner("u"); runtime)
    wait(entered)
    @test shutdown!(runtime; drain_timeout = 30)
    @test seen[] === :shutdown && get_task_info(store, key).status == COMPLETED
end

@testset "a run that starts after the teardown looked is refused its start" begin
    store = InMemoryWorkerStore(); runtime = WorkerRuntime(store)
    id = reserve(runtime, "u::late")
    @test shutdown!(runtime; drain_timeout = 0)
    @test W._claim_run!(runtime, "u::late", id) === nothing
    @test get_task_info(store, "u::late").status == CANCELLED && isempty(runtime.active_tasks)
end

@testset "a successor under the same key is not touched" begin
    store = InMemoryWorkerStore(); runtime = WorkerRuntime(store)
    reserve(runtime, "u::key")
    replace_task!(store, "u::key", TaskInfo("u::key"))      # another run owns the key now
    @test shutdown!(runtime; drain_timeout = 0)
    @test get_task_info(store, "u::key").status == PENDING
end

@testset "a record the store will not write makes the answer false, and the others are still written" begin
    store = InMemoryWorkerStore(); runtime = WorkerRuntime(store)
    reserve(runtime, "u::a"); reserve(runtime, "u::b")
    broken = WorkerRuntime(FailingStore1210(store, "u::a"))
    merge!(broken.reservations, runtime.reservations); merge!(broken.owner_runs, runtime.owner_runs)
    broken.async_runs[] = 2
    logger = Test.TestLogger()
    settled = Base.CoreLogging.with_logger(() -> shutdown!(broken; drain_timeout = 0), logger)
    @test !settled
    @test get_task_info(store, "u::b").status == CANCELLED && get_task_info(store, "u::a").status == PENDING
    @test count(l -> occursin("could not be recorded as cancelled", l.message), logger.logs) == 1
end
end
