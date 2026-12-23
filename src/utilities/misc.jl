import URIs
using JSON
using Dates

using ..Errors: BodyReadError, body_read_status, ValidationError, UnsupportedMediaTypeError, AuthorizationError, WorkerUnavailableError,
    WorkerCapacityError, RefreshTokenError, ApiError, ErrorInfo, is_unrecoverable, loggable
using ..Constants: request_scope
using ..Messages: hasheader, setheader!, _eqfold
using .BodyParsers: _parse_json_bounded

export recursive_merge, parseparam, parsebody, parseparam_checked,
    handlerequest,
    format_response, header_name_isequal,
    join_url_path,
    own_response_headers, add_response_headers

### Request helper functions ###

# The line a trimmed build writes for `handlerequest`'s `ERROR:` branch, once per (type, route)
# (#883). Declared here and defined in src/routeendpoint.jl, beside `_trimmed_failure`: its body
# reads `_trimmed()`, which lives in `Types`, and `Types` is included after this module. A forward
# declaration, as src/core.jl's accessor stubs are.
function _trimmed_request_failure end

# `(; method, route)` for the error record of a failed request (#1100); in src/routeendpoint.jl too.
function _failure_request end


# What the boundary answers for the exception it caught, by a closed set of `isa` tests over the types
# that have an answer of their own. The caught value is `Any`, so a method per type was a runtime
# dispatch on every caught exception, and a call `juliac --trim` cannot resolve
# (docs/design/juliac-trim.md §3.2). Everything else is the generic 500. A branch added here gets its
# kind in `Errors.ERROR_KINDS` and its row in `ErrorInfo`'s docstring.
#
# The result is all that leaves the `catch` (#1096): an application's renderer reads it, so only the
# two messages written to be read carry over (see `ErrorInfo`).
function _error_info(@nospecialize(error))::ErrorInfo
    error isa ApiError && return ErrorInfo(error.status, :api_error, error.message, error.payload)
    error isa ValidationError && return ErrorInfo(400, :validation, error.msg, nothing)
    error isa UnsupportedMediaTypeError && return ErrorInfo(415, :unsupported_media_type, "", nothing)
    # A refusal, not a fault (#323). It used to be the generic 500 plus an `@error` with a full
    # backtrace, so every probe of someone else's task wrote a stack trace (the #18 log-flood
    # class) while a missing task answered 404 -- the difference was the oracle.
    error isa AuthorizationError && return ErrorInfo(403, :authorization, "", nothing)
    # A refused refresh token (#231) is a refused CREDENTIAL, so 401 by the auth contract -- the
    # status `BearerAuth` gives an expired token -- not the 403 a guard gives an
    # authorized-but-denied caller. One answer for every reason: which reason it was is the app's to
    # reveal or not, by catching the error itself.
    error isa RefreshTokenError && return ErrorInfo(401, :refresh_token, "", nothing)
    # The App a worker call named has no runtime installed (#322). It used to fall back to the
    # process-wide runtime, which carries none of the app's policy; now it is refused, and "the
    # service this route needs is not up" is a 503, not a 500.
    error isa WorkerUnavailableError && return ErrorInfo(503, :worker_unavailable, "", nothing)
    # A worker limit (#324). The runtime's concurrency cap and a full queue are the SERVER's
    # capacity, so 503; a per-owner quota is THIS caller's, so 429. A full queue used to block the
    # handler in `put!` indefinitely instead.
    error isa WorkerCapacityError &&
        return ErrorInfo(error.kind === :owner ? 429 : 503, :worker_capacity, "", nothing)
    # A streamed body (#1026) that could not be read: the client's doing in every case.
    error isa BodyReadError && return ErrorInfo(body_read_status(error), error.kind, "", nothing)
    return ErrorInfo(500, :internal, "", nothing)
end

# Nitro's own body for each error: fixed per status, and an `ApiError`'s as its docstring says.
function handle_error(info::ErrorInfo)::Response
    if info.kind === :api_error
        payload = info.payload
        payload === nothing && return Res.json("message" => info.message, status = info.status)
        return Res._new_response(info.status, Res._builder_headers(
            "Content-Type" => "application/json; charset=utf-8", Res.NO_HEADERS), payload)
    end
    return Res.json("message" => _fixed_error_text(info.status), status = info.status)
end

_fixed_error_text(status::Int)::String =
    status == 400 ? "400: Bad Request" :
    status == 401 ? "401: Unauthorized" :
    status == 403 ? "403: Forbidden" :
    status == 408 ? "408: Request Timeout" :
    status == 413 ? "413: Content Too Large" :
    status == 415 ? "415: Unsupported Media Type" :
    status == 429 ? "429: Too Many Requests" :
    status == 503 ? "503: Service Unavailable" : "500: Internal Server Error"

# `App(error_response = …)` for the app whose pipeline runs `req`, called with `(req, info)`: its
# result, or `nothing` when that app has none. Declared here because `App` is defined after this
# module; the method is in src/context.jl. The app is the one in the request's scope, so a nested
# `internalrequest(other_app, req)` renders with `other_app`'s.
struct NoErrorRenderer end
function _has_error_renderer end
function _app_error_response end

# What leaves the `catch` for an error: the description a renderer is given, and the headers an
# `ApiError` asked for, which Nitro adds itself.
struct CaughtError
    info::ErrorInfo
    headers::Union{Nothing, Headers}
end

_caught(@nospecialize(error))::CaughtError =
    CaughtError(_error_info(error), error isa ApiError ? error.headers : nothing)

# The response for what `_run_caught` caught. Called after the `catch` has ended, never inside it: in
# there `current_exceptions()` still holds the live exception, which the renderer must not see.
@noinline function _render_error(caught::CaughtError, request::Union{Nothing,AbstractRequest},
                                 show_errors::Bool)::Response
    rendered = _app_rendered(caught.info, request, show_errors)
    response = rendered === nothing ? handle_error(caught.info) : rendered
    headers = caught.headers
    return headers === nothing ? response : _add_error_headers(response, headers, false)
end

# What the app's `error_response` builds for `info`, or `nothing` when Nitro's own body is the
# answer: the app has no renderer, or it failed. A failure never costs the client its answer: it is
# logged once here. `is_unrecoverable` failures propagate, as from any app callback.
function _app_rendered(info::ErrorInfo, request::Union{Nothing,AbstractRequest},
                       show_errors::Bool)::Union{Nothing, Response}
    request === nothing && return nothing
    response = try
        _app_error_response(request_scope(request).app, request, info)
    catch error
        is_unrecoverable(error) && rethrow()
        if show_errors
            failed = _failure_request(request)
            @error "App(error_response = …) threw; sending Nitro's own error body" status=info.status kind=info.kind method=failed.method route=failed.route exception=(loggable(error), catch_backtrace())
            _trimmed_request_failure("the error renderer failed", error, request)
        end
        return nothing
    end
    response isa Response && return response
    if !(response isa NoErrorRenderer) && show_errors
        # The type's name only: the value is whatever the application built.
        failed = _failure_request(request)
        @error "App(error_response = …) returned a value that is not a Response; sending Nitro's own error body" status=info.status kind=info.kind method=failed.method route=failed.route type=nameof(typeof(response))
        _trimmed_request_failure("the error renderer returned a non-response", response, request)
    end
    return nothing
end

# A refusal (#1096): `default`, Nitro's own answer for it, or what the app's `error_response` builds
# for `kind`. The app is the one running `req`, read per request, since two apps can share one guard.
# Without a renderer it is `default` itself and nothing is allocated. It returns a `Response` whatever
# the renderer does, so its caller refuses whatever the renderer does.
#
# Never call it inside a `catch`: a renderer there could read the exception (`_render_error`).
function _refused(default::Response, req::AbstractRequest, kind::Symbol)::Response
    scope = request_scope(req)
    _has_error_renderer(scope.app) || return default
    rendered = _app_rendered(ErrorInfo(default.status, kind, "", nothing), req, scope.show_errors)
    return rendered === nothing ? default : rendered
end

# `response` with the headers its error needs, on a copy: a renderer may return a shared `const`.
# Added after rendering, so a renderer cannot lose them. When it set the same header itself, its
# value stays, unless `replace`: then the value is Nitro's own state and Nitro's wins. A
# `Set-Cookie` is always added, never replaced.
function _add_error_headers(response::Response, headers::Headers, replace::Bool)::Response
    out = own_response_headers(response)
    for (name, value) in headers
        if _eqfold(name, "Set-Cookie")
            push!(out.headers, name => value)
        elseif replace
            setheader!(out, name => value)
        elseif !hasheader(response, name)
            push!(out.headers, name => value)
        end
    end
    return out
end

# `request` is the request being answered, when the caller has one: it names the route in the line a
# trimmed build writes for an `ERROR:` (#883). It is read only in that branch.
function handlerequest(getresponse::Function, catch_errors::Bool; show_errors::Bool = true,
                       request::Union{Nothing,AbstractRequest} = nothing)
    result = _run_caught(getresponse, catch_errors; show_errors, request)
    return result isa CaughtError ? _render_error(result, request, show_errors) : result
end

# `getresponse()`, or a `CaughtError` for what it threw, which is logged here. The caller renders it
# once its own `catch`, if it has one, has ended.
function _run_caught(getresponse::Function, catch_errors::Bool; show_errors::Bool = true,
                     request::Union{Nothing,AbstractRequest} = nothing)
    if !catch_errors
        return getresponse()
    else
        try
            return getresponse()
        catch error
            if error isa ValidationError
                # A rejected request is client input, not a server fault: never emit a
                # backtrace. The old `@error` wrote one stack trace per malformed request,
                # so a spray of bad URLs was a log-flood / disk-fill vector. `@debug` is
                # compiled out at the default log level, so this costs nothing in
                # production.
                #
                # `.msg` — and ONLY `.msg` — is safe to log as of #72: every
                # `ValidationError` Nitro raises names the parameter, its source, and the
                # expected type or the rejecting validator, never the submitted value.
                # `try_validate` used to interpolate up to 300 characters of the
                # deserialized payload, which put a submitted password on this line for a
                # `Json{Login}` rejection; it no longer does. Keep that invariant when
                # adding a `ValidationError` — `test/util_tests.jl` and
                # `test/extractor_tests.jl` pin it.
                #
                # `.cause` is still attached -- by `safe_extract` (src/extractors.jl),
                # `parseparam_checked` below, and both `Types.*` decode accessors -- and it
                # still carries client input verbatim: a JSON parse `ArgumentError` quotes
                # the offending bytes. As of #130 it no longer *renders* on any of Nitro's
                # three output paths: `showerror` prints `.msg` only unless a caller passes
                # `cause=true`, and `show` and `JSON.lower` mask the cause down to its type
                # name. So neither `exception=error` nor `sprint(showerror, error)` can leak
                # here any more, whatever the log sink does with the value.
                #
                # Keep the line as `message=error.msg` anyway. `exception=error` would carry
                # nothing this does not -- it renders the same `.msg` behind a prefix, as a
                # blob a log sink cannot index -- and it sits one careless edit away from
                # `exception=(error, catch_backtrace())`: the per-request stack trace #18
                # removed as a log-flood / disk-fill vector. `.msg` is also pinned value-free
                # by tests directly, where the renderer's safety is only transitive; two
                # independent guarantees cost nothing to keep separate.
                show_errors && @debug "Request rejected (400 Bad Request)" message=error.msg
            elseif error isa ApiError
                # An answer the application chose (#1096): its status only, and no backtrace. The
                # message and the payload are written for the client and can hold a user's data.
                # A 4xx is a refusal, at `@debug` as the others are. A 5xx says the server failed,
                # so it is an `@error`: nothing else would record it.
                if error.status < 500
                    show_errors && @debug "Request refused by the application" status=error.status
                elseif show_errors
                    @error "Request failed: the application threw a server error" status=error.status
                    _trimmed_request_failure("the application threw a server error", error, request)
                end
            elseif error isa UnsupportedMediaTypeError
                # Client input too, so the same treatment: no backtrace. `.msg` names the
                # parameter and the type it needs, never the Content-Type the client sent (#327).
                show_errors && @debug "Request rejected (415 Unsupported Media Type)" message=error.msg
            elseif error isa AuthorizationError
                # A refusal, so no backtrace -- and, unlike the two branches above, not even
                # `.msg`: an `AuthorizationError`'s message names the caller-chosen queue or task key
                # verbatim, and it is not pinned value-free the way `ValidationError.msg` is (#323).
                show_errors && @debug "Request refused (403 Forbidden)"
            elseif error isa RefreshTokenError
                # A refused credential, so no backtrace. `reason` is one of a closed set of symbols;
                # the error has no field that could carry the token, its jti or its family (#231).
                show_errors && @debug "Request refused (401 Unauthorized): refresh token" reason=error.reason
            elseif error isa WorkerUnavailableError
                # A misconfiguration or a restart gap, not a client fault -- so visible, at
                # `@warn`, but without a backtrace per request. `.msg` is fixed text naming the
                # extension key and the fix; it carries no request data (#322).
                show_errors && @warn "Request refused (503): no worker runtime installed" message=error.msg
            elseif error isa WorkerCapacityError
                # Back-pressure, not a fault: a burst would otherwise write one line per refused
                # request at exactly the moment the server is busiest. `kind` only -- no message.
                show_errors && @debug "Request refused: worker capacity" kind=error.kind
            elseif error isa BodyReadError
                # A client that left or sent too much, once per upload that breaks (#1026).
                show_errors && @debug "Request refused: its streamed body was not read" kind=error.kind
            elseif show_errors && !isa(error, InterruptException)
                # `showerror` of whatever the handler or a middleware threw, and ONLY that: the
                # record carries a `LoggedException` (src/errors.jl), never the live exception. A
                # sink that `show`s the record (a JSON or structured logger) printed a `MethodError`'s
                # arguments and a `TypeError`'s value, so a handler or a guard that threw over a
                # parsed body, a token or `req` (its query string) wrote them to the log (#613). This
                # is the one place that covers handlers too, which Nitro cannot wrap.
                #
                # Beyond that, nothing keeps a value out of this line but the thrower. Validator
                # input is kept out upstream: an extractor's validator is handed the bound value, and
                # `try_validate` (src/extractors.jl) replaces anything it throws but a
                # `ValidationError` with a value-free `ValidatorFault`, raised outside the `catch` so
                # the original is not left on the exception stack either (#595). `SessionMiddleware`
                # does the same for its `validator` and `session_auth_hash` hooks (#602), and for the
                # session store with `SessionStoreFault` (#612). Never "improve" this line by logging
                # `current_exceptions()`, a cause chain, or the original exception.
                #
                # The method and the route say which request it was (#1100). Both are Nitro's own
                # words: a method from the closed standard set, and the pattern the route was
                # registered with, never the target, whose path and query are the client's.
                failed = _failure_request(request)
                @error "ERROR: " exception=(loggable(error), catch_backtrace()) method=failed.method route=failed.route
                # A trimmed build drops that record (#846), so it writes one value-free line of its
                # own: the exception's type name and the route's registered pattern, once per pair
                # in the process (#883). One line per request would let a client flood the terminal.
                _trimmed_request_failure("a request failed", error, request)
            end
            return _caught(error)
        end
    end
end


# https://discourse.julialang.org/t/multi-layer-dict-merge/27261/7
recursive_merge(x::AbstractDict...) = merge(recursive_merge, x...)
recursive_merge(x...) = x[end]

function recursive_merge(x::AbstractVector...)
    elements = Dict()
    parameters = []
    flattened = cat(x...; dims=1)

    for item in flattened
        if !(item isa Dict) || !haskey(item, "name")
            continue
        end
        if haskey(elements, item["name"])
            elements[item["name"]] = recursive_merge(elements[item["name"]], item)
        else 
            elements[item["name"]] = item
            if !(item["name"] in parameters)
                push!(parameters, item["name"])
            end
        end
    end
    
    if !isempty(parameters)
        return [ elements[name] for name in parameters ]
    # Fix: When returning a vector of primitive values simply prefer 
    # the final entry over the earlier (instead of combining) which makes 
    # no sense for items like `required`
    else
        return x[end]
    end
end 

"""
    Scalar Parameter Parsing functions

**These convert; they never percent-decode.** Decoding happens exactly once, upstream, in the
`Types.*` accessor that turns the raw request into a map (`Types.pathparams` unescapes, because
HTTP.jl hands over raw segments; `Types.queryvars` does not, because `URIs.queryparams` already
did). Every value reaching `parseparam` is therefore already decoded.

This used to carry an `escape=true` keyword, which made the *converter* decide. That default was
correct for path params and wrong for query params — the same decode ran twice and any query
value containing `%` was silently mangled (#70). The knob is gone rather than re-defaulted: a
converter is the wrong place to know how its input was transported, which is why Django's path
converters, Spring's `ConversionService`, and axum's `serde` layer are all decode-free too.
"""

function parseparam(::Type{Any}, str::String)
    return str
end

function parseparam(::Type{String}, str::String)
    return str
end

function parseparam(::Type{Char}, str::String)
    return first(str)
end

# Upper bound on the length of a URL-supplied pattern compiled into a `Regex`
# path parameter. Compiling (and later matching) an attacker-controlled regex is
# a ReDoS vector; legitimate route patterns are short, so cap the input.
const MAX_REGEX_PARAM_LENGTH = 256

function parseparam(::Type{Regex}, str::String)
    if ncodeunits(str) > MAX_REGEX_PARAM_LENGTH
        throw(ValidationError("Regex path parameter exceeds maximum length of $MAX_REGEX_PARAM_LENGTH bytes"))
    end
    return Regex(str)
end


# There is deliberately no `parseparam(::Type{Symbol}, …)`. It was `Symbol(str)`, which interned
# every value a client sent, and Julia never frees an interned `Symbol` (#306). A `Symbol`
# parameter is refused at route registration; one reached any other way falls through to the
# JSON fallback below, whose read style refuses it too.

# An enum binds by its integer value or by its name. The name is matched against the members'
# own names (`BodyParsers.enum_from_string`), never looked up as `Symbol(str)`: that would intern
# every string a client sends, and Julia never frees an interned `Symbol` (#306).
function parseparam(::Type{T}, str::String) where {T <: Enum}
    n = tryparse(Int, str)
    return isnothing(n) ? BodyParsers.enum_from_string(T, str) : T(n)
end

"""
Parse `str` as the first member type of `type` that accepts it.

`Nothing` and `Missing` are never parse targets. `JSON.parse(str, Nothing)` succeeds for *any*
valid JSON document (likewise `Missing`), and `Base.uniontypes` places them first, so trying them
made every `Nullable{T}` parameter bind to `nothing` and silently discard the client's value —
`parseparam(Union{Nothing,Int}, "5")` returned `nothing`. An *absent* optional parameter is
handled one layer up by the parameter's declared default, not here.

Throws a `ValidationError` when no member type parses. The previous behavior returned the raw
unparsed `String`, producing a value outside the declared union type.
"""
function parseparam(type::Union, str::String)
    for current_type in Base.uniontypes(type)
        (current_type === Nothing || current_type === Missing) && continue
        try
            return parseparam(current_type, str)
        catch e
            # A member type failing is the normal case — but do not let the blanket catch
            # swallow a condition that is not a member type failing, which would defeat the
            # guard in `parseparam_checked`. Widened past `InterruptException` in #254.
            is_unrecoverable(e) && rethrow()
            continue
        end
    end
    # The submitted value is deliberately not interpolated. `.msg` is app-reachable — via
    # `showerror`, via an app-level `catch ValidationError`, and via anything that chooses to
    # log it — so it must stay value-free regardless of what Nitro itself logs today.
    throw(ValidationError("Could not parse value as $type"))
end

"""
The fallback case for parsing parameters.
Tries to parse the type as is, if this fails then we assume it's a json string
"""
parseparam(::Type{T}, str::String) where {T} = _parseparam_fallback(T, str)

# The fallback's body, named so the float method below can reach it with a static call. It used
# to get there through `invoke(parseparam, Tuple{Type{T}, String} where {T}, T, str)`, whose
# `UnionAll` signature is looked up at run time on every call: 5.4 µs and 19 allocations for
# `parseparam(Float64, "1.5")`, against ≈100 ns and none for `Int` (#631).
function _parseparam_fallback(::Type{T}, str::String) where {T}
    try
        return parse(T, str)
    catch e
        # This is the method every scalar type below the specialized ones lands in, so it is
        # where the swallow would actually happen — falling through to the JSON parse and, one
        # layer up, being reported as a client error. The matching guard in
        # `parseparam_checked` never sees it without this rethrow.
        #
        # The fall-through below is reachable from ANY scalar parameter: `parse(Int, str)`
        # fails first and lands here. Unbounded, `JSON.parse` overflowed the stack on ~3 KB of
        # `[[[[…` in a query string (#254). `_parse_json_bounded` rejects anything nested past
        # `MAX_JSON_DEPTH` as malformed before the parser recurses (#314), so that is now an
        # `ArgumentError` -> `ValidationError` -> 400 like any other bad value. It parses with
        # Nitro's read style too: `str` is client input, and JSON.jl's default style interns the
        # strings it lifts into a `Symbol` or an enum field (#306).
        is_unrecoverable(e) && rethrow()
        return _parse_json_bounded(str, T; style = BodyParsers.NITRO_READ_STYLE)
    end
end

"""
Floats are the fallback above plus one rule: the value must be finite (#327).

`parse(Float64, s)` accepts `"NaN"`, `"nan"`, `"inf"` and `"-Infinity"`, and turns `"1e999"`
into `Inf`. None is a number a client can mean, and `NaN` defeats comparisons silently:
`NaN > balance` and `NaN <= balance` are both `false`, so a check like "reject if amount >
balance" lets it through. This one method covers every scalar path: `<float:x>`, typed query
parameters, `Cookie{Float64}`, struct fields bound by `Query{T}`/`Form{T}`, and each member of a
`Union`. `Body{Float64}` goes through `parsebody`, which applies the same rule. The message is value-free, like every other parse failure here.
"""
function parseparam(::Type{T}, str::String) where {T <: AbstractFloat}
    # A union of float types (`Union{Float32, Float64}`) also lands here, because it is
    # `<: AbstractFloat` and this method is more specific than `parseparam(::Union, …)`. Hand it
    # back to that method, which tries each member in turn: the fallback's `parse(T, str)` on a
    # union recurses in Base's `tryparse` until the stack overflows (#327 review).
    T isa Union && return invoke(parseparam, Tuple{Union, String}, T, str)
    value = _parseparam_fallback(T, str)
    isfinite(value) || throw(ArgumentError("not a finite number"))
    return value
end

"""
    parsebody(::Type{T}, str) :: T

`Body{T}`'s conversion (#345): `parseparam` **without the JSON fall-through**. The types route
registration admits (`BodyParsers.binds_from_text`) are converted from the text alone -- through
their own `parseparam` method, or `Base.parse(T, str)` -- and a failure is a failure.

The fall-through is why this is not simply `parseparam`. It catches a failed `parse(T, str)` and
retries the text as JSON, so an app type admitted for its `Base.parse` method would still bind
field by field from a JSON body sent as `text/plain`, bypassing whatever that `parse` checks.
"""
function parsebody(::Type{T}, str::String) where {T}
    T isa Union && return parsebody_union(T, str)
    (T === Any || T === String || T <: Union{Char, Regex, Enum}) && return parseparam(T, str)
    value = parse(T, str)
    value isa AbstractFloat && !isfinite(value) && throw(ArgumentError("not a finite number"))
    return value
end

# `parseparam(::Union, …)`'s member loop, with `parsebody` per member: the first member the text
# converts to wins, `Nothing`/`Missing` are never targets, and the message stays value-free.
function parsebody_union(type::Union, str::String)
    for current_type in Base.uniontypes(type)
        (current_type === Nothing || current_type === Missing) && continue
        try
            return parsebody(current_type, str)
        catch e
            is_unrecoverable(e) && rethrow()
            continue
        end
    end
    throw(ValidationError("Could not parse value as $type"))
end

"""
    parseparam_checked(::Type{T}, str, name, source)

Parse a scalar path or query parameter, converting **any** parse failure into a
`ValidationError` so a client input error becomes `400 Bad Request` rather than a
`500 Internal Server Error` with a logged backtrace.

This is the scalar counterpart of `Extractors.safe_extract`, which cannot be reused here: it is
typed `Param{U} where U <: Extractor{T}` and so cannot serve a bare `Param{Int}`. Without this
guard, `parseparam`'s bare `ArgumentError`/JSON errors — plus the `BoundsError` from
`parseparam(Char, "")` and the `ArgumentError` from an out-of-range `Enum` — reach
`handle_error(::Any)` and are reported as server faults.

`source` is `:path` or `:query`. It reaches neither the response body — which stays the generic
`400: Bad Request` — nor Nitro's own log, which reports only that a request was rejected; it is
there for an application that catches `ValidationError` and wants to say which parameter failed.
The submitted **value is deliberately never interpolated** into the message: `.msg` is
app-reachable and must stay value-free, because a parameter value can be a token or other secret.

The wrapped parse failure *is* attached as `.cause`, and that one is **not** value-free -- it is the
parser's own exception, which quotes its input. Since #130 none of `showerror`, `show` or
`JSON.lower` renders a cause by default (see `ValidationError` for the opt-in), so it is safe to
carry; reaching `.cause` directly and logging it is still on you.
"""
function parseparam_checked(::Type{T}, str::String, name::String, source::Symbol) where {T}
    try
        return parseparam(T, str)
    catch e
        # #254: not just an interrupt. Wrapping a `StackOverflowError` or `OutOfMemoryError`
        # in a `ValidationError` would call a corrupted worker a client mistake. A deeply
        # nested value no longer gets that far -- the JSON fall-through is depth-bounded
        # (#314) -- so this is the backstop, not the defence.
        is_unrecoverable(e) && rethrow()
        # Already well-formed (e.g. the `Regex` length cap above) — do not double-wrap.
        e isa ValidationError && rethrow()
        throw(ValidationError("Invalid $source parameter '$name': expected $T", e))
    end
end

"""
    Response Formatter functions
"""

# `format_response` builds and returns a fresh `Response` from whatever a handler returned; a
# `Response` is returned as it is.

format_response(resp::Response) = resp

function format_response(content::AbstractString)
    # Security: serve raw string returns as text/plain. We must NOT content-sniff
    # here — `sniff` would classify an attacker-influenced string that looks
    # like markup as text/html, turning a reflected value into stored/reflected
    # XSS. Handlers that intentionally return HTML/JS/etc. must opt in explicitly
    # via `Res.html(...)` or `Res.send(...; content_type=...)`, which set the type
    # themselves. Those two, plus template rendering through `response` below (which
    # sniffs when no type was given), are the framework's markup sinks.
    return _formatted(string(content), "text/plain; charset=utf-8")
end

function format_response(content::Union{Number, Bool, Char, Symbol})
    # Convert all primitvies to a string and set the content type to text/plain
    return _formatted(string(content), "text/plain; charset=utf-8")
end

function format_response(content::Any)
    # HTTP.jl's `Response` is not Nitro's since #1049 step 5b: serialized as JSON, it would send its
    # own fields as the body. Refused instead, by its type's name, so `Util` needs no HTTP.jl: an
    # `ArgumentError`, answered 500 and logged by type. A refusal, not a conversion.
    _is_http_jl_response(typeof(content)) && throw(ArgumentError(_HTTP_RESPONSE_REFUSED))
    # Convert anthything else to a JSON string
    return _formatted(JSON.json(content), "application/json; charset=utf-8")
end

const _HTTP_RESPONSE_REFUSED = "a handler returned an `HTTP.Response`, which Nitro no longer sends " *
    "(#1049 step 5b): return a `Response` (`Nitro.Response`), or build one with `Res.json`, " *
    "`Res.send` & co."

# Whether `T` is HTTP.jl's `Response{B}`, matched by name: the type's own and its package's.
function _is_http_jl_response(@nospecialize(T::Type))::Bool
    U = Base.unwrap_unionall(T)
    U isa DataType || return false
    return nameof(U) === :Response && nameof(Base.moduleroot(parentmodule(U))) === :HTTP
end

# The response every `format_response` method builds: a 200 with its `Content-Type` only, made
# through `Res._new_response` rather than HTTP's keyword constructor (#446). No `Content-Length`
# header (#1078): `_new_response` records the body's length in `resp.content_length`, and the
# writer frames from that, as it does for every `Res` builder. A `HEAD` gets the length from the
# same field when it is above 0; an empty body's `HEAD` gets none, the #146 rule `Res.send("")`
# already follows (RFC 9110 §8.6: a missing length is allowed, a wrong one is not).
function _formatted(body::String, content_type::String)
    h = Headers(1)
    push!(h, "Content-Type" => content_type)
    return Res._new_response(200, h, body)
end

"""
    header_name_isequal(a, b) -> Bool

Case-insensitive comparison of two HTTP header field names. Replaces
`HTTP.Messages.field_name_isequal`, which was removed in HTTP.jl v2.

Only ASCII letters fold, as in HTTP.jl's own `header`/`hasheader`: a field name is a `token`
(RFC 9110 §5.1), and HTTP.jl refuses any other name on the wire. It allocates nothing. It used to
be `lowercase(a) == lowercase(b)`, which built two Strings per compare, and every caller compares
once per header of the message (#542).
"""
header_name_isequal(a::AbstractString, b::AbstractString) = _ascii_casefold_eq(a, b)

# Header values are BYTES: HTTP.jl passes anything >= 0x80 through unvalidated, so a value can
# hold malformed UTF-8 a client chose. Base `strip` asks `isspace` and `lowercase` asks the
# Unicode tables, and both THROW `InvalidCharError` on a malformed char -- which in middleware is
# a 500 for any request carrying it. So the request path trims only what RFC 9110 §5.6.3 calls
# whitespace (SP, HTAB) and folds case only on ASCII, neither of which ever inspects a char's
# category.
#
# Internal, not exported: import what you need, e.g. `using ...Util: _ows_strip, _auth_credential`.
# They live here because `ExtractIP` (`_ows_strip`, `_ascii_casefold_eq`), `CrossOriginProtection`
# (`_ows_strip`), and `CSRFMiddleware`, `BearerAuth`, `extract_auth_token` (`_auth_credential`)
# all read header values.
_ows_strip(s::AbstractString) = strip(c -> c == ' ' || c == '\t', s)

# RFC 9110 §5.6.2 `tchar`, the alphabet of a `token`: ASCII letters, digits and these 15 marks.
# One predicate for both readers of that grammar -- `ExtractIP` (a `Forwarded` parameter name)
# and `Cookies` (a cookie name, which RFC 6265bis makes a `token`).
#
# The letter range is spelled out as ASCII because Julia's `isletter` is Unicode-aware (`isdigit`
# is not): `isletter('Ａ')` (fullwidth A) is `true`, and a cookie-name check built on it once
# accepted `café` (#680). A 128-entry table, as `_is_pchar` is (#536), rather than
# `isletter`, which is a `utf8proc` ccall even for ASCII. `isascii` comes before `UInt8(c)`,
# which would throw on a malformed `Char`.
const _TCHAR_PUNCT = ('!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~')

const _TCHAR_TABLE = ntuple(128) do i
    c = Char(i - 1)
    'A' <= c <= 'Z' || 'a' <= c <= 'z' || '0' <= c <= '9' || c in _TCHAR_PUNCT
end

_is_tchar(b::UInt8) = b < 0x80 && @inbounds _TCHAR_TABLE[b + 1]
_is_tchar(c::AbstractChar) = isascii(c) && _is_tchar(UInt8(c))

# Code unit by code unit, folding only A-Z: any other byte, including every byte of a multibyte
# or malformed character, must match exactly. It compares two arbitrary strings, so an
# app-configured scheme need not be lowercase, or even ASCII. It replaced `_ascii_lower_eq`, which
# folded through `lowercase` and built a String per call (#542).
function _ascii_casefold_eq(a::AbstractString, b::AbstractString)::Bool
    ncodeunits(a) == ncodeunits(b) || return false
    for i in 1:ncodeunits(a)
        x, y = codeunit(a, i), codeunit(b, i)
        x == y && continue
        fx = x | 0x20
        (fx == y | 0x20 && UInt8('a') <= fx <= UInt8('z')) || return false
    end
    return true
end

# `credentials = auth-scheme [ 1*SP ( token68 / #auth-param ) ]` (RFC 9110 §11.1): the text
# after `scheme`, or `nothing` when the scheme differs or nothing follows it. The scheme is a
# case-insensitive token, so `bearer x` is `Bearer x`; HTAB is tolerated beside SP. The one
# definition of "scheme + separator" that `BearerAuth`, `extract_auth_token` and
# `CSRFMiddleware` share (#470) -- they used to disagree, so a request one layer read as a
# bearer credential the other refused.
function _auth_credential(value::AbstractString, scheme::AbstractString)
    credential = _ows_strip(value)
    gap = findfirst(c -> c == ' ' || c == '\t', credential)
    gap === nothing && return nothing
    _ascii_casefold_eq(SubString(credential, 1, prevind(credential, gap)), scheme) || return nothing
    rest = _ows_strip(SubString(credential, gap))
    return isempty(rest) ? nothing : rest
end

# The app-supplied denial factories of the auth middleware and the guards (#515): one signature,
# `f(req, reason::Symbol) -> Response`, at every site. Checked when the middleware or guard
# is BUILT, so a one-argument `req -> …` fails at startup rather than on the first denial.
function _check_denial_factory(f, keyword::Symbol)
    hasmethod(f, Tuple{Messages._request_type(), Symbol}) && return f
    throw(ArgumentError("`$keyword` must be callable as `f(req::Request, reason::Symbol)` " *
                        "and return a `Response`"))
end

# `App(error_response = …)`, checked when the `App` is built (#1096), as the denial factories are.
function _check_error_renderer(f)
    f isa Function || throw(ArgumentError("`error_response` must be a function " *
        "`(req::Request, info::Nitro.ErrorInfo) -> Response`, got a $(typeof(f))"))
    hasmethod(f, Tuple{Messages._request_type(), ErrorInfo}) && return f
    throw(ArgumentError("`error_response` must be callable as " *
                        "`f(req::Request, info::Nitro.ErrorInfo)` and return a `Response`"))
end

# The app-supplied token and user validators take the request as an optional second argument:
# `f(token)` or `f(token, req)` in `BearerAuth`/`CookieAuthMiddleware`, `f(principal)` or
# `f(principal, req)` as `jwt_validator`'s `user_validator`. Which one is a question about `f`'s
# methods, so it is answered once per validator type (#546): `Base.methods` walks the method table
# and allocates a `MethodList`, ~0.7 µs -- most of a `BearerAuth` request with a trivial
# validator. A `TypeMemo`, not a flag stored when the middleware is built: the memo is keyed on
# the world counter, so a method Revise adds to the validator later is seen on the next request.
const TAKES_REQUEST = TypeMemo()
__init__() = reset!(TAKES_REQUEST)
_takes_request(f::F) where {F} = memoized(_ -> _has_two_arg_method(f), TAKES_REQUEST, F)
# `unwrap_unionall`: a method written with a `where` clause has a `UnionAll` signature, which has no
# `parameters` field. Reading it threw a `FieldError` on every request, which the auth middleware's
# catch turned into a silent 401 for a validator that was never called (#627).
_has_two_arg_method(f) =
    any(method -> length(Base.unwrap_unionall(method.sig).parameters) - 1 == 2, Base.methods(f))

# Fail closed. A factory returning `nothing` would turn a denial into an admission, and one
# returning a `Dict` it meant to serialize would reach `GuardMiddleware` as a malformed guard
# result. Anything but a response is an error here, at the factory that produced it, which the
# server answers with a 500; the handler never runs. `GuardMiddleware` applies the same rule to
# every guard's own result (#519). The message names the type only: the value may be whatever
# the app put in it.
#
# A default factory, one of Nitro's own, answers through the app's `error_response` when it has one
# (#1096). A factory the application passed always wins over it. Which is which is a question about
# the factory's TYPE (`_nitro_refusal`), so it folds away at compile time.
function _deny(f, req::AbstractRequest, reason::Symbol)::Response
    resp = f(req, reason)
    resp isa Response && return _nitro_refusal(f) ? _refused(resp, req, reason) : resp
    throw(ArgumentError("auth denial factory returned a $(typeof(resp)) for reason :$reason; " *
                        "it must return a `Response`"))
end

# Whether `f` is a default denial factory of Nitro's. The guards and the auth middleware add theirs.
# `login_required`'s default is not one: a redirect is no error.
_nitro_refusal(f) = false

# The built-in denial factories of `Claims{T}` (#515's contract): 401 when there is no token
# principal, 403 when there is one whose claims do not bind. A module-level `const` response is
# reuse-safe (nitro-core §4). The built-in `denied` is a sentinel as much as a factory: `extract`
# recognizes it and builds its 403 per request instead, naming the claim that failed. They live
# here, below `AppContext`, because `App(claims_unauthorized = …, claims_denied = …)` defaults to
# them (#988); `Extractors` imports them.
const CLAIMS_UNAUTHORIZED = Response(401, "Unauthorized")

# The `Claims` factory options (`App(claims_…)`, `path(…; claims_…)`) hold a `Function`, as a
# `Claims(T; denied = …)` default did; a callable struct is refused by name here rather than by a
# `TypeError` from the field.
_claims_function(f::Function, ::Symbol) = f
_claims_function(f, keyword::Symbol) = throw(ArgumentError(
    "`$keyword` must be a function `(req::Request, reason::Symbol) -> Response`, " *
    "got a $(typeof(f))"))
_claims_unauthorized(::AbstractRequest, ::Symbol) = CLAIMS_UNAUTHORIZED
_claims_forbidden(::AbstractRequest, ::Symbol) = Response(403, "Forbidden")
_nitro_refusal(::Union{typeof(_claims_unauthorized), typeof(_claims_forbidden)}) = true

"""
    own_response_headers(resp::Response) -> Response

Return a copy of `resp` that owns its `headers` vector, so a caller can add response
headers without mutating `resp` in place.

Response objects are routinely shared across requests and threads — module-level `const`
error responses, cached responses — and Nitro's server is multithreaded
(`Threads.@spawn` per request). Appending to a *returned* response's `headers` therefore
mutates the shared object: it leaks/accumulates headers across requests (e.g. a session
`Set-Cookie` minted for one request served to the next) and is an unsynchronized data
race on the headers vector.

`status` and `body` are shared by reference. Sharing the body is safe because Nitro
writes bodies non-destructively (`Core._write_response_body!`); see
`docs/design/response-body-lifecycle.md`. Every other `Response` field
(`reason`, `trailers`, HTTP version, `close`) is
preserved — a handler returning `Response(...; close=true)` keeps `close=true`
through the middleware chain. Used by header-adding middleware (CORS, session, CSRF,
rate limiter).
"""
own_response_headers(resp::Response) = _rebuild_with_headers(resp, copy(resp.headers))

# What `SessionMiddleware` and `CSRFMiddleware` raise when their cookie is due on a value that is not
# a response: a handler's raw value under `serialize = false`. Passing it through, as the
# header-only layers do, would leave a stored session with no cookie, or a token in the body with
# none, so the next request fails somewhere else. Names the value's type, never the value (#613).
_cookie_on_raw_value(layer::String, @nospecialize(value)) = ArgumentError(
    "$layer: its cookie is due, but the layer inside it returned a $(nameof(typeof(value))), not an " *
    "Response. Under `serialize = false`, return a response from the handler, or turn the " *
    "value into one in a middleware inside this layer.")

"""
    add_response_headers(resp::Response, extra) -> Response

Return a new response carrying `resp`'s status and body plus the `extra` header pairs,
without mutating `resp`. See [`own_response_headers`](@ref) for why in-place header
mutation of a returned response is unsafe, and for the full set of fields preserved.
"""
add_response_headers(resp::Response, extra::Pair{<:AbstractString,<:AbstractString}) =
    _rebuild_with_headers(resp, _appended(resp.headers, (extra,)))
add_response_headers(resp::Response, extra::AbstractVector{<:Pair{<:AbstractString,<:AbstractString}}) =
    _rebuild_with_headers(resp, _appended(resp.headers, extra))
# Anything else -- tuples, vector-valued pairs, an untyped vector -- keeps HTTP's general
# normalization, which is what every call went through before #447.
add_response_headers(resp::Response, extra) =
    _rebuild_with_headers(resp, Headers(vcat(resp.headers, extra)))

# `resp.headers` then `extra`, through `appendheader`: adjacent duplicate names fold into `a,b`
# and `Set-Cookie` never does. That is exactly what `Headers(vcat(resp.headers, extra))`
# produces, minus the intermediate vector and the keyword constructor's second copy (#447).
function _appended(headers::Headers, extra)
    out = Headers(length(headers) + length(extra))
    for header in headers
        Messages.appendheader!(out, header)
    end
    for header in extra
        Messages.appendheader!(out, header)
    end
    return out
end

# Rebuild `resp` around a `headers` collection the caller owns, carrying every other field over
# as-is. The keyword constructors reset `reason`, `trailers`, HTTP version, `close` and the
# client-side redirect fields unless each is passed back in; the server reads `close`/version to
# decide connection teardown, so they must survive header-adding middleware. `body` is shared by
# reference (see `own_response_headers`); `trailers` is copied, so the new response owns every
# mutable collection it holds. `content_length` is carried as stored too: the keyword form
# re-derived a negative one from the body, which no constructor produces for a sized body, so
# only a handler that wrote `-1` into a built response would see a difference.
#
# This is `Res._new_response`'s field constructor (#446), not the keyword form: that form copied
# both header collections, so each middleware layer built four of them per request (#447). Trailers
# are `nothing` for every response a builder makes, so nothing is copied for them then.
_rebuild_with_headers(resp::Response, headers::Headers)::Response = Response(
    resp.status, resp.reason, headers, _copy_trailers(resp.trailers), resp.body, resp.content_length,
    resp.proto_major, resp.proto_minor, resp.close,
)

_copy_trailers(::Nothing) = nothing
_copy_trailers(t::Headers) = copy(t)

# A response carrying one visitor's credential cookie must never be stored by a SHARED cache
# (#317). A static file served `public, max-age=31536000, immutable` under a global
# `SessionMiddleware` used to carry `Set-Cookie: <session>=<fresh id>` with no `private` and no
# `Vary: Cookie`, so a CDN that stored it handed one session -- and the CSRF token bound to it --
# to every visitor. `SessionMiddleware` calls this on every response that sets its cookie, and
# `CSRFMiddleware` on every response that sets its token cookie (#431): the token alone, sent
# without a session write, is still one visitor's credential.
#
# Internal, not exported: import it as `using ...Util: _mark_private!`. It lives in `Util`, next to
# `own_response_headers`, because both middleware modules use it and `csrf_middleware.jl` is
# included before `session_middleware.jl`. Only ever call it on headers the caller already owns
# (`own_response_headers`, or a `copy` of a response's headers). The headers form is the one the
# middleware call: `Headers` is one concrete type whatever the response's body, so the call is
# static in a trimmed build too (docs/design/juliac-trim.md §3).
_mark_private!(response::Response) = (_mark_private!(response.headers); response)

function _mark_private!(headers::Headers)
    # One pass over the headers, reading each list element in place (#563). This used to build a
    # `lowercase` String per header and `String[]` lists of every element: ~40 allocations per
    # cookie write, for what is usually "append two fixed lines". Names and directives fold
    # ASCII only and trim only SP/HTAB, so a malformed-UTF-8 value cannot throw here either.
    vary_cookie = false
    cache_control = false
    already_private = false
    malformed = false
    for (name, value) in headers
        if _ascii_casefold_eq(name, "vary")
            for element in eachsplit(value, ',')
                token = _ows_strip(element)
                (token == "*" || _ascii_casefold_eq(token, "cookie")) && (vary_cookie = true)
            end
        elseif _ascii_casefold_eq(name, "cache-control")
            cache_control = true
            # Only a BARE `private` or `no-store` keeps a shared cache from storing the response.
            # A qualified `private="Set-Cookie"` withholds just the named fields and lets a shared
            # cache store the rest (RFC 9111 §5.2.2.7), so it is not private enough (#697).
            # A malformed element anywhere voids the answer: in `x"y, private, "z` a cache that
            # opens a quote at any `"` reads no `private` at all, and a cache that joins the
            # lines (RFC 9110 §5.3) lets one line's unterminated quote swallow the next line's.
            i = 1
            while i <= ncodeunits(value)
                element, i, ok = _next_list_element(value, i)
                ok || (malformed = true)
                directive = _ows_strip(element)
                (_ascii_casefold_eq(directive, "private") || _ascii_casefold_eq(directive, "no-store")) &&
                    (already_private = true)
            end
        end
    end

    # `Vary` may already span several field lines -- `Cors` pushes its own `Vary: Origin` -- and
    # another line is additive by definition, so nothing already there is rewritten.
    vary_cookie || push!(headers, "Vary" => "Cookie")

    # `private` wins over `public`; every other directive (`max-age`, `immutable`, …) is kept, so
    # the visitor's own browser still caches exactly as the handler asked. A response already
    # `private` or `no-store`, and well-formed, is left alone.
    already_private && !malformed && return headers
    # `setheader` replaces EVERY existing `Cache-Control` line with this one.
    Messages.setheader!(headers, "Cache-Control" => cache_control ? _privatized_cache_control(headers) : "private")
    return headers
end

# The `Cache-Control` value `_mark_private!` writes over a response that has one: `private`, then
# every non-empty, well-formed directive of every line in order, trimmed, with its quoted argument
# intact (`no-cache="a, b"` is written back as it came). Dropped: `public`, a qualified
# `private="…"` (the bare `private` written first subsumes it), and a malformed directive -- one
# a cache could read differently than this does, so it may not carry a `public` past us.
function _privatized_cache_control(headers::Headers)
    io = IOBuffer()
    print(io, "private")
    for (name, value) in headers
        _ascii_casefold_eq(name, "cache-control") || continue
        i = 1
        while i <= ncodeunits(value)
            element, i, ok = _next_list_element(value, i)
            directive = _ows_strip(element)
            (ok && !isempty(directive)) || continue
            directive_name = _directive_name(directive)
            (_ascii_casefold_eq(directive_name, "public") || _ascii_casefold_eq(directive_name, "private")) &&
                continue
            print(io, ", ", directive)
        end
    end
    return String(take!(io))
end

# A list element's directive name: the part before any `=`, trimmed.
_directive_name(element::AbstractString) = _ows_strip(first(eachsplit(element, '='; limit = 2)))

# The element of the comma-separated list `s` (RFC 9110 §5.6.1) that starts at byte `i`, the byte
# where the next one starts, and whether the element is well-formed. A `Cache-Control` directive
# is `token [ "=" ( token / quoted-string ) ]` (RFC 9111 §5.2), and a comma inside the
# quoted-string is content: `no-cache="a, private, b"` is ONE element, which a plain split on `,`
# read as three, one of them a bare `private` (#697). Inside the quotes a backslash escapes the
# next byte (§5.6.4). Not well-formed: a `"` anywhere but right after the `=`, anything but
# SP/HTAB after the closing quote, or a quote still open at the end of `s` -- which then runs to
# the end, so nothing after an unterminated quote is read as a directive.
#
# Delimiters are ASCII, so scanning code units is safe for any UTF-8 -- or any invalid UTF-8 -- in
# a value, and the element is a view of `s`: nothing allocates.
function _next_list_element(s::AbstractString, i::Int)
    n = ncodeunits(s)
    j = i
    ok = true
    quoted = false                      # inside a quoted-string
    closed = false                      # past its closing quote
    while j <= n
        c = codeunit(s, j)
        if quoted
            if c == UInt8('\\')
                j += 1                  # a quoted-pair: the next byte is content
            elseif c == UInt8('"')
                quoted, closed = false, true
            end
        elseif c == UInt8(',')
            break
        elseif c == UInt8('"')
            if !closed && j > i && codeunit(s, j - 1) == UInt8('=')
                quoted = true
            else
                ok = false
            end
        elseif closed && c != UInt8(' ') && c != UInt8('\t')
            ok = false
        end
        j += 1
    end
    stop = min(j, n + 1)                # a trailing `\` inside the quotes stepped past the end
    return (SubString(s, i, thisind(s, stop - 1)), stop + 1, ok && !quoted)
end


"""
    response(content::String, status=200, headers=[]; content_type=nothing, detect=true) :: Response

Convert a rendered template string `content` into an HTTP Response. This is what the Mustache and
OteraEngine extensions render through, and it is a markup sink.

The `Content-Type` is the first of these that applies, and there is only ever one:
1. a `Content-Type` already in `headers` — the caller's per-call choice;
2. `content_type` — the template's `mime_type`;
3. `sniff(content)` (`src/utilities/sniff.jl`, ported from HTTP.jl's), only when `detect` is true.

**An explicit type is never overridden by sniffing** (#328). It used to be: sniffing replaced the
caller's header, so a template served as `text/plain` precisely so that unescaped output was safe
went out as `text/html` whenever the rendered value looked like markup.
"""
function response(content::String, status=200, headers=Res.NO_HEADERS; content_type=nothing, detect=true) :: Response
    # Through `Res._new_response`, not `Response(status, headers, content)` (#541); the
    # caller's headers are read exactly as that constructor read them.
    h = Res._owned_headers(headers)
    if !Messages.hasheader(h, "Content-Type")
        if !isnothing(content_type)
            Messages.setheader!(h, "Content-Type" => content_type)
        elseif detect
            Messages.setheader!(h, "Content-Type" => sniff(content))
        end
    end
    Messages.setheader!(h, "Content-Length" => string(sizeof(content)))
    return Res._new_response(status, h, content)
end


"""
    join_url_path(prefix::Union{String,Nothing}, route::String)::String

- prefix may be nothing or a string (e.g. "api" or "/api/v1")
- route may be "/users/{id}" or "users/{id}" or "/"
Result always uses "/" and contains no duplicate slashes.
"""
function join_url_path(prefix::String, route::String) :: String
    if isempty(strip(route))
        return prefix
    else
        p = endswith(prefix, "/") ? prefix : prefix * "/"  # Ensure the prefix always ends with a slash
        r = startswith(route, "/") ? lstrip(route, '/') : route # Ensure the route doesn't start with a slash
        return p * r # when combined, it should create a valid url route
    end
end

join_url_path(::Nothing, route::String) :: String = route
join_url_path(prefix::String, ::Nothing) :: String = prefix

### Access-log helpers ###
#
# Shared by BOTH access loggers: the console line `AccessLogMiddleware` writes
# (src/core/framework_middleware.jl) and the structured `AccessLog` records
# (src/middleware/access_log.jl). They live here, in `Util`, because `Util` is included before
# `middleware.jl` and `core/framework_middleware.jl` is included after it -- a helper defined
# there is not yet a binding when `access_log.jl` imports it (#320).

# Strip everything after the path from a request-target, for the access log (#39).
#
# The hot path is a slice, not a full `URIs.URI` parse: parsing per request purely to discard
# the query is waste, and for the origin-form target that ~every request carries
# (`/v1/x?k=1`) the prefix before the first '?' *is* the path.
#
# Two cases stop that from being the whole story, and both are security-relevant, because
# this feeds a log that is routinely shipped to third-party aggregators:
#
#   * **Absolute-form** (RFC 9112 §3.2.2) -- a server MUST accept `GET http://h/x?k=1`, and
#     HTTP.jl passes the target through verbatim. A prefix slice keeps
#     `scheme://userinfo@host`, so `http://user:pa55w0rd@h/x` would put credentials straight
#     into the log.
#   * **A leading `//` is an authority, not a path.** `//user:pa55w0rd@evil.example/x` *does*
#     start with '/', so a naive "starts with '/' means origin-form" test sends it down the
#     slice branch and logs the credentials anyway. This is the case that makes the guard
#     `startswith(target, '/') && !startswith(target, "//")` rather than the obvious one.
#   * **Fragments** are not legal in a request-target and browsers never send one, but a
#     hand-rolled client can, and '#' binds tighter than '?'. Cutting at whichever comes
#     first keeps this agreeing with `URIs.URI(...).path`, which drops the fragment.
#
# Everything that is not origin-form is parsed, and the parse result is logged only if it is
# a real absolute path. That last test is what makes the fallback safe by construction rather
# than by enumerating forms: authority-form (`CONNECT h.example:443`) parses to the nonsense
# path "443", and any future shape that resolves to something authority-like fails it too, so
# the log gets "-" instead of attacker-influenced text. Asterisk-form is a fixed literal with
# no user content, so it is passed through as itself.
function _log_target_path(target::AbstractString)
    target == "*" && return SubString("*")
    if startswith(target, '/') && !startswith(target, "//")
        q = findfirst('?', target)
        h = findfirst('#', target)
        cut = q === nothing ? h : (h === nothing ? q : min(q, h))
        return cut === nothing ? SubString(target) : SubString(target, 1, prevind(target, cut))
    end
    parsed = try
        String(URIs.URI(target).path)
    catch e
        e isa InterruptException && rethrow()
        ""
    end
    return SubString(startswith(parsed, '/') ? parsed : "-")
end

# Escape a request-target for a rendered log LINE (#320). HTTP.jl rejects C0 bytes in the
# request line, but not C1 controls (`\u9b` is a terminal CSI), raw non-UTF-8 bytes, or the
# Unicode line/bidi characters (U+2028, U+202E) -- a terminal may act on the first, and log UIs
# render the last as forged line breaks or reversed text. `escape_string` turns every one of
# those into a visible `\u…`/`\x…` escape, and escapes `"` too, which matters because the line
# wraps the target in quotes: a raw `"` could close that field and forge the next. Printable
# non-ASCII (`/café`) and percent-escapes pass through unchanged.
#
# For LINES only. A structured `AccessRecord` is data handed to a sink, not a rendering, so it
# is never escaped -- escaping is the renderer's job, as it is here for the console line.
_log_escape(s::AbstractString) = escape_string(s)

# Both access logs take a post-response `skip(req, resp) -> Bool` (#401). Until then the
# structured `AccessLog`'s `skip` was `req -> Bool`, called before the handler. An old one-argument
# hook would now throw a `MethodError` on every request -- caught, warned, and the request logged
# anyway -- so the migration would surface as a warning flood instead of an error. Refuse that
# shape at construction, where the call that contains it is on the stack. Only the clearly-old
# shape is refused: a hook with no method we can see is left to fail per request as any other.
function _check_access_log_skip(skip, owner::AbstractString)
    skip === nothing && return nothing
    R = Messages._request_type()
    if !hasmethod(skip, Tuple{R, Any}) && hasmethod(skip, Tuple{R})
        throw(ArgumentError(
            "$owner: `skip` is now called AFTER the handler as `skip(req, resp)` -- `resp` is the " *
            "response, or `nothing` when the handler threw -- but this hook only takes `req`. " *
            "Rewrite `req -> …` as `(req, resp) -> …` (#401; see `upgrade_guide`)."))
    end
    return nothing
end

# """
#     generate_parser(func::Function, pathparams::Vector{Tuple{String,Type}})

# This function generates a parsing function specifically tailored to a given path.
# It generates parsing expressions for each parameter and then passes them to the given function. 

# ```julia

# # Here's an exmaple endpoint
# @get "/" function(req::Request, a::Float64, b::Float64)
#     return a + b
# end

# # Here's the function that's generated by the macro
# function(func::Function, req::Request)
#     # Extract the path parameters 
#     params = getparams(req)
#     # Generate the parsing expressions
#     a = parseparam(Float64, params["a"])
#     b = parseparam(Float64, params["b"])
#     # Call the original function with the parsed parameters in the order they appear
#     func(req, a, b)
# end
# ```
# """
# function generate_parser(pathparams)    
#     # Extract the parameter names
#     func_args = [Symbol(param[1]) for param in pathparams]

#     # Create the parsing expressions for each path parameter
#     parsing_exprs = [
#         :( $(Symbol(param_name)) = parseparam($(param_type), params[$("$param_name")]) ) 
#         for (param_name, param_type) in pathparams
#     ]
#     quote 
#         function(func::Function, req::Request)
#             # Extract the path parameters 
#             params = getparams(req)
#             # Generate the parsing expressions
#             $(parsing_exprs...)
#             # Pass the func at runtime, so that revise can work with this
#             func(req, $(func_args...))
#         end
#     end |> eval
# end
