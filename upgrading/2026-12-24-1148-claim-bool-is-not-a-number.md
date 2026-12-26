## `claim_required` no longer matches `true` with `1` (#1148)

- **Version**: Unreleased
- **Nitro ref**: [#1148](https://github.com/PingoLee/Nitro.jl/issues/1148) ; `src/middleware/guards.jl`
- **Recorded**: 2026-12-24
- **Severity**: behavior change (authorization). Fails closed: a request that passed can now get a `403`.

### What changed

`claim_required` compared with Julia's `==`, for which `true == 1` and `false == 0`. A guard that asked
for `true` admitted a claim of `1`, and the other way round. A `Bool` and a number now never match, in
`kind = :equals` and in `kind = :contains`. Everything else compares as before, `1 == 1.0` included.

### How to find the calls to migrate

```bash
grep -rn -A3 'claim_required(' --include=*.jl .
```

Look at the value each call asks for: it can be on a line of its own, or a constant. Only `true`, `false` and a
number are affected, also with `kind = :contains`. For those, check what the token, or the session, really holds: an
issuer that reads a flag from a database often writes `1`.

### Migrate your app

```julia
# ✗ before: also admitted a claim of 1
claim_required("is_admin", true)

# ✓ after: ask for what the issuer writes
claim_required("is_admin", 1)
```
