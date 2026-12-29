# A process's first query (#1088, #1211). Reseau and Bcrypt, which Nitro loads, invalidate code PormG's own image
# carries, and the first query then compiled for 12 to 16 s. `Nitro.newapp` writes a package beside the application that
# runs `PormG.precompile_workload` where all of them are loaded. This test runs what it writes.
@testitem "In a generated app, a first query compiles none of PormG's query code (#1088, #1211)" tags=[:extension, :pormg, :slow] setup=[NitroCommon] begin
using Test
using Nitro
using Pkg: TOML

@eval using PormG

root = joinpath(mktempdir(), "query")
answers = joinpath(mktempdir(), "answers.txt")
write(answers, "2\n\n\n\nn\n")         # SQLite and the defaults, as in newapp_pormg_tests.jl
open(answers) do io
    redirect_stdin(() -> redirect_stdout(() -> Nitro.newapp("QueryApp"; path = root), devnull), io)
end

# This checkout in place of the `url` source, in both projects.
for dir in (root, joinpath(root, "QueryAppPrecompile"))
    file = joinpath(dir, "Project.toml")
    p = TOML.parsefile(file)
    p["sources"]["Nitro"] = Dict("path" => pkgdir(Nitro))
    delete!(p["sources"], "NitroOpenAPI")
    foreach(k -> delete!(p, k), ("extras", "targets"))
    open(io -> TOML.print(io, p), file, "w")
end

# Bounded, so a child that hangs fails here, with its log, and not at the runner's limit for the whole run.
# `--code-coverage=none` after the copied flags, for the reason test/precompile_warmth_tests.jl gives: under coverage
# Julia discards cached native code.
function child(args...; timeout)
    log = tempname()
    cmd = addenv(`$(Base.julia_cmd()) --code-coverage=none --project=$root $args`,
                 "JULIA_LOAD_PATH" => join(["@", "@stdlib"], Sys.iswindows() ? ';' : ':'), "JULIA_PROJECT" => nothing)
    proc = run(pipeline(ignorestatus(cmd); stdout = log, stderr = log); wait = false)
    if timedwait(() -> process_exited(proc), timeout; pollint = 0.1) === :timed_out
        kill(proc, Base.SIGKILL)
        wait(proc)
    end
    return success(proc), read(log, String)
end

ok, out = child("-e", "using Pkg; Pkg.instantiate()"; timeout = 360.0)
@test ok
ok || println(out)
# A count of what a fresh process compiles, since seconds would depend on the machine.
ok, out = child(joinpath(pkgdir(Nitro), "test", ".helpers", "pormg_first_query_probe.jl"); timeout = 200.0)
m = match(r"probe ok: held (\d+) first (\d+) control (\d+) stores (\d+)", out)
@test ok && m !== nothing
if m === nothing
    println(out)
else
    held, first_query, control, stores = parse.(Int, m.captures)
    println("first queries: ", first_query, " new versions of PormG's methods, of ", held, " held; the control: ", control,
            "; the stores: ", stores)
    # 6 when this was written, and 2135 without the application's `using QueryAppPrecompile`.
    @test first_query < 100
    # A read into a new row type does compile some, so the count sees PormG's code.
    @test control > 100
    @test held > 1000
    # The stores' first calls, after the queries above: the session store's read and write and one whole task: 39
    # when this was written, and 186 without that line.
    @test stores < 100
end
end
