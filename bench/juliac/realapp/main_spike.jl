# The #744 realapp served by the stage 2 spike (#1017, bench/spike_server/): the same app and the
# same `RealApp.main` as main.jl, with `serve(handler = SpikeServer.capture(PORT; app))`. The spike
# takes PORT, and `serve`'s own HTTP.jl listener binds an ephemeral port nobody uses. The realapp's
# code does not change. Measure it with `JIT_ENTRY=main_spike bench/juliac/realapp/measure.sh …`.
#
# The spike and RealAppSpike are packages, loaded from their own projects stacked on this one, so
# the realapp's Project.toml does not change and main.jl loads neither. RealAppSpike's workload
# compiles the spike's loop for this app's server type (`SpikeServer.precompile_spike`), as
# RealApp's workload does HTTP.jl's (`Nitro.precompile_server`, #827).
# SpikeServer before RealAppSpike: a dependency is looked up only in the projects up to the one
# that names it.
push!(LOAD_PATH, joinpath(@__DIR__, "..", "..", "spike_server"), joinpath(@__DIR__, "spike"))
using RealApp, SpikeServer, RealAppSpike

function (@main)(args::Vector{String})::Cint
    port = parse(Int, get(ENV, "PORT", "8000"))
    ENV["PORT"] = "0"
    RealApp.main(; host = "127.0.0.1", async = false,
                 handler = SpikeServer.capture(port; app = RealApp.app))
    return Cint(0)
end
