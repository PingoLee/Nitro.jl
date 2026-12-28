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
    others = filter(l -> !occursin(r"^\s*(using|import|#)", l), lines)
    checked = 0
    for dep in deps
        # Each pattern is built once per dependency: building one for every line took a minute and more.
        load = Regex("^\\s*(@reexport\\s+)?(using|import)\\s+([^#:]*,\\s*)?$dep\\b")
        list = Regex("^\\s*(?:using|import)\\s+$dep\\s*:\\s*([^#]+)")
        loads = filter(l -> occursin(load, l), lines)
        named = [match(list, l) for l in loads]
        # A bare `using Dep` brings in more than a list can say.
        (isempty(loads) || any(isnothing, named)) && continue
        names = Set(strip(n) for m in named for n in split(m[1], ',') if !isempty(strip(n)))
        use = Regex("(?<![\\w@])(?:" * join(("\\Q$n\\E" for n in names), '|') * ")(?!\\w)")
        used = any(l -> occursin(use, l), others)
        @test (dep, used) == (dep, true)
        checked += 1
    end
    @test checked > 0
end
