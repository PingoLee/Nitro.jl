module RoutesApp

# Routes registered in the module body, and a precompile workload that never requests them: it
# only calls `Nitro.precompile_routes(app)` (#972). A route a workload cannot request (one that
# needs a database, say) gets its leaf into the package image this way.

using Nitro
using PrecompileTools: @compile_workload

struct Greeting
    name::String
end

hello(req, id::Int) = Res.json(Dict("id" => id))
create(req, body::Json{Greeting}) = Dict("hello" => body.payload.name)
cold(req) = "cold"

# Route middleware, so each app has a route chain: `stamp`'s is warmed with its app, `cold_stamp`'s
# is the control's.
stamp(handle) = req -> handle(req)
cold_stamp(handle) = req -> handle(req)

# The warmed app: `precompile_routes` compiles each of these leaves without calling it.
const app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/hello/<int:id>", hello; method = "GET"),
    path("/greet", create; method = "POST"),
    path("/guarded", req -> "guarded"; method = "GET", middleware = [stamp]))

# The control: registered too, but never passed to `precompile_routes`. Its leaf is not in the
# image, so its first request compiles it: the child sees that in its trace, which shows the check
# can tell the two apart.
const cold_app = App(mod = @__MODULE__)
urlpatterns(cold_app, "",
    path("/cold", cold; method = "GET"),
    path("/cold_guarded", req -> "cold guarded"; method = "GET", middleware = [cold_stamp]))

# What `precompile_routes` returned while this package precompiled, serialized into the image.
const PRECOMPILED = Ref{Union{Nothing, Bool}}(nothing)

@compile_workload begin
    PRECOMPILED[] = Nitro.precompile_routes(app)
end

end # module
