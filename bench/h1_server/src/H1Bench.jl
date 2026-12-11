"""
    H1Bench

Bench only (#1021 steps 2 and 3): serves an app on Nitro's own HTTP/1.1 server (the connection loop
in src/core/h1server.jl), so the harness the spike built (bench/spike_server/, #1017) compares
HTTP.jl's server with Nitro's on the same app.

Since #1021 step 3 Nitro's server takes the listener's own slot in `serve`'s start-up order through
the internal `Nitro._serve_h1(app; …)`: the same keywords, lifecycle, start-up hooks, `terminate`
and drain as `serve`, with `app.service.server[]` holding the server. Step 2's seam (a
`serve(handler = capture(…))` whose start task waited on `serve`'s own HTTP.jl listener) is gone, and
so is that unused listener. The bench entries call `_serve_h1` directly, or through `serve_h1` below.

It replaces `SpikeServer` in the bench entries (`bench/juliac/app_spike.jl`,
`bench/juliac/realapp/main_spike.jl`, `bench/socket/server.jl`'s `spike` modes); the entries and
modes keep their names, so the scripts that run them do not change. `SpikeServer` stays in the tree,
unused, as a reference until #1021 step 9 deletes it.

It was a package so the loop would be compiled in a package image, as the spike's was (#827): its
workload served two requests over loopback. Since #1021 step 7 Nitro's own workload does that, and
`Nitro.precompile_server(app; kwargs...)` compiles the loop for an app's own pipeline type, so this
package has no workload of its own and `precompile_h1` is that call. `server.jl`'s `h1` modes serve
the same loop without loading this package at all.
"""
module H1Bench

using Nitro

"""
    serve_h1(app; port, timeouts = true, kwargs...)

`Nitro._serve_h1(app; host = "127.0.0.1", port, kwargs...)`. `timeouts = false` starts it with no
deadline, as `serve(read_header_timeout = 0, idle_timeout = 0)` does on HTTP.jl (the
`spike_notimeouts` mode).
"""
serve_h1(app::Nitro.App; port::Integer, timeouts::Bool = true, kwargs...) =
    Nitro._serve_h1(app; host = "127.0.0.1", port = Int(port),
                    (timeouts ? (;) : (; read_header_timeout = 0, idle_timeout = 0))..., kwargs...)

# ── Precompilation ───────────────────────────────────────────────────────────────────────────

"""
    precompile_h1(app; kwargs...) -> Bool

`Nitro.precompile_server(app; kwargs...)`, which since #1021 step 7 compiles Nitro's loop for the
pipeline `serve` builds from these keywords, beside HTTP.jl's listener. Kept under its name for the
bench entries that call it (`bench/juliac/realapp/spike/`).
"""
precompile_h1(app::Nitro.App; kwargs...)::Bool = Nitro.precompile_server(app; kwargs...)

end # module H1Bench
