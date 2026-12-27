using Test, PormG, SQLite, ShopModels

@testset "ShopModels" begin
    # A connection of the test's own, on a file it throws away: the package itself opens none.
    file = joinpath(mktempdir(), "test.sqlite")
    db = SQLite.DB(file)
    SQLite.execute(db, "CREATE TABLE product (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, price_cents INTEGER NOT NULL)")
    close(db)
    PormG.register_connection("shop_test", file; adapter = "SQLite", env = "test", change_data = true)
    ShopModels.appM.Product.connect_key = "shop_test"

    @test isfile(models_file())
    @test isempty(list_products())
    lamp = create_product("lamp", 1250)
    @test lamp["name"] == "lamp" && lamp["price_cents"] == 1250
    @test create_product("lamp", 1) === nothing
    @test get_product(lamp["id"]) == lamp
    @test get_product(0) === nothing
    create_product("desk", 9900)
    @test [p["name"] for p in list_products()] == ["desk", "lamp"]
    @test stock_value() == Dict("products" => 2, "total_cents" => 11150)
end
