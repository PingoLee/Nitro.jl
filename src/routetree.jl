# Included into `Types`: Nitro's route tree (#966, stage 1 of #964). Every app's routes live here,
# registered by `src/core/registration.jl` and resolved by `RouterHOF._gethandler`. It replaced
# HTTP.jl's `Router`, which Nitro reached field by field (its `Node`/`Leaf` fields, `match`, the
# sort order of `Node.exact`) and canaried in the HTTP.jl contract test (deleted in #1049 step 6).
#
# The matching rules are HTTP.jl's (`src/http_handlers.jl`, HTTP 2.16.0), which is MIT-licensed:
# Copyright (c) 2026: https://github.com/JuliaWeb/HTTP.jl/graphs/contributors. The notice is
# reproduced in LICENSE.md. `test/route_tree_differential_tests.jl` holds the two routers to the
# same answers.
#
# - A route path splits on `/`, empty segments dropped, so `/a/`, `//a` and `/a` are one path, and
#   `/` is the root's leaves.
# - A segment is an exact literal (stored percent-decoded), a variable with a pattern (`{n:re}`, a
#   `Regex` matched against the whole segment), a bare variable or `*` (one wildcard child per
#   node, shared by both), or `**` (one or more segments, last only). A path converter
#   (`<int:id>`) registers as a bare variable: the tree matches any segment there, and the binder
#   enforces the type (a `400`).
# - At each level a request tries exact, then pattern variables in registration order, then the
#   wildcard, then `**`, depth first, falling back on a miss. At the node the path ends on, the
#   first leaf whose method is the request's or `"*"` wins; a node with leaves but none for the
#   method is a method mismatch (`missing`), one with no leaves a miss (`nothing`).
# - Request segments are percent-decoded before matching when the path holds a `%` (`%2F` stays
#   in its segment), and a segment that does not decode is matched as written. Path parameters
#   carry the segment as sent: `Types.pathparams` decodes them, once.
#
# What is Nitro's own: the exact children are sorted at registration and found by binary search
# past a few (#559), and each node keeps the sorted methods of its leaves (`allow`), which a `405`
# reads (#281). HTTP.jl's `match` also overwrote its "a branch found the path under another
# method" flag on every branch; `_match_route` keeps the same answers, and `_allowed_methods`
# (src/core/pipeline.jl) still decides a `nothing` that hides a mismatch.

"""
    PathParams

The path parameters of a matched route, `name => segment as sent`: a `Dict{String,String}`, the
shape `getparams(req)` has always returned (decoded there, once).
"""
const PathParams = Dict{String,String}

"""
    EMPTY_PARAMS :: PathParams

The path parameters of every route with no variables: one shared, empty `Dict`. **Never mutate
it.** It is safe to share only because nothing does: the router's terminal writes `:params` onto
the request only when it is non-empty, so this object never reaches the request's state or a handler.
"""
const EMPTY_PARAMS = PathParams()

# A variable segment, `{name}` or `{name:pattern}`.
struct RouteVariable
    name::String
    pattern::Union{Nothing, Regex}
end

const _ROUTE_VARIABLE = r"^{([^:{}]+)(?::(.*))?}$"

function RouteVariable(segment::AbstractString)
    m = Base.match(_ROUTE_VARIABLE, segment)
    m === nothing && error("problem parsing path variable for route: `$segment`")
    pattern = m.captures[2]
    return RouteVariable(String(something(m.captures[1])), pattern === nothing ? nothing : Regex(pattern))
end

_is_variable_segment(s::AbstractString) = startswith(s, "{") && endswith(s, "}")

# A pattern variable matches a request segment only as a whole.
function _variable_matches(pattern::Regex, segment::AbstractString)::Bool
    m = Base.match(pattern, segment)
    return m !== nothing && m.match == segment
end

"""
    RouteLeaf

A registered route at the node its path ends on: its `method` (or `"*"`), its `variables` as
`(segment index, name)`, its registered `path`, its `handler`, and its `body_cap`: the route's own
`max_body_bytes` (`0` for no cap), or `NO_BODY_CAP` for the server's (#1026), and `stream_body`,
whether its handler reads the body. Mutable, so a node's leaves are
stored as references and a lookup hands one back without boxing it: an immutable leaf would be
stored inline in `methods` and copied into a new box on every match.
"""
mutable struct RouteLeaf
    method::String
    variables::Vector{Tuple{Int, String}}
    path::String
    handler::Any
    body_cap::Int64
    stream_body::Bool
end

"""
    NO_BODY_CAP

What [`RouteLeaf`](@ref)`.body_cap` holds for a route that declared no `max_body_bytes`.
"""
const NO_BODY_CAP = Int64(-1)

"""
    RouteNode

One node of the route tree: its `segment`, its children by kind (`exact`, sorted by segment;
`conditional`, the pattern variables in registration order; one `wildcard`; one `doublestar`), the
leaves of the routes ending here, and `allow`, the sorted methods of those leaves other than `"*"`.
"""
mutable struct RouteNode
    segment::Union{String, RouteVariable}
    exact::Vector{RouteNode}
    conditional::Vector{RouteNode}
    wildcard::Union{Nothing, RouteNode}
    doublestar::Union{Nothing, RouteNode}
    methods::Vector{RouteLeaf}
    allow::Vector{String}
end

RouteNode(segment) = RouteNode(segment, RouteNode[], RouteNode[], nothing, nothing, RouteLeaf[], String[])

"""
    NitroRouter

The route tree an `App` holds: `routes` is its root. Built by `nitro_router()`, filled by
`register_route!`, read by `RouterHOF._gethandler`.
"""
struct NitroRouter
    routes::RouteNode
end

nitro_router()::NitroRouter = NitroRouter(RouteNode("*"))

# Routes match percent-decoded segments, so `/%61dmin` takes the route `/admin`. The decode
# follows the split on `/`, so `%2F` stays inside its segment, and a segment that does not decode
# is matched as written.
function _decode_segment(s::SubString{String})::SubString{String}
    occursin('%', s) || return s
    return try
        SubString(URIs.unescapeuri(s))
    catch e
        e isa InterruptException && rethrow()
        s
    end
end

function _literal_segment(x::AbstractString)::String
    s = String(_decode_segment(SubString(String(x))))
    # Only `*` and `**` as written are wildcards.
    (s == "*" || s == "**") && s != x && throw(ArgumentError("route segment \"$x\" decodes to a wildcard"))
    return s
end

_route_segment(x::AbstractString) = _is_variable_segment(x) ? RouteVariable(x) : _literal_segment(x)

# The child of `exact` whose segment is `segment`, or `nothing`. `exact` is sorted by segment,
# bytewise; a few children are scanned, more binary-searched (#559). Both the sort and the search
# go through `_bytecmp`: `cmp(::String, ::SubString)` falls back to comparing characters, which
# orders invalid UTF-8 differently from bytes, so a search with it could miss a sibling.
const EXACT_SCAN_MAX = 8

# `cmp` by bytes, then by length: what `cmp(::String, ::String)` computes, for a `SubString` too.
function _bytecmp(a::String, b::Union{String, SubString{String}})::Int
    na, nb = ncodeunits(a), ncodeunits(b)
    c = GC.@preserve a b ccall(:memcmp, Cint, (Ptr{UInt8}, Ptr{UInt8}, Csize_t),
                               pointer(a), pointer(b), min(na, nb))
    return c == 0 ? cmp(na, nb) : Int(sign(c))
end

function _exact_child(exact::Vector{RouteNode}, segment::Union{String, SubString{String}})::Union{Nothing, RouteNode}
    if length(exact) <= EXACT_SCAN_MAX
        for child in exact
            child.segment::String == segment && return child
        end
        return nothing
    end
    lo, hi = 1, length(exact)
    while lo <= hi
        mid = (lo + hi) >>> 1
        child = exact[mid]
        order = _bytecmp(child.segment::String, segment)
        order == 0 && return child
        order < 0 ? (lo = mid + 1) : (hi = mid - 1)
    end
    return nothing
end

# Where `segment` goes in the sorted `exact`: the index it is at, or the one it is inserted before.
function _exact_index(exact::Vector{RouteNode}, segment::String)::Int
    lo, hi = 1, length(exact)
    while lo <= hi
        mid = (lo + hi) >>> 1
        order = _bytecmp(exact[mid].segment::String, segment)
        order == 0 && return mid
        order < 0 ? (lo = mid + 1) : (hi = mid - 1)
    end
    return lo
end

# The leaf of `methods` that serves `method`: its own, or a `"*"` leaf.
function _method_leaf_index(methods::Vector{RouteLeaf}, method::AbstractString)::Union{Nothing, Int}
    for (j, leaf) in enumerate(methods)
        (leaf.method == "*" || leaf.method == method) && return j
    end
    return nothing
end

function _refresh_allow!(node::RouteNode)
    allow = String[]
    for leaf in node.methods
        leaf.method == "*" || leaf.method in allow || push!(allow, leaf.method)
    end
    node.allow = sort!(allow)
    return nothing
end

function _insert_route!(node::RouteNode, leaf::RouteLeaf, segments::Vector, i::Int)
    if i > length(segments)
        # A route on a path that already serves its method -- or that holds a `"*"` leaf -- is
        # replaced, with a warning: Revise re-registers, and a duplicate `path()` is a mistake.
        j = _method_leaf_index(node.methods, leaf.method)
        if j === nothing
            push!(node.methods, leaf)
        else
            @warn "replacing existing registered route; $(node.methods[j].method) => \"$(node.methods[j].path)\" route with new path = \"$(leaf.path)\""
            node.methods[j] = leaf
        end
        _refresh_allow!(node)
        return nothing
    end
    segment = segments[i]
    if segment == "*" || (segment isa RouteVariable && segment.pattern === nothing)
        node.wildcard === nothing && (node.wildcard = RouteNode(segment))
        return _insert_route!(node.wildcard::RouteNode, leaf, segments, i + 1)
    elseif segment == "**"
        # The node first, then the check, in HTTP.jl's order: a refused `/a/**/b` leaves the
        # same (empty) `**` node behind, so a later lookup answers as HTTP.jl's router would.
        node.doublestar === nothing && (node.doublestar = RouteNode(segment))
        i < length(segments) && error("/** double wildcard must be last segment in path")
        return _insert_route!(node.doublestar::RouteNode, leaf, segments, i + 1)
    elseif segment isa RouteVariable
        pattern = segment.pattern::Regex
        j = findfirst(c -> (c.segment::RouteVariable).pattern == pattern, node.conditional)
        if j === nothing
            child = RouteNode(segment)
            push!(node.conditional, child)
        else
            child = node.conditional[j]
        end
        return _insert_route!(child, leaf, segments, i + 1)
    end
    literal = segment::String
    j = _exact_index(node.exact, literal)
    if j > length(node.exact) || node.exact[j].segment::String != literal
        insert!(node.exact, j, RouteNode(literal))
    end
    return _insert_route!(node.exact[j], leaf, segments, i + 1)
end

"""
    register_route!(router::NitroRouter, method, path, handler, body_cap = NO_BODY_CAP,
                    stream_body = false) -> Nothing

Add a route to `router`: requests with `method` (`"*"` for any) on a path matching `path` go to
`handler`. Internal: an app declares its routes with `path()` and registers them with
`urlpatterns()`/`include_routes()`, which call this through `registerhandler`.
"""
function register_route!(r::NitroRouter, method::AbstractString, path::AbstractString, handler,
                         body_cap::Int64 = NO_BODY_CAP, stream_body::Bool = false)
    segments = Any[_route_segment(s) for s in split(path, '/'; keepempty = false)]
    variables = Tuple{Int, String}[]
    for (i, s) in enumerate(segments)
        s isa RouteVariable && push!(variables, (i, s.name))
    end
    _insert_route!(r.routes, RouteLeaf(String(method), variables, String(path), handler, body_cap, stream_body),
                   segments, 1)
    return nothing
end

"""
    _match_route(node, method, segments, i) -> Union{RouteLeaf, Missing, Nothing}

The leaf that serves `method` on `segments[i:end]` below `node`; `missing` when the path is there
but not for `method`, `nothing` when it is not there. The precedence is HTTP.jl's `match`, flag
included: `missing` is reported only when the LAST branch tried reported it, so a later branch
that finds nothing hides an earlier mismatch. `_route_miss` (src/core/pipeline.jl) re-checks a
`nothing` against `_allowed_methods` for that reason (#281).
"""
function _match_route(node::RouteNode, method::AbstractString, segments::AbstractVector,
                      i::Int)::Union{RouteLeaf, Missing, Nothing}
    if i > length(segments)
        isempty(node.methods) && return nothing
        j = _method_leaf_index(node.methods, method)
        return j === nothing ? missing : node.methods[j]
    end
    segment = segments[i]
    anymissing = false
    child = _exact_child(node.exact, segment)
    if child !== nothing
        m = _match_route(child, method, segments, i + 1)
        anymissing = m === missing
        m isa RouteLeaf && return m
    end
    for child in node.conditional
        if _variable_matches((child.segment::RouteVariable).pattern::Regex, segment)
            m = _match_route(child, method, segments, i + 1)
            anymissing = m === missing
            m isa RouteLeaf && return m
        end
    end
    if node.wildcard !== nothing
        m = _match_route(node.wildcard::RouteNode, method, segments, i + 1)
        anymissing = m === missing
        m isa RouteLeaf && return m
    end
    if node.doublestar !== nothing
        m = _match_route(node.doublestar::RouteNode, method, segments, length(segments) + 1)
        anymissing = m === missing
        m isa RouteLeaf && return m
    end
    return anymissing ? missing : nothing
end

"""
    _has_body_cap(node) -> Bool

Whether a route at or below `node` declared its own `max_body_bytes`, or `stream_body` (#1026): what
the loop has to look a request's route up for. Asked once per server
start, never per request.
"""
function _has_body_cap(node::RouteNode)::Bool
    for leaf in node.methods
        (leaf.body_cap != NO_BODY_CAP || leaf.stream_body) && return true
    end
    # Loops, not `any(_has_body_cap, …)`: recursion through a higher-order call is a dynamic call in
    # a `--trim` build.
    for child in node.exact
        _has_body_cap(child) && return true
    end
    for child in node.conditional
        _has_body_cap(child) && return true
    end
    wildcard, doublestar = node.wildcard, node.doublestar
    return (wildcard !== nothing && _has_body_cap(wildcard)) ||
           (doublestar !== nothing && _has_body_cap(doublestar))
end

@inline function _split_query_target(target::String)::String
    idx = findfirst(isequal('?'), target)
    idx === nothing && return target
    idx == firstindex(target) && return ""
    return String(SubString(target, firstindex(target), prevind(target, idx)))
end

"""
    _router_request_path(target) -> String

The path the router matches for a request-target: origin-form without its query, the path of an
absolute-form target (its authority is never parsed), `"/"` for an empty target, `"*"` as is. A
fragment is not stripped.
"""
function _router_request_path(target::String)::String
    isempty(target) && return "/"
    target == "*" && return target
    startswith(target, "/") && return _split_query_target(target)
    scheme_idx = findfirst("://", target)
    scheme_idx === nothing && return _split_query_target(target)
    authority_start = last(scheme_idx) + 1
    authority_start > lastindex(target) && return "/"
    slash_idx = findnext(isequal('/'), target, authority_start)
    slash_idx === nothing && return "/"
    return _split_query_target(String(SubString(target, slash_idx, lastindex(target))))
end

# The request path's segments, as split, and as matched (percent-decoded when the path has a `%`).
function _route_segments(target::String)
    path = _router_request_path(target)
    raw = split(path, '/'; keepempty = false)
    return raw, occursin('%', path) ? map(_decode_segment, raw) : raw
end

"""
    route_lookup(router, method, target) -> (handler, route, params)

The general lookup: the leaf's handler, its registered path and its parameters, or
`(nothing, "", EMPTY_PARAMS)` for a miss and `(missing, "", EMPTY_PARAMS)` for a method mismatch.
`RouterHOF._gethandler` tries its exact walk first.
"""
function route_lookup(r::NitroRouter, method::String, target::String)
    raw, segments = _route_segments(target)
    leaf = _match_route(r.routes, method, segments, 1)
    leaf isa RouteLeaf || return leaf, "", EMPTY_PARAMS
    isempty(leaf.variables) && return leaf.handler, leaf.path, EMPTY_PARAMS
    params = PathParams()
    for (i, name) in leaf.variables
        params[name] = raw[i]
    end
    return leaf.handler, leaf.path, params
end
