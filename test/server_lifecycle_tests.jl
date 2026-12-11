@testitem "Server lifecycle: bounded shutdown, serve guard, reuseaddr" tags=[:core, :network] setup=[NitroCommon] begin

using Test
using HTTP
using Sockets
using Nitro
using Nitro: path

# Almost every testset here runs on a *private* `App`, so it mutates no global
# router/server state. That also means the `test_end_expr` net in `test/runtests.jl` (which
# calls the global `Nitro.terminate()`) does NOT cover these servers — each testset cleans
# up in its own `finally`.
#
# The one exception is "a rejected serve() does not tear down the server it was protecting",
# which *must* use the global `Nitro.serve()`: the defect it guards lives in that wrapper's
# cleanup `finally` (`src/methods.jl`), which the context-taking `Nitro.Core.serve` has no
# equivalent of. It restores global state with `resetstate()` in its own `finally`.

"""
Register a route whose handler parks inside the stream until `release` is notified, so its
connection is pinned `ACTIVE`. HTTP 2.4 declares `_ConnState.HIJACKED` and never assigns it,
so this is exactly the shape that made the pre-#73 `terminate()` spin forever.
"""
function _pinning_context(entered::Base.Event, release::Base.Event)
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        # A `Res.stream` whose producer parks after its first chunk (a `STREAM` handler parked in the
        # raw stream until #1021 step 6): the response is being written, so the connection is busy.
        path("/hang", function(req)
            return Res.stream(; headers = ["Content-Type" => "text/plain"]) do body
                write(body, "open")
                notify(entered)
                wait(release)
            end
        end, method="GET"),
    ])
    return ctx
end

_serve(ctx, port; kw...) = Nitro.Core.serve(ctx; port, host=HOST, async=true,
                                            show_banner=false, show_errors=false,
                                            access_log=nothing, kw...)

# The same, with `kind`'s server in the listener's slot (#1021 step 3): `:serve` is HTTP.jl's,
# `:h1` Nitro's own HTTP/1.1 loop (`_serve_h1`). The testsets that take it run once per server
# from one body; the rest test what only HTTP.jl's server has (its fields, its contract rows) or what
# Nitro's loop has not yet (WebSockets are #1021 step 5; SSE, streamed files and `Res.stream` are
# written by the loop since steps 4 and 6).
_serve_k(kind, ctx, port; kw...) = core_serve_fn(kind)(ctx; port, host=HOST, async=true,
                                                       show_banner=false, show_errors=false,
                                                       access_log=nothing, kw...)
# The forced close, for either server: `HTTP.forceclose`, or the loop's own.
_force(srv) = Nitro.Core.AppContext._force_close(srv)

@testset "terminate() is bounded even with a connection pinned ACTIVE" begin
    entered, release = Base.Event(), Base.Event()
    ctx  = _pinning_context(entered, release)
    port = get_free_port()
    srv  = _serve(ctx, port)
    sock = nothing

    try
        # A raw socket, not HTTP.jl's client: no connection pool, no retry, no reconnect —
        # exactly one connection, held open, deterministically.
        sock = Sockets.connect(Sockets.localhost, port)
        write(sock, "GET /hang HTTP/1.1\r\nHost: $HOST\r\nConnection: keep-alive\r\n\r\n")
        flush(sock)
        wait(entered)   # the handler is inside the stream => its connection is ACTIVE

        # Run terminate on its own task and wait on the TASK, never inline: against an
        # unpatched `terminate()` this fails at 20s instead of wedging the whole suite.
        stopping = Threads.@spawn Nitro.Core.terminate(ctx; timeout = 1.0)

        # Liveness, not latency. 20s is ~20x the configured timeout, so this can only fail if
        # terminate() never returns. Do NOT tighten it into a stopwatch assertion — that buys
        # a flake on a loaded Windows/macOS runner.
        @test timedwait(() -> istaskdone(stopping), 20.0; pollint = 0.1) === :ok
        # `istaskdone` is also true for a task that DIED. Without this, the assertion above
        # passes vacuously against any build where terminate() throws immediately — which is
        # exactly what an unpatched Nitro does (no `timeout` kwarg => MethodError).
        @test !istaskfailed(stopping)
        @test !isopen(ctx.service)
        @test isnothing(ctx.service.server[])   # handle released, not left orphaned

        # The assertion that actually maps to the reported symptom: a stale process owning
        # the port. If the listener were still bound this would throw.
        probe = Sockets.listen(Sockets.localhost, port)
        close(probe)
    finally
        notify(release)
        isnothing(sock) || close(sock)
        # Survives even a regression in terminate() itself, so one failure here cannot
        # strand the port for every later test item.
        isnothing(srv) || HTTP.forceclose(srv)
    end
end

@testset "the forced path is actually taken, and warns" begin
    entered, release = Base.Event(), Base.Event()
    ctx  = _pinning_context(entered, release)
    port = get_free_port()
    srv  = _serve(ctx, port)
    sock = nothing

    try
        sock = Sockets.connect(Sockets.localhost, port)
        write(sock, "GET /hang HTTP/1.1\r\nHost: $HOST\r\nConnection: keep-alive\r\n\r\n")
        flush(sock)
        wait(entered)

        # Assert the escalation happened, not merely that we survived: without this, a
        # `terminate()` that silently dropped the graceful phase would still pass above.
        forced = nothing
        @test_logs (:warn, r"did not drain") match_mode=:any begin
            forced = Nitro.Core.AppContext._shutdown_server(srv; timeout = 0.2)
        end
        @test forced === false          # false == "had to be forced"
    finally
        notify(release)
        isnothing(sock) || close(sock)
        isnothing(srv) || HTTP.forceclose(srv)
        ctx.service.server[] = nothing
    end
end

@testset "a clean server drains gracefully instead of being forced ($kind)" for kind in SERVER_KINDS
    ctx  = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ok", (req) -> Res.send("ok"), method="GET"),
    ])
    port = get_free_port()
    srv  = _serve_k(kind, ctx, port)
    try
        @test HTTP.get("http://$HOST:$port/ok"; retry=false).status == 200
        # Nothing is pinned, so this must return `true` (drained on its own) and emit no
        # warning — the counterpart to the forced case above. `Base.CoreLogging.Warn` rather
        # than `Logging.Warn`: Logging is not a test dependency. No `match_mode=:any` here —
        # with zero patterns that reduces to `all(())` and asserts nothing at all.
        drained = @test_logs min_level=Base.CoreLogging.Warn Nitro.Core.AppContext._shutdown_server(srv; timeout = 5.0)
        @test drained === true
    finally
        isnothing(srv) || _force(srv)
        ctx.service.server[] = nothing
    end
end

@testset "serve() refuses to start over a live server ($kind)" for kind in SERVER_KINDS
    ctx  = Nitro.Core.App()
    port = get_free_port()
    srv  = _serve_k(kind, ctx, port)
    try
        @test_throws ArgumentError _serve_k(kind, ctx, get_free_port())
        @test ctx.service.server[].server === srv        # the live handle was NOT overwritten
        @test isopen(ctx.service)
        # Proves the guard sits *before* serve()'s context mutations. This is the assertion
        # that catches a later refactor moving it below them.
        @test ctx.service.external_url[] == "http://$HOST:$port"
    finally
        Nitro.Core.terminate(ctx)
    end

    @test isnothing(ctx.service.server[])          # close(::Service) released the handle
    srv2 = _serve_k(kind, ctx, get_free_port())            # a terminated context accepts a fresh serve
    try
        @test srv2 !== srv
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "a serve() during the drain window is refused until terminate() returns (#812)" begin
    # `HTTP.close` releases the listener up front, so `isopen(service)` goes false while the
    # drain is still running. A `serve()` used to be admitted there, and the old run's
    # `on_stopped` hooks then ran against the new run. The phase keeps it refused until the
    # whole teardown is over, and the refusal must leave the draining run untouched.
    entered, release = Base.Event(), Base.Event()
    ctx  = _pinning_context(entered, release)
    p1   = get_free_port()
    srvA = _serve(ctx, p1)
    sock, srvB = nothing, nothing

    try
        sock = Sockets.connect(Sockets.localhost, p1)
        write(sock, "GET /hang HTTP/1.1\r\nHost: $HOST\r\n\r\n")
        flush(sock)
        wait(entered)

        stopping = Threads.@spawn Nitro.Core.terminate(ctx; timeout = 2.0)
        # Wait for the listener to be released — that is the window's opening edge.
        @test timedwait(() -> !isopen(ctx.service), 10.0; pollint = 0.05) === :ok

        refusal = try
            _serve(ctx, get_free_port())
            nothing
        catch e
            e
        end
        @test refusal isa ArgumentError
        @test occursin("still stopping", sprint(showerror, refusal))
        # Self-verifying: assert we really are inside the window. Without this, a pathological
        # runner where the drain finished first would silently degrade to green-without-testing.
        @test !istaskdone(stopping)
        # A second `terminate` while the first is running is not a second teardown, and it does
        # not return before the first has finished either (#834): a caller that then serves, as
        # the refusal above tells it to, must not be refused again.
        second = Threads.@spawn Nitro.Core.terminate(ctx; timeout = 2.0)
        sleep(0.2)
        @test !istaskdone(second)
        @test !istaskdone(stopping)

        @test timedwait(() -> istaskdone(stopping), 20.0; pollint = 0.1) === :ok
        @test !istaskfailed(stopping)
        @test timedwait(() -> istaskdone(second), 10.0; pollint = 0.05) === :ok
        @test fetch(second) === nothing
        @test isnothing(ctx.service.server[])

        # Once `terminate` has returned, the same App serves again.
        srvB = _serve(ctx, get_free_port())
        @test ctx.service.server[].server === srvB
        @test isopen(ctx.service)
    finally
        notify(release)
        isnothing(sock) || close(sock)
        isnothing(srvB) || Nitro.Core.terminate(ctx; timeout = 2.0)
        isnothing(srvA) || HTTP.forceclose(srvA)
    end
end

@testset "concurrent terminate() calls run each teardown hook once, and all wait for it (#812, #834) ($kind)" for kind in SERVER_KINDS
    # The first `terminate` is held INSIDE its `on_shutdown`, where the listener is still open, so
    # the others run while it is mid-teardown. Under a guard on `isopen` they all got in and ran
    # every hook again (#812). The phase claim keeps them out of the teardown, and they wait for
    # the first to finish rather than returning at once (#834): returning while it was still
    # stopping let a caller's next `serve` be refused.
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ok", (req) -> Res.send("ok"), method = "GET"),
    ])
    in_shutdown, hold = Base.Event(), Base.Event()
    shutdowns, stoppeds = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
    lifecycle = Nitro.LifecycleMiddleware(middleware = identity,
        on_shutdown = () -> (Threads.atomic_add!(shutdowns, 1); notify(in_shutdown); wait(hold)),
        on_stopped  = () -> Threads.atomic_add!(stoppeds, 1))
    srv = _serve_k(kind, ctx, get_free_port(); middleware = [lifecycle])
    first_stop = nothing
    try
        first_stop = Threads.@spawn Nitro.Core.terminate(ctx; timeout = 1.0)
        wait(in_shutdown)
        @test isopen(ctx.service)                 # the window an `isopen` guard admitted
        others = [Threads.@spawn Nitro.Core.terminate(ctx; timeout = 1.0) for _ in 1:3]
        sleep(0.3)
        @test !any(istaskdone, others)            # they wait while the first is held
        @test shutdowns[] == 1
        notify(hold)
        @test timedwait(() -> istaskdone(first_stop), 20.0; pollint = 0.05) === :ok
        @test !istaskfailed(first_stop)
        @test timedwait(() -> all(istaskdone, others), 10.0; pollint = 0.05) === :ok
        @test !any(istaskfailed, others)
        @test (shutdowns[], stoppeds[]) == (1, 1)
        @test Nitro.Core.AppContext._idle(ctx.service)
    finally
        notify(hold)
        isnothing(first_stop) || wait(first_stop)
        isnothing(srv) || _force(srv)
    end
end

@testset "a serve() that fails to bind unwinds its hooks and leaves the App idle (#812, #799) ($kind)" for kind in SERVER_KINDS
    # The startup hooks run before the listener opens (#799), so by the time the bind fails each
    # has started, and each must get its `on_shutdown` and `on_stopped`. The App is then idle,
    # its serve-owned lifecycle unregistered, and a retry starts the list exactly once.
    ctx = Nitro.Core.App()
    started, shut, stopped_ = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
    lifecycle = Nitro.LifecycleMiddleware(middleware = identity,
        on_startup  = () -> Threads.atomic_add!(started, 1),
        on_shutdown = () -> Threads.atomic_add!(shut, 1),
        on_stopped  = () -> Threads.atomic_add!(stopped_, 1))
    held = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(held)[2])
    try
        # `reuseaddr = false`, so the held port refuses the bind on every platform.
        @test_throws Exception _serve_k(kind, ctx, port; middleware = [lifecycle], reuseaddr = false)
    finally
        close(held)
    end
    @test (started[], shut[], stopped_[]) == (1, 1, 1)
    @test Nitro.Core.AppContext._idle(ctx.service)
    @test !isopen(ctx.service)
    @test isempty(ctx.service.serve_lifecycle)
    @test ctx.service.external_url[] === nothing
    srv = _serve_k(kind, ctx, get_free_port(); middleware = [lifecycle])
    try
        @test started[] == 2
    finally
        Nitro.Core.terminate(ctx)
    end
    @test (shut[], stopped_[]) == (2, 2)
end

@testset "the port stays closed until every startup hook has returned (#799) ($kind)" for kind in SERVER_KINDS
    # A hook that blocks keeps the listener from opening: a connection is refused, the App is not
    # serving yet, and a second `serve` is refused as still starting. Once the hook returns, the
    # same port answers.
    entered, release = Base.Event(), Base.Event()
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ok", (req) -> Res.send("ok"), method = "GET"),
    ])
    hook = Nitro.LifecycleMiddleware(middleware = identity,
        on_startup = () -> (notify(entered); wait(release)))
    port = get_free_port()
    # `async = true` still returns only once the listener is up, so the call runs on a task.
    starting = Threads.@spawn _serve_k(kind, ctx, port; middleware = [hook])
    try
        wait(entered)
        @test !isopen(ctx.service)
        @test isnothing(ctx.service.server[])
        @test_throws Base.IOError Sockets.connect(Sockets.localhost, port)
        refusal = try
            _serve_k(kind, ctx, get_free_port())
            nothing
        catch e
            e
        end
        @test refusal isa ArgumentError
        @test occursin("already starting", sprint(showerror, refusal))

        notify(release)
        @test timedwait(() -> istaskdone(starting), 20.0; pollint = 0.05) === :ok
        @test !istaskfailed(starting)
        @test isopen(ctx.service)
        @test HTTP.get("http://$HOST:$port/ok"; retry = false).status == 200
    finally
        notify(release)
        wait(starting)
        Nitro.Core.terminate(ctx)
    end
end

@testset "terminate() while serve() is starting cancels the start and waits for it (#834) ($kind)" for kind in SERVER_KINDS
    # This used to be a no-op (#799 pinned it): the start then finished, opened the port and
    # served indefinitely, while the caller had a normal return. Now the start is cancelled, every
    # hook that ran gets its teardown, the port never opens, and `terminate` returns only once
    # the App is idle again, so a `serve` right after it is admitted.
    entered, release = Base.Event(), Base.Event()
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ok", (req) -> Res.send("ok"), method = "GET"),
    ])
    started, shut, stopped_ = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
    hook = Nitro.LifecycleMiddleware(middleware = identity,
        on_startup  = () -> (Threads.atomic_add!(started, 1); notify(entered); wait(release)),
        on_shutdown = () -> Threads.atomic_add!(shut, 1),
        on_stopped  = () -> Threads.atomic_add!(stopped_, 1))
    port = get_free_port()
    starting = Threads.@spawn _serve_k(kind, ctx, port; middleware = [hook])
    stopper = nothing
    try
        wait(entered)
        stopper = Threads.@spawn Nitro.Core.terminate(ctx)
        AC = Nitro.Core.AppContext
        @test timedwait(() -> AC._phase(ctx.service.phase[]) === AC.PHASE_CANCELLING, 10.0;
                        pollint = 0.01) === :ok
        @test !istaskdone(stopper)                # it waits for the start to unwind
        @test (shut[], stopped_[]) == (0, 0)
        # A `serve` is refused while the cancelled start unwinds, worded as a stop.
        refusal = try
            _serve_k(kind, ctx, get_free_port())
            nothing
        catch e
            e
        end
        @test refusal isa ArgumentError
        @test occursin("still stopping", sprint(showerror, refusal))

        notify(release)
        @test timedwait(() -> istaskdone(stopper), 20.0; pollint = 0.05) === :ok
        @test !istaskfailed(stopper)
        @test timedwait(() -> istaskdone(starting), 20.0; pollint = 0.05) === :ok
        @test !istaskfailed(starting)
        @test fetch(starting) === nothing         # the cancelled start's report
        @test (started[], shut[], stopped_[]) == (1, 1, 1)
        @test Nitro.Core.AppContext._idle(ctx.service)
        @test !isopen(ctx.service)
        @test isempty(ctx.service.serve_lifecycle)
        @test_throws Base.IOError Sockets.connect(Sockets.localhost, port)

        # Idle means servable: the same App comes up, and starts the list exactly once more.
        srv = _serve_k(kind, ctx, port; middleware = [hook])
        @test started[] == 2
        @test HTTP.get("http://$HOST:$port/ok"; retry = false).status == 200
    finally
        notify(release)
        wait(starting)
        isnothing(stopper) || wait(stopper)
        Nitro.Core.terminate(ctx)
    end
    @test (shut[], stopped_[]) == (2, 2)
end

@testset "a blocking serve() cancelled while starting returns nothing (#834) ($kind)" for kind in SERVER_KINDS
    # Through the public blocking wrapper, which also cleans up after its own run (#834 item 3):
    # its cleanup must find the cancelled run already over and stop nothing else.
    AC = Nitro.Core.AppContext
    entered, release = Base.Event(), Base.Event()
    ctx = Nitro.Core.App()
    hook = Nitro.LifecycleMiddleware(middleware = identity,
        on_startup = () -> (notify(entered); wait(release)))
    port = get_free_port()
    blocking = Threads.@spawn Nitro.serve(ctx; host = HOST, port,
                                          show_banner = false, access_log = nothing,
                                          middleware = [hook])
    try
        wait(entered)
        stopper = Threads.@spawn Nitro.terminate(ctx)
        # Released only once the cancel has landed, so the run cannot reach `SERVING` first and
        # let a plain stop pass for a cancel.
        @test timedwait(() -> AC._phase(ctx.service.phase[]) === AC.PHASE_CANCELLING, 10.0;
                        pollint = 0.01) === :ok
        notify(release)
        @test timedwait(() -> istaskdone(stopper) && istaskdone(blocking), 20.0;
                        pollint = 0.05) === :ok
        @test !istaskfailed(blocking)
        @test fetch(blocking) === nothing
        @test AC._idle(ctx.service)
        @test isnothing(ctx.service.server[])
        @test_throws Base.IOError Sockets.connect(Sockets.localhost, port)
    finally
        notify(release)
        timedwait(() -> istaskdone(blocking), 20.0)
        Nitro.terminate(ctx)
    end
end

@testset "a cancel that lands after the bind closes the listener and unwinds (#834) ($kind)" for kind in SERVER_KINDS
    # The window between the post-hooks check and the hand-over to `SERVING`. A plain `serve`
    # cannot reach it on demand, so this drives `startserver` through its `start` seam, with a
    # `start` that cancels the run and only then opens the listener, as a `terminate` landing
    # during the bind would. The hand-over's compare-and-swap must fail on `CANCELLING` rather
    # than overwrite it (a plain store did), and the listener it just opened must be closed.
    AC = Nitro.Core.AppContext
    ctx = Nitro.Core.App()
    started, shut, stopped_ = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
    hook = Nitro.LifecycleMiddleware(middleware = identity,
        on_startup  = () -> Threads.atomic_add!(started, 1),
        on_shutdown = () -> Threads.atomic_add!(shut, 1),
        on_stopped  = () -> Threads.atomic_add!(stopped_, 1))
    port = get_free_port()
    stopper = Ref{Task}()
    opened = Ref{Any}(nothing)
    cancel_then_bind = function (kwargs)
        stopper[] = Threads.@spawn Nitro.Core.terminate(ctx)
        @test timedwait(() -> AC._phase(ctx.service.phase[]) === AC.PHASE_CANCELLING, 10.0;
                        pollint = 0.01) === :ok
        opened[] = HTTP.listen!((stream) -> nothing, HOST, port; kwargs...)
        return opened[]
    end

    # What `serve` does up to `startserver`: claim the next run and register its lifecycle.
    idle = ctx.service.phase[]
    claim = Nitro.Core.StartClaim(AC._gen(idle) + 1, true)
    @test AC._claim_phase!(ctx.service, idle, AC._word(claim.gen, AC.PHASE_STARTING))
    Nitro.Core.register_serve_lifecycle!(ctx, [hook])
    returned = try
        Nitro.Core.startserver(ctx; host = HOST, port, async = true, kwargs = pairs((;)),
                               claim, start = cancel_then_bind)
    finally
        # Had `startserver` thrown before settling, the spawned `terminate` would stay parked on
        # the phase for the rest of the run: settle it here so the task always ends.
        AC._idle(ctx.service) || AC._settle_idle!(ctx.service, claim.gen)
    end
    @test returned === nothing
    @test opened[] isa HTTP.Server                # the bind really happened
    @test !isopen(opened[])                       # ... and its listener was closed
    @test timedwait(() -> istaskdone(stopper[]), 10.0; pollint = 0.05) === :ok
    @test !istaskfailed(stopper[])
    @test (started[], shut[], stopped_[]) == (1, 1, 1)
    @test AC._idle(ctx.service)
    @test AC._gen(ctx.service.phase[]) == claim.gen
    @test isnothing(ctx.service.server[])
    @test isempty(ctx.service.serve_lifecycle)
    @test !claim.owns
    @test_throws Base.IOError Sockets.connect(Sockets.localhost, port)
end

@testset "a start cancelled before its hooks run starts none of them (#834) ($kind)" for kind in SERVER_KINDS
    # A `terminate` landing between `serve`'s claim and `startserver` (while the pipeline is
    # built): the start sees the cancel on entry, starts no hook, and hands the App back to `IDLE`.
    AC = Nitro.Core.AppContext
    ctx = Nitro.Core.App()
    started, shut = Threads.Atomic{Int}(0), Threads.Atomic{Int}(0)
    hook = Nitro.LifecycleMiddleware(middleware = identity,
        on_startup  = () -> Threads.atomic_add!(started, 1),
        on_shutdown = () -> Threads.atomic_add!(shut, 1))
    idle = ctx.service.phase[]
    claim = Nitro.Core.StartClaim(AC._gen(idle) + 1, true)
    @test AC._claim_phase!(ctx.service, idle, AC._word(claim.gen, AC.PHASE_STARTING))
    Nitro.Core.register_serve_lifecycle!(ctx, [hook])
    stopper = Threads.@spawn Nitro.Core.terminate(ctx)
    @test timedwait(() -> AC._phase(ctx.service.phase[]) === AC.PHASE_CANCELLING, 10.0;
                    pollint = 0.01) === :ok
    bound = Ref(false)
    returned = try
        Nitro.Core.startserver(ctx; host = HOST, port = get_free_port(), async = true,
                               kwargs = pairs((;)), claim,
                               start = (kwargs) -> (bound[] = true; error("unreachable")))
    finally
        # Had `startserver` thrown before settling, the spawned `terminate` would stay parked on
        # the phase for the rest of the run: settle it here so the task always ends.
        AC._idle(ctx.service) || AC._settle_idle!(ctx.service, claim.gen)
    end
    @test returned === nothing
    @test !bound[]
    @test (started[], shut[]) == (0, 0)
    @test timedwait(() -> istaskdone(stopper), 10.0; pollint = 0.05) === :ok
    @test !istaskfailed(stopper)
    @test AC._idle(ctx.service)
    @test isempty(ctx.service.serve_lifecycle)
    @test !claim.owns
end

@testset "terminate() from inside a lifecycle hook never waits for its own run (#834) ($kind)" for kind in SERVER_KINDS
    # A `terminate` now waits for a start or a stop in progress, and from inside a hook the run it
    # would wait for is the one running that hook. Startup: the call cancels the start and returns
    # at once, and the start unwinds. Shutdown: the call finds the run stopping and returns.
    ctx = Nitro.Core.App()
    calls = Threads.Atomic{Int}(0)
    aborting = Nitro.LifecycleMiddleware(middleware = identity,
        on_startup = () -> (Nitro.Core.terminate(ctx); Threads.atomic_add!(calls, 1)))
    port = get_free_port()
    attempt = Threads.@spawn _serve_k(kind, ctx, port; middleware = [aborting])
    @test timedwait(() -> istaskdone(attempt), 20.0; pollint = 0.05) === :ok
    @test !istaskfailed(attempt)
    @test fetch(attempt) === nothing
    @test calls[] == 1
    @test Nitro.Core.AppContext._idle(ctx.service)
    @test !isopen(ctx.service)

    ctx2 = Nitro.Core.App()
    reentered = Threads.Atomic{Int}(0)
    reentrant = Nitro.LifecycleMiddleware(middleware = identity,
        on_shutdown = () -> (Nitro.Core.terminate(ctx2); Threads.atomic_add!(reentered, 1)))
    srv2 = _serve_k(kind, ctx2, get_free_port(); middleware = [reentrant])
    try
        stopping = Threads.@spawn Nitro.Core.terminate(ctx2; timeout = 1.0)
        @test timedwait(() -> istaskdone(stopping), 20.0; pollint = 0.05) === :ok
        @test !istaskfailed(stopping)
        @test reentered[] == 1
        @test Nitro.Core.AppContext._idle(ctx2.service)
    finally
        isopen(ctx2.service) && _force(srv2)
    end
end

@testset "a run's own cleanup never stops a later run (#834) ($kind)" for kind in SERVER_KINDS
    # `_terminate_run` is what the blocking wrappers and `startserver`'s blocking `finally` call:
    # it stops only the generation it was given. A stale one, from a run that is over, must leave
    # the App's current run serving.
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ok", (req) -> Res.send("ok"), method = "GET"),
    ])
    _serve_k(kind, ctx, get_free_port())
    old_gen = Nitro.Core.AppContext._gen(ctx.service.phase[])
    Nitro.Core.terminate(ctx)
    port = get_free_port()
    _serve_k(kind, ctx, port)
    try
        @test Nitro.Core.AppContext._gen(ctx.service.phase[]) == old_gen + 1
        @test Nitro.Core._terminate_run(ctx, old_gen) === nothing
        @test isopen(ctx.service)
        @test HTTP.get("http://$HOST:$port/ok"; retry = false).status == 200
        # A refused blocking `serve` claimed no run, so its cleanup stops nothing either.
        refused = Threads.@spawn Nitro.serve(ctx; host = HOST, port = get_free_port(),
                                             show_banner = false, access_log = nothing)
        @test timedwait(() -> istaskdone(refused), 20.0; pollint = 0.05) === :ok
        @test istaskfailed(refused)
        @test isopen(ctx.service)
        @test HTTP.get("http://$HOST:$port/ok"; retry = false).status == 200
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "a rejected serve() does not tear down the server it was protecting" begin
    # The blocking `serve()` wrapper cleans up in a `finally`. That `finally` also fires when
    # the already-serving guard rejects the call — so without a "did this call actually start
    # anything" flag, a rejected `serve()` terminates the healthy server whose existence was
    # the reason for the rejection, after telling the caller to terminate it themselves.
    port = get_free_port()
    Nitro.serve(port = port, host = HOST, async = true, show_banner = false, access_log = nothing)
    try
        @test isopen(Nitro.CONTEXT[].service)

        # `async=false` on purpose: that is the path carrying the cleanup `finally`. Run it on
        # a TASK, never inline — today the guard throws before anything binds, but if the guard
        # ever regresses this call reaches `startserver` and blocks in `wait()` forever, and
        # `--in-process` applies no per-item timeout -- while the watchdog's timeout would stop
        # the whole run, not just this item. Inline, a
        # regression would wedge the whole run and orphan a port-holding process — the very
        # #73 symptom. On a task it is a red test in 20 seconds.
        blocked = Threads.@spawn Nitro.serve(port = get_free_port(), host = HOST,
                                             async = false, show_banner = false,
                                             access_log = nothing)
        @test timedwait(() -> istaskdone(blocked), 20.0; pollint = 0.1) === :ok
        @test istaskfailed(blocked)
        rejection = try
            fetch(blocked)
            nothing
        catch e
            e isa TaskFailedException ? e.task.result : e
        end
        @test rejection isa ArgumentError
        # Distinguish the already-serving guard from `serve`'s other ArgumentErrors (an invalid
        # `revise`, a bad `shutdown_timeout`) — otherwise this passes on the wrong rejection.
        @test occursin("already serving", sprint(showerror, rejection))

        @test isopen(Nitro.CONTEXT[].service)          # still up
        @test !isnothing(Nitro.CONTEXT[].service.server[])
        @test HTTP.get("http://$HOST:$port/__nitro_probe__";
                       status_exception = false, retry = false).status == 404
    finally
        Nitro.terminate()
        Nitro.resetstate()
    end
end

@testset "an invalid shutdown_timeout is rejected at serve(), not at terminate() ($kind)" for kind in SERVER_KINDS
    # Validating only inside `_shutdown_server` would be far too late: the stored value is read
    # on every `terminate()`, so a bad one made `terminate()` throw *before* clearing the
    # handle — a running server that the normal API could never stop again.
    ctx = Nitro.Core.App()
    for bad in (-5, -0.001, NaN)
        @test_throws ArgumentError _serve_k(kind, ctx, get_free_port(); shutdown_timeout = bad)
        @test !isopen(ctx.service)              # nothing was started
        @test isnothing(ctx.service.server[])
    end

    # And a good one still round-trips onto the service.
    srv = _serve_k(kind, ctx, get_free_port(); shutdown_timeout = 2.5)
    try
        @test ctx.service.shutdown_timeout[] === 2.5
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "reuseaddr platform default (unit)" begin
    # The primary assertion: deterministic on all three platforms, no sockets, no flake.
    # On Windows SO_REUSEADDR lets a second process bind a port another is actively
    # listening on, so Nitro defaults it off there.
    @test Nitro.Core.preprocesskwargs(pairs((;)))[:reuseaddr] == !Sys.iswindows()
    @test Nitro.Core.preprocesskwargs(pairs((; reuseaddr = true)))[:reuseaddr]  === true
    @test Nitro.Core.preprocesskwargs(pairs((; reuseaddr = false)))[:reuseaddr] === false
end

@testset "the keywords serve hands listen! keep a concrete type (docs/design/juliac-trim.md §3)" begin
    # A `Dict{Symbol,Any}` here made the keyword call into `HTTP.listen!` one `juliac --trim`
    # cannot resolve. Each shape covers one branch: nothing passed, a default's `_ns` spelling
    # (the default is skipped), an explicit value (the default is overridden), and every
    # forwarded keyword at once. `@inferred` also shows the allowlist check (#963) folds: it works
    # on the key names, which are part of the type, so it leaves nothing behind at run time.
    for kw in (pairs((;)), pairs((; idle_timeout_ns = 5)),
               pairs((; reuseaddr = false, read_header_timeout = 0, read_timeout = 2.5)),
               pairs((; reuseaddr = true, read_header_timeout = 1, read_timeout = 2,
                        idle_timeout = 3, write_timeout = 4, allow_h2c = false)),
               pairs((; read_header_timeout_ns = 1, read_timeout_ns = 2, idle_timeout_ns = 3,
                        write_timeout_ns = 4)))
        @test isconcretetype(only(Base.return_types(Nitro.Core.preprocesskwargs, (typeof(kw),))))
        @test (@inferred Nitro.Core.preprocesskwargs(kw)) isa NamedTuple
    end
    got = Nitro.Core.preprocesskwargs(pairs((; idle_timeout_ns = 5, read_timeout = 2.5)))
    @test got.idle_timeout_ns === 5 && !haskey(got, :idle_timeout)   # no default beside `_ns`
    @test got.read_header_timeout == Nitro.Core.Constants.DEFAULT_READ_HEADER_TIMEOUT_SECONDS
    @test got.read_timeout === 2.5 && got.allow_h2c === false
    # A keyword off the list never reaches `listen!`, even through this function on its own.
    @test_throws ArgumentError Nitro.Core.preprocesskwargs(pairs((; parallel = true)))
end

@testset "serve refuses a keyword it does not own, before anything starts (#963)" begin
    # `serve` used to hand every keyword it did not know to `HTTP.listen!`, so each HTTP.jl minor
    # could widen it: 2.16's `invokelatest` was accepted, and changed behavior. Now only the
    # allowlist is forwarded. Each refusal must come at the call, with the `App` left exactly as
    # it was and no port bound, so the caller can fix the call and serve again.
    snapshot(ctx) = (ctx.service.phase[], ctx.service.server[], ctx.service.cookies[],
                     ctx.service.external_url[], ctx.service.prefix[], ctx.service.max_fields[],
                     ctx.service.shutdown_timeout[])
    hints = (invokelatest = "revise", queuesize = "no request queue", readtimeout = "read_timeout",
             made_up_option = "reuseaddr")
    for (name, hint) in pairs(hints)
        ctx = Nitro.Core.App()
        Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[path("/x", req -> "x")])
        before = snapshot(ctx)
        port = get_free_port()
        err = try
            _serve(ctx, port; NamedTuple{(name,)}((true,))...)
            nothing
        catch e
            e
        end
        try
            @test err isa ArgumentError
            msg = sprint(showerror, err)
            @test occursin("`$name`", msg)
            @test occursin(hint, msg)
            # Every forwarded keyword is listed, so the message is the whole answer.
            @test all(k -> occursin(String(k), msg), Nitro.Core._LISTEN_KWARGS)
            @test snapshot(ctx) == before
            @test !isopen(ctx.service)
            # The port was never bound: binding it ourselves succeeds.
            sock = Sockets.listen(Sockets.IPv4(HOST), port)
            close(sock)
            # And the App serves normally once the call is fixed.
            srv = _serve(ctx, port)
            @test isopen(srv)
        finally
            Nitro.Core.terminate(ctx)
        end
    end
end

@testset "every forwarded keyword reaches listen! (#963)" begin
    # The other half of the allowlist: what it admits still lands on the `HTTP.Server`, which
    # stores every timeout in nanoseconds.
    ctx = Nitro.Core.App()
    srv = _serve(ctx, get_free_port(); reuseaddr = false, read_header_timeout = 1,
                 read_timeout = 2, idle_timeout = 3, write_timeout = 4)
    try
        @test srv.reuseaddr === false
        @test srv.read_header_timeout_ns == 1_000_000_000
        @test srv.read_timeout_ns == 2_000_000_000
        @test srv.idle_timeout_ns == 3_000_000_000
        @test srv.write_timeout_ns == 4_000_000_000
    finally
        Nitro.Core.terminate(ctx)
    end
    ctx2 = Nitro.Core.App()
    srv2 = _serve(ctx2, get_free_port(); reuseaddr = true, read_header_timeout_ns = 5,
                  read_timeout_ns = 6, idle_timeout_ns = 7, write_timeout_ns = 8)
    try
        @test srv2.reuseaddr === true
        @test (srv2.read_header_timeout_ns, srv2.read_timeout_ns, srv2.idle_timeout_ns,
               srv2.write_timeout_ns) == (5, 6, 7, 8)
    finally
        Nitro.Core.terminate(ctx2)
    end
end

@testset "the keyword lists cover serve's whole signature (#963)" begin
    # `precompile_server` accepts what `serve` owns and refuses the rest through
    # `_SERVE_OWN_KWARGS`, a hand-kept copy of `serve`'s keywords. A keyword added to `serve` and
    # not to the copy would make `precompile_server` refuse a valid `serve` call; this fails first.
    # `serve`'s body, `_serve_with`, which both listeners share (#1021 step 3); `serve` itself only
    # forwards its keywords there.
    m = only(methods(Nitro.Core._serve_with, (Any, Nitro.Core.App)))
    declared = Set(filter(k -> !endswith(String(k), "..."), Base.kwarg_decl(m)))
    pipeline = (:middleware, :handler, :serialize, :catch_errors, :show_errors, :access_log,
                :access_log_query, :access_log_skip, :security_headers, :revise, :_won_run)
    @test declared == Set((Nitro.Core._SERVE_OWN_KWARGS..., pipeline...))
    @test isempty(intersect(Set(Nitro.Core._SERVE_OWN_KWARGS), Set(Nitro.Core._LISTEN_KWARGS)))
end

@testset "reuseaddr reaches the Server" begin
    ctx = Nitro.Core.App()
    srv = _serve(ctx, get_free_port())
    try
        @test srv.reuseaddr == !Sys.iswindows()
    finally
        Nitro.Core.terminate(ctx)
    end

    # These two cover a *clobbering* regression — `get!` becoming `setindex!`, which would
    # overwrite whatever the caller asked for — and prove the kwarg pathway end to end. They do
    # NOT catch removing the injection entirely: `reuseaddr` is not a named parameter of
    # `serve`, so an explicit value rides `kwargs...` through to `HTTP.listen!` whether or not
    # `preprocesskwargs` mentions it. The unit assertion above (`preprocesskwargs(pairs((;)))`)
    # is what fails on a revert; the end-to-end revert guard is the platform-default check on
    # the previous server, which only discriminates on Windows.
    ctx2 = Nitro.Core.App()
    srv2 = _serve(ctx2, get_free_port(); reuseaddr = false)
    try
        @test srv2.reuseaddr === false
    finally
        Nitro.Core.terminate(ctx2)
    end

    ctx3 = Nitro.Core.App()
    srv3 = _serve(ctx3, get_free_port(); reuseaddr = true)
    try
        @test srv3.reuseaddr === true      # an explicit value always wins over the platform default
    finally
        Nitro.Core.terminate(ctx3)
    end
end

@testset "serve() warnings name serve() (#149)" begin
    # Every record `serve()` logs, at every level. The old guards keyed on an `is_test()` that
    # never returned true, so these warnings reached production -- asserting on the captured
    # records is what shows what an operator reads.
    function serve_logs(; kw...)
        ctx = Nitro.Core.App()
        logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
        try
            Base.CoreLogging.with_logger(() -> _serve(ctx, get_free_port(); kw...), logger)
        finally
            Nitro.Core.terminate(ctx)
        end
        return logger.logs
    end
    mentions(logs, pat) = any(r -> occursin(pat, string(r.message)), logs)

    # `queuesize` used to be warned about and dropped; it is refused now (#963), before any
    # record is logged.
    @test_throws "`queuesize`" serve_logs(; queuesize = 100)

    # One thread is a valid deployment: nothing warns about it, on any thread count.
    logs = serve_logs()
    @test !mentions(logs, "thread available")
end

@testset "serve() logs the no-GC-target warning in prod only, even with the banner off (#299)" begin
    # The helper is unit-tested in test/util_tests.jl; this pins the CALL SITE — that `serve`
    # makes it, with `show_banner = false`, and passes it the real environment and target.
    function gc_warnings(env)
        ctx = Nitro.Core.App()
        logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
        try
            withenv("NITRO_ENV" => env, "GENIE_ENV" => nothing) do
                Base.CoreLogging.with_logger(() -> _serve(ctx, get_free_port()), logger)
            end
        finally
            Nitro.Core.terminate(ctx)
        end
        return filter(r -> occursin("no GC target", string(r.message)), logger.logs)
    end

    target = Nitro.Core._gc_target_bytes()
    unset = target !== nothing && !Nitro.Core._has_gc_target(target)
    # Whichever this process is — CI runners usually have no hint and no cgroup limit, a
    # container does — the prod result must agree with it, and dev never warns.
    @test length(gc_warnings("prod")) == (unset ? 1 : 0)
    @test isempty(gc_warnings("dev"))
end

@testset "serve() has no `parallel` keyword: passing one is refused, and binds nothing (#525)" begin
    # The per-request spawn is unconditional. No shim: the keyword used to fall through to HTTP.jl's
    # `listen!`, whose MethodError named it. Since #963 `serve` refuses it at the call itself, with
    # an `ArgumentError` that still names it, before the App is touched.
    ctx = Nitro.Core.App()
    port = get_free_port()
    try
        err = try
            _serve(ctx, port; parallel = false)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("`parallel`", sprint(showerror, err))
        @test ctx.service.server[] === nothing
        # The port is free again: a refused call leaves no listener behind.
        srv = _serve(ctx, port)
        @test ctx.service.server[].server === srv
    finally
        Nitro.Core.terminate(ctx)
    end
end

# ── Default server timeouts (#316) ──────────────────────────────────────────────────────────────

@testset "server timeout defaults (unit)" begin
    pk = Nitro.Core.preprocesskwargs
    d = pk(pairs((;)))
    @test d[:read_header_timeout] === Nitro.Core.DEFAULT_READ_HEADER_TIMEOUT_SECONDS
    @test d[:idle_timeout] === Nitro.Core.DEFAULT_IDLE_TIMEOUT_SECONDS
    # The values themselves (#531). The header deadline was 120 s while it doubled as the
    # keep-alive idle limit; since HTTP.jl 2.9 it bounds only an unfinished head, so it sits well
    # below the idle limit, which stays above a proxy pool's 60 s.
    @test Nitro.Core.DEFAULT_READ_HEADER_TIMEOUT_SECONDS == 15.0
    @test Nitro.Core.DEFAULT_IDLE_TIMEOUT_SECONDS == 120.0
    # The two that could cut a legitimate stream stay opt-in.
    @test !haskey(d, :read_timeout)
    @test !haskey(d, :write_timeout)

    # An explicit value wins, including the two spellings of "disabled".
    @test pk(pairs((; read_header_timeout = 5)))[:read_header_timeout] === 5
    @test pk(pairs((; idle_timeout = 0)))[:idle_timeout] === 0
    @test pk(pairs((; read_header_timeout = nothing)))[:read_header_timeout] === nothing

    # HTTP.jl throws when it gets both `X` and `X_ns`, so a caller's `_ns` spelling must suppress
    # the default rather than collide with it.
    ns = pk(pairs((; read_header_timeout_ns = 10^9, idle_timeout_ns = 0)))
    @test !haskey(ns, :read_header_timeout)
    @test !haskey(ns, :idle_timeout)
end

@testset "an invalid server timeout is rejected at serve(), before any mutation ($kind)" for kind in SERVER_KINDS
    ctx = Nitro.Core.App()
    # Every call below is one HTTP.jl's `listen!` would refuse — after `serve` had mutated the App.
    for kw in ((; read_header_timeout = -1), (; read_header_timeout = NaN),
               (; idle_timeout = Inf), (; read_timeout = true), (; write_timeout = "5"),
               (; read_header_timeout = 1e20), (; idle_timeout_ns = -1),
               (; read_timeout_ns = 1.5), (; write_timeout_ns = true),
               # `typemax(Int64)` ns, as seconds, rounds up to 2^63 ns: one past what fits.
               (; idle_timeout = typemax(Int64) / 1.0e9),
               # Past Int128 once scaled, and past Float64: still an ArgumentError, not InexactError.
               (; read_header_timeout = 1e30), (; write_timeout = big"1e400"),
               (; read_header_timeout_ns = typemax(UInt64)),
               # Two spellings of one timeout, each carrying a value.
               (; read_header_timeout = 5, read_header_timeout_ns = 10^9),
               (; readtimeout = 5, read_timeout = 5),
               (; readtimeout = 5, read_timeout_ns = 10^9))
        err = try
            _serve_k(kind, ctx, get_free_port(); kw...)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin(string(first(keys(kw))), sprint(showerror, err))
        @test !isopen(ctx.service)
        @test isnothing(ctx.service.external_url[])   # rejected before `serve` touched the App
    end

    # HTTP.jl's own reading of "both spellings": a seconds form of `nothing`, or an `_ns` form of
    # `0`, carries no value, so it combines with the other spelling freely.
    for kw in ((; read_header_timeout = nothing, read_header_timeout_ns = 10^9),
               (; idle_timeout = 5, idle_timeout_ns = 0))
        ok = Nitro.Core.App()
        _serve_k(kind, ok, get_free_port(); kw...)
        try
            @test isopen(ok.service)
        finally
            Nitro.Core.terminate(ok)
        end
    end
end

@testset "the timeout defaults reach the Server, and an explicit 0 disables them" begin
    ctx = Nitro.Core.App()
    srv = _serve(ctx, get_free_port())
    try
        @test srv.read_header_timeout_ns == round(Int64, 1e9 * Nitro.Core.DEFAULT_READ_HEADER_TIMEOUT_SECONDS)
        @test srv.idle_timeout_ns == round(Int64, 1e9 * Nitro.Core.DEFAULT_IDLE_TIMEOUT_SECONDS)
        @test srv.read_timeout_ns == 0
        @test srv.write_timeout_ns == 0
    finally
        Nitro.Core.terminate(ctx)
    end

    ctx2 = Nitro.Core.App()
    srv2 = _serve(ctx2, get_free_port(); read_header_timeout = 0, idle_timeout = nothing)
    try
        @test srv2.read_header_timeout_ns == 0
        @test srv2.idle_timeout_ns == 0
    finally
        Nitro.Core.terminate(ctx2)
    end
end

function _echo_context()
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/echo", req -> String(req.body); method = "POST"),
    ])
    return ctx
end

@testset "read_header_timeout bounds the head (Slowloris) ($kind)" for kind in SERVER_KINDS
    # A behavior pin, not a regression test: an explicit value was forwarded to HTTP.jl before
    # #316 too. It pins that the head bound still holds now that the deadline is released after
    # the head (HTTP.jl 2.9, JuliaWeb/HTTP.jl#1382; Nitro's own clear before that), which must never happen before
    # a head has been parsed.
    ctx = _echo_context()
    port = get_free_port()
    _serve_k(kind, ctx, port; read_header_timeout = 0.5)
    try
        t0 = time()
        reply = raw_exchange(port, ["GET /echo HTTP/1.1\r\nHost: $HOST\r\n"])   # never finished
        @test startswith(reply, "HTTP/1.1 408")
        @test time() - t0 < 10.0
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "on a fresh connection the header deadline runs from accept (#531) ($kind)" for kind in SERVER_KINDS
    # What `DEFAULT_READ_HEADER_TIMEOUT_SECONDS` documents: there is no idle wait before a
    # connection's first request, so a socket opened and left silent (a browser preconnect) is
    # answered 408 and closed at the header deadline, not held for `idle_timeout`. The idle limit
    # is set far above the header one so the two cannot be confused.
    ctx = _echo_context()
    port = get_free_port()
    _serve_k(kind, ctx, port; read_header_timeout = 2.0, idle_timeout = 60.0)
    try
        t0 = time()
        reply = raw_exchange(port, String[])   # connect, send nothing
        @test startswith(reply, "HTTP/1.1 408")
        @test time() - t0 < 30.0
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "read_header_timeout does not bound the body (Go semantics) ($kind)" for kind in SERVER_KINDS
    # The regression this cluster exists for. Through 2.8, HTTP.jl left the header deadline armed
    # through the body read when `read_timeout` was unset (JuliaWeb/HTTP.jl#1381), so a body that
    # finished after the header timeout was cut mid-read -- and surfaced as a 500, see the next
    # testset. Nitro cleared it itself until 2.9 did (JuliaWeb/HTTP.jl#1382); this is what proves 2.9 still does.
    #
    # The window is generous for the reason given in the keep-alive testset below (#483): the
    # connection task's first read, the head parse and HTTP's release of the header deadline
    # (`_set_read_deadline_for_body!`) must all land inside it, and 0.5 s races a loaded runner.
    ctx = _echo_context()
    port = get_free_port()
    _serve_k(kind, ctx, port; read_header_timeout = 2)
    try
        head = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 5\r\nConnection: close\r\n\r\n"
        reply = raw_exchange(port, [head, "hello"]; gap = 4)
        @test startswith(reply, "HTTP/1.1 200")
        @test endswith(reply, "hello")
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "an explicit read_timeout still bounds the body, and answers 408 rather than 500 ($kind)" for kind in SERVER_KINDS
    # `parallel_stream_handler` used to rethrow HTTP's `DeadlineExceededError` wrapped in a
    # `TaskFailedException`, which HTTP's stream path cannot classify, so it answered 500.
    ctx = _echo_context()
    port = get_free_port()
    _serve_k(kind, ctx, port; read_header_timeout = 0.5, read_timeout = 0.5)
    try
        # The head alone: the body never comes. Sending it late would write into a socket the
        # server has already closed, and on Windows the RST that draws discards the unread 408
        # from the client's receive buffer.
        head = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 5\r\nConnection: close\r\n\r\n"
        reply = raw_exchange(port, [head])
        @test startswith(reply, "HTTP/1.1 408")
    finally
        Nitro.Core.terminate(ctx)
    end
end

@testset "a malformed chunked body is answered 400, not 500 ($kind)" for kind in SERVER_KINDS
    # The same unwrapping, for a different HTTP.jl error: its chunk parser raises an error HTTP.jl
    # maps to 400, which the `TaskFailedException` wrapper used to turn into a 500.
    ctx = _echo_context()
    port = get_free_port()
    _serve_k(kind, ctx, port)
    try
        req = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nTransfer-Encoding: chunked\r\n" *
              "Connection: close\r\n\r\nzz\r\nhello\r\n0\r\n\r\n"
        @test startswith(raw_exchange(port, [req]), "HTTP/1.1 400")
    finally
        Nitro.Core.terminate(ctx)
    end
end

# ── The in-flight request cap (#298) ────────────────────────────────────────────────────────────

@testset "max_concurrent_requests is validated at serve(), before any mutation" begin
    ctx = Nitro.Core.App()
    for bad in (0, -1, true, 1.5, "2")
        err = try
            _serve(ctx, get_free_port(); max_concurrent_requests = bad)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("max_concurrent_requests", sprint(showerror, err))
        @test !isopen(ctx.service)
        @test isnothing(ctx.service.external_url[])
    end
    # A custom handler reads its own body, so Nitro cannot hold a slot around it.
    err = try
        _serve(ctx, get_free_port(); max_concurrent_requests = 4,
               handler = mw -> (stream -> nothing), max_body_bytes = nothing)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("custom `handler`", sprint(showerror, err))
    @test !isopen(ctx.service)
end

@testset "_is_streaming_body tells a cursor from a buffer" begin
    @test !Nitro.Core._is_streaming_body(HTTP.BytesBody(UInt8[1, 2]))
    @test !Nitro.Core._is_streaming_body(HTTP.EmptyBody())
    @test !Nitro.Core._is_streaming_body(UInt8[1, 2])
    @test !Nitro.Core._is_streaming_body("text")
    events = Nitro.Res.sse().body
    try
        @test Nitro.Core._is_streaming_body(events)
    finally
        close(events)
    end
end

@testset "only a streaming body with no length releases its slot early" begin
    sse = Nitro.Res.sse()
    try
        @test Nitro.Core._releases_slot_early(sse)
    finally
        close(sse.body)
    end
    @test !Nitro.Core._releases_slot_early(HTTP.Response(200, "buffered"))
    # A streamed file is a cursor with a Content-Length. Since #377 it is written live, one chunk
    # at a time, but it still keeps its slot until the last chunk is on the wire: a download is
    # bounded work, and the slot is what bounds how many open descriptors downloads can hold.
    path_ = tempname()
    write(path_, rand(UInt8, 1024))
    streamed = Nitro.Res.file(HTTP.Request("GET", "/f"), path_; stream = true)
    try
        @test Nitro.Core._is_streaming_body(streamed.body)
        @test !Nitro.Core._releases_slot_early(streamed)
    finally
        Nitro.Core._release_response_body!(streamed.body)
        rm(path_; force = true)
    end
end

@testset "_try_acquire_slot! never exceeds the limit and never over-counts" begin
    counter = Threads.Atomic{Int64}(0)
    @test Nitro.Core._try_acquire_slot!(counter, Int64(2))
    @test Nitro.Core._try_acquire_slot!(counter, Int64(2))
    @test !Nitro.Core._try_acquire_slot!(counter, Int64(2))
    @test counter[] == 2          # a refusal leaves the count where it was
    Threads.atomic_sub!(counter, Int64(1))
    @test Nitro.Core._try_acquire_slot!(counter, Int64(2))
end

"""
A context whose `/park` handler signals `entered` and then blocks until `release` is notified,
so one request can be held in flight on purpose. `/ok`, `/echo` and `/events` answer at once,
`/boom` throws inside the handler, and `/big` returns a 48 MiB buffered body.
"""
function _capacity_context(entered::Threads.Atomic{Bool}, release::Base.Event;
                           big_entered::Threads.Atomic{Bool} = Threads.Atomic{Bool}(false))
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        # More than a Linux or macOS loopback socket buffers, so a client that does not read it
        # leaves the server's write blocked. Built per request, so only the testset that asks
        # for it pays. `big_entered` says the handler — and so the slot — has been reached.
        path("/big", function(req)
            big_entered[] = true
            return HTTP.Response(200, fill(UInt8('x'), 48 * 1024 * 1024))
        end; method = "GET"),
        path("/park", function(req)
            entered[] = true
            wait(release)
            return "parked"
        end; method = "GET"),
        path("/ok", req -> "ok"; method = "GET"),
        path("/echo", req -> String(req.body); method = "POST"),
        path("/boom", req -> error("boom"); method = "GET"),
        path("/events", req -> Nitro.Res.sse() do events
            for i in 1:40
                isopen(events) || break
                write(events, Nitro.SSEEvent("tick-$i"))
                sleep(0.1)
            end
        end; method = "GET"),
    ])
    return ctx
end

_get(port, target) = raw_exchange(port, ["GET $target HTTP/1.1\r\nHost: $HOST\r\nConnection: close\r\n\r\n"])

@testset "over max_concurrent_requests: 503 + Retry-After, and the slot frees when the request ends ($kind)" for kind in SERVER_KINDS
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    ctx = _capacity_context(entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1)
    parked = nothing
    try
        parked = @async _get(port, "/park")
        @test timedwait(() -> entered[], 20.0; pollint = 0.02) === :ok

        refused = _get(port, "/ok")
        @test startswith(refused, "HTTP/1.1 503")
        @test occursin(r"\r\nRetry-After: 1\r\n"i, refused)
        @test occursin(r"\r\nConnection: close\r\n"i, refused)
        # A body sent with the refused request is not read into memory, and the refusal still
        # reaches the client rather than an RST (the swallow budget covers this small body).
        refused_post = raw_exchange(port, ["POST /echo HTTP/1.1\r\nHost: $HOST\r\n" *
            "Content-Length: 5\r\nConnection: close\r\n\r\nhello"])
        @test startswith(refused_post, "HTTP/1.1 503")

        notify(release)
        @test timedwait(() -> istaskdone(parked), 20.0; pollint = 0.02) === :ok
        @test startswith(fetch(parked), "HTTP/1.1 200")
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")   # the slot came back
    finally
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "a request that fails still gives its slot back ($kind)" for kind in SERVER_KINDS
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    ctx = _capacity_context(entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1)
    try
        # A handler error, caught and answered by the middleware chain.
        @test startswith(_get(port, "/boom"), "HTTP/1.1 500")
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")
        # An error that escapes `stream_handler` itself — HTTP.jl's chunk parser — so only the
        # outer `finally` can return the slot.
        bad = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nTransfer-Encoding: chunked\r\n" *
              "Connection: close\r\n\r\nzz\r\nhello\r\n0\r\n\r\n"
        @test startswith(raw_exchange(port, [bad]), "HTTP/1.1 400")
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")
        # And the 413 path, which returns from inside the permit's `try`. `Expect: 100-continue`
        # so the refusal does not wait to swallow a body this client never sends.
        big = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 999999999999\r\n" *
              "Expect: 100-continue\r\nConnection: close\r\n\r\n"
        @test startswith(raw_exchange(port, [big]), "HTTP/1.1 413")
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")
    finally
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "a refused 413 gives its slot back before the swallow (#894) ($kind)" for kind in SERVER_KINDS
    # A body over `max_body_bytes` is refused, and then up to 2 MiB of it is read and discarded for
    # up to 5 s BEFORE the 413 is written, so a client that writes before it reads gets the status
    # rather than a reset. That swallow keeps nothing, so it needs no slot. Unpatched, the refused
    # request held its slot through it: the `/ok` below was a 503, because a client that declares a
    # body and sends it slowly sits in the swallow, holding the only slot, before any auth runs.
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    ctx = _capacity_context(entered, release)
    port = get_free_port()
    # The server's tasks are spawned inside `with_logger`, so they inherit this logger. The debug
    # record `_reject_oversized_body!` writes is the synchronization point: `stream_handler` gives
    # the slot back before calling it, and the swallow runs after it. Read under the logger's lock.
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(() -> _serve_k(kind, ctx, port; max_concurrent_requests = 1,
                                              max_body_bytes = 1024), logger)
    refused(r) = r.level == Base.CoreLogging.Debug &&
                 r.message == "Request body exceeds max_body_bytes; refused with 413"
    records() = @lock logger.lock copy(logger.logs)
    sock = Sockets.connect(Sockets.localhost, port)
    try
        # Over the limit, under the swallow's own budget, and no `Expect`: the refusal reads the body
        # first. 100 of its 4096 bytes are sent, so the swallow waits for the rest.
        seen = IOBuffer()
        reader = @async try
            while true
                chunk = readavailable(sock)
                isempty(chunk) && break
                write(seen, chunk)
            end
            String(take!(seen))
        catch e
            String(take!(seen)) * read_failed(e)
        end
        yield()
        write(sock, "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 4096\r\n" *
                    "Connection: close\r\n\r\n" * repeat("a", 100))
        flush(sock)
        @test timedwait(() -> any(refused, records()), 20.0; pollint = 0.02) === :ok
        # The slot is free while the refusal is still swallowing (unpatched: a 503).
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")
        write(sock, repeat("a", 4096 - 100))
        flush(sock)
        @test timedwait(() -> istaskdone(reader), 20.0; pollint = 0.02) === :ok
        @test startswith(fetch(reader), "HTTP/1.1 413")
        # Released once: a second release from the `finally` would have let the count go negative,
        # and a count below zero would admit two requests at once under a cap of one.
        parked = @async _get(port, "/park")
        @test timedwait(() -> entered[], 20.0; pollint = 0.02) === :ok
        @test startswith(_get(port, "/ok"), "HTTP/1.1 503")
        notify(release)
        @test timedwait(() -> istaskdone(parked), 20.0; pollint = 0.02) === :ok
        @test startswith(fetch(parked), "HTTP/1.1 200")
    finally
        close(sock)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

# #402. The 413 and 503 are built in `stream_handler`, before the middleware pipeline exists for
# the request, so `SecurityHeaders` as ordinary middleware can never reach them. Under
# `serve(security_headers = …)` they carry the same frozen pairs as every pipeline response.
@testset "serve(security_headers=…) reaches the transport's 413 and 503 ($kind)" for kind in SERVER_KINDS
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    ctx = _capacity_context(entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1, max_body_bytes = 1024,
           security_headers = Nitro.SecurityHeaders(csp = "default-src 'none'"))
    parked = nothing
    try
        @test occursin(r"\r\nX-Content-Type-Options: nosniff\r\n"i, _get(port, "/ok"))

        parked = @async _get(port, "/park")
        @test timedwait(() -> entered[], 20.0; pollint = 0.02) === :ok
        refused = _get(port, "/ok")
        @test startswith(refused, "HTTP/1.1 503")
        @test occursin(r"\r\nRetry-After: 1\r\n"i, refused)                     # kept
        @test occursin(r"\r\nX-Content-Type-Options: nosniff\r\n"i, refused)    # (unpatched: absent)
        @test occursin(r"\r\nContent-Security-Policy: default-src 'none'\r\n"i, refused)
        notify(release)
        @test timedwait(() -> istaskdone(parked), 20.0; pollint = 0.02) === :ok

        big = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 4096\r\n" *
              "Expect: 100-continue\r\nConnection: close\r\n\r\n"
        too_big = raw_exchange(port, [big])
        @test startswith(too_big, "HTTP/1.1 413")
        @test occursin(r"\r\nX-Frame-Options: DENY\r\n"i, too_big)              # (unpatched: absent)
        @test length(collect(eachmatch(r"\r\nX-Frame-Options:"i, too_big))) == 1
    finally
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "without security_headers the transport refusals stay bare ($kind)" for kind in SERVER_KINDS
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    ctx = _capacity_context(entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_body_bytes = 1024)
    try
        big = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 4096\r\n" *
              "Expect: 100-continue\r\nConnection: close\r\n\r\n"
        too_big = raw_exchange(port, [big])
        @test startswith(too_big, "HTTP/1.1 413")
        @test !occursin(r"X-Content-Type-Options"i, too_big)   # still opt-in
    finally
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "security_headers must be a SecurityHeaders, refused before the App changes" begin
    ctx = Nitro.Core.App()
    @test_throws ArgumentError Nitro.Core.serve(ctx; security_headers = ["X-Frame-Options" => "DENY"],
                                                show_banner = false)
    @test !isopen(ctx.service)
end

@testset "a buffered response holds its slot until it is on the wire ($kind)" for kind in SERVER_KINDS
    # Review finding on #298. On HTTP/1.1 HTTP.jl buffers a fixed-length response whole and sends
    # it at `closewrite`, which its loop ran AFTER `stream_handler` returned and the slot was
    # released — so a client that stopped reading held the whole response, and the request body
    # it pins, with its slot already free. Unpatched, the `/ok` below is a 200.
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    big_entered = Threads.Atomic{Bool}(false)
    ctx = _capacity_context(entered, release; big_entered)
    port = get_free_port()
    srv = _serve_k(kind, ctx, port; max_concurrent_requests = 1)
    sock = nothing
    try
        sock = Sockets.connect(Sockets.localhost, port)
        write(sock, "GET /big HTTP/1.1\r\nHost: $HOST\r\nConnection: close\r\n\r\n")
        flush(sock)
        # Read nothing. Wait for the handler rather than a fixed sleep: a slow runner otherwise
        # reaches `/ok` before `/big` has even taken the slot.
        @test timedwait(() -> big_entered[], 20.0; pollint = 0.02) === :ok

        # Whether the 48 MiB write actually stalled, observed on the server's own connection
        # table: a `Connection: close` exchange whose write completed is untracked within
        # moments, while a stalled one stays tracked for as long as the client does not read.
        # Checked rather than assumed, because it is the platform's call, not Nitro's: Linux and
        # macOS loopback sockets buffer a few MiB, but the first Windows CI run of this test
        # served `/ok` while the write should have been blocked.
        # (`open_connections` reads either server's table: HTTP.jl's `_server_conns`, or the loop's.)
        stalled = timedwait(() -> open_connections(ctx) == 0, 2.0; pollint = 0.05) !== :ok
        # Where the premise is known to hold, require it — this path must not go untested there.
        Sys.iswindows() || @test stalled
        # The assertion that discriminates, wherever the write is really in flight: unpatched,
        # the slot was already released and this `/ok` is a 200.
        stalled && @test startswith(_get(port, "/ok"), "HTTP/1.1 503")
        close(sock)                 # the write fails (or already finished), and the slot comes back
        sock = nothing
        @test timedwait(() -> startswith(_get(port, "/ok"), "HTTP/1.1 200"), 20.0;
                        pollint = 0.25) === :ok
    finally
        isnothing(sock) || close(sock)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "a refusal does not wait forever for a body that never comes ($kind)" for kind in SERVER_KINDS
    # Review finding on #298. The swallow before a 413 or 503 was bounded in bytes but not in
    # time, and no deadline is armed after the head (#316). A client declaring a body and never
    # sending it held the refusal open — for the 413, inside a slot. Unpatched, neither refusal
    # below is ever written, and each read gives up at 15 seconds.
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    ctx = _capacity_context(entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1)
    parked = nothing
    try
        # The 413: a declared length over `max_body_bytes`, no `Expect`, and no body.
        big = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 999999999999\r\n" *
              "Connection: close\r\n\r\n"
        t0 = time()
        @test startswith(raw_exchange(port, [big]), "HTTP/1.1 413")
        @test time() - t0 < 12.0
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")   # and its slot came back

        # The 503: the slot is held, and the refused request declares a body it never sends.
        parked = @async _get(port, "/park")
        @test timedwait(() -> entered[], 20.0; pollint = 0.02) === :ok
        head = "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 100\r\nConnection: close\r\n\r\n"
        t0 = time()
        @test startswith(raw_exchange(port, [head]), "HTTP/1.1 503")
        @test time() - t0 < 12.0
    finally
        notify(release)
        isnothing(parked) || timedwait(() -> istaskdone(parked), 20.0)
        Nitro.Core.terminate(ctx)
    end
end

# On both servers since #1021 step 4, which made the loop's early hand-back (`_h1_send_admitted!`)
# reachable.
@testset "a live SSE stream does not hold a max_concurrent_requests slot ($kind)" for kind in SERVER_KINDS
    entered, release = Threads.Atomic{Bool}(false), Base.Event()
    ctx = _capacity_context(entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1)
    sock = nothing
    try
        sock = Sockets.connect(Sockets.localhost, port)
        write(sock, "GET /events HTTP/1.1\r\nHost: $HOST\r\nConnection: close\r\n\r\n")
        flush(sock)
        seen = IOBuffer()
        reader = @async while !occursin("data: tick-2", String(seen.data[1:seen.size]))
            chunk = readavailable(sock)
            isempty(chunk) && break      # the server closed early: stop, don't spin on EOF
            write(seen, chunk)
        end
        @test timedwait(() -> istaskdone(reader), 20.0; pollint = 0.02) === :ok
        @test occursin("data: tick-2", String(seen.data[1:seen.size]))   # live, not closed early
        # The stream is live (it runs ~4s) and the cap is 1, yet a second request is served.
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")
    finally
        isnothing(sock) || close(sock)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

# ── The WebSocket budget (#376) ─────────────────────────────────────────────────────────────────

@testset "max_upgraded_connections is validated at serve(), before any mutation" begin
    ctx = Nitro.Core.App()
    for bad in (0, -1, true, 1.5, "2")
        err = try
            _serve(ctx, get_free_port(); max_upgraded_connections = bad)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("max_upgraded_connections", sprint(showerror, err))
        @test !isopen(ctx.service)
        @test isnothing(ctx.service.external_url[])
    end
    err = try
        _serve(ctx, get_free_port(); max_upgraded_connections = 4,
               handler = mw -> (stream -> nothing), max_body_bytes = nothing)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("custom `handler`", sprint(showerror, err))
    @test !isopen(ctx.service)
end

"""
A context for the WebSocket budget. `/ws/hold` counts itself into `ws_entered` and reads until the
client goes away; `/ws/quick` returns at once; `/ws/boom` throws after the 101. `/park` holds an
ordinary request in flight until `release`, and `/ok` answers at once.
"""
function _ws_capacity_context(ws_entered::Threads.Atomic{Int}, entered::Threads.Atomic{Bool},
                              release::Base.Event)
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/ws/hold", function(ws::Nitro.WebSocket)
            Threads.atomic_add!(ws_entered, 1)
            try
                for _ in ws end
            catch e
                e isa Nitro.WebSocketError || rethrow()
            end
        end; method = "WEBSOCKET"),
        path("/ws/quick", ws -> nothing; method = "WEBSOCKET"),
        path("/ws/boom", ws -> error("boom"); method = "WEBSOCKET"),
        path("/park", function(req)
            entered[] = true
            wait(release)
            return "parked"
        end; method = "GET"),
        path("/ok", req -> "ok"; method = "GET"),
    ])
    return ctx
end

_ws_head(target; origin = nothing) =
    "GET $target HTTP/1.1\r\nHost: $HOST\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" *
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n" *
    (origin === nothing ? "" : "Origin: $origin\r\n") * "\r\n"

# A raw handshake whose socket stays open — after a 101 that is a live WebSocket the server holds —
# returned with the status line. `raw_exchange` would wait for a close that a 101 never sends.
function _ws_open(port, target; kw...)
    sock = Sockets.connect(Sockets.localhost, port)
    write(sock, _ws_head(target; kw...))
    flush(sock)
    reader = @async try readline(sock) catch e; read_failed(e) end
    timedwait(() -> istaskdone(reader), 15.0; pollint = 0.02)
    return sock, (istaskdone(reader) ? fetch(reader) : "(no reply within 15s)")
end

function _ws_status(port, target; kw...)
    sock, line = _ws_open(port, target; kw...)
    close(sock)
    return line
end

_upgraded(line) = startswith(line, "HTTP/1.1 101")

# Slots are handed back in `finally` blocks that run after the client has its answer, so "the slot
# came back" is always polled. Returns the held socket, or `nothing` if no upgrade was accepted.
function _hold_ws(port; timeout = 20.0)
    held = Ref{Any}(nothing)
    timedwait(timeout; pollint = 0.05) do
        sock, line = _ws_open(port, "/ws/hold")
        _upgraded(line) && (held[] = sock; return true)
        close(sock)
        return false
    end
    return held[]
end

_eventually(f; timeout = 20.0) = timedwait(f, timeout; pollint = 0.05) === :ok

@testset "under max_upgraded_connections an open WebSocket no longer holds a request slot ($kind)" for kind in SERVER_KINDS
    ws_entered, entered, release = Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false), Base.Event()
    ctx = _ws_capacity_context(ws_entered, entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1, max_upgraded_connections = 2)
    sock = nothing
    try
        sock, line = _ws_open(port, "/ws/hold")
        @test _upgraded(line)
        @test _eventually(() -> ws_entered[] >= 1)
        # THE STARVATION #376 is about: with the cap at 1, this was a 503 for as long as the
        # socket stayed open.
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")
    finally
        isnothing(sock) || close(sock)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "without max_upgraded_connections a WebSocket keeps its request slot ($kind)" for kind in SERVER_KINDS
    # The budget is opt-in. A socket released from the request cap with no budget of its own would
    # be bounded by neither.
    ws_entered, entered, release = Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false), Base.Event()
    ctx = _ws_capacity_context(ws_entered, entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1)
    sock = nothing
    try
        sock, line = _ws_open(port, "/ws/hold")
        @test _upgraded(line)
        @test _eventually(() -> ws_entered[] >= 1)
        @test startswith(_get(port, "/ok"), "HTTP/1.1 503")
    finally
        isnothing(sock) || close(sock)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "a handshake that carried a body keeps its request slot ($kind)" for kind in SERVER_KINDS
    # The body was buffered into `req` (up to `max_body_bytes`) and stays reachable from the handler
    # for the socket's life. Handing the slot back would let every socket in the budget pin one —
    # body memory the request cap exists to bound. Review finding on #376.
    ws_entered, entered, release = Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false), Base.Event()
    ctx = _ws_capacity_context(ws_entered, entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1, max_upgraded_connections = 2)
    sock = nothing
    try
        sock = Sockets.connect(Sockets.localhost, port)
        head = replace(_ws_head("/ws/hold"), r"\r\n\r\n$" => "\r\nContent-Length: 5\r\n\r\n")
        write(sock, head * "hello")
        flush(sock)
        reader = @async try readline(sock) catch e; read_failed(e) end
        timedwait(() -> istaskdone(reader), 15.0; pollint = 0.02)
        @test istaskdone(reader) && _upgraded(fetch(reader))
        @test _eventually(() -> ws_entered[] >= 1)
        @test startswith(_get(port, "/ok"), "HTTP/1.1 503")
    finally
        isnothing(sock) || close(sock)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "...even when a middleware hands the handler a rebuilt, bodyless request ($kind)" for kind in SERVER_KINDS
    # `stream_handler` still holds the request it buffered — and its body — for the socket's life,
    # so the decision cannot rest on the `req` the handler receives. Delta-review finding on #376.
    ws_entered, entered, release = Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false), Base.Event()
    ctx = _ws_capacity_context(ws_entered, entered, release)
    port = get_free_port()
    rebuild = handle -> req -> handle(HTTP.Request(req.method, req.target; headers = req.headers,
        body = HTTP.EmptyBody(), context = HTTP.get_request_context(req)))
    _serve_k(kind, ctx, port; max_concurrent_requests = 1, max_upgraded_connections = 2,
           middleware = [rebuild])
    sock = nothing
    try
        sock = Sockets.connect(Sockets.localhost, port)
        head = replace(_ws_head("/ws/hold"), r"\r\n\r\n$" => "\r\nContent-Length: 5\r\n\r\n")
        write(sock, head * "hello")
        flush(sock)
        reader = @async try readline(sock) catch e; read_failed(e) end
        timedwait(() -> istaskdone(reader), 15.0; pollint = 0.02)
        @test istaskdone(reader) && _upgraded(fetch(reader))
        @test _eventually(() -> ws_entered[] >= 1)
        @test startswith(_get(port, "/ok"), "HTTP/1.1 503")
    finally
        isnothing(sock) || close(sock)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "over max_upgraded_connections: 503 before the handshake, and the slot comes back once ($kind)" for kind in SERVER_KINDS
    ws_entered, entered, release = Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false), Base.Event()
    ctx = _ws_capacity_context(ws_entered, entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_upgraded_connections = 1)
    held = nothing
    try
        held, line = _ws_open(port, "/ws/hold")
        @test _upgraded(line)
        refused = raw_exchange(port, [_ws_head("/ws/hold")]; limit = 5.0)
        @test startswith(refused, "HTTP/1.1 503")
        @test occursin(r"\r\nRetry-After: 1\r\n"i, refused)
        @test occursin(r"\r\nConnection: close\r\n"i, refused)
        @test !occursin(r"Sec-WebSocket-Accept"i, refused)      # no handshake was completed
        # Ordinary requests are not part of that budget.
        @test startswith(_get(port, "/ok"), "HTTP/1.1 200")

        # Released when the socket closes...
        close(held)
        held = _hold_ws(port)
        @test held !== nothing
        # ...exactly once: with one held again, the next is refused. A double release would have
        # pushed the count below zero and admitted it.
        @test startswith(raw_exchange(port, [_ws_head("/ws/quick")]; limit = 5.0), "HTTP/1.1 503")
    finally
        isnothing(held) || close(held)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "a refused handshake and a handler that throws both give the WebSocket slot back ($kind)" for kind in SERVER_KINDS
    ws_entered, entered, release = Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false), Base.Event()
    ctx = _ws_capacity_context(ws_entered, entered, release)
    port = get_free_port()
    _serve_k(kind, ctx, port; max_concurrent_requests = 1, max_upgraded_connections = 1)
    held = nothing
    try
        # Refused by the Origin check after the slot was taken (#374's 403).
        @test startswith(_ws_status(port, "/ws/quick"; origin = "https://evil.example"), "HTTP/1.1 403")
        held = _hold_ws(port)
        @test held !== nothing
        @test startswith(raw_exchange(port, [_ws_head("/ws/quick")]; limit = 5.0), "HTTP/1.1 503")
        close(held)
        held = nothing

        # The handler throws after the 101.
        @test _eventually(() -> _upgraded(_ws_status(port, "/ws/boom")))
        held = _hold_ws(port)
        @test held !== nothing
        close(held)
        held = nothing
        @test _eventually(() -> startswith(_get(port, "/ok"), "HTTP/1.1 200"))
    finally
        isnothing(held) || close(held)
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

@testset "_release_request_slot! releases exactly once" begin
    # The deterministic half of the next testset: whichever release site runs second is a no-op.
    in_flight = Threads.Atomic{Int64}(1)
    adm = Nitro.Core._Admission(true, in_flight, Threads.Atomic{Int64}(0), 1, false)
    @test Nitro.Core._release_request_slot!(adm)
    @test !Nitro.Core._release_request_slot!(adm)
    @test in_flight[] == 0
    # And a request that never held a slot releases nothing.
    idle = Nitro.Core._Admission(false, in_flight, Threads.Atomic{Int64}(0), 1, false)
    @test !Nitro.Core._release_request_slot!(idle)
    @test in_flight[] == 0
end

@testset "a WebSocket hands its request slot back exactly once ($kind)" for kind in SERVER_KINDS
    ws_entered, entered, release = Threads.Atomic{Int}(0), Threads.Atomic{Bool}(false), Base.Event()
    ctx = _ws_capacity_context(ws_entered, entered, release)
    port = get_free_port()
    # Set once `/ws/quick`'s whole chain has returned, which leaves only `stream_handler`'s own
    # `finally` — the second release site — between it and the assertions below. Without it, a
    # slow runner could check before that `finally` ran, and pass whether it released twice or not.
    quick_done = Threads.Atomic{Bool}(false)
    mark = handle -> req -> begin
        try
            handle(req)
        finally
            req.target == "/ws/quick" && (quick_done[] = true)
        end
    end
    _serve_k(kind, ctx, port; max_concurrent_requests = 1, max_upgraded_connections = 1, middleware = [mark])
    parked = nothing
    try
        # The socket gives its request slot back at the 101, and `stream_handler`'s `finally` then
        # runs for the same request: that must not give it back a second time.
        @test _upgraded(_ws_status(port, "/ws/quick"))
        @test timedwait(() -> quick_done[], 20.0; pollint = 0.02) === :ok
        @test _eventually(() -> startswith(_get(port, "/ok"), "HTTP/1.1 200"))
        parked = @async _get(port, "/park")
        @test _eventually(() -> entered[])
        # With `/park` in the one slot, a double release would have left room for this.
        @test startswith(_get(port, "/ok"), "HTTP/1.1 503")
    finally
        notify(release)
        isnothing(parked) || timedwait(() -> istaskdone(parked), 20.0)
        Nitro.Core.terminate(ctx)
    end
end

"""
Send one request on a fresh connection and read its response, then send a second request on the
SAME connection whose body arrives `gap` seconds after its head. Returns the second response.
"""
function _second_request_late_body(port; gap)
    sock = Sockets.connect(Sockets.localhost, port)
    try
        write(sock, "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 5\r\n\r\nfirst")
        seen = IOBuffer()
        reader = @async while !endswith(String(seen.data[1:seen.size]), "first")
            chunk = readavailable(sock)
            isempty(chunk) && break
            write(seen, chunk)
        end
        timedwait(() -> istaskdone(reader), 15.0; pollint = 0.02) === :ok ||
            return "(first response incomplete)"
        startswith(String(take!(seen)), "HTTP/1.1 200") || return "(first request failed)"

        write(sock, "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 6\r\nConnection: close\r\n\r\n")
        sleep(gap)
        try
            write(sock, "second")
        catch
        end
        # A failed read is reported rather than turned into "". Writing the late body into a
        # connection the server already closed draws an RST. The reset makes `read` throw, dropping
        # any 408 it had not handed over yet, and on Windows the kernel discards that 408 as well.
        # So a bare "" could not tell a reset from a server that never answered.
        rest = @async try
            String(read(sock))
        catch e
            read_failed(e)
        end
        timedwait(() -> istaskdone(rest), 15.0; pollint = 0.05)
        return istaskdone(rest) ? fetch(rest) : "(no close within 15s)"
    finally
        close(sock)
    end
end

@testset "a keep-alive request's body is not cut by the idle deadline ($kind)" for kind in SERVER_KINDS
    # Review finding on #316. After each response HTTP.jl arms the IDLE deadline, and through 2.8,
    # with `read_header_timeout = 0`, nothing replaced it before the next request's body was read:
    # every request after the first on a connection had its body cut `idle_timeout` after the
    # previous response — 120 seconds by default — until Nitro's own clear covered that case too.
    # HTTP.jl 2.9 re-arms the deadline for the body itself (JuliaWeb/HTTP.jl#1382); against 2.8 without that clear,
    # the second request below is a 408.
    #
    # What this pins is `gap > window`, not a small window. The second head must still get there
    # and be parsed within `window` of the first response, or the idle deadline closes the
    # connection first. At 0.5 s a loaded runner missed that (#483: Windows at 1 thread, macOS at 2).
    window = 2.0
    for kw in ((; read_header_timeout = 0, idle_timeout = window),
               (; read_header_timeout = window, idle_timeout = window))
        ctx = _echo_context()
        port = get_free_port()
        _serve_k(kind, ctx, port; kw...)
        try
            reply = _second_request_late_body(port; gap = 2window)
            @test startswith(reply, "HTTP/1.1 200")
            @test endswith(reply, "second")
        finally
            Nitro.Core.terminate(ctx)
        end
    end
end

@testset "the keep-alive wait is idle_timeout's, not read_header_timeout's (HTTP.jl 2.9) ($kind)" for kind in SERVER_KINDS
    # Through HTTP.jl 2.8 the header deadline was armed before the wait for the next request, so
    # `read_header_timeout` was the keep-alive idle limit and answered an idle connection with an
    # unsolicited 408 (JuliaWeb/HTTP.jl#1381). Since 2.9 (JuliaWeb/HTTP.jl#1382) the wait is
    # `idle_timeout`'s, the header deadline starts with the next request's first byte, and an
    # idle close writes nothing. `docs/src/tutorial/reverse_proxy.md` sizes `idle_timeout`
    # against a proxy on this.
    # A 2 s header window, not 0.5 s: each head must be read and parsed inside it, and 0.5 s
    # loses that race on a loaded runner (#483, as in the testsets above).
    header, idle = 2.0, 8.0
    # One keep-alive request, read to the end of its response so nothing is left for later reads.
    function first_exchange(sock)
        write(sock, "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 5\r\n\r\nfirst")
        seen = IOBuffer()
        reader = @async while !endswith(String(seen.data[1:seen.size]), "first")
            chunk = readavailable(sock)
            isempty(chunk) && break
            write(seen, chunk)
        end
        timedwait(() -> istaskdone(reader), 15.0; pollint = 0.02) === :ok ||
            return "(first response incomplete)"
        return String(take!(seen))
    end
    read_rest(sock) = @async try
        String(read(sock))
    catch e
        read_failed(e)
    end

    ctx = _echo_context()
    port = get_free_port()
    _serve_k(kind, ctx, port; read_header_timeout = header, idle_timeout = idle)
    try
        sock = Sockets.connect(Sockets.localhost, port)
        try
            @test startswith(first_exchange(sock), "HTTP/1.1 200")
            # Idle past the header timeout, well inside the idle one: still open.
            sleep(1.5header)
            write(sock, "POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 6\r\n" *
                        "Connection: close\r\n\r\nsecond")
            rest = read_rest(sock)
            @test timedwait(() -> istaskdone(rest), 15.0; pollint = 0.05) === :ok
            reply = fetch(rest)
            @test startswith(reply, "HTTP/1.1 200")
            @test endswith(reply, "second")
        finally
            close(sock)
        end

        # And past the idle timeout the connection closes without a response.
        sock = Sockets.connect(Sockets.localhost, port)
        try
            @test startswith(first_exchange(sock), "HTTP/1.1 200")
            rest = read_rest(sock)
            @test timedwait(() -> istaskdone(rest), idle + 15.0; pollint = 0.05) === :ok
            @test fetch(rest) == ""
        finally
            close(sock)
        end
    finally
        Nitro.Core.terminate(ctx)
    end
end

end

# #490. `raw_exchange` (NitroCommon) used to be `String(read(sock))` with `catch; ""`: a reset
# after the server's status line threw the status away with the error, so a red said "" and not
# which of "closed silently" and "answered, then reset" it was. This item forces that reset with
# a bare listener (no Nitro) and pins what the helper now returns. Against the old shape, the
# first case below returns "" on Linux.
@testitem "Server lifecycle: raw_exchange keeps a reply a reset follows (#490)" tags=[:core, :network] setup=[NitroCommon] begin

using Test
using Sockets

# A one-connection server: write `reply`, give the client a moment to take it in, then end the
# connection with an RST (`abort = true`, NitroCommon's `abort_with_reset!`) or an ordinary close.
# A clean close reads the request first, because closing over unread input is itself a reset on
# Linux. An abort does not: on Windows, libuv closes a socket with a read pending by sending a FIN
# first, and the client would then see a clean EOF before the RST.
function _one_shot(reply; abort)
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(getsockname(server)[2])
    task = @async try
        conn = accept(server)
        abort || _drain_request(conn)
        isempty(reply) || (write(conn, reply); flush(conn))
        sleep(0.5)
        abort ? abort_with_reset!(conn) : close(conn)
    finally
        close(server)
    end
    return port, task
end

const STATUS = "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
const REQUEST = ["POST /echo HTTP/1.1\r\nHost: $HOST\r\nContent-Length: 5\r\n\r\nhello"]

function _drain_request(conn)
    seen = UInt8[]
    while !endswith(String(copy(seen)), "hello")
        chunk = readavailable(conn)
        isempty(chunk) && break
        append!(seen, chunk)
    end
end

@testset "a status, then a reset: the status and the marker" begin
    port, task = _one_shot(STATUS; abort = true)
    reply = raw_exchange(port, REQUEST; limit = 10.0)
    wait(task)
    @test startswith(reply, "HTTP/1.1 413")
    @test occursin("(read failed:", reply)
end

@testset "a reset with nothing before it: the bare marker, no status" begin
    port, task = _one_shot(""; abort = true)
    reply = raw_exchange(port, REQUEST; limit = 10.0)
    wait(task)
    @test startswith(reply, "(read failed:")
end

@testset "a status, then a clean close: the status alone" begin
    port, task = _one_shot(STATUS; abort = false)
    reply = raw_exchange(port, REQUEST; limit = 10.0)
    wait(task)
    @test reply == STATUS
end

@testset "a status and no close: the bare timeout marker, no status" begin
    # Deliberate: `startswith(reply, "HTTP/1.1 400")` must not pass for a server that answered
    # but kept the connection open (test/h2c_tests.jl reads "returned at all" as "closed").
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(getsockname(server)[2])
    release = Base.Event()
    task = @async try
        conn = accept(server)
        write(conn, STATUS); flush(conn)
        wait(release)
        close(conn)
    finally
        close(server)
    end
    reply = raw_exchange(port, REQUEST; limit = 1.0)
    notify(release)
    wait(task)
    @test reply == "(no close within 1.0s)"
end

end

# #426. Ctrl-C on a BLOCKING `serve` that has already served a request, in a real interactive REPL.
#
# The connection task HTTP.jl spawns for a request runs on the `:interactive` pool, which is thread
# 1, so once it finishes, thread 1 idles inside that FINISHED task's `task_done_hook`. With
# `exit_on_sigint(false)` the next Ctrl-C is thrown there. With no REPL around, that is
# `fatal: error thrown and no exception handler available`: the process aborts and no shutdown
# hook runs. In a REPL, Julia's `task_done_hook` (base/task.jl) hands the interrupt to the REPL
# backend task, which is the one blocked in `serve`, so the press stops the server cleanly. This
# item pins that down, so the "Press Ctrl-C again to stop the server" warnings stay true.
#
# Measured on Julia 1.12.7, one request served, then one press:
#
#   | how the server runs                              | result                                   |
#   |--------------------------------------------------|------------------------------------------|
#   | REPL, `--threads=1,1`, `1,0` or `2,0`            | `serve` returns, shutdown hooks ran      |
#   | `julia app.jl`                                   | ended at once; `atexit` runs, no hooks   |
#   | `julia -e`                                       | the press reaches nobody, `serve` stays  |
#   | `-e` + `exit_on_sigint(false)` + a live `Timer`  | `fatal: error thrown ...`, no hooks      |
#
# Only the first row is Nitro's to keep: Julia decides the others. `2,0` is the layout "Running in
# Production" suggests for throughput (#491): no interactive thread, so thread 1 is a default
# thread that has run handlers, unlike `1,0` where it is the only one. Each layout runs twice:
#
# - `Connection: close`: the connection task FINISHES before the press, so the press is thrown
#   into its `task_done_hook` and has to be handed on. That is the #426 path.
# - Keep-alive: the connection task is still parked when the press comes. HTTP.jl must then fail
#   that connection, not swallow the interrupt, for `serve` to see a second press.
#
# The press is one keystroke, and the server is idle by then. Julia hands an interrupt to the REPL
# only when no other task is runnable, so a press under load can still abort; the `serve`
# docstring says so.
#
# The REPL runs behind a pty from util-linux `script`, and the press is a raw `\x03` written into
# it, so the terminal's line discipline raises SIGINT exactly as a keyboard would. Linux only:
# BSD `script` on macOS takes different arguments, and Windows has neither. The parent's shape
# (watchdog, settle) is the #369 item's at the top of test/workers_tests.jl.
@testitem "Server lifecycle: Ctrl-C in a REPL stops a blocking serve after a request (#426)" tags=[:core, :slow, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets

# One REPL input line, so the REPL evaluates it in one go. The markers are split ("RE", "ADY"),
# because the pty echoes the typed line back and an unsplit marker would match the echo. The
# child prints its pid so the parent can kill it directly; `script` alone only forwards a SIGHUP.
function repl_line(port::Int)
    "using Nitro; app = App(mod = Main); " *
    "urlpatterns(app, \"\", path(\"/\", () -> Res.send(\"ok\"), method = \"GET\")); " *
    "println(\"PI\", \"D=\", getpid(), \" RE\", \"ADY\"); " *
    "serve(app; host = \"127.0.0.1\", port = $port, show_banner = false, access_log = nothing, " *
    "middleware = [Nitro.LifecycleMiddleware(middleware = h -> h, " *
    "on_shutdown = () -> println(\"SHUTDOWN\", \"_RAN\"))]); " *
    "println(\"SERVE\", \"_RETURNED\")"
end

# Writing to a child that has just exited raises EPIPE; that is an outcome to assert on, not an
# error in the harness.
send(p, s) = try write(p, s); true catch e; e isa Base.IOError || rethrow(); false end

function ctrl_c_in_repl(threads::String; keepalive::Bool, settle::Real=2, deadline::Real=120)
    port = get_free_port()
    julia = `$(Base.julia_cmd()) --code-coverage=none --threads=$threads --project=$(Base.active_project()) --startup-file=no --banner=no --color=no -i`
    history = tempname()
    cmd = addenv(`script -qefc $(Base.shell_escape(julia)) /dev/null`,
                 "TERM" => "xterm", "JULIA_HISTORY" => history)
    out = UInt8[]
    out_lock = ReentrantLock()
    text() = lock(() -> String(copy(out)), out_lock)
    child_pid() = (m = match(r"PID=(\d+) READY", text()); m === nothing ? nothing : parse(Int32, m[1]))
    p = open(cmd, "r+")
    timed_out = Threads.Atomic{Bool}(false)
    watchdog = Timer(deadline) do _
        timed_out[] = true
        kill(p, Base.SIGKILL)
    end
    reader = @async while !eof(p)
        data = readavailable(p)
        lock(() -> append!(out, data), out_lock)
    end
    # The keep-alive request goes over a raw socket the parent holds open until after the press,
    # so the connection is provably still open then. HTTP.jl's client pool would only probably
    # keep it.
    held = Ref{Union{Nothing,Sockets.TCPSocket}}(nothing)
    function request!()
        if !keepalive
            return HTTP.get("http://127.0.0.1:$port/", ["Connection" => "close"]; retry = false).status == 200
        end
        sock = Sockets.connect(Sockets.IPv4("127.0.0.1"), port)
        write(sock, "GET / HTTP/1.1\r\nHost: 127.0.0.1:$port\r\n\r\n")
        got = UInt8[]
        # The body after the head, whether it is framed by Content-Length or chunked.
        while !occursin(r"\r\n\r\n[\s\S]*ok", String(copy(got))) && !eof(sock)
            append!(got, readavailable(sock))
        end
        reply = String(got)
        ok = startswith(reply, "HTTP/1.1 200") && !occursin(r"(?i)\r\nconnection:\s*close", reply)
        held[] = sock
        return ok
    end
    try
        send(p, repl_line(port) * "\r")
        timedwait(() -> child_pid() !== nothing || !process_running(p), deadline)
        served = false
        for _ in 1:120
            served = try request!() catch; false end
            (served || !process_running(p)) && break
            sleep(0.5)
        end
        sleep(settle)
        send(p, "\x03")
        timedwait(() -> occursin("SERVE_RETURNED", text()) || !process_running(p), 60.0)
        process_running(p) && send(p, "exit()\r")
        timedwait(() -> !process_running(p), 30.0)
        return (; served, out = text(), timed_out = timed_out[])
    finally
        held[] === nothing || close(held[])
        close(watchdog)
        # Only while it may still be alive: a pid that already exited could have been reused.
        pid = child_pid()
        (timed_out[] || process_running(p)) && pid !== nothing &&
            ccall(:kill, Cint, (Cint, Cint), pid, 9)
        process_running(p) && kill(p, Base.SIGKILL)
        close(p)
        rm(history; force = true)
    end
end

if Sys.islinux()
    # Fail, do not skip, when `script` is missing: a Linux runner without util-linux is a broken
    # environment, and a silent pass here would say nothing about #426.
    Sys.which("script") === nothing && error("util-linux `script` is required for the #426 Ctrl-C item")
    for threads in ("1,1", "1,0", "2,0"), keepalive in (false, true)
        @testset "REPL at --threads=$threads, keepalive=$keepalive" begin
            r = ctrl_c_in_repl(threads; keepalive)
            @test !r.timed_out
            @test r.served
            @test contains(r.out, "SHUTDOWN_RAN")
            @test contains(r.out, "SERVE_RETURNED")
            @test !contains(r.out, "fatal: error thrown")
        end
    end
end

end

@testitem "Server lifecycle: serve holds a wake guard on Julia 1.13 (#598)" tags=[:core, :network] setup=[NitroCommon] begin

using Test
using Nitro

# JuliaLang/julia#63882: on 1.13.0-rc3 through 1.13.3 a task parked on a `Timer` does not wake
# while every default thread runs a yielding handler, unless another libuv handle is alive.
# `serve` holds one never-firing `Timer` there. The stall itself is measured by
# `bench/socket/wake.sh`, not here: it needs every default thread busy and no other live timer
# in the process, which a test process cannot promise.
using Nitro.Core.AppContext: _needs_wake_guard, _hold_wake_guard!, _release_wake_guard!,
    _WAKE_GUARD_FORCED, Service

@testset "the version gate" begin
    @test !_needs_wake_guard(v"1.12.7")
    @test !_needs_wake_guard(v"1.13.0-rc2")         # the bracket's last good build
    @test _needs_wake_guard(v"1.13.0-rc3")          # its first bad one
    @test _needs_wake_guard(v"1.13.0")
    @test _needs_wake_guard(v"1.13.2")
    @test _needs_wake_guard(v"1.13.3")              # the last affected release
    @test !_needs_wake_guard(v"1.13.4")             # the first fixed one, measured (#609)
    @test !_needs_wake_guard(v"1.13.9")
    @test !_needs_wake_guard(v"1.14.0-DEV.3725")    # master is not affected
    @test !_needs_wake_guard(v"1.14.0-beta1")       # measured too (#609)
    @test !_needs_wake_guard(v"1.14.0")
end

# The hold/release path, forced on so it runs on every Julia CI uses.
@testset "a held guard is released only once nothing serves" begin
    service = Service()
    _hold_wake_guard!(service; needed = false)
    @test isnothing(service.wake_guard[])

    _hold_wake_guard!(service; needed = true)
    guard = service.wake_guard[]
    @test guard isa Timer && isopen(guard)
    _hold_wake_guard!(service; needed = true)       # reused, never overwritten
    @test service.wake_guard[] === guard

    close(service)                                   # nothing serves: released
    @test !isopen(guard)
    @test isnothing(service.wake_guard[])

    _hold_wake_guard!(service; needed = true)        # a closed guard is replaced
    @test service.wake_guard[] isa Timer && isopen(service.wake_guard[])
    close(service)
    @test isnothing(service.wake_guard[])
end

# Against both servers (#1021 step 3): the guard is held by `startserver`, whichever listener takes
# the slot.
@testset "serve() holds it while serving and terminate() releases it ($kind)" for kind in SERVER_KINDS
    ctx = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        Nitro.path("/ok", req -> "ok"; method = "GET"),
    ])
    serve_once() = core_serve_fn(kind)(ctx; port = get_free_port(), host = HOST, async = true,
                                       show_banner = false, access_log = nothing)
    # Forced on, so this exercises `startserver`'s call on any Julia, a fixed 1.13.x included.
    _WAKE_GUARD_FORCED[] = true
    try
        for _ in 1:2                                 # and again after a terminate
            serve_once()
            guard = ctx.service.wake_guard[]
            try
                @test guard isa Timer && isopen(guard)
                # The drain-window branch: with a server still set, a release keeps the guard.
                _release_wake_guard!(ctx.service)
                @test ctx.service.wake_guard[] === guard && isopen(guard)
            finally
                Nitro.Core.terminate(ctx)
            end
            @test isnothing(ctx.service.wake_guard[])
            @test !isopen(guard)
        end
    finally
        _WAKE_GUARD_FORCED[] = false
    end
    # Unforced, the version gate decides.
    serve_once()
    try
        guard = ctx.service.wake_guard[]
        @test _needs_wake_guard() ? (guard isa Timer && isopen(guard)) : isnothing(guard)
    finally
        Nitro.Core.terminate(ctx)
    end
    @test isnothing(ctx.service.wake_guard[])
end

end
