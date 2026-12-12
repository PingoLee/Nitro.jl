## `serve(allow_h2c = …)` is refused, whatever its value

- **Version**: Unreleased
- **Nitro ref**: #1037; `src/core/lifecycle.jl` (`_refuse_unforwarded`, `_unforwarded_error`), `src/methods.jl`
- **Recorded**: 2026-12-11
- **Severity**: breaking, for an app that passes `allow_h2c` to `serve` or `precompile_server`. It is
  refused with an `ArgumentError` at the call, before anything starts.

### What changed

`allow_h2c` was HTTP.jl's `listen!` keyword. Since #375, `serve(allow_h2c = true)` was refused,
and `serve(allow_h2c = false)` was accepted and did nothing. Step 9 of #1021 kept the `false` form
so that an app passing it would not break.

`serve` now runs Nitro's own HTTP/1.1 server, which never speaks h2c: a client that opens with the
cleartext HTTP/2 preface is answered `505 HTTP Version Not Supported` and disconnected, whatever any
keyword says. A keyword that changes nothing is a compatibility shim, so `allow_h2c` is now refused
by name, `false` included:

```text
ArgumentError: `serve` no longer takes `allow_h2c` (#1037): Nitro's server speaks HTTP/1.1 only, and a
client that opens with the h2c preface is answered `505`, whatever the keyword says. Remove it, and
put HTTP/2 at a TLS-terminating proxy in front of Nitro.
```

`Nitro.precompile_server(app; allow_h2c = …)` refuses it the same way, since it takes `serve`'s
keywords. Nothing about what a client sees changes.

### How to find the calls to migrate

```bash
rg -n allow_h2c <app>/src <app>/test
```

Every match passed to `serve` or `Nitro.precompile_server` is a call to edit. A match passed to
HTTP.jl's own `HTTP.serve!` or `HTTP.listen!` is HTTP.jl's keyword, and stays.

### Migrate your app

```julia
# ✗ before
serve(app; port = 8080, allow_h2c = false)

# ✓ after
serve(app; port = 8080)
```

HTTP/2 belongs at the TLS-terminating proxy in front of Nitro, which speaks HTTP/1.1 upstream.
