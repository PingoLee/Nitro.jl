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
    # Required, with no no-op default: a "sign out everywhere" that signs nobody out fails open (#902).
    @test_throws Nitro.Errors.StoreInterfaceError revoke_refresh_subject!(s, "secret-subject")
    @test_throws Nitro.Errors.StoreInterfaceError revoke_refresh_subject(s, "secret-subject")
    @test_throws Nitro.Errors.StoreInterfaceError prune_refresh_tokens!(s; at = 0)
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

@testitem "refresh tokens: failed_refresh_store_checks passes a store that keeps the contract, and names what another breaks (#231)" tags=[:auth, :core, :security] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    memory = MemoryRefreshTokenStore()
    @test failed_refresh_store_checks(memory) == String[]
    @test isempty(memory.families) && isempty(memory.subjects)            # it removed what it wrote
    @test_throws ArgumentError failed_refresh_store_checks(memory; rounds = 0)
    @test_throws ArgumentError failed_refresh_store_checks(memory; tasks = 1)

    struct Nothing_ <: AbstractRefreshTokenStore end
    @test failed_refresh_store_checks(Nothing_()) ==
          ["$name is not implemented" for name in missing_refresh_store_methods(Nothing_)]

    # The in-memory store with one method broken at a time.
    struct Broken{B} <: AbstractRefreshTokenStore
        inner::MemoryRefreshTokenStore
    end
    Broken(b::Symbol) = Broken{b}(MemoryRefreshTokenStore())
    Nitro.Auth.record_refresh_token!(s::Broken, r::RefreshTokenRecord; new_family::Bool) =
        record_refresh_token!(s.inner, r; new_family)
    Nitro.Auth.consume_refresh_token!(s::Broken, f::String, j::String; at::Int) = consume_refresh_token!(s.inner, f, j; at)
    Nitro.Auth.revoke_refresh_family!(s::Broken, f::String) = revoke_refresh_family!(s.inner, f)
    Nitro.Auth.revoke_refresh_subject!(s::Broken, x::String) = revoke_refresh_subject!(s.inner, x)
    Nitro.Auth.prune_refresh_tokens!(s::Broken; at::Int) = prune_refresh_tokens!(s.inner; at)
    row(s, f) = lock(() -> get(s.inner.families, f, nothing), s.inner.lock)
    current(s, f, j, at) = (r = row(s, f); r !== nothing && r.current == j && r.expires_at > at)

    # A read, then a write: two concurrent rotations both pass the check.
    function Nitro.Auth.consume_refresh_token!(s::Broken{:cas}, f::String, j::String; at::Int)
        passed, r = current(s, f, j, at), row(s, f)
        yield()
        outcome = consume_refresh_token!(s.inner, f, j; at)
        return passed ? RefreshTokenRecord(j, f, r.subject, r.expires_at) : outcome
    end
    # The same between a successor's check and its write, which brings back a family revoked meanwhile.
    function Nitro.Auth.record_refresh_token!(s::Broken{:revival}, r::RefreshTokenRecord; new_family::Bool)
        new_family && return record_refresh_token!(s.inner, r; new_family)
        state = row(s, r.family)
        (state === nothing || state.current !== nothing || state.subject != r.subject) && return false
        yield()
        record_refresh_token!(s.inner, r; new_family = false) && return true
        return row(s, r.family) === nothing && record_refresh_token!(s.inner, r; new_family = true)
    end
    Nitro.Auth.revoke_refresh_subject!(s::Broken{:subject}, x::String) = 0
    Nitro.Auth.prune_refresh_tokens!(s::Broken{:prune}; at::Int) = nothing
    Nitro.Auth.consume_refresh_token!(s::Broken{:case}, f::String, j::String; at::Int) =
        consume_refresh_token!(s.inner, f, (r = row(s, f); r !== nothing && r.current !== nothing &&
                                            lowercase(r.current) == lowercase(j)) ? r.current : j; at)
    Nitro.Auth.revoke_refresh_family!(s::Broken{:throws}, f::String) = error("connection to S3NT1NEL lost")

    failures(b) = failed_refresh_store_checks(Broken(b))
    @test isempty(failures(:none))
    @test "of several consumes of one token at once, exactly one gets the record" in failures(:cas)
    @test any(contains("keeps it alive") , failures(:revival)) || any(contains("keeps a family alive"), failures(:revival))
    @test "revoking a subject answers how many families it removed" in failures(:subject)
    @test "a prune drops a family at the second it expires" in failures(:prune)
    @test failures(:case) == ["a token's id is compared with its case"]
    thrown = failures(:throws)
    @test "revoking a family: threw ErrorException" in thrown
    @test !any(contains("S3NT1NEL"), thrown)

    # An interrupt is not a failed check.
    Nitro.Auth.prune_refresh_tokens!(s::Broken{:interrupt}; at::Int) = throw(InterruptException())
    @test_throws InterruptException failures(:interrupt)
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
            presented = Nitro.header(req, "X-Refresh", "")
            r = rotate_refresh_token(store, presented; secret)
            Res.json(Dict("refresh_token" => r.refresh_token))
        end; method = "POST"))
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    response = Base.CoreLogging.with_logger(logger) do
        internalrequest(app, Request("POST", "/auth/refresh", ["X-Refresh" => token]))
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

# ── Revocation by subject and the absolute family lifetime (#902) ───────────────────────────

@testitem "refresh tokens: revoke_refresh_subject ends every family of one subject, and only those (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    secret = jwtkey("refresh")
    store = MemoryRefreshTokenStore()
    a = [issue_refresh_token(store, "A"; secret) for _ in 1:3]      # three sign-ins of A
    b = [issue_refresh_token(store, "B"; secret) for _ in 1:2]
    @test length(store.families) == 5

    @test revoke_refresh_subject(store, "A") == 3
    @test revoke_refresh_subject(store, "A") == 0                   # idempotent
    @test revoke_refresh_subject!(store, "nobody") == 0
    @test length(store.families) == 2
    @test collect(keys(store.subjects)) == ["B"]
    for t in a
        err = try; rotate_refresh_token(store, t; secret); nothing; catch e; e; end
        @test err isa RefreshTokenError && err.reason === :unknown
    end
    # B's families are untouched, and rotate.
    for t in b
        @test rotate_refresh_token(store, t; secret) isa RefreshRotation
    end
    # A sign-in after the revocation is a new family, and lives.
    later = issue_refresh_token(store, "A"; secret)
    @test rotate_refresh_token(store, later; secret) isa RefreshRotation
    @test revoke_refresh_subject(store, "A") == 1
    @test_throws ArgumentError revoke_refresh_subject(store, "")
end

@testitem "refresh tokens: a subject revoked mid-rotation refuses the new token (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    # A revocation by subject landing between the rotation's consume and its record, without the
    # race: the store revokes the subject right after the consume. The rotation must end `:revoked`
    # (the existing absent-family refusal), never with a live successor.
    struct SubjectRevokingStore <: AbstractRefreshTokenStore
        inner::MemoryRefreshTokenStore
    end
    Nitro.Auth.record_refresh_token!(s::SubjectRevokingStore, r::RefreshTokenRecord; new_family::Bool) =
        record_refresh_token!(s.inner, r; new_family)
    function Nitro.Auth.consume_refresh_token!(s::SubjectRevokingStore, family::String, jti::String; at::Int)
        outcome = consume_refresh_token!(s.inner, family, jti; at)
        outcome isa RefreshTokenRecord && revoke_refresh_subject!(s.inner, outcome.subject)
        return outcome
    end
    Nitro.Auth.revoke_refresh_family!(s::SubjectRevokingStore, family::String) = revoke_refresh_family!(s.inner, family)
    Nitro.Auth.revoke_refresh_subject!(s::SubjectRevokingStore, subject::String) = revoke_refresh_subject!(s.inner, subject)
    Nitro.Auth.prune_refresh_tokens!(s::SubjectRevokingStore; at::Int) = prune_refresh_tokens!(s.inner; at)
    @test isempty(missing_refresh_store_methods(SubjectRevokingStore))

    secret = jwtkey("refresh")
    store = SubjectRevokingStore(MemoryRefreshTokenStore())
    token = issue_refresh_token(store, "42"; secret)
    err = try; rotate_refresh_token(store, token; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :revoked
    @test isempty(store.inner.families)
    @test isempty(store.inner.subjects)
end

@testitem "refresh tokens: the subject index follows eviction, pruning and revocation (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth
    const Logging = Base.CoreLogging
    using .Logging: with_logger, NullLogger

    secret = jwtkey("refresh")
    ts() = Nitro.Auth._current_timestamp()
    # The index holds exactly the families the table holds, each under its own subject.
    function consistent(store)
        indexed = Pair{String, String}[]
        for (subject, families) in store.subjects
            isempty(families) && return false
            append!(indexed, [f => subject for f in families])
        end
        table = [family => state.subject for (family, state) in store.families]
        return sort(indexed) == sort(table)
    end

    # Eviction: far more sign-ins than `max_tokens`, over a few subjects. Without the index's own
    # eviction it would keep every family it ever saw, and `max_tokens` would bound nothing.
    store = MemoryRefreshTokenStore(max_tokens = 2)
    tokens = with_logger(NullLogger()) do
        [issue_refresh_token(store, "u$(i % 3)"; secret) for i in 1:30]
    end
    @test length(store.families) == 2
    @test sum(length, values(store.subjects)) == 2
    @test consistent(store)
    # The two that survive are the last two sign-ins, and they still rotate.
    @test rotate_refresh_token(store, tokens[end]; secret) isa RefreshRotation
    @test consistent(store)
    err = try; rotate_refresh_token(store, tokens[1]; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :unknown

    # Pruning: every family expired.
    store = MemoryRefreshTokenStore()
    for i in 1:6
        issue_refresh_token(store, "p$(i % 2)"; secret, ttl = 60)
    end
    @test consistent(store) && length(store.subjects) == 2
    prune_refresh_tokens!(store; at = ts() + 3600)
    @test isempty(store.families)
    @test isempty(store.subjects)

    # Revoking one family (a logout) drops it from the index too; the subject's other family stays.
    store = MemoryRefreshTokenStore()
    first_login = issue_refresh_token(store, "r"; secret)
    issue_refresh_token(store, "r"; secret)
    revoke_refresh_token(store, first_login; secret)
    @test length(store.subjects["r"]) == 1
    @test consistent(store)
    # A reuse revokes its family through the same path.
    spent = issue_refresh_token(store, "s"; secret)
    rotate_refresh_token(store, spent; secret)
    @test length(store.subjects["s"]) == 1
    err = try; rotate_refresh_token(store, spent; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :reused
    @test !haskey(store.subjects, "s")
    @test consistent(store)
end

@testitem "refresh tokens: the absolute family lifetime, fam_exp (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    secret = jwtkey("refresh")
    ts() = Nitro.Auth._current_timestamp()
    claims(t) = decode_jwt(t, secret; require_exp = true)
    store = MemoryRefreshTokenStore()

    # The default: 30 days, signed at issue; the first token's `exp` is the 14-day ttl.
    @test Nitro.Auth.DEFAULT_REFRESH_MAX_AGE_SECONDS == 30 * 86_400
    c = claims(issue_refresh_token(store, "42"; secret))
    @test c["fam_exp"] == c["iat"] + 30 * 86_400
    @test c["exp"] == c["iat"] + Nitro.Auth.DEFAULT_REFRESH_TTL_SECONDS

    # A `max_age` shorter than `ttl` caps the first token too.
    c = claims(issue_refresh_token(store, "42"; secret, ttl = 3600, max_age = 600))
    @test c["fam_exp"] == c["iat"] + 600
    @test c["exp"] == c["fam_exp"]

    # Rotation copies the family's deadline into the successor and caps its `exp` at it, whatever
    # `ttl` the rotation is given: the family keeps the deadline it was born with.
    t = issue_refresh_token(store, "42"; secret, ttl = 600, max_age = 3600)
    c0 = claims(t)
    @test c0["exp"] == c0["iat"] + 600
    r = rotate_refresh_token(store, t; secret, ttl = 7200)
    c1 = claims(r.refresh_token)
    @test c1["fam_exp"] == c0["fam_exp"]
    @test c1["exp"] == min(c1["iat"] + 7200, c0["fam_exp"])
    @test c1["exp"] == c1["fam_exp"]
    # The deadline is the refresh token's business, not the access token's.
    @test !haskey(r.access_claims, "fam_exp")

    # An app's own claims cannot set it, nor can a bad `max_age` slip through. The deadline is
    # decided at issue only: `rotate_refresh_token` has no `max_age` keyword to move it with.
    err = try; issue_refresh_token(store, "42"; secret, claims = Dict("fam_exp" => ts() + 10^9)); catch e; e; end
    @test err isa ArgumentError && occursin("fam_exp", err.msg)
    @test_throws ArgumentError issue_refresh_token(store, "42"; secret, max_age = 0)
    @test_throws MethodError rotate_refresh_token(store, r.refresh_token; secret, max_age = 10)
end

@testitem "refresh tokens: a family past fam_exp cannot rotate (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    secret = jwtkey("refresh")
    ts() = Nitro.Auth._current_timestamp()
    store = MemoryRefreshTokenStore()

    # A live row whose token is signed with a deadline already past: refused before the store is
    # touched, so its current token stays current.
    now = ts()
    record_refresh_token!(store, RefreshTokenRecord("jti-x", "fam-x", "42", now + 600); new_family = true)
    past = encode_jwt(Dict("sub" => "42", "jti" => "jti-x", "fam" => "fam-x", "token_use" => "refresh",
                           "iat" => now, "exp" => now + 600, "fam_exp" => now - 1), secret)
    err = try; rotate_refresh_token(store, past; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :expired
    @test consume_refresh_token!(store, "fam-x", "jti-x"; at = now) isa RefreshTokenRecord

    # The natural path: a one-second family, presented after it ended (inside `decode_jwt`'s skew,
    # so the deadline itself is what refuses it).
    t = issue_refresh_token(store, "42"; secret, max_age = 1)
    sleep(2.1)
    err = try; rotate_refresh_token(store, t; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :expired

    # A `fam_exp` that is not a whole number of seconds does not verify.
    for bad in ("soon", true, 1.5e9, big(2)^70)
        record_refresh_token!(store, RefreshTokenRecord("jti-$bad", "fam-$bad", "42", now + 600); new_family = true)
        tok = encode_jwt(Dict("sub" => "42", "jti" => "jti-$bad", "fam" => "fam-$bad", "token_use" => "refresh",
                              "iat" => now, "exp" => now + 600, "fam_exp" => bad), secret)
        err = try; rotate_refresh_token(store, tok; secret); nothing; catch e; e; end
        @test err isa RefreshTokenError && err.reason === :invalid
    end
end

@testitem "refresh tokens: a family without fam_exp keeps none; one with it keeps it (#902)" tags=[:auth, :core] setup=[NitroCommon] begin
    using Test
    using Nitro.Auth

    secret = jwtkey("refresh")
    claims(t) = decode_jwt(t, secret; require_exp = true)
    store = MemoryRefreshTokenStore()

    # `max_age = nothing` on `issue_refresh_token` alone opts out: no `fam_exp`, and no rotation
    # adds one, whatever its arguments.
    t = issue_refresh_token(store, "42"; secret, max_age = nothing, claims = Dict("role" => "driver"))
    @test !haskey(claims(t), "fam_exp")
    for kw in ((;), (; ttl = 60), (; ttl = 10^7), (; issuer = nothing, audience = nothing))
        r = rotate_refresh_token(store, t; secret, kw...)
        c = claims(r.refresh_token)
        @test !haskey(c, "fam_exp")
        @test c["role"] == "driver"
        @test c["exp"] == c["iat"] + get(kw, :ttl, Nitro.Auth.DEFAULT_REFRESH_TTL_SECONDS)
        t = r.refresh_token
    end

    # A token without `fam_exp` and a live row, as Nitro signed one before #902: accepted, and its
    # family keeps no absolute lifetime either.
    now = Nitro.Auth._current_timestamp()
    record_refresh_token!(store, RefreshTokenRecord("jti-old", "fam-old", "42", now + 600); new_family = true)
    old = encode_jwt(Dict("sub" => "42", "jti" => "jti-old", "fam" => "fam-old", "token_use" => "refresh",
                          "iat" => now, "exp" => now + 600), secret)
    @test !haskey(claims(rotate_refresh_token(store, old; secret).refresh_token), "fam_exp")

    # A token with `fam_exp` keeps it through every rotation, whatever the rotation's `ttl`.
    t = issue_refresh_token(store, "42"; secret, max_age = 3600)
    deadline = claims(t)["fam_exp"]
    for ttl in (60, Nitro.Auth.DEFAULT_REFRESH_TTL_SECONDS, 10^7)
        t = rotate_refresh_token(store, t; secret, ttl).refresh_token
        c = claims(t)
        @test c["fam_exp"] == deadline
        @test c["exp"] == min(c["iat"] + ttl, deadline)
    end
end
