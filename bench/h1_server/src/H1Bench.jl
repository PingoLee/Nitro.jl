"""
    H1Bench

Bench only (#1021 steps 2 and 3): serves an app on Nitro's own HTTP/1.1 server (the connection loop
in src/core/h1server.jl), so the harness the spike built (bench/spike_server/, #1017) compares
HTTP.jl's server with Nitro's on the same app.

Since #1021 step 3 Nitro's server takes the listener's own slot in `serve`'s start-up order through
the internal `Nitro._serve_h1(app; …)`: the same keywords, lifecycle, start-up hooks, `terminate`
and drain as `serve`, with `app.service.server[]` holding the server. Step 2's seam (a
`serve(handler = capture(…))` whose start task waited on `serve`'s own HTTP.jl listener) is gone, and
so is that unused listener. The bench entries call `_serve_h1` directly, or through `serve_h1` below.

It replaces `SpikeServer` in the bench entries (`bench/juliac/app_spike.jl`,
`bench/juliac/realapp/main_spike.jl`, `bench/socket/server.jl`'s `spike` modes); the entries and
modes keep their names, so the scripts that run them do not change. `SpikeServer` stays in the tree,
unused, as a reference until #1021 step 9 deletes it.

It is a package so the loop is compiled in a package image, as the spike's was (#827): the workload
serves two requests over loopback through `_serve_h1`, and `precompile_h1(app; kwargs...)` compiles
the loop for an app's own pipeline type through `Nitro.Core._precompile_h1`, which #1021 step 7
moves into Nitro's own workload behind `precompile_server`.
"""
module H1Bench

using Nitro
using PrecompileTools: @setup_workload, @compile_workload
const NC = Nitro.Core
const TCP = NC.Reseau.TCP

"""
    serve_h1(app; port, timeouts = true, kwargs...)

`Nitro._serve_h1(app; host = "127.0.0.1", port, kwargs...)`. `timeouts = false` starts it with no
deadline, as `serve(read_header_timeout = 0, idle_timeout = 0)` does on HTTP.jl (the
`spike_notimeouts` mode).
"""
serve_h1(app::Nitro.App; port::Integer, timeouts::Bool = true, kwargs...) =
    Nitro._serve_h1(app; host = "127.0.0.1", port = Int(port),
                    (timeouts ? (;) : (; read_header_timeout = 0, idle_timeout = 0))..., kwargs...)

# ── Precompilation ───────────────────────────────────────────────────────────────────────────

"""
    precompile_h1(app; kwargs...) -> Bool

Compile, without running, what Nitro's server runs for `_serve_h1(app; kwargs...)`: the loop for
the pipeline `serve` builds from these keywords (`_pipeline_for`).
"""
precompile_h1(app::Nitro.App; kwargs...)::Bool = NC._precompile_h1(typeof(NC._pipeline_for(app; kwargs...)))

const WORKLOAD_TIMEOUT_NS = Int64(30_000_000_000)

_workload_get(req) = Nitro.Res.send("ok")
_workload_post(req) = Nitro.Res.send(string(length(req.body)))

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
    precompile_h1(app; access_log = false) || error("H1Bench.precompile_h1: a signature no longer applies")
    server = serve_h1(app; port = 0, async = true, show_banner = false, access_log = false)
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
        # The drain `terminate` runs, bounded by `shutdown_timeout`.
        Nitro.terminate(app)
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

end # module H1Bench
