@testitem "Request ergonomics" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Base.Threads

# `getjson` reads only a body that declares itself JSON (#327).
const JSON_CT = ["Content-Type" => "application/json"]

@testset "Request ergonomics" begin
    @testset "request accessor caching" begin
        req = Request("POST", "/items?source=query", JSON_CT, "{\"source\":\"json\",\"count\":1}")

        first_json = getjson(req)
        second_json = getjson(req)
        first_input = payload(req)
        second_input = payload(req)

        @test first_json === second_json
        @test first_input === second_input
        @test Nitro.Core._state(req).json_cached
        @test Nitro.Core._state(req).input !== nothing
    end

    @testset "query, params and headers are cached per request (#38)" begin
        req = Request("GET", "/items/7?a=1&b=2", ["X-Trace" => "abc"])
        Nitro.Core._state(req).params = Dict("id" => "7")

        # Identity, not equality: these three used to rebuild their Dict on every call,
        # so the param binder re-decoded the same unchanged target once per bound
        # parameter. `getjson(req)`/`getform(req)` were already memoized; this closed the gap.
        @test getquery(req) === getquery(req)
        @test getparams(req) === getparams(req)
        @test Nitro.Core.Types._header_map(req) === Nitro.Core.Types._header_map(req)

        @test Nitro.Core._state(req).query !== nothing
        @test Nitro.Core._state(req).pathparams !== nothing
        @test Nitro.Core._state(req).header_map !== nothing

        # Values still correct after caching.
        @test getquery(req) == Dict("a" => "1", "b" => "2")
        @test getparams(req) == Dict("id" => "7")
        @test Nitro.Core.Types._header_map(req)["x-trace"] == "abc"
    end

    @testset "a pre-router read of path params is never cached (#38)" begin
        # `getparams` reads the state's `params`, which the ROUTER fills — and
        # middleware runs before the router. Caching the `nothing` a pre-router read sees
        # would poison the request: the path binder would later index into `nothing` and
        # 500 every parameterized route. So `nothing` is returned uncached, and the value
        # starts being cached only once the router has actually populated the slot.
        req = Request("GET", "/never-routed")
        @test getparams(req) === nothing
        @test Nitro.Core._state(req).pathparams === nothing

        # Now the router runs. The next read must see the real params, not a cached miss.
        Nitro.Core._state(req).params = Dict("id" => "7")
        @test getparams(req) == Dict("id" => "7")
        @test Nitro.Core._state(req).pathparams !== nothing
        @test getparams(req) === getparams(req)
    end

    @testset "a malformed query is not memoized as a value (#38)" begin
        # `queryvars` raises `ValidationError` so the error handler can turn it into a 400.
        # A cache that stored the *failure* would be the wrong shape for that, so a throwing
        # builder must cache nothing and rethrow on the next touch.
        req = Request("GET", "/x?v=%ZZ")
        @test_throws Nitro.ValidationError getquery(req)
        @test Nitro.Core._state(req).query === nothing
        @test_throws Nitro.ValidationError getquery(req)
    end

    @testset "query and merged input" begin
        req = Request("POST", "/users/42?shared=query&only_query=1", JSON_CT, "{\"shared\":\"json\",\"only_json\":2}")
        Nitro.Core._state(req).params = Dict("shared" => "path", "id" => "42")

        @test getquery(req) == Dict("shared" => "query", "only_query" => "1")
        @test getparams(req) == Dict("shared" => "path", "id" => "42")
        @test payload(req)["shared"] == "path"
        @test payload(req)["id"] == "42"
        @test payload(req)["only_query"] == "1"
        @test payload(req)["only_json"] == 2
    end

    @testset "form overrides query" begin
        req = Request("POST", "/submit?shared=query&only_query=1", [], "shared=form&only_form=2")

        @test getform(req) == Dict("shared" => "form", "only_form" => "2")
        @test payload(req)["shared"] == "form"
        @test payload(req)["only_query"] == "1"
        @test payload(req)["only_form"] == "2"
    end

    @testset "empty and malformed bodies degrade gracefully" begin
        empty_req = Request("POST", "/empty", [], "")
        bad_json_req = Request("POST", "/bad-json", JSON_CT, "{not-json")
        plain_text_req = Request("POST", "/plain", [], "hello world")

        @test isnothing(getjson(empty_req))
        @test getform(empty_req) == Dict{String,String}()
        @test isempty(payload(empty_req))

        @test isnothing(getjson(bad_json_req))
        @test getform(bad_json_req) == Dict{String,String}()

        @test isnothing(getjson(plain_text_req))
        @test getform(plain_text_req) == Dict{String,String}()
    end

    @testset "a body that does not declare itself JSON is not read as JSON (#327)" begin
        # `text/plain`, a form type, and no Content-Type at all are what a cross-site page can
        # send without a CORS preflight; the body is valid JSON in every case.
        body = "{\"role\":\"admin\"}"
        for headers in ([], ["Content-Type" => "text/plain"],
                        ["Content-Type" => "application/x-www-form-urlencoded"])
            req = Request("POST", "/items", headers, body)
            @test isnothing(getjson(req))
            @test !haskey(payload(req), "role")
        end
        for ct in ("application/json", "application/json; charset=utf-8", "APPLICATION/JSON",
                   "application/vnd.api+json", "application/problem+json")
            req = Request("POST", "/items", ["Content-Type" => ct], body)
            @test getjson(req)["role"] == "admin"
            @test payload(req)["role"] == "admin"
        end
        # `application/jsonp` and `text/json` are not JSON media types.
        for ct in ("application/jsonp", "text/json", "application/json-seq")
            @test isnothing(getjson(Request("POST", "/items", ["Content-Type" => ct], body)))
        end
    end

    @testset "concurrent requests keep isolated caches" begin
        tasks = [Threads.@spawn begin
            req = Request("POST", "/items?request=$(index)", JSON_CT, "{\"request\":$(index),\"payload\":\"$(repeat('x', 128))\"}")
            Nitro.Core._state(req).params = Dict("request" => string(index))
            return payload(req)["request"] => getjson(req)["payload"]
        end for index in 1:8]

        results = fetch.(tasks)
        @test length(results) == 8
        @test Set(first.(results)) == Set(string(index) for index in 1:8)
        @test all(length(last(result)) == 128 for result in results)
    end

    @testset "large payloads are cached" begin
        blob = repeat("a", 100_000)
        req = Request("POST", "/large", JSON_CT, "{\"blob\":\"$(blob)\"}")

        first_json = getjson(req)
        second_json = getjson(req)

        @test first_json === second_json
        @test length(first_json["blob"]) == 100_000
    end

    @testset "multipart files and post" begin
        # Build a raw multipart/form-data body with both a file part and text fields.
        boundary = "----TestBoundary7MA4YWxkTrZu0gW"
        function build_multipart(parts)
            io = IOBuffer()
            for part in parts
                write(io, "--$boundary\r\n")
                if haskey(part, :filename)
                    write(io, "Content-Disposition: form-data; name=\"$(part[:name])\"; filename=\"$(part[:filename])\"\r\n")
                    write(io, "Content-Type: application/octet-stream\r\n")
                else
                    write(io, "Content-Disposition: form-data; name=\"$(part[:name])\"\r\n")
                end
                write(io, "\r\n")
                write(io, part[:data])
                write(io, "\r\n")
            end
            write(io, "--$boundary--\r\n")
            return take!(io), "multipart/form-data; boundary=$boundary"
        end

        body, ct = build_multipart([
            Dict(:name => "file1_id", :filename => "data.dbf", :data => "dbf bytes"),
            Dict(:name => "cruzamento", :data => "yes"),
        ])
        req = Request("POST", "/upload", ["Content-Type" => ct], body)

        # getfiles(req) — Django request.FILES: only the file parts.
        files = getfiles(req)
        @test haskey(files, "file1_id")
        @test !haskey(files, "cruzamento")
        @test files["file1_id"] isa FormFile
        @test files["file1_id"].filename == "data.dbf"
        @test String(files["file1_id"].data) == "dbf bytes"

        # getpost(req) — Django request.POST: only the text fields.
        post = getpost(req)
        @test post["cruzamento"] == "yes"
        @test !haskey(post, "file1_id")

        # Both accessors are cached and the body is parsed only once.
        @test getfiles(req) === files
        @test getpost(req) === post

        # Multipart text fields are folded into the merged payload(req) (Django POST
        # ⊂ input); files are NOT, and the body is no longer parsed as urlencoded
        # form data (which would otherwise leave a garbage key behind).
        @test payload(req)["cruzamento"] == "yes"
        @test !haskey(payload(req), "file1_id")
        @test getform(req) == Dict{String,String}()
    end

    @testset "non-multipart requests degrade gracefully" begin
        req = Request("POST", "/plain", [], "shared=form")

        @test getfiles(req) == Dict{String, Union{FormFile, Vector{FormFile}}}()
        @test getpost(req) == Dict{String, Union{String, Vector{String}}}()
    end
end

end

@testitem "payload(req) reads only the parser its Content-Type admits (#553)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App

# The merge `payload` did before #553, through the public accessors: every parser, in order. A
# skipped parser must be one whose answer contributed nothing.
oracle(req) = (m = Dict{String, Any}();
    for src in (getquery(req), getjson(req), getform(req), getpost(req), getparams(req))
        src isa AbstractDict && for (k, v) in src; m[string(k)] = v; end
    end; m)

const MP = "--b\r\nContent-Disposition: form-data; name=\"shared\"\r\n\r\nmultipart\r\n" *
           "--b\r\nContent-Disposition: form-data; name=\"mp\"\r\n\r\nm\r\n--b--\r\n"
const JSONBODY = "{\"shared\":\"json\",\"j\":1}"
const FORMBODY = "shared=form&f=2"
cases = Tuple{Union{Nothing, String}, String}[]
for ct in ("application/json", "application/problem+json", "APPLICATION/JSON; charset=utf-8",
           "application/x-www-form-urlencoded", "Application/X-WWW-Form-Urlencoded; charset=UTF-8",
           "multipart/form-data; boundary=b", "Multipart/Form-Data; boundary=b", "multipart/form-data",
           "text/plain", "application/xml", "", nothing),
    body in (JSONBODY, FORMBODY, MP, "")
    push!(cases, (ct, body))
end
mkreq(target, ct, body) = Request("POST", target, isnothing(ct) ? [] : ["Content-Type" => ct], body)
# A JSON or urlencoded body under a multipart type that names a boundary is a malformed multipart
# body: since #965 it is refused with a ValidationError (a 400), where it used to read as no form.
malformed_multipart(ct, body) = !isnothing(ct) && occursin("boundary=b", ct) && body in (JSONBODY, FORMBODY)

@testset "the merge is the old one for every body and type" begin
    for (ct, body) in cases, target in ("/p/7", "/p/7?shared=query&q=1")
        req = mkreq(target, ct, body)
        if malformed_multipart(ct, body)
            @test_throws ValidationError payload(req)
            @test_throws ValidationError oracle(req)
            continue
        end
        got = payload(req)
        @test got == oracle(req)
    end
    # Each source still reaches the merge under its own type (a constant answer could not pass).
    @test payload(mkreq("/p", "application/json", JSONBODY))["j"] == 1
    @test payload(mkreq("/p", "application/x-www-form-urlencoded", FORMBODY))["f"] == "2"
    @test payload(mkreq("/p", nothing, FORMBODY))["f"] == "2"
    @test payload(mkreq("/p", "multipart/form-data; boundary=b", MP))["mp"] == "m"
end

@testset "and through the router, path params included" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/p/<str:id>", function (req, id::String)
        got = payload(req)
        return got == oracle(req) && got["id"] == id ? "same" : "differs: $(got) vs $(oracle(req))"
    end; method = "POST"))
    for (ct, body) in cases
        r = internalrequest(app, mkreq("/p/7?shared=query&q=1", ct, body))
        if malformed_multipart(ct, body)
            @test r.status == 400
        else
            @test (r.status, Nitro.text(r)) == (200, "same")
        end
    end
end

@testset "a JSON POST no longer pays for the form and multipart parsers" begin
    hdrs() = Pair{String, String}["Host" => "example.test", "Accept" => "application/json",
        "Content-Length" => "7", "Content-Type" => "application/json"]
    fresh() = Request("POST", "/x", hdrs(), "{\"a\":1}")
    # Every measurement builds the same fresh request, so differences of totals cancel it out.
    @testset let json = allocs(() -> getjson(fresh()); calls = 200),
                 merged = allocs(() -> payload(fresh()); calls = 200),
                 # Positive control: the old merge, which ran the form and multipart parsers too.
                 old = allocs(() -> oracle(fresh()); calls = 200)
        # Beyond `getjson`, `payload` owns the query parse, the merged `Dict` and its cache slot:
        # measured 9 on 1.13.2, where the old merge cost 20. Bound at the target, not the value.
        @test merged.count - json.count <= 12
        @test old.count - json.count > 12
    end
end
end

@testitem "getfiles, getpost and getform resolve statically, as a trimmed image needs (#983)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    using HTTP
    T = Nitro.Core.Types
    # #983: `getfiles` and `getpost` built their `Dict` from a filtered generator. The filter does
    # not narrow the value inside the mapped expression, so `k => v` and the `Dict`'s `setindex!`
    # were calls on a `Union` that included `String` (resp. `FormFile`); and both returned the
    # request cache's `Any`. The JIT dispatched both at run time. A `juliac --trim` image had
    # compiled neither, so a well-formed multipart body answered 500 (a `MethodError`) there.
    for R in (Request,)            # one request type since #1049 step 5b
        @test Base.infer_return_type(getfiles, Tuple{R}) === Dict{String, Union{FormFile, Vector{FormFile}}}
        @test Base.infer_return_type(getpost, Tuple{R}) === Dict{String, Union{String, Vector{String}}}
        @test isempty(dynamic_calls(getfiles, (R,)))
        @test isempty(dynamic_calls(getpost, (R,)))
        # A handler's use of the result, as the probe's `/upload` makes it.
        @test isempty(dynamic_calls(req -> length(getfiles(req)) + length(getpost(req)), (R,)))
        # `getform` read the same cache unasserted, so a handler's `length(getform(req))` was a
        # call on `Any`: the same gap that made the probe's `/upload` answer 500 in a trimmed
        # image (#983). Its own trimmed build has not been run; this holds the inference.
        @test Base.infer_return_type(getform, Tuple{R}) === Dict{String,String}
        @test isempty(dynamic_calls(getform, (R,)))
        @test isempty(dynamic_calls(req -> length(getform(req)), (R,)))
    end

    # Repeated names take the `Vector` branches, on the request type the transport builds.
    body = "--b\r\nContent-Disposition: form-data; name=\"t\"\r\n\r\n1\r\n" *
           "--b\r\nContent-Disposition: form-data; name=\"t\"\r\n\r\n2\r\n" *
           "--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nx\r\n" *
           "--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"b.txt\"\r\n\r\ny\r\n" *
           "--b\r\nContent-Disposition: form-data; name=\"one\"; filename=\"c.txt\"\r\n\r\nz\r\n--b--\r\n"
    req = Request("POST", "/u", ["Content-Type" => "multipart/form-data; boundary=b"], Vector{UInt8}(body))
    @test req isa Request && !isempty(req.body)
    files = getfiles(req)
    post = getpost(req)
    @test files["f"] isa Vector{FormFile}
    @test [f.filename for f in files["f"]] == ["a.txt", "b.txt"]
    @test files["one"] isa FormFile
    @test post == Dict{String, Union{String, Vector{String}}}("t" => ["1", "2"])
    # Their own vectors, not the shared parse's (#539).
    parsed = T.multipartbody(req)
    @test files["f"] == parsed["f"] && files["f"] !== parsed["f"]
    @test post["t"] == parsed["t"] && post["t"] !== parsed["t"]

    # `getform` on a urlencoded body: the cache miss and the cache hit both pass the assertion.
    freq = Request("POST", "/f", ["Content-Type" => "application/x-www-form-urlencoded"],
                        Vector{UInt8}("a=1&b=2"))
    @test freq isa Request && !isempty(freq.body)
    form = getform(freq)
    @test form == Dict("a" => "1", "b" => "2")
    @test getform(freq) === form
end

@testitem "getsession, getip and getpeerip resolve statically; their setters take only what they read (#1001)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    using HTTP
    using Sockets: IPv4, IPv6, IPAddr
    T = Nitro.Core.Types
    # #1001: the three read `req.context`, a `Dict{Symbol,Any}`, and returned its `Any`, so a
    # handler's `getsession(req)["cart"]` or `getip(req)` was a dynamic call, which a
    # `juliac --trim` image may not have compiled (the #983 shape). The setters now take only the
    # types Nitro itself stores, so the reads can say so.
    for R in (Request,)            # one request type since #1049 step 5b
        @test Base.infer_return_type(getsession, Tuple{R}) === Union{Dict{String,Any}, Nothing}
        @test Base.infer_return_type(getip, Tuple{R}) === Union{IPv4, IPv6, Nothing}
        @test Base.infer_return_type(getpeerip, Tuple{R}) === Union{IPv4, IPv6, Nothing}
        @test isempty(dynamic_calls(getsession, (R,)))
        @test isempty(dynamic_calls(getip, (R,)))
        @test isempty(dynamic_calls(getpeerip, (R,)))
        # A handler's use of the results.
        @test isempty(dynamic_calls(req -> getsession(req)["k"], (R,)))
        @test isempty(dynamic_calls(req -> length(getsession(req)), (R,)))
        @test isempty(dynamic_calls(req -> string(getip(req)), (R,)))
    end

    # The setters refuse anything else, at the call: a session of another value or key type, and
    # an address that is not an `IPv4`/`IPv6` (a `String` included).
    req = Request("GET", "/")
    @test_throws MethodError setsession!(req, Dict("user_id" => 123))
    @test_throws MethodError setsession!(req, Dict{Symbol,Any}(:user_id => 123))
    @test_throws MethodError setsession!(req, nothing)
    @test_throws MethodError setip!(req, "203.0.113.7")
    @test_throws MethodError setip!(req, nothing)
    @test isnothing(getsession(req)) && isnothing(getip(req)) && isnothing(getpeerip(req))

    # What they take, they hand back as is: the same session, the same address.
    session = Dict{String,Any}("user_id" => 123)
    setsession!(req, session)
    @test getsession(req) === session
    setip!(req, IPv4("203.0.113.7"))
    @test getip(req) === IPv4("203.0.113.7") && getpeerip(req) === IPv4("203.0.113.7")
    setip!(req, parse(IPAddr, "2001:db8::1"))
    @test getip(req) === IPv6("2001:db8::1")
    Nitro.Core._state(req).peer_ip = IPv4("10.0.0.1")
    @test getpeerip(req) === IPv4("10.0.0.1")

    # Since #1049 step 5a the three are typed fields of the request's state, so a value of another
    # type cannot be stored at all: the refusal on read (#1001's) has nothing left to refuse. A
    # value an application keeps under the old key's name (`extensions(req)[:ip]`, the place of
    # HTTP.jl's `req.context` since #1049 step 5b) is not read by Nitro.
    RS = T.RequestState
    # `session` and `peer_ip` live in the cold half since #1069, `ip` in the state itself.
    @test fieldtype(T.RequestStateCold, :session) === Union{Nothing, Dict{String,Any}}
    @test fieldtype(RS, :ip) === Union{Nothing, IPv4, IPv6}
    @test fieldtype(T.RequestStateCold, :peer_ip) === Union{Nothing, IPv4, IPv6}
    bad = Request("GET", "/")
    # Refused at the write, by `convert`, and the error names the types, never the value (#1001).
    for write! in (() -> (T._state(bad).ip = "s3cret-424242"),
                   () -> (T._state(bad).session = Dict(:token => "s3cret-424242")))
        err = try write!(); nothing catch e; e end
        @test err isa MethodError && err.f === convert
        @test !occursin("s3cret", sprint(showerror, err))
    end
    @test T._state(bad).ip === nothing && T._state(bad).session === nothing
    Nitro.extensions(bad)[:ip] = IPv4("203.0.113.9")
    @test getip(bad) === nothing
end
