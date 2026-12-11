#!/usr/bin/env bash
# #1029's memory reading, by phase, for `serve` (HTTP.jl) and Nitro's own loop (#1021 step 7): one
# fresh server process per (checkout, mode, repeat), read after a full GC at rest, after 20 plain
# requests, and with 100 SSE streams open. Run it behind bench/socket/quiet.sh.
#
#   bench/spike_server/rss_phases.sh [repeats=2]
#   BASE_ROOT=/path/to/other/checkout bench/spike_server/rss_phases.sh   # adds that checkout's rows
#
# Env: MODES ("serve h1"), THREADS (8,1), PORT (18760), SERVER_CPUS / CLIENT_CPUS (run.sh's),
#      JULIA (julia +1.13). The server script is this checkout's rss_phases.jl in every case; a
#      BASE_ROOT row runs it in that checkout's bench/ env, so it loads that checkout's Nitro.
# Prints TSV: checkout, mode, repeat, phase, RSS MiB, peak (VmHWM) MiB, live heap MiB.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
REPEATS="${1:-2}"
MODES="${MODES:-serve h1}"
THREADS="${THREADS:-8,1}"
PORT="${PORT:-18760}"
SERVER_CPUS="${SERVER_CPUS:-0,1,2,3,6,7,8,9}"
CLIENT_CPUS="${CLIENT_CPUS:-4,5,10,11}"
JULIA_BIN=$(${JULIA:-julia +1.13} --startup-file=no -e 'print(joinpath(Sys.BINDIR, Base.julia_exename()))')
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
CHECKOUTS=("this=$ROOT")
[ -n "${BASE_ROOT:-}" ] && CHECKOUTS=("base=$BASE_ROOT" "${CHECKOUTS[@]}")

printf 'checkout\tmode\trepeat\tphase\trss_mib\tpeak_mib\tlive_mib\n'
for r in $(seq 1 "$REPEATS"); do
  for co in "${CHECKOUTS[@]}"; do
    name="${co%%=*}"; dir="${co#*=}"
    for mode in $MODES; do
      if [ -n "$(ss -Hltn "sport = :$PORT")" ]; then echo "rss_phases: port $PORT busy" >&2; exit 1; fi
      fifo="$WORK/in"; out="$WORK/out"; rm -f "$fifo" "$out"; mkfifo "$fifo"
      MODE=$mode PORT=$PORT taskset -c "$SERVER_CPUS" "$JULIA_BIN" --startup-file=no --project="$dir/bench" \
        --threads="$THREADS" "$HERE/rss_phases.jl" < "$fifo" > "$out" 2> "$WORK/err" &
      pid=$!
      exec 3> "$fifo"                       # hold the write end: the server reads until it closes
      up=0
      for _ in $(seq 1 3000); do
        [ -n "$(ss -Hltn "sport = :$PORT")" ] && { up=1; break; }
        kill -0 "$pid" 2> /dev/null || break
        sleep 0.1
      done
      [ "$up" = 1 ] || { echo "rss_phases: $name $mode did not listen" >&2; cat "$WORK/err" >&2; exec 3>&-; exit 1; }
      mark() {   # one reading, waited for: its label appears on the server's stdout
        echo "$1" >&3
        for _ in $(seq 1 600); do grep -q "^$1	" "$out" && return 0; sleep 0.1; done
        echo "rss_phases: no reading for $1" >&2; return 1
      }
      mark rest
      for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:$PORT/plaintext"; done
      mark after_20
      taskset -c "$CLIENT_CPUS" "$JULIA_BIN" --startup-file=no --threads=4 "$HERE/sse_client.jl" \
        "$PORT" 100 10 8 > "$WORK/sse" 2>&1 &
      cpid=$!
      sleep 6                              # the client's 2 s ramp, then streams open and paced
      mark sse_100
      wait "$cpid"
      exec 3>&-                            # end of input: the server terminates and exits
      wait "$pid"
      while IFS=$'\t' read -r phase rss peak live; do
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$mode" "$r" "$phase" "$rss" "$peak" "$live"
      done < "$out"
    done
  done
done
