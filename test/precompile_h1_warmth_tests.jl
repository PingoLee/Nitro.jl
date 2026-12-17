# Nitro's own HTTP/1.1 loop in Nitro's package image (#1021 step 7). `src/precompile.jl` compiles the
# loop for the default shape by signature (`_precompile_h1`) and runs it for real over loopback
# (`_h1_precompile_workload`). These items hold both halves to what they promise: a fresh process's
# first requests compile nothing on the loop's request path, and the live round trip leaves nothing
# running behind it.

@testitem "The loop's first requests compile nothing on its request path (#1021 step 7)" tags=[:core, :slow, :network] begin
using Test
using Nitro

# One fresh process per shape, under `--trace-compile=stderr`, which writes a statement only for a
# method compiled in that process: a statement naming the loop's tasks or its request path means the
# package image did not hold it. `--code-coverage=none` after the copied flags, for the reason
# test/precompile_warmth_tests.jl gives at length: under coverage Julia discards cached native code
# from tracked files, and every shape would read cold whatever the image holds. The trace goes to a
# file (`stderr`), so the access-log lines on the child's stdout are not part of it.
probe = joinpath(pkgdir(Nitro), "test", ".helpers", "precompile_h1_warmth_probe.jl")
loop_path = r"H1AcceptTask|H1ConnTask|H1RequestTask|H1Conn\b|_h1_accept_loop|_h1_serve_conn|_h1_conn_loop|_h1_request!|_h1_run_request!|_h1_handle|_h1_send|_h1_write|parse_request_head!|HTTP1Head"
function traced(shape)
    log = tempname()
    cmd = `$(Base.julia_cmd()) --code-coverage=none --project=$(Base.active_project()) --trace-compile=stderr $probe $shape`
    out = read(pipeline(cmd; stderr = log), String)
    @test occursin("probe ok", out)
    lines = readlines(log)
    rm(log; force = true)
    return lines, filter(l -> occursin(loop_path, l), lines)
end

# The default shape, which Nitro's own workload warms.
lines, hits = traced("default")
println("h1 warmth: default shape, ", length(lines), " statements traced, ", length(hits), " on the loop's path")
isempty(hits) || foreach(println, hits)
@test isempty(hits)

# The control: one user middleware gives the pipeline a type no workload has seen, so its loop IS
# compiled by its first requests. Without it, an empty result above could mean the pattern no longer
# matches the loop's names, or the trace no longer reaches them.
_, control = traced("mw")
println("h1 warmth: middleware shape (control), ", length(control), " statements on the loop's path")
@test !isempty(control)
end

@testitem "The precompile workload's live round trip stops everything it started (#1021 step 7)" tags=[:core, :network] begin
using Test
using Nitro
using Sockets

# `_h1_precompile_workload` runs inside the precompile worker, where a task or a socket left behind
# would hold the build open, or be cut when it ends. Run here, it must come back with its server
# stopped: the accept task done, no connection left registered, and the port refusing a connection.
# Each is asserted directly, after the function has returned, so no wait can pass on a state that
# was never reached.
server = Nitro._h1_precompile_workload()
@test server isa Nitro.Core.H1Server
@test !isopen(server)
@test istaskdone(server.accept_task[])
# `serve`'s defaults run the timeout sweeper (#1068); `terminate` stops it.
@test isassigned(server.sweep_task) && istaskdone(server.sweep_task[])
@test Nitro.Core._h1_open_connections(server) == 0
@test server.in_flight[] == 0
@test server.upgraded[] == 0
refused = try
    close(Sockets.connect(Sockets.localhost, server.port))
    false
catch err
    err isa Base.IOError
end
@test refused
end
