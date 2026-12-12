@testitem "Nitro.WebSocket against HTTP.jl's codec: the same frames, the same messages and close codes (#1021 step 5)" tags=[:core, :network, :slow] setup=[NitroCommon] begin
using Test
using Random
using Sockets
using Nitro
using Nitro: HTTP

# The oracle (#967 point 4, the pattern of #965 and #966): HTTP.jl 2.16's own WebSocket server,
# whose codec `Nitro.WebSockets` is ported from. Each case is a byte stream a client writes after the
# handshake. What each server's handler receives (every message, in order, until the iteration
# ends) and the close code the client then reads (or none) must be the same from HTTP.jl's server
# and from Nitro's, on `serve` and on Nitro's own loop.
#
# Each handler records the messages and the close code its WebSocket settled (`closebody`, the same
# field in HTTP.jl's type and in the port): the server's own view, compared for every case. The
# close code the CLIENT reads is compared too, but only for the cases written in one piece: in a
# sliced case a server that closes early meets the client's next slice, answers it with a reset,
# and on Windows the reset can discard the close frame before the client reads it, from either
# server (windows-latest, 1 and 2 threads). That is the client's race, not the server's answer.
#
# The handlers record rather than echo. An echo races the close: when a chunk holds a valid message
# and then a bad frame, HTTP.jl's read task (sticky on the handler's thread) closes the socket before
# the handler can answer, while Nitro's read task runs on another thread (concurrency §3) and the
# handler may answer first. What was received is not racy: messages decoded before the failure stay
# buffered and are returned before the error. The bytes are written in one piece and then in
# small slices, so the decoder's resumption across reads is covered too.

const KEY = "dGhlIHNhbXBsZSBub25jZQ=="
handshake(port) = "GET /ws HTTP/1.1\r\nHost: $HOST:$port\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" *
                  "Sec-WebSocket-Key: $KEY\r\nSec-WebSocket-Version: 13\r\n\r\n"

# A client frame: masked unless asked not to be. `len` overrides the declared length (a forged
# header), `rsv` sets the reserved bits.
function frame(opcode::UInt8, payload::Vector{UInt8}; fin = true, masked = true, rsv = 0x00,
               len = nothing, rng = nothing)
    out = UInt8[]
    push!(out, (fin ? 0x80 : 0x00) | (rsv << 4) | opcode)
    n = len === nothing ? length(payload) : len
    m = masked ? 0x80 : 0x00
    if n < 126
        push!(out, m | UInt8(n))
    elseif n <= 0xffff
        push!(out, m | 0x7e, UInt8(n >> 8), UInt8(n & 0xff))
    else
        push!(out, m | 0x7f)
        for i in 7:-1:0
            push!(out, UInt8((UInt64(n) >> (8i)) & 0xff))
        end
    end
    if masked
        key = rng === nothing ? UInt8[0x37, 0xfa, 0x21, 0x3d] : rand(rng, UInt8, 4)
        append!(out, key)
        append!(out, [b ⊻ key[mod1(i, 4)] for (i, b) in enumerate(payload)])
    else
        append!(out, payload)
    end
    return out
end
closeframe(code::Integer, reason = ""; kw...) =
    frame(0x08, vcat(UInt8[UInt8(code >> 8), UInt8(code & 0xff)], Vector{UInt8}(codeunits(reason))); kw...)
const CLOSE_OK = closeframe(1000)

# What a client reads back: each server frame, unmasked, until the connection ends. Returns the
# echoed messages (data frames reassembled) and the close code (`nothing` if none came).
#
# The reader starts right after the handshake, before the client writes, and runs until the
# connection ends: a server that closes while the client is still writing (a bad frame early in a
# sliced case) answers what follows with a reset, and on Windows a reset discards whatever the
# client had not read yet, the close frame included. Read as it arrives, the close frame is in
# `buf` before that can happen. (Seen on windows-latest at 2 threads, against both servers.)
function start_reader(sock)
    buf = UInt8[]
    lk = ReentrantLock()
    reader = @async try
        while !eof(sock)
            chunk = readavailable(sock)
            @lock lk append!(buf, chunk)
        end
    catch
    end
    return reader, buf, lk
end

# Whether the server has sent its close frame yet.
saw_close(buf, lk) = @lock lk parse_server(copy(buf))[2] !== nothing

function parse_server(buf::Vector{UInt8})
    i = 1
    msgs = Any[]
    code = nothing
    partial = UInt8[]
    while i + 1 <= length(buf)
        b1, b2 = buf[i], buf[i+1]
        op = b1 & 0x0f
        n = Int(b2 & 0x7f)
        j = i + 2
        if n == 126
            j + 1 <= length(buf) || break            # a header not all here yet
            n = (Int(buf[j]) << 8) | Int(buf[j+1]); j += 2
        elseif n == 127
            j + 7 <= length(buf) || break
            n = 0
            for k in 0:7
                n = (n << 8) | Int(buf[j+k])
            end
            j += 8
        end
        j + n - 1 <= length(buf) || break
        payload = buf[j:j+n-1]
        if op == 0x08
            code = n >= 2 ? (Int(payload[1]) << 8) | Int(payload[2]) : 1005
            break
        elseif op in (0x01, 0x02, 0x00)
            append!(partial, payload)
            if (b1 & 0x80) != 0
                push!(msgs, copy(partial))
                empty!(partial)
            end
        end
        i = j + n
    end
    return (msgs, code)
end

# One case against a running server: the handshake, then the bytes, in one write or in slices.
# Returns what the server's handler received (`log`) and the close code the client read.
norm(m) = m isa AbstractString ? (:text, Vector{UInt8}(codeunits(m))) : (:binary, Vector{UInt8}(m))
function run_case(port, log::Channel, bytes::Vector{UInt8}; sliced = false)
    sock = Sockets.connect(Sockets.localhost, port)
    try
        write(sock, handshake(port))
        head = readuntil(sock, "\r\n\r\n")
        startswith(head, "HTTP/1.1 101") || return (:no_upgrade, head)
        reader, buf, lk = start_reader(sock)
        if sliced
            i = 1
            while i <= length(bytes)
                # The server has answered with its close: what follows would only meet a reset.
                (istaskdone(reader) || saw_close(buf, lk)) && break
                k = min(length(bytes), i + 6)
                try
                    write(sock, bytes[i:k]); flush(sock)
                catch
                    break
                end
                i = k + 1
            end
        else
            try
                write(sock, bytes); flush(sock)
            catch
            end
        end
        timedwait(() -> istaskdone(reader), 8.0; pollint = 0.01)
        istaskdone(reader) || close(sock)
        _, code = @lock lk parse_server(copy(buf))
        received = timedwait(() -> isready(log), 10.0; pollint = 0.005) === :ok ? take!(log) : :handler_did_not_end
        return (received, sliced ? :client_code_not_compared : code)
    finally
        close(sock)
    end
end

# The servers: HTTP.jl's own (the oracle), and Nitro's on both of its servers.
http_port = get_free_port()
http_log = Channel{Any}(Inf)
http_server = HTTP.WebSockets.listen!("127.0.0.1", http_port) do ws
    got = Any[]
    try
        for msg in ws
            push!(got, norm(msg))
        end
    catch
    end
    cb = ws.closebody
    put!(http_log, (got, cb === nothing ? nothing : cb.code))
end

logs = Dict(kind => Channel{Any}(Inf) for kind in SERVER_KINDS)
function nitro_record(log)
    return function (ws::Nitro.WebSocket)
        got = Any[]
        try
            for msg in ws
                push!(got, norm(msg))
            end
        catch e
            e isa Nitro.WebSocketError || rethrow()
        finally
            cb = ws.closebody
            put!(log, (got, cb === nothing ? nothing : cb.code))
        end
    end
end
apps = Dict{Symbol, Any}()
ports = Dict{Symbol, Int}()
for kind in SERVER_KINDS
    app = App()
    urlpatterns(app, "", path("/ws", nitro_record(logs[kind]); method = "WEBSOCKET"))
    port = get_free_port()
    serve_fn(kind)(app; host = HOST, port, async = true, show_banner = false, show_errors = false,
                   access_log = nothing)
    apps[kind] = app
    ports[kind] = port
end

utf8(s) = Vector{UInt8}(codeunits(s))

# Hand-written cases: one per rule of the codec.
cases = Pair{String, Vector{UInt8}}[
    "text, then close"                       => vcat(frame(0x01, utf8("hello")), CLOSE_OK),
    "binary"                                 => vcat(frame(0x02, UInt8[0, 1, 2, 255]), CLOSE_OK),
    "empty text"                             => vcat(frame(0x01, UInt8[]), CLOSE_OK),
    "126-byte payload (16-bit length)"       => vcat(frame(0x02, rand(MersenneTwister(1), UInt8, 126)), CLOSE_OK),
    "70000-byte payload (64-bit length)"     => vcat(frame(0x02, rand(MersenneTwister(2), UInt8, 70_000)), CLOSE_OK),
    "fragmented text"                        => vcat(frame(0x01, utf8("frag"); fin = false), frame(0x00, utf8("ment"); fin = false),
                                                     frame(0x00, utf8("ed")), CLOSE_OK),
    "ping between fragments"                 => vcat(frame(0x01, utf8("a"); fin = false), frame(0x09, utf8("p")),
                                                     frame(0x00, utf8("b")), CLOSE_OK),
    "pong between fragments"                 => vcat(frame(0x02, UInt8[1]; fin = false), frame(0x0a, UInt8[]),
                                                     frame(0x00, UInt8[2]), CLOSE_OK),
    "invalid UTF-8 text"                     => vcat(frame(0x01, UInt8[0xce, 0xba, 0xff]), CLOSE_OK),
    "a code point split across fragments"    => vcat(frame(0x01, UInt8[0xce]; fin = false), frame(0x00, UInt8[0xba]), CLOSE_OK),
    "invalid UTF-8 across fragments"         => vcat(frame(0x01, UInt8[0xce]; fin = false), frame(0x00, UInt8[0x41]), CLOSE_OK),
    "continuation with nothing open"         => vcat(frame(0x00, utf8("x")), CLOSE_OK),
    "a new message inside a fragmented one"  => vcat(frame(0x01, utf8("a"); fin = false), frame(0x01, utf8("b")), CLOSE_OK),
    "fragmented ping"                        => vcat(frame(0x09, UInt8[]; fin = false), CLOSE_OK),
    "ping of 126 bytes"                      => vcat(frame(0x09, zeros(UInt8, 126)), CLOSE_OK),
    "unmasked client frame"                  => vcat(frame(0x01, utf8("x"); masked = false), CLOSE_OK),
    "RSV1 without an extension"              => vcat(frame(0x01, utf8("x"); rsv = 0x04), CLOSE_OK),
    "RSV2"                                   => vcat(frame(0x01, utf8("x"); rsv = 0x02), CLOSE_OK),
    "RSV3"                                   => vcat(frame(0x01, utf8("x"); rsv = 0x01), CLOSE_OK),
    "reserved opcode 3"                      => vcat(frame(0x03, UInt8[]), CLOSE_OK),
    "reserved opcode 11"                     => vcat(frame(0x0b, UInt8[]), CLOSE_OK),
    "non-canonical 16-bit length"            => vcat(UInt8[0x81, 0xfe, 0x00, 0x05, 1, 2, 3, 4], zeros(UInt8, 5)),
    "frame over the 16 MiB cap (header only)" => frame(0x02, UInt8[]; len = 17 * 1024 * 1024),
    "close 1000 with a reason"               => closeframe(1000, "bye"),
    "close with no payload"                  => frame(0x08, UInt8[]),
    "close with a 1-byte payload"            => frame(0x08, UInt8[0x03]),
    "close 999"                              => closeframe(999),
    "close 1004"                             => closeframe(1004),
    "close 1005"                             => closeframe(1005),
    "close 1006"                             => closeframe(1006),
    "close 1012"                             => closeframe(1012),
    "close 1016"                             => closeframe(1016),
    "close 2999"                             => closeframe(2999),
    "close 3000"                             => closeframe(3000),
    "close 4999"                             => closeframe(4999),
    "close 5000"                             => closeframe(5000),
    "close with an invalid UTF-8 reason"     => frame(0x08, UInt8[0x03, 0xe8, 0xff, 0xfe]),
    "data after the close"                   => vcat(CLOSE_OK, frame(0x01, utf8("late"))),
]

# Generated cases from a fixed seed: sequences of valid and invalid frames.
rng = MersenneTwister(1021)
function random_case(rng)
    out = UInt8[]
    for _ in 1:rand(rng, 1:6)
        r = rand(rng)
        if r < 0.25
            append!(out, frame(0x01, utf8(randstring(rng, rand(rng, 0:300))); rng))
        elseif r < 0.4
            append!(out, frame(0x02, rand(rng, UInt8, rand(rng, 0:2000)); rng))
        elseif r < 0.55
            # a fragmented message, maybe with a control frame inside
            op = rand(rng, (0x01, 0x02))
            parts = rand(rng, 2:4)
            for p in 1:parts
                append!(out, frame(p == 1 ? op : 0x00, utf8(randstring(rng, rand(rng, 0:40))); fin = p == parts, rng))
                rand(rng) < 0.3 && p < parts && append!(out, frame(0x09, rand(rng, UInt8, rand(rng, 0:20)); rng))
            end
        elseif r < 0.65
            append!(out, frame(0x09, rand(rng, UInt8, rand(rng, 0:125)); rng))
        elseif r < 0.7
            append!(out, frame(0x01, rand(rng, UInt8, rand(rng, 1:20)); rng))         # likely invalid UTF-8
        elseif r < 0.75
            append!(out, frame(rand(rng, (0x03, 0x04, 0x05, 0x0c, 0x0f)), UInt8[]; rng))
        elseif r < 0.8
            append!(out, frame(0x01, utf8("x"); rsv = rand(rng, 0x01:0x07), rng))
        elseif r < 0.85
            # A case ends at its first close frame: a second one in the same read would overwrite the
            # first in the server's `closebody`, and whether both arrive in one read is chunking.
            append!(out, closeframe(rand(rng, (999, 1000, 1001, 1003, 1004, 1005, 1007, 1011, 1015, 2000, 3001, 4500, 5001)); rng))
            return out
        elseif r < 0.9
            append!(out, frame(0x00, utf8("orphan"); rng))
        else
            append!(out, frame(0x09, UInt8[]; fin = false, rng))
        end
    end
    append!(out, CLOSE_OK)
    return out
end
for k in 1:120
    push!(cases, "generated $k" => random_case(rng))
end

# Intended differences from HTTP.jl, each with the case that shows it; HTTP.jl stays the oracle for
# every case above. On a server of their own, so the comparison below is unchanged.
# - #1042: Nitro caps a fragmented message by its assembled bytes (16 MiB), not by its number of
#   fragments. HTTP.jl refuses a message in more than 1024 fragments, however small: it drops the
#   message and queues a 1009 on the 1025th. Which close code it ends with is a race: when the
#   client's close arrives in the same read as that fragment, it replaces the queued 1009 and both
#   sides close with 1000; when the reads split between them, the 1009 goes out first. How the reads
#   split is the kernel's choice, and the sliced pass (seven bytes a write) makes a split likely: on
#   Windows CI it closed with 1009, on Linux with 1000. So HTTP.jl's half asserts only what holds
#   either way: no message, and a close code of 1000 or 1009. Nitro delivers the message. (Over
#   16 MiB in total, Nitro closes with 1009: test/websocket_message_cap_tests.jl.)
const MANY_FRAGMENTS = 1100
many_payload = UInt8[UInt8(p % 251) for p in 1:MANY_FRAGMENTS]
many_fragments = UInt8[]
for p in 1:MANY_FRAGMENTS
    append!(many_fragments, frame(p == 1 ? 0x02 : 0x00, UInt8[many_payload[p]]; fin = p == MANY_FRAGMENTS))
end
append!(many_fragments, CLOSE_OK)
diff_log = Channel{Any}(Inf)
diff_app = App()
urlpatterns(diff_app, "", path("/ws", nitro_record(diff_log); method = "WEBSOCKET"))
diff_port = get_free_port()
Nitro.serve(diff_app; host = HOST, port = diff_port, async = true, show_banner = false, show_errors = false,
            access_log = nothing)
try
    for sliced in (false, true)
        client_code = sliced ? :client_code_not_compared : 1000
        (http_messages, http_code), http_client_code = run_case(http_port, http_log, many_fragments; sliced)
        @test isempty(http_messages)
        @test http_code in (1000, 1009)
        @test sliced ? http_client_code === :client_code_not_compared : http_client_code in (1000, 1009)
        @test run_case(diff_port, diff_log, many_fragments; sliced) ==
              ((Any[(:binary, many_payload)], 1000), client_code)
    end
finally
    terminate(diff_app)
end

try
    for (name, bytes) in cases, sliced in (false, true)
        expected = run_case(http_port, http_log, bytes; sliced)
        for kind in SERVER_KINDS
            got = run_case(ports[kind], logs[kind], bytes; sliced)
            @test (name, sliced, kind, got) == (name, sliced, kind, expected)
        end
    end
finally
    for kind in SERVER_KINDS
        terminate(apps[kind])
    end
    close(http_server)
end
end
