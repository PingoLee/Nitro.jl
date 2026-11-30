# #618 session 13, the mixed split: the report of bench/julia/mixed_split.sh. Stdlib only.
#
#   julia bench/julia/mixed_split_report.jl <OUT> [<SMOKE OUT>]
#
# Reads <OUT>/raw/{plain,inner,alone}/<column>-r<N>.tsv (one header and one row each) and the
# validation columns' .err (the credited share). The optional second directory adds its validation
# columns' shares (the smoke's m60v and m75v) to the share table only.
#
# The account, per round and column:
#   request threads = rps x 2 ms (the handler's `burn` is time-based: a clock-read loop to a deadline);
#   compute speed   = the compute alone's median run wall on the column's build / the column's median
#                     run wall during the cell (only runs that ended before the last client);
#   compute threads = speed x the threads the compute alone uses on that build, its CPU time over its
#                     wall, median over the alone rounds. Two accountings, both read from /proc:
#                     PROC (the whole process: /proc/self/stat utime + stime) and DFLT (the 8 :default
#                     threads' /proc/self/task/<tid>/stat);
#   total           = request + compute threads; the requests' part = request / total;
#   the check       = total / the column's own measured threads over the cell's window, same accounting.
# The reading, fixed before the run, on medians with rounds paired, in the PROC accounting:
#   THE SPLIT EXPLAINS IT  ws's total within 5% of m50's, and m60 or m75 serves ws's rps or more;
#   THE TREE DOES MORE WORK  ws's total more than 5% above m50's;  NEITHER otherwise.
# Every ratio is a speed: above 1 is faster; a p99 ratio is ws's p99 over the mark's.

using Printf

const OUT = ARGS[1]
const SMOKE_OUT = length(ARGS) >= 2 ? ARGS[2] : ""
const H_S = 0.002

med(v) = (s = sort(filter(!isnan, collect(Float64, v))); n = length(s); n == 0 ? NaN : isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2)
rng(v) = (s = filter(!isnan, collect(Float64, v)); isempty(s) ? (NaN, NaN) : (minimum(s), maximum(s)))
f(x; d = 3) = isnan(x) ? "–" : d == 0 ? @sprintf("%.0f", x) : x >= 1000 ? @sprintf("%.0f", x) : x >= 100 ? @sprintf("%.1f", x) : x >= 10 ? @sprintf("%.2f", x) : @sprintf("%.*f", d, x)
fr(v; d = 3) = (m = med(v); (lo, hi) = rng(v); "$(f(m; d)) [$(f(lo; d))–$(f(hi; d))]")
pct(x) = isnan(x) ? "–" : @sprintf("%.1f%%", 100x)

function readrow(path)
    ls = filter(!isempty, readlines(path))
    length(ls) >= 2 || return nothing
    h = split(ls[1], '\t'); v = split(ls[end], '\t')
    Dict(String(h[i]) => String(v[i]) for i in 1:min(length(h), length(v)))
end
num(d, k) = (x = get(d, k, "NaN"); y = tryparse(Float64, x); y === nothing ? NaN : y)

# rows[(group, column)] = Dict(round => row)
function load(out)
    rows = Dict{Tuple{String,String},Dict{Int,Dict{String,String}}}()
    for g in ("plain", "inner", "alone")
        d = joinpath(out, "raw", g)
        isdir(d) || continue
        for fn in readdir(d)
            m = match(r"^(?!throwaway)(.+)-r(\d+)\.tsv$", fn)
            m === nothing && continue
            r = readrow(joinpath(d, fn)); r === nothing && continue
            get!(rows, (g, String(m[1])), Dict{Int,Dict{String,String}}())[parse(Int, m[2])] = r
        end
    end
    rows
end
const ROWS = load(OUT)
col(g, c) = get(ROWS, (g, c), Dict{Int,Dict{String,String}}())

const ALONE_OF = Dict("control" => "a-control", "m50" => "a-v5", "m60" => "a-v5", "m75" => "a-v5",
                      "m50v" => "a-v5", "ws" => "a-ws", "base" => "a-base")
# The compute alone, per build: (median run wall, PROC threads, DFLT threads)
function alone_of(a)
    rs = collect(values(col("alone", a)))
    isempty(rs) && return (NaN, NaN, NaN)
    (med(num.(rs, "fib_median_s")), med([num(r, "cpu_proc_s") / num(r, "acct_wall_s") for r in rs]),
     med([num(r, "cpu_default_s") / num(r, "acct_wall_s") for r in rs]))
end

struct Acc
    rps::Float64; p50::Float64; p99::Float64; mx::Float64; cmin::Float64
    speed::Float64; speed_in::Float64
    req::Float64; comp_p::Float64; comp_d::Float64
    meas_p::Float64; meas_d::Float64; meas_i::Float64
end
tot_p(a::Acc) = a.req + a.comp_p
tot_d(a::Acc) = a.req + a.comp_d
function account(g, c)
    al = alone_of(get(ALONE_OF, c, ""))
    out = Dict{Int,Acc}()
    for (r, d) in col(g, c)
        w = num(d, "acct_wall_s")
        during = num(d, "fib_runs") > 0 ? num(d, "fib_median_s") : NaN
        sp = al[1] / during
        out[r] = Acc(num(d, "rps"), num(d, "p50_ms"), num(d, "p99_ms"), num(d, "max_ms"), num(d, "count_min"),
                     sp, num(d, "fib_alone_median_s") / during,
                     num(d, "rps") * H_S, sp * al[2], sp * al[3],
                     num(d, "cpu_proc_s") / w, num(d, "cpu_default_s") / w, num(d, "cpu_interactive_s") / w)
    end
    out
end
fld(accs, fn) = [fn(a) for a in values(accs)]
paired(a, b, fn) = [fn(a[r], b[r]) for r in sort(collect(keys(a))) if haskey(b, r)]

function table(g, cols)
    println("| column | rounds | p99 ms | p50 ms | max ms | least-served | rps | compute speed (own build's alone) | in-process speed | request threads | compute threads PROC | total PROC | requests' part PROC | measured PROC | check PROC | compute threads DFLT | total DFLT | measured DFLT | check DFLT | :interactive |")
    println("|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|")
    for c in cols
        A = account(g, c); isempty(A) && continue
        println("| $c | $(length(A)) | $(fr(fld(A, a -> a.p99))) | $(fr(fld(A, a -> a.p50))) | $(fr(fld(A, a -> a.mx))) | ",
                "$(fr(fld(A, a -> a.cmin); d = 0)) | $(fr(fld(A, a -> a.rps); d = 0)) | $(fr(fld(A, a -> a.speed))) | $(fr(fld(A, a -> a.speed_in))) | ",
                "$(fr(fld(A, a -> a.req))) | $(fr(fld(A, a -> a.comp_p))) | $(fr(fld(A, tot_p))) | $(fr(fld(A, a -> a.req / tot_p(a)))) | ",
                "$(fr(fld(A, a -> a.meas_p))) | $(fr(fld(A, a -> tot_p(a) / a.meas_p))) | $(fr(fld(A, a -> a.comp_d))) | $(fr(fld(A, tot_d))) | ",
                "$(fr(fld(A, a -> a.meas_d))) | $(fr(fld(A, a -> tot_d(a) / a.meas_d))) | $(fr(fld(A, a -> a.meas_i))) |")
    end
    println()
end

function per_round(g, cols)
    println("Per round (p99 ms · least-served · rps · compute speed · total PROC / measured PROC · total DFLT / measured DFLT):")
    println()
    for c in cols
        A = account(g, c); isempty(A) && continue
        parts = ["r$r $(f(a.p99)) · $(f(a.cmin; d = 0)) · $(f(a.rps; d = 0)) · $(f(a.speed)) · $(f(tot_p(a)))/$(f(a.meas_p)) · $(f(tot_d(a)))/$(f(a.meas_d))"
                 for (r, a) in sort(collect(A); by = first)]
        println("- **$c**: ", join(parts, "; "))
    end
    println()
end

function versus_ws(g, marks)
    W = account(g, "ws"); isempty(W) && return
    println("| mark against ws ($g) | rps speed (mark / ws) | p99 speed (ws / mark) | total PROC (ws / mark) | total DFLT (ws / mark) | measured PROC (ws / mark) | measured DFLT (ws / mark) |")
    println("|---|--:|--:|--:|--:|--:|--:|")
    for c in marks
        M = account(g, c); isempty(M) && continue
        println("| $c | $(fr(paired(M, W, (m, w) -> m.rps / w.rps))) | $(fr(paired(M, W, (m, w) -> w.p99 / m.p99))) | ",
                "$(fr(paired(M, W, (m, w) -> tot_p(w) / tot_p(m)))) | $(fr(paired(M, W, (m, w) -> tot_d(w) / tot_d(m)))) | ",
                "$(fr(paired(M, W, (m, w) -> w.meas_p / m.meas_p))) | $(fr(paired(M, W, (m, w) -> w.meas_d / m.meas_d))) |")
    end
    println()
end

function shares(dirs)
    println("| column | source | credited request share | run share (validate) | run share, two-sided pops |")
    println("|---|---|--:|--:|--:|")
    for d in dirs, fn in sort(readdir(joinpath(d, "raw", "plain"); join = false))
        m = match(r"^(m\d+v)-r(\d+)\.err$", fn); m === nothing && continue
        txt = read(joinpath(d, "raw", "plain", fn), String)
        cr = match(r"credit-run.*?credited_r_pct=([\d.]+).*?run_r_pct=([\d.]+).*?run2_r_pct=([\d.]+)", txt)
        cr === nothing && (println("| $(m[1]) r$(m[2]) | $(basename(d)) | (no credit-run line) | | |"); continue)
        println("| $(m[1]) r$(m[2]) | $(basename(d)) | $(cr[1])% | $(cr[2])% | $(cr[3])% |")
    end
    println()
end
share_of(dirs, c) = begin
    v = Float64[]
    for d in dirs
        p = joinpath(d, "raw", "plain"); isdir(p) || continue
        for fn in readdir(p)
            occursin(Regex("^$(c)-r\\d+\\.err\$"), fn) || continue
            cr = match(r"credited_r_pct=([\d.]+)", read(joinpath(p, fn), String))
            cr === nothing || push!(v, parse(Float64, cr[1]))
        end
    end
    v
end

function alone_table()
    println("| build (alone) | rounds | run wall s (median of each process's median) | PROC threads | DFLT threads | outside the pools (PROC − DFLT − :interactive) | PROC threads, spread across rounds |")
    println("|---|--:|--:|--:|--:|--:|--:|")
    for a in ("a-control", "a-v5", "a-ws", "a-base")
        rs = collect(values(col("alone", a))); isempty(rs) && continue
        tp = [num(r, "cpu_proc_s") / num(r, "acct_wall_s") for r in rs]
        td = [num(r, "cpu_default_s") / num(r, "acct_wall_s") for r in rs]
        ti = [num(r, "cpu_interactive_s") / num(r, "acct_wall_s") for r in rs]
        m = med(tp); (lo, hi) = rng(tp)
        println("| $a | $(length(rs)) | $(fr(num.(rs, "fib_median_s"))) | $(fr(tp)) | $(fr(td)) | $(fr(tp .- td .- ti)) | ",
                "$(pct(max(abs(lo / m - 1), abs(hi / m - 1)))) |")
    end
    println()
end

println("# #618 session 13, the mixed split: report of `$(OUT)`")
println()
println("## The compute alone (MIXED_ALONE=1, D = 8 s of fib_fine back to back)")
println()
alone_table()
const PLAIN = ["control", "m50", "m60", "m75", "ws", "base", "m50v"]
println("## The plain cell")
println()
table("plain", PLAIN)
per_round("plain", PLAIN)
versus_ws("plain", ["m50", "m60", "m75"])
println("## The inner cell")
println()
table("inner", ["m50", "m60", "ws"])
per_round("inner", ["m50", "m60", "ws"])
versus_ws("inner", ["m50", "m60"])
println("## The credited share (validation build)")
println()
shares(filter(!isempty, [OUT, SMOKE_OUT]))

# ---------------------------------------------------------------- the reading and the predictions
M50, M60, M75, WS, BASE = (account("plain", c) for c in ("m50", "m60", "m75", "ws", "base"))
ok(x) = isnan(x) ? "NOT READABLE" : x ? "HELD" : "MISSED"
if !isempty(M50) && !isempty(WS)
    rp = med(paired(M50, WS, (m, w) -> tot_p(w) / tot_p(m)))
    rd = med(paired(M50, WS, (m, w) -> tot_d(w) / tot_d(m)))
    serves = [c for (c, A) in (("m60", M60), ("m75", M75)) if !isempty(A) && med(fld(A, a -> a.rps)) >= med(fld(WS, a -> a.rps))]
    reading(r) = isnan(r) ? "NOT READABLE" : abs(r - 1) <= 0.05 && !isempty(serves) ? "THE SPLIT EXPLAINS IT" :
                 r > 1.05 ? "THE TREE DOES MORE WORK" : "NEITHER"
    println("## The reading")
    println()
    println("- PROC (the reading's accounting): ws total / m50 total = $(f(rp)) (median of round pairs); weights serving ws's rps or more: $(isempty(serves) ? "none" : join(serves, ", ")). **$(reading(rp))**")
    println("- DFLT (beside it): ws total / m50 total = $(f(rd)). $(reading(rd))")
    println()
    println("## The predictions")
    println()
    p1 = abs(rp - 1) <= 0.05
    wsp = med(fld(WS, a -> a.req / tot_p(a)))
    println("1. m50 and ws use the same total thread time within 5%: ws/m50 $(f(rp)) PROC ($(f(rd)) DFLT). $(ok(isnan(rp) ? NaN : p1))")
    println("2. ws's requests take 56–64% of its thread time: $(pct(wsp)) PROC ($(pct(med(fld(WS, a -> a.req / tot_d(a))))) DFLT). $(ok(isnan(wsp) ? NaN : 0.56 <= wsp <= 0.64))")
    if !isempty(M60)
        r60 = med(paired(M60, WS, (m, w) -> m.rps / w.rps)); q60 = med(paired(M60, WS, (m, w) -> m.p99 / w.p99))
        println("3. m60 serves ws's rps within 8% with p99 under half of ws's: rps $(f(r60)), p99 m60/ws $(f(q60)). $(ok(abs(r60 - 1) <= 0.08 && q60 < 0.5))")
    else
        println("3. m60: not run (cut). NOT READABLE")
    end
    if !isempty(M75)
        r75 = med(paired(M75, WS, (m, w) -> m.rps / w.rps)); p75 = med(fld(M75, a -> a.p99)); s75 = med(fld(M75, a -> a.speed))
        println("4. m75 ≥ 1.10× ws's rps, p99 ≤ 260 ms, compute 0.20–0.35×: rps $(f(r75)), p99 $(f(p75)) ms, compute $(f(s75)). $(ok(r75 >= 1.10 && p75 <= 260 && 0.20 <= s75 <= 0.35))")
    end
    dirs = filter(!isempty, [OUT, SMOKE_OUT])
    s60, s75s = share_of(dirs, "m60v"), share_of(dirs, "m75v")
    p5 = isempty(s60) || isempty(s75s) ? NaN : all(x -> abs(x - 60) <= 1.5, s60) && all(x -> abs(x - 75) <= 1.5, s75s)
    println("5. the credited share within 1.5 points of the weight at 0.6 and 0.75: m60v $(join(s60, ", "))%, m75v $(join(s75s, ", "))%. $(ok(p5))")
    q = paired(M50, WS, (m, w) -> w.p99 / m.p99)
    println("6. ws's p99 ≥ 2.5× m50's in every round: $(join(f.(q), ", ")). $(ok(isempty(q) ? NaN : all(>=(2.5), q)))")
    if !isempty(BASE)
        bp = sort(fld(BASE, a -> a.p99))
        println("7. base (#62285's partr, nothing marked) p99 over 1 s in every round: $(join(f.(bp), ", ")) ms. $(ok(all(>(1000), bp)))")
    else
        println("7. base: not run (cut). NOT READABLE")
    end
end
