# A NUL in an owner, a task id, a queue name, a cursor or a session id (#1204). `%00` in a path decodes to one. No
# database text column stores it and PormG refuses it as a parameter, so a lookup was a 500 with a database warning on
# the PormG store, and nothing special in memory. One body for both stores, in `test/.helpers/nul_ids.jl`.
@testitem "A NUL in a worker name is refused where it is made and not found where it is looked up, in memory (#1204)" tags=[:extension, :workers, :security] setup=[NitroCommon] begin
using Test, Nitro
using Nitro.Workers
include(joinpath(pkgdir(Nitro), "test", ".helpers", "nul_ids.jl"))
check_worker_refusals(InMemoryWorkerStore())
check_worker_lookups(InMemoryWorkerStore())
check_worker_routes(InMemoryWorkerStore())
end

@testitem "A NUL in a session id names no session, on the PormG store (#1204)" tags=[:extension, :pormg, :security] setup=[NitroCommon] begin
using Test, Nitro, PormG, SQLite
include(joinpath(pkgdir(Nitro), "test", ".helpers", "nul_ids.jl"))

const NUL_KEY = "nul-1204-sessions"
PormG.register_connection(NUL_KEY, joinpath(mktempdir(), "nul.sqlite"); adapter = "SQLite", env = "test", change_data = true)
sessions = pormg_nitro_session(db_key = NUL_KEY)
data = Dict{String, Any}("v" => 1)
Nitro.Types.set_session!(sessions, "kept", data; ttl = 60)
for id in ("abc\0def", "\0", "kept\0")
    found, logs = logged(() -> (get(sessions, id, :none), Nitro.Types.get_session(sessions, id),
                                Nitro.Types.delete_session!(sessions, id)))
    @test found == (:none, nothing, nothing) && isempty(logs)
end
@test Nitro.Types.get_session(sessions, "kept") == data
PormG.Configuration.unregister_connection(NUL_KEY)
end

@testitem "A NUL in a worker name is refused, on the PormG worker store (#1204)" tags=[:extension, :pormg, :workers, :security] setup=[NitroCommon] begin
using Test, Nitro, PormG, SQLite
using Nitro.Workers
include(joinpath(pkgdir(Nitro), "test", ".helpers", "nul_ids.jl"))

const NUL_KEY = "nul-1204"
PormG.register_connection(NUL_KEY, joinpath(mktempdir(), "nul.sqlite"); adapter = "SQLite", env = "test", change_data = true)
check_worker_refusals(pormg_nitro_worker(db_key = NUL_KEY))
PormG.Configuration.unregister_connection(NUL_KEY)
end

@testitem "A NUL in a worker name is not found, on the PormG worker store (#1204)" tags=[:extension, :pormg, :workers, :security] setup=[NitroCommon] begin
using Test, Nitro, PormG, SQLite
using Nitro.Workers
include(joinpath(pkgdir(Nitro), "test", ".helpers", "nul_ids.jl"))

const NUL_KEY = "nul-1204-lookups"
PormG.register_connection(NUL_KEY, joinpath(mktempdir(), "nul.sqlite"); adapter = "SQLite", env = "test", change_data = true)
check_worker_lookups(pormg_nitro_worker(db_key = NUL_KEY))
PormG.Configuration.unregister_connection(NUL_KEY)
end

@testitem "A NUL in a worker name over HTTP, on the PormG worker store (#1204)" tags=[:extension, :pormg, :workers, :security] setup=[NitroCommon] begin
using Test, Nitro, PormG, SQLite
using Nitro.Workers
include(joinpath(pkgdir(Nitro), "test", ".helpers", "nul_ids.jl"))

const NUL_KEY = "nul-1204-routes"
PormG.register_connection(NUL_KEY, joinpath(mktempdir(), "nul.sqlite"); adapter = "SQLite", env = "test", change_data = true)
check_worker_routes(pormg_nitro_worker(db_key = NUL_KEY))
PormG.Configuration.unregister_connection(NUL_KEY)
end
