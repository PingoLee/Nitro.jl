# ── The request's state (#1049 step 5a) ──────────────────────────────────────────────────────────
#
# Included into `module Types` (src/types.jl), after `RouteResolution` and `WebSocketOriginPolicy`,
# which its fields name. Everything Nitro keeps per request lives in one `RequestState`, with a
# concrete field per slot, where it used to live under ~30 keys of HTTP.jl's `RequestContext`
# metadata, a `Dict{Symbol,Any}`: every read of one came back as `Any`. The application's own values
# go in `extensions(req)`, the role of Rust `http`'s `Extensions` (the reference #1049 chose), keyed
# by `Symbol` so that `req.context[:k]` moves to `Nitro.extensions(req)[:k]`.
#
# Since #1049 step 5b the state is a field of `Nitro.Request`, defined below it: every request is
# built with one, and nothing in Nitro reads a context `Dict` any more (`test/request_state_tests.jl`
# greps `src/` and `ext/` for one).
#
# The three types the state names below were defined in `Core` (src/core/request.jl and
# src/core/transport.jl), after this module, and moved here so the fields that hold them are
# concrete. Their methods stay where they were.

# Per request. Created on the first `cancel_reason`/`cancel_requested`/`cancel_token` call, or by
# the loop (`_h1_request!`) before the body read when `serve(handler_timeout = …)` is set (#661), and never
# otherwise: a handler that never asks, on a server without a deadline, pays nothing.
#
# Every field is atomic or `const`. Reaching the token through `req` means reading the request's
# `RequestState`, which is not synchronized: hence "call `cancel_reason(req)` from the handler's
# task". Holding the state itself (`cancel_token(req)`, #662) needs no such lookup, so any task
# may read it.
# Nitro's own HTTP/1.1 loop (#1021 step 3): what a request's token probes (the connection's socket),
# and whether the request has been answered. One per request, written once to the state's `peer`.
# The loop sets `ended` once the response is written, on every path (`_h1_handle`), so a token
# made before that and one made after both read `:completed` without a second write to the
# request: a context write showed in the loop's 8,1 c=500 throughput (step 3's cost).
#
# `conn` is the connection itself, for a WebSocket upgrade, which takes it (#1021 step 5:
# `_ws_transport`, `_ws_commit!`, `_ws_buffered!`). Typed abstractly because `H1Conn` is defined
# after this file; its one reader asserts it back to `H1Conn`. The probe reads `tcp`, concrete, so
# the token's path never touches `conn`.
mutable struct _H1Peer
    const conn    :: AbstractH1Conn
    const tcp     :: Reseau.TCP.Conn
    @atomic ended :: Bool
end
_H1Peer(conn::AbstractH1Conn, tcp::Reseau.TCP.Conn) = _H1Peer(conn, tcp, false)

"""
    Nitro.CancelToken

What `cancel_token` returns: a request's cancellation token.
Public so a signature can name it (`parent::Union{Nothing, Nitro.CancelToken}`), not exported, and
opaque: `cancel_requested` and `cancel_reason` are its whole interface, and its fields are not API.

It shows as its state alone, `CancelToken(reason = :none, deadline = :armed, ended = false)`. It
never prints the request it belongs to, whose headers can carry a cookie or a bearer token.
"""
mutable struct CancelToken
    # The first cause, or `:none`. Written only by `_settle_cancel!`, a CAS: first cause wins.
    @atomic reason        :: Symbol
    @atomic next_probe_ns :: UInt64
    # The handler's deadline as a `time_ns()` value, `0` for none (#661). Written when the state is
    # created and once more, to `0`, when the handler returns (`_disarm_deadline!`): the deadline
    # bounds the handler, not what outlives it (a streamed body's producer, a spawned task).
    @atomic deadline_ns   :: UInt64
    # Set by `internalrequest` once its pipeline has returned, and by a WebSocket's end
    # (`_end_websocket_request!`). A request `serve` serves otherwise ends at its `_H1Peer`'s
    # `ended`, which the loop sets once the response is written (`_ended`), so that path writes
    # nothing here.
    @atomic ended         :: Bool
    # The signal of the server run that is handling this request (`RequestScope`), captured when
    # the state is created: the run's signal, not whatever scope a later call happens to run in.
    const shutting_down   :: Constants.ShutdownSignal
    # What the disconnect probe asks (#466): the request's `_H1Peer` (the connection's Reseau socket
    # and the request's end, #1021 step 3), or `nothing` for a request with no socket of its own
    # (`internalrequest`). The `HTTP.Stream` member went with HTTP.jl's server (#1021 step 9).
    const peer            :: Union{Nothing, _H1Peer}
end

CancelToken(shutting_down::Constants.ShutdownSignal, peer::Union{Nothing, _H1Peer},
             deadline_ns::UInt64 = zero(UInt64)) =
    CancelToken(:none, zero(UInt64), deadline_ns, false, shutting_down, peer)

# One request's standing against the two caps (#298, #376). Allocated only when a cap is
# configured, so an uncapped server's request path is exactly what it was.
#
# `held` is whether this request still holds a `max_concurrent_requests` slot. It is released from
# up to four places — a refused 413 before its swallow (#894), the early SSE release, a WebSocket's
# switch to its own budget, and the outer `finally` — and `_release_request_slot!` makes that
# exactly-once by construction rather than by the order they happen to run in. Nitro's own path
# runs all of them on one task; the CAS is
# what keeps a middleware that runs the handler on another task and gives up on it (a timeout
# pattern) from releasing twice and letting the cap drift upward.
mutable struct _Admission
    @atomic held         :: Bool
    const in_flight      :: Threads.Atomic{Int64}
    const upgraded       :: Threads.Atomic{Int64}
    const upgraded_limit :: Int64   # `max_upgraded_connections`; 0 = WebSockets keep their slot
    # Whether the loop buffered a body for this request (`_h1_request!`). Recorded where the body is
    # read, not inferred from the `req` the handler later sees, because that one may be a copy a
    # middleware rebuilt, while the connection still holds the original, and its body, to the end.
    body_buffered        :: Bool
end

# A body its handler reads (`path(…; stream_body = true)`, #1026): one per request with a body to such
# a route, made by the loop (`_h1_request!`) or by `internalrequest`. `src/core/streambody.jl` reads it.
#
# `conn` is typed abstractly for the reason `_H1Peer.conn` is; `nothing` when the body is already in
# memory. `lock` is held while the body is read, so a task the handler spawned and the end of the
# request never use the connection at once. `sealed` tells a reader the request is over.
mutable struct StreamedBody
    const conn     :: Union{Nothing, AbstractH1Conn}
    const dir      :: Union{Nothing, SpoolDir}
    const limits   :: HTTP1Limits
    const chunked  :: Bool
    const limit    :: Int64      # the route's body cap, `0` for none
    const read_ns  :: Int64      # `read_timeout`, from the first read
    const lock     :: ReentrantLock
    const spools   :: Vector{SpoolFile}
    left           :: Int64      # declared bytes not read yet
    total          :: Int64      # chunked: bytes decoded
    expect         :: Bool       # a `100 Continue` is owed
    begun          :: Bool
    taken          :: Bool       # a `MultipartReader` was made: only it reads
    ended          :: Bool       # read to its end: the connection can carry another request
    failure        :: Union{Nothing, Exception}   # thrown again by every later read
    out            :: Vector{UInt8}
    @atomic sealed :: Bool       # no more reads: the response was chosen, or the server gave up
    @atomic abandoned :: Bool    # the server gave up (a forced close): whoever holds the files removes them
end

StreamedBody(conn::Union{Nothing, AbstractH1Conn}, dir::Union{Nothing, SpoolDir}, limits::HTTP1Limits,
             chunked::Bool, declared::Int64, limit::Int64, read_ns::Int64, expect::Bool) =
    StreamedBody(conn, dir, limits, chunked, limit, read_ns, ReentrantLock(), SpoolFile[], declared,
                 zero(Int64), expect, false, false, false, nothing, UInt8[], false, false)

Base.show(io::IO, ::StreamedBody) = print(io, "StreamedBody(…)")

# What five of the fields below carry. They were keys of the request context, each documented
# where its constant was defined (src/types.jl) until #1049 step 5a:
#
# `route_resolution` (was `ROUTE_RESOLUTION_KEY`):
#
# Carries the `RouteResolution` `compose` produced for this request
# (#80). Internal.
#
# `route_miss` (was `ROUTE_MISS_KEY`):
#
# Set to the `(method, target)` that missed where Nitro answers "no route here":
# the router's 404/405, a static mount's miss, the `serve(prefix = …)` strip's 404, and
# OriginForm's 400 (#401). Internal; read it through
# `route_missed(req)`. It is a positive marker on purpose: `route` is only written when the
# terminal handler runs, so its absence also covers a request a guard or middleware refused on a
# real route, and an access log must not mistake those for probes.
#
# `forwarded_proto` (was `REQUEST_FORWARDED_PROTO_KEY`):
#
# Carries the request scheme (`"http"` or `"https"`) a **trusted** proxy reported
# in `X-Forwarded-Proto` (#374) or `Forwarded: proto=` (#383). Written only by `ExtractIP(forwarded_proto = …)` for a hop that
# matches its `trusted_proxies`, and read by the WebSocket upgrade's Origin check. Internal — absent
# means "no trusted proxy said", and the transport's own scheme applies.
#
# `ws_origins` (was `REQUEST_WS_ORIGINS_KEY`):
#
# Carries the `WebSocketOriginPolicy` a `WebSocketOrigins` middleware
# installed (#382). Every such layer REPLACES it as the request passes inward, so the one closest to
# the route wins. Read once by the WebSocket upgrade's Origin check, and consulted only after the
# same-origin rule has said no. Internal — absent means same-origin only.
#
# `ws_taken` (was `REQUEST_WS_TAKEN_KEY`):
#
# Set to `true` once a WebSocket upgrade has taken the request's connection (its
# handshake answer, `101` or a refusal, is on the wire). The handler's return value then reaches no
# client, so the serializer's check that a middleware returned a response (`_not_a_response`) lets it
# pass without logging, as `serve` did when it read the started stream (#1021 step 9). Internal.

"""
    RequestStateCold

The half of a request's `RequestState` that most requests
never write (#1069): the per-request caches, the transport's optional slots, the session's and
CSRF's, and `extensions`. Allocated on the first write to any of them (`_cold`), so a request that
uses none of them, a plain GET above all, never allocates it. Internal, and named nowhere outside
this file: every read and write goes through `RequestState`'s `getproperty`/`setproperty!`.
"""
mutable struct RequestStateCold
    # ── Per-request caches (#38, #539). `nothing` = not built yet ──
    pathparams       :: Union{Nothing, Dict{String,String}}  # decoded `params`; never caches `nothing`
    query            :: Union{Nothing, Dict{String,String}}
    header_map       :: Union{Nothing, Dict{String,String}}  # lowercased names, for the `Header` extractor
    multipart        :: Union{Nothing, Dict{String, Union{FormFile, Vector{FormFile}, String, Vector{String}}}}
    form             :: Union{Nothing, Dict{String,String}}
    files            :: Union{Nothing, Dict{String, Union{FormFile, Vector{FormFile}}}}
    post             :: Union{Nothing, Dict{String, Union{String, Vector{String}}}}
    input            :: Union{Nothing, Dict{String,Any}}     # `payload(req)`
    input_routed     :: Bool                                 # `input` was built after the router ran
    # Any JSON value, `nothing` included (an absent or non-JSON body answers `nothing` and is cached
    # as such), hence the flag. `Any` because a parse returns any JSON type; `getjson` returns it
    # as-is, and Nitro's own readers narrow it with `isa` (`with_json_value`, `merge_request_input!`).
    json             :: Any
    json_cached      :: Bool
    # The transport's, but here: beside another `Bool` it takes no word of its own, which keeps the
    # struct in the size class it had before `stream` (#1026).
    ws_taken         :: Bool                        # was REQUEST_WS_TAKEN_KEY

    # ── The transport's optional slots ──
    peer_ip          :: Union{Nothing, IPv4, IPv6}  # the socket peer `ExtractIP` saw first (#330)
    admission        :: Union{Nothing, _Admission}  # was _ADMISSION_KEY: the WebSocket budget (#376)
    cancel           :: Union{Nothing, CancelToken} # was REQUEST_CANCEL_STATE_KEY (#466, #661)
    forwarded_proto  :: Union{Nothing, String}      # was REQUEST_FORWARDED_PROTO_KEY (#374)
    ws_origins       :: Union{Nothing, WebSocketOriginPolicy}  # was REQUEST_WS_ORIGINS_KEY (#382)
    stream           :: Union{Nothing, StreamedBody}  # the body of a `stream_body` route (#1026)

    # ── `SessionMiddleware` ──
    session          :: Union{Nothing, Dict{String,Any}}
    session_id       :: Union{Nothing, String}
    session_new      :: Bool   # minted in this request, so not in the store yet
    session_modified :: Bool   # `keep_session!`: save it even unchanged (#317)
    session_auth_rehash :: Bool  # `rehash_session!`

    # ── `CSRFMiddleware` ──
    csrf_token       :: Union{Nothing, String}   # the masked token a handler may embed (`getcsrftoken`)
    csrf_raw         :: Union{Nothing, String}   # the client's verified raw token
    csrf_binding     :: Union{Nothing, String}   # the session id that token is bound to, at entry
    csrf_active      :: Bool
    csrf_requested   :: Bool                     # `csrf_token!` was called: the response carries it
    csrf_minted_here :: Bool

    # ── The application's own values: `extensions(req)`, allocated on first use ──
    ext              :: Union{Nothing, Dict{Symbol,Any}}

    RequestStateCold() = new(
        nothing, nothing, nothing, nothing, nothing, nothing, nothing,     # caches
        nothing, false, nothing, false, false,                             # input, json, ws_taken
        nothing, nothing, nothing, nothing, nothing, nothing,              # transport
        nothing, nothing, false, false, false,                             # session
        nothing, nothing, nothing, false, false, false,                    # csrf
        nothing)                                                           # ext
end

"""
    RequestState

Everything Nitro keeps about one request (#1049 step 5a): the router's result, the per-request
caches, the transport's slots, the session's and CSRF's flags, the authenticated identity, and the
application's own values (`extensions`). It is the request's `state` field (#1049 step 5b), made
with the request.

Internal. An application reads and writes it through the accessors (`getuser`/`setuser!`,
`getsession`/`setsession!`, `getsessionid`, `keep_session!`, `getcsrftoken`, `getip`/`setip!`,
`getpeerip`, `getparams`, `getprincipal`) and `Nitro.extensions(req)`.

**Two halves (#1069).** The fields a served request writes, whatever it is (the route, the
pipeline's scope, the client's address and connection), and the authenticated identity, are
`RequestState`'s own: 96 bytes, one 112-byte allocation. Their size is a multiple of 16, because
`ip` can hold an `IPv6`, so one more pointer field takes the struct to 112 bytes and the
allocation to 128: #1073 moved the app context into the pipeline's scope to add `scope` here. Everything else lives in a `RequestStateCold` that the
first write to one of its fields allocates (`_cold`). A
plain request never writes one, so it never allocates the 240 bytes they take. `getproperty` and
`setproperty!` hide the split: `st.session` reads the cold half's field, or its default (`nothing`,
`false`) when the request has none, and `st.session = x` creates it. Every `st.field` in Nitro is
written as before.

Every field is concrete except the three noted `Any`, which hold the application's own values.
"""
mutable struct RequestState
    # ── The router (`_dispatch_resolved`, `_route_call`) ──
    params           :: Union{Nothing, PathParams}         # was `:params`: the router's, still encoded
    route            :: Union{Nothing, String}             # was `:route`: the matched pattern
    route_resolution :: Union{Nothing, RouteResolution}    # was ROUTE_RESOLUTION_KEY (#80)
    route_miss       :: Union{Nothing, Tuple{String,String}} # was ROUTE_MISS_KEY (#401)

    # ── The transport: what the loop writes for every served request ──
    ip               :: Union{Nothing, IPv4, IPv6}  # `setip!`: the client, or `ExtractIP`'s resolution
    peer             :: Union{Nothing, _H1Peer}     # was _H1_CONN_KEY: the loop's connection (#1021)

    # ── Authentication. `user` is `Any`: it is whatever the application's validator returned, read
    #    back as-is by `getuser` and narrowed with `isa` by the guards (`_request_claims`).
    #    `auth_claims` is `Any` for the same reason: a custom validator's `(user, claims)` pair
    #    stores its claims as given; Nitro's readers narrow them (`isa Principal` in
    #    `getprincipal`, `isa AbstractDict` in the claim guards). Here, not in the cold half: every
    #    authenticating middleware writes both (`_set_auth_claims!` writes `nothing` too), and the
    #    struct stays in its 112-byte size class with them, so a bearer request never allocates the
    #    cold half either (#1069) ──
    user             :: Any
    auth_claims      :: Any

    # ── The pipeline running the request (#1073): its app, field cap, run's shutdown signal and
    #    app context (#31: `getcontext(req, T)` reads it there). `_app_context_seed` stores its
    #    own, built once per pipeline, so the write is one pointer and allocates nothing; a request
    #    no pipeline has run holds the shared default ──
    scope            :: Constants.RequestScope

    # ── The rest, allocated on first write (`_cold`) ──
    cold             :: Union{Nothing, RequestStateCold}

    RequestState() = new(nothing, nothing, nothing, nothing, nothing, nothing,
                         nothing, nothing, Constants.DEFAULT_REQUEST_SCOPE, nothing)
end

# The cold half's defaults, for a request that has none: read, never written (`_cold` hands it out
# only for a read, and `setproperty!` never writes through a read).
const _COLD_DEFAULT = RequestStateCold()

"""
    _cold(st, write::Bool) -> RequestStateCold

The one way to the cold half (#1069). For a read (`write = false`), the request's own, or the shared
defaults (`_COLD_DEFAULT`) when it has none, so a read never allocates. For a write, the request's
own, allocated on the first one. Only `getproperty` and `setproperty!` below call it.
"""
@inline function _cold(st::RequestState, write::Bool)::RequestStateCold
    c = getfield(st, :cold)
    c === nothing || return c
    write || return _COLD_DEFAULT
    c = RequestStateCold()
    setfield!(st, :cold, c)
    return c
end

# `hasfield` on a constant field name folds, so `st.session` infers the cold field's own type.
@inline function Base.getproperty(st::RequestState, f::Symbol)
    hasfield(RequestState, f) && return getfield(st, f)
    return getfield(_cold(st, false), f)
end

@inline function Base.setproperty!(st::RequestState, f::Symbol, v)
    hasfield(RequestState, f) && return setfield!(st, f, convert(fieldtype(RequestState, f), v))
    T = fieldtype(RequestStateCold, f)
    # A write of a field's own default to a request with no cold half changes nothing a read can
    # see (it reads that default), so it allocates nothing: a clear to `nothing`, or a flag set to
    # `false`. Against the field's default, not any `nothing` or `false`: `json` defaults to
    # `nothing`, and a parsed JSON `false` must be stored.
    getfield(st, :cold) === nothing && v === getfield(_COLD_DEFAULT, f) && return convert(T, v)
    return setfield!(_cold(st, true), f, convert(T, v))
end

Base.propertynames(::RequestState, private::Bool = false) =
    (filter(!=(:cold), fieldnames(RequestState))..., fieldnames(RequestStateCold)...)

# The state is the request's, and it can hold a session or a token: never print it (the rule
# `App`'s and `CancelToken`'s `show` follow).
Base.show(io::IO, ::RequestState) = print(io, "RequestState(…)")

"""
    Nitro.Request
    Request(method, target, headers = [], body = UInt8[]; host = nothing, trailers = nothing,
            proto_major = 1, proto_minor = 1, close = false)
    Request(method, target; headers = [], body = UInt8[], …)

An HTTP request: what a handler and a middleware receive. One concrete type (#1049 step 5b), in
place of HTTP.jl's `Request{B}`:

- `method`, `target`: the request line, as sent;
- `headers`: a `Headers`; read them with `Nitro.header(req, name)`;
- `trailers`: a chunked body's trailers, or `nothing`;
- `body`: the body's bytes, read whole under `serve(max_body_bytes = …)`. An empty body is one shared
  empty vector. **Read it, never mutate it**, and note that `String(req.body)` takes the vector and
  empties it (Julia's `String(::Vector{UInt8})`): read text with `text(req)` or
  `String(copy(req.body))`. On a route declared `stream_body = true` it is **undefined** until and
  after the body is read, and reading the field throws an `UndefRefError`: use `multipart(req)`;
- `host`, `proto_major`, `proto_minor`, `close`: the authority, the HTTP version, and whether the
  connection closes after this request;
- `state`: what Nitro keeps about the request (a `RequestState`). Internal: read it through the
  accessors (`getparams`, `getsession`, `getuser`, …), and keep the application's own values in
  `Nitro.extensions(req)`.

The constructor is for tests and for `internalrequest`; the server builds every request it serves
itself. `headers` is copied (`Headers(items)`), and a `String` body is copied into bytes.
"""
mutable struct Request <: Messages.AbstractRequest
    method      :: String
    target      :: String
    headers     :: Headers
    trailers    :: Union{Nothing, Headers}
    host        :: Union{Nothing, String}
    proto_major :: UInt8
    proto_minor :: UInt8
    close       :: Bool
    state       :: RequestState
    # Last, so it can be left undefined: a streamed body (#1026) is on its connection, and a read of
    # this field must throw rather than find an empty vector. Julia checks for that on its own.
    body        :: Vector{UInt8}

    Request(method::String, target::String, headers::Headers, trailers::Union{Nothing, Headers},
            body::Vector{UInt8}, host::Union{Nothing, String}, proto_major::UInt8, proto_minor::UInt8,
            close::Bool, state::RequestState) =
        new(method, target, headers, trailers, host, proto_major, proto_minor, close, state, body)
    Request(method::String, target::String, headers::Headers, host::Union{Nothing, String},
            proto_major::UInt8, proto_minor::UInt8, close::Bool, state::RequestState) =
        new(method, target, headers, nothing, host, proto_major, proto_minor, close, state)
end

# Whether the request holds body bytes in memory. `false` for a streamed body (#1026).
_holds_body(req::Request)::Bool = isdefined(req, :body) && !isempty(req.body)

# The body of every request that has none. Shared: nothing writes to a request's body.
const EMPTY_BODY = UInt8[]

_request_body(::Nothing)::Vector{UInt8} = EMPTY_BODY
_request_body(body::Vector{UInt8})::Vector{UInt8} = isempty(body) ? EMPTY_BODY : body
_request_body(body::AbstractVector{UInt8})::Vector{UInt8} = isempty(body) ? EMPTY_BODY : Vector{UInt8}(body)
_request_body(body::AbstractString)::Vector{UInt8} =
    isempty(body) ? EMPTY_BODY : Vector{UInt8}(codeunits(String(body)))
_request_body(body) = throw(ArgumentError(
    "a Nitro.Request body must be a String, a byte vector or `nothing`; got a $(typeof(body))"))

_request_trailers(::Nothing) = nothing
_request_trailers(t) = (h = copy(Messages.mkheaders(t)); isempty(h) ? nothing : h)

function _make_request(method::AbstractString, target::AbstractString, headers, body;
                       host::Union{Nothing, AbstractString} = nothing, trailers = nothing,
                       proto_major::Integer = 1, proto_minor::Integer = 1, close::Bool = false)
    isempty(method) && throw(ArgumentError("method must not be empty"))
    isempty(target) && throw(ArgumentError("target must not be empty"))
    (0 <= proto_major <= typemax(UInt8)) || throw(ArgumentError("proto_major must fit in UInt8"))
    (0 <= proto_minor <= typemax(UInt8)) || throw(ArgumentError("proto_minor must fit in UInt8"))
    return Request(String(method), String(target), copy(Messages.mkheaders(headers)),
                   _request_trailers(trailers), _request_body(body),
                   host === nothing ? nothing : String(host), UInt8(proto_major),
                   UInt8(proto_minor), close, RequestState())
end

Request(method::AbstractString, target::AbstractString, headers, body = nothing; kwargs...) =
    _make_request(method, target, headers, body; kwargs...)
Request(method::AbstractString, target::AbstractString; headers = nothing, body = nothing, kwargs...) =
    _make_request(method, target, headers, body; kwargs...)

# A request's headers can carry a cookie or a bearer token, and its body the client's data: show
# the request line and the shape, never a value (the rule `App`'s and `CancelToken`'s `show` follow).
function Base.show(io::IO, req::Request)
    print(io, "Nitro.Request(\"", req.method, " ", req.target, "\", ", length(req.headers), " headers, ")
    isdefined(req, :body) ? print(io, length(req.body), " body bytes)") : print(io, "a streamed body)")
end

Messages._request_type() = Request

# The request's state. A field since #1049 step 5b: every request is built with one.
@inline _state(req::Request)::RequestState = req.state

# The pipeline's scope, for the modules that load before this one (#1073): the body parsers' field
# cap (`Constants.field_cap`) and the stream builders' shutdown signal (`Res.sse`, `Res.stream`).
@inline Constants.request_scope(req::Request)::Constants.RequestScope = req.state.scope

@inline function Constants.body_mode(req::Request)::UInt8
    stream = req.state.stream
    stream === nothing && return Constants.BODY_ORDINARY
    return stream.conn === nothing ? Constants.BODY_IN_MEMORY : Constants.BODY_ON_CONNECTION
end

"""
    Nitro.extensions(req) -> Dict{Symbol, Any}

The application's own per-request values, keyed by `Symbol`: what a middleware hands a handler
down the same request. Created empty on first call, and the same `Dict` on every later one.

```julia
function tenant_middleware(handler)
    return function (req)
        Nitro.extensions(req)[:tenant] = resolve_tenant(req)
        return handler(req)
    end
end

current_tenant(req) = Nitro.extensions(req)[:tenant]::Tenant
```

Values come back as `Any`: assert the type where you read one (`::Tenant` above), which is the
function barrier that keeps the code after it typed (nitro-core §7). Public, not exported:
`extensions` is too generic a name for every `using Nitro` namespace. It replaces writing to
`req.context`, which Nitro no longer reads (#1049 step 5a).
"""
function extensions(req::Request)::Dict{Symbol,Any}
    s = _state(req)
    d = s.ext
    d === nothing || return d
    d = Dict{Symbol,Any}()
    s.ext = d
    return d
end
