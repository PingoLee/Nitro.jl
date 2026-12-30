# Extension Points

Nitro is built so a feature can ship as its **own package** — carrying its own routes, its own
middleware, and its own optional dependencies — and a host application mounts it in a few lines.
This page documents the seams that make that possible, so you can build a reusable app without
reading framework source.

| Seam | What you provide | When Nitro uses it |
|------|------------------|--------------------|
| **Route modules** | a function returning `RouteDefinition`s | at startup, when the host calls `urlpatterns()` |
| **Middleware** | a function that wraps a handler | once per request, top-down |
| **Package extensions** | an `ext/` module that fills in a stub | automatically, when a weak dependency loads |

Configuration is a fourth seam with its own page — see [Application Config Example](@ref).

---

## Route modules

`path()` registers nothing. It **returns** a `RouteDefinition`, so a vector of them is an
ordinary value: build it, pass it around, return it from a function.

Three functions divide the work, and keeping them straight is what makes a package reusable:

| Function | Returns | Effect |
|---|---|---|
| `path(pattern, handler; method)` | one `RouteDefinition` | none — pure value |
| `include_routes(prefix, routes)` | a **new** `Vector{RouteDefinition}` | none — prefixes copies |
| `urlpatterns(app, prefix, routes)` | `nothing` | **registers** the routes on `app` |

Only `urlpatterns()` changes anything: it is the one call that writes to the app. A reusable
package should therefore stop at `include_routes` and hand the vector back — **let the host
application decide the prefix and the moment of registration.** A package that calls `urlpatterns()` itself has taken that choice away
and can only ever be mounted once, in one place.

### A reusable app package

```julia
# CatalogApp/src/CatalogApp.jl
module CatalogApp

using Nitro

export routes

# Handlers stay internal to the package — the host never imports them.
list_products(req::Request) = Res.json(Dict("products" => ["widget", "gadget"]))
get_product(req::Request, id::Int) = Res.json(Dict("id" => id))

"""
    routes(; prefix = "/products") -> Vector{RouteDefinition}

The routes this package contributes. Returns a value; registers nothing.
"""
function routes(; prefix::String = "/products")
    return include_routes(prefix, [
        path("/",         list_products, method="GET"),
        path("/<int:id>", get_product,   method="GET"),
    ])
end

end # module
```

The host application mounts it:

```julia
# src/MyHost.jl
module MyHost

using Nitro
using CatalogApp

const app = App(mod = @__MODULE__)

function main(; kwargs...)
    urlpatterns(app, "/api", CatalogApp.routes(prefix = "/products"))
    serve(app; kwargs...)
end

end # module
```

That registers `/api/products/` and `/api/products/<int:id>`. The host chose `/api`, the package
chose `/products`, and neither had to know the other's decision. Registration happens in
`main()`, not in the module body, because a module body runs at precompile time and never again.

!!! tip "A complete, tested version"
    [`examples/reusable_package`](https://github.com/PingoLee/Nitro.jl/tree/main/examples/reusable_package)
    in the repository builds this out as two projects: a catalog package with namespaced route
    names, state passed in by the host and an API-key middleware factory, and a host that mounts
    it. Nitro's test suite instantiates and tests both, so the example stays in step with the
    framework.

    The same shape carries further packages beside it:
    [`examples/auth_package`](https://github.com/PingoLee/Nitro.jl/tree/main/examples/auth_package)
    ships login, logout and the token middleware a host guards its own routes with, and
    [`examples/worker_package`](https://github.com/PingoLee/Nitro.jl/tree/main/examples/worker_package)
    ships a background job and the routes that queue and poll it, on a worker runtime the host
    starts. [`examples/pormg_app`](https://github.com/PingoLee/Nitro.jl/tree/main/examples/pormg_app)
    keeps its PormG models in a package, and the host stores sessions and tasks in the same database.

### Composing several packages

`include_routes` returns a `Vector{RouteDefinition}`, so combine groups with `vcat` — nesting them
in a plain `[...]` builds a vector *of vectors*, which `urlpatterns()` does not accept.

```julia
function main(; kwargs...)
    urlpatterns(app, "/api", vcat(
        CatalogApp.routes(prefix = "/products"),
        BillingApp.routes(prefix = "/invoices"),
    ))
    serve(app; kwargs...)
end
```

!!! tip "Route names must stay unique"
    Passing `name=` to `path()` registers a reverse-lookup name for [`url`](@ref). Two packages
    mounted under different prefixes still share one name table, so prefix your package's route
    names (`"catalog.product_detail"`) rather than claiming a bare `"detail"`. Registering a name
    twice for different paths is an `ArgumentError`. To let one host mount your package more than
    once, take the name prefix as a keyword (`routes(; namespace = "catalog")`), as the example
    package does.

---

## Middleware

A middleware is a function that **takes a handler and returns a handler**. Nothing more — there is
no type to subtype and no interface to implement.

```julia
function TraceRequests(handler)
    return function(req::Request)
        @info "request in"  method=req.method target=req.target
        res = handler(req)          # call inward
        @info "response out" status=res.status
        return res
    end
end
```

Pass it wherever middleware is accepted:

```julia
serve(app; middleware = [TraceRequests])
```

### When Nitro calls it

The outer function runs when Nitro **builds** a chain, not per request:

- for **route and group** middleware (`path(...; middleware)`, `include_routes(...; middleware)`),
  once per route, when `urlpatterns` registers it. Every server and every `internalrequest` then
  runs that one chain;
- for **global** middleware (`serve(app; middleware = ...)`), once per pipeline: once for
  `serve`, and once for each `internalrequest` call.

So anything the outer function creates is shared by every request that chain serves, and for a
route middleware, by `serve` and `internalrequest` alike. Keep per-request state inside the
function it returns.

### Configurable middleware

To take options, write a **factory** — a function whose *return value* is the middleware above.
This is the shape every middleware Nitro ships uses (`SessionMiddleware(store=store)`,
`RateLimiter()`, `ExtractIP()`), which is why they appear **called** in a middleware list.

Several of them (`RateLimiter`, `AccessLog`, `SessionMiddleware`, `SessionPruner`) go one step
further and wrap that function in a [`LifecycleMiddleware`](@ref Nitro.Core.Types.LifecycleMiddleware),
which can own a background task that starts with `serve()` and stops with `terminate()`. The
hooks are optional — `RateLimiter` returns the same type for both strategies so that `strategy`
picks the algorithm and nothing else, but only `:fixed_window` has a task to hook. A middleware
list accepts either form. Only code that composes a middleware **by hand** has to care: the
request function is then the `.middleware` field, not the value itself.

```julia
serve(app; middleware = [SessionMiddleware(store = store)])     # either form works here
wrapped = SessionMiddleware(store = store).middleware(handler)  # composing by hand
```


```julia
function RequireApiKey(; header::String = "X-Api-Key", key::SecretString)
    # A missing header reads as "", so an empty key would let every request through.
    isempty(reveal(key)) && throw(ArgumentError("RequireApiKey: `key` must not be empty"))
    return function(handler)                       # the middleware
        return function(req::Request)         # the handler it produces
            # `==` on a SecretString is constant-time; on two Strings it is not.
            key == Nitro.header(req, header, "") ||
                return Res.json(Dict("error" => "unauthorized"); status = 401)
            return handler(req)
        end
    end
end

serve(app; middleware = [RequireApiKey(key = SecretString(ENV["API_KEY"]))])
```

### A periodic task that lives with the server

Work that repeats while the app serves, such as removing old files, goes in the hooks of a
`Nitro.LifecycleMiddleware` whose request function passes everything through:

```julia
function Every(work; seconds)
    timer = Ref{Union{Nothing, Timer}}(nothing)
    stop() = (timer[] === nothing || close(timer[]); timer[] = nothing)
    tick(_) = try
        work()
    catch e
        # A throw would end the timer.
        @error "the periodic task failed" exception = (e, catch_backtrace())
    end
    start() = (stop(); timer[] = Timer(tick, seconds; interval = seconds))
    return Nitro.LifecycleMiddleware(; middleware = identity, on_startup = start, on_shutdown = stop)
end

serve(app; middleware = [Every(() -> remove_old_files("exports"); seconds = 60)])
```

- **Each start makes a new timer**, because a server may be stopped and started again with the same
  middleware. A closed `Timer` never fires again.
- **`on_shutdown` does not wait for a run in progress.** If the work must not be cut, or must run once for
  several server processes, submit it as a [worker task](@ref Workers) instead.
- **A signal that ends the process skips the hooks**, as it does for every lifecycle middleware. What the task
  leaves behind must be fine for the next start.

Write one of these for a credential Nitro has no middleware for. If what you want is the
built-in `BearerAuth` with a different refusal — a JSON body, another `WWW-Authenticate` challenge —
pass it `unauthorized = (req, reason) -> …` instead; see
[your own error contract](authentication.md#Your-own-error-contract).

!!! warning "`RateLimiter` and `RateLimiter()` are not the same thing"
    Nitro's built-in middleware are keyword-only factories. Listing one **uncalled** passes the
    factory itself, and the chain then tries to apply it to a handler — a `MethodError` when the
    pipeline is built, not a quiet no-op. Write
    `middleware = [SessionMiddleware(store=MemoryStore()), RateLimiter()]`.

### Execution order

Every middleware list runs **top-down**: the first entry is outermost, sees the request first, and
therefore sees the response last. That holds for the global list, an
`include_routes(...; middleware)` group list and a `path(...; middleware)` list alike.

```julia
serve(app; middleware = [A, B])
# A before  →  B before  →  handler  →  B after  →  A after

path("/admin", handler; middleware = [BearerAuth(validator), GuardMiddleware(login_required())])
# authenticate  →  authorize  →  handler
```

The full nesting, outermost to innermost, is:

```
global middleware  →  group middleware (outer group first)  →  route middleware  →  handler
```

So a guard placed on a *group* runs before an auth layer placed on one of its *routes*.
Authenticate at the same level as the guard, or at an outer one.

!!! note "The global list can be a `Tuple`"
    `serve(app; middleware = (A, B))` runs exactly like `[A, B]`. The difference is the type: a
    `Tuple` keeps each middleware's own type, so the type of the whole request pipeline is known
    before the server starts. A `Vector` of different middleware is converted once at startup,
    and its type is only known then. Under the JIT both run the same. The `Tuple` is the form
    for an application compiled ahead of time with `juliac --trim`, which has to know every
    type in advance. There a `Vector` holding a [`LifecycleMiddleware`](@ref Nitro.Core.Types.LifecycleMiddleware)
    (`SessionMiddleware`, `RateLimiter` and `AccessLog` return one) is refused when `serve`
    starts: the compiled program has no code for its startup and shutdown hooks.

Global middleware runs on **every** request, including ones that match no route (404) and ones
whose path matches but whose method does not (405). A route cannot opt out of it: passing
`middleware = []` on a `path()` call means "no *extra* middleware", not "skip the global chain".

The `req.target` global middleware reads is the path the router will match. An absolute-form
request line (`GET http://host/admin/users`) arrives reduced to `/admin/users`, and a path with
an empty segment (`//admin/users`, `/admin//users`) is answered `400` before any middleware
runs. The router drops empty segments, so without that refusal `//admin/users` would reach
`/admin/users` past a `startswith(req.target, "/admin/")` test.

The path is also in **one canonical percent-encoding**. A static or SPA mount and a path
parameter decode the path after global middleware has run, so any other spelling would reach them
past your test. Every escape of a character that may stand unencoded in a path is decoded, and
everything else is written as an uppercase escape. So `/%61dmin/users` arrives as `/admin/users`,
`/files/%70rivate/x` as `/files/private/x`, and `caf%c3%a9` or a raw `café` as `caf%C3%A9`. A dot
segment (`/a/../b`, `/a/%2E%2E/b`) is answered `400`, like an empty one, and a malformed escape
(`%ZZ`) gets the same JSON `400` a mount or a path parameter gives it. The query string is left as
the client sent it.

That makes `startswith(req.target, "/files/private/")` hold for a directory inside a mount, not
only for the literal segments of a route. Write the prefix you test in canonical form too:
`"/caf%C3%A9/"`, not `"/caf%c3%a9/"` or `"/café/"`. Guards on the route or its group are still the
better place to authorize: they run on the route that was actually matched, not on a URL pattern
that has to be kept in step with `urlpatterns`.

### Rewriting the method or the target

The route, and with it the group and route middleware, is chosen **after** global middleware
runs and **before** group middleware runs. A layer that rewrites `req.method` or `req.target`
therefore belongs in the global list. An `X-HTTP-Method-Override` layer, a legacy path alias
and a locale prefix are the usual cases. From there the rewritten request gets the new route's
own middleware and guards:

```julia
# Only a POST may be overridden, as with Express's `methodOverride`: letting a GET become a
# DELETE would turn a link or an <img> into a state-changing request.
method_override = handler -> function (req::Request)
    m = Nitro.header(req, "X-HTTP-Method-Override", "")
    (req.method == "POST" && !isempty(m)) && (req.method = uppercase(m))
    return handler(req)
end

# FIRST in the list, so every layer after it — CSRFMiddleware included — sees the final method.
serve(app; middleware = [
    method_override,
    SessionMiddleware(store = store),
    CSRFMiddleware(csrf_secret),
])
```

Order inside the global list still matters. A global layer listed *before* the rewrite made its
decision on the original request: `CSRFMiddleware` skips its check for `GET`, so a `GET`
rewritten into a `DELETE` after it has already passed.

A group- or route-level layer runs after the route was chosen, and after every global layer. If
it rewrites the request onto a route with **different** middleware, Nitro refuses the request
with a `500` and logs an error naming both routes, because serving it would skip the new route's
guards. A rewrite that stays on the same route is served, and so is one onto a route that has no
group or route middleware. Stripping a trailing slash and mapping `HEAD` onto its `GET` are both
fine. The global layers still ran on the original request, which is one more reason to put the
rewrite in the global list.

### Rules a middleware must follow

- **Never mutate a `Response` an inner layer returned — build a new one.** The inner layer may be
  handing you a shared or `const` response, and mutating it corrupts every later request that
  receives the same object.
- **Return a `Response` on every path**, including the ones where you reject the request.
- **Do not keep per-request state in the factory.** The factory runs once; only the innermost
  closure runs per request. Anything assigned outside that innermost function is shared by every
  request on every thread.
- **Keep it type-stable.** Middleware sits in the request hot path — annotate `req::Request`,
  and avoid returning different types from different branches.

---

## Package extensions

An **extension** lets Nitro gain a capability only when an optional package is present, without
taking a hard dependency on it. Nitro uses this for PormG, Revise, Mustache, OteraEngine
and TimeZones.

The mechanism is Julia's, and it has three parts.

**1. Declare the stub in the core.** `src/exts.jl` holds a function with no methods — a name the
core can export and document while owning no implementation:

```julia
# src/exts.jl
export pormg_nitro_session
function pormg_nitro_session end
```

**2. Declare the weak dependency.** In `Project.toml`, `[weakdeps]` names the optional package and
`[extensions]` maps an extension module to the dependency that triggers it:

```toml
[weakdeps]
Mustache = "ffc61752-8dc7-55ee-8c37-f3e9cdd09e70"

[extensions]
MustacheExt = "Mustache"
```

**3. Implement it in `ext/`.** The file name must match the `[extensions]` key. It imports the stub
and adds methods to it:

```julia
# ext/MustacheExt.jl
module MustacheExt

using Mustache
import Nitro: mustache          # the stub declared in src/exts.jl

function mustache(template::String; kwargs...)
    # ... real implementation
end

end
```

`mustache` now throws a `MethodError` until the user writes `using Mustache`, at which point Julia
loads `MustacheExt` and the method appears. No branch in the core, and no optional import.

!!! danger "Registration goes in `__init__()`, never the module body"
    A module body runs **only in the precompile worker**. Loading from cache does not re-run it, so
    a registry write, an `ENV` mutation, or any service wiring placed at top level silently never
    happens at runtime. Put load-time wiring in `__init__()`:

    ```julia
    module NitroReviseExt

    using Nitro
    import Revise

    function __init__()
        Nitro.register_revise_hooks!(;
            revise = () -> Revise.revise(),
            has_pending_revisions = () -> !isempty(Revise.revision_queue),
            wait_for_revision_event = _wait_for_revision_event,
            cancel_revision_wait = _cancel_revision_wait,   # optional
        )
    end

    end
    ```

This seam is for extending **Nitro itself**. An application that merely *uses* an optional package
does not need it — a plain `using` in your own code is enough.

---

## Checklist for a reusable Nitro package

- Export a **function returning routes**, not a registered side effect — the host owns the prefix.
- Prefix your route `name=` values so two packages can be mounted together.
- Ship middleware as **keyword-only factories**, so options are explicit at the call site.
- Keep handlers unexported; the host should need only your `routes` and your middleware.
- Take configuration as **arguments**, not from a global — see [Application Config Example](@ref).
- Reach for a package extension only when you are extending Nitro's own surface.
