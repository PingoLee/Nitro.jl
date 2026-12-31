# The two processes `faults.py` breaks (its header says how): one app, run as the web or as the consumer.
#
#   julia --threads=2,1 --project=<env> faults_app.jl web <port>
#   julia --threads=3,2 --project=<env> faults_app.jl consumer
#
# From the environment: FAULTS_DB (a libpq conninfo or a SQLite path), FAULTS_LOG (one line per job event),
# FAULTS_LEASE and FAULTS_HEARTBEAT in seconds (no heartbeat: the default), PORMG_POSTGRES_DRIVER.
using Nitro, Nitro.Workers, PormG, Dates

const ROLE = ARGS[1]
const DB = ENV["FAULTS_DB"]
const LOG = ENV["FAULTS_LOG"]
const PG = occursin("dbname=", DB)
if !PG
    @eval using SQLite
elseif lowercase(get(ENV, "PORMG_POSTGRES_DRIVER", "LibPQ")) == "postgres"
    @eval using Postgres
else
    @eval using LibPQ
end

# One `write` per line with O_APPEND, so a killed process leaves whole lines and two jobs never write over each
# other. `open(path, "a")` does not set that flag: it seeks to the end once.
const JOBS = Base.Filesystem.open(LOG, Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_APPEND)
note(words...) = write(JOBS, join((words..., time()), ' ') * "\n")

Base.@kwdef struct Piece
    tag::String          # one per submission: what tells two submissions of one key apart
    ms::Int
    kind::String         # `polls` checks for a cancel, `deaf` never does, `computes` holds its thread
end

function work(task_info, w::Piece)
    note("start", w.tag, task_info.attempt)
    try
        until = time() + w.ms / 1000
        while time() < until
            w.kind == "polls" && checkpoint!(task_info)
            update_progress!(task_info, 50)
            if w.kind == "computes"
                stop = min(until, time() + 0.3)
                x = 0.0
                while time() < stop; x += sin(x + 1); end
                yield()
            else
                sleep(0.02)
            end
        end
    catch e
        note("stopped", w.tag, task_info.attempt, e isa TaskCancelledError ? e.reason : nameof(typeof(e)))
        rethrow()
    end
    note("end", w.tag, task_info.attempt)
    return "$(w.tag)/$(task_info.attempt)"
end

const MAX_ATTEMPTS = 2      # `faults.py` has the same number: low enough for one round to reach it
function setup!(app)
    declare_queues!(app, ["requeue" => External(on_lease_expiry = :requeue, max_attempts = MAX_ATTEMPTS, max_pending = nothing),
                          "fail" => External(on_lease_expiry = :fail, max_attempts = MAX_ATTEMPTS, max_pending = nothing)])
    register_job!(work, app, "work", Piece)
    return app
end

PormG.register_connection("faults", DB; adapter = PG ? "PostgreSQL" : "SQLite", env = "test", change_data = true)
store = Nitro.pormg_nitro_worker(db_key = "faults")
app = setup!(App())
if ROLE == "consumer"
    lease = parse(Float64, ENV["FAULTS_LEASE"])
    heartbeat = haskey(ENV, "FAULTS_HEARTBEAT") ? (; heartbeat = parse(Float64, ENV["FAULTS_HEARTBEAT"])) : (;)
    note("consumer-ready", getpid(), 0)
    consume!(app; store, queues = ["requeue" => 3, "fail" => 2], lease, poll_interval = 0.2, drain_timeout = 3, log_runs = true, heartbeat...)
else
    submit(req::Request, queue::String, key::String, tag::String, ms::Int, kind::String) =
        Res.json((; id = submit_queued_task(app, queue, key, Job("work", Piece(; tag, ms, kind)), Owner("u"))); status = 202)
    cancel(req::Request, id::String) = Res.json(cancel_task(app, id, Owner("u")))
    urlpatterns(app, "", [path("/up", req -> Res.send("up")), path("/submit", submit; method = "POST"),
                          path("/cancel", cancel; method = "POST")])
    # The web's own sweep of expired leases runs on the retention tick: every 5 s here.
    serve(app; host = "127.0.0.1", port = parse(Int, ARGS[2]), show_banner = false, access_log = nothing,
          middleware = [worker_startup(app; store, cleanup_interval_hours = 5 / 3600)])
end
