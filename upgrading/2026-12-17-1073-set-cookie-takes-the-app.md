## `set_cookie!(res, …)` without an app is gone: write `set_cookie!(app, res, …)`

- **Version**: Unreleased
- **Nitro ref**: #1073; `src/methods.jl` (`get_cookie(req, …)`), `src/core/pipeline.jl`
  (`_app_context_seed`), `src/constants.jl` (`RequestScope`); `test/cookies_tests.jl`
- **Recorded**: 2026-12-17
- **Severity**: breaking. A call to `set_cookie!(res, name, value; …)` with no app throws a
  `MethodError`.

### What changed

`set_cookie!(res, name, value; …)`, the form with no `App`, is deleted. The way to set a cookie is
`set_cookie!(app, res, name, value; …)`, with the app whose cookie configuration (its
`secret_key`, its defaults) applies: the explicit-`App` direction of #31.

That form found the serving app through a task-local binding, `REQUEST_SCOPE`, which the pipeline
entered with `@with` around every request (#308). #1073 moved what that binding carried onto the
request itself, because the `@with` cost five allocations on every request and was the minimal
trimmed app's two verifier rows. A `Response` carries no request, so this one form was left with
nothing to read.

`get_cookie(req, name, …)` without an app stays: it reads the serving app from the request. A
request no pipeline has run (one a test or a script built) reads the global app, as outside a
request before.

**What a spawned task sees changed too.** A task the handler spawns used to inherit the serving app
and the `serve(max_fields = …)` field cap through that binding. It no longer inherits anything: it
gets them from the request it is handed, so `get_cookie(req, …)`, `getjson(req)`, `getform(req)`
and the other accessors called with `req` in that task behave as in the handler. A parser called
with text and no request, such as `json_bind(T, text)`, or a path or query value parsed on its own
(`parseparam`), uses `DEFAULT_MAX_FIELDS` (1000), whatever the app's cap.

### What does not change

- `set_cookie!(app, res, …)`, `get_cookie(app, req, …)`, `get_cookie(req, …)`, `configcookies`,
  and the cookies Nitro's own middleware writes.
- The #308 rule: the cookie configuration is the serving app's, never the global app's by accident.
  `serve(app)` still warns once when a key sits on the global app and the served app has none.

### Who this affects

Code that writes a cookie with `set_cookie!` and passes a response, not an app, first: in a
handler, a middleware, or a test.

### How to find the calls to migrate

```bash
rg -n 'set_cookie!\((res|resp|response|r)\b' <app>/src <app>/test
```

A hit whose first argument is a response, not an `App`, is the case to fix. Also check a task the
handler spawns that reads a cookie, the request's JSON or its form through a captured value other
than `req`.

### Migrate your app

```julia
# Before
function login(req)
    res = Res.json(Dict("ok" => true))
    set_cookie!(res, "theme", "dark"; maxage = 86400)
    return res
end

# After: the App the route is registered on
function login(req)
    res = Res.json(Dict("ok" => true))
    set_cookie!(app, res, "theme", "dark"; maxage = 86400)
    return res
end
```

An app still on the argument-less API (`serve()` with no `App`) has no app value of its own to
pass. Move it to an explicit `App` (`app = App(mod = @__MODULE__)`, the handle since #31). Until
then, `Nitro.CONTEXT[]` is the app that API serves, an internal name rather than API:
`set_cookie!(Nitro.CONTEXT[], res, "theme", "dark")`.
