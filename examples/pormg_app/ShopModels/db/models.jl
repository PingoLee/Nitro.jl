module models

import PormG.Models

# A typed global, so a function that names `Product.objects` is compiled for a known type.
Product::Models.ModelType = Models.Model("product",
    id = Models.IDField(),
    name = Models.CharField(max_length = 100, unique = true),
    price_cents = Models.IntegerField(),
)

# Every model above, by name: what the host's `bind!` registers.
Models.@models Product

end # module
