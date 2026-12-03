# Prints the resolved versions of the packages a `--trim` count moves with, as one line, for the
# `deps:` line of a build log (#982): `HTTP 2.16.0, Reseau 1.7.1, JSON 1.13.4, PormG (not in this
# env)`. Run under the project being built, after its environment step:
#
#   julia --project=<project> bench/juliac/resolved_versions.jl
#
# `build.sh` and `realapp/build.sh` call it. The bench manifests are gitignored and resolved on the
# day a build runs, so this line is the only record of what a count was measured against. JuliaC's
# own version comes from the frontend's app manifest, which the scripts already read.
using Pkg

const NAMES = ("HTTP", "Reseau", "JSON", "PormG")

byname = Dict(info.name => info for info in values(Pkg.dependencies()))
parts = map(NAMES) do name
    info = get(byname, name, nothing)
    info === nothing ? "$name (not in this env)" :
        info.version === nothing ? "$name (no version)" : "$name $(info.version)"
end
print(join(parts, ", "))
