# `Messages`: Nitro's HTTP message types and their header verbs (#1049).
#
# Step 5b puts Nitro's own message types here, in place of HTTP.jl's:
#
# - `Headers`, an ordered vector of name/value pairs. Duplicates are kept apart, names are stored as
#   given (the parser gives them in canonical form), and every lookup folds ASCII case;
# - the response bodies Nitro builds, and `ResponseBody`, their closed `Union` (not `Body`, the
#   name of the request-body extractor);
# - `Response`, one concrete type whose `body` is a `ResponseBody`;
# - `AbstractRequest`, the declaration `Types.Request` subtypes. `Request` holds the request's
#   `RequestState` as a field, and that type names the router's and the app's types, so `Request` is
#   defined beside it in `Types`. The modules that load before `Types` (`Res`, `Util`) name a request
#   as `AbstractRequest`, which has one concrete subtype: a method is still compiled for `Request`.
#
# The reference is Rust's `http` crate as axum uses it (#1049's design): a request and a response are
# values; a response is built by the handler and rebuilt, never mutated, by middleware (nitro-core
# §4). The body is one closed `Union` instead of axum's erased `Body`, because that is what a
# trimmed image can dispatch on statically (`with_body`, src/routeendpoint.jl).
#
# The **header verbs** (step 5a) are `header`, `headers`, `hasheader`, `setheader!`, `appendheader!`
# and `headercontains`. They are **public but not exported** (`Nitro.header(req, "Accept")`): names
# this generic do not belong in every `using Nitro` namespace. They answer exactly as HTTP.jl 2.16's
# functions of the same names do (`src/http_core.jl`, MIT, notice in `LICENSE.md`), which stay the
# oracle: `test/header_verbs_tests.jl` holds the two to the same answers over a header corpus,
# through the test converters (`test/.helpers/http_oracle.jl`). A name matches in any ASCII case,
# without allocating and without lowercasing the caller's key.
#
# Two pieces of the server's vocabulary live here too, for the load order alone: the run's shutdown
# signal (#1073) and the lingering close (#1079), whose socket half the HTTP/1.1 loop and a WebSocket
# the server closes share.
#
# Loaded first among Nitro's modules (src/core.jl): `Errors` names `Response`, and every module
# after it can import this one. It depends on nothing in Nitro.
module Messages

import Reseau

export Headers, Response

# ── Headers ───────────────────────────────────────────────────────────────────────────────────

# The marker of the one constructor that adopts a vector as it is.
struct _Adopt end

"""
    Nitro.Headers
    Headers(items)
    Headers(n::Integer)

An HTTP message's headers: an ordered vector of `name => value` pairs, both `String`. A name may
repeat (every `Set-Cookie` is its own entry), names are stored as spelled, and every lookup through
the header verbs (`Nitro.header` & co.) folds ASCII case.

`items` may be a vector, a dictionary or a tuple of pairs or 2-tuples. It is copied, and a header
with the same name as the one before it is joined onto it, as `Nitro.appendheader!` joins one: the rule HTTP.jl's `Headers(items)` follows.
`Headers(n)` is an empty collection with room for `n` headers.
"""
struct Headers <: AbstractVector{Pair{String,String}}
    entries::Vector{Pair{String,String}}
    Headers(entries::Vector{Pair{String,String}}, ::_Adopt) = new(entries)
end

Headers() = Headers(Pair{String,String}[], _Adopt())

function Headers(hint::Integer)
    hint < 0 && throw(ArgumentError("hint must be >= 0"))
    h = Headers()
    sizehint!(h.entries, Int(hint))
    return h
end

Headers(h::Headers) = Headers(copy(h.entries), _Adopt())
Headers(items::AbstractDict) = mkheaders(items)
Headers(items::AbstractVector) = mkheaders(items)
Headers(items::Tuple) = mkheaders(items)
Headers(items::Union{Pair,Tuple}...) = mkheaders(items)

Base.copy(h::Headers) = Headers(h)
Base.IndexStyle(::Type{Headers}) = IndexLinear()
Base.size(h::Headers) = (length(h.entries),)
Base.length(h::Headers) = length(h.entries)
Base.isempty(h::Headers) = isempty(h.entries)
Base.empty!(h::Headers) = (empty!(h.entries); h)
Base.iterate(h::Headers, state...) = iterate(h.entries, state...)
Base.getindex(h::Headers, i::Int) = h.entries[i]
Base.sizehint!(h::Headers, n::Integer) = (sizehint!(h.entries, n); h)

@inline _pair(key, value)::Pair{String,String} = String(key) => String(value)

function Base.setindex!(h::Headers, item, i::Int)
    h.entries[i] = _pair(first(item), last(item))
    return h.entries[i]
end

Base.setindex!(h::Headers, value, key::Union{Symbol,AbstractString}) =
    setheader!(h, String(key) => string(value))

function Base.push!(h::Headers, item)
    push!(h.entries, _pair(first(item), last(item)))
    return h
end

function Base.append!(h::Headers, items)
    for (key, value) in mkheaders(items)
        appendheader!(h, key => value)
    end
    return h
end

function Base.merge!(h::Headers, items)
    for (key, value) in mkheaders(items)
        if _eqfold(key, "Set-Cookie")
            push!(h.entries, key => value)
        else
            setheader!(h, key => value)
        end
    end
    return h
end

function _append_header_values!(h::Headers, key, value)
    if value isa AbstractVector && !(value isa AbstractString)
        for item in value
            appendheader!(h, String(key) => String(item))
        end
        return h
    end
    appendheader!(h, String(key) => String(value))
    return h
end

"""
    Nitro.mkheaders(items) -> Headers

`items` as a `Headers`: `nothing`, a pair or 2-tuple, a dictionary, or an iterable of pairs or
2-tuples. A `Headers` is returned as is, without a copy. Each value, and each element of a vector
value, is added with `appendheader!`, which joins it onto the
previous header when the names match. HTTP.jl 2.16's `mkheaders`, ported.
"""
function mkheaders(items)
    items === nothing && return Headers()
    items isa Headers && return items
    h = Headers()
    if items isa AbstractDict
        for (k, v) in pairs(items)
            _append_header_values!(h, k, v)
        end
        return h
    elseif items isa Pair
        _append_header_values!(h, items.first, items.second)
        return h
    elseif items isa Tuple && length(items) == 2 && !(items[1] isa Union{Pair,Tuple})
        _append_header_values!(h, items[1], items[2])
        return h
    end
    for item in items
        if item isa Pair
            _append_header_values!(h, item.first, item.second)
            continue
        end
        if item isa Tuple && length(item) == 2
            _append_header_values!(h, item[1], item[2])
            continue
        end
        throw(ArgumentError("unsupported header entry type $(typeof(item)); expected Pair or 2-tuple"))
    end
    return h
end

"""
    Nitro.removeheader!(h, key) -> h

Removes every header named `key`, in any case.
"""
function removeheader!(h::Headers, key::AbstractString)
    filter!(entry -> !_eqfold(entry.first, key), h.entries)
    return h
end

# ── Bodies ────────────────────────────────────────────────────────────────────────────────────
#
# What a response's `body` holds besides a `String` or a `Vector{UInt8}`. The structs are here so
# that `Response`'s `ResponseBody` can name them; their methods live where they are built (`Res`,
# src/core/filebody.jl). A streamed body is read with `body_read!` until it returns `0`, and released
# with `body_close!`: the protocol HTTP.jl's `AbstractBody` had, under Nitro's own names.

"""
    Nitro.AbstractBody

The supertype of the response bodies Nitro builds other than a `String` or a `Vector{UInt8}`: an
empty body, a range of bytes, and the streamed ones (a file, `Res.stream`, `Res.sse`). Internal.
"""
abstract type AbstractBody end

"""
    body_read!(body, dst::Vector{UInt8}) -> Int

Read up to `length(dst)` bytes of a streamed body into `dst`; `0` once it is drained or closed.
"""
function body_read! end

"""
    body_close!(body)

Release a streamed body: its file handle, or its producer's stream. Idempotent.
"""
function body_close! end

"""
    body_closed(body) -> Bool

Whether a streamed body has been closed.
"""
function body_closed end

"""
    EmptyBody()

A body of no bytes: what a bodyless status, a `HEAD`-style answer or `Res.status` carries.
"""
struct EmptyBody <: AbstractBody end

body_read!(::EmptyBody, ::Vector{UInt8})::Int = 0
body_close!(::EmptyBody) = nothing
body_closed(::EmptyBody)::Bool = true

# The bytes of one range of an in-memory source (`Res._servecontent`'s 206).
const RangeBytes = SubArray{UInt8, 1, Vector{UInt8}, Tuple{UnitRange{Int64}}, true}

"""
    RangeBody(data)

One range of an in-memory source, as a view: `Res.file` and the static mounts' `206` over bytes.
`data` is borrowed, never consumed, so the response can be written again.
"""
struct RangeBody <: AbstractBody
    data::RangeBytes
end

# The two buffered body types answer `isempty`, as a `String` or bytes body does (#1097), so a test
# can ask it of any buffered `resp.body`. A streamed body does not: its emptiness is not known until
# it is read, and asking must not read it.
Base.isempty(::EmptyBody) = true
Base.isempty(body::RangeBody) = isempty(body.data)

"""
    SeekableFileBody{I<:IO}

A file's bytes, or one range of them, read as the response is written: `remaining` bytes from
`io`'s current position. `owns_io` says whether closing the body closes `io`. Reading it to the end
closes it, as HTTP.jl's `_SeekableResponseBody` does (ported from HTTP 2.16's
`src/http_server_files.jl`, MIT, notice in LICENSE.md).

The body of every streamed file Nitro serves since #1021 step 4: a mount's file over its
`stream_threshold` and `Res.file(req, path)` streamed, built by `Res._servecontent` (#1049 step 3).
A response carries `SeekableFileBody{IOStream}`, the one `ResponseBody` names. Its methods are in `Res`.
"""
mutable struct SeekableFileBody{I<:IO} <: AbstractBody
    io::I
    remaining::Int64
    owns_io::Bool
    @atomic closed::Bool
end

# ── The server run's shutdown signal ───────────────────────────────────────────────────────────
# Here, not in `Constants`, since #1073: a stream body (`ByteStream`, below) holds the signal of the
# run that built it, and `Messages` loads first. `Constants` imports these names back.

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

# The shutdown signal of a pipeline that belongs to no server run, and of a request no pipeline has
# run (`Constants.DEFAULT_REQUEST_SCOPE`). Shared, so building such a scope allocates nothing for
# it. Never set it; nothing would ever clear it. Nor wait on it: `Res.pause` checks for it by
# identity and parks on its own timer alone, so code outside a server run never contends on this
# one shared table.
const NEVER_SHUTTING_DOWN = ShutdownSignal()

"""
    Res.ByteStream

The body of a `Res.stream` response: what its producer writes to. `write(body, bytes)` (or a
string) queues bytes for the client, `isopen(body)` says whether the client can still receive them,
and `close(body)` ends the response. Its fields are not API; its methods are in `Res`.

`shutting_down` is the shutdown signal of the server run whose request built it
(`Res.stream(req)`, `Res.sse(req)`, #1073): what `Res.pause` waits on, from the producer's own task.
`NEVER_SHUTTING_DOWN` for a stream built from a request no pipeline has run.
"""
mutable struct ByteStream <: AbstractBody
    const buffer::Base.BufferStream
    const lock::ReentrantLock
    const max_len::Int
    const shutting_down::ShutdownSignal
end

"""
    Res.SSEStream

The body of a `Res.sse` response: what its producer writes `SSEEvent`s to. Built on
`ByteStream`, with the event framing on top. Its fields are
not API; its methods are in `Res`.
"""
struct SSEStream <: AbstractBody
    bytes::ByteStream
end

"""
    Nitro.Core.Messages.ResponseBody

What a `Response`'s `body` holds: a closed `Union` of the
bodies Nitro builds. A `String` or a `Vector{UInt8}` is stored as given and can be sent any number of
times; the others are `AbstractBody`s.

It has seven members, past Julia's union-splitting limit of four, so code that reads `resp.body`
without `with_body` dispatches on it at run time.
"""
const ResponseBody = Union{String, Vector{UInt8}, EmptyBody, RangeBody, SeekableFileBody{IOStream},
                   ByteStream, SSEStream}

# ── Response ──────────────────────────────────────────────────────────────────────────────────

"""
    Nitro.Response
    Response(status, [body]; headers = [], reason = "", trailers = nothing, content_length = -1,
             proto_major = 1, proto_minor = 1, close = false)
    Response(status; body, …)
    Response(status, headers, body)
    Response(status, headers; body = nothing)
    Response(body)

An HTTP response: what a handler returns. One concrete type (#1049 step 5b); `body` is a
`ResponseBody`.

Handlers build responses with `Res` (`Res.json`, `Res.send`, …); the constructor is for a fixed
response a middleware returns. `body` may be a `String`, a byte vector, `nothing` or a `ResponseBody` member. A
`String` or a byte vector is stored as given, so one `Response` can be returned for many requests.
`content_length` defaults to that body's length. `Response(body)` is status 200. `headers` is
copied, and adjacent headers of the same name are joined (`Headers(items)`).

Never mutate a response an inner middleware returned: build a new one (nitro-core §4).
"""
mutable struct Response
    status::Int
    reason::String
    headers::Headers
    trailers::Union{Nothing, Headers}
    body::ResponseBody
    content_length::Int64
    proto_major::UInt8
    proto_minor::UInt8
    close::Bool
end

# What a constructor stores for a body argument.
@inline _response_body(::Nothing) = EmptyBody()
@inline _response_body(body::String) = body
@inline _response_body(body::AbstractString) = String(body)
@inline _response_body(body::Vector{UInt8}) = body
@inline _response_body(body::AbstractVector{UInt8}) = Vector{UInt8}(body)
@inline _response_body(body::ResponseBody) = body
_response_body(body) = throw(ArgumentError(
    "a Nitro.Response body must be a String, a byte vector, `nothing` or a Nitro body; got a $(typeof(body))"))

@inline _body_length(::EmptyBody)::Int64 = Int64(0)
@inline _body_length(body::String)::Int64 = Int64(ncodeunits(body))
@inline _body_length(body::Vector{UInt8})::Int64 = Int64(length(body))
@inline _body_length(body::RangeBody)::Int64 = Int64(length(body.data))
@inline _body_length(::AbstractBody)::Int64 = Int64(-1)

_owned_trailers(::Nothing) = nothing
_owned_trailers(t) = (h = copy(mkheaders(t)); isempty(h) ? nothing : h)

# The default of the positional and the keyword `body`: neither given is no body.
struct _NoBody end
const _NO_BODY = _NoBody()

function Response(status::Integer, positional = _NO_BODY; body = _NO_BODY, headers = nothing,
                  reason::AbstractString = "", trailers = nothing, content_length::Integer = -1,
                  proto_major::Integer = 1, proto_minor::Integer = 1, close::Bool = false)
    if !(positional isa _NoBody) && !(body isa _NoBody)
        throw(ArgumentError("give a Response's body by position or as `body = …`, not both"))
    end
    body = positional isa _NoBody ? (body isa _NoBody ? nothing : body) : positional
    status < 0 && throw(ArgumentError("status must be >= 0"))
    content_length < -1 && throw(ArgumentError("content_length must be >= -1"))
    (0 <= proto_major <= typemax(UInt8)) || throw(ArgumentError("proto_major must fit in UInt8"))
    (0 <= proto_minor <= typemax(UInt8)) || throw(ArgumentError("proto_minor must fit in UInt8"))
    b = _response_body(body)
    n = content_length < 0 ? _body_length(b) : Int64(content_length)
    return Response(Int(status), String(reason), copy(mkheaders(headers)), _owned_trailers(trailers),
                    b, n, UInt8(proto_major), UInt8(proto_minor), close)
end

Response(status::Integer, headers, body) = Response(status, body; headers = headers)
# `Response(status, headers; body)`: a header list in second place, as HTTP.jl's constructor reads it.
Response(status::Integer, headers::Union{AbstractDict, Tuple, AbstractVector{<:Pair}, AbstractVector{<:Tuple}};
         body = nothing, kwargs...) = Response(status, body; headers = headers, kwargs...)
Response(body::AbstractString) = Response(200, body)
Response(body::AbstractVector{UInt8}) = Response(200, body)
Response() = Response(0)

# A response's headers can carry a cookie or a token, and its body the application's data: show the
# shape, never the values (the rule `App`'s and `CancelToken`'s `show` follow).
function Base.show(io::IO, r::Response)
    print(io, "Nitro.Response(", r.status, ", ", length(r.headers), " headers, ",
          nameof(typeof(r.body)), " body)")
end

# ── Requests ──────────────────────────────────────────────────────────────────────────────────

"""
    Nitro.Core.Messages.AbstractRequest

The supertype of `Nitro.Request`, its one concrete subtype, declared here so the modules that load
before `Types` can name a request (`Request` holds a `RequestState`, which `Types` defines).
Internal.
"""
abstract type AbstractRequest end

# `Request`, the concrete type, for the code before `Types` that has to name it rather than dispatch
# on it: a `hasmethod` check of a callable the application passed (`Util`'s guard factories). Defined
# in `Types` beside `Request`. Not for the request path.
function _request_type end

# ── Reading ───────────────────────────────────────────────────────────────────────────────────

# A request or a response: the verbs below read and write its `headers`.
const _Message = Union{AbstractRequest, Response}

@inline _entries(h::Headers)::Vector{Pair{String,String}} = h.entries

@inline _lower(b::UInt8)::UInt8 = (0x41 <= b <= 0x5a) ? b + 0x20 : b

# ASCII case-insensitive equality, byte by byte: what HTTP.jl's `_ascii_equal_fold` answers.
@inline function _eqfold(a::AbstractString, b::AbstractString)::Bool
    ncodeunits(a) == ncodeunits(b) || return false
    @inbounds for i in 1:ncodeunits(a)
        _lower(codeunit(a, i)) == _lower(codeunit(b, i)) || return false
    end
    return true
end

"""
    Nitro.header(m, key, default = "")

The first value of header `key` on a request, a response or a header list, or `default` when
there is none. `key` matches in any case. An empty value is returned as `""`, not as `default`.
"""
function header(h::Headers, key::AbstractString, default = "")
    for (name, value) in _entries(h)
        _eqfold(name, key) && return value
    end
    return default
end
header(m::_Message, key::AbstractString, default = "") = header(m.headers, key, default)

"""
    Nitro.headers(m, key) -> Vector{String}

Every value of header `key`, in order, or an empty vector when there is none.
"""
function headers(h::Headers, key::AbstractString)::Vector{String}
    out = String[]
    for (name, value) in _entries(h)
        _eqfold(name, key) && push!(out, value)
    end
    return out
end
headers(m::_Message, key::AbstractString)::Vector{String} = headers(m.headers, key)

"""
    Nitro.hasheader(m, key) -> Bool
    Nitro.hasheader(m, key, value) -> Bool

With two arguments: whether header `key` is present **and its first value is not empty**. With
three: whether any value of header `key` equals `value`, both compared in any case.
"""
hasheader(h::Headers, key::AbstractString)::Bool = header(h, key) != ""
function hasheader(h::Headers, key::AbstractString, value::AbstractString)::Bool
    for (name, current) in _entries(h)
        _eqfold(name, key) || continue
        _eqfold(current, value) && return true
    end
    return false
end
hasheader(m::_Message, key::AbstractString)::Bool = hasheader(m.headers, key)
hasheader(m::_Message, key::AbstractString, value::AbstractString)::Bool =
    hasheader(m.headers, key, value)

# SP and HTAB, HTTP's optional whitespace (RFC 9110 §5.6.3).
@inline _ows(b::UInt8)::Bool = b == 0x20 || b == 0x09

# Whether the comma-separated list `value` holds `token`, each item and the token trimmed of OWS
# and compared in any case. HTTP.jl's `_header_value_contains_token`.
function _contains_token(value::String, token::AbstractString)::Bool
    t = codeunits(token isa String ? token : String(token))
    tlo, thi = firstindex(t), lastindex(t)
    while tlo <= thi && _ows(t[tlo]); tlo += 1; end
    while thi >= tlo && _ows(t[thi]); thi -= 1; end
    thi >= tlo || return false
    v = codeunits(value)
    i, last = firstindex(v), lastindex(v)
    @inbounds while i <= last
        while i <= last && _ows(v[i]); i += 1; end
        lo = i
        while i <= last && v[i] != UInt8(','); i += 1; end
        hi = i - 1
        while hi >= lo && _ows(v[hi]); hi -= 1; end
        if hi >= lo && hi - lo == thi - tlo
            j = tlo
            same = true
            for k in lo:hi
                if _lower(v[k]) != _lower(t[j])
                    same = false
                    break
                end
                j += 1
            end
            same && return true
        end
        i += 1
    end
    return false
end

"""
    Nitro.headercontains(m, key, token) -> Bool

Whether a value of header `key`, read as a comma-separated list, holds `token`. The name and the
token match in any case. For list-valued headers such as `Connection` and `Transfer-Encoding`.
"""
function headercontains(h::Headers, key::AbstractString, token::AbstractString)::Bool
    for (name, value) in _entries(h)
        _eqfold(name, key) || continue
        _contains_token(value, token) && return true
    end
    return false
end
headercontains(m::_Message, key::AbstractString, token::AbstractString)::Bool =
    headercontains(m.headers, key, token)

# ── What a header can hold ────────────────────────────────────────────────────────────────────
# The verbs below store whatever they are given; the HTTP/1.1 writer (`_h1_build_head!`) is what
# refuses a name that is not a token. `ApiError(…; headers)` (#1096) asks here first, so a header the
# response could not carry fails where the error is thrown.

# RFC 9110 §5.6.2: a field name is a token. HTTP.jl's `_valid_header_field_name`.
function _valid_field_name(name::String)::Bool
    isempty(name) && return false
    for b in codeunits(name)
        (0x30 <= b <= 0x39 || 0x41 <= b <= 0x5a || 0x61 <= b <= 0x7a ||
         b == 0x21 || b == 0x23 || b == 0x24 || b == 0x25 || b == 0x26 || b == 0x27 ||
         b == 0x2a || b == 0x2b || b == 0x2d || b == 0x2e || b == 0x5e || b == 0x5f ||
         b == 0x60 || b == 0x7c || b == 0x7e) || return false
    end
    return true
end

# RFC 9110 §5.5: no control byte but HTAB. Stricter than the writer, which turns a CR or LF into a
# space: a value with one in it was never meant to be a header value.
_valid_field_value(value::String)::Bool =
    all(b -> b == 0x09 || (b >= 0x20 && b != 0x7f), codeunits(value))

# ── Writing ───────────────────────────────────────────────────────────────────────────────────

"""
    Nitro.setheader!(m, key => value) -> m
    Nitro.setheader!(m, key, value) -> m

Replaces every value of header `key` with `value`. The header keeps the position of its first
occurrence and takes the spelling of `key`; a new header goes at the end.

Never call it on a response an inner middleware returned: build a new one (nitro-core §4).
"""
function setheader!(h::Headers, p::Pair)
    item = _pair(p.first, p.second)
    key = item.first
    entries = _entries(h)
    first_idx = 0
    write_idx = 1
    @inbounds for read_idx in eachindex(entries)
        entry = entries[read_idx]
        if _eqfold(entry.first, key)
            if first_idx == 0
                first_idx = write_idx
                entries[write_idx] = item
                write_idx += 1
            end
            continue
        end
        write_idx != read_idx && (entries[write_idx] = entry)
        write_idx += 1
    end
    first_idx == 0 ? push!(entries, item) : resize!(entries, write_idx - 1)
    return h
end
setheader!(h::Headers, key::AbstractString, value::AbstractString) = setheader!(h, key => value)
setheader!(m::_Message, p::Pair) = (setheader!(m.headers, p); m)
setheader!(m::_Message, key::AbstractString, value::AbstractString) = setheader!(m, key => value)

"""
    Nitro.appendheader!(m, key => value) -> m
    Nitro.appendheader!(m, key, value) -> m

Adds a header value. When the last header has the same name, in any case, the value is joined
onto it instead: with `"; "` for `Cookie` (RFC 6265 §5.4) and with `","` for other names
(RFC 9110 §5.3). `Set-Cookie` values always stay separate headers.
"""
function appendheader!(h::Headers, p::Pair)
    item = _pair(p.first, p.second)
    entries = _entries(h)
    if !isempty(entries)
        last_header = entries[end]
        if !_eqfold(item.first, "Set-Cookie") && _eqfold(last_header.first, item.first)
            sep = _eqfold(item.first, "Cookie") ? "; " : ","
            entries[end] = last_header.first => string(last_header.second, sep, item.second)
            return h
        end
    end
    push!(entries, item)
    return h
end
appendheader!(h::Headers, key::AbstractString, value::AbstractString) = appendheader!(h, key => value)
appendheader!(m::_Message, p::Pair) = (appendheader!(m.headers, p); m)
appendheader!(m::_Message, key::AbstractString, value::AbstractString) = appendheader!(m, key => value)

# ── The lingering close ───────────────────────────────────────────────────────────────────────
# Here, not in `Constants` or beside the HTTP/1.1 loop, since #1079: the loop (`_h1_close_lingering!`,
# src/core/h1conn.jl, #1027) and a WebSocket the server closes (`_close_transport!`,
# src/websockets.jl) close the same way, and `WebSockets` loads before `Constants`. `Constants`
# imports the two bounds back, so `Constants.H1_LINGER_NS` & co. still name them.
#
# Before it closes a socket whose client may still be sending, the server half-closes (a FIN after
# what it wrote), then reads and discards what arrives until the client's own EOF, at most
# `H1_LINGER_BYTES` and for at most `H1_LINGER_NS`, whichever comes first, and only then closes. A
# socket closed with unread input makes the kernel answer with a reset (RFC 1122 §4.2.2.13), and a
# reset can make the client drop what it had received but not yet read: on Windows it does so at
# once (RFC 9112 §9.6). Go's `net/http` (`closeWriteAndWait`) and nginx (`lingering_close`) close
# the same way.
#
# Both bounds keep a client that never stops sending from holding the connection. The values are
# the ones the loop's refusals already drained with (HTTP.jl 2.16's `_drain_before_close!`: 500 ms,
# Go's `rstAvoidanceDelay` too, and 1 MiB), so no closing path that lingered before changes its
# bound. Not `serve` keywords: nobody has asked for one. `serve(shutdown_timeout = …)`'s force-close
# still ends a linger in progress.
const H1_LINGER_NS :: Int64 = 500_000_000
const H1_LINGER_BYTES :: Int = 1024 * 1024

# How a linger ended (`H1Conn.linger_end`, `WebSocket.linger_end`): not yet run, skipped (the peer
# had already ended its side, or the linger ran before), the client's EOF, the byte bound, the time
# bound, or a failure (a reset, a socket closed underneath).
const _LINGER_NONE = 0x00
const _LINGER_SKIPPED = 0x01
const _LINGER_EOF = 0x02
const _LINGER_BYTES = 0x03
const _LINGER_TIME = 0x04
const _LINGER_ERROR = 0x05

"""
    _linger_drain!(tcp, buf, drained, other_reader) -> (drained, ended)

The lingering close's socket half, shared by the HTTP/1.1 loop and the WebSocket close (#1027,
#1079): half-close `tcp`, arm a read deadline `H1_LINGER_NS` away, then read into `buf` and discard
until the client's EOF or `H1_LINGER_BYTES` (counting the `drained` bytes the caller already
discarded), and return the bytes discarded and how it ended (`_LINGER_*`). The caller closes the
socket after it: with nothing unread left, the kernel sends no reset.

`other_reader` is a task that may still be blocked in a read of `tcp` (a WebSocket's read task), or
`nothing`. Two readers must not share the socket, so the drain waits for that task first, within
the same deadline, which also ends the task's own read; if it has not ended by then the drain reads
nothing (`_LINGER_TIME`).

Every failure ends it quietly except an interrupt: a reset, the deadline, or a socket a forced close
closed underneath all mean the linger is over.
"""
function _linger_drain!(tcp::Reseau.TCP.Conn, buf::Vector{UInt8}, drained::Int,
                        other_reader::Union{Nothing, Task})::Tuple{Int, UInt8}
    ended = _LINGER_ERROR
    try
        closewrite(tcp)
        deadline = Int64(time_ns()) + H1_LINGER_NS
        Reseau.TCP.set_read_deadline!(tcp, deadline)
        if other_reader !== nothing && other_reader !== current_task() && !istaskdone(other_reader)
            # Bounded by the deadline just armed: polled, as a short wait during a close may be.
            left_s = max(0, deadline - Int64(time_ns())) / 1e9
            timedwait(() -> istaskdone(other_reader), left_s; pollint = 0.005)
            istaskdone(other_reader) || return (drained, _LINGER_TIME)
        end
        ended = _LINGER_BYTES
        while drained < H1_LINGER_BYTES
            n = readbytes!(tcp, buf, length(buf); all = false)
            if n == 0
                ended = _LINGER_EOF
                break
            end
            drained += n
        end
    catch err
        err isa InterruptException && rethrow()
        ended = err isa Reseau.IOPoll.DeadlineExceededError ? _LINGER_TIME : _LINGER_ERROR
    end
    return (drained, ended)
end

end # module Messages
