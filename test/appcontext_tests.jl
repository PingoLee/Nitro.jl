@testitem "App context" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

port = get_free_port()
localhost = "http://$HOST:$port"

struct Person
    name::String
    age::Int
end

urlpatterns("",
    path("/test", function(req) return "Hello World" end, method="GET"),
    path("/injected", function(req, ctx::Context{Person}) return Res.json(ctx.payload) end, method="GET"),
    path("/getcontext", function(req) return Res.json(getcontext(req)) end, method="GET"),
    path("/getcontext-typed", function(req) return Res.json(getcontext(req, Person)) end, method="GET"),
    path("/kwarg-only", function(req; context) return Res.json(context) end, method="GET"),
    path("/both-kwargs", function(; request::Request, context::Person) return Res.json(context) end, method="GET"),
    # No positional argument at all, reaching the app context through the `context` kwarg.
    # This is `no_args && has_ctx_kwarg && !has_req_kwarg` in `select_handler` — a distinct
    # dispatch branch from `/kwarg-only` (which takes `req`) and `/both-kwargs`. It used to
    # call the global `context()`, removed in #31.
    path("/method-only", function(; context) return Res.json(context) end, method="GET"),
)

serve(port=port, host=HOST, async=true, show_errors=false, show_banner=false, access_log=nothing)

@testset "null context tests" begin 
    try
        response = HTTP.get("$localhost/injected")
    catch e
        @test e isa HTTP.Exception
        @test e.status == 500
    end

    # The `context` kwarg resolves to `getcontext(req)`, which is `nothing` when no context
    # was configured — so these two do NOT fail, they serve `null`. Asserted directly rather
    # than left in a `try`/`catch` that runs no assertion on the non-throwing path (#31).
    response = HTTP.get("$localhost/method-only")
    @test response.status == 200
    @test text(from_http(response)) == "null"

    response = HTTP.get("$localhost/kwarg-only")
    @test response.status == 200
    @test text(from_http(response)) == "null"
end

@testset "getcontext null context" begin
    # No context configured: getcontext(req) is nothing ...
    response = HTTP.get("$localhost/getcontext")
    @test response.status == 200
    @test text(from_http(response)) == "null"

    # ... and the typed accessor raises (→ 500)
    try
        HTTP.get("$localhost/getcontext-typed")
        @test false
    catch e
        @test e isa HTTP.Exception
        @test e.status == 500
    end
end

terminate()

person = Person("John", 25)

serve(port=port, host=HOST, async=true, show_errors=true, show_banner=false, access_log=nothing, context=person)

@testset "standard get requests" begin 
    response = HTTP.get("$localhost/test")
    @test response.status == 200
    @test text(from_http(response)) == "Hello World"
end

@testset "accessing injected context from a function handler" begin
    response = HTTP.get("$localhost/injected")
    @test response.status == 200
    @test json(from_http(response), Person) == person
end

@testset "getcontext(req) reaches the typed config without a Context param" begin
    response = HTTP.get("$localhost/getcontext")
    @test response.status == 200
    @test json(from_http(response), Person) == person

    response = HTTP.get("$localhost/getcontext-typed")
    @test response.status == 200
    @test json(from_http(response), Person) == person
end

@testset "accessing injected context from kwargs" begin 
    response = HTTP.get("$localhost/kwarg-only")
    @test response.status == 200
    @test json(from_http(response), Person) == person
end

@testset "accessing injected context from kwargs (both request and context)" begin 
    response = HTTP.get("$localhost/both-kwargs")
    @test response.status == 200
    @test json(from_http(response), Person) == person
end

@testset "context kwarg on a no-argument handler" begin
    response = HTTP.get("$localhost/method-only")
    @test response.status == 200
    @test json(from_http(response), Person) == person
end

terminate()

# The app context is seeded before the middleware pipeline, so getcontext(req)
# is available inside global/custom middleware — not only at handler dispatch.
function _ctx_probe(handler)
    return function(req::Request)
        resp = handler(req)
        cfg = getcontext(req)
        Nitro.setheader!(resp, "X-Ctx-Name" => cfg === nothing ? "none" : cfg.name)
        return resp
    end
end

serve(port=port, host=HOST, async=true, show_errors=false, show_banner=false,
      access_log=nothing, context=person, middleware=[_ctx_probe])

@testset "getcontext available inside middleware" begin
    response = HTTP.get("$localhost/test")
    @test response.status == 200
    @test HTTP.header(response, "X-Ctx-Name") == "John"
end

terminate()

end
@testitem "The pipeline's scope travels on the request (#444, #1073)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro.Core: _app_context_seed, _state
using Nitro.Core.Constants: RequestScope, DEFAULT_REQUEST_SCOPE, DEFAULT_MAX_FIELDS, NEVER_SHUTTING_DOWN,
    field_cap

app = App(mod = @__MODULE__)
app.service.max_fields[] = 7
seen = Ref{Any}(nothing)
urlpatterns(app, "",
    path("/scope", function(req)
        # A spawned task has no scope of its own: it reads the request it is handed.
        seen[] = fetch(Threads.@spawn (_state(req).scope.app, field_cap(req)))
        return "ok"
    end, method = "GET"),
)

@testset "inside a request: the serving app and ITS cap, from the request" begin
    @test internalrequest(app, Request("GET", "/scope")).status == 200
    @test seen[][1] === app
    @test seen[][2] == 7
end

@testset "a request no pipeline ran holds the defaults" begin
    req = Request("GET", "/")
    scope = _state(req).scope
    @test scope === DEFAULT_REQUEST_SCOPE
    @test scope.app === nothing
    @test field_cap(req) == DEFAULT_MAX_FIELDS
    @test scope.shutting_down === NEVER_SHUTTING_DOWN
    @test scope.app_context[] === missing
    @test getcontext(req) === nothing
end

@testset "a cap set after the pipeline is built is still seen" begin
    # `serve` writes `max_fields` once at startup; the scope shares the app's cell, not a copy.
    pipeline = _app_context_seed(app)((req::Request) -> field_cap(req))
    app.service.max_fields[] = 11
    @test pipeline(Request("GET", "/")) == 11
    app.service.max_fields[] = 7
end

# The seed layer stores ONE prebuilt scope per pipeline (#444), now on the request rather than in
# a `ScopedValue` (#1073): every request a pipeline runs carries the same object, by identity, and
# storing it allocates nothing. The `@with` it replaced cost five allocations a request (#1073's
# table), measured against a reference `@with` of the same key until then.
@testset "every request carries the pipeline's one scope, stored without an allocation" begin
    seed_layer = _app_context_seed(app)((req::Request) -> _state(req).scope)
    a, b = seed_layer(Request("GET", "/")), seed_layer(Request("GET", "/"))
    @test a === b
    @test a isa RequestScope && a.app === app && a.max_fields === app.service.max_fields &&
        a.max_json_fields === app.service.max_json_fields
    @test a.app_context === app.app_context
    # A second pipeline of the same app builds its own scope.
    @test _app_context_seed(app)((req::Request) -> _state(req).scope)(Request("GET", "/")) !== a
    # One fresh request per call, built outside the measurement; the minimum of 5 runs of 1000
    # calls (`allocs`, #511).
    reqs = [Request("GET", "/") for _ in 1:10_001]
    next = Ref(0)
    noop = _app_context_seed(app)((req::Request) -> nothing)
    @test allocs(() -> noop(reqs[next[] += 1]); calls = 1000, runs = 5).count == 0
end
end

@testitem "A nested pipeline: each request carries its own pipeline's scope (#1073)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro.Core: _state
using Nitro.Core.Constants: field_cap

inner = App(mod = @__MODULE__)
inner.service.max_fields[] = 5
urlpatterns(inner, "", path("/inner", req -> Res.json(Dict("cap" => field_cap(req),
                                                          "ctx" => getcontext(req)))))
outer = App(mod = @__MODULE__)
outer.service.max_fields[] = 9
outer.app_context[] = Nitro.Context("outer-ctx")
urlpatterns(outer, "",
    # A handler that makes an internal request of its own: a new request, another pipeline.
    path("/handler", function(req)
        r = json(internalrequest(inner, Request("GET", "/inner"); context = "inner-ctx"))
        return Res.json(Dict("inner" => r, "cap" => field_cap(req), "ctx" => getcontext(req)))
    end),
)
# A middleware that runs ANOTHER app's pipeline on its own request, then lets its chain go on:
# the outer chain must get its own scope back.
reenter = function(handler)
    return function(req)
        internalrequest(inner, req)
        return handler(req)
    end
end
urlpatterns(outer, "", path("/reenter", req -> Res.json(Dict("cap" => field_cap(req),
                                                            "ctx" => getcontext(req)));
                            middleware = [reenter]))
urlpatterns(inner, "", path("/reenter", req -> "inner"))

@testset "an internalrequest from a handler" begin
    r = json(internalrequest(outer, Request("GET", "/handler")))
    @test r["inner"]["cap"] == 5
    @test r["inner"]["ctx"] == "inner-ctx"
    @test r["cap"] == 9
    @test r["ctx"] == "outer-ctx"
end

@testset "a middleware that runs another pipeline on its own request" begin
    r = json(internalrequest(outer, Request("GET", "/reenter")))
    @test r["cap"] == 9
    @test r["ctx"] == "outer-ctx"
end

@testset "internalrequest puts back the scope a reused request had" begin
    req = Request("GET", "/inner")
    before = _state(req).scope
    @test internalrequest(inner, req).status == 200
    @test _state(req).scope === before
end
end

@testitem "The served pipeline holds the app-context cell, not the App (#993)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    # The outermost layer captured the whole `App` by value, though it reads only its context
    # cell, so every served request paid for the `App`'s size: two fields added to `App` (#989)
    # cost about 30 ns a request with the same compiled code. The layer holds the cell now.
    app = App()
    seed = Nitro.Core._app_context_seed(app)(identity)
    @test !(App in fieldtypes(typeof(seed)))
    # Since #1073 it holds the pipeline's scope, whose cell is the app's own.
    @test Nitro.Core.Constants.RequestScope in fieldtypes(typeof(seed))
    @test !(App in fieldtypes(typeof(Nitro.Core.setupmiddleware(app))))
    # Still the same cell `serve` writes: a context set after the pipeline is built is the one a
    # request through that pipeline sees.
    served = App()
    urlpatterns(served, "", path("/ctx", req -> Res.send(string(getcontext(req)))))
    pipeline = Nitro.Core.setupmiddleware(served)
    @test Nitro.text(pipeline(Nitro.Core.Request("GET", "/ctx"))) == "nothing"
    served.app_context[] = Nitro.Context(42)
    @test Nitro.text(pipeline(Nitro.Core.Request("GET", "/ctx"))) == "42"
end

@testitem "The app-context seed reads the context cell without a dynamic call" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    # `App.app_context` was declared `Ref{Any}`, which is abstract, so `ctx.app_context[]` was a
    # dynamic `getindex` on every request at both of its reads, `_app_context_seed` and
    # `internalrequest` (docs/design/juliac-trim.md §3.5). The field is now concrete.
    @test fieldtype(App, :app_context) === Base.RefValue{Any}
    @test isempty(dynamic_calls(app -> app.app_context[], (App,)))
    app = App()
    @test app.app_context[] === missing
end
