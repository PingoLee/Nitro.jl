# Requests And Extractors

## Request Accessors

Handlers read the request through exported accessor functions — there is no `req.<property>`
sugar. Each accessor parses once per request and caches, so calling one twice is free and both
calls return the same object; treat what they return as read-only and pass values down a request
through `req.context`.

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
| `getprincipal(req)` | The verified token `Principal` — its `id`, `kid` and claims — whichever validator flow put it there |
| `getip(req)` | Client IP (an `IPv4` or `IPv6`) — the socket peer, or the forwarded client with `ExtractIP` |

The two writers take only those types: `setsession!(req, ::Dict{String,Any})` and
`setip!(req, ::Union{IPv4,IPv6})`. Anything else, a `Dict("user_id" => 1)` or a `String` address
included, is a `MethodError` at the call (#1001), so `getsession`, `getip` and `getpeerip` return
what they document and a handler's use of them is a static call.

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
getprincipal
getip
setip!
getcontext
Nitro.Principal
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
accept an `HTTP.Response`. Reach for the `get*` accessor in a handler and the parser when you need
a one-off parse with options. They are not response builders; those live in [`Res`](@ref).

```@docs
text
json
binary
formdata
multipart
FormFile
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
extract
```
