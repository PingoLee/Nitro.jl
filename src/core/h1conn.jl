# ── Nitro's HTTP/1.1 connection: the type and the read side (#1021 step 2) ──────────────────────
# Included into `module Core` by src/core.jl, after transport.jl. Not exported, and not reachable
# from `serve` until #1021 step 9: only tests and bench/ start it (`_listen_h1`, h1server.jl).
#
# One concrete struct around Reseau's TCP connection (#967 point 2): the read buffer, the head
# parser's resume state, the chunked decoder, and the connection's state. It is the type the write
# path (h1write.jl) takes, so the write is typed through and `--trim` sees every call. It is not
# public API: no application sees it in this step (STREAM is #1021 step 6).
#
# What the connection does between and around requests follows HTTP.jl 2.16's `_serve_h1_conn!`
# (src/http_server.jl, MIT, notice in LICENSE.md), since `serve` runs on that loop today and the
# differential test (test/h1server_tests.jl) holds this one to it: the four deadlines in its order,
# the error statuses it answers before closing, its drain before a close, its `100 Continue`.

using .Util: HTTP1Head, HTTP1HeadScanner, HTTP1Refused, HTTP1Limits, HTTP1ChunkedDecoder,
    HTTP1_FRAMING_NONE, HTTP1_FRAMING_LENGTH, HTTP1_FRAMING_CHUNKED, parse_request_head!, decode_chunked!,
    chunked_done

const _H1_TCP = Reseau.TCP

# HTTP.jl `_ConnReader`'s buffer. It grows only with the bytes a head occupies, up to the parser's
# limits (`_h1_head_capacity`).
const _H1_READ_BUFFER_BYTES = 16 * 1024
# HTTP.jl `_FIXED_BODY_COALESCE_BYTES`: a fixed body up to this size goes out in the head's write.
const _H1_COALESCE_BYTES = 4096
# HTTP.jl `_drain_before_close!`: before a close the peer may not expect, read and discard what it
# still sends, for at most 500 ms and 1 MiB, so the kernel does not reset the connection and lose
# the response the peer has received but not read (RFC 9112 §9.6).
const _H1_DRAIN_NS = Int64(500_000_000)
const _H1_DRAIN_BYTES = 1024 * 1024
const _H1_DRAIN_READ_BYTES = 16 * 1024

"""
    H1Timeouts(; read_header_ns, read_ns, idle_ns, write_ns)

The four timeouts `serve` forwards to HTTP.jl today (`read_header_timeout`, `read_timeout`,
`idle_timeout`, `write_timeout`), in nanoseconds, `0` for none. The defaults are what `serve` hands
HTTP.jl when the caller says nothing (`preprocesskwargs`): 15 s for the head and 120 s idle, no
read or write timeout. `HTTP.listen!`'s own defaults are all off; `serve` never uses them.

Each bounds what it bounds in HTTP.jl 2.16:
- `read_header_ns`: the request head, from the first iteration's start (the first request) or from
  the first byte of the next one (later requests); falls back to `read_ns`;
- `read_ns`: the request body. `0` CLEARS the head's deadline for the body, as HTTP.jl does
  (Go's `ReadHeaderTimeout` contract, #316), so with the defaults a body read is unbounded in time;
- `idle_ns`: the wait for the next request on a kept-alive connection; falls back to `read_ns`;
- `write_ns`: the response write.
"""
struct H1Timeouts
    read_header_ns::Int64
    read_ns::Int64
    idle_ns::Int64
    write_ns::Int64
end

function H1Timeouts(; read_header_ns::Integer = round(Int64, DEFAULT_READ_HEADER_TIMEOUT_SECONDS * 1e9),
                    read_ns::Integer = 0,
                    idle_ns::Integer = round(Int64, DEFAULT_IDLE_TIMEOUT_SECONDS * 1e9),
                    write_ns::Integer = 0)
    (read_header_ns >= 0 && read_ns >= 0 && idle_ns >= 0 && write_ns >= 0) ||
        throw(ArgumentError("H1Timeouts: every timeout is >= 0 nanoseconds (0 = none)"))
    return H1Timeouts(Int64(read_header_ns), Int64(read_ns), Int64(idle_ns), Int64(write_ns))
end

_h1_any_timeout(t::H1Timeouts)::Bool = t.read_header_ns > 0 || t.read_ns > 0 || t.idle_ns > 0 || t.write_ns > 0

"""
    H1Options(timeouts, limits, max_body_bytes, rejection_headers)

What one `_listen_h1` server applies to every connection: the timeouts, the parser's limits, the
body cap (`0` = none, as `serve(max_body_bytes = nothing)`), and the headers a refusal written
before the middleware chain carries (`SecurityHeaders`' vector, as `stream_handler` takes it).
"""
struct H1Options
    timeouts::H1Timeouts
    limits::HTTP1Limits
    max_body_bytes::Int64
    rejection_headers::Vector{Pair{String,String}}
end

"""
    H1Conn

One HTTP/1.1 connection. Every field is concrete (test/h1server_types_tests.jl).

- `buf[lo:hi]` holds bytes received and not yet consumed: the rest of a head, a body's first
  bytes, or a pipelined request.
- `out` is the response head (and a small body), reused per response.
- `scanner` is the head parser's resume state; it resets itself when it returns a head.
- `decoder` is the chunked decoder, replaced after each chunked body, since its trailers are handed
  to the request.
- `idle` is whether the connection is between requests, read by `close(::H1Server)`, which closes
  idle connections and leaves active ones to finish their response.
- `requests` counts the requests served on it.
"""
mutable struct H1Conn
    const tcp::Reseau.TCP.Conn
    const buf::Vector{UInt8}
    lo::Int
    hi::Int
    const out::Vector{UInt8}
    const ip::Union{IPv4, IPv6}
    const scanner::HTTP1HeadScanner
    decoder::HTTP1ChunkedDecoder
    @atomic idle::Bool
    requests::Int
end

function H1Conn(tcp::Reseau.TCP.Conn)
    addr = _H1_TCP.remote_addr(tcp)
    # Fail closed, as `_peer_ip` does (#404): an unreadable peer is `0.0.0.0`, never loopback.
    ip = addr === nothing ? _UNKNOWN_PEER : _socketaddr_ip(addr)
    return H1Conn(tcp, Vector{UInt8}(undef, _H1_READ_BUFFER_BYTES), 1, 0, UInt8[], ip, HTTP1HeadScanner(),
                  HTTP1ChunkedDecoder(), true, 0)
end

# ── Deadlines, in HTTP.jl 2.16's order ──────────────────────────────────────────────────────────
#
# The calls and their order are HTTP.jl's (`_set_read_deadline_for_header!`, `…_for_body!`,
# `_set_write_deadline!`, `_clear_deadlines!`, `_set_idle_deadline!`): each change of deadline has a
# cost, and the spike measured the loop with exactly these (bench/spike_server/README.md, hard part
# 2). With the defaults that is four calls per request: head, body (clears), clear, idle.

@inline _h1_deadline_after(ns::Int64)::Int64 = ns <= 0 ? Int64(0) : Int64(time_ns()) + ns

function _h1_header_deadline!(c::H1Conn, t::H1Timeouts)::Nothing
    _h1_any_timeout(t) || return nothing
    _H1_TCP.set_read_deadline!(c.tcp, _h1_deadline_after(t.read_header_ns > 0 ? t.read_header_ns : t.read_ns))
    return nothing
end

function _h1_body_deadline!(c::H1Conn, t::H1Timeouts)::Nothing
    _h1_any_timeout(t) || return nothing
    _H1_TCP.set_read_deadline!(c.tcp, _h1_deadline_after(t.read_ns))
    return nothing
end

function _h1_write_deadline!(c::H1Conn, t::H1Timeouts)::Nothing
    t.write_ns > 0 || return nothing
    _H1_TCP.set_write_deadline!(c.tcp, _h1_deadline_after(t.write_ns))
    return nothing
end

function _h1_clear_deadlines!(c::H1Conn, t::H1Timeouts)::Nothing
    _h1_any_timeout(t) || return nothing
    try
        _H1_TCP.set_deadline!(c.tcp, Int64(0))
    catch err
        # HTTP.jl ignores this one's failure too: a connection closed underneath is going anyway.
        err isa InterruptException && rethrow()
    end
    return nothing
end

function _h1_idle_deadline!(c::H1Conn, t::H1Timeouts)::Nothing
    ns = t.idle_ns > 0 ? t.idle_ns : t.read_ns
    ns <= 0 && return nothing
    _H1_TCP.set_read_deadline!(c.tcp, _h1_deadline_after(ns))
    return nothing
end

# ── Classifying a connection's failures ─────────────────────────────────────────────────────────

# A read deadline that passed: HTTP.jl answers it 408 (`_server_error_status`).
_h1_timed_out(@nospecialize(err))::Bool = err isa Reseau.IOPoll.DeadlineExceededError

# The peer went away, or the connection was closed underneath (`close(::H1Server)`): the connection
# ends, and nothing is logged. HTTP.jl's `_classify_server_conn_error` closes on the same set.
function _h1_peer_gone(@nospecialize(err))::Bool
    return err isa Reseau.IOPoll.NetClosingError || err isa EOFError || err isa Base.IOError ||
           err isa SystemError || err isa Reseau.SocketOps.SocketError
end

# ── Reading ─────────────────────────────────────────────────────────────────────────────────────

# The most a head can occupy in the buffer: the request line, the header section and its empty line.
# The parser refuses past its limits before the buffer reaches this, so it is a backstop.
_h1_head_capacity(l::HTTP1Limits)::Int = l.max_line_bytes + l.max_header_bytes + 4

# Read more bytes after `hi`, compacting first. Returns the count read, `0` at end of stream. The
# buffer grows, up to `cap`, only when the unread bytes fill it; `-1` when they fill it at `cap`.
function _h1_fill!(c::H1Conn, cap::Int)::Int
    buf = c.buf
    if c.lo > c.hi
        c.lo = 1
        c.hi = 0
    elseif c.lo > 1
        n = c.hi - c.lo + 1
        copyto!(buf, 1, buf, c.lo, n)
        c.lo = 1
        c.hi = n
    end
    if c.hi == length(buf)
        length(buf) >= cap && return -1
        resize!(buf, min(2 * length(buf), cap))
    end
    n = readbytes!(c.tcp, view(buf, c.hi+1:length(buf)), length(buf) - c.hi; all = false)
    c.hi += n
    return n
end

# After a large head the buffer is back to its usual size before the connection waits for the next
# request, so a connection that sent one big head and went idle does not keep ~1 MiB for its life.
# Only when what is still unread (a pipelined request) fits.
function _h1_shrink!(c::H1Conn)::Nothing
    buf = c.buf
    length(buf) > _H1_READ_BUFFER_BYTES || return nothing
    n = c.hi - c.lo + 1
    n <= _H1_READ_BUFFER_BYTES || return nothing
    n > 0 && copyto!(buf, 1, buf, c.lo, n)
    c.lo = 1
    c.hi = max(n, 0)
    resize!(buf, _H1_READ_BUFFER_BYTES)
    sizehint!(buf, _H1_READ_BUFFER_BYTES; shrink = true)
    return nothing
end

# Why a request was not read: the status to answer before closing, and whether the client may still
# be sending a body to swallow first (the 413).
struct _H1Abort
    status::Int16
    drain::Bool
end
# The stream ended inside a head or a body: HTTP.jl's reader raises a `ParseError` there, which its
# loop answers 400 before closing, even to a fresh connection that sent nothing at all. An end of
# stream BETWEEN requests (the idle wait) closes quietly, in both.
const _H1_TRUNCATED = _H1Abort(Int16(400), false)

"""
    _h1_read_head!(c, limits) -> HTTP1Head | _H1Abort

Read one request head with Nitro's parser over the growing buffer. A parser refusal's status, or
`400` when the stream ends before a complete head (`_H1_TRUNCATED`), as HTTP.jl answers both.
"""
function _h1_read_head!(c::H1Conn, limits::HTTP1Limits)::Union{HTTP1Head, _H1Abort}
    cap = _h1_head_capacity(limits)
    while true
        r = parse_request_head!(c.scanner, c.buf, c.lo, c.hi, limits)
        if r isa HTTP1Head
            c.lo += r.consumed
            return r
        elseif r isa HTTP1Refused
            return _H1Abort(r.status, false)
        end
        n = _h1_fill!(c, cap)
        n < 0 && return _H1Abort(Int16(431), false)
        n == 0 && return _H1_TRUNCATED
    end
end

# `HTTP/1.1 100 Continue`, what HTTP.jl writes when a handler first reads the body of a request that
# asked for it (`_maybe_write_continue!`). The parser sets `expect_continue` only for HTTP/1.1, so
# an HTTP/1.0 client asking for one does not get it (RFC 9110 §10.1.1); HTTP.jl sends it anyway.
const _H1_CONTINUE = Vector{UInt8}(codeunits("HTTP/1.1 100 Continue\r\n\r\n"))

"""
    _h1_read_body!(c, head, opts) -> Vector{UInt8} | _H1Abort

Read the request's body whole, under `opts.max_body_bytes`, as `stream_handler`'s
`_http_stream_request` does today:

- a `Content-Length` over the cap is refused before any read (`413`, and no `100 Continue`, so a
  client waiting for one never sends the body);
- a chunked body is decoded with the parser's `HTTP1ChunkedDecoder` and refused once its decoded
  bytes pass the cap (`413`);
- `Expect: 100-continue` is answered before the first read, once the head is accepted and the body
  is wanted;
- the buffer grows with the bytes received, never with the client's claim.

A stream that ends mid-body is answered `400` (`_H1_TRUNCATED`) and a passed body deadline `408`,
as HTTP.jl answers them.
"""
function _h1_read_body!(c::H1Conn, head::HTTP1Head, opts::H1Options)::Union{Vector{UInt8}, _H1Abort}
    framing = head.framing
    framing == HTTP1_FRAMING_NONE && return UInt8[]
    limit = opts.max_body_bytes
    if framing == HTTP1_FRAMING_LENGTH
        declared = head.content_length
        declared == 0 && return UInt8[]
        # Refused before any read: `drain` only when the client is not waiting for a `100 Continue`,
        # since swallowing would invite the very body refused.
        limit > 0 && declared > limit && return _H1Abort(Int16(413), !head.expect_continue)
        head.expect_continue && write(c.tcp, _H1_CONTINUE)
        return _h1_read_length_body!(c, declared)
    end
    head.expect_continue && write(c.tcp, _H1_CONTINUE)
    return _h1_read_chunked_body!(c, opts)
end

function _h1_read_length_body!(c::H1Conn, declared::Int64)::Union{Vector{UInt8}, _H1Abort}
    body = Vector{UInt8}(undef, Int(min(declared, Int64(_STREAM_CHUNK_BYTES))))
    got = 0
    have = c.hi - c.lo + 1
    if have > 0
        take = Int(min(Int64(have), declared))
        take > length(body) && resize!(body, take)
        copyto!(body, 1, c.buf, c.lo, take)
        c.lo += take
        got = take
    end
    while got < declared
        if got == length(body)
            resize!(body, Int(min(declared, Int64(2 * length(body)))))
        end
        k = readbytes!(c.tcp, view(body, got+1:length(body)), length(body) - got; all = false)
        k == 0 && return _H1_TRUNCATED
        got += k
    end
    length(body) == got || resize!(body, got)
    return body
end

function _h1_read_chunked_body!(c::H1Conn, opts::H1Options)::Union{Vector{UInt8}, _H1Abort}
    d = c.decoder
    limit = opts.max_body_bytes
    body = UInt8[]
    while true
        if c.lo <= c.hi
            r = decode_chunked!(d, c.buf, c.lo, c.hi, body, opts.limits)
            r isa HTTP1Refused && return _H1Abort(r.status, false)
            c.lo += r
            # Once past the cap, refused: at most one buffer's worth past it is ever held.
            limit > 0 && length(body) > limit && return _H1Abort(Int16(413), true)
            chunked_done(d) && return body
        end
        n = _h1_fill!(c, length(c.buf))
        n == 0 && return _H1_TRUNCATED
    end
end

# The trailers of the chunked body just read, handed to the request, and a fresh decoder for the
# next one, since the request adopts the trailer vector.
function _h1_take_trailers!(c::H1Conn)::HTTP.Headers
    trailers = c.decoder.trailers
    c.decoder = HTTP1ChunkedDecoder()
    return trailers
end

# ── Refusals before the middleware chain ────────────────────────────────────────────────────────

# HTTP.jl `_try_write_server_error!`: the status with `Connection: close` and an empty body, the
# write side closed, then the drain. Its head is `Response(status; close = true, content_length =
# 0)`'s, byte for byte: the status line, `Connection: close`, `Content-Length: 0`.
function _h1_write_error!(c::H1Conn, status::Integer)::Nothing
    try
        out = c.out
        empty!(out)
        _h1_append!(out, "HTTP/1.1 ")
        _h1_append_int!(out, Int(status))
        push!(out, UInt8(' '))
        _h1_append!(out, _h1_status_text(Int(status)))
        _h1_append!(out, "\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
        write(c.tcp, out)
    catch err
        err isa InterruptException && rethrow()
    end
    _h1_close_write_and_drain!(c)
    return nothing
end

# Half-close, then read and discard what the peer still sends, bounded in time and bytes.
function _h1_close_write_and_drain!(c::H1Conn)::Nothing
    try
        closewrite(c.tcp)
    catch err
        err isa InterruptException && rethrow()
    end
    try
        _H1_TCP.set_read_deadline!(c.tcp, _h1_deadline_after(_H1_DRAIN_NS))
        drained = 0
        # What the buffer already holds counts, and is discarded without a read.
        drained += max(0, c.hi - c.lo + 1)
        c.lo = c.hi + 1
        scratch = Vector{UInt8}(undef, _H1_DRAIN_READ_BYTES)
        while drained < _H1_DRAIN_BYTES
            n = readbytes!(c.tcp, scratch, length(scratch); all = false)
            n == 0 && break
            drained += n
        end
    catch err
        err isa InterruptException && rethrow()
    end
    return nothing
end

# The 413 for a body past `max_body_bytes`, as `stream_handler` answers it today
# (`_reject_oversized_body!`, `_send_rejection!`): the same log records, the same body and headers,
# and the same bounded swallow first when the client is already sending, then the close. HTTP.jl
# then half-closes and drains, since the body was left unread.
function _h1_reject_oversized!(c::H1Conn, head::HTTP1Head, opts::H1Options, drain::Bool)::Nothing
    limit = opts.max_body_bytes
    @warn("Refusing request bodies over max_body_bytes with 413 (detail at debug level)",
          limit = limit, maxlog = 1)
    @debug("Request body exceeds max_body_bytes; refused with 413",
           method = head.method, declared_content_length = head.content_length, limit = limit)
    if drain && _swallow_declared(head.content_length)
        _h1_swallow!(c, _MAX_SWALLOW_BYTES)
    end
    resp = HTTP.Response(413, copy(opts.rejection_headers),
                         "Request body exceeds the configured limit of $(limit) bytes")
    resp.close = true
    try
        _h1_write_deadline!(c, opts.timeouts)
        _h1_write_response!(c, resp, codeunits(resp.body), _H1Request(head))
    catch err
        err isa InterruptException && rethrow()
    end
    _h1_close_write_and_drain!(c)
    return nothing
end

# `_swallow_request_body!` over the connection: at most `budget` bytes, within
# `_SWALLOW_TIMEOUT_NS`, and a peer that leaves while being swallowed is the expected case.
function _h1_swallow!(c::H1Conn, budget::Int)::Nothing
    try
        _H1_TCP.set_read_deadline!(c.tcp, Int64(time_ns()) + _SWALLOW_TIMEOUT_NS)
        spent = max(0, c.hi - c.lo + 1)
        c.lo = c.hi + 1
        scratch = Vector{UInt8}(undef, min(budget, _SWALLOW_READ_BYTES))
        while spent < budget
            n = readbytes!(c.tcp, scratch, min(length(scratch), budget - spent); all = false)
            n == 0 && break
            spent += n
        end
    catch err
        err isa InterruptException && rethrow()
    end
    return nothing
end
