# `Nitro.describe(app)` (#1102): the registered routes as data, and no secret in it or in the
# printing of a guard or an auth middleware.
@testitem "Nitro.describe: routes, docs and access rules (#1102)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro, Nitro.Auth

"Show one order."
show_order(req, id::Int) = "x"
undocumented(req) = "x"
undocumented_id(req, id::Int) = "x"

"""
    many(req)

First.
"""
many(req) = "x"
"Second."
many(req, id::Int) = "x"

const SECRET = "S3NT1NEL-a-signing-key-of-32-bytes"
own_guard(req) = nothing
quiet_guard(req) = nothing
Nitro.describe_guard(::typeof(own_guard)) = "owner of the order"
validator = jwt_validator(SECRET)
other(handle) = req -> handle(req)

rules(r) = [(a.kind, a.text) for a in r.access]
at(app, method, pattern) = only(filter(r -> r.method == method && r.pattern == pattern, Nitro.describe(app)))

@testset "public, not exported" begin
    for n in (:describe, :describe_guard, :RouteInfo, :AccessRule)
        @test Base.ispublic(Nitro, n) && !Base.isexported(Nitro, n)
    end
    @test all(isconcretetype(T) || T in (Union{Nothing,String}, Union{Nothing,Int64}) for T in fieldtypes(Nitro.RouteInfo))
end

app = App()
@test isempty(Nitro.describe(app))
group = include_routes("/orders", [
    path("/<int:id>", show_order; method = "GET", name = "order"),
    path("/<int:id>", undocumented_id; method = "DELETE", middleware = [other,
         GuardMiddleware(login_required(), role_required("admin"), permission_required("edit")),
         GuardMiddleware(kid_required(["b", "a"]), own_guard, quiet_guard, claim_required("tier", 3),
                         claim_required("org", (key = SECRET,)))]),
]; middleware = [BearerAuth(validator)])
urlpatterns(app, "/api", group)
urlpatterns(app, "",
    path("/anon", req -> "x"; methods = ["GET", "POST"]),
    path("/cookie", undocumented; middleware = [CookieAuthMiddleware(validator; secret_key = SECRET)]),
    path("/limited", undocumented; middleware = [RateLimiter()]),
    path("/ws", (ws::Nitro.WebSocket) -> nothing; method = "WEBSOCKET"))

@testset "what each route says" begin
    @test [(r.method, r.pattern) for r in Nitro.describe(app)] == [
        ("GET", "/api/orders/{id}"), ("DELETE", "/api/orders/{id}"), ("GET", "/anon"), ("POST", "/anon"),
        ("GET", "/cookie"), ("GET", "/limited"), ("WEBSOCKET", "/ws")]
    r = at(app, "GET", "/api/orders/{id}")
    @test r.name == "order" && r.doc == "Show one order." && r.head
    @test rules(r) == [(:authentication, "bearer token")] && r.other_layers == 0
    r = at(app, "DELETE", "/api/orders/{id}")
    @test r.name === nothing && r.doc === nothing && !r.head
    # The group's rules first, then the route's, in the order they run.
    @test rules(r) == [(:authentication, "bearer token"), (:login, "logged-in user"),
        (:claim, "role is admin"), (:claim, "permissions contains edit"), (:kid, "a, b"),
        (:custom, "owner of the order"), (:custom, "custom guard"), (:claim, "tier is 3"),
        (:claim, "org is a NamedTuple")]
    @test r.other_layers == 1
    @test at(app, "GET", "/anon").doc === nothing
    # A docstring per method: all of them, as written, in the order they were defined.
    @test Nitro.Core.Describe._handler_doc(many) == "many(req)\n\nFirst.\n\nSecond."
    @test rules(at(app, "GET", "/cookie")) == [(:authentication, "auth cookie")]
    # A `LifecycleMiddleware` is a layer too, and not one that is known to restrict access.
    @test at(app, "GET", "/limited").other_layers == 1
    @test !at(app, "WEBSOCKET", "/ws").head
    @test sprint(show, at(app, "GET", "/api/orders/{id}")) ==
          "GET+HEAD /api/orders/{id} (order) [authentication: bearer token]"
end

@testset "a route registered again replaces the earlier one, as in the router" begin
    a = App()
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        urlpatterns(a, "", path("/x/<int:id>", (req, id::Int) -> "old"), path("/y", req -> "y"))
        urlpatterns(a, "", path("/x/<str:key>", (req, key::String) -> "new"; name = "new"))
        @test [(r.pattern, r.name) for r in Nitro.describe(a)] == [("/y", nothing), ("/x/{key}", "new")]
        @test text(internalrequest(a, Request("GET", "/x/1"))) == "new"
        # An explicit HEAD is a route of its own; a WEBSOCKET takes the GET leaf.
        urlpatterns(a, "", path("/y", req -> "h"; method = "HEAD"))
        @test !at(a, "GET", "/y").head && at(a, "HEAD", "/y") isa Nitro.RouteInfo
        urlpatterns(a, "", path("/x/<str:key>", (ws::Nitro.WebSocket, key::String) -> nothing; method = "WEBSOCKET"))
        @test [r.method for r in Nitro.describe(a) if startswith(r.pattern, "/x")] == ["WEBSOCKET"]
    end
end

@testset "a caller's list changed after registration changes nothing" begin
    a, layers = App(), Any[BearerAuth(validator)]
    urlpatterns(a, "", path("/x", req -> "x"; middleware = layers))
    empty!(layers)
    @test rules(only(Nitro.describe(a))) == [(:authentication, "bearer token")]
end

@testset "a static mount is not listed" begin
    a, dir = App(), mktempdir()
    write(joinpath(dir, "a.txt"), "a")
    staticfiles(a, dir, "static")
    @test isempty(Nitro.describe(a))
end

@testset "no secret, printed or described" begin
    closes_over = let s = SECRET; (req, reason) -> Res.send(s; status = 401) end
    layers = (BearerAuth(let s = SECRET; t -> t == s ? "a" : nothing end; unauthorized = closes_over),
              BearerAuth(validator), CookieAuthMiddleware(validator; secret_key = SECRET, unauthorized = closes_over),
              login_required(denied = closes_over), claim_required("k", SECRET; denied = closes_over),
              kid_required(["a"]; denied = closes_over), role_required("r"; denied = closes_over),
              GuardMiddleware(login_required(denied = closes_over), let s = SECRET; req -> (s; nothing) end))
    for layer in layers
        @test layer isa Function
        @test occursin(r"^\w+\(…\)$", repr(layer))
        logger = Test.TestLogger()
        Base.CoreLogging.with_logger(() -> @info("layer", layer), logger)
        logged = sprint(io -> show(io, only(logger.logs).kwargs))
        for shown in (repr(layer), string(layer), sprint(show, MIME"text/plain"(), layer), logged,
                      repr([layer]))
            @test !occursin(SECRET, shown)
        end
    end
    # The handler a layer wraps, which is what a route's chain holds.
    for layer in (layers[1:3]..., layers[end])
        @test !occursin(SECRET, repr(layer(identity)))
    end
    @test !occursin(SECRET, repr(Nitro.describe(app)))
    @test !occursin(SECRET, sprint(show, MIME"text/plain"(), Nitro.describe(app)))
end
end
