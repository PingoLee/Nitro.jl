## Nitro's own `Request`, `Response` and `Headers` replace HTTP.jl's

- **Version**: Unreleased
- **Nitro ref**: #1049 step 5b, #1060; `src/messages.jl` (`Headers`, `Response`, the bodies),
  `src/requeststate.jl` (`Request`), `src/routeendpoint.jl` (`with_body`),
  `src/core/registration.jl` (the refusal of a handler typed `HTTP.Request`);
  `test/http_oracle_tests.jl`, `test/http_export_clash_tests.jl`
- **Recorded**: 2026-12-16
- **Severity**: breaking for code that names HTTP.jl's message types or calls HTTP.jl's header
  functions on a request or response Nitro built. A handler written `req::Request` that reads the
  request through Nitro's accessors does not change.

### What changed

`Request`, `Response` and `Headers` are Nitro's own types now (`Nitro.Request`,
`Nitro.Response`, `Nitro.Headers`, all exported), no longer HTTP.jl's, which Nitro used to
re-export. Each is one concrete type:

- **`Request`** has the fields `method`, `target`, `headers`, `trailers` (`nothing` unless a chunked
  body carried some), `body`, `host`, `proto_major`, `proto_minor` and `close`, plus Nitro's own
  `state`. **`body` is a `Vector{UInt8}`**, the bytes the server read. There is no `context`, no
  `content_length` and no derived `version`.
- **`Response`** has `status`, `reason`, `headers`, `trailers`, `body`, `content_length`,
  `proto_major`, `proto_minor` and `close`. HTTP.jl's client-side fields (`request`, `request_url`,
  `previous`, `redirect_count`) are gone. `body` is one of a closed set: a `String`, a
  `Vector{UInt8}`, an empty body, a range of bytes, or one of the three streamed bodies (a file,
  `Res.stream`, `Res.sse`). The constructor takes the forms HTTP.jl's did: `Response(status)`,
  `Response(status, body; headers = …)`, `Response(status, headers, body)`,
  `Response(status, headers; body = …)` and `Response(body)`.
- **`Headers`** is an ordered list of name/value pairs; lookups fold case.
- **The header functions are Nitro's**: `Nitro.header`, `Nitro.headers`, `Nitro.hasheader`,
  `Nitro.headercontains`, `Nitro.setheader!` and `Nitro.appendheader!` (public, not exported).
  HTTP.jl's functions do not take Nitro's types.
- **A handler typed `HTTP.Request` is refused at registration**, with an `ArgumentError` naming
  `Nitro.Request`: such a handler would never be called with HTTP.jl's request. A handler that
  **returns** an `HTTP.Response` is answered `500`, logged as a refusal, rather than serialized.
- **`protobuf(content, target)`** (the ProtoBuf extension) returns a `Nitro.Request`.
- **Nitro's body parsers** (`text`, `json`, `formdata`, `binary`, `multipart`) take Nitro's
  `Request` and `Response`. They no longer read an HTTP.jl client response.
- **`queryparams(::Response)` is gone**: a Nitro response carries no request to read the query of.
- **A streamed body** an `internalrequest` hands back is drained with `Nitro.body_read!` and released
  with `Nitro.body_close!` (public, not exported), in place of `HTTP.body_read!`/`HTTP.body_close!`.
- **`App(not_found = …, method_not_allowed = …)`** takes a `Nitro.Response` whose body is a
  `String`, bytes or empty.

`req.context` is gone with HTTP.jl's request. Nitro stopped reading it in step 5a: the entry
"Nitro no longer reads `req.context`" has the accessor for each documented key. Your own values go
in `Nitro.extensions(req)`.

### What does not change

- Handler signatures written `req::Request` and middleware written `handler -> req -> …`: the name
  `Request` is Nitro's export, now bound to Nitro's type.
- Every `Res.*` builder, every accessor (`getparams`, `getquery`, `getjson`, `getuser`, …), the
  extractors, the guards and the middleware.
- What goes on the wire.

### Who this affects

Code that spells `HTTP.Request`, `HTTP.Response` or `HTTP.Headers`; builds an `HTTP.Response` by
hand; calls `HTTP.header` & co. on a request or a response Nitro built; reads `req.context`,
`req.body` as an HTTP.jl body (`req.body.data`), `req.content_length`, `req.version`,
`resp.request`; dispatches on `resp.body` as `HTTP.BytesBody`/`HTTP.EmptyBody`; parses an HTTP.jl
client response with Nitro's `json`/`text`; or does `using Nitro, HTTP`.

### How to find the calls to migrate

```bash
rg -n 'HTTP\.(Request|Response|Headers|header|headers|hasheader|headercontains|setheader|appendheader|EmptyBody|BytesBody|AbstractBody|body_read!|body_close!)|req\.context|\.content_length|\.version\b|\.request\b|String\(req\.body\)|using HTTP|using Nitro, *HTTP' <app>/src <app>/test
```

### Migrate your app

| Before | After |
|---|---|
| `function show(req::HTTP.Request, id::Int)` | `function show(req::Request, id::Int)` |
| `handler -> (req::HTTP.Request) -> …` in a middleware | `handler -> (req::Request) -> …` |
| `return HTTP.Response(200, ["Content-Type" => "text/plain"], "ok")` | `return Res.send("ok")`, or `Response(200, ["Content-Type" => "text/plain"], "ok")` |
| `HTTP.Response(204)` as a middleware's answer | `Response(204)` or `Res.status(204)` |
| `HTTP.header(req, "Accept")`, `HTTP.hasheader(resp, "Allow")` | `Nitro.header(req, "Accept")`, `Nitro.hasheader(resp, "Allow")` |
| `HTTP.setheader(resp, "X-A" => "1")` on a response you built | `Nitro.setheader!(resp, "X-A" => "1")` (never on one an inner layer returned: `add_response_headers`) |
| `req.context[:k] = v`, `req.context[:k]` | `Nitro.extensions(req)[:k] = v`, `Nitro.extensions(req)[:k]` (and see the step 5a entry for Nitro's documented keys) |
| `String(req.body)`, `req.body.data` | `text(req)`, `req.body` (the bytes; `String(req.body)` takes the vector and empties it for every later reader) |
| `req.content_length`, `req.version` | `length(req.body)`, `VersionNumber(req.proto_major, req.proto_minor)` |
| `resp.body isa HTTP.BytesBody`, `resp.body.data` | `resp.body isa Vector{UInt8}`; a range is a `Nitro.Core.Messages.RangeBody` with `.data` |
| `HTTP.body_read!(resp.body, buf)`, `HTTP.body_close!(resp.body)` | `Nitro.body_read!(resp.body, buf)`, `Nitro.body_close!(resp.body)` |
| `queryparams(resp)` | `queryparams(req)` on the request |
| `Nitro.json(HTTP.get(url))` | `Nitro.json(Nitro.Response(r.status, r.body))` with `r = HTTP.get(url)`, or `JSON.parse(String(r.body))` |
| `req = protobuf(msg, "/rpc")` passed to `HTTP.request` | `req` is a `Nitro.Request`: pass it to `internalrequest`, or send `req.body` with your client |
| `using Nitro, HTTP` | `using Nitro` and `import HTTP`, calling `HTTP.get(…)` & co. qualified: both packages export `Cookie` and `Form`, so `using` both leaves those names ambiguous |
