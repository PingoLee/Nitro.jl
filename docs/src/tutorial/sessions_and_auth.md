# Sessions and Auth

Nitro treats session storage and authenticated user resolution as separate concerns.

- `SessionMiddleware` manages server-side session state via `getsession(req)`.
- `BearerAuth` extracts credentials and attaches the authenticated principal.
- Guards read `getuser(req)`, so they work the same way for session-backed and JWT-backed routes.

## Quick Start

```julia
using Nitro
using PormG

const app = App(mod = @__MODULE__)

# 1. Configure PormG
PormG.Configuration.load("db"; env = something(sync_pormg_env!(), current_env()))
PormG.@import_models "db/models.jl" models
import .models as M

# 2. What handlers need at run time. `main` builds it once, when the app starts.
struct Services
    sessions::AbstractSessionStore{String, Dict{String, Any}}
end

# 3. Define handlers
function login_handler(req::Request)
    payload = getjson(req)
    username = get(payload, "username", "")
    password = get(payload, "password", "")

    user = M.User.objects.filter("username" => username).first()
    # Pass `nothing` for an unknown user instead of returning early: `check_password` then
    # hashes anyway, so the response time does not reveal which usernames exist.
    if !check_password(password, isnothing(user) ? nothing : user[:password])
        return Res.json(Dict("error" => "Invalid credentials"); status=401)
    end

    # Store data in the session — like Django's request.session
    getsession(req)["user_id"]  = user[:id]
    getsession(req)["username"] = user[:username]
    getsession(req)["role"]     = user[:is_staff] ? "staff" : "user"

    # Rotate the session ID after authentication to prevent fixation.
    regenerate_session!(req, getcontext(req, Services).sessions; ttl=3600)

    return Res.json(Dict("message" => "Welcome $(user[:username])!"))
end

function me_handler(req::Request)
    user_id = get(getsession(req), "user_id", nothing)
    if isnothing(user_id)
        return Res.json(Dict("error" => "Not authenticated"); status=401)
    end
    return Res.json(Dict(
        "user_id"  => user_id,
        "username" => getsession(req)["username"],
        "role"     => getsession(req)["role"],
    ))
end

function logout_handler(req::Request)
    empty!(getsession(req))
    regenerate_session!(req, getcontext(req, Services).sessions; ttl=3600)
    return Res.json(Dict("message" => "Logged out"))
end

# 4. Routes
urlpatterns(app, "/api",
    path("/login",  login_handler,  method="POST"),
    path("/me",     me_handler,     method="GET"),
    path("/logout", logout_handler, method="POST"),
)

# 5. Start: one call sets up the database sessions (it creates the table if needed)
function main()
    store = pormg_nitro_session(db_key="db")
    serve(app; context=Services(store), middleware=[SessionMiddleware(store=store)])
end

main()
```

A handler reads the store from the app's context, with [`getcontext(req, Services)`](@ref getcontext). The session cookie is `Secure`.
When you develop over plain HTTP, see [when `secure=false` is needed](cookies/sessions.md#Plain-HTTP-in-development).

With the default `rotate_on_auth=true` and `auth_key="user_id"`, `SessionMiddleware`
also rotates an existing session automatically when `getsession(req)["user_id"]` is added,
removed, or changed. Keep `regenerate_session!` in login/logout flows when you want the
rotation to happen immediately inside the handler or when your authenticated principal
uses a different session key.

## Session Stores

### In-Memory (development)

The built-in `MemoryStore` keeps sessions in a process-local, size-bounded LRU. Sessions are lost
on restart and are not shared between processes. It holds at most `max_sessions` (default
`100_000`). Once full, each new session evicts the least recently used one, and the store warns
once. A flood of new sessions therefore logs idle users out instead of exhausting memory.

```julia
store = MemoryStore()                          # up to 100_000 sessions
store = MemoryStore(max_sessions = 500_000)    # raise the bound

serve(app; middleware=[
    SessionMiddleware(store=store),
])
```

### PormG-Backed (production)

`pormg_nitro_session()` creates the `nitro_session` table and its expiry index when they are
missing, brings a table an older Nitro created up to date, and returns a ready-to-use store. The
table is created whatever the connection's `change_db` says: it is Nitro's own, outside your
migrations. Call it outside any transaction on that connection: inside one it raises PormG's
`TransactionError`, whether or not the table exists.

```julia
using Nitro, PormG

const app = App(mod = @__MODULE__)

PormG.Configuration.load("db"; env = something(sync_pormg_env!(), current_env()))

store = pormg_nitro_session(db_key="db")

serve(app; middleware=[
    SessionMiddleware(store=store, max_age=3600, secure=true),
])
```

Sessions are stored as JSON in the database with a fixed-point expiry timestamp
(no sliding expiry). Works with any PormG-supported backend (SQLite, PostgreSQL).

Session data may nest at most **512** levels, the same limit Nitro puts on request JSON.
Storing anything deeper throws an `ArgumentError` when the session is saved, instead of writing
a session that could never be read back. Real session data is a few levels deep; a recursive
structure is the only way to get near the limit. The in-memory store serializes nothing and has
no such limit, so a test suite on `MemoryStore` will not catch it.

The default `db_key` is `"db"`. Use a different one when your session database uses another
PormG connection, for example `db_key="sessions"` — the key selects the connection the table is
created on *and* the one every session query runs against, so the two can never disagree.

Unlike `MemoryStore`, the table has no size limit unless you give it one. If public routes write
to sessions before sign-in, pass `max_sessions`:
`pormg_nitro_session(db_key="db", max_sessions=1_000_000)`. New anonymous sessions also start
with a short, *unconfirmed* lifetime until the browser returns the cookie. For both, and for
sizing, see
[Anonymous Sessions and Floods](cookies/sessions.md#Anonymous-Sessions-and-Floods).

!!! note "Sessions inside a PormG transaction"
    The store's `nitro_session` model is bound to `db_key`, so session reads and writes work
    normally inside a `PormG.run_in_transaction(db_key)` block — logging a user out in the same
    transaction that writes an audit row, for instance.

    A session call inside a transaction opened on a **different** connection raises PormG's
    `TransactionError`, which names the connection the call needs a transaction on. Move the session
    operation outside that block, or open the transaction on the store's own connection.

### Custom Stores

Five methods are **required** for your store type `S <: AbstractSessionStore{String, Dict{String,Any}}`.
Each one adds a method to Nitro's function, and `using Nitro` does not bring those names, so import them
first. Without the import you define functions of your own that Nitro never calls:

```julia
import Nitro.Types: set_session!, update_session!, rotate_session!, delete_session!

Base.get(store::S, session_id::String, default)                     # → SessionPayload or default
set_session!(store::S, session_id::String, data; ttl)               # → persist data with TTL (insert or overwrite)
update_session!(store::S, session_id::String, data; ttl)            # → overwrite a LIVE session only; Bool
rotate_session!(store::S, old_id::String, new_id::String, data; ttl) # → move a LIVE session to a new id; Bool
delete_session!(store::S, session_id::String)                       # → remove a session
```

`Base.get` is easy to overlook and is not optional — both `get_session` and the session
middleware's own load path call it directly.

`update_session!` is how `SessionMiddleware` writes back a session the request loaded. It must
write **only if** the session still exists and has not expired, and return `false` (writing
nothing) otherwise. That is what stops a slow request from re-creating a session that a
concurrent logout just deleted. Make the check and the write one atomic step (an
`UPDATE … WHERE`, or one lock hold). A store *failure* must throw, not return `false`: `false`
means "logged out" and the middleware drops the write.

`rotate_session!` is how `regenerate_session!` moves a session to a new ID, and the same rule
applies: move it **only if** the old ID still exists and has not expired, as one atomic step, and
return `false` otherwise. Otherwise a request that rotates after a concurrent logout copies the
logged-out session into a fresh ID. In SQL without a key update, a guarded
`DELETE … WHERE key = old AND expires > now` whose row count decides, followed by the `INSERT`,
is enough.

The `SessionPayload` that `Base.get` returns carries three things: `data`, `expires`, and
`created`, the instant the session was first stored. `set_session!` sets `created`,
`update_session!` keeps it, and `rotate_session!` carries it to the new ID.
`SessionMiddleware(absolute_max_age = …)` measures a session's absolute lifetime from it, so a
store that reset it on every write would let sessions live forever.

A sixth is **optional**:

```julia
cleanup_expired_sessions!(store::S)                    # → prune expired entries
```

It defaults to doing nothing. Expiry is enforced when a session is *read* — `get_session`
refuses a payload whose expiry has passed — so a store that never prunes accumulates dead
rows but never serves a stale session. Implement it for any store whose rows outlive the
process.

So is a seventh, `session_store_full(store::S)` (→ `Bool`), which defaults to `false`. Answer
`true` to make `SessionMiddleware` stop saving new anonymous sessions once the store reaches a bound
of its own; signed-in and existing sessions are never refused. It runs on the request path, so
answer from a cached count. See
[Anonymous Sessions and Floods](cookies/sessions.md#Anonymous-Sessions-and-Floods).

**Deciding whether a payload has expired: call `is_expired`, do not compare `expires`
yourself.**

```julia
is_expired(payload)                 # against the current clock
is_expired(payload, current_time)   # against a clock you read once, for a prune sweep
```

The boundary counts as **expired**: a payload whose `expires` is exactly the instant you
compare against is refused, so a session is served only while `expires` is strictly in the
future. That one-character distinction is why the helper exists — use it instead of
writing the comparison yourself, or your code can serve a session the janitor has already deleted.

Pass the second argument when sweeping a whole store, so the clock is read once for the
sweep rather than once per row:

```julia
import Nitro.Types: cleanup_expired_sessions!

function cleanup_expired_sessions!(store::S)
    current_time = now(UTC)
    for (id, payload) in rows(store)
        is_expired(payload, current_time) && delete_session!(store, id)
    end
end
```

`SessionMiddleware` calls it from a **background janitor**, not from the request path: the
janitor starts on `serve(app)`, stops on `terminate(app)`, and ticks every `prune_interval`
(default 10 minutes). That is what the [`LifecycleMiddleware`](@ref Nitro.Core.Types.LifecycleMiddleware)
`SessionMiddleware` returns is for — its `on_startup`/`on_shutdown` hooks own the janitor's
lifetime.

```julia
SessionMiddleware(store = store, prune_interval = Minute(5))
```

If you reach sessions *without* `SessionMiddleware` — the `Session{T}` extractor reads the
store straight off the app context — add [`SessionPruner`](@ref) instead, or the store
grows for the life of the process:

```julia
serve(app; middleware = [SessionPruner(store; interval = Minute(5))], context = store)
```

The context must be the store itself, an `AbstractSessionStore{String}`. Any other context is not
read: every `Session{T}` parameter then binds no session, and Nitro logs one warning. A plain `Dict`
is never indexed by the cookie's value: that would let a client pick any entry of a context that is
really the app's configuration.

Your implementation runs on a background task, so keep it safe to call concurrently with
reads and writes, and keep the work it does under any lock bounded.

Omitting a required method raises `StoreInterfaceError`, which names the method and your
store type, rather than a bare `MethodError` from somewhere inside the middleware. Check a
store against the whole contract with `missing_session_methods`, which takes the type and
needs no instance:

```julia
using Test
using Nitro.Types: missing_session_methods   # not exported from `Nitro` itself

@test isempty(missing_session_methods(MySessionStore))
```

`Nitro.Workers.missing_store_methods` is the equivalent for the worker-queue contract
([`AbstractWorkerStore`](workers.md)).

Anything else your store throws from a call that is handed the session id or data (`Base.get`,
`set_session!` or a `storesession!` method of your own, `update_session!`, `rotate_session!`) is
answered with a `500` and logged as a
`Session Store Fault` that names the method and the exception's **type**, never its message. The
same happens when `update_session!`, `rotate_session!` or `session_store_full` returns something
other than a `Bool`. The session id is a bearer credential, and a `MethodError` over the call's
arguments, or a driver error that quotes the key, would otherwise write it to the log. So when you
debug a store, call it directly in a test, where you see the original exception.

## Using `getsession(req)` — Django-style

`getsession(req)` is a `Dict{String, Any}` injected by `SessionMiddleware`.
It works exactly like Django's `request.session`:

| Django (Python) | Nitro (Julia) |
|---|---|
| `request.session["user_id"] = 42` | `getsession(req)["user_id"] = 42` |
| `request.session.get("role", "guest")` | `get(getsession(req), "role", "guest")` |
| `del request.session["cart"]` | `delete!(getsession(req), "cart")` |
| `request.session.flush()` | `empty!(getsession(req)); regenerate_session!(req, store; ttl=3600)` |
| `"user_id" in request.session` | `haskey(getsession(req), "user_id")` |

Changes are automatically detected and persisted at the end of the request.
You do not need to call a save method.

A **new** session is saved, and its cookie set, only once it is used: once the handler stores
something in it, rotates it, or calls `keep_session!(req)`. That is the
equivalent of Django's `request.session.modified = True`. A request that never touches the
session, such as a health check or a static file, creates nothing. Call `keep_session!(req)`
yourself when you hand the client something bound to the session id (`getsessionid(req)`)
without writing to the session.
`CSRFMiddleware` sets it whenever it issues a token. It issues one to a new visitor only when a
handler asks, so a global `CSRFMiddleware` does not create sessions either (see
[When a token is issued](#When-a-token-is-issued)).

`empty!(getsession(req))` only clears the current payload. For the default `user_id`-based flow,
`SessionMiddleware` now rotates an existing session automatically when auth state changes.
Call `regenerate_session!` explicitly if you want that rotation to happen immediately in the
current handler or if your authenticated principal uses a different session key.

### Store data

```julia
function login_handler(req::Request)
    # ... validate credentials ...
    getsession(req)["user_id"]   = user[:id]
    getsession(req)["username"]  = user[:username]
    getsession(req)["logged_in"] = string(Dates.now())
    return Res.json(Dict("status" => "ok"))
end
```

### Read data

```julia
function dashboard_handler(req::Request)
    user_id = get(getsession(req), "user_id", nothing)
    if isnothing(user_id)
        return Res.json(Dict("error" => "Login required"); status=401)
    end
    return Res.json(Dict("user_id" => user_id))
end
```

### Update / append data

Because `getsession(req)` is a plain `Dict{String, Any}`, you update or append with
the same Julia idioms you would use on any dictionary.

**Overwrite a key:**

```julia
function update_role_handler(req::Request)
    getsession(req)["role"] = "admin"       # replaces previous value
    return Res.json(Dict("status" => "role updated"))
end
```

**Append to a list stored in the session:**

```julia
function add_to_cart_handler(req::Request, product_id::Int)
    cart = get(getsession(req), "cart", Int[])   # default to empty list
    push!(cart, product_id)
    getsession(req)["cart"] = cart               # write back
    return Res.json(Dict("cart" => cart))
end
```

**Merge a sub-dict (bulk update):**

```julia
function update_prefs_handler(req::Request)
    patch = getjson(req)                         # e.g. Dict("theme" => "dark")
    prefs = get(getsession(req), "prefs", Dict{String,Any}())
    merge!(prefs, patch)
    getsession(req)["prefs"] = prefs
    return Res.json(Dict("prefs" => prefs))
end
```

All changes are automatically persisted at the end of the request by `SessionMiddleware`.

### Delete keys

```julia
function remove_cart_handler(req::Request)
    delete!(getsession(req), "cart")
    return Res.json(Dict("status" => "cart cleared"))
end
```

### Flush / logout

```julia
function logout_handler(req::Request)
    empty!(getsession(req))
    regenerate_session!(req, getcontext(req, Services).sessions; ttl=3600)
    return Res.json(Dict("message" => "Logged out"))
end
```

This invalidates the previous authenticated session on the server side and writes a fresh anonymous session cookie on the response.

That ends only the session that sent the logout. To end every session of the user, on every device,
configure `SessionMiddleware(session_auth_hash = …)`; see
[Signing Out Everywhere](cookies/sessions.md#Signing-Out-Everywhere).

## Session Regeneration

After login or any privilege change, regenerate the session ID to prevent session-fixation attacks:

```julia
function login_handler(req::Request)
    # ... validate credentials ...
    getsession(req)["user_id"] = user[:id]

    # Cycle the session ID — works with any store backend.
    regenerate_session!(req, getcontext(req, Services).sessions; ttl=3600)

    return Res.json(Dict("status" => "ok"))
end
```

`regenerate_session!` moves the current session data to a new ID, removes the old
session, and updates the request context so `SessionMiddleware` writes the new
cookie automatically. In practice, use the same `ttl` you want for the rotated session.

The move is atomic: it happens only if the old session still exists. If a concurrent
request logged the session out while this one was running, `regenerate_session!` returns
`nothing`, nothing is copied into a new ID, and no cookie is set.

If you keep the default `auth_key="user_id"`, `SessionMiddleware` also performs this
rotation automatically for existing sessions whose auth state changes during the request.
Use explicit `regenerate_session!` calls for custom auth keys or for flows where you want
the rotation to happen before the handler finishes.

## Unified Auth Context

`SessionMiddleware` manages state (`getsession(req)`) but does not automatically
populate `getuser(req)`. Write a small middleware to bridge them:

```julia
# The scalar values `login_required` and the claim guards refuse as a login marker.
is_login_marker(uid) = !(uid === nothing || uid === missing || uid isa Bool || uid == "")

function SessionAuthMiddleware(handle)
    return function(req::Request)
        session = getsession(req)
        # Check the VALUE, not just the key: a logout that set `user_id` to `nothing`, `false`
        # or `""` must not leave a `Dict("id" => "", "role" => "admin")` behind — a non-empty
        # dict is an identity, and `role_required` would authorize off it.
        uid = isnothing(session) ? nothing : get(session, "user_id", nothing)
        if is_login_marker(uid)
            setuser!(req, Dict(
                "id"   => uid,
                "role" => get(session, "role", "user"),
            ))
        end
        return handle(req)
    end
end

urlpatterns(app, "",
    path("/dashboard", dashboard, method="GET", middleware=[
        SessionAuthMiddleware,
        GuardMiddleware(login_required()),
    ]),
)
```

## JWT Helpers

`Nitro.Auth` provides stateless JWT helpers with HS256 signing and claim validation.

```julia
using Nitro
using Nitro.Auth

jwt_secret = get(ENV, "JWT_SECRET", nothing)
isnothing(jwt_secret) && error("JWT_SECRET must be set")

validator = jwt_validator(jwt_secret)

function profile(req::Request)
    return Res.json(Dict("sub" => getuser(req)["sub"]))
end

urlpatterns(app, "",
    path("/profile", profile, method="GET", middleware=[BearerAuth(validator)]),
)
```

`jwt_validator` returns a normalized [`Principal`](authentication.md): the
verified claims stay readable dict-style (`getuser(req)["sub"]`, as above), and the resolved
identity is available as a typed field — `getuser(req).id` is the `sub` claim by default
(configurable via `identity_claim`, or derive it from the verified key id with
`identity_from=:kid`). See [Authentication](authentication.md) for the full contract.

You can also pass a keyset — one signing key, plus keys that only verify — for rotation:

```julia
required_env(name::String) = get(ENV, name, nothing) === nothing ? error("$name must be set") : ENV[name]

keyset = JWTKeyset(
    "current" => required_env("JWT_SECRET_CURRENT");
    verify = ["previous" => required_env("JWT_SECRET_PREVIOUS")],
)
token = encode_jwt(Dict("sub" => "42", "exp" => trunc(Int, time()) + 300), keyset)  # kid = "current"
claims = decode_jwt(token, keyset)
claims["sub"]    # "42"
```

`decode_jwt` returns the claims as a `Dict{String, Any}`, nested objects included. Read them
by **string** key: `claims["sub"]`, not `claims[:sub]` or `claims.sub`. The values are
whatever JSON the token carried.

`validate_claims` checks `exp`, `iat`, `nbf`, `iss`, and `aud` when present, and with
`max_lifetime` set, the token's age from `iat` (see
[Capping the age of any token](#Capping-the-age-of-any-token)).

## Service and Capability Tokens

Not every token identifies a *user*. A **service token** authenticates another backend — one
service calling your API on behalf of no particular person — and usually authorizes a
*capability*: it carries an `action` (or scope) claim instead of a `sub`/`user_id`.

### One key per calling service

Give each calling service **its own key**, and let the key that verified the token be the
caller's identity:

```julia
using Nitro.Auth

required_env(name::String) = get(ENV, name, nothing) === nothing ? error("$name must be set") : ENV[name]

# This service's own key signs; each caller's key only verifies, and may assert only its scope.
keys = JWTKeyset(
    "self" => required_env("JWT_SECRET");
    verify = ["billing" => required_env("BILLING_JWT_SECRET"),
              "reports" => required_env("REPORTS_JWT_SECRET")],
    claims = Dict("billing" => ["action" => ["invoices:sync"]],
                  "reports" => ["action" => ["reports:generate", "reports:read"]]),
)
service_auth = BearerAuth(jwt_validator(keys; identity_from = :kid))

function sync_invoices(req::Request)
    # getuser(req).id == "billing": decided by the key that verified, not by a claim
    return Res.json(Dict("status" => "queued", "caller" => getuser(req).id))
end

urlpatterns(app, "",
    path("/invoices/sync", sync_invoices, method="POST", middleware=[
        service_auth,
        GuardMiddleware(kid_required(["billing"])),   # only this caller may enter
    ]),
)
```

The caller signs with a one-key keyset of its own, which stamps its `kid` into the token:

```julia
as_billing = JWTKeyset("billing" => required_env("BILLING_JWT_SECRET"))
token = encode_jwt(Dict("action" => "invoices:sync"), as_billing; expires_in = 600)
```

Why this shape rather than one shared secret:

- **The identity cannot be forged by another caller.** Under a shared secret, every service that
  holds it can sign any claim, so a caller named in a claim (`"app" => "billing"`) is only what
  the caller *said*. Here the reports service cannot produce a token that verifies as
  `"billing"`, because it does not hold that key.
- **Each caller is held to what it may claim.** The `claims` scope rejects with a `401` a token
  from `billing` that asserts anything outside its scope — another `action`, or an extra claim
  such as `"app"`. Without a scope, any key in a keyset may assert any claim; see
  [Scoping what a key may claim](authentication.md#Scoping-what-a-key-may-claim).
- **Revoking one caller is one line.** Drop its key from the keyset; the other callers are
  untouched. Rotating a caller's key uses the same `verify = [...]` window as any rotation.
- **`kid_required` keeps the service's own key out.** `"self"` verifies too, so a route that
  only callers may reach names them.

### Capability tokens under one shared secret

When every caller is equally trusted, a single shared secret with a capability claim is the
simpler shape. A caller mints a short-lived token that authorizes one action:

```julia
using Nitro.Auth

token = encode_jwt(Dict(
    "action" => "reports:generate",
    "iat"    => trunc(Int, time()),
    "exp"    => trunc(Int, time()) + 300,
), jwt_secret)
```

`BearerAuth(jwt_validator(jwt_secret))` verifies the signature and attaches the decoded
claims as `getuser(req)`. Because the claims *are* the identity here, `getuser(req)` has no
`sub`/`user_id` — and that is fine:

- **`login_required` only checks that a validly-signed token is present.** It trusts any
  non-empty principal an auth middleware attached, so an `action`-keyed token (no `user_id`)
  passes.
  The `user_id` marker is required only on the raw-`getsession(req)` fallback, never on a
  principal that `BearerAuth` already authenticated.

To authorize the specific action, declare it with `claim_required`:

```julia
# 403 unless getuser(req)["action"] == "reports:generate"
authorize_generate = claim_required("action", "reports:generate")

function generate_report(req::Request)
    return Res.json(Dict("status" => "queued"))
end

urlpatterns(app, "",
    path("/reports/generate", generate_report, method="POST", middleware=[
        BearerAuth(jwt_validator(jwt_secret)),
        GuardMiddleware(authorize_generate),
    ]),
)
```

Do not read *which* service called from a claim here: any holder of `jwt_secret` can write
any value into it. When the answer matters — for an audit log, a per-caller limit, or a
route only one caller may reach — use [one key per calling service](#One-key-per-calling-service).

For list-shaped claims (permissions, scopes), use `kind=:contains`:

```julia
# 403 unless "reports:read" in getuser(req)["scopes"]
GuardMiddleware(claim_required("scopes", "reports:read"; kind=:contains))
```

`role_required` and `permission_required` are thin aliases over `claim_required`, so the
older key-parameterized form (`role_required("reports:generate"; role_key="action")`)
still works and behaves identically.

### Tokens with `iat` but no `exp`

Short-lived service tokens sometimes carry only `iat`. Nitro accepts them (`decode_jwt`
does not require `exp` by default) but still bounds replay by enforcing a **maximum age
from `iat`** (about 15 minutes by default). Set `exp_timeout` to at least the token's real
lifetime so legitimate tokens are not rejected:

```julia
# accept iat-only tokens up to 5 minutes old
validator = jwt_validator(jwt_secret; exp_timeout=300)
```

**`exp_timeout` is only the fallback for tokens without `exp`.** A token that carries `exp` is
never checked against it: an issuer that stamps `exp = iat + 30 days` gets 30 days.

### Capping the age of any token

**`max_lifetime` is the server-side cap on any token's age**, in seconds, whatever its `exp`
says. Set, a token older than `max_lifetime` from its `iat` is refused (within `iat_skew`), and so
is a token without `iat`. The `exp` check still applies, so the earlier bound wins; without `exp`,
the earlier of `exp_timeout` and `max_lifetime` does. The default, `nothing`, sets no cap, and
anything but a positive `Int` is an `ArgumentError` when the validator is built.

It is the knob for service-to-service tokens, where the caller's issuer — not you — picks the
`exp`:

```julia
# no service token older than 5 minutes, whatever its exp says
validator = jwt_validator(keyset; max_lifetime = 300)
```

### Key rotation with `kid`

When the signer sets a `kid` header, pass a keyset instead of a single secret; `decode_jwt`
reads the header's `kid` to select the matching key. A token that carries **no** `kid` is tried
against every key in the set — the signing key first, then the rest by name — so a foreign
issuer still signing with the old secret keeps working through the rotation window. See
[Key rotation and the `kid` trust model](authentication.md#Key-rotation-and-the-kid-trust-model)
for the full contract, including how a plain `Dict` is lifted into a keyset and why a keyset may
not hold one secret under two names.

```julia
keys = JWTKeyset("current" => current_secret; verify = ["previous" => previous_secret])
validator = jwt_validator(keys)
```

With a keyset, the *verified* key id is exposed as `getprincipal(req).kid` — with or without a
`user_validator` — and `kid_required` authorizes by it, as in
[one key per calling service](#One-key-per-calling-service). Both are covered in depth in
[Authentication](authentication.md).

A wrong-key token gets the guard's `403` by default; `kid_required(allowed; denied = f)` answers
with whatever `f(req, reason)` builds instead — see
[your own error contract](authentication.md#Your-own-error-contract).

Note the trust boundary: a `kid` is only *verified* when resolved against a keyset. With a
single string secret the header `kid` is an unchecked label, so `kid_required` denies and
`identity_from=:kid` is a construction-time error. A `user_validator` that returns a
`Principal` built with a `kid` of its own does not get around this: `kid_required` reads the
token's `Principal` first, as `getprincipal` does (#517).

### Cost at high request rates

A recurring question for service traffic is whether moving it to sessions would save the JWT's
CPU. It would not save anything that matters. These are medians from Nitro's own benchmark
group (`bench/suite/jwt.jl`, run with `NITRO_BENCH_GROUPS="jwt"`). They were measured
in-process, on one thread pinned to one core of a Ryzen 5 5500, under Julia 1.13.2 on
2026-11-06. There is no socket, HTTP parsing or TLS in them, so read them as relative costs, not
as what one request costs in production.

| What | Median | Allocations |
|---|---:|---:|
| `decode_jwt(token, secret)`, service claim set (`iss`, `aud`, `exp`, `iat`, one scope) | 2.0 µs | 39 |
| `jwt_validator(secret)(token)` — `BearerAuth`'s per-request call | 2.0 µs | 39 |
| `jwt_validator(keys; identity_from = :kid)`, 4-key keyset, token with `kid` | 2.1 µs | 44 |
| the same, token **without** `kid` (every key tried; the worst case) | 2.5 µs | 44 |
| `internalrequest` to a trivial route | 1.4 µs | 42 |
| the same route behind `BearerAuth(jwt_validator(secret))` | 4.4 µs | 85 |
| the same route behind `SessionMiddleware` on a `MemoryStore`, session loaded | 2.6 µs | 55 |

The JWT check is the largest single cost in a trivial authenticated request, yet one core still
verifies roughly 500,000 tokens a second. What usually costs more sits around it:

- **The caller mints once per token lifetime, not once per request.** It caches the token and
  re-mints shortly before `exp` — a lifetime of 5–15 minutes is typical. Verification stays per
  request; signing stops being per request.

  ```julia
  const AS_BILLING = JWTKeyset("billing" => required_env("BILLING_JWT_SECRET"))
  const TOKEN = Ref(("", 0.0))          # (token, expires_at)
  const TOKEN_LOCK = ReentrantLock()

  function service_token()
      lock(TOKEN_LOCK) do
          token, expires_at = TOKEN[]
          if time() > expires_at - 60   # re-mint a minute before exp
              token = encode_jwt(Dict("action" => "invoices:sync"), AS_BILLING; expires_in = 600)
              TOKEN[] = (token, time() + 600)
          end
          return token
      end
  end
  ```

- **A `user_validator` that reads the database on every request costs more than the JWT.** A
  database round trip is tens to hundreds of microseconds. A service principal needs no lookup:
  with `identity_from = :kid` the verified key already says who called.
- **Reuse connections on the caller.** A client that opens a new TLS connection per call pays a
  handshake that costs orders of magnitude more than an HMAC. Keep the caller's connection pool
  on, and make sure nothing between the two services closes it. Behind nginx, that means the
  upstream `keepalive` plus `proxy_set_header Connection "";` pair in
  [Reverse proxy](reverse_proxy.md#nginx).
- **Why not sessions.** In the table a `MemoryStore` session request is about 4 µs cheaper.
  That saving does not survive deployment:
  - `MemoryStore` lives in one process, so a restart signs every caller out and a second
    process cannot see the sessions.
  - `PormGSessionStore` turns every request into a database query, which costs far more than
    the 4 µs it was meant to save.
  - The caller also has to log in and keep a cookie jar.

  Revocation is the one thing a session gives that a token does not, and per-caller keys give it
  too: drop that caller's key from the keyset, or rotate it through `verify = [...]` without
  downtime.
- **Static API keys are cheaper still, with a trade.** `BearerAuth` with a validator that looks
  up the key's SHA-256 and returns the caller's *name* skips the HMAC and the claims parse:

  ```julia
  using SHA
  # hex SHA-256 of each issued key => the caller it identifies; load it from your secret store
  const API_KEYS = Dict(required_env("BILLING_API_KEY_SHA256") => "billing")
  api_key_caller(key::AbstractString) = get(API_KEYS, bytes2hex(sha256(key)), nothing)

  service_auth = BearerAuth(api_key_caller)   # getuser(req) == "billing"
  ```

  Return an identity, never a `Bool` — `true` is not a caller, and `BearerAuth` answers it with a `401`. The
  trade: an API key has no `exp`, so a leaked key stays valid until you rotate it out. A token
  leaked from a caller expires within minutes. Treat API keys as the alternative for when the
  JWT cost really shows up in a profile, not as the default.

## Auth Cookies and CSRF

Use the higher-level cookie helpers for auth tokens:

```julia
using Nitro.Auth

res = Response(200)
token = encode_jwt(Dict("sub" => "42"), secret; expires_in = 900)
set_auth_cookie!(res, token; ttl = 900)
```

**`ttl` is required and has no default.** `set_auth_cookie!` is handed an opaque string and
never decodes it, so it cannot know when the credential inside dies — pass the same number
you passed to `encode_jwt` as `expires_in`. A cookie that outlives its token is not an
authorization hole (the token still fails validation), but it is the confusing shape: the
browser keeps sending a credential guaranteed to `401`, so every request looks like a server
fault rather than an expired session. If you minted without `expires_in`, the token is bounded
by `decode_jwt`'s `iat + exp_timeout` fallback instead, which defaults to 900 seconds.

One exception: when you re-set a token minted in an *earlier* request — a refresh flow, or a
re-login that reuses a live token — `expires_in` is too long, because `Max-Age` counts from
delivery while `exp` counts from `iat`. Pass what is left, `claims["exp"] - trunc(Int, time())`.

For cookie-authenticated browsers, load the CSRF secret from the environment and add
`CSRFMiddleware` to the global pipeline:

```julia
csrf_secret = get(ENV, "CSRF_SECRET", nothing)
isnothing(csrf_secret) && error("CSRF_SECRET must be set")

serve(app; middleware=[
    SessionMiddleware(store=store),       # must be OUTSIDE CSRFMiddleware
    CSRFMiddleware(csrf_secret),
])
```

The secret must be **at least 32 random bytes**. Generate it once, with
`bytes2hex(Nitro.Crypto.secure_random_bytes(32))`. A shorter one is an `ArgumentError` at
construction, and on every call to `issue_csrf_token!` and `validate_csrf_token`: one token is enough
to guess a short secret offline. So is a run of up to 64 NUL bytes, which HMAC treats as an empty key.

The middleware uses a signed double-submit cookie. Unsafe requests (anything but `GET`, `HEAD`,
`OPTIONS` and `TRACE`) must echo the token in the `X-CSRF-Token` header, in a `_csrf` form field,
or in a `_csrf` JSON body key, or they are refused with `403`. On a route with
[`stream_body = true`](@ref stream-body) only the header counts, because the body is not read yet.

### When a token is issued

A token is bound to a session, so issuing one to a new visitor means storing a session for them.
`CSRFMiddleware` therefore issues a token only when the client will use it:

- **A handler asks for it** with [`csrf_token!(req)`](@ref csrf_token!), to put it in a form or hand it to a single-page
  app. It returns the token, and the middleware sets the matching cookie on the
  response.
- **The session is saved anyway**: the visitor already has one, or this request wrote to it or
  rotated it. The token then costs nothing extra, so the middleware issues it unasked.

Anything else gets no token and no session. That covers health checks, bearer-token API clients,
uptime probes and scanners, and every other cookieless request that never touches the session. So
global placement is safe, even with a database-backed session store: a cookieless `GET`
is not a store write ([#431](https://github.com/PingoLee/Nitro.jl/issues/431)).

This is the model Django (`get_token`), Spring Security 6 (deferred CSRF tokens), Rails and
Phoenix all use. A token is created when something renders it, not on every request.

Issuing a token also **keeps the session it is bound to**. It calls
`keep_session!(req)`, so an anonymous visitor's session is saved and their token still
verifies on the next request.

### Server-rendered forms

Call `csrf_token!` where the form is built, and put the value in a hidden `_csrf` field. It works
on the very first visit: the token exists as soon as the handler asks for it.

```julia
function login_form(req::Request)
    return Res.html("""
        <form method="post" action="/login">
          <input type="hidden" name="_csrf" value="$(csrf_token!(req))">
          <input name="username"> <input name="password" type="password">
          <button>Sign in</button>
        </form>""")
end

urlpatterns(app, "",
    path("/login", login_form, method="GET"),
    path("/login", AuthHandlers.login, method="POST"),
)
```

The token is URL-safe base64 (`A-Z a-z 0-9 - _`), so it is safe to interpolate into HTML as-is.
A client that already holds a valid token gets the same one back, and its cookie is re-sent, so
the cookie's lifetime (`ttl`, seven days by default) starts again from the page that embeds it.

"The same one" means the same token under a **different mask**: `csrf_token!` returns a new
string on every call, and every one of them verifies. That is what keeps the token safe in a page
your proxy compresses. A compressed response that carries a fixed secret next to input the
attacker controls, such as a search term echoed into the page, leaks the secret through its
length, one byte at a time. This is the BREACH attack, and the proxy setups in
[the reverse-proxy guide](reverse_proxy.md) do compress. A value that changes on every response
leaves nothing to leak ([#436](https://github.com/PingoLee/Nitro.jl/issues/436)). It is the same
one-time-pad mask Django, Rails and Spring Security 6 use. So never compare two tokens with `==`:
they are equal only through the middleware.

A handler that rotates the session (a login does) must call `csrf_token!` **after**
`regenerate_session!`. Rotation retires the client's existing token, as Django's `rotate_token`
does: a token taken before the rotation is replaced in the cookie, and the copy in the page stops
working.

### Single-page apps

An SPA shell served by [`spafiles`](@ref) has no handler to call `csrf_token!`. Give the app an
endpoint that does, and call it once at startup:

```julia
csrf(req::Request) = Res.json(Dict("token" => csrf_token!(req)))

urlpatterns(app, "", path("/api/csrf", csrf, method="GET"))
```

```javascript
// Once, when the app boots.
const { token } = await (await fetch("/api/csrf", { credentials: "same-origin" })).json();

// On every mutation.
await fetch("/api/products", {
  method: "POST",
  credentials: "same-origin",
  headers: { "Content-Type": "application/json", "X-CSRF-Token": token },
  body: JSON.stringify({ name: "Lamp" }),
});
```

Fetch the token again in two cases:

- **after a login or a logout.** Both rotate the session, and a token belongs to the session it
  was issued for.
- **on a `403` from a mutation**, then retry the request once. The token in memory can outlive the
  session it is bound to: the session expires, or another tab logs out, while this tab sits idle.

The cookie itself lasts `ttl` seconds after the app last fetched the token: seven days by default,
the same as `SessionMiddleware`'s default `absolute_max_age`, so with default settings it does not
expire before its session. If you raise your session lifetimes, raise `ttl` with them. A longer
`ttl` costs nothing: a token stops verifying when its session ends, whatever its cookie says. The
retry on `403` is what makes the app correct, so keep it either way.

The cookie is readable by JavaScript, so an app can instead read the token from `document.cookie`
before each mutation. The raw token is the part before the first `.`, and the middleware accepts
it as well as the masked one. Masking is about response *bodies*: the cookie is never in one, so
echoing its raw token in a request header reopens nothing.

### Bearer-token API clients

An app often serves a browser UI with a session cookie and an API with bearer tokens from the
same pipeline. The API's clients have no CSRF token and no use for one, so `CSRFMiddleware`
lets an unsafe request through without one when **both** of these hold
([#438](https://github.com/PingoLee/Nitro.jl/issues/438)):

- it carries `Authorization: Bearer <token>` (the scheme in any case), and
- it carries **no `Cookie` header at all**.

CSRF exists because a browser attaches cookies to a cross-site request on its own. It never adds
an `Authorization` header that way: a page on another origin can set one only with `fetch`, after
a CORS preflight your `Cors` middleware would have to allow. A request with a bearer header and
no cookie therefore has nothing a forger could borrow. Django REST Framework draws the same line:
its token and JWT authentication skip CSRF, and only `SessionAuthentication` enforces it.

The middleware does not check the bearer token. It only decides whether a token check is needed;
`BearerAuth` or your handler still has to authenticate the request.

The reasoning assumes a request's authority comes from a credential. A route authorized by
**network position** instead, such as an intranet-only endpoint or an IP allow-list, is the
exception: if your `Cors` lets an untrusted origin send `Authorization` (it must be listed by name;
`allowed_headers = ["*"]` does not cover it), a page in a victim's browser can reach that route
from inside their network. Use `exempt_bearer = false` there.

**Any cookie keeps the check on**, even one `CSRFMiddleware` knows nothing about, such as a load
balancer's affinity cookie. The middleware cannot see your session or auth cookie names, and a
request with both a bearer header and a session cookie is exactly what a page that won a
permissive CORS policy could send. An API client that also carries cookies must send a token, or
go through routes without the session and CSRF layers.

To check bearer-only requests anyway, opt out:

```julia
CSRFMiddleware(csrf_secret; exempt_bearer = false)
```

#### Or keep the API out of the session altogether

The exemption lets one global pipeline serve both clients. The structural alternative is to put
`SessionMiddleware` and `CSRFMiddleware` on the browser routes only, as **group middleware**
([#439](https://github.com/PingoLee/Nitro.jl/issues/439)):

```julia
browser = include_routes("", [
    path("/login", login_form, method="GET"),
    path("/login", AuthHandlers.login, method="POST"),
    path("/api/csrf", csrf, method="GET"),          # the SPA's token endpoint is a browser route
]; middleware=[SessionMiddleware(store=store), CSRFMiddleware(csrf_secret)])

api = include_routes("/api/v1", api_routes; middleware=[BearerAuth(validator)])

urlpatterns(app, "", vcat(browser, api))
```

The API then never touches the session store, cookies or not. **Every route that renders a form
or hands out a token has to be in the browser group**: a token comes from the same
`CSRFMiddleware` that checks it. Group middleware also skips requests that match no route, which
is harmless here, since a `404` has no form to protect. See
[Group middleware](bigger_applications.md#Group-middleware).

### Placement and binding

**`SessionMiddleware` must sit outside `CSRFMiddleware`.** The token's signature covers the
session id as well as the random token value, so a token minted for one visitor does not
validate for another. That binding is the session id (`getsessionid(req)`), which only exists
once `SessionMiddleware` has run. With no session available Nitro **fails closed**: it issues
no token and rejects every unsafe request with `403`, after logging a warning naming this
ordering rule. It does not silently fall back to an unbound token.

The cookie is named `__Host-csrf_token` by default. The `__Host-` prefix is what stops a sibling
subdomain from overwriting it — without it, an attacker who can write cookies for your domain can
plant their own validly-signed token as the victim's. Browsers only accept the prefix on a
`Secure`, `Path=/`, `Domain`-less cookie, so `CSRFMiddleware` throws an `ArgumentError` at
construction if the config would violate that, rather than letting the browser discard the cookie
in silence. If you need `secure=false` in development (see
[when that is](cookies/sessions.md#Plain-HTTP-in-development)), pass a plain name too:

```julia
CSRFMiddleware(csrf_secret;
    cookie_name = "csrf_token",
    config = Nitro.CookieConfig(httponly=false, secure=false, samesite="Lax", path="/"))
```

Because the cookie is deliberately readable by JavaScript, only the *HMAC* of the session id
travels in it — never the session id itself.

A session rotation invalidates the token bound to the old session, so the middleware re-issues
whenever the presented cookie would not verify under the current session. A handler that calls
`regenerate_session!` gets a fresh, usable CSRF cookie in the same response. To put that token in
the response body too, call `csrf_token!` after the rotation.

`SessionMiddleware`'s own `rotate_on_auth` is the awkward case: it rotates *after* `CSRFMiddleware`
has returned, so the login response cannot carry the replacement and the client's token is orphaned
the moment it lands. The next mutation is therefore refused, but that `403` carries a fresh, valid
token in its cookie, so the client refetches the token (or reads the cookie) and retries once. Without that, an SPA that only ever issues unsafe
requests after login would never see a safe response and would stay locked out.

That re-issue gives nothing away: the token is bound to the *requester's own* session and travels
in the *requester's own* response, so it is exactly what a `GET` would have handed them. What keeps
it from being used to churn someone else's token is the cookie configuration — `__Host-` means an
attacker cannot plant a CSRF cookie in a victim's browser, and `SameSite=Lax` means a cross-site
unsafe request does not carry the CSRF cookie at all, so the request is refused with no token
attached. If you opt out of **both** (an unprefixed `cookie_name` *and* `samesite="None"`, which a
cross-origin SPA needs), an attacker with a cookie-write position on a sibling origin can force a
victim's CSRF token to rotate — a nuisance rather than a bypass, but weigh it before opting out.

### Tokenless protection: `CrossOriginProtection`

Every current browser sends `Sec-Fetch-Site` on every request to an HTTPS (or localhost) URL, and
no page can set or remove it. A server that refuses unsafe requests marked `cross-site` therefore
has CSRF protection without a token, a cookie or a session. [`CrossOriginProtection`](@ref) is that check
([#437](https://github.com/PingoLee/Nitro.jl/issues/437)), modelled check for check on Go 1.25's
`net/http.CrossOriginProtection`:

```julia
serve(app; middleware=[
    CrossOriginProtection(trusted_origins=["https://app.example.com"]),
    SessionMiddleware(store=store),
])
```

For an unsafe request it passes:

1. a `Sec-Fetch-Site` of `same-origin` or `none` (a typed URL or a bookmark). `cross-site` and
   `same-site` are refused with `403`;
2. with no `Sec-Fetch-Site` (an older browser, or any browser on a plain-HTTP site other than localhost), an `Origin`
   whose host and port equal the `Host` header;
3. a request with neither header, which no browser sends, so it carries no cookie a browser
   attached on its own;
4. an `Origin` in `trusted_origins`, or a path in `exempt_paths` (a third-party webhook), even when
   steps 1 and 2 refused it.

Nothing is minted, so there is no token endpoint for a single-page app to call, no hidden field in
a form, and no `403`-and-retry when a session rotates. The trade is coverage: a browser too old to
send either header is let through. Go makes the same call, and so does this middleware.

It composes with `CSRFMiddleware`. Use both for defence in depth, or use `CrossOriginProtection`
alone and drop the tokens. Unlike `CSRFMiddleware`, it does not need a session, so it can sit
anywhere in the pipeline, including outside `SessionMiddleware`.

`same-site` is refused on purpose: `https://evil.example.com` is same-site with
`https://shop.example.com`, and a sibling subdomain you do not control is a common attacker
foothold. List a sibling you trust in `trusted_origins`. Behind a reverse proxy, forward the public
`Host`; see [Behind a Reverse Proxy](reverse_proxy.md). The design record is
`docs/design/cross-origin-protection.md`.
