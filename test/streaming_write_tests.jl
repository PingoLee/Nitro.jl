@testitem "Streamed bodies go to the wire as they are read (#377)" tags=[:core, :network] setup=[NitroCommon] begin

using Test
using HTTP
using Sockets
using Random
using Nitro
import Nitro: App

# A response with a declared length is framed FIXED, and on HTTP/1.1 HTTP.jl buffers every write to
# a FIXED stream response in `stream.request_buffer`, putting the head and body on the wire only at
# `closewrite`. #41's streamed `Res.file` read its cursor into that buffer in full, so peak memory
# was the file, not a chunk. `_write_response_body!` now calls `startwrite` first, which since
# HTTP.jl 2.9 streams a FIXED body once it passes 4 KiB (see `_write_fixed_body!` in
# `src/core/transport.jl`, #377/#529). A body of 4 KiB or less is still held and sent with its head
# in one write, which is why the chunks below are larger than that, and why a small body that fails
# still gets a clean 500 (the last testset).
#
# Every assertion here goes over a raw socket: the defect is WHEN bytes reach the wire, which no
# in-process check and no pooling client can observe. Random bytes come from `RandomDevice`,
# because `@testset` reseeds the default RNG.

"""
One raw HTTP/1.1 connection with a background reader appending everything the server sends.
A raw socket rather than HTTP.jl's client: no pool, no retry, exactly one connection.

`eof` is set when the reader stops, and `err` holds the exception that stopped it, `nothing` for
a clean close (#504). The bytes read before either are kept. Report it with `ending`.
"""
mutable struct RawConn
    sock::TCPSocket
    buf::Vector{UInt8}
    lock::ReentrantLock
    eof::Bool
    err::Union{Nothing, Exception}
    reader::Task
    function RawConn(port)
        c = new(Sockets.connect(Sockets.localhost, port), UInt8[], ReentrantLock(), false, nothing)
        c.reader = @async begin
            try
                while !eof(c.sock)
                    bytes = readavailable(c.sock)
                    lock(() -> append!(c.buf, bytes), c.lock)
                end
            catch e
                c.err = e
            end
            c.eof = true
        end
        return c
    end
end

"""
    ending(c::RawConn) -> String

How the connection ended, for a red to print: `"closed"`, `read_failed`'s marker for a reset or
other failed read, or `"open"` while the reader is still running. Before #504 a reset set `eof`
exactly as a clean close did, and nothing said which it was.
"""
ending(c::RawConn) = !c.eof ? "open" : c.err === nothing ? "closed" : read_failed(c.err)

send!(c::RawConn, s::AbstractString) = (write(c.sock, s); flush(c.sock); nothing)
received(c::RawConn) = lock(() -> copy(c.buf), c.lock)
Base.close(c::RawConn) = close(c.sock)

"Index just past the head's blank line in `bytes` from `from`, or `nothing`."
function head_end(bytes::Vector{UInt8}, from::Int = 1)
    r = findnext(b"\r\n\r\n", bytes, from)
    return r === nothing ? nothing : last(r) + 1
end

function content_length(head::AbstractString)
    m = match(r"(?i)\r\ncontent-length:\s*(\d+)", head)
    return m === nothing ? nothing : parse(Int, m[1])
end

"""
Read the next full response on `c` starting at byte `from`: the head, and `Content-Length`
body bytes unless `bodyless`. Returns `(head, body, next_from)`, or throws on timeout.
"""
function next_response(c::RawConn, from::Int; bodyless::Bool = false, limit = 20.0)
    local head, body, stop
    ok = timedwait(limit; pollint = 0.01) do
        bytes = received(c)
        hend = head_end(bytes, from)
        hend === nothing && return false
        head = String(bytes[from:hend-1])
        n = bodyless ? 0 : something(content_length(head), 0)
        length(bytes) - hend + 1 >= n || return false
        body = bytes[hend:hend+n-1]
        stop = hend + n
        return true
    end
    ok === :ok || error("no complete response within $(limit)s; received $(length(received(c)) - from + 1) bytes")
    return head, body, stop
end

# Two chunks of a body with a declared length, the second held back until `release` fires. Built
# per request: a streaming body is single-use. Each is past HTTP.jl's 4 KiB coalescing limit
# (`_FIXED_BODY_COALESCE_BYTES`), so the head goes out with FIRST rather than waiting for the end.
const FIRST  = fill(UInt8('a'), 5000)
const SECOND = fill(UInt8('b'), 5000)
# Under that limit: held with the head until `closewrite`, so a failure is still answerable.
const SMALL  = fill(UInt8('c'), 1000)

function gated_response(release::Base.Event, fail_second::Bool)
    calls = Ref(0)
    body = HTTP.CallbackBody(function (dst)
        calls[] += 1
        if calls[] == 1
            copyto!(dst, FIRST)
            return length(FIRST)
        elseif calls[] == 2
            wait(release)
            fail_second && error("producer failed mid-body")
            copyto!(dst, SECOND)
            return length(SECOND)
        end
        return 0
    end, () -> nothing)
    return HTTP.Response(200, ["Content-Type" => "application/octet-stream",
                               "Content-Length" => string(length(FIRST) + length(SECOND))], body)
end

# A body that lies about its length: `FIRST` then `SECOND` against a declared `declared` bytes.
# Short (10000 declared, 5000 sent) and long (7500 declared, 10000 produced) both have to end the
# response by closing the connection, or the next response on it is read out of step.
function lying_response(declared::Int, chunks::Vector{Vector{UInt8}})
    next = Ref(1)
    body = HTTP.CallbackBody(function (dst)
        next[] > length(chunks) && return 0
        chunk = chunks[next[]]
        next[] += 1
        copyto!(dst, chunk)
        return length(chunk)
    end, () -> nothing)
    return HTTP.Response(200, ["Content-Length" => string(declared)], body)
end

# Only an `Int` will do, so a call with the sentinel raises a `MethodError` that holds it (#648).
needs_int_chunk(::Int) = 0
const LEAK_SENTINEL = "S3NT1NEL-streamed-body"

# A body declaring 2000 bytes that produces SMALL and then throws.
function small_broken_response()
    calls = Ref(0)
    body = HTTP.CallbackBody(function (dst)
        calls[] += 1
        calls[] == 1 || error("producer failed mid-body")
        copyto!(dst, SMALL)
        return length(SMALL)
    end, () -> nothing)
    return HTTP.Response(200, ["Content-Length" => "2000"], body)
end

const FILE_BYTES = rand(Random.RandomDevice(), UInt8, 3 * 1024 * 1024 + 17)   # 49 chunks, a short last one
const FILE_PATH  = joinpath(mktempdir(), "download.bin")
write(FILE_PATH, FILE_BYTES)

function streaming_app(release::Base.Event)
    ctx = App()
    Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
        path("/gated",  (req::HTTP.Request) -> gated_response(release, false)),
        path("/broken", (req::HTTP.Request) -> gated_response(release, true)),
        path("/short",  (req::HTTP.Request) -> lying_response(10000, [FIRST])),
        path("/long",   (req::HTTP.Request) -> lying_response(7500, [FIRST, SECOND])),
        # Wrong only after the first chunk, but small enough that HTTP still holds the head.
        path("/small-short",  (req::HTTP.Request) -> lying_response(2000, [SMALL])),
        path("/small-broken", (req::HTTP.Request) -> small_broken_response()),
        # Both framings declared: HTTP frames it CHUNKED (Transfer-Encoding wins), so there is no
        # length to hold it to, and the body must go out whole rather than be refused.
        path("/te-and-cl", (req::HTTP.Request) -> HTTP.Response(200,
             ["Transfer-Encoding" => "chunked", "Content-Length" => "7"],
             HTTP.CallbackBody(let sent = Ref(false)
                 dst -> sent[] ? 0 : (sent[] = true; copyto!(dst, FIRST); length(FIRST))
             end, () -> nothing))),
        # Wrong before a byte is sent: known from the first read, so refused before the head.
        path("/overrun-first",  (req::HTTP.Request) -> lying_response(500, [FIRST])),
        path("/empty-declared", (req::HTTP.Request) -> lying_response(100, Vector{UInt8}[])),
        path("/firstfail", (req::HTTP.Request) -> HTTP.Response(200, ["Content-Length" => "10"],
             HTTP.CallbackBody(dst -> error("cannot read the source"), () -> nothing))),
        # An application body that throws over a value it holds (#648): the `MethodError` carries
        # the value, and the warning must not. It fails on its SECOND read, as `/small-broken`
        # does: a failure on the first read is answered 500 before Nitro's writer runs, unlogged.
        path("/leaky", (req::HTTP.Request) -> HTTP.Response(200, ["Content-Length" => "2000"],
             HTTP.CallbackBody(let calls = Ref(0)
                 dst -> (calls[] += 1) == 1 ? (copyto!(dst, SMALL); length(SMALL)) :
                                              needs_int_chunk(LEAK_SENTINEL)
             end, () -> nothing))),
        # The same failure on the chunked path, which declares no length: nothing in the write
        # path logs it, so it reaches `parallel_stream_handler` unreported (HTTP.jl 2.11).
        path("/chunked-leaky", (req::HTTP.Request) -> HTTP.Response(200,
             HTTP.CallbackBody(let calls = Ref(0)
                 dst -> (calls[] += 1) == 1 ? (copyto!(dst, SMALL); length(SMALL)) :
                                              needs_int_chunk(LEAK_SENTINEL)
             end, () -> nothing))),
        path("/file",   (req::HTTP.Request) -> Res.file(req, FILE_PATH; stream = true);
             methods = ["GET", "HEAD"]),
    ])
    return ctx
end

"The `Warn` records `logger` has captured so far — read under its lock, since the server logs from its own tasks."
warnings(logger) = lock(() -> filter(r -> r.level == Base.CoreLogging.Warn, copy(logger.logs)), logger.lock)

"Every record `logger` has captured so far, at any level it keeps."
records(logger) = lock(() -> copy(logger.logs), logger.lock)

"""
What a sink that `show`s a record would print: the message, the keywords, and the exception's
`showerror`. HTTP.jl logs `(exception, backtrace)`; Nitro logs a `LoggedException`, alone or so.
"""
function rendered(r)
    ex = get(r.kwargs, :exception, nothing)
    ex isa Tuple && (ex = first(ex))
    return string(r.message, sprint(show, r.kwargs), ex === nothing ? "" : sprint(showerror, ex))
end

# A query value a request carries; no log line may print it (#613, `access_log_query = false`).
const QUERY_SENTINEL = "Q5ECRET-query"

"""
Send one request on a fresh connection and return everything the server sends before it ends the
connection, with how it ended (`ending`): `"open"` if it did not within 10 s.
"""
function one_shot(port, target)
    c = RawConn(port)
    try
        send!(c, "GET $target HTTP/1.1\r\nHost: $HOST\r\nConnection: keep-alive\r\n\r\n")
        timedwait(() -> c.eof, 10.0)
        return (; bytes = received(c), ended = ending(c))
    finally
        close(c)
    end
end

# Uncapped, and under `max_concurrent_requests`: the capped path calls `closewrite` itself while
# the slot is held (#298), so both have to agree on a streamed body's last write. On both servers
# (#1021 step 4): `serve`, and Nitro's own loop (`_h1_send_streamed!`), which must put the same
# bytes on the wire at the same moments, and log the same records.
for kind in SERVER_KINDS, cap in (nothing, 4)
    release = Base.Event()
    ctx = streaming_app(release)
    port = get_free_port()
    # Served under a capturing logger: the request tasks inherit it, so the warning a failed body
    # logs can be asserted -- and does not clutter the suite's output.
    logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
    Base.CoreLogging.with_logger(logger) do
        core_serve_fn(kind)(ctx; host = HOST, port = port, async = true, show_banner = false,
                            show_errors = false, access_log = nothing, max_concurrent_requests = cap)
    end
    @test timedwait(() -> Base.isopen(ctx.service), 10.0) === :ok
    try
        @testset "$kind cap=$cap: the head and first chunk arrive while the body is still being read" begin
            # The core pin. Against the buffered writer NOTHING reaches the client until the body
            # is exhausted, so waiting for the first chunk before `release` times out. The window
            # is generous because this is the first request to a fresh server, and pays the
            # compile latency of the write path; the buffered writer never delivers, so a long
            # window costs no discrimination.
            c = RawConn(port)
            try
                send!(c, "GET /gated HTTP/1.1\r\nHost: $HOST\r\n\r\n")
                early = timedwait(30.0; pollint = 0.01) do
                    bytes = received(c)
                    hend = head_end(bytes)
                    hend !== nothing && length(bytes) - hend + 1 >= length(FIRST)
                end
                @test early === :ok
                notify(release)
                head, body, _ = next_response(c, 1)
                @test startswith(head, "HTTP/1.1 200")
                @test content_length(head) == length(FIRST) + length(SECOND)
                @test body == vcat(FIRST, SECOND)
            finally
                notify(release)
                close(c)
            end
        end

        @testset "$kind cap=$cap: a streamed Res.file is byte-exact and the connection stays reusable" begin
            # Four responses on ONE keep-alive connection. Any bookkeeping the live writer left
            # wrong -- a second head, an unflushed buffer, a miscounted length -- desynchronises
            # the framing of the next response on the same socket.
            c = RawConn(port)
            try
                req(target; method = "GET", extra = "") =
                    send!(c, "$method $target HTTP/1.1\r\nHost: $HOST\r\n$extra\r\n")

                req("/file")
                head, body, at = next_response(c, 1)
                @test startswith(head, "HTTP/1.1 200")
                @test content_length(head) == length(FILE_BYTES)
                @test body == FILE_BYTES

                req("/file"; method = "HEAD")
                head, body, at = next_response(c, at; bodyless = true)
                @test startswith(head, "HTTP/1.1 200")
                @test content_length(head) == length(FILE_BYTES)

                req("/file"; extra = "Range: bytes=70000-70099\r\n")
                head, body, at = next_response(c, at)
                @test startswith(head, "HTTP/1.1 206")
                @test occursin("bytes 70000-70099/$(length(FILE_BYTES))", head)
                @test body == FILE_BYTES[70001:70100]

                req("/file")
                head, body, at = next_response(c, at)
                @test startswith(head, "HTTP/1.1 200")
                @test body == FILE_BYTES

                sleep(0.2)
                @test length(received(c)) == at - 1     # nothing trailing: no second head, no leftovers
            finally
                close(c)
            end
        end

        @testset "$kind cap=$cap: a body that fails after its head closes the connection, with no second status" begin
            # Once the head is on the wire the status cannot change, so a failing producer
            # truncates the body and closes the connection -- Go's `net/http` semantics. What must
            # never happen is a `500` appended after the partial body.
            c = RawConn(port)
            try
                send!(c, "GET /broken HTTP/1.1\r\nHost: $HOST\r\n\r\n")
                notify(release)
                @test timedwait(() -> c.eof, 10.0) === :ok
                bytes = received(c)
                @testset let ended = ending(c)          # printed with any red below (#504)
                    text = String(copy(bytes))
                    @test startswith(text, "HTTP/1.1 200")
                    @test count("HTTP/1.1 ", text) == 1
                    hend = head_end(bytes)
                    @test hend !== nothing
                    @test bytes[hend:end] == FIRST
                end
            finally
                close(c)
            end
        end

        @testset "$kind cap=$cap: a body that does not match its Content-Length ends the connection" begin
            # The length is enforced on the live path too. A short body must not leave the
            # connection reusable -- the client would wait forever for the missing bytes -- and a
            # long one must not put the surplus on the wire, where it would be read as the start
            # of the next response. Keep-alive is requested on purpose, so only the check closes it.
            for (route, declared) in (("/short", 10000), ("/long", 7500))
                # Cleared first: `/broken` above already logged `declared = 10000, written = 5000`,
                # which would satisfy `/short`'s check whether or not `/short` itself warned.
                lock(() -> empty!(logger.logs), logger.lock)
                (; bytes, ended) = one_shot(port, route)
                @test ended != "open"
                ended == "open" && continue
                @testset let route = route, ended = ended   # printed with any red below (#504)
                    text = String(copy(bytes))
                    @test startswith(text, "HTTP/1.1 200")
                    @test count("HTTP/1.1 ", text) == 1
                    hend = head_end(bytes)
                    @test hend !== nothing
                    @test bytes[hend:end] == FIRST
                end
                # The client only sees a cut connection, so the server log is where the defect
                # surfaces: one warning, with how far the body got and what it promised.
                logged = timedwait(10.0; pollint = 0.05) do
                    any(r -> get(r.kwargs, :declared, nothing) == declared &&
                             get(r.kwargs, :written, nothing) == length(FIRST), warnings(logger))
                end
                @test logged === :ok
            end
        end

        @testset "$kind cap=$cap: a body known to be wrong before its head gets a clean 500" begin
            # Refused before a byte is sent, so the status can still say so: a source that fails on
            # its first read, a first chunk already past the length, a body with none of the bytes
            # it declared. A 500, not HTTP's 400 for a `ProtocolError` -- the wrong length is the
            # server's defect, not the client's. The first route pins that the head waits for the
            # first read; the other two pin the pre-head length check.
            for route in ("/firstfail", "/overrun-first", "/empty-declared")
                (; bytes, ended) = one_shot(port, route)
                @test ended != "open"
                ended == "open" && continue
                @testset let route = route, ended = ended   # printed with any red below (#504)
                    text = String(copy(bytes))
                    @test startswith(text, "HTTP/1.1 500")
                    @test count("HTTP/1.1 ", text) == 1
                end
            end
        end

        @testset "$kind cap=$cap: a chunked response that also names a Content-Length is sent whole (#529)" begin
            # The FIXED writer is chosen by the framing HTTP picked, not by the header: holding a
            # CHUNKED body to `content_length` (unset, -1) refused it on its first chunk.
            lock(() -> empty!(logger.logs), logger.lock)
            c = RawConn(port)
            try
                send!(c, "GET /te-and-cl HTTP/1.1\r\nHost: $HOST\r\nConnection: close\r\n\r\n")
                @test timedwait(() -> c.eof, 10.0) === :ok
                bytes = received(c)
                @testset let ended = ending(c)          # printed with any red below (#504)
                    text = String(copy(bytes))
                    @test startswith(text, "HTTP/1.1 200")
                    @test occursin(r"(?i)\r\ntransfer-encoding: chunked\r\n", text)
                    hend = head_end(bytes)
                    @test hend !== nothing
                    # One chunk of FIRST, then the last-chunk marker.
                    @test String(bytes[hend:end]) ==
                          string(length(FIRST), base = 16) * "\r\n" * String(copy(FIRST)) * "\r\n0\r\n\r\n"
                end
            finally
                close(c)
            end
            @test isempty(warnings(logger))
        end

        @testset "$kind cap=$cap: a small body that fails after its first chunk still gets a clean 500 (#529)" begin
            # HTTP.jl holds a FIXED body of 4 KiB or less to send it with its head in one write, so
            # when one turns out short or its producer throws, nothing is on the wire yet: HTTP's
            # loop answers 500 and drops what it held (JuliaWeb/HTTP.jl#1303). Before #529 Nitro's
            # own writer had already sent the head, so these were a 200 with a truncated body. Not
            # HTTP's 400 either: Nitro's length check throws before HTTP's `ProtocolError` could.
            for route in ("/small-short", "/small-broken")
                lock(() -> empty!(logger.logs), logger.lock)
                (; bytes, ended) = one_shot(port, route)
                @test ended != "open"
                ended == "open" && continue
                @testset let route = route, ended = ended   # printed with any red below (#504)
                    text = String(copy(bytes))
                    @test startswith(text, "HTTP/1.1 500")
                    @test count("HTTP/1.1 ", text) == 1
                    @test !occursin(String(copy(SMALL)), text)   # none of the held body leaked
                end
                # Still logged: the client sees only a 500, and the server log says why.
                logged = timedwait(10.0; pollint = 0.05) do
                    any(r -> get(r.kwargs, :declared, nothing) == 2000 &&
                             get(r.kwargs, :written, nothing) == length(SMALL) &&
                             get(r.kwargs, :head_sent, nothing) === false, warnings(logger))
                end
                @test logged === :ok
            end
        end

        @testset "$kind cap=$cap: a failed body's warning never carries the value it threw over (#648)" begin
            # A sink that `show`s the record printed a `MethodError`'s arguments: here the
            # application's own value, as a handler's would be (#613). The warning carries the
            # console's text instead, which names the argument's type only.
            lock(() -> empty!(logger.logs), logger.lock)
            (; bytes, ended) = one_shot(port, "/leaky?token=$QUERY_SENTINEL")
            @test ended != "open"
            @test startswith(String(copy(bytes)), "HTTP/1.1 500")
            failed(r) = occursin("Streamed response body failed", string(r.message))
            @test timedwait(() -> any(failed, warnings(logger)), 10.0; pollint = 0.05) === :ok
            record = only(filter(failed, warnings(logger)))
            ex = first(record.kwargs[:exception])
            @test ex isa Nitro.Errors.LoggedException
            @test occursin("no method matching needs_int_chunk(::String)", sprint(showerror, ex))
            # The ONLY record, at every level kept. HTTP.jl 2.11 logs a stream handler's error itself,
            # with the live exception and the whole target (JuliaWeb/HTTP.jl#1425), so this one used
            # to be followed by an HTTP `@error` that printed both sentinels. HTTP logs before it
            # answers, so by the time the connection ended above its record would be here.
            @test only(records(logger)) === record
            @test !any(r -> occursin("S3NT1NEL", rendered(r)), records(logger))
            @test !any(r -> occursin(QUERY_SENTINEL, rendered(r)), records(logger))
        end

        @testset "$kind cap=$cap: a failure no write path reports is logged once, by Nitro (HTTP 2.11)" begin
            # A chunked body that throws after its head: nothing in the write path logs it, so it
            # leaves the request's task unreported. `_report_escaped!` logs it as a
            # `LoggedException`, without the target, and marks it so HTTP does not log it again.
            lock(() -> empty!(logger.logs), logger.lock)
            (; bytes, ended) = one_shot(port, "/chunked-leaky?token=$QUERY_SENTINEL")
            @test ended != "open"
            text = String(copy(bytes))
            @test startswith(text, "HTTP/1.1 200")
            @test !endswith(text, "0\r\n\r\n")   # no last chunk: the client can tell it was cut
            escaped(r) = r.message == "Request failed outside the error handler"
            @test timedwait(() -> any(escaped, records(logger)), 10.0; pollint = 0.05) === :ok
            record = only(records(logger))
            @test escaped(record)
            @test record.level == Base.CoreLogging.Error
            @test record._module === Nitro.Core
            @test record.kwargs[:head_sent] === true
            ex = first(record.kwargs[:exception])
            @test ex isa Nitro.Errors.LoggedException
            @test occursin("no method matching needs_int_chunk(::String)", sprint(showerror, ex))
            @test !occursin("S3NT1NEL", rendered(record))
            @test !occursin(QUERY_SENTINEL, rendered(record))
        end
    finally
        notify(release)
        Nitro.Core.terminate(ctx)
    end
end

# #504. `RawConn`'s reader used to end in a bare `catch` and set `eof` either way, so a reset read
# exactly like a clean close. A bare listener (no Nitro) sends the same bytes and then ends the
# connection each way; the bytes are kept both times and `ending` must tell them apart. Against
# the old shape there was no `err`, and both read as an `eof` with the same bytes.
@testset "RawConn keeps the bytes and says how the connection ended (#504)" begin
    reply = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nfirst"
    function finish(; abort)
        server = Sockets.listen(Sockets.localhost, 0)
        port = Int(getsockname(server)[2])
        task = @async try
            conn = accept(server)
            # A clean close reads the request first: closing over unread input is itself a reset
            # on Linux. An abort does not (see `abort_with_reset!`).
            abort || readuntil(conn, "\r\n\r\n")
            write(conn, reply); flush(conn)
            sleep(0.5)
            abort ? abort_with_reset!(conn) : close(conn)
        finally
            close(server)
        end
        c = RawConn(port)
        try
            send!(c, "GET / HTTP/1.1\r\nHost: $HOST\r\n\r\n")
            @test timedwait(() -> c.eof, 10.0) === :ok
            wait(task)
            return (; bytes = String(received(c)), ended = ending(c))
        finally
            close(c)
        end
    end

    reset = finish(abort = true)
    @test reset.bytes == reply
    @test startswith(reset.ended, "(read failed:")

    closed = finish(abort = false)
    @test closed.bytes == reply
    @test closed.ended == "closed"
end

end

@testitem "stream_handler puts the response on the wire itself, on every path (#453)" tags=[:core, :network] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
import Nitro: App

# HTTP.jl's connection loop calls `closewrite` only after the stream handler returns, on the
# connection task -- and HTTP.jl 2.x runs every connection task on the single `:interactive`
# thread. On HTTP/1.1 a buffered fixed-length response reaches the socket only at `closewrite`, so
# leaving that call to the loop put every response the server wrote on one thread: ~30k rps
# against ~60k for bare HTTP.jl on the same box (bench/socket/). `stream_handler` now closes the
# write side itself, on the request's own task, whether or not a `max_concurrent_requests` slot is
# held. This pins it where it is observable: the moment `stream_handler`'s closure returns.
#
# Uncapped is the case that matters: the capped path already closed writes itself (#298), so an
# assertion only under a cap would pass against the unpatched code.

ctx = App()
Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
    path("/text", (req::HTTP.Request) -> Res.send("hello"); methods = ["GET", "HEAD"]),
    path("/json", (req::HTTP.Request) -> Res.json(Dict("a" => 1))),
    path("/boom", (req::HTTP.Request) -> error("handler failed")),
])

closed_on_return = Bool[]
connections = UInt[]            # objectid of the server-side connection each request arrived on
seen_lock = ReentrantLock()
# The wrapper is `stream_handler` itself plus one observation after it returns. A custom `handler`
# is refused alongside a body cap, which only Nitro's own handler can enforce -- hence
# `max_body_bytes = nothing`.
recording = function (mw)
    inner = Nitro.Core.stream_handler(mw)
    return function (stream::HTTP.Stream)
        inner(stream)
        closed = @atomic :acquire stream.write_closed
        conn = objectid(getfield(stream, :tracked))
        lock(seen_lock) do
            push!(closed_on_return, closed)
            push!(connections, conn)
        end
        return nothing
    end
end

port = get_free_port()
Nitro.Core.serve(ctx; host = HOST, port = port, async = true, show_banner = false,
                 show_errors = false, access_log = nothing, max_body_bytes = nothing,
                 handler = recording)
@test timedwait(() -> Base.isopen(ctx.service), 10.0) === :ok
# A client of its own: reuse is decided by the CLIENT's pool, and the process-wide default one keeps
# at most 64 idle connections in all (HTTP.jl's `max_idle_total`), for 90 s each, counting those to
# servers earlier items already stopped. Once the suite has filled it, the default client closes
# every connection after its response instead of pooling it, and the one-connection claim below
# reads six for a reason that is not the server's.
client = HTTP.Client()
try
    # Keep-alive reuse is part of the claim: closing writes early must not cost the connection.
    responses = [
        HTTP.get("http://$HOST:$port/text"; client, status_exception = false, retry = false),
        HTTP.get("http://$HOST:$port/json"; client, status_exception = false, retry = false),
        HTTP.head("http://$HOST:$port/text"; client, status_exception = false, retry = false),
        HTTP.get("http://$HOST:$port/missing"; client, status_exception = false, retry = false),
        HTTP.get("http://$HOST:$port/boom"; client, status_exception = false, retry = false),
        HTTP.get("http://$HOST:$port/text"; client, status_exception = false, retry = false),
    ]
    @test [r.status for r in responses] == [200, 200, 200, 404, 500, 200]
    @test String(responses[1].body) == "hello"
    @test String(responses[2].body) == "{\"a\":1}"
    @test isempty(responses[3].body)
    @test HTTP.header(responses[3], "Content-Length") == "5"
    @test String(responses[6].body) == "hello"

    # `recording` records only after `stream_handler` returns, and by then the client may already
    # have the bytes -- that early write is the behavior under test. So the last record can still
    # be on its way when the client gets here; wait for it rather than race it (#480). `closed` was
    # still read the moment `stream_handler` returned, so the claim is not weakened.
    @test timedwait(10.0) do
        lock(() -> length(closed_on_return), seen_lock) == length(responses)
    end === :ok
    snapshot = lock(() -> copy(closed_on_return), seen_lock)
    @test length(snapshot) == length(responses)
    @test all(snapshot)
    # All six on ONE connection. Closing writes early must not make HTTP's `startwrite` decide
    # the connection is done; if it did, the client would quietly reconnect and every status
    # above would still pass.
    @test length(unique(lock(() -> copy(connections), seen_lock))) == 1
    @test !any(r -> HTTP.hasheader(r, "Connection", "close"), responses)
finally
    close(client)
    terminate(ctx)
end

end

@testitem "write_timeout bounds each chunk of a streamed file and each SSE read, and the drain cuts a live stream, on both servers (#1021 step 4)" tags=[:core, :network, :slow] setup=[NitroCommon] begin
using Test
using HTTP
using Sockets
using Random
using Nitro

# `serve`'s docstring: for a streamed body `write_timeout` bounds each 64 KiB chunk, for `Res.sse`
# each event (each drained read), where an in-memory body has one deadline per response. Nitro's
# loop arms it before every socket write of a streamed body (`_h1_send_streamed!`), as HTTP.jl
# re-arms it per write. Every wait waits for the state to be REACHED before it waits for it to end
# (the #1024 lesson: a count read before the connection registered passed for the wrong reason).
wait_for(f; limit = 10.0) = timedwait(f, Float64(limit); pollint = 0.01) === :ok
dir = mktempdir()
# Over the default threshold, so `Res.file` streams it.
huge = joinpath(dir, "huge.bin")
open(huge, "w") do io
    chunk = rand(Random.RandomDevice(), UInt8, 1024 * 1024)
    for _ in 1:64
        write(io, chunk)
    end
end
medium = joinpath(dir, "medium.bin")
medium_bytes = rand(Random.RandomDevice(), UInt8, 24 * 1024 * 1024)
write(medium, medium_bytes)
producer_stopped = Threads.Atomic{Int}(0)
const BIG_EVENT = repeat("x", 60_000)
function flood(req)
    return Res.sse() do events
        try
            while isopen(events)
                write(events, SSEEvent(BIG_EVENT))
            end
        finally
            Threads.atomic_add!(producer_stopped, 1)
        end
    end
end
function paced(req)
    return Res.sse() do events
        for i in 1:15
            write(events, SSEEvent("tick-$i"))
            sleep(0.1)
        end
    end
end
function make_app()
    app = App()
    urlpatterns(app, "",
        path("/huge", req -> Res.file(req, huge; stream = true); method = "GET"),
        path("/medium", req -> Res.file(req, medium; stream = true); method = "GET"),
        path("/flood", flood; method = "GET"),
        path("/paced", paced; method = "GET"))
    return app
end
H = "Host: localhost\r\n"

@testset "write_timeout per chunk and per event ($kind)" for kind in SERVER_KINDS
    app = make_app()
    port = get_free_port()
    serve_fn(kind)(app; host = HOST, port, async = true, show_banner = false, access_log = nothing,
                   write_timeout = 0.5, idle_timeout = 0)
    try
        @testset "a client that stops reading a streamed file is cut at the deadline" begin
            sock = Sockets.connect(HOST, port)
            try
                write(sock, "GET /huge HTTP/1.1\r\n$(H)\r\n")        # and never read
                @test wait_for(() -> open_connections(app) == 1)     # reached
                t0 = time()
                @test wait_for(() -> open_connections(app) == 0; limit = 20.0)
                @test time() - t0 < 15.0
            finally
                close(sock)
            end
        end

        @testset "a steady slow reader of a streamed file gets all of it: the deadline is per chunk" begin
            # `curl --limit-rate 4M`: a client that reads steadily with a small buffer, so each
            # 64 KiB write waits a fraction of a second while the 24 MiB download takes about 5 s,
            # past a 2 s deadline and past what the socket buffers hold. A deadline per response
            # would cut it at 2 s (curl exits 18, a partial file); per chunk, it arrives whole. A
            # server of its own at 2 s: curl's rate limiter pauses longer than the 0.5 s above, and
            # both servers then cut it. Julia's own `TCPSocket` cannot show this either: libuv reads
            # megabytes ahead, then pauses its reads for seconds.
            curl = Sys.which("curl")
            @test curl !== nothing
            app2 = make_app()
            port2 = get_free_port()
            serve_fn(kind)(app2; host = HOST, port = port2, async = true, show_banner = false,
                           access_log = nothing, write_timeout = 2, idle_timeout = 0)
            try
                if curl !== nothing
                    out = joinpath(dir, "medium-$(kind).out")
                    t0 = time()
                    p = run(ignorestatus(`$curl -s --limit-rate 4M -o $out http://$(HOST):$(port2)/medium`))
                    elapsed = time() - t0
                    @test p.exitcode == 0
                    @test elapsed > 2.5                               # past the deadline
                    @test filesize(out) == length(medium_bytes)
                    @test read(out) == medium_bytes
                end
            finally
                terminate(app2)
            end
        end

        @testset "a client that stops reading an SSE stream is cut, and the producer stops" begin
            producer_stopped[] = 0
            sock = Sockets.connect(HOST, port)
            try
                write(sock, "GET /flood HTTP/1.1\r\n$(H)\r\n")       # and never read
                @test wait_for(() -> open_connections(app) == 1)
                @test wait_for(() -> open_connections(app) == 0; limit = 20.0)
                @test wait_for(() -> producer_stopped[] == 1; limit = 20.0)
            finally
                close(sock)
            end
        end

        @testset "an SSE stream longer than the deadline is not cut: the deadline is per read" begin
            sock = Sockets.connect(HOST, port)
            try
                write(sock, "GET /paced HTTP/1.1\r\n$(H)Connection: close\r\n\r\n")
                t0 = time()
                reply = String(read(sock))                            # to the server's close
                @test time() - t0 > 1.0                               # 15 events, 0.1 s apart
                @test count("data: tick-", reply) == 15
                @test endswith(reply, "0\r\n\r\n")                    # the last chunk: ended, not cut
            finally
                close(sock)
            end
        end
    finally
        terminate(app)
    end
end

@testset "the drain with a live SSE stream ($kind)" for kind in SERVER_KINDS
    pausing_stopped = Threads.Atomic{Int}(0)
    sleeping_stopped = Threads.Atomic{Int}(0)
    function pausing(req)
        return Res.sse() do events
            try
                write(events, SSEEvent("hello"))
                while Res.pause(events, 30)
                    write(events, SSEEvent("ping"))
                end
            finally
                Threads.atomic_add!(pausing_stopped, 1)
            end
        end
    end
    function sleeping(req)
        return Res.sse() do events
            try
                while isopen(events)
                    write(events, SSEEvent("tick"))
                    sleep(0.05)
                end
            finally
                Threads.atomic_add!(sleeping_stopped, 1)
            end
        end
    end
    function stream_one(port, route)
        sock = Sockets.connect(HOST, port)
        write(sock, "GET $route HTTP/1.1\r\n$(H)\r\n")
        seen = IOBuffer()
        reader = @async try
            while true
                c = readavailable(sock)
                isempty(c) && break
                write(seen, c)
            end
        catch
        end
        return sock, seen, reader
    end
    terminate_logged(app; kw...) = begin
        logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
        task = Threads.@spawn Base.CoreLogging.with_logger(() -> terminate(app; kw...), logger)
        task, logger
    end
    warned(logger) = lock(() -> any(r -> occursin("did not drain", string(r.message)), logger.logs), logger.lock)

    @testset "a producer on Res.pause ends at once, and the drain is graceful" begin
        app = App()
        urlpatterns(app, "", path("/p", pausing; method = "GET"))
        port = get_free_port()
        serve_fn(kind)(app; host = HOST, port, async = true, show_banner = false, access_log = nothing,
                       shutdown_timeout = 10)
        sock, seen, reader = stream_one(port, "/p")
        try
            @test wait_for(() -> occursin("data: hello", String(copy(seen.data[1:seen.size]))))   # live
            t0 = time()
            stopping, logger = terminate_logged(app)
            @test wait_for(() -> istaskdone(stopping); limit = 15.0)
            @test time() - t0 < 5.0
            @test !warned(logger)
            @test wait_for(() -> pausing_stopped[] == 1)
            @test wait_for(() -> istaskdone(reader))
            @test endswith(String(copy(seen.data[1:seen.size])), "0\r\n\r\n")   # ended, not cut
        finally
            close(sock)
            terminate(app)
        end
    end

    @testset "a producer on sleep is cut at shutdown_timeout, and stops" begin
        app = App()
        urlpatterns(app, "", path("/s", sleeping; method = "GET"))
        port = get_free_port()
        serve_fn(kind)(app; host = HOST, port, async = true, show_banner = false, access_log = nothing,
                       shutdown_timeout = 1)
        sock, seen, reader = stream_one(port, "/s")
        try
            @test wait_for(() -> occursin("data: tick", String(copy(seen.data[1:seen.size]))))
            t0 = time()
            stopping, logger = terminate_logged(app)
            @test wait_for(() -> istaskdone(stopping); limit = 15.0)
            @test 0.9 <= time() - t0 < 6.0                        # the timeout, then the force
            @test warned(logger)
            @test wait_for(() -> sleeping_stopped[] == 1; limit = 10.0)
            @test wait_for(() -> istaskdone(reader))
        finally
            close(sock)
            terminate(app)
        end
    end
end
end
