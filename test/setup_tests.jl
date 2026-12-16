@testsetup module NitroCommon

using Test
using HTTP
using HTTP.WebSockets
using Nitro
using Dates
using JSON
using UUIDs
using Sockets
using Suppressor

import Nitro: PACKAGE_DIR, App, Nullable, HOFRouter
import Nitro: GET, POST, PUT, DELETE, PATCH, STREAM, WEBSOCKET

export HOST
export values_present, value_absent, value_count, has_property
export get_free_port
export jwtkey
export raw_exchange, read_failed, abort_with_reset!
export allocs, Allocs
export dynamic_calls, kwcalls, invokes, constructs, calls_to, keyword_body

# ── Constants ────────────────────────────────────────────────────────

const HOST = "127.0.0.1"

"""
    jwtkey(label)

`label` padded with `'.'` to the 32 bytes an HS256 key must have (#321), so a test can still
name its keys `"s1"`, `"s2"` and read them apart. Distinct labels stay distinct keys; a label
of 32 bytes or more is returned unchanged.
"""
jwtkey(label::AbstractString) = rpad(label, Nitro.Auth.MIN_JWT_SECRET_BYTES, '.')

# There is deliberately NO shared `PORT`/`localhost` here. A fixed port shared by every
# `:network` item is what made an orphaned server from a *previous* run answer the next
# run's requests out of its own stale router — a failure that presents as an unrelated
# assertion error in whichever item happened to run at the time. Every item that binds a
# socket calls `get_free_port()` and builds its own `localhost` from it.

# ── Test helpers (from test_utils.jl) ────────────────────────────────

"""
    values_present(dict, key, values)

Asserts that the passed dictionary both safely contains the specified key,
and all the passed values are found in that collection.
Collection may contain additional values.
"""
function values_present(dict, key, values)
    return haskey(dict, key) && all(x -> x in dict[key], values)
end

"""
    value_count(dict, key, value)
Returns occurence count of value in collection specified by key
"""
function value_count(dict, key, value)
    if !haskey(dict, key)
        return 0
    end
    return count(x -> x == value, dict[key])
end

"""
    value_absent(dict, key, value)

Tests that specified value is not found in the collection referenced
by the key on the dict, or that key's value in Dict is missing.
"""
function value_absent(dict, key, value)
    if !haskey(dict, key)
        return true
    end
    return !any(x -> x == value, dict[key])
end

"""
    has_property(object, propertyName)

Test that generated OpenAPI schema object defintion has the specified property.
Safely check that `properties` key exists on dictionary first
"""
function has_property(object::Dict, propertyName::String)
    return haskey(object, "properties") && haskey(object["properties"], propertyName)
end

const _CLAIMED_PORTS = Set{Int}()
const _CLAIMED_PORTS_LOCK = ReentrantLock()

"""
    get_free_port() -> Int

Ask the OS for an unused TCP port by briefly binding to port 0, reading the assignment,
and releasing it.

The bind-0/close/rebind window is a TOCTOU race that cannot be closed from here — the
caller re-binds later, and anything may take the port in between. What *can* be closed is
the self-collision: two probes issued before either has been bound can be handed the same
port (`instance_tests.jl` asks for two in a row). So every port handed out is remembered
and never handed out twice within this process.
"""
function get_free_port()
    lock(_CLAIMED_PORTS_LOCK) do
        for _ in 1:50
            server = Sockets.listen(Sockets.localhost, 0)
            port = Int(getsockname(server)[2])
            close(server)
            if port ∉ _CLAIMED_PORTS
                push!(_CLAIMED_PORTS, port)
                return port
            end
        end
        error("get_free_port: no unclaimed ephemeral port after 50 attempts")
    end
end

# ── Raw-socket exchanges (#490) ──────────────────────────────────────

"""
    read_failed(e) -> String

The marker a raw-socket reader returns for a failed read, in place of a bare `""`. A reset is
the usual cause: a client that writes into a connection the server has already closed draws an
RST, and the RST makes `read` throw. `""` could not tell that apart from a server that closed
without a word, which is how #483 had to be reasoned out rather than read off the failure.
"""
read_failed(e) = "(read failed: $(sprint(showerror, e)))"

"""
    raw_exchange(port, parts; gap = 0.0, limit = 15.0) -> String

Write `parts` (strings or byte vectors) to a fresh raw connection, `gap` seconds apart, and
return everything the server sends back until it closes the connection. A raw socket rather
than HTTP.jl's client: no pool, no retry, and no way for the client to paper over a slow send.

The result is one of three things:

- the server closed the connection: every byte it sent;
- the read failed (typically a reset): every byte that arrived first, then `read_failed`'s
  marker. A status line followed by a reset therefore still starts with that status. These
  tests claim the server answered with a status, and a reset in that window is the client's own
  late write, not the server's doing (the decision on #490);
- no close within `limit` seconds: the bare marker `"(no close within …)"`, with no bytes in
  front, so a server that answered but never closed cannot pass a `startswith` on its status.

Reading starts before the first write, so the server's bytes are in this process as soon as
they arrive. Left in the kernel, a later reset can discard them (Windows drops unread receive
data when an RST arrives).
"""
function raw_exchange(port, parts; gap = 0.0, limit = 15.0)
    sock = Sockets.connect(Sockets.localhost, port)
    try
        seen = IOBuffer()
        reader = @async try
            while true
                chunk = readavailable(sock)
                isempty(chunk) && break        # EOF: the server closed the connection
                write(seen, chunk)
            end
            String(take!(seen))
        catch e
            String(take!(seen)) * read_failed(e)
        end
        yield()                                # let the reader park on the socket first
        for (i, part) in enumerate(parts)
            i > 1 && sleep(gap)
            try
                write(sock, part)
                flush(sock)
            catch
                break          # the server already hung up; read whatever it said first
            end
        end
        timedwait(() -> istaskdone(reader), limit; pollint = 0.05) === :ok && return fetch(reader)
        close(sock)
        timedwait(() -> istaskdone(reader), 5.0; pollint = 0.05)
        return "(no close within $(limit)s)"
    finally
        close(sock)
    end
end

# `SO_LINGER {on, 0}` makes `close` abort the connection with an RST instead of a FIN.
const SOL_SOCKET = Sys.islinux() ? Cint(1) : Cint(0xffff)
const SO_LINGER  = Sys.islinux() ? Cint(13) : Cint(0x0080)

"""
    abort_with_reset!(conn::TCPSocket)

Close `conn` with an RST instead of a FIN, for a test server standing in for a peer that resets
(#490, #504). A raw-socket reader's sensitivity check pairs it with an ordinary `close` of the
same bytes: the reader must report the two differently.

Do not read the request first on the abort path. On Windows, libuv closes a socket with a read
pending by sending a FIN first, so the client would see a clean EOF before the RST. On the clean
path, do read it: closing over unread input is itself a reset on Linux.
"""
function abort_with_reset!(conn::TCPSocket)
    fd = Base._fd(conn)
    @static if Sys.iswindows()
        # `fd` is a `WindowsRawSocket`, which converts to the `SOCKET` pointer itself.
        linger = Ref((UInt16(1), UInt16(0)))    # Winsock's `struct linger` is two u_short
        rc = ccall((:setsockopt, "Ws2_32"), stdcall, Cint,
                   (Ptr{Cvoid}, Cint, Cint, Ptr{Cvoid}, Cint),
                   fd, SOL_SOCKET, SO_LINGER, linger, sizeof(linger))
        rc == 0 || error("setsockopt(SO_LINGER) failed: $(Libc.GetLastError())")
    else
        linger = Ref((Cint(1), Cint(0)))
        rc = ccall(:setsockopt, Cint, (Cint, Cint, Cint, Ptr{Cvoid}, Cuint),
                   reinterpret(Cint, fd), SOL_SOCKET, SO_LINGER, linger, sizeof(linger))
        rc == 0 || error("setsockopt(SO_LINGER) failed: $(Libc.errno())")
    end
    close(conn)
end

# ── Allocation measurement (#511) ────────────────────────────────────

"""
    Allocs

What `allocs` measured: `count` allocations and `bytes` allocated **per call**, each the
minimum over `runs` runs of `calls` calls. Its `show` names the Julia version and the
`--check-bounds` setting as well, because both move these numbers (#481, #505): a red should say
where it was measured, not leave that to be asked.
"""
struct Allocs
    count::Float64
    bytes::Float64
    runs::Int
    calls::Int
end

function Base.show(io::IO, m::Allocs)
    cb = ("auto", "yes", "no")[Base.JLOptions().check_bounds + 1]
    print(io, "Allocs(count = ", m.count, ", bytes = ", m.bytes, "; min of ", m.runs, " runs × ",
          m.calls, " calls; Julia ", VERSION, ", check-bounds=", cb, ")")
end

"""
    allocs(f; runs = 5, calls = 1) -> Allocs

The allocations, and bytes, of one call to `f()`. Every allocation assertion in the suite measures
through this, so they all follow the same rules:

- **`f` is warmed first**, so compiling it is never charged to it.
- **Both counters are measured**, so a test can bound either and a red reports both.
- **The minimum over `runs` runs**, each of `calls` calls. Both counters are process-wide: another
  task allocating mid-measurement is charged to `f`, and only ever adds. The minimum discards it.
  `calls > 1` averages over a loop, for claims finer than one allocation (`+ 0.5`).

`f` runs `1 + 2 * runs * calls` times in all — the warm-up, then one loop per counter in each
run — which a caller feeding it a fresh input per call has to provide for.

**Write the assertion so a red shows both sides.** `@test` prints the evaluated operands of a
comparison but not where they came from, so bind the measurements in a `@testset let`, which prints
each binding under the failure:

```julia
@testset let seed = allocs(() -> seed_once(req); calls = 1000),
             reference = allocs(() -> bind_once(req); calls = 1000)
    @test seed.count <= reference.count + 0.5
end
```

Bound at the target, not at the measured value: the JWT path is held under 50 allocations
against a measured 41, so a Julia release that moves a few does not fail CI. Prefer a bound on
what the code under test owns over a difference of totals against a reference: a reference's own
total can depend on its compilation state (#505). Give a sensitivity claim a
positive control in the same test — a variant that does the wasteful thing on purpose and must
break the bound. Measure under the suite's own flags: `Pkg.test` forces `--check-bounds=yes`, so a
standalone script's numbers are not evidence about the suite.
"""
function allocs(f::F; runs::Int = 5, calls::Int = 1) where {F}
    f()
    count = bytes = typemax(Int)
    for _ in 1:runs
        # `donotdelete`: a call the compiler could prove effect-free would otherwise be removed,
        # and measure 0 without measuring anything.
        count = min(count, @allocations(for _ in 1:calls; Base.donotdelete(f()); end))
        bytes = min(bytes, @allocated(for _ in 1:calls; Base.donotdelete(f()); end))
    end
    return Allocs(count / calls, bytes / calls, runs, calls)
end

# ── Inference (trim) ─────────────────────────────────────────────────

"""
    dynamic_calls(f, types) -> Vector{String}

The calls in the optimized code of `f` on `types` that dispatch at runtime: every `:call`
statement whose callee is not a builtin. A call inference resolved is an `:invoke`, or inlined,
so what is left is what `juliac --trim` reports as an unresolved call, and what the JIT pays a
dynamic dispatch for (docs/design/juliac-trim.md). An empty result is the pin.

It sees only `f`'s own body after inlining. A dynamic call inside a callee that was not inlined
shows up in that callee, so pin the function that owns the value.
"""
function dynamic_calls(f, types)
    found = String[]
    for (ci, _) in code_typed(f, types; optimize = true), st in ci.code
        st isa Expr && st.head === :call || continue
        g = st.args[1]
        callee = g isa GlobalRef ? getglobal(g.mod, g.name) : g isa QuoteNode ? g.value : g
        callee isa Core.Builtin || push!(found, sprint(show, st))
    end
    return found
end

"""
    kwcalls(f, types; optimize = true, to = nothing) -> Vector{String}

The `Core.kwcall` statements left as `:call`s in the optimized code of `f` on `types`: keyword
calls inference could not resolve, so they dispatch at run time. Narrower than `dynamic_calls`,
for a caller whose other calls are not the point (#845).

With `optimize = false` it reads the code before inlining, where every keyword call `f`'s source
makes is still a `:call`, resolved or not. That pins the SHAPE: a construction that must not go
through a keyword call at all, because whether one is resolved depends on the compiler inlining
or splitting it, and Julia versions differ there (#856). `to` keeps only the keyword calls of
that one function, for a caller that makes others on purpose.
"""
function kwcalls(f, types; optimize::Bool = true, to = nothing)
    found = String[]
    for (ci, _) in code_typed(f, types; optimize)
        for st in ci.code
            st = _unassigned(st)
            st isa Expr && st.head === :call || continue
            _resolve(ci, st.args[1]) === Core.kwcall || continue
            # `kwcall(keywords, g, positional...)`: the called function is the second argument.
            to === nothing || (length(st.args) >= 3 && _resolve(ci, st.args[3]) === to) || continue
            push!(found, sprint(show, st))
        end
    end
    return found
end

# Code before inlining writes a call whose value is kept as `slot = call(…)`, and names a callee
# through an earlier statement (`%1 = f; %1(…)`). Both are looked through, so a call is seen
# however the source spells it.
_unassigned(st) = st isa Expr && st.head === :(=) ? st.args[2] : st
function _resolve(ci, x)
    if x isa Core.SSAValue
        # A module-qualified name (`M.f`) is a `getproperty` there, whose value inference knows.
        t = ci.ssavaluetypes[x.id]
        t isa Core.Const && return t.val
        return _resolve(ci, _unassigned(ci.code[x.id]))
    end
    x isa GlobalRef && return isdefined(x.mod, x.name) ? getglobal(x.mod, x.name) : x
    x isa QuoteNode && return x.value
    return x
end

"""
    calls_to(f, types, g) -> Bool

Whether the code of `f` on `types`, before inlining, calls `g`: the call its source makes,
whatever the compiler then does with it (#856).
"""
function calls_to(f, types, g)
    for (ci, _) in code_typed(f, types; optimize = false), st in ci.code
        st = _unassigned(st)
        st isa Expr && st.head === :call && _resolve(ci, st.args[1]) === g && return true
    end
    return false
end

"""
    keyword_body(f, types) -> (body, body_types)

The keyword body (`#f#N`) that `f(types...)`, called with no keywords, invokes, and the argument
types it is invoked with: the keyword defaults, then the positional arguments. That is where a
function with keywords keeps its code, so a pin on what `f` does reads it there (#856).
"""
function keyword_body(f, types)
    # `bodyfunction` names the last call of a method without keywords too, so the name is checked.
    body = Base.bodyfunction(which(f, types))
    body !== nothing && startswith(string(nameof(body)), string("#", nameof(f), "#")) ||
        error("$(f)$(types) has no keyword body")
    for (ci, _) in code_typed(f, types; optimize = true), st in ci.code
        st isa Expr && st.head === :invoke || continue
        x = st.args[1]
        mi = x isa Core.CodeInstance ? x.def : x
        mi isa Core.MethodInstance || (mi = getproperty(mi, :def))
        p = mi.specTypes.parameters
        p[1] === typeof(body) && return body, Tuple(p[2:end])
    end
    error("$(f)$(types) inlines its keyword body, so it has no code of its own to read")
end

"""
    invokes(f, types, g) -> Bool

Whether the optimized code of `f` on `types` calls `g` through a static `:invoke`: of a method
of `g`, of its keyword body (`#g#N`), or of `Core.kwcall` on `g`. Each of those carries
`typeof(g)` among its argument types, which is what is matched; which one the compiler picks
depends on inlining. The argument types must be concrete too: a static call compiled for widened
types would not carry the caller's types into `g`. A dynamic keyword call is a `:call`, never
counted here (`kwcalls`, #845).
"""
function invokes(f, types, g)
    for (ci, _) in code_typed(f, types; optimize = true), st in ci.code
        st isa Expr && st.head === :invoke || continue
        x = st.args[1]
        mi = x isa Core.CodeInstance ? x.def : x
        mi isa Core.MethodInstance || (mi = getproperty(mi, :def))
        Base.isdispatchtuple(mi.specTypes) && typeof(g) in mi.specTypes.parameters && return true
    end
    return false
end

"""
    constructs(f, types, T) -> Bool

Whether the optimized code of `f` on `types` builds a `T` statically: a `:new` of a `T` (the
constructor inlined), or an `:invoke` of a constructor of `T` on concrete argument types. `invokes`
cannot answer this, because a constructor's `MethodInstance` carries `Type{T}`, not `typeof(T)`.
A `T` built through a dynamic `:call` is not counted. For a `UnionAll` `T`, any instance of it
counts (#856).
"""
function constructs(f, types, T::Type)
    for (ci, _) in code_typed(f, types; optimize = true), st in ci.code
        st isa Expr || continue
        if st.head === :new
            R = st.args[1]
            R isa GlobalRef && (R = getglobal(R.mod, R.name))
            R isa Type && R <: T && return true
        elseif st.head === :invoke
            x = st.args[1]
            mi = x isa Core.CodeInstance ? x.def : x
            mi isa Core.MethodInstance || (mi = getproperty(mi, :def))
            Base.isdispatchtuple(mi.specTypes) || continue
            p = mi.specTypes.parameters
            !isempty(p) && p[1] isa Type && p[1] <: Type{<:T} && return true
        end
    end
    return false
end

end # module NitroCommon

@testitem "NitroCommon: allocs measures one call, and a red names both sides (#511)" tags=[:core] setup=[NitroCommon] begin
    using Test

    # The positive control: a call that allocates on purpose must show up, at both counters.
    # `sink` keeps the vector from being optimised away.
    sink = Ref{Any}(nothing)
    waste = allocs(() -> (sink[] = Vector{UInt8}(undef, 4096); nothing))
    @test waste.count >= 1
    @test waste.bytes >= 4096

    # And one that allocates nothing reads exactly 0, so a `== 0` claim can pass.
    v = [1, 2, 3]
    @test allocs(() -> (v[1] += 1; nothing)).bytes == 0
    @test allocs(() -> (v[1] += 1; nothing); calls = 100).count == 0

    # `calls` divides: 100 calls of one 4 KiB vector are one vector per call, not 100.
    per = allocs(() -> (sink[] = Vector{UInt8}(undef, 4096); nothing); calls = 100)
    # The count is exact everywhere; the bytes are not on Windows, where one 4 KiB vector read
    # 4167 B in one run and 4183 B in another. One vector's worth, not a hundred, is the claim.
    @test per.count == waste.count
    @test 4096 <= per.bytes < 2 * 4096

    # What a red prints: the Julia version and the check-bounds flag the numbers came from.
    shown = sprint(show, waste)
    @test occursin("Julia $(VERSION)", shown)
    @test occursin("check-bounds=", shown)
    @test occursin("min of 5 runs × 1 calls", shown)
end

# A Ctrl-C test needs a REAL SIGINT, and only a child process can take one without taking the
# test runner down with it. This is the one parent every such item uses: the #369 item at the
# top of test/workers_tests.jl and the #372 item in test/revise_test.jl. Those files own what
# their children assert; this module owns how a child is launched, pressed and judged (#473).
#
# The parent presses only once the child prints its cue: a handshake has no window to miss
# (#414). `settle` is how long after the cue the press comes, and it is what makes those items
# sensitive at all. The tasks under test re-park AFTER the child's main task, which takes a
# moment; pressed within milliseconds of the cue, main is still the last task to park on
# thread 1 and catches the press, even against the unpatched code (checked for #369). A real
# Ctrl-C comes long after `serve` parks. `settle` is a lower bound only, never a window: the
# children wait with no deadline, so a slow runner makes an item slower, not red.
#
# A child that never says its cue, or never exits once pressed, is stopped at `deadline` and
# reported as `timed_out`. That is a red assertion, never a hung CI leg. The deadline includes
# the child's startup; a cold pkgimage cache is warmed earlier in a full run by the other
# children spawned with the same flags, so only a lone filtered run on a cold depot is near it.
# `--code-coverage=none` for the reason test/bodyparser_tests.jl gives: an inherited coverage
# flag costs the child its pkgimages.
@testsetup module CtrlCChild

export SIGINT_PROBE, ctrl_c_child, report

# ── A child that can never take the press (#473) ──
#
# Julia 1.12 on macOS could start a process whose SIGINT was ignored for its whole life. On
# kqueue platforms the signal-listener thread set `SIG_IGN` on every signal it watched, SIGINT
# included (`src/signals-unix.c`), and that write raced the main thread installing the real
# SIGINT handler. When the listener wrote last, every press was dropped before any delivery
# logic ran: no `InterruptException`, nothing on stderr, nothing on stdout. It cost #473 three
# silent 120 s timeouts on a memory-starved macOS runner. Fixed upstream in
# JuliaLang/julia#62471, which is in v1.13.0. This harness used to replace such a child; the
# retry left with the 1.12 floor (#526).
#
# The probe stays, because it turns that failure from a silent timeout into a named one. Every
# child prints its SIGINT disposition before its cue, and a child whose SIGINT is ignored is
# killed unpressed and returned with `sigint_ignored` set, which every caller asserts against.
# On 1.13 that is a regression, in Julia or in Nitro, never a flake to retry away. A press that
# some task swallows still times out, and still goes red.
#
# The disposition is the first word of `struct sigaction`, which is the handler on macOS and
# on glibc alike; `1` is `SIG_IGN` on both. Children run the probe FIRST, before they load
# Nitro, on purpose: `sigint_ignored` then points at Julia's own startup, and a `SIG_IGN` that
# Nitro itself caused still goes red, as a timeout.
const SIGINT_PROBE = raw"""
let act = zeros(UInt8, 256)
    ccall(:sigaction, Cint, (Cint, Ptr{Cvoid}, Ptr{UInt8}), Base.SIGINT, C_NULL, act) == 0 ||
        error("sigaction failed")
    println("SIGINT_DISPOSITION=", reinterpret(UInt, act[1:sizeof(UInt)])[1]); flush(stdout)
end
"""

const SIG_IGN = UInt(1)

"""
    ctrl_c_child(child, threads; cue, settle=2, deadline=120, dump_grace=15)

Run the Julia source `child` at `--threads=threads`, press Ctrl-C (SIGINT) `settle` seconds
after it prints the line `cue`, and return what happened. `child` must print `SIGINT_PROBE`'s
line before its cue.

At `deadline` the child gets a SIGQUIT first: Julia answers it by printing every live task's
backtrace to stderr, so a wedged child says where it is parked. `dump_grace` seconds later it
gets a SIGKILL.

A child whose SIGINT is ignored (see `SIGINT_PROBE`) is killed unpressed, and the result has
`sigint_ignored` set.
"""
function ctrl_c_child(child::String, threads::String; cue::String, settle::Real=2,
                      deadline::Real=120, dump_grace::Real=15)
    cmd = `$(Base.julia_cmd()) --code-coverage=none --threads=$threads --project=$(Base.active_project()) --startup-file=no -e $child`
    err = IOBuffer()
    p = open(pipeline(ignorestatus(cmd); stderr=err), "r")
    timed_out = Threads.Atomic{Bool}(false)
    watchdog = Timer(deadline) do _
        timed_out[] = true
        kill(p, Base.SIGQUIT)
    end
    killer = Timer(deadline + dump_grace) do _
        kill(p, Base.SIGKILL)
    end
    disposition = nothing
    pressed = false
    try
        # Lines until the cue, not just the first: stray stdout ahead of it must not cost the press.
        seen = String[]
        for line in eachline(p)
            push!(seen, line)
            m = match(r"^SIGINT_DISPOSITION=(\d+)$", line)
            if m !== nothing
                disposition = parse(UInt, m[1])
                disposition == SIG_IGN || continue
                kill(p, Base.SIGKILL)   # it could never take the press; don't wait out the deadline
                break
            end
            line == cue || continue
            disposition === nothing &&
                error("the child printed its cue before its SIGINT disposition; prepend SIGINT_PROBE")
            sleep(settle)
            kill(p, Base.SIGINT)
            pressed = true
            break
        end
        out = join(seen, '\n') * '\n' * read(p, String)
        wait(p)
        return (; exitcode=p.exitcode, termsignal=p.termsignal, out=out, err=String(take!(err)),
                timed_out=timed_out[], pressed=pressed, sigint_disposition=disposition,
                sigint_ignored=disposition == SIG_IGN)
    finally
        close(watchdog)
        close(killer)
        process_running(p) && kill(p, Base.SIGKILL)   # never leave a child parked forever
    end
end

"""
    report(r)

Print a child's whole stdout and stderr unless it ran cleanly. A timed-out child's stderr
carries its SIGQUIT task dump. The test runner shows an item's captured output only when the
item fails, so this costs a green run nothing.
"""
function report(r)
    clean = !r.timed_out && r.exitcode == 0 && r.termsignal == 0 && occursin("RESULT", r.out)
    clean && return nothing
    println("── Ctrl-C child: timed_out=", r.timed_out, " exitcode=", r.exitcode,
            " termsignal=", r.termsignal, " pressed=", r.pressed,
            " sigint_disposition=", r.sigint_disposition)
    println("── stdout ──\n", r.out)
    println("── stderr ──\n", r.err)
    println("── end of Ctrl-C child ──")
    return nothing
end

end # module CtrlCChild

# An in-memory store that says other processes can read it: every claim-capable backend an
# external queue's consumer could share (#514). Forwards the whole contract, the claim capability
# included, so the web side and a consumer run exactly as they would over a database, without
# one. In-process, both sides can share one `SharedStore`.
@testsetup module SharedClaimStore

using Nitro
using Nitro.Workers: AbstractWorkerStore, InMemoryWorkerStore
const _W = Nitro.Workers

export SharedStore

struct SharedStore <: AbstractWorkerStore
    inner::InMemoryWorkerStore
    # Run before every `claim_next!` with the queue name; a test sets it to make a claim throw.
    claim_hook::Base.RefValue{Any}
    # Run before every `get_task_info` with the id, and before every `requeue_expired!`: a test
    # sets them to make one read throw, or to see when adjudication runs. Called through
    # `invokelatest`: the consumer's loops start before the test defines the hook it then sets.
    read_hook::Base.RefValue{Any}
    requeue_hook::Base.RefValue{Any}
    # Run inside every `renew_leases!` with the runs, after the lease's start time is read and
    # before it is written, as PormG's renewal does: a test sleeps in it to make a renewal return
    # after the lease it wrote has run out (#623).
    renew_hook::Base.RefValue{Any}
    # Run after every `claim_next!` that claimed a run, with the run: the row is written, its
    # lease stamped from the clock read when the call began, and the call has not returned, as a
    # first PormG claim still committing and compiling its way out (#666). A test sleeps in it.
    claimed_hook::Base.RefValue{Any}
    # Run inside every `count_external_runs`, before it reads: a test sleeps in it to hold a
    # submit between its bound's count and its write (#711).
    count_hook::Base.RefValue{Any}
    # Run before every `try_transition!` with the id and the target status: a test sets it to make
    # a run's completing write, or its failure write, throw (#918).
    transition_hook::Base.RefValue{Any}
end
SharedStore() = SharedStore(InMemoryWorkerStore(), Ref{Any}(nothing), Ref{Any}(nothing), Ref{Any}(nothing),
                            Ref{Any}(nothing), Ref{Any}(nothing), Ref{Any}(nothing), Ref{Any}(nothing))

# Each forward with the contract's own arity: a varargs forward can be ambiguous with the
# generated fixed-arity fallbacks on `AbstractWorkerStore`.
for (f, n) in ((:set_task!, 2), (:replace_task!, 2), (:add_watcher!, 2),
               (:delete_task!, 1), (:try_delete_task!, 2), (:cleanup_tasks!, 1),
               (:get_all_tasks, 1), (:get_queue_authorizer, 0), (:set_queue_authorizer!, 1),
               (:get_watch_authorizer, 0), (:set_watch_authorizer!, 1), (:get_error_redactor, 0),
               (:set_error_redactor!, 1), (:release_claim!, 2), (:clear_records!, 0),
               (:list_running_task_refs, 0))
    args = [Symbol("a", i) for i in 1:n]
    @eval _W.$f(s::SharedStore, $(args...); kw...) = _W.$f(s.inner, $(args...); kw...)
end
_W.task_locks(s::SharedStore) = _W.task_locks(s.inner)
function _W.try_transition!(s::SharedStore, id, from, to; kw...)
    hook = s.transition_hook[]
    hook === nothing || Base.invokelatest(hook, id, to)
    return _W.try_transition!(s.inner, id, from, to; kw...)
end
function _W.count_external_runs(s::SharedStore, statuses; kw...)
    hook = s.count_hook[]
    hook === nothing || Base.invokelatest(hook)
    return _W.count_external_runs(s.inner, statuses; kw...)
end
_W._visible_across_processes(::SharedStore) = true
function _W.get_task_info(s::SharedStore, id; kw...)
    hook = s.read_hook[]
    hook === nothing || Base.invokelatest(hook, id)
    return _W.get_task_info(s.inner, id; kw...)
end
function _W.requeue_expired!(s::SharedStore, now; kw...)
    hook = s.requeue_hook[]
    hook === nothing || Base.invokelatest(hook)
    return _W.requeue_expired!(s.inner, now; kw...)
end
function _W.renew_leases!(s::SharedStore, consumer, runs; now = _W.current_time_utc(), kw...)
    hook = s.renew_hook[]
    hook === nothing || Base.invokelatest(hook, runs)
    return _W.renew_leases!(s.inner, consumer, runs; now, kw...)
end
function _W.claim_next!(s::SharedStore, queue::String, consumer::String; kw...)
    hook = s.claim_hook[]
    hook === nothing || hook(queue)
    run = _W.claim_next!(s.inner, queue, consumer; kw...)
    claimed = s.claimed_hook[]
    run === nothing || claimed === nothing || Base.invokelatest(claimed, run)
    return run
end

end # module SharedClaimStore

# A request token whose disconnect probe THROWS, with something other than the `NetClosingError` it
# reads as "gone" (#909, #910). Real objects, no mock: the stream's connection holds a poll FD whose
# lifetime lock is already closed, and marked a file, so `_with_fd_ref` refuses the reference with
# Reseau's `FileClosingError`, which `_peer_gone` rethrows. Closing the lock flips atomics only:
# no syscall runs, nothing is destroyed, and a poll FD built directly (not through `_new_netfd`)
# carries no finalizer. `INVALID_FD` besides, so nothing could ever reach a real descriptor.
#
# `throwing_probe_token()` checks its own premise first: if a Reseau or HTTP bump moves one of
# these internals, it fails here, by name, before any test reads a "no cause" it did not stage.
@testsetup module ThrowingProbe

using Test
using HTTP
using Nitro
using Nitro.Core.Constants: ShutdownSignal

export throwing_probe_token, probe_now!, probe_after!

const R = Nitro.Core.Reseau

function throwing_probe_token()
    pfd = R.IOPoll.FD(R.IOPoll.INVALID_FD; is_file = true)
    R.IOPoll._fdlock_incref_and_close!(pfd.fdlock) || error("ThrowingProbe: the FD lock was already closed")
    nfd = R.NetCommon.FD(pfd, R.SocketOps.AF_INET, R.SocketOps.SOCK_STREAM, :tcp, true,
                         nothing, nothing, nothing)
    conn = R.TCP.Conn(nfd)
    stream = HTTP.Stream(HTTP.Request("GET", "/"))
    stream.tracked = HTTP._ServerConn(conn, ReentrantLock(), nothing, HTTP._ConnState.ACTIVE, Int64(0))
    @test_throws R.IOPoll.FileClosingError Nitro.Core._peer_gone(stream)
    return Nitro.CancelToken(ShutdownSignal(), stream)
end

# The probe claims one 10 ms interval through a CAS on `next_probe_ns`, so these aim the throw:
# `probe_now!` lets the next check probe (and throw), `probe_after!` holds every check off for
# `seconds`, so the first check after that window is the one that throws.
probe_now!(token::Nitro.CancelToken) = (@atomic token.next_probe_ns = zero(UInt64); token)
probe_after!(token::Nitro.CancelToken, seconds::Real) =
    (@atomic token.next_probe_ns = time_ns() + round(UInt64, seconds * 1e9); token)

end # module ThrowingProbe

# ── The example tree's rot guard (test/examples_tests.jl) ──
#
# An example only stays right if something runs it. Each item in test/examples_tests.jl runs one
# example in a copy of it, so instantiating writes no Manifest.toml into the checkout. The copy's
# `[sources]` point Nitro at this checkout by an absolute path; the relative paths between an
# example's own projects hold inside the copy.
#
# One child per example, in its host project's environment, which resolves the example's other
# projects and Nitro through those sources: one resolve and one precompile, and every project's
# tests `include`d rather than run through `Pkg.test`, whose sandboxes would each resolve and
# precompile again and could outrun the suite's per-item ceiling. The trade: a package project's
# own `[targets]` are not resolved standalone, as the README's per-project `Pkg.test()` does.
# The child's `JULIA_LOAD_PATH` is pinned so this test environment cannot leak into what it
# resolves; `@stdlib` is what supplies `Test`.
@testsetup module ExampleHarness
using Test
using Nitro
using Pkg: TOML

export copy_example, run_child

"""
    copy_example(name, projects) -> String

Copy `examples/<name>` to a temporary directory, drop any Manifest.toml a local run left, and
point each project's Nitro source at this checkout. Returns the copy's path.
"""
function copy_example(name::String, projects)
    checkout = pkgdir(Nitro)
    example = joinpath(mktempdir(), name)
    cp(joinpath(checkout, "examples", name), example)
    for project in projects
        dir = joinpath(example, project)
        rm(joinpath(dir, "Manifest.toml"); force = true)
        file = joinpath(dir, "Project.toml")
        p = TOML.parsefile(file)
        @test p["sources"]["Nitro"] == Dict("path" => "../../..")   # the example tracks its checkout
        p["sources"]["Nitro"] = Dict("path" => checkout)
        open(io -> TOML.print(io, p), file, "w")
    end
    return example
end

"""
    run_child(root, script; timeout = 540) -> Bool

Run `script` in a fresh Julia whose project is `root`, and print its log when it fails. The
default timeout sits below the suite's 600 s per-item ceiling, so a hung child is killed and its
log printed here rather than the whole item being cut off with nothing to read.
"""
function run_child(root::String, script::String; timeout::Real = 540)
    logfile = joinpath(mktempdir(), "child.log")
    cmd = addenv(Cmd(`$(Base.julia_cmd()) --project=$root -e $script`; dir = root),
                 "JULIA_LOAD_PATH" => join(["@", "@stdlib"], Sys.iswindows() ? ';' : ':'),
                 "JULIA_PROJECT" => nothing)
    proc = open(logfile, "w") do log
        run(pipeline(cmd; stdout = log, stderr = log); wait = false)
    end
    if timedwait(() -> process_exited(proc), timeout) === :timed_out
        kill(proc)
        wait(proc)
    end
    ok = success(proc)
    ok || println(read(logfile, String))
    return ok
end
end # module ExampleHarness

@testitem "NitroCommon: dynamic_calls finds a runtime dispatch and only that" tags=[:core] setup=[NitroCommon] begin
    using Test
    untyped(r::Ref{Any}) = r[] + 1                  # `Ref{Any}` is abstract: `getindex` and `+` dispatch
    typed(r::Base.RefValue{Any}) = (r[]::Int) + 1   # concrete field, asserted value: both resolve
    @test length(dynamic_calls(untyped, (Ref{Any},))) == 2
    @test isempty(dynamic_calls(typed, (Base.RefValue{Any},)))
end

@testitem "NitroCommon: kwcalls and invokes tell a dynamic keyword call from a static one (#845)" tags=[:core] setup=[NitroCommon] begin
    using Test
    # `@noinline`, so the call stays a call rather than being folded into the caller.
    @noinline kwtarget(x; k::Int = 1) = x + k
    dyn(r::Ref{Any}) = kwtarget(r[]; k = 2)          # `r[]` is `Any`: the keyword call dispatches
    stat(x::Int) = kwtarget(x; k = 2)                # concrete: an `invoke`
    @test length(kwcalls(dyn, (Ref{Any},))) == 1
    @test !invokes(dyn, (Ref{Any},), kwtarget)
    @test isempty(kwcalls(stat, (Int,)))
    @test invokes(stat, (Int,), kwtarget)
end

@testitem "NitroCommon: kwcalls(optimize = false) sees a resolved keyword call; constructs sees a static construction (#856)" tags=[:core] setup=[NitroCommon] begin
    using Test
    @noinline kwtarget(x; k::Int = 1) = x + k
    stat(x::Int) = kwtarget(x; k = 2)                # resolved: gone from the optimized code...
    @test isempty(kwcalls(stat, (Int,)))
    @test length(kwcalls(stat, (Int,); optimize = false)) == 1   # ...but the source makes it
    plain(x::Int) = kwtarget(x)                      # no keyword passed: no `kwcall` to report
    @test isempty(kwcalls(plain, (Int,); optimize = false))
    # A keyword call whose value is kept in a variable is written `slot = kwcall(…)` there.
    kept(x::Int) = (y = kwtarget(x; k = 3); y * 2)
    @test length(kwcalls(kept, (Int,); optimize = false)) == 1
    # `to`: only the keyword calls of one function.
    @noinline other(x; k::Int = 1) = x - k
    both(x::Int) = kwtarget(x; k = 2) + other(x; k = 2)
    @test length(kwcalls(both, (Int,); optimize = false)) == 2
    @test length(kwcalls(both, (Int,); optimize = false, to = other)) == 1
    @test isempty(kwcalls(plain, (Int,); optimize = false, to = kwtarget))
    # ...also when the source names it through its module (`M.f(…; …)`).
    qualified(v::Vector{Int}) = Base.sort(v; rev = true)
    @test length(kwcalls(qualified, (Vector{Int},); optimize = false, to = sort)) == 1
    # `calls_to` sees the source's call even when the compiler inlines it away.
    @inline tiny(x) = x + 1
    uses_tiny(x::Int) = tiny(x) * 2
    @test calls_to(uses_tiny, (Int,), tiny)
    @test !calls_to(uses_tiny, (Int,), kwtarget)
    # `keyword_body`: where a function with keywords keeps its code. `@noinline` reaches the
    # keyword body, so this small one stays a call of its own, as `serve`'s large one does.
    @noinline function withkw(x::Int; k::Int = 4)
        return x + other(x; k = k)
    end
    body, body_types = keyword_body(withkw, (Int,))
    @test occursin("withkw", string(nameof(body)))
    @test body_types[end] === Int
    @test length(kwcalls(body, body_types; optimize = false, to = other)) == 1
    @test_throws ErrorException keyword_body(plain, (Int,))

    struct Small
        a::Int
    end
    # Out of line, with work the compiler keeps: an `:invoke` of the constructor. Four methods,
    # one past `max_methods`, so a call on an `Any` cannot be split over them into static ones.
    struct Kept
        a::Int
        @noinline Kept(a::Int) = new(a + 1)
        @noinline Kept(a::String) = new(length(a))
        @noinline Kept(a::Float64) = new(round(Int, a))
        @noinline Kept(a::Char) = new(Int(a))
    end
    inlined(x::Int) = Small(x)                       # a `:new`
    invoked(x::Int) = Kept(x)                        # an `:invoke` of `Type{Kept}`
    dynamic(r::Ref{Any}) = Kept(r[])                 # `r[]` is `Any`: dispatched at run time
    @test constructs(inlined, (Int,), Small)
    @test constructs(invoked, (Int,), Kept)
    @test !constructs(dynamic, (Ref{Any},), Kept)
    @test !constructs(inlined, (Int,), Kept)         # another type is not counted
    # A `UnionAll`: any instance counts.
    struct Wrapped{T}
        x::T
    end
    wrap(x::Int) = Wrapped(x)
    @test constructs(wrap, (Int,), Wrapped)
end

# The `AbstractRefreshTokenStore` contract (#231, #902), run against every store that ships:
# `MemoryRefreshTokenStore` in `test/auth_refresh_tests.jl`, `PormGRefreshTokenStore` in
# `test/extensions/pormg_refresh_tests.jl`. `make_store()` returns a fresh, empty store. Every
# instant is passed explicitly (`at`), so nothing here sleeps or reads the clock, except the
# rotation round trip at the end, which runs through the public functions.
@testsetup module RefreshStoreContract

using Test
using Nitro
using Nitro.Auth

export run_refresh_store_contract

function run_refresh_store_contract(make_store)
    rec(jti, fam, exp; sub = "7") = RefreshTokenRecord(jti, fam, sub, exp)

    @testset "the store conforms" begin
        store = make_store()
        @test isempty(missing_refresh_store_methods(typeof(store)))
    end

    @testset "record: new_family decides absent or present-and-consumed" begin
        store = make_store()
        @test record_refresh_token!(store, rec("a1", "A", 1_000); new_family = true)
        @test !record_refresh_token!(store, rec("a2", "A", 1_000); new_family = true)    # exists
        @test !record_refresh_token!(store, rec("x1", "X", 1_000); new_family = false)   # absent
        @test !record_refresh_token!(store, rec("a2", "A", 2_000); new_family = false)   # current set
        # The refused calls wrote nothing: `a1` is still the current token.
        @test consume_refresh_token!(store, "A", "a1"; at = 0) isa RefreshTokenRecord
    end

    @testset "consume: once, then reused; unknown; expired at the boundary" begin
        store = make_store()
        @test record_refresh_token!(store, rec("a1", "A", 1_000); new_family = true)
        first = consume_refresh_token!(store, "A", "a1"; at = 500)
        @test first isa RefreshTokenRecord
        @test first.jti == "a1" && first.family == "A" && first.subject == "7" && first.expires_at == 1_000
        @test consume_refresh_token!(store, "A", "a1"; at = 500).reason === :reused       # consumed
        @test consume_refresh_token!(store, "A", "nope"; at = 500).reason === :reused     # never current
        @test consume_refresh_token!(store, "Z", "a1"; at = 500).reason === :unknown
        # A family never changes hands: a successor for another subject is refused, with no write.
        @test !record_refresh_token!(store, rec("a2", "A", 2_000; sub = "8"); new_family = false)
        @test record_refresh_token!(store, rec("a2", "A", 2_000); new_family = false)
        @test consume_refresh_token!(store, "A", "a1"; at = 500).reason === :reused       # still caught
        @test consume_refresh_token!(store, "A", "a2"; at = 2_000).reason === :expired    # boundary
        @test consume_refresh_token!(store, "A", "a2"; at = 1_999) isa RefreshTokenRecord
    end

    @testset "lives_until: an old token stays a reuse past a shorter successor" begin
        store = make_store()
        @test record_refresh_token!(store, rec("b1", "B", 5_000); new_family = true)
        @test consume_refresh_token!(store, "B", "b1"; at = 0) isa RefreshTokenRecord
        @test record_refresh_token!(store, rec("b2", "B", 1_500); new_family = false)
        prune_refresh_tokens!(store; at = 2_500)                  # b2 expired, b1 has not
        @test consume_refresh_token!(store, "B", "b1"; at = 2_500).reason === :reused
        prune_refresh_tokens!(store; at = 5_000)                  # now every token has
        @test consume_refresh_token!(store, "B", "b1"; at = 0).reason === :unknown
    end

    @testset "revoke a family: idempotent, and nothing records into it" begin
        store = make_store()
        @test record_refresh_token!(store, rec("a1", "A", 1_000); new_family = true)
        @test revoke_refresh_family!(store, "A") === nothing
        @test revoke_refresh_family!(store, "A") === nothing
        @test revoke_refresh_family!(store, "never-seen") === nothing
        @test consume_refresh_token!(store, "A", "a1"; at = 0).reason === :unknown
        @test !record_refresh_token!(store, rec("a2", "A", 1_000); new_family = false)
    end

    @testset "revoke a subject: counts its families, leaves others, then 0" begin
        store = make_store()
        for (i, fam) in enumerate(("S1", "S2", "S3"))
            @test record_refresh_token!(store, rec("s$i", fam, 1_000); new_family = true)
        end
        @test record_refresh_token!(store, rec("o1", "O", 1_000; sub = "8"); new_family = true)
        # One of them mid-rotation (consumed, not yet recorded): it goes too, and its record is refused.
        @test consume_refresh_token!(store, "S2", "s2"; at = 0) isa RefreshTokenRecord
        @test revoke_refresh_subject!(store, "7") == 3
        @test revoke_refresh_subject!(store, "7") == 0
        @test revoke_refresh_subject!(store, "never-signed-in") == 0
        for (i, fam) in enumerate(("S1", "S2", "S3"))
            @test consume_refresh_token!(store, fam, "s$i"; at = 0).reason === :unknown
        end
        @test !record_refresh_token!(store, rec("s2b", "S2", 1_000); new_family = false)
        @test consume_refresh_token!(store, "O", "o1"; at = 0) isa RefreshTokenRecord
    end

    @testset "prune: drops a family at its lives_until, keeps a later one" begin
        store = make_store()
        @test record_refresh_token!(store, rec("p1", "P1", 1_000); new_family = true)
        @test record_refresh_token!(store, rec("p2", "P2", 3_000); new_family = true)
        @test prune_refresh_tokens!(store; at = 999) === nothing
        @test consume_refresh_token!(store, "P1", "nope"; at = 0).reason === :reused      # still there
        prune_refresh_tokens!(store; at = 1_000)                                           # inclusive
        @test consume_refresh_token!(store, "P1", "p1"; at = 0).reason === :unknown
        @test consume_refresh_token!(store, "P2", "p2"; at = 0) isa RefreshTokenRecord
    end

    @testset "the rotation round trip through the public functions" begin
        store = make_store()
        reason(f) = try; f(); nothing; catch e; e isa RefreshTokenError ? e.reason : rethrow(); end
        secret = rpad("contract", Nitro.Auth.MIN_JWT_SECRET_BYTES, '.')
        token = issue_refresh_token(store, "7"; secret, ttl = 600, max_age = 3_600)
        first = decode_jwt(token, secret)
        rotation = rotate_refresh_token(store, token; secret, ttl = 600)
        next = decode_jwt(rotation.refresh_token, secret)
        @test next["fam"] == first["fam"] && next["fam_exp"] == first["fam_exp"]
        @test rotation.access_claims["sub"] == "7"
        # The spent token is a reuse, which revokes the family, and the successor dies with it.
        @test reason(() -> rotate_refresh_token(store, token; secret)) === :reused
        @test reason(() -> rotate_refresh_token(store, rotation.refresh_token; secret)) === :unknown
        # Sign-out, and sign-out everywhere.
        again = issue_refresh_token(store, "7"; secret)
        revoke_refresh_token(store, again; secret)
        @test reason(() -> rotate_refresh_token(store, again; secret)) === :unknown
        devices = [issue_refresh_token(store, "7"; secret) for _ in 1:2]
        @test revoke_refresh_subject(store, "7") == 2
        @test all(t -> reason(() -> rotate_refresh_token(store, t; secret)) === :unknown, devices)
    end
    return nothing
end

end
