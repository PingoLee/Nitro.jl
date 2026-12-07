# GC probe for bench/spike_server/realapp_tp.sh (`GC_PROBE=1`, #1017): loaded with `julia -L` before
# the realapp's entry script, on both sides alike, so neither `main.jl` nor `main_spike.jl` changes.
#
# - `GC.enable_logging(true)`: every collection writes one `GC: pause <ms>ms. collected <MB>MB.
#   incr|full` line (and its heap stats) to the server's stderr, which realapp_tp.sh captures.
# - One task, parked in `accept` on 127.0.0.1:$GC_PROBE_PORT (default 18799). Per connection it
#   reads one label line, and answers one line, `GCPROBE <label> t_ns=… <field>=…`, with every field
#   of `Base.gc_num()` and `Base.gc_live_bytes()`. The same line goes to stderr in a single write, so
#   the GC log lines between a run's `before` and `after` labels are that run's collections.
#
# Nothing here runs per request: between two snapshots the task is parked in `accept`. Bench only.
module GCProbe

using Sockets

function snapshot(label::AbstractString)::String
    g = Base.gc_num()
    io = IOBuffer()
    print(io, "GCPROBE ", replace(label, r"\s" => "_"), " t_ns=", time_ns())
    for f in fieldnames(typeof(g))
        print(io, ' ', f, '=', getfield(g, f))
    end
    print(io, " live_bytes=", Base.gc_live_bytes())
    return String(take!(io))
end

function serve_probe(server)
    while true
        sock = try
            accept(server)
        catch
            return nothing           # the listener closed: the process is ending
        end
        try
            line = snapshot(readline(sock))
            write(Core.stderr, line * "\n")
            write(sock, line * "\n")
        catch err
            write(Core.stderr, "GCPROBE failed: " * string(nameof(typeof(err))) * "\n")
        finally
            close(sock)
        end
    end
end

const PORT = parse(Int, get(ENV, "GC_PROBE_PORT", "18799"))
const SERVER = listen(ip"127.0.0.1", PORT)
const TASK = Threads.@spawn :default serve_probe(SERVER)
GC.enable_logging(true)

end # module
