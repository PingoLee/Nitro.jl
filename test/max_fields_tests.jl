# `serve(max_fields = …)` (#327): a cap on how many fields one request may carry, per source --
# query parameters, urlencoded form fields, and multipart parts -- and `serve(max_json_fields = …)`
# (#1101), the cap on a JSON document's object keys, which counted against `max_fields` until then.
#
# The byte caps bound how much a request sends, not how many keys it packs in, and every one of
# those sources becomes a string-keyed hash table; `hash(::String)` has a fixed seed, so a client
# that picks its keys can pick colliding ones. Django's `DATA_UPLOAD_MAX_NUMBER_FIELDS` and
# Express's `parameterLimit` are the precedent, and 1000 is their default.

@testitem "max_fields caps every field source (#327)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using JSON
using Nitro
using Nitro: App, Form, Json, JsonFragment, MultipartForm
using Nitro: Query
using Nitro.Core.Constants: RequestScope, DEFAULT_MAX_FIELDS, DEFAULT_MAX_JSON_FIELDS,
    field_cap, json_field_cap

# A request carrying a scope with only its caps, as a pipeline stores one on it (#1073): `n` fields
# and, unless told otherwise, as many JSON keys.
function capped(req::Request, n::Integer; json::Integer = n)
    Nitro.Core._state(req).scope = RequestScope(nothing, Ref{Int64}(n), Ref{Int64}(json))
    return req
end

struct Small
    a::Int
end

@kwdef struct SmallQ
    a::Int = 0
end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/query", req -> string(length(getquery(req)))),
    path("/form", req -> string(length(getform(req))); method = "POST"),
    path("/form-typed", (req, f::Form{Small}) -> string(f.payload.a); method = "POST"),
    path("/json", req -> string(length(getjson(req))); method = "POST"),
    path("/json-typed", (req, j::Json{Dict{String,Int}}) -> string(length(j.payload)); method = "POST"),
    path("/multipart", req -> string(length(getpost(req))); method = "POST"),
    path("/query-typed", (req, q::Query{SmallQ}) -> string(q.payload.a)),
    path("/multipart-typed", (req, m::MultipartForm{SmallQ}) -> "ok"; method = "POST"),
    # A task the handler spawns has no scope of its own since #1073: it reads the app's cap from
    # the request it is handed.
    path("/spawned", function(req)
        cap, refused = fetch(Threads.@spawn begin
            refused = try
                json(req)
                false
            catch e
                e isa ValidationError || rethrow()
                true
            end
            (json_field_cap(req), refused)
        end)
        return string(cap, ",", refused)
    end; method = "POST"),
)
app.service.max_fields[] = 3
app.service.max_json_fields[] = 3
send(r) = internalrequest(app, r)
fields(n) = join(("k$i=$i" for i in 1:n), "&")
jobject(n) = "{" * join(("\"k$i\":$i" for i in 1:n), ",") * "}"
const JSON_T = ["Content-Type" => "application/json"]
const FORM_T = ["Content-Type" => "application/x-www-form-urlencoded"]
boundary = "----nitro327fields"
multipart_body(n) = join(("--$boundary\r\nContent-Disposition: form-data; name=\"k$i\"\r\n\r\n$i\r\n" for i in 1:n)) * "--$boundary--\r\n"
const MP_T = ["Content-Type" => "multipart/form-data; boundary=$boundary"]

@testset "at the cap binds, one over is a 400" begin
    @test send(Request("GET", "/query?" * fields(3))).status == 200
    @test send(Request("GET", "/query?" * fields(4))).status == 400
    @test send(Request("POST", "/form", FORM_T, fields(3))).status == 200
    @test send(Request("POST", "/form", FORM_T, fields(4))).status == 400
    @test send(Request("POST", "/form-typed", FORM_T, "a=1&" * fields(3))).status == 400
    @test send(Request("POST", "/json", JSON_T, jobject(3))).status == 200
    @test send(Request("POST", "/json", JSON_T, jobject(4))).status == 400
    @test send(Request("POST", "/json-typed", JSON_T, jobject(3))).status == 200
    @test send(Request("POST", "/json-typed", JSON_T, jobject(4))).status == 400
    @test send(Request("POST", "/multipart", MP_T, multipart_body(3))).status == 200
    @test send(Request("POST", "/multipart", MP_T, multipart_body(4))).status == 400
    @test send(Request("GET", "/query-typed?a=1&" * fields(2))).status == 200
    @test send(Request("GET", "/query-typed?a=1&" * fields(3))).status == 400
    @test send(Request("POST", "/multipart-typed", MP_T, multipart_body(3))).status == 200
    @test send(Request("POST", "/multipart-typed", MP_T, multipart_body(4))).status == 400
end

@testset "a task the handler spawns reads the app's cap from the request (#1073)" begin
    @test Nitro.text(send(Request("POST", "/spawned", JSON_T, jobject(3)))) == "3,false"
    @test Nitro.text(send(Request("POST", "/spawned", JSON_T, jobject(4)))) == "3,true"
end

@testset "every parser reads the cap of the request it is given (#1073)" begin
    @test field_cap(capped(Request("GET", "/"), 2)) == 2
    @test_throws ValidationError getquery(capped(Request("GET", "/?" * fields(3)), 2))
    @test length(getquery(capped(Request("GET", "/?" * fields(3)), 3))) == 3
    @test_throws ValidationError formdata(capped(Request("POST", "/", FORM_T, fields(3)), 2))
    @test length(formdata(capped(Request("POST", "/", FORM_T, fields(3)), 3))) == 3
    @test_throws ValidationError json(capped(Request("POST", "/", JSON_T, jobject(3)), 2))
    @test_throws ValidationError json(capped(Request("POST", "/", JSON_T, jobject(3)), 2), Dict{String,Int})
    @test length(json(capped(Request("POST", "/", JSON_T, jobject(3)), 3), Dict{String,Int})) == 3
    # A caller's own `max_fields` keyword still wins over the request's.
    @test length(json(capped(Request("POST", "/", JSON_T, jobject(3)), 2); max_fields = 0)) == 3
    @test_throws ValidationError multipart(capped(Request("POST", "/", MP_T, multipart_body(3)), 2))
    @test length(multipart(capped(Request("POST", "/", MP_T, multipart_body(3)), 3))) == 3
end

@testset "JSON keys are counted across the whole document, never inside strings" begin
    # Nested objects count too: 2 + 2 = 4 keys.
    @test send(Request("POST", "/json", JSON_T, """{"a":{"b":1,"c":2},"d":3}""")).status == 400
    # Colons inside strings and after escaped quotes are not keys.
    @test send(Request("POST", "/json", JSON_T, """{"a":"x:y:z","b":"q\\":r","c":"::"}""")).status == 200
    # Arrays have no keys.
    @test send(Request("POST", "/json", JSON_T, """{"a":[1,2,3,4,5,6,7,8]}""")).status == 200
end

@testset "a JSON body is never counted as a form (#327 review)" begin
    # `payload` reads the form of every request, and `formdata` form-parsed any body holding an
    # `=`: a JSON body with ONE key whose string is ordinary HTML full of `&amp;` answered 400.
    html = "a=b" * repeat("&amp;", 10)
    body = JSON.json(Dict("html" => html))
    urlpatterns(app, "", path("/payload", req -> string(sort(collect(keys(payload(req))))); method = "POST"))
    r = send(Request("POST", "/payload", JSON_T, body))
    @test r.status == 200
    @test Nitro.text(r) == string(["html"])          # and no junk "form" keys merged in
    @test isempty(getform(Request("POST", "/", JSON_T, body)))
end

@testset "empty fields are not fields" begin
    @test send(Request("GET", "/query?a=1&&b=2&&&c=3&")).status == 200
end

@testset "the 400 never names a key" begin
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(logger) do
        send(Request("GET", "/query?secretkey1=1&secretkey2=2&secretkey3=3&secretkey4=4"))
    end
    @test !any(l -> occursin("secretkey", string(l.message, l.kwargs)), logger.logs)
    @test !any(l -> l.level >= Base.CoreLogging.Error, logger.logs)
    err = try
        Nitro.Core.Util.BodyParsers._check_field_count("pw=1&tok=2", "The form body", Int64(1))
        nothing
    catch e
        e
    end
    @test err isa ValidationError
    @test err.msg == "The form body has more than 1 fields; raise the cap with `serve(max_fields = …)` (0 is unlimited)"
end

@testset "a request no pipeline ran has the default; 0 lifts it; responses are not capped" begin
    @test field_cap(Request("GET", "/")) == DEFAULT_MAX_FIELDS == 1000
    @test json_field_cap(Request("GET", "/")) == DEFAULT_MAX_JSON_FIELDS == 10_000
    N = DEFAULT_MAX_JSON_FIELDS + 1
    @test length(json(Request("POST", "/", JSON_T, jobject(N - 1)))) == N - 1
    @test_throws ValidationError json(Request("POST", "/", JSON_T, jobject(N)))
    @test length(json(capped(Request("POST", "/", JSON_T, jobject(1001)), 0))) == 1001
    # A parse with no request at all takes the default too.
    @test_throws ValidationError Nitro.Core.Util.BodyParsers._parse_json_bounded(jobject(N))
    @test_throws ValidationError Nitro.Core.Extractors.json_bind(Dict{String,Int}, jobject(N))
    @test length(json(Response(200, jobject(N)))) == N
    @test length(json(Response(200, jobject(N)), Dict{String,Int})) == N
    # The multipart part cap is the field cap. It was HTTP.jl's `max_parts` until #965 (refused with
    # a plain error, JuliaWeb/HTTP.jl#1453, which once read as a malformed body: 1001 parts bound as
    # no fields at all, and lifting the cap did not lift HTTP's); Nitro's own parser now refuses with
    # a typed exception during its delimiter scan.
    mp(n) = Request("POST", "/", MP_T, multipart_body(n))
    @test length(multipart(mp(1000))) == 1000
    err = try
        multipart(mp(1001))
        nothing
    catch e
        e
    end
    @test err isa ValidationError
    @test err.msg == "The multipart body has more than 1000 fields; raise the cap with `serve(max_fields = …)` (0 is unlimited)"
    @test length(multipart(capped(mp(1500), 0))) == 1500
    @test length(multipart(capped(mp(1200), 1200))) == 1200
end

@testset "the two caps are separate (#1101)" begin
    # One raised, the other kept: each source answers to its own, through every JSON reader.
    app.service.max_fields[], app.service.max_json_fields[] = 2, 5
    typed(n) = "{" * join(("\"k$i\":$i" for i in 1:n), ",") * "}"
    for target in ("/json", "/json-typed")
        @test send(Request("POST", target, JSON_T, typed(5))).status == 200
        @test send(Request("POST", target, JSON_T, typed(6))).status == 400
    end
    @test send(Request("GET", "/query?" * fields(3))).status == 400
    @test send(Request("POST", "/form", FORM_T, fields(3))).status == 400
    @test send(Request("POST", "/multipart", MP_T, multipart_body(3))).status == 400
    app.service.max_fields[], app.service.max_json_fields[] = 5, 2
    @test send(Request("POST", "/json", JSON_T, typed(3))).status == 400
    @test send(Request("GET", "/query?" * fields(3))).status == 200
    # `JsonFragment{T}` and `json(req, T)` read the JSON cap too.
    urlpatterns(app, "",
        path("/fragment", (req, a::JsonFragment{SmallQ}) -> string(a.payload.a); method = "POST"),
        path("/direct", req -> string(length(json(req, Dict{String,Int}))); method = "POST"))
    @test send(Request("POST", "/fragment", JSON_T, """{"a":{"a":1}}""")).status == 200
    @test send(Request("POST", "/fragment", JSON_T, """{"a":{"a":1},"b":2}""")).status == 400
    @test send(Request("POST", "/direct", JSON_T, typed(2))).status == 200
    @test send(Request("POST", "/direct", JSON_T, typed(3))).status == 400
    # `setcontext!` gives a request a scope of its own, with both caps (#1095).
    r = capped(Request("POST", "/", JSON_T, typed(3)), 7; json = 2)
    setcontext!(r, 1)
    @test (field_cap(r), json_field_cap(r)) == (7, 2)
    app.service.max_json_fields[] = 0
    @test send(Request("POST", "/json", JSON_T, typed(20_000))).status == 200
    app.service.max_fields[], app.service.max_json_fields[] = 3, 3
end

@testset "the JSON refusal is one @debug record that names its own setting (#1101)" begin
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(logger) do
        send(Request("POST", "/json", JSON_T, """{"secretkey1":1,"b":2,"c":3,"d":4}"""))
    end
    mine = filter(l -> occursin("Request rejected", string(l.message)), logger.logs)
    @test length(mine) == 1 && only(mine).level == Base.CoreLogging.Debug
    @test only(mine).kwargs[:message] == "The JSON document has more than 3 fields; raise the cap with " *
                                         "`serve(max_json_fields = …)` (0 is unlimited)"
    @test !any(l -> l.level >= Base.CoreLogging.Info, logger.logs)
end

@testset "max_fields = 0 on the app means unlimited" begin
    app.service.max_fields[] = 0
    @test send(Request("GET", "/query?" * fields(2000))).status == 200
    r = send(Request("POST", "/multipart", MP_T, multipart_body(1500)))
    @test r.status == 200
    @test Nitro.text(r) == "1500"
    app.service.max_fields[] = 3
end

@testset "serve validates $key before starting" for key in (:max_fields, :max_json_fields)
    bad_app = App(mod = @__MODULE__)
    for bad in (-1, true, 1.5, "10", typemax(UInt64), big(2)^70)
        @test_throws "`$key` must be" serve(bad_app; (key => bad,)..., host = HOST, port = get_free_port(),
                                         async = true, show_banner = false, access_log = nothing)
        @test !isopen(bad_app.service)
    end
end
end

@testitem "max_fields over a real socket (#327)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App

app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/q", req -> string(length(getquery(req)))),
                     path("/j", req -> string(length(getjson(req))); method = "POST"))
port = get_free_port()
serve(app; host = HOST, port = port, max_fields = 3, max_json_fields = 4, async = true, show_banner = false, access_log = nothing)
try
    base = "http://$HOST:$port/q"
    @test HTTP.get("$base?a=1&b=2&c=3"; status_exception = false).status == 200
    @test HTTP.get("$base?a=1&b=2&c=3&d=4"; status_exception = false).status == 400
    @test app.service.max_fields[] == 3
    post(body) = HTTP.post("http://$HOST:$port/j", ["Content-Type" => "application/json"], body;
                           status_exception = false).status
    @test post("""{"a":1,"b":2,"c":3,"d":4}""") == 200
    @test post("""{"a":1,"b":2,"c":3,"d":4,"e":5}""") == 400
finally
    terminate(app)
end
end
