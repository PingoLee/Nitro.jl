# The extensions triggered by PormG and one database driver (#1088). Reseau and Bcrypt, which Nitro loads, invalidate
# code PormG's own image carries, and the first query of a process then compiled for 12 to 16 s. Each of these
# extensions runs `PormG.precompile_workload` where all of them are loaded, so the code is compiled into an image that
# nothing Nitro loads invalidates.
@testitem "A first query compiles none of PormG's query code, and each `using` brings the extensions it should (#1088)" tags=[:extension, :pormg, :slow] setup=[NitroCommon] begin
using Test
using Nitro

# A count of what a fresh process compiles, since seconds would depend on the machine. `--code-coverage=none` after the
# copied flags, for the reason test/precompile_warmth_tests.jl gives: under coverage Julia discards cached native code.
probe = joinpath(pkgdir(Nitro), "test", ".helpers", "pormg_first_query_probe.jl")
log = tempname()
cmd = `$(Base.julia_cmd()) --code-coverage=none --project=$(Base.active_project()) $probe`
proc = run(pipeline(ignorestatus(cmd); stdout = log, stderr = log); wait = false)
# Bounded, so a child that hangs fails here, with its log, and not at the runner's limit for the whole run.
if timedwait(() -> process_exited(proc), 300.0; pollint = 0.1) === :timed_out
    kill(proc, Base.SIGKILL)
    wait(proc)
end
out = read(log, String)
m = match(r"probe ok: held (\d+) first (\d+) control (\d+) stores (\d+)", out)
@test success(proc) && m !== nothing
if m === nothing
    println(out)
else
    held, first_query, control, stores = parse.(Int, m.captures)
    println("first queries: ", first_query, " new versions of PormG's methods, of ", held, " held; the control: ", control,
            "; the stores: ", stores)
    # 9 when this was written, and 2229 without the extension.
    @test first_query < 100
    # A read into a new row type does compile some, so the count sees PormG's code.
    @test control > 100
    @test held > 1000
    # The stores' first calls, after the queries above: the session store's read and write and one whole task: 39 when
    # this was written.
    @test stores < 200
end
end

@testitem "The driver extensions take PormG's own driver ranges" tags=[:extension, :pormg] setup=[NitroCommon] begin
using Test
using Nitro, PormG
import TOML

nitro = TOML.parsefile(joinpath(pkgdir(Nitro), "Project.toml"))
pormg = TOML.parsefile(joinpath(pkgdir(PormG), "Project.toml"))
lowest(range) = first(Base.eachsplit(replace(range, "^" => ""), ','))
drivers = sort!([only(setdiff(t, ["PormG"])) for t in values(nitro["extensions"]) if t isa Vector && "PormG" in t])
@test !isempty(drivers)
for driver in drivers
    @test nitro["weakdeps"][driver] == pormg["weakdeps"][driver]
    # A PormG pin bump that moves a driver's range moves Nitro's with it.
    @test (driver, lowest(nitro["compat"][driver])) == (driver, lowest(pormg["compat"][driver]))
    @test isfile(joinpath(pkgdir(Nitro), "ext", "NitroPormG$(driver)Ext.jl"))
end
end
