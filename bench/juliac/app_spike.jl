# bench/juliac/app.jl's minimal app served by Nitro's own HTTP/1.1 server (#1021 step 2, through
# bench/h1_server/; the #1017 spike until then), for the trim verifier's count of a server on each
# side: `ENTRY=app_spike bench/juliac/build.sh unsafe-warn` against `ENTRY=app`. Only `/plaintext`
# and `serve`'s defaults, as app.jl with no knobs set. The entry keeps the spike's name.
using Nitro
# H1Bench's own project, stacked on this one (bench/h1_server/Project.toml).
push!(LOAD_PATH, joinpath(@__DIR__, "..", "h1_server"))
using H1Bench

const PLAINTEXT = "Hello, World!"
const app = App()

urlpatterns(app, "", path("/plaintext", req -> Res.send(PLAINTEXT); method = "GET"))
include(joinpath(@__DIR__, "..", "route_table.jl"))
bench_routes!(app)

function (@main)(args::Vector{String})::Cint
    port = parse(Int, get(ENV, "PORT", "8080"))
    serve(app; host = "127.0.0.1", port = 0, async = false, show_banner = false,
          access_log = false, secret_key = nothing, middleware = (),
          handler = H1Bench.capture(port; app))
    return Cint(0)
end
