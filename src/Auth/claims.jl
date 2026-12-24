function _claim_value(claims::AbstractDict, key::AbstractString, default=nothing)
    if haskey(claims, key)
        return claims[key]
    elseif haskey(claims, Symbol(key))
        return claims[Symbol(key)]
    end
    return default
end

# The container `decode_jwt` parses into (#274). A `Dict{String, Any}` cannot hold a
# `Symbol` key, so the fallback above would only intern a Symbol and miss, per claim read.
_claim_value(claims::Dict{String, Any}, key::AbstractString, default=nothing) = get(claims, key, default)

# Every caller holds a claim read out of a `Dict{String, Any}`, so `value` is `Any` at the call
# site, and three things together keep that from boxing an `Int` per claim -- three allocations
# per token in `validate_claims` (#456). Each was measured; none is enough alone:
#
# - `@nospecialize`: compiled once for `Any`, the call is static. Specialized, it is a dynamic
#   dispatch, and a dynamic call's `Int` comes back boxed whatever inference knows of it.
# - `::Int`: inference cannot prove the abstract branches below return an `Int`, so without it the
#   caller's `+ iat_skew` is a dynamic call too, boxing ITS result.
# - The concrete `Int` branch first: JSON.jl parses every integer claim to an `Int64`, and it is
#   the only branch that returns without a call. The abstract ones narrow `value` no further
#   than `Integer`, so their `Int(value)` dispatches dynamically -- fine for the float and string
#   spellings another issuer might use, measurably worse for the common one.
#
# The float and string spellings come next at the types JSON.jl parses them into, `Float64` and
# `String`, so that `trunc` and `tryparse` are static calls: on an `AbstractFloat` or an
# `AbstractString` they are not, which `juliac --trim` rejects (docs/design/juliac-trim.md
# §3.11). Other numbers and strings, which only a claims dict an application built can hold, go
# to `_claim_int_abstract`.
function _claim_int(@nospecialize(value), field::String)::Int
    value isa Int && return value
    value isa Float64 && return _claim_int_trunc(value, field)
    value isa String && return _claim_int_parse(value, field)
    # Before the `Integer` branch, which a `Bool` is: `true` is no time (#1148).
    value isa Bool && throw(AuthError("Invalid $field claim"))
    # `Int(value)` on an abstract `Integer` resolves statically only while few `Integer` methods are
    # loaded, so it is out of line too: in a full test run, it is a dynamic call.
    (value isa Integer || value isa AbstractFloat || value isa AbstractString) &&
        return _claim_int_abstract(value, field)
    throw(AuthError("Invalid $field claim"))
end

# `trunc` throws `InexactError` on what no `Int` holds (`NaN`, `Inf`, `1e300`), which a caller of
# `decode_jwt` that catches `AuthError` would miss (#1148). The bounds are exact as floats, and `NaN`
# fails both.
function _claim_int_trunc(value::AbstractFloat, field::String)::Int
    -2.0^63 <= value < 2.0^63 || throw(AuthError("Invalid $field claim"))
    return trunc(Int, value)
end

function _claim_int_parse(value::String, field::String)::Int
    parsed = tryparse(Int, value)
    isnothing(parsed) && throw(AuthError("Invalid $field claim"))
    return parsed
end

@noinline function _claim_int_abstract(@nospecialize(value), field::String)::Int
    _trimmed() && throw(ArgumentError(
        "Nitro: a trimmed image reads a time claim as an Int64, a Float64 or a String; got a $(nameof(typeof(value)))"))
    if value isa Integer
        typemin(Int) <= value <= typemax(Int) || throw(AuthError("Invalid $field claim"))
        return Int(value)
    end
    value isa AbstractFloat && return _claim_int_trunc(value, field)
    parsed = tryparse(Int, value)
    isnothing(parsed) && throw(AuthError("Invalid $field claim"))
    return parsed
end

# `string(value)` for a claim value, which is `Any`. JSON's scalars are listed, so their `string` is
# static; a container or a value outside the list keeps the JIT's dynamic call, and a trimmed image
# refuses it (`with_json_value`). Used for the principal's `id` and the `iss` that `warn_claims`
# reports.
_claim_string(@nospecialize(value))::String = with_json_value(_claim_string_typed, value)

_claim_string_typed(value::Union{String, Int64, Float64, Bool}) = string(value)
_claim_string_typed(value) = _claim_string_other(value)

@noinline function _claim_string_other(@nospecialize(value))::String
    _trimmed() && throw(ArgumentError(
        "Nitro: a trimmed image reads a claim as a string only from a JSON scalar; got a $(nameof(typeof(value)))"))
    return string(value)
end

_current_timestamp() = trunc(Int, Dates.datetime2unix(Dates.now(Dates.UTC)))

const DEFAULT_JWT_MAX_AGE_SECONDS = 15 * 60

function validate_iat(claims::AbstractDict; timeout::Int=300, skew::Int=30, now_ts::Int=_current_timestamp())
    iat = _claim_value(claims, "iat", nothing)
    iat === nothing && throw(AuthError("Missing iat claim"))

    issued_at = _claim_int(iat, "iat")
    if now_ts < issued_at - skew
        throw(AuthError("JWT issued in the future"))
    end
    if now_ts > issued_at + timeout + skew
        throw(AuthError("JWT expired (iat too old)"))
    end
    return true
end

function _normalize_audience(value)
    if value === nothing
        return String[]
    elseif value isa AbstractString
        return [String(value)]
    elseif value isa AbstractVector || value isa Tuple || value isa Set
        return [string(item) for item in value]
    end
    return [string(value)]
end

# The `iss` and `aud` checks run on every verified token, against a claim read out of a
# `Dict{String, Any}`, so the claim is `Any` at the call site. Written the obvious way -- `==` on
# that `Any`, and `_normalize_audience` on both sides followed by a generator -- they cost ~0.3 µs
# and 6 allocations per token (#837: `validate_claims` takes 0.10 µs and none this way, 0.38 µs
# that way, on a service claim set). Both helpers below take the shape JSON.jl parses a standard
# claim into, a `String` or a `Vector{Any}` of them, compared against a `String` or
# `SubString{String}`, without a dynamic call or an allocation. Any other shape takes the obvious
# expression, so both paths accept the same claims.

# The string types the fast paths below compare against.
const _PlainString = Union{String, SubString{String}}

# `token_issuer == issuer`. A `String` test first makes `==` static (no other JSON value equals a
# string); any other claim, or another `issuer` type, keeps the generic comparison.
function _issuer_matches(@nospecialize(token_issuer), issuer)::Bool
    issuer isa _PlainString && token_issuer isa String && return token_issuer == issuer
    return _issuer_matches_other(token_issuer, issuer)
end

@noinline _issuer_matches_other(@nospecialize(token_issuer), @nospecialize(issuer))::Bool =
    token_issuer == issuer

# Whether the token's `aud` claim names one of the expected audiences:
# `any(item in actual for item in expected)` over the two `_normalize_audience` lists, which is
# the definition, and what decides every shape the fast path below does not take.
#
# The fast path is limited to the two string types whose `==` compares content, as the comparison of
# `String(audience)` does: another `AbstractString` may define `==` its own way.
function _audience_matches(audience, @nospecialize(claim))::Bool
    if audience isa _PlainString
        claim isa String && return claim == audience
        if claim isa Vector{Any}
            matched = _string_audience_in(audience, claim)
            matched === nothing || return matched
        end
    end
    return _audience_matches_other(audience, claim)
end

# `audience` among the claim's items when every item is a `String`, and `nothing` when one is not:
# a non-string item matches through its `string` form, which only the general path computes.
function _string_audience_in(audience::_PlainString, claim::Vector{Any})::Union{Bool, Nothing}
    matched = false
    for item in claim
        item isa String || return nothing
        matched |= item == audience
    end
    return matched
end

@noinline function _audience_matches_other(@nospecialize(audience), @nospecialize(claim))::Bool
    expected = _normalize_audience(audience)
    actual = _normalize_audience(claim)
    return any(item in actual for item in expected)
end

"""
    validate_claims(claims; exp_timeout=900, max_lifetime=nothing, iat_skew=30, issuer=nothing,
                    audience=nothing, require_exp=false, required_claims=nothing, now_ts=now)

Check the time bounds and the configured claims of a JWT's claims set, and return `claims`, or
throw an `AuthError` that names the reason. [`decode_jwt`](@ref) calls
it once the signature has verified; call it directly only on claims you have verified yourself.

- `exp`: the token is refused once `now_ts > exp + iat_skew`.
- **`exp_timeout` applies only to a token without `exp`.** Such a token is accepted as a
  short-lived one, refused once `now_ts > iat + exp_timeout + iat_skew`; it must carry `iat`. With
  `exp_timeout = nothing` a token without `exp` is refused, as it is with `require_exp = true`. A
  token that carries `exp` is never checked against `exp_timeout`, however far its `exp` is.
- **`max_lifetime` is the server-side cap on any token's age**, in seconds, whatever its `exp`
  says. When it is set, the token must carry `iat`, and it is refused once
  `now_ts > iat + max_lifetime + iat_skew`. The `exp` check still applies, so the earlier of the
  two bounds wins; without `exp`, the earlier of `exp_timeout` and `max_lifetime` does. The
  default, `nothing`, sets no cap. A value that is not positive is an `ArgumentError`.
- `nbf` and `iat`: a token not yet valid, or issued in the future, is refused (within `iat_skew`).
- `issuer`, `audience`: checked against `iss` and `aud` when configured.
- `required_claims`: each named claim must be present.

The messages name the check that failed, never a claim's value.
"""
function validate_claims(claims::AbstractDict; exp_timeout::Union{Int, Nothing}=DEFAULT_JWT_MAX_AGE_SECONDS, max_lifetime::Union{Int, Nothing}=nothing, iat_skew::Int=30, issuer=nothing, audience=nothing, require_exp::Bool=false, required_claims::Union{AbstractVector{<:AbstractString}, Nothing}=nothing, now_ts::Int=_current_timestamp())
    # Before any claim is read: a non-positive cap is a configuration error, not a token's.
    max_lifetime === nothing || max_lifetime > 0 ||
        throw(ArgumentError("max_lifetime must be a positive number of seconds, got $max_lifetime"))
    exp = _claim_value(claims, "exp", nothing)
    if exp === nothing
        if require_exp
            throw(AuthError("JWT missing required exp claim"))
        end
        exp_timeout === nothing && throw(AuthError("JWT missing exp claim and no fallback max age was configured"))
        # A token without `exp` is accepted, but only as a short-lived
        # access token bounded by iat + exp_timeout.
        validate_iat(claims; timeout=exp_timeout, skew=iat_skew, now_ts=now_ts)
    elseif now_ts > _claim_int(exp, "exp") + iat_skew
        throw(AuthError("JWT expired"))
    end

    nbf = _claim_value(claims, "nbf", nothing)
    if nbf !== nothing && now_ts + iat_skew < _claim_int(nbf, "nbf")
        throw(AuthError("JWT not yet valid"))
    end

    iat = _claim_value(claims, "iat", nothing)
    # `max_lifetime` bounds the age itself, so a token that does not say when it was issued has
    # no age to bound (#1033).
    max_lifetime !== nothing && iat === nothing &&
        throw(AuthError("JWT missing iat claim, which max_lifetime requires"))
    if iat !== nothing
        issued_at = _claim_int(iat, "iat")
        if now_ts + iat_skew < issued_at
            throw(AuthError("JWT issued in the future"))
        end
        # Whatever `exp` says: an issuer's `exp` is the issuer's choice, and this cap is the
        # server's. The `exp` check above still ran, so the earlier bound wins (#1033).
        if max_lifetime !== nothing && now_ts > issued_at + max_lifetime + iat_skew
            throw(AuthError("JWT too old for max_lifetime"))
        end
    end

    if issuer !== nothing
        _issuer_matches(_claim_value(claims, "iss", nothing), issuer) || throw(AuthError("Invalid JWT issuer"))
    end

    if audience !== nothing
        _audience_matches(audience, _claim_value(claims, "aud", nothing)) || throw(AuthError("Invalid JWT audience"))
    end

    if required_claims !== nothing
        for name in required_claims
            if _claim_value(claims, name, nothing) === nothing
                throw(AuthError("JWT missing required claim: $name"))
            end
        end
    end

    return claims
end
