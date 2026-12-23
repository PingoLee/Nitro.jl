# Requests And Extractors

## The Message Types

`Request`, `Response` and `Headers` are Nitro's own types (#1049), each one concrete type. A
handler takes a `Request` and returns a `Response`, usually built with `Res`; a middleware gets a
`Response` back from the layer inside it and returns a new one, never the same one changed.
HTTP.jl's types of the same names are not Nitro's: a handler typed `HTTP.Request` is refused at
registration. When an application also uses HTTP.jl's client, it writes `import HTTP`, not
`using HTTP`: both packages export `Cookie` and `Form`, bound to different things.

```@docs
Request
Response
Headers
Nitro.body_read!
Nitro.body_close!
```

## Request Accessors

Handlers read the request through exported accessor functions — there is no `req.<property>`
sugar. Each accessor parses once per request and caches, so calling one twice is free and both
calls return the same object; treat what they return as read-only and pass values down a request
through `Nitro.extensions(req)` (below).

| Accessor | Gives you |
|----------|-----------|
| `getparams(req)` | Path parameters, percent-decoded exactly once |
| `getquery(req)` | Query-string parameters |
| `getjson(req)` | Parsed JSON body, or `nothing` when empty/malformed |
| `getform(req)` | Parsed urlencoded form body |
| `getfiles(req)` | File parts of a multipart body (Django `request.FILES`) |
| `getpost(req)` | Text fields of a multipart body (Django `request.POST`) |
| `payload(req)` | Merged input — `params > post > form > json > query` |
| `getsession(req)` | Session dict (a `Dict{String,Any}`), with `SessionMiddleware` in the pipeline |
| `getuser(req)` | The authenticated user, once an auth middleware has run |
| `getsessionid(req)` | The session's id, with `SessionMiddleware` in the pipeline — a credential: never log it |
| `getcsrftoken(req)` | The masked CSRF token `CSRFMiddleware` hands the handler, or `nothing` |
| `getprincipal(req)` | The verified token `Principal` — its `id`, `kid` and claims — whichever validator flow put it there |
| `getip(req)` | Client IP (an `IPv4` or `IPv6`) — the socket peer, or the forwarded client with `ExtractIP` |

The writers take only those types: `setsession!(req, ::Dict{String,Any})` and
`setip!(req, ::Union{IPv4,IPv6})`. Anything else, a `Dict("user_id" => 1)` or a `String` address
included, is a `MethodError` at the call (#1001), so `getsession`, `getip` and `getpeerip` return
what they document and a handler's use of them is a static call. A custom authentication
middleware attaches the identity it verified with `setuser!(req, user)`, which the guards read;
`keep_session!(req)` asks `SessionMiddleware` to save a session nothing changed.

A handler's unit test gives a request it built an app context with `setcontext!(req, ctx)`, which
changes that request only, or builds the whole request as the app's pipeline would with
`Nitro.test_request(app, method, target; headers, body, context, user)` (public, not exported).
See [Testing a handler](@ref) in *Bigger Applications*.

Each accessor reads a field of the request's state, one typed value per request (#1049).
`Nitro.Request` is Nitro's own type and has no `context` (HTTP.jl's metadata `Dict`): keep your own
per-request values in `Nitro.extensions(req)`, and attach an identity with `setuser!`.

`queryparams`, also exported, is URIs.jl's `queryparams` (the same function HTTP.jl re-exports):
on a query string it parses with no caching. Nitro adds a method for a request, which returns the
same cached values as `getquery(req)`. Inside a handler, `getquery(req)` is the accessor to use.

```@docs
getparams
getquery
getjson
getform
getfiles
getpost
payload
getsession
setsession!
getuser
setuser!
getprincipal
getsessionid
keep_session!
getcsrftoken
getip
setip!
getcontext
setcontext!
Nitro.test_request
Nitro.Principal
```

## Your Own Per-Request Values

A middleware that resolves something for the handler — a tenant, a request id, a loaded record —
hands it down the same request in `Nitro.extensions(req)`, a `Dict{Symbol,Any}` created on first
use. It is public but not exported: `extensions` is too generic a name for every `using Nitro`
namespace.

```julia
function tenant_middleware(handler)
    return function (req)
        Nitro.extensions(req)[:tenant] = resolve_tenant(req)
        return handler(req)
    end
end

current_tenant(req) = Nitro.extensions(req)[:tenant]::Tenant
```

The values come back as `Any`, so assert the type where you read one, as `current_tenant` does:
the assertion is a function barrier, and the code after it is typed.

```@docs
Nitro.extensions
```

## Header Verbs

Nitro has its own header functions, which answer exactly as HTTP.jl's of the same names do (a
name matches in any ASCII case, and the first value wins):

| Function | Answers |
|----------|---------|
| `Nitro.header(m, key, default = "")` | The first value of `key`, or `default` |
| `Nitro.headers(m, key)` | Every value of `key`, in order |
| `Nitro.hasheader(m, key)` | Whether `key` is present with a non-empty first value |
| `Nitro.headercontains(m, key, token)` | Whether a comma-separated value of `key` holds `token` |
| `Nitro.setheader!(m, key => value)` | Replaces every value of `key` |
| `Nitro.appendheader!(m, key => value)` | Adds a value, joined onto a last header of the same name |

`m` is a request, a response or its `headers`. They are **public but not exported** — call them
qualified, `Nitro.header(req, "Accept")` — because `header` and `headers` are too generic for
every `using Nitro` namespace; HTTP.jl makes its own public without exporting them for the same
reason. Never call `setheader!` or `appendheader!` on a response an inner middleware returned:
build a new one with `add_response_headers` (see [Middleware API](@ref)).

```@docs
Nitro.header
Nitro.headers
Nitro.hasheader
Nitro.headercontains
Nitro.setheader!
Nitro.appendheader!
```

## Cancellation

A handler cannot be stopped from outside: Julia tasks cannot be killed. One that runs long asks
instead whether to stop, the same way a background job does. `cancel_requested(req)` turns `true`
when the client disconnects, `terminate` begins the shutdown drain, or the handler runs past
`serve(handler_timeout = …)`, and `cancel_reason(req)` says which. A task the handler spawns, or a
background job it submits, holds `cancel_token(req)` instead. [Long-Running Handlers](@ref) has the
pattern and what it costs.

```@docs
cancel_reason(::Nitro.Request)
cancel_requested(::Nitro.Request)
cancel_token
Nitro.CancelToken
cancel_reason(::Nitro.CancelToken)
cancel_requested(::Nitro.CancelToken)
```

## Request Body Parsers

The bare `text`, `json`, `binary`, `formdata` and `multipart` are the *body parsers* the accessors
above are built on: they re-read and re-parse on every call, take keyword arguments, and also
accept a `Response`. Reach for the `get*` accessor in a handler and the parser when you need
a one-off parse with options. They are not response builders; those live in [`Res`](@ref).

They never consume the body: read it as often as you like. **Do not read it with
`String(req.body)`**, which takes the byte vector and leaves it empty for every later reader; use
`text(req)`, or `binary(req)` for a copy of the bytes. In a test, `text(resp)`, `binary(resp)` and
`json(resp)` read a response the same way, and `isempty(resp.body)` works for every buffered body.
A streamed body (a large `Res.file`, `Res.stream`, `Res.sse`) is a cursor instead: the readers
refuse it with an `ArgumentError`; drain it with `Nitro.body_read!` or close it with
`Nitro.body_close!`.

```@docs
text
json
binary
formdata
multipart
FormFile
Nitro.MultipartReader
```

## Extractors

An extractor is a handler parameter whose *type* says where its value comes from. Nitro binds it
before the handler runs, and a value that does not bind or does not validate is answered with a
`400` without calling the handler (a `415` when the body has the wrong media type). The exception
is [`Claims`](@ref), which binds the verified token claims rather than client input: it answers
`401` without a token principal and `403` when the claims do not bind, through its denial
factories (see [the error contract](../tutorial/authentication.md#Claims{T}-and-the-error-contract)). The bound value is in the parameter's `.payload` (`.value` for
[`Cookie`](@ref)). [Request Body](../tutorial/request_body.md),
[Query Parameters](../tutorial/query_parameters.md) and [File Uploads](../tutorial/file_uploads.md)
walk through them.

```@docs
Path
Query
Header
Json
JsonFragment
Form
Body
Files
MultipartForm
Claims
Cookie
Session
Context
validate
ValidationError
UnsupportedMediaTypeError
ApiError
Nitro.Core.Errors.ErrorInfo
extract
```
