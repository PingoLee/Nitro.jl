## The defaults of a `@kwdef` struct apply inside a `Vector`, a `Dict` or a `Union` (#1175)

- **Version**: Unreleased
- **Nitro ref**: [#1175](https://github.com/PingoLee/Nitro.jl/issues/1175) ; `src/extractors.jl`, `src/reflection.jl`
- **Recorded**: 2026-12-24
- **Severity**: behavior

### What changed

A JSON value that leaves out a field with a default is no longer refused when the `@kwdef` struct is inside a
`Vector`, a `Dict` or a `Union` with `Nothing` or `Missing`. The field takes its default, as it already did in the
body's own struct:

```julia
@kwdef struct Item; name::String; count::Int = 1; end
@kwdef struct Order; items::Vector{Item}; end
```

| Where | `{"items": [{"name": "a"}]}` before | After |
|---|---|---|
| `Json{Order}`, `JsonFragment{Order}` | `400` | `[Item("a", 1)]` |
| `Claims{Order}` | `403` | `[Item("a", 1)]` |
| the arguments of a named job | the run is `FAILED` | `[Item("a", 1)]` |

A field with no default is still required, unless its type admits `nothing` or `missing`: then it binds that, as it
does in the body's own struct.

A plain `struct`, a struct that declares StructUtils tags or defaults, and a type with its own `StructUtils.make` or
`lift` bind as before. An OpenAPI document written by NitroOpenAPI changes with this: such a struct loses its
`-nested` schema.

### How to find the calls to migrate

```bash
# A `@kwdef` struct with a default, used as an element type or a nullable field.
grep -rnE '::\s*(Vector|Dict|Union|Nullable)\{' --include=*.jl .
# Code or tests that count on the refusal.
grep -rnE '(Json|JsonFragment|Claims)\{' --include=*.jl .
```

### Migrate your app

Nothing, unless a missing field had to be a `400` or a `403`. Then take its default away:

```julia
# ✗ before: refused inside a list, although it has a default
@kwdef struct Item; name::String; count::Int = 1; end

# ✓ after: refused everywhere
@kwdef struct Item; name::String; count::Int; end
```
