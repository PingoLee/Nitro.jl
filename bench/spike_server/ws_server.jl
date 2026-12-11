# A WebSocket echo server for bench/spike_server/ws_bench.sh (#1021 step 5). `MODE=serve` and
# `MODE=h1` both run `serve`, which is Nitro's own HTTP/1.1 loop since #1021 step 9 (until then
# `serve` was HTTP.jl's listener and `h1` the loop); `h1` stays so the harness keeps its sides.
# Against HTTP.jl, serve this script from a checkout before step 9 (ws_bench.sh's `BASE_ROOT`).
# The handler gets a `Nitro.WebSocket`. Stops on SIGTERM.
using Nitro

const MODE = get(ENV, "MODE", "serve")
const PORT = parse(Int, get(ENV, "PORT", "18760"))

function echo(ws::WebSocket)
    try
        for msg in ws
            Nitro.WebSockets.send(ws, msg)
        end
    catch e
        e isa WebSocketError || rethrow()
    end
    return nothing
end

app = App()
urlpatterns(app, "", path("/ws", echo; method = "WEBSOCKET"), path("/plaintext", req -> "ok"; method = "GET"))
start = MODE == "h1" ? Nitro.serve : MODE == "serve" ? Nitro.serve : error("MODE=$MODE")
start(app; host = "127.0.0.1", port = PORT, show_banner = false, access_log = nothing, show_errors = false)
