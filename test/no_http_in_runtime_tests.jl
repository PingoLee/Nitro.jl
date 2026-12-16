# HTTP.jl is not a dependency of Nitro's runtime since #1049 step 6: Nitro's server, message types
# and the helpers it ported from HTTP.jl are its own, and HTTP.jl is a test dependency, the oracle of
# the differential tests and the tests' client. These keep it that way: nothing in `src/` or `ext/`
# loads it, and `Project.toml` lists it under `[extras]` only.

@testitem "HTTP.jl stays out of the runtime: no import in src/ or ext/, not in [deps] (#1049 step 6)" tags=[:core] setup=[NitroCommon] begin
    using Test
    import TOML
    root = pkgdir(Nitro)

    # Code lines only: comments and docstrings may name HTTP.jl (the history of a port, the oracle).
    function code_lines(path)
        out = Tuple{Int,String}[]
        in_doc = false
        for (i, line) in enumerate(eachline(path))
            n = count("\"\"\"", line)
            if in_doc
                isodd(n) && (in_doc = false)
                continue
            end
            if isodd(n)
                in_doc = true
                continue
            end
            push!(out, (i, replace(line, r"#.*$" => "")))
        end
        return out
    end
    loads = r"^\s*(using|import)\s+HTTP\b|^\s*(using|import)\s+[^#]*[,:]\s*HTTP\b"
    offenders = String[]
    for dir in ("src", "ext"), (dirpath, _, files) in walkdir(joinpath(root, dir)), f in files
        endswith(f, ".jl") || continue
        path = joinpath(dirpath, f)
        for (i, code) in code_lines(path)
            occursin(loads, code) && push!(offenders, "$(relpath(path, root)):$i: $(strip(code))")
        end
    end
    @test isempty(offenders)
    isempty(offenders) || foreach(o -> println(Main.NitroTestRunner.report_io(), o), offenders)

    project = TOML.parsefile(joinpath(root, "Project.toml"))
    @test !haskey(project["deps"], "HTTP")
    @test haskey(project["extras"], "HTTP") && "HTTP" in project["targets"]["test"]
    # The pin stays: a differential test calls a private HTTP.jl function (design decision 9).
    @test project["compat"]["HTTP"] == "~2.16"
    # Nitro's own module binds no `HTTP`: nothing reaches HTTP.jl through it.
    @test !isdefined(Nitro, :HTTP) && !isdefined(Nitro.Core, :HTTP)
end
