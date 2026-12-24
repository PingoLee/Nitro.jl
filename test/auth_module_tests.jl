@testitem "Principal" tags=[:auth, :core] setup=[NitroCommon] begin

using Test
using JSON
using Nitro: Principal

@testset "read-only dict interface over claims" begin
    claims = Dict{String,Any}("sub" => "42", "role" => "admin", "scopes" => ["read"])
    principal = Principal(claims; id="42")

    # Typed fields
    @test principal.id == "42"
    @test principal.kid === nothing
    @test principal.source === :claim

    # Dict reads pass through to the verified claims
    @test principal["role"] == "admin"
    @test get(principal, "role", nothing) == "admin"
    @test get(principal, "nope", :default) === :default
    @test get(() -> :computed, principal, "nope") === :computed
    @test haskey(principal, "sub")
    @test !haskey(principal, "nope")
    @test Set(keys(principal)) == Set(["sub", "role", "scopes"])
    @test "admin" in collect(values(principal))
    @test length(principal) == 3
    @test !isempty(principal)
    @test Dict(pairs(principal)) == claims

    # AbstractDict generic fallbacks
    @test principal == claims
    @test principal isa AbstractDict
    @test Dict(principal) == claims && Dict(principal) isa Dict
    @test occursin("sub", sprint(show, MIME"text/plain"(), principal))

    # Immutable: a verified security artifact cannot be mutated
    @test_throws MethodError principal["extra"] = 1
    @test_throws MethodError delete!(principal, "sub")

    # Empty principal
    @test isempty(Principal(Dict{String,Any}()))
end

@testset "constructor coercions" begin
    # Non-string id is stringified; Symbol-keyed claims are normalized
    principal = Principal(Dict(:sub => 42); id=42, kid="service-a", source=:kid)
    @test principal.id == "42"
    @test principal.kid == "service-a"
    @test principal.source === :kid
    @test principal["sub"] == 42
end

@testset "JSON wire shape equals the claims object" begin
    claims = Dict{String,Any}("sub" => "42", "iat" => 1234, "role" => "admin")
    principal = Principal(claims; id="42", kid="k1")
    # id/kid/source metadata must never leak into serialized output (key order is
    # not significant in JSON, so compare parsed objects)
    @test JSON.parse(JSON.json(principal)) == JSON.parse(JSON.json(claims))
end

end

@testitem "Auth module" tags=[:auth, :core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Base64
using JSON
using SHA
using Random
import Nitro.Auth: PasswordValidator, validate
import Nitro.Auth: encode, matches, upgrade_encoding, PBKDF2PasswordEncoder, BCryptPasswordEncoder,
    DelegatingPasswordEncoder, SpringSecurityPBKDF2PasswordEncoder
import Nitro.Auth: is_password_usable, set_default_algorithm!, SUPPORTED_ALGORITHMS, DEFAULT_ALGORITHM

const NOW_TS = trunc(Int, time())

@testset "Auth module cookie helpers" begin
    res = Response(200)
    Nitro.Auth.set_auth_cookie!(res, "token-123"; ttl=900, secure=false)
    cookie_header = Nitro.header(res, "Set-Cookie")
    @test occursin("auth_token=token-123", cookie_header)
    @test !occursin("Secure", cookie_header)
    # The caller's `ttl` reaches the wire verbatim -- nothing rounds it or clamps it.
    @test occursin("Max-Age=900", cookie_header)

    logout = Response(200)
    Nitro.Auth.clear_auth_cookie!(logout; secure=false)
    cleared = Nitro.header(logout, "Set-Cookie")
    @test occursin("Max-Age=0", cleared)
end

@testset "set_auth_cookie! refuses to guess a TTL (#232)" begin
    # The defect was a 24h default on a helper that never decodes the token, against a
    # 15-minute default token bound: the browser kept sending a credential guaranteed to
    # 401, which reads as a server fault rather than an expired session. The fix is that
    # `ttl` has no default at all, so the two regression guards are (a) omitting it is an
    # error and (b) no constant exists for anyone to restore one from.
    res = Response(200)
    @test_throws UndefKeywordError Nitro.Auth.set_auth_cookie!(res, "token-123"; secure=false)

    # Asserted on the MODULE, not on a call: a reintroduced default would otherwise only
    # surface once some call site started relying on it again.
    @test !isdefined(Nitro.Auth, :DEFAULT_AUTH_COOKIE_TTL)

    # A caller that mints with its own lifetime gets that lifetime on the cookie, which is
    # the case the old default was always wrong for.
    minted = Response(200)
    Nitro.Auth.set_auth_cookie!(minted, "token-abc"; ttl=60, secure=false)
    @test occursin("Max-Age=60", Nitro.header(minted, "Set-Cookie"))
end

@testset "JWT encode/decode and validation" begin
    keyset = Dict("default" => jwtkey("secret-a"), "rotated" => jwtkey("secret-b"))
    token = Nitro.Auth.encode_jwt(
        Dict(
            "sub" => "42",
            "iss" => "nitro-tests",
            "aud" => ["nitro"],
            "exp" => NOW_TS + 3600,
            "nbf" => NOW_TS - 1,
        ),
        # `kid=` is gone (#260): a token signed AS "rotated" comes from a keyset whose
        # signing key is "rotated".
        Nitro.Auth.JWTKeyset("rotated" => jwtkey("secret-b"))
    )

    claims, kid = Nitro.Auth.decode_jwt(token, keyset; issuer="nitro-tests", audience="nitro", with_kid=true)
    @test claims["sub"] == "42"
    @test kid == "rotated"

    expired = Nitro.Auth.encode_jwt(Dict("sub" => "42", "exp" => NOW_TS - 120), jwtkey("secret-a"))
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(expired, jwtkey("secret-a"))

    # A token without an exp claim is accepted by default only as a short-lived
    # access token bounded by iat + 15 minutes.
    no_exp = Nitro.Auth.encode_jwt(Dict("sub" => "42"), jwtkey("secret-a"))
    @test Nitro.Auth.decode_jwt(no_exp, jwtkey("secret-a"))["sub"] == "42"

    old_no_exp = Nitro.Auth.encode_jwt(Dict("sub" => "42", "iat" => NOW_TS - 901), jwtkey("secret-a"))
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(old_no_exp, jwtkey("secret-a"); iat_skew=0)

    # Apps can require an explicit exp claim, or choose a longer fallback max age.
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(no_exp, jwtkey("secret-a"); require_exp=true)
    @test Nitro.Auth.decode_jwt(no_exp, jwtkey("secret-a"); exp_timeout=3600)["sub"] == "42"

    # Explicit exp remains authoritative and is not capped by the default iat fallback.
    explicit_exp = Nitro.Auth.encode_jwt(Dict("sub" => "42", "iat" => NOW_TS - 1200, "exp" => NOW_TS + 3600), jwtkey("secret-a"))
    @test Nitro.Auth.decode_jwt(explicit_exp, jwtkey("secret-a"); iat_skew=0)["sub"] == "42"

    # A token with neither exp nor iat has no secure lifetime anchor.
    b64json(data) = replace(replace(replace(Base64.base64encode(Vector{UInt8}(codeunits(JSON.json(data)))), '+' => '-'), '/' => '_'), '=' => "")
    missing_iat = string(b64json(Dict("alg" => "HS256", "typ" => "JWT")), ".", b64json(Dict("sub" => "42")), ".")
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(missing_iat, jwtkey("secret-a"); verify=false)

    # encode_jwt(expires_in=...) stamps an exp so the token is time-bounded.
    ttl_token = Nitro.Auth.encode_jwt(Dict("sub" => "42"), jwtkey("secret-a"); expires_in=3600)
    @test Nitro.Auth.decode_jwt(ttl_token, jwtkey("secret-a"))["sub"] == "42"

    short_lived = Nitro.Auth.encode_jwt(Dict("sub" => "42"), jwtkey("secret-a"); expires_in=-120)
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(short_lived, jwtkey("secret-a"))

    # required_claims: named claims must be present (any value), else AuthError.
    @test Nitro.Auth.decode_jwt(ttl_token, jwtkey("secret-a"); required_claims=["sub", "exp"])["sub"] == "42"
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(ttl_token, jwtkey("secret-a"); required_claims=["aud"])
    @test Nitro.Auth.validate_claims(Dict("sub" => "1", "exp" => NOW_TS + 60); required_claims=["sub"]) isa AbstractDict
    @test_throws Nitro.Auth.AuthError Nitro.Auth.validate_claims(Dict("exp" => NOW_TS + 60); required_claims=["sub"])
    # Symbol-keyed claims are honored, matching the rest of claim validation.
    @test Nitro.Auth.validate_claims(Dict(:sub => "1", :exp => NOW_TS + 60); required_claims=["sub"]) isa AbstractDict
end

@testset "JWT algorithm and key-id rejection (#45)" begin
    # These properties were sound on `main` and completely untested: the string "alg"
    # appeared exactly once in all of test/, as scaffolding for an unrelated case. An
    # audit found the verification path safe, which is precisely when it is cheapest for
    # a later refactor to weaken it silently. This testset is the pin.

    secret = jwtkey("secret-a")
    b64json(data) = replace(replace(replace(Base64.base64encode(Vector{UInt8}(codeunits(JSON.json(data)))), '+' => '-'), '/' => '_'), '=' => "")

    # Build a token with an arbitrary header but a genuinely valid HS256 signature. This
    # is the whole point of the suite: a forged-header token whose MAC actually checks
    # out, which no amount of signature verification can reject.
    function signed(header, claims; key = secret)
        input = string(b64json(header), ".", b64json(claims))
        return string(input, ".", Nitro.Crypto.base64url_encode(Nitro.Auth._hmac_sha256(key, input)))
    end
    payload = Dict("sub" => "42", "exp" => NOW_TS + 3600)

    caught(f) = try; f(); nothing; catch err; err; end

    # -- Control. Identical machinery, correct alg: the only difference between this and
    # the RS256 case below is the header string, so a failure there cannot be blamed on
    # the hand-rolled signing.
    ok = signed(Dict("alg" => "HS256", "typ" => "JWT"), payload)
    @test Nitro.Auth.decode_jwt(ok, secret)["sub"] == "42"

    # -- Algorithm confusion. Before #45 this was ACCEPTED: `decode_jwt` parsed the
    # header's alg and never read it, so an RS256-advertising token verified fine as long
    # as its signature was a valid HS256 MAC. Nitro never loads a public key, so this was
    # not the classic RS256->HS256 downgrade -- but "safe by omission" is exactly what a
    # refactor erases without noticing.
    confused = signed(Dict("alg" => "RS256", "typ" => "JWT"), payload)
    err = caught(() -> Nitro.Auth.decode_jwt(confused, secret))
    @test err isa Nitro.Auth.AuthError
    # Pinned on the message too: rejecting for the RIGHT reason is the property. A future
    # signature-check regression would also throw AuthError here and look like a pass.
    @test occursin("Unsupported JWT algorithm", sprint(showerror, err))

    # -- alg=none, both shapes. BOTH of these already threw AuthError before #45 --
    # `_constant_time_equals` compares a 32-byte HMAC against 0 or 9 bytes and loses on the
    # length check -- so a bare `@test_throws AuthError` here would be green theater: it
    # passes against the unfixed code and constrains nothing. The property that is actually
    # new is WHICH rejection fires: the algorithm, before any key is resolved.
    none_empty = string(b64json(Dict("alg" => "none", "typ" => "JWT")), ".", b64json(payload), ".")
    err = caught(() -> Nitro.Auth.decode_jwt(none_empty, secret))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Unsupported JWT algorithm", sprint(showerror, err))

    none_garbage = string(b64json(Dict("alg" => "none", "typ" => "JWT")), ".", b64json(payload), ".bm90LWEtc2ln")
    err = caught(() -> Nitro.Auth.decode_jwt(none_garbage, secret))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Unsupported JWT algorithm", sprint(showerror, err))

    # -- A header with no alg at all is not a free pass either. This one DOES discriminate
    # on the type alone (it was accepted outright before #45), but pin the message too so
    # it matches its neighbours and cannot drift into passing for the wrong reason.
    no_alg = signed(Dict("typ" => "JWT"), payload)
    err = caught(() -> Nitro.Auth.decode_jwt(no_alg, secret))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Unsupported JWT algorithm", sprint(showerror, err))

    # -- A non-string alg must not inherit the malformed-header MethodError class below:
    # `== "HS256"` is false for any type, so this is an ordinary rejection.
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(signed(Dict("alg" => 123, "typ" => "JWT"), payload), secret)

    # -- Offline inspection still parses anything. `verify=false` is the documented
    # escape hatch for reading a token you are not authenticating, so the alg gate lives
    # inside `if verify` and must not reach it.
    @test Nitro.Auth.decode_jwt(confused, secret; verify=false)["sub"] == "42"

    # -- Key id. An unknown kid resolves against no key and must never fall back to a
    # default one; that silent fallback is how a revoked signer keeps working. This held
    # before #45 too -- it is a PIN on existing behavior, not a regression guard for this
    # commit, and it is here because #45 is about locking the guarantees down.
    keyset = Dict("default" => jwtkey("secret-a"), "rotated" => jwtkey("secret-b"))
    ghost = signed(Dict("alg" => "HS256", "typ" => "JWT", "kid" => "ghost"), payload)
    err = caught(() -> Nitro.Auth.decode_jwt(ghost, keyset))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Unknown JWT key id", sprint(showerror, err))

    # -- A JSON kid is whatever the token's author typed. A number used to reach
    # `_resolve_secret`, whose `kid` parameter is itself typed, as a MethodError -- so it
    # fired for a plain STRING secret exactly as it did for a keyset. Auth middleware
    # renders any throw as 401, so this was never an authz hole, but a direct `decode_jwt`
    # caller got an exception type the API does not document.
    numeric_kid = signed(Dict("alg" => "HS256", "typ" => "JWT", "kid" => 123), payload)
    for verifier in (keyset, secret)
        err = caught(() -> Nitro.Auth.decode_jwt(numeric_kid, verifier))
        @test err isa Nitro.Auth.AuthError
        @test occursin("Invalid JWT key id", sprint(showerror, err))
    end
    list_kid = signed(Dict("alg" => "HS256", "typ" => "JWT", "kid" => ["a"]), payload)
    err = caught(() -> Nitro.Auth.decode_jwt(list_kid, keyset))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Invalid JWT key id", sprint(showerror, err))

    # Checked before `verify`, like the three-segment check: a non-string kid is a
    # malformed header, not an algorithm choice, and `with_kid=true` promises a String.
    # This is a REAL behavior change on the offline path -- before #45 this call returned
    # the claims with no error at all -- so the upgrade entry says so rather than claiming
    # `verify=false` is untouched.
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(numeric_kid, keyset; verify=false)

    # -- Same defect class, one level up: neither segment is necessarily a JSON object.
    # A header of `[]` made `get(::Vector{Any}, "alg", nothing)` a MethodError, and a
    # non-object claims segment made `validate_claims(::AbstractDict)` one. Fixing only the
    # kid would have left the class half closed.
    arr = "W10"                                   # base64url of `[]`
    err = caught(() -> Nitro.Auth.decode_jwt(string(arr, ".", b64json(payload), ".x"), secret))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Invalid JWT header", sprint(showerror, err))

    # The claims case, on the three paths that can reach it. Since #314 the claims segment is
    # decoded only AFTER the signature verifies (RFC 7519 §7.2), so on `verify=true` only a
    # secret-holder's token gets as far as the object check; a forged one is rejected by the
    # signature first. This used to be a single forged-token case expecting
    # "Invalid JWT claims" -- that was the pre-#314 order, where the claims were parsed and
    # checked before the MAC.
    err = caught(() -> Nitro.Auth.decode_jwt(signed(Dict("alg" => "HS256"), Any[]), secret))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Invalid JWT claims", sprint(showerror, err))
    forged_arr = string(b64json(Dict("alg" => "HS256")), ".", arr, ".AAAA")
    @test sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(forged_arr, secret))) ==
        "Invalid JWT signature"
    err = caught(() -> Nitro.Auth.decode_jwt(forged_arr, secret; verify=false))
    @test err isa Nitro.Auth.AuthError
    @test occursin("Invalid JWT claims", sprint(showerror, err))

    # The header case is reachable from an attacker-controlled bearer token; the CLAIMS case
    # is not, on `verify=true` -- you cannot reach the claims without first passing the
    # signature check, so an attacker gets "Invalid JWT signature" (above). It is reachable
    # offline, and by a secret-holder. Both must stay AuthError on both paths.
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt("W10.W10.x", secret)
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt("W10.W10.x", secret; verify=false)

    # -- The rest of the same class: the DECODERS are sinks too, and run before the
    # `isa AbstractDict` guards above. `base64url_decode` throws ArgumentError on a bad
    # alphabet or an impossible length, `JSON.parse` on anything that is not JSON. Guarding
    # only the parsed value left the class half closed, and length-dependently so -- which is
    # exactly what makes a partial fix read as complete.
    raw64(str) = replace(replace(replace(Base64.base64encode(Vector{UInt8}(codeunits(str))), '+' => '-'), '/' => '_'), '=' => "")
    good_claims = b64json(payload)
    good_header = b64json(Dict("alg" => "HS256", "typ" => "JWT"))
    # Note which sink each case actually reaches. When these rows were written, the stdlib
    # `base64decode` returned bytes for "!!!!" and "", so only an unpaddable length reached
    # the decoder's own throw. Since #321 the strict `base64url_decode` refuses a bad
    # alphabet too; "" still decodes, to nothing, and fails in `JSON.parse`.
    malformed = [
        ("header unpaddable",     string("x", ".", good_claims, ".x")),      # -> base64url_decode
        ("header bad alphabet",   string("!!!!", ".", good_claims, ".x")),   # -> base64url_decode
        ("header not JSON",       string(raw64("foo"), ".", good_claims, ".x")),
        ("header truncated JSON", string(raw64("{\"alg\":"), ".", good_claims, ".x")),
        ("header empty",          string("", ".", good_claims, ".x")),
    ]
    for (label, tok) in malformed, v in (true, false)
        err = caught(() -> Nitro.Auth.decode_jwt(tok, secret; verify=v))
        @test (label, v, err isa Nitro.Auth.AuthError) == (label, v, true)
        # Pin the message, like every other assertion in this testset: `err isa AuthError`
        # alone is satisfied by any rejection, including one for the wrong reason.
        @test (label, v, occursin("Invalid JWT encoding", sprint(showerror, err))) == (label, v, true)
    end

    # A claims segment that is not JSON is the same sink, reached later: after the signature
    # on `verify=true` (#314, RFC 7519 §7.2). It used to sit in the loop above, expecting
    # "Invalid JWT encoding" on both paths from a forged token -- the pre-#314 order.
    garbage_claims = string(good_header, ".", raw64("foo"))
    signed_garbage = string(garbage_claims, ".",
        Nitro.Crypto.base64url_encode(Nitro.Auth._hmac_sha256(secret, garbage_claims)))
    for (label, tok, v, want) in (
            ("offline",   string(garbage_claims, ".x"), false, "Invalid JWT encoding"),
            ("signed",    signed_garbage,               true,  "Invalid JWT encoding"),
            ("forged",    string(garbage_claims, ".AAAA"), true, "Invalid JWT signature"))
        err = caught(() -> Nitro.Auth.decode_jwt(tok, secret; verify=v))
        @test (label, err isa Nitro.Auth.AuthError) == (label, true)
        @test (label, sprint(showerror, err)) == (label, want)
    end

    # The sharpest instance, and the one that is NOT length-independent: a well-formed
    # header and claims with a one-character signature segment. `base64url_decode("x")`
    # pads to "x===", which `base64decode` refuses -- on the authenticated path. The
    # four-character case is the contrast that makes the point: it decodes fine and reaches
    # the comparison, so it was ALREADY a clean AuthError before this change (a pin), while
    # the one-character case escaped as ArgumentError (a guard).
    #
    # The two carry different messages on purpose. An undecodable signature is what a
    # TRUNCATED token looks like -- a cookie past the 4KB limit, a proxy trimming a header --
    # and sending the operator to check transport rather than key rotation is worth one word.
    #
    # The four-character contrast used to be "!!!!", which the lenient decoder accepted. Since
    # #321 only canonical base64url decodes (RFC 7515 §2), so "!!!!" is an encoding error too,
    # and the contrast is a canonical segment that decodes and then fails the comparison.
    for (sig, want) in (("x", "Invalid JWT signature encoding"), ("!!!!", "Invalid JWT signature encoding"),
                        ("AAAA", "Invalid JWT signature"))
        err = caught(() -> Nitro.Auth.decode_jwt(string(good_header, ".", good_claims, ".", sig), secret))
        @test (sig, err isa Nitro.Auth.AuthError) == (sig, true)
        @test (sig, sprint(showerror, err)) == (sig, want)
    end

    # -- An empty keyset has nothing to fall back to. `first(keys(...))` raised a
    # BoundsError from inside `_resolve_kid`; #45 made it `AuthError("Unknown JWT key id")`.
    # Since #260 an empty keyset is not a keyset at all: lifting it is a named
    # ArgumentError, so it is a configuration error rather than a per-token rejection.
    kidless = Nitro.Auth.encode_jwt(payload, secret)
    err = caught(() -> Nitro.Auth.decode_jwt(kidless, Dict{String, String}()))
    @test err isa ArgumentError
    @test occursin("empty", sprint(showerror, err))

    # -- A valid kid still resolves, and a token signed under one key is not accepted
    # under another key's id. Also a pin on pre-existing behavior; it constrains the
    # kid -> secret mapping, which the alg gate sits directly upstream of.
    rotated = Nitro.Auth.encode_jwt(payload, Nitro.Auth.JWTKeyset("rotated" => jwtkey("secret-b")))
    claims, kid = Nitro.Auth.decode_jwt(rotated, keyset; with_kid=true)
    @test (claims["sub"], kid) == ("42", "rotated")
    mislabeled = signed(Dict("alg" => "HS256", "typ" => "JWT", "kid" => "default"), payload; key = jwtkey("secret-b"))
    @test_throws Nitro.Auth.AuthError Nitro.Auth.decode_jwt(mislabeled, keyset)
end

@testset "one token, one spelling: base64url is decoded strictly (#321)" begin
    caught(f) = try; f(); nothing; catch err; err; end
    # `Crypto`'s decoder, which JWT segments and sealed cookies share since #350.
    decode = Nitro.Crypto.base64url_decode

    # The decoder, directly. Canonical input round-trips at every length remainder ...
    for n in 0:40
        bytes = rand(Random.RandomDevice(), UInt8, n)
        @test decode(Nitro.Crypto.base64url_encode(bytes)) == bytes
    end
    # ... and every other spelling of the same bytes is refused. "QQ" is 0x41; "QR" differs
    # only in the 4 bits the decoder discards, and "QQ==" is the padded form.
    @test decode("QQ") == [0x41]
    for bad in ("QR", "QQ==", "QQ=", "Q", "+/8", "-_8=", "QQ\n", "Q Q", "é")
        @test (bad, caught(() -> decode(bad)) isa ArgumentError) == (bad, true)
    end

    # The decoder checks the discarded bits arithmetically. Hold it to the DEFINITION of
    # canonical -- decode leniently, re-encode, compare -- over every input of up to three
    # characters drawn from the alphabet plus the three characters the old decoder also
    # took. Past three, a segment is whole 4-character groups plus one of these tails, so
    # this covers every case the last-character rule can meet.
    url = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    function canonical(s)
        all(in(url), s) || return false
        r = mod(ncodeunits(s), 4)
        r == 1 && return false
        lenient = Base64.base64decode(replace(s, '-' => '+', '_' => '/') * "="^(r == 0 ? 0 : 4 - r))
        return Nitro.Crypto.base64url_encode(lenient) == s
    end
    disagreements = String[]
    accepted = 0
    for n in 0:3, t in Iterators.product(ntuple(_ -> collect(url * "+/="), n)...)
        s = String(collect(Char, t))
        ok = caught(() -> decode(s)) === nothing
        accepted += ok
        ok == canonical(s) || push!(disagreements, s)
    end
    @test disagreements == String[]
    # And the canonical set itself, counted independently of both: "", 64 * 4 two-character
    # strings (4 free bits in the last character), 64^2 * 16 three-character ones (2 free bits).
    @test accepted == 1 + 64 * 4 + 64^2 * 16

    # End to end. The old decoder mapped `+/` to `-_`, padded, and ignored the discarded
    # bits, so all of these verified as the SAME token -- defeating any denylist or replay
    # cache keyed on the token string. Search for a signature holding a `-` or `_`, so the
    # standard-alphabet spelling actually differs from the canonical one.
    secret = jwtkey("secret-a")
    token = ""
    for n in 1:10_000
        token = Nitro.Auth.encode_jwt(Dict("sub" => "42", "n" => n), secret; expires_in = 3600)
        any(in("-_"), last(split(token, '.'))) && break
    end
    head, claims, sig = split(token, '.')
    @test any(in("-_"), sig)
    @test Nitro.Auth.decode_jwt(token, secret)["sub"] == "42"

    # A 32-byte MAC is 43 characters, the last carrying 4 data bits and 2 discarded ones: it
    # has exactly 3 twins.
    @test ncodeunits(sig) == 43
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    position = findfirst(==(sig[end]), alphabet) - 1
    twins = [string(sig[1:end-1], alphabet[(position & ~3) + k + 1]) for k in 0:3 if (position & ~3) + k != position]
    @test length(twins) == 3

    variants = vcat(
        [("discarded-bits twin $t", t) for t in twins],
        [("padded", sig * "="),
         ("standard alphabet", replace(sig, '-' => '+', '_' => '/'))])
    for (label, variant) in variants
        forged = string(head, ".", claims, ".", variant)
        err = caught(() -> Nitro.Auth.decode_jwt(forged, secret))
        @test (label, err isa Nitro.Auth.AuthError) == (label, true)
        @test (label, sprint(showerror, err)) == (label, "Invalid JWT signature encoding")
        # And through the validator auth middleware calls.
        @test (label, caught(() -> Nitro.Auth.jwt_validator(secret)(forged)) isa Nitro.Auth.AuthError) == (label, true)
    end

    # The header and claims segments are held to the same rule: padding them is refused
    # before the signature is looked at, on the inspection path too.
    padded_claims = string(head, ".", claims, "=", ".", sig)
    @test sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(padded_claims, secret; verify = false))) ==
        "Invalid JWT encoding"
    padded_head = string(head, "=.", claims, ".", sig)
    @test sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(padded_head, secret))) == "Invalid JWT encoding"
end

@testset "the single-pass base64url codec agrees with the stdlib (#432)" begin
    # Both directions used to be built on stdlib `Base64`; they are now one pass each. Hold
    # them to a reference that still IS the stdlib: for decode, the translate-and-pad decoder
    # this replaced, kept here verbatim; for encode, `base64encode` with the alphabet swapped
    # and the padding dropped. Same bytes on success, same message on refusal.
    function reference_decode(data::AbstractString)
        units = codeunits(data)
        count = length(units)
        remainder = mod(count, 4)
        remainder == 1 && throw(ArgumentError("not base64url: impossible length"))
        standard = Vector{UInt8}(undef, remainder == 0 ? count : count + 4 - remainder)
        last_value = 0x00
        for (index, byte) in enumerate(units)
            last_value, translated = if UInt8('A') <= byte <= UInt8('Z')
                byte - UInt8('A'), byte
            elseif UInt8('a') <= byte <= UInt8('z')
                byte - UInt8('a') + 0x1a, byte
            elseif UInt8('0') <= byte <= UInt8('9')
                byte - UInt8('0') + 0x34, byte
            elseif byte == UInt8('-')
                0x3e, UInt8('+')
            elseif byte == UInt8('_')
                0x3f, UInt8('/')
            else
                throw(ArgumentError("not base64url"))
            end
            standard[index] = translated
        end
        discarded = remainder == 2 ? 0x0f : remainder == 3 ? 0x03 : 0x00
        last_value & discarded == 0x00 || throw(ArgumentError("not canonical base64url"))
        for index in (count + 1):length(standard)
            standard[index] = UInt8('=')
        end
        return Base64.base64decode(standard)
    end
    reference_encode(bytes) = replace(Base64.base64encode(bytes), '+' => '-', '/' => '_', '=' => "")
    outcome(f, s) = try; f(s); catch err; err isa ArgumentError ? err.msg : rethrow(); end

    encode = Nitro.Crypto.base64url_encode
    decode = Nitro.Crypto.base64url_decode
    rng = Random.RandomDevice()
    url = collect("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    junk = collect("=+/ \t\n.!\0é€")

    encode_mismatches = Int[]
    decode_mismatches = String[]
    for _ in 1:2_000
        # Round trips at every length class, past several whole groups.
        bytes = rand(rng, UInt8, rand(rng, 0:300))
        encoded = encode(bytes)
        (encoded == reference_encode(bytes) && decode(encoded) == bytes) || push!(encode_mismatches, length(bytes))
        # Random alphabet strings: most tails are non-canonical, and 1 in 4 lengths impossible.
        s = String(rand(rng, url, rand(rng, 0:40)))
        outcome(decode, s) == outcome(reference_decode, s) || push!(decode_mismatches, s)
        # A SubString takes the same path as a String.
        outcome(decode, SubString(s, 1)) == outcome(reference_decode, s) || push!(decode_mismatches, s)
        # One byte outside the alphabet, anywhere: padding, the standard alphabet, whitespace,
        # NUL, and multi-byte UTF-8.
        chars = rand(rng, url, rand(rng, 1:40))
        chars[rand(rng, eachindex(chars))] = rand(rng, junk)
        t = String(chars)
        outcome(decode, t) == outcome(reference_decode, t) || push!(decode_mismatches, t)
    end
    @test encode_mismatches == Int[]
    @test decode_mismatches == String[]

    # Every string type decodes as its UTF-8 bytes, not as its own code units.
    @test decode(Test.GenericString("Zm8")) == decode("Zm8") == b"fo"
    # The encoder takes any byte vector, a view included.
    @test encode(view(b"foobar", 2:5)) == reference_encode(b"ooba")

    # The point of #432: a JWT-claims-sized segment is the output buffer and little else.
    # It was ~2.3 KB and 23 allocations through the stdlib pipe.
    # Each the minimum of 5 runs (`allocs`, #511).
    segment = encode(rand(rng, UInt8, 88))
    bytes = rand(rng, UInt8, 88)
    @testset let decoding = allocs(() -> decode(segment)), encoding = allocs(() -> encode(bytes))
        @test decoding.bytes < 512
        @test encoding.bytes < 512
    end
end

@testset "a critical header extension is refused (#321)" begin
    caught(f) = try; f(); nothing; catch err; err; end
    secret = jwtkey("secret-a")
    seg(x) = Nitro.Crypto.base64url_encode(Vector{UInt8}(codeunits(JSON.json(x))))
    function signed(header)
        input = string(seg(header), ".", seg(Dict("sub" => "42", "exp" => NOW_TS + 3600)))
        return string(input, ".", Nitro.Crypto.base64url_encode(Nitro.Auth._hmac_sha256(secret, input)))
    end

    # Control: a correctly signed token with no `crit` verifies.
    @test Nitro.Auth.decode_jwt(signed(Dict("alg" => "HS256", "typ" => "JWT")), secret)["sub"] == "42"

    # RFC 7515 §4.1.11: an extension the recipient does not understand MUST be rejected.
    # Nitro understands none, so every shape is refused -- well-formed, empty, and malformed.
    # Each of these is validly signed, so before #321 every one was ACCEPTED.
    for crit in (["exp"], ["b64"], Any[], "exp", 1, nothing)
        tok = signed(Dict("alg" => "HS256", "typ" => "JWT", "crit" => crit, "exp" => 0, "b64" => false))
        err = caught(() -> Nitro.Auth.decode_jwt(tok, secret))
        @test (crit, err isa Nitro.Auth.AuthError) == (crit, true)
        @test (crit, sprint(showerror, err)) == (crit, "Unsupported critical JWT header extension")
        @test (crit, caught(() -> Nitro.Auth.jwt_validator(secret)(tok)) isa Nitro.Auth.AuthError) == (crit, true)
        # Offline inspection still parses it, as it does an unsupported `alg`.
        @test (crit, Nitro.Auth.decode_jwt(tok, secret; verify = false)["sub"]) == (crit, "42")
    end
end

@testset "the JWT hot path: strict header, viewed signing input, bounded allocations (#449, #456)" begin
    caught(f) = try; f(); nothing; catch err; err; end
    secret = jwtkey("secret-a")
    raw64(str) = Nitro.Crypto.base64url_encode(codeunits(str))
    sign(input) = string(input, ".", Nitro.Crypto.base64url_encode(Nitro.Auth._hmac_sha256(secret, input)))
    claims64 = raw64(JSON.json(Dict("sub" => "42", "exp" => NOW_TS + 3600)))

    # RFC 7515 §5.2: the header must be a COMPLETELY valid JSON object, including the members
    # Nitro never reads. #449 tried parsing it into a struct of the three it does read, which
    # (up to JSON.jl 1.11) skipped the rest without checking their escapes, so the escape rows
    # here parsed. Each is validly signed, so the refusal is the parser's and nothing else's.
    for header in ("""{"alg":"HS256","typ":"J\\WT"}""",
                   """{"alg":"HS256","x":"\\u035"}""",
                   """{"alg":"HS256","x":[1,}""",
                   """{"alg":"HS256","x":"tab\there"}""")
        tok = sign(string(raw64(header), ".", claims64))
        @test (header, sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(tok, secret)))) ==
            (header, "Invalid JWT encoding")
        @test (header, sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(tok, secret; verify = false)))) ==
            (header, "Invalid JWT encoding")
    end

    # The signature is checked over a VIEW of the token's own prefix rather than a rebuilt
    # `header.claims` string. A claims segment ending in a multi-byte character puts the
    # view's last byte mid-character; it must still end on a character boundary and reach
    # the signature check, not throw a StringIndexError on the way.
    good = Nitro.Auth.encode_jwt(Dict("sub" => "42"), secret; expires_in = 3600)
    head, body, sig = split(good, '.')
    for tail in ("é", "€", "𝄞")
        forged = string(head, ".", body, tail, ".", sig)
        err = caught(() -> Nitro.Auth.decode_jwt(forged, secret))
        @test (tail, err isa Nitro.Auth.AuthError) == (tail, true)
        @test (tail, sprint(showerror, err)) == (tail, "Invalid JWT signature")
        # A forgery fails the MAC whatever bytes the view covers, so the case above only
        # catches an exception. This one is SIGNED over the non-ASCII tail: a view that
        # stopped short of the last character would MAC different bytes and say "Invalid
        # JWT signature". Covering exactly the signed bytes, it passes the MAC and is refused
        # by the claims decode instead.
        signed_tail = sign(string(head, ".", body, tail))
        @test (tail, sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(signed_tail, secret)))) ==
            (tail, "Invalid JWT encoding")
    end
    # An empty claims segment makes the view just `header.`. Its signature verifies -- so the
    # refusal is the empty claims JSON, after the MAC, not "Invalid JWT signature".
    empty_claims = caught(() -> Nitro.Auth.decode_jwt(sign(string(head, ".")), secret))
    @test sprint(showerror, empty_claims) == "Invalid JWT encoding"

    # The token is split by locating its two dots rather than by `split` (#456). `split` is the
    # reference: for every token with exactly two dots the segments must be byte-identical to
    # its, and every other token must be "Invalid JWT format". The corpus puts multi-byte and
    # invalid-UTF-8 characters on both sides of each dot, where a segment boundary computed one
    # byte short of the dot would land mid-character and throw StringIndexError instead.
    segments_of(t) = try; Nitro.Auth._jwt_segments(t); catch err; err; end
    for t in ("", ".", "..", "...", "abc", "a.b", "a.b.c", "a.b.c.d", "a..c", "..c", "a..", ".b.",
              "é.€.𝄞", "aé.b€.c𝄞", "é..", "..𝄞", "a\xff.\x80b.c\xc3", "\xe2\x82.b.c", "a.b.c.é.")
        expected = count(==('.'), t) == 2 ? Tuple(split(t, '.')) : "Invalid JWT format"
        got = segments_of(t)
        got isa Exception && (got = sprint(showerror, got))
        @test (t, got) == (t, expected)
    end
    # And through the decoder, a multi-byte character ending the HEADER or the SIGNATURE (the
    # claims-segment case is above) is a typed refusal, never a StringIndexError.
    for tail in ("é", "€", "𝄞")
        err = caught(() -> Nitro.Auth.decode_jwt(string(head, tail, ".", body, ".", sig), secret))
        @test (tail, sprint(showerror, err)) == (tail, "Invalid JWT encoding")
        err = caught(() -> Nitro.Auth.decode_jwt(string(good, tail), secret))
        @test (tail, sprint(showerror, err)) == (tail, "Invalid JWT signature encoding")
    end

    # `_claim_int` is compiled once for `Any` and tests a concrete `Int` before the abstract
    # spellings (#456). Each spelling it accepted before still means the same number, and each
    # it refused is still refused.
    claim_int(v) = try; Nitro.Auth._claim_int(v, "exp"); catch err; sprint(showerror, err); end
    for (value, expected) in ((NOW_TS, NOW_TS), (Int32(7), 7), (UInt8(9), 9),
                              (5.9, 5), (-5.9, -5), ("123", 123), ("1.5", "Invalid exp claim"),
                              ("", "Invalid exp claim"), (nothing, "Invalid exp claim"),
                              (Any[1], "Invalid exp claim"), (Dict("a" => 1), "Invalid exp claim"),
                              (true, "Invalid exp claim"), (false, "Invalid exp claim"))
        @test (value, claim_int(value)) == (value, expected)
    end
    @test Base.return_types(Nitro.Auth._claim_int, (Any, String)) == [Int]

    # The validator a bearer request runs, held to #449's targets: under 4 KB AND under 50
    # allocations per token. Measured on a realistic token -- seven claims, the shape the
    # numbers below come from -- because a three-claim one was already under 50 before #456.
    # It was ~11.7 KB / 176 before #432/#449, ~2.4 KB / 54 after them, and ~1.8 KB / 41 after
    # #456 (Julia 1.12). 50 rather than the measured value, so a Julia release that moves a few
    # allocations does not fail it. The minimum of 5 runs (`allocs`, #511), because both counters
    # are process-wide: another task allocating mid-measurement is charged to this call.
    validator = Nitro.Auth.jwt_validator(secret)
    typical = Nitro.Auth.encode_jwt(Dict("sub" => "42", "iss" => "https://issuer.example",
                                         "aud" => "api", "role" => "admin", "name" => "Ada"),
                                    secret; expires_in = 3600)
    @testset let validating = allocs(() -> validator(typical))
        @test validating.bytes < 4_096
        @test validating.count < 50
    end
end

@testset "iss and aud checks: what they accept, and their cost (#837)" begin
    # `validate_claims` takes a String / Vector{Any}-of-String `iss`/`aud` without a dynamic call
    # or an allocation, and hands every other shape to the original expression. These rows pin
    # what that expression accepts -- each is the answer it gave before the fast path existed --
    # so the fast path cannot change it.
    accepts(claims; kw...) = try
        Nitro.Auth.validate_claims(Dict{String, Any}(claims...); kw...)
        true
    catch err
        err isa Nitro.Auth.AuthError || rethrow()
        false
    end
    base = ["exp" => NOW_TS + 60]
    aud_rows = [
        # (claim aud,                 audience,                     accepted)
        ("api",                       "api",                        true),
        ("api",                       "web",                        false),
        ("api",                       SubString("xapix", 2, 4),     true),
        (Any["web", "api"],           "api",                        true),
        (Any["web", "admin"],         "api",                        false),
        (Any[],                       "api",                        false),
        (Any["web", 7],               "7",                          true),   # non-string item: its `string`
        (Any["web", 7],               "api",                        false),
        (Any[7, "api"],               "api",                        true),
        (7,                           "7",                          true),   # scalar non-string claim
        (nothing,                     "api",                        false),
        ("api",                       ["web", "api"],               true),   # several expected
        (Any["x", "api"],             ("web", "api"),               true),
        ("api",                       Set(["api"]),                 true),
        ("api",                       String[],                     false),  # nothing expected: refused
    ]
    for (claim, audience, accepted) in aud_rows
        claims = claim === nothing ? base : [base; "aud" => claim]
        @test (claim, audience, accepts(claims; audience)) == (claim, audience, accepted)
    end
    # A missing `aud` claim is refused like any other mismatch.
    @test !accepts(base; audience = "api")

    iss_rows = [
        ("https://issuer.example", "https://issuer.example",                 true),
        ("https://issuer.example", "https://other.example",                  false),
        ("https://issuer.example", SubString("xhttps://issuer.examplex", 2, 23), true),
        (7,                        "7",                                      false),  # `==`, not `string`
        (7,                        7,                                        true),
        (nothing,                  "https://issuer.example",                 false),
    ]
    for (claim, issuer, accepted) in iss_rows
        claims = claim === nothing ? base : [base; "iss" => claim]
        @test (claim, issuer, accepts(claims; issuer)) == (claim, issuer, accepted)
    end

    # The cost: a decoded service token's claims, checked against a String issuer and audience,
    # and against an audience list in the token. No allocation at all; before #837 the two checks
    # were all 6 of `validate_claims`' allocations.
    service = Dict{String, Any}("iss" => "https://issuer.example", "aud" => "api", "sub" => "svc",
                                "exp" => NOW_TS + 60, "iat" => NOW_TS)
    listed = merge(service, Dict{String, Any}("aud" => Any["web", "api"]))
    check(claims) = Nitro.Auth.validate_claims(claims; issuer = "https://issuer.example", audience = "api")
    @testset let scalar = allocs(() -> check(service)), list = allocs(() -> check(listed))
        @test scalar.count == 0
        @test list.count == 0
    end
end

# A `dicttype` whose constructor throws, in a parser handed to `_jwt_segment_json`: it runs inside
# that function's `try`, which is
# the only way left to reach that block with something other than an `ArgumentError` now that
# the header cap and the depth bound answer a deep token first.
struct JWTBoomDict <: AbstractDict{String, Any} end
JWTBoomDict() = throw(OutOfMemoryError())

@testset "JWT header cap; claims decoded only after the signature (#314)" begin
    # An unsigned token used to reach TWO recursive-descent JSON parses before the MAC, and a
    # 4.1 KB `[[[…` header overflowed the stack. Now: the header segment is capped, every
    # segment's JSON is depth-bounded, and the claims wait for the signature. Each assertion
    # below fails against the pre-#314 decoder -- the deep-input overflow itself is exercised
    # in a subprocess, in test/bodyparser_tests.jl.
    secret = jwtkey("secret-a")
    raw64(str) = Nitro.Crypto.base64url_encode(Vector{UInt8}(codeunits(str)))
    b64json(data) = raw64(JSON.json(data))
    sign(input; key = secret) = string(input, ".", Nitro.Crypto.base64url_encode(Nitro.Auth._hmac_sha256(key, input)))
    payload = Dict("sub" => "42", "exp" => NOW_TS + 3600)
    caught(f) = try; f(); nothing; catch err; err; end
    msg(f) = (err = caught(f); err isa Nitro.Auth.AuthError ? sprint(showerror, err) : err)

    # -- The cap, on a GENUINELY signed token, so what rejects it is the size and nothing
    # else. 768 bytes of header JSON encode to exactly 1024 base64url characters; 769, to 1026.
    padded(n) = Dict("alg" => "HS256", "typ" => "JWT", "x" => "a"^n)
    base = ncodeunits(JSON.json(padded(0)))
    at_cap = sign(string(b64json(padded(768 - base)), ".", b64json(payload)))
    over_cap = sign(string(b64json(padded(769 - base)), ".", b64json(payload)))
    @test ncodeunits(first(split(at_cap, '.'))) == 1024
    @test ncodeunits(first(split(over_cap, '.'))) == 1026
    for v in (true, false)
        @test Nitro.Auth.decode_jwt(at_cap, secret; verify=v)["sub"] == "42"
        @test (v, msg(() -> Nitro.Auth.decode_jwt(over_cap, secret; verify=v))) ==
            (v, "Invalid JWT header: longer than 1024 bytes")
    end

    # -- Claims nested past the bound. 601 levels parse fine unbounded, so the first two
    # discriminate: a signed token's claims are decoded and rejected, and so are an offline
    # decode's. The forged case would read "Invalid JWT signature" unbounded too; it is here
    # to pin the ORDER -- once the bound exists, only claims-after-signature keeps it a
    # signature failure rather than "Invalid JWT encoding".
    deep_claims = raw64("{\"a\":" * repeat("[", 600) * repeat("]", 600) * "}")
    header = b64json(Dict("alg" => "HS256", "typ" => "JWT"))
    @test msg(() -> Nitro.Auth.decode_jwt(sign(string(header, ".", deep_claims)), secret)) ==
        "Invalid JWT encoding"
    @test msg(() -> Nitro.Auth.decode_jwt(string(header, ".", deep_claims, ".x"), secret; verify=false)) ==
        "Invalid JWT encoding"
    @test msg(() -> Nitro.Auth.decode_jwt(string(header, ".", deep_claims, ".AAAA"), secret)) ==
        "Invalid JWT signature"

    # -- A header nested past the bound cannot fit under the cap (513 levels need 1,026 bytes
    # of JSON; 1024 encoded bytes decode to 768), so the cap is what answers an oversized one.
    # #314's own 4,149-byte token is deliberately NOT replayed here: if the cap and the bound
    # both regressed it would overflow this worker. It runs in a disposable child instead --
    # the AUTH_REPRO and AUTH_COOKIE steps in test/bodyparser_tests.jl.

    # -- `encode_jwt` does not mint what `decode_jwt` refuses. Only a keyset's kid can grow
    # the header; 800 characters is past the cap, 100 is nowhere near it.
    err = caught(() -> Nitro.Auth.encode_jwt(payload, Nitro.Auth.JWTKeyset("k"^800 => jwtkey("secret-z"))))
    @test err isa ArgumentError
    @test occursin("1024", sprint(showerror, err))
    @test !occursin("k"^800, sprint(showerror, err))
    fits = Nitro.Auth.JWTKeyset("k"^100 => jwtkey("secret-z"))
    @test Nitro.Auth.decode_jwt(Nitro.Auth.encode_jwt(payload, fits), fits)["sub"] == "42"

    # -- The segment decoder's allow-list: an `ArgumentError` (bad base64, bad or too-deep
    # JSON) is "Invalid JWT encoding"; anything else is not a bad token and goes through
    # (#254). A real overflow used to pin this from the bearer path; the cap now answers that
    # token first, so pin it from inside the guarded block instead.
    boom_parse(buf; max_fields) =
        Nitro.Core.Util.BodyParsers._parse_json_bounded(buf; max_fields, dicttype = JWTBoomDict)
    @test_throws OutOfMemoryError Nitro.Auth._jwt_segment_json(boom_parse, raw64("{}"))
    @test msg(() -> Nitro.Auth._jwt_segment_json("!")) == "Invalid JWT encoding"
    @test msg(() -> Nitro.Auth._jwt_segment_json(raw64(repeat("[", 513)))) == "Invalid JWT encoding"
end

@testset "kid-less tokens try every key in the keyset (#253)" begin
    caught(f) = try; f(); nothing; catch err; err; end
    NOW_TS = trunc(Int, time())
    payload = Dict("sub" => "42", "exp" => NOW_TS + 3600)
    keyset = Dict("default" => jwtkey("secret-a"), "rotated" => jwtkey("secret-b"))

    # -- The issue's own repro, inverted into an assertion. A foreign issuer's kid-less
    # token signed with the NON-default key used to be rejected as "Invalid JWT
    # signature" -- live for the whole of a rotation window, and with a diagnostic that
    # sent the operator to check the shared secret and clock skew.
    kidless_rotated = Nitro.Auth.encode_jwt(payload, jwtkey("secret-b"))
    claims, kid = Nitro.Auth.decode_jwt(kidless_rotated, keyset; with_kid=true)
    @test (claims["sub"], kid) == ("42", "rotated")

    # -- Ordering. Trial order is only observable through `decode_jwt` when two entries
    # hold the same HMAC key, and since #260 no keyset can: `JWTKeyset` refuses that shape
    # on every path, not only in `jwt_validator`. So the order is pinned where it is now
    # decided -- the candidate list, fixed once at construction: the signing key first,
    # then the rest by kid. Reverse the sort, or stop putting the signing key first, and
    # these fail.
    trial_order(ks) = [candidate.kid for candidate in Nitro.Auth._verify_candidates(Nitro.Auth.JWTKeyset(ks), nothing)]
    @test trial_order(Dict("zulu" => jwtkey("s1"), "default" => jwtkey("s2"), "alpha" => jwtkey("s3"))) == ["default", "alpha", "zulu"]
    @test trial_order(Nitro.Auth.JWTKeyset("zulu" => jwtkey("s1"); verify = ["bravo" => jwtkey("s2"), "alpha" => jwtkey("s3")])) ==
        ["zulu", "alpha", "bravo"]

    # -- And the ordinary case still resolves: a kid-less token signed with the default key.
    kidless_default = Nitro.Auth.encode_jwt(payload, jwtkey("secret-a"))
    @test Nitro.Auth.decode_jwt(kidless_default, keyset; with_kid=true)[2] == "default"

    # -- The message names key selection ONLY when key selection was in play. One
    # candidate keeps the old wording byte for byte, so the overwhelmingly common
    # single-key and string-secret cases do not churn.
    for (label, key) in (("single-key keyset", Dict("only" => jwtkey("secret-z"))), ("string secret", jwtkey("secret-z")))
        err = caught(() -> Nitro.Auth.decode_jwt(kidless_rotated, key))
        @test (label, sprint(showerror, err)) == (label, "Invalid JWT signature")
    end
    err = caught(() -> Nitro.Auth.decode_jwt(kidless_rotated, Dict("default" => jwtkey("x"), "b" => jwtkey("y"))))
    @test sprint(showerror, err) == "No key in the JWT keyset verified this token"

    # -- A token that NAMES its key gets that key and no other: no trial loop, so a
    # forged kid-bearing token still costs exactly one HMAC, and a token signed under
    # one key is still not accepted under another key's id.
    mislabeled = Nitro.Auth.encode_jwt(payload, Dict("default" => jwtkey("secret-b")))
    err = caught(() -> Nitro.Auth.decode_jwt(mislabeled, keyset))
    @test sprint(showerror, err) == "Invalid JWT signature"
    err = caught(() -> Nitro.Auth.decode_jwt(mislabeled, Dict("elsewhere" => jwtkey("secret-b"))))
    @test sprint(showerror, err) == "Unknown JWT key id"

    # -- Error ORDERING: candidates resolve before the signature is base64-decoded, so an
    # unknown kid is reported as such and not pre-empted by a signature that also happens
    # to be malformed. One token, two keysets, two different answers -- move the `provided`
    # decode above the candidate resolution in `decode_jwt` and the first line fails.
    parts = split(Nitro.Auth.encode_jwt(payload, Nitro.Auth.JWTKeyset("rotated" => jwtkey("secret-b"))), '.')
    undecodable = string(parts[1], ".", parts[2], ".x")
    @test sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(undecodable, Dict("elsewhere" => jwtkey("s"))))) ==
        "Unknown JWT key id"
    @test sprint(showerror, caught(() -> Nitro.Auth.decode_jwt(undecodable, keyset))) ==
        "Invalid JWT signature encoding"

    # -- Pins from #252. The empty keyset is still refused, but since #260 as a named
    # ArgumentError from the lift -- an empty keyset is a configuration error, not a token
    # that failed to verify. A non-keyset secret is still an ArgumentError.
    err = caught(() -> Nitro.Auth.decode_jwt(kidless_rotated, Dict{String, String}()))
    @test err isa ArgumentError
    @test_throws ArgumentError Nitro.Auth.decode_jwt(kidless_rotated, 42)

    # -- verify=false bypasses key selection entirely and passes the RAW header kid
    # through, unverified. `_verify_candidates` is never reached.
    labelled = Nitro.Auth.encode_jwt(payload, Nitro.Auth.JWTKeyset("not-in-any-keyset" => jwtkey("secret-b")))
    @test Nitro.Auth.decode_jwt(labelled, keyset; verify=false, with_kid=true)[2] == "not-in-any-keyset"

    # -- The principal reports the key that actually verified, which is what makes
    # `identity_from=:kid` honest for a kid-less token rather than a "default" guess.
    validator = Nitro.Auth.jwt_validator(keyset)
    @test validator(kidless_rotated).kid == "rotated"
    signer = Nitro.Auth.jwt_validator(keyset; identity_from=:kid)(kidless_rotated)
    @test (signer.id, signer.kid, signer.source) == ("rotated", "rotated", :kid)
end

@testset "a keyset refuses duplicate secrets on every path (#253, #260)" begin
    caught(f) = try; f(); nothing; catch err; err; end
    # Trial order is only observable when two entries hold the SAME secret -- and then
    # the same token attributes to a different signer run to run. #253 refused that in
    # `jwt_validator`; since #260 `JWTKeyset` owns the check, so a direct `decode_jwt`
    # caller is covered too instead of bypassing it.
    token = Nitro.Auth.encode_jwt(Dict("sub" => "42"), jwtkey("s"))
    for (label, entry) in (
            ("jwt_validator", ks -> Nitro.Auth.jwt_validator(ks)),
            ("decode_jwt", ks -> Nitro.Auth.decode_jwt(token, ks)),
            ("JWTKeyset", ks -> Nitro.Auth.JWTKeyset(ks)))
        err = caught(() -> entry(Dict("default" => jwtkey("s"), "bravo" => jwtkey("s"))))
        @test (label, err isa ArgumentError) == (label, true)
        msg = sprint(showerror, err)
        @test (label, occursin("\"default\"", msg) && occursin("\"bravo\"", msg)) == (label, true)
    end

    # String equality is the WRONG equivalence: HMAC-SHA256 pre-hashes any key past its
    # 64-byte block, so `K` and `sha256(K)` are one key, and zero-padding makes `"a"` and
    # `"a\0"` one key. Both are textually distinct and both must still be refused --
    # otherwise a holder of one entry's secret authenticates as the other entry.
    long_key = repeat("abcdefghij", 10)
    @test caught(() -> Nitro.Auth.jwt_validator(
        Dict("default" => long_key, "short" => String(SHA.sha256(long_key))))) isa ArgumentError
    @test caught(() -> Nitro.Auth.jwt_validator(Dict("default" => jwtkey("a"), "padded" => jwtkey("a") * "\0"))) isa ArgumentError

    # A keyset whose keys are neither String nor Symbol could never resolve a header kid,
    # so every request would 401 with no startup signal. Refused, with a named error.
    err = caught(() -> Nitro.Auth.jwt_validator(Dict(1 => jwtkey("s1"), 2 => jwtkey("s2"))))
    @test err isa ArgumentError
    @test occursin("a kid must be a String or Symbol", sprint(showerror, err))
    @test Nitro.Auth.jwt_validator(Dict(:default => jwtkey("s1"), :bravo => jwtkey("s2"))) isa Function

    # A `Vector{UInt8}` value is refused WITHOUT being read. `String(::Vector{UInt8})`
    # takes ownership and empties the buffer, so merely inspecting such a keyset would
    # blank every secret -- after which a token signed with "" authenticates as any kid.
    # The assertion that matters is the second one: the caller's bytes survive. #253 only
    # closed this for `jwt_validator`; the direct `decode_jwt` path read the value through
    # `_lookup_key` until #260 deleted it.
    for (label, entry) in (
            ("jwt_validator", ks -> Nitro.Auth.jwt_validator(ks)),
            ("decode_jwt", ks -> Nitro.Auth.decode_jwt(token, ks)),
            ("encode_jwt", ks -> Nitro.Auth.encode_jwt(Dict("sub" => "1"), ks)))
        bytes = Dict("default" => Vector{UInt8}(codeunits("real-prod-secret")),
                     "old"     => Vector{UInt8}(codeunits("real-old-secret")))
        err = caught(() -> entry(bytes))
        @test (label, err isa ArgumentError) == (label, true)
        @test (label, bytes["default"] == codeunits("real-prod-secret") &&
                      bytes["old"] == codeunits("real-old-secret")) == (label, true)
    end

    # Distinct secrets, a single-key keyset, and a plain string secret are unaffected.
    @test Nitro.Auth.jwt_validator(Dict("default" => jwtkey("s1"), "bravo" => jwtkey("s2"))) isa Function
    @test Nitro.Auth.jwt_validator(Dict("only" => jwtkey("s"))) isa Function
    @test Nitro.Auth.jwt_validator(jwtkey("s")) isa Function
end

@testset "the signing key is the keyset's to say, not the call site's (#253, #260)" begin
    caught(f) = try; f(); nothing; catch err; err; end
    payload = Dict("sub" => "42")

    # -- #260's acceptance test. #253 guarded "which key signs?" with an ArgumentError in
    # `_signing_kid` for a multi-key keyset with no "default" and no `kid=`. A `JWTKeyset`
    # has exactly one signing key by construction, so the helper -- and `kid=` -- are gone.
    @test !isdefined(Nitro.Auth, :_signing_kid)
    @test !isdefined(Nitro.Auth, :_resolve_secret)
    @test !isdefined(Nitro.Auth, :_lookup_key)
    @test_throws MethodError Nitro.Auth.encode_jwt(payload, Dict("only" => jwtkey("s1")); kid="only")

    # The ambiguous Dict is now refused where it is LIFTED -- once, at configuration --
    # and the message names both ways out.
    err = caught(() -> Nitro.Auth.encode_jwt(payload, Dict("alpha" => jwtkey("s1"), "bravo" => jwtkey("s2"))))
    @test err isa ArgumentError
    msg = sprint(showerror, err)
    @test occursin("no \"default\"", msg) && occursin("JWTKeyset(", msg)

    # -- Every keyset that can exist signs, and stamps the key it used.
    header_kid(tok) = get(
        JSON.parse(String(Nitro.Crypto.base64url_decode(split(tok, '.')[1]))), "kid", nothing)

    @test header_kid(Nitro.Auth.encode_jwt(payload, Dict("only" => jwtkey("s1")))) == "only"
    @test header_kid(Nitro.Auth.encode_jwt(payload, Dict("default" => jwtkey("s1"), "other" => jwtkey("s2")))) == "default"
    @test header_kid(Nitro.Auth.encode_jwt(payload,
        Nitro.Auth.JWTKeyset("bravo" => jwtkey("s2"); verify = ["alpha" => jwtkey("s1")]))) == "bravo"
    # A plain string secret stamps no kid at all.
    @test header_kid(Nitro.Auth.encode_jwt(payload, jwtkey("s1"))) === nothing

    # An empty keyset is a named configuration error, not a BoundsError (#45).
    err = caught(() -> Nitro.Auth.encode_jwt(payload, Dict{String, String}()))
    @test err isa ArgumentError
    @test occursin("empty", sprint(showerror, err))
end

@testset "jwt_validator warn_claims observability tier (#134)" begin
    caught(f) = try; f(); nothing; catch err; err; end
    # A registry of issuers: every key verifies, and one has to be named the signer (#260).
    secrets = Dict("issuer-a" => jwtkey("secret-a"), "issuer-b" => jwtkey("secret-b"))
    keyset = Nitro.Auth.JWTKeyset("issuer-a" => jwtkey("secret-a"); verify = ["issuer-b" => jwtkey("secret-b")])
    # Sign AS one issuer: a one-key keyset whose signing key is that issuer.
    as_issuer(kid) = Nitro.Auth.JWTKeyset(kid => secrets[kid])
    # `Base.CoreLogging`, not `using Logging` -- Logging is not a test dependency.
    records(f; min_level = Base.CoreLogging.Debug) = begin
        logger = Test.TestLogger(min_level = min_level)
        Base.CoreLogging.with_logger(logger) do; f(); end
        logger.logs
    end
    at(logs, level) = filter(r -> r.level == level, logs)
    kv(record) = Dict(record.kwargs)

    subless(kid) = Nitro.Auth.encode_jwt(Dict("iss" => "legacy-idp"), as_issuer(kid); expires_in=3600)

    @testset "warns once per (claim, kid, iss), debugs every time" begin
        validator = Nitro.Auth.jwt_validator(keyset; warn_claims=["sub"])
        token = subless("issuer-a")
        logs = records(() -> for _ in 1:3; validator(token); end)
        @test length(at(logs, Base.CoreLogging.Warn)) == 1
        @test length(at(logs, Base.CoreLogging.Debug)) == 3

        # A DIFFERENT issuer is a different offender, so it gets its own warning. This is
        # what `maxlog=1` could not do: it keys on the call site, so the second issuer
        # would have been silent forever.
        more = records(() -> (validator(token); validator(subless("issuer-b"))))
        warned = at(more, Base.CoreLogging.Warn)
        @test length(warned) == 1
        @test kv(warned[1])[:kid] == "issuer-b"
    end

    @testset "the record names the offender and nothing else" begin
        validator = Nitro.Auth.jwt_validator(keyset; warn_claims=["sub"])
        token = Nitro.Auth.encode_jwt(Dict("iss" => "legacy-idp", "email" => "a@b.test"),
                                      as_issuer("issuer-a"); expires_in=3600)
        record = only(at(records(() -> validator(token)), Base.CoreLogging.Warn))
        fields = kv(record)
        @test (fields[:claim], fields[:kid], fields[:iss]) == ("sub", "issuer-a", "legacy-idp")
        # Never the token, never another claim value.
        rendered = string(record.message, fields)
        @test !occursin(token, rendered)
        @test !occursin("a@b.test", rendered)

        # A hostile-but-signed `iss` is bounded before it reaches the log or the set.
        long_iss = Nitro.Auth.jwt_validator(jwtkey("secret-a"); warn_claims=["sub"])
        huge = Nitro.Auth.encode_jwt(Dict("iss" => repeat("x", 5_000)), jwtkey("secret-a"); expires_in=3600)
        reported = kv(only(at(records(() -> long_iss(huge)), Base.CoreLogging.Warn)))[:iss]
        # A LITERAL, not `_WARN_ISS_MAX + 1`: reading the constant the assertion exists to
        # pin makes it a tautology that moves with any change to the cap. 128 chars plus
        # the ellipsis.
        @test length(reported) == 129
        @test endswith(reported, "…")
        @test Nitro.Auth._WARN_ISS_MAX == 128
    end

    @testset "observed is not required, and silent when satisfied" begin
        validator = Nitro.Auth.jwt_validator(keyset; warn_claims=["sub"])
        # A warn claim never rejects.
        @test validator(subless("issuer-a")) isa Nitro.Principal
        # And says nothing at all when the claim is there.
        present = Nitro.Auth.encode_jwt(Dict("sub" => "9", "iss" => "modern-idp"),
                                        as_issuer("issuer-a"); expires_in=3600)
        @test isempty(records(() -> validator(present)))
        # A validator without the tier does no work and logs nothing.
        plain = Nitro.Auth.jwt_validator(keyset)
        @test isempty(records(() -> plain(subless("issuer-a"))))
    end

    @testset "kid is the keyset-verified one, never the header label" begin
        # With a single string secret the header kid is attacker-writable, so it must not
        # reach the log as though it identified a signer.
        validator = Nitro.Auth.jwt_validator(jwtkey("secret-a"); warn_claims=["sub"])
        # Signed with the one secret, but stamped with an arbitrary header kid.
        spoofed = Nitro.Auth.encode_jwt(Dict("iss" => "legacy-idp"),
                                        Nitro.Auth.JWTKeyset("i-am-whoever-i-say" => jwtkey("secret-a"));
                                        expires_in=3600)
        @test kv(only(at(records(() -> validator(spoofed)), Base.CoreLogging.Warn)))[:kid] === nothing
    end

    @testset "de-duplication is capped" begin
        validator = Nitro.Auth.jwt_validator(jwtkey("secret-a"); warn_claims=["sub"])
        logs = records(min_level = Base.CoreLogging.Warn) do
            for n in 1:80
                validator(Nitro.Auth.encode_jwt(Dict("iss" => "idp-$n"), jwtkey("secret-a"); expires_in=3600))
            end
        end
        warned = at(logs, Base.CoreLogging.Warn)
        # 64 distinct offenders, then exactly one saturation notice and silence.
        @test length(warned) == 65
        @test occursin("saturated", warned[end].message)
    end

    @testset "de-duplication holds under concurrent requests" begin
        # The `seen` Set is the only new shared mutable state on the request path, and
        # every other test here drives it sequentially.
        #
        # Read this for what it is: a check that concurrent use produces no DUPLICATE
        # warning, no lost one, and no corrupted Set -- not a race detector. Deleting the
        # lock was measured at 200 trials per thread count and reproduced the duplicate
        # 0/200 times at `-t 1` and 2/200 at `-t 2`, which are the counts CI runs. At
        # `-t 1` `Threads.@spawn` cannot preempt inside the critical region at all, so no
        # arrangement of this test could catch it there. It is stable in the other
        # direction -- 200/200 exactly-one when the lock is present -- so it holds the
        # contract without pretending to prove the lock is load-bearing.
        validator = Nitro.Auth.jwt_validator(keyset; warn_claims=["sub"])
        token = subless("issuer-a")
        logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
        Base.CoreLogging.with_logger(logger) do
            @sync for _ in 1:32
                Threads.@spawn validator(token)
            end
        end
        @test length(at(logger.logs, Base.CoreLogging.Warn)) == 1
    end

    @testset "construction-time validation" begin
        err = caught(() -> Nitro.Auth.jwt_validator(jwtkey("secret-a");
                                                    required_claims=["sub", "iss"], warn_claims=["sub"]))
        @test err isa ArgumentError
        @test occursin("sub", sprint(showerror, err))
        # Disjoint sets are the normal case.
        @test Nitro.Auth.jwt_validator(jwtkey("secret-a"); required_claims=["iss"], warn_claims=["sub"]) isa Function
        @test Nitro.Auth.jwt_validator(jwtkey("secret-a"); warn_claims=String[]) isa Function
    end
end

@testset "Password helpers" begin
    hash = Nitro.Auth.make_password("ValidPass1!")
    @test Nitro.Auth.check_password("ValidPass1!", hash)
    @test !Nitro.Auth.check_password("WrongPass1!", hash)

    bcrypt_hash = Nitro.Auth.make_password("ValidPass1!"; algorithm="bcrypt", bcrypt_cost=4)
    @test startswith(bcrypt_hash, "\$2")
    @test Nitro.Auth.check_password("ValidPass1!", bcrypt_hash)
    @test Nitro.Auth.check_password("ValidPass1!", string("{bcrypt}", bcrypt_hash))
    @test !Nitro.Auth.check_password("WrongPass1!", bcrypt_hash)

    validation = Nitro.Auth.validate_password("weak")
    @test !validation.valid
    @test !isempty(validation.errors)
end

@testset "Password length is counted in characters (#1142)" begin
    long, short = "Password must not exceed 128 characters", "Password must be at least 8 characters long"
    validator = PasswordValidator()
    errors(p) = validate(validator, p).errors
    @test short in errors("Çã1éõü")                       # 6 characters, 11 bytes
    @test isempty(errors("Çã1éõüàb"))                      # 8
    @test isempty(errors("Aa1" * "é"^125))                 # 128 characters, 253 bytes
    @test errors("Aa1" * "é"^126) == [long]
    @test isempty(errors("Aa1" * "🔑"^125))                # 128 characters, 503 bytes
    # The strength counts them too: 8 characters are 8, not the 16 bytes a long password has.
    @test validate(validator, "éàüõçãíó").strength == validate(validator, "abcdefgh").strength
    # Refused on its size, before anything walks it: the same answer, and next to no allocation, at
    # 1 MB and at 64 MB.
    big, bigger = "Aa1" * "x"^1_000_000, "Aa1" * "x"^64_000_000
    @test errors(big) == errors(bigger) == [long]
    @testset let once = allocs(() -> validate(validator, big)), more = allocs(() -> validate(validator, bigger))
        @test more.bytes == once.bytes < 10_000
    end
    # No encoder takes more than 4096 bytes, whatever `max_length` allows.
    @test !validate(PasswordValidator(max_length = typemax(Int)), "Aa1" * "x"^4094).valid
    @test validate(PasswordValidator(max_length = typemax(Int)), "Aa1" * "x"^4093).valid
end

@testset "Password Validation i18n" begin
    validator_en = PasswordValidator(min_length=8)
    result_en = validate(validator_en, "short")
    @test !result_en.valid
    @test result_en.errors[1] == "Password must be at least 8 characters long"

    pt_messages = Dict(
        :min_length => "A senha deve ter pelo menos %d caracteres",
        :require_uppercase => "A senha deve conter pelo menos uma letra maiúscula",
        :require_digit => "A senha deve conter pelo menos um número",
        :common_password => "Senha muito comum",
    )

    validator_pt = PasswordValidator(
        min_length=10,
        require_uppercase=true,
        require_digit=true,
        messages=pt_messages,
    )

    result_pt = validate(validator_pt, "senha")
    @test !result_pt.valid
    @test "A senha deve ter pelo menos 10 caracteres" in result_pt.errors
    @test "A senha deve conter pelo menos uma letra maiúscula" in result_pt.errors

    result_digit = validate(validator_pt, "SENHA CURTA")
    @test "A senha deve conter pelo menos um número" in result_digit.errors

    validator_common = PasswordValidator(messages=pt_messages)
    result_common = validate(validator_common, "password")
    @test "Senha muito comum" in result_common.errors
end

@testset "Partial Message Override" begin
    custom = Dict(:min_length => "Too short: %d")
    validator = PasswordValidator(min_length=8, require_digit=true, messages=custom)

    result = validate(validator, "abc")
    @test "Too short: 8" in result.errors
    @test "Password must contain at least one digit" in result.errors
end

@testset "High-level validate_password i18n" begin
    custom = Dict(:min_length => "Erro: %d")
    result = Nitro.Auth.validate_password("abc", min_length=12, messages=custom)

    @test !result.valid
    @test "Erro: 12" in result.errors
end

@testset "PBKDF2PasswordEncoder" begin
    pbkdf2 = PBKDF2PasswordEncoder()

    password = "test123!@#"
    hash = encode(pbkdf2, password)

    @test startswith(hash, "pbkdf2_sha256\$")
    @test contains(hash, "720000")
    @test matches(pbkdf2, password, hash) == true
    @test matches(pbkdf2, "wrong_password", hash) == false
    @test_throws ArgumentError encode(pbkdf2, "")

    pbkdf2_custom = PBKDF2PasswordEncoder(iterations=100000)
    hash_custom = encode(pbkdf2_custom, password)
    @test contains(hash_custom, "100000")
    @test matches(pbkdf2_custom, password, hash_custom) == true

    old_hash = "pbkdf2_sha256\$100000\$salt\$hash"
    @test matches(pbkdf2, "password", old_hash) == false
    @test upgrade_encoding(pbkdf2, old_hash) == true
end

@testset "BCryptPasswordEncoder" begin
    bcrypt = BCryptPasswordEncoder(cost=4)

    password = "test123!@#"
    hash = encode(bcrypt, password)

    @test startswith(hash, "\$2a\$") || startswith(hash, "\$2b\$") || startswith(hash, "\$2y\$")
    @test contains(hash, "04")
    @test matches(bcrypt, password, hash) == true
    @test matches(bcrypt, "wrong_password", hash) == false
    @test_throws ArgumentError encode(bcrypt, "")

    bcrypt_high = BCryptPasswordEncoder(cost=6)
    hash_high = encode(bcrypt_high, password)
    @test contains(hash_high, "06")
    @test matches(bcrypt_high, password, hash_high) == true

    @test_throws ArgumentError BCryptPasswordEncoder(cost=3)
    @test_throws ArgumentError BCryptPasswordEncoder(cost=32)

    long_password = repeat("a", 80)
    @test_logs (:warn, r"Password exceeds 72 bytes") encode(bcrypt, long_password)

    old_hash = "\$2a\$04\$somehash"
    bcrypt_new = BCryptPasswordEncoder(cost=6)
    @test upgrade_encoding(bcrypt_new, old_hash) == true
end

@testset "SpringSecurityPBKDF2PasswordEncoder" begin
    spring = SpringSecurityPBKDF2PasswordEncoder()

    password = "test123!@#"
    hash = encode(spring, password)

    @test startswith(hash, "sha256:")
    @test contains(hash, "310000")

    parts = split(hash, ':')
    @test length(parts) == 5
    @test parts[1] == "sha256"
    @test parts[3] == "32"

    @test matches(spring, password, hash) == true
    @test matches(spring, "wrong_password", hash) == false
    @test_throws ArgumentError encode(spring, "")

    spring_custom = SpringSecurityPBKDF2PasswordEncoder(iterations=64000)
    hash_custom = encode(spring_custom, password)
    @test contains(hash_custom, "64000")
    @test matches(spring_custom, password, hash_custom) == true

    old_hash = "sha256:64000:32:salt:hash"
    @test upgrade_encoding(spring, old_hash) == true

    spring_hash = "sha256:64000:32:gexlBXpu2dKK1BvW2jw8+XZAo99/g9d7:aPXcE36dbNMo0ssJV0QGiX6/r4jHu8HUfvElVQB5erA="
    @test !matches(spring, "wrong_password", spring_hash)
end

@testset "DelegatingPasswordEncoder" begin
    delegating = DelegatingPasswordEncoder()

    password = "test123!@#"

    hash = encode(delegating, password)
    @test startswith(hash, "pbkdf2_sha256\$")
    @test matches(delegating, password, hash) == true

    pbkdf2 = PBKDF2PasswordEncoder()
    pbkdf2_hash = encode(pbkdf2, password)
    @test matches(delegating, password, pbkdf2_hash) == true

    bcrypt = BCryptPasswordEncoder(cost=4)
    bcrypt_hash = encode(bcrypt, password)
    @test matches(delegating, password, bcrypt_hash) == true

    spring = SpringSecurityPBKDF2PasswordEncoder(iterations=64000)
    spring_hash = encode(spring, password)
    @test matches(delegating, password, spring_hash) == true

    @test matches(delegating, "wrong", pbkdf2_hash) == false
    @test matches(delegating, "wrong", bcrypt_hash) == false

    delegating_bcrypt = DelegatingPasswordEncoder(default_algorithm="bcrypt", bcrypt_cost=4)
    hash_bcrypt = encode(delegating_bcrypt, password)
    @test startswith(hash_bcrypt, "\$2a\$") || startswith(hash_bcrypt, "\$2b\$") || startswith(hash_bcrypt, "\$2y\$")
    @test matches(delegating_bcrypt, password, hash_bcrypt) == true

    @test upgrade_encoding(delegating, pbkdf2_hash) == false

    # An unrecognized hash format must never authenticate via a plaintext
    # comparison: it warns and returns false (no plaintext fallback).
    plain_text = "password123"
    @test_logs (:warn, r"Unknown or unsupported password hash format") matches(delegating, plain_text, plain_text)
    @test matches(delegating, plain_text, plain_text) == false
end

@testset "Cross-Encoder Compatibility" begin
    password = "mySecurePassword!@#"

    pbkdf2 = PBKDF2PasswordEncoder()
    bcrypt = BCryptPasswordEncoder(cost=4)
    spring = SpringSecurityPBKDF2PasswordEncoder(iterations=64000)
    delegating = DelegatingPasswordEncoder()

    pbkdf2_hash = encode(pbkdf2, password)
    bcrypt_hash = encode(bcrypt, password)
    spring_hash = encode(spring, password)

    @test matches(delegating, password, pbkdf2_hash)
    @test matches(delegating, password, bcrypt_hash)
    @test matches(delegating, password, spring_hash)
    @test !matches(delegating, "wrong", pbkdf2_hash)
    @test !matches(delegating, "wrong", bcrypt_hash)
    @test !matches(delegating, "wrong", spring_hash)
end

@testset "Validator factories" begin
    token = Nitro.Auth.encode_jwt(Dict("sub" => "9", "exp" => NOW_TS + 3600), jwtkey("secret-a"))
    validator = Nitro.Auth.jwt_validator(jwtkey("secret-a"))
    claims = validator(token)
    @test claims["sub"] == "9"

    store = Nitro.Types.MemoryStore{String, Dict{String,Any}}()
    Nitro.Types.set_session!(store, "sess-1", Dict{String,Any}("user" => Dict("id" => 5)); ttl=60)
    # `user_key = "user"` is explicit since #310 moved the default to "user_id".
    session_validator = Nitro.Auth.session_user_validator(store; user_key = "user")
    @test session_validator("sess-1")["id"] == 5
    # The optional second argument is the middleware arity-dispatch slot; a Request
    # there must not be mistaken for session data.
    @test session_validator("sess-1", Request("GET", "/"))["id"] == 5
end

@testset "session_user_validator: only the login marker is an identity (#310)" begin
    store = Nitro.Types.MemoryStore{String, Dict{String,Any}}()
    Nitro.Types.set_session!(store, "logged-in", Dict{String,Any}("user_id" => 42, "cart" => [101]); ttl=60)
    Nitro.Types.set_session!(store, "anon-cart", Dict{String,Any}("cart" => [101]); ttl=60)
    Nitro.Types.set_session!(store, "anon-empty", Dict{String,Any}(); ttl=60)
    Nitro.Types.set_session!(store, "logged-out", Dict{String,Any}("user_id" => nothing); ttl=60)
    validator = Nitro.Auth.session_user_validator(store)

    # The default key is the one `login_required` and `SessionMiddleware` read.
    @test validator("logged-in") == 42
    @test validator("logged-in", Request("GET", "/")) == 42

    # An anonymous session is not a login, however much it holds. Before #310 each of these
    # returned the whole session dict, which auth middleware then accepted as the user.
    @test validator("anon-cart") === nothing
    @test validator("anon-empty") === nothing
    @test validator("anon-cart", Request("GET", "/")) === nothing
    # A marker explicitly set to `nothing` is no login either.
    @test validator("logged-out") === nothing
    # And no session at all.
    @test validator("no-such-session") === nothing

    # Session data handed in directly (the `SessionMiddleware(validator = ...)` call shape).
    @test validator("any-id", Dict{String,Any}("user_id" => 7)) == 7
    @test validator("any-id", Dict{String,Any}("cart" => [1])) === nothing
    @test validator("any-id", Dict{Symbol,Any}(:user_id => 8)) == 8
    @test validator("any-id", Dict{Symbol,Any}(:cart => [1])) === nothing
    # Session data that is not a dict carries no marker to find.
    @test validator("any-id", "not a session") === nothing

    # A custom key still works, and the default key is not consulted in its place.
    by_user = Nitro.Auth.session_user_validator(store; user_key = "user")
    @test by_user("logged-in") === nothing
end

@testset "session_user_validator: a signed-out-everywhere session is no identity (#391)" begin
    store = Nitro.Types.MemoryStore{String, Dict{String,Any}}()
    Nitro.Types.set_session!(store, "current", Dict{String,Any}("user_id" => 42, "_nitro_auth_hash" => "v2"); ttl=60)
    Nitro.Types.set_session!(store, "stale", Dict{String,Any}("user_id" => 42, "_nitro_auth_hash" => "v1"); ttl=60)
    Nitro.Types.set_session!(store, "unstamped", Dict{String,Any}("user_id" => 42); ttl=60)
    Nitro.Types.set_session!(store, "anon", Dict{String,Any}("cart" => [1]); ttl=60)
    versions = Dict(42 => 2)
    calls = Ref(0)
    hook = uid -> (calls[] += 1; haskey(versions, uid) ? "v$(versions[uid])" : nothing)
    validator = Nitro.Auth.session_user_validator(store; session_auth_hash = hook)

    # Read from the store -- `CookieAuthMiddleware`'s call shape, with or without the request.
    @test validator("current") == 42
    @test validator("current", Request("GET", "/")) == 42
    @test validator("stale") === nothing
    @test validator("stale", Request("GET", "/")) === nothing
    @test validator("unstamped") === nothing
    # Refused, not deleted: the validator only reads.
    @test Nitro.Types.get_session(store, "stale") !== nothing
    # A user the hook no longer knows is refused too.
    delete!(versions, 42)
    @test validator("current") === nothing
    versions[42] = 2

    # Anonymous sessions cost no hook call, and stay no identity.
    before = calls[]
    @test validator("anon") === nothing
    @test calls[] == before

    # Session data handed in directly is `SessionMiddleware`'s call shape: the middleware has
    # already checked it, so the validator only finds the marker.
    @test validator("any-id", Dict{String,Any}("user_id" => 7)) == 7

    # Without the hook, nothing changes: the stale session still authenticates.
    @test Nitro.Auth.session_user_validator(store)("stale") == 42
end

@testset "jwt_validator identity and profiles" begin
    # A registry of service identities; one of them has to be named the signer (#260).
    keyset = Nitro.Auth.JWTKeyset("service-a" => jwtkey("secret-a"); verify = ["service-b" => jwtkey("secret-b")])
    as_service_b = Nitro.Auth.JWTKeyset("service-b" => jwtkey("secret-b"))

    @testset "returns a normalized Principal" begin
        validator = Nitro.Auth.jwt_validator(jwtkey("secret-a"))
        principal = validator(Nitro.Auth.encode_jwt(Dict("sub" => 9, "role" => "admin"), jwtkey("secret-a"); expires_in=3600))
        @test principal isa Nitro.Principal
        @test principal.id == "9"            # default identity claim "sub", stringified
        @test principal.source === :claim
        @test principal["role"] == "admin"   # claims read through

        # A token without the identity claim still authenticates (service tokens)
        subless = validator(Nitro.Auth.encode_jwt(Dict("action" => "sync"), jwtkey("secret-a"); expires_in=3600))
        @test subless isa Nitro.Principal
        @test subless.id === nothing
        @test subless["action"] == "sync"

        # Custom identity claim
        action_validator = Nitro.Auth.jwt_validator(jwtkey("secret-a"); identity_claim="action")
        @test action_validator(Nitro.Auth.encode_jwt(Dict("action" => "sync"), jwtkey("secret-a"); expires_in=3600)).id == "sync"
    end

    @testset "kid trust model" begin
        # Keyset-verified kid is exposed on the principal
        keyset_validator = Nitro.Auth.jwt_validator(keyset)
        principal = keyset_validator(Nitro.Auth.encode_jwt(Dict("sub" => "9"), as_service_b; expires_in=3600))
        @test principal.kid == "service-b"
        @test principal.id == "9"

        # identity_from=:kid — the verified signer is the principal
        kid_validator = Nitro.Auth.jwt_validator(keyset; identity_from=:kid)
        signer = kid_validator(Nitro.Auth.encode_jwt(Dict("action" => "sync"), keyset; expires_in=3600))
        @test signer.id == "service-a"
        @test signer.kid == "service-a"
        @test signer.source === :kid

        # A kid header on a SINGLE-SECRET token is an unverified label → never exposed.
        # The token must actually CARRY a header kid for this to pin anything: signed with the
        # validator's own secret, but stamped "service-b" by a one-key keyset.
        single_validator = Nitro.Auth.jwt_validator(jwtkey("secret-a"))
        labelled = Nitro.Auth.encode_jwt(Dict("sub" => "9"), Nitro.Auth.JWTKeyset("service-b" => jwtkey("secret-a"));
                                         expires_in=3600)
        @test Nitro.Auth.decode_jwt(labelled, jwtkey("secret-a"); with_kid=true)[2] == "service-b"
        spoofable = single_validator(labelled)
        @test spoofable.kid === nothing
    end

    @testset "user_validator receives the Principal, tuple carries it" begin
        seen = Ref{Any}(nothing)
        validator = Nitro.Auth.jwt_validator(keyset;
            user_validator = principal -> (seen[] = principal; Dict("uid" => principal.id)))
        result = validator(Nitro.Auth.encode_jwt(Dict("sub" => "7"), keyset; expires_in=3600))
        @test seen[] isa Nitro.Principal
        @test seen[]["sub"] == "7"           # dict-compatible with old claims-style validators
        @test result isa Tuple && length(result) == 2
        @test result[1] == Dict("uid" => "7")
        @test result[2] isa Nitro.Principal  # normalized artifact rides in the tuple
        @test result[2].kid == "service-a"

        # A rejecting user_validator still yields nothing
        rejecting = Nitro.Auth.jwt_validator(keyset; user_validator = _ -> nothing)
        @test rejecting(Nitro.Auth.encode_jwt(Dict("sub" => "7"), keyset; expires_in=3600)) === nothing

        # So does any other non-identity (#313): a predicate `user_validator` is a rejection,
        # not a `(false, principal)` tuple handed on for the middleware to catch.
        for bogus in (false, true, "", missing, Dict{String,Any}())
            predicate = Nitro.Auth.jwt_validator(keyset; user_validator = _ -> bogus)
            @test predicate(Nitro.Auth.encode_jwt(Dict("sub" => "7"), keyset; expires_in=3600)) === nothing
        end
        # A user id of 0 is a user.
        zero = Nitro.Auth.jwt_validator(keyset; user_validator = _ -> 0)
        @test zero(Nitro.Auth.encode_jwt(Dict("sub" => "7"), keyset; expires_in=3600))[1] == 0
    end

    @testset "construction-time validation" begin
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); identity_from=:header)
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); profile=:lenient)
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); with_kid=true)
        # Signature verification can never be disabled through the validator — otherwise a
        # forged token (with an attacker-chosen kid) would authenticate and pass kid_required.
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); verify=false)
        @test_throws ArgumentError Nitro.Auth.jwt_validator(keyset; verify=false)
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); profile=:strict, issuer="iss", audience="aud", verify=false)
        # :kid identity requires a keyset — a header kid is unverified against one secret
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); identity_from=:kid)
        # :strict demands issuer + audience and forbids weakening require_exp
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); profile=:strict)
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); profile=:strict, issuer="iss")
        @test_throws ArgumentError Nitro.Auth.jwt_validator(jwtkey("secret-a"); profile=:strict, issuer="iss", audience="aud", require_exp=false)
    end

    @testset "strict profile" begin
        strict = Nitro.Auth.jwt_validator(jwtkey("secret-a"); profile=:strict, issuer="iss", audience="aud", required_claims=["sub"])
        good = Nitro.Auth.encode_jwt(Dict("sub" => "1", "iss" => "iss", "aud" => "aud"), jwtkey("secret-a"); expires_in=3600)
        @test strict(good).id == "1"

        # Missing exp is rejected (require_exp forced)
        no_exp = Nitro.Auth.encode_jwt(Dict("sub" => "1", "iss" => "iss", "aud" => "aud"), jwtkey("secret-a"))
        @test_throws Nitro.Auth.AuthError strict(no_exp)
        # Wrong issuer/audience rejected
        wrong_iss = Nitro.Auth.encode_jwt(Dict("sub" => "1", "iss" => "other", "aud" => "aud"), jwtkey("secret-a"); expires_in=3600)
        @test_throws Nitro.Auth.AuthError strict(wrong_iss)
        # required_claims enforced
        no_sub = Nitro.Auth.encode_jwt(Dict("iss" => "iss", "aud" => "aud"), jwtkey("secret-a"); expires_in=3600)
        @test_throws Nitro.Auth.AuthError strict(no_sub)
    end
end

@testset "SUPPORTED_ALGORITHMS constant" begin
    @test "pbkdf2_sha256" in SUPPORTED_ALGORITHMS
    @test "bcrypt" in SUPPORTED_ALGORITHMS
    @test "spring_sha256" in SUPPORTED_ALGORITHMS
end

@testset "set_default_algorithm! and DEFAULT_ALGORITHM" begin
    # Save original
    original = DEFAULT_ALGORITHM()
    @test original == "pbkdf2_sha256"

    # Switch to bcrypt
    set_default_algorithm!("bcrypt")
    @test DEFAULT_ALGORITHM() == "bcrypt"

    # make_password should now use bcrypt by default
    hash = Nitro.Auth.make_password("TestBcrypt1!")
    @test startswith(hash, "\$2a\$") || startswith(hash, "\$2b\$") || startswith(hash, "\$2y\$")

    # Switch to spring
    set_default_algorithm!("spring_sha256")
    @test DEFAULT_ALGORITHM() == "spring_sha256"
    hash_spring = Nitro.Auth.make_password("TestSpring1!")
    @test startswith(hash_spring, "sha256:")

    # Unsupported algorithm throws
    @test_throws ArgumentError set_default_algorithm!("argon2")
    @test_throws ArgumentError set_default_algorithm!("md5")

    # Restore original
    set_default_algorithm!("pbkdf2_sha256")
    @test DEFAULT_ALGORITHM() == "pbkdf2_sha256"
end

@testset "is_password_usable" begin
    # PBKDF2 Django format
    @test is_password_usable("pbkdf2_sha256\$720000\$salt\$hash")
    # BCrypt formats
    @test is_password_usable("\$2a\$12\$somehashvalue")
    @test is_password_usable("\$2b\$12\$somehashvalue")
    @test is_password_usable("\$2y\$12\$somehashvalue")
    # Spring Security format
    @test is_password_usable("sha256:310000:32:salt:hash")
    # Argon2 (future)
    @test is_password_usable("\$argon2id\$v=19\$m=65536,t=3,p=4\$salt\$hash")
    # Not usable
    @test !is_password_usable("")
    @test !is_password_usable("   ")
    @test !is_password_usable("plaintext_password")
    @test !is_password_usable("random_string_123")
end

@testset "Static cross-compatibility: Django 4.2 PBKDF2 fixture" begin
    # Hash in Django 4.2+ wire format (pbkdf2_sha256$iterations$salt$hash) for password "testpassword123"
    # Generated by Nitro.Auth.make_password which produces bitwise-identical format to Django.
    # To obtain a fixture from a real Django instance:
    #   python -c "from django.contrib.auth.hashers import make_password; print(make_password('testpassword123'))"
    django_hash = "pbkdf2_sha256\$720000\$IWFIz8pz6UvjQjqAsOmiD1\$eL/VlH4lhj0BOLkc3X1Hg/fpa9z/bfzNpTRHMckBlB8="
    @test Nitro.Auth.check_password("testpassword123", django_hash)
    @test !Nitro.Auth.check_password("wrongpassword", django_hash)
end

@testset "Static cross-compatibility: Spring Security 6.x PBKDF2 fixture" begin
    # Hash in Spring Security 6.x wire format (sha256:iterations:key_length:salt_b64:hash_b64)
    # for password "testpassword123". Generated by Nitro.Auth.make_password which produces
    # bitwise-identical format to Spring Security's Pbkdf2PasswordEncoder.
    spring_hash = "sha256:310000:32:ETRF/dCZk2LLCLnc7fcTbz72+/+ygPbH:IZhBZHPAmrOpp3oTWgm11QWsg8JkU2mPR1AQjdXDpq4="
    @test Nitro.Auth.check_password("testpassword123", spring_hash)
    @test !Nitro.Auth.check_password("wrongpassword", spring_hash)
end

@testset "Round-trip make_password / check_password all algorithms" begin
    password = "R0und!Trip_Test#2024"

    # PBKDF2 round-trip
    pbkdf2_hash = Nitro.Auth.make_password(password; algorithm="pbkdf2_sha256")
    @test startswith(pbkdf2_hash, "pbkdf2_sha256\$")
    @test Nitro.Auth.check_password(password, pbkdf2_hash)
    @test !Nitro.Auth.check_password("wrong", pbkdf2_hash)
    @test is_password_usable(pbkdf2_hash)

    # BCrypt round-trip
    bcrypt_hash = Nitro.Auth.make_password(password; algorithm="bcrypt", bcrypt_cost=4)
    @test startswith(bcrypt_hash, "\$2")
    @test Nitro.Auth.check_password(password, bcrypt_hash)
    @test !Nitro.Auth.check_password("wrong", bcrypt_hash)
    @test is_password_usable(bcrypt_hash)

    # Spring Security round-trip
    spring_hash = Nitro.Auth.make_password(password; algorithm="spring_sha256")
    @test startswith(spring_hash, "sha256:")
    @test Nitro.Auth.check_password(password, spring_hash)
    @test !Nitro.Auth.check_password("wrong", spring_hash)
    @test is_password_usable(spring_hash)
end

@testset "password_needs_upgrade detects old iterations" begin
    # Make with lower iterations — should be flagged as needing upgrade
    old_hash = Nitro.Auth.make_password("upgrade_me"; algorithm="pbkdf2_sha256", iterations=100000)
    @test Nitro.Auth.password_needs_upgrade(old_hash; min_iterations=720000)

    # Make with current iterations — should NOT need upgrade
    current_hash = Nitro.Auth.make_password("no_upgrade"; algorithm="pbkdf2_sha256", iterations=720000)
    @test !Nitro.Auth.password_needs_upgrade(current_hash; min_iterations=720000)

    # BCrypt with lower cost — should need upgrade
    bcrypt_low = Nitro.Auth.make_password("upgrade_bcrypt"; algorithm="bcrypt", bcrypt_cost=4)
    @test Nitro.Auth.password_needs_upgrade(bcrypt_low)

    # Spring with lower iterations — should need upgrade
    spring_low = Nitro.Auth.make_password("upgrade_spring"; algorithm="spring_sha256", iterations=64000)
    @test Nitro.Auth.password_needs_upgrade(spring_low)
end

@testset "Idempotency: already-encoded hash passes through check_password" begin
    raw = "MyP@ssw0rd!"
    hash = Nitro.Auth.make_password(raw)
    # Verify the hash itself — this is the core idempotency concern for the extension
    @test is_password_usable(hash)
    @test Nitro.Auth.check_password(raw, hash)
    # Re-hashing an already-encoded hash produces a different hash (not idempotent by design)
    rehash = Nitro.Auth.make_password(hash)
    @test rehash != hash
    # But is_password_usable can detect both as encoded
    @test is_password_usable(rehash)
end

end

# Password hashing is bounded work (#311). Before it, the PBKDF2 loop was pure Julia and cost
# password length x iterations, nothing capped the password, and `matches` trusted the stored
# hash's cost parameters. The first testset is characterization (libcrypto must compute exactly
# what the old loop did). Most refusals after it failed or hung against the old code; the ones
# that were already `false` before assert the refusal warning, which only the bound can emit.
@testitem "Password hashing bounds (#311)" tags=[:auth, :security, :core] setup=[NitroCommon] begin

using Test
using Nitro
using Base64
using Bcrypt
import Nitro.Auth: encode, matches, PBKDF2PasswordEncoder, BCryptPasswordEncoder,
    SpringSecurityPBKDF2PasswordEncoder, DelegatingPasswordEncoder, check_password, make_password,
    MAX_PASSWORD_BYTES, MAX_PBKDF2_ITERATIONS, MAX_PBKDF2_KEY_LENGTH, MAX_BCRYPT_COST, _pbkdf2_sha256

# The warnings for refused hashes are expected here; keep them out of the test log.
# `Base.CoreLogging`, not `using Logging` -- Logging is not a test dependency.
quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())

@testset "PBKDF2 through libcrypto is the same function" begin
    # RFC 7914 §11, the two PBKDF2-HMAC-SHA256 vectors.
    @test bytes2hex(_pbkdf2_sha256("passwd", "salt", 1; key_length = 64)) ==
        "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc" *
        "49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783"
    @test bytes2hex(_pbkdf2_sha256("Password", "NaCl", 80000; key_length = 64)) ==
        "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56" *
        "a1d425a1225833549adb841b51c9b3176a272bdebba1d078478f62b397f33c8d"

    # Hashes stored before the switch still verify. Both expected values come from Python's
    # `hashlib.pbkdf2_hmac` -- the function Django itself calls -- not from this package.
    django = "pbkdf2_sha256\$1000\$seasalt\$JgZryXe2Ga8ysg6XbzkLpTdyPQrHqsinbL9BnnhgX4A="
    @test check_password("lètmein", django)
    @test !check_password("letmein", django)
    spring = "sha256:1000:32:MDEyMzQ1Njc4OWFiY2RlZmdoaWprbG1u:N5p8hFeP4JoVYtGtyOFRkadQp2R3Vn4dtT7AmBNdz3c="
    @test check_password("correct horse", spring)
    @test !check_password("correct horsf", spring)
    # An empty salt was accepted before; a libcrypto error here would be a 500 at login.
    @test check_password("pw", "pbkdf2_sha256\$1000\$\$oDUwIi0TG0fZgsmBDvjjtrbGdmtrGhutVhusvMeWb+A=")
end

@testset "PBKDF2 work does not grow with password length" begin
    # HMAC re-hashes a key longer than its 64-byte block on every call, and the pure-Julia loop
    # allocated a fresh HMAC per iteration -- megabytes here, and time proportional to the
    # password's length. libcrypto keys the HMAC once and allocates only the output.
    # The minimum of 5 runs (`allocs`, #511).
    long = "a"^MAX_PASSWORD_BYTES
    @testset let hashing = allocs(() -> _pbkdf2_sha256(long, "salt", 20_000))
        @test hashing.bytes < 16_384
    end
end

@testset "password length is capped before any hashing" begin
    @test MAX_PASSWORD_BYTES == 4096
    at_cap = "a"^MAX_PASSWORD_BYTES
    over = "a"^(MAX_PASSWORD_BYTES + 1)

    # At the cap still round-trips; one byte over is refused by every hashing entry point.
    @test check_password(at_cap, make_password(at_cap; iterations = 1000))
    @test_throws ArgumentError make_password(over)
    @test_throws ArgumentError make_password(over; algorithm = "bcrypt", bcrypt_cost = 4)
    @test_throws ArgumentError make_password(over; algorithm = "spring_sha256", iterations = 1000)
    @test_throws ArgumentError encode(PBKDF2PasswordEncoder(iterations = 1000), over)
    @test_throws ArgumentError encode(BCryptPasswordEncoder(cost = 4), over)
    @test_throws ArgumentError encode(SpringSecurityPBKDF2PasswordEncoder(iterations = 1000), over)
    # The cap is in bytes, not characters.
    @test_throws ArgumentError make_password("é"^(MAX_PASSWORD_BYTES ÷ 2 + 1))

    # Verification refuses an over-cap password even when it IS the right one. Each hash is
    # built with the primitive, which the encoders now refuse to do.
    pbkdf2 = "pbkdf2_sha256\$1000\$salt\$" * base64encode(_pbkdf2_sha256(over, "salt", 1000))
    salt_b64 = base64encode(b"0123456789abcdefghijklmn")
    spring = "sha256:1000:32:$salt_b64:" * base64encode(_pbkdf2_sha256(over, salt_b64, 1000))
    bcrypt = String(Bcrypt.GenerateFromPassword(over, 4))   # bcrypt truncates at 72 bytes
    for stored in (pbkdf2, spring, bcrypt, "bcrypt\$" * bcrypt, "{bcrypt}" * bcrypt)
        @test !check_password(over, stored)
    end
    @test !matches(PBKDF2PasswordEncoder(), over, pbkdf2)
    @test !matches(SpringSecurityPBKDF2PasswordEncoder(), over, spring)
    @test !matches(BCryptPasswordEncoder(), over, bcrypt)
    @test !matches(DelegatingPasswordEncoder(), over, pbkdf2)
    @test !check_password(over, nothing)
end

@testset "stored cost parameters are bounded" begin
    # A bare `false` proves nothing here: most of these hashes can never match anyway, and a
    # later check (a Spring hash of the wrong length, say) would answer `false` with the bound
    # deleted. The refusal warning is what shows the bound fired -- before any hashing.
    refused = (:warn, r"out-of-range cost parameters")
    salt_b64 = base64encode(b"0123456789abcdefghijklmn")
    zeros_b64(n) = base64encode(zeros(UInt8, n))   # a stored hash of the declared length

    # A zero-length Spring key derived the empty string and matched ANY password.
    @test !(@test_logs refused check_password("anything", "sha256:1:0:AAAA:"))
    # A one-byte key matches 1 in 256 random passwords; this one is built to match.
    one_byte = "sha256:1:1:$salt_b64:" * base64encode(_pbkdf2_sha256("pw", salt_b64, 1; key_length = 1))
    @test !(@test_logs refused check_password("pw", one_byte))
    # A declared key length that disagrees with the stored hash's: `false` before too (the
    # lengths differ), now answered without deriving anything, and not a cost refusal.
    full = base64encode(_pbkdf2_sha256("pw", salt_b64, 1000; key_length = 32))
    @test check_password("pw", "sha256:1000:32:$salt_b64:$full")
    @test !(@test_logs check_password("pw", "sha256:1000:16:$salt_b64:$full"))

    # Unbounded work: each of these ran for hours, or forever, before.
    for stored in (
        "pbkdf2_sha256\$9223372036854775807\$s\$h",
        "pbkdf2_sha256\$$(MAX_PBKDF2_ITERATIONS + 1)\$s\$h",
        "sha256:9223372036854775807:32:$salt_b64:$(zeros_b64(32))",
        "sha256:$(MAX_PBKDF2_ITERATIONS + 1):32:$salt_b64:$(zeros_b64(32))",
        # Work is iterations x 32-byte blocks: a 64-byte key at half the ceiling is over it.
        "sha256:$(MAX_PBKDF2_ITERATIONS ÷ 2 + 1):64:$salt_b64:$(zeros_b64(64))",
        "sha256:1000:$(MAX_PBKDF2_KEY_LENGTH + 1):$salt_b64:$(zeros_b64(MAX_PBKDF2_KEY_LENGTH + 1))",
        "sha256:1000:100000000:$salt_b64:$(zeros_b64(32))",
        # Degenerate counts are refused, not handed to libcrypto (which would throw).
        "pbkdf2_sha256\$0\$s\$h",
        "pbkdf2_sha256\$-1\$s\$h",
        "sha256:0:32:$salt_b64:$(zeros_b64(32))",
    )
        @test !(@test_logs refused check_password("x", stored))
    end

    bcrypt4 = String(Bcrypt.GenerateFromPassword("pw", 4))
    @test check_password("pw", bcrypt4)
    @test check_password("pw", "bcrypt\$" * bcrypt4)
    @test check_password("pw", "{bcrypt}" * bcrypt4)
    # Relabelled just over the ceiling. Bcrypt.jl accepts up to 31 (~50 h); one step over is the
    # boundary that proves the bound, and a hash that would hang a run with the bound removed
    # would prove nothing more.
    relabelled = replace(bcrypt4, "\$04\$" => "\$$(lpad(MAX_BCRYPT_COST + 1, 2, '0'))\$")
    for stored in (relabelled, "bcrypt\$" * relabelled, "{bcrypt}" * relabelled)
        @test !(@test_logs refused check_password("pw", stored))
    end
    @test !(@test_logs refused matches(BCryptPasswordEncoder(), "pw", relabelled))
end

@testset "encoders cannot mint a hash their own matches refuses" begin
    @test_throws ArgumentError PBKDF2PasswordEncoder(iterations = MAX_PBKDF2_ITERATIONS + 1)
    @test_throws ArgumentError PBKDF2PasswordEncoder(key_length = MAX_PBKDF2_KEY_LENGTH + 1)
    @test_throws ArgumentError SpringSecurityPBKDF2PasswordEncoder(iterations = MAX_PBKDF2_ITERATIONS + 1)
    @test_throws ArgumentError SpringSecurityPBKDF2PasswordEncoder(key_length = MAX_PBKDF2_KEY_LENGTH + 1)
    @test_throws ArgumentError SpringSecurityPBKDF2PasswordEncoder(
        iterations = MAX_PBKDF2_ITERATIONS ÷ 2 + 1, key_length = 64)   # 2 blocks: over the work bound
    @test_throws ArgumentError BCryptPasswordEncoder(cost = MAX_BCRYPT_COST + 1)
    @test_throws ArgumentError DelegatingPasswordEncoder(pbkdf2_iterations = MAX_PBKDF2_ITERATIONS + 1)
    @test_throws ArgumentError DelegatingPasswordEncoder(bcrypt_cost = MAX_BCRYPT_COST + 1)
    @test_throws ArgumentError Nitro.Auth.password_needs_upgrade("x"; min_iterations = MAX_PBKDF2_ITERATIONS + 1)
    @test_throws ArgumentError make_password("x"; iterations = MAX_PBKDF2_ITERATIONS + 1)
    @test_throws ArgumentError make_password("x"; algorithm = "bcrypt", bcrypt_cost = MAX_BCRYPT_COST + 1)
    # The ceilings themselves are accepted.
    @test PBKDF2PasswordEncoder(iterations = MAX_PBKDF2_ITERATIONS).iterations == MAX_PBKDF2_ITERATIONS
    @test SpringSecurityPBKDF2PasswordEncoder(iterations = MAX_PBKDF2_ITERATIONS ÷ 2, key_length = 64).key_length == 64
    @test BCryptPasswordEncoder(cost = MAX_BCRYPT_COST).cost == MAX_BCRYPT_COST
end

@testset "an unknown user is an answer, not an error" begin
    # Used to be a MethodError -- a 500 from the documented login flow.
    @test check_password("x", nothing) == false
    @test check_password("", nothing) == false
    quiet() do
        @test !check_password("x", "!unusable")
        @test !check_password("x", "\$argon2id\$v=19\$m=65536,t=3,p=4\$c2FsdA\$aGFzaA")
        @test !check_password("x", "bcrypt\$not-a-bcrypt-hash")
    end
end

end

# Timing is the only observable of the property below, so it gets its own item, tagged `:slow`
# for `--skip-tags slow`. It compares measurements taken back to back under the same load, as a
# minimum over several runs, with a wide margin -- never against an absolute time.
@testitem "Password hashing cost (#311)" tags=[:auth, :security, :slow] setup=[NitroCommon] begin

using Test
using Nitro
import Nitro.Auth: check_password, make_password

mintime(f, n) = minimum(@elapsed(f()) for _ in 1:n)

@testset "no stored hash costs what a real check costs" begin
    # The username-enumeration oracle: returning at once for an unknown user answers the question
    # "does this account exist?". Each of these must hash at the default cost first.
    stored = make_password("right")
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        check_password("warm-up", stored)
        check_password("warm-up", nothing)
        real = mintime(() -> check_password("wrong", stored), 3)
        for unverifiable in (nothing, "!unusable", "plaintext", "bcrypt\$garbage",
                             "\$argon2id\$v=19\$m=65536,t=3,p=4\$c2FsdA\$aGFzaA")
            @test mintime(() -> check_password("wrong", unverifiable), 3) > 0.2 * real
        end
    end
end

end

@testitem "Password hashing concurrency bound (#587)" tags=[:auth, :security, :core] setup=[NitroCommon] begin

using Test
using Nitro
import Nitro.Auth: check_password, make_password, password_concurrency, set_password_concurrency!,
    _bounded, _password_gate, _PASSWORD_GATE, _default_password_concurrency

# Back to the lazily-sized default, as a fresh process has it.
reset_gate!() = (@atomic _PASSWORD_GATE.gate = nothing; nothing)

# Runs `n` tasks through `_bounded`, each parked 10 ms inside the gate, and returns the most that
# were ever inside at once. A parked task gives its thread back, so without a bound they overlap.
function peak_inside(n)
    inside = Threads.Atomic{Int}(0)
    peak = Threads.Atomic{Int}(0)
    tasks = [Threads.@spawn _bounded() do
                 Threads.atomic_max!(peak, Threads.atomic_add!(inside, 1) + 1)
                 sleep(0.01)
                 Threads.atomic_sub!(inside, 1)
             end for _ in 1:n]
    foreach(wait, tasks)
    return peak[]
end

# A call that must wait while the test holds the only permit: not done after `hold` seconds,
# done once the permit is released. Against an unbounded `f` the first check fails.
function waits_for_permit(f; hold = 0.5)
    set_password_concurrency!(1)
    gate = _password_gate().sem
    Base.acquire(gate)
    t = Threads.@spawn f()
    blocked = try
        timedwait(() -> istaskdone(t), hold; pollint = 0.01) === :timed_out
    finally
        Base.release(gate)
    end
    @test timedwait(() -> istaskdone(t), 60.0; pollint = 0.01) === :ok
    return blocked, fetch(t)
end

stored = make_password("right"; iterations = 1000)

try
    @testset "the default leaves two default threads free" begin
        # CI runs 1 and 2 threads, where the formula is 1 either way; pin it at other sizes too.
        @test [_default_password_concurrency(n) for n in (1, 2, 3, 4, 8, 16)] == [1, 1, 1, 2, 6, 14]
        reset_gate!()
        @test password_concurrency() == _default_password_concurrency()
    end

    @testset "the setter" begin
        @test_throws ArgumentError set_password_concurrency!(-1)
        @test set_password_concurrency!(3) == 3
        @test password_concurrency() == 3
        @test set_password_concurrency!(0) == 0
        @test password_concurrency() == 0
        @test isnothing(_password_gate().sem)
    end

    @testset "no more than the bound are ever inside" begin
        set_password_concurrency!(0)
        @test peak_inside(16) > 2           # the probe can see an overlap at all
        set_password_concurrency!(2)
        @test peak_inside(16) == 2
        set_password_concurrency!(1)
        @test peak_inside(8) == 1
    end

    @testset "check_password and make_password wait for a permit" begin
        blocked, ok = waits_for_permit(() -> check_password("right", stored))
        @test blocked && ok
        blocked, ok = waits_for_permit(() -> check_password("wrong", stored))
        @test blocked && !ok
        # The unknown-user path waits like a known one; otherwise a full gate would answer it
        # first, and the order of answers would tell the two apart.
        blocked, ok = waits_for_permit(() -> check_password("right", nothing))
        @test blocked && !ok
        blocked, hash = waits_for_permit(() -> make_password("right"; iterations = 1000))
        @test blocked && check_password("right", hash)
    end

    @testset "a refused password does not wait for a permit" begin
        set_password_concurrency!(1)
        gate = _password_gate().sem
        Base.acquire(gate)
        try
            long = "x"^(Nitro.Auth.MAX_PASSWORD_BYTES + 1)
            for f in (() -> check_password("", stored), () -> check_password(long, nothing),
                      () -> try make_password(long) catch e; e end)
                t = Threads.@spawn f()
                @test timedwait(() -> istaskdone(t), 10.0; pollint = 0.01) === :ok
            end
        finally
            Base.release(gate)
        end
    end

    @testset "the timing equalizer does not take a second permit" begin
        # `check_password(pw, nothing)` hashes through `make_password`'s body while it holds the
        # only permit. A reentrant acquire would wait on itself forever.
        set_password_concurrency!(1)
        for unverifiable in (nothing, "!unusable")
            t = Threads.@spawn check_password("pw", unverifiable)
            @test timedwait(() -> istaskdone(t), 60.0; pollint = 0.01) === :ok
            @test fetch(t) === false
        end
    end

    @testset "answers do not depend on the bound" begin
        for n in (0, 1, 4)
            set_password_concurrency!(n)
            @test check_password("right", stored)
            @test !check_password("wrong", stored)
            @test !check_password("right", nothing)
            @test check_password("right", make_password("right"; iterations = 1000))
        end
    end
finally
    reset_gate!()
end

end

# ── #1033 ───────────────────────────────────────────────────────────────────────────────────
#
# `exp_timeout` bounds only a token WITHOUT `exp`: an issuer that stamps `exp = iat + 30 days`
# gets 30 days, whatever the server's fallback says. `max_lifetime` is the opt-in server-side cap
# on any token's age, measured from `iat`, applied whether or not the token has `exp`.
@testitem "JWT max_lifetime (#1033)" tags=[:auth, :core] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
import Nitro.Auth: AuthError, validate_claims, decode_jwt, encode_jwt, jwt_validator

const NOW = 1_800_000_000
const MONTH = 30 * 24 * 3600
key = jwtkey("max-lifetime")

# The `AuthError` a call throws, so a test can say WHICH bound refused the token.
refusal(f) = try
    f()
    nothing
catch e
    e isa AuthError || rethrow()
    e.msg
end

@testset "a far exp does not outlive max_lifetime" begin
    # Issued past the window (300 + the default 30 s of skew + 1), with an exp a month away.
    old = Dict{String, Any}("sub" => "1", "iat" => NOW - 331, "exp" => NOW + MONTH)
    @test refusal(() -> validate_claims(old; max_lifetime = 300, now_ts = NOW)) == "JWT too old for max_lifetime"

    # Without `max_lifetime`, today's behaviour is pinned: the issuer's `exp` decides alone.
    @test validate_claims(old; now_ts = NOW) === old
    @test validate_claims(old; exp_timeout = 60, now_ts = NOW) === old

    # The same through `decode_jwt`, on a real signed token and the real clock.
    now_ts = trunc(Int, time())
    token = encode_jwt(Dict("sub" => "1", "iat" => now_ts - 3600, "exp" => now_ts + MONTH), key)
    @test decode_jwt(token, key)["sub"] == "1"
    @test refusal(() -> decode_jwt(token, key; max_lifetime = 300)) == "JWT too old for max_lifetime"
    @test decode_jwt(token, key; max_lifetime = 7200)["sub"] == "1"
end

@testset "the window, its skew edge, and one second past" begin
    claims(age) = Dict{String, Any}("iat" => NOW - age, "exp" => NOW + MONTH)
    @test validate_claims(claims(0); max_lifetime = 300, now_ts = NOW) isa AbstractDict
    @test validate_claims(claims(299); max_lifetime = 300, now_ts = NOW) isa AbstractDict
    # `iat_skew` widens the window: at exactly max_lifetime + iat_skew it is still accepted.
    @test validate_claims(claims(330); max_lifetime = 300, now_ts = NOW) isa AbstractDict
    @test refusal(() -> validate_claims(claims(331); max_lifetime = 300, now_ts = NOW)) == "JWT too old for max_lifetime"
    @test validate_claims(claims(300); max_lifetime = 300, iat_skew = 0, now_ts = NOW) isa AbstractDict
    @test refusal(() -> validate_claims(claims(301); max_lifetime = 300, iat_skew = 0, now_ts = NOW)) == "JWT too old for max_lifetime"
    @test validate_claims(claims(310); max_lifetime = 300, iat_skew = 10, now_ts = NOW) isa AbstractDict
    @test refusal(() -> validate_claims(claims(311); max_lifetime = 300, iat_skew = 10, now_ts = NOW)) == "JWT too old for max_lifetime"
end

@testset "max_lifetime requires iat" begin
    no_iat = Dict{String, Any}("sub" => "1", "exp" => NOW + 60)
    @test validate_claims(no_iat; now_ts = NOW) === no_iat
    msg = refusal(() -> validate_claims(no_iat; max_lifetime = 300, now_ts = NOW))
    @test msg == "JWT missing iat claim, which max_lifetime requires"
end

@testset "without exp, the earlier of exp_timeout and max_lifetime wins" begin
    aged(age) = Dict{String, Any}("sub" => "1", "iat" => NOW - age)
    # max_lifetime is the earlier bound.
    @test refusal(() -> validate_claims(aged(400); exp_timeout = 600, max_lifetime = 300, iat_skew = 0, now_ts = NOW)) ==
        "JWT too old for max_lifetime"
    # exp_timeout is the earlier bound.
    @test refusal(() -> validate_claims(aged(400); exp_timeout = 300, max_lifetime = 600, iat_skew = 0, now_ts = NOW)) ==
        "JWT expired (iat too old)"
    @test validate_claims(aged(200); exp_timeout = 300, max_lifetime = 600, iat_skew = 0, now_ts = NOW) isa AbstractDict
    @test validate_claims(aged(200); exp_timeout = 600, max_lifetime = 300, iat_skew = 0, now_ts = NOW) isa AbstractDict
end

@testset "with exp, the earlier of exp and max_lifetime wins" begin
    # A young token past its own exp is refused by exp, not by the cap.
    expired = Dict{String, Any}("iat" => NOW - 100, "exp" => NOW - 60)
    @test refusal(() -> validate_claims(expired; max_lifetime = 300, now_ts = NOW)) == "JWT expired"
end

@testset "a max_lifetime that is not positive is refused at construction" begin
    # The ArgumentError is the max_lifetime check's, not some other construction check's. A Float
    # is refused too: typed `Union{Int, Nothing}` downstream, it would fail on every request.
    construction_error(value) = try
        jwt_validator(key; max_lifetime = value)
        nothing
    catch e
        e isa ArgumentError || rethrow()
        e.msg
    end
    for value in (0, -1, 300.0)
        msg = construction_error(value)
        @test msg !== nothing && occursin("max_lifetime must be a positive Int", msg)
    end
    @test jwt_validator(key; max_lifetime = 300) isa Function
    @test jwt_validator(key; max_lifetime = nothing) isa Function
    # The direct entry points refuse it too, rather than refusing every token.
    @test_throws ArgumentError validate_claims(Dict{String, Any}("iat" => NOW); max_lifetime = 0, now_ts = NOW)
    @test_throws ArgumentError decode_jwt(encode_jwt(Dict("sub" => "1"), key), key; max_lifetime = -1)
    # The messages carry the configured number, never a token or a secret.
    msg = try jwt_validator(key; max_lifetime = 0); "" catch e; e.msg end
    @test occursin("max_lifetime", msg) && !occursin(key, msg)
end

@testset "the refusal reaches a request through the auth middleware" begin
    now_ts = trunc(Int, time())
    old = encode_jwt(Dict("sub" => "1", "iat" => now_ts - 3600, "exp" => now_ts + MONTH), key)
    fresh = encode_jwt(Dict("sub" => "1", "iat" => now_ts, "exp" => now_ts + MONTH), key)

    bearer_app = App(mod = @__MODULE__)
    urlpatterns(bearer_app, "", path("/me", req -> "me";
        middleware = [BearerAuth(jwt_validator(key; max_lifetime = 300))]))
    via_bearer(tok) = internalrequest(bearer_app, Request("GET", "/me", ["Authorization" => "Bearer " * tok])).status
    @test via_bearer(fresh) == 200
    @test via_bearer(old) == 401

    cookie_app = App(mod = @__MODULE__)
    urlpatterns(cookie_app, "", path("/me", req -> "me";
        middleware = [CookieAuthMiddleware(jwt_validator(key; max_lifetime = 300))]))
    via_cookie(tok) = internalrequest(cookie_app, Request("GET", "/me", ["Cookie" => "auth_token=" * tok])).status
    @test via_cookie(fresh) == 200
    @test via_cookie(old) == 401

    # Without the cap, the same old token authenticates: its exp is a month away.
    open_app = App(mod = @__MODULE__)
    urlpatterns(open_app, "", path("/me", req -> "me"; middleware = [BearerAuth(jwt_validator(key))]))
    @test internalrequest(open_app, Request("GET", "/me", ["Authorization" => "Bearer " * old])).status == 200
end

end

@testitem "decode_jwt: an unusable time claim is an AuthError (#1148)" tags=[:auth, :security, :core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro.Auth: encode_jwt, decode_jwt, jwt_validator, AuthError

key = jwtkey("time-claims")
now_ts = trunc(Int, time())
# Signed by the issuer, so only its mistake sends one; a caller of `decode_jwt` catches `AuthError`.
app = App()
urlpatterns(app, "", path("/me", req -> "me"; method = "GET", middleware = [BearerAuth(jwt_validator(key))]))
for claim in ("iat", "exp", "nbf"), bad in (true, 1e300, big(10)^30, -1e19)
    claims = Dict{String, Any}("sub" => "1", "iat" => now_ts, "exp" => now_ts + 600, claim => bad)
    token = encode_jwt(claims, key)
    @test_throws AuthError decode_jwt(token, key)
    @test internalrequest(app, Request("GET", "/me", ["Authorization" => "Bearer $token"])).status == 401
end
end
