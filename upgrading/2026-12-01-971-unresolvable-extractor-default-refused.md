## Extractor defaults bind during a precompile; a default whose callee cannot be resolved is refused at registration

- **Version**: Unreleased
- **Nitro ref**: #971 ; `src/reflection.jl` (`_interpret`, `builds_extractor`), `src/core/registration.jl`
  (`refuse_unevaluable_extractor_defaults`); `test/reflection_tests.jl`,
  `test/precompiled_defaults_tests.jl`
- **Recorded**: 2026-12-01
- **Severity**: behavior change — a route that registered before can now be refused at
  registration with an `ArgumentError`. Every route refused this way bound the parameter as a
  required query parameter before, so it answered `400` unless the request passed one by that name.

### What changed

A handler's default values are now evaluated by walking the lowered expression, not with `eval`.
Before, every default was evaluated into `Nitro.Core.Reflection`. That module is closed while
another package precompiles, so a route registered in a precompiling package (in its module body,
or from a `PrecompileTools` workload, the shape *Warming your own server shape* and *Warming your
own routes* teach) lost every default. An untyped `body = Json{T}(validator)` then bound as a
**required query parameter named `body`**, silently. That route answered `400` inside the
workload, and `400` from the `App` the package image served. **No app edit is needed for this
half:** such a route now binds its extractor as it does when registered at run time.

The refusal for an extractor default that cannot be evaluated (#423) now also covers three shapes
it missed:

- **a callee that cannot be resolved**, because it might build an extractor: another parameter
  (`q = f(1)`), or a name that is not defined (`q = Query{NoSuchType}()`);
- **an extractor built with keywords** (`X{T}(; k = v)`, which lowers to `Core.kwcall`) whose
  evaluation throws or refers to another parameter: `claims = Claims{T}(; denied = other)`;
- **an extractor assigned to a local first**, whose construction throws:
  `body = (v = Json{NoSuchType}(f); v)`.

Each used to register, with the parameter bound as a required query parameter, so the route
answered `400` to every request that did not pass one by that name. Registration now throws:

```
ArgumentError: The default of parameter 'q' of route /search may build an extractor, but it could
not be evaluated when the route was registered (#423): <the first line of the reason>
```

### How to find the calls to migrate

Registration fails at start-up, or while your package precompiles, with the message above. To find
the candidates ahead of time, list the untyped parameters defaulting to an extractor, then read
each default's callee:

```bash
rg -n '[a-z_]+\s*=\s*(Json|Query|Form|Path|Header|Cookie|Body|Files|MultipartForm)\{' <app>/src
```

A default whose callee is another parameter, or that builds its extractor through a local, is not
caught by that pattern; the registration error names it.

Separately, a default evaluated by walking supports calls, constants, literals, closures and quoted
expressions. A default that is a `ccall`, `@cfunction` or `GC.@preserve` expression is no longer
evaluated, and its parameter binds without a default; one that builds an extractor is refused.

### Migrate your app

```julia
# ✗ before: the default calls another parameter, so it is evaluated against nothing
search(req, make, q = make(SearchParams)) = q

# ✓ after: declare the extractor directly
search(req, q = Query{SearchParams}()) = q
```

A default naming something that is not defined is a typo, or a missing `using`: define or import
the type.
