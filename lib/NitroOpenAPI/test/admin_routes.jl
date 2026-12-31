# Nitro's own admin routes (#1230): described whole, and each real answer compared with its declaration.
# Included by `runtests.jl`.
module AdminRoutes
using Test, Nitro, Nitro.Workers, NitroOpenAPI
import ..report_of, ..doc_of

@testset "Workers.admin_routes" begin
    for (include_result, include_ids) in ((false, false), (true, true))
        app = App()
        rt = WorkerRuntime(InMemoryWorkerStore(); queues = ["q" => 1, "idle" => 2])
        Workers.install!(app, rt)
        urlpatterns(app, "/admin", Workers.admin_routes(app; unguarded = true, include_result, include_ids))
        gate = Channel{Nothing}(4)
        try
            @test report_of(app) == String[]
            doc = doc_of(app)
            operations = [op for path in values(doc["paths"]) for op in values(path)]
            @test Set(op["operationId"] for op in operations) ==
                  Set("workers-admin-" .* ["tasks", "task", "task-cancel", "queues", "queue"])
            @test all(op -> haskey(op["responses"]["200"], "content"), operations)

            done = submit_task("done", () -> Dict("rows" => [1, 2]), Owner("ana"); runtime = rt)
            failed = submit_task("failed", () -> error("no"), Owner("ana"); runtime = rt)
            running = submit_queued_task("q", "running", () -> take!(gate), Owner("ana"); runtime = rt)
            waiting = submit_queued_task("q", "waiting", () -> take!(gate), Owner("ana"); runtime = rt)
            status(id) = get_task_status(id, System(); runtime = rt)[:status]
            @test timedwait(() -> (status(done), status(failed), status(running)) == ("COMPLETED", "FAILED", "RUNNING"), 30) === :ok

            differences(name, method, target) = NitroOpenAPI.response_mismatches(app, "workers-admin-$name",
                internalrequest(app, Request(method, "/admin" * target)))
            id(task) = replace(task, ":" => "%3A")
            for (name, target) in (("tasks", "/tasks"), ("tasks", "/tasks?limit=2"), ("tasks", "/tasks?recent=true"),
                                   ("tasks", "/tasks?status=CANCELLED"), ("queues", "/queues"), ("queue", "/queues/q"),
                                   ("queue", "/queues/idle"), (("task", "/tasks/" * id(t)) for t in (done, failed, running, waiting))...)
                @test differences(name, "GET", target) == String[]
            end
            @test differences("task-cancel", "POST", "/tasks/$(id(waiting))/cancel") == String[]
            @test differences("task", "GET", "/tasks/$(id(waiting))") == String[]      # cancelled before it started
            # The extra fields are declared only when they are sent.
            schema(name) = only(op for op in operations if op["operationId"] == "workers-admin-$name")["responses"]["200"]["content"]["application/json"]["schema"]
            @test haskey(schema("task")["properties"], "result") == include_result
            @test haskey(schema("queue")["properties"], "pending_ids") == include_ids
        finally
            foreach(_ -> put!(gate, nothing), 1:2)
            shutdown!(rt; drain_timeout = 5)
        end
    end
end
end
