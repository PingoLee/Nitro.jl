@testitem "newapp -- refusals and the in-memory template (#417)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Pkg: TOML

@testset "public, not exported" begin
    @test Base.ispublic(Nitro, :newapp)
    @test !Base.isexported(Nitro, :newapp)
end

@testset "refuses a name that is not a module identifier" begin
    dir = mktempdir()
    target = joinpath(dir, "app")
    # `end` and `struct` pass `Base.isidentifier`; `true` parses to a Bool. Dependency names
    # would shadow the package the generated app loads.
    for name in ("1x", "my-app", "Foo.jl", "", "end", "struct", "true")
        @test_throws "not a valid Julia module name" Nitro.newapp(name; path = target, pormg = false)
    end
    for name in ("Nitro", "HTTP", "SQLite", "LibPQ", "Postgres", "PrecompileTools", "NitroOpenAPI", "Main")
        @test_throws "depends on" Nitro.newapp(name; path = target, pormg = false)
    end
    # A module's own name is bound inside it: `App` would make `App(mod = …)` call the module,
    # `app`/`main` collide with what it defines, and the other two with what it includes.
    for name in ("App", "app", "main", "build", "Routes", "HealthHandlers", "Config",
                 "AppConfig", "AppSettings", "load_config", "serve")
        @test_throws "uses itself" Nitro.newapp(name; path = target, pormg = false)
    end
    @test !ispath(target)
end

@testset "refuses an existing path unless it is an empty directory" begin
    dir = mktempdir()
    full = joinpath(dir, "full")
    mkpath(full)
    write(joinpath(full, "keep.txt"), "mine")
    @test_throws "not empty" Nitro.newapp("MyApp"; path = full, pormg = false)
    @test readdir(full) == ["keep.txt"]
    @test read(joinpath(full, "keep.txt"), String) == "mine"

    file = joinpath(dir, "a_file")
    write(file, "x")
    @test_throws "not empty" Nitro.newapp("MyApp"; path = file, pormg = false)
    @test read(file, String) == "x"

    empty = joinpath(dir, "empty")
    mkpath(empty)
    @test Nitro.newapp("MyApp"; path = empty, pormg = false) == abspath(empty)
    @test isfile(joinpath(empty, "src", "MyApp.jl"))
end

@testset "writes the layout and the in-memory boot" begin
    root = Nitro.newapp("DemoApp"; path = joinpath(mktempdir(), "demo"), pormg = false)
    files = sort!([replace(relpath(joinpath(d, f), root), '\\' => '/')
                   for (d, _, fs) in walkdir(root) for f in fs])
    @test files == sort!(["Project.toml", "main.jl", "dev.jl", "openapi.json", "src/DemoApp.jl", "src/Config.jl", "src/Routes.jl", "config/settings.toml",
                          "src/Handlers/HealthHandlers.jl", "test/runtests.jl"])
    @test !isdir(joinpath(root, "db"))

    src = read(joinpath(root, "src", "DemoApp.jl"), String)
    @test !occursin("PormG", src)
    @test occursin("serve(app; build(app, config, Nitro.Workers.InMemoryWorkerStore())...,", src)
    # Before `main`, the module body holds only `using`, the App const and `include`s: nothing that
    # connects or starts, because a module body runs at precompile time and never again.
    body = first(split(src, "\"\"\"\n    main"))
    @test occursin("const app = App(mod = @__MODULE__)", body)
    for call in ("serve(", "worker_startup(", "urlpatterns(", "load_many", "load_config(")
        @test !occursin(call, body)
    end
    @test occursin("function main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)\n    config = load_config(root)", src)
    @test occursin("settings = config.server,", src)
    @test occursin("context = config,", src)
    # A one-element Tuple, trailing comma included: `(workers)` would be the bare middleware.
    @test occursin("        middleware = (worker_startup(app; settings = config.workers, queues = [\"reports\"], store),),", src)
    @test Meta.parseall(src) isa Expr   # it is Julia

    # The precompile workload (#1099, #1238): the `build` that `main` serves, and nothing in it that
    # serves, reads the environment or connects.
    workload = last(split(src, "\n@compile_workload "))
    @test occursin("using PrecompileTools: @compile_workload", body)
    @test startswith(workload, "Nitro.precompile_app(build, AppConfig(custom = AppSettings()), Nitro.Workers.InMemoryWorkerStore();")
    @test occursin("requests = (Nitro.precompile_request(\"GET\", \"/health\"),))", workload)
    @test occursin("function build(app, config, store)\n    urlpatterns(app, \"\", Routes.urlpatterns())", src)
    for call in ("serve(", "ENV", "register_offline", "load_config")
        @test !occursin(call, workload)
    end

    # The program (#798): the boot runs inside a `try` whose `catch` prints a value-free line,
    # because a compiled executable prints an escaping exception field by field.
    entry = read(joinpath(root, "main.jl"), String)
    @test occursin("using DemoApp, Nitro", entry)
    @test occursin("function (@main)(args::Vector{String})::Cint", entry)
    @test occursin("        DemoApp.main(; root = get(ENV, \"APP_ROOT\", pwd()))\n    catch e\n", entry)
    @test occursin("e isa InterruptException && rethrow()", entry)
    @test occursin("println(Core.stderr, \"start-up failed: \", Nitro.startup_failure_text(e))",
                   entry)
    @test occursin("return Cint(1)", entry)
    @test !occursin(r"^\s*@error"m, entry) && !occursin("showerror", entry)
    @test Meta.parseall(entry) isa Expr

    # The development entry (#1100): the same `main`, Revise first, and Revise in no `[deps]`.
    dev = read(joinpath(root, "dev.jl"), String)
    @test occursin("using Revise      # before the app, so that Revise tracks the app's files\nusing DemoApp\n", dev)
    @test occursin("\nDemoApp.main(; root = get(ENV, \"APP_ROOT\", pwd()), revise = :lazy)\n", dev)
    @test Meta.parseall(dev) isa Expr && !occursin("Revise", entry) && !occursin("Revise", src)

    project = TOML.parsefile(joinpath(root, "Project.toml"))
    nitro_project = TOML.parsefile(joinpath(pkgdir(Nitro), "Project.toml"))
    @test project["name"] == "DemoApp"
    # Nitro, and PrecompileTools for the workload (#1099): the generated app's handlers take Nitro's own `Request`, and HTTP.jl is not a
    # dependency of Nitro's runtime since #1049 step 6.
    @test sort!(collect(keys(project["deps"]))) == ["Nitro", "PrecompileTools"]
    @test project["deps"]["Nitro"] == nitro_project["uuid"]
    @test !haskey(project["deps"], "HTTP") && !haskey(nitro_project["deps"], "HTTP")
    # Installed by URL, pinned to the commit of the Nitro doing the generating: this suite runs
    # from a git checkout, so that is its HEAD.
    @test project["sources"]["Nitro"]["url"] == nitro_project["repo"]
    @test project["sources"]["Nitro"]["rev"] ==
          readchomp(Cmd(`git rev-parse HEAD`; dir = pkgdir(Nitro)))
    @test project["compat"]["Nitro"] == string(pkgversion(Nitro))
    # Hard-coded (julia), it must say what Nitro's own compat says; there is no HTTP.jl to pin.
    @test !haskey(project["compat"], "HTTP")
    @test project["compat"]["julia"] == nitro_project["compat"]["julia"]
    @test project["deps"]["PrecompileTools"] == nitro_project["deps"]["PrecompileTools"]
    @test project["compat"]["PrecompileTools"] == nitro_project["compat"]["PrecompileTools"]
    # The package that writes `openapi.json` (#1141) is for the tests only, from Nitro's own commit.
    @test project["targets"]["test"] == ["NitroOpenAPI", "Test"]
    openapi = TOML.parsefile(joinpath(pkgdir(Nitro), "lib", "NitroOpenAPI", "Project.toml"))
    @test project["extras"]["NitroOpenAPI"] == openapi["uuid"]
    @test project["sources"]["NitroOpenAPI"] == merge(project["sources"]["Nitro"], Dict("subdir" => "lib/NitroOpenAPI"))
end

@testset "the generated settings file and AppConfig (#162)" begin
    none = ("NITRO_ENV" => nothing, "GENIE_ENV" => nothing, "HOST" => nothing, "PORT" => nothing)
    source = replace(Nitro._NEWAPP_CONFIG, r"^module Config$"m => "module GeneratedConfig")
    load(text) = (m = Module(); Base.include_string(m, text); Base.invokelatest(getglobal, m, :GeneratedConfig))
    function call(conf, file = Nitro._NEWAPP_SETTINGS; kw...)
        root = mktempdir()
        mkpath(joinpath(root, "config"))
        write(joinpath(root, "config", "settings.toml"), file)
        return Base.invokelatest(getglobal(conf, :load_config), root; kw...)
    end
    conf = load(source)
    # The line that compiles the first load with the package (#1248), and that it names a call that exists.
    @test occursin("\nprecompile(load_config, (String,))\n", source)
    @test Base.invokelatest(precompile, getglobal(conf, :load_config), (String,))
    @test startswith(Nitro._NEWAPP_SETTINGS, "# The values that change between machines. This file goes to git: NO SECRETS HERE.")
    withenv(none...) do
        c = call(conf)
        @test (c.server.host, c.server.port, c.custom.page_size) == ("127.0.0.1", 8000, 50)
        withenv("PORT" => "9001", "HOST" => "0.0.0.0", "NITRO_ENV" => "prod") do
            c = call(conf)
            @test (c.server.host, c.server.port) == ("0.0.0.0", 9001)
        end
        for bad in ("S3NT1NEL", "", "-1", "65536", "80.5")
            err = withenv(() -> (try call(conf) catch e; e end), "PORT" => bad)
            @test err isa ArgumentError && occursin("variable PORT", err.msg)
            bad == "S3NT1NEL" && @test !occursin(bad, Nitro.startup_failure_text(err))
        end
    end

    # Every commented block, uncommented as the file says to: alone, and then all together.
    blocks = [m.match for m in eachmatch(r"^# \[[a-z.]+\]\n(?:# [a-z_]+ = .*\n)+"m, Nitro._NEWAPP_SETTINGS)]
    uncomment(text) = replace(text, r"^# "m => "")
    @test [match(r"\[(.*?)\]", b)[1] for b in blocks] == ["workers", "custom", "prod.server"]
    # No key is commented out anywhere else, so none escapes the loop below.
    @test count(r"^# *[a-z_]+ = "m, Nitro._NEWAPP_SETTINGS) == sum(b -> count(" = ", b), blocks)
    withenv(none...) do
        for b in blocks
            @test call(conf, replace(Nitro._NEWAPP_SETTINGS, b => uncomment(b))) isa Nitro.Settings
        end
        all_on = foldl((text, b) -> replace(text, b => uncomment(b)), blocks; init = Nitro._NEWAPP_SETTINGS)
        c = call(conf, all_on; env = "prod")
        @test (c.server.host, c.server.port, c.workers.zombie_min_age_hours, c.custom.page_size) == ("127.0.0.1", 8080, 12.0, 50)
        # What is written there as Nitro's default is Nitro's default.
        d = Nitro.WorkerSettings()
        @test (c.workers.cleanup_interval_hours, c.workers.cleanup_retain_days) == (d.cleanup_interval_hours, d.cleanup_retain_days)
    end

    # The commented secret, uncommented as the template says to.
    secret = replace(source, "#   mail_key" => "mail_key", "#   \"custom.mail_key\"" => "\"custom.mail_key\"")
    @test count("#   ", secret) == 0
    conf = load(secret)
    withenv(none..., "MAIL_KEY" => "S3NT1NEL") do
        c = call(conf)
        @test Nitro.reveal(c.custom.mail_key) == "S3NT1NEL"
        @test !occursin("S3NT1NEL", string(repr(c), sprint(show, MIME"text/plain"(), c)))
    end
    err = withenv(() -> (try call(conf) catch e; e end), none..., "MAIL_KEY" => nothing)
    @test err isa ArgumentError && occursin("`custom.mail_key` is required", err.msg)
end

@testset "outside a checkout, Nitro's rev comes from the manifest that provides it" begin
    uuid = string(Base.PkgId(Nitro).uuid)
    function env(entry)
        dir = mktempdir()
        write(joinpath(dir, "Project.toml"), "[deps]\nNitro = \"$uuid\"\n")
        open(io -> TOML.print(io, Dict("manifest_format" => "2.0",
                                       "deps" => Dict("Nitro" => [entry]))),
             joinpath(dir, "Manifest.toml"), "w")
        return joinpath(dir, "Project.toml")
    end
    sha = "0123456789abcdef0123456789abcdef01234567"
    pinned = env(Dict("uuid" => uuid, "repo-rev" => sha))
    tagged = env(Dict("uuid" => uuid, "repo-rev" => "v0.5.0"))
    developed = env(Dict("uuid" => uuid, "path" => "../Nitro.jl"))
    other = env(Dict("uuid" => string(Base.UUID(0)), "repo-rev" => "v9.9.9"))
    stdlib = Sys.STDLIB
    @test Nitro._manifest_nitro_rev([stdlib, pinned, tagged]) == sha
    @test Nitro._manifest_nitro_rev([tagged, pinned]) == "v0.5.0"   # the first provider wins
    @test Nitro._manifest_nitro_rev([developed, pinned]) === nothing
    @test Nitro._manifest_nitro_rev([other, pinned]) == sha          # matched by uuid, not name
    @test Nitro._manifest_nitro_rev([stdlib, joinpath(mktempdir(), "Project.toml")]) === nothing
    @test Nitro._is_commit(sha)
    @test !Nitro._is_commit("v0.5.0") && !Nitro._is_commit(uppercase(sha))
end
end

@testitem "newapp -- the generated app instantiates, boots and serves (#417)" tags=[:core, :slow, :network] setup=[NitroCommon] begin
using Test
using Nitro
using Sockets

# The rot guard: a template only stays right if something runs what it writes. Both halves run
# in child processes, in the generated project. The child's `JULIA_LOAD_PATH` is pinned so this
# test environment cannot leak into what the generated app resolves.
root = Nitro.newapp("DemoApp"; path = joinpath(mktempdir(), "demo"), pormg = false)
checkout = pkgdir(Nitro)
logfile = joinpath(mktempdir(), "child.log")

# `--code-coverage=none` after the copied flags: under coverage, as on one CI leg, Julia does not use
# the native code cached for Nitro's methods, so the workload's server would read as not compiled.
function run_child(script; timeout = 900)
    cmd = addenv(Cmd(`$(Base.julia_cmd()) --code-coverage=none --project=$root -e $script`; dir = root),
                 "JULIA_LOAD_PATH" => join(["@", "@stdlib"], Sys.iswindows() ? ';' : ':'),
                 "JULIA_PROJECT" => nothing)
    proc = open(logfile, "a") do log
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

# Both packages come from this checkout instead of their `url`.
@test run_child("""
    using Pkg
    p = Pkg.TOML.parsefile("Project.toml")
    p["sources"] = Dict("Nitro" => Dict("path" => $(repr(checkout))),
                        "NitroOpenAPI" => Dict("path" => $(repr(joinpath(checkout, "lib", "NitroOpenAPI")))))
    open(io -> Pkg.TOML.print(io, p), "Project.toml", "w")
    Pkg.instantiate()
    # The generated tests pass, `openapi.json` included, and a stale one fails until it is written again.
    Pkg.test()
    current = read("openapi.json", String)
    write("openapi.json", replace(current, "/health" => "/old"))
    stale = try Pkg.test(); false catch; true end
    stale || error("a stale openapi.json passed")
    withenv(Pkg.test, "WRITE_OPENAPI" => "1")
    read("openapi.json", String) == current || error("WRITE_OPENAPI did not write the file again")
    """)

@test run_child("""
    using DemoApp, Nitro, Sockets, Test

    # Without PormG loaded, the default `pormg = true` is refused before anything is written.
    target = joinpath(mktempdir(), "x")
    try
        Nitro.newapp("Other"; path = target)
        error("newapp did not refuse pormg = true without PormG")
    catch err
        err isa ArgumentError && occursin("using PormG", err.msg) || rethrow()
    end
    ispath(target) && error("the refused newapp wrote \$target")

    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(server)[2])
    close(server)
    ENV["PORT"] = string(port)
    ENV["API_SECRET_KEY"] = "x"^32    # a placeholder: the boot requires 32 bytes

    # The workload compiled the server `main` is about to start (#1099): the connection loop has
    # code for exactly the pipeline type these options give, and nothing here has served yet.
    P = typeof(Nitro.Core._pipeline_for(DemoApp.app;
        DemoApp.build(App(mod = DemoApp), DemoApp.load_config(pkgdir(DemoApp)), Nitro.Workers.InMemoryWorkerStore())...))
    compiled(f, S) = any(mi isa Core.MethodInstance && mi.specTypes.parameters[2] === S &&
                         isdefined(mi, :cache) for m in methods(f) for mi in Base.specializations(m))
    compiled(Nitro.Core._h1_conn_loop, Nitro.Core.H1Server{P}) ||
        error("the precompile workload did not compile the connection loop `main` serves with")

    urlpatterns(DemoApp.app, "", path("/port",
        req -> Res.send("port=" * string(getcontext(req, DemoApp.AppConfig).server.port)); method = "GET"))
    DemoApp.main(; host = "127.0.0.1", async = true, show_banner = false)
    try
        # Over a raw socket: the generated app has no HTTP client (#1049 step 6).
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /health HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nConnection: close\\r\\n\\r\\n")
        text = String(read(sock)); close(sock)
        head, body = split(text, "\\r\\n\\r\\n"; limit = 2)
        startswith(head, "HTTP/1.1 200") || error("GET /health answered \$(first(split(head, "\\r\\n")))")
        body == "{\\"status\\":\\"ok\\"}" || error("unexpected body: \$body")
        # The config is the app's context, with the port this child asked for.
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /port HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nConnection: close\\r\\n\\r\\n")
        endswith(String(read(sock)), "port=\$port") || error("the handler did not read PORT from the AppConfig")
    finally
        terminate(DemoApp.app)
    end
    println("served")
    """)
@test occursin("served", read(logfile, String))

# The program (#798). With `API_SECRET_KEY` unset, `main` fails before `serve` is called. The entry
# prints one value-free line and exits with 1: no fatal dump, no backtrace, and not the
# `KeyError`'s key, which is what a compiled executable's fatal printer would have written.
errfile = joinpath(mktempdir(), "entry.err")
entry = addenv(Cmd(`$(Base.julia_cmd()) --project=$root main.jl`; dir = root),
               "JULIA_LOAD_PATH" => join(["@", "@stdlib"], Sys.iswindows() ? ';' : ':'),
               "JULIA_PROJECT" => nothing, "API_SECRET_KEY" => nothing)
proc = open(errfile, "w") do err
    run(pipeline(entry; stdout = devnull, stderr = err); wait = false)
end
if timedwait(() -> process_exited(proc), 300) === :timed_out
    kill(proc)
    wait(proc)
end
err = read(errfile, String)
proc.exitcode == 1 || println(err)
@test proc.exitcode == 1
@test occursin(r"^start-up failed: KeyError \(its contents are withheld"m, err)
@test !occursin("API_SECRET_KEY", err)
@test !occursin("Stacktrace", err) && !occursin("fatal:", err)

# A bad PORT stops the program with the variable's name, and without its value (#1100).
badfile = joinpath(mktempdir(), "port.err")
bad = addenv(entry, "PORT" => "S3NT1NEL", "API_SECRET_KEY" => "x"^32)
proc = open(badfile, "w") do err
    run(pipeline(bad; stdout = devnull, stderr = err); wait = false)
end
timedwait(() -> process_exited(proc), 120) === :timed_out && (kill(proc); wait(proc))
err = read(badfile, String)
@test proc.exitcode == 1
@test occursin("start-up failed: ArgumentError: settings (config", err) && occursin("the variable PORT does not hold an integer", err) && !occursin("S3NT1NEL", err)

# `dev.jl` (#1100). Without Revise on the load path: one line that says what to do, and exit code 1.
sep = Sys.iswindows() ? ';' : ':'
devcmd(load_path, env...) = addenv(Cmd(`$(Base.julia_cmd()) --code-coverage=none --project=$root dev.jl`; dir = root),
    "JULIA_LOAD_PATH" => join(load_path, sep), "JULIA_PROJECT" => nothing, env...)
errfile = joinpath(mktempdir(), "dev.err")
proc = open(errfile, "w") do err
    run(pipeline(devcmd(["@", "@stdlib"]); stdout = devnull, stderr = err); wait = false)
end
timedwait(() -> process_exited(proc), 120) === :timed_out && (kill(proc); wait(proc))
err = read(errfile, String)
@test proc.exitcode == 1
@test startswith(err, "dev.jl needs Revise.") && count('\n', err) == 1

# With Revise in an environment beside the app's, as the global one is: it serves, and an edited
# handler answers the next request.
tools = mktempdir()
@test run_child("""
    using Pkg
    Pkg.activate($(repr(tools)))
    Pkg.add("Revise")
    """)
server = Sockets.listen(Sockets.localhost, 0)
port = Int(Sockets.getsockname(server)[2])
close(server)
health() = try
    sock = Sockets.connect("127.0.0.1", port)
    write(sock, "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
    answer = String(read(sock)); close(sock)
    answer
catch
    ""
end
devlog = joinpath(mktempdir(), "dev.log")
proc = open(devlog, "w") do log
    run(pipeline(devcmd(["@", tools, "@stdlib"], "PORT" => string(port), "HOST" => nothing,
                        "API_SECRET_KEY" => "x"^32); stdout = log, stderr = log); wait = false)
end
try
    up = timedwait(() -> process_exited(proc) || occursin("\"ok\"", health()), 180; pollint = 0.5)
    served = up === :ok && !process_exited(proc)
    @test served
    handler = joinpath(root, "src", "Handlers", "HealthHandlers.jl")
    write(handler, replace(read(handler, String), "\"ok\"" => "\"edited\""))
    reloaded = served && timedwait(() -> occursin("\"edited\"", health()), 60; pollint = 0.5) === :ok
    @test reloaded
    reloaded || println(read(devlog, String))
finally
    kill(proc)
    timedwait(() -> process_exited(proc), 30) === :ok || kill(proc, Base.SIGKILL)
end
end
