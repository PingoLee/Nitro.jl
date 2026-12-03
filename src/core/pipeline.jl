# ── Middleware pipeline assembly ────────────────────────────────────────────────
# Builds the per-request chain, and runs one request through it in-process.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

# Outermost wrapper that seeds the per-request context with the application
# context (`serve(context = ...)`), so `getcontext(req)` works everywhere in the
# pipeline — global/custom middleware, per-route middleware, and handlers alike.
# Runs before any other middleware, so the app context is visible from the very
# first hook a request passes through.
# Seeds only when the key is ABSENT (#31). `internalrequest(context = ...)` stamps its
# per-call override onto the request before handing it to this pipeline, and that override
# must win — this layer supplies the server's default, it does not overwrite a caller's
# choice.
#
# There are exactly two reads of the app-context cell (`ctx.app_context`) left on the request
# path — this one and `internalrequest`'s — plus `serve`'s one-shot startup write
# (src/core/lifecycle.jl). Both
# reads happen ONCE per request, before any middleware or handler runs, and each immediately
# copies the value onto the request. Nothing downstream of here touches the shared cell, which
# is what removes the window a concurrent request could observe.
#
# `haskey` + assignment rather than `get!`: `HTTP.RequestContext` is reached through
# `haskey`/`getindex`/`setindex!`/`get` throughout `src/` (see `request_input`), and `get!`
# is not part of that surface.
#
# It also binds `REQUEST_SCOPE` for the request's dynamic extent -- the serving app (#308) and its
# field cap (#327). The `RequestScope` is built ONCE, here, outside the per-request closure: every
# request binds the same heap object, which is one scope insert and no box (#444). See
# `RequestScope` (src/constants.jl) for why its shape is what costs.
#
# The `@with` itself is still dynamic under `juliac --trim`, inside Base: the `ScopedValue` HAMT
# insert hashes a key of the abstract type `AbstractScopedValue`. That is upstream's, and nothing
# here works around it (docs/design/juliac-trim.md §3.5).
#
# The per-request closure captures the app-context CELL, not the `App` (#993). It reads nothing
# else of the app, and the `App` captured by value made the served path pay for the `App`'s size:
# #989's two denial-factory fields alone cost every request about 30 ns, with the same compiled
# code. `serve` writes into the same cell, so the read is unchanged.
function _app_context_seed(ctx::App)
    scope = Constants.RequestScope(ctx, ctx.service.max_fields, ctx.service.shutting_down[])
    cell = ctx.app_context
    return function(handler::Function)
        return function(req::HTTP.Request)
            haskey(req.context, REQUEST_CONTEXT_KEY) ||
                (req.context[REQUEST_CONTEXT_KEY] = cell[])
            return @with Constants.REQUEST_SCOPE => scope handler(req)
        end
    end
end

"""
    serving_app() -> Union{App, Nothing}

The [`App`](@ref) whose pipeline is running the current request, `nothing` outside a request.
Bound by `_app_context_seed` for the request's whole dynamic extent; see
[`Constants.REQUEST_SCOPE`](@ref) for what it is for (#308) and what does not inherit it (#209).
"""
serving_app()::Nullable{App} = Constants.REQUEST_SCOPE[].app

"""
    _dispatch_resolved(r, misses, req) -> response

The pipeline's innermost layer: dispatch `req` to its handler, reusing the lookup `compose`
already did when there is one (#80).

`compose` (src/routerhof.jl) must call `HTTP.Handlers.gethandler` before it can key the
middleware cache, so by the time a request reaches the bottom of the chain the route has already
been resolved once. This used to call `(r::Router)(req)` regardless, which resolved it a second
time — two `split`s of the target, two trie walks, two `Params()` dicts per request, for every
app with per-route middleware. `compose` now leaves a [`Types.RouteResolution`](@ref) on the
request and this reads it.

**The three lines in the fast branch are `(r::Router)(req)`'s matched branch, deliberately
verbatim** (HTTP.jl `http_handlers.jl`): set `:route`, set `:params` only when non-empty, call
the handler. Keeping the *position* matters as much as the values — these land immediately
before the handler, after every middleware layer has run, which is what
`request_input`/`pathparams` (src/core/request.jl, src/types.jl) build their
"params appeared late" cache-invalidation rule on. A stash written by `compose` does not move
that transition, because nothing reads it until here.

The guard is `(router, method, target)` — every input `gethandler` reads — and
`RouteResolution` documents why each one is there, including the cross-`App` misroute the
`router` check exists to prevent. Three outcomes:

- **All three match** — the fast branch.
- **The router differs, or there is no stash** — [`_route_unresolved`](@ref), which is
  `(r::Router)(req)` plus the `Allow` header (#281). Correct because no route middleware of
  *this* router was chosen for the request: the table was empty, the lookup missed, or the stash
  belongs to another `App`.
- **Same router, but `method` or `target` changed** — group-, router- or route-level middleware
  rerouted the request after `compose` chose its chain. [`_route_rerouted`](@ref) decides
  whether the new leaf may run under the chain that already ran (#291). This used to take the
  fallback above, which ran the new leaf's handler without its guards.

`r` doubles as the identity the stash is checked against, so this function needs nothing else
to know which application it belongs to. `misses` is that application's `not_found` and
`method_not_allowed` (#625), which a miss on either path below answers with.
"""
function _dispatch_resolved(r::HTTP.Router, misses::Types.MissResponses, req::HTTP.Request,
                            fmt::Val = Val(false))
    res = get(req.context, Types.ROUTE_RESOLUTION_KEY, nothing)
    if res isa Types.RouteResolution && res.router === r
        if res.method === req.method && res.target === req.target
            req.context[:route] = res.route
            isempty(res.params) || (req.context[:params] = res.params)
            handler = res.handler
            # The common leaf first, in line: crossing `_call_leaf`'s `@nospecialize` frame costs
            # more than the call it guards.
            handler isa Types.RouteEndpoint && return _leaf(handler, req, fmt)
            return _call_leaf(handler, req, res.route, fmt)
        end
        return _route_rerouted(r, misses, req, res, fmt)
    end
    return _route_unresolved(r, misses, req, fmt)
end

"""
    _route_rerouted(r, misses, req, res) -> response

The terminal for a request that group-, router- or route-level middleware rewrote
(`req.method` or `req.target`) after `compose` chose its chain from `res` (#291).

The chain that already ran is the stashed route's. The rewritten request is resolved again, and
its leaf is served only if that chain covers the leaf's group, router and route middleware:

- the leaf's `custommiddleware` entry is the very entry the running chain was built from — the
  same route, or a `HEAD` rewritten onto its own `GET`; or
- the leaf has no entry at all: no group, router or route middleware to skip.

Two routes of one `include_routes(...; middleware)` group do **not** share an entry: each route
gets its own copy of the group's list (`_group_middleware`, src/routing.jl), so a rewrite from
one onto the other is refused like any other. Only the HOF layer, two routes under one
`router(...; middleware)` (src/routerhof.jl) with no route middleware of their own, shares one
entry and is served.

A miss or a method mismatch is answered exactly as [`_route_unresolved`](@ref) answers it; no
handler runs. Anything else is refused with a `500` and an `@error`. Serving it would run a
handler whose guards were never selected. Re-selecting its chain from here is not an option
either, since the terminal sits inside the serializer and the new route's middleware would run
in a different position from the one it was written for.

**What this does not cover: global middleware saw the request *before* the rewrite.** A
method-sensitive global layer — `CSRFMiddleware` skips its check for safe methods — made its
decision on the original method, and a route-level layer that then turns a `GET` into a
`DELETE` has escaped it, onto either kind of leaf above. That is not a regression (the same
held before #291); it is why a rewriting layer belongs in the global list, *before* anything
that reads the method.

The new leaf's entry is read from a fresh snapshot, not `res.table`; see `RouteResolution` for
why. The log names both routes by their **patterns** and their **declared** methods — not
`req.target`, which can carry a query string (access logging redacts those by default), and not
a client-chosen method token, which a `"*"` leaf accepts verbatim.
"""
function _route_rerouted(r::HTTP.Router, misses::Types.MissResponses, req::HTTP.Request,
                         res::Types.RouteResolution, fmt::Val = Val(false))
    handler, route, params = RouterHOF._gethandler(r, req)
    (handler === nothing || handler === missing) && return _route_miss(r, misses, req, handler)

    ran = get(res.table, RouterHOF.genkey(res.mw_method, res.route), Types.NO_ROUTE_MIDDLEWARE)
    mw_method = handler isa Types.DeclaredMethodHandler ? handler.method : req.method
    needs = get(Types.snapshot(res.pipeline.source), RouterHOF.genkey(mw_method, route), nothing)
    (needs === nothing || needs === ran) && return _route_call(req, handler, route, params, fmt)

    @error "A group-, router- or route-level middleware rerouted the request to a route with different middleware; refusing it. Rewrite req.method/req.target in global middleware (serve(app; middleware = [...])) instead, so the route is chosen after the rewrite." from = "$(res.mw_method) $(res.route)" to = "$(mw_method) $(route)"
    # A trimmed build drops the record (#883): one line per route, named by `res.route`, the
    # registered pattern whose chain ran, which is where the rewriting middleware is declared.
    Types._request_failure_line("refused a rerouted request", :different_route_middleware, res.route)
    return Res.json(("message" => "500: Internal Server Error"), status = 500)
end

"""
    _route_unresolved(r, misses, req) -> response

`(r::Router)(req)` (HTTP.jl `http_handlers.jl`), except that the lookup is
[`RouterHOF._gethandler`](@ref), which skips upstream's allocations on an exact route (#445), that
a miss is answered with the app's `misses` rather than the router's own `_404`/`_405` (#625), and
for how it answers a method mismatch (#281):

- **A `405` carries `Allow`**, which RFC 9110 §15.5.6 requires. HTTP.jl's `default405` sends a
  bare `Response(405)`. See [`_method_not_allowed`](@ref).
- **A method mismatch that HTTP.jl reports as a miss is a `405`, not a `404`.** Upstream `match`
  overwrites its `anymissing` flag on every branch it tries, so a later branch that finds nothing
  hides an earlier one that found the path under another method. With `/users/me` (GET) and
  `/users/{name}/posts` registered, `POST /users/me` came back `404`. A `nothing` from `gethandler`
  is therefore re-checked against the route tree, and it is a `405` when the path has any method
  there. That costs one walk of the target's branches on each `404`, the same order of work as
  the lookup that produced it.

The matched branch keeps upstream's order (`:route`, `:params` only when non-empty, then the
handler) for the reason `_dispatch_resolved`'s fast branch gives.
"""
function _route_unresolved(r::HTTP.Router, misses::Types.MissResponses, req::HTTP.Request,
                           fmt::Val = Val(false))
    handler, route, params = RouterHOF._gethandler(r, req)
    (handler === nothing || handler === missing) && return _route_miss(r, misses, req, handler)
    return _route_call(req, handler, route, params, fmt)
end

# A miss is answered with the app's value itself, shared by every request it answers: the transport
# hands HTTP.jl a copy (`_handoff_copy`, #628), so HTTP's in-place writes never reach it. Until
# then each miss copied it here (#625). The body is shared either way, which is why `App` holds
# only the resendable ones (`Types.MissResponse`).
#
# `gethandler` found no leaf: `nothing` is a miss, `missing` a method mismatch. See
# `_route_unresolved` for why a `nothing` can still be a 405.
function _route_miss(r::HTTP.Router, misses::Types.MissResponses, req::HTTP.Request,
                     handler::Union{Nothing,Missing})
    _mark_route_miss!(req)   # what `route_missed` reads (#401)
    if handler === nothing
        allowed = _allowed_methods(r, req.target)
        return isempty(allowed) ? misses.not_found :
                                  _method_not_allowed(r, misses, req, allowed)
    end
    return _method_not_allowed(r, misses, req)
end

(e::Types.RouterEntry)(req::HTTP.Request) = _dispatch_resolved(e.router, e.misses, req)

# `fmt` says whether the pipeline serializes. `Val(true)` comes only from the serializer
# (`_formatted_response`): the leaf is then called through its formatted half, so every value
# the terminal returns is an `HTTP.Response`. `Val(false)` calls the handler as is, for
# `serialize = false`. A type parameter, so each pipeline compiles one branch.
_leaf(e::Types.RouteEndpoint, req::HTTP.Request, ::Val{true}) = Types.call_formatted(e, req)
_leaf(e::Types.RouteEndpoint, req::HTTP.Request, ::Val{false}) = e(req)

# `(r::Router)(req)`'s matched branch: `:route`, `:params` only when non-empty, then the handler.
# `@nospecialize`: the router hands the leaf back as `Any`, and a call that specializes on an `Any`
# argument is a dynamic call (#718).
function _route_call(req::HTTP.Request, @nospecialize(handler), route::String, params,
                     fmt::Val = Val(false))
    req.context[:route] = route
    isempty(params) || (req.context[:params] = params)
    handler isa Types.RouteEndpoint && return _leaf(handler, req, fmt)
    return _call_leaf(handler, req, route, fmt)
end

"""
    _call_leaf(handler, req, route) -> response

Call a matched leaf. Every leaf Nitro registers is a `Types.RouteEndpoint` (#718), alone or in a
`DeclaredMethodHandler`, or a `RetiredHeadHandler`, and each of those is a static call.

A leaf put on the router another way (a direct `HTTP.register!`) is refused with a `500`, never
called: routes are declared with `path()` (nitro-core §3), and a call to an arbitrary leaf is the
dynamic call `juliac --trim=safe` rejects. `serve` refuses to start with one on the router; this
covers `internalrequest` and a leaf added after `serve`.
"""
function _call_leaf(@nospecialize(handler), req::HTTP.Request, route::String, fmt::Val = Val(false))
    # The branches `_nitro_leaf` (src/core/registration.jl) accepts, each with its static call.
    handler isa Types.RouteEndpoint && return _leaf(handler, req, fmt)
    handler isa Types.DeclaredMethodHandler{Types.RouteEndpoint} && return _leaf(handler.handler, req, fmt)
    handler isa RetiredHeadHandler && return handler(req)
    return _refuse_foreign_leaf(req, route)
end

# Out of line, so the log record and the response it builds stay out of every matched request's code.
@noinline function _refuse_foreign_leaf(req::HTTP.Request, route::String)
    @error "Refusing a route handler that was not registered through Nitro. Declare routes with path() and urlpatterns()." route = route method = req.method
    # A trimmed build drops the record (#883): one line per route. `route` is the leaf's stored
    # path from `_gethandler` (`leaf.path`), never the request's target.
    Types._request_failure_line("refused a route handler not registered through path()", :unregistered_leaf, route)
    return Res.json(("message" => "500: Internal Server Error"), status = 500)
end

"""
    _method_not_allowed(r, misses, req[, allowed]) -> response

The app's `method_not_allowed` response, plus an `Allow` header listing what `req.target` does
answer (#281). `allowed` is that list when the caller already walked the tree for it; otherwise
it is computed here, and only if the header is actually added.

A custom one (`App(method_not_allowed = …)`, #625) still decides the response. `Allow` is added
only when it carries no `Allow` of its own, and it is added by building a new response: the
value is shared by every request it answers (nitro-core §4).
"""
function _method_not_allowed(r::HTTP.Router, misses::Types.MissResponses, req::HTTP.Request,
                             allowed::Nullable{Vector{String}} = nothing)
    res = misses.method_not_allowed
    HTTP.hasheader(res, "Allow") && return res
    list = allowed === nothing ? _allowed_methods(r, req.target) : allowed
    return add_response_headers(res, "Allow" => join(list, ", "))
end

"""
    _allowed_methods(r, target) -> Vector{String}

The methods `r` would serve at `target`, sorted. Built from HTTP.jl's route tree in two steps:

1. Collect the leaf methods at **every** node `target` reaches: exact, pattern-constrained
   variable, bare variable and `**`, in the order upstream `match` tries them. The router serves
   a method if *any* of those nodes has it, because `match` falls through to the next branch when
   one lacks it.
2. Keep a candidate only if upstream's own `match` resolves it to a leaf, and that leaf is neither
   a [`RetiredHeadHandler`](@ref) nor a `"*"` leaf. The list is then exactly what the router
   would serve, precedence included, rather than a second implementation of it.

`"*"` leaves are skipped in both steps. They take every method, so the router cannot vouch for
any one of them: the handler decides, and a static mount's catch-all is a `"*"` leaf that answers
`404` or `405` for what it cannot serve (#284). With a mount at `static` and a `POST` route at
`/{x}/a.txt`, a `POST /static/a.txt` resolves to the mount, so `POST` is not in the list. Step 2
drops nothing when `match` itself reported the mismatch: it returns a `"*"` leaf for any method
that reaches one, so such a target reaches none.

The segments are percent-decoded as upstream `gethandler` decodes them (HTTP 2.14, #868), by
upstream's own `_decode_segment`: the tree holds literal segments decoded, so a raw walk would
answer `405` for `/a%2F` beside a route `/a%252F` (stored `a%2F`) that `match` does not serve.

Reads HTTP.jl internals (`Router.routes`, the `Node`/`Leaf`/`Variable` fields, `match`,
`_route_variable_matches`, `_router_request_path`, `_decode_segment`). Each one is canaried in
test/http_internals_contract_tests.jl.
"""
function _allowed_methods(r::HTTP.Router, target::String)::Vector{String}
    path = HTTP.Handlers._router_request_path(target)
    raw = split(path, '/'; keepempty = false)
    segments = occursin('%', path) ? map(HTTP.Handlers._decode_segment, raw) : raw
    candidates = String[]
    _collect_leaf_methods!(candidates, r.routes, segments, 1)
    allowed = String[]
    for method in candidates
        leaf = HTTP.Handlers.match(r.routes, method, segments, 1)
        leaf isa HTTP.Handlers.Leaf && leaf.method != "*" &&
            !(leaf.handler isa RetiredHeadHandler) && push!(allowed, method)
    end
    return sort!(allowed)
end

function _collect_leaf_methods!(acc::Vector{String}, node::HTTP.Handlers.Node,
                                segments::Vector{SubString{String}}, i::Int)::Nothing
    if i > length(segments)
        for leaf in node.methods
            leaf.method == "*" || leaf.method in acc || push!(acc, leaf.method)
        end
        return nothing
    end
    segment = segments[i]
    for child in node.exact
        child.segment == segment && _collect_leaf_methods!(acc, child, segments, i + 1)
    end
    for child in node.conditional
        pattern = (child.segment::HTTP.Handlers.Variable).pattern::Regex
        HTTP.Handlers._route_variable_matches(pattern, segment) &&
            _collect_leaf_methods!(acc, child, segments, i + 1)
    end
    node.wildcard === nothing ||
        _collect_leaf_methods!(acc, node.wildcard::HTTP.Handlers.Node, segments, i + 1)
    node.doublestar === nothing ||
        _collect_leaf_methods!(acc, node.doublestar::HTTP.Handlers.Node, segments, length(segments) + 1)
    return nothing
end

# The `security_headers = nothing` layer: no headers, so a pass-through (#572). Shared by every
# pipeline; `SecurityHeaders` only ever reads its vector.
const NO_SECURITY_HEADERS = SecurityHeaders(Pair{String,String}[])

"""
    setupmiddleware(ctx; middleware = (), serialize, catch_errors, show_errors, access_log,
                    access_log_query, access_log_skip, security_headers) -> Function

Build the app-wide request pipeline: every layer `serve` installs, around `compose`'s route
selection and the router terminal.

**Its type is a function of the argument types alone** (#572), which is what lets `juliac --trim`
follow a request through it (docs/design/juliac-trim.md §3.2):

- the layers are nested by direct calls, not folded over a `Vector`, whose element type is `Any`;
- every framework layer is always installed, and a flag that turns one off makes it a
  pass-through, one predictable branch per request, rather than leaving it out. Leaving it out
  made the type depend on five runtime `Bool`s;
- user `middleware` is folded through a `Tuple`. A `Vector` is still accepted and converted once,
  here, which is dynamic. The `Tuple` form is the typed one.
"""
function setupmiddleware(ctx::App; middleware::Union{Tuple,Vector}=(), serialize::Bool=true, catch_errors::Bool=true, show_errors::Bool=true, access_log=false, access_log_query::Bool=false, access_log_skip::Union{Nothing,Function}=nothing, security_headers::Union{Nothing,SecurityHeaders}=nothing)::Function
    # `normalize_middleware`, NOT `process_middleware`: this runs once per `serve` but ONCE
    # PER CALL from `internalrequest`, so it must have no registration side effect. `serve`
    # registers explicitly, just before it calls this. (#68)
    #
    # In list order, NOT reversed: `compose` owns the order now and runs every level
    # top-down (#312). This `reverse` was the only thing that made the global list run
    # top-down, and route/router lists had no such step, so they ran bottom-up.
    #
    # A `Vector` becomes a `Tuple` here, once per pipeline. That conversion cannot be inferred,
    # so a `Vector` of middleware leaves the pipeline's type to runtime; only the `Tuple` form
    # keeps it predictable (#572).
    processed_middleware = Tuple(normalize_middleware(middleware))

    # Every layer below is built whatever the flags, and a disabled one passes the request
    # through (#572). The pipeline's type therefore does not depend on `serialize`,
    # `catch_errors`, `access_log`, `security_headers` or the prefix.
    # One value, typed `MissResponse` field by field, for both layers that answer a miss (#625).
    misses = Types.MissResponses(ctx.not_found, ctx.method_not_allowed)
    global_prefix_middleware = PrefixStripMiddleware(ctx.service.prefix[], misses)
    serializer = DefaultSerializer(catch_errors; show_errors, enabled = serialize)
    # The outer half of error handling (#256) -- see `ErrorBoundary`. Enabled exactly like the
    # serializer's catch: `serialize=false` still means Nitro runs no error or format layer at
    # all, and with `catch_errors=false` it would only rethrow, so both leave it a pass-through.
    error_boundary = ErrorBoundary(catch_errors; show_errors, enabled = serialize && catch_errors)
    # Accept `true` to enable; `nothing`/`false` (or the old logfmt value) disable it.
    access_log_middleware = AccessLogMiddleware(; log_query=access_log_query, skip=access_log_skip,
                                                enabled = access_log === true)
    # An empty `SecurityHeaders` adds nothing, and has the type a configured one has.
    security_layer = something(security_headers, NO_SECURITY_HEADERS)

    # `compose` is installed UNCONDITIONALLY (#71). The old gate here — install it only if
    # `custommiddleware` was already non-empty — was evaluated once, and `serve` calls this
    # once, so an app whose first per-route middleware was registered AFTER the server started
    # (Revise re-running `urlpatterns`, a runtime `include_routes`) never got `compose` at all
    # and that middleware silently never ran. The emptiness test now lives inside `compose`,
    # per request, where it also short-circuits straight to the handler — global middleware has
    # already run around it (#291) — BEFORE `gethandler`, so an app with no per-route middleware does strictly less routing
    # work here than the old compose branch did (one `gethandler`, not two). Since #80 the
    # matched path resolves once as well, so that contrast is with the PRE-#80 compose branch,
    # not with the other path through this pipeline today. Against the old
    # non-compose branch it costs one closure call, one acquire-load and an `isempty` per
    # request, and no extra allocation. (Deliberately no wall-clock figure: this comment already
    # carried one that went stale the moment `router_entry` was added below.)
    #
    # `processed_middleware` travels SIDEWAYS into `compose` rather than being spliced into the
    # list below: `compose` folds it around its route-selection step (#291), which lands it
    # outside route middleware and outside the serializer — the same effective position it
    # would hold at `compose`'s slot in this list, with the route chosen only after it has run.
    # Do NOT do both, or every global middleware runs twice.
    # `HTTP.Router` is a *callable struct*, not a `Function` — `HTTP.Handlers.Router <: Function`
    # is false. Three of the layers that can end up wrapping it are typed on `Function` and so
    # reject it outright: `_app_context_seed` below, and `foldlayers`/`buildmiddleware` in
    # src/routerhof.jl. (`DefaultSerializer`, `PrefixStripMiddleware`, `OriginFormMiddleware` and
    # user middleware are untyped and accept it fine.) So start the fold from an adapter rather
    # than the bare router.
    #
    # `serialize=false` is what exposes this, because the serializer is otherwise the thing that
    # wraps the router into a closure on the first fold step. On `serve` it used to survive by
    # luck — `access_log` defaults to true, and `AccessLogMiddleware` accepts the raw router —
    # while `internalrequest(...; serialize=false)`, which defaults `access_log` to false, threw
    # a `MethodError` out of `_app_context_seed` even before #71. Now that `compose` is always
    # installed it receives the accumulator directly, so without this adapter every
    # `serialize=false` app would fail at pipeline-construction time, before any request.
    #
    # The router and the miss responses are fixed at construction (`Service` and `App` are
    # immutable), so the entry holds both values rather than `ctx`, which saves a field-load chain
    # per request. `Service.router` is the concrete `NitroRouter`, so its type is concrete too
    # (#625). A named `Types.RouterEntry`, not a closure, so the serializer around it is the one
    # `Types.PipelineHandler` every route chain continues into (#718).
    router_entry = Types.RouterEntry(ctx.service.router, misses)

    # Innermost first, each layer wrapping the chain built so far. This used to be
    # `reduce(|>, [ … ])`: the same order, but over a `Vector` whose element type is `Any`, so
    # neither inference nor `juliac --trim` could say what the pipeline was (#572).
    return router_entry |>
        serializer |>
        # A route's chain is folded once, at registration, and continues through `RouteNext`
        # into the serializer above, which `compose` hands it on every request (#718). So
        # `catch_errors`/`show_errors`/`serialize` stay with THIS pipeline without travelling
        # into `compose` or into any cache key. Before #255 the cache lived on `ctx.service` and
        # the three had to be in its key, or a second `internalrequest` with different kwargs was
        # served the first one's chain (#79).
        compose(ctx.service, processed_middleware) |>
        global_prefix_middleware |>
        # Installed on every pipeline, prefix or not (#341): it makes `req.target` the path the
        # router will match, so a global gate keyed on the URL is not bypassed by `//admin/…`
        # or absolute-form. OUTSIDE the prefix strip, which only understands origin-form, so
        # `http://h/api/x` is reduced and then stripped rather than refused as a 404.
        OriginFormMiddleware() |>
        # Outside every layer that can throw, inside the access log so that log line records
        # the 500 this produces (#256).
        error_boundary |>
        # `serve(security_headers = …)` (#402). Outside every layer that builds its own response
        # -- the error boundary's 500, OriginForm's 400, the prefix strip's 404 -- so an app that
        # opts in gets the headers on all of them, not only on what comes back through `compose`.
        # The 400 is a shared `const` and the 404 the app's shared `not_found` (#650);
        # `SecurityHeaders` rebuilds, never mutates.
        security_layer |>
        access_log_middleware |>
        _app_context_seed(ctx)
end

# NOTE on STREAMING response bodies (#41). This runs the whole pipeline *minus* the socket layer,
# so it never reaches `_write_response_body!` — which is what drains and closes a streaming body.
# A handler or mount that streams (`Res.file(req, path)` over 8 MiB or with `stream=true`, or a
# mounted file above `stream_threshold`) therefore hands back a response whose body is an OPEN cursor, and the caller
# owns it: drain it with `HTTP.body_read!` until it reports 0, or call `HTTP.body_close!`. Until
# then the file handle stays open, which on Windows also blocks deleting the file. Over a real
# socket none of this applies — the write path always closes.
function internalrequest(ctx::App, req::HTTP.Request; middleware::Union{Tuple,Vector}=(), serialize::Bool=true, catch_errors=true, context=missing,
                         security_headers::Union{Nothing,SecurityHeaders}=nothing)::HTTP.Response
    # Loopback only when the request carries no address (#330). Overwriting one handed every
    # internal call the one address loopback-trusting checks accept, including a call made on
    # behalf of an outside client whose own address was already on the request.
    #
    # Unlike the app context below, this is deliberately conditional, and so a reused request
    # object keeps the address a previous call left on it. That cannot raise privilege: loopback
    # is the most trusted value it could otherwise have had.
    getip(req) === nothing && setip!(req, IPv4("127.0.0.1"))

    # Stamp the per-call override onto THIS REQUEST, never onto `ctx.app_context[]` (#31).
    #
    # The old shape was save / overwrite the shared `Ref` / restore in a `finally`. Because
    # `serve()` dispatches every request on `Threads.@spawn` and `_app_context_seed` read that
    # same cell per request, any live request entering the pipeline inside the window was
    # seeded with THIS caller's context — `getcontext(req)` then returned the wrong tenant's
    # object for that request's whole lifetime. Worse, `old_ctx` was snapshotted without
    # synchronisation, so two overlapping calls clobbered the original permanently: the second
    # `finally` wrote back whatever the first had installed.
    #
    # Carrying it on the request removes the window by construction rather than narrowing it —
    # there is no shared mutable state left for a concurrent request to observe. Regression:
    # test/appcontext_race_tests.jl.
    # ALWAYS stamp, even with no override — the value is then just what `_app_context_seed`
    # would have supplied. Writing unconditionally is what makes the outcome independent of
    # whatever the caller's `req` was already carrying.
    #
    # The conditional version of this leaked: `_app_context_seed` seeds only when the key is
    # absent, so re-running a request object that had picked up an override on an earlier call
    # kept the STALE context instead of resolving to the server's. That is the same class of
    # defect this commit exists to remove — a request observing a context that is not its own —
    # just reached by reuse rather than by a data race. Covered by the "a reused request object
    # does not inherit a previous call's context" item in test/appcontext_race_tests.jl.
    req.context[REQUEST_CONTEXT_KEY] = ismissing(context) ? ctx.app_context[] : Context(context)

    # A request a route chain is still running on (a middleware that calls `internalrequest` with
    # its own `req`) carries that chain's stash, and the call below writes its own over it. Put the
    # outer one back, so that when the chain continues, its `RouteNext` goes on into ITS pipeline,
    # with its settings, and its terminal checks the route the chain was chosen for (#718).
    outer = get(req.context, Types.ROUTE_RESOLUTION_KEY, nothing)
    pipeline = setupmiddleware(ctx; middleware, serialize, catch_errors, security_headers)
    if outer === nothing
        _begin_internal_request!(req)
        try
            return _run_pipeline(pipeline, req)
        finally
            _end_internal_request!(req)
        end
    end
    try
        return _run_pipeline(pipeline, req)
    finally
        req.context[Types.ROUTE_RESOLUTION_KEY] = outer
    end
end

# A request object run through `internalrequest` again starts with no cancellation state (#662):
# the previous run's has ended, and kept, it would hide every cause from this run. Stored as
# `nothing`, which `_cancel_state` reads as absent (`RequestContext` has no `delete!`); a task that
# still holds the previous run's token keeps that object, and it keeps reading `:completed`.
function _begin_internal_request!(req::HTTP.Request)::Nothing
    state = get(req.context, REQUEST_CANCEL_STATE_KEY, nothing)
    state isa CancelToken && state.stream === nothing && (@atomic state.ended) &&
        (req.context[REQUEST_CANCEL_STATE_KEY] = nothing)
    return nothing
end

# The request is over (#662): a `cancel_token(req)` a task still holds reads `:completed` from now
# on. Only for a request with no stream, whose end nothing else marks (a served request's is its
# stream's `write_closed`), and only when no outer chain is still running on it: a middleware that
# re-runs its own request through `internalrequest` after routing takes the `outer` branch above,
# which leaves the request alone. One that does it BEFORE routing (a global middleware) is not
# told apart: its inner run ends the state, and the outer handler then reads only causes settled
# before that.
function _end_internal_request!(req::HTTP.Request)::Nothing
    state = get(req.context, REQUEST_CANCEL_STATE_KEY, nothing)
    state isa CancelToken && state.stream === nothing && _mark_ended!(state)
    return nothing
end

# The pipeline's call (#737). The pipeline's type is fully known (#572), so a caller whose request
# is inferred as the abstract `HTTP.Request`, such as a closure over a global or a struct field,
# inferred every layer for that abstract type the first time it compiled: 75-170 ms, where the
# same call on a concrete request reuses what `serve` already compiled.
#
# So the two request types the transport builds keep a direct call, and any other goes through an
# inference barrier. Inference over the abstract type sees these three methods: the two concrete
# ones are what a served app has already compiled, and the third stops at one dynamic call. A
# barrier on every call made `internalrequest` ~8% slower on a concrete request. The `--trim`
# image does not reach this: `serve`'s path calls the pipeline directly.
_run_pipeline(pipeline, req::Types.EmptyRequest) = pipeline(req)::HTTP.Response
_run_pipeline(pipeline, req::Types.BytesRequest) = pipeline(req)::HTTP.Response
_run_pipeline(pipeline, req::HTTP.Request) = (Base.inferencebarrier(pipeline)(req))::HTTP.Response

"""
    Nitro.precompile_request(method, target; headers = [], body = nothing) -> HTTP.Request

Build a request for a precompile workload: an `@compile_workload` block that runs requests
through `internalrequest`. The request has exactly the type a served request has, because it is
built by the same function the transport builds every request with: a `Request{HTTP.EmptyBody}`
when there is no body (`nothing`, `""` or no bytes), a `Request{HTTP.BytesBody{Vector{UInt8}}}`
otherwise.

That type is the point. `HTTP.Request(method, target, headers, body::String)` gives a
`Request{HTTP.BytesBody{Base.CodeUnits{UInt8, String}}}`, which no socket delivers: a workload
that sends it compiles the body parsing, the typed extractors and the route's handler for that
type, and the first served request compiles them again for the type the transport builds (#921).

`headers` is anything `HTTP.Headers` accepts: a vector of pairs, a dict, or `HTTP.Headers`.
`body` is a string or bytes, and is copied, as are the headers, so the request shares nothing
with the caller.

Public, not exported: call it as `Nitro.precompile_request`.

# Example

```julia
@compile_workload begin
    Nitro.precompile_server(app; server_options()...)
    req = Nitro.precompile_request("POST", "/items/validated";
                                   headers = ["Content-Type" => "application/json"],
                                   body = \"\"\"{"name":"widget","category":"tools","quantity":3}\"\"\")
    Nitro.internalrequest(app, req)
end
```
"""
function precompile_request(method::AbstractString, target::AbstractString;
                            headers = Pair{String, String}[],
                            body::Union{Nothing, AbstractString, AbstractVector{UInt8}} = nothing)::HTTP.Request
    bytes = body === nothing ? UInt8[] :
            body isa AbstractString ? Vector{UInt8}(String(body)) : Vector{UInt8}(body)
    # `Vector{UInt8}(::String)` copies the string's bytes; a `Vector{UInt8}` argument is copied by
    # the constructor too, so a caller that reuses its buffer cannot change a request it built.
    return _transport_request(String(method), String(target), HTTP.Headers(headers), HTTP.Headers(),
                              bytes, nothing, UInt8(1), UInt8(1), false, HTTP.RequestContext())
end
