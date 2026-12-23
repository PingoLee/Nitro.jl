# The app `openapi.json` describes. Regenerate the file after changing it:
#   julia --project=lib/NitroOpenAPI lib/NitroOpenAPI/test/sample.jl
module Sample

using Nitro, NitroOpenAPI

@enum Size small large

struct Category
    name::String
    children::Vector{Category}
end

@kwdef struct NewProduct
    name::String
    size::Size = small
    category::Union{Category, Nothing}
end

@kwdef struct Product
    id::Int
    name::String
    size::Size = small
    category::Union{Category, Nothing}
end

struct Problem
    message::String
end

@kwdef struct Page
    after::Union{Int, Nothing}
    limit::Int = 20
end

@kwdef struct Photo
    file::FormFile
    caption::String = ""
end

"List the products, a page at a time."
list(req, page::Query{Page}) = "x"

"""
    show_product(req, id)

Show one product.

Discontinued products are included.
"""
show_product(_, id::Int) = "x"
create(req, product::Json{NewProduct}) = "x"
photo(req, id::Int, photo::MultipartForm{Photo}) = "x"
watch(ws::Nitro.WebSocket) = nothing

function build()
    app = App()
    staff = [BearerAuth(token -> nothing), GuardMiddleware(role_required("staff"))]
    urlpatterns(app, "/api",
        path("/products", list; method = "GET", name = "products", returns = Vector{Product}),
        path("/products", create; method = "POST", name = "new-product", middleware = staff,
             returns = (201 => Product, 409 => Problem)),
        path("/products/<int:id>", show_product; method = "GET", name = "product"),
        path("/products/<int:id>/photo", photo; method = "PUT", middleware = staff, returns = 204 => Nothing),
        path("/watch", watch; method = "WEBSOCKET"))
    return app
end

const OPTIONS = (title = "Products", version = "1.0.0", servers = ["https://example.com"], error_body = Problem,
    responses = Dict("product" => Dict("200" => Dict("description" => "The product"),
                                       "404" => Dict("description" => "No such product"))))
write_to(path) = NitroOpenAPI.write(path, build(); OPTIONS...)

end # module Sample

abspath(PROGRAM_FILE) == @__FILE__() && Sample.write_to(joinpath(@__DIR__, "openapi.json"))
