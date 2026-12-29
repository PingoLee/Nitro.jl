# An application with PormG

Two projects that show a Nitro application on a database: models in their **own package**, and a host
that owns the connection, the migrations, and the session and worker stores kept in the same database.
It uses SQLite, so it runs with no server. It builds on [`worker_package/`](../worker_package/), which
explains the queue.

| Project | Role |
|---------|------|
| [`ShopModels/`](ShopModels/) | The models package: a `Product` model and the functions that query it. It depends on PormG only |
| [`ShopHost/`](ShopHost/) | The application: `db/`, the migration, both stores, the routes |
| [`ShopHost/ShopHostPrecompile/`](ShopHost/ShopHostPrecompile/) | Compiles PormG's queries, apart from the application |

## Who owns what

| `ShopModels` | The host |
|--------------|----------|
| Defines the models, in `db/models.jl`, and includes them in its module body | Loads the connection at boot, then calls `ShopModels.bind!(…)` |
| Returns plain dictionaries from its functions | Turns them into responses |
| Names its models file, `models_file()` | Plans its own migrations from it, in `ShopHost/db/migrations/` |

`ShopHost.main()` does this, in order:

1. `load_many` reads `db/connection.yml`, for the environment `NITRO_ENV` names (`dev` by default).
2. `ShopModels.bind!` ties the models to that connection.
3. `migrate("db"; interactive = false)` applies the plan the release ships. On a database that already has it,
   it does nothing.
4. `pormg_nitro_worker` and `pormg_nitro_session` create their own tables. They are Nitro's, so they are not
   in the migration.
5. `serve` runs with the stores as middleware, and `pormg_nitro_pools` closes the connections at the end.

A report belongs to a visitor: a random id kept in the session, never the session's own key.

## The first query of a new process

A new process compiles PormG's query code at its first use. `ShopHostPrecompile` compiles it once, when the project
is installed: editing the host or the models does not compile it again. Here it takes the first `create` from about
2.6 seconds to 0.01. An application that loads more packages, such as DataFrames, loses more without it: the deployment
guide has the numbers, in
[*The first database query*](https://pingolee.github.io/Nitro.jl/dev/tutorial/deployment/#The-first-database-query).
A package you add to the host goes there too.

It does not cover `migrate`, which `main()` calls at boot and which compiles for about 7 seconds more.

## Run it

From this directory, with Julia 1.13 or newer:

```bash
julia --project=ShopModels -e 'using Pkg; Pkg.instantiate(); Pkg.test()'
julia --project=ShopHost   -e 'using Pkg; Pkg.instantiate(); Pkg.test()'

cp -r ShopHost/db /tmp/shop-db && mkdir -p /tmp/shop && mv /tmp/shop-db /tmp/shop/db
julia --project=ShopHost -e 'using ShopHost; ShopHost.main(; root = "/tmp/shop", secure = false)'
```

The copy keeps the checkout clean: applying the plan moves it to `db/migrations/applied_migrations/` and
writes `shop.sqlite` beside it. `secure = false` lets the session cookie travel over plain HTTP, for local
use only.

Then, in another shell:

```bash
curl -X POST localhost:8000/api/products -H 'Content-Type: application/json' -d '{"name": "lamp", "price_cents": 1250}'
curl localhost:8000/api/products
curl -c jar -b jar -X POST localhost:8000/api/reports        # {"id":"…"}
curl -c jar -b jar localhost:8000/api/reports/<id>
```

## Changing a model

Edit `ShopModels/db/models.jl`, then plan the change from the host and review the file it writes:

```julia
using ShopHost, ShopModels, PormG
PormG.Configuration.load_many(["db"]; root = "ShopHost", env = "dev")
PormG.Migrations.makemigrations("db"; models_file = models_file(), interactive = false)
```

## Copying it out of this repository

`ShopHost/Project.toml` points Nitro at this checkout, so the example always runs against the code next to
it, and Nitro's test suite tests both projects. PormG is pinned to the commit Nitro itself is tested
against. In a project of your own, `Nitro.newapp("MyApp"; pormg = true)` writes these pins and the precompile
package for you.
