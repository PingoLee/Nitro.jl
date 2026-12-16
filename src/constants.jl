module Constants
using ..Messages: Response
using HTTP
using ..WebSockets: WebSocket
using Base.ScopedValues: ScopedValue


export PACKAGE_DIR,
    GET, POST, PUT, DELETE, PATCH, HEAD, OPTIONS, CONNECT, TRACE,
    HTTP_METHODS,
    WEBSOCKET,
    SPECIAL_METHODS, METHOD_ALIASES, TYPE_ALIASES,
    SHUTDOWN_TIMEOUT_SECONDS,
    DEFAULT_READ_HEADER_TIMEOUT_SECONDS, DEFAULT_IDLE_TIMEOUT_SECONDS,
    DEFAULT_MAX_BODY_BYTES, DEFAULT_MAX_FIELDS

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

# The lingering close of Nitro's HTTP/1.1 loop (#1027, `_h1_close_lingering!` in
# src/core/h1conn.jl): before the loop closes a connection whose client may still be sending, it
# half-closes (FIN after the response), then reads and discards what arrives until the client's own
# EOF, at most `H1_LINGER_BYTES` and for at most `H1_LINGER_NS`, whichever comes first, and only then
# closes. A socket closed with unread input makes the kernel answer with a reset (RFC 1122
# §4.2.2.13), and a reset can make the client drop a response it had received but not yet read: on
# Windows it does so at once (RFC 9112 §9.6). Go's `net/http` (`closeWriteAndWait`) and nginx
# (`lingering_close`) close the same way.
#
# Both bounds keep a client that never stops sending from holding the connection. The values are
# the ones the loop's refusals already drained with (HTTP.jl 2.16's `_drain_before_close!`: 500 ms,
# Go's `rstAvoidanceDelay` too, and 1 MiB), so no closing path that lingered before changes its
# bound. Not `serve` keywords: nobody has asked for one. `serve(shutdown_timeout = …)`'s force-close
# still ends a linger in progress.
const H1_LINGER_NS :: Int64 = 500_000_000
const H1_LINGER_BYTES :: Int = 1024 * 1024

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
    ShutdownSignal()

One server run's shutdown signal: a flag `terminate` sets once, plus the waiters it wakes when it
does (#815). It replaced a bare `Threads.Atomic{Bool}` (#466), which a reader could only poll. A
flag answered `cancel_reason(req)`, which a handler calls between steps, but not a task that
*parks*: an `Res.sse` producer asleep between events outlived `terminate` by up to one sleep.

- [`shutdown_started`](@ref) is the flag: one atomic load, which is all `cancel_reason(req)` pays.
- [`signal_shutdown!`](@ref) sets it and wakes every registered waiter. `terminate` calls it.
- A parked waiter registers a `Base.Event` of its own (`_add_waiter!`), and drops it when it wakes
  (`_drop_waiter!`). That is what `Res.pause` does.

**No wake can be lost.** `signal_shutdown!` sets the flag *before* it takes the lock to notify, and
`_add_waiter!` reads the flag *under* that lock. So a waiter either registers before the notify and
is woken by it, or registers after the flag is set, sees it, and does not park.

A waiter is registered only while it is parked, so the table holds one `Event` per task that is
parked right now, not one per connection served. `IdDict`: an `Event` has no value equality.
"""
mutable struct ShutdownSignal
    @atomic set :: Bool
    const lock    :: ReentrantLock
    const waiters :: IdDict{Base.Event, Nothing}
end

ShutdownSignal() = ShutdownSignal(false, ReentrantLock(), IdDict{Base.Event, Nothing}())

"""
    shutdown_started(signal::ShutdownSignal) -> Bool

Whether `terminate` has started stopping the server run `signal` belongs to.
"""
shutdown_started(s::ShutdownSignal)::Bool = @atomic :acquire s.set

"""
    signal_shutdown!(signal::ShutdownSignal) -> Nothing

Set `signal` and wake every task parked on it. Idempotent. Never throws, because it runs on
`terminate`'s path (concurrency §4): notifying a `Base.Event` does not throw.
"""
function signal_shutdown!(s::ShutdownSignal)::Nothing
    @atomic :release s.set = true
    lock(s.lock)
    try
        for woken in keys(s.waiters)
            notify(woken)
        end
        empty!(s.waiters)
    finally
        unlock(s.lock)
    end
    return nothing
end

# Register `woken` to be notified by `signal_shutdown!`. Returns `false`, and registers nothing, if
# the signal is already set: the caller must not park then. See `ShutdownSignal` for why reading the
# flag under the lock is what makes the pair race-free.
function _add_waiter!(s::ShutdownSignal, woken::Base.Event)::Bool
    lock(s.lock)
    try
        shutdown_started(s) && return false
        s.waiters[woken] = nothing
        return true
    finally
        unlock(s.lock)
    end
end

function _drop_waiter!(s::ShutdownSignal, woken::Base.Event)::Nothing
    lock(s.lock)
    try
        delete!(s.waiters, woken)
    finally
        unlock(s.lock)
    end
    return nothing
end

"""
    RequestScope(app, max_fields[, shutting_down])

What the pipeline binds for one request's dynamic extent, as the single value of
[`REQUEST_SCOPE`](@ref):

- `app` -- the `App` whose pipeline is running the request, `nothing` outside one. Read it through
  `Nitro.Core.serving_app()`, which narrows it back to `App`.
- `max_fields` -- that app's own `service.max_fields` cell, shared rather than copied, so
  `serve(max_fields = …)` is seen by every pipeline already built. Read it through
  [`request_max_fields`](@ref).
- `shutting_down` -- the [`ShutdownSignal`](@ref) `terminate` sets for the server run this
  pipeline was built in: read by `cancel_reason(req)` as `:shutdown` (#466), and waited on by
  `Res.pause` (#815). Captured per pipeline, not read off the service per request, so each server
  run keeps its own signal and the next run of the same app starts with a clean one. A task the
  handler spawns inherits the scope, which is how an `Res.sse` producer finds its run's signal. The
  two-argument form uses `NEVER_SHUTTING_DOWN`, which is never set.

**Mutable only so that it is a heap object**, every field `const`. A scope stores its values in a
`PersistentDict{ScopedValue, Any}`, so an immutable value is boxed on every insert. One instance is
built per pipeline (`_app_context_seed`) and every request binds that same object, which costs one
insert and no box (#444). It used to be two `ScopedValue`s (`SERVING_APP`, `REQUEST_MAX_FIELDS`),
an `App` and an `Int64`: two inserts and two boxes per request.
"""
mutable struct RequestScope
    # `Union{…, Nothing}` spelled out: `Nullable` lives in `Types`, which loads after this.
    const app        :: Union{AbstractApp, Nothing}
    const max_fields :: Base.RefValue{Int64}
    const shutting_down :: ShutdownSignal
end

# The shutdown signal of a `RequestScope` that belongs to no server run: outside a request, and in
# a scope built without one. Shared, so building such a scope allocates nothing for it. Never set
# it; nothing would ever clear it. Nor wait on it: `Res.pause` checks for it by identity and parks
# on its own timer alone, so code outside a request never contends on this one shared table.
const NEVER_SHUTTING_DOWN = ShutdownSignal()

RequestScope(app, max_fields) = RequestScope(app, max_fields, NEVER_SHUTTING_DOWN)

"""
    REQUEST_SCOPE :: ScopedValue{RequestScope}

The request being handled, bound by the pipeline's outermost layer (`_app_context_seed`) for the
request's whole dynamic extent: every middleware, the handler, and any task the handler spawns.
`internalrequest` runs the same pipeline, so it binds it too.

Outside a request it holds no app and [`DEFAULT_MAX_FIELDS`](@ref), so a parser called directly --
in a test, a script -- is still capped.

It carries two things that cannot reach their readers through arguments:

- **The serving app**, for the argument-less `get_cookie(req, …)`/`set_cookie!(res, …)` (#308). They
  used to read the process-wide `CONTEXT[]`, so an app built with an explicit `App` -- the
  recommended handle since #31 -- silently wrote plaintext cookies and trusted raw client values,
  because the key lived on the serving app and the helpers looked somewhere else. A `Response`
  carries no request, so `set_cookie!(res, …)` cannot find the serving app from its arguments; a
  task-scoped binding is the one carrier both helpers can read. This is Spring's
  `RequestContextHolder`, with Julia's `ScopedValue` in place of a thread-local, which is what keeps
  it correct across `Threads.@spawn`.
- **The field cap** (#327). The parsers that enforce it (`Util`'s body parsers) load before `App`
  exists, so they read the cap from here rather than from the app.

A background worker run deliberately does not inherit it: `_spawn_detached` clears the dynamic
scope (#209).
"""
const REQUEST_SCOPE = ScopedValue{RequestScope}(RequestScope(nothing, Ref{Int64}(DEFAULT_MAX_FIELDS)))

"""
    request_max_fields() -> Int64

The field cap in force for the request being handled: `serve(max_fields = …)` inside a request,
[`DEFAULT_MAX_FIELDS`](@ref) outside one. `0` means unlimited (#327).
"""
request_max_fields()::Int64 = REQUEST_SCOPE[].max_fields[]

end
