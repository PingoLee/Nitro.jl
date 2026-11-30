# #618 session 13, the mixed split: results (2026-11-29)

Block 16:22–16:50 -03, behind `bench/socket/quiet.sh`, three groups (plain, alone, inner). No group
saw a foreign julia, oha or go-server, and no cell failed or was cut. No `compiled/` file was created
or replaced in any group; the JIT object caches (`objcache*/data.mdb`) were written, as on every run
of a Julia ≥ 1.14. Outside processes above 5% of a CPU, sampled every 5 s: node up to 16.7%, `top` and
`firewall` up to 6.5%, and this session's own CLI (`claude`) up to 9.7% in plain and alone and up to
64.5% in inner (45 of 49 inner samples had one of these above 5%). The full tables are in
`report.md` (`mixed_split_report.jl . smoke`); the smoke, never read, is in `smoke/`.

## How good the account is (first, as the prompt asks)

**The PROC account (the whole process's CPU time, the declared primary) does not close within 5% on
`ws` or on `control`. The DFLT account (the 8 `:default` threads) closes on every column.** By the
rule written in the notes after the smoke and before the block, the reading below is given in DFLT,
and PROC is read as ratios only.

| column | total / measured, PROC | total / measured, DFLT |
|---|--:|--:|
| control (r4–r6 only: in r1–r3 no `fib_fine` run ended inside the window, so there is no speed) | 0.947 [0.946–0.947] | 0.999 [0.998–0.999] |
| m50 | 0.977 [0.975–0.980] | 1.019 [1.016–1.022] |
| m60 | 0.974 [0.970–0.977] | 1.019 [1.018–1.023] |
| m75 | 0.965 [0.959–0.968] | 1.016 [1.009–1.018] |
| ws | **0.942** [0.933–0.959] | 0.991 [0.980–1.005] |
| base (r4–r5 only) | 0.950 [0.949–0.951] | 1.003 [1.002–1.003] |
| inner m50 / m60 / ws | 0.966 / 0.967 / 0.955 | 1.003 / 1.001 / 0.985 |

- **Why PROC falls short (inferred).** PROC's measurement counts the `:interactive` thread (the
  clients, 0.31–0.42 CPU) and the request side's GC, and its account counts neither.
- **Why DFLT closes.** It reads the same threads on both sides: the burn runs on `:default` threads,
  and the compute's share is its alone run's `:default` time.
- **Its blind spot.** It does not see the compute's GC threads: 1.78 CPUs of `ws`'s alone run and
  0.55–0.63 on the other builds.
- **The burn by the clock.** DFLT's 1.6–1.9% excess on the marked columns fits a burn the OS
  descheduled for part of its 2 ms. 8 `:default` threads, the `:interactive` one and the GC threads
  share 8 CPUs.
- **The compute alone** is the same measurement as its own definition. Its threads agree across the
  6 rounds within 0.7% (PROC) on every build.

## The table (plain, 6 rounds, medians [range])

| column | p99 ms | least-served | rps | compute speed | request threads | compute threads (DFLT) | total (DFLT) | requests' part (DFLT) | requests' part (PROC) |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| control | 7530 [6077–8108] | 1 | 3416 | 0.095 (3 rounds) | 6.83 | 0.68 | 7.48 | 91% | 90% |
| m50 | 327.1 [323.4–332.0] | 28 | 1749 | 0.544 | 3.50 | 3.87 | 7.36 | 47.5% | 45.4% |
| m60 | 274.5 [272.0–278.0] | 34 | 2109 | 0.445 | 4.22 | 3.16 | 7.40 | 57.0% | 55.2% |
| m75 | 214.1 [211.9–216.4] | 43 | 2715 | 0.286 | 5.43 | 2.04 | 7.46 | 72.8% | 71.1% |
| ws | 888.0 [867.0–933.1] | 27 [25–29] | 2412 [2338–2479] | 0.349 | 4.82 | 1.80 | 6.61 | 73.0% | 66.8% |
| base | 5782 [3905–6823] | 1 | 3472 | 0.089 (2 rounds) | 6.95 | 0.63 | 7.53 | 92% | 91% |
| m50v (share only) | 327.0 | 28 | 1763 | – | – | – | – | – | – |

- **The compute's speed** is against the compute alone on the column's own build:
  - the median run walls alone are 0.810 s (pin-control), 0.835 (v5), 1.266 (ws) and 0.770 (base);
  - during the cell, a `fib_fine` run takes 1.53 s on m50, 1.87 s on m60, 2.92 s on m75 and 3.63 s
    on ws;
  - m75 and ws each have 2 runs inside the window a round, m60 4 and m50 5.
- **Measured** `:default` threads over the window: m50 7.22, m60 7.24, m75 7.35, ws **6.65**, control
  7.49, base 7.51. The whole process: 7.87, 7.88, 7.92, **7.65**, 7.96, 7.97.

**The mark against ws, as speeds** (rounds paired; a p99 ratio is ws's p99 over the mark's):

| weight | plain: rps (mark/ws) | plain: p99 (ws/mark) | inner: rps (mark/ws) | inner: p99 (ws/mark) |
|---|--:|--:|--:|--:|
| 0.5 | 0.726 [0.703–0.744] | 2.73 [2.63–2.86] | 0.937 [0.924–0.961] | 3.34 [3.21–3.41] |
| 0.6 | 0.872 [0.854–0.901] | 3.22 [3.16–3.38] | 1.152 [1.136–1.176] | 4.11 [3.95–4.15] |
| 0.75 | 1.127 [1.098–1.161] | 4.13 [4.07–4.36] | – | – |

ws's total thread time over the mark's, accounted in DFLT: 0.898 against m50, 0.893 against m60 and
0.888 against m75. The measured ratio is 0.918, 0.921 and 0.904. PROC, ratios only: 0.937, 0.940,
0.947 accounted and 0.972, 0.973, 0.967 measured. Inner, against m50: DFLT 0.867, PROC 0.946.

## The credited share (validation build)

| | weight | credited request share | run share | run share, two-sided pops |
|---|--:|--:|--:|--:|
| m50v, 6 rounds of the block | 0.5 | 50.0% in every round | 49.7–50.5% | 49.6–50.0% |
| m60v, smoke, 1 round | 0.6 | 59.9% | 54.6% | 59.6% |
| m75v, smoke, 1 round | 0.75 | 74.8% | 71.8% | 74.5% |

## The reading

**NEITHER, by the rule fixed before the run.** ws's total thread time is 0.898 of m50's (DFLT; PROC
0.937, ratios only). That is below the 5% band in both accountings, so not the same. It is also not
above it, so not more work. A weight among 0.6 and 0.75 does serve ws's requests a second: m75, at
1.127×.

What the numbers show instead:
- **ws's extra requests are a different split, not more work done by its tree.** ws gives requests
  73.0% of its `:default` time. The mark at 0.75 gives 72.8%, at 0.6 57.0% and at 0.5 47.5%.
- **ws's split is of less time.** Its `:default` threads run 6.65 CPUs over the window against the
  mark's 7.22–7.35. The whole process runs 7.65 CPUs against 7.87–7.92.
- **The mark matches ws's requests a second between 0.6 and 0.75** (0.872× and 1.127×). A straight
  line through the two points puts it near 0.68; that is interpolated, not measured.
- **At 0.75 the mark serves 1.13× ws's requests at a quarter of its p99** (214 ms against 888 ms).
  Its compute runs at 0.286× of its alone speed against ws's 0.349×. In run walls, a `fib_fine` run
  takes 2.92 s during the cell on m75 against 3.63 s on ws, since ws's compute alone is 1.52× slower
  than v5's. These are two trees; see below.
- **What the weight costs the compute**: 0.544× of its alone speed at 0.5, 0.445× at 0.6 and 0.286×
  at 0.75.
- **What stays unknown:**
  - the two trees: ws is July's `84961e79ff` and the mark is November's master, so the throughput gap
    is not separated by tree;
  - #62284 alone under saturation, which was not measured here;
  - where ws's missing 0.6 `:default` thread goes, idle or in the scheduler, which this account
    cannot see.

## The seven predictions

1. m50 and ws use the same total thread time within 5%: ws/m50 0.898 (DFLT), 0.937 (PROC, ratios
   only). **Missed.** ws uses less.
2. ws's requests take 56–64% of its thread time: 73.0% (DFLT), 66.8% (PROC). **Missed.**
3. m60 serves ws's rps within 8%, with a p99 under half of ws's: rps 0.872×, p99 0.311 of ws's.
   **Held in part**: the p99 holds, the rps misses by 12.8%.
4. m75 ≥ 1.10× ws's rps, p99 ≤ 260 ms, compute 0.20–0.35×: 1.127×, 214.1 ms, 0.286. **Held.**
5. The credited share within 1.5 points of the weight at 0.6 and 0.75: 59.9% and 74.8% (smoke, one
   round each). **Held.**
6. ws's p99 ≥ 2.5× m50's in every round: 2.63–2.86. **Held.**
7. base (#62285's tree under partr, nothing marked) p99 over 1 s in every round: 3,905–6,823 ms.
   **Held.**
