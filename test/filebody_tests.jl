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
