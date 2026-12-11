#!/usr/bin/env bash
# WebSocket echo, `serve` (HTTP.jl's listener until #1021 step 9) against Nitro's own HTTP/1.1 loop,
# both serving `Nitro.WebSocket` (#1021 step 5). Since step 9 both sides of one checkout are the loop;
# `BASE_ROOT` adds a `base` side served from another checkout (a parent commit). The same shape as stream_bench.sh (#1021 step 4).
#
#   bench/socket/quiet.sh ws bench/spike_server/ws_bench.sh [rounds=3]
#
# Per round, per layout (LAYOUTS, default "8,1 8,0"), per side (SIDES, below; the order alternates by
# round), one fresh server (ws_server.jl) on SERVER_CPUS, and on CLIENT_CPUS, for each N in WS_NS
# (default "100 1000"): N clients each in a closed send-and-wait-for-the-echo loop of WS_BYTES-byte
# text messages (default 32) for WS_SECONDS (default 30): messages/s, round-trip p50/p99/max
# (ws_client.jl). RSS (VmRSS) after each cell, and the peak (VmHWM) at the end.
#
# Output: bench/results/ws-<stamp>.tsv, and the servers' logs beside it.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
ROUNDS="${1:-3}"
LAYOUTS="${LAYOUTS:-8,1 8,0}"
WS_NS="${WS_NS:-100 1000}"
WS_SECONDS="${WS_SECONDS:-30}"
WS_BYTES="${WS_BYTES:-32}"
SERVER_CPUS="${SERVER_CPUS:-0,1,2,3,6,7,8,9}"
CLIENT_CPUS="${CLIENT_CPUS:-4,5,10,11}"
# SIDES: the servers each round runs, the order reversed every other round. Default `serve h1` (the
# same server since #1021 step 9); with BASE_ROOT set, `base serve`: `base` is `serve` from that
# checkout's tree and bench/ env, so a change is measured against its parent commit.
BASE_ROOT="${BASE_ROOT:-}"
if [ -n "$BASE_ROOT" ]; then SIDES="${SIDES:-base serve}"; else SIDES="${SIDES:-serve h1}"; fi
case " $SIDES " in *" base "*) [ -n "$BASE_ROOT" ] || { echo "$0: side base needs BASE_ROOT" >&2; exit 2; } ;; esac
PORT="${PORT:-18760}"
JULIA="${JULIA:-julia +1.13}"
read -r -a JULIA_CMD <<<"$JULIA"
for tool in taskset ss curl; do command -v "$tool" >/dev/null || { echo "ws_bench: $tool not found" >&2; exit 2; }; done

STAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$ROOT/bench/results"
OUT="$ROOT/bench/results/ws-$STAMP.tsv"
printf 'round\tside\tthreads\tcell\tclients\tmessages\tmsgs_per_s\tp50_ms\tp99_ms\tmax_ms\tfailed\trss_mib\n' >"$OUT"
echo "ws_bench: $OUT  (julia: $("${JULIA_CMD[@]}" --version), server CPUs $SERVER_CPUS, client CPUs $CLIENT_CPUS)"

rss() { awk -v k="$2" '$1 == k":" { printf "%d", $2 / 1024 }' "/proc/$1/status" 2>/dev/null || echo NA; }

start_server() {  # side threads -> sets SPID
  local side=$1 threads=$2 log="$ROOT/bench/results/ws-$STAMP-$side-${threads/,/_}-r$r.log"
  # `base` is `serve` from BASE_ROOT's tree, in its own bench/ env: HTTP.jl's server on a checkout
  # before #1021 step 9, the parent commit of a change.
  local tree=$ROOT mode=$side
  [ "$side" = base ] && { tree=$BASE_ROOT; mode=serve; }
  MODE=$mode PORT=$PORT taskset -c "$SERVER_CPUS" "${JULIA_CMD[@]}" --project="$tree/bench" \
      --threads="$threads" "$tree/bench/spike_server/ws_server.jl" >"$log" 2>&1 &
  SPID=$!
  for _ in $(seq 600); do
    ss -ltn "( sport = :$PORT )" 2>/dev/null | grep -q LISTEN && break
    kill -0 "$SPID" 2>/dev/null || { echo "ws_bench: the server died, see $log" >&2; exit 1; }
    sleep 0.2
  done
}

stop_server() {
  kill "$SPID" 2>/dev/null || true
  for _ in $(seq 100); do kill -0 "$SPID" 2>/dev/null || return 0; sleep 0.1; done
  kill -9 "$SPID" 2>/dev/null || true
}

for r in $(seq "$ROUNDS"); do
  for threads in $LAYOUTS; do
    sides="$SIDES"; [ $((r % 2)) -eq 0 ] && sides="$(echo "$SIDES" | awk '{for (i = NF; i > 0; i--) printf "%s%s", $i, (i > 1 ? " " : "")}')"
    for side in $sides; do
      start_server "$side" "$threads"
      # Warm-up: a few clients for a few seconds.
      taskset -c "$CLIENT_CPUS" "${JULIA_CMD[@]}" --project="$ROOT/bench" --threads=4 "$HERE/ws_client.jl" \
          "$PORT" 8 3 "$WS_BYTES" >/dev/null
      for n in $WS_NS; do
        line="$(taskset -c "$CLIENT_CPUS" "${JULIA_CMD[@]}" --project="$ROOT/bench" --threads=4 \
                "$HERE/ws_client.jl" "$PORT" "$n" "$WS_SECONDS" "$WS_BYTES")"
        IFS=$'\t' read -r cn msgs mps p50 p99 mx failed <<<"$line"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$side" "$threads" "echo" "$cn" "$msgs" "$mps" \
          "$p50" "$p99" "$mx" "$failed" "$(rss "$SPID" VmRSS)" >>"$OUT"
        sleep 2
      done
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$side" "$threads" "rss_peak" "" "" "" "" "" "" "" \
        "$(rss "$SPID" VmHWM)" >>"$OUT"
      stop_server
      sleep 3
    done
  done
done
echo "ws_bench: done, $OUT"
