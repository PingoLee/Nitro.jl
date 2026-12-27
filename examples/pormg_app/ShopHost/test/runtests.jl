using Test, Nitro, PormG, ShopHost, ShopModels

# The database lives in a copy of `db/`: applying a migration moves the plan and writes the SQLite file.
const ROOT = mktempdir()
cp(joinpath(pkgdir(ShopHost), "db"), joinpath(ROOT, "db"))

@testset "ShopHost" begin
    ShopHost.boot_database(ROOT)
    ShopHost.boot_database(ROOT)                    # a second instance finds the plan applied
    app = App(mod = ShopHost)
    ShopHost.register_jobs!(app)
    urlpatterns(app, "", ShopHost.urls(app))
    layers = collect(ShopHost.middleware(app; secure = false))
    ask(method, target, headers = [], body = "") =
        internalrequest(app, Request(method, target, ["Host" => "localhost", headers...], body); middleware = layers)
    new_product(json) = ask("POST", "/api/products", ["Content-Type" => "application/json"], json)

    try
        @test ask("GET", "/health").status == 200
        res = new_product("""{"name": "lamp", "price_cents": 1250}""")
        @test res.status == 201
        id = Nitro.json(res)["id"]
        @test new_product("""{"name": "lamp", "price_cents": 1}""").status == 409
        @test new_product("""{"name": "", "price_cents": 1}""").status == 400
        @test Nitro.json(ask("GET", "/api/products/$id"))["price_cents"] == 1250
        @test ask("GET", "/api/products/0").status == 404

        # A report belongs to the visitor whose session asked for it.
        res = ask("POST", "/api/reports")
        @test res.status == 202
        report = Nitro.json(res)["id"]
        mine = ["Cookie" => first(split(Nitro.header(res, "Set-Cookie"), ';'))]
        status(headers) = ask("GET", "/api/reports/$report", headers)
        deadline = time() + 60
        while Nitro.json(status(mine))["status"] in ("PENDING", "RUNNING") && time() < deadline
            sleep(0.05)
        end
        done = Nitro.json(status(mine))
        @test done["status"] == "COMPLETED"
        @test done["result"]["total_cents"] == 1250
        @test status([]).status == 404
    finally
        Nitro.Workers.uninstall!(app)
    end
end
