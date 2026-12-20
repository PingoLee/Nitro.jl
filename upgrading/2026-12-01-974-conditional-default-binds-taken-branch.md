## Handler defaults with a conditional bind the branch their condition takes; one whose condition cannot be evaluated at registration is refused

- **Version**: Unreleased
- **Nitro ref**: #974 ; `src/reflection.jl` (`reconstruct`), `src/core/registration.jl`
  (`refuse_unevaluable_extractor_defaults`); `test/reflection_tests.jl`,
  `test/precompiled_defaults_tests.jl`
- **Recorded**: 2026-12-01
- **Severity**: behavior change. A route's default can bind a different value, and a route that
  registered before can now be refused at registration with an `ArgumentError`.

### What changed

**Superseded by #984 in the same train** (the entry *Handler defaults are literals only*). #984
stopped evaluating defaults altogether: every conditional default, one on a `const` included, is
refused at registration with #984's *"is computed"* `ArgumentError`, and so is a default that calls
a function. An app moving from 0.8.0 migrates by that entry; this one records the step between.

Nitro reads a handler's default values when the route is registered, by evaluating the lowered
code of the shorter method Julia generates for them. A conditional default (`?:`, `if`/`else`,
`&&`, `||`) lowers to a branch that assigns one slot on each side. That code used to be walked
statement by statement with the jumps ignored, so:

- **both branches ran at registration**, with their side effects, including the one the condition
  rules out;
- **the default bound the last branch that succeeded**, whatever the condition said:
  `n = DEBUG ? 100 : 20` bound `20` with `DEBUG` true, and `body = STRICT ? Json{T}(check) :
  Json{T}()` bound the extractor **without** its validator.

The walk now follows the control flow: the condition is evaluated, and only the branch it takes
runs and is bound. **No app edit is needed for this half**, but a default that read wrongly before
reads correctly now. A route can bind a different page size or limit than it did, and an
extractor default can gain the validator its taken branch attaches, so requests it used to accept
can now answer `400`.

A default whose control flow cannot be followed when the route is registered is now **refused**,
whether or not it builds an extractor:

- a condition that reads another parameter (`n = a > 0 ? 1 : 2`), or anything else that is not
  evaluated at registration;
- a condition that is not a `Bool` (`n = LIMIT ? 1 : 2` with `LIMIT` an `Int`, which Julia itself
  rejects with a `TypeError`);
- a loop inside a default;
- a `try` inside a default.

Each of these used to register with a wrong default bound, silently: the last branch that
succeeded, the value after one straight pass over a loop's body, or a `try`'s catch value. A
conditional whose value is discarded (`n = (a > 0 && log_it(); 5)`) is refused too, because its
side effects can no longer run at registration. Registration now throws, naming the parameter the
conditional feeds (for a discarded conditional or loop, the first default it may be part of, and the
message says so):

```
ArgumentError: The default of parameter 'n' of route /page could not be evaluated when the route
was registered: its condition could not be evaluated: <the first line of the reason>. A default is
evaluated once, then, following only the branches its conditions take, so its control flow must
be decidable at registration (#974)
```

For the other shapes the reason reads *its condition is a `T`, not a `Bool`*, *it contains a
loop* or *it contains a `try`*.

A default with no control flow that cannot be evaluated is unchanged: an extractor default is
refused as before (#423, #971), and any other binds without a default.

### How to find the calls to migrate

A refused route fails at start-up, or while your package precompiles, with the message above. To
find every conditional default ahead of time, so you can check which value it binds now:

```bash
rg -n '[(,;]\s*[a-z_][A-Za-z0-9_!]*(::([^=,;(){}]|\{[^{}]*\})+)?\s*=\s*([^=,;()\s]|\([^()]*\))(===|!==|[=!<>]=|[^=,;()]|\([^()]*\))*(\?|&&|\|\|)' <app>/src
```

It matches a parameter, typed or not, whose default holds `?`, `&&` or `||` on the same line,
with comparisons (`MODE == "debug" ? …`, `LIMIT >= 10 ? …`, `x === nothing ? …`) and calls (`haskey(ENV, "X") ? …`) in
the condition. On Nitro's own `examples/` and `docs/` it finds nothing, because no handler there
has a conditional default. On a whole codebase it also lists keyword arguments at call sites
(`f(x; k = a && b)`): skip any match that is not a handler's signature. A default written as a
multi-line `if`/`else`, or whose condition nests parentheses two deep, is not matched; the
registration error names it if its condition cannot be evaluated.

### Migrate your app

A default whose condition depends on another parameter cannot be decided when the route is
registered. Decide it in the handler:

```julia
# ✗ before: the condition reads `a`, so the route is refused at registration
page(req, a::Int, n = a > 0 ? 100 : 20) = list_items(n)

# ✓ after: a plain default, and the condition where `a` is known
page(req, a::Int, n::Union{Int, Nothing} = nothing) = list_items(something(n, a > 0 ? 100 : 20))
```

A condition on a global constant (`n = DEBUG ? 100 : 20`) is refused too since #984: decide it
in a `const` and name that (`const PAGE = DEBUG ? 100 : 20`, then `n = PAGE`). A default with a loop
or a `try` goes the same way, into a `const` computed when the module loads; a call as the default
(`n = default_limit()`) is refused since #984.
