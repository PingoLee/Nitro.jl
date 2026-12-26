# What the app adds to an operation by route name (#1183), and a route's own size limit (#1187).
# Included by `runtests.jl`, after `responses.jl`.

"Find an order."
find_order(req, id::Int, lang::String = "en") = "x"
save_order(req, order::Json{Order}) = "x"
by_hand(req) = "x"

function shop()
    app = App()
    urlpatterns(app, "",
        path("/orders/<int:id>", find_order; name = "find", returns = (200 => Order, 409 => Leaf)),
        path("/orders", save_order; method = "POST", name = "save"),
        path("/hand", by_hand; methods = ["POST", "PUT"], name = "hand"),
        path("/unnamed", by_hand; method = "PATCH"))
    return app
end
operation(route, method; kw...) = doc_of(shop(); kw...)["paths"][route][method]

@testset "`operations` adds to an operation and keeps what was derived" begin
    before = operation("/orders/{id}", "get")
    after = operation("/orders/{id}", "get"; operations = Dict("find" => Dict(
        "tags" => ["orders"], "deprecated" => true, "description" => "By its number.",
        "responses" => Dict("409" => Dict("description" => "Locked."), 404 => Dict(:description => "None.")))))
    @test after["tags"] == ["orders"] && after["deprecated"] === true && after["description"] == "By its number."
    @test after["summary"] == before["summary"] == "Find an order." && after["operationId"] == "find"
    @test after["parameters"] == before["parameters"]
    # The description is the app's, and the schema is still the one `returns` gave.
    @test after["responses"]["409"] == merge(before["responses"]["409"], Dict("description" => "Locked."))
    @test after["responses"]["404"] == Dict("description" => "None.")
    @test after["responses"]["200"] == before["responses"]["200"]
    # Any depth, and into a schema that is a reference.
    media = operation("/orders", "post"; operations = Dict("save" => Dict("requestBody" => Dict("content" => Dict(
        "application/json" => Dict("example" => Dict("item" => "a", "note" => nothing))))))
        )["requestBody"]["content"]["application/json"]
    @test media == Dict("schema" => Dict("\$ref" => "#/components/schemas/Order"), "example" => Dict("item" => "a", "note" => nothing))
end

@testset "`operations`: a parameter is matched by place and name, any other list is replaced" begin
    op = operation("/orders/{id}", "get"; operations = Dict("find" => Dict("parameters" => [
        Dict("in" => "query", "name" => "lang", "description" => "Two letters."),
        Dict("in" => "query", "name" => "id", "schema" => Dict("type" => "string")),
        Dict("\$ref" => "#/components/parameters/page")])))
    @test [(p["in"], p["name"]) for p in op["parameters"][1:3]] ==
          [("path", "id"), ("query", "lang"), ("query", "id")]
    @test op["parameters"][2] == Dict("in" => "query", "name" => "lang", "schema" => Dict("type" => "string"), "description" => "Two letters.")
    @test op["parameters"][4] == Dict("\$ref" => "#/components/parameters/page")
    # Into a route with none.
    @test operation("/hand", "put"; operations = Dict("hand" => Dict("parameters" => [
        Dict("in" => "query", "name" => "page")])))["parameters"] == [Dict("in" => "query", "name" => "page")]
    # A header's name has no case.
    app = one((_, h::Header{@NamedTuple{tenant::String}}) -> "x"; name = "h")
    params = doc_of(app; operations = Dict("h" => Dict("parameters" => [
        Dict("in" => "header", "name" => "Tenant", "description" => "Who.")])))["paths"]["/x"]["post"]["parameters"]
    @test only(params)["description"] == "Who." && only(params)["required"]
    # `security` is a list too: the app's replaces the derived one.
    app = one(_ -> "x"; name = "s", middleware = [BearerAuth(token -> nothing)])
    security(; kw...) = doc_of(app; kw...)["paths"]["/x"]["post"]["security"]
    @test security() == [Dict("bearer" => [])]
    @test security(operations = Dict("s" => Dict("security" => [Dict("key" => [])]))) == [Dict("key" => [])]
end

@testset "`operations`: a description replaces the docstring's text, not the access rules or the size limit" begin
    "Close an order.\n\nOnly an open one."
    close_order(req) = "x"
    app = App()
    urlpatterns(app, "", path("/close", close_order; method = "POST", name = "close", max_body_bytes = 1000,
                              middleware = [GuardMiddleware(login_required(), role_required("staff"))]))
    text(; kw...) = doc_of(app; kw...)["paths"]["/close"]["post"]["description"]
    facts = "Requires: logged-in user; role is staff.\n\nThe request body may be at most 1000 bytes."
    @test endswith(text(), facts)
    @test text(operations = Dict("close" => Dict("description" => "Mine."))) == "Mine.\n\n" * facts
    @test text(operations = Dict("close" => Dict("description" => ""))) == facts
end

@testset "`operations` is last, and does not change how `responses` replaces a status" begin
    mine = Dict("find" => Dict("409" => Dict("description" => "Mine.")))
    @test operation("/orders/{id}", "get"; responses = mine)["responses"]["409"] == Dict("description" => "Mine.")
    both = operation("/orders/{id}", "get"; responses = mine,
        operations = Dict("find" => Dict("responses" => Dict("409" => Dict("x-code" => 1)))))
    @test both["responses"]["409"] == Dict("description" => "Mine.", "x-code" => 1)
    @test doc_of(shop(); operations = Dict()) == doc_of(shop())
    # A name that several methods share, and what the caller passed is not changed.
    given = Dict("hand" => Dict("tags" => ["a"], "parameters" => [Dict("in" => "query", "name" => "q")]))
    kept = deepcopy(given)
    doc = doc_of(shop(); operations = given)
    @test all(m -> doc["paths"]["/hand"][m]["tags"] == ["a"] && length(doc["paths"]["/hand"][m]["parameters"]) == 1, ("post", "put"))
    @test given == kept
end

@testset "a `requestBody` in `operations` answers the route's line in the report" begin
    @test length(report_of(shop())) == 3
    body = Dict("requestBody" => Dict("content" => Dict("text/csv" => Dict())))
    left = report_of(shop(); operations = Dict("hand" => body))
    @test occursin("PATCH /unnamed", only(left))
    # Another key answers nothing.
    @test length(report_of(shop(); operations = Dict("hand" => Dict("tags" => ["a"])))) == 3
    @test_throws "gives that route a `requestBody`" report_of(shop(); no_body = ["hand"], operations = Dict("hand" => body))
    @test mktempdir() do dir
        file = quietly(() -> NitroOpenAPI.write(joinpath(dir, "o.json"), shop(); title = "T", version = "1", operations = Dict("hand" => body)))
        haskey(JSON.parsefile(file)["paths"]["/hand"]["post"]["requestBody"]["content"], "text/csv")
    end
end

@testset "a keyword that names routes: a wrong name or shape is an error, a symbol is a name" begin
    for keyword in (:responses, :operations)
        @test_throws "`$keyword` has \"nope\", and no route has that name" report_of(shop(); keyword => Dict("nope" => Dict()))
        @test_throws "`$keyword` must give \"find\" a dictionary" report_of(shop(); keyword => Dict("find" => "text"))
    end
    mine = Dict("200" => Dict("description" => "Mine."))
    @test operation("/orders/{id}", "get"; responses = Dict(:find => mine))["responses"]["200"] == mine["200"]
    @test operation("/orders/{id}", "get"; operations = Dict(:find => Dict(:tags => ["a"])))["tags"] == ["a"]
    @test_throws "`no_body` takes a list, so write [\"hand\"]" report_of(shop(); no_body = "hand")
    @test_throws "`servers` takes a list" doc_of(shop(); servers = "https://example.com")
    @test isempty(filter(contains("/hand"), report_of(shop(); no_body = [:hand])))
end

@testset "a route's own size limit is a sentence, and no status is promised for it" begin
    text(; kw...) = (op = doc_of(one(by_hand; kw...))["paths"]["/x"]["post"]; (get(op, "description", nothing), collect(keys(op["responses"]))))
    limit = "The request body may be at most 1000 bytes."
    @test text(max_body_bytes = 1000) == (limit, ["default"])
    @test text(max_body_bytes = 1000, stream_body = true) == (limit, ["default"])
    @test text() == text(max_body_bytes = 0) == (nothing, ["default"])        # the server's limit, and none
    @test text(max_body_bytes = 1000, middleware = [GuardMiddleware(login_required())])[1] == "Requires: logged-in user.\n\n" * limit
end
