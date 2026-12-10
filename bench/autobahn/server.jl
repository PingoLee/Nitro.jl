# The echo server Autobahn's fuzzing client tests (#1021 step 5): every message a WEBSOCKET route
# receives is sent back as it came. `MODE=serve` runs it on `serve` (HTTP.jl's listener),
# `MODE=h1` on Nitro's own HTTP/1.1 loop (`Nitro._serve_h1`, reachable from tests and bench/ only
# until #1021 step 9). Prints `ready <port>` once it listens; stops on SIGTERM or stdin EOF.
#
#   julia --project=bench bench/autobahn/server.jl          # MODE and PORT from the environment
using Nitro

const MODE = get(ENV, "MODE", "serve")
const PORT = parse(Int, get(ENV, "PORT", "9001"))

function echo(ws::Nitro.WebSocket)
    try
        for msg in ws
            Nitro.WebSockets.send(ws, msg)
        end
    catch e
        e isa Nitro.WebSocketError || rethrow()
    end
    return nothing
end

app = App()
urlpatterns(app, "", path("/", echo; method = "WEBSOCKET"))
start = MODE == "h1" ? Nitro._serve_h1 : MODE == "serve" ? Nitro.serve : error("MODE=$MODE: expected serve or h1")
start(app; host = "127.0.0.1", port = PORT, async = true, show_banner = false, access_log = nothing,
      show_errors = false)
println("ready $PORT")
flush(stdout)
try
    read(stdin)                 # until the driver closes our stdin
catch
end
terminate(app)
