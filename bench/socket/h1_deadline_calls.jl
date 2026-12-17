# How many socket-deadline calls Nitro's HTTP/1.1 loop makes per keep-alive request, and how many of
# them change Reseau's timer heap (#947, #1068). Untimed: it counts, it does not measure.
#
#   julia --project=<a Nitro checkout> bench/socket/h1_deadline_calls.jl [requests=1000]
#
# Every Reseau deadline call (`set_deadline!`, `set_read_deadline!`, `set_write_deadline!`) goes
# through `IOPoll._set_deadline_impl!`. This script adds a more specific method of it, for an
# `Int64` deadline, which counts the call, classifies it the way the implementation does (a heap
# change, or an early return because the descriptor already holds that deadline), and then runs
# the original. The client is a `Sockets` (libuv) socket, so every call counted is the server's.
# It serves `serve`'s default timeouts (15 s head, 120 s idle) and a route that answers "ok", sends
# one request to warm up, then the measured requests on one kept-alive connection, and prints the
# calls and heap changes per request. It runs against any checkout, so the same file counts the
# base and the change.
using Nitro, Sockets
const NC = Nitro.Core
const IOP = NC.Reseau.IOPoll

const CALLS = Threads.Atomic{Int}(0)
const HEAP = Threads.Atomic{Int}(0)

function IOP._set_deadline_impl!(fd::IOP.FD, deadline_ns::Int64, mode::IOP.PollMode.T)
    Threads.atomic_add!(CALLS, 1)
    pd = fd.pd
    target = deadline_ns == 0 ? Int64(0) : deadline_ns <= Int64(time_ns()) ? Int64(-1) : deadline_ns
    rd = mode == IOP.PollMode.READ || mode == IOP.PollMode.READWRITE
    wr = mode == IOP.PollMode.WRITE || mode == IOP.PollMode.READWRITE
    changes = (rd && (@atomic pd.rd_ns) != target) || (wr && (@atomic pd.wd_ns) != target)
    changes && Threads.atomic_add!(HEAP, 1)
    return invoke(IOP._set_deadline_impl!, Tuple{IOP.FD, Integer, IOP.PollMode.T}, fd, deadline_ns, mode)
end

n = parse(Int, get(ARGS, 1, "1000"))
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/ok", req -> "ok"; method = "GET"))
h1 = NC._listen_h1(NC._pipeline_for(app; access_log = nothing), "127.0.0.1", 0)   # serve's defaults
sock = Sockets.connect(Sockets.localhost, h1.port)
req = "GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n"
function one!(sock)
    write(sock, req)
    got = UInt8[]
    while !endswith(String(copy(got)), "\r\n\r\nok")
        append!(got, readavailable(sock))
    end
end
one!(sock)
sleep(0.2)   # the warm-up's idle deadline is set before its counters are read
CALLS[] = 0; HEAP[] = 0
for _ in 1:n
    one!(sock)
end
sleep(0.2)   # the last response's idle deadline, set after its bytes went out
calls, heap = CALLS[], HEAP[]
close(sock)
NC.AppContext._shutdown_server(h1; timeout = 5.0)
swept = isdefined(NC, :_h1_sweep!) ? "the sweep (#1068)" : "exact Reseau deadlines"
println("requests=$n deadline_calls=$calls ($(round(calls / n; digits = 3))/request) ",
        "heap_changes=$heap ($(round(heap / n; digits = 3))/request) head_and_idle=$swept")
