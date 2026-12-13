# JWT segments use `Crypto`'s base64url codec: `base64url_encode`, and the strict
# `base64url_decode`, which accepts one spelling per byte string (#321). RFC 7515 §2 defines
# the encoding with no padding. It lives in `Crypto` because sealed cookies need the same
# decoder and sit below `Auth` in the include chain (#350).

function _json_dict(data)
    if data isa AbstractDict
        # Widen to `Any` values so we can always stamp integer `iat`/`exp`
        # claims, even when the caller passed a string-only payload (which would
        # otherwise infer a narrow `Dict{String,String}`).
        return Dict{String, Any}(string(key) => value for (key, value) in pairs(data))
    end
    throw(ArgumentError("JWT payload must be a dictionary"))
end

# ── Key selection ────────────────────────────────────────────────────────────────
#
# Signing and verifying ask DIFFERENT questions of a keyset (#253):
#
#   sign   -- "which ONE key do I sign with?" The keyset's signing key; `JWTKeyset`
#             holds exactly one by construction, so there is nothing to decide here.
#   verify -- "which keys COULD have signed this?" For a token that names a `kid`, that
#             key. For a token that names none, every key: RFC 7517 treats `kid` as a
#             hint, and a recipient holding a set is expected to try it.
#
# Both used to be answered by hand against a bare `Dict`, three times over (#45, #253
# and its rider). They are now dispatch on the secret's type; a `Dict` is lifted into a
# `JWTKeyset` first, which is also where its values are checked -- before anything reads
# them (#260, `src/Auth/keyset.jl`).

const _JWT_SECRET_TYPES = "a string, a SecretString, a JWTKeyset, or a Dict of kid => secret"

# The encoded JOSE header segment `_decode_jwt` accepts, in bytes. Nitro's own header --
# `{"alg":"HS256","typ":"JWT","kid":…}` -- is well under 100 bytes; 1 KB leaves room for a
# long `kid` and for another issuer's extra members while bounding what an unsigned token
# can make the server decode and parse (#314). `encode_jwt` refuses to mint past it.
const _JWT_MAX_HEADER_SEGMENT_BYTES = 1024

"""
    _VerifyCandidate(kid, secret)

One key a token may be verified against: the `kid` it resolves to (or the header's
unverified label, for a single secret) and the HMAC secret.

A struct rather than a `Tuple{Nullable{String}, String}` because that tuple type is not
concrete -- `Nullable` is a `Union` -- so a `Vector` of them boxed every element, and a
single-secret token paid for a vector, its storage and that box (#456). This is concrete, so
it is stored inline in a `Vector` and needs no heap at all in a `Tuple`.
"""
struct _VerifyCandidate
    kid::Nullable{String}
    secret::String
end

# It carries a revealed HMAC key, so it never prints one -- the same rule `SecretString` and
# `JWTKeyset` follow. As with them, `dump` and field reflection are not covered.
Base.show(io::IO, candidate::_VerifyCandidate) =
    print(io, "_VerifyCandidate(", repr(candidate.kid), ", <redacted>)")

"""
    _verify_candidates(secret_or_keyset, header_kid)

The ordered `_VerifyCandidate`s a token may be verified against. Concretely typed
because this is the request path (nitro-core §7): a `Vector` for a keyset, and a one-element
`Tuple` for a single secret. The container differs by method, which inference handles --
dispatch is on the secret's own type, so each caller sees exactly one.
"""
function _verify_candidates(secret::AbstractString, header_kid::Nullable{String})
    # A single secret verifies everything, and the header `kid` stays an unverified label
    # passed straight back -- `jwt_validator` discards it via `kid_trusted`. An empty key is
    # refused here as well as at `jwt_validator` construction, for direct callers (#264).
    # A tuple, since there is only ever one candidate (#456).
    return (_VerifyCandidate(header_kid, String(_check_string_secret(secret))),)
end

# The same single secret, held masked (#751). `jwt_validator` normalizes a plain string to this,
# so its closure never captures the raw key; the reveal happens here, per call.
_verify_candidates(secret::SecretString, header_kid::Nullable{String}) =
    _verify_candidates(reveal(secret), header_kid)

function _verify_candidates(keyset::JWTKeyset, header_kid::Nullable{String})
    if header_kid !== nothing
        # A token that names its key gets that key and no other: the steady-state path
        # has no trial loop, so a forged token still costs exactly one HMAC.
        position = get(keyset.index, header_kid, 0)
        position == 0 && throw(AuthError("Unknown JWT key id"))
        key = keyset.keys[position]
        return _VerifyCandidate[_VerifyCandidate(key.kid, reveal(key.secret))]
    end
    # Kid-less: every key, in the order `JWTKeyset` fixed at construction -- the signing
    # key first, then the rest by kid. No two keys are the same HMAC key, so at most one
    # candidate can match and the order is for reproducibility, not correctness.
    candidates = _VerifyCandidate[]
    sizehint!(candidates, length(keyset.keys))
    for key in keyset.keys
        push!(candidates, _VerifyCandidate(key.kid, reveal(key.secret)))
    end
    return candidates
end

_verify_candidates(keyset::AbstractDict, header_kid::Nullable{String}) =
    _verify_candidates(JWTKeyset(keyset), header_kid)

_verify_candidates(other, ::Nullable{String}) =
    throw(ArgumentError("JWT secret must be $_JWT_SECRET_TYPES, got a $(typeof(other))"))

# `(secret, kid to stamp into the header)`. A plain string secret signs a kid-less token;
# a keyset signs with, and stamps, its signing key. A token signed with an empty key is
# one anyone can forge, so it is refused rather than issued (#264).
_signing_secret(secret::AbstractString) = (String(_check_string_secret(secret)), nothing)
_signing_secret(secret::SecretString) = _signing_secret(reveal(secret))

function _signing_secret(keyset::JWTKeyset)
    key = _signing_key(keyset)
    return (reveal(key.secret), key.kid)
end

_signing_secret(keyset::AbstractDict) = _signing_secret(JWTKeyset(keyset))

_signing_secret(other) =
    throw(ArgumentError("JWT secret must be $_JWT_SECRET_TYPES, got a $(typeof(other))"))

function _constant_time_equals(left::Vector{UInt8}, right::Vector{UInt8})
    length(left) == length(right) || return false
    diff = UInt8(0)
    for index in eachindex(left)
        diff |= xor(left[index], right[index])
    end
    return diff == 0
end

function encode_jwt(payload::AbstractDict, secret_or_keyset; expires_in::Union{Int, Nothing}=nothing)
    header = Dict("alg" => "HS256", "typ" => "JWT")
    claims = _json_dict(payload)
    if !haskey(claims, "iat")
        claims["iat"] = _current_timestamp()
    end
    # Stamp an expiration when a TTL is requested and the caller didn't set one
    # explicitly, so issued tokens are time-bounded by default.
    if expires_in !== nothing && !haskey(claims, "exp")
        claims["exp"] = _claim_int(claims["iat"], "iat") + expires_in
    end

    secret, signing_kid = _signing_secret(secret_or_keyset)
    if signing_kid !== nothing
        header["kid"] = signing_kid
    end

    encoded_claims = JSON.json(claims)
    # A scoped signing key mints only what its own keyset would accept (#349), for the #314
    # reason below. Checked against the claims as `_decode_jwt` will parse them -- a Symbol
    # value is a JSON string by then -- and paid only when the signing key is scoped. That parse
    # is depth-bounded like the decoder's, so a payload nested past the bound is an
    # ArgumentError here, from the parser rather than the scope: decoding would refuse it too.
    scope = signing_kid === nothing ? nothing : _key_scope(secret_or_keyset, signing_kid)
    if scope !== nothing
        _claims_in_scope(scope, _parse_jwt_claims(encoded_claims; max_fields = 0)) ||
            throw(ArgumentError("JWT signing key $(repr(signing_kid)) is not permitted to assert every " *
                                "claim in this payload; see its claims scope on the JWTKeyset"))
    end

    encoded_header = base64url_encode(codeunits(JSON.json(header)))
    # Only a keyset's `kid` can grow the header, and a token `_decode_jwt` would refuse is
    # not one to issue (#314). The kid is not echoed: it names a key.
    ncodeunits(encoded_header) <= _JWT_MAX_HEADER_SEGMENT_BYTES || throw(ArgumentError(
        "JWT header would exceed $_JWT_MAX_HEADER_SEGMENT_BYTES bytes encoded; use a shorter kid"))
    signing_input = string(
        encoded_header, ".",
        base64url_encode(codeunits(encoded_claims))
    )
    signature = base64url_encode(_hmac_sha256(secret, signing_input))
    return string(signing_input, ".", signature)
end

"""
    decode_jwt(token, secret_or_keyset; issuer=nothing, audience=nothing, exp_timeout=900,
               max_lifetime=nothing, iat_skew=30, verify=true, with_kid=false,
               require_exp=false, required_claims=nothing)

Verify an HS256 `token` against `secret_or_keyset` (a secret string, a
[`SecretString`](@ref), a [`JWTKeyset`](@ref) or a `Dict` of `kid => secret`), then check its
claims with [`validate_claims`](@ref), and return the claims as a `Dict{String, Any}`. With
`with_kid = true` it returns `(claims, kid)`, where `kid` is the key id that verified the token
(keyset-resolved for a keyset; the unverified header label for a single secret). Every refusal is
an `AuthError` naming the reason.

The time bounds:

- **`exp_timeout` applies only to a token without `exp`**: such a token is accepted until
  `iat + exp_timeout` (900 seconds by default). A token that carries `exp` lives until its `exp`,
  whatever `exp_timeout` is.
- **`max_lifetime` is the server-side cap on any token's age**, in seconds: set, a token is
  refused once it is older than `max_lifetime` from its `iat`, whatever its `exp` says, and a
  token without `iat` is refused. The default, `nothing`, sets no cap.

Both allow `iat_skew` seconds of clock skew. `issuer`, `audience`, `require_exp` and
`required_claims` are checked as [`validate_claims`](@ref) describes. `verify = false` skips the
signature, for offline inspection of a token only; [`jwt_validator`](@ref) never allows it.
"""
function decode_jwt(token::AbstractString, secret_or_keyset; issuer=nothing, audience=nothing, exp_timeout::Union{Int, Nothing}=DEFAULT_JWT_MAX_AGE_SECONDS, max_lifetime::Union{Int, Nothing}=nothing, iat_skew::Int=30, verify::Bool=true, with_kid::Bool=false, require_exp::Bool=false, required_claims::Union{AbstractVector{<:AbstractString}, Nothing}=nothing)
    claims, kid = _decode_jwt(token, secret_or_keyset; issuer=issuer, audience=audience,
        exp_timeout=exp_timeout, max_lifetime=max_lifetime, iat_skew=iat_skew, verify=verify,
        require_exp=require_exp, required_claims=required_claims)
    return with_kid ? (claims, kid) : claims
end

"""
    _jwt_segments(token) -> NTuple{3, SubString{String}}

The token's three `.`-separated segments, exactly as `split(token, '.')` would give them when
there are exactly two dots, and `AuthError("Invalid JWT format")` otherwise. Views, so no
`Vector` is built per token (#456).

Searched over code units: `.` is ASCII, and no byte of a multi-byte UTF-8 sequence -- valid or
not -- equals it, so every hit is a real dot. A segment ends at the `prevind` of the next dot
rather than one byte before it, which is a character boundary even when the segment's last
character is multi-byte; the next segment starts one byte past the dot, which always is.
"""
function _jwt_segments(token::String)
    units = codeunits(token)
    first_dot = findfirst(==(UInt8('.')), units)
    first_dot === nothing && throw(AuthError("Invalid JWT format"))
    second_dot = findnext(==(UInt8('.')), units, first_dot + 1)
    second_dot === nothing && throw(AuthError("Invalid JWT format"))
    findnext(==(UInt8('.')), units, second_dot + 1) === nothing || throw(AuthError("Invalid JWT format"))
    return (SubString(token, 1, prevind(token, first_dot)),
            SubString(token, first_dot + 1, prevind(token, second_dot)),
            SubString(token, second_dot + 1, lastindex(token)))
end

# The body of `decode_jwt`, always returning `(claims, kid)`. `with_kid` is a runtime
# Bool that is not constant-propagated, so `decode_jwt(...; with_kid=true)` infers a
# `Union` of its two return shapes; `jwt_validator` calls this instead, and its per-request
# path sees one concrete tuple shape (#265, nitro-core §7).
function _decode_jwt(token::AbstractString, secret_or_keyset; issuer=nothing, audience=nothing, exp_timeout::Union{Int, Nothing}=DEFAULT_JWT_MAX_AGE_SECONDS, max_lifetime::Union{Int, Nothing}=nothing, iat_skew::Int=30, verify::Bool=true, require_exp::Bool=false, required_claims::Union{AbstractVector{<:AbstractString}, Nothing}=nothing)
    token_string = String(token)
    segments = _jwt_segments(token_string)

    # The order below is RFC 7519 §7.2's: the JOSE header is decoded and checked (steps
    # 3-5), the JWS is validated (step 7), and only THEN is the claims set decoded (steps
    # 9-10). It used to parse both segments up front, which put the claims parser -- a
    # recursive-descent `JSON.parse` -- in front of anyone who could send a header, signed
    # or not (#314). Now an unsigned token reaches exactly one JSON parse, of a header
    # capped at `_JWT_MAX_HEADER_SEGMENT_BYTES`, and even that one is depth-bounded.
    #
    # The cap holds on the `verify=false` path too. That path promises to parse whatever
    # `alg` says, not whatever size the header is; an HS256 header is under 100 bytes.
    ncodeunits(segments[1]) <= _JWT_MAX_HEADER_SEGMENT_BYTES ||
        throw(AuthError("Invalid JWT header: longer than $_JWT_MAX_HEADER_SEGMENT_BYTES bytes"))
    header = _jwt_segment_json(segments[1])

    # Decoding succeeding does not make the segment an object. A header of `[]` (`W10`)
    # makes `get(::Vector{Any}, "alg", nothing)` a MethodError. None of this is an authz
    # hole -- auth middleware renders it as 401 -- but a direct `decode_jwt` caller was
    # getting exceptions the API does not document.
    #
    # A full parse into a Dict, although only three members are read below. Parsing into a
    # struct of those three is ~8 allocations cheaper and was tried for #449, but up to
    # JSON.jl 1.11 a struct target skipped the members it does not read without checking
    # their escapes -- a bad escape in `typ` parsed -- and RFC 7515 §5.2 requires the header
    # to be a completely valid JSON object. JSON.jl 1.12 checks escapes in a skip too (#721);
    # the Dict parse stays until a struct target is shown to refuse every row the test pins.
    #
    # Checked at the one object type that parse produces, JSON.jl's own, rather than as an
    # `AbstractDict`: that narrowed the slot no further, so the `get`s and `haskey` below were
    # dynamic calls, which `juliac --trim` rejects (#747, docs/design/juliac-trim.md §3.11). The
    # same objects pass and fail as before.
    header isa JSON.Object{String, Any} || throw(AuthError("Invalid JWT header"))

    # Same class, one level down: a JSON `kid` is whatever the token's author typed --
    # `123`, `["a"]`, `null`. Anything but a string is a MethodError on
    # `_verify_candidates`, whose `header_kid` parameter is itself typed -- so it fires
    # for a plain string secret just as it does for a keyset.
    # JSON.jl parses every string to a `String`, so `isa String` admits exactly what
    # `isa AbstractString` did, and makes the `String(raw_kid)` below a static call.
    raw_kid = get(header, "kid", nothing)
    (raw_kid === nothing || raw_kid isa String) ||
        throw(AuthError("Invalid JWT key id"))
    # A fresh binding, not a reassignment of `raw_kid`: Julia types a slot by the join over
    # every assignment to it, so narrowing in place would leave the slot `Any` and keep
    # `with_kid`'s return `Tuple{Any, Any}` on the per-request path through `jwt_validator`.
    kid::Nullable{String} = raw_kid === nothing ? nothing : String(raw_kid)
    # What the verifying key may assert (#349), or `nothing` when it may assert anything --
    # which is also the `verify=false` answer, since no key vouched for the token there.
    scope::Nullable{ClaimScope} = nothing

    if verify
        # Nitro signs and verifies with HMAC-SHA256 and nothing else, so the header's `alg`
        # used to be parsed and never read -- safe, but only by omission. A token claiming
        # `alg=RS256` whose signature was a valid HS256 HMAC was accepted, and `alg=none`
        # failed only incidentally, on the signature length check. Reject the mismatch
        # explicitly so the guarantee is stated rather than emergent (#45).
        #
        # Inside `verify` on purpose: `decode_jwt(...; verify=false)` is the offline
        # inspection path and must keep parsing a token whatever its header says.
        # A `String` test before the compare, so `==` is static: no other JSON value equals one.
        alg = get(header, "alg", nothing)
        (alg isa String && alg == "HS256") ||
            throw(AuthError("Unsupported JWT algorithm"))

        # RFC 7515 §4.1.11: a recipient that does not understand an extension listed in
        # `crit` MUST reject the token -- the issuer is saying "do not accept this unless
        # you enforce X". Nitro understands no extensions, so any `crit` at all, malformed
        # ones included, is one it cannot honour (#321). Ignoring it used to accept tokens
        # whose issuer had made acceptance conditional.
        haskey(header, "crit") &&
            throw(AuthError("Unsupported critical JWT header extension"))

        # Resolved BEFORE the signature is decoded, so a token naming an unknown `kid`
        # still reports "Unknown JWT key id" and is not pre-empted by a signature that
        # also happens to be malformed. That ordering predates the trial loop, and it is
        # worth preserving.
        candidates = _verify_candidates(secret_or_keyset, kid)

        # The third sink, and the sharpest one: a well-formed header and claims with a
        # signature segment that is not decodable base64 -- `Bearer <hdr>.<claims>.x` --
        # reached `base64decode` as an ArgumentError on the authenticated path.
        provided = try
            base64url_decode(segments[3])
        catch e
            e isa ArgumentError || rethrow()
            # Deliberately NOT the same message as a signature that decodes but does not
            # match. Nothing leaks: the middleware replies with a fixed string, and the
            # attacker built the token, so they already know whether their own base64 is
            # well-formed. Meanwhile a truncated token -- a cookie past the 4KB limit, a
            # proxy trimming a long header -- is the classic way to produce a well-formed
            # header and claims with a mangled signature, and "encoding" sends the operator
            # to check transport rather than key rotation and clock skew.
            throw(AuthError("Invalid JWT signature encoding"))
        end

        # Hoisted: one view for the whole trial, not one per candidate. Decoding
        # `provided` ahead of the loop also means a garbage signature costs zero HMACs
        # rather than one per key.
        #
        # The signing input is `header.claims`, which is already the token's own prefix up
        # to the second '.', so it is a view rather than a rebuilt string (#449). The '.'
        # sits at byte `second_dot`; `prevind` steps back to the start of the character
        # before it, so the view ends on a character boundary even when the claims segment
        # ends in a non-ASCII byte. Such a token is refused as it always was -- by its
        # signature, or, if validly signed, by the claims decode -- not by a
        # StringIndexError here.
        second_dot = ncodeunits(segments[1]) + ncodeunits(segments[2]) + 2
        signing_input = SubString(token_string, 1, prevind(token_string, second_dot))
        matched_kid::Nullable{String} = nothing
        verified = false
        for candidate in candidates
            _constant_time_equals(_hmac_sha256(candidate.secret, signing_input), provided) || continue
            matched_kid = candidate.kid
            verified = true
            break
        end
        if !verified
            # The message names key selection ONLY when key selection was actually in
            # play. With one candidate -- a string secret, a single-key keyset, or any
            # token that named its `kid` -- the answer is still "the signature does not
            # match", byte-identical to before, so the common case does not churn. It
            # reaches no client either way: auth middleware answers with a fixed 401.
            throw(AuthError(length(candidates) == 1 ?
                "Invalid JWT signature" :
                "No key in the JWT keyset verified this token"))
        end
        kid = matched_kid
        scope = _key_scope(secret_or_keyset, matched_kid)
    end

    # The claims set, decoded only now that the signature has verified (or the caller asked
    # for `verify=false`). It parses into a CONCRETE container (#274): untyped, `JSON.parse`
    # infers `Any` and an `AbstractDict` check narrows it no further, so every per-request
    # consumer -- `validate_claims`, `_claim_value`, `Principal` -- dispatched dynamically
    # (nitro-core §7). `Dict{String, Any}` is also what `Principal` stores, so the validator
    # does not copy the claims per request either. The VALUES stay `Any`: a claim is
    # whatever the token's author typed.
    claims = _jwt_segment_json(_parse_jwt_claims, segments[2])
    # Checking the concrete type is what narrows the slot -- assigned exactly once, so
    # `_decode_jwt` infers `Tuple{Dict{String, Any}, Nullable{String}}`.
    claims isa Dict{String, Any} || throw(AuthError("Invalid JWT claims"))

    # A scoped key asserts only what its scope allows (#349), checked here rather than in
    # `jwt_validator` so a direct `decode_jwt` caller holding the same keyset gets it too --
    # the #260 lesson that a guard in one of two entry points is the wrong shape. Before
    # `validate_claims`: an out-of-policy token is refused whatever its time bounds say.
    scope === nothing || _check_claim_scope(scope, claims, kid)

    validate_claims(claims; exp_timeout=exp_timeout, max_lifetime=max_lifetime, iat_skew=iat_skew, issuer=issuer, audience=audience, require_exp=require_exp, required_claims=required_claims)
    return (claims, kid)
end

"""
    _jwt_segment_json(segment)
    _jwt_segment_json(parse, segment)

Base64url-decode one JWT segment and parse it as JSON through `_parse_json_bounded` (or `parse`,
one of the bounded parsers: the claims go through `_parse_json_dict_bounded`), so its nesting is
bounded before the parser recurses (#314). Either decoder failing is
`AuthError("Invalid JWT encoding")`.

The parser is an argument rather than forwarded keywords: a `dicttype` keyword forwarded through
`kwargs...` reached `JSON.parse` as a plain `DataType`, which a trimmed image cannot call (#747).
"""
_jwt_segment_json(segment::AbstractString) = _jwt_segment_json(_parse_json_bounded, segment)

# The claims parser: a `Dict{String, Any}` all the way down, which is what `Principal` stores.
# Under the JIT, JSON.jl's own `dicttype` parse. A trimmed image cannot verify that parse, so it
# parses to JSON.jl's default objects and rebuilds them (`_json_dicts`, #747); `_trimmed()` folds
# the branch, so each build compiles one of the two.
_parse_jwt_claims(buf; max_fields::Integer) = _trimmed() ?
    _json_dicts(_parse_json_bounded(buf; max_fields)) :
    _parse_json_dict_bounded(buf; max_fields)

function _jwt_segment_json(parse::P, segment::AbstractString) where {P}
    try
        # No field cap (#327): a segment is already size-bounded, and the cap's `ValidationError`
        # is not the `AuthError` this function promises. The depth bound still applies.
        #
        # The decoded bytes are parsed as they are: `String(...)` around them copied the
        # segment once more per token (#456), and JSON.jl reads a byte vector with the same
        # grammar and the same refusals as a String.
        return parse(base64url_decode(segment); max_fields = 0)
    catch e
        # Every byte of the segment is attacker-supplied, and BOTH decoders are sinks:
        # `base64url_decode` throws ArgumentError on a bad alphabet, an impossible length, or
        # a non-canonical last character, and `JSON.parse` -- or the depth bound in front of
        # it -- throws ArgumentError on anything that is not acceptable JSON. Guarding only
        # the parsed VALUE would leave the class half closed.
        #
        # Catch the ONE type this guard exists for, and let everything else through. An
        # allow-list is not stylistic: `StackOverflowError`, `OutOfMemoryError` and
        # `InterruptException` are not "a bad token" (#254), and neither is a `MethodError`
        # introduced by a later edit inside this block. Naming the exceptions to rethrow
        # means keeping that list correct forever; naming the one to catch cannot rot. It
        # also makes an `AuthError` rethrow unnecessary by construction: `AuthError <:
        # Exception`, not `<: ArgumentError`, so it is not caught.
        e isa ArgumentError || rethrow()
        throw(AuthError("Invalid JWT encoding"))
    end
end
