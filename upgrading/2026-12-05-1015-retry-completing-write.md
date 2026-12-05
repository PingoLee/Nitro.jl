## A run's completing write is retried before the run is recorded `FAILED`

- **Version**: Unreleased
- **Nitro ref**: #1015 (follow-up of #918, #1007); `src/Workers/queue.jl` (`_record_outcome!`);
  `test/workers_tests.jl`, `test/extensions/pormg_worker_tests.jl`
- **Recorded**: 2026-12-05
- **Severity**: behavior change, for every worker queue, in process and `External(…)`. A callback is
  never run more often than before. A run whose store blinked now ends `COMPLETED`, where it ended
  `FAILED`.

### What changed

Sometimes a callback returns, but the store throws when Nitro writes the run's `COMPLETED` record
(the completing write).

- **Before** (#918 in process, #1007 in a consumer): the run was recorded `FAILED` at once, with
  *"The callback returned, but its outcome could not be stored (`<ExceptionType>`)"*. The entries for
  #918 and #1007 describe that as the outcome of any completing write that throws. This entry
  supersedes that part of them.
- **Now:** Nitro tries the completing write again, never the callback, for three attempts in all.
  It waits about 0.1 s before the second attempt and about 1 s before the third. Each retried write
  logs one warning, *"a run's completing write failed; retrying it"*, with the attempt and the
  exception type's name.
  - **The write succeeds on a later attempt:** the run ends `COMPLETED`.
  - **The first write committed and then threw:** the retry loses the run's fenced compare-and-set.
    That counts as done: the `COMPLETED` record stands, and nothing is logged as a failure.
  - **The third attempt fails too:** the run is recorded `FAILED` with the same message as before,
    about 1.1 s later than before. A store that refuses a result every time, such as PormG's
    refusal of a result nested more than 512 levels deep, ends there.
  - **A cancel or a drain during a wait:** it ends the wait, and the run goes straight to the
    `FAILED` write, as before.

A Ctrl-C (an `InterruptException`) from the completing write is not retried. Nothing is retried
once the process is exiting.

### How to find the calls to migrate

```bash
rg -n 'outcome could not be stored' <app>/src
```

Also look for log filters or alerts that match the unstored-outcome `@error` line, and for tests
that make a store's completing write throw once and expect `FAILED`.

### Migrate your app

Usually nothing. Code that treated one failed completing write as `FAILED` sees `COMPLETED` now:

```julia
# ✗ before: a store that threw once on the completing write
@test get_task_status(id, owner)[:status] == "FAILED"

# ✓ after: the write is retried, so a store that throws once records the run COMPLETED;
#   make it throw on all three attempts to reach FAILED
@test get_task_status(id, owner)[:status] == "COMPLETED"
```

The retries are not configurable.
