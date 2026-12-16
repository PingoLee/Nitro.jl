# The WebSocket Origin rule (`_origin_allowed_default`, src/core/transport.jl), Nitro's own since
# #1049 step 2, against HTTP.jl 2.16's `WebSockets._origin_allowed_default` as the oracle. It is the
# only defense against cross-site WebSocket hijacking, so every cell of the grid must agree: the
# Origin values (absent, each scheme, default / explicit / mismatched / empty / malformed ports,
# IPv6 literals with and without a zone, upper case, `null`, userinfo, paths, fragments, numeric
# hosts, non-ASCII and invalid UTF-8, garbage) x the Host values (with and without a port, IPv6,
# malformed, absent, and each Origin's own authority) x the request's parsed `host` (none, the
# header's, another) x `server_secure`.
# A cell's outcome is the `Bool`, or the type of what was thrown.

@testsetup module OriginGrid
using HTTP
using Nitro

export ORIGINS, ALL_HOSTS, grid_cells, outcome

const ORIGINS = Union{Nothing, String}[
    nothing,
    # The schemes: http and https are an origin's; ws and wss are refused by HTTP.jl's URL parser.
    "http://app.example.com", "https://app.example.com", "ws://app.example.com",
    "wss://app.example.com", "ftp://app.example.com", "file://app.example.com",
    # Ports: default, explicit, the other scheme's default, mismatched, empty, padded, out of range.
    "http://app.example.com:80", "https://app.example.com:443", "http://app.example.com:443",
    "https://app.example.com:80", "http://app.example.com:8080", "https://app.example.com:8443",
    "http://app.example.com:", "https://app.example.com:", "http://app.example.com:080",
    "http://app.example.com:0", "http://app.example.com:65535", "http://app.example.com:65536",
    "http://app.example.com:8x", "http://app.example.com:-1", "http://app.example.com:8080:9090",
    "http://app.example.com: 80",
    # IPv6 literals, with and without a port and a zone, and malformed brackets.
    "http://[::1]", "http://[::1]:80", "http://[::1]:8080", "https://[::1]", "http://[::1]:",
    "http://[fe80::1%25eth0]", "http://[fe80::1%eth0]:8080", "http://[fe80::1%]", "http://[::1",
    "http://[::1]x", "http://[::1]:8x", "http://[1.2.3.4]", "http://[]", "http://[::ffff:1.2.3.4]",
    "http://[1:2:3:4:5:6:7::]", "http://[::g]", "http://[0000::1]",
    # Case.
    "HTTP://APP.EXAMPLE.COM", "Https://App.Example.Com:443", "hTtP://app.EXAMPLE.com:8080",
    # Not a URL.
    "null", "", " ", "garbage", "http//app.example.com", "://app.example.com", "http://",
    "http:///", "http://?", "http://#", "http:app.example.com", "//app.example.com",
    # Userinfo, valid and not.
    "http://user:pw@app.example.com", "http://us%2er@app.example.com", "http://us%zz@app.example.com",
    "http://us%2@app.example.com", "http://a\\b@app.example.com", "http://@app.example.com",
    "http://a@b@app.example.com", "http://user@", "http://app.example.com@evil.example",
    # Paths, queries and fragments after the authority.
    "http://app.example.com/", "http://app.example.com/path?x=1#f", "http://app.example.com?x",
    "http://app.example.com#frag", "http://app.example.com#", "http://app.example.com:8080/",
    "http://evil.example#@app.example.com", "http://evil.example/@app.example.com",
    # Numeric hosts: dotted-decimal only.
    "http://127.0.0.1", "http://127.0.0.1:80", "http://127.1", "http://0x7f.0.0.1", "http://010.0.0.1",
    "http://1.2.3.4.", "http://256.1.1.1", "http://2130706433", "http://app.0x10", "http://app.10.",
    # Host characters.
    "http://a b.com", "http://app.example.com\t", " http://app.example.com",
    "http://app.example.com ", "http://app_example.com", "http://app~x.com", "http://a!\$&'()*+,;=",
    "http://a<b>.com", "http://a%41.com",
    # Non-ASCII, including a multi-byte character last, and invalid UTF-8.
    "http://examplé.com", "http://app.example.comé", "http://é", "http://é:80",
    "http://app.example.com/é", "htté://app.example.com", "httpé://app.example.com",
    String(UInt8[codeunits("http://app")..., 0xff, codeunits(".example.com")...]),
    String(UInt8[codeunits("http://app.example.com")..., 0xc3]),
]

const HOSTS = Union{Nothing, String}[
    nothing,
    "app.example.com", "app.example.com:80", "app.example.com:443", "app.example.com:8080",
    "app.example.com:8443", "APP.EXAMPLE.COM", "App.Example.Com:443", "app.example.com:",
    "app.example.com:080", "evil.example",
    "[::1]", "[::1]:80", "[::1]:8080", "::1", "[::1", "[::1]x", "[::1]:", "[fe80::1%eth0]:8080",
    "127.0.0.1", "127.0.0.1:80", "", " ", "a:b:c", "examplé.com", "app.example.comé",
    "[app.example.com]",
]

# One Host value per Origin: its authority as written, userinfo dropped, with and without the port it
# names. Without these an origin whose host no fixed Host spells is refused by both rules whatever
# its parse said, and a port that admits a malformed host would go unseen.
function derived_hosts()
    out = String[]
    for o in ORIGINS
        o === nothing && continue
        sep = findfirst("://", o)
        sep === nothing && continue
        rest = o[nextind(o, last(sep)):end]
        stop = findfirst(c -> c in ('/', '?', '#'), rest)
        auth = stop === nothing ? rest : rest[1:prevind(rest, stop)]
        at = findlast('@', auth)
        at === nothing || (auth = auth[nextind(auth, at):end])
        isempty(auth) && continue
        push!(out, auth)
        colon = findlast(':', auth)
        bracket = findlast(']', auth)
        if colon !== nothing && (bracket === nothing || colon > bracket)
            push!(out, auth[1:prevind(auth, colon)])
        end
    end
    return out
end

const ALL_HOSTS = unique(vcat(HOSTS, derived_hosts()))

# A cell's answer: the `Bool`, or the type of the exception it threw.
function outcome(f, req, secure::Bool)
    return try
        f(req, secure)::Bool
    catch err
        err isa InterruptException && rethrow()
        typeof(err)
    end
end

# Every (request, server_secure) the grid asks both rules about. The request's parsed `host` is
# none, the Host header's own value, or a fixed other host: HTTP.jl reads it before the header.
function grid_cells()
    cells = Tuple{Nitro.Request, Bool}[]
    for origin in ORIGINS, host in ALL_HOSTS, parsed in (:none, :header, :other), secure in (false, true)
        parsed === :header && host === nothing && continue
        headers = Pair{String, String}[]
        host === nothing || push!(headers, "Host" => host)
        origin === nothing || push!(headers, "Origin" => origin)
        req_host = parsed === :none ? nothing : parsed === :header ? host : "app.example.com"
        push!(cells, (Nitro.Request("GET", "/ws"; headers, host = req_host), secure))
    end
    return cells
end

end

@testitem "WebSocket Origin rule: every cell answers as HTTP.jl's (#1049 step 2)" tags=[:core] setup=[NitroCommon, OriginGrid] begin
using Test
using HTTP
using Nitro
const NC = Nitro.Core

cells = grid_cells()
diffs = Any[]
allowed = 0
for (req, secure) in cells
    ours = outcome(NC._origin_allowed_default, req, secure)
    # The oracle reads HTTP.jl's request, converted field for field (#1049 step 5b).
    theirs = outcome(HTTP.WebSockets._origin_allowed_default, to_http(req), secure)
    ours == theirs || push!(diffs, (Nitro.header(req, "Origin", nothing), Nitro.header(req, "Host", nothing),
                                    req.host, secure, ours, theirs))
    ours === true && (allowed += 1)
end
runner = isdefined(Main, :NitroTestRunner) ? getfield(Main, :NitroTestRunner) : nothing
io = runner isa Module && isdefined(runner, :report_io) ? runner.report_io() : stdout
println(io, "WebSocket Origin grid: ", length(cells), " cells, ", allowed, " allowed, ",
        length(diffs), " differences")
isempty(diffs) || foreach(d -> println(io, "  ", repr(d)), first(diffs, 20))
@test isempty(diffs)
# The grid is not degenerate: both answers occur, and no cell throws on either side.
@test allowed > 100
@test count(c -> outcome(NC._origin_allowed_default, c...) === false, cells) > 1000
@test all(c -> outcome(NC._origin_allowed_default, c...) isa Bool, cells)
end

@testitem "WebSocket Origin rule: the #374 truth table (#1049 step 2)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
# What a proxy-reported scheme (#374) decides, read as the rule's callers see it.
req(origin) = Request("GET", "/ws",
    origin === nothing ? ["Host" => "app.example.com"] :
                         ["Host" => "app.example.com", "Origin" => origin])
allowed(origin, secure) = Nitro.Core._origin_allowed_default(req(origin), secure)
@test allowed("https://app.example.com", true)        # behind TLS, told the scheme: allowed
@test !allowed("https://app.example.com", false)      # the #374 refusal itself
@test allowed("http://app.example.com", false)
@test !allowed("http://app.example.com", true)        # scheme still matters once known
@test !allowed("https://evil.example", true)          # cross-site: never
@test !allowed("https://app.example.com:8443", true)  # port is part of the origin
@test allowed(nothing, false)                         # no Origin: not a browser, allowed
@test !allowed("null", true)
end
