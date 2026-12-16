# Measurements of the fair class: master against this PR

Every ratio is a **speed** against its reference: above 1 is faster. Cells show median [min–max] (rounds).
Each column is a fresh process every round, the columns rotated, after one throwaway slot. "master" is the base commit, "master, second build" the same commit built again (the floor), "this PR" the base with the patch. Machine and builds: `environment.md`; raw data: `raw/`.

## a, b. Closed-loop clients starved by newer work, and the mark

**Claim.** 500 clients on `:interactive` each spawn a 2 ms task on `:default` (8 threads) and wait for it, for 8 s. On master the oldest clients starve (a); with each client's task marked (`fair=true`) every client is served and the tail is gone (b). A fair wait is 500 × 2 ms / 8 = 125 ms.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step starved)

|  | master | this PR, marked |
|---|---|---|
| p99 latency (ms) | 3124 [2889–3514] (5) | 151.0 [150.9–151.0] (5) |
| least-served client (tasks in 8 s) | 1 [1–1] (5) | 60 [60–60] (5) |
| tasks/s | 3773 [3773–3773] (5) | 3772 [3771–3774] (5) |

Criterion a: master's p99 above 1,000 ms in every round: **PASS**.  Criterion b: this PR's p99 at most 200 ms and every client served, in every round: **PASS**.

Standalone reproducer beside the harness (medians; the reproducer's rounds are its own):

|  | harness | reproducer |
|---|---|---|
| master, p99 (ms) | 3124 | 3008 |
| this PR marked, p99 (ms) | 151.0 | 156.0 |
| this PR marked, least-served client | 60 | 60 |

The same cell: the reproducer keeps only the latencies, where the harness also records each request's timings and checks every task; stock's tail varies by hundreds of ms between runs in both.


## c. Beside unmarked compute, both sides advance

**Claim.** The starved cell while an unmarked fork-join (`fib_fine`, pfib(42) cut at 12) runs on `:default`. With the clients' tasks marked, both advance: the clients' p99 stays bounded and the compute keeps a share of the machine. Compute speed = its wall time alone / its wall time during the cell.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step mixed)

Shape **plain**:

|  | master | this PR, marked |
|---|---|---|
| clients' p99 latency (ms) | 7566 [4725–8109] (5) | 325.6 [323.8–331.0] (5) |
| least-served client | 1 [1–1] (5) | 28 [28–28] (5) |
| compute speed (alone = 1) | 0.094 [0.093–0.096] (2); did not finish in 3 of 5 rounds | 0.546 [0.534–0.556] (5) |

Shape **inner**:

|  | master | this PR, marked |
|---|---|---|
| clients' p99 latency (ms) | 4849 [3796–5303] (5) | 324.0 [321.0–325.0] (5) |
| least-served client | 1 [1–1] (5) | 28 [28–29] (5) |
| compute speed (alone = 1) | 0.098 [0.097–0.099] (3); did not finish in 2 of 5 rounds | 0.535 [0.523–0.542] (5) |

Criterion c: this PR's p99 at most 600 ms and the compute at 0.40 or better, in every round of both shapes: **PASS**.

## d. Behind a real HTTP server

**Claim.** An HTTP.jl server whose handler does 2 ms of compute (`/aggregate`), 500 connections from a closed-loop load generator on other CPUs, 8 s a round, a fresh server each round. With the accepted connections' tasks marked, the tail stays bounded at about the same throughput.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step cell81, cell80)

At **8,1**:

|  | master | this PR, marked |
|---|---|---|
| p99 latency (ms) | 2233 [2110–2459] (5) | 114.4 [113.7–114.9] (5) |
| requests/s | 4879 [4871–4891] (5) | 4955 [4927–4960] (5) |
| throughput speed (master = 1) | 1 | 1.014 [1.011–1.016] (5) |

At **8,0**:

|  | master | this PR, marked |
|---|---|---|
| p99 latency (ms) | 2083 [1945–2686] (5) | 110.7 [110.1–111.3] (5) |
| requests/s | 5053 [5041–5060] (5) | 5113 [5096–5125] (5) |
| throughput speed (master = 1) | 1 | 1.013 [1.009–1.014] (5) |

Criterion d: this PR's p99 at most 150 ms in every round, and its median throughput 0.98 of master's or better, at each layout: **PASS**. (8,1: master's requests/s spread 0.4% between its own rounds; 8,0: master's requests/s spread 0.4% between its own rounds.)

## e. Code that marks nothing pays nothing measurable

**Claim.** With nothing marked, this PR's speed against master lies within the distance between two builds of master itself (2.0% at least: what two binaries of identical code read apart on these cells). WITHIN THE FLOOR, or OUTSIDE THE FLOOR with its size, this PR against the bypass (this PR's binary with stock's entry points) and the rounds on each side. One build of each is one layout draw: no verdict about the path is drawn from it.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step floorfib, floorh0)

| cell | master, second build | this PR |
|---|---|---|
| fib_fine, 8,1 | 1.000 [0.987–1.024] (12) | 1.000 [0.984–1.023] (12) |
| spawn path, H = 0, C = 50, 8,0 | 0.994 [0.983–1.005] (12) | 0.993 [0.986–1.020] (12) |
| spawn path, H = 0, C = 500, 8,0 | 0.993 [0.961–1.039] (12) | 0.996 [0.961–1.036] (12) |

- fib_fine, 8,1: WITHIN THE FLOOR: this PR -0.05% against master, the floor ±2.00% (master's second build +0.05%).
- spawn path, H = 0, C = 50, 8,0: WITHIN THE FLOOR: this PR -0.68% against master, the floor ±2.00% (master's second build -0.57%).
- spawn path, H = 0, C = 500, 8,0: WITHIN THE FLOOR: this PR -0.38% against master, the floor ±2.00% (master's second build -0.66%).

Criterion e: every cell WITHIN THE FLOOR: **PASS**.

Standalone reproducer beside the harness (medians; the reproducer's rounds are its own):

|  | harness | reproducer |
|---|---|---|
| fib_fine, this PR against master | 1.000 | 0.985 |

The same pfib(42) cut at 12 in both; the reproducer has 3 rounds and no harness counters, so a difference of a point is within its spread.


## f. The benchmark of JuliaLang/julia#35589

**Claim.** `pfib(25)` as posted in that PR's thread, from one root spawned on `:default`: unmarked, with the root marked, and with every spawn marked. Speed against master's unmarked run.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step pfib2, pfib81)

| speed against master, unmarked | --threads=2 | 8,1 |
|---|---|---|
| this PR, unmarked | 0.999 [0.997–1.008] (6) | 1.005 [0.996–1.007] (6) |
| master, second build | 1.000 [0.985–1.010] (6) | 1.003 [0.973–1.008] (6) |
| this PR, root marked | 0.931 [0.896–0.938] (6) | 0.899 [0.878–0.916] (6) |
| this PR, every spawn marked | 0.422 [0.418–0.430] (6) | 0.397 [0.386–0.406] (6) |

Criterion f: unmarked WITHIN THE FLOOR (one rule, as row e: |this PR − master| ≤ max(|second build − 1|, 2.0%)). The root-marked and every-spawn-marked lines are STATED COSTS, with no bar. --threads=2: unmarked WITHIN THE FLOOR (-0.08% against master, floor ±2.00%); root marked 0.931, every spawn marked 0.422 (stated costs); 8,1: unmarked WITHIN THE FLOOR (+0.48% against master, floor ±2.00%); root marked 0.899, every spawn marked 0.397 (stated costs). Overall: **PASS**.

Standalone reproducer beside the harness (medians; the reproducer's rounds are its own):

|  | harness | reproducer |
|---|---|---|
| unmarked, --threads=2 | 0.999 | 0.983 |
| root marked | 0.931 | 0.930 |
| every spawn marked | 0.422 | 0.426 |

The same program; the harness times it with BenchmarkTools for 4 s, the reproducer with its own loop for 4 s.


## g. The cost with everything marked

**Claim.** The spawn path itself (closed-loop clients on `:default` spawning tasks, 8,0), with the clients and every task they spawn marked. Speed against master.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step spawnpath)

| cell | master, requests/s | this PR marked, speed |
|---|---|---|
| C = 50 | 3205064 [3189458–3229856] (6) | 0.838 [0.828–0.845] (6) |
| C = 500 | 3169957 [3157389–3290670] (6) | 0.848 [0.812–0.860] (6) |

Criterion g: speed 0.80 or better in every round: **PASS**.

Standalone reproducer beside the harness (medians; the reproducer's rounds are its own):

|  | harness | reproducer |
|---|---|---|
| C = 50, this PR marked against master | 0.838 | 0.796 |
| C = 500, this PR marked against master | 0.848 | 0.805 |

The harness's handler also stamps and records each request, so the scheduler's share of a request is smaller there; the reproducer's tasks do nothing but notify, so the mark's fixed cost weighs more.


## h. What unmarked code pays once a program has marked something

**Claim.** `fib_fine` at 8,1 with nothing marked, in a process that first ran one task with `fair=true` (the scheduler's pool flag is then set for good), against the same build with nothing ever marked, and against master.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step arm)

|  | against this PR, never marked | against master |
|---|---|---|
| this PR, never marked | 1 | 0.992 [0.976–1.014] (6) |
| this PR, after one marked task | 0.969 [0.953–0.978] (6) | 0.958 [0.948–0.982] (6) |

Row h is a stated cost, with no bar, given three ways (a cost is 1 − speed; a negative cost is faster):

- this PR never marked, against master: 0.8% (rounds -1.4% to 2.4%);
- this PR after one marked task, against master: 4.2% (rounds 1.8% to 5.2%);
- the second against the first (after one marked task, against the same build never marked): 3.1% (rounds 2.2% to 4.7%).

Earlier readings of the second against the first: 2.6% (2026-11-22/23, on master's port), 3.1% (the candidate, 2026-11-24), 4.0% (v2, 2026-11-25), 6.1% (v3, 2026-11-25); session 7's comparison block (2026-11-26) read v4 at 3.2% against its own build never marked and 3.8% against master; v4's evidence (2026-11-26) read 3.4%, and 5.5% after one marked task against master.

Standalone reproducer beside the harness (medians; the reproducer's rounds are its own):

|  | harness | reproducer |
|---|---|---|
| after one marked task, against never marked | 0.969 | 0.957 |

The same work; the reproducer arms the flag by one `fair=true` spawn in the measured process, the harness by one marked task at load, and its 3 rounds spread wider.


## i. Julia's tests

**Claim.** The test sets the change touches, on master and on this PR, nothing marked: the same counts. The new tests run inside `threads_exec.jl`, which `threads` runs in a subprocess at five thread layouts; their own assertions are not in these totals.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step tests)

| build | core, threads, channels, channel_threadpool, threadpool_use, threadpool_latency, cancellation | result |
|---|---|---|
| master | 7357283 passed, 12 broken, 0 failed, 0 errors | SUCCESS |
| this PR | 7357283 passed, 12 broken, 0 failed, 0 errors | SUCCESS |


## v5 against v5b, row by row

Medians of each run (`candidate-v5-20261127` and this one). **They are different runs**, on different days, each against its own rounds of master: a difference here is between runs, not a measurement of one build against another.

| row | measure | v5 | v5b |
|---|---|---|---|
| a | master p99 (ms) | 3086 | 3124 |
| b | marked p99 (ms) | 151.0 | 151.0 |
| b | least-served client | 60 | 60 |
| c | plain p99 (ms) | 329.0 | 325.6 |
| c | plain compute speed | 0.545 | 0.546 |
| c | inner p99 (ms) | 325.4 | 324.0 |
| c | inner compute speed | 0.541 | 0.535 |
| d | 8,1 p99 (ms) | 114.1 | 114.4 |
| d | 8,1 throughput speed | 1.021 | 1.014 |
| d | 8,0 p99 (ms) | 110.9 | 110.7 |
| d | 8,0 throughput speed | 0.994 | 1.013 |
| e | fib_fine, 8,1: unmarked against master | 0.994 | 1.000 |
| e | fib_fine, 8,1: master's second build | 0.999 | 1.000 |
| e | H = 0, C = 50, 8,0: unmarked against master | 1.004 | 0.993 |
| e | H = 0, C = 50, 8,0: master's second build | 1.002 | 0.994 |
| e | H = 0, C = 500, 8,0: unmarked against master | 1.001 | 0.996 |
| e | H = 0, C = 500, 8,0: master's second build | 1.001 | 0.993 |
| f | --threads=2 unmarked | 1.000 | 0.999 |
| f | --threads=2 root marked | 0.942 | 0.931 |
| f | --threads=2 every spawn marked | 0.428 | 0.422 |
| f | 8,1 unmarked | 1.004 | 1.005 |
| f | 8,1 root marked | 0.911 | 0.899 |
| f | 8,1 every spawn marked | 0.396 | 0.397 |
| g | C = 50 marked | 0.844 | 0.838 |
| g | C = 500 marked | 0.839 | 0.848 |
| h | never marked, against master | 0.996 | 0.992 |
| h | after one marked task, against never marked | 0.966 | 0.969 |
| h | after one marked task, against master | 0.960 | 0.958 |


## Standalone reproducers

Single files in `bench/julia/candidate/`, standard library only, each run as `julia --threads=<layout> <file>.jl [args]` on both builds, a fresh process a round, pinned as the cells. A marked mode on master prints that the keyword is not there.

Reproduce: `bench/julia/candidate_evidence.sh <master> <master, second build> <this PR> [<bypass>]` (step repro, repro_gh)

| reproducer (row) | master | this PR |
|---|---|---|
| `starved.jl` p99 (ms), stock order (a) | 3008 [2816–3281] (3) | 2783 [2760–3376] (3) |
| `starved.jl fair` p99 (ms), marked (b) | not supported | 156.0 [155.0–157.0] (3) |
| `starved.jl fair` least-served client (b) | not supported | 60 [59–60] (3) |
| `fib_fine.jl` median wall (s) (e) | 0.8017 [0.7932–0.8097] (3) | 0.8138 [0.8128–0.8288] (3) |
| `pfib.jl none` at --threads=2, median (s) (f) | 0.0574 [0.0566–0.0576] (3) | 0.0583 [0.0579–0.0586] (3) |
| `pfib.jl root`, median (s) (f) | not supported | 0.0617 [0.0616–0.0619] (3) |
| `pfib.jl all`, median (s) (f) | not supported | 0.1346 [0.1299–0.1353] (3) |
| `spawn_path.jl plain 50` requests/s (g) | 3868465 [3864741–3869902] (3) | 3866574 [3844285–3876190] (3) |
| `spawn_path.jl fair 50` requests/s (g) | not supported | 3078420 [3066295–3106703] (3) |
| `spawn_path.jl plain 500` requests/s (g) | 3848165 [3845451–3859095] (3) | 3899461 [3855561–3903999] (3) |
| `spawn_path.jl fair 500` requests/s (g) | not supported | 3098114 [3078694–3109465] (3) |
| `armed.jl` median wall (s), never marked (h) | 0.8156 [0.8130–0.8184] (3) | 0.7954 [0.7939–0.7961] (3) |
| `armed.jl armed` median wall (s), one task marked first (h) | not supported | 0.8311 [0.8208–0.8339] (3) |


## The description's reproducer

`bench/julia/candidate/mwe.jl` at `--threads=8,1`: once on master as it is, once on this PR with the client's spawn marked (`fair=true`).

master:

```
1.15.0-DEV.1301  threads 8,1  tasks/s 3807  fair wait ≈ 125.0 ms
latency ms: p50 15.0  p99 3156.0  max 8030.6
tasks per client: min 1  median 56  max 184
```

this PR, `fair=true`:

```
1.15.0-DEV.1303  threads 8,1  tasks/s 3803  fair wait ≈ 125.0 ms
latency ms: p50 131.2  p99 162.1  max 221.0
tasks per client: min 59  median 61  max 62
```

