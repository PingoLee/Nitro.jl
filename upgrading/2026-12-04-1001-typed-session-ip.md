## `setsession!` and `setip!` take only `Dict{String,Any}` and `IPv4`/`IPv6`, and the reads return those types

- **Version**: Unreleased
- **Nitro ref**: #1001 (follows #983); `src/core/request.jl` (`getsession`, `setsession!`,
  `with_session`, `getip`, `setip!`, `getpeerip`), `src/middleware/extract_ip.jl`,
  `src/middleware/access_log.jl`, `src/middleware/guards.jl`, `src/middleware/csrf_middleware.jl`;
  `test/ergonomics_tests.jl`
- **Recorded**: 2026-12-04
- **Severity**: breaking. A session other than a `Dict{String,Any}`, or an address other than an
  `IPv4`/`IPv6`, is a `MethodError` at `setsession!`/`setip!`, and an `ArgumentError` when one
  written to `req.context` directly is read.

### What changed

`getsession`, `getip` and `getpeerip` read `req.context`, a `Dict{Symbol,Any}`, and returned its
`Any`, so a handler's `getsession(req)["cart"]` or `getip(req)` was a dynamic call. Their setters
stored any value, so the reads could not promise a type. Now:

- `setsession!(req, val::Dict{String,Any})`: the session `SessionMiddleware` stores, and nothing
  else. A `Dict{String,Int}` (`Dict("user_id" => 123)`) and a `Symbol`-keyed session are refused.
- `setip!(req, val::Union{IPv4,IPv6})`: the address types `serve` seeds and `ExtractIP` resolves.
  A `String` is refused: parse it first.
- `getsession` returns `Union{Dict{String,Any},Nothing}`; `getip` and `getpeerip` return
  `Union{IPv4,IPv6,Nothing}`. A value of another type written to `req.context[:session]`, `[:ip]`
  or `[:peer_ip]` directly is refused when read, with an `ArgumentError` that names its type and
  never its value.
- The guards (`login_required`, the claim guards) no longer look for a `Symbol` login marker
  (`:user_id`), since a session cannot hold one.

**Who notices:** only an app that stores a session or an address itself, through the setters or by
writing `req.context`. `SessionMiddleware`, `serve`, `ExtractIP` and `internalrequest` already
store these types.

Since #1049, in the same train, a request has no `req.context`: the setters are the only way to
store a session or an address, so the `req.context` cases above no longer arise (see the entry
*Nitro no longer reads `req.context`*).

### How to find the calls to migrate

```bash
rg -n 'setsession!\(|setip!\(|context\[:(session|ip|peer_ip)\]\s*=' <app>/src <app>/test
```

### Migrate your app

```julia
# ✗ before: a Dict{String,Int}, and a Symbol-keyed session
setsession!(req, Dict("user_id" => id))
setsession!(req, Dict(:user_id => id))

# ✓ after
setsession!(req, Dict{String,Any}("user_id" => id))

# ✗ before: an address as text
setip!(req, "203.0.113.7")

# ✓ after (Nitro does not export `IPAddr`: `using Sockets: IPAddr`, with Sockets in your deps)
setip!(req, parse(IPAddr, "203.0.113.7"))   # an IPv4 or an IPv6
```
