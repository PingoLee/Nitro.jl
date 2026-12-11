# The #744 realapp served by Nitro's own HTTP/1.1 server. Until #1021 step 9 that was `Nitro._serve_h1`
# against main.jl's HTTP.jl `serve`; since step 9 `serve` is the loop, so this entry serves the same
# server as main.jl, with RealAppSpike's workload (`H1Bench.precompile_h1`, which is
# `Nitro.precompile_server`) loaded too. Kept under the spike's name, so
# `JIT_ENTRY=main_spike bench/juliac/realapp/measure.sh …` and the scripts that name it still run.
#
# H1Bench and RealAppSpike are packages, loaded from their own projects stacked on this one, so
# the realapp's Project.toml does not change and main.jl loads neither.
# H1Bench before RealAppSpike: a dependency is looked up only in the projects up to the one that
# names it.
push!(LOAD_PATH, joinpath(@__DIR__, "..", "..", "h1_server"), joinpath(@__DIR__, "spike"))
using Nitro, RealApp, H1Bench, RealAppSpike

function (@main)(args::Vector{String})::Cint
    RealApp.main(; host = "127.0.0.1", async = false, serve_fn = Nitro.serve)
    return Cint(0)
end
