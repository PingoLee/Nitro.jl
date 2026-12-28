# The statements the worker and session stores run, one function each in `ext/NitroPormGExt.jl`, rendered with
# `show_query = :sql` on an offline PormG key: no database is needed to see their SQL.
@testitem "The PormG stores' statements, rendered offline (#1055)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Nitro
using PormG
using Dates

const ext = Base.get_extension(Nitro, :NitroPormGExt)
const C = PormG.Configuration

@testset "each function builds the statement its store runs" begin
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
    finally
        C.unregister_connection(key)
    end
end

end
