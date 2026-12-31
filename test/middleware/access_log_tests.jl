@testitem "AccessLog middleware" tags=[:middleware] setup=[NitroCommon] begin
# `AccessLog`'s writer flushes in `on_stopped`, after the drain (#811), so a test that stands in
# for `terminate` runs both teardown phases, in `terminate`'s order.
full_stop!(lf) = (Nitro.Core.Types.shutdown(lf); Nitro.Core.Types.stopped(lf); nothing)

using Nitro.Core
using Nitro
using Dates
using Random
using Sockets

# Collect sink deliveries under a lock — the sink runs on the writer task/thread.
function collecting_sink()
    records = AccessRecord[]
    lk = ReentrantLock()
    sink = recs -> lock(() -> append!(records, recs), lk)
    return records, sink
end

@testset "captures a request and delivers it to the sink" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; batch = 10, annotate = req -> Dict{Symbol, Any}(:user => "u1"))
    handler = lf.middleware(req -> Response(201, "created"))

    startup(lf)
    resp = handler(Request("POST", "/api/things?limit=5"))
    @test resp.status == 201                 # response passes through unchanged
    full_stop!(lf)                             # flushes buffered records, waits for the writer

    @test length(records) == 1
    rec = records[1]
    @test rec.method == "POST"
    @test rec.path == "/api/things"
    @test rec.query === nothing              # redacted by default (#320)
    @test rec.status == 201
    @test rec.duration_ms >= 0
    @test rec.context[:user] == "u1"
end

# #320: the record used to carry the raw query and a prefix-sliced path, so a sink persisting
# it stored reset tokens and absolute-form credentials. The console log had redacted both since
# #39; the record now gets the same reduction, and the query only on opt-in.
@testset "records redact the query and URL credentials by default" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; batch = 10)
    handler = lf.middleware(req -> Response(200, "ok"))

    startup(lf)
    handler(Request("GET", "/reset?token=S3CRET-RESET-TOKEN"))
    handler(Request("GET", "http://alice:pa55w0rd@h.example/x?code=S3CRET-CODE"))
    handler(Request("GET", "//bob:pa55w0rd@evil.example/y?k=S3CRET"))
    handler(Request("GET", "/frag#part?k=S3CRET"))
    full_stop!(lf)

    @test [r.path for r in records] == ["/reset", "/x", "/y", "/frag"]
    for r in records
        @test r.query === nothing
        fields = string(r.path, r.query, r.user_agent, r.ip)
        @test !occursin("S3CRET", fields)
        @test !occursin("pa55w0rd", fields)
        @test !occursin("example", fields)
    end
end

@testset "log_query=true opts back into the raw query, never the credentials" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; batch = 10, log_query = true)
    handler = lf.middleware(req -> Response(200, "ok"))

    startup(lf)
    handler(Request("POST", "/api/things?limit=5"))
    handler(Request("GET", "http://alice:pa55w0rd@h.example/x?code=abc"))
    handler(Request("GET", "/q?a=1#frag"))          # the fragment is not part of the query
    handler(Request("GET", "/f#frag?a=1"))          # a '?' inside a fragment is no query
    handler(Request("GET", "/empty?"))              # an empty query is `nothing`, not ""
    handler(Request("GET", "/none"))
    full_stop!(lf)

    @test [r.query for r in records] == ["limit=5", "code=abc", "a=1", nothing, nothing, nothing]
    @test records[2].path == "/x"                   # opting into the query keeps the path reduced
    @test !occursin("pa55w0rd", string(records[2].path, records[2].query))
end

@testset "no query string → query is nothing" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink)
    handler = lf.middleware(req -> Response(200, "ok"))

    startup(lf)
    handler(Request("GET", "/health"))
    full_stop!(lf)

    @test length(records) == 1
    @test records[1].path == "/health"
    @test records[1].query === nothing
end

@testset "inactive middleware is a passthrough (no capture)" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink)
    handler = lf.middleware(req -> Response(200, "ok"))

    # No startup() → writer inactive; the request must still be served, nothing logged.
    resp = handler(Request("GET", "/health"))
    @test resp.status == 200
    @test isempty(records)
end

@testset "skip predicate excludes matching requests" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; skip = (req, resp) -> startswith(String(req.target), "/static/"))
    handler = lf.middleware(req -> Response(200, "ok"))

    startup(lf)
    handler(Request("GET", "/static/app.js"))   # skipped
    handler(Request("GET", "/api/data"))        # logged
    full_stop!(lf)

    @test length(records) == 1
    @test records[1].path == "/api/data"
end

# #401: `skip` used to be `req -> Bool`, called BEFORE the handler, so it could not see the status
# -- the one thing a scanner-probe filter needs. It now runs after, with the response.
@testset "skip runs after the handler and sees the response" begin
    records, sink = collecting_sink()
    seen = Any[]
    lf = AccessLog(sink; batch = 10, skip = (req, resp) -> begin
        push!(seen, resp === nothing ? nothing : resp.status)
        resp !== nothing && resp.status == 404
    end)
    handler = lf.middleware(req -> req.target == "/boom" ? error("boom") :
                                   Response(req.target == "/missing" ? 404 : 200, "x"))

    startup(lf)
    handler(Request("GET", "/missing"))          # 404 -> skipped
    handler(Request("GET", "/found"))            # 200 -> logged
    @test_throws ErrorException handler(Request("GET", "/boom"))   # resp === nothing -> logged
    full_stop!(lf)

    @test seen == [404, 200, nothing]            # (unpatched: skip was never given a response)
    @test [r.path for r in records] == ["/found", "/boom"]
    @test records[2].status == 500
end

@testset "skip can drop the record of a handler that threw" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; skip = (req, resp) -> resp === nothing)
    handler = lf.middleware(req -> error("boom"))
    startup(lf)
    @test_throws ErrorException handler(Request("GET", "/x"))
    full_stop!(lf)
    @test isempty(records)
end

@testset "a pre-#401 one-argument skip is refused at construction" begin
    @test_throws ArgumentError AccessLog(recs -> nothing; skip = req -> true)
    err = try AccessLog(recs -> nothing; skip = req -> true); nothing catch e; e end
    @test occursin("(req, resp)", sprint(showerror, err))
    # A typed two-argument hook is accepted even though it has no `(Request, Any)` method.
    @test AccessLog(recs -> nothing; skip = (req::Request, resp::Union{Nothing,Response}) -> false) isa
          LifecycleMiddleware
end

@testset "handler exception is logged as 500 then re-raised" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink)
    handler = lf.middleware(req -> error("boom"))

    startup(lf)
    @test_throws ErrorException handler(Request("GET", "/api/fail"))
    full_stop!(lf)

    @test length(records) == 1
    @test records[1].status == 500
    @test records[1].path == "/api/fail"
end

@testset "invalid capacity/batch are rejected" begin
    @test_throws ArgumentError AccessLog(recs -> nothing; capacity = 0)
    @test_throws ArgumentError AccessLog(recs -> nothing; batch = 0)
    @test_throws ArgumentError AccessLog(recs -> nothing; capacity = 4, unmatched_capacity = 0)
    @test_throws ArgumentError AccessLog(recs -> nothing; capacity = 4, unmatched_capacity = 5)
    @test_throws ArgumentError AccessLog(recs -> nothing; max_field_bytes = 14)   # marker size
    @test AccessLog(recs -> nothing; max_field_bytes = 15) isa LifecycleMiddleware
    @test AccessLog(recs -> nothing; capacity = 1) isa LifecycleMiddleware      # default budget >= 1
end

# What the router does on a miss (#401): the only thing that makes a record unmatched.
missed(status = 404) = req -> (Nitro.Core._mark_route_miss!(req); Response(status, "x"))

# A sink that parks on its first delivery (signalling `entered`) until the test
# releases it — lets us fill the buffer deterministically while the drain is stuck.
function blocking_sink()
    records = AccessRecord[]
    batch_sizes = Int[]
    lk = ReentrantLock()
    entered = Base.Event()
    release = Base.Event()
    first_call = Threads.Atomic{Bool}(true)
    sink = function (recs)
        Threads.atomic_xchg!(first_call, false) && notify(entered)
        wait(release)
        lock(lk) do
            push!(batch_sizes, length(recs))
            append!(records, recs)
        end
    end
    return (; records, batch_sizes, entered, release, sink)
end

@testset "overflow drops records instead of blocking the request" begin
    # capacity=2, batch=1: the drain pulls the first record into the (parked) sink,
    # leaving room for exactly `capacity` more before new records are dropped.
    s = blocking_sink()
    lf = AccessLog(s.sink; capacity = 2, batch = 1)
    handler = lf.middleware(req -> Response(200, "ok"))
    startup(lf)

    handler(Request("GET", "/api/1"))    # taken by the drain → parks in the sink
    wait(s.entered)                      # sink is now stuck; buffer is empty

    # With the drain parked, submit more than the buffer can hold. Every call must
    # return without blocking; the excess beyond `capacity` is dropped, not queued.
    for i in 2:6
        resp = handler(Request("GET", "/api/$i"))
        @test resp.status == 200         # request never blocks on the full buffer
    end

    notify(s.release)                    # let the sink (and drain) proceed
    full_stop!(lf)                         # drains buffered records, waits for the writer

    # Delivered = 1 in-flight + `capacity` (2) buffered = 3; the other 3 were dropped.
    @test length(s.records) == 3
end

@testset "buffered records drain together in one batch" begin
    s = blocking_sink()
    lf = AccessLog(s.sink; capacity = 100, batch = 100)
    handler = lf.middleware(req -> Response(200, "ok"))
    startup(lf)

    handler(Request("GET", "/api/1"))    # taken alone → first (parked) sink call
    wait(s.entered)
    for i in 2:4                          # queue up while the drain is parked
        handler(Request("GET", "/api/$i"))
    end

    notify(s.release)
    full_stop!(lf)

    @test length(s.records) == 4
    @test 3 in s.batch_sizes             # rec 2..4 delivered together in a single batch
end

@testset "a throwing sink never breaks request handling" begin
    calls = Threads.Atomic{Int}(0)
    sink = function (recs)
        Threads.atomic_add!(calls, length(recs))
        error("sink boom")               # swallowed by the writer, never reaches the request
    end
    lf = AccessLog(sink)
    handler = lf.middleware(req -> Response(200, "ok"))

    startup(lf)
    resp = handler(Request("GET", "/api/data"))
    @test resp.status == 200             # request unaffected by the failing sink
    full_stop!(lf)                         # must not hang despite the sink throwing

    @test calls[] >= 1                   # the sink really was invoked (and threw)
end

@testset "restart after shutdown logs again on a fresh buffer" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; batch = 10)
    handler = lf.middleware(req -> Response(200, "ok"))

    startup(lf)
    handler(Request("GET", "/api/first"))
    full_stop!(lf)                             # closes the first activation's channel

    startup(lf)                              # builds a fresh _Run; must not touch the old one
    handler(Request("GET", "/api/second"))
    full_stop!(lf)

    @test length(records) == 2
    @test records[1].path == "/api/first"
    @test records[2].path == "/api/second"
end

# #401: client-controlled fields are bounded. HTTP.jl's only limit is 64 KiB per line, so a probe
# flood could buffer ~1.25 GiB of paths and User-Agents before a sink saw any of it.
@testset "client-controlled fields are cut to max_field_bytes on a character boundary" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; batch = 10, log_query = true, max_field_bytes = 32)
    handler = lf.middleware(req -> Response(200, "ok"))
    marker = "…[truncated]"

    startup(lf)
    # '/' then 2-byte 'é's: the 18-byte budget beside the marker ends mid-character.
    handler(Request("GET", "/" * "é"^50 * "?" * "q"^100, ["User-Agent" => "u"^5000]))
    handler(Request("X"^100, "/short", ["User-Agent" => "curl/8"]))
    full_stop!(lf)

    long, short = records
    for v in (long.path, long.query, long.user_agent, short.method)
        @test ncodeunits(v) <= 32                # (unpatched: the full 5000-byte UA survives)
        @test endswith(v, marker)
        @test isvalid(v)                         # never a split character
    end
    @test long.path == "/" * "é"^8 * marker      # the straddling 'é' is dropped whole
    @test short.path == "/short"                 # short values are untouched
    @test short.user_agent == "curl/8"
    @test long.method == "GET"
end

# #401: when the buffer was full the NEWEST record was dropped, so a probe flood that filled it
# dropped the authenticated requests arriving during the sweep. Unmatched records now draw on
# their own smaller budget.
@testset "a flood of unmatched records cannot evict matched ones" begin
    s = blocking_sink()
    lf = AccessLog(s.sink; capacity = 4, unmatched_capacity = 1, batch = 1)
    probe = missed()
    handler = lf.middleware(req -> startswith(req.target, "/api") ? Response(200, "x") : probe(req))
    startup(lf)

    handler(Request("GET", "/api/0"))       # taken by the drain -> parks in the sink
    wait(s.entered)
    for i in 1:5
        handler(Request("GET", "/.env$i"))  # 1 buffered, 4 dropped against the unmatched budget
    end
    for i in 1:3
        handler(Request("GET", "/api/$i"))  # still room: capacity 4 - 1 unmatched = 3
    end

    notify(s.release)
    full_stop!(lf)

    matched = [r.path for r in s.records if r.matched]
    unmatched = [r.path for r in s.records if !r.matched]
    @test matched == ["/api/0", "/api/1", "/api/2", "/api/3"]   # (unpatched: only "/api/0")
    @test unmatched == ["/.env1"]
    @test all(r -> r.status == 404, filter(r -> !r.matched, s.records))
end

# The writer must hand back each unmatched reservation as it takes the record, or the budget leaks
# and unmatched logging stops for good after `unmatched_capacity` records (review of #401).
@testset "the unmatched budget is released as records drain" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; capacity = 4, unmatched_capacity = 1, batch = 1)
    handler = lf.middleware(missed())
    startup(lf)
    for i in 1:5
        handler(Request("GET", "/.env$i"))
        # Let the writer drain before the next one, so each lands in an empty budget.
        @test timedwait(() -> length(records) >= i, 10.0; pollint = 0.01) === :ok
    end
    full_stop!(lf)
    @test [r.path for r in records] == ["/.env$i" for i in 1:5]   # (leaky release: only "/.env1")
    @test all(r -> !r.matched, records)
end

# #561: `ts` is UTC. `Dates.now()` is glibc's `localtime_r`, which takes a process-wide lock per
# call, so every request thread queued on it. On a UTC-zoned host (CI runners) local time IS UTC
# and this cannot tell the two apart; the child-process item below sets a zone so it can.
@testset "ts is UTC, and the ip is the address as text (#561)" begin
    records, sink = collecting_sink()
    lf = AccessLog(sink; batch = 10)
    handler = lf.middleware(req -> Response(200, "ok"))
    startup(lf)
    before = now(UTC)
    for ip in (ip"203.0.113.9", ip"0.0.0.0", ip"255.255.255.255", ip"10.0.1.100", ip"2001:db8::1")
        req = Request("GET", "/ip"); Nitro.Core.setip!(req, ip)
        handler(req)
    end
    handler(Request("GET", "/no-ip"))
    after = now(UTC)
    full_stop!(lf)
    @test all(r -> before <= r.ts <= after, records)
    @test [r.ip for r in records] ==
          ["203.0.113.9", "0.0.0.0", "255.255.255.255", "10.0.1.100", "2001:db8::1", nothing]
end

@testset "the IPv4 formatter writes what string(ip) writes" begin
    ipstr = Nitro.Core.Middleware.StructuredAccessLogMiddleware._ip_string
    rng = Random.RandomDevice()       # a testset reseeds the global RNG
    sample = [IPv4(rand(rng, UInt32)) for _ in 1:10_000]
    @test filter(ip -> ipstr(ip) != string(ip), sample) == IPv4[]
    @test ipstr("set by an app") == "set by an app"          # `setip!` is untyped
    @test ipstr(ip"::ffff:192.0.2.1") == string(ip"::ffff:192.0.2.1")
end

end # @testitem

# #401, end to end: `matched` is the ROUTER's verdict (`route_missed`), so it has to survive the
# real pipeline -- a handler's own 404 is matched, a router miss is not, a static mount's miss (a
# catch-all leaf that defers to the router's 404) is not either, and a request a guard or
# middleware REFUSED on a real route is matched: it never reached a lookup that came up empty.
@testitem "AccessLog matched marker through the pipeline" tags=[:middleware] setup=[NitroCommon] begin
# `AccessLog`'s writer flushes in `on_stopped`, after the drain (#811), so a test that stands in
# for `terminate` runs both teardown phases, in `terminate`'s order.
full_stop!(lf) = (Nitro.Core.Types.shutdown(lf); Nitro.Core.Types.stopped(lf); nothing)

using Nitro
using HTTP
# Not `using Nitro.Core`: its `urlpatterns` would collide with `Nitro`'s (src/methods.jl).
using Nitro.Core: startup, shutdown

records = AccessRecord[]
lk = ReentrantLock()
lf = AccessLog(recs -> lock(() -> append!(records, recs), lk); batch = 100)
deny = handle -> req -> Response(403, "denied")

root = mktempdir()
write(joinpath(root, "a.txt"), "a")
app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/real", () -> "ok"),
    path("/gone", () -> Response(404, "no such thing")),
    path("/admin", () -> "secret"; middleware = [deny]),   # a route-level guard refusing
)
staticfiles(app, root, "static")

startup(lf)
for (method, target) in [("GET", "/real"), ("GET", "/gone"), ("GET", "/.env"),
                         ("GET", "/static/a.txt"), ("GET", "/static/nope"),
                         ("POST", "/static/a.txt"), ("GET", "/admin")]
    internalrequest(app, Request(method, target); middleware = [lf])
end
# A global middleware after AccessLog refusing before the router runs.
internalrequest(app, Request("PUT", "/real"); middleware = [lf, deny])
full_stop!(lf)

got = Dict((r.method, r.path) => (r.status, r.matched) for r in records)
@test got[("GET", "/real")] == (200, true)
@test got[("GET", "/gone")] == (404, true)            # the handler's own 404 is a real request
@test got[("GET", "/.env")] == (404, false)           # a router miss
@test got[("GET", "/static/a.txt")] == (200, true)
@test got[("GET", "/static/nope")] == (404, false)    # a mount miss is a miss too
@test got[("POST", "/static/a.txt")] == (405, false)  # as is the mount's 405
@test got[("GET", "/admin")] == (403, true)           # a guard's denial is NOT a probe
@test got[("PUT", "/real")] == (403, true)            # nor is a global refusal before routing

# The documented probe filter keeps everything but the misses -- the denials included.
kept = AccessRecord[]
lf2 = AccessLog(recs -> lock(() -> append!(kept, recs), lk); batch = 100,
                skip = (req, resp) -> route_missed(req))
startup(lf2)
for target in ["/real", "/gone", "/.env", "/wp-login.php", "/static/nope", "/admin"]
    internalrequest(app, Request("GET", target); middleware = [lf2])
end
full_stop!(lf2)
@test sort([r.path for r in kept]) == ["/admin", "/gone", "/real"]
end

# The no-route answers outside the router proper. The prefix strip's 404 and OriginForm's 400 sit
# outside `compose`, so only the console line (and any other framework-level reader) sees them --
# assert the marker directly. The retired auto-HEAD is a router LEAF that answers a method miss,
# so the router's own miss path never marks it.
@testitem "route_missed marks every no-route answer" tags=[:middleware] setup=[NitroCommon] begin
using HTTP
using Nitro

strip = Nitro.Core.PrefixStripMiddleware("/api", Nitro.Core.Types.MissResponses(Response(404), Response(405)))(req -> Response(200, "in"))
outside = Request("GET", "/elsewhere")
@test strip(outside).status == 404
@test route_missed(outside)
inside = Request("GET", "/api/x")
@test strip(inside).status == 200
@test !route_missed(inside)

origin = Nitro.Core.OriginFormMiddleware()(req -> Response(200, "in"))
traversal = Request("GET", "/../etc/passwd")
@test origin(traversal).status == 400
@test route_missed(traversal)
@test !route_missed(let r = Request("GET", "/fine"); origin(r); r end)

app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/swap", () -> "ok"))
urlpatterns(app, "", path("/swap", (ws::Nitro.WebSocket) -> nothing; method = "WEBSOCKET"))
head = Request("HEAD", "/swap")
@test internalrequest(app, head).status == 405
@test route_missed(head)                     # (unpatched: false -- a leaf answered)
end

# A miss belongs to the request shape that missed. A global fallback that rewrites a 404 to a
# served target must not leave the request reading as a miss, or the documented probe filter
# drops a request a route served (delta review of #401).
@testitem "route_missed follows a re-dispatched request" tags=[:middleware] setup=[NitroCommon] begin
using HTTP
using Nitro
app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/real", () -> "ok"))
fallback = handle -> req -> begin
    resp = handle(req)
    resp.status == 404 || return resp
    req.target = "/real"
    return handle(req)
end
r = Request("GET", "/old-link")
@test internalrequest(app, r; middleware = [fallback]).status == 200
@test !route_missed(r)                       # (bare-`true` marker: still true)
miss = Request("GET", "/nowhere")
@test internalrequest(app, miss).status == 404
@test route_missed(miss)
end

# #401: the console line (`serve(access_log=true)`) had no hook at all; it now takes the same
# post-response `skip`.
@testitem "Console access log skip" tags=[:middleware] setup=[NitroCommon] begin
using Nitro
using HTTP

lines(mw, req, resp = Response(200)) = begin
    logger = Test.TestLogger()
    Base.CoreLogging.with_logger(logger) do
        mw(_req -> resp)(req)
    end
    [string(l.message) for l in logger.logs]
end

quiet = Nitro.Core.AccessLogMiddleware(skip = (req, resp) -> resp.status == 404)
@test isempty(lines(quiet, Request("GET", "/.env"), Response(404)))
@test length(lines(quiet, Request("GET", "/ok"))) == 1

# A throwing hook warns and the line is still written.
msgs = lines(Nitro.Core.AccessLogMiddleware(skip = (req, resp) -> error("hook boom")),
             Request("GET", "/ok"))
@test any(m -> occursin("access_log_skip hook errored", m), msgs)
@test any(m -> occursin("\"GET /ok\" 200", m), msgs)

# An interrupt is not a buggy hook: it propagates (#649). An overflow stays a warning, because this
# layer is outside the error boundary and the warning is the only record HTTP.jl would leave of it.
@test_throws InterruptException Nitro.Core.AccessLogMiddleware(
    skip = (req, resp) -> throw(InterruptException()))(_req -> Response(200))(Request("GET", "/ok"))
msgs = lines(Nitro.Core.AccessLogMiddleware(skip = (req, resp) -> throw(StackOverflowError())),
             Request("GET", "/ok"))
@test any(m -> occursin("access_log_skip hook errored", m), msgs)

# The old one-argument shape and a non-function are refused before `serve` touches the App.
@test_throws ArgumentError Nitro.Core.AccessLogMiddleware(skip = req -> true)
app = App(mod = @__MODULE__)
# `port`/`async`: should validation ever regress, this binds a free port and returns instead of
# blocking on 8080.
@test_throws ArgumentError serve(app; access_log_skip = req -> true, show_banner = false,
                                 port = get_free_port(), host = HOST, async = true)
@test_throws ArgumentError serve(app; access_log_skip = "nope", show_banner = false,
                                 port = get_free_port(), host = HOST, async = true)
@test !isopen(app.service)
end

# #159: the retention pruner. `AccessLog(sink; prune, retention, prune_interval)` schedules the
# app's `prune(cutoff)` through the shared `_janitor`, starting and stopping with the writer.
@testitem "AccessLog retention pruner" tags=[:middleware, :slow] setup=[NitroCommon] begin
# `AccessLog`'s writer flushes in `on_stopped`, after the drain (#811), so a test that stands in
# for `terminate` runs both teardown phases, in `terminate`'s order.
full_stop!(lf) = (Nitro.Core.Types.shutdown(lf); Nitro.Core.Types.stopped(lf); nothing)

using Nitro.Core
using Nitro
using Dates

# Records every cutoff it is handed, and the task that handed it, under a lock -- `prune` runs
# on the janitor task, and a stale tick can still push after `shutdown`, so reads go through
# the lock too.
function recording_prune()
    buf = DateTime[]
    tasks = Task[]
    lk = ReentrantLock()
    prune = cutoff -> lock(lk) do
        push!(buf, cutoff)
        push!(tasks, current_task())
    end
    count() = lock(() -> length(buf), lk)
    cutoffs() = lock(() -> copy(buf), lk)
    tasks_since(n) = lock(() -> tasks[n+1:end], lk)
    return cutoffs, prune, count, tasks_since
end

# Poll instead of sleeping a fixed time: a loaded CI box can be slow to schedule the janitor.
function wait_for(cond; timeout = 10.0)
    t = time()
    while !cond()
        time() - t > timeout && return false
        sleep(0.01)
    end
    return true
end

@testset "prune runs every interval with cutoff = now(UTC) - retention (#561)" begin
    cutoffs, prune, count, tasks_since = recording_prune()
    lf = AccessLog(recs -> nothing; prune, retention = Day(90),
                   prune_interval = Millisecond(20))
    startup(lf)
    before = now(UTC)
    @test wait_for(() -> count() >= 3)                # it keeps firing, not just once
    after = now(UTC)
    full_stop!(lf)

    # Each cutoff is 90 days behind the clock that stamps `AccessRecord.ts` (`now(UTC)`, #561).
    # Only the first three are bounded by `after`: on >1 thread a later tick can land between
    # `after` and `shutdown` -- pushes are in order, so these three were computed before
    # `wait_for` returned.
    @test all(c -> before - Day(90) - Second(5) <= c <= after - Day(90), cutoffs()[1:3])
end

@testset "a calendar retention is allowed" begin
    cutoffs, prune, count, tasks_since = recording_prune()
    lf = AccessLog(recs -> nothing; prune, retention = Month(3),
                   prune_interval = Millisecond(20))
    startup(lf)
    before = now(UTC)
    @test wait_for(() -> count() >= 1)
    after = now(UTC)
    full_stop!(lf)
    @test before - Month(3) - Second(5) <= cutoffs()[1] <= after - Month(3)   # first only, as above
end

@testset "no startup sweep: the first prune waits one interval" begin
    cutoffs, prune, count, tasks_since = recording_prune()
    lf = AccessLog(recs -> nothing; prune, retention = Day(1), prune_interval = Hour(1))
    startup(lf)
    sleep(0.2)
    @test count() == 0
    full_stop!(lf)
end

@testset "a throwing prune costs one tick, not the pruner or the writer" begin
    calls = Threads.Atomic{Int}(0)
    prune = function (cutoff)
        Threads.atomic_add!(calls, 1)
        error("prune boom")
    end
    records = AccessRecord[]
    lk = ReentrantLock()
    lf = AccessLog(recs -> lock(() -> append!(records, recs), lk); prune,
                   retention = Day(1), prune_interval = Millisecond(20))
    handler = lf.middleware(req -> Response(200, "ok"))

    startup(lf)
    @test wait_for(() -> calls[] >= 3)                # still ticking after throwing
    resp = handler(Request("GET", "/api/data"))
    @test resp.status == 200
    full_stop!(lf)
    @test length(records) == 1                        # the writer was unaffected
end

@testset "shutdown stops the pruner, and a restart does not leak a second one" begin
    cutoffs, prune, count, tasks_since = recording_prune()
    lf = AccessLog(recs -> nothing; prune, retention = Day(1),
                   prune_interval = Millisecond(50))

    startup(lf)
    @test wait_for(() -> count() >= 1)
    full_stop!(lf)
    sleep(0.2)                                        # let a stale tick, if any, land
    n = count()
    sleep(0.3)                                        # 6 intervals: a live pruner would tick
    @test count() == n                                # stopped

    startup(lf)
    startup(lf)                                       # idempotent: no second task
    t0 = count()
    @test wait_for(() -> count() >= t0 + 6)
    full_stop!(lf)
    # Identity, not a tick-rate bound: a leaked second pruner would interleave its own ticks
    # with the first's, and a rate bound goes red whenever a loaded runner oversleeps.
    @test length(unique(objectid.(tasks_since(t0)))) == 1
end

@testset "prune and retention go together; bad values fail at construction" begin
    sink = recs -> nothing
    # Match the message, so each case pins the guard that fired rather than any ArgumentError.
    function rejects(needle; kw...)
        try
            AccessLog(sink; kw...)
            return false
        catch e
            return e isa ArgumentError && occursin(needle, e.msg)
        end
    end
    @test rejects("go together"; prune = c -> nothing)
    @test rejects("go together"; retention = Day(90))
    @test rejects("must be positive"; prune = c -> nothing, retention = Day(0))
    @test rejects("must be positive"; prune = c -> nothing, retention = Day(-1))
    # Calendar intervals cannot be slept on -- rejected here, not on the first tick.
    @test rejects("fixed-length"; prune = c -> nothing, retention = Day(90),
                  prune_interval = Month(1))
    @test rejects("at least 1 millisecond"; prune = c -> nothing, retention = Day(90),
                  prune_interval = Millisecond(0))
    # An interval with no pruner to apply it to is refused, not validated by nobody and ignored.
    @test rejects("only applies to the retention pruner"; prune_interval = Hour(2))
    @test rejects("only applies to the retention pruner"; prune_interval = Month(1))
end

end # @testitem

# #443: the console line's timestamp no longer goes through `Dates.format` (~6.7 µs a request),
# but it must still print exactly what that call printed -- the line is parsed by whatever reads
# the logs.
@testitem "Console access log timestamp matches Dates.format (#443)" tags=[:middleware] setup=[NitroCommon] begin
using Dates
using Random
using Nitro
using HTTP

fmt(t) = Dates.format(t, "yyyy-mm-ddTHH:MM:SS")
edges = [DateTime(0, 1, 1), DateTime(1, 1, 1), DateTime(999, 12, 31, 23, 59, 59),
         DateTime(1000, 1, 1), DateTime(2026, 10, 3, 9, 5, 7), DateTime(2026, 12, 31, 23, 59, 59, 999),
         DateTime(9999, 12, 31, 23, 59, 59), DateTime(10000, 1, 1), DateTime(-1, 6, 15, 12)]
for t in edges
    @test Nitro.Core._iso_seconds(t) == fmt(t)
end
# A spread of ordinary instants, from `RandomDevice` because `@testset` reseeds the default RNG.
rng = Random.RandomDevice()
lo, hi = Dates.value(DateTime(1970)), Dates.value(DateTime(2100))
for _ in 1:2000
    t = DateTime(Dates.UTM(rand(rng, lo:hi)))
    @test Nitro.Core._iso_seconds(t) == fmt(t)
end

# And through the layer: the line still opens with that timestamp.
logger = Test.TestLogger()
Base.CoreLogging.with_logger(logger) do
    Nitro.Core.AccessLogMiddleware()(req -> Response(200))(Request("GET", "/x"))
end
# No address is spelled `-` (#1009).
@test occursin(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d - - - \"GET /x\" 200$",
               string(only(logger.logs).message))
end

# #701: the console stamp is formatted once per second and shared between request threads, so
# `localtime_r`'s process-wide lock is taken once a second instead of once a line. It must still
# print what `_iso_seconds(now())` prints at that instant, on every thread, past the second it was
# cached in.
@testitem "Console access stamp is cached per second, never stale (#701)" tags=[:middleware] setup=[NitroCommon] begin
using Dates
using Nitro

stamp = Nitro.Core._console_stamp
local_now() = Nitro.Core._iso_seconds(now())

# Within one second a stamp is the cached string itself, not a copy. Compared by `pointer`:
# `===` on two `String`s compares their content, so it would pass without any cache. Retried in
# case a pair of calls straddles a second boundary.
shared = Ref(false)
for _ in 1:100
    t0 = Libc.TimeVal().sec
    a, b = stamp(), stamp()
    if Libc.TimeVal().sec == t0
        shared[] = pointer(a) == pointer(b)
        break
    end
end
@test shared[]

# Every stamp falls between `now()` read just before and just after it, on every thread, for long
# enough to cross at least one second: a cache that is never refreshed fails here.
out_of_window = Threads.Atomic{Int}(0)
deadline = time() + 1.5
@sync for _ in 1:max(2, Threads.nthreads())
    Threads.@spawn while time() < deadline
        before = local_now(); s = stamp(); after = local_now()
        before <= s <= after || Threads.atomic_add!(out_of_window, 1)
    end
end
@test out_of_window[] == 0
end

# #701, where a zone can be set (#561's reasoning: CI runners are UTC, so local time and UTC agree
# in-process). At UTC+14 a stamp that slipped to UTC would be 14 hours behind `now()`.
@testitem "Console access stamp is local time whatever the zone (#701)" tags=[:middleware, :slow] setup=[NitroCommon] begin
    using Test
    using Nitro

    code = """
    using Nitro, Dates
    before = Nitro.Core._iso_seconds(now())
    s = Nitro.Core._console_stamp()
    after = Nitro.Core._iso_seconds(now())
    print(before <= s <= after, " ", Dates.value(now() - now(UTC)))
    """
    # The child-process pattern of the #561 item below.
    cmd = addenv(`$(Base.julia_cmd()) --code-coverage=none --startup-file=no
                  --project=$(Base.active_project()) -e $code`, "TZ" => "UTC-14")
    out, err = IOBuffer(), IOBuffer()
    p = run(pipeline(ignorestatus(cmd); stdout = out, stderr = err))
    stdout_text, stderr_text = String(take!(out)), String(take!(err))
    failure = (p.exitcode, p.termsignal) == (0, 0) ? nothing :
        "child exit $(p.exitcode), signal $(p.termsignal); stderr: $(stderr_text)"
    @test failure === nothing

    fields = split(strip(stdout_text))
    @test length(fields) == 2
    if length(fields) == 2
        @test fields[1] == "true"                            # the stamp is `now()`, local time
        offset = tryparse(Int, fields[2])
        @test offset isa Int
        # Proof the zone took, so the line above could have failed. Windows' CRT reads `TZ` in
        # its own grammar, so only a POSIX libc is held to it.
        Sys.iswindows() || @test offset isa Int && offset > 13 * 3_600_000
    end
end

# #649: AccessLog's catches made no #254 carve-out, so Ctrl-C in a `skip` or `annotate` hook became
# a warning and the request carried on, and an overflow in a hook was reported as a buggy hook.
@testitem "AccessLog does not swallow an interrupt or an overflow (#649)" tags=[:middleware] setup=[NitroCommon] begin
# `AccessLog`'s writer flushes in `on_stopped`, after the drain (#811), so a test that stands in
# for `terminate` runs both teardown phases, in `terminate`'s order.
full_stop!(lf) = (Nitro.Core.Types.shutdown(lf); Nitro.Core.Types.stopped(lf); nothing)

using Nitro
using HTTP
using Nitro.Core: startup, shutdown

app = App(mod = @__MODULE__)
urlpatterns(app, "", path("/ok", () -> "ok"))

# What the request returned or threw, and every record logged while it ran.
function outcome(lf)
    logger = Test.TestLogger(; min_level = Base.CoreLogging.Debug)
    startup(lf)
    got = Base.CoreLogging.with_logger(logger) do
        try
            internalrequest(app, Request("GET", "/ok"); middleware = [lf])
        catch e
            e
        end
    end
    full_stop!(lf)
    return got, logger.logs
end
hook_warned(logs) = any(l -> occursin("hook errored", string(l.message)), logs)

hooks = (
    ("skip", exc -> AccessLog(_ -> nothing; skip = (req, resp) -> throw(exc))),
    ("annotate", exc -> AccessLog(_ -> nothing; annotate = req -> throw(exc))),
)

@testset "an interrupt in the $name hook reaches the caller" for (name, mk) in hooks
    got, logs = outcome(mk(InterruptException()))
    @test got isa InterruptException
    @test !hook_warned(logs)
end

@testset "an overflow in the $name hook is the error boundary's 500, not a hook warning" for (name, mk) in hooks
    got, logs = outcome(mk(StackOverflowError()))
    @test got isa Response && got.status == 500
    @test !hook_warned(logs)
    @test any(l -> l.level >= Base.CoreLogging.Error, logs)
end

@testset "an ordinary hook failure is still a warning, and the request is logged" for (name, mk) in hooks
    records = AccessRecord[]
    lk = ReentrantLock()
    lf = name == "skip" ?
        AccessLog(recs -> lock(() -> append!(records, recs), lk); skip = (req, resp) -> error("boom")) :
        AccessLog(recs -> lock(() -> append!(records, recs), lk); annotate = req -> error("boom"))
    got, logs = outcome(lf)
    @test got isa Response && got.status == 200
    @test hook_warned(logs)
    @test [r.path for r in records] == ["/ok"]
end

# The writer is a background task: an interrupt there ends the drain with one warning, the
# janitor's shape (#369), and a restart writes again. On the old code the sink's interrupt was a
# "sink failed" warning and the writer drained on, so "/while-stopped" was written too.
@testset "an interrupt in the sink stops the writer with one warning; a restart writes again" begin
    records = AccessRecord[]
    lk = ReentrantLock()
    interrupt_next = Threads.Atomic{Bool}(true)
    sink = function (recs)
        Threads.atomic_xchg!(interrupt_next, false) && throw(InterruptException())
        lock(() -> append!(records, recs), lk)
    end
    lf = AccessLog(sink; batch = 10)
    handler = lf.middleware(req -> Response(200, "ok"))
    logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
    messages() = lock(() -> [string(l.message) for l in logger.logs], logger.lock)
    stopped(ms) = count(m -> occursin("interrupt (Ctrl-C) reached the access-log writer", m), ms)
    Base.CoreLogging.with_logger(logger) do
        startup(lf)                                   # the writer inherits this logger
        handler(Request("GET", "/first"))        # its batch meets the interrupt
        @test timedwait(() -> stopped(messages()) == 1, 10.0; pollint = 0.05) === :ok
        handler(Request("GET", "/while-stopped"))
        full_stop!(lf)                                  # must not hang on the stopped writer
        startup(lf)
        handler(Request("GET", "/second"))
        full_stop!(lf)
    end
    ms = messages()
    @test stopped(ms) == 1
    @test !any(m -> occursin("sink failed", m), ms)
    @test [r.path for r in records] == ["/second"]
end
end

# #561, where a zone can be set. A test process has long since read its zone, and CI runners are
# UTC, where local time and UTC agree, so the in-process check above passes either way there.
# This child runs at UTC+14 (POSIX `UTC-14`): a `Dates.now()` stamp is then 14 hours off.
@testitem "AccessLog ts is UTC whatever the local zone (#561)" tags=[:middleware, :slow] setup=[NitroCommon] begin
    using Test
    using Nitro

    code = """
    using Nitro, HTTP, Dates
    recs = AccessRecord[]
    lf = AccessLog(r -> append!(recs, r); batch = 1)
    h = lf.middleware(req -> Response(200, "ok"))
    Nitro.Core.startup(lf)
    h(Request("GET", "/"))
    Nitro.Core.Types.shutdown(lf); Nitro.Core.Types.stopped(lf)
    print(Dates.value(recs[1].ts - now(UTC)), " ", Dates.value(now() - now(UTC)))
    """
    # `--code-coverage=none` and captured streams: the child-process pattern of
    # test/bodyparser_tests.jl `run_child`, for the reasons written there (#84, #244, #273).
    cmd = addenv(`$(Base.julia_cmd()) --code-coverage=none --startup-file=no
                  --project=$(Base.active_project()) -e $code`, "TZ" => "UTC-14")
    out, err = IOBuffer(), IOBuffer()
    p = run(pipeline(ignorestatus(cmd); stdout = out, stderr = err))
    stdout_text, stderr_text = String(take!(out)), String(take!(err))
    failure = (p.exitcode, p.termsignal) == (0, 0) ? nothing :
        "child exit $(p.exitcode), signal $(p.termsignal); stderr: $(stderr_text)"
    @test failure === nothing

    vals = tryparse.(Int, split(strip(stdout_text)))
    @test length(vals) == 2 && all(v -> v isa Int, vals)
    if length(vals) == 2 && all(v -> v isa Int, vals)
        ts_minus_utc, local_offset = vals
        @test abs(ts_minus_utc) < 60_000                     # ms: the record is UTC
        # Proof the zone took, so the line above could have failed. Windows' CRT reads `TZ` in
        # its own grammar, so only a POSIX libc is held to it.
        Sys.iswindows() || @test local_offset > 13 * 3_600_000
    end
end

# #811: `AccessLog`'s writer used to stop in `on_shutdown`, which `terminate` runs BEFORE the drain,
# so the two kinds of request the drain exists to finish lost their records, silently: one in
# flight when the hook ran (its `put!` met a closed channel), and one admitted while the shutdown
# hooks were still running (the middleware saw `active == false` and skipped it). The writer now
# stops in `on_stopped`, after the drain, and both reach the sink.
@testitem "AccessLog records the requests terminate's drain finishes (#811)" tags=[:middleware, :network] setup=[NitroCommon] begin
using Nitro
using HTTP

records = AccessRecord[]
lk = ReentrantLock()
paths() = lock(() -> sort([r.path for r in records]), lk)
alog = AccessLog(recs -> lock(() -> append!(records, recs), lk); batch = 1)

@testset "both teardown phases are set" begin
    @test alog.on_shutdown !== nothing
    @test alog.on_stopped !== nothing
end

entered, gate = Channel{Nothing}(1), Channel{Nothing}(1)
function slow(req)
    put!(entered, nothing)
    take!(gate)
    return "slow"
end

app = App()
urlpatterns(app, "", path("/slow", slow), path("/during", () -> "during"))
port = get_free_port()
during = Ref(0)
# Listed BEFORE `alog`, so `terminate`'s LIFO teardown runs its `on_shutdown` AFTER `alog`'s: the
# request it makes is admitted while the listener is still accepting and `alog` has already been
# told the server is stopping.
probe = Nitro.LifecycleMiddleware(middleware = identity, on_shutdown = () ->
    (during[] = HTTP.get("http://$HOST:$port/during"; retry = false,
                         status_exception = false).status))
serve(app; host = HOST, port, async = true, show_banner = false, access_log = nothing,
      shutdown_timeout = 30, middleware = [probe, alog])
stopping = nothing
inflight = nothing
try
    @test timedwait(() -> isopen(app.service), 10.0) === :ok
    inflight = Threads.@spawn HTTP.get("http://$HOST:$port/slow"; retry = false,
                                       status_exception = false)
    take!(entered)                                    # `/slow` is inside its handler
    stopping = Threads.@spawn terminate(app)
    # The listener closes once the shutdown hooks are done, so the drain is now under way, with
    # `/slow` still in flight.
    @test timedwait(() -> !isopen(app.service), 20.0; pollint = 0.05) === :ok
    @test during[] == 200
    put!(gate, nothing)
    @test fetch(inflight).status == 200
    @test timedwait(() -> istaskdone(stopping), 30.0; pollint = 0.05) === :ok
    @test !istaskfailed(stopping)
    @test paths() == ["/during", "/slow"]
finally
    isready(gate) || put!(gate, nothing)
    stopping === nothing ? terminate(app) : wait(stopping)
end
end

# #1009: the request's `ip` / `peer_ip` are read through one total, typed helper each. The two
# readers that run after the response is built, the console line and `AccessLog`'s capture, read
# through it. Since #1049 step 5a both are typed fields of the request's state, so a foreign value
# cannot be stored; one a middleware keeps under the old key in its own values (`extensions(req)`,
# HTTP.jl's `req.context` until step 5b) is not read at all, and reaches the logs as no address.
@testitem "An :ip kept in the application's own values reaches the access logs as no address (#1009, #1049)" tags=[:middleware] setup=[NitroCommon] begin
using Nitro
using HTTP
using Sockets
using Nitro.Core: startup
full_stop!(lf) = (Nitro.Core.Types.shutdown(lf); Nitro.Core.Types.stopped(lf); nothing)

lines(mw, req) = begin
    logger = Test.TestLogger(; min_level = Base.CoreLogging.Info)
    Base.CoreLogging.with_logger(logger) do
        mw(_req -> Response(200))(req)
    end
    lock(() -> [string(l.message) for l in logger.logs], logger.lock)
end
# An address goes in the request's state; anything else goes in the application's own values
# (`Nitro.extensions`), which Nitro never reads. Through `setproperty!`, as Nitro writes it: since
# #1069 `peer_ip` lives in the state's cold half, which `setfield!` on the state cannot reach.
with_ip(key, value) = (r = Request("GET", "/x");
                       value isa Sockets.IPAddr ? setproperty!(Nitro.Core._state(r), key, value) :
                                                  (Nitro.extensions(r)[key] = value);
                       r)
SECRET = "s3cret-1009-7a7a"

@testset "the console line" begin
    mw = Nitro.Core.AccessLogMiddleware()
    @test only(lines(mw, with_ip(:ip, IPv4("203.0.113.7")))) |> m -> occursin(" - 203.0.113.7 - \"GET /x\" 200", m)
    @test only(lines(mw, with_ip(:ip, IPv6("2001:db8::1")))) |> m -> occursin(" - 2001:db8::1 - \"GET /x\" 200", m)
    # A foreign value prints `-`, never the value, and nothing throws.
    foreign = only(lines(mw, with_ip(:ip, SECRET)))
    @test occursin(" - - - \"GET /x\" 200", foreign)
    @test !occursin(SECRET, foreign)
    # An absent address is spelled the same way.
    @test occursin(" - - - \"GET /x\" 200", only(lines(mw, Request("GET", "/x"))))
end

@testset "AccessLog keeps the record, with no address" begin
    records = AccessRecord[]
    lk = ReentrantLock()
    lf = AccessLog(recs -> lock(() -> append!(records, recs), lk); batch = 10)
    handler = lf.middleware(req -> (Nitro.extensions(req)[:ip] = SECRET; Response(200, "ok")))
    logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
    Base.CoreLogging.with_logger(logger) do
        startup(lf)
        handler(Request("GET", "/foreign"))
        full_stop!(lf)
    end
    msgs = lock(() -> [string(l.message) for l in logger.logs], logger.lock)
    @test !any(m -> occursin("failed to capture", m), msgs)
    @test [(r.path, r.ip) for r in records] == [("/foreign", nothing)]
end

@testset "the accessors do not read it" begin
    for (key, read) in ((:ip, getip), (:peer_ip, getpeerip))
        @test read(with_ip(key, SECRET)) === nothing
    end
end

@testset "the helpers are total and typed" begin
    peek, peek_peer = Nitro.Core._peek_ip, Nitro.Core._peek_peer_ip
    for v in (IPv4("10.0.0.1"), IPv6("::1"))
        @test @inferred(Union{IPv4, IPv6, Nothing}, peek(with_ip(:ip, v))) === v
        @test @inferred(Union{IPv4, IPv6, Nothing}, peek_peer(with_ip(:peer_ip, v))) === v
    end
    @test @inferred(Union{IPv4, IPv6, Nothing}, peek(with_ip(:ip, SECRET))) === nothing
    @test peek(Request("GET", "/")) === nothing
    # `peer_ip` absent falls back to `ip`, as `getpeerip` falls back to `getip`.
    @test peek_peer(with_ip(:ip, IPv4("10.0.0.2"))) === IPv4("10.0.0.2")
    for R in (Request,)            # one request type since #1049 step 5b
        @test isempty(dynamic_calls(peek, (R,)))
        @test isempty(dynamic_calls(peek_peer, (R,)))
    end
end

# Static on the console line: no dynamic call in the layer's own body, and the line's text is
# never built from an `Any` -- an interpolation of one is a `string`/`print_to_string` call
# specialized on `Any`, whose every `print` then dispatches at run time.
@testset "no dynamic call, no Any, on the console line or in the capture" begin
    # The inferred type of every value a `string`/`print_to_string` call in `f` interpolates.
    function interpolated(f, types)
        found = Any[]
        for (ci, _) in code_typed(f, types; optimize = true), st in ci.code
            st isa Expr && st.head === :invoke || continue
            mi = st.args[1]
            mi isa Core.CodeInstance && (mi = mi.def)
            mi isa Core.MethodInstance && mi.def isa Method &&
                mi.def.name in (:string, :print_to_string) || continue
            for a in st.args[3:end]
                push!(found, a isa Core.SSAValue ? ci.ssavaluetypes[a.id] :
                             a isa Core.Argument ? ci.slottypes[a.n] : typeof(a))
            end
        end
        return found
    end
    # At the request type the transport builds: one concrete `Request` since #1049 step 5b (until
    # then HTTP.jl's `Request` was abstract over its body, #921).
    h = Nitro.Core.AccessLogMiddleware()(_req -> Response(200))
    AL = Nitro.Core.Middleware.StructuredAccessLogMiddleware
    for R in (Request,)
        @test isempty(dynamic_calls(h, (R,)))
        texts = interpolated(h, (R,))
        @test !isempty(texts) && !any(T -> T === Any, texts)
        # The one dynamic call `_capture!` keeps is `loggable` in its catch, on an exception.
        types = (AL._Run, R, Any, UInt64, Nothing, Bool, Int)
        @test all(c -> occursin("loggable", c), dynamic_calls(AL._capture!, types))
    end
end
end

# The record is captured after the handler returns, and `ExtractIP` resolves the client on the
# request itself, so the order of the two layers does not change the recorded address.
@testitem "AccessLog records the address ExtractIP resolved, in either order" tags=[:middleware] setup=[NitroCommon] begin
using Nitro
using Sockets
using Nitro.Core: startup
full_stop!(lf) = (Nitro.Core.Types.shutdown(lf); Nitro.Core.Types.stopped(lf); nothing)

const PROXY = ip"10.0.0.1"

# What `AccessLog` records for one request that a proxy at `PROXY` forwarded for 203.0.113.7.
function recorded_ip(chain)
    records = AccessRecord[]
    lk = ReentrantLock()
    log = AccessLog(recs -> lock(() -> append!(records, recs), lk); batch = 10)
    extract = ExtractIP(forwarded_header = :x_real_ip, trusted_proxies = ["10.0.0.1"])
    req = Request("GET", "/x", ["X-Real-IP" => "203.0.113.7"])
    Nitro.Core._state(req).ip = PROXY
    startup(log)
    chain(log.middleware, extract)(req)
    full_stop!(log)
    return only(records).ip
end

ok(_req) = Response(200, "ok")
@test recorded_ip((log, extract) -> extract(log(ok))) == "203.0.113.7"   # ExtractIP outermost
@test recorded_ip((log, extract) -> log(extract(ok))) == "203.0.113.7"   # AccessLog outermost
@test recorded_ip((log, _) -> log(ok)) == "10.0.0.1"                     # no ExtractIP: the socket peer
end
