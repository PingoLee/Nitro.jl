# Workers.admin_routes (#1100): the routes, what they show and refuse, and who reaches them. One body
# runs over the in-memory store and over PormG on a SQLite file.
@testsetup module AdminRoutes

using Test, Nitro, Nitro.Workers
import URIs

export admin_app, ask, ask_json, check_admin_routes, SENTINEL, settle, guard

const SENTINEL = "S3NT1NEL"

# Lets a request in with the operator's header; the operator's layer runs before it, as BearerAuth's would.
guard(handler) = function (req::Request)
    Nitro.header(req, "X-Operator", "") == "yes" || return Response(403, "no")
    return handler(req)
end

settle(f; timeout = 20.0) = timedwait(f, timeout; pollint = 0.01) === :ok

ask(app, method, target; operator = true) =
    internalrequest(app, Request(method, target, operator ? ["X-Operator" => "yes"] : Pair{String, String}[]))
function ask_json(app, method, target)
    r = ask(app, method, target)
    return r.status, Nitro.json(r)
end

function admin_app(runtime; app = App(), kw...)
    Workers.install!(app, runtime)
    urlpatterns(app, "", include_routes("/admin", Workers.admin_routes(app; middleware = [guard], kw...)))
    return app
end

function check_admin_routes(store)
    rt = WorkerRuntime(store; queues = ["q" => 1, "idle" => 3])
    app = admin_app(rt)
    full = admin_app(rt; app = App(), include_result = true, include_ids = true)
    gate = Channel{Nothing}(8)
    try
        done = submit_task("report", () -> Dict("secret" => SENTINEL), Owner("alice"); runtime = rt)
        failed = submit_task("broken", () -> error("why it broke"), Owner("bob"); runtime = rt)
        status(id) = get_task_status(id, System(); runtime = rt)[:status]
        @test settle(() -> status(done) == "COMPLETED" && status(failed) == "FAILED")
        running = submit_queued_task("q", "first", () -> take!(gate), Owner("alice"); runtime = rt)
        waiting = submit_queued_task("q", "second", () -> take!(gate), Owner("bob"); runtime = rt)
        @test settle(() -> status(running) == "RUNNING")

        @testset "one task" begin
            code, t = ask_json(app, "GET", "/admin/tasks/" * URIs.escapeuri(done))
            @test code == 200
            @test Set(keys(t)) == Set(["id", "owner", "status", "progress", "queue_name", "created_at",
                                       "started_at", "completed_at", "error"])
            @test (t["id"], t["owner"], t["status"]) == ("alice::report", "alice", "COMPLETED")
            @test !occursin(SENTINEL, text(ask(app, "GET", "/admin/tasks/" * URIs.escapeuri(done))))
            _, t = ask_json(full, "GET", "/admin/tasks/" * URIs.escapeuri(done))
            @test t["result"]["secret"] == SENTINEL
            _, t = ask_json(app, "GET", "/admin/tasks/" * URIs.escapeuri(failed))
            @test occursin("why it broke", t["error"])
            @test first(ask_json(app, "GET", "/admin/tasks/nobody%3A%3Anothing")) == 404
        end

        @testset "the list" begin
            for a in (app, full)
                code, page = ask_json(a, "GET", "/admin/tasks")
                @test code == 200 && page["next"] === nothing && length(page["tasks"]) == 4
                @test all(t -> Set(keys(t)) == Set(["id", "owner", "status", "progress", "queue_name",
                                                    "created_at", "started_at"]), page["tasks"])
            end
            raw = text(ask(full, "GET", "/admin/tasks"))
            @test !occursin(SENTINEL, raw) && !occursin("why it broke", raw)
            _, page = ask_json(app, "GET", "/admin/tasks?status=PENDING")
            @test [t["id"] for t in page["tasks"]] == [waiting]
            # Every task once, in pages.
            seen, after, pages = String[], "", 0
            while pages < 10
                _, page = ask_json(app, "GET", "/admin/tasks?limit=3" * (isempty(after) ? "" : "&after=" * URIs.escapeuri(after)))
                append!(seen, (t["id"] for t in page["tasks"])); pages += 1
                page["next"] === nothing && break
                after = page["next"]
            end
            @test pages == 2 && sort(seen) == sort([done, failed, running, waiting])
            for bad in ("limit=0", "limit=501", "limit=-1", "limit=abc", "limit=", "status=NOPE", "status=pending", "status=")
                @test first(ask_json(app, "GET", "/admin/tasks?$bad")) == 400
            end
            @test first(ask_json(app, "GET", "/admin/tasks?limit=500")) == 200
        end

        @testset "the most recent (#1230)" begin
            created = [done, failed, running, waiting]      # in the order of their submits
            _, page = ask_json(app, "GET", "/admin/tasks")
            at = Dict(t["id"] => t["created_at"] for t in page["tasks"])
            code, newest = ask_json(app, "GET", "/admin/tasks?recent=true")
            @test code == 200 && newest["next"] === nothing
            @test sort([t["id"] for t in newest["tasks"]]) == sort(created)
            @test issorted([at[t["id"]] for t in newest["tasks"]]; rev = true)
            # The two of the queue were submitted once the other two had ended.
            _, two = ask_json(app, "GET", "/admin/tasks?recent=true&limit=2")
            @test two["next"] === nothing && Set(t["id"] for t in two["tasks"]) == Set([running, waiting])
            @test keys(first(two["tasks"])) == keys(first(page["tasks"]))
            _, only_ = ask_json(app, "GET", "/admin/tasks?recent=true&status=FAILED")
            @test [t["id"] for t in only_["tasks"]] == [failed]
            code, refused = ask_json(app, "GET", "/admin/tasks?recent=true&after=x")
            @test code == 400 && occursin("after", refused["message"])
            for bad in ("recent=maybe", "recent=true&limit=0", "recent=true&limit=501", "recent=true&status=NOPE")
                @test first(ask_json(app, "GET", "/admin/tasks?$bad")) == 400
            end
            @test ask_json(app, "GET", "/admin/tasks?recent=false&after=$(URIs.escapeuri(done))")[1] == 200
        end

        @testset "the queues" begin
            code, s = ask_json(app, "GET", "/admin/queues")
            @test code == 200 && s["active_runs"] == 1 && s["abandoned_runs"] == 0
            @test [(q["queue"], q["concurrency"]) for q in s["queues"]] == [("idle", 3), ("q", 1)]
            code, q = ask_json(app, "GET", "/admin/queues/q")
            @test code == 200 && (q["running"], q["executing"], q["pending"], q["concurrency"]) == (true, 1, 1, 1)
            @test !occursin("::", text(ask(app, "GET", "/admin/queues/q")))
            _, q = ask_json(full, "GET", "/admin/queues/q")
            @test q["pending_ids"] == [waiting] && q["executing_ids"] == [running] && !q["ids_truncated"]
            # Declared, with nothing submitted to it yet: it exists.
            code, q = ask_json(app, "GET", "/admin/queues/idle")
            @test code == 200 && (q["running"], q["executing"], q["pending"], q["concurrency"]) == (false, 0, 0, 3)
            @test first(ask_json(app, "GET", "/admin/queues/nope")) == 404
        end

        @testset "cancel" begin
            cancel(id) = ask_json(app, "POST", "/admin/tasks/$(URIs.escapeuri(id))/cancel")
            @test cancel(waiting) == (200, Dict("id" => waiting, "status" => "CANCELLED"))
            @test status(waiting) == "CANCELLED"
            code, body = cancel(waiting)
            @test code == 409 && body["message"] == "Task already finished with status CANCELLED"
            @test first(cancel(done)) == 409 && status(done) == "COMPLETED"
            @test first(cancel("nobody::nothing")) == 404
            @test ask(app, "GET", "/admin/tasks/$(URIs.escapeuri(running))/cancel").status == 405
        end

        @testset "an id with characters a path must escape: $(repr(key))" for key in
                ("a/b", "a/cancel", "relatório", "50%", "a b+c", "a?b#c", "x::y")
            id = submit_task(key, () -> "x", Owner("ana"); runtime = rt)
            @test settle(() -> status(id) == "COMPLETED")
            code, t = ask_json(app, "GET", "/admin/tasks/" * URIs.escapeuri(id))
            @test code == 200 && t["id"] == id && t["owner"] == "ana"
            code, _ = ask_json(app, "POST", "/admin/tasks/$(URIs.escapeuri(id))/cancel")
            @test code == 409
        end
    finally
        foreach(_ -> put!(gate, nothing), 1:4)
        shutdown!(rt; drain_timeout = 5)
    end
end

end # module AdminRoutes

@testitem "Workers.admin_routes -- over the in-memory store (#1100)" tags=[:core, :workers, :security] setup=[NitroCommon, AdminRoutes] begin
check_admin_routes(Nitro.Workers.InMemoryWorkerStore())
end

@testitem "Workers.admin_routes -- over PormG on SQLite (#1100)" tags=[:extension, :pormg, :workers, :security] setup=[NitroCommon, AdminRoutes] begin
using Nitro, PormG, SQLite
key = "nitro_admin_routes_1100"
haskey(PormG.config, key) && error("test-only PormG connection key is already registered: $key")
PormG.register_connection(key, joinpath(mktempdir(), "$key.sqlite"); adapter = "SQLite", env = "test", change_data = true)
try
    check_admin_routes(pormg_nitro_worker(db_key = key))
finally
    PormG.Configuration.unregister_connection(key)
end
end

@testitem "Workers.admin_routes -- the guard, external queues, and what is logged (#1100)" tags=[:core, :workers, :security] setup=[NitroCommon, AdminRoutes, SharedClaimStore] begin
using Test
using Nitro, Nitro.Workers
using Nitro.Workers: declare_queues!, claim_next!

struct CrunchArgs
    secret::String
end

const TARGETS = (("GET", "/tasks"), ("GET", "/tasks/a%3A%3Ab"), ("POST", "/tasks/a%3A%3Ab/cancel"),
                 ("GET", "/queues"), ("GET", "/queues/q"))

@testset "a guard is required" begin
    app = App()
    for kw in ((;), (; middleware = []), (; middleware = nothing))
        e = try Workers.admin_routes(app; kw...); nothing catch e; e end
        @test e isa ArgumentError && occursin("middleware", e.msg) && occursin("unguarded = true", e.msg)
    end
    @test_throws ArgumentError Workers.admin_routes(app; middleware = [guard], unguarded = true)
    @test length(Workers.admin_routes(app; unguarded = true)) == 5
    @test all(r -> r.middleware == [guard], Workers.admin_routes(app; middleware = [guard]))
end

@testset "the names, and what each route declares (#1230)" begin
    routes(; kw...) = (app = App(); urlpatterns(app, "/a", Workers.admin_routes(app; unguarded = true, kw...)); app)
    names(app) = [r.name for r in Nitro.describe(app) if r.method != "HEAD"]
    wanted = ["tasks", "task", "task-cancel", "queues", "queue"]
    @test Set(names(routes())) == Set("workers-admin-" .* wanted)
    @test Set(names(routes(names = "ops"))) == Set("ops-" .* wanted)
    @test all(isnothing, names(routes(names = nothing)))
    @test_throws "empty `names`" routes(names = "")
    @test url(routes(), "workers-admin-task"; id = "ana::x") == "/a/tasks/ana%3A%3Ax"
    # Mounted twice, under one prefix and under two.
    app = routes()
    @test_throws "Duplicate route name" urlpatterns(app, "/b", Workers.admin_routes(app; unguarded = true))
    app = routes()
    urlpatterns(app, "/b", Workers.admin_routes(app; unguarded = true, names = "other"))
    @test length(unique(names(app))) == 10
    @test all(r -> length(r.returns) == 1 && first(first(r.returns)) == 200, Workers.admin_routes(App(); unguarded = true))
end

@testset "no route answers without it, however it is mounted" begin
    rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q"])
    layers = Any[guard]
    routes(app) = Workers.admin_routes(app; middleware = layers)
    mounts = (app -> urlpatterns(app, "", routes(app)),
              app -> urlpatterns(app, "/p", routes(app)),
              app -> urlpatterns(app, "", include_routes("/p", include_routes("", routes(app)); middleware = [h -> h])),
              app -> urlpatterns(app, "", include_routes("/p", Workers.admin_routes(app; unguarded = true); middleware = [guard])))
    for (i, mount) in enumerate(mounts)
        app = App()
        Workers.install!(app, rt)
        mount(app)
        empty!(layers); push!(layers, guard)
        prefix = i == 1 ? "" : "/p"
        for (method, target) in TARGETS, m in (method == "GET" ? ("GET", "HEAD") : (method,))
            r = ask(app, m, prefix * target; operator = false)
            @test r.status == 403 && !occursin("such", text(r))
            @test ask(app, m, prefix * target).status in (200, 404)
        end
    end
    # A list the app changes afterwards changes no route.
    app = App(); Workers.install!(app, rt)
    mine = Any[guard]
    declared = Workers.admin_routes(app; middleware = mine)
    empty!(mine)
    urlpatterns(app, "", declared)
    @test all(((m, t),) -> ask(app, m, t; operator = false).status == 403, TARGETS)
    reset_runtime!(rt)
end

@testset "without a runtime it is a 503, and error_response renders every error" begin
    app = App(error_response = (req, info) -> Res.json((; kind = info.kind, info.message); status = info.status))
    urlpatterns(app, "", Workers.admin_routes(app; middleware = [guard]))
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        @test all(((m, t),) -> ask_json(app, m, t) == (503, Dict("kind" => "worker_unavailable", "message" => "")), TARGETS)
    end
    Workers.install!(app, WorkerRuntime(InMemoryWorkerStore()))
    @test ask_json(app, "GET", "/tasks/x") == (404, Dict("kind" => "api_error", "message" => "no such task"))
end

@testset "an external queue" begin
    store = SharedStore()
    app = admin_app(WorkerRuntime(store); include_ids = true)
    register_job!((task_info, args) -> nothing, app, "crunch", CrunchArgs)
    declare_queues!(app, ["far" => External(on_lease_expiry = :fail, max_pending = 300)])
    ids = [submit_queued_task(app, "far", "k$(lpad(i, 3, '0'))", Job("crunch", CrunchArgs(SENTINEL)), Owner("u")) for i in 1:103]
    code, q = ask_json(app, "GET", "/admin/queues/far")
    @test code == 200 && q["external"] && !q["running"] && q["concurrency"] === nothing
    @test (q["pending"], q["executing"]) == (103, 0)
    # The list of ids is bounded and says when it was cut.
    @test length(q["pending_ids"]) == 100 && q["ids_truncated"]
    @test claim_next!(store, "far", "c1"; lease_seconds = 60) !== nothing
    _, q = ask_json(app, "GET", "/admin/queues/far")
    @test q["running"] && (q["pending"], q["executing"]) == (102, 1)
    @test ask_json(app, "GET", "/admin/queues")[2]["external_queues"] == ["far"]
    # A job's arguments are in the record and in no answer.
    @test !any(t -> occursin(SENTINEL, text(ask(app, "GET", t))), ("/admin/tasks", "/admin/tasks/u%3A%3Ak103", "/admin/queues/far"))
    @test first(ask_json(app, "POST", "/admin/tasks/u%3A%3Ak103/cancel")) == 200
end

@testset "nothing of a user is logged" begin
    rt = WorkerRuntime(InMemoryWorkerStore())
    app = admin_app(rt)
    id = submit_task(SENTINEL, () -> SENTINEL, Owner(SENTINEL); runtime = rt)
    @test settle(() -> get_task_status(id, System(); runtime = rt)[:status] == "COMPLETED")
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(logger) do
        for t in ("/admin/tasks", "/admin/tasks/$id", "/admin/tasks/$(id)x", "/admin/tasks?status=$SENTINEL", "/admin/queues/$SENTINEL")
            ask(app, "GET", t)
        end
        ask(app, "POST", "/admin/tasks/$id/cancel")
    end
    @test !any(l -> occursin(SENTINEL, string(l.message, sprint(show, l.kwargs))), logger.logs)
    for t in ("/admin/tasks/$(id)x", "/admin/tasks?status=$SENTINEL", "/admin/queues/$SENTINEL")
        @test !occursin(SENTINEL, text(ask(app, "GET", t)))      # an error never repeats the input
    end
    reset_runtime!(rt)
end
end

@testitem "Workers.admin_routes -- over a socket (#1100)" tags=[:workers, :network] setup=[NitroCommon, AdminRoutes] begin
using Test, HTTP
using Nitro, Nitro.Workers
import URIs

rt = WorkerRuntime(InMemoryWorkerStore())
app = admin_app(rt)
server = serve(app; port = 0, async = true, show_banner = false, access_log = nothing)
try
    base = "http://127.0.0.1:$(server.port)/admin/tasks/"
    get_(url, headers = ["X-Operator" => "yes"]) = HTTP.get(url, headers; retry = false, status_exception = false)
    for key in ("plain", "a/b", "relatório", "50%")
        id = submit_task(key, () -> "x", Owner("ana"); runtime = rt)
        r = get_(base * URIs.escapeuri(id))
        @test r.status == 200 && Nitro.json(Nitro.Response(200, r.body))["id"] == id
        @test get_(base * URIs.escapeuri(id), Pair{String, String}[]).status == 403
    end
    # What a proxy that decodes `%2F` sends: another path, so no route.
    @test get_(base * "ana%3A%3Aa/b").status == 404
finally
    terminate(app)
    reset_runtime!(rt)
end
end
