"""
    H1Bench

Bench only (#1021 step 2): plugs Nitro's own HTTP/1.1 server (`Nitro.Core._listen_h1`, the
connection loop in src/core/h1server.jl) into an app served by `serve`, so the harness the spike
built (bench/spike_server/, #1017) compares HTTP.jl's server with Nitro's on the same app:

    serve(app; port = 0, handler = H1Bench.capture(8080; app))

`serve` calls the handler once with the pipeline it built, and still runs everything it runs: the
lifecycle, the start-up hooks, the middleware, and its own HTTP.jl listener on an ephemeral port
nobody uses. `capture` waits for that listener (`app.service.server[]`, as the spike did, #835) and
then starts Nitro's server on `127.0.0.1:port` with `serve`'s defaults. That seam goes in #1021
step 3, when Nitro's server takes the listener's own slot in `serve`'s start-up order.

It replaces `SpikeServer` in the bench entries (`bench/juliac/app_spike.jl`,
`bench/juliac/realapp/main_spike.jl`, `bench/socket/server.jl`'s `spike` modes); the entries and
modes keep their names, so the scripts that run them do not change. `SpikeServer` stays in the tree,
unused, as a reference until #1021 step 9 deletes it.

It is a package so the loop is compiled in a package image, as the spike's was (#827): the workload
serves two requests over loopback, and `precompile_h1(app; kwargs...)` compiles the loop for an
app's own pipeline type through `Nitro.Core._precompile_h1`, which #1021 step 7 moves into Nitro's
own workload behind `precompile_server`.
"""
module H1Bench

using Nitro
using PrecompileTools: @setup_workload, @compile_workload
const NC = Nitro.Core
const HTTP = NC.HTTP
const TCP = NC.Reseau.TCP

"""
    capture(port; app, timeouts = true) -> handler

A `serve(handler = …)` value: called once by `serve` with its pipeline, it starts Nitro's server on
`127.0.0.1:port` once `serve`'s own listener is up, and returns a stream handler for that listener
that answers `503`. `timeouts = false` starts it with no deadline, as
`serve(read_header_timeout = 0, idle_timeout = 0)` does on HTTP.jl.
"""
capture(port::Integer; app::Nitro.App, timeouts::Bool = true) = Capture(Int(port), app, timeouts)

struct Capture
    port::Int
    app::Nitro.App
    timeouts::Bool
end

# What HTTP.jl's own listener calls; its type does not depend on the pipeline's.
struct Stub <: Function end
function (::Stub)(stream::HTTP.Stream)
    HTTP.setstatus(stream, 503)
    HTTP.startwrite(stream)
    return nothing
end

function (c::Capture)(pipeline::P) where {P}
    spawn!(StartTask{P}(c.app, pipeline, c.port, c.timeouts), :default)
    return Stub()
end

function spawn!(f::Function, pool::Symbol)::Task
    task = Task(f)
    task.sticky = false
    Threads._spawn_set_thrpool(task, pool)
    schedule(task)
    return task
end

# `serve`'s defaults (`DEFAULT_MAX_BODY_BYTES`, the parser's limits, the head and idle timeouts),
# or no timeout at all.
options(timeouts::Bool)::NC.H1Options =
    NC.H1Options(timeouts ? NC.H1Timeouts() : NC.H1Timeouts(read_header_ns = 0, idle_ns = 0), NC.Util.HTTP1Limits(),
                 Int64(NC.DEFAULT_MAX_BODY_BYTES), Pair{String,String}[])

struct StartTask{P} <: Function
    app::Nitro.App
    pipeline::P
    port::Int
    timeouts::Bool
end
function (t::StartTask)()
    try
        while t.app.service.server[] === nothing
            sleep(0.001)
        end
        start!(t.pipeline, t.port, t.timeouts)
    catch err
        write(Core.stderr, "h1bench: the start task failed: " * String(nameof(typeof(err))) * "\n")
        rethrow()
    end
    return nothing
end

"Start Nitro's server for `pipeline` on `127.0.0.1:port` (`0` for an ephemeral port)."
function start!(pipeline::P, port::Int, timeouts::Bool; quiet::Bool = false) where {P}
    server = NC._h1_start(pipeline, "127.0.0.1", port, options(timeouts), true, 128)
    quiet || @info "h1bench: listening" port = server.port interactive = Threads.nthreads(:interactive) timeouts
    return server
end

# ── Precompilation ───────────────────────────────────────────────────────────────────────────

# The pipeline `serve(app; kwargs...)` builds, as `Nitro.precompile_server` reads it, and the HTTP.jl
# listener `serve` still opens around the `Stub`.
struct Recorder
    pipeline::Base.RefValue{Any}
end
(r::Recorder)(pipeline) = (r.pipeline[] = pipeline; Stub())

function pipeline_for(app::Nitro.App; kwargs...)
    rec = Recorder(Ref{Any}(nothing))
    listener, stub = NC._serve_listener_for(app; kwargs..., handler = rec)
    return rec.pipeline[], listener, stub
end

"""
    precompile_h1(app; kwargs...) -> Bool

Compile, without running, what Nitro's server runs for `serve(app; kwargs..., handler =
capture(…))`, plus HTTP.jl's listener for the `Stub` (the seam's cost, not the server's).
"""
function precompile_h1(app::Nitro.App; kwargs...)::Bool
    pipeline, listener, stub = pipeline_for(app; kwargs...)
    P = typeof(pipeline)
    ok = NC._precompile_h1(P)
    ok &= precompile(Tuple{StartTask{P}})
    ok &= precompile(start!, (P, Int, Bool))
    return ok & NC._precompile_listener(listener, stub)
end

const WORKLOAD_TIMEOUT_NS = Int64(30_000_000_000)

_workload_get(req) = Nitro.Res.send("ok")
_workload_post(req) = Nitro.Res.send(string(length(req.body)))

function _workload_wait(done, what::String)
    Base.timedwait(done, WORKLOAD_TIMEOUT_NS / 1e9; pollint = 0.001) === :ok ||
        error("H1Bench workload: timed out waiting for ", what)
    return nothing
end

function _workload_response!(client::TCP.Conn, buf::Vector{UInt8})::String
    empty!(buf)
    chunk = Vector{UInt8}(undef, 4096)
    while true
        text = String(copy(buf))
        e = findfirst("\r\n\r\n", text)
        if e !== nothing
            m = match(r"\r\nContent-Length: (\d+)\r\n"i, text)
            m === nothing && error("H1Bench workload: a response without Content-Length")
            length(buf) >= last(e) + parse(Int, m.captures[1]) && return text
        end
        n = readbytes!(client, chunk, length(chunk); all = false)
        n == 0 && error("H1Bench workload: the connection closed early")
        append!(buf, view(chunk, 1:n))
    end
end

function _workload()
    app = Nitro.App()
    Nitro.urlpatterns(app, "",
                      Nitro.path("/w", _workload_get; method = "GET"),
                      Nitro.path("/w", _workload_post; method = "POST"))
    precompile_h1(app) || error("H1Bench.precompile_h1: a signature no longer applies")
    pipeline, _, _ = pipeline_for(app)
    server = start!(pipeline, 0, true; quiet = true)
    try
        client = TCP.connect("tcp", string("127.0.0.1:", server.port); timeout_ns = WORKLOAD_TIMEOUT_NS)
        try
            TCP.set_deadline!(client, Int64(time_ns()) + WORKLOAD_TIMEOUT_NS)
            buf = UInt8[]
            write(client, "GET /w HTTP/1.1\r\nHost: localhost\r\n\r\n")
            startswith(_workload_response!(client, buf), "HTTP/1.1 200") ||
                error("H1Bench workload: GET was not answered 200")
            write(client, "POST /w HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n" *
                          "Connection: close\r\n\r\nhello")
            startswith(_workload_response!(client, buf), "HTTP/1.1 200") ||
                error("H1Bench workload: POST was not answered 200")
        finally
            close(client)
        end
    finally
        close(server)
        _workload_wait(() -> istaskdone(server.accept_task[]), "the accept task")
        _workload_wait(() -> NC._h1_open_connections(server) == 0, "the connection task")
    end
    return nothing
end

# Only while this package's own image is built (`incremental`): a JuliaC build that loads the
# package from source segfaulted on the spike's live-socket workload (bench/spike_server/README.md).
if Base.JLOptions().incremental == 1
    @setup_workload begin
        @compile_workload begin
            Base.CoreLogging.with_logger(_workload, Base.CoreLogging.NullLogger())
        end
    end
end

end # module
