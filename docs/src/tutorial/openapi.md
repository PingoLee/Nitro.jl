# An OpenAPI Document

`NitroOpenAPI` writes an [OpenAPI 3.1](https://spec.openapis.org/oas/v3.1.0) description of your app from
what you registered: its paths, parameters, bodies, access rules and declared responses. Other tools can then build a client,
a mock server or a reference page from the file.

It is a separate package in Nitro's repository. An app that does not add it pays nothing for it, and
nothing is served: the output is a file.

!!! warning "The file names your app's whole surface"
    Every registered route is in it, with its parameters and the role or guard it asks for, internal and
    admin routes included. Decide who may read it before you publish it or serve it.

## Add the Package

An app made by [`Nitro.newapp`](@ref) already has it, with an `openapi.json` and the test that keeps it
current.

It is in the `lib/NitroOpenAPI` folder of the Nitro repository. It belongs in the project that runs your
tests or scripts, not in the app's own dependencies:

```julia
using Pkg
Pkg.add(url = "https://github.com/PingoLee/Nitro.jl", subdir = "lib/NitroOpenAPI")
```

Take it from the same revision as your Nitro, and move both together. It reads `Nitro.describe`, which grows with Nitro.

## Write the File

```julia
using MyApp, NitroOpenAPI

NitroOpenAPI.write("openapi.json", MyApp.build_app(); title = "Orders", version = "1.2.0")
```

`build_app` stands for the function that builds your `App` and registers its routes. The app does not have to be
served. `NitroOpenAPI.document` takes the same keywords and returns the document as dictionaries, for
anything you want to change before writing it.

What cannot be described is logged as one warning, and `NitroOpenAPI.report(app)` returns the same list:
a `WEBSOCKET` route, a wildcard path, a type with no schema, or a handler that receives the request and
may read a body on its own. A schema that accepts any value stands in for a type Nitro cannot describe.

**A `POST`, `PUT` or `PATCH` that reads no body** is in that list while its handler receives the request, because Nitro
does not read your code. There are two ways to answer:

- leave the request argument unnamed, when the handler does not use it: `cancel(::Request, id::Int) = …`;
- name the route in `no_body`, when the handler needs the request for the user or the session:

```julia
path("/orders/<int:id>/cancel", cancel_order; method = "POST", name = "order-cancel")

@test isempty(NitroOpenAPI.report(app; no_body = ["order-cancel"]))
```

Pass the same `no_body` to `write`. A route you do not name stays in the list, and a name whose route binds a body is an
error. When the handler does read a body, describe it with [`operations`](@ref openapi-operations), which answers the line too.

**A `GET` or `DELETE` whose handler receives the request is not in that list**, although it may read a parameter with
`getquery(req)`, which the document then does not show. Most such handlers want the request for the user or the session.
This finds them all:

```julia
[(r.method, r.pattern) for r in Nitro.describe(app) if r.body === :unknown]
```

Bind the parameter in the handler's signature, and it is described: `list_orders(req, page::Int = 1)`.

## Keep It Current

Commit the file, and let a test fail when it is stale:

```julia
@testset "openapi.json is current" begin
    fresh = NitroOpenAPI.write(tempname(), MyApp.build_app(); title = "Orders", version = "1.2.0")
    lf(path) = replace(read(path, String), "\r\n" => "\n")      # Git on Windows may check out CRLF
    @test lf("openapi.json") == lf(fresh)
end
```

The same app always gives the same bytes. The test that `Nitro.newapp` writes also replaces the file when you ask:
`WRITE_OPENAPI=1 julia --project -e 'using Pkg; Pkg.test()'`. When the test fails, write the file again and read the diff: it
shows what changed for your clients.

## Say What a Route Answers

A handler returns a finished response, so its type says nothing, and Nitro does not guess. Declare the
JSON on the route, with the type the handler gives to `Res.json`:

```julia
path("/orders/<int:id>", show_order; name = "order-detail", returns = (200 => Order, 404 => Problem))
path("/orders", create_order; method = "POST", returns = 201 => Order)
path("/orders/<int:id>", delete_order; method = "DELETE", returns = 204 => Nothing)
```

A type alone means `200`, and `Nothing` means no body. **Nitro does not check the declaration while
serving**: it is what you say, so test it.

What is written is not what is accepted, so a struct can have two schemas, `Order` for a request and
`Order-response`. In a response:

- a field with a default is **required**: `Res.json` writes every field;
- a field that admits `nothing` or `missing` is required and can be `null`;
- a type that asks JSON.jl to leave out empty values (`JSON.omit_null`, `JSON.omit_empty`) has optional fields;
- a type with its own JSON code, as a `StructUtils.lower` method, has the schema that accepts anything, and
  a line in the report: Nitro cannot know what that code writes.

When both are equal, one schema serves both.

**Test the declaration.** `NitroOpenAPI.response_mismatches` compares a real response with what its route
declares, by the same schema, and returns the differences:

```julia
@testset "order-detail answers what it declares" begin
    resp = internalrequest(app, Request("GET", "/orders/7"))
    @test NitroOpenAPI.response_mismatches(app, "order-detail", resp) == []
end
```

It reports a status that is not declared, a content type other than JSON, a missing field, a field that is not
declared and a value of another type. Its sentences name the field and the expected type, never the value, so
a failing test does not print private data. It is for tests: nothing calls it while serving.

**Your errors.** `error_body = Problem` describes the `default` response of every operation with your
app's error type. Without it, `default` says "Not described.": Nitro's own refusals do not all have the same body.

**A whole answer of another kind**, such as a file, goes in `responses`, by route name. For a status both have, it
replaces what `returns` gave. To keep that and add to it, use `operations`, below.

```julia
NitroOpenAPI.write("openapi.json", app; title = "Orders", version = "1.2.0", error_body = Problem,
    responses = Dict("invoice" => Dict("200" => Dict(
        "description" => "The invoice", "content" => Dict("application/pdf" => Dict())))))
```

## [Add to an Operation](@id openapi-operations)

`operations` adds what Nitro cannot know to one operation, by route name, and keeps what was derived: a tag, a
deprecated address, an example, what an error means. Each value has the form of an OpenAPI
[Operation Object](https://spec.openapis.org/oas/v3.1.0#operation-object):

```julia
NitroOpenAPI.write("openapi.json", app; title = "Orders", version = "1.2.0", operations = Dict(
    "order-create" => Dict(
        "tags" => ["orders"],
        "responses" => Dict("409" => Dict("description" => "The id is already taken."))),
    "order-create-old" => Dict("deprecated" => true),
    "order-upload" => Dict("requestBody" => Dict("content" => Dict("multipart/form-data" => Dict(
        "encoding" => Dict("file" => Dict("contentType" => "text/csv"))))))))
```

Here the `409` keeps the schema that `returns` gave it, and the upload keeps its fields. The rules:

- **A dictionary is merged into a dictionary**, key by key, at any depth.
- **`parameters` are matched by `in` and `name`.** A match is merged into the derived one, and any other is added. This
  is how to describe what a handler reads with `getquery(req)`.
- **`description` takes the place of the docstring's text.** The access rules and the size limit still follow it, since
  they come from the route and not from the text.
- **Anything else replaces what was derived**, any other list included: `tags`, `security`, a schema's `required`.
  Nothing can be removed: a `nothing` is written as `null`.

It is applied last, after `responses`. Nitro does not check the content. A name that no route has is an error, and a name
that several methods share applies to each.

## What to Add Yourself

**The auth cookie's name.** [`Nitro.describe`](@ref Nitro.Core.Describe.describe) does not reveal it. Pass
`cookie_name = "auth_token"` to have `CookieAuthMiddleware` described as security. A bearer token needs
nothing.

**Text.** A handler's docstring becomes the operation's summary and description. A field's docstring becomes
the description of its property, in requests and responses, or of its parameter when the struct is bound by
`Query{T}`, `Header{T}` or `Path{T}`. Julia records it only when the struct has a docstring too:

```julia
"An order, as the shop sees it."
struct Order
    "Pieces, never zero."
    count::Int
end
```

**The size and the type of an upload.** A route's own `max_body_bytes` is a sentence in its description. The limit given
to `serve` is not in the document. There is no `413` response either, because what a client gets over the limit depends on
the route: Nitro's plain text, or your `error_response` on a `stream_body` route. Which files you accept is yours to say,
as in the example above.

**The base URL.** `servers = ["https://api.example.com/v1"]`, with any prefix a proxy or `serve(prefix = …)`
adds, which the routes do not have.

## What the Schemas Promise

In a request, a value that matches a schema binds to your type. Nitro accepts more than the schema says: the text `"5"`
also binds an `Int` field in a JSON body. In a response, every value `Res.json` writes for the declared type
matches, for dates in the years 0 to 9999. Five rules may surprise you:

- A `@kwdef` default makes a field optional, except where the struct is inside a plain `struct`. There
  [every field is required](@ref "Defaults of nested structs"), and the struct has a second schema, named with
  `-nested`.
- A `Vector` in the query string or a form is an array, sent as [one key per value](@ref query-lists). An empty array
  sends no key, so a required one has `minItems: 1`.
- A `DateTime` is a string with a pattern, not the `date-time` format. That format requires an offset, which `DateTime`
  refuses.
- A `Set` is an array without `uniqueItems`: a body that repeats a value binds, and the set keeps it once.
- A `validate` method of yours is not in the schema.

A union in a JSON body is `anyOf` its members when Nitro binds a value of each one: `Union{Int, String}`, or
`Union{Bool, Date, Nothing}`. Any other union is described as accepting any value, and `report` lists it: two types
read from a string (`Union{Date, UUID}`), most mixes of number types (`Union{Bool, Int32}`), and a struct or a container
beside another type.
