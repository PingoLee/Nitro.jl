# Probe for `test/extensions/pormg_driver_extensions_tests.jl` (#1088): one fresh process that loads Nitro, PormG and
# SQLite.jl the way an application does, runs an application model's first queries on a real SQLite file, and prints
# how much of PormG's own code they compiled.
#
# On the way it checks which of Nitro's PormG extensions each `using` brings in, since a fresh process is the only
# place that can be seen.
#
# Usage: julia --project=<env> pormg_first_query_probe.jl

const EXTENSIONS = (:NitroPormGExt, :NitroPormGSQLiteExt, :NitroPormGPostgresExt, :NitroPormGLibPQExt, :NitroPormGMySQLExt)
loaded() = filter(e -> Base.get_extension(Nitro, e) !== nothing, collect(EXTENSIONS))
expect(what, got, want) = got == want || error("probe: $what: got $got, expected $want")

using Nitro
expect("Nitro alone", loaded(), Symbol[])
expect("Nitro alone loads PormG", any(id -> id.name == "PormG", keys(Base.loaded_modules)), false)
using PormG
expect("Nitro and PormG", loaded(), [:NitroPormGExt])
using SQLite
expect("Nitro, PormG and SQLite", loaded(), [:NitroPormGExt, :NitroPormGSQLiteExt])
expect("connections left by a workload", collect(keys(PormG.config)), String[])

const KEY = "probe"
const FILE = joinpath(mktempdir(), "probe.sqlite")
PormG.register_connection(KEY, FILE; adapter = "SQLite", env = "test", change_data = true)
let db = SQLite.DB(FILE)
    SQLite.execute(db, "CREATE TABLE product (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price INTEGER NOT NULL)")
    close(db)
end
const Product::PormG.Models.ModelType = PormG.Models.Model("product", id = PormG.Models.IDField(),
    name = PormG.Models.CharField(max_length = 100), price = PormG.Models.IntegerField())
Product.connect_key = KEY

struct Row
    name::String
    price::Int
end

# Every compiled or inferred version of a method of PormG's that this process holds. What a query adds to it was
# compiled by that query, where the image had none or had one that a later package invalidated. Counted this way and
# not with `--trace-compile`, whose statements name only the calls that started a compilation: one such statement can
# stand for seconds of inferred callees, and the slow first query of #1088 traced 8 of them against 6 for the fast one.
function pormg_code()
    held = Base.IdSet{Core.CodeInstance}()
    Base.visit(Core.methodtable) do m
        Base.moduleroot(m.module) === PormG || return true
        for mi in Base.specializations(m)
            mi isa Core.MethodInstance && isdefined(mi, :cache) || continue
            code = mi.cache
            while true
                push!(held, code)
                isdefined(code, :next) || break
                code = code.next
            end
        end
        return true
    end
    return held
end

before = pormg_code()
Product.objects.create("name" => "lamp", "price" => 3)
row = Product.objects.filter("name" => "lamp").first()
n = Product.objects.filter("price__@gte" => 1).count()
after = pormg_code()
# The control: a read into a type of this file's own, which no image can hold.
typed = Product.objects.filter("name" => "lamp").values("name", "price").list(Row)
control = pormg_code()

# The stores Nitro keeps in the database (#1088), whose models are Nitro's own: booting them creates their tables,
# which compiles code of its own, so the count starts after that.
sessions, tasks = Nitro.pormg_nitro_session(db_key = KEY), Nitro.pormg_nitro_worker(db_key = KEY)
runtime = Nitro.Workers.WorkerRuntime(tasks)
booted = pormg_code()
Nitro.Types.get_session(sessions, "nobody") === nothing || error("probe: an unknown session was found")
Nitro.Types.set_session!(sessions, "visitor", Dict{String, Any}("v" => 1); ttl = 60)
job = Nitro.Workers.submit_task("job", () -> nothing, Nitro.Workers.Owner("visitor"); runtime)
# To its end, not only to `shutdown!`, which waits for the runs that have started: a job still compiling on another
# thread while this process exits can hang the exit.
timedwait(() -> Nitro.Workers.get_task_info(tasks, job).status == Nitro.Workers.COMPLETED, 60.0; pollint = 0.05) === :ok ||
    error("probe: the job did not complete")
stores = pormg_code()
Nitro.Workers.shutdown!(runtime)

(row.price, n, typed) == (3, 1, [Row("lamp", 3)]) || error("probe: wrong rows: $(row.price), $n, $typed")
println("probe ok: held ", length(before), " first ", length(setdiff(after, before)), " control ", length(setdiff(control, after)),
        " stores ", length(setdiff(stores, booted)))
