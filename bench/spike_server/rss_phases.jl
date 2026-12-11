# Resident memory of a server by phase, for bench/spike_server/rss_phases.sh (#1021 step 7): #1029's
# reading, made a script. It serves `/plaintext` and `/sse` (stream_server.jl's paced stream) on
# `serve` (`MODE=serve|h1`: both Nitro's own HTTP/1.1 loop since #1021 step 9; on a checkout before
# it, `serve` is HTTP.jl's server and `h1` the loop, `_serve_h1`), and prints a reading each time
# a line arrives on stdin:
#
#   <label>\t<VmRSS MiB>\t<VmHWM MiB>\t<live heap MiB>
#
# after a full `GC.gc()`, so the live heap is what is reachable, and the peak (`VmHWM`) is the
# process's high-water mark so far. Readings come from stdin, never from a request, so the reading
# before the first request compiles nothing on the server's request path.
#
#   MODE=serve|h1 PORT=18760 julia --project=bench --threads=8,1 bench/spike_server/rss_phases.jl < fifo

using Nitro
using Nitro: HTTP

const MODE = get(ENV, "MODE", "serve")
const PORT = parse(Int, get(ENV, "PORT", "18760"))
MODE in ("serve", "h1") || error("MODE must be serve or h1, got $(MODE)")

function sse(req::HTTP.Request)
    q = HTTP.queryparams(HTTP.URI(req.target))
    rate = parse(Float64, get(q, "rate", "10"))
    n = parse(Int, get(q, "n", "300"))
    interval = 1 / rate
    return Res.sse() do events
        for _ in 1:n
            write(events, SSEEvent(string(time_ns())))
            Res.pause(events, interval) || break
        end
    end
end

function status_mib(key::String)::Float64
    for line in eachline("/proc/self/status")
        startswith(line, key) || continue
        return parse(Int, split(line)[2]) / 1024        # kB
    end
    return NaN
end

function reading(label::AbstractString)::Nothing
    GC.gc(true)
    rss = status_mib("VmRSS:")
    hwm = status_mib("VmHWM:")
    live = Base.gc_live_bytes() / 2^20
    println(stdout, label, '\t', round(rss; digits = 1), '\t', round(hwm; digits = 1), '\t', round(live; digits = 1))
    flush(stdout)
    return nothing
end

app = App()
urlpatterns(app, "",
    path("/sse", sse; method = "GET"),
    path("/plaintext", req -> Res.send("Hello, World!"); method = "GET"))

serve_fn = MODE == "h1" && isdefined(Nitro, :_serve_h1) ? getfield(Nitro, :_serve_h1) : serve
serve_fn(app; host = "127.0.0.1", port = PORT, async = true, show_banner = false, access_log = nothing)
# The driver waits for the listening socket, then sends one line per reading; end of input stops.
for line in eachline(stdin)
    reading(strip(line))
end
terminate(app)
