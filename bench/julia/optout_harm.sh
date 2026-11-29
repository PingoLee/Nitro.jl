#!/usr/bin/env bash
# #618: the block of optout_harm.jl, resumable, every group behind bench/socket/quiet.sh.
#
#   bench/julia/optout_harm.sh run   <outdir> [group...]   every group still missing, in order (default: all)
#   bench/julia/optout_harm.sh smoke <outdir>              the smoke: K = 8, both shapes, one round a cell on
#                                                          julia-v5-validate (v4false on julia-v4-validate)
#   bench/julia/optout_harm.sh group <outdir> <group>      (internal) the rounds of one group, run under quiet.sh
#
# Launch detached, so that it survives the session:
#   setsid nohup bench/julia/optout_harm.sh run <outdir> > <outdir>/driver.log 2>&1 < /dev/null &
#
# A group is one (shape, K) with its four arms, 5 rounds each, a fresh process a round, the arms rotated by round,
# after one throwaway round (the group's first cell, discarded): it follows an idle gate. Groups, in run order
# (the cuttable ones last, in the reverse of the order the prompt cuts them):
#   spawn-K8 yield-K8 spawn-K4 spawn-K6 spawn-K16 yield-K4 k0 spawn-K2 yield-K16 extra
# k0 is the cell alone (arm none) on v5 and on v4; extra is v5 optout spawn K = 16 at weight 0.75.
# A round is resumable: raw/<group>/<cell>-r<n>.out holds its output once it finished; a missing one is run.
# A round killed by its timeout (exit 137) is the "task lost" signal: the driver writes <outdir>/STOP and stops.
# Any other non-zero exit, a failed gate or a foreign process also stops it (STOP says which).
#
# Env: JB (wrappers, default ~/app/julia-618-master/bin), ROUNDS (5), CPUS (0,1,2,3,6,7,8,9), ROUND_TIMEOUT (120).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$HERE/optout_harm.jl"
JB="${JB:-$HOME/app/julia-618-master/bin}"
ROUNDS="${ROUNDS:-5}"
CPUS="${CPUS:-0,1,2,3,6,7,8,9}"
ROUND_TIMEOUT="${ROUND_TIMEOUT:-120}"
ALL_GROUPS="spawn-K8 yield-K8 spawn-K4 spawn-K6 spawn-K16 yield-K4 k0 spawn-K2 yield-K16 extra"
MODE="${1:-}"; OUTDIR="${2:-}"
[ -n "$MODE" ] && [ -n "$OUTDIR" ] || { sed -n '2,9p' "$0"; exit 2; }
mkdir -p "$OUTDIR"; OUTDIR="$(cd "$OUTDIR" && pwd)"
log() { echo "[$(date '+%F %T')] $*" | tee -a "$OUTDIR/driver-events.log"; }
stop() { echo "[$(date '+%F %T')] $*" >> "$OUTDIR/STOP"; log "STOP: $*"; exit 2; }

# A cell is "<build>:<arm>:<shape>:<K>[:<weight>]"; its name is <shape>-K<K>-<arm>[-w<weight>]-<build>.
cell_name() { local IFS=:; set -- $1; echo "$3-K$4-$2${5:+-w$5}-$1"; }
# the cells of a group, in arm order (the rotation is applied by round)
group_cells() {
  case "$1" in
    spawn-K*|yield-K*)
      local shape="${1%%-K*}" k="${1##*-K}"
      echo "v5:optout:$shape:$k v5:omit:$shape:$k v4:v4false:$shape:$k v5:outside:$shape:$k" ;;
    k0) echo "v5:none:spawn:0 v4:none:spawn:0" ;;
    extra) echo "v5:optout:spawn:16:0.75" ;;
    *) echo "" ;;
  esac
}
# one round of one cell into $2 (atomically); returns julia's exit status
run_round() {
  local IFS=:; set -- $1 "$2" "$3"
  local build="$1" arm="$2" shape="$3" k="$4" w="" dest tmp jl
  if [ $# -eq 7 ]; then w="$5"; dest="$6"; jl="$7"; else dest="$5"; jl="$6"; fi
  IFS=' '
  tmp="$dest.tmp"
  timeout -s KILL "$ROUND_TIMEOUT" taskset -c "$CPUS" "$jl" --startup-file=no --threads=8,1 "$SCRIPT" \
    "$arm" "$shape" "$k" $w > "$tmp" 2>&1
  local rc=$?
  if [ "$rc" -eq 0 ] && grep -q '^optout_harm ' "$tmp"; then mv "$tmp" "$dest"; else mv "$tmp" "$dest.failed"; fi
  return "$rc"
}
jl_for() {   # build [validate]
  case "$1:${2:-}" in
    v5:) echo "$JB/julia-v5" ;; v4:) echo "$JB/julia-v4" ;;
    v5:validate) echo "$JB/julia-v5-validate" ;; v4:validate) echo "$JB/julia-v4-validate" ;;
  esac
}
check_rc() {   # rc cellname round
  [ "$1" -eq 0 ] && return 0
  [ "$1" -eq 137 ] && stop "TASK LOST: $2 round $3 was killed by its ${ROUND_TIMEOUT}s timeout"
  stop "julia exit $1 in $2 round $3 (see its .failed file)"
}

group_rounds() {   # the rounds of one group, under quiet.sh
  local g="$1" cells r i n c name dest
  cells=($(group_cells "$g")); n=${#cells[@]}
  [ "$n" -gt 0 ] || { echo "unknown group $g"; exit 2; }
  mkdir -p "$OUTDIR/raw/$g"
  c="${cells[0]}"; name="$(cell_name "$c")"
  run_round "$c" "$OUTDIR/raw/$g/throwaway-$name.out" "$(jl_for "${c%%:*}")"; check_rc $? "throwaway $name" 0
  for r in $(seq 1 "$ROUNDS"); do
    for i in $(seq 0 $((n - 1))); do
      c="${cells[$(( (i + r - 1) % n ))]}"; name="$(cell_name "$c")"
      dest="$OUTDIR/raw/$g/$name-r$r.out"
      [ -s "$dest" ] && continue
      run_round "$c" "$dest" "$(jl_for "${c%%:*}")"; check_rc $? "$name" "$r"
      echo "[$(date +%T)] $g r$r $name: $(grep '^optout_harm ' "$dest" | grep -oE 'tasks_per_s=[^ ]+ p50_ms=[^ ]+ p99_ms=[^ ]+ .* bg_share=[^ ]+' | cut -c1-200)"
    done
  done
}
group_done() {
  local g="$1" c r
  for c in $(group_cells "$g"); do
    for r in $(seq 1 "$ROUNDS"); do [ -s "$OUTDIR/raw/$g/$(cell_name "$c")-r$r.out" ] || return 1; done
  done
  return 0
}
ps_check() {
  local p
  p="$(ps -eo pid=,etime=,comm=,args= | awk '$3 == "julia" || $3 == "oha" || $3 == "go-server"' | cut -c1-200)"
  log "ps before $1: ${p:-no julia, oha or go-server}"
}
gated() {   # label command...
  local label="$1" rc; shift
  ps_check "$label"
  "$ROOT/bench/socket/quiet.sh" "618s11-$label" "$@" 2>&1 | tee -a "$OUTDIR/quiet-$label.log"
  rc=${PIPESTATUS[0]}
  [ "$rc" -eq 3 ] && stop "gate failed for $label (quiet.sh exit 3)"
  [ "$rc" -eq 4 ] && stop "foreign process during $label (quiet.sh exit 4)"
  [ "$rc" -ne 0 ] && stop "$label exited $rc (see quiet-$label.log)"
  return 0
}

case "$MODE" in
  group) group_rounds "$3" ;;
  smoke-inner)
    mkdir -p "$OUTDIR/raw/smoke"
    for c in v5:optout:spawn:8 v5:omit:spawn:8 v4:v4false:spawn:8 v5:outside:spawn:8 \
             v5:optout:yield:8 v5:omit:yield:8 v4:v4false:yield:8 v5:outside:yield:8; do
      name="$(cell_name "$c")"; dest="$OUTDIR/raw/smoke/$name.out"
      [ -s "$dest" ] && continue
      run_round "$c" "$dest" "$(jl_for "${c%%:*}" validate)"; check_rc $? "smoke $name" 1
      echo "[$(date +%T)] smoke $name:"; grep '^optout_harm' "$dest" | cut -c1-330
    done ;;
  smoke) [ -e "$OUTDIR/STOP" ] && { echo "STOP present in $OUTDIR: read it, then remove it to go on"; exit 2; }
         gated smoke "$0" smoke-inner "$OUTDIR"; log "smoke done" ;;
  run)
    [ -e "$OUTDIR/STOP" ] && { echo "STOP present in $OUTDIR: read it, then remove it to go on"; exit 2; }
    shift 2
    groups="${*:-$ALL_GROUPS}"
    log "run start: groups $groups; rounds $ROUNDS; cpus $CPUS; JB $JB"
    for g in $groups; do
      if group_done "$g"; then log "group $g: done before, skipped"; continue; fi
      log "group $g: start"
      gated "$g" "$0" group "$OUTDIR" "$g"
      log "group $g: done"
    done
    log "run done" ;;
  *) sed -n '2,9p' "$0"; exit 2 ;;
esac
