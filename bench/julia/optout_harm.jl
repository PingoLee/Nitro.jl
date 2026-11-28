# #618, after the fifth version: does background work that a marked request starts, and that inherits the mark,
# hurt new requests, and does `fair=false` remove that harm?
#
#   <julia> --threads=8,1 bench/julia/optout_harm.jl <arm> <shape> <K> [weight]
#
#   arm    optout   (v5)  a marked root (`@spawn fair=true`) starts each worker with `Threads.@spawn fair=false`
#                         and returns at once
#          omit     (v5)  the same marked root starts each worker with a plain `Threads.@spawn`
#          v4false  (v4)  as `optout`, on the build where `fair=false` wrote nothing
#          outside  (v5)  the main task starts each worker with a plain `Threads.@spawn`, before any client exists
#          none           no background (K must be 0)
#   shape  spawn          each worker loops: spawn a child that burns 2 ms, wait for it (no sleep)
#          yield          each worker loops: burn 2 ms, yield() (no child)
#   K      the number of background workers, alive from the cell's start to its deadline
#   weight optional, v5 only: `Base.Partr.set_fair_weight!(weight)` before the cells
#
# The starved cell of candidate/starved.jl in its `fair` mode (the client, burn and percentile code of
# optout_check.jl): 500 clients on :interactive, each spawning a 2 ms compute task on :default with `fair=true`
# and waiting for it, for 8 s after a 1 s warm-up cell (the same cell, background included). Each worker and each
# child records its own class when it starts (the task's `sched_class` field). The background stops at the
# deadline, so a client starved until then gets its task after it; that latency is recorded as it is.
#
# Prints one `optout_harm` line (the clients and the background), one `optout_harm classes` line, and on a
# validation build one `optout_harm counters` line (Base.Partr.sched_counts over the timed cell, summed over
# threads). No bar: the reading is optout_harm_report.jl's. A client that never gets its task back hangs the cell:
# the caller's timeout is the "task lost" signal.
const ARM = get(ARGS, 1, "")
const SHAPE = get(ARGS, 2, "")
const K = parse(Int, get(ARGS, 3, "-1"))
const WEIGHT = length(ARGS) >= 4 ? parse(Float64, ARGS[4]) : 0.0
ARM in ("optout", "omit", "v4false", "outside", "none") && SHAPE in ("spawn", "yield") && K >= 0 ||
    error("usage: optout_harm.jl optout|omit|v4false|outside|none spawn|yield K [weight]")
(ARM == "none") == (K == 0) || error("optout_harm: arm `none` goes with K = 0 and only with it")
const P = Base.Partr
const V5 = isdefined(P, :C_STOCK)
ARM in ("optout", "omit", "outside") && !V5 && error("optout_harm: arm $ARM needs v5 (Base.Partr.C_STOCK)")
ARM == "v4false" && V5 && error("optout_harm: arm v4false runs on v4 (this build has Base.Partr.C_STOCK)")
if WEIGHT > 0
    isdefined(P, :set_fair_weight!) || error("optout_harm: a weight needs Base.Partr.set_fair_weight! (v5)")
    P.set_fair_weight!(WEIGHT)
end
const VALIDATE = isdefined(P, :SCHED_VALIDATE) && P.SCHED_VALIDATE
const C, H, D = 500, 2.0, 8.0
const UNIT = 2.0                        # one unit of background work: a 2 ms burn
const ID = string(VERSION, " ", Base.GIT_VERSION_INFO.commit_short)
cls() = @atomic :monotonic current_task().sched_class

function burn(ms)                       # busy compute, no yield, no allocation
    deadline = time_ns() + round(UInt64, ms * 1e6)
    x = 0.0
    while time_ns() < deadline
        x = sin(x + 1.0)
        GC.safepoint()
    end
    return x
end
function client(deadline, lat, ends)
    done = Base.Event(true)
    while time_ns() < deadline
        t0 = time_ns()
        Threads.@spawn fair=true (burn(H); notify(done))
        wait(done)
        t1 = time_ns()
        push!(lat, (t1 - t0) / 1e6)
        push!(ends, t1)
    end
end
# `wseen[c + 1]` and `cseen[c + 1]` count the workers and the children that started with class c
function wspawn(deadline, wseen, cseen, units)
    Threads.atomic_add!(wseen[cls() + 1], 1)
    n = 0
    while time_ns() < deadline
        t = Threads.@spawn (Threads.atomic_add!(cseen[cls() + 1], 1); burn(UNIT))
        wait(t)
        n += 1
    end
    Threads.atomic_add!(units, n)
end
function wyield(deadline, wseen, cseen, units)
    Threads.atomic_add!(wseen[cls() + 1], 1)
    n = 0
    while time_ns() < deadline
        burn(UNIT)
        n += 1
        yield()
    end
    Threads.atomic_add!(units, n)
end
worker(a...) = SHAPE == "spawn" ? wspawn(a...) : wyield(a...)
start_optout(a...) = Task[Threads.@spawn fair=false worker(a...) for _ in 1:K]
start_plain(a...) = Task[Threads.@spawn worker(a...) for _ in 1:K]
function start_bg(a...)
    ARM == "none" && return Task[]
    ARM == "outside" && return start_plain(a...)                    # the main task, before any client
    root = ARM == "omit" ? (Threads.@spawn fair=true start_plain(a...)) :
                           (Threads.@spawn fair=true start_optout(a...))   # optout, v4false
    return fetch(root)                                              # the marked request starts them and returns
end
function cell(d)
    wseen = [Threads.Atomic{Int}(0) for _ in 1:4]
    cseen = [Threads.Atomic{Int}(0) for _ in 1:4]
    units = Threads.Atomic{Int}(0)
    lats = [Float64[] for _ in 1:C]
    ends = [UInt64[] for _ in 1:C]
    deadline = time_ns() + round(UInt64, d * 1e9)
    ws = start_bg(deadline, wseen, cseen, units)
    foreach(wait, [Threads.@spawn :interactive client(deadline, lats[i], ends[i]) for i in 1:C])
    foreach(wait, ws)
    return lats, ends, deadline, [s[] for s in wseen], [s[] for s in cseen], units[]
end
const guard = Timer(typemax(Int32))     # nothing waits on it (keeps JuliaLang/julia#63882 out on 1.13)
cell(1.0)
c0 = VALIDATE ? P.sched_counts() : nothing
lats, ends, deadline, wseen, cseen, units = cell(D)
c1 = VALIDATE ? P.sched_counts() : nothing

before = [count(<=(deadline), e) for e in ends]     # each client's completions before the deadline
counts = sort(before)
late = sum(length.(ends)) - sum(before)             # client tasks that completed only after the deadline
zero_clients = count(==(0), before)
all = sort(reduce(vcat, lats))
pct(p) = round(all[clamp(ceil(Int, p * length(all)), 1, length(all))]; digits = 1)
nth = Threads.nthreads(:default)
share = units * UNIT / (nth * D * 1000)             # units x 2 ms over the pool's time (8 threads x 8 s)
println("optout_harm ", ID, ": threads=", nth, ",", Threads.nthreads(:interactive), " arm=", ARM, " shape=", SHAPE,
        " K=", K, " weight=", WEIGHT > 0 ? WEIGHT : "default", " tasks_per_s=", round(Int, sum(before) / D),
        " p50_ms=", pct(0.5), " p99_ms=", pct(0.99), " max_ms=", round(all[end]; digits = 1),
        " client_min=", counts[1], " client_median=", counts[(end + 1) ÷ 2], " zero_clients=", zero_clients,
        " late_tasks=", late, " bg_units=", units, " bg_units_per_s=", round(Int, units / D),
        " bg_share=", round(share; digits = 4))
println("optout_harm classes: workers=", sum(wseen), " none=", wseen[1], " F=", wseen[2], " R=", wseen[3],
        " stock=", wseen[4], " children=", sum(cseen), " none=", cseen[1], " F=", cseen[2], " R=", cseen[3],
        " stock=", cseen[4])
if VALIDATE
    dd(k) = hasfield(typeof(c1), k) ? string(getfield(c1, k) - getfield(c0, k)) : "na"
    println("optout_harm counters: r_first=", dd(:r_first), " r_again=", dd(:r_again), " desc=", dd(:desc),
            " l_first=", dd(:l_first), " opt_out=", dd(:opt_out), " f_first=", dd(:f_first))
end
