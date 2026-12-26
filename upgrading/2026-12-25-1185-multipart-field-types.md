## `MultipartForm{T}` binds the text types `Form{T}` does, and refuses a field it can never fill (#1185)

- **Version**: Unreleased
- **Nitro ref**: [#1185](https://github.com/PingoLee/Nitro.jl/issues/1185) ; `src/extractors.jl`, `src/core/registration.jl`
- **Recorded**: 2026-12-25
- **Severity**: breaking at startup, for a struct with such a field

### What changed

A text field of a multipart form bound only a `String`, a number, a `Bool` or a `Vector{String}`. Any other type was a
`400` on each request that sent the field, and nothing said so when the app started.

| The field's type | Before | After |
|---|---|---|
| an `@enum`, `Date`, `DateTime`, `Time`, `UUID`, `Char`, a type with `Base.parse` | `400` | bound, by the parser `Form{T}` uses |
| a struct, a `Dict`, a `Vector` of anything but `String` and `FormFile`, an abstract type such as `Integer` | `400` | an `ArgumentError` when the route is registered |

**An app with a field of the second row no longer starts**, even when the field has a default or admits `nothing`: the
client could never set it, so the app may have worked without anyone noticing.

A type that bound before binds the same: numbers, `Bool`, `Vector{String}`, files, and a union with `String` in it.

### How to find the calls to migrate

```bash
# The structs bound from a multipart form: look at the type of each field.
grep -rnE 'MultipartForm\{' --include=*.jl .
```

Registering the routes is the complete check: the error names the route, the parameter, the field and its type.

### Migrate your app

```julia
# ✗ before: `rows` was never filled
@kwdef struct Upload; file::FormFile; rows::Vector{Int} = Int[]; end

# ✓ after: take the text and convert it in the handler, or remove the field
@kwdef struct Upload; file::FormFile; rows::Vector{String} = String[]; end
import_rows(req, u::MultipartForm{Upload}) = Res.json(sum(parse.(Int, u.payload.rows)))
```
