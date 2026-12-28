# The body of `test/extensions/pormg_worker_nul_tests.jl` (#1204), the same for every worker store. The item that includes
# it has `Test`, `Nitro` and `Nitro.Workers` loaded.

# Runs `f` and returns its value and every record logged at `Warn` or above.
function logged(f)
    logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
    value = Base.CoreLogging.with_logger(f, logger)
    return value, logger.logs
end
refusal(f) = try f(); nothing catch e; e end
text(r) = String(copy(Vector{UInt8}(r.body)))

# Every name with a NUL, over `store`: refused where it is made (`check_worker_refusals`), and absent where it is looked
# up, by a call (`check_worker_lookups`) or over HTTP (`check_worker_routes`).
function check_worker_refusals(store)
    runtime = WorkerRuntime(store; allow_undeclared_queues = true)
    bob = Owner("bob")

    @testset "refused where it is made, with nothing written and no value in the message" begin
        for make in (() -> Owner("S3CR3T\0"), () -> scoped_task_key("S3CR3T\0", bob),
                     () -> scoped_task_key("S3CR3T\0", bob; scope = :global),
                     () -> submit_task("S3CR3T\0", () -> 1, bob; runtime),
                     () -> submit_queued_task("q", "S3CR3T\0", () -> 1, bob; runtime),
                     () -> submit_queued_task("S3CR3T\0", "k", () -> 1, bob; runtime),
                     () -> WorkerRuntime(store; queues = ["S3CR3T\0"]),
                     () -> WorkerRuntime(store; queues = ["S3CR3T\0" => 2]),
                     () -> declare_queues!(App(), ["S3CR3T\0" => External(on_lease_expiry = :fail)]))
            err, logs = logged(() -> refusal(make))
            @test err isa ArgumentError && occursin("NUL", err.msg) && !occursin("S3CR3T", err.msg)
            @test isempty(logs)
        end
        @test isempty(get_all_tasks(System(); runtime)) && isempty(runtime.worker_queues)
    end

    shutdown!(runtime; drain_timeout = 0)
end

function check_worker_lookups(store)
    runtime = WorkerRuntime(store; allow_undeclared_queues = true)
    bob = Owner("bob")

    @testset "not found where it is looked up, with no query behind it" begin
        for id in ("bob::job\0x", "alice::job\0x", "\0"), who in (bob, System())
            (status, cancel), logs = logged(() -> (get_task_status(id, who; runtime), cancel_task(id, who; runtime)))
            @test status == cancel == get_task_status("bob::missing", who; runtime) && status[:status] == "NOT_FOUND"
            @test isempty(logs)
        end
        released, logs = logged(() -> release_task!("a\0b", System(); runtime))
        @test released[:status] == "NOT_FOUND" && isempty(logs)
        for name in ("q\0", "\0")
            queue, logs = logged(() -> get_queue_status(name, System(); runtime))
            @test queue == Dict{Symbol, Any}(:error => "Queue not found") && isempty(logs)
        end
    end

    @testset "a cursor is refused" begin
        for limit in (nothing, 5)
            err, logs = logged(() -> refusal(() -> get_all_tasks(System(); runtime, after = "S3CR3T\0", limit)))
            @test err isa ArgumentError && !occursin("S3CR3T", err.msg) && isempty(logs)
        end
    end
    shutdown!(runtime; drain_timeout = 0)
end

function check_worker_routes(store)
    app = App()
    runtime = WorkerRuntime(store; allow_undeclared_queues = true)
    Workers.install!(app, runtime)
    bob = Owner("bob")
    urlpatterns(app, "",
        path("/tasks/<str:id>/events", (req, id::String) -> Workers.task_events(app, req, id, bob); method = "GET"),
        path("/tasks/<str:id>", (req, id::String) -> Res.json(get_task_status(app, id, bob)); method = "GET"),
        path("/tasks/<str:id>/cancel", (req, id::String) -> Res.json(cancel_task(app, id, bob)); method = "POST"),
        include_routes("/admin", Workers.admin_routes(app; unguarded = true))...)
    ask(method, target) = internalrequest(app, Request(method, target))

    @testset "over HTTP: what a missing task answers" begin
        for (method, form) in (("GET", "/tasks/%s"), ("GET", "/tasks/%s/events"), ("POST", "/tasks/%s/cancel"),
                               ("GET", "/admin/tasks/%s"), ("POST", "/admin/tasks/%s/cancel"), ("GET", "/admin/queues/%s"))
            missing_one = ask(method, replace(form, "%s" => "bob%3A%3Amissing"))
            @test missing_one.status in (200, 404)
            for id in ("bob%3A%3Ajob%00x", "alice%3A%3Ajob%00x")
                answer, logs = logged(() -> ask(method, replace(form, "%s" => id)))
                @test (answer.status, text(answer)) == (missing_one.status, text(missing_one))
                @test isempty(logs)
            end
        end
    end

    @testset "a cursor is refused" begin
        page, logs = logged(() -> ask("GET", "/admin/tasks?after=S3CR3T%00x"))
        @test page.status == 400 && !occursin("S3CR3T", text(page)) && isempty(logs)
        @test ask("GET", "/admin/tasks?after=alice").status == 200
    end
    shutdown!(runtime; drain_timeout = 0)
end
