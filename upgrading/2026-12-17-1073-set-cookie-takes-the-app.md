## `set_cookie!(res, …)` is gone: write `set_cookie!(req, res, …)` or `set_cookie!(app, res, …)`

- **Version**: Unreleased
- **Nitro ref**: #1073; `src/methods.jl` (`get_cookie(req, …)`), `src/core/pipeline.jl`
  (`_app_context_seed`), `src/constants.jl` (`RequestScope`); `test/cookies_tests.jl`
- **Recorded**: 2026-12-17
- **Severity**: breaking. A call to `set_cookie!(res, name, value; …)`, with neither a request
  nor an app, throws a `MethodError`.

### What changed

`set_cookie!(res, name, value; …)`, the form with neither an `App` nor a request, is deleted. Two
forms set a cookie:

- `set_cookie!(req, res, name, value; …)` uses the cookie configuration (its `secret_key`, its
  defaults) of the app whose pipeline is running `req`, as `get_cookie(req, …)` does. A request no
  pipeline has run (one a test or a script built) uses the global app.
- `set_cookie!(app, res, name, value; …)` uses `app`'s: the explicit-`App` direction of #31.

The deleted form found the serving app through a task-local binding, `REQUEST_SCOPE`, which the
pipeline entered with `@with` around every request (#308). #1073 moved what that binding carried
onto the request itself, because the `@with` cost five allocations on every request and was the
minimal trimmed app's two verifier rows. A `Response` carries no request, so the form that took
only the response was left with nothing to read; the request form reads the app where it now is.

`get_cookie(req, name, …)` without an app stays: it reads the serving app from the request. A
request no pipeline has run reads the global app, as outside a request before.

**What a spawned task sees changed too.** A task the handler spawns used to inherit the serving app
and the `serve(max_fields = …)` field cap through that binding. It no longer inherits anything: it
gets them from the request it is handed, so `get_cookie(req, …)`, `getjson(req)`, `getform(req)`
and the other accessors called with `req` in that task behave as in the handler. A parser called
with text and no request, such as `json_bind(T, text)`, or a path or query value parsed on its own
(`parseparam`), uses `DEFAULT_MAX_FIELDS` (1000), whatever the app's cap.

### What does not change

- `set_cookie!(app, res, …)`, `get_cookie(app, req, …)`, `get_cookie(req, …)`, `configcookies`,
  and the cookies Nitro's own middleware writes.
- Which app's configuration a cookie is written with: the serving app's, through either form.
- The #308 rule: the cookie configuration is the serving app's, never the global app's by accident.
  `serve(app)` still warns once when a key sits on the global app and the served app has none.

### Who this affects

Code that writes a cookie with `set_cookie!` and passes a response first, not a request or an
app: in a handler, a middleware, or a test.

### How to find the calls to migrate

```bash
rg -n 'set_cookie!\((res|resp|response|r)\b' <app>/src <app>/test
```

A hit whose first argument is a response, not a request or an `App`, is the case to fix. Also
check a task the
handler spawns that reads a cookie, the request's JSON or its form through a captured value other
than `req`.

### Migrate your app

Pass the request the handler is serving, so the cookie is written with that app's configuration:

```julia
# Before
function login(req)
    res = Res.json(Dict("ok" => true))
    set_cookie!(res, "theme", "dark"; maxage = 86400)
    return res
end

# After
function login(req)
    res = Res.json(Dict("ok" => true))
    set_cookie!(req, res, "theme", "dark"; maxage = 86400)
    return res
end
```

Where no request is in reach, such as a response built outside a handler, pass the app:
`set_cookie!(app, res, "theme", "dark"; maxage = 86400)`.
