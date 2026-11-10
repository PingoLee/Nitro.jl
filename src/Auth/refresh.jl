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
#     on top; Nitro deliberately does not (#902): a leeway is the window in which an attacker racing
#     the client gets a pass, and Auth0's shape gives a family two live tokens. Clients make their
#     refreshes single-flight instead. Auth0's absolute lifetime is here, as the signed `fam_exp`.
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
The absolute family lifetime `issue_refresh_token` uses when no `max_age` is given: 30 days, in
seconds, Auth0's default for rotating tokens (#902). However often a client refreshes, no token of
the family outlives sign-in plus this; the user then signs in again. `max_age = nothing` opts out.
"""
const DEFAULT_REFRESH_MAX_AGE_SECONDS = 30 * 24 * 60 * 60

# The claims rotation owns. An app's own claims may not set them: a caller-chosen `fam` would let a
# token speak for another sign-in's family, a caller-chosen `jti` would collide with a current
# token, a caller-chosen `token_use` would mint a refresh token that reads as an access token, and a
# caller-chosen `fam_exp` would move the family's absolute deadline (#902).
const _REFRESH_RESERVED_CLAIMS = ("jti", "fam", "fam_exp", "sub", "token_use", "iat", "exp", "nbf")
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

One `ReentrantLock` guards the table and its subject index. `consume_refresh_token!` holds it for
the check and the clear, which is the compare-and-swap rotation depends on, and
`revoke_refresh_subject!` holds it while it removes a subject's families, so no sign-in or rotation
interleaves with that removal.
"""
struct MemoryRefreshTokenStore <: AbstractRefreshTokenStore
    families::BoundedLRU{String, _Family, typeof(_count_one)}
    # subject => the ids of its live families (#902): what `revoke_refresh_subject!` reads. Kept in
    # step, under `lock`, on every path that adds or removes a row -- a new family, a revocation, a
    # prune and an eviction -- and a subject's key goes when its last family does, so the index
    # never holds more families than `families` does.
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

# The subject index's two edits. Called only under `store.lock`.
function _index_add!(store::MemoryRefreshTokenStore, subject::String, family::String)
    push!(get!(Set{String}, store.subjects, subject), family)
    return nothing
end

function _index_drop!(store::MemoryRefreshTokenStore, subject::String, family::String)
    families = get(store.subjects, subject, nothing)
    families === nothing && return nothing
    delete!(families, family)
    isempty(families) && delete!(store.subjects, subject)
    return nothing
end

# Remove one family's row and its index entry. Called only under `store.lock`. `true` when a row
# was there.
function _remove_family!(store::MemoryRefreshTokenStore, family::String)::Bool
    state = get(store.families, family, nothing)
    state === nothing && return false
    delete!(store.families, family)
    _index_drop!(store, state.subject, family)
    return true
end

function record_refresh_token!(store::MemoryRefreshTokenStore, record::RefreshTokenRecord;
                               new_family::Bool)
    # Only a new family adds a row, so only it can evict one: decided inside the lock, warned
    # outside it.
    stored, evicted = lock(store.lock) do
        state = get(store.families, record.family, nothing)
        if new_family
            state === nothing || return (false, false)
            # At capacity the least recently used family goes. Evicted HERE, explicitly, rather
            # than by `BoundedLRU` on the insert below: the map's own eviction would drop a row
            # without its subject-index entry, and the index would then grow without bound
            # (#902). So the insert never finds the map full.
            evicts = length(store.families) >= store.max_tokens
            if evicts
                oldest = _lru_oldest(store.families)
                oldest === nothing || _remove_family!(store, oldest.first)
            end
            store.families[record.family] =
                _Family(record.jti, record.subject, record.expires_at, record.expires_at)
            _index_add!(store, record.subject, record.family)
            return (true, evicts)
        else
            # Only the rotation that consumed the current token may record its successor: the row
            # must be present (not revoked, which deletes it) with no current token. A family
            # revoked between this rotation's consume and now refuses here, so a concurrent reuse
            # cannot be outrun. A family never changes subject.
            (state === nothing || state.current !== nothing || state.subject != record.subject) &&
                return (false, false)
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
    lock(() -> _remove_family!(store, family), store.lock)
    return nothing
end

function revoke_refresh_subject!(store::MemoryRefreshTokenStore, subject::String)
    # One lock hold for the whole subject: a sign-in or a rotation lands wholly before it (and is
    # removed with the rest) or wholly after it. A rotation whose consume landed before and whose
    # record lands after finds its family gone, and `record_refresh_token!` refuses it (#902).
    return lock(store.lock) do
        families = pop!(store.subjects, subject, nothing)
        families === nothing && return 0
        removed = 0
        for family in families
            if haskey(store.families, family)
                delete!(store.families, family)
                removed += 1
            end
        end
        return removed
    end
end

function prune_refresh_tokens!(store::MemoryRefreshTokenStore; at::Int = _current_timestamp())
    lock(store.lock) do
        # Collect first, delete after: a `BoundedLRU`'s iteration throws on mutation (#850), as in
        # `cleanup_expired_sessions!(::MemoryStore)`. Iterating does not refresh recency.
        dead = Tuple{String, String}[]
        for (family, state) in store.families
            state.lives_until <= at && push!(dead, (family, state.subject))
        end
        for (family, subject) in dead
            delete!(store.families, family)
            _index_drop!(store, subject, family)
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

# Sign one refresh token and build the record that matches it, from the caller's ONE clock read
# `now`. `fam_exp` is the family's absolute deadline (#902), or `nothing` for a family issued with
# `max_age = nothing`: when set it is signed into the token and caps its `exp`, so no token of the
# family outlives it, and the record carries the same capped `exp`.
function _mint_refresh(now::Int, subject::String, family::String, ttl::Int,
                       fam_exp::Nullable{Int}, app_claims::Dict{String, Any},
                       secret)::Tuple{String, RefreshTokenRecord}
    exp = fam_exp === nothing ? now + ttl : min(now + ttl, fam_exp)
    jti = _refresh_id()
    payload = copy(app_claims)
    payload["sub"] = subject
    payload["jti"] = jti
    payload["fam"] = family
    fam_exp === nothing || (payload["fam_exp"] = fam_exp)
    payload["token_use"] = "refresh"
    payload["iat"] = now
    payload["exp"] = exp
    token = encode_jwt(payload, secret)
    return (token, RefreshTokenRecord(jti, family, subject, exp))
end

# The largest `ttl` or `max_age` accepted: 100 years. Beyond it `now + seconds` could overflow
# `Int` and wrap negative, minting a token born expired; a caller who writes `typemax(Int)` to
# mean "forever" gets an `ArgumentError` saying so instead (`max_age = nothing` is "forever").
const _MAX_REFRESH_SECONDS = 100 * 366 * 24 * 60 * 60

function _check_ttl(ttl::Integer)::Int
    (ttl isa Bool || !(0 < ttl <= _MAX_REFRESH_SECONDS)) && throw(ArgumentError(
        "refresh-token ttl must be a positive number of seconds, at most $_MAX_REFRESH_SECONDS; got $ttl"))
    return Int(ttl)
end

_check_max_age(::Nothing) = nothing
function _check_max_age(max_age::Integer)::Int
    (max_age isa Bool || !(0 < max_age <= _MAX_REFRESH_SECONDS)) && throw(ArgumentError(
        "refresh-token max_age must be a positive number of seconds, at most " *
        "$_MAX_REFRESH_SECONDS, or `nothing` for no absolute lifetime; got $max_age"))
    return Int(max_age)
end

# The verified token's family deadline: `nothing` when it carries none (issued with
# `max_age = nothing`, or before #902), else the signed `fam_exp`. Rotation wrote it as an integer;
# anything else in a token that verified was signed by someone holding the secret, and is refused
# rather than guessed at. `Bool` is not an `Int`, and an integer JSON could not fit in an `Int` does
# not parse to one.
function _family_deadline(claims::Dict{String, Any})::Nullable{Int}
    haskey(claims, "fam_exp") || return nothing
    fam_exp = claims["fam_exp"]
    fam_exp isa Int || throw(RefreshTokenError(:invalid))
    return fam_exp
end

"""
    issue_refresh_token(store, subject; secret, ttl = 14 days, max_age = 30 days, claims = Dict()) -> String

Mint the first refresh token of a new family for `subject` (at sign-in), record it in `store`, and
return the signed token.

The token is a JWT signed with `secret` (anything `encode_jwt` accepts) carrying `sub`, a fresh
random `jti`, its family id `fam`, the family's absolute deadline `fam_exp = iat + max_age`,
`token_use = "refresh"`, `iat`, `exp = min(iat + ttl, fam_exp)` and the app's own `claims`.

`ttl` and `max_age` are seconds, and bound different things. Each rotation starts a fresh `ttl`, so
`ttl` bounds **inactivity**. `max_age` is fixed here, at sign-in, and every rotated token carries
it, signed, and expires by it, so it bounds the **whole family**: however often the client
refreshes, the user signs in again `max_age` after this call. The default is
`DEFAULT_REFRESH_MAX_AGE_SECONDS` (30 days). `max_age = nothing` issues no `fam_exp`, and the
family then lives for as long as the client keeps refreshing.

The app's `claims` are carried into every rotated token **and** into
`RefreshRotation.access_claims`, so pass only claims meant for both. An `iss` or `aud` here is
checked by `rotate_refresh_token(...; issuer, audience)` and then lands in the access claims too.
Setting `jti`, `fam`, `fam_exp`, `sub`, `token_use`, `iat`, `exp` or `nbf` through `claims` is an
`ArgumentError`.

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
    now = _current_timestamp()
    fam_exp = lifetime === nothing ? nothing : now + lifetime
    token, record = _mint_refresh(now, String(subject), _refresh_id(), seconds, fam_exp, app_claims,
                                  secret)
    # A fresh 128-bit family id is never already held, so `false` means a store that broke its
    # contract, not a collision.
    record_refresh_token!(store, record; new_family = true) || throw(ArgumentError(
        "issue_refresh_token: the store refused a new family; check its record_refresh_token! method"))
    return token
end

# Verify a presented refresh token: signature and time bounds through `decode_jwt`, then the
# claims rotation needs. Every refusal is `:invalid`, and the `AuthError`'s message is not kept:
# "expired" against "bad signature" is not a client's to learn (the same choice `BearerAuth` makes).
# Returns `(claims, family, jti, subject)`.
function _verify_refresh(token::AbstractString, secret, issuer,
                         audience)::Tuple{Dict{String, Any}, String, String, String}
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
    return (claims, family, jti, subject)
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
    rotate_refresh_token(store, token; secret, ttl = 14 days, issuer = nothing, audience = nothing) -> RefreshRotation

Spend the refresh `token` and issue the next one in its family. This is the body of a refresh
endpoint.

1. Verifies `token` with `decode_jwt` (signature, `exp` required, `issuer`/`audience` when given),
   and requires `token_use = "refresh"`, a `jti`, a `fam` and a `sub`.
2. Signs the next token in the same family, valid for `ttl` seconds from now but never past the
   family's absolute deadline: the signed `fam_exp` is copied into it, and its `exp` is
   `min(now + ttl, fam_exp)` (see `issue_refresh_token`'s `max_age`). A token with no `fam_exp`
   rotates with `exp = now + ttl`. This comes before the store is touched, so a signing failure
   leaves the presented token current and the client can retry.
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
tabs, so a client must make its refreshes **single-flight**: one refresh in flight at a time, and
every caller that needs a fresh token meanwhile awaits that same refresh. The tutorial's
*Single-flight refresh* note shows the shape.

A family past its absolute deadline (`fam_exp`) is refused with `:expired` before the store is
touched, so no access claims are handed back after it. That is reachable only inside
`decode_jwt`'s clock skew, since every token of the family already expires by `fam_exp`. A
`fam_exp` that is not an integer is `:invalid`.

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
                              ttl::Integer = DEFAULT_REFRESH_TTL_SECONDS, issuer = nothing,
                              audience = nothing)::RefreshRotation
    seconds = _check_ttl(ttl)
    claims, family, jti, subject = _verify_refresh(token, secret, issuer, audience)
    app_claims = _app_claims(claims)
    # The family's absolute deadline travels in the token, signed, so reading it costs no store
    # round trip ahead of the compare-and-swap (#902). Past it, refuse before minting: a successor
    # would be born expired, and the access claims returned with it would let the app sign a fresh
    # ACCESS token after the family ended. Only `decode_jwt`'s skew lets such a token through.
    fam_exp = _family_deadline(claims)
    now = _current_timestamp()
    fam_exp !== nothing && fam_exp <= now && throw(RefreshTokenError(:expired))
    # Mint the successor BEFORE the consume. Signing can throw (a keyset whose scoped signing key
    # refuses the payload), and a throw after the consume would leave the family with no current
    # token: the client's legitimate retry would then read as a reuse and revoke it. The
    # successor needs nothing the store returns: its family is the signed `fam`, which `_admit`
    # checks against the store's record. So only the record step follows the consume.
    next, next_record = _mint_refresh(now, subject, family, seconds, fam_exp, app_claims, secret)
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
    _, family, _, _ = _verify_refresh(token, secret, issuer, audience)
    revoke_refresh_family!(store, family)
    return nothing
end

"""
    revoke_refresh_subject(store, subject) -> Int

Sign `subject` out everywhere: revoke every refresh-token family issued to it, and return how many
were revoked. Every token of those families, the current ones included, is refused as `:unknown`
from then on, and a rotation already under way ends `:revoked`. Idempotent: a second call returns
`0`.

Call it when the subject's existing sign-ins must end now, not at their next refresh:

- after a **password reset** or a password change, so a thief holding a refresh token loses it too;
- when an account is **disabled** or deleted;
- after a **demotion**, or any change that the claims carried in the family must not outlive.

A sign-in **after** this call starts a new family, and that family survives: it is a sign-in made
after the reset. So call it after the change has been committed, not before. That leaves one
window: a sign-in that checked the **old** password before the reset committed, and records its
family after this call. To close it, have the sign-in re-read the account after
`issue_refresh_token` (a credential version, or the password hash it verified) and, if it moved,
`revoke_refresh_token` the token it just issued and answer `401`.

```julia
function reset_password(req, body::Json{PasswordReset})
    user = apply_password_reset!(body.payload)      # your token check and `make_password`
    revoke_refresh_subject(refresh_store, string(user.id))
    return Res.status(204)
end
```

Access tokens already issued are not covered: they are stateless, and live until their own `exp`.
Keep them short, and keep the refresh handler's re-check of the subject.
"""
function revoke_refresh_subject(store::AbstractRefreshTokenStore, subject::AbstractString)::Int
    isempty(subject) && throw(ArgumentError("revoke_refresh_subject: subject must be non-empty"))
    removed = revoke_refresh_subject!(store, String(subject))
    removed isa Integer || throw(ArgumentError(
        "revoke_refresh_subject! must return the number of families it removed, got a $(typeof(removed))"))
    return Int(removed)
end
