# Probe for `test/precompile_h1_warmth_tests.jl` (#1021 step 7): one fresh process, run under
# `--trace-compile=stderr`, that serves an app with `serve` (Nitro's own HTTP/1.1 loop since #1021
# step 9) and sends it its first requests over a socket. The trace names every method compiled here, so the test can read whether
# the loop's request path was already in Nitro's package image.
#
# Usage: julia --project=<env> --trace-compile=stderr precompile_h1_warmth_probe.jl <shape>
#   default  `serve`'s default shape, the one Nitro's own workload warms
#   mw       the same app with one user middleware: a pipeline type no workload has seen, the
#            control that shows the check can see a miss
#
# Lives under `test/.helpers/` so test discovery prunes it, and is named `*_probe.jl`, as
# `precompile_warmth_probe.jl` is.

using Nitro, Sockets

const SHAPE = ARGS[1]
SHAPE in ("default", "mw") || error("unknown shape $(SHAPE)")

probe_handler(req) = Res.send("ok")
probe_mw(handle) = req -> handle(req)

app = App()
urlpatterns(app, "", path("/probe", probe_handler; method = "GET"))

# The keywords Nitro's workload passes (`_h1_precompile_workload`), so the start-up path is the
# cached one too and only the request path is under test.
server = SHAPE == "default" ?
    serve(app; host = "127.0.0.1", port = 0, async = true, show_banner = false) :
    serve(app; host = "127.0.0.1", port = 0, async = true, show_banner = false,
                    middleware = (probe_mw,))
try
    sock = Sockets.connect(Sockets.localhost, server.port)
    try
        # A GET with no body and a POST-free keep-alive pair, then a close: the path every request takes.
        write(sock, "GET /probe HTTP/1.1\r\nHost: localhost\r\n\r\n")
        write(sock, "GET /probe HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        out = read(sock, String)
        count("HTTP/1.1 200 ", out) == 2 || error("probe: expected two 200s, got:\n", out)
    finally
        close(sock)
    end
finally
    terminate(app)
end
println("probe ok")
