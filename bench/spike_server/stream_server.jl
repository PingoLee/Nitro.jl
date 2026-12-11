# The two bodies the spike answered 500, for bench/spike_server/stream_bench.sh (#1021 step 4), served
# by `serve`. Since #1021 step 9 `serve` is Nitro's own HTTP/1.1 loop and `MODE=h1` is the same server;
# on a checkout before it, `serve` is HTTP.jl's and `h1` the loop (`_serve_h1`).
#
#   MODE=serve|h1 PORT=18750 FILES=<dir> julia --project=bench --threads=8,1 bench/spike_server/stream_server.jl
#
# - `/sse?rate=R&n=N`: an `Res.sse` stream of N events, R per second (`Res.pause` between them), each
#   carrying the producer's `time_ns()` when it wrote it, so a client on the same machine reads the
#   produce-to-receive latency off the event (one CLOCK_MONOTONIC for both processes on Linux).
# - `/files/<name>`: a static mount of FILES with `stream_threshold = 1 MiB`, so every file over it
#   is streamed (Nitro's `SeekableFileBody`, in 64 KiB chunks).
# - `/plaintext`: for a warm-up and a sanity check.
#
# `serve`'s defaults otherwise (the 15 s head and 120 s idle timeouts, no access log). The server
# parks after it starts; the script stops it.

using Nitro
using Nitro: HTTP

const MODE = get(ENV, "MODE", "serve")
const PORT = parse(Int, get(ENV, "PORT", "18750"))
const FILES = get(ENV, "FILES", "")
MODE in ("serve", "h1") || error("MODE must be serve or h1, got $(MODE)")
isdir(FILES) || error("FILES must name a directory of files to serve, got $(repr(FILES))")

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

app = App()
urlpatterns(app, "",
    path("/sse", sse; method = "GET"),
    path("/plaintext", req -> Res.send("Hello, World!"); method = "GET"))
staticfiles(app, FILES, "files"; stream_threshold = 1024 * 1024)

serve_fn = MODE == "h1" && isdefined(Nitro, :_serve_h1) ? getfield(Nitro, :_serve_h1) : serve
serve_fn(app; host = "127.0.0.1", port = PORT, async = true, show_banner = false, access_log = nothing)
@info "stream_server ready" mode = MODE port = PORT threads = (Threads.nthreads(:default), Threads.nthreads(:interactive))
wait(Timer(typemax(Int32)))
