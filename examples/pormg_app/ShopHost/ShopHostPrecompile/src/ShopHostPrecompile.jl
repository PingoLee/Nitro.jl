"""
    ShopHostPrecompile

Compiles once what each new `ShopHost` process would otherwise compile at its first use: PormG's common
queries, and the code that loading these packages together makes Julia discard. Editing `ShopHost` does
not compile it again. Changing a dependency does.

Load here every package `ShopHost` loads, and add each new one to both projects: a package loaded only by
the application can undo this. `ShopModels` is not here, since it loads PormG and nothing else, and is edited
with the application.
"""
module ShopHostPrecompile

using PrecompileTools: @compile_workload, @recompile_invalidations

@recompile_invalidations begin
    using Nitro, PormG, SQLite
end

if Base.JLOptions().incremental != 0    # not while a JuliaC executable is built
    @compile_workload begin
        PormG.precompile_workload(; adapter = :sqlite)
    end
end

end # module
