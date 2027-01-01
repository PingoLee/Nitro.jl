# Stores built with no database, and `Nitro.precompile_app`'s `databases` (#1238). No driver is loaded and
# no key is live: whatever connected here would throw.
@testitem "PormG stores build on an offline key, and precompile_app registers one (#1238)" tags=[:extension, :pormg, :workers] setup=[NitroCommon] begin
using Test
using Nitro, Nitro.Workers
using PormG
const C = PormG.Configuration
const KEY = "nitro_offline_1238"

@testset "create_table = false builds each store, of its real type, and connects to nothing" begin
    for adapter in (:postgres, :sqlite)
        C.register_offline(KEY; adapter)
        try
            ext = Base.get_extension(Nitro, :NitroPormGExt)
            @test pormg_nitro_session(db_key = KEY, create_table = false) isa ext.PormGSessionStore
            @test pormg_nitro_refresh(db_key = KEY, create_table = false) isa ext.PormGRefreshTokenStore
            @test pormg_nitro_worker(db_key = KEY, create_table = false) isa ext.PormGWorkerStore
            # A bound needs a count of the rows, which waits for the first use.
            capped = pormg_nitro_session(db_key = KEY, max_sessions = 5, create_table = false)
            @test_throws PormG.InvalidConfigurationError Nitro.Core.Types.session_store_full(capped)
            # The default does connect, so it is refused here.
            @test_throws PormG.InvalidConfigurationError pormg_nitro_worker(db_key = KEY)
        finally
            C.unregister_connection(KEY)
        end
    end
end

# The store an app with an external queue needs: the in-memory one cannot be claimed from.
function build(app, store)
    urlpatterns(app, "", path("/x", req -> "ok"; method = "GET"))
    declare_queues!(app, ["heavy" => External(on_lease_expiry = :requeue)])
    return (; middleware = (pormg_nitro_pools(keys = [KEY]), worker_startup(app; store)))
end

@testset "precompile_app registers the keys it names, and removes only those" begin
    for database in (KEY, KEY => :sqlite)
        during = String[]
        @test Nitro.precompile_app(; databases = (database,)) do app
            append!(during, C.loaded_keys())
            build(app, pormg_nitro_worker(db_key = KEY, create_table = false))
        end
        @test KEY in during && !(KEY in C.loaded_keys())
    end
    # Removed when `build` throws too.
    @test_throws ArgumentError Nitro.precompile_app(app -> error("no"); databases = (KEY,))
    @test !(KEY in C.loaded_keys())
    # And when a later key is refused.
    @test_throws PormG.InvalidConfigurationError Nitro.precompile_app(app -> (;); databases = (KEY, "other_1238" => :nope))
    @test !(KEY in C.loaded_keys())
    # A key that was there stays.
    C.register_offline(KEY)
    try
        @test Nitro.precompile_app(app -> (;); databases = (KEY,))
        @test KEY in C.loaded_keys()
    finally
        C.unregister_connection(KEY)
    end
end
end
