# The check for tests (#1141). Included by `runtests.jl`, after `responses.jl`, whose types it uses.
const differ = NitroOpenAPI.response_mismatches
struct Row
    id::Int
    name::Union{String, Nothing}
    at::Date
    color::Color
    leaf::Leaf
    tags::Vector{String}
    by::Dict{String, Int}
end
const ROW = Row(1, nothing, Date(2026), red, Leaf(1), ["a"], Dict("k" => 1))
row(; without = nothing, kw...) = (d = JSON.parse(JSON.json(ROW)); foreach(((k, v),) -> d[string(k)] = v, pairs(kw)); without === nothing || delete!(d, without); d)

@testset "a response that matches, and each way to differ" begin
    app = answers((200 => Row, 204 => Nothing, 404 => Leaf))
    diff(x; kw...) = differ(app, "r", Res.json(x; kw...))
    @test diff(ROW) == [] && diff(row(name = "x")) == [] && diff(Leaf(1); status = 404) == []
    @test differ(app, "r", Res.status(204)) == []
    @test diff(ROW; status = 201) == ["status 201: the route does not declare it"]
    @test diff(ROW; status = 204) == ["body: expected none"]
    @test differ(app, "r", Res.send("{}")) == ["content type: expected application/json"]
    @test differ(app, "r", Res.json(Vector{UInt8}("{"))) == ["body: expected JSON, and it does not parse"]
    @test differ(app, "r", Res.status(200)) == ["content type: expected application/json"]
    @test diff(row(without = "id")) == ["body.id: missing, expected integer (int64)"]
    @test diff(row(without = "name")) == ["body.name: missing, expected string or null"]
    @test diff(row(more = 1)) == ["body.more: not declared"]
    @test diff(row(id = "1")) == ["body.id: expected integer (int64)"] == diff(row(id = 1.5)) == diff(row(id = nothing))
    @test diff(row(name = 1)) == ["body.name: expected string"]
    @test diff(row(at = "x")) == diff(row(at = "2026-02-31")) == ["body.at: expected string (date)"]
    @test diff(row(color = "blue")) == ["body.color: expected one of red, green"]
    @test diff(row(leaf = Dict("n" => "x"))) == ["body.leaf.n: expected integer (int64)"]
    @test diff(row(leaf = 1)) == ["body.leaf: expected object"]
    @test diff(row(tags = ["a", 1, 2])) == ["body.tags[]: expected string"]
    @test diff(row(by = Dict("k" => "x"))) == ["body.by.*: expected integer (int64)"]
    @test diff([ROW]) == ["body: expected object"]
    @test length(diff(Dict("id" => 1))) == 6
end

@testset "which route, which method, and `error_body`" begin
    app = answers(200 => Leaf)
    @test_throws "no route is called" differ(app, "nope", Res.json(Leaf(1)))
    urlpatterns(app, "", path("/many", _ -> "x"; methods = ["GET", "PUT"], name = "many", returns = Leaf), path("/none", _ -> "x"; name = "none"))
    @test_throws "GET, PUT" differ(app, "many", Res.json(Leaf(1)))
    @test differ(app, "many", Res.json(Leaf(1)); method = "put") == []
    @test_throws "with the method POST" differ(app, "many", Res.json(Leaf(1)); method = "POST")
    @test differ(app, "none", Res.json(1)) == ["status 200: the route does not declare it"]
    problem = @NamedTuple{message::String}
    @test differ(app, "r", Res.json((message = "no",); status = 404); error_body = problem) == []
    @test differ(app, "r", Res.json((error = "no",); status = 404); error_body = problem) ==
          ["body.message: missing, expected string", "body.error: not declared"]
    @test differ(app, "r", Res.json(Leaf(1); status = 201); error_body = problem) == ["status 201: the route does not declare it"]
end

@testset "a streamed body is not read" begin
    app = answers(200 => Leaf)
    @test only(differ(app, "r", Res.sse(Request("GET", "/")))) == "body: streamed, so it cannot be compared"
end

# A failing test prints what this returns.
@testset "no message holds a value of the response" begin
    secret = "S3NT1NEL"
    app = answers((200 => Row, 201 => Dict{String, Int}, 202 => Vector{Leaf}, 203 => Tuple{Int, Color}))
    responses = Any[
        Res.json(row(id = secret, name = [secret], at = secret, color = secret, leaf = secret, tags = secret, by = secret)),
        Res.json(row(by = Dict(secret => secret), tags = [Dict(secret => secret)], leaf = Dict("n" => secret))),
        Res.json(Dict("$secret@example.com" => 1, "a $secret" => 2)), Res.json(secret), Res.json([secret]),
        Res.json(Vector{UInt8}("{\"$secret")), Res.send(secret),
        Res.json(Dict(secret => secret); status = 201), Res.json([Dict("n" => secret), secret]; status = 202),
        Res.json([secret, secret]; status = 203), Res.json(secret; status = 204)]
    for r in responses
        found = differ(app, "r", r)
        @test !isempty(found) && !any(contains(secret), found)
    end
end

# The check reads the document's own schema: on what `Res.json` writes it is silent, and on anything it
# agrees with the validator of the document, but for a field that schema leaves open.
@testset "the check and the document agree: $T" for T in WRITTEN
    app, rng = answers(T), Xoshiro(1141)
    doc = doc_of(app)
    schema = body_schema(doc)
    for _ in 1:50
        @test differ(app, "r", Res.json(make(rng, T, 0))) == []
    end
    for v in VALUES
        found = filter(!endswith("not declared"), differ(app, "r", Res.json(v)))
        isempty(found) == valid(schema, v, doc) || @error "they disagree" T v found
        @test isempty(found) == valid(schema, v, doc)
    end
end
