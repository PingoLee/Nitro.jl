# Compiles PormG's common queries for SQLite into an image of Nitro's own (#1088). Reseau and Bcrypt, which Nitro loads,
# invalidate the code PormG's image holds, and a process's first query then compiled for 15 s. Here they are already
# loaded, so what is compiled stays valid. A package that the application adds can still undo it (DataFrames, a second
# driver): the application then runs the same call in its own package's workload.
#
# Its siblings do the same for the other drivers. No runtime behavior belongs in them: store and query code stays in
# `NitroPormGExt.jl`.
module NitroPormGSQLiteExt

using Nitro, PormG, SQLite
using PrecompileTools: @compile_workload

@compile_workload begin
    PormG.precompile_workload(; adapter = :sqlite)
end

end # module NitroPormGSQLiteExt
