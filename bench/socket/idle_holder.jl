# Hold N idle keep-alive connections open to a server (#1068): each sends one `GET /plaintext`,
# reads its response, and then sends nothing, so the server keeps it `IDLE` with an idle deadline,
# the connections its timeout sweeper walks every second. Prints `held <n>` once they are all open,
# then waits until killed. A connection the server closes is not reopened.
#
#   PORT=8080 julia bench/socket/idle_holder.jl 5000
using Sockets
n = parse(Int, get(ARGS, 1, "5000"))
port = parse(Int, get(ENV, "PORT", "8080"))
req = "GET /plaintext HTTP/1.1\r\nHost: localhost\r\n\r\n"
socks = Vector{TCPSocket}(undef, n)
for i in 1:n
    s = Sockets.connect(Sockets.localhost, port)
    write(s, req)
    got = UInt8[]
    while !occursin("\r\n\r\n", String(copy(got)))
        append!(got, readavailable(s))
    end
    socks[i] = s
end
println("held ", n)
flush(stdout)
wait(Base.Event())
