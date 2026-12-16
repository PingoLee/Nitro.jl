#!/usr/bin/env bash
# bench/h1-conn-budget (MEASUREMENT BRANCH ONLY): where a keep-alive request's time goes on the
# connection task (Step A). For each run: one server.jl process (MODE, --threads, H1PROBE), warmed
# with oha, then one WINDOW of oha at CONNS connections on ROUTE, with
#   - the loop probe's per-step sums over the window (`/h1probe`, reset just before it),
#   - the CPU time of the process's main thread (Julia thread 1: the interactive thread at N,1, a
#     default thread at N,0) and of the whole process, from /proc, over the window,
#   - oha's requests/s and percentiles.
# Rounds interleave the runs; one JSON line per run goes to $OUT/runs.jsonl.
#
# Usage: bench/socket/h1budget_probe.sh "<mode@threads@probe> ..." [rounds] [window]
#   bench/socket/quiet.sh h1probe flock -x ~/app/.measure.lock \
#     bench/socket/h1budget_probe.sh "nitro@8,1@1 nitro@8,1@0 nitro_notimeouts@8,1@1" 3 6
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SPECS="$1"; ROUNDS="${2:-3}"; WINDOW="${3:-6}"
ROUTE="${ROUTE:-/plaintext}"; CONNS="${CONNS:-500}"
SERVER_CPUS="${SERVER_CPUS:-0,1,2,3,6,7,8,9}"; CLIENT_CPUS="${CLIENT_CPUS:-4,5,10,11}"
JULIA="${JULIA:-julia +1.13}"
PROJECT="${PROJECT:-$ROOT/bench}"
OUT="${OUT:-$ROOT/bench/results/h1budget-probe-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"
CLK_TCK="$(getconf CLK_TCK)"
ticks() { awk '{print $14 + $15}' "/proc/$1/task/$2/stat"; }
proc_ticks() { awk '{print $14 + $15}' "/proc/$1/stat"; }
echo "h1budget probe: [$SPECS], $ROUTE c=$CONNS, $ROUNDS x ${WINDOW}s, out $OUT"
echo "load: $(cut -d' ' -f1-3 /proc/loadavg); users: $(who | awk '{print $1}' | sort -u | tr '\n' ' ')"
echo "julia: $($JULIA --version); governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)"
port=19300
for round in $(seq 1 "$ROUNDS"); do
  for spec in $SPECS; do
    IFS=@ read -r mode threads probe <<<"$spec"
    port=$((port + 1))
    tag="r$round-$mode-t${threads/,/_}-p$probe"
    H1PROBE="$probe" MODE="$mode" PORT="$port" taskset -c "$SERVER_CPUS" $JULIA --project="$PROJECT" \
      --threads="$threads" "$HERE/server.jl" > "$OUT/$tag.log" 2>&1 &
    pid=$!
    for _ in $(seq 1 240); do curl -fsS -o /dev/null "http://127.0.0.1:$port/health" 2>/dev/null && break; sleep 0.5; done
    taskset -c "$CLIENT_CPUS" oha -z 3s -c "$CONNS" --no-tui "http://127.0.0.1:$port$ROUTE" > /dev/null 2>&1
    [ "$probe" = 1 ] && curl -fsS -o /dev/null "http://127.0.0.1:$port/h1probe"
    sleep 1
    m0=$(ticks "$pid" "$pid"); p0=$(proc_ticks "$pid")
    taskset -c "$CLIENT_CPUS" oha -z "${WINDOW}s" -c "$CONNS" --no-tui --output-format json \
      "http://127.0.0.1:$port$ROUTE" > "$OUT/$tag-oha.json" 2>/dev/null
    m1=$(ticks "$pid" "$pid"); p1=$(proc_ticks "$pid")
    pr='{}'
    [ "$probe" = 1 ] && pr="$(curl -fsS "http://127.0.0.1:$port/h1probe")"
    kill "$pid"; wait "$pid" 2>/dev/null
    python3 - "$OUT/$tag-oha.json" "$tag" "$mode" "$threads" "$probe" "$round" "$((m1 - m0))" "$((p1 - p0))" "$CLK_TCK" "$pr" >> "$OUT/runs.jsonl" <<'PY'
import json, sys
f, tag, mode, threads, probe, rnd, mt, pt, hz, pr = sys.argv[1:]
o = json.load(open(f))
s = o["summary"]; lp = o.get("latencyPercentiles", {})
n = sum(v for k, v in o.get("statusCodeDistribution", {}).items() if k.startswith("2"))
row = dict(tag=tag, mode=mode, threads=threads, probe=int(probe), round=int(rnd),
           rps=s["requestsPerSec"], n=n, p50=lp.get("p50"), p99=lp.get("p99"), p999=lp.get("p99.9"),
           main_ticks=int(mt), proc_ticks=int(pt), hz=int(hz),
           main_ns_per_req=(int(mt) * 1e9 / int(hz) / n) if n else None,
           proc_ns_per_req=(int(pt) * 1e9 / int(hz) / n) if n else None,
           probe_sums=json.loads(pr))
print(json.dumps(row))
PY
    tail -1 "$OUT/runs.jsonl" | python3 -c 'import json,sys; r=json.loads(sys.stdin.read()); print(f"{r[\"tag\"]}: {r[\"rps\"]:.0f} req/s, main {r[\"main_ns_per_req\"]:.0f} ns/req, proc {r[\"proc_ns_per_req\"]:.0f} ns/req")'
  done
done
