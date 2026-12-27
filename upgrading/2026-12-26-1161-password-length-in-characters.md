## `PasswordValidator` counts characters, not bytes (#1142)

- **Version**: Unreleased
- **Nitro ref**: [#1142](https://github.com/PingoLee/Nitro.jl/issues/1142), [#1161](https://github.com/PingoLee/Nitro.jl/pull/1161) ; `src/Auth/passwords.jl`
- **Recorded**: 2026-12-26
- **Severity**: behavior change, for passwords with accents or other characters outside ASCII

### What changed

`min_length` and `max_length` compared the password's size in bytes, although the messages say
"characters". They count characters now, and so does the strength in the result.

| `validate_password(password)`, 8 to 128 | Before | After |
|---|---|---|
| `"Sã0éíó"` (6 characters, 10 bytes) | valid | "Password must be at least 8 characters long" |
| 100 characters of 2 bytes each | too long | not too long |
| ASCII only | the same | the same |

A password over 4096 bytes is refused as too long whatever `max_length` says, because `make_password` takes no
more. The stored hashes, `make_password` and `check_password` do not change: every user can still log in.

### How to find the calls to migrate

```bash
grep -rnE 'PasswordValidator\(|validate_password\(' --include=*.jl .
```

Look for two things: a validator that also runs at **login**, and a `max_length` chosen for a size in bytes, such as
a database column.

### Migrate your app

```julia
# ✗ before: a user whose short accented password was accepted is now refused at the door
validate_password(password).valid || return Res.status(401)
check_password(password, user.password_hash) || return Res.status(401)

# ✓ after: validate where a password is chosen, and only verify it at login
check_password(password, user.password_hash) || return Res.status(401)
```

```julia
# ✓ after: a limit in bytes is its own check
ncodeunits(password) <= 72 || return Res.json((; error = "password too long"); status = 422)
```
