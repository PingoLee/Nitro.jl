# A `String` or `Char` Nitro binds from a request body is valid UTF-8, or the request is refused (#1165).
# `test/extensions/` holds the protobuf half, and the stored sessions and task results that stay readable.

@testitem "Body UTF-8 -- JSON: raw bytes and lone surrogate escapes, at each reader (#1165)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using JSON
using Nitro
using Nitro: App, ValidationError

struct Plain1165
    s::String
end
Base.@kwdef struct Kw1165
    s::String = ""
end
struct Letter1165
    c::Char
end
struct Counts1165
    d::Dict{String, Int}
end
const JSON_TYPE = ["Content-Type" => "application/json"]
req(body, target = "/x") = Request("POST", target, JSON_TYPE, body)

seen = Ref{Any}(nothing)
bind(x) = (seen[] = x.payload; "ok")
app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/plain", (req, b::Json{Plain1165}) -> bind(b); method = "POST"),
    path("/kw", (req, b::Json{Kw1165}) -> bind(b); method = "POST"),
    path("/any", (req, b::Json{Dict{String, Any}}) -> bind(b); method = "POST"),
    path("/char", (req, b::Json{Letter1165}) -> bind(b); method = "POST"),
    path("/dict", (req, b::Json{Counts1165}) -> bind(b); method = "POST"),
    path("/fragment", (req, part::JsonFragment{Kw1165}) -> bind(part); method = "POST"),
    path("/typed", req -> (seen[] = json(req, Plain1165); "ok"); method = "POST"),
    path("/payload", req -> (seen[] = payload(req); "ok"); method = "POST"))
send(target, body) = (seen[] = nothing; internalrequest(app, req(body, target)).status)

# What a JSON string can hold that is not text.
bad = ["\xff", "caf\xe9", "\xed\xa0\x80", "\\ud800", "\\uDFFF", "\\udc00", "a\\uD83Dz", "\\ud800\\n",
       "\\ud800\\ud800", "\\udc00\\ud800", "\\\\\\ud800", "\\ud83d\\ude00\\ud83d"]
good = ["", "plain", "é 😀", "\\u00e9", "\\ud83d\\ude00", "\\uD83D\\uDE00\\ud83d\\ude00", "\\\\ud800",
        "\\\\\\\\udc00", "\\n\\t\\\"", "\\ud7ff\\ue000", "\\uffff"]

@testset "refused: $(repr(s))" for s in bad
    for target in ("/plain", "/kw", "/any", "/typed")
        @test send(target, "{\"s\":\"$s\"}") == 400
        @test seen[] === nothing
    end
    @test send("/fragment", "{\"part\":{\"s\":\"$s\"}}") == 400
    # As a key, and in a member the type does not declare.
    @test send("/dict", "{\"d\":{\"$s\":1}}") == 400
    @test send("/plain", "{\"s\":\"x\",\"other\":[\"$s\"]}") == 400
    # `nothing` is these two readers' word for "not JSON", so `payload` merges none of it.
    @test json(req("{\"s\":\"$s\"}")) === getjson(req("{\"s\":\"$s\"}")) === nothing
    @test send("/payload", "{\"s\":\"$s\"}") == 200 && isempty(seen[])
end
@test send("/char", "{\"c\":\"\\ud800\"}") == 400
@test send("/char", "{\"c\":\"\xff\"}") == 400

@testset "bound: $(repr(s))" for s in good
    text_ = JSON.parse("\"$s\"")
    for target in ("/plain", "/kw", "/typed")
        @test send(target, "{\"s\":\"$s\"}") == 200
        @test seen[].s == text_ && isvalid(seen[].s)
    end
    @test getjson(req("{\"s\":\"$s\"}"))["s"] == text_
end
@test send("/char", "{\"c\":\"\\u00e9\"}") == 200 && seen[].c == 'é'

@testset "the refusal quotes nothing the client sent" begin
    for body in ("{\"s\":\"S3CR3T\xff\"}", "{\"s\":\"S3CR3T\\ud800\"}")
        err = try json(req(body), Plain1165); nothing catch e; e end
        @test err isa ValidationError
        @test !occursin("S3CR3T", sprint(io -> showerror(io, err; cause = true)))
    end
end

@testset "a Response, and what the application stored, stay readable" begin
    body = "{\"s\":\"\\ud800\"}"
    @test json(Response(200, body))["s"] == "\ud800"
    @test json(Response(200, body), Plain1165).s == "\ud800"
    @test Nitro.Core.Extractors.stored_json_bind(Kw1165, body).s == "\ud800"
    @test Nitro.Core.Extractors.stored_json_bind(Plain1165, "{\"s\":\"\xff\"}").s == "\xff"
end

@testset "text(req) and binary(req) give what was sent" begin
    @test text(req("\xff")) == "\xff"
    @test binary(req("\xff")) == [0xff]
end
end

@testitem "Body UTF-8 -- the JSON check against JSON.jl's own strings (#1165)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using JSON
using Random
using Nitro.Core.Util.BodyParsers: _check_json_text

refuses(x) = try _check_json_text(x); false catch e; e isa ArgumentError || rethrow(); true end

# The oracle: parse the document, and look at the string JSON.jl builds.
pieces = ["\\ud800", "\\udbff", "\\udc00", "\\uDFFF", "\\ud83d\\ude00", "\\\\", "\\n", "\\u0041", "\\uE000", "\\uD7fF",
          "u", "ud800", "a"^31, "é", "😀", "\xff", "\xed\xa0\x80"]
rng = Xoshiro(1165)
wrong = String[]
refused = 0
for _ in 1:20_000
    doc = string('"', join(rand(rng, pieces, rand(rng, 0:6))), '"')
    invalid = !isvalid(JSON.parse(doc))
    global refused += invalid
    refuses(doc) == invalid || push!(wrong, doc)
end
@test isempty(wrong)
@test 5_000 < refused < 19_000                       # the corpus tries both answers

# Every shape the readers hand over answers alike.
for (doc, expected) in (("\"\\ud800\"", true), ("\"\\ud83d\\ude00\"", false), ("\"\xff\"", true), ("\"é\"", false))
    padded = "xx" * doc * "yy"
    shapes = (doc, SubString(padded, 3, 2 + ncodeunits(doc)), Vector{UInt8}(doc), codeunits(doc),
              view(Vector{UInt8}(padded), 3:(2 + ncodeunits(doc))), Test.GenericString(doc))
    @test all(s -> refuses(s) == expected, shapes)
end

# A truncated or malformed escape is the parser's error, and never a read past the end.
for doc in ("\"\\", "\"\\u", "\"\\ud8", "\"\\ud800", "\"\\ud800\\", "\"\\ud800\\u", "\"\\ud800\\udc0", "\"\\uzzzz\"", "\\", "")
    @test refuses(doc) isa Bool
    @test_throws Exception JSON.parse(doc)
end

# Linear and free of allocations, whatever the escapes.
long = "\"" * "\\ud83d\\ude00\\\\"^50_000 * "\""
@test !refuses(long)
@test allocs(() -> _check_json_text(long)).bytes == 0
end

@testitem "Body UTF-8 -- multipart text fields and Body{T} (#1165)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: App, ValidationError, FormFile

struct Note1165
    note::String
end
struct Rows1165
    rows::Dict{String, String}
end
const B = "b1165"
part(value; type = nothing, disposition = "form-data; name=\"note\"") = string("--$B\r\nContent-Disposition: $disposition\r\n",
    type === nothing ? "" : "Content-Type: $type\r\n", "\r\n", value, "\r\n")
req(parts...; target = "/m") = Request("POST", target, ["Content-Type" => "multipart/form-data; boundary=$B"],
                                       string(parts..., "--$B--\r\n"))
refusal(f) = try f(); nothing catch e; e end

seen = Ref{Any}(nothing)
app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/m", (req, m::MultipartForm{Note1165}) -> (seen[] = m.payload.note; "ok"); method = "POST"),
    path("/rows", (req, m::Form{Rows1165}) -> (seen[] = m.payload.rows; "ok"); method = "POST"),
    path("/post", req -> (seen[] = getpost(req); "ok"); method = "POST"),
    path("/string", (req, b::Body{String}) -> (seen[] = b.payload; "ok"); method = "POST"),
    path("/char", (req, b::Body{Char}) -> (seen[] = b.payload; "ok"); method = "POST"),
    path("/text", req -> (seen[] = text(req); "ok"); method = "POST"))
send(r) = (seen[] = nothing; internalrequest(app, r).status)

@testset "a text field is UTF-8" begin
    for target in ("/m", "/post")
        @test send(req(part("caf\xe9 S3CR3T"); target)) == 400
        @test seen[] === nothing
        @test send(req(part("café 😀"); target)) == 200
    end
    err = refusal(() -> multipart(req(part("S3CR3T\xff"))))
    @test err isa ValidationError && !occursin("S3CR3T", err.msg)
    # An empty filename is a text field; a real one is a file, whose bytes are its own.
    @test send(req(part("\xff"; disposition = "form-data; name=\"note\"; filename=\"\""))) == 400
    file = multipart(req(part("\xff"; type = "text/plain; charset=iso-8859-1",
                              disposition = "form-data; name=\"f\"; filename=\"a.txt\"")))["f"]
    @test file isa FormFile && read(file) == [0xff]
end

@testset "charset: $type" for (type, ok) in (
        "text/plain" => true, "text/plain; charset=utf-8" => true, "text/plain;charset=UTF-8" => true,
        "text/plain; CHARSET=\"Utf-8\"" => true, "text/plain; charset=us-ascii" => true, "text/plain; charset=" => true,
        "text/plain; format=flowed; charset=utf-8" => true, "text/plain; x=\"; charset=latin1\"" => true,
        "text/plain; mycharset=latin1" => true, "text/plain; charset=utf-8;" => true,
        "text/plain; charset=iso-8859-1" => false, "text/plain;charset=windows-1252" => false,
        "text/plain; charset=\"latin1\"" => false, "text/plain ; Charset = utf-16" => false,
        "text/plain; format=flowed; charset=latin1" => false, "text/plain;\r\n charset=latin1" => false,
        "text/plain; charset=utf-16le" => false, "text/plain; charset=utf-80" => false)
    # The bytes are ASCII: it is the declaration that is refused.
    @test send(req(part("abc"; type))) == (ok ? 200 : 400)
    @test seen[] == (ok ? "abc" : nothing)
end

@testset "a header after Content-Type is not its parameter" begin
    @test send(req(part("abc"; type = "text/plain\r\nX-Note: a; charset=latin1"))) == 200
end

@testset "a form field read as JSON text" begin
    rows(json) = Request("POST", "/rows", ["Content-Type" => "application/x-www-form-urlencoded"], "rows=" * join("%" * string(b; base = 16, pad = 2) for b in codeunits(json)))
    @test send(rows("{\"a\":\"\\ud800\"}")) == 400
    @test send(rows("{\"a\":\"\\ud83d\\ude00\"}")) == 200
    @test seen[] == Dict("a" => "😀")
end

@testset "Body{T} refuses, text(req) does not" begin
    raw(target, body) = Request("POST", target, [], body)
    @test send(raw("/string", "caf\xe9")) == 400
    @test send(raw("/char", "\xff")) == 400
    @test send(raw("/string", "café")) == 200 && seen[] == "café"
    @test send(raw("/char", "é")) == 200 && seen[] == 'é'
    @test send(raw("/text", "caf\xe9")) == 200 && seen[] == "caf\xe9"
end
end

@testitem "Body UTF-8 -- a streamed multipart text field, and a MultipartReader's raw parts (#1165)" tags=[:core, :network, :security] setup=[NitroCommon, StreamBodyFixtures] begin
using Test
using Nitro

latin(name, value) = "--$B\r\nContent-Disposition: form-data; name=\"$name\"\r\nContent-Type: text/plain; charset=iso-8859-1\r\n\r\n$value\r\n"
parts(req) = Res.send(join((bytes2hex(read(p)) for p in Nitro.MultipartReader(req)), ","))
app = App()
urlpatterns(app, "",
    path("/fields", req -> Res.send(getpost(req)["note"]); method = "POST", stream_body = true),
    path("/parts", parts; method = "POST", stream_body = true))

with_server(app) do port, dir, server
    post(target, b) = exchange(port, head_for(target, ncodeunits(b)), b)[1:2]
    @test post("/fields", form(text_part("note", "café"))) == (200, "café")
    @test post("/fields", form(text_part("note", "caf\xe9")))[1] == 400
    @test post("/fields", form(latin("note", "abc")))[1] == 400
    # A file's bytes, and a reader's parts, are the client's as they came.
    @test post("/fields", form(text_part("note", "ok"), file_part("doc", "\xff"))) == (200, "ok")
    @test post("/parts", form(text_part("note", "\xff"), latin("b", "\xe9"))) == (200, "ff,e9")
end
end

@testitem "Body UTF-8 -- JWT segments and PasswordValidator (#1165)" tags=[:core, :security, :auth] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro.Auth: PasswordValidator, validate, validate_password, decode_jwt, jwt_validator, AuthError
using Base64: base64encode
using SHA: hmac_sha256

const KEY = jwtkey("utf8-1165")
b64(x) = rstrip(replace(base64encode(x), '+' => '-', '/' => '_'), '=')
function token(claims; header = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}")
    signed = string(b64(header), ".", b64(claims))
    return string(signed, ".", b64(hmac_sha256(Vector{UInt8}(KEY), signed)))
end
caught(f) = try f(); nothing catch e; e end
exp_ = round(Int, time()) + 600

app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/me", req -> getprincipal(req).id; method = "GET",
                          middleware = [BearerAuth(jwt_validator(KEY)), GuardMiddleware(login_required())]))
me(t) = internalrequest(app, Request("GET", "/me", ["Authorization" => "Bearer $t"]))

@test me(token("{\"sub\":\"é\\ud83d\\ude00\",\"exp\":$exp_}")).status == 200
for sub in ("\\ud800", "\xff")
    t = token("{\"sub\":\"$sub\",\"exp\":$exp_}")
    err = caught(() -> decode_jwt(t, KEY))
    @test err isa AuthError && sprint(showerror, err) == "Invalid JWT encoding"
    @test me(t).status == 401
    t = token("{\"sub\":\"a\",\"exp\":$exp_}"; header = "{\"alg\":\"HS256\",\"x\":\"$sub\"}")
    @test caught(() -> decode_jwt(t, KEY)) isa AuthError
    @test me(t).status == 401
end

for password in ("Abcdef1\xff", "\xff", "\xed\xa0\x80Abcdefg1", "")
    for validator in (PasswordValidator(), PasswordValidator(require_special = true, max_length = 4))
        result = validate(validator, password)
        @test !result.valid && !isempty(result.errors) && result.strength == :weak
    end
end
@test validate(PasswordValidator(), "Abcdef1\xff").errors == ["Password must be valid UTF-8 text"]
@test validate(PasswordValidator(messages = Dict(:invalid_utf8 => "texto inválido")), "\xff").errors == ["texto inválido"]
@test !validate_password("Abcdef1\xff").valid
@test validate(PasswordValidator(), "Çãabcd1é").valid
end

@testitem "Body UTF-8 -- the vectorized check answers what isvalid does (#1165)" tags=[:core, :security] setup=[NitroCommon] begin
using Test, Nitro, Random
const valid = Nitro.Core.Util.BodyParsers._utf8_valid
# Every byte at which a rule of UTF-8 changes, in every window of four, at the start and past a vector.
const EDGES = UInt8[0x00, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xc1, 0xc2, 0xdf, 0xe0, 0xe1, 0xec, 0xed, 0xee, 0xef, 0xf0, 0xf1, 0xf4, 0xf5, 0xff]
function disagreements(n)
    bad = Vector{UInt8}[]
    check(v) = valid(v) == isvalid(String, v) || push!(bad, copy(v))
    for pre in (0, 1, 61)
        v = fill(0x41, pre + 4)
        for a in EDGES, b in EDGES, c in EDGES, d in EDGES
            v[pre+1] = a; v[pre+2] = b; v[pre+3] = c; v[pre+4] = d
            check(v)
        end
    end
    rng = Xoshiro(1165)
    for _ in 1:n
        check(rand(rng, EDGES, rand(rng, 0:9)))
        # Valid text with one byte changed, which random bytes almost never come near.
        v = Vector{UInt8}(randstring(rng, ['a', 'é', '日', '😀', '\u07ff', '\ud7ff', '\ue000', '\U10ffff'], rand(rng, 1:40)))
        check(v)
        v[rand(rng, eachindex(v))] = rand(rng, EDGES)
        check(v)
        resize!(v, rand(rng, 0:length(v)))
        check(v)
    end
    return bad
end
@test isempty(disagreements(50_000))
# The other shapes a body or a segment comes in.
for s in ("", "é", "日本", "a😀b", "\xff", "日\xe6")
    @test valid(codeunits(s)) == valid(codeunits(SubString("x" * s, 2))) == isvalid(s)
end
end

@testitem "a query key or a cookie name that is not valid UTF-8 (#1203)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: Cookies

@kwdef struct Page1203
    page::Int = 1
end
ran = Ref(false)
# `lowercase` of a text that is not valid UTF-8 throws, which was the 500.
folded(d) = (ran[] = true; Res.json(sort!([lowercase(string(k)) for k in keys(d)])))
app = App()
urlpatterns(app, "",
    path("/dict",     (req, q::Query{Dict{String, String}}) -> folded(q.payload)),
    path("/getquery", req -> folded(getquery(req))),
    path("/payload",  req -> folded(payload(req))),
    path("/struct",   (req, q::Query{Page1203}) -> folded(Dict("page" => q.payload.page))),
    path("/scalar",   (req; page::Int = 1) -> folded(Dict("page" => page))),
    path("/unread",   req -> folded(Dict{String, String}())),
    path("/cookies",  req -> folded(Cookies.parse_cookies(req))))
ask(target, headers = Pair{String, String}[]) =
    (ran[] = false; r = internalrequest(app, Request("GET", target, headers)); (r.status, ran[]))
cookies(line) = String(copy(Vector{UInt8}(internalrequest(app, Request("GET", "/cookies", ["Cookie" => line])).body)))

@testset "a query key is a 400, wherever the query is read" begin
    for route in ("/dict", "/getquery", "/payload", "/struct", "/scalar"), q in ("%80=1", "%80", "page=2&%FF=1")
        @test ask("$route?$q") == (400, false)
    end
    # Valid UTF-8 keys bind as before, and a route that does not read the query does not check it.
    @test ask("/dict?n%C3%A9=1") == (200, true)
    @test ask("/unread?%80=1") == (200, true)
end

@testset "a cookie name is dropped, and the other cookies are kept" begin
    for bad in ("\x80=1", "\x80", "a\xff=1", "\x80=\"q\"")
        @test ask("/cookies", ["Cookie" => bad]) == (200, true)
        @test cookies("ok=1; $bad; n\u00e9=2") == "[\"n\u00e9\",\"ok\"]"
        @test isempty(Cookies.parse_cookies(Dict("cookie" => bad)))
    end
    @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "\x80=1; ok=2"]), "ok") == "2"
end

@testset "the refusal repeats no byte of the key" begin
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    r = Base.CoreLogging.with_logger(() -> internalrequest(app, Request("GET", "/dict?S3CR3T%80=1")), logger)
    @test r.status == 400 && !occursin("S3CR3T", String(copy(Vector{UInt8}(r.body))))
    @test !isempty(logger.logs) && !any(l -> occursin(r"S3CR3T|x80", string(l.message, l.kwargs)), logger.logs)
end
end
