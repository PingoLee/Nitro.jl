# Nitro.describe(app): what an app's routes are, read from what was registered (#1102).
#
# `register_route` keeps each route's `RouteDefinition` in the app's `route_table`; everything here is
# derived from it when `describe` is called, so a request and `serve` pay nothing for it. It returns
# data: nothing is served, and no schema or parameter type is generated.
module Describe

using ..Types
using ..Types: RouteDefinition, RouteRecord, LifecycleMiddleware
using ..AppContext: App
using ..Constants: GET
using ..Crypto: SecretString
using ..Middleware.GuardsMiddleware: GuardLayer, LoginGuard, ClaimGuard, KidGuard, _claim_contains
using ..Middleware.AuthMiddleware: BearerLayer, CookieAuthLayer

export describe, describe_guard, RouteInfo, AccessRule

"""
    Nitro.AccessRule

One thing a caller must satisfy to reach a route, as [`Nitro.describe`](@ref Nitro.Core.Describe.describe)
reports it. Two fields:

- `kind::Symbol`: `:authentication`, `:login`, `:claim`, `:kid` or `:custom`.
- `text::String`: what it asks for.

| `kind` | From | `text` |
|---|---|---|
| `:authentication` | `BearerAuth`, `CookieAuthMiddleware` | `"bearer token"`, `"auth cookie"` |
| `:login` | `login_required` | `"logged-in user"` |
| `:claim` | `claim_required`, `role_required`, `permission_required` | `"role is admin"`, `"permissions contains edit"` |
| `:kid` | `kid_required` | the allowed key ids |
| `:custom` | any other guard given to `GuardMiddleware` | [`Nitro.describe_guard`](@ref Nitro.Core.Describe.describe_guard)'s answer |

Public, not exported.
"""
struct AccessRule
    kind::Symbol
    text::String
end

Base.show(io::IO, r::AccessRule) = print(io, r.kind, ": ", r.text)

"""
    Nitro.RouteInfo

One route of an app, as [`Nitro.describe`](@ref Nitro.Core.Describe.describe) reports it:

- `method::String`: the method it was declared with, `"WEBSOCKET"` and `"*"` included.
- `pattern::String`: the full pattern it is registered under, prefixes included, as the router stores
  it: `/items/{id}` for `path("/items/<int:id>")`. An error log record's `route` has the same form.
- `name::Union{Nothing, String}`: the `name` given to `path`.
- `doc::Union{Nothing, String}`: the handler's docstring, or `nothing` when it has none (an anonymous
  function never has).
- `access::Vector{AccessRule}`: what a caller must satisfy, in the order it is checked, the rules of
  the enclosing `include_routes` groups first.
- `other_layers::Int`: how many more layers of route and group middleware it has. Nitro does not know
  whether one of those restricts access.
- `head::Bool`: whether this `GET` route also answers `HEAD`.
- `max_body_bytes::Union{Nothing, Int}`: the route's own body cap, `0` for none, or `nothing` when it
  uses the server's.

Public, not exported.
"""
struct RouteInfo
    method::String
    pattern::String
    name::Union{Nothing, String}
    doc::Union{Nothing, String}
    access::Vector{AccessRule}
    other_layers::Int
    head::Bool
    max_body_bytes::Union{Nothing, Int64}
end

function Base.show(io::IO, r::RouteInfo)
    print(io, r.method, r.head ? "+HEAD " : " ", r.pattern)
    r.name === nothing || print(io, " (", r.name, ")")
    isempty(r.access) || print(io, " [", join(r.access, "; "), "]")
    r.other_layers == 0 || print(io, " +", r.other_layers, " other middleware")
    cap = r.max_body_bytes
    cap === nothing || print(io, cap == 0 ? " (no body cap)" : " (body up to $cap bytes)")
    return nothing
end

"""
    Nitro.describe_guard(guard) -> String

What [`Nitro.describe`](@ref Nitro.Core.Describe.describe) says a guard of your own asks for. The
default is `"custom guard"`. Add a method for the guard's type to say more:

```julia
owns_order(req::Request) = ...                                   # the guard
Nitro.describe_guard(::typeof(owns_order)) = "owner of the order"
```

The text is shown to whoever reads the description, so keep secrets out of it. Public, not exported.
"""
describe_guard(@nospecialize(guard)) = "custom guard"

"""
    Nitro.describe(app::App) -> Vector{Nitro.RouteInfo}

What `app`'s routes are, in the order they were registered: method, pattern, name, what the handler
says it is for, and what a caller must satisfy to reach it.

```julia
julia> Nitro.describe(app)
3-element Vector{Nitro.Core.Describe.RouteInfo}:
 GET+HEAD /api/orders/{id} (order-detail) [authentication: bearer token]
 DELETE /api/orders/{id} [authentication: bearer token; claim: role is admin]
 GET+HEAD /health
```

It is built from what was registered each time it is called, and nothing is served. Read it as what
the routes declare, not as proof of who can reach them:

- **The middleware given to `serve(middleware = …)` is not in it.** Authentication installed there
  covers every route, and no route's `access` shows it.
- **Middleware Nitro does not know is counted, not described** (`other_layers`). Your own
  authentication layer is one of these.
- **Static mounts are not listed**: `staticfiles`, `spafiles` and `dynamicfiles` register files, not
  routes you declared.

A `GET` route answers `HEAD` too, which is its `head` field, unless the app has a `HEAD` route of its
own there, which is then listed. A `WEBSOCKET` route is listed as `"WEBSOCKET"`. A route registered
again with the same method and path replaces the earlier one, as in the router.

No secret is in the result: of an auth middleware it says only which kind it is, never its validator,
key or cookie name. A claim value that is not a string, a symbol, a number or a `Bool` is shown as
its type's name. Role names and allowed key ids are shown.

Public, not exported.
"""
function describe(app::App)::Vector{RouteInfo}
    service = app.service
    table = service.route_table
    records = Base.lock(table.lock) do
        sort!(reduce(vcat, values(table.records); init = RouteRecord[]); by = r -> r.order)
    end
    heads = Base.lock(() -> copy(service.head_routes), service.head_routes_lock)
    return RouteInfo[_route_info(r, r.method == GET && get(heads, r.shape, :none) === :auto) for r in records]
end

function _route_info(record::RouteRecord, head::Bool)
    definition = record.definition
    access, other = AccessRule[], 0
    for layer in something(definition.middleware, ())
        layer isa LifecycleMiddleware && (layer = layer.middleware)
        rules = _access_rules(layer)
        rules === nothing ? (other += 1) : append!(access, rules)
    end
    return RouteInfo(record.method, record.pattern, definition.name, _handler_doc(definition.handler),
                     access, other, head, definition.max_body_bytes)
end

# The rules a middleware layer enforces, or `nothing` for one Nitro does not know.
_access_rules(@nospecialize(layer)) = nothing
_access_rules(::BearerLayer) = (AccessRule(:authentication, "bearer token"),)
_access_rules(::CookieAuthLayer) = (AccessRule(:authentication, "auth cookie"),)
_access_rules(layer::GuardLayer) = AccessRule[_guard_rule(g) for g in layer.guards]

_guard_rule(@nospecialize(guard)) = AccessRule(:custom, String(describe_guard(guard)))
_guard_rule(::LoginGuard) = AccessRule(:login, "logged-in user")
_guard_rule(guard::KidGuard) = AccessRule(:kid, join(sort!(collect(guard.allowed)), ", "))
_guard_rule(guard::ClaimGuard) = AccessRule(:claim, string(guard.claim,
    guard.matches === _claim_contains ? " contains " : " is ", _claim_text(guard.value)))

# A claim value is any object the app chose. Only plain values are printed.
_claim_text(value::Union{AbstractString, Symbol, Number}) = string(value)
_claim_text(value) = string("a ", nameof(typeof(value)))

# The docstring as it was written, read from the handler's own module. Not `Base.Docs.doc`, which
# answers a sentence of its own for a function with no docstring and renders Markdown.
function _handler_doc(handler::Function)::Union{Nothing, String}
    name = nameof(handler)
    startswith(String(name), "#") && return nothing
    meta = Base.Docs.meta(parentmodule(handler); autoinit = false)
    meta === nothing && return nothing
    docs = get(meta, Base.Docs.Binding(parentmodule(handler), name), nothing)
    docs === nothing && return nothing
    parts = String[strip(join(docs.docs[sig].text)) for sig in docs.order]
    filter!(!isempty, parts)
    return isempty(parts) ? nothing : join(parts, "\n\n")
end

end # module Describe
