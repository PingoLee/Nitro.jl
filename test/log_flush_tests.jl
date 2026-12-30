# A server whose output goes to a file (#1199). Julia buffers such a file and `ConsoleLogger` never flushes it, so the
# last lines of a quiet server were not in its log, and a kill lost them.
@testsetup module LogFileChild

using Sockets
export start_child, wait_log, stop_child, get_status, get_reply

const SERVER = raw"""
using Nitro
get(ENV, "KEEP_SIGINT", "") == "1" && Base.exit_on_sigint(false)
const STAND_IN = Timer(3600)       # what a terminal is to a REPL: an active handle, so a press is delivered
# What a failing test needs to know: the child's streams, and what a flush of each one says.
flushed(io) = string(typeof(io), ": ", try flush(io); "flushed" catch e; sprint(showerror, e) end)
app = App()
urlpatterns(app, "", path("/ok", req -> Res.json("ok")), path("/boom", req -> error("boom-1199")),
    path("/streams", req -> Res.json([flushed(stdout), flushed(stderr), string(typeof(Base.CoreLogging.global_logger()))])))
serve(app; host = "127.0.0.1", port = parse(Int, ENV["PORT"]), show_banner = false)
println("SERVE RETURNED")
"""

# The output is one file, opened by the child as a shell's `> app.log 2>&1` does.
function start_child(port::Integer; threads = "1", color = "no", env...)
    log = tempname()
    cmd = `$(Base.julia_cmd()) --code-coverage=none --color=$color --threads=$threads --startup-file=no --project=$(Base.active_project()) -e $SERVER`
    cmd = addenv(cmd, "PORT" => string(port), (string(k) => v for (k, v) in env)...)
    proc = run(pipeline(ignorestatus(cmd); stdout = log, stderr = log); wait = false)
    up = timedwait(180.0; pollint = 0.1) do
        process_exited(proc) || try close(connect("127.0.0.1", port)); true catch; false end
    end
    up === :ok && process_running(proc) || (stop_child(proc); error("the child did not serve: " * read(log, String)))
    return proc, log
end

get_status(port::Integer, target::String) = parse(Int, split(get_reply(port, target), ' ')[2])
function get_reply(port::Integer, target::String)
    sock = connect("127.0.0.1", port)
    write(sock, "GET $target HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    reply = String(read(sock)); close(sock)
    return reply
end

wait_log(log, text; seconds = 20.0) = timedwait(() -> occursin(text, read(log, String)), seconds; pollint = 0.05) === :ok

function stop_child(proc, signal = Base.SIGKILL)
    kill(proc, signal)
    timedwait(() -> process_exited(proc), 60.0; pollint = 0.05) === :ok && return true
    kill(proc, Base.SIGKILL)
    wait(proc)
    return false
end

end # module LogFileChild

@testitem "Logs in a file are written while the server runs, and a kill loses none of them (#1199)" tags=[:core, :network, :slow] setup=[NitroCommon, LogFileChild] begin
using Test

# With `--color=yes`, which CI passes and a child inherits, Julia wraps `stdout` and `stderr` in an `IOContext`.
@testset "--color=$color" for color in ("no", "yes")
    port = get_free_port()
    proc, log = start_child(port; color)
    try
        @test get_status(port, "/boom") == 500
        boom = wait_log(log, "boom-1199")                   # the error record
        @test boom
        @test get_status(port, "/ok") == 200
        ok = wait_log(log, "GET /ok")                       # an access line, from the once-a-second flush
        @test ok
        @test process_running(proc)
        if !(boom && ok)
            println("the log holds ", repr(read(log, String)), "\nthe child: ", get_reply(port, "/streams"))
            sleep(1)
            println("after a flush by hand, the log holds ", repr(read(log, String)))
        end
    finally
        stop_child(proc)
    end
    text = read(log, String)
    @test occursin("boom-1199", text) && occursin("GET /ok", text)
    @test !occursin("SERVE RETURNED", text)                 # it was killed, not stopped
end
end

# With one thread and `exit_on_sigint(false)`, Julia throws a Ctrl-C into the task that parked last, which is often
# the flush. It must reach the server.
@testitem "Ctrl-C stops a server that flushes its logs, on one thread (#1199)" tags=[:core, :network, :slow] setup=[NitroCommon, LogFileChild] begin
using Test

if !Sys.iswindows()                                     # there is no SIGINT to send there
    port = get_free_port()
    proc, log = start_child(port; threads = "1,0", KEEP_SIGINT = "1")
    sleep(2.5)                                          # past two flushes
    @test stop_child(proc, Base.SIGINT)
    @test occursin("SERVE RETURNED", read(log, String))
end
end

@testitem "The log flush: started only for a file, stopped with the server, and never a failure (#1199)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using Nitro
const E = Nitro.Core.Errors

@testset "a flush that fails is dropped" begin
    @test E._flush_file(IOBuffer()) === nothing
    if Sys.islinux()
        full = open("/dev/full", "w")                   # every write to it fails with "no space left"
        write(full, "x")
        @test_throws SystemError flush(full)
        @test E._flush_file(full) === nothing
        try close(full) catch end
    end
end

@testset "the janitor lives as long as the server" begin
    app = App()
    urlpatterns(app, "", path("/ok", req -> "ok"))
    run_once() = (serve(app; host = HOST, port = get_free_port(), async = true, show_banner = false, access_log = nothing);
                  app.service.log_flush_stop[])
    file = open(tempname(), "w")
    during = redirect_stdout(run_once, file)
    @test during isa Function
    terminate(app)
    @test app.service.log_flush_stop[] === nothing
    # A server closed through its handle never reaches `terminate`: the flush ends by itself.
    redirect_stdout(run_once, file)
    stop = app.service.log_flush_stop[]
    @test stop.active[] !== nothing
    close(app.service.server[].server)
    @test timedwait(() -> stop.active[] === nothing, 20.0; pollint = 0.05) === :ok
    terminate(app)
    pipe = Pipe()
    during = redirect_stdio(run_once; stdout = pipe, stderr = pipe)
    @test during === nothing                            # a pipe is written at once
    terminate(app)
    close(file)
end

@testset "every module that logs an error uses the macro that flushes" begin
    file, io = mktemp()
    redirect_stderr(io) do
        Base.CoreLogging.with_logger(Base.CoreLogging.ConsoleLogger(stderr)) do
            Core.eval(Nitro.Workers, :(@error "flushed-1199" k = 1))
        end
    end
    @test occursin("flushed-1199", read(file, String))  # `io` is still open, and nothing else flushed it
    close(io)
    ours = Nitro.Core.Errors.var"@error"
    for m in (Nitro.Core, Nitro.Core.Types, Nitro.Core.Util, Nitro.Core.AppContext, Nitro.Core.Res, Nitro.Core.RouterHOF,
              Nitro.Core.Middleware.JanitorMiddleware, Nitro.Core.Middleware.RateLimiterMiddleware, Nitro.Workers)
        @test getglobal(m, Symbol("@error")) === ours
    end
    @test !(Symbol("@error") in names(Nitro))           # `using Nitro` does not replace the app's
end
end

# A consumer calls no `serve`, so it needs a flush of its own. One `:default` thread, two runs. The first can end only
# once the parent has read its line in the file, which the once-a-second flush alone puts there. The second holds that
# thread for good, so no periodic flush can run, and what the first run logged must be in the file already.
@testitem "A consumer's log in a file is written while it runs, and a kill loses none of it (#1199)" tags=[:workers, :slow, :extension, :pormg] setup=[NitroCommon, LogFileChild] begin
using Test

const CONSUMER = raw"""
using Nitro, Nitro.Workers, PormG, SQLite
include(ENV["E2E_SETUP"])
const DIR = ENV["DIR"]
store = e2e_store(joinpath(DIR, "workers.sqlite"))
setup!(app) = begin
    declare_queues!(app, ["q" => External(on_lease_expiry = :fail)])
    register_job!(app, "wait", String) do task, tag
        println("the job says ", tag)
        while !isfile(joinpath(DIR, "go")); sleep(0.05); end
    end
    register_job!(app, "hog", String) do task, tag
        write(joinpath(DIR, "hogging"), tag)
        while true; GC.safepoint(); end
    end
    return app
end
web = setup!(App())
start!(web; store, cleanup_enabled = false, recover_zombies = false)
submit_queued_task(web, "q", "first", Job("wait", "hello-1199"), Owner("u1"))
sleep(0.01)                                          # the queue goes by the time of the submit
submit_queued_task(web, "q", "second", Job("hog", "x"), Owner("u1"))
consume!(setup!(App()); store, queues = ["q" => 1], log_runs = true)
"""

dir = mktempdir()
log = joinpath(dir, "consumer.log")
cmd = `$(Base.julia_cmd()) --code-coverage=none --threads=1,2 --startup-file=no --project=$(Base.active_project()) -e $CONSUMER`
cmd = addenv(cmd, "DIR" => dir, "E2E_SETUP" => joinpath(@__DIR__, ".helpers", "consumer_e2e_setup.jl"))
proc = run(pipeline(ignorestatus(cmd); stdout = log, stderr = log, append = true); wait = false)
try
    @test wait_log(log, "the job says hello-1199"; seconds = 180.0)      # from the once-a-second flush
    @test occursin("consumer started", read(log, String))
    @test process_running(proc)
    touch(joinpath(dir, "go"))
    @test timedwait(() -> isfile(joinpath(dir, "hogging")), 60.0; pollint = 0.05) === :ok
finally
    stop_child(proc)
end
text = read(log, String)
finished = occursin("Nitro.Workers: run finished", text) && occursin("job = \"wait\"", text)
finished || println("the log holds:\n", text)
@test finished                                       # the first run's `log_runs` line
@test !occursin("consumer stopped", text)            # it was killed, not stopped
end

@testitem "The consumer's log flush: started only for a file, and stopped with the consumer (#1199)" tags=[:core, :workers] setup=[NitroCommon, SharedClaimStore] begin
using Test
using Nitro
using Nitro.Workers
const W = Nitro.Workers

app = App()
declare_queues!(app, ["q" => External(on_lease_expiry = :fail)])
run_once() = W._start_consumer(app; store = SharedStore(), queues = ["q" => 1], require_interactive = false)
stop!(c) = (W._request_stop!(c); W._drain!(c))

file = open(tempname(), "w")
c = redirect_stdout(run_once, file)
flush_stop = c.log_flush_stop
@test flush_stop isa Function
@test flush_stop.active[] !== nothing
stop!(c)
@test c.log_flush_stop === nothing
@test flush_stop.active[] === nothing
close(file)

pipe = Pipe()
c = redirect_stdio(run_once; stdout = pipe, stderr = pipe)
@test c.log_flush_stop === nothing                   # a pipe is written at once
stop!(c)
end
