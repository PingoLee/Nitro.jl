## Refresh tokens — stores owe `revoke_refresh_subject!`, and families end 30 days after sign-in

- **Version**: Unreleased
- **Nitro ref**: #902 (follow-up to #231); `src/types.jl` (`AbstractRefreshTokenStore`,
  `revoke_refresh_subject!`), `src/Auth/refresh.jl` (`issue_refresh_token(…; max_age)`,
  `rotate_refresh_token`, `revoke_refresh_subject`)
- **Recorded**: 2026-11-10
- **Severity**: **breaking** for a custom `AbstractRefreshTokenStore`; **behavior change** for every
  app that issues refresh tokens

### What changed

**1. A fifth required store method.** `AbstractRefreshTokenStore` gains
`revoke_refresh_subject!(store, subject::String) -> Int`: remove every family whose subject is
`subject`, idempotently, and return how many were removed. It is **required**, with no no-op
default, because a default that did nothing would make "sign out everywhere" return normally and
sign out nobody. It backs the new public `revoke_refresh_subject(store, subject)`, the call to make
after a password reset, an account disable or a demotion. `MemoryRefreshTokenStore` implements it.
A custom store that does not:

- is listed by `missing_refresh_store_methods(MyStore)`, so a conformance test written as
  `@test isempty(missing_refresh_store_methods(MyStore))` goes red;
- throws `StoreInterfaceError` from `revoke_refresh_subject`.

Rotation itself does not call the new method, so a custom store keeps rotating until something
calls `revoke_refresh_subject`.

**2. An absolute family lifetime, on by default.** `issue_refresh_token` takes
`max_age = 30 days` (seconds, like `ttl`). It signs the family's deadline into the token as the
reserved claim `fam_exp = iat + max_age`, and every rotated token carries it and expires by it:
`exp = min(now + ttl, fam_exp)`. A token presented after the deadline is refused with
`RefreshTokenError(:expired)`.

| | before | now |
|---|---|---|
| a client that refreshes at least every `ttl` (14 days by default) | stayed signed in **forever** | signed out **30 days after sign-in**, and signs in again |
| `claims = Dict("fam_exp" => …)` | signed into the token | `ArgumentError` (reserved, like `jti`/`fam`) |
| refresh tokens issued **before** the upgrade | — | carry no `fam_exp`, so they keep rotating with no deadline until they lapse or are revoked |

### How to find the calls to migrate

```bash
# 1. Custom stores: each one needs the new method.
grep -rn "AbstractRefreshTokenStore" --include=*.jl .
# 2. Issuance: decide whether 30 days is right for each call.
grep -rn "issue_refresh_token" --include=*.jl .
```

### Migrate your app

A custom store adds the method. In SQL it is a delete by subject, returning the row count:

```julia
# ✗ before: four methods, and `missing_refresh_store_methods(MyRefreshStore)` was empty
struct MyRefreshStore <: AbstractRefreshTokenStore
    db::MyDB
end
Nitro.Auth.revoke_refresh_family!(s::MyRefreshStore, family::String) =
    (execute(s.db, "DELETE FROM refresh_family WHERE family = \$1", [family]); nothing)

# ✓ after: the fifth, a delete by subject that returns how many families it removed
Nitro.Auth.revoke_refresh_subject!(s::MyRefreshStore, subject::String)::Int =
    affected_rows(execute(s.db, "DELETE FROM refresh_family WHERE subject = \$1", [subject]))
```

Issuance keeps the 30-day bound, sets its own, or opts out:

```julia
# ✗ before: a family lived as long as the client kept refreshing
token = issue_refresh_token(store, string(user.id); secret = REFRESH_SECRET)

# ✓ after, either: the same call now ends the family 30 days after sign-in (the default)
token = issue_refresh_token(store, string(user.id); secret = REFRESH_SECRET)
# … or a bound of your own, in seconds
token = issue_refresh_token(store, string(user.id); secret = REFRESH_SECRET, max_age = 90 * 24 * 60 * 60)
# … or the old behavior, no absolute lifetime
token = issue_refresh_token(store, string(user.id); secret = REFRESH_SECRET, max_age = nothing)
```

If families issued before the upgrade must also end, revoke them. `revoke_refresh_subject` per
user does it, and so does a restart for `MemoryRefreshTokenStore`, which holds nothing across one.
Either way, those users sign in again.
