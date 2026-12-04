# Nitro's route tree (#966, src/routetree.jl) against HTTP.jl's router as the oracle.
#
# Until #966 Nitro registered every route on an `HTTP.Router` and read its tree field by field.
# The tree is Nitro's own now, and the rule is that it answers as HTTP.jl's did: for every route
# table and request, the same leaf, the same registered path, the same parameters, the same miss
# (`nothing`) or method mismatch (`missing`), and the `Allow` list a `405` carries is exactly the
# methods the lookup serves. HTTP.jl stays a dependency, so its router is here to compare against.

@testsetup module RouteTreeOracle
using HTTP
using Nitro
const T = Nitro.Core.Types
const HOF = Nitro.Core.RouterHOF

export both_routers, oracle_lookup, nitro_lookup, nitro_fast_lookup, oracle_allowed, T, HOF

# The same table on both routers, with one handler object per route so a match is compared by
# identity. Replacing a route warns on both; the warnings are not what is tested.
function both_routers(table)
    hr = HTTP.Router()
    nr = T.nitro_router()
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        for (m, p) in table
            h = req -> (m, p)
            HTTP.register!(hr, m, p, h)
            T.register_route!(nr, m, p, h)
        end
    end
    return hr, nr
end

oracle_lookup(hr, m, t) = HTTP.Handlers.gethandler(hr, HTTP.Request(m, t))
nitro_lookup(nr, m, t) = T.route_lookup(nr, m, t)
nitro_fast_lookup(nr, m, t) = HOF._gethandler(nr, HTTP.Request(m, t))

# What the router serves at `t`, by brute force over `methods`: those the oracle resolves to a
# leaf registered for that method (a `"*"` leaf vouches for none).
function oracle_allowed(hr, t, methods)
    path = HTTP.Handlers._router_request_path(t)
    raw = split(path, '/'; keepempty = false)
    segs = occursin('%', path) ? map(HTTP.Handlers._decode_segment, raw) : raw
    out = String[]
    for m in methods
        leaf = HTTP.Handlers.match(hr.routes, m, segs, 1)
        leaf isa HTTP.Handlers.Leaf && leaf.method != "*" && push!(out, m)
    end
    return sort!(out)
end
end # module RouteTreeOracle

@testitem "Route tree -- the same answers as HTTP.jl's router, on fixed and generated tables (#966)" tags=[:core] setup=[NitroCommon, RouteTreeOracle] begin
using Test
using HTTP
using Random

same(a, b) = (a[1] === b[1] || isequal(a[1], b[1])) && a[2] == b[2] && a[3] == b[3]

# #445's table: every kind of node, in the orders that make precedence matter.
TABLE = [
    ("GET", "/"), ("GET", "/a"), ("POST", "/a"), ("*", "/any"), ("GET", "/a/b"),
    ("GET", "/a/{x}"), ("PUT", "/a/{x}"), ("GET", "/a/{n:[0-9]+}/c"), ("GET", "/a/7/c"),
    ("DELETE", "/a/7/c"), ("GET", "/s/**"), ("GET", "/s/exact"), ("GET", "/u/me"),
    ("GET", "/u/{name}/posts"), ("GET", "/é/ü"), ("GET", "/w/*/z"), ("GET", "/w/k/z"),
    ("POST", "/w/k"), ("GET", "/p/a%252F"), ("GET", "/p/%61dmin"), ("GET", "/caf%C3%A9"),
]
TARGETS = [
    "/", "*", "/a", "/a/", "//a", "/a//b", "/a/b", "/a/zz", "/a/7/c", "/a/8/c", "/a/x/c", "/any",
    "/any/", "/s/exact", "/s/x/y", "/s", "/u/me", "/u/bob/posts", "/u/me/posts", "/é/ü", "/é",
    "/w/k/z", "/w/q/z", "/w/k", "/nope", "/a?x=1", "/a/b?", "http://h/a", "http://h", "/a#f",
    "/a/b/c/d", "/w/*/z", "/s/**", "/a/{x}", "/a/{x", "/a/\xff", "/\xc3/b", "/a/\xe2\x82", "/\x80",
    "/p/a%2F", "/p/a%252F", "/p/admin", "/p/%61dmin", "/caf%C3%A9", "/café", "/p/%ZZ", "/a/%37/c",
    "/u/b%2Fo/posts", "/u/%ZZ/posts",
]
METHODS = ["GET", "POST", "PUT", "DELETE", "HEAD", "PATCH", "FOO"]

# A wide node (#559: past `EXACT_SCAN_MAX`, so the exact children are binary-searched), whose
# siblings sort differently byte by byte than character by character: invalid UTF-8.
WIDE = vcat([("GET", "/w/$s") for s in ("a", "b", "c", "d", "e", "f", "g", "h", "%C3%A9", "%C3%C3", "%C3",
                                        "%FF", "%FFa", "é", "Z", "~")],
            [("GET", "/w/$s/{id}") for s in ("a", "%C3%C3", "%FF")])
append!(TABLE, WIDE)
append!(TARGETS, ["/w/%C3%C3", "/w/\xc3\xc3", "/w/%C3", "/w/%FF", "/w/\xff", "/w/%FFa", "/w/é", "/w/%C3%A9",
                  "/w/~", "/w/Z", "/w/h", "/w/i", "/w/%C3%C3/7", "/w/%FF/x", "/w/\xffa"])
hr, nr = both_routers(TABLE)
for t in TARGETS, m in METHODS
    want = oracle_lookup(hr, m, t)
    @test (m, t, same(nitro_lookup(nr, m, t), want)) == (m, t, true)
    @test (m, t, same(nitro_fast_lookup(nr, m, t), want)) == (m, t, true)
end
for t in TARGETS
    @test (t, Nitro.Core._allowed_methods(nr, t)) == (t, oracle_allowed(hr, t, METHODS))
end

# Generated tables: the shapes `path()`, the converters, `include_routes` prefixes and the static
# mounts register, plus pattern variables and `"*"` leaves, and requests built from them with
# percent-encoding, trailing and doubled slashes, a query, an absolute form and stray segments.
LITERALS = ["a", "b", "c", "users", "me", "api", "v1", "é", "x.y", "a%252F", "%61dmin", "caf%C3%A9", "-",
            "%C3", "%C3%C3", "%C3%A9", "%FF", "r1", "r10", "r2"]
VARIABLES = ["{id}", "{name}", "{n:[0-9]+}", "{s:[a-z]+}", "*"]
VERBS = ["GET", "POST", "PUT", "DELETE", "*"]
VALUES = ["7", "42", "abc", "a%2Fb", "%61", "%ZZ", "é", "x y", "-", "users", "me", "a"]
rng = Random.Xoshiro(966)

function random_path(rng)
    segs = String[]
    for _ in 1:rand(rng, 0:4)
        push!(segs, rand(rng) < 0.65 ? rand(rng, LITERALS) : rand(rng, VARIABLES))
    end
    rand(rng) < 0.1 && push!(segs, "**")
    return "/" * join(segs, "/")
end

function request_for(rng, path)
    segs = map(split(path, '/'; keepempty = false)) do s
        s == "**" ? join(rand(rng, VALUES, rand(rng, 1:3)), "/") :
        startswith(s, "{") || s == "*" ? rand(rng, VALUES) :
        rand(rng) < 0.15 ? rand(rng, VALUES) : String(s)
    end
    t = "/" * join(segs, "/")
    r = rand(rng)
    r < 0.08 && (t *= "/")
    r > 0.92 && (t = "/" * t)
    rand(rng) < 0.08 && (t *= "?q=1")
    rand(rng) < 0.04 && (t = "http://h" * t)
    return t
end

mismatches = String[]
nroutes = nlookups = 0
for _ in 1:150
    table = [(rand(rng, VERBS), random_path(rng)) for _ in 1:rand(rng, 1:(rand(rng) < 0.2 ? 40 : 12))]
    hr, nr = both_routers(table)
    nroutes += length(table)
    targets = vcat([request_for(rng, p) for (_, p) in table for _ in 1:3],
                   [random_path(rng) for _ in 1:3], ["/", "*", "/zz/zz"])
    for t in targets
        for m in ("GET", "POST", "PUT", "DELETE", "PATCH")
            nlookups += 1
            want = oracle_lookup(hr, m, t)
            ok = same(nitro_lookup(nr, m, t), want) && same(nitro_fast_lookup(nr, m, t), want)
            ok || length(mismatches) >= 5 ||
                push!(mismatches, "table=$(repr(table)) $m $(repr(t)): nitro=$(repr(nitro_lookup(nr, m, t))) http=$(repr(want))")
        end
        allowed = Nitro.Core._allowed_methods(nr, t)
        allowed == oracle_allowed(hr, t, ["GET", "POST", "PUT", "DELETE", "PATCH"]) ||
            length(mismatches) >= 5 || push!(mismatches, "table=$(repr(table)) Allow $(repr(t)): $(repr(allowed))")
    end
end
@test isempty(mismatches)
isempty(mismatches) || foreach(println, mismatches)
@test nroutes > 500 && nlookups > 10_000
end

@testitem "Route tree -- what the lookup promises Nitro's other layers (#966)" tags=[:core] setup=[NitroCommon, RouteTreeOracle] begin
using Test
using HTTP

h = req -> HTTP.Response(200)

@testset "literal segments are stored decoded; exact children are kept sorted by bytes" begin
    r = T.nitro_router()
    T.register_route!(r, "GET", "/p/a%252F", h)
    @test only(only(r.routes.exact).exact).segment == "a%2F"
    w = T.nitro_router()
    for s in ("r10", "b", "r9", "é", "a", "r1", "ab", "Z", "r100")
        T.register_route!(w, "GET", "/$s", h)
    end
    @test issorted(w.routes.exact; by = n -> codeunits(n.segment::String))
    @test length(w.routes.exact) == 9
    @test_throws ArgumentError T.register_route!(w, "GET", "/%2A", h)       # decodes to a wildcard
    @test_throws ErrorException T.register_route!(w, "GET", "/**/x", h)    # `**` must be last
end

@testset "path parameters are handed over still encoded, once" begin
    # Load-bearing for `Types.pathparams`, which owes path params their single percent-decode
    # because the router does not perform one. A router that decoded here would make it decode a
    # second time, the double decode #70 removed.
    r = T.nitro_router()
    T.register_route!(r, "GET", "/f/{name}", h)
    _, route, params = T.route_lookup(r, "GET", "/f/a%2Fb%20c")
    @test route == "/f/{name}" && params == Dict("name" => "a%2Fb%20c")
    @test params isa T.PathParams
    # An exact route's parameters are the one shared, empty map, never stored on a request.
    T.register_route!(r, "GET", "/g", h)
    @test HOF._gethandler(r, HTTP.Request("GET", "/g"))[3] === T.EMPTY_PARAMS
    @test isempty(T.EMPTY_PARAMS)
    @test Nitro.Types.pathparams(HTTP.Request("GET", "/x")) === nothing
end

@testset "a node's `allow` is its leaves' methods, sorted, without `\"*\"`" begin
    r = T.nitro_router()
    for m in ("PUT", "GET", "*", "DELETE")
        T.register_route!(r, m, "/x", h)
    end
    node = only(r.routes.exact)
    # A `"*"` leaf is replaced by the next registration on its path, as HTTP.jl replaced it.
    @test node.allow == sort!([l.method for l in node.methods if l.method != "*"])
    @test issorted(node.allow)
end

@testset "_allowed_methods: plain and pattern variables, `**`, and decoded segments" begin
    r = T.nitro_router()
    T.register_route!(r, "GET",    "/a/{x}", h)
    T.register_route!(r, "DELETE", "/a/{n:[0-9]+}", h)
    T.register_route!(r, "PUT",    "/b/**", h)
    @test Nitro.Core._allowed_methods(r, "/a/7") == ["DELETE", "GET"]
    @test Nitro.Core._allowed_methods(r, "/a/z") == ["GET"]
    @test Nitro.Core._allowed_methods(r, "/b/c/d?q") == ["PUT"]
    @test isempty(Nitro.Core._allowed_methods(r, "/c"))
    e = T.nitro_router()
    T.register_route!(e, "GET", "/p/a%252F", h)
    T.register_route!(e, "PUT", "/admin", h)
    @test Nitro.Core._allowed_methods(e, "/p/a%252F") == ["GET"]
    @test isempty(Nitro.Core._allowed_methods(e, "/p/a%2F"))
    @test Nitro.Core._allowed_methods(e, "/%61dmin") == ["PUT"]
end

@testset "the router type is concrete, and an App holds one" begin
    @test isconcretetype(T.NitroRouter)
    @test Nitro.App().service.router isa T.NitroRouter
end
end
