module pending_migrations
# pormg-migration-format: 1
# pormg-models-file: ../../ShopModels/db/models.jl
# pormg-models-sha256: 2623e86bd0580fcbc6dbc254608ef30571764724e2a83f9870fe87fb2149b6ed
# pormg-schema-table: absent	product

import PormG.Migrations
import OrderedCollections: OrderedDict

# table: product
product = OrderedDict{String, String}(
"New model" =>
 """CREATE TABLE IF NOT EXISTS "product" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE NOT NULL,
  "name" TEXT(100) UNIQUE NOT NULL,
  "price_cents" INTEGER NOT NULL
);""")

end
