# Precompiled routes (#972)

A throwaway package for `test/precompiled_routes_tests.jl`. `RoutesApp` registers routes in its
module body, and its `PrecompileTools` workload calls `Nitro.precompile_routes(app)` without
requesting any of them: the shape `docs/src/tutorial/deployment.md` teaches for a route the
workload cannot request. A second app, `cold_app`, is registered the same way and never warmed:
the control.

The test loads the package in a child and serves each route once in a grandchild started with
`--trace-compile`, which records only what was not already compiled: the warmed routes' leaves
must not appear there, and the control's must.
