# The extension's precompile workload (#1055): the worker and session stores built on an offline
# PormG key, and their statements rendered with `show_query = :sql`, so they compile into the
# extension's image. What the workload must never do is leave anything live behind (CONTRIBUTING,
# "No runtime side effects in module bodies") or reach a database.
@testitem "NitroPormGExt precompile workload: offline, and nothing left behind (#1055)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Nitro
using PormG
using Dates

const ext = Base.get_extension(Nitro, :NitroPormGExt)
const C = PormG.Configuration

@testset "loading the extension leaves no workload key in PormG.config" begin
    @test ext._WORKLOAD_KEY ∉ C.loaded_keys()
    @test !haskey(C.config, ext._WORKLOAD_KEY)
end

@testset "it runs with no database reachable: no throw, no hang, nothing left" begin
    # The key's pool is offline: a connection attempt on it is refused before any driver sees
    # it, and would throw out of the workload. A clean return is therefore also the proof that
    # nothing tried to connect. Bounded, so a hang is a failure, not a stuck suite.
    for _ in 1:2                                   # and again: nothing the first run left blocks it
        t = Threads.@spawn ext._offline_store_workload()
        @test timedwait(() -> istaskdone(t), 300.0; pollint = 0.05) === :ok
        @test istaskdone(t) && !istaskfailed(t)
        istaskdone(t) && @test fetch(t) === nothing
        @test !haskey(C.config, ext._WORKLOAD_KEY)
    end
end

@testset "a key registered under the workload's name is left alone" begin
    C.register_offline(ext._WORKLOAD_KEY; adapter = :sqlite, server_version = 3_045_000)
    try
        before = C.config[ext._WORKLOAD_KEY]
        @test ext._offline_store_workload() === nothing
        @test C.config[ext._WORKLOAD_KEY] === before
    finally
        C.unregister_connection(ext._WORKLOAD_KEY)
    end
end

@testset "each statement the workload renders is the one its store runs" begin
    key = "nitro_1055_render"
    C.register_offline(key)
    try
        now = Dates.now(Dates.UTC)
        tasks() = ext._task_objects(ext.PormGWorkerStore(db_key = key))
        sessions() = ext._session_objects(ext.PormGSessionStore(db_key = key))
        sql(x) = x isa AbstractString ? uppercase(x) : uppercase(string(x))

        @test occursin("SELECT", sql(ext._task_get(tasks(), "u::t"; show_query = :sql)))
        running = sql(ext._keyset!(ext._running_rows(tasks()), nothing, 10).list(; show_query = :sql))
        @test occursin("SELECT", running) && occursin("STATUS", running)
        @test occursin("SKIP LOCKED", sql(ext._claim_candidates(tasks(), "q").first(; show_query = :sql)))
        claim = sql(ext._claim_update(tasks(), "u::t", "a", "b", "c", now, 1, now; show_query = :sql))
        @test occursin("UPDATE", claim) && occursin("CLAIMED_BY", claim)
        @test occursin("SELECT", sql(ext._cleanup_page(tasks(), ext._cleanup_eligible(now), nothing).list(; show_query = :sql)))
        @test occursin("DELETE", sql(ext._cleanup_delete(tasks(), ["u::t"], ext._cleanup_eligible(now); show_query = :sql)))
        @test occursin("SELECT", sql(ext._session_get(sessions(), "s"; show_query = :sql)))
        @test occursin("ON CONFLICT", sql(ext._session_upsert(sessions(), "s", "{}", now, now; show_query = :sql)))
        @test occursin("UPDATE", sql(ext._session_update(sessions(), "s", "{}", now, now; show_query = :sql)))
        @test occursin("DELETE", sql(ext._session_delete(sessions(), "s"; show_query = :sql)))
        @test occursin("DELETE", sql(ext._expired_sessions_delete(sessions(), now; show_query = :sql)))
        # The table DDL the workload renders, as `ensure_table!` does at boot.
        pool = C.config[key].connections
        ddl = PormG.Migrations._ensure_table_statements(pool, ext.PormGWorkerStore(db_key = key).model; indexes = true)
        @test any(st -> occursin("CREATE TABLE", uppercase(st)) && occursin("NITRO_TASK", uppercase(st)), ddl)
    finally
        C.unregister_connection(key)
    end
end

end
