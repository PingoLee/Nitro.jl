## The app's router is Nitro's own route tree, no longer an `HTTP.Router`

- **Version**: Unreleased
- **Nitro ref**: #966 (stage 1 of #964); `src/routetree.jl` (new: `NitroRouter`, `RouteNode`,
  `RouteLeaf`, `register_route!`, `route_lookup`), `src/routerhof.jl` (`_gethandler`),
  `src/core/pipeline.jl` (`_allowed_methods`), `src/core/registration.jl`;
  `test/route_tree_differential_tests.jl`
- **Recorded**: 2026-12-04
- **Severity**: breaking, only for code that used HTTP.jl's router API on an app's router. Routes
  declared with `path()`, `urlpatterns()` and `include_routes()` match exactly as before.

### What changed

`app.service.router` (a `NitroRouter`) used to be an `HTTP.Router`, and every route was registered
with `HTTP.register!`. It is now Nitro's own route tree, with HTTP.jl's matching rules: the same
precedence (exact, pattern variable, variable or `*`, then `**`), the same percent-decoding of
segments, the same `"*"` leaves, the same `404`/`405` answers with `Allow`. `getparams(req)` reads
the path parameters as before. (At this step they were still kept under `req.context[:params]`,
where `HTTP.getparams(req)` and `HTTP.getroute(req)` read them too; since #1049, in the same
train, a request has no `context`: see the entry *Nitro no longer reads `req.context`*.)

What is gone is HTTP.jl's router API on it: `HTTP.register!(app.service.router, …)` and
`HTTP.Handlers.gethandler(app.service.router, …)` are a `MethodError`, and the router has no
`HTTP.Router` fields. A route registered with `HTTP.register!` was already refused when `serve`
started (#718), and answered `500` under `internalrequest`, so only code that read the router's
internals, or registered a route that way and never served it, notices.

### How to find the calls to migrate

```bash
rg -n 'HTTP\.(register!|Handlers\.gethandler|Handlers\.match)\(|service\.router' <app>/src <app>/test
```

### Migrate your app

```julia
# ✗ before: a route put on the app's router directly
HTTP.register!(app.service.router, "GET", "/raw", handler)

# ✓ after: declared and registered through Nitro
urlpatterns(app, "", path("/raw", handler; method = "GET"))
```
