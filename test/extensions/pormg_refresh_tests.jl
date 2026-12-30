# The refresh-token store over PormG (#231), on SQLite files. What only PostgreSQL can show, an UPDATE that
# waited for another's row lock, is in `test/postgres/scenarios.jl`.
@testsetup module RefreshOnSQLite

using PormG, SQLite, Nitro
export with_refresh_store

# `f(store, path, key)` over a store on a file of its own, whose connection is removed afterwards.
function with_refresh_store(f, key::String; path = joinpath(mktempdir(), "$key.sqlite"))
    haskey(PormG.config, key) && error("test-only PormG connection key is already registered: $key")
    # `change_db` stays false, PormG's production posture: the table is Nitro's own.
    PormG.register_connection(key, path; adapter = "SQLite", env = "test", change_data = true)
    try
        return f(Nitro.pormg_nitro_refresh(db_key = key), path, key)
    finally
        PormG.Configuration.unregister_connection(key)
    end
end

end

@testitem "PormG refresh store: the contract and its races on SQLite (#231)" tags=[:extension, :pormg, :auth, :security] setup=[NitroCommon, RefreshOnSQLite] begin
using Test, Nitro, Nitro.Auth, PormG, SQLite

ext = Base.get_extension(Nitro, :NitroPormGExt)
with_refresh_store("nitro_refresh_contract") do store, path, key
    @test store isa ext.PormGRefreshTokenStore
    @test isempty(missing_refresh_store_methods(typeof(store)))
    @test failed_refresh_store_checks(store) == String[]
    # It removed what it wrote.
    @test ext._refresh_objects(store).count() == 0

    # Through rotation: one winner at most, and the losers' reuse revokes the family, the winner's token too.
    secret = jwtkey("refresh")
    token = issue_refresh_token(store, "42"; secret)
    attempt() = try
        rotate_refresh_token(store, token; secret)
    catch e
        e isa RefreshTokenError || rethrow()
        e.reason
    end
    results = fetch.([Threads.@spawn attempt() for _ in 1:8])
    winners = filter(r -> r isa RefreshRotation, results)
    @test length(winners) <= 1 && count(==(:reused), results) >= 1
    @test all(r -> r isa RefreshRotation || r in (:reused, :revoked, :unknown), results)
    @test ext._refresh_objects(store).count() == 0
end
end

@testitem "PormG refresh store: the table, its bounds and a sign-in that survives a restart (#231)" tags=[:extension, :pormg, :auth, :security, :slow] setup=[NitroCommon, RefreshOnSQLite] begin
using Test, Nitro, Nitro.Auth, PormG, SQLite

ext = Base.get_extension(Nitro, :NitroPormGExt)
dir = mktempdir()
path = joinpath(dir, "refresh.sqlite")
secret = jwtkey("refresh")

# Another process signs in, and ends. The key goes through a file: a command that fails is printed with its
# whole environment.
write(joinpath(dir, "key"), secret)
script = """
    using Nitro, Nitro.Auth, PormG, SQLite
    PormG.register_connection("other", ARGS[1]; adapter = "SQLite", env = "test", change_data = true)
    store = pormg_nitro_refresh(db_key = "other")
    secret = read(ARGS[2], String)
    first = issue_refresh_token(store, "42"; secret, claims = Dict("role" => "driver"))
    second = rotate_refresh_token(store, first; secret).refresh_token
    print(first, "\\n", second)
    """
cmd = `$(Base.julia_cmd()) --code-coverage=none --startup-file=no --project=$(Base.active_project()) -e $script $path $(joinpath(dir, "key"))`
old, current = split(readchomp(cmd), '\n')

with_refresh_store("nitro_refresh_table"; path) do store, path, key
    rotation = rotate_refresh_token(store, current; secret)
    @test rotation.access_claims["sub"] == "42" && rotation.access_claims["role"] == "driver"
    # So does what makes a reuse one: the token that process rotated away revokes the family.
    err = try; rotate_refresh_token(store, old; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :reused
    err = try; rotate_refresh_token(store, rotation.refresh_token; secret); nothing; catch e; e; end
    @test err isa RefreshTokenError && err.reason === :unknown

    @test Nitro.pormg_nitro_refresh(db_key = key) isa ext.PormGRefreshTokenStore      # a second boot
    db = SQLite.DB(path)
    text(sql, column) = [String(r[column]) for r in SQLite.DBInterface.execute(db, sql)]
    @test Set(text("PRAGMA table_info(nitro_refresh_family)", :name)) ==
          Set(["family", "current_jti", "subject", "expires_at", "lives_until"])
    @test Set(n for n in text("PRAGMA index_list(nitro_refresh_family)", :name) if startswith(n, "nitro")) ==
          Set(["nitro_refresh_family_subject_idx", "nitro_refresh_family_lives_until_idx"])
    SQLite.close(db)
    @test_throws PormG.TransactionError PormG.run_in_transaction(() -> Nitro.pormg_nitro_refresh(db_key = key), key)

    # What does not fit is refused on SQLite as PostgreSQL would refuse it, and what cannot be stored is a miss.
    for subject in ("x"^256, "4\0002")
        @test_throws ArgumentError issue_refresh_token(store, subject; secret)
    end
    @test issue_refresh_token(store, "é"^255; secret) isa String
    @test consume_refresh_token!(store, "f\0", "j"; at = 0).reason === :unknown
    @test revoke_refresh_subject!(store, "4\0002") == 0 && revoke_refresh_family!(store, "f\0") === nothing
    token = decode_jwt(issue_refresh_token(store, "7"; secret), secret)
    @test consume_refresh_token!(store, token["fam"], token["jti"] * "\0"; at = 0).reason === :reused
    # Out of an application's migrations, as the other two tables are: `makemigrations` would drop it.
    @test "nitro_refresh_family" in PormG.register_ignore_tables!(String[])
    @test repr(store) == "PormGRefreshTokenStore(db_key = \"$key\")"
end
end

@testitem "PormG refresh store: it logs no jti, family or subject, and an empty prune logs nothing (#231)" tags=[:extension, :pormg, :auth, :security] setup=[NitroCommon, RefreshOnSQLite] begin
using Test, Nitro, Nitro.Auth, PormG, SQLite

with_refresh_store("nitro_refresh_logs") do store, path, key
    record = RefreshTokenRecord("jti-S3NT1NEL", "family-S3NT1NEL", "subject-S3NT1NEL", 1_000)
    successor = RefreshTokenRecord("next-S3NT1NEL", "family-S3NT1NEL", "subject-S3NT1NEL", 1_000)
    take(at = 0) = consume_refresh_token!(store, record.family, record.jti; at)
    logged(f, level) = (logger = Test.TestLogger(min_level = level); Base.CoreLogging.with_logger(f, logger);
                        lock(() -> copy(logger.logs), logger.lock))
    shown(records) = join((string(r.message, " ", r.kwargs) for r in records), "\n")

    # Nothing went wrong, so nothing is logged: a refusal is an answer, and most prunes find nothing.
    quiet = logged(Base.CoreLogging.Debug) do
        prune_refresh_tokens!(store; at = 10^10)
        revoke_refresh_family!(store, record.family)
        @test revoke_refresh_subject!(store, record.subject) == 0
        @test record_refresh_token!(store, record; new_family = true)
        @test !record_refresh_token!(store, record; new_family = true)
        @test take(1_000).reason === :expired
        @test take() isa RefreshTokenRecord && take().reason === :reused
        @test record_refresh_token!(store, successor; new_family = false)
        @test revoke_refresh_subject!(store, record.subject) == 1
        prune_refresh_tokens!(store; at = 10^10)
    end
    @test !any(r -> r.level >= Base.CoreLogging.Info, quiet)
    @test !occursin("S3NT1NEL", shown(quiet))              # nor in what a debug level would add

    # The table gone: each call throws, but the prune, which the janitor repeats.
    db = SQLite.DB(path); SQLite.execute(db, "DROP TABLE nitro_refresh_family"); SQLite.close(db)
    failed = logged(Base.CoreLogging.Debug) do
        @test_throws PormG.DatabaseError take()
        @test_throws PormG.DatabaseError record_refresh_token!(store, record; new_family = true)
        @test_throws PormG.DatabaseError record_refresh_token!(store, successor; new_family = false)
        @test_throws PormG.DatabaseError revoke_refresh_family!(store, record.family)
        @test_throws PormG.DatabaseError revoke_refresh_subject!(store, record.subject)
        @test prune_refresh_tokens!(store; at = 10^10) === nothing
    end
    @test count(r -> occursin("PormGRefreshTokenStore: failed to", string(r.message)), failed) == 6
    @test !occursin("S3NT1NEL", shown(failed))
end
end
