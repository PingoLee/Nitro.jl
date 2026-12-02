## Handler defaults are literals only: configured extractor defaults and computed defaults are refused, and keyword parameters bind from the request

- **Version**: Unreleased
- **Nitro ref**: #984, #987 (and #988 for the typed homes) ; `src/reflection.jl` (`splitdef`,
  `_literal_defaults`, `_extractor_build`), `src/core/registration.jl`
  (`refuse_default_configuration`, `apply_literal_defaults`), `src/core/parambinding.jl`,
  `src/handlers.jl`, `src/extractors.jl` (`try_validate`, `Claims`); `test/reflection_tests.jl`,
  `test/handler_tests.jl`, `test/extractor_tests.jl`
- **Recorded**: 2026-12-02
- **Severity**: breaking — routes that registered before are refused at registration with an
  `ArgumentError`, and a handler with keyword parameters now receives the request's values instead
  of its defaults.

### What changed

Julia keeps no default values as data, so Nitro used to compute each handler default from the
lowered code when a route was registered. That machinery is gone. A default is now read only when it
is a **literal** (`20`, `"asc"`, `nothing`) or a **`const`**, and nothing in a
default is ever run. Three things follow, each with its own migration below.

1. **A default that configures an extractor is refused.** Its configuration has a typed home now
   (#988), and the refusal names it:
   - a validator, `body = Json(T, f)` or `Json{T}(f)` (any extractor), → `body::Json{T}` and
     `Nitro.validate(x::T) = …` on the type. A stricter check for one route is a wrapper type with a
     `validate` of its own;
   - a cookie name, `theme = Cookie("ui-theme", T)`, → `theme::Cookie{T}` and
     `path(…; cookie_names = (theme = "ui-theme",))`;
   - a session cookie name, `s = Session("sid", T)`, → `s::Session{T}` and
     `path(…; cookie_names = (s = "sid",))`. A `Session{T}` parameter reads the session id from the
     cookie `"session"` whatever it is called;
   - `Claims` denial factories, `c = Claims(T; unauthorized = …, denied = …)`, → `c::Claims{T}` with
     `App(claims_unauthorized = …, claims_denied = …)` for the whole app, or
     `path(…; claims_unauthorized = …, claims_denied = …)` for one route.

   The same holds for a `const` that holds a configured extractor (`claims = ADMIN_ONLY`, with
   `const ADMIN_ONLY = Claims(T, f)`): its validator used to run, and it is refused now rather
   than dropped. An **untyped** parameter whose default builds or names any extractor, even a
   plain one (`body = Json{T}()`, `q = Query{T}()`), is refused too: declare the type. A typed parameter whose
   default only names its extractor (`body::Json{T} = Json{T}()`) still registers.

   The `Claims(T; unauthorized, denied)` keyword constructors, and `Claims`' `unauthorized` and
   `denied` fields, are removed.

2. **A computed default is refused.** A call, a closure, a conditional, a `try`, or a local assigned
   in the default (`n = length(x)`, `limit = cfg.max`, `page = FLAG ? 1 : 2`) is refused at
   registration, naming the route and the parameter:

   ```
   ArgumentError: The default of parameter 'limit' of route /items is computed (a call, a closure or
   control flow). Nitro reads a default only when it is a literal (`20`, `"asc"`, `nothing`) or a
   `const`, and never runs one at registration (#984). …
   ```

   An untyped literal default still gives the parameter the literal's type (`page = 1` binds an
   `Int`). A literal that does not convert to the declared type (`n::Int = "x"`) is refused.

3. **Keyword parameters bind from the request (#987).** Until now they were never bound:
   **an app that had them got the default every time**, whatever the request sent, silently. A
   keyword now binds exactly like a positional parameter: by name, from the path then the query
   string, with the same conversions and the same `400` for a value that does not parse. A keyword
   with a literal default takes it when the request has none; one without a default is required,
   and a request that lacks it is a `400`. `request` and `context` stay Nitro's to pass, and are
   never bound.

### How to find the calls to migrate

All three are reported when the routes register (at start-up, or while your package precompiles),
one route at a time; registration is the complete check. To find most of them ahead of time (the
greps miss operator defaults such as `DEFAULT + 1`):

```bash
# 1. defaults that build an extractor (configured or untyped), whatever their type parameters
rg -n '=\s*(Nitro\.)?(Json|JsonFragment|Query|Form|Path|Header|Body|Cookie|Session|Claims|Files|MultipartForm)\b\s*[{(]' <app>/src
# 2. computed defaults: a parameter default that starts with a name followed by a call, an index
#    or a conditional (`length(x)`, `CONFIG[].max`, `FLAG ? 1 : 2`); review each hit
rg -nP '[(,;]\s*\w+(::[^=,;)]+)?\s*=\s*(?!nothing\b|missing\b|true\b|false\b)[A-Za-z_][\w.]*\s*[\[(?]' <app>/src
# 3. handlers with keyword parameters: a `;` in a parameter list, named or anonymous (the first
#    pattern also lists keyword CALLS such as `Res.json(d; status = 201)`; review each hit)
rg -nP '^\s*(function\s+)?[\w.!]+\(\s*\w+[^)]*;[^)]*\)\s*(=|$)' <app>/src
rg -nP '\(\s*\w+[^)]*;[^)]*\)\s*->' <app>/src
rg -nP 'function\s*\(\s*\w+[^)]*;' <app>/src
```

For the third, check each keyword: its value now comes from the request when the request carries a
query parameter (or path brace) of that name.

### Migrate your app

```julia
# 1. ✗ before: configuration through a default
create(req, body = Json{ItemIn}(item -> item.quantity >= 0)) = …
prefs(req, theme::Cookie{String} = Cookie("ui-theme", String)) = …
profile(req, s = Session("sid", User)) = …
report(req, c = Claims(ApiClaims; denied = DENIED)) = …

# 1. ✓ after: the type, and the configuration where it lives
Nitro.validate(item::ItemIn) = item.quantity >= 0
create(req, body::Json{ItemIn}) = …
prefs(req, theme::Cookie{String}) = …
profile(req, s::Session{User}) = …
report(req, c::Claims{ApiClaims}) = …

urlpatterns(app, "",
    path("/items", create; method = "POST"),
    path("/prefs", prefs; cookie_names = (theme = "ui-theme",)),
    path("/profile", profile; cookie_names = (s = "sid",)),
    path("/report", report; claims_denied = DENIED))   # or App(claims_denied = DENIED)
```

```julia
# 2. ✗ before: a computed default
list(req, limit::Int = CONFIG[].max_page) = …

# 2. ✓ after: a literal or a `const`, or a `Query{T}` struct with an `@kwdef` field default
const MAX_PAGE = 50
list(req, limit::Int = MAX_PAGE) = …
```

```julia
# 3. a handler that relied on its keyword being ignored
search(req; page::Int = 1) = …   # before: always 1; after: ?page=5 binds 5
# If the keyword is not meant to come from the request, make it a local:
search(req) = (page = 1; …)
```
