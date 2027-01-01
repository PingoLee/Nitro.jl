# The settings blocks and their loader (#162): src/settings.jl, `serve(settings = …)` and
# `worker_startup(settings = …)`.

@testitem "load_settings: layers, overlays, errors (#162)" tags=[:core] setup=[NitroCommon] begin
using Test, Nitro, Dates
using Nitro: load_settings, Settings, ServerSettings, WorkerSettings, SecretString, reveal

const MARKER = "S3NT1NEL"

@kwdef struct Mail
    from::String = "a@example.org"
    key::SecretString
end
@kwdef struct Shop
    page_size::Int = 50
    ratio::Float64 = 0.5
    tags::Vector{String} = ["a"]
    note::Union{Nothing, String} = nothing
    open::Bool = true
    keys::Dict{String, SecretString} = Dict{String, SecretString}()
end
@kwdef struct WithMail
    mail::Mail
end
const C = Settings{Shop}

@kwdef struct Own
    server::ServerSettings = ServerSettings(port = 8010)
end
@kwdef struct Outer
    own::Own = Own(server = ServerSettings(host = "h", port = 8011))
end
@kwdef struct L3; x::Int; y::Int = 1; end
@kwdef struct L2; l3::L3; end
@kwdef struct L1; l2::L2; end
struct Plain
    a::Int
end
@kwdef struct Throws
    a::String = "x"
    Throws(a) = a == "x" ? new(a) : error("bad " * a)
end

# No variable of the machine running the tests may reach them.
bare(f, pairs...) = withenv(f, "HOST" => nothing, "PORT" => nothing, "NITRO_ENV" => nothing, "GENIE_ENV" => nothing, pairs...)
toml(text) = (p = joinpath(mktempdir(), "settings.toml"); write(p, text); p)
load(T, text; kw...) = load_settings(T, toml(text); kw...)
function message(f)
    err = try f(); nothing catch e; e end
    @test err isa ArgumentError
    err isa ArgumentError || return ""
    text = sprint(showerror, err)
    @test !occursin(MARKER, text) && !occursin(MARKER, repr(err))
    return text
end

@testset "the names are public and not exported" begin
    for name in (:load_settings, :Settings, :ServerSettings, :WorkerSettings)
        @test Base.ispublic(Nitro, name) && !Base.isexported(Nitro, name)
    end
end

@testset "each layer wins over the one before" begin
    bare() do
        @test load(C, "").server.port == 8080
        file = "[server]\nport = 1\nhost = \"f\"\n[prod.server]\nport = 2\n"
        @test load(C, file).server.port == 1
        c = load(C, file; env = "prod")
        @test (c.server.port, c.server.host) == (2, "f")       # merged, not replaced
        withenv("PORT" => "3") do
            @test load(C, file; env = "prod").server.port == 3
        end
        withenv("NITRO_ENV" => "prod") do
            @test load(C, file).server.port == 2                # `current_env()` is the default
        end
        # Deeply: a table below the block's own.
        deep = "[custom.keys]\na = \"1\"\nb = \"2\"\n[prod.custom.keys]\nb = \"3\"\n"
        k = load(C, deep; env = "prod").custom.keys
        @test reveal(k["a"]) == "1" && reveal(k["b"]) == "3"
    end
end

@testset "the defaults are the calls' own" begin
    @test (ServerSettings().host, ServerSettings().port) == ("127.0.0.1", 8080)
    w = WorkerSettings()
    @test (w.cleanup_interval_hours, w.cleanup_retain_days, w.zombie_min_age_hours) == (24, 7, nothing)
end

@testset "a partial block keeps the instance's other fields, at any depth" begin
    bare() do
        s = load(Own, "[server]\nhost = \"x\"\n").server
        @test (s.host, s.port) == ("x", 8010)
        s = load(Outer, "[own.server]\nhost = \"x\"\n").own.server
        @test (s.host, s.port) == ("x", 8011)
        @test load(Outer, "").own.server.port == 8011
        # HOST and PORT are built in for `Settings` only.
        withenv(() -> (@test load(Own, "").server.port == 8010), "PORT" => "9")
    end
end

@testset "a required field is named by its path" begin
    bare() do
        @test occursin("`l2.l3.x` is required", message(() -> load(L1, "")))
        @test occursin("`l2.l3.x` is required", message(() -> load(L1, "[l2.l3]\ny = 2\n")))
        @test load(L1, "[l2.l3]\nx = 2\n").l2.l3 === L3(2, 1)
        @test occursin("`custom.mail.key` is required", message(() -> load(Settings{WithMail}, "")))
    end
end

@testset "every problem at once, by path, and never with a value" begin
    bare("PORT" => MARKER) do
        text = message(() -> load(Settings{WithMail}, """
            [sever]
            port = 1
            [server]
            host = 5
            prot = "$MARKER"
            [workers]
            cleanup_retain_days = "$MARKER"
            [custom.mail]
            from = true
            [prod.server]
            port = "$MARKER"
            """))
        for part in ("`sever` is not a setting. Did you mean `server`?", "`server.host` must be a string",
                     "`server.prot` is not a setting. Did you mean `server.port`?",
                     "`workers.cleanup_retain_days` must be an integer", "`custom.mail.from` must be a string",
                     "`prod.server.port` must be an integer", "the variable PORT does not hold an integer",
                     "`custom.mail.key` is required")
            @test occursin(part, text)
        end
        @test occursin("8 problems", text)
    end
end

@testset "environment tables" begin
    bare() do
        @test load(C, "[prod.server]\nport = 1\n").server.port == 8080
        @test occursin("`prd` is not a setting. Did you mean `prod`?", message(() -> load(C, "[prd.server]\nport = 1\n")))
        @test occursin("`prod` must be a table", message(() -> load(C, "prod = 1\n")))
        @eval @kwdef struct HasProd; prod::Int = 1; end
        @test occursin("top-level field named `prod`", message(() -> load((@invokelatest getglobal(@__MODULE__, :HasProd)), "")))
        @test load(C, "[server]\nport = 1\n"; env = "staging").server.port == 1     # PORMG_ENV can name one
    end
end

@testset "types: the file keeps TOML's, a variable is parsed" begin
    bare() do
        @test occursin("`server.port` must be an integer, and the file has a string", message(() -> load(C, "[server]\nport = \"8080\"\n")))
        @test occursin("must be an integer", message(() -> load(C, "[custom]\npage_size = true\n")))
        @test occursin("must be an integer", message(() -> load(C, "[custom]\npage_size = 1.5\n")))
        @test occursin("must be a table", message(() -> load(C, "server = 1\n")))
        @test load(C, "[custom]\nratio = 2\n").custom.ratio === 2.0
        @test load(C, "[custom]\ntags = [\"x\", \"y\"]\n").custom.tags == ["x", "y"]
        names = ("custom.page_size" => "T_SIZE", "custom.ratio" => "T_RATIO", "custom.tags" => "T_TAGS",
                 "custom.note" => "T_NOTE", "custom.open" => "T_OPEN", "custom.keys.partner" => "T_KEY")
        withenv("T_SIZE" => "7", "T_RATIO" => "1.5", "T_TAGS" => "x, y", "T_NOTE" => "", "T_OPEN" => "false", "T_KEY" => MARKER) do
            c = load(C, "[custom.keys]\nother = \"o\"\n"; env_names = names).custom
            @test (c.page_size, c.ratio, c.tags, c.note, c.open) == (7, 1.5, ["x", "y"], "", false)
            @test reveal(c.keys["partner"]) == MARKER && reveal(c.keys["other"]) == "o"
        end
        # Set and empty counts as set, and an empty secret is refused.
        @test occursin("the variable PORT does not hold an integer", message(() -> withenv(() -> load(C, ""), "PORT" => "")))
        @test occursin("the variable T_KEY is empty", message(() -> withenv(() -> load(C, ""; env_names = names), "T_KEY" => "")))
        @test occursin("`custom.keys.a` is empty", message(() -> load(C, "[custom.keys]\na = \"\"\n")))
    end
end

@testset "env_names adds, replaces, and is checked" begin
    bare("PORT" => "1", "APP_PORT" => "2") do
        @test load(C, ""; env_names = ("server.port" => "APP_PORT",)).server.port == 2
        @test load(C, ""; env_names = "server.port" => "APP_PORT").server.port == 2      # no trailing comma
        @test occursin("`env_names`: `server.prot` is not a setting", message(() -> load(C, ""; env_names = ("server.prot" => "X",))))
        @test occursin("is a table", message(() -> load(C, ""; env_names = ("server" => "X",))))
        @test occursin("twice", message(() -> load(C, ""; env_names = ("server.port" => "A", "server.port" => "B"))))
    end
end

@testset "Nitro.validate runs on every struct, and names the path and the variable" begin
    @eval Nitro.validate(s::$Shop) = s.page_size > 0
    bare() do
        @test occursin("`custom` is refused by `Nitro.validate`", message(() -> load(C, "[custom]\npage_size = -1\n")))
        text = message(() -> withenv(() -> load(C, ""), "PORT" => "99999"))
        @test occursin("`server` is refused", text) && occursin("`server.port` comes from the variable PORT", text)
        @test !occursin("99999", text)
        @test occursin("`server.host` comes from the variable HOST", message(() -> withenv(() -> load(C, ""), "HOST" => "")))
        @test occursin("`workers` is refused", message(() -> load(C, "[workers]\ncleanup_interval_hours = 0\n")))
    end
end

@testset "files: missing, broken, CRLF; and a table from another format" begin
    bare() do
        gone = joinpath(mktempdir(), "nope.toml")
        @test occursin(gone, message(() -> load_settings(C, gone)))
        text = message(() -> load(C, "[server]\nhost = $MARKER\n"))
        @test occursin("line 2", text)
        @test load(C, "[server]\r\nport = 5\r\n\r\n[custom]\r\npage_size = 6\r\n").custom.page_size == 6
        given = Dict{Any, Any}("server" => Dict{Any, Any}("port" => 4), "prod" => Dict("server" => Dict("port" => 5)))
        @test load_settings(C, given; env = "prod").server.port == 5
        @test given["server"]["port"] == 4                       # the caller's table is not written
    end
end

@testset "a struct without a keyword constructor, and one whose constructor throws" begin
    bare() do
        @test occursin("@kwdef", message(() -> load(Settings{Plain}, "[custom]\na = 1\n")))
        text = message(() -> load(Throws, "a = \"$MARKER\"\n"))
        @test occursin("constructor threw ErrorException", text)
        # Thrown outside the `catch`: no "caused by" with the original.
        try
            load(Throws, "a = \"$MARKER\"\n")
        catch
            @test !occursin(MARKER, sprint(show, MIME"text/plain"(), current_exceptions()))
        end
    end
end

@testset "a validating inner constructor sees the default's nested value first (documented)" begin
    seen = Int[]
    @eval @kwdef struct Checks
        server::ServerSettings = ServerSettings()
        Checks(server) = (push!($seen, server.port); new(server))
    end
    bare(() -> load((@invokelatest getglobal(@__MODULE__, :Checks)), "[server]\nport = 9\n"))
    @test last(seen) == 9 && 8080 in seen
end

@testset "a list of tables" begin
    @eval @kwdef struct HasList; items::Vector{$L3} = $L3[]; end
    T = @invokelatest getglobal(@__MODULE__, :HasList)
    bare() do
        @test load(T, "[[items]]\nx = 1\n[[items]]\nx = 2\ny = 3\n").items == [L3(1, 1), L3(2, 3)]
        @test occursin("`items[2].x` is required", message(() -> load(T, "[[items]]\nx = 1\n[[items]]\ny = 3\n")))
    end
end

@testset "inference, the record, and show" begin
    bare() do
        path = toml("[custom.keys]\na = \"$MARKER\"\n")
        c = @inferred load_settings(C, path)
        @test typeof(c) === typeof(Settings(custom = Shop())) === C
        @test isempty(Settings(custom = Shop()).record.entries)
        @test [e.path for e in c.record.entries] == ["custom.keys.a"]
        for shown in (repr(c), sprint(show, MIME"text/plain"(), c), string(c), repr(c.record), repr(c.custom))
            @test !occursin(MARKER, shown)
        end
    end
end
end

@testitem "serve and worker_startup take their blocks, and serve reports the rest (#162)" tags=[:core, :network] setup=[NitroCommon] begin
using Test, Nitro, Dates
using Nitro: load_settings, Settings, ServerSettings, WorkerSettings, SecretString
using Nitro.Workers: worker_runtime

@kwdef struct Shop
    page_size::Int = 50
    key::SecretString = SecretString("default")
end
const MARKER = "S3NT1NEL"
config(text, pairs...; kw...) = mktempdir() do dir
    path = joinpath(dir, "settings.toml")
    write(path, text)
    withenv(() -> load_settings(Settings{Shop}, path; kw...), "HOST" => nothing, "PORT" => nothing, pairs...)
end

# What one `serve` printed and logged, with the port it took.
function served(app; kw...)
    logger = Test.TestLogger()
    out = tempname()
    port = open(out, "w") do io
        redirect_stdout(io) do
            Base.CoreLogging.with_logger(logger) do
                server = serve(app; async = true, access_log = false, kw...)
                p = server.port
                terminate(app)
                Int(p)
            end
        end
    end
    warnings = [string(l.message) for l in logger.logs if l.level == Base.CoreLogging.Warn && occursin("not in use", string(l.message))]
    return (; port, text = read(out, String), warnings, url = app.service.external_url[])
end

@testset "the block gives host and port, and an explicit keyword wins" begin
    app = App()
    r = served(app; settings = ServerSettings(host = "127.0.0.1", port = 0))
    @test r.port != 0
    # `port = 0` at the call, over a block whose port nothing could bind.
    r = served(App(); settings = ServerSettings(port = 1), port = 0)
    @test r.port > 1
    # Equal to the default still counts as given.
    app = App()
    try
        serve(app; settings = ServerSettings(host = "256.0.0.1", port = 0), host = "127.0.0.1", async = true, show_banner = false)
        @test isopen(app.service)
    finally
        terminate(app)
    end
    err = try serve(App(); settings = Settings(custom = Shop(key = SecretString(MARKER)))) catch e; e end
    @test err isa ArgumentError && occursin("settings = config.server", err.msg) && !occursin(MARKER, err.msg)
    @test Nitro.precompile_server(App(); settings = ServerSettings(port = 1)) === true
end

@testset "the workers block, and an explicit keyword over it" begin
    @test Nitro.Workers._zombie_age(Nitro.Core.NOT_GIVEN, WorkerSettings(zombie_min_age_hours = 1.5)).period == Minute(90)
    @test Nitro.Workers._zombie_age(Nitro.Core.NOT_GIVEN, WorkerSettings()).period === nothing
    block = WorkerSettings(cleanup_interval_hours = 2, cleanup_retain_days = 3, zombie_min_age_hours = 1)
    # What the startup hook was built with: the closure's own captures.
    captured(mw) = (f = mw.on_startup; (f.start_with.interval_hours, f.start_with.retain_days, f.age.period))
    @test captured(worker_startup(App(); settings = block)) == (2.0, 3, Hour(1))
    @test captured(worker_startup(App(); settings = block, cleanup_retain_days = 7, zombie_min_age = nothing)) == (2.0, 7, nothing)
    @test captured(worker_startup(App())) === (24, 7, nothing)
    @test_throws "settings = config.workers" worker_startup(App(); settings = ServerSettings())
end

const FILE = "[server]\nport = 0\n[workers]\ncleanup_retain_days = 3\n[custom]\nkey = \"$MARKER\"\n"

@testset "the summary and the warning" begin
    c = config(FILE)
    app = App()
    r = served(app; settings = c.server, context = c)
    @test length(r.warnings) == 1
    @test occursin("[workers] is set (cleanup_retain_days)", only(r.warnings))
    @test occursin("worker_startup(app; settings = config.workers", only(r.warnings))
    @test occursin(r"server +port +in use", r.text) && occursin(r"workers +cleanup_retain_days +not in use", r.text)
    @test occursin("key (a secret, from the file)", r.text)
    @test !occursin(MARKER, r.text * join(r.warnings))

    # Used: no warning, on a second `serve` of the same App neither, with the middleware built once.
    app = App()
    workers = worker_startup(app; settings = c.workers)
    for _ in 1:2
        r = served(app; settings = c.server, context = c, middleware = (workers,))
        @test isempty(r.warnings)
        @test occursin(r"workers +cleanup_retain_days +in use", r.text)
    end
    # The record is this App's: another one still warns. Workers started without `settings =` ignore the file.
    other = App()
    r = served(other; settings = c.server, context = c, middleware = (worker_startup(other),))
    @test length(r.warnings) == 1
    # `show_banner = false` silences the summary, never the warning; `[server]` is judged per call.
    r = served(App(); port = 0, context = c, show_banner = false)
    @test isempty(r.text) && length(r.warnings) == 2
    # Set by a variable counts as set, and the variable is named.
    p = config("", "PORT" => "0")
    r = served(App(); port = 0, context = p)
    @test occursin("port (from PORT)", only(r.warnings))
end

@testset "a context that is no Settings, and one built in code, report nothing set" begin
    r = served(App(); port = 0, context = Shop())
    @test isempty(r.warnings) && !occursin("Settings:", r.text)
    r = served(App(); port = 0, context = Settings(custom = Shop()))
    @test isempty(r.warnings) && occursin("Settings: built in code", r.text)
end

@testset "a settings block keeps the type of the middleware, so the server compiles ahead" begin
    Store = Nitro.Workers.InMemoryWorkerStore
    from_block(app, block, store) = worker_startup(app; settings = block, queues = ["q"], store)
    plain(app, store) = worker_startup(app; queues = ["q"], store)
    @test isconcretetype(only(Base.return_types(from_block, (App, WorkerSettings, Store))))
    @test isconcretetype(only(Base.return_types(plain, (App, Store))))
end
end
