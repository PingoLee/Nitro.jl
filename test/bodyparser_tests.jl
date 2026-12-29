@testitem "Body parser" tags=[:core] setup=[NitroCommon] begin

struct rank
    title   :: String 
    power   :: Float64
end

req = Request("GET", "/json", [], """{"message":["hello",1.0]}""")
json(req)

@testset "queryparams" begin
    no_params = Request("GET", "http://google.com")
    with_params = Request("GET", "http://google.com?q=123&l=345")

    @test queryparams(no_params) == Dict{String, String}()
    @test queryparams(with_params) == Dict("q" => "123", "l" => "345")

    # A Nitro response links no request (#1049 step 5b), so it has no query to read: HTTP.jl's
    # `Response` carried the request that produced it, and `queryparams(::Response)` read that.
    @test !applicable(queryparams, Response(200; body = ""))
    @test queryparams(Request("GET", "/x?q=123&l=345")) == Dict("q" => "123", "l" => "345")
end

@testset "formdata() Request struct keyword tests" begin 
    req = Request("POST", "/", [], "message=hello world&value=3")
    data = formdata(req)
    @test data["message"] == "hello world"
    @test data["value"] == "3"
end

@testset "formdata() Response struct keyword tests" begin 
    req = Response("message=hello world&value=3")
    data = formdata(req)
    @test data["message"] == "hello world"
    @test data["value"] == "3"
end


@testset "json() Request struct keyword tests" begin


    @testset "json() Request struct keyword tests" begin 

        req = Request("GET", "/json", [], "{\"message\":[NaN,1.0]}")
        @test isnan(json(req, allownan = true)["message"][1])
        @test !isnan(json(req, allownan = true)["message"][2])

        req = Request("GET", "/json", [], "{\"message\":[Inf,1.0]}")
        @test isinf(json(req, allownan = true)["message"][1])

        req = Request("GET", "/json", [], "{\"message\":[null,1.0]}")
        @test isnothing(json(req, allownan = false)["message"][1])

    end


    @testset "json() Request stuct keyword with class_type" begin

        # #327: `json(req, T)` never binds NaN or Infinity from a REQUEST, so `allownan` is
        # refused outright. It used to bind `power = NaN`. (The untyped form above and the
        # Response forms below keep the keyword: they build no typed value from client input.)
        req = Request("GET","/", [],"""{"title": "viscount", "power": NaN}""")
        @test_throws ArgumentError json(req, rank, allownan = true)

        req = Request("GET","/", [],"""{"title": "viscount", "power": 9000.1}""")
        myjson = json(req, rank, allownan = false)
        @test myjson.power == 9000.1

    end


    @testset "regular Request json() tests" begin 

        req = Request("GET", "/json", [], "{\"message\":[null,1.0]}")
        @test isnothing(json(req)["message"][1])
        @test json(req)["message"][2] == 1

        req = Request("GET", "/json", [], """{"message":["hello",1.0]}""")
        @test json(req)["message"][1] == "hello"
        @test json(req)["message"][2] == 1

        req = Request("GET", "/json", [], "{\"message\":[3.4,4.0]}")
        @test json(req)["message"][1] == 3.4
        @test json(req)["message"][2] == 4

        req = Request("GET", "/json", [], "{\"message\":[null,1.0]}")
        @test isnothing(json(req)["message"][1])
    end


    @testset "json() Request with class_type" begin

        # #327: refused, as above (a usage error, so still an ArgumentError); and without the
        # keyword NaN is not JSON at all -- client input, so a ValidationError (#326).
        req = Request("GET","/", [],"""{"title": "viscount", "power": NaN}""")
        @test_throws ArgumentError json(req, rank, allownan = true)
        @test_throws ValidationError json(req, rank)
        # A number too large for a Float64 is not smuggled in as Inf.
        req = Request("GET","/", [],"""{"title": "viscount", "power": 1e999}""")
        @test_throws ValidationError json(req, rank)

        req = Request("GET","/", [],"""{"title": "viscount", "power": 9000.1}""")
        myjson = json(req, rank)
        @test myjson.power == 9000.1

        # A body that omits a required field must FAIL rather than hand back a
        # partially-initialised struct. That is the contract; the exception TYPE is not,
        # and pinning it is what made this assertion red on every CI job (#218).
        #
        # StructUtils owns that type and changed it deliberately:
        #   <= 2.8  `fielddefault(style, T, i)::fieldtype(T, i)` -- with no default,
        #           `fielddefault` returns `nothing`, so `nothing::String` fails the type
        #           ASSERT. The `TypeError` was incidental, and named the type, not the field.
        #   >= 2.9  an explicit `_absentfield_error(name)` throwing `ArgumentError` that
        #           names the missing FIELD. Its source comment says the message deliberately
        #           carries no type, "so it is safe under `juliac --trim`".
        #
        # So this is an upstream improvement, not a regression -- do not narrow `[compat]`
        # to dodge it. The union accepts both spellings, since `[compat] JSON = "^1.3"`
        # admits resolves on either side of the change.
        #
        # The contract that actually reaches an app is asserted elsewhere and is already
        # type-agnostic: `test/extractor_tests.jl` ("user_id has no default and is absent")
        # pins missing-required-field -> `ValidationError` -> 400, because `safe_extract`
        # wraps ANY non-`InterruptException` throw. That is why this dependency change
        # altered no HTTP behaviour, only this line's expectation.
        #
        # #326 then gave `json(req, T)` the same wrap `safe_extract` has: whatever StructUtils
        # throws, the REQUEST form now raises a value-free `ValidationError` carrying it as
        # `.cause` -- a 400 in a handler, where the raw error was a 500 whose log line quoted
        # the body. The Response form below keeps the raw union: a response is not client input.
        req = Request("GET","/", [],"""{}""")
        err = try json(req, rank); nothing catch e; e end
        @test err isa ValidationError
        @test err.cause isa Union{TypeError, ArgumentError}

        # The message never quotes the body, even when the parse error does -- and it does for
        # bytes just before the error, which is where the issue's repro put its password.
        req = Request("GET","/", [],"""{"title": "viscount", "password":"S3CR3T" oops}""")
        err = try json(req, rank); nothing catch e; e end
        @test err isa ValidationError
        @test !occursin("S3CR3T", err.msg)
        @test !occursin("S3CR3T", sprint(showerror, err))
        @test occursin("S3CR3T", sprint(showerror, err.cause))   # the cause really carries it

        # test extra key
        req = Request("GET","/", [],"""{"title": "viscount", "power": 9000.1, "extra": "hi"}""")
        myjson = json(req, rank)
        @test myjson.power == 9000.1

    end


    @testset "json() Response" begin 

        res = Response("""{"title": "viscount", "power": 9000.1}""")
        myjson = json(res)
        @test myjson["power"] == 9000.1

        res = Response("""{"title": "viscount", "power": 9000.1}""")
        myjson = json(res, rank)
        @test myjson.power == 9000.1

    end

    @testset "json() Response struct keyword tests" begin 

        req = Response("{\"message\":[NaN,1.0]}")
        @test isnan(json(req, allownan = true)["message"][1])
        @test !isnan(json(req, allownan = true)["message"][2])

        req = Response("{\"message\":[Inf,1.0]}")
        @test isinf(json(req, allownan = true)["message"][1])

        req = Response("{\"message\":[null,1.0]}")
        @test isnothing(json(req, allownan = false)["message"][1])

    end


    @testset "json() Response stuct keyword with class_type" begin 

        req = Response("""{"title": "viscount", "power": NaN}""")
        myjson = json(req, rank, allownan = true)
        @test isnan(myjson.power)

        req = Response("""{"title": "viscount", "power": 9000.1}""")
        myjson = json(req, rank, allownan = false)
        @test myjson.power == 9000.1

    end


    @testset "regular json() Response tests" begin 

        req = Response("{\"message\":[null,1.0]}")
        @test isnothing(json(req)["message"][1])
        @test json(req)["message"][2] == 1

        req = Response("""{"message":["hello",1.0]}""")
        @test json(req)["message"][1] == "hello"
        @test json(req)["message"][2] == 1

        req = Response("{\"message\":[3.4,4.0]}")
        @test json(req)["message"][1] == 3.4
        @test json(req)["message"][2] == 4

        req = Response("{\"message\":[null,1.0]}")
        @test isnothing(json(req)["message"][1])
    end


    @testset "json() Response with class_type" begin 

        req = Response("""{"title": "viscount", "power": NaN}""")
        myjson = json(req, rank; allownan=true)
        @test isnan(myjson.power)

        req = Response("""{"title": "viscount", "power": 9000.1}""")
        myjson = json(req, rank)
        @test myjson.power == 9000.1

        # Same contract on the Response side, same reasoning -- see the Request testset
        # above for why the exception type is a union and not `TypeError` (#218).
        req = Response("""{}""")
        @test_throws Union{TypeError, ArgumentError} json(req, rank)

        # test extra key
        req = Response("""{"title": "viscount", "power": 9000.1, "extra": "hi"}""")
        myjson = json(req, rank)
        @test myjson.power == 9000.1

    end


    @testset "payload merges JSON, Form, and Query params" begin
        # Test Query only
        req = Request("GET", "/?a=1&b=2")
        data = payload(req)
        @test data["a"] == "1"
        @test data["b"] == "2"

        # Test Form only
        req = Request("POST", "/", [], "a=1&b=2")
        data = payload(req)
        @test data["a"] == "1"
        @test data["b"] == "2"

        # Test JSON only
        req = Request("POST", "/", ["Content-Type" => "application/json"], """{"a": 1, "b": 2}""")
        data = payload(req)
        @test data["a"] == 1
        @test data["b"] == 2

        # Test Precedence (JSON > Form > Query)
        # Using HTTP Request directly to combine query and body
        req = Request("POST", "/?a=query_a&b=query_b&c=query_c", ["Content-Type" => "application/json"], """{"a": "json_a"}""")
        # One body cannot be both JSON and a form: `payload` reads JSON only under a JSON
        # Content-Type (#327) and a form only when the body parses as one, so Query + JSON here,
        # and Query + Form below.
        data = payload(req)
        @test data["a"] == "json_a" # JSON wins
        @test data["b"] == "query_b" # Fallback to Query
        @test data["c"] == "query_c"

        # Test Query + Form Data
        req_form = Request("POST", "/?a=query_a&b=query_b", ["Content-Type" => "application/x-www-form-urlencoded"], "a=form_a&c=form_c")
        data_form = payload(req_form)
        @test data_form["a"] == "form_a" # Form wins over Query
        @test data_form["b"] == "query_b" # Fallback to Query
        @test data_form["c"] == "form_c" # Only in Form
    end

end

# ─── Helper to build raw multipart/form-data bytes for testing ────────

"""Build a raw multipart/form-data body and Content-Type header for testing."""
function build_multipart(; boundary::String="----TestBoundary7MA4YWxkTrZu0gW", parts::Vector)
    io = IOBuffer()
    for part in parts
        write(io, "--$boundary\r\n")
        if haskey(part, :filename)
            write(io, "Content-Disposition: form-data; name=\"$(part[:name])\"; filename=\"$(part[:filename])\"\r\n")
            ct = get(part, :content_type, "application/octet-stream")
            write(io, "Content-Type: $ct\r\n")
        else
            write(io, "Content-Disposition: form-data; name=\"$(part[:name])\"\r\n")
        end
        write(io, "\r\n")
        write(io, part[:data])
        write(io, "\r\n")
    end
    write(io, "--$boundary--\r\n")
    body = take!(io)
    content_type = "multipart/form-data; boundary=$boundary"
    return body, content_type
end

@testset "multipart() - single file upload" begin
    body, ct = build_multipart(parts=[
        Dict(:name => "document", :filename => "report.xlsx", :content_type => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", :data => "fake xlsx content")
    ])
    req = Request("POST", "/upload", ["Content-Type" => ct], body)
    result = multipart(req)

    @test haskey(result, "document")
    f = result["document"]
    @test f isa FormFile
    @test f.name == "document"
    @test f.filename == "report.xlsx"
    @test f.content_type == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    @test String(f.data) == "fake xlsx content"
end

@testset "multipart() - multiple files under different field names" begin
    body, ct = build_multipart(parts=[
        Dict(:name => "file1", :filename => "data.dbf", :content_type => "application/octet-stream", :data => "dbf bytes"),
        Dict(:name => "file2", :filename => "sheet.xlsx", :content_type => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", :data => "xlsx bytes")
    ])
    req = Request("POST", "/upload", ["Content-Type" => ct], body)
    result = multipart(req)

    @test length(result) == 2
    @test result["file1"] isa FormFile
    @test result["file2"] isa FormFile
    @test result["file1"].filename == "data.dbf"
    @test result["file2"].filename == "sheet.xlsx"
    @test String(result["file1"].data) == "dbf bytes"
    @test String(result["file2"].data) == "xlsx bytes"
end

@testset "multipart() - multiple files under same field name" begin
    body, ct = build_multipart(parts=[
        Dict(:name => "attachments", :filename => "file1.dbf", :data => "content1"),
        Dict(:name => "attachments", :filename => "file2.dbf", :data => "content2"),
        Dict(:name => "attachments", :filename => "file3.xlsx", :data => "content3")
    ])
    req = Request("POST", "/upload", ["Content-Type" => ct], body)
    result = multipart(req)

    @test haskey(result, "attachments")
    files = result["attachments"]
    @test files isa Vector
    @test length(files) == 3
    @test files[1].filename == "file1.dbf"
    @test files[2].filename == "file2.dbf"
    @test files[3].filename == "file3.xlsx"
end

@testset "multipart() - mixed files and text fields" begin
    body, ct = build_multipart(parts=[
        Dict(:name => "description", :data => "My upload"),
        Dict(:name => "file", :filename => "data.csv", :content_type => "text/csv", :data => "a,b,c\n1,2,3")
    ])
    req = Request("POST", "/upload", ["Content-Type" => ct], body)
    result = multipart(req)

    @test result["description"] isa String
    @test result["description"] == "My upload"
    @test result["file"] isa FormFile
    @test result["file"].filename == "data.csv"
end

@testset "multipart() - same field name as both file and text does not crash" begin
    # Pathological input: one field name carries both a file part and a text
    # part. This must not throw (it used to raise a MethodError building a
    # Vector{Any}). The file wins the slot; the conflicting text is dropped.
    body, ct = build_multipart(parts=[
        Dict(:name => "field", :filename => "f.txt", :data => "file bytes"),
        Dict(:name => "field", :data => "text value"),
    ])
    req = Request("POST", "/upload", ["Content-Type" => ct], body)
    result = multipart(req)
    @test result["field"] isa FormFile
    @test result["field"].filename == "f.txt"
    @test String(result["field"].data) == "file bytes"
end

@testset "multipart() - non-multipart request returns empty dict" begin
    req = Request("POST", "/upload", ["Content-Type" => "application/json"], """{"key": "value"}""")
    result = multipart(req)
    @test isempty(result)
end

@testset "multipart() - empty body returns empty dict" begin
    req = Request("POST", "/upload", ["Content-Type" => "multipart/form-data; boundary=xyz"], UInt8[])
    result = multipart(req)
    @test isempty(result)
end

@testset "multipart() - a part is copied whole across its copy chunks (#588)" begin
    # Parts are copied out in chunks with a safepoint between them; every size around a chunk
    # edge must come back byte-identical, for a file part and a text part alike.
    chunk = Nitro.Core.Util.BodyParsers._PART_COPY_CHUNK
    for n in (0, 1, chunk - 1, chunk, chunk + 1, 3chunk + 7)
        data = rand(UInt8, n)
        text = repeat("é", n ÷ 2)
        body, ct = build_multipart(parts=[
            Dict(:name => "upload", :filename => "data.bin", :data => data),
            Dict(:name => "note", :data => text),
        ])
        result = multipart(Request("POST", "/upload", ["Content-Type" => ct], body))
        @test result["upload"].data == data
        @test result["note"] == text
    end
end

end

@testitem "Body parsers -- a multipart part with no headers is skipped, its content never read as headers (#961)" tags=[:core, :security] setup=[NitroCommon] begin
    # A part with no headers starts with the blank line that ends its empty header section. HTTP
    # 2.15.3 reads it so; before, the first blank line *inside the content* ended the headers, so
    # a `Content-Disposition` line in the content named a field (`evil` here) -- a client could
    # write a field into the parsed form from inside a part's body -- and content with no blank
    # line made the whole body malformed, so no fields at all. With no `Content-Disposition` the
    # part has no name, so the parser skips it and the named parts around it are kept.
    b = "----TestBoundaryNoHeaders"
    form(parts...) = multipart(Request("POST", "/upload",
        ["Content-Type" => "multipart/form-data; boundary=$b"],
        Vector{UInt8}(join("--$b\r\n" * p * "\r\n" for p in parts) * "--$b--\r\n")))
    named = "Content-Disposition: form-data; name=\"note\"\r\n\r\nkept"
    # Read as headers before: `note` and `evil` both came back.
    @test form(named, "\r\nContent-Disposition: form-data; name=\"evil\"\r\n\r\nsmuggled") ==
          Dict("note" => "kept")
    # Malformed before: the parser threw, so `multipart` returned no fields at all.
    @test form(named, "\r\nno blank line in this content") == Dict("note" => "kept")
end

# -- #314, #254 -------------------------------------------------------------------------------
#
# Every request path that parses JSON, fed a document deep enough to overflow an unbounded
# `JSON.parse` -- 10,000 levels, where the stack of a request task gives out at ~3,100 -- and
# asserting each answers its ordinary "malformed JSON" verdict instead (#314). Before #314 these
# same children asserted the overflow PROPAGATED rather than being swallowed (#254); the input
# is unchanged, only the verdict is.
#
# Why the deep input, and not the 513-level one the in-process item below uses: that one proves
# the bound's edge, this one proves the bound is what stands between a request and the
# overflow. Drop the bound from any path and its child overflows -- which is also why they run
# in **disposable subprocesses**. After a stack overflow Julia reports "program state may be
# corrupted", and on some Windows hosts the process dies outright (#301); a regression must cost
# one step of one test item, not the test process every later item runs on.
#
# Why Windows CI kept losing these children (#273, #301) -- the record, because the answer is
# what made #314 the fix rather than a better catch.
#
# While these children still overflowed, Windows runners intermittently killed them with
# 0xC00000FD (`STATUS_STACK_OVERFLOW`) or 0xC0000005 (`STATUS_ACCESS_VIOLATION`) instead of
# letting Julia raise a `StackOverflowError`. #273 split one six-overflow child into one child
# per overflow; it kept happening, all-or-nothing per job (#301). #302 then had every child
# print a `LOADED` line -- CPU, LLVM target, threads, pkgimage state -- before its step, plus a
# CONTROL child that never overflowed. The failing jobs settled it: main run 36027018987 (job
# 107726024787, Windows, 2 threads) and 35999186292 (18f320b) both ran on an `INTEL(R) XEON(R)
# PLATINUM 8573C` (`sapphirerapids`), CONTROL passed, and every overflowing child reached
# `LOADED` and died in its own step. Every passing job on record was AMD or Apple. So it was
# never a load crash or a flake: on those hosts the overflow itself kills the process. A server
# on one would die on a single deep-JSON request, and no `catch` can be made reliable there --
# hence bounding the input (#314), after which no child overflows at all.
#
# What stays, and why. One child per step, and `LOADED` with `child_failure`'s verdict on which
# side of it a child died: if the bound ever regresses on one path, its child dies (on such a
# host) or prints `=PROPAGATED:StackOverflowError` (elsewhere -- which relies on #254's rethrow
# still standing behind the bound; the in-process item below pins that rethrow synthetically),
# and the failure names the step and the CPU. The AT_LIMIT step parses the deepest document the
# bound admits on a request-sized stack, so every CI host checks that the limit itself is safe
# there.
#
# The child scripts carry NO backslash-escaped quote on purpose. Julia's `raw"""` is raw about
# every backslash EXCEPT one before a quote, so an escaped-quote JSON literal written here
# arrives at the child with the backslashes gone and dies on a parse error that says nothing
# about this test. `[1]` is valid JSON needing no inner quote, so the question does not arise.
@testitem "Body parsers -- a deeply-nested request is rejected without overflowing (#314, #254)" tags=[:core, :network, :slow] setup=[NitroCommon] begin
using Nitro

prelude = raw"""
# Measured before `using` on purpose (#301): a failure should say whether the child hit a cold
# pkgimage cache, and after the load there is nothing left to ask.
t0 = time_ns()
nitro_cached = Base.isprecompiled(Base.identify_package("Nitro"))
using Nitro, HTTP, Sockets, Base64

# ~20 KB -- well inside any default body limit, and deep enough that an unbounded JSON.parse
# exhausts the stack. This was the whole attack: no credentials, no unusual size, any route.
deep = repeat("[", 10_000) * repeat("]", 10_000)
b64url(s) = replace(base64encode(s), "+" => "-", "/" => "_", "=" => "")

# Pick a free port rather than a literal: :network items in this suite never pin one, because
# a fixed port turns a parallel run into a flake.
function start_app(routes...)
    probe = Sockets.listen(Sockets.InetAddr(Sockets.ip"127.0.0.1", 0))
    port = Sockets.getsockname(probe)[2]
    close(probe)
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", routes...)
    serve(app; port=port, async=true, show_banner=false)
    return app, port
end

post_json(port, route, body) =
    HTTP.post("http://127.0.0.1:$port$route", ["Content-Type" => "application/json"], body;
              status_exception=false, request_timeout=20, retry=false)

# The marker (#301): the last thing the prelude does, before any step runs. Flushed, because a
# child the OS kills takes an unflushed pipe buffer with it. Not `NAME=` shaped, so
# `child_failure` never mistakes it for a result line.
println("LOADED cpu=", strip(Sys.cpu_info()[1].model), " target=", Sys.CPU_NAME,
        " threads=", Threads.nthreads(), " nitro_cached=", nitro_cached,
        " load_s=", round((time_ns() - t0) / 1e9; digits=1))
flush(stdout)
"""

# (step, child body, lines its stdout must contain). Every body feeds a path input deep enough
# to overflow an unbounded parser; each keeps its `catch` so a regression still names itself on
# a platform that survives the overflow (`=PROPAGATED:StackOverflowError`).
steps = [
    # 0. The limit itself, on a request-sized stack (#301). 512 levels -- the deepest document
    # the bound admits -- through the untyped parse (the shallowest to overflow, at ~3,100), a
    # typed one and an object one, on a `Threads.@spawn` task like a real request. The bound is
    # only a fix if what it lets through is safe on every host, and this runs on every CI host.
    ("AT_LIMIT", raw"""
arrays = repeat("[", 512) * repeat("]", 512)
q = string(Char(34))   # a double quote, spelled without one -- see the raw-string note above
objects = repeat("{" * q * "a" * q * ":", 512) * "1" * repeat("}", 512)
jreq(s) = Request("POST", "/j", ["Content-Type" => "application/json"], s)
try
    ok = fetch(Threads.@spawn (json(jreq(arrays)) !== nothing &&
                               json(jreq(arrays), Vector{Any}) isa Vector{Any} &&
                               json(jreq(objects)) !== nothing &&
                               json(jreq(objects), Dict{String, Any}) isa Dict{String, Any}))
    println("AT_LIMIT=", ok ? "PARSED" : "REJECTED")
catch e
    println("AT_LIMIT=PROPAGATED:", typeof(e))
end
""", ["AT_LIMIT=PARSED"]),

    # 1. The parser itself: too deep is malformed, and malformed is `nothing`.
    ("PARSER", raw"""
req = Request("POST", "/j", ["Content-Type" => "application/json"], deep)
try
    println("PARSER=", json(req) === nothing ? "REJECTED" : "PARSED")
catch e
    println("PARSER=PROPAGATED:", typeof(e))
end
""", ["PARSER=REJECTED"]),

    # 1b. Unclosed -- the shape that overflows in half the bytes, and the one #314 measured.
    ("PARSER_UNCLOSED", raw"""
req = Request("POST", "/j", ["Content-Type" => "application/json"], repeat("[", 10_000))
try
    println("PARSER_UNCLOSED=", json(req) === nothing ? "REJECTED" : "PARSED")
catch e
    println("PARSER_UNCLOSED=PROPAGATED:", typeof(e))
end
""", ["PARSER_UNCLOSED=REJECTED"]),

    # 1c. The typed parser: malformed -- too deep included -- is a `ValidationError` wrapping the
    # parser's `ArgumentError` (#326; it was the raw `ArgumentError`), not an overflow.
    ("TYPED", raw"""
req = Request("POST", "/j", ["Content-Type" => "application/json"], deep)
try
    json(req, Vector{Any})
    println("TYPED=PARSED")
catch e
    println("TYPED=THREW:", typeof(e), " CAUSE:", typeof(e.cause))
end
""", ["TYPED=THREW:ValidationError CAUSE:ArgumentError"]),

    # 2. The memoizing accessor handlers actually call.
    ("ACCESSOR", raw"""
req = Request("POST", "/j", ["Content-Type" => "application/json"], deep)
try
    println("ACCESSOR=", getjson(req) === nothing ? "REJECTED" : "PARSED")
catch e
    println("ACCESSOR=PROPAGATED:", typeof(e))
end
""", ["ACCESSOR=REJECTED"]),

    # 2b. Scalar path/query parameters. `parseparam` tries `parse(T, str)` first and falls
    # through to a JSON parse, so this reaches the parser through an ordinary `Int` parameter --
    # the route shape `path("/p/<int:n>", …)` produces. A bad value is a `ValidationError` (400).
    # Called directly rather than over a socket because a 20 KB URI is a transport question,
    # not the one under test.
    ("SCALAR", raw"""
try
    Nitro.parseparam_checked(Int, deep, "n", :query)
    println("SCALAR=PARSED")
catch e
    println("SCALAR=THREW:", typeof(e))
end
""", ["SCALAR=THREW:ValidationError"]),

    # 3. End to end over a real socket: the handler runs and sees "no JSON" -- the same answer
    # a malformed body gets -- and the server is still answering afterwards. NEXT has to share
    # SERVED's process to mean anything.
    ("SERVED", raw"""
app, port = start_app(path("/j", req -> Res.json(Dict("parsed" => getjson(req) !== nothing)); method="POST"))
r = post_json(port, "/j", deep)
println("SERVED=", r.status, ":", json(Nitro.Response(r.status, r.body))["parsed"])
println("NEXT=", post_json(port, "/j", "[1]").status)
terminate(app)
""", ["SERVED=200:false", "NEXT=200"]),

    # 3b. An extractor route resolves through the same bound: a malformed body is a 400, and
    # too deep is malformed. One input, one verdict, however the handler reads the body.
    ("EXTRACTOR", raw"""
app, port = start_app(path("/x", (req, body::Json{Dict{String,Any}}) -> Res.json(Dict("ok" => true)); method="POST"))
println("EXTRACTOR=", post_json(port, "/x", deep).status)
terminate(app)
""", ["EXTRACTOR=400"]),

    # 4. The AUTH path, end to end. A 26 KB header segment: over the 1 KB header cap, so it is
    # refused before either decoder runs.
    ("AUTH", raw"""
token = b64url(deep) * ".ey.AAAA"
bearer = BearerAuth(t -> Nitro.Auth.decode_jwt(t, "k"^32))(r -> Res.json(Dict("ok" => true)))
authreq = Request("GET", "/")
Nitro.setheader!(authreq, "Authorization" => "Bearer " * token)
try
    println("AUTH=", bearer(authreq).status)
catch e
    println("AUTH=PROPAGATED:", typeof(e))
end
""", ["AUTH=401"]),

    # 4b. #314's reproduction, verbatim: 4,149 bytes of `Authorization` -- inside nginx's and
    # Apache's default header limits -- through `jwt_validator`, on a `Threads.@spawn` task
    # like a real request. It was a 500 after a stack-overflow warning.
    ("AUTH_REPRO", raw"""
app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/me", req -> "me"; middleware = [BearerAuth(Nitro.Auth.jwt_validator("k"^32))]))
hdr = "Bearer " * b64url("["^3100) * ".e30.sig"
try
    r = fetch(Threads.@spawn internalrequest(app, Request("GET", "/me", ["Authorization" => hdr])))
    println("AUTH_REPRO=", ncodeunits(hdr), ":", r.status)
catch e
    println("AUTH_REPRO=PROPAGATED:", typeof(e))
end
""", ["AUTH_REPRO=4149:401"]),

    # 4c. The same token as a cookie. A browser caps what it STORES at 4 KB; a hand-built
    # request is not a browser, so "a cookie cannot carry it" was never a defence.
    ("AUTH_COOKIE", raw"""
token = b64url("["^3100) * ".e30.sig"
cookieauth = CookieAuthMiddleware(Nitro.Auth.jwt_validator("k"^32))(r -> Res.json(Dict("ok" => true)))
try
    println("AUTH_COOKIE=", cookieauth(Request("GET", "/", ["Cookie" => "auth_token=" * token])).status)
catch e
    println("AUTH_COOKIE=PROPAGATED:", typeof(e))
end
""", ["AUTH_COOKIE=401"]),

    # 4d. The claims parser. With `verify=true` an unsigned token never reaches it (claims are
    # decoded only after the signature verifies); `verify=false` decodes them straight away,
    # so that is the path that must bound them.
    ("CLAIMS", raw"""
token = b64url("{}") * "." * b64url(deep) * ".AAAA"
try
    Nitro.Auth.decode_jwt(token, "k"^32; verify=false)
    println("CLAIMS=PARSED")
catch e
    println("CLAIMS=THREW:", nameof(typeof(e)), ":", e isa Nitro.Auth.AuthError ? e.msg : "")
end
""", ["CLAIMS=THREW:AuthError:Invalid JWT encoding"]),
]

# `--code-coverage=none` explicitly, matching test/extensions/pormg_env_tests.jl: CI runs the
# suite under coverage in the job that uploads it (#244), and `Base.julia_cmd()` propagates
# that flag. Inheriting it costs the child its pkgimages, so it reloads all of
# Nitro from source -- slow enough to matter, and until #754 the covering leg ran with no
# per-item timeout, so a slow or wedged child there had no ceiling at all (#84). Everything
# else must come FROM `julia_cmd()`, notably
# `--check-bounds=yes`, or the child lands in a different cache and recompiles anyway.
#
# `ignorestatus` + captured streams rather than `read(cmd, String)` (#273): on a non-zero exit
# `read` throws `ProcessFailedException` and discards the child's stdout, so a crash reported
# neither which step it reached nor what the child printed on the way down.
function run_child(script)
    cmd = `$(Base.julia_cmd()) --code-coverage=none --project=$(Base.active_project()) --startup-file=no -e $script`
    out, err = IOBuffer(), IOBuffer()
    p = run(pipeline(ignorestatus(cmd); stdout=out, stderr=err))
    return (; exitcode=p.exitcode, termsignal=p.termsignal,
              out=String(take!(out)), err=String(take!(err)))
end

# `nothing` for a clean exit; otherwise the whole diagnosis as one string. Asserted with `===`
# because `Test` prints "Evaluated:" only for a comparison -- `@test isnothing(...)` fails with
# the expression alone, and a bare `@test r.exitcode == 0` with just `3221225725 == 0`.
function child_failure(step, r)
    r.exitcode == 0 && r.termsignal == 0 && return nothing
    code = "exit code $(r.exitcode) (0x$(string(r.exitcode % UInt32; base=16, pad=8)))"
    # Named, not explained: WHERE the OS raised it is what the LOADED stage below answers.
    r.exitcode == 0xC00000FD && (code *= " = Windows STATUS_STACK_OVERFLOW")
    r.exitcode == 0xC0000005 && (code *= " = Windows STATUS_ACCESS_VIOLATION")
    lines = split(r.out, '\n')
    loaded = findfirst(startswith("LOADED "), lines)
    stage = loaded === nothing ?
        "died BEFORE LOADED -- while starting Julia or loading Nitro, not in this step's code" :
        "reached $(lines[loaded]) -- died in this step's own code"
    reached = filter(l -> occursin(r"^[A-Z_]+=", l), lines)
    last_line = isempty(reached) ? "none -- died before its first result line" : last(reached)
    return "$step child: $code, termsignal $(r.termsignal); $stage; last result line: $last_line; " *
           "stdout: $(repr(r.out)); stderr tail: $(repr(last(r.err, 2000)))"
end

# The diagnoser answered #301, and from now on it runs for real only if the bound regresses on
# a host where the overflow kills the process -- so pin its one distinction here rather than
# find it broken there.
@testset "child_failure names which side of LOADED a child died on" begin
    crashed(out) = (; exitcode=0xC00000FD, termsignal=0, out, err="")
    @test contains(child_failure("X", crashed("")), "died BEFORE LOADED")
    after = child_failure("X", crashed("LOADED cpu=Test target=generic threads=1 nitro_cached=true load_s=1.0\n"))
    @test contains(after, "reached LOADED cpu=Test")
    @test !contains(after, "BEFORE LOADED")
end

for (step, body, expected) in steps
    r = run_child(prelude * body)
    @testset "$step" begin
        @test child_failure(step, r) === nothing
        @test contains(r.out, "LOADED ")
        for line in expected
            @test contains(r.out, line)
        end
    end
end
end

# -- #314, in-process -------------------------------------------------------------------------
#
# The bound's edge, on every path that parses request JSON: 512 levels bind, 513 are malformed.
# Nothing here nests deeper than ~1,000, far under the ~3,100 where an unbounded parse
# overflows a request task, so a missing bound fails an assertion instead of taking the worker
# down -- the overflow-depth inputs live in the subprocess item above. Every 513 case parses
# happily against the unbounded code, so none of these can pass without the bound.
@testitem "Body parsers -- JSON nesting depth is bounded before JSON.parse (#314)" tags=[:core, :security] setup=[NitroCommon] begin
using HTTP, JSON
using Nitro

const BP = Nitro.Core.Util.BodyParsers

nest(d) = repeat("[", d) * repeat("]", d)
nestobj(d) = repeat("{\"a\":", d) * "1" * repeat("}", d)
# Alternating arrays and objects, `d` levels in all.
mixed(d) = join(isodd(i) ? "[" : "{\"k\":" for i in 1:d) * "0" *
           join(isodd(i) ? "]" : "}" for i in d:-1:1)
verdict(s) = try
    BP._check_json_depth(s)
    :ok
catch e
    e isa ArgumentError || rethrow()
    :rejected
end

@testset "the scanner" begin
    @test BP.MAX_JSON_DEPTH == 512
    for shape in (nest, nestobj, mixed)
        @test verdict(shape(512)) === :ok
        @test verdict(shape(513)) === :rejected
    end
    @test JSON.parse(mixed(4)) == Any[Dict("k" => Any[Dict("k" => 0)])]

    # Unclosed: the shape that overflowed in half the bytes. The scanner judges depth only;
    # a shallow unclosed document is the parser's to reject.
    @test verdict(repeat("[", 513)) === :rejected
    @test verdict(repeat("[", 512)) === :ok

    # Brackets inside a string literal are not nesting ...
    @test verdict("\"" * repeat("[", 1000) * "\"") === :ok
    @test verdict("[\"" * repeat("{", 1000) * "\"]") === :ok
    # ... an escaped quote does not close the string ...
    @test verdict("[\"\\\"" * repeat("[", 1000) * "\"]") === :ok
    # ... and an escaped BACKSLASH before a quote does, so what follows counts again.
    @test verdict("[\"\\\\\"," * repeat("[", 513)) === :rejected

    # Stray closers cannot bank depth for a later run of openers.
    @test verdict(repeat("]", 1000) * repeat("[", 513)) === :rejected
    @test verdict(repeat("}", 1000) * nest(512)) === :ok

    # Multi-byte UTF-8 never matches a delimiter; bytes and String agree.
    u = repeat("[\"é漢🙂\",", 512) * "1" * repeat("]", 512)
    @test verdict(u) === :ok
    @test verdict(Vector{UInt8}(u)) === :ok
    @test verdict(codeunits(u)) === :ok
    @test verdict(Vector{UInt8}(nest(513))) === :rejected

    # The message names the limit, never the input -- it becomes a `ValidationError.cause`.
    err = try
        BP._check_json_depth("[\"secret-token\"," * repeat("[", 600))
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("512", err.msg)
    @test !occursin("secret-token", err.msg)

    # The wrapper passes parser options through.
    @test BP._parse_json_bounded("[1]\n[2]\n"; jsonlines = true) == Any[Any[1], Any[2]]
    @test BP._parse_json_bounded(nest(3), Vector{Any}) == Any[Any[Any[]]]
end

# `{"a": nest(d)}` nests `d + 1` deep: 511 binds, 512 is one past the limit.
body(d) = "{\"a\":" * nest(d) * "}"
jreq(s) = Request("POST", "/j", ["Content-Type" => "application/json"], s)

@testset "the bare parsers" begin
    @test json(jreq(body(512))) === nothing
    @test json(jreq(body(511))) isa AbstractDict
    @test getjson(jreq(body(512))) === nothing
    @test getjson(jreq(body(511))) isa AbstractDict
    # A ValidationError since #326, carrying the bound's ArgumentError as its cause.
    @test_throws ValidationError json(jreq(body(512)), Dict{String, Any})
    @test (try json(jreq(body(512)), Dict{String, Any}); catch e; e.cause; end) isa ArgumentError
    @test json(jreq(body(511)), Dict{String, Any}) isa Dict{String, Any}
    @test json(Response(200; body = body(512))) === nothing
    @test json(Response(200; body = body(511))) isa AbstractDict
end

Base.@kwdef struct DeepWrap
    a::Any = nothing
end

@testset "the extractors -- too deep is a 400, like any malformed body" begin
    app = App(mod = @__MODULE__)
    ok(req, _) = Res.json(Dict("ok" => true))
    urlpatterns(app, "",
        path("/dict", (req, b::Json{Dict{String, Any}}) -> ok(req, b); method = "POST"),
        path("/kwdef", (req, b::Json{DeepWrap}) -> ok(req, b); method = "POST"),
        # A top-level array. This was `Body{Vector{Any}}` until #345 refused a container `Body{T}`
        # at registration; `parseparam`'s own bounded fall-through is pinned by the next testset.
        path("/array", (req, b::Json{Vector{Any}}) -> ok(req, b); method = "POST"))
    status(route, s) = internalrequest(app, Request("POST", route,
        ["Content-Type" => "application/json"], s)).status

    @test status("/dict", body(512)) == 400
    @test status("/dict", body(511)) == 200
    # The `@kwdef` path parses the body into raw field texts first -- the JSONText branch.
    @test status("/kwdef", body(512)) == 400
    @test status("/kwdef", body(511)) == 200
    @test status("/array", nest(513)) == 400
    @test status("/array", nest(512)) == 200
end

@testset "scalar parameters -- the JSON fall-through is bounded" begin
    err = try
        Nitro.parseparam_checked(Vector{Any}, nest(513), "n", :query)
    catch e
        e
    end
    @test err isa Nitro.ValidationError
    @test err.cause isa ArgumentError
    @test Nitro.parseparam_checked(Vector{Any}, nest(512), "n", :query) isa Vector{Any}
end

# The bound means request input no longer raises one of `is_unrecoverable`'s three, so the
# deep-input children stopped exercising #254's rethrows -- and deleting one would leave the
# suite green. Pin them from INSIDE each guarded block with a synthetic trigger instead: a
# `dicttype` whose constructor throws runs within the parse the `try` wraps, and so does a
# `Base.parse` method for a type of our own.
struct DepthBoomDict <: AbstractDict{String, Any} end
DepthBoomDict() = throw(OutOfMemoryError())
struct DepthBoom end
Base.parse(::Type{DepthBoom}, ::String) = throw(OutOfMemoryError())

@testset "#254's rethrow still stands behind the bound" begin
    @test_throws OutOfMemoryError json(jreq("{\"a\":1}"); dicttype = DepthBoomDict)
    @test_throws OutOfMemoryError json(Response(200; body = "{\"a\":1}"); dicttype = DepthBoomDict)
    # `parseparam`'s own rethrow (before its JSON fall-through), then `parseparam_checked`'s
    # (before it wraps everything else in a `ValidationError`) -- both must hold for this.
    @test_throws OutOfMemoryError Nitro.parseparam_checked(DepthBoom, "x", "n", :query)
    # ... and the `Union` method's own rethrow, which tries each member type in turn.
    @test_throws OutOfMemoryError Nitro.parseparam_checked(Union{Nothing, DepthBoom}, "x", "n", :query)
    # Ordinary failures on the same paths are still absorbed.
    @test json(jreq("not json")) === nothing
    @test_throws Nitro.ValidationError Nitro.parseparam_checked(Int, "x", "n", :query)
end
end

# The scan settles a 32-byte block in bulk where it can and runs the byte loop where it cannot
# (#683). These pin that it answers exactly as the byte loop always did, so they pass on the
# byte-loop-only scanner by design: they guard the invariance, not the speed.
@testitem "Body parsers -- the 32-byte depth scan answers as the byte loop did (#683)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro, JSON, Random

const BP = Nitro.Core.Util.BodyParsers

# The scanner as it stood before #683, verbatim but for what it returns.
function byte_loop(bytes, max_keys)
    depth = 0; keys = 0; instring = false; escaped = false
    for b in bytes
        if instring
            if escaped
                escaped = false
            elseif b == UInt8('\\')
                escaped = true
            elseif b == UInt8('"')
                instring = false
            end
        elseif b == UInt8('"')
            instring = true
        elseif b == UInt8('[') || b == UInt8('{')
            depth += 1
            depth > BP.MAX_JSON_DEPTH && return :deep
        elseif (b == UInt8(']') || b == UInt8('}')) && depth > 0
            depth -= 1
        elseif b == UInt8(':') && max_keys > 0
            keys += 1
            keys > max_keys && return :keys
        end
    end
    return :ok
end

verdict(x, max_keys) = try
    BP._check_json_depth(x, max_keys)
    :ok
catch e
    e isa ArgumentError ? :deep : e isa Nitro.ValidationError ? :keys : rethrow()
end

# Every input shape a caller hands the scanner: the 32-byte path takes the first three, the
# `SubString` at an offset that leaves its blocks unaligned; a view takes the byte loop.
function agree(bytes::Vector{UInt8}, max_keys)
    want = byte_loop(bytes, max_keys)
    s = String(copy(bytes))
    pad = "\t" ^ (length(bytes) % 31 + 1)
    full = pad * s * " "
    # `prevind`: the last byte may sit inside a malformed character, which ends there all the same.
    sub = SubString(full, ncodeunits(pad) + 1, prevind(full, ncodeunits(pad) + ncodeunits(s) + 1))
    codeunits(sub) == bytes || error("the SubString does not hold the document")
    return verdict(bytes, max_keys) === want && verdict(s, max_keys) === want &&
           verdict(sub, max_keys) === want && verdict(@view(bytes[1:end]), max_keys) === want
end

const Q = UInt8('"'); const B = UInt8('\\')
const SOUP = [collect(codeunits("[]{}\":,\\\\\\ ab1")); collect(codeunits("é漢🙂")); 0xff; 0x80]
# No backslash, so most 32-byte blocks are settled in bulk; with the bytes one bit away from a
# delimiter, `| 0x20` included (`;` `\x1a` and `\xdb` `\xdd` `\xfb` `\xfd` are `{`/`}`/`:` but for
# one bit), and multi-byte UTF-8.
const NEAR = [collect(codeunits("[]{}\":, ab1;\x1a")); collect(codeunits("é漢🙂"));
              0xdb; 0xdd; 0xfb; 0xfd; 0x7f; 0xff; 0x80]

function document(rng)
    buf = UInt8[]
    mode = rand(rng, 1:5)
    if mode == 1                      # any byte a delimiter can be confused with
        append!(buf, rand(rng, SOUP, rand(rng, 0:300)))
    elseif mode == 5                  # the same, with nothing to send a block to the byte loop
        append!(buf, rand(rng, NEAR, rand(rng, 0:300)))
    elseif mode == 2                  # nesting around the bound, escaped strings, stray closers
        rand(rng, Bool) && append!(buf, codeunits("]}"^rand(rng, 0:20)))
        for _ in 1:rand(rng, 480:560)
            push!(buf, rand(rng, (UInt8('['), UInt8('{'))))
            if rand(rng) < 0.03
                push!(buf, Q)
                r = rand(rng, 0:5)
                append!(buf, fill(B, r))
                isodd(r) && push!(buf, rand(rng, (Q, UInt8('['), UInt8('n'))))
                append!(buf, codeunits("["^rand(rng, 0:5)))
                rand(rng) < 0.99 && push!(buf, Q)
            end
            rand(rng) < 0.02 && append!(buf, codeunits("[]{}"[rand(rng, 1:4):end]))
            rand(rng) < 0.05 && push!(buf, UInt8(':'))
            rand(rng) < 0.005 && push!(buf, rand(rng, (UInt8(']'), UInt8('}'))))
        end
    elseif mode == 3                  # strings: runs of backslashes before quotes, unterminated
        for _ in 1:rand(rng, 1:30)
            push!(buf, Q)
            for _ in 1:rand(rng, 0:3)
                append!(buf, rand(rng, SOUP, rand(rng, 0:40)))
                append!(buf, fill(B, rand(rng, 0:5)))
                push!(buf, Q)
            end
            append!(buf, rand(rng, codeunits("[{:]}, "), rand(rng, 0:10)))
        end
    else                              # real JSON with escaped keys
        v = Dict("k$i\\\"" => [Dict("a\"[" => "x\\"^rand(rng, 0:3)) for _ in 1:rand(rng, 0:3)]
                 for i in 1:rand(rng, 0:20))
        append!(buf, codeunits(JSON.json(v)))
    end
    return buf
end

@testset "a generated corpus" begin
    rng = Xoshiro(683)
    seen = Dict(:ok => 0, :deep => 0, :keys => 0)
    disagreed = Tuple{String, Int}[]
    for _ in 1:4000, max_keys in (0, 1, 3, 40)
        bytes = document(rng)
        seen[byte_loop(bytes, max_keys)] += 1
        agree(bytes, max_keys) || push!(disagreed, (String(copy(bytes)), max_keys))
    end
    @test isempty(disagreed)
    # The corpus reaches every answer, or agreeing on it would prove little.
    @test all(>(500), values(seen))
end

# Shapes placed on the 32-byte block boundary, where the bulk path hands over to the byte loop.
@testset "block boundaries" begin
    at(k, s) = Vector{UInt8}(" "^k * s)
    for k in 0:40
        # An escape run straddling the boundary: an odd run escapes the quote, an even one does not.
        for r in 0:4
            doc = at(k, "[\"" * "\\"^r * "\"" * "["^600 * "\"]")
            @test agree(doc, 0)
        end
        # A string opening in one block and closing in the next, hiding brackets across it.
        @test agree(at(k, "[\"" * "{"^60 * "\"," * "["^512), 0)
        # Stray closers at depth zero in a block, then a run of openers.
        @test agree(at(k, "]"^40 * "["^513), 0)
        # Both bounds crossed inside one block: whichever comes first in the bytes wins.
        deep_first = "["^511 * " " ^ k * "[[{\"a\":1,\"b\":2}"
        keys_first = "["^510 * " " ^ k * "{\"a\":{\"b\":{\"c\":["
        for max_keys in (0, 1, 2, 3)
            @test agree(Vector{UInt8}(deep_first), max_keys)
            @test agree(Vector{UInt8}(keys_first), max_keys)
        end
    end
    # Exactly 512 and 513 in whole blocks, with no tail for the byte loop to finish.
    @test agree(Vector{UInt8}("["^512 * "]"^512), 0) && verdict("["^512 * "]"^512, 0) === :ok
    @test verdict("["^544, 0) === :deep
    # A backslash as the last byte of a block and of the input.
    @test agree(Vector{UInt8}("\"" * " "^30 * "\\"), 0)
    @test agree(Vector{UInt8}("\"" * " "^30 * "\\\"" * "["^600), 0)
end

@testset "the 32-byte scan allocates nothing" begin
    body = Vector{UInt8}(JSON.json([Dict("i" => i, "l" => "row-$i", "v" => 1.5i) for i in 1:200]))
    s = String(copy(body))
    @testset let bytes = allocs(() -> BP._check_json_depth(body, 1000); calls = 100),
                 str = allocs(() -> BP._check_json_depth(s, 1000); calls = 100)
        @test bytes.count == 0 && str.count == 0
    end
end
end

# Every JSON parse of request data has to go through the bound, and the easiest way to lose
# that is a new call site written as plain `JSON.parse`. So count them, by AST rather than by
# regex -- a regex matches docstring prose and misses a file that starts with a BOM.
@testitem "Body parsers -- JSON.parse is reached only through the depth guard (#314)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro

const PARSERS = (:parse, :parse!, :parsefile, :parsefile!, :lazy, :lazyfile)

# `JSON.<parser>` anywhere -- a call, a bare reference, qualified (`Util.JSON.parse`), or an
# `import JSON.<parser>` path -- and `import`/`using JSON: <parser>`, renamed (`as`) or not.
is_json(x) = x === :JSON || (x isa Expr && x.head === :. && x.args[end] == QuoteNode(:JSON))
imported(a) = a isa Expr && (a.head === :as ? imported(a.args[1]) : a.args[end] in PARSERS)
function json_parse_sites(path)
    n = Ref(0)
    function walk(e)
        e isa Expr || return
        if e.head === :. && length(e.args) == 2 && is_json(e.args[1]) &&
           (e.args[2] isa QuoteNode ? e.args[2].value : e.args[2]) in PARSERS
            n[] += 1
        elseif e.head in (:import, :using) && length(e.args) == 1 && e.args[1] isa Expr &&
               e.args[1].head === :(:) && e.args[1].args[1] == Expr(:., :JSON)
            n[] += count(imported, e.args[1].args[2:end])
        end
        foreach(walk, e.args)
    end
    walk(Meta.parseall(read(path, String)))
    return n[]
end

# A plain recursive `readdir`, not `walkdir` (#297).
function julia_files(dir)
    out = String[]
    for name in readdir(dir)
        p = joinpath(dir, name)
        if !islink(p) && isdir(p)
            append!(out, julia_files(p))
        elseif endswith(name, ".jl")
            push!(out, p)
        end
    end
    return out
end

root = pkgdir(Nitro)
found = Dict{String, Int}()
for dir in ("src", "ext"), p in julia_files(joinpath(root, dir))
    k = json_parse_sites(p)
    k > 0 && (found[replace(relpath(p, root), '\\' => '/')] = k)
end

# The wrapper's own call, and nothing else. The PormG extension's two -- JSON the application
# stored itself, session payloads and worker results -- used to be allowlisted here and now go
# through the bound too (#344). Any NEW site must go through `_parse_json_bounded` instead.
@test found == Dict(
    "src/utilities/bodyparsers.jl" => 1,
)

# The detector itself, so a silent miss cannot pass for a clean tree.
mktempdir() do d
    f = joinpath(d, "probe.jl")
    write(f, "\"docstring naming JSON.parse\"\nf(x) = JSON.parse(x)\ng = JSON.lazy\n" *
             "import JSON: parse, json\nimport JSON.parsefile\n# JSON.parse in a comment\n" *
             "h(x) = Util.JSON.parse(x)\nusing JSON: lazy as l, json as j\n")
    @test json_parse_sites(f) == 6
end
end

# -- #367: the WRITE side, bounded before `JSON.json` runs --------------------------------------
#
# The PormG stores refuse a value nested past `MAX_JSON_DEPTH` (#344). They used to decide that by
# scanning `JSON.json`'s output, but the serializer recurses once per level too, so a value deep
# enough overflowed it before the scan ran. `_check_value_depth` walks the VALUE first. Nothing
# here builds an overflow-deep value (not safe in-process, #254/#301): the "it runs first"
# property is pinned with a tripwire the serializer would hit and the walk never reaches.
@testitem "Body parsers -- a value's JSON depth is bounded before it is serialized (#367)" tags=[:core, :security] setup=[NitroCommon] begin
using JSON
using Nitro

const BP = Nitro.Core.Util.BodyParsers

# The depth `JSON.json` ACTUALLY writes: the scanner's count, maximised, over its real output.
# An oracle independent of the walk under test -- which is what makes the equality below a
# contract against JSON.jl rather than the walk agreeing with itself.
function written_depth(v)
    depth = deepest = 0
    instring = escaped = false
    for b in codeunits(JSON.json(v))
        if instring
            if escaped
                escaped = false
            elseif b == UInt8('\\')
                escaped = true
            elseif b == UInt8('"')
                instring = false
            end
        elseif b == UInt8('"')
            instring = true
        elseif b == UInt8('[') || b == UInt8('{')
            depth += 1
            deepest = max(deepest, depth)
        elseif b == UInt8(']') || b == UInt8('}')
            depth -= 1
        end
    end
    return deepest
end

refused(v) = try
    BP._check_value_depth(v)
    false
catch e
    e isa ArgumentError || rethrow()
    @test e.msg == "JSON nesting exceeds the maximum depth of 512"
    true
end

struct DepthWrap
    inner::Any
end
mutable struct DepthMWrap
    inner::Any
end
# An app's own lowering, honoured by the writer -- so it must be by the walk too.
struct DepthLowered
    payload::Any
end
JSON.lower(x::DepthLowered) = x.payload
# Stands in for the overflow: the serializer raises it on reaching the value, the walk must not.
struct DepthTripwire end
JSON.lower(::DepthTripwire) = throw(StackOverflowError())
# A `Number` whose lowering is a deep container, as an app's money or unit type could be.
struct DeepMoney <: Number
    cents::Int
end
JSON.lower(m::DeepMoney) = foldl((x, _) -> Any[x], 2:600; init=Any[m.cents])
# A vector of leaf-typed elements that cannot be read: only a walk that skips enumerating it
# gets past it.
struct UnreadableFloats <: AbstractVector{Float64}
    n::Int
end
Base.size(v::UnreadableFloats) = (v.n,)
Base.getindex(::UnreadableFloats, ::Int) = error("the flat shortcut was not taken")

# Every builder adds exactly ONE level per step and keeps the element type fixed, so a
# 513-deep value never becomes a 513-deep TYPE (deeply nested Tuple/NamedTuple types are a
# compile-time hazard of their own, and not what this is about).
vecs(d, leaf=1)  = foldl((x, _) -> Any[x], 2:d; init=Any[leaf])
dicts(d, leaf=1) = foldl((x, _) -> Dict{String,Any}("k" => x), 2:d; init=Dict{String,Any}("k" => leaf))
structs(d)       = foldl((x, _) -> DepthWrap(x), 2:d; init=DepthWrap(1))
mstructs(d)      = foldl((x, _) -> DepthMWrap(x), 2:d; init=DepthMWrap(1))
pairvecs(d)      = foldl((x, _) -> Pair{String,Any}["k" => x], 2:d; init=Pair{String,Any}["k" => 1])
mixed(d)         = foldl((x, i) -> isodd(i) ? Any[x] : Dict{String,Any}("k" => x), 2:d; init=Any[1])

@testset "the walk measures exactly what JSON.json writes" begin
    self_dict = Dict{String,Any}()
    self_dict["self"] = self_dict                # written as {"self":null}
    self_struct = DepthMWrap(nothing)
    self_struct.inner = Any[self_struct]         # written as {"inner":[null]}
    shared = Any[1]                              # shared, not circular: written twice, in full

    corpus = Any[
        1, "s", nothing, missing, :sym, 1.5, true,
        Any[], Dict{String,Any}(), DepthWrap(nothing),
        vecs(7), dicts(7), structs(7), mstructs(7), pairvecs(7), mixed(7),
        [1 2; 3 4], zeros(2, 2, 2), Any[zeros(2, 2)],
        (1, (2, (3,))), (a = 1, b = (c = Any[1],)), Set([Any[1]]),
        Dict{String,Any}("a" => [1, 2], "b" => Dict("c" => Any[Any[]])),
        DepthLowered(vecs(9)), DepthLowered("flat"), Any[DepthLowered(dicts(3))],
        self_dict, self_struct, Any[shared, Any[shared]],
        # Numbers JSON.jl lowers to objects, inside TYPED containers (#367 review).
        [1 + 2im], [1 // 3], Dict("a" => 1.0im), Set([2 // 3]), Any[[1.5 + 0im]],
        # `split` output: `SubString{String}` elements, on the flat shortcut.
        split("a,b,c", ","), Any[split("a b", " ")],
    ]
    for v in corpus
        @test BP._check_value_depth(v) == written_depth(v)
    end
end

@testset "512 levels pass and 513 are refused, on every shape" begin
    for build in (vecs, dicts, structs, mstructs, pairvecs, mixed)
        @test BP._check_value_depth(build(512)) == 512
        @test refused(build(513))
    end
    # A matrix is two levels at once: it lowers to a generator of its column views, and it is
    # those views that sit on the flat shortcut. The edge still holds.
    @test BP._check_value_depth(vecs(510, zeros(2, 2))) == 512
    @test refused(vecs(511, zeros(2, 2)))
    # A `Number` that lowers to a container, at the edge. The first line is the CONTROL: in a
    # `Vector{Any}` it was always walked.
    @test BP._check_value_depth(vecs(511, 1 + 2im)) == 512
    # Inside a TYPED array it is the case that discriminates: the flat shortcut used to take
    # `AbstractArray{<:Number}` on trust, so this measured 512 and passed.
    @test refused(vecs(511, [1 + 2im]))
end

@testset "a Number with a deep JSON.lower cannot slip past the bound in a typed container" begin
    # The review's case against the `AbstractArray{<:Number}` shortcut: a typed `Vector{DeepMoney}`
    # was never enumerated, so its elements' 600-level payload reached `JSON.json` unbounded.
    @test refused([DeepMoney(1)])
    @test refused(Any[[DeepMoney(1)]])
    @test refused(Dict("m" => DeepMoney(1)))
end

@testset "it refuses BEFORE the serializer would reach anything past the bound" begin
    # 600 levels, then a value the serializer overflows on. `JSON.json` gets there; the walk
    # stops at 513 and never lowers it. That pins the ORDER -- a bound that ran after the
    # serializer, as the #344 text scan does, would meet the `StackOverflowError` first.
    deep = vecs(600, DepthTripwire())
    @test_throws StackOverflowError JSON.json(deep)
    @test refused(deep)
end

@testset "a flat container of leaf types is not enumerated element by element" begin
    # Its elements cannot be read at all, so only a walk that took the shortcut returns: without
    # it, `applyeach` indexes the vector and the `error` escapes.
    @test BP._check_value_depth(UnreadableFloats(1_000_000)) == 1
    @test BP._check_value_depth(Any[UnreadableFloats(3), Dict("x" => UnreadableFloats(3))]) == 3
    # The shortcut is taken only for leaf element types; everything else is still walked.
    @test BP._check_value_depth(Any[rand(10), Dict("x" => rand(10))]) == 3
    @test BP._check_value_depth(Dict("k$i" => i for i in 1:1000)) == 1
end
end

# `formdata` and `multipart` take the same narrowing, and deliberately ship WITHOUT a dedicated
# test: neither `HTTP.queryparams` nor `HTTP.parse_multipart_body` parses recursively, so no
# request input reaches their guarded block with any of the three types, and the only test that
# could be written would pass against the unpatched code too. They are covered by
# `is_unrecoverable`'s own contract and by the regression testitem below, which pins the half
# that CAN break -- that input which is not JSON, or not a form, still yields the empty default.
@testitem "Body parsers -- malformed JSON and a body that is no form still yield the empty default (#254)" tags=[:core] setup=[NitroCommon] begin
using HTTP
using Nitro

@test json(Request("POST", "/j", [], "not json at all")) === nothing
@test json(Request("POST", "/j", [], "{\"a\": ")) === nothing
@test json(Request("POST", "/j", [], "{\"a\":1}")) == Dict("a" => 1)

@test formdata(Request("POST", "/f", [], "no-equals-sign")) == Dict{String,String}()
@test formdata(Request("POST", "/f", [], "a=1&b=2")) == Dict("a" => "1", "b" => "2")

# Except multipart (#965): a malformed multipart body is a 400, never an empty form, so a handler
# cannot read a broken upload as "nothing uploaded". `test/multipart_parser_tests.jl` has the rest.
@test_throws ValidationError multipart(Request("POST", "/m",
    ["Content-Type" => "multipart/form-data; boundary=xyz"], "garbage"))
end

@testitem "A broken form is a 400, never an empty form (#1164)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: App, ValidationError

Base.@kwdef struct Search1164
    limit::Int = 20
    note::String = ""
end
const FORM = ["Content-Type" => "application/x-www-form-urlencoded"]
form(body, headers = FORM) = Request("POST", "/f", headers, body)
refusal(f) = try f(); nothing catch e; e end

seen = Ref{Any}(nothing)
app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/typed", (req, f::Form{Search1164}) -> (seen[] = f.payload; "ok"); method = "POST"),
    path("/getform", req -> (seen[] = getform(req); "ok"); method = "POST"),
    path("/formdata", req -> (seen[] = formdata(req); "ok"); method = "POST"),
    path("/payload", req -> (seen[] = payload(req); "ok"); method = "POST"))

@testset "$route: $body" for route in ("/typed", "/getform", "/formdata", "/payload"),
        body in ("limit=5&note=100%", "limit=5&note=%ZZ", "limit=5&no%te=x", "limit=5&note=%FF",
                 "limit=5&%FF=x", "limit=5&note=\xff", "limit=5&\xff=x")
    seen[] = nothing
    r = internalrequest(app, Request("POST", route, FORM, body))
    @test r.status == 400
    @test seen[] === nothing
    # No `Content-Type` is read as a form too.
    @test internalrequest(app, Request("POST", route, [], body)).status == 400
end

@testset "the refusal holds no value, and a key only through repr with a cap" begin
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(logger) do
        for body in ("note=S3CR3T%", "note=S3CR3T%FF")
            @test internalrequest(app, Request("POST", "/typed", FORM, body)).status == 400
        end
    end
    @test !isempty(logger.logs)
    @test !any(l -> occursin("S3CR3T", string(l.message, l.kwargs)), logger.logs)

    value = refusal(() -> formdata(form("note=%80S3CR3T")))
    @test value isa ValidationError
    @test occursin("\"note\"", value.msg) && !occursin("S3CR3T", value.msg)
    newline = refusal(() -> formdata(form("a%0AFAKE=%80")))
    @test occursin("a\\nFAKE", newline.msg) && !occursin("\n", newline.msg)
    badkey = refusal(() -> formdata(form("a%FF=1")))
    # Described, never quoted: not the bytes, nor `repr`'s escape of them (#1203).
    @test badkey isa ValidationError && badkey.msg == "Invalid UTF-8 in the name of a form field"
    long = repeat("k", 65)
    @test occursin("(name too long)", refusal(() -> formdata(form("$long=%80"))).msg)
    @test !occursin(long, refusal(() -> formdata(form("$long%80=1"))).msg)
end

@testset "what is not a form, or is a good one, reads as before" begin
    @test isempty(formdata(form("")))
    @test isempty(formdata(form("100% \xff no equals sign")))
    @test isempty(formdata(form("a=100%", ["Content-Type" => "text/plain"])))
    @test internalrequest(app, Request("POST", "/typed", ["Content-Type" => "text/plain"], "a=100%")).status == 415
    @test formdata(form("note=100%25&n%C3%A9=%C3%A9+x")) == Dict("note" => "100%", "né" => "é x")
    # A response is not client input: its form stays empty.
    @test formdata(Response(200, "a=100%")) == Dict{String,String}()
    @test formdata(Response(200, "a=%FF")) == Dict("a" => "\xff")
end
end

@testitem "json(req, T) in a handler: a bad body is a 400, not a logged 500 (#326)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App

struct Login326
    user::String
    password::String
end
app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/login", req -> (json(req, Login326); "ok"); method = "POST"))
send(body) = internalrequest(app,
    Request("POST", "/login", ["Content-Type" => "application/json"], body))

logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
r = Base.CoreLogging.with_logger(logger) do
    send("""{"user":"u","password":"S3CR3T" oops}""")
end
@test r.status == 400
@test !any(l -> l.level >= Base.CoreLogging.Error, logger.logs)
@test !any(l -> occursin("S3CR3T", string(l.message, l.kwargs)), logger.logs)
@test send("""{"user":"u"}""").status == 400                       # wrong shape
@test send("""{"user":"u","password":"p"}""").status == 200
end

@testitem "Body parsers -- the body is read in place and never emptied (#327)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

# Every reader used to start from its own copy of the body, and `text` made a second:
# `payload(req)` -- or CSRF reading the form and then the JSON -- made ~4 transient copies of a
# 64 MiB body. They now read a view in place. The danger that creates is `String(::Vector)`,
# which takes over the vector and leaves it EMPTY: one such call and every later reader of the
# request would see no body. Both storage shapes are covered -- a `String` body (tests, clients)
# and a `Vector{UInt8}` body (what the server's stream reader builds).
body = """{"a":1,"b":"x=y"}"""
for (shape, make) in (("String", () -> Request("POST", "/", ["Content-Type" => "application/json"], body)),
                      ("Vector", () -> Request("POST", "/", ["Content-Type" => "application/json"], Vector{UInt8}(body))))
    @testset "$shape body" begin
        req = make()
        n = length(req.body)
        @test text(req) == body
        @test text(req) == body
        @test json(req)["a"] == 1
        @test getjson(req)["b"] == "x=y"
        @test formdata(req) isa Dict
        bytes = binary(req)
        bytes[1] = UInt8('X')                     # the caller owns what `binary` returns
        @test length(req.body) == n
        @test text(req) == body
        @test payload(req)["a"] == 1
    end
end

@testset "a Response body is not emptied either" begin
    res = Response(200, Vector{UInt8}("hello=world"))
    @test text(res) == "hello=world"
    @test text(res) == "hello=world"
    @test formdata(res) == Dict("hello" => "world")
    @test binary(res) == Vector{UInt8}("hello=world")
    @test text(res) == "hello=world"
end

@testset "text() makes one copy of a byte body, not two" begin
    # Each the minimum of 5 runs (`allocs`, #511).
    big = Vector{UInt8}(repeat("a", 1 << 20))
    req = Request("POST", "/", [], big)
    @testset let bytebody = allocs(() -> text(req))
        @test bytebody.bytes < 1.5 * (1 << 20)
    end
    # A String body needs no copy at all: a response's, since #1049 step 5b, when a request's body
    # is its bytes whatever it was built from.
    sreq = Response(200, repeat("a", 1 << 20))
    @testset let stringbody = allocs(() -> text(sreq))
        @test stringbody.bytes < 1024
    end
end
end

@testitem "Body parsers -- media-type checks compare in place, with the old answers (#556)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Random
using Nitro.Core.Util.BodyParsers: is_json_media_type, is_form_media_type,
    is_multipart_form_media_type, _media_type_is, _multipart_boundary

# The implementation #556 replaced, kept verbatim as the oracle: these checks are the #327 gate
# that decides whether a body may be read as JSON or a form at all, so the in-place compare must
# answer exactly what the allocating one did, malformed bytes included.
function old_media_type(content_type::AbstractString) :: String
    bytes = codeunits(content_type)
    stop = something(findfirst(==(UInt8(';')), bytes), length(bytes) + 1) - 1
    first_ = findfirst(b -> b != UInt8(' ') && b != UInt8('\t'), view(bytes, 1:stop))
    first_ === nothing && return ""
    last_ = findlast(b -> b != UInt8(' ') && b != UInt8('\t'), view(bytes, 1:stop))
    out = Vector{UInt8}(undef, last_ - first_ + 1)
    for (k, b) in enumerate(view(bytes, first_:last_))
        out[k] = UInt8('A') <= b <= UInt8('Z') ? b + 0x20 : b
    end
    return String(out)
end
old_is_json(ct) = (mt = old_media_type(ct);
    mt == "application/json" || (startswith(mt, "application/") && endswith(mt, "+json")))
old_is_form(ct) = (mt = old_media_type(ct); isempty(mt) || mt == "application/x-www-form-urlencoded")
old_is_multipart(ct) = old_media_type(ct) == "multipart/form-data"

const PADS = ("", " ", "\t", " \t ")
const TYPES = ("application/json", "APPLICATION/JSON", "Application/Json", "application/problem+json",
    "application/vnd.api+JSON", "application/+json", "application/json+", "application/jsonx",
    "xapplication/json", "application/jso", "application/", "+json", "application/x+jsonx",
    "application/x-www-form-urlencoded", "APPLICATION/X-WWW-FORM-URLENCODED",
    "application/x-www-form-urlencodedx", "multipart/form-data", "Multipart/Form-Data",
    "multipart/form-datax", "multipart/form data", "text/plain", "boundary", "BOUNDARY", "",
    "application/json\x80", "\xffapplication/json", "applicati\xc3\xb3n/json", "application/\xff+json",
    "application\tjson", "application /json", "\x00application/json")
const PARAMS = ("", ";", ";;", "; charset=utf-8", " ; boundary=x", ";boundary=\"a b\"", "\xff")

corpus = String[]
for p1 in PADS, t in TYPES, p2 in PADS, q in PARAMS
    push!(corpus, string(p1, t, p2, q))
end
# Byte soup around the literals: random mixes of their letters in both cases, separators and bytes
# outside ASCII. Seeded so a red reproduces.
rng = Random.Xoshiro(556)
alphabet = collect(codeunits("applicationJSONjson/+-xwformurlencodedmultipartdataboundary; \t=\"")) ∪ UInt8[0x00, 0x7f, 0x80, 0xc3, 0xff]
for _ in 1:20_000
    push!(corpus, String(rand(rng, alphabet, rand(rng, 0:40))))
end
for lit in ("application/json", "multipart/form-data", "application/x-www-form-urlencoded")
    for _ in 1:2_000   # one byte of a literal changed, or its case flipped
        b = Vector{UInt8}(lit)
        k = rand(rng, eachindex(b))
        b[k] = rand(rng, Bool) ? rand(rng, alphabet) : (b[k] ⊻ 0x20)
        push!(corpus, String(b))
    end
end

@testset "every check answers as the old one did" begin
    mismatches = String[]
    # A header value arrives as a `SubString` as often as a `String`. Only a valid string can be
    # cut at its own bounds, so the invalid ones are checked as `String`s alone.
    wrapped(ct) = (w = string("x", ct, "y"); SubString(w, 2, prevind(w, ncodeunits(w))))
    for ct in corpus, s in (isvalid(ct) ? (ct, wrapped(ct)) : (ct,))
        is_json_media_type(s) == old_is_json(s) || push!(mismatches, "json: $(repr(ct))")
        is_form_media_type(s) == old_is_form(s) || push!(mismatches, "form: $(repr(ct))")
        is_multipart_form_media_type(s) == old_is_multipart(s) || push!(mismatches, "multipart: $(repr(ct))")
        _media_type_is(s, "boundary") == (old_media_type(s) == "boundary") || push!(mismatches, "boundary: $(repr(ct))")
    end
    @test isempty(mismatches)
    # The corpus reaches both answers of every check, so a constant could not pass it.
    @test any(is_json_media_type, corpus) && !all(is_json_media_type, corpus)
    @test any(ct -> is_form_media_type(ct) && occursin("urlencoded", ct), corpus)
    @test !all(is_form_media_type, corpus)
    @test any(is_multipart_form_media_type, corpus)
end

@testset "a check allocates nothing" begin
    for ct in ("application/json; charset=utf-8", "application/problem+json", "Multipart/Form-Data; boundary=x",
               "application/x-www-form-urlencoded", "text/plain", "")
        @testset let ct = ct, json = allocs(() -> is_json_media_type(ct); calls = 1000),
                     form = allocs(() -> is_form_media_type(ct); calls = 1000),
                     multipart = allocs(() -> is_multipart_form_media_type(ct); calls = 1000)
            @test json.count == 0 && form.count == 0 && multipart.count == 0
        end
    end
    # Positive control: the probe sees what the old compare allocated.
    @testset let old = allocs(() -> old_is_json("application/json; charset=utf-8"); calls = 1000)
        @test old.count >= 1
    end
    # A non-multipart type is refused for free; a boundary read measured 3 (it was 9).
    @testset let ok = allocs(() -> _multipart_boundary("multipart/form-data; boundary=x"); calls = 1000),
                 none = allocs(() -> _multipart_boundary("application/json"); calls = 1000)
        @test none.count == 0
        @test ok.count <= 5
    end
end
end

@testitem "Body readers: isempty on buffered bodies, a named refusal for a streamed one (#1097)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    M = Nitro.Core.Messages

    # Every buffered body answers `isempty`, so a test can ask it of any `resp.body`.
    @test isempty(Nitro.Response(204).body)
    @test M.EmptyBody() |> isempty
    @test !isempty(M.RangeBody(view(UInt8[0x61, 0x62, 0x63], 1:2)))
    @test isempty(M.RangeBody(view(UInt8[0x61], 1:0)))
    app = App()
    urlpatterns(app, "", path("/x", req -> "x"; method = "GET"))
    @test isempty(internalrequest(app, Request("GET", "/nope")).body)   # the default 404
    @test text(Nitro.Response(204)) == ""

    # The readers never consume: `text`, `binary` and `json` read the same body again.
    req = Request("POST", "/x", ["Content-Type" => "application/json"], """{"a":1}""")
    @test text(req) == text(req) == """{"a":1}"""
    b = binary(req); fill!(b, 0x20)
    @test json(req)["a"] == 1
    @test length(req.body) == 7

    # A streamed body is refused by name, and left unread.
    path_ = tempname(); write(path_, "streamed content")
    urlpatterns(app, "", path("/file", req -> Res.file(req, path_; stream = true); method = "GET"))
    resp = internalrequest(app, Request("GET", "/file"))
    @test resp.body isa M.SeekableFileBody
    for read_whole in (text, binary, json)
        err = try read_whole(resp); nothing catch e; e end
        @test err isa ArgumentError
        @test occursin("streamed response body", err.msg) && occursin("body_read!", err.msg)
    end
    buf = Vector{UInt8}(undef, 64)
    n = Nitro.body_read!(resp.body, buf)
    @test String(buf[1:n]) == "streamed content"
    Nitro.body_close!(resp.body)
    rm(path_)
end
