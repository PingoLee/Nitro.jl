# The consumer process of the two-process test (`test/workers_consumer_e2e_tests.jl`): the same
# setup function as the web side, then `consume!` and nothing else, as a deployed consumer runs.
#
#   julia --threads=2,2 --project=<test env> consumer_e2e_child.jl <db spec> <outdir> <consumer id> <lease s> [mode [heartbeat s]]
#
# `mode`, when given and not empty: `oneshot` runs one run, or none, and returns (`max_runs = 1, exit_when_idle =
# true`); `interrupt` takes a SIGINT as a REPL does, as an `InterruptException`, not as an exit.
using Nitro, Nitro.Workers, PormG, SQLite, Dates
include(joinpath(@__DIR__, "consumer_e2e_setup.jl"))

# This process's stderr is the log file the test reads, and Julia opens a file as a buffered
# `IOStream`: unflushed, the log is empty while the consumer runs and lost when it is SIGKILLed,
# so the test's `dump_logs()` had nothing to show (#623). Every record is flushed as it is written.
struct FlushingLogger <: Base.CoreLogging.AbstractLogger
    inner::Base.CoreLogging.SimpleLogger
end
Base.CoreLogging.min_enabled_level(l::FlushingLogger) = Base.CoreLogging.min_enabled_level(l.inner)
Base.CoreLogging.shouldlog(l::FlushingLogger, args...) = Base.CoreLogging.shouldlog(l.inner, args...)
Base.CoreLogging.catch_exceptions(l::FlushingLogger) = Base.CoreLogging.catch_exceptions(l.inner)
function Base.CoreLogging.handle_message(l::FlushingLogger, args...; kwargs...)
    Base.CoreLogging.handle_message(l.inner, args...; kwargs...)
    flush(stderr)
end
Base.CoreLogging.global_logger(FlushingLogger(Base.CoreLogging.SimpleLogger(stderr)))
# So the heartbeat's `renew_compile_s` says how much of a slow renewal was the JIT (#623).
Base.cumulative_compile_timing(true)

dbspec, outdir, consumer_id, lease = ARGS[1], ARGS[2], ARGS[3], parse(Float64, ARGS[4])
mode = get(ARGS, 5, "")
heartbeat = length(ARGS) >= 6 ? parse(Float64, ARGS[6]) : nothing
mode == "interrupt" && Base.exit_on_sigint(false)
e2e_is_postgres(dbspec) && @eval using LibPQ
store = e2e_store(dbspec)
app = e2e_setup!(App())
e2e_write(joinpath(outdir, "$consumer_id.ready"), getpid())
reason = consume!(app; store, queues = ["requeue" => 2, "fail" => 1], lease, heartbeat, poll_interval = 0.1,
                  drain_timeout = 10, consumer_id,
                  max_runs = mode == "oneshot" ? 1 : nothing, exit_when_idle = mode == "oneshot")
# Reached only when the wait returns normally; a SIGTERM exits through the `atexit` drain instead.
e2e_write(joinpath(outdir, "$consumer_id.returned"), reason)
