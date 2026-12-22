@testitem "juliac internals contract" tags=[:core] setup=[NitroCommon] begin
using Test
import Nitro

# ── Canary for Nitro's coupling to Base's compiled-image surface (#718) ─────────────────────
#
# `RouteEndpoint` (src/routeendpoint.jl) is the one erasure point per route that lets a request
# through `juliac --trim=safe`. In a `--trim` build its registration makes three calls into Base
# that no stable API covers, and the request path makes one into libc:
#
#   • `Base._ccallable(name::String, rt::Type, sigt::Type)` — `@ccallable`'s function form: exports
#       a method under a C symbol. Undocumented and underscore-prefixed. Nitro relies on two of its
#       refusals as well as on its success: it looks the method up by its EXACT signature (not by
#       dispatch), and it refuses an argument type that is not concrete. That is why the endpoint
#       `Core.eval`s one concrete thunk method per chain type, and why the thunk takes `Ptr{Cvoid}`s.
#   • `Base.Experimental.entrypoint(f, argtypes::Tuple)` — roots a specialization in a trimmed image.
#       Experimental. On 1.12 it calls `jl_add_entrypoint` unconditionally; on 1.13 it does so only
#       while generating output. Either way it must accept the call shape below outside a build.
#   • `Base.JLOptions().trim` — how registration knows it is running inside a `--trim` build.
#   • `Base.Libc.Libdl.dlsym_e` on `cglobal(:jl_exe_handle)` — how the first call in a trimmed image
#       finds the exported thunk again, since an image does not keep a pointer. Julia's own `jl_dlsym`,
#       so it works where libc's `dlsym` does not exist (Windows). A symbol `_ccallable` registers
#       OUTSIDE a build is not in the executable's table, which is why the JIT never takes that path.
#
# Every assertion here is about what Nitro calls, in the shape it calls it. Must pass on Julia
# 1.13, which CI runs and which the trimmed build is measured with (JuliaC). A failure means
# the trimmed path needs re-checking with `bench/juliac/build.sh` on the new release before
# anything else; docs/design/juliac-trim.md §3.2.

const T = Nitro.Core.Types

@testset "the methods Nitro calls exist with the signatures it calls" begin
    @test hasmethod(Base._ccallable, Tuple{String, Type, Type})
    @test hasmethod(Base.Experimental.entrypoint, Tuple{Any, Tuple})
    @test hasfield(Base.JLOptions, :trim)
    @test Base.JLOptions().trim isa Integer
    # The JIT that runs this suite is not a `--trim` build, so nothing was exported and the
    # endpoint's branch is the direct call.
    @test Base.JLOptions().trim == 0
    @test T._trimmed() === false
end

# A thunk shaped like `EndpointThunk{C,R}`, with its concrete method defined the way
# `_export_thunk` defines one. A local type, so nothing here touches Nitro's own export table.
struct ContractThunk{C} end
_contract_body(::Type{C}, a::Ptr{Cvoid}, b::Ptr{Cvoid}, c::Ptr{Cvoid}) where {C} = nothing
(::ContractThunk{C})(a::Ptr{Cvoid}, b::Ptr{Cvoid}, c::Ptr{Cvoid}) where {C} = _contract_body(C, a, b, c)
(::ContractThunk{Int})(a::Ptr{Cvoid}, b::Ptr{Cvoid}, c::Ptr{Cvoid}) = _contract_body(Int, a, b, c)
const ARGS3 = (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})

@testset "entrypoint accepts the call shape outside a build" begin
    # Its return value differs by release (1.12: `jl_add_entrypoint`'s `Int32`; 1.13: `nothing`
    # outside a build), and Nitro ignores it. Only that it accepts the call is pinned.
    @test (Base.Experimental.entrypoint(ContractThunk{Int}(), ARGS3); true)
end

@testset "_ccallable exports a concrete method, and refuses what Nitro works around" begin
    sig(C, args...) = Tuple{ContractThunk{C}, args...}
    @test Base._ccallable("nitro_contract_concrete", Cvoid, sig(Int, ARGS3...)) === nothing
    # Exact signature, not dispatch: `ContractThunk{Float64}` is covered by the `where {C}`
    # method, and that does not count. This refusal is why `_export_thunk` `Core.eval`s.
    err = try
        Base._ccallable("nitro_contract_generic", Cvoid, sig(Float64, ARGS3...)); nothing
    catch e
        e
    end
    @test err isa ErrorException && occursin("could not find requested method", err.msg)
    # Concrete C argument types only: this refusal is why the thunk takes three `Ptr{Cvoid}`s
    # and the caller passes `Any`s through `ccall`.
    err = try
        Base._ccallable("nitro_contract_any", Cvoid, Tuple{ContractThunk{Int}, Any, Ptr{Cvoid}, Ptr{Cvoid}})
        nothing
    catch e
        e
    end
    @test err isa ErrorException && occursin("must be concrete", err.msg)
end

@testset "the image lookup finds no symbol exported outside a build" begin
    @test hasmethod(Base.Libc.Libdl.dlsym_e, Tuple{Ptr{Cvoid}, String})
    @test unsafe_load(cglobal(:jl_exe_handle, Ptr{Cvoid})) != C_NULL
    @test T._image_symbol("nitro_contract_concrete") == C_NULL
    # ...so a trimmed-image call that finds no code says so, rather than calling NULL.
    ep = T.RouteEndpoint((req) -> "never", "nitro_contract_missing", nothing, C_NULL)
    err = try
        T._endpoint_fptr!(ep); nothing
    catch e
        e
    end
    @test err isa ErrorException && occursin("register routes at top level", err.msg)
end

# `LifecycleThunk{L}` (#719) is exported the same way, with a `Cint` in the middle: concrete, so
# `_ccallable` takes it.
struct ContractLifecycleThunk{L} end
(::ContractLifecycleThunk{Int})(a::Ptr{Cvoid}, up::Cint, c::Ptr{Cvoid}) = nothing

@testset "_ccallable exports the lifecycle thunk's shape" begin
    @test Base._ccallable("nitro_contract_lifecycle", Cvoid,
                          Tuple{ContractLifecycleThunk{Int}, Ptr{Cvoid}, Cint, Ptr{Cvoid}}) === nothing
    @test (Base.Experimental.entrypoint(ContractLifecycleThunk{Int}(), (Ptr{Cvoid}, Cint, Ptr{Cvoid})); true)
    # A lifecycle entry with no code in this process is refused, never called through `C_NULL`.
    lm = Nitro.Core.LifecycleMiddleware(middleware = h -> h, on_startup = () -> nothing)
    for sym in ("", "nitro_contract_lifecycle_missing")
        e = T.LifecycleEntry(lm, sym, C_NULL, C_NULL)
        err = try
            T._lifecycle_fptr!(e); nothing
        catch caught
            caught
        end
        @test err isa ErrorException && occursin("no code for this lifecycle middleware", err.msg)
    end
end

@testset "the error renderer's thunk, called as a trimmed image calls it (#1096)" begin
    info = Nitro.ErrorInfo(404, :api_error, "gone", nothing)
    req = Nitro.Request("GET", "/x")
    through(f) = let r = T.ErrorRenderer(f), out = Ref{Any}(info)
        GC.@preserve r req out T._renderer_thunk(typeof(f), pointer_from_objref(r),
            pointer_from_objref(req), pointer_from_objref(out))
        out[]
    end
    # The info goes in through the output cell and the result comes back in it.
    @test through((q, i) -> (q === req, i.status, i.message)) == (true, 404, "gone")
    # An exception is carried across, never unwound through the foreign frame.
    failed = through((q, i) -> error("broke"))
    @test failed isa T.EndpointFailure && failed.err isa ErrorException
    # Nothing is exported outside a build, and a renderer with no code there is refused.
    @test T.ErrorRenderer((q, i) -> nothing).sym == ""
    for sym in ("", "nitro_contract_renderer_missing")
        err = try
            T._renderer_fptr!(T.ErrorRenderer((q, i) -> nothing, sym, C_NULL)); nothing
        catch caught
            caught
        end
        @test err isa ErrorException && occursin("no code for this app's error_response", err.msg)
    end
end
end

@testitem "juliac: the server handle's foreign calls" tags=[:core, :network] setup=[NitroCommon] begin
using Test
import Nitro

# ── `ServerHandle` (src/context.jl), which keeps `Service.server` concrete ─────────────────────
#
# In a trimmed build each call through the handle is a `ccall` to a static `@cfunction` that
# `ServerHandle(server)` takes where the server's type `S` is concrete: an argument declared
# `Ref{S}` on the shim's side and passed as `Any` on the caller's, an `Any` result, and a shim that
# hands an exception back instead of letting it unwind through the foreign frame. A failure means
# the trimmed path needs re-checking with `bench/juliac/build.sh`; docs/design/juliac-trim.md §3.3.

const AC = Nitro.Core.AppContext

# The server the handle holds: Nitro's own HTTP/1.1 loop since #1021 step 9 (HTTP.jl's too until then).
@testset "under the JIT the handle holds only the server" begin
    app = Nitro.Core.App()
    try
        server = Nitro.serve(app; host = "127.0.0.1", port = get_free_port(), async = true,
                             show_banner = false, access_log = false)
        h = app.service.server[]
        @test h isa AC.ServerHandle && h.server === server
        @test h.isopen_c == C_NULL && h.wait_c == C_NULL && h.close_c == C_NULL
        @test isopen(app.service)
    finally
        Nitro.Core.terminate(app)
    end
    @test isnothing(app.service.server[])
end

# The trimmed branches themselves, in a child: `_trimmed()` is redefined to `true` there, as a
# `--trim` build's route registration redefines it, which would flip every `RouteEndpoint` in this
# process to its `ccall` path. The child registers no route and sends no request, so only the
# server handle takes it: `serve` builds it through the real constructor, and `isopen`, `wait`
# and `close(::Service)` make the real `ccall`s.
@testset "the trimmed branches make their foreign calls" begin
    serve_call = "Nitro.serve"
    script = """
    import Nitro
    const AC = Nitro.Core.AppContext
    Core.eval(Nitro.Core.Types, :(_trimmed() = true))
    app = Nitro.Core.App()
    server = $(serve_call)(app; host = "127.0.0.1", port = $(get_free_port()), async = true,
                         show_banner = false, access_log = false)
    h = app.service.server[]
    println("PTRS=", h.server === server && h.isopen_c != C_NULL && h.wait_c != C_NULL && h.close_c != C_NULL)
    println("OPEN=", isopen(app.service))
    # A throw inside the shim comes back as a value and is thrown again here, as itself.
    neg = try close(app.service; timeout = -1); "none" catch e; e isa ArgumentError ? "ArgumentError" : string(typeof(e)) end
    println("NEGATIVE=", neg, " ", app.service.server[] === h, " ", isopen(app.service))
    # A wait parked inside the foreign frame, then a graceful shutdown, which spawns its drain and
    # parks in `timedwait` inside another one.
    w = @async wait(app.service)
    sleep(0.5)
    println("PARKED=", istaskstarted(w) && !istaskdone(w))
    close(app.service; timeout = 5)
    println("CLOSED=", isnothing(app.service.server[]), " ", !isopen(server))
    println("WAITED=", fetch(w) === nothing)
    # A handle without pointers is refused, never called through `C_NULL`.
    bare = AC.ServerHandle(server, C_NULL, C_NULL, C_NULL)
    println("BARE=", try isopen(bare); "called" catch e; e isa ErrorException ? "refused" : "other" end)
    """
    cmd = `$(Base.julia_cmd()) --code-coverage=none --project=$(Base.active_project()) --startup-file=no -e $script`
    out, err = IOBuffer(), IOBuffer()
    p = run(pipeline(ignorestatus(cmd); stdout = out, stderr = err))
    out, err = String(take!(out)), String(take!(err))
    @test (p.exitcode, p.termsignal) == (0, 0) || (out, last(err, 2000))
    for line in ("PTRS=true", "OPEN=true", "NEGATIVE=ArgumentError true true", "PARKED=true",
                 "CLOSED=true true", "WAITED=true", "BARE=refused")
        @test occursin(line, out) || (line, out)
    end
end
end

@testitem "juliac: the lifecycle hooks' foreign calls, and Revise refused" tags=[:core, :network] setup=[NitroCommon] begin
using Test
import Nitro

# ── `LifecycleEntry` (src/routeendpoint.jl), which keeps the lifecycle registry concrete (#719) ──
#
# In a trimmed build a serve-owned entry's hooks are a `ccall` to a static `@cfunction` that
# `serve_lifecycle_entry` takes where the middleware's type is concrete: `Ref{L}` and a `Cint` on
# the shim's side, `Any` and a `Cint` on the caller's, an `Any` result. A route-owned entry's are a
# thunk exported while the image is built, which this process, not being a build, cannot export.
# docs/design/juliac-trim.md §3.4.

const T = Nitro.Core.Types
const RH = Nitro.Core.RouterHOF

@testset "under the JIT an entry holds no pointer and calls the hook directly" begin
    up = Ref(0)
    lm = Nitro.Core.LifecycleMiddleware(middleware = h -> h, on_startup = () -> (up[] += 1))
    app = Nitro.Core.App()
    RH.register_serve_lifecycle!(app, (lm,))
    RH.register_route_lifecycle!(app, Any[Nitro.Core.LifecycleMiddleware(middleware = h -> h)])
    route_lf, serve_lf = RH.lifecycle_snapshot(app)
    for e in (only(route_lf), only(serve_lf))
        @test e isa T.LifecycleEntry && e.sym == "" && e.shim == C_NULL && e.thunk == C_NULL
    end
    @test only(serve_lf).mw === lm
    @test T.startup(only(serve_lf)) === nothing && up[] == 1
    @test T.stopped(only(serve_lf)) === nothing && up[] == 1     # no `on_stopped`: a no-op
end

# The trimmed branches, in a child with `_trimmed()` redefined to `true` (see the server handle's
# item above for why a child). It registers no route.
@testset "the trimmed branches make their foreign calls" begin
    script = """
    import Nitro
    const T = Nitro.Core.Types
    const RH = Nitro.Core.RouterHOF
    using Nitro.Core: LifecycleMiddleware, App, startup, shutdown, stopped
    Core.eval(T, :(_trimmed() = true))
    up, down, gone = Ref(0), Ref(0), Ref(0)
    lm = LifecycleMiddleware(middleware = h -> h, on_startup = () -> (up[] += 1),
                             on_shutdown = () -> (down[] += 1), on_stopped = () -> (gone[] += 1))
    boom = LifecycleMiddleware(middleware = h -> h, on_startup = () -> error("hook failed"))
    intr = LifecycleMiddleware(middleware = h -> h, on_startup = () -> throw(InterruptException()))
    app = App()
    RH.register_serve_lifecycle!(app, (lm, boom, intr, h -> h))
    _, s = RH.lifecycle_snapshot(app)
    println("PTRS=", length(s) == 3 && all(e -> e.shim != C_NULL && e.sym == "", s))
    println("UP=", startup(s[1]) === nothing, " ", up[])
    # A hook's own throw is logged and swallowed by `startup`, on the far side of the foreign frame.
    println("BOOM=", startup(s[2]) === nothing)
    # An interrupt comes back as a value, as it does from a direct call (#185).
    println("INTERRUPT=", startup(s[3]) isa InterruptException)
    println("DOWN=", shutdown(s[1]) === nothing, " ", down[])
    # The post-drain phase is the third code through the same `Cint` (#161), and only it runs.
    println("STOPPED=", stopped(s[1]) === nothing, " ", gone[], " ", up[], " ", down[])
    # A `Vector` member has no compiled hooks in an image, so it is refused.
    vec = try RH.register_serve_lifecycle!(App(), Any[lm]); "accepted" catch e; e isa ArgumentError ? "refused" : "other" end
    println("VECTOR=", vec)
    # A route-owned entry gets its thunk only from a `--trim` build; this process is not one, so
    # registration refuses it, before the registry changes, rather than `startserver` later.
    app2 = App()
    route = try RH.register_route_lifecycle!(app2, Any[lm]); "registered" catch e; e isa ArgumentError ? "refused" : "other" end
    println("ROUTE=", route, " ", isempty(RH.lifecycle_snapshot(app2)[1]))
    # End to end: `serve` registers the tuple and starts it, `terminate` stops it, both by `ccall`.
    up[] = 0; down[] = 0; gone[] = 0
    app3 = App()
    Nitro.serve(app3; middleware = (lm,), host = "127.0.0.1", port = $(get_free_port()), async = true,
                show_banner = false, access_log = false)
    Nitro.Core.terminate(app3)
    println("SERVE=", up[], " ", down[], " ", gone[])
    # Revise is refused, before anything starts: a trimmed image cannot make its `invokelatest`.
    # The refusal leaves `serve` as the value-free `LoggedException` a trimmed image gets (#749),
    # which keeps an `ArgumentError`'s message.
    rev = try
        Nitro.serve(App(); revise = :lazy, host = "127.0.0.1", port = $(get_free_port()), async = true,
                    show_banner = false, access_log = false)
        "served"
    catch e
        e isa Nitro.Errors.LoggedException && e.type === :ArgumentError &&
            occursin("trimmed build", e.text) ? "refused" : string(typeof(e))
    end
    println("REVISE=", rev)
    """
    cmd = `$(Base.julia_cmd()) --code-coverage=none --project=$(Base.active_project()) --startup-file=no -e $script`
    out, err = IOBuffer(), IOBuffer()
    p = run(pipeline(ignorestatus(cmd); stdout = out, stderr = err))
    out, err = String(take!(out)), String(take!(err))
    @test (p.exitcode, p.termsignal) == (0, 0) || (out, last(err, 2000))
    for line in ("PTRS=true", "UP=true 1", "BOOM=true", "INTERRUPT=true", "DOWN=true 1",
                 "STOPPED=true 1 1 1", "VECTOR=refused", "ROUTE=refused true", "SERVE=1 1 1",
                 "REVISE=refused")
        @test occursin(line, out) || (line, out)
    end
end
end

@testitem "juliac: an error leaving serve in an executable carries no values (#749, #752)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
import Nitro
import Sockets
import HTTP      # a test dependency: only to check the error is not HTTP.jl's

# ── `_rethrow_value_free` (src/methods.jl) and `_value_free` (src/errors.jl) ────────────────────
#
# In a juliac executable, trimmed or not, an exception that escapes `main` is printed by the
# runtime's `jl_static_show`, which walks raw fields and calls no `show` method: a `SecretString`'s
# mask does not apply. So there `serve` rethrows a `LoggedException` built without the original's
# values. `sprint(dump, x)` is the raw walk here: it prints every field, as the static printer
# does. The executables themselves are checked by `bench/juliac/fatal_check.sh`.

const E = Nitro.Core.Errors

struct StartupFailed{T} <: Exception
    value::T
end

@testset "_value_free keeps the type's name and a plain message, nothing else" begin
    key = "S3NT1NEL-key"
    sec = Nitro.SecretString("S3NT1NEL-secret")
    held = () -> (key, sec)
    me = MethodError(identity, (held, 1))
    # The original is what the static printer would walk: both sentinels are in it.
    @test occursin("S3NT1NEL-key", sprint(dump, me)) && occursin("S3NT1NEL-secret", sprint(dump, me))
    for e in (me, StartupFailed(held), StartupFailed((sec,)))
        lf = E._value_free(e)
        @test lf isa E.LoggedException
        @test lf.type === nameof(typeof(e))
        for s in (sprint(dump, lf), repr(lf), string(lf), sprint(showerror, lf))
            @test !occursin("S3NT1NEL", s)
        end
        @test occursin(string(lf.type), lf.text)
    end
    @test E._value_free(ArgumentError("bad value")).text == "ArgumentError: bad value"
    @test E._value_free(ErrorException("failed")).text == "ErrorException: failed"
    # A failed bind reaches `serve` as this, with only the address in it.
    @test E._value_free(Nitro.AddressInUseError("127.0.0.1:8080")).text ==
          "AddressInUseError: address already in use: 127.0.0.1:8080"
    # A message that is not a `String` could be any `AbstractString`; it is withheld.
    sub = E._value_free(ArgumentError(SubString("S3NT1NEL-sub", 1, 12)))
    @test sub.type === :ArgumentError && !occursin("S3NT1NEL", sub.text)
    lf = E.LoggedException(:KeyError, "KeyError: key not found")
    @test E._value_free(lf) === lf
end

fail_on_fold(handler) = throw(StartupFailed(handler))

@testset "under the JIT, serve rethrows the original" begin
    # Neither gate is set here: this process is not a juliac executable (#752).
    @test Nitro.Core.Types._trimmed() === false
    @test Nitro._juliac_executable() === false
    app = Nitro.Core.App()
    err = try
        Nitro.serve(app; middleware = (fail_on_fold,), host = "127.0.0.1", port = get_free_port(),
                    show_banner = false, access_log = false)
        nothing
    catch e
        e
    end
    @test err isa StartupFailed
    @test !isopen(app.service)
    # A port already in use is a `Nitro.AddressInUseError` (#1049 step 2), which an app can catch
    # by type, with the address it tried.
    held = Sockets.listen(Sockets.IPv4("127.0.0.1"), 0)
    busy_app = Nitro.Core.App()
    try
        port = Int(Sockets.getsockname(held)[2])
        busy = try
            Nitro.serve(busy_app; host = "127.0.0.1", port, async = true, show_banner = false,
                        access_log = false)
            nothing
        catch e
            e
        end
        @test busy isa Nitro.AddressInUseError
        @test busy isa Nitro.AddressInUseError && busy.address == "127.0.0.1:$port"
        @test !(busy isa HTTP.AddressInUseError)
    finally
        # Should the bind ever succeed, the server must not outlive this item.
        isopen(busy_app.service) && Nitro.Core.terminate(busy_app)
        close(held)
    end
end

# `startup_failure_text` (src/errors.jl) is what the deployment recipe prints: the same value-free
# text, for every shape `_value_free` handles, and never a value the exception holds.
@testset "startup_failure_text carries no value (#752)" begin
    key = "S3NT1NEL-key"
    sec = Nitro.SecretString("S3NT1NEL-secret")
    held = () -> (key, sec)
    shapes = (MethodError(identity, (held, 1)), StartupFailed(held), StartupFailed((sec,)),
              ArgumentError(SubString("S3NT1NEL-sub", 1, 12)), KeyError(key),
              ErrorException("failed"), Nitro.AddressInUseError("127.0.0.1:8080"),
              E.LoggedException(:KeyError, "KeyError: withheld"))
    for e in shapes
        text = Nitro.startup_failure_text(e)
        @test text isa String
        @test !occursin("S3NT1NEL", text)
        @test text == E._value_free(e).text
        @test startswith(text, string(e isa E.LoggedException ? e.type : nameof(typeof(e))))
    end
    @test Nitro.startup_failure_text(ArgumentError("bad value")) == "ArgumentError: bad value"
    @test Nitro.startup_failure_text(Nitro.AddressInUseError("127.0.0.1:8080")) ==
          "AddressInUseError: address already in use: 127.0.0.1:8080"
    # Public, not exported, and the type the recipe matches on is public with it.
    @test Base.ispublic(Nitro, :startup_failure_text) && !Base.isexported(Nitro, :startup_failure_text)
    @test Base.ispublic(Nitro.Errors, :LoggedException) && !Base.isexported(Nitro.Errors, :LoggedException)
    # `AddressInUseError` likewise (#1049 step 2): `Nitro.AddressInUseError` is the binding an app
    # catches, and its `showerror` is the same line without the type's name.
    @test Base.ispublic(Nitro, :AddressInUseError) && !Base.isexported(Nitro, :AddressInUseError)
    @test Nitro.AddressInUseError === Nitro.Errors.AddressInUseError
    @test sprint(showerror, Nitro.AddressInUseError("127.0.0.1:8080")) ==
          "address already in use: 127.0.0.1:8080"
end

# The gated branch, in a child (see the server handle's item above for why a child), once per
# gate. `trimmed` redefines `_trimmed()` to `true`, as a `--trim` build's route registration does.
# `executable` defines `Main._main`, as both juliac build scripts do, with `_trimmed()` still
# `false`: the untrimmed executable, and a trimmed one with no route, of #752. `serve` fails while
# the global chain is folded, before anything binds, with a CSRF secret and a closure-captured key
# inside the chain it is handed.
@testset "in a juliac executable ($gate), serve rethrows a value-free LoggedException" for (gate, setup) in (
        ("trimmed", "Core.eval(Nitro.Core.Types, :(_trimmed() = true))"),
        ("executable", "_main(argc::Cint, argv::Ptr{Ptr{Cchar}})::Cint = Cint(0)"))
    script = """
    import Nitro
    $setup
    println("GATES=", Nitro.Core.Types._trimmed(), " ", Nitro._juliac_executable())
    struct StartupFailed{T} <: Exception
        value::T
    end
    fail_on_fold(handler) = throw(StartupFailed(handler))
    interrupt_on_fold(handler) = throw(InterruptException())
    refuse_on_fold(handler) = throw(ArgumentError("Nitro: refused at start-up"))
    keyed(key::String) = handler -> (req -> (isempty(key) ? nothing : handler(req)))
    chain = (Nitro.CSRFMiddleware("S3NT1NEL-csrf-secret-0123456789abcdef"), keyed("S3NT1NEL-key"))
    caught(f) = try f(); nothing catch e; (e, stacktrace(catch_backtrace())) end
    for (name, serve) in (("APP", mw -> Nitro.serve(Nitro.Core.App(); middleware = mw, host = "127.0.0.1",
                                                    port = $(get_free_port()), show_banner = false,
                                                    access_log = false)),
                          ("GLOBAL", mw -> (Nitro.resetstate(); Nitro.serve(; middleware = mw,
                                                    host = "127.0.0.1", port = $(get_free_port()),
                                                    show_banner = false, access_log = false))))
        e, st = caught(() -> serve((fail_on_fold, chain...)))
        println(name, "_TYPE=", e isa Nitro.Errors.LoggedException ? "logged:\$(e.type)" : "raw")
        println(name, "_LEAK=", occursin("S3NT1NEL", sprint(dump, e)) || occursin("S3NT1NEL", repr(e)))
        # `rethrow(x)` keeps the original's frames: the throw site is still on the backtrace.
        println(name, "_FRAMES=", any(fr -> fr.func === :fail_on_fold, st))
        # An interrupt is not a failure and carries nothing: it passes through as itself.
        i, _ = caught(() -> serve((interrupt_on_fold, chain...)))
        println(name, "_INTERRUPT=", i isa InterruptException)
        # A refusal keeps its message, which is what the recipe prints.
        r, _ = caught(() -> serve((refuse_on_fold, chain...)))
        println(name, "_REFUSAL=", r isa Nitro.Errors.LoggedException &&
                Nitro.startup_failure_text(r) == "ArgumentError: Nitro: refused at start-up")
    end
    """
    cmd = `$(Base.julia_cmd()) --code-coverage=none --project=$(Base.active_project()) --startup-file=no -e $script`
    out, err = IOBuffer(), IOBuffer()
    p = run(pipeline(ignorestatus(cmd); stdout = out, stderr = err))
    out, err = String(take!(out)), String(take!(err))
    @test (p.exitcode, p.termsignal) == (0, 0) || (out, last(err, 2000))
    @test occursin(gate == "trimmed" ? "GATES=true false" : "GATES=false true", out) || out
    for name in ("APP", "GLOBAL"), line in ("_TYPE=logged:StartupFailed", "_LEAK=false", "_FRAMES=true",
                                            "_INTERRUPT=true", "_REFUSAL=true")
        @test occursin(name * line, out) || (name * line, out)
    end
    @test !occursin("S3NT1NEL", err)
end
end
