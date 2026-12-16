@testitem "internalrequest from an abstractly typed caller infers no pipeline (#737)" tags=[:core, :middleware] begin
using Test
using HTTP
using Nitro
import Nitro: App, path, text, urlpatterns

# The pipeline `internalrequest` builds is fully typed (#572). A caller whose request was inferred
# as the abstract `Request` (a closure over a global, a struct field, an unspecialized helper) used
# to infer every layer of it for that abstract type the first time it compiled: 75-170 ms, where a
# concrete request reused what was compiled already, and `_run_pipeline` stopped that inference at
# one dynamic call. Since #1049 step 5b `Request` is one concrete type: there is no abstract request
# left to infer for, and the barrier went. These pin that an unspecialized caller compiles the very
# layer instance a served request uses.
#
# A global middleware layer of this item's own type is one that nothing else in the suite can have
# compiled, so it reads this item's caller only.
struct Issue737Layer{H} <: Function
    handler::H
end
(l::Issue737Layer)(req::Request) = l.handler(req)
issue737_layer(handler) = Issue737Layer(handler)

const APP737 = App()
urlpatterns(APP737, "", path("/737", (req::Request) -> Res.send("737"); method = "GET"))

# Unspecialized: before #1049 step 5b this compiled for an abstract `Request`.
abstract_hit(@nospecialize(r::Request)) =
    Nitro.Core.internalrequest(APP737, r; middleware = (issue737_layer,))

layer_instances() = [mi for m in methods(Issue737Layer(identity)) for mi in Base.specializations(m)
                     if mi isa Core.MethodInstance]

@testset "compiling the unspecialized caller infers the layer for the one concrete request" begin
    @test precompile(abstract_hit, (Request,)) && isconcretetype(Request)
    @test all(mi -> mi.specTypes.parameters[2] === Request, layer_instances())
end

@testset "the call itself still runs the whole pipeline" begin
    res = abstract_hit(Request("GET", "/737"))
    @test res.status == 200 && text(res) == "737"
    # A request with a body is the same type (until #1049 step 5b it took the barrier's dynamic call).
    res = abstract_hit(Request("GET", "/737", [], "a body"))
    @test res.status == 200 && text(res) == "737"
    # The layer ran, at the request's concrete type.
    @test any(mi -> isconcretetype(mi.specTypes.parameters[2]),
              [mi for m in methods(Issue737Layer(identity)) for mi in Base.specializations(m)
               if mi isa Core.MethodInstance])
end
end
