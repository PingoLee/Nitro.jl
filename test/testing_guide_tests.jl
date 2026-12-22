# `docs/src/tutorial/testing.md` is a page of tests, so the page itself is the test (#1098): every
# ```julia block of it runs here, in order, in one module. Its route-guard table is therefore a real
# one, over the app the page defines.
@testitem "The Testing page: every snippet on it runs and passes (#1098)" tags=[:core, :network] setup=[NitroCommon] begin
using Test
using Nitro

const PAGE = joinpath(pkgdir(Nitro), "docs", "src", "tutorial", "testing.md")
# A Windows checkout may give the page CRLF line endings.
page = replace(read(PAGE, String), "\r\n" => "\n")
blocks = [String(m[1]) for m in eachmatch(r"^```julia\n(.*?)^```$"ms, page)]
@test length(blocks) == count("\n```julia\n", page) >= 9
# What the page promises to show, so a rewrite that drops one of them is noticed here.
@test any(contains("const GUARDS = ["), blocks)
@test any(contains("Nitro.test_request("), blocks)
@test any(contains("Nitro.body_read!("), blocks)
@test any(contains("terminate("), blocks)

guide = Module(:TestingGuide)
for (i, block) in enumerate(blocks)
    include_string(guide, block, "testing.md, block $i")
end
@test Base.invokelatest(getglobal, guide, :GUARDS) isa Vector
end
