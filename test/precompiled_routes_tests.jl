# `Nitro.precompile_routes(app)` puts a route's leaf in the package image without calling the route
# (#972). The package under `test/.packages/precompiled_routes/` registers routes in its module body
# and only calls `precompile_routes` from its workload; a child loads it, and a grandchild serves
# each route once under `--trace-compile`, which writes a statement only for code that was not
# already compiled.

@testitem "precompile_routes puts a route's leaf in the package image, without calling it (#972)" tags=[:core, :slow] setup=[NitroCommon, ExampleHarness] begin
using Test
using Nitro

packages = joinpath(pkgdir(Nitro), "test", ".packages")
root = copy_example("precompiled_routes", ("RoutesApp",); from = packages)

script = raw"""
    using Pkg
    Pkg.instantiate()
    using Nitro, RoutesApp
    Base.isprecompiled(Base.identify_package("RoutesApp")) || error("RoutesApp has no package image")
    RoutesApp.PRECOMPILED[] === true ||
        error("precompile_routes returned $(RoutesApp.PRECOMPILED[]) while RoutesApp precompiled")

    # Each route's first request, in a fresh process that traces what it compiles. Loading
    # compiles none of these leaves, only a request can, so the whole trace is read. (A marker
    # printed between the two would not help: the trace is written past `stderr`'s buffer.)
    log = joinpath(mktempdir(), "trace.log")
    # `--code-coverage=none` after the copied flags: under coverage (CI's `Pkg.test(coverage = true)`
    # leg) Julia 1.13 discards a cached method from a tracked file as it loads, so every leaf would
    # recompile here whatever the image holds (test/precompile_warmth_tests.jl says more).
    run(pipeline(`$(Base.julia_cmd()) --code-coverage=none --project=. --trace-compile=stderr serve_once.jl`;
                 stderr = log))
    lines = readlines(log)
    leaf(handler) = filter(l -> occursin("FormattedLeaf", l) && occursin(handler, l), lines)
    println("statements traced: ", length(lines))
    isempty(leaf("RoutesApp.hello")) || error("/hello's leaf compiled at its first request:\n", join(leaf("RoutesApp.hello"), "\n"))
    isempty(leaf("RoutesApp.create")) || error("/greet's leaf compiled at its first request:\n", join(leaf("RoutesApp.create"), "\n"))
    # The control: the unwarmed route's leaf IS compiled by its first request.
    isempty(leaf("RoutesApp.cold")) && error("the control's leaf was not traced: the check cannot see a miss")
    # The route chains: `/guarded`'s (its middleware's closure) is warmed, the control's is not.
    # A closure from `stamp(handle)` prints as `RoutesApp.var"#stamp##0#stamp##1"{…}`.
    chain(mw) = filter(l -> occursin("RoutesApp", l) && occursin("#" * mw * "##", l), lines)
    isempty(chain("stamp")) || error("/guarded's chain compiled at its first request:\n", join(chain("stamp"), "\n"))
    isempty(chain("cold_stamp")) && error("the control's chain was not traced: the check cannot see a miss")
    """
@test run_child(joinpath(root, "RoutesApp"), script)
end

@testitem "precompile_routes covers every kind of leaf the router holds, and returns true (#972)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: App

# GET (with its auto-HEAD), a WEBSOCKET route that replaces a GET (leaving a retired HEAD), a "*"
# route, a route with middleware, a converter route and a static mount: every one is a
# signature that applies, so the answer is `true`, and nothing is called.
calls = Ref(0)
app = App()
dir = mktempdir()
write(joinpath(dir, "a.txt"), "a")
urlpatterns(app, "",
    path("/get", req -> (calls[] += 1; "get"); method = "GET"),
    path("/any", req -> (calls[] += 1; "any"); method = "*"),
    path("/mw", req -> (calls[] += 1; "mw"); method = "GET", middleware = [h -> (r -> h(r))]),
    path("/items/<int:id>", (req, id::Int) -> (calls[] += 1; "item"); method = "GET"))
urlpatterns(app, "", path("/live", req -> (calls[] += 1; "get first"); method = "GET"))
Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do        # the replacement warns
    urlpatterns(app, "", path("/live", (ws) -> (calls[] += 1; nothing); method = "WEBSOCKET"))
end
staticfiles(app, dir, "static")
@test Nitro.precompile_routes(app) === true
@test calls[] == 0
@test Nitro.precompile_routes(App()) === true          # no routes: nothing to compile
end
