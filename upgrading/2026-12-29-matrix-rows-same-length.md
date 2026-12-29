## A `Matrix` binds only rows of the same length

- **Version**: Unreleased
- **Nitro ref**: `src/utilities/bodyparsers.jl`
- **Recorded**: 2026-12-29
- **Severity**: behavior change

### What changed

A `Matrix{T}`, or an array of more dimensions, takes nested JSON arrays whose rows all have the length of the first.
A shorter row used to bind, with cells in the result that the client did not send. It is now refused, wherever Nitro
binds a type from JSON: `Json{T}`, `JsonFragment{T}`, a query parameter, a form field and verified claims, for the
type itself or a field of a struct.

| The body, for a `Json{Matrix{Int}}` | Before | After |
|---|---|---|
| `[[1,2],[3,4]]` | bound | bound |
| `[[1,2],[3]]` | bound | `400` |
| `[[1,2],3]` | bound | `400` |

### How to find the calls to migrate

```bash
grep -rnE 'Matrix\{|Array\{[^{}]*, *[2-9]\}|SMatrix' --include=*.jl .
```

Look for one in the type of a request parameter, or in a field of such a type.

### Migrate your app

```julia
# ✗ before: accepted rows of different lengths
path("/series", (req, rows::Json{Matrix{Float64}}) -> plot(rows.payload); method = "POST")

# ✓ after: a list of lists, if the rows may differ
path("/series", (req, rows::Json{Vector{Vector{Float64}}}) -> plot(rows.payload); method = "POST")
```
