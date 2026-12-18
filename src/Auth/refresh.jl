# ── Refresh-token lifecycle (#231) ──────────────────────────────────────────────────────────
#
# The opt-in that #7's scope decision left on the table. `Nitro.Auth` stays the resource-server
# half: it never mints an ACCESS token here (the app signs `RefreshRotation.access_claims` with
# `encode_jwt`, as #7 decided). What this file adds is the server-side state a stateless verifier
# cannot have: a store holding each family's current token (its `jti`), rotation (a new refresh
# token per use), and reuse detection (a rotated-away token coming back revokes its whole family).
#
# Prior art, and where each rule comes from:
#   * RFC 6749 §6 -- the refresh grant itself; the server MAY issue a new refresh token and then
#     MUST be able to revoke the old one.
#   * RFC 9700 (OAuth 2.0 Security BCP) §4.14.2 -- rotation with reuse detection: "If a refresh
#     token is compromised and subsequently used by both the attacker and the legitimate client,
#     one of them will present an invalidated refresh token, which will inform the authorization
#     server of the breach", which then revokes the active refresh token, i.e. the family.
#   * Auth0's "refresh token rotation with automatic reuse detection" -- the same family rule,
#     including that two concurrent uses of one token ARE a reuse. Auth0 offers a leeway interval
#     on top; Nitro does not (#902): a leeway accepts a rotated-away token for a while, which is the
#     window in which a thief racing the client gets a pass, and Auth0's shape forks the family into
#     two live tokens. The client makes its refreshes single-flight instead. Auth0's absolute
#     lifetime (30 days by default) is Nitro's `max_age` (#902).
#   * Spring Authorization Server's `OAuth2AuthorizationService` -- removal by principal, which is
#     `revoke_refresh_subject` here (#902): delete the subject's families, so their tokens read as
#     unknown, rather than keep a per-subject "not before" epoch the consume would have to check.
#   * Spring Authorization Server -- where Spring puts this, apart from Spring Security's verifier.
#     Same split here: `decode_jwt` verifies, this file keeps state.
#
# Policy lives HERE; the store is data access only (`AbstractRefreshTokenStore`, src/types.jl).
#
# Nothing in this file logs. No message, exception field or `show` carries a token, a jti, a family
# id or a secret: the refusals are `RefreshTokenError(reason)`, a closed set of symbols.

"""
The `max_tokens` a [`MemoryRefreshTokenStore`](@ref) is built with when none is given, sized like
`MemoryStore`'s `max_sessions`.
"""
const DEFAULT_MAX_REFRESH_TOKENS = 100_000

"""
The refresh-token lifetime `issue_refresh_token` and `rotate_refresh_token` use when no `ttl` is
given: 14 days, in seconds. Each rotation issues a token with a fresh `ttl`, so this is the
**inactivity** bound: a client that refreshes at least this often stays signed in.
"""
const DEFAULT_REFRESH_TTL_SECONDS = 14 * 24 * 60 * 60

"""
The absolute lifetime of a refresh-token family when `issue_refresh_token` and `rotate_refresh_token`
are given no `max_age`: 30 days, in seconds, Auth0's default for rotating tokens (#902). However
often a client refreshes, its family ends this long after sign-in, and the user signs in again.
`max_age = nothing` opts out: the family then lives as long as it keeps refreshing.
"""
const DEFAULT_REFRESH_MAX_AGE_SECONDS = 30 * 86_400

# The claims rotation owns. An app's own claims may not set them: a caller-chosen `fam` would let a
# token speak for another sign-in's family, a caller-chosen `jti` would collide with a current
# token, a caller-chosen `token_use` would mint a refresh token that reads as an access token, and a
# caller-chosen `fam_exp` would move the family's absolute deadline (#902).
const _REFRESH_RESERVED_CLAIMS = ("jti", "fam", "sub", "token_use", "iat", "exp", "nbf", "fam_exp")
const _REFRESH_REQUIRED_CLAIMS = ["jti", "fam", "sub", "token_use"]

# 128 random bits, base64url (22 characters): a jti or a family id. Unguessable, so a family id the
# store hands back carries no ordering or count.
_refresh_id() = base64url_encode(secure_random_bytes(16))

# ── The in-memory store ─────────────────────────────────────────────────────────────────────

# One live family: its current token (or `nothing` between a rotation's consume and its record),
# that token's subject and expiry, and `lives_until`, the latest expiry of ANY token the family was
# given. An old token must keep reading as a reuse until it has expired, so the row lives that long
# even if a later token was issued with a shorter `ttl`. There is no `revoked` flag: revoking
# DELETES the row, and a family the store does not know reads as `:unknown` on every path.
struct _Family
    current::Nullable{String}
    subject::String
    expires_at::Int
    lives_until::Int
end

"""
    MemoryRefreshTokenStore(; max_tokens = 100_000)

An in-process [`AbstractRefreshTokenStore`](@ref): the store to pass to `issue_refresh_token` and
`rotate_refresh_token` when one process holds every refresh token.

**For development or a single process.** Tokens live in this process only, so a restart signs
every client out, and a second process cannot see the first's tokens. Behind more than one
process, use a persistent store.

**One row per family, at most `max_tokens` families**: roughly your concurrent sign-ins. A
rotation rewrites its family's row and never adds one, and a revocation (a logout, a detected
reuse) removes it. So the bound counts sign-ins, never refreshes. Reuse detection lasts as long as
a family lives, however many refreshes other clients make. Once full, a new sign-in evicts the
least recently used family, and the store logs one warning the first time that happens. Eviction
**fails closed**: every token of an evicted family is refused as `:unknown`, the attacker's copy
included, and that family's reuse-detection evidence goes with it. Run a
[`RefreshTokenPruner`](@ref), which removes expired families before the bound has to, and
rate-limit the route that signs users in: it is the only one that adds a row, so it is where one
client could fill the table and push every other sign-in out.

One `ReentrantLock` guards the table. `consume_refresh_token!` holds it for the check and the
clear, which is the compare-and-swap rotation depends on.

A subject index (subject to its family ids) serves `revoke_refresh_subject!`. Every path that adds
or removes a family keeps it in step under the same lock, eviction included, so it never holds a
family the table does not, and `max_tokens` bounds it too.
"""
struct MemoryRefreshTokenStore <: AbstractRefreshTokenStore
    families::BoundedLRU{String, _Family, typeof(_count_one)}
    # Subject => the ids of its live families. An entry with no family left is removed.
    subjects::Dict{String, Set{String}}
    lock::ReentrantLock
    max_tokens::Int
    warned_full::Threads.Atomic{Bool}

    function MemoryRefreshTokenStore(; max_tokens::Integer = DEFAULT_MAX_REFRESH_TOKENS)
        max_tokens > 0 || throw(ArgumentError(
            "MemoryRefreshTokenStore: max_tokens must be positive, got $max_tokens"))
        n = Int(max_tokens)
        return new(BoundedLRU{String, _Family}(n), Dict{String, Set{String}}(), ReentrantLock(), n,
                   Threads.Atomic{Bool}(false))
    end
end

# The capacity only: the table holds family ids and jtis, and a count read without the lock would
# be a race for no benefit.
Base.show(io::IO, store::MemoryRefreshTokenStore) =
    print(io, "MemoryRefreshTokenStore(max_tokens = ", store.max_tokens, ")")

# Once per store, as `MemoryStore` warns for sessions: at capacity EVERY new sign-in evicts a
# family, and a warning per eviction would be a second flood riding on the first. The bound is the
# only value it names -- never a subject, a family id or a jti.
function _warn_refresh_store_full(store::MemoryRefreshTokenStore)
    Threads.atomic_xchg!(store.warned_full, true) && return nothing
    @warn "MemoryRefreshTokenStore is full: each new sign-in now evicts the least recently used " *
          "family, whose tokens are then refused. Raise `max_tokens`, rate-limit the sign-in " *
          "route, run a `RefreshTokenPruner`, or use a persistent store." max_tokens = store.max_tokens
    return nothing
end

# The subject index, under `store.lock`. `_drop_family!` removes a row and its index entry together;
# every removal goes through it, so the two cannot drift apart.
function _index_family!(store::MemoryRefreshTokenStore, subject::String, family::String)::Nothing
    push!(get!(Set{String}, store.subjects, subject), family)
    return nothing
end

function _unindex_family!(store::MemoryRefreshTokenStore, subject::String, family::String)::Nothing
    families = get(store.subjects, subject, nothing)
    families === nothing && return nothing
    delete!(families, family)
    isempty(families) && delete!(store.subjects, subject)
    return nothing
end

function _drop_family!(store::MemoryRefreshTokenStore, family::String, subject::String)::Nothing
    delete!(store.families, family)
    _unindex_family!(store, subject, family)
    return nothing
end

function record_refresh_token!(store::MemoryRefreshTokenStore, record::RefreshTokenRecord;
                               new_family::Bool)
    # Only a new family adds a row, so only it can evict one: decided inside the lock, warned
    # outside it.
    stored, evicted = lock(store.lock) do
        state = get(store.families, record.family, nothing)
        if new_family
            state === nothing || return (false, false)
            evicts = length(store.families) >= store.max_tokens
            # Evict here, not inside the `BoundedLRU`: it would drop the least recent row without
            # saying which, and the subject index would keep that family for ever (#902).
            if evicts
                oldest = lru_oldest(store.families)
                oldest === nothing || _drop_family!(store, oldest.first, oldest.second.subject)
            end
            store.families[record.family] =
                _Family(record.jti, record.subject, record.expires_at, record.expires_at)
            _index_family!(store, record.subject, record.family)
            return (true, evicts)
        else
            # Only the rotation that consumed the current token may record its successor: the row
            # must be present (not revoked, which deletes it) with no current token. A family
            # revoked between this rotation's consume and now refuses here, so a concurrent reuse
            # cannot be outrun. A family never changes subject.
            (state === nothing || state.current !== nothing || state.subject != record.subject) &&
                return (false, false)
            # Same family, same subject: the index already holds it.
            store.families[record.family] = _Family(record.jti, record.subject, record.expires_at,
                                                    max(state.lives_until, record.expires_at))
            return (true, false)
        end
    end
    evicted && _warn_refresh_store_full(store)
    return stored
end

function consume_refresh_token!(store::MemoryRefreshTokenStore, family::String, jti::String;
                                at::Int = _current_timestamp())
    return lock(store.lock) do
        state = get(store.families, family, nothing)
        state === nothing && return RefreshTokenMiss(:unknown)
        # Not the current token -- including while a rotation holds the row between its consume
        # and its record: it was rotated away already, so this is its second presentation.
        current = state.current
        (current === nothing || current != jti) && return RefreshTokenMiss(:reused)
        state.expires_at <= at && return RefreshTokenMiss(:expired)
        # The check above and this clear are one lock hold: the CAS.
        store.families[family] = _Family(nothing, state.subject, state.expires_at, state.lives_until)
        return RefreshTokenRecord(current, family, state.subject, state.expires_at)
    end
end

function revoke_refresh_family!(store::MemoryRefreshTokenStore, family::String)
    # Revoking is deleting: a family the store does not know reads as `:unknown` on every path, and
    # a random 128-bit family id is never issued twice, so nothing can bring it back. Idempotent.
    lock(store.lock) do
        state = get(store.families, family, nothing)
        state === nothing || _drop_family!(store, family, state.subject)
        return nothing
    end
    return nothing
end

function revoke_refresh_subject!(store::MemoryRefreshTokenStore, subject::String)::Int
    # Deleting each family, as `revoke_refresh_family!` does: a rotation between its consume and its
    # record then finds no row and is refused (`:revoked`), and the subject's tokens read `:unknown`.
    return lock(store.lock) do
        families = pop!(store.subjects, subject, nothing)
        families === nothing && return 0
        removed = 0
        for family in families
            haskey(store.families, family) || continue
            delete!(store.families, family)
            removed += 1
        end
        return removed
    end
end

function prune_refresh_tokens!(store::MemoryRefreshTokenStore; at::Int = _current_timestamp())
    lock(store.lock) do
        # Collect first, delete after: a `BoundedLRU`'s iteration throws on mutation (#850), as in
        # `cleanup_expired_sessions!(::MemoryStore)`. Iterating does not refresh recency.
        dead = Pair{String, String}[]
        for (family, state) in store.families
            state.lives_until <= at && push!(dead, family => state.subject)
        end
        for (family, subject) in dead
            _drop_family!(store, family, subject)
        end
        return nothing
    end
    return nothing
end

"""
    RefreshTokenPruner(store::AbstractRefreshTokenStore; interval::Period = Minute(10))

A `LifecycleMiddleware` that calls `prune_refresh_tokens!(store)` every `interval` and does nothing
else to the request. It is the same background-janitor discipline `SessionPruner` uses.

```julia
refresh_store = MemoryRefreshTokenStore()
serve(app; middleware = [RefreshTokenPruner(refresh_store)])
```

Expired tokens are refused whether or not anything prunes. Pruning keeps the store's bound for
live tokens, so expired ones are not what pushes a live one out. The janitor starts on `serve()`
and stops on `terminate()`, and its hooks are idempotent across a restart.
"""
function RefreshTokenPruner(store::AbstractRefreshTokenStore; interval::Period = Minute(10))
    on_startup, on_shutdown = _janitor(() -> prune_refresh_tokens!(store; at = _current_timestamp()),
                                       interval, "RefreshTokenPruner", "refresh-token prune",
                                       "interval")
    return LifecycleMiddleware(;
        middleware = handle -> (req -> handle(req)),
        on_startup = on_startup,
        on_shutdown = on_shutdown)
end

# ── Issuing and rotating ────────────────────────────────────────────────────────────────────

"""
    RefreshRotation(access_claims::Dict{String,Any}, refresh_token::String)

What [`rotate_refresh_token`](@ref) returns:

- `access_claims`: the claims for the new **access** token, which the application signs itself:
  `encode_jwt(rotation.access_claims, access_secret; expires_in = 900)`. They are the app claims
  given at sign-in, plus `sub` and `token_use = "access"`.
- `refresh_token`: the next refresh token in the same family. Send it to the client in place of
  the one it presented, which is now spent.

Its `show` redacts the token.
"""
struct RefreshRotation
    access_claims::Dict{String, Any}
    refresh_token::String
end

Base.show(io::IO, r::RefreshRotation) =
    print(io, "RefreshRotation(", length(r.access_claims), " access claims, <redacted refresh token>)")

# The claims an app attached at sign-in, without the ones rotation owns. Carried into each next
# refresh token and into the access claims.
function _app_claims(claims::AbstractDict)::Dict{String, Any}
    out = Dict{String, Any}()
    for (key, value) in pairs(claims)
        name = string(key)
        name in _REFRESH_RESERVED_CLAIMS && continue
        out[name] = value
    end
    return out
end

# Sign one refresh token and build the record that matches it, from ONE clock read.
#
# The family's absolute deadline (#902) is `fam_exp` when the presented token carried one, else
# `now + max_age` (a sign-in, or a token minted before `fam_exp` existed), else none. It is signed
# into the token, and the token's `exp` is capped at it, so the `exp` check every verifier and store
# already makes enforces it. A family past its deadline is refused here, before anything touches
# the store: a token born expired is never signed.
function _mint_refresh(subject::String, family::String, ttl::Int, app_claims::Dict{String, Any},
                       secret, fam_exp::Nullable{Int},
                       max_age::Nullable{Int})::Tuple{String, RefreshTokenRecord}
    now = _current_timestamp()
    deadline = fam_exp !== nothing ? fam_exp : max_age === nothing ? nothing : now + max_age
    exp = deadline === nothing ? now + ttl : min(now + ttl, deadline)
    exp > now || throw(RefreshTokenError(:expired))
    jti = _refresh_id()
    payload = copy(app_claims)
    payload["sub"] = subject
    payload["jti"] = jti
    payload["fam"] = family
    payload["token_use"] = "refresh"
    payload["iat"] = now
    payload["exp"] = exp
    deadline === nothing || (payload["fam_exp"] = deadline)
    token = encode_jwt(payload, secret)
    return (token, RefreshTokenRecord(jti, family, subject, exp))
end

function _check_ttl(ttl::Integer)::Int
    ttl > 0 || throw(ArgumentError("refresh-token ttl must be a positive number of seconds, got $ttl"))
    return Int(ttl)
end

_check_max_age(::Nothing)::Nothing = nothing
function _check_max_age(max_age::Integer)::Int
    max_age > 0 || throw(ArgumentError(
        "refresh-token max_age must be a positive number of seconds or `nothing`, got $max_age"))
    return Int(max_age)
end

"""
    issue_refresh_token(store, subject; secret, ttl = 14 days, max_age = 30 days, claims = Dict()) -> String

Mint the first refresh token of a new family for `subject` (at sign-in), record it in `store`, and
return the signed token.

The token is a JWT signed with `secret` (anything `encode_jwt` accepts) carrying `sub`, a fresh
random `jti`, its family id `fam`, `token_use = "refresh"`, `iat`, `exp = iat + ttl`, the family's
absolute deadline `fam_exp = iat + max_age` (with `exp` capped at it) and the app's own `claims`.
Those
claims are carried into every rotated token **and** into `RefreshRotation.access_claims`, so pass
only claims meant for both. An `iss` or `aud` here is checked by `rotate_refresh_token(...; issuer,
audience)` and then lands in the access claims too. Setting `jti`, `fam`, `sub`, `token_use`, `iat`,
`exp`, `nbf` or `fam_exp` through `claims` is an `ArgumentError`.

**`ttl` and `max_age` are two different bounds.** `ttl` (14 days by default) is how long one token
lives, so a client that refreshes at least that often stays signed in. `max_age` (30 days by
default, `Nitro.Auth.DEFAULT_REFRESH_MAX_AGE_SECONDS`) is how long the whole family lives, however
often it refreshes: every rotated token carries the same `fam_exp`, and none outlives it. After it,
the user signs in again. A `max_age` shorter than `ttl` caps the first token too. `max_age =
nothing` opts out, and the family then lives as long as it keeps refreshing: pass it to
`rotate_refresh_token` as well, since a token without `fam_exp` reads there like one minted before
Nitro signed it, which a rotation with the default `max_age` gives a deadline.

Each call starts a new family under a fresh random id: one family per sign-in. Rotation never
starts one. The id is signed into every token of the family (`fam`), which is what lets any old
token that comes back be recognized as a reuse. There is deliberately no way to choose it. A
caller-chosen id (a device id, say) could recreate a revoked family, which would bring its old
tokens back to life.

**Use a separate `secret` from your access tokens.** Then an access-token validator refuses a
refresh token by its signature. With a shared secret, `jwt_validator` still refuses any token whose
`token_use` is `"refresh"`, so `BearerAuth` never authenticates one, and
`claim_required("token_use", "access")` on ordinary routes is defence in depth.

```julia
refresh_store = MemoryRefreshTokenStore()
token = issue_refresh_token(refresh_store, string(driver.id); secret = REFRESH_SECRET,
                            claims = Dict("role" => driver.role))
```
"""
function issue_refresh_token(store::AbstractRefreshTokenStore, subject::AbstractString; secret,
                             ttl::Integer = DEFAULT_REFRESH_TTL_SECONDS,
                             max_age::Union{Nothing, Integer} = DEFAULT_REFRESH_MAX_AGE_SECONDS,
                             claims::AbstractDict = Dict{String, Any}())::String
    isempty(subject) && throw(ArgumentError("issue_refresh_token: subject must be non-empty"))
    seconds = _check_ttl(ttl)
    lifetime = _check_max_age(max_age)
    app_claims = Dict{String, Any}()
    for (key, value) in pairs(claims)
        name = string(key)
        name in _REFRESH_RESERVED_CLAIMS && throw(ArgumentError(
            "issue_refresh_token: `$name` is set by rotation and cannot be passed in `claims`"))
        app_claims[name] = value
    end
    token, record = _mint_refresh(String(subject), _refresh_id(), seconds, app_claims, secret, nothing,
                                  lifetime)
    # A fresh 128-bit family id is never already held, so `false` means a store that broke its
    # contract, not a collision.
    record_refresh_token!(store, record; new_family = true) || throw(ArgumentError(
        "issue_refresh_token: the store refused a new family; check its record_refresh_token! method"))
    return token
end

# Verify a presented refresh token: signature and time bounds through `decode_jwt`, then the
# claims rotation needs. Every refusal is `:invalid`, and the `AuthError`'s message is not kept:
# "expired" against "bad signature" is not a client's to learn (the same choice `BearerAuth` makes).
# Returns `(claims, family, jti, subject, fam_exp)`, where `fam_exp` is `nothing` for a token minted
# before #902 (no absolute deadline signed into it).
function _verify_refresh(token::AbstractString, secret, issuer,
                         audience)::Tuple{Dict{String, Any}, String, String, String, Nullable{Int}}
    claims = try
        decode_jwt(token, secret; issuer = issuer, audience = audience, require_exp = true,
                   required_claims = _REFRESH_REQUIRED_CLAIMS)
    catch e
        e isa AuthError || rethrow()
        throw(RefreshTokenError(:invalid))
    end
    claims isa Dict{String, Any} || throw(RefreshTokenError(:invalid))
    token_use = get(claims, "token_use", nothing)
    (token_use isa String && token_use == "refresh") || throw(RefreshTokenError(:invalid))
    family = get(claims, "fam", nothing)
    (family isa String && !isempty(family)) || throw(RefreshTokenError(:invalid))
    jti = get(claims, "jti", nothing)
    (jti isa String && !isempty(jti)) || throw(RefreshTokenError(:invalid))
    subject = get(claims, "sub", nothing)
    (subject isa String && !isempty(subject)) || throw(RefreshTokenError(:invalid))
    # Absent on a token minted before #902; present, it must be a whole number of seconds that fits
    # an `Int` (a `Bool` is an `Integer` in Julia, and is not one; a parsed `BigInt` would make
    # `Int(raw)` throw past this function's refusals).
    raw = get(claims, "fam_exp", nothing)
    fam_exp = if raw === nothing
        nothing
    elseif raw isa Integer && !(raw isa Bool) && typemin(Int) <= raw <= typemax(Int)
        Int(raw)
    else
        throw(RefreshTokenError(:invalid))
    end
    return (claims, family, jti, subject, fam_exp)
end

# A store's answer to `consume_refresh_token!` as a record, or the refusal it means. The one place
# the family rule lives: `:reused` revokes the family BEFORE the error leaves, so by the time the
# caller sees it, the legitimate client's current token is dead too (RFC 9700 §4.14.2). The family
# is the token's own signed `fam`, so no store answer can leave it out.
function _admit(store::AbstractRefreshTokenStore, outcome, family::String,
                subject::String)::RefreshTokenRecord
    if outcome isa RefreshTokenMiss
        outcome.reason === :reused && revoke_refresh_family!(store, family)
        throw(RefreshTokenError(outcome.reason))
    end
    outcome isa RefreshTokenRecord || throw(ArgumentError(
        "consume_refresh_token! must return a RefreshTokenRecord or a RefreshTokenMiss, got a $(typeof(outcome))"))
    # The signed `sub` and the stored subject must agree. A token that verified, names a live
    # family and its CURRENT jti, and carries another `sub` was signed by someone holding the
    # secret who also knows that family's current token: positive evidence of compromise, not a
    # client mistake. The consume above has already taken the current token, so leaving the family
    # half-rotated would only defer the revocation to the victim's next refresh. Revoke it now.
    if outcome.subject != subject || outcome.family != family
        revoke_refresh_family!(store, family)
        outcome.family == family || revoke_refresh_family!(store, outcome.family)
        throw(RefreshTokenError(:invalid))
    end
    return outcome
end

"""
    rotate_refresh_token(store, token; secret, ttl = 14 days, max_age = 30 days, issuer = nothing, audience = nothing) -> RefreshRotation

Spend the refresh `token` and issue the next one in its family. This is the body of a refresh
endpoint.

1. Verifies `token` with `decode_jwt` (signature, `exp` required, `issuer`/`audience` when given),
   and requires `token_use = "refresh"`, a `jti`, a `fam` and a `sub`.
2. Signs the next token in the same family, valid for `ttl` seconds from now but never past the
   family's absolute deadline, the `fam_exp` the presented token carries (see
   `issue_refresh_token`'s `max_age`). A family already past it is refused as `:expired`. This comes
   before the store is touched, so a signing failure leaves the presented token current and the
   client can retry.
3. Consumes the presented token in `store`, atomically: it must be its family's current token.
   Exactly one of any number of concurrent rotations of one token gets past this point.
4. Records the next token as the family's current one.
5. Returns a [`RefreshRotation`](@ref): the access claims for the application to sign with
   `encode_jwt`, and the new refresh token. This function never mints an access token.

A refusal throws [`RefreshTokenError`](@ref)`(reason)`. **A token that is not its family's current
one revokes the whole family** (`:reused`): it was rotated away already, so two parties hold the
lineage. The attacker's copy and the legitimate client's current token both stop working, and the
user signs in again. This holds for as long as the family lives, however long ago the old token
was rotated away. It includes a client that sends one token twice at once, for example from two
tabs, so a client must serialize its refreshes: one refresh in flight at a time, and every caller
that needs a new access token meanwhile awaits that one. There is deliberately no leeway interval
(#902): accepting a rotated-away token for a while is the window in which a thief racing the client
gets a pass.

`max_age` matters only for a token minted before Nitro signed `fam_exp` into refresh tokens (#902).
Such a token is accepted, so an upgrade signs nobody out, and its successor gets `fam_exp = now +
max_age`: the absolute lifetime starts counting at that first rotation. With `max_age = nothing` the
successor carries none either. A token that carries `fam_exp` keeps its own, whatever `max_age` is
passed here.

The claims handed back are the ones given at sign-in. Re-check the subject before you sign them,
because a disabled or demoted account should not get a fresh access token with yesterday's role:

```julia
function refresh(req, body::Json{RefreshRequest})
    rotation = rotate_refresh_token(refresh_store, body.payload.refresh_token; secret = REFRESH_SECRET)
    driver = find_driver(rotation.access_claims["sub"])
    (driver === nothing || !driver.active) && return Res.status(401)
    claims = merge(rotation.access_claims, Dict("role" => driver.role))   # the current role
    access = encode_jwt(claims, ACCESS_SECRET; expires_in = 900)
    return Res.json(Dict("access_token" => access, "refresh_token" => rotation.refresh_token))
end
```

Uncaught, a `RefreshTokenError` is a fixed `401`.
"""
function rotate_refresh_token(store::AbstractRefreshTokenStore, token::AbstractString; secret,
                              ttl::Integer = DEFAULT_REFRESH_TTL_SECONDS,
                              max_age::Union{Nothing, Integer} = DEFAULT_REFRESH_MAX_AGE_SECONDS,
                              issuer = nothing, audience = nothing)::RefreshRotation
    seconds = _check_ttl(ttl)
    lifetime = _check_max_age(max_age)
    claims, family, jti, subject, fam_exp = _verify_refresh(token, secret, issuer, audience)
    app_claims = _app_claims(claims)
    # Mint the successor BEFORE the consume. Signing can throw (a keyset whose scoped signing key
    # refuses the payload), and a throw after the consume would leave the family with no current
    # token: the client's legitimate retry would then read as a reuse and revoke it. The
    # successor needs nothing the store returns: its family is the signed `fam`, which `_admit`
    # checks against the store's record. So only the record step follows the consume.
    # The family keeps the deadline it was given; only a token from before #902 gets one now.
    next, next_record = _mint_refresh(subject, family, seconds, app_claims, secret, fam_exp,
                                      fam_exp === nothing ? lifetime : nothing)
    _admit(store, consume_refresh_token!(store, family, jti; at = _current_timestamp()),
           family, subject)
    # `false` means the family was revoked between our consume and now -- a concurrent reuse or a
    # logout. The new token is not stored, so it is refused if it is ever presented.
    record_refresh_token!(store, next_record; new_family = false) ||
        throw(RefreshTokenError(:revoked))
    access_claims = app_claims
    access_claims["sub"] = subject
    access_claims["token_use"] = "access"
    return RefreshRotation(access_claims, next)
end

"""
    revoke_refresh_token(store, token; secret, issuer = nothing, audience = nothing) -> Nothing

Sign-out: verify the refresh `token` and revoke its whole family (its signed `fam`), so neither it
nor any token rotated from it can be used again. Revoking one token and revoking its family are the
same call, because under rotation a family holds at most one live token.

It is idempotent for any token that **verifies**. A token of a family that is already gone, or one
that was rotated away, still signs its family out and returns normally, since holding any token of
the family is enough to end it.

A token that does not verify throws [`RefreshTokenError`](@ref)`(:invalid)`, and that includes one
past its `exp` (beyond `decode_jwt`'s 30-second skew). The verification is the same as
`rotate_refresh_token`'s, deliberately: an expired token's own lineage has nothing live left to end
unless it was rotated away, and a lenient check would let a token that leaked long ago sign a live
family out. So a sign-out endpoint should answer success whatever this throws, as RFC 7009 §2.2
says a revocation endpoint does for an invalid token: the client wanted to be signed out, and
cannot do anything useful with an error.

```julia
function logout(req, body::Json{RefreshRequest})
    try
        revoke_refresh_token(refresh_store, body.payload.refresh_token; secret = REFRESH_SECRET)
    catch e
        e isa RefreshTokenError || rethrow()
    end
    return Res.status(204)
end
```
"""
function revoke_refresh_token(store::AbstractRefreshTokenStore, token::AbstractString; secret,
                              issuer = nothing, audience = nothing)::Nothing
    _, family, _, _, _ = _verify_refresh(token, secret, issuer, audience)
    revoke_refresh_family!(store, family)
    return nothing
end

"""
    revoke_refresh_subject(store, subject) -> Int

Sign `subject` out everywhere: revoke every refresh-token family issued to it, and return how many
there were. Call it after a password reset, an account disable or a demotion, so no client still
holding a refresh token from before can get a new access token. Idempotent: a second call returns
`0`.

Every token of those families is refused from then on as `:unknown`, and a refresh that was under
way when the call landed ends `:revoked` without issuing a token. A sign-in after the call starts a
new family, which is not affected: that is a sign-in after the reset. Access tokens already issued
stay valid until their own `exp`, so keep those short.

```julia
function reset_password(req, body::Json{ResetRequest})
    user = complete_reset!(body.payload)          # the app's own reset
    revoke_refresh_subject(refresh_store, string(user.id))
    return Res.status(204)
end
```

The store does the deletion: [`revoke_refresh_subject!`](@ref), which every
[`AbstractRefreshTokenStore`](@ref) implements.
"""
function revoke_refresh_subject(store::AbstractRefreshTokenStore, subject::AbstractString)::Int
    isempty(subject) && throw(ArgumentError("revoke_refresh_subject: subject must be non-empty"))
    return revoke_refresh_subject!(store, String(subject))::Int
end
