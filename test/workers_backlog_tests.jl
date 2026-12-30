# A queue's backlog (#1100): `queue_backlog` over every kind of store, `get_queue_status` reading the
# store with no lock held, and `GET /queues/<name>` counting instead of listing.
@testsetup module Backlog

using Test, Dates, Nitro, Nitro.Workers
using Nitro.Workers: AbstractWorkerStore, TaskInfo, replace_task!, queue_backlog, recent_tasks, get_all_tasks
const _W = Nitro.Workers

export WatchedStore, DefaultOnly, seed!, check_backlog, check_recent, backlog_app, ask_queue, queue_backlog, T0

const T0 = DateTime(2026, 1, 1)

# A store that forwards to another one, records every listing asked of it, and can run a hook after a
# listing or a count has read and before it returns.
struct WatchedStore{S <: AbstractWorkerStore} <: AbstractWorkerStore
    inner::S
    listings::Vector{Any}
    after_read::Base.RefValue{Any}
end
WatchedStore(inner) = WatchedStore(inner, Any[], Ref{Any}(nothing))

# The same with nothing beyond the required contract, so `queue_backlog` is the default.
struct DefaultOnly{S <: AbstractWorkerStore} <: AbstractWorkerStore
    inner::S
end

for T in (:WatchedStore, :DefaultOnly)
    for (f, n) in ((:get_task_info, 1), (:set_task!, 2), (:replace_task!, 2), (:add_watcher!, 2),
                   (:try_transition!, 3), (:delete_task!, 1), (:try_delete_task!, 2), (:cleanup_tasks!, 1),
                   (:get_queue_authorizer, 0), (:set_queue_authorizer!, 1), (:get_watch_authorizer, 0),
                   (:set_watch_authorizer!, 1), (:get_error_redactor, 0), (:set_error_redactor!, 1),
                   (:clear_records!, 0), (:list_running_task_refs, 0), (:task_locks, 0))
        args = [Symbol("a", i) for i in 1:n]
        @eval _W.$f(s::$T, $(args...); kw...) = _W.$f(s.inner, $(args...); kw...)
    end
end
_W.get_all_tasks(s::DefaultOnly, authority; kw...) = _W.get_all_tasks(s.inner, authority; kw...)

function after_read!(s::WatchedStore)
    hook = s.after_read[]
    hook === nothing || Base.invokelatest(hook)
end
function _W.get_all_tasks(s::WatchedStore, authority; kw...)
    push!(s.listings, (; kw...))
    tasks = _W.get_all_tasks(s.inner, authority; kw...)
    after_read!(s)
    return tasks
end
function _W.queue_backlog(s::WatchedStore, queue::String; kw...)
    b = _W.queue_backlog(s.inner, queue; kw...)
    after_read!(s)
    return b
end

function seed!(store, id; queue = "q", status = _W.PENDING, at = T0, external = false)
    t = TaskInfo(id; queue_name = queue, external)
    t.created_at = at
    t.status = status
    replace_task!(store, id, t)
    return id
end

# The one contract, over every store.
function check_backlog(store)
    @test queue_backlog(store, "q") == (pending = 0, running = 0, oldest_pending = nothing)

    seed!(store, "a"; at = T0 + Minute(3))
    seed!(store, "b"; at = T0 + Minute(1))
    seed!(store, "c"; at = T0 + Minute(2), external = true)
    # Older than every waiting one, and none of them waits in this queue.
    seed!(store, "r"; at = T0 - Hour(1), status = _W.RUNNING)
    seed!(store, "d"; at = T0 - Hour(2), status = _W.COMPLETED)
    seed!(store, "f"; at = T0 - Hour(2), status = _W.FAILED)
    seed!(store, "x"; at = T0 - Hour(2), status = _W.CANCELLED)
    seed!(store, "other"; at = T0 - Hour(3), queue = "q2")

    @test queue_backlog(store, "q") == (pending = 3, running = 1, oldest_pending = T0 + Minute(1))
    @test queue_backlog(store, "q"; external = false) == (pending = 2, running = 1, oldest_pending = T0 + Minute(1))
    @test queue_backlog(store, "q"; external = true) == (pending = 1, running = 0, oldest_pending = T0 + Minute(2))
    @test queue_backlog(store, "q2") == (pending = 1, running = 0, oldest_pending = T0 - Hour(3))
    @test queue_backlog(store, "nope") == (pending = 0, running = 0, oldest_pending = nothing)

    # The oldest is an external one: neither value of the flag is skipped when it is left open.
    seed!(store, "e"; at = T0, external = true)
    @test queue_backlog(store, "q").oldest_pending == T0
    @test queue_backlog(store, "q") isa _W.QueueBacklog
end

# `recent_tasks` (#1230), over every store: the same rows give the same answer.
function check_recent(store)
    ids(args...; kw...) = [t.id for t in recent_tasks(store, args...; kw...)]
    @test recent_tasks(store, 5) isa Vector{TaskInfo} && isempty(recent_tasks(store, 5))
    # Ids in the opposite order of their times, so an answer by id is a wrong one.
    for (i, id) in enumerate(("z::1", "y::2", "x::3", "w::4", "v::5"))
        seed!(store, id; at = T0 + Minute(i), status = iseven(i) ? _W.COMPLETED : _W.PENDING, external = i == 5)
    end
    seed!(store, "zz::old"; at = T0)             # written last, created first
    @test ids(3) == ["v::5", "w::4", "x::3"]
    @test ids(1) == ["v::5"]
    @test ids(50) == ["v::5", "w::4", "x::3", "y::2", "z::1", "zz::old"]
    @test ids(2; status = _W.PENDING) == ["v::5", "x::3"]
    @test ids(9; status = _W.COMPLETED) == ["w::4", "y::2"]
    @test isempty(ids(9; status = _W.FAILED))
    # The same instant: last id first.
    seed!(store, "b"; at = T0 + Hour(1)); seed!(store, "a"; at = T0 + Hour(1)); seed!(store, "c"; at = T0 + Hour(1))
    @test ids(4) == ["c", "b", "a", "v::5"]
    @test_throws ArgumentError recent_tasks(store, 0)
end

function backlog_app(rt; kw...)
    app = App()
    Workers.install!(app, rt)
    urlpatterns(app, "", Workers.admin_routes(app; unguarded = true, kw...))
    return app
end
function ask_queue(app, name)
    r = internalrequest(app, Request("GET", "/queues/$name"))
    return r.status, Nitro.json(r)
end

end # module Backlog

@testitem "Workers -- queue_backlog: one contract over the in-memory store and the default (#1100)" tags=[:core, :workers] setup=[NitroCommon, Backlog] begin
using Test, Nitro, Nitro.Workers
const _W = Nitro.Workers

check_backlog(InMemoryWorkerStore())
@test !Nitro.Core.Errors.implements_contract_method(queue_backlog, DefaultOnly, _W.AbstractWorkerStore, 1)
check_backlog(DefaultOnly(InMemoryWorkerStore()))
# Optional: a store without it still owes nothing.
@test !(:queue_backlog in [nameof(f) for (f, _) in _W.WORKER_STORE_INTERFACE])
@test Base.infer_return_type(queue_backlog, (InMemoryWorkerStore, String)) === _W.QueueBacklog
end

@testitem "Workers -- recent_tasks: one contract over every store (#1230)" tags=[:extension, :pormg, :workers] setup=[NitroCommon, Backlog] begin
using Test, Dates, Nitro, Nitro.Workers, PormG, SQLite
const _W = Nitro.Workers

check_recent(InMemoryWorkerStore())
@test !Nitro.Core.Errors.implements_contract_method(_W.recent_tasks, DefaultOnly, _W.AbstractWorkerStore, 1)
check_recent(DefaultOnly(InMemoryWorkerStore()))
@test !(:recent_tasks in [nameof(f) for (f, _) in _W.WORKER_STORE_INTERFACE])

key = "nitro_recent_1230"
haskey(PormG.config, key) && error("test-only PormG connection key is already registered: $key")
file = joinpath(mktempdir(), "$key.sqlite")
PormG.register_connection(key, file; adapter = "SQLite", env = "test", change_data = true)
try
    store = pormg_nitro_worker(db_key = key)
    @test Nitro.Core.Errors.implements_contract_method(_W.recent_tasks, typeof(store), _W.AbstractWorkerStore, 1)
    check_recent(store)

    db = SQLite.DB(file)
    ext = Base.get_extension(Nitro, :NitroPormGExt)
    rendered = ext._recent_rows(PormG.connection(key = key), ext._task_objects(store), 3, nothing).list(; show_query = :sql)
    sql = replace(rendered isa AbstractString ? rendered : rendered[:sql], r"\?\d*|\$\d+" => "3")
    plan = [String(r.detail) for r in SQLite.DBInterface.execute(db, "EXPLAIN QUERY PLAN " * sql)]
    @test length(plan) == 1 && occursin("USING INDEX nitro_task_recent_idx", first(plan))      # no sort

    # A row that does not decode is left out alone; a read that fails throws.
    SQLite.execute(db, "UPDATE nitro_task SET watchers = '{not json' WHERE id = 'b'")
    @test [t.id for t in (@test_logs (:warn,) match_mode=:any _W.recent_tasks(store, 3))] == ["c", "a"]
    SQLite.execute(db, "ALTER TABLE nitro_task RENAME TO nitro_task_gone")
    @test_logs (:warn, r"failed to list the recent tasks") match_mode=:any (@test_throws Exception _W.recent_tasks(store, 3))
    SQLite.close(db)
finally
    PormG.Configuration.unregister_connection(key)
end
end

@testitem "Workers -- queue_backlog over PormG on SQLite (#1100)" tags=[:extension, :pormg, :workers] setup=[NitroCommon, Backlog] begin
using Test, Dates, Nitro, Nitro.Workers, PormG, SQLite
const _W = Nitro.Workers

key = "nitro_backlog_1100"
haskey(PormG.config, key) && error("test-only PormG connection key is already registered: $key")
file = joinpath(mktempdir(), "$key.sqlite")
PormG.register_connection(key, file; adapter = "SQLite", env = "test", change_data = true)
try
    store = pormg_nitro_worker(db_key = key)
    check_backlog(store)

    # A second connection to the same file: what a hand edit does, and the planner's own answer.
    db = SQLite.DB(file)
    rows(sql) = [String(r.detail) for r in SQLite.DBInterface.execute(db, sql)]

    @testset "SQLite answers it from nitro_task_claim_idx, with no sort" begin
        ext = Base.get_extension(Nitro, :NitroPormGExt)
        waiting(external...) = ext._backlog_rows(ext._task_objects(store), "q", _W.PENDING, external...)
        # The statements the store runs, with a value written in for each parameter.
        function plan(rendered)
            sql = rendered isa AbstractString ? rendered : rendered[:sql]
            return rows("EXPLAIN QUERY PLAN " * replace(sql, r"\?\d*|\$\d+" => "'v'"))
        end
        for (rendered, columns) in (
                waiting().count(; show_query = :sql) => "COVERING INDEX nitro_task_claim_idx (queue_name=? AND status=?)",
                waiting(true).count(; show_query = :sql) => "COVERING INDEX nitro_task_claim_idx (queue_name=? AND status=? AND external=?)",
                ext._oldest_row(waiting(false)).first(; show_query = :sql) => "INDEX nitro_task_claim_idx (queue_name=? AND status=? AND external=?)")
            steps = plan(rendered)
            @test length(steps) == 1      # one search; a sort would be a second step
            @test occursin(columns, first(steps))
        end
    end

    @testset "a row that does not decode is counted, and does not break the answer" begin
        before = queue_backlog(store, "q")
        SQLite.execute(db, "UPDATE nitro_task SET watchers = '{not json' WHERE id = 'a'")
        @test queue_backlog(store, "q") == before
        @test_logs (:warn,) match_mode=:any (@test length(_W.get_all_tasks(store, System(); status = _W.PENDING, queue_name = "q")) == before.pending - 1)
    end

    @testset "a created_at that does not parse costs the time, not the counts" begin
        seed!(store, "bad"; queue = "q3")
        SQLite.execute(db, "UPDATE nitro_task SET created_at = 'S3NT1NEL' WHERE id = 'bad'")
        logger = Test.TestLogger()
        b = Base.CoreLogging.with_logger(() -> queue_backlog(store, "q3"), logger)
        @test b == (pending = 1, running = 0, oldest_pending = nothing)
        @test any(l -> occursin("created_at does not parse", string(l.message)), logger.logs)
        @test !any(l -> occursin("S3NT1NEL", string(l.message, sprint(show, l.kwargs))), logger.logs)
    end

    @testset "a read that fails throws" begin
        SQLite.execute(db, "ALTER TABLE nitro_task RENAME TO nitro_task_gone")
        logger = Test.TestLogger()
        Base.CoreLogging.with_logger(logger) do
            @test_throws Exception queue_backlog(store, "q")
        end
        @test any(l -> occursin("failed to count a queue's backlog", string(l.message)), logger.logs)
    end
    SQLite.close(db)
finally
    PormG.Configuration.unregister_connection(key)
end
end

@testitem "Workers -- queue_depth: a row per queue the runtime knows, from the store (#10)" tags=[:core, :workers] setup=[NitroCommon, Backlog, SharedClaimStore] begin
using Test, Dates, Nitro, Nitro.Workers
const _W = Nitro.Workers

row(d) = (d.queue, d.external, d.pending, d.running, d.oldest_pending_at)

@testset "declared, opened and external queues, counted as the admin routes count them" begin
    store = SharedStore()
    rt = WorkerRuntime(store; queues = ["q" => 2, "idle"], allow_undeclared_queues = true)
    app = backlog_app(rt)
    _W.declare_queues!(app, ["far" => External(on_lease_expiry = :fail)])
    try
        opened = submit_queued_task("opened", "t", () -> nothing, Owner("u"); runtime = rt)
        @test timedwait(() -> get_task_status(opened, System(); runtime = rt)[:status] == "COMPLETED", 20.0; pollint = 0.01) === :ok
        seed!(store, "q1"; at = T0 + Minute(2))
        seed!(store, "q2"; at = T0 + Minute(1))
        seed!(store, "q3"; at = T0, status = _W.RUNNING)
        seed!(store, "e1"; queue = "far", external = true, at = T0 + Minute(5))
        seed!(store, "e2"; queue = "far", at = T0)            # not a consumer's to run
        seed!(store, "lost"; queue = "unknown")               # no queue of this runtime

        depths = queue_depth(app, System())
        @test depths isa Vector{QueueDepth}
        @test row.(depths) == [("far", true, 1, 0, T0 + Minute(5)), ("idle", false, 0, 0, nothing),
                               ("opened", false, 0, 0, nothing), ("q", false, 2, 1, T0 + Minute(1))]
        @test row.(queue_depth(System(); runtime = rt)) == row.(depths)
        for d in depths
            code, q = ask_queue(app, d.queue)
            oldest = q["oldest_pending_at"]
            @test code == 200 && (q["external"], q["pending"]) == (d.external, d.pending)
            # `q3` runs in another process: the store's count has it, and what this process executes does not.
            @test q["executing"] == (d.queue == "q" ? 0 : d.running) && d.running == (d.queue == "q")
            @test (oldest === nothing ? nothing : DateTime(oldest[1:19])) == d.oldest_pending_at
        end
    finally
        shutdown!(rt; drain_timeout = 5)
    end
end

@testset "keys, authority and an app with no runtime" begin
    app = App()
    @test_throws Nitro.WorkerUnavailableError queue_depth(app, System())
    Workers.install!(app, WorkerRuntime(InMemoryWorkerStore(); queues = ["b"]); key = :second)
    @test [d.queue for d in queue_depth(app, System(); key = :second)] == ["b"]
    @test [d.queue for d in queue_depth(app, System(); runtime = WorkerRuntime(InMemoryWorkerStore(); queues = ["c"]))] == ["c"]
    @test_throws MethodError queue_depth(app, Owner("u"))
end

@testset "a store that cannot be read throws, and reports no zero" begin
    store = WatchedStore(InMemoryWorkerStore())
    store.after_read[] = () -> error("the store is down")
    @test_throws "the store is down" queue_depth(System(); runtime = WorkerRuntime(store; queues = ["q"]))
end
end

@testitem "Workers -- get_queue_status reads the store with no lock held, and loses no task (#1100)" tags=[:core, :workers] setup=[NitroCommon, Backlog] begin
using Test, Nitro, Nitro.Workers
const _W = Nitro.Workers

settle(f; timeout = 20.0) = timedwait(f, timeout; pollint = 0.01) === :ok

store = WatchedStore(InMemoryWorkerStore())
rt = WorkerRuntime(store; queues = ["q" => 1])
gate = Channel{Nothing}(8)
status(id) = get_task_status(id, System(); runtime = rt)[:status]
try
    first_ = submit_queued_task("q", "first", () -> take!(gate), Owner("u"); runtime = rt)
    second = submit_queued_task("q", "second", () -> take!(gate), Owner("u"); runtime = rt)
    @test settle(() -> status(first_) == "RUNNING")

    q = get_queue_status("q", System(); runtime = rt)
    @test (q[:current_tasks], q[:pending_tasks], q[:pending_count]) == ([first_], [second], 1)
    @test (q[:total_load], q[:status_text], q[:running], q[:concurrency]) == (2, "Processing", true, 1)
    @test Set(keys(q)) == Set([:queue_name, :running, :concurrency, :current_tasks, :pending_count,
                               :pending_tasks, :status_text, :total_load])

    @testset "a submit to the queue does not wait for the read" begin
        submitted = Ref{Any}(nothing)
        store.after_read[] = () -> begin
            store.after_read[] = nothing
            t = Threads.@spawn submit_queued_task("q", "third", () -> nothing, Owner("u"); runtime = rt)
            submitted[] = timedwait(() -> istaskdone(t), 5.0; pollint = 0.01)
        end
        get_queue_status("q", System(); runtime = rt)
        @test submitted[] === :ok
    end

    @testset "a task that starts between the two reads is in the answer, once" begin
        started = Ref{Any}(nothing)
        store.after_read[] = () -> begin
            store.after_read[] = nothing
            put!(gate, nothing)          # `first` ends, so `second` starts, after PENDING was read
            started[] = timedwait(() -> second in _W.get_worker_queues(rt)["q"].current_tasks, 5.0; pollint = 0.01)
        end
        q = get_queue_status("q", System(); runtime = rt)
        @test started[] === :ok
        @test second in q[:current_tasks]
        @test !(second in q[:pending_tasks])
        @test q[:total_load] == length(q[:current_tasks]) + length(q[:pending_tasks])
    end
finally
    store.after_read[] = nothing
    foreach(_ -> put!(gate, nothing), 1:4)
    shutdown!(rt; drain_timeout = 5)
end
@test get_queue_status("nope", System(); runtime = rt) == Dict{Symbol, Any}(:error => "Queue not found")
end

@testitem "Workers.admin_routes -- one queue is counted, not listed (#1100)" tags=[:core, :workers] setup=[NitroCommon, Backlog, SharedClaimStore] begin
using Test, Dates, Nitro, Nitro.Workers
const _W = Nitro.Workers

settle(f; timeout = 20.0) = timedwait(f, timeout; pollint = 0.01) === :ok

@testset "an in-process queue" begin
    store = WatchedStore(InMemoryWorkerStore())
    rt = WorkerRuntime(store; queues = ["q" => 1, "idle" => 3])
    plain, ids_app = backlog_app(rt), backlog_app(rt; include_ids = true)
    gate = Channel{Nothing}(8)
    try
        running = submit_queued_task("q", "first", () -> take!(gate), Owner("u"); runtime = rt)
        @test settle(() -> get_task_status(running, System(); runtime = rt)[:status] == "RUNNING")
        foreach(i -> seed!(store, "k$(lpad(i, 3, '0'))"; at = T0 + Second(200 - i)), 1:150)

        empty!(store.listings)
        code, q = ask_queue(plain, "q")
        @test code == 200 && (q["pending"], q["executing"], q["running"], q["concurrency"]) == (150, 1, true, 1)
        @test DateTime(q["oldest_pending_at"][1:19]) == T0 + Second(50)
        @test Set(keys(q)) == Set(["queue", "external", "running", "concurrency", "executing", "pending", "oldest_pending_at"])
        @test isempty(store.listings)

        # The ids are one page, never the backlog.
        code, q = ask_queue(ids_app, "q")
        @test code == 200 && q["pending"] == 150
        @test q["pending_ids"] == ["k$(lpad(i, 3, '0'))" for i in 1:100] && q["executing_ids"] == [running]
        @test q["ids_truncated"]
        @test [l.limit for l in store.listings] == [101]

        # Declared, with nothing submitted here: what another process left in the store is seen.
        code, q = ask_queue(plain, "idle")
        @test code == 200 && (q["pending"], q["oldest_pending_at"], q["running"], q["concurrency"]) == (0, nothing, false, 3)
        seed!(store, "left"; queue = "idle")
        _, q = ask_queue(ids_app, "idle")
        @test q["pending"] == 1 && q["pending_ids"] == ["left"] && !q["ids_truncated"] && q["executing_ids"] == []
        @test first(ask_queue(plain, "nope")) == 404
    finally
        put!(gate, nothing)
        shutdown!(rt; drain_timeout = 5)
    end
end

@testset "a task that starts between the two reads is not missed" begin
    store = WatchedStore(InMemoryWorkerStore())
    rt = WorkerRuntime(store; queues = ["q" => 1])
    app = backlog_app(rt; include_ids = true)
    gate = Channel{Nothing}(8)
    try
        a = submit_queued_task("q", "a", () -> take!(gate), Owner("u"); runtime = rt)
        b = submit_queued_task("q", "b", () -> take!(gate), Owner("u"); runtime = rt)
        @test settle(() -> get_task_status(a, System(); runtime = rt)[:status] == "RUNNING")
        reads = Ref(0)
        store.after_read[] = () -> begin
            (reads[] += 1) == 2 || return      # the count, then the page of ids
            put!(gate, nothing)
            timedwait(() -> b in _W.get_worker_queues(rt)["q"].current_tasks, 5.0; pollint = 0.01)
        end
        _, q = ask_queue(app, "q")
        @test q["executing_ids"] == [b] && q["pending_ids"] == []
        @test q["executing"] == 1 && q["pending"] == 1      # counted twice, never missed
    finally
        store.after_read[] = nothing
        foreach(_ -> put!(gate, nothing), 1:2)
        shutdown!(rt; drain_timeout = 5)
    end
end

@testset "an external queue counts the external records only" begin
    store = SharedStore()
    app = App()
    Workers.install!(app, WorkerRuntime(store))
    urlpatterns(app, "", Workers.admin_routes(app; unguarded = true, include_ids = true))
    _W.declare_queues!(app, ["far" => External(on_lease_expiry = :fail)])
    seed!(store, "e1"; queue = "far", external = true, at = T0 + Minute(1))
    seed!(store, "e2"; queue = "far", external = true, at = T0 + Minute(2))
    seed!(store, "mine"; queue = "far", at = T0)          # not a consumer's to run
    _, q = ask_queue(app, "far")
    @test q["external"] && (q["pending"], q["executing"], q["running"]) == (2, 0, false)
    @test DateTime(q["oldest_pending_at"][1:19]) == T0 + Minute(1)
    @test q["pending_ids"] == ["e1", "e2"]
    @test _W.claim_next!(store, "far", "c1"; lease_seconds = 60) !== nothing
    _, q = ask_queue(app, "far")
    @test (q["pending"], q["executing"], q["running"]) == (1, 1, true) && q["executing_ids"] == ["e1"]
end

@testset "a store that cannot be read is an error, never an empty queue" begin
    store = WatchedStore(InMemoryWorkerStore())
    app = backlog_app(WorkerRuntime(store; queues = ["q"]))
    store.after_read[] = () -> error("the store is down")
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        @test internalrequest(app, Request("GET", "/queues/q")).status == 500
    end
end
end
