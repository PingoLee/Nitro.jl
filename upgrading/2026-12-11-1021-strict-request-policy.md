## `serve` answers malformed requests by Nitro's strict HTTP/1.1 policy, not HTTP.jl's

- **Version**: Unreleased
- **Nitro ref**: #1021 step 9 (the policy is steps 0–1: #1022, #1023); `src/utilities/http1parser.jl`,
  `src/core/h1conn.jl`, `src/core/h1server.jl`; `test/http1_conformance_tests.jl` (the two corpora),
  `test/.helpers/http1/httpjl_diverges.jl` (the list below, case by case)
- **Recorded**: 2026-12-11
- **Severity**: behavior change, client-visible only. No handler, middleware or route changes: every
  request that was well formed is answered as before, byte for byte. What moves is the status a
  client gets for a request that was malformed, oversized or unsupported.

### What changed

`serve` now runs Nitro's own HTTP/1.1 server (#1021). Its request parser is a port of HTTP.jl 2.16's
checks under two conformance corpora (194 hand-written smuggling and framing cases, and llhttp's
request vectors), and where the RFCs allow a choice it takes the strict one. **Every departure from
HTTP.jl is "refuse, or answer more precisely", never "accept more"**:

| Request | HTTP.jl's `serve` | Nitro's `serve` |
|---|---|---|
| **Raw non-ASCII (UTF-8) bytes in the target**, e.g. `GET /café` as `curl` sends it unescaped | accepted | **400**: the request-target grammar has no byte ≥ 0x80 (RFC 9112 §3.2). Browsers percent-encode and are unaffected |
| **An absolute-form target whose authority differs from `Host`**, including `GET http://a:80/` with `Host: a` (default ports are not treated as equal) | `Host` kept, the target's authority ignored | **400** (RFC 9112 §3.2.2) |
| Userinfo in an absolute-form target (`http://user:pw@host/`) | accepted | **400** (RFC 9110 §4.2.4) |
| A request line longer than the limit | 431 | **414 URI Too Long** (RFC 9110 §15.5.15) |
| More than **100 header lines** | accepted (no cap; only the 1 MiB head limit) | **431** (Apache's `LimitRequestFields`, decided on #1021) |
| A body in a transfer coding other than `chunked` (`gzip, chunked`, `deflate, chunked`) | 400 | **501 Not Implemented** (RFC 9112 §6.1) |
| A bare CR inside a header value or as a line end | the CR replaced by a space, accepted | **400** (RFC 9112 §2.2) |
| Two equal `Content-Length` lines | one kept, accepted | **400**: a repeated framing field is refused (RFC 9110 §8.6 allows either) |
| A malformed chunk extension (`;=x`, `;a b`, an unterminated quoted-string, a bare `;`) | accepted | **400** (RFC 9112 §7.1.1) |
| `CONNECT` without `Host` | exempted | **400**, as for every HTTP/1.1 request (RFC 9112 §3.2) |
| A version the server does not speak, including the cleartext HTTP/2 preface `PRI * HTTP/2.0` | 400 (the whole head judged first) | **505 HTTP Version Not Supported**, at the request line, then the connection closes |

Two smaller differences in the connection, both on the RFC's side:
- **No `100 Continue` to an HTTP/1.0 client** that sends `Expect: 100-continue` (RFC 9110 §10.1.1);
  HTTP.jl sent one.
- **A response a handler makes HTTP/1.0 without keep-alive closes the connection**, as its own
  `Connection: close` says (RFC 9112 §9.6). HTTP.jl wrote that header and kept the connection open,
  so a pipelined next request was answered after a response that had said close.

And one that is a fix:
- **A request that arrives while `terminate` drains** now gets the response it was waiting for and a
  clean close on every OS, and a request pipelined after a `Connection: close` request gets the
  whole response and then end-of-stream (#1027's lingering close). HTTP.jl's server could reset
  either, and on Windows the reset discarded the response.

The limits are unchanged otherwise: the 1 MiB head, 64 KiB line and 1 MiB trailer defaults are
HTTP.jl 2.16's, and `max_body_bytes`, `max_fields` and the timeouts keep their names and meanings.

### How to find the calls to migrate

No grep: client-visible only, and no app code changes. Check two things instead:

- **A client that sends raw UTF-8 in a URL** (a script built with `curl` or a hand-rolled HTTP
  client that does not percent-encode) now gets 400. Encode the path (`HTTP.escapeuri`, `curl
  --path-as-is` with an encoded path, or `encodeURI` in a browser, which does it already).
- **A monitor, a proxy rule or a test that expects HTTP.jl's statuses** for the malformed cases
  above (431 for a long URL, 400 for a `gzip` body, 400 for the h2c preface). Look for the statuses
  in your proxy's error mapping and in tests that send hand-built requests:

```bash
rg -n '\b(431|414|501|505)\b|PRI \* HTTP/2' <app>/test <app>/deploy 2>/dev/null
```

### Migrate your app

```julia
# ✗ before: a test that sent raw UTF-8 and expected it routed
resp = HTTP.get("http://127.0.0.1:8080/files/café.txt")        # HTTP.jl's client encodes this one
raw = "GET /files/café.txt HTTP/1.1\r\nHost: x\r\n\r\n"           # a raw client does not: now 400

# ✓ after: send the target percent-encoded, as browsers and HTTP.jl's client do
raw = "GET /files/caf%C3%A9.txt HTTP/1.1\r\nHost: x\r\n\r\n"
```
