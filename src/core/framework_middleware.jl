# ── Framework middleware ────────────────────────────────────────────────────────
# The Core-owned layers `setupmiddleware` installs around the router.
# Included into `module Core` by src/core.jl — not a submodule; see the hub for why.

# The access-log target helpers live in `Util` (src/utilities/misc.jl) so the structured
# `AccessLog`, which is included before this file, can share them (#320). Imported by name so
# they stay reachable as `Nitro.Core._log_target_path`, which the security tests pin.
using .Util: _log_target_path, _log_escape, _check_access_log_skip, _run_caught, _render_error
using .Errors: loggable

# A buggy hook must never cost the request, nor silently the line: warn and log anyway, the
# structured `AccessLog`'s `_skips` rule.
#
# An interrupt is not a buggy hook, so it propagates (#649) -- but only the interrupt, unlike
# `_skips`. This layer sits OUTSIDE the error boundary (`setupmiddleware`), so a rethrown stack
# overflow or out-of-memory would reach HTTP.jl as the bodyless, unlogged 500 the boundary exists
# to replace. Here the warning is the only record of it, so it stays one (`is_unrecoverable`).
function _console_skips(skip, req, resp)::Bool
    skip === nothing && return false
    try
        return skip(req, resp) === true
    catch err
        err isa InterruptException && rethrow()
        @warn "access_log_skip hook errored (logging request anyway)" exception=loggable(err)
        return false
    end
end
using .Util: _is_canonical_path, _canonical_path

"""
    AccessLogMiddleware(; log_query::Bool=false)

Logs one line per request once the response status is known, mirroring the old
HTTP.jl v1 `access_log` default (`\$time_iso8601 - \$remote_addr:\$remote_port - "\$request" \$status`).
HTTP.jl v2 removed the `logfmt`/`access_log` server kwargs, so request logging now
lives in the middleware chain.

Security: by default only the request **path** is logged, not the query string.
Query strings routinely carry secrets (password-reset tokens, API keys, OAuth
`code`/`state`, signed-URL signatures), and access logs are frequently shipped to
third-party aggregators. Pass `log_query=true` to log the full target including the
query when you are sure no sensitive data travels in URLs.

`log_query=true` logs the request-target **verbatim**, which is not only the query: a
client may send absolute-form (`GET http://user:pa55w0rd@host/x`), so credentials in the
authority are logged too. The default path is reduced by `_log_target_path`, which strips
both. Only opt in for a service whose clients you control. Inside the pipeline `setupmiddleware`
builds, `OriginFormMiddleware` has already dropped an absolute-form authority by the time this
reads the target (#341); the caveat stands for this layer used on its own.

Either way the target is escaped before it reaches the line (#320): control characters,
invalid UTF-8 and Unicode line/bidi characters appear as `\\u…`/`\\x…` escapes, and `"` and
`\\` are backslash-escaped, so a request cannot forge a log line or drive the terminal that
displays it.

`skip` (`serve(...; access_log_skip = …)`) is a `(req, resp) -> Bool` called after the response
is known; return `true` to write no line for that request (#401). It is the same hook
`AccessLog(sink; skip = …)` takes, so one predicate can quiet both, e.g. scanner probes no route
answered: `(req, resp) -> route_missed(req)`. A hook that throws is warned about and
the line is written anyway. The exception is an `InterruptException`, which propagates (#649).

`enabled = false` builds the same layer as a pass-through that logs nothing and checks no `skip`.
`setupmiddleware` always installs the layer, so `serve(access_log = …)` changes what the pipeline
does and never its type (#572).
"""
function AccessLogMiddleware(; log_query::Bool=false, skip::Union{Nothing,Function}=nothing,
                             enabled::Bool=true)
    enabled && _check_access_log_skip(skip, "serve(access_log_skip = …)")
    return function(handle)
        return function(req::Request)
            enabled || return handle(req)
            response = handle(req)
            _console_skips(skip, req, response) && return response
            # Through the total `_peek_ip` (#1009), as `getip` is: this layer runs outside the
            # error boundary and after the response is built. `-` for no address.
            ip = _console_ip_text(req)
            target = _log_escape(log_query ? req.target : _log_target_path(req.target))
            @info "$(_console_stamp()) - $ip - \"$(req.method) $target\" $(response.status)"
            return response
        end
    end
end

# The console line's address field (#1009): the address, or `-` when there is none or the key holds
# a value of another type, the usual access-log spelling for a missing field. A `String` either way,
# so the line is built from concrete values, never from `Any`.
function _console_ip_text(req::Request)::String
    ip = _peek_ip(req)
    return ip === nothing ? "-" : string(ip)
end

# `Dates.format(ts, "yyyy-mm-ddTHH:MM:SS")`, byte for byte, without the format-string machinery
# (#443). That call cost ~6.7 µs per request on its own, against ~0.3 µs for this, out of a
# console line that is otherwise almost entirely the logger. Years outside 0:9999 (never a wall
# clock) take the `Dates.format` path, so the two cannot disagree.
#
# The line stays on the request task deliberately. A writer task looked like the fix and measured
# worse (bench/socket/, `-t 8`, `/plaintext`): ~21k rps with one writer and ~24.5k with four,
# against ~30.5k in place and ~43k with no log. Each line is ~20 µs of CPU inside `ConsoleLogger`
# wherever it runs, so a queue only adds a handoff, and one writer serializes all of it. Do not
# move it off-task without re-measuring; the cost is documented on `serve`'s `access_log`.
function _iso_seconds(ts::DateTime)::String
    y, mo, d = yearmonthday(ts)
    0 <= y <= 9999 || return Dates.format(ts, "yyyy-mm-ddTHH:MM:SS")
    buf = Base.StringVector(19)
    @inline put2!(i, v) = (buf[i] = UInt8('0') + v ÷ 10; buf[i+1] = UInt8('0') + v % 10)
    put2!(1, y ÷ 100); put2!(3, y % 100)
    buf[5] = UInt8('-'); put2!(6, mo)
    buf[8] = UInt8('-'); put2!(9, d)
    buf[11] = UInt8('T'); put2!(12, hour(ts))
    buf[14] = UInt8(':'); put2!(15, minute(ts))
    buf[17] = UInt8(':'); put2!(18, second(ts))
    return String(buf)
end

# The console line's local-time stamp, formatted once per wall-clock second (#701). `Dates.now()`
# is glibc `localtime_r`, which takes a process-wide lock: `now()` alone measured ~70 ns per call
# with one task and ~750 ns with four calling it at once (#561, #701), so every request thread
# queued on it once per line. The whole stamp, `_iso_seconds(now())`, was ~820 ns at four tasks;
# cached it is ~30 ns at one or four, worth ~2% of `/plaintext` throughput with
# `access_log = true` at `-t 4` (bench/socket/, #701).
#
# The cache is keyed on the integer Unix second and the string is built from `localtime` of that
# same second, so a hit is exactly what `now()` would have printed, across a DST change included.
# The `@atomic` field holds one pointer, to an object whose fields are `const`: an inline
# (Int, String) pair in an `@atomic` field is read with `lock cmpxchg16b`, which contends as badly
# as the lock it replaces. A thread delayed between reading the clock and storing can write an
# older second over a newer one; that costs the next caller a miss, never a wrong string.
mutable struct _StampSnapshot
    const sec::Int64
    const str::String
end

mutable struct _StampSlot
    @atomic snap::_StampSnapshot
end

const _CONSOLE_STAMP = _StampSlot(_StampSnapshot(typemin(Int64), ""))

function _console_stamp()::String
    sec = Libc.TimeVal().sec
    snap = @atomic :acquire _CONSOLE_STAMP.snap
    snap.sec == sec && return snap.str
    tm = Libc.TmStruct(sec)
    str = _iso_seconds(DateTime(tm.year + 1900, tm.month + 1, tm.mday, tm.hour, tm.min, tm.sec))
    @atomic :release _CONSOLE_STAMP.snap = _StampSnapshot(sec, str)
    return str
end

# One or more `/segment`s, each a run of RFC 3986 `pchar`s: unreserved, sub-delims, ':' and '@',
# or a `%XX` escape. That rules out '?', '#', whitespace, non-ASCII and empty segments in one test.
# Anchored with `\z`, not `$`: PCRE's `$` also matches before a final "\n", so a prefix read from
# a file or an env var with its newline still attached would pass and then match nothing.
const _PREFIX_SHAPE = r"^(?:/(?:[A-Za-z0-9\-._~!$&'()*+,;=:@]|%[0-9A-Fa-f]{2})+)+\z"

"""
    _normalize_prefix(prefix) -> Union{String, Nothing}

Validate `serve(prefix = …)` and return it in the one form `PrefixStripMiddleware` matches on:
a `String` with a leading `/` and no trailing one (#315). `nothing` means no prefix.

The prefix is compared against the request-target after `OriginFormMiddleware` has put its path
in canonical form, so it has to be written the way a client sends it: ASCII, percent-encoded, no
query or fragment. Its escapes are canonicalized the same way (#351), so `/caf%c3%a9` and
`/caf%C3%A9` name one prefix, and `/%61pi` is `/api`. A
shape that could never match a well-formed target is an `ArgumentError` here rather than a
server that answers 404 to everything. Trailing slashes are dropped, the same tolerance
`urlpatterns` gives its prefixes. Any `AbstractString` is accepted; `serve` used to drop a
`SubString` silently, which left every route unprefixed.
"""
function _normalize_prefix(prefix)::Nullable{String}
    prefix === nothing && return nothing
    prefix isa AbstractString || throw(ArgumentError(
        "`prefix` must be a string such as \"/api\", or `nothing` for no prefix; got a $(typeof(prefix))."))
    p = String(rstrip(prefix, '/'))
    isempty(p) && throw(ArgumentError(
        "`prefix = $(repr(prefix))` strips nothing. Pass `prefix = nothing` to serve without a prefix."))
    isascii(p) || throw(ArgumentError(
        "`prefix = $(repr(prefix))` is not ASCII. It is matched against the raw request-target, so " *
        "write it percent-encoded, the way clients send it: e.g. \"/caf%C3%A9\" for \"/café\"."))
    startswith(p, '/') || throw(ArgumentError(
        "`prefix = $(repr(prefix))` must start with '/', like \"/api\"."))
    occursin(_PREFIX_SHAPE, p) || throw(ArgumentError(
        "`prefix = $(repr(prefix))` is not a URL path. Each segment may hold only letters, digits, " *
        "`-._~!\$&'()*+,;=:@` and `%XX` escapes: no '?', '#', whitespace, or empty segments (`//`)."))
    canonical = _canonical_path(p)
    canonical === nothing && throw(ArgumentError(
        "`prefix = $(repr(prefix))` contains a '.' or '..' segment, or an escape that decodes to " *
        "one. Clients resolve those before sending a request, so the prefix would never match."))
    return canonical
end

"""
    _strip_prefix(target, prefix, n) -> Union{String, Nothing}

`target` with `prefix` removed, or `nothing` when the request is not under it. `n` is
`ncodeunits(prefix)` and `prefix` comes from `_normalize_prefix`.

The prefix is a whole number of path segments (#315). `/api` covers `/api`, `/api/…` and
`/api?…`. It does not cover `/apiadmin/…`: a bare `startswith` turned that into `admin/…`, which
HTTP.jl's router resolves to `/admin/…`, so any control keyed on the URL (a global
`startswith(req.target, "/admin")` gate, a proxy `location /api/admin/` rule) was bypassed. The
result always keeps its leading `/`. `n` is a byte count and the byte after the prefix is ASCII
whenever it is accepted, so slicing at `n + 1` is always on a character boundary.
"""
function _strip_prefix(target::String, prefix::String, n::Int)::Nullable{String}
    startswith(target, prefix) || return nothing
    ncodeunits(target) == n && return "/"
    next = codeunit(target, n + 1)
    next == UInt8('/') && return String(SubString(target, n + 1))
    next == UInt8('?') && return string('/', SubString(target, n + 1))
    return nothing
end

"""
    _origin_form(target) -> Union{String, Nothing}

The request-target as the router will match it, in origin-form (`/path?query`), or `nothing`
when the path holds an empty segment (`//`) and the request must be refused (#341).

HTTP.jl's router does not match on `req.target` as written. It splits the path with
`keepempty = false`, so `//admin/users` and `/admin//users` both reach `/admin/users`, and it
routes an absolute-form target (`http://h/admin/users`) by the path after the authority. Global
middleware runs before the route is chosen (#291), so a gate testing
`startswith(req.target, "/admin")` saw none of those as `/admin`. This makes the two agree:

- `*` (`OPTIONS *`) is returned as is.
- Origin-form is returned as the **same object** when it is well-formed, the common case.
- Absolute-form loses its scheme and authority, as RFC 9112 §3.2.2 has an origin server do. The
  authority ends at the first `/`, `?` or `#` and is never parsed, so a malformed one
  (`http://h:abc/x`) cannot throw (#326). An empty path becomes `/`. The router finds the path
  by the first `/` after `://` instead, which put `http://h?x=/admin` and `http://h#/admin` on
  `/admin`. Now the first routes to `/`, and the second keeps its fragment in the path, where
  the canonical form below escapes it (`/%23/admin`), and it matches no route.
- Anything else, including `""`, gets the leading `/` the router assumes. Over the wire that is
  only `CONNECT`'s authority-form (`host:443`); `internalrequest` can deliver any string.

An empty segment is refused rather than collapsed. Collapsing would rewrite
`//user:pw@host/x`, which the access log reduces as an authority and redacts, into a path that
logs the credentials. The check covers the path up to the first `?`, the same cut the router
makes, so a `//` inside the query is fine and a single trailing `/` is kept.

**The path is then put in canonical form** (#351), by `_canonical_path`. Every segment is
percent-decoded and re-encoded, so `/%66iles/%70rivate`, `/files/priv%61te` and `/files/private`
all become `/files/private`, and `caf%c3%a9` and a raw `café` both become `caf%C3%A9`. The query
is left as sent. Two more shapes are refused:

- a malformed escape (`%ZZ`, a trailing `%`) throws `ValidationError`. Every decoder downstream
  already answered those with that 400, so refusing them here changes nothing but where it
  happens, and the body is the same JSON error;
- a dot segment, raw or encoded (`/./x`, `/a/%2E%2E/b`). Clients resolve those before sending.

Without this, a static mount or a `{var}` param decoded the path only after global middleware
had run, so a gate testing `startswith(req.target, "/files/private/")` let
`/files/%70rivate/secret.txt` through to `private/secret.txt`.

The result always starts with `/`, has no empty segment before its last `/`, and has no dot
segment. Its path is the one spelling of what the router, the mounts and the path params will
decode, so a test on `req.target` sees the request they will act on.
"""
function _origin_form(target::String)::Nullable{String}
    target == "*" && return target
    t = target
    if !startswith(target, '/')
        scheme = findfirst("://", target)
        if scheme === nothing
            t = string('/', target)
        else
            i = findnext(c -> c === '/' || c === '?' || c === '#', target, last(scheme) + 1)
            t = i === nothing ? "/" :
                target[i] == '/' ? String(SubString(target, i)) :
                string('/', SubString(target, i))
        end
    end
    q = findfirst('?', t)
    # A `SubString` on both branches: a `Union{String, SubString{String}}` here is boxed when
    # passed to `occursin` and `_is_canonical_path`, on every request with a query (Julia
    # 1.13.1, #390).
    path = SubString(t, 1, q === nothing ? lastindex(t) : prevind(t, q))
    occursin("//", path) && return nothing
    _is_canonical_path(path) && return t
    canonical = _canonical_path(path)
    canonical === nothing && return nothing
    return q === nothing ? canonical : string(canonical, SubString(t, q))
end

"""
    OriginFormMiddleware()

The framework layer that puts `req.target` in the form the router matches, before any prefix
strip or user middleware sees it (#341), with its path in canonical percent-encoding (#351). See
`_origin_form`. A target with an empty path segment or a dot segment is answered `400`; a
malformed escape throws `ValidationError`, which the error boundary answers `400` too.
"""
function OriginFormMiddleware()
    BAD_REQUEST = Response(400, "Bad Request")
    return function(handler)
        return function(req::Request)
            target = _origin_form(req.target)
            # No route can match a target with no canonical path (`/../etc/passwd`, `//x`): a
            # miss for `route_missed` (#401), so a probe filter can drop it.
            target === nothing && (_mark_route_miss!(req); return BAD_REQUEST)
            target === req.target || (req.target = target)
            return handler(req)
        end
    end
end

# `misses.not_found` is the app's `App(not_found = …)` (#650): a path outside the prefix is a miss
# like any other, so it gets the same answer the router gives one. It is returned as-is, shared by
# every miss; the loop's write never mutates what it sends (nitro-core §4, #628).
#
# The `MissResponses` value, not the bare response, because a closure's field takes the runtime
# type of what it captures: the response alone made the layer's type depend on which of the three
# `MissResponse` bodies the app's 404 has. `MissResponses`' fields are the declared union (#572).
#
# `prefix = nothing` is a pass-through, so the pipeline has this layer, and one type, with or
# without `serve(prefix = …)` (#572).
function PrefixStripMiddleware(prefix::Nullable{<:AbstractString}, misses::Types.MissResponses)
    # Normalized here as well as in `serve`: `internalrequest` builds this layer straight from
    # `service.prefix[]`, so this is the one point every path to it shares.
    p = prefix === nothing ? "" : _normalize_prefix(prefix)::String
    n = ncodeunits(p)
    return function(handler)
        return function(req::Request)
            n == 0 && return handler(req)
            stripped = _strip_prefix(req.target, p, n)
            # Outside the prefix is outside every route: a miss, for `route_missed` (#401).
            stripped === nothing && (_mark_route_miss!(req); return misses.not_found)
            req.target = stripped
            return handler(req)
        end
    end
end

# `enabled = false` (`serialize = false`) is a pass-through: the handler's own return value comes
# back unformatted, and nothing is caught. Built either way so the pipeline's type does not
# depend on the flag (#572). A named `Types.Serializer` rather than a closure, so the handler a
# route chain continues into has a type `Types.RouteNext` can name (#718).
function DefaultSerializer(catch_errors::Bool; show_errors::Bool, enabled::Bool=true)
    return handle -> Types.Serializer(catch_errors, show_errors, enabled, handle)
end

function (s::Types.Serializer)(req::Request)
    s.enabled || return s.handle(req)
    return handlerequest(s.catch_errors; show_errors = s.show_errors, request = req) do
        _formatted_response(s.handle, req)
    end
end

# Over the router terminal, the leaf formats its own result (`Types.FormattedLeaf`), where the
# handler's return type is known; `format_response` on the `Any` the terminal hands back was a
# runtime dispatch per request, and a call `juliac --trim` rejects (docs/design/juliac-trim.md
# §3.2). What the terminal returns is then a response whatever the route. A serializer over any
# other handler formats here, as before.
_formatted_response(e::Types.RouterEntry, req::Request)::Response =
    _dispatch_resolved(e.router, e.misses, req, Val(true))
_formatted_response(handle, req::Request) = format_response(handle(req))

# The pipeline's error boundary (#256): `handlerequest` around the WHOLE middleware chain, so an
# exception escaping middleware gets the same treatment one escaping a handler does -- an `@error`
# with a backtrace, the generic JSON 500 (or a 400 for a `ValidationError`), and an access-log line.
#
# `DefaultSerializer` cannot simply move out here, because it does two jobs and only one of them
# belongs at the top. `format_response` must stay innermost: every middleware is written against an
# `Response` coming back from `handle(req)`, not a handler's raw `Dict` or `String`. The catch
# stays there too, so a handler's 500 still passes back through `Cors`, the session layer and the
# rest on its way out. This layer therefore only ever sees what escapes middleware; a handler's
# exception has already become a response, which is also why nothing is logged twice.
#
# Before this, such an exception left HTTP.jl's `stream_handler` unhandled and it answered with a
# bodyless 500 and no Nitro log line at all -- the path #254 made reachable from `BearerAuth` and
# `CookieAuthMiddleware` by letting `StackOverflowError`/`OutOfMemoryError` through them. This is
# Plug's `Plug.ErrorHandler` shape: the boundary sits at the top of the pipeline, not next to the
# router.
#
# `setupmiddleware` places it INSIDE `AccessLogMiddleware`, which reads `response.status` and so
# needs a response to exist, and outside everything that can throw. A 500 raised here carries no
# CORS or session headers: those layers were inside the throw and never produced a response.
#
# `InterruptException` is rethrown BEFORE `handlerequest` sees it. `handlerequest` turns every
# exception into a response, interrupts included (it only skips logging them), so without this the
# boundary would absorb a Ctrl-C landing in middleware as a silent 500. That is the exact "no-op
# Ctrl-C" #254 removed from `BearerAuth` and `CookieAuthMiddleware`. Before this layer existed an
# interrupt out of middleware propagated, and it still does. `StackOverflowError` and
# `OutOfMemoryError` are deliberately NOT rethrown: they are failures of the request, and
# recording them is what this layer is for.
#
# `_run_caught(rethrow, ...)` reuses `handlerequest`'s policy (log level, 400 vs 500) instead of
# restating it, and the answer is rendered after this `catch` has ended, so the app's
# `error_response` cannot reach the exception through `current_exceptions()` (#1096). The
# no-argument `rethrow()` re-raises the exception being handled here with its ORIGINAL backtrace, so
# the `catch_backtrace()` that `_run_caught` logs still points into the middleware that threw, not at
# this layer.
#
# `enabled = false` is a pass-through with no `try` at all, for a pipeline built with
# `serialize = false` or `catch_errors = false`. Built either way so the pipeline's type does not
# depend on those flags (#572).
function ErrorBoundary(catch_errors::Bool; show_errors::Bool, enabled::Bool=true)
    return function(handle)
        return function(req::Request)
            enabled || return handle(req)
            caught = try
                return handle(req)
            catch e
                e isa InterruptException && rethrow()
                _run_caught(rethrow, catch_errors; show_errors, request = req)::Util.CaughtError
            end
            return _render_error(caught, req, show_errors)
        end
    end
end
