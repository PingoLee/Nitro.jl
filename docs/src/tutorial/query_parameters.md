# Query Parameters

Query parameters are everything after the `?` in a URL. They are often used for
filtering, pagination, and sorting in data-heavy applications.

Nitro.jl offers two ways to work with them.

## Low-level: `queryparams(req)`

The `queryparams` function returns a `Dict{String, String}`. Useful when parameters are
truly dynamic or when you need to inspect the raw strings first.

```julia
# src/Handlers/ProductHandlers.jl
function list_products(req)
    params = queryparams(req)

    limit = parse(Int, get(params, "limit", "20"))
    name  = get(params, "name", nothing)

    # PormG pipe idiom — chain filters conditionally
    query = appM.Product.objects
    !isnothing(name) && query.filter("name__@icontains" => name)

    return Res.json(query.page(limit).list())
end
```

---

## Typed Scalar Parameters

Any handler argument that is neither a path parameter nor an extractor is bound from the query
string, converted to its declared type:

```julia
# GET /products?q=chair&limit=50
function search_products(req, q::String, limit::Int)
    return Res.json(Dict("q" => q, "limit" => limit))
end
```

### Missing And Invalid Values

- **With a default** — an absent parameter falls back to the default. `limit::Int = 20` binds `20`
  for `GET /products`.
- **Without a default** — an absent parameter is a **`400 Bad Request`**. `GET /products?q=chair`
  against the handler above is rejected, because `limit` was declared required.
- **Present but unparseable** — always a **`400`**, default or not. `?limit=abc` cannot become an
  `Int`.

```
GET /products?q=chair&limit=50   ->  200
GET /products?q=chair            ->  400   (limit is required)
GET /products?q=chair&limit=abc  ->  400   (limit is not an Int)
```

A query string with broken percent-encoding, or with a key or a value that is not valid UTF-8, is a `400` too.

Rejections are logged at `@debug` level with no stack trace — they are client input, not server
faults. If you want the parameter to be genuinely optional, give it a default; declaring it
`Nullable{Int}` alone does not make an unparseable value acceptable (see
[Path Parameters](path_parameters.md)).

### Keyword Parameters

Optional query parameters read naturally as keywords, and they bind exactly like positional ones:
by name, from the path and then the query string, with the same conversions and the same `400`s.

```julia
# GET /products?page=3      ->  page = 3, size = 20
# GET /products             ->  page = 1, size = 20
# GET /products?page=abc    ->  400
function list_products(req; page::Int = 1, size::Int = 20)
    return Res.json(Dict("page" => page, "size" => size))
end

# A keyword without a default is required: GET /orders is a 400.
get_orders(req; customer_id::Int) = Res.json(Dict("customer" => customer_id))
```

`request` and `context` are the exception: they are the keywords Nitro passes itself, never bound
from the query string.

### [Lists](@id query-lists)

A `Vector{T}` takes every value of a repeated key, in the order sent:

```julia
# GET /products?ids=1&ids=20    ->  [1, 20]
# GET /products?ids=1           ->  [1]
# GET /products?ids=1&ids=abc   ->  400
# GET /products                 ->  400, or the default when there is one
by_ids(req, ids::Vector{Int}) = Res.json(ids)
```

Each value is read as a scalar parameter of type `T` would be. No other form is read as a list:

| A client sends | `ids::Vector{Int}` |
|---|---|
| `ids=1&ids=20` | `[1, 20]` |
| `ids=[1,20]` | `400` |
| `ids=1,20` | `400` |
| `ids[]=1&ids[]=20` | the key is `ids[]`, so `ids` was not sent |

For a `Vector{String}`, `tags=a,b` is one tag with a comma in it. In JavaScript, append each value:

```js
const query = new URLSearchParams();
for (const id of ids) query.append("ids", id);
```

An empty list sends no key, so give the parameter a default if a client may send none: a `const`
(`const NO_IDS = Int[]`), or a field of a `Query{T}` struct with `= Int[]`. Either way the handler gets a
list of its own, so `push!` or `filter!` on it changes nothing for other requests. A `Nullable{Vector{Int}}`
field binds `nothing`. Each repeated key counts toward `max_fields`.

For a parameter that is not a `Vector`, and in `getquery(req)`, a repeated key still gives its last value.

### Defaults Are Literals

A default is read when the route is registered, and only when it is a **literal** (`20`, `"asc"`,
`nothing`) or a **`const`**:

```julia
const PAGE_SIZE = 50

list_products(req; page::Int = 1, size::Int = PAGE_SIZE, order::String = "asc") = ...
```

Anything computed — a call, a closure, an `if` — is refused at registration, with a message naming
the route and the parameter. Julia keeps no default values as data, so reading a computed one meant
running it when the route was registered. Write the value, name a `const`, or bind a `Query{T}`
struct whose `@kwdef` field carries the default.

A default that can be changed, such as an array or a `Dict`, is copied for each request that leaves the
parameter out, with everything inside it. A `const` named by a `@kwdef` field is not: `ids::Vector{Int} = NO_IDS`
in a struct gives every request the one array, as it would in any Julia code. Write `= Int[]` or
`= copy(NO_IDS)` there.

---

## Recommended: The `Query{T}` Extractor

For structured handlers, declare a `@kwdef` struct and use `Query{T}`. Nitro automatically
parsed the query string into typed fields. Combined with `PormG`'s pipe idiom, this
creates clean, readable handlers.

```julia
@kwdef struct ProductFilters
    name     :: String = ""  # optional
    category :: String = ""  # optional
    limit    :: Int    = 20  # optional
    skip     :: Int    = 0   # optional
end

# src/Handlers/ProductHandlers.jl
function list_products(req, filters::Query{ProductFilters})
    f = filters.payload

    # PormG: chain filters from struct fields
    query = appM.Product.objects
    !isempty(f.name)     && query.filter("name__@icontains" => f.name)
    !isempty(f.category) && query.filter("category" => f.category)

    return Res.json(query.page(f.limit, f.skip).list())
end
```

Each field binds by its name, under the same rules as a scalar parameter of its type:
`Nullable{Int}`, an `@enum` (by integer value or by name), `UUID`, `Date`. A `Vector{T}` field takes a
repeated key ([Lists](@ref query-lists)). A query key that is not
a field of the struct is ignored. Nitro only ever looks up the struct's own field names, so what a
client sends beyond them costs nothing. A plain struct (no `@kwdef`) works too: an absent field
binds `nothing` if its type admits it, and is otherwise a `400`.

## Validation

Put business rules on the type, with a method of [`validate`](@ref): every extractor that binds
it checks it before the handler runs, and a `false` answers `400`.

```julia
# Limit results to 200 max to avoid expensive queries
Nitro.validate(f::ProductFilters) = f.limit <= 200

function list_products(req, filters::Query{ProductFilters})
    # ... handler logic
end
```

## Combining Path and Query Parameters

Real-world endpoints often use path parameters for the "resource" and query parameters
for the "view" of it.

```julia
# Route: /api/store/<int:store_id>/products?name=chair&limit=50
function store_products(req, store_id::Int, filters::Query{ProductFilters})
    f = filters.payload

    query = appM.Product.objects.filter("store_id" => store_id)
    !isempty(f.name) && query.filter("name__@icontains" => f.name)

    return Res.json(query.page(f.limit).list())
end
```

## API Reference

[`Query`](@ref) and [`getquery`](@ref) are documented in [Requests And Extractors](@ref).
`queryparams` is URIs.jl's `queryparams` re-exported unchanged (HTTP.jl re-exports the same
function); see the URIs.jl documentation.