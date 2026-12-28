"""
    ShopModels

A package of PormG models and the functions that query them. It knows no web framework and opens no
connection: the host owns the database, and binds these models to it at boot with [`bind!`](@ref).
"""
module ShopModels

using PormG

export bind!, create_product, get_product, list_products, models_file, stock_value

# Included, not `@import_models`ed: registering models needs their connection loaded, and a module body
# runs while the package precompiles, where there is none.
include("../db/models.jl")
const appM = models

"The models file, which the host plans its migrations from."
models_file() = joinpath(pkgdir(@__MODULE__), "db", "models.jl")

"""
    bind!(db_dir)

Bind the models to the connection loaded from the folder `db_dir`. Call it once at boot, after
`PormG.Configuration.load_many`.
"""
bind!(db_dir::AbstractString) = PormG.Models.set_models(models, String(db_dir))

as_dict(row) = Dict{String, Any}("id" => row.id, "name" => row.name, "price_cents" => row.price_cents)

"Every product, by name."
list_products() = [as_dict(row) for row in appM.Product.objects.order_by("name").list()]

"The product with this id, or `nothing`."
function get_product(id::Integer)
    row = appM.Product.objects.filter("id" => id).first()
    return row === nothing ? nothing : as_dict(row)
end

"Create a product and return it, or `nothing` when one of that name exists."
function create_product(name::AbstractString, price_cents::Integer)
    row, created = appM.Product.objects.get_or_create("name" => String(name);
                                                      defaults = Dict("price_cents" => price_cents))
    return created ? as_dict(row) : nothing
end

"The number of products and the sum of their prices."
function stock_value()
    products = list_products()
    return Dict{String, Any}("products" => length(products),
                             "total_cents" => sum(p["price_cents"] for p in products; init = 0))
end

end # module
