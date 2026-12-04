## PormG worker store — a Ctrl-C during a claim, a transition or a lease query is bare too

- **Version**: Unreleased
- **Nitro ref**: #917 (follow-up to #904); `ext/NitroPormGExt.jl` (every method that runs a PormG
  statement); `test/extensions/pormg_catch_policy_tests.jl`
- **Recorded**: 2026-12-04
- **Severity**: **behavior change**. No API changes. It matters only when a Ctrl-C (or another
  `InterruptException`) lands while `PormGWorkerStore` or `PormGSessionStore` runs one of the
  queries below.

### What changed

#904 made every **catch** in the PormG extension rethrow a Ctrl-C bare, rather than inside PormG's
`DatabaseError` wrapper. The methods with no catch of their own still handed the wrapper up as it
came. They now open the same catch:

- the task store's `try_transition!`, `try_delete_task!` and `add_watcher!`;
- the claim operations `claim_next!`, `renew_leases!`, `release_claim!`, `count_external_runs` and
  `requeue_expired!`;
- the session store's row count at construction (`PormGSessionStore(…; max_sessions)`; the prune's
  count was already inside its catch);
- the table bootstrap of `pormg_nitro_session` and `pormg_nitro_worker`.

So, for a Ctrl-C during one of those queries:

| where | before | now |
|---|---|---|
| a run's completing write, in-process | recorded `FAILED`, naming `StatementError` | recorded `FAILED`, naming `InterruptException` |
| a run's completing write, in a consumer process | the row left `RUNNING` to its lease, then decided by the queue's policy (`:requeue` ran it again) | recorded `FAILED`, naming `InterruptException`, as a bare interrupt already was (#367) |
| a queued run's start | logged "aborted outside task execution" with PormG's error | the same log, with `InterruptException` |
| the periodic zombie sweep and the lease requeue | logged as a failed sweep or tick; the scheduler kept ticking | the scheduler's Ctrl-C handling: it warns and stops |
| the stranded-run count at `start!` | logged as a failed count; the start went on | raises `InterruptException` |
| the boot zombie sweep (`start!`) | logged "failed mid-sweep", then raised the `PormG.DatabaseError` | raises a bare `InterruptException`, with no log |
| the request path: `cancel_task`, deleting a task, a submit's watcher join, a submit to an external queue with a cap or a quota | a `500` at the error boundary | the interrupt propagates |
| a direct call to any method above | raised the `PormG.DatabaseError` | raises a bare `InterruptException` |

Every other database failure is handled exactly as before.

### How to find the calls to migrate

You are affected only if your code catches PormG's error type around one of those calls and relied
on it to catch an interrupt too:

```bash
grep -rnE -A4 "catch" src/ bin/ *.jl | grep -nE "DatabaseError|StatementError|\.cause isa InterruptException"
```

Nothing to migrate otherwise.

### Migrate your app

```julia
# ✗ before: a Ctrl-C during the claim arrived as PormG's wrapper
try
    claim_next!(store, "heavy", consumer; lease_seconds = 60)
catch e
    e isa PormG.DatabaseError && e.cause isa InterruptException && rethrow()
    handle_store_failure(e)
end

# ✓ after: it arrives bare, as from any other Julia call
try
    claim_next!(store, "heavy", consumer; lease_seconds = 60)
catch e
    e isa InterruptException && rethrow()
    handle_store_failure(e)
end
```
