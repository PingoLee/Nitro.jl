# The test oracle's converters (#1049 step 5b, design report §6).
#
# Nitro's own `Request`, `Response` and `Headers` replaced HTTP.jl's in step 5b, and HTTP.jl stayed a
# test dependency: the oracle the differential tests (the HTTP/1.1 parser, the route tree,
# `servecontent`, the WebSocket Origin rule, SSE, `sniff`, the header verbs) hold Nitro's own code to.
# Those tests build a value on one side and compare it with the other through these converters, which
# map every field one to one and keep the order and the duplicates of a header list.
#
# - `to_http(::Nitro.Headers)` / `from_http(::HTTP.Headers)`: entries copied as they are, never joined.
# - `to_http(::Nitro.Request)` / `from_http(::HTTP.Request)`: an empty body is `HTTP.EmptyBody()` and
#   Nitro's shared empty vector; a byte body is an `HTTP.BytesBody` over a copy. Trailers: an empty
#   list and `nothing` are the same. The request's state (`req.state`, HTTP.jl's `context`) is not
#   carried over: a converted request starts with a fresh one.
# - `to_http(::Nitro.Response)` / `from_http(::HTTP.Response)`, for a finished body: a `String`, bytes,
#   an empty body or a range. A streamed body is compared by draining both into bytes
#   (`body_bytes`), never by conversion.
#
# Included into `NitroCommon` (test/setup_tests.jl). Their own tests: test/http_oracle_tests.jl.

const _NC = Nitro.Core

# ── Headers ──────────────────────────────────────────────────────────────────────────────────────

"`h` as an `HTTP.Headers` with the same entries, in order, duplicates kept apart."
function to_http(h::Nitro.Headers)::HTTP.Headers
    out = HTTP.Headers()
    for (k, v) in h
        push!(out, k => v)       # `push!`, not `appendheader`: nothing is joined
    end
    return out
end

"`h` as a `Nitro.Headers` with the same entries, in order, duplicates kept apart."
function from_http(h::HTTP.Headers)::Nitro.Headers
    out = Nitro.Headers()
    for (k, v) in h
        push!(out, k => v)
    end
    return out
end

_to_http_trailers(::Nothing) = HTTP.Headers()
_to_http_trailers(t::Nitro.Headers) = to_http(t)
_from_http_trailers(t::HTTP.Headers) = isempty(t) ? nothing : from_http(t)

# ── Requests ─────────────────────────────────────────────────────────────────────────────────────

_http_request_body(bytes::Vector{UInt8}) = isempty(bytes) ? HTTP.EmptyBody() : HTTP.BytesBody(copy(bytes))

"`req` as an `HTTP.Request`: every field but the state, which HTTP.jl's `context` does not carry."
function to_http(req::Nitro.Request)::HTTP.Request
    return HTTP.Request(req.method, req.target;
                        headers = to_http(req.headers), trailers = _to_http_trailers(req.trailers),
                        copyheaders = false, body = _http_request_body(req.body), host = req.host,
                        proto_major = req.proto_major, proto_minor = req.proto_minor, close = req.close)
end

_request_bytes(::HTTP.EmptyBody) = UInt8[]
function _request_bytes(body::HTTP.BytesBody)
    data = body.data
    return Vector{UInt8}(@view data[body.next_index:end])
end
# A body `HTTP.read_request` left to be read from its stream: drained, which is also what fills a
# chunked body's trailers.
_request_bytes(body::HTTP.AbstractBody) = _drain(b -> HTTP.body_read!(body, b))

"""
`req` as a `Nitro.Request`, built as the server builds one (`_transport_request`), with a fresh
state: HTTP.jl's `context` is not read.
"""
function from_http(req::HTTP.Request)::Nitro.Request
    body = _request_bytes(req.body)    # first: a chunked body's trailers arrive with its end
    return _NC._transport_request(req.method, req.target, from_http(req.headers),
                                  _from_http_trailers(getfield(req, :trailers)), body, req.host,
                                  req.proto_major, req.proto_minor, req.close)
end

# ── Responses ────────────────────────────────────────────────────────────────────────────────────

_http_response_body(body::String) = body
_http_response_body(body::Vector{UInt8}) = body
_http_response_body(::_NC.Messages.EmptyBody) = HTTP.EmptyBody()
_http_response_body(body::_NC.Messages.RangeBody) = HTTP.BytesBody(body.data)
_http_response_body(body) = throw(ArgumentError(
    "to_http: a streamed response body ($(nameof(typeof(body)))) is compared by draining it (`body_bytes`), not converted"))

"`resp` as an `HTTP.Response`, for a finished body: every field, the body as HTTP.jl stores it."
function to_http(resp::Nitro.Response)::HTTP.Response
    return HTTP.Response(resp.status, _http_response_body(resp.body);
                         reason = resp.reason, headers = to_http(resp.headers),
                         trailers = _to_http_trailers(resp.trailers),
                         content_length = resp.content_length, proto_major = resp.proto_major,
                         proto_minor = resp.proto_minor, close = resp.close)
end

_nitro_response_body(body::String) = body
_nitro_response_body(body::Vector{UInt8}) = body
_nitro_response_body(body::AbstractVector{UInt8}) = Vector{UInt8}(body)
_nitro_response_body(::HTTP.EmptyBody) = _NC.Messages.EmptyBody()
_nitro_response_body(body::HTTP.BytesBody{Vector{UInt8}}) = Vector{UInt8}(@view body.data[body.next_index:end])
function _nitro_response_body(body::HTTP.BytesBody)
    data = body.data
    if data isa _NC.Messages.RangeBytes && body.next_index == 1
        return _NC.Messages.RangeBody(data)
    end
    return Vector{UInt8}(@view data[body.next_index:end])
end
_nitro_response_body(body) = throw(ArgumentError(
    "from_http: a streamed response body ($(nameof(typeof(body)))) is compared by draining it (`body_bytes`), not converted"))

"`resp` as a `Nitro.Response`, for a finished body. HTTP.jl's client-side fields (`request`, the redirect chain) are dropped."
function from_http(resp::HTTP.Response)::Nitro.Response
    return Nitro.Response(resp.status, resp.reason, from_http(resp.headers),
                          _from_http_trailers(resp.trailers), _nitro_response_body(resp.body),
                          resp.content_length, resp.proto_major, resp.proto_minor, resp.close)
end

# ── Bodies as bytes ──────────────────────────────────────────────────────────────────────────────

"""
    body_bytes(x) -> Vector{UInt8}

The bytes of a request's or a response's body, Nitro's or HTTP.jl's. A streamed body is drained
(read to its end and closed), so call it once per response.
"""
body_bytes(req::Nitro.Request) = copy(req.body)
body_bytes(req::HTTP.Request) = _request_bytes(req.body)
body_bytes(resp::Nitro.Response) = _nitro_body_bytes(resp.body)
body_bytes(resp::HTTP.Response) = _http_body_bytes(resp.body)

_nitro_body_bytes(body::String) = Vector{UInt8}(codeunits(body))
_nitro_body_bytes(body::Vector{UInt8}) = copy(body)
_nitro_body_bytes(::_NC.Messages.EmptyBody) = UInt8[]
_nitro_body_bytes(body::_NC.Messages.RangeBody) = Vector{UInt8}(body.data)
_nitro_body_bytes(body::_NC.Messages.AbstractBody) = _drain(b -> _NC.Messages.body_read!(body, b))

_http_body_bytes(body::AbstractString) = Vector{UInt8}(codeunits(String(body)))
_http_body_bytes(body::AbstractVector{UInt8}) = Vector{UInt8}(body)
_http_body_bytes(::HTTP.EmptyBody) = UInt8[]
_http_body_bytes(body::HTTP.BytesBody) = Vector{UInt8}(@view body.data[body.next_index:end])
_http_body_bytes(body::HTTP.AbstractBody) = _drain(b -> HTTP.body_read!(body, b))

function _drain(read!::F)::Vector{UInt8} where {F}
    out = UInt8[]
    buf = Vector{UInt8}(undef, 64 * 1024)
    while true
        n = read!(buf)
        n == 0 && return out
        append!(out, @view buf[1:n])
    end
end

# ── Comparisons ──────────────────────────────────────────────────────────────────────────────────

_same_trailers(a, b) = (a === nothing ? Pair{String,String}[] : collect(a)) ==
                       (b === nothing ? Pair{String,String}[] : collect(b))

"""
    same_request(a::Nitro.Request, b::Nitro.Request) -> Bool

Whether two requests agree on every field but the state: the request line, the headers in order,
the trailers (empty and `nothing` alike), the body bytes, the host, the version and `close`.
"""
same_request(a::Nitro.Request, b::Nitro.Request)::Bool =
    a.method == b.method && a.target == b.target && collect(a.headers) == collect(b.headers) &&
    _same_trailers(a.trailers, b.trailers) && a.body == b.body && a.host == b.host &&
    a.proto_major == b.proto_major && a.proto_minor == b.proto_minor && a.close == b.close

"""
    same_response(a::Nitro.Response, b::Nitro.Response) -> Bool

Whether two finished responses agree on every field: the status, the reason, the headers in
order, the trailers, the body's type and bytes, the declared length, the version and `close`.
"""
same_response(a::Nitro.Response, b::Nitro.Response)::Bool =
    a.status == b.status && a.reason == b.reason && collect(a.headers) == collect(b.headers) &&
    _same_trailers(a.trailers, b.trailers) && typeof(a.body) === typeof(b.body) &&
    body_bytes(a) == body_bytes(b) && a.content_length == b.content_length &&
    a.proto_major == b.proto_major && a.proto_minor == b.proto_minor && a.close == b.close

# ── Nitro's pipeline on HTTP.jl's server ─────────────────────────────────────────────────────────
#
# test/h1server_tests.jl serves one app's pipeline twice, on Nitro's own HTTP/1.1 loop and on
# HTTP.jl's server, the oracle, and compares the bytes on the wire. HTTP.jl's server hands its
# handler an `HTTP.Request` and writes an `HTTP.Response`, so the pipeline is wrapped: the request
# converted in, the response converted out. A streamed body is handed to HTTP.jl's writer through
# `NitroBodyForHTTP`, whose reads are Nitro's reader's, so both servers write the same body.

"A Nitro streamed body (a file, `Res.stream`'s, `Res.sse`'s) as an HTTP.jl body, for the oracle's writer."
struct NitroBodyForHTTP{B} <: HTTP.AbstractBody
    inner::B
end
HTTP.body_read!(b::NitroBodyForHTTP, dst::Vector{UInt8}) = _NC.Messages.body_read!(b.inner, dst)
HTTP.body_close!(b::NitroBodyForHTTP) = (_NC.Messages.body_close!(b.inner); nothing)
HTTP.body_closed(b::NitroBodyForHTTP) = _NC.Messages.body_closed(b.inner)

_served_body(body::_NC.Messages.AbstractBody) = body isa Union{_NC.Messages.EmptyBody, _NC.Messages.RangeBody} ?
    _http_response_body(body) : NitroBodyForHTTP(body)
_served_body(body) = _http_response_body(body)

"`resp` as HTTP.jl's server should write it: `to_http`, with a streamed body passed through."
function to_http_served(resp::Nitro.Response)::HTTP.Response
    return HTTP.Response(resp.status, _served_body(resp.body);
                         reason = resp.reason, headers = to_http(resp.headers),
                         trailers = _to_http_trailers(resp.trailers),
                         content_length = resp.content_length, proto_major = resp.proto_major,
                         proto_minor = resp.proto_minor, close = resp.close)
end

"""
    http_handler(pipeline) -> Function

`pipeline`, a Nitro pipeline (`Request -> Response`), as a handler HTTP.jl's server can run.
"""
http_handler(pipeline) = hreq -> to_http_served(pipeline(from_http(hreq)))
