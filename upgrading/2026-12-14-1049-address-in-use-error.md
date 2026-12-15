## A port already in use raises `Nitro.AddressInUseError`, not `HTTP.AddressInUseError`

- **Version**: Unreleased
- **Nitro ref**: #1049 step 2; `src/errors.jl` (`AddressInUseError`), `src/core/h1server.jl`
  (`_h1_start`), `src/Nitro.jl`; `test/juliac_internals_contract_tests.jl`
- **Recorded**: 2026-12-14
- **Severity**: breaking for code that catches the error by HTTP.jl's type. Nothing else changes.

### What changed

When `serve` cannot bind because the address is taken, it throws `Nitro.AddressInUseError(address)`.
Until now it threw HTTP.jl's `HTTP.AddressInUseError`, as HTTP.jl's server had. Nitro's own server
raises the error now, as part of moving Nitro off HTTP.jl's types (#1049). The new type has the same
field, `address` (the bind target, `host:port`). `showerror` prints `address already in use: <address>`;
HTTP.jl's printed an `http ` prefix.

The name is public, not exported: write it qualified, `Nitro.AddressInUseError`.

In a juliac executable nothing changes: `serve` throws a `Nitro.Errors.LoggedException` there whose
`type` is `:AddressInUseError`, and whose `text` and `Nitro.startup_failure_text(e)` read as before.

### How to find the calls to migrate

```sh
grep -rn 'AddressInUseError' src/ test/
```

Each hit that names `HTTP.AddressInUseError` changes. A check of `e.type === :AddressInUseError` on
a `LoggedException` does not.

### Migrate your app

```julia
# Before
try
    serve(app; port = 8080)
catch e
    e isa HTTP.AddressInUseError || rethrow()
    @warn "port taken" address = e.address
end

# After
try
    serve(app; port = 8080)
catch e
    e isa Nitro.AddressInUseError || rethrow()
    @warn "port taken" address = e.address
end
```
