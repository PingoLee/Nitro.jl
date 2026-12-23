# ── Middleware pipeline assembly ────────────────────────────────────────────────
# Builds the per-request chain, and runs one request through it in-process.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

# Outermost wrapper: it stores the pipeline's `RequestScope` on the request (`RequestState.scope`,
# #1073), so everything that runs on the request -- global/custom middleware, per-route
# middleware, the handler, and any task the handler hands `req` to -- reads the pipeline's app
# (#308), field cap (#327), run's shutdown signal (#466, #815) and app context (#31) from the
# request. Runs before any other middleware, so the scope is there from the very first hook.
#
# The scope is built ONCE, here, outside the per-request closure, so the store is one pointer
# write and allocates nothing. It used to be bound with `@with Constants.REQUEST_SCOPE => scope`
# for the request's dynamic extent, which built a fresh dynamic scope per request (5 allocations),
# and was the minimal trimmed app's two rows here: the `ScopedValue` insert hashes a key of the
# abstract type `AbstractScopedValue`. Unlike the binding, the field is not restored when the
# pipeline returns: a request is run by one pipeline, and `internalrequest`, the one entry that can
# run a second pipeline on a request already in one, puts the outer scope back itself.
#
# The app context is the scope's CELL (`context_cell`), not a copy: the app's own
# `App.app_context`, which `serve` writes once at startup, so a pipeline built before `serve` still
# sees it (#993), or a cell `internalrequest(context = …)` made for its one call. It used to be
# read here and stamped on every request, which cost the request's state a field (#1073).
#
# The closure captures the scope, which holds the `App` by reference, never the `App` by value
# (#993): the `App` captured by value made the served path pay for the `App`'s size, and #989's two
# denial-factory fields alone cost every request about 30 ns, with the same compiled code.
#
# `_request_scope` is the one place an app's scope is built: here, once per pipeline, and in
# `test_request`, which gives a request built for a handler's unit test the scope this pipeline
# would (#1095).
_request_scope(ctx::App, context_cell::Base.RefValue{Any}, show_errors::Bool = true)::Constants.RequestScope =
    Constants.RequestScope(ctx, ctx.service.max_fields, ctx.service.max_json_fields,
                           ctx.service.shutting_down[], context_cell, show_errors)

function _app_context_seed(ctx::App, context_cell::Base.RefValue{Any} = ctx.app_context;
                           show_errors::Bool = true)
    scope = _request_scope(ctx, context_cell, show_errors)
    return function(handler::Function)
        return function(req::Request)
            _state(req).scope = scope
            return handler(req)
        end
    end
end

"""
    _dispatch_resolved(r, misses, req) -> response

The pipeline's innermost layer: dispatch `req` to its handler, reusing the lookup `compose`
already did when there is one (#80).

`compose` (src/routerhof.jl) must resolve the route (`_gethandler`) before it can key the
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
function _dispatch_resolved(r::Types.NitroRouter, misses::Types.MissResponses, req::Request,
                            fmt::Val = Val(false))
    st = _state(req)
    res = st.route_resolution
    if res !== nothing && res.router === r
        if res.method === req.method && res.target === req.target
            st.route = res.route
            isempty(res.params) || (st.params = res.params)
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
function _route_rerouted(r::Types.NitroRouter, misses::Types.MissResponses, req::Request,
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
    return Util._refused(Res.json(("message" => "500: Internal Server Error"), status = 500), req, :internal)
end

"""
    _route_unresolved(r, misses, req) -> response

HTTP.jl's `(r::Router)(req)` (`http_handlers.jl`), the terminal Nitro's route tree replaced (#966),
except that the lookup is [`RouterHOF._gethandler`](@ref), with its exact-route fast path (#445), that
a miss is answered with the app's `misses` rather than the router's own `_404`/`_405` (#625), and
for how it answers a method mismatch (#281):

- **A `405` carries `Allow`**, which RFC 9110 §15.5.6 requires. HTTP.jl's `default405` sends a
  bare `Response(405)`. See [`_method_not_allowed`](@ref).
- **A method mismatch that the lookup reports as a miss is a `405`, not a `404`.** `_match_route`,
  as HTTP.jl's `match` did, overwrites its `anymissing` flag on every branch it tries, so a later branch that finds nothing
  hides an earlier one that found the path under another method. With `/users/me` (GET) and
  `/users/{name}/posts` registered, `POST /users/me` came back `404`. A `nothing` from the lookup
  is therefore re-checked against the route tree, and it is a `405` when the path has any method
  there. That costs one walk of the target's branches on each `404`, the same order of work as
  the lookup that produced it.

The matched branch keeps HTTP.jl's order (`:route`, `:params` only when non-empty, then the
handler) for the reason `_dispatch_resolved`'s fast branch gives.
"""
function _route_unresolved(r::Types.NitroRouter, misses::Types.MissResponses, req::Request,
                           fmt::Val = Val(false))
    handler, route, params = RouterHOF._gethandler(r, req)
    (handler === nothing || handler === missing) && return _route_miss(r, misses, req, handler)
    return _route_call(req, handler, route, params, fmt)
end

# A miss is answered with the app's value itself, shared by every request it answers: the loop's
# write never mutates what it sends (nitro-core §4; HTTP.jl's server needed a copy, #628). Until
# #628 each miss copied it here (#625). The body is shared either way, which is why `App` holds
# only the resendable ones (`Types.MissResponse`).
#
# `gethandler` found no leaf: `nothing` is a miss, `missing` a method mismatch. See
# `_route_unresolved` for why a `nothing` can still be a 405.
function _route_miss(r::Types.NitroRouter, misses::Types.MissResponses, req::Request,
                     handler::Union{Nothing,Missing})
    _mark_route_miss!(req)   # what `route_missed` reads (#401)
    if handler === nothing
        allowed = _allowed_methods(r, req.target)
        return isempty(allowed) ? misses.not_found :
                                  _method_not_allowed(r, misses, req, allowed)
    end
    return _method_not_allowed(r, misses, req)
end

(e::Types.RouterEntry)(req::Request) = _dispatch_resolved(e.router, e.misses, req)

# `fmt` says whether the pipeline serializes. `Val(true)` comes only from the serializer
# (`_formatted_response`): the leaf is then called through its formatted half, so every value
# the terminal returns is a `Response`. `Val(false)` calls the handler as is, for
# `serialize = false`. A type parameter, so each pipeline compiles one branch.
_leaf(e::Types.RouteEndpoint, req::Request, ::Val{true}) = Types.call_formatted(e, req)
_leaf(e::Types.RouteEndpoint, req::Request, ::Val{false}) = e(req)

# `(r::Router)(req)`'s matched branch: `route`, `params` only when non-empty, then the handler.
# `@nospecialize`: the router hands the leaf back as `Any`, and a call that specializes on an `Any`
# argument is a dynamic call (#718).
function _route_call(req::Request, @nospecialize(handler), route::String, params,
                     fmt::Val = Val(false))
    st = _state(req)
    st.route = route
    isempty(params) || (st.params = params)
    handler isa Types.RouteEndpoint && return _leaf(handler, req, fmt)
    return _call_leaf(handler, req, route, fmt)
end

"""
    _call_leaf(handler, req, route) -> response

Call a matched leaf. Every leaf Nitro registers is a `Types.RouteEndpoint` (#718), alone or in a
`DeclaredMethodHandler`, or a `RetiredHeadHandler`, and each of those is a static call.

A leaf put on the router another way (a direct `Types.register_route!`) is refused with a `500`, never
called: routes are declared with `path()` (nitro-core §3), and a call to an arbitrary leaf is the
dynamic call `juliac --trim=safe` rejects. `serve` refuses to start with one on the router; this
covers `internalrequest` and a leaf added after `serve`.
"""
function _call_leaf(@nospecialize(handler), req::Request, route::String, fmt::Val = Val(false))
    # The branches `_nitro_leaf` (src/core/registration.jl) accepts, each with its static call.
    handler isa Types.RouteEndpoint && return _leaf(handler, req, fmt)
    handler isa Types.DeclaredMethodHandler{Types.RouteEndpoint} && return _leaf(handler.handler, req, fmt)
    handler isa RetiredHeadHandler && return handler(req)
    return _refuse_foreign_leaf(req, route)
end

# Out of line, so the log record and the response it builds stay out of every matched request's code.
@noinline function _refuse_foreign_leaf(req::Request, route::String)
    @error "Refusing a route handler that was not registered through Nitro. Declare routes with path() and urlpatterns()." route = route method = req.method
    # A trimmed build drops the record (#883): one line per route. `route` is the leaf's stored
    # path from `_gethandler` (`leaf.path`), never the request's target.
    Types._request_failure_line("refused a route handler not registered through path()", :unregistered_leaf, route)
    return Util._refused(Res.json(("message" => "500: Internal Server Error"), status = 500), req, :internal)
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
function _method_not_allowed(r::Types.NitroRouter, misses::Types.MissResponses, req::Request,
                             allowed::Nullable{Vector{String}} = nothing)
    res = misses.method_not_allowed
    Messages.hasheader(res, "Allow") && return res
    list = allowed === nothing ? _allowed_methods(r, req.target) : allowed
    return add_response_headers(res, "Allow" => join(list, ", "))
end

"""
    _allowed_methods(r, target) -> Vector{String}

The methods `r` would serve at `target`, sorted. Built from the route tree in two steps:

1. Collect the methods at **every** node `target` reaches: exact, pattern-constrained variable,
   bare variable and `**`, in the order the lookup tries them. Each node keeps the sorted methods
   of its leaves, `"*"` excepted (`RouteNode.allow`), so this reads them rather than walking the
   leaves. The router serves a method if *any* of those nodes has it, because the lookup falls
   through to the next branch when one lacks it.
2. Keep a candidate only if the lookup itself (`_match_route`) resolves it to a leaf, and that leaf
   is neither a [`RetiredHeadHandler`](@ref) nor a `"*"` leaf. The list is then exactly what the
   router would serve, precedence included, rather than a second implementation of it.

`"*"` leaves are skipped in both steps. They take every method, so the router cannot vouch for
any one of them: the handler decides, and a static mount's catch-all is a `"*"` leaf that answers
`404` or `405` for what it cannot serve (#284). With a mount at `static` and a `POST` route at
`/{x}/a.txt`, a `POST /static/a.txt` resolves to the mount, so `POST` is not in the list.

The segments are percent-decoded as the lookup decodes them (#868): the tree holds literal
segments decoded, so a raw walk would answer `405` for `/a%2F` beside a route `/a%252F` (stored
`a%2F`) that the lookup does not serve.
"""
function _allowed_methods(r::Types.NitroRouter, target::String)::Vector{String}
    _, segments = Types._route_segments(target)
    candidates = String[]
    _collect_leaf_methods!(candidates, r.routes, segments, 1)
    allowed = String[]
    for method in candidates
        leaf = Types._match_route(r.routes, method, segments, 1)
        leaf isa Types.RouteLeaf && leaf.method != "*" &&
            !(leaf.handler isa RetiredHeadHandler) && push!(allowed, method)
    end
    return sort!(allowed)
end

function _collect_leaf_methods!(acc::Vector{String}, node::Types.RouteNode,
                                segments::AbstractVector, i::Int)::Nothing
    if i > length(segments)
        for method in node.allow
            method in acc || push!(acc, method)
        end
        return nothing
    end
    segment = segments[i]
    child = Types._exact_child(node.exact, segment)
    child === nothing || _collect_leaf_methods!(acc, child, segments, i + 1)
    for child in node.conditional
        pattern = (child.segment::Types.RouteVariable).pattern::Regex
        Types._variable_matches(pattern, segment) &&
            _collect_leaf_methods!(acc, child, segments, i + 1)
    end
    node.wildcard === nothing ||
        _collect_leaf_methods!(acc, node.wildcard::Types.RouteNode, segments, i + 1)
    node.doublestar === nothing ||
        _collect_leaf_methods!(acc, node.doublestar::Types.RouteNode, segments, length(segments) + 1)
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
function setupmiddleware(ctx::App; middleware::Union{Tuple,Vector}=(), serialize::Bool=true, catch_errors::Bool=true, show_errors::Bool=true, access_log=false, access_log_query::Bool=false, access_log_skip::Union{Nothing,Function}=nothing, security_headers::Union{Nothing,SecurityHeaders}=nothing,
                         context_cell::Base.RefValue{Any}=ctx.app_context)::Function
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
    # A router was a *callable struct*, not a `Function` (HTTP.jl's was; `NitroRouter` is not
    # callable at all). Three of the layers that can end up wrapping it are typed on `Function` and so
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
        # `context_cell` is internal: `internalrequest(context = …)` passes a cell of its own (#31).
        _app_context_seed(ctx, context_cell; show_errors)
end

# NOTE on STREAMING response bodies (#41). This runs the whole pipeline *minus* the socket layer,
# so it never reaches `_write_response_body!` — which is what drains and closes a streaming body.
# A handler or mount that streams (`Res.file(req, path)` over 8 MiB or with `stream=true`, or a
# mounted file above `stream_threshold`) therefore hands back a response whose body is an OPEN cursor, and the caller
# owns it: drain it with `Messages.body_read!` until it reports 0, or call `Messages.body_close!`. Until
# then the file handle stays open, which on Windows also blocks deleting the file. Over a real
# socket none of this applies — the write path always closes.
function internalrequest(ctx::App, req::Request; middleware::Union{Tuple,Vector}=(), serialize::Bool=true, catch_errors=true, context=missing,
                         security_headers::Union{Nothing,SecurityHeaders}=nothing)::Response
    # Loopback only when the request carries no address (#330). Overwriting one handed every
    # internal call the one address loopback-trusting checks accept, including a call made on
    # behalf of an outside client whose own address was already on the request.
    #
    # Unlike the app context below, this is deliberately conditional, and so a reused request
    # object keeps the address a previous call left on it. That cannot raise privilege: loopback
    # is the most trusted value it could otherwise have had.
    getip(req) === nothing && setip!(req, IPv4("127.0.0.1"))
    ctx.service.streams_body[] && _mark_streamed!(ctx, req)

    # The per-call override goes in a cell of THIS CALL's own (#31), handed to the pipeline it
    # builds, never into `ctx.app_context[]`.
    #
    # The old shape was save / overwrite the shared `Ref` / restore in a `finally`. Because
    # `serve()` dispatches every request on `Threads.@spawn` and every request read that same
    # cell, any live request entering the pipeline inside the window was seeded with THIS
    # caller's context — `getcontext(req)` then returned the wrong tenant's object for that
    # request's whole lifetime. Worse, `old_ctx` was snapshotted without synchronisation, so two
    # overlapping calls clobbered the original permanently: the second `finally` wrote back
    # whatever the first had installed. Regression: test/appcontext_race_tests.jl.
    #
    # The pipeline built below is this call's alone, and it stores its scope, with this cell, on
    # the request whatever the request already carried. So a request object re-run here never
    # keeps a previous call's override ("a reused request object does not inherit a previous
    # call's context", test/appcontext_race_tests.jl), and with no override the call reads the
    # app's own cell, as a served request does (#1073: the context lives in the pipeline's
    # scope, not on the request).
    cell = ismissing(context) ? ctx.app_context : _context_cell(context)

    # A request a route chain is still running on (a middleware that calls `internalrequest` with
    # its own `req`) carries that chain's stash, and the call below writes its own over it. Put the
    # outer one back, so that when the chain continues, its `RouteNext` goes on into ITS pipeline,
    # with its settings, and its terminal checks the route the chain was chosen for (#718).
    #
    # The same holds for the pipeline's scope (#1073): the pipeline below stores ITS scope on the
    # request, and a middleware that called this with its own `req` must get its own app, field
    # cap, shutdown signal and app context back when its chain continues. That is what `@with` used to give by
    # construction, with the scope bound for the call's extent; the field needs it put back. Done
    # on both paths, so a request reused after the call reads what it read before it.
    st = _state(req)
    outer = st.route_resolution
    outer_scope = st.scope
    pipeline = setupmiddleware(ctx; middleware, serialize, catch_errors, security_headers,
                               context_cell = cell)
    if outer === nothing
        _begin_internal_request!(req)
        try
            return _run_pipeline(pipeline, req)
        finally
            st.scope = outer_scope
            _end_internal_request!(req)
        end
    end
    try
        return _run_pipeline(pipeline, req)
    finally
        st.route_resolution = outer
        st.scope = outer_scope
    end
end

# A request object run through `internalrequest` again starts with no cancellation state (#662):
# the previous run's has ended, and kept, it would hide every cause from this run. The field goes
# back to `nothing`, which `_cancel_state` reads as absent; a task that still holds the previous
# run's token keeps that object, and it keeps reading `:completed`.
function _begin_internal_request!(req::Request)::Nothing
    st = _state(req)
    state = st.cancel
    state !== nothing && state.peer === nothing && (@atomic state.ended) && (st.cancel = nothing)
    return nothing
end

# The request is over (#662): a `cancel_token(req)` a task still holds reads `:completed` from now
# on. Only for a request with no stream, whose end nothing else marks (a served request's is its
# stream's `write_closed`), and only when no outer chain is still running on it: a middleware that
# re-runs its own request through `internalrequest` after routing takes the `outer` branch above,
# which leaves the request alone. One that does it BEFORE routing (a global middleware) is not
# told apart: its inner run ends the state, and the outer handler then reads only causes settled
# before that.
function _end_internal_request!(req::Request)::Nothing
    state = _state(req).cancel
    state !== nothing && state.peer === nothing && _mark_ended!(state)
    return nothing
end

# The pipeline's call (#737). `Request` is one concrete type since #1049 step 5b, so every caller's
# request is inferred concrete and the call is direct. (With HTTP.jl's `Request{B}`, a caller that
# held the abstract type inferred every layer for it, 75-170 ms on first compile, and went through an
# inference barrier here.)
_run_pipeline(pipeline, req::Request) = pipeline(req)::Response

"""
    Nitro.precompile_request(method, target; headers = [], body = nothing) -> Request

Build a request for a precompile workload: an `@compile_workload` block that runs requests
through `internalrequest`. The request is built by the same function the transport builds every
served request with (`_transport_request`), so it is what a socket delivers, field for field.

Since #1049 step 5b `Request` is one concrete type, so `Request(method, target, headers, body)`
compiles the same code; this function remains the way to build a request exactly as the transport
does (its body adopted as bytes, no trailers). Until then it was the only way to get the served
request's type: HTTP.jl's `Request` was parametric on its body (#921).

`headers` is anything `Headers` accepts: a vector of pairs, a dict, or `Headers`.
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
                            body::Union{Nothing, AbstractString, AbstractVector{UInt8}} = nothing)::Request
    bytes = body === nothing ? UInt8[] :
            body isa AbstractString ? Vector{UInt8}(String(body)) : Vector{UInt8}(body)
    # `Vector{UInt8}(::String)` copies the string's bytes; a `Vector{UInt8}` argument is copied by
    # the constructor too, so a caller that reuses its buffer cannot change a request it built.
    return _transport_request(String(method), String(target), Headers(headers), nothing,
                              bytes, nothing, UInt8(1), UInt8(1), false)
end

"""
    Nitro.test_request(app, method, target; headers = [], body = nothing,
                       context = missing, user = nothing) -> Request

Build a request for a handler's **unit test**: the request `app`'s pipeline would hand the handler,
without running the pipeline (#1095). Call the handler with it directly:

```julia
req = Nitro.test_request(app, "POST", "/items";
                         headers = ["Content-Type" => "application/json"],
                         body = \"\"\"{"name":"widget"}\"\"\",
                         context = AppConfig(env = "test"),
                         user = Dict("sub" => "user-1"))
resp = ItemHandlers.create_item(req)
```

- The request is built as the transport builds a served one ([`Nitro.precompile_request`](@ref Nitro.Core.precompile_request));
  `headers` and `body` are copied, so the request shares nothing with the caller.
- It carries `app`'s scope: its field cap (`serve(max_fields = …)`) and its app context, so
  [`getcontext`](@ref) reads what a served request of `app` would. `context` replaces the context
  **for this request only**, through [`setcontext!`](@ref): the app's own context is never written.
- `user` is set through [`setuser!`](@ref), as an authentication middleware would. Nothing
  verifies it: a unit test vouches for the caller itself.
- Its client address ([`getip`](@ref)) is `127.0.0.1`, as for [`internalrequest`](@ref Nitro.internalrequest).

Nothing else runs: no middleware, no guard, no session, no route match, so path parameters are
not bound ([`getparams`](@ref) returns `nothing`) and a handler that takes its path parameters as arguments
is called with them. To test a route with its middleware and guards, build the request with
`Request(...)` and run it through [`internalrequest`](@ref Nitro.internalrequest).

Throws an `ArgumentError` for an empty `method` or `target`, or a `body` that is not a string,
bytes or `nothing`.

Public, not exported: call it as `Nitro.test_request`.
"""
function test_request(app::App, method::AbstractString, target::AbstractString;
                      headers = Pair{String, String}[], body = nothing, context = missing,
                      user = nothing)::Request
    isempty(method) && throw(ArgumentError("test_request: method must not be empty"))
    isempty(target) && throw(ArgumentError("test_request: target must not be empty"))
    body isa Union{Nothing, AbstractString, AbstractVector{UInt8}} || throw(ArgumentError(
        "test_request: body must be a string, bytes or `nothing`; got a $(typeof(body))"))
    req = precompile_request(method, target; headers, body)
    # The app's own scope, as its pipeline stores it: the app's context cell is shared here and
    # only ever read. A per-request `context` gets a cell of its own, through `setcontext!`.
    _state(req).scope = _request_scope(app, app.app_context)
    ismissing(context) || setcontext!(req, context)
    user === nothing || setuser!(req, user)
    setip!(req, IPv4("127.0.0.1"))
    return req
end
