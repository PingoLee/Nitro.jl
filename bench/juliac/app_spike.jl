# bench/juliac/app.jl's minimal app served by Nitro's own HTTP/1.1 server (#1021 steps 2 and 3; the
# #1017 spike until then), for the trim verifier's count of a server on each side:
# `ENTRY=app_spike bench/juliac/build.sh unsafe-warn` against `ENTRY=app`. Only `/plaintext` and
# `serve`'s defaults, as app.jl with no knobs set. Since step 3 Nitro's server takes the listener's
# slot in `serve`'s start-up order (`Nitro._serve_h1`), so the image holds that server alone, with the
# lifecycle around it, and no HTTP.jl listener. The entry keeps the spike's name.
using Nitro

const PLAINTEXT = "Hello, World!"
const app = App()

urlpatterns(app, "", path("/plaintext", req -> Res.send(PLAINTEXT); method = "GET"))
include(joinpath(@__DIR__, "..", "route_table.jl"))
bench_routes!(app)

function (@main)(args::Vector{String})::Cint
    port = parse(Int, get(ENV, "PORT", "8080"))
    Nitro._serve_h1(app; host = "127.0.0.1", port, async = false, show_banner = false,
                    access_log = false, secret_key = nothing, middleware = ())
    return Cint(0)
end
