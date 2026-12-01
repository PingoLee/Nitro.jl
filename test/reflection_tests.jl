@testitem "Reflection self-reference matching" tags=[:core] setup=[NitroCommon] begin
using Base: @kwdef
using Test
using Nitro
using Nitro.Core.Reflection: splitdef

# Regression coverage for how `Reflection.reconstruct` tells a handler's self-reference
# apart from its default values. It used to match lowered *names*: first a substring
# test over the stringified, module-qualified node (testitem module `##Extractors#360`
# swallowed anonymous handler `#36`'s defaults), then exact gensym token shapes -- which
# Julia 1.12 broke by naming a closure written in `f`'s default arguments `#f##0#f##1`
# (#423). It now goes by position: only the forwarded call's callee is the self-reference.

@kwdef struct RSample
    limit::Int
    skip::Int = 33
end

extractor_default(f, name) = only(filter(p -> p.name == name, splitdef(f, start = 2).sig))

# A closure in a NAMED function's default argument -- named `#named_predicate##0#…` on 1.12.
named_predicate(req, q = Query{RSample}(s -> s.limit > 5)) = q
named_type_predicate(req, body = Json(RSample, s -> s.limit > 5)) = body
named_bare(req, q = Query{RSample}()) = q
named_with_kwargs(req, q = Query{RSample}(s -> s.limit > 5); n = 3) = q

@testset "named handler keeps a closure-bearing extractor default (#423)" begin
    for (f, name, X) in ((named_predicate, :q, Query), (named_type_predicate, :body, Json),
                         (named_with_kwargs, :q, Query))
        p = extractor_default(f, name)
        @test p.hasdefault
        @test p.type <: X
        @test p.default.validate isa Function
    end
    @test extractor_default(named_with_kwargs, :n).default == 3
end

@testset "a bare X{T}() default binds (#423)" begin
    p = extractor_default(named_bare, :q)
    @test p.hasdefault
    @test p.type == Query{RSample}
    @test isnothing(p.default.validate)
end

@testset "anonymous handler with kwargs keeps its defaults" begin
    handler = function (req, q = Query{RSample}(s -> s.limit > 5); n = 3)
        return q
    end
    @test extractor_default(handler, :q).hasdefault
    @test extractor_default(handler, :n).default == 3
end

# A default that cannot be evaluated at registration must hold its slot: defaults are
# mapped to names by position, so dropping it shifted `c`'s default onto `b`.
positional(req, a, b = a + 1, c = 5) = c
throwing(req, a = error("not at registration"), c = 5) = c

@testset "an unevaluable default does not shift later ones" begin
    for f in (positional, throwing)
        @test extractor_default(f, :c).hasdefault
        @test extractor_default(f, :c).default == 5
    end
    @test !extractor_default(positional, :b).hasdefault
    @test !extractor_default(throwing, :a).hasdefault
    @test isempty(splitdef(positional, start = 2).unevaluable)   # refers to a param, not an extractor
    @test !splitdef(throwing, start = 2).unevaluable[:a].builds_extractor
end

# A closure's captured variable reaches a default through `#self#`, which is not a parameter.
captured_factory(lim) = function (req, q = Query{RSample}(s -> s.limit < lim); n = lim)
    return q
end

@testset "a default that uses a captured variable evaluates" begin
    handler = captured_factory(7)
    q = extractor_default(handler, :q)
    @test q.hasdefault
    @test q.default.validate(RSample(limit = 6))
    @test !q.default.validate(RSample(limit = 7))
    @test extractor_default(handler, :n).default == 7
    @test isempty(splitdef(handler, start = 2).unevaluable)
end

unevaluable_extractor(req, q = Query{RSample}("x", "y")) = q
captures_param(req, n::Int, q = Query{RSample}(s -> s.limit < n)) = q

@testset "an unevaluable extractor default is reported, not dropped (#423)" begin
    for (f, name) in ((unevaluable_extractor, :q), (captures_param, :q))
        info = splitdef(f, start = 2)
        @test !info.sig_map[name].hasdefault
        @test info.unevaluable[name].builds_extractor
    end
end

# Integration: the default must survive when another symbol in the default
# expression CONTAINS the handler's name as a substring. With the old check,
# `sample_guard_fn` matched handler `sample_guard` and the Header default was
# dropped (handler then 500s at request time as a missing query param).
sample_guard_fn(s) = s.limit > 5
function sample_guard(req, headers = Header(RSample, sample_guard_fn))
    return headers.payload
end

@testset "default survives substring-colliding names" begin
    info = splitdef(sample_guard, start = 2)
    p = only(filter(p -> p.name == :headers, info.sig))
    @test p.hasdefault
    @test p.type <: Header
end

# The plain anonymous-handler case (mirrors extractor_tests' /headers route).
@testset "anonymous handler keeps extractor default" begin
    handler = function (req, headers = Header(RSample, s -> s.limit > 5))
        return headers.payload
    end
    info = splitdef(handler, start = 2)
    p = only(filter(p -> p.name == :headers, info.sig))
    @test p.hasdefault
    @test p.type <: Header
end

end # @testitem

@testitem "Reflection evaluates a default by walking it, never with eval (#971)" tags=[:core] setup=[NitroCommon] begin
using Base: @kwdef
using Test
using Nitro
using Nitro.Core: Reflection
using Nitro.Core.Reflection: builds_extractor, _interpret, NotInterpretable, reconstruct, splitdef

# A default used to be evaluated with a bare `eval`, into `Nitro.Core.Reflection`. While another
# package precompiles that module is closed, so every evaluation threw, and `builds_extractor`
# answered `false` for the same reason: an untyped `body = Json{T}(f)` bound as a required query
# parameter, silently. `test/precompiled_defaults_tests.jl` holds the precompiling packages; this
# item pins the pieces.

@kwdef struct WSample
    limit::Int = 1
end
check_limit(s) = s.limit > 5

here(name) = GlobalRef(@__MODULE__, name)
applied(X, T) = Expr(:call, GlobalRef(Core, :apply_type), GlobalRef(Nitro, X), here(T))

@testset "builds_extractor resolves the callee, and only the callee" begin
    @test builds_extractor(Expr(:call, applied(:Query, :WSample), here(:check_limit)))   # Query{T}(f)
    @test builds_extractor(Expr(:call, GlobalRef(Nitro, :Json), here(:WSample), here(:check_limit)))   # Json(T, f)
    @test builds_extractor(Expr(:call, applied(:Json, :WSample), here(:check_limit)))    # Json{T}(f)
    # `X(T; k = v)` lowers to `Core.kwcall(nt, X, T)`: the extractor is the third argument.
    @test builds_extractor(Expr(:call, GlobalRef(Core, :kwcall), (; k = 2), GlobalRef(Nitro, :Json), here(:WSample)))
    @test !builds_extractor(Expr(:call, GlobalRef(Base, :+), 1, 2))
    @test !builds_extractor(Expr(:call, GlobalRef(Base, :error), "never called"))
    @test !builds_extractor(42)
    # A callee it cannot resolve might be an extractor, so it counts as one: registration refuses.
    @test builds_extractor(Expr(:call, Core.SlotNumber(3), 1))            # another parameter
    @test builds_extractor(Expr(:call, here(:no_such_callee_971), 1))     # an undefined name
    @test builds_extractor(Expr(:call, applied(:Query, :NoSuchType971)))  # `Query{NoSuchType971}()`
end

@testset "no eval is reached" begin
    body, body_types = keyword_body(reconstruct, (Core.CodeInfo,))
    for (f, types) in ((builds_extractor, (Expr,)), (_interpret, (Expr,)), (body, body_types))
        @test !calls_to(f, types, Reflection.eval)
        @test !calls_to(f, types, Core.eval)
    end
end

adder(n) = x -> x + n

@testset "_interpret, node by node" begin
    @test _interpret(GlobalRef(Base, :pi)) === pi
    @test _interpret(QuoteNode(:sym)) === :sym
    @test _interpret(3) === 3
    @test _interpret((:k,)) === (:k,)
    @test _interpret(Expr(:call, GlobalRef(Base, :+), 1, Expr(:call, GlobalRef(Base, :*), 2, 3))) === 7
    @test _interpret(Expr(:call, applied(:Query, :WSample), here(:check_limit))) isa Query{WSample}
    # A closure in a default is `slot = %new(closure type, captures...)`.
    plain = x -> x + 1
    @test _interpret(Expr(:new, QuoteNode(typeof(plain))))(1) == 2
    closure = typeof(adder(0))
    @test _interpret(Expr(:new, QuoteNode(closure), 5))(1) == 6
    @test_throws TypeError _interpret(Expr(:new, QuoteNode(closure), "five"))   # a capture's type is checked
    @test_throws NotInterpretable _interpret(Expr(:new, QuoteNode(closure)))    # a capture missing
    @test_throws NotInterpretable _interpret(Expr(:new, QuoteNode(WSample), 3)) # not a closure
    # A call that throws propagates, so a default that throws is reported with its own error.
    @test_throws ErrorException _interpret(Expr(:call, GlobalRef(Base, :error), "boom"))
    for node in (Expr(:foreigncall, QuoteNode(:jl_gc_collect), Cvoid, Core.svec()), Expr(:static_parameter, 1),
                 Core.SlotNumber(2), Core.SSAValue(1), :name)
        @test_throws NotInterpretable _interpret(node)
    end
    @test occursin("not evaluated", sprint(showerror, NotInterpretable("a `foreigncall` expression")))
    # A quoted expression is copied, so a default's value is never shared with the lowered code.
    quoted = :(a + b)
    copied = _interpret(Expr(:copyast, QuoteNode(quoted)))
    @test copied == quoted && copied !== quoted
end

quoted_default(req, ex = :(a + b)) = ex
local_slot(req, body = (v = Json{NoSuchType971}(check_limit); v)) = body
required_keyword(req; n) = n
# Both branches of a ternary assign one slot; the one that throws must not discard the other's value.
ternary_default(req, page = isodd(1) ? 20 : parse(Int, "x")) = page

@testset "a default that goes through a local slot" begin
    p = only(filter(p -> p.name == :ex, splitdef(quoted_default, start = 2).sig))
    @test p.hasdefault && p.default == :(a + b)
    # An extractor whose local assignment threw is reported, not lost as a query parameter.
    info = splitdef(local_slot, start = 2)
    @test !info.sig_map[:body].hasdefault
    @test info.unevaluable[:body].builds_extractor
    @test occursin("NoSuchType971", info.unevaluable[:body].message)
    p = only(filter(p -> p.name == :page, splitdef(ternary_default, start = 2).sig))
    @test p.hasdefault && p.default == 20
    # A required keyword is still a keyword without a default, not an unevaluable one.
    info = splitdef(required_keyword, start = 2)
    @test !info.sig_map[:n].hasdefault
    @test isempty(info.unevaluable)
end

calls_param(req, f, q = f(1)) = q
undefined_callee(req, q = Query{NoSuchType971}()) = q

@testset "an extractor default that cannot be resolved is refused at registration" begin
    for (route, handler) in (("/calls-param", calls_param), ("/undefined-callee", undefined_callee))
        app = App()
        err = try
            urlpatterns(app, "", path(route, handler))
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("'q'", err.msg) && occursin(route, err.msg)
    end
end

end # @testitem
