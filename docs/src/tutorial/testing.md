# Testing

A Nitro app is tested in the same process, without a server: a handler is a function you can call,
and [`internalrequest`](@ref Nitro.internalrequest) runs a request through the app's routes and hands
you the response. This page builds one small app and tests it at each level:

| Level | Runs | Use it for |
|---|---|---|
| [A handler alone](@ref) | the handler | what the handler does with its input |
| [A route in process](@ref) | routing, extractors, route and group middleware, guards | what a client gets |
| [The route-guard table](@ref) | the same, for every protected route | who may call what |
| [When a real socket is worth it](@ref) | the whole server | what only the network shows |

The app under test, in one file here; in a project it is split as in
[Bigger Applications](bigger_applications.md):

```julia
using Nitro, Nitro.Auth

struct AppConfig
    max_quantity::Int
end

struct NewOrder
    item::String
    quantity::Int
end

function show_order(req::Request, id::Int)
    return Res.json(Dict("id" => id, "owner" => getuser(req)["sub"]))
end

function create_order(req::Request, body::Json{NewOrder})
    order = body.payload
    order.quantity > getcontext(req, AppConfig).max_quantity &&
        return Res.json(Dict("message" => "too many"); status = 422)
    return Res.json(Dict("item" => order.item); status = 201)
end

delete_order(req::Request, id::Int) = Res.status(204)

function export_orders(req::Request)
    return Res.stream(req; headers = ["Content-Type" => "text/plain"]) do body
        foreach(i -> write(body, "order $i\n"), 1:3)
    end
end

function register!(app::App, jwt_secret)
    auth = BearerAuth(jwt_validator(jwt_secret))
    urlpatterns(app, "/api/orders",
        path("/<int:id>", show_order; method = "GET", middleware = [auth]),
        path("/", create_order; method = "POST", middleware = [auth]),
        path("/export", export_orders; method = "GET"),
        path("/<int:id>", delete_order; method = "DELETE",
             middleware = [auth, GuardMiddleware(role_required("admin"))]),
    )
    return app
end
```

`register!` takes the `App`, so each test can build one of its own and nothing leaks from one test
to the next.

## A handler alone

[`Nitro.test_request`](@ref Nitro.Core.test_request) builds the request the app's pipeline would hand
the handler. Nothing else runs: no middleware, no guard, no routing. Path parameters are therefore
arguments you pass, and so is an extractor's value:

```julia
using Test

const TEST_SECRET = "a-secret-used-only-by-the-tests!"
app = register!(App(), TEST_SECRET)

@testset "handlers" begin
    req = Nitro.test_request(app, "GET", "/api/orders/7"; user = Dict("sub" => "ana"))
    @test Nitro.json(show_order(req, 7))["owner"] == "ana"

    req = Nitro.test_request(app, "POST", "/api/orders/"; context = AppConfig(10))
    resp = create_order(req, Json(NewOrder("widget", 11)))
    @test resp.status == 422
end
```

`user` is what [`getuser`](@ref) returns, and nothing verifies it. `context` is what
[`getcontext`](@ref) returns, for this request only.

## A route in process

`internalrequest(app, req)` runs the request as the server would after reading it: the route is
matched, extractors bind, and the route's and its group's middleware and guards run. The limits of the
read itself do not apply: a body over `max_body_bytes`, the server's or a route's, is not refused here,
and a [`stream_body`](@ref stream-body) route gets the body it was built with, in memory: no file goes to disk. Build the request
with `Request(method, target, headers, body)`:

```julia
bearer(claims) = ["Authorization" => "Bearer " * encode_jwt(claims, TEST_SECRET; expires_in = 60)]
const JSON_TYPE = "Content-Type" => "application/json"

@testset "orders" begin
    ana = bearer(Dict("sub" => "ana"))
    resp = internalrequest(app, Request("GET", "/api/orders/7", ana))
    @test resp.status == 200

    post(body) = internalrequest(app, Request("POST", "/api/orders/", [ana; JSON_TYPE], body);
                                 context = AppConfig(10))
    @test post("""{"item":"widget","quantity":2}""").status == 201
    @test post("""{"item":"widget"}""").status == 400          # `quantity` is missing
end
```

### Global middleware

`internalrequest` does **not** run the list you give to `serve(middleware = …)`; it runs the one you
pass to it. Build that list in one function and use it for both, so a test meets the stack that is
served:

```julia
global_middleware(store) = (SessionMiddleware(store = store), Cors(allowed_origins = ["https://shop.example"]))

# main():  serve(app; middleware = global_middleware(store))
request(app, req) = internalrequest(app, req; middleware = global_middleware(MemoryStore()))

@testset "a browser origin is answered with CORS headers" begin
    headers = [bearer(Dict("sub" => "ana")); "Origin" => "https://shop.example"]
    resp = request(app, Request("GET", "/api/orders/7", headers))
    @test Nitro.header(resp, "Access-Control-Allow-Origin") == "https://shop.example"
end
```

### Logging in

A session needs its cookie on the next request, and `internalrequest` keeps none. A dictionary is enough of a cookie
jar: send what it holds, and store what the response sets.

```julia
login(req::Request) = (getsession(req)["user_id"] = 7; Res.status(204))
token(req::Request) = Res.json(Dict("token" => csrf_token!(req)))
rename(req::Request) = Res.json(Dict("user" => getsession(req)["user_id"]))

shop = App()
urlpatterns(shop, "",
    path("/csrf", token; method = "GET"),
    path("/login", login; method = "POST"),
    path("/name", rename; method = "POST", middleware = [GuardMiddleware(login_required())]),
)

# Build the stack once: the sessions live in its store.
const STACK = (SessionMiddleware(store = MemoryStore()), CSRFMiddleware("a-csrf-secret-of-32-bytes-or-more"))

function send!(jar, method, target; headers = Pair{String,String}[])
    isempty(jar) || (headers = [headers; "Cookie" => join(("$k=$v" for (k, v) in jar), "; ")])
    resp = internalrequest(shop, Request(method, target, headers); middleware = STACK)
    for (name, value) in resp.headers
        lowercase(name) == "set-cookie" || continue
        key, content = split(first(split(value, ';')), '='; limit = 2)
        isempty(content) ? delete!(jar, key) : (jar[key] = content)
    end
    return resp
end

csrf(jar) = ["X-CSRF-Token" => Nitro.json(send!(jar, "GET", "/csrf"))["token"]]

@testset "a login, and a request made with it" begin
    jar = Dict{String,String}()
    @test send!(jar, "POST", "/login").status == 403                         # no token
    @test send!(jar, "POST", "/login"; headers = csrf(jar)).status == 204
    @test send!(jar, "POST", "/name"; headers = csrf(jar)).status == 200     # a login retires the token: ask again
    @test send!(Dict{String,String}(), "POST", "/name").status == 403        # another visitor
end
```

The jar ignores a cookie's attributes, `Secure` and `Path` among them. What a browser does with those needs a browser.

### Rate limits

[`RateLimiter`](@ref) counts an `internalrequest` like any other request, and every test has the same client address.
A suite that logs in more often than the limit allows gets a `429` from its own tests. Build the app, and the limiter
with it, anew in each test set, or take the limit from the configuration and raise it for the suite. Keep one test that
expects the `429`.

### When the handler throws

An exception becomes the response a client would get, a logged `500`. Pass `catch_errors = false` to
see the exception itself, with its backtrace:

```julia
@testset "a route that reads the config needs one" begin
    req() = Request("POST", "/api/orders/", [bearer(Dict("sub" => "ana")); JSON_TYPE],
                    """{"item":"widget","quantity":2}""")
    @test_throws Exception internalrequest(app, req(); catch_errors = false)   # no `context` given
end
```

Use it to find out why a test got a `500`, or to assert on the exception's type.

An [`ApiError`](@ref) is an answer the handler chose, so test it as one: its status, its body and its
headers, through `internalrequest`. With `App(error_response = …)` the body is the app's own.

```julia
function pay_order(req::Request, id::Int)
    id == 7 && throw(ApiError(409, "already paid"; headers = ["X-Order" => string(id)]))
    return Res.status(204)
end

@testset "paying twice is a conflict" begin
    app = App()
    urlpatterns(app, "", path("/orders/<int:id>/pay", pay_order; method = "POST"))
    resp = internalrequest(app, Request("POST", "/orders/7/pay"))
    @test resp.status == 409
    @test Nitro.json(resp)["message"] == "already paid"
    @test Nitro.header(resp, "X-Order") == "7"
    @test_throws ApiError pay_order(Request("POST", "/orders/7/pay"), 7)      # the handler alone
end
```

## Reading a response

`resp.status` is the status, `Nitro.header(resp, name)` a header (`""` when absent), and
`Nitro.text(resp)` and `Nitro.json(resp)` read a body that is in memory, as often as you like.

A streamed body (`Res.stream`, `Res.sse`, a large `Res.file`) is not in memory. The server would read
it and close it; in a test that is your job. [`Nitro.body_read!`](@ref) fills a buffer and returns the
number of bytes, `0` at the end:

```julia
function read_body(resp)
    out, buffer = IOBuffer(), Vector{UInt8}(undef, 8192)
    while (n = Nitro.body_read!(resp.body, buffer)) > 0
        write(out, view(buffer, 1:n))
    end
    return String(take!(out))
end

close_body(resp) = Nitro.body_close!(resp.body)       # for a body you do not read

@testset "the export streams every order" begin
    resp = internalrequest(app, Request("GET", "/api/orders/export"))
    @test read_body(resp) == "order 1\norder 2\norder 3\n"
end
```

## The route-guard table

A guard that is missing from one route is easy to write and hard to see. List each protected route
once, with what each kind of caller must get, and loop over the list:

```julia
const CALLERS = (
    anonymous = Pair{String,String}[],
    user      = bearer(Dict("sub" => "ana")),
    admin     = bearer(Dict("sub" => "root", "role" => "admin")),
)

const GUARDS = [
    # method    target              anonymous  user  admin
    ("GET",    "/api/orders/7",        401,    200,   200),
    ("DELETE", "/api/orders/7",        401,    403,   204),
    ("GET",    "/api/orders/export",   200,    200,   200),   # public on purpose
]

@testset "$method $target as $caller" for (method, target, expected...) in GUARDS,
                                          (caller, status) in zip(keys(CALLERS), expected)
    resp = internalrequest(app, Request(method, target, CALLERS[caller]))
    @test resp.status == status
end
```

When the handlers need a database the test does not have, assert only what the guards decide. A guard
answers before the handler runs, so a refused caller never reaches the database, and a caller who is
let through is one whose answer is neither `401` nor `403`:

```julia
refused(resp) = resp.status in (401, 403)

@testset "an admin passes the guards of DELETE" begin
    resp = internalrequest(app, Request("DELETE", "/api/orders/7", CALLERS.admin))
    @test !refused(resp)
end
```

The table only covers the routes someone wrote down. [`Nitro.describe`](@ref Nitro.Core.Describe.describe)
lists the routes the app has, so a new one that is not in the table fails a test:

```julia
const LISTED = Set([
    ("GET", "/api/orders/{id}"), ("DELETE", "/api/orders/{id}"), ("GET", "/api/orders/export"),
    ("POST", "/api/orders/"),      # tested on its own, above
])

@testset "every route is in the table" begin
    registered = Set((route.method, route.pattern) for route in Nitro.describe(app))
    @test isempty(setdiff(registered, LISTED))       # routes nobody listed
    @test isempty(setdiff(LISTED, registered))       # entries for a route that is gone
end
```

A route's `access` holds what its guards and auth middleware ask for, in words, which is useful to
print beside a missing entry. A [`Claims`](@ref) parameter refuses a caller too, and is there as a rule
of kind `:claims`.

A guard given to `serve(middleware = …)` instead of a route or a group is in this table only if you
pass `global_middleware(…)`, as above.

## When a real socket is worth it

Everything above skips the network layer. Start a server in a test only for what lives there: a
WebSocket, a streamed response arriving in pieces, `serve`'s limits and timeouts, startup and shutdown
hooks. Serve with `port = 0`, which takes a free port, and `async = true`, which returns once the
server listens; the server it returns knows the port it got. Always `terminate`:

```julia
using HTTP      # an HTTP client, a dependency of the tests only

@testset "over a socket" begin
    served = register!(App(), TEST_SECRET)
    server = serve(served; host = "127.0.0.1", port = 0, async = true, max_body_bytes = 100,
                   show_banner = false, access_log = nothing)
    try
        resp = HTTP.post("http://127.0.0.1:$(server.port)/api/orders/", [JSON_TYPE], "x"^200;
                         status_exception = false)
        @test resp.status == 413
    finally
        terminate(served)
    end
end
```

One such test per behavior is enough. A suite that starts a server for every route is slower, and
fails for reasons that have nothing to do with the route.
