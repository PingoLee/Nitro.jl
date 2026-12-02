# Routes registered while a package precompiles bind and validate as at run time (#971, #984).
#
# Each item copies the packages under `test/.packages/precompiled_defaults/` and loads one in a
# child process, so it precompiles there: its module body registers routes whose handler binds a
# `Json{ItemIn}` checked by `Nitro.validate(::ItemIn)` (positionally, as a keyword, and through a
# wrapper type), and its `PrecompileTools` workload requests them. They used to take an untyped
# `body = Json{ItemIn}(validator)`, evaluated with a bare `eval` into `Nitro.Core.Reflection`, which
# is closed while another package precompiles: the parameter then bound as a required query
# parameter, silently. Since #984 nothing in a default is evaluated, and such a default is refused;
# what these items keep checking is that registration during another package's precompile binds
# exactly as registration at run time does.

@testsetup module PrecompiledDefaults
using Nitro

export child_script

const PACKAGES = joinpath(pkgdir(Nitro), "test", ".packages")

"""
    child_script(pkg, handlers) -> String

The child's script: load `pkg` from its package image, then check three things for every route
and body. The workload's answers, recorded while `pkg` precompiled. The answers of the app the
image holds. And a control, the same handlers registered at run time on a fresh `App`. A valid
body must answer `200` and an invalid one `400`, each after running the validator exactly once.
`handlers` names the module the handlers live in, as seen from `Main`.
"""
child_script(pkg::String, handlers::String) = """
    using Pkg
    Pkg.instantiate()

    using Nitro, $pkg
    const M = $pkg
    const H = $handlers

    Base.isprecompiled(Base.identify_package("$pkg")) || error("$pkg has no package image")
    isempty(M.WORKLOAD) && error("the workload did not run while $pkg precompiled")

    failures = String[]
    function check(what, (status, runs), label)
        want = label === :valid ? 200 : 400
        println(what, ": status ", status, ", validator runs ", runs)
        (status == want && runs == 1) || push!(failures, what)
    end
    function answer(app, target, label)
        before = H.VALIDATIONS[]
        status = Nitro.internalrequest(app, M.item_request(target, M.BODIES[label])).status
        return (status, H.VALIDATIONS[] - before)
    end

    control = App()
    urlpatterns(control, "",
        path("/items", H.create_item; method = "POST"),
        path("/items/named", H.create_item_named; method = "POST"),
        path("/items/strict", H.create_item_strict; method = "POST"))

    for target in M.TARGETS, label in keys(M.BODIES)
        check("workload \$target \$label", M.WORKLOAD["\$target \$label"], label)
        check("served   \$target \$label", answer(M.app, target, label), label)
        check("control  \$target \$label", answer(control, target, label), label)
    end
    isempty(failures) || error("wrong answers: " * join(failures, "; "))
    """
end # module PrecompiledDefaults

@testitem "Precompiled extractor defaults -- routes in the handlers' own package (#971)" tags=[:core, :slow] setup=[NitroCommon, ExampleHarness, PrecompiledDefaults] begin
using Test
root = copy_example("precompiled_defaults", ("DefaultsApp",); from = PrecompiledDefaults.PACKAGES)
@test run_child(joinpath(root, "DefaultsApp"), child_script("DefaultsApp", "DefaultsApp"))
end

@testitem "Precompiled extractor defaults -- routes registered from another package (#971)" tags=[:core, :slow] setup=[NitroCommon, ExampleHarness, PrecompiledDefaults] begin
using Test
root = copy_example("precompiled_defaults", ("DefaultsHandlers", "DefaultsHost");
                    from = PrecompiledDefaults.PACKAGES)
@test run_child(joinpath(root, "DefaultsHost"),
                child_script("DefaultsHost", "DefaultsHost.DefaultsHandlers"))
end
