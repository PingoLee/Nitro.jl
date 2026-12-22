# `FormFile`, in memory and on disk (#1026). Nothing in Nitro produces one on disk yet, so the tests
# build it: `spooled` is what a streamed body will do with a large part.
@testitem "FormFile: in memory and on disk (#1026)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using JSON

const BP = Nitro.Core.Util.BodyParsers
const BYTES = UInt8[0x00:0xff; 0x0d; 0x0a]

function spooled(dir, bytes = BYTES; name = "doc", filename = "a.bin")
    path = joinpath(dir, "spool-" * string(rand(BP.Random.RandomDevice(), UInt64); base = 16))
    write(path, bytes)
    chmod(path, 0o600)
    return FormFile(name, filename, "application/octet-stream", UInt8[], BP.SpoolFile(path, Int64(length(bytes))))
end
in_memory(bytes = BYTES) = FormFile("doc", "a.bin", "application/octet-stream", bytes)
message(f) = try f(); "" catch e; sprint(showerror, e) end

@testset "one concrete type, and the constructor and `data` that existed" begin
    @test isconcretetype(FormFile)
    f = in_memory()
    @test f.data === BYTES
    @test (f.name, f.filename, f.content_type) == ("doc", "a.bin", "application/octet-stream")
    @test propertynames(f) == (:name, :filename, :content_type, :data)
    @test f == in_memory()
    @test @inferred((f -> f.data)(f)) === BYTES
    @test FormFile("n", "f", "t", UInt8[]).data == UInt8[]
end

@testset "reading: $what" for (what, make) in ("in memory" => (_ -> in_memory()), "on disk" => spooled)
    mktempdir() do dir
        f = make(dir)
        @test @inferred(filesize(f)) === Int64(length(BYTES))
        @test @inferred(read(f)) == BYTES
        @test open(read, f) == BYTES
        io = open(f)
        @test read(io, 3) == BYTES[1:3]
        @test !iswritable(io)
        close(io)
        # A copy: what a caller does to it reaches no other reader.
        fill!(read(f), 0xaa)
        @test read(f) == BYTES
        text = FormFile("t", "t.txt", "text/plain", collect(codeunits("olá")))
        @test read(text, String) == "olá" && read(text, String) == "olá"
    end
end

@testset "`data` on disk throws and names the replacement" begin
    mktempdir() do dir
        f = spooled(dir)
        @test_throws ArgumentError f.data
        @test occursin("read(f)", message(() -> f.data))
        @test !occursin(dir, message(() -> f.data))
    end
end

@testset "mv: $what" for (what, make) in ("in memory" => (_ -> in_memory()), "on disk" => spooled)
    mktempdir() do dir
        f = make(dir)
        dest = joinpath(dir, "kept.bin")
        write(dest, "already here")
        @test_throws ArgumentError mv(f, dest)
        @test read(dest, String) == "already here"
        @test read(f) == BYTES                         # a refused move loses nothing

        @test mv(f, dest; force = true) == dest
        @test read(dest) == BYTES
        @test read(f) == BYTES
        Sys.iswindows() || @test filemode(dest) & 0o777 == 0o600

        g = make(dir)
        fresh = joinpath(dir, "fresh.bin")
        mv(g, fresh)
        @test read(fresh) == BYTES

        # `Base.mv(…; force = true)` would delete a directory and everything in it.
        sub = mkdir(joinpath(dir, "sub"))
        write(joinpath(sub, "precious"), "x")
        @test_throws ArgumentError mv(make(dir), sub)
        @test_throws ArgumentError mv(make(dir), sub; force = true)
        @test isfile(joinpath(sub, "precious"))

        # A failed move leaves nothing at the destination, and the file is still readable.
        h = make(dir)
        @test_throws Exception mv(h, joinpath(dir, "no", "such", "dir"))
        @test read(h) == BYTES
        @test !any(endswith(".part"), readdir(dir))
        if !Sys.iswindows()
            # A dangling link is something at that name: not followed, not replaced.
            link = joinpath(dir, "link")
            symlink(joinpath(dir, "elsewhere"), link)
            @test_throws ArgumentError mv(h, link)
            @test !ispath(joinpath(dir, "elsewhere"))
        end
    end
end

@testset "two moves to one name: one wins" begin
    mktempdir() do dir
        files = [spooled(dir, fill(UInt8(k), 1000)) for k in 1:8]
        dest = joinpath(dir, "one")
        won = fetch.([Threads.@spawn(try mv(f, dest); true catch e; e isa ArgumentError || rethrow(); false end) for f in files])
        @test count(won) == 1
        @test read(dest) == fill(UInt8(findfirst(won)), 1000)
    end
end

@testset "mv across file systems" begin
    if Sys.islinux() && isdir("/dev/shm") && stat("/dev/shm").device != stat(tempdir()).device
        mktempdir() do dir
            mktempdir("/dev/shm") do other
                f = spooled(dir)
                source = getfield(f, :spool).path
                dest = joinpath(other, "kept.bin")
                mv(f, dest)
                @test read(dest) == BYTES
                @test !ispath(source)
                @test filemode(dest) & 0o777 == 0o600
                @test_throws ArgumentError mv(spooled(dir), dest)
                mv(spooled(dir, UInt8[1, 2]), dest; force = true)
                @test read(dest) == UInt8[1, 2]
                @test readdir(other) == ["kept.bin"]
            end
        end
    else
        @info "one file system here: the cross-device move is not exercised"
    end
end

@testset "the request's cleanup, and what mv keeps from it" begin
    mktempdir() do dir
        f = spooled(dir)
        spool = getfield(f, :spool)
        @test BP._release_spool!(spool)
        @test isempty(readdir(dir))
        for gone in (() -> read(f), () -> open(f), () -> mv(f, joinpath(dir, "x")))
            @test_throws ArgumentError gone()
            @test occursin("mv(f, dest)", message(gone))
            @test !occursin(dir, message(gone))
        end
        @test filesize(f) == length(BYTES)
        @test BP._release_spool!(spool)                # again: nothing to do

        g = spooled(dir)
        dest = joinpath(dir, "kept")
        mv(g, dest)
        @test BP._release_spool!(getfield(g, :spool))
        @test read(dest) == BYTES
        @test_throws ArgumentError mv(g, joinpath(dir, "again"))
        @test read(g) == BYTES

        h = spooled(dir)
        @test_throws Exception mv(h, joinpath(dir, "no", "dir"))
        BP._release_spool!(getfield(h, :spool))        # a failed move leaves the file the request's
        @test readdir(dir) == ["kept"]
    end
end

@testset "a request that ends during an mv" begin
    mktempdir() do dir
        # The mv then fails: nobody else is left to remove the file.
        f = spooled(dir)
        spool = getfield(f, :spool)
        @atomic spool.state = BP._SPOOL_MOVING
        @test BP._release_spool!(spool)
        @test length(readdir(dir)) == 1
        BP._unmove_spool!(spool)
        @test isempty(readdir(dir))
        @test_throws ArgumentError read(f)
        # The system's message names the file; Nitro's does not.
        g = spooled(dir)
        failure = try mv(g, joinpath(dir, "no", "such", "place"); force = true); nothing catch e; e end
        @test failure isa Union{Base.IOError, SystemError}
        @test !occursin(dir, sprint(showerror, failure)) && occursin("mv(f, dest)", sprint(showerror, failure))
        @test read(g) == BYTES
    end
end

@testset "displayed without content or path" begin
    mktempdir() do dir
        secret = Vector{UInt8}("top-secret-content")
        for f in (FormFile("doc", "a.bin", "x/y", secret), spooled(dir, secret))
            for shown in (repr(f), repr(MIME"text/plain"(), f), repr([f]), repr(Files(f)))
                @test occursin("a.bin", shown) && occursin("18 bytes", shown)
                @test !occursin("top-secret", shown) && !occursin("0x74", shown)
                @test !occursin(basename(dir), shown)
            end
        end
        json = JSON.json(spooled(dir, secret))
        @test !occursin(basename(dir), json) && occursin("\"size\":18", json)
        @test JSON.parse(JSON.json(FormFile("n", "f", "t", UInt8[1, 2])))["data"] == [1, 2]
    end
end
end

@testitem "FormFile on disk through getfiles, Files and MultipartForm (#1026)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro

const BP = Nitro.Core.Util.BodyParsers

struct SpooledUpload
    note::String
    doc::FormFile
    extra::Vector{FormFile}
    absent::Union{FormFile, Nothing}
end

size_of(f::FormFile) = Res.send(string(filesize(f), ":", read(f, String)))

app = App()
urlpatterns(app, "",
    path("/getfiles", req -> size_of(getfiles(req)["doc"]); method = "POST"),
    path("/single", (req, doc::Files{FormFile}) -> size_of(doc.payload); method = "POST"),
    path("/all", (req, all::Files{Vector{FormFile}}) -> Res.send(join(sort!([read(f, String) for f in all.payload]), ",")); method = "POST"),
    path("/form", function (req, form::MultipartForm{SpooledUpload})
        u = form.payload
        Res.send(string(u.note, ":", read(u.doc, String), ":", length(u.extra), ":", u.absent === nothing))
    end; method = "POST"))

mktempdir() do dir
    # What a streamed body will leave in the request: the parse, with its files on disk.
    function request(target)
        on_disk(name, text) = (path = joinpath(dir, name * string(rand(UInt32))); write(path, text);
            FormFile(name, "$name.txt", "text/plain", UInt8[], BP.SpoolFile(path, Int64(ncodeunits(text)))))
        req = Nitro.Request("POST", target, ["Content-Type" => "multipart/form-data; boundary=x"])
        req.state.multipart = Dict{String, Union{FormFile, Vector{FormFile}, String, Vector{String}}}(
            "note" => "hi", "doc" => on_disk("doc", "one"), "extra" => [on_disk("extra", "two"), on_disk("extra", "three")])
        return req
    end
    answer(target) = (r = internalrequest(app, request(target)); (r.status, Nitro.text(r)))
    @test answer("/getfiles") == (200, "3:one")
    @test answer("/single") == (200, "3:one")
    @test answer("/all") == (200, "one,three,two")
    @test answer("/form") == (200, "hi:one:2:true")
end
end
