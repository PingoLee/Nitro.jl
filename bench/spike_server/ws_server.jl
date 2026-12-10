# A WebSocket echo server for bench/spike_server/ws_bench.sh (#1021 step 5): `MODE=serve` runs
# `serve` (HTTP.jl's listener), `MODE=h1` Nitro's own HTTP/1.1 loop (`Nitro._serve_h1`). Both hand
# the handler a `Nitro.WebSocket`. Stops on SIGTERM.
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
start = MODE == "h1" ? Nitro._serve_h1 : MODE == "serve" ? Nitro.serve : error("MODE=$MODE")
start(app; host = "127.0.0.1", port = PORT, show_banner = false, access_log = nothing, show_errors = false)
