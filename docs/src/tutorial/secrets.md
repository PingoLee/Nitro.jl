# Managing Secrets

Unlike frameworks like Django that rely on a centralized `settings.py` file to hold global secrets, **Nitro.jl** does not manage your application configuration or secrets centrally. 

Nitro follows a **Dependency Injection** philosophy: your application is responsible for loading secrets (from `.env` files or environment variables) and explicitly passing them to the framework components that need them.

## Passing Secrets to Middleware

When you configure your server, you load the secret and pass it into the middleware parameters. 

```julia
using Nitro
using DotEnv

const app = App(mod = @__MODULE__)

required_env(name::String) = get(ENV, name, nothing) === nothing ? error("$name must be set") : ENV[name]

# 1. Load your `.env` file (optional, depends on your deployment)
DotEnv.config()

# 2. Require the secret from the environment
SECRET_KEY = required_env("API_SECRET_KEY")

function health(req::Request)
    return Res.send("ok")
end

urlpatterns(app, "",
    path("/", health, method="GET"),
)

# 3. Pass the secret to the components that need it.
#    SessionMiddleware must stay OUTSIDE CSRFMiddleware: CSRF tokens are bound to the
#    session id, and without one the CSRF gate fails closed.
serve(app; middleware=[
    SessionMiddleware(store=MemoryStore()),
    CSRFMiddleware(SECRET_KEY),
])
```

For local development, put a non-checked-in secret in `.env`. Avoid committed fallbacks such as `dev-secret` or `changeme` in application code.

## Passing Secrets to your Application Routes

If your custom routes or middleware need access to a secret (for example, to sign custom JWTs or interact with external APIs), you should package them into an `AppConfig` struct and pass them via the `context`.

```julia
struct AppConfig
    secret_key::SecretString
end

required_env(name::String) = get(ENV, name, nothing) === nothing ? error("$name must be set") : ENV[name]

config = AppConfig(SecretString(required_env("SECRET_KEY")))

function sign_payload(req::Request, ctx::Context{AppConfig})
    secret = reveal(ctx.payload.secret_key)
    # Sign something with secret...
end

# Inject config into the context for all routes
serve(app; context=config)
```

`Nitro.load_settings` does the same from a list of variables, `env_names = ("custom.secret_key" => "SECRET_KEY",)`, and
names every missing one at once: see [Application Config Example](app_config.md).

## Keeping Secrets Out of Logs and REPL Output

Secrets stored as plain `String` fields are one accident away from disclosure: an
`@show config` while debugging, an `@info` log that includes the config struct, an
error message interpolating it, or a REPL auto-display of any value that (directly or
through nested fields) contains it — Julia's default `show` recursively prints every
field, secret included.

Wrap secrets in `SecretString` and all of those paths print a mask instead:

```julia
config = AppConfig(SecretString(required_env("SECRET_KEY")))

@show config
# config = AppConfig(SecretString("****"))

@info "startup" config          # logs the mask, never the key
"debug: $config"                # interpolates the mask, never the key
```

The mask also covers **JSON serialization**, which is the path that actually reaches a
client. A handler that returns a struct holding a secret — or calls `Res.json` on one —
emits `"****"` rather than the key:

```julia
using JSON

JSON.json(config)               # "{\"secret_key\":\"****\"}"

# and the same through the response builder, whose body carries the masked JSON
get_config(req) = Res.json(config)
```

This holds in any **value** position: bare, as a struct field, or nested inside a
`Dict`, `Vector` or `Tuple`.

!!! note
    Serialization is one-way. A struct holding a `SecretString` will not parse back
    out of JSON — `JSON.parse(str, AppConfig)` throws, because reconstructing a
    masked `SecretString("****")` would fail an auth comparison somewhere far from
    the parse site rather than failing loudly at it. Carry secrets between services
    as an explicitly `reveal`ed field, not by round-tripping the wrapper.

Read the value only where it is actually used, via `reveal`:

```julia
import SHA

signature = SHA.hmac_sha256(Vector{UInt8}(reveal(config.secret_key)), payload)
```

Because `reveal` is the single unwrap point, `grep -rn "reveal("` audits every place
the raw secret is touched. Comparing a `SecretString` with `==` (against another
`SecretString` or a plain string) is constant-time, so checks like
`config.api_key == client_token` are safe from timing attacks.

!!! warning
    `SecretString` guards against *accidental* disclosure only. Deliberate
    introspection (`dump`, `getfield`) still reaches the raw value — nothing in a
    running Julia process is hidden from reflection. The mask covers display and
    JSON; serializers other than JSON (template engines) see the
    underlying struct, so do not hand one a config object and assume redaction.

## Do Sessions Need Encryption?

A very common question for users coming from other frameworks is: **"Does `SessionMiddleware` encrypt the session data, and do I need to pass a secret to it?"**

The short answer is **No, session cookies do not need to be encrypted in Nitro.**

### Why?
Nitro uses **Server-Side Sessions** by default (backed by `MemoryStore`). When you use `SessionMiddleware`, the data you put into `getsession(req)` never leaves your server. 

Instead, Nitro generates a random, cryptographically secure `UUIDv4` identifier (e.g., `550e8400-e29b-41d4-a716-446655440000`) and sends **only** that UUID to the browser in the session cookie (`__Host-nitro_session` by default, whose prefix stops another site or subdomain planting its own).

Because the UUID is completely random and has 122 bits of entropy, it is impossible for an attacker to guess or mathematically reverse it. There is no user data inside the cookie to encrypt.

That is why `SessionMiddleware` takes **no** `secret_key`. Passing one is a
`MethodError`, and a `config::CookieConfig` carrying a `secret_key` is an `ArgumentError` (#339):
accepting a key the middleware does not use would read as a promise. Signing the id would not buy
anything. Unknown ids are already refused, `rotate_on_auth` rotates the id on login
(fixation), and the `__Host-` cookie name stops a sibling site planting its own id (swapping).

### How to Secure Sessions
Instead of encrypting the UUID, you secure the session by configuring the cookie transport attributes. You should ensure that `SessionMiddleware` uses:
- `HttpOnly=true` (Prevents JavaScript XSS from stealing the UUID)
- `Secure=true` (Ensures the UUID is only sent over HTTPS so it cannot be intercepted on public Wi-Fi)
- `SameSite="Lax"` or `"Strict"` (Prevents CSRF attacks)

Those are already the defaults in `SessionMiddleware`. Only override them when you intentionally need a different policy, such as local HTTP development.

For HTTPS deployments, pair `Secure=true` cookies with `Strict-Transport-Security` so the
browser keeps using HTTPS after the first secure response.

```julia
# Secure session configuration for production
SessionMiddleware(
    store = MemoryStore(),
    secure = true,
    httponly = true,
    samesite = "Lax"
)
```

## When ARE Secrets Used?

While standard sessions don't need a secret, other parts of Nitro do rely heavily on `SECRET_KEY`:

1. **CSRF Protection**: `CSRFMiddleware(secret)` uses your secret (at least 32 random bytes) to HMAC-SHA256 the CSRF token *together with the current session id*, so a token is valid only for the visitor it was minted for — a signature alone would prove the server issued the token, not that it issued it to this client. A handler gets the token with `csrf_token!(req)`; see [Sessions & Auth](sessions_and_auth.md#Auth-Cookies-and-CSRF) for when one is issued.
2. **Encrypted Cookies**: With a `secret_key` configured (at least 32 random bytes, via `configcookies`), `set_cookie!` seals the value with AES-256-GCM under a key derived from it with HKDF-SHA256. The seal binds the value to the cookie's name and to its `Max-Age`/`Expires`, so it cannot be moved to another cookie and stops opening once it expires — see [Cookie Security](cookies/security.md#What-an-encrypted-cookie-guarantees).
3. **JWT and Auth**: If you use the `Nitro.Auth` module helpers like `encode_jwt(payload, keyset)` or `jwt_validator`, you use your secrets to sign the tokens. `jwt_validator`, `encode_jwt` and `decode_jwt` accept a single `SecretString` secret directly — `jwt_validator(config.jwt_secret)` — and `jwt_validator` holds even a plain string secret as a `SecretString`, so it never prints the key. A `JWTKeyset` accepts `SecretString` values directly and refuses an empty one. Every JWT key, a plain string secret included, must be **at least 32 bytes** (RFC 7518 §3.2): one issued token is enough to brute-force a short key offline, so `jwt_validator("secret")` is an `ArgumentError` at startup. Generate the key the same way as a cookie key, `bytes2hex(Nitro.Crypto.secure_random_bytes(32))`. See [Authentication](authentication.md#Key-rotation-and-the-kid-trust-model).
