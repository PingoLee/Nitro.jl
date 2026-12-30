# Authentication

Nitro's auth layer is a set of **primitives plus a small declarative surface**, not a
framework: you own the user model and login flow; Nitro owns token verification, the
principal contract, and route guards. The design follows established precedents — the
principal mirrors ASP.NET's `ClaimsPrincipal` / Spring's `Authentication` (identity claim
defaults to `sub`), `claim_required` mirrors ASP.NET's `RequireClaim`, and the 401/403
split follows RFC 6750.

!!! note "Scope: Nitro verifies tokens, your application issues them"

    Nitro.Auth is the **resource-server** half of a token system. It verifies an access
    token's signature and claims, builds a `Principal` from them, and authorizes routes on
    that principal. `encode_jwt` is a signing primitive rather than a token service, and Nitro
    ships no login or refresh **endpoint**: the flow is your application's.

    That split follows Spring, whose declarative model this page's guards already mirror:
    token *validation* lives in Spring Security, while refresh issuance and rotation live in
    Spring Authorization Server — a separate project, because rotation with reuse detection
    needs server-side state that a stateless verifier must not pretend to have. Nitro keeps
    that state **opt-in**: a refresh-token store with rotation and reuse detection, which your
    refresh handler calls and nothing else depends on. §4's
    *[Token lifetime and renewal](#Token-lifetime-and-renewal)* shows the routes Nitro
    supports for keeping a user signed in past one token's lifetime.

## 1. Pick your model

| Model | Credential | Typical client | Identity | Start here |
|---|---|---|---|---|
| **Session auth** | Session cookie | Browsers (stateful) | `user_id` in `getsession(req)` | [Sessions & Auth](sessions_and_auth.md) |
| **Bearer / JWT** | `Authorization: Bearer <jwt>` | SPAs, mobile, APIs | `sub` claim | §4 below |
| **Service / capability token** | Bearer JWT, no `sub` | Machine-to-machine | the `action`/scope claim | §5 below |
| **Key-scoped (signer) auth** | Bearer JWT signed by a per-caller key | Multi-tenant services | the verified `kid` | §5 below |

The models compose: one app can serve browser sessions on HTML routes and bearer tokens on
API routes. Whatever the model, the result of authentication is the same artifact — the
**principal** attached to the request.

## 2. The principal

Auth middleware (`BearerAuth`, `CookieAuthMiddleware`) attaches the authenticated identity
to the request, read with `getuser(req)` (a custom middleware attaches one with `setuser!(req, user)`). With `jwt_validator` the attached value
is a `Principal` — an immutable, dict-like wrapper over the **verified** claims:

```julia
function whoami(req::Request)
    user = getuser(req)
    user["sub"]      # claims read through dict-style
    user.id          # normalized identity (the configured identity claim, default "sub")
    user.kid         # keyset-verified key id, or nothing
    user.source      # where `id` came from: :claim or :kid
    return Res.json(user)   # serializes as the claims object — no metadata leaks
end
```

The contract:

- **`id === nothing` still means authenticated.** A service token without a `sub` claim
  authenticates; it simply has no subject identity. Guards that need an identity claim can
  demand one (`required_claims=["sub"]`).
- **A `Principal` is read-only.** It is a verified security artifact; enrich it by
  building your own user object in a `user_validator`, or copy it with `Dict(principal)`.
- **Two slots.** Without a `user_validator`, the `Principal` *is* `getuser(req)`. With
  one, your returned user object is `getuser(req)` and the `Principal` rides along as the
  request's verified claims, read with `getprincipal(req)` — so the guards still see the
  verified metadata even when your user object is a plain struct.
- **Custom validators** can opt into the same contract by returning a `Principal` (or a
  `(user, principal)` tuple). A `(nothing, principal)` tuple is *not* authenticated — a nil
  user is a 401, the same as returning `nothing`.
- **A validator returns an identity, never a yes/no.** `nothing`, `missing`, a `Bool`, `""`
  and an empty dict are not identities: each is a 401, alone or as the user half of a tuple.
  A predicate such as `BearerAuth(t -> t == API_KEY)` therefore authenticates nobody, the
  right key included. Name the caller instead:
  `BearerAuth(t -> t == API_KEY ? "api-client" : nothing)`. A user id of `0` is an identity.
- **The claim guards resolve claims in three steps.** `claim_required` (and its
  `role_required`/`permission_required` aliases) reads `getuser(req)` when it is
  dict-like; otherwise the verified claims (`getprincipal(req)`); otherwise the raw `getsession(req)` dict,
  which serves session-based apps — but only while it is logged in: it must carry the login
  marker (`session_key`, default `"user_id"`) with an identity as its value, the same test
  `login_required` applies. A logout that clears `user_id` but leaves `role` behind authorizes
  nothing. Pass the same `session_key` to both guards if your login writes a different key.
- **A dict-like `:user` is authoritative, and an absent claim means denial.** It is *not*
  topped up from `:auth_claims`: the token's claims are verified but **stale**, while your
  user object is the result of a fresh lookup, so a demoted user's unexpired `role=admin`
  must not out-rank it. If you want token claims authorized on, merge them into the object
  your `user_validator` returns.
- **A non-dict `:user` blocks the session fallback.** An auth middleware vouched for the
  request with a struct identity, so an unauthenticated session dict is never promoted into
  a claims source for it — the guard denies instead.
- **`login_required` is authentication, not authorization**, so it does not use that
  resolution: it trusts any identity in `getuser(req)` as-is, and falls back to the
  session only when it carries the login marker (`session_key`, default `"user_id"`) with an
  identity as its value. It refuses the same non-identities the auth middleware does, so a
  `false`, a `""` or a `session["user_id"] = nothing` left behind by a logout is not a login.

!!! warning "Revocation and the struct-user path"

    The two rules above are deliberately asymmetric, and the asymmetry decides how fast a
    revocation takes effect. With a **dict-like** user object your fresh lookup is what the
    guards read, so a demotion applies on the next request. With a **struct** user object the
    guards read the token's claims instead — verified, but issued in the past and *not*
    re-checked against your lookup — so a demoted user keeps whatever the token says for the
    rest of its TTL.

    ```julia
    # `user_validator` does a fresh lookup on every request...
    jwt_validator(secret; user_validator = p -> load_user(p["sub"]))
    ```

    If `load_user` returns a struct, `role_required("admin")` still authorizes off the token.
    To make revocation effective within the token TTL, return a **dict** that merges your
    fresh state, and keep the token's claims out of it unless you mean them:

    ```julia
    user_validator = function (p)
        u = load_user(p["sub"])
        u === nothing && return nothing            # 401 — user is gone
        Dict{String,Any}("sub" => p["sub"], "role" => u.role, "permissions" => u.permissions)
    end
    ```

    Short token lifetimes are the other half of this; Nitro cannot revoke a signed token it
    did not issue.

### Typed claims with `Claims{T}`

Reading claims through `getprincipal(req)["org_id"]` gives you `Any`, a run-time error for a
misspelled claim name, and a type check in every handler. Declare the claims a route needs as
a struct instead, and take them as a [`Claims`](@ref) parameter:

```julia
struct ApiClaims
    sub::String
    role::String
    org_id::Int
end

report(req, claims::Claims{ApiClaims}) = Res.json(load_report(claims.payload.org_id))  # an Int

path("/report", report; middleware = [BearerAuth(jwt_validator(keyset))])
```

- **It binds the token's verified claims, and only those.** It reads [`getprincipal`](@ref),
  never `getuser`. With a `user_validator`, what binds is the token's `Principal` at
  `:auth_claims`, never the object your validator returned, *even when that object is itself
  a `Principal`*. The one way your own object binds is a custom validator that returns a
  `Principal` itself, with no token behind it. That is the validator vouching for it, as it
  does for `getprincipal`.
- **That makes it the token's view, with the token's staleness.** A fresh lookup in your
  `user_validator` does not reach `Claims{T}`, for the reason the warning above gives about
  the struct-user path. Bind what the token fixes for its lifetime (`sub`, a tenant, a
  scope), and read revocable state from your own user object.
- **The binder is `Json{T}`'s,** applied to the claims the validator already decoded. No
  second JWT parse happens. Unknown claims are ignored, and every field's type is enforced:
  a `Vector` field does not take a single value.
  With a `@kwdef` struct an absent claim takes the field's default, so optional claims are
  optional fields.
- **It refuses before the handler runs.** No token principal is a `401`. A principal whose
  claims do not bind is a `403` whose body names the claim (`Forbidden: claim 'org_id' is
  missing`) and never its value. Both go through the denial factories below; see
  [why not binding is a 403](#Claims{T}-and-the-error-contract).

## 3. The error contract

One rule, everywhere — by default; [your own error contract](#Your-own-error-contract) below
replaces the responses, not the decisions:

| Status | Meaning | Returned by |
|---|---|---|
| **401** | *Not authenticated* — credential missing, malformed, expired, or failed verification | `BearerAuth`, `CookieAuthMiddleware`; `Claims{T}` when there is no token principal |
| **403** | *Authenticated but not authorized* — the principal lacks the required claim/kid | `claim_required`, `role_required`, `permission_required`, `kid_required`; `Claims{T}` when the claims do not bind |
| **302** | Browser redirect to login (session-flavored apps) | `login_required` (`redirect_url`, default `/login`) |

A **throwing validator is a 401, never a 500**: both auth middlewares catch validator
exceptions (e.g. `jwt_validator` throwing `AuthError` on an expired token) and return the
same 401 as any other invalid credential. This matches RFC 6750: `invalid_token` → 401,
`insufficient_scope` → 403.

!!! warning "Three exceptions propagate instead (#254)"
    `InterruptException`, `StackOverflowError` and `OutOfMemoryError` are **not** mapped to a
    401 — they travel on to the server's error path as a `500`. They are not failures of the
    credential; they are the runtime reporting on itself, and Julia describes a stack overflow
    as *"program state may be corrupted, so further execution might be unreliable"*. A worker in
    that state must not quietly go on authenticating people.

    That `500` is handled like one raised in a handler: Nitro's error boundary wraps the whole
    middleware chain (#256), so it is logged with a backtrace, recorded in the access log, and
    carries the usual JSON body. The server itself keeps serving normally.

    A crafted token does not get there. `JSON.parse` raises `StackOverflowError` on a
    deeply-nested value, and a bearer token of base64url `[[[[…` can hold one in about
    4.1 KB — inside nginx's and Apache's default header limits, and not stopped by the 4 KB
    browser cookie cap either, since an attacker's request is not a browser's. `decode_jwt`
    caps the header segment at 1 KB, rejects JSON nested deeper than 512 levels as malformed,
    and decodes the claims only after the signature verifies, so that token is an ordinary
    `AuthError` and a 401 (#314). What still propagates is the runtime reporting on itself —
    most likely from your own validator code.

    If your own validator wraps work in a `try`, narrow it the same way — catch the failures you
    expect, not everything:

    ```julia
    # ✗ a bare catch also eats a corrupted-state condition
    user = try lookup(token) catch; nothing end

    # ✓ name what you are handling
    user = try
        lookup(token)
    catch e
        e isa MyDBError || rethrow()
        nothing
    end
    ```

### The challenge on a `401`

`BearerAuth`'s own `401` tells the client how to authenticate, in `WWW-Authenticate`
([RFC 9110 §11.6.1](https://www.rfc-editor.org/rfc/rfc9110#section-11.6.1),
[RFC 6750 §3](https://www.rfc-editor.org/rfc/rfc6750#section-3)):

| Refusal | Header |
|---|---|
| no credential | `WWW-Authenticate: Bearer` |
| a credential the validator refused | `WWW-Authenticate: Bearer error="invalid_token"` |

- With `scheme = "Token"` it is `Token` in both rows: `error` is defined for `Bearer` only.
- With a `header` other than `Authorization` there is none, because a challenge asks the client for
  `Authorization`. A `scheme` that is not a valid token sends none either.
- A `401` your `App(error_response = …)` builds carries it too. If your renderer sets a
  `WWW-Authenticate` of its own, yours stays.
- A `401` from your own `unauthorized` factory is yours: Nitro adds nothing to it.

**`CookieAuthMiddleware` and `Claims{T}` send none.** A challenge names a scheme the client can
answer in `Authorization`, and there is no registered scheme for "send the cookie". `Claims{T}` only
reads the token another layer verified, so it does not know which scheme that layer takes: put
`BearerAuth` on the route and its `401` comes first, with the challenge.

A script on another origin cannot read the header unless the response lists it in
`Access-Control-Expose-Headers`. The `401` status needs no such permission.

### Your own error contract

A JSON API usually has a published error shape, and its clients may only know `401`. Every
auth middleware takes `unauthorized`, and every shipped guard takes `denied`: a factory
`(req, reason) -> Response` that builds the refusal. It is told *why*, coarsely:

| `reason` | Passed by | When |
|---|---|---|
| `:missing_credentials` | `BearerAuth`, `CookieAuthMiddleware`; `Claims{T}`'s `unauthorized` | no usable credential: no header or cookie, another scheme, an empty credential, a cookie that does not decrypt. For `Claims{T}`, no token principal |
| `:invalid_credentials` | `BearerAuth`, `CookieAuthMiddleware` | a credential was found and the validator refused it, or threw |
| `:forbidden` | `claim_required`, `role_required`, `permission_required`, `kid_required`; `Claims{T}`'s `denied` | authenticated, but not authorized. For `Claims{T}`, the claims do not bind to `T`, or a validator returns `false` (one that throws is a `500`) |
| `:login_required` | `login_required` | nobody is logged in (`denied` replaces the redirect) |

#### `Claims{T}` and the error contract

An extractor runs inside the route, after the auth middleware, so it cannot reach the
middleware's factory. [`Claims`](@ref) has its own two, `claims_unauthorized` and
`claims_denied`, and is told the same reasons. Set them once for the whole app on the
[`App`](@ref), and override either one for a route where it registers:

```julia
app = App(mod = @__MODULE__; claims_unauthorized = UNAUTHORIZED, claims_denied = UNAUTHORIZED)

report(req, claims::Claims{ApiClaims}) = ...

urlpatterns(app, "",
    path("/report", report; middleware = [BearerAuth(jwt_validator(keyset))]),
    # This route answers a token whose claims do not bind with its own response.
    path("/audit", report; claims_denied = AUDIT_DENIED,
         middleware = [BearerAuth(jwt_validator(keyset))]),
)
```

Each factory resolves on its own: the route's, else the `App`'s, else the built-in `401` or
`403`. A parameter default that carries them, `claims = Claims(ApiClaims; denied = …)`, is
refused when the route is registered.

**Claims that do not bind are `:forbidden` and a `403`, not `:invalid_credentials` and a
`401`.** The token's signature, expiry and issuer all verified, so the credential is valid,
and `:invalid_credentials` would say otherwise. What the token lacks is what this route
requires: the guards' "authenticated but not authorized", and RFC 6750's
`insufficient_scope`. A `401` would also send a well-behaved client to sign in again, for a
token of the same shape. If your clients know only `401`, pass
`claims_denied = UNAUTHORIZED`, as above. Your factory is told only the reason. Which claim failed goes to a `@debug` log line,
and only the default `403` body names it.

**The refusal is the route's response under every setting.** Your factory's response is served as
it is, with or without `serve(...; catch_errors = false)` or `serialize = false`, the way a guard's
`403` is. It is a decision your app made, not an error, so it never propagates as an exception.
It still passes back out through every middleware on the route, like any handler's response.

#### A factory, or the app's `error_response`

When every refusal should have the same shape as the app's other errors, set
`App(error_response = f)` once and pass no factory. It builds the default refusals of `BearerAuth`,
`CookieAuthMiddleware`, the claim and kid guards and `Claims{T}`, with the `reason` above as
`info.kind` ([Your own error bodies](@ref)). Use a factory where one place needs a different answer: it
wins over `error_response`. `login_required` never reaches `error_response`, because a redirect is not
an error; give it `denied`. A guard you wrote yourself returns its own `Response`, and nothing changes
that response afterwards.

One function can serve every site:

```julia
const UNAUTHORIZED = (req, reason) -> Res.json(Dict("error" => "Unauthorized"); status = 401)

path("/import", import_batch; middleware = [
    BearerAuth(jwt_validator(keyset); unauthorized = UNAUTHORIZED),
    GuardMiddleware(kid_required(["importer"]; denied = UNAUTHORIZED)),
])
```

Every failure on that route — no token, a forged one, an expired one, a valid token signed by
the wrong key — is the same `401 {"error":"Unauthorized"}`. A factory's response is sent as it is, so
one that should carry [the challenge](#The-challenge-on-a-401) writes it, with an `error` attribute
only when a token was actually sent (RFC 6750 §3.1):

```julia
const BEARER_CHALLENGE = (req, reason) -> Res.json(Dict("error" => "Unauthorized"); status = 401,
    headers = ["WWW-Authenticate" => reason === :invalid_credentials ?
        "Bearer error=\"invalid_token\"" : "Bearer"])
```

The rules:

  * **The reasons are closed and coarse on purpose.** An expired token and a forged one are
    both `:invalid_credentials`, so no factory can leak which — the leak the error contract
    exists to prevent.
  * **The factory shapes the refusal, it does not decide it.** It must return an
    `Response`. Anything else — `nothing`, a `Dict` meant as the body — is an error and a
    `500`, never an admission. A factory returning `nothing` would otherwise turn the denial into
    an admission. The same rule covers a guard's own result (§6 below).
  * **It takes `(req, reason)`.** A one-argument function is an `ArgumentError` when the
    middleware or guard is built, at startup.
  * **Return a fresh response or a `const` one**, as the defaults do — never one you mutate later;
    responses are shared across threads.
  * The three exceptions above still propagate; they never reach the factory.

## 4. JWT validation

### Quick start — safe by default

```julia
using Nitro
using Nitro.Auth

const app = App(mod = @__MODULE__)

jwt_secret = get(ENV, "JWT_SECRET", nothing)
isnothing(jwt_secret) && error("JWT_SECRET must be set")

validator = jwt_validator(jwt_secret)

# The verified claims are the request's user.
profile(req::Request) = Res.json(getuser(req))

urlpatterns(app, "",
    path("/profile", profile, method="GET", middleware=[BearerAuth(validator)]),
)
```

To try it, sign a token with the same secret and send it as `Authorization: Bearer <token>`:

```julia
token = encode_jwt(Dict("sub" => "42", "role" => "admin"), jwt_secret; expires_in = 900)
```

To require a role as well, put a guard after the authentication middleware:
`middleware=[BearerAuth(validator), GuardMiddleware(role_required("admin"))]`. A request with no
valid token is answered `401`, and one whose token lacks the role is answered `403`.

The secret may also be a [`SecretString`](@ref), the form an app config struct holds it in —
`jwt_validator(config.jwt_secret)`. Either way the validator keeps it as a `SecretString`, so an
error or log line that prints the middleware chain shows `SecretString("****")`, never the key.
`encode_jwt` and `decode_jwt` accept a `SecretString` too.

Every token is **always** signature-verified and **always** time-bounded: an `exp` claim is
honored, and a token without one is accepted only as a short-lived access token bounded by
`iat + exp_timeout` (15 minutes by default). There is no permissive mode; hardening below is
opt-in *on top of* these defaults.

**`exp_timeout` is only the fallback for tokens without `exp`.** A token whose issuer set
`exp = iat + 30 days` is accepted for 30 days, whatever `exp_timeout` says. **`max_lifetime` is
the server-side cap on any token's age**: set, a token older than `max_lifetime` seconds from its
`iat` is refused whatever its `exp` says, and a token without `iat` is refused. The `exp` check
still applies, so the earlier bound wins. It is off by default; turn it on for tokens another
service mints, whose lifetime its issuer chooses:

```julia
# Service-to-service tokens: none older than 5 minutes, whatever exp the caller stamped.
service_auth = BearerAuth(jwt_validator(keyset; max_lifetime = 300))
```

**HMAC-SHA256 is the only algorithm, and a header that says otherwise is rejected** — not
ignored. A token whose header advertises anything but `alg: "HS256"` (including `"none"`, or
no `alg` at all) fails with `AuthError("Unsupported JWT algorithm")` before any key is
resolved. Nitro never loads a public key and never dispatches on `alg`, so the classic
RS256→HS256 confusion attack does not apply either way; the explicit check is there so the
guarantee is *stated* rather than emergent, and so a later refactor cannot weaken it
silently. The `alg` gate sits inside the `verify` branch, so
`decode_jwt(...; verify=false)` — offline inspection, not authentication — still parses a
token whatever algorithm its header claims.

**A `crit` header is rejected.** RFC 7515 §4.1.11 lets an issuer list extensions in `crit`
that a recipient *must* understand, or else reject the token. Nitro implements none, so a token
carrying `crit` in any form fails with `AuthError("Unsupported critical JWT header extension")`.
Like the `alg` gate, this sits inside `verify`.

**Each segment has exactly one spelling.** Segments are decoded as canonical base64url
(RFC 7515 §2): the URL-safe alphabet only, no `=` padding, and no stray bits in the final
character. The standard `+/` alphabet, a padded segment, or a last character that differs only in
bits the decoder would discard is an encoding error (`AuthError("Invalid JWT signature encoding")`
for the signature, `AuthError("Invalid JWT encoding")` for the header or claims), not a second
way to write the same token. So a denylist or replay cache keyed on the token string cannot be
bypassed by re-spelling it. `encode_jwt` has always produced canonical tokens; the only tokens
this refuses come from an issuer that pads or uses the standard alphabet, which the JWS spec does
not allow.

A `kid` that is **present** in the header but absent from the keyset is
`AuthError("Unknown JWT key id")` — no falling back to another key, which is what would let a
revoked signer keep working.

A token carrying **no** `kid` at all is a different case: it is tried against every key in the
keyset — see [Tokens that carry no `kid`](#Tokens-that-carry-no-kid) below.

**Structural checks are not scoped to `verify`, and that includes `verify=false`.** A token
whose header or claims segment is not a JSON *object*, or whose `kid` is not a string, is
rejected as malformed on both paths — `AuthError("Invalid JWT header")`,
`AuthError("Invalid JWT claims")`, `AuthError("Invalid JWT key id")`. These are the same
kind of check as "a JWT has three segments", not a policy decision about algorithms, and
`with_kid=true` promises a `String` it cannot deliver from a numeric `kid`. If you inspect
foreign tokens offline, this is the one part of the path that got stricter.

**On the verifying path the claims are decoded only after the signature verifies**, in the order
RFC 7519 §7.2 gives: an unsigned or forged token reaches exactly one JSON parse, of its header.
So a forged token with a malformed claims segment fails a header or signature check — with a
single key, `AuthError("Invalid JWT signature")` — never an encoding or claims error; with
`verify=false` the claims are decoded straight away. On both
paths the encoded header segment is capped at **1 KB** (`AuthError("Invalid JWT header: …")`)
and every segment's JSON is capped at 512 levels of nesting — Nitro's own header is under 100
bytes, and `encode_jwt` refuses a `kid` long enough to mint past the cap.

### Configuring identity

```julia
jwt_validator(secret)                            # id = "sub" claim (default)
jwt_validator(secret; identity_claim="action")   # id = a custom claim
jwt_validator(keyset; identity_from=:kid)        # id = the verified key id (signer == principal)
```

`identity_from=:kid` says "the key-holder *is* the principal" — the right model when each
caller signs with its own key. It requires a keyset (see the trust model below) and makes
the coupling between identity and key rotation explicit. If per-subject identity might
ever be needed, put a stable `sub` in the token now — even if it currently equals the
`kid` — so identity never has to be retrofitted onto a rotation field.

### Production profile

```julia
validator = jwt_validator(jwt_secret;
    profile = :strict,
    issuer = "https://auth.example.com",
    audience = "product-api",
    required_claims = ["sub"],
)
```

`profile=:strict` refuses to construct without `issuer` and `audience`, and forces
`require_exp=true`. `required_claims` (usable in either profile) rejects tokens missing
any named claim. All configuration errors surface at construction — app startup — not at
request time.

### Observing a claim before you require it

A claim has three positions, not two:

| Tier | How | Token missing the claim |
|------|-----|-------------------------|
| ignored | not named | authenticates, nothing said |
| **observed** | `warn_claims = [...]` | **authenticates, and the issuer is reported once** |
| required | `required_claims = [...]` | rejected |

The middle tier is for a claim you intend to enforce but cannot yet, because a legacy issuer
still omits it. Without it the only way to run that window is to not ask for the claim at all —
so the app learns nothing, you flip `required_claims`, and you find out who was non-compliant
from the resulting 401s in production.

```julia
validator = jwt_validator(keyset;
    required_claims = ["iss"],   # enforced today
    warn_claims     = ["sub"],   # expected; still missing from one legacy issuer
)
```

A token missing an observed claim still authenticates. The first time the validator sees a given
`(claim, kid, iss)` combination it logs one warning naming that issuer; after that the same
combination goes only to `@debug`, so a chatty legacy issuer cannot flood the log. When the
warnings stop, the rollout is finished and the claim can move to `required_claims` — a claim may
not be in both lists, and trying is a construction-time `ArgumentError`.

The signal carries the claim name, the **keyset-verified** `kid`, and `iss`. Never the token, and
never any other claim value. With a single string secret the header `kid` is an unverified label,
so it is reported as `nothing` rather than repeated back.

`identity_claim` is just a claim name, so this is also how you watch for tokens that produce a
`Principal` with no `id`: put that claim — `"sub"` by default — in `warn_claims`.

### Key rotation and the `kid` trust model

A keyset is a [`JWTKeyset`](@ref Nitro.Auth.JWTKeyset): **exactly one signing key**, plus any
number of keys that only verify. The signing key verifies too.

```julia
required_env(name::String) = get(ENV, name, nothing) === nothing ? error("$name must be set") : ENV[name]

keyset = JWTKeyset(
    "current" => required_env("JWT_SECRET_CURRENT");                # signs and verifies
    verify = ["previous" => required_env("JWT_SECRET_PREVIOUS")],   # verifies only
)
validator = jwt_validator(keyset)
```

`required_env`, not `get(ENV, "JWT_SECRET_CURRENT", "")`. An empty-string fallback does not
disable the key — it would install `""` as a live HMAC key under a trusted `kid`, so a token
signed with the empty secret verifies. `JWTKeyset` refuses an empty secret for exactly that
reason, but the error then surfaces as a missing key rather than a missing variable; require
every key from the environment. See [Managing Secrets](secrets.md).

A single string secret is held to the same rule: `jwt_validator("")` — or a secret of only
`"\0"` bytes, which HMAC treats as empty — is an `ArgumentError` at startup, and `encode_jwt`
and a verifying `decode_jwt` refuse it too. That is why the quick start above reads
`JWT_SECRET` with a `nothing` default rather than `""`.

**Every key must be at least 32 bytes**, keyset key or string secret alike. RFC 7518 §3.2 sets
that floor for HS256, and it matters in practice: anyone holding one issued token can test
guesses against the key offline, as fast as they can compute HMACs, so `"secret"` falls in
seconds. A shorter key is an `ArgumentError` at startup, and `encode_jwt` and a verifying
`decode_jwt` refuse it too. Generate the key once and keep it in the environment:

```sh
julia -e 'using Nitro; println(bytes2hex(Nitro.Crypto.secure_random_bytes(32)))'
```

The length is counted in bytes, which is what HMAC sees. The 64 hex characters this prints are
64 bytes that carry 32 bytes of randomness.

The roles describe what a key is **for**, not where it is in a rotation. A rotation window is
"the new key signs, the old one verifies". A registry of service identities — each caller signs
with its own key, and `identity_from=:kid` makes the signer the principal — is "this service's
key signs, every client's key verifies". That registry is safe only once you say what each
client may claim, which is what the next section is about.

#### Scoping what a key may claim

**By default, every key is trusted for every claim.** Any key in a keyset, verify-only keys
included, can sign a token that verifies. A partner holding a registry key can sign
`{"role": "admin"}` with that key, and `role_required("admin")` lets it through. Under the
default `identity_from = :claim`, it can also sign any `sub` and log in as any user.
`identity_from = :kid` pins **who** the principal is, not **what it may claim**.

Scope the key with `claims`, once, where the keyset is built:

```julia
keyset = JWTKeyset(
    "self" => required_env("JWT_SECRET");
    verify = ["partner" => required_env("PARTNER_JWT_SECRET")],
    claims = Dict("partner" => ["sub", "action", "role" => ["reader"]]),
)
validator = jwt_validator(keyset)
```

Each entry of a scope is either a claim name, which allows any value, or `name => values`, which
allows only the listed values. A pinned value is a string. A claim holding a list, such as a
`permissions` array, passes its pin only when every element is allowed.

A token verified by the partner's key is **rejected** — `decode_jwt` throws an `AuthError`, and
`BearerAuth` answers `401` — when it asserts:

  * a claim its scope does not list, such as `"admin": true`;
  * a pinned claim with a value outside the pin, such as `"role": "admin"`;
  * a pinned claim holding anything other than a string or a list of strings.

Nothing is silently dropped, so the partner finds out that its tokens are out of policy. The
check runs in `decode_jwt`, which means `jwt_validator` and any direct `decode_jwt` call holding
the same keyset both enforce it. `iat`, `exp`, `nbf` and `jti` are always allowed, so key a
replay cache on `(kid, jti)`, not on `jti` alone. `sub`, `iss` and `aud` must be listed. A
validator whose `issuer`, `audience` or `required_claims` asks for a claim that a scoped key may
not assert is an `ArgumentError` at startup, because that key could never authenticate. A scoped
signing key is held to its own scope too: `encode_jwt` refuses to mint a token outside it.

A key with no scope, such as `"self"` above or the old key in a rotation window, stays trusted
for every claim. A scope that names a kid the keyset does not hold is an `ArgumentError` at
startup, so a typo cannot leave the key it meant to restrict wide open.

Two alternatives remain, for when a scope does not fit:

  * **One keyset and one validator per trust domain.** Your own identity provider's keys go in
    one keyset, and each partner registry gets a separate validator on its own routes.
  * **`kid_required` on every claim-guarded route** that a shared keyset can reach, so a claim
    counts only when it was signed by a key you meant to trust with it:

    ```julia
    GuardMiddleware(kid_required(["current", "previous"]), role_required("admin"))
    ```

    This is per-route discipline: a new route that forgets it is exposed. A scope is stated
    once, on the key.

A plain `Dict` of `kid => secret` still works, and is lifted into a `JWTKeyset`:

| `Dict` shape | Result |
|---|---|
| has a `"default"` entry | `"default"` signs; every other entry verifies |
| exactly one entry | that entry signs |
| two or more entries, no `"default"` | `ArgumentError` — no key is marked to sign |
| empty | `ArgumentError` |

`jwt_validator` lifts a `Dict` **once, at construction** — app startup — and keeps that
snapshot: mutating the `Dict` afterwards does not change what a running validator accepts. A
direct `decode_jwt` or `encode_jwt` call with a `Dict` lifts it on **every** call. Build the
keyset once, next to your configuration, so a misconfiguration fails at startup — a request-time
auth check that wraps `decode_jwt` in a bare `catch` would otherwise turn it into a 401 on every
request, with nothing at startup to say why.

`decode_jwt` selects the key by the token's `kid` header, and the *verified* key id is
exposed as `getprincipal(req).kid` — in both validator flows, since with a `user_validator`
`getuser(req)` is your own user object and the token's `Principal` rides along as the request's
verified claims. The trust boundary matters: **a `kid` is only trusted when it
was resolved against a keyset** — with a single string secret the header `kid` is an
attacker-writable label, so it is never exposed on the `Principal`, `kid_required` denies,
and `identity_from=:kid` is a construction-time `ArgumentError`.

#### What a keyset refuses

The constructor owns every check, so they apply on every path — `jwt_validator`, and a direct
`decode_jwt` or `encode_jwt` call alike:

  * **Two keys that are the same HMAC key.** A kid-less token could otherwise be attributed to
    either. Keys are compared the way HMAC does, not the way `String` does — HMAC-SHA256
    pre-hashes any key longer than its 64-byte block and zero-pads any key shorter, so for a
    secret over 64 bytes `K` and `sha256(K)` are one key, as are `"a"` and `"a\0"`, even though
    each pair reads as two.
  * **A secret that is not a string.** A value must be an `AbstractString` or a `SecretString`
    (which is accepted as is — no need to `reveal` it). A `Vector{UInt8}` is refused **without
    being read**: converting one to a `String` empties the caller's buffer.
  * **A secret shorter than 32 bytes**, verify-only keys included (RFC 7518 §3.2).
  * **An empty secret, a duplicate `kid`, and a `kid` that is not a `String` or `Symbol`.**

#### Tokens that carry no `kid`

A `kid` is a *hint*, not a requirement, and a foreign issuer may omit it. When a token names
no key, **every key in the keyset is tried**, the signing key first and then the rest by name,
and `principal.kid` reports whichever key actually verified the signature — which is honest,
because that key *is* the signer. This is what makes a rotation window work: while an external
issuer is still signing with the old secret, its kid-less tokens keep authenticating.

A token that *does* name a `kid` is checked against that key and no other, so naming one is
still both faster and more precise. A forged **kid-less** token costs one HMAC per key in the
set; keysets are small and operator controlled, and a forged token that names a `kid` still
costs exactly one.

#### Signing with a keyset

A keyset signs with its signing key and stamps that key's `kid` into the header; a plain string
secret signs a token with no `kid`. There is no `kid=` keyword — which key signs is the keyset's
to say, not the call site's. To call another service **as** one identity of a shared registry,
build a one-key keyset for that purpose, once:

```julia
encode_jwt(claims, keyset)                         # signs with, and stamps, "current"

as_partner = JWTKeyset("partner-caller" => required_env("JWT_SECRET_PARTNER"))
encode_jwt(claims, as_partner; expires_in = 60)    # signs as "partner-caller"
```

When no key verifies a kid-less token against a multi-key keyset, the error says so
(`No key in the JWT keyset verified this token`) rather than `Invalid JWT signature` — the
signature may be perfectly valid, and the operator should be looking at key selection, not at
clock skew and shared secrets.

Lower-level pieces (`encode_jwt`, `decode_jwt`, claim validation for
`exp`/`iat`/`nbf`/`iss`/`aud`) are covered in [Sessions & Auth](sessions_and_auth.md).

### Token lifetime and renewal

A token lives exactly as long as its `exp` says, or — with no `exp` — until
`iat + exp_timeout` (15 minutes by default), unless `max_lifetime` caps it sooner. After that
the validator throws and the request is a 401. **Verifying a token never re-issues one**: a
valid signature says nothing about whether the subject is still entitled to a new one. Three
routes keep a user signed in past that point.

**A browser app: make the session the long-lived thing, not the token.** `SessionMiddleware`
and a session store are what Nitro ships for this, with `regenerate_session!` /
`rotate_on_auth` covering fixation on login — see
[Sessions & Auth](sessions_and_auth.md). A cookie-borne session is renewed by the store,
so there is no second token to rotate.

#### An API or SPA: rotating refresh tokens

Give the client a short-lived **access** token and a long-lived **refresh** token, and spend
the refresh token on every use. `Nitro.Auth` keeps the server-side state that needs:

- **A store** with one row per **family**, the chain of tokens one sign-in produced, holding that
  family's current token (its `jti`). `MemoryRefreshTokenStore` ships in core, `pormg_nitro_refresh`
  keeps the families in your database, and `AbstractRefreshTokenStore` is the contract for your own.
- **Rotation.** `rotate_refresh_token` spends the presented token and issues the next one in
  the same family. A captured token stops working the next time the real client refreshes.
- **Reuse detection.** Every token carries its family id, signed. A token of a live family that
  is not the family's current one was rotated away already, so two parties hold the lineage. The
  server cannot tell the thief from the client, so it **revokes the whole family**.
  Both are signed out, and the real user signs in again. This is the rule the OAuth 2.0
  Security BCP specifies
  ([RFC 9700 §4.14.2](https://www.rfc-editor.org/rfc/rfc9700#section-4.14.2)), on top of the
  refresh grant of [RFC 6749 §6](https://www.rfc-editor.org/rfc/rfc6749#section-6), and Auth0
  ships it as *refresh token rotation with automatic reuse detection*.

```julia
using Nitro, Nitro.Auth

const ACCESS_SECRET  = SecretString(ENV["ACCESS_JWT_SECRET"])
const REFRESH_SECRET = SecretString(ENV["REFRESH_JWT_SECRET"])   # a DIFFERENT key
const refresh_store  = MemoryRefreshTokenStore()

struct Credentials;    email::String; password::String; end
struct RefreshRequest; refresh_token::String; end

function login(req, body::Json{Credentials})
    driver = authenticate_driver(body.payload)   # your lookup and `check_password`
    driver === nothing && return Res.status(401)
    refresh = issue_refresh_token(refresh_store, string(driver.id); secret = REFRESH_SECRET,
                                  claims = Dict("role" => driver.role))
    access  = encode_jwt(Dict("sub" => string(driver.id), "role" => driver.role,
                              "token_use" => "access"), ACCESS_SECRET; expires_in = 900)
    return Res.json(Dict("access_token" => access, "refresh_token" => refresh))
end

function refresh(req, body::Json{RefreshRequest})
    rotation = rotate_refresh_token(refresh_store, body.payload.refresh_token;
                                    secret = REFRESH_SECRET)
    # The claims are the ones given at sign-in. Look the driver up again, so a disabled or
    # demoted account does not get a fresh access token with yesterday's role.
    driver = find_driver(rotation.access_claims["sub"])
    (driver === nothing || !driver.active) && return Res.status(401)
    claims = merge(rotation.access_claims, Dict("role" => driver.role))
    # Nitro hands back the claims; signing the access token stays yours.
    access = encode_jwt(claims, ACCESS_SECRET; expires_in = 900)
    return Res.json(Dict("access_token" => access, "refresh_token" => rotation.refresh_token))
end

function logout(req, body::Json{RefreshRequest})
    try
        revoke_refresh_token(refresh_store, body.payload.refresh_token; secret = REFRESH_SECRET)
    catch e
        e isa RefreshTokenError || rethrow()   # an expired or invalid token: signed out anyway
    end
    return Res.status(204)
end

app = App(mod = @__MODULE__)
urlpatterns(app, "/auth",
    path("/login",   login,   method = "POST"),
    path("/refresh", refresh, method = "POST"),
    path("/logout",  logout,  method = "POST"),
)
serve(app; middleware = [RefreshTokenPruner(refresh_store)])
```

What each piece does, and what it leaves to you:

- **`issue_refresh_token`** mints the first token of a new family at sign-in. It is a JWT
  carrying `sub`, a random `jti`, the family id `fam`, `token_use = "refresh"`, `iat`, `exp`
  (14 days by default, `ttl` in seconds), the family's absolute deadline `fam_exp` (30 days by
  default, `max_age` in seconds) and your `claims`. Those claims are carried into every
  rotated token and into the access claims, unchanged, which is why the handler above looks the
  driver up again.
- **`rotate_refresh_token`** verifies the token with `decode_jwt` (signature and `exp`, plus
  `issuer`/`audience` when you pass them), atomically takes it as its family's current token,
  and records the next one. It returns a `RefreshRotation`: `access_claims` for you to sign, and
  the new `refresh_token`. Each rotation starts a fresh `ttl`, so `ttl` bounds **inactivity**.
  `max_age` bounds the family as a whole: every rotated token carries the same `fam_exp`, its `exp`
  never passes it, and once it has passed the rotation is refused with `:expired`, so the user
  signs in again 30 days after signing in, however often the client refreshed. A `max_age`
  shorter than `ttl` caps the first token too. The deadline is set once, at sign-in:
  `rotate_refresh_token` takes no `max_age`, and copies the presented token's `fam_exp`, or sets
  none when it has none. Pass `max_age = nothing` to `issue_refresh_token` for a family that lives
  as long as it keeps refreshing. A token minted before Nitro signed `fam_exp` is still accepted,
  and its family keeps no absolute lifetime until the user signs in again.
- **A refusal throws `RefreshTokenError(reason)`**: `:invalid` (did not verify), `:unknown` (no
  live family: signed out, revoked or expired), `:revoked` (the family was revoked while this
  rotation was under way), `:reused` (its family was just
  revoked) or `:expired` (the token, or its family's `fam_exp`, has passed). Uncaught, it is a fixed
  `401` with no detail, logged at `@debug` with the reason only. Catch it to answer in your own
  shape (OAuth's `{"error": "invalid_grant"}` is the usual one), or to record a `:reused` as a
  security event. The error never carries the token or its `jti`, and nothing on the refresh
  path logs one.
- **`revoke_refresh_token`** is sign-out: it revokes the token's family. Revoking one token and
  revoking its family are the same call, because a family has at most one live token. It verifies
  the token as rotation does, so an expired one throws `RefreshTokenError(:invalid)` and revokes
  nothing. The handler above answers `204` anyway, as
  [RFC 7009 §2.2](https://www.rfc-editor.org/rfc/rfc7009#section-2.2) says a revocation endpoint
  should: the client wanted to be signed out, and can do nothing useful with an error.
- **`revoke_refresh_subject`** signs a user out everywhere: it revokes every family issued to
  that subject and returns how many there were. Call it after a password reset, an account
  disable or a demotion, so no client still holding a refresh token from before can get a new
  access token. A refresh already under way ends `:revoked`; a sign-in after the call starts a
  new family, which lives. Access tokens already issued stay valid until their own `exp`, which
  is one more reason to keep them short.

  ```julia
  function reset_password(req, body::Json{ResetRequest})
      user = complete_reset!(body.payload)              # your own reset
      revoke_refresh_subject(refresh_store, string(user.id))
      return Res.status(204)
  end
  ```
- **`RefreshTokenPruner`** removes expired families in the background. Expired tokens are
  refused whether or not it runs; it keeps the store's bound for live sign-ins.

!!! warning "A client must serialize its refreshes"

    Concurrent use of one refresh token **is** reuse. Two tabs that refresh with the same token
    at once revoke their own family, and the user is signed out. Share one in-flight refresh
    per client: a single pending promise in an SPA, a mutex in a mobile app. For the same
    reason, a client that loses the response to a successful refresh has lost its only
    current token: its retry with the old one is a reuse, and the user signs in again.

    Nitro offers no leeway window in which a rotated-away token is accepted once more: that
    window is exactly when a thief racing the real client would get a pass. Make the refresh
    single-flight on the client instead. In an SPA, every caller that needs a fresh access token
    awaits the same promise:

    ```javascript
    let inFlight = null;

    function refreshTokens() {
      // One refresh at a time: concurrent callers share the request already under way.
      inFlight ??= fetch("/refresh", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ refresh_token: store.refreshToken }),
      })
        .then((res) => (res.ok ? res.json() : Promise.reject(res)))
        .then((tokens) => {
          store.accessToken = tokens.access_token;
          store.refreshToken = tokens.refresh_token;
          return tokens;
        })
        .finally(() => { inFlight = null; });
      return inFlight;
    }
    ```

    Tabs of one browser share storage but not this variable. Give each tab its own sign-in, or
    coordinate them, for example with the Web Locks API (`navigator.locks.request("refresh", …)`).

**Sign refresh tokens with a different key from access tokens.** Then your access-token
validator refuses a refresh token by its signature. If you share one key, the framework still
refuses it: `jwt_validator` rejects any token whose `token_use` is `"refresh"`, so `BearerAuth`
and `CookieAuthMiddleware` answer one with a `401` on every route, guarded or not. A claim guard
on ordinary routes is defence in depth on top of that. It also refuses a token minted with no
`token_use` at all:

```julia
GuardMiddleware(claim_required("token_use", "access"))
```

`MemoryRefreshTokenStore` lives in one process: a restart signs every client out, and a second
process cannot see the first's tokens. It holds one row per family, at most `max_tokens`
(100,000 by default). A refresh rewrites its family's row and a sign-out removes it, so the bound
counts concurrent sign-ins, never refreshes, and reuse detection lasts as long as a family does.
Eviction **fails closed**: every token of an evicted family is refused, never accepted, and the
store logs one warning the first time it evicts. Put a `RateLimiter` on the **login** route: it is
the only route that adds a row, so a client that loops it can fill the table and sign everyone
else out. Put one on the refresh route as well.

**To stay signed in across a restart, or behind more than one process, keep the families in the
database.** With PormG, one call creates the `nitro_refresh_family` table and returns the store:

```julia
using Nitro, Nitro.Auth, PormG

refresh_store = pormg_nitro_refresh(db_key = "db")
serve(app; middleware = [RefreshTokenPruner(refresh_store)])
```

Everything above works with it unchanged. Two things differ from the in-memory store:

- **Run the pruner.** The table has no bound of its own, and nothing else deletes the families whose
  tokens have all expired.
- **Do not call `rotate_refresh_token` inside a transaction of your own.** A reuse revokes the family and
  then throws, and a transaction that rolls back on that error undoes the revocation.

For another database, implement `AbstractRefreshTokenStore`. Its docstring is the contract, and the rule that
matters most is that `consume_refresh_token!` checks and clears the current token in **one**
atomic step. Its `revoke_refresh_subject!` is a `DELETE … WHERE subject = $1` that returns the row
count; it is required, since a sign-out-everywhere that quietly signed nobody out would fail open.
Then let Nitro run the contract against your store, with two rotations of one token at once included:

```julia
@test isempty(failed_refresh_store_checks(MyRefreshStore(connection)))
```

It returns one sentence for each promise the store broke. Run it on the database you deploy on, and with
several threads: a race that never happened proves nothing.

#### Without a store: two tokens that differ by a claim

If you do not need rotation, mint two tokens that differ by a claim. `jwt_validator` refuses the
long-lived one, so it never authenticates an ordinary route; the refresh endpoint verifies it
itself, from the request body, and accepts nothing else:

```julia
# At login: a short access token, and a long-lived one marked for one purpose only.
access  = encode_jwt(Dict("sub" => driver.id, "token_use" => "access"),  secret; expires_in=900)
refresh = encode_jwt(Dict("sub" => driver.id, "token_use" => "refresh"), secret; expires_in=60*60*24*14)

struct RefreshRequest; refresh_token::String; end

# The refresh endpoint accepts ONLY the refresh token — a stolen access token cannot mint more.
function refresh_handler(req, body::Json{RefreshRequest})
    claims = try
        decode_jwt(body.payload.refresh_token, secret; require_exp = true,
                   required_claims = ["sub", "token_use"])
    catch e
        e isa AuthError || rethrow()
        return Res.status(401)
    end
    claims["token_use"] == "refresh" || return Res.status(401)
    access = encode_jwt(Dict("sub" => claims["sub"], "token_use" => "access"), secret; expires_in=900)
    return Res.json(Dict("access_token" => access))
end

urlpatterns(app, "", path("/auth/refresh", refresh_handler, method="POST"))

# Every ordinary route: `jwt_validator` already refuses the refresh token, and this guard also
# refuses a token minted with no `token_use`.
GuardMiddleware(claim_required("token_use", "access"))
```

`token_use` is the claim name AWS Cognito uses for exactly this discriminator. Prefer it to
`typ`: `encode_jwt` already writes a JOSE header `typ: "JWT"`, and a payload claim of the
same name reads as that header to anyone debugging a token.

What this recipe does **not** give you is exactly what the store above adds: rotation, reuse
detection and revocation. A stolen refresh token works until its `exp`. And as §2's
*Revocation and the struct-user path* describes, a demotion takes effect inside a token's TTL
only through a fresh lookup in your `user_validator`. Short lifetimes are what keep that from
being urgent.

## 5. Service & capability tokens

Tokens that authorize an *action* rather than identify a *user* carry an `action` (or
scope) claim and often no `sub`. Authentication works unchanged; authorization is a claim
guard:

```julia
urlpatterns(app, "",
    path("/reports/generate", generate_report, method="POST", middleware=[
        BearerAuth(jwt_validator(jwt_secret)),
        GuardMiddleware(claim_required("action", "reports:generate")),
    ]),
)
```

When callers sign with per-caller keys, authorize by **signer** instead — possession of an
allowed key, for that route, *is* the authorization (the same per-route pattern as Envoy's
`jwt_authn` requirements):

```julia
validator = jwt_validator(keyset; identity_from=:kid)

urlpatterns(app, "",
    # only tokens verified against these key ids may reach this route
    path("/sync", sync_handler, method="POST", middleware=[
        BearerAuth(validator),
        GuardMiddleware(kid_required(["service-a", "service-b"])),
    ]),
)
```

Inside the handler, `getprincipal(req).kid` is the token's verified key id — branch on it for
per-caller behavior rather than keeping your own context slot. It reads the token's `Principal`
even when your `user_validator` returns a `Principal` of its own, and `kid_required` reads the
same one, so a `kid` your app writes onto its own `Principal` authorizes nothing (#517). To
answer a wrong-key token with something other than the default `403`, pass `denied` (see
[your own error contract](#Your-own-error-contract)).

A router-wide default allowlist is just the same guard at the router level, with tighter
per-route subsets where needed. Router middleware wraps route middleware, so a router-level
guard runs before any route-level auth layer: put the `BearerAuth` on the router, not only on
its routes. See the service-token section of [Sessions & Auth](sessions_and_auth.md) for
`iat`-only tokens and `exp_timeout`, and its
[Cost at high request rates](sessions_and_auth.md#Cost-at-high-request-rates) for what a
bearer-authenticated request pays and why service traffic stays on tokens rather than sessions.

## 6. Guards & authorization

Guards are per-route checks composed with `GuardMiddleware(guards...)`; each either
returns `nothing` (pass) or a response (deny). They run after auth middleware, in order.

**Anything else a guard returns is an error, never an admission** (#519). `GuardMiddleware`
throws an `ArgumentError` naming the guard and the result's type, not its value. The server
answers it with a `500`, and the handler does not run. That matters most for the guards you write
yourself, where the natural mistakes all *look* like denials:

```julia
# ✗ each of these is a 500, never an admission
only_admins = req -> getuser(req)["role"] == "admin"                                   # false
only_admins = req -> getuser(req)["role"] == "admin" ? nothing : Dict("error" => "forbidden")
only_admins = req -> getuser(req)["role"] == "admin" ? nothing : 403

# ✓ nothing to admit, a response to deny
only_admins = req -> getuser(req)["role"] == "admin" ? nothing :
                     Res.json(Dict("error" => "forbidden"); status = 403)
```

For a claim check like this one, prefer the shipped `role_required("admin")`, which also handles
the claim sources and session fallback below.

| Guard | Passes when | Denies with |
|---|---|---|
| `login_required(; redirect_url, session_key)` | An auth middleware attached an identity, **or** the session carries one under `session_key` | 302 → `redirect_url`, or `denied` |
| `claim_required(claim, value; kind=:equals, session_key="user_id")` | `principal[claim] == value` | 403, or `denied` |
| `claim_required(claim, value; kind=:contains, session_key="user_id")` | `value in principal[claim]` (a list) | 403, or `denied` |
| `role_required(role; role_key="role", session_key="user_id")` | alias: `claim_required(role_key, role)` | 403, or `denied` |
| `permission_required(perm; permissions_key="permissions", session_key="user_id")` | alias: `claim_required(permissions_key, perm; kind=:contains)` | 403, or `denied` |
| `kid_required(allowed)` | The principal's **verified** `kid` is in `allowed` | 403, or `denied` |

Notes:

- The claim guards read any dict-like principal — a `Principal`, a plain claims dict from
  a custom validator, the verified `Principal` (`getprincipal(req)`) when your
  `user_validator` returned a non-dict user object, or (last) the raw session dict of a
  session-authenticated app, while it carries the login marker (`session_key`). Full
  precedence and its rationale: §2.
- `kid_required` has **no** session fallback and never trusts a claim named `"kid"` —
  only the keyset-verified key id carried by the token's `Principal`, the one
  `getprincipal(req)` returns. No trusted kid ⇒ 403. A `user_validator` that returns a
  `Principal` built with a `kid` of its own does not change that; the token's `Principal` is
  read first (#517).
- By default, guards deny with a shared constant `403 Forbidden` response; bodies are stable
  and safe to assert on in tests. `denied` replaces it — see
  [your own error contract](#Your-own-error-contract).

## 7. Session-based auth

`SessionMiddleware`, the `getsession(req)` API, session regeneration, and bridging sessions
into `getuser(req)` are covered in [Sessions & Auth](sessions_and_auth.md).

## 8. Auth cookies & CSRF

`set_auth_cookie!` / `clear_auth_cookie!` and `CSRFMiddleware` for cookie-authenticated
browsers: see [Sessions & Auth](sessions_and_auth.md) and [Cookies](cookies/basics.md).

CSRF is a cookie problem. A request that carries `Authorization: Bearer …` and no cookie at all
skips `CSRFMiddleware`'s token check, so a bearer API can share a global pipeline with a
cookie-authenticated UI. Any cookie on the request turns the check back on. See *Bearer-token API
clients* in [Sessions & Auth](sessions_and_auth.md).

## 9. Passwords

Password hashing (PBKDF2, BCrypt, Spring/Django-compatible encoders, validation and
upgrade flows): see [Passwords](passwords.md).

## 10. OAuth2

Nitro ships no OAuth2 client. The authorization-code flow is an application concern: exchange
the provider's `code` for tokens yourself, then mint your own session or JWT with the pieces
above — `set_cookie!` and the session store (§7), or `encode_jwt` and a validator (§4).

## 11. Hardening checklist

- Secrets from the environment, never committed; rotate via keysets — [Secrets](secrets.md).
- `profile=:strict` (+ `required_claims`) on production validators (§4).
- Access tokens only, short-lived (`expires_in`/`exp`). Refresh, rotation and revocation
  are your application's — see the scope note at the top of this page and §4's *Token
  lifetime and renewal*.
- Bound concurrent password checks. Each one holds a thread for 0.1–0.2 s, and as many logins
  as there are default threads stall the whole API, rate limiter or not:
  [A login is a handler that computes](passwords.md#A-login-is-a-handler-that-computes).
- Behind a reverse proxy, declare `trusted_proxies` **and** the `forwarded_header` your proxy
  writes before trusting client IPs for auth-adjacent rate limiting —
  [Behind a Reverse Proxy](reverse_proxy.md).
