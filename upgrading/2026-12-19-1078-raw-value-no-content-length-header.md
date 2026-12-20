## A raw-value response no longer carries a `Content-Length` header

- **Version**: Unreleased
- **Nitro ref**: #1078; `src/utilities/misc.jl` (`format_response`, `_formatted`)
- **Recorded**: 2026-12-19
- **Severity**: **behavior change**, for code that reads `Content-Length` from the response of a
  handler that returns a raw value, and for a `HEAD` of a handler that returns `""`. The body on
  the wire, and every `GET` and every non-empty `HEAD`, keep their `Content-Length`.

### What changed

A handler that returns a raw value (a `String`, a number, a `Dict`, a struct) is answered by
`format_response`, which used to set two headers, `Content-Type` and `Content-Length`. It now sets
`Content-Type` only, like `Res.send`, `Res.json` and `Res.html`: the length is the response's
`content_length` field, and the server writes the header from it. Building the header was two
allocations a request.

1. **An `internalrequest` response from a raw-value handler has no `Content-Length` header.**
   `Nitro.header(resp, "Content-Length")` answers `""` where it answered the byte count.
   `resp.content_length` holds that count.
2. **A `HEAD` of a raw-value handler that returns `""` no longer carries `Content-Length: 0`.** The
   server gives a `HEAD` its `GET`'s length from `content_length` only when it is above 0: an empty
   body on a `HEAD` cannot tell a `GET` that is empty from a `HEAD` handler that sends nothing, and
   a wrong `Content-Length` is a MUST NOT where a missing one is allowed (RFC 9110 §8.6, #146).
   `Res.send("")` already answered a `HEAD` this way. A non-empty raw value's `HEAD` still carries
   its `GET`'s length.
3. **Header order.** The server appends an absent `Content-Length` after the response's other
   headers, so behind middleware that adds headers (`Cors`, `SecurityHeaders`) it now comes after
   theirs rather than right after `Content-Type`, as a `Res.send` response's already does. The
   headers and their values are the same; field order between different names carries no meaning
   (RFC 9110 §5.3).

### How to find the calls to migrate

Code that reads the length from a response header, typically a test over `internalrequest`:

```bash
grep -rnE 'header\([^)]*"Content-Length"' src/ test/ bin/ *.jl
grep -rnE 'Content-Length' test/
```

A client or test that requires `Content-Length: 0` on a `HEAD` of an empty raw value:

```bash
grep -rnE '"HEAD"' test/
```

### Migrate your app

Read the field, not the header:

```julia
# ✗ before
resp = internalrequest(app, Request("GET", "/greeting"))
@test Nitro.header(resp, "Content-Length") == "5"

# ✓ after
resp = internalrequest(app, Request("GET", "/greeting"))
@test resp.content_length == 5
```

Over a socket nothing changes for a `GET`. For a `HEAD` of a handler that returns `""`, expect no
`Content-Length` header, as for `Res.send("")`.
