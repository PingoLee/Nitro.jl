#!/usr/bin/env bash
# SSE streams and streamed files, `serve` (HTTP.jl until #1021 step 9) against Nitro's own HTTP/1.1
# loop: the two bodies the spike answered 500 (#1021 step 4). Since step 9 both sides of one checkout
# are the loop; `BASE_ROOT` adds a `base` side served from another checkout (a parent commit).
#
#   bench/socket/quiet.sh stream bench/spike_server/stream_bench.sh [rounds=3]
#
# Per round, per layout (LAYOUTS, default "8,1 8,0"), per side (SIDES, below; the order alternates by
# round), one fresh server (stream_server.jl) on SERVER_CPUS, and on CLIENT_CPUS:
#   - SSE: N clients (SSE_NS, default "100 1000"), each one stream of SSE_RATE events/s (default 10),
#     for SSE_SECONDS (default 30): events/s delivered, produce-to-receive p50/p99/max (sse_client.jl);
#   - a 64 MiB streamed file through oha at c = 8 and 64 (FILE_SECONDS, default 20 s): MB/s, req/s and
#     p99 per download;
#   - a 2 MiB streamed file through oha at c = 50 for SMALL_SECONDS (default 10 s): req/s, p99.
# RSS (VmRSS) of the server after each cell, and its peak (VmHWM) at the end. Each server gets a
# warm-up first: one SSE stream and both files.
#
# Output: bench/results/stream-<stamp>.tsv, one line per cell, and the servers' logs beside it.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
ROUNDS="${1:-3}"
LAYOUTS="${LAYOUTS:-8,1 8,0}"
SSE_NS="${SSE_NS:-100 1000}"
SSE_RATE="${SSE_RATE:-10}"
SSE_SECONDS="${SSE_SECONDS:-30}"
FILE_SECONDS="${FILE_SECONDS:-20}"
SMALL_SECONDS="${SMALL_SECONDS:-10}"
SERVER_CPUS="${SERVER_CPUS:-0,1,2,3,6,7,8,9}"
CLIENT_CPUS="${CLIENT_CPUS:-4,5,10,11}"
# SIDES: the servers each round runs, the order reversed every other round. Default `serve h1` (the
# same server since #1021 step 9); with BASE_ROOT set, `base serve`: `base` is `serve` from that
# checkout's tree and bench/ env, so a change is measured against its parent commit.
BASE_ROOT="${BASE_ROOT:-}"
if [ -n "$BASE_ROOT" ]; then SIDES="${SIDES:-base serve}"; else SIDES="${SIDES:-serve h1}"; fi
case " $SIDES " in *" base "*) [ -n "$BASE_ROOT" ] || { echo "$0: side base needs BASE_ROOT" >&2; exit 2; } ;; esac
PORT="${PORT:-18750}"
JULIA="${JULIA:-julia +1.13}"
read -r -a JULIA_CMD <<<"$JULIA"
for tool in oha taskset jq ss curl; do command -v "$tool" >/dev/null || { echo "stream_bench: $tool not found" >&2; exit 2; }; done

STAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$ROOT/bench/results"
OUT="$ROOT/bench/results/stream-$STAMP.tsv"
FILES="$(mktemp -d)"
trap 'rm -rf "$FILES"' EXIT
head -c $((64 * 1024 * 1024)) /dev/urandom >"$FILES/big64.bin"
head -c $((2 * 1024 * 1024)) /dev/urandom >"$FILES/two.bin"
printf 'round\tside\tthreads\tcell\tclients\tevents_per_s_or_rps\tmb_per_s\tp50_ms\tp99_ms\tmax_ms\tearly_or_errors\trss_mib\n' >"$OUT"
echo "stream_bench: $OUT  (julia: $("${JULIA_CMD[@]}" --version), server CPUs $SERVER_CPUS, client CPUs $CLIENT_CPUS)"

rss() { awk -v k="$2" '$1 == k":" { printf "%d", $2 / 1024 }' "/proc/$1/status" 2>/dev/null || echo NA; }

start_server() {  # side threads -> sets SPID
  local side=$1 threads=$2 log="$ROOT/bench/results/stream-$STAMP-$side-${threads/,/_}-r$r.log"
  # `base` is `serve` from BASE_ROOT's tree, in its own bench/ env: HTTP.jl's server on a checkout
  # before #1021 step 9, the parent commit of a change.
  local tree=$ROOT mode=$side
  [ "$side" = base ] && { tree=$BASE_ROOT; mode=serve; }
  MODE=$mode PORT=$PORT FILES=$FILES taskset -c "$SERVER_CPUS" "${JULIA_CMD[@]}" --project="$tree/bench" \
      --threads="$threads" "$tree/bench/spike_server/stream_server.jl" >"$log" 2>&1 &
  SPID=$!
  for _ in $(seq 600); do
    ss -ltn "( sport = :$PORT )" 2>/dev/null | grep -q LISTEN && break
    kill -0 "$SPID" 2>/dev/null || { echo "stream_bench: the server died, see $log" >&2; exit 1; }
    sleep 0.2
  done
}

stop_server() {
  kill "$SPID" 2>/dev/null || true
  for _ in $(seq 100); do kill -0 "$SPID" 2>/dev/null || return 0; sleep 0.1; done
  kill -9 "$SPID" 2>/dev/null || true
}

oha_cell() {  # cell url c seconds
  local js
  js="$(taskset -c "$CLIENT_CPUS" oha -z "$4" -c "$3" -m GET --no-tui --disable-compression --output-format json "$2")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$side" "$threads" "$1" "$3" \
    "$(jq -r '.summary.requestsPerSec | . * 10 | floor / 10' <<<"$js")" \
    "$(jq -r '(.summary.sizePerSec // 0) / 1048576 | . * 10 | floor / 10' <<<"$js")" \
    "$(jq -r '(.latencyPercentiles.p50 // 0) * 1000 | . * 100 | floor / 100' <<<"$js")" \
    "$(jq -r '(.latencyPercentiles.p99 // 0) * 1000 | . * 100 | floor / 100' <<<"$js")" \
    "$(jq -r '(.summary.slowest // 0) * 1000 | . * 100 | floor / 100' <<<"$js")" \
    "$(jq -r '[.errorDistribution // {} | to_entries[] | .value] | add // 0' <<<"$js")" \
    "$(rss "$SPID" VmRSS)" >>"$OUT"
}

for r in $(seq "$ROUNDS"); do
  for threads in $LAYOUTS; do
    sides="$SIDES"; [ $((r % 2)) -eq 0 ] && sides="$(echo "$SIDES" | awk '{for (i = NF; i > 0; i--) printf "%s%s", $i, (i > 1 ? " " : "")}')"
    for side in $sides; do
      start_server "$side" "$threads"
      # Warm-up: one stream and both files.
      taskset -c "$CLIENT_CPUS" "${JULIA_CMD[@]}" --project="$ROOT/bench" --threads=4 "$HERE/sse_client.jl" \
          "$PORT" 4 "$SSE_RATE" 2 >/dev/null
      curl -s -o /dev/null "http://127.0.0.1:$PORT/files/big64.bin"
      curl -s -o /dev/null "http://127.0.0.1:$PORT/files/two.bin"
      for n in $SSE_NS; do
        line="$(taskset -c "$CLIENT_CPUS" "${JULIA_CMD[@]}" --project="$ROOT/bench" --threads=4 \
                "$HERE/sse_client.jl" "$PORT" "$n" "$SSE_RATE" "$SSE_SECONDS")"
        IFS=$'\t' read -r cn events eps p50 p99 mx early <<<"$line"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$side" "$threads" "sse" "$cn" "$eps" "" \
          "$p50" "$p99" "$mx" "$early" "$(rss "$SPID" VmRSS)" >>"$OUT"
        sleep 2
      done
      oha_cell file64 "http://127.0.0.1:$PORT/files/big64.bin" 8 "${FILE_SECONDS}s"
      oha_cell file64 "http://127.0.0.1:$PORT/files/big64.bin" 64 "${FILE_SECONDS}s"
      oha_cell file2 "http://127.0.0.1:$PORT/files/two.bin" 50 "${SMALL_SECONDS}s"
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$side" "$threads" "rss_peak" "" "" "" "" "" "" "" \
        "$(rss "$SPID" VmHWM)" >>"$OUT"
      stop_server
      sleep 3
    done
  done
done
echo "stream_bench: done, $OUT"
