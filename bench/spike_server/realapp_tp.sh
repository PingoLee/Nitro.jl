#!/usr/bin/env bash
# Throughput and p99 of the #744 realapp's routes, HTTP.jl (`main.jl`) against the spike
# (`main_spike.jl`), for #1017. One fresh server process per (side, threads) per round; the order of
# the four rotates every round. Server and client pinned to disjoint cores, as bench/socket/run.sh
# pins them. Run it behind bench/socket/quiet.sh.
#
#   SECRETS=… AUTH_HEADER=… bench/spike_server/realapp_tp.sh [rounds=3] [duration=6s]
#
# Env: SECRETS / AUTH_HEADER as for bench/juliac/realapp/measure.sh (outside the repository; never
#      printed), PORT (18745), CONCS ("50 500"), CONFIGS (default "main@8,1 main_spike@8,1 main@8,0
#      main_spike@8,0"; since #1021 step 9 both entries serve Nitro's own loop, and a `base:` prefix,
#      `base:main@8,1`, serves the entry from BASE_ROOT's tree and env, a parent commit's `serve`),
#      BASE_ROOT, SERVER_CPUS / CLIENT_CPUS (run.sh's), JULIA (julia +1.13),
#      ROUTE_NAMES (default every route below; e.g. "health by_id bearer"), KEEP_JSON=1 (keep every
#      measured oha JSON report, which carries p99.9 and the latency histogram, under
#      bench/results/realapp-tp-<stamp>-raw/, as run.sh's KEEP_JSON does), RATE (oha's `-q`, requests
#      per second across all connections, with `--latency-correction`, as run.sh's RATE: p99 at a
#      rate both sides sustain, without throughput's own queueing; unset, saturation),
#      GC_PROBE=1 (load gc_probe.jl with `julia -L` before the entry, on both sides: the GC counters
#      right before and right after every measured run go to realapp-tp-<stamp>-gc.tsv, and each
#      collection's pause, bracketed by the run's labels, to a .gc.log beside each server log),
#      GC_PROBE_PORT (18799).
# POST /items is left out: every request adds a row, so later rounds would read a bigger table.
# Results: bench/results/realapp-tp-<stamp>.tsv (gitignored), one line per run.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
APP="$ROOT/bench/juliac/realapp"
: "${SECRETS:?set SECRETS}" "${AUTH_HEADER:?set AUTH_HEADER}"
ROUNDS="${1:-3}"
DUR="${2:-6s}"
PORT="${PORT:-18745}"
CONCS="${CONCS:-50 500}"
CONFIGS="${CONFIGS:-main@8,1 main_spike@8,1 main@8,0 main_spike@8,0}"
SERVER_CPUS="${SERVER_CPUS:-0,1,2,3,6,7,8,9}"
CLIENT_CPUS="${CLIENT_CPUS:-4,5,10,11}"
JULIA_BIN=$(${JULIA:-julia +1.13} --startup-file=no -e 'print(joinpath(Sys.BINDIR, Base.julia_exename()))')
export PORMG_POSTGRES_DRIVER=Postgres
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$ROOT/bench/results"; mkdir -p "$OUT"
RESULT="$OUT/realapp-tp-$STAMP.tsv"
RAW="$OUT/realapp-tp-$STAMP-raw"
[ "${KEEP_JSON:-0}" = 1 ] && mkdir -p "$RAW"
GC_PROBE="${GC_PROBE:-0}"
GC_PROBE_PORT="${GC_PROBE_PORT:-18799}"
GC_TSV="$OUT/realapp-tp-$STAMP-gc.tsv"
PROBE_ARGS=()
if [ "$GC_PROBE" = 1 ]; then
  PROBE_ARGS=(-L "$HERE/gc_probe.jl")
  printf 'round\tside\tthreads\troute\tconc\tphase\tsnapshot\n' > "$GC_TSV"
fi
ITEM='{"name":"widget","category":"tools","quantity":3}'
AUTH="$(sed 's/^Authorization: //' "$AUTH_HEADER")"
# name|method|path|body|expected status
ROUTES=(
  "health|GET|/health||200"
  "list|GET|/items||200"
  "by_id|GET|/items/1||200"
  "json_validate|POST|/items/validated|$ITEM|200"
  "query_path|GET|/search/tools?limit=5&min_qty=1||200"
  "session|GET|/session||200"
  "bearer|GET|/me||200"
  "file|GET|/file||200"
  "error_400|GET|/bad||400"
)
printf 'round\tside\tthreads\troute\tconc\trps\tp50_ms\tp99_ms\texpected_share\trss_rest_mib\trss_after_mib\n' > "$RESULT"
mib() { awk '$1 == "VmRSS:" { printf "%.0f", $2 / 1024 }' "/proc/$1/status"; }
# One GC snapshot from the probe: `gc_snap <label> <row prefix>`; an empty snapshot if it did not answer.
gc_snap() {
  local line=""
  if exec 3<>"/dev/tcp/127.0.0.1/$GC_PROBE_PORT"; then
    printf '%s\n' "$1" >&3
    IFS= read -r -t 5 line <&3
    exec 3<&- 3>&-
  fi
  printf '%s\t%s\n' "$2" "$line" >> "$GC_TSV"
}
listener_pid() { ss -Hltnp "sport = :$PORT" | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1; }

oha_run() {   # duration conc method path body -> json
  local args=(-z "$1" -c "$2" -m "$3" --no-tui --disable-compression --output-format json)
  [ -n "$5" ] && args+=(-T application/json -d "$5")
  [ "$4" = /me ] && args+=(-H "Authorization: $AUTH")
  [ -n "${RATE:-}" ] && args+=(-q "$RATE" --latency-correction)
  taskset -c "$CLIENT_CPUS" oha "${args[@]}" "http://127.0.0.1:$PORT$4" 2>/dev/null
}

read -r -a CFG <<<"$CONFIGS"
n=${#CFG[@]}
for round in $(seq 1 "$ROUNDS"); do
  for k in $(seq 0 $((n - 1))); do
    cfg="${CFG[$(( (k + round - 1) % n ))]}"
    side="${cfg%@*}"; threads="${cfg#*@}"
    # `base:<entry>` serves `<entry>` from BASE_ROOT's realapp, in its own env (#1021 step 9's parent
    # commit); the side keeps the prefix in every output, as `base_<entry>`.
    app="$APP"; entry="$side"
    if [ "${side#base:}" != "$side" ]; then
      [ -n "${BASE_ROOT:-}" ] || { echo "realapp_tp: $side needs BASE_ROOT" >&2; exit 1; }
      app="$BASE_ROOT/bench/juliac/realapp"; entry="${side#base:}"; side="base_$entry"
    fi
    log="$OUT/realapp-tp-$STAMP-r$round-$side-$threads.log"
    [ -n "$(ss -Hltn "sport = :$PORT")" ] && { echo "realapp_tp: port $PORT busy" >&2; exit 1; }
    [ "$GC_PROBE" = 1 ] && [ -n "$(ss -Hltn "sport = :$GC_PROBE_PORT")" ] && { echo "realapp_tp: port $GC_PROBE_PORT busy" >&2; exit 1; }
    ( set -a; . "$SECRETS"; set +a
      cd "$ROOT"; export REALAPP_ROOT="$app" PORT GC_PROBE_PORT
      exec taskset -c "$SERVER_CPUS" "$JULIA_BIN" --startup-file=no --project="$app" --threads="$threads" "${PROBE_ARGS[@]}" "$app/$entry.jl" ) >"$log" 2>&1 &
    pid=$!
    for _ in $(seq 1 3000); do
      [ -n "$(ss -Hltn "sport = :$PORT")" ] && break
      kill -0 "$pid" 2>/dev/null || { echo "realapp_tp: $side exited; see $log" >&2; exit 1; }
      sleep 0.1
    done
    spid=$(listener_pid); rest=$(mib "$spid")
    echo "round $round: $side @ $threads (pid $spid), rss at rest ${rest} MiB, load $(cut -d' ' -f1-3 /proc/loadavg)"
    for r in "${ROUTES[@]}"; do
      IFS='|' read -r name method path body want <<<"$r"
      if [ -n "${ROUTE_NAMES:-}" ]; then
        case " $ROUTE_NAMES " in *" $name "*) ;; *) continue ;; esac
      fi
      oha_run 2s 50 "$method" "$path" "$body" >/dev/null           # warm
      for c in $CONCS; do
        [ "$GC_PROBE" = 1 ] && gc_snap "r$round-$side-$threads-$name-c$c-before" "$round	$side	$threads	$name	$c	before"
        js=$(oha_run "$DUR" "$c" "$method" "$path" "$body")
        [ "$GC_PROBE" = 1 ] && gc_snap "r$round-$side-$threads-$name-c$c-after" "$round	$side	$threads	$name	$c	after"
        [ "${KEEP_JSON:-0}" = 1 ] && printf '%s\n' "$js" > "$RAW/r$round-$side-$threads-$name-c$c.json"
        rps=$(jq -r '.summary.requestsPerSec | floor' <<<"$js")
        p50=$(jq -r '(.latencyPercentiles.p50 // 0) * 1000 | . * 100 | floor / 100' <<<"$js")
        p99=$(jq -r '(.latencyPercentiles.p99 // 0) * 1000 | . * 100 | floor / 100' <<<"$js")
        share=$(jq -r --arg w "$want" '(.statusCodeDistribution[$w] // 0) as $ok | ([.statusCodeDistribution[]] | add // 0) as $all | if $all == 0 then 0 else ($ok / $all * 1000 | floor / 1000) end' <<<"$js")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t\n' "$round" "$side" "$threads" "$name" "$c" "$rps" "$p50" "$p99" "$share" "$rest" >> "$RESULT"
        printf '  %-14s c=%-4s %8s req/s  p99 %7s ms  expected %s\n' "$name" "$c" "$rps" "$p99" "$share"
      done
    done
    after=$(mib "$spid")
    # The after-load RSS goes on every line of this process.
    sed -i "s/^\($round\t$side\t$threads\t.*\)\t$/\1\t$after/" "$RESULT"
    echo "  rss after ${after} MiB"
    kill "$pid"; wait "$pid" 2>/dev/null
    for _ in $(seq 1 100); do [ -z "$(ss -Hltn "sport = :$PORT")" ] && break; sleep 0.1; done
    # The collections and the run labels, out of a log that also holds an access-log line per request.
    [ "$GC_PROBE" = 1 ] && grep -aoE 'GC: pause [0-9.]+ms\. collected [0-9.]+MB\. (incr|full)( recollect)?|heap_size [0-9.]+ MB, heap_target [0-9.]+ MB|GCPROBE [^ ]+ t_ns=[0-9]+|GCPROBE failed: [A-Za-z]+' "$log" > "${log%.log}.gc.log"
  done
done
echo "results: $RESULT"
[ "$GC_PROBE" = 1 ] && echo "gc snapshots: $GC_TSV"
