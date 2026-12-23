# `Nitro.MultipartReader(req)` (#1026): a streamed body read part by part, with nothing on disk.
@testitem "MultipartReader: parts as they arrive (#1026)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro
using Sockets

const MiB = 1024^2
const kept = Ref{Any}(nothing)
const spool_root = Ref("")
crc(io) = (h = UInt32(0); buf = Vector{UInt8}(undef, 1000);
           while !eof(io); n = readbytes!(io, buf); h = Base._crc32c(view(buf, 1:n), h); end; h)
throws(f) = try f(); "no" catch e; string(nameof(typeof(e))) end

# Each part another way of reading, by the text of its field name.
function describe_parts(req)
    out = IOBuffer()
    for part in Nitro.MultipartReader(req)
        print(out, part.name, "=", something(part.filename, "-"), ":")
        way = first(part.name)
        if way == 'a'
            print(out, bytes2hex(read(part)))
        elseif way == 'c'
            print(out, crc(part))
        elseif way == 'w'
            print(out, write(devnull, part))
        elseif way == 'n'
            print(out, String(read(part, 3)), "+", String(read(part)), eof(part))
        elseif way == 'b'
            first_byte = read(part, UInt8)
            ref = Ref{NTuple{2, UInt8}}(); read!(part, ref)
            print(out, first_byte, ref[], throws(() -> (read(part); read(part, UInt8))))
        end                                             # 's': skipped, read not at all
        isempty(spooled_files(spool_root[])) || print(out, "ON DISK")
        print(out, ";")
    end
    return Res.send(String(take!(out)))
end
function stale(req)
    r = Nitro.MultipartReader(req)
    p = first(iterate(r))
    iterate(r)
    return Res.send(string(throws(() -> read(p)), isopen(p)))
end
function shown(req)
    r = Nitro.MultipartReader(req)
    p = first(iterate(r))
    return Res.send(string(repr(r), repr(p)))
end
kind(req, info) = Res.json(Dict("kind" => string(info.kind)); status = info.status)

app = App(error_response = kind)
S = (; method = "POST", stream_body = true, max_body_bytes = 64MiB)
urlpatterns(app, "",
    path("/parts", describe_parts; S...),
    path("/early", req -> (for part in Nitro.MultipartReader(req); break; end; Res.send("early")); S...),
    path("/stale", stale; S...),
    path("/after", req -> (multipart(req); Res.send(throws(() -> Nitro.MultipartReader(req)))); S...),
    path("/before", req -> (Nitro.MultipartReader(req); Res.send(join([throws(() -> multipart(req)), throws(() -> getfiles(req)),
                                                                     throws(() -> Nitro.MultipartReader(req))], ","))); S...),
    path("/again", req -> (r = Nitro.MultipartReader(req); a = throws(() -> foreach(read, r)); Res.send(string(a, ",", throws(() -> iterate(r))))); S...),
    path("/keep", req -> (kept[] = first(iterate(Nitro.MultipartReader(req))); Res.send("kept")); S...),
    path("/show", shown; S...),
    path("/plain", req -> Res.send(throws(() -> Nitro.MultipartReader(req))); method = "POST"),
    path("/next", req -> Res.send("next")))

big = String(rand(UInt8('a'):UInt8('z'), 3MiB))
body = form(text_part("a", "text"), file_part("c", big; filename = "c.bin"), file_part("s", big), file_part("w", big),
            text_part("n", "abcdef"), text_part("b", "xyz"), file_part("a2", ""; filename = "empty"))
expected = "a=-:$(bytes2hex(codeunits("text")));c=c.bin:$(Base._crc32c(big));s=f.bin:;w=f.bin:$(3MiB);n=-:abc+deftrue;" *
           "b=-:120(0x79, 0x7a)EOFError;a2=empty:;"
# For the routes that leave the body unread: the server closes, and a client still sending a large one may
# get a reset in place of the answer.
small = form(text_part("a", "text"), file_part("c", "z"^1000), text_part("n", "more"))
kind_of(answer) = (answer[1], match(r"\"kind\":\"(\w+)\"", answer[2])[1])

with_server(app) do port, dir, server
    spool_root[] = dir
    @testset "declared and chunked, on one connection, and an epilogue" begin
        sock = Sockets.connect("127.0.0.1", port)
        epilogue = body * "e"^100_000
        for payload in (head_for("/parts", ncodeunits(body)) * body,
                        head_for("/parts", "Transfer-Encoding: chunked") * chunked(body; size = 70_001),
                        head_for("/parts", ncodeunits(epilogue)) * epilogue)
            write(sock, payload)
            @test read_response(sock)[1:2] == (200, expected)
        end
        write(sock, "GET /next HTTP/1.1\r\nHost: x\r\n\r\n")
        @test read_response(sock)[1:2] == (200, "next")
        close(sock)
    end
    post(target, b = body; kwargs...) = exchange(port, head_for(target, ncodeunits(b); kwargs...), b)
    @testset "leaving early closes the connection" begin
        status, text, head = post("/early", form(text_part("a", "text"), file_part("c", "z"^300_000)))   # more than one read
        @test (status, text) == (200, "early") && occursin(r"(?i)connection: *close", head)
    end
    @testset "one reader of the body" begin
        @test post("/after")[2] == "ArgumentError"
        @test post("/before", small)[2] == "ArgumentError,ArgumentError,ArgumentError"
        @test post("/plain")[2] == "ArgumentError"
        @test post("/stale", small)[2] == "ArgumentErrorfalse"
    end
    @testset "the loop ends only on a whole, well-formed body" begin
        @test kind_of(post("/parts", file_part("s", big))) == (400, "validation")          # no closing delimiter
        @test kind_of(post("/parts", "garbage")) == (400, "validation")
        @test post("/again", file_part("s", big))[2] == "ValidationError,ValidationError"  # and says so again
        long = form(file_part("s", "x"^(64MiB)))       # over the cap by its framing
        @test kind_of(exchange(port, head_for("/parts", "Transfer-Encoding: chunked"), chunked(long; size = MiB))) == (413, "body_too_large")
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/parts", ncodeunits(body)), body[1:2MiB])
        closewrite(sock)
        @test kind_of(read_response(sock)) == (400, "body_incomplete")
        close(sock)
    end
    @testset "no parts" begin
        @test post("/parts", "")[1:2] == (200, "")
        @test post("/parts", "hello"; type = "text/plain")[1:2] == (200, "")
        @test post("/parts", form())[1:2] == (200, "")
    end
    @testset "a part kept after the response" begin
        @test post("/keep", small)[2] == "kept"
        @test throws(() -> read(kept[])) == "BodyReadError"
    end
    @test !occursin("c.bin", post("/show", form(file_part("c", "x"; filename = "c.bin")))[2])
end

@testset "in process" begin
    call(target, b = body) = Nitro.text(internalrequest(app,
        Nitro.Request("POST", target, ["Content-Type" => "multipart/form-data; boundary=$B"], b)))
    spool_root[] = mktempdir()
    @test call("/parts") == expected
    @test call("/after") == "ArgumentError"
    @test call("/before") == "ArgumentError,ArgumentError,ArgumentError"
    @test occursin("validation", call("/parts", file_part("s", big)))
end
@test Base.ispublic(Nitro, :MultipartReader) && !Base.isexported(Nitro, :MultipartReader)
end

@testitem "MultipartReader: the parser corpora, against multipart (#1026)" tags=[:core] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro
using Random

# In process, with reads of random sizes; the socket's own cuts are `multipart_parser_tests.jl`'s.
rng = Xoshiro(rand(RandomDevice(), UInt64))
@info "MultipartReader corpora" rng
function by_parts(req)
    out = Dict{String, Vector{String}}()
    for part in Nitro.MultipartReader(req)
        buf = UInt8[]
        while !eof(part)
            append!(buf, read(part, rand(rng, 1:50)))
        end
        push!(get!(() -> String[], out, string(part.filename !== nothing, part.name)), bytes2hex(buf))
    end
    return Res.json(out)
end
function whole(req)
    out = Dict{String, Vector{String}}()
    for (name, v) in multipart(req)
        files = v isa FormFile || v isa Vector{FormFile}
        out[string(files, name)] = [bytes2hex(x isa FormFile ? read(x) : codeunits(x)) for x in (v isa Vector ? v : [v])]
    end
    return Res.json(out)
end
app = App()
urlpatterns(app, "", path("/r", by_parts; method = "POST", stream_body = true), path("/w", whole; method = "POST"))
pieces = ["--$B", "\r\n", "--", "-", "\r", "\n", "x", "Content-Disposition: form-data; name=\"a\"", "\r\n\r\n",
          "Content-Disposition: form-data; name=\"b\"; filename=\"f\"", "\r\n--$B\r\n", "\r\n--$B--\r\n", "\r\n--XbOu"]
answers = Int[]
for _ in 1:3000
    n = rand(rng, 0:6)
    b = "--$B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n" * join(rand(rng, pieces, n)) *
        (rand(rng, Bool) ? "\r\n--$B--\r\n" : "")
    r, w = (internalrequest(app, Nitro.Request("POST", t, ["Content-Type" => "multipart/form-data; boundary=$B"], b)) for t in ("/r", "/w"))
    push!(answers, w.status)
    # A name with both files and texts keeps only its files in `multipart`; the reader gives both.
    same = r.status == w.status && (w.status != 200 || all(p -> get(Nitro.json(r), p[1], nothing) == p[2], Nitro.json(w)))
    same || (@test (b, r.status) == (b, w.status); break)
end
@test count(==(200), answers) > 300 && count(==(400), answers) > 300
end
