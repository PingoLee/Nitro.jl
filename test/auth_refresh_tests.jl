# The refresh-token lifecycle (#231): the store contract, rotation, reuse detection and the pruner.
# Every item builds its own store; nothing here touches the global app.

# ── The store: contract and `MemoryRefreshTokenStore` ───────────────────────────────────────

@testitem "refresh tokens: the store contract (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    struct EmptyRefreshStore <: AbstractRefreshTokenStore end
    @test Set(missing_refresh_store_methods(EmptyRefreshStore)) ==
          Set([:record_refresh_token!, :consume_refresh_token!, :revoke_refresh_family!,
               :revoke_refresh_subject!, :prune_refresh_tokens!])
    @test isempty(missing_refresh_store_methods(MemoryRefreshTokenStore))
    s = EmptyRefreshStore()
    @test_throws Nitro.Errors.StoreInterfaceError consume_refresh_token!(s, "secret-fam", "secret-jti"; at = 0)
    @test_throws Nitro.Errors.StoreInterfaceError record_refresh_token!(s, RefreshTokenRecord("j", "f", "s", 0); new_family = true)
    @test_throws Nitro.Errors.StoreInterfaceError revoke_refresh_family!(s, "f")
    @test_throws Nitro.Errors.StoreInterfaceError prune_refresh_tokens!(s; at = 0)
    @test_throws Nitro.Errors.StoreInterfaceError revoke_refresh_subject!(s, "secret-sub")
    @test_throws Nitro.Errors.StoreInterfaceError revoke_refresh_subject(s, "secret-sub")
    # Required, not optional with a no-op default (#902): a store that lacks it says so, by name,
    # and the error does not echo the subject it was handed.
    sub_err = try; revoke_refresh_subject!(s, "secret-sub"); catch e; e; end
    @test occursin("revoke_refresh_subject!", sprint(showerror, sub_err))
    @test !occursin("secret-sub", sprint(showerror, sub_err))
    # The interface error names the store, never the family or jti it was handed.
    err = try; consume_refresh_token!(s, "secret-fam", "secret-jti"; at = 0); catch e; e; end
    @test !occursin("secret-jti", sprint(showerror, err))
    @test !occursin("secret-fam", sprint(showerror, err))
    @test occursin("missing_refresh_store_methods", sprint(showerror, err))

    @test_throws ArgumentError RefreshTokenMiss(:nope)
    @test RefreshTokenMiss(:reused).reason === :reused
    # The record type renders neither its jti nor its family.
    @test !occursin("secret-jti", repr(RefreshTokenRecord("secret-jti", "secret-fam", "7", 0)))
    @test !occursin("secret-fam", repr(RefreshTokenRecord("secret-jti", "secret-fam", "7", 0)))
end

@testitem "refresh tokens: MemoryRefreshTokenStore records, consumes, revokes and prunes (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Dates
    using Nitro.Auth

    rec(jti, fam, exp) = RefreshTokenRecord(jti, fam, "7", exp)
    store = MemoryRefreshTokenStore()

    # `new_family` decides whether the family must be absent, or present with no current token.
    @test record_refresh_token!(store, rec("a1", "A", 1_000); new_family = true)
    @test !record_refresh_token!(store, rec("a2", "A", 1_000); new_family = true)    # exists
    @test !record_refresh_token!(store, rec("x1", "X", 1_000); new_family = false)   # absent
    @test !record_refresh_token!(store, rec("a2", "A", 2_000); new_family = false)   # A still has a current token

    # Consume takes the current token once; the family then waits for its successor.
    first = consume_refresh_token!(store, "A", "a1"; at = 500)
    @test first isa RefreshTokenRecord && first.jti == "a1" && first.family == "A" && first.subject == "7"
    @test consume_refresh_token!(store, "A", "a1"; at = 500).reason === :reused       # second presentation
    # A family never changes subject: a successor for anyone else is refused, with no write.
    @test !record_refresh_token!(store, RefreshTokenRecord("a2", "A", "8", 2_000); new_family = false)
    @test record_refresh_token!(store, rec("a2", "A", 2_000); new_family = false)    # the successor
    @test consume_refresh_token!(store, "A", "a1"; at = 500).reason === :reused       # still recognized
    @test consume_refresh_token!(store, "Z", "a1"; at = 500).reason === :unknown
    @test consume_refresh_token!(store, "A", "a2"; at = 2_000).reason === :expired    # boundary is expired

    # Revoking removes the family: its tokens are unknown and nothing can be recorded into it.
    revoke_refresh_family!(store, "A")
    revoke_refresh_family!(store, "A")                                               # idempotent
    revoke_refresh_family!(store, "never-seen")                                      # a no-op
    @test consume_refresh_token!(store, "A", "a2"; at = 500).reason === :unknown
    @test !record_refresh_token!(store, rec("a3", "A", 3_000); new_family = false)

    # Prune at a chosen instant -- the janitor's tick, called directly: deterministic, no sleep.
    # A family lives until its LATEST token's expiry, so an old token with a longer `ttl` than the
    # current one is still caught as a reuse after the current one has expired.
    @test record_refresh_token!(store, rec("b1", "B", 5_000); new_family = true)
    @test consume_refresh_token!(store, "B", "b1"; at = 0) isa RefreshTokenRecord
    @test record_refresh_token!(store, rec("b2", "B", 1_500); new_family = false)
    prune_refresh_tokens!(store; at = 2_500)
    @test consume_refresh_token!(store, "B", "b1"; at = 2_500).reason === :reused
    prune_refresh_tokens!(store; at = 5_000)
    @test consume_refresh_token!(store, "B", "b1"; at = 0).reason === :unknown
    @test isempty(store.families)

    # The count bound: a new sign-in evicts the least recently used family, which then fails closed.
    small = MemoryRefreshTokenStore(max_tokens = 3)
    for i in 1:4
        @test record_refresh_token!(small, rec("t$i", "F$i", 1_000); new_family = true)
    end
    @test consume_refresh_token!(small, "F1", "t1"; at = 0).reason === :unknown
    @test consume_refresh_token!(small, "F4", "t4"; at = 0) isa RefreshTokenRecord
    @test_throws ArgumentError MemoryRefreshTokenStore(max_tokens = 0)
    @test !occursin("F4", repr(small))

    # The bound counts sign-ins, never refreshes. Ten rotations of B add no row, so A's live token
    # survives in a store that holds two families, and B's oldest token is still a reuse.
    churn = MemoryRefreshTokenStore(max_tokens = 2)
    @test record_refresh_token!(churn, rec("a", "A", 1_000); new_family = true)
    @test record_refresh_token!(churn, rec("b0", "B", 1_000); new_family = true)
    for i in 1:10
        @test consume_refresh_token!(churn, "B", "b$(i - 1)"; at = 0) isa RefreshTokenRecord
        @test record_refresh_token!(churn, rec("b$i", "B", 1_000); new_family = false)
    end
    @test consume_refresh_token!(churn, "A", "a"; at = 0) isa RefreshTokenRecord
    @test consume_refresh_token!(churn, "B", "b0"; at = 0).reason === :reused

    # Sign-in/sign-out cycles do not fill the table either: revoking deletes the family.
    cycle = MemoryRefreshTokenStore(max_tokens = 2)
    @test record_refresh_token!(cycle, rec("idle", "I", 1_000); new_family = true)
    for i in 1:5
        @test record_refresh_token!(cycle, rec("l$i", "L$i", 1_000); new_family = true)
        revoke_refresh_family!(cycle, "L$i")
    end
    @test consume_refresh_token!(cycle, "I", "idle"; at = 0) isa RefreshTokenRecord

    # The CAS: N concurrent consumes of one token, exactly one record.
    shared = MemoryRefreshTokenStore()
    @test record_refresh_token!(shared, rec("c1", "C", 1_000); new_family = true)
    outcomes = fetch.([Threads.@spawn consume_refresh_token!(shared, "C", "c1"; at = 0) for _ in 1:16])
    @test count(o -> o isa RefreshTokenRecord, outcomes) == 1
    @test all(o -> o isa RefreshTokenRecord || o.reason === :reused, outcomes)

    # The janitor: `RefreshTokenPruner` is the shared `_janitor` discipline, so it ticks the store's
    # prune, its hooks are idempotent, and it stops on shutdown.
    struct CountingStore <: AbstractRefreshTokenStore
        calls::Threads.Atomic{Int}
    end
    Nitro.Auth.prune_refresh_tokens!(s::CountingStore; at::Int) = (Threads.atomic_add!(s.calls, 1); nothing)
    counting = CountingStore(Threads.Atomic{Int}(0))
    lf = RefreshTokenPruner(counting; interval = Millisecond(20))
    @test lf isa Nitro.LifecycleMiddleware
    task = lf.on_startup()
    @test task isa Task
    @test lf.on_startup() === nothing
    @test timedwait(() -> counting.calls[] > 0, 10.0) === :ok
    lf.on_shutdown()
    @test timedwait(() -> istaskdone(task), 10.0) === :ok
    @test_throws ArgumentError RefreshTokenPruner(counting; interval = Month(1))
end

@testitem "refresh tokens: the first eviction warns once, naming only the bound (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    # Only a sign-in adds a family, so a client looping the login route is what fills the table.
    # The store says so once: the first eviction warns, later ones do not, and the record names
    # the bound and nothing a token carries.
    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore(max_tokens = 2)
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    tokens = Base.CoreLogging.with_logger(logger) do
        filled = [issue_refresh_token(store, "42"; secret) for _ in 1:2]
        # Full, but nothing evicted yet: no warning.
        @test isempty(lock(() -> copy(logger.logs), logger.lock))
        # Rotation rewrites a row and never adds one, so it never evicts.
        filled[2] = rotate_refresh_token(store, filled[2]; secret).refresh_token
        @test isempty(lock(() -> copy(logger.logs), logger.lock))
        vcat(filled, [issue_refresh_token(store, "42"; secret) for _ in 1:2])   # two evictions
    end
    records = lock(() -> copy(logger.logs), logger.lock)
    @test length(records) == 1
    warning = only(records)
    @test warning.level == Base.CoreLogging.Warn
    @test occursin("MemoryRefreshTokenStore is full", string(warning.message))
    @test Dict(warning.kwargs) == Dict(:max_tokens => 2)
    sentinels = String[secret]
    for token in tokens
        claims = decode_jwt(token, secret)
        append!(sentinels, (token, claims["jti"], claims["fam"]))
    end
    @test !any(s -> occursin(s, string(warning.message)) || occursin(s, string(warning.kwargs)), sentinels)
    # The two oldest families were evicted, and fail closed.
    err = try; rotate_refresh_token(store, tokens[1]; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :unknown
end

# ── Rotation ────────────────────────────────────────────────────────────────────────────────

@testitem "refresh tokens: rotation spends the old jti and issues a new one (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    ts() = Nitro.Auth._current_timestamp()
    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()
    token = issue_refresh_token(store, "42"; secret, claims = Dict("role" => "driver"))
    claims = decode_jwt(token, secret)
    @test claims["token_use"] == "refresh"
    @test claims["sub"] == "42"
    @test claims["role"] == "driver"
    @test claims["exp"] - claims["iat"] == Nitro.Auth.DEFAULT_REFRESH_TTL_SECONDS
    @test claims["jti"] isa String && length(claims["jti"]) == 22   # 128 bits, base64url
    @test claims["fam"] isa String && length(claims["fam"]) == 22

    rotation = rotate_refresh_token(store, token; secret, ttl = 600)
    @test rotation isa RefreshRotation
    next = decode_jwt(rotation.refresh_token, secret)
    @test next["jti"] != claims["jti"]
    @test next["fam"] == claims["fam"]
    @test next["sub"] == "42" && next["role"] == "driver" && next["token_use"] == "refresh"
    @test next["exp"] - next["iat"] == 600
    # The access claims are the app's to sign: its claims, `sub`, and the access discriminator.
    @test rotation.access_claims == Dict{String, Any}("sub" => "42", "role" => "driver",
                                                       "token_use" => "access")
    @test !occursin(rotation.refresh_token, repr(rotation))

    # The old token is no longer current, the new one is -- read straight off the store.
    old = consume_refresh_token!(store, claims["fam"], claims["jti"]; at = ts())
    @test old isa RefreshTokenMiss && old.reason === :reused
    fresh = consume_refresh_token!(store, next["fam"], next["jti"]; at = ts())
    @test fresh isa RefreshTokenRecord && fresh.subject == "42"

    # The issuance contract.
    @test_throws ArgumentError issue_refresh_token(store, "42"; secret, claims = Dict("jti" => "x"))
    @test_throws ArgumentError issue_refresh_token(store, "42"; secret, claims = Dict("fam" => "x"))
    @test_throws ArgumentError issue_refresh_token(store, "42"; secret, claims = Dict(:token_use => "access"))
    @test_throws ArgumentError issue_refresh_token(store, ""; secret)
    @test_throws ArgumentError issue_refresh_token(store, "42"; secret, ttl = 0)
    # Family ids are never caller-chosen (a chosen one could revive a revoked family).
    @test_throws MethodError issue_refresh_token(store, "42"; secret, family = "device-1")

    # A store at its bound: a token of an evicted family is refused, never honoured.
    small = MemoryRefreshTokenStore(max_tokens = 3)
    tokens = [issue_refresh_token(small, string(i); secret) for i in 1:4]
    err = try; rotate_refresh_token(small, tokens[1]; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :unknown
    @test rotate_refresh_token(small, tokens[4]; secret) isa RefreshRotation

    @test_throws ArgumentError RefreshTokenError(:nope)
end

@testitem "refresh tokens: only verified refresh tokens reach the store (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    reason(f) = try; f(); nothing; catch e; e isa RefreshTokenError ? e.reason : rethrow(); end
    ts() = Nitro.Auth._current_timestamp()

    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()

    # `decode_jwt`'s time bound still holds: a token past its `exp` (beyond the skew) is refused
    # before the store is asked, so the family's current token is NOT taken by the attempt.
    @test record_refresh_token!(store, RefreshTokenRecord("jti-old", "fam-old", "42", ts() - 3600);
                                new_family = true)
    stale = encode_jwt(Dict("sub" => "42", "jti" => "jti-old", "fam" => "fam-old",
                            "token_use" => "refresh", "iat" => ts() - 7200, "exp" => ts() - 3600), secret)
    @test reason(() -> rotate_refresh_token(store, stale; secret)) === :invalid
    @test consume_refresh_token!(store, "fam-old", "jti-old"; at = ts() - 7200) isa RefreshTokenRecord

    token = issue_refresh_token(store, "42"; secret)
    claims = decode_jwt(token, secret)
    jti, fam = claims["jti"], claims["fam"]
    # Wrong key, forged signature, not a JWT.
    @test reason(() -> rotate_refresh_token(store, token; secret = jwtkey("other"))) === :invalid
    parts = split(token, '.')
    @test reason(() -> rotate_refresh_token(store, join([parts[1], parts[2], "AAAA"], '.'); secret)) === :invalid
    @test reason(() -> rotate_refresh_token(store, "not-a-jwt"; secret)) === :invalid
    # An access token signed with the same secret is not a refresh token, even with a jti and fam.
    access = encode_jwt(Dict("sub" => "42", "jti" => jti, "fam" => fam, "token_use" => "access"), secret; expires_in = 600)
    @test reason(() -> rotate_refresh_token(store, access; secret)) === :invalid
    # A refresh token without a jti, a fam, or an exp does not verify.
    no_jti = encode_jwt(Dict("sub" => "42", "fam" => fam, "token_use" => "refresh"), secret; expires_in = 600)
    @test reason(() -> rotate_refresh_token(store, no_jti; secret)) === :invalid
    no_fam = encode_jwt(Dict("sub" => "42", "jti" => jti, "token_use" => "refresh"), secret; expires_in = 600)
    @test reason(() -> rotate_refresh_token(store, no_fam; secret)) === :invalid
    no_exp = encode_jwt(Dict("sub" => "42", "jti" => jti, "fam" => fam, "token_use" => "refresh"), secret)
    @test reason(() -> rotate_refresh_token(store, no_exp; secret)) === :invalid
    # A signed `sub` that disagrees with the store's record, carrying the victim's live family and
    # CURRENT jti. Only a holder of the secret who also knows that token can sign one, so it is
    # evidence of compromise: refused, and the victim's family is revoked at once rather than left
    # half-rotated. It uses a token of its own, so the real one below is untouched.
    victim_token = issue_refresh_token(store, "42"; secret)
    victim = decode_jwt(victim_token, secret)
    swapped = encode_jwt(Dict("sub" => "43", "jti" => victim["jti"], "fam" => victim["fam"],
                              "token_use" => "refresh"), secret; expires_in = 600)
    @test reason(() -> rotate_refresh_token(store, swapped; secret)) === :invalid
    @test reason(() -> rotate_refresh_token(store, victim_token; secret)) === :unknown
    # A family this store never issued.
    foreign = issue_refresh_token(MemoryRefreshTokenStore(), "42"; secret)
    @test reason(() -> rotate_refresh_token(store, foreign; secret)) === :unknown
    # Issuer and audience are checked when given.
    iss = issue_refresh_token(store, "42"; secret, claims = Dict("iss" => "fleet"))
    @test reason(() -> rotate_refresh_token(store, iss; secret, issuer = "other")) === :invalid
    @test rotate_refresh_token(store, iss; secret, issuer = "fleet") isa RefreshRotation

    # None of those refusals took the real token.
    @test rotate_refresh_token(store, token; secret) isa RefreshRotation
end

# ── Reuse detection ─────────────────────────────────────────────────────────────────────────

@testitem "refresh tokens: a replayed token revokes its whole family (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    reason(f) = try; f(); nothing; catch e; e isa RefreshTokenError ? e.reason : rethrow(); end

    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()
    first = issue_refresh_token(store, "42"; secret)
    second = rotate_refresh_token(store, first; secret).refresh_token
    third = rotate_refresh_token(store, second; secret).refresh_token

    # An unrelated sign-in of the same subject is a different family and is not touched.
    other = issue_refresh_token(store, "42"; secret)

    # The attacker replays a spent token: refused as a reuse...
    @test reason(() -> rotate_refresh_token(store, first; secret)) === :reused
    # ...and the legitimate client's CURRENT token is now dead too (RFC 9700 §4.14.2).
    @test reason(() -> rotate_refresh_token(store, third; secret)) === :unknown
    # A further replay is not another breach: the family is simply gone.
    @test reason(() -> rotate_refresh_token(store, second; secret)) === :unknown

    @test rotate_refresh_token(store, other; secret) isa RefreshRotation

    # The case reuse detection exists for: the thief rotates the stolen token at once, and the real
    # client comes back with it much later, after any amount of unrelated refresh traffic. Its old
    # token is still recognized, and the thief's lineage dies with it.
    busy = MemoryRefreshTokenStore(max_tokens = 2)
    stolen = issue_refresh_token(busy, "42"; secret)
    thief = rotate_refresh_token(busy, stolen; secret).refresh_token
    bystander = issue_refresh_token(busy, "7"; secret)
    for _ in 1:50
        bystander = rotate_refresh_token(busy, bystander; secret).refresh_token
    end
    @test reason(() -> rotate_refresh_token(busy, stolen; secret)) === :reused
    @test reason(() -> rotate_refresh_token(busy, thief; secret)) === :unknown
    @test rotate_refresh_token(busy, bystander; secret) isa RefreshRotation

    # Sign-out is the same store call: revoking one token revokes its family.
    store2 = MemoryRefreshTokenStore()
    a = issue_refresh_token(store2, "7"; secret)
    b = rotate_refresh_token(store2, a; secret).refresh_token
    @test revoke_refresh_token(store2, b; secret) === nothing
    @test reason(() -> rotate_refresh_token(store2, b; secret)) === :unknown
    # It is idempotent: again, through a rotated-away token, or against a store that never saw it.
    @test revoke_refresh_token(store2, a; secret) === nothing
    @test revoke_refresh_token(store2, b; secret) === nothing
    @test revoke_refresh_token(MemoryRefreshTokenStore(), b; secret) === nothing
    # A token that does not verify signs nobody out.
    @test reason(() -> revoke_refresh_token(store2, "not-a-jwt"; secret)) === :invalid
    # Nor does one past its `exp` (beyond decode_jwt's 30 s skew), even with a valid signature and a
    # live family: a long-expired token that leaked must not be able to end a sign-in. The logout
    # endpoint answers success anyway (RFC 7009 §2.2); the tutorial's handler shows how.
    ts() = Nitro.Auth._current_timestamp()
    store3 = MemoryRefreshTokenStore()
    live = issue_refresh_token(store3, "7"; secret)
    claims = decode_jwt(live, secret)
    expired = encode_jwt(Dict("sub" => "7", "jti" => "spent-long-ago", "fam" => claims["fam"],
                              "token_use" => "refresh", "iat" => ts() - 7200, "exp" => ts() - 3600), secret)
    @test reason(() -> revoke_refresh_token(store3, expired; secret)) === :invalid
    @test rotate_refresh_token(store3, live; secret) isa RefreshRotation
end

@testitem "refresh tokens: concurrent rotations of one token are a reuse (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    # Concurrent use IS reuse (Auth0, no leeway interval). At most one rotation returns a token, at
    # least one caller is told `:reused`, and whatever token was returned is dead afterwards because
    # the loser revoked the family. The winner's own `record!` may even lose that race and report
    # `:revoked`, and later losers find the family gone (`:unknown`): that is the revoke-vs-rotate
    # guard working, not a lost update. The store-level CAS (exactly one consume) is pinned by the
    # `MemoryRefreshTokenStore` item.
    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()
    token = issue_refresh_token(store, "42"; secret)
    attempt() = try
        rotate_refresh_token(store, token; secret)
    catch e
        e isa RefreshTokenError || rethrow()
        e.reason
    end
    results = fetch.([Threads.@spawn attempt() for _ in 1:16])
    winners = filter(r -> r isa RefreshRotation, results)
    @test length(winners) <= 1
    @test count(==(:reused), results) >= 1
    @test all(r -> r isa RefreshRotation || r in (:reused, :revoked, :unknown), results)
    for w in winners
        err = try; rotate_refresh_token(store, w.refresh_token; secret); nothing; catch e; e; end
        @test err isa RefreshTokenError && err.reason === :unknown
    end
end

@testitem "refresh tokens: a family revoked mid-rotation refuses the new token (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    # The revoke-vs-rotate guard, deterministically: a store whose consume is followed at once by
    # a revocation of the same family -- what a concurrent reuse does, without the race. The
    # rotation must not hand out a token the store will never honour.
    struct RevokingStore <: AbstractRefreshTokenStore
        inner::MemoryRefreshTokenStore
    end
    Nitro.Auth.record_refresh_token!(s::RevokingStore, r::RefreshTokenRecord; new_family::Bool) =
        record_refresh_token!(s.inner, r; new_family)
    function Nitro.Auth.consume_refresh_token!(s::RevokingStore, family::String, jti::String; at::Int)
        outcome = consume_refresh_token!(s.inner, family, jti; at)
        outcome isa RefreshTokenRecord && revoke_refresh_family!(s.inner, family)
        return outcome
    end
    Nitro.Auth.revoke_refresh_family!(s::RevokingStore, family::String) = revoke_refresh_family!(s.inner, family)
    # Required since #902: a delegating store owes it like the other four.
    Nitro.Auth.revoke_refresh_subject!(s::RevokingStore, subject::String) = revoke_refresh_subject!(s.inner, subject)
    Nitro.Auth.prune_refresh_tokens!(s::RevokingStore; at::Int) = prune_refresh_tokens!(s.inner; at)
    @test isempty(missing_refresh_store_methods(RevokingStore))

    secret = jwtkey("refresh")
    store = RevokingStore(MemoryRefreshTokenStore())
    token = issue_refresh_token(store, "42"; secret)
    err = try; rotate_refresh_token(store, token; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :revoked
    # Nothing came back to life in the store.
    @test isempty(store.inner.families)
end

@testitem "refresh tokens: a signing failure leaves the presented token current (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    # A deterministic throwing signer: a keyset whose SIGNING key is scoped to `role` only, so
    # `encode_jwt` refuses the successor's `sub`/`fam`/`token_use`, while its unscoped verify-only
    # key `b` verifies the presented token. The successor is minted before the consume, so the
    # throw leaves the family as it was and the client's retry rotates normally. Minted after the
    # consume, the retry would read as a reuse and revoke the family.
    signer_b = JWTKeyset("b" => jwtkey("b"))
    scoped = JWTKeyset("a" => jwtkey("a"); verify = ["b" => jwtkey("b")], claims = ["a" => ["role"]])
    store = MemoryRefreshTokenStore()
    token = issue_refresh_token(store, "42"; secret = signer_b)
    @test_throws ArgumentError rotate_refresh_token(store, token; secret = scoped)
    @test_throws ArgumentError rotate_refresh_token(store, token; secret = scoped)
    retried = rotate_refresh_token(store, token; secret = signer_b)
    @test retried isa RefreshRotation
    @test rotate_refresh_token(store, retried.refresh_token; secret = signer_b) isa RefreshRotation
end

@testitem "refresh tokens: nothing logs or renders a token, jti or family (#231)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using HTTP
    using JSON
    using Nitro.Auth

    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()
    token = issue_refresh_token(store, "42"; secret)
    claims = decode_jwt(token, secret)
    jti, family = claims["jti"], claims["fam"]
    rotation = rotate_refresh_token(store, token; secret)
    sentinels = (token, jti, family, rotation.refresh_token, secret)
    clean(text) = !any(s -> occursin(s, text), sentinels)

    record = RefreshTokenRecord(jti, family, "42", 0)
    @test clean(repr(record)) && clean(sprint(show, MIME"text/plain"(), record))
    @test clean(repr(rotation))
    @test clean(repr(store))
    err = RefreshTokenError(:reused)
    @test clean(sprint(showerror, err)) && clean(repr(err)) && clean(JSON.json(err))

    # Uncaught from a handler: a 401 with a fixed body, logged at @debug with the reason only. The
    # replay goes through the request path, so the family is revoked there too.
    app = App()
    urlpatterns(app, "",
        path("/auth/refresh", req -> begin
            presented = HTTP.header(req, "X-Refresh", "")
            r = rotate_refresh_token(store, presented; secret)
            Res.json(Dict("refresh_token" => r.refresh_token))
        end; method = "POST"))
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    response = Base.CoreLogging.with_logger(logger) do
        internalrequest(app, HTTP.Request("POST", "/auth/refresh", ["X-Refresh" => token]))
    end
    @test response.status == 401
    body = String(response.body)
    @test occursin("401", body) && clean(body)
    records = lock(() -> copy(logger.logs), logger.lock)
    @test any(l -> occursin("refresh token", string(l.message)) && get(l.kwargs, :reason, nothing) === :reused, records)
    @test all(l -> clean(string(l.message)) && clean(string(l.kwargs)), records)
    @test !any(l -> l.level >= Base.CoreLogging.Warn, records)

    refused = try; rotate_refresh_token(store, rotation.refresh_token; secret); nothing; catch e; e; end
    @test refused isa RefreshTokenError && refused.reason === :unknown
end

# ── Revocation by subject and the absolute family lifetime (#902) ──────────────────────────

@testitem "refresh tokens: revoke_refresh_subject ends every family of one subject (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    reason(f) = try; f(); nothing; catch e; e isa RefreshTokenError ? e.reason : rethrow(); end
    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()
    # Three sign-ins of one subject (three devices) and one of another.
    mine = [issue_refresh_token(store, "7"; secret) for _ in 1:3]
    other = issue_refresh_token(store, "8"; secret)
    # One of the three has rotated: its CURRENT token goes too, not only the one it was issued.
    mine[2] = rotate_refresh_token(store, mine[2]; secret).refresh_token

    @test revoke_refresh_subject(store, "7") == 3
    for token in mine
        @test reason(() -> rotate_refresh_token(store, token; secret)) === :unknown
    end
    # The other subject's family is untouched.
    @test rotate_refresh_token(store, other; secret) isa RefreshRotation
    # Idempotent, and a subject that never signed in is the same no-op.
    @test revoke_refresh_subject(store, "7") == 0
    @test revoke_refresh_subject(store, "never-signed-in") == 0
    @test revoke_refresh_subject(store, SubString("x7", 2)) == 0
    @test_throws ArgumentError revoke_refresh_subject(store, "")

    # A sign-in after the revocation starts a family that survives it.
    after = issue_refresh_token(store, "7"; secret)
    @test rotate_refresh_token(store, after; secret) isa RefreshRotation

    # The policy function refuses a store that answers with anything but a count.
    struct WrongCountStore <: AbstractRefreshTokenStore end
    Nitro.Auth.revoke_refresh_subject!(::WrongCountStore, ::String) = nothing
    @test_throws ArgumentError revoke_refresh_subject(WrongCountStore(), "7")
end

@testitem "refresh tokens: a rotation caught mid-flight by revoke_refresh_subject ends :revoked (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    reason(f) = try; f(); nothing; catch e; e isa RefreshTokenError ? e.reason : rethrow(); end
    secret = jwtkey("refresh")

    # Deterministic: a store whose consume lets a subject revocation land between this rotation's
    # consume and its record -- the one window a revocation could be outrun in.
    struct RevokeAfterConsume <: AbstractRefreshTokenStore
        inner::MemoryRefreshTokenStore
        subject::String
    end
    Nitro.Auth.record_refresh_token!(s::RevokeAfterConsume, r::RefreshTokenRecord; new_family::Bool) =
        record_refresh_token!(s.inner, r; new_family)
    function Nitro.Auth.consume_refresh_token!(s::RevokeAfterConsume, family::String, jti::String; at::Int)
        outcome = consume_refresh_token!(s.inner, family, jti; at)
        revoke_refresh_subject!(s.inner, s.subject)
        return outcome
    end
    Nitro.Auth.revoke_refresh_family!(s::RevokeAfterConsume, family::String) = revoke_refresh_family!(s.inner, family)
    Nitro.Auth.revoke_refresh_subject!(s::RevokeAfterConsume, subject::String) = revoke_refresh_subject!(s.inner, subject)
    Nitro.Auth.prune_refresh_tokens!(s::RevokeAfterConsume; at::Int) = prune_refresh_tokens!(s.inner; at)

    inner = MemoryRefreshTokenStore()
    racing = RevokeAfterConsume(inner, "7")
    token = issue_refresh_token(racing, "7"; secret)
    @test isempty(missing_refresh_store_methods(RevokeAfterConsume))
    @test reason(() -> rotate_refresh_token(racing, token; secret)) === :revoked
    # Nothing of the family is left, and the presented token is refused like any revoked one.
    @test isempty(inner.families) && isempty(inner.subjects)
    @test reason(() -> rotate_refresh_token(inner, token; secret)) === :unknown

    # The same race under threads: the subject's families keep rotating, and the revocation lands
    # WHILE they do -- each worker rotates until it is refused, so none can finish first. Every
    # family is live at that moment (a rotation rewrites its row, never removes it), so the call
    # counts all eight, and each worker's last rotation is refused, `:revoked` if the revocation
    # caught it between its consume and its record, `:unknown` otherwise.
    store = MemoryRefreshTokenStore()
    survivor = issue_refresh_token(store, "8"; secret)
    tokens = [issue_refresh_token(store, "7"; secret) for _ in 1:8]
    rotations = Threads.Atomic{Int}(0)
    cap = 100_000                       # a backstop, never reached when the revocation lands
    function churn(token)
        outcomes = Any[]
        for _ in 1:cap
            r = try
                rotate_refresh_token(store, token; secret)
            catch e
                e isa RefreshTokenError || rethrow()
                e.reason
            end
            push!(outcomes, r)
            r isa RefreshRotation || break
            Threads.atomic_add!(rotations, 1)
            token = r.refresh_token
            yield()
        end
        return (outcomes, token)
    end
    workers = [Threads.@spawn churn(t) for t in tokens]
    # The revoker yields too, rather than sleeping on a timer: on one thread a timer can starve
    # behind tasks that only `yield()` (Julia 1.13), while a yielding task takes its turn.
    revoker = Threads.@spawn begin
        while rotations[] < 50
            yield()
        end
        revoke_refresh_subject(store, "7")
    end
    revoked = fetch(revoker)
    results = fetch.(workers)
    @test revoked == length(tokens)
    for (outcomes, last_token) in results
        @test length(outcomes) < cap
        @test all(o -> o isa RefreshRotation, outcomes[1:end-1])
        @test last(outcomes) in (:revoked, :unknown)
        @test reason(() -> rotate_refresh_token(store, last_token; secret)) === :unknown
    end
    @test !haskey(store.subjects, "7")
    @test all(((_, state),) -> state.subject != "7", collect(store.families))
    @test rotate_refresh_token(store, survivor; secret) isa RefreshRotation
end

@testitem "refresh tokens: the subject index follows every row in and out, eviction included (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    rec(jti, fam, sub, exp) = RefreshTokenRecord(jti, fam, sub, exp)
    # The index holds exactly the live families, each under its own subject, and no empty set.
    function index_matches(store)
        rows = Set((state.subject, family) for (family, state) in collect(store.families))
        indexed = Set((subject, family) for (subject, families) in store.subjects for family in families)
        return rows == indexed && all(!isempty, values(store.subjects))
    end

    store = MemoryRefreshTokenStore()
    @test record_refresh_token!(store, rec("a1", "A", "7", 1_000); new_family = true)
    @test record_refresh_token!(store, rec("b1", "B", "7", 5_000); new_family = true)
    @test record_refresh_token!(store, rec("c1", "C", "8", 1_000); new_family = true)
    @test index_matches(store)
    # A rotation rewrites a row and leaves the index alone.
    @test consume_refresh_token!(store, "A", "a1"; at = 0) isa RefreshTokenRecord
    @test record_refresh_token!(store, rec("a2", "A", "7", 1_000); new_family = false)
    @test index_matches(store) && store.subjects["7"] == Set(["A", "B"])

    # Revoking a family drops it; the subject keeps its others.
    revoke_refresh_family!(store, "A")
    @test index_matches(store) && store.subjects["7"] == Set(["B"])
    # Pruning drops the expired ones, and a subject's key with them.
    prune_refresh_tokens!(store; at = 2_000)
    @test index_matches(store) && !haskey(store.subjects, "8") && store.subjects["7"] == Set(["B"])
    # Revoking by subject empties its key.
    @test revoke_refresh_subject!(store, "7") == 1
    @test index_matches(store) && isempty(store.subjects) && isempty(store.families)

    # Eviction at `max_tokens`: the evicted family leaves the index too, so the index never holds
    # more than `max_tokens` families, over many subjects or over one.
    small = MemoryRefreshTokenStore(max_tokens = 3)
    for i in 1:20
        @test record_refresh_token!(small, rec("t$i", "F$i", "s$i", 1_000); new_family = true)
        @test index_matches(small)
        @test length(small.subjects) <= 3
        @test sum(length, values(small.subjects); init = 0) <= 3
    end
    @test Set(keys(small.subjects)) == Set(["s18", "s19", "s20"])
    @test revoke_refresh_subject!(small, "s1") == 0          # evicted long ago: nothing to remove
    one = MemoryRefreshTokenStore(max_tokens = 3)
    for i in 1:20
        @test record_refresh_token!(one, rec("t$i", "F$i", "same", 1_000); new_family = true)
    end
    @test index_matches(one) && length(one.subjects["same"]) == 3
    @test revoke_refresh_subject!(one, "same") == 3
    @test isempty(one.families) && isempty(one.subjects)
    # Eviction is least-recently-USED: a family that was just consumed is not the one that goes.
    lru = MemoryRefreshTokenStore(max_tokens = 2)
    @test record_refresh_token!(lru, rec("x", "X", "1", 1_000); new_family = true)
    @test record_refresh_token!(lru, rec("y", "Y", "2", 1_000); new_family = true)
    @test consume_refresh_token!(lru, "X", "x"; at = 0) isa RefreshTokenRecord
    @test record_refresh_token!(lru, rec("z", "Z", "3", 1_000); new_family = true)
    @test haskey(lru.families, "X") && !haskey(lru.families, "Y") && index_matches(lru)
end

@testitem "refresh tokens: fam_exp fixes an absolute family lifetime (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    reason(f) = try; f(); nothing; catch e; e isa RefreshTokenError ? e.reason : rethrow(); end
    ts() = Nitro.Auth._current_timestamp()
    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()

    # Issued by default with a 30-day deadline, signed, and the first token within it.
    token = issue_refresh_token(store, "7"; secret)
    claims = decode_jwt(token, secret)
    @test Nitro.Auth.DEFAULT_REFRESH_MAX_AGE_SECONDS == 30 * 24 * 60 * 60
    @test claims["fam_exp"] == claims["iat"] + Nitro.Auth.DEFAULT_REFRESH_MAX_AGE_SECONDS
    @test claims["exp"] == claims["iat"] + Nitro.Auth.DEFAULT_REFRESH_TTL_SECONDS   # 14 d < 30 d

    # It is under the signature: a payload with a later deadline and the original signature fails.
    head, body, sig = split(token, '.')
    moved = merge(claims, Dict("fam_exp" => claims["fam_exp"] + 10^6))
    forged = join((head, Nitro.Auth.base64url_encode(Vector{UInt8}(Nitro.Auth.JSON.json(moved))), sig), '.')
    @test_throws Nitro.Auth.AuthError decode_jwt(forged, secret)
    @test reason(() -> rotate_refresh_token(store, forged; secret)) === :invalid

    # Copied unchanged into every successor; a rotation's own `ttl` stays inside it.
    next = decode_jwt(rotate_refresh_token(store, token; secret, ttl = 600).refresh_token, secret)
    @test next["fam_exp"] == claims["fam_exp"]
    @test next["exp"] - next["iat"] == 600

    # `exp` is capped at `fam_exp` once `now + ttl` would pass it, at issue and on rotation.
    short = issue_refresh_token(store, "7"; secret, ttl = 10_000, max_age = 100)
    sc = decode_jwt(short, secret)
    @test sc["fam_exp"] == sc["iat"] + 100
    @test sc["exp"] == sc["fam_exp"]
    rotated = decode_jwt(rotate_refresh_token(store, short; secret, ttl = 10_000).refresh_token, secret)
    @test rotated["fam_exp"] == sc["fam_exp"]
    @test rotated["exp"] == sc["fam_exp"]
    # The store's row follows the capped `exp`; `lives_until` never moves earlier than any token.
    row = store.families[sc["fam"]]
    @test row.expires_at == sc["fam_exp"] && row.lives_until == sc["fam_exp"]
    @test consume_refresh_token!(store, sc["fam"], sc["jti"]; at = ts()).reason === :reused

    # Reserved: an app's claims cannot set or move it.
    @test_throws ArgumentError issue_refresh_token(store, "7"; secret, claims = Dict("fam_exp" => 1))
    @test_throws ArgumentError issue_refresh_token(store, "7"; secret, claims = Dict(:fam_exp => 1))
    # `max_age` is validated like `ttl`.
    @test_throws ArgumentError issue_refresh_token(store, "7"; secret, max_age = 0)
    @test_throws ArgumentError issue_refresh_token(store, "7"; secret, max_age = -1)
    # A value that would overflow `now + seconds` (and wrap to a token born expired) is refused,
    # for `max_age` and `ttl` alike, and so is a `Bool`, which Julia counts as an `Integer`.
    for bad in (typemax(Int), Nitro.Auth._MAX_REFRESH_SECONDS + 1, true)
        @test_throws ArgumentError issue_refresh_token(store, "7"; secret, max_age = bad)
        @test_throws ArgumentError issue_refresh_token(store, "7"; secret, ttl = bad)
        @test_throws ArgumentError rotate_refresh_token(store, token; secret, ttl = bad)
    end
    @test issue_refresh_token(store, "7"; secret, max_age = Nitro.Auth._MAX_REFRESH_SECONDS) isa String

    # `max_age = nothing` opts out: no claim, and the family rotates as before #902.
    open_ended = issue_refresh_token(store, "7"; secret, max_age = nothing)
    oc = decode_jwt(open_ended, secret)
    @test !haskey(oc, "fam_exp")
    @test oc["exp"] - oc["iat"] == Nitro.Auth.DEFAULT_REFRESH_TTL_SECONDS
    on = decode_jwt(rotate_refresh_token(store, open_ended; secret, ttl = 600).refresh_token, secret)
    @test !haskey(on, "fam_exp") && on["exp"] - on["iat"] == 600

    # Hand-signed tokens for the cases issuance cannot produce: recorded through the store, so
    # each is its family's current token, and a refusal below is the deadline's alone.
    function current_token(fam_exp; exp = ts() + 600)
        jti, fam = Nitro.Auth._refresh_id(), Nitro.Auth._refresh_id()
        @test record_refresh_token!(store, RefreshTokenRecord(jti, fam, "7", ts() + 600); new_family = true)
        payload = Dict{String, Any}("sub" => "7", "jti" => jti, "fam" => fam, "token_use" => "refresh",
                                    "iat" => ts(), "exp" => exp, "fam_exp" => fam_exp)
        return encode_jwt(payload, secret), fam, jti
    end
    # A deadline that is not an integer is refused, and the family is left as it was.
    for bad in (1.0e10, "soon", true, big(2)^70)
        forged_token, fam, jti = current_token(bad)
        @test reason(() -> rotate_refresh_token(store, forged_token; secret)) === :invalid
        @test consume_refresh_token!(store, fam, jti; at = ts()) isa RefreshTokenRecord
    end
    # The deadline already passed, while `exp` is still inside `decode_jwt`'s 30-second skew: the
    # last token of a family whose `exp` was capped at `fam_exp`. Refused as `:expired` BEFORE the
    # store is touched, so no access claims come back and the family is not consumed.
    late, fam, jti = current_token(ts() - 5; exp = ts() - 5)
    @test decode_jwt(late, secret)["sub"] == "7"           # still verifies: the skew window
    @test reason(() -> rotate_refresh_token(store, late; secret)) === :expired
    @test consume_refresh_token!(store, fam, jti; at = ts()) isa RefreshTokenRecord
    # Exactly at the deadline is past it too.
    edge, fam2, jti2 = current_token(ts(); exp = ts())
    @test reason(() -> rotate_refresh_token(store, edge; secret)) === :expired
    @test consume_refresh_token!(store, fam2, jti2; at = ts()) isa RefreshTokenRecord
end
