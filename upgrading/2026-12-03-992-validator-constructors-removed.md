## Extractor constructors no longer take a validator, and extractors have no `validate` field

- **Version**: Unreleased
- **Nitro ref**: #992 (follows #984) ; `src/extractors.jl` (the `@extractor` types, `Claims`,
  `try_validate`), `src/types.jl` (`Cookie`, `Session`), `src/core/registration.jl`
  (`_const_extractor_default`); `test/extractor_tests.jl`, `test/reflection_tests.jl`
- **Recorded**: 2026-12-03
- **Severity**: breaking — code that builds an extractor with a validator, or reads its `validate`
  field, gets a `MethodError` or a `FieldError`.

### What changed

Since #984 a validator attached to an extractor through a handler default is refused at
registration, so the constructors that attached one could no longer be reached from a route. They
are removed, with the `validate` field they filled, so the API offers one validator: the
type-level `Nitro.validate(x::T)`, or a wrapper type with a `validate` of its own.

- **Removed:** `X(T, f)`, `X{T}(f)` and `X(value, f)` for `Path`, `Query`, `Header`, `Json`,
  `JsonFragment`, `Form`, `Body`, `Files` and `MultipartForm`; `Claims(T, f)` and `Claims{T}(f)`;
  the trailing validator argument of `Cookie(name, T, f)`, `Cookie{T}(name, value, f)` and
  `Session{T}(name, value, f)`.
- **Kept:** `X{T}()`, `X(T)` and `X(value)`; `Claims{T}()` and `Claims(T)`; `Cookie(name, T)`,
  `Cookie{T}(name, value)`, `Session(name, T)` and `Session{T}(name, value)`. A typed default
  that only names its extractor, `body::Json{T} = Json{T}()`, still registers.
- **Only code that built an extractor by hand, outside a handler default, notices.** A handler
  default that calls a removed constructor was already refused at registration by #984, and it
  still is, with the same message.

### How to find the calls to migrate

```bash
rg -n '(Json|Query|Form|Header|Path|Body|Cookie|Session|Claims|JsonFragment|Files|MultipartForm)(\{[^}]*\})?\([^)]*,[^)]*->' <app>/src <app>/test
# A validator passed by name, and reads of the field, which the line above misses:
rg -n '\.validate\b' <app>/src <app>/test
```

### Migrate your app

```julia
# ✗ before: a validator attached to one extractor
const STRICT = Json(Person, p -> p.age >= 18)

# ✓ after: the check on the type, run by every extractor that binds a Person
Nitro.validate(p::Person) = p.age >= 18

# ✓ after, for a stricter check on one route only: a wrapper type with its own `validate`
struct Adult
    name::String
    age::Int
end
Nitro.validate(a::Adult) = a.age >= 18
handler(req, body::Json{Adult}) = Res.json(Dict("name" => body.payload.name))
```
