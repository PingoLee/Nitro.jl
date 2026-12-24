## The CSRF secret must be at least 32 bytes (#1146)

- **Version**: Unreleased
- **Nitro ref**: [#1146](https://github.com/PingoLee/Nitro.jl/issues/1146) ; `src/middleware/csrf_middleware.jl`
- **Recorded**: 2026-12-24
- **Severity**: breaking at startup, for an app whose CSRF secret is shorter

### What changed

`CSRFMiddleware`, `issue_csrf_token!` and `validate_csrf_token` refuse a secret under 32 bytes with an
`ArgumentError`, as cookie secrets and JWT keys already are. Any visitor holds a signed token, and one is
enough to guess a short secret offline. An app whose secret is 32 bytes or more changes nothing.

### How to find the calls to migrate

```bash
grep -rnE 'CSRFMiddleware\(|issue_csrf_token!\(|validate_csrf_token\(' --include=*.jl .
```

Then check the length of the secret each one gets, in the tests and in every environment.

### Migrate your app

```bash
julia --project -e 'using Nitro; println(bytes2hex(Nitro.Crypto.secure_random_bytes(32)))'
```

```julia
# ✗ before
CSRFMiddleware("dev-secret")

# ✓ after: the value printed above, from the environment
CSRFMiddleware(ENV["CSRF_SECRET"])
```

**Pages already open when the secret changes** hold a token signed with the old one, so their next
unsafe request gets a `403`. Sessions are not affected, and nobody is logged out. That `403` sets a new
token cookie, so a client that reads the cookie again and retries works. An HTML form that carries the
token in a hidden field has to be reloaded. Change the secret at a quiet time.
