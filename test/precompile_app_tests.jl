# `Nitro.precompile_app` (#1238): one function describes the server, `main` serves it and the workload
# compiles it. Its PormG half is in `test/extensions/pormg_offline_stores_tests.jl`.

@testitem "precompile_app compiles the server and the routes that build describes (#1238)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro

struct Cfg
    name::String
end
const SEEN = Any[]
audit(handle) = req -> handle(req)
unseen(req) = error("precompile_routes calls no handler")
function build(app, cfg, extra...)
    urlpatterns(app, "", path("/name", req -> (push!(SEEN, getcontext(req, Cfg).name); "ok"); method = "GET"),
                         path("/unseen", unseen; method = "GET"))
    return (; context = cfg, middleware = (audit,), port = 1)
end

@test Nitro.precompile_app(build, Cfg("a")) === true
@test isempty(SEEN)
# The very server `main` would serve: its loop is compiled, and nothing has served it.
P = typeof(Nitro.Core._pipeline_for(App(); middleware = (audit,)))
@test any(mi isa Core.MethodInstance && mi.specTypes.parameters[2] === Nitro.Core.H1Server{P} && isdefined(mi, :cache)
          for m in methods(Nitro.Core._h1_conn_loop) for mi in Base.specializations(m))

# A request runs with the context that `build` returned, and only the ones named run.
@test Nitro.precompile_app(build, Cfg("b"); requests = (Nitro.precompile_request("GET", "/name"),)) === true
@test SEEN == ["b"]
@test Nitro.precompile_app(build, Cfg("c"); routes = false) === true
# As a `do` block, which builds its own store.
@test Nitro.precompile_app(Cfg("d")) do app, cfg
    build(app, cfg, :store)
end
# A shape `precompile_server` does not compile.
@test Nitro.precompile_app(app -> (; revise = :lazy)) === false

@test Base.ispublic(Nitro, :precompile_app) && !Base.isexported(Nitro, :precompile_app)
end

@testitem "precompile_app: an error from build names its type and never a value (#1238)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro

thrown(f) = try f(); nothing catch e; sprint(showerror, e, catch_backtrace()) * join((sprint(showerror, x.exception) for x in current_exceptions()), "\n") end
text = thrown(() -> Nitro.precompile_app(app -> error("S3NT1NEL")))
@test occursin("`build` threw an exception of type ErrorException", text) && occursin("may not connect or read the environment", text)
@test !occursin("S3NT1NEL", text)
text = thrown(() -> Nitro.precompile_app(app -> ENV["S3NT1NEL_NOT_SET"]))
@test occursin("KeyError", text) && !occursin("S3NT1NEL", text)
@test occursin("must return the keywords of `serve`", thrown(() -> Nitro.precompile_app(app -> nothing)))
@test_throws InterruptException Nitro.precompile_app(app -> throw(InterruptException()))
# A keyword `serve` refuses is refused here too.
@test_throws ArgumentError Nitro.precompile_app(app -> (; no_such_keyword = 1))

# Nothing is done while a heap image is written, which is output that is not incremental. An ordinary
# session is not incremental either, and there the call works (above).
@test Nitro._heap_image(true, false)
@test !Nitro._heap_image(true, true) && !Nitro._heap_image(false, false) && !Nitro._heap_image(false, true)
end
