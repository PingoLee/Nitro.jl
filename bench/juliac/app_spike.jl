# bench/juliac/app.jl's minimal app on Nitro's own HTTP/1.1 server, for the trim verifier's count
# (`ENTRY=app_spike bench/juliac/build.sh unsafe-warn`). Until #1021 step 9 it was the loop's side
# against app.jl's HTTP.jl listener; since step 9 `serve` is the loop, so this is app.jl's server too,
# with `/plaintext` and `serve`'s defaults. Kept under the spike's name so the scripts that build it
# do not change.
using Nitro

const PLAINTEXT = "Hello, World!"
const app = App()

urlpatterns(app, "", path("/plaintext", req -> Res.send(PLAINTEXT); method = "GET"))
include(joinpath(@__DIR__, "..", "route_table.jl"))
bench_routes!(app)

function (@main)(args::Vector{String})::Cint
    port = parse(Int, get(ENV, "PORT", "8080"))
    Nitro.serve(app; host = "127.0.0.1", port, async = false, show_banner = false,
                    access_log = false, secret_key = nothing, middleware = ())
    return Cint(0)
end
