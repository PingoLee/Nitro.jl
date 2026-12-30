## `Workers.admin_routes` has route names, so a second mount in one app needs its own prefix (#1230)

- **Version**: Unreleased
- **Nitro ref**: [#1230](https://github.com/PingoLee/Nitro.jl/issues/1230) ; `src/Workers/admin.jl`, `src/Workers/registry.jl`, `ext/NitroPormGExt.jl`
- **Recorded**: 2026-12-30
- **Severity**: breaking for an app that mounts the routes twice

### What changed

- The five routes are named: `workers-admin-tasks`, `workers-admin-task`, `workers-admin-task-cancel`,
  `workers-admin-queues` and `workers-admin-queue`. They had no name. Names are unique in an app, so mounting the
  routes a second time in one app, for a second runtime, now throws `Duplicate route name` when the routes are
  registered.
- They declare what they answer, so an OpenAPI document of the app has their schemas. A committed document changes.
- With the PormG store, the next boot adds an index on `nitro_task (created_at, id)`, `nitro_task_recent_idx`. Creating it
  blocks writes to the table while it is built, a moment on most tables. On a very large one, create it first with
  `CREATE INDEX CONCURRENTLY`, under that name: the boot then finds it.

### How to find the calls to migrate

```bash
grep -rnE 'admin_routes\(' --include=*.jl .
```

Look for two calls on the same app, and for a route of your own whose name begins with `workers-admin-`.

### Migrate your app

```julia
# ✗ before: two mounts, no names
urlpatterns(app, "/admin/jobs", Workers.admin_routes(app; middleware = guard))
urlpatterns(app, "/admin/reports", Workers.admin_routes(app; middleware = guard, key = :reports))

# ✓ after: the second has a prefix of its own (`names = nothing` leaves the routes unnamed, as before)
urlpatterns(app, "/admin/jobs", Workers.admin_routes(app; middleware = guard))
urlpatterns(app, "/admin/reports", Workers.admin_routes(app; middleware = guard, key = :reports, names = "reports-admin"))
```
