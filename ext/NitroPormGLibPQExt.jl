# As `NitroPormGSQLiteExt.jl`, which says why, for LibPQ.jl.
module NitroPormGLibPQExt

using Nitro, PormG, LibPQ
using PrecompileTools: @compile_workload

@compile_workload begin
    PormG.precompile_workload(; adapter = :postgres)
end

end # module NitroPormGLibPQExt
