# The names `using Nitro, HTTP` cannot resolve (#1060). Julia makes a bare name ambiguous when two
# `using`d modules export it bound to different objects, so in a module that loads both, each name in
# this set must be qualified (`Nitro.Cookie`, `HTTP.Cookie`). The docs, the skills and the examples
# therefore write `import HTTP` beside `using Nitro`, and qualify every HTTP.jl call.
#
# The set is computed from both packages' exports, never assumed: a new clash after an HTTP.jl or a
# Nitro change fails here, rather than in an application. #1060 listed four names; HTTP.jl 2.16
# defines `serve` and `getparams` but does not export them, so the computed set is two.

@testitem "using Nitro, HTTP: the names that clash are pinned, and qualifying them works (#1060)" tags=[:core] setup=[NitroCommon] begin
using Test
import HTTP
import Nitro

# `Base.isexported`, not `names(M)`: since Julia 1.11 `names` also lists names that are only
# `public`, which do not clash.
function clashes()
    out = Symbol[]
    for name in names(Nitro)
        Base.isexported(Nitro, name) || continue
        isdefined(HTTP, name) && Base.isexported(HTTP, name) || continue
        getglobal(Nitro, name) === getglobal(HTTP, name) && continue   # the same object never clashes
        push!(out, name)
    end
    return sort!(out)
end

@test clashes() == [:Cookie, :Form]

# What an application sees: in a module with both, a pinned name does not resolve bare, and every
# other name Nitro exports does (`Request`, `Response`, `serve`, `getparams`, `queryparams` …).
m = Module(:UsingBoth)
Core.eval(m, :(using Nitro, HTTP))
for name in clashes()
    @test_throws UndefVarError Core.eval(m, name)
end
for name in (:Request, :Response, :Headers, :serve, :getparams, :queryparams, :SSEEvent)
    @test Core.eval(m, name) === getglobal(Nitro, name)
end
# The fix the docs use: `import HTTP` leaves every Nitro export bare, and HTTP.jl's qualified.
m2 = Module(:ImportHTTP)
Core.eval(m2, :(using Nitro; import HTTP))
for name in clashes()
    @test Core.eval(m2, name) === getglobal(Nitro, name)
end
@test Core.eval(m2, :(HTTP.Cookie)) === HTTP.Cookie
end
