@testitem "Crypto extension" tags=[:extension, :security] setup=[NitroCommon] begin
using SHA
using Base64
using Random

@testset "NitroCryptoExt Tests" begin

    secret = "super-secret-key-0123456789abcdef"
    payload = "sensitive-user-data-123"
    # #309: a token is sealed for one purpose (the cookie name) and opens only for it.
    purpose = "crypto-test"

    @testset "Integrity Check (Tampering)" begin
        encrypted = Nitro.Crypto.encrypt_payload(secret, payload; purpose)

        # Tamper with the ciphertext (Base64 encoded)
        # We replace one valid Base64URL char with another near the end. Not the LAST char: with
        # the #309 layout this token's byte count leaves 2 unused bits in the last char, so an
        # A<->B flip there can change nothing at all.
        chars = collect(encrypted)
        chars[end-1] = chars[end-1] == 'A' ? 'B' : 'A'
        tampered = join(chars)

        @test_throws Nitro.Errors.CookieError Nitro.Crypto.decrypt_payload(secret, tampered; purpose)
    end

    @testset "Invalid Secret" begin
        encrypted = Nitro.Crypto.encrypt_payload(secret, payload; purpose)
        @test_throws Nitro.Errors.CookieError Nitro.Crypto.decrypt_payload("wrong-secret-0123456789abcdefghij", encrypted; purpose)
    end

    @testset "Malformed Payloads" begin
        @test_throws Nitro.Errors.CookieError Nitro.Crypto.decrypt_payload(secret, "not-base64-!@#\$"; purpose)
        @test_throws Nitro.Errors.CookieError Nitro.Crypto.decrypt_payload(secret, "abcd"; purpose) # too short
    end

    @testset "Large Payloads" begin
        large_payload = "a" ^ 10_000
        encrypted = Nitro.Crypto.encrypt_payload(secret, large_payload; purpose)
        decrypted = Nitro.Crypto.decrypt_payload(secret, encrypted; purpose)
        @test decrypted == large_payload
    end

    @testset "Non-Determinism (IV Randomization)" begin
        # Encrypting the same thing twice should yield different results due to random IV
        enc1 = Nitro.Crypto.encrypt_payload(secret, payload; purpose)
        enc2 = Nitro.Crypto.encrypt_payload(secret, payload; purpose)
        @test enc1 != enc2
        @test Nitro.Crypto.decrypt_payload(secret, enc1; purpose) == payload
        @test Nitro.Crypto.decrypt_payload(secret, enc2; purpose) == payload
    end

    @testset "Unicode & Special Characters" begin
        unicode_payload = "🚀 Nitro.jl is fast! ⚡ (ñ, ü, 中文)"
        encrypted = Nitro.Crypto.encrypt_payload(secret, unicode_payload; purpose)
        decrypted = Nitro.Crypto.decrypt_payload(secret, encrypted; purpose)
        @test decrypted == unicode_payload
    end

    @testset "Empty Payload" begin
        empty_payload = ""
        encrypted = Nitro.Crypto.encrypt_payload(secret, empty_payload; purpose)
        decrypted = Nitro.Crypto.decrypt_payload(secret, encrypted; purpose)
        @test decrypted == empty_payload
    end

    @testset "Base64URL Padding Symmetry" begin
        # Test strings of different lengths to trigger 0, 1, 2 pad variations in the manual decoder
        for len in 1:10
            p = "x" ^ len
            enc = Nitro.Crypto.encrypt_payload(secret, p; purpose)
            @test Nitro.Crypto.decrypt_payload(secret, enc; purpose) == p
        end
    end

    @testset "Key Derivation Consistency" begin
        # Same secret should always produce same encryption (deterministic key derivation)
        # Note: IV is random, so encrypted values differ, but decryption with same key succeeds
        secret_consistent = "consistent-key-for-derivation-0123"
        payload1 = "data1"
        payload2 = "data2"

        enc1a = Nitro.Crypto.encrypt_payload(secret_consistent, payload1; purpose)
        enc1b = Nitro.Crypto.encrypt_payload(secret_consistent, payload1; purpose)

        # Both encrypt to different ciphertexts (different IVs) but both decrypt correctly
        @test enc1a != enc1b
        @test Nitro.Crypto.decrypt_payload(secret_consistent, enc1a; purpose) == payload1
        @test Nitro.Crypto.decrypt_payload(secret_consistent, enc1b; purpose) == payload1

        # Different payloads produce different ciphertexts
        enc2 = Nitro.Crypto.encrypt_payload(secret_consistent, payload2; purpose)
        @test enc2 != enc1a
        @test enc2 != enc1b
    end

    @testset "IV Uniqueness Protection" begin
        # Verify that sequential encryptions use different IVs
        payload_iv = "test-payload-for-iv"

        encrypted_values = [Nitro.Crypto.encrypt_payload(secret, payload_iv; purpose) for _ in 1:10]

        # All encrypted values should be unique (due to random IV)
        @test length(unique(encrypted_values)) == 10

        # But all should decrypt to same value
        decrypted_values = [Nitro.Crypto.decrypt_payload(secret, enc; purpose) for enc in encrypted_values]
        @test all(dv == payload_iv for dv in decrypted_values)
    end

    @testset "Thread-Safe Concurrent Operations" begin
        # Test concurrent encrypt/decrypt in multiple threads
        n_threads = 10
        n_ops = 20

        results = Vector{String}(undef, n_threads * n_ops)
        payloads = ["payload_$i" for i in 1:(n_threads * n_ops)]

        # Concurrent encryption
        Threads.@threads for i in 1:(n_threads * n_ops)
            enc = Nitro.Crypto.encrypt_payload(secret, payloads[i]; purpose)
            results[i] = enc
        end

        # Concurrent decryption
        decrypted = Vector{String}(undef, n_threads * n_ops)
        Threads.@threads for i in 1:(n_threads * n_ops)
            decrypted[i] = Nitro.Crypto.decrypt_payload(secret, results[i]; purpose)
        end

        # Verify all decrypted correctly
        @test all(decrypted[i] == payloads[i] for i in 1:(n_threads * n_ops))
    end

    @testset "IV Region Tampering Specific" begin
        # Test that tampering specifically in the IV region is detected. Since #309 the token
        # leads with a version byte, so the IV is decoded bytes 2:13.
        encrypted = Nitro.Crypto.encrypt_payload(secret, payload; purpose)

        # Base64 chars 1-2 carry the version byte; char 3 carries decoded bytes 2-3, both IV
        chars = collect(encrypted)

        # Tamper with the third character (guaranteed to be in IV region)
        chars[3] = chars[3] == 'A' ? 'B' : 'A'
        tampered_iv = join(chars)

        # Should fail due to IV mismatch in GCM authentication
        @test_throws Nitro.Errors.CookieError Nitro.Crypto.decrypt_payload(secret, tampered_iv; purpose)
    end

    @testset "Auth Tag Tampering Detection" begin
        # Test that tampering in the authentication tag is detected
        encrypted = Nitro.Crypto.encrypt_payload(secret, payload; purpose)

        # Auth tag is the last ~21 Base64 characters (16 bytes)
        chars = collect(encrypted)

        # Flip a character in the tag region. Not the LAST one: since #309 this token's byte
        # count leaves 2 unused bits there, so turning a 'B'/'C'/'D' into 'A' would change no
        # byte at all -- a ~5% flake. The second-to-last character is all data bits.
        chars[end-1] = chars[end-1] == 'A' ? 'Z' : 'A'
        tampered_tag = join(chars)

        @test_throws Nitro.Errors.CookieError Nitro.Crypto.decrypt_payload(secret, tampered_tag; purpose)
    end

    @testset "Short Secret Key Handling" begin
        # #309: a key under 32 bytes is REFUSED, in both directions. This testset used to assert
        # a 5-byte key worked; the third source adjudicating the inversion is
        # docs/src/tutorial/cookies/security.md, whose key example has always read
        # "k3y-must-be-32-bytes-long". HKDF assumes a high-entropy key, and one captured cookie is
        # enough to test guesses against a short one offline.
        short_key = "short"
        payload_short = "data-with-short-key"

        # Encryption refuses the short key -- configuration, so ArgumentError, not CookieError
        @test_throws ArgumentError Nitro.Crypto.encrypt_payload(short_key, payload_short; purpose)

        # Decryption refuses it too, before it looks at the token
        encrypted = Nitro.Crypto.encrypt_payload(secret, payload_short; purpose)
        @test_throws ArgumentError Nitro.Crypto.decrypt_payload(short_key, encrypted; purpose)
        @test_throws ArgumentError Nitro.Crypto.decrypt_payload("wrong", encrypted; purpose)
    end

    @testset "Ciphertext Structure Validation" begin
        # Validate the Basic structure of encrypted output
        # Expected: Base64URL-encoded (version || IV || ciphertext || auth_tag) since #309
        encrypted = Nitro.Crypto.encrypt_payload(secret, payload; purpose)

        # Should be non-empty Base64URL string
        @test !isempty(encrypted)
        @test isa(encrypted, String)

        # Should only contain Base64URL characters (no +, /, =)
        @test !contains(encrypted, "+")
        @test !contains(encrypted, "/")
        @test !contains(encrypted, "=")

        # Should be decodable as Base64
        try
            # Convert Base64URL to standard Base64 for validation
            std_b64 = replace(encrypted, '-' => '+', '_' => '/')
            padding = length(std_b64) % 4
            if padding > 0
                std_b64 *= "=" ^ (4 - padding)
            end
            decoded = base64decode(std_b64)
            # #309: at least version (1) + IV (12) + iat/exp header (16) + Tag (16); was IV + Tag
            @test length(decoded) >= 45
        catch
            @test false  # Should not fail Base64 decode
        end
    end

    @testset "Decryption State Consistency" begin
        # Test that decryption doesn't have side effects
        payload_state = "state-test-payload"
        encrypted_state = Nitro.Crypto.encrypt_payload(secret, payload_state; purpose)

        # Decrypt multiple times, should always succeed
        for _ in 1:5
            result = Nitro.Crypto.decrypt_payload(secret, encrypted_state; purpose)
            @test result == payload_state
        end

        # Interleaved encrypt/decrypt should maintain state
        p1 = "first"
        p2 = "second"
        enc1 = Nitro.Crypto.encrypt_payload(secret, p1; purpose)
        enc2 = Nitro.Crypto.encrypt_payload(secret, p2; purpose)

        # Decrypt in mixed order
        @test Nitro.Crypto.decrypt_payload(secret, enc2; purpose) == p2
        @test Nitro.Crypto.decrypt_payload(secret, enc1; purpose) == p1
        @test Nitro.Crypto.decrypt_payload(secret, enc2; purpose) == p2
    end

    @testset "Multiple Secrets Isolation" begin
        # Test that data encrypted with one secret cannot be decrypted with another
        secret1 = "secret-one-1234567890-0123456789ab"
        secret2 = "secret-two-1234567890-0123456789ab"
        payload_isolation = "isolated-message"

        enc_with_secret1 = Nitro.Crypto.encrypt_payload(secret1, payload_isolation; purpose)

        # Should decrypt with correct secret
        @test Nitro.Crypto.decrypt_payload(secret1, enc_with_secret1; purpose) == payload_isolation

        # Should NOT decrypt with wrong secret
        @test_throws Nitro.Errors.CookieError Nitro.Crypto.decrypt_payload(secret2, enc_with_secret1; purpose)
    end

    @testset "Null Byte Handling" begin
        # Test payloads containing null bytes
        payload_null = "data\0with\0nulls"
        encrypted_null = Nitro.Crypto.encrypt_payload(secret, payload_null; purpose)
        decrypted_null = Nitro.Crypto.decrypt_payload(secret, encrypted_null; purpose)

        @test decrypted_null == payload_null
        @test contains(decrypted_null, "\0")
    end

    @testset "libcrypto HMAC-SHA256 matches SHA.jl byte for byte (#449)" begin
        # `_hmac_sha256` signs and verifies every JWT and CSRF token. It moved from
        # `SHA.hmac_sha256` to libcrypto (#449), and then from libcrypto's one-shot `HMAC` to
        # RFC 2104 written out over a once-fetched digest (#837); hold it to SHA.jl over every key
        # length that matters -- empty, inside the 64-byte block, exactly one block, and longer
        # (hashed first) -- and messages from empty up, as raw bytes including NUL and non-UTF-8.
        hmac = Nitro.Crypto._hmac_sha256
        rng = Random.RandomDevice()
        reference(key, message) = SHA.hmac_sha256(Vector{UInt8}(codeunits(key)), Vector{UInt8}(codeunits(message)))
        mismatches = Tuple{Int, Int}[]
        for key_length in vcat(0:3, 31:33, 63:65, 127:129, 200), message_length in (0, 1, 55, 64, 65, 300)
            key = String(rand(rng, UInt8, key_length))
            message = String(rand(rng, UInt8, message_length))
            hmac(key, message) == reference(key, message) || push!(mismatches, (key_length, message_length))
        end
        @test mismatches == Tuple{Int, Int}[]
        # RFC 4231's HMAC-SHA-256 vectors, independent of both implementations. Case 5 is left out
        # because it tests truncated output. The key lengths are 20, 4, 20, 25 and 131, so case 6
        # and case 7 take the hash-the-key-first branch.
        rfc4231 = [
            (repeat("\x0b", 20), "Hi There",
             "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"),
            ("Jefe", "what do ya want for nothing?",
             "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"),
            (String(fill(0xaa, 20)), String(fill(0xdd, 50)),
             "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"),
            (String(UInt8.(1:25)), String(fill(0xcd, 50)),
             "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b"),
            (String(fill(0xaa, 131)), "Test Using Larger Than Block-Size Key - Hash Key First",
             "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"),
            (String(fill(0xaa, 131)),
             "This is a test using a larger than block-size key and a larger than block-size data. " *
             "The key needs to be hashed before being used by the HMAC algorithm.",
             "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"),
        ]
        @test [bytes2hex(hmac(key, message)) for (key, message, _) in rfc4231] == last.(rfc4231)
        # Concurrent MACs share the once-fetched digest and nothing else: each task holds its own
        # context and pad, so every result must still match.
        pairs = [(String(rand(rng, UInt8, rand(rng, 0:130))), String(rand(rng, UInt8, rand(rng, 0:300))))
                 for _ in 1:64]
        expected = [reference(key, message) for (key, message) in pairs]
        concurrent = [Threads.@spawn([hmac(key, message) for _ in 1:50, (key, message) in pairs])
                      for _ in 1:4]
        @test all(fetch(task) == repeat(permutedims(expected), 50) for task in concurrent)
        # A view MACs exactly its own bytes, and any other string type its UTF-8 bytes.
        @test hmac("k", SubString("xxpayloadyy", 3, 9)) == reference("k", "payload")
        @test hmac(Test.GenericString("k"), Test.GenericString("payload")) == reference("k", "payload")
        # On the heap: the 32-byte MAC and the 64-byte pad (#837), nothing else. Min of 5 runs
        # (`allocs`, #511).
        @testset let mac = allocs(() -> hmac("k", "payload"))
            @test mac.bytes < 256
        end
    end

end
end

@testitem "secure_random_bytes leaves no error behind when OpenSSL fails (#1142)" tags=[:extension, :security] setup=[NitroCommon] begin
using Test
using OpenSSL_jll: libcrypto

# OpenSSL's queue is per OS thread, so an error left in it is read by whatever libcrypto call runs
# there next. An empty `RAND_METHOD` makes `RAND_bytes` fail and queue one.
queued() = (@ccall libcrypto.ERR_peek_error()::Culong) != 0
method = fill(C_NULL, 6)
fails() = @ccall libcrypto.RAND_bytes(zeros(UInt8, 4)::Ptr{UInt8}, 4::Cint)::Cint
task = Threads.@spawn begin
    current_task().sticky = true
    GC.@preserve method begin
        @ccall libcrypto.RAND_set_rand_method(pointer(method)::Ptr{Cvoid})::Cint
        try
            control = fails() != 1 && queued()
            @ccall libcrypto.ERR_clear_error()::Cvoid
            thrown = try Nitro.Crypto.secure_random_bytes(4); nothing catch e; e end
            (control, thrown, queued())
        finally
            @ccall libcrypto.RAND_set_rand_method(C_NULL::Ptr{Cvoid})::Cint
            @ccall libcrypto.ERR_clear_error()::Cvoid
        end
    end
end
control, thrown, left = fetch(task)
@test control
@test thrown isa ErrorException && occursin("RAND_bytes", thrown.msg)
@test !left
@test length(Nitro.Crypto.secure_random_bytes(8)) == 8
end
