# N clients of one SSE stream each, for bench/spike_server/stream_bench.sh (#1021 step 4).
#
#   julia --project=bench --threads=4 bench/spike_server/sse_client.jl <port> <N> <rate> <seconds>
#
# Each client opens its own raw connection to `/sse?rate=<rate>&n=…`, reads the stream and parses
# each `data:` line, the producer's `time_ns()` (stream_server.jl). It counts the events received in
# the measured window (after a 2 s ramp, for `seconds`), and the produce-to-receive latency of each:
# `time_ns()` when the line is parsed, minus the value on it. One clock: both processes run on this
# machine. Prints one tab-separated line: N, events received in the window, events per second, the
# latency p50, p99 and max in ms, and the clients that ended early (a stream that closed or failed).

using Sockets

port = parse(Int, ARGS[1])
N = parse(Int, ARGS[2])
rate = parse(Float64, ARGS[3])
seconds = parse(Float64, ARGS[4])
const RAMP_S = 2.0
n_events = ceil(Int, rate * (RAMP_S + seconds + 5))      # outlives the window

const t_start = Ref(UInt64(0))
const t_end = Ref(UInt64(0))
lat = [Float64[] for _ in 1:N]
counts = zeros(Int, N)
early = Threads.Atomic{Int}(0)

function client(i)
    sock = Sockets.connect("127.0.0.1", port)
    try
        write(sock, "GET /sse?rate=$(rate)&n=$(n_events) HTTP/1.1\r\nHost: localhost\r\n\r\n")
        while !eof(sock)
            line = readline(sock)
            startswith(line, "data: ") || continue
            now = time_ns()
            now > t_end[] && return
            now < t_start[] && continue
            sent = tryparse(UInt64, line[7:end])
            sent === nothing && continue
            push!(lat[i], (now - sent) / 1e6)
            counts[i] += 1
        end
        Threads.atomic_add!(early, 1)
    catch
        Threads.atomic_add!(early, 1)
    finally
        close(sock)
    end
end

t_start[] = time_ns() + round(UInt64, RAMP_S * 1e9)
t_end[] = t_start[] + round(UInt64, seconds * 1e9)
tasks = [Threads.@spawn client(i) for i in 1:N]
for t in tasks
    timedwait(() -> istaskdone(t), RAMP_S + seconds + 30)
end
all_lat = sort!(reduce(vcat, lat; init = Float64[]))
q(p) = isempty(all_lat) ? NaN : all_lat[clamp(ceil(Int, p * length(all_lat)), 1, length(all_lat))]
total = sum(counts)
println(join((N, total, round(total / seconds; digits = 1), round(q(0.5); digits = 2), round(q(0.99); digits = 2),
              round(isempty(all_lat) ? NaN : last(all_lat); digits = 2), early[]), '\t'))
