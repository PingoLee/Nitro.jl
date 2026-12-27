@testitem "Aqua quality checks" tags=[:aqua] begin
    using Aqua
    using Nitro
    Aqua.test_all(Nitro; ambiguities=false)
end

# Aqua's stale-dependency check is satisfied by an import, used or not: DataStructures stayed in `[deps]`
# for one name that two files imported and nothing used.
@testitem "Every dependency Nitro takes only names from is used" tags=[:core] setup=[NitroCommon] begin
    using Test
    import TOML
    root = pkgdir(Nitro)
    deps = keys(TOML.parsefile(joinpath(root, "Project.toml"))["deps"])
    lines = String[]
    for dir in ("src", "ext"), (dirpath, _, files) in walkdir(joinpath(root, dir)), f in files
        endswith(f, ".jl") && append!(lines, eachline(joinpath(dirpath, f)))
    end
    checked = 0
    for dep in deps
        loads = filter(l -> occursin(Regex("^\\s*(@reexport\\s+)?(using|import)\\s+([^#:]*,\\s*)?$dep\\b"), l), lines)
        named = [match(Regex("^\\s*(?:using|import)\\s+$dep\\s*:\\s*([^#]+)"), l) for l in loads]
        # A bare `using Dep` brings in more than a list can say.
        (isempty(loads) || any(isnothing, named)) && continue
        names = Set(strip(n) for m in named for n in split(m[1], ',') if !isempty(strip(n)))
        others = Iterators.filter(l -> !occursin(r"^\s*(using|import|#)", l), lines)
        used = any(l -> any(n -> occursin(Regex("(?<![\\w@])\\Q$n\\E(?!\\w)"), l), names), others)
        @test (dep, used) == (dep, true)
        checked += 1
    end
    @test checked > 0
end
