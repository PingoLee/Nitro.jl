"""
    H1Bench

Bench only (#1021 steps 2 and 3): served an app on Nitro's own HTTP/1.1 server (the connection loop
in src/core/h1server.jl) while `serve` still ran HTTP.jl's, so the harness the spike built
(bench/spike_server/, #1017) could compare the two on the same app. Since #1021 step 9 `serve` is the
loop, `serve_h1` below is `Nitro.serve`, and the bench entries that load this package
(`bench/juliac/realapp/spike/`, `bench/socket/server.jl`'s `spike` modes) keep running under their
names. Since #1021 step 7 it has no precompile workload of its own: Nitro's covers the loop, and
`precompile_h1` is `Nitro.precompile_server`.
"""
module H1Bench

using Nitro

"""
    serve_h1(app; port, timeouts = true, kwargs...)

`Nitro.serve(app; host = "127.0.0.1", port, kwargs...)`. `timeouts = false` starts it with no
head or idle deadline, as `serve(read_header_timeout = 0, idle_timeout = 0)` does (the
`spike_notimeouts` mode).
"""
serve_h1(app::Nitro.App; port::Integer, timeouts::Bool = true, kwargs...) =
    Nitro.serve(app; host = "127.0.0.1", port = Int(port),
                    (timeouts ? (;) : (; read_header_timeout = 0, idle_timeout = 0))..., kwargs...)

# ── Precompilation ───────────────────────────────────────────────────────────────────────────

"""
    precompile_h1(app; kwargs...) -> Bool

`Nitro.precompile_server(app; kwargs...)`, which compiles Nitro's loop (the server `serve` runs) for
the pipeline `serve` builds from these keywords. Kept under its name for the
bench entries that call it (`bench/juliac/realapp/spike/`).
"""
precompile_h1(app::Nitro.App; kwargs...)::Bool = Nitro.precompile_server(app; kwargs...)

end # module H1Bench
