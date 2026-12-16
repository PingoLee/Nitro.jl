# The Nitro-owned seekable file body (#1021 step 2, contract row 10), held to HTTP.jl's
# `servecontent`, the code it is ported from: the same bytes for every range `servecontent`
# answers, the same status choice, and the same ownership of the file handle. Not wired into
# static serving until #1021 step 4.

@testitem "SeekableFileBody: the bytes and status servecontent gives, for every range (#1021 step 2)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP
const NC = Nitro.Core

# Drain a body through its reader, 7 bytes at a time: Nitro's (`Messages.body_read!`) and HTTP.jl's.
drain(body) = (out = UInt8[]; buf = Vector{UInt8}(undef, 7); while (n = NC.Messages.body_read!(body, buf)) > 0; append!(out, view(buf, 1:n)); end; out)
hdrain(body) = (out = UInt8[]; buf = Vector{UInt8}(undef, 7); while (n = HTTP.body_read!(body, buf)) > 0; append!(out, view(buf, 1:n)); end; out)

empty = tempname()
write(empty, UInt8[])
path = tempname()
data = UInt8[UInt8(i % 251) for i in 1:10_000]
write(path, data)
for file in (path, empty), header in ("", "bytes=0-9", "bytes=10-", "bytes=-5", "bytes=-0", "bytes=-99999", "bytes=9990-20000",
               "bytes=5-2", "bytes=99999-", "bytes=0-0,5-6", "items=0-5", "bytes=abc", "bytes=", "bytes= 3 - 8 ")
    req = Request("GET", "/f", isempty(header) ? Pair{String,String}[] : ["Range" => header])
    expected = open(file) do io
        resp = HTTP.servecontent(to_http(req), io)
        (resp.status, resp.body isa HTTP.EmptyBody ? UInt8[] : hdrain(resp.body))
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
@test body isa NC.Messages.AbstractBody
buf = Vector{UInt8}(undef, 64)
@test NC.Messages.body_read!(body, buf) == 3 && String(buf[1:3]) == "234"
@test NC.Messages.body_closed(body) && !isopen(io)
@test NC.Messages.body_read!(body, buf) == 0
io2 = open(path)
body2 = NC._file_range_body(io2, nothing, Int64(10))
NC.Messages.body_close!(body2)
NC.Messages.body_close!(body2)            # idempotent
@test NC.Messages.body_closed(body2) && isopen(io2)
close(io2)
end

@testitem "Res._servecontent: the response owns the file handle (#1021 step 4, #1049 step 3)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP
using Dates
const T = Nitro.Core.Types
const NC = Nitro.Core

# What a streamed file's answer does with its handle, the job `Res.adopt_file_body` did over
# `HTTP.servecontent`'s answer until #1049 step 3: a 200 or 206 gets Nitro's `SeekableFileBody`,
# which closes the handle once drained; a 304, 412 or 416 carries no body and closes it at once,
# or the descriptor would leak on the cheapest request a cached client makes. The bytes, headers
# and statuses themselves are held to `HTTP.servecontent` by test/servecontent_differential_tests.jl.
dir = mktempdir()
path = joinpath(dir, "big.bin")
write(path, UInt8[UInt8(i % 251) for i in 1:100_000])
tag = "W/\"v1\""
modtime = DateTime(2026, 1, 2, 3, 4, 5)
for (hdrs, status) in ((Pair{String,String}[], 200), (["Range" => "bytes=5-14"], 206),
                       (["If-None-Match" => tag], 304), (["If-Match" => "\"other\""], 412),
                       (["Range" => "bytes=999999-"], 416))
    io = open(path)
    resp = Nitro.Res._servecontent(Request("GET", "/f", hdrs), io; modtime, etag = tag,
                                   content_type = "application/octet-stream")
    @test resp.status == status
    if status in (200, 206)
        @test typeof(resp.body) === T.StreamedFileBody && resp.body.owns_io
        @test isopen(io)                                   # open until the body is drained
        buf = Vector{UInt8}(undef, 64 * 1024)
        total = 0
        while (n = NC.Messages.body_read!(resp.body, buf)) > 0
            total += n
        end
        @test total == resp.content_length
        @test !isopen(io)                                  # drained: closed
    else
        @test resp.body isa NC.Messages.EmptyBody
        @test !isopen(io)                                  # no body: closed at once
    end
end
# Released before it is drained (a client that left): the handle closes, once.
io = open(path)
resp = Nitro.Res._servecontent(Request("GET", "/f"), io)
NC.Messages.body_close!(resp.body)
NC.Messages.body_close!(resp.body)
@test NC.Messages.body_closed(resp.body) && !isopen(io)
end
