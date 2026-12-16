# ── The request's state (#1049 step 5a) ──────────────────────────────────────────────────────────
#
# Included into `module Types` (src/types.jl), after `RouteResolution` and `WebSocketOriginPolicy`,
# which its fields name. Everything Nitro keeps per request lives in one `RequestState`, with a
# concrete field per slot, where it used to live under ~30 keys of HTTP.jl's `RequestContext`
# metadata, a `Dict{Symbol,Any}`: every read of one came back as `Any`. The application's own values
# go in `extensions(req)`, the role of Rust `http`'s `Extensions` (the reference #1049 chose), keyed
# by `Symbol` so that `req.context[:k]` moves to `Nitro.extensions(req)[:k]`.
#
# Until #1049 step 5b the state is stored under ONE key, `STATE_KEY`, of HTTP.jl's request context;
# 5b makes it a field of `Nitro.Request`. Nothing in Nitro reads or writes any other key of that
# context (`test/request_state_tests.jl` greps `src/` and `ext/` for it).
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

What [`cancel_token`](@ref Nitro.Core.cancel_token) returns: a request's cancellation token.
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

# The marker of a request whose app context was never stamped: distinct from `missing`, which is a
# stamped value (the serving app had none), so the seed's "only when absent" rule survives the move
# from `haskey(req.context, …)` to a field.
struct _NoAppContext end
const _NO_APP_CONTEXT = _NoAppContext()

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
    RequestState

Everything Nitro keeps about one request (#1049 step 5a): the router's result, the per-request
caches, the transport's slots, the session's and CSRF's flags, the authenticated identity, and the
application's own values (`extensions`). One allocation per request, made where the request is
built (`_transport_request`; `internalrequest` for a request the caller built), and created on
first use for any other request.

Internal. An application reads and writes it through the accessors (`getuser`/`setuser!`,
`getsession`/`setsession!`, `getsessionid`, `keep_session!`, `getcsrftoken`, `getip`/`setip!`,
`getpeerip`, `getparams`, `getprincipal`) and `Nitro.extensions(req)`.

Every field is concrete except the three noted `Any`, which hold the application's own values.
"""
mutable struct RequestState
    # ── The router (`_dispatch_resolved`, `_route_call`) ──
    params           :: Union{Nothing, PathParams}         # was `:params`: the router's, still encoded
    route            :: Union{Nothing, String}             # was `:route`: the matched pattern
    route_resolution :: Union{Nothing, RouteResolution}    # was ROUTE_RESOLUTION_KEY (#80)
    route_miss       :: Union{Nothing, Tuple{String,String}} # was ROUTE_MISS_KEY (#401)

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

    # ── The transport ──
    ip               :: Union{Nothing, IPv4, IPv6}  # `setip!`: the client, or `ExtractIP`'s resolution
    peer_ip          :: Union{Nothing, IPv4, IPv6}  # the socket peer `ExtractIP` saw first (#330)
    peer             :: Union{Nothing, _H1Peer}     # was _H1_CONN_KEY: the loop's connection (#1021)
    admission        :: Union{Nothing, _Admission}  # was _ADMISSION_KEY: the WebSocket budget (#376)
    cancel           :: Union{Nothing, CancelToken} # was REQUEST_CANCEL_STATE_KEY (#466, #661)
    forwarded_proto  :: Union{Nothing, String}      # was REQUEST_FORWARDED_PROTO_KEY (#374)
    ws_origins       :: Union{Nothing, WebSocketOriginPolicy}  # was REQUEST_WS_ORIGINS_KEY (#382)
    ws_taken         :: Bool                        # was REQUEST_WS_TAKEN_KEY

    # ── The app context (#31). `Any`: the payload passed to `serve(context = …)` is the
    #    application's own type, wrapped in a `Context{T}`, or `missing` when there is none; read
    #    through `getcontext(req, T)`, whose `::T` is the function barrier (nitro-core §7) ──
    app_context      :: Any

    # ── Authentication. `user` is `Any`: it is whatever the application's validator returned, read
    #    back as-is by `getuser` and narrowed with `isa` by the guards (`_request_claims`).
    #    `auth_claims` is `Any` for the same reason: a custom validator's `(user, claims)` pair
    #    stores its claims as given; Nitro's readers narrow them (`isa Principal` in
    #    `getprincipal`, `isa AbstractDict` in the claim guards) ──
    user             :: Any
    auth_claims      :: Any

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

    RequestState() = new(
        nothing, nothing, nothing, nothing,                                # router
        nothing, nothing, nothing, nothing, nothing, nothing, nothing,     # caches
        nothing, false, nothing, false,                                    # input, json
        nothing, nothing, nothing, nothing, nothing, nothing, nothing, false,  # transport
        _NO_APP_CONTEXT,
        nothing, nothing,                                                  # user, claims
        nothing, nothing, false, false, false,                             # session
        nothing, nothing, nothing, false, false, false,                    # csrf
        nothing)                                                           # ext
end

# The state is the request's, and it can hold a session or a token: never print it (the rule
# `App`'s and `CancelToken`'s `show` follow).
Base.show(io::IO, ::RequestState) = print(io, "RequestState(…)")

"""
    STATE_KEY

The one key of HTTP.jl's request context Nitro writes (#1049 step 5a): its value is the request's
`RequestState`. Internal; step 5b makes the state a field of `Nitro.Request` and drops it.
"""
const STATE_KEY = :__nitro_state

# The request's state, created on first use for a request Nitro did not build (a test's, or an
# application's own `HTTP.Request`). `getfield`, not `req.context`: HTTP.jl's property accessor
# creates the metadata `Dict` on first touch, and `RequestContext`'s `get` returns early when
# there is none.
@inline function _state(req::HTTP.Request)::RequestState
    ctx = getfield(req, :context)
    s = get(ctx, STATE_KEY, nothing)
    s isa RequestState && return s
    return _new_state!(ctx)
end

@noinline function _new_state!(ctx::HTTP.RequestContext)::RequestState
    s = RequestState()
    ctx[STATE_KEY] = s
    return s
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
function extensions(req::HTTP.Request)::Dict{Symbol,Any}
    s = _state(req)
    d = s.ext
    d === nothing || return d
    d = Dict{Symbol,Any}()
    s.ext = d
    return d
end
