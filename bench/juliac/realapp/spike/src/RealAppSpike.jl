"""
    RealAppSpike

Bench only (#1017): the realapp's precompile workload for the stage 2 spike, loaded by
`main_spike.jl` alone, so `main.jl`'s process (HTTP.jl's side) neither loads nor compiles it.

RealApp's own workload compiles HTTP.jl's listener for `main`'s server type with
`Nitro.precompile_server(wapp; middleware = (workers, ready))` (#827). This is the same call for the
spike's, with the same stand-ins: a throwaway `App` (the type does not depend on which `App`) and a
`PormGWorkerStore` with a placeholder model, so nothing connects.
"""
module RealAppSpike

using Nitro, RealApp, SpikeServer
using PrecompileTools: @setup_workload, @compile_workload

@setup_workload begin
    @compile_workload begin
        wapp = App(mod = @__MODULE__)
        store = Base.get_extension(Nitro, :NitroPormGExt).PormGWorkerStore(;
            model = :workload, db_key = "db")
        workers = worker_startup(wapp; queues = ["reports"], store)
        SpikeServer.precompile_spike(wapp; middleware = (workers, RealApp.ready)) ||
            error("SpikeServer.precompile_spike: a signature no longer applies (#1017)")
    end
end

end # module
