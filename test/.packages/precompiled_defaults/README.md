# Precompiled extractor parameters (#971, #984)

Throwaway packages for `test/precompiled_defaults_tests.jl`. Each registers routes whose handler
binds a `Json{ItemIn}` body checked by `Nitro.validate(::ItemIn)`, in its module body, and requests
them from a `PrecompileTools` workload: the shape `docs/src/tutorial/deployment.md` teaches under
*Warming your own server shape* and *Warming your own routes*. A route registered while another
package precompiles must bind and validate exactly as one registered at run time.

The routes used to take an **untyped** parameter that defaulted to an extractor
(`body = Json{ItemIn}(validator)`), which Nitro evaluated at registration, and which broke while
the handlers' module was closed (#971). Since #984 such a default is refused, and the routes declare
the type instead:

- `/items` binds `body::Json{ItemIn}` positionally;
- `/items/named` binds it as a keyword, `create_item_named(req; body::Json{ItemIn})` (#987);
- `/items/strict` binds a wrapper type, `StrictItemIn`, whose own `validate` is stricter.

- `DefaultsApp`: the handlers and the routes in one package.
- `DefaultsHandlers` + `DefaultsHost`: the handlers in one package, the routes in another
  (`examples/reusable_package`'s shape). While `DefaultsHost` precompiles, `DefaultsHandlers` is a
  closed module too.

The test copies this directory to a temporary one, points each `[sources]` Nitro entry at the
checkout, and loads the packages in a child process, so they precompile there.
