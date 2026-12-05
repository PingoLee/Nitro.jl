## A consumer records a run `FAILED` when its completing write throws, instead of leaving it to its lease

- **Version**: Unreleased
- **Nitro ref**: #1007 (follow-up of #918, #917); `src/Workers/consumer.jl` (`_run_claimed!`),
  `src/Workers/queue.jl` (`_record_unstored_outcome!`); `test/workers_tests.jl`
- **Recorded**: 2026-12-05
- **Severity**: behavior change, only for `External(…)` queues run by `consume!`. A job is never
  run more often than before. A job on an `on_lease_expiry = :requeue` queue can now run *less*
  often.

### What changed

Sometimes a job on an external queue returns, but the store throws when the consumer writes the
run's `COMPLETED` record (the completing write).

- **Before:** the consumer logged *"a consumer run ended without a recorded outcome; its lease will
  expire"* and left the row `RUNNING`. When the lease expired, `requeue_expired!` decided by the
  queue's policy. `on_lease_expiry = :requeue` (with attempts left) put the run back to `PENDING`,
  so **the job ran a second time**. `:fail` recorded it `FAILED` with *"Lease expired on queue …"*.
- **Now:** the consumer does what an in-process run has done since #918. It records the run `FAILED`
  once, through the same `run_id`-fenced write, with *"The callback returned, but its outcome could
  not be stored (`<ExceptionType>`)"*, and the job is not run again.

If that `FAILED` write throws too, the row is left to its lease as before, and `:requeue` can still
run the job again. The log line then reads *"a run's outcome could not be stored, nor its failure;
leaving it RUNNING for its lease to expire"*.

### How to find the calls to migrate

```bash
rg -n 'on_lease_expiry\s*=\s*:requeue' <app>/src
```

Then look for code that relied on the old outcome of a lost completing write: a job re-run under
`:requeue`, or a `FAILED` record that says *"Lease expired on queue …"*.

### Migrate your app

Usually nothing. What reads the record may need a change:

```julia
# ✗ before: a lost completing write on a :fail queue read as a lease expiry
rec.error == "Lease expired on queue 'heavy' (on_lease_expiry = :fail)"

# ✓ after: it is recorded as the outcome it is, on :fail and :requeue queues alike
startswith(rec.error, "The callback returned, but its outcome could not be stored")
```

A `:requeue` job must still be idempotent. A store that refuses both writes leaves the run to its
lease, and a consumer that dies mid-run does the same.
