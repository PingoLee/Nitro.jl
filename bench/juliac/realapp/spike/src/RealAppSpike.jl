"""
    RealAppSpike

Bench only (#1017, #1021 step 2): the realapp's precompile workload for Nitro's own HTTP/1.1
server (bench/h1_server/; the stage 2 spike until #1021 step 2), loaded by `main_spike.jl` alone,
so `main.jl`'s process (HTTP.jl's side) neither loads nor compiles it.

RealApp's own workload compiles HTTP.jl's listener for `main`'s server type with
`Nitro.precompile_server(wapp; middleware = (workers, ready))` (#827). This is the same call for
Nitro's server, with the same stand-ins: a throwaway `App` (the type does not depend on which `App`) and a
`PormGWorkerStore` with a placeholder model, so nothing connects.
"""
module RealAppSpike

using Nitro, RealApp, H1Bench
using PrecompileTools: @setup_workload, @compile_workload

@setup_workload begin
    @compile_workload begin
        wapp = App(mod = @__MODULE__)
        store = Base.get_extension(Nitro, :NitroPormGExt).PormGWorkerStore(;
            model = :workload, db_key = "db")
        workers = worker_startup(wapp; queues = ["reports"], store)
        H1Bench.precompile_h1(wapp; middleware = (workers, RealApp.ready)) ||
            error("H1Bench.precompile_h1: a signature no longer applies (#1021)")
    end
end

end # module
