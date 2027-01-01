# newapp — the project scaffold, Django's `startproject` (#417)
#
# A generator is a second place that encodes the canonical boot, so two things keep it honest:
# `test/newapp_tests.jl` generates an app, develops this checkout into it and serves a request
# from it, and `test/extensions/newapp_pormg_tests.jl` asserts that the boot pasted into
# `docs/src/tutorial/bigger_applications.md` is byte-for-byte what this file writes. Change the
# template and the tutorial changes with it, or that test fails.
#
# PormG is a weak dependency, so the `pormg = true` half lives in `ext/NitroPormGExt.jl` behind
# the `_newapp_pormg` stub in `src/exts.jl`. It hands back a `_NewappDB`, and this file renders
# it; the template itself stays in one place.

import TOML
import UUIDs

# The database half of the generated app — what differs between `pormg = true` and `false`.
Base.@kwdef struct _NewappDB
    usings::String                              # the module's `using` line
    module_body::Vector{String} = String[]      # module-body lines after the `App` const
    # `main()`'s first lines, which bind `config`: before `boot`, so a bad `PORT` stops the start-up
    # before anything connects.
    config::Vector{String} =
        ["config = load_config(root)    # here, not in the module body, which runs only at precompile time"]
    boot::Vector{String} = String[]             # `main()` lines between `config` and the routes
    folders::String = "`config/`"               # what `root` holds, in the comments
    store::String                               # the worker-store expression
    middleware::Vector{String} = String[]       # global layers `serve` lists before the workers
    workload_note::Vector{String} = String[]    # the workload's comment on the database
    # The calls that compile the database's queries, in a package of their own beside the app (#1211).
    # `nothing` for no such package; empty for one that only loads what the app loads.
    precompile_calls::Union{Nothing, Vector{String}} = nothing
    workload_guard::String = ""                 # a condition the workload runs under
    workload_setup::Vector{String} = String[]   # what `server_options` needs built first ...
    workload_teardown::Vector{String} = String[] # ... undone in a `finally`
    deps::Vector{Pair{String,String}} = Pair{String,String}[]      # name => uuid
    sources::Vector{Pair{String,String}} = Pair{String,String}[]   # name => inline table
    compat::Vector{Pair{String,String}} = Pair{String,String}[]    # name => compat
    gitignore::Vector{String} = String[]
end

const _NEWAPP_MEMORY =
    _NewappDB(usings = "using Nitro", store = "Nitro.Workers.InMemoryWorkerStore()")

# Kept equal to Nitro's own `julia` compat by `test/newapp_tests.jl`. The generated app does not
# depend on HTTP.jl: its handlers take Nitro's own `Request`.
const _NEWAPP_JULIA_COMPAT = "^1.13"
const _NEWAPP_NITRO_URL = "https://github.com/PingoLee/Nitro.jl.git"
# The app `MyApp` keeps its precompile package in `MyAppPrecompile/`. No name `newapp` refuses ends this way, and
# the package's own name cannot be the app's.
_newapp_precompile_name(name::String) = name * "Precompile"
const _TEST_UUID = "8dfed614-e22c-5e08-85e1-65c5234f0b40"
# The precompile workload's one dependency (#1099). Kept equal to Nitro's own by `test/newapp_tests.jl`.
const _PRECOMPILETOOLS_UUID = "aea7be01-6a6a-4083-8856-8a6e6704d82a"
const _NEWAPP_PRECOMPILETOOLS_COMPAT = "^1.3"
# A dependency of the generated tests only (#1141), from Nitro's own repository and commit.
const _NITRO_OPENAPI_UUID = "da59504d-f829-4982-966c-198b79a00dae"

# A module named after a dependency (or `Main`) cannot coexist with it in the generated project.
# `SQLite`, `LibPQ` and `Postgres` are the database drivers the PormG branch may add (#785).
const _NEWAPP_TAKEN_NAMES =
    ("Nitro", "HTTP", "PormG", "SQLite", "LibPQ", "Postgres", "PrecompileTools", "NitroOpenAPI", "Test",
     "Base", "Core", "Main")

# A module's own name is bound inside it, so the generated module cannot be named after what it
# defines or includes itself; Nitro's exports are refused separately, for the same reason.
const _NEWAPP_TEMPLATE_NAMES = ("app", "main", "server_options", "Routes", "HealthHandlers",
                                "Config", "AppConfig", "AppSettings", "load_config")

"""
    Nitro.newapp(name; path = ".", pormg = true) -> String

Write a new Nitro application named `name` into the directory `path`, laid out the way the
*Bigger Applications* tutorial recommends, and return that directory's absolute path. Public but
not exported: call it qualified, `Nitro.newapp("MyApp")`.

```
path/
├── Project.toml                 # Nitro (and PormG) — installed by URL — and PrecompileTools
├── .gitignore                   # pormg = true: excludes db/connection.yml (it holds the password)
├── main.jl                      # the entry point: `julia --project main.jl`, or a JuliaC build
├── dev.jl                       # the same app with hot reload: `julia --project dev.jl`
├── openapi.json                 # what the routes take and answer, for your clients' tools
├── config/settings.toml         # the values that change between machines: host, port, yours
├── db/                          # pormg = true only — written by PormG.setup
├── MyAppPrecompile/             # pormg = true only: compiles PormG's queries, apart from the app
├── src/
│   ├── MyApp.jl                 # the module, its main() boot and its precompile workload
│   ├── Config.jl                # AppConfig, filled by load_config(root) from that file and variables
│   ├── Routes.jl                # one path("/health", …)
│   └── Handlers/HealthHandlers.jl
└── test/runtests.jl             # one internalrequest test, and one that openapi.json is current
```

The module body holds only `using`, `const app = App(mod = @__MODULE__)`, `include`s, and a
precompile workload (#1099).
Everything that connects or starts runs in `main(; root, kwargs...)`. It builds the app's `AppConfig`, a
[`Nitro.Settings`](@ref Nitro.Core.SettingsLoader.Settings), with `load_config(root)`, which reads
`config/settings.toml` (host `127.0.0.1`, port `8000`) and then the variables `HOST` and `PORT`. It reads
`API_SECRET_KEY` (at least 32 bytes) from the environment, and passes `kwargs` to [`serve`](@ref).
The config is the app's context, so a handler reads it with `getcontext(req, AppConfig)`. Your own settings
are the fields of the generated `AppSettings`, under `[custom]` in the file. The file goes to git, so it
holds no secret. A mistake in it, or a `PORT` that is no port number, stops the start-up with a message that
names the setting. A module body runs at precompile time and never again, so a connection opened
there would be gone at runtime.

The workload compiles the server and the routes while the package precompiles, so the first request
of a new process does not. It runs [`precompile_routes`](@ref Nitro.precompile_routes) and
[`precompile_server`](@ref Nitro.precompile_server) on an `App` of its own, with the middleware
`main` serves with: both call the generated `server_options`, which is where you add global
middleware. It opens no socket and no connection, starts no task, and reads neither the environment
nor `db/connection.yml`.

With `pormg = true` a small package beside the app, `MyAppPrecompile/`, compiles PormG's common queries, and
again the code that its packages lose by being loaded together ([The first database query](@ref)). The app depends on it by `path`. It is compiled again when a dependency
changes, and not when you edit the app. Add each package the app loads to it as well.

With `pormg = true` (the default) `using PormG` must come first. The boot then loads `db/` with
`PormG.Configuration.load_many` in the environment a set `PORMG_ENV` names, else Nitro's
([`current_env`](@ref): `NITRO_ENV`, else `GENIE_ENV`, else `"dev"`), binds the models to it once
you include them, stores worker tasks through [`pormg_nitro_worker`](@ref), and serves with
[`pormg_nitro_pools`](@ref Nitro.pormg_nitro_pools) first in the global middleware, so
`terminate` closes the `"db"` pools once the server has stopped. The models are `include`d in the
module body rather than `@import_models`ed: PormG registers models only against a folder already
loaded, and loading in the module body would read `db/connection.yml` while the package
precompiles.

The folder holding `config/`, and `db/`, is `main`'s `root` keyword, by default the package's own
directory, `pkgdir`.

`main.jl` is the program: `(@main)` calls `main` inside a `try` and, when start-up fails, prints
one line built by [`Nitro.startup_failure_text`](@ref Nitro.Core.Errors.startup_failure_text) on
`Core.stderr` and exits with `1`. In a compiled executable an exception that escapes `main` is
printed field by field, secrets included, so nothing is let out raw. It passes
`root = get(ENV, "APP_ROOT", pwd())`: a JuliaC executable's `pkgdir` names the temporary copy of
the project it was built from, which is gone at run time, so set `APP_ROOT` to the folder that
holds `config/` and `db/`, or start the executable there.

`dev.jl` runs the same `main`, with the same arguments, under `revise = :lazy`: edit a handler and the
next request runs the new code. Revise is a development tool and is not in the generated `[deps]`:
add it once to your global environment. Without it `dev.jl` says so in one line and stops.

Once Nitro's files are written PormG's own interactive `PormG.setup` asks for the database and
writes `db/connection.yml`. Answer its questions in the REPL. PormG's database drivers are weak dependencies, so the adapter you choose decides which one
the app installs and loads: `SQLite` for SQLite. For PostgreSQL it is the driver named at `setup`'s
driver prompt, `Postgres` (Postgres.jl) or `LibPQ`. An empty answer means LibPQ, PormG's default,
unless `PORMG_POSTGRES_DRIVER` names the other one (#785). For MySQL no driver is added, and a warning
says so: add MySQL.jl yourself. If you leave the prompt,
the app is written without a driver; run `PormG.setup("db")` from the app directory and add the
driver yourself. With `pormg = false` the boot uses an in-memory worker store and there is no
`db/`.

`openapi.json` describes the routes, and the generated test fails when it is stale. To write it again:
`WRITE_OPENAPI=1 julia --project -e 'using Pkg; Pkg.test()'`. The package that writes it, `NitroOpenAPI`, is a
dependency of the tests only, at the same `rev` as Nitro: move both together.

`Project.toml` installs Nitro and PormG from their repositories, since neither is in Julia's
General registry. Each `rev` should be a commit, because a tag can move or not exist yet. PormG's
is the commit Nitro itself pins. Nitro cannot read its own commit, so its `rev` is copied from how
the generating Nitro was installed:

- from a git checkout, its `HEAD`, with a warning when the checkout has uncommitted changes, which
  that commit does not contain;
- otherwise the `rev` your `Manifest.toml` records for Nitro, with a warning when that is a tag or
  a branch;
- with neither, the release tag `v\$(pkgversion(Nitro))`, with a warning.

Replace a warned-about `rev` with a commit. To work on Nitro itself from the app, delete the
`Nitro` line from `[sources]` before `Pkg.develop`, in `MyAppPrecompile/Project.toml` too: Pkg refuses a
`path` on top of a `url`. Next
steps:

```julia
julia> using Nitro, PormG

julia> Nitro.newapp("MyApp"; path = "myapp")

shell> cd myapp

julia> using Pkg; Pkg.activate("."); Pkg.instantiate()

julia> using MyApp; MyApp.main()
```

Throws an `ArgumentError`, and writes nothing, when `name` is not a valid Julia module name (or
is the name of a dependency, of a Nitro export, or of something the module defines), when `path`
exists and is not an empty directory, or when `pormg = true` and PormG is not loaded. There is no `force`: delete the directory yourself.
"""
function newapp(name::AbstractString; path::AbstractString = ".", pormg::Bool = true)
    name = String(name)
    _valid_module_name(name) || throw(ArgumentError(
        "`$name` is not a valid Julia module name; use an identifier such as `MyApp`"))
    name in _NEWAPP_TAKEN_NAMES && throw(ArgumentError(
        "`$name` is the name of a module the generated app depends on; choose another"))
    (name in _NEWAPP_TEMPLATE_NAMES || Base.isexported(@__MODULE__, Symbol(name))) &&
        throw(ArgumentError("`$name` is a name the generated module uses itself; choose another"))
    root = abspath(path)
    if ispath(root) && !(isdir(root) && isempty(readdir(root)))
        throw(ArgumentError("`$root` already exists and is not empty; " *
                            "choose a new path or delete it first"))
    end
    if pormg && isempty(methods(_newapp_pormg))
        throw(ArgumentError("`pormg = true` needs PormG loaded: run `using PormG` first, " *
                            "or pass `pormg = false`"))
    end

    # Once, here: the PormG branch writes the app twice, and the lookup may warn.
    rev = _newapp_nitro_rev()
    if pormg
        _newapp_pormg(db -> _write_newapp(root, _newapp_files(name, db, rev)), root)
    else
        _write_newapp(root, _newapp_files(name, _NEWAPP_MEMORY, rev))
    end
    return root
end

# `Base.isidentifier` accepts `end`, `struct` and the other keywords; parsing the name back
# rejects them, and `true`/`false`, which parse to a `Bool`.
_valid_module_name(name::String) =
    Base.isidentifier(name) && (try Meta.parse(name) === Symbol(name) catch; false end)

function _write_newapp(root::String, files::Vector{Pair{String,String}})
    for (rel, content) in files
        file = joinpath(root, rel)
        mkpath(dirname(file))
        write(file, content)
    end
    return nothing
end

# Every file of the generated app as `relative path => content`. Pure, so tests compare strings;
# `nitro_rev` is the `[sources]` rev for Nitro.
function _newapp_files(name::String, db::_NewappDB, nitro_rev::String)::Vector{Pair{String,String}}
    beside = db.precompile_calls === nothing ? nothing : _newapp_precompile_name(name)
    beside_uuid = string(UUIDs.uuid4())
    files = [
        "Project.toml" => _newapp_project(name, db, nitro_rev, beside, beside_uuid),
        "main.jl" => _newapp_entry(name, db),
        "dev.jl" => _newapp_dev(name),
        "openapi.json" => _newapp_openapi(name),
        "src/$name.jl" => _newapp_module(name, db),
        "src/Config.jl" => _NEWAPP_CONFIG,
        "config/settings.toml" => _NEWAPP_SETTINGS,
        "src/Routes.jl" => _NEWAPP_ROUTES,
        "src/Handlers/HealthHandlers.jl" => _NEWAPP_HEALTH,
        "test/runtests.jl" => _newapp_test(name),
    ]
    if beside !== nothing
        push!(files, "$beside/Project.toml" => _newapp_precompile_project(beside, beside_uuid, db, nitro_rev),
                     "$beside/src/$beside.jl" => _newapp_precompile_module(beside, name, db))
    end
    isempty(db.gitignore) || push!(files, ".gitignore" => join(db.gitignore, "\n") * "\n")
    return files
end

# What the app and its precompile package both run with, and the pins of it: one list, so the two agree.
function _newapp_shared(db::_NewappDB, nitro_rev::String)
    deps = vcat(["Nitro" => string(Base.PkgId(@__MODULE__).uuid), "PrecompileTools" => _PRECOMPILETOOLS_UUID], db.deps)
    sources = vcat(["Nitro" => "{url = \"$_NEWAPP_NITRO_URL\", rev = \"$nitro_rev\"}"], db.sources)
    compat = sort!(vcat(["Nitro" => string(pkgversion(@__MODULE__)),
                         "PrecompileTools" => _NEWAPP_PRECOMPILETOOLS_COMPAT], db.compat); by = first)
    push!(compat, "julia" => _NEWAPP_JULIA_COMPAT)
    return (; deps, sources, compat)
end
_toml_entries(ps) = join(("$k = $v" for (k, v) in ps), "\n")
_toml_quoted(ps) = _toml_entries(k => "\"$v\"" for (k, v) in ps)

function _newapp_project(name::String, db::_NewappDB, nitro_rev::String, beside::Union{Nothing, String}, beside_uuid::String)
    shared = _newapp_shared(db, nitro_rev)
    deps, compat = copy(shared.deps), shared.compat
    sources = copy(shared.sources)
    insert!(sources, 2, "NitroOpenAPI" => "{url = \"$_NEWAPP_NITRO_URL\", rev = \"$nitro_rev\", " *
                                          "subdir = \"lib/NitroOpenAPI\"}")
    if beside !== nothing
        push!(deps, beside => beside_uuid)
        push!(sources, beside => "{path = \"$beside\"}")
    end
    sort!(deps; by = first)
    return """
        name = "$name"
        uuid = "$(UUIDs.uuid4())"
        version = "0.1.0"

        [deps]
        $(_toml_quoted(deps))

        [sources]
        $(_toml_entries(sources))

        [compat]
        $(_toml_quoted(compat))

        [extras]
        NitroOpenAPI = "$_NITRO_OPENAPI_UUID"
        Test = "$_TEST_UUID"

        [targets]
        test = ["NitroOpenAPI", "Test"]
        """
end

function _newapp_precompile_project(beside::String, uuid::String, db::_NewappDB, nitro_rev::String)
    shared = _newapp_shared(db, nitro_rev)
    return """
        name = "$beside"
        uuid = "$uuid"
        version = "0.1.0"

        [deps]
        $(_toml_quoted(sort(shared.deps; by = first)))

        [sources]
        $(_toml_entries(shared.sources))

        [compat]
        $(_toml_quoted(shared.compat))
        """
end

# The module beside the app, PrecompileTools' "Startup" package kept in the project. The `if` is the app's own
# workload's: PormG registers no key while an executable is built.
function _newapp_precompile_module(beside::String, name::String, db::_NewappDB)
    calls = something(db.precompile_calls)
    lines = [
        "# Compiles once what a new process would otherwise compile at its first use: PormG's common queries, and the code",
        "# that loading these packages together makes Julia discard.",
        "#",
        "# Load here every package that $name loads, and add each new one to both projects. A package loaded only",
        "# by $name (DataFrames, a second driver) can undo this, and the first query then compiles for seconds.",
        "# Editing $name does not compile this package again. Changing a dependency does.",
        "module $beside",
        "",
        "using PrecompileTools: @compile_workload, @recompile_invalidations",
        "",
        "# Loading a package makes Julia discard compiled code of the ones before it. This compiles that code again.",
        "@recompile_invalidations begin",
        "    $(db.usings)",
        "end",
        "",
    ]
    if isempty(calls)
        push!(lines, "# Once the app has a database driver, load it above and compile its queries:",
                     "#   @compile_workload begin",
                     "#       PormG.precompile_workload(; adapter = :mysql)    # or :sqlite, or :postgres",
                     "#   end")
    else
        push!(lines, "if Base.JLOptions().incremental != 0    # not while a JuliaC executable is built",
                     "    @compile_workload begin")
        append!(lines, "        " .* calls)
        push!(lines, "    end", "end")
    end
    return join(lines, "\n") * "\n\nend # module\n"
end

_is_commit(rev::AbstractString) = occursin(r"^[0-9a-f]{40}$", rev)

# The generated `[sources]` rev for Nitro. No package can read its own commit, so it is copied
# from how this Nitro was installed; see the docstring for the order and the warnings.
function _newapp_nitro_rev()::String
    dir = pkgdir(@__MODULE__)
    if ispath(joinpath(dir, ".git"))    # a directory, or a file in a git worktree
        git(args...) = try
            readchomp(pipeline(Cmd(`git $args`; dir = dir); stderr = devnull))
        catch
            nothing
        end
        sha = git("rev-parse", "HEAD")
        if sha !== nothing && _is_commit(sha)
            dirty = git("status", "--porcelain", "--untracked-files=no")
            dirty === nothing || isempty(dirty) || @warn(
                "newapp: Nitro's checkout has uncommitted changes; the generated app pins its " *
                "HEAD commit, which does not contain them", commit = sha)
            return sha
        end
    end
    rev = _manifest_nitro_rev(Base.load_path())
    if rev === nothing
        rev = "v$(pkgversion(@__MODULE__))"
        @warn "newapp: cannot tell which commit this Nitro is; the generated app pins its " *
              "release tag, which can move or not exist. Replace it with a commit" rev
    elseif !_is_commit(rev)
        @warn "newapp: this Nitro was installed from a `rev` that is not a commit, and the " *
              "generated app copies it. A tag or a branch can move: replace it with a commit" rev
    end
    return rev
end

# The `repo-rev` of Nitro's entry in the first manifest on `envs` that has one, the way loading
# picks the first environment that provides a package. `nothing` for a `path` entry or none.
function _manifest_nitro_rev(envs::Vector{String})::Union{String,Nothing}
    uuid = string(Base.PkgId(@__MODULE__).uuid)
    for env in envs
        isfile(env) || continue      # the stdlib entry is a directory
        manifest = try
            Base.project_file_manifest_path(env)   # internal: Pkg's own lookup, no public twin
        catch
            nothing
        end
        manifest isa String && isfile(manifest) || continue
        toml = TOML.tryparsefile(manifest)
        toml isa Dict || continue
        deps = get(toml, "deps", nothing)
        deps isa Dict || continue
        for entry in get(deps, "Nitro", ())
            entry isa Dict && get(entry, "uuid", nothing) == uuid || continue
            rev = get(entry, "repo-rev", nothing)
            return rev isa String ? rev : nothing
        end
    end
    return nothing
end

# PormG's pin for the generated `[sources]` and `[compat]`: the ones Nitro itself is tested
# against, read from Nitro's own Project.toml. Used by `NitroPormGExt`.
function _newapp_pormg_pin()::NamedTuple{(:url, :rev, :compat),NTuple{3,String}}
    project = TOML.parsefile(joinpath(pkgdir(@__MODULE__), "Project.toml"))
    source = project["sources"]["PormG"]
    return (url = source["url"], rev = source["rev"], compat = project["compat"]["PormG"])
end

function _newapp_module(name::String, db::_NewappDB)
    lines = String[
        "module $name",
        "",
        db.usings,
        (db.precompile_calls === nothing ? String[] :
         ["using $(_newapp_precompile_name(name))    # PormG's queries, compiled: a package added above goes there too"])...,
        "using PrecompileTools: @compile_workload",
        "",
        "const app = App(mod = @__MODULE__)",
        "",
    ]
    isempty(db.module_body) || append!(lines, db.module_body, [""])
    append!(lines, [
        "include(\"Config.jl\")",
        "using .Config: AppConfig, AppSettings, load_config",
        "",
        "include(\"Handlers/HealthHandlers.jl\")",
        "include(\"Routes.jl\")",
        "",
        "\"\"\"",
        "    main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)",
        "",
        "Boot the app and serve it. `load_config` reads `config/settings.toml`, then `HOST` and `PORT`, and",
        "`API_SECRET_KEY` must hold at least 32 bytes; keyword arguments go to `serve` (tests pass",
        "`async = true`).",
        "",
        "`root` is the folder that holds $(db.folders). `main.jl` passes `APP_ROOT`, else the",
        "working directory: in a JuliaC executable `pkgdir` names the folder it was built from.",
        "\"\"\"",
        "function main(; root::AbstractString = pkgdir(@__MODULE__), kwargs...)",
    ])
    append!(lines, ("    " * l for l in db.config))
    append!(lines, ("    " * l for l in db.boot))
    append!(lines, [
        "    urlpatterns(app, \"\", Routes.urlpatterns())",
        "    serve(app; server_options(app, config, $(db.store))...,",
        "          secret_key = SecretString(ENV[\"API_SECRET_KEY\"]), kwargs...)",
        "end",
        "",
    ])
    # A `Tuple`, which `serve` folds at a type known before the first request; a `Vector` is
    # converted at run time, so the pipeline's type and the listener's are not (#572, #744). A
    # one-element tuple needs its trailing comma.
    layers = [db.middleware; "worker_startup(app; settings = config.workers, queues = [\"reports\"], store)"]
    append!(lines, [
        "# What `serve` gets besides the cookie secret, for `main` and for the workload below. Add",
        "# global middleware here: a server's code is compiled for its exact middleware, so a stack only",
        "# `main` had would be compiled during the first request. A Tuple, not a Vector: a Tuple keeps",
        "# that type known before the first request.",
        "server_options(app, config, store) = (;",
        "    settings = config.server,    # host and port",
        "    context = config,            # a handler reads it with getcontext(req, AppConfig)",
    ])
    if length(layers) == 1
        push!(lines, "    middleware = ($(only(layers)),),")
    else
        append!(lines, ["    middleware = ("; ["        $l," for l in layers]; "    ),"])
    end
    append!(lines, [
        ")",
        "",
        "# Compiles the server and the routes while the package precompiles, so the first request does",
        "# not. It runs on an App of its own: nothing here may serve, connect, start a task or read a",
        "# secret or a file, since what a module body does at precompile time is gone at run time. So the",
        "# config is built here, not loaded: give each setting that has no default a placeholder, such as",
        "# `AppSettings(mail_key = SecretString(\"x\"^32))`. Only its type matters.",
    ])
    append!(lines, db.workload_note)
    body = [
        "workload_app = App(mod = @__MODULE__)",
        "urlpatterns(workload_app, \"\", Routes.urlpatterns())",
        "Nitro.precompile_routes(workload_app)      # every route, none called",
        "config = AppConfig(custom = AppSettings())",
        "options = server_options(workload_app, config, Nitro.Workers.InMemoryWorkerStore())",
        "Nitro.precompile_server(workload_app; options...)      # binds no port",
        "internalrequest(workload_app, Nitro.precompile_request(\"GET\", \"/health\"))",
    ]
    if !isempty(db.workload_setup)
        body = [db.workload_setup; "try"; "    " .* body; "finally"; "    " .* db.workload_teardown; "end"]
    end
    workload = ["@compile_workload begin"; "    " .* body; "end"]
    isempty(db.workload_guard) ||
        (workload = ["if $(db.workload_guard)"; "    " .* workload; "end"])
    append!(lines, workload)
    append!(lines, ["", "end # module"])
    return join(lines, "\n") * "\n"
end

# What `main.jl` and `dev.jl` pass to `main` (#798).
const _NEWAPP_ROOT = "root = get(ENV, \"APP_ROOT\", pwd())"

# `main.jl`, the program. It catches (#798) because, before `serve`'s own swap starts (#749, #752),
# an exception from the boot would reach the runtime's fatal printer, which writes its fields.
function _newapp_entry(name::String, db::_NewappDB)
    lines = String[
        "# The program: `julia --project main.jl` runs it, and a JuliaC build compiles it into an",
        "# executable. In an executable an exception that escapes `@main` is printed field by field,",
        "# secrets included, so a failed start-up is caught here and reported without its values.",
        "using $name, Nitro",
        "",
        "function (@main)(args::Vector{String})::Cint",
        "    try",
    ]
    append!(lines, [
        "        # The folder that holds $(replace(db.folders, '`' => "")). Not `pkgdir`: in a JuliaC executable that is the",
        "        # temporary copy of the project it was built from, gone by the time it runs.",
        "        $name.main(; $_NEWAPP_ROOT)",
        "    catch e",
        "        e isa InterruptException && rethrow()",
        "        # Not `@error \"…\" exception = e`: a trimmed image cannot show an arbitrary",
        "        # exception, and an untrimmed one would print its values.",
        "        println(Core.stderr, \"start-up failed: \", Nitro.startup_failure_text(e))",
        "        return Cint(1)",
        "    end",
        "    return Cint(0)",
        "end",
    ])
    return join(lines, "\n") * "\n"
end

# `dev.jl`: the same `main` under Revise. Revise is looked up rather than declared, so the generated
# `[deps]` stays what production runs; the default load path adds the global environment to the app's.
function _newapp_dev(name::String)
    return """
        # Development: `julia --project dev.jl` serves the app with hot reload. Edit a handler, and the
        # next request runs the new code. `main` runs once, so a new route, new middleware or a changed
        # struct needs a restart. Production runs main.jl, which never loads Revise.
        if Base.find_package("Revise") === nothing
            println(stderr, "dev.jl needs Revise. Add it once to your global environment: " *
                            "julia -e 'using Pkg; Pkg.add(\\"Revise\\")'")
            exit(1)
        end

        using Revise      # before the app, so that Revise tracks the app's files
        using $name

        $name.main(; $_NEWAPP_ROOT, revise = :lazy)
        """
end

# The app's typed configuration (#162): Nitro's blocks, and a struct of the app's own under `custom`
# (docs/src/tutorial/app_config.md).
const _NEWAPP_CONFIG = """
    module Config

    using Nitro: Nitro, SecretString, current_env

    export AppConfig, AppSettings, load_config

    # The app's own settings: `[custom]` in config/settings.toml. Replace the example with yours.
    Base.@kwdef struct AppSettings
        page_size::Int = 50
        # A secret is a `SecretString`, which prints as `****`, and has no default: a missing one must
        # stop the start-up. Name its variable below, and give the workload in the app's module one.
        #   mail_key::SecretString
    end

    # Nitro's blocks (`config.server`, `config.workers`), and the app's own (`config.custom`).
    const AppConfig = Nitro.Settings{AppSettings}

    # The defaults, then config/settings.toml, then the environment's tables in it, then variables.
    # `HOST` and `PORT` are built in. Every problem is reported at once, by name and without its value.
    load_config(root::AbstractString; env::AbstractString = current_env()) =
        Nitro.load_settings(AppConfig, joinpath(root, "config", "settings.toml"); env,
            env_names = (
                #   "custom.mail_key" => "MAIL_KEY",
            ))

    end # module
    """

# Each commented block loads as it stands once its "# " is gone: `test/newapp_tests.jl` removes them one by one.
# The port is the scaffold's own: `serve`'s default is 8080.
const _NEWAPP_SETTINGS = """
    # The values that change between machines. This file goes to git: NO SECRETS HERE.
    # A secret comes from a variable, which src/Config.jl names. `HOST` and `PORT` win over [server].
    # A block only holds values. It starts nothing, and the code passes it on.

    [server]
    host = "127.0.0.1"
    port = 8000

    # Not set: Nitro's defaults apply. Remove the "# " to change them.
    # [workers]
    # cleanup_interval_hours = 24
    # cleanup_retain_days = 7
    # zombie_min_age_hours = 12      # only when several processes share one task table

    # The fields of AppSettings, in src/Config.jl.
    # [custom]
    # page_size = 50

    # Only in prod (`NITRO_ENV=prod`). The rest of [server] still applies. [dev] and [test] work the same way.
    # [prod.server]
    # port = 8080
    """

# `using Nitro: path, …` rather than `using Nitro`: this module defines its own `urlpatterns`.
# Under a blanket `using Nitro` that silently shadows Nitro's, and is an error once anything in
# the module has called Nitro's first.
const _NEWAPP_ROUTES = """
    module Routes

    using Nitro: path, RouteDefinition
    import ..HealthHandlers

    urlpatterns() = RouteDefinition[
        path("/health", HealthHandlers.health, method = "GET", returns = HealthHandlers.Health),
    ]

    end # module
    """

const _NEWAPP_HEALTH = """
    module HealthHandlers

    using Nitro

    # What `/health` answers. `returns = Health` in Routes.jl puts it in openapi.json.
    struct Health
        status::String
    end

    health(req::Request) = Res.json(Health("ok"))

    end # module
    """

function _newapp_test(name::String)
    return """
        using Test, Nitro, NitroOpenAPI, $name

        @testset "$name" begin
            # A fresh App, so the test never touches `$name.app`, the one `main()` serves.
            app = App(mod = $name)
            urlpatterns(app, "", $name.Routes.urlpatterns())
            res = internalrequest(app, Request("GET", "/health"))
            @test res.status == 200

            # After a change to the routes, write the file again, read the diff and commit it:
            #     WRITE_OPENAPI=1 julia --project -e 'using Pkg; Pkg.test()'
            file = joinpath(pkgdir($name), "openapi.json")
            fresh = NitroOpenAPI.write(tempname(), app; title = "$name", version = string(pkgversion($name)))
            haskey(ENV, "WRITE_OPENAPI") && cp(fresh, file; force = true)
            lf(path) = replace(read(path, String), "\\r\\n" => "\\n")    # Git on Windows may check out CRLF
            @test lf(file) == lf(fresh)
        end
        """
end

# What `NitroOpenAPI.write` gives for the generated routes, which Nitro cannot call: the package
# depends on Nitro. The generated test, which `test/newapp_tests.jl` runs, compares them.
_newapp_openapi(name::String) = """
    {
      "components": {
        "schemas": {
          "Health": {
            "properties": {
              "status": {
                "type": "string"
              }
            },
            "required": [
              "status"
            ],
            "type": "object"
          }
        }
      },
      "info": {
        "title": "$name",
        "version": "0.1.0"
      },
      "openapi": "3.1.0",
      "paths": {
        "/health": {
          "get": {
            "responses": {
              "200": {
                "content": {
                  "application/json": {
                    "schema": {
                      "\$ref": "#/components/schemas/Health"
                    }
                  }
                },
                "description": "A JSON body."
              },
              "default": {
                "description": "Not described."
              }
            }
          }
        }
      }
    }
    """
