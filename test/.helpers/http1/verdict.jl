# HTTP/1.1 request conformance (#1021 step 0): the normalized verdict every parser under test is
# reduced to, and HTTP.jl's adapter.
#
# A parser is judged on an `Outcome` built from the raw bytes of one connection's input: the
# requests it accepted, in order, and what it did with the bytes after the last one. Tests compare
# `Outcome`s only, never a parser's own structs, so HTTP.jl (the oracle), the corpora's expected
# answers and Nitro's parser (#1021 step 1) meet on one type.
#
# Included by the `@testsetup` modules of test/http1_conformance_tests.jl and
# test/http1_parser_tests.jl, and by convert_llhttp.jl. Uses HTTP and Base only.

using HTTP

# ── The verdict ─────────────────────────────────────────────────────────────────────────────────

"""
One accepted request. Header names are lowercased and values trimmed of SP/HTAB (the RFC 9110
§5.5 field-value trim); the list is in received order, after the parser's own joining of repeated
lines (HTTP.jl's rule, `fold_fields` below, which the corpora's expected answers apply too).
`consumed` is the offset in the input just past this request, so pipelined requests show where
each one ended.
"""
struct Msg
    method::String
    target::String
    major::UInt8
    minor::UInt8
    headers::Vector{Pair{String,String}}
    host::Union{Nothing,String}
    framing::Symbol          # :none, :length or :chunked
    content_length::Int64    # the declared length for :length, else -1
    body::Vector{UInt8}
    trailers::Vector{Pair{String,String}}
    keepalive::Bool
    consumed::Int
end

Base.:(==)(a::Msg, b::Msg) =
    a.method == b.method && a.target == b.target && a.major == b.major && a.minor == b.minor &&
    a.headers == b.headers && a.host == b.host && a.framing == b.framing &&
    a.content_length == b.content_length && a.body == b.body && a.trailers == b.trailers &&
    a.keepalive == b.keepalive && a.consumed == b.consumed

abstract type Tail end

"""
The parser refused the next request: the status it answers and a reason code from a fixed set
(never the input's text). `:unspecified` matches any reason: corpus 2's expected refusals carry
it, because llhttp's error codes do not map onto Nitro's reasons one to one.
"""
struct Refused <: Tail
    status::Int
    reason::Symbol
end
"The input ended inside a request: a parser needs more bytes."
struct Incomplete <: Tail end
"The input ended exactly after the last accepted request."
struct End <: Tail end
"The last accepted request closes the connection; `rest` bytes after it are never parsed."
struct Closed <: Tail
    rest::Int
end

Base.:(==)(a::Refused, b::Refused) =
    a.status == b.status && (a.reason === b.reason || a.reason === :unspecified || b.reason === :unspecified)
Base.:(==)(::Incomplete, ::Incomplete) = true
Base.:(==)(::End, ::End) = true
Base.:(==)(a::Closed, b::Closed) = a.rest == b.rest
Base.:(==)(::Tail, ::Tail) = false

struct Outcome
    msgs::Vector{Msg}
    tail::Tail
end
Base.:(==)(a::Outcome, b::Outcome) = a.msgs == b.msgs && a.tail == b.tail

function Base.show(io::IO, o::Outcome)
    print(io, "Outcome(")
    for m in o.msgs
        print(io, m.method, " ", repr(m.target), " HTTP/", Int(m.major), ".", Int(m.minor), " ",
              m.framing, m.framing === :length ? "($(m.content_length))" : "",
              " body=", length(m.body), "B hdrs=", length(m.headers), " trl=", length(m.trailers),
              m.keepalive ? " keep-alive" : " close", " @", m.consumed, "; ")
    end
    print(io, o.tail, ")")
end

# ── Normalization ───────────────────────────────────────────────────────────────────────────────

@inline _is_ows(b::UInt8) = b == 0x20 || b == 0x09

"Trim SP/HTAB at both ends, bytewise (values may hold obs-text, which is not valid UTF-8)."
function trim_ows(s::AbstractString)::String
    u = codeunits(s)
    i, j = 1, length(u)
    while i <= j && _is_ows(u[i]); i += 1; end
    while j >= i && _is_ows(u[j]); j -= 1; end
    return String(u[i:j])
end

ascii_lower(s::AbstractString)::String = String(map(b -> 0x41 <= b <= 0x5a ? b + 0x20 : b, codeunits(s)))

"Lowercase names, trimmed values."
norm_fields(fields) = Pair{String,String}[ascii_lower(String(k)) => trim_ows(String(v)) for (k, v) in fields]

"""
    fold_fields(fields) -> Vector{Pair{String,String}}

HTTP.jl 2.16's `_fold_received_fields!(headers, _h1_separate_field)` over already-normalized
(lowercase) fields: a line with the same name as the entry kept before it is joined onto that
entry with `,`; every `cookie` line onto the first `cookie` entry with `"; "`; `set-cookie`,
`content-length`, `transfer-encoding` and `host` lines stay separate. The corpora's expected
answers are written through this, so a parser that joins differently diverges visibly.
"""
function fold_fields(fields::Vector{Pair{String,String}})
    out = Pair{String,String}[]
    cookie_at = 0
    for (k, v) in fields
        if k == "cookie" && cookie_at > 0
            prev = last(out[cookie_at])
            out[cookie_at] = k => (isempty(prev) ? v : prev * "; " * v)
            continue
        end
        if !isempty(out) && first(out[end]) == k && k ∉ ("set-cookie", "content-length", "transfer-encoding", "host")
            out[end] = k => last(out[end]) * "," * v
            continue
        end
        push!(out, k => v)
        k == "cookie" && (cookie_at = length(out))
    end
    return out
end

# ── The corpus format ───────────────────────────────────────────────────────────────────────────

"""
One conformance case: an id, the raw input (a Julia string literal with explicit escapes, never a
raw file: git's autocrlf would rewrite the CR/LF bytes the corpus exists to test), the expected
`Outcome`, the RFC section it rests on, and where RFC 9112 lets a server choose, the choice made.
"""
struct Case
    id::String
    input::String
    expected::Outcome
    rfc::String
    choice::String
end
Case(id, input, expected, rfc; choice = "") = Case(id, input, expected, rfc, choice)

input_bytes(c::Case) = Vector{UInt8}(codeunits(c.input))

# Builders for writing expected outcomes by hand.
"""
    req(method, target; v = (1, 1), headers = [], host, framing = :none, cl = -1, body = "",
        trailers = [], keepalive, consumed)

An expected accepted request. `headers` are given as received (any case, untrimmed is fine) and
are normalized and joined here; `host` defaults to the `Host` value when there is exactly one;
`keepalive` defaults to the RFC 9112 §9.3 rule.
"""
function req(method::String, target::String; v::Tuple{Int,Int} = (1, 1), headers = Pair{String,String}[],
             host = :default, framing::Symbol = :none, cl::Integer = -1, body::AbstractString = "",
             trailers = Pair{String,String}[], keepalive = :default, consumed::Integer)
    hs = fold_fields(norm_fields(headers))
    hostv = if host === :default
        hv = [last(p) for p in hs if first(p) == "host"]
        length(hv) == 1 ? hv[1] : nothing
    else
        host
    end
    ka = if keepalive === :default
        conn = lowercase(join([last(p) for p in hs if first(p) == "connection"], ","))
        toks = [strip(t) for t in split(conn, ',')]
        v == (1, 0) ? ("keep-alive" in toks) : !("close" in toks)
    else
        keepalive
    end
    return Msg(method, target, UInt8(v[1]), UInt8(v[2]), hs, hostv, framing, Int64(cl),
               Vector{UInt8}(codeunits(body)), fold_fields(norm_fields(trailers)), ka, Int(consumed))
end

accepted(msgs::Msg...; tail::Tail = End()) = Outcome(collect(Msg, msgs), tail)
refused(status::Integer, reason::Symbol; after::Vector{Msg} = Msg[]) = Outcome(after, Refused(Int(status), reason))
incomplete(msgs::Msg...) = Outcome(collect(Msg, msgs), Incomplete())

# ── HTTP.jl's adapter (the oracle) ──────────────────────────────────────────────────────────────
#
# `verdict_httpjl(bytes)` runs HTTP.jl 2.16's own server-side request reader on an in-memory IO:
#   - `HTTP.read_request(io)` (public; http1.jl:1071) with its defaults, which are also what its
#     server uses (64 KiB per line, 1 MiB of header lines: `_serve_h1_conn!`, http_server.jl:1286);
#   - the two checks HTTP.jl's server makes after it (`_serve_h1_conn!`, http_server.jl:1298-1302):
#     a major version other than 1 is a 505, and `HTTP._request_has_unsupported_expect` (private)
#     a 417;
#   - the body drained through `HTTP.body_read!` (public), then `req.trailers`; the framing read
#     off the body's type, `HTTP.ChunkedBody` or `HTTP.FixedLengthBody` (internal names);
#   - a refusal's status through `HTTP._server_error_status` (private, http_server.jl:1164), and
#     its reason through the message table below, read from `ParseError.message` /
#     `ProtocolError.message` (fields of public types).
# The private reaches are fine here: HTTP.jl is the oracle and this is test-only. If one moves, this
# file breaks, which is the Security watch (#964) doing its job.
#
# `max_body_bytes` is not applied: it sits outside the parser (#1021 step 1 reports the framing,
# and step 2 applies the cap), so a refusal here is always a framing or syntax refusal.

const HTTPJL_MAX_LINE_BYTES = 64 * 1024       # HTTP.jl 2.16 `_HTTP1_DEFAULT_MAX_LINE_BYTES`
const HTTPJL_MAX_HEADER_BYTES = 1024 * 1024   # HTTP.jl 2.16 `_HTTP1_DEFAULT_MAX_HEADER_BYTES`

# HTTP.jl message prefix → reason code. A message not listed maps to `:httpjl_unmapped`, which no
# expected verdict carries: a new or reworded refusal in an HTTP.jl bump fails the corpus test
# until it is classified here.
const HTTPJL_REASONS = Tuple{String,Symbol}[
    ("HTTP/1 line not terminated by CRLF (bare LF)", :bare_lf),
    ("HTTP/1 line exceeds configured max_line_bytes", :line_too_long),
    ("HTTP/1 headers exceed configured max_header_bytes", :headers_too_large),
    ("malformed HTTP/1 request line", :bad_request_line),
    ("empty HTTP method in request line", :bad_request_line),
    ("empty HTTP target in request line", :bad_request_line),
    ("invalid HTTP method in request line", :bad_method),
    ("invalid HTTP CONNECT target", :bad_target),
    ("invalid HTTP target", :bad_target),
    ("invalid HTTP version token", :bad_version),
    ("malformed HTTP/1 header line (missing ':')", :bad_header_line),
    ("malformed HTTP/1 header line (whitespace before ':')", :space_before_colon),
    ("invalid HTTP/1 header field name", :bad_header_name),
    ("invalid HTTP/1 header field value", :bad_header_value),
    ("request must not include both Transfer-Encoding and Content-Length", :te_and_cl),
    ("Transfer-Encoding is not allowed in HTTP/1.0 messages", :te_http10),
    ("too many Transfer-Encoding header values", :te_unsupported),
    ("unsupported transfer encoding", :te_unsupported),
    ("empty Content-Length header value", :bad_content_length),
    ("invalid Content-Length header value", :bad_content_length),
    ("mismatched Content-Length header values", :duplicate_content_length),
    ("missing required Host header", :missing_host),
    ("too many Host headers", :duplicate_host),
    ("malformed Host header", :bad_host),
    ("expected CRLF terminator in chunked body", :bad_chunk_crlf),
    ("invalid chunk extension", :bad_chunk_ext),
    ("empty chunk size", :bad_chunk_size),
    ("invalid chunk size", :bad_chunk_size),
    ("chunk size too large", :bad_chunk_size),
    ("invalid HTTP trailer field name", :forbidden_trailer),
]

# Messages that mean "the input ran out", not "the input is wrong".
const HTTPJL_EOF_MESSAGES = ("unexpected EOF while reading HTTP/1 data",
                             "unexpected EOF while reading HTTP/1 body",
                             "truncated fixed-length HTTP/1 body",
                             "truncated chunked HTTP/1 body")

function _httpjl_reason(msg::String)::Symbol
    for (prefix, reason) in HTTPJL_REASONS
        startswith(msg, prefix) && return reason
    end
    return :httpjl_unmapped
end

# HTTP.jl reports one "line too long" for every line. Which line it was decides 414 against 431 in
# the corpora, so the adapter says which: the request line if no LF arrives in its first
# `HTTPJL_MAX_LINE_BYTES` bytes.
function _request_line_unterminated(bytes::Vector{UInt8}, start::Int)::Bool
    stop = min(length(bytes), start + HTTPJL_MAX_LINE_BYTES - 1)
    return findnext(==(0x0a), bytes, start) === nothing || findnext(==(0x0a), bytes, start)::Int > stop
end

# A header-line refusal on a line that starts with SP/HTAB is obs-fold (RFC 9112 §5.2); HTTP.jl
# reports it as a missing ':' or whitespace before ':', depending on the line. It reads the line up
# to its LF before it throws, so the line is the one ending at `pos` (`position(io)`), the offset
# just past that LF.
function _failed_line_is_folded(bytes::Vector{UInt8}, pos::Int)::Bool
    (pos >= 1 && bytes[pos] == 0x0a) || return false
    prev = findprev(==(0x0a), bytes, pos - 1)
    first = prev === nothing ? 1 : prev + 1
    return first <= pos && _is_ows(bytes[first])
end

"""
    verdict_httpjl(bytes) -> Outcome

HTTP.jl 2.16's verdict on one connection's input, request after request, until the input ends,
a request is refused, or one closes the connection.
"""
function verdict_httpjl(bytes::Vector{UInt8})::Outcome
    io = IOBuffer(bytes)
    msgs = Msg[]
    while true
        start = position(io) + 1
        eof(io) && return Outcome(msgs, End())
        local r
        try
            r = HTTP.read_request(io)
            r.proto_major == 0x01 || return Outcome(msgs, Refused(505, :version_not_supported))
            HTTP._request_has_unsupported_expect(r) && return Outcome(msgs, Refused(417, :expectation_failed))
            body = UInt8[]
            chunk = Vector{UInt8}(undef, 4096)
            while true
                n = HTTP.body_read!(r.body, chunk)
                n == 0 && break
                append!(body, view(chunk, 1:n))
            end
            framing = r.body isa HTTP.ChunkedBody ? :chunked :
                      r.body isa HTTP.FixedLengthBody ? :length :
                      HTTP.hasheader(r.headers, "Content-Length") ? :length : :none
            cl = framing === :length ? parse(Int64, HTTP.header(r.headers, "Content-Length")) : Int64(-1)
            push!(msgs, Msg(r.method, r.target, r.proto_major, r.proto_minor,
                            norm_fields(collect(r.headers)), r.host, framing, cl, body,
                            norm_fields(collect(r.trailers)), !r.close, position(io)))
            if r.close
                rest = length(bytes) - position(io)
                return Outcome(msgs, rest == 0 ? End() : Closed(rest))
            end
        catch err
            err isa Union{HTTP.ParseError, HTTP.ProtocolError} || rethrow()
            msg = err.message
            msg in HTTPJL_EOF_MESSAGES && return Outcome(msgs, Incomplete())
            status = HTTP._server_error_status(err)::Int
            reason = _httpjl_reason(msg)
            if reason === :line_too_long
                reason = _request_line_unterminated(bytes, start) ? :uri_too_long : :header_line_too_long
            elseif reason in (:bad_header_line, :space_before_colon) && _failed_line_is_folded(bytes, position(io))
                reason = :obs_fold
            end
            return Outcome(msgs, Refused(status, reason))
        end
    end
end
