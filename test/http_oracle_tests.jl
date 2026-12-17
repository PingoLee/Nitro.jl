# The test oracle's converters (test/.helpers/http_oracle.jl, #1049 step 5b): `to_http` and
# `from_http` between Nitro's `Request`, `Response` and `Headers` and HTTP.jl's. Every differential
# test that holds Nitro's own code to HTTP.jl's compares through them, so they are held here to
# three things: a round trip keeps every field, HTTP.jl's own request reader agrees with Nitro's
# parser through `from_http`, and a converted value answers the same through the public accessors
# on both sides.

@testitem "HTTP oracle: a round trip keeps every field (#1049 step 5b)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

headers_corpus = Vector{Pair{String,String}}[
    Pair{String,String}[],
    ["Content-Type" => "text/plain"],
    ["Accept" => "a", "accept" => "b", "X-A" => "1", "Accept" => "c"],        # duplicates kept apart
    ["Cookie" => "a=1", "Cookie" => "b=2", "Set-Cookie" => "x", "Set-Cookie" => "y"],
    ["X-Empty" => "", "X-Ä" => "ä", "Host" => "[::1]:8080"],
]
for entries in headers_corpus
    h = Nitro.Headers()
    append!(h.entries, entries)                     # as given: no joining
    @test collect(to_http(h)) == entries
    @test collect(from_http(to_http(h))) == entries
    hh = HTTP.Headers()
    append!(getfield(hh, :entries), entries)
    @test collect(to_http(from_http(hh))) == entries
end

requests = [
    Request("GET", "/"),
    Request("POST", "/p?q=1", ["Content-Type" => "application/json", "X-A" => "1", "X-A" => "2"], "{\"a\":1}"),
    Request("PUT", "/b", ["Transfer-Encoding" => "chunked"], UInt8[0x00, 0xff, 0x41];
            trailers = ["X-Sum" => "9"], host = "example.com", proto_minor = 0, close = true),
    Request("OPTIONS", "*"; host = "[::1]:9"),
]
for req in requests
    back = from_http(to_http(req))
    @test same_request(back, req)
    @test back !== req && back.state !== req.state          # the state is never carried over
    h = to_http(req)
    @test (h.method, h.target, h.host, h.proto_major, h.proto_minor, h.close) ==
          (req.method, req.target, req.host, req.proto_major, req.proto_minor, req.close)
    @test body_bytes(h) == body_bytes(req)
end

dir = mktempdir()
file = joinpath(dir, "f.txt")
write(file, "0123456789")
responses = [
    Response(200),
    Response(201, "héllo"; headers = ["Content-Type" => "text/plain", "Set-Cookie" => "a", "Set-Cookie" => "b"]),
    Response(200, UInt8[1, 2, 3]; reason = "Fine", close = true, proto_minor = 0),
    Res.json(Dict("a" => 1)),
    Res.file(Request("GET", "/f.txt", ["Range" => "bytes=2-5"]), file),    # a `RangeBody`
    Response(200, "x"; trailers = ["X-T" => "1"]),
]
@test responses[5].body isa Nitro.Core.Messages.RangeBody
for resp in responses
    back = from_http(to_http(resp))
    @test same_response(back, resp)
    h = to_http(resp)
    @test (h.status, h.reason, h.content_length, h.proto_major, h.proto_minor, h.close) ==
          (resp.status, resp.reason, resp.content_length, resp.proto_major, resp.proto_minor, resp.close)
    @test body_bytes(h) == body_bytes(resp)
end
# A streamed body is compared by draining both, never converted.
@test_throws ArgumentError to_http(Res.sse(Nitro.Request("GET", "/events")))
end

@testitem "HTTP oracle: HTTP.jl's request reader and Nitro's parser agree through from_http (#1049 step 5b)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
const U = Nitro.Core.Util

raw(lines, body = "") = Vector{UInt8}(codeunits(join(lines, "\r\n") * "\r\n\r\n" * body))
corpus = [
    raw(["GET /a?b=c HTTP/1.1", "Host: example.com", "accept: */*", "Accept: x"]),
    raw(["POST /p HTTP/1.1", "Host: example.com", "Content-Length: 5", "Cookie: a=1", "cookie: b=2"], "hello"),
    raw(["PUT /c HTTP/1.1", "Host: example.com", "Transfer-Encoding: chunked"],
        "3\r\nabc\r\n2\r\nde\r\n0\r\nX-Sum: 9\r\n\r\n"),
    raw(["GET / HTTP/1.0", "Connection: keep-alive"]),
    raw(["DELETE /x HTTP/1.1", "Host: h", "Connection: close", "Set-Cookie: a", "Set-Cookie: b"]),
]
for bytes in corpus
    head = U.parse_request_head!(U.HTTP1HeadScanner(), bytes, 1, length(bytes), U.HTTP1Limits())
    @test head isa U.HTTP1Head
    start = head.consumed + 1
    body = UInt8[]
    trailers = nothing
    if head.framing == U.HTTP1_FRAMING_LENGTH
        append!(body, view(bytes, start:start+Int(head.content_length)-1))
    elseif head.framing == U.HTTP1_FRAMING_CHUNKED
        d = U.HTTP1ChunkedDecoder()
        U.decode_chunked!(d, bytes, start, length(bytes), body, U.HTTP1Limits())
        trailers = isempty(d.trailers) ? nothing : d.trailers
    end
    ours = Nitro.Core._transport_request(head.method, head.target, head.headers, trailers, body,
                                         head.host, head.major, head.minor, head.close)
    theirs = from_http(HTTP.read_request(IOBuffer(bytes)))
    @test same_request(ours, theirs)
end
end

@testitem "HTTP oracle: converted values answer the same through the public accessors (#1049 step 5b)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

req = Request("POST", "/p", ["Content-Type" => "text/plain", "X-A" => "1", "x-a" => "2", "Connection" => "keep-alive, Upgrade"], "body")
h = to_http(req)
for k in ("Content-Type", "content-type", "X-A", "x-a", "Missing")
    @test Nitro.header(req, k) == HTTP.header(h, k)
    @test Nitro.headers(req, k) == HTTP.headers(h, k)
    @test Nitro.hasheader(req, k) == HTTP.hasheader(h, k)
end
@test Nitro.headercontains(req, "Connection", "upgrade") == HTTP.headercontains(h, "Connection", "upgrade")
resp = Res.json(Dict("a" => 1); status = 202, headers = ["X-B" => "2"])
hr = to_http(resp)
@test resp.status == hr.status
@test Nitro.header(resp, "Content-Type") == HTTP.header(hr, "Content-Type")
@test Nitro.header(resp, "X-B") == HTTP.header(hr, "X-B")
@test body_bytes(resp) == body_bytes(hr)
end
