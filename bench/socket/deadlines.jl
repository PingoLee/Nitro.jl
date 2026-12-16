# The #782 deadline repro: does a process pay more CPU per round trip through Reseau's poller when
# read deadlines are armed on its idle sockets (N, DEADLINE_S), or re-armed per round trip as HTTP.jl
# does per request (CHURN_EVERY)? No web framework in L1, no ORM, no database. Driven by deadlines.sh,
# which starts one of these per cell and round.
#
#   W workers (Threads.@spawn), each owning one TCP connection to the echo peer (deadlines_peer.jl),
#   do 64-byte round trips back to back. Each read parks in Reseau's `pollwait!`, the path a
#   Postgres.jl statement's read takes.
#
#   N idle connections, opened by the driver's idle client and accepted here:
#     ARMING=L1  a Reseau listener; each accepted connection gets a task that arms a read deadline with
#                `TCP.set_read_deadline!` (the call HTTP.jl's internal `_set_read_deadline!` makes) and
#                parks in a 1-byte read, as an HTTP.jl connection waiting for its next request does.
#                HTTP.jl is not loaded.
#     ARMING=L2  `HTTP.listen!(...; idle_timeout = D, read_header_timeout = D)`; each idle client sends
#                one request and holds the connection, so HTTP.jl arms its idle deadline itself.
#   DEADLINE_S=0 is the off state: no deadline (L1) or both timeouts at 0 (L2).
#
#   CHURN_EVERY=k > 0 makes every k-th round trip arm and clear deadlines on the worker's OWN socket,
#   in the order HTTP.jl's keep-alive loop does per request with both timeouts set: the idle deadline
#   (now + 120 s) while the read waits, then the next request's header deadline (now + 15 s), then
#   the body's clear to 0 (`read_timeout = 0`). Three `schedule_deadlines!` per churned round trip.
#
#   CHURN_C2=1 sends those three calls to a SECOND connection each worker owns instead (`c2`): it
#   says hello once (marked silent, so the peer never writes to it), then a helper task holds it
#   parked in a 1-byte read, the shape of an HTTP.jl connection between requests. The round trips
#   stay on the first connection, which then never carries a deadline. C2_DEADLINE_S > 0 is the
#   probe: one deadline on each `c2`, no churn; the helper reports when its read ends and why.
#
# One measured window per process. The idle deadlines are 120 s, and a process alive through a whole
# interleaved pass would see them expire mid-pass. Per-thread CPU is read from /proc/self/task/*/stat
# at the window's two edges. Thread roles follow #782 run 3: main is tid == pid, the poller is the
# last-created thread (checked against its current syscall, which must be epoll_wait), default is
# the busiest nthreads(:default) of the rest.
#
# Never sleep through Reseau here (`IOPoll.sleep`, `timedwait`): those push a timer entry into the
# poller heap, the structure under test. `Base.sleep` is libuv's.

const ARMING = get(ENV, "ARMING", "L1")
const N = parse(Int, get(ENV, "N", "0"))
const DEADLINE_S = parse(Float64, get(ENV, "DEADLINE_S", "0"))
const W = parse(Int, get(ENV, "W", "50"))
const PEER_PORT = parse(Int, get(ENV, "PEER_PORT", "9190"))
const IDLE_PORT = parse(Int, get(ENV, "IDLE_PORT", "9191"))
const WARM_S = parse(Float64, get(ENV, "WARM_S", "5"))
const WINDOW_S = parse(Float64, get(ENV, "WINDOW_S", "6"))
const HOLD_S = parse(Float64, get(ENV, "HOLD_S", "0"))      # W=0: keep the idle side up this long, then exit
const STRACE_S = parse(Float64, get(ENV, "STRACE_S", "0"))  # >0: no window; print TICK lines for strace
const CHURN_EVERY = parse(Int, get(ENV, "CHURN_EVERY", "0"))
const CHURN_C2 = get(ENV, "CHURN_C2", "0") == "1"
# bench/h1-conn-budget: which sequence a churned round trip makes. `http` (A5): HTTP.jl's three calls
# above. `nitro` (A5m): Nitro main's four, the three plus the post-handler `set_deadline!(0)`, which
# Reseau returns early from (both sides already 0). `dl` (A5d): V-dl's one, the idle deadline. `coarse`
# (A5c): V-coarse's, three atomic swaps of a per-worker field, with one sweeper task reading them
# every second, and no Reseau call.
const CHURN_SEQ = get(ENV, "CHURN_SEQ", "http")
const COARSE_DL = [Threads.Atomic{Int64}(0) for _ in 1:1024]
const C2_DEADLINE_S = parse(Float64, get(ENV, "C2_DEADLINE_S", "0"))
const NEED_C2 = CHURN_C2 || C2_DEADLINE_S > 0
const SILENT = Int64(0x544e454c4953)   # "SILENT": the hello's 4th word, so the peer never writes back
const LOCK_PROFILE = get(ENV, "LOCK_PROFILE", "0") == "1"   # diagnostic: count contended locks over the window
const LABEL = get(ENV, "LABEL", "-")
const MSG = 64

ARMING in ("L1", "L2") || error("ARMING=$ARMING: expected L1 or L2")
const Reseau = Base.require(Base.PkgId(Base.UUID("802f3686-a58f-41ce-bb0c-3c43c75bba36"), "Reseau"))
const TCP = Reseau.TCP
if ARMING == "L2"
    using HTTP
end

const OUT_LOCK = ReentrantLock()
say(xs...) = lock(OUT_LOCK) do
    println(stdout, xs...)
    flush(stdout)
end

if STRACE_S > 0
    # ptrace_scope = 1 lets only an ancestor attach; this process lets any of the user's own do so.
    ccall(:prctl, Cint, (Cint, Culong, Culong, Culong, Culong), 0x59616d61, typemax(Culong), 0, 0, 0) == 0 ||
        error("prctl(PR_SET_PTRACER) failed")
end

# --- per-thread CPU ------------------------------------------------------------------------------

# tid => (starttime, utime + stime), in clock ticks.
function thread_ticks()
    d = Dict{Int, Tuple{Int, Int}}()
    for t in readdir("/proc/self/task")
        s = try
            read("/proc/self/task/$t/stat", String)
        catch
            continue
        end
        f = split(s[findlast(')', s) + 2:end])
        d[parse(Int, t)] = (parse(Int, f[20]), parse(Int, f[12]) + parse(Int, f[13]))
    end
    return d
end

function find_poller(d)
    best = (typemin(Int), typemin(Int))
    for (tid, (st, _)) in d
        (st, tid) > best && (best = (st, tid))
    end
    return best[2]
end
current_syscall(tid) = try
    parse(Int, first(split(read("/proc/self/task/$tid/syscall", String))))
catch
    -1
end

# --- idle side -----------------------------------------------------------------------------------

const HELD = Threads.Atomic{Int}(0)
const CLOSED = Threads.Atomic{Int}(0)   # idle connections that ended before the run did

function deadline_ns()
    return Int64(time_ns()) + round(Int64, DEADLINE_S * 1e9)
end

function hold_l1(conn)
    buf = zeros(UInt8, 1)
    DEADLINE_S > 0 && TCP.set_read_deadline!(conn, deadline_ns())
    Threads.atomic_add!(HELD, 1)
    try
        while true
            n = readbytes!(conn, buf, 1; all = false)
            n == 0 && break                                   # the client went away
            DEADLINE_S > 0 && TCP.set_read_deadline!(conn, deadline_ns())   # A4: a byte re-arms it
        end
    catch err
        err isa TCP.DeadlineExceededError || err isa TCP.NetClosingError || rethrow()
    finally
        Threads.atomic_add!(CLOSED, 1)
        close(conn)
    end
end

function start_idle_side()
    if ARMING == "L1"
        listener = TCP.listen(TCP.loopback_addr(IDLE_PORT))
        Threads.@spawn while true
            conn = try
                TCP.accept(listener)
            catch
                break
            end
            Threads.@spawn hold_l1(conn)
        end
        return listener
    else
        handler = HTTP.streamhandler(function (req)
            Threads.atomic_add!(HELD, 1)
            return Response(200, "ok")
        end)
        return HTTP.listen!(handler, "127.0.0.1", IDLE_PORT;
                            idle_timeout = DEADLINE_S, read_header_timeout = DEADLINE_S)
    end
end

# --- workers -------------------------------------------------------------------------------------

const PHASE_RUN = Threads.Atomic{Bool}(true)
const SLOT = 8                         # one 64-byte line per worker counter
const COUNTS = zeros(Int, SLOT * max(W, 1))
const FAULT = Threads.Atomic{Int}(0)

# A worker's second connection, never read by the worker: a parked 1-byte read. Its end is reported
# only if a deadline or the peer ended it; the worker closing it at the end of the run is silent.
const C2_ENDED = Threads.Atomic{Int}(0)
function hold_c2(c2, w::Int, armed_at::Float64)
    buf = zeros(UInt8, 1)
    try
        n = readbytes!(c2, buf, 1; all = false)
        Threads.atomic_add!(C2_ENDED, 1)
        say("C2END worker=$w reason=$(n == 0 ? "eof" : "data") after=$(round(time() - armed_at; digits = 2))")
    catch err
        if err isa TCP.DeadlineExceededError
            Threads.atomic_add!(C2_ENDED, 1)
            say("C2END worker=$w reason=deadline after=$(round(time() - armed_at; digits = 2))")
        elseif !(err isa TCP.NetClosingError)
            rethrow()
        end
    end
end

# `target` is the socket the churn re-arms: `conn` itself (A5, A6) or the worker's `c2` (A7).
function worker(conn, w::Int, target)
    out = zeros(UInt8, MSG)
    inb = zeros(UInt8, MSG)
    me = getpid()
    seq = 0
    GC.@preserve out begin
        p = Ptr{Int64}(pointer(out))
        unsafe_store!(p, Int64(me), 1)
        unsafe_store!(p, Int64(w), 2)
    end
    i = SLOT * (w - 1) + 1
    try
        while PHASE_RUN[]
            seq += 1
            churn = CHURN_EVERY > 0 && seq % CHURN_EVERY == 0
            if churn
                if CHURN_SEQ == "coarse"
                    Threads.atomic_xchg!(COARSE_DL[w], Int64(time_ns()) + Int64(120_000_000_000))
                else
                    TCP.set_read_deadline!(target, Int64(time_ns()) + Int64(120_000_000_000))
                end
            end
            GC.@preserve out unsafe_store!(Ptr{Int64}(pointer(out)), Int64(seq), 3)
            write(conn, out)
            n = readbytes!(conn, inb, MSG; all = true)
            if churn
                if CHURN_SEQ == "http" || CHURN_SEQ == "nitro"
                    TCP.set_read_deadline!(target, Int64(time_ns()) + Int64(15_000_000_000))
                    TCP.set_read_deadline!(target, Int64(0))
                    CHURN_SEQ == "nitro" && TCP.set_deadline!(target, Int64(0))
                elseif CHURN_SEQ == "coarse"
                    Threads.atomic_xchg!(COARSE_DL[w], Int64(time_ns()) + Int64(15_000_000_000))
                    Threads.atomic_xchg!(COARSE_DL[w], Int64(0))
                end
            end
            if n != MSG || inb != out
                Threads.atomic_add!(FAULT, 1)
                say("FAULT worker=$w seq=$seq n=$n")
                break
            end
            @inbounds COUNTS[i] = seq
        end
    finally
        close(conn)
        target === conn || close(target)
    end
end

total_rt() = sum(@view COUNTS[1:SLOT:end])

# --- the run -------------------------------------------------------------------------------------

function main()
    pid = getpid()
    idle = start_idle_side()
    t_before = thread_ticks()
    say("READY pid=$pid arming=$ARMING N=$N deadline_s=$DEADLINE_S W=$W threads=$(Threads.nthreads(:default)),$(Threads.nthreads(:interactive)) reseau=$(pkgversion(Reseau))")
    t_wait = time()
    while HELD[] < N
        time() - t_wait > 120 && (say("ERROR held $(HELD[]) of $N after 120 s"); exit(2))
        sleep(0.05)
    end
    t_held = thread_ticks()
    poller = find_poller(t_held)
    # Idle now (no worker yet): the poller must be parked in epoll_wait (232) / epoll_pwait (281).
    sc = -1
    for _ in 1:40
        sc = current_syscall(poller)
        sc in (232, 281) && break
        sleep(0.025)
    end
    setup_poller = t_held[poller][2] - get(t_before, poller, (0, 0))[2]
    setup_other = maximum((v[2] - get(t_before, tid, (0, 0))[2] for (tid, v) in t_held if tid != poller); init = 0)
    say("HELD n=$(HELD[]) poller=$poller syscall=$sc setup_poller_ticks=$setup_poller setup_other_max_ticks=$setup_other")

    if W == 0
        sleep(HOLD_S)
        say("DONE closed=$(CLOSED[])")
        return
    end
    tasks = Task[]
    for w in 1:W
        conn = TCP.connect(TCP.loopback_addr(PEER_PORT))
        target = conn
        if NEED_C2
            c2 = TCP.connect(TCP.loopback_addr(PEER_PORT))
            hello = zeros(Int64, MSG ÷ 8)
            hello[1] = pid; hello[2] = w; hello[4] = SILENT
            write(c2, reinterpret(UInt8, hello))
            armed_at = time()
            C2_DEADLINE_S > 0 && TCP.set_read_deadline!(c2, Int64(time_ns()) + round(Int64, C2_DEADLINE_S * 1e9))
            w == 1 && say("C2ARMED $(round(Int, 1000armed_at)) deadline_s=$C2_DEADLINE_S")
            Threads.@spawn hold_c2(c2, w, armed_at)
            CHURN_C2 && (target = c2)
        end
        push!(tasks, Threads.@spawn worker(conn, w, target))
    end
    # A5c's sweeper: every second, every worker's field read, none ever past (120 s, 15 s, 0). On
    # the interactive pool when there is one, as V-coarse runs it.
    if CHURN_SEQ == "coarse"
        Threads.@spawn (Threads.nthreads(:interactive) > 0 ? :interactive : :default) while PHASE_RUN[]
            Base.sleep(1.0)
            now = Int64(time_ns())
            for w in 1:W
                d = COARSE_DL[w][]
                d > 0 && d <= now && Threads.atomic_cas!(COARSE_DL[w], d, Int64(-1))
            end
        end
    end
    sleep(WARM_S)
    if STRACE_S > 0
        say("STRACE pid=$pid poller=$poller")
        t_end = time() + STRACE_S
        while time() < t_end
            say("TICK $(time()) $(total_rt())")
            sleep(0.5)
        end
    else
        LOCK_PROFILE && Threads.lock_profiling(true)
        k0 = Threads.LOCK_CONFLICT_COUNT[]
        c0 = total_rt(); d0 = thread_ticks(); t0 = time()
        sleep(WINDOW_S)
        c1 = total_rt(); d1 = thread_ticks(); t1 = time()
        k1 = Threads.LOCK_CONFLICT_COUNT[]
        LOCK_PROFILE && (Threads.lock_profiling(false);
            say("LOCKS conflicts=$(k1 - k0) per_s=$(round(Int, (k1 - k0) / (t1 - t0))) per_rt=$(round((k1 - k0) / (c1 - c0); digits = 4))"))
        span = t1 - t0
        delta(tid) = d1[tid][2] - get(d0, tid, (0, 0))[2]
        both = [tid for tid in keys(d1) if haskey(d0, tid)]
        rest = sort!([delta(tid) for tid in both if tid != pid && tid != poller]; rev = true)
        k = Threads.nthreads(:default)
        dflt = sum(rest[1:min(k, length(rest))])
        tot = sum(delta, both)
        closed_in_window = CLOSED[]
        rt = c1 - c0
        # The last field: contended locks per second in the window (LOCK_PROFILE=1), else `-`.
        say("RESULT\t$LABEL\t$ARMING\t$N\t$DEADLINE_S\t$W\t$k,$(Threads.nthreads(:interactive))\t$rt\t",
            round(span; digits = 3), "\t", round(rt / span; digits = 0), "\t$tot\t$dflt\t$(delta(poller))\t",
            "$(delta(pid))\t$poller\t$sc\t$closed_in_window\t$(length(both))\t", round(Int, 1000t0), "\t", round(Int, 1000t1),
            "\t", LOCK_PROFILE ? string(round(Int, (k1 - k0) / (t1 - t0))) : "-")
    end
    PHASE_RUN[] = false
    foreach(wait, tasks)
    say("TOTAL rt=$(total_rt()) faults=$(FAULT[]) closed=$(CLOSED[]) c2_ended=$(C2_ENDED[])")
end

main()
exit(FAULT[] == 0 ? 0 : 1)
