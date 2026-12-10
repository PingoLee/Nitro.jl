# The Nitro-owned seekable file body (#1021 step 2, contract row 10), held to HTTP.jl's
# `servecontent`, the code it is ported from: the same bytes for every range `servecontent`
# answers, the same status choice, and the same ownership of the file handle. Not wired into
# static serving until #1021 step 4.

@testitem "SeekableFileBody: the bytes and status servecontent gives, for every range (#1021 step 2)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP
const NC = Nitro.Core

drain(body) = (out = UInt8[]; buf = Vector{UInt8}(undef, 7); while (n = HTTP.body_read!(body, buf)) > 0; append!(out, view(buf, 1:n)); end; out)

empty = tempname()
write(empty, UInt8[])
path = tempname()
data = UInt8[UInt8(i % 251) for i in 1:10_000]
write(path, data)
for file in (path, empty), header in ("", "bytes=0-9", "bytes=10-", "bytes=-5", "bytes=-0", "bytes=-99999", "bytes=9990-20000",
               "bytes=5-2", "bytes=99999-", "bytes=0-0,5-6", "items=0-5", "bytes=abc", "bytes=", "bytes= 3 - 8 ")
    req = HTTP.Request("GET", "/f", isempty(header) ? Pair{String,String}[] : ["Range" => header])
    expected = open(file) do io
        resp = HTTP.servecontent(req, io)
        (resp.status, resp.body isa HTTP.EmptyBody ? UInt8[] : drain(resp.body))
    end
    got = open(file) do io
        total = NC._source_size(io)
        r = NC._select_range(header, total)
        r === :unsatisfiable ? (416, UInt8[]) : (r === nothing ? 200 : 206, drain(NC._file_range_body(io, r, total)))
    end
    @test (file == empty, header, got) == (file == empty, header, expected)
end
end

@testitem "SeekableFileBody: reading to the end closes it; owns_io decides the handle (#1021 step 2)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP
const NC = Nitro.Core
path = tempname()
write(path, "0123456789")
io = open(path)
body = NC._file_range_body(io, NC._FileRange(2, 3), Int64(10); owns_io = true)
@test body isa HTTP.AbstractBody
buf = Vector{UInt8}(undef, 64)
@test HTTP.body_read!(body, buf) == 3 && String(buf[1:3]) == "234"
@test HTTP.body_closed(body) && !isopen(io)
@test HTTP.body_read!(body, buf) == 0
io2 = open(path)
body2 = NC._file_range_body(io2, nothing, Int64(10))
HTTP.body_close!(body2)
HTTP.body_close!(body2)            # idempotent
@test HTTP.body_closed(body2) && isopen(io2)
close(io2)
end

@testitem "Res.adopt_file_body: servecontent's answer with Nitro's file body, byte for byte, for every precondition and range (#1021 step 4)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP
using Dates
const T = Nitro.Core.Types

# The gate for switching both producers onto `SeekableFileBody`: what `servecontent` answers with its
# own private body, and what `adopt_file_body` makes of the same answer, must be the same response:
# status, headers in order, length, and every byte of the body.
drain(body) = (out = UInt8[]; buf = Vector{UInt8}(undef, 4096);
               while (n = HTTP.body_read!(body, buf)) > 0; append!(out, view(buf, 1:n)); end; out)
bytes_of(resp) = resp.body isa HTTP.EmptyBody ? UInt8[] : drain(resp.body)

dir = mktempdir()
path = joinpath(dir, "big.bin")
data = UInt8[UInt8(i % 251) for i in 1:100_000]
write(path, data)
empty = joinpath(dir, "empty.bin")
write(empty, UInt8[])
tag = "W/\"v1\""
modtime = DateTime(2026, 1, 2, 3, 4, 5)
past = "Thu, 01 Jan 2026 00:00:00 GMT"
future = "Fri, 01 Jan 2027 00:00:00 GMT"
conditions = (Pair{String,String}[], ["If-Match" => tag], ["If-Match" => "\"other\""], ["If-Match" => "*"],
              ["If-None-Match" => tag], ["If-None-Match" => "\"other\""], ["If-None-Match" => "*"],
              ["If-Modified-Since" => future], ["If-Modified-Since" => past],
              ["If-Unmodified-Since" => past], ["If-Unmodified-Since" => future],
              ["If-Range" => tag], ["If-Range" => "\"v1\""], ["If-Range" => future], ["If-Range" => past])
ranges = ("", "bytes=0-9", "bytes=10-", "bytes=-5", "bytes=-0", "bytes=99990-200000", "bytes=5-2",
          "bytes=999999-", "bytes=0-0,5-6", "items=0-5", "bytes=abc")
cases = 0
for file in (path, empty), method in ("GET", "HEAD", "POST"), cond in conditions, range in ranges
    hdrs = copy(cond)
    isempty(range) || push!(hdrs, "Range" => range)
    req = HTTP.Request(method, "/f", hdrs)
    expected = open(file) do io
        r = HTTP.servecontent(req, io; modtime, etag = tag, content_type = "application/octet-stream")
        (r.status, copy(r.headers), r.content_length, bytes_of(r))
    end
    io = open(file)
    r = HTTP.servecontent(req, io; modtime, etag = tag, content_type = "application/octet-stream")
    adopted = Nitro.Res.adopt_file_body(r, io)
    got = (adopted.status, copy(adopted.headers), adopted.content_length, bytes_of(adopted))
    @test (file == empty, method, cond, range, got) == (file == empty, method, cond, range, expected)
    if adopted.body isa HTTP.EmptyBody
        @test !isopen(io)                                  # no body: the handle is closed at once
    else
        @test typeof(adopted.body) === T.StreamedFileBody && !isopen(io)   # drained: closed
    end
    cases += 1
end
@test cases == 2 * 3 * length(conditions) * length(ranges)
end
