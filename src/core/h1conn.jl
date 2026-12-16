# ── Nitro's HTTP/1.1 connection: the type and the read side (#1021 step 2) ──────────────────────
# Included into `module Core` by src/core.jl, after transport.jl. Not exported. It is the server
# `serve` runs since #1021 step 9 (`_listen_h1`, h1server.jl), in place of HTTP.jl's.
#
# One concrete struct around Reseau's TCP connection (#967 point 2): the read buffer, the head
# parser's resume state, the chunked decoder, and the connection's state. It is the type the write
# path (h1write.jl) takes, so the write is typed through and `--trim` sees every call. It is not
# public API: no application sees it.
#
# What the connection does between and around requests follows HTTP.jl 2.16's `_serve_h1_conn!`
# (src/http_server.jl, MIT, notice in LICENSE.md), which `serve` ran until #1021 step 9 and which the
# differential test (test/h1server_tests.jl) still holds this one to, as a test-only oracle: the four deadlines in its order,
# the error statuses it answers before closing, its drain before a close, its `100 Continue`. One
# departure (#1027): the loop closes with a lingering close (`_h1_close_lingering!`) on EVERY path
# where the client may still be sending, a pipelined request after `Connection: close` and the
# drain's close included, where HTTP.jl drains only after an error and so loses the response to a
# reset on those two (Windows).

using .Util: HTTP1Head, HTTP1HeadScanner, HTTP1Refused, HTTP1Limits, HTTP1ChunkedDecoder,
    HTTP1_FRAMING_NONE, HTTP1_FRAMING_LENGTH, HTTP1_FRAMING_CHUNKED, parse_request_head!, decode_chunked!,
    chunked_done

const _H1_TCP = Reseau.TCP

# HTTP.jl `_ConnReader`'s buffer. It grows only with the bytes a head occupies, up to the parser's
# limits (`_h1_head_capacity`).
# ── bench/h1-conn-budget: MEASUREMENT BRANCH ONLY, not proposed for merge ──────────────────────
#
# The loop's variant, read once when a server starts (`H1Server.variant`) and copied into each
# connection: `:main` (unchanged), `:dl` (the minimal deadline sequence), `:coarse` (a per-connection
# deadline field and one sweeper per server), `:move` (the request built on the request task). Set by
# the bench server, or by the test harness (`NITRO_H1_VARIANT`), before `serve`.
const _H1_CONN_VARIANT = Ref{Symbol}(:main)
# The per-step probe of the connection task: each step's `time_ns()` delta is added to
# `_H1_PROBE_ACC[][step, threadid()]` (a 16-row column per thread, two cache lines, so no two threads
# share one). Rows: `_H1P_*` below; row 16 counts the requests whose every step was stamped.
const _H1_PROBE = Ref{Bool}(false)
const _H1_PROBE_ACC = Ref{Matrix{Int64}}(zeros(Int64, 16, 1))
const _H1P_HDR_DL  = 1   # the `closing` check and the header deadline
const _H1P_HEAD    = 2   # the head: parse (and a fill when incomplete), the ACTIVE claim
const _H1P_PRE     = 3   # the handler clock, the admission, the request slot, the body deadline
const _H1P_BODY    = 4   # the body read (and the trailers)
const _H1P_BUILD   = 5   # `_transport_request`, the state's fields, `_H1Peer`, the token
const _H1P_SPAWN   = 6   # the request task's creation and `schedule`
const _H1P_WAIT    = 7   # `fetch`: the connection task parked until the request task returns
const _H1P_CLEAR   = 8   # the post-handler clear
const _H1P_POST    = 9   # keep/closing checks, the IDLE store, `_h1_shrink!`
const _H1P_IDLE_DL = 10  # the idle deadline
const _H1P_FILL    = 11  # the idle wait and the fill that ends it
const _H1P_COUNT   = 16
# Every 8th request on a connection, its 11 step deltas, so a step's MEDIAN can be read: a mean takes
# in the GC pauses and the OS preemptions that land on whichever step allocates or runs then.
const _H1_PROBE_SAMPLES = Ref{Matrix{Int64}}(zeros(Int64, 11, 1))
const _H1_PROBE_NSAMPLES = Threads.Atomic{Int}(0)

const _H1_READ_BUFFER_BYTES = 16 * 1024
# HTTP.jl `_FIXED_BODY_COALESCE_BYTES`: a fixed body up to this size goes out in the head's write.
const _H1_COALESCE_BYTES = 4096
# The lingering close's bounds are `Constants.H1_LINGER_NS` and `Constants.H1_LINGER_BYTES` (#1027,
# `_h1_close_lingering!` below).

"""
    H1Timeouts(; read_header_ns, read_ns, idle_ns, write_ns)

The four timeouts `serve` takes (`read_header_timeout`, `read_timeout`,
`idle_timeout`, `write_timeout`), in nanoseconds, `0` for none. The defaults are what `serve` hands
HTTP.jl when the caller says nothing (`preprocesskwargs`): 15 s for the head and 120 s idle, no
read or write timeout.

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
    H1Options(timeouts, limits, max_body_bytes, rejection_headers,
              max_concurrent_requests = 0, max_upgraded_connections = 0, handler_timeout_ns = 0,
              shutting_down = NEVER_SHUTTING_DOWN, keepalive = (15, 15, 9))

What one `_listen_h1` server applies to every connection: the timeouts, the parser's limits, the
body cap (`0` = none, as `serve(max_body_bytes = nothing)`), and the headers a refusal written
before the middleware chain carries (`SecurityHeaders`' vector).

Then what `serve` passes for admission and lifecycle (#1021 step 3), with its meanings and
its `0` = off: the request cap (#298) and the WebSocket budget (#376), the handler's deadline in
nanoseconds (#661), and the run's shutdown signal, which a request's eager cancellation token
captures (`serve` passes `app.service.shutting_down[]`).

Last, the TCP keepalive set on every accepted connection, as `(idle_secs, interval_secs, count)`:
Go's 15 s / 15 s / 9 (`Constants.H1_KEEPALIVE_*`). `serve` always passes those; a test passes others
to force `set_keepalive!` to fail (`_h1_keepalive!`).
"""
struct H1Options
    timeouts::H1Timeouts
    limits::HTTP1Limits
    max_body_bytes::Int64
    rejection_headers::Vector{Pair{String,String}}
    max_concurrent_requests::Int64
    max_upgraded_connections::Int64
    handler_timeout_ns::Int64
    shutting_down::Constants.ShutdownSignal
    keepalive::NTuple{3,Int}
end

const _H1_KEEPALIVE = (Constants.H1_KEEPALIVE_IDLE_S, Constants.H1_KEEPALIVE_INTERVAL_S,
                       Constants.H1_KEEPALIVE_COUNT)

H1Options(timeouts::H1Timeouts, limits::HTTP1Limits, max_body_bytes::Int64,
          rejection_headers::Vector{Pair{String,String}}, max_concurrent_requests::Int64,
          max_upgraded_connections::Int64, handler_timeout_ns::Int64,
          shutting_down::Constants.ShutdownSignal) =
    H1Options(timeouts, limits, max_body_bytes, rejection_headers, max_concurrent_requests,
              max_upgraded_connections, handler_timeout_ns, shutting_down, _H1_KEEPALIVE)

H1Options(timeouts::H1Timeouts, limits::HTTP1Limits, max_body_bytes::Int64,
          rejection_headers::Vector{Pair{String,String}}) =
    H1Options(timeouts, limits, max_body_bytes, rejection_headers, zero(Int64), zero(Int64), zero(Int64),
              Constants.NEVER_SHUTTING_DOWN)

# Whether either cap is on, so a request needs an `_Admission`.
_h1_capped(o::H1Options)::Bool = o.max_concurrent_requests > 0 || o.max_upgraded_connections > 0

# A connection's state, read by the drain (`_graceful_close`), HTTP.jl 2.16's `_ConnState`:
# `NEW` from the accept until its first head is read, `ACTIVE` from a head until the response is
# written (and through a lingering close after it, #1027), `IDLE` between requests with nothing
# buffered. The drain closes an `IDLE` connection at once and a `NEW` one once it is older than 5 s
# (`_H1_NEW_GRACE_S`), and waits for an `ACTIVE` one. It claims the one it closes by a
# compare-and-swap to `CLOSED`, and the loop claims an `IDLE` one back to `ACTIVE` the same way, so
# exactly one of the two decides how a connection going idle during the drain is closed (#1027).
const _H1_NEW = 0x00
const _H1_ACTIVE = 0x01
const _H1_IDLE = 0x02
const _H1_CLOSED = 0x03
const _H1_NEW_GRACE_S = 5

# How a lingering close ended (`H1Conn.linger_end`, #1027): not run; skipped, since the peer had
# already ended its side; the peer's EOF; the byte cap; the time cap; the socket failed or was closed
# underneath (a reset, or `_force_close`).
const _H1_LINGER_NONE = 0x00
const _H1_LINGER_SKIPPED = 0x01
const _H1_LINGER_EOF = 0x02
const _H1_LINGER_BYTES = 0x03
const _H1_LINGER_TIME = 0x04
const _H1_LINGER_ERROR = 0x05

"""
    H1Conn

One HTTP/1.1 connection. Every field is concrete (test/h1server_types_tests.jl).

- `buf[lo:hi]` holds bytes received and not yet consumed: the rest of a head, a body's first
  bytes, or a pipelined request.
- `out` is the response head (and a small body), reused per response.
- `scanner` is the head parser's resume state; it resets itself when it returns a head.
- `decoder` is the chunked decoder, replaced after each chunked body, since its trailers are handed
  to the request.
- `state` is `_H1_NEW`, `_H1_ACTIVE`, `_H1_IDLE` or `_H1_CLOSED`, read by the drain
  (`_graceful_close`), which closes idle connections and leaves active ones to finish their
  response; `accepted_s` is when it was accepted (`time()`, whole seconds), for the drain's grace to
  a `NEW` one.
- `requests` counts the requests served on it.
- `quiet_close` says the connection closes without lingering (#1027): the peer's EOF was read, a
  write found the peer gone, or the lingering close already ran. `linger_end` (`_H1_LINGER_*`) and
  `lingered` (the bytes discarded) record how the lingering close ended. The connection's own task
  writes all three, before the task ends.
- `ws_head` is the current request's head as the client sent it, copied before the middleware chain
  runs, for a request that asks to upgrade: what a WebSocket handshake is checked against (#1021
  step 5), so a middleware that rewrote `req`'s `Origin`, in place or not, cannot widen what is
  admitted (HTTP.jl's server, until #1021 step 9, copied every request's headers for the same reason). `upgraded` says a WebSocket
  took the connection (the handshake was answered, 101 or a refusal): the loop then writes nothing
  more and closes it once the handler returns. Both are written on the request's task while the
  connection's task waits for it.
"""
mutable struct H1Conn <: Types.AbstractH1Conn
    const tcp::Reseau.TCP.Conn
    const buf::Vector{UInt8}
    lo::Int
    hi::Int
    const out::Vector{UInt8}
    const ip::Union{IPv4, IPv6}
    const scanner::HTTP1HeadScanner
    decoder::HTTP1ChunkedDecoder
    @atomic state::UInt8
    const accepted_s::Int64
    requests::Int
    quiet_close::Bool
    linger_end::UInt8
    lingered::Int
    ws_head::Request
    upgraded::Bool
    # bench/h1-conn-budget
    const variant::Symbol
    dl_rd::Int64               # :dl, the read deadline the loop last set (0 = none)
    @atomic coarse_dl::Int64   # :coarse, the deadline the sweeper enforces (0 = none, -1 = swept)
    const coarse_lock::ReentrantLock  # :coarse, the server's lock, which the sweeper holds
    pt::UInt64                 # the probe's last stamp
    const pdelta::Vector{Int64} # the probe's deltas for the current request
end

# What `H1Conn.ws_head` holds until a request asks to upgrade: never read before one does.
const _H1_NO_WS_HEAD = _transport_request("GET", "/", Headers(), nothing, Types.EMPTY_BODY, nothing,
                                          0x01, 0x01, false)

function H1Conn(tcp::Reseau.TCP.Conn, variant::Symbol = :main, coarse_lock::ReentrantLock = ReentrantLock())
    addr = _H1_TCP.remote_addr(tcp)
    # Fail closed (#404, `_UNKNOWN_PEER`): an unreadable peer is `0.0.0.0`, never loopback.
    ip = addr === nothing ? _UNKNOWN_PEER : _socketaddr_ip(addr)
    return H1Conn(tcp, Vector{UInt8}(undef, _H1_READ_BUFFER_BYTES), 1, 0, UInt8[], ip, HTTP1HeadScanner(),
                  HTTP1ChunkedDecoder(), _H1_NEW, floor(Int64, time()), 0, false, _H1_LINGER_NONE, 0,
                  _H1_NO_WS_HEAD, false, variant, Int64(0), Int64(0), coarse_lock, UInt64(0),
                  _H1_PROBE[] ? zeros(Int64, 11) : Int64[])
end

# The probe's stamp: the time since the last one into `slot`. Only on the connection's own task.
@inline function _h1p!(c::H1Conn, probe::Bool, slot::Int)::Nothing
    probe || return nothing
    t = time_ns()
    acc = _H1_PROBE_ACC[]
    d = Int64(t - c.pt)
    @inbounds acc[slot, Threads.threadid()] += d
    slot <= length(c.pdelta) && (@inbounds c.pdelta[slot] = d)
    c.pt = t
    return nothing
end
# At the end of a request's cycle (its idle fill): every 8th request's deltas into the samples.
@noinline function _h1p_sample!(c::H1Conn, probe::Bool)::Nothing
    probe || return nothing
    if c.requests % 8 == 0 && length(c.pdelta) == 11
        smp = _H1_PROBE_SAMPLES[]
        i = Threads.atomic_add!(_H1_PROBE_NSAMPLES, 1) + 1
        if i <= size(smp, 2)
            @inbounds for k in 1:11
                smp[k, i] = c.pdelta[k]
            end
        end
    end
    fill!(c.pdelta, 0)
    return nothing
end
@inline function _h1p_count!(probe::Bool)::Nothing
    probe || return nothing
    acc = _H1_PROBE_ACC[]
    @inbounds acc[_H1P_COUNT, Threads.threadid()] += 1
    return nothing
end

# ── V-dl: a read deadline only where a read will observe it ─────────────────────────────────────
#
# Reseau's deadline firing only marks the descriptor expired and wakes a waiter (`deadline_fire!`),
# and nothing in the loop reads the socket except the head, body, idle, lingering and swallow reads
# (the disconnect probe peeks with a raw `recv`, which no deadline governs). So each of those reads
# arming its own deadline just before its FIRST socket read keeps every timeout's semantics, and a
# deadline no read would observe need not be set at all. A `0` over a `0` is skipped here, before
# Reseau's incref and lock.
@inline function _h1_dl_set_read!(c::H1Conn, target::Int64)::Nothing
    (target == 0 && c.dl_rd == 0) && return nothing
    _H1_TCP.set_read_deadline!(c.tcp, target)
    c.dl_rd = target
    return nothing
end

@inline _h1_dl_header_target(t::H1Timeouts)::Int64 =
    _h1_any_timeout(t) ? _h1_deadline_after(t.read_header_ns > 0 ? t.read_header_ns : t.read_ns) : Int64(0)

# Whether reading this head's body reads the socket: not when it has none, or when it is all
# buffered already. A chunked body is assumed to (conservative).
function _h1_body_needs_read(c::H1Conn, head::HTTP1Head)::Bool
    head.framing == HTTP1_FRAMING_NONE && return false
    head.framing == HTTP1_FRAMING_LENGTH && return head.content_length > Int64(max(0, c.hi - c.lo + 1))
    return true
end

# ── V-coarse: a per-connection deadline, enforced by one sweeper per server ──────────────────────
#
# The connection task stores its phase's deadline (`coarse_dl`, an atomic swap) instead of changing
# Reseau's timer heap. The sweeper (`_h1_sweep!`, src/core/h1server.jl) claims a passed one by a
# compare-and-swap to `_H1_SWEPT` and sets an already-passed Reseau read deadline, under the server's
# lock: the blocked read then fails exactly as a passed deadline fails it today, so the 408 and the
# quiet idle close are the loop's own. A connection that moves to its next phase after a sweep (the
# bytes arrived first) takes the same lock, so after the sweeper's set, and clears it.
const _H1_SWEPT = Int64(-1)

@inline function _h1_coarse_set!(c::H1Conn, target::Int64)::Nothing
    old = @atomicswap c.coarse_dl = target
    old == _H1_SWEPT && _h1_coarse_unsweep!(c)
    return nothing
end

@noinline function _h1_coarse_unsweep!(c::H1Conn)::Nothing
    lock(c.coarse_lock)
    try
        _H1_TCP.set_read_deadline!(c.tcp, Int64(0))
    catch err
        err isa InterruptException && rethrow()
    finally
        unlock(c.coarse_lock)
    end
    return nothing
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
# ends, and nothing is logged. HTTP.jl's `_classify_server_conn_error` closes on the same set; a
# socket's errno (ECONNRESET, EPIPE, …) reaches here as a `SystemError`. This named
# `Reseau.SocketOps.SocketError` too, which Reseau does not define, so every error none of the other
# four types matched (a passed write deadline, above all) threw `UndefVarError` from inside the
# caller's `catch` (#1021 step 4 found it).
function _h1_peer_gone(@nospecialize(err))::Bool
    return err isa Reseau.IOPoll.NetClosingError || err isa EOFError || err isa Base.IOError ||
           err isa SystemError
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
    # The peer ended its side: nothing more will arrive, so a close needs no lingering (#1027).
    n == 0 && (c.quiet_close = true)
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

# V-dl's `_h1_read_head!`: the header deadline armed before the head's first socket read, never
# when the bytes the idle wait read already hold the whole head.
function _h1_read_head_dl!(c::H1Conn, limits::HTTP1Limits, t::H1Timeouts)::Union{HTTP1Head, _H1Abort}
    cap = _h1_head_capacity(limits)
    armed = false
    while true
        r = parse_request_head!(c.scanner, c.buf, c.lo, c.hi, limits)
        if r isa HTTP1Head
            c.lo += r.consumed
            return r
        elseif r isa HTTP1Refused
            return _H1Abort(r.status, false)
        end
        if !armed
            _h1_dl_set_read!(c, _h1_dl_header_target(t))
            armed = true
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

Read the request's body whole, under `opts.max_body_bytes`, as the HTTP.jl-era `stream_handler`'s
`_http_stream_request` did:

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
        k == 0 && (c.quiet_close = true; return _H1_TRUNCATED)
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
            # Sized once, by the bytes already received: a chunked body decodes to no more bytes than
            # it took on the wire, so this never allocates past what the client sent, whatever a
            # chunk-size line claims. A body that arrived whole (the common case) is then decoded
            # into one allocation instead of growing by `append!` from empty, which at 12 KiB in
            # 4 KiB chunks allocated three buffers, 3.2 bodies (test/h1server_tests.jl). Only while
            # the body is empty: later reads keep `append!`'s doubling, so a trickled body is not
            # copied once per read.
            isempty(body) && sizehint!(body, c.hi - c.lo + 1)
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
function _h1_take_trailers!(c::H1Conn)::Union{Nothing, Headers}
    trailers = c.decoder.trailers
    c.decoder = HTTP1ChunkedDecoder()
    return isempty(trailers) ? nothing : trailers
end

# ── Refusals before the middleware chain ────────────────────────────────────────────────────────

# HTTP.jl `_try_write_server_error!`: the status with `Connection: close` and an empty body, then
# the lingering close (#1027), which is HTTP.jl's half-close and drain there. Its head is `Response(status; close = true, content_length =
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
    _h1_close_lingering!(c)
    return nothing
end

"""
    _h1_close_lingering!(c::H1Conn)

The lingering close (#1027), before the caller closes the socket on a path where the client may
still be sending: a pipelined request after `Connection: close`, a refusal, the drain's close of a
connection that has just answered. Closing a socket that still holds unread input makes the kernel
reset the connection, and a reset can make the client drop the response it had received but not yet
read (Windows does so at once). So:

1. half-close (`closewrite`): the client sees the end of the response;
2. discard what is already buffered, then read and discard until the client's EOF, at most
   `Constants.H1_LINGER_BYTES` and for at most `Constants.H1_LINGER_NS`, whichever comes first;
3. return, and the caller closes: with nothing unread left, the kernel sends no reset.

Go's `closeWriteAndWait` and nginx's `lingering_close`; HTTP.jl 2.16's `_drain_before_close!`, which
it runs after an error only. Skipped when the peer already ended its side or the linger already ran
(`quiet_close`). Every failure ends it quietly except an interrupt: a socket the drain's
`_force_close` closes underneath ends it at once. The read buffer is the scratch space, so nothing is
allocated.
"""
function _h1_close_lingering!(c::H1Conn)::Nothing
    if c.quiet_close
        c.linger_end == _H1_LINGER_NONE && (c.linger_end = _H1_LINGER_SKIPPED)
        return nothing
    end
    c.quiet_close = true
    ended = _H1_LINGER_ERROR
    drained = 0
    c.variant === :coarse && _h1_coarse_set!(c, Int64(0))
    try
        closewrite(c.tcp)
        _H1_TCP.set_read_deadline!(c.tcp, _h1_deadline_after(Constants.H1_LINGER_NS))
        # What the buffer already holds counts, and is discarded without a read.
        drained = max(0, c.hi - c.lo + 1)
        c.lo = 1
        c.hi = 0
        buf = c.buf
        ended = _H1_LINGER_BYTES
        while drained < Constants.H1_LINGER_BYTES
            n = readbytes!(c.tcp, buf, length(buf); all = false)
            if n == 0
                ended = _H1_LINGER_EOF
                break
            end
            drained += n
        end
    catch err
        err isa InterruptException && rethrow()
        ended = _h1_timed_out(err) ? _H1_LINGER_TIME : _H1_LINGER_ERROR
    end
    c.lingered = drained
    c.linger_end = ended
    return nothing
end

# The 413 for a body past `max_body_bytes`, as the HTTP.jl-era `stream_handler` answered it
# (`_reject_oversized_body!`, `_send_rejection!`): the same log records, the same body and headers,
# and the same bounded swallow first when the client is already sending, then the close. HTTP.jl
# then half-closes and drains, since the body was left unread; here that is the lingering close
# (#1027). The caller has already given back
# the request's `max_concurrent_requests` slot (#894).
function _h1_reject_oversized!(c::H1Conn, head::HTTP1Head, opts::H1Options, drain::Bool)::Nothing
    limit = opts.max_body_bytes
    @warn("Refusing request bodies over max_body_bytes with 413 (detail at debug level)",
          limit = limit, maxlog = 1)
    @debug("Request body exceeds max_body_bytes; refused with 413",
           method = head.method, declared_content_length = head.content_length, limit = limit)
    _h1_send_rejection!(c, head, opts,
                        Response(413, copy(opts.rejection_headers),
                                      "Request body exceeds the configured limit of $(limit) bytes"),
                        drain)
    return nothing
end

# The 503 for a request that arrived with `max_concurrent_requests` already in flight (#298), as
# `_reject_over_capacity!` answers it: refused BEFORE the body is read, with `Retry-After: 1` and
# the rejection headers, the same log records (one first-sighting warning, the detail at debug),
# and the same `100-continue` rule for the swallow: a client still waiting for permission to send
# is not invited to.
function _h1_reject_over_capacity!(c::H1Conn, head::HTTP1Head, opts::H1Options)::Nothing
    limit = opts.max_concurrent_requests
    @warn("Refusing requests over max_concurrent_requests with 503 (detail at debug level)",
          limit = limit, maxlog = 1)
    @debug("Request refused: max_concurrent_requests already in flight; answered 503",
           method = head.method, limit = limit)
    # `vcat` builds a fresh vector, so the shared `rejection_headers` (#402) is never written through.
    resp = Response(503, vcat(Pair{String,String}["Retry-After" => "1"], opts.rejection_headers),
                         "Server is at its limit of $(limit) concurrent requests; retry shortly")
    _h1_send_rejection!(c, head, opts, resp, !head.expect_continue)
    return nothing
end

# The shared tail of the two refusals that answer before the middleware chain (`_send_rejection!`):
# the bounded swallow first when `drain` and the declared length is within its budget (#894), then
# the response with `Connection: close`, then the lingering close (#1027).
function _h1_send_rejection!(c::H1Conn, head::HTTP1Head, opts::H1Options, resp::Response,
                             drain::Bool)::Nothing
    if drain && _swallow_declared(head.content_length)
        _h1_swallow!(c, _MAX_SWALLOW_BYTES)
    end
    resp.close = true
    try
        _h1_write_deadline!(c, opts.timeouts)
        _h1_write_response!(c, resp, codeunits(resp.body::String), _H1Request(head))
    catch err
        err isa InterruptException && rethrow()
    end
    _h1_close_lingering!(c)
    return nothing
end

# `_swallow_request_body!` over the connection: at most `budget` bytes, within
# `_SWALLOW_TIMEOUT_NS`, and a peer that leaves while being swallowed is the expected case.
function _h1_swallow!(c::H1Conn, budget::Int)::Nothing
    c.variant === :coarse && _h1_coarse_set!(c, Int64(0))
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
