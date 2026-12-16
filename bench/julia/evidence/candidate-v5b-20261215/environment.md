# Environment

- Date: 2026-12-16T08:42:56-03:00
- CPU: AMD Ryzen 5 5500, 12 logical CPUs (6 cores)
- Kernel: Linux 6.8.0-155-generic #155-Ubuntu SMP PREEMPT_DYNAMIC Wed Dec  2 12:32:28 UTC 2026 x86_64
- Governor: powersave; boost: ?
- Clocksource: tsc
- Uptime: up 5 days, 15 hours, 1 minute (up since 2026-12-10 17:41:26); load before the first block (/proc/loadavg): 0.09 0.06 0.29 1/629 1833420
- Memory: 15858 MiB total, 4584 MiB free, 13961 MiB available; swap used 555 MiB
- Transparent huge pages: enabled always [madvise] never, defrag always defer defer+madvise [madvise] never
- Pinning: the cells and the server on CPUs 0,1,2,3,6,7,8,9 (taskset; 0,1,2 for --threads=2); fairness.sh's load generator on 4,5,10,11. Each column is a fresh process every round.
- Gate: every timed block behind bench/socket/quiet.sh (no other julia, oha or go-server process, load1 < 0.5).

## control: `/home/pingo03/app/julia-618-master/bin/julia-pin1215-control`

```
commit d3955e7bfa0b79be55efc257df153eb425f26723 (d3955e7bfa)
first depot /home/pingo03/app/julia-618-master/depot-pin1215-control
Julia Version 1.15.0-DEV.1301
Build Info:
  Commit d3955e7bfa (2026-12-15 20:36 UTC)
  GC: Built with stock GC
Platform Info:
  OS: Linux (x86_64-unknown-linux-gnu)
  CPU: 12 × AMD Ryzen 5 5500 (znver3)
  WORD_SIZE: 64
  LLVM: libLLVM-23.1.4 (ORCJIT, znver3)
Threads: 1 default, 1 interactive, 1 GC (on 12 virtual cores)
Environment:
  JULIA_DEPOT_PATH = /home/pingo03/app/julia-618-master/depot-pin1215-control:/home/pingo03/.julia:
Make.user:
  override CC := /usr/bin/gcc
  override CXX := /usr/bin/g++
  JULIA_CPU_TARGET := generic;sandybridge,-xsaveopt,clone_all;haswell,-rdrnd,base(1);x86-64-v4,-rdrnd,base(1)
```

## control2: `/home/pingo03/app/julia-618-master/bin/julia-pin1215-control2`

```
commit d3955e7bfa0b79be55efc257df153eb425f26723 (d3955e7bfa*)
first depot /home/pingo03/app/julia-618-master/depot-pin1215-control2
Julia Version 1.15.0-DEV.1301
Build Info:
  Commit d3955e7bfa* (2026-12-15 20:36 UTC)
  GC: Built with stock GC
Platform Info:
  OS: Linux (x86_64-unknown-linux-gnu)
  CPU: 12 × AMD Ryzen 5 5500 (znver3)
  WORD_SIZE: 64
  LLVM: libLLVM-23.1.4 (ORCJIT, znver3)
Threads: 1 default, 1 interactive, 1 GC (on 12 virtual cores)
Environment:
  JULIA_DEPOT_PATH = /home/pingo03/app/julia-618-master/depot-pin1215-control2:/home/pingo03/.julia:
Make.user:
  override CC := /usr/bin/gcc
  override CXX := /usr/bin/g++
  JULIA_CPU_TARGET := generic;sandybridge,-xsaveopt,clone_all;haswell,-rdrnd,base(1);x86-64-v4,-rdrnd,base(1)
```

## candidate: `/home/pingo03/app/julia-618-master/bin/julia-v5b`

```
commit bbcaaf265142fdfc1f4434c4b97370cba2ddad80 (bbcaaf2651)
first depot /home/pingo03/app/julia-618-master/depot-v5b
Julia Version 1.15.0-DEV.1303
Build Info:
  Commit bbcaaf2651 (2026-12-16 02:04 UTC)
  GC: Built with stock GC
Platform Info:
  OS: Linux (x86_64-unknown-linux-gnu)
  CPU: 12 × AMD Ryzen 5 5500 (znver3)
  WORD_SIZE: 64
  LLVM: libLLVM-23.1.4 (ORCJIT, znver3)
Threads: 1 default, 1 interactive, 1 GC (on 12 virtual cores)
Environment:
  JULIA_DEPOT_PATH = /home/pingo03/app/julia-618-master/depot-v5b:/home/pingo03/.julia:
Make.user:
  override CC := /usr/bin/gcc
  override CXX := /usr/bin/g++
  JULIA_CPU_TARGET := generic;sandybridge,-xsaveopt,clone_all;haswell,-rdrnd,base(1);x86-64-v4,-rdrnd,base(1)
```

## Package versions

- micro-master: BenchmarkTools 1.8.0, JSON 1.13.4, PrecompileTools 1.3.4
- server-master: HTTP 2.15.3, JSON 1.13.4, PrecompileTools 1.3.4, Reseau 1.7.1
