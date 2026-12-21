# `setcontext!` and `Nitro.test_request` (#1095): a request built for a handler's unit test, with
# the app context its pipeline would give it, through public API only.
#
# The trap these pin shut: a request's context lives in its pipeline's `RequestScope`, which every
# request of that pipeline shares and whose cell is the app's own. A writer that set that cell
# would change the context of every request of the app: the cross-tenant leak #31/#1073 removed
# from `internalrequest`. `setcontext!` gives the request a scope of its own instead.

@testitem "setcontext!: a handler reads the context, both forms (#1095)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro

    struct Cfg1095
        env::String
    end
    handler(req) = (getcontext(req), getcontext(req, Cfg1095).env)

    req = Request("GET", "/x")
    @test getcontext(req) === nothing
    cfg = Cfg1095("test")
    @test setcontext!(req, cfg) === cfg
    @test handler(req) == (cfg, "test")
    @test_throws TypeError getcontext(req, Int)

    # Set again: the last one wins, and a request no pipeline ran keeps the default field cap.
    setcontext!(req, Cfg1095("again"))
    @test getcontext(req, Cfg1095).env == "again"
    @test Nitro.Core.Constants.field_cap(req) == Nitro.Core.Constants.DEFAULT_MAX_FIELDS
end

@testitem "setcontext! changes this request only, never the shared scope (#1095)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    using Nitro.Core: _state, setupmiddleware

    app = App()
    app_cfg = "app-ctx"
    app.app_context[] = Nitro.Context(app_cfg)
    urlpatterns(app, "", path("/ctx", req -> Res.send(string(getcontext(req)))))
    pipeline = setupmiddleware(app)

    # Two requests the app's pipeline ran share its one scope, whose cell is the app's own.
    r1 = Request("GET", "/ctx"); r2 = Request("GET", "/ctx")
    @test Nitro.text(pipeline(r1)) == "app-ctx"
    @test Nitro.text(pipeline(r2)) == "app-ctx"
    shared = _state(r1).scope
    @test _state(r2).scope === shared
    @test shared.app_context === app.app_context
    cell_before = app.app_context
    value_before = app.app_context[]

    setcontext!(r1, "tenant-1")
    @test getcontext(r1) == "tenant-1"
    # The other request of the same app, the shared scope and the app's own cell are untouched.
    @test getcontext(r2) == "app-ctx"
    @test _state(r2).scope === shared
    @test shared.app_context[] === value_before
    @test app.app_context === cell_before
    @test app.app_context[] === value_before
    # r1 got a scope of its own: same app, field cap and shutdown signal, a new cell.
    own = _state(r1).scope
    @test own !== shared
    @test own.app === shared.app
    @test own.max_fields === shared.max_fields
    @test own.shutting_down === shared.shutting_down
    @test own.app_context !== shared.app_context

    # A request the pipeline serves afterwards still sees the app's context, and so does r1 once
    # a pipeline runs it again: the pipeline stores its own scope.
    @test Nitro.text(pipeline(Request("GET", "/ctx"))) == "app-ctx"
    @test Nitro.text(pipeline(r1)) == "app-ctx"
    @test _state(r1).scope === shared
    @test Nitro.text(internalrequest(app, Request("GET", "/ctx"))) == "app-ctx"
    @test app.app_context[] === value_before
end

@testitem "test_request builds the request the app's pipeline would (#1095)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    using Nitro.Core: _state
    using Sockets: IPv4

    struct Cfg1095b
        env::String
    end
    struct Item1095
        name::String
        quantity::Int
    end
    create_item(req) = (getjson(req)["name"], getcontext(req, Cfg1095b).env, getuser(req))
    typed_item(req, item::Json{Item1095}) = item.payload.quantity

    app = App()
    app.app_context[] = Nitro.Context(Cfg1095b("app"))

    # Without context or user: the app's context, its scope, no user, loopback address.
    req = Nitro.test_request(app, "GET", "/items")
    @test req isa Request
    @test req.method == "GET" && req.target == "/items"
    @test getcontext(req, Cfg1095b).env == "app"
    @test _state(req).scope.app === app
    @test _state(req).scope.app_context === app.app_context
    @test getuser(req) === nothing
    @test getip(req) == IPv4("127.0.0.1")
    @test getparams(req) === nothing   # no route matched: the router never ran

    # With headers, a body, a context and a user.
    body = """{"name":"widget","quantity":3}"""
    headers = ["Content-Type" => "application/json", "X-Trace" => "t-1"]
    user = Dict("sub" => "user-1")
    req = Nitro.test_request(app, "POST", "/items"; headers, body,
                             context = Cfg1095b("test"), user)
    @test create_item(req) == ("widget", "test", user)
    @test Nitro.header(req, "X-Trace") == "t-1"
    @test typed_item(req, Json(Item1095("widget", 3))) == 3
    # The per-request context left the app's alone.
    @test getcontext(Nitro.test_request(app, "GET", "/items"), Cfg1095b).env == "app"
    @test app.app_context[].payload.env == "app"

    # The headers and the body are copied: the caller's values cannot change the request.
    buf = Vector{UInt8}(body)
    req = Nitro.test_request(app, "POST", "/items"; headers, body = buf)
    fill!(buf, 0x20)
    @test getjson(req)["quantity"] == 3
    # Without a JSON Content-Type, `getjson` reads nothing, as for a served request.
    @test getjson(Nitro.test_request(app, "POST", "/items"; body)) === nothing

    # The app's field cap, as its pipeline would read it.
    capped = App()
    capped.service.max_fields[] = 2
    req = Nitro.test_request(capped, "POST", "/items"; headers,
                             body = """{"a":1,"b":2,"c":3}""")
    @test Nitro.Core.Constants.field_cap(req) == 2

    # An app with no context: `getcontext` reads `nothing`, as a served request would.
    @test getcontext(Nitro.test_request(App(), "GET", "/")) === nothing
end

@testitem "test_request refusals (#1095)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    app = App()
    @test_throws ArgumentError Nitro.test_request(app, "", "/x")
    @test_throws ArgumentError Nitro.test_request(app, "GET", "")
    @test_throws ArgumentError Nitro.test_request(app, "POST", "/x"; body = Dict("a" => 1))
    @test_throws ArgumentError Nitro.test_request(app, "POST", "/x"; body = 42)
    # Public, not exported.
    @test Base.ispublic(Nitro, :test_request)
    @test !Base.isexported(Nitro, :test_request)
    @test Base.isexported(Nitro, :setcontext!)
end

@testitem "The served path is untouched by setcontext! (#1095, nitro-core §7)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    using Nitro.Core: _app_context_seed, _request_scope
    # The outermost layer still stores one prebuilt scope per request, with no dynamic call, and
    # the scope is built by the one function `test_request` uses.
    app = App()
    seed = _app_context_seed(app)(identity)
    @test isempty(dynamic_calls(seed, (Request,)))
    @test Base.return_types(_request_scope, (App, Base.RefValue{Any})) ==
          [Nitro.Core.Constants.RequestScope]
    # The writer itself makes no dynamic call either.
    @test isempty(dynamic_calls(setcontext!, (Request, String)))
end
