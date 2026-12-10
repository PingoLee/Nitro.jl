#!/usr/bin/env bash
# Autobahn|Testsuite's server cases (`wstest -m fuzzingclient`) against Nitro.WebSocket, on `serve`
# and on Nitro's own loop (#1021 step 5). Needs Docker (crossbario/autobahn-testsuite) and runs
# locally: it is a gate for the WebSocket port, not a suite item. Compression cases (12.*, 13.*)
# are excluded: Nitro does not negotiate permessage-deflate.
#
#   bench/autobahn/run.sh [serve h1]       # results under bench/results/autobahn-<stamp>/
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="$ROOT/bench/results/autobahn-$STAMP"
JULIA="${JULIA:-julia +1.13}"
MODES="${*:-serve h1}"
mkdir -p "$OUT"
PORT=9001
cleanup() {
  [ -n "${SPID:-}" ] && kill "$SPID" 2>/dev/null || true
  docker rm -f "autobahn-$STAMP" >/dev/null 2>&1 || true
}
trap cleanup EXIT
for mode in $MODES; do
  mkfifo "$OUT/stdin-$mode"
  MODE="$mode" PORT="$PORT" $JULIA --project="$ROOT/bench" --threads=4 "$HERE/server.jl" \
    < "$OUT/stdin-$mode" > "$OUT/server-$mode.log" 2>&1 &
  SPID=$!
  exec 3> "$OUT/stdin-$mode"
  for _ in $(seq 1 600); do grep -q "^ready" "$OUT/server-$mode.log" 2>/dev/null && break; sleep 0.5; done
  grep -q "^ready" "$OUT/server-$mode.log" || { echo "server $mode did not start"; cat "$OUT/server-$mode.log"; exit 1; }
  mkdir -p "$OUT/$mode"
  cat > "$OUT/$mode/fuzzingclient.json" <<JSON
{
  "outdir": "/out/reports",
  "servers": [{"agent": "nitro-$mode", "url": "ws://127.0.0.1:$PORT"}],
  "cases": ["*"],
  "exclude-cases": ["12.*", "13.*"],
  "exclude-agent-cases": {}
}
JSON
  docker run --rm --name "autobahn-$STAMP" --network host -v "$OUT/$mode:/out" \
    crossbario/autobahn-testsuite wstest -m fuzzingclient -s /out/fuzzingclient.json \
    > "$OUT/$mode/wstest.log" 2>&1 || true
  exec 3>&-
  wait "$SPID" 2>/dev/null || true
  SPID=""
  echo "== $mode: $OUT/$mode/reports/index.json"
done
