# ── Nitro's HTTP/1.1 connection: the response write (#1021 step 2) ─────────────────────────────
# Included into `module Core` by src/core.jl, after h1conn.jl. Reached from `_listen_h1`
# (h1server.jl), which `serve` runs since #1021 step 9.
#
# The non-consuming write (nitro-core §4) over `H1Conn`, through `Types.with_response`'s closed
# dispatch on the body type: the bytes of a `String`, a `Vector{UInt8}`, an `EmptyBody` or a
# `BytesBody` (`.data`, a `RangeBytes` view included) are read as they are, never through a body
# reader, and nothing is written to the response the pipeline returned, so a shared `const`
# response can be sent concurrently and again.
#
# The head is HTTP.jl 2.16's, for the same response and request, as `serve` wrote it through HTTP.jl's
# server stream until #1021 step 9 (`_server_stream_write_mode`, `_write_server_stream_head!`,
# `_suppressed_body_content_length!`, `_response_reason_phrase`, `_normalize_outgoing_headers!`,
# src/http_server_streams.jl and src/http1.jl, MIT, notice in LICENSE.md), plus what Nitro's own
# `_send_response!` did to a `HEAD`'s head. The differential test (test/h1server_tests.jl) holds the
# bytes to HTTP.jl's server, kept as a test-only oracle. HTTP.jl writes no `Date` and no `Server` header,
# so neither does this.

using .Util: _h1_eq_fold, _h1_has_token, _h1_content_length, _h1_canonical_key, _H1_FORBIDDEN_TRAILERS

# What the write needs to know about the request it answers, read from the parsed head, not from
# the request the pipeline saw: a middleware that rewrites `req.method` must not change whether the
# body is sent, as HTTP.jl keys its own suppression on the head (`stream.message.method`).
struct _H1Request
    is_head::Bool
    http10::Bool
    close::Bool       # the request ends the connection: HTTP/1.0 without keep-alive, or `Connection: close`
end
_H1Request(head::HTTP1Head) = _H1Request(head.method == "HEAD", head.major == 0x01 && head.minor == 0x00, head.close)

# ── Bytes into the head buffer ──────────────────────────────────────────────────────────────────

@inline _h1_append!(out::Vector{UInt8}, s::String) = (append!(out, codeunits(s)); nothing)

function _h1_append_int!(out::Vector{UInt8}, n::Int)::Nothing
    n < 0 && (push!(out, UInt8('-')); n = -n)
    n == 0 && (push!(out, UInt8('0')); return nothing)
    start = length(out) + 1
    while n > 0
        push!(out, UInt8('0') + UInt8(n % 10))
        n ÷= 10
    end
    reverse!(out, start, length(out))
    return nothing
end

# ── HTTP.jl's response rules, ported ────────────────────────────────────────────────────────────

# `_status_text`: the reason phrase for a status the response gives none for.
function _h1_status_text(status::Int)::String
    status == 100 && return "Continue"
    status == 101 && return "Switching Protocols"
    status == 102 && return "Processing"
    status == 103 && return "Early Hints"
    status == 200 && return "OK"
    status == 201 && return "Created"
    status == 202 && return "Accepted"
    status == 203 && return "Non-Authoritative Information"
    status == 204 && return "No Content"
    status == 205 && return "Reset Content"
    status == 206 && return "Partial Content"
    status == 207 && return "Multi-Status"
    status == 208 && return "Already Reported"
    status == 226 && return "IM Used"
    status == 300 && return "Multiple Choices"
    status == 301 && return "Moved Permanently"
    status == 302 && return "Found"
    status == 303 && return "See Other"
    status == 304 && return "Not Modified"
    status == 305 && return "Use Proxy"
    status == 307 && return "Temporary Redirect"
    status == 308 && return "Permanent Redirect"
    status == 400 && return "Bad Request"
    status == 401 && return "Unauthorized"
    status == 402 && return "Payment Required"
    status == 403 && return "Forbidden"
    status == 404 && return "Not Found"
    status == 405 && return "Method Not Allowed"
    status == 406 && return "Not Acceptable"
    status == 407 && return "Proxy Authentication Required"
    status == 408 && return "Request Timeout"
    status == 409 && return "Conflict"
    status == 410 && return "Gone"
    status == 411 && return "Length Required"
    status == 412 && return "Precondition Failed"
    status == 413 && return "Content Too Large"
    status == 414 && return "URI Too Long"
    status == 415 && return "Unsupported Media Type"
    status == 416 && return "Range Not Satisfiable"
    status == 417 && return "Expectation Failed"
    status == 418 && return "I'm a teapot"
    status == 421 && return "Misdirected Request"
    status == 422 && return "Unprocessable Entity"
    status == 423 && return "Locked"
    status == 424 && return "Failed Dependency"
    status == 425 && return "Too Early"
    status == 426 && return "Upgrade Required"
    status == 428 && return "Precondition Required"
    status == 429 && return "Too Many Requests"
    status == 431 && return "Request Header Fields Too Large"
    status == 451 && return "Unavailable For Legal Reasons"
    status == 500 && return "Internal Server Error"
    status == 501 && return "Not Implemented"
    status == 502 && return "Bad Gateway"
    status == 503 && return "Service Unavailable"
    status == 504 && return "Gateway Timeout"
    status == 505 && return "HTTP Version Not Supported"
    status == 506 && return "Variant Also Negotiates"
    status == 507 && return "Insufficient Storage"
    status == 508 && return "Loop Detected"
    status == 510 && return "Not Extended"
    status == 511 && return "Network Authentication Required"
    return ""
end

# `_body_allowed_for_status`: 1xx, 204 and 304 carry no body.
@inline _h1_body_allowed(status::Int)::Bool = !(100 <= status < 200 || status == 204 || status == 304)

function _h1_has_ctl(s::String)::Bool
    for b in codeunits(s)
        (b < 0x20 || b == 0x7f) && return true
    end
    return false
end

# `_valid_header_field_name`: a token.
function _h1_valid_name(name::String)::Bool
    isempty(name) && return false
    for b in codeunits(name)
        (0x30 <= b <= 0x39 || 0x41 <= b <= 0x5a || 0x61 <= b <= 0x7a ||
         b == 0x21 || b == 0x23 || b == 0x24 || b == 0x25 || b == 0x26 || b == 0x27 ||
         b == 0x2a || b == 0x2b || b == 0x2d || b == 0x2e || b == 0x5e || b == 0x5f ||
         b == 0x60 || b == 0x7c || b == 0x7e) || return false
    end
    return true
end

# `_normalize_header_field_value`, writing into `out`: a CR or LF becomes a space, the value is
# trimmed of SP and HTAB, and any other control byte refuses the value (`false`, nothing written).
function _h1_append_value!(out::Vector{UInt8}, value::String)::Bool
    u = codeunits(value)
    for b in u
        (b == 0x0d || b == 0x0a) && continue
        ((b < 0x20 || b == 0x7f) && b != 0x09) && return false
    end
    lo, hi = 1, length(u)
    while lo <= hi && (u[lo] == 0x20 || u[lo] == 0x09 || u[lo] == 0x0d || u[lo] == 0x0a); lo += 1; end
    while hi >= lo && (u[hi] == 0x20 || u[hi] == 0x09 || u[hi] == 0x0d || u[hi] == 0x0a); hi -= 1; end
    for i in lo:hi
        b = u[i]
        push!(out, (b == 0x0d || b == 0x0a) ? 0x20 : b)
    end
    return true
end

# `_valid_trailer_header_name`: a token, and in canonical form neither an `If-*` field nor one of
# the fields a trailer must not carry (framing, routing, authentication, ...).
function _h1_valid_trailer_name(name::String)::Bool
    _h1_valid_name(name) || return false
    canon = _h1_canonical_key(Vector{UInt8}(codeunits(name)), 1, ncodeunits(name))
    return !(startswith(canon, "If-") || canon in _H1_FORBIDDEN_TRAILERS)
end

# `_validate_declared_trailer_headers!`: every name a `Trailer` header lists is a valid trailer name.
# Checked in every mode, as HTTP.jl checks it with the other outgoing headers.
function _h1_declared_trailers_ok(headers::HTTP.Headers)::Bool
    for (k, v) in headers
        _h1_eq_fold(k, "Trailer") || continue
        for item in eachsplit(v, ',')
            name = _h1_trim(String(item))
            (isempty(name) || !_h1_valid_trailer_name(name)) && return false
        end
    end
    return true
end

# `headercontains(headers, name, token)`, without allocating.
function _h1_header_has_token(headers::HTTP.Headers, name::String, tok::String)::Bool
    for (k, v) in headers
        _h1_eq_fold(k, name) && _h1_has_token(v, tok) && return true
    end
    return false
end

function _h1_has_header(headers::HTTP.Headers, name::String)::Bool
    for (k, _) in headers
        _h1_eq_fold(k, name) && return true
    end
    return false
end

# `_parse_content_length` on a response's own `Content-Length`: `-1` when absent, `-2` when it is
# not a length or two of them disagree, which HTTP.jl refuses (a 500).
function _h1_response_content_length(headers::HTTP.Headers)::Int64
    n = Int64(-1)
    for (k, v) in headers
        _h1_eq_fold(k, "Content-Length") || continue
        m = _h1_content_length(_h1_trim(v))
        m < 0 && return Int64(-2)
        n >= 0 && n != m && return Int64(-2)
        n = m
    end
    return n
end

function _h1_trim(s::String)::String
    u = codeunits(s)
    lo, hi = 1, length(u)
    while lo <= hi && (u[lo] == 0x20 || u[lo] == 0x09); lo += 1; end
    while hi >= lo && (u[hi] == 0x20 || u[hi] == 0x09); hi -= 1; end
    return (lo == 1 && hi == length(u)) ? s : String(u[lo:hi])
end

# The response's framing, `_server_stream_write_mode`'s four modes.
# The most one write hands Reseau for a body (#1021 step 2). On Windows Reseau gives a rooted buffer
# to one overlapped `WSASend`, and Winsock accepts a stream send of any size whole while the socket
# holds fewer than `SO_SNDBUF` unsent bytes: a 64 MiB body to a client that stopped reading returned
# in about 30 ms on windows-latest, so the write never waited and `write_timeout` had nothing to
# end. Go's `FD.Write` does the same. Sent in pieces of at most this, a write to a stalled client
# waits once the socket buffer is full, and the deadline ends it (`DeadlineExceededError` at the
# deadline, Reseau's IOCP cancel path, measured on a fork of Reseau). 1 MiB pieces kept loopback
# throughput at the level of one send there; 64 KiB pieces cost 25–50%. The deadline is still one
# per response, armed before the head (`_h1_write_deadline!`), so `write_timeout` keeps the meaning
# `serve` documents: it bounds the whole of an in-memory body.
const _H1_WRITE_PIECE_BYTES = 1024 * 1024

const _H1_NONE = 0x00       # no body: a HEAD, or a 1xx/204/304 status
const _H1_FIXED = 0x01      # `Content-Length`
const _H1_CHUNKED = 0x02
const _H1_IDENTITY = 0x03   # HTTP/1.0 with no length: the body ends at the close

# ── The write ───────────────────────────────────────────────────────────────────────────────────

"""
    _h1_send!(produced, conn, rq, opts) -> Bool

Write `produced` (the pipeline's value at a concrete body type, through `Types.with_response`, or
`nothing` when it returned no response, answered `200` as the HTTP.jl-era `stream_handler` answered it) to the
connection, on the request's task. Returns whether the connection stays open.

An in-memory body (`String`, `Vector{UInt8}`, `EmptyBody`, `BytesBody`) is written from its bytes,
under one write deadline. Any other `HTTP.AbstractBody` is streamed (#1021 step 4): a streamed file
(`StreamedFileBody`), an `SSEStream`, and under the JIT a body outside `with_response`'s list, which
it reaches through its one dynamic call, as the HTTP.jl-era path did (`_h1_send_streamed!`).
"""
function _h1_send!(produced::Union{Nothing, HTTP.Response}, conn::H1Conn, rq::_H1Request, opts::H1Options)::Bool
    try
        resp = produced === nothing ? HTTP.Response(200) : produced
        body = resp.body
        if body isa String
            return _h1_send_bytes!(conn, resp, codeunits(body), rq, opts)
        elseif body isa Vector{UInt8}
            return _h1_send_bytes!(conn, resp, body, rq, opts)
        elseif body isa HTTP.EmptyBody
            return _h1_send_bytes!(conn, resp, _H1_NO_BYTES, rq, opts)
        elseif body isa HTTP.BytesBody
            return _h1_send_bytes!(conn, resp, body.data, rq, opts)
        elseif body isa HTTP.AbstractBody
            return _h1_send_streamed!(conn, resp, body, rq, opts)
        end
        # Not a body HTTP.jl's `Response` can carry: `serve` cannot write it either.
        @error "Nitro: this connection loop cannot write this response body" body_type = string(nameof(typeof(body)))
        _h1_write_error!(conn, 500)
        return false
    finally
        # Idempotent, and a no-op for the buffered bodies (nitro-core §4): never `body_close!` a
        # `BytesBody`/`EmptyBody`, which would fail the next send of a shared response.
        produced === nothing || _release_response_body!(produced.body)
    end
end

const _H1_NO_BYTES = UInt8[]

function _h1_send_bytes!(conn::H1Conn, resp::HTTP.Response, bytes::AbstractVector{UInt8}, rq::_H1Request,
                         opts::H1Options)::Bool
    _h1_write_deadline!(conn, opts.timeouts)
    keep = _h1_write_response!(conn, resp, bytes, rq)
    return keep
end

# The framing `_h1_build_head!` chose for a response: its mode (`_H1_NONE`, `_H1_FIXED`,
# `_H1_CHUNKED`, `_H1_IDENTITY`, or `_H1_REFUSED` when the response could not be sent and `500` was
# answered in its place), whether the connection closes after it, the length a FIXED body must have,
# and a chunked body's trailer lines.
struct _H1Framing
    mode::UInt8
    close::Bool
    content_length::Int64
    trailers::Vector{UInt8}
end
const _H1_REFUSED = 0xff
const _H1_REFUSED_FRAMING = _H1Framing(_H1_REFUSED, true, Int64(-1), UInt8[])

"""
    _h1_build_head!(conn, resp, rq, nbytes) -> _H1Framing

Build `resp`'s head into `conn.out`, HTTP.jl's framing for that response and request, ending with
the empty line, and return the framing. `nbytes` is the length of an in-memory body, or `-1` for a
streamed one, whose length is checked as it is written (`_h1_stream_fixed!`). A response HTTP.jl
would refuse to send (a status outside 100–999, a control byte in the reason or a header, an
invalid header name, an in-memory body whose length is not its `Content-Length`) is answered `500`
and closes the connection, as it does: `_H1_REFUSED_FRAMING`.
"""
function _h1_build_head!(conn::H1Conn, resp::HTTP.Response, rq::_H1Request, nbytes::Int)::_H1Framing
    status = resp.status
    headers = resp.headers
    if !(100 <= status <= 999)
        _h1_write_error!(conn, 500)
        return _H1_REFUSED_FRAMING
    end
    reason = isempty(resp.reason) ? _h1_status_text(status) : resp.reason
    if _h1_has_ctl(reason)
        _h1_write_error!(conn, 500)
        return _H1_REFUSED_FRAMING
    end
    status_allows = _h1_body_allowed(status)
    # A `HEAD` gets the `Content-Length` its `GET` would (`_with_head_content_length`), and HTTP.jl
    # is kept from setting one from `content_length`, which `_send_response!` sets to `-1`.
    content_length = rq.is_head ? Int64(-1) : resp.content_length
    head_length = Int64(-1)
    if rq.is_head && resp.content_length > 0 && status >= 200 && status != 204 && status != 304 &&
       !_h1_has_header(headers, "Content-Length")
        head_length = resp.content_length
    end
    resp_http10 = resp.proto_major == 0x01 && resp.proto_minor == 0x00
    http10 = rq.http10 || resp_http10
    has_cl = _h1_has_header(headers, "Content-Length")
    mode = if !status_allows || rq.is_head
        _H1_NONE
    elseif !http10 && _h1_header_has_token(headers, "Transfer-Encoding", "chunked")
        _H1_CHUNKED
    elseif has_cl || content_length >= 0
        _H1_FIXED
    elseif http10
        _H1_IDENTITY
    else
        _H1_CHUNKED
    end
    if mode == _H1_FIXED && content_length < 0
        content_length = _h1_response_content_length(headers)
        if content_length < 0
            _h1_write_error!(conn, 500)
            return _H1_REFUSED_FRAMING
        end
    end
    # A FIXED body must be exactly its length: HTTP.jl fails `closewrite` otherwise, and its error
    # path answers 500, since the head was held with the body and not sent.
    if !_h1_declared_trailers_ok(headers)
        _h1_write_error!(conn, 500)
        return _H1_REFUSED_FRAMING
    end
    if mode == _H1_FIXED && nbytes >= 0 && nbytes != content_length
        @error "Nitro: response body length does not match its Content-Length" status content_length body_bytes = nbytes
        _h1_write_error!(conn, 500)
        return _H1_REFUSED_FRAMING
    end
    # `_should_close_connection` on the response's own headers and version, after the mode, which
    # closes an HTTP/1.0 response sent without a length.
    resp_close = resp.close || mode == _H1_IDENTITY ||
                 (resp_http10 ? !_h1_header_has_token(headers, "Connection", "keep-alive") :
                                _h1_header_has_token(headers, "Connection", "close"))

    out = conn.out
    empty!(out)
    _h1_append!(out, resp_http10 ? "HTTP/1.0 " : "HTTP/1.1 ")
    _h1_append_int!(out, status)
    push!(out, UInt8(' '))
    _h1_append!(out, reason)
    _h1_append!(out, "\r\n")
    # The headers in order. Where HTTP.jl `setheader`s a framing header, the value replaces the first
    # one in place and drops the rest; where it removes one, it is dropped.
    wrote_connection = false
    wrote_length = false
    wrote_te = false
    for (k, v) in headers
        if _h1_eq_fold(k, "Connection")
            if resp_close
                # `setheader` writes its own spelling of the name in place of the response's.
                wrote_connection && continue
                _h1_append!(out, "Connection: close\r\n")
                wrote_connection = true
                continue
            end
        elseif _h1_eq_fold(k, "Content-Length")
            if mode == _H1_FIXED
                wrote_length && continue
                _h1_append!(out, "Content-Length: ")
                _h1_append_int!(out, Int(content_length))
                _h1_append!(out, "\r\n")
                wrote_length = true
                continue
            elseif mode == _H1_NONE
                # `_suppressed_body_content_length!`: kept for a HEAD and a 304, dropped for 1xx/204.
                (status_allows || status == 304) || continue
            else
                continue
            end
        elseif _h1_eq_fold(k, "Transfer-Encoding")
            if mode == _H1_CHUNKED
                wrote_te && continue
                _h1_append!(out, "Transfer-Encoding: chunked\r\n")
                wrote_te = true
            end
            continue
        end
        if !_h1_valid_name(k)
            _h1_write_error!(conn, 500)
            return _H1_REFUSED_FRAMING
        end
        _h1_append!(out, k)
        _h1_append!(out, ": ")
        if !_h1_append_value!(out, v)
            _h1_write_error!(conn, 500)
            return _H1_REFUSED_FRAMING
        end
        _h1_append!(out, "\r\n")
    end
    # A HEAD's `Content-Length` is in the response's headers on `serve`'s path
    # (`_with_head_content_length`) before HTTP.jl appends its `Connection: close`.
    if head_length >= 0
        _h1_append!(out, "Content-Length: ")
        _h1_append_int!(out, Int(head_length))
        _h1_append!(out, "\r\n")
    end
    resp_close && !wrote_connection && _h1_append!(out, "Connection: close\r\n")
    if mode == _H1_FIXED && !wrote_length
        _h1_append!(out, "Content-Length: ")
        _h1_append_int!(out, Int(content_length))
        _h1_append!(out, "\r\n")
    elseif mode == _H1_CHUNKED && !wrote_te
        _h1_append!(out, "Transfer-Encoding: chunked\r\n")
    end
    # A chunked body's trailers (`_prepare_trailer_header!`): validated before anything is written,
    # and named in a `Trailer` header unless the response gives one.
    trailer_bytes = _H1_NO_BYTES
    if mode == _H1_CHUNKED && !isempty(resp.trailers)
        trailer_bytes = UInt8[]
        for (k, v) in resp.trailers
            if !_h1_valid_trailer_name(k)
                _h1_write_error!(conn, 500)
                return _H1_REFUSED_FRAMING
            end
            _h1_append!(trailer_bytes, k)
            _h1_append!(trailer_bytes, ": ")
            if !_h1_append_value!(trailer_bytes, v)
                _h1_write_error!(conn, 500)
                return _H1_REFUSED_FRAMING
            end
            _h1_append!(trailer_bytes, "\r\n")
        end
        if !_h1_has_header(headers, "Trailer")
            # `header_keys`: each name once, in order.
            _h1_append!(out, "Trailer: ")
            listed = String[]
            for (k, _) in resp.trailers
                any(l -> _h1_eq_fold(l, k), listed) && continue
                isempty(listed) || _h1_append!(out, ", ")
                _h1_append!(out, k)
                push!(listed, k)
            end
            _h1_append!(out, "\r\n")
        end
    end
    _h1_append!(out, "\r\n")
    return _H1Framing(mode, resp_close, content_length, trailer_bytes)
end

"""
    _h1_write_response!(conn, resp, bytes, rq) -> Bool

Write `resp` with the in-memory body `bytes`: the head (`_h1_build_head!`), then the body in its
framing, a small one coalesced with the head. Returns whether the connection stays open; a response
that could not be sent was answered `500`, and closes it.
"""
function _h1_write_response!(conn::H1Conn, resp::HTTP.Response, bytes::AbstractVector{UInt8}, rq::_H1Request)::Bool
    framing = _h1_build_head!(conn, resp, rq, length(bytes))
    mode = framing.mode
    mode == _H1_REFUSED && return false
    out = conn.out
    tcp = conn.tcp
    n = length(bytes)
    if mode == _H1_NONE
        write(tcp, out)
    elseif mode == _H1_CHUNKED
        if n > 0
            _h1_append!(out, string(n; base = 16))
            _h1_append!(out, "\r\n")
            if n <= _H1_COALESCE_BYTES
                append!(out, bytes)
            else
                write(tcp, out)
                _h1_write_body!(tcp, bytes)
                empty!(out)
            end
            _h1_append!(out, "\r\n")
        end
        _h1_append!(out, "0\r\n")
        append!(out, framing.trailers)
        _h1_append!(out, "\r\n")
        write(tcp, out)
    elseif n <= _H1_COALESCE_BYTES
        append!(out, bytes)
        write(tcp, out)
    else
        write(tcp, out)
        _h1_write_body!(tcp, bytes)
    end
    return !(rq.close || framing.close)
end

# A body's bytes, in pieces of at most `_H1_WRITE_PIECE_BYTES`, each a rooted write of a slice of
# the body's own memory (`_write_rooted!`, what Reseau's `write` calls with the whole buffer), so no
# piece is copied. The root is the object that owns the memory and keeps it alive while Windows'
# overlapped send holds the pointer.
function _h1_write_body!(tcp::Reseau.TCP.Conn, bytes::AbstractVector{UInt8})::Nothing
    if length(bytes) <= _H1_WRITE_PIECE_BYTES
        write(tcp, bytes)
    elseif bytes isa Base.CodeUnits{UInt8, String}
        _h1_write_pieces!(tcp, bytes.s, pointer(bytes.s), length(bytes))
    elseif bytes isa Vector{UInt8}
        _h1_write_pieces!(tcp, bytes, pointer(bytes), length(bytes))
    elseif bytes isa Types.RangeBytes
        _h1_write_pieces!(tcp, bytes, pointer(bytes), length(bytes))
    else
        data = Vector{UInt8}(bytes)
        _h1_write_pieces!(tcp, data, pointer(data), length(data))
    end
    return nothing
end

function _h1_write_pieces!(tcp::Reseau.TCP.Conn, root, ptr::Ptr{UInt8}, n::Int)::Nothing
    GC.@preserve root begin
        off = 0
        while off < n
            k = min(n - off, _H1_WRITE_PIECE_BYTES)
            _H1_TCP._write_rooted!(tcp, ptr + off, k, root)
            off += k
        end
    end
    return nothing
end

# ── Streamed bodies (#1021 step 4) ──────────────────────────────────────────────────────────────
#
# `serve`'s `_write_response_body!` and `_write_fixed_body!` (src/core/transport.jl), over the
# loop's connection, with HTTP.jl 2.16's framing for them (`_server_startwrite!`,
# `_write_buffered_fixed_head!`, src/http_server_streams.jl, MIT, notice in LICENSE.md):
#
# - the first chunk is read before anything is written, so a body that fails at once is answered
#   with a clean `500`, and the head's timing is where serve's first `write` puts it: an SSE head
#   reaches the wire with the first event (its first read blocks until one arrives);
# - a body with a declared length is FIXED, held to it, with HTTP.jl's 4 KiB hold: the head goes
#   with the first 4 KiB of body, or alone once the body passes 4 KiB, then each chunk;
# - any other is CHUNKED (one frame per read: an SSE stream's frame holds whatever events were
#   buffered, up to 64 KiB) or, for HTTP/1.0, IDENTITY with a close;
# - a HEAD or a 1xx/204/304 status gets the head only, and the body is never read (#160, #671): an
#   SSE stream would be drained for ever. `_h1_send!`'s `finally` releases it, which ends a producer.
#
# `write_timeout` is armed before EVERY socket write here, so it bounds each 64 KiB chunk of a file
# and each drained SSE read, as `serve` documents (HTTP.jl's `_write_server_stream_bytes!` re-arms it
# per write). An in-memory body keeps its one deadline per response (`_h1_send_bytes!`, #1024).
# A chunk is at most `_STREAM_CHUNK_BYTES` (64 KiB), below the 1 MiB write piece, so each is one
# write that waits once the socket buffer is full, on Windows too.

"""
    _h1_send_streamed!(conn, resp, body, rq, opts) -> Bool

Write `resp`, whose body is streamed, as HTTP.jl-era `_send_response!` wrote it (see above). Returns
whether the connection stays open. A failure before the head is on the wire is answered `500`, and a
failure after it closes the connection with no second status, which is how the client learns the
body is truncated. Each failure is logged once, as `serve` logged it on HTTP.jl: a FIXED body's by
`_streamed_body_failed`, any other body's as `_report_escaped!`'s record with `head_sent`, and a peer
that left or a passed write deadline not at all.
"""
function _h1_send_streamed!(conn::H1Conn, resp::HTTP.Response, body::B, rq::_H1Request,
                            opts::H1Options)::Bool where {B<:HTTP.AbstractBody}
    t = opts.timeouts
    if rq.is_head || !_h1_body_allowed(resp.status)
        _h1_write_deadline!(conn, t)
        return _h1_write_response!(conn, resp, _H1_NO_BYTES, rq)
    end
    buffer = Vector{UInt8}(undef, _STREAM_CHUNK_BYTES)
    head_sent = false
    writing = false
    try
        n = HTTP.body_read!(body, buffer)::Int
        framing = _h1_build_head!(conn, resp, rq, -1)
        mode = framing.mode
        mode == _H1_REFUSED && return false
        mode == _H1_FIXED && return _h1_stream_fixed!(conn, body, buffer, n, framing, rq, t)
        tcp = conn.tcp
        out = conn.out
        if mode == _H1_IDENTITY
            writing = true
            _h1_write_deadline!(conn, t)
            write(tcp, out)
            writing = false
            head_sent = true
            while n > 0
                writing = true
                _h1_write_deadline!(conn, t)
                write(tcp, n == length(buffer) ? buffer : view(buffer, 1:n))
                writing = false
                n = HTTP.body_read!(body, buffer)::Int
            end
            return false
        end
        # CHUNKED: one frame per read. The head goes with the first frame when it is small, as the
        # in-memory chunked body does; the bytes on the wire are serve's either way.
        if n > _H1_COALESCE_BYTES
            writing = true
            _h1_write_deadline!(conn, t)
            write(tcp, out)
            writing = false
            head_sent = true
            empty!(out)
        end
        while n > 0
            _h1_append!(out, string(n; base = 16))
            _h1_append!(out, "\r\n")
            append!(out, view(buffer, 1:n))
            _h1_append!(out, "\r\n")
            writing = true
            _h1_write_deadline!(conn, t)
            write(tcp, out)
            writing = false
            head_sent = true
            empty!(out)
            n = HTTP.body_read!(body, buffer)::Int
        end
        _h1_append!(out, "0\r\n")
        append!(out, framing.trailers)
        _h1_append!(out, "\r\n")
        writing = true
        _h1_write_deadline!(conn, t)
        write(tcp, out)
        writing = false
        return !(rq.close || framing.close)
    catch err
        err isa InterruptException && rethrow()
        if writing
            # The socket failed: a peer that left sends nothing more, and neither it nor a passed
            # write deadline is logged, as under HTTP.jl's server (before #1021 step 9).
            gone = _h1_peer_gone(err)
            gone && (conn.quiet_close = true)
            (gone || _h1_timed_out(err)) || _h1_report_escaped(err, head_sent)
        else
            # The body failed. Nothing on the wire yet: the clean `500` serve answers. Logged once,
            # as the HTTP.jl-era `_report_escaped!` logged it, with whether the head was sent.
            head_sent || _h1_write_error!(conn, 500)
            _h1_report_escaped(err, head_sent)
        end
        return false
    end
end

"""
    _h1_stream_fixed!(conn, body, buffer, n, framing, rq, t) -> Bool

A streamed body with a declared length, `serve`'s `_write_fixed_body!` over the loop's connection:
`buffer[1:n]` is the first chunk, already read, and the head is in `conn.out`. Each chunk is checked
against the length BEFORE it is written, a short body is refused at its end, and a mismatch already
certain from the first read is refused before anything is written. HTTP.jl's 4 KiB hold: while the
body written so far is 4 KiB or less it is held after the head, so a small body goes out with its
head in one write, and a failure inside the first 4 KiB is still answered `500`; past 4 KiB the head
and what was held go out, then each chunk as it is read. Every failure is logged by
`_streamed_body_failed` (as serve logs it) and closes the connection.
"""
function _h1_stream_fixed!(conn::H1Conn, body::B, buffer::Vector{UInt8}, n::Int, framing::_H1Framing,
                           rq::_H1Request, t::H1Timeouts)::Bool where {B<:HTTP.AbstractBody}
    declared = framing.content_length
    tcp = conn.tcp
    out = conn.out
    written = Int64(0)
    held = true
    writing = false
    try
        (n > declared || (n == 0 && declared > 0)) &&
            error("streamed response body does not match its Content-Length")
        while n > 0
            written + n > declared && error("streamed response body exceeded its Content-Length")
            if held && written + n <= _H1_COALESCE_BYTES
                append!(out, view(buffer, 1:n))
            else
                if held
                    writing = true
                    _h1_write_deadline!(conn, t)
                    write(tcp, out)
                    writing = false
                    held = false
                end
                writing = true
                _h1_write_deadline!(conn, t)
                write(tcp, n == length(buffer) ? buffer : view(buffer, 1:n))
                writing = false
            end
            written += n
            n = HTTP.body_read!(body, buffer)::Int
        end
        written == declared || error("streamed response body ended short of its Content-Length")
        if held
            writing = true
            _h1_write_deadline!(conn, t)
            write(tcp, out)
            writing = false
        end
    catch err
        err isa InterruptException && rethrow()
        _streamed_body_failed(err, writing, written, declared, !held)
        if writing
            _h1_peer_gone(err) && (conn.quiet_close = true)
        elseif held
            # The head was held, not sent: the clean `500` HTTP.jl's loop answers.
            _h1_write_error!(conn, 500)
        end
        return false
    end
    return !(rq.close || framing.close)
end
