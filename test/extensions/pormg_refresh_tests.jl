# The PormG-backed refresh-token store (#231): `pormg_nitro_refresh` and `PormGRefreshTokenStore`.
# Real SQLite files, one per store; every connection key is removed in `finally`, since PormG falls
# back to the sole loaded connection for an unbound model and a leaked key could serve a later item.
# The PostgreSQL half of the compare-and-swap (a consume that waited on another's row lock) runs in
# `test/postgres/run.jl`; SQLite serializes writers, so it cannot stage that wait.

@testitem "PormG refresh store: the shared store contract on a real SQLite file (#231)" tags=[:extension, :pormg] setup=[NitroCommon, RefreshStoreContract] begin

using Test
using Nitro
using Nitro.Auth
using PormG
using SQLite

ext = Base.get_extension(Nitro, :NitroPormGExt)
keys_made = String[]
function make_store()
    key = "nitro_refresh_contract_$(length(keys_made) + 1)"
    push!(keys_made, key)
    PormG.register_connection(key, joinpath(mktempdir(), "refresh.sqlite"); adapter = "SQLite",
                              env = "test", change_data = true)
    return Nitro.pormg_nitro_refresh(db_key = key)
end
try
    store = make_store()
    @test store isa ext.PormGRefreshTokenStore
    @test store.db_key == keys_made[end]
    @test isempty(missing_refresh_store_methods(ext.PormGRefreshTokenStore))
    run_refresh_store_contract(make_store)
finally
    foreach(k -> delete!(PormG.config, k), keys_made)
end

end

@testitem "PormG refresh store: the table, the bootstrap and a secret-free show (#231)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Nitro
using Nitro.Auth
using PormG
using SQLite

ext = Base.get_extension(Nitro, :NitroPormGExt)
key = "nitro_refresh_bootstrap"
path = joinpath(mktempdir(), "refresh.sqlite")
# `change_db` left false: the table is Nitro's own and is created whatever it says, as for sessions.
PormG.register_connection(key, path; adapter = "SQLite", env = "test", change_data = true)
try
    store = Nitro.pormg_nitro_refresh(db_key = key)
    # A second boot finds the table and touches nothing.
    @test ext._ensure_refresh_table!(key, store.model) === :exists
    @test Nitro.pormg_nitro_refresh(db_key = key) isa ext.PormGRefreshTokenStore

    db = SQLite.DB(path)
    # Copied out while iterating: SQLite's rows are forward-only.
    columns = Dict(String(r.name) => (pk = Int(r.pk), notnull = Int(r.notnull))
                   for r in SQLite.DBInterface.execute(db, "PRAGMA table_info(\"nitro_refresh_family\")"))
    @test Set(keys(columns)) == Set(["family", "current_jti", "subject", "expires_at", "lives_until"])
    @test columns["family"].pk == 1
    @test columns["current_jti"].notnull == 0
    @test columns["subject"].notnull == 1
    indexed = Set{String}()
    for idx in SQLite.DBInterface.execute(db, "PRAGMA index_list(\"nitro_refresh_family\")")
        for col in SQLite.DBInterface.execute(db, "PRAGMA index_info(\"$(idx.name)\")")
            push!(indexed, String(col.name))
        end
    end
    @test "subject" in indexed && "lives_until" in indexed

    # Unix seconds, read back as Int, and a NULL current token while a rotation holds the row.
    @test record_refresh_token!(store, RefreshTokenRecord("j1", "F", "7", 1_000); new_family = true)
    @test consume_refresh_token!(store, "F", "j1"; at = 0) isa RefreshTokenRecord
    row = ext._refresh_objects(store).filter("family" => "F").first()
    @test ext._db_null(row[:current_jti])
    @test row[:expires_at] isa Integer && row[:expires_at] == 1_000

    # `show` names the connection, never a row's contents.
    @test repr(store) == "PormGRefreshTokenStore(db_key = \"$key\")"
    secret = jwtkey("refresh")
    token = issue_refresh_token(store, "subject-sentinel"; secret)
    claims = decode_jwt(token, secret)
    shown = repr(store) * sprint(show, MIME("text/plain"), store)
    @test !any(s -> occursin(s, shown), (token, claims["jti"], claims["fam"], "subject-sentinel"))
finally
    delete!(PormG.config, key)
end

end

@testitem "PormG refresh store: the compare-and-swap under concurrent rotations (#231)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Nitro
using Nitro.Auth
using PormG
using SQLite

ext = Base.get_extension(Nitro, :NitroPormGExt)
key = "nitro_refresh_cas"
PormG.register_connection(key, joinpath(mktempdir(), "refresh.sqlite"); adapter = "SQLite",
                          env = "test", change_data = true)
try
    store = Nitro.pormg_nitro_refresh(db_key = key)
    # Store level: N concurrent consumes of one token, exactly one record.
    @test record_refresh_token!(store, RefreshTokenRecord("c1", "C", "7", 10^10); new_family = true)
    outcomes = fetch.([Threads.@spawn consume_refresh_token!(store, "C", "c1"; at = 0) for _ in 1:16])
    @test count(o -> o isa RefreshTokenRecord, outcomes) == 1
    @test all(o -> o isa RefreshTokenRecord || o.reason === :reused, outcomes)
    # The family now waits for its successor: one record lands, a second does not.
    @test record_refresh_token!(store, RefreshTokenRecord("c2", "C", "7", 10^10); new_family = false)
    @test !record_refresh_token!(store, RefreshTokenRecord("c3", "C", "7", 10^10); new_family = false)

    # Rotation level, as for the in-memory store: at most one winner, at least one reuse, and the
    # winner's token is dead afterwards because a loser revoked the family.
    secret = jwtkey("refresh")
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

    # The guard's own refusals, one by one: a consume whose read saw the token current but whose
    # UPDATE matched nothing reads the row again and reports why.
    @test record_refresh_token!(store, RefreshTokenRecord("g1", "G", "7", 1_000); new_family = true)
    @test consume_refresh_token!(store, "G", "g1"; at = 1_000).reason === :expired   # guard's `>`
    revoke_refresh_family!(store, "G")
    @test consume_refresh_token!(store, "G", "g1"; at = 0).reason === :unknown
finally
    delete!(PormG.config, key)
end

end

@testitem "PormG refresh store: refusals and failures log nothing a token carries (#231)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Nitro
using Nitro.Auth
using PormG
using SQLite

ext = Base.get_extension(Nitro, :NitroPormGExt)
key = "nitro_refresh_logs"
PormG.register_connection(key, joinpath(mktempdir(), "refresh.sqlite"); adapter = "SQLite",
                          env = "test", change_data = true)
try
    store = Nitro.pormg_nitro_refresh(db_key = key)
    sentinels = ("family-sentinel", "jti-sentinel", "subject-sentinel")
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(logger) do
        rec = RefreshTokenRecord("jti-sentinel", "family-sentinel", "subject-sentinel", 1_000)
        @test record_refresh_token!(store, rec; new_family = true)
        # A duplicate family is a primary-key violation: refused, with no write and no warning.
        @test !record_refresh_token!(store, rec; new_family = true)
        @test consume_refresh_token!(store, "family-sentinel", "jti-sentinel"; at = 0) isa RefreshTokenRecord
        @test consume_refresh_token!(store, "family-sentinel", "jti-sentinel"; at = 0).reason === :reused
        @test revoke_refresh_subject!(store, "subject-sentinel") == 1
        @test revoke_refresh_subject!(store, "subject-sentinel") == 0
        revoke_refresh_family!(store, "family-sentinel")
        prune_refresh_tokens!(store; at = 10^10)
    end
    records = lock(() -> copy(logger.logs), logger.lock)
    rendered = join((string(r.message, " ", r.kwargs) for r in records), "\n")
    @test !any(s -> occursin(s, rendered), sentinels)
finally
    delete!(PormG.config, key)
end

end

@testitem "PormG refresh store: a Ctrl-C inside a statement propagates bare (#904, #231)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Nitro
using Nitro.Auth
using PormG

ext = Base.get_extension(Nitro, :NitroPormGExt)

# Every statement throws: the model's `.objects`, `.db(key)` and each query method answer with it.
struct ThrowingRefreshModel
    exc::Exception
end
function Base.getproperty(m::ThrowingRefreshModel, name::Symbol)
    name === :objects && return m
    name === :db && return (_key::String) -> m
    return (args...; kwargs...) -> throw(getfield(m, :exc))
end

# PormG hands a Ctrl-C during a query back wrapped. Every store call must rethrow it bare, as the
# janitor and the request path match on, and log no "failed to …" on the way out.
wrapped = PormG.StatementError("SQLite", InterruptException())
store = ext.PormGRefreshTokenStore(model = ThrowingRefreshModel(wrapped), db_key = "unused")
rec = RefreshTokenRecord("j", "f", "s", 1_000)
logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
Base.CoreLogging.with_logger(logger) do
    @test_throws InterruptException consume_refresh_token!(store, "f", "j"; at = 0)
    @test_throws InterruptException record_refresh_token!(store, rec; new_family = true)
    @test_throws InterruptException record_refresh_token!(store, rec; new_family = false)
    @test_throws InterruptException revoke_refresh_family!(store, "f")
    @test_throws InterruptException revoke_refresh_subject!(store, "s")
    @test_throws InterruptException prune_refresh_tokens!(store; at = 0)
end
@test isempty(lock(() -> copy(logger.logs), logger.lock))

# The same through rotation: the consume's Ctrl-C is not turned into a refresh refusal.
secret = jwtkey("refresh")
payload = Dict{String, Any}("sub" => "s", "jti" => "j", "fam" => "f", "token_use" => "refresh",
                            "iat" => Nitro.Auth._current_timestamp(),
                            "exp" => Nitro.Auth._current_timestamp() + 600)
@test_throws InterruptException rotate_refresh_token(store, encode_jwt(payload, secret); secret)

# Any other failure is logged by PormG's value-free rendering and rethrown, never read as a miss:
# an outage must not report `:unknown` (sign a client out) or "the family exists".
failing = ext.PormGRefreshTokenStore(model = ThrowingRefreshModel(ErrorException("db down")), db_key = "unused")
logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
Base.CoreLogging.with_logger(logger) do
    @test_throws ErrorException consume_refresh_token!(failing, "f", "j"; at = 0)
    @test_throws ErrorException record_refresh_token!(failing, rec; new_family = true)
    @test_throws ErrorException record_refresh_token!(failing, rec; new_family = false)
    @test_throws ErrorException revoke_refresh_subject!(failing, "s")
    # The prune swallows it, as the session prune does: the janitor retries on its next tick.
    @test prune_refresh_tokens!(failing; at = 0) === nothing
end
records = lock(() -> copy(logger.logs), logger.lock)
@test !isempty(records)
@test all(r -> occursin("PormGRefreshTokenStore: failed to", string(r.message)), records)
@test all(r -> Dict(r.kwargs) == Dict(:exception_type => :ErrorException), records)
end
