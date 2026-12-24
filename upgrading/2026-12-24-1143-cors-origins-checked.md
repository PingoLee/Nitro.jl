## `Cors` refuses an origin no browser sends, and compares the rest in one form (#1143)

- **Version**: Unreleased
- **Nitro ref**: [#1143](https://github.com/PingoLee/Nitro.jl/issues/1143) ; `src/middleware/cors_middleware.jl`
- **Recorded**: 2026-12-24
- **Severity**: breaking at startup, for a list with such an entry

### What changed

`Cors(allowed_origins = …)` took any string. An entry no browser sends matched nothing, so that page's
requests were blocked and nothing said why. It is now an `ArgumentError` when the middleware is built:

- a path or a trailing `/`, whitespace, or a missing `scheme://`;
- a pattern, such as `https://*.example.com`;
- a `ws://` or `wss://` origin (a browser sends the page's own `http` or `https`);
- `"null"` together with `allow_credentials = true`, which any site can send.

The scheme and host now match in any case, and a default port may be written or not. An app shell's own
scheme (`capacitor://localhost`, `tauri://localhost`) works as before.

With one configured origin, a request from **another** origin no longer gets
`Access-Control-Allow-Origin` with the configured one. The browser blocks it either way. A request with
no `Origin` is answered as before.

### How to find the calls to migrate

```bash
grep -rnE -A3 'Cors\(|allowed_origins' --include=*.jl .
```

Look at where the list comes from too: an environment variable split on `,` often leaves a space, and an
empty variable or a trailing comma leaves an empty item. An empty item is refused at startup as well.

### Migrate your app

```julia
# ✗ before: accepted, and never matched
Cors(allowed_origins = ["https://app.example.com/", "https://*.example.org"])

# ✓ after
Cors(allowed_origins = ["https://app.example.com", "https://a.example.org", "https://b.example.org"])

# ✓ after: a list from the environment
Cors(allowed_origins = String.(filter(!isempty, strip.(split(ENV["CORS_ORIGINS"], ',')))))
```
