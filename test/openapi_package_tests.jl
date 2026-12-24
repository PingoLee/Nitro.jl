# lib/NitroOpenAPI (#1102) is a package of its own, so its tests run in a child process against this
# checkout, as the examples do.
@testitem "lib/NitroOpenAPI -- resolves against this checkout and passes its tests (#1102)" tags=[:core, :slow] setup=[NitroCommon, ExampleHarness] begin
using Test

package = copy_example("NitroOpenAPI", (".",); from = joinpath(pkgdir(Nitro), "lib"))
@test run_child(package, """
    using Pkg
    Pkg.instantiate()
    include(joinpath("test", "runtests.jl"))
    """)

# It reaches Nitro through its public names only.
source = join(read(file, String) for file in readdir(joinpath(package, "src"); join = true))
used = unique(Symbol(m[1]) for m in eachmatch(r"(?<![\w./])Nitro\.([A-Za-z_]\w*!?)", source))
@test :describe in used && :describe_fields in used
@test all(name -> Base.ispublic(Nitro, name), used)
end
