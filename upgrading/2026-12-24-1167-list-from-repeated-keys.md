## A list in the query string or a form is a repeated key, not JSON text (#1167)

- **Version**: Unreleased
- **Nitro ref**: [#1167](https://github.com/PingoLee/Nitro.jl/issues/1167) ; `src/core/parambinding.jl`, `src/reflection.jl`, `src/extractors.jl`
- **Recorded**: 2026-12-24
- **Severity**: breaking

### What changed

A `Vector{T}` parameter read from the query string, and a `Vector{T}` field of `Query{T}` or `Form{T}`,
takes every value of a repeated key, in the order sent. JSON text is no longer read as a list there:

| The client sends | `ids::Vector{Int}` before | After |
|---|---|---|
| `ids=1&ids=20` | `400` | `[1, 20]` |
| `ids=1` | `400` | `[1]` |
| `ids=[1,20]` | `[1, 20]` | `400` |

**A `Vector{String}` does not fail, it changes value**: `tags=["a","b"]` was two tags, and is now one
tag whose text is `["a","b"]`. Change those clients in the same release.

An empty list sends no key. A client that sent `ids=[]` now leaves the key out, and the handler needs a
default if it has none.

Path parameters, `Json{T}`, `MultipartForm{T}`, `Query{Dict{…}}`, `getquery`, `getform` and `payload` do
not change.

### How to find the calls to migrate

```bash
# Handlers with a list parameter. One named in the route's path does not change.
grep -rnE '::\s*(Nullable\{|Union\{(Nothing, *)?)?Vector\{' --include=*.jl .
# The structs bound from a query string or a form: look for a `Vector` field in each.
grep -rnE '(Query|Form)\{' --include=*.jl .
# Clients that write JSON into a query string or a form.
grep -rnE 'JSON\.stringify|URLSearchParams|=\[|%5B' --include=*.js --include=*.ts --include=*.vue --include=*.jl .
```

### Migrate your app

The handler does not change. The client does:

```js
// ✗ before
fetch(`/api/products?ids=${encodeURIComponent(JSON.stringify(ids))}`)

// ✓ after
const query = new URLSearchParams()
for (const id of ids) query.append("ids", id)
fetch(`/api/products?${query}`)
```

`ids=1,20` and `ids[]=1` are not read as lists.
