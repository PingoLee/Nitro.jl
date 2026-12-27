@testitem "Extractors" tags=[:core] setup=[NitroCommon] begin

using Base: @kwdef
using Test
using HTTP
using Suppressor
using ProtoBuf
using Nitro
using Nitro: extract, Param, LazyRequest, Extractor, ProtoBuffer, isbodyparam, FormFile, Files
# HTTP.jl v2 exports `Form`/`Cookie` at the top level, which collide with Nitro's
# extractors under `using HTTP`. Import the Nitro ones explicitly to disambiguate.
using Nitro: Form, Cookie

# extend the built-in validate function
import Nitro: validate

include("extensions/protobuf/.messages/test_pb.jl")
using .test_pb: MyMessage

# `Json{T}`/`JsonFragment{T}` require a JSON Content-Type since #327.
const JSON_CT = ["Content-Type" => "application/json"]

struct Person
    name::String
    age::Int
end

@kwdef struct Home
    address::String
    owner::Person
end

# Add a lower bound to age with a global validator
validate(p::Person) = p.age >= 0

# #72: the credential-carrying shape from the issue — a body-bound extractor whose
# deserialized instance holds a submitted password.
struct Login
    username::String
    password::String
end
validate(l::Login) = length(l.password) >= 12
# A stricter check for the same payload is a wrapper type with its own `validate` (#984): there is
# no extractor-local validator any more.
struct StrictLogin
    username::String
    password::String
end
validate(::StrictLogin) = false
struct AdultPerson
    name::String
    age::Int
end
validate(p::AdultPerson) = p.age > 25
struct AdultPerson992
    name::String
    age::Int
end

@testset "Extactor builder sytnax" begin 

    @test Json{Person}() isa Extractor
    @test Json(Person) isa Extractor

    p = Person("joe", 25)

    @test Json(p) isa Extractor
    @test Json(p).payload === p
end

# #992: no extractor constructor takes a validator, and no extractor type has a `validate` field.
# A check goes on the type, `Nitro.validate(::T)`, or on a wrapper type with its own `validate`.
@testset "extractor constructors take no validator (#992)" begin
    f = x -> true
    p = Person("joe", 25)
    for X in (Nitro.Path, Nitro.Query, Nitro.Header, Nitro.Json, Nitro.JsonFragment, Nitro.Form,
              Nitro.Body, Nitro.Files, Nitro.MultipartForm)
        @test X{Person}() isa X{Person}
        @test X(Person) isa X{Person}
        @test X(p).payload === p
        @test_throws MethodError X{Person}(f)
        @test_throws MethodError X(Person, f)
        @test_throws MethodError X(p, f)
        @test !hasfield(X{Person}, :validate)
    end
    @test Nitro.Claims{Person}() isa Nitro.Claims{Person}
    @test Nitro.Claims(Person) isa Nitro.Claims{Person}
    @test_throws MethodError Nitro.Claims{Person}(f)
    @test_throws MethodError Nitro.Claims(Person, f)
    @test !hasfield(Nitro.Claims{Person}, :validate)
    @test Cookie("a", String) isa Cookie{String}
    @test_throws MethodError Cookie("a", String, f)
    @test_throws MethodError Cookie{Int}("a", 3, f)
    @test !hasfield(Cookie{Int}, :validate)
    @test Nitro.Session("sid", Int) isa Nitro.Session{Int}
    @test_throws MethodError Nitro.Session{Int}("sid", 3, f)
    @test !hasfield(Nitro.Session{Int}, :validate)
end

# A typed default that only names its extractor still registers and binds, and the type-level
# `validate` is what checks it: a failing one answers what it did before #992.
validate(p::AdultPerson992) = p.age > 25
adult992(req, body::Json{AdultPerson992} = Json{AdultPerson992}()) = Res.send(body.payload.name)
@testset "a typed default naming its extractor binds; validate(::T) checks it (#992)" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/adult", adult992; method = "POST"))
    ok = internalrequest(app, Request("POST", "/adult", JSON_CT, """{"name":"ann","age":30}"""))
    @test ok.status == 200
    @test String(ok.body) == "ann"
    no = internalrequest(app, Request("POST", "/adult", JSON_CT, """{"name":"kid","age":3}"""))
    @test no.status == 400
    @test String(no.body) == """{"message":"400: Bad Request"}"""
    @test Nitro.header(no, "Content-Type") == "application/json; charset=utf-8"
end

@testset "JSON extract" begin 
    req = Request("GET", "/", JSON_CT, """{"name": "joe", "age": 25}""")
    param = Param(:person, Json{Person}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p.name == "joe"
    @test p.age == 25
end

@testset "kwarg_struct_builder Nested test" begin 
    req = Request("GET", "/", JSON_CT, """
    {
        "address": "123 main street",
        "owner": {
            "name": "joe",
            "age": 25
        }
    }
    """)
    param = Param(:person, Json{Home}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p isa Home
    @test p.owner isa Person
    @test p.address == "123 main street"
    @test p.owner.name == "joe"
    @test p.owner.age == 25
end

@testset "isbodyparam tests" begin 
    param = Param(:person, Json{Home}, missing, false)
    @test isbodyparam(param) == true
end

@testset "Partial JSON extract" begin
    req = Request("GET", "/", JSON_CT, """{ "person": {"name": "joe", "age": 25} }""")
    param = Param(:person, JsonFragment{Person}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p.name == "joe"
    @test p.age == 25

    # The fragment lookup itself is client input: a body missing the key, and a body that
    # is not a JSON object at all, must be ValidationErrors (400) like every sibling
    # extractor -- they used to escape as a KeyError / MethodError and surface as 500s.
    missing_key = Request("GET", "/", JSON_CT, """{ "other": {"name": "joe", "age": 25} }""")
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=missing_key))

    not_an_object = Request("GET", "/", JSON_CT, "not json at all")
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=not_an_object))
end


@testset "Form extract" begin 
    req = Request("GET", "/", [], """name=joe&age=25""")
    param = Param(:form, Form{Person}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p.name == "joe"
    @test p.age == 25


    # Test that negative age trips the global validator
    req = Request("GET", "/", [], """name=joe&age=-4""")
    param = Param(:form, Form{Person}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))


    # Test that age < 25 trips the wrapper type's stricter validator
    req = Request("GET", "/", [], """name=joe&age=10""")
    param = Param(:form, Form{AdultPerson}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))
end


@testset "Path extract" begin 
    req = Request("GET", "/person/john/20", [])
    Nitro.Core._state(req).params = Dict("name" => "john", "age" => "20") # simulate path params

    param = Param(:path, Path{Person}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p.name == "john"
    @test p.age == 20
end


@testset "Query extract" begin 
    req = Request("GET", "/person?name=joe&age=30", [])
    param = Param(:query, Query{Person}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p.name == "joe"
    @test p.age == 30

    # test a wrapper type's stricter validator
    req = Request("GET", "/person?name=joe&age=30", [])
    param = Param(:query, Query{AdultPerson}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p.name == "joe"
    @test p.age == 30
end

@testset "Header extract" begin 
    req = Request("GET", "/person", ["name" => "joe", "age" => "19"])
    param = Param(:header, Header{Person}, missing, false)
    p = extract(param, LazyRequest(request=req)).payload
    @test p.name == "joe"
    @test p.age == 19
end


@testset "Body extract" begin 

    # Parse Float64 from body
    req = Request("GET", "/", [], "3.14")
    param = Param(:form, Body{Float64}, missing, false)
    value = extract(param, LazyRequest(request=req)).payload
    @test value == 3.14

    # Parse String from body
    req = Request("GET", "/", [], "Here's a regular string")
    param = Param(:form, Body{String}, missing, false)
    value = extract(param, LazyRequest(request=req)).payload
    @test value == "Here's a regular string"
end


@kwdef struct Sample
    limit::Int
    skip::Int = 33
end

@kwdef struct PersonWithDefault
    name::String
    age::Int
    value::Float64 = 1.5
end

struct Parameters
    b::Int
end

# The routes' stricter checks, as wrapper types with their own `validate` (#984).
@kwdef struct LimitedSample
    limit::Int
    skip::Int = 33
end
validate(s::LimitedSample) = s.limit > 5
@kwdef struct BoundedPerson
    name::String
    age::Int
    value::Float64 = 1.5
end
validate(s::BoundedPerson) = s.value < 10

@testset "Api tests" begin

    urlpatterns("",
        path("/", function() Res.send("home") end, method="GET"),
        path("/headers", function(req, headers::Header{LimitedSample})
            return headers.payload
        end, method="GET"),
        path("/form", function(req, form::Form{Sample})
            return form.payload |> Res.json
        end, method="POST"),
        path("/query", function(req, query::Query{Sample})
            return query.payload |> Res.json
        end, method="GET"),
        path("/body/string", function(req, body::Body{String})
            return body.payload
        end, method="POST"),
        path("/body/float", function(req, body::Body{Float64})
            return body.payload
        end, method="POST"),
        path("/json", function(req, data::Json{BoundedPerson})
            return data.payload
        end, method="POST"),
        path("/protobuf", function(req, data::ProtoBuffer{MyMessage})
            return protobuf(data.payload)
        end, method="POST"),
        path("/json/partial", function(req, p1::JsonFragment{PersonWithDefault}, p2::JsonFragment{PersonWithDefault})
            return Res.json((p1=p1.payload, p2=p2.payload))
        end, method="POST"),
        path("/path/add/{a}/{b}", function(req, a::Int, path::Path{Parameters}, qparams::Query{Sample}, c::Nullable{Int}=23)
            return a + path.payload.b
        end, method="GET"),
    )

    r = internalrequest(Request("GET", "/"))
    @test r.status == 200
    @test text(r) == "home"

    r = internalrequest(Request("GET", "/path/add/3/7?limit=10"))
    @test r.status == 200
    @test text(r) == "10"

    r = internalrequest(Request("POST", "/form", [], """limit=10&skip=25"""))
    @test r.status == 200
    data = json(r)
    @test data["limit"] == 10
    @test data["skip"] == 25

    r = internalrequest(Request("GET", "/query?limit=10&skip=25"))
    @test r.status == 200
    data = json(r)
    @test data["limit"] == 10
    @test data["skip"] == 25
    
    r = internalrequest(Request("POST", "/body/string", [], """Hello World!"""))
    @test r.status == 200
    @test text(r) == "Hello World!"

    r = internalrequest(Request("POST", "/body/float", [], """3.14"""))
    @test r.status == 200
    @test parse(Float64, text(r)) == 3.14

    @suppress_err begin 
        # should fail since we are missing query params
        r = internalrequest(Request("GET", "/path/add/3/7"))
        @test r.status == 400
    end

    r = internalrequest(Request("GET", "/headers", ["limit" => "10"], ""))
    @test r.status == 200
    data = json(r)
    @test data["limit"] == 10
    @test data["skip"] == 33

    @suppress_err begin 
        # should fail since we are missing query params
        r = internalrequest(Request("GET", "/headers", ["limit" => "3"], ""))
        @test r.status == 400
    end

    @suppress_err begin 
        # value is higher than the limit set in the validator
        r = internalrequest(Request("POST", "/json", JSON_CT, """
        {
            "name": "joe",
            "age": 24,
            "value": 12.0
        }
        """))
        @test r.status == 400
    end

    r = internalrequest(Request("POST", "/json", JSON_CT, """
    {
        "name": "joe",
        "age": 24,
        "value": 4.8
    }
    """))
    data = json(r)
    @test data["name"] == "joe"
    @test data["age"] == 24
    @test data["value"] == 4.8

    r = internalrequest(Request("POST", "/json/partial", JSON_CT, """
    {
        "p1": {
            "name": "joe",
            "age": "24"
        },
        "p2": {
            "name": "kim",
            "age": "25",
            "value": 100.0
        }
    }
    """))

    @test r.status == 200
    data = json(r)
    p1 = data["p1"]
    p2 = data["p2"]

    @test p1["name"] == "joe"
    @test p1["age"] == 24
    @test p1["value"] == 1.5

    @test p2["name"] == "kim"
    @test p2["age"] == 25
    @test p2["value"] == 100

    message = MyMessage(-1, ["a", "b"])
    r = internalrequest(protobuf(message, "/protobuf"))
    decoded_msg = protobuf(r, MyMessage)

    @test decoded_msg isa MyMessage
    @test decoded_msg.a == -1
    @test decoded_msg.b == ["a", "b"]

    # #325: a body that breaks the decode bounds is the client's error. 101 nested unknown
    # groups decoded, and answered 200, on the unbounded decoder. The lying prefix was a 400
    # there too, but only after allocating the 64 MiB it claimed. The bounds themselves are
    # tested in test/extensions/protobuf/protobuf_tests.jl.
    groups101 = vcat(fill(0x1b, 101), fill(0x04, 101))
    for body in (groups101, UInt8[0x12, 0x80, 0x80, 0x80, 0x20])
        @test internalrequest(Request("POST", "/protobuf", ["Content-Type" => "application/protobuf"], body)).status == 400
    end

end

# ─── Helper to build raw multipart/form-data bytes for testing ────────

function _build_multipart(; boundary::String="----TestBoundary7MA4YWxkTrZu0gW", parts::Vector)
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

# Payload types for the MultipartForm{T} extractor tests
struct ImportUpload
    user_id     :: String
    ibge_id     :: Int
    dry_run     :: Union{Nothing, Bool}
    files       :: Vector{FormFile}
end

@kwdef struct SingleFileUpload
    category :: String
    file     :: FormFile
end

@kwdef struct DefaultsUpload
    user_id :: String
    label   :: String = "unlabeled"   # non-nothing default, honored when absent
    retries :: Int    = 3             # non-nothing default, honored when absent
    file    :: FormFile
end

validate(u::ImportUpload) = u.ibge_id > 0 && !isempty(u.user_id)

@testset "Files extractor - single file by name" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "document", :filename => "report.xlsx", :data => "fake xlsx content")
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:document, Files{FormFile}, missing, false)
    result = extract(param, LazyRequest(request=req))
    @test result isa Files{FormFile}
    @test result.payload.filename == "report.xlsx"
    @test String(result.payload.data) == "fake xlsx content"
end

@testset "Files extractor - all files" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "file1", :filename => "data.dbf", :data => "dbf bytes"),
        Dict(:name => "file2", :filename => "sheet.xlsx", :data => "xlsx bytes")
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:files, Files{Vector{FormFile}}, missing, false)
    result = extract(param, LazyRequest(request=req))
    @test result isa Files{Vector{FormFile}}
    @test length(result.payload) == 2
    @test result.payload[1].filename == "data.dbf"
    @test result.payload[2].filename == "sheet.xlsx"
end

@testset "Files extractor - missing field throws ValidationError" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "other", :filename => "file.txt", :data => "content")
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:document, Files{FormFile}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))
end

@testset "Files extractor - empty multipart returns empty vector" begin
    req = Request("POST", "/", ["Content-Type" => "application/json"], """{}""")
    param = Param(:files, Files{Vector{FormFile}}, missing, false)
    result = extract(param, LazyRequest(request=req))
    @test result isa Files{Vector{FormFile}}
    @test isempty(result.payload)
end

@testset "MultipartForm - mixed text fields and files" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :data => "alice"),
        Dict(:name => "ibge_id", :data => "355030"),
        Dict(:name => "dry_run", :data => "true"),
        Dict(:name => "files", :filename => "a.csv", :data => "row1"),
        Dict(:name => "files", :filename => "b.csv", :data => "row2"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    result = extract(param, LazyRequest(request=req))

    @test result isa MultipartForm{ImportUpload}
    data = result.payload
    @test data.user_id == "alice"
    @test data.ibge_id == 355030          # parsed Int
    @test data.dry_run === true           # parsed Bool
    @test length(data.files) == 2         # Vector{FormFile}
    @test data.files[1].filename == "a.csv"
    @test data.files[2].filename == "b.csv"
end

@testset "MultipartForm - optional field absent binds to nothing" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :data => "bob"),
        Dict(:name => "ibge_id", :data => "1"),
        Dict(:name => "files", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    result = extract(param, LazyRequest(request=req))
    @test result.payload.dry_run === nothing
end

@testset "MultipartForm - single FormFile field" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "category", :data => "reports"),
        Dict(:name => "file", :filename => "doc.pdf", :data => "pdf bytes"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{SingleFileUpload}, missing, false)
    result = extract(param, LazyRequest(request=req))
    @test result.payload.category == "reports"
    @test result.payload.file isa FormFile
    @test result.payload.file.filename == "doc.pdf"
end

@testset "MultipartForm - @kwdef defaults honored when fields absent" begin
    # Only user_id + file sent; label/retries absent → declared defaults apply.
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :data => "erin"),
        Dict(:name => "file", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{DefaultsUpload}, missing, false)
    result = extract(param, LazyRequest(request=req)).payload
    @test result.user_id == "erin"
    @test result.label == "unlabeled"   # default, not an error
    @test result.retries == 3           # default, not an error

    # When present, the body value overrides the default.
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :data => "erin"),
        Dict(:name => "label", :data => "q3"),
        Dict(:name => "retries", :data => "7"),
        Dict(:name => "file", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    result = extract(param, LazyRequest(request=req)).payload
    @test result.label == "q3"
    @test result.retries == 7
end

@testset "MultipartForm - @kwdef missing required (no default) throws" begin
    # user_id has no default and is absent → ValidationError, not UndefKeywordError.
    body, ct = _build_multipart(parts=[
        Dict(:name => "file", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{DefaultsUpload}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))
end

@testset "MultipartForm - missing required text field throws" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "ibge_id", :data => "1"),
        Dict(:name => "files", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))
end

@testset "MultipartForm - unparseable number throws" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :data => "x"),
        Dict(:name => "ibge_id", :data => "not-a-number"),
        Dict(:name => "files", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))
end

@testset "MultipartForm - validate(::T) failure throws" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :data => "carol"),
        Dict(:name => "ibge_id", :data => "0"),   # fails validate: ibge_id > 0
        Dict(:name => "files", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))
end

@testset "MultipartForm - validation error message stays bounded (no file-byte dump)" begin
    # A large uploaded file that fails validation must NOT dump its bytes into
    # the error message (which would otherwise bloat logs by ~the file size).
    big = repeat("A", 200_000)
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :data => "carol"),
        Dict(:name => "ibge_id", :data => "0"),          # fails validate: ibge_id > 0
        Dict(:name => "files", :filename => "big.csv", :data => big),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    err = try
        extract(param, LazyRequest(request=req)); nothing
    catch e
        e
    end
    @test err isa Nitro.Core.Errors.ValidationError
    @test length(err.msg) < 2_000          # bounded, not ~200 KB
    @test !occursin(big, err.msg)          # the file bytes are not embedded
    @test occursin("ImportUpload", err.msg)  # still names the failing type
end

# #72: for a body-bound extractor the validated instance *is* the client's
# deserialized payload, so interpolating it put submitted credentials into `.msg` —
# which is app-reachable through `showerror` and any `catch ValidationError`. Both
# `try_validate` branches had the same interpolation, so both are covered here.
@testset "validation errors never echo the submitted payload (#72)" begin
    extract_err(param, body) = try
        extract(param, LazyRequest(request = Request("POST", "/", JSON_CT, body)))
        nothing
    catch e
        e
    end

    # Case 1 — the global `validate(::Login)` rejects: password shorter than 12.
    err1 = extract_err(Param(:credentials, Json{Login}, missing, false),
                       """{"username":"u-c1-sentinel","password":"pw-c1"}""")
    # Case 2 — a wrapper type's own `validate` rejects (a stricter check for the same payload).
    err2 = extract_err(Param(:credentials, Json{StrictLogin}, missing, false),
                       """{"username":"u-c2-sentinel","password":"pw-c2-long-enough"}""")

    for (err, secret, user) in ((err1, "pw-c1", "u-c1-sentinel"),
                                (err2, "pw-c2-long-enough", "u-c2-sentinel"))
        @test err isa Nitro.Core.Errors.ValidationError
        @test !occursin(secret, err.msg)                 # the submitted password
        @test !occursin(user, err.msg)                   # any other submitted value
        @test !occursin(secret, sprint(showerror, err))  # showerror is app-reachable too
        # Still diagnosable: the parameter and its type.
        @test occursin("credentials", err.msg)
        @test occursin("Login", err.msg)
    end

    # ...and the validator that rejected it: the `validate` method, by its module. The
    # identification carries no submitted value.
    #
    # This used to pin the SOURCE LOCATION (`occursin("extractor_tests.jl", err2.msg)`),
    # with a note that hardening it "must supply a replacement rather than simply dropping
    # it". #327 is that hardening -- `.msg` reaches clients, and `Base.which` rendered the
    # validator's absolute path -- and the module-based identity below is the replacement.
    for err in (err1, err2)
        @test occursin("validate", err.msg)
        @test !occursin(".jl", err.msg)
        @test !occursin('/', err.msg) && !occursin('\\', err.msg)
    end

    # The other branch: `safe_extract` wraps a deserialization failure and attaches the
    # underlying exception as `.cause`. Its `.msg` is value-free too, which is what makes
    # the `@debug message=error.msg` line in `handlerequest` safe — and as of #130 the
    # rendered forms are value-free as well, so the payload cannot come back that way
    # either. The cause is still ATTACHED and still carries the submitted bytes; only an
    # explicit opt-in reaches it.
    bs = Char(0x5c)   # one real backslash → an invalid JSON escape inside the password
    parse_err = extract_err(Param(:credentials, Json{Login}, missing, false),
                            string("{\"username\":\"u-c3\",\"password\":\"pw-c3", bs, "qX\"}"))
    @test parse_err isa Nitro.Core.Errors.ValidationError
    @test !occursin("pw-c3", parse_err.msg)
    @test !occursin("u-c3", parse_err.msg)
    @test occursin("credentials", parse_err.msg)

    # #130 — the assertion this testset was written to be able to make. Both rendered
    # forms, because a logger that treats `exception=` as a plain value reaches `show`
    # rather than `showerror`, and the default struct `show` printed every field.
    @test !occursin("pw-c3", sprint(showerror, parse_err))
    @test !occursin("Caused by", sprint(showerror, parse_err))
    @test !occursin("pw-c3", sprint(show, parse_err))
    @test occursin("ArgumentError", sprint(show, parse_err))   # the type survives, not the value

    # ...and these are real guards, not vacuous ones: the cause IS attached and DOES carry
    # the submitted password, so all four assertions above fail against the unpatched
    # renderers. If this pair ever goes red, the sentinel stopped being present and those
    # four silently stopped proving anything — they do not quietly become theater.
    @test parse_err.cause isa Exception
    @test occursin("pw-c3", sprint(showerror, parse_err.cause))

    # The opt-in still renders the chain, which is what makes keeping `.cause` worthwhile.
    @test occursin("Caused by", sprint(io -> showerror(io, parse_err; cause = true)))
    @test occursin("pw-c3", sprint(io -> showerror(io, parse_err; cause = true)))
    # One formatter, not two: the helper must never drift from the kwarg it wraps.
    @test Nitro.Core.Errors.cause_report(parse_err) ==
          sprint(io -> showerror(io, parse_err; cause = true))
end

# #141: `safe_extract` is a wrap site, and a wrap site must not launder control flow. An
# interrupt arriving while a body-bound extractor deserializes is not client input -- turning
# it into a `ValidationError` means `handlerequest` never excludes it from the `@error` branch
# and `serve` never shuts down on it. `test/util_tests.jl` covers the same rule for the sibling
# site `parseparam_checked`.
@testset "safe_extract rethrows InterruptException instead of wrapping it (#141)" begin
    param = Param(:credentials, Json{Login}, missing, false)

    # The defect. Against the unpatched code this raised ValidationError, so the assertion
    # fails there rather than passing for the wrong reason.
    @test_throws InterruptException Nitro.Extractors.safe_extract(param) do
        throw(InterruptException())
    end

    # The guard must be narrow: every OTHER exception still becomes a 400 with the original
    # attached as `.cause`. Without this half, `catch e; rethrow(); end` would pass the test above.
    wrapped = try
        Nitro.Extractors.safe_extract(param) do
            throw(ArgumentError("DESERIALIZER-SENTINEL"))
        end
        nothing
    catch e
        e
    end
    @test wrapped isa Nitro.Core.Errors.ValidationError
    @test wrapped.cause isa ArgumentError
    # ...and a ValidationError raised inside still passes through unwrapped, not double-wrapped.
    inner = Nitro.Core.Errors.ValidationError("inner")
    rethrown = try
        Nitro.Extractors.safe_extract(param) do
            throw(inner)
        end
        nothing
    catch e
        e
    end
    @test rethrown === inner
end

@testset "MultipartForm - non-multipart body throws" begin
    # A 415 since #327, like a JSON extractor given the wrong type; it was a 400.
    req = Request("POST", "/", ["Content-Type" => "application/json"], """{}""")
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    @test_throws Nitro.Core.Errors.UnsupportedMediaTypeError extract(param, LazyRequest(request=req))
end

@testset "MultipartForm - empty multipart body reports the missing field, not Content-Type" begin
    # A well-formed multipart/form-data body with no parts must NOT be reported
    # as a Content-Type error — the message should name the missing field.
    boundary = "----TestBoundaryEmpty"
    req = Request("POST", "/",
        ["Content-Type" => "multipart/form-data; boundary=$boundary"],
        "--$boundary--\r\n")
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    err = try
        extract(param, LazyRequest(request=req))
        nothing
    catch e
        e
    end
    @test err isa Nitro.Core.Errors.ValidationError
    @test occursin("user_id", err.msg)
    @test !occursin("Content-Type", err.msg)
end

@testset "MultipartForm - file given where text expected throws" begin
    body, ct = _build_multipart(parts=[
        Dict(:name => "user_id", :filename => "oops.txt", :data => "uploaded"),  # file, but user_id is text
        Dict(:name => "ibge_id", :data => "1"),
        Dict(:name => "files", :filename => "x.csv", :data => "data"),
    ])
    req = Request("POST", "/", ["Content-Type" => ct], body)
    param = Param(:payload, MultipartForm{ImportUpload}, missing, false)
    @test_throws Nitro.Core.Errors.ValidationError extract(param, LazyRequest(request=req))
end

end

@testitem "MultipartForm end-to-end dispatch" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Nitro: path, FormFile, MultipartForm

# Uses a *local* App + internalrequest, so this item mutates no global
# router/server state and is safe to run in parallel with other test items.

struct E2EUpload
    user_id :: String
    count   :: Int
    files   :: Vector{FormFile}
end

function upload_handler(req, payload::MultipartForm{E2EUpload})
    data = payload.payload
    return Res.json(Dict(
        "user_id"   => data.user_id,
        "count"     => data.count,
        "num_files" => length(data.files),
        "first"     => isempty(data.files) ? "" : data.files[1].filename,
    ))
end

function _multipart_request(target)
    boundary = "----E2EBoundary"
    io = IOBuffer()
    for part in [
        (name="user_id", data="dave"),
        (name="count", data="3"),
        (name="files", filename="a.csv", data="r1"),
        (name="files", filename="b.csv", data="r2"),
    ]
        write(io, "--$boundary\r\n")
        if haskey(part, :filename)
            write(io, "Content-Disposition: form-data; name=\"$(part.name)\"; filename=\"$(part.filename)\"\r\n")
            write(io, "Content-Type: application/octet-stream\r\n")
        else
            write(io, "Content-Disposition: form-data; name=\"$(part.name)\"\r\n")
        end
        write(io, "\r\n$(part.data)\r\n")
    end
    write(io, "--$boundary--\r\n")
    return Request("POST", target, ["Content-Type" => "multipart/form-data; boundary=$boundary"], take!(io))
end

ctx = Nitro.Core.App()
Nitro.Core.Routing.urlpatterns(ctx, "/api", Nitro.RouteDefinition[
    path("/upload", upload_handler, method="POST"),
])

r = Nitro.Core.internalrequest(ctx, _multipart_request("/api/upload"))
@test r.status == 200
body = Nitro.json(r)
@test body["user_id"] == "dave"
@test body["count"] == 3
@test body["num_files"] == 2
@test body["first"] == "a.csv"

# Bad payload (count not a number) → 400 ValidationError
bad = Request("POST", "/api/upload",
    ["Content-Type" => "multipart/form-data; boundary=b"],
    "--b\r\nContent-Disposition: form-data; name=\"user_id\"\r\n\r\nx\r\n--b\r\nContent-Disposition: form-data; name=\"count\"\r\n\r\nNaN\r\n--b--\r\n")
r = Nitro.Core.internalrequest(ctx, bad)
@test r.status == 400

end

@testitem "MultipartForm binds the text types Form binds (#1185)" tags=[:core, :security] setup=[NitroCommon] begin
using Test, Nitro, Dates, UUIDs
using Nitro: Request, FormFile, internalrequest
import URIs

@enum Kind stock prices
struct Code; n::Int; end
Base.parse(::Type{Code}, s::String) = startswith(s, "C") ? Code(parse(Int, s[2:end])) : throw(ArgumentError("bad code: $s"))
struct Broken; n::Int; end
Base.parse(::Type{Broken}, ::String) = throw(StackOverflowError())
struct Nested; x::Int; end
struct Handled; x::Dict{String, Int}; end
Nitro.Core.Extractors.extract(p::Nitro.Param{MultipartForm{Handled}}, ::Nitro.LazyRequest) =
    MultipartForm(Handled(Dict("own" => 1)))
@kwdef struct Defaulted
    v::Vector{Nested} = Nested[]
    file::Union{FormFile, Nothing}
end
struct One{T}; v::T; end

# The handler is built by `eval`: Julia erases a static parameter from a closure's own signature.
function app_for(P)
    app = App()
    handler = Core.eval(@__MODULE__, :((req, x::$P) -> Res.send(repr(x.payload.v))))
    Base.invokelatest(urlpatterns, app, "", path("/x", handler; method = "POST"))
    return app
end
ask(app, req) = (r = Base.invokelatest(internalrequest, app, req); (r.status, r.status == 200 ? Nitro.text(r) : ""))
part(name, value; file = "") = "--B\r\nContent-Disposition: form-data; name=\"$name\"$file\r\n\r\n$value\r\n"
multipart_body(parts...) = Request("POST", "/x", ["Content-Type" => "multipart/form-data; boundary=B"], join(parts) * "--B--\r\n")
by_multipart(app, value) = ask(app, multipart_body(part("v", value)))
by_form(app, value) = ask(app, Request("POST", "/x", ["Content-Type" => "application/x-www-form-urlencoded"], "v=" * URIs.escapeuri(value)))

const TEXTS = ["", "stock", "nope", "0", "9", "ab", " 2026-01-31", "2026-01-31", "2026-13-31", "2026-01-31T10:20:30", "10:20:30",
               "0a1b2c3d-0a1b-4c2d-8e3f-0a1b2c3d4e5f", "C7", "\"2026-01-31\"", "[1,2]", "{\"x\":1}", "null"]

@testset "$T: one text, one answer" for T in (Kind, Date, DateTime, Time, UUID, Char, Code, AbstractString, Any,
                                              Union{Kind, Nothing}, Union{Date, String}, Union{Int, Kind})
    multipart, form = app_for(MultipartForm{One{T}}), app_for(Form{One{T}})
    answers = [by_multipart(multipart, text) for text in TEXTS]
    @test answers == [by_form(form, text) for text in TEXTS]
    @test any(a -> a[1] == 200, answers)
end

# What `Form` reads another way, and `MultipartForm` keeps.
@testset "numbers, Bool and lists bind as before" begin
    int, float, bool, list = (app_for(MultipartForm{One{T}}) for T in (Int, Float64, Bool, Vector{String}))
    @test by_multipart(int, " 5 ") == (200, "5") && by_multipart(int, "1.5")[1] == 400
    @test by_multipart(float, "1.5") == (200, "1.5") && by_multipart(float, "nan")[1] == by_multipart(float, "1e999")[1] == 400
    @test by_multipart(bool, "yes") == (200, "true") && by_multipart(bool, "no") == (200, "false") && by_multipart(bool, "stock")[1] == 400
    @test ask(list, multipart_body(part("v", "a"), part("v", "b"))) == (200, "[\"a\", \"b\"]")
    # Beside a String, a number is still tried first, and no other type is.
    @test by_multipart(app_for(MultipartForm{One{Union{Int, String}}}), "5") == (200, "5")
    @test by_multipart(app_for(MultipartForm{One{Union{Date, String}}}), "2026-01-31") == (200, "\"2026-01-31\"")
end

# A repeated field fills a list of any text type: each text binds, or is refused, as it would be alone in a
# single field.
bound(T, sent) = Base.invokelatest(Nitro.Core.Extractors.multipart_struct_builder, One{T}, Dict{String, Any}("v" => sent)).v
@testset "a list of $E from a repeated field" for E in (Int, UInt8, Float64, Bool, Kind, Date, DateTime, Time, UUID, Char, Code,
                                                        AbstractString, Any, Union{Int, Kind}, Union{Date, String}, Union{Int, Float64})
    single, list = app_for(MultipartForm{One{E}}), app_for(MultipartForm{One{Vector{E}}})
    texts = [TEXTS; "1.5"; "true"; "yes"; " 5 "; "nan"; "1e999"; "300"]
    good = filter(t -> by_multipart(single, t)[1] == 200, texts)
    @test !isempty(good)
    @test [by_multipart(list, t)[1] for t in texts] == [by_multipart(single, t)[1] for t in texts]
    @test [only(bound(Vector{E}, t)) for t in good] == [bound(E, t) for t in good]
    # `Form` reads numbers, `Bool` and some unions another way, in a single field as in a list (below).
    if E in (Kind, Date, DateTime, Time, UUID, Char, Code)
        form = app_for(Form{One{Vector{E}}})
        @test [by_multipart(list, t) for t in texts] == [by_form(form, t) for t in texts]
    end
    # All of them at once, in the order sent, and one bad text among good ones refuses the request.
    all_good = bound(Vector{E}, good)
    @test all_good isa Vector{E} && length(all_good) == length(good)
    @test ask(list, multipart_body((part("v", t) for t in good)...)) == (200, repr(all_good))
    bad = setdiff(texts, good)
    isempty(bad) || @test ask(list, multipart_body(part("v", good[1]), part("v", bad[1])))[1] == 400
end

@testset "a list that is absent, optional, or sent as a file" begin
    list, optional = app_for(MultipartForm{One{Vector{Int}}}), app_for(MultipartForm{One{Union{Vector{Int}, Nothing}}})
    @test ask(list, multipart_body(part("w", "1")))[1] == 400
    @test ask(list, multipart_body(part("v", "1"; file = "; filename=\"a\"")))[1] == 400
    @test ask(optional, multipart_body(part("w", "1"))) == (200, "nothing")
    @test ask(optional, multipart_body(part("v", "1"), part("v", "2"))) == (200, "[1, 2]")
end

@testset "a NamedTuple binds as a struct does" begin
    app = app_for(MultipartForm{@NamedTuple{v::String, kind::Kind, note::Union{String, Nothing}, file::FormFile}})
    file = part("file", "x"; file = "; filename=\"a\"")
    @test ask(app, multipart_body(part("v", "a"), part("kind", "stock"), file)) == (200, "\"a\"")
    @test ask(app, multipart_body(part("v", "a"), file))[1] == 400
end

@testset "a file where a text belongs, a missing field, and two values" begin
    kind = app_for(MultipartForm{One{Kind}})
    @test ask(kind, multipart_body(part("v", "stock"; file = "; filename=\"a\"")))[1] == 400
    @test ask(kind, multipart_body(part("w", "stock")))[1] == 400
    @test ask(kind, multipart_body(part("v", "stock"), part("v", "prices")))[1] == 400
    @test ask(app_for(MultipartForm{One{Union{Kind, Nothing}}}), multipart_body(part("w", "x"))) == (200, "nothing")
end

@testset "a refusal never holds the submitted text" begin
    secret = "C-S3NT1NEL"
    for T in (Kind, Date, Code, Union{Kind, Date}, Vector{Int}, Vector{Bool}, Vector{Code}, Vector{Union{Kind, Date}},
              Union{Vector{Kind}, Nothing})
        app = app_for(MultipartForm{One{T}})
        io = IOBuffer()
        r = Base.CoreLogging.with_logger(Base.CoreLogging.SimpleLogger(io, Base.CoreLogging.Debug)) do
            Base.invokelatest(internalrequest, app, multipart_body(part("v", secret)))
        end
        log = String(take!(io))
        @test r.status == 400 && !isempty(log)
        @test !occursin("S3NT1NEL", log) && !occursin("S3NT1NEL", Nitro.text(r))
        # Nor what an application that catches the error can print, the errors behind it included.
        parsed = Dict{String, Any}("v" => secret)
        shown = try
            Nitro.Core.Extractors.multipart_struct_builder(One{T}, parsed)
        catch e
            @test e isa Nitro.ValidationError && e.cause === nothing && occursin("'v'", e.msg)
            sprint(showerror, e; context = :limit => false) * join(repr(x.exception) for x in current_exceptions())
        end
        @test !occursin("S3NT1NEL", shown)
    end
end

@testset "an exhausted stack is not the client's mistake" begin
    for T in (Broken, Union{Broken, Kind}, Vector{Broken}, Vector{Union{Broken, Kind}})
        @test_throws StackOverflowError Nitro.Core.Extractors.multipart_struct_builder(One{T}, Dict{String, Any}("v" => "stock"))
    end
end

@testset "a field no form can fill is refused at registration: $T" for T in (Nested, Dict{String, Int}, Vector{Nested},
        Vector{Vector{Int}}, Vector{Dict{String, Int}}, Vector{Integer}, Vector{Rational{Int}}, Vector{Nothing}, Vector, Tuple{Int, Int}, Integer, Real, Rational{Int}, Union{Nested, Nothing}, Nothing)
    refused = @test_throws ArgumentError app_for(MultipartForm{One{T}})
    @test contains(refused.value.msg, "'x' of route /x") && contains(refused.value.msg, "field 'v' is a $T")
end

@testset "a default does not excuse it, one member of a union does, and an app's own extract is its own business" begin
    @test_throws "field 'v'" app_for(MultipartForm{Defaulted})
    @test by_multipart(app_for(MultipartForm{One{Union{Dict{String, Int}, String}}}), "{}") == (200, "\"{}\"")
    app = App()
    urlpatterns(app, "", path("/x", (req, h::MultipartForm{Handled}) -> Res.json(h.payload.x); method = "POST"))
    @test ask(app, multipart_body()) == (200, "{\"own\":1}")
end
end

@testitem "Extractors decode percent-encoding exactly once (#70)" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Nitro: path

# The scalar binding path (`parseparam`) and the extractor binding path
# (`struct_builder`/`parsetype`) used to disagree, each correct for one source and wrong for
# the other: scalars decoded query values twice, while `Path{T}` never decoded at all -- a
# `/files/a%2Fb` request reached the struct field as the literal "a%2Fb". Both now read the
# single decode performed by the `Types.*` accessor, so the two must agree on every URL.

struct PathBox;  v::String; end
struct QueryBox; q::String; end

ctx = Nitro.Core.App()
Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
    path("/ext/{v}", (req, p::Nitro.Path{PathBox}, q::Nitro.Query{QueryBox}) ->
             Res.send("$(p.payload.v)|$(q.payload.q)"), method="GET"),
    path("/scalar/{v}", (req, v::String, q::String) -> Res.send("$v|$q"), method="GET"),
])
get_(t) = Nitro.Core.internalrequest(ctx, Request("GET", t))

@testset "Path{T} decodes -- the half that never did" begin
    @test Nitro.text(get_("/ext/a%2Fb?q=x"))   == "a/b|x"
    @test Nitro.text(get_("/ext/a%20b?q=x"))   == "a b|x"
    # One decode only: `%252B` must land as `%2B`, not as `+`.
    @test Nitro.text(get_("/ext/a%252Bb?q=x")) == "a%2Bb|x"
end

@testset "Query{T} is unchanged -- it was already correct" begin
    @test Nitro.text(get_("/ext/v?q=100%25%20off")) == "v|100% off"
    @test Nitro.text(get_("/ext/v?q=a%252Bb"))      == "v|a%2Bb"
end

@testset "the two binding paths agree" begin
    # This agreement is the point of the change: same URL, same values, whichever way the
    # handler declares its parameters.
    for target in ("/%s/a%%2Fb?q=100%%25%%20off", "/%s/a%%20b?q=a%%252Bb", "/%s/plain?q=50%%25")
        ext    = Nitro.text(get_(Base.replace(target, "%s" => "ext")))
        scalar = Nitro.text(get_(Base.replace(target, "%s" => "scalar")))
        @test ext == scalar
    end
end

end


# -- #293 -----------------------------------------------------------------------------------
#
# A `Cookie{T}` parameter reads a cookie under a name other than its own. That name used to come
# from a `Cookie(name, T)` default, whose validator `try_validate` read off the default: `Cookie` had
# no such field at first, so the route answered 500 whenever the cookie was *present*. The absent
# case returns before `try_validate`, which is why the direct-call test in cookies_tests.jl never
# saw it -- these go through a real route. Since #984 the name is `path(…; cookie_names = …)` and
# the check is on the type (#988).
@testitem "Cookie{T} under another name, through cookie_names (#293)" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Nitro: path, Cookie

@enum Shade light dark neon
Nitro.validate(s::Shade) = s != neon

theme_(req, theme::Cookie{String}) = Res.send(something(theme.value, "absent"))
shade_(req, theme::Cookie{Shade}) = Res.send(string(something(theme.value, "absent")))
count_(req, n::Cookie{Int}) = Res.send(string(something(n.value, -1)))

ctx = Nitro.Core.App()
Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
    path("/renamed", theme_; cookie_names = (theme = "ui-theme",)),
    path("/validated", shade_; cookie_names = (theme = "ui-theme",)),
    path("/typed", count_; cookie_names = (n = "count",)),
])
get_(t, cookie=nothing) = Nitro.Core.internalrequest(ctx,
    Request("GET", t, isnothing(cookie) ? Pair{String,String}[] : ["Cookie" => cookie]))

@testset "reads the named cookie, present or absent" begin
    r = get_("/renamed", "ui-theme=blue")
    @test r.status == 200
    @test Nitro.text(r) == "blue"
    @test Nitro.text(get_("/renamed")) == "absent"
    # The mapped name replaces the parameter's -- a cookie called `theme` is not read.
    @test Nitro.text(get_("/renamed", "theme=blue")) == "absent"
end

@testset "the type's validator runs on a present cookie" begin
    @test Nitro.text(get_("/validated", "ui-theme=dark")) == "dark"
    @test get_("/validated", "ui-theme=neon").status == 400
    @test get_("/validated", "ui-theme=blue").status == 400
    @test Nitro.text(get_("/validated")) == "absent"
end

@testset "the value parses as T" begin
    @test Nitro.text(get_("/typed", "count=7")) == "7"
    @test get_("/typed", "count=seven").status == 400
end

@testset "constructors take a name and a type or a value, no validator (#992)" begin
    @test Cookie("a", String).value === nothing
    @test Cookie("a", "v").value == "v"
    @test Cookie{Int}("a", 3).value == 3
    @test Cookie{Int}("a").value === nothing
    @test_throws MethodError Cookie("a", String, t -> true)
end

# An extractor type defined outside `src/extractors.jl` (`ProtoBuffer{T}` is one) goes through the
# same type-level `validate`, and must not turn its own default into a 500.
struct NoValidatorExtractor{T} <: Nitro.Types.Extractor{T}
    payload::T
end
@testset "try_validate tolerates an extractor with no validate field" begin
    param = Nitro.Types.Param(name=:x, type=NoValidatorExtractor{Int},
                              default=NoValidatorExtractor(1), hasdefault=true)
    @test Nitro.Core.Extractors.try_validate(param, 5) == 5
end

end


# -- #294 -----------------------------------------------------------------------------------
#
# JSON.jl 1.x knows StructUtils-style defaults, not `Base.@kwdef`'s, so `Json{T}` answered a body
# that omitted a defaulted field with a 400 -- including the Request Body tutorial's own
# `ProductSearch` example. `Query{T}`/`Form{T}`/`JsonFragment{T}` go through `struct_builder` and
# always honored the defaults.
@testitem "Json{T} honors @kwdef field defaults (#294)" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using JSON
using Nitro
using Nitro: path

# The tutorial's struct, verbatim.
@kwdef struct ProductSearch
    name     :: String = ""
    category :: String = ""
    limit    :: Int    = 20
end
@kwdef struct Paging
    page :: Int = 1
    size :: Int = 10
end
@kwdef struct Mixed
    id     :: Int                              # required
    note   :: Union{String, Nothing}           # no default, but admits `nothing`
    label  :: Union{String, Nothing} = "none"  # a default beats the null
    paging :: Paging = Paging()
    tags   :: Vector{String} = String[]
    scale  :: Float64 = id * 2.0               # a default computed from another field
end
struct Plain; q::String; limit::Int; end
# The tutorial's validated search: the same fields, with the check on the type (#984).
@kwdef struct CheckedSearch
    name     :: String = ""
    category :: String = ""
    limit    :: Int    = 20
end
Nitro.validate(q::CheckedSearch) = !isempty(q.name) || !isempty(q.category)

ctx = Nitro.Core.App()
Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
    path("/search", (req, s::Json{ProductSearch}) -> Res.json(s.payload); method = "POST"),
    path("/validated", (req, s::Json{CheckedSearch}) -> Res.json(s.payload); method = "POST"),
    path("/mixed", (req, m::Json{Mixed}) -> Res.json(m.payload); method = "POST"),
    path("/plain", (req, p::Json{Plain}) -> Res.json(p.payload); method = "POST"),
])
post(t, body) = Nitro.Core.internalrequest(ctx,
    Request("POST", t, ["Content-Type" => "application/json"], body))
bound(r) = JSON.parse(Nitro.text(r))

@testset "a partial body binds, absent fields take their defaults" begin
    r = post("/search", """{"name":"lamp"}""")
    @test r.status == 200
    @test bound(r) == Dict("name" => "lamp", "category" => "", "limit" => 20)
    @test bound(post("/search", "{}")) == Dict("name" => "", "category" => "", "limit" => 20)
    # A full body is unchanged, and an unknown key is still ignored.
    @test bound(post("/search", """{"name":"a","category":"b","limit":5,"extra":1}""")) ==
          Dict("name" => "a", "category" => "b", "limit" => 5)
end

@testset "the tutorial's inline validator sees the partial body" begin
    @test post("/validated", """{"category":"tools"}""").status == 200
    @test post("/validated", """{"limit":3}""").status == 400
end

@testset "a missing required field is still a 400" begin
    @test post("/mixed", """{"note":"x"}""").status == 400
end

@testset "absent fields follow JSON.jl's rule: default, else null" begin
    m = bound(post("/mixed", """{"id":2}"""))
    @test m["id"] == 2
    @test m["note"] === nothing
    @test m["label"] == "none"
    @test m["paging"] == Dict("page" => 1, "size" => 10)
    @test m["tags"] == String[]
    @test m["scale"] == 4.0
end

@testset "a directly nested @kwdef struct binds partially too" begin
    m = bound(post("/mixed", """{"id":1,"paging":{"size":50},"tags":["a"],"label":null}"""))
    @test m["paging"] == Dict("page" => 1, "size" => 50)
    @test m["tags"] == ["a"]
    @test m["label"] === nothing   # a present `null` is a value, not an absence
end

@testset "malformed and mistyped bodies are still 400s" begin
    @test post("/search", """{"name":"a"} trailing""").status == 400
    @test post("/search", """{"name":""").status == 400
    @test post("/search", "[1,2]").status == 400
    @test post("/search", "").status == 400
    @test post("/search", """{"limit":"many"}""").status == 400
    @test post("/mixed", """{"id":1,"paging":{"size":"big"}}""").status == 400
end

@testset "a plain struct is unchanged -- every field is required" begin
    @test bound(post("/plain", """{"q":"x","limit":1}""")) == Dict("q" => "x", "limit" => 1)
    @test post("/plain", """{"q":"x"}""").status == 400
end

@kwdef struct WithMissing; id::Int; m::Union{Int, Missing}; end
@testset "absent-field fill reaches `missing` too" begin
    w = Nitro.Core.Extractors.json_bind(WithMissing, """{"id":1}""")
    @test w.id == 1
    @test w.m === missing
end

# A struct that already speaks StructUtils is JSON.jl's to bind: its field tags must survive.
# Taking the per-field path dropped them, so `{"bee":"y"}` bound the default "x" with a 200.
JSON.StructUtils.@kwarg struct Tagged
    a :: Int    = 3
    b :: String = "x" &(json=(name="bee",),)
end
@testset "StructUtils field tags are honored, not dropped" begin
    @test Nitro.Core.Extractors.json_bind(Tagged, """{"bee":"y"}""") == JSON.parse("""{"bee":"y"}""", Tagged)
    @test Nitro.Core.Extractors.json_bind(Tagged, """{"bee":"y"}""").b == "y"
    @test Nitro.Core.Extractors.json_bind(Tagged, "{}") == Tagged(3, "x")
end

@testset "the missing-field error names the field, never a value" begin
    err = try
        Nitro.Core.Extractors.json_bind(Mixed, """{"note":"secret-value"}""")
    catch e
        e
    end
    @test err isa Nitro.Core.Errors.ValidationError
    @test occursin("'id'", sprint(showerror, err))
    @test !occursin("secret-value", sprint(showerror, err))
end

end


# -- #493 -----------------------------------------------------------------------------------
#
# `json_bind` used to parse a `@kwdef` body twice -- into `Dict{String, JSON.JSONText}`, then each
# field again -- which made a large `@kwdef` body slower to bind than an untyped `getjson`. It is
# now one parse through the `KwdefBind{T}` hook. The #294 testitem above is the behavior contract;
# this one pins the edges the walk handles itself, against the old two-pass bind as the reference.
@testitem "json_bind binds a @kwdef body in one pass (#493)" tags=[:core] setup=[NitroCommon] begin

using Test
using JSON
using Nitro

const E  = Nitro.Core.Extractors
const BP = Nitro.Core.Util.BodyParsers

@kwdef struct Page; page::Int = 1; size::Int = 10; end
@kwdef struct Order
    id     :: Int
    note   :: Union{String, Nothing}
    label  :: Union{String, Nothing} = "none"
    page   :: Page = Page()
    tags   :: Vector{String} = String[]
end
@kwdef struct Defaults; a::Int = 1; b::String = "x"; end
struct Row; id::Int; label::String; end
@kwdef struct Rows; rows::Vector{Row} = Row[]; end
struct PlainRows; rows::Vector{Row}; end

# The pre-#493 bind, verbatim: the third source the new walk is judged against.
function two_pass(::Type{T}, text) where {T}
    E.binds_by_keyword(T) || return BP._parse_json_bounded(text, T; style = BP.NITRO_READ_STYLE)
    fields = BP._parse_json_bounded(text, Dict{String, JSON.JSONText}; style = BP.NITRO_READ_STYLE)
    kwargs = Pair{Symbol, Any}[]
    for name in fieldnames(T)
        raw = get(fields, String(name), nothing)
        isnothing(raw) && continue
        push!(kwargs, name => two_pass(fieldtype(T, name), raw.value))
    end
    return Nitro.Core.Reflection.kw_construct(T, kwargs)
end
outcome(f) = try
    (:bound, JSON.json(f()))
catch e
    e isa Nitro.Core.Errors.ValidationError || e isa ArgumentError || e isa MethodError ||
        rethrow()
    (:refused, nothing)      # what `safe_extract` turns into a 400
end
@testset "agrees with the two-pass bind on every edge" begin
    for (T, body) in [
            (Order, """{"id":2}"""),
            (Order, """{"id":1,"page":{"size":50},"tags":["a"],"label":null}"""),
            (Order, """{"note":"x"}"""),
            (Order, """{"id":1} trailing"""),
            (Order, """{"id":1,"page":{"size":2}} x"""),
            (Order, """{"id":"""),
            (Order, ""),
            (Order, """{"id":1,"page":{"size":"big"}}"""),
            (Order, """{"id":1,"id":7}"""),
            (Order, """{"id":1,"zzz":{"a":[1,{"b":[2]}]}}"""),
            (Order, """{"id":1,"page":null}"""),
            (Order, """{"id":1,"page":[]}"""),
            (Order, """{"id":1,"page":{}}"""),
            (Order, """{"id":1,"page":[1,2]}"""),
            (Order, """{"id":1,"page":"p"}"""),
            (Order, """  {"id":3}  """),
            (Defaults, "[1,2]"), (Defaults, "[]"), (Defaults, "{}"), (Defaults, "\"s\""),
            (Defaults, "3"), (Defaults, "null"), (Defaults, "{} x"),
            (Defaults, """{"a":2,"b":"q","a":5}"""), (Defaults, """{"\\u0061":7}"""),
        ]
        @test outcome(() -> E.json_bind(T, body)) == outcome(() -> two_pass(T, body))
    end
end

@testset "a repeated key binds its last value" begin
    @test E.json_bind(Defaults, """{"a":2,"b":"q","a":5}""") == Defaults(5, "q")
end

# The one deliberate difference from the two-pass bind, which kept only a repeated key's last text
# and parsed that: every occurrence is parsed now, as JSON.jl's plain-struct path does, so an
# invalid one refuses the body.
@testset "an invalid occurrence of a repeated key refuses the body" begin
    @test outcome(() -> two_pass(Defaults, """{"a":"bad","a":5}""")) == (:bound, """{"a":5,"b":"x"}""")
    @test outcome(() -> E.json_bind(Defaults, """{"a":"bad","a":5}""")) == (:refused, nothing)
    @test outcome(() -> E.json_bind(Order, """{"id":1,"page":{"size":"x"},"page":{"size":2}}""")) ==
          (:refused, nothing)
end

@kwdef struct Wide
    f01::Int = 0; f02::Int = 0; f03::Int = 0; f04::Int = 0; f05::Int = 0
    f06::Int = 0; f07::Int = 0; f08::Int = 0; f09::Int = 0; f10::Int = 0
end
@testset "an escaped key binds, and is decoded once rather than once per field" begin
    @test E.json_bind(Defaults, """{"\\u0061":7}""") == Defaults(7, "x")
    @test E.json_bind(Wide, """{"f\\u0030\\u0033":3}""").f03 == 3
    # One long escaped key nothing matches. Decoded per field compared, this allocated ten decodes;
    # the two-pass bind decoded it once, as a `Dict` key.
    key = "\\u0062" ^ 20_000
    body = Vector{UInt8}("{\"$key\":1}")
    # Each the minimum of 5 runs (`allocs`, #511).
    @testset let walk = allocs(() -> E.json_bind(Wide, body)), twopass = allocs(() -> two_pass(Wide, body))
        @test walk.bytes < 2 * twopass.bytes
    end
end

@testset "an array body is refused, as it was" begin
    @test_throws ArgumentError E.json_bind(Defaults, "[1,2]")
    @test_throws ArgumentError E.json_bind(Order, """{"id":1,"page":[1,2]}""")
end

# The structural claim, measured: the body is no longer copied into a second representation. The
# two-pass bind allocated a `JSONText` copy of every field's text, about the size of the body;
# the walk allocates what the plain struct's parse does.
#
# The probe's sensitivity is checked against copies measured directly, not inferred from
# `two_pass`'s total (#505). That total also counts the reference's own parse of the rows, which
# compiles into one of two states depending on what the process ran first: one boxed intermediate
# per row (48 bytes) comes and goes, so `old - plain` read +12,752 in one run and -6,448 in another
# for the same code. Neither number says anything about a copy.
@testset "a @kwdef body allocates what the plain struct's parse does" begin
    body = Vector{UInt8}(JSON.json(Dict("rows" => [Dict("id" => i, "label" => "row-$i")
                                                   for i in 1:400])))   # 801 keys: under the field cap
    # Each the minimum of 5 runs (`allocs`, #511).
    @testset let kw    = allocs(() -> E.json_bind(Rows, body)),
                 plain = allocs(() -> E.json_bind(PlainRows, body)),
                 # What the old bind paid on top of the parse: its first pass, a `JSONText` map
                 # whose value is a copy of the body's text.
                 textmap = allocs(() -> BP._parse_json_bounded(body, Dict{String, JSON.JSONText};
                                                               style = BP.NITRO_READ_STYLE)),
                 # A bind that copies the body once must fail the bound below, or the bound
                 # cannot see a copy.
                 copying = allocs(() -> E.json_bind(Rows, copy(body)))
        @test textmap.bytes > length(body) ÷ 2
        @test copying.bytes - plain.bytes >= length(body) ÷ 8
        @test kw.bytes - plain.bytes < length(body) ÷ 8
    end
end

end


# -- #493 -----------------------------------------------------------------------------------
#
# `struct_builder`, `multipart_struct_builder` and `json_bind` asked `hasmethod` whether a type has
# a keyword constructor on every request, ~1 µs each. The answer is now memoized per type -- keyed
# on the world counter, so a method defined later (Revise, `@eval`) is still seen.
@testitem "keyword-constructor checks are memoized per type and follow the world (#493)" tags=[:core] setup=[NitroCommon] begin

using Test
using Nitro

const R = Nitro.Core.Reflection
const E = Nitro.Core.Extractors

struct LaterKw; a::Int; end

@testset "a keyword constructor defined after the first answer is seen" begin
    @test !R.kw_constructible(LaterKw)
    @test !E.binds_by_keyword(LaterKw)
    Core.eval(@__MODULE__, :(LaterKw(; a::Int = 0) = LaterKw(a)))
    @test R.kw_constructible(LaterKw)
    @test E.binds_by_keyword(LaterKw)
end

@testset "a repeated answer is the memoized one" begin
    # `hasmethod` with keyword names allocates; a hit does not. Min of 5 runs (`allocs`, #511).
    @testset let hit = allocs(() -> R.kw_constructible(LaterKw))
        @test hit.bytes == 0
    end
end

# Many tasks missing on fresh types at once, each publishing its own copy. Whether a publication is
# actually lost depends on the scheduler, and this does not try to force one; it pins that every
# answer is right however the publications interleave.
@testset "concurrent first answers agree with hasmethod" begin
    types = [Core.eval(@__MODULE__, isodd(i) ?
                 :(Base.@kwdef struct $(Symbol("Memo", i)); x::Int = $i; end; $(Symbol("Memo", i))) :
                 :(struct $(Symbol("Memo", i)); x::Int; end; $(Symbol("Memo", i))))
             for i in 1:32]
    expected = [hasmethod(T, Tuple{}, fieldnames(T)) for T in types]
    @test count(expected) == 16
    for _ in 1:4
        answers = fetch.([Threads.@spawn(R.kw_constructible(T)) for T in types for _ in 1:4])
        @test answers == repeat(expected; inner = 4)
    end
end

end


# -- #508 -----------------------------------------------------------------------------------
#
# Whether a type binds by keyword is a run-time answer, so `json_bind` used to have the compiler
# build BOTH parses for every `T`: a `@kwdef` type's first request also compiled JSON.jl's whole
# plain-struct parse for it, which it never runs, and compiled each parse twice -- once for the
# abstract text a `LazyRequest` yields, once for the body's concrete type. It made that request
# ~37% slower (`test/precompile_warmth_tests.jl`'s `json_ext` ratio 5.0 -> 6.8), red on slow CI.
#
# That warmth test is a timing ratio, and only crossed its line now and then. This pins the cause
# instead: which `StructUtils.make` specializations a first request leaves behind. `make` is the
# public entry of JSON.jl's typed parse and the hook `KwdefBind` overloads, so it names both parses.
@testitem "a @kwdef Json{T} request compiles only the parse it takes (#508)" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using JSON
using Nitro
using Nitro: path

const E = Nitro.Core.Extractors

# Fresh types nothing else in the process binds, so every specialization found is this item's own.
# `Kw508`'s last two fields are the field-level case: a field's type takes one of the same two
# parses, and is just as unknown to the compiler. `Vector{String}` is the exception, and on
# purpose: no path anywhere should compile a keyword walk for it, so its assertion holds for the
# whole process. The `--shuffle` sweep (#755) found one that did, the `Claims{T}` refusal path,
# whenever its item happened to run before this one.
struct Inner508; x::Int; end
Base.@kwdef struct Kw508
    id::Int = 0
    name::String = ""
    inner::Inner508 = Inner508(0)
    tags::Vector{String} = String[]
end
struct Plain508; id::Int; name::String; end

ctx = Nitro.Core.App()
Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
    path("/kw", (req, k::Json{Kw508}) -> Res.json(k.payload); method = "POST"),
    path("/plain", (req, p::Json{Plain508}) -> Res.json(p.payload); method = "POST"),
])
post(t) = Nitro.Core.internalrequest(ctx, Request("POST", t, ["Content-Type" => "application/json"],
    """{"id":1,"name":"a","inner":{"x":2},"tags":["t"]}"""))
@test post("/kw").status == 200
@test post("/plain").status == 200

# The `make(style, T, source)` specializations whose target is exactly `target`.
function makes(target)
    found = Any[]
    for m in methods(JSON.StructUtils.make), mi in Base.specializations(m)
        mi === nothing && continue
        sig = Base.unwrap_unionall(mi.specTypes)
        length(sig.parameters) == 4 && sig.parameters[3] === Type{target} &&
            push!(found, sig.parameters[4])
    end
    return found
end

@testset "a @kwdef type compiles the keyword walk and not the plain-struct parse" begin
    @test !isempty(makes(E.KwdefBind{Kw508}))
    @test isempty(makes(Kw508))
end

@testset "a plain field type compiles its own parse and not the keyword walk" begin
    @test !isempty(makes(Inner508))
    @test isempty(makes(E.KwdefBind{Inner508}))
    @test isempty(makes(E.KwdefBind{Vector{String}}))
end

@testset "each parse is compiled for the body's concrete text only" begin
    @test all(isconcretetype, makes(E.KwdefBind{Kw508}))
    @test all(isconcretetype, makes(Plain508))
end

# The control: the scan does see a plain-struct parse when one is compiled. Without it the
# `isempty` above would pass just as well if `makes` could never find anything.
@testset "a plain struct compiles the plain-struct parse" begin
    @test !isempty(makes(Plain508))
end

end


# -- #755 -----------------------------------------------------------------------------------
#
# The `Claims{T}` twin of #508. Naming the claim a refusal is about binds each field on its own
# (`claims_field_bind`), and it chose the parse as a TYPE, `binds_by_keyword(FT) ? KwdefBind{FT} :
# FT`, so `make` was compiled for both: every plain claim field also compiled a keyword walk it
# never takes. Found by `--shuffle`: the #508 item's `Vector{String}` assertion went red whenever
# the `Claims{T}` item ran first.
@testitem "a Claims{T} refusal compiles only the parse each field takes (#755)" tags=[:core, :auth] setup=[NitroCommon] begin

using Test
using JSON
using Nitro

const E = Nitro.Core.Extractors

# Fresh types, so whatever specialization is found is this item's own, in any order.
struct Scope755; name::String; end
@kwdef struct Limits755; rps::Int = 10; end
@kwdef struct Claims755
    sub::String
    scope::Scope755 = Scope755("read")
    limits::Limits755 = Limits755()
    org::Int = 0
end

function makes(target)
    found = Any[]
    for m in methods(JSON.StructUtils.make), mi in Base.specializations(m)
        mi === nothing && continue
        sig = Base.unwrap_unionall(mi.specTypes)
        length(sig.parameters) == 4 && sig.parameters[3] === Type{target} &&
            push!(found, sig.parameters[4])
    end
    return found
end

# Every field has a claim that binds, until `org`, which does not: the walk binds each field in
# turn, and the refusal names the first one that fails.
claims = Dict{String, Any}("sub" => "u", "scope" => Dict{String, Any}("name" => "write"),
                           "limits" => Dict{String, Any}("rps" => 5), "org" => "acme")
@test E.claims_mismatch(Claims755, claims) == "claim 'org' is not of type Int64"

@testset "a plain field compiles its own parse and not the keyword walk" begin
    @test !isempty(makes(Scope755))
    @test isempty(makes(E.KwdefBind{Scope755}))
end

@testset "a @kwdef field compiles the keyword walk" begin
    @test !isempty(makes(E.KwdefBind{Limits755}))
end

end

# -- #577 -----------------------------------------------------------------------------------
#
# A typed parse skips a member `T` does not declare without materializing it. Up to JSON.jl 1.11
# the skip did not check string escapes, so an invalid escape in an undeclared member bound, and
# this item pinned that as documented behavior. JSON.jl 1.12.0 (JuliaIO/JSON.jl#516) checks every
# escape in a skip, and Nitro's floor is now 1.12.1 (#721): `Json{T}`, `getjson` and
# `JsonFragment{T}` agree on every body in the table below. The undeclared-member row is now the
# guard against a regression to the old, non-validating skip.
@testitem "Json{T} refuses an invalid escape in an undeclared member (#577, #721)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Json, JsonFragment

struct Item577; name::String; qty::Int; end
@kwdef struct KwItem577; name::String; qty::Int = 1; end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/plain", (req, i::Json{Item577}) -> "$(i.payload.name)/$(i.payload.qty)"; method = "POST"),
    path("/kwdef", (req, i::Json{KwItem577}) -> "$(i.payload.name)/$(i.payload.qty)"; method = "POST"),
    path("/fragment", (req, item::JsonFragment{Item577}) -> "ok"; method = "POST"),
    path("/getjson", req -> getjson(req) === nothing ? "refused" : "parsed"; method = "POST"),
)
send(target, body) = internalrequest(app,
    Request("POST", target, ["Content-Type" => "application/json"], body))
undeclared(value) = """{"name":"item","qty":3,"note":$value}"""

# The last one is a bad escape in a member NAME nested inside the skipped value.
bad_escapes = (raw"\"bad \q escape\"", raw"\"\uZZZZ\"", raw"{\"a\":[\"\q\"]}", raw"{\"k\q\":1}")
# Depth is checked across the whole body before the parse (#314), not by the skip.
still_checked = ("\"a\x01b\"", "01", "1e", "-", "nul", "[1,2,]", "["^513 * "]"^513)

@testset "an invalid escape in a declared member, or in a top-level member name, is a 400" begin
    for target in ("/plain", "/kwdef")
        @test send(target, raw"""{"name":"bad \q","qty":3}""").status == 400
        @test send(target, raw"""{"name":"\uZZZZ","qty":3}""").status == 400
        # A top-level member name is decoded to match it against the fields, declared or not.
        @test send(target, raw"""{"name":"item","qty":3,"no\qte":1}""").status == 400
    end
end

@testset "an invalid escape in an undeclared member is a 400 (JSON.jl ≥ 1.12)" begin
    for target in ("/plain", "/kwdef"), value in bad_escapes
        @test send(target, undeclared(value)).status == 400
    end
    # The control: the same body with a valid undeclared member binds.
    for target in ("/plain", "/kwdef")
        r = send(target, undeclared("\"fine\""))
        @test r.status == 200
        @test Nitro.text(r) == "item/3"
    end
end

# Not new in 1.12 (which changed `isvalidjson`'s trailing-input check, not `JSON.parse`'s): the
# root parse has always refused trailing input, and `json_bind` is pinned on it further up. Here
# so the table covers all four readers.
@testset "trailing input after the root is a 400 through every reader" begin
    trailing = """{"name":"item","qty":3} x"""
    @test send("/plain", trailing).status == 400
    @test send("/kwdef", trailing).status == 400
    @test Nitro.text(send("/getjson", trailing)) == "refused"
    @test send("/fragment", """{"item":{"name":"item","qty":3}} x""").status == 400
end

@testset "the rest of the grammar is checked in an undeclared member too" begin
    for target in ("/plain", "/kwdef"), value in still_checked
        @test send(target, undeclared(value)).status == 400
    end
end

@testset "getjson and JsonFragment{T} parse the whole body, so they refuse it" begin
    for value in (bad_escapes..., still_checked...)
        @test Nitro.text(send("/getjson", undeclared(value))) == "refused"
        @test send("/fragment", """{"item":{"name":"item","qty":3},"note":$value}""").status == 400
    end
    # The control: the same bodies with a valid member are accepted by both.
    @test Nitro.text(send("/getjson", undeclared("\"fine\""))) == "parsed"
    @test send("/fragment", """{"item":{"name":"item","qty":3},"note":"fine"}""").status == 200
end

end


# -- #254 -----------------------------------------------------------------------------------
#
# The `Session` extractor looks a session id up in an application-supplied store through a
# `Base.get` the store owns. "It threw" therefore means "no session for this id", and the
# extractor falls back to an empty `Session` -- right for a store that is down or picky, wrong
# for the three conditions the runtime raises about itself.
#
# Synthetic throws are honest here, unlike in the body parsers: the guarded expression IS the
# user callback, so `throw(StackOverflowError())` from the store originates inside the `try`
# exactly where a real one would.
@testitem "Session extractor -- unrecoverable errors are not swallowed (#254)" tags=[:core] setup=[NitroCommon] begin
using HTTP
using Nitro
using Nitro: LazyRequest, Param, Session, extract

# A real `AbstractSessionStore` since #327: the extractor reads no other kind of context, so a
# store that is not one would never be called and these assertions would pass vacuously.
struct ThrowingStore <: Nitro.Types.AbstractSessionStore{String, Dict{String,Any}}
    ex::Exception
end
Base.get(s::ThrowingStore, ::String, ::Any) = throw(s.ex)

struct FakeContext
    payload::Any
end

function session_param()
    return Param{Session{Dict{String,Any}}}(:s, Session{Dict{String,Any}}, Session("session", Dict{String,Any}), true)
end

function request_with_session_cookie()
    req = Request("GET", "/")
    Nitro.setheader!(req, "Cookie" => "session=abc123")
    return LazyRequest(request=req)
end

@testset "propagates $(typeof(ex))" for ex in (InterruptException(), StackOverflowError(), OutOfMemoryError())
    ctx = FakeContext(ThrowingStore(ex))
    @test_throws typeof(ex) extract(session_param(), request_with_session_cookie(), nothing, ctx)
end

# The contract that must not regress: an ordinary store failure is still an empty session, not
# an exception reaching the handler.
@testset "an ordinary store failure still yields an empty session" begin
    for ex in (ErrorException("db down"), KeyError(:nope), ArgumentError("bad id"))
        ctx = FakeContext(ThrowingStore(ex))
        result = extract(session_param(), request_with_session_cookie(), nothing, ctx)
        @test result.payload === nothing
        @test result.name == "session"
    end
end
end

@testitem "Extractors declared with an abstract T bind (#327)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Json, Body, Cookie, Session

# `try_validate` dispatched `instance::T` on the value's RUNTIME type, and `extract` returned
# `X(value)` -- an `X{typeof(value)}` -- so a parameter declared with an abstract `T` matched no
# method, or could not be converted to its declared type. Either way a 500 with a backtrace for
# a perfectly good request (#327, the #293 family).
struct Person
    name::String
end

store = MemoryStore{String, Person}()
Nitro.Types.set_session!(store, "sid", Person("Ann"); ttl = 60)

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/body", (req, b::Body{Any}) -> string(typeof(b.payload)); method = "POST"),
    path("/json", (req, j::Json{Any}) -> string(j.payload["a"]); method = "POST"),
    path("/cookie", (req, c::Cookie{Any}) -> string(c.value)),
    path("/session", (req, s::Session{Any}) -> s.payload.name),
)
send(r) = internalrequest(app, r; context = store)

r = send(Request("POST", "/body", ["Content-Type" => "text/plain"], "hello"))
@test r.status == 200
@test Nitro.text(r) == "String"

r = send(Request("POST", "/json", ["Content-Type" => "application/json"], """{"a":1}"""))
@test r.status == 200
@test Nitro.text(r) == "1"

r = send(Request("GET", "/cookie", ["Cookie" => "c=v"]))
@test r.status == 200
@test Nitro.text(r) == "v"

r = send(Request("GET", "/session", ["Cookie" => "session=sid"]))
@test r.status == 200
@test Nitro.text(r) == "Ann"
end

@testitem "JSON extractors require a JSON media type (#327)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using JSON
using Nitro
using Nitro: App, Json, JsonFragment, MultipartForm, FormFile

# A JSON body sent as `text/plain`, as a urlencoded form, or with no Content-Type is what a
# cross-site page can send without a CORS preflight. Binding it regardless accepted a forged
# request as readily as the app's own client; it is a 415 now, as in Express's `json()` and
# Spring's `@RequestBody`.
struct Transfer
    to::String
    amount::Int
end
struct Upload
    note::String
end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/json", (req, t::Json{Transfer}) -> "ok"; method = "POST"),
    path("/fragment", (req, transfer::JsonFragment{Transfer}) -> "ok"; method = "POST"),
    path("/upload", (req, u::MultipartForm{Upload}) -> "ok"; method = "POST"),
)
body = """{"to":"mallory","amount":1000}"""
send(t, headers, b = body) = internalrequest(app, Request("POST", t, headers, b))

@testset "the wrong or no Content-Type is a 415 with a fixed body" begin
    for headers in ([], ["Content-Type" => "text/plain"],
                    ["Content-Type" => "text/plain;charset=UTF-8"],
                    ["Content-Type" => "application/x-www-form-urlencoded"],
                    ["Content-Type" => "multipart/form-data; boundary=x"])
        r = send("/json", headers)
        @test r.status == 415
        @test JSON.parse(Nitro.text(r)) == Dict("message" => "415: Unsupported Media Type")
        r = send("/fragment", headers, """{"transfer":$body}""")
        @test r.status == 415
    end
end

@testset "JSON media types bind, whatever the case or parameters" begin
    for ct in ("application/json", "APPLICATION/JSON", "application/json; charset=utf-8",
               "application/vnd.bank.transfer+json")
        @test send("/json", ["Content-Type" => ct]).status == 200
        @test send("/fragment", ["Content-Type" => ct], """{"transfer":$body}""").status == 200
    end
end

@testset "MultipartForm needs multipart/form-data" begin
    @test send("/upload", ["Content-Type" => "application/json"], "{}").status == 415
    @test send("/upload", [], "note=x").status == 415
end

@testset "a Content-Type that is not valid UTF-8 is a 415 or ignored, never a 500" begin
    # RFC 9110 allows obs-text bytes in a field value. `lowercase` throws on such a string, and
    # the media-type check ran outside every guard: a logged 500 from Json{T}, JsonFragment{T},
    # MultipartForm{T}, getjson, getform and payload alike (#327 review).
    bad = String(UInt8[0x61, 0x70, 0x70, 0x6c, 0x69, 0x63, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x2f, 0xff, 0x6a, 0x73, 0x6f, 0x6e])   # "application/\xffjson"
    @test !isvalid(bad)
    probe = App(mod = @__MODULE__)
    urlpatterns(probe, "",
        path("/json", (req, t::Json{Transfer}) -> "ok"; method = "POST"),
        path("/fragment", (req, transfer::JsonFragment{Transfer}) -> "ok"; method = "POST"),
        path("/upload", (req, u::MultipartForm{Upload}) -> "ok"; method = "POST"),
        path("/payload", req -> string(length(payload(req)), ":", isnothing(getjson(req))); method = "POST"),
    )
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    results = Base.CoreLogging.with_logger(logger) do
        [internalrequest(probe, Request("POST", t, ["Content-Type" => bad], body))
         for t in ("/json", "/fragment", "/upload", "/payload")]
    end
    @test [r.status for r in results[1:3]] == [415, 415, 415]
    @test results[4].status == 200
    @test Nitro.text(results[4]) == "0:true"
    @test !any(l -> l.level >= Base.CoreLogging.Error, logger.logs)
end

@testset "a 415 is client input: no error log, no backtrace" begin
    # `Base.CoreLogging`, not `Logging`: Logging is not a test dependency.
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(logger) do
        send("/json", ["Content-Type" => "text/plain"])
    end
    @test !any(r -> r.level >= Base.CoreLogging.Error, logger.logs)
    # And the debug record never repeats the client's Content-Type.
    @test !any(r -> occursin("text/plain", string(r.message, r.kwargs)), logger.logs)
end
end

@testitem "form and multipart bodies are read only under their own media type (#345)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using JSON
using Nitro
using Nitro: App, Form, MultipartForm, FormFile
using Nitro.Core.Util.BodyParsers: is_form_media_type, _multipart_boundary

req(ct, body) = Request("POST", "/f", isnothing(ct) ? [] : ["Content-Type" => ct], body)

@testset "is_form_media_type: urlencoded or absent" begin
    for ct in ("", "application/x-www-form-urlencoded", "APPLICATION/X-WWW-FORM-URLENCODED",
               "application/x-www-form-urlencoded; charset=UTF-8", "  ")
        @test is_form_media_type(ct)
    end
    for ct in ("text/plain", "application/xml", "text/html", "application/json",
               "multipart/form-data; boundary=x", "application/x-www-form-urlencodedx")
        @test !is_form_media_type(ct)
    end
end

@testset "formdata / getform / payload skip a body that declares another type" begin
    body = "<a href=\"/x?a=1&amp;b=2\">link</a>"
    for ct in ("text/plain", "application/xml", "text/html", "text/plain; charset=utf-8")
        @test isempty(formdata(req(ct, body)))
        @test isempty(getform(req(ct, body)))
        @test isempty(payload(req(ct, "a=1&b=2")))
    end
    # Urlencoded, in any case or with parameters, and an untyped body still parse.
    for ct in (nothing, "application/x-www-form-urlencoded", "Application/X-WWW-Form-Urlencoded",
               "application/x-www-form-urlencoded;charset=UTF-8")
        @test formdata(req(ct, "a=1&b=2")) == Dict("a" => "1", "b" => "2")
        @test payload(req(ct, "a=1&b=2")) == Dict{String, Any}("a" => "1", "b" => "2")
    end
end

@testset "a text/plain body full of `&` no longer trips the field cap in payload" begin
    # One `&` per HTML entity: past `max_fields` this used to make `payload` answer 400.
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/p", r -> string(length(payload(r))); method = "POST"))
    body = "x=" * repeat("a&amp;", 2_000)
    r = internalrequest(app, Request("POST", "/p", ["Content-Type" => "text/plain"], body))
    @test r.status == 200
    @test Nitro.text(r) == "0"
end

Base.@kwdef struct Prefs345
    theme::String = "light"
    size::Int = 10
end
struct Login345
    user::String
end

@testset "Form{T} is a 415 under a declared non-form type" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/login", (req, f::Form{Login345}) -> f.payload.user; method = "POST"),
        # Every field defaulted: an empty form used to bind silently as a 200.
        path("/prefs", (req, f::Form{Prefs345}) -> f.payload.theme; method = "POST"),
    )
    send(route, ct, body) = internalrequest(app, Request("POST", route,
        isnothing(ct) ? [] : ["Content-Type" => ct], body))
    for ct in ("text/plain", "application/json", "application/xml", "multipart/form-data; boundary=x")
        r = send("/login", ct, "user=ann")
        @test r.status == 415
        @test JSON.parse(Nitro.text(r)) == Dict("message" => "415: Unsupported Media Type")
        @test send("/prefs", ct, "theme=dark").status == 415
    end
    @test Nitro.text(send("/login", "application/x-www-form-urlencoded", "user=ann")) == "ann"
    @test Nitro.text(send("/login", nothing, "user=ann")) == "ann"
    @test Nitro.text(send("/prefs", "application/x-www-form-urlencoded; charset=UTF-8", "theme=dark")) == "dark"
end

@testset "_multipart_boundary reads any spelling of the parameter" begin
    @test _multipart_boundary("multipart/form-data; boundary=x") == "x"
    @test _multipart_boundary("multipart/form-data;boundary=x") == "x"
    @test _multipart_boundary("Multipart/Form-Data; charset=utf-8; boundary=x") == "x"
    @test _multipart_boundary("multipart/form-data; BOUNDARY=x") == "x"
    # No boundary may contain `;`, so a quote it cuts short is unterminated, not a boundary.
    @test _multipart_boundary("multipart/form-data; boundary=\"a b;c\"") === nothing
    @test _multipart_boundary("multipart/form-data; boundary=\"x") === nothing
    @test _multipart_boundary("multipart/form-data; boundary=\"x-1\"") == "x-1"
    @test _multipart_boundary("multipart/form-data; boundary=x; charset=utf-8") == "x"
    @test _multipart_boundary("multipart/form-data") === nothing
    @test _multipart_boundary("multipart/form-data; boundary=") === nothing
    @test _multipart_boundary("multipart/form-data; boundary=" * "b"^71) === nothing
    @test _multipart_boundary("multipart/form-data; boundary=" * "b"^70) == "b"^70
    @test _multipart_boundary("multipart/mixed; boundary=x") === nothing
    @test _multipart_boundary("text/plain; boundary=x") === nothing
end

struct Upload345
    note::String
    file::FormFile
end

@testset "MultipartForm and getpost bind whatever the header's spelling" begin
    mp(b) = "--$b\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhello\r\n" *
            "--$b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n" *
            "Content-Type: text/plain\r\n\r\nfile contents\r\n--$b--\r\n"
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/up", (req, u::MultipartForm{Upload345}) -> string(u.payload.note, ":", String(u.payload.file.data));
             method = "POST"),
        path("/post", req -> string(getpost(req)["note"], ":", length(getfiles(req))); method = "POST"),
    )
    for ct in ("multipart/form-data; boundary=XyZ", "multipart/form-data;boundary=XyZ",
               "Multipart/Form-Data; charset=utf-8; boundary=XyZ",
               "multipart/form-data; boundary=\"XyZ\"", "multipart/form-data; BOUNDARY=XyZ",
               "multipart/form-data; boundary=XyZ; charset=utf-8")
        r = internalrequest(app, Request("POST", "/up", ["Content-Type" => ct], mp("XyZ")))
        @test r.status == 200
        @test Nitro.text(r) == "hello:file contents"
        r = internalrequest(app, Request("POST", "/post", ["Content-Type" => ct], mp("XyZ")))
        @test Nitro.text(r) == "hello:1"
    end
    # No usable boundary, or a malformed body, is a client error -- never a 500.
    for (ct, body) in (("multipart/form-data", mp("XyZ")),
                       ("multipart/form-data; boundary=" * "b"^71, mp("b"^71)),
                       ("multipart/form-data; boundary=XyZ", "not multipart at all"),
                       ("multipart/form-data; boundary=XyZ", ""))
        @test internalrequest(app, Request("POST", "/up", ["Content-Type" => ct], body)).status == 400
    end
    # No usable boundary, or no body, reads as no form at all...
    for (ct, body) in (("multipart/form-data", mp("XyZ")),
                       ("multipart/form-data; boundary=" * "b"^71, mp("b"^71)),
                       ("multipart/form-data; boundary=XyZ", ""))
        @test isempty(multipart(Request("POST", "/m", ["Content-Type" => ct], body)))
    end
    # ...but a body that is not multipart is a ValidationError (#965), no longer an empty form.
    @test_throws ValidationError multipart(Request("POST", "/m",
        ["Content-Type" => "multipart/form-data; boundary=XyZ"], "not multipart at all"))
end
end

@testitem "Extractor parameters bind on named and anonymous handlers (#423, #984)" tags=[:core] setup=[NitroCommon] begin
using Base: @kwdef
using Test
using HTTP
using Nitro
using Nitro: App, Json, Query

# #423: a default-argument extractor bound on an anonymous handler but not on a named one: Julia
# 1.12 names a closure written in `f`'s default arguments `#f##0#f##1`, and reflection took that
# for `f` itself and dropped the default, so `p` bound as a required scalar query parameter and
# every request was a 400. Since #984 an extractor is declared by its TYPE, and a default that
# builds one is refused at registration rather than read, so no shape of it is dropped silently.
@kwdef struct SP
    q::String = ""
    limit::Int = 10
end
@kwdef struct CheckedSP
    q::String = ""
    limit::Int = 10
end
Nitro.validate(x::CheckedSP) = x.limit > 0

annotated(req, p::Query{SP}) = Res.json(Dict("q" => p.payload.q))
checked(req, p::Query{CheckedSP}) = Res.json(Dict("q" => p.payload.q))
body(req, b::Json{CheckedSP}) = Res.json(Dict("q" => b.payload.q))
named_default(req, p::Query{SP} = Query{SP}()) = Res.json(Dict("q" => p.payload.q))

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/anonymous", (req, p::Query{CheckedSP}) -> Res.json(Dict("q" => p.payload.q))),
    path("/annotated", annotated),
    path("/checked", checked),
    path("/named-default", named_default),
    path("/body", body; method = "POST"),
)

for route in ("/anonymous", "/annotated", "/checked", "/named-default")
    r = internalrequest(app, Request("GET", "$route?q=x&limit=5"))
    @test r.status == 200
    @test Nitro.json(r)["q"] == "x"
end

# The type's validator runs -- the extractor binds AND validates.
@test internalrequest(app, Request("GET", "/checked?q=x&limit=0")).status == 400
@test internalrequest(app, Request("GET", "/anonymous?q=x&limit=0")).status == 400

json_ct = ["Content-Type" => "application/json"]
r = internalrequest(app, Request("POST", "/body", json_ct, """{"q":"y","limit":5}"""))
@test r.status == 200
@test Nitro.json(r)["q"] == "y"
@test internalrequest(app, Request("POST", "/body", json_ct, """{"q":"y","limit":0}""")).status == 400

# Every default that builds or configures an extractor, on a named handler or an anonymous one, is
# refused at registration with the parameter named: none of them can bind as a query parameter.
# `Query{SP}(f)` has had no method since #992; the default is never run, so it is refused the same
# way rather than failing as a `MethodError`.
predicate(req, p = Query{SP}(x -> x.limit > 0)) = p
bare(req, p = Query{SP}()) = p
unevaluable(req, p = Query{SP}("x", "y")) = p
captures(req, n::Int, p = Query{SP}(x -> x.limit < n)) = p
typed(req, p::Query{SP} = Query{SP}("x", "y")) = p
for handler in (predicate, bare, unevaluable, captures, typed,
                (req, p = Query{SP}(x -> x.limit > 0)) -> p)
    err = try
        urlpatterns(App(mod = @__MODULE__), "", path("/x", handler))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("parameter 'p'", err.msg)
    @test occursin("#984", err.msg)
end

# A non-extractor default that is computed is refused too: Nitro no longer runs it.
plain(req, n::Int = error("not at registration")) = Res.json(Dict("n" => n))
@test_throws ArgumentError urlpatterns(App(mod = @__MODULE__), "", path("/plain", plain))
end

@testitem "Claims{T} binds the verified token claims (#527)" tags=[:core, :auth, :security] setup=[NitroCommon] begin
using Base: @kwdef
using Test
using HTTP
using Nitro
using Nitro: App, Claims, Param, LazyRequest, extract

struct ApiClaims
    sub::String
    role::String
    org_id::Int
end
@kwdef struct OptionalClaims
    sub::String
    role::String = "viewer"
    org_id::Nullable{Int} = nothing
    scopes::Vector{String} = String[]
end
# The same claims with a stricter check, as a wrapper type (#984): an org is required.
@kwdef struct GatedClaims
    sub::String
    role::String = "viewer"
    org_id::Nullable{Int} = nothing
end
Nitro.validate(c::GatedClaims) = c.role != "banned" && c.org_id !== nothing

secret = jwtkey("claims-secret")
validator = Nitro.Auth.jwt_validator(secret)
token(claims) = Nitro.Auth.encode_jwt(claims, secret; expires_in = 60)
bearer(target, t) = Request("GET", target, ["Authorization" => "Bearer $t"])

full(req, c::Claims{ApiClaims}) = Res.json(Dict("sub" => c.payload.sub, "role" => c.payload.role, "org" => c.payload.org_id))
optional(req, c::Claims{OptionalClaims}) =
    Res.json(Dict("role" => c.payload.role, "org" => c.payload.org_id, "scopes" => c.payload.scopes))

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/full", full; middleware = [BearerAuth(validator)]),
    path("/optional", optional; middleware = [BearerAuth(validator)]),
    path("/open", full),
)
call(target, t = nothing) = internalrequest(app, t === nothing ? Request("GET", target) : bearer(target, t))

@testset "a plain T binds every field; an unknown claim is ignored" begin
    r = call("/full", token(Dict("sub" => "u1", "role" => "admin", "org_id" => 7, "plan" => "pro")))
    @test r.status == 200
    @test Nitro.json(r) == Dict("sub" => "u1", "role" => "admin", "org" => 7)
end

@testset "a @kwdef T takes its defaults for absent claims" begin
    r = call("/optional", token(Dict("sub" => "u1")))
    @test r.status == 200
    @test Nitro.json(r) == Dict("role" => "viewer", "org" => nothing, "scopes" => Any[])
    r = call("/optional", token(Dict("sub" => "u1", "role" => "admin", "org_id" => 3, "scopes" => ["a", "b"])))
    @test Nitro.json(r) == Dict("role" => "admin", "org" => 3, "scopes" => ["a", "b"])
end

@testset "no token principal is a 401" begin
    @test call("/open").status == 401
    # Authenticated, but not by a token: a custom validator's own identity is no principal.
    app2 = App(mod = @__MODULE__)
    urlpatterns(app2, "", path("/x", full; middleware = [BearerAuth(t -> t == "k" ? "api-client" : nothing)]))
    @test internalrequest(app2, bearer("/x", "k")).status == 401
end

@testset "claims that do not bind are a 403 naming the claim, never its value" begin
    sentinel = "S3NT1NEL-value"
    for (claims, field) in ((Dict("sub" => "u1", "role" => "admin"), "org_id"),
                            (Dict("sub" => "u1", "role" => "admin", "org_id" => sentinel), "org_id"),
                            (Dict("sub" => "u1", "role" => 42, "org_id" => 1), "role"))
        logs, r = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
            call("/full", token(claims))
        end
        body = Nitro.text(r)
        @test r.status == 403
        @test occursin("claim '$field'", body)
        @test !occursin(sentinel, body)
        @test !any(l -> occursin(sentinel, sprint(show, l.kwargs)) || occursin(sentinel, string(l.message)), logs)
        @test any(l -> occursin("claim '$field'", sprint(show, l.kwargs)), logs)
    end
    # A @kwdef T: a required field with no default, and a mistyped optional one.
    @test occursin("claim 'sub' is missing", Nitro.text(call("/optional", token(Dict("role" => "x")))))
    r = call("/optional", token(Dict("sub" => "u1", "org_id" => sentinel)))
    @test r.status == 403
    @test occursin("claim 'org_id' is not of type Int64", Nitro.text(r))
    # A single value is not a collection: StructUtils alone bound it as an EMPTY vector, so a
    # deny-list check on the field admitted everything. `Json{T}` refuses the same shape.
    for scalar in ("admin", 5, true)
        r = call("/optional", token(Dict("sub" => "u1", "scopes" => scalar)))
        @test r.status == 403
        @test occursin("claim 'scopes' is not of type Vector{String}", Nitro.text(r))
    end
    @test_throws ArgumentError Nitro.Core.Extractors.json_bind(OptionalClaims, """{"sub":"u1","scopes":"admin"}""")
    # The diagnosis is only a message: a `T` whose fields are not claim names gets the generic one.
    @test Nitro.Core.Extractors.claims_mismatch(Tuple{String, Int}, Dict{String,Any}("1" => 2)) ==
        "the claims do not bind to Tuple{String, Int64}"
end

@testset "the app's factories decide the response" begin
    seen = Symbol[]
    deny(status) = (req, reason) -> (push!(seen, reason); Res.json(Dict("error" => "no"); status))
    custom(req, c::Claims{ApiClaims}) = c.payload.role
    app3 = App(mod = @__MODULE__; claims_unauthorized = deny(401), claims_denied = deny(401))
    urlpatterns(app3, "",
        path("/open", custom),
        path("/auth", custom; middleware = [BearerAuth(validator)]),
        path("/broken", custom; claims_denied = (req, reason) -> nothing,
             middleware = [BearerAuth(validator)]),
    )
    r = internalrequest(app3, Request("GET", "/open"))
    @test r.status == 401 && Nitro.json(r) == Dict("error" => "no")
    r = internalrequest(app3, bearer("/auth", token(Dict("sub" => "u1"))))
    @test r.status == 401 && Nitro.json(r) == Dict("error" => "no")
    @test seen == [:missing_credentials, :forbidden]
    # A factory that answers no response fails closed: a 500, never an admission.
    @test internalrequest(app3, bearer("/broken", token(Dict("sub" => "u1")))).status == 500
end

@testset "a validator that rejects the claims is a 403, not a 400" begin
    Nitro.validate(c::OptionalClaims) = c.role != "banned"
    gated(req, c::Claims{GatedClaims}) = "ok"
    app4 = App(mod = @__MODULE__)
    urlpatterns(app4, "", path("/gated", gated; middleware = [BearerAuth(validator)]))
    @test internalrequest(app4, bearer("/gated", token(Dict("sub" => "u1", "org_id" => 1)))).status == 200
    @test internalrequest(app4, bearer("/gated", token(Dict("sub" => "u1")))).status == 403
    @test internalrequest(app4, bearer("/gated", token(Dict("sub" => "u1", "org_id" => 1, "role" => "banned")))).status == 403
end

@testset "an app-built Principal at :user is not bound (#517)" begin
    # The user_validator "enriches" the token into a Principal of its own, with claims the token
    # never carried. getprincipal reads the verified one at :auth_claims first, and so does Claims.
    enrich = p -> Principal(Dict{String,Any}("sub" => "u1", "role" => "admin", "org_id" => 99); id = p.id)
    app5 = App(mod = @__MODULE__)
    urlpatterns(app5, "", path("/full", full;
        middleware = [BearerAuth(Nitro.Auth.jwt_validator(secret; user_validator = enrich))]))
    r = internalrequest(app5, bearer("/full", token(Dict("sub" => "u1", "role" => "viewer", "org_id" => 7))))
    @test r.status == 200
    @test Nitro.json(r) == Dict("sub" => "u1", "role" => "viewer", "org" => 7)
end

@testset "a custom validator's own Principal binds, as getprincipal reports it" begin
    # No token: the validator vouches for the Principal it returns, and `getprincipal` -- so
    # `Claims` -- takes it. A non-Principal identity from the same validator is a 401 (above).
    app6 = App(mod = @__MODULE__)
    urlpatterns(app6, "", path("/full", full; middleware = [BearerAuth(t -> t == "k" ?
        Principal(Dict{String,Any}("sub" => "svc", "role" => "importer", "org_id" => 3); id = "svc") : nothing)]))
    r = internalrequest(app6, bearer("/full", "k"))
    @test r.status == 200
    @test Nitro.json(r) == Dict("sub" => "svc", "role" => "importer", "org" => 3)
end

@testset "registration refuses what cannot be bound safely" begin
    struct SymbolClaims
        sub::Symbol
    end
    err = try
        urlpatterns(App(mod = @__MODULE__), "", path("/s", (req, c::Claims{SymbolClaims}) -> "x"))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("#306", err.msg)
    # A one-argument factory is refused where it is built, as on the middlewares and guards: on
    # the `App` and on the route, where the factories live since #984/#988.
    @test_throws ArgumentError App(claims_denied = req -> Response(403))
    @test_throws ArgumentError path("/s", (req, c::Claims{ApiClaims}) -> "x";
                                    claims_unauthorized = req -> Response(401))
end

@testset "the bound argument is type-stable" begin
    req = Request("GET", "/")
    Nitro.Core._state(req).auth_claims = Principal(Dict{String,Any}("sub" => "u1", "role" => "admin", "org_id" => 7))
    lr = LazyRequest(request = req)
    bound = @inferred extract(Param(:c, Claims{ApiClaims}, nothing, false), lr)
    @test bound isa Claims{ApiClaims}
    @test @inferred((c -> c.payload.role)(bound)) == "admin"
    @test @inferred((c -> c.payload.org_id)(bound)) === 7
    kw = @inferred extract(Param(:c, Claims{OptionalClaims}, nothing, false), lr)
    # The field is declared `Nullable{Int}`, so that union is the type, not an inference failure.
    @test @inferred(Nullable{Int}, (c -> c.payload.org_id)(kw)) === 7
end
end

@testitem "Claims{T} binds a nested @kwdef field (#765)" tags=[:core, :auth, :security] setup=[NitroCommon] begin
using Base: @kwdef
using Test
using HTTP
using JSON
using Nitro

const E = Nitro.Core.Extractors

@kwdef struct Leaf765; y::Int = 1; end
@kwdef struct Inner765; x::Int = 0; leaf::Leaf765 = Leaf765(); end
@kwdef struct Outer765
    sub::String
    inner::Inner765 = Inner765()
end

secret = jwtkey("nested-claims-secret")
validator = Nitro.Auth.jwt_validator(secret)
token(claims) = Nitro.Auth.encode_jwt(claims, secret; expires_in = 60)
bearer(target, t) = Request("GET", target, ["Authorization" => "Bearer $t"])

nested(req, c::Claims{Outer765}) = Res.json(Dict("x" => c.payload.inner.x, "y" => c.payload.inner.leaf.y))
app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/nested", nested; middleware = [BearerAuth(validator)]))
call(claims) = internalrequest(app, bearer("/nested", token(claims)))

@testset "a nested @kwdef claim binds, and each level takes its own defaults" begin
    r = call(Dict("sub" => "u", "inner" => Dict("x" => 2)))
    @test r.status == 200
    @test Nitro.json(r) == Dict("x" => 2, "y" => 1)
    @test Nitro.json(call(Dict("sub" => "u"))) == Dict("x" => 0, "y" => 1)
    @test Nitro.json(call(Dict("sub" => "u", "inner" => Dict{String, Any}()))) == Dict("x" => 0, "y" => 1)
    @test Nitro.json(call(Dict("sub" => "u", "inner" => Dict("x" => 3, "leaf" => Dict("y" => 4))))) ==
        Dict("x" => 3, "y" => 4)
    bound = E.claims_bind(Outer765, Dict{String, Any}("sub" => "u", "inner" => Dict{String, Any}("x" => 5)))
    @test bound isa Outer765 && bound.inner.x == 5
end

@testset "a mistyped nested claim is still a 403 naming it" begin
    # A scalar is not an object: StructUtils alone walked it as a struct with no fields and bound
    # every default, where `Json{T}` refuses the same shape.
    for inner in (Dict("x" => "no"), Dict("leaf" => Dict("y" => "no")), "flat", 5, true, nothing)
        r = call(Dict("sub" => "u", "inner" => inner))
        @test r.status == 403
        @test occursin("claim 'inner'", Nitro.text(r))
    end
end

# A JSON body's nested bind still reports an `Int` position, the byte JSON.jl's walk resumes from,
# and a decoded claim's reports `nothing`. Read from the inferred type: JSON.jl skips a value
# itself when the callback returns no `Int`, so a bind result alone passes with the assert dropped.
@testset "each source keeps its own position type" begin
    style = typeof(JSON.StructUtils.DefaultStyle())
    @test only(Base.return_types(E.bind_nested, (Type{Inner765}, style, JSON.LazyValue{String}))) ==
        Tuple{Inner765, Int}
    @test only(Base.return_types(E.bind_nested, (Type{Inner765}, style, Dict{String, Any}))) ==
        Tuple{Inner765, Nothing}
    bound = E.json_bind(Outer765, """{"inner":{"leaf":{"y":7},"x":2},"sub":"after"}""")
    @test bound.sub == "after" && bound.inner.x == 2 && bound.inner.leaf.y == 7
end
end

@testitem "a validator that throws never logs the value it was handed (#595)" tags=[:core, :auth, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Claims, Json

# One payload type per faulting validator: the check lives on the type (#984), so each fault is a
# wrapper of its own.
struct ThrowsLogin
    password::String
end
Nitro.validate(l::ThrowsLogin) = l.password > 3
# Returns the value itself: `!value` was the `MethodError` that rendered it.
struct NonBoolLogin
    password::String
end
Nitro.validate(l::NonBoolLogin) = l.password
struct OwnLogin
    password::String
end
Nitro.validate(::OwnLogin) = throw(Nitro.ValidationError("too short"))
struct InterruptLogin
    password::String
end
Nitro.validate(::InterruptLogin) = throw(InterruptException())
struct FaultClaims
    sub::String
    role::String
end
Nitro.validate(c::FaultClaims) = c.role > 3
# The global hook, for a type of this item's own. `>` against an `Int` is a `MethodError` whose
# arguments are the submitted password.
struct GlobalLogin
    password::String
end
Nitro.validate(l::GlobalLogin) = l.password > 3
# Two `validate` methods, neither more specific for an `AmbLogin{String}`: the call is a
# `MethodError`, and so is the `which` that names the faulting method.
struct AmbLogin{A, B}
    password::A
    note::B
end
Nitro.validate(l::AmbLogin{String, B}) where {B} = true
Nitro.validate(l::AmbLogin{A, String}) where {A} = true

sentinel = "S3NT1NEL-secret"
secret = jwtkey("fault-secret")
validator = Nitro.Auth.jwt_validator(secret)
bearer(target) = Request("GET", target,
    ["Authorization" => "Bearer $(Nitro.Auth.encode_jwt(Dict("sub" => "u1", "role" => sentinel), secret; expires_in = 60))"])
post(target) = Request("POST", target, ["Content-Type" => "application/json"], """{"password":"$sentinel","note":"x"}""")

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/throws", (req, b::Json{ThrowsLogin}) -> "ok"; method = "POST"),
    path("/global", (req, b::Json{GlobalLogin}) -> "ok"; method = "POST"),
    path("/nonbool", (req, b::Json{NonBoolLogin}) -> "ok"; method = "POST"),
    path("/own", (req, b::Json{OwnLogin}) -> "ok"; method = "POST"),
    path("/ambiguous", (req, b::Json{AmbLogin{String, String}}) -> "ok"; method = "POST"),
    path("/interrupt", (req, b::Json{InterruptLogin}) -> "ok"; method = "POST"),
    path("/claims", (req, c::Claims{FaultClaims}) -> "ok"; middleware = [BearerAuth(validator)]),
)

# Everything a log sink could render: the message, every kwarg as `show` prints it, and an
# `exception=(e, bt)` kwarg the way ConsoleLogger prints it.
function rendered(l)
    out = string(l.message, sprint(show, l.kwargs))
    ex = get(l.kwargs, :exception, nothing)
    ex isa Tuple && (out *= sprint(showerror, ex[1], ex[2]))
    return out
end

@testset "$target: a 500 with the fixed body, the value in no log record" for (target, req) in (
        ("/throws", post("/throws")), ("/global", post("/global")),
        ("/nonbool", post("/nonbool")), ("/claims", bearer("/claims")), ("/ambiguous", post("/ambiguous")))
    logs, r = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, req)
    end
    @test r.status == 500
    @test Nitro.json(r) == Dict("message" => "500: Internal Server Error")
    @test !occursin(sentinel, Nitro.text(r))
    # The fault is still a server bug, logged at @error -- just without the value.
    @test any(l -> l.level >= Base.CoreLogging.Error, logs)
    @test !any(l -> occursin(sentinel, rendered(l)), logs)
end

@testset "the fault names the parameter and the validator" begin
    logs, _ = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, post("/global"))
    end
    msg = only(rendered(l) for l in logs if l.level >= Base.CoreLogging.Error)
    @test occursin("Validator Fault", msg)
    @test occursin("parameter 'b'", msg)
    @test occursin("GlobalLogin", msg)
    @test occursin(".validate threw or returned a non-Bool", msg)
end

@testset "the original is not left on the exception stack" begin
    # With no serializer the fault reaches the caller, which sees every exception still live.
    stack = try
        internalrequest(app, post("/throws"); serialize = false)
        nothing
    catch
        current_exceptions()
    end
    @test stack !== nothing
    @test all(s -> s.exception isa Nitro.Errors.ValidatorFault, stack)
    @test !any(s -> occursin(sentinel, sprint(show, s.exception)), stack)
end

@testset "an ambiguous global validate still raises the fault, under the bare name" begin
    logs, _ = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, post("/ambiguous"))
    end
    msg = only(rendered(l) for l in logs if l.level >= Base.CoreLogging.Error)
    @test occursin("Validator Fault", msg)
    @test occursin("parameter 'b'", msg)
    @test occursin(": validate threw or returned a non-Bool", msg)
end

@testset "a validator's own ValidationError is still a 400" begin
    r = internalrequest(app, post("/own"))
    @test r.status == 400
end

@testset "an interrupt from a validator is not turned into a fault" begin
    @test_throws InterruptException internalrequest(app, post("/interrupt"); serialize = false)
end
end

@testitem "a Claims{T} refusal is served whatever catch_errors and serialize say (#594)" tags=[:core, :auth, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Claims

struct GateClaims
    sub::String
    org_id::Int
end
struct GateBody
    n::Int
end

secret = jwtkey("gate-secret")
validator = Nitro.Auth.jwt_validator(secret)
bearer(target, claims) = Request("GET", target,
    ["Authorization" => "Bearer $(Nitro.Auth.encode_jwt(claims, secret; expires_in = 60))"])
deny(status) = (req, reason) -> Res.json(Dict("error" => String(reason)); status)

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/open", (req, c::Claims{GateClaims}) -> Res.send("ok")),
    path("/auth", (req, c::Claims{GateClaims}) -> Res.send("ok"); middleware = [BearerAuth(validator)]),
    path("/custom", (req, c::Claims{GateClaims}) -> Res.send("ok");
         claims_unauthorized = deny(418), claims_denied = deny(451),
         middleware = [BearerAuth(validator)]),
    path("/custom-open", (req, c::Claims{GateClaims}) -> Res.send("ok"); claims_unauthorized = deny(418)),
    path("/boom", req -> error("not a refusal")),
    # A Claims route with a second extractor: only the refusal is caught around the parse.
    path("/both", (req, c::Claims{GateClaims}, b::Json{GateBody}) -> Res.send("ok");
         method = "POST", middleware = [BearerAuth(validator)]),
)

modes = (("catch_errors=true", (;)), ("catch_errors=false", (; catch_errors = false)),
         ("serialize=false", (; serialize = false)))

@testset "$label" for (label, kw) in modes
    call(req) = internalrequest(app, req; kw...)
    # No token principal: the default factory's 401, and the app's own when it brings one.
    @test call(Request("GET", "/open")).status == 401
    r = call(Request("GET", "/custom-open"))
    @test r.status == 418
    @test Nitro.json(r) == Dict("error" => "missing_credentials")
    # Claims that do not bind: the default 403, and the app's own.
    @test call(bearer("/auth", Dict("sub" => "u1"))).status == 403
    r = call(bearer("/custom", Dict("sub" => "u1")))
    @test r.status == 451
    @test Nitro.json(r) == Dict("error" => "forbidden")
    # Admitted, the handler runs as before.
    @test call(bearer("/auth", Dict("sub" => "u1", "org_id" => 7))).status == 200
end

@testset "a refusal writes no error log" begin
    logs, r = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, Request("GET", "/open"); catch_errors = false)
    end
    @test r.status == 401
    @test !any(l -> l.level >= Base.CoreLogging.Warn, logs)
end

@testset "on a Claims route, a sibling extractor's error is not a refusal" begin
    t = Nitro.Auth.encode_jwt(Dict("sub" => "u1", "org_id" => 7), secret; expires_in = 60)
    bad() = Request("POST", "/both",
        ["Authorization" => "Bearer $t", "Content-Type" => "application/json"], "{not json")
    @test internalrequest(app, bad()).status == 400
    @test_throws Nitro.ValidationError internalrequest(app, bad(); catch_errors = false)
end

@testset "a refusal is logged once, with its reason" begin
    logs, _ = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, Request("GET", "/open"))
    end
    refusals = [l for l in logs if occursin("refused", string(l.message))]
    @test length(refusals) == 1
    @test occursin("no token principal", string(only(refusals).message))
end

@testset "any other exception still propagates under catch_errors=false" begin
    @test_throws ErrorException internalrequest(app, Request("GET", "/boom"); catch_errors = false)
    logs, r = Test.collect_test_logs(() -> internalrequest(app, Request("GET", "/boom")))
    @test r.status == 500
end
end

@testitem "Files and MultipartForm share the request's one multipart parse (#539)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Files, MultipartForm, FormFile

const B539 = "----Boundary539"
function upload(target; filebytes = 16)
    io = IOBuffer()
    write(io, "--$B539\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nhello\r\n")
    for (name, fname) in (("a", "a.bin"), ("b", "b.bin"), ("c", "c1.bin"), ("c", "c2.bin"))
        write(io, "--$B539\r\nContent-Disposition: form-data; name=\"$name\"; filename=\"$fname\"\r\n",
              "Content-Type: application/octet-stream\r\n\r\n")
        write(io, fill(UInt8(name[1]), filebytes))
        write(io, "\r\n")
    end
    write(io, "--$B539--\r\n")
    return Request("POST", target, ["Content-Type" => "multipart/form-data; boundary=$B539"], take!(io))
end

struct Up539
    title::String
    c::Vector{FormFile}
end
struct Tags539
    tags::Vector{String}
end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/shared", function (req, a::Files{FormFile}, b::Files{FormFile}, u::MultipartForm{Up539})
        files = getfiles(req)
        # One parse: every reader holds the same bytes, not a copy of them.
        same = a.payload.data === files["a"].data && b.payload.data === files["b"].data &&
               u.payload.c[1].data === files["c"][1].data && u.payload.title == "hello"
        # But the containers handed out are each reader's own: what the parameter was bound with
        # is the upload's two files, and a `push!` into it reaches neither the parse nor `getfiles`.
        bound = length(u.payload.c)
        push!(u.payload.c, a.payload)
        parsed = Nitro.Core.Types.multipartbody(req)["c"]
        private = bound == 2 && length(parsed) == 2 && !any(f -> f === a.payload, files["c"])
        return string(same, " ", private)
    end; method = "POST"),
    path("/two", (req, a::Files{FormFile}, b::Files{FormFile}) -> Res.status(204); method = "POST"),
    # Positive control for the byte bound: one extractor plus a second, uncached parse.
    path("/reparse", (req, a::Files{FormFile}) -> (multipart(req); Res.status(204)); method = "POST"),
)

@testset "every reader sees the one parse" begin
    r = internalrequest(app, upload("/shared"))
    @test (r.status, Nitro.text(r)) == (200, "true true")
end

@testset "a middleware's push! into getfiles does not reach a later parameter" begin
    meddle = handler -> function (req)
        files = getfiles(req)
        push!(files["c"], FormFile("c", "extra.bin", "application/octet-stream", UInt8[0x01]))
        return handler(req)
    end
    r = internalrequest(app, upload("/shared"); middleware = [meddle])
    @test (r.status, Nitro.text(r)) == (200, "true true")
end

@testset "nor does one into getpost or payload" begin
    tags_app = App(mod = @__MODULE__)
    urlpatterns(tags_app, "",
        path("/tags", (req, t::MultipartForm{Tags539}) -> join(t.payload.tags, ","); method = "POST"))
    body = "--$B539\r\nContent-Disposition: form-data; name=\"tags\"\r\n\r\nt1\r\n" *
           "--$B539\r\nContent-Disposition: form-data; name=\"tags\"\r\n\r\nt2\r\n--$B539--\r\n"
    tagged() = Request("POST", "/tags", ["Content-Type" => "multipart/form-data; boundary=$B539"], body)
    via_post = handler -> (req -> (push!(getpost(req)["tags"], "x"); handler(req)))
    via_payload = handler -> (req -> (push!(payload(req)["tags"], "y"); handler(req)))
    for mw in (via_post, via_payload)
        r = internalrequest(tags_app, tagged(); middleware = [mw])
        @test (r.status, Nitro.text(r)) == (200, "t1,t2")
    end
end

@testset "a second file parameter does not copy the upload again" begin
    # 4 × 256 KiB of file parts. Before #539 two `Files` parameters cost about twice that.
    body = length(upload("/two"; filebytes = 256 * 1024).body)
    @testset let body = body,
                 base = allocs(() -> upload("/two"; filebytes = 256 * 1024); runs = 3),
                 two = allocs(() -> internalrequest(app, upload("/two"; filebytes = 256 * 1024)); runs = 3),
                 reparse = allocs(() -> internalrequest(app, upload("/reparse"; filebytes = 256 * 1024)); runs = 3)
        @test two.bytes - base.bytes < 1.5 * body
        @test reparse.bytes - base.bytes > 1.5 * body
    end
end
end

# -- #988 -----------------------------------------------------------------------------------
#
# The typed homes for what a default used to configure. A `Cookie{T}` parameter reads the cookie
# named after it, and `path(…; cookie_names = …)` maps it to any other name, one that is not a Julia
# identifier included. The mapping is checked at registration: a name that matches no cookie
# parameter would otherwise leave the parameter reading its default cookie, silently.
@testitem "Cookie{T} names come from the parameter, or from cookie_names (#988)" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Nitro: App, Cookie

prefs(req, theme::Cookie{String}) = Res.send(something(theme.value, "absent"))
count_(req, n::Cookie{Int}) = Res.send(string(something(n.value, -1)))

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/plain", prefs),
    path("/renamed", prefs; cookie_names = (theme = "ui-theme",)),
    path("/typed", count_; cookie_names = (n = "item-count",)),
    include_routes("/group", [path("/renamed", prefs; cookie_names = (theme = "ui-theme",))])...,
)
get_(a, t, cookie = nothing) = internalrequest(a,
    Request("GET", t, isnothing(cookie) ? Pair{String,String}[] : ["Cookie" => cookie]))

@testset "a Cookie{T} parameter reads the cookie named after it" begin
    @test Nitro.text(get_(app, "/plain", "theme=blue")) == "blue"
    @test Nitro.text(get_(app, "/plain", "ui-theme=blue")) == "absent"
    @test Nitro.text(get_(app, "/plain")) == "absent"
end

@testset "cookie_names maps it to a name that is not an identifier" begin
    @test Nitro.text(get_(app, "/renamed", "ui-theme=blue")) == "blue"
    # The mapped name replaces the parameter's: a cookie called `theme` is not read.
    @test Nitro.text(get_(app, "/renamed", "theme=blue")) == "absent"
    @test Nitro.text(get_(app, "/renamed")) == "absent"
    @test Nitro.text(get_(app, "/group/renamed", "ui-theme=blue")) == "blue"
end

@testset "the mapped cookie still parses as T" begin
    @test Nitro.text(get_(app, "/typed", "item-count=7")) == "7"
    @test get_(app, "/typed", "item-count=seven").status == 400
end

@testset "a sealed cookie opens under the mapped name" begin
    sealed = App(mod = @__MODULE__)
    configcookies(sealed; secret_key = "k"^32)
    urlpatterns(sealed, "", path("/renamed", prefs; cookie_names = (theme = "ui-theme",)))
    seal(name) = begin
        res = Response(200)
        set_cookie!(sealed, res, name, "dark")
        first(split(Nitro.header(res, "Set-Cookie"), ';'))
    end
    @test Nitro.text(get_(sealed, "/renamed", seal("ui-theme"))) == "dark"
    # Sealed for the parameter's own name, then sent under the mapped one: it does not open.
    wrong = replace(seal("theme"), r"^theme=" => "ui-theme=")
    @test Nitro.text(get_(sealed, "/renamed", wrong)) == "absent"
end

@testset "cookie_names is refused at registration when it matches nothing" begin
    bad = App(mod = @__MODULE__)
    err = try
        urlpatterns(bad, "", path("/x", prefs; cookie_names = (them = "ui-theme",)))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("'them'", err.msg) && occursin("/x", err.msg) && occursin("`theme`", err.msg)
    refusal(r) = try
        urlpatterns(bad, "", r)
        nothing
    catch e
        e
    end
    # A parameter that is not a cookie is not a target either.
    err = refusal(path("/y", (req, page::Int) -> "x"; cookie_names = (page = "p",)))
    @test err isa ArgumentError && occursin("is not a Cookie{T} or Session{T}", err.msg)
    # A default that names the cookie is refused whatever cookie_names says (#984).
    err = refusal(path("/z", (req, theme::Cookie{String} = Cookie("a", String)) -> "x";
                       cookie_names = (theme = "b",)))
    @test err isa ArgumentError && occursin("cookie_names", err.msg) && occursin("#984", err.msg)
end

@testset "a cookie name a client cannot send is refused when the route is declared" begin
    @test_throws ArgumentError path("/x", prefs; cookie_names = (theme = "ui theme",))
    @test_throws ArgumentError path("/x", prefs; cookie_names = (theme = "",))
    @test_throws ArgumentError path("/x", prefs; cookie_names = (theme = :ui,))
end
end

# `Claims{T}`'s denial factories: an app-wide default on the `App`, a per-route override at
# registration, and the built-in 401/403 under both. Each factory resolves on its own.
@testitem "Claims{T} denial factories: route, then App, then built-in (#988)" tags=[:core, :auth, :security] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Nitro: App, Claims

struct HomeClaims
    sub::String
    org_id::Int
end
# A callable struct with the factory signature, which the options refuse: they hold a `Function`.
struct Callable end
(::Callable)(req::Request, reason::Symbol) = Response(401)

secret = jwtkey("home-secret")
validator = Nitro.Auth.jwt_validator(secret)
bearer(target, claims) = Request("GET", target,
    ["Authorization" => "Bearer $(Nitro.Auth.encode_jwt(claims, secret; expires_in = 60))"])
deny(status) = (req, reason) -> Res.json(Dict("error" => String(reason)); status)
h(req, c::Claims{HomeClaims}) = Res.send("org $(c.payload.org_id)")
auth = [BearerAuth(validator)]
good = Dict("sub" => "u1", "org_id" => 7)
unbound = Dict("sub" => "u1")   # no `org_id`: the claims do not bind

open_(a, t) = internalrequest(a, Request("GET", t))
call(a, t, claims) = internalrequest(a, bearer(t, claims))

@testset "built-in: 401, and a 403 naming the claim" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/x", h), path("/auth", h; middleware = auth))
    @test open_(app, "/x").status == 401
    r = call(app, "/auth", unbound)
    @test r.status == 403
    @test occursin("claim 'org_id'", Nitro.text(r))
    @test Nitro.text(call(app, "/auth", good)) == "org 7"
end

@testset "App default replaces the built-in" begin
    app = App(mod = @__MODULE__; claims_unauthorized = deny(418), claims_denied = deny(451))
    urlpatterns(app, "", path("/x", h), path("/auth", h; middleware = auth))
    r = open_(app, "/x")
    @test r.status == 418 && Nitro.json(r) == Dict("error" => "missing_credentials")
    r = call(app, "/auth", unbound)
    @test r.status == 451 && Nitro.json(r) == Dict("error" => "forbidden")
    @test Nitro.text(call(app, "/auth", good)) == "org 7"
end

@testset "per-route override beats the App, one factory at a time" begin
    app = App(mod = @__MODULE__; claims_unauthorized = deny(418), claims_denied = deny(451))
    urlpatterns(app, "",
        path("/both", h; claims_unauthorized = deny(419), claims_denied = deny(452), middleware = auth),
        path("/open-only", h; claims_unauthorized = deny(419)),
        path("/open-only-auth", h; claims_unauthorized = deny(419), middleware = auth),
        path("/denied-only", h; claims_denied = deny(452), middleware = auth),
        include_routes("/group", [path("/x", h; claims_unauthorized = deny(420))])...)
    @test call(app, "/both", unbound).status == 452
    @test open_(app, "/open-only").status == 419
    # `claims_denied` is not overridden on this route, so the App's applies.
    @test call(app, "/open-only-auth", unbound).status == 451
    @test call(app, "/denied-only", unbound).status == 452
    @test open_(app, "/group/x").status == 420
end

@testset "per-route override over the built-in" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/auth", h; claims_denied = deny(452), middleware = auth),
                         path("/open", h; claims_denied = deny(452)))
    @test call(app, "/auth", unbound).status == 452
    # `claims_unauthorized` falls through to the built-in 401.
    @test open_(app, "/open").status == 401
end

@testset "a parameter default that carries factories is refused, naming their homes (#984)" begin
    own(req, c = Claims(HomeClaims; denied = deny(453))) = "x"
    err = try
        urlpatterns(App(mod = @__MODULE__), "", path("/own", own))
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("claims_denied", err.msg) && occursin("App(", err.msg)
end

@testset "a factory without the (req, reason) signature is refused" begin
    @test_throws ArgumentError App(claims_unauthorized = req -> nothing)
    @test_throws ArgumentError App(claims_denied = () -> nothing)
    @test_throws ArgumentError path("/x", h; claims_denied = req -> nothing)
    @test_throws ArgumentError path("/x", h; claims_unauthorized = 5)
    # A callable struct is refused by name, not by a `TypeError` from the field.
    err = try App(claims_denied = Callable()) catch e; e end
    @test err isa ArgumentError && occursin("claims_denied", err.msg)
    err = try path("/x", h; claims_unauthorized = Callable()) catch e; e end
    @test err isa ArgumentError && occursin("claims_unauthorized", err.msg)
end

@testset "the denial call is static: the factory types are parameters of the strategy" begin
    app = App(mod = @__MODULE__; claims_denied = deny(451))
    details = Nitro.Core.parse_func_params("/x", h)
    s = Nitro.Core.claims_strategy(app, only(details.info.args), Nitro.Core.RouteOptions())
    @test isconcretetype(typeof(s))
    @test typeof(s).parameters[2] === typeof(Nitro.Core.Util._claims_unauthorized)
end

@testset "a factory that returns no response fails closed" begin
    app = App(mod = @__MODULE__; claims_unauthorized = (req, reason) -> nothing)
    urlpatterns(app, "", path("/x", h))
    @test open_(app, "/x").status == 500
end
end

@testitem "A repeated header reaches Header{T} whole, and invalid UTF-8 is a 400 (#1145, #1144)" tags=[:core, :security, :network] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: Header

struct TenantHeader
    tenant::String
end
struct CountHeader
    count::Int
end
@kwdef struct CookieHeader
    cookie::String = "none"
    accept::String = "none"
end

app = App()
urlpatterns(app, "", [
    path("/tenant", (req, h::Header{TenantHeader}) -> Res.json(Dict("guard" => Nitro.header(req, "Tenant"),
                                                                    "bound" => h.payload.tenant)); method = "GET"),
    path("/count", (req, h::Header{CountHeader}) -> Res.send(string(h.payload.count)); method = "GET"),
    path("/cookie", (req, h::Header{CookieHeader}) -> Res.send(h.payload.cookie * "|" * h.payload.accept); method = "GET"),
    path("/all", (req, h::Header{Dict{String, String}}) -> Res.send(string(length(h.payload))); method = "GET"),
])
port = get_free_port()
serve(app; port, host = HOST, async = true, show_banner = false, show_errors = false, access_log = nothing)
ask(target, lines...) = raw_exchange(port, [codeunits("GET $target HTTP/1.1\r\nHost: x\r\nConnection: close\r\n" *
                                                      join((l * "\r\n" for l in lines)) * "\r\n")])
status(reply) = parse(Int, split(reply, ' ')[2])
BAD = String(UInt8['a', 0xff])
try
    @testset "every line of a repeated header is bound, adjacent or not" begin
        apart = ask("/tenant", "Tenant: allowed", "X-Other: 1", "tenant: forbidden")
        @test occursin("\"bound\":\"allowed,forbidden\"", apart)
        @test occursin("\"bound\":\"allowed,forbidden\"", ask("/tenant", "Tenant: allowed", "Tenant: forbidden"))
        # A list is no number: refused, not the last value.
        @test status(ask("/count", "Count: 1", "X-Other: 1", "Count: 2")) == 400
    end
    @testset "Cookie lines join with their own separator" begin
        req = Request("GET", "/cookie", ["Cookie" => "a=1", "Accept" => "x", "cookie" => "b=2", "accept" => "y"])
        @test Nitro.text(internalrequest(app, req)) == "a=1; b=2|x,y"
    end
    @testset "invalid UTF-8 is refused only in a header the handler binds" begin
        refused = ask("/tenant", "Tenant: $BAD")
        @test status(refused) == 400
        @test !occursin(BAD, refused)
        @test status(ask("/tenant", "Tenant: ok", "X-Other: $BAD")) == 200
        # A dictionary binds every header.
        @test status(ask("/all", "X-Other: ok")) == 200
        @test status(ask("/all", "X-Other: $BAD")) == 400
    end
finally
    terminate(app)
end
end


# A `@kwdef` default used to count in the body's own struct and in one directly a field of it, and a
# missing field was a 400 inside a `Vector`, a `Dict` or a `Union`. The describe side of the same rule is
# in test/describe_tests.jl, against the real binder.
@testitem "@kwdef defaults apply inside containers in Json{T}, JsonFragment{T} and Claims{T}" tags=[:core, :auth] setup=[NitroCommon] begin
using Test
using JSON
using Nitro, Nitro.Auth

const E, R, SU = Nitro.Core.Extractors, Nitro.Core.Reflection, JSON.StructUtils

@kwdef struct Item; name::String; count::Int = 1; end
Base.:(==)(a::Item, b::Item) = a.name == b.name && a.count == b.count
@kwdef struct Box{T}; x::T; after::Int = 7; end
struct Plain{T}; x::T; end
@kwdef struct Node; v::Int = 0; kids::Vector{Node} = Node[]; end
@kwdef struct Pair2; t::Tuple{Int, Int} = (0, 0); end

const MAYBE = Union{Nothing, Item}
# Each container, a JSON value that leaves `count` out, and what it binds.
const SHAPES = (
    (Item, """{"name":"a"}""", Item("a", 1)),
    (Vector{Item}, """[{"name":"a"},{"name":"b","count":2}]""", [Item("a", 1), Item("b", 2)]),
    (Vector{Item}, "[]", Item[]),
    (Dict{String, Item}, """{"k":{"name":"a"}}""", Dict("k" => Item("a", 1))),
    (Dict{Int, Item}, """{"3":{"name":"a"}}""", Dict(3 => Item("a", 1))),
    (MAYBE, """{"name":"a"}""", Item("a", 1)),
    (MAYBE, "null", nothing),
    (Union{Missing, Item}, "null", missing),
    (Union{Missing, Nothing, Item}, "null", missing),        # as StructUtils decides it
    (Vector{MAYBE}, """[null,{"name":"a"}]""", MAYBE[nothing, Item("a", 1)]),
    (Union{Nothing, Vector{Item}}, """[{"name":"a"}]""", [Item("a", 1)]),
    (Dict{String, Vector{Dict{String, MAYBE}}}, """{"k":[{"j":{"name":"a"},"n":null}]}""",
        Dict("k" => [Dict{String, MAYBE}("j" => Item("a", 1), "n" => nothing)])),
)

@testset "Json: $T" for (T, text, value) in SHAPES
    @test R.reaches_keyword(T)
    bound = E.json_bind(T, text)
    @test bound isa T && isequal(bound, value)
    # As a field, and the walk resumes at the right byte: the member after it binds too.
    boxed = E.json_bind(Box{T}, """{"x":$text,"after":9}""")
    @test isequal(boxed.x, value) && boxed.after == 9
    @test isequal(E.stored_json_bind(Box{T}, """{"x":$text}""").x, value)
end

@testset "Claims and JsonFragment: $T" for (T, text, value) in SHAPES
    source = JSON.parse("""{"x":$text}"""; dicttype = Dict{String, Any})
    # Neither lifts a decoded object's keys to a number, whatever the values are.
    T <: Dict{Int} && continue
    @test isequal(E.claims_bind(Box{T}, source).x, value)
    # A fragment keeps a decoded `nothing` that the type admits.
    @test isequal(R.struct_builder(Box{T}, source).x, value === missing && Nothing <: T ? nothing : value)
end

@testset "a struct that holds itself" begin
    tree = E.json_bind(Node, """{"kids":[{"v":2,"kids":[{}]}]}""")
    @test tree.v == 0 && tree.kids[1].v == 2 && tree.kids[1].kids[1].v == 0
end

@testset "over a route: 400 for a bad element, unknown keys ignored, the last repeated key" begin
    app = App()
    urlpatterns(app, "", path("/x", (req, b::Json{Box{Vector{Item}}}) -> Res.json(b.payload.x); method = "POST"))
    post(body; kw...) = internalrequest(app, Request("POST", "/x", ["Content-Type" => "application/json"], body); kw...)
    @test Nitro.json(post("""{"x":[{"name":"a","zzz":[1]}]}"""))[1]["count"] == 1
    @test Nitro.json(post("""{"x":[{"name":"a","count":2,"count":3}]}"""))[1]["count"] == 3
    @test Nitro.json(post("""{"x":[{"name":"no"}],"x":[{"name":"yes"}]}"""))[1]["name"] == "yes"
    for x in ("""[{"count":2}]""", """[{"name":"a","count":"x"}]""", """[{"name":"a","count":null}]""", "[null]", "[3]",
              """["a"]""", "[[1]]", "3", "null", "\"a\"", """[{"name":"a"}""")
        @test post("""{"x":$x}""").status == 400
    end
    # The caps are checked on the text, before any walk.
    deep = "["^600 * "]"^600
    @test post("""{"x":[{"name":"a","zzz":$deep}]}""").status == 400
    wide = "[" * join(("""{"name":"a"}""" for _ in 1:Nitro.Core.Constants.DEFAULT_MAX_JSON_FIELDS), ",") * "]"
    @test post("""{"x":$wide}""").status == 400
end

@testset "a scalar claim is not an empty collection or an all-defaults struct" begin
    for T in (Vector{Item}, Dict{String, Item}, MAYBE, Vector{MAYBE}), claim in ("a", 5, true)
        @test_throws ArgumentError E.claims_bind(Box{T}, Dict{String, Any}("x" => claim))
    end
    @test_throws ArgumentError E.claims_bind(Box{Vector{Item}}, Dict{String, Any}("x" => nothing))
    @test E.claims_mismatch(Box{Vector{Item}}, Dict{String, Any}("x" => Any[Dict{String, Any}()])) ==
          "claim 'x' is not of type Vector{$Item}"
end

# What must stay JSON.jl's: a plain struct, a StructUtils type, a type with a construction of its own,
# and a union of two types.
JSON.@kwarg struct Speaks; name::String; count::Int = 5; end
@kwdef struct Own; a::Int = 1; end
SU.make(st::SU.StructStyle, ::Type{Own}, source) = (Own(99), last(SU.make(st, Any, source)))
@kwdef struct Lifted; a::Int = 1; end
SU.structlike(::SU.StructStyle, ::Type{Lifted}) = false
SU.lift(::SU.StructStyle, ::Type{Lifted}, x::AbstractString) = (Lifted(parse(Int, x)), nothing)

@testset "the types Nitro leaves to JSON.jl" begin
    @test E.json_bind(Box{Vector{Speaks}}, """{"x":[{"name":"a"}]}""").x[1].count == 5
    @test E.json_bind(Box{Vector{Own}}, """{"x":[{"a":5}]}""").x == [Own(99)]
    @test E.json_bind(Box{Vector{Lifted}}, """{"x":["7"]}""").x == [Lifted(7)]
    for T in (Vector{Speaks}, Vector{Own}, Vector{Lifted}, Plain{Item}, Vector{Plain{Item}}, Union{Item, Node},
              Vector{Union{Item, Node}}, Union{Vector{Item}, String}, Set{Item}, Tuple{Item}, Vector{Tuple{Int, Int}},
              Vector, Dict, Vector{Any}, Dict{String, Any}, Vector{Int}, Vector{Nothing}, Union{Nothing, Missing}, Union{}, Any)
        @test !R.reaches_keyword(T)
    end
    @test_throws ArgumentError E.json_bind(Plain{Item}, """{"x":{"name":"a"}}""")
    @test_throws ArgumentError E.json_bind(Vector{Plain{Item}}, """[{"x":{"name":"a"}}]""")
end

@testset "a tuple field of a @kwdef struct binds" begin
    @test E.json_bind(Pair2, """{"t":[1,2]}""").t == (1, 2)
    @test E.json_bind(Tuple{Int, Int}, "[1,2]") == (1, 2)
end
end

@testitem "the debug record of a refused body names the field, and nothing the client sent" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro, Test
import JSON
const CL = Base.CoreLogging

@kwdef struct Line
    sku::String
    count::Int = 1
end
@kwdef struct Sale
    lines::Vector{Line} = Line[]
    first::Line = Line(sku = "x")
    gift::Union{Line, Nothing} = nothing
    by::Dict{String, Line} = Dict()
    pin::Int = 0
end
struct PlainSale
    lines::Vector{Line}
    note::Union{String, Nothing}
end
JSON.@tags struct Renamed
    day::Int &(json = (name = "theDay",),)
end
@kwdef struct Holder
    tagged::Vector{Renamed} = Renamed[]
end
struct Even
    n::Int
    Even(n) = iseven(n) ? new(n) : error("odd: $n")
end
@kwdef struct Evens
    list::Vector{Even} = Even[]
end
@kwdef struct Search
    q::String
    ids::Vector{Int} = Int[]
    page::Int = 1
end

const SEEN = Nitro.ErrorInfo[]
app = App(mod = @__MODULE__, error_response = (req, info) -> (push!(SEEN, info); Res.json((; message = "no"); status = info.status)))
urlpatterns(app, "",
    path("/sale", (req, b::Json{Sale}) -> "ok"; method = "POST"),
    path("/plain", (req, b::Json{PlainSale}) -> "ok"; method = "POST"),
    path("/list", (req, b::Json{Vector{Line}}) -> "ok"; method = "POST"),
    path("/tagged", (req, b::Json{Holder}) -> "ok"; method = "POST"),
    path("/evens", (req, b::Json{Evens}) -> "ok"; method = "POST"),
    path("/part", (req, sale::JsonFragment{Sale}) -> "ok"; method = "POST"),
    path("/partplain", (req, sale::JsonFragment{PlainSale}) -> "ok"; method = "POST"),
    path("/search", (req, b::Query{Search}) -> "ok"),
    path("/form", (req, b::Form{Search}) -> "ok"; method = "POST"))

function refused(method, target, body = ""; type = "application/json", level = CL.Debug)
    logger = Test.TestLogger(min_level = level)
    empty!(SEEN)
    res = CL.with_logger(logger) do
        internalrequest(app, Nitro.Request(method, target, ["Content-Type" => type], body))
    end
    records = filter(l -> occursin("Request rejected", string(l.message)), logger.logs)
    return res, records
end
function detail(args...; kwargs...)
    res, records = refused(args...; kwargs...)
    @test res.status == 400
    return get(only(records).kwargs, :detail, nothing)
end

@testset "Json: $body" for (target, body, expected) in (
        ("/sale", """{"lines":[{"sku":"a"},{"count":2}]}""", "lines[2].sku is missing"),
        ("/sale", """{"lines":[{"sku":"a","count":"x"}]}""", "lines[1].count does not convert to Int64"),
        ("/sale", """{"lines":[null]}""", "lines[1] does not convert to $Line"),
        ("/sale", """{"lines":7}""", "lines does not convert to $(Vector{Line})"),
        ("/sale", """{"first":{}}""", "first.sku is missing"),
        ("/sale", """{"gift":{"count":2}}""", "gift.sku is missing"),
        ("/sale", """{"by":{"k":{}}}""", "by[*].sku is missing"),
        ("/sale", """{"pin":null}""", "pin does not convert to Int64"),
        ("/plain", """{"lines":[{"sku":"a"}]}""", "lines[1].count is missing"),
        ("/plain", "{}", "lines is missing"),
        ("/list", """[{"sku":"a"},{}]""", "[2].sku is missing"),
        # Built by other rules than Nitro's: named as a whole, or as far as Nitro can see.
        ("/tagged", """{"tagged":[{"day":1}]}""", "tagged[1] does not convert to $Renamed"),
        ("/evens", """{"list":[{"n":2},{"n":3}]}""", "list[2] does not convert to $Even"),
        # No one field explains these.
        ("/sale", """{"pin":""", nothing), ("/sale", "[1]", nothing), ("/sale", """{"pin":"x","pin":1}""", nothing))
    @test detail("POST", target, body) == expected
end

@testset "a fragment, a query string and a form" begin
    @test detail("POST", "/part", """{"sale":{"lines":[{"sku":"a"},{}]}}""") == "sale.lines[2].sku is missing"
    @test detail("POST", "/part", """{"sale":{"pin":"x"}}""") == "sale.pin does not convert to Int64"
    @test detail("POST", "/part", """{"other":1}""") == "sale is missing"
    @test detail("POST", "/partplain", """{"sale":{"note":"n"}}""") == "sale.lines is missing"
    @test detail("GET", "/search?page=2") == "q is missing"
    @test detail("GET", "/search?q=a&page=x") == "page does not convert to Int64"
    @test detail("GET", "/search?q=a&ids=1&ids=x") == "ids[2] does not convert to Int64"
    form = "application/x-www-form-urlencoded"
    @test detail("POST", "/form", "q=a&page=x"; type = form) == "page does not convert to Int64"
    @test detail("POST", "/form", "page=1"; type = form) == "q is missing"
end

@testset "neither a value nor a key of the client's is repeated" begin
    secret, key = "hunter2-secret", "evil\nkey hunter2-key"
    for (method, target, body, type) in (
            ("POST", "/sale", JSON.json(Dict("pin" => secret, key => 1)), "application/json"),
            ("POST", "/sale", JSON.json(Dict("by" => Dict(key => Dict("sku" => secret, "count" => secret)))), "application/json"),
            ("POST", "/sale", JSON.json(Dict("lines" => [Dict(key => secret)])), "application/json"),
            ("POST", "/part", JSON.json(Dict("sale" => Dict("by" => Dict(key => secret)))), "application/json"),
            ("GET", "/search?q=a&page=$secret&hunter2-key=1", "", "application/json"),
            ("POST", "/form", "q=a&ids=$secret&hunter2-key=1", "application/x-www-form-urlencoded"))
        res, records = refused(method, target, body; type)
        @test res.status == 400
        @test haskey(only(records).kwargs, :detail)
        @test !occursin("hunter2", sprint(show, (only(records).message, only(records).kwargs)))
        @test !occursin("hunter2", string(Nitro.text(res)))
    end
end

@testset "only the log changes" begin
    body = """{"lines":[{"count":2}]}"""
    loud, records = refused("POST", "/sale", body)
    told = only(SEEN).message
    quiet, none = refused("POST", "/sale", body; level = CL.Info)
    @test isempty(none) && !isempty(records)
    @test only(SEEN).message == told == only(records).kwargs[:message] == "Missing required field 'sku'"
    @test loud.status == quiet.status && Nitro.text(loud) == Nitro.text(quiet)
    err = Nitro.Errors.ValidationError(Nitro.Errors.ValidationError("refused"), "pin is missing")
    @test JSON.json(err) == """{"msg":"refused"}"""
    @test sprint(showerror, err) == "Validation Error: refused"
end

@testset "the search runs only for a refusal, with debug logging on" begin
    E = Nitro.Core.Extractors
    param = Nitro.Core.Types.Param{Json{Sale}}(name = :b)
    asked = Ref(0)
    find() = (asked[] += 1; "pin is missing")
    CL.with_logger(Test.TestLogger(min_level = CL.Debug)) do
        E.safe_extract(() -> Sale(), param, find)
        @test asked[] == 0
        @test_throws Nitro.Errors.ValidationError E.safe_extract(() -> error("no"), param, find)
        @test asked[] == 1
    end
    withenv("JULIA_DEBUG" => nothing) do
        CL.with_logger(Test.TestLogger(min_level = CL.Info)) do
            @test_throws Nitro.Errors.ValidationError E.safe_extract(() -> error("no"), param, find)
        end
    end
    @test asked[] == 1
end
end
