# Request Body

A request body is data sent by the client to your API — usually JSON or a form.
Used when inputs are too complex or large for a URL.

Nitro.jl offers two layers of body access:
1. **Low-level** — `getjson(req)` / `getform(req)` on `Request` (simple, flexible)
2. **Extractors** — `Json{T}`, `Form{T}`, `JsonFragment{T}`, `Body{T}` (typed, validated, recommended)

---

## Low-level: `getjson(req)` and `getform(req)`

Nitro provides exported body accessors that take the request. This is the simplest approach
when you need to inspect the raw payload before deciding what to do.

```julia
# src/Handlers/ProductHandlers.jl
module ProductHandlers

using Nitro
using PormG
import ..appM  # your app's model module

export get_product

function get_product(req::Request)
    payload = getjson(req)  # Dict{String, Any}, or nothing (no JSON Content-Type, empty, malformed)
    if !(payload isa AbstractDict)
        return Res.json(Dict("error" => "Invalid JSON payload"), status=400)
    end

    sku = get(payload, "sku", nothing)
    isnothing(sku) && return Res.json(Dict("error" => "sku is required"), status=400)

    # PormG lookup using the pipe idiom
    product = appM.Product.objects.filter("sku" => sku)

    return Res.json(first(list(product)))
end

end # module
```

---

## Recommended: The `Json{T}` Extractor

For typed handlers, declare a `@kwdef` struct and use `Json{T}`. Nitro automatically
constructs the struct with the JSON payload. A field the body leaves out takes its declared
default, so `{"name": "lamp"}` binds `category = ""` and `limit = 20`. A field with no default is
required, and a body without it is a `400`, unless its type admits `nothing`
(`Union{String, Nothing}`), in which case it binds `nothing`. This is ideal when combined with `PormG` filters.

The request must say it carries JSON: `Content-Type: application/json`, or an `application/*+json`
type. Anything else — `text/plain`, a form type, or no `Content-Type` at all — is a
`415 Unsupported Media Type`, and `getjson(req)` returns `nothing` for such a body. Those are the
types a cross-site page can send without a CORS preflight, so reading JSON from them regardless
would accept a forged request as readily as your own client's. `fetch` with a JSON body, axios and
most HTTP clients send the header already; hand-built test requests are the usual place it is
missing.

```julia
using Nitro
using PormG

@kwdef struct ProductSearch
    name     :: String           = ""
    category :: String           = ""
    limit    :: Int              = 20
end

function search_products(req, payload::Json{ProductSearch})
    q = payload.payload

    # PormG: build a query with the pipe idiom, chain filters dynamically
    query = appM.Product.objects

    !isempty(q.name)     && query.filter("name__@icontains" => q.name)
    !isempty(q.category) && query.filter("category" => q.category)

    return Res.json(query.page(q.limit).list())
end
```

### Defaults of nested structs

The defaults of a `@kwdef` struct also apply when it is a field of another `@kwdef` struct, or is inside a
`Vector`, a `Dict` or a `Union` with `Nothing` or `Missing`, at any depth:

```julia
@kwdef struct OrderItem
    sku   :: String
    count :: Int = 1
end

@kwdef struct NewOrder
    items :: Vector{OrderItem}
    gift  :: Union{OrderItem, Nothing} = nothing
end

# {"items": [{"sku": "lamp"}, {"sku": "bulb", "count": 4}]} binds, with `count = 1` in the first item
create_order(req, order::Json{NewOrder}) = Res.json(order.payload)
```

They do not apply inside a plain `struct`, which needs every field in the body, its own and those of the structs
in it. Declare the outer type with `@kwdef` too.

### Finding out why a body was refused

The client gets a fixed `400`. The reason is in the server's log, at the debug level: start the server with
`JULIA_DEBUG=Nitro` to see it.

```text
┌ Debug: Request rejected (400 Bad Request)
│   message = "Missing required field 'sku'"
└   detail = "items[2].sku is missing"
```

`detail` names the first field that is missing or does not convert, for `Json{T}`, `JsonFragment{T}`, `Query{T}`
and `Form{T}`. List positions count from 1, and the key of a `Dict` is written `[*]`. The record never holds a
value or a key the client sent. It has no `detail` when no single field explains the refusal, such as JSON that
does not parse.

### Validation

Put the check on the type: add a method of [`validate`](@ref) that returns a `Bool`. Every
extractor that binds that type runs it after binding, and a `false` result automatically produces
a `400 Bad Request`.

A validator that *throws*, or returns anything other than a `Bool`, is a bug in the server rather
than a rejection, so it is a `500` with the fixed body. Its exception is dropped and replaced by one
naming the parameter, the type and the validator. The validator was handed the submitted value, and
the likeliest accident, a `MethodError` such as `q.limit > "3"`, prints its arguments, so logging it
would write the value to the server log. Throwing a `ValidationError` yourself is still a `400` with
your message.

```julia
# At least one search field must be provided
Nitro.validate(q::ProductSearch) = !isempty(q.name) || !isempty(q.category)

function search_products(req, payload::Json{ProductSearch})
    # ... handler logic
end
```

A route that needs a **stricter** check for the same payload declares a wrapper type with a
`validate` of its own, rather than attaching a second validator to the route:

```julia
@kwdef struct BulkSearch
    name     :: String = ""
    category :: String = ""
    limit    :: Int    = 20
end
Nitro.validate(q::BulkSearch) = !isempty(q.category) && q.limit <= 500

function bulk_search(req, payload::Json{BulkSearch})
    # ... handler logic
end
```

The extractor is declared by its type, never by a parameter default: a default that builds one
(`payload = Json(ProductSearch)`) is refused when the route is registered, and the message gives
the typed spelling. No extractor constructor takes a validator (`Json(T, f)` and `Json{T}(f)` were
removed): the check is `Nitro.validate(::T)`, as above, or a wrapper type with a `validate` of its
own.

### Members your type does not declare

`Json{T}` reads only the members `T` declares. Any other member in the body is skipped, so it costs
almost nothing to parse. The skip still checks the member's numbers, `true`/`false`/`null`,
brackets and commas, control characters and string escapes, and nesting depth is checked across
the whole body. So an invalid escape, like any other error above, is a `400` whichever extractor
reads the body: `Json{T}`, `JsonFragment{T}`, or `getjson(req)`, which returns `nothing` for it.

---

## The `Form{T}` Extractor

For `application/x-www-form-urlencoded` bodies, use `Form{T}` the same way:

```julia
@kwdef struct LoginForm
    username :: String
    password :: String
end

function login(req, form::Form{LoginForm})
    f = form.payload
    return authenticate(f.username, f.password)
end
```

The request must be `application/x-www-form-urlencoded`, or carry no `Content-Type` at all. A body
that declares any other type — `text/plain`, XML, JSON, multipart — is a `415`, and `getform(req)`
returns an empty `Dict` for it, so its `key=value` pieces never reach `getform` or `payload(req)`
either. The untyped case stays readable for hand-built `Request`s and clients that send no type.

A broken form is a `400`, never an empty one: malformed percent-encoding (`note=100%`, which a client
must send as `note=100%25`), or a key or value that is not valid UTF-8. `getform(req)`,
`formdata(req)` and `payload(req)` throw the same `ValidationError`, so a handler cannot mistake a
broken form for one that was left blank.

A `Vector{T}` field takes every value of a repeated key, `ids=1&ids=20`, as an HTML form sends a
`<select multiple>` or a group of checkboxes. The rules are the query string's
([Lists](@ref query-lists)); JSON text in a field (`ids=[1,20]`) is a `400`.

---

## The `Body{T}` Extractor

`Body{T}` binds the raw body text as one value, with no decoding: `Body{String}` is the text
verbatim, and `Body{Int}`, `Body{Float64}`, `Body{Bool}`, an `@enum` or a `Date` are parsed from it.
Any concrete type with a `Base.parse(::Type{T}, ::String)` method qualifies. The `Content-Type` is not
checked, because nothing is decoded.

A struct or container — `Body{Transfer}`, `Body{Vector{Int}}`, `Body{Dict{String,Any}}` — is refused
when the route is declared. It could only be bound by parsing the body as JSON whatever its
`Content-Type`, which would accept a cross-site `text/plain` request exactly as it accepts your own
client. Declare it `Json{T}` instead.

The text must be valid UTF-8, or the request is a `400` ([below](@ref body-utf8)).

---

## The `JsonFragment{T}` Extractor

When your JSON body contains multiple top-level keys and you want to split them into
separate typed structs, use `JsonFragment{T}`.

```julia
# POST body: {"origin": {"lat": -1.0, "lon": -2.0}, "destination": {"lat": 3.0, "lon": 4.0}}

@kwdef struct Coords
    lat :: Float64
    lon :: Float64
end

function route_trip(req, origin::JsonFragment{Coords}, destination::JsonFragment{Coords})
    o, d = origin.payload, destination.payload
    return Res.json(Dict("from" => (o.lat, o.lon), "to" => (d.lat, d.lon)))
end
```

A key that holds a JSON array binds a list, a set or a tuple: `stops::JsonFragment{Vector{Coords}}` reads
`{"stops": [{"lat": 1.0, "lon": 2.0}]}`. Any other type, such as a number or a `Union`, is always a `400` here. Make it
a field of a struct and bind the body with `Json{T}`.

---

## When Binding Fails

A body Nitro cannot bind is **client input**, not a server fault: it becomes a `400 Bad Request`
with a fixed body, never a `500` and never a logged backtrace. A body of the wrong media type — JSON
for a `Json{T}` parameter sent without a JSON `Content-Type`, a non-form type sent to a `Form{T}`,
a non-multipart request to a `MultipartForm{T}`, or a `ProtoBuffer{T}` sent without a protobuf type — is a
`415 Unsupported Media Type` instead, raised as an `UnsupportedMediaTypeError` and treated the same way.

A `ProtoBuffer{T}` parameter accepts these types, in any letter case and with any parameters after them:

- `application/protobuf`, `application/x-protobuf` and `application/vnd.google.protobuf`
- `application/octet-stream`, which `protobuf(content, url)` sends
- any `application/*+proto` or `application/*+protobuf`

A request with no `Content-Type` is a `415` too. `protobuf(req, T)`, called in a handler, reads the body whatever
its type.

To answer these in your application's own shape, do not catch them in every handler: pass
`App(error_response = f)` once ([Your own error bodies](@ref)). For a refusal of your own, found after
the body was bound, throw an [`ApiError`](@ref):

```julia
function rename_product(req::Request, id::Int, body::Json{Rename})
    taken(body.payload.name) && throw(ApiError(409, "that name is taken"))
    return Res.json(rename!(id, body.payload.name))
end
```

The `ValidationError` behind it names the parameter and its type and **never the submitted value**,
so it is safe to log. When a validator rejected the value, the message names it by module
(`MyApp.validate`), never by the file it is defined in, so returning `.msg` to a client does not
publish the server's directory layout. The exception that actually failed — a JSON parse error, say — is kept on
`.cause`, and that one *does* quote the payload. Every path Nitro renders it through masks it down
to the cause's *type*:

```julia
sprint(showerror, err)                             # parameter and type only — safe
repr(err)                                          # the cause's type, not its value — safe
JSON.json(err)                                     # {"msg":"…","cause":"ArgumentError"} — safe
sprint(io -> showerror(io, err; cause = true))     # ...plus the cause — a REPL, not a log
```

So `@error "rejected" exception = err` stays value-free whatever logger you use, and returning the
error from a handler — `Res.json(Dict("error" => err))` — cannot put the submitted body back on the
wire. If you reach for the opt-in while debugging, treat what comes back as the request body
itself: do not log it, do not put it in a response, do not paste it into a bug report.

!!! warning
    The masking covers display and JSON, not reflection. `err.cause`, `dump`, and serializers other
    than JSON still reach the wrapped exception.

### [Text is valid UTF-8](@id body-utf8)

A `String` or `Char` that Nitro binds from a body is valid UTF-8. A body that would give anything else
is refused, whichever reader takes it:

| Body | Refused | Answer |
|---|---|---|
| JSON | bytes that are not UTF-8, and a surrogate escape without its pair (`"\ud800"`), in any key or value | `400` from `Json{T}`, `JsonFragment{T}` and `json(req, T)`; `getjson(req)` and `json(req)` return `nothing` |
| a multipart text field | bytes that are not UTF-8, or a part that declares another `charset` | `400` |
| `Body{T}` | bytes that are not UTF-8 | `400` |
| a protobuf `string` | bytes that are not UTF-8 | `400` from `ProtoBuffer{T}` |
| a JWT header or claim | as JSON | `401` |

A client that sends Latin-1 has to convert it first: Nitro does not guess. A multipart text part with
`Content-Type: text/plain; charset=iso-8859-1` is refused even when its bytes happen to be ASCII;
`utf-8` and `us-ascii` are accepted. A valid pair of escapes, `"\ud83d\ude00"`, is one character, as
always.

`text(req)` and `binary(req)` still give the body as it was sent, an uploaded file's bytes are never
checked, and [`Nitro.MultipartReader`](@ref) hands over raw bytes: decode or check them yourself.

### Rows of a matrix

A `Matrix{T}`, or an array of more dimensions, binds from nested JSON arrays, and every row must have the same
length: `[[1,2],[3]]` is a `400`. Each inner JSON array becomes a **column** in Julia, so `[[1,2],[3,4]]` binds
`[1 3; 2 4]`. For rows of different lengths, declare a list of lists, `Vector{Vector{T}}`.

### Nesting depth

JSON nested deeper than **512** arrays or objects is treated as malformed JSON, and rejected
before it is parsed. The parser recurses once per level, so without that bound a few kilobytes of
`[[[[…` would exhaust the stack of the task serving the request. The limit is fixed, and real
payloads sit far below it.

Every path gives a too-deep document the same answer it gives any other malformed one:

| Path | Too-deep JSON |
|---|---|
| `getjson(req)`, `json(req)` | `nothing` |
| `json(req, T)` | throws `ArgumentError` |
| `Json{T}`, `JsonFragment{T}` | `400 Bad Request` |
| a path or query parameter parsed as JSON | `400 Bad Request` |
| a JWT segment in `BearerAuth` / `CookieAuthMiddleware` | `401` |

### Number of keys

A JSON document may hold at most **10,000** object keys, counted over the whole document: a list of
200 records with 6 fields each holds 1,200. A body over the cap is a `400`, refused before it is
parsed, because a client that picks its own keys can pick ones that make the parse slow. Raise it for
an endpoint that takes larger documents, or pass `0` for no cap:

```julia
serve(app; max_json_fields = 50_000)
```

The refusal is logged at `@debug`, and the message names the setting. Query strings, forms and
multipart bodies have a cap of their own, `serve(max_fields = 1000)`.

## [Reading the body after the middleware: `stream_body`](@id stream-body)

By default the server reads the whole body into memory before any middleware runs. For a large upload
that costs the file's size in memory, and a client that has not logged in can make the server hold it.
A route can ask for the other order:

```julia
path("/api/imports", ImportHandlers.submit_import;
     method = "POST", stream_body = true, max_body_bytes = 2 * 1024^3,
     middleware = [auth, GuardMiddleware(login_required())])
```

On such a route:

- **The middleware runs first.** A request that a guard refuses is answered with its body unread, and
  its connection is closed. A client that sent `Expect: 100-continue` never sends the body. One that
  did not, a browser among them, may still be sending a large body when the connection closes, and see
  a connection error in place of the `401`: check the login with a small request before a large upload.
- **The body is read when something first asks for it**: [`multipart`](@ref), `getfiles`, `getpost`, a
  `Files{…}` or a `MultipartForm{T}` parameter. It is parsed once per request.
- **A file over 1 MiB goes to disk.** Smaller files and text fields stay in memory, up to 8 MiB for the
  whole request, of which files take at most 6. Past that every file goes to disk, and a text field
  over the 8 MiB is a `413`. Read a file with `open(f)` or `read(f)`, or keep it with `mv(f, dest)`;
  `f.data` throws for one on disk.
- **A file lasts as long as its request.** Nitro removes it once the response is written, whatever the
  outcome. `mv` the ones you keep, before you hand them to a background task.

[File Uploads](@ref) has the complete example. [Deployment](@ref stream-body-disk) says what to plan
for on disk.

**Only `multipart/form-data` is read this way.** `text`, `json`, `binary` and `formdata` throw an error
that names `stream_body`, and so does declaring the route with `Json{T}`, `JsonFragment{T}`, `Form{T}`
or `Body{T}`. The field `req.body` is not set on such a request: reading it throws an `UndefRefError`.
`payload(req)` answers a JSON or urlencoded body with a `415`.

**Errors while the body is read** are the client's, and reach
[`error_response`](@ref "Your own error bodies") with a `kind` of their own: `:body_too_large` (`413`),
`:body_timeout` (`408`) and `:body_incomplete` (`400`, the client left or its framing is malformed). A
declared length over the cap is still refused before any middleware. Do not catch these errors to go
on: the rest of the body cannot be read, and each later call throws the same error.

A handler that wants no file at all, because it hashes, decompresses or stores the upload as it
arrives, reads the parts one by one with [`Nitro.MultipartReader`](@ref) instead. What it reads is
provisional until its loop has ended.

Three more differences:

- `serve(read_timeout = …)` is one deadline for the whole body, counted from the first read. Size it for
  the largest upload over your slowest client's connection.
- [`cancel_reason`](@ref)`(req)` cannot see a client that left while bytes of its body are still
  unread. The read itself reports it.
- `CSRFMiddleware` takes the token from its header only, never from a form field.

`path` refuses the option on a `WEBSOCKET` route.

---

## API Reference

[`Json`](@ref), [`Form`](@ref), [`JsonFragment`](@ref), [`Body`](@ref), [`validate`](@ref) and
[`ValidationError`](@ref) are documented with the other extractors in
[Requests And Extractors](@ref).
