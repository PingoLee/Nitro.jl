# One task's status as Server-Sent Events (#11): `Workers.task_events`.
@testsetup module TaskEvents

using Test, HTTP, JSON, Nitro, Nitro.Workers
const _W = Nitro.Workers

const HOST = "127.0.0.1"

export record, events_app, with_server, frames, read_stream, watch, next!, eventually, places, ana, bob, final_state

const ana, bob = Owner("ana"), Owner("bob")
record(id, watchers) = (t = _W.TaskInfo(id); t.watchers = watchers; t)
eventually(f; timeout = 20.0) = timedwait(f, timeout; pollint = 0.01) === :ok
places(rt) = rt.task_streams.open
final_state(rt, id) = eventually(() -> _W.get_task_info(rt.store, id).status ∉ (PENDING, RUNNING))

# The user is a header here: who is asking is the application's business.
function events_app(rt; kw...)
    app = App()
    Workers.install!(app, rt)
    show(req::Request, id::String) =
        Workers.task_events(app, req, id, Owner(Nitro.header(req, "X-User", "ana")); kw...)
    urlpatterns(app, "", path("/t/<str:id>", show))
    return app
end

function with_server(f, app, port)
    Nitro.serve(app; host = HOST, port, async = true, show_banner = false, show_errors = false,
                access_log = nothing, shutdown_timeout = 10)
    try
        return f("http://$HOST:$port/t/")
    finally
        terminate(app)
    end
end

url(base, id) = base * HTTP.escapeuri(id)

# `(event, data, id)` of each frame, comments left out.
function frames(text::AbstractString)
    out = Tuple{String, Any, String}[]
    for frame in split(text, "\n\n"; keepempty = false)
        field(n) = (l = filter(startswith(n * ": "), split(frame, "\n")); isempty(l) ? "" : String(l[1][(length(n) + 3):end]))
        field("event") == "" && continue
        push!(out, (field("event"), JSON.parse(field("data")), field("id")))
    end
    return out
end

# A whole stream, read until the server ends it.
function read_stream(base, id; user = "ana", headers = [], method = "GET")
    r = HTTP.request(method, url(base, id), ["X-User" => user, headers...];
                     status_exception = false, retry = false, request_timeout = 60)
    return r.status, r, frames(String(r.body))
end

# A stream read as it arrives. `stop[] = true` closes the connection at the next event.
function watch(base, id; user = "ana")
    seen, stop, failure = Channel{Any}(1000), Ref(false), Ref{Any}(nothing)
    task = Threads.@spawn try
        HTTP.get(url(base, id), ["X-User" => user]; retry = false, request_timeout = 60,
                 sse_callback = (stream, e) -> (put!(seen, (e.event, JSON.parse(e.data))); stop[] && close(stream); nothing))
    catch e
        failure[] = e
    end
    return (; seen, stop, task, failure)
end

# The next event, or a failure that says why none came.
function next!(w)
    eventually(() -> isready(w.seen)) && return take!(w.seen)
    error("no event within the wait; client done: $(istaskdone(w.task)), its error: $(w.failure[])")
end

end # module TaskEvents

@testitem "Workers -- task_events: a task to its end, over a socket (#11)" tags=[:core, :workers, :network] setup=[NitroCommon, TaskEvents] begin
using Test, HTTP, Nitro, Nitro.Workers
const _W = Nitro.Workers

rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"])
with_server(events_app(rt), get_free_port()) do base
    @testset "waiting, started, progressing and finished" begin
        go, started, finish = Base.Event(), Base.Event(), Base.Event()
        submit_queued_task("q", "first", t -> wait(go), ana; runtime = rt)
        id = submit_queued_task("q", "job", t -> (update_progress!(t, 40); notify(started); wait(finish); "secret-result"), ana; runtime = rt)
        w = watch(base, id)
        @test next!(w) == ("task", Dict("status" => "PENDING", "progress" => 0.0))
        notify(go)
        wait(started)
        @test eventually(() -> isready(w.seen))
        next = next!(w)
        # The start and the first progress may be two events or one.
        next[2]["progress"] == 40.0 || (next = next!(w))
        @test next == ("task", Dict("status" => "RUNNING", "progress" => 40.0))
        notify(finish)
        @test next!(w) == ("task", Dict("status" => "COMPLETED", "progress" => 100.0))
        @test next!(w) == ("end", Dict("status" => "COMPLETED"))
        # The server ends the response, and nothing follows.
        @test eventually(() -> istaskdone(w.task))
        @test !isready(w.seen)
        @test eventually(() -> places(rt) == 0)
    end

    @testset "already finished: one task, then end, and a reconnect stops" begin
        id = "ana::job"
        status, r, seen = read_stream(base, id)
        @test status == 200
        @test HTTP.header(r, "Content-Type") == "text/event-stream"
        @test [(e, d["status"]) for (e, d, _) in seen] == [("task", "COMPLETED"), ("end", "COMPLETED")]
        last_id = seen[end][3]
        @test seen[1][3] == ""
        @test length(last_id) == 32
        run_id = string(_W.get_task_info(rt.store, id).run_id)
        @test !occursin(last_id, replace(run_id, "-" => "")) && !occursin(run_id, String(copy(r.body)))
        @test !occursin("secret-result", String(copy(r.body)))

        status, r, seen = read_stream(base, id; headers = ["Last-Event-ID" => last_id])
        @test status == 204 && isempty(seen)
        for junk in ("", "x", last_id[1:end-1], last_id * "0", "é"^500)
            @test read_stream(base, id; headers = ["Last-Event-ID" => junk])[1] == 200
        end
        # Submitted again: the same browser gets the new run.
        submit_queued_task("q", "job", t -> 1, ana; runtime = rt)
        @test final_state(rt, id)
        status, _, seen = read_stream(base, id; headers = ["Last-Event-ID" => last_id])
        @test status == 200 && seen[end][3] != last_id
        @test eventually(() -> places(rt) == 0)
    end

    @testset "finished between two looks: the last progress and the end" begin
        id = submit_task("quick", t -> (update_progress!(t, 10); sleep(0.05); update_progress!(t, 90); 1), ana; runtime = rt)
        _, _, seen = read_stream(base, id)
        @test seen[end-1][1:2] == ("task", Dict("status" => "COMPLETED", "progress" => 100.0))
        @test seen[end][1:2] == ("end", Dict("status" => "COMPLETED"))
    end

    @testset "failed, past its deadline and cancelled" begin
        id = submit_task("bad", t -> (update_progress!(t, 30); error("internal text")), ana; runtime = rt)
        _, r, seen = read_stream(base, id)
        @test seen[end-1][2] == Dict("status" => "FAILED", "progress" => 30.0)
        @test seen[end][1:2] == ("end", Dict("status" => "FAILED"))
        @test !occursin("internal text", String(copy(r.body)))

        id = submit_task("slow", t -> while true; checkpoint!(t); sleep(0.01); end, ana; runtime = rt,
                         options = TaskOptions(timeout = 1))
        @test read_stream(base, id)[3][end][1:2] == ("end", Dict("status" => "FAILED"))

        id = submit_task("stop", t -> while true; checkpoint!(t); sleep(0.01); end, ana; runtime = rt)
        w = watch(base, id)
        next!(w)
        cancel_task(id, ana; runtime = rt)
        @test eventually(() -> istaskdone(w.task))
        seen = [take!(w.seen) for _ in 1:Base.n_avail(w.seen)]
        @test seen[end] == ("end", Dict("status" => "CANCELLED"))
    end

    @testset "removed while it is watched" begin
        go, id = Base.Event(), "ana::gone"
        submit_queued_task("q", "holds", t -> wait(go), ana; runtime = rt)
        submit_queued_task("q", "gone", t -> 1, ana; runtime = rt)
        w = watch(base, id)
        @test next!(w)[2]["status"] == "PENDING"
        _W.delete_task!(rt.store, id)
        @test next!(w) == ("end", Dict("status" => "NOT_FOUND"))
        @test eventually(() -> istaskdone(w.task))
        notify(go)
    end

    @testset "who may see it" begin
        go = Base.Event()
        id = submit_task("private", t -> wait(go), ana; runtime = rt)
        missing_task = read_stream(base, "ana::nothing-here"; user = "bob")
        foreign = read_stream(base, id; user = "bob")
        @test missing_task[1] == foreign[1] == 404
        @test missing_task[2].body == foreign[2].body
        names(r) = sort([lowercase(first(h)) for h in r.headers])
        @test names(missing_task[2]) == names(foreign[2])
        shared = submit_task("shared", t -> wait(go), ana; runtime = rt, watchers = [bob])
        @test eventually(() -> _W.get_task_info(rt.store, shared).status == RUNNING)
        w = watch(base, shared; user = "bob")
        @test next!(w)[2]["status"] == "RUNNING"
        notify(go)
        @test eventually(() -> istaskdone(w.task))
        @test final_state(rt, id)
        # The right event id opens nothing for somebody else.
        last_id = read_stream(base, id)[3][end][3]
        @test read_stream(base, id; user = "bob", headers = ["Last-Event-ID" => last_id])[1] == 404
    end

    @testset "HEAD is the head, and takes no place" begin
        go = Base.Event()
        id = submit_task("head", t -> wait(go), ana; runtime = rt)
        @test eventually(() -> places(rt) == 0)
        status, r, _ = read_stream(base, id; method = "HEAD")
        @test status == 200 && HTTP.header(r, "Content-Type") == "text/event-stream"
        @test places(rt) == 0
        @test read_stream(base, id; method = "HEAD", user = "bob")[1] == 404
        notify(go)
    end

    @testset "a client that leaves frees its place, and the task goes on" begin
        go, n = Base.Event(), Threads.Atomic{Int}(0)
        id = submit_task("left", function (t)
            while !go.set
                update_progress!(t, Threads.atomic_add!(n, 1) % 100)
                sleep(0.02)
            end
            return 1
        end, ana; runtime = rt)
        w = watch(base, id)
        next!(w)
        @test places(rt) == 1
        w.stop[] = true
        @test eventually(() -> places(rt) == 0)
        before = n[]
        @test eventually(() -> n[] > before)
        notify(go)
        @test final_state(rt, id)
        @test _W.get_task_info(rt.store, id).status == COMPLETED
    end
end
shutdown!(rt)
end

@testitem "Workers -- task_events: places, shutdown, a failing store and the stored error (#11)" tags=[:core, :workers, :network] setup=[NitroCommon, TaskEvents, SharedClaimStore] begin
using Test, HTTP, Nitro, Nitro.Workers
const _W = Nitro.Workers

@testset "past the limit a 503, and a freed place serves the next" begin
    @test_throws ArgumentError WorkerRuntime(InMemoryWorkerStore(); max_task_streams = -1)
    rt = WorkerRuntime(InMemoryWorkerStore(); max_task_streams = 1)
    go = Base.Event()
    id = submit_task("a", t -> wait(go), ana; runtime = rt)
    with_server(events_app(rt), get_free_port()) do base
        w = watch(base, id)
        next!(w)
        status, r, _ = read_stream(base, id)
        @test status == 503 && HTTP.header(r, "Retry-After") == "5"
        @test read_stream(base, id; user = "bob")[1] == 404       # and it says nothing about the task
        @test places(rt) == 1
        notify(go)
        @test eventually(() -> istaskdone(w.task) && places(rt) == 0)
        @test read_stream(base, id)[1] == 200
    end
    shutdown!(rt)
end

@testset "one owner's limit is a 429, and takes nothing from anybody else" begin
    @test_throws ArgumentError WorkerRuntime(InMemoryWorkerStore(); max_task_streams_per_owner = -1)
    @test WorkerRuntime(InMemoryWorkerStore()).max_task_streams_per_owner == 100
    rt = WorkerRuntime(InMemoryWorkerStore(); max_task_streams_per_owner = 2)
    owners = rt.task_streams.by_owner
    go, n = Base.Event(), Threads.Atomic{Int}(0)
    busy(t) = (while !go.set; update_progress!(t, Threads.atomic_add!(n, 1) % 100); sleep(0.02); end; 1)
    id = submit_task("a", busy, ana; runtime = rt, watchers = [bob])
    with_server(events_app(rt), get_free_port()) do base
        open_ = [watch(base, id) for _ in 1:2]
        foreach(next!, open_)
        status, r, _ = read_stream(base, id)
        @test status == 429 && HTTP.header(r, "Retry-After") == "5"
        @test !occursin("ana", String(copy(r.body))) && !occursin("bob", String(copy(r.body)))
        @test owners == Dict("ana" => 2) && places(rt) == 2       # the refusal took nothing
        @test read_stream(base, "bob::none"; user = "ana")[1] == 404
        other = watch(base, id; user = "bob")
        next!(other)
        @test owners == Dict("ana" => 2, "bob" => 1)
        # One that leaves makes room, for the same owner.
        open_[1].stop[] = true
        @test eventually(() -> get(owners, "ana", 0) == 1)
        again = watch(base, id)
        next!(again)

        # A client that opens and drops streams as fast as it can keeps none of them.
        foreach(w -> w.stop[] = true, (open_[2], other, again))
        @test eventually(() -> isempty(owners) && places(rt) == 0)
        @sync for _ in 1:4
            Threads.@spawn for _ in 1:10
                w = watch(base, id)
                w.stop[] = true
                wait(w.task)
            end
        end
        @test eventually(() -> isempty(owners) && places(rt) == 0)
        # The task's end gives them back too, and leaves no entry.
        w = watch(base, id)
        next!(w)
        notify(go)
        @test eventually(() -> istaskdone(w.task) && isempty(owners) && places(rt) == 0)
    end
    shutdown!(rt)
end

@testset "places: System has no limit of its own, and a start that fails keeps none" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); max_task_streams = 4, max_task_streams_per_owner = 1)
    take(who) = _W._take_stream_place!(rt, who)
    code(f) = try f(); 200 catch e; e.status end
    foreach(_ -> take(System()), 1:3)
    @test isempty(rt.task_streams.by_owner)
    @test_throws "did not start" _W._start_in_place(() -> error("did not start"), rt, ana)
    @test places(rt) == 3 && isempty(rt.task_streams.by_owner)
    take(ana)
    @test (code(() -> take(ana)), code(() -> take(bob)), code(() -> take(System()))) == (429, 503, 503)
    @test places(rt) == 4 && rt.task_streams.by_owner == Dict("ana" => 1)
    _W._free_stream_place!(rt, ana)
    @test places(rt) == 3 && isempty(rt.task_streams.by_owner)

    free = WorkerRuntime(InMemoryWorkerStore(); max_task_streams_per_owner = nothing)
    foreach(_ -> _W._take_stream_place!(free, ana), 1:200)
    @test free.task_streams.by_owner == Dict("ana" => 200)
end

@testset "terminate ends a stream at once, with no end event" begin
    rt = WorkerRuntime(InMemoryWorkerStore())
    go = Base.Event()
    id = submit_task("a", t -> wait(go), ana; runtime = rt)
    w, took = with_server(events_app(rt), get_free_port()) do base
        w = watch(base, id)
        next!(w)
        app_stop = time()
        return w, app_stop
    end
    @test time() - took < 5                                        # `shutdown_timeout` is 10 there
    @test eventually(() -> istaskdone(w.task) && places(rt) == 0)
    @test all(e -> e[1] == "task", [take!(w.seen) for _ in 1:Base.n_avail(w.seen)])
    notify(go)
    shutdown!(rt)
end

@testset "a store that fails ends the stream, with one line and no text" begin
    store = SharedStore()
    rt = WorkerRuntime(store; queues = ["q"])
    go = Base.Event()
    submit_queued_task("q", "holds", t -> wait(go), ana; runtime = rt)
    id = submit_queued_task("q", "a", t -> 1, ana; runtime = rt)
    sink = Test.TestLogger()
    old = Base.CoreLogging.global_logger(sink)
    try
        with_server(events_app(rt), get_free_port()) do base
            w = watch(base, id)
            next!(w)
            store.read_hook[] = i -> error("stored secret of $i")
            @test eventually(() -> istaskdone(w.task) && places(rt) == 0)
            store.read_hook[] = nothing
            @test !isready(w.seen)
        end
    finally
        Base.CoreLogging.global_logger(old)
    end
    lines = [l for l in sink.logs if occursin("task stream", l.message)]
    @test length(lines) == 1
    @test lines[1].kwargs[:exception_type] === :ErrorException
    @test !any(l -> occursin("stored secret", string(l.message, l.kwargs)), sink.logs)
    notify(go)
    shutdown!(rt)
end

@testset "include_error sends the stored text, on end" begin
    rt = WorkerRuntime(InMemoryWorkerStore())
    id = submit_task("a", t -> error("line one\nline two"), ana; runtime = rt)
    @test final_state(rt, id)
    with_server(events_app(rt; include_error = true), get_free_port()) do base
        _, _, seen = read_stream(base, id)
        @test !haskey(seen[1][2], "error")
        @test occursin("line one\nline two", seen[end][2]["error"])
    end
end

@testset "an app with no runtime" begin
    app = App()
    ask(req::Request) = Workers.task_events(app, req, "ana::x", ana)
    urlpatterns(app, "", path("/t", ask))
    @test internalrequest(app, Request("GET", "/t")).status == 503
end

# `register_job!` is the one exception: its first argument is the job, for the `do` block.
@testset "every Workers function that takes an app takes it first" begin
    misplaced = Symbol[]
    for name in names(Workers)
        f = getfield(Workers, name)
        f isa Function && name !== :register_job! || continue
        for m in methods(f)
            at = findfirst(==(App), collect(Base.unwrap_unionall(m.sig).parameters))
            at in (nothing, 2) || push!(misplaced, name)
        end
    end
    @test isempty(misplaced)
end
end

@testitem "Workers -- task_events: silence, an unread stream and what a view is made of (#11)" tags=[:core, :workers] setup=[NitroCommon, TaskEvents] begin
using Test, Nitro, Nitro.Workers
using Nitro.Workers: _stream_task, _view_task, get_task_state, TaskInfo, replace_task!
const _W = Nitro.Workers

store = InMemoryWorkerStore()
rt = WorkerRuntime(store)
t = TaskInfo("ana::a")
replace_task!(store, t.id, t)
stream() = Res.sse(Request("GET", "/")).body::Nitro.Res.SSEStream

@testset "a comment after a silence, and a leaver is noticed" begin
    events = stream()
    producer = Threads.@spawn _stream_task(events, rt, ana, "ana::a", _view_task(rt, ana, "ana::a"), false;
                                           ping_seconds = 0.5, unread_seconds = 60.0)
    text = ""
    @test eventually(() -> (bytesavailable(events.bytes.buffer) > 0 && (text *= String(readavailable(events.bytes.buffer))); count(": ping\n\n", text) >= 2))
    # One `task`, then only comments: nothing changed.
    @test count("event: task", text) == 1
    @test startswith(text, "event: task\ndata: {\"status\":\"PENDING\",\"progress\":0.0}\n\n")
    close(events)
    @test eventually(() -> istaskdone(producer))
end

@testset "a stream nobody reads ends by itself" begin
    events = stream()
    producer = Threads.@spawn _stream_task(events, rt, ana, "ana::a", _view_task(rt, ana, "ana::a"), false;
                                           ping_seconds = 60.0, unread_seconds = 2.0)
    @test eventually(() -> istaskdone(producer))
    @test !istaskfailed(producer)
end

@testset "a run's grant does not open its successor" begin
    # Bob was granted the run still executing here. Ana's re-run of the key is not shared with him.
    old = record("ana::b", ["ana", "bob"])
    old.status = CANCELLED
    @test _W.register_run!(rt, old.id, old, current_task())
    replace_task!(store, old.id, record("ana::b", ["ana"]))
    @test _view_task(rt, bob, "ana::b") === nothing
    @test _view_task(rt, ana, "ana::b").state.status == PENDING
    _W._deregister_run!(rt, old)
end

@testset "a grant made in another process shows the live progress" begin
    # The run executes here, and only the stored record knows about bob.
    live = record("ana::c", ["ana"])
    live.status = RUNNING
    update_progress!(live, 60)
    @test _W.register_run!(rt, live.id, live, current_task())
    stored = record("ana::c", ["ana", "bob"])
    stored.status, stored.run_id = RUNNING, live.run_id
    replace_task!(store, stored.id, stored)
    # `replace_task!` on the store leaves the runtime's handles alone.
    @test _W.get_active_task_info(rt, "ana::c") === live
    view = _view_task(rt, bob, "ana::c")
    @test view.state.progress == 60.0 && !view.live
    @test _view_task(rt, ana, "ana::c").live
    _W._deregister_run!(rt, live)
end

@testset "types" begin
    @test isconcretetype(_W.TaskState)
    @test Base.infer_return_type(_view_task, (typeof(rt), Owner, String)) === Union{Nothing, _W._TaskView}
end
end

@testitem "Workers -- get_task_state over each store, and task_events on SQLite (#11)" tags=[:extension, :pormg, :workers, :network] setup=[NitroCommon, TaskEvents, SharedClaimStore] begin
using Test, Dates, Nitro, Nitro.Workers, PormG, SQLite
using Nitro.Workers: get_task_state, TaskState, TaskInfo, replace_task!, claim_next!, renew_leases!, LeaseRenewal
const _W = Nitro.Workers

function check_state(store)
    @test get_task_state(store, "ana::x", ana) === nothing
    t = record("ana::x", ["ana", "bob"])
    t.status = FAILED
    t.error = "why"
    @atomic t.progress = 30.0
    replace_task!(store, t.id, t)
    want = TaskState((t.run_id, FAILED, 30.0, "why"))
    @test get_task_state(store, "ana::x", ana) == want
    @test get_task_state(store, "ana::x", bob) == want
    @test get_task_state(store, "ana::x", System()) == want
    @test get_task_state(store, "ana::x", Owner("eve")) === nothing
    replace_task!(store, "global", record("global", ["bob"]))
    @test get_task_state(store, "global", bob).status == PENDING
    @test get_task_state(store, "global", bob).error === nothing
    @test get_task_state(store, "global", ana) === nothing
end

key = "nitro_events_11"
file = joinpath(mktempdir(), "$key.sqlite")
PormG.register_connection(key, file; adapter = "SQLite", env = "test", change_data = true)
try
    store = pormg_nitro_worker(db_key = key)
    foreach(check_state, (InMemoryWorkerStore(), SharedStore(), store))

    db = SQLite.DB(file)
    run!(sql) = (SQLite.DBInterface.execute(db, sql); nothing)
    @testset "the result is not read, and a refusal decodes only the watchers" begin
        run!("UPDATE nitro_task SET result = '{not json' WHERE id = 'ana::x'")
        @test_throws Exception _W.get_task_info(store, "ana::x")
        @test get_task_state(store, "ana::x", ana).status == FAILED
        run!("UPDATE nitro_task SET status = 'NONSENSE' WHERE id = 'ana::x'")
        @test get_task_state(store, "ana::x", Owner("eve")) === nothing
        @test_throws "unknown task status" get_task_state(store, "ana::x", ana)
        # A watcher list that does not decode is no grant, and looks like a missing task.
        run!("UPDATE nitro_task SET watchers = '{not json' WHERE id = 'ana::x'")
        @test @test_logs((:warn, r"do not decode"), get_task_state(store, "ana::x", bob)) === nothing
    end

    @testset "to a stranger, a task whose watchers do not decode is a missing one" begin
        rt = WorkerRuntime(store)
        shared = record("ana::broken", ["ana", "bob"])
        replace_task!(store, shared.id, shared)
        ask(id, who) = get_task_status(id, who; runtime = rt)
        @test ask(shared.id, bob)[:status] == "PENDING"
        run!("UPDATE nitro_task SET watchers = '{S3NT1NEL' WHERE id = 'ana::broken'")
        logger = Test.TestLogger()
        Base.CoreLogging.with_logger(logger) do
            for who in (bob, Owner("eve"))
                @test ask(shared.id, who) == ask("ana::none", who)
                @test cancel_task(shared.id, who; runtime = rt) == cancel_task("ana::none", who; runtime = rt)
            end
        end
        @test length(logger.logs) == 4 && all(l -> l.kwargs[:task_id] == shared.id, logger.logs)
        @test !any(l -> occursin("S3NT1NEL", string(l.message, l.kwargs)), logger.logs)
        # The owner and `System()` read the whole record, which still says that it is damaged.
        Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
            @test_throws Exception ask(shared.id, ana)
            @test_throws Exception ask(shared.id, System())
        end
        # A read that fails is not a "no".
        run!("ALTER TABLE nitro_task RENAME TO nitro_task_gone")
        Base.CoreLogging.with_logger(() -> (@test_throws Exception ask(shared.id, bob)), Base.CoreLogging.NullLogger())
        run!("ALTER TABLE nitro_task_gone RENAME TO nitro_task")
    end

    rt = WorkerRuntime(store)
    with_server(events_app(rt), get_free_port()) do base
        # What a consumer process does to the row, step by step.
        replace_task!(store, "ana::ext", TaskInfo("ana::ext"; queue_name = "heavy", external = true, job_name = "j", job_args = "{}"))
        w = watch(base, "ana::ext")
        @test next!(w) == ("task", Dict("status" => "PENDING", "progress" => 0.0))
        run = claim_next!(store, "heavy", "c1"; lease_seconds = 60)
        @test next!(w) == ("task", Dict("status" => "RUNNING", "progress" => 0.0))
        renew_leases!(store, "c1", [LeaseRenewal((run.id, run.run_id, 55.0))]; lease_seconds = 60)
        @test next!(w) == ("task", Dict("status" => "RUNNING", "progress" => 55.0))
        @test _W.try_transition!(store, run.id, (RUNNING,), COMPLETED; run_id = run.run_id, progress = 100.0, result = 1)
        @test next!(w) == ("task", Dict("status" => "COMPLETED", "progress" => 100.0))
        @test next!(w) == ("end", Dict("status" => "COMPLETED"))
        @test eventually(() -> istaskdone(w.task) && places(rt) == 0)

        # A run in this process, on a store that keeps no live object: the progress comes from memory.
        go = Base.Event()
        id = submit_task("here", t -> (update_progress!(t, 25); wait(go); 1), ana; runtime = rt)
        @test eventually(() -> (l = _W.get_active_task_info(rt, id); l !== nothing && l.progress == 25))
        w = watch(base, id)
        @test next!(w) == ("task", Dict("status" => "RUNNING", "progress" => 25.0))
        notify(go)
        @test eventually(() -> istaskdone(w.task))
        last_id = read_stream(base, id)[3][end][3]
        @test read_stream(base, id; headers = ["Last-Event-ID" => last_id])[1] == 204
        @test read_stream(base, id; user = "bob")[1] == 404
    end
    shutdown!(rt)
finally
    PormG.close_pool!(key)
    delete!(PormG.config, key)
end
end
