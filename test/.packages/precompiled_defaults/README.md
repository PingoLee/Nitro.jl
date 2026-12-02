# Precompiled extractor defaults (#971)

Throwaway packages for `test/precompiled_defaults_tests.jl`. Each registers routes whose handler
takes an **untyped** parameter that defaults to an extractor (`body = Json{ItemIn}(validator)`),
in its module body, and requests them from a `PrecompileTools` workload: the shape
`docs/src/tutorial/deployment.md` teaches under *Warming your own server shape* and *Warming your
own routes*.

`/items/strict` defaults through a conditional, `STRICT ? Json{ItemIn}(valid_item) : Json{ItemIn}()`
(#974): only the branch the condition takes may be bound, here the validating one.

- `DefaultsApp`: the handlers and the routes in one package.
- `DefaultsHandlers` + `DefaultsHost`: the handlers in one package, the routes in another
  (`examples/reusable_package`'s shape). While `DefaultsHost` precompiles, `DefaultsHandlers` is a
  closed module too.

The test copies this directory to a temporary one, points each `[sources]` Nitro entry at the
checkout, and loads the packages in a child process, so they precompile there.
