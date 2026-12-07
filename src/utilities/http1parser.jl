# Included into `Util`: Nitro's HTTP/1.1 request parser (#1021 step 1, stage 2 of #964). Pure
# functions over bytes: no IO, no socket, no task. It is not wired into `serve` yet; #1021 step 2's
# connection loop is its first caller, and until then it is reached from the tests and `bench/`.
#
# Two pieces, both incremental, because the connection loop feeds a buffer that grows as bytes
# arrive:
#   - `parse_request_head!` reads a request line and header section, resuming where its
#     `HTTP1HeadScanner` stopped. It answers an `HTTP1Head` (complete), `HTTP1Incomplete` (needs
#     more bytes) or an `HTTP1Refused` (a typed refusal: a status and a reason, never input text).
#     Each line is judged when its LF arrives, or as soon as it passes its length limit, so feeding
#     a byte at a time costs no more than feeding the whole head.
#   - `decode_chunked!` is the chunked body's state machine: fed bytes, it appends the data to an
#     output vector and resumes on the next call; `chunked_done` says when the trailers have ended.
# The head feeds `_transport_request` (src/core/transport.jl): method, target, `HTTP.Headers`,
# host, version, keep-alive, and the framing, which the caller applies (`max_body_bytes` is the
# server's, not the parser's).
#
# HTTP.jl stays the reference. The checks are ported from HTTP 2.16.0's request reader
# (`read_request`, `_parse_request_line`, `_validate_request_target!`, `_parse_http_version`,
# `_read_headers`, `_valid_header_field_name`, `_normalize_header_field_value`,
# `canonical_header_key`, `_fold_received_fields!` with `_h1_separate_field`,
# `_parse_transfer_encoding!`, `_parse_content_length`, `_validate_request_host!`,
# `_valid_host_header`, `_should_close_connection`, `_parse_chunk_size`, `_read_next_chunk!`,
# `_validate_incoming_trailers!`, and its server's version and `Expect` checks), with its limits as
# the defaults. Where the port departs from HTTP.jl it does so for the strict policy of the
# conformance corpora (ambiguous framing is refused, never resolved), and a comment names the
# corpus case. test/http1_conformance_tests.jl holds both corpora and the differential test against
# HTTP.jl; test/http1_parser_tests.jl the incremental, type and allocation checks. HTTP.jl is
# MIT-licensed: Copyright (c) 2026: https://github.com/JuliaWeb/HTTP.jl/graphs/contributors. The
# notice is reproduced in LICENSE.md.

using HTTP
using ..Constants: HTTP1_MAX_LINE_BYTES, HTTP1_MAX_HEADER_BYTES, HTTP1_MAX_HEADER_COUNT,
    HTTP1_MAX_CHUNK_LINE_BYTES, HTTP1_MAX_TRAILER_BYTES

const _H1_CR = 0x0d
const _H1_LF = 0x0a
const _H1_SP = 0x20
const _H1_HTAB = 0x09

# Bytes scanned between GC safepoints: the scans allocate nothing, so they reach none on their own.
const _H1_SCAN_WINDOW = 1 << 16

# ── Settings, results, refusals ─────────────────────────────────────────────────────────────────

"""
    HTTP1Limits(; max_line_bytes, max_header_bytes, max_header_count, max_chunk_line_bytes,
                  max_trailer_bytes)

The parser's limits, every one an `Int` in bytes or lines, with HTTP.jl 2.16's defaults
(`src/constants.jl`):
- `max_line_bytes`: one line, its CRLF included. Over it the request line is a `414`, a header or
  trailer line a `431`;
- `max_header_bytes`: the header section's lines, the empty line that ends it included and the
  request line not; over it, `431`;
- `max_header_count`: header lines, and separately trailer lines; `0` means unlimited, as in
  HTTP.jl; over it, `431`;
- `max_chunk_line_bytes`: one chunk-size line, extensions and CRLF included; over it, `431`. It
  bounds the size's digits too, as HTTP.jl's line limit does;
- `max_trailer_bytes`: the trailer section, counted like the header section; over it, `431`.

The body's own cap (`serve(max_body_bytes = …)`) is not here: the parser reports the framing and
the caller applies it.
"""
struct HTTP1Limits
    max_line_bytes::Int
    max_header_bytes::Int
    max_header_count::Int
    max_chunk_line_bytes::Int
    max_trailer_bytes::Int
end

function HTTP1Limits(; max_line_bytes::Integer = HTTP1_MAX_LINE_BYTES, max_header_bytes::Integer = HTTP1_MAX_HEADER_BYTES,
                     max_header_count::Integer = HTTP1_MAX_HEADER_COUNT,
                     max_chunk_line_bytes::Integer = HTTP1_MAX_CHUNK_LINE_BYTES,
                     max_trailer_bytes::Integer = HTTP1_MAX_TRAILER_BYTES)
    max_line_bytes > 0 || throw(ArgumentError("max_line_bytes must be positive"))
    max_header_bytes > 0 || throw(ArgumentError("max_header_bytes must be positive"))
    max_header_count >= 0 || throw(ArgumentError("max_header_count must be 0 (unlimited) or positive"))
    max_chunk_line_bytes > 0 || throw(ArgumentError("max_chunk_line_bytes must be positive"))
    max_trailer_bytes > 0 || throw(ArgumentError("max_trailer_bytes must be positive"))
    return HTTP1Limits(Int(max_line_bytes), Int(max_header_bytes), Int(max_header_count), Int(max_chunk_line_bytes),
                       Int(max_trailer_bytes))
end

"""
    HTTP1Refused(status, reason)

The request is refused: `status` is what the server answers (400, 414, 417, 431, 501 or 505) and
`reason` one of a fixed set of symbols naming the check that refused it. Neither ever holds request
bytes. The reasons:
`:bad_request_line`, `:bad_method`, `:bad_target`, `:bad_version` (400);
`:version_not_supported` (505); `:uri_too_long` (414);
`:header_line_too_long`, `:headers_too_large`, `:too_many_headers`, `:trailers_too_large` (431);
`:bare_lf`, `:bare_cr`, `:obs_fold`, `:space_before_colon`, `:bad_header_line`, `:bad_header_name`,
`:bad_header_value` (400);
`:te_and_cl`, `:te_http10`, `:bad_content_length`, `:duplicate_content_length` (400);
`:te_unsupported` (400, or 501 for a correctly framed body in a coding this server does not
implement); `:missing_host`, `:duplicate_host`, `:bad_host`, `:host_target_mismatch` (400);
`:expectation_failed` (417); `:bad_chunk_size`, `:bad_chunk_ext`, `:bad_chunk_crlf`,
`:forbidden_trailer` (400).
"""
struct HTTP1Refused <: Exception
    status::Int16
    reason::Symbol
end
HTTP1Refused(status::Integer, reason::Symbol) = HTTP1Refused(Int16(status), reason)
Base.showerror(io::IO, e::HTTP1Refused) = print(io, "HTTP1Refused: ", e.status, " (", e.reason, ")")

"The bytes so far end inside a request head: feed more and call again."
struct HTTP1Incomplete end

"How the request's body is framed: none, a `Content-Length`, or chunked."
const HTTP1_FRAMING_NONE = 0x00
const HTTP1_FRAMING_LENGTH = 0x01
const HTTP1_FRAMING_CHUNKED = 0x02

"""
    HTTP1Head

A complete, accepted request head. `headers` are in received order, names in HTTP.jl's canonical
form, values trimmed, repeated lines joined as HTTP.jl joins them. `host` is the `Host` value, or
`nothing` when there is none (an HTTP/1.0 request). `framing` is one of `HTTP1_FRAMING_NONE`,
`HTTP1_FRAMING_LENGTH` (with `content_length`, else `-1`) and `HTTP1_FRAMING_CHUNKED`. `close` is
whether the connection ends after this request; `expect_continue` whether an HTTP/1.1 client asked
for a `100 Continue`. `consumed` is the head's length in bytes, from the request's first byte to
just past the empty line.
"""
struct HTTP1Head
    method::String
    target::String
    major::UInt8
    minor::UInt8
    headers::HTTP.Headers
    host::Union{Nothing,String}   # `Nullable{String}`: `Types`, which defines it, comes after `Util`
    framing::UInt8
    content_length::Int64
    close::Bool
    expect_continue::Bool
    consumed::Int
end

"""
    HTTP1HeadScanner()

`parse_request_head!`'s resume state for one request: how far it has validated, and what it has
read so far. Every offset is relative to the request's first byte, so the caller may move the
request within its buffer between calls. It resets itself when it returns a head; reuse it for the
next request on the connection. After a refusal the connection is over: discard it, or `reset!` it.
"""
mutable struct HTTP1HeadScanner
    next::Int                       # the next unscanned line starts here
    searched::Int                   # the current line holds no LF before here
    reqline_end::Int                # just past the request line's LF; 0 until it has arrived
    header_bytes::Int
    method::String
    target_lo::Int
    target_hi::Int
    major::UInt8
    minor::UInt8
    lines::Vector{NTuple{4,Int}}    # per header line: name first, name last, value first, value last
end
HTTP1HeadScanner() = HTTP1HeadScanner(0, 0, 0, 0, "", 0, -1, 0x00, 0x00, NTuple{4,Int}[])

function reset!(sc::HTTP1HeadScanner)::HTTP1HeadScanner
    sc.next = 0
    sc.searched = 0
    sc.reqline_end = 0
    sc.header_bytes = 0
    sc.method = ""
    sc.target_lo = 0
    sc.target_hi = -1
    sc.major = 0x00
    sc.minor = 0x00
    empty!(sc.lines)
    return sc
end

# ── Byte classes ────────────────────────────────────────────────────────────────────────────────

# RFC 9110 §5.6.2 tchar, as HTTP.jl's `_valid_header_field_name`.
const _H1_TCHAR = let t = falses(256)
    for b in UInt8('0'):UInt8('9'); t[b + 1] = true; end
    for b in UInt8('A'):UInt8('Z'); t[b + 1] = true; end
    for b in UInt8('a'):UInt8('z'); t[b + 1] = true; end
    for c in "!#\$%&'*+-.^_`|~"; t[UInt8(c) + 1] = true; end
    Tuple(t)
end
@inline _h1_tchar(b::UInt8)::Bool = @inbounds _H1_TCHAR[b + 1]

# HTTP.jl's `_is_valid_host_header_byte`.
@inline function _h1_host_byte(b::UInt8)::Bool
    (0x30 <= b <= 0x39 || 0x41 <= b <= 0x5a || 0x61 <= b <= 0x7a) && return true
    return b == 0x21 || b == 0x24 || b == 0x25 || b == 0x26 || b == 0x27 || b == 0x28 || b == 0x29 || b == 0x2a ||
           b == 0x2b || b == 0x2c || b == 0x2d || b == 0x2e || b == 0x3a || b == 0x3b || b == 0x3d || b == 0x5b ||
           b == 0x5d || b == 0x5f || b == 0x7e
end

@inline _h1_ows(b::UInt8)::Bool = b == _H1_SP || b == _H1_HTAB
@inline _h1_digit(b::UInt8)::Bool = 0x30 <= b <= 0x39
@inline _h1_hex(b::UInt8)::Bool = 0x30 <= b <= 0x39 || 0x41 <= b <= 0x46 || 0x61 <= b <= 0x66
@inline _h1_lower(b::UInt8)::UInt8 = 0x41 <= b <= 0x5a ? b + 0x20 : b
@inline _h1_unreserved(b::UInt8)::Bool =
    0x41 <= b <= 0x5a || 0x61 <= b <= 0x7a || 0x30 <= b <= 0x39 || b == 0x2d || b == 0x2e || b == 0x5f || b == 0x7e
@inline _h1_sub_delim(b::UInt8)::Bool =
    b == 0x21 || b == 0x24 || b == 0x26 || b == 0x27 || b == 0x28 || b == 0x29 || b == 0x2a || b == 0x2b ||
    b == 0x2c || b == 0x3b || b == 0x3d

"`buf[a:b]` equals the ASCII `lit`, letters compared case-insensitively."
function _h1_eq_fold(buf::AbstractVector{UInt8}, a::Int, b::Int, lit::String)::Bool
    u = codeunits(lit)
    b - a + 1 == length(u) || return false
    @inbounds for k in eachindex(u)
        _h1_lower(buf[a + k - 1]) == _h1_lower(u[k]) || return false
    end
    return true
end

"`s` equals the ASCII `lit`, letters compared case-insensitively."
function _h1_eq_fold(s::String, lit::String)::Bool
    a, u = codeunits(s), codeunits(lit)
    length(a) == length(u) || return false
    @inbounds for k in eachindex(u)
        _h1_lower(a[k]) == _h1_lower(u[k]) || return false
    end
    return true
end

"`buf[a:b]` as a new `String`; `\"\"` for an empty range."
@inline function _h1_string(buf::Vector{UInt8}, a::Int, b::Int)::String
    b < a && return ""
    return GC.@preserve buf unsafe_string(pointer(buf, a), b - a + 1)
end

function _h1_find(buf::Vector{UInt8}, byte::UInt8, a::Int, b::Int)::Int
    @inbounds for i in a:b
        buf[i] == byte && return i
    end
    return 0
end

function _h1_findlast(buf::Vector{UInt8}, byte::UInt8, a::Int, b::Int)::Int
    @inbounds for i in b:-1:a
        buf[i] == byte && return i
    end
    return 0
end

# ── Interned strings ────────────────────────────────────────────────────────────────────────────

const _H1_METHODS = ("GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "CONNECT", "TRACE")

"The method `buf[a:b]` (a token, case-sensitive), interned when it is a common one."
function _h1_method(buf::Vector{UInt8}, a::Int, b::Int)::String
    n = b - a + 1
    for m in _H1_METHODS
        u = codeunits(m)
        if length(u) == n
            same = true
            @inbounds for k in 1:n
                buf[a + k - 1] == u[k] || (same = false; break)
            end
            same && return m
        end
    end
    return _h1_string(buf, a, b)
end

# HTTP.jl's `_COMMON_CANONICAL_HEADER_KEYS`: a received name equal to one of these, in any case,
# reuses the interned string instead of building one.
const _H1_COMMON_KEYS = ("Accept", "Accept-Charset", "Accept-Encoding", "Accept-Language", "Accept-Query",
                         "Accept-Ranges", "Cache-Control", "Connection", "Content-Encoding", "Content-Language",
                         "Content-Length", "Content-Type", "Cookie", "Date", "Host", "Location", "Referer", "Server",
                         "Set-Cookie", "Transfer-Encoding", "Trailer", "User-Agent")

"""
The header name `buf[a:b]` in HTTP.jl's canonical form (`canonical_header_key`): the first letter
and every letter after a `-` upper case, the other ASCII letters lower case.
"""
function _h1_canonical_key(buf::Vector{UInt8}, a::Int, b::Int)::String
    for k in _H1_COMMON_KEYS
        _h1_eq_fold(buf, a, b, k) && return k
    end
    # A name already in canonical form, as most clients send it, is copied as it is (HTTP.jl's
    # fast path): one allocation instead of a buffer and its string.
    canonical = true
    upper = true
    @inbounds for i in a:b
        c = buf[i]
        if upper ? (0x61 <= c <= 0x7a) : (0x41 <= c <= 0x5a)
            canonical = false
            break
        end
        upper = c == 0x2d
    end
    canonical && return _h1_string(buf, a, b)
    n = b - a + 1
    out = Base.StringVector(n)
    upper = true
    @inbounds for i in 1:n
        c = buf[a + i - 1]
        out[i] = upper ? (0x61 <= c <= 0x7a ? c - 0x20 : c) : (0x41 <= c <= 0x5a ? c + 0x20 : c)
        upper = c == 0x2d
    end
    return String(out)
end

# ── The request line ────────────────────────────────────────────────────────────────────────────

"""
The absolute-form target `buf[a:b]`'s authority (`host[:port]`) as a range, or `(0, -1)` when the
target is not an `http`/`https` URL. HTTP.jl's `_parse_http_url` rules, read over bytes, with one
difference: userinfo is refused (corpus case reqline/absolute-form-userinfo; RFC 9110 §4.2.4 tells
a recipient to treat it as an error).
"""
function _h1_absolute_authority(buf::Vector{UInt8}, a::Int, b::Int)::Tuple{Int,Int}
    bad = (0, -1)
    sep = 0
    @inbounds for i in a:b-2
        if buf[i] == UInt8(':') && buf[i + 1] == UInt8('/') && buf[i + 2] == UInt8('/')
            sep = i
            break
        end
    end
    sep == 0 && return bad
    (_h1_eq_fold(buf, a, sep - 1, "http") || _h1_eq_fold(buf, a, sep - 1, "https")) || return bad
    rest = sep + 3
    rest > b && return bad
    hash = _h1_find(buf, UInt8('#'), rest, b)
    last = hash == 0 ? b : hash - 1
    alast = last
    @inbounds for i in rest:last
        c = buf[i]
        if c == UInt8('/') || c == UInt8('?')
            alast = i - 1
            break
        end
    end
    alo, ahi = rest, alast
    alo > ahi && return bad
    _h1_find(buf, UInt8('@'), alo, ahi) == 0 || return bad      # userinfo: refused
    hlo, hhi, plo = alo, ahi, 0
    if buf[alo] == UInt8('[')
        close = _h1_find(buf, UInt8(']'), alo, ahi)
        close == 0 && return bad
        hlo, hhi = alo + 1, close - 1
        if close < ahi
            buf[close + 1] == UInt8(':') || return bad
            plo = close + 2
        end
        hlo > hhi && return bad
        _h1_ipv6_literal_ok(buf, hlo, hhi) || return bad
    else
        colon = _h1_findlast(buf, UInt8(':'), alo, ahi)
        if colon != 0
            hhi = colon - 1
            plo = colon + 1
        end
        hlo > hhi && return bad
        @inbounds for i in hlo:hhi
            c = buf[i]
            (_h1_unreserved(c) || _h1_sub_delim(c)) || return bad
        end
        _h1_numeric_host_ok(buf, hlo, hhi) || return bad
    end
    if plo != 0 && plo <= ahi                                   # an empty port means the default
        port = 0
        @inbounds for i in plo:ahi
            _h1_digit(buf[i]) || return bad
            port = port * 10 + Int(buf[i] - 0x30)
            port > 65535 && return bad
        end
        port >= 1 || return bad
    end
    return (alo, ahi)
end

"""
`buf[a:b]` is an IPv6 literal (RFC 3986 IPv6address), optionally followed by `%` and a zone of
unreserved bytes and `%`, which HTTP.jl's `_check_url_host` accepts too.
"""
function _h1_ipv6_literal_ok(buf::Vector{UInt8}, a::Int, b::Int)::Bool
    zone = _h1_find(buf, UInt8('%'), a, b)
    if zone != 0
        zone < b || return false
        @inbounds for i in zone+1:b
            (_h1_unreserved(buf[i]) || buf[i] == UInt8('%')) || return false
        end
        b = zone - 1
    end
    a > b && return false
    groups = 0
    double = false
    i = a
    if buf[i] == UInt8(':')
        (i + 1 <= b && buf[i + 1] == UInt8(':')) || return false
        double = true
        i += 2
        i > b && return true                                     # "::"
    end
    while i <= b
        j = i
        while j <= b && j - i < 4 && _h1_hex(buf[j]); j += 1; end
        if j <= b && buf[j] == UInt8('.')                        # an IPv4 tail, two groups
            _h1_dotted_ipv4(buf, i, b) || return false
            groups += 2
            break
        end
        j == i && return false
        j <= b && _h1_hex(buf[j]) && return false                # a group of more than 4 digits
        groups += 1
        j > b && break
        buf[j] == UInt8(':') || return false
        if j + 1 <= b && buf[j + 1] == UInt8(':')
            double && return false                               # a second "::"
            double = true
            i = j + 2
            i > b && break
        else
            i = j + 1
            i > b && return false                                # a trailing single ':'
        end
    end
    return double ? groups <= 7 : groups == 8
end

"`buf[a:b]` is four dotted decimal octets, no leading zero, each <= 255 (`_is_dotted_decimal_ipv4`)."
function _h1_dotted_ipv4(buf::Vector{UInt8}, a::Int, b::Int)::Bool
    parts = 0
    i = a
    while i <= b
        j = i
        v = 0
        while j <= b && buf[j] != UInt8('.')
            _h1_digit(buf[j]) || return false
            v = v * 10 + Int(buf[j] - 0x30)
            v > 255 && return false
            j += 1
        end
        n = j - i
        (1 <= n <= 3 && (n == 1 || buf[i] != UInt8('0'))) || return false
        parts += 1
        j == b && return false                                   # a trailing dot
        i = j + 1
    end
    return parts == 4
end

# HTTP.jl's `_host_ends_in_number` / `_is_dotted_decimal_ipv4`: a host whose last label is a number
# must be a dotted-decimal IPv4 address (system resolvers read `127.1` or `0x7f.1` differently).
function _h1_numeric_host_ok(buf::Vector{UInt8}, a::Int, b::Int)::Bool
    hi = b
    hi >= a && buf[hi] == UInt8('.') && (hi -= 1)
    lo = hi
    while lo >= a && buf[lo] != UInt8('.')
        lo -= 1
    end
    llo = lo + 1
    llo > hi && return true
    numeric = true
    @inbounds for i in llo:hi
        _h1_digit(buf[i]) || (numeric = false; break)
    end
    if !numeric
        hexlabel = hi - llo + 1 >= 2 && buf[llo] == UInt8('0') && (buf[llo + 1] | 0x20) == UInt8('x')
        hexlabel && all(i -> _h1_hex(buf[i]), llo+2:hi) || return true
    end
    return _h1_dotted_ipv4(buf, a, b)
end

# HTTP.jl's `_validate_request_target!`.
function _h1_target_ok(buf::Vector{UInt8}, a::Int, b::Int, connect::Bool)::Bool
    @inbounds for i in a:b
        c = buf[i]
        (c < 0x20 || c == 0x7f) && return false
        c >= 0x80 && return false        # HTTP.jl accepts it; corpus case reqline/utf8-in-target
    end
    if connect && buf[a] != UInt8('/')
        @inbounds for i in a:b
            _h1_host_byte(buf[i]) || return false
        end
        return true
    end
    a == b && buf[a] == UInt8('*') && return true
    buf[a] == UInt8('/') && return true
    return first(_h1_absolute_authority(buf, a, b)) != 0
end

"Read the request line `buf[p:e]` (CRLF excluded) into `sc`, or refuse it (`_parse_request_line`)."
function _h1_request_line!(sc::HTTP1HeadScanner, buf::Vector{UInt8}, p::Int, e::Int, lo::Int)::Union{Nothing,HTTP1Refused}
    s1 = _h1_find(buf, _H1_SP, p, e)
    s1 == 0 && return HTTP1Refused(400, :bad_request_line)
    s2 = _h1_find(buf, _H1_SP, s1 + 1, e)
    s2 == 0 && return HTTP1Refused(400, :bad_request_line)
    s1 == p && return HTTP1Refused(400, :bad_request_line)
    s2 == s1 + 1 && return HTTP1Refused(400, :bad_request_line)
    @inbounds for i in p:s1-1
        _h1_tchar(buf[i]) || return HTTP1Refused(400, :bad_method)
    end
    method = _h1_method(buf, p, s1 - 1)
    _h1_target_ok(buf, s1 + 1, s2 - 1, method == "CONNECT") || return HTTP1Refused(400, :bad_target)
    # HTTP-version = "HTTP/" DIGIT "." DIGIT, case-sensitive (`_parse_http_version`).
    v = s2 + 1
    (e - v + 1 == 8 && buf[v] == UInt8('H') && buf[v+1] == UInt8('T') && buf[v+2] == UInt8('T') &&
     buf[v+3] == UInt8('P') && buf[v+4] == UInt8('/') && _h1_digit(buf[v+5]) && buf[v+6] == UInt8('.') &&
     _h1_digit(buf[v+7])) || return HTTP1Refused(400, :bad_version)
    major, minor = buf[v+5] - 0x30, buf[v+7] - 0x30
    # Refused here, before the header section (HTTP.jl judges the head first): corpus case
    # reqline/version-2-no-host.
    major == 0x01 || return HTTP1Refused(505, :version_not_supported)
    sc.method = method
    sc.target_lo = s1 + 1 - lo
    sc.target_hi = s2 - 1 - lo
    sc.major = major
    sc.minor = minor
    return nothing
end

# ── Field lines ─────────────────────────────────────────────────────────────────────────────────

"""
Check the field line `buf[p:e]` (CRLF excluded) and record its name and trimmed value in `lines`
as offsets from `lo`, or refuse it (`_read_headers`, `_valid_header_field_name`,
`_normalize_header_field_value`).
"""
function _h1_field_line!(lines::Vector{NTuple{4,Int}}, buf::Vector{UInt8}, p::Int, e::Int, lo::Int)::Union{Nothing,HTTP1Refused}
    _h1_ows(buf[p]) && return HTTP1Refused(400, :obs_fold)
    colon = _h1_find(buf, UInt8(':'), p, e)
    colon == 0 && return HTTP1Refused(400, :bad_header_line)
    colon == p && return HTTP1Refused(400, :bad_header_name)
    _h1_ows(buf[colon - 1]) && return HTTP1Refused(400, :space_before_colon)
    @inbounds for i in p:colon-1
        _h1_tchar(buf[i]) || return HTTP1Refused(400, :bad_header_name)
    end
    vlo, vhi = colon + 1, e
    while vlo <= vhi && _h1_ows(buf[vlo]); vlo += 1; end
    while vhi >= vlo && _h1_ows(buf[vhi]); vhi -= 1; end
    cr = false
    @inbounds for i in vlo:vhi
        c = buf[i]
        if c == _H1_CR
            cr = true
        elseif (c < 0x20 && c != _H1_HTAB) || c == 0x7f
            return HTTP1Refused(400, :bad_header_value)
        end
    end
    # HTTP.jl turns a bare CR in a value into SP; corpus case header/bare-cr-in-value.
    cr && return HTTP1Refused(400, :bare_cr)
    push!(lines, (p - lo, colon - 1 - lo, vlo - lo, vhi - lo))
    return nothing
end

# Names whose repeated lines stay apart (`_h1_separate_field`; `Set-Cookie` always).
@inline _h1_separate(key::String)::Bool =
    key == "Set-Cookie" || key == "Content-Length" || key == "Transfer-Encoding" || key == "Host"

"""
Build the `HTTP.Headers` of the recorded `lines` (offsets from `lo` into `buf`), joining repeated
lines as HTTP.jl's `_fold_received_fields!` does: a line named as the entry kept before it is
joined onto it with `,`, every `Cookie` line onto the first `Cookie` entry with `"; "`.
"""
function _h1_headers(buf::Vector{UInt8}, lo::Int, lines::Vector{NTuple{4,Int}})::HTTP.Headers
    headers = HTTP.Headers(length(lines))
    cookie_at = 0
    for (nl, nh, vl, vh) in lines
        key = _h1_canonical_key(buf, lo + nl, lo + nh)
        value = _h1_string(buf, lo + vl, lo + vh)
        n = length(headers)
        if key == "Cookie" && cookie_at > 0
            prev = last(headers[cookie_at])
            headers[cookie_at] = key => (isempty(prev) ? value : string(prev, "; ", value))
        elseif n > 0 && first(headers[n]) == key && !_h1_separate(key)
            headers[n] = key => string(last(headers[n]), ",", value)
        else
            push!(headers, key => value)
            key == "Cookie" && (cookie_at = n + 1)
        end
    end
    return headers
end

"`value` holds the comma-separated token `tok`, case-insensitively (HTTP.jl's `headercontains`)."
function _h1_has_token(value::String, tok::String)::Bool
    u = codeunits(value)
    n = length(u)
    i = 1
    while i <= n
        j = i
        while j <= n && u[j] != UInt8(','); j += 1; end
        a, b = i, j - 1
        while a <= b && _h1_ows(u[a]); a += 1; end
        while b >= a && _h1_ows(u[b]); b -= 1; end
        if b - a + 1 == ncodeunits(tok)
            same = true
            for k in 0:b-a
                _h1_lower(u[a + k]) == _h1_lower(codeunit(tok, k + 1)) || (same = false; break)
            end
            same && return true
        end
        i = j + 1
    end
    return false
end

"""
Classify a single `Transfer-Encoding` value: `0x01` chunked; `0x02` a correctly framed list whose
other codings this server does not implement (501); `0x00` anything else (400). HTTP.jl accepts
`chunked` alone and answers 400 to the rest (corpus cases te/gzip-then-chunked, te/chunked-then-identity).
"""
function _h1_transfer_coding(value::String)::UInt8
    u = codeunits(value)
    n = length(u)
    i = 1
    count = 0
    chunked_at = 0
    while i <= n + 1
        j = i
        while j <= n && u[j] != UInt8(','); j += 1; end
        a, b = i, j - 1
        while a <= b && _h1_ows(u[a]); a += 1; end
        while b >= a && _h1_ows(u[b]); b -= 1; end
        a > b && return 0x00                                      # an empty element
        for k in a:b
            _h1_tchar(u[k]) || return 0x00                        # parameters are not accepted
        end
        count += 1
        if _h1_eq_fold(u, a, b, "chunked")
            chunked_at == 0 || return 0x00                        # chunked twice
            chunked_at = count
        end
        i = j + 1
    end
    chunked_at == count || return 0x00                            # chunked absent or not last: RFC 9112 §6.3 (4)
    return count == 1 ? 0x01 : 0x02
end

"A `Content-Length` value: 1*DIGIT in an `Int64`, else `-1` (`_parse_int64_decimal_header_value`)."
function _h1_content_length(value::String)::Int64
    u = codeunits(value)
    isempty(u) && return Int64(-1)
    total = UInt64(0)
    limit = UInt64(typemax(Int64))
    for b in u
        _h1_digit(b) || return Int64(-1)
        d = UInt64(b - 0x30)
        total > (limit - d) ÷ UInt64(10) && return Int64(-1)
        total = total * UInt64(10) + d
    end
    return Int64(total)
end

"Every comma-separated element of every `Expect` value is `100-continue` (`_request_has_unsupported_expect`)."
function _h1_expect_ok(value::String)::Bool
    u = codeunits(value)
    n = length(u)
    i = 1
    while i <= n + 1
        j = i
        while j <= n && u[j] != UInt8(','); j += 1; end
        a, b = i, j - 1
        while a <= b && _h1_ows(u[a]); a += 1; end
        while b >= a && _h1_ows(u[b]); b -= 1; end
        _h1_eq_fold(u, a, b, "100-continue") || return false
        i = j + 1
    end
    return true
end

# ── The head ────────────────────────────────────────────────────────────────────────────────────

@inline _h1_line_too_long(request_line::Bool) =
    request_line ? HTTP1Refused(414, :uri_too_long) : HTTP1Refused(431, :header_line_too_long)

"""
    parse_request_head!(sc, buf, lo, hi, limits = HTTP1Limits()) -> HTTP1Head | HTTP1Incomplete | HTTP1Refused

Read the request head that starts at `buf[lo]`, from the bytes `buf[lo:hi]` received so far,
resuming where `sc` stopped. `HTTP1Incomplete` asks for more bytes (call again with the same `sc`
and a larger `hi`); an `HTTP1Head` is complete and `sc` is reset for the next request; an
`HTTP1Refused` ends the connection.
"""
function parse_request_head!(sc::HTTP1HeadScanner, buf::Vector{UInt8}, lo::Int, hi::Int,
                             limits::HTTP1Limits = HTTP1Limits())::Union{HTTP1Head, HTTP1Incomplete, HTTP1Refused}
    (1 <= lo && hi <= length(buf)) || throw(BoundsError(buf, lo:hi))
    p = lo + sc.next
    scanned = 0
    while true
        request_line = sc.reqline_end == 0
        # The search resumes where the last call's stopped, so a line fed a byte at a time is read
        # once, not once per byte.
        lf = _h1_find(buf, _H1_LF, max(p, lo + sc.searched), hi)
        if lf == 0
            hi - p + 1 > limits.max_line_bytes && return _h1_line_too_long(request_line)
            sc.searched = hi + 1 - lo
            return HTTP1Incomplete()
        end
        n = lf - p + 1
        n > limits.max_line_bytes && return _h1_line_too_long(request_line)
        (lf > p && buf[lf - 1] == _H1_CR) || return HTTP1Refused(400, :bare_lf)
        e = lf - 2
        if request_line
            r = _h1_request_line!(sc, buf, p, e, lo)
            r === nothing || return r
            sc.reqline_end = lf + 1 - lo
        else
            sc.header_bytes += n
            sc.header_bytes > limits.max_header_bytes && return HTTP1Refused(431, :headers_too_large)
            e < p && return _h1_finish_head!(sc, buf, lo, lf + 1 - lo)
            r = _h1_field_line!(sc.lines, buf, p, e, lo)
            r === nothing || return r
            limits.max_header_count > 0 && length(sc.lines) > limits.max_header_count &&
                return HTTP1Refused(431, :too_many_headers)
        end
        p = lf + 1
        sc.next = p - lo
        scanned += n
        if scanned >= _H1_SCAN_WINDOW
            GC.safepoint()
            scanned = 0
        end
    end
end

"The head's checks once the empty line has arrived, in `read_request`'s order, then the head."
function _h1_finish_head!(sc::HTTP1HeadScanner, buf::Vector{UInt8}, lo::Int, consumed::Int)::Union{HTTP1Head, HTTP1Refused}
    headers = _h1_headers(buf, lo, sc.lines)
    major, minor = sc.major, sc.minor
    v11 = minor >= 0x01
    te_count = cl_count = host_count = 0
    te_at = cl_at = 0
    host = nothing
    close = !v11
    expect_ok = true
    expect_continue = false
    cl = Int64(-1)
    for i in 1:length(headers)
        k, v = headers[i]
        if k == "Transfer-Encoding"
            te_count += 1
            te_at = i
        elseif k == "Content-Length"
            cl_count += 1
            cl_at == 0 && (cl_at = i)
        elseif k == "Host"
            host_count += 1
            host = v
        elseif k == "Connection"
            close = v11 ? (close || _h1_has_token(v, "close")) : (close && !_h1_has_token(v, "keep-alive"))
        elseif k == "Expect"
            if _h1_expect_ok(v)
                expect_continue = true
            else
                expect_ok = false
            end
        end
    end
    chunked = false
    if te_count > 0
        v11 || return HTTP1Refused(400, :te_http10)
        te_count == 1 || return HTTP1Refused(400, :te_unsupported)       # corpus case te/two-lines
        coding = _h1_transfer_coding(last(headers[te_at]))
        coding == 0x02 && return HTTP1Refused(501, :te_unsupported)
        coding == 0x01 || return HTTP1Refused(400, :te_unsupported)
        chunked = true
        last(headers[te_at]) == "chunked" || (headers[te_at] = "Transfer-Encoding" => "chunked")
    end
    chunked && cl_count > 0 && return HTTP1Refused(400, :te_and_cl)
    if cl_count > 0
        for i in cl_at:length(headers)
            k, v = headers[i]
            k == "Content-Length" || continue
            cl = _h1_content_length(v)
            cl < 0 && return HTTP1Refused(400, :bad_content_length)
        end
        # Equal values too, which HTTP.jl accepts: corpus case cl/duplicate-equal.
        cl_count > 1 && return HTTP1Refused(400, :duplicate_content_length)
    end
    # No CONNECT exemption, which HTTP.jl makes: corpus case host/missing-connect.
    v11 && host_count == 0 && return HTTP1Refused(400, :missing_host)
    host_count > 1 && return HTTP1Refused(400, :duplicate_host)
    if host !== nothing
        for b in codeunits(host)
            _h1_host_byte(b) || return HTTP1Refused(400, :bad_host)
        end
        # Two authorities that disagree, which HTTP.jl does not compare: corpus case
        # host/absolute-form-disagrees.
        tlo, thi = lo + sc.target_lo, lo + sc.target_hi
        if buf[tlo] != UInt8('/') && !(tlo == thi && buf[tlo] == UInt8('*')) && sc.method != "CONNECT"
            alo, ahi = _h1_absolute_authority(buf, tlo, thi)
            _h1_eq_fold(buf, alo, ahi, host) || return HTTP1Refused(400, :host_target_mismatch)
        end
    end
    expect_ok || return HTTP1Refused(417, :expectation_failed)
    framing = chunked ? HTTP1_FRAMING_CHUNKED : cl_count == 1 ? HTTP1_FRAMING_LENGTH : HTTP1_FRAMING_NONE
    target = _h1_string(buf, lo + sc.target_lo, lo + sc.target_hi)
    head = HTTP1Head(sc.method, target, major, minor, headers, host, framing, framing == HTTP1_FRAMING_LENGTH ? cl : Int64(-1),
                     close, expect_continue && v11, consumed)
    reset!(sc)
    return head
end

# ── The chunked body ────────────────────────────────────────────────────────────────────────────

const _H1_CH_SIZE = 0x01      # reading a chunk-size line
const _H1_CH_DATA = 0x02      # copying chunk data
const _H1_CH_DATA_CR = 0x03   # the CR after the data
const _H1_CH_DATA_LF = 0x04   # the LF after the data
const _H1_CH_TRAILER = 0x05   # reading trailer lines
const _H1_CH_DONE = 0x06

# HTTP.jl's `_FORBIDDEN_TRAILER_HEADERS`, canonical form; and any `If-*` name.
const _H1_FORBIDDEN_TRAILERS = ("Authorization", "Cache-Control", "Connection", "Content-Encoding", "Content-Length",
                                "Content-Range", "Content-Type", "Expect", "Host", "Keep-Alive", "Max-Forwards", "Pragma",
                                "Proxy-Authenticate", "Proxy-Authorization", "Proxy-Connection", "Range", "Realm", "Te",
                                "Trailer", "Transfer-Encoding", "Www-Authenticate")

"""
    HTTP1ChunkedDecoder()

The state of one chunked body: fed by `decode_chunked!` until `chunked_done`. `trailers` holds the
trailer fields once it is done.
"""
mutable struct HTTP1ChunkedDecoder
    state::UInt8
    remaining::Int64
    line::Vector{UInt8}                 # the size or trailer line being read, CRLF included
    trailer_bytes::Int
    tbuf::Vector{UInt8}                 # the trailer lines read so far, CRLF excluded
    tlines::Vector{NTuple{4,Int}}
    trailers::HTTP.Headers
end
HTTP1ChunkedDecoder() = HTTP1ChunkedDecoder(_H1_CH_SIZE, Int64(0), UInt8[], 0, UInt8[], NTuple{4,Int}[], HTTP.Headers())

chunked_done(d::HTTP1ChunkedDecoder)::Bool = d.state == _H1_CH_DONE

"""
The strict chunk-ext grammar over `line[a:b]`, which starts at its `;` (RFC 9112 §7.1.1):
`*( BWS ";" BWS name [ BWS "=" BWS ( token / quoted-string ) ] )`. HTTP.jl rejects only control
bytes here: corpus cases chunk/extension-empty-name, chunk/extension-space-inside.
"""
function _h1_chunk_ext_ok(line::Vector{UInt8}, a::Int, b::Int)::Bool
    i = a
    @inbounds while i <= b
        line[i] == UInt8(';') || return false
        i += 1
        while i <= b && _h1_ows(line[i]); i += 1; end
        s = i
        while i <= b && _h1_tchar(line[i]); i += 1; end
        i == s && return false
        while i <= b && _h1_ows(line[i]); i += 1; end
        i > b && return true
        if line[i] == UInt8('=')
            i += 1
            while i <= b && _h1_ows(line[i]); i += 1; end
            i > b && return false
            if line[i] == UInt8('"')
                i += 1
                closed = false
                while i <= b
                    c = line[i]
                    if c == UInt8('"')
                        closed = true
                        i += 1
                        break
                    elseif c == UInt8('\\')
                        i + 1 <= b || return false
                        q = line[i + 1]
                        (q == _H1_HTAB || q == _H1_SP || 0x21 <= q <= 0x7e || q >= 0x80) || return false
                        i += 2
                    elseif c == _H1_HTAB || c == _H1_SP || c == 0x21 || 0x23 <= c <= 0x5b || 0x5d <= c <= 0x7e || c >= 0x80
                        i += 1
                    else
                        return false
                    end
                end
                closed || return false
            else
                s = i
                while i <= b && _h1_tchar(line[i]); i += 1; end
                i == s && return false
            end
            while i <= b && _h1_ows(line[i]); i += 1; end
        end
    end
    return true
end

"A complete chunk-size line in `d.line` (`_parse_chunk_size`)."
function _h1_chunk_size_line!(d::HTTP1ChunkedDecoder)::Union{Nothing,HTTP1Refused}
    line = d.line
    n = length(line)
    (n >= 2 && line[n - 1] == _H1_CR) || return HTTP1Refused(400, :bare_lf)
    e = n - 2
    semi = _h1_find(line, UInt8(';'), 1, e)
    last = semi == 0 ? e : semi - 1
    last >= 1 || return HTTP1Refused(400, :bad_chunk_size)
    if semi != 0
        for i in semi:e
            c = line[i]
            ((c < 0x20 && c != _H1_HTAB) || c == 0x7f) && return HTTP1Refused(400, :bad_chunk_ext)
        end
        _h1_chunk_ext_ok(line, semi, e) || return HTTP1Refused(400, :bad_chunk_ext)
    end
    total = UInt64(0)
    limit = UInt64(typemax(Int64))
    @inbounds for i in 1:last
        c = line[i]
        digit = 0x30 <= c <= 0x39 ? c - 0x30 : 0x41 <= c <= 0x46 ? c - 0x37 : 0x61 <= c <= 0x66 ? c - 0x57 :
                return HTTP1Refused(400, :bad_chunk_size)
        total > (limit - digit) >> 4 && return HTTP1Refused(400, :bad_chunk_size)
        total = (total << 4) + digit
    end
    if total == 0
        d.state = _H1_CH_TRAILER
    else
        d.remaining = Int64(total)
        d.state = _H1_CH_DATA
    end
    return nothing
end

"A complete trailer line in `d.line` (`_read_headers` on the trailer section)."
function _h1_trailer_line!(d::HTTP1ChunkedDecoder, limits::HTTP1Limits)::Union{Nothing,HTTP1Refused}
    line = d.line
    n = length(line)
    (n >= 2 && line[n - 1] == _H1_CR) || return HTTP1Refused(400, :bare_lf)
    d.trailer_bytes += n
    d.trailer_bytes > limits.max_trailer_bytes && return HTTP1Refused(431, :trailers_too_large)
    if n == 2
        trailers = _h1_headers(d.tbuf, 1, d.tlines)
        # Checked once the section has ended, as HTTP.jl's `_validate_incoming_trailers!` is.
        for (k, _) in trailers
            (startswith(k, "If-") || k in _H1_FORBIDDEN_TRAILERS) && return HTTP1Refused(400, :forbidden_trailer)
        end
        d.trailers = trailers
        d.state = _H1_CH_DONE
        return nothing
    end
    p = length(d.tbuf) + 1
    append!(d.tbuf, view(line, 1:n-2))
    r = _h1_field_line!(d.tlines, d.tbuf, p, length(d.tbuf), 1)
    r === nothing || return r
    limits.max_header_count > 0 && length(d.tlines) > limits.max_header_count && return HTTP1Refused(431, :too_many_headers)
    return nothing
end

"""
    decode_chunked!(d, buf, lo, hi, out, limits = HTTP1Limits()) -> Int | HTTP1Refused

Feed the chunked body bytes `buf[lo:hi]` to `d`: chunk data is appended to `out`, and the count of
bytes consumed is returned. It consumes everything given until the body ends (`chunked_done(d)`),
and nothing past that: bytes left over belong to the next request.
"""
function decode_chunked!(d::HTTP1ChunkedDecoder, buf::Vector{UInt8}, lo::Int, hi::Int, out::Vector{UInt8},
                         limits::HTTP1Limits = HTTP1Limits())::Union{Int, HTTP1Refused}
    (1 <= lo && hi <= length(buf)) || throw(BoundsError(buf, lo:hi))
    i = lo
    while i <= hi
        st = d.state
        if st == _H1_CH_DATA
            n = Int(min(d.remaining, Int64(hi - i + 1)))
            append!(out, view(buf, i:i+n-1))
            i += n
            d.remaining -= n
            d.remaining == 0 && (d.state = _H1_CH_DATA_CR)
        elseif st == _H1_CH_DATA_CR
            buf[i] == _H1_CR || return HTTP1Refused(400, :bad_chunk_crlf)
            i += 1
            d.state = _H1_CH_DATA_LF
        elseif st == _H1_CH_DATA_LF
            buf[i] == _H1_LF || return HTTP1Refused(400, :bad_chunk_crlf)
            i += 1
            d.state = _H1_CH_SIZE
        elseif st == _H1_CH_SIZE || st == _H1_CH_TRAILER
            limit = st == _H1_CH_SIZE ? limits.max_chunk_line_bytes : limits.max_line_bytes
            lf = _h1_find(buf, _H1_LF, i, hi)
            stop = lf == 0 ? hi : lf
            append!(d.line, view(buf, i:stop))
            i = stop + 1
            length(d.line) > limit && return HTTP1Refused(431, :header_line_too_long)
            lf == 0 && break
            r = st == _H1_CH_SIZE ? _h1_chunk_size_line!(d) : _h1_trailer_line!(d, limits)
            r === nothing || return r
            empty!(d.line)
        else
            break
        end
    end
    return i - lo
end
