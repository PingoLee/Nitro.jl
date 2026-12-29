"""
    ShopHost

A Nitro application over the models of the [`ShopModels`](@ref) package. The host owns everything that
runs: the database in `db/`, its migrations, the sessions and the task queue, both stored in that
database, and the routes.
"""
module ShopHost

using Nitro, PormG, SQLite
using Nitro.Workers: Job, Owner, get_task_status, register_job!, scoped_task_key, submit_queued_task
using Random: RandomDevice
using ShopHostPrecompile    # PormG's queries, compiled: a package added above goes there too
using ShopModels

# The module body only defines. It runs while the package precompiles, so it opens no connection and
# reads no environment.
const app = App(mod = @__MODULE__)

const QUEUE = "reports"

@kwdef struct NewProduct
    name::String
    price_cents::Int
end
Nitro.validate(p::NewProduct) = 0 < length(p.name) <= 100 && p.price_cents >= 0

# A job's argument crosses the worker store as JSON, so it may only grow: add fields with defaults.
@kwdef struct StockReport
    title::String = "stock"
end
stock_report(task_info, report::StockReport) = merge(stock_value(), Dict("title" => report.title))

health(req::Request) = Res.json(Dict("status" => "ok"))
index(req::Request) = Res.json(list_products())

function show(req::Request, id::Int)
    product = get_product(id)
    return product === nothing ? Res.json(Dict("error" => "not found"); status = 404) : Res.json(product)
end

function create(req::Request, body::Json{NewProduct})
    product = create_product(body.payload.name, body.payload.price_cents)
    return product === nothing ? Res.json(Dict("error" => "that name is taken"); status = 409) :
                                 Res.json(product; status = 201)
end

random_id() = bytes2hex(rand(RandomDevice(), UInt8, 16))

# Who owns a report: a random id kept in the visitor's session. Never the session's own key, which is a
# credential and changes when the session is rotated.
visitor!(req::Request) = Owner(get!(random_id, getsession(req), "visitor")::String)

function submit_report(app::App)
    return function (req::Request)
        id = random_id()
        submit_queued_task(app, QUEUE, id, Job("shop.stock_report", StockReport()), visitor!(req))
        return Res.json(Dict("id" => id); status = 202)
    end
end

function report_status(app::App)
    return function (req::Request, id::String)
        owner = visitor!(req)
        # The task id is rebuilt under the visitor's own identity, so nobody can name another's report.
        task = get_task_status(app, scoped_task_key(id, owner), owner)
        task[:status] == "NOT_FOUND" && return Res.json(Dict("error" => "not found"); status = 404)
        return Res.json(Dict("id" => id, "status" => task[:status], "result" => task[:result]))
    end
end

"The host's whole URL table. A function of the app, so a test can mount it on an `App` of its own."
urls(app::App) = [
    path("/health", health; method = "GET", name = "health"),
    path("/api/products", index; method = "GET", name = "products.index"),
    path("/api/products", create; method = "POST", name = "products.create"),
    path("/api/products/<int:id>", show; method = "GET", name = "products.show"),
    path("/api/reports", submit_report(app); method = "POST", name = "reports.submit"),
    path("/api/reports/<str:id>", report_status(app); method = "GET", name = "reports.status"),
]

"""
    boot_database(root)

Load `root/db/connection.yml`, bind the models to it and apply the migration the release ships. Every
instance can call it: the first applies the plan, the rest find it applied.
"""
function boot_database(root::AbstractString)
    env = something(sync_pormg_env!(), current_env())
    PormG.Configuration.load_many(["db"]; root = String(root), env)
    ShopModels.bind!(joinpath(root, "db"))
    PormG.Migrations.migrate("db"; interactive = false)
    return nothing
end

"""
    middleware(app; secure = true)

The global layers, outermost first. Both stores create their own table, so neither is in the
migration. `secure = false` lets the session cookie travel over plain HTTP, for local use only.
"""
function middleware(app::App; secure::Bool = true)
    return (
        pormg_nitro_pools(keys = ["db"]),      # closes the pool after the workers have stopped
        worker_startup(app; queues = [QUEUE], store = pormg_nitro_worker(db_key = "db")),
        SessionMiddleware(store = pormg_nitro_session(db_key = "db"); secure),
    )
end

register_jobs!(app::App) = register_job!(stock_report, app, "shop.stock_report", StockReport)

"""
    main(; root = pkgdir(ShopHost), secure = true, kwargs...)

Boot the database, then serve. `root` is the folder that holds `db/`. Reads `PORT` (default 8000);
other keywords go to `serve` (tests pass `async = true`).
"""
function main(; root::AbstractString = pkgdir(@__MODULE__), secure::Bool = true, kwargs...)
    boot_database(root)
    register_jobs!(app)
    urlpatterns(app, "", urls(app))
    serve(app; port = parse(Int, get(ENV, "PORT", "8000")), middleware = middleware(app; secure), kwargs...)
end

end # module
