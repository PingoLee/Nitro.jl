# #618: the report of optout_harm.sh's block. Standard library only.
#
#   julia bench/julia/optout_harm_report.jl <outdir>        writes <outdir>/results.md and prints it
#
# Reads <outdir>/raw/<group>/<cell>-r<n>.out (the throwaway rounds are skipped) and, when present,
# <outdir>/raw/smoke/*.out. The reading was fixed before the run (the prompt of 2026-11-28):
# - an arm SHOWS HARM AT K when the clients' tasks a second are under half the `optout` arm's, or their p99 is
#   over twice it, in at least 4 of 5 rounds paired by round (with n rounds: at least ceil(0.8 n));
# - HARM SHOWN AT K when both `omit` and `v4false` show it; NO HARM AT K when neither does; THE TWO ARMS DISAGREE
#   AT K when one does;
# - THE OPT-OUT REMOVES IT AT K when harm is shown at K and the `optout` arm's p99 is within 15% of `outside`'s.
# Medians of the rounds. Every ratio is a speed: above 1 is faster (tasks a second: arm / reference; p99:
# reference / arm).
using Printf
const OUT = get(ARGS, 1, "")
isdir(joinpath(OUT, "raw")) || error("usage: optout_harm_report.jl <outdir>  (with <outdir>/raw)")
const ARMS = ["optout", "omit", "v4false", "outside"]

med(v) = isempty(v) ? NaN : (s = sort(v); n = length(s); isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2)
fmt(x; d = 1) = isnan(x) ? "–" : (d == 0 ? string(round(Int, x)) : @sprintf("%.*f", d, x))

struct Round
    build::String; arm::String; shape::String; K::Int; weight::String; r::Int
    kv::Dict{String,String}
    wcls::Vector{Int}; ccls::Vector{Int}              # workers / children by class at start: none, F, R, stock
    counters::Dict{String,String}
end
num(x::Round, k) = parse(Float64, x.kv[k])

function parse_round(path, r)
    lines = readlines(path)
    i = findfirst(l -> startswith(l, "optout_harm ") && !startswith(l, "optout_harm classes") &&
                       !startswith(l, "optout_harm counters"), lines)
    i === nothing && return nothing
    kv = Dict{String,String}()
    for t in split(split(lines[i], ": "; limit = 2)[2])
        occursin('=', t) || continue
        k, v = split(t, '='; limit = 2)
        kv[k] = v
    end
    kv["id"] = split(lines[i], ": ")[1][length("optout_harm ")+1:end]
    j = findfirst(l -> startswith(l, "optout_harm classes:"), lines)
    vals = j === nothing ? fill(0, 10) :
        [parse(Int, split(t, '=')[2]) for t in split(split(lines[j], ": ")[2]) if !startswith(t, "workers") && !startswith(t, "children")]
    c = findfirst(l -> startswith(l, "optout_harm counters:"), lines)
    counters = Dict{String,String}()
    if c !== nothing
        for t in split(split(lines[c], ": ")[2])
            k, v = split(t, '='); counters[k] = v
        end
    end
    Round("",kv["arm"], kv["shape"], parse(Int, kv["K"]), kv["weight"], r, kv, vals[1:4], vals[5:8], counters)
end

# name: <shape>-K<K>-<arm>[-w<weight>]-<build>-r<n>.out
function load(dir)
    rs = Round[]
    isdir(dir) || return rs
    for f in sort(readdir(dir))
        endswith(f, ".out") && !startswith(f, "throwaway") || continue
        m = match(r"-(v[45])-r(\d+)\.out$", f)
        m === nothing && continue
        x = parse_round(joinpath(dir, f), parse(Int, m[2]))
        x === nothing && continue
        push!(rs, Round(m[1], x.arm, x.shape, x.K, x.weight, x.r, x.kv, x.wcls, x.ccls, x.counters))
    end
    return rs
end
const RAW = joinpath(OUT, "raw")
const groups = filter(g -> g != "smoke" && isdir(joinpath(RAW, g)), readdir(RAW))
const ALLR = reduce(vcat, [load(joinpath(RAW, g)) for g in groups]; init = Round[])

sel(; shape = nothing, K = nothing, arm = nothing, weight = "default", build = nothing) =
    filter(x -> (shape === nothing || x.shape == shape) && (K === nothing || x.K == K) &&
                (arm === nothing || x.arm == arm) && x.weight == weight && (build === nothing || x.build == build), ALLR)
mk(xs, k) = med([num(x, k) for x in xs])
byround(xs) = Dict(x.r => x for x in xs)

# the reading
function shows_harm(shape, K, arm)
    a = byround(sel(; shape, K, arm)); o = byround(sel(; shape, K, arm = "optout"))
    rs = sort(collect(intersect(keys(a), keys(o))))
    isempty(rs) && return (missing, 0, 0)
    hits = count(r -> num(a[r], "tasks_per_s") < 0.5 * num(o[r], "tasks_per_s") ||
                      num(a[r], "p99_ms") > 2 * num(o[r], "p99_ms"), rs)
    need = ceil(Int, 0.8 * length(rs))
    return (hits >= need, hits, length(rs))
end
function reading(shape, K)
    h_omit, n_omit, of_omit = shows_harm(shape, K, "omit")
    h_v4, n_v4, of_v4 = shows_harm(shape, K, "v4false")
    (ismissing(h_omit) || ismissing(h_v4)) && return (:incomplete, "not all arms ran")
    v = h_omit && h_v4 ? :harm : (!h_omit && !h_v4 ? :noharm : :disagree)
    po, pu = mk(sel(; shape, K, arm = "optout"), "p99_ms"), mk(sel(; shape, K, arm = "outside"), "p99_ms")
    dev = (po - pu) / pu
    txt = v == :harm ? "HARM SHOWN AT K = $K" : v == :noharm ? "NO HARM AT K = $K" : "THE TWO ARMS DISAGREE AT K = $K"
    txt *= " (omit $n_omit of $of_omit rounds, v4false $n_v4 of $of_v4)"
    rem = abs(dev) <= 0.15
    txt *= v == :harm ? (rem ? "; THE OPT-OUT REMOVES IT: optout p99 $(fmt(po)) ms against outside $(fmt(pu)) ms ($(@sprintf("%+.1f", 100dev))%)" :
                               "; the opt-out does NOT remove it within 15%: optout p99 $(fmt(po)) ms against outside $(fmt(pu)) ms ($(@sprintf("%+.1f", 100dev))%)") :
                        "; optout p99 against outside: $(@sprintf("%+.1f", 100dev))%"
    return (v, txt)
end

io = IOBuffer()
pr(a...) = println(io, a...)
ids = unique([x.kv["id"] for x in ALLR])
pr("# #618: does inherited background work hurt new requests, and does `fair=false` remove it?")
pr()
pr("Generated by `bench/julia/optout_harm_report.jl` from `raw/`. Builds: ", join(ids, ", "), ". Medians of ",
   "the rounds (5 a cell unless said). Every ratio is a speed: above 1 is faster.")
pr()
shapes = filter(s -> !isempty(sel(; shape = s, arm = "optout")), ["spawn", "yield"])
smallest = Dict{String,Any}()
for shape in shapes
    Ks = sort(unique([x.K for x in sel(; shape) if x.K > 0]))
    pr("## Shape `", shape, "`")
    pr()
    pr("Medians: clients' p99 (ms) · least-served client (tasks before the deadline) · clients' tasks a second · ",
       "the background's share of the pool.")
    pr()
    pr("| K | ", join(["`$a`" for a in ARMS], " | "), " |")
    pr("|---|", repeat("---|", length(ARMS)))
    for K in Ks
        cells = String[]
        for a in ARMS
            xs = sel(; shape, K, arm = a)
            push!(cells, isempty(xs) ? "not run" :
                  "$(fmt(mk(xs, "p99_ms"))) · $(fmt(mk(xs, "client_min"); d = 0)) · $(fmt(mk(xs, "tasks_per_s"); d = 0)) · $(fmt(mk(xs, "bg_share"); d = 3))")
        end
        pr("| ", K, " | ", join(cells, " | "), " |")
    end
    pr()
    pr("<details><summary>p50, max, clients with nothing before the deadline, late tasks, background units a second, rounds</summary>")
    pr()
    pr("| K | arm | rounds | p50 | max | zero clients | late tasks | bg units/s | tasks/s speed vs optout | p99 speed vs optout |")
    pr("|---|---|---|---|---|---|---|---|---|---|")
    for K in Ks, a in ARMS
        xs = sel(; shape, K, arm = a); isempty(xs) && continue
        o = sel(; shape, K, arm = "optout")
        pr("| ", K, " | ", a, " | ", length(xs), " | ", fmt(mk(xs, "p50_ms")), " | ", fmt(mk(xs, "max_ms")), " | ",
           fmt(mk(xs, "zero_clients"); d = 0), " | ", fmt(mk(xs, "late_tasks"); d = 0), " | ",
           fmt(mk(xs, "bg_units_per_s"); d = 0), " | ", fmt(mk(xs, "tasks_per_s") / mk(o, "tasks_per_s"); d = 3), " | ",
           fmt(mk(o, "p99_ms") / mk(xs, "p99_ms"); d = 3), " |")
    end
    pr()
    pr("</details>")
    pr()
    pr("**The reading:**")
    pr()
    first = nothing
    for K in Ks
        v, txt = reading(shape, K)
        pr("- ", txt)
        v == :harm && first === nothing && (first = K)
    end
    smallest[shape] = first
    pr()
    pr("**Smallest K with harm (shape `", shape, "`):** ", first === nothing ? "no K shows it" : string(first))
    pr()
end

# the classes seen
pr("## The classes seen (background tasks by class at start, summed over every round)")
pr()
pr("| shape | arm | workers: none / F / R / stock | children: none / F / R / stock |")
pr("|---|---|---|---|")
for shape in shapes, a in ARMS
    xs = sel(; shape, arm = a); isempty(xs) && continue
    w = sum(x.wcls for x in xs); c = sum(x.ccls for x in xs)
    pr("| ", shape, " | ", a, " | ", join(w, " / "), " | ", join(c, " / "), " |")
end
pr()

# K = 0 and the extra line
k0 = [(b, sel(; arm = "none", build = b)) for b in ("v5", "v4")]
if any(!isempty(xs) for (_, xs) in k0)
    pr("## The cell alone (K = 0)")
    pr()
    pr("| build | rounds | p50 | p99 | max | least-served | tasks/s |")
    pr("|---|---|---|---|---|---|---|")
    for (b, xs) in k0
        isempty(xs) && continue
        pr("| ", b, " | ", length(xs), " | ", fmt(mk(xs, "p50_ms")), " | ", fmt(mk(xs, "p99_ms")), " | ", fmt(mk(xs, "max_ms")),
           " | ", fmt(mk(xs, "client_min"); d = 0), " | ", fmt(mk(xs, "tasks_per_s"); d = 0), " |")
    end
    pr()
end
ex = sel(; arm = "optout", shape = "spawn", K = 16, weight = "0.75")
ex_ref = sel(; arm = "optout", shape = "spawn", K = 16)
if !isempty(ex)
    pr("## The extra line: `optout`, shape `spawn`, K = 16, weight 0.75 (v5)")
    pr()
    pr("| weight | rounds | p99 | least-served | tasks/s | bg share |")
    pr("|---|---|---|---|---|---|")
    for (w, xs) in (("0.75", ex), ("default (0.5)", ex_ref))
        isempty(xs) && continue
        pr("| ", w, " | ", length(xs), " | ", fmt(mk(xs, "p99_ms")), " | ", fmt(mk(xs, "client_min"); d = 0), " | ",
           fmt(mk(xs, "tasks_per_s"); d = 0), " | ", fmt(mk(xs, "bg_share"); d = 3), " |")
    end
    pr()
end

# the predictions
pr("## The header's seven predictions against the run")
pr()
allK(shape) = sort(unique([x.K for x in sel(; shape) if x.K > 0]))
verdict(ok, partial; n = 1) = n == 0 ? "not run" : ok ? "held" : (partial ? "held in part" : "**missed**")
preds = String[]
let o = [x for x in ALLR if x.arm == "optout" && x.weight == "default"]
    cls_ok = all(x -> x.wcls[1] == sum(x.wcls) && x.ccls[1] == sum(x.ccls), o)
    bad = String[]
    for s in shapes, K in allK(s)
        xs = sel(; shape = s, K, arm = "optout"); isempty(xs) && continue
        p, m = mk(xs, "p99_ms"), mk(xs, "client_min")
        (p <= 450 && m >= 15) || push!(bad, "$s K=$K: p99 $(fmt(p)) ms, least $(fmt(m; d = 0))")
    end
    worst = isempty(o) ? "–" : "p99 at most $(fmt(maximum(mk(sel(; shape = s, K, arm = "optout"), "p99_ms") for s in shapes for K in allK(s)))) ms, least-served at least $(fmt(minimum(mk(sel(; shape = s, K, arm = "optout"), "client_min") for s in shapes for K in allK(s)); d = 0))"
    push!(preds, "1. `fair=false` on v5: no class at start, p99 ≤ 450 ms, least-served ≥ 15, every K and shape — " *
        verdict(cls_ok && isempty(bad), cls_ok || length(bad) < length(shapes)) * ": classes " *
        (cls_ok ? "all none" : "NOT all none") * "; medians $worst" * (isempty(bad) ? "" : "; outside the bars: " * join(bad, "; ")))
end
let rows = String[], ok = 0, n = 0, clsok = true
    for s in shapes, K in (8, 16), a in ("omit", "v4false")
        xs = sel(; shape = s, K, arm = a); o = sel(; shape = s, K, arm = "optout")
        (isempty(xs) || isempty(o)) && continue
        n += 1
        allR = all(x -> x.wcls[3] == sum(x.wcls) && x.ccls[3] == sum(x.ccls), xs); clsok &= allR
        q = mk(xs, "tasks_per_s") / mk(o, "tasks_per_s")
        (allR && q < 0.2) && (ok += 1)
        push!(rows, "$s K=$K $a $(fmt(q; d = 3))")
    end
    push!(preds, "2. the keyword left out (v5) and `fair=false` (v4), K = 8 and 16: every background task R, clients' tasks/s under 20% of `optout`'s — " *
        verdict(ok == n, ok > 0; n) * ": $ok of $n; classes " * (clsok ? "all R" : "NOT all R") * "; tasks/s against optout: " * join(rows, ", "))
end
let rows = String[], ok = 0, n = 0
    for s in shapes, K in allK(s)
        a = sel(; shape = s, K, arm = "v4false"); b = sel(; shape = s, K, arm = "omit"); o = sel(; shape = s, K, arm = "optout")
        (isempty(a) || isempty(b) || isempty(o)) && continue
        n += 1
        ta, tb, to = mk(a, "tasks_per_s"), mk(b, "tasks_per_s"), mk(o, "tasks_per_s")
        good = abs(ta - tb) <= 0.15 * max(ta, tb) || (ta < 0.05to && tb < 0.05to)
        good && (ok += 1)
        push!(rows, "$s K=$K $(fmt(ta / tb; d = 3))")
    end
    push!(preds, "3. `fair=false` on v4 reads as the keyword left out on v5 (tasks/s within 15%, or both under 5% of optout's) — " *
        verdict(ok == n, ok > 0; n) * ": $ok of $n; v4false / omit: " * join(rows, ", "))
end
let rows = String[], ok = 0, n = 0
    for s in shapes, K in allK(s)
        a = sel(; shape = s, K, arm = "optout"); b = sel(; shape = s, K, arm = "outside")
        (isempty(a) || isempty(b)) && continue
        n += 1
        pa, pb = mk(a, "p99_ms"), mk(b, "p99_ms")
        abs(pa - pb) <= 0.15 * pb && (ok += 1)
        push!(rows, "$s K=$K $(@sprintf("%+.1f", 100(pa - pb) / pb))%")
    end
    push!(preds, "4. `fair=false` on v5 reads as background no marked task started (p99 within 15% of `outside`'s) — " *
        verdict(ok == n, ok > 0; n) * ": $ok of $n; optout against outside: " * join(rows, ", "))
end
let rows = String[], ok = 0, n = 0
    for s in shapes, K in (2, 4)
        ps = [mk(sel(; shape = s, K, arm = a), "p99_ms") for a in ARMS]
        any(isnan, ps) && continue
        n += 1
        maximum(ps) <= 1.2 * minimum(ps) && (ok += 1)
        push!(rows, "$s K=$K max/min $(fmt(maximum(ps) / minimum(ps); d = 3))")
    end
    push!(preds, "5. at K = 2 and 4 the four arms' p99 within 20% of each other — " *
        verdict(ok == n, ok > 0; n) * ": $ok of $n; " * join(rows, ", "))
end
let rows = String[], ok = 0, n = 0
    for s in shapes, K in (8, 16)
        o = sel(; shape = s, K, arm = "optout"); isempty(o) && continue
        so = mk(o, "bg_share"); n += 1; (0.40 <= so <= 0.60) && (ok += 1)
        r = "$s K=$K optout $(fmt(so; d = 3))"
        for a in ("omit", "v4false")
            xs = sel(; shape = s, K, arm = a); isempty(xs) && continue
            si = mk(xs, "bg_share"); n += 1; si >= 0.85 && (ok += 1)
            r *= ", $a $(fmt(si; d = 3))"
        end
        push!(rows, r)
    end
    push!(preds, "6. at K = 8 and 16 the background takes 40–60% of the pool opted out, 85% or more inherited — " *
        verdict(ok == n, ok > 0; n) * ": $ok of $n; " * join(rows, "; "))
end
let p = isempty(ex) ? NaN : mk(ex, "p99_ms")
    push!(preds, "7. opted out at K = 16 with the weight at 0.75, p99 ≤ 300 ms — " *
        (isnan(p) ? "not run" : verdict(p <= 300, false) * ": $(fmt(p)) ms"))
end
foreach(pr, preds)
pr()

# the smoke
sm = joinpath(RAW, "smoke")
if isdir(sm)
    pr("## The smoke (K = 8, one round a cell, validation builds: v5-validate, v4false on v4-validate)")
    pr()
    pr("| cell | classes: workers none/F/R/stock · children none/F/R/stock | counters over the cell | expected | |")
    pr("|---|---|---|---|---|")
    for f in sort(readdir(sm))
        endswith(f, ".out") || continue
        x = parse_round(joinpath(sm, f), 1); x === nothing && continue
        c = x.counters
        rf, ra = get(c, "r_first", "na"), get(c, "r_again", "na")
        nbg = sum(x.wcls) + sum(x.ccls)
        exp, ok = if x.arm in ("optout", "outside")
            "nothing on the R heaps", rf == "0" && ra == "0" && x.wcls[1] == sum(x.wcls) && x.ccls[1] == sum(x.ccls)
        else
            "every background task on the R heaps", rf != "na" && parse(Int, rf) >= nbg && x.wcls[3] == sum(x.wcls) && x.ccls[3] == sum(x.ccls)
        end
        pr("| ", replace(f, ".out" => ""), " | ", join(x.wcls, "/"), " · ", join(x.ccls, "/"), " | ",
           join(["$k $(c[k])" for k in ("r_first", "r_again", "desc", "l_first", "opt_out") if haskey(c, k)], ", "),
           " | ", exp, " | ", ok ? "PASS" : "FAIL", " |")
    end
    pr()
end
pr("## Summary")
pr()
for s in shapes
    pr("- shape `", s, "`: smallest K with harm: ", smallest[s] === nothing ? "no K shows it" : smallest[s])
end
res = String(take!(io))
write(joinpath(OUT, "results.md"), res)
print(res)
