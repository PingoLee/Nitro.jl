# Included into `module Types` (src/types.jl), after `RouteResolution` and `RouteMiddleware`.
#
# One erasure point per route (#718). A route table holds chains and handlers of as many types
# as it has routes, so the call out of it cannot be resolved statically, and `juliac
# --trim=safe` rejects a call it cannot resolve. Tower/axum erase each route once, at the router
# (`BoxCloneService`); `RouteEndpoint` is that erasure here, for both halves of a route: the
# chain `compose` calls and the leaf the router terminal calls. docs/design/juliac-trim.md §3.2
# has the candidates that were measured and why this one was chosen.

"""
    RouteEndpoint(obj)

One route chain or one route handler, behind one concrete type (#718). Built once, at
registration, by `publish_route_middleware!` (the chain) and `registerhandler` (the leaf).

**Under the JIT it is a direct call**, `obj(req)`: the same one dynamic call per route that the
untyped table made before, and nothing more (docs/design/juliac-trim.md §4: the JIT build does not
pay for the trim).

**In a trimmed image it is a `ccall`**, which `juliac --trim=safe` accepts where it rejects the
dynamic call. Registration in a `--trim` build exports one thunk per chain type under a C symbol (`Base._ccallable`), roots it (`Base.Experimental.entrypoint`), and flips
[`_trimmed`](@ref) to `true`. The image keeps the symbol but not a pointer to it, so the first
call looks the pointer up with `dlsym` and keeps it. The two `Base` internals are pinned by
test/juliac_internals_contract_tests.jl.

A trimmed image serves only routes registered while it was built (at top level). Anything else is
an error there, never a silent dynamic call. Since #1049 step 5b there is one request type, so one
thunk per route type, where HTTP.jl's two request shapes (an empty body and a byte body) took two.
"""
mutable struct RouteEndpoint <: Function
    const obj :: Any
    const sym :: String                 # "" under the JIT: nothing was exported
    # A handler's endpoint with `format_response` folded in (`leaf_endpoint`); `nothing` for a
    # chain, which is never formatted.
    const formatted :: Union{Nothing, RouteEndpoint}
    @atomic fptr :: Ptr{Cvoid}          # looked up on first use, in a trimmed image only
end

"""
    _trimmed() -> Bool

`false`, unless a `--trim` build has registered a route or a route's lifecycle middleware: then it
is redefined to `true`, so
inference folds [`RouteEndpoint`](@ref)'s branch either way and each build compiles one of its
two calls. The JIT never sees the `ccall`; the verifier never sees the dynamic call. The startup
banner reads it too (`_with_stdout`, `_stdout_color` in src/core/lifecycle.jl), for the two calls a
trimmed build cannot make there, and so do `_trimmed_note` and `_trimmed_failure`,
the lines a trimmed build writes where a failure is logged (#846).
"""
_trimmed() = false

"""
    _trimmed_note(text::String) -> Union{Nothing, String}

In a trimmed image, write `text` as one line to `Core.stderr` and return it; elsewhere, return
`nothing` and write nothing. `text` is a fixed line of Nitro's own: it carries no value.

A trimmed executable prints no log record. Under `--trim`, JuliaC redefines
`Base.CoreLogging.current_logger_for_env` to return `nothing` once the app is loaded, so every
logging macro compiles to a no-op whatever logger is installed, and `Base.stderr` is the build
process's stream, never initialized (docs/design/juliac-trim.md §3.16). What reaches the terminal
there is what is written to `Core.stderr` directly. So a site that catches a failure and logs it
calls this, or `_trimmed_failure`, **beside** its `@error` or `@warn`, never instead of it:
under the JIT `_trimmed()` folds the call away and the record goes to the logger as before.
"""
function _trimmed_note(text::String)::Union{Nothing, String}
    _trimmed() || return nothing
    # One write, line and newline together: `println` makes two, and two threads failing at once
    # (the request path, #883) could interleave them.
    print(Core.stderr, string(text, '\n'))
    return text
end

"""
    _trimmed_failure(site::String, e) -> Union{Nothing, String}

In a trimmed image, write `Nitro: <site> failed: <type>` to `Core.stderr` and return it, where
`<type>` is the name of `e`'s type and nothing else; elsewhere, return `nothing`. See
`_trimmed_note` for why, and for where it is called.

The line is value-free whatever `e` is (#749, #750, #752): it names the type only, never a field
and never a message. Most of the failures it reports come out of a hook or a store, whose messages
can quote a value; even an `ArgumentError`'s text is left out, which `_value_free` would keep.
`site` is a fixed string at each caller.

A `TaskFailedException` is named by what failed the task, one level down: the serve task's
failure reaches its sites as one, and its own name would say only what the site already says. A
`LoggedException` is named by the type it stands for.
"""
function _trimmed_failure(site::String, @nospecialize(e))::Union{Nothing, String}
    _trimmed() || return nothing
    return _trimmed_note(string("Nitro: ", site, " failed: ", _failure_type(e)))
end

function _failure_type(@nospecialize(e))::Symbol
    e isa TaskFailedException && (e = e.task.exception)
    return e isa LoggedException ? e.type : nameof(typeof(e))
end

# ── The request path's line, once per (type, route) (#883) ──────────────────────────────────────
#
# The error boundary's failures are per request, so a bare `_trimmed_failure` there would write one
# line per request, and a client that can make a route fail could fill the terminal with them (the
# flood #18 removed from the `ValidationError` branch). The guard is a memo: each (type, route
# pattern) pair is written once per process, and after `_REQUEST_FAILURE_CAP` pairs one final line
# says the list stops there. No clock and no timer: nothing a trimmed image would have to resolve
# at run time, and nothing that runs when no request fails.

const _REQUEST_FAILURE_CAP = 256

const _REQUEST_FAILURES_FULL =
    "Nitro: further request-path failures are not listed (the line limit is reached)"

mutable struct RequestFailureMemo
    const seen :: Set{Tuple{Symbol,String}}
    const lock :: ReentrantLock
    full       :: Bool          # the final line was written
end

const REQUEST_FAILURES = RequestFailureMemo(Set{Tuple{Symbol,String}}(), ReentrantLock(), false)

# Emptied when the module loads. Under `juliac` a route's registration flips `_trimmed()` while
# the image is built, so a request that fails at build time (a top-level warm-up through
# `internalrequest`) records its pair, and the image would carry it: the same failure at run time
# would then write no line.
function _reset_request_failures!()
    memo = REQUEST_FAILURES
    lock(memo.lock)
    try
        empty!(memo.seen)
        memo.full = false
    finally
        unlock(memo.lock)
    end
    return nothing
end
__init__() = _reset_request_failures!()

"""
    _request_failure_line(site::String, kind::Symbol, route) -> Union{Nothing, String}

In a trimmed image, write `Nitro: <site>: <kind> on route <route>` (or `… with no route` when
`route` is `nothing`) to `Core.stderr` the first time the pair `(kind, route)` is seen, and return
the line; return `nothing` for a pair already written, and everywhere under the JIT (#883).

The pairs are kept in one process-wide set. Once it holds `_REQUEST_FAILURE_CAP` (256) pairs, the
next new pair writes `_REQUEST_FAILURES_FULL` instead, once, and nothing is written after it.

Called from the request path's error boundary, beside each site's `@error`, never instead of it
(see `_trimmed_note`). What the line carries is fixed by its callers: `site` is a literal, `kind`
is a type name (`_failure_type`) or a literal `Symbol`, and `route` is the route's registered
pattern as the router stores it (`/items/{id}` for `path("/items/<int:id>")`) or `nothing`. Never
the request's target, method, headers, body, or an exception's message or backtrace.
"""
function _request_failure_line(site::String, kind::Symbol,
                               route::Union{Nothing,String})::Union{Nothing,String}
    _trimmed() || return nothing
    memo = REQUEST_FAILURES
    key = (kind, route === nothing ? "" : route)    # a registered pattern is never ""
    write = 0                                        # 1: the pair's line; 2: the final line
    # Decided under the lock, written outside it. An explicit lock/unlock rather than `lock(f, l)`:
    # no closure on the path, and none of the `lock(f, l)` forms a trimmed build reports (#861).
    lock(memo.lock)
    try
        if !(key in memo.seen)
            if length(memo.seen) < _REQUEST_FAILURE_CAP
                push!(memo.seen, key)
                write = 1
            elseif !memo.full
                memo.full = true
                write = 2
            end
        end
    finally
        unlock(memo.lock)
    end
    write == 0 && return nothing
    write == 2 && return _trimmed_note(_REQUEST_FAILURES_FULL)
    line = route === nothing ? string("Nitro: ", site, ": ", kind, " with no route") :
                               string("Nitro: ", site, ": ", kind, " on route ", route)
    return _trimmed_note(line)
end

"""
    _trimmed_request_failure(site::String, e, req) -> Union{Nothing, String}

`_request_failure_line` for a failure `e` on request `req`: `e` is named by
`_failure_type`, and the route by `_failure_route(req)`. In a trimmed image only; under the JIT it
returns `nothing` before it reads either.

Declared in `Util` (src/utilities/misc.jl), where `handlerequest` calls it: `Util` is included
before `Types`, and the body needs `_trimmed()`, which is defined here.
"""
function Util._trimmed_request_failure(site::String, @nospecialize(e),
                                       req::Union{Nothing,Request})::Union{Nothing,String}
    _trimmed() || return nothing
    return _request_failure_line(site, _failure_type(e), _failure_route(req))
end

# The registered pattern of the route `req` was matched to, or `nothing`. Both places it is read
# from are written by Nitro, never from the request: `:route` is what the router terminal stores
# before the leaf runs (`_route_call`, `_dispatch_resolved`; the router's `leaf.path`), and the
# stash is what `compose` writes before a route's middleware chain runs, so a route middleware
# that throws still names its route. Neither exists for a request that missed every route or
# failed in global middleware before `compose`.
function _failure_route(req::Union{Nothing,Request})::Union{Nothing,String}
    req === nothing && return nothing
    st = _state(req)
    route = st.route
    route === nothing || return route
    res = st.route_resolution
    return res === nothing ? nothing : res.route
end

"""
    _failure_request(req) -> (; method, route)

What the error boundary's `ERROR: ` record says about the request that failed (#1100). `route` is
`_failure_route(req)`: the registered pattern, or `nothing` when no route matched or a global
middleware threw before routing. `method` is `req`'s when it is a standard HTTP method and
`"other"` when it is not, because the method is a token the client chooses, of any length the head
allows. Both are `nothing` without a request.
"""
function Util._failure_request(req::Union{Nothing,Request})
    req === nothing && return (; method = nothing, route = nothing)
    method = req.method in Constants.HTTP_METHODS ? req.method : "other"
    return (; method, route = _failure_route(req))
end

# The exported entry for chain type `C` and request type `R` (`Request`, the one there is). `@ccallable` wants C argument types,
# so it takes three object pointers (the endpoint, the request, an output cell) and returns nothing.
struct EndpointThunk{C,R} end

# What the thunk hands back instead of a result when the call threw. An exception never unwinds
# through the `@ccallable` frame: it is caught on the far side and thrown again on this one, as
# itself, so `handlerequest` maps it exactly as it maps one from a direct call. Only its backtrace
# starts at the rethrow.
struct EndpointFailure
    err :: Any
end

function _endpoint_thunk(::Type{C}, ::Type{R}, ep::Ptr{Cvoid}, req::Ptr{Cvoid},
                         out::Ptr{Cvoid}) where {C,R}
    e = unsafe_pointer_to_objref(ep)::RouteEndpoint
    cell = unsafe_pointer_to_objref(out)::Base.RefValue{Any}
    cell[] = try
        (e.obj::C)(unsafe_pointer_to_objref(req)::R)
    catch err
        EndpointFailure(err)
    end
    return nothing
end

(::EndpointThunk{C,R})(ep::Ptr{Cvoid}, req::Ptr{Cvoid}, out::Ptr{Cvoid}) where {C,R} =
    _endpoint_thunk(C, R, ep, req, out)

# Chain or handler type => the stem of its exported symbols. `--trim` builds only.
const ENDPOINT_EXPORTS = IdDict{Any,String}()
# The same for a route-owned `LifecycleMiddleware` type (#719, `route_lifecycle_entry` below).
const LIFECYCLE_EXPORTS = IdDict{Any,String}()
# The same for an `App(error_response = …)` renderer's type (#1096, `ErrorRenderer` below).
const RENDERER_EXPORTS = IdDict{Any,String}()
const ENDPOINT_EXPORTS_LOCK = ReentrantLock()     # guards the three tables

# The first export of any kind redefines `_trimmed()`. Called under `ENDPOINT_EXPORTS_LOCK`.
_flip_trimmed!() = isempty(ENDPOINT_EXPORTS) && isempty(LIFECYCLE_EXPORTS) && isempty(RENDERER_EXPORTS) &&
    Core.eval(@__MODULE__, :(_trimmed() = true))

function _export_thunk(::Type{C}, ::Type{R}, sym::String) where {C,R}
    # `jl_extern_c` finds the method by its EXACT signature, not by dispatch, so the concrete
    # method has to exist; the `where {C,R}` one above does not count.
    Core.eval(@__MODULE__, :((::EndpointThunk{$C,$R})(ep::Ptr{Cvoid}, req::Ptr{Cvoid}, out::Ptr{Cvoid}) =
                                 _endpoint_thunk($C, $R, ep, req, out)))
    Base.Experimental.entrypoint(EndpointThunk{C,R}(), (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}))
    Base._ccallable(sym, Cvoid, Tuple{EndpointThunk{C,R}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}})
    return nothing
end

# The symbol stem for `C`, exporting it on first sight. Only a `--trim` build exports: that is
# the build that runs this file's registration at build time and keeps only what it roots.
#
# The export is behind an inference barrier (#726). The `trim` test is a run-time read, so
# inference cannot fold the export away: every handler and chain type inferred the lock closure,
# the `get!` and both `_export_thunk`s for itself, about 50 ms per route under the JIT, which
# never runs them. `@nospecialize` alone does not stop it, because `C` arrives as a constant and
# inference propagates it. Behind the barrier `_export_endpoint` is inferred once, for `Type`. The
# `--trim` build that runs it runs it while it builds, where the dynamic call is fine.
function _endpoint_symbol(@nospecialize(C::Type))::String
    Base.JLOptions().trim == 0 && return ""
    return _export_endpoint(Base.inferencebarrier(C)::Type)
end

@noinline function _export_endpoint(@nospecialize(C::Type))::String
    return lock(ENDPOINT_EXPORTS_LOCK) do
        get!(ENDPOINT_EXPORTS, C) do
            _flip_trimmed!()
            sym = string("nitro_route_endpoint_", length(ENDPOINT_EXPORTS) + 1)
            _export_thunk(C, Request, sym)
            sym
        end
    end
end

# Neither this nor `leaf_endpoint` specializes on the handler or chain it wraps (#726): a route's
# closure type is deep, and inferring even these few lines for it took several milliseconds per
# route. The one call that does need the type, `FormattedLeaf(obj)`, dispatches on it at run time.
function RouteEndpoint(@nospecialize(obj))
    obj isa RouteEndpoint && return obj
    return RouteEndpoint(obj, _endpoint_symbol(typeof(obj)), nothing, C_NULL)
end

"""
    FormattedLeaf(handler)

A route handler with the serializer's `format_response` applied to what it returns. Behind its own
[`RouteEndpoint`](@ref), the handler's return type is concrete where `format_response` is called,
so the call resolves per route instead of on an `Any` in the serializer.
"""
struct FormattedLeaf{C} <: Function
    handler :: C
end

(f::FormattedLeaf)(req::Request) = format_response(f.handler(req))

"""
    leaf_endpoint(handler) -> RouteEndpoint

The endpoint `registerhandler` puts on the router for `handler`: the handler itself, called as is
for `serialize = false`, and in `formatted` the same handler through [`FormattedLeaf`](@ref), which
the serializer calls instead ([`call_formatted`](@ref)). A trimmed image exports a thunk for each.
"""
function leaf_endpoint(@nospecialize(obj))
    obj isa RouteEndpoint && return obj
    return RouteEndpoint(obj, _endpoint_symbol(typeof(obj)), RouteEndpoint(FormattedLeaf(obj)), C_NULL)
end

function (e::RouteEndpoint)(req::Request)
    _trimmed() || return e.obj(req)
    return _call_exported(e, req)
end

"""
    call_formatted(e, req) -> Response

The leaf call when the pipeline serializes: the handler and `format_response` in one call, through
`e.formatted`. Under the JIT that is one dynamic call per request where the serializer made two
(the handler, then `format_response` on its `Any` result); in a trimmed image it is a `ccall`.
"""
function call_formatted(e::RouteEndpoint, req::Request)
    f = e.formatted
    f === nothing || return f(req)::Response
    return _format_unregistered(e, req)
end

# A leaf endpoint built without its formatted half: `RouteEndpoint(f)` rather than
# `leaf_endpoint(f)`, as a test driving the terminal builds one. The JIT formats its result here,
# as the serializer did. A trimmed image refuses it: that call is the dynamic one
# `FormattedLeaf` exists to remove, and `_trimmed()` folds this branch away there.
@noinline function _format_unregistered(e::RouteEndpoint, req::Request)
    _trimmed() && throw(ArgumentError("Nitro: a route handler endpoint has no formatted call; register routes with path()"))
    return format_response(e(req))::Response
end

# The same call, for `compose`'s chain. A second method rather than the call above so the JIT's
# dynamic call has a site of its own, as the chain and the leaf had before #718: one shared site,
# alternating between a route's chain type and its handler type on every request, measured slower.
function call_chain(e::RouteEndpoint, req::Request)
    _trimmed() || return e.obj(req)
    return _call_exported(e, req)
end

_call_exported(e::RouteEndpoint, req::Request) = _ccall_endpoint(e, req, _endpoint_fptr!(e))

# An exported symbol of the executable `juliac` built, or `C_NULL`. Through Julia's `jl_dlsym`
# (`Libdl.dlsym_e`) on the executable's own handle, not libc's `dlsym`: Windows has none, and
# `RTLD_DEFAULT` is not `C_NULL` everywhere.
_image_symbol(name::String)::Ptr{Cvoid} =
    Base.Libc.Libdl.dlsym_e(unsafe_load(cglobal(:jl_exe_handle, Ptr{Cvoid})), name)

function _endpoint_fptr!(e::RouteEndpoint)::Ptr{Cvoid}
    p = @atomic :acquire e.fptr
    p == C_NULL || return p
    p = _image_symbol(e.sym)
    p == C_NULL && throw(ErrorException(
        "Nitro: no code for route endpoint `$(e.sym)` in this process. In a trimmed image, register " *
        "routes at top level; a request served while the image is being built cannot reach one"))
    # Racing first calls look up the same symbol, so whichever store lands is the right one.
    @atomic :release e.fptr = p
    return p
end

function _ccall_endpoint(e::RouteEndpoint, req::Request, p::Ptr{Cvoid})
    out = Ref{Any}()
    ccall(p, Cvoid, (Any, Any, Any), e, req, out)    # `Any` arguments are rooted for the call
    result = out[]
    result isa EndpointFailure && throw(result.err)
    return result
end

"""
    RouteNext(router)

The innermost layer of every route chain (#718). A chain is built once, at registration, so it
cannot close over the handler of a pipeline that does not exist yet. It reaches that handler,
which has one concrete type ([`PipelineHandler`](@ref)) whatever the pipeline's settings, through
the [`RouteResolution`](@ref) `compose` writes on the request before it calls the chain.

`router` is the registering app's. A stash another app's pipeline wrote on the same request object
(an `internalrequest(other_app, req)` from inside this chain) is refused rather than followed: it
would continue into that app's pipeline, whose terminal accepts its own stash, and serve that app's
leaf under this chain's guards. The same check `_dispatch_resolved` makes with its `router`.
"""
struct RouteNext <: Function
    router :: NitroRouter
end

function (n::RouteNext)(req::Request)
    res = _state(req).route_resolution
    res !== nothing && res.router === n.router && res.pipeline.has_next &&
        return res.pipeline.next(req)
    throw(ArgumentError("Nitro: a route middleware chain was continued outside its own app's pipeline"))
end

"""
    RouteChainRecord(entry, endpoint)

A route's chain as registration built it, with the `custommiddleware` entry it was built from.
`compose` serves `endpoint` only to a request whose snapshot holds that very `entry`, so a chain
and the middleware it was folded from never disagree (#718). See `publish_route_middleware!`.
"""
struct RouteChainRecord
    entry    :: RouteMiddleware
    endpoint :: RouteEndpoint
end

# ── The response's body (docs/design/juliac-trim.md §3.7) ───────────────────────────────────────
#
# `Response` is one concrete type since #1049 step 5b, so a response that leaves a route chain is
# concrete, and a layer that rebuilds it (`add_response_headers`) makes a static call. Its `body` is
# `Messages.Body`, a closed `Union` of seven members, past the four inference splits: code that
# reads the body and dispatches on it goes through `with_body`, the closed set of `isa`s over those
# members, so each branch is a static call. (HTTP.jl's `Response{B}` was a `UnionAll` over its body,
# and `with_response` was the same chain over the response's type.)

# The names the write path and the tests use for three members of `ResponseBody`.
# A streamed file over `open(path)`: `Res.file(req, path; stream = true)` and a mount's files over
# its threshold, Nitro's own body since #1021 step 4 (`Res._servecontent` builds it since #1049
# step 3).
const StreamedFileBody = SeekableFileBody{IOStream}
# `Res.stream`'s body (#1021 step 6).
const StreamBody = Messages.ByteStream
# `Res.sse`'s body, Nitro's own since #1049 step 4 (HTTP.jl's `SSEStream` until then).
const SSEBody = Messages.SSEStream

"""
    with_body(f, resp::Response, args...)

`f(resp.body, resp, args...)`, with the body at its concrete type: `String`, `Vector{UInt8}`,
`EmptyBody`, `RangeBody`, a streamed file (`SeekableFileBody{IOStream}`), a `Res.stream` body
(`Res.ByteStream`) or a `Res.sse` body (`Res.SSEStream`), the seven members of `Messages.ResponseBody`.
The test is a closed set of `isa`s, so each branch is a static call. `ResponseBody` is closed, so there is no
other body: a member added there without a branch here fails test/response_type_tests.jl.
"""
# `Vararg{Any,N}`, not a bare `args...`: Julia does not specialize a vararg tail it only passes on,
# and the splat into `f` is then a dynamic `_apply_iterate`.
function with_body(f::F, resp::Response, args::Vararg{Any,N}) where {F,N}
    body = resp.body
    body isa String && return f(body, resp, args...)
    body isa Vector{UInt8} && return f(body, resp, args...)
    body isa EmptyBody && return f(body, resp, args...)
    body isa RangeBody && return f(body, resp, args...)
    body isa StreamedFileBody && return f(body, resp, args...)
    body isa SSEBody && return f(body, resp, args...)
    body isa StreamBody && return f(body, resp, args...)
    # Unreachable: `ResponseBody` has no other member. Kept so the chain stays exhaustive by test, not by
    # assumption (test/response_type_tests.jl compares the branches with `ResponseBody`'s members).
    throw(ArgumentError("Nitro: a response body outside Messages.ResponseBody"))
end

# ── Lifecycle hooks (#719; docs/design/juliac-trim.md §3.4) ─────────────────────────────────────
#
# The registry holds lifecycle middleware of as many types as an app installs, so the call from
# `startserver`/`terminate` into each one's `startup`/`shutdown`/`stopped` cannot be resolved
# statically.
# `LifecycleEntry` is that call's erasure point, as `RouteEndpoint` is a route's. The two halves of
# the registry are registered at different times, so each gets the pointer it can get then:
# route-owned entries at top level, which under `juliac` is build time, through an exported thunk;
# serve-owned ones in `serve`, inside `main`, through a static `@cfunction` taken where the
# middleware's type is concrete, as `ServerHandle` takes the server's (src/context.jl).

"""
    LifecycleEntry

One registered [`LifecycleMiddleware`](@ref), behind one concrete type, for
`Service.route_lifecycle` and `Service.serve_lifecycle` (#719). `mw` is the object itself, which
dedup and promotion compare by `===`; [`startup`](@ref), [`shutdown`](@ref) and [`stopped`](@ref)
on the entry run that object's hooks.

**Under the JIT it is a direct call**, `startup(e.mw)`: one dynamic call per hook per server, as
before. **In a trimmed image it is a `ccall`**: through the thunk a `--trim` build exported for a
route-owned entry ([`route_lifecycle_entry`](@ref)), or through the `@cfunction` `serve` took for
a serve-owned one ([`serve_lifecycle_entry`](@ref)). An entry with neither has no code to call,
and running it is an error.

Running an entry returns `nothing`, the hook's deferred `InterruptException`, or an
`EndpointFailure` when Nitro's own hook runner failed past the catch around the hook (#892). The
broadcast keeps the first such failure, runs the rest of the lifecycle, and raises it then.
"""
mutable struct LifecycleEntry
    const mw   :: LifecycleMiddleware
    const sym  :: String        # an exported thunk's symbol: route-owned, `--trim` build; else ""
    const shim :: Ptr{Cvoid}    # a static `@cfunction`: serve-owned, trimmed image; else `C_NULL`
    @atomic thunk :: Ptr{Cvoid} # `sym`, looked up on first use
end

# The hook a foreign call asks for, as the `Cint` both kinds of pointer carry. `0`/`1` keep the
# meaning of the `up` flag this replaced; `2` is the post-drain hook (#161).
const _PHASE_SHUTDOWN = Cint(0)
const _PHASE_STARTUP  = Cint(1)
const _PHASE_STOPPED  = Cint(2)

# What both kinds of pointer call: the hook, at `L`. `startup`/`shutdown`/`stopped` already catch
# what a hook throws; this catch is for anything else, which must not unwind through the foreign
# frame (`EndpointFailure`, above).
function _lifecycle_call(lf::L, phase::Cint)::Any where {L<:LifecycleMiddleware}
    try
        return _lifecycle_direct(lf, phase)
    catch err
        return EndpointFailure(err)
    end
end

# The exported entry for a route-owned type `L`, in `RouteEndpoint`'s calling convention.
struct LifecycleThunk{L} end

function _lifecycle_thunk(::Type{L}, lf::Ptr{Cvoid}, phase::Cint, out::Ptr{Cvoid}) where {L}
    cell = unsafe_pointer_to_objref(out)::Base.RefValue{Any}
    cell[] = _lifecycle_call(unsafe_pointer_to_objref(lf)::L, phase)
    return nothing
end

function _export_lifecycle_thunk(::Type{L}, sym::String) where {L}
    # The exact signature, for `jl_extern_c` (see `_export_thunk`).
    Core.eval(@__MODULE__, :((::LifecycleThunk{$L})(lf::Ptr{Cvoid}, phase::Cint, out::Ptr{Cvoid}) =
                                 _lifecycle_thunk($L, lf, phase, out)))
    Base.Experimental.entrypoint(LifecycleThunk{L}(), (Ptr{Cvoid}, Cint, Ptr{Cvoid}))
    Base._ccallable(sym, Cvoid, Tuple{LifecycleThunk{L}, Ptr{Cvoid}, Cint, Ptr{Cvoid}})
    return nothing
end

"""
    route_lifecycle_entry(mw::LifecycleMiddleware) -> LifecycleEntry

The entry `register_route_lifecycle!` (src/routerhof.jl) records. In a `--trim` build, where routes
register while the image is built, it exports a thunk for `mw`'s type on first sight, as
`RouteEndpoint` does for a chain; otherwise it has no pointer.
"""
function route_lifecycle_entry(mw::LifecycleMiddleware)
    Base.JLOptions().trim == 0 && return LifecycleEntry(mw, "", C_NULL, C_NULL)
    return LifecycleEntry(mw, _lifecycle_symbol(Base.inferencebarrier(typeof(mw))::Type), C_NULL, C_NULL)
end

# Behind an inference barrier for the reason `_endpoint_symbol`'s export is (#726).
@noinline function _lifecycle_symbol(@nospecialize(L::Type))::String
    return lock(ENDPOINT_EXPORTS_LOCK) do
        get!(LIFECYCLE_EXPORTS, L) do
            _flip_trimmed!()
            # Not `sym`: assigning the outer name inside these closures would box it (#364).
            stem = string("nitro_lifecycle_", length(LIFECYCLE_EXPORTS) + 1)
            _export_lifecycle_thunk(L, stem)
            stem
        end
    end
end

"""
    serve_lifecycle_entry(mw::LifecycleMiddleware) -> LifecycleEntry

The entry `register_serve_lifecycle!` records for a `serve(middleware = (…))` member, where `mw`'s
type is concrete. In a trimmed image it takes a static `@cfunction` pointer to the hooks at that
type, made at run time and never stored in an image (`ServerHandle`, src/context.jl).
"""
function serve_lifecycle_entry(mw::L) where {L<:LifecycleMiddleware}
    _trimmed() || return LifecycleEntry(mw, "", C_NULL, C_NULL)
    return LifecycleEntry(mw, "", @cfunction(_lifecycle_call, Any, (Ref{L}, Cint)), C_NULL)
end

function _lifecycle_fptr!(e::LifecycleEntry)::Ptr{Cvoid}
    p = @atomic :acquire e.thunk
    p == C_NULL || return p
    p = isempty(e.sym) ? C_NULL : _image_symbol(e.sym)
    p == C_NULL && throw(ErrorException(
        "Nitro: no code for this lifecycle middleware's hooks in this process. In a trimmed image, " *
        "register route middleware at top level and pass `serve(middleware = (…))` as a Tuple"))
    @atomic :release e.thunk = p      # racing first calls look up the same symbol
    return p
end

# Run one entry's hook for `phase`. A failure that escapes Nitro's own hook runner
# (`startup`/`shutdown`/`stopped` on the middleware) is RETURNED as an `EndpointFailure`, not
# thrown, in both builds (#892). The runners catch whatever a hook throws, so this is a bug in
# Nitro (in a trimmed build, a miss inside the runner's own catch, #846). Throwing it here used to
# abort the broadcast: every later hook was skipped, a pool-closing `on_stopped` among them. The
# broadcast now keeps the first failure, runs the rest of the lifecycle, and throws it at the end
# (`_raise_runner_failure`, src/core/lifecycle.jl), so `serve` or `terminate` still raises it, as
# itself.
#
# Each failure is reported here, where it happens, so one after the first is not lost. Under the
# JIT that is an `@error` with the runner's own backtrace, which the later raise no longer
# carries. A trimmed build writes no log record, so it writes a line instead (#883): the phase
# and the exception's type, one per entry and phase, a count the app's own registrations bound,
# so it needs no memo. There the failure comes back from `_lifecycle_call`, the far side of the
# `ccall`.
#
# An interrupt is not a failure. It is thrown again here, as itself, as it always was: the
# broadcast's caller defers it (#185), and `handlerequest` reports none either.
function _run_lifecycle(e::LifecycleEntry, phase::Cint)::Union{Nothing,InterruptException,EndpointFailure}
    if !_trimmed()
        try
            return _lifecycle_direct(e.mw, phase)::Union{Nothing,InterruptException}
        catch err
            err isa InterruptException && rethrow()
            @error string("Nitro: ", _runner_site(phase), " failed") exception=(loggable(err), catch_backtrace())
            return EndpointFailure(err)
        end
    end
    result = if e.shim != C_NULL
        ccall(e.shim, Any, (Any, Cint), e.mw, phase)
    else
        out = Ref{Any}()
        ccall(_lifecycle_fptr!(e), Cvoid, (Any, Cint, Any), e.mw, phase, out)
        out[]
    end
    if result isa EndpointFailure
        result.err isa InterruptException && throw(result.err)
        _trimmed_failure(_runner_site(phase), result.err)
        return result
    end
    return result::Union{Nothing,InterruptException}
end

_runner_site(phase::Cint)::String =
    phase == _PHASE_STARTUP ? "the on_startup hook runner" :
    phase == _PHASE_STOPPED ? "the on_stopped hook runner" : "the on_shutdown hook runner"

# The hook runner for a phase, called directly: the JIT's path, and the far side of a trimmed
# build's foreign call.
_lifecycle_direct(mw::LifecycleMiddleware, phase::Cint) =
    phase == _PHASE_STARTUP ? startup(mw) :
    phase == _PHASE_STOPPED ? stopped(mw) : shutdown(mw)

startup(e::LifecycleEntry) = _run_lifecycle(e, _PHASE_STARTUP)
shutdown(e::LifecycleEntry) = _run_lifecycle(e, _PHASE_SHUTDOWN)
stopped(e::LifecycleEntry) = _run_lifecycle(e, _PHASE_STOPPED)

# ── The app's error renderer (#1096) ────────────────────────────────────────────────────────────

"""
    ErrorRenderer(f)

`App(error_response = f)` behind one concrete type, as `RouteEndpoint` puts a handler: the app is
one type whatever its renderer is, so the call out of the error boundary cannot be resolved
statically. Under the JIT it is a direct call, `f(req, info)`. In a trimmed image it is a `ccall`
to a thunk exported when the `App` was built, which has to be at top level there.
"""
mutable struct ErrorRenderer
    const f   :: Function
    const sym :: String                 # "" under the JIT: nothing was exported
    @atomic fptr :: Ptr{Cvoid}          # looked up on first use, in a trimmed image only
end

# The function can close over anything, a secret included; print its type's name only.
Base.show(io::IO, r::ErrorRenderer) = print(io, "ErrorRenderer(", nameof(typeof(r.f)), ")")

ErrorRenderer(@nospecialize(f::Function)) = ErrorRenderer(f, _renderer_symbol(typeof(f)), C_NULL)

# The exported entry for renderer type `F`, in `RouteEndpoint`'s calling convention. `out` brings the
# `ErrorInfo` in and takes the result back: a third object pointer is all the convention has.
struct RendererThunk{F} end

function _renderer_thunk(::Type{F}, r::Ptr{Cvoid}, req::Ptr{Cvoid}, out::Ptr{Cvoid}) where {F}
    renderer = unsafe_pointer_to_objref(r)::ErrorRenderer
    cell = unsafe_pointer_to_objref(out)::Base.RefValue{Any}
    info = cell[]::ErrorInfo
    cell[] = try
        (renderer.f::F)(unsafe_pointer_to_objref(req)::Request, info)
    catch err
        EndpointFailure(err)
    end
    return nothing
end

function _export_renderer_thunk(::Type{F}, sym::String) where {F}
    # The exact signature, for `jl_extern_c` (see `_export_thunk`).
    Core.eval(@__MODULE__, :((::RendererThunk{$F})(r::Ptr{Cvoid}, req::Ptr{Cvoid}, out::Ptr{Cvoid}) =
                                 _renderer_thunk($F, r, req, out)))
    Base.Experimental.entrypoint(RendererThunk{F}(), (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}))
    Base._ccallable(sym, Cvoid, Tuple{RendererThunk{F}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}})
    return nothing
end

# Behind an inference barrier for the reason `_endpoint_symbol`'s export is (#726).
function _renderer_symbol(@nospecialize(F::Type))::String
    Base.JLOptions().trim == 0 && return ""
    return _export_renderer(Base.inferencebarrier(F)::Type)
end

@noinline function _export_renderer(@nospecialize(F::Type))::String
    return lock(ENDPOINT_EXPORTS_LOCK) do
        get!(RENDERER_EXPORTS, F) do
            _flip_trimmed!()
            stem = string("nitro_error_renderer_", length(RENDERER_EXPORTS) + 1)
            _export_renderer_thunk(F, stem)
            stem
        end
    end
end

function _renderer_fptr!(r::ErrorRenderer)::Ptr{Cvoid}
    p = @atomic :acquire r.fptr
    p == C_NULL || return p
    p = isempty(r.sym) ? C_NULL : _image_symbol(r.sym)
    p == C_NULL && throw(ErrorException(
        "Nitro: no code for this app's error_response in this process. In a trimmed image, " *
        "build the App at top level"))
    @atomic :release r.fptr = p      # racing first calls look up the same symbol
    return p
end

function call_error_renderer(r::ErrorRenderer, req::Request, info::ErrorInfo)
    _trimmed() || return r.f(req, info)
    out = Ref{Any}(info)
    ccall(_renderer_fptr!(r), Cvoid, (Any, Any, Any), r, req, out)    # `Any` arguments are rooted for the call
    result = out[]
    result isa EndpointFailure && throw(result.err)
    return result
end
