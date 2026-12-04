@testitem "Django-style routing" tags=[:core, :network] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using UUIDs
using Nitro: path, urlpatterns, include_routes, convert_django_path, RouteDefinition, GET, POST, PUT, DELETE, url

port = get_free_port()

# ─── Test: convert_django_path ────────────────────────────────────────

@testset "convert_django_path" begin
    # Basic integer converter
    nitro_path, hints = convert_django_path("/users/<int:id>")
    @test nitro_path == "/users/{id}"
    @test hints[:id] == Int

    # Multiple converters
    nitro_path, hints = convert_django_path("/posts/<str:slug>/comments/<int:comment_id>")
    @test nitro_path == "/posts/{slug}/comments/{comment_id}"
    @test hints[:slug] == String
    @test hints[:comment_id] == Int

    # Float converter
    nitro_path, hints = convert_django_path("/price/<float:amount>")
    @test nitro_path == "/price/{amount}"
    @test hints[:amount] == Float64

    # Bool converter
    nitro_path, hints = convert_django_path("/toggle/<bool:enabled>")
    @test nitro_path == "/toggle/{enabled}"
    @test hints[:enabled] == Bool

    # UUID converter
    nitro_path, hints = convert_django_path("/keys/<uuid:key>")
    @test nitro_path == "/keys/{key}"
    @test hints[:key] == UUID

    # No converters (plain path)
    nitro_path, hints = convert_django_path("/static/page")
    @test nitro_path == "/static/page"
    @test isempty(hints)

    # Invalid converter
    @test_throws ArgumentError convert_django_path("/bad/<unknown:x>")
end

# ─── Test: path() ─────────────────────────────────────────────────────

@testset "path() route definition" begin
    handler = (req) -> "hello"
    
    # Default method is GET
    rd = path("/test", handler)
    @test rd isa RouteDefinition
    @test rd.pattern == "/test"
    @test rd.methods == ["GET"]
    @test isnothing(rd.name)
    @test isnothing(rd.middleware)
    @test isempty(rd.type_hints)

    # Custom method
    rd = path("/test", handler, method="POST")
    @test rd.methods == ["POST"]

    # Multiple methods
    rd = path("/test", handler, methods=["GET", "POST"])
    @test rd.methods == ["GET", "POST"]

    # With converters
    rd = path("/users/<int:id>", handler)
    @test rd.pattern == "/users/{id}"
    @test rd.type_hints[:id] == Int

    rd = path("/keys/<uuid:key>", handler)
    @test rd.pattern == "/keys/{key}"
    @test rd.type_hints[:key] == UUID

    # With name
    rd = path("/users/<int:id>", handler, name="user-detail")
    @test rd.name == "user-detail"

    # With middleware
    mw = [(handler) -> (req) -> handler(req)]
    rd = path("/test", handler, middleware=mw)
    @test rd.middleware == mw
end

# ─── Test: include_routes() ───────────────────────────────────────────

@testset "include_routes" begin
    handler = (req) -> "hello"
    
    routes = [
        path("/users", handler, method="GET"),
        path("/users/<int:id>", handler, method="GET"),
    ]

    included = include_routes("/api/v1", routes)
    
    @test length(included) == 2
    @test included[1].pattern == "/api/v1/users"
    @test included[2].pattern == "/api/v1/users/{id}"
    @test included[2].type_hints[:id] == Int

    # Variadic form
    included2 = include_routes("/v2",
        path("/items", handler, method="GET"),
        path("/items/<int:id>", handler, method="GET"),
    )
    @test length(included2) == 2
    @test included2[1].pattern == "/v2/items"
end

@testset "include_routes: group middleware goes ahead of the route's own (#439)" begin
    handler = (req) -> "hello"
    g1 = (h) -> (req) -> h(req)
    g2 = (h) -> (req) -> h(req)
    own = (h) -> (req) -> h(req)

    routes = [path("/a", handler), path("/b", handler, middleware = [own])]
    grouped = include_routes("/g", routes; middleware = [g1, g2])
    @test grouped[1].middleware == [g1, g2]                 # no list of its own: the group's
    @test grouped[2].middleware == [g1, g2, own]            # the group's first, then its own
    @test grouped[1].middleware !== grouped[2].middleware   # a fresh vector per route...
    @test grouped[1].middleware[1] === g1                   # ...over the same instances
    @test routes[2].middleware == [own]                     # the input is not modified

    # Variadic form takes the keyword too.
    @test include_routes("/v", path("/x", handler); middleware = [g1])[1].middleware == [g1]

    # Nesting: the outer group wraps the inner one.
    nested = include_routes("/outer", include_routes("/inner", routes; middleware = [g2]);
                            middleware = [g1])
    @test nested[2].pattern == "/outer/inner/b"
    @test nested[2].middleware == [g1, g2, own]

    # No group, or an empty one, leaves a route's list exactly as it was -- `nothing` included,
    # so a route with no layers still publishes nothing (the app-wide fast path).
    @test include_routes("/g", routes)[1].middleware === nothing
    @test include_routes("/g", routes; middleware = [])[1].middleware === nothing
    @test include_routes("/g", routes; middleware = [])[2].middleware == [own]
end

# ─── Test: urlpatterns() with server ──────────────────────────────────

@testset "urlpatterns integration" begin
    # Register handlers using urlpatterns
    list_handler = (req) -> "list"
    detail_handler = (req, id) -> "detail: $id"
    inferred_handler = function(req::HTTP.Request, id)
        return Res.send(string(typeof(id)))
    end
    bool_handler = function(req::HTTP.Request, enabled)
        return Res.send("$(typeof(enabled)):$(enabled)")
    end
    uuid_handler = function(req::HTTP.Request, key)
        return Res.send("$(typeof(key)):$(key)")
    end
    create_handler = (req) -> "created"
    key_id = UUID("550e8400-e29b-41d4-a716-446655440000")
    
    urlpatterns("/api",
        path("/items", list_handler, method="GET"),
        path("/items/<int:id>", detail_handler, method="GET"),
        path("/typed/<int:id>", inferred_handler, method="GET"),
        path("/toggle/<bool:enabled>", bool_handler, method="GET"),
        path("/keys/<uuid:key>", uuid_handler, method="GET"),
        path("/items", create_handler, method="POST"),
    )

    # Test via internalrequest
    serve(port=port, async=true, show_banner=false)
    sleep(1)

    try
        # GET /api/items
        r = internalrequest(HTTP.Request("GET", "/api/items"))
        @test r.status == 200
        body = Nitro.text(r)
        @test body == "list" || body == "\"list\""

        # GET /api/items/42
        r = internalrequest(HTTP.Request("GET", "/api/items/42"))
        @test r.status == 200

        # GET /api/typed/42
        r = internalrequest(HTTP.Request("GET", "/api/typed/42"))
        @test r.status == 200
        @test Nitro.text(r) == string(Int)

        # GET /api/typed/not-an-int -- a converter mismatch is client input, so 400.
        # The converter is a *binding* declaration, not a routing filter: the route still
        # matches (HTTP.jl treats {id} as a bare wildcard) and then fails to bind.
        r = internalrequest(HTTP.Request("GET", "/api/typed/not-an-int"))
        @test r.status == 400

        # GET /api/toggle/true
        r = internalrequest(HTTP.Request("GET", "/api/toggle/true"))
        @test r.status == 200
        @test Nitro.text(r) == "Bool:true"

        # GET /api/toggle/not-a-bool
        r = internalrequest(HTTP.Request("GET", "/api/toggle/not-a-bool"))
        @test r.status == 400

        # GET /api/keys/<uuid>
        r = internalrequest(HTTP.Request("GET", "/api/keys/$key_id"))
        @test r.status == 200
        @test Nitro.text(r) == "Base.UUID:$key_id"

        # GET /api/keys/not-a-uuid
        r = internalrequest(HTTP.Request("GET", "/api/keys/not-a-uuid"))
        @test r.status == 400

        # POST /api/items
        r = internalrequest(HTTP.Request("POST", "/api/items"))
        @test r.status == 200
        body = Nitro.text(r)
        @test body == "created" || body == "\"created\""
    finally
        terminate()
        resetstate()
    end
end

@testset "named routes" begin
    user_handler = function(req::HTTP.Request, id::Int)
        return Res.send("ok")
    end
    flag_handler = function(req::HTTP.Request, enabled::Bool)
        return Res.send("ok")
    end
    key_handler = function(req::HTTP.Request, key::UUID)
        return Res.send("ok")
    end
    key_id = UUID("550e8400-e29b-41d4-a716-446655440000")

    try
        urlpatterns("/api",
            path("/users/<int:id>", user_handler, method="GET", name="user-detail"),
            path("/flags/<bool:enabled>", flag_handler, method="GET", name="flag-detail"),
            path("/keys/<uuid:key>", key_handler, method="GET", name="key-detail"),
        )

        @test url("user-detail"; id=42) == "/api/users/42"
        @test url("flag-detail"; enabled=true) == "/api/flags/true"
        @test url("key-detail"; key=key_id) == "/api/keys/$key_id"
        @test_throws ArgumentError url("user-detail")
        @test_throws ArgumentError url("user-detail"; id=42, extra=1)
        @test_throws ArgumentError url("missing-route"; id=42)
    finally
        resetstate()
    end
end

@testset "url() refuses values the route would not accept (#328)" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/{org}/{page}", (req::HTTP.Request, org, page) -> "ok", name="org-page"),
        path("/users/{name}/delete", (req::HTTP.Request, name) -> "ok", name="user-delete"),
        path("/items/<int:id>", (req::HTTP.Request, id) -> "ok", name="item"),
        path("/keys/<uuid:key>", (req::HTTP.Request, key) -> "ok", name="key"),
        path("/scores/<float:x>", (req::HTTP.Request, x) -> "ok", name="score"),
        path("/flags/<bool:on>", (req::HTTP.Request, on) -> "ok", name="flag"),
    )

    # The ArgumentError's message, so each case can say WHICH rule refused it.
    refusal(f) = try f(); "no error" catch e; e isa ArgumentError ? e.msg : rethrow() end
    EMPTY_OR_DOT = "cannot be empty, '.' or '..'"
    NO_MATCH = "does not match its"

    # The audit's two cases: an empty leading value built a scheme-relative `//host`, and `..`
    # built a dot-segment.
    @test occursin(EMPTY_OR_DOT, refusal(() -> url(app, "org-page"; org = "", page = "evil.example")))
    @test occursin(EMPTY_OR_DOT, refusal(() -> url(app, "user-delete"; name = "..")))
    @test occursin(EMPTY_OR_DOT, refusal(() -> url(app, "user-delete"; name = ".")))
    @test occursin(EMPTY_OR_DOT, refusal(() -> url(app, "org-page"; org = "acme", page = "")))
    # A converter-less `{param}` takes any other value, escaped.
    @test url(app, "user-delete"; name = "a/b..c") == "/users/a%2Fb..c/delete"
    @test url(app, "org-page"; org = "acme", page = "...") == "/acme/..."

    # A converter value must parse as the converter's type -- what the route would bind.
    @test url(app, "item"; id = 42) == url(app, "item"; id = "42") == "/items/42"
    @test occursin("$NO_MATCH Int64 converter", refusal(() -> url(app, "item"; id = "abc")))
    @test occursin("$NO_MATCH UUID converter", refusal(() -> url(app, "key"; key = "not-a-uuid")))
    @test occursin("$NO_MATCH Float64 converter", refusal(() -> url(app, "score"; x = NaN)))
    @test url(app, "score"; x = 1.5) == "/scores/1.5"
    @test occursin("$NO_MATCH Bool converter", refusal(() -> url(app, "flag"; on = "maybe")))

    # The refused value never reaches the message.
    msg = refusal(() -> url(app, "item"; id = "s3cr3t-value"))
    @test occursin("'id'", msg) && !occursin("s3cr3t-value", msg)

    # A name on the same path with different converters used to register, and `url` reversed it
    # by path alone. It could not know which rule a value must meet, so it is now a conflict.
    @test occursin("with different path converters", refusal(() -> urlpatterns(app, "",
        path("/items/{id}", (req::HTTP.Request, id) -> "ok", method="POST", name="item"))))
end

@testset "duplicate route names" begin
    handler = function(req::HTTP.Request)
        return Res.send("ok")
    end

    try
        @test_throws ArgumentError urlpatterns("",
            path("/users", handler, method="GET", name="dup-route"),
            path("/admins", handler, method="GET", name="dup-route"),
        )
    finally
        resetstate()
    end
end

@testset "converter type conflicts" begin
    bad_handler = function(req::HTTP.Request, id::String)
        return Res.send(id)
    end
    bad_bool_handler = function(req::HTTP.Request, id::Bool)
        return Res.send(string(id))
    end

    try
        @test_throws ArgumentError urlpatterns("",
            path("/conflict/<int:id>", bad_handler, method="GET"),
        )
        @test_throws ArgumentError urlpatterns("",
            path("/bool-conflict/<int:id>", bad_bool_handler, method="GET"),
        )
    finally
        resetstate()
    end
end

# ─── Test: include_routes() integration ───────────────────────────────

@testset "include_routes integration" begin
    get_profile = (req) -> "profile"
    get_settings = (req) -> "settings"
    
    user_routes = [
        path("/profile", get_profile, method="GET"),
        path("/settings", get_settings, method="GET"),
    ]

    urlpatterns("",
        include_routes("/user", user_routes)...,
    )

    serve(port=port, async=true, show_banner=false)
    sleep(1)

    try
        r = internalrequest(HTTP.Request("GET", "/user/profile"))
        @test r.status == 200
        body = Nitro.text(r)
        @test body == "profile" || body == "\"profile\""
        
        r = internalrequest(HTTP.Request("GET", "/user/settings"))
        @test r.status == 200
        body = Nitro.text(r)
        @test body == "settings" || body == "\"settings\""
    finally
        terminate()
        resetstate()
    end
end

end

@testitem "url() reverses from the pattern split at registration (#557)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App
using Nitro.Core.Routing: urlpatterns

app = App()
urlpatterns(app, "/api", Nitro.RouteDefinition[
    Nitro.path("/about", req -> "ok"; name = "about"),
    Nitro.path("/items/<int:id>", (req, id::Int) -> "ok"; name = "item"),
    Nitro.path("/org/{org}/repo/{repo}/issues/<int:n>", (req, org, repo, n::Int) -> "ok";
               name = "issue"),
    Nitro.path("/{lead}/tail", (req, lead) -> "ok"; name = "lead"),
    Nitro.path("/café/{v}", (req, v) -> "ok"; name = "unicode"),
])
refusal(f) = try f(); "no error" catch e; e isa ArgumentError ? e.msg : rethrow() end

# The literal text around each placeholder comes through unchanged, including a placeholder
# first or last in the pattern and a literal the route was registered with percent-encoded.
@test url(app, "about") == "/api/about"
@test url(app, "item"; id = 7) == "/api/items/7"
@test url(app, "issue"; repo = "web", n = 3, org = "acme") == "/api/org/acme/repo/web/issues/3"
@test url(app, "lead"; lead = "x y") == "/api/x%20y/tail"
@test url(app, "unicode"; v = "ü") == "/api/caf%C3%A9/%C3%BC"
# A string that is not a `String` (`string` hands it back as is) is still taken, as when every
# value went through a `Dict{String,String}`.
@test url(app, "item"; id = Test.GenericString("7")) == "/api/items/7"
@test url(app, "lead"; lead = lazy"a b") == "/api/a%20b/tail"

# Every refusal keeps its message, and the order they are checked in: placeholders left to
# right first, unknown keywords only once every placeholder is filled.
@test refusal(() -> url(app, "nope")) == "Unknown route name: 'nope'"
@test refusal(() -> url(app, "issue"; org = "acme", n = 3)) ==
      "Missing route parameter 'repo' for route '/api/org/{org}/repo/{repo}/issues/{n}'"
@test refusal(() -> url(app, "issue"; n = 3, zz = 1)) ==
      "Missing route parameter 'org' for route '/api/org/{org}/repo/{repo}/issues/{n}'"
@test refusal(() -> url(app, "item"; id = 1, zeta = 2, alpha = 3)) ==
      "Unknown route parameters for route '/api/items/{id}': alpha, zeta"
@test refusal(() -> url(app, "about"; id = 1)) ==
      "Unknown route parameters for route '/api/about': id"
@test refusal(() -> url(app, "item"; id = "x", extra = 1)) ==
      "Route parameter 'id' for route '/api/items/{id}' does not match its Int64 converter"
@test refusal(() -> url(app, "issue"; org = "..", repo = "web", n = 3)) ==
      "Route parameter 'org' for route '/api/org/{org}/repo/{repo}/issues/{n}' cannot be empty, '.' or '..'"

# The pattern is split once, when the name registers: reversing it no longer runs a regex
# `replace`, builds a `Dict` of the keywords or a `Set` of the ones used (32 allocations for
# one `Int` before #557). What is left is the value's `string`, its escape and the output.
@test allocs(() -> url(app, "about")).count <= 6
@test allocs(() -> url(app, "item"; id = 7)).count <= 10
end

@testitem "Scalar path & query params reject bad input with 400" tags=[:core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using UUIDs
using Nitro: path

# Uses a *local* App + internalrequest, so this item mutates no global
# router/server state and is safe to run in parallel with other test items.

ctx = Nitro.Core.App()
Nitro.Core.Routing.urlpatterns(ctx, "/api", Nitro.RouteDefinition[
    path("/items/<int:id>",   (req, id::Int)   -> Res.send(string(id)),   method="GET"),
    path("/toggle/<bool:on>", (req, on::Bool)  -> Res.send(string(on)),   method="GET"),
    path("/keys/<uuid:key>",  (req, key::UUID) -> Res.send(string(key)),  method="GET"),
    path("/mixed/{v}",        (req, v::Union{Int, UUID}) -> Res.send(string(typeof(v))), method="GET"),
    path("/search",           (req, q::String, limit::Int) -> Res.send("$q:$limit"),     method="GET"),
    path("/page",             (req, page::Int = 1) -> Res.send(string(page)),            method="GET"),
    path("/cursor",           (req, cursor::Nullable{Int} = nothing) ->
                                  Res.send(isnothing(cursor) ? "none" : "got:$cursor"),  method="GET"),
    path("/boom",             (req) -> error("boom"),                                    method="GET"),
])

get_(target) = Nitro.Core.internalrequest(ctx, HTTP.Request("GET", target))

@testset "happy paths are unchanged" begin
    @test get_("/api/items/42").status == 200
    @test Nitro.text(get_("/api/items/42")) == "42"
    @test get_("/api/toggle/true").status == 200
    @test get_("/api/search?q=x&limit=3").status == 200
    @test Nitro.text(get_("/api/search?q=x&limit=3")) == "x:3"

    # A query param with a declared default still falls back when absent.
    r = get_("/api/page")
    @test r.status == 200
    @test Nitro.text(r) == "1"
end

@testset "malformed path params are 400, not 500" begin
    for target in ("/api/items/abc", "/api/toggle/nope", "/api/keys/not-a-uuid")
        r = get_(target)
        @test r.status == 400
        @test Nitro.json(r)["message"] == "400: Bad Request"
    end

    # OverflowError: a value a route-level regex could never reject, which is why the
    # converter stays a binding declaration rather than becoming a routing filter.
    @test get_("/api/items/99999999999999999999").status == 400

    # No union member parses -> 400, instead of the raw String reaching the handler.
    # Assert the bound TYPE, not just the status: a regression to the wrong union member
    # would still be a 200.
    r = get_("/api/mixed/42")
    @test r.status == 200
    @test Nitro.text(r) == string(Int)

    key = "550e8400-e29b-41d4-a716-446655440000"
    r = get_("/api/mixed/$key")
    @test r.status == 200
    @test Nitro.text(r) == string(UUID)

    @test get_("/api/mixed/notanumber").status == 400
end

@testset "Nullable scalar params bind the value the client sent" begin
    # `Base.uniontypes` puts Nothing first and JSON.parse(str, Nothing) succeeds for any
    # valid JSON, so this used to bind `nothing` and discard the 5 outright.
    r = get_("/api/cursor?cursor=5")
    @test r.status == 200
    @test Nitro.text(r) == "got:5"

    # Absence is still absence -- that is what the declared default is for.
    r = get_("/api/cursor")
    @test r.status == 200
    @test Nitro.text(r) == "none"

    # Present but unparseable is a client error, not a silent `nothing`.
    @test get_("/api/cursor?cursor=abc").status == 400
end

struct MalformedBox; v::String; end

@testset "percent-encoded values are decoded exactly once (#70)" begin
    # `HTTP.queryparams` already decodes, and `parseparam` used to decode AGAIN, so any query
    # value carrying a `%` was silently mangled. Each case below asserts the handler receives
    # exactly what the client encoded -- one decode, no more.

    # The issue's own reproducer: "100% off".
    @test Nitro.text(get_("/api/search?q=100%25%20off&limit=1")) == "100% off:1"

    # An encoded plus must survive as an encoded plus. Under the double decode `%252B`
    # collapsed to a literal `+`, so this is the regression that names the bug.
    @test Nitro.text(get_("/api/search?q=a%252Bb&limit=1")) == "a%2Bb:1"

    # Double-encoded traversal: ONE decode yields `%2e%2e%2f`. A second would reconstitute
    # `../` -- the OWASP double-encoding class this invariant exists to foreclose.
    @test Nitro.text(get_("/api/search?q=%252e%252e%252f&limit=1")) == "%2e%2e%2f:1"

    # A bare `%` that is not a valid escape sequence must not be eaten.
    @test Nitro.text(get_("/api/search?q=50%25&limit=1")) == "50%:1"

    # Path params come in still-encoded from HTTP.jl's router, so they get their single
    # decode at the accessor. Same one-decode rule, opposite starting state.
    ctx2 = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx2, "", Nitro.RouteDefinition[
        path("/p/{v}", (req, v::String) -> Res.send(v), method="GET"),
        # Reads the scalar binding and the `getparams(req)` accessor in one handler: both must
        # agree, since they are now the same decoded value.
        path("/agree/{v}", (req, v::String) -> Res.send("$v|$(getparams(req)["v"])"), method="GET"),
    ])
    g2(t) = Nitro.Core.internalrequest(ctx2, HTTP.Request("GET", t))

    @test Nitro.text(g2("/p/a%20b"))     == "a b"
    @test Nitro.text(g2("/p/a%2Fb"))     == "a/b"
    @test Nitro.text(g2("/p/a%252Bb"))   == "a%2Bb"     # one decode, not two
    @test Nitro.text(g2("/agree/a%20b")) == "a b|a b"
end

@testset "malformed percent-encoding is 400, not 500 (#18 guarantee at the new decode site)" begin
    # `HTTP.unescapeuri` throws on a bad escape (EOFError for a trailing "%", ArgumentError
    # for "%ZZ"), and `HTTP.queryparams` decodes internally and throws the same way. Both
    # decodes now happen in the `Types.*` accessors -- OUTSIDE `parseparam_checked`, which is
    # what used to convert those into a 400. Without the guard in the accessors this is a 500
    # with a logged backtrace, which is exactly what #18 removed.
    ctx3 = Nitro.Core.App()
    Nitro.Core.Routing.urlpatterns(ctx3, "", Nitro.RouteDefinition[
        path("/m/{v}", (req, v::String) -> Res.send(v), method="GET"),
        path("/mq",    (req, v::String) -> Res.send(v), method="GET"),
        # `Path{T}` is a genuinely separate binding path, and one that returned 200 with the
        # raw value before this change -- pin it, or a refactor moving the decode back inside
        # `parseparam_checked` leaves this testset green while re-breaking the extractor.
        path("/ex/{v}", (req, p::Nitro.Path{MalformedBox}) -> Res.send(p.payload.v), method="GET"),
    ])
    g3(t) = Nitro.Core.internalrequest(ctx3, HTTP.Request("GET", t))

    for target in ("/m/%ZZ", "/m/%", "/m/%2", "/mq?v=%ZZ", "/mq?v=%", "/ex/%ZZ", "/ex/%80")
        r = g3(target)
        @test r.status == 400
        @test Nitro.json(r)["message"] == "400: Bad Request"
    end

    @test Nitro.text(g3("/ex/a%20b")) == "a b"

    # `getparams(req)` and `payload(req)` cannot be pinned through a route -- registration requires a
    # declared handler parameter for every brace, and that parameter's own decode throws first.
    # Assert at the accessor instead, with the router's slot populated by hand.
    bad = HTTP.Request("GET", "/raw/%ZZ")
    bad.context[:params] = Dict("v" => "%ZZ")
    @test_throws Nitro.ValidationError Nitro.Types.pathparams(bad)

    # #130: these two accessors are the third and fourth sites that attach a `.cause`, and the
    # default render must not show it. Structural rather than sentinel-based on purpose —
    # `unescapeuri` fails inside `parse(UInt8, "ZZ"; base=16)`, so this cause carries the two
    # hex digits and never the segment; a `!occursin("SUPERSECRET", …)` assertion here would
    # pass against the unpatched renderer and prove nothing. The invariant that DOES generalize
    # across all four sites is "a cause is attached, and no default render shows it".
    perr = try Nitro.Types.pathparams(bad); nothing catch e; e end
    @test perr.cause isa Exception
    @test !occursin("Caused by", sprint(showerror, perr))
    @test !occursin("ZZ", sprint(show, perr))
    @test occursin("Caused by", sprint(io -> showerror(io, perr; cause = true)))

    # The query accessor has no direct-accessor test at all today — only the end-to-end
    # `g3("/mq?v=%ZZ")` status check above. Pin it here so a fifth wrap site lands next to a
    # test that states the rule.
    qerr = try Nitro.Types.queryvars(HTTP.Request("GET", "/mq?v=%ZZ")); nothing catch e; e end
    @test qerr isa Nitro.ValidationError
    @test qerr.cause isa Exception
    @test !occursin("Caused by", sprint(showerror, qerr))

    # #132: the query KEY is percent-decoded client input, unlike the path-parameter name just
    # above, and it was interpolated into `.msg` raw -- which #72 put on the `@debug` log path.
    # `?a%0AFAKE=%80` therefore wrote a literal newline into a log field.
    #
    # `isvalid(k)` alone would NOT have caught this: `isvalid("a\nFAKE") === true`, so the fix
    # escapes through `repr` instead. The assertion is pinned on the newline rather than on the
    # key text for that reason -- a UTF-8-only fix passes a `!occursin(raw_key, …)` test and
    # still leaves the injection open.
    keyerr = try
        Nitro.Types.queryvars(HTTP.Request("GET", "/mq?a%0AFAKE=%80"))
        nothing
    catch e
        e
    end
    @test keyerr isa Nitro.ValidationError
    @test !occursin("\n", keyerr.msg)                      # THE defect: no raw control char
    @test !occursin("a\nFAKE", keyerr.msg)                 # nor the raw key
    @test occursin("a\\nFAKE", keyerr.msg)                 # ...but escaped, so still diagnosable
    @test !occursin("\n", sprint(showerror, keyerr))       # showerror is app-reachable too
    # Guard the premise: a control character IS valid UTF-8, so this test proves something a
    # key-side `isvalid` check would not have delivered.
    @test isvalid("a\nFAKE")

    # An over-long key degrades to a positional report rather than writing 4 KB into one log
    # line. The value must still be the thing that fails, so the key is well-formed here.
    longkey = repeat("k", Nitro.Types.MAX_QUERY_KEY_REPORT + 1)
    longerr = try
        Nitro.Types.queryvars(HTTP.Request("GET", "/mq?$longkey=%80"))
        nothing
    catch e
        e
    end
    @test longerr isa Nitro.ValidationError
    @test occursin("(name too long)", longerr.msg)
    @test !occursin(longkey, longerr.msg)

    # A well-formed key on a rejected value is still named, so the fix costs no diagnostics.
    namederr = try Nitro.Types.queryvars(HTTP.Request("GET", "/mq?token=%80")); nothing catch e; e end
    @test namederr isa Nitro.ValidationError
    @test occursin("token", namederr.msg)

    # These assert the TYPE again. The old spelling was `bad.params`, which had to be matched
    # on MESSAGE: it went through the process-wide `Base.getproperty(::HTTP.Request, ::Symbol)`
    # override, and the since-deleted `test/instance_tests.jl` built a second Nitro via `instance()` whose
    # `__init__` re-installed *its* override -- so under the full suite the thrown value was
    # that instance's `ValidationError`, a distinct type from this module's, and a type
    # assertion was order-dependent (green alone, red in the suite). #151 deleted the override
    # and the call sites here now name `getparams`/`payload`, ordinary generics that always
    # resolved in this module. So the constraint is gone, not merely relaxed.
    # (These would pass under the unpatched code too -- `getparams` was never pirated. What
    # changed is that the test can be *written* this way now.)
    @test_throws Nitro.ValidationError getparams(bad)
    @test_throws Nitro.ValidationError payload(bad)
    @test_throws "Malformed percent-encoding in path parameter 'v'" getparams(bad)

    bad8 = HTTP.Request("GET", "/raw/%80")
    bad8.context[:params] = Dict("v" => "%80")
    @test_throws Nitro.ValidationError Nitro.Types.pathparams(bad8)
    @test_throws "Invalid UTF-8 in path parameter 'v'" getparams(bad8)

    ok = HTTP.Request("GET", "/raw/a%20b")
    ok.context[:params] = Dict("v" => "a%20b")
    @test getparams(ok)["v"] == "a b"

    # `unescapeuri` does NOT throw on "%80" -- it returns an invalid-UTF-8 String, which would
    # surface as a 500 the moment anything serialized it. The boundary rejects it instead.
    @test g3("/m/%80").status == 400
    @test !isvalid(HTTP.unescapeuri("%80"))    # guards the premise

    # The query accessor must apply the SAME rule. It did not at first: `?v=%80` returned 200
    # and `Res.json` emitted an invalid-UTF-8 body. Two accessors disagreeing about what counts
    # as well-formed is the exact divergence #70 exists to remove.
    @test g3("/mq?v=%80").status == 400
    @test g3("/mq?v=caf%E9").status == 400

    # Well-formed escapes are unaffected by the guard.
    @test Nitro.text(g3("/m/a%20b"))  == "a b"
    @test Nitro.text(g3("/mq?v=a%20b")) == "a b"

    # And -- the actual point of #18 -- a rejected request must not be logged as a server
    # error. A spray of malformed URLs used to write one stack trace per request.
    @test_logs min_level=Base.CoreLogging.Error begin
        @test g3("/m/%ZZ").status == 400
        @test g3("/mq?v=%").status == 400
    end
end

@testset "missing and malformed query params are 400, not 500" begin
    # Required query param absent: this used to be a KeyError -> 500.
    @test get_("/api/search?q=x").status == 400
    @test get_("/api/search").status == 400

    # Present but unparseable, with and without a declared default.
    @test get_("/api/search?q=x&limit=abc").status == 400
    @test get_("/api/page?page=abc").status == 400
end

@testset "client input is not logged as a server error" begin
    # A rejected request must not emit an @error/backtrace: under a spray of malformed
    # URLs the old behavior wrote one stack trace per request.
    # `Base.CoreLogging.Error` rather than `Logging.Error`: Logging is not a test dep.
    # Do NOT add `match_mode=:any` here: with zero patterns it reduces to `all(())`, which
    # is vacuously true and would pass even with an @error inside. The default `:all` mode
    # requires `length(logs) == length(patterns) == 0`, which is the actual assertion.
    @test_logs min_level=Base.CoreLogging.Error begin
        @test get_("/api/items/abc").status == 400
        @test get_("/api/search?q=x").status == 400
    end

    # Negative control: a genuine handler fault is still a 500 and still logs at :error.
    @test_logs (:error,) match_mode=:any begin
        @test get_("/api/boom").status == 500
    end
end

end

@testitem "Middleware may read path params before the router runs (#38)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App, internalrequest
using Nitro.Core.Routing: urlpatterns

# Regression for the per-request caches. `HTTP.getparams` reads a context slot the ROUTER
# fills, but middleware -- global, per-route and guards alike -- runs before the router. Two
# distinct caches had to be taught that:
#
#   * `pathparams` must not memoize the pre-router `nothing`, or the path binder indexes into
#     it and every parameterized route 500s.
#   * `request_input` must not memoize a merge performed before the params existed, or every
#     later reader gets an input map with the path params silently missing.
#
# The route echoes BOTH maps, so the assertions observe what the handler actually sees rather
# than only that the request survived: a handler binding `id::Int` goes through the path
# binder, never through `payload(req)`, so asserting on the bound value alone would pass even
# with `payload(req)` poisoned.
ctx = App()
urlpatterns(ctx, "", Nitro.RouteDefinition[
    Nitro.path("/items/<int:id>", function (req, id::Int)
        Res.json(Dict("id" => id, "params" => getparams(req), "input" => payload(req)))
    end, method="GET"),
])

expected = Dict("id" => 42,
                "params" => Dict("id" => "42"),
                "input" => Dict("id" => "42"))

reads_params(handler) = function (req::HTTP.Request)
    @test getparams(req) === nothing        # pre-router: genuinely not populated yet
    handler(req)
end

reads_input(handler) = function (req::HTTP.Request)
    _ = payload(req)                       # merges path params -- so it touches them too
    handler(req)
end

reads_payload(handler) = function (req::HTTP.Request)
    _ = Nitro.payload(req)              # the public spelling of the same read
    handler(req)
end

roundtrip(mw) = Nitro.json(internalrequest(ctx, HTTP.Request("GET", "/items/42"); middleware=mw))

@testset "no middleware" begin
    @test roundtrip(Function[]) == expected
end

@testset "middleware reading getparams(req) does not brick the route" begin
    # Pre-fix: `pathparams` cached the `nothing`, the binder did `nothing["id"]`, 500.
    @test roundtrip([reads_params]) == expected
end

@testset "middleware reading payload(req) keeps path params in the handler's input" begin
    # Pre-fix: 200, but `input` came back `{}` -- silently wrong rather than loud.
    @test roundtrip([reads_input]) == expected
end

@testset "the same holds through the public payload(req)" begin
    @test roundtrip([reads_payload]) == expected
end
end

@testitem "HEAD is auto-routed from GET (#277)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App, Service, internalrequest, DeclaredMethodHandler
using Nitro.Core.Routing: urlpatterns

# In-process and a local `App` per case: routing and middleware keying are what change here, and
# `internalrequest` runs the same `compose` a server does. The wire half (empty body, the GET's
# Content-Type and Content-Length) is in "Response builders on the wire", test/response_tests.jl.

head(ctx, target) = internalrequest(ctx, HTTP.Request("HEAD", target))
leaf(ctx, method, target) = first(Nitro.Core.RouterHOF._gethandler(ctx.service.router, HTTP.Request(method, target)))
# The auto-HEAD leaf keys its middleware on the GET route's (#282 generalized it). An explicit HEAD
# route's leaf is registered bare.
is_auto_head(h) = h isa DeclaredMethodHandler && h.method == "GET"

seen_method(req::HTTP.Request) = HTTP.Response(200, ["X-Seen-Method" => req.method], "get body")
explicit_head(req::HTTP.Request) = Res.status(299)
deny = handle -> (req -> HTTP.Response(403))
tag(value) = handle -> (req -> Nitro.Core.Util.add_response_headers(handle(req), "X-Tag" => value))

@testset "a GET-only route answers HEAD through its GET handler" begin
    ctx = App()
    urlpatterns(ctx, "", path("/g", seen_method), path("/v/<int:id>", (req::HTTP.Request, id::Int) -> Res.json(Dict("id" => id))))
    r = head(ctx, "/g")
    @test r.status == 200
    @test HTTP.header(r, "X-Seen-Method") == "HEAD"
    @test head(ctx, "/v/7").status == 200
    @test is_auto_head(leaf(ctx, "HEAD", "/g"))
    # HEAD only. Every other method on a GET route is refused as before.
    @test internalrequest(ctx, HTTP.Request("POST", "/g")).status == 405
end

@testset "an explicit HEAD route wins, in either order, and neither order warns" begin
    ctx = App()
    # `@test_logs` with no patterns asserts that NOTHING at or above Warn was logged. HTTP.jl
    # warns on every leaf replacement, and HEAD-after-GET replaces the auto leaf.
    @test_logs min_level = Base.CoreLogging.Warn urlpatterns(ctx, "",
        path("/before", explicit_head; method = "HEAD"),
        path("/before", seen_method),
        path("/after",  seen_method),
        path("/after",  explicit_head; method = "HEAD"),
        path("/both",   seen_method; methods = ["GET", "HEAD"]),
    )
    @test head(ctx, "/before").status == 299
    @test head(ctx, "/after").status == 299
    @test HTTP.header(head(ctx, "/both"), "X-Seen-Method") == "HEAD"
    @test !(leaf(ctx, "HEAD", "/both") isa DeclaredMethodHandler)
end

@testset "precedence is per route shape, as HTTP.jl's tree stores it" begin
    # `/s/{id}` and `/s/{x}` are one leaf in the tree, whatever the variable is called.
    ctx = App()
    explicit_x(req::HTTP.Request, x::Int) = Res.status(299)
    @test_logs min_level = Base.CoreLogging.Warn urlpatterns(ctx, "",
        path("/s1/<int:x>",  explicit_x; method = "HEAD"),
        path("/s1/<int:id>", (req::HTTP.Request, id::Int) -> Res.json(Dict("id" => id))),
        path("/s2/<int:id>", (req::HTTP.Request, id::Int) -> Res.json(Dict("id" => id))),
        path("/s2/<int:x>",  explicit_x; method = "HEAD"),
    )
    @test head(ctx, "/s1/1").status == 299
    @test head(ctx, "/s2/1").status == 299
end

@testset "two explicit HEAD routes on one shape still warn" begin
    ctx = App()
    @test_logs (:warn, r"replacing existing registered route") urlpatterns(ctx, "",
        path("/dup", explicit_head; method = "HEAD"),
        path("/dup", explicit_head; method = "HEAD"),
    )
end

@testset "STREAM and WEBSOCKET routes get no HEAD" begin
    ctx = App()
    urlpatterns(ctx, "",
        path("/stream", (stream::HTTP.Stream) -> nothing; method = "STREAM"),
        path("/ws", (ws::HTTP.WebSockets.WebSocket) -> nothing; method = "WEBSOCKET"),
    )
    @test leaf(ctx, "GET", "/stream") isa Function
    @test leaf(ctx, "HEAD", "/stream") === missing
    @test leaf(ctx, "HEAD", "/ws") === missing
    # And a GET that does not ask to upgrade is a 426, not the handler's old `200 "false"` (#384).
    @test internalrequest(ctx, HTTP.Request("GET", "/ws")).status == 426

    # Re-registering a GET path as STREAM or WEBSOCKET (Revise, a re-run `urlpatterns`) replaces
    # the GET leaf. The auto-HEAD it left behind must not keep serving the old GET handler.
    for (method, handler) in (("STREAM", (stream::HTTP.Stream) -> nothing),
                              ("WEBSOCKET", (ws::HTTP.WebSockets.WebSocket) -> nothing))
        ctx = App()
        urlpatterns(ctx, "", path("/swap", seen_method))
        @test head(ctx, "/swap").status == 200
        urlpatterns(ctx, "", path("/swap", handler; method = method))
        @test head(ctx, "/swap").status == 405
        # ... and a GET registered there again gets its auto-HEAD back.
        urlpatterns(ctx, "", path("/swap", seen_method))
        @test head(ctx, "/swap").status == 200
    end
end

@testset "a method=\"*\" route registered after the GET no longer receives its HEAD" begin
    # HTTP.jl gives a HEAD to the first leaf that accepts it, and the auto-HEAD now sits before a
    # later `"*"` leaf. The GET route answers the HEAD; every other method still reaches `"*"`.
    ctx = App()
    urlpatterns(ctx, "",
        path("/any", seen_method),
        path("/any", (req::HTTP.Request) -> Res.status(298); method = "*"),
    )
    @test HTTP.header(head(ctx, "/any"), "X-Seen-Method") == "HEAD"
    @test internalrequest(ctx, HTTP.Request("PUT", "/any")).status == 298
end

@testset "a router other than Nitro's own does not fit in a Service (#625)" begin
    # HTTP.jl-level middleware used to need its own handling here: `register!` wrapped every leaf
    # in it, which hid the auto-HEAD's `DeclaredMethodHandler` and with it the GET route's guards.
    # A `Service` now holds only the concrete `NitroRouter`, which carries none, so such a router
    # cannot be registered on at all.
    @test_throws MethodError Service(router = HTTP.Router(HTTP.Handlers.default404,
                                                          HTTP.Handlers.default405, h -> (req -> h(req))))
    @test_throws MethodError Service(router = HTTP.Router())
    @test Service().router isa Nitro.Types.NitroRouter
    @test isconcretetype(fieldtype(Service, :router))
end

@testset "route middleware on the GET route gates its HEAD" begin
    # The auto-HEAD keys its middleware on `GET|path`. Keyed on `HEAD|path` it would find none,
    # and a guarded GET route would answer an unguarded HEAD.
    ctx = App()
    urlpatterns(ctx, "", path("/guarded", seen_method; middleware = [deny]))
    @test internalrequest(ctx, HTTP.Request("GET", "/guarded")).status == 403
    @test head(ctx, "/guarded").status == 403
end

@testset "HEAD follows a re-published GET middleware, and an explicit HEAD drops it" begin
    ctx = App()
    urlpatterns(ctx, "", path("/r", seen_method; middleware = [tag("one")]))
    @test HTTP.header(head(ctx, "/r"), "X-Tag") == "one"        # warms the cached chain

    # Re-registering the GET (what Revise does) re-publishes `GET|/r` and invalidates its cached
    # chain. The auto-HEAD shares that key, so it must see the new middleware too.
    urlpatterns(ctx, "", path("/r", seen_method; middleware = [tag("two")]))
    @test HTTP.header(head(ctx, "/r"), "X-Tag") == "two"

    # An explicit HEAD with no middleware of its own replaces the auto leaf. It must not keep
    # the GET route's middleware, from the table or from the chain the HEADs above cached.
    urlpatterns(ctx, "", path("/r", explicit_head; method = "HEAD"))
    r = head(ctx, "/r")
    @test r.status == 299
    @test !HTTP.hasheader(r, "X-Tag")
end
end

@testitem "A 405 carries Allow (#281)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App, Service, internalrequest, RetiredHeadHandler
using Nitro.Core.Routing: urlpatterns

# In-process and a local `App` per case. The wire half is in "Response builders on the wire",
# test/response_tests.jl.

send(ctx, method, target) = internalrequest(ctx, HTTP.Request(method, target))
allow(r) = HTTP.header(r, "Allow", nothing)
leaf(ctx, method, target) = first(Nitro.Core.RouterHOF._gethandler(ctx.service.router, HTTP.Request(method, target)))

ok(req::HTTP.Request) = Res.status(200)
ok_name(req::HTTP.Request, name::String) = Res.status(200)
passthrough = handle -> (req -> handle(req))

@testset "Allow lists the path's methods, with the auto-HEAD and without OPTIONS" begin
    ctx = App()
    urlpatterns(ctx, "", path("/items", ok; methods = ["GET", "POST"]))
    r = send(ctx, "DELETE", "/items")
    @test r.status == 405
    @test allow(r) == "GET, HEAD, POST"
    # The query string is not part of the path the tree is walked with.
    @test allow(send(ctx, "PUT", "/items?x=1")) == "GET, HEAD, POST"
    # The methods that are allowed still answer.
    @test send(ctx, "GET", "/items").status == 200
    @test send(ctx, "HEAD", "/items").status == 200
end

@testset "the same Allow when per-route middleware sends the request through compose" begin
    # With a non-empty middleware table, `compose` runs `gethandler` first and the 405 reaches
    # the router terminal through its unmatched branch.
    ctx = App()
    urlpatterns(ctx, "", path("/items", ok; methods = ["GET", "POST"], middleware = [passthrough]))
    r = send(ctx, "DELETE", "/items")
    @test r.status == 405
    @test allow(r) == "GET, HEAD, POST"
end

@testset "OPTIONS, an explicit HEAD and a custom method are listed when registered" begin
    ctx = App()
    urlpatterns(ctx, "",
        path("/o", ok; methods = ["POST", "OPTIONS"]),
        path("/h", ok; method = "HEAD"),
        path("/dav", ok; method = "PROPFIND"),
    )
    @test allow(send(ctx, "GET", "/o")) == "OPTIONS, POST"
    @test allow(send(ctx, "GET", "/h")) == "HEAD"
    @test allow(send(ctx, "GET", "/dav")) == "PROPFIND"
end

@testset "a STREAM route lists GET and POST, and no HEAD" begin
    ctx = App()
    urlpatterns(ctx, "", path("/stream", (stream::HTTP.Stream) -> nothing; method = "STREAM"))
    r = send(ctx, "PUT", "/stream")
    @test r.status == 405
    @test allow(r) == "GET, POST"
end

@testset "a retired auto-HEAD answers 405 with Allow, and is not in it" begin
    # A STREAM route replacing a GET leaves a HEAD leaf behind that refuses HEAD (#277). The router
    # resolves HEAD to that leaf, so HEAD must be left out of the list by hand.
    ctx = App()
    urlpatterns(ctx, "", path("/swap", ok))
    urlpatterns(ctx, "", path("/swap", (stream::HTTP.Stream) -> nothing; method = "STREAM"))
    @test leaf(ctx, "HEAD", "/swap") isa RetiredHeadHandler
    r = send(ctx, "HEAD", "/swap")
    @test r.status == 405
    @test allow(r) == "GET, POST"
    @test allow(send(ctx, "PUT", "/swap")) == "GET, POST"
end

@testset "a path matched by an exact and a variable route lists both" begin
    ctx = App()
    urlpatterns(ctx, "",
        path("/u/me", ok),
        path("/u/<str:name>", ok_name; method = "DELETE"),
    )
    # Each method goes to the first route that has it, so both routes' methods are allowed.
    @test send(ctx, "DELETE", "/u/me").status == 200
    @test allow(send(ctx, "PUT", "/u/me")) == "DELETE, GET, HEAD"
    @test allow(send(ctx, "PUT", "/u/other")) == "DELETE"
end

@testset "a method mismatch HTTP.jl reports as a miss is a 405, not a 404" begin
    ctx = App()
    urlpatterns(ctx, "",
        path("/users/me", ok),
        path("/users/<str:name>/posts", ok_name),
    )
    # HTTP.jl's `match` overwrites its `anymissing` flag per branch: the exact `/users/me` node
    # has GET, and the variable node tried after it has no leaf at this depth, so upstream
    # reports a miss. If this starts failing, upstream has fixed it and the re-check in
    # `_route_unresolved` is no longer needed.
    @test leaf(ctx, "POST", "/users/me") === nothing
    r = send(ctx, "POST", "/users/me")
    @test r.status == 405
    @test allow(r) == "GET, HEAD"

    # The same through `compose`: it sees upstream's `nothing` and takes its unmatched branch, which
    # must still reach the router terminal rather than answer 404 itself.
    ctx = App()
    urlpatterns(ctx, "",
        path("/users/me", ok; middleware = [passthrough]),
        path("/users/<str:name>/posts", ok_name),
    )
    r = send(ctx, "POST", "/users/me")
    @test r.status == 405
    @test allow(r) == "GET, HEAD"
end

@testset "a true miss is still a 404 with no Allow" begin
    ctx = App()
    urlpatterns(ctx, "", path("/users/<str:name>/posts", ok_name))
    for target in ("/nowhere", "/users", "/users/x", "/users/x/posts/extra")
        r = send(ctx, "GET", target)
        @test r.status == 404
        @test !HTTP.hasheader(r, "Allow")
    end
end

@testset "a custom method_not_allowed gets Allow unless it set its own, and is never mutated" begin
    shared = HTTP.Response(405, "custom 405")
    ctx = App(method_not_allowed = shared)
    urlpatterns(ctx, "", path("/c", ok))
    # Twice: the value answers every 405, so the second must look exactly like the first.
    for _ in 1:2
        r = send(ctx, "POST", "/c")
        @test r.status == 405
        @test text(r) == "custom 405"
        @test allow(r) == "GET, HEAD"
        # A new response, not the app's own object with a header appended.
        @test r !== shared
    end
    @test !HTTP.hasheader(shared, "Allow")

    own_allow = HTTP.Response(418, ["Allow" => "BREW"])
    ctx = App(method_not_allowed = own_allow)
    urlpatterns(ctx, "", path("/c", ok))
    r = send(ctx, "POST", "/c")
    @test r.status == 418
    @test [v for (k, v) in r.headers if k == "Allow"] == ["BREW"]
    # Kept as it is, and the value itself is unchanged. On the wire the transport hands HTTP.jl a
    # copy of it (#628, the socket item below).
    @test own_allow.headers == ["Allow" => "BREW"]
end

@testset "a retired auto-HEAD answers with the app's own method_not_allowed" begin
    ctx = App(method_not_allowed = HTTP.Response(405, "custom 405"))
    urlpatterns(ctx, "", path("/swap", ok))
    urlpatterns(ctx, "", path("/swap", (stream::HTTP.Stream) -> nothing; method = "STREAM"))
    @test leaf(ctx, "HEAD", "/swap") isa RetiredHeadHandler
    r = send(ctx, "HEAD", "/swap")
    @test r.status == 405
    @test text(r) == "custom 405"
    @test allow(r) == "GET, POST"
end

@testset "a custom not_found answers every true miss, and the defaults are bare (#625)" begin
    shared = HTTP.Response(404, "custom 404")
    ctx = App(not_found = shared)
    urlpatterns(ctx, "", path("/users/<str:name>/posts", ok_name; middleware = [passthrough]))
    # Both pipeline paths: a target `compose` resolves (a miss under per-route middleware) and
    # one it does not reach a leaf for at all.
    for target in ("/nowhere", "/users/x", "/users/x/posts/extra")
        r = send(ctx, "GET", target)
        @test r.status == 404
        @test text(r) == "custom 404"
        @test !HTTP.hasheader(r, "Allow")
    end
    @test isempty(shared.headers)

    # The defaults are what the router used to answer: a bare 404 and a 405 with Allow only.
    ctx = App()
    urlpatterns(ctx, "", path("/c", ok))
    @test send(ctx, "GET", "/nowhere").status == 404
    @test isempty(text(send(ctx, "GET", "/nowhere")))
    r = send(ctx, "POST", "/c")
    @test r.status == 405
    @test isempty(text(r))
    @test allow(r) == "GET, HEAD"
end

@testset "the miss values hold only resendable bodies, and the fields say so (#625)" begin
    MissResponse = Nitro.Core.Types.MissResponse
    # A small Union of concrete types, never the `HTTP.Response` UnionAll: the miss path must stay
    # resolvable for `juliac --trim`.
    @test fieldtype(App, :not_found) === MissResponse
    @test fieldtype(App, :method_not_allowed) === MissResponse
    @test fieldtype(Nitro.Core.Types.MissResponses, :not_found) === MissResponse
    @test fieldtype(Nitro.Core.Types.MissResponses, :method_not_allowed) === MissResponse
    @test all(isconcretetype, Base.uniontypes(MissResponse))

    # A cursor body is drained by the first miss that shares it, so it is refused, not buffered.
    # The rest are not responses at all; each refusal names the keyword it came through.
    refused = (HTTP.Response(404, HTTP.BytesBody(Vector{UInt8}("gone"))), nothing,
               Dict("error" => "not found"))
    for value in refused, keyword in (:not_found, :method_not_allowed)
        err = try
            App(; keyword => value)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("App($keyword = …)", err.msg)
        @test occursin("Vector{UInt8}", err.msg)
    end

    # The buffered kinds are kept as they are; another string or byte vector is copied into one.
    nf = Res.send(Vector{UInt8}("bytes 404"); status = 404)
    @test App(not_found = nf).not_found === nf
    viewed = HTTP.Response(404, view(Vector{UInt8}("xx view 404"), 4:11))
    ctx = App(not_found = viewed)
    @test ctx.not_found isa HTTP.Response{Vector{UInt8}}
    @test ctx.not_found.content_length == 8
    urlpatterns(ctx, "", path("/c", ok))
    @test text(send(ctx, "GET", "/nowhere")) == "view 404"
end
end

@testitem "A custom not_found/method_not_allowed on the wire is never handed to HTTP.jl itself (#625)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
import Nitro: App

# The transport sets `resp.request = req` on the response it hands HTTP.jl, and HTTP.jl writes
# `.close` on it in place (src/core/transport.jl). The app's miss values answer every miss, so
# serving the value itself would leave the last missed request reachable from the next miss and
# could leave `close` set for good. The transport therefore hands HTTP.jl a copy (#628; each miss
# copied the value itself under #625); the values must come out of any number of misses exactly as
# they went in. Only a real socket goes through the transport.
# One of each buffered body kind: every miss shares the body, so each must still send all of it
# the second time round, against the same Content-Length, or the keep-alive connection desyncs.
nf  = Res.json(Dict("error" => "not found"); status = 404)
mna = Res.send(Vector{UInt8}("custom 405"); status = 405)
@test nf isa HTTP.Response{String}
@test mna isa HTTP.Response{Vector{UInt8}}
ctx = App(not_found = nf, method_not_allowed = mna)
@test ctx.not_found === nf && ctx.method_not_allowed === mna
Nitro.Core.Routing.urlpatterns(ctx, "", Nitro.RouteDefinition[
    path("/only-get", (req::HTTP.Request) -> Res.send("ok")),
])
mktempdir() do dir
    write(joinpath(dir, "a.txt"), "a")
    Nitro.staticfiles(ctx, dir, "files")

    port = get_free_port()
    Nitro.Core.serve(ctx; host = HOST, port = port, async = true,
                     show_banner = false, show_errors = false, access_log = nothing)
    @test timedwait(() -> Base.isopen(ctx.service), 10.0) === :ok
    try
        url(p) = "http://$HOST:$port$p"
        for _ in 1:2   # twice, on the client's pooled keep-alive connection
            r = HTTP.get(url("/nowhere"); status_exception = false,
                         headers = ["Authorization" => "Bearer secret-token"])
            @test r.status == 404
            @test String(r.body) == """{"error":"not found"}"""
            @test HTTP.header(r, "Content-Length") == string(sizeof(nf.body))
            r = HTTP.get(url("/files/nope.txt"); status_exception = false)
            @test r.status == 404
            @test String(r.body) == """{"error":"not found"}"""
            @test HTTP.header(r, "Content-Length") == string(sizeof(nf.body))
            r = HTTP.post(url("/only-get"); status_exception = false)
            @test r.status == 405
            @test String(r.body) == "custom 405"
            @test HTTP.header(r, "Content-Length") == string(sizeof(mna.body))
            @test HTTP.header(r, "Allow") == "GET, HEAD"
            r = HTTP.request("HEAD", url("/nowhere"); status_exception = false)
            @test r.status == 404
            @test isempty(r.body)
        end
        for value in (nf, mna)
            @test value.request === nothing
            @test !value.close
            @test !HTTP.hasheader(value, "Allow")
        end
    finally
        Nitro.Core.terminate(ctx)
    end
end
end

@testitem "An absolute-form target with a malformed authority is not a 500 (#326)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Query
using Nitro.Core.Types: _target_query
using Nitro.Core.Util: _target_path

# HTTP.jl routes `GET http://h:abc/items?a=1` as `/items` -- the router never parses the
# authority -- but `HTTP.URI` rejects the port "abc". Nitro read the query and the mount path
# through `HTTP.URI`, so every route with a query parameter, `Query{T}`, `getquery`, `payload`,
# and every static mount answered a 500 with a logged backtrace (~1.7 KB of log per request).
@testset "the target helpers never parse the authority" begin
    @test _target_query("/items?a=1&b=2") == "a=1&b=2"
    @test _target_query("http://h:abc/items?a=1#frag") == "a=1"
    @test _target_query("/items") == ""
    @test _target_query("/items#x?y") == ""
    @test _target_path("http://h:abc/static/a.txt?v=1") == "/static/a.txt"
    @test _target_path("http://h:abc") == "/"
    @test _target_path("/static/a.txt#top") == "/static/a.txt"
end

struct Filter
    a::Int
end
root = mktempdir()
write(joinpath(root, "a.txt"), "static-a")

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/items", (req, a::Int) -> string(a)),
    path("/typed", (req, f::Query{Filter}) -> string(f.payload.a)),
    path("/raw", req -> getquery(req)["a"]),
)
staticfiles(app, root, "static")
send(t) = internalrequest(app, HTTP.Request("GET", t))

for (target, expected) in (("http://h:abc/items?a=1", "1"),
                           ("http://h:abc/typed?a=2", "2"),
                           ("http://h:abc/raw?a=3", "3"))
    r = send(target)
    @test r.status == 200
    @test Nitro.text(r) == expected
end
r = send("http://h:abc/static/a.txt")
@test r.status == 200
@test Nitro.text(r) == "static-a"
end

@testitem "An exact route resolves without upstream's split and Params (#445)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App, internalrequest
using Nitro.Core.Routing: urlpatterns
using Nitro.Core.RouterHOF: _gethandler, EMPTY_PARAMS

# A table that mixes every kind of node `match` tries, in the orders that make precedence matter:
# an exact path beside a variable one, an exact path under a pattern-constrained variable, an
# exact path beside `**` and `*`, a `"*"` leaf, a non-ASCII segment, and #281's shape (an exact
# leaf with no POST, under a branch that only reaches `/posts`).
const TABLE = [
    ("GET", "/"), ("GET", "/a"), ("POST", "/a"), ("*", "/any"), ("GET", "/a/b"),
    ("GET", "/a/{x}"), ("PUT", "/a/{x}"), ("GET", "/a/{n:[0-9]+}/c"), ("GET", "/a/7/c"),
    ("DELETE", "/a/7/c"), ("GET", "/s/**"), ("GET", "/s/exact"), ("GET", "/u/me"),
    ("GET", "/u/{name}/posts"), ("GET", "/é/ü"), ("GET", "/w/*/z"), ("GET", "/w/k/z"),
    ("POST", "/w/k"),
    # Percent-encoded literal segments, which upstream stores decoded since HTTP 2.14 (#868).
    ("GET", "/p/a%252F"), ("GET", "/p/%61dmin"), ("GET", "/caf%C3%A9"),
]
const TARGETS = [
    "/", "*", "/a", "/a/", "//a", "/a//b", "/a/b", "/a/zz", "/a/7/c", "/a/8/c", "/a/x/c", "/any",
    "/any/", "/s/exact", "/s/x/y", "/s", "/u/me", "/u/bob/posts", "/u/me/posts", "/é/ü", "/é",
    "/w/k/z", "/w/q/z", "/w/k", "/nope", "/a?x=1", "/a/b?", "http://h/a", "/a#f", "/a/b/c/d",
    # Request segments that spell registration syntax: they must never match it as an exact child.
    "/w/*/z", "/s/**", "/a/{x}", "/a/{x",
    # Malformed UTF-8: the walk slices at '/' bytes, so it must not throw where upstream does not.
    "/a/\xff", "/\xc3/b", "/a/\xe2\x82", "/\x80",
    # Raw `%` in the target (#868): the walk compares raw bytes against decoded route segments,
    # so `/p/a%2F` would hit the route `/p/a%252F` (stored `a%2F`) that upstream does not match.
    "/p/a%2F", "/p/a%252F", "/p/admin", "/p/%61dmin", "/caf%C3%A9", "/café", "/p/%ZZ",
]
const METHODS = ["GET", "POST", "PUT", "DELETE", "HEAD", "PATCH", "FOO"]

# The table on Nitro's route tree, and on HTTP.jl's router as the oracle (#966), with the same
# handler object per route.
function table_router()
    hr, nr = HTTP.Router(), Nitro.Core.Types.nitro_router()
    for (m, p) in TABLE
        h = req -> (m, p)
        HTTP.register!(hr, m, p, h)
        Nitro.Core.Types.register_route!(nr, m, p, h)
    end
    return hr, nr
end

@testset "the same (handler, route, params) as upstream, for every method and target" begin
    hr, r = table_router()
    for t in TARGETS, m in METHODS
        req = HTTP.Request(m, t)
        want = HTTP.Handlers.gethandler(hr, req)
        got = _gethandler(r, req)
        @test (m, t, got[1] === want[1], got[2], got[3]) == (m, t, true, want[2], want[3])
    end
end

@testset "an exact leaf gets the shared empty Params; a variable leaf still gets its own" begin
    _, r = table_router()
    @test _gethandler(r, HTTP.Request("GET", "/a/b"))[3] === EMPTY_PARAMS
    @test _gethandler(r, HTTP.Request("GET", "/a/7/c"))[3] === EMPTY_PARAMS   # exact beats {n}
    p = _gethandler(r, HTTP.Request("GET", "/a/zz"))[3]
    @test p == Dict("x" => "zz")
    @test p !== EMPTY_PARAMS
end

@testset "through the pipeline: params, precedence, 405 + Allow, with and without compose" begin
    passthrough = handle -> (req -> handle(req))
    for mw in (nothing, [passthrough])   # `nothing`: compose's empty fast path; else compose resolves
        ctx = App()
        kw = mw === nothing ? (;) : (; middleware = mw)
        urlpatterns(ctx, "",
            path("/u/me", req -> "me"; method = "GET", kw...),
            path("/u/<str:name>/posts", (req, name::String) -> "posts:$name"; method = "GET", kw...),
            path("/u/<str:name>", (req, name::String) -> "user:$name"; method = "GET", kw...),
            path("/static", req -> string(haskey(req.context, :params)); method = "GET", kw...),
        )
        send(method, target) = internalrequest(ctx, HTTP.Request(method, target))
        @test Nitro.text(send("GET", "/u/me")) == "me"
        @test Nitro.text(send("GET", "/u/bob")) == "user:bob"
        @test Nitro.text(send("GET", "/u/bob/posts")) == "posts:bob"
        # A static route never puts `:params` on the request, so the shared Dict never escapes.
        @test Nitro.text(send("GET", "/static")) == "false"
        @test Nitro.text(send("GET", "/static?q=1")) == "false"
        r = send("POST", "/u/me")
        @test r.status == 405
        @test HTTP.header(r, "Allow") == "GET, HEAD"
        @test send("HEAD", "/u/me").status == 200
        @test send("GET", "/nope").status == 404
    end
    @test isempty(EMPTY_PARAMS)
end

# Measured against upstream on the same request rather than against a constant, so the bound
# tracks the HTTP.jl and Julia versions in use. Upstream pays a `Vector{SubString}` and a `Dict`.
# Each side is the minimum of 5 runs of 1000 calls (`allocs`, #511).
@testset "fewer allocations than upstream on an exact route, none extra on a variable one" begin
    hr, r = table_router()
    exact, variable = HTTP.Request("GET", "/a/b"), HTTP.Request("GET", "/a/zz")
    @testset let ours = allocs(() -> _gethandler(r, exact); calls = 1000),
                 upstream = allocs(() -> HTTP.Handlers.gethandler(hr, exact); calls = 1000)
        @test ours.count + 2 <= upstream.count
    end
    @testset let ours = allocs(() -> _gethandler(r, variable); calls = 1000),
                 upstream = allocs(() -> HTTP.Handlers.gethandler(hr, variable); calls = 1000)
        @test ours.count <= upstream.count + 0.5
    end
end
end

@testitem "A wide table of sibling routes is binary-searched, same answers as upstream (#559)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Random
using Nitro.Core.RouterHOF: _gethandler, _exact_child, EXACT_SCAN_MAX

# Siblings that sort close together byte by byte: shared prefixes, a prefix of another sibling,
# lengths 1 to 4, non-ASCII, and bytes >= 0x80 that are not valid UTF-8 on their own.
const SIBLINGS = unique(vcat(
    ["r$(lpad(i, 3, '0'))" for i in 1:300],
    ["r", "r0", "r00", "r1", "a", "ab", "abc", "b", "z", "Z", "é", "éa", "e", "f", "~", "-x",
     "\xff", "\xffa", "\xc3"],
))
const PROBES = vcat(SIBLINGS, ["r301", "r0000", "", "rr", "é\xff", "aa", "ac", "A", "zz"])

# The siblings on Nitro's route tree, and on HTTP.jl's router as the oracle (#966).
function wide_router(order)
    hr, nr = HTTP.Router(), Nitro.Core.Types.nitro_router()
    for s in order
        h, hid = req -> s, req -> "$s/{id}"
        HTTP.register!(hr, "GET", "/api/$s", h)
        HTTP.register!(hr, "GET", "/api/$s/{id}", hid)
        Nitro.Core.Types.register_route!(nr, "GET", "/api/$s", h)
        Nitro.Core.Types.register_route!(nr, "GET", "/api/$s/{id}", hid)
    end
    return hr, nr
end

@testset "every sibling and every near miss resolves as upstream resolves it" begin
    # Registration order must not matter: the tree sorts on insert.
    for order in (SIBLINGS, reverse(SIBLINGS), shuffle(Random.Xoshiro(559), SIBLINGS))
        hr, r = wide_router(order)
        for s in PROBES, tail in ("", "/42"), m in ("GET", "POST")
            req = HTTP.Request(m, "/api/$s$tail")
            want = HTTP.Handlers.gethandler(hr, req)
            got = _gethandler(r, req)
            @test (s, tail, m, got[1] === want[1], got[2], got[3]) == (s, tail, m, true, want[2], want[3])
        end
    end
end

@testset "the search finds every sibling itself, not by falling back" begin
    # Every width either side of the scan/search switch, and the wide table.
    for n in vcat(0:(EXACT_SCAN_MAX + 3), length(SIBLINGS))
        held = SIBLINGS[1:n]
        api = n == 0 ? Nitro.Core.Types.RouteNode[] : only(last(wide_router(held)).routes.exact).exact
        for s in PROBES
            child = _exact_child(api, SubString(s))
            @test (n, s, child === nothing ? nothing : child.segment) ==
                  (n, s, s in held ? s : nothing)
        end
    end
end

# The order is Nitro's own since #966: the tree inserts each exact child at its sorted place, so
# the search relies on no upstream invariant. Registration order cannot break it.
@testset "the exact children are sorted whatever the registration order" begin
    for order in (SIBLINGS, reverse(SIBLINGS), shuffle(Random.Xoshiro(1), SIBLINGS))
        api = only(last(wide_router(order)).routes.exact)
        @test issorted(api.exact; by = n -> codeunits(n.segment::String))
    end
end
end

@testitem "Path params with nothing to decode reuse the router's map (#558)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App, internalrequest
using Nitro.Core.Routing: urlpatterns

# The handler hands back the request the router populated, so the accessor is measured on the
# exact `:params` a served request carries.
captured = Ref{Any}(nothing)
ctx = App()
urlpatterns(ctx, "", Nitro.RouteDefinition[
    Nitro.path("/a/<int:x>/<str:y>", function (req, x::Int, y::String)
        captured[] = req
        Res.json(Dict("x" => x, "y" => y))
    end, method = "GET"),
])
function routed(target)
    captured[] = nothing
    res = internalrequest(ctx, HTTP.Request("GET", target))
    @test res.status == 200
    return captured[]::HTTP.Request
end

plain = routed("/a/1/hello")
escaped = routed("/a/1/h%20i")

# A value with no `%` decodes to itself, so the decoded map is the router's own, not a second
# `Dict` filled pair by pair. The escaped request is the positive control: it still copies.
@test getparams(plain) == Dict("x" => "1", "y" => "hello")
@test getparams(plain) === HTTP.getparams(plain)
@test getparams(escaped) == Dict("x" => "1", "y" => "h i")
@test getparams(escaped) !== HTTP.getparams(escaped)
@test allocs(() -> Nitro.Types._pathparams_uncached(escaped)).count >= 3
@test allocs(() -> Nitro.Types._pathparams_uncached(plain)).count == 0

# Reusing the map must not admit what the copy refused: a raw byte >= 0x80 is not an escape,
# so it never reached `unescapeuri`, and it is still invalid UTF-8.
raw8 = HTTP.Request("GET", "/raw/x")
raw8.context[:params] = Dict("v" => "caf\xe9")
@test_throws "Invalid UTF-8 in path parameter 'v'" getparams(raw8)

# An empty map is never handed out as the live handle: an exact route's params are the shared
# `EMPTY_PARAMS`, and an app writing into it would write into every later request.
exact = HTTP.Request("GET", "/raw/x")
exact.context[:params] = Nitro.Core.RouterHOF.EMPTY_PARAMS
@test isempty(getparams(exact))
@test getparams(exact) !== Nitro.Core.RouterHOF.EMPTY_PARAMS
end

@testitem "The path-parameter decode makes no dynamic call" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

# `HTTP.getparams` reads a `Dict{Symbol,Any}`, so before its result was narrowed to the router's
# `Params`, every use of the map in `_pathparams_uncached` was a dynamic call: the
# loop, the decode, the UTF-8 check, the store (docs/design/juliac-trim.md §3.5). The return
# type was already concrete then (the accessor annotates it), so the pin is on the calls: in the
# optimized code no `:call` is left whose callee is not a builtin. A resolved call is an `:invoke`
# or inlined (`dynamic_calls`, test/setup_tests.jl).
T = Nitro.Types
for R in (HTTP.Request{HTTP.EmptyBody}, HTTP.Request{HTTP.BytesBody{Vector{UInt8}}})
    @test isempty(dynamic_calls(T._pathparams_uncached, (R,)))
    @test isempty(dynamic_calls(T.pathparams, (R,)))
    @test only(Base.return_types(T._pathparams_uncached, (R,))) == Union{Nothing, Dict{String,String}}
end
@test only(Base.return_types(T.pathparams, (T.LazyRequest,))) == Union{Nothing, Dict{String,String}}

# A map an application put at `:params` itself, of another type, is still decoded as before, through
# the out-of-line fallback, with the same refusals.
foreign = HTTP.Request("GET", "/x")
foreign.context[:params] = Dict{String,Any}("v" => "a%20b")
@test getparams(foreign) == Dict("v" => "a b")
bad = HTTP.Request("GET", "/x")
bad.context[:params] = Dict{String,Any}("v" => "%ZZ")
@test_throws "Malformed percent-encoding in path parameter 'v'" getparams(bad)
end
