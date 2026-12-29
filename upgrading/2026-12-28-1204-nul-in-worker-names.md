## A NUL in an owner, a task key or a queue name is an `ArgumentError` (#1204)

- **Version**: Unreleased
- **Nitro ref**: [#1204](https://github.com/PingoLee/Nitro.jl/issues/1204) ; `src/Workers/types.jl`, `src/Workers/api.jl`
- **Recorded**: 2026-12-28
- **Severity**: behavior change

### What changed

A NUL character (`'\0'`, `%00` in a URL) is refused where a name is made, the same way on every store:
`Owner(id)`, `scoped_task_key`, `submit_task`, `submit_queued_task` and a queue declaration throw an
`ArgumentError`. The in-memory store used to take one, and the PormG store used to fail in the database call.

A lookup with one answers what a missing task answers, instead of a `500` on the PormG store:
`get_task_status`, `cancel_task`, `task_events`, `release_task!`, the admin routes and a session id. An `after`
cursor with one is a `400` from the admin routes and an `ArgumentError` from `get_all_tasks`.

### How to find the calls to migrate

```bash
grep -rnE 'Owner\(|submit_task\(|submit_queued_task\(|scoped_task_key\(' --include=*.jl .
```

Look for a `task_key`, a queue name or an owner that comes from a request.

### Migrate your app

```julia
# ✗ before: `%00` in `name` was a task on the in-memory store, and a 500 on PormG
submit_task(app, "report-$name", () -> build(name), Owner(uid))

# ✓ after: refuse it with your own answer, or let the ArgumentError be a 500
'\0' in name && throw(ValidationError("invalid name"))
submit_task(app, "report-$name", () -> build(name), Owner(uid))
```
