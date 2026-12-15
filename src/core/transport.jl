# ── Transport: the request type, the peer, the disconnect probe, the WebSocket upgrade ─────────
# Shared vocabulary of Nitro's own HTTP/1.1 server (src/core/h1*.jl), which is what `serve` runs
# since #1021 step 9: the one function that builds a request from its bytes, the peer address, the
# disconnect probe behind `cancel_reason(req)`, the request cap's permits and the WebSocket handshake.
# Included into `module Core` by src/core.jl, not a submodule; see the hub for why. HTTP.jl's server,
# its `HTTP.Stream` and the stream handler that served it until step 9 are gone from src/.

# Every failure this file logs happens on a request's path, and a streamed body is often the
# application's own, so each is logged as `loggable(err)`, never the live exception (#648, the
# #613 rule).
using .Errors: loggable

# Size of one transfer chunk, used in both directions: a streamed response body is read and written
# in pieces of this size (h1write.jl), and a declared-length request body is read in them (h1conn.jl).
# Peak memory for a streamed response is this buffer rather than the file. 64 KiB is `io.Copy`'s
# default in Go's `net/http`, the tradition Nitro took its concurrency model from, and comfortably
# above a typical MTU or socket send buffer.
const _STREAM_CHUNK_BYTES = 64 * 1024

"""
    _transport_request(method, target, headers, trailers, body_bytes, host,
                       proto_major, proto_minor, close, context) -> Union{EmptyRequest, BytesRequest}

The one place a request's type is decided: an empty body is an `HTTP.EmptyBody`, any other a
`HTTP.BytesBody` over `body_bytes`, so a request is a `Types.EmptyRequest` or a
`Types.BytesRequest` and nothing else. The server (`_h1_request!`) builds every served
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

# ── The WebSocket Origin rule (#374, ported in #1049 step 2) ─────────────────────────────────────
#
# The browser same-origin rule over (scheme, host, port), with the server's scheme supplied by the
# caller instead of read off the transport (#374). Ported from HTTP.jl 2.16's
# `WebSockets._origin_allowed_default` and `_split_host_with_default_port` (`src/http_websockets.jl`)
# and the part of its client URL parser they reach (`_parse_http_url` and its checks,
# `src/http_client_url.jl`), MIT, notice in LICENSE.md. It is a security check, so it is held to
# HTTP.jl's function cell for cell by test/ws_origin_differential_tests.jl, which stays the oracle.
# The host-and-port splitting and the IPv6 literal check are Reseau's, as they are for HTTP.jl
# (`HostResolvers.split_host_port`, `join_host_port`, `_parse_ipv6_literal`: private, pinned by
# `Reseau = "~1.7"` and canaried in test/http_internals_contract_tests.jl).

@inline _origin_lower(b::UInt8)::UInt8 = 0x41 <= b <= 0x5a ? b + 0x20 : b

# Whether `a` and `b` are equal under ASCII case folding (HTTP.jl's `_ascii_equal_fold`).
function _origin_equal_fold(a::String, b::String)::Bool
    ncodeunits(a) == ncodeunits(b) || return false
    @inbounds for i in 1:ncodeunits(a)
        _origin_lower(codeunit(a, i)) == _origin_lower(codeunit(b, i)) || return false
    end
    return true
end

# Whether bytes `lo:hi` of `bytes` spell `literal`, ASCII case folded.
function _origin_equal_fold_literal(bytes::Base.CodeUnits{UInt8, String}, lo::Int, hi::Int,
                                    literal::String)::Bool
    n = hi >= lo ? hi - lo + 1 : 0
    n == ncodeunits(literal) || return false
    @inbounds for j in 1:n
        _origin_lower(bytes[lo + j - 1]) == _origin_lower(codeunit(literal, j)) || return false
    end
    return true
end

function _origin_find(bytes::Base.CodeUnits{UInt8, String}, lo::Int, hi::Int, byte::UInt8)::Int
    @inbounds for i in lo:hi
        bytes[i] == byte && return i
    end
    return 0
end

function _origin_find_last(bytes::Base.CodeUnits{UInt8, String}, lo::Int, hi::Int, byte::UInt8)::Int
    @inbounds for i in hi:-1:lo
        bytes[i] == byte && return i
    end
    return 0
end

@inline _origin_hex(b::UInt8)::Bool = 0x30 <= b <= 0x39 || 0x41 <= b <= 0x46 || 0x61 <= b <= 0x66

# RFC 3986 unreserved: ALPHA / DIGIT / "-" / "." / "_" / "~".
@inline _origin_unreserved(b::UInt8)::Bool =
    (UInt8('A') <= b <= UInt8('Z')) || (UInt8('a') <= b <= UInt8('z')) ||
    (UInt8('0') <= b <= UInt8('9')) || b == UInt8('-') || b == UInt8('.') || b == UInt8('_') ||
    b == UInt8('~')

@inline _origin_sub_delim(b::UInt8)::Bool =
    b == UInt8('!') || b == UInt8('$') || b == UInt8('&') || b == UInt8('\'') || b == UInt8('(') ||
    b == UInt8(')') || b == UInt8('*') || b == UInt8('+') || b == UInt8(',') || b == UInt8(';') ||
    b == UInt8('=')

# RFC 3986 §3.2.1 userinfo, plus `@` and non-ASCII bytes, with well-formed percent escapes.
function _origin_userinfo_ok(bytes::Base.CodeUnits{UInt8, String}, lo::Int, hi::Int)::Bool
    i = lo
    while i <= hi
        b = @inbounds bytes[i]
        if b == UInt8('%')
            (i + 2 <= hi && _origin_hex(bytes[i + 1]) && _origin_hex(bytes[i + 2])) || return false
            i += 3
            continue
        end
        (b >= 0x80 || b == UInt8(':') || b == UInt8('@') || _origin_unreserved(b) || _origin_sub_delim(b)) ||
            return false
        i += 1
    end
    return true
end

# RFC 3986 §3.2.3: a port is decimal digits, and a connection needs 1–65535.
function _origin_port_ok(port::SubString{String})::Bool
    all(isdigit, port) || return false
    n = tryparse(Int, port)
    return n !== nothing && 1 <= n <= 65535
end

# RFC 3986 §3.2.2 IPv4address: four decimal octets without leading zeros.
function _origin_dotted_decimal_ipv4(host::SubString{String})::Bool
    parts = split(host, '.')
    length(parts) == 4 || return false
    return all(p -> 1 <= ncodeunits(p) <= 3 && all(isdigit, p) && (p == "0" || p[1] != '0') &&
        parse(Int, p) <= 255, parts)
end

# Whether the last label, ignoring one trailing dot, is decimal digits or `0x` hex: a host the
# WHATWG URL parser reads as an IPv4 address.
function _origin_ends_in_number(bytes::AbstractVector{UInt8})::Bool
    hi = lastindex(bytes)
    hi >= 1 && bytes[hi] == UInt8('.') && (hi -= 1)
    lo = hi
    while lo >= 1 && bytes[lo] != UInt8('.')
        lo -= 1
    end
    label = @view bytes[(lo + 1):hi]
    isempty(label) && return false
    all(b -> UInt8('0') <= b <= UInt8('9'), label) && return true
    return length(label) >= 2 && label[1] == UInt8('0') && (label[2] | 0x20) == UInt8('x') &&
        all(_origin_hex, @view label[3:end])
end

# A URL host as written: a bracketed IPv6 address (with an optional zone), or a reg-name of
# unreserved and sub-delim characters and non-ASCII bytes, never a non-dotted numeric IPv4 form.
function _origin_host_ok(host::SubString{String}, bracketed::Bool)::Bool
    bytes = codeunits(host)
    if bracketed
        zone = findfirst(==(UInt8('%')), bytes)
        stop = zone === nothing ? length(bytes) : zone - 1
        return stop > 0 &&
            all(b -> _origin_hex(b) || b == UInt8(':') || b == UInt8('.'), @view(bytes[1:stop])) &&
            Reseau.HostResolvers._parse_ipv6_literal(SubString(host, 1, stop)) !== nothing &&
            (zone === nothing || (zone < length(bytes) &&
                all(b -> _origin_unreserved(b) || b == UInt8('%'), @view(bytes[(zone + 1):end]))))
    end
    for b in bytes
        (b >= 0x80 || _origin_unreserved(b) || _origin_sub_delim(b)) || return false
    end
    return !(_origin_ends_in_number(bytes) && !_origin_dotted_decimal_ipv4(host))
end

"""
    _origin_address(origin) -> Union{Nothing, Tuple{Bool, String}}

An `Origin` value read as HTTP.jl's client reads an `http`/`https` URL: whether it is secure, and the
`host:port` it addresses, the scheme's default port filled in. `nothing` for anything that URL
parser refuses (another scheme, a missing or malformed host, userinfo or port).

The index arithmetic is HTTP.jl's, kept as it is: a range ends on a character's first byte
(`lastindex`, `prevind`), and `SubString` then takes that whole character. The delimiters scanned for
are ASCII, which no byte of a multi-byte character equals.
"""
function _origin_address(s::String)::Union{Nothing, Tuple{Bool, String}}
    bytes = codeunits(s)
    sep = findfirst("://", s)
    sep === nothing && return nothing
    scheme_last = prevind(s, first(sep))
    secure = if _origin_equal_fold_literal(bytes, firstindex(s), scheme_last, "http")
        false
    elseif _origin_equal_fold_literal(bytes, firstindex(s), scheme_last, "https")
        true
    else
        return nothing
    end
    rest_start = nextind(s, last(sep))
    rest_start > lastindex(s) && return nothing
    fragment = _origin_find(bytes, rest_start, lastindex(s), UInt8('#'))
    rest_last = fragment == 0 ? lastindex(s) : prevind(s, fragment)
    # The authority ends before the first `/` or `?`. A range whose first index is 0 is empty, as
    # HTTP.jl's `_TextRange`.
    stop = 0
    @inbounds for i in rest_start:rest_last
        if bytes[i] == UInt8('/') || bytes[i] == UInt8('?')
            stop = i
            break
        end
    end
    auth_first, auth_last = _origin_range(rest_start, stop == 0 ? rest_last : prevind(s, stop))
    if auth_first != 0
        at = _origin_find_last(bytes, auth_first, auth_last, UInt8('@'))
        if at != 0
            _origin_userinfo_ok(bytes, auth_first, at - 1) || return nothing
            auth_first, auth_last = _origin_range(nextind(s, at), auth_last)
        end
    end
    auth_first == 0 && return nothing
    host_first, host_last = auth_first, auth_last
    port_first = 0
    bracketed = @inbounds bytes[auth_first] == UInt8('[')
    if bracketed
        close_idx = _origin_find(bytes, auth_first, auth_last, UInt8(']'))
        close_idx == 0 && return nothing
        host_first, host_last = _origin_range(nextind(s, auth_first), prevind(s, close_idx))
        if close_idx < auth_last
            # Only `:port` may follow an IPv6 literal.
            @inbounds(bytes[close_idx + 1] == UInt8(':')) || return nothing
            port_first = close_idx + 2
        end
    else
        colon = _origin_find_last(bytes, auth_first, auth_last, UInt8(':'))
        if colon != 0
            host_first, host_last = _origin_range(auth_first, prevind(s, colon))
            port_first = colon + 1
        end
    end
    # An empty port (`host:`) means the scheme's default port (RFC 3986 §3.2.3).
    explicit_port = port_first != 0 && port_first <= auth_last
    explicit_port && !_origin_port_ok(SubString(s, port_first, auth_last)) && return nothing
    # RFC 9110 §4.2.1: an http(s) URI with an empty host is invalid.
    host_first == 0 && return nothing
    host = SubString(s, host_first, host_last)
    _origin_host_ok(host, bracketed) || return nothing
    address = explicit_port ? String(SubString(s, auth_first, auth_last)) :
        Reseau.HostResolvers.join_host_port(host, secure ? 443 : 80)
    return (secure, address)
end

# HTTP.jl's `_text_range`: `(lo, hi)`, or `(0, 0)`, the empty range, when `lo > hi`.
@inline _origin_range(lo::Int, hi::Int)::Tuple{Int, Int} = lo <= hi ? (lo, hi) : (0, 0)

# A Host value split into (host, port), `default_port` filled in when it names none. `nothing` if
# it cannot be read as host[:port] (HTTP.jl's `_split_host_with_default_port`).
function _origin_split_host(s::String, default_port::Int)::Union{Nothing, Tuple{String, String}}
    isempty(s) && return nothing
    explicit_port = if startswith(s, '[')
        close_idx = findfirst(==(']'), s)
        close_idx === nothing && return nothing
        close_idx < lastindex(s) && s[nextind(s, close_idx)] == ':'
    else
        occursin(':', s)
    end
    if explicit_port
        return try
            Reseau.HostResolvers.split_host_port(s)
        catch err
            err isa InterruptException && rethrow()
            nothing
        end
    end
    host = startswith(s, '[') ? s[nextind(s, firstindex(s)):prevind(s, lastindex(s))] : s
    return (host, string(default_port))
end

"""
    _origin_allowed_default(req, server_secure::Bool) -> Bool

The WebSocket upgrade's same-origin rule: `true` with no `Origin`, otherwise only when the Origin's
scheme matches the server's (`server_secure` for https/wss) and its host (ASCII case folded) and
port equal the request's `Host`, each scheme's default port filled in where one is omitted.
"""
function _origin_allowed_default(req::HTTP.Request, server_secure::Bool)::Bool
    origin = HTTP.header(req.headers, "Origin", nothing)
    origin === nothing && return true
    parsed = _origin_address(String(origin))
    parsed === nothing && return false
    secure, address = parsed
    # The Origin's scheme must match the server's transport.
    secure == server_secure || return false
    request_host = req.host === nothing ? HTTP.header(req.headers, "Host", nothing) : req.host
    request_host === nothing && return false
    origin_host, origin_port = Reseau.HostResolvers.split_host_port(address)
    server = _origin_split_host(String(request_host), server_secure ? 443 : 80)
    server === nothing && return false
    req_host, req_port = server
    return _origin_equal_fold(origin_host, req_host) && origin_port == req_port
end

# ── Has the client gone? (#466) ──────────────────────────────────────────────────────────────────
#
# Nothing reads the socket while a handler runs (HTTP.jl's server did not, and Nitro's loop does not:
# the request's body is read before the pipeline, #1021), so nothing would notice a client leave. So
# `cancel_reason(req)` asks the kernel, on the caller's own task, only when a handler asks:
#
#   recv(fd, 1 byte, MSG_PEEK) on the already non-blocking socket
#     0                          → the peer sent FIN                  → gone
#     ECONNRESET and friends     → the peer reset it                  → gone
#     EAGAIN                     → nothing to read, still connected   → here
#     > 0                        → a pipelined next request's bytes   → here (cannot see past them)
#
# Why it is safe beside the connection task:
#   - The whole request body is read before the middleware runs (`_h1_request!`), so the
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
# `SocketOps.recv_from!`, `SocketOps.last_error`, `SocketOps.MSG_PEEK` and `TCP.Conn.fd.pfd`.
#
# Nitro serves plaintext HTTP/1.1 only (#375), so the socket is the request's: no TLS record and no
# HTTP/2 stream shares it.
#
# The request's socket, until its response is written (#1021 step 3). After that the connection may
# already carry the next request, whose bytes or FIN are not this request's to report.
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

# The peer address bytes from what Reseau's `TCP.remote_addr` returns (`H1Conn`, h1conn.jl). That is
# declared as the abstract `Reseau.TCP.SocketAddr`, so `getfield(addr, :ip)` infers `Any`; the two `isa` arms narrow it to
# the concrete octet tuples of `SocketAddrV4`/`SocketAddrV6` without naming a Reseau type (a
# transitive dep that must not leak into `src/`), which keeps `_ipaddr_from_bytes` statically
# dispatched (nitro-core §7). Any other shape is a structural break, and raises.
function _socketaddr_ip(addr)::Union{IPv4, IPv6}
    ip = getfield(addr, :ip)
    ip isa NTuple{4, UInt8}  && return _ipaddr_from_bytes(ip)
    ip isa NTuple{16, UInt8} && return _ipaddr_from_bytes(ip)
    error("Nitro: unrecognized peer address $(typeof(addr)) — expected a 4- or 16-octet `ip`")
end

# The address recorded when the peer's cannot be read: it FAILS CLOSED to the unspecified address
# `0.0.0.0` (#404). The fallback used to be loopback, the single most trusted value there is:
# `trusted_proxies = [ip"127.0.0.1"]` is the configuration every `ExtractIP` example recommends, so an
# unreadable peer had `X-Forwarded-For` trusted from every client. No connection has `0.0.0.0` as its
# peer, and `ExtractIP`'s `_is_trusted` refuses an unspecified address whatever `trusted_proxies`
# says. Nitro's loop reads the peer off Reseau's accepted connection (`H1Conn`, h1conn.jl).
const _UNKNOWN_PEER = IPv4(0)

# The record of a streamed body with a declared length that failed (`_h1_stream_fixed!`, h1write.jl,
# #1021 step 4). A failed socket write (almost always the client going away) at debug level; a
# producer error or a length mismatch, a server-side defect, as a warning. Neither carries body bytes, the request target or the live exception (#613, #648). Called from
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

# Release a STREAMING response body, whether or not it was ever written: a bodyless response (a
# `HEAD`, a 1xx/204/304 status, #160, #671), a refusal, or a middleware that replaced the response
# would otherwise leak an open file descriptor or pin an `SSEStream`'s producer. The loop's write
# (`_h1_send!`) calls it in its `finally`, on the response lifecycle, where Go, Express and Django put it.
#
# `BytesBody` and `EmptyBody` are excluded by dispatch, and that exclusion is load-bearing: they are
# buffers rather than cursors, and `body_close!` on one sets `closed`, which would break a SHARED
# response's next send (nitro-core §4).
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
# budget. (After the response the loop's lingering close drains up to `Constants.H1_LINGER_BYTES`
# more, #1027.) A 413 used to hold its `max_concurrent_requests` slot for this whole wait, before
# authentication; it gives the slot back before the swallow now (#894, `_h1_request!`).
const _SWALLOW_TIMEOUT_NS = Int64(5_000_000_000)

# ...and how much to read at a time (#894). The swallow keeps nothing, but each read holds memory
# while it waits: this scratch. At `_STREAM_CHUNK_BYTES` (and the copy HTTP.jl's reader made on every
# read, before #1021) that was about 128 KiB per stalled refusal for up to five seconds.
# The `max_concurrent_requests` slot bounded how many refusals did that at once until #894 gave the
# 413's slot back before the swallow; since then only the connection count bounds them, as on a
# server with no cap. 16 KiB is HTTP.jl's after-response drain buffer: about 16 KiB per refusal,
# and 128 reads for a whole 2 MiB budget, which costs nothing measurable.
const _SWALLOW_READ_BYTES = 16 * 1024

# ── The WebSocket upgrade (#374, #1021 step 5) ─────────────────────────────────────────────────
#
# A route whose handler takes a `WebSocket` reaches `_upgrade_websocket!` from `select_handler`
# (src/handlers.jl), inside the middleware chain. Nitro answers the handshake itself and runs the
# handler on its own `WebSocket` (`src/websockets.jl`), over the request's `H1Conn`. The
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
# is HTTP.jl's rule, ported (`_origin_allowed_default`, #1049 step 2).
#
# A refused handshake is logged like the 413 and the capacity 503: one first-sighting warning and
# debug detail, never an application error with a backtrace.

# The connection a WebSocket takes over: the request's `H1Conn` (carried by its `_H1Peer` under
# `_H1_CONN_KEY`), or `nothing` (an `internalrequest`, which has no socket).
function _ws_transport(req::HTTP.Request)
    peer = get(req.context, _H1_CONN_KEY, nothing)
    peer isa _H1Peer && return peer.conn::H1Conn
    return nothing
end

# The scheme the Origin is compared against, as HTTP.jl's `server_secure`: a trusted proxy's report,
# else the transport's. Nitro's loop serves plain TCP only, so the transport's is always `false`.
function _ws_secure(req::HTTP.Request, transport)::Bool
    forwarded = get(req.context, Types.REQUEST_FORWARDED_PROTO_KEY, nothing)
    forwarded === nothing || return forwarded == "https"
    return false
end

# The head the handshake is checked against: the one the client sent, never the `req` a middleware
# may have rebuilt, so a rewritten `Origin` cannot widen what is admitted: the head `_h1_request!`
# built the request from, kept on the connection (`_ws_head_request`, src/core/h1server.jl).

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
# Fresh responses, and no `resp.close`, which would make the write replace `Connection: Upgrade` with
# `close`.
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
        origin_allowed = _origin_allowed_default(head, secure) ||
            (listed !== nothing && Types._origin_listed(listed, HTTP.header(head, "Origin", "")))
        status, bytes = _ws_handshake(head, origin_allowed)
        tcp = _ws_commit!(transport, status, bytes)
        # The connection is the WebSocket's now: what the handler returns reaches no client.
        req.context[Types.REQUEST_WS_TAKEN_KEY] = true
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
        # is the socket's loop, so the deadline is disarmed here.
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
# no end the server controls. A streamed `Res.file` has a length (`Res._servecontent` gives it one), and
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
    # Whether the loop buffered a body for this request (`_h1_request!`). Recorded where the body is
    # read, not inferred from the `req` the handler later sees, because that one may be a copy a
    # middleware rebuilt, while the connection still holds the original, and its body, to the end.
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

# `serve(handler_timeout = …)` (#661): the request's cancellation state, created before the
# middleware runs so `cancel_reason(req)` and `cancel_token(req)` find the deadline. Nothing else
# is written to the request, and no timer or task is started: a check compares the clock with
# `deadline_ns` (`_request_reason`).
#
# `peer` is what the disconnect probe asks: the request's `_H1Peer` (#1021 step 3).
function _arm_deadline!(req::HTTP.Request, peer::_H1Peer,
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
    # A WebSocket's handler returns when the socket closes, but its deadline was disarmed at the
    # 101 (`_ws_disarm_deadline!`), so `deadline` is `0` there.
    deadline != zero(UInt64) && now > deadline &&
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
