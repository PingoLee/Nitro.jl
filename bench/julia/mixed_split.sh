#!/usr/bin/env bash
# #618 session 13, the mixed split: the mixed cell (bench/tasks/mixed_cell.jl, as session 2 ran it in
# master_measure.sh's cmixed step: 500 :interactive clients each spawning a 2 ms task and waiting, beside
# fib_fine looping unmarked on :default, --threads=8,1, CPUs 0,1,2,3,6,7,8,9) read as an account of the
# pool's time: the native mark (julia-v5) at the weights 0.5, 0.6 and 0.75 beside JuliaLang/julia#62285's
# work-stealing build (ws), its partr build (base) and master's pinned control, every process with
# ACCOUNT=1 (the :default threads' OS CPU time over the cell's window). Local experiments; nothing here
# is proposed to Julia.
#
# Groups, each one bench/socket/quiet.sh block, in run order:
#   plain  control m50 m60 m75 ws base m50v, PLAIN_ROUNDS (6) rounds
#   alone  the compute alone (MIXED_ALONE=1): a-control (pin-control, A), a-v5 (v5, N: the warm-up arms
#          the pool flag as the cell's does), a-ws, a-base (A), ALONE_ROUNDS (6) rounds
#   inner  m50 m60 ws with SHAPE=inner, INNER_ROUNDS (3) rounds
# In each group one throwaway process (the first column) runs first, then per round the columns rotated
# by (round - 1), each a fresh process. m50v (julia-v5-validate, VALIDATE=1) is for the credited share
# only and is never read for speed.
#
# Resumable from a cell: every process writes raw/<group>/<column>-r<N>.tsv (+ .err), renamed into place
# only when it exited 0; a rerun skips every cell already there (a failed cell is logged as RESULT and
# left for a rerun). STEPS="<names>" picks steps (env plain alone inner); the default runs them all.
# Before every group, the ps check: a julia, oha or go-server process that is not the driver's own STOPS
# the driver (exit 2) with the process described in the log; nothing is ever signalled. After every
# group, the cache check over the five builds' depots: a compiled/ file created or replaced during a
# timed group STOPS it. DEADLINE=<epoch s>: past it, plain drops m60 then base from its remaining rounds,
# and inner is skipped (the prompt's cut order); m50, m75, ws and the compute alone are never cut.
#
# Usage (detached): setsid nohup bench/julia/mixed_split.sh > <OUT>/driver.out 2>&1 < /dev/null &
#   SMOKE=1: ungated, into results/s13-smoke: one round of every column plus m60v and m75v, one round of
#   inner and alone, and a second plain round of m50 and ws (for the report); never a measurement.
# Report: julia bench/julia/mixed_split_report.jl <OUT>
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
J="$HOME/app/julia-618-master"
B="$J/bin"
T="$HOME/app/julia-618/bin"
export SMOKE="${SMOKE:-0}"
[ "${1:-}" = --run ] && [ -n "${S13_OUT:-}" ] && OUT="$S13_OUT"
if [ "$SMOKE" = 1 ]; then
  export NOGATE=1
  OUT="${OUT:-$J/results/s13-smoke}"
  PLAIN_ROUNDS=1 ALONE_ROUNDS=1 INNER_ROUNDS=1
else
  OUT="${OUT:-$J/results/s13}"
  PLAIN_ROUNDS="${PLAIN_ROUNDS:-6}" ALONE_ROUNDS="${ALONE_ROUNDS:-6}" INNER_ROUNDS="${INNER_ROUNDS:-3}"
fi
mkdir -p "$OUT"
export S13_OUT="$OUT"
export S13_DRIVER_PID="${S13_DRIVER_PID:-$$}"
LOG="$OUT/driver.log"
CPUS="0,1,2,3,6,7,8,9"
CELL="$ROOT/bench/tasks/mixed_cell.jl"
PLAIN_COLS="control m50 m60 m75 ws base m50v"
ALONE_COLS="a-control a-v5 a-ws a-base"
INNER_COLS="m50 m60 ws"

declare -A WR=(
  [control]="$B/julia-pin-control" [m50]="$B/julia-v5" [m60]="$B/julia-v5" [m75]="$B/julia-v5"
  [ws]="$T/julia-ws" [base]="$T/julia-base"
  [m50v]="$B/julia-v5-validate" [m60v]="$B/julia-v5-validate" [m75v]="$B/julia-v5-validate"
  [a-control]="$B/julia-pin-control" [a-v5]="$B/julia-v5" [a-ws]="$T/julia-ws" [a-base]="$T/julia-base")
declare -A EV=(
  [control]="VARIANT=A" [m50]="VARIANT=N" [m60]="VARIANT=N60" [m75]="VARIANT=N75"
  [ws]="VARIANT=A" [base]="VARIANT=A"
  [m50v]="VARIANT=N VALIDATE=1" [m60v]="VARIANT=N60 VALIDATE=1" [m75v]="VARIANT=N75 VALIDATE=1"
  [a-control]="VARIANT=A MIXED_ALONE=1" [a-v5]="VARIANT=N MIXED_ALONE=1"
  [a-ws]="VARIANT=A MIXED_ALONE=1" [a-base]="VARIANT=A MIXED_ALONE=1")

# Under quiet.sh (`--run`) stdout already goes to the log: write the line once.
IN_RUN=0; [ "${1:-}" = --run ] && IN_RUN=1
log() { if [ "$IN_RUN" = 1 ]; then echo "[$(date '+%F %T')] $*"; else echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; fi; }
own_proc() {   # pid -> 0 when S13_DRIVER_PID is among its ancestors (or is it)
  local p="$1" n=0
  while [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$n" -lt 64 ]; do
    [ "$p" = "$S13_DRIVER_PID" ] && return 0
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"; n=$((n + 1))
  done
  return 1
}
foreign_procs() {
  local p
  ps -eo pid=,comm= | awk '$2 == "julia" || $2 == "oha" || $2 == "go-server" { print $1 }' |
    while read -r p; do own_proc "$p" || echo "$p"; done
}
describe_proc() {
  local p="$1" pp
  pp="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
  echo "pid $p, started $(ps -o lstart= -p "$p" 2>/dev/null | tr -s ' '), parent $pp ($(ps -o comm= -p "${pp:-0}" 2>/dev/null || echo '?')), cwd $(readlink "/proc/$p/cwd" 2>/dev/null || echo '?'), cmd: $(tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | cut -c1-400)"
}
ps_check() {   # label -> 0, or STOP (exit 2) naming every foreign process; nothing is signalled
  local pids p
  mapfile -t pids < <(foreign_procs)
  [ "${#pids[@]}" -eq 0 ] && { log "ps check $1: no julia/oha/go-server outside the driver"; return 0; }
  for p in "${pids[@]}"; do log "ps check $1: FOREIGN $(describe_proc "$p")"; done
  log "STOP: ps check $1 found ${#pids[@]} foreign process(es); name them in the notes, then rerun (finished cells are kept)"
  exit 2
}
DEPOTS=("$J/depot-pin-control" "$J/depot-v5" "$J/depot-v5-validate" "$HOME/app/julia-618/depot-ws" "$HOME/app/julia-618/depot-base" "$HOME/.julia")
snap() { local d; for d in "${DEPOTS[@]}"; do [ -d "$d/compiled" ] && find "$d/compiled" -type f -printf '%p %s %i\n' 2>/dev/null; done | sort; }
objsnap() { find "${DEPOTS[@]}" -path '*objcache*' -name data.mdb -printf '%p %s %T@\n' 2>/dev/null | sort; }
results_mark() { ls -1 "$ROOT/bench/results" 2>/dev/null | sort >"$OUT/.results-before"; }
results_move() {   # group: quiet.sh's sample files into the group's directory
  local f d="$OUT/quiet"
  mkdir -p "$d"
  comm -13 "$OUT/.results-before" <(ls -1 "$ROOT/bench/results" 2>/dev/null | sort) | while read -r f; do
    case "$f" in ""|go-server|fairness) continue ;; esac
    mv "$ROOT/bench/results/$f" "$d/"
  done
}
rotated() {   # round, items... -> the items rotated by (round - 1) mod n
  local r="$1"; shift
  local n=$# k a i out=(); k=$(( ((r - 1) % n + n) % n )); a=("$@")
  for ((i = 0; i < n; i++)); do out+=("${a[$(( (i + k) % n ))]}"); done
  echo "${out[*]}"
}

# One process: group, column, round, extra env... A throwaway (round 0) always reruns.
one_cell() {
  local g="$1" col="$2" r="$3"; shift 3
  local d="$OUT/raw/$g" f rc t0
  mkdir -p "$d"
  f="$d/$col-r$r"; [ "$r" = 0 ] && f="$d/throwaway-$col-r0"
  [ "$r" != 0 ] && [ -s "$f.tsv" ] && { log "cell $g $col r$r: done already, skipped"; return 0; }
  t0=$(date +%s)
  # shellcheck disable=SC2086
  env ACCOUNT=1 ${EV[$col]} ROUND="$r" "$@" timeout -s KILL "${TIMEOUT_S:-900}" taskset -c "$CPUS" \
    "${WR[$col]}" --threads=8,1 "$CELL" >"$f.tsv.part" 2>"$f.err"; rc=$?
  if [ "$rc" = 0 ] && [ -s "$f.tsv.part" ]; then
    mv "$f.tsv.part" "$f.tsv"; log "cell $g $col r$r: ok in $(( $(date +%s) - t0 )) s"
  else
    log "RESULT: cell $g $col r$r exited $rc after $(( $(date +%s) - t0 )) s (kept $f.err; a rerun retries it)"
  fi
  return 0
}
past_deadline() { [ -n "${DEADLINE:-}" ] && [ "$(date +%s)" -ge "$DEADLINE" ]; }

# A group's processes, one quiet block: the throwaway, then the rounds, rotated.
group_run() {   # group, columns, rounds, extra env...
  local g="$1" cols="$2" n="$3" r col first; shift 3
  first="${cols%% *}"
  one_cell "$g" "$first" 0 "$@"
  for r in $(seq 1 "$n"); do
    if [ "$g" = plain ] && past_deadline; then
      cols="$(echo " $cols " | sed 's/ m60 / /; s/ base / /' | xargs)"
      log "CUT: past the deadline, plain round $r runs [$cols] (m60 and base dropped)"
    fi
    for col in $(rotated "$r" $cols); do one_cell "$g" "$col" "$r" "$@"; done
  done
  [ "$SMOKE" = 1 ] && [ "$g" = plain ] && { for col in m60v m75v; do one_cell "$g" "$col" 1 "$@"; done
    for col in m50 ws; do one_cell "$g" "$col" 2 "$@"; done; }
  return 0
}

gated() {   # label, group args...: quiet.sh around `$0 --run group_run ...`, retried twice on 3/4
  local label="$1" attempt=1 rc o0 o1 s0 own; shift
  ps_check "$label"
  s0="$(snap)"; o0="$(objsnap)"; results_mark
  while :; do
    if [ "${NOGATE:-0}" = 1 ]; then group_run "$@"; rc=$?
    else "$ROOT/bench/socket/quiet.sh" "618s13-$label" "$0" --run group_run "$@" >>"$LOG" 2>&1; rc=$?; fi
    { [ "$rc" = 3 ] || [ "$rc" = 4 ]; } || break
    [ "$attempt" -le 2 ] || break
    log "gated $label: attempt $attempt ended with status $rc; retrying (finished cells are kept)"
    attempt=$((attempt + 1))
    ps_check "$label"
  done
  results_move "$label"
  o1="$(objsnap)"
  [ "$o0" = "$o1" ] && log "objcache $label: no data.mdb written" || { log "objcache $label: data.mdb written (path size mtime, after):"; comm -13 <(echo "$o0") <(echo "$o1") | tee -a "$LOG"; }
  own="$(comm -13 <(echo "$s0") <(snap))"
  if [ -n "$own" ]; then
    log "cache check $label: CACHE FILES CREATED OR REPLACED during the group (path size inode):"; echo "$own" | head -40 | tee -a "$LOG"
    [ "$SMOKE" = 1 ] || { log "STOP: cache write during a timed group"; exit 1; }
  else log "cache check $label: no cache file created or replaced"; fi
  [ "$rc" = 0 ] || { log "STOP: group $label ended with status $rc"; exit 1; }
  log "group $label: done"
}

step_env() {   # the environment file: builds, commits, wrappers, CPUs, kernel, load
  local e="$OUT/env.txt" c
  { echo "# #618 session 13, the mixed split: environment ($(date '+%F %T %z'))"
    echo "nitro: $(git -C "$ROOT" rev-parse HEAD) ($(git -C "$ROOT" rev-parse --abbrev-ref HEAD))"
    echo "kernel: $(uname -srvm)"; echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | xargs)"
    echo "cpus used: $CPUS (taskset), --threads=8,1"
    echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo '?')"
    echo "load: $(cat /proc/loadavg)"
    for c in control m50 m50v ws base; do
      echo "column $c (and the others on the same wrapper): ${WR[$c]} -> $(grep -o '/home[^"]*usr/bin/julia' "${WR[$c]}" | head -1); depot $(grep -o 'JULIA_DEPOT_PATH="[^"]*' "${WR[$c]}" | cut -d'"' -f2)"
      echo "  $(timeout 120 "${WR[$c]}" --startup-file=no -e 'print("julia ", VERSION, " ", Base.GIT_VERSION_INFO.commit, " ", Base.GIT_VERSION_INFO.branch, " set_fair_weight!=", isdefined(Base, :Partr) && isdefined(Base.Partr, :set_fair_weight!))' 2>&1)"
    done
    for c in $PLAIN_COLS m60v m75v $ALONE_COLS; do echo "env $c: ACCOUNT=1 ${EV[$c]}"; done
    echo "cell: C=500 H=2 D=8 FIB_FINE=42:12 ALONE_RUNS=5 (mixed_cell.jl defaults); inner: SHAPE=inner"
  } >"$e" 2>&1
  log "env: written to $e"
}

if [ "${1:-}" = --run ]; then shift; "$@"; exit $?; fi

STEPS="${STEPS:-env plain alone inner}"
log "driver start: steps [$STEPS], OUT $OUT, SMOKE=$SMOKE, rounds plain $PLAIN_ROUNDS alone $ALONE_ROUNDS inner $INNER_ROUNDS${DEADLINE:+, deadline $(date -d @"$DEADLINE" '+%F %T')}"
for s in $STEPS; do
  case "$s" in
    env)   step_env ;;
    plain) gated plain plain "$PLAIN_COLS" "$PLAIN_ROUNDS" ;;
    alone) gated alone alone "$ALONE_COLS" "$ALONE_ROUNDS" ;;
    inner) if past_deadline; then log "CUT: inner skipped (past the deadline)"
           else gated inner inner "$INNER_COLS" "$INNER_ROUNDS" SHAPE=inner; fi ;;
    *) log "unknown step $s"; exit 1 ;;
  esac
done
log "driver done"
