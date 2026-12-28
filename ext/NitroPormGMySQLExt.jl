# As `NitroPormGSQLiteExt.jl`, which says why, for MySQL.jl.
module NitroPormGMySQLExt

using Nitro, PormG, MySQL
using PrecompileTools: @compile_workload

@compile_workload begin
    PormG.precompile_workload(; adapter = :mysql)
end

end # module NitroPormGMySQLExt
