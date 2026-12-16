# Nitro's own header verbs (`src/messages.jl`, #1049 step 5a), against HTTP.jl's as the oracle.
# Every `HTTP.header(` & co. in `src/` and `ext/` moved to `Nitro.header` & co., which must answer
# exactly as HTTP.jl 2.16's functions do, on a header list, a request and a response alike, and
# leave the same entries behind when they write.
#
# Since #1049 step 5b the verbs work on Nitro's own `Headers`, `Request` and `Response`, and the
# oracle's run on HTTP.jl's: each comparison builds both over the same entries. The containers are
# filled through their entries vector, not a constructor: both packages' constructors join a header
# onto the one before it when the names match, and the corpus needs adjacent and separated
# duplicates as they are.

@testsetup module HeaderVerbFixtures
using HTTP
using Nitro
using Random

export containers, verb_diffs, CASES

# One of each container over the same entries, each its own copy: HTTP.jl's (the oracle's) and
# Nitro's.
function containers(entries::Vector{Pair{String,String}})
    h = HTTP.Headers()
    append!(getfield(h, :entries), entries)
    req = HTTP.Request("GET", "/")
    append!(getfield(req.headers, :entries), entries)
    res = HTTP.Response(200)
    append!(getfield(res.headers, :entries), entries)
    return (h, req, res)
end
function ours(entries::Vector{Pair{String,String}})
    h = Nitro.Headers()
    append!(h.entries, entries)
    req = Nitro.Request("GET", "/")
    append!(req.headers.entries, entries)
    res = Nitro.Response(200)
    append!(res.headers.entries, entries)
    return (h, req, res)
end

_entries(h::Union{HTTP.Headers, Nitro.Headers}) = collect(getfield(h, :entries))
_entries(m::Union{HTTP.Request, HTTP.Response, Nitro.Request, Nitro.Response}) = _entries(m.headers)

const NAMES = ["Content-Type", "content-type", "CONTENT-TYPE", "Accept", "accept", "Cookie",
               "cookie", "Set-Cookie", "set-cookie", "Connection", "X-A", "x-a", "X-Ä"]
const VALUES = ["", "a", "A", "a, b", " keep-alive , Upgrade ", "close", "text/html", "x=1", "Ä"]
const KEYS = vcat(NAMES, ["Missing", "", "X-AA", "Content-Typ"])
const TOKENS = ["keep-alive", "upgrade", "UPGRADE", "close", " Upgrade ", "", "b", "a, b", "x"]

const CASES = Ref(0)

# Every disagreement between `Nitro.<verb>` and `HTTP.<verb>` over one header list, as
# `(verb, entries, args)` tuples. `CASES[]` counts the comparisons made.
function verb_diffs(entries::Vector{Pair{String,String}})
    diffs = Any[]
    check(ok, verb, args) = (CASES[] += 1; ok || push!(diffs, (verb, entries, args)))
    for (n, m) in zip(ours(entries), containers(entries))
        for k in KEYS
            check(Nitro.header(n, k) == HTTP.header(m, k), :header, (k,))
            check(Nitro.header(n, k, nothing) === HTTP.header(m, k, nothing), :header_default, (k,))
            check(Nitro.headers(n, k) == HTTP.headers(m, k), :headers, (k,))
            check(Nitro.hasheader(n, k) === HTTP.hasheader(m, k), :hasheader, (k,))
            for v in VALUES
                check(Nitro.hasheader(n, k, v) === HTTP.hasheader(m, k, v), :hasheader3, (k, v))
            end
            for t in TOKENS
                check(Nitro.headercontains(n, k, t) === HTTP.headercontains(m, k, t),
                      :headercontains, (k, t))
            end
        end
    end
    # The writers, each on fresh copies, compared by the entries they leave.
    for k in KEYS, v in VALUES[1:4]
        isempty(k) && continue
        mine, theirs = ours(entries), containers(entries)
        for i in 1:3
            r1 = Nitro.setheader!(mine[i], k => v)
            r2 = HTTP.setheader(theirs[i], k => v)
            # A `Headers` is an immutable wrapper over its entries since #1049 step 5b, so the one
            # returned is `==`, not necessarily `===`: compare the vector it wraps.
            check(_same(r1, mine[i]) && r2 === theirs[i] && _entries(mine[i]) == _entries(theirs[i]),
                  :setheader!, (k, v))
        end
        mine, theirs = ours(entries), containers(entries)
        for i in 1:3
            r1 = Nitro.appendheader!(mine[i], k, v)
            r2 = HTTP.appendheader(theirs[i], k, v)
            check(_same(r1, mine[i]) && r2 === theirs[i] && _entries(mine[i]) == _entries(theirs[i]),
                  :appendheader!, (k, v))
        end
    end
    return diffs
end

# What a writer returned is the container it was given: the object for a message, and for a
# `Headers` the same entries vector.
_same(r, m) = r === m
_same(r::Nitro.Headers, m::Nitro.Headers) = r.entries === m.entries
end

@testitem "header verbs -- fixtures answer as HTTP.jl's do (#1049)" tags=[:core] setup=[NitroCommon, HeaderVerbFixtures] begin
    fixtures = Vector{Pair{String,String}}[
        Pair{String,String}[],                                              # no headers
        ["Content-Type" => "text/html"],
        ["content-type" => "text/html", "Content-Type" => "application/json"],   # first wins
        ["Accept" => "", "accept" => "text/html"],                         # an empty first value
        ["X-A" => "1", "Accept" => "a", "x-a" => "2"],                     # separated duplicates
        ["Cookie" => "a=1", "cookie" => "b=2"],                            # Cookie joins with "; "
        ["Set-Cookie" => "a=1", "Set-Cookie" => "b=2"],                    # Set-Cookie never joins
        ["Connection" => " keep-alive , Upgrade ", "Connection" => "close"],
        ["X-Ä" => "Ä", "x-ä" => "ä"],                                      # non-ASCII names fold ASCII only
        ["Accept" => "a", "Content-Type" => "x", "Accept" => "b", "Accept" => "c"],
    ]
    CASES[] = 0
    for entries in fixtures
        @test isempty(verb_diffs(entries))
    end
    @test CASES[] > 10_000
end

@testitem "header verbs -- generated header lists answer as HTTP.jl's do (#1049)" tags=[:core] setup=[NitroCommon, HeaderVerbFixtures] begin
    using Random
    rng = Random.Xoshiro(1049)
    names = HeaderVerbFixtures.NAMES
    values = HeaderVerbFixtures.VALUES
    CASES[] = 0
    bad = 0
    for _ in 1:200
        n = rand(rng, 0:6)
        entries = Pair{String,String}[rand(rng, names) => rand(rng, values) for _ in 1:n]
        bad += length(verb_diffs(entries))
    end
    @test bad == 0
    @test CASES[] > 100_000
    println(Main.NitroTestRunner.report_io(), "header verbs: generated corpus, $(CASES[]) comparisons")
end

@testitem "header verbs -- public, not exported, and Nitro's own (#1049)" tags=[:core] setup=[NitroCommon] begin
    using HTTP
    for name in (:header, :headers, :hasheader, :setheader!, :appendheader!, :headercontains)
        @test Base.ispublic(Nitro, name)
        @test !Base.isexported(Nitro, name)
    end
    @test Nitro.header !== HTTP.header
    @test parentmodule(Nitro.header) === Nitro.Core.Messages
end

@testitem "header verbs -- a lookup allocates nothing (#1049)" tags=[:core] setup=[NitroCommon] begin
    req = Request("GET", "/", ["Content-Type" => "text/html", "Accept" => "application/json"])
    probe(r) = (Nitro.header(r, "accept", ""), Nitro.hasheader(r, "X-Missing"),
                Nitro.headercontains(r, "Content-Type", "text/html"))
    probe(req)
    @test (@allocated probe(req)) == 0
end

@testitem "header verbs -- a header name is stored, and so sent, as spelled (#1049)" tags=[:core] setup=[NitroCommon] begin
    # HTTP.jl 2.8 (#1377) started storing a header name as given, and Nitro's own `Headers` does the
    # same: the rate limiter's `setheader!(resp, "X-RateLimit-Limit" => …)` goes out as spelled.
    # Lookups fold case. A second set in another spelling replaces the entry rather than adding a
    # twin, and the LATEST writer's spelling wins: `Res` applies caller headers through `setheader!`,
    # so a caller's `"content-type"` rewrites Nitro's `Content-Type` on the wire. (The contract test
    # pinned this on HTTP.jl's `Response` until #1049 step 5b.)
    resp = Response(200)
    Nitro.setheader!(resp, "X-RateLimit-Limit" => "10")
    @test first(only(resp.headers)) == "X-RateLimit-Limit"
    @test Nitro.header(resp, "x-ratelimit-limit") == "10"
    @test Nitro.header(resp, "X-RATELIMIT-LIMIT") == "10"
    Nitro.setheader!(resp, "x-ratelimit-limit" => "20")
    @test length(resp.headers) == 1 && Nitro.header(resp, "X-RateLimit-Limit") == "20"
    @test first(only(resp.headers)) == "x-ratelimit-limit"
end
