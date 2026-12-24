# `path(…; stream_body = true)` (#1026): the handler reads the body, after the middleware, and files
# over 1 MiB go to disk. Every test that serves uses its own spool directory and ends by checking that
# nothing is left in it (`with_server`, in `setup_tests.jl`). The parser's corpora through a streamed route are in
# `multipart_parser_tests.jl`, beside the fixtures that build them.
@testitem "stream_body: what a route refuses when it is declared (#1026)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro

struct StreamPayload
    a::Int
end
ok(req) = Res.send("ok")
message(f) = try f(); "" catch e; sprint(showerror, e) end
declare(handler; kwargs...) = urlpatterns(App(), "", path("/up", handler; method = "POST", stream_body = true, kwargs...))

@test_throws ArgumentError path("/ws", ok; method = "WEBSOCKET", stream_body = true)
@test occursin("stream_body", message(() -> path("/ws", ok; method = "WEBSOCKET", stream_body = true)))
for handler in ((req, p::Json{StreamPayload}) -> ok(req), (req, p::JsonFragment{StreamPayload}) -> ok(req),
                (req, p::Form{StreamPayload}) -> ok(req), (req, p::Body{String}) -> ok(req))
    @test_throws ArgumentError declare(handler)
    @test occursin("stream_body", message(() -> declare(handler)))
end
struct StreamUpload
    note::String
    doc::FormFile
end
for handler in (ok, (req, f::Files{FormFile}) -> ok(req), (req, f::MultipartForm{StreamUpload}) -> ok(req),
                (req, q::Query{StreamPayload}) -> ok(req), (req, id::Int = 1) -> ok(req))
    @test declare(handler) === nothing || true
end
# Kept through a group, and off by default.
@test only(include_routes("/g", [path("/up", ok; stream_body = true)])).stream_body
@test !path("/up", ok).stream_body
@test_throws ArgumentError serve(App(); async = true, port = 0, spool_dir = joinpath(tempdir(), "no-such-directory-1026"))
end

@testitem "stream_body: middleware first, then the body (#1026)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro
using Sockets

const calls = Ref(0)
gate(next) = req -> Nitro.header(req, "X-Key", "") == "k" ? next(req) : Res.status(401)
fields(req) = (calls[] += 1; m = multipart(req); Res.send(join(sort!([string(k, "=", v isa String ? v : filesize(v)) for (k, v) in m]), "&")))
app = App()
urlpatterns(app, "",
    path("/up", fields; method = "POST", stream_body = true, middleware = [gate], max_body_bytes = 3 * 1024^2),
    path("/plain", fields; method = "POST"),
    path("/ignore", req -> Res.send("ignored"); method = "POST", stream_body = true),
    path("/next", req -> Res.send("next"); method = "GET"))
key = "X-Key: k\r\n"

with_server(app) do port, dir, server
    body = form(text_part("a", "1"), file_part("f", "b"^2_000_000))
    @testset "declared and chunked, on one connection" begin
        sock = Sockets.connect("127.0.0.1", port)
        for payload in (head_for("/up", ncodeunits(body); extra = key) * body,
                        head_for("/up", "Transfer-Encoding: chunked"; extra = key) * chunked(body),
                        head_for("/plain", ncodeunits(body)) * body)
            write(sock, payload)
            status, answer, head = read_response(sock)
            @test (status, answer) == (200, "a=1&f=2000000")
            @test !occursin(r"(?i)connection: *close", head)
        end
        close(sock)
    end

    @testset "a refused client is answered with its body unread, and never told to continue" begin
        before = calls[]
        for framing in ("Content-Length: 2000000", "Transfer-Encoding: chunked")
            sock = Sockets.connect("127.0.0.1", port)
            write(sock, head_for("/up", framing; extra = "Expect: 100-continue\r\n"))
            line = readline(sock)
            @test occursin("401", line)                       # not "100 Continue"
            @test occursin(r"(?i)connection: *close", readuntil(sock, "\r\n\r\n"))
            close(sock)
        end
        @test calls[] == before
        # The ordinary route asks for the body before any middleware: what the option changes.
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/plain", 2000000; extra = "Expect: 100-continue\r\n"))
        @test occursin("100 Continue", readline(sock))
        close(sock)
    end

    @testset "100 Continue at the first read" begin
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/up", ncodeunits(body); extra = key * "Expect: 100-continue\r\n"))
        @test readuntil(sock, "\r\n\r\n") == "HTTP/1.1 100 Continue"
        write(sock, body)
        @test read_response(sock)[1:2] == (200, "a=1&f=2000000")
        close(sock)
    end

    @testset "unread bytes are never the next request" begin
        smuggled = "GET /next HTTP/1.1\r\nHost: x\r\n\r\n"
        for payload in (head_for("/ignore", ncodeunits(smuggled)) * smuggled,
                        head_for("/ignore", "Transfer-Encoding: chunked") * chunked(smuggled),
                        head_for("/ignore", "Transfer-Encoding: chunked") * "zz\r\n" * smuggled,
                        head_for("/up", ncodeunits("--$B--\r\n") + 25; extra = key) * "--$B--\r\n" * "x"^25 *
                            replace(smuggled, "Host" => "Connection: close\r\nHost"),
                        head_for("/ignore", 5; type = "text/plain") * "hello" * smuggled)
            sock = Sockets.connect("127.0.0.1", port)
            write(sock, payload)
            answer = String(read(sock))                        # to the server's close
            close(sock)
            # The one with a complete body may answer the request that truly follows it.
            complete = startswith(payload, "POST /up")
            @test count("HTTP/1.1 200", answer) == (complete ? 2 : 1)
            @test occursin("next", replace(answer, "HTTP" => "")) == complete
        end
    end

    @testset "an epilogue belongs to the body" begin
        sock = Sockets.connect("127.0.0.1", port)
        epilogue = body * "epilogue " ^ 20_000
        write(sock, head_for("/up", ncodeunits(epilogue); extra = key), epilogue)
        @test read_response(sock)[1:2] == (200, "a=1&f=2000000")
        write(sock, "GET /next HTTP/1.1\r\nHost: x\r\n\r\n")
        @test read_response(sock)[1:2] == (200, "next")
        close(sock)
    end

    @testset "no body, no fields, not multipart" begin
        @test exchange(port, head_for("/up", 0; extra = key))[1:2] == (200, "")
        @test exchange(port, head_for("/up", "Transfer-Encoding: chunked"; extra = key) * "0\r\n\r\n")[1:2] == (200, "")
        @test exchange(port, head_for("/up", 5; extra = key, type = "text/plain") * "hello")[1:2] == (200, "")
    end
end
end

@testitem "stream_body: the accessors, parsed once, and the ones that refuse (#1026)" tags=[:core, :network] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro

struct StreamedForm
    note::String
    doc::FormFile
    all::Vector{FormFile}
end
size_and_ends(f) = open(io -> string(filesize(f), read(io, String)[[1, end]]), f)
throws(f) = try f(); "returned" catch e; string(nameof(typeof(e)), occursin("stream_body", sprint(showerror, e))) end

function once(req)
    first_parse = multipart(req)["doc"]
    same = getfiles(req)["doc"] === first_parse && multipart(req)["doc"] === first_parse
    multipart(req)["added"] = "mine"                          # a caller's own Dict
    return Res.send(string(same, haskey(multipart(req), "added"), getpost(req)["note"], payload(req)["note"]))
end
refusals(req) = Res.send(join([throws(() -> text(req)), throws(() -> json(req)), throws(() -> binary(req)),
                               throws(() -> formdata(req)), throws(() -> getform(req)), throws(() -> req.body)], ","))

app = App()
urlpatterns(app, "",
    path("/once", once; method = "POST", stream_body = true),
    path("/refusals", refusals; method = "POST", stream_body = true),
    path("/payload", req -> Res.json(payload(req)); method = "POST", stream_body = true),
    path("/show", req -> Res.send(repr(req)); method = "POST", stream_body = true),
    path("/single", (req, doc::Files{FormFile}) -> Res.send(size_and_ends(doc.payload)); method = "POST", stream_body = true),
    path("/every", (req, f::Files{Vector{FormFile}}) -> Res.send(string(sum(filesize, f.payload))); method = "POST", stream_body = true),
    path("/form", (req, f::MultipartForm{StreamedForm}) -> Res.send(string(f.payload.note, size_and_ends(f.payload.doc), length(f.payload.all)));
         method = "POST", stream_body = true))

big = "<" * "x"^(3 * 1024^2) * ">"
body = form(text_part("note", "hi"), file_part("doc", big), file_part("all", "1"), file_part("all", "2"))
const N = length(big)

with_server(app) do port, dir, server
    post(target, b = body; kwargs...) = exchange(port, head_for(target, ncodeunits(b); kwargs...), b)[1:2]
    @test post("/once") == (200, "truefalsehihi")
    # Small ones where nothing is read: the server answers and closes, and a client still sending a large
    # body may then get a reset in place of the answer.
    small = form(text_part("note", "hi"))
    @test post("/refusals", small) == (200, "ArgumentErrortrue,ArgumentErrortrue,ArgumentErrortrue,ArgumentErrortrue,ArgumentErrortrue,UndefRefErrorfalse")
    @test post("/single") == (200, "$N<>")
    @test post("/every") == (200, string(N + 2))
    @test post("/form") == (200, "hi$N<>2")
    @test occursin("a streamed body", post("/show", small)[2])
    # The client picks the type, so another one is a 415 and not a 500.
    @test post("/payload", "{}"; type = "application/json")[1] == 415
    @test post("/payload", "a=1"; type = "application/x-www-form-urlencoded")[1] == 415
    @test post("/form", "{}"; type = "application/json")[1] == 415
end

@testset "in process: the same answers, the body already in memory" begin
    call(target, b = body; type = "multipart/form-data; boundary=$B") =
        (r = internalrequest(app, Nitro.Request("POST", target, ["Content-Type" => type], b)); (r.status, Nitro.text(r)))
    # `multipart(req)` parses on each call here, as on any route whose body is in memory.
    @test call("/once") == (200, "falsefalsehihi")
    @test call("/refusals") == (200, "ArgumentErrortrue,ArgumentErrortrue,ArgumentErrortrue,ArgumentErrortrue,ArgumentErrortrue,returned")
    @test call("/single") == (200, "$N<>")
    @test call("/form") == (200, "hi$N<>2")
    @test call("/payload", "{}"; type = "application/json")[1] == 415
    req = Nitro.test_request(app, "POST", "/single"; headers = ["Content-Type" => "multipart/form-data; boundary=$B"], body)
    @test Nitro.text(internalrequest(app, req)) == "$N<>"
end
end

@testitem "stream_body: the memory budget and the caps (#1026)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro

const MiB = 1024^2
const seen = Ref(-1)
const spool_root = Ref("")
function report(req)
    m = multipart(req)
    seen[] = length(spooled_files(spool_root[]))
    if !Sys.iswindows()
        for f in spooled_files(spool_root[])
            @assert filemode(f) & 0o777 == 0o600 && filemode(dirname(f)) & 0o777 == 0o700
        end
    end
    return Res.send(string(length(m)))
end
kind(req, info) = Res.json(Dict("kind" => string(info.kind)); status = info.status)
app = App(error_response = kind)
urlpatterns(app, "",
    path("/up", report; method = "POST", stream_body = true, max_body_bytes = 64MiB),
    path("/wrapped", (req, f::Files{Vector{FormFile}}) -> Res.send("ok"); method = "POST", stream_body = true, max_body_bytes = 64MiB),
    path("/small", report; method = "POST", stream_body = true, max_body_bytes = 1000))

with_server(app; max_fields = 50) do port, dir, server
    spool_root[] = dir
    post(target, b) = exchange(port, head_for(target, ncodeunits(b)), b)[1:2]
    pour(target, b) = exchange(port, head_for(target, "Transfer-Encoding: chunked"), chunked(b; size = 50_000))[1:2]
    kind_of(answer) = (answer[1], match(r"\"kind\":\"(\w+)\"", answer[2])[1])

    @testset "a file is on disk past 1 MiB, and not at it" begin
        @test post("/up", form(file_part("f", "x"^MiB))) == (200, "1") && seen[] == 0
        @test post("/up", form(file_part("f", "x"^(MiB + 1)))) == (200, "1") && seen[] == 1
    end
    @testset "past 8 MiB together, a small file goes to disk too" begin
        # Files take at most 6 MiB of it, counting what each part costs: five of these are held.
        @test post("/up", form((file_part("f$k", "x"^MiB) for k in 1:10)...)) == (200, "10") && seen[] == 5
        # Many small files never run out of room for the next part's name.
        for (n, size) in ((40, 200_000), (20, 1_048_000), (50, 1_000_000))
            @test post("/up", form((file_part("f$k", "x"^size) for k in 1:n)...)) == (200, string(n))
            @test seen[] > 0
        end
    end
    @testset "a text field past it is a 413" begin
        body = form(text_part("t", "x"^(8MiB)))
        for target in ("/up", "/wrapped")                      # through an extractor too: not a 400
            @test kind_of(post(target, body)) == (413, "body_too_large")
        end
        # With what files hold already.
        @test kind_of(post("/up", form((file_part("f$k", "x"^MiB) for k in 1:7)..., text_part("t", "x"^(3MiB))))) ==
              (413, "body_too_large")
        # Names count: they are held as well.
        @test NC.PartSink().held == 0
    end
    @testset "the body cap" begin
        long = form(file_part("f", "x"^5000))
        @test kind_of(pour("/small", long)) == (413, "body_too_large")
        # A declared length is refused before the pipeline, as on any route: Nitro's own text.
        status, text = post("/small", long)
        @test status == 413 && occursin("1000 bytes", text)
        @test pour("/small", form(file_part("f", "x"^500))) == (200, "1")
        # The cap covers the epilogue.
        @test kind_of(pour("/small", form(text_part("a", "1")) * "e"^2000)) == (413, "body_too_large")
    end
    @testset "max_fields, the part-header caps and a malformed body" begin
        @test post("/up", form((text_part("t$k", "") for k in 1:50)...)) == (200, "50")
        @test kind_of(post("/up", form((text_part("t$k", "") for k in 1:51)...))) == (400, "validation")
        @test kind_of(post("/up", "--$B\r\n" * "X: y\r\n"^(C.MULTIPART_MAX_PART_HEADERS + 1) * "\r\n\r\n--$B--\r\n")) == (400, "validation")
        @test kind_of(post("/up", file_part("f", "x"^(2MiB)))) == (400, "validation")   # no closing delimiter
        @test kind_of(exchange(port, head_for("/up", "Transfer-Encoding: chunked"), "zz\r\n")[1:2]) == (400, "body_incomplete")
    end
    @test eventually(() -> isempty(spooled_files(dir)))
end
end

@testitem "stream_body: every way out removes the files (#1026)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro
using Sockets

const MiB = 1024^2
const root = Ref("")
const during = Ref(-1)
const thrown = Channel{Any}(32)
const entered = Channel{Nothing}(32)
const release = Channel{Nothing}(32)
read_it(req) = try
    m = multipart(req)
    during[] = length(spooled_files(root[]))
    m
catch e
    put!(thrown, e isa Nitro.Core.Errors.BodyReadError ? e.kind : e)
    rethrow()
end
function hold(req)
    read_it(req)
    put!(entered, nothing)
    take!(release)
    return Res.send("held")
end
from_file(req) = (f = read_it(req)["f"]; io = open(f);
    Res.stream(out -> (while !eof(io) write(out, read(io, 65536)) end; close(io)), req))
# An accessor called while the response is being written, from the files.
function lazy(req)
    read_it(req)
    return Res.stream(out -> (read_it(req); write(out, read(multipart(req)["f"]))), req)
end
late(next) = req -> (read_it(req); Res.status(403))           # a guard that looks at the body, then refuses

app = App()
R = (; method = "POST", stream_body = true, max_body_bytes = 64MiB)
urlpatterns(app, "",
    path("/ok", req -> (read_it(req); Res.send("ok")); R...),
    path("/throw", req -> (read_it(req); error("handler")); R...),
    path("/guard", req -> Res.send("no"); R..., middleware = [late]),
    path("/stream", from_file; R...),
    path("/lazy", lazy; R...),
    path("/keep", req -> (mv(read_it(req)["f"], joinpath(root[], "..", basename(root[]) * "-kept")); Res.send("kept")); R...),
    path("/hold", hold; R...))
file = form(file_part("f", "y"^(2MiB)))
partial(target; n = 2_000_000) = head_for(target, ncodeunits(file)) * file[1:n]

with_server(app; read_timeout = 2) do port, dir, server
    root[] = dir
    post(target) = exchange(port, head_for(target, ncodeunits(file)), file)
    clean() = eventually(() -> isempty(spooled_files(dir)))
    @testset "$target" for (target, status) in ("/ok" => 200, "/throw" => 500, "/guard" => 403)
        during[] = -1
        @test post(target)[1] == status
        @test during[] == 1                                   # it was on disk while the request ran
        @test clean()
    end
    @testset "a response read from the file" begin
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/stream", ncodeunits(file); extra = "Connection: close\r\n"), file)
        @test count(==(UInt8('y')), read(sock)) >= 2MiB
        close(sock)
        @test clean()
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/lazy", ncodeunits(file); extra = "Connection: close\r\n"), file)
        @test count(==(UInt8('y')), read(sock)) >= 2MiB
        close(sock)
        @test clean()
    end
    @testset "mv keeps it" begin
        kept = joinpath(dirname(dir), basename(dir) * "-kept")
        @test post("/keep")[1] == 200
        @test filesize(kept) == 2MiB && clean()
        rm(kept)
    end
    @testset "the client leaves" begin
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, partial("/ok"))
        @test eventually(() -> length(spooled_files(dir)) == 1)
        close(sock)
        @test take!(thrown) === :body_incomplete
        @test clean()
    end
    @testset "read_timeout" begin
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, partial("/ok"))
        @test read_response(sock)[1] == 408
        @test take!(thrown) === :body_timeout
        @test clean()
        close(sock)
    end
    @testset "a 413 partway: gone before it is answered" begin
        big = form(file_part("f", "y"^(2MiB)), text_part("t", "x"^(8MiB)))
        @test exchange(port, head_for("/ok", ncodeunits(big)), big)[1] == 413
        @test isempty(spooled_files(dir))
        @test take!(thrown) === :body_too_large
    end
end

@testset "terminate: $what" for (what, timeout) in ("graceful" => 10, "forced" => 0.2)
    mktempdir() do dir
        root[] = dir
        server = serve(app; host = "127.0.0.1", port = 0, async = true, show_banner = false, access_log = nothing,
                       show_errors = false, spool_dir = dir, shutdown_timeout = timeout)
        holder = Sockets.connect("127.0.0.1", Int(server.port))
        write(holder, head_for("/hold", ncodeunits(file)), file)
        take!(entered)
        reader = Sockets.connect("127.0.0.1", Int(server.port))
        what == "forced" && write(reader, partial("/ok"))
        @test eventually(() -> length(spooled_files(dir)) == (what == "forced" ? 2 : 1))
        stopping = Threads.@spawn terminate(app)
        if what == "graceful"
            @test eventually(() -> !isopen(server))
            @test length(spooled_files(dir)) == 1             # still the running handler's
            put!(release, nothing)
            @test read_response(holder)[1:2] == (200, "held")
        end
        wait(stopping)
        @test isempty(readdir(dir))
        what == "forced" && (@test take!(thrown) === :body_incomplete; put!(release, nothing))
        close(holder); close(reader)
    end
end
end

@testitem "stream_body: a spool directory that cannot be written (#1026)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro

app = App()
urlpatterns(app, "",
    path("/up", (req, f::Files{FormFile}) -> Res.send("ok"); method = "POST", stream_body = true),
    path("/names", req -> Res.send(join([f.filename for f in values(getfiles(req))])); method = "POST", stream_body = true))
body = form(file_part("f", "y"^2_000_000; filename = "../../etc/passwd"))

with_server(app) do port, dir, server
    post(target) = exchange(port, head_for(target, ncodeunits(body)), body)
    # The client's name is handed over as sent, and is never a path.
    @test post("/names")[1:2] == (200, "../../etc/passwd")
    run = only(readdir(dir; join = true))
    @test isempty(readdir(run))
    # A cleaner of temporary files took the directory: the next file makes it again.
    rm(run)
    @test post("/names")[1] == 200
    # And one made by somebody else under its name is not used, nor removed with the server's.
    if !Sys.iswindows()
        run = only(readdir(dir; join = true))
        rm(run)
        mktempdir() do other
            symlink(other, run)
            @test post("/names")[1] == 200
            @test length(readdir(dir)) == 2 && isempty(readdir(other))
        end
        rm(run)
    end
    # The server's fault, so a 500, though an extractor asked for the file.
    if !Sys.iswindows() && ccall(:geteuid, Cuint, ()) != 0
        again = only(readdir(dir; join = true))
        chmod(again, 0o500)
        status, text, _ = post("/up")
        @test status == 500 && !occursin(dir, text)
        chmod(again, 0o700)
    end
end

if Sys.islinux() && ispath("/dev/full")
    @testset "a full disk" begin
        io = Base.Filesystem.open("/dev/full", Base.Filesystem.JL_O_WRONLY)
        failure = try NC._spool_write!(io, zeros(UInt8, 10)); nothing catch e; e end
        close(io)
        # On thread 1 Julia gives the code, off it a bare failure: either way it is this fault, and
        # neither names another cause.
        @test failure isa NC.Errors.SpoolFault && occursin(r"ENOSPC|is the disk full", failure.msg)
    end
end
end

@testitem "stream_body: cancellation, timeouts, slots and CSRF (#1026)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro
using Sockets

const reasons = Channel{Any}(16)
const go = Channel{Nothing}(16)
function ask(req)
    take!(go)
    put!(reasons, cancel_reason(req))
    n = length(multipart(req))
    put!(reasons, cancel_reason(req))
    return Res.send(string(n))
end
body = form(text_part("a", "1"))

@testset "cancel_reason with the body unread" begin
    app = App()
    urlpatterns(app, "", path("/ask", ask; method = "POST", stream_body = true))
    with_server(app) do port, dir, server
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/ask", ncodeunits(body)), body)
        put!(go, nothing)
        @test take!(reasons) === :none                        # unread bytes are not a disconnect
        @test take!(reasons) === :none
        @test read_response(sock)[1:2] == (200, "1")
        # It cannot see one behind them either: documented. More than the read buffer takes with the head,
        # so some are still in the socket.
        long = form(text_part("a", "1"^100_000))
        write(sock, head_for("/ask", ncodeunits(long)), long)
        close(sock)
        sleep(0.1)
        put!(go, nothing)
        @test take!(reasons) === :none
        take!(reasons)
    end
end

@testset "handler_timeout runs through the read" begin
    app = App()
    urlpatterns(app, "", path("/ask", ask; method = "POST", stream_body = true))
    with_server(app; handler_timeout = 0.3) do port, dir, server
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/ask", ncodeunits(body)))
        put!(go, nothing)
        @test take!(reasons) === :none
        sleep(0.5)
        write(sock, body)
        @test take!(reasons) === :timeout
        @test read_response(sock)[1:2] == (200, "1")          # a late answer is still sent
        close(sock)
    end
end

@testset "read_timeout counts from the first read" begin
    app = App()
    urlpatterns(app, "", path("/ask", ask; method = "POST", stream_body = true))
    with_server(app; read_timeout = 0.5) do port, dir, server
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/ask", ncodeunits(body)))
        sleep(0.8)                                            # the middleware's time, not the client's
        put!(go, nothing)
        take!(reasons)
        write(sock, body)
        @test read_response(sock)[1:2] == (200, "1")
        take!(reasons)
        close(sock)
    end
end

@testset "the slot is held while the body is read" begin
    app = App()
    urlpatterns(app, "", path("/up", req -> Res.send(string(length(multipart(req)))); method = "POST", stream_body = true),
                path("/get", req -> Res.send("got")))
    with_server(app; max_concurrent_requests = 1) do port, dir, server
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/up", ncodeunits(body); extra = "Expect: 100-continue\r\n"))
        @test readuntil(sock, "\r\n\r\n") == "HTTP/1.1 100 Continue"
        @test exchange(port, "GET /get HTTP/1.1\r\nHost: x\r\n\r\n")[1] == 503
        write(sock, body)
        @test read_response(sock)[1] == 200
        @test eventually(() -> exchange(port, "GET /get HTTP/1.1\r\nHost: x\r\n\r\n")[1] == 200)
        close(sock)
    end
end

@testset "the slot is held while files are on disk, a stream included" begin
    app = App()
    done = Base.Event()
    big = form(file_part("f", "y"^2_000_000))
    urlpatterns(app, "",
        path("/up", req -> (multipart(req); Res.stream(out -> (write(out, "x"); wait(done)), req)); method = "POST", stream_body = true),
        path("/get", req -> Res.send("got")))
    with_server(app; max_concurrent_requests = 1) do port, dir, server
        get() = exchange(port, "GET /get HTTP/1.1\r\nHost: x\r\n\r\n")[1]
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, head_for("/up", ncodeunits(big)), big)
        readuntil(sock, "\r\n\r\n")
        @test get() == 503
        notify(done)
        @test eventually(() -> get() == 200)
        # With nothing on disk a stream gives its slot back early, as on any route.
        reset(done)
        write(sock, head_for("/up", ncodeunits(body)), body)
        readuntil(sock, "HTTP/1.1 200"); readuntil(sock, "\r\n\r\n")
        @test eventually(() -> get() == 200)
        notify(done)
        close(sock)
    end
end

@testset "a task that still copies the fields does not end the connection" begin
    app = App()
    urlpatterns(app, "", path("/up", function (req)
        multipart(req)
        started = Base.Event()
        Threads.@spawn (notify(started); t = time(); while time() - t < 0.02; multipart(req); end)
        wait(started)
        Res.send("ok")
    end; method = "POST", stream_body = true))
    with_server(app) do port, dir, server
        sock = Sockets.connect("127.0.0.1", port)
        for _ in 1:60
            write(sock, head_for("/up", ncodeunits(body)), body)
            read_response(sock)[1] == 200 || (@test false; break)
        end
        @test isopen(sock)
        close(sock)
    end
end

@testset "catch_errors = false: still the client's error, and no record" begin
    app = App()
    urlpatterns(app, "", path("/up", req -> (multipart(req); Res.send("ok")); method = "POST", stream_body = true, max_body_bytes = 1000))
    logger = Test.TestLogger()
    Base.CoreLogging.with_logger(logger) do
        with_server(app; catch_errors = false) do port, dir, server
            long = form(file_part("f", "x"^5000))
            @test exchange(port, head_for("/up", "Transfer-Encoding: chunked"), chunked(long))[1] == 413
        end
    end
    @test isempty(filter(r -> r.level >= Base.CoreLogging.Error, logger.logs))
end

@testset "a task the handler leaves behind reads nothing after the response" begin
    outcome = Channel{Any}(1)
    app = App()
    urlpatterns(app, "", path("/leave", function (req)
        Threads.@spawn put!(outcome, try multipart(req); :read catch e; e.kind end)
        sleep(0.2)
        Res.send("left")
    end; method = "POST", stream_body = true))
    with_server(app) do port, dir, server
        @test exchange(port, head_for("/leave", ncodeunits(body)))[1:2] == (200, "left")
        @test take!(outcome) in (:body_incomplete, :body_timeout)
    end
end

@testset "CSRF: the header only, and no read" begin
    secret = "stream-body-csrf-secret-not-for-production-01234"
    app = App()
    seen = Ref(0)
    urlpatterns(app, "", path("/token", req -> Res.send(csrf_token!(req)); method = "GET"),
        path("/up", req -> (seen[] += 1; Res.send(string(length(multipart(req))))); method = "POST", stream_body = true),
        path("/plain", req -> Res.send("plain"); method = "POST"))
    with_server(app; middleware = [SessionMiddleware(store = MemoryStore{String, Dict{String,Any}}()), CSRFMiddleware(secret)]) do port, dir, server
        _, token, head = exchange(port, "GET /token HTTP/1.1\r\nHost: x\r\n\r\n")
        @test length(token) > 20
        cookie = "Cookie: " * join((m[1] for m in eachmatch(r"(?i)set-cookie: *([^;\r]+)", head)), "; ") * "\r\n"
        for (extra, status) in ("X-CSRF-Token: $token\r\n" => 200, "" => 403)
            sent = head_for("/up", ncodeunits(body); extra = cookie * extra * "Expect: 100-continue\r\n")
            sock = Sockets.connect("127.0.0.1", port)
            write(sock, sent)
            line = readline(sock)
            @test occursin(status == 200 ? "100 Continue" : "403", line)
            close(sock)
        end
        # A token in a urlencoded field works on an ordinary route and not on this one.
        field = "_csrf=$token"
        urlencoded(target) = exchange(port, head_for(target, ncodeunits(field); extra = cookie, type = "application/x-www-form-urlencoded"), field)[1]
        @test urlencoded("/plain") == 200
        @test urlencoded("/up") == 403
    end
end
end

@testitem "stream_body: chunk framing is bounded against the data it carries (#1149)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro

app = App()
urlpatterns(app, "", path("/up", req -> Res.send(string(filesize(multipart(req)["f"]))); method = "POST", stream_body = true))
body = form(file_part("f", "b"^2_000))
padded(b; ext) = join("1$ext\r\n$c\r\n" for c in b) * "0\r\n\r\n"
with_server(app) do port, dir, server
    ask(ext) = exchange(port, head_for("/up", "Transfer-Encoding: chunked"), padded(body; ext))[1:2]
    @test ask("") == (200, "2000")              # a byte at a time, no extension
    @test first(ask(";" * "x"^200)) == 400
end
end
