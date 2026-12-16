@testitem "Handler request injection" tags=[:handler, :network] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

port = get_free_port()
localhost = "http://$HOST:$port"

urlpatterns("",
    path("/noarg", function(;request)
        @test isa(request, HTTP.Request)
        return Res.send("Hello World")
    end, method="GET"),
    path("/params/double/{a}", function(req, a::Float64; request::HTTP.Request)
        @test isa(request, HTTP.Request)
        return Res.send("$(a*2)")
    end, method="GET"),
    path("/singlearg", function(req; request)
        @test isa(req, HTTP.Request)
        @test isa(request, HTTP.Request)
        return Res.send("Hello World")
    end, method="GET"),
)

serve(port=port, host=HOST, async=true,  show_errors=false, show_banner=false, access_log=nothing)

@testset "Handler request Injection Tests" begin

    @testset "Inject request into no arg function" begin
        response = HTTP.get("$localhost/noarg")
        @test response.status == 200
        @test text(response) == "Hello World"
    end

    @testset "Inject request into function with path params" begin
        response = HTTP.get("$localhost/params/double/5")
        @test response.status == 200
        @test text(response) == "10.0"
    end

    @testset "Inject request into function with single arg" begin
        response = HTTP.get("$localhost/singlearg")
        @test response.status == 200
        @test text(response) == "Hello World"
    end
end


terminate()
end

@testitem "Param parser is type-stable (#37)" tags=[:core, :handler] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App, create_param_parser, parse_func_params

ctx = App()

# One of every scalar strategy at once: a path param, a required query param and a
# defaulted query param.
h(req, id::Int, name::String, page::Int = 1) = "x"
parser = create_param_parser(ctx, parse_func_params("/x/{id}", h))

req = HTTP.Request("GET", "/x/7?name=bob&page=3")
Nitro.Core._state(req).params = Dict("id" => "7")

@testset "parsed params land in a concrete Tuple, not a Vector{Any}" begin
    params = parser(req)
    @test params isa Tuple
    @test !(params isa Vector)
    @test params == (7, "bob", 3)
    @test typeof(params) === Tuple{Int, String, Int}
end

@testset "the parser's return type is inferred concretely" begin
    # This is the subject of #37. The old parser filled a `Vector{Any}`, so every
    # parsed value was boxed and the downstream `func(arg, parameters...)` splat was a
    # dynamic call. A regression here shows up as `Vector{Any}` or `Any`.
    #
    # The third slot, a defaulted query param, is a plain `Int` since #984: its literal default is
    # read at registration and bound when the key is absent. Before, an absent key returned the
    # default as `param.default`, and the slot inferred `Union{Nothing, Int}`.
    inferred = Base.infer_return_type(parser, Tuple{HTTP.Request})
    @test inferred === Tuple{Int, String, Int}
end

@testset "strategies are stored concretely, never behind an abstract eltype" begin
    # The strategy container must be a concrete `Tuple`; as a `Vector{Function}` every
    # call was a dynamic dispatch, which is the other half of #37.
    strats = only(filter(f -> f isa Tuple, [getfield(parser, i) for i in 1:nfields(parser)]))
    @test strats isa Tuple
    @test isconcretetype(typeof(strats))
    @test all(isconcretetype, map(typeof, strats))
end

@testset "a handler with no bindable params parses to an empty tuple" begin
    g(req) = "y"
    p0 = create_param_parser(ctx, parse_func_params("/y", g))
    @test p0(HTTP.Request("GET", "/y")) === ()
end
end

@testitem "Param strategies take their type and their request statically (#460)" tags=[:core, :handler] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro.Core: App, create_param_parser, parse_func_params, parseparam_checked
using Nitro.Types: LazyRequest, pathparams, queryvars

# The #37 item above pins what the parser infers. These pin the two shapes that answer depends
# on, which Julia 1.13 masks: it folds `param.type` to a constant and inlines the strategies into
# the parser, so its inference is concrete either way. Julia 1.14 does neither, and the parser
# inferred `Tuple{Any, String, Any}` there, and a trimmed `GET /users/7` answered 500.
h(req, id::Int, name::String, page::Int = 1) = "x"
parser = create_param_parser(App(), parse_func_params("/x/{id}", h))
strats = only(filter(f -> f isa Tuple, [getfield(parser, i) for i in 1:nfields(parser)]))
req = HTTP.Request("GET", "/x/7?name=bob&page=3")
Nitro.Core._state(req).params = Dict("id" => "7")
L = typeof(LazyRequest(req))

# The argument each strategy's source passes as `parseparam_checked`'s type, read from its
# LOWERED code: what the source says, before inference can fold it.
function type_argument(s)
    ci = only(code_lowered(s, (L,)))
    val(x) = x isa Core.SSAValue ? val(ci.code[x.id]) : x isa GlobalRef ? getglobal(x.mod, x.name) : x
    for st in ci.code
        st isa Expr && st.head === :call && val(st.args[1]) === parseparam_checked || continue
        return val(st.args[2])
    end
    return nothing
end

@testset "each scalar strategy passes its own type parameter, not `param.type`" begin
    # The readings below index the strategies by position.
    @test typeof.(strats) == (Nitro.Core.PathParamStrategy{Int},
                              Nitro.Core.RequiredQueryParamStrategy{String},
                              Nitro.Core.QueryParamStrategy{Int})
    @test parser(req) === (7, "bob", 3)
    for s in strats
        # `T` lowers to the method's static parameter; `s.param.type` to a `getproperty` call.
        @test type_argument(s) == Expr(:static_parameter, 1)
    end
    # The behaviour reading, each strategy on its own (the #37 item reads them inlined into the
    # parser). 1.13 infers these for the field read too, since it folds it; 1.14 inferred `Any`.
    @test Base.infer_return_type(strats[1], Tuple{L}) === Int
    @test Base.infer_return_type(strats[2], Tuple{L}) === String
    @test Base.infer_return_type(strats[3], Tuple{L}) === Int   # its literal default is an `Int` (#984)
    # Where the conversion is not inlined (`Int`, not `String`), the call is a static invoke.
    @test invokes(strats[1], (L,), parseparam_checked)
    @test invokes(strats[3], (L,), parseparam_checked)
end

@testset "a LazyRequest carries its request's concrete type" begin
    @test isconcretetype(fieldtype(L, :req))
    @test LazyRequest(request = req) isa L          # the keyword form is unchanged
    # `HTTP.Request` alone is a `UnionAll`: the accessors on it then dispatched at run time.
    # Static: a resolved `:invoke` of the request method, or that method inlined, which the
    # field-backed caches of #1049 step 5a are small enough to be.
    for f in (pathparams, queryvars, Nitro.Core.Types._header_map)
        @test invokes(f, (L,), f) || isempty(dynamic_calls(f, (L,)))
        @test isempty(dynamic_calls(f, (L,)))
    end
    # The parser builds it positionally: a keyword call is static only where the compiler
    # resolves it (#856).
    @test isempty(kwcalls(parser, (typeof(req),); optimize = false, to = LazyRequest))
end
end

# #987: keyword parameters were never bound. `parse_func_params` walked only the positional ones,
# so `h(req; page = 1)` with `?page=5` ran with `page = 1`, silently. They bind now exactly like a
# positional parameter: by name, from the path then the query, with the same converters and the
# same 400, and a literal default when the request has none.
@testitem "Keyword parameters bind from the request (#987)" tags=[:core, :handler] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, Cookie
using Nitro.Core: create_param_parser, parse_func_params
using Nitro.Types: BoundKeywords

search(req; page::Int = 1) = Res.json(Dict("page" => page))
untyped(req; q = "a") = Res.send(q)
required(req; id::Int) = Res.send(string(id))
mixed(req, a::Int; b::Int = 2, request) = Res.send(string(a + b, " ", request.method))
item(req; id::Int) = Res.send("item $id")
prefs(req; theme::Cookie{String}) = Res.send(something(theme.value, "absent"))

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/search", search),
    path("/untyped", untyped),
    path("/required", required),
    path("/mixed", mixed),
    path("/items/<int:id>", item),
    path("/prefs", prefs; cookie_names = (theme = "ui-theme",)),
)
get_(t, hdrs = Pair{String,String}[]) = internalrequest(app, HTTP.Request("GET", t, hdrs))

@testset "the issue's example: ?page=5 binds 5" begin
    @test Nitro.json(get_("/search?page=5")) == Dict("page" => 5)
    @test Nitro.json(get_("/search")) == Dict("page" => 1)
    @test get_("/search?page=x").status == 400
end

@testset "an untyped keyword takes its literal's type" begin
    @test Nitro.text(get_("/untyped?q=b")) == "b"
    @test Nitro.text(get_("/untyped")) == "a"
end

@testset "a required keyword missing from the request is a 400" begin
    @test get_("/required").status == 400
    @test Nitro.text(get_("/required?id=7")) == "7"
    @test get_("/required?id=seven").status == 400
end

@testset "positional and keyword together, with an injected request" begin
    @test Nitro.text(get_("/mixed?a=1&b=5")) == "6 GET"
    @test Nitro.text(get_("/mixed?a=1")) == "3 GET"
end

@testset "a keyword binds from a path brace" begin
    @test Nitro.text(get_("/items/9")) == "item 9"
end

@testset "a keyword extractor binds too" begin
    @test Nitro.text(get_("/prefs", ["Cookie" => "ui-theme=dark"])) == "dark"
end

@testset "the keywords arrive in one concretely typed value" begin
    h(req, a::Int; b::Int = 2, c::String = "x") = a
    parser = create_param_parser(App(), parse_func_params("/k", h))
    @test Base.infer_return_type(parser, Tuple{HTTP.Request}) ===
          Tuple{Int, BoundKeywords{NamedTuple{(:b, :c), Tuple{Int, String}}}}
    @test parser(HTTP.Request("GET", "/k?a=1&c=y")) ===
          (1, BoundKeywords((b = 2, c = "y")))
end
end
