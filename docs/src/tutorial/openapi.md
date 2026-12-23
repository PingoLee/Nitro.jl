# An OpenAPI Document

`NitroOpenAPI` writes an [OpenAPI 3.1](https://spec.openapis.org/oas/v3.1.0) description of your app from
what you registered: its paths, parameters, bodies and access rules. Other tools can then build a client,
a mock server or a reference page from the file.

It is a separate package in Nitro's repository. An app that does not add it pays nothing for it, and
nothing is served: the output is a file.

!!! warning "The file names your app's whole surface"
    Every registered route is in it, with its parameters and the role or guard it asks for, internal and
    admin routes included. Decide who may read it before you publish it or serve it.

## Add the Package

It is in the `lib/NitroOpenAPI` folder of the Nitro repository. It belongs in the project that runs your
tests or scripts, not in the app's own dependencies:

```julia
using Pkg
Pkg.add(url = "https://github.com/PingoLee/Nitro.jl", subdir = "lib/NitroOpenAPI")
```

Take it from the same revision as your Nitro. It reads `Nitro.describe`, which grows with Nitro.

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

## Keep It Current

Commit the file, and let a test fail when it is stale:

```julia
@testset "openapi.json is current" begin
    fresh = NitroOpenAPI.write(tempname(), MyApp.build_app(); title = "Orders", version = "1.2.0")
    lf(path) = replace(read(path, String), "\r\n" => "\n")      # Git on Windows may check out CRLF
    @test lf("openapi.json") == lf(fresh)
end
```

The same app always gives the same bytes. When the test fails, write the file again and read the diff: it
shows what changed for your clients.

## What to Add Yourself

**Responses.** Nitro does not know what a handler returns, and does not guess. Each operation has one
generic `default` response. Add yours by route name:

```julia
NitroOpenAPI.write("openapi.json", app; title = "Orders", version = "1.2.0",
    responses = Dict("order-detail" => Dict(
        "200" => Dict("description" => "The order"),
        "404" => Dict("description" => "No such order"))))
```

**The auth cookie's name.** [`Nitro.describe`](@ref Nitro.Core.Describe.describe) does not reveal it. Pass
`cookie_name = "auth_token"` to have `CookieAuthMiddleware` described as security. A bearer token needs
nothing.

**Text.** A handler's docstring becomes the operation's summary and description. The docstrings of a struct's
fields are not used, since only Julia's internals can read them.

**The base URL.** `servers = ["https://api.example.com/v1"]`, with any prefix a proxy or `serve(prefix = …)`
adds, which the routes do not have.

## What the Schemas Promise

A value that matches a schema binds to your type. Nitro accepts more than the schema says: the text `"5"`
also binds an `Int` field in a JSON body. Three rules may surprise you:

- A `@kwdef` default makes a field optional in the body's own struct, and not inside a `Vector`, a `Dict` or a
  `Union`. Such a struct has a second schema, named with `-nested`.
- A `DateTime` is a string with a pattern, not the `date-time` format. That format requires an offset, which `DateTime`
  refuses.
- A `validate` method of yours is not in the schema.
