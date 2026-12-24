## `Header{T}` binds every line of a repeated header, and refuses invalid UTF-8 (#1144, #1145)

- **Version**: Unreleased
- **Nitro ref**: [#1144](https://github.com/PingoLee/Nitro.jl/issues/1144), [#1145](https://github.com/PingoLee/Nitro.jl/issues/1145) ; `src/types.jl`, `src/extractors.jl`
- **Recorded**: 2026-12-24
- **Severity**: behavior change

### What changed

| A request carries | Before | After |
|---|---|---|
| `Tenant: a`, another header, `Tenant: b` | `Header{T}` bound `b`, `Nitro.header(req, "Tenant")` read `a` | `Header{T}` binds `a,b`, as it already did for two adjacent lines |
| a value with bytes that are not valid UTF-8, in a header `T` binds | bound as it came | `400` |

A client that sends each header once, in ASCII or UTF-8, sees no change. A header `T` does not bind is
not checked. Two `Cookie` lines join with `; `.

### How to find the calls to migrate

```bash
grep -rnE 'Header\{' --include=*.jl .
```

Look for a field whose client may send the header on several lines, or in Latin-1 (`X-Name: José` from an
old client).

### Migrate your app

```julia
# ✗ before: the last line won
(req, h::Header{Tenant}) -> show(h.payload.tenant)

# ✓ after: read the lines apart when more than one is expected
req -> show(last(Nitro.headers(req, "Tenant")))

# ✓ after: decode the bytes yourself when a client sends Latin-1 (each byte is one character)
req -> Res.json((; name = join(Char.(codeunits(Nitro.header(req, "X-Name"))))))
```
