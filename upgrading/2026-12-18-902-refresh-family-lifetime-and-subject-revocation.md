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
   signing in; before, a family lived for as long as it kept refreshing. `max_age = nothing` on
   `issue_refresh_token` alone keeps the old behaviour: the token carries no `fam_exp`, and no
   rotation adds one. `max_age` is a keyword of `issue_refresh_token` only; `rotate_refresh_token`
   takes none, and copies the presented token's `fam_exp` when it has one. `fam_exp` joins the
   reserved claims, so `claims = Dict("fam_exp" => …)` is an `ArgumentError`.
2. **Families signed in before the upgrade keep no absolute lifetime until the user signs in
   again.** A deploy signs nobody out: a refresh token without `fam_exp` still rotates, and its
   successor carries no `fam_exp` either, so such a family lives as long as it keeps refreshing, as
   before. The 30-day bound applies from the user's next sign-in. To end the old families sooner,
   sign their users out with `revoke_refresh_subject` (below) or by clearing the store.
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
as it refreshes. Rotation sites change nothing:

```bash
grep -rn 'issue_refresh_token(' src/ bin/ *.jl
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

To keep a family alive for as long as it keeps refreshing, as before, opt out where it is issued.
The rotation call does not change:

```julia
# ✗ before: no absolute lifetime existed
token = issue_refresh_token(store, sub; secret)

# ✓ after, to keep that behaviour
token = issue_refresh_token(store, sub; secret, max_age = nothing)
rotation = rotate_refresh_token(store, token; secret)   # unchanged; it takes no `max_age`
```

To sign a user out everywhere, which before needed a re-check inside the refresh handler:

```julia
revoke_refresh_subject(refresh_store, string(user.id))
```
