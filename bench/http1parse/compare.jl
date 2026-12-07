# Nitro's HTTP/1.1 head parser against HTTP.jl's request reader, on the same two requests
# (#1021 step 1). A measurement, not a gate: the gate is test/http1_parser_tests.jl's allocation
# probe.
#
#     bench/socket/quiet.sh http1parse julia --project=. bench/http1parse/compare.jl [rounds] [iters]
#
# Runs in the package's own environment (Nitro and HTTP, nothing else). Three readers, each parsing
# a request head that is already in memory, which is what the server pays per request on its
# connection task:
#   nitro             `Util.parse_request_head!`, its scanner reused across requests, as step 2's
#                     loop will reuse it;
#   httpjl_server     HTTP.jl's server path: `HTTP.read_request` on a `_ConnReader` whose buffer
#                     already holds the head (the setup of bench/suite/httpparse.jl: a loopback
#                     pair, never read, because the head ends in CRLFCRLF);
#   httpjl_iobuffer   `HTTP.read_request(IOBuffer(bytes))`, the reader the test suite compares with.
# Each line prints the minimum over `rounds` rounds of the mean time of `iters` parses, and the
# minimum allocation count and bytes of one parse. The body is not read on any side.

using Nitro
using HTTP
using Printf

const U = Nitro.Core.Util
const ROUNDS = parse(Int, get(ARGS, 1, "40"))
const ITERS = parse(Int, get(ARGS, 2, "20000"))

req_bytes(lines, body = "") = Vector{UInt8}(codeunits(join(lines, "\r\n") * "\r\n\r\n" * body))

# The two requests of the allocation probe (test/http1_parser_tests.jl).
const GET_ = req_bytes(["GET /api/items?page=2 HTTP/1.1", "Host: 127.0.0.1:8080", "User-Agent: Mozilla/5.0 (X11; Linux x86_64)",
                        "Accept: text/html,application/xhtml+xml", "Accept-Language: en-US,en;q=0.5", "Accept-Encoding: gzip, deflate",
                        "Connection: keep-alive", "Cookie: session=abc123; theme=dark", "Cache-Control: no-cache", "sec-fetch-mode: navigate"])
const POST_ = req_bytes(vcat(["POST /api/items HTTP/1.1", "Host: 127.0.0.1:8080", "Content-Type: application/json", "Content-Length: 17",
                              "User-Agent: client/1.0", "Accept: application/json", "Authorization: Bearer token", "X-Request-Id: 42",
                              "Origin: http://127.0.0.1:8080", "Referer: http://127.0.0.1:8080/form"],
                             ["X-Custom-$i: value-$i" for i in 1:10]))

const TCP = HTTP.TCP
function conn_pair()
    listener = TCP.listen(TCP.loopback_addr(0); backlog = 16)
    addr = TCP.addr(listener)::TCP.SocketAddrV4
    t = Task(() -> TCP.accept(listener))
    schedule(t)
    client = TCP.connect(TCP.loopback_addr(Int(addr.port)))
    return fetch(t)::TCP.Conn, client, listener
end
const SERVER, CLIENT, LISTENER = conn_pair()

function nitro_parser(b)
    sc = U.HTTP1HeadScanner()
    lim = U.HTTP1Limits()
    n = length(b)
    return () -> (U.parse_request_head!(sc, b, 1, n, lim)::U.HTTP1Head)
end
function httpjl_server(b)
    r = HTTP._ConnReader(copy(b), 1, length(b), SERVER)
    n = length(b)
    return () -> begin
        r.next = 1
        r.stop = n
        HTTP.read_request(r)
    end
end
httpjl_iobuffer(b) = () -> HTTP.read_request(IOBuffer(b))

function measure(f)
    f()
    best = typemax(Float64)
    for _ in 1:ROUNDS
        t = time_ns()
        for _ in 1:ITERS
            Base.donotdelete(f())
        end
        best = min(best, (time_ns() - t) / ITERS)
    end
    count = minimum(@allocations(f()) for _ in 1:5)
    bytes = minimum(@allocated(f()) for _ in 1:5)
    return best, count, bytes
end

println("julia ", VERSION, ", threads ", Threads.nthreads(), ", ", ROUNDS, " rounds x ", ITERS, " parses, loadavg ",
        strip(read("/proc/loadavg", String)))
for (label, b) in (("GET, 10 headers", GET_), ("POST, 19 headers", POST_))
    println(label, " (", length(b), " bytes)")
    rows = [(name, measure(make(b))) for (name, make) in (("nitro", nitro_parser), ("httpjl_server", httpjl_server),
                                                          ("httpjl_iobuffer", httpjl_iobuffer))]
    base = rows[2][2][1]
    for (name, (ns, count, bytes)) in rows
        @printf("  %-16s %8.1f ns   %4d allocs %6d bytes   %5.2fx httpjl_server\n", name, ns, count, bytes, ns / base)
    end
end
println("loadavg after ", strip(read("/proc/loadavg", String)))
