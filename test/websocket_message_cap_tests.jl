@testitem "WebSocket message cap: the assembly buffer never passes it (#1042)" tags=[:handler, :network] setup=[NitroCommon] begin
# A fragmented message is capped by its assembled bytes, checked before each fragment is appended
# (`_process_incoming_frame!`), so `fragment_payload` never holds more than the cap. Driven frame by
# frame on a WebSocket with a small cap, so the buffer can be read when the close is queued. The
# codec's header guard refuses first on the wire; this is the check behind it, which no read
# boundary can get past. The connection is a real loopback accept, since `WebSocket` holds a
# Reseau socket; no byte goes over it.
using Test
using Nitro
import Sockets
const W = Nitro.Core.WebSockets
const R = Nitro.Core.Reseau

const CAP = 1000
fr(op, n; fin) = W.WsFrame(fin, (false, false, false), op, UInt64(n), fill(UInt8('a' + n % 26), n))

listener = R.TCP.listen("tcp", "127.0.0.1:0"; backlog = 4, reuseaddr = false)
client = Sockets.connect(Sockets.IPv4(127, 0, 0, 1), Int(R.TCP.addr(listener).port))
tcp = R.TCP.accept(listener)
try
    fresh() = W.WebSocket(tcp; maxmessagesize = CAP)

    @testset "a message exactly at the cap is delivered whole" begin
        ws = fresh()
        for f in (fr(W.OP_TEXT, 400; fin = false), fr(W.OP_CONTINUATION, 400; fin = false),
                  fr(W.OP_CONTINUATION, 200; fin = true))
            W._process_incoming_frame!(ws, f)
        end
        @test ws.closebody === nothing
        msg = take!(ws.readchannel)
        @test msg isa String && sizeof(msg) == CAP
        @test isempty(ws.fragment_payload) && ws.fragment_opcode == 0x00
    end

    @testset "one byte over closes with 1009 before the append" begin
        ws = fresh()
        W._process_incoming_frame!(ws, fr(W.OP_BINARY, 600; fin = false))
        W._process_incoming_frame!(ws, fr(W.OP_CONTINUATION, 399; fin = false))
        @test ws.closebody === nothing && length(ws.fragment_payload) == 999
        W._process_incoming_frame!(ws, fr(W.OP_CONTINUATION, 2; fin = true))
        @test ws.closebody == W.CloseFrameBody(1009, "message too large")
        @test length(ws.fragment_payload) == 999            # the refused fragment was never appended
        @test length(ws.fragment_payload) <= CAP
        @test !isready(ws.readchannel)
    end

    @testset "a close behind the refused fragment does not replace its 1009" begin
        # Both in one read: once a close is queued, the frames after it are not processed.
        ws = fresh()
        W._process_incoming_frame!(ws, fr(W.OP_BINARY, 600; fin = false))
        W._process_incoming_frame!(ws, fr(W.OP_CONTINUATION, 401; fin = true))
        W._process_incoming_frame!(ws, W.WsFrame(true, (false, false, false), W.OP_CLOSE, UInt64(2), UInt8[0x03, 0xe8]))
        @test ws.closebody == W.CloseFrameBody(1009, "message too large")
        @test !(@atomic ws.writeclosed)                      # so the server still sends its 1009
    end

    @testset "a first fragment over the cap counts toward it" begin
        ws = fresh()
        W._process_incoming_frame!(ws, fr(W.OP_BINARY, CAP + 1; fin = false))
        @test ws.closebody == W.CloseFrameBody(1009, "message too large")
        @test isempty(ws.fragment_payload) && ws.fragment_opcode == 0x00
    end

    @testset "a control frame between fragments, and many fragments under the cap" begin
        ws = fresh()
        W._process_incoming_frame!(ws, fr(W.OP_BINARY, 1; fin = false))
        W._process_incoming_frame!(ws, W.WsFrame(true, (false, false, false), W.OP_PING, UInt64(1), UInt8[0x70]))
        for _ in 1:(CAP - 2)                                 # 1,000 one-byte fragments in all
            W._process_incoming_frame!(ws, fr(W.OP_CONTINUATION, 1; fin = false))
        end
        W._process_incoming_frame!(ws, fr(W.OP_CONTINUATION, 1; fin = true))
        @test ws.closebody === nothing
        @test length(take!(ws.readchannel)) == CAP
    end

    @testset "an unfragmented message is held to the frame cap only" begin
        ws = fresh()
        W._process_incoming_frame!(ws, fr(W.OP_BINARY, CAP + 1; fin = true))
        @test ws.closebody === nothing && length(take!(ws.readchannel)) == CAP + 1
    end
finally
    close(tcp)
    close(client)
    close(listener)
end
end

@testitem "WebSocket message cap on the wire: many small fragments, the 16 MiB cap, the frame cap (#1042)" tags=[:handler, :network, :slow] setup=[NitroCommon] begin
# Through `serve`, at the default caps (16 MiB per frame, 16 MiB per message). A raw client writes
# masked frames; the handler records what it received and the close it settled.
using Test
using Random
import Sockets
using Nitro
const W = Nitro.Core.WebSockets
const MiB = 1024 * 1024
@test W.DEFAULT_MAX_FRAME_SIZE == 16MiB && W.DEFAULT_MAX_MESSAGE_SIZE == 16MiB

const KEY = UInt8[0x37, 0xfa, 0x21, 0x3d]
# One masked client frame. `len` overrides the declared length, for a header sent alone.
function frame!(out::Vector{UInt8}, opcode::UInt8, payload::AbstractVector{UInt8}; fin = true, len = nothing)
    n = len === nothing ? length(payload) : len
    push!(out, (fin ? 0x80 : 0x00) | opcode)
    if n < 126
        push!(out, 0x80 | UInt8(n))
    elseif n <= 0xffff
        push!(out, 0x80 | 0x7e, UInt8(n >> 8), UInt8(n & 0xff))
    else
        push!(out, 0x80 | 0x7f)
        for i in 7:-1:0
            push!(out, UInt8((UInt64(n) >> (8i)) & 0xff))
        end
    end
    append!(out, KEY)
    k = length(out)
    resize!(out, k + length(payload))
    @inbounds for (i, b) in enumerate(payload)
        out[k + i] = b ⊻ KEY[mod1(i, 4)]
    end
    return out
end
# A message in fragments of `piece` bytes; `ends = false` leaves it open after the last one.
function fragmented(opcode::UInt8, payload::Vector{UInt8}, piece::Int; ends::Bool = true)
    out = UInt8[]
    n = cld(length(payload), piece)
    for p in 1:n
        frame!(out, p == 1 ? opcode : 0x00, view(payload, (p-1)*piece+1:min(p*piece, length(payload)));
               fin = ends && p == n)
    end
    return out
end
bytes_of(m) = m isa String ? Vector{UInt8}(codeunits(m)) : m
const CLOSE_OK = frame!(UInt8[], 0x08, UInt8[0x03, 0xe8])

received_log = Channel{Any}(Inf)
function record(ws::Nitro.WebSocket)
    got = Any[]
    try
        for msg in ws
            push!(got, msg)
        end
    catch e
        e isa Nitro.WebSocketError || rethrow()
    finally
        cb = ws.closebody
        put!(received_log, (got, cb === nothing ? nothing : (cb.code, cb.reason)))
    end
end
app = App()
urlpatterns(app, "", path("/ws", record; method = "WEBSOCKET"))
port = get_free_port()
Nitro.serve(app; host = HOST, port, async = true, show_banner = false, show_errors = false, access_log = nothing)

# The handshake, the bytes, and the close code the client reads first (`nothing` if none came).
# Several parts are written 0.2 s apart, so the last one reaches the server in a read of its own.
function exchange(parts::Vector{UInt8}...)
    sock = Sockets.connect(Sockets.localhost, port)
    try
        write(sock, "GET /ws HTTP/1.1\r\nHost: $HOST:$port\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" *
                    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
        @test startswith(readuntil(sock, "\r\n\r\n"), "HTTP/1.1 101")
        buf = UInt8[]
        reader = @async try
            while !eof(sock)
                append!(buf, readavailable(sock))
            end
        catch
        end
        try
            for (i, bytes) in enumerate(parts)
                i > 1 && sleep(0.2)
                write(sock, bytes); flush(sock)
            end
        catch                                   # the server closed while the client still wrote
        end
        timedwait(() -> istaskdone(reader), 30.0; pollint = 0.01)
        # The handler sends nothing, so the first server frame is the close.
        code = length(buf) >= 4 && buf[1] == 0x88 ? (Int(buf[3]) << 8) | Int(buf[4]) : nothing
        received = timedwait(() -> isready(received_log), 30.0; pollint = 0.01) === :ok ? take!(received_log) : :handler_did_not_end
        return received, code
    finally
        close(sock)
    end
end

try
    @testset "a 4 MiB $kind message in 64-byte fragments is delivered whole" for kind in (:text, :binary)
        payload = kind === :text ? Vector{UInt8}(codeunits(randstring(MersenneTwister(1042), 4MiB))) :
                                   rand(MersenneTwister(1042), UInt8, 4MiB)
        (got, cb), code = exchange(vcat(fragmented(kind === :text ? 0x01 : 0x02, payload, 64), CLOSE_OK))
        @test length(got) == 1
        @test (kind === :text ? got[1] isa String : got[1] isa Vector{UInt8})
        @test bytes_of(got[1]) == payload                    # byte-identical
        @test cb == (1000, "") && code == 1000
    end

    big = rand(MersenneTwister(16), UInt8, 16MiB)
    @testset "a fragmented message exactly at the 16 MiB cap is delivered" begin
        (got, cb), code = exchange(vcat(fragmented(0x02, big, 1MiB), CLOSE_OK))
        @test length(got) == 1 && got[1] == big
        @test cb == (1000, "")
    end
    @testset "one byte over the cap, in a 17th fragment, closes with 1009" begin
        # 16 MiB, still open, then the byte over in the final fragment, written on its own: the
        # server refuses on that fragment's header, and closing with its payload still unread would
        # reset the connection, which can discard the close before the client reads it.
        (got, cb), code = exchange(fragmented(0x02, big, 1MiB; ends = false), frame!(UInt8[], 0x00, UInt8[0x01]))
        @test isempty(got)
        @test cb == (1009, "message too large")
        @test code == 1009
    end
    @testset "a single 16 MiB frame is accepted, and one byte more is refused as a frame" begin
        (got, cb), code = exchange(vcat(frame!(UInt8[], 0x02, big), CLOSE_OK))
        @test length(got) == 1 && got[1] == big
        (got, cb), code = exchange(frame!(UInt8[], 0x02, UInt8[]; len = 16MiB + 1))   # the header alone
        @test isempty(got)
        @test cb == (1009, "frame too large")
        @test code == 1009
    end
finally
    terminate(app)
end
end
