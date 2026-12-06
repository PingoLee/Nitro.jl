# bench/juliac/app.jl's minimal app served by the stage 2 spike (#1017, bench/spike_server/), for the
# trim verifier's count of a server on each side: `ENTRY=app_spike bench/juliac/build.sh unsafe-warn`
# against `ENTRY=app`. Only `/plaintext` and `serve`'s defaults, as app.jl with no knobs set.
using Nitro
# The spike's own project, stacked on this one (bench/spike_server/Project.toml, #1017).
push!(LOAD_PATH, joinpath(@__DIR__, "..", "spike_server"))
using SpikeServer

const PLAINTEXT = "Hello, World!"
const app = App()

urlpatterns(app, "", path("/plaintext", req -> Res.send(PLAINTEXT); method = "GET"))
include(joinpath(@__DIR__, "..", "route_table.jl"))
bench_routes!(app)

function (@main)(args::Vector{String})::Cint
    port = parse(Int, get(ENV, "PORT", "8080"))
    serve(app; host = "127.0.0.1", port = 0, async = false, show_banner = false,
          access_log = false, secret_key = nothing, middleware = (),
          handler = SpikeServer.capture(port; app))
    return Cint(0)
end
