# N WebSocket clients against ws_server.jl, each in a closed loop (send a small message, wait for
# its echo) for SECONDS. Prints one TSV line: clients, messages, messages/s, round-trip p50, p99 and
# max in ms, and the clients that failed. HTTP.jl's client.
#
#   julia --project=bench --threads=4 bench/spike_server/ws_client.jl <port> <N> <seconds> [bytes=32]
using HTTP

port, n, seconds = parse(Int, ARGS[1]), parse(Int, ARGS[2]), parse(Float64, ARGS[3])
nbytes = length(ARGS) >= 4 ? parse(Int, ARGS[4]) : 32
payload = repeat("x", nbytes)
rtts = [Float64[] for _ in 1:n]
failed = Threads.Atomic{Int}(0)
ready = Threads.Atomic{Int}(0)
go = Base.Event()
deadline = Ref(0.0)
tasks = map(1:n) do i
    Threads.@spawn try
        HTTP.WebSockets.open("ws://127.0.0.1:$port/ws") do ws
            Threads.atomic_add!(ready, 1)
            wait(go)
            mine = rtts[i]
            while time() < deadline[]
                t0 = time_ns()
                HTTP.WebSockets.send(ws, payload)
                HTTP.WebSockets.receive(ws)
                push!(mine, (time_ns() - t0) / 1e6)
            end
        end
    catch
        Threads.atomic_add!(failed, 1)
        Threads.atomic_add!(ready, 1)
    end
end
t_open = time()
while ready[] < n && time() - t_open < 60
    sleep(0.05)
end
deadline[] = time() + seconds
t0 = time()
notify(go)
foreach(wait, tasks)
elapsed = time() - t0
all_rtt = sort!(reduce(vcat, rtts; init = Float64[]))
q(p) = isempty(all_rtt) ? NaN : all_rtt[clamp(ceil(Int, p * length(all_rtt)), 1, length(all_rtt))]
println(join((n, length(all_rtt), round(length(all_rtt) / elapsed; digits = 1), round(q(0.5); digits = 3),
              round(q(0.99); digits = 3), round(isempty(all_rtt) ? NaN : last(all_rtt); digits = 3), failed[]), '\t'))
