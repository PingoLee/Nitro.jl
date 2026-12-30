@testitem "Workers: the tasks an earlier process left PENDING are cancelled at start-up, when asked (#1224)" tags=[:workers, :extension, :pormg] setup=[NitroCommon] begin

# A queue lives in its process's memory. A signal or a crash leaves its waiting tasks `PENDING` in a persistent
# store, where nothing runs them and a submit of the same key joins the dead record.

using Test
using Nitro
using Nitro.Workers
using PormG, SQLite
using Dates
using Nitro.Workers: PendingTaskRef, list_left_pending_refs, get_task_info, replace_task!, _cancel_left_pending!,
    get_all_tasks, TaskInfo, AbstractWorkerStore

const W = Nitro.Workers
const EARLIER = W._LOADED_AT[] - Hour(1)      # before this process loaded Nitro
const SHUTDOWN = "Cancelled by worker shutdown"

left!(store, id; at = EARLIER, kw...) = (t = TaskInfo(id; kw...); t.created_at = at; replace_task!(store, id, t); t)
state(store, id) = (t = get_task_info(store, id); (t.status, t.error))
untouched(store, id) = first(state(store, id)) == PENDING
holding(gate) = task -> (wait(gate); "ran")

const SQLITE_FILE = Ref("")
function sqlite_store(key)
    SQLITE_FILE[] = joinpath(mktempdir(), "left.sqlite")
    PormG.register_connection(key, SQLITE_FILE[]; adapter = "SQLite", env = "test")
    PormG.config[key].change_data = true
    PormG.config[key].change_db = true
    return Nitro.pormg_nitro_worker(db_key = key)
end

# A store that forwards everything and runs a callback after the sweep's read.
struct RacingStore{S <: AbstractWorkerStore} <: AbstractWorkerStore
    inner::S
    after_read::Ref{Any}
end
for (f, _) in W.WORKER_STORE_INTERFACE
    g = nameof(f)
    @eval W.$g(s::RacingStore, args...; kw...) = W.$g(s.inner, args...; kw...)
end
function W.list_left_pending_refs(s::RacingStore; kw...)
    refs = W.list_left_pending_refs(s.inner; kw...)
    f = s.after_read[]
    f === nothing || (s.after_read[] = nothing; f())
    return refs
end

@test W._LOADED_AT[] > DateTime(2020)          # set when the package is loaded, not when it was compiled

for (name, new_store) in ("in memory" => key -> InMemoryWorkerStore(), "SQLite" => sqlite_store)
    n = Ref(0)
    fresh() = new_store("nitro_left_pending_$(n[] += 1)")

    @testset "$name: what is closed, and what is not" begin
        store = fresh()
        left!(store, "u::queued"; queue_name = "q", job_name = "report")
        left!(store, "u::async")                                        # `submit_task`, never started
        left!(store, "u::external"; queue_name = "ext", external = true)
        left!(store, "u::later"; queue_name = "q", at = W.current_time_utc())
        for (id, status) in ("u::running" => RUNNING, "u::done" => COMPLETED)
            t = TaskInfo(id; queue_name = "q"); t.created_at = EARLIER; t.status = status
            replace_task!(store, id, t)
        end
        @test sort([r.id for r in list_left_pending_refs(store)]) == ["u::async", "u::later", "u::queued"]
        rt = WorkerRuntime(store; queues = ["q"])
        logs, count = Test.collect_test_logs(() -> _cancel_left_pending!(rt))
        @test count == 2
        @test state(store, "u::queued") == (CANCELLED, SHUTDOWN)
        @test state(store, "u::async") == (CANCELLED, SHUTDOWN)
        @test get_task_info(store, "u::queued").completed_at !== nothing
        @test untouched(store, "u::external")
        @test untouched(store, "u::later")
        @test first(state(store, "u::running")) == RUNNING
        @test first(state(store, "u::done")) == COMPLETED
        done = only(filter(r -> occursin("an earlier process left PENDING", string(r.message)), logs))
        @test Dict(done.kwargs)[:candidates] == 3 && Dict(done.kwargs)[:cancelled] == 2
        @test _cancel_left_pending!(rt) == 0                            # and again changes nothing

        # The key is free: before, this submit joined the dead record and ran nothing.
        ran = Base.Event()
        submit_queued_task("q", "queued", task -> notify(ran), Owner("u"); runtime = rt)
        @test timedwait(() -> ran.set, 20.0; pollint = 0.01) === :ok
        @test shutdown!(rt)
    end

    # The clock cannot help here: every record of this process is made to look like an earlier one's.
    @testset "$name: a runtime never closes its own waiting tasks, whatever the clock says" begin
        store = fresh()
        rt = WorkerRuntime(store; queues = ["q"])
        gate = Base.Event()
        loaded = W._LOADED_AT[]
        try
            submit_queued_task("q", "running", holding(gate), Owner("u"); runtime = rt)
            waiting = submit_queued_task("q", "waiting", holding(gate), Owner("u"); runtime = rt)
            W._LOADED_AT[] = W.current_time_utc() + Hour(1)
            left!(store, "u::dead"; queue_name = "q")
            @test _cancel_left_pending!(rt) == 1
            @test untouched(store, waiting)
            # Another runtime of this process over the same store: only the load time protects the task there.
            W._LOADED_AT[] = loaded
            @test _cancel_left_pending!(WorkerRuntime(store)) == 0
            @test untouched(store, waiting)
            notify(gate)
            @test timedwait(() -> first(state(store, waiting)) == COMPLETED, 20.0; pollint = 0.01) === :ok
        finally
            W._LOADED_AT[] = loaded
            notify(gate)
            shutdown!(rt)
        end
    end

    @testset "$name: more than one batch, every record reached once" begin
        store = fresh()
        ids = ["u::$(lpad(i, 2, '0'))" for i in 1:7]
        foreach(id -> left!(store, id; queue_name = "q"), ids)
        left!(store, "u::03b"; at = W.current_time_utc())                 # spared, in the middle of a page
        @test [r.id for r in list_left_pending_refs(store; after = "u::02", limit = 3)] == ["u::03", "u::03b", "u::04"]
        @test _cancel_left_pending!(WorkerRuntime(store); batch_size = 2) == 7
        @test all(id -> state(store, id) == (CANCELLED, SHUTDOWN), ids)
        @test untouched(store, "u::03b")
    end

    @testset "$name: worker_startup asks for it, and nothing does by default" begin
        store = fresh()
        left!(store, "u::dead"; queue_name = "q")
        serve_once(; kw...) = begin
            app = App(mod = @__MODULE__)
            mw = worker_startup(app; store, queues = ["q"], cleanup_enabled = false, kw...)
            @test Nitro.Core.Types.startup(mw) === nothing
            shutdown!(worker_runtime(app))
        end
        serve_once()
        @test untouched(store, "u::dead")
        serve_once(; cancel_left_pending = true)
        @test state(store, "u::dead") == (CANCELLED, SHUTDOWN)
    end

    # A submit that lands between the sweep's read and its write, on a record the sweep has in hand: the key was
    # cancelled and submitted again, so the page names a run that no longer owns it.
    @testset "$name: a key submitted again while the sweep runs is left alone" begin
        inner = fresh()
        store = RacingStore(inner, Ref{Any}(nothing))
        old = left!(inner, "u::raced"; queue_name = "q")
        rt = WorkerRuntime(store; queues = ["q"])
        gate = Base.Event()
        store.after_read[] = () -> begin
            cancel_task("u::raced", System(); runtime = rt)
            submit_queued_task("q", "busy", holding(gate), Owner("u"); runtime = rt)
            submit_queued_task("q", "raced", holding(gate), Owner("u"); runtime = rt)
        end
        try
            @test _cancel_left_pending!(rt) == 0
            now = get_task_info(inner, "u::raced")
            @test now.status == PENDING && now.run_id != old.run_id
        finally
            notify(gate)
            shutdown!(rt)
        end
    end
end

# A custom store that has never heard of the scan keeps working, through the listing.
struct OldStore{S <: AbstractWorkerStore} <: AbstractWorkerStore
    inner::S
end
for (f, _) in W.WORKER_STORE_INTERFACE
    g = nameof(f)
    @eval W.$g(s::OldStore, args...; kw...) = W.$g(s.inner, args...; kw...)
end

@testset "a store without the scan falls back to its listing" begin
    store = OldStore(InMemoryWorkerStore())
    foreach(i -> left!(store.inner, "u::$i"), 1:5)
    left!(store.inner, "u::external"; queue_name = "ext", external = true)
    @test isempty(missing_store_methods(typeof(store)))
    @test [r.id for r in list_left_pending_refs(store; limit = 2)] == ["u::$i" for i in 1:5]    # the whole rest, sorted
    @test _cancel_left_pending!(WorkerRuntime(store); batch_size = 2) == 5
    @test untouched(store.inner, "u::external")
end

struct BrokenStore{S <: AbstractWorkerStore} <: AbstractWorkerStore
    inner::S
    reads::Bool
end
for (f, _) in W.WORKER_STORE_INTERFACE
    g = nameof(f)
    @eval W.$g(s::BrokenStore, args...; kw...) = W.$g(s.inner, args...; kw...)
end
W.list_left_pending_refs(s::BrokenStore; kw...) =
    s.reads ? W.list_left_pending_refs(s.inner; kw...) : error("the read failed")
W.try_transition!(s::BrokenStore, args...; kw...) = error("the write failed")

@testset "a failed read is logged and the start goes on; a failed write is raised" begin
    unreadable, unwritable = BrokenStore(InMemoryWorkerStore(), false), BrokenStore(InMemoryWorkerStore(), true)
    @test (@test_logs (:error, r"could not read the tasks") _cancel_left_pending!(WorkerRuntime(unreadable))) == 0
    left!(unwritable.inner, "u::x")
    @test_logs (:error, r"could not cancel a task") @test_throws ErrorException("the write failed") _cancel_left_pending!(WorkerRuntime(unwritable))
end

@testset "SQLite: a row the sweep cannot trust is left alone" begin
    store = sqlite_store("nitro_left_pending_rows")
    left!(store, "u::bad-time"); left!(store, "u::bad-run"); left!(store, "u::good")
    db = SQLite.DB(SQLITE_FILE[])
    SQLite.execute(db, "UPDATE nitro_task SET created_at = 'not a time' WHERE id = 'u::bad-time'")
    SQLite.execute(db, "UPDATE nitro_task SET run_id = 'not a run' WHERE id = 'u::bad-run'")
    close(db)
    @test_logs (:warn, r"created_at does not parse") (:warn, r"run_id does not parse") match_mode = :any _cancel_left_pending!(WorkerRuntime(store))
    status(id) = only(r for r in list_left_pending_refs(store) if r.id == id)
    @test status("u::bad-time").created_at === nothing
    @test first(state(store, "u::good")) == CANCELLED
end

end
