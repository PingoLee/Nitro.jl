# ── Transport: HTTP.jl / Reseau internals ───────────────────────────────────────
# Peer-IP resolution, the non-consuming response write path, and the stream handlers.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

# Every failure this file logs happens on a request's path, and a streamed body is often the
# application's own, so each is logged as `loggable(err)`, never the live exception (#648, the
# #613 rule).
using .Errors: loggable

# Size of one transfer chunk, used in both directions: the streaming response writer below, and
# the bounded request-body read in `_http_stream_request`. Peak memory for a streamed response is
# this buffer rather than the file, which is the whole point of that writer — and on HTTP/1.1 that
# holds only because a known-length body is streamed after an explicit `startwrite` instead of
# buffered whole until `closewrite` (`_write_fixed_body!`, #377/#529). 64 KiB is `io.Copy`'s
# default in Go's `net/http` — the tradition Nitro took its concurrency model from — and
# comfortably above a typical MTU or socket send buffer, so a chunk is not split into a
# pathological number of writes.
const _STREAM_CHUNK_BYTES = 64 * 1024

# The first read of a chunked request body, which declares no length (#535). Small, because every
# `readbytes!` allocates its whole request inside HTTP.jl whatever the chunk holds, and most
# chunked API bodies are a few hundred bytes; `_http_stream_request` doubles it, up to
# `_STREAM_CHUNK_BYTES`, while reads come back full.
const _CHUNKED_FIRST_READ = 1024

# ── HTTP.jl v2 compatibility shim ───────────────────────────────────────────────
# The HTTP private/undocumented *functions* Nitro's request layer reaches into are
# wrapped here, so an HTTP upgrade that renames one is a single-line fix instead of
# a grep hunt. Guarded by the "HTTP internals contract" canary in
# test/http_internals_contract_tests.jl.
#
# Deliberately NOT centralized here: the `HTTP.EmptyBody`/`HTTP.BytesBody` body
# *types* (dispatched on inline in bodyparsers.jl / core/transport.jl), which carry their
# own canary coverage. The peer address is no longer a reach at all: `_peer_ip` (below)
# reads it through HTTP's public `HTTP.peeraddr` (#410).
#
# Since #17 the request builder is no longer a one-line delegation to
# `HTTP._buffered_stream_request`; what is wrapped here is that function's *shape*, rebuilt
# over supported API so the body can be capped. See the docstring below.
"""
    _http_stream_request(stream, max_body_bytes) -> Union{HTTP.Request, _BodyRejected}

Buffer the request body into an `HTTP.Request`, refusing to exceed `max_body_bytes` (`0` means
unlimited). Returns a `_BodyRejected` when the ceiling was passed, which `stream_handler` turns
into a 413.

This replaces the `HTTP._buffered_stream_request` call Nitro made until #17. That function is
`startread` + `read(stream)`, and `read` on a server stream is an unbounded `append!` loop. The
fork's own 64 MiB cap (`_check_server_body_size!`) runs only on the `serve!` Request-handler
branch, and the fork's docs call stream handlers "application-managed large uploads" — so the cap
was never Nitro's, and an unauthenticated client could buffer a multi-gigabyte body into RAM
before a single middleware ran.

**The reimplementation reaches FEWER HTTP internals than the call it replaces.** `startread` is
exported, `readbytes!` is the Base IO interface, `get_request_context` and `Request` are public;
only `EmptyBody`/`BytesBody` stay private, and they were already canaried. Going through
`readbytes!` instead of hand-rolling a loop over the private `_stream_request_body_read!` is
load-bearing rather than stylistic: `readbytes!` calls `_maybe_write_continue!`, and skipping that
hangs every `Expect: 100-continue` client until its own timeout fires.
"""
# Returned instead of a `Request` when the body passed the ceiling. `drain` records whether the
# client is already sending — see `_reject_oversized_body!`, which needs it to decide between
# swallowing the remainder and leaving the socket alone.
struct _BodyRejected
    drain :: Bool
end

function _http_stream_request(stream::HTTP.Stream, max_body_bytes::Int64)::Union{HTTP.Request, _BodyRejected}
    # Pure accessor: `_server_startread` returns `stream.message`, the parsed head that `Stream`'s
    # constructor split off from the live body reader. It reads nothing and cannot block, which is
    # what makes the declared-length check below free.
    head = HTTP.startread(stream)
    declared = Int64(head.content_length)   # -1 chunked, 0 no body, >0 fixed length

    # Declared-length fast reject, BEFORE any read. The ordering is the whole value of this branch:
    # `_maybe_write_continue!` fires from the first `readbytes!`, so refusing here means an
    # `Expect: 100-continue` client never receives its `100 Continue` and therefore never sends the
    # body. It is the one path on which an oversized upload costs neither side the bytes.
    if max_body_bytes > 0 && declared > max_body_bytes
        # `drain = false` only when the client is still waiting for permission to send: swallowing
        # would call `_maybe_write_continue!` and thereby *invite* the very body we just refused.
        return _BodyRejected(!_expects_continue(head))
    end

    body_bytes = UInt8[]
    # `EmptyBody` already reports itself fully consumed, so skipping the read does NOT make HTTP's
    # `startwrite` force `Connection: close` — which is precisely what a bodyless GET, the most
    # common request there is, must avoid.
    if !(stream.request_body isa HTTP.EmptyBody)
        # Content-Length is a client *claim*, and a chunked body declares nothing at all
        # (`content_length == -1`; `ChunkedBody` bounds only the chunk-size line, never the total).
        # So the ceiling is enforced a second time while reading. The pre-check above is an
        # optimization — THIS loop is the guarantee.
        #
        # Each read lands straight in `body_bytes`, through a view of the bytes past the ones
        # already received (#535). HTTP's `_server_readbytes!` allocates `nb` bytes of its own on
        # EVERY call and copies them into `dest`, and no public read avoids that, so `nb` is the
        # one lever there is: a fixed-length read asks for exactly what the body has left, and a
        # chunked one starts at `_CHUNKED_FIRST_READ` and doubles only while reads come back full.
        # A chunked read returns at most the rest of the current chunk, so asking for a full
        # `_STREAM_CHUNK_BYTES` from the start cost a 64 KiB allocation per chunk, plus one for the
        # terminal read that returns 0 — three 64 KiB buffers with the `scratch`, ~193 KiB in all,
        # for a 200-byte body. The growth is CLAMPED, and the clamp is the whole point: `declared`
        # is an unverified client claim, so sizing the buffer from it would let one header line
        # commit the heap — `Content-Length:` at the ceiling reserves the ceiling before a single
        # body byte arrives, and with `max_body_bytes = nothing` the claim is unbounded, so
        # `Content-Length: 1099511627776` would buy a 1 TiB reservation for a few hundred bytes on
        # the wire. That is a cheaper version of the exact attack this function exists to stop.
        # test/max_body_bytes_tests.jl pins it with a 256 MiB claim and 300 bytes sent.
        # `body_bytes` is never longer than about twice (the bytes RECEIVED plus one read), nor than
        # the declared length or one byte past the ceiling (the `remaining + 1` read below).
        want = declared > 0 ? min(declared, Int64(_STREAM_CHUNK_BYTES)) : Int64(_CHUNKED_FIRST_READ)
        received = Int64(0)
        short = false
        while true
            # `remaining + 1` -- one past the ceiling, so the loop can SEE an over-limit body
            # rather than stopping exactly at the limit and mistaking a truncation for a fit, and
            # peak buffering stays at `max_body_bytes + 1` rather than a read beyond it. It is
            # spelled this way rather than as `min(want, remaining + 1)` because `remaining + 1`
            # overflows to `typemin` when the limit is `typemax(Int64)`, which `min` would then
            # happily pick -- handing `readbytes!` a negative `nb` and 500-ing every request with a
            # body. Adding only on the branch where `remaining < want <= 65536` makes that
            # unrepresentable.
            remaining = max_body_bytes - received
            nb = (max_body_bytes > 0 && remaining < want) ? remaining + one(Int64) : want
            # A short read means the chunk ran out, so the next one may bring nothing but the
            # terminal 0. It reads into the room the last one left rather than growing the body
            # for it — for a one-chunk body, that is the difference between one buffer and two.
            room = length(body_bytes) - received
            short && room > 0 && (nb = min(nb, room))
            if room < nb
                # The LENGTH doubles, and the bytes past `received` are the room later reads fill:
                # a large body is copied about once in all, rather than about twice under
                # `resize!`'s own growth. Capped at the declared length and the ceiling, so the
                # doubling never reserves what the client has only claimed.
                grown = 2 * length(body_bytes)
                declared > 0 && (grown = min(grown, declared))
                max_body_bytes > 0 && (grown = min(grown, max_body_bytes))
                resize!(body_bytes, max(received + nb, grown))
            end
            n = readbytes!(stream, @view(body_bytes[received+1:received+nb]), nb)
            received += n
            n == 0 && break
            max_body_bytes > 0 && received > max_body_bytes && return _BodyRejected(true)
            # A fixed-length body is complete here, so break rather than spend a second
            # `readbytes!` purely to observe the terminal 0. `FixedLengthBody.remaining` has
            # already reached 0, so `read_closed` is set and keep-alive survives.
            declared >= 0 && received >= declared && break
            if declared > 0
                want = min(declared - received, Int64(_STREAM_CHUNK_BYTES))
            elseif n == want
                # Full at the size asked for, not merely at the room a short read left.
                want = min(2 * want, Int64(_STREAM_CHUNK_BYTES))
            end
            short = n < nb
        end
        resize!(body_bytes, received)
    end

    # The headers are COPIED and must stay so: `head` is what HTTP.jl itself checks after the
    # pipeline has run, and the WebSocket handshake's Origin check reads it. With the vector
    # shared, a middleware that rewrote `req`'s `Origin` in place would rewrite the head too and
    # widen what the handshake admits — the property test/websocket_tests.jl's `/ws/rewritten`
    # route pins (#374). The trailers are ADOPTED (#533): nothing in HTTP's server reads the
    # head's, and on this path they are always empty (HTTP keeps a chunked request's trailers on
    # its `ChunkedBody`, not on the head), so the default copy bought two allocations per request
    # and no isolation. `_transport_request` stores both as given, which is why the headers are
    # copied by hand here.
    return _transport_request(
        head.method,
        head.target,
        copy(head.headers),
        head.trailers,
        body_bytes,
        head.host,
        head.proto_major,
        head.proto_minor,
        head.close,
        HTTP.get_request_context(head),
    )
end

"""
    _transport_request(method, target, headers, trailers, body_bytes, host,
                       proto_major, proto_minor, close, context) -> Union{EmptyRequest, BytesRequest}

The one place a request's type is decided: an empty body is an `HTTP.EmptyBody`, any other a
`HTTP.BytesBody` over `body_bytes`, so a request is a `Types.EmptyRequest` or a
`Types.BytesRequest` and nothing else. The transport (`_http_stream_request`) builds every served
request through it, and so does `Nitro.precompile_request` (#921), which is how a workload's
request has the served type by construction rather than by convention.

Every argument is stored as given — `headers`, `trailers` and `body_bytes` are adopted, not
copied — so each caller passes vectors that nothing else will mutate.
"""
function _transport_request(
    method::String,
    target::String,
    headers::HTTP.Headers,
    trailers::HTTP.Headers,
    body_bytes::Vector{UInt8},
    host::Union{Nothing, String},
    proto_major::UInt8,
    proto_minor::UInt8,
    close::Bool,
    context::HTTP.RequestContext,
)::Union{Types.EmptyRequest, Types.BytesRequest}
    body = isempty(body_bytes) ? HTTP.EmptyBody() : HTTP.BytesBody(body_bytes)
    # Built through HTTP's typed positional `_request_nocopy`, not `Request(method, target; …)`
    # (#856). The keyword call's `NamedTuple` holds two `Union`s, the body and `host`, so its type
    # is abstract and the call was static only while the compiler split or inlined it: Julia 1.13
    # did, 1.14 does not, and a trimmed server then fails every request. HTTP's own server
    # rebuilds a request through `_request_nocopy` for the same reason (`http_server.jl`). It sets
    # the same fields as the keyword form with `copyheaders = false`; what it skips is the keyword
    # form's checks of the method, target, length and version, all of which a head HTTP parsed
    # has passed, and which `precompile_request`'s callers are the authors of.
    # `test/http_internals_contract_tests.jl` pins the name and its field-for-field equivalence on a
    # served request.
    return HTTP._request_nocopy(
        method,
        target,
        headers,
        trailers,
        body,
        host,
        Int64(length(body_bytes)),
        proto_major,
        proto_minor,
        close,
        context,
    )
end

# HTTP.jl's own WebSocket Origin policy — the browser same-origin rule over (scheme, host, port) —
# with the server's scheme supplied by the caller instead of read off the transport (#374). Private
# upstream (not in `HTTP.WebSockets`' `public` list), and wrapped rather than reimplemented so Nitro
# inherits HTTP's Host/Origin/IPv6 parsing instead of keeping a second copy of a security check.
_http_origin_allowed_default(req::HTTP.Request, server_secure::Bool)::Bool =
    HTTP.WebSockets._origin_allowed_default(req, server_secure)

# True once a handler has begun writing the response on the raw stream (e.g. a STREAM
# route that called `startwrite`, or a WebSocket upgrade). Used to decide whether the
# framework still needs to emit a serialized `Response`.
_response_started(stream::HTTP.Stream)::Bool = (@atomic :acquire stream.response_started)

# ── Has the client gone? (#466) ──────────────────────────────────────────────────────────────────
#
# HTTP.jl (2.9 through 2.13) cannot tell a server: on HTTP/1.1 nothing reads the socket while the
# handler runs, and every `isopen` it offers reports only this side's own closes. So
# `cancel_reason(req)` asks the kernel, on the caller's own task, only when a handler asks:
#
#   recv(fd, 1 byte, MSG_PEEK) on the already non-blocking socket
#     0                          → the peer sent FIN                  → gone
#     ECONNRESET and friends     → the peer reset it                  → gone
#     EAGAIN                     → nothing to read, still connected   → here
#     > 0                        → a pipelined next request's bytes   → here (cannot see past them)
#
# Why it is safe beside the connection task:
#   - The whole request body is read before the middleware runs (`_http_stream_request`), so the
#     only bytes a peek can meet belong to a next request, and `MSG_PEEK` consumes none of them.
#   - It takes no read lock. Reseau's own `eof` peek blocks while holding the fd read lock, which
#     would stall the connection task's next read past the end of the handler.
#   - `_with_fd_ref` holds a lifetime reference on the descriptor, so a concurrent close cannot
#     recycle the fd number under the `recv`. Once the connection is closed the reference is
#     refused with `NetClosingError`, which means gone as well.
#
# Nothing here runs on the interactive connection task, and nothing runs at all for a handler
# that never asks: the scarcest thread in the process is untouched (concurrency §2).
#
# Reseau internals, pinned by `Reseau = "~1.7"` and canaried in
# test/http_internals_contract_tests.jl: `IOPoll._with_fd_ref`, `IOPoll.NetClosingError`,
# `SocketOps.recv_from!`, `SocketOps.last_error`, `SocketOps.MSG_PEEK`, `TCP.Conn.fd.pfd`, and
# HTTP.jl's `Stream.tracked.conn`.
#
# A TLS connection is not probed (`false`): a peek there would meet TLS records, not the
# request's bytes. Nor is an HTTP/2 stream: the connection is shared, so its socket says nothing
# about one stream. Nitro serves plaintext HTTP/1.1 (h2c refused, #375); both are belt and braces.
function _peer_gone(stream::HTTP.Stream)::Bool
    # The response is done, and the connection may already carry the next request: its bytes,
    # or its client's FIN, are not this request's to report.
    (@atomic :acquire stream.write_closed) && return false
    stream.h2_conn === nothing || return false
    tracked = stream.tracked
    tracked === nothing && return false
    conn = tracked.conn
    conn isa Reseau.TCP.Conn || return false
    return _peer_gone(conn)
end

# Nitro's own HTTP/1.1 loop (#1021 step 3): the request's socket, until its response is written.
# After that the connection may already carry the next request, as under `serve` above.
_peer_gone(peer::_H1Peer)::Bool = !(@atomic :acquire peer.ended) && _peer_gone(peer.tcp)

function _peer_gone(conn::Reseau.TCP.Conn)::Bool
    pfd = conn.fd.pfd
    try
        return Reseau.IOPoll._with_fd_ref(_peek_says_gone, pfd)
    catch err
        err isa Reseau.IOPoll.NetClosingError && return true
        rethrow()
    end
end

# The errno values that mean the peer is gone rather than "try later". `last_error` maps WinSock's
# codes onto these, so one set serves every platform.
const _PEER_GONE_ERRNOS = (Int32(Base.Libc.ECONNRESET), Int32(Base.Libc.ECONNABORTED),
                           Int32(Base.Libc.ENOTCONN), Int32(Base.Libc.EPIPE),
                           Int32(Base.Libc.ETIMEDOUT), Int32(Base.Libc.ENETRESET),
                           Int32(Base.Libc.EHOSTUNREACH), Int32(Base.Libc.ENETUNREACH))

function _peek_says_gone(sysfd)::Bool
    byte = Ref{UInt8}(0x00)
    n = GC.@preserve byte Reseau.SocketOps.recv_from!(
        sysfd, Base.unsafe_convert(Ptr{UInt8}, byte), Csize_t(1), Reseau.SocketOps.MSG_PEEK)
    n == 0 && return true
    n > 0 && return false
    return Reseau.SocketOps.last_error() in _PEER_GONE_ERRNOS
end

# The peer address as a Julia value, in ONE canonical spelling per host. Two byte forms of
# the same IPv4 host reach here: four bytes from an AF_INET socket, and sixteen bytes in the
# `::ffff:0:0/96` block when a dual-stack AF_INET6 listener reports an IPv4 client. Without
# demoting the second, one host occupies two `getip`/`getpeerip` values — two access-log
# spellings, and a split in any application that keys off `getip` (#66). Nitro's own rate
# limiter was already immune: `_bucket_key` folds the mapped form itself via `_norm`. This
# closes the gap for everyone else.
#
# Demoting HERE, where the OS's bytes first become a Julia value, is what keeps the choice a
# *representation* decision at the transport boundary rather than a rewrite of an
# observation. `ExtractIP()` keeps its property of never touching the peer, and
# `getip == getpeerip` keeps holding when no forwarding header was read — the two things
# option (b) in #66 would have cost. It is the same rule as `_canonical`/`_norm` in
# src/middleware/extract_ip.jl, applied one layer earlier and to raw bytes rather than a
# parsed address; that copy still owns the header-derived half, and the two are deliberately
# not shared (Core must not depend upward on a middleware module for a one-line predicate).
# `test/http_internals_contract_tests.jl` asserts the two agree, which is what makes keeping
# them separate safe.
#
# The deprecated IPv4-COMPATIBLE form (`::a.b.c.d`, no `ffff`) is deliberately NOT demoted,
# matching `_norm`: it is not a reliable indicator of an IPv4 peer.
function _ipaddr_from_bytes(bytes)::Union{IPv4, IPv6}
    length(bytes) == 4 && return IPv4(bytes[1], bytes[2], bytes[3], bytes[4])
    acc = UInt128(0)
    for b in bytes
        acc = (acc << 8) | UInt128(b)
    end
    return (acc >> 32) == 0x0000_0000_0000_ffff ? IPv4(UInt32(acc & 0xffff_ffff)) : IPv6(acc)
end

# The peer address bytes from what `HTTP.peeraddr` returns. That is declared as the abstract
# `Reseau.TCP.SocketAddr`, so `getfield(addr, :ip)` infers `Any`; the two `isa` arms narrow it to
# the concrete octet tuples of `SocketAddrV4`/`SocketAddrV6` without naming a Reseau type (a
# transitive dep that must not leak into `src/`), which keeps `_ipaddr_from_bytes` statically
# dispatched (nitro-core §7). Any other shape is a structural break, and raises.
function _socketaddr_ip(addr)::Union{IPv4, IPv6}
    ip = getfield(addr, :ip)
    ip isa NTuple{4, UInt8}  && return _ipaddr_from_bytes(ip)
    ip isa NTuple{16, UInt8} && return _ipaddr_from_bytes(ip)
    error("Nitro: unrecognized peer address $(typeof(addr)) — expected a 4- or 16-octet `ip`")
end

# The socket peer of a served request, read through `HTTP.peeraddr` — HTTP's public API for
# exactly this since 2.7.1, covering plain TCP and TLS over HTTP/1 and HTTP/2 (#410). Until
# then this walked the private `stream.tracked.conn.{fd,tcp.fd}.raddr` chain, which is why that
# chain was canaried and one reason HTTP is pinned with `~`.
#
# Two ways to come back without an address, and neither is allowed to fail the request:
#   * `peeraddr` returns `nothing` — the stream has no live connection. Its docstring names a
#     stream built from a buffered request; for a connection HTTP's server actually accepted it
#     does not happen, because Reseau's `TCP.accept` either records the remote address or throws
#     and drops the connection. Unexpected, so it warns.
#   * `peeraddr` throws — HTTP no longer gives a server stream an address this function
#     understands. A structural break, logged as an error with the exception.
# Both use `maxlog=1` so a persistent failure can't flood the log one line per request.
#
# Both FAIL CLOSED to the unspecified address `0.0.0.0` (#404). The fallback used to be loopback
# — the single most trusted value there is: `trusted_proxies = [ip"127.0.0.1"]` is the
# configuration every `ExtractIP` example recommends, so an unreadable peer had `X-Forwarded-For`
# trusted from every client, and an app allow-listing localhost let everyone in. No connection
# has `0.0.0.0` as its peer, and `ExtractIP`'s `_is_trusted` refuses an unspecified address
# whatever `trusted_proxies` says, so the fallback can never be anybody's proxy. What stays
# degraded is the part no fallback can fix: every affected request shares one rate-limit bucket
# and one audit-log address.
#
# `lookup` is the seam the tests drive both branches through without a live socket.
const _UNKNOWN_PEER = IPv4(0)

_peer_ip(stream::HTTP.Stream)::Union{IPv4, IPv6} = _peer_ip(HTTP.peeraddr, stream)

function _peer_ip(lookup::F, stream)::Union{IPv4, IPv6} where {F}
    try
        addr = lookup(stream)
        if addr === nothing
            @warn "Nitro: peer address unavailable on this connection; recording it as " *
                  "0.0.0.0. No forwarded header is trusted for affected requests, and they " *
                  "share one rate-limit bucket and one audit-log address." maxlog=1
            return _UNKNOWN_PEER
        end
        return _socketaddr_ip(addr)
    catch err
        err isa InterruptException && rethrow()
        @error "Nitro: could not read the peer IP through `HTTP.peeraddr` — the HTTP.jl " *
               "server-stream API `_peer_ip` relies on may have changed. Recording the peer " *
               "as 0.0.0.0: no forwarded header is trusted, but EVERY request now shares one " *
               "rate-limit bucket and one audit-log address. Pin HTTP.jl and verify " *
               "`_peer_ip`." exception=(loggable(err), catch_backtrace()) maxlog=1
        return _UNKNOWN_PEER
    end
end

# Custom stream adapter (replaces `HTTP.streamhandler`, which unconditionally writes the
# handler's returned `Response`). Nitro's STREAM/WebSocket handlers take over the raw
# stream and write the response themselves, so we only emit the serialized `Response` when
# the handler hasn't already started one. The HTTP.jl v2 server loop closes the read/write
# sides after this returns, and turns a thrown exception into a 500 only while no response head
# is on the wire; once one is (an SSE stream, a streamed file — #377), it closes the
# connection instead.
# Write a response body to the stream WITHOUT consuming it. HTTP.jl v2's
# `_write_response_body_to_stream!` advances the `BytesBody` read cursor, which corrupts
# any Response object that is reused across requests — a common pattern in handler code
# (e.g. module-level `const` error responses). Reading `BytesBody.data` directly is
# cursor-independent, so a shared response can be written any number of times.
#
# Upstream has moved on this, in both directions, which is exactly why Nitro does not depend
# on it. The consume-and-close-on-write of a String→`BytesBody` body was declared *intentional*
# in HTTP.jl #1272 — and then reversed by HTTP.jl #1364 (2.7.0), which stores String bodies
# as-is, "exactly like `Vector{UInt8}` bodies"; `Vector{UInt8}` was already non-destructive
# (HTTP.jl #1254). Nitro depends on neither state of that question — it writes the bytes here,
# so the reuse guarantee is ours and does not move when upstream's does.
#
# 2.7.0 also added `_check_response_body_unsent`, which runs in `write_response!` before the
# head is written and answers 500 for a `BytesBody`/`CallbackBody` that is already sent or
# closed. Reading `.data` never advances `next_index` nor sets `closed`, so a shared response
# is never seen as spent — pinned behaviorally in test/http_internals_contract_tests.jl.
#
# Since HTTP 2.8.0 that is documented behavior, not a loophole: the `BytesBody` docstring calls
# `data` "the public `data` field" and says a read-only consumer "may borrow `data` … without
# advancing the cursor". (Before 2.8 all we had was #1364's note that reading `.data` "isn't
# explicitly restricted".) `BytesBody` itself is still not declared `public`
# (`Base.ispublic(HTTP, :BytesBody) == false`), so the field stays canaried in
# test/http_internals_contract_tests.jl; the reuse-safety it buys is covered behaviorally in
# test/middleware/authmiddleware_tests.jl. Do not route response bodies back through HTTP's
# consuming writer.
_write_response_body!(stream::HTTP.Stream, ::HTTP.EmptyBody) = nothing
_write_response_body!(stream::HTTP.Stream, ::Nothing) = nothing
function _write_response_body!(stream::HTTP.Stream, body::HTTP.BytesBody)
    isempty(body.data) || write(stream, body.data)
    return nothing
end
function _write_response_body!(stream::HTTP.Stream, body::Union{AbstractVector{UInt8}, AbstractString})
    isempty(body) || write(stream, body)
    return nothing
end


# Write a STREAMING body — the one case where consuming IS the contract (#41).
#
# Everything above exists so a `Response` can be written repeatedly: `staticfiles` and every
# module-level `const` error response hand the same object to the writer again and again, and
# writing the stored bytes — `BytesBody.data`, or a `String`/`Vector{UInt8}` body as-is — leaves
# any cursor alone so they can. This method is the deliberate
# opposite. An `HTTP.AbstractBody` that is not a `BytesBody` — a streamed file (`Res.SeekableFileBody`,
# which replaced `servecontent`'s `_SeekableResponseBody` in #1021 step 4), or a `CallbackBody` — is
# a *cursor over a source*, not a buffer.
# Reading it is the only way to send it, and a second send would produce a truncated body.
#
# That is not a violation of nitro-core §4; it is why §4 is phrased about SHARED responses. A
# streamed body cannot be shared, so the rule it protects does not apply — and the rule it *does*
# obey is HTTP 2.7's `_check_response_body_unsent`, which refuses to resend a spent body with a
# 500 rather than silently truncating. Never cache a response built this way.
#
# `body_read!` / `body_closed` / `body_close!` are HTTP.jl **public** API (declared through
# `Expr(:public, …)`) — firmer footing than the `BytesBody.data` field above, which is documented
# but lives on a type HTTP does not declare `public` — so this method depends on a supported
# interface rather than on a layout canary.
#
# ── The loop terminates on the SHORT READ, never on `body_closed` (#160) ──
#
# This used to read `while !HTTP.body_closed(body)`, and that pre-check silently dropped the whole
# body whenever a producer finished before the drain began. "Closed" and "drained" are different
# states: for `HTTP.SSEStream` — whose buffer is a `Base.BufferStream` — `close` flips `isopen`
# immediately while the written bytes are still queued, so the pre-check saw a closed body with
# 22 bytes pending and never entered the loop. Nothing errored; the client just received an empty
# event stream. `Res.sse`'s producer closes the stream to *end the response*, so for SSE that is
# not an edge case, it is the common path whenever the producer outruns the socket.
#
# Three independent sources say the short read is the terminator, which is what makes this a fix
# rather than a preference:
#
#   1. `body_read!`'s own docstring — "Returns `0` on EOF".
#   2. Every concrete implementation returns 0 once exhausted: `SeekableFileBody` (and HTTP.jl's
#      `_SeekableResponseBody` it was ported from) and `CallbackBody` both open with
#      `body_closed(body) && return 0`, and `SSEStream` with
#      `eof(buf) && return 0` — which blocks until a byte arrives or the stream closes AND drains.
#   3. HTTP.jl's own `_write_response_body_to_stream!` is this exact loop, with no pre-check.
#
# The bug was latent rather than visible because `SSEStream` is the only body Nitro serves that can
# hold bytes *after* reporting itself closed — its buffer is a `Base.BufferStream`, where `isopen`
# flips on `close` while `eof` stays false until the queue drains. The others never reach the
# pre-check in that state: `SeekableFileBody` and `CallbackBody` open `body_read!` with
# `body_closed(body) && return 0`, so the two conditions agree, and `FixedLengthBody`/`EOFBody`
# report 0 on exhaustion without ever setting `closed` at all — for which the short read is strictly
# the more correct terminator. (`BytesBody`/`EmptyBody` are excluded by dispatch.)
#
# Do NOT reintroduce the pre-check, and do not add HTTP's companion `body_closed` →
# `ArgumentError("body is closed")` guard either: a closed-with-pending `SSEStream` is legitimate,
# and that throw would reject exactly the case this comment exists to protect. Regression: the
# fast-producer testset in test/sse_tests.jl, which writes and closes before `serve` ever drains.
#
# ── A body with a declared length is streamed, not buffered whole (#377, #529) ──
#
# A response with a `Content-Length` is framed FIXED, and on HTTP/1.1 HTTP.jl holds every `write` to
# such a response in `stream.request_buffer` and puts the head and the body on the wire only at
# `closewrite` — unless the handler called `startwrite` explicitly. So this loop used to read a
# streamed `Res.file` — `servecontent` always gives it a length — into memory in full before a byte
# was sent: peak memory was file size × concurrent downloads, exactly what #41 set out to remove, and
# `write_timeout` bounded the whole transfer because it was one socket write. #377 fixed that by
# writing the head and each chunk through three HTTP.jl internals. HTTP.jl 2.9 made it public
# (JuliaWeb/HTTP.jl#1389, closing JuliaWeb/HTTP.jl#1384): after an explicit `startwrite`, a FIXED
# body that grows past 4 KiB is sent as it is written, and the first 4 KiB go out with the head in
# one write. Nitro's first chunk is `_STREAM_CHUNK_BYTES` (64 KiB), so a file still starts at once.
# `_write_fixed_body!` is that public path plus length accounting HTTP does not do the way Nitro
# needs; test/streaming_write_tests.jl is the check that sees WHEN bytes reach the wire.
#
# The first chunk is read BEFORE anything is started, as Go's `io.Copy` reads before its first
# write. That keeps the head's timing exactly where the first `write` always put it — for every
# framing, not only the one this fixes — and it keeps a body that fails on its very first read
# (a file that cannot be read, a producer that throws at once) answerable with a clean 500, since
# nothing is on the wire yet.
function _write_response_body!(stream::HTTP.Stream, body::HTTP.AbstractBody)
    buffer = Vector{UInt8}(undef, _STREAM_CHUNK_BYTES)
    try
        n = HTTP.body_read!(body, buffer)::Int
        # Only a response that declares a length can be framed FIXED. The explicit `startwrite` is
        # what makes HTTP stream it rather than hold it whole until `closewrite` (#529); for FIXED
        # framing it parses `content_length` from the header and sends nothing yet.
        if _declares_length(stream.response)
            HTTP.startwrite(stream)
            if _holds_fixed_head(stream)
                _write_fixed_body!(stream, body, buffer, n)
                return nothing
            end
        end
        while n > 0
            # A view, not a copy: `body_read!` fills a prefix of the buffer and reports how much.
            write(stream, @view(buffer[1:n]))
            n = HTTP.body_read!(body, buffer)::Int
        end
    finally
        # `finally`, not a trailing call: `write` throwing on a client disconnect is the EXPECTED
        # event on a large download, not an exceptional one, and without this the file handle
        # would leak on exactly the requests most likely to be interrupted. HTTP.jl does not
        # rescue it for us — `_write_all_response!` closes bodies only on its own request-handler
        # path, and Nitro serves through `HTTP.listen!` with its own `stream_handler`.
        #
        # Releases the underlying handle when the body owns it. Idempotent, and a no-op for a body
        # that already closed itself on the final short read.
        HTTP.body_close!(body)
    end
    return nothing
end

_declares_length(resp::HTTP.Response)::Bool =
    resp.content_length >= 0 || HTTP.hasheader(resp, "Content-Length")

# Whether `startwrite` chose FIXED framing and is holding the head: the case `_write_fixed_body!`
# is for. On HTTP/1.1 every other framing puts the head on the wire at `startwrite`, so it is the
# head's state, not the `Content-Length` header, that says which one HTTP chose. A header is not
# enough: with `Transfer-Encoding: chunked` as well HTTP frames the body CHUNKED, and holding that
# body to a length would refuse a valid response. A bodyless response (HEAD, 1xx, 204, 304:
# `ignore_writes`, whose writes HTTP discards) never gets here from `stream_handler`, which skips
# the drain for it (#671); it is excluded anyway, since there is no length to hold it to. FIXED
# framing always leaves `content_length` parsed, so requiring it costs nothing here and keeps a
# stream whose head is held for another reason (a buffered HTTP/2 stream — Nitro's listeners have
# none, #375) on the plain loop rather than held to a length of -1.
_holds_fixed_head(stream::HTTP.Stream)::Bool =
    !stream.ignore_writes && stream.response.content_length >= 0 &&
    !(@atomic :acquire stream.head_committed)

# Whether the response on `stream` may carry a body: `false` exactly where HTTP's `startwrite` sets
# `ignore_writes`, so a body written to it is discarded — a `HEAD`, or a status RFC 9110 gives no
# content (1xx §15.2, 204 §15.3.5, 304 §15.4.5). `stream_handler` skips the drain on `false`
# (#160, #671); it asks BEFORE `startwrite`, which is why this restates HTTP's rule instead of
# reading the flag. test/http_internals_contract_tests.jl pins the status half to HTTP's.
_status_allows_body(status::Integer)::Bool = !(100 <= status < 200 || status == 204 || status == 304)
_allows_body(stream::HTTP.Stream)::Bool =
    stream.message.method != "HEAD" && _status_allows_body(stream.response.status)

"""
    _write_fixed_body!(stream, body, buffer, n)

Write a body with a declared length as it is read (#377), through HTTP.jl's public streaming
`write` after the `startwrite` the caller made (#529). `buffer[1:n]` is the first chunk, already
read. HTTP holds the first 4 KiB so a small body goes out with its head in one write, and sends
everything past that as it is written; `stream_handler`'s `closewrite` flushes what is held.

HTTP enforces the declared length too, but Nitro checks it first, for the log. A client only ever
sees a status or a cut connection, so the server side is the one place a failure can be noticed —
and HTTP's own line for it would carry the live exception, so Nitro writes it
and marks the error reported (`_mark_reported!`). (There used to be a second reason, the status:
through 2.9 HTTP answered its own length `ProtocolError` with **400**, blaming the client for the
server's `Content-Length`. Since 2.10 that error is a 500 (JuliaWeb/HTTP.jl#1404), and HTTP, like
Nitro, refuses an overrun before writing it and a short body before sending its held head.)

Each chunk is checked BEFORE it is written: an overrun would desynchronise the next response on a
keep-alive connection. A short body is refused at EOF, before `closewrite` could send the head of a
body that never arrived. A mismatch already certain from the first read — a first chunk past the
length, or an empty body that declared one — is refused before anything is written.

**A failure after the head cannot become an error response.** Once the head is on the wire, a
producer that throws, a length mismatch or a dropped client ends the response by closing the
connection, which is how the client learns the body is truncated — Go's `net/http` does the same.
`response.close` is set so the connection is never reused, and HTTP's loop, seeing the head
committed, closes it without a second status line. Before the head is committed — which, with the
4 KiB coalescing, includes any failure inside a body's first 4 KiB — HTTP's loop answers 500 and
discards what it held (JuliaWeb/HTTP.jl#1303).

A producer error or a length mismatch — a server-side defect — is logged as a warning; a failed
socket write — almost always the client going away, the expected end of an abandoned download — at
debug level. Neither logs body bytes or the request target.

Peak memory is one `buffer` (`_STREAM_CHUNK_BYTES`) per response, whatever the file size.
"""
function _write_fixed_body!(stream::HTTP.Stream, body::HTTP.AbstractBody,
                            buffer::Vector{UInt8}, n::Int)
    declared = Int64(stream.response.content_length)
    written = Int64(0)
    writing = false
    try
        (n > declared || (n == 0 && declared > 0)) &&
            error("streamed response body does not match its Content-Length")
        while n > 0
            written + n > declared && error("streamed response body exceeded its Content-Length")
            # HTTP copies anything that is not a `Vector`, so a full chunk is passed as the buffer
            # itself; only a short final chunk goes through a view and is copied. HTTP has copied
            # or sent it by the time `write` returns, so the buffer is free to refill.
            writing = true
            write(stream, n == length(buffer) ? buffer : @view(buffer[1:n]))
            writing = false
            written += n
            n = HTTP.body_read!(body, buffer)::Int
        end
        written == declared || error("streamed response body ended short of its Content-Length")
    catch err
        stream.response.close = true
        _streamed_body_failed(err, writing, written, declared, (@atomic :acquire stream.head_committed))
        writing || _mark_reported!(stream, err)
        rethrow()
    end
    return nothing
end

# The record of a streamed body with a declared length that failed, for both servers: `serve`'s
# `_write_fixed_body!` and Nitro's own loop (`_h1_stream_fixed!`, h1write.jl, #1021 step 4), so the
# two write the same record by construction. A failed socket write (almost always the client going
# away) at debug level; a producer error or a length mismatch, a server-side defect, as a warning.
# Neither carries body bytes, the request target or the live exception (#613, #648). Called from
# inside the `catch`, so `catch_backtrace()` is the failure's.
@noinline function _streamed_body_failed(@nospecialize(err), writing::Bool, written::Int64, declared::Int64,
                                         head_sent::Bool)::Nothing
    if writing
        @debug "Streamed response cut off: writing the response failed" exception=loggable(err)
    else
        @warn("Streamed response body failed; connection closed",
              exception = (loggable(err), catch_backtrace()), written, declared, head_sent)
    end
    return nothing
end

# Release a STREAMING response body, whether or not it was ever written.
#
# `_write_response_body!` closes what it drains, but it only runs when a body is actually written.
# Three paths produce a streaming body and never drain it: a handler that already called
# `startwrite` (`_response_started`), a bodyless response — a `HEAD`, or a 1xx/204/304 status, which
# `stream_handler` skips outright (#160, #671) — and any middleware that replaces or discards the
# response after it was built. Each of those leaks an open file descriptor, and `HEAD` is one of the
# *cheap* requests a warm client makes constantly.
#
# For a bodyless response this net is the owner, not the backstop. Until #671 only `HEAD` skipped the
# drain: a `304` still ran it, HTTP discarded every write at the socket (`ignore_writes`), and the
# cursor was consumed to completion and released by `_write_response_body!`'s own `finally`. That
# was harmless for a file and a pin for an open-ended `SSEStream`, so a bodyless status now skips
# the drain as `HEAD` does, and its streaming body is released here.
#
# **This is where every comparable framework puts it: on the response lifecycle, not on the write.**
# Go's `serveFile` uses `defer f.Close()` in the handler, so it runs on every return path; Express's
# `send` registers `onFinished(res, cleanup)` plus an `error` handler, so the stream is destroyed on
# completion *or* client abort; Django's `FileResponse` relies on the WSGI server calling
# `response.close()`. Nitro's equivalent hook is this handler's `finally`.
#
# `BytesBody` and `EmptyBody` are excluded by dispatch, and that exclusion is load-bearing: they are
# buffers rather than cursors, and `body_close!` on one sets `closed`, which makes HTTP 2.7's
# `_check_response_body_unsent` answer **500** the next time a SHARED response is sent. Closing them
# here would break exactly the reuse pattern nitro-core §4 exists to protect.
_release_response_body!(::HTTP.BytesBody) = nothing
_release_response_body!(::HTTP.EmptyBody) = nothing
_release_response_body!(body::HTTP.AbstractBody) = (HTTP.body_close!(body); nothing)
_release_response_body!(_) = nothing

# How much of a refused body to read and discard before closing, so the client can actually
# receive its 413.
#
# Closing a socket that still holds unread received data sends a **RST**, and an RST discards
# whatever is sitting in the send buffer — including the 413 we just wrote. The client then sees a
# connection reset instead of a status code, which is strictly worse than no limit at all: it
# cannot tell "too large" from "server crashed". Reading the remainder first lets the close be an
# orderly FIN.
#
# This is Tomcat's `maxSwallowSize`, and 2 MiB is its default. nginx spells the same idea
# `lingering_close`; Go's `net/http` drains on close for the same reason. The budget is what keeps
# it a courtesy rather than a second denial-of-service vector — past it, a client sending gigabytes
# has already declared its intent, and eating an RST is the correct outcome for it.
#
# What it covers, measured (#780, Linux loopback): since HTTP.jl 2.12 HTTP drains an unread body
# itself AFTER the response, up to 1 MiB for 500 ms (JuliaWeb/HTTP.jl#1494), so this swallow, which
# reads BEFORE the response, earns its place only for a client that writes its whole body before
# reading, with a body between the two budgets: past HTTP's 1 MiB at full speed, or sent over longer
# than its 500 ms, but within this 2 MiB and 5 s. Without it those cells ended in a reset; with it,
# a clean 413. What it skips: an `Expect: 100-continue` client, which has sent nothing (reading
# would invite the body), and a declared length past `_SWALLOW_SKIP_ABOVE_BYTES`, whose close is
# usually a reset however much this reads (#894). A chunked body declares no length and keeps the
# swallow.
const _MAX_SWALLOW_BYTES = 2 * 1024 * 1024

# ...and the declared length past which reading it buys too little to hold the refusal open
# (#894). Nitro reads at most `_MAX_SWALLOW_BYTES` before answering; HTTP.jl then drains at most
# 1 MiB more after it (a literal in its `_drain_before_close!`, JuliaWeb/HTTP.jl#1494;
# test/http_internals_contract_tests.jl watches that literal). A client that writes a body
# declaring more than the two together before it reads has bytes unread at the close, so the close
# is usually a reset whatever the swallow did. #780 measured 4 MiB on Linux loopback, where `main`
# read for up to 4.2 s per refusal when the body was sent over 8 s. At full speed, the raw
# write-then-read client's write still failed on a reset in 7 of 10 runs across the 413 and the
# 503, and with `HTTP.request` the machine's reset counter moved in 4 of 10, against 10 of 10 for
# both with no swallow. Presumably the kernel's receive buffer absorbed the rest in the runs that
# closed cleanly. Those clean closes are what skipping gives up, in exchange for answering at once
# and not holding the refusal open; a client that gets a reset
# can still read its status on Linux, though not reliably on Windows. 4 MiB is the only size
# measured above this line, and the line itself is the arithmetic of the two budgets. The
# comparison is on a client's claim, and that is safe in this direction only: a claim can make the
# refusal read nothing, never more than the byte budget and the deadline above already bound.
const _SWALLOW_SKIP_ABOVE_BYTES = _MAX_SWALLOW_BYTES + 1024 * 1024

# Whether a refused request with this declared length is swallowed at all. `-1` (chunked) and `0`
# are both under the line, so they keep the swallow.
_swallow_declared(declared::Int64)::Bool = declared <= _SWALLOW_SKIP_ABOVE_BYTES

# ...and how long to spend on it (#298). The byte budget bounds how much a refusal reads, not how
# long it waits: a client that declares a body and then sends it slowly, or never, held the refusal
# open for as long as it liked, since no deadline is armed once the head has been parsed (#316).
# Five seconds is nginx's `lingering_timeout` default, its name for this same wait. Past it the
# close goes ahead, and a client with unread data in flight eats an RST, as it does past the byte
# budget. (Since HTTP.jl 2.12, JuliaWeb/HTTP.jl#1494, HTTP half-closes first and drains up to 1 MiB
# for 500 ms more.) A 413 used to hold its `max_concurrent_requests` slot for this whole wait, before
# authentication; it gives the slot back before the swallow now (#894, see `stream_handler`).
const _SWALLOW_TIMEOUT_NS = Int64(5_000_000_000)

# ...and how much to read at a time (#894). The swallow keeps nothing, but each read holds memory
# while it waits: this scratch, and the `nb` bytes HTTP's `_server_readbytes!` allocates on every
# call. At `_STREAM_CHUNK_BYTES` that was about 128 KiB per stalled refusal for up to five seconds.
# The `max_concurrent_requests` slot bounded how many refusals did that at once until #894 gave the
# 413's slot back before the swallow; since then only the connection count bounds them, as on a
# server with no cap. 16 KiB is HTTP.jl's own after-response drain buffer: about 32 KiB per refusal,
# and 128 reads for a whole 2 MiB budget, which costs nothing measurable.
const _SWALLOW_READ_BYTES = 16 * 1024

# Arm that bound before swallowing. HTTP/1.1 only: an HTTP/2 connection's read deadline belongs to
# its frame loop, which re-arms it before every frame and multiplexes other streams, so setting it
# from one stream's handler would reach across every stream on the connection. (Unreachable
# through `serve` since #375 refused HTTP/2, and kept so that re-enabling it would not reach across
# streams; an h2 swallow would also be unbounded in time, which is part of why it was refused.) It can
# lengthen a caller's shorter `read_timeout` by at most those five seconds, on a request that is
# already being refused.
function _bound_swallow!(stream::HTTP.Stream)::Nothing
    getfield(stream, :h2_conn) === nothing || return nothing
    tracked = getfield(stream, :tracked)
    tracked === nothing && return nothing
    try
        # An absolute `time_ns()` deadline — Reseau's contract for `set_read_deadline!`.
        HTTP._set_read_deadline!(getfield(tracked, :conn), Int64(time_ns()) + _SWALLOW_TIMEOUT_NS)
    catch err
        # A `terminate` racing the refusal closes the connection underneath us, and Reseau then
        # refuses the deadline change. That is harmless -- the connection is going anyway -- so it
        # must not become an error of its own; HTTP's `_clear_deadlines!` ignores the same failure.
        # Structural breakage (a renamed method, a changed signature) cannot hide here: the canary
        # in test/http_internals_contract_tests.jl fails first. Narrow, not `is_unrecoverable`: a
        # deadline setter recurses into nothing (group 1 in `src/errors.jl`).
        err isa InterruptException && rethrow()
    end
    return nothing
end

function _swallow_request_body!(stream::HTTP.Stream, budget::Int)
    scratch = Vector{UInt8}(undef, min(budget, _SWALLOW_READ_BYTES))
    spent = 0
    try
        while spent < budget
            n = readbytes!(stream, scratch, min(length(scratch), budget - spent))
            n == 0 && break
            spent += n
        end
    catch err
        # A client that disconnects while being swallowed is the expected case on this path, not an
        # exceptional one — it is already being refused, and since #298 so is one whose 5-second
        # swallow deadline fires. Never let either mask the 413 or 503. An interrupt is not that:
        # the janitor discipline in src/middleware/janitor.jl (#190) makes rethrowing it a house
        # rule, and this runs on a request task where a Ctrl-C must still land. Deliberately not
        # `is_unrecoverable`: `readbytes!` is scan-based (group 1 in `src/errors.jl`).
        err isa InterruptException && rethrow()
    end
    return nothing
end

# Answer 413 for a body that passed `max_body_bytes`, and close the connection.
#
# Built fresh on every rejection rather than hoisted to a module-level `const`, which is otherwise
# Nitro's endorsed pattern for a fixed error response (nitro-core §4). The difference is that this
# response never reaches `_handoff_copy`: it is assigned to `stream.response` directly, and HTTP
# writes to that object IN PLACE on the way out — `startwrite` sets `.close` when the request body
# was not fully consumed (which is exactly our case) and back-fills `.content_length`,
# `_server_closeread` sets `.close` again, and `_serve_h1_conn!`'s error path calls
# `removeheader(stream.response.headers, …)`. A shared `const` would take all of that concurrently,
# across every rejecting connection. A rejection is rare by construction, so the allocation costs
# nothing worth saving.
#
# Note it is NOT the `Connection: close` header that does this: `_write_server_stream_head!` copies
# the headers vector before calling `setheader` on it. That was this comment's original claim and
# it was wrong about HTTP 2.7.1 — the conclusion survived the correction, the reason did not.
#
# The connection always closes, even when the swallow above consumed the whole body and keep-alive
# would technically survive. `_serve_h1_conn!` checks `_response_wants_close` and returns, so the
# undrained remainder of an abusive body can never be mistaken for the next request on the
# connection — and a client that just sent an oversized body has nothing to gain from being handed
# the same socket to retry on. `close = true` is set explicitly rather than left to HTTP's
# `startwrite`, which would infer it from the unconsumed body: that inference is a private
# implementation detail, while `_response_wants_close` honours the flag as public behavior.
function _reject_oversized_body!(stream::HTTP.Stream, limit::Int64, drain::Bool,
                                 extra::Vector{Pair{String,String}} = Pair{String,String}[])
    # The only server-side signal that a request was refused: the rejection returns before the
    # middleware chain, so there is no access-log line and no handler. Tomcat, nginx and Django all
    # record a rejected oversize body.
    #
    # Split in two on purpose. `maxlog` is a **process-lifetime** budget, not a rate limit — past
    # it the site is silent for the life of the process — so a single `maxlog=N` warning is a
    # first-sighting alarm and nothing more. Worse, at any N an unauthenticated client can spend N
    # cheap requests to buy permanent silence for every later rejection. So the warning fires once
    # to say the server is refusing bodies at all, and the per-request detail goes to `@debug`,
    # which is compiled out by default and can be switched on by whoever is actually investigating.
    # An unbounded `@warn` is not an option here: this path is reachable pre-auth, which would make
    # the body cap a log-flood amplifier.
    #
    # The method and the declared length are safe to record — HTTP validates the method as an RFC
    # 7230 token at parse time, so it cannot carry CR/LF. The target is deliberately NOT logged:
    # access logging redacts query strings by default and a rejected request is no exception.
    @warn("Refusing request bodies over max_body_bytes with 413 (detail at debug level)",
          limit = limit, maxlog = 1)
    @debug("Request body exceeds max_body_bytes; refused with 413",
           method = stream.message.method,
           declared_content_length = stream.message.content_length,
           limit = limit)
    # `copy`: HTTP writes the framing headers into `resp.headers` in place, and `extra` is the
    # `SecurityHeaders` vector every request shares (#402).
    _send_rejection!(stream,
        HTTP.Response(413, copy(extra), "Request body exceeds the configured limit of $(limit) bytes"),
        drain)
end

# The shared tail of the two refusals that answer before the middleware chain runs — the 413 above
# and the capacity 503 below. `resp` must be freshly built by the caller, never a shared `const`:
# see the note above `_reject_oversized_body!` for everything HTTP writes to it in place.
function _send_rejection!(stream::HTTP.Stream, resp::HTTP.Response, drain::Bool)
    # BEFORE the write, not after: swallowing calls `_maybe_write_continue!`, which would try to
    # emit a `100 Continue` interim *after* the final response had already gone out. Draining first
    # keeps the two in legal order, and in every reachable combination the continue is either a
    # no-op (no `Expect` header, or already sent during the read) or skipped entirely (`drain`
    # is false precisely when the client is still waiting for it).
    #
    # A declared length past `_SWALLOW_SKIP_ABOVE_BYTES` skips it (#894): past both drain budgets
    # the close is usually a reset however much this reads. The head's length is the whole body
    # here: the 503 has read nothing, the declared-length 413 has read nothing, and the 413 found
    # while reading is always chunked (`-1`), because a fixed-length body over the limit is refused
    # by the declared-length check first.
    if drain && _swallow_declared(Int64(stream.message.content_length))
        _bound_swallow!(stream)
        _swallow_request_body!(stream, _MAX_SWALLOW_BYTES)
    end

    resp.close = true
    stream.response = resp
    _write_response_body!(stream, resp.body)
    return nothing
end

_expects_continue(head)::Bool =
    occursin("100-continue", lowercase(HTTP.header(head, "Expect", "")))

# Answer 503 for a request that arrived with `max_concurrent_requests` already in flight, and close
# the connection (#298). Refused BEFORE the body is read, which is the point of the cap: it bounds
# the request bodies held in memory at once, and a body that is never read is never held.
#
# `Retry-After: 1`: the condition is transient by construction — a slot frees the moment any
# in-flight request finishes — so a client that honors it retries almost at once, and one that
# does not was going to retry anyway. The connection closes for the same reason the 413's does: a
# body may still be arriving, and the swallow budget bounds how much of it is read before the
# close, not whether the rest could be mistaken for the next request.
#
# Logged exactly like the 413, and for the same reason: reachable pre-auth, so one first-sighting
# warning plus debug detail, never a per-request warning a client can use to flood the log.
function _reject_over_capacity!(stream::HTTP.Stream, limit::Int64,
                                extra::Vector{Pair{String,String}} = Pair{String,String}[])
    @warn("Refusing requests over max_concurrent_requests with 503 (detail at debug level)",
          limit = limit, maxlog = 1)
    @debug("Request refused: max_concurrent_requests already in flight; answered 503",
           method = stream.message.method,
           limit = limit)
    # `vcat` builds a fresh vector, so the shared `extra` (#402) is never written through.
    resp = HTTP.Response(503, vcat(Pair{String,String}["Retry-After" => "1"], extra),
        "Server is at its limit of $(limit) concurrent requests; retry shortly")
    # The same `100-continue` rule as the 413's declared-length reject: a client still waiting for
    # permission to send must not be sent a `100 Continue` by the swallow.
    _send_rejection!(stream, resp, !_expects_continue(stream.message))
end

# ── The WebSocket upgrade (#374, #1021 step 5) ─────────────────────────────────────────────────
#
# A route whose handler takes a `WebSocket` reaches `_upgrade_websocket!` from `select_handler`
# (src/handlers.jl), inside the middleware chain. Nitro answers the handshake itself and runs the
# handler on its own `WebSocket` (`src/websockets.jl`), on either server: the connection is the
# request's `HTTP.Stream` under `serve` and its `H1Conn` on Nitro's own HTTP/1.1 loop. The
# handshake's rules are HTTP.jl 2.16's `_upgrade_response` (MIT, notice in LICENSE.md); Nitro
# supplies the one input HTTP.jl cannot know, which scheme the CLIENT used.
#
# The Origin check is the browser same-origin rule, with the server's scheme read off the
# transport. Behind a proxy that terminates TLS that is the wrong half of the connection: the
# browser on `https://app` sends `Origin: https://app`, the proxy reaches Nitro over plain TCP, and
# every upgrade was refused 403 — with the obvious workaround, stripping `Origin` at the proxy,
# switching off the only defense against cross-site WebSocket hijacking. So a scheme reported by a
# TRUSTED proxy (`ExtractIP(forwarded_proto = …)`, which alone writes `REQUEST_FORWARDED_PROTO_KEY`)
# replaces the transport's. With no such report the transport decides, and the comparison itself
# stays HTTP.jl's (`_http_origin_allowed_default`).
#
# A refused handshake is logged like the 413 and the capacity 503: one first-sighting warning and
# debug detail, never an application error with a backtrace.

# The connection a WebSocket takes over: the request's `HTTP.Stream` under `serve`, its `H1Conn` on
# Nitro's own loop (carried by the request's `_H1Peer` under `_H1_CONN_KEY`), or `nothing` (an
# `internalrequest`, which has no socket).
function _ws_transport(req::HTTP.Request)
    stream = get(req.context, :stream, nothing)
    stream isa HTTP.Stream && return stream
    peer = get(req.context, _H1_CONN_KEY, nothing)
    peer isa _H1Peer && return peer.conn::H1Conn
    return nothing
end

# The scheme the Origin is compared against, as HTTP.jl's `server_secure`: a trusted proxy's report,
# else the transport's. Nitro's own loop serves plain TCP only.
function _ws_secure(req::HTTP.Request, transport)::Bool
    forwarded = get(req.context, Types.REQUEST_FORWARDED_PROTO_KEY, nothing)
    forwarded === nothing || return forwarded == "https"
    transport isa HTTP.Stream || return false
    return getfield(getfield(transport, :tracked), :conn) isa HTTP.TLS.Conn
end

# The head the handshake is checked against: the one the client sent, never the `req` a middleware
# may have rebuilt, so a rewritten `Origin` cannot widen what is admitted. Under `serve` that is the
# stream's own message; on Nitro's loop the head `_h1_request!` built the request from, kept on the
# connection (`_ws_head_request`, src/core/h1server.jl).
_ws_head_request(stream::HTTP.Stream)::HTTP.Request = stream.message

# ASCII case-insensitive equality (HTTP.jl's `_ascii_equal_fold`).
function _ws_ascii_eqfold(a::AbstractString, b::AbstractString)::Bool
    ncodeunits(a) == ncodeunits(b) || return false
    for (x, y) in zip(codeunits(a), codeunits(b))
        lx = UInt8('A') <= x <= UInt8('Z') ? x | 0x20 : x
        ly = UInt8('A') <= y <= UInt8('Z') ? y | 0x20 : y
        lx == ly || return false
    end
    return true
end

# A token is present in a comma-separated header value, case-insensitively, after optional
# whitespace (HTTP.jl's `_ws_headers_have_token`), over every field of that name.
function _ws_has_token(headers::HTTP.Headers, name::AbstractString, token::AbstractString)::Bool
    for (k, v) in headers
        _ws_ascii_eqfold(k, name) || continue
        for part in eachsplit(v, ',')
            trimmed = strip(part, (' ', '\t'))
            isempty(trimmed) && continue
            _ws_ascii_eqfold(trimmed, token) && return true
        end
    end
    return false
end

"""
    _ws_is_upgrade(req) -> Bool

A valid client handshake (RFC 6455 §4.2.1): `GET`, `Upgrade: websocket`, the `upgrade` connection
option, `Sec-WebSocket-Version: 13`, and a `Sec-WebSocket-Key` of 16 base64 bytes. HTTP.jl 2.16's
`isupgrade(::Request)`, ported.
"""
function _ws_is_upgrade(req::HTTP.Request)::Bool
    uppercase(req.method) == "GET" || return false
    _ws_has_token(req.headers, "Upgrade", "websocket") || return false
    _ws_has_token(req.headers, "Connection", "upgrade") || return false
    WebSockets._valid_handshake_key(HTTP.header(req, "Sec-WebSocket-Key", "")) || return false
    return strip(HTTP.header(req, "Sec-WebSocket-Version", ""), (' ', '\t')) == "13"
end

# HTTP.jl 2.16's `_upgrade_response`, ported for the server half: 400 for a malformed handshake, 403
# for a refused Origin, else 101 with the accept key. Returns the status and the response head's
# bytes, written straight to the connection.
function _ws_handshake(head::HTTP.Request, origin_allowed::Bool)::Tuple{Int, Vector{UInt8}}
    bad = (400, Vector{UInt8}("HTTP/1.1 400 Bad Request\r\nContent-Length: 26\r\n\r\nwebsocket upgrade required"))
    uppercase(head.method) == "GET" || return bad
    _ws_has_token(head.headers, "Upgrade", "websocket") || return bad
    _ws_has_token(head.headers, "Connection", "upgrade") || return bad
    version = HTTP.header(head, "Sec-WebSocket-Version", nothing)
    version === nothing && return bad
    strip(version, (' ', '\t')) == "13" || return bad
    raw_key = HTTP.header(head, "Sec-WebSocket-Key", nothing)
    raw_key === nothing &&
        return (400, Vector{UInt8}("HTTP/1.1 400 Bad Request\r\nContent-Length: 21\r\n\r\nmissing websocket key"))
    origin_allowed ||
        return (403, Vector{UInt8}("HTTP/1.1 403 Forbidden\r\nContent-Length: 25\r\n\r\nwebsocket origin rejected"))
    key = strip(raw_key, (' ', '\t'))
    WebSockets._valid_handshake_key(key) ||
        return (400, Vector{UInt8}("HTTP/1.1 400 Bad Request\r\nContent-Length: 21\r\n\r\ninvalid websocket key"))
    return (101, Vector{UInt8}(string("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n",
                                      "Connection: Upgrade\r\nSec-WebSocket-Accept: ",
                                      WebSockets.accept_key(key), "\r\n\r\n")))
end

# Hand the connection to the WebSocket under `serve`, as HTTP.jl 2.16's `upgrade` does: record the
# handshake as the stream's committed response (so the server loop sends nothing else, even if this
# write fails, and logs this status), close the stream's read and write sides (so the loop's
# `closewrite`/`closeread` are no-ops), write the head, and ask for the connection's close (so the
# loop reads no request from what is now a WebSocket). Each field is pinned in
# test/http_internals_contract_tests.jl.
function _ws_commit!(stream::HTTP.Stream, status::Int, bytes::Vector{UInt8})::Reseau.TCP.Conn
    conn = getfield(getfield(stream, :tracked), :conn)
    response = HTTP.Response(status)
    stream.response = response
    @atomic :release stream.head_committed = true
    @atomic :release stream.response_started = true
    @atomic :release stream.write_closed = true
    @atomic :release stream.read_closed = true
    try
        write(conn, bytes)
    catch err
        stream.io_error = err
        rethrow()
    end
    # After the write, as HTTP.jl sets it: the connection closes once the handler returns.
    response.close = true
    return conn::Reseau.TCP.Conn
end

# The bytes HTTP.jl's reader had already taken off the socket past the handshake: the client's
# first frames, when it sent them with the handshake. HTTP.jl 2.16's `_take_conn_reader_buffer!`.
function _ws_buffered!(stream::HTTP.Stream)::Vector{UInt8}
    reader = stream.reader
    reader isa HTTP._ConnReader || return UInt8[]
    available = HTTP._conn_reader_available(reader)
    available == 0 && return UInt8[]
    buffered = Vector{UInt8}(undef, available)
    copyto!(buffered, 1, reader.buf, reader.next, available)
    reader.next = reader.stop + 1
    return buffered
end

# The server armed a body read deadline before the handler and clears it only once the handler
# returns, which for a WebSocket is the end of the session: clear it now.
_ws_clear_deadlines!(stream::HTTP.Stream) = HTTP._clear_deadlines!(getfield(getfield(stream, :tracked), :conn))

# Reachable before any authentication, so — like the 413 and the capacity 503 — one first-sighting
# warning plus debug detail, never a per-request line a client can use to fill the log, and no
# backtrace: nothing failed. One call site per status because `maxlog` counts per call site, and a
# run of malformed handshakes must not spend the one warning that points at the proxy
# configuration. That warning cannot claim a misconfiguration: a genuine cross-site page is
# refused exactly the same way.
function _log_ws_refusal(head::HTTP.Request, secure::Bool, status::Int)
    if status == 403
        @warn("Refusing WebSocket upgrades whose Origin is neither this server's own nor listed with 403 " *
              "(detail at debug level). Behind a proxy that terminates TLS, configure " *
              "`ExtractIP(forwarded_proto = :x_forwarded_proto, trusted_proxies = …)` so the " *
              "check compares against the scheme the client used. For a page served from " *
              "another origin, list it with `WebSocketOrigins([...])`.", maxlog = 1)
    else
        @warn("Refusing malformed WebSocket handshakes with 400 (detail at debug level). Only " *
              "reachable when a middleware rewrote the upgrade request.", maxlog = 1)
    end
    @debug("WebSocket upgrade refused",
           status = status,
           origin = Util._log_escape(HTTP.header(head, "Origin", "")),
           host   = Util._log_escape(HTTP.header(head, "Host", "")),
           scheme = status == 403 ? (secure ? "https" : "http") : nothing)
    return nothing
end

# `max_upgraded_connections` is full (#376): answered 503 BEFORE the handshake, so no 101 is sent
# and the client sees an ordinary refusal it can retry. It is a fresh response (it is written, and
# HTTP sets fields on what it writes), `Retry-After: 1` for the capacity 503's reason — a slot frees
# the moment any one socket closes — and `Connection: close`, because a server at its socket budget
# is better off with the descriptor back than with an idle keep-alive connection.
#
# Unlike the capacity 503 it comes from inside the middleware chain — the WebSocket branch is the
# route's handler — so it does get an access-log line, and a request that auth refuses never takes
# a slot. Logged like every other refusal: one first-sighting warning, debug detail.
function _refuse_upgrade_over_capacity(limit::Int64)::HTTP.Response
    @warn("Refusing WebSocket upgrades over max_upgraded_connections with 503 (detail at debug level)",
          limit = limit, maxlog = 1)
    @debug("WebSocket upgrade refused: max_upgraded_connections already open; answered 503",
           limit = limit)
    resp = HTTP.Response(503, ["Retry-After" => "1"],
        "Server is at its limit of $(limit) WebSocket connections; retry shortly")
    resp.close = true
    return resp
end

# ── A request to a WebSocket route that is not an upgrade (#384) ────────────────────────────────
#
# It used to return `false`, which the serializer answered as `200 "false"`: a proxy that dropped
# `Upgrade`/`Connection` — the most common WebSocket proxy misconfiguration — a malformed handshake
# and a browser tab all looked like success to every layer, the access log included.
# `_ws_is_upgrade` is the judge of what a VALID handshake is; this only classifies a request it
# rejected.
#
# The intent to upgrade needs BOTH tokens. An `Upgrade` without the `upgrade` connection option is
# ignored by RFC 9110 §7.8, and it is exactly what nginx sends when `proxy_set_header Upgrade` is
# there and `Connection "upgrade"` is not. Without that intent: 426 and `Upgrade: websocket`
# (RFC 9110 §15.5.22). With it, a version other than 13: 426 and `Sec-WebSocket-Version: 13`
# (RFC 6455 §4.4). Anything else wrong with a declared upgrade — a missing version or key, a
# method other than GET on a `method = "*"` route: 400 (RFC 6455 §4.2.1).
#
# Fresh responses, though `stream_handler` hands HTTP.jl a copy either way (`_handoff_copy`).
# And no `resp.close`, which would make HTTP.jl replace `Connection: Upgrade` with `close`; on h2
# HTTP.jl strips both headers and the bare 426 still stands.
function _not_an_upgrade(req::HTTP.Request)::HTTP.Response
    if !(HTTP.headercontains(req, "Upgrade", "websocket") &&
         HTTP.headercontains(req, "Connection", "upgrade"))
        @warn("Answering requests to WebSocket routes that do not ask to upgrade with 426 (detail " *
              "at debug level). If every WebSocket client gets this, a proxy in front is not " *
              "forwarding `Upgrade` and `Connection: upgrade`.", maxlog = 1)
        _log_not_an_upgrade(req, 426)
        return HTTP.Response(426, ["Upgrade" => "websocket", "Connection" => "Upgrade"],
            "This route only accepts WebSocket upgrades")
    end
    version = strip(HTTP.header(req, "Sec-WebSocket-Version", ""))
    if uppercase(req.method) == "GET" && !isempty(version) && version != "13"
        @warn("Answering WebSocket handshakes for a version other than 13 with 426 (detail at " *
              "debug level)", maxlog = 1)
        _log_not_an_upgrade(req, 426)
        return HTTP.Response(426, ["Upgrade" => "websocket", "Connection" => "Upgrade",
                                   "Sec-WebSocket-Version" => "13"],
            "Unsupported WebSocket version; this server speaks 13")
    end
    @warn("Answering malformed WebSocket handshakes with 400 (detail at debug level)", maxlog = 1)
    _log_not_an_upgrade(req, 400)
    return HTTP.Response(400, "Malformed WebSocket handshake")
end

# Reachable by any client that can reach the route, so — like every refusal above — one
# first-sighting warning per case (one call site each, so a run of version probes cannot spend the
# proxy hint), and the per-request detail at debug level only, escaped, with no backtrace.
function _log_not_an_upgrade(req::HTTP.Request, status::Int)
    @debug("WebSocket upgrade refused",
           status     = status,
           method     = Util._log_escape(req.method),
           upgrade    = Util._log_escape(HTTP.header(req, "Upgrade", "")),
           connection = Util._log_escape(HTTP.header(req, "Connection", "")),
           version    = Util._log_escape(HTTP.header(req, "Sec-WebSocket-Version", "")))
    return nothing
end

"""
    _upgrade_websocket!(f, req) -> Union{Nothing, HTTP.Response}

Upgrade `req` to a `Nitro.WebSocket` and run `f(ws)` on it, on either server, with a proxy-aware
Origin check (#374, #382) and, under `serve(max_upgraded_connections = n)`, a budget of its own
(#376). A request that is not a valid upgrade gets a 426 or a 400 from `_not_an_upgrade` (#384),
and an `internalrequest`, which has no socket, a 501. A refused handshake returns the
`HTTP.Response` whose status was already sent, so the access log records it; a full budget returns
a 503 that is written normally. Errors raised by `f` rethrow, except a normal close.
"""
function _upgrade_websocket!(f::Function, req::HTTP.Request)
    # FIRST, before the connection is looked up or a slot taken: a request that is not an upgrade
    # is answered without touching either.
    _ws_is_upgrade(req) || return _not_an_upgrade(req)
    transport = _ws_transport(req)
    transport === nothing && return Handlers._no_raw_stream("WEBSOCKET")
    return _upgrade_websocket!(f, req, transport)
end

function _upgrade_websocket!(f::F, req::HTTP.Request, transport::T) where {F, T}
    # Present only under `max_upgraded_connections`. Past this check, `adm !== nothing` means this
    # socket holds a slot of that budget.
    adm = get(req.context, _ADMISSION_KEY, nothing)::Nullable{_Admission}
    if adm !== nothing && !_try_acquire_slot!(adm.upgraded, adm.upgraded_limit)
        return _refuse_upgrade_over_capacity(adm.upgraded_limit)
    end
    try
        head = _ws_head_request(transport)
        secure = _ws_secure(req, transport)
        # The cross-origin pages a `WebSocketOrigins` layer admits (#382) — the one closest to the
        # route, since each layer replaces the key — consulted only after same-origin said no, so an
        # app without the middleware does exactly what it did.
        listed = get(req.context, Types.REQUEST_WS_ORIGINS_KEY, nothing)::Nullable{Types.WebSocketOriginPolicy}
        origin_allowed = _http_origin_allowed_default(head, secure) ||
            (listed !== nothing && Types._origin_listed(listed, HTTP.header(head, "Origin", "")))
        status, bytes = _ws_handshake(head, origin_allowed)
        tcp = _ws_commit!(transport, status, bytes)
        if status != 101
            try
                close(tcp)
            catch err
                err isa InterruptException && rethrow()
            end
            _log_ws_refusal(head, secure, status)
            # Never written — the refusal is already on the wire, and neither server writes once
            # the connection is taken — but every middleware on the way out sees the real status.
            return HTTP.Response(status)
        end
        _ws_clear_deadlines!(transport)
        buffered = _ws_buffered!(transport)
        # The 101 is out: switch budgets. From here the socket counts against
        # `max_upgraded_connections` alone and gives its request slot back for the rest of its life
        # (#376). Without that budget it keeps the slot, as it always has — a socket released from
        # both caps would be bounded by neither.
        #
        # Unless the handshake carried a BODY. Nothing in a handshake reads one, but the server has
        # buffered it (up to `max_body_bytes`), and the request holding it stays reachable for the
        # socket's whole life. Handing the slot back then would let `max_upgraded_connections` idle
        # sockets each pin a full body — body memory the request cap exists to bound. Such a socket
        # keeps both slots. Both bodies are checked: the one buffered, and the one on the `req` a
        # middleware may have rebuilt for the handler.
        adm === nothing || adm.body_buffered || !(req.body isa HTTP.EmptyBody) ||
            _release_request_slot!(adm)
        # The handler's deadline bounds the handshake, not the session (#661): a WebSocket's handler
        # is the socket's loop. Under `serve` `_websocket(state)` reads the 101 off the stream; on
        # Nitro's loop the deadline is disarmed here.
        _ws_disarm_deadline!(req, transport)
        ws = WebSockets.WebSocket(tcp)
        WebSockets._start!(ws, buffered)
        WebSockets._run_handler!(f, ws)
    finally
        # Every way out — refused, the handler returned or threw, the peer vanished.
        adm === nothing || Threads.atomic_sub!(adm.upgraded, one(Int64))
        # The socket's life is the request's (#662): an upgraded stream's `write_closed` is set
        # before the handler runs, so `_ended` does not read it, and this is where a WebSocket
        # request ends. A token a task the handler spawned still holds reads `:completed` from here.
        # On the handler's task, so the `req.context` read is the handler's own.
        _end_websocket_request!(req)
    end
    return nothing
end

# `serve`: `_websocket(state)` already reads the 101 off the stream.
_ws_disarm_deadline!(::HTTP.Request, ::HTTP.Stream)::Nothing = nothing

function _end_websocket_request!(req::HTTP.Request)::Nothing
    state = get(req.context, REQUEST_CANCEL_STATE_KEY, nothing)
    state isa CancelToken && _mark_ended!(state)
    return nothing
end

# Whether a response body is a streaming cursor (an SSE stream, a streamed file) rather than a
# buffer. Mirrors the `_write_response_body!` dispatch: `BytesBody`, `EmptyBody`, bytes and strings
# are written from memory already allocated; any other `HTTP.AbstractBody` is read from its source
# as it is sent, and can take as long as the client or the producer likes.
_is_streaming_body(::HTTP.BytesBody) = false
_is_streaming_body(::HTTP.EmptyBody) = false
_is_streaming_body(::HTTP.AbstractBody) = true
_is_streaming_body(_) = false

# Whether a response may hand its `max_concurrent_requests` slot back before it is written (#298):
# a streaming body with NO declared length, and nothing else. HTTP.jl 2.7 writes such a body to the
# socket live, one chunk at a time, so it holds one chunk however long it runs — an SSE stream, with
# no end the server controls. A streamed `Res.file` has a length (`servecontent` gives it one), and
# since #377 it is ALSO written live, one chunk at a time (`_write_fixed_body!`) — until then
# HTTP/1.1 buffered it whole, and releasing early would have freed the slot while the file sat in
# memory. It keeps its slot anyway: a download is bounded work that ends when the file does, and the
# slot is what bounds how many open descriptors a burst of downloads can hold. An in-memory body
# with a length (`BytesBody`, bytes, a string) is not streaming and still reaches HTTP/1.1's socket
# whole at `closewrite`.
_releases_slot_early(resp::HTTP.Response)::Bool =
    _is_streaming_body(resp.body) && resp.content_length < 0 && !HTTP.hasheader(resp, "Content-Length")

# Take one of `limit` slots, or report that none is free (#298). A compare-and-swap loop, not
# add-then-undo: `atomic_add!` followed by a compensating `atomic_sub!` briefly counts a request
# that is being refused, so a concurrent request arriving in that window could see the cap reached
# with a slot actually free, and be refused as well.
function _try_acquire_slot!(in_flight::Threads.Atomic{Int64}, limit::Int64)::Bool
    current = in_flight[]
    while current < limit
        seen = Threads.atomic_cas!(in_flight, current, current + one(Int64))
        seen == current && return true
        current = seen
    end
    return false
end

# One request's standing against the two caps (#298, #376). Allocated only when a cap is
# configured, so an uncapped server's request path is exactly what it was.
#
# `held` is whether this request still holds a `max_concurrent_requests` slot. It is released from
# up to four places — a refused 413 before its swallow (#894), the early SSE release, a WebSocket's
# switch to its own budget, and the outer `finally` — and `_release_request_slot!` makes that
# exactly-once by construction rather than by the order they happen to run in. Nitro's own path
# runs all of them on one task; the CAS is
# what keeps a middleware that runs the handler on another task and gives up on it (a timeout
# pattern) from releasing twice and letting the cap drift upward.
mutable struct _Admission
    @atomic held         :: Bool
    const in_flight      :: Threads.Atomic{Int64}
    const upgraded       :: Threads.Atomic{Int64}
    const upgraded_limit :: Int64   # `max_upgraded_connections`; 0 = WebSockets keep their slot
    # Whether `_http_stream_request` buffered a body for this request. Recorded where the body is
    # read, not inferred from the `req` the handler later sees, because that one may be a copy a
    # middleware rebuilt: `stream_handler` still holds the original — and its body — to the end.
    # Written and read on the request's own task.
    body_buffered        :: Bool
end

function _release_request_slot!(adm::_Admission)::Bool
    (@atomicreplace adm.held true => false).success || return false
    Threads.atomic_sub!(adm.in_flight, one(Int64))
    return true
end

# `req.context` key carrying the `_Admission` to the WebSocket branch — set only when
# `max_upgraded_connections` is, so its presence is what "this server has a WebSocket budget" means.
const _ADMISSION_KEY = :__nitro_admission

# A `HEAD` response carries the `Content-Length` the same `GET` would (RFC 9110 §9.3.2) (#146).
#
# HTTP.jl frames the two differently. For a `GET` it picks `FIXED` mode and `setheader`s
# `Content-Length` from `response.content_length` — which is why `Res.json`/`send`/`html`/`status`
# can leave the header out. For a `HEAD` it picks `NONE` mode, which through 2.11 never synthesized
# the header, so every builder that leaves the header to HTTP.jl lost it on `HEAD`. Adding it here,
# once, from the same `content_length` field the `GET` path reads keeps the two equal by
# construction — for every builder, raw return and hand-built `HTTP.Response` alike — where a
# per-builder header would only ever cover `Res`.
#
# Since 2.12 (JuliaWeb/HTTP.jl#1454) `NONE` mode sets the header from `content_length` whenever it
# is known, which would undo the skips below: `0` for every empty body, written over an explicit
# header too. So `_send_response!` hands HTTP a `HEAD` response with `content_length = -1`, and the
# header is decided here alone.
#
# This assumes the `HEAD` handler returned the body `GET` would send. That holds when one function
# is registered for both methods, and for the auto-`HEAD` every `GET` route gets (#277). RFC 9110
# §8.6 makes a wrong value a MUST NOT and an absent one a MAY, so every case where the assumption
# cannot be trusted is skipped:
#
# - An EMPTY body (`0`). An explicit `HEAD`-only handler still wins over the auto-`HEAD`, and its
#   natural return is `Res.status(200)`, whose empty body says nothing about the `GET`
#   representation. Claiming `0` there would be a lie. The write path cannot tell which handler
#   ran, so a route whose `GET` really is empty loses a header it was only permitted to send.
# - An unknown length (`-1` — a streamed or SSE body, which a `GET` would send chunked).
# - A header the response already set (`Res.file`, static files) — the handler said it explicitly.
# - Statuses that carry no representation: 1xx and 204 must not send the header, and a 304's
#   empty body says nothing about the size of the representation it stands in for.
#
# A new response, never a mutated one: `resp` may be a shared `const` (nitro-core §4).
function _with_head_content_length(resp::HTTP.Response)::HTTP.Response
    status = resp.status
    (resp.content_length <= 0 || status < 200 || status == 204 || status == 304) && return resp
    HTTP.hasheader(resp, "Content-Length") && return resp
    return add_response_headers(resp, "Content-Length" => string(resp.content_length))
end

# The object HTTP.jl gets is never the one the pipeline returned (#628). HTTP writes to
# `stream.response` in place: `stream_handler` itself sets `.request`, HTTP sets `.close` on a
# failed or timed-out write and on an undrained body, back-fills `.content_length`, and
# its error path calls `setstatus` and `removeheader` on `.headers`. The pipeline's value may be
# shared — a module-level `const` (the auth rejections, `FORBIDDEN`, a handler's own), or an
# `App(not_found = …)` — and served concurrently, so handed over as-is one slow client left `close`
# set on every later response built from it, and `.request` kept the last request, credentials and
# body included, reachable from the next. A copy here covers every such value at once, including
# the ones a handler returns, which no per-site copy can reach.
#
# Shallow: the body is shared by reference, which the non-consuming write path makes safe to send
# again (nitro-core §4), and is still released through the pipeline's value in the `finally`. The
# headers vector is copied because HTTP's error path edits it; the trailers are copied too.
_handoff_copy(resp::HTTP.Response)::HTTP.Response = own_response_headers(resp)

# ── The in-flight request cap (#298) ─────────────────────────────────────────────────────────────
#
# `max_concurrent_requests` (`0` = unlimited, the default) bounds how many requests this server
# holds at once. Nothing else does: HTTP.jl spawns a task per connection with no limit, Nitro one
# per request, and a task waiting on a slow body yields its thread, so `--threads` bounds compute,
# not requests. With the 64 MiB body cap, 200 concurrent uploads could hold ~12.8 GB of LIVE
# memory, which no GC target reclaims.
#
# A request cap, not a connection cap, because it is the only one that can be built here: HTTP.jl
# has no accept hook, and `listen!` takes only its own concrete listener types, so there is nowhere
# to count a connection before its head is parsed (Go's `netutil.LimitListener` wraps a listener
# interface Julia's HTTP.jl does not have). It is also the right unit: an idle keep-alive connection
# holds no body. (Nitro's listeners speak HTTP/1.1 only since #375, so there is no HTTP/2 stream
# to count either.)
#
# The permit is taken BEFORE `_http_stream_request` reads the body — that ordering is what makes it
# bound body memory — with a lock-free try-acquire, and a request over the cap is answered 503 at
# once rather than queued (a queue would hold the descriptors the cap exists to bound). It covers
# the body read, the handler, and the response's write TO THE SOCKET: on HTTP/1.1 HTTP.jl buffers an
# in-memory fixed-length response whole and sends it only at `closewrite`, so the handler calls
# `closewrite` itself while the slot is held rather than leaving it to HTTP's loop after the slot is
# gone. (A streamed body with a length is on the wire by then — `_write_fixed_body!` streams it,
# #377/#529 — unless it is 4 KiB or less, which HTTP holds to send with its head, and that call
# sends.) A
# streaming response with no declared length gives the slot back as soon as its head is ready (see
# `_releases_slot_early`): an SSE stream holds one chunk however long it runs, and counting it would
# let a few hundred idle event streams starve every other request. A raw `STREAM` handler runs
# *inside* the handler and therefore holds its permit for its whole lifetime: it has no moment at
# which it turns from a request into a long-lived connection, and many are short (#376).
#
# A WebSocket does have that moment — the 101. Under `max_upgraded_connections` (off by default)
# it takes a slot of that second budget before the handshake, is refused 503 if none is free, and
# hands its request slot back once the 101 is out, so idle sockets stop starving ordinary requests
# (Kestrel's `MaxConcurrentUpgradedConnections` split). Without that budget it keeps its request
# slot for its lifetime, as before: released from both, it would be bounded by neither. A
# handshake that carried a body keeps its request slot too — the body stays live with the socket.
#
# A request refused 413 over `max_body_bytes` holds its slot only up to the refusal: through the
# declared-length check, or through the body read that found the overflow. It gives the slot back
# before the pre-response swallow, which keeps no body and may wait up to `_SWALLOW_TIMEOUT_NS`
# (#894).
#
# What the permit does NOT bound is time. With `read_timeout` unset (the default, #316), a client
# that sends a head and then trickles its body holds a slot as long as it likes, and without
# `write_timeout` so does one that stops reading its response. Behind a buffering proxy neither
# happens; exposed directly, set both alongside the cap — the `serve` docstring says so.
#
# `handler_timeout_ns > 0` is `serve(handler_timeout = …)` (#661). The clock starts at the top of
# this function, right after HTTP.jl parsed the head and before the body read, and the request's
# `CancelToken` is created here, eagerly, carrying the deadline and the run's `shutting_down`
# signal (the pipeline binds `REQUEST_SCOPE` only later). At `0`, the default, none of that runs:
# no clock read, no state, no write, only the branch on the captured `Int64`.
function stream_handler(middleware::Function; max_body_bytes::Int64 = DEFAULT_MAX_BODY_BYTES,
                        max_concurrent_requests::Int64 = zero(Int64),
                        max_upgraded_connections::Int64 = zero(Int64),
                        rejection_headers::Vector{Pair{String,String}} = Pair{String,String}[],
                        handler_timeout_ns::Int64 = zero(Int64),
                        shutting_down::Constants.ShutdownSignal = Constants.NEVER_SHUTTING_DOWN)
    in_flight = Threads.Atomic{Int64}(0)
    upgraded  = Threads.Atomic{Int64}(0)
    capped = max_concurrent_requests > 0 || max_upgraded_connections > 0
    return function(stream::HTTP.Stream)
        # Measured from the end of the head, not of the body (#661): the body's end is a moment
        # the client chooses, and a trickled body would otherwise push the handler's deadline out.
        # `read_timeout` bounds the body read; this bounds the body read and the handler together.
        started_ns = handler_timeout_ns > 0 ? time_ns() : zero(UInt64)
        # The request slot is released exactly once — before a 413's swallow, early for a streaming
        # body, at a WebSocket's switch to its own budget, or by the outer `finally` — through
        # `_release_request_slot!`.
        # Allocated BEFORE the slot is taken, so nothing stands between the acquire and the `try`.
        adm = capped ? _Admission(false, in_flight, upgraded, max_upgraded_connections, false) : nothing
        if max_concurrent_requests > 0
            _try_acquire_slot!(in_flight, max_concurrent_requests) ||
                return _reject_over_capacity!(stream, max_concurrent_requests, rejection_headers)
            @atomic adm.held = true
        end
        # Declared before the `try`, so its `finally` can read it on every path (#661).
        deadline::Union{Nothing, CancelToken} = nothing
        try
            ip = _peer_ip(stream)
            req = _http_stream_request(stream, max_body_bytes)
            # Short-circuits BEFORE the middleware chain, so an oversized request produces no access-log
            # line, no CORS headers and no custom error formatting. That is the correct trade: the
            # alternative is handing middleware a truncated body, which is strictly worse than handing
            # it nothing. The one exception is `rejection_headers`, which `serve(security_headers=…)`
            # supplies so the refusal carries the same security headers as every other response (#402).
            if req isa _BodyRejected
                # The slot goes back BEFORE the refusal (#894). It bounds request bodies held in
                # memory, and a refused request holds none: whatever `_http_stream_request` had
                # buffered is unreachable once it returned this, and the swallow that follows reads
                # into a fixed scratch buffer and keeps nothing. Held through the swallow, it kept one
                # slot per refused connection for up to `_SWALLOW_TIMEOUT_NS`, before authentication,
                # for the price of a request head. Released before the `@debug` record in
                # `_reject_oversized_body!`, so that record is a point at which the slot is free.
                # Exactly once: `_release_request_slot!` is a CAS on `adm.held`, so the `finally`
                # below finds it `false` and leaves the count alone. A no-op when only
                # `max_upgraded_connections` is set (`held` was never `true`).
                adm === nothing || _release_request_slot!(adm)
                return _reject_oversized_body!(stream, max_body_bytes, req.drain, rejection_headers)
            end
            setip!(req, ip)
            req.context[:stream] = stream
            # Only the WebSocket branch reads it, and only a WebSocket budget gives it work (#376).
            if max_upgraded_connections > 0
                adm.body_buffered = !(req.body isa HTTP.EmptyBody)
                req.context[_ADMISSION_KEY] = adm
            end
            if handler_timeout_ns > 0
                deadline = _arm_deadline!(req, stream, shutting_down,
                                          started_ns + UInt64(handler_timeout_ns))
            end

            result = middleware(req)
            # The handler is done (#661): no `:timeout` after this point, and a late return is
            # still answered with what it produced, below. A 503 instead (Go's `TimeoutHandler`)
            # would be a second writer racing the handler's own response on the non-consuming
            # write path (nitro-core §4).
            deadline === nothing || _deadline_returned!(deadline, req)
            # At its concrete body type (`Types.with_response`), so every call `_send_response!`
            # makes on the pipeline's value is static. Anything else gets the empty `200` it
            # always has.
            if result isa HTTP.Response
                Types.with_response(_send_response!, result, stream, req, adm)
            else
                _send_response!(nothing, stream, req, adm)
            end
            return nothing
        finally
            # A pipeline that threw (`catch_errors = false`) skipped `_deadline_returned!`;
            # disarm here too, so a token a task still holds never reads `:timeout` afterwards.
            # Idempotent, and only with a deadline.
            deadline === nothing || _disarm_deadline!(deadline)
            adm === nothing || _release_request_slot!(adm)
        end
    end
end

# `serve(handler_timeout = …)` (#661): the request's cancellation state, created before the
# middleware runs so `cancel_reason(req)` and `cancel_token(req)` find the deadline. Nothing else
# is written to the request, and no timer or task is started: a check compares the clock with
# `deadline_ns` (`_request_reason`).
#
# `peer` is what the disconnect probe asks: the request's `HTTP.Stream` under `serve`, the request's
# `_H1Peer` under Nitro's own HTTP/1.1 loop (#1021 step 3).
function _arm_deadline!(req::HTTP.Request, peer::Union{HTTP.Stream, _H1Peer},
                        shutting_down::Constants.ShutdownSignal, deadline_ns::UInt64)::CancelToken
    state = CancelToken(shutting_down, peer, deadline_ns)
    req.context[REQUEST_CANCEL_STATE_KEY] = state
    return state
end

# The handler has returned. Disarms the deadline, so nothing that outlives the handler (a streamed
# body's producer, a task holding the token) reads `:timeout`, and notes a late return at debug:
# the route PATTERN and the overrun, never the target, whose query may carry a secret.
function _deadline_returned!(state::CancelToken, req::HTTP.Request)::Nothing
    now = time_ns()
    deadline = _disarm_deadline!(state)
    # A WebSocket's handler returns when the socket closes; that is not a late return.
    deadline != zero(UInt64) && now > deadline && !_websocket(state) &&
        _log_late_return(state, req, now - deadline)
    return nothing
end

# `reason` is the cause the request had settled, `:none` when the handler never asked: a handler
# that polled and still returned late reads `:timeout` (or the cause that came first).
@noinline function _log_late_return(state::CancelToken, req::HTTP.Request, overrun_ns::UInt64)::Nothing
    route = Base.get(req.context, :route, nothing)
    @debug "Nitro: handler returned after its deadline; its response is still written" route = (route isa String ? route : "") overrun_ms = Int64(div(overrun_ns, UInt64(1_000_000))) reason = (@atomic state.reason)
    return nothing
end

# The write half of `stream_handler`, once the pipeline has returned: `produced` is its value at a
# concrete body type (`Types.with_response`), or `nothing` when it was not a response. A function
# of its own so each body type gets its own compiled copy, with nothing dispatched at run time. It
# runs on the request's task, inside the slot `stream_handler` holds, exactly as it did inline.
function _send_response!(produced::Union{Nothing,HTTP.Response}, stream::HTTP.Stream,
                         req::HTTP.Request, adm::Nullable{_Admission})
    try
        if !_response_started(stream)
            resp = produced === nothing ? HTTP.Response(200) : produced
            is_head = stream.message.method == "HEAD"
            is_head && (resp = _with_head_content_length(resp))
            # Only the pipeline's own value needs it: the two above are built here.
            resp === produced && (resp = _handoff_copy(resp))
            # Fresh by now, so this writes no response the pipeline holds. `-1` keeps HTTP from
            # setting a `HEAD`'s `Content-Length` itself (see `_with_head_content_length`).
            is_head && (resp.content_length = -1)
            resp.request = req
            stream.response = resp
            # A bodyless response — a `HEAD`, or a 1xx, 204 or 304 status — gets the head and
            # no body, so there is nothing to drain. Draining it anyway is not merely wasted
            # work: it can pin the process (#160, #671). HTTP's `startwrite` sets
            # `ignore_writes` for exactly these and `_server_write` then returns without
            # touching the socket, so for an open-ended body — an `HTTP.SSEStream` whose
            # producer is still running — this loop consumes events forever. Because it never
            # touches the socket, `terminate`'s force-close cannot unblock it either: the
            # request task, the connection task (`parallel_stream_handler` waits on it) and the
            # producer task are all pinned for the life of the process. One `curl -I` against a
            # route registered for HEAD is enough, and so is one GET of a
            # `Res.sse(f; status = 204)` — `Res.sse` hands its status straight to
            # `HTTP.sse_stream`, so nothing stops a handler choosing a bodyless one. HTTP.jl
            # 2.11 closes such a body unread in its own writer (JuliaWeb/HTTP.jl#1409), but
            # Nitro does not write through that one (nitro-core §4), so it needs this check.
            #
            # Skipping the drain is equivalent for every buffered body — those writes were
            # already being discarded — and the `finally` below still releases a streaming one,
            # which is what lets an SSE producer notice and unwind. The response head is
            # unaffected: the `closewrite` below calls `startwrite` regardless. The head a
            # `HEAD` gets is `_with_head_content_length`'s business, above (#146).
            #
            # `_allows_body` restates HTTP's rule rather than reading `ignore_writes`, which
            # only `startwrite` sets. Calling `startwrite` here to find out would change the
            # write it is asked about: an explicitly started FIXED body past 4 KiB goes out in
            # pieces as it is written (#529), where a buffered one now reaches the socket whole,
            # head included, at the `closewrite` below (#453).
            # test/http_internals_contract_tests.jl holds the restatement to HTTP's own set.
            #
            # `stream.message.method`, NOT `req.method`. They are equal at entry and are two
            # different mutable objects: `_http_stream_request` builds a fresh `Request` from
            # `head.method`, while HTTP's own suppression keys on `stream.message`. A
            # middleware that rewrites the method — an app mapping `HEAD` onto its `GET`
            # handlers, or an `X-HTTP-Method-Override` layer — would otherwise desynchronize
            # the two: rewriting `HEAD → GET` reinstates the drain HTTP is still ignoring, and
            # the pin this guard exists to remove comes back. Reading the value HTTP itself
            # branches on makes that unrepresentable. `_reject_oversized_body!` above already
            # reads it the same way.
            if _allows_body(stream)
                # A streaming body with no declared length hands its permit back here,
                # before a write that can last as long as the client stays connected
                # (#298; see `_releases_slot_early` and above `stream_handler`).
                adm !== nothing && _releases_slot_early(resp) && _release_request_slot!(adm)
                _write_response_body!(stream, resp.body)
            end
        end
        # Put the response on the wire HERE, on the request's own task, on every path that
        # reached the middleware chain (#453). (The 413/503 refusals above return before it
        # and are still written by HTTP's loop: rare, and cheap.)
        # On HTTP/1.1 an in-memory fixed-length response is buffered whole and reaches the
        # socket only at `closewrite`: that call serializes the head and makes the write
        # syscall. Left to HTTP's loop, it runs on the CONNECTION task after this returns,
        # and HTTP.jl 2.x runs every connection task on the `:interactive` pool, which
        # `julia -t N` sizes at one thread. So every response the server sent was written by
        # that one thread, whatever the request's own work had been spread across: in one
        # interleaved run on a loaded box, ~30k rps `/plaintext` against ~58k for bare
        # HTTP.jl (~72k on the quiet box #448 measured), whose `streamhandler` adapter calls
        # `closewrite` inside the handler and so on the spawned task (bench/socket/,
        # `-t 8`, pinned cores). Calling it here closed most of that gap.
        #
        # It also keeps the slot invariant (#298): under `max_concurrent_requests` the
        # buffered response — and the request body `resp.request` pins — reaches the socket
        # while the slot is still held, not after the `finally` below has released it. (A
        # streamed body is already on the wire unless it is 4 KiB or less, which this sends;
        # either way it checks the length, #377/#529.)
        #
        # Nothing about the response changes, only which task writes it. `closewrite` is
        # idempotent (HTTP returns at once when writes are already closed), so the loop's
        # own call is then a no-op; and its errors are classified exactly as before, since an
        # exception from here reaches the same `catch` in HTTP's loop the handler's does —
        # through `parallel_stream_handler`'s unwrap when the request was spawned. `closeread`
        # stays with HTTP's loop: it moved no measurable throughput, and an upgraded
        # connection's read side is not this layer's to close.
        HTTP.closewrite(stream)
    finally
        # Idempotent, and a no-op for the buffered bodies that are the overwhelming majority.
        # `_write_response_body!` has usually already done this — releasing as soon as the body
        # is drained keeps descriptor pressure down — so this is the net, not the owner.
        produced === nothing || _release_response_body!(produced.body)
    end
    return nothing
end

# One `Threads.@spawn` per request, and nothing else (#39). This used to spawn the
# task and then, inside it, `@async handle_stream(stream)` followed by `wait(handle)`
# — a second Task allocation, a scheduler enqueue/dequeue, and a second condition
# variable, all so the parent could block doing nothing until the child finished.
# The inner task never ran concurrently with its parent, so it bought no
# concurrency; exception propagation is identical either way because both `wait`s
# rethrow. HTTP.jl already spawns per *connection*; this spawn is what moves each
# *request* off that connection task. Do not reintroduce the inner `@async`.
#
# The spawn is not overhead, and not a matter of style; it is the main reason the server scales
# (#448, #454). The Go analogy (nitro-core §2) undersells it: Go serves a connection's requests on
# that connection's one goroutine and still scales, because goroutines run on every thread. HTTP.jl
# 2.x runs every connection task on Julia's `:interactive` pool, and `julia -t 8` gives that pool
# ONE thread, so a handler left on the connection task is serialized onto it whatever `-t` says.
# Measured on one box (`-t 8`, server and `oha -c 50` on disjoint pinned cores, `/plaintext`,
# medians): bare HTTP.jl `listen!` + `streamhandler` does ~33k rps with no spawn and ~72k with one
# per request; Nitro without the spawn did ~26k. With no interactive pool (`-t 8,0`) the connection
# tasks already spread over every thread, and the spawn still measured 4-9% faster (#492). So it is
# unconditional: `serve` has no `parallel` keyword to turn it off (#525). Keep it. The other half of the same lesson is in
# `stream_handler`: the response write has to happen on this task too (#453).
#
# Creating a task per request is not the cost to remove either (#468). Profiled under load
# (`PROFILE=10 bench/socket/run.sh`, `/plaintext`, c=50), the spawn and the `wait` below are about
# 31% of the interactive thread at `-t 8` -- the thread that saturates first there -- but creating
# the `Task` is 7-8% of it; twice that is `schedule` waking a sleeping default thread, which any
# hand-off pays. At `-t 8,0` the pair is 3.5% of the default threads' samples, creation 1.3%. A
# pool of `nthreads(:default)` long-lived tasks fed by a `Channel` (`MODE=bare_pool`) allocates no
# task per request and measured 16% fewer requests per second than the spawn at `8,1` and 9% fewer
# at `8,0`; it would also hold a slot through every I/O wait of a handler, which the spawn does not.
#
# One genuine semantic difference, since "pure overhead" undersells it: `@async`
# creates a **sticky** task, pinned to the thread that created it, while
# `Threads.@spawn` creates a migratable one. A handler may therefore now move
# between threads at a yield point mid-request. Nothing in Nitro depends on
# thread affinity — `src/` calls `Threads.threadid()` nowhere and uses no
# task-local storage — and migratable is the correct model here. But an *app*
# using the `threadid()`-as-index pattern (`buffers[Threads.threadid()]`) was
# already unsound under `@async` and is now visibly so.
#
# The handler's own exception is what reaches HTTP, not the `TaskFailedException` `wait` wraps it
# in (#316). HTTP's stream path answers a handler error with a status it derives from the
# exception's TYPE (`_server_error_status`): a `DeadlineExceededError` is a 408, a `ParseError` from
# a malformed chunked body a 400, anything it does not recognize a 500. The wrapper made all of them
# a 500, so a `read_timeout` expiring mid-body told the client the server had crashed.
#
# Since HTTP.jl 2.11 (JuliaWeb/HTTP.jl#1425) that path also LOGS every error but the one it recorded
# itself, and it logs the live exception, with `request.target` (its query string too, until 2.12
# dropped it, JuliaWeb/HTTP.jl#1473). Nitro keeps live exceptions out of its logs (#613), so nothing
# unreported reaches HTTP: the request's task reports what it throws itself (`_handle_reporting`),
# and an interrupted `wait` is marked here.
function parallel_stream_handler(handle_stream::Function)
    function(stream::HTTP.Stream)
        task = Threads.@spawn _handle_reporting(handle_stream, stream)
        try
            wait(task)
        catch err
            err isa TaskFailedException && throw(err.task.result)
            # The `wait` itself was interrupted (Ctrl-C): not the request's failure, so not logged,
            # but marked, or HTTP would log the live exception.
            _mark_reported!(stream, err)
            rethrow()
        end
    end
end

# The request's task: `handle_stream`, and on failure Nitro's report of it, made inside the `catch`
# so the record carries the failure's own `catch_backtrace()`. Marked whatever happens while it is
# logged. Bare `catch`, interrupts included: an error thrown there — a logger that fails, `loggable`
# rethrowing what `showerror` raised — would replace `err` and reach HTTP unmarked, target and all.
function _handle_reporting(handle_stream::F, stream::HTTP.Stream) where {F}
    try
        handle_stream(stream)
    catch err
        try
            _report_escaped!(stream, err)
        catch
        end
        _mark_reported!(stream, err)
        rethrow()
    end
end

# `stream.io_error` is HTTP's record of the error its own socket read or write raised. HTTP's stream
# loop neither logs that one nor answers it 500 unconditionally: it derives the status from the
# exception's type, the behavior every error got through 2.9 and `parallel_stream_handler` relies on
# (#316). Recording an error there — one Nitro has logged, or decided not to — tells HTTP the same
# thing: reported, derive the status. It is the only signal HTTP reads, and it keys on identity
# (`err === stream.io_error`). An internal field; canaried in test/http_internals_contract_tests.jl.
#
# So a reported error keeps 2.9's status, not 2.11's flat 500: a handler that throws an
# `HTTP.ParseError` under `serve(catch_errors = false)` is still answered 400, as it was.
_mark_reported!(stream::HTTP.Stream, err)::Nothing = (stream.io_error = err; nothing)

# Log an error that left the request's task without being reported: one raised outside the
# middleware chain's error boundary — a body producer failing on the chunked path, which no write
# path logs; a layer the boundary does not wrap — or the handler's own when there is no boundary
# (`serve(catch_errors = false)` or `serialize = false`). Logged once, as `loggable(err)` and
# without the request target; `_handle_reporting` then marks it, so HTTP does not log it again.
# Not logged: a peer's failure, already HTTP's `io_error`; a WebSocket close, which HTTP does not
# log either; and an interrupt, which is not a failure of the request. Marking those changes
# nothing HTTP sends: their status is the 500 or the type-derived one either way.
#
# Called from inside a `catch`, which is what makes `catch_backtrace()` the failure's.
function _report_escaped!(stream::HTTP.Stream, err)::Nothing
    (err === stream.io_error || err isa WebSockets.WebSocketError ||
     err isa InterruptException) && return nothing
    @error("Request failed outside the error handler",
           exception = (loggable(err), catch_backtrace()),
           head_sent = (@atomic :acquire stream.head_committed))
    return nothing
end

# ── The header deadline bounds the head, not the body (#316) ────────────────────────────────────
#
# Go's `ReadHeaderTimeout` contract: "the connection's read deadline is reset after reading the
# headers and the Handler can decide what is considered too slow for the body." Nitro defaults
# `read_header_timeout`, so it relies on that contract, and HTTP.jl keeps it since 2.9
# (JuliaWeb/HTTP.jl#1382): `_set_read_deadline_for_body!` re-arms the deadline at `read_timeout`, or
# clears it when that is 0, and the next header deadline is armed only once the next request's
# bytes arrive, so the idle wait between keep-alive requests is `idle_timeout`'s. Through 2.8 the
# header deadline stayed armed through the body (JuliaWeb/HTTP.jl#1381), and Nitro cleared it itself in a stream
# wrapper. The behavioral pins are the Slowloris, late-body and keep-alive tests in
# test/server_lifecycle_tests.jl.
