module CORSMiddleware
using ...Messages: Response
using ...Types: Request

import ...Messages
using ...Types
using ...Types: Nullable, _parse_origin
using ...Core: add_response_headers

export Cors

# Returns the request path with any query string stripped, e.g.
# "/api/import?x=1" -> "/api/import".
function _request_path(req::Request)
    target = req.target
    q = findfirst('?', target)
    return isnothing(q) ? target : target[1:prevind(target, q)]
end

# Builds the predicate that decides whether CORS applies to a given request path.
#   nothing          -> every path (default)
#   Vector{String}   -> exact-match allow-list
#   Function         -> custom predicate (path::AbstractString) -> Bool
_cors_path_predicate(::Nothing) = Returns(true)
_cors_path_predicate(pred::Function) = pred
function _cors_path_predicate(allowed::Vector{String})
    allowset = Set(allowed)
    return path -> path in allowset
end

"""
    Cors(; allowed_origins=["*"], allowed_headers=["*"], allowed_methods=["GET","POST","OPTIONS"], allow_credentials=false, max_age=nothing, extra_headers=Pair[], paths=nothing)

Creates a middleware function that adds CORS headers to responses and handles preflight OPTIONS requests.

Per the CORS specification, `Access-Control-Allow-Origin` must be either the
literal `*` or a **single origin** that matches the request's `Origin` header.
This middleware checks the incoming `Origin` against the allowed set and echoes
it back if it matches; a request with more than one `Origin` line matches none.
A `Vary: Origin` header is added so that caches do not serve a response keyed to
one origin for a different one.

An entry of `allowed_origins` is an origin exactly as a browser sends it, such as
`https://app.example.com` or, for a mobile or desktop shell, `capacitor://localhost`.
Case and a default port do not matter. Anything a browser never sends is an
`ArgumentError` when the middleware is built (#1143): a path or a trailing `/`, a
missing scheme, whitespace, a pattern such as `https://*.example.com`.

When `allow_credentials=true`, a wildcard origin (`*`) is rejected at
construction time with an `ArgumentError`: browsers forbid credentialed
requests against `Access-Control-Allow-Origin: *`, and reflecting an arbitrary
Origin alongside credentials would expose responses to any website. Specify the
explicit origins you trust in `allowed_origins` instead. `"null"` with
`allow_credentials=true` is rejected for the same reason: any site can send it.

`Cors` does not govern WebSocket handshakes: an upgrade from another origin is refused by the
same-origin check whatever `allowed_origins` says. List such a page with
[`WebSocketOrigins`](@ref Nitro.Core.Middleware.WebSocketOriginsMiddleware.WebSocketOrigins).

# Keyword Arguments

    - `allowed_origins`: Vector of allowed origins (default: ["*"]).
    - `allowed_headers`: Vector of allowed headers (default: ["*"]).
    - `allowed_methods`: Vector of allowed methods (default: ["GET","POST","OPTIONS"]).
    - `allow_credentials`: If true, adds `Access-Control-Allow-Credentials: true`.
    - `max_age`: If set, adds `Access-Control-Max-Age` header.
    - `extra_headers`: Vector of additional key-value pairs.
    - `paths`: Restrict CORS to a subset of request paths. Defaults to `nothing`
      (apply to every request). Pass a `Vector{String}` for an exact-match
      allow-list, or a predicate `(path::AbstractString) -> Bool` for custom
      matching (e.g. prefix matching). Requests whose path is not in scope pass
      straight through with no CORS headers and no preflight short-circuit. This
      is useful when `Cors` is installed as a global server middleware but only
      a handful of endpoints are meant to be cross-origin.

      Paths are matched against the **route path** — the same string you pass to
      `path()` — *after* any global `prefix` (from `serve(prefix=...)`) has been
      stripped. So when serving under `prefix="/v1"`, a client request to
      `/v1/api/import` is matched here as `/api/import`. List your route paths,
      not the full client URL.

# Returns
A middleware closure compatible with the Nitro middleware pipeline.

# Examples

```julia
# Only these two endpoints get CORS, even when installed globally
Cors(allowed_origins=["https://app.example.com"], allow_credentials=true,
     paths=["/api/import/data", "/api/reports/export"])

# Prefix matching via a predicate
Cors(paths = path -> startswith(path, "/api/"))

# Under a global prefix, list the ROUTE path (the prefix is already stripped):
#   serve(prefix="/v1", middleware=[Cors(paths=["/api/import"])])
# matches client requests to /v1/api/import
```
"""
function Cors(;
    allowed_origins     :: Vector{String} = ["*"],
    allowed_headers     :: Vector{String} = ["*"],
    allowed_methods     :: Vector{String} = ["GET","POST","OPTIONS"],
    allow_credentials   :: Bool = false,
    max_age             :: Union{Int,Nothing} = nothing,
    extra_headers       :: Vector{Pair{String, String}} = Pair{String,String}[],
    paths               :: Union{Nothing, Vector{String}, Function} = nothing)

    applies = _cors_path_predicate(paths)

    format_header(xs::Vector{String}) = ("*" in xs) ? "*" : join(xs, ", ")

    is_wildcard = "*" in allowed_origins

    # Security: a wildcard origin combined with credentials is forbidden. The
    # only way to satisfy it is to reflect the request's Origin back together
    # with `Access-Control-Allow-Credentials: true`, which lets ANY site make
    # credentialed cross-origin requests and read the responses. Reject it at
    # construction time so the misconfiguration can't ship.
    if allow_credentials && is_wildcard
        throw(ArgumentError(
            "CORS misconfiguration: allow_credentials=true cannot be combined with a " *
            "wildcard origin (\"*\"). Browsers forbid credentialed requests against " *
            "`Access-Control-Allow-Origin: *`, and reflecting an arbitrary Origin with " *
            "credentials exposes responses to any website. List the explicit origins you " *
            "trust in `allowed_origins` instead."
        ))
    end

    # Pre-build the headers that are the same for every response.
    static_headers :: Vector{Pair{String, String}} = [
        "Access-Control-Allow-Headers" => format_header(allowed_headers),
        "Access-Control-Allow-Methods" => format_header(allowed_methods),
    ]

    append!(static_headers, extra_headers)

    if allow_credentials
        push!(static_headers, "Access-Control-Allow-Credentials" => "true")
    end

    if max_age !== nothing
        push!(static_headers, "Access-Control-Max-Age" => string(max_age))
    end

    # The spec allows one origin, or `*`, in `Access-Control-Allow-Origin`. `*` never changes, so its
    # headers are built once.
    if is_wildcard
        frozen_headers = vcat(["Access-Control-Allow-Origin" => "*"], static_headers)
        return handle::Function -> function(req::Request)
            applies(_request_path(req)) || return handle(req)
            return _cors_answer(handle, req, frozen_headers)
        end
    end

    allowed = _cors_allowed(allowed_origins, allow_credentials)
    push!(static_headers, "Vary" => "Origin")
    # A request with no `Origin` is not cross-origin. One configured origin is named even so.
    unasked = length(allowed_origins) == 1 ? allowed_origins[1] : nothing

    return function(handle::Function)
        return function(req::Request)
            applies(_request_path(req)) || return handle(req)
            origins = Messages.headers(req.headers, "Origin")
            origin = isempty(origins) ? unasked :
                     length(origins) == 1 && _cors_matches(allowed, origins[1]) ? origins[1] : nothing
            # Without `Allow-Origin` the browser blocks the response.
            headers = origin === nothing ? static_headers :
                      vcat(["Access-Control-Allow-Origin" => origin], static_headers)
            return _cors_answer(handle, req, headers)
        end
    end
end

# The preflight's answer, or the inner layer's with `headers` added to a fresh response: never the
# handler's response changed in place, which may be a shared/`const` object, and `headers` carries
# this request's origin.
_cors_answer(handle::F, req::Request, headers::Vector{Pair{String,String}}) where {F<:Function} =
    req.method == "OPTIONS" ? Response(200, headers) : _with_cors_headers(handle(req), headers)

# The allow-list as a request is compared with it: each origin as written, so the usual request needs
# one lookup, and in its canonical form. An origin no browser sends would fail every request in
# silence, so it is refused here, at startup (#1143).
function _cors_allowed(origins::Vector{String}, allow_credentials::Bool)::Set{String}
    allowed = Set{String}()
    for origin in origins
        canonical, problem = _cors_origin(origin)
        canonical === nothing && throw(ArgumentError(
            "Cors: $(repr(origin)) in `allowed_origins` is not an origin: $problem. An origin is exactly " *
            "what a browser sends in `Origin`: `https://app.example.com`, `https://app.example.com:8443` " *
            "on a non-default port, or `capacitor://localhost` from an app shell."))
        canonical == "null" && allow_credentials && throw(ArgumentError(
            "Cors: `allowed_origins` has \"null\" with `allow_credentials = true`. Any site can send " *
            "`Origin: null` from a sandboxed frame, so this would let every site read responses made " *
            "with the user's cookies. List the page's own origin, or drop the credentials."))
        push!(allowed, origin, canonical)
    end
    return allowed
end

_cors_matches(allowed::Set{String}, origin::String)::Bool =
    origin in allowed || something(first(_cors_origin(origin)), "") in allowed

# `(canonical, "")` or `(nothing, reason)`, for an allow-list entry and for a request's `Origin`
# alike. An `http(s)` origin is `_parse_origin`'s. That one refuses every other scheme, and an app
# shell sends its own (`capacitor://localhost`, `tauri://localhost`, `chrome-extension://…`).
function _cors_origin(s::String)::Tuple{Nullable{String}, String}
    '*' in s && return (nothing, "a pattern never matches; list each origin, or pass `[\"*\"]` to allow " *
                                 "every site")
    s == "null" && return ("null", "")
    sep = findfirst("://", s)
    (sep === nothing || !isascii(s)) && return _parse_origin(s)
    folded = lowercase(s)
    scheme, rest = folded[1:first(sep)-1], folded[last(sep)+1:end]
    scheme in ("http", "https", "ws", "wss") && return _parse_origin(s)
    any(c -> c <= ' ' || c == '\x7f', s) && return (nothing, "it contains whitespace or a control character")
    (!isempty(scheme) && 'a' <= scheme[1] <= 'z' && all(c -> 'a' <= c <= 'z' || isdigit(c) || c in "+-.", scheme)) ||
        return (nothing, "its scheme is not one")
    any(c -> c in "/?#", rest) && return (nothing, "an origin has no path, query or fragment (drop any trailing `/`)")
    # `file://` is what some Android web views send for a local page.
    isempty(rest) && scheme != "file" && return (nothing, "it has no host")
    all(c -> 'a' <= c <= 'z' || isdigit(c) || c in ".-_:", rest) ||
        return (nothing, "its host contains a character no hostname has")
    return (folded, "")
end

# The inner layer's result with `headers` added. Only a response has headers: anything else (a raw
# handler value under `serialize = false`) passes through untouched, as `SecurityHeaders` passes it.
# `Response` is one concrete type, so the rebuild is a static call.
function _with_cors_headers(resp, headers::Vector{Pair{String,String}})
    resp isa Response || return resp
    return add_response_headers(resp, headers)
end

end
