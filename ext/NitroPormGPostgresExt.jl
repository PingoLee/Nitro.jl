# As `NitroPormGSQLiteExt.jl`, which says why, for Postgres.jl.
module NitroPormGPostgresExt

using Nitro, PormG, Postgres
using PrecompileTools: @compile_workload

@compile_workload begin
    PormG.precompile_workload(; adapter = :postgres)
end

end # module NitroPormGPostgresExt
