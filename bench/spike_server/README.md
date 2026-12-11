# The stage 2 harness: HTTP.jl's server against Nitro's own (#1017, #1021)

This directory held `SpikeServer`, the minimal HTTP/1.1 server on Reseau that #967 asked for
before stage 2 of #964 (#1017). Nitro's own server (src/core/h1*.jl) replaced it at #1021 step 2,
and `serve` has run that server since #1021 step 9, so `SpikeServer` is deleted. What it
measured, and what it ran into, is in #1017 and in the git history of this file.

What stays is the harness, which now compares a checkout's `serve` (Nitro's loop) with a parent
commit's `serve` (HTTP.jl's server, before step 9):

| Script | What it measures | Against a parent commit |
|---|---|---|
| `realapp_tp.sh` | the #744 realapp's nine routes: throughput, p50/p99 (and p99.9 with `KEEP_JSON=1`), one fresh process per side, layout and round, the order rotating | a config written `base:main@8,1` serves `main.jl` from `BASE_ROOT`'s tree and env |
| `stream_bench.sh` | SSE streams (`sse_client.jl`, events/s and produce-to-receive latency) and streamed files through oha, against `stream_server.jl` | `BASE_ROOT=…` makes the sides `base serve` |
| `ws_bench.sh` | WebSocket echo, N clients in a send-and-wait loop (`ws_client.jl`), against `ws_server.jl` | as `stream_bench.sh` |
| `rss_phases.sh` | #1029's memory reading: RSS, peak and live heap at rest, after 20 plain requests and with 100 SSE streams (`rss_phases.jl`) | `BASE_ROOT=…` adds that checkout's rows |
| `gc_probe.jl` | loaded with `julia -L` by `realapp_tp.sh` under `GC_PROBE=1`: the GC counters around every measured run, and each collection's pause, so a tail can be set against the collections in its window | the same probe on both sides |

Run each behind `bench/socket/quiet.sh`, with the server and the clients on disjoint cores (the
scripts pin them as `bench/socket/run.sh` does), for example
`SECRETS=… AUTH_HEADER=… BASE_ROOT=<parent worktree> bench/socket/quiet.sh realapp bench/spike_server/realapp_tp.sh 5`
with `CONFIGS="base:main@8,1 main@8,1 base:main@8,0 main@8,0"`.

The `h1` and `spike` names (`MODE=h1` in the server scripts, `main_spike.jl`, `app_spike.jl`,
`bench/socket/server.jl`'s `spike` modes) are kept so the scripts that name them still run. On a
checkout since #1021 step 9 they are the same server as `serve`; on an older one they still select
the loop (`Nitro._serve_h1`) where it exists.
