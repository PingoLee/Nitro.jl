@testitem "Protobuf extension" tags=[:extension] setup=[NitroCommon] begin
using HTTP
using ProtoBuf
using Nitro: Nitro, protobuf, App, urlpatterns, path, internalrequest, ProtoBuffer

include(".messages/people_pb.jl");
using .people_pb: People, Person

include(".messages/test_pb.jl");
using .test_pb: MyMessage 

@testset "Protobuf decoder test" begin
    message = MyMessage(-1, ["a", "b"])
    req::Request = protobuf(message, "/data")

    decoded_msg = protobuf(req, MyMessage)

    @test decoded_msg isa MyMessage
    @test decoded_msg.a == -1
    @test decoded_msg.b == ["a", "b"]
end

@testset "a protobuf string is valid UTF-8, or the body is refused (#1165)" begin
    encoded(msg) = Vector{UInt8}(protobuf(msg, "/data").body)
    app = App()
    seen = Ref{Any}(nothing)
    urlpatterns(app, "", path("/message", (req, m::ProtoBuffer{MyMessage}) -> (seen[] = m.payload; "ok"); method = "POST"),
                         path("/people", (req, p::ProtoBuffer{People}) -> (seen[] = p.payload; "ok"); method = "POST"))
    send(target, bytes) = (seen[] = nothing;
        internalrequest(app, Request("POST", target, ["Content-Type" => "application/protobuf"], bytes)).status)
    # A repeated string field, and one in a nested message.
    for bad in ("\xff", "S3CR3T\xe9", "\xed\xa0\x80")
        bytes = encoded(MyMessage(-1, ["ok", bad]))
        @test send("/message", bytes) == 400
        @test seen[] === nothing
        @test send("/people", encoded(People([Person(bad, 20)]))) == 400
        err = try protobuf(Request("POST", "/data", [], bytes), MyMessage); nothing catch e; e end
        @test err isa ArgumentError && err.msg == "protobuf string field is not valid UTF-8"
    end
    @test send("/message", encoded(MyMessage(-1, ["é 😀", ""]))) == 200
    @test seen[].b == ["é 😀", ""]
end

@testset "Protobuf People Decoder test" begin
    message = People([
        Person("John Doe", 20),
        Person("Jane Doe", 25),
        Person("Alice", 30),
        Person("Bob", 35),
        Person("Charlie", 40)
    ])

    req::Request = protobuf(message, "/data", method="POST")

    decoded_msg = protobuf(req, People)

    @test decoded_msg isa People
    for person in decoded_msg.people
        @test person isa Person
    end
end


@testset "Protobuf encoder test" begin

    message = MyMessage(-1, ["a", "b"])
    response = protobuf(message)

    @test response isa Response
    @test response.status == 200
    @test response.body isa Vector{UInt8}
    @test Nitro.header(response, "Content-Type") == "application/octet-stream"
    @test Nitro.header(response, "Content-Length") == string(sizeof(response.body))
end


@testset "Protobuf People encoder test" begin
    message = People([
        Person("John Doe", 20),
        Person("Jane Doe", 25),
        Person("Alice", 30),
        Person("Bob", 35),
        Person("Charlie", 40)
    ])

    response = protobuf(message)

    @test response isa Response
    @test response.status == 200
    @test response.body isa Vector{UInt8}
    @test Nitro.header(response, "Content-Type") == "application/octet-stream"
    @test Nitro.header(response, "Content-Length") == string(sizeof(response.body))
end

@testset "protobuf(msg) builds through the field constructor, headers as before (#541)" begin
    message = MyMessage(-1, ["a", "b"])
    # What it did before #541: HTTP.jl's constructor with the caller's headers, then two
    # `setheader`s (HTTP.jl's `Response` was Nitro's until #1049 step 5b; it stays the baseline).
    function positional(content, headers)
        io = IOBuffer(); encode(ProtoEncoder(io), content); body = take!(io)
        response = HTTP.Response(200, headers, body = body)
        HTTP.setheader(response, "Content-Type" => "application/octet-stream")
        HTTP.setheader(response, "Content-Length" => string(sizeof(body)))
        return response
    end
    noheaders = Pair{String,String}[]
    @testset let ours = allocs(() -> protobuf(message; headers = noheaders); calls = 1000),
                 before = allocs(() -> positional(message, noheaders); calls = 1000)
        @test ours.count + 3 <= before.count
    end
    for headers in (noheaders, ["X-A" => "1"], ["Set-Cookie" => "a=1", "Set-Cookie" => "b=2"],
                    ["Content-Type" => "text/plain"], Dict("X-D" => "1"))
        ours = protobuf(message; headers)
        @test ours.headers.entries == positional(message, headers).headers.entries
        # The builder's own type still wins over a caller's, as it always did.
        @test Nitro.header(ours, "Content-Type") == "application/octet-stream"
    end
    # A single `Pair`, or a `Vector{Any}` (`Any[...]`, or pairs `push!`ed onto a `[]`), matched
    # none of HTTP's header-taking constructors, so it landed in the positional BODY slot and the
    # `body` keyword overrode it: the headers were dropped without a word. They are headers now.
    @test Nitro.header(protobuf(message; headers = "X-P" => "1"), "X-P") == "1"
    untyped = []
    push!(untyped, "X-U" => "1", ("X-T", "2"))
    resp = protobuf(message; headers = untyped)
    @test Nitro.header(resp, "X-U") == "1"
    @test Nitro.header(resp, "X-T") == "2"
    @test Nitro.header(resp, "Content-Type") == "application/octet-stream"
end

# -- #325: the decode is bounded ---------------------------------------------------------------
#
# `test_pb` and `people_pb` were generated by ProtoBuf.jl 1.0.15, whose sub-message decoding
# upstream replaces with its own decoder; `bounds_pb` is current codegen, which keeps the decoder
# it is given, and carries the field shapes the old two lack. Both styles have to hold.
#
# Every rejected body below decodes WITHOUT complaint on the unbounded decoder, or allocates its
# claimed length first -- so none of these passes unless the bound is there. Nothing nests past
# 1,000 levels: an unbounded decode of the overflow-depth bodies (a million group tags, 200,000
# nested `Node`s) takes the process down, so a regressed bound must fail an assertion here rather
# than kill the test worker (#254, #301). The cap is checked on the way in at level 101, so a
# deeper body adds nothing but that risk.
include(".messages/bounds_pb.jl");
using .bounds_pb: Blob, Node, Holder
include(".messages/bounds2_pb.jl");      # proto2, for `required` message fields
using .bounds2_pb: Point, Line, Drawing, Tag, Labeled, Row, Table, Bag, Box
include(".messages/bounds3_pb.jl");      # proto2, `parametrize_oneofs = true`
using .bounds3_pb: Mark, Choice, Grouped

@testset "Protobuf bounded decoding (#325)" begin
    req(bytes) = Request("POST", "/data", [], bytes)
    decoded(bytes, T) = protobuf(req(bytes), T)
    refused(bytes, T) = try
        protobuf(req(bytes), T)
        "decoded"
    catch e
        e isa ArgumentError ? e.msg : "threw $(typeof(e))"
    end
    varint(n) = (o = UInt8[]; while n >= 0x80; push!(o, UInt8(n & 0x7f) | 0x80); n >>= 7; end; push!(o, UInt8(n)); o)
    groups(n) = vcat(fill(0x1b, n), fill(0x04, n))     # field 3, START_GROUP ... END_GROUP
    # `n` nested `Node.child`s, built outside-in: each level's prefix is the length of the rest.
    function nodes(n)
        len = zeros(Int, n + 1)
        for k in 1:n
            len[k+1] = 1 + length(varint(len[k])) + len[k]
        end
        body = UInt8[]
        for k in n:-1:1
            push!(body, 0x12); append!(body, varint(len[k]))
        end
        return body
    end

    PREFIX = "protobuf length prefix exceeds the remaining body"
    DEPTH  = "protobuf message nests deeper than 100 levels"

    @testset "a length prefix longer than the body is refused before it is allocated" begin
        # `0a` = field 1, length-delimited; `80 80 80 20` = 64 MiB; `ff ff ff ff 0f` = 4 GiB.
        @test refused(UInt8[0x0a, 0x80, 0x80, 0x80, 0x20], Person) == PREFIX
        @test refused(UInt8[0x0a, 0xff, 0xff, 0xff, 0xff, 0x0f], Person) == PREFIX
        # Inside a sub-message, which the old codegen decodes on a decoder upstream builds.
        @test refused(UInt8[0x0a, 0x05, 0x0a, 0x80, 0x80, 0x80, 0x20], People) == PREFIX
        # `MyMessage`'s field 1 is `sint32` and decodes as a varint whatever the wire type says;
        # its string is field 2.
        @test refused(UInt8[0x12, 0x80, 0x80, 0x80, 0x20], MyMessage) == PREFIX
        # Packed fixed-width runs allocate from the prefix too.
        for tag in (0x12, 0x1a, 0x22)                    # fixed32, float, bool
            @test refused(UInt8[tag, 0x80, 0x80, 0x80, 0x20], Blob) == PREFIX
        end

        # Upstream allocates the 64 MiB and only then finds the body short.
        # The minimum of 5 runs (`allocs`, #511).
        attempt(bytes) = try protobuf(req(bytes), Person) catch e; e end
        body = UInt8[0x0a, 0x80, 0x80, 0x80, 0x20]
        @testset let refusal = allocs(() -> attempt(body))
            @test refusal.bytes < 2^20
        end
    end

    @testset "a lying prefix is refused, not silently truncated" begin
        # A `bytes` field claiming 16 bytes with 2 present decoded upstream as `[0x01, 0x02]`.
        @test refused(UInt8[0x0a, 0x10, 0x01, 0x02], Blob) == PREFIX
        # So did an unknown length-delimited field (field 4 here) -- skipped as far as it could go.
        @test refused(UInt8[0x22, 0x80, 0x80, 0x80, 0x20], MyMessage) == PREFIX
        @test refused(UInt8[0x12, 0x05, 0x01, 0x00, 0x00, 0x00, 0x02], Blob) ==
              "protobuf packed field length is not a multiple of its element size"
    end

    @testset "nesting is capped at 100 levels" begin
        # Unknown groups, skipped: the recursion needs no schema at all.
        @test decoded(groups(100), MyMessage) isa MyMessage
        @test refused(groups(101), MyMessage) == DEPTH
        @test refused(groups(1_000), MyMessage) == DEPTH
        # A recursive message, current codegen.
        n = decoded(nodes(100), Node)
        @test n isa Node
        @test refused(nodes(101), Node) == DEPTH
        # One counter across both codegens and both kinds of nesting: `People` > `Person` puts
        # the groups one level down.
        inside_person(g) = (inner = groups(g); vcat(0x0a, varint(length(inner)), inner))
        @test decoded(inside_person(99), People) isa People
        @test refused(inside_person(100), People) == DEPTH
    end

    @testset "a body may cause 16 merges of singular sub-messages" begin
        MERGES = "protobuf body merges repeated singular sub-message fields more than 16 times"
        # Each repeat is `blob { fx: [1] }`; every merge after the first re-copies `fx`, so the
        # uncapped cost grows with the square of the body.
        repeats(n) = repeat(UInt8[0x0a, 0x05, 0x15, 0x01, 0x00, 0x00, 0x00], n)
        h = decoded(repeats(17), Holder)
        @test h.blob.fx == fill(UInt32(1), 17)
        @test refused(repeats(18), Holder) == MERGES
        # The count is per BODY, across fields and levels. Each level below carries an empty
        # `child` (`12 00`), then its real `child`, which merges into it: one merge per level, and
        # no field anywhere appears more than twice. (Empty first, not last: upstream's
        # `_merge_structs` has no method for a set sub-message merged with an unset one.)
        merge_per_level(n) = foldl((inner, _) -> vcat(0x12, 0x00, 0x12, varint(length(inner)), inner),
                                   1:n; init = UInt8[])
        @test decoded(merge_per_level(16), Node) isa Node
        @test refused(merge_per_level(17), Node) == MERGES
    end

    @testset "proto2 required sub-messages are not mistaken for merges" begin
        # Current codegen holds a `required` message field in a plain `Ref{T}()`, which for a
        # `T` laid out inline with no pointer reads as assigned before the field is seen. Counted
        # as a merge, 9 two-point lines -- 18 first occurrences, no repeats -- were refused. Whether
        # this round-trip holds depends on that unwritten memory, so it is not the test that the
        # buffer is never read: the `#685` testset below is.
        drawing = Drawing([Line(Point(i, i), Point(-i, 2i)) for i in 1:40])
        back = protobuf(protobuf(drawing, "/data"), Drawing)
        @test length(back.lines) == 40
        @test back.lines[end].b == Point(-40, 80)
        # Not only isbits types: `Labeled` holds an optional sub-message, a `Union{Nothing, Tag}`
        # field, and is still inline and pointer-free.
        table = Table([Row(Labeled(iseven(i) ? Tag(i) : nothing, i)) for i in 1:40])
        back = protobuf(protobuf(table, "/data"), Table)
        @test [r.item.k for r in back.rows] == 1:40
        @test back.rows[40].item.tag == Tag(40) && back.rows[39].item.tag === nothing
    end

    @testset "a proto2 required inline sub-message's first occurrence never reads its buffer (#685)" begin
        # The `Ref{T}()` codegen allocates for such a field is never written before its first
        # occurrence, and what it holds depends on the optimization level: the test above passed
        # at `-O2` and failed at `-O0`. Filling the buffer first makes the read visible at every
        # level: a set `tag` merged with the `nothing` below has no upstream method. The unset one
        # is a control -- upstream merges a real `nothing` with `nothing` fine, so it passes either
        # way -- and stays to show the result never depends on what the buffer held.
        ext = Base.get_extension(Nitro, :ProtoBufExt)
        body = protobuf(Labeled(nothing, 2)).body
        for garbage in (Labeled(nothing, 1), Labeled(Tag(7), 1))
            r = Ref{Labeled}(garbage)
            ProtoBuf.Codecs.decode!(ext._BoundedDecoder(IOBuffer(vcat(varint(length(body)), body))), r)
            @test r[] == Labeled(nothing, 2)
            r = Ref{Labeled}(garbage)
            ProtoBuf.Codecs.decode!(ext._BoundedDecoder(IOBuffer(vcat(body, 0x04))), r, Val{:group})
            @test r[] == Labeled(nothing, 2)
        end
    end

    @testset "repeats of a proto2 required inline sub-message are merged and counted (#685)" begin
        # Each repeat is `item { tag { id: i }, k: i }`. A set `tag` each time, because upstream's
        # merge has no method for a set optional sub-message followed by an unset one.
        item(i) = (b = protobuf(Labeled(Tag(i), i)).body; vcat(0x0a, varint(length(b)), b))
        repeats(n) = reduce(vcat, item(i) for i in 1:n)
        MERGES = "protobuf body merges repeated singular sub-message fields more than 16 times"
        @test decoded(repeats(17), Row).item == Labeled(Tag(17), 17)
        @test refused(repeats(18), Row) == MERGES
        # The same through the group form, which no generated fixture reaches: 17 occurrences on
        # one buffer are 16 merges, and the 18th is refused.
        ext = Base.get_extension(Nitro, :ProtoBufExt)
        group(i) = vcat(protobuf(Labeled(Tag(i), i)).body, 0x04)
        d = ext._BoundedDecoder(IOBuffer(reduce(vcat, group(i) for i in 1:18)))
        r = Ref{Labeled}()
        for _ in 1:17
            ProtoBuf.Codecs.decode!(d, r, Val{:group})
        end
        @test r[] == Labeled(Tag(17), 17)
        @test_throws ArgumentError(MERGES) ProtoBuf.Codecs.decode!(d, r, Val{:group})
    end

    @testset "ProtoBuf.jl behavior the required-field decode relies on (#685)" begin
        PBC = ProtoBuf.Codecs
        # Upstream tells a repeat from a first occurrence with `isassigned`, and an inline
        # pointer-free `T`'s ref reads assigned before any write. If the first flips to `false`,
        # upstream stopped merging first occurrences into unwritten memory and `filled` may be
        # unnecessary; if the second flips to `true`, `isassigned` is no longer a sound repeat
        # test for the pointer types `_untracked` leaves to it. Reported upstream as
        # https://github.com/JuliaIO/ProtoBuf.jl/issues/306: if the first flips, check there
        # whether the decode changed before removing `filled`.
        @test isassigned(Ref{Labeled}())
        @test !isassigned(Ref{Bag}())
        # `_untracked`'s predicate, both halves. `Bag` holds a `Vector`, so it is still inline
        # and only `datatype_pointerfree` sends it to `isassigned`. If either value flips, a type
        # goes to the wrong side of the split: an inline type to `isassigned` reads unwritten
        # memory again, and a pointer type to `filled` loses nothing but grows the record.
        @test Base.allocatedinline(Labeled) && Base.datatype_pointerfree(Labeled)
        @test Base.allocatedinline(Bag) && !Base.datatype_pointerfree(Bag)
        # The methods the ext's `invoke`s name are upstream's, in its own `decode.jl`. If a bump
        # moves or renames them, the `invoke` resolves elsewhere or fails, and the repeat path no
        # longer merges the way `_repeat` assumes -- this fails first, by name.
        for sig in (Tuple{PBC.AbstractProtoDecoder, Base.RefValue{Labeled}},
                    Tuple{PBC.AbstractProtoDecoder, Base.RefValue{Labeled}, Type{Val{:group}}})
            m = which(PBC.decode!, sig)
            @test m.module === PBC && basename(string(m.file)) == "decode.jl"
        end
    end

    @testset "first occurrences are recorded per message, not per body (#685)" begin
        # One live record per row would hold every row's buffer until the body ends; leaving each
        # row's message drops what it recorded.
        ext = Base.get_extension(Nitro, :ProtoBufExt)
        table = Table([Row(Labeled(nothing, i)) for i in 1:1_000])
        d = ext._BoundedDecoder(IOBuffer(protobuf(table).body))
        back = ProtoBuf.Codecs.decode(d, Table)
        @test [r.item.k for r in back.rows] == 1:1_000
        @test isempty(d.filled) && d.level[] == 0 && d.depth[] == 0 && d.pending == [0]
    end

    @testset "a proto2 required sub-message that can hold a vector is still capped" begin
        # The other half of the line drawn above: `Bag` holds a vector, so its merges are the
        # quadratic kind, and its `Ref{Bag}()` reads unassigned until the first occurrence.
        box(n) = repeat(UInt8[0x0a, 0x05, 0x0d, 0x01, 0x00, 0x00, 0x00], n)   # bag { v: [1] }
        @test protobuf(req(box(17)), Box).bag.v == fill(UInt32(1), 17)
        @test refused(box(18), Box) ==
              "protobuf body merges repeated singular sub-message fields more than 16 times"
    end

    @testset "a body that omits a proto2 required sub-message is refused (#691)" begin
        # Generated code reads a required field's `Ref{T}()` when the message ends, sent or not.
        # For `Row.item`, inline and pointer-free, that is memory nothing wrote, and `show` on the
        # result segfaulted at -O0 and -O2 alike; `Box.bag` holds a vector and threw
        # `UndefRefError`. No assertion here reads a value decoded from a body that omits a field,
        # so none of them depends on what that memory held.
        MISSING = "protobuf message is missing a required sub-message field"
        @test refused(UInt8[], Row) == MISSING
        @test refused(UInt8[], Box) == MISSING
        @test refused(UInt8[], Line) == MISSING
        # `Line` needs `a` (field 1) and `b` (field 2). A repeat of `a` is a merge, not `b`.
        @test refused(UInt8[0x0a, 0x00], Line) == MISSING
        @test refused(UInt8[0x0a, 0x00, 0x0a, 0x00], Line) == MISSING
        @test refused(UInt8[0x12, 0x00], Line) == MISSING
        @test decoded(UInt8[0x0a, 0x00, 0x12, 0x00], Line) == Line(Point(0, 0), Point(0, 0))
        # At any depth: a `Table` row that is itself missing its `item`.
        @test refused(UInt8[0x0a, 0x00], Table) == MISSING
        @test [r.item.k for r in decoded(UInt8[0x0a, 0x02, 0x0a, 0x00], Table).rows] == [0]
        # The group form on a decoder built directly: a group that closes at once.
        ext = Base.get_extension(Nitro, :ProtoBufExt)
        group_row() = ProtoBuf.Codecs.decode(ext._BoundedDecoder(IOBuffer(UInt8[0x04])),
                                             Ref{Row}, Val{:group})
        @test_throws ArgumentError(MISSING) group_row()

        # What each message must receive. If this drifts from the codegen, valid bodies are
        # refused (a count too high) or a missing field passes again (too low): fixtures with
        # none, one and two required sub-messages, an optional one, and repeated ones.
        @test [ext._required_count(T) for T in (Row, Line, Box)] == [1, 2, 1]
        @test all(iszero ∘ ext._required_count,
                  (Labeled, Table, Drawing, Point, Tag, Bag, Node, Holder, Blob, People, Person))
        # A parametric message is named by its `UnionAll`; its oneof is never required.
        @test [ext._required_count(T) for T in (Choice, Choice{Nothing}, Choice{OneOf{Int32}})] ==
              [1, 1, 1]

        # `Choice` with a oneof and its required `mark`, and without the oneof: both decode
        # through the `UnionAll`. Each body leaves out `mark`, then everything.
        c = decoded(UInt8[0x08, 0x03, 0x1a, 0x02, 0x08, 0x01], Choice)
        @test c.mark == Mark(1) && c.pick.name === :n && c.pick[] == 3
        @test decoded(UInt8[0x1a, 0x02, 0x08, 0x01], Choice).mark == Mark(1)
        @test refused(UInt8[0x08, 0x03], Choice) == MISSING
        @test refused(UInt8[], Choice) == MISSING
        # A required group, holding a required message: the group form of the first-occurrence
        # count, which a valid body needs to reach zero. Then the group without `gm`, and no group.
        @test decoded(UInt8[0x0b, 0x12, 0x02, 0x08, 0x01, 0x04], Grouped).g.gm == Mark(1)
        @test refused(UInt8[0x0b, 0x04], Grouped) == MISSING
        @test refused(UInt8[], Grouped) == MISSING

        # Through the extractor, which turns the refusal into a 400.
        app = App(mod = @__MODULE__)
        urlpatterns(app, "",
            path("/row", function(req, data::ProtoBuffer{Row})
                return string(data.payload.item.k)
            end, method = "POST"),
        )
        post(body) = internalrequest(app, Request("POST", "/row", ["Content-Type" => "application/protobuf"], body))
        @test post(UInt8[]).status == 400
        r = post(protobuf(Row(Labeled(nothing, 5))).body)
        @test r.status == 200 && String(r.body) == "5"
    end

    @testset "a packed run after an unpacked element keeps both" begin
        # Upstream sized the packed run from the vector's grown capacity, so the elements it
        # returned after the unpacked one were uninitialized memory.
        b = decoded(UInt8[0x15, 7, 0, 0, 0, 0x12, 0x08, 1, 0, 0, 0, 2, 0, 0, 0], Blob)
        @test b.fx == UInt32[7, 1, 2]
        b = decoded(UInt8[0x1d, 0x00, 0x00, 0x80, 0x3f, 0x1a, 0x04, 0x00, 0x00, 0x00, 0x40], Blob)
        @test b.fl == Float32[1, 2]
    end

    @testset "well-formed messages still round-trip" begin
        blob = Blob(UInt8[1, 2, 3], UInt32[1, 2], Float32[1.5], [true, false])
        for r in (protobuf(protobuf(blob, "/data"), Blob), protobuf(protobuf(blob), Blob))
            @test (r.data, r.fx, r.fl, r.flags) == (blob.data, blob.fx, blob.fl, blob.flags)
        end
        chain = protobuf(protobuf(Node(1, Node(2, Node(3, nothing))), "/data"), Node)
        @test (chain.x, chain.child.x, chain.child.child.x, chain.child.child.child) == (1, 2, 3, nothing)
    end
end

@testset "ProtoBuffer{T} needs a protobuf media type (#1145)" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/message", (req, m::ProtoBuffer{MyMessage}) -> string(m.payload.a); method = "POST"))
    body = protobuf(MyMessage(7, ["a"])).body
    send(headers) = internalrequest(app, Request("POST", "/message", headers, body)).status
    # What a cross-site page can send without a preflight, and what is simply something else.
    for headers in ([], ["Content-Type" => ""], ["Content-Type" => "text/plain"],
                    ["Content-Type" => "application/x-www-form-urlencoded"], ["Content-Type" => "application/json"],
                    ["Content-Type" => "application/protobufx"], ["Content-Type" => "text/x+protobuf"],
                    ["Content-Type" => "+protobuf"], ["Content-Type" => String(UInt8[0xff, 0x2f])])
        @test send(headers) == 415
    end
    for type in ("application/octet-stream", "application/protobuf", "application/x-protobuf",
                 "Application/Protobuf; proto=x.Y", "application/vnd.google.protobuf", "application/vnd.x+proto",
                 "application/vnd.x+protobuf")
        @test send(["Content-Type" => type]) == 200
    end
    @test Nitro.text(internalrequest(app, protobuf(MyMessage(7, ["a"]), "/message"))) == "7"
    # The function reads whatever it is given, as `json(req, T)` does.
    @test protobuf(Request("POST", "/", [], body), MyMessage).a == 7
end

end
