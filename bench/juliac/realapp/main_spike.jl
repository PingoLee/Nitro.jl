# The #744 realapp served by Nitro's own HTTP/1.1 server (#1021 step 2, through bench/h1_server/;
# until then the #1017 spike): the same app and the same `RealApp.main` as main.jl, with
# `serve(handler = H1Bench.capture(PORT; app))`. Nitro's server takes PORT, and `serve`'s own
# HTTP.jl listener binds an ephemeral port nobody uses. The realapp's code does not change. Measure
# it with `JIT_ENTRY=main_spike bench/juliac/realapp/measure.sh …`; the name is the spike's, kept so
# the scripts that run it do not change.
#
# H1Bench and RealAppSpike are packages, loaded from their own projects stacked on this one, so
# the realapp's Project.toml does not change and main.jl loads neither. RealAppSpike's workload
# compiles the loop for this app's server type (`H1Bench.precompile_h1`), as RealApp's workload
# does HTTP.jl's (`Nitro.precompile_server`, #827).
# H1Bench before RealAppSpike: a dependency is looked up only in the projects up to the one that
# names it.
push!(LOAD_PATH, joinpath(@__DIR__, "..", "..", "h1_server"), joinpath(@__DIR__, "spike"))
using RealApp, H1Bench, RealAppSpike

function (@main)(args::Vector{String})::Cint
    port = parse(Int, get(ENV, "PORT", "8000"))
    ENV["PORT"] = "0"
    RealApp.main(; host = "127.0.0.1", async = false,
                 handler = H1Bench.capture(port; app = RealApp.app))
    return Cint(0)
end
