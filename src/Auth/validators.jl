# Whether `validator` takes the request as well (`_takes_request`). Under the JIT it is asked per
# request: the memo exists so a method Revise adds is seen on the next one. A trimmed image cannot
# reflect on a method table (`Base.methods` is a dynamic call) and refuses Revise, so there the
# answer taken when the validator was built, `built`, is the answer (#747).
_validator_takes_request(validator::F, built::Bool) where {F} =
    _trimmed() ? built : _takes_request(validator)

# Build the normalized principal for a verified token. `kid` must already be trusted
# (keyset-resolved) or `nothing`.
#
# Through the field constructor, not `Principal(claims; id, kid, source)`: every input is
# already in the normalized form that keyword constructor would produce -- the claims are the
# `Dict{String, Any}` `_decode_jwt` parsed, `id` and `kid` are `Nullable{String}` -- and its
# keyword call costs two allocations per token for nothing (#456).
function _principal(claims::Dict{String, Any}, kid::Nullable{String}, identity_from::Symbol, identity_claim::String)
    id::Nullable{String} = if identity_from === :kid
        kid
    else
        value = _claim_value(claims, identity_claim, nothing)
        value === nothing ? nothing : _claim_string(value)
    end
    return Principal(id, claims, kid, identity_from)
end

# ── The `warn_claims` observability tier (#134) ───────────────────────────────────
#
# A claim an app EXPECTS and intends to enforce, but cannot enforce yet because legacy
# issuers still omit it. Between `required_claims` (reject) and silence (learn nothing).
# Running that window by simply not asking for the claim means the app finds out who was
# non-compliant from the 401s after it flips `required_claims` -- in production.
#
# What an operator wants is the SET of non-compliant issuers, not a stream of events, so
# the signal is de-duplicated by `(claim, kid, iss)`. `maxlog=` cannot do this: it keys on
# the CALL SITE, not the message (see the note in `src/upgrading.jl`), so `maxlog=1` here
# would report the first offender and then hide every other one forever.
#
# Levels follow the house position set in `src/core/transport.jl`: the once-per-pair alarm
# goes to `@warn`, the per-request detail to `@debug`. An unbounded `@warn` on a path a
# chatty legacy issuer hits every request is a log-flood amplifier.

# `iss` is inside the verified payload, so a key-holder chooses it. Bound what reaches the
# de-dup set and the log; a 1MB `iss` is signed, not trusted.
const _WARN_ISS_MAX = 128
# And bound the set itself, so a high-cardinality `iss` cannot grow it without limit.
const _WARN_SEEN_CAP = 64

# A claim value is `Any` by nature. Unspecialized, the call is static, and `_claim_string` reads
# the value through the closed dispatch over JSON values (docs/design/juliac-trim.md §3.11); the
# return annotation stops an `Any` from reaching `_report_missing_claim!` (#265).
#
# The report is diagnostic, so it must never refuse a token the validator accepted. A trimmed image
# cannot `string` a JSON array or object (`_claim_string` refuses one), so there it reports the
# value's type instead, `"(Vector)"`; the JIT prints the value.
function _warn_iss(@nospecialize(value))::Nullable{String}
    value === nothing && return nothing
    _trimmed() && !(value isa Union{String, Int64, Float64, Bool}) &&
        return string("(", nameof(typeof(value)), ")")
    text = _claim_string(value)
    return length(text) > _WARN_ISS_MAX ? string(first(text, _WARN_ISS_MAX), "…") : text
end

function _report_missing_claim!(seen::Set{NTuple{3, Nullable{String}}}, seen_lock::ReentrantLock,
        claim::String, kid::Nullable{String}, iss::Nullable{String})
    # Every occurrence, for whoever is actually investigating.
    @debug("JWT is missing an expected claim", claim = claim, kid = kid, iss = iss)
    # First sighting of this issuer only. The lock is reached ONLY on a miss, which is a
    # subset of traffic during the rollout window and none of it afterwards -- so there is
    # no steady-state hot-path lock here to stripe (cf. #22, #36).
    key = (claim, kid, iss)
    first_sighting = lock(seen_lock) do
        key in seen && return false
        if length(seen) >= _WARN_SEEN_CAP
            length(seen) == _WARN_SEEN_CAP || return false
            # One more insert, of a sentinel, so this branch fires exactly once.
            push!(seen, (nothing, nothing, nothing))
            @warn("JWT warn_claims reporting is saturated; further offenders are at debug level only",
                  distinct_pairs = _WARN_SEEN_CAP)
            return false
        end
        push!(seen, key)
        return true
    end
    first_sighting && @warn(
        "JWT is missing an expected claim (warn_claims); this will be rejected once it is required",
        claim = claim, kid = kid, iss = iss)
    return nothing
end

# Whether verified `claims` are a refresh token's (#231). A refresh token has no legitimate use at
# a resource route, so `jwt_validator` refuses one whatever guards the route has: with a shared
# secret, a route that forgot `claim_required("token_use", "access")` would otherwise take a
# 14-day refresh token as a bearer. The check is mandatory in the verifier, as AWS Cognito's
# verifiers make `token_use` mandatory; Spring keeps the equivalent in the
# `JwtAuthenticationConverter` that turns a verified JWT into an authentication. A token with no
# `token_use` is not one: apps that never minted the claim are unaffected.
function _is_refresh_token(claims::Dict{String, Any})::Bool
    use = get(claims, "token_use", nothing)
    return use isa String && use == "refresh"
end

# What the `jwt_validator` closure holds: a `JWTKeyset`, or a single secret as a `SecretString`.
# A plain string is wrapped here, because `repr` of a closure prints its captures -- an
# exception holding the middleware chain would print the JWT key in clear (#751, the #307 rule
# `CSRFMiddleware` follows). One method per shape, so the capture is concrete and assigned
# once (#265).
_validator_key(keyset::JWTKeyset) = keyset
_validator_key(keymap::AbstractDict) = JWTKeyset(keymap)
# At construction, which is app startup: an empty string secret -- typically an unset env var
# read with a "" default -- makes every token forged with "" authenticate (#264).
_validator_key(secret::SecretString) = (_check_string_secret(reveal(secret)); secret)
_validator_key(secret::AbstractString) = _validator_key(SecretString(secret))
_validator_key(other) = throw(ArgumentError(
    "jwt_validator: the secret must be $_JWT_SECRET_TYPES, got a $(typeof(other))"))

"""
    jwt_validator(secret_or_keyset; user_validator=nothing, identity_from=:claim,
                  identity_claim="sub", profile=:default, kwargs...)

Build a token-validation function for `BearerAuth`/`CookieAuthMiddleware` that verifies a
JWT and returns the authenticated principal.

Safe by default: every token is signature-verified and time-bounded (`exp`, or `iat` +
`exp_timeout` fallback). Hardening is opt-in on top — never the other way around.

# Token age

- **`exp_timeout` applies only to a token without `exp`.** Such a token is accepted until
  `iat + exp_timeout` (900 seconds by default). A token whose issuer set `exp` lives until that
  `exp`, however far it is: `exp_timeout` does not shorten it.
- **`max_lifetime` is the server-side cap on any token's age**, in seconds, whatever its `exp`
  says. Set, a token older than `max_lifetime` from its `iat` is refused (within `iat_skew`), a
  token without `iat` is refused, and the `exp` check still applies, so the earlier bound wins.
  The default, `nothing`, sets no cap. Anything but a positive `Int` is an `ArgumentError` at
  construction.

Both are [`decode_jwt`](@ref) keywords passed through `kwargs...`. Cap the tokens another service
mints for you, whatever lifetime its issuer chose:

```julia
jwt_validator(keyset; max_lifetime = 300)   # no token older than 5 minutes, whatever its exp
```

**A refresh token is never a bearer credential.** A token whose `token_use` claim is
`"refresh"` (what [`issue_refresh_token`](@ref) mints) is refused, so `BearerAuth` and
`CookieAuthMiddleware` answer it with a `401` on every route. A refresh token has no use at a
resource route: the refresh endpoint verifies it itself, through
[`rotate_refresh_token`](@ref) or `decode_jwt`. A token with no `token_use` claim is unaffected.
`claim_required("token_use", "access")` on ordinary routes stays useful as defence in depth: it
also refuses a token that carries no `token_use` at all.

# Identity

- `identity_from = :claim` (default) — the principal's `id` comes from `identity_claim`
  (default `"sub"`). A token without that claim still authenticates; its `id` is `nothing`
  (typical for service/capability tokens).
- `identity_from = :kid` — the principal's `id` is the *keyset-verified* key id (the
  signer is the principal). Requires `secret_or_keyset` to be a keyset — a
  [`JWTKeyset`](@ref), or a `Dict` of `kid => secret` — because with a single string secret
  the header `kid` is an unverified label, so this mode throws an `ArgumentError` at
  construction.

Neither mode limits what a key may *claim*. An unscoped key is trusted for every claim, so a
verify-only partner key can sign `{"role": "admin"}` and pass `role_required`. Scope the key
with `JWTKeyset(...; claims = ...)`, and a token asserting anything outside its scope is
rejected before the `Principal` is built — see "Scoping what a key may claim" on
[`JWTKeyset`](@ref). One validator per trust domain, or [`kid_required`](@ref) on every
claim-guarded route, remain the alternatives.

# Keysets

`secret_or_keyset` is a string secret, a [`SecretString`](@ref), a [`JWTKeyset`](@ref), or a
`Dict` of `kid => secret`. A string secret is held as a `SecretString`, so the validator prints
without it. A `Dict` is lifted into a `JWTKeyset` **once, here**, so every keyset
misconfiguration — a multi-key `Dict` with no `"default"`, two entries that are the same
HMAC key, a non-string secret — is an `ArgumentError` at construction, which is app
startup. The validator keeps that snapshot: mutating the `Dict` afterwards has no effect.

A string secret is held to the same rules as a keyset secret: one that is empty, that HMAC
treats as empty (a short run of `"\\0"` bytes), or that is shorter than 32 bytes (RFC 7518
§3.2), is an `ArgumentError` at construction.
Read the secret with a `nothing` default — `get(ENV, "JWT_SECRET", nothing)` — and fail at
startup when it is missing; a `""` default would otherwise authenticate every token signed
with the empty string. `encode_jwt` refuses such a secret too, and so does `decode_jwt`
whenever it verifies a signature.

# Profiles

- `profile = :default` — signature + time-bound validation, plus any explicitly passed
  `decode_jwt` kwargs (`issuer`, `audience`, `require_exp`, `required_claims`, ...).
- `profile = :strict` — production preset: requires `issuer` and `audience` to be
  configured (construction-time `ArgumentError` otherwise) and forces `require_exp=true`.
  Combine with `required_claims=["sub"]` to also demand a subject identity.

# Claim tiers

A claim can be in one of three positions, not two:

- **ignored** — not named anywhere. A token without it authenticates and nothing is said.
- **observed** — named in `warn_claims`. A token without it still authenticates, and the
  validator logs one `@warn` the first time it sees a given `(claim, kid, iss)` triple,
  plus an `@debug` on every occurrence. This is the tier for a claim you intend to
  enforce but cannot yet, because legacy issuers still omit it: it names the offending
  issuers *before* you close the door on them.
- **required** — named in `required_claims` (a `decode_jwt` passthrough). A token without
  it is rejected.

A claim may not be in both `warn_claims` and `required_claims`; that is a construction-time
`ArgumentError`. The signal carries the claim name, the *keyset-verified* `kid`, and `iss`
— never the token and never any other claim value. De-duplication is capped, so a
high-cardinality `iss` cannot grow it without bound.

```julia
# Observe now, enforce next quarter.
jwt_validator(keyset; required_claims = ["iss"], warn_claims = ["sub"])
```

`identity_claim` is just a claim name, so this is also how you observe the
`identity_from = :claim` case where a token yields a `Principal` with no `id`:
put that claim in `warn_claims`.

# Return value

Without `user_validator`, the validator returns a [`Principal`](@ref). With
`user_validator`, it is called as `user_validator(principal[, req])` — the `Principal` is
dict-like, so validators written against claims dictionaries keep working — and the
validator returns `(user, principal)`, so auth middleware attaches the app user as the request's
user (`getuser(req)`) and keeps the normalized principal beside it (`getprincipal(req)`).

A `user_validator` returning `nothing` — "the token verified, but there is no such user" —
makes the whole validator return `nothing`, which auth middleware renders as a `401`. So does
any other value that is not an identity: `missing`, a `Bool`, `""`, or an empty dict. A
`user_validator` written as a predicate (`p -> is_active(p.id)`) therefore rejects everyone;
return the user, or `nothing`. That is the precedent custom validators follow: never hand back
a `(nothing, claims)` tuple, because a nil user is no user and is rejected the same way.

The validator is a pure function of the token: it never mutates the request.
"""
function jwt_validator(secret_or_keyset;
        user_validator::Union{Function, Nothing}=nothing,
        identity_from::Symbol=:claim,
        identity_claim::String="sub",
        profile::Symbol=:default,
        warn_claims::Union{AbstractVector{<:AbstractString}, Nothing}=nothing,
        kwargs...)

    identity_from in (:claim, :kid) ||
        throw(ArgumentError("identity_from must be :claim or :kid, got $(repr(identity_from))"))
    profile in (:default, :strict) ||
        throw(ArgumentError("profile must be :default or :strict, got $(repr(profile))"))
    haskey(kwargs, :with_kid) &&
        throw(ArgumentError("with_kid is managed internally by jwt_validator"))
    # Signature verification is the validator's entire purpose; it must never be disabled
    # through the passthrough kwargs, or a forged token (and its attacker-chosen kid)
    # would be trusted. `decode_jwt(...; verify=false)` remains available for the rare
    # offline-inspection case, but not via an auth validator.
    haskey(kwargs, :verify) &&
        throw(ArgumentError("verify cannot be disabled on a jwt_validator; it always verifies signatures"))
    # At construction, which is app startup (#1033). `decode_jwt` types the keyword
    # `Union{Int, Nothing}`, so a `300.0` would otherwise be a `MethodError` on every request,
    # and `0` would refuse every token.
    max_lifetime = get(kwargs, :max_lifetime, nothing)
    (max_lifetime === nothing || (max_lifetime isa Int && max_lifetime > 0)) ||
        throw(ArgumentError("jwt_validator: max_lifetime must be a positive Int number of seconds, or nothing; got $(repr(max_lifetime))"))

    # Lift a Dict ONCE, here, so every keyset check runs at app startup and the closure
    # holds a snapshot: mutating the caller's Dict afterwards does not change which keys
    # verify under a running server -- a change the checks could never see (#260).
    # `JWTKeyset` owns those checks (distinct kids, distinct HMAC keys, a value of another
    # type refused before it is read), so a direct `decode_jwt` caller gets them too.
    keyset = _validator_key(secret_or_keyset)

    # Only a keyset-resolved kid is verified; `decode_jwt` with a single string secret
    # passes the attacker-chosen header kid through as an unverified label.
    kid_trusted = keyset isa JWTKeyset
    if identity_from === :kid && !kid_trusted
        throw(ArgumentError("identity_from=:kid requires a keyset (a JWTKeyset, or a Dict of kid => secret); a header kid is not verified against a single secret"))
    end

    # The warn tier lives HERE, not in `decode_jwt`/`validate_claims`: those are free
    # functions with no instance to hang de-dup state on, so putting it there would force
    # either a module-global registry or a state argument threaded through every caller.
    # This closure is already built once per validator per app, which is exactly the
    # non-global, per-app state the tier needs -- the same shape `FixedRateLimiter` and
    # `SessionMiddleware` use for theirs. `decode_jwt` stays a pure function of the token.
    warn_list = warn_claims === nothing ? String[] : String[String(name) for name in warn_claims]
    if !isempty(warn_list)
        required = get(kwargs, :required_claims, nothing)
        if required !== nothing
            overlap = intersect(Set(warn_list), Set(String(name) for name in required))
            isempty(overlap) || throw(ArgumentError(
                "jwt_validator: $(join(sort!(collect(overlap)), ", ")) appears in both required_claims " *
                "and warn_claims; a claim is either enforced or observed, not both"))
        end
    end
    # A scoped key (#349) that may not assert a claim this validator REQUIRES can never
    # authenticate: without the claim `validate_claims` rejects the token, with it the scope
    # does. Fails closed either way, but only as a stream of 401s -- so say so at startup.
    if keyset isa JWTKeyset
        must_assert = String[]
        must_equal = Dict{String, String}()
        configured_issuer = get(kwargs, :issuer, nothing)
        if configured_issuer !== nothing
            push!(must_assert, "iss")
            configured_issuer isa AbstractString && (must_equal["iss"] = String(configured_issuer))
        end
        configured_audience = get(kwargs, :audience, nothing)
        if configured_audience !== nothing
            push!(must_assert, "aud")
            configured_audience isa AbstractString && (must_equal["aud"] = String(configured_audience))
        end
        required_names = get(kwargs, :required_claims, nothing)
        required_names === nothing || append!(must_assert, String(claim) for claim in required_names)
        unassertable = _unassertable_required(keyset, must_assert, must_equal)
        isempty(unassertable) || throw(ArgumentError(
            "jwt_validator: " * join(("the claims scope of kid $(repr(scoped_kid)) omits " * join(omitted, ", ")
                                      for (scoped_kid, omitted) in unassertable), "; ") *
            " (or pins it to values excluding the configured one), which this validator requires " *
            "(issuer= checks iss, audience= checks aud), so no token that key signs could pass. " *
            "List them in its scope, or give that key its own validator"))
    end

    seen_warned = Set{NTuple{3, Nullable{String}}}()
    seen_lock = ReentrantLock()
    user_takes_request = user_validator === nothing ? false : _takes_request(user_validator)

    if profile === :strict
        get(kwargs, :issuer, nothing) === nothing &&
            throw(ArgumentError("profile=:strict requires issuer=..."))
        get(kwargs, :audience, nothing) === nothing &&
            throw(ArgumentError("profile=:strict requires audience=..."))
        get(kwargs, :require_exp, true) === false &&
            throw(ArgumentError("profile=:strict forces require_exp=true; do not pass require_exp=false"))
    end
    # Concrete NamedTuple capture — all profile resolution happens here, once, at
    # construction; the per-request closure does no configuration branching. Assigned
    # exactly ONCE: a captured variable that is reassigned anywhere in the enclosing
    # function is captured in a `Core.Box`, which would make every request dispatch `decode_jwt`
    # dynamically and infer `claims`/`kid` as `Any` (#265).
    decode_kwargs = profile === :strict ? merge(values(kwargs), (require_exp = true,)) : values(kwargs)

    return function(token::AbstractString, req::Union{Request, Nothing}=nothing)
        claims, kid = _decode_jwt(token, keyset; decode_kwargs...)
        # Before anything reads a claim or a `user_validator` runs: a refresh token is refused
        # outright (#231). The message names the kind of token, never its value.
        _is_refresh_token(claims) && throw(AuthError("A refresh token is not a bearer credential"))
        resolved_kid = kid_trusted && kid !== nothing ? String(kid) : nothing
        # `resolved_kid`, never the raw header kid: the header value is attacker-chosen,
        # and this one has been resolved against the keyset. An unverified kid must not
        # reach an operator's log as though it identified a signer.
        if !isempty(warn_list)
            iss = _warn_iss(_claim_value(claims, "iss", nothing))
            for name in warn_list
                _claim_value(claims, name, nothing) === nothing || continue
                _report_missing_claim!(seen_warned, seen_lock, name, resolved_kid, iss)
            end
        end
        principal = _principal(claims, resolved_kid, identity_from, identity_claim)
        if user_validator === nothing
            return principal
        end
        takes_request = _validator_takes_request(user_validator, user_takes_request)
        user = if req === nothing
            takes_request ? user_validator(principal, nothing) : user_validator(principal)
        elseif takes_request
            user_validator(principal, req)
        else
            user_validator(principal)
        end
        # The auth middleware's own predicate, so a `user_validator` answering `false` is the
        # same `nothing` a missing user is, not a `(false, principal)` tuple for the middleware
        # to catch (#313).
        return _is_identity(user) ? (user, principal) : nothing
    end
end

"""
    session_user_validator(store::AbstractSessionStore; user_key::String = "user_id")

Build a validator for [`CookieAuthMiddleware`](@ref) that authenticates a request by its
session: the cookie value is the session id, and the identity is whatever that session stores
under `user_key`.

```julia
store = MemoryStore()
session_auth = CookieAuthMiddleware(Auth.session_user_validator(store); cookie_name = "__Host-nitro_session")
```

`cookie_name` is the session cookie's name: `"__Host-nitro_session"` is `SessionMiddleware`'s
default, and `"nitro_session"` its default when `secure = false`.

It returns `nothing` — which the auth middleware answers with a `401` — when the session does not
exist, when it has no `user_key` entry, or when that entry is `nothing`. The session existing is
never enough on its own: `SessionMiddleware` gives every visitor one, and an anonymous visitor's
collects a cart or a CSRF token. Only the login marker counts, so set it at login under the key
`login_required` and `SessionMiddleware(auth_key = ...)` also read by default:

```julia
getsession(req)["user_id"] = user.id
```

`getuser(req)` is then the stored value itself. A plain id is an identity but not a claims
source, so [`claim_required`](@ref) and [`role_required`](@ref) deny it. Store a dict under
`user_key` — `Dict("id" => 42, "role" => "admin")` — when the claim guards should authorize off
the session.

The returned function also fits `SessionMiddleware(validator = ...)`, which calls it as
`validator(session_id, session_data)` to find the identity marker it rotates the session id on.

Pass the same `session_auth_hash` hook the `SessionMiddleware` has, and a session whose user was
signed out everywhere is refused here too (#391). Without it, `CookieAuthMiddleware` reads the store
directly and would keep authenticating a session that `SessionMiddleware` refuses.

```julia
hook = uid -> string(find_user(uid).session_version)
SessionMiddleware(; store, session_auth_hash = hook)
CookieAuthMiddleware(Auth.session_user_validator(store; session_auth_hash = hook);
                     cookie_name = "__Host-nitro_session")
```

The check applies only when the validator reads the session from `store` itself. When
`SessionMiddleware` calls it with the session data, the middleware has already checked it. The
validator refuses a stale session but does not delete it; `SessionMiddleware` deletes it on its next
load.
"""
function session_user_validator(store::AbstractSessionStore; user_key::String="user_id",
                                session_auth_hash::Union{Function, Nothing}=nothing)
    return function(session_id::String, session_data=nothing)
        # The second argument doubles as the middleware arity-dispatch slot: auth
        # middleware passes the `Request` there, which is not session data.
        from_store = session_data === nothing || session_data isa Request
        resolved = from_store ? get_session(store, session_id) : session_data
        # Only the login marker is an identity (#310). Never return `resolved` — the whole
        # session — when `user_key` is absent: `SessionMiddleware` gives every visitor a
        # session, so every anonymous visitor would authenticate as their own cart.
        resolved isa AbstractDict || return nothing
        marker = haskey(resolved, user_key) ? resolved[user_key] :
                 get(resolved, Symbol(user_key), nothing)
        # A revoked sign-in is no identity (#391). The same predicate `SessionMiddleware`
        # uses, so the two cannot disagree about which sessions a sign-out-everywhere ended.
        if from_store && session_auth_hash !== nothing && marker !== nothing &&
           !_session_auth_hash_current(resolved, marker, session_auth_hash)
            return nothing
        end
        return marker
    end
end

no_auth_validator() = _ -> nothing
