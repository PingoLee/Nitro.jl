#!/usr/bin/env bash
# What the timeout sweeper (#1068) costs a server with many idle keep-alive connections: `/plaintext`
# at c=CONNS with N_IDLE idle connections held open beside it, against the same run without them,
# interleaved in one server process (`MODE=nitro`, serve's default timeouts), the order reversed in
# even rounds. The server times one pass of the sweeper's loop every second (`SWEEP_PROBE=1`,
# server.jl), and each tick is read against the window it fell in. Run it behind quiet.sh, under
# the exclusive measurement lock.
#
#   bench/socket/sweep_cost.sh [rounds=6] [duration=6s]
#
# Env: N_IDLE (5000), THREADS (8,1), CONNS (50), ROUTE (/plaintext), PORT (18761), SERVER_CPUS /
#      CLIENT_CPUS (run.sh's), JULIA (julia +1.13).
# Results: bench/results/sweep-cost-<stamp>.tsv (one line per window) and -ticks.txt (the probe's).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
ROUNDS="${1:-6}"; DUR="${2:-6s}"
N_IDLE="${N_IDLE:-5000}"; THREADS="${THREADS:-8,1}"; CONNS="${CONNS:-50}"; ROUTE="${ROUTE:-/plaintext}"
PORT="${PORT:-18761}"
SERVER_CPUS="${SERVER_CPUS:-0,1,2,3,6,7,8,9}"; CLIENT_CPUS="${CLIENT_CPUS:-4,5,10,11}"
JULIA_BIN=$(${JULIA:-julia +1.13} --startup-file=no -e 'print(joinpath(Sys.BINDIR, Base.julia_exename()))')
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$ROOT/bench/results"; mkdir -p "$OUT"
RESULT="$OUT/sweep-cost-$STAMP.tsv"; TICKS="$OUT/sweep-cost-$STAMP-ticks.txt"; LOG="$OUT/sweep-cost-$STAMP-server.log"
[ -n "$(ss -Hltn "sport = :$PORT")" ] && { echo "sweep_cost: port $PORT busy" >&2; exit 1; }
env MODE=nitro PORT="$PORT" SWEEP_PROBE=1 SWEEP_PROBE_OUT="$TICKS" taskset -c "$SERVER_CPUS" \
    "$JULIA_BIN" --startup-file=no --project="$ROOT/bench" --threads="$THREADS" "$HERE/server.jl" >"$LOG" 2>&1 &
spid=$!
trap 'kill $spid 2>/dev/null; [ -n "${hpid:-}" ] && kill $hpid 2>/dev/null' EXIT
for _ in $(seq 1 3000); do
  [ -n "$(ss -Hltn "sport = :$PORT")" ] && break
  kill -0 "$spid" 2>/dev/null || { echo "sweep_cost: server exited; see $LOG" >&2; exit 1; }
  sleep 0.1
done
taskset -c "$CLIENT_CPUS" oha -z 3s -c "$CONNS" --no-tui "http://127.0.0.1:$PORT$ROUTE" >/dev/null 2>&1   # warm
printf 'round\tcond\trps\tp50_ms\tp99_ms\tt_start\tt_end\n' > "$RESULT"
for round in $(seq 1 "$ROUNDS"); do
  if [ $((round % 2)) = 1 ]; then order="idle none"; else order="none idle"; fi
  for cond in $order; do
    hpid=""
    if [ "$cond" = idle ]; then
      hlog="$OUT/sweep-cost-$STAMP-holder-r$round.log"
      PORT="$PORT" taskset -c "$CLIENT_CPUS" "$JULIA_BIN" --startup-file=no "$HERE/idle_holder.jl" "$N_IDLE" >"$hlog" 2>&1 &
      hpid=$!
      for _ in $(seq 1 1200); do grep -q '^held' "$hlog" && break; kill -0 $hpid 2>/dev/null || break; sleep 0.1; done
      grep -q '^held' "$hlog" || { echo "sweep_cost: the holder did not open $N_IDLE connections; see $hlog" >&2; exit 1; }
      sleep 2   # two ticks over the held connections before the window
    fi
    t0=$(date +%s.%N)
    js=$(taskset -c "$CLIENT_CPUS" oha -z "$DUR" -c "$CONNS" --no-tui --disable-compression --output-format json "http://127.0.0.1:$PORT$ROUTE" 2>/dev/null)
    t1=$(date +%s.%N)
    rps=$(jq -r '.summary.requestsPerSec | floor' <<<"$js")
    p50=$(jq -r '(.latencyPercentiles.p50 // 0) * 1000 | . * 1000 | floor / 1000' <<<"$js")
    p99=$(jq -r '(.latencyPercentiles.p99 // 0) * 1000 | . * 1000 | floor / 1000' <<<"$js")
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$round" "$cond" "$rps" "$p50" "$p99" "$t0" "$t1" >> "$RESULT"
    printf 'round %s %-4s %8s req/s p50 %s ms p99 %s ms\n' "$round" "$cond" "$rps" "$p50" "$p99"
    if [ -n "$hpid" ]; then
      kill "$hpid"; wait "$hpid" 2>/dev/null; hpid=""
      sleep 3   # the server sees the holder's connections close
    fi
  done
done
echo "results: $RESULT"
echo "ticks: $TICKS"
