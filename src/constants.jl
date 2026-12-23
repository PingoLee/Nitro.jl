module Constants
using ..Messages: Response, AbstractRequest
# The run's shutdown signal lives in `Messages`, beside the stream bodies that hold one (#1073);
# imported here, so `Constants.ShutdownSignal` & co. still name it.
using ..Messages: ShutdownSignal, shutdown_started, signal_shutdown!, _add_waiter!, _drop_waiter!,
    NEVER_SHUTTING_DOWN
# The lingering close's bounds, in `Messages` since #1079 (see below).
using ..Messages: H1_LINGER_NS, H1_LINGER_BYTES
using ..WebSockets: WebSocket


export PACKAGE_DIR,
    GET, POST, PUT, DELETE, PATCH, HEAD, OPTIONS, CONNECT, TRACE,
    HTTP_METHODS,
    WEBSOCKET,
    SPECIAL_METHODS, METHOD_ALIASES, TYPE_ALIASES,
    SHUTDOWN_TIMEOUT_SECONDS,
    DEFAULT_READ_HEADER_TIMEOUT_SECONDS, DEFAULT_IDLE_TIMEOUT_SECONDS,
    DEFAULT_MAX_BODY_BYTES, DEFAULT_MAX_FIELDS, DEFAULT_MAX_JSON_FIELDS

# Generate a reliable path to our package directory
const PACKAGE_DIR = @__DIR__


# HTTP Methods
const GET       :: String   = "GET"
const POST      :: String   = "POST"
const PUT       :: String   = "PUT"
const DELETE    :: String   = "DELETE"
const PATCH     :: String   = "PATCH"
const HEAD      :: String   = "HEAD"
const OPTIONS   :: String   = "OPTIONS"
const CONNECT   :: String   = "CONNECT"
const TRACE     :: String   = "TRACE"

const HTTP_METHODS :: Set{String} = Set([GET, POST, PUT, DELETE, PATCH, HEAD, OPTIONS, CONNECT, TRACE])

# Special Methods
const WEBSOCKET :: String = "WEBSOCKET"

const SPECIAL_METHODS :: Set{String} = Set([WEBSOCKET])

# Sepcial Method Aliases
const METHOD_ALIASES :: Dict{String,String} = Dict(
    WEBSOCKET   => GET
)

const TYPE_ALIASES :: Dict{String, Type} = Dict(
    WEBSOCKET   => WebSocket
)

"""
Default ceiling, in seconds, on `terminate()`'s graceful drain before Nitro force-closes
whatever connections are left.

Ten seconds is far more than a healthy shutdown needs — the drain is normally milliseconds,
since it only has to reap idle keep-alive connections — while still bounding a pathological
shutdown to something a CI job survives. Override per server with `serve(shutdown_timeout = …)`
or per call with `terminate(timeout = …)`.

`terminate` runs the lifecycle shutdown hooks first, so a blocking hook adds to this. The one in
the box is the worker drain (`Nitro.Workers.WORKER_DRAIN_TIMEOUT_SECONDS`, 5 seconds), which is
sized at half this figure precisely because the two add up.
"""
const SHUTDOWN_TIMEOUT_SECONDS :: Float64 = 10.0

"""
Default for `serve(read_header_timeout = …)`: seconds a connection has to deliver a complete
request head before the server answers **408** and closes it (#316).

HTTP.jl disables every server timeout by default, so without this a client that opens a connection
and trickles header bytes (Slowloris), or simply goes silent, holds its socket and its task
forever. Go's `net/http` guidance is the same: always set `ReadHeaderTimeout`.

**Why 15 seconds (#531).** It was 120 through HTTP.jl 2.8, where this deadline was re-armed before
*every* request head, including the wait between two requests on a keep-alive connection, so it
was also the keep-alive idle limit. A backend that drops idle connections before its proxy does
races the proxy's reuse of them: nginx upstream pools and AWS ALB both idle out at 60 seconds, and
a backend below that produces sporadic `502`s. 120 seconds kept the proxy the side that closes
first. HTTP.jl 2.9 keeps the two apart the way Go does
([JuliaWeb/HTTP.jl#1381](https://github.com/JuliaWeb/HTTP.jl/issues/1381), fixed by JuliaWeb/HTTP.jl#1382): the
idle wait is [`DEFAULT_IDLE_TIMEOUT_SECONDS`](@ref Nitro.Core.Constants.DEFAULT_IDLE_TIMEOUT_SECONDS)'s,
which stays at 120, and on a keep-alive connection this deadline starts only once the next
request's bytes arrive. What is left for it to bound is exactly the Slowloris window: a client
that began a request and has not finished its head. 15 seconds holds such a connection 8× less
long than 120 did, and is still generous for any real client — a browser sends its head in one
write, and a slow mobile link sends a few KB well under a second. Go's guidance is 5–10; 15
leaves room for very lossy links at little cost. Behind a proxy it rarely matters: nginx sends
the backend each head in one go, and pools an upstream connection only after a response on it.

**On a fresh connection it runs from accept**, not from the first byte (HTTP.jl 2.9 arms it
before the first read; there is no idle wait before a connection's first request). A socket
opened speculatively and left silent — a browser *preconnect* — is therefore answered `408` and
closed after this long. That is harmless: the browser opens another when it needs one. A load
balancer that opens backend connections ahead of requests and holds them idle is the exception:
set `read_header_timeout` at or above its idle timeout, or it races Nitro closing them.

It bounds the head only. Once the head is parsed HTTP.jl re-arms the read deadline at
`read_timeout`, or clears it when that is unset, so a slow upload is not cut by it — the Go
semantics. Set `read_timeout` to bound the body too.
"""
const DEFAULT_READ_HEADER_TIMEOUT_SECONDS :: Float64 = 15.0

"""
Default for `serve(idle_timeout = …)`: seconds an idle connection is kept before it is closed
(#316).

Since HTTP.jl 2.9 (JuliaWeb/HTTP.jl#1382) this is the keep-alive idle limit: it bounds the wait between a
response and the first byte of the next request, and the header deadline starts only once that
byte arrives. Through 2.8 the header deadline overwrote it before it could fire, so the two were
kept equal and the header timeout was the idle limit in practice. It never reaches into a
request body: once a head is parsed HTTP.jl re-arms the read deadline for the body. (It was also
HTTP/2's idle limit, until #375 took cleartext HTTP/2 off Nitro's listeners.)
"""
const DEFAULT_IDLE_TIMEOUT_SECONDS :: Float64 = 120.0

"""
Default ceiling, in bytes, on a buffered request body before `serve()` answers **413** instead
of reading it.

64 MiB is not a number Nitro invented: it is `HTTP._SERVER_DEFAULT_MAX_BODY_BYTES`, the cap HTTP.jl
enforces on its ordinary `serve!` path. Nitro served through `HTTP.listen!` with a raw stream
handler until #1021 step 9, which HTTP.jl leaves uncapped, so this constant restored a guarantee
made one layer down rather than inventing a new policy; Nitro's own loop enforces it the same way. Peer defaults sit lower (Plug 8 MB,
ASP.NET Core 30 MB, Express 100 KB), but matching the fork keeps the migration story to "the
ceiling you already had", which is the smallest possible break.

Override per server with `serve(max_body_bytes = …)`, or pass `nothing` to buffer without a
ceiling. A reverse proxy should still cap bodies upstream — rejecting before the request reaches
Julia is strictly better, and this is the floor for deployments that have no proxy.

Internally the limit travels as an `Int64` with **`0` meaning unlimited** — again the fork's own
convention — so the per-request check stays a plain integer comparison on the hot path instead of
branching on a `Union{Nothing, Int64}` (nitro-core §7). `serve` does that normalization once.
"""
const DEFAULT_MAX_BODY_BYTES :: Int64 = 64 * 1024 * 1024

"""
Default ceiling on the number of fields one request may carry, per source, before Nitro answers
**400**: query parameters, urlencoded form fields, multipart parts, and the keys of a JSON body
(counted across the whole document, every object included).

Byte caps bound how much a request can send, not how many keys it packs into it, and every one
of those sources becomes a hash table keyed by strings the client chose. Julia's `hash(::String)`
uses a fixed seed, so a client that can pick its keys can pick colliding ones. 1000 is Django's
`DATA_UPLOAD_MAX_NUMBER_FIELDS`, and Express's `urlencoded` `parameterLimit`; a form or JSON body
with more fields than that is almost always a bug or an attack.

Override per server with `serve(max_fields = …)`; `0` means unlimited (#327).
"""
const DEFAULT_MAX_FIELDS :: Int64 = 1000

"""
Default ceiling on the number of object keys in one JSON document: every object of it counted, at
every level. Past it the document is refused with a `400` before it is parsed.

Separate from [`DEFAULT_MAX_FIELDS`](@ref) (#1101), which is Django's figure for a form: a JSON list
of 200 records with 6 fields each already holds 1200 keys. What bounds it from above is the same as
there: a client that chooses keys whose hashes collide makes building the `Dict` quadratic in their
number, and at this size that is still a fraction of a second.

Override per server with `serve(max_json_fields = …)`; `0` means unlimited.
"""
const DEFAULT_MAX_JSON_FIELDS :: Int64 = 10_000

# The per-part header cap of the multipart parser (#965): a part whose header section holds more
# than this many headers, or more than this many bytes (the blank line that ends it included), is
# refused with a 400. A header folded over several lines (obs-fold) counts once (#1008). Real
# clients send one or two headers per part (`Content-Disposition`, and `Content-Type` for a file),
# so both numbers are generous for them and still bound what one abusive part costs: the parser
# stops looking for the end of a part's headers at the byte cap instead of scanning the whole part.
# HTTP.jl's parser has no such cap. Not configurable.
const MULTIPART_MAX_PART_HEADERS :: Int = 32
const MULTIPART_MAX_PART_HEADER_BYTES :: Int = 16 * 1024

# The HTTP/1.1 request parser's default limits (#1021 step 1, `Util.HTTP1Limits`), equal to HTTP.jl
# 2.16's, which its server runs with: 64 KiB per line, CRLF included (`_HTTP1_DEFAULT_MAX_LINE_BYTES`;
# over it the request line is a 414, any other line a 431), 1 MiB of header lines, the empty line
# included and the request line not (`_HTTP1_DEFAULT_MAX_HEADER_BYTES`, the `max_header_bytes`
# server default; 431), and the same two for a chunk-size line and the trailer section. The header
# count is capped at 100 lines (trailer lines counted apart), Apache's `LimitRequestFields`, decided
# on #1021: HTTP.jl has no cap, so a header flood cost whatever fits in 1 MiB per request. `0` means
# unlimited. Reached from `_listen_h1` (src/core/h1server.jl), not from `serve` until #1021 step 9.
const HTTP1_MAX_LINE_BYTES :: Int = 64 * 1024
const HTTP1_MAX_HEADER_BYTES :: Int = 1024 * 1024
const HTTP1_MAX_HEADER_COUNT :: Int = 100
const HTTP1_MAX_CHUNK_LINE_BYTES :: Int = 64 * 1024
const HTTP1_MAX_TRAILER_BYTES :: Int = 1024 * 1024

# The lingering close's bounds, `H1_LINGER_NS` and `H1_LINGER_BYTES`, live in `Messages` since #1079
# (the HTTP/1.1 loop and a WebSocket the server closes both linger, and `WebSockets` loads before
# this module); imported at the top of this module, so `Constants.H1_LINGER_NS` & co. still name them.

# TCP keepalive on every connection the HTTP/1.1 loop accepts (`_h1_keepalive!`, src/core/h1server.jl):
# the first probe after `H1_KEEPALIVE_IDLE_S` seconds without traffic, then one every
# `H1_KEEPALIVE_INTERVAL_S`, and the connection dropped after `H1_KEEPALIVE_COUNT` unanswered, so a
# peer that vanished without a FIN or a reset (a powered-off client, a NAT that forgot the mapping) is
# noticed after about 150 s. Reseau turns `SO_KEEPALIVE` on but leaves the timing to the kernel, and
# Linux's is 7200 s / 75 s / 9, about 2 h 11 min. That matters for a WebSocket, which arms no idle
# deadline by default and would hold its task, socket and message queue that long; an HTTP/1.1
# keep-alive connection is ended sooner by `idle_timeout`.
#
# The values are Go's (`net/tcpsock.go`, `newTCPConn`, and `KeepAliveConfig`'s defaults: 15 s idle,
# 15 s interval, 9 probes). Set best effort, as Go sets them: a platform without a knob serves the
# connection anyway. Not `serve` keywords: nobody has asked for one.
const H1_KEEPALIVE_IDLE_S :: Int = 15
const H1_KEEPALIVE_INTERVAL_S :: Int = 15
const H1_KEEPALIVE_COUNT :: Int = 9

# Size above which a file is STREAMED rather than read into memory, by default: a mounted file
# (#41) and `Res.file(req, path)` (#588) share it, so the two paths follow one rule.
#
# `staticfiles` used to read every mounted file at startup and hold it for the process lifetime,
# with no cap: a folder holding a 500 MB video pinned 500 MB resident whether or not anything ever
# asked for it, and `Res.file` then materialised the whole body again per response, so N concurrent
# downloads cost N × filesize. 8 MiB is comfortably above any realistic SPA bundle — which is the
# case the capture exists to make fast — and far below the sizes where holding the bytes is the
# problem rather than the solution. A whole-file read is also one blocking call with no safepoint:
# at 100 MiB it made every collection wait 43–66 ms for that thread (#588).
const FILE_STREAM_THRESHOLD :: Int = 8 * 1024 * 1024

"""
    AbstractApp

The supertype of [`App`](@ref), declared here so [`RequestScope`](@ref) can name the serving app
without `Any`. `Constants` loads before `App` exists (src/core.jl).
"""
abstract type AbstractApp end


"""
    RequestScope(app, max_fields, max_json_fields[, shutting_down[, app_context[, show_errors]]])

What a pipeline carries for every request it runs (#1073): built once per pipeline
(`_app_context_seed`) and stored, by reference, in the request's state (`RequestState.scope`), so
it travels on the request rather than in a task-local.

- `app` -- the `App` whose pipeline is running the request, `nothing` for a request no pipeline
  has run. `get_cookie(req, …)` reads it (#308), and falls back to the global app when it is
  `nothing`.
- `max_fields` -- that app's own `service.max_fields` cell, shared rather than copied, so
  `serve(max_fields = …)` is seen by every pipeline already built. Every body parser and extractor
  that has the request reads it through [`field_cap`](@ref) (#327).
- `max_json_fields` -- the same for `serve(max_json_fields = …)`, the cap on a JSON document's object
  keys, read through [`json_field_cap`](@ref) (#1101).
- `shutting_down` -- the [`ShutdownSignal`](@ref Nitro.Core.Messages.ShutdownSignal) `terminate`
  sets for the server run this pipeline was built in: read by `cancel_reason(req)` as `:shutdown`
  (#466), and stored in the stream `Res.sse(req)`/`Res.stream(req)` build, which is where
  `Res.pause` waits on it (#815). Captured per pipeline, not read off the service per request, so
  each server run keeps its own signal and the next run of the same app starts with a clean one.
  The two-argument form uses `NEVER_SHUTTING_DOWN`, which is never set.
- `app_context` -- the cell holding the payload of `serve(context = …)`, wrapped in a `Context{T}`,
  or `missing`: the app's own `App.app_context` cell, shared rather than copied, so a context
  `serve` writes after the pipeline is built is the one its requests see (#993), or a cell of its
  own for an `internalrequest(context = …)` (#31). `getcontext(req)` reads it. It was a field of
  the request's state, stamped on every request, until #1073 moved it here: it is per run, not per
  request, and the hot half of `RequestState` only stays in its 112-byte size class without it.
- `show_errors` -- the pipeline's `serve(show_errors = …)`: whether a refusal logs that the app's
  `error_response` failed (#1096), as the error boundary, which is built with the flag, does.

This is axum's `State<S>`: the router holds the state, and each request takes it from there. It
replaced a `ScopedValue`, `REQUEST_SCOPE`, bound with `@with` around every request, which built a
fresh dynamic scope (5 allocations) per request and was the trimmed app's two rows in the
pipeline. The cost of the move: a task the handler spawns no longer inherits any of this. It gets
it from the request it is handed (`getjson(req)`, `cancel_token(req)`), or from the stream
(`Res.pause`).

**Mutable so that the state's field is one pointer**, every field `const`.
"""
mutable struct RequestScope
    # `Union{…, Nothing}` spelled out: `Nullable` lives in `Types`, which loads after this.
    const app        :: Union{AbstractApp, Nothing}
    const max_fields :: Base.RefValue{Int64}
    const max_json_fields :: Base.RefValue{Int64}
    const shutting_down :: ShutdownSignal
    const app_context   :: Base.RefValue{Any}
    const show_errors   :: Bool
end

# The context cell of a scope that has no app context: shared, read, never written.
const NO_APP_CONTEXT_CELL = Ref{Any}(missing)

RequestScope(app, max_fields, max_json_fields) =
    RequestScope(app, max_fields, max_json_fields, NEVER_SHUTTING_DOWN)
RequestScope(app, max_fields, max_json_fields, shutting_down) =
    RequestScope(app, max_fields, max_json_fields, shutting_down, NO_APP_CONTEXT_CELL)
RequestScope(app, max_fields, max_json_fields, shutting_down, app_context) =
    RequestScope(app, max_fields, max_json_fields, shutting_down, app_context, true)

"""
    DEFAULT_REQUEST_SCOPE

The scope of a request no pipeline has run -- one a test or a script built, or a parser called
outside a request: no app, [`DEFAULT_MAX_FIELDS`](@ref) and [`DEFAULT_MAX_JSON_FIELDS`](@ref), `NEVER_SHUTTING_DOWN` and no app context. Shared by
every such request; nothing writes to it.
"""
const DEFAULT_REQUEST_SCOPE = RequestScope(nothing, Ref{Int64}(DEFAULT_MAX_FIELDS), Ref{Int64}(DEFAULT_MAX_JSON_FIELDS))

"""
    request_scope(req) -> RequestScope

The scope of the pipeline running `req` (#1073): `RequestState.scope` for a `Request` (the method
is in `Types`, which defines the state), [`DEFAULT_REQUEST_SCOPE`](@ref) for any other request.
Declared here so the modules that load before `Types` (`Res`, `Util`'s body parsers) can read it.
"""
request_scope(::AbstractRequest)::RequestScope = DEFAULT_REQUEST_SCOPE

"""
    field_cap(req) -> Int64

The field cap in force for `req` (#327): its pipeline's `serve(max_fields = …)`, or
[`DEFAULT_MAX_FIELDS`](@ref) for a request no pipeline has run. `0` means unlimited. A parser called
with no request at all uses `DEFAULT_MAX_FIELDS`.
"""
field_cap(req::AbstractRequest)::Int64 = request_scope(req).max_fields[]

"""
    json_field_cap(req) -> Int64

The cap on the object keys of a JSON document read from `req` (#1101): its pipeline's
`serve(max_json_fields = …)`, or [`DEFAULT_MAX_JSON_FIELDS`](@ref) for a request no pipeline has run.
`0` means unlimited. `field_cap` is the one for a query string, a form and a multipart body.
"""
json_field_cap(req::AbstractRequest)::Int64 = request_scope(req).max_json_fields[]

# ── A body its handler reads (`path(…; stream_body = true)`, #1026) ─────────────────────────────

"A file part of a streamed body is held in memory up to this size, then in a file."
const STREAM_PART_MEMORY_BYTES = 1024 * 1024

"""
What one streamed request holds in memory, over all its parts: text fields, small files, and each
part's names. A text field past it is refused with `413`. Files stop filling it earlier, at
`STREAM_FILE_MEMORY_BYTES`, and go to disk whatever their size.
"""
const STREAM_REQUEST_MEMORY_BYTES = 8 * 1024 * 1024

"""
How much of `STREAM_REQUEST_MEMORY_BYTES` a file's content may fill. The rest is for text fields and for
what every part counts, so a body of many small files never runs out of room for the next part's name.
"""
const STREAM_FILE_MEMORY_BYTES = 6 * 1024 * 1024

"What a part counts for beyond its bytes: its strings' and containers' own size."
const STREAM_PART_OVERHEAD_BYTES = 256

"How much a streamed body is read at a time."
const STREAM_READ_BYTES = 64 * 1024

# `body_mode`: an ordinary request; a request to a streaming route whose body is already in memory
# (`internalrequest`); one whose body is still on its connection, so `req.body` is undefined.
const BODY_ORDINARY = 0x00
const BODY_IN_MEMORY = 0x01
const BODY_ON_CONNECTION = 0x02

"""
    body_mode(req) -> UInt8

How `req`'s body is reached: `BODY_ORDINARY`, or one of the two above when its route is declared
`stream_body = true`. The method for a `Request` is in `Types`, as `request_scope`'s is.
"""
body_mode(::AbstractRequest)::UInt8 = BODY_ORDINARY

"""
    streamed_multipart(req)

The fields of a `BODY_ON_CONNECTION` request, read from its connection the first time and cached. The
method is in `src/core/streambody.jl`.
"""
function streamed_multipart end

"`multipart(req)` on a `BODY_IN_MEMORY` request: refused once a `Nitro.MultipartReader` was made."
function claim_streamed_fields! end

end
