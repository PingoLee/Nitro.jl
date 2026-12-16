# Socket-level throughput target (#448, #453). Unlike the rest of `bench/`, which drives the
# pipeline in-process through `internalrequest`, this serves over a real loopback socket so the
# transport layer -- the per-request spawn, the request build, the response write and HTTP.jl's
# connection loop -- is part of what is measured. `run.sh` drives it with `oha`.
#
#   MODE=nitro          Nitro `serve()` with no middleware (the default).
#   MODE=nitro_log      The same with `access_log = true`, `serve()`'s own default (#443), so the
#                       log's cost can be A/B'd against `nitro` in one interleaved run.
#   MODE=bare_spawn     HTTP.jl `listen!` + `streamhandler`, one `Threads.@spawn` per request:
#                       the shape Nitro's `parallel_stream_handler` takes, and the ceiling to
#                       compare it against.
#   MODE=bare_nospawn   The same without the spawn: the handler runs on HTTP.jl's connection task.
#   MODE=bare_pool      `bare_spawn` with the per-request spawn replaced by POOL long-lived tasks on
#                       `:default` (default `nthreads(:default)`), fed by a channel (#468): is
#                       CREATING a task per request a material cost, or is a pool no cheaper?
#   MODE=bare_scoped    `bare_spawn` with the database routes run under `@with` of one `ScopedValue`
#                       nothing reads, bound to a mutable object: the one-key scope Nitro's
#                       pipeline binds around every handler (`_app_context_seed`), and nothing else
#                       of Nitro (#782 run 1). Is a bound scope alone what PormG's per-statement
#                       `ScopedValue` reads pay for?
#   MODE=bare_timeouts  `bare_spawn` with `HTTP.listen!` given the two server timeouts `serve()`
#                       defaults (`read_header_timeout = 15`, `idle_timeout = 120`, #316), and
#                       nothing else of `serve`'s `listen!` arguments (#782): do the deadlines
#                       alone cost what Nitro costs?
#   MODE=nitro_notimeouts  `nitro` with both of those timeouts turned off
#                       (`serve(read_header_timeout = 0, idle_timeout = 0)`): the mirror cell.
#
#   POOL=<n>            bare_pool only: how many pooled handler tasks.
#   PORT=8080           Loopback port.
#   BACKLOG=<n>         Every bare mode: the listen backlog passed to `HTTP.listen!` (default 128,
#                       HTTP.jl's own). The kernel caps it at net.core.somaxconn (#618, the accept
#                       queue at the connect burst). The Nitro modes keep `serve()`'s.
#   ACCESS_LOG=0|1      Nitro only: `serve(access_log = …)`. Default 0.
#   PROFILE=<seconds>   After WARMUP seconds, sample every thread for this long and write three
#                       reports under bench/results/: `-flat` (all threads), `-threads` (flat,
#                       grouped by thread) and `-interactive-tree` (a call tree of the
#                       `:interactive` threads only, C frames included, headed by the window's GC
#                       time -- where HTTP.jl accepts, parses every request head and wakes the
#                       per-request task, #462). 0 (the default) disables it.
#   PROFILE_SAVE=0|1    With PROFILE, also serialize the window's raw samples, `(data, lidict)` from
#                       `Profile.retrieve()`, to `<stem>.jlprof`, so a view the reports do not carry
#                       -- the callers of one frame, a default-pool tree -- can be printed afterwards
#                       in another process: `Profile.print(data, lidict; …)` (#782).
#   WARMUP=<seconds>    Delay before the profile window opens. Default 8.
#   CPU_MS=50           What `/cpu` burns: a loop that never yields, holding its thread for this many
#                       milliseconds (#491: does a CPU-bound handler starve `/health`?).
#                       `/cpu_yield` burns the same but calls `yield()` every YIELD_MS (default 2),
#                       the cooperative mitigation #467 measures.
#   WORKERS=0|1         Nitro only: also serve `/burst?n=K`, which submits K Workers jobs that each
#                       burn JOB_MS (default 500) without yielding, on a `WorkerRuntime` of its own.
#                       `&queue=1` submits them to a queue of concurrency BURST_K instead of all at
#                       once, and `&cp=MS` makes each job call `checkpoint!` every MS ms (#513).
#                       `/cpu_job` submits ONE job of CPU_MS to that queue and answers 202 at once:
#                       `/cpu`'s work moved off the request path (#467). `/jobs` answers how many
#                       `/cpu_job` jobs are submitted and not yet finished, so a script can drain.
#   BURST_K=<k>         Nitro only: that queue's concurrency. Default `nthreads(:default) - 2`, at
#                       least 1. The queue buffers 100, so a queued burst above 100 is refused.
#   LAG=0|1             Start the `/lag` probe (off by default, so a throughput run carries no extra
#                       task). Without it `/lag` answers `{"n":0}`.
#   LOGIN=0|1           Nitro only: also serve `/login` and `/login_bcrypt`, which each verify one
#                       password with `Nitro.Auth.check_password` against a hash minted at startup at
#                       the default cost (pbkdf2_sha256, and bcrypt) and answer a fixed `ok` (#587):
#                       the computing handler every app has, for `stall.sh`'s `login` variants.
#                       PASSWORD_CONCURRENCY=<n> passes `n` to `set_password_concurrency!` (#587;
#                       `0` is unbounded); unset keeps Nitro's default.
#   AGG_ROWS=<n>        Build `n` aggregation rows at startup (default 0: none, so `rss.sh` counts
#                       nothing) and serve `/aggregate?n=<N>&op=<sum|mean|groupby>` over the first N
#                       of them (#590), in every mode: a plain loop in the handler, answering one
#                       number or 100 key => sum pairs as JSON. The kernel and the generator are in
#                       `aggregate.jl`, shared with `suite/aggregate.jl` and mirrored in `go/`.
#                       Nitro with WORKERS=1 also takes `&queue=1`: the same op submitted to the
#                       `/cpu_job` queue, answered 202, and counted by `/jobs`. `&yield=<ms>` runs
#                       the loop with a `yield()` every <ms> in the handler (§5's fallback; Go
#                       has no twin, it preempts).
#   HOLDS=0|1           Nitro only: also serve the largest holds of #588's inventory as routes,
#                       so `stall.sh` can keep K of them in flight: `GET /hold/json` answers
#                       `Res.json` of a ~12 MB untyped `JSON.Object` parsed once at startup (the
#                       `write_dict_10mb` row); `POST /hold/json_typed` binds the request's body
#                       with `json(req, T; max_fields = 0)` (the `json_typed_10mb` row when it is
#                       sent `rows_body.jl`'s 12 MB body) and answers `ok <rows>`;
#                       `POST /hold/multipart` parses the request's multipart body with `getfiles`
#                       (the `multipart_64mib` row when it is sent a 64 MiB body) and answers
#                       `ok <parts>`; `GET /hold/file` is
#                       `Res.file(req, HOLD_FILE; stream = false)`, the whole-file read
#                       (`file_100mib`), and `GET /hold/file_stream` the same with
#                       `stream = true`, the negative control (`file_100mib_stream_read`).
#   STATIC=0|1          Nitro only: also mount a temp folder holding one 2 KiB `a.txt` with
#                       `staticfiles(app, dir, "static")` (the default `:eager` cache), so
#                       `GET /static/a.txt` is a warm static hit to compare with `/plaintext` (#549).
#   HOLD_FILE=<path>    The file the two `/hold/file*` routes serve. Default
#                       `bench/results/hold-100mib.bin`, written (100 MiB of random bytes) when
#                       missing and read once at startup, so it is in page cache.
#   PARK=timer|event    What the main task parks on once serving: a never-firing `Timer` (the
#                       default) or a `Base.Event`, which is not a libuv handle (#598, `wake.sh`).
#   GUARD=0|1           Hold one extra `Timer(typemax(Int32))` for the process's life: the
#                       workaround for JuliaLang/julia#63882 that #598 asks `serve()` to adopt.
#   PRELOAD="Pkg ..."   Load these packages before serving, so `rss.sh` can measure what one adds
#                       to the process (PRELOAD=PormG also loads NitroPormGExt). The project
#                       passed to `--project` must have them; the bench env does not.
#   DB=postgres|sqlite  With PRELOAD="PormG LibPQ" (or "PormG SQLite") and the `db/` env, also serve
#                       `/db`, `/queries?n=`, `/updates?n=` and `/db_wait?ms=` through PormG, in
#                       every mode (#589). `db/world.jl` has the routes and the DB_* knobs, and
#                       `db/seed.jl` writes the table; `run.sh` and `stall.sh` set all of it from DB.
#   PROBE=1             Stamp every request `go/fairness -stamp` sends at the connection task, the
#                       handler task's start, the handler's return and the end of the write, and
#                       answer the rows at `/probe` (#618; see `probe_begin`). PROBE_CAP rows at
#                       most (default 10^6). Off by default: a throughput run carries none of it.
#
# Run with `julia --project=bench -t 8 bench/socket/server.jl`. Every mode answers the same routes
# with the same bodies, so the stacks differ only in what serves them: `/plaintext`, `/json`,
# `/health`, `/cpu`, and `/lag`. `/lag` reports how late a `sleep(0.01)` loop on the `:default`
# pool woke since the previous `/lag` (p50/p99/max in ms, then resets) -- what a `Timer`-driven
# deadline, such as a Workers timeout, sees while the pool is busy (#491). `/gc` answers every
# field of `Base.gc_num()` as JSON, so a script can take the GC's counters before and after a run.
# The Nitro modes also answer `/mem` (#728): after a full collection, `Base.gc_live_bytes()`,
# `Base.jit_total_bytes()`, the `Base.summarysize` of the app's router, route middleware and chain
# records (0 where a build has no such field) and of the whole `App`, and the size of the Nitro
# package image the process loaded. It collects, so read `VmRSS` before calling it.

#   VARIANT=<v>         Include `bench/tasks/multiq_variant.jl` with that VARIANT (#618): a runtime patch
#                       of Base's scheduler, loaded by this process only (see that file's header).
#                       Unset (the default), the file is never included. It is included BEFORE
#                       `using HTTP`, and has to be: Reseau's `__init__` starts its poller as a foreign
#                       thread that enters Julia once and loops for the life of the process, so its
#                       world is the one current when it started, and it wakes every socket waiter
#                       with `schedule(task)`. Started before the patch, it would insert with the
#                       build's own `multiq_insert` for good. `LOAD_ORDER=http_first` loads HTTP.jl
#                       first anyway, only as the negative control of that claim.
#   MODE=bare_marked    `bare_spawn` with the per-request task made by `spawn_marked(…, :default)`:
#                       the request task is marked (class F) and nothing else is, not the connection
#                       tasks, not anything HTTP.jl creates. Under a VARIANT that marks no handler
#                       (A, M-none, C, unset) it starts `bare_spawn`'s own code.
#   MODE=bare_marked_listen  `bare_marked` with `HTTP.listen!` called from a marked task (#618, the
#                       `8,0` diagnostic): at `N,0` the accept loop and every connection task are
#                       then descendants of a marked task (class R under -g); at `N,1` they are
#                       interactive-pool tasks, which are never classed, so it is `bare_marked`.
#                       Under VALIDATE `/mq` reports the descendants (`desc`) instead of asserting 0.
#   VALIDATE=1          With VARIANT: the variant's asserts and probes run before serving, and
#                       `/mq` answers the classification counts since its previous call (marked
#                       spawns, how many carried the probe's `X-Conn`, the F and R counts, inserts by
#                       a thread outside the pools (Reseau's poller), class bits seen in stock's heaps, what is left
#                       queued) with the variant's own checks' verdict. Under a -g variant also
#                       `group_per_tid`: per `:default` thread, what -g's pop saw (two-sided and
#                       one-sided pops, missed L pops), the time run on each side against the
#                       share's credited time, pops by structure, and the queues' sampled depth.
#   `/sleep?ms=<m>`     Every bare mode: the handler sleeps m ms (a handler that waits instead of
#                       computing).
#   MIX=1               Every bare mode (cell 4): `/mix?on=1` starts unmarked fib_fine runs (fib(42)
#                       with tasks down to 12, bench/tasks/mixed_cell.jl's) looping on `:default`,
#                       `/mix?on=0` stops them, waits for the run in progress, and answers the runs
#                       that ended in between and their walls. A controller task started before
#                       serving spawns the loop, so it is unmarked even when the `/mix` request is.

const VARIANT_SET = haskey(ENV, "VARIANT")
const LOAD_ORDER  = get(ENV, "LOAD_ORDER", "variant_first")
LOAD_ORDER in ("variant_first", "http_first") || error("LOAD_ORDER must be variant_first or http_first")
VARIANT_SET && LOAD_ORDER == "variant_first" && include(joinpath(@__DIR__, "..", "tasks", "multiq_variant.jl"))

using HTTP
using JSON

VARIANT_SET && LOAD_ORDER == "http_first" && include(joinpath(@__DIR__, "..", "tasks", "multiq_variant.jl"))
# Whether `bare_marked` marks its request task, and whether `/mq` has counts to answer.
const MARK_REQ    = VARIANT_SET && MARK_HANDLERS
const MQ_VALIDATE = VARIANT_SET && MULTIQ_VALIDATE && MULTIQ_FIFO

const MODE       = get(ENV, "MODE", "nitro")
# `spike` / `spike_notimeouts` (#1017): the same app and `serve` keywords as `nitro` /
# `nitro_notimeouts`. Until #1021 step 9 they ran Nitro's own HTTP/1.1 loop (`Nitro._serve_h1`) where
# `nitro` ran HTTP.jl's server; since step 9 `serve` is the loop, so they are the same server, kept
# so the scripts that name them still run.
const SPIKE_MODE = MODE in ("spike", "spike_notimeouts")
# `h1` / `h1_notimeouts` (#1021 step 7): the same server as `spike`, but WITHOUT H1Bench, so nothing
# outside Nitro's own package image warms the loop (`_serve_h1` on a checkout before #1021 step 9,
# `serve` from it on). That is what step 7
# measures: on a commit before it the loop is cold here, and from it on Nitro's workload warms it.
# Run it from another checkout with `BASE_ROOT` (`first_request.sh`, `run.sh`), which takes this
# script and that checkout's Nitro.
const H1_MODE = MODE in ("h1", "h1_notimeouts")
const LOOP_MODE = SPIKE_MODE || H1_MODE
# bench/h1-conn-budget: `nitro_vdl`, `nitro_vcoarse`, `nitro_vmove` are `nitro` with the connection
# loop's variant set before `serve` (`Nitro.Core._H1_CONN_VARIANT`); `nitro_vmain` sets `:main`
# explicitly. H1PROBE=1 turns on the loop's per-step probe, read and reset at `/h1probe`.
const H1_VARIANT_MODE = MODE in ("nitro_vmain", "nitro_vdl", "nitro_vcoarse", "nitro_vmove")
const H1PROBE = get(ENV, "H1PROBE", "0") == "1"
const NITRO_MODE = MODE in ("nitro", "nitro_log", "nitro_notimeouts") || LOOP_MODE || H1_VARIANT_MODE

# Only where it is used, so a `bare_*` process has no Nitro in it at all: `rss.sh` reports that
# mode as the HTTP.jl-only floor (#451), and a loaded-but-idle Nitro would be counted in it.
NITRO_MODE && @eval using Nitro
# H1Bench is a package with its own precompile workload, as HTTP.jl's server path is in Nitro's
# (#1017): loaded from its own project, stacked on this one, so bench/Project.toml does not change.
if SPIKE_MODE
    push!(LOAD_PATH, joinpath(@__DIR__, "..", "h1_server"))
    @eval using H1Bench
end
# NITRO_WAKE_GUARD=0 (#609): `serve()` holds no wake guard on any version. On a 1.13.x the gate
# (`_needs_wake_guard`, src/context.jl) covers, `serve()` holds its own never-firing Timer, so
# without this `wake.sh`'s `<ch>/event/0` config still has a live Timer and passes vacuously.
if NITRO_MODE && get(ENV, "NITRO_WAKE_GUARD", "1") == "0"
    @eval Nitro.Core.AppContext _needs_wake_guard(v::VersionNumber = VERSION) = false
    @info "bench: serve()'s wake guard disabled" needs = Nitro.Core.AppContext._needs_wake_guard()
end
# FILLER_ROUTES / ROUTE_MW: the route table's size and middleware shape (#718); see the file.
NITRO_MODE && include(joinpath(@__DIR__, "..", "route_table.jl"))

const PORT      = parse(Int, get(ENV, "PORT", "8080"))
# BACKLOG: the bare modes' accept queue, `HTTP.listen!(…; backlog)`, default HTTP.jl's own 128 (#618).
const BACKLOG   = parse(Int, get(ENV, "BACKLOG", "128"))
const ACCESS_LOG = get(ENV, "ACCESS_LOG", "0") == "1" || MODE == "nitro_log"
const PROFILE_S  = parse(Float64, get(ENV, "PROFILE", "0"))
const WARMUP_S   = parse(Float64, get(ENV, "WARMUP", "8"))
const CPU_MS     = parse(Float64, get(ENV, "CPU_MS", "50"))
const YIELD_MS   = parse(Float64, get(ENV, "YIELD_MS", "2"))
const JOB_MS     = parse(Float64, get(ENV, "JOB_MS", "500"))
const WORKERS    = get(ENV, "WORKERS", "0") == "1"
const LAG        = get(ENV, "LAG", "0") == "1"
const LOGIN      = get(ENV, "LOGIN", "0") == "1"
const HOLDS      = get(ENV, "HOLDS", "0") == "1"
const STATIC     = get(ENV, "STATIC", "0") == "1"
const AGG_ROWS   = parse(Int, get(ENV, "AGG_ROWS", "0"))
const BURST_K    = parse(Int, get(ENV, "BURST_K", string(max(Threads.nthreads(:default) - 2, 1))))

for pkg in split(get(ENV, "PRELOAD", ""))
    @eval using $(Symbol(pkg))
end

# The database routes (#589), only when PormG was preloaded: `db/world.jl` says what they serve.
const DB_ROUTES = isdefined(Main, :PormG)
DB_ROUTES && include(joinpath(@__DIR__, "db", "world.jl"))

const PLAINTEXT = "Hello, World!"
json_body() = JSON.json(Dict("message" => "Hello, World!"))

# `/links` and `/links_prebuilt`: 20 links, one per line, each from `link(i)`.
function links_body(link::F) where {F}
    io = IOBuffer()
    for i in 1:20
        println(io, link(i))
    end
    return String(take!(io))
end

# `/query?id=7&name=bench`, Nitro modes only: a `Query{T}` bind of a `@kwdef` struct, so typed
# binding (`struct_builder`, #537) is on the measured path next to `/plaintext` and `/json`.
Base.@kwdef struct QueryArgs
    id::Int = 0
    name::String = ""
end
# Evaluated only where Nitro is loaded: a closure's argument types are resolved when the function
# around it is defined, so `Query{QueryArgs}` written inside `start_nitro` stops every `bare_*`
# process at load with an `UndefVarError`.
NITRO_MODE && @eval query_route() = (req, q::Query{QueryArgs}) -> Res.send(q.payload.name)

include(joinpath(@__DIR__, "aggregate.jl"))
const AGG_DATA = agg_rows(AGG_ROWS)

# `(n, op)` from the query's strings, or `nothing` when either is not one `/aggregate` serves.
function agg_params(n_str, op_str)::Union{Nothing, Tuple{Int, String}}
    n = n_str === nothing ? nothing : tryparse(Int, n_str)
    (n === nothing || !(1 <= n <= length(AGG_DATA))) && return nothing
    op_str in ("sum", "mean", "groupby") || return nothing
    return n, String(op_str)
end

# `&yield=<ms>`: 0 (the plain loop) when absent; `nothing` when it is not a positive number.
function agg_yield_ms(y_str)::Union{Nothing, Float64}
    y_str === nothing && return 0.0
    y = tryparse(Float64, y_str)
    return y === nothing || !(y > 0) ? nothing : y
end

gc_body() = let g = Base.gc_num()
    JSON.json(Dict(string(f) => getfield(g, f) for f in fieldnames(typeof(g))))
end

function mem_body(app)
    GC.gc(true)
    svc = app.service
    field_bytes(f) = hasproperty(svc, f) ? Base.summarysize(getproperty(svc, f)) : 0
    origin = get(Base.pkgorigins, Base.PkgId(Nitro), nothing)
    ji = origin === nothing ? nothing : origin.cachepath
    so = ji === nothing ? "" : string(splitext(ji)[1], ".", Base.Libc.Libdl.dlext)
    return JSON.json(Dict(
        "gc_live_bytes"    => Base.gc_live_bytes(),
        "jit_total_bytes"  => Base.jit_total_bytes(),
        "router_bytes"     => field_bytes(:router),
        "middleware_bytes" => field_bytes(:custommiddleware),
        "chains_bytes"     => field_bytes(:route_chains),
        "app_bytes"        => Base.summarysize(app),
        "pkgimage_bytes"   => isfile(so) ? filesize(so) : 0,
    ))
end

# PROBE=1 (#618): where a slow request's time went. `go/fairness -stamp` tags every request with
# `X-Conn` (its connection), `X-Seq` (its number on that connection) and `X-Sent` (the client's
# wall clock at send, ns). The server stamps the same wall clock at four points:
#   conn   the connection task has the request head, before any spawn (0 in `nitro`: that point
#          is inside `serve()`, and the bench does not edit src/);
#   start  the task that runs the handler starts: the spawned task, the pool task, or the
#          connection task itself in `bare_nospawn`;
#   hend   the handler has returned its response, before the write;
#   done   the response is written.
# `/probe` answers every row as TSV (conn, seq, sent, conn, start, hend, done) and empties the
# buffer. Requests without `X-Conn` (warm-up, `/health`, `/probe`) are not recorded. Client and
# server read the same clock on one box; `time()` resolves microseconds.
const PROBE     = get(ENV, "PROBE", "0") == "1"
const PROBE_CAP = PROBE ? parse(Int, get(ENV, "PROBE_CAP", "1000000")) : 0
const PROBE_BUF = zeros(Int64, 7, PROBE_CAP)
const PROBE_N   = Threads.Atomic{Int}(0)

mutable struct ProbeRec
    const conn::Int64
    const seq::Int64
    const sent::Int64
    t_conn::Int64
    t_start::Int64
    t_hend::Int64
end

wall_ns() = round(Int64, time() * 1e9)

function probe_begin(stream::HTTP.Stream, on_conn_task::Bool)::Union{Nothing, ProbeRec}
    PROBE || return nothing
    req = stream.message
    c = tryparse(Int64, Nitro.header(req, "X-Conn", ""))
    c === nothing && return nothing
    now = wall_ns()
    return ProbeRec(c, something(tryparse(Int64, Nitro.header(req, "X-Seq", "")), -1),
                    something(tryparse(Int64, Nitro.header(req, "X-Sent", "")), 0),
                    on_conn_task ? now : 0, now, 0)
end
# On the task about to run the handler, which is where `probe_hend!` looks for the record.
function probe_started!(rec::ProbeRec)
    rec.t_start = wall_ns()
    task_local_storage(:bench_probe, rec)
    return nothing
end
probe_started!(::Nothing) = nothing
function probe_hend!()
    PROBE || return nothing
    rec = get(task_local_storage(), :bench_probe, nothing)
    rec isa ProbeRec && (rec.t_hend = wall_ns())
    return nothing
end
function probe_done!(rec::ProbeRec)
    t_done = wall_ns()
    task_local_storage(:bench_probe, nothing)
    i = Threads.atomic_add!(PROBE_N, 1) + 1
    i <= PROBE_CAP || return nothing
    for (row, v) in enumerate((rec.conn, rec.seq, rec.sent, rec.t_conn, rec.t_start, rec.t_hend, t_done))
        @inbounds PROBE_BUF[row, i] = v
    end
    return nothing
end
probe_done!(::Nothing) = nothing
# Call it between runs: a request still in flight could land in a row being read.
function probe_body()::String
    n = min(Threads.atomic_xchg!(PROBE_N, 0), PROBE_CAP)
    io = IOBuffer()
    for i in 1:n
        join(io, view(PROBE_BUF, :, i), '\t')
        write(io, '\n')
    end
    return String(take!(io))
end

# Compute for `ms` without reaching a yield point: `time_ns` is a plain clock read. Julia does not
# preempt, so this holds its thread for the whole duration, which is the case #491 asks about.
# `GC.safepoint()` is not a yield point, but it lets a collection proceed: a loop that never
# allocates otherwise holds up every stop-the-world GC, which stalls ALL threads, the interactive
# one included, and would make every thread layout look equally slow for a reason that is not
# scheduling. A real handler allocates and reaches safepoints anyway.
function burn(ms::Float64)::Float64
    deadline = time_ns() + round(UInt64, ms * 1e6)
    x = 0.0
    while time_ns() < deadline
        x = sin(x + 1.0)
        GC.safepoint()
    end
    return x
end
cpu_body() = string("ok ", burn(CPU_MS) > 2.0)   # never true; keeps `burn` from being elided

# `burn`, with a `yield()` every `every_ms`: the cooperative mitigation for a CPU-bound handler
# (#467). Same clock-read loop otherwise, so the two differ only in the yield.
function burn_yielding(ms::Float64, every_ms::Float64)::Float64
    now = time_ns()
    deadline = now + round(UInt64, ms * 1e6)
    step = round(UInt64, every_ms * 1e6)
    next = now + step
    x = 0.0
    while (now = time_ns()) < deadline
        x = sin(x + 1.0)
        GC.safepoint()
        if now >= next
            yield()
            next = time_ns() + step
        end
    end
    return x
end
cpu_yield_body() = string("ok ", burn_yielding(CPU_MS, YIELD_MS) > 2.0)

# How late a 10 ms sleep on the `:default` pool wakes. Every mode can start it (LAG=1), so modes
# stay alike.
const LAG_LOCK = ReentrantLock()
const LAG_MS   = Float64[]
function lag_probe()
    while true
        t0 = time_ns()
        sleep(0.01)
        late = (time_ns() - t0) / 1e6 - 10.0
        lock(() -> push!(LAG_MS, late), LAG_LOCK)
    end
end
function lag_body()
    samples = lock(LAG_LOCK) do
        s = copy(LAG_MS); empty!(LAG_MS); s
    end
    isempty(samples) && return JSON.json(Dict("n" => 0))
    sort!(samples)
    q(p) = round(samples[clamp(ceil(Int, p * length(samples)), 1, length(samples))]; digits = 2)
    return JSON.json(Dict("n" => length(samples), "p50" => q(0.5), "p99" => q(0.99),
                          "max" => round(samples[end]; digits = 2)))
end

# MODE=bare_scoped (#782): one key, bound to a mutable object every request shares, as Nitro's
# `RequestScope` is (#444), so the scope holds one insert and no box. Nothing reads it.
using Base.ScopedValues: ScopedValue, @with
mutable struct BenchScope
    const n::Int
end
const BARE_SCOPED       = MODE == "bare_scoped"
const BENCH_SCOPE       = ScopedValue{BenchScope}(BenchScope(0))
const BENCH_SCOPE_VALUE = BenchScope(1)

# MIX=1 (cell 4, #618): the unmarked background load of bench/tasks/mixed_cell.jl, in the server.
const MIX = get(ENV, "MIX", "0") == "1"
mix_sfib(n::Int) = n <= 1 ? n : mix_sfib(n - 1) + mix_sfib(n - 2)
function mix_pfib(n::Int, cut::Int)
    n <= max(cut, 1) && return mix_sfib(n)
    t = Threads.@spawn mix_pfib(n - 2, cut)
    return mix_pfib(n - 1, cut) + fetch(t)::Int
end
const MIX_CTL = Channel{Tuple{Bool,Channel{String}}}(1)
# Runs in a task the main task spawns before serving: everything it spawns is unmarked.
function mix_controller()
    running = Threads.Atomic{Bool}(false)
    walls = Float64[]
    loop = nothing
    for (on, reply) in MIX_CTL
        if on && loop === nothing
            running[] = true
            empty!(walls)
            loop = Threads.@spawn :default while running[]
                t0 = time_ns()
                r = fetch(Threads.@spawn :default mix_pfib(42, 12))::Int
                push!(walls, (time_ns() - t0) / 1e9)
                r == 267914296 || error("mix: fib_fine returned $r")
            end
            put!(reply, "{\"on\":true}")
        elseif !on && loop !== nothing
            running[] = false
            wait(loop)
            loop = nothing
            w = sort(walls)
            put!(reply, JSON.json(Dict("runs" => length(w), "median_s" => isempty(w) ? NaN : w[cld(length(w), 2)],
                                       "walls_s" => walls)))
        else
            put!(reply, "{\"noop\":true}")
        end
    end
end
MIX && errormonitor(Threads.@spawn :default mix_controller())

function bare_handler(req::Request)::Response
    target = req.target
    target == "/plaintext" && return Response(200, ["Content-Type" => "text/plain; charset=utf-8"], PLAINTEXT)
    target == "/json"      && return Response(200, ["Content-Type" => "application/json"], json_body())
    target == "/health"    && return Response(200, "ok")
    target == "/cpu"       && return Response(200, cpu_body())
    target == "/cpu_yield" && return Response(200, cpu_yield_body())
    target == "/lag"       && return Response(200, ["Content-Type" => "application/json"], lag_body())
    target == "/gc"        && return Response(200, ["Content-Type" => "application/json"], gc_body())
    target == "/probe"     && return Response(200, ["Content-Type" => "text/tab-separated-values"], probe_body())
    target == "/mq"        && return Response(200, ["Content-Type" => "application/json"], mq_body())
    if MIX && startswith(target, "/mix")
        reply = Channel{String}(1)
        put!(MIX_CTL, (occursin("on=1", target), reply))
        return Response(200, ["Content-Type" => "application/json"], take!(reply))
    end
    if startswith(target, "/sleep")
        ms = tryparse(Float64, something(get(HTTP.URIs.queryparams(HTTP.URIs.URI(target)), "ms", nothing), ""))
        (ms === nothing || !(ms > 0)) && return Response(400, "bad ms")
        sleep(ms / 1000)
        return Response(200, ["Content-Type" => "text/plain; charset=utf-8"], PLAINTEXT)
    end
    if startswith(target, "/aggregate")
        query = HTTP.URIs.queryparams(HTTP.URIs.URI(target))
        parsed = agg_params(get(query, "n", nothing), get(query, "op", nothing))
        yield_ms = agg_yield_ms(get(query, "yield", nothing))
        (parsed === nothing || yield_ms === nothing) && return Response(400, "bad n, op or yield")
        return Response(200, ["Content-Type" => "application/json"], agg_body(AGG_DATA, parsed..., yield_ms))
    end
    if DB_ROUTES
        resp = BARE_SCOPED ? (@with BENCH_SCOPE => BENCH_SCOPE_VALUE db_bare(target)) : db_bare(target)
        resp === nothing || return resp
    end
    return Response(404)
end

# `bare_handler` with the probe's `hend` stamp after it (PROBE=1 only).
function probed_bare_handler(req::Request)::Response
    resp = bare_handler(req)
    probe_hend!()
    return resp
end

# `timeouts = true` (MODE=bare_timeouts): the values are Nitro's `DEFAULT_READ_HEADER_TIMEOUT_SECONDS`
# and `DEFAULT_IDLE_TIMEOUT_SECONDS` (src/constants.jl), written out because a bare process loads
# no Nitro.
function start_bare(spawn::Bool; timeouts::Bool = false)
    inner = HTTP.streamhandler(PROBE ? probed_bare_handler : bare_handler)
    handler = if !PROBE
        spawn ? (stream -> wait(Threads.@spawn inner(stream))) : inner
    elseif spawn
        function (stream)
            rec = probe_begin(stream, true)
            wait(Threads.@spawn begin
                probe_started!(rec)
                inner(stream)
                probe_done!(rec)
            end)
        end
    else
        function (stream)
            rec = probe_begin(stream, true)
            probe_started!(rec)
            inner(stream)
            probe_done!(rec)
        end
    end
    timeouts && return HTTP.listen!(handler, "127.0.0.1", PORT; backlog = BACKLOG, read_header_timeout = 15.0, idle_timeout = 120.0)
    return HTTP.listen!(handler, "127.0.0.1", PORT; backlog = BACKLOG)
end

# VALIDATE only (#618): the marked spawns `bare_marked` made, and how many of them were requests the
# probe stamped (they carried `X-Conn`). Timed runs touch neither.
const MQ_MARKED  = Threads.Atomic{Int}(0)
const MQ_STAMPED = Threads.Atomic{Int}(0)
const MQ_LAST    = Ref((marked = 0, stamped = 0))
const MQ_BEFORE  = Ref{Any}(nothing)
# bare_marked_listen: the listener's marked task is one more root, counted by the first `/mq`.
const LISTEN_MARKED   = MODE == "bare_marked_listen" && MARK_REQ
const MQ_LISTEN_ROOTS = Ref(LISTEN_MARKED ? 1 : 0)
# -g under VALIDATE: the per-thread counts at the previous `/mq` (`multiq_group_counts`).
const MQ_GBEFORE = Ref{Any}(nothing)

# `/mq`: the counts since the previous `/mq`, and the variant's own verdict on them. Called once
# the client has every response, so nothing but this request is in flight: the request is marked
# too, and its spawn, its insert and its pop are all counted before this runs, so it balances.
function mq_body()::String
    if !MQ_VALIDATE
        d = Dict{String, Any}("counts" => false, "variant" => get(ENV, "VARIANT", ""),
                              "validate" => get(ENV, "VALIDATE", "0"))
        # C (and the other variants without classes) under VALIDATE: its own end check (nothing
        # in the build's heaps, its own heaps empty) and the calls into the new code per `:default`
        # tid. Its order assert runs inside every pop, and aborts the process if it fails.
        if VARIANT_SET && MULTIQ_VALIDATE
            d["calls_per_default_tid"] = multiq_variant_calls()[Threads.threadpooltids(:default)]
            d["verdict"] = try
                multiq_variant_check()
                "ok"
            catch e
                sprint(showerror, e)
            end
        end
        return JSON.json(d)
    end
    P = PARTR
    marked, stamped = MQ_MARKED[], MQ_STAMPED[]
    last = MQ_LAST[]
    MQ_LAST[] = (; marked, stamped)
    before = MQ_BEFORE[]
    now = multiq_fifo_counts()
    MQ_BEFORE[] = now
    d = Dict{String, Any}(string(k) => getfield(now, k) - getfield(before, k) for k in _F_FIELDS)
    d["marked_spawns"] = marked - last.marked
    d["marked_stamped"] = stamped - last.stamped
    d["f_queued"] = partr_f_queued()
    d["r_queued"] = partr_r_queued()
    d["stock_default_queued"] = sum((h.ntasks for h in P.heaps[P.f_tpid + 1]); init = 0)
    d["foreign_tids"] = [t for t in 1:Int(Threads.maxthreadid()) if Threads.threadpool(t) === :foreign]
    d["overflow_tids"] = Int(Threads.maxthreadid()) - multiq_f_nslots()
    d["variant"] = MULTIQ_VARIANT
    d["load_order"] = LOAD_ORDER
    d["mode"] = MODE
    roots = MQ_LISTEN_ROOTS[]
    MQ_LISTEN_ROOTS[] = 0
    d["listen_roots"] = roots
    # -g under VALIDATE (#618, the `8,0` diagnostic): per `:default` thread, the counts since the
    # previous `/mq` (peaks: since then, not differenced), with the clock's cycles per ms and the
    # weight, so the reader converts cycles and reads the share against w = GROUP_W4/4.
    if FIFO_GROUP
        gnow = multiq_group_counts()
        gb = MQ_GBEFORE[]
        MQ_GBEFORE[] = gnow
        peaks = (:dl_peak, :dq_peak, :dh_peak)
        d["group_per_tid"] = Dict(string(tid) => Dict(string(k) => (k in peaks || gb === nothing) ? getfield(v, k) :
                                                      getfield(v, k) - getfield(gb[tid], k) for k in keys(v))
                                  for (tid, v) in gnow)
        multiq_group_reset_peaks!()
        d["cycles_per_ms"] = SHARE_CYCLES_PER_MS
        d["group_w4"] = GROUP_W4
        d["group_w"] = GROUP_W
    end
    verdict = try
        # bare_marked_listen: the descendants (the accept loop, one per connection, whatever else
        # `listen!` spawns) are reported in `desc`, not asserted; the listener is one more root.
        multiq_fifo_check("server /mq", before; f_first = MARK_REQ ? d["marked_spawns"] + roots : 0,
                          desc = LISTEN_MARKED ? nothing : 0)
        multiq_variant_check()
        "ok"
    catch e
        sprint(showerror, e)
    end
    d["verdict"] = verdict
    return JSON.json(d)
end

# MODE=bare_marked under a variant that marks handlers: `start_bare(true)`'s two closures with the
# spawn made by `spawn_marked(…, :default)`, which builds the task as `Threads.@spawn` does
# (`Task(f)`, not sticky, the `:default` pool) and sets the mark. Nothing else changes.
function start_bare_marked()
    inner = HTTP.streamhandler(PROBE ? probed_bare_handler : bare_handler)
    handler = if !PROBE
        function (stream)
            MQ_VALIDATE && Threads.atomic_add!(MQ_MARKED, 1)
            wait(spawn_marked(() -> inner(stream), :default))
        end
    else
        function (stream)
            rec = probe_begin(stream, true)
            if MQ_VALIDATE
                Threads.atomic_add!(MQ_MARKED, 1)
                rec === nothing || Threads.atomic_add!(MQ_STAMPED, 1)
            end
            wait(spawn_marked(() -> begin
                probe_started!(rec)
                inner(stream)
                probe_done!(rec)
            end, :default))
        end
    end
    # MODE=bare_marked_listen (#618, the `8,0` diagnostic): `listen!` is called from a marked task,
    # so by the class rule the accept loop and every connection task HTTP.jl spawns from it are
    # descendants (class R under -g) whenever they land on `:default` (at `N,0`: HTTP.jl spawns
    # them with `Threads.@spawn :interactive`, which falls back to `:default` with no interactive
    # thread). At `N,1` they are interactive-pool tasks, which the rule never classes, so this mode
    # is `bare_marked` there. Each request task keeps its own mark and stays a root.
    LISTEN_MARKED && return fetch(spawn_marked(() -> HTTP.listen!(handler, "127.0.0.1", PORT; backlog = BACKLOG), :default))
    return HTTP.listen!(handler, "127.0.0.1", PORT; backlog = BACKLOG)
end

# One reusable hand-off per CONNECTION (a connection serves one request at a time), kept in the
# connection task's storage: the pool side allocates no task and no event per request, which is
# the whole point of a pool. `stream` is untyped, one dynamic call per request -- tens of
# nanoseconds against a spawn's microseconds, and it errs in the spawn's favour.
mutable struct PoolSlot
    stream::Any
    err::Any
    rec::Union{Nothing, ProbeRec}
    const done::Base.Event
    PoolSlot() = new(nothing, nothing, nothing, Base.Event(true))   # autoreset: reusable
end

function start_bare_pool()
    inner = HTTP.streamhandler(PROBE ? probed_bare_handler : bare_handler)
    n = parse(Int, get(ENV, "POOL", string(Threads.nthreads(:default))))
    jobs = Channel{PoolSlot}(Inf)
    for _ in 1:n
        Threads.@spawn :default for slot in jobs
            PROBE && probe_started!(slot.rec)
            try
                inner(slot.stream)
            catch e
                slot.err = e
            end
            PROBE && probe_done!(slot.rec)
            notify(slot.done)
        end
    end
    handler = function (stream)
        slot = get!(PoolSlot, task_local_storage(), :bench_pool_slot)::PoolSlot
        slot.stream = stream
        slot.err = nothing
        PROBE && (slot.rec = probe_begin(stream, true))
        put!(jobs, slot)
        wait(slot.done)
        slot.stream = nothing
        slot.err === nothing || throw(slot.err)
        return nothing
    end
    return HTTP.listen!(handler, "127.0.0.1", PORT; backlog = BACKLOG)
end

# The loop probe's sums since the last read, per step over every thread, then reset; with the
# cost of one `time_ns()` stamp measured here (1e6 back to back), for the probe's own overhead.
const H1P_NAMES = ("hdr_dl", "head", "pre", "body", "build", "spawn", "wait", "clear", "post", "idle_dl", "fill")
function h1probe_body()
    acc = Nitro.Core._H1_PROBE_ACC[]
    sums = vec(sum(acc; dims = 2))
    fill!(acc, 0)
    t0 = time_ns(); x = UInt64(0)
    for _ in 1:1_000_000
        x += time_ns()
    end
    stamp_ns = (time_ns() - t0) / 1e6
    d = Dict{String, Any}("count" => sums[16], "stamp_ns" => stamp_ns, "x" => x % 7,
                          "variant" => string(Nitro.Core._H1_CONN_VARIANT[]))
    # The sampled requests' per-step median and p90 (every 8th request on each connection).
    ns = min(Threads.atomic_xchg!(Nitro.Core._H1_PROBE_NSAMPLES, 0), size(Nitro.Core._H1_PROBE_SAMPLES[], 2))
    smp = Nitro.Core._H1_PROBE_SAMPLES[]
    d["samples"] = ns
    for (i, n) in enumerate(H1P_NAMES)
        ns == 0 && break
        v = sort!(smp[i, 1:ns])
        d[n * "_p50"] = v[cld(ns, 2)]
        d[n * "_p90"] = v[cld(9 * ns, 10)]
    end
    for (i, n) in enumerate(H1P_NAMES)
        d[n] = sums[i]
    end
    return JSON.json(d)
end

function start_nitro()
    app = App()
    urlpatterns(app, "",
        path("/plaintext", req -> Res.send(PLAINTEXT); method = "GET"),
        path("/json",      req -> Res.send(json_body(); content_type = "application/json"); method = "GET"),
        path("/health",    req -> Res.send("ok"); method = "GET"),
        path("/cpu",       req -> Res.send(cpu_body()); method = "GET"),
        path("/cpu_yield", req -> Res.send(cpu_yield_body()); method = "GET"),
        path("/lag",       req -> Res.send(lag_body(); content_type = "application/json"); method = "GET"),
        path("/gc",        req -> Res.send(gc_body(); content_type = "application/json"); method = "GET"),
        path("/probe",     req -> Res.send(probe_body(); content_type = "text/tab-separated-values"); method = "GET"),
        path("/mem",       req -> Res.send(mem_body(app); content_type = "application/json"); method = "GET"),
        path("/query",     query_route(); method = "GET"),
        # `/links` reverses 20 links with `url`, as a page template would; `/links_prebuilt`
        # prints the same body by hand, so the gap is `url` alone (#557).
        path("/items/<int:id>", (req, id::Int) -> Res.send("item"); method = "GET", name = "item"),
        path("/links",     req -> Res.send(links_body(i -> url(app, "item"; id = i))); method = "GET"),
        path("/links_prebuilt", req -> Res.send(links_body(i -> string("/items/", i))); method = "GET"),
    )
    if H1PROBE
        urlpatterns(app, "", path("/h1probe", req -> Res.send(h1probe_body(); content_type = "application/json"); method = "GET"))
    end
    H1_VARIANT_MODE && (Nitro.Core._H1_CONN_VARIANT[] = Symbol(MODE[8:end]))
    if H1PROBE
        Nitro.Core._H1_PROBE_ACC[] = zeros(Int64, 16, Threads.maxthreadid())
        Nitro.Core._H1_PROBE_SAMPLES[] = zeros(Int64, 11, 400_000)
        Nitro.Core._H1_PROBE[] = true
    end
    if HOLDS
        hold_json, hold_json_typed, hold_multipart, hold_file, hold_file_stream = hold_routes()
        urlpatterns(app, "",
            path("/hold/json",        hold_json; method = "GET"),
            path("/hold/json_typed",  hold_json_typed; method = "POST"),
            path("/hold/multipart",   hold_multipart; method = "POST"),
            path("/hold/file",        hold_file; method = "GET"),
            path("/hold/file_stream", hold_file_stream; method = "GET"),
        )
    end
    if STATIC
        static_dir = mktempdir()
        write(joinpath(static_dir, "a.txt"), repeat("a", 2048))
        staticfiles(app, static_dir, "static")
    end
    if LOGIN
        login, login_bcrypt = login_routes()
        urlpatterns(app, "",
            path("/login",        login; method = "GET"),
            path("/login_bcrypt", login_bcrypt; method = "GET"),
        )
    end
    agg_job = nothing
    if WORKERS
        burst, cpu_job, jobs, agg_job = worker_routes()
        urlpatterns(app, "",
            path("/burst",   burst; method = "GET"),
            path("/cpu_job", cpu_job; method = "GET"),
            path("/jobs",    jobs; method = "GET"),
        )
    end
    urlpatterns(app, "", path("/aggregate", aggregate_route(agg_job); method = "GET"))
    bench_routes!(app)
    DB_ROUTES && db_routes!(app)
    # PROBE=1: Nitro's own `stream_handler`, at its defaults as `serve` builds it, wrapped to stamp
    # the request's task at its start, after the pipeline and after the write. It runs on the task
    # `serve` spawns per request, so `conn` stays 0 here.
    probed = (; handler = pipeline -> begin
        base = Nitro.Core.stream_handler(function (req)
            resp = pipeline(req)
            probe_hend!()
            return resp
        end)
        function (stream)
            rec = probe_begin(stream, false)
            probe_started!(rec)
            base(stream)
            probe_done!(rec)
        end
    end)
    # The spike modes: Nitro's own server in the listener's slot, through `serve`'s lifecycle.
    # (PROBE wraps HTTP.jl's `stream_handler`, so it is the `nitro` modes' alone.)
    serve_fn = LOOP_MODE && isdefined(Nitro, :_serve_h1) ? getfield(Nitro, :_serve_h1) : serve
    serve_fn(app; host = "127.0.0.1", port = PORT, async = true, show_banner = false,
             access_log = ACCESS_LOG, (PROBE && !LOOP_MODE ? probed : (;))...,
             (MODE in ("nitro_notimeouts", "spike_notimeouts", "h1_notimeouts") ? (; read_header_timeout = 0, idle_timeout = 0) : (;))...)
    return app
end

# `/login` and `/login_bcrypt` (#587): one password check per request, at the default cost, and a
# fixed body. No user, no store, no request body: the point is how long the check holds its
# `:default` thread, not the auth flow. The password is right, so the check runs to the end and
# `denied` is never sent.
function login_routes()
    n = get(ENV, "PASSWORD_CONCURRENCY", "")
    isempty(n) || Nitro.Auth.set_password_concurrency!(parse(Int, n))
    @info "bench: password checks" concurrency = Nitro.Auth.password_concurrency()
    password = "correct horse battery staple"
    pbkdf2 = Nitro.Auth.make_password(password)
    bcrypt = Nitro.Auth.make_password(password; algorithm = "bcrypt")
    check(hash) = req -> Res.send(Nitro.Auth.check_password(password, hash) ? "ok" : "denied")
    return check(pbkdf2), check(bcrypt)
end

# `/aggregate` in Nitro: the query through `getquery`, as an app reads it. `submit` is
# `worker_routes`' queue submitter, or `nothing` without WORKERS=1.
function aggregate_route(submit)
    return function (req)
        query = Nitro.getquery(req)
        parsed = agg_params(get(query, "n", nothing), get(query, "op", nothing))
        yield_ms = agg_yield_ms(get(query, "yield", nothing))
        (parsed === nothing || yield_ms === nothing) && return Res.send("bad n, op or yield"; status = 400)
        if get(query, "queue", "0") == "1"
            submit === nothing && return Res.send("queue=1 needs WORKERS=1"; status = 400)
            submit(parsed...)
            return Res.send("accepted"; status = 202)
        end
        return Res.send(agg_body(AGG_DATA, parsed..., yield_ms); content_type = "application/json")
    end
end

# The largest holds of #588's inventory, as routes. The JSON value is built the way
# `suite/holds.jl` builds `write_dict_10mb`'s: `suite/json.jl`'s rows payload at 250,000 rows,
# parsed untyped. It is shared by every request and only read. `HoldRows` is `bench/setup.jl`'s
# `BenchRows` under another name, so `/hold/json_typed` binds what `json_typed_10mb` binds.
struct HoldRow
    id::Int
    label::String
    value::Float64
end
struct HoldRows
    rows::Vector{HoldRow}
end

const HOLD_FILE_BYTES = 100 * 1024 * 1024

function hold_routes()
    rows = JSON.json(Dict("rows" => [Dict("id" => i, "label" => "row-$i", "value" => i * 1.5)
                                     for i in 1:250_000]))
    value = JSON.parse(rows)
    file = get(ENV, "HOLD_FILE", joinpath(@__DIR__, "..", "results", "hold-100mib.bin"))
    if filesize(file) != HOLD_FILE_BYTES
        mkpath(dirname(file))
        write(file, rand(UInt8, HOLD_FILE_BYTES))
    end
    read(file)   # into page cache
    hold_json = req -> Res.json(value)
    hold_json_typed = req -> Res.send(string("ok ", length(Nitro.json(req, HoldRows; max_fields = 0).rows)))
    hold_multipart = req -> Res.send(string("ok ", length(Nitro.getfiles(req))))
    hold_file = req -> Res.file(req, file; stream = false)
    hold_file_stream = req -> Res.file(req, file; stream = true)
    return hold_json, hold_json_typed, hold_multipart, hold_file, hold_file_stream
end

# `/burst?n=K`: K Workers jobs at once, each burning JOB_MS on the `:default` pool -- the pool
# HTTP.jl's connection tasks share when there is no interactive thread (#491). A runtime of its own,
# no run cap (a `burst128` must run 128 jobs, not be refused past the default 64), no deadline
# short enough to fire: the question is what the jobs do to `/health`.
#
# The two #513 levers are per REQUEST, not per server, so one `contention.sh` run interleaves every
# variant on the same servers: `queue=1` sends the jobs to a queue of concurrency BURST_K (the
# bulkhead), and `cp=MS` makes each one call `checkpoint!` every MS milliseconds.
#
# `/cpu_job` (#467) is `/cpu` moved to that same queue: one job of CPU_MS per request, answered
# 202 before it runs. `/jobs` counts the ones not yet finished, so `stall.sh` can drain between
# passes instead of letting one pass's backlog load the next.
function worker_routes()
    runtime = Nitro.Workers.WorkerRuntime(Nitro.Workers.InMemoryWorkerStore();
                                          max_concurrent_runs = nothing,
                                          queues = ["burst" => BURST_K])
    owner = Nitro.Workers.Owner("bench")
    seq = Threads.Atomic{Int}(0)
    pending = Threads.Atomic{Int}(0)
    cpu_job = function (req)
        id = Threads.atomic_add!(seq, 1)
        Threads.atomic_add!(pending, 1)
        job = _ -> try burn(CPU_MS) finally Threads.atomic_sub!(pending, 1) end
        try
            Nitro.Workers.submit_queued_task("burst", "cpu-$id", job, owner; runtime)
        catch
            # A full queue refuses the job with `WorkerCapacityError`, which Nitro answers 503.
            # It will never run, so it is not pending.
            Threads.atomic_sub!(pending, 1)
            rethrow()
        end
        return Res.send("accepted"; status = 202)
    end
    jobs = req -> Res.send(string(pending[]))
    # `/aggregate?…&queue=1`: one aggregation per request on the same queue, counted the same way.
    agg_job = function (n, op)
        id = Threads.atomic_add!(seq, 1)
        Threads.atomic_add!(pending, 1)
        job = _ -> try agg_body(AGG_DATA, n, op) finally Threads.atomic_sub!(pending, 1) end
        try
            Nitro.Workers.submit_queued_task("burst", "agg-$id", job, owner; runtime)
        catch
            Threads.atomic_sub!(pending, 1)
            rethrow()
        end
        return nothing
    end
    burst = function (req)
        query = Nitro.getquery(req)
        n = parse(Int, something(get(query, "n", nothing), "8"))
        queued = get(query, "queue", "0") == "1"
        cp_ms = parse(Float64, something(get(query, "cp", nothing), "0"))
        job = cp_ms > 0 ? (task_info -> burn_checkpointed(JOB_MS, cp_ms, task_info)) :
                          (_ -> burn(JOB_MS))
        for _ in 1:n
            id = Threads.atomic_add!(seq, 1)
            if queued
                Nitro.Workers.submit_queued_task("burst", "burn-$id", job, owner; runtime)
            else
                Nitro.Workers.submit_task("burn-$id", job, owner; runtime)
            end
        end
        return Res.send("submitted $n")
    end
    return burst, cpu_job, jobs, agg_job
end

# `burn`, but calling `checkpoint!` every `every_ms` of it (#513): the cooperative yield point a
# CPU-bound job is told to reach. Same clock-read loop otherwise, so the two differ only in that.
function burn_checkpointed(ms::Float64, every_ms::Float64, task_info)::Float64
    now = time_ns()
    deadline = now + round(UInt64, ms * 1e6)
    step = round(UInt64, every_ms * 1e6)
    next = now + step
    x = 0.0
    while (now = time_ns()) < deadline
        x = sin(x + 1.0)
        GC.safepoint()
        if now >= next
            Nitro.Workers.checkpoint!(task_info)
            next = time_ns() + step
        end
    end
    return x
end

# Profile is not in Julia's system image (~13 MiB resident once loaded), so it loads only when
# profiling: `rss.sh` must not count it. The function is evaluated after the `using`, not defined
# at top level, because `Profile.@profile` needs the module when the macro expands.
PROFILE_S > 0 && @eval using Profile
const PROFILE_SAVE = PROFILE_S > 0 && get(ENV, "PROFILE_SAVE", "0") == "1"
PROFILE_SAVE && @eval using Serialization
PROFILE_S > 0 && @eval function profile_window()
    sleep(WARMUP_S)
    Profile.init(n = 10^7, delay = 0.001)
    Profile.clear()
    @info "bench: profiling every thread for $(PROFILE_S) s"
    gc0, t0 = Base.gc_time_ns(), time_ns()
    Profile.@profile sleep(PROFILE_S)
    gc_ns, window_ns = Base.gc_time_ns() - gc0, time_ns() - t0
    dir = joinpath(@__DIR__, "..", "results")
    mkpath(dir)
    stem = joinpath(dir, "profile-$(MODE)-$(round(Int, time()))")
    open("$stem-flat.txt", "w") do io
        Profile.print(IOContext(io, :displaysize => (10_000, 400)); format = :flat,
                      sortedby = :count, mincount = 20)
    end
    open("$stem-threads.txt", "w") do io
        Profile.print(IOContext(io, :displaysize => (10_000, 400)); format = :flat,
                      sortedby = :count, groupby = :thread, mincount = 20)
    end
    # The interactive thread(s) alone, as a tree: HTTP.jl's accept loop and every connection task
    # run there, so this is where `read_request` and the `@spawn` wake-up show up against each
    # other (#462). Selected by pool, not by id, so it stays
    # right if the numbering ever changes. C frames are kept: without them a stop-the-world GC is
    # charged to whatever Julia allocation site the thread was parked at, which reads as a parser
    # cost. The GC line is the window's wall time spent collecting -- every thread pays it.
    interactive = filter(i -> Threads.threadpool(i) == :interactive, 1:Threads.maxthreadid())
    open("$stem-interactive-tree.txt", "w") do io
        println(io, "interactive thread ids: ", interactive)
        println(io, "GC: ", round(gc_ns / 1e6; digits = 1), " ms of a ", round(window_ns / 1e6; digits = 1),
                " ms window (", round(100 * gc_ns / window_ns; digits = 1), "%)")
        Profile.print(IOContext(io, :displaysize => (10_000, 400)); format = :tree, C = true,
                      threads = interactive, mincount = 20, maxdepth = 80)
    end
    open(io -> sched_share(io, interactive), "$stem-sched.txt", "w")
    PROFILE_SAVE && open(io -> serialize(io, Profile.retrieve()), "$stem.jlprof", "w")
    @info "bench: profile written" stem
end

# What share of the AWAKE samples is task machinery (#468): creating, scheduling, switching to and
# waiting on tasks. Each awake sample is charged to the leaf-most frame that decides it: a C frame
# outside Julia's runtime (libc, libuv) is skipped, so the `pthread_cond_signal` that wakes a
# thread is charged to `scheduler.c` and a `memcpy` inside `jl_new_task` to `task.c`; a runtime C
# frame that is neither task nor GC code (dispatch, `jl_apply`) is skipped too, to its caller. A
# Julia frame decides: task machinery if it is one of Base's task files, otherwise `other`.
# Sleeping samples -- a thread parked with nothing to run -- are counted separately and charged to
# nothing: without the profiler's sleep state an idle thread reads as time spent in `poptask`.
PROFILE_S > 0 && @eval begin
const SCHED_JL = ("task.jl", "partr.jl", "condition.jl", "lock.jl", "locks-mt.jl",
                  "threadingconstructs.jl")
const SCHED_C  = ("task.c", "scheduler.c", "partr.c", "threading.c")

# `:tasks`, `:gc` or `:other` when this frame decides the sample, `nothing` to look at its caller.
function frame_category(fr)::Union{Symbol, Nothing}
    path = string(fr.file)
    f = basename(path)
    (isempty(f) || f == "?") && return nothing
    if fr.from_c
        occursin("libuv", path) && return nothing        # libuv's own `src/` is not Julia's
        f in SCHED_C && return :tasks
        (startswith(f, "gc") && endswith(f, ".c")) || f == "safepoint.c" ? :gc : nothing
    else
        base = startswith(path, "./") || occursin("/base/", path)   # not a package's `task.jl`
        base && f in SCHED_JL && return :tasks
        return base && f == "gc.jl" ? :gc : :other
    end
end

function sched_share(io::IO, interactive::Vector{Int})
    data, lidict = Profile.retrieve()
    # Each block is: ip... (leaf first), threadid, taskid, cycles, sleep state + 1, 0, 0 -- the
    # offsets are Profile's own `META_OFFSET_*`, and `is_block_end` finds the closing zero.
    counts = Dict{Tuple{Symbol, Symbol}, Int}()   # (pool, category) => samples
    block_start = 1
    for i in eachindex(data)
        i > Profile.META_OFFSET_THREADID || continue
        Profile.is_block_end(data, i) || continue
        tid = Int(data[i - Profile.META_OFFSET_THREADID])
        sleeping = data[i - Profile.META_OFFSET_SLEEPSTATE] - 1 == 1
        # The profiler also samples threads Julia did not start for tasks: the parallel GC's (one
        # per default thread unless --gcthreads) and any I/O poller. Parked in a condition wait,
        # they read as awake, so lumping them in with `:default` halves every share.
        pool = tid in interactive ? :interactive :
               tid <= Threads.maxthreadid() && Threads.threadpool(tid) == :default ? :default :
               :foreign
        cat = sleeping ? :sleeping : :other
        if !sleeping && pool !== :foreign
            # ips leaf first, and each ip's frames (inlining) leaf first too.
            found = false
            for j in block_start:(i - Profile.META_OFFSET_THREADID - 1)
                for fr in get(lidict, data[j], ())
                    c = frame_category(fr)
                    c === nothing && continue
                    cat = c; found = true; break
                end
                found && break
            end
        end
        counts[(pool, cat)] = get(counts, (pool, cat), 0) + 1
        block_start = i + 1
    end
    println(io, "samples by pool and category (awake samples charged to the leaf-most deciding frame)")
    for pool in (:interactive, :default)
        awake = sum(get(counts, (pool, c), 0) for c in (:tasks, :gc, :other))
        asleep = get(counts, (pool, :sleeping), 0)
        pct(c) = awake == 0 ? 0.0 : round(100 * get(counts, (pool, c), 0) / awake; digits = 1)
        println(io, rpad(string(pool), 12), " awake=", awake, " sleeping=", asleep,
                " | tasks ", pct(:tasks), "%  gc ", pct(:gc), "%  other ", pct(:other), "%")
    end
    foreign = sum(v for ((p, _), v) in counts if p === :foreign; init = 0)
    println(io, rpad("foreign", 12), " samples=", foreign, " (GC and I/O threads, not counted above)")
end
end

# VALIDATE with a variant: its asserts and probes (watchdog-armed) before anything is served, and
# the baseline `/mq` counts from after them.
if VARIANT_SET && MULTIQ_VALIDATE
    multiq_unit_asserts()
    MQ_VALIDATE && (MQ_BEFORE[] = multiq_fifo_counts())
    MQ_VALIDATE && FIFO_GROUP && (MQ_GBEFORE[] = multiq_group_counts(); multiq_group_reset_peaks!())
end

handle = NITRO_MODE ? start_nitro() :
         MODE in ("bare_spawn", "bare_scoped") ? start_bare(true) :
         MODE in ("bare_marked", "bare_marked_listen") ? (MARK_REQ ? start_bare_marked() : start_bare(true)) :
         MODE == "bare_timeouts" ? start_bare(true; timeouts = true) :
         MODE == "bare_nospawn" ? start_bare(false) :
         MODE == "bare_pool"    ? start_bare_pool() :
         error("unknown MODE=$(MODE): expected nitro, nitro_log, nitro_notimeouts, spike, spike_notimeouts, h1, h1_notimeouts, bare_spawn, bare_marked, bare_marked_listen, bare_scoped, bare_timeouts, bare_nospawn or bare_pool")

@info "bench: serving" MODE PORT threads = Threads.nthreads() interactive = Threads.nthreads(:interactive) variant = get(ENV, "VARIANT", "") marked = MARK_REQ load_order = LOAD_ORDER
PROFILE_S > 0 && Threads.@spawn profile_window()
LAG && Threads.@spawn lag_probe()

# Block until killed. A `Timer` keeps an idle task parked so the process stays up and a SIGTERM
# from `run.sh` ends it cleanly. That `Timer` is also a live libuv handle, which on Julia
# 1.13.0-rc3..1.13.3 hides JuliaLang/julia#63882 (#586): `PARK=event` parks on a `Base.Event`
# instead, which is no handle, so `wake.sh` can look for the stall; `GUARD=1` then adds the
# one-line workaround back explicitly (#598).
const GUARD_TIMER = get(ENV, "GUARD", "0") == "1" ? Timer(typemax(Int32)) : nothing
get(ENV, "PARK", "timer") == "event" ? wait(Base.Event()) : wait(Timer(typemax(Int32)))
