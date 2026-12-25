## The defaults of a `@kwdef` struct apply inside a `Vector`, a `Dict` or a `Union` (#1175)

- **Version**: Unreleased
- **Nitro ref**: [#1175](https://github.com/PingoLee/Nitro.jl/issues/1175) ; `src/extractors.jl`, `src/reflection.jl`
- **Recorded**: 2026-12-24
- **Severity**: behavior change, also for authorization: a token `Claims{T}` refused with a `403` can now be admitted.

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

**One form is now refused.** An element written by position, `{"items": [["a", 2]]}`, was `[Item("a", 2)]` and is now a
`400`, as an array already was for the body's own `@kwdef` struct. Send an object.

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

Start with `Claims{T}`: a default inside a list of permissions is what a token without that field now gets. No search
finds a client that sends a struct by position, so read the code that builds the body of each `Json{T}` route.

### Migrate your app

Nothing on the server, unless a missing field had to be a `400` or a `403`. Then take its default away:

```julia
# ✗ before: refused inside a list, although it has a default
@kwdef struct Item; name::String; count::Int = 1; end

# ✓ after: refused everywhere
@kwdef struct Item; name::String; count::Int; end
```

A client that sends such a struct by position sends an object instead:

```js
// ✗ before
{ items: [["a", 2]] }

// ✓ after
{ items: [{ name: "a", count: 2 }] }
```
