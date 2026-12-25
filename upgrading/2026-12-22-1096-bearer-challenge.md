## `BearerAuth`'s own `401` carries a `WWW-Authenticate` header

- **Version**: Unreleased
- **Nitro ref**: #1096; `src/middleware/auth_middleware.jl` (`BearerAuth`)
- **Recorded**: 2026-12-22
- **Severity**: **behavior change**, for code that compares every header of a `401`, and for a client
  that acts on `WWW-Authenticate`. The status and the body are the same.

### What changed

RFC 9110 §11.6.1 requires a challenge on a `401`. `BearerAuth`'s default `401` now has one:

| Refusal | Before | After |
|---|---|---|
| no credential | no header | `WWW-Authenticate: Bearer` |
| a credential the validator refused | no header | `WWW-Authenticate: Bearer error="invalid_token"` |

1. **Another `scheme`** is named instead of `Bearer`, without `error`.
2. **A `header` other than `Authorization`** sends no challenge, as before.
3. **A `401` that `App(error_response = …)` builds** for `BearerAuth` gets the header too, unless the
   renderer set a `WWW-Authenticate` itself.
4. **A `401` from your own `unauthorized` factory** is not changed. Neither are those of
   `CookieAuthMiddleware` and `Claims{T}`, nor `login_required`'s redirect.

A browser shows no login dialog for `Bearer`. With `scheme = "Basic"` it would: that setting now
answers `WWW-Authenticate: Basic`, which browsers do react to.

### How to find the calls to migrate

Tests that compare all the headers of a response, and clients or proxies that read this one:

```bash
grep -rnE 'isempty\([^)]*\.headers\)|\.headers *==|length\([^)]*\.headers\)' test/
grep -rniE 'www-authenticate' src/ test/ frontend/ deploy/
grep -rn -A4 'BearerAuth(' src/     # look for `scheme =`
```

### Migrate your app

Compare the header you mean, not the whole list:

```julia
# ✗ before
resp = internalrequest(app, Request("GET", "/api/me"))
@test resp.status == 401 && isempty(resp.headers)

# ✓ after
resp = internalrequest(app, Request("GET", "/api/me"))
@test resp.status == 401
@test Nitro.header(resp, "WWW-Authenticate") == "Bearer"
```

To send no challenge, build the response yourself:

```julia
BearerAuth(validator; unauthorized = (req, reason) -> Response(401, "Unauthorized"))
```
