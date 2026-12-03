@testitem "Reflection reads literal defaults, and computes none (#984)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro.Core.Reflection: splitdef, required_keywords

# Julia keeps no default values as data: `f(a, b = 1)` lowers to `f(a) = f(a, 1)` and `f(a, b)`,
# and the `1` is only code in the shorter method. Nitro used to compute that code (an interpreter
# of lowered IR, #973, following control flow, #977). It now reads a default only when the
# forwarding method passes it as a literal, a quoted symbol or a constant, and runs nothing.

const DEFAULT_LIMIT = 50
const CALLS = Ref(0)
counted() = (CALLS[] += 1; 7)

literals(req, a::Int, b::Int = 2, c = "x", d = :asc, e = nothing, g = DEFAULT_LIMIT) = a
computed(req, n = length("ab"), m = counted(), k::Int = DEFAULT_LIMIT + 1) = n
keywords(req; page = 1, size::Int = 20, id::Int) = page
after_required(req; id::Int, page::Int = 4) = page

info(f) = splitdef(f; start = 2)

@testset "literals, quoted symbols and constants are read" begin
    lit = info(literals).literal_defaults
    @test lit[:b] === 2
    @test lit[:c] == "x"
    # A `Symbol` default reads back as the `Symbol`, not as a `QuoteNode` (#979).
    @test lit[:d] === :asc
    @test lit[:e] === nothing
    @test lit[:g] === 50
    @test !haskey(lit, :a)
    @test [p.hasdefault for p in info(literals).args] == [false, true, true, true, true, true]
end

@testset "a computed default has no value, and nothing is run to find one" begin
    CALLS[] = 0
    i = info(computed)
    @test isempty(i.literal_defaults)
    @test all(p -> p.hasdefault, i.args)
    @test CALLS[] == 0
end

@testset "keywords: names, types, defaults, and which are required" begin
    i = info(keywords)
    @test [p.name for p in i.kwargs] == [:page, :size, :id]
    @test [p.type for p in i.kwargs] == [Any, Int, Int]
    @test [p.hasdefault for p in i.kwargs] == [true, true, false]
    @test required_keywords(keywords) == [:id]
    @test i.literal_defaults[:page] === 1
    @test i.literal_defaults[:size] === 20
    # A keyword declared after a required one has its default only in the keyword sorter.
    @test info(after_required).literal_defaults[:page] === 4
end

# #980: `start` counts positional parameters, and it used to cut the keyword list too, dropping
# its first entry.
@testset "start does not cut the keywords (#980)" begin
    h(req; a = 1, b = 2) = a + b
    g(req, x = 0; a = 1, b = 2) = 0
    @test [p.name for p in info(h).kwargs] == [:a, :b]
    @test [p.name for p in info(g).kwargs] == [:a, :b]
    @test [p.name for p in info(g).args] == [:x]
    @test [p.name for p in info(g).sig] == [:x, :a, :b]
end

@testset "request and context are Nitro's to pass, never bound" begin
    k(req; q = 1, request, context) = q
    @test [p.name for p in info(k).kwargs] == [:q]
end
end

@testitem "Registration refuses a computed default, naming the parameter (#984, #979)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Json, Query

const FLAG = true
const DEFAULT_N = 50
const CALLS = Ref(0)
counted() = (CALLS[] += 1; 7)
struct RIn
    n::Int
end
make_extractor() = error("not at registration")

refusal(handler) = try
    urlpatterns(App(mod = @__MODULE__), "", path("/r", handler))
    nothing
catch e
    e
end

function refused(handler, name)
    err = refusal(handler)
    return err isa ArgumentError && occursin("parameter '$name'", err.msg) &&
           occursin("/r", err.msg) && occursin("computed", err.msg)
end

# A forwarder that runs a statement before passing its values: the refusal names every default it
# supplies, since lowering does not say which one ran it.
function refused_group(handler, names...)
    err = refusal(handler)
    return err isa ArgumentError && occursin("runs code before passing its value", err.msg) &&
           all(n -> occursin("'$n'", err.msg), names)
end

@testset "a call, control flow, a closure" begin
    CALLS[] = 0
    @test refused((req, n = counted()) -> n, :n)
    @test CALLS[] == 0
    @test refused((req, n::Int = FLAG ? 1 : 2) -> n, :n)
    @test refused((req, n::Int = abs(-3)) -> n, :n)
    @test refused((req; n::Int = length("ab")) -> n, :n)
end

# #979's items, each made moot or resolved by never computing a default.
@testset "a default holding a try is refused (#979)" begin
    @test refused((req, n::Int = try parse(Int, "x") catch; 0 end) -> n, :n)
end

@testset "a default that runs code before a literal is refused, naming its forwarder's defaults (#979)" begin
    # `check` reads `page`, so its forwarder supplies `check` alone: the refusal names it, not the
    # earlier literal `page`.
    @test refused_group((req, page::Int = 1, check::Bool = (page > 0 || error("x"); true)) -> page, :check)
    err = refusal((req, page::Int = 1, check::Bool = (page > 0 || error("x"); true)) -> page)
    @test !occursin("'page'", err.msg)
    # A default that reads no other parameter shares the forwarder that supplies them all, and every
    # keyword default is supplied by one forwarder: then each of them is named.
    @test refused_group((req, page::Int = 1, check::Bool = (FLAG || error("x"); true)) -> page, :page, :check)
    @test refused_group((req; page::Int = 1, check::Bool = (FLAG || error("x"); true)) -> page, :page, :check)
end

@testset "a default that names another parameter is not read (ordered defaults)" begin
    # Julia gives `b` the value `a` has in THIS call; reading `a`'s literal would bind it wrongly.
    @test refused((req; a::Int = 1, b::Int = a) -> b, :b)
    @test refused((req, a::Int = 1, b::Int = a) -> b, :b)
end

@testset "a recursive handler is not read as its own forwarder" begin
    rec(req, n::Int = 1) = n > 3 ? Res.send(string(n)) : rec(req, n + 1)
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/rec", rec))
    @test Nitro.text(internalrequest(app, HTTP.Request("GET", "/rec"))) == "4"
end

@testset "keywords declared after a required one" begin
    const_after(req; id::Int, n::Int = DEFAULT_N) = Res.send(string(id, " ", n))
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/k", const_after))
    @test Nitro.text(internalrequest(app, HTTP.Request("GET", "/k?id=2"))) == "2 50"
    @test Nitro.text(internalrequest(app, HTTP.Request("GET", "/k?id=2&n=3"))) == "2 3"
    @test internalrequest(app, HTTP.Request("GET", "/k")).status == 400
end

@testset "a local reassigned in a default is refused, whatever it throws (#979)" begin
    @test refused((req, n::Int = (v = 1; if FLAG; v = parse(Int, "x"); end; v)) -> n, :n)
end

@testset "a default built by a helper is refused at registration (#979, #423)" begin
    @test refused((req, body = make_extractor()) -> body, :body)
end

@testset "a closure handler's body is not read as a forwarder (#979)" begin
    cap = (req, n) -> Res.send(string(n))
    h = (req, n::Int = 3) -> cap(req, n)
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/c", h))
    @test Nitro.text(internalrequest(app, HTTP.Request("GET", "/c?n=4"))) == "4"
    @test Nitro.text(internalrequest(app, HTTP.Request("GET", "/c"))) == "3"
end

@testset "a literal of the wrong type is refused with its parameter" begin
    err = refusal((req, n::Int = "x") -> n)
    @test err isa ArgumentError
    @test occursin("parameter 'n'", err.msg) && occursin("does not convert", err.msg)
end

@testset "an untyped Symbol default stays refused by #306" begin
    err = refusal((req, order = :asc) -> order)
    @test err isa ArgumentError && occursin("Symbol", err.msg)
end

@testset "literal defaults bind when the request has none" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/l", (req, page::Int = 1, order::String = "asc", q = nothing) ->
            Res.json(Dict("page" => page, "order" => order, "q" => q))))
    @test Nitro.json(internalrequest(app, HTTP.Request("GET", "/l"))) ==
          Dict("page" => 1, "order" => "asc", "q" => nothing)
    @test Nitro.json(internalrequest(app, HTTP.Request("GET", "/l?page=3&order=desc"))) ==
          Dict("page" => 3, "order" => "desc", "q" => nothing)
    @test internalrequest(app, HTTP.Request("GET", "/l?page=x")).status == 400
end
end

@testitem "A default that configures an extractor is refused with the typed spelling (#984)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Json, Query, Cookie, Session, Claims

struct CIn
    n::Int
end
deny(req, reason) = HTTP.Response(401)
positive(x) = x.n > 0
const StrictBody = Json{CIn}
strict_body() = Json{CIn}(positive)
sid_session() = Session{CIn}("sid")
# Extractors held in constants: the default reads a global instead of building one.
const THEME_COOKIE = Cookie("ui-theme", String)
const PLAIN_JSON = Json(CIn)
const PLAIN_CLAIMS = Claims(CIn)

function refusal(handler)
    try
        urlpatterns(App(mod = @__MODULE__), "", path("/r", handler; method = "POST"))
        return nothing
    catch e
        return e
    end
end

function refused_with(handler, needles...)
    err = refusal(handler)
    err isa ArgumentError || return false
    occursin("/r", err.msg) || return false
    return all(n -> occursin(n, err.msg), needles)
end

@testset "a validator: Nitro.validate(::T)" begin
    # These constructors have no method since #992. The default is never run, so registration
    # still refuses it with the typed spelling rather than leaving a `MethodError` to the reader.
    @test refused_with((req, body = Json(CIn, positive)) -> 1, "'body'", "Nitro.validate")
    @test refused_with((req, body = Json{CIn}(positive)) -> 1, "'body'", "Nitro.validate")
    @test refused_with((req, body::Json{CIn} = Json{CIn}(x -> x.n > 0)) -> 1, "Nitro.validate")
    @test refused_with((req, q = Query(CIn, positive)) -> 1, "'q'", "Query{T}", "Nitro.validate")
    # A qualified name is matched the same way.
    @test refused_with((req, body = Nitro.Json(CIn, positive)) -> 1, "Nitro.validate")
end

@testset "a cookie name: cookie_names" begin
    @test refused_with((req, theme = Cookie("ui-theme", String)) -> 1, "theme::Cookie{T}", "cookie_names")
    @test refused_with((req, theme::Cookie{String} = Cookie("ui-theme", String)) -> 1, "cookie_names")
    @test refused_with((req, s = Session{CIn}("sid")) -> 1, "s::Session{T}", "cookie_names", "\"session\"")
end

@testset "Claims denial factories: the App or the route" begin
    @test refused_with((req, c = Claims(CIn; denied = deny)) -> 1, "'c'", "claims_denied", "App(")
    @test refused_with((req, c::Claims{CIn} = Claims{CIn}(; unauthorized = deny)) -> 1, "claims_unauthorized")
end

@testset "an untyped parameter that defaults to a plain extractor: declare the type" begin
    @test refused_with((req, body = Json{CIn}()) -> 1, "'body'", "not declared as one", "body::Json{T}")
    @test refused_with((req, q = Query(CIn)) -> 1, "'q'", "q::Query{T}")
end

@testset "an extractor parameter's computed default is refused, not dropped" begin
    @test refused_with((req, body::Json{CIn} = strict_body()) -> 1, "'body'", "computed", "Nitro.validate")
    @test refused_with((req, s::Session{CIn} = sid_session()) -> 1, "'s'", "computed", "cookie_names")
end

@testset "a concrete alias of an extractor type is matched too" begin
    @test refused_with((req, body::StrictBody = StrictBody(positive)) -> 1, "'body'", "Nitro.validate")
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/alias", (req, body::StrictBody = StrictBody()) -> Res.send(string(body.payload.n));
                              method = "POST"))
    r = internalrequest(app, HTTP.Request("POST", "/alias", ["Content-Type" => "application/json"], """{"n":4}"""))
    @test Nitro.text(r) == "4"
end

@testset "a configured default on a keyword after a required one is refused" begin
    @test refused_with((req; id::Int, body::Json{CIn} = Json{CIn}(positive)) -> 1, "'body'", "Nitro.validate")
end

@testset "an extractor held in a const is refused too, not bound without its configuration" begin
    # Before #992: an untyped parameter defaulting to `const ADMIN_ONLY = Claims(T, f)` took the
    # constant's type, and its validator was dropped, so it admitted any token whose claims bound
    # -- an authorization check gone silently (#990 refused it). Such a constant cannot be built
    # any more: no extractor constructor takes a validator.
    @test_throws MethodError Claims(CIn, c -> c.n > 100)
    @test_throws MethodError Json(CIn, positive)
    # A constant that can be built is still refused untyped, whether or not it carries
    # configuration, so it never binds as something other than what it names.
    @test refused_with((req, claims = PLAIN_CLAIMS) -> 1, "'claims'", "not declared as one")
    @test refused_with((req; claims = PLAIN_CLAIMS) -> 1, "'claims'", "not declared as one")
    @test refused_with((req, theme = THEME_COOKIE) -> 1, "'theme'", "cookie_names")
    @test refused_with((req, body = PLAIN_JSON) -> 1, "'body'", "not declared as one")
end

@testset "detection calls nothing" begin
    # The default's argument would throw if it were evaluated; registration refuses it unrun.
    @test refused_with((req, body = Json{CIn}(error("not at registration"))) -> 1, "Nitro.validate")
end

@testset "a typed parameter whose default only names the extractor is allowed" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/ok", (req, body::Json{CIn} = Json{CIn}()) -> Res.send(string(body.payload.n));
                              method = "POST"))
    r = internalrequest(app, HTTP.Request("POST", "/ok", ["Content-Type" => "application/json"], """{"n":3}"""))
    @test Nitro.text(r) == "3"
end
end
