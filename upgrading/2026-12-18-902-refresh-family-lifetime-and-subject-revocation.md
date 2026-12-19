## Refresh-token families live 30 days at most, and a custom store owes `revoke_refresh_subject!`

- **Version**: Unreleased
- **Nitro ref**: #902; `src/Auth/refresh.jl` (`issue_refresh_token`, `rotate_refresh_token`,
  `revoke_refresh_subject`, `DEFAULT_REFRESH_MAX_AGE_SECONDS`), `src/types.jl`
  (`AbstractRefreshTokenStore`, `revoke_refresh_subject!`)
- **Recorded**: 2026-12-18
- **Severity**: **behavior change** (an absolute lifetime on by default) and **breaking** for a
  custom `AbstractRefreshTokenStore` (a new required method). An app that uses
  `MemoryRefreshTokenStore` and wants the 30-day bound changes nothing.

### What changed

1. **An absolute family lifetime, on by default.** `issue_refresh_token(…; max_age)` signs the
   family's deadline into the token as a reserved claim, `fam_exp` (30 days after sign-in by
   default, `DEFAULT_REFRESH_MAX_AGE_SECONDS`). `rotate_refresh_token` copies it into every
   successor, caps each token's `exp` at it, and refuses a family past it with
   `RefreshTokenError(:expired)`. A user who refreshes every day is signed out 30 days after
   signing in; before, a family lived for as long as it kept refreshing. `max_age = nothing` keeps
   the old behaviour. `fam_exp` joins the reserved claims, so `claims = Dict("fam_exp" => …)` is an
   `ArgumentError`.
2. **Tokens issued before the upgrade are accepted.** A deploy signs nobody out: a refresh token
   without `fam_exp` still rotates, and its successor gets `fam_exp = now + max_age` (the
   `max_age` given to `rotate_refresh_token`, 30 days by default). The absolute lifetime of a family
   signed in before the upgrade therefore starts counting at its first rotation after it. With
   `max_age = nothing` the successor carries no `fam_exp` either.
3. **Revocation by subject.** `revoke_refresh_subject(store, subject) -> Int` signs a subject out
   everywhere (after a password reset, an account disable, a demotion). It calls a new **required**
   store method, `revoke_refresh_subject!(store, subject::String) -> Int`, which deletes every
   family of that subject and returns how many it removed. `MemoryRefreshTokenStore` implements
   it. A custom store that does not throws `StoreInterfaceError` on that call, and
   `missing_refresh_store_methods` names it.

The store contract does not otherwise change: the lifetime travels in the token, and the store's
`expires_at` already follows each token's capped `exp`.

### How to find the calls to migrate

A custom refresh-token store owes the new method:

```bash
grep -rnE '<:\s*(Nitro\.)?(Auth\.)?AbstractRefreshTokenStore' src/ bin/ *.jl
```

Every issue site now gets the 30-day bound; keep it, or opt out where a family must live as long
as it refreshes:

```bash
grep -rn 'issue_refresh_token(' src/ bin/ *.jl
grep -rn 'rotate_refresh_token(' src/ bin/ *.jl
```

### Migrate your app

A custom store adds the method. In SQL it is a delete by subject and its row count:

```julia
# ✓ after
function Nitro.Auth.revoke_refresh_subject!(store::MyRefreshStore, subject::String)::Int
    return execute_delete(store.db, "DELETE FROM refresh_families WHERE subject = \$1", subject)
end

@test isempty(missing_refresh_store_methods(MyRefreshStore))
```

To keep a family alive for as long as it keeps refreshing, as before, opt out on **both** calls. A
token without `fam_exp` reads like one minted before this change, so a rotation with the default
`max_age` would give it a deadline:

```julia
# ✗ before: no absolute lifetime existed
token = issue_refresh_token(store, sub; secret)
rotation = rotate_refresh_token(store, token; secret)

# ✓ after, to keep that behaviour
token = issue_refresh_token(store, sub; secret, max_age = nothing)
rotation = rotate_refresh_token(store, token; secret, max_age = nothing)
```

To sign a user out everywhere, which before needed a re-check inside the refresh handler:

```julia
revoke_refresh_subject(refresh_store, string(user.id))
```
