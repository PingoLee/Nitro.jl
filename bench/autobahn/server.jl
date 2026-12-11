# The echo server Autobahn's fuzzing client tests (#1021 step 5): every message a WEBSOCKET route
# receives is sent back as it came. `MODE=serve` and `MODE=h1` both run it on `serve`, Nitro's own
# HTTP/1.1 loop since #1021 step 9 (until then `serve` was HTTP.jl's listener and `h1` the loop). Prints `ready <port>` once it listens; stops on SIGTERM or stdin EOF.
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
start = MODE == "h1" ? Nitro.serve : MODE == "serve" ? Nitro.serve : error("MODE=$MODE: expected serve or h1")
start(app; host = "127.0.0.1", port = PORT, async = true, show_banner = false, access_log = nothing,
      show_errors = false)
println("ready $PORT")
flush(stdout)
try
    read(stdin)                 # until the driver closes our stdin
catch
end
terminate(app)
