# Nitro's HTTP/1.1 request parser (#1021 step 1, src/utilities/http1parser.jl): what the corpora
# and the differential test (test/http1_conformance_tests.jl) do not cover. Its verdict does not
# depend on how the bytes arrive; the head it returns builds the same request HTTP.jl's reader
# does; its limits are settings; its refusals carry no request bytes; its hot path is concrete
# and allocates no more than HTTP.jl's reader. No socket is opened.

@testsetup module HTTP1ParserFixtures
using Nitro
using Test
const HTTP1_HELPERS = joinpath(pkgdir(Nitro), "test", ".helpers", "http1")
include(joinpath(HTTP1_HELPERS, "verdict.jl"))
include(joinpath(HTTP1_HELPERS, "corpus_smuggling.jl"))
include(joinpath(HTTP1_HELPERS, "corpus_llhttp.jl"))
include(joinpath(HTTP1_HELPERS, "nitro_adapter.jl"))

const U = Nitro.Core.Util

export U, Outcome, Refused, Case, input_bytes, verdict_nitro, CORPUS_SMUGGLING, CORPUS_LLHTTP, req_bytes, parse_whole

"A request from its head lines and body, CRLF-terminated."
req_bytes(lines::Vector{String}, body::String = "") = Vector{UInt8}(codeunits(join(lines, "\r\n") * "\r\n\r\n" * body))

"Nitro's head, body and trailers for a whole buffer holding one request."
function parse_whole(bytes::Vector{UInt8}; limits = U.HTTP1Limits())
    head = U.parse_request_head!(U.HTTP1HeadScanner(), bytes, 1, length(bytes), limits)
    head isa U.HTTP1Head || return head, UInt8[], U.Headers()
    start = head.consumed + 1
    body = UInt8[]
    trailers = U.Headers()
    if head.framing == U.HTTP1_FRAMING_LENGTH
        append!(body, view(bytes, start:start+Int(head.content_length)-1))
    elseif head.framing == U.HTTP1_FRAMING_CHUNKED
        d = U.HTTP1ChunkedDecoder()
        r = U.decode_chunked!(d, bytes, start, length(bytes), body, limits)
        r isa U.HTTP1Refused && return r, body, trailers
        trailers = d.trailers
    end
    return head, body, trailers
end
end # module HTTP1ParserFixtures

@testitem "HTTP/1.1 parser -- the verdict does not depend on how the bytes arrive (#1021)" tags=[:core, :security] setup=[NitroCommon, HTTP1ParserFixtures] begin
using Test
using Random
# Step 2's loop feeds a growing buffer. Every case of both corpora, fed a byte at a time and in
# three random splits, gets the verdict the whole buffer gets (which the corpus test holds to the
# expected one). Byte by byte is also the guard against a quadratic rescan: the corpora hold
# 64 KiB lines and a 1 MiB header section.
rng = Random.Xoshiro(1021)
for c in vcat(CORPUS_SMUGGLING, CORPUS_LLHTTP)
    b = input_bytes(c)
    whole = verdict_nitro(b)
    @test (c.id, :bytewise, verdict_nitro(b; splits = [1])) == (c.id, :bytewise, whole)
    for _ in 1:3
        splits = rand(rng, 1:max(1, length(b) ÷ 3), rand(rng, 1:5))
        @test (c.id, splits, verdict_nitro(b; splits)) == (c.id, splits, whole)
    end
end
end

@testitem "HTTP/1.1 parser -- the head builds the request HTTP.jl's reader builds (#1021)" tags=[:core] setup=[NitroCommon, HTTP1ParserFixtures] begin
using Test
using HTTP
# The parsed head feeds `_transport_request`: for these requests the request it builds has every
# field HTTP.jl's `read_request` gives, the joined headers in received order included. HTTP.jl's
# request is compared through the test converter (`from_http`, #1049 step 5b).
cases = [
    req_bytes(["GET /a?b=c HTTP/1.1", "Host: example.com", "accept: */*", "User-Agent: t", "Accept: x"]),
    req_bytes(["POST /p HTTP/1.1", "Host: example.com", "Content-Type: text/plain", "Content-Length: 5",
               "Cookie: a=1", "X-Mid: m", "cookie: b=2"], "hello"),
    req_bytes(["PUT /c HTTP/1.1", "Host: example.com", "Transfer-Encoding: Chunked"],
              "3;x=1\r\nabc\r\n2\r\nde\r\n0\r\nX-Sum: 9\r\nX-Sum: 10\r\n\r\n"),
    req_bytes(["GET / HTTP/1.0", "Connection: keep-alive", "X-Empty:"]),
    req_bytes(["GET http://example.com:8080/x HTTP/1.1", "Host: example.com:8080", "Connection: close"]),
    req_bytes(["OPTIONS * HTTP/1.1", "Host: [::1]:9", "Set-Cookie: a", "Set-Cookie: b", "Expect: 100-continue"]),
]
for bytes in cases
    head, body, trailers = parse_whole(bytes)
    @test head isa U.HTTP1Head
    ours = Nitro.Core._transport_request(head.method, head.target, head.headers, trailers, body, head.host, head.major,
                                         head.minor, head.close)
    theirs = from_http(HTTP.read_request(IOBuffer(bytes)))
    their_body = theirs.body
    trailers_of(r) = collect(something(r.trailers, Nitro.Headers()))
    @testset "$(String(bytes[1:findfirst(==(0x0d), bytes)-1]))" begin
        @test ours.method == theirs.method
        @test ours.target == theirs.target
        @test collect(ours.headers) == collect(theirs.headers)
        @test ours.host == theirs.host
        @test (ours.proto_major, ours.proto_minor) == (theirs.proto_major, theirs.proto_minor)
        @test ours.close == theirs.close
        @test body == their_body
        @test trailers_of(ours) == trailers_of(theirs)
        @test same_request(ours, theirs)
    end
end
end

@testitem "HTTP/1.1 parser -- limits are settings, with HTTP.jl 2.16's defaults and a header count of 100 (#1021)" tags=[:core, :security] setup=[NitroCommon, HTTP1ParserFixtures] begin
using Test
d = U.HTTP1Limits()
@test (d.max_line_bytes, d.max_header_bytes, d.max_header_count, d.max_chunk_line_bytes, d.max_trailer_bytes) ==
      (64 * 1024, 1024 * 1024, 100, 64 * 1024, 1024 * 1024)   # 100 header lines, decided on #1021 (HTTP.jl: no cap)
@test_throws ArgumentError U.HTTP1Limits(max_line_bytes = 0)
@test_throws ArgumentError U.HTTP1Limits(max_header_count = -1)
refusal(b; kw...) = first(parse_whole(b; limits = U.HTTP1Limits(; kw...)))
four = req_bytes(["GET / HTTP/1.1", "Host: a", "A: 1", "B: 2", "C: 3"])
@test refusal(four; max_header_count = 4) isa U.HTTP1Head
@test refusal(four; max_header_count = 3) == U.HTTP1Refused(431, :too_many_headers)
@test refusal(req_bytes(["GET /" * "a"^40 * " HTTP/1.1", "Host: a"]); max_line_bytes = 32) == U.HTTP1Refused(414, :uri_too_long)
@test refusal(req_bytes(["GET / HTTP/1.1", "Host: a", "X: " * "v"^40]); max_line_bytes = 32) ==
      U.HTTP1Refused(431, :header_line_too_long)
@test refusal(req_bytes(["GET / HTTP/1.1", "Host: a", "X: " * "v"^20, "Y: " * "v"^20]); max_header_bytes = 40) ==
      U.HTTP1Refused(431, :headers_too_large)
chunked(body) = req_bytes(["POST / HTTP/1.1", "Host: a", "Transfer-Encoding: chunked"], body)
@test refusal(chunked("3;" * "x"^40 * "\r\nabc\r\n0\r\n\r\n"); max_chunk_line_bytes = 32) == U.HTTP1Refused(431, :header_line_too_long)
@test refusal(chunked("3\r\nabc\r\n0\r\nX-T: " * "v"^40 * "\r\n\r\n"); max_trailer_bytes = 32) == U.HTTP1Refused(431, :trailers_too_large)
@test refusal(chunked("3\r\nabc\r\n0\r\nA: 1\r\nB: 2\r\n\r\n"); max_header_count = 1) == U.HTTP1Refused(431, :too_many_headers)
end

@testitem "HTTP/1.1 parser -- a refusal names a status and a reason, never request bytes (#1021)" tags=[:core, :security] setup=[NitroCommon, HTTP1ParserFixtures] begin
using Test
# nitro-core's secret rule: what the parser refuses with is logged and answered, so it holds no
# header, target or body text. Every refusal type is two plain fields; its message is their text.
@test fieldtypes(U.HTTP1Refused) == (Int16, Symbol)
n = 0
for c in vcat(CORPUS_SMUGGLING, CORPUS_LLHTTP)
    c.expected.tail isa Refused || continue
    r = U.HTTP1Refused(c.expected.tail.status, c.expected.tail.reason === :unspecified ? :bad_request_line : c.expected.tail.reason)
    msg = sprint(showerror, r)
    @test occursin(r"^HTTP1Refused: \d{3} \([a-z0-9_]+\)$", msg)
    n += 1
end
@test n >= 100
end

@testitem "HTTP/1.1 parser -- concrete types, no dynamic call (#1021)" tags=[:core] setup=[NitroCommon, HTTP1ParserFixtures] begin
using Test
for T in (U.HTTP1Limits, U.HTTP1Refused, U.HTTP1Incomplete, U.HTTP1Head, U.HTTP1HeadScanner, U.HTTP1ChunkedDecoder)
    @test (T, isconcretetype(T), all(isconcretetype, fieldtypes(T)) || T === U.HTTP1Head) == (T, true, true)
end
# `host` is the one Union field: `Union{Nothing, String}`, small and inferable.
@test fieldtype(U.HTTP1Head, :host) == Union{Nothing,String}
Head = Union{U.HTTP1Head, U.HTTP1Incomplete, U.HTTP1Refused}
sig = (U.HTTP1HeadScanner, Vector{UInt8}, Int, Int, U.HTTP1Limits)
@test only(Base.return_types(U.parse_request_head!, sig)) == Head
dsig = (U.HTTP1ChunkedDecoder, Vector{UInt8}, Int, Int, Vector{UInt8}, U.HTTP1Limits)
@test only(Base.return_types(U.decode_chunked!, dsig)) == Union{Int, U.HTTP1Refused}
b = req_bytes(["GET / HTTP/1.1", "Host: a"])
@test (@inferred Head U.parse_request_head!(U.HTTP1HeadScanner(), b, 1, length(b), U.HTTP1Limits())) isa U.HTTP1Head
# What `juliac --trim` would report as unresolved (`dynamic_calls`, test/setup_tests.jl), pinned on
# every function of the hot path, each on its own body.
for (f, types) in (
        (U.parse_request_head!, sig),
        (U._h1_finish_head!, (U.HTTP1HeadScanner, Vector{UInt8}, Int, Int)),
        (U._h1_request_line!, (U.HTTP1HeadScanner, Vector{UInt8}, Int, Int, Int)),
        (U._h1_field_line!, (Vector{NTuple{4,Int}}, Vector{UInt8}, Int, Int, Int)),
        (U._h1_headers, (Vector{UInt8}, Int, Vector{NTuple{4,Int}})),
        (U._h1_canonical_key, (Vector{UInt8}, Int, Int)),
        (U._h1_absolute_authority, (Vector{UInt8}, Int, Int)),
        (U._h1_target_ok, (Vector{UInt8}, Int, Int, Bool)),
        (U.decode_chunked!, dsig),
        (U._h1_chunk_size_line!, (U.HTTP1ChunkedDecoder, U.HTTP1Limits)),
        (U._h1_trailer_line!, (U.HTTP1ChunkedDecoder, U.HTTP1Limits)),
    )
    @test (f, dynamic_calls(f, types)) == (f, String[])
end
end

@testitem "HTTP/1.1 parser -- a head allocates no more than HTTP.jl's reader (#1021)" tags=[:core] setup=[NitroCommon, HTTP1ParserFixtures] begin
using Test
using HTTP
# A typical GET and a POST with about twenty headers, as clients send them. HTTP.jl's side is its
# `read_request` over an `IOBuffer`, the reader the test can drive without a socket; the bench
# (bench/http1parse/compare.jl) also measures its server path, `_ConnReader`. The scanner is reused
# across requests, as step 2's loop will reuse it, so the count is the steady state.
get_ = req_bytes(["GET /api/items?page=2 HTTP/1.1", "Host: 127.0.0.1:8080", "User-Agent: Mozilla/5.0 (X11; Linux x86_64)",
                  "Accept: text/html,application/xhtml+xml", "Accept-Language: en-US,en;q=0.5", "Accept-Encoding: gzip, deflate",
                  "Connection: keep-alive", "Cookie: session=abc123; theme=dark", "Cache-Control: no-cache", "sec-fetch-mode: navigate"])
post = req_bytes(vcat(["POST /api/items HTTP/1.1", "Host: 127.0.0.1:8080", "Content-Type: application/json", "Content-Length: 17",
                       "User-Agent: client/1.0", "Accept: application/json", "Authorization: Bearer token", "X-Request-Id: 42",
                       "Origin: http://127.0.0.1:8080", "Referer: http://127.0.0.1:8080/form"],
                      ["X-Custom-$i: value-$i" for i in 1:10]), "{\"name\":\"widget\"}")
for (label, b, ceiling) in (("GET", get_, 20), ("POST", post, 40))   # measured 16-17 and 37, -O2 and -O0
    sc = U.HTTP1HeadScanner()
    lim = U.HTTP1Limits()
    n = length(b)
    @testset let label = label, ours = allocs(() -> U.parse_request_head!(sc, b, 1, n, lim)),
                 theirs = allocs(() -> HTTP.read_request(IOBuffer(b)))
        @test ours.count <= theirs.count
        @test ours.count <= ceiling
    end
end
# Positive control: one more header whose name is not a common one costs at least its key and value.
sc = U.HTTP1HeadScanner()
lim = U.HTTP1Limits()
more = req_bytes(["GET / HTTP/1.1", "Host: a", "X-One: 1", "X-Two: 2"])
fewer = req_bytes(["GET / HTTP/1.1", "Host: a", "X-One: 1"])
@test allocs(() -> U.parse_request_head!(sc, more, 1, length(more), lim)).count >=
      allocs(() -> U.parse_request_head!(sc, fewer, 1, length(fewer), lim)).count + 2
end

@testitem "HTTP/1.1 parser -- chunk framing is bounded against the data it carries (#1149)" tags=[:core, :security] setup=[NitroCommon, HTTP1ParserFixtures] begin
using Test
# `max_body_bytes` counts decoded bytes, so without this a client sends as many bytes of chunk
# extensions as it likes for one byte of body. Go's rule: 16 bytes per chunk plus twice its data.
function decode(piece, count; step = typemax(Int))
    d, out = U.HTTP1ChunkedDecoder(), UInt8[]
    wire = Vector{UInt8}(codeunits(piece^count * "0\r\n\r\n"))
    lo = 1
    while lo <= length(wire)
        hi = step > length(wire) ? length(wire) : min(lo + step - 1, length(wire))
        r = U.decode_chunked!(d, wire, lo, hi, out)
        r isa U.HTTP1Refused && return r, length(out)
        lo = hi + 1
    end
    return U.chunked_done(d), length(out)
end
overhead = U.HTTP1Refused(400, :chunk_overhead)
ext(n) = ";" * "x"^n
@test decode("1\r\nx\r\n", 100_000) == (true, 100_000)                      # a byte at a time
@test decode("1$(ext(10))\r\nx\r\n", 100_000) == (true, 100_000)            # a short extension on each
refused, decoded = decode("1$(ext(100))\r\nx\r\n", 10_000)
@test refused == overhead && decoded < 1_000
@test first(decode("1$(ext(100))\r\nx\r\n", 1_000; step = 7)) == overhead    # however it is split
# An extension that its data pays for passes, and so does one line up to its own limit.
@test decode("1000$(ext(8_000))\r\n$("x"^4096)\r\n", 50) == (true, 50 * 4096)
@test decode("1$(ext(65_532))\r\nx\r\n", 1) == (true, 1)
@test first(decode("1$(ext(65_532))\r\nx\r\n", 2)) == overhead
# The largest size a line can name does not overflow the count.
d = U.HTTP1ChunkedDecoder()
@test U.decode_chunked!(d, Vector{UInt8}("7fffffffffffffff\r\n"), 1, 18, UInt8[]) == 18
@test d.excess == 0
end
