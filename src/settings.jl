# Settings (#162): the blocks Nitro ships, and the loader that fills them and the application's own
# struct from a file and the environment.
#
# Three rules hold this file together:
#
# * **Settings are values, never switches.** Nothing here starts, registers or remembers anything.
#   The application passes each block to the one call that reads it, and `serve` compares what was
#   set with what was used (`_report_settings`, called from src/core/lifecycle.jl).
# * **No value in any text.** Errors, the start-up summary, the warning and `show` name paths,
#   variables and types. What a constructor, a validator or the TOML parser threw can quote a value,
#   so its text is dropped, and the error raised here is thrown outside the `catch`, or Julia would
#   print the original under "caused by".
# * **A partial block changes only what it sets**, over the default INSTANCE its parent struct
#   declares. `server = ServerSettings(port = 8010)` with only `host` in the file keeps 8010.
#
# The loader runs once, at start-up, so it is dynamic on purpose and compiled once for every type
# (`@nospecialize`); only the public entry point asserts its result's type.
module SettingsLoader

import TOML
using Dates: Dates
using ..Crypto: SecretString
using ..Constants: NotGiven, NOT_GIVEN, DEFAULT_HOST, DEFAULT_PORT, DEFAULT_CLEANUP_INTERVAL_HOURS,
    DEFAULT_CLEANUP_RETAIN_DAYS
using ..Environment: current_env, NITRO_ENVS
using ..Extractors: Extractors, validate
using ..Reflection: kw_constructible
using ..AppContext: App, set_extension!, has_extension

export Settings, ServerSettings, WorkerSettings, load_settings

# ── The blocks ───────────────────────────────────────────────────────────────────────────────

"""
    Nitro.ServerSettings(; host = "127.0.0.1", port = 8080)

The `[server]` block: where the server listens. Pass it as `serve(app; settings = config.server)`.
The defaults are `serve`'s own. A keyword given to `serve` wins over the block.

Public, not exported: call it as `Nitro.ServerSettings`.
"""
Base.@kwdef struct ServerSettings
    host::String = DEFAULT_HOST
    port::Int = DEFAULT_PORT
end

"""
    Nitro.WorkerSettings(; cleanup_interval_hours = 24, cleanup_retain_days = 7,
                         zombie_min_age_hours = nothing)

The `[workers]` block: the housekeeping of a worker runtime. Pass it as
`worker_startup(app; settings = config.workers, …)`. The defaults are `worker_startup`'s own. A
keyword given to `worker_startup` wins over the block.

`zombie_min_age_hours` is `zombie_min_age` in hours. Set it when several processes share one task
table. `nothing`, the default, is no recovery by age.

The block starts nothing: workers run because the application calls `worker_startup`, and their
queues are declared there.

Public, not exported: call it as `Nitro.WorkerSettings`.
"""
Base.@kwdef struct WorkerSettings
    cleanup_interval_hours::Float64 = DEFAULT_CLEANUP_INTERVAL_HOURS
    cleanup_retain_days::Int = DEFAULT_CLEANUP_RETAIN_DAYS
    zombie_min_age_hours::Union{Nothing, Float64} = nothing
end

Extractors.validate(s::ServerSettings) = !isempty(s.host) && 0 <= s.port <= 65535
Extractors.validate(s::WorkerSettings) =
    isfinite(s.cleanup_interval_hours) && s.cleanup_interval_hours > 0 && s.cleanup_retain_days >= 0 &&
    (s.zombie_min_age_hours === nothing || (isfinite(s.zombie_min_age_hours) && s.zombie_min_age_hours >= 0))

# What a refused block of Nitro's own says it takes. An application's struct has only its path.
_requirement(@nospecialize(_)) = ""
_requirement(::ServerSettings) = ": `host` must not be empty, and `port` must be from 0 to 65535"
_requirement(::WorkerSettings) = ": `cleanup_interval_hours` must be positive, and " *
    "`cleanup_retain_days` and `zombie_min_age_hours` must not be negative"

# ── What was set, and from where ─────────────────────────────────────────────────────────────

# One value that was set: its path, the variable it came from (`""` for the file), and whether its
# field is a secret. Names only; the value is never here.
struct SettingSource
    path::String
    variable::String
    secret::Bool
end

# What `load_settings` found. Empty (`file == ""`, no entries) for a `Settings` built in code.
struct SettingsRecord
    file::String
    env::String
    entries::Vector{SettingSource}
end
SettingsRecord() = SettingsRecord("", "", SettingSource[])

"""
    Nitro.Settings{T}
    Nitro.Settings(; server = ServerSettings(), workers = WorkerSettings(), custom)

An application's settings: the blocks Nitro ships, under the same names in every application, and
the application's own struct `T` under `custom`.

```julia
Base.@kwdef struct ShopSettings
    page_size::Int = 50
    mail_key::SecretString                 # no default: required
end
const AppConfig = Nitro.Settings{ShopSettings}
```

[`Nitro.load_settings`](@ref Nitro.Core.SettingsLoader.load_settings) fills one from a file and the
environment. Each block goes to the call that reads it, and the whole value is the application's
context:

```julia
serve(app; settings = config.server, context = config,
      middleware = (worker_startup(app; settings = config.workers, queues = ["reports"]),))
```

A handler then reads `getcontext(req, AppConfig).custom.page_size`.

With a `Settings` as its `context`, `serve` prints a summary of what was set and from where, names
only, and warns about each block that was set and that this `App` did not use. `Settings(custom = x)`,
built in code for a test or a precompile workload, has the same type and nothing recorded as set.

Public, not exported: call it as `Nitro.Settings`.
"""
struct Settings{T}
    server::ServerSettings
    workers::WorkerSettings
    custom::T
    record::SettingsRecord
end
Settings{T}(; server::ServerSettings = ServerSettings(), workers::WorkerSettings = WorkerSettings(),
            custom::T) where {T} = Settings{T}(server, workers, custom, SettingsRecord())
Settings(; custom, kwargs...) = Settings{typeof(custom)}(; custom, kwargs...)

const _BLOCKS = (:server, :workers)

# Names only: a field of `custom` may be a plain `String` that is still nobody's business.
function Base.show(io::IO, s::Settings{T}) where {T}
    print(io, "Nitro.Settings{", T, "}(")
    print(io, isempty(s.record.entries) ? "nothing set" : "set: " * join((e.path for e in s.record.entries), ", "))
    print(io, ")")
end

# ── The loader ───────────────────────────────────────────────────────────────────────────────

"""
    Nitro.load_settings(T, source; env = current_env(), env_names = ()) -> T

Build a `T` from a settings file and the environment. `T` is a [`Nitro.Settings`](@ref
Nitro.Core.SettingsLoader.Settings)`{MyStruct}`, or a struct that is all the application's own.
`source` is the path of a TOML file, or any `AbstractDict` (for another format, such as what a YAML
package returns).

```julia
load_config(root) = Nitro.load_settings(AppConfig, joinpath(root, "config", "settings.toml");
                                        env_names = ("custom.mail_key" => "MAIL_KEY",))
```

Each layer wins over the one before it:

1. the defaults the structs declare;
2. the file;
3. the file's tables for the environment `env`: `[prod.server]` is merged over `[server]`, key by
   key. Only `dev`, `test` and `prod` can have tables, and a file needs none;
4. variables. `HOST` and `PORT` set `server.host` and `server.port` of a `Settings`. Any other is
   named in `env_names`, as `"path.to.field" => "VARIABLE"`, which also replaces a built-in name. A
   path may name one key of a `Dict` field. A variable that is set and empty counts as set.

**Types.** A value in the file keeps its TOML type, so `port = "8080"` is an error; an integer is
accepted for a `Float64` field. A variable is text, and is parsed: an integer, a float, a `Bool`
(`true`, `false`, `1`, `0`), a `String`, a `SecretString`, a date, a `Union{Nothing, …}` of one of
them, or a `Vector` of them separated by commas. The file also fills nested structs, vectors of
structs, and a `Dict{String, V}`, whose keys are merged over the default's. Every struct needs a
keyword constructor: declare it with `Base.@kwdef`.

**A partial table changes only the fields it sets**, over the default instance the parent struct
declares, at any depth.

**Errors.** One `ArgumentError` lists every problem, each with its path: a key no field has (with a
suggestion), a value of the wrong type, a required field nothing sets, and a struct that
[`Nitro.validate`](@ref validate) refuses. It never shows a value. The tables of the other
environments are checked too, so a mistake in `[prod.server]` shows in development. An empty
`SecretString` is refused. A missing file is an error that names the path.

Two limits:

- A default computed from another field (`logs = root * "/logs"`) keeps the value it had in the
  default instance when the file sets only the other field of a nested struct.
- Default expressions can run more than once, and an inner constructor that validates can see a
  value in which the file's nested tables are not applied yet. Put a check that involves a nested
  struct in `Nitro.validate`, which runs on the final value only.

Public, not exported: call it as `Nitro.load_settings`.
"""
load_settings(::Type{T}, path::AbstractString; env::AbstractString = current_env(), env_names = ()) where {T} =
    _load(T, _read_file(String(path)), _shown_path(String(path)), String(env), env_names)::T
load_settings(::Type{T}, table::AbstractDict; env::AbstractString = current_env(), env_names = ()) where {T} =
    _load(T, table, "a table", String(env), env_names)::T

# Relative to the working directory when the file is inside it, which is how a person names it.
function _shown_path(path::String)::String
    rel = try relpath(path) catch; path end      # another drive on Windows
    return startswith(rel, "..") ? path : rel
end

function _read_file(path::String)
    isfile(path) || throw(ArgumentError("settings: there is no file at $path"))
    parsed = TOML.tryparsefile(path)
    # Its line and column only: the parser's own text prints the line it stopped at.
    parsed isa TOML.ParserError && throw(ArgumentError(
        "settings: $path is not valid TOML: it stops at line $(parsed.line), column $(parsed.column)"))
    return parsed
end

# A variable's text, in the tree where a file's value would be.
struct _FromVariable
    name::String
    text::String
end

struct _Bad end           # a value that did not convert; the problem is already reported
const _BAD = _Bad()

const _Tree = Dict{String, Any}

function _load(@nospecialize(T), source::AbstractDict, file::String, env::String, env_names)
    problems = String[]
    for name in _fields(T)
        String(name) in NITRO_ENVS && throw(ArgumentError(
            "settings: $T has a top-level field named `$name`, which is the name of an environment's table. Rename it"))
    end
    raw = _tree(source)
    layers = _Tree()
    for name in NITRO_ENVS
        haskey(raw, name) || continue
        table = pop!(raw, name)
        table isa _Tree || (push!(problems, "`$name` must be a table: it holds the settings of that environment"); continue)
        layers[name] = table
    end

    # Every table of the file on its own, the other environments' included, before they are merged.
    _check_table(problems, T, raw, "", NITRO_ENVS)
    for name in NITRO_ENVS
        haskey(layers, name) && _check_table(problems, T, layers[name], name, ())
    end

    tree = haskey(layers, env) ? _merge!(raw, layers[env]) : raw
    _place_variables!(problems, T, tree, env_names)
    value = _build(problems, T, tree, _BAD, "")
    entries = SettingSource[]
    _record!(entries, T, tree, "")
    value === _BAD || _validate!(problems, value, "", entries)
    isempty(problems) || throw(_settings_error(unique!(problems), file, env))
    return _with_record(value, SettingsRecord(file, env, entries))
end

_with_record(@nospecialize(value), ::SettingsRecord) = value
_with_record(s::Settings{T}, record::SettingsRecord) where {T} = Settings{T}(s.server, s.workers, s.custom, record)

function _settings_error(problems::Vector{String}, file::String, env::String)::ArgumentError
    n = length(problems)
    return ArgumentError(string("settings (", file, ", ", env, "): ", n == 1 ? "1 problem" : "$n problems",
                                (string("\n  - ", p) for p in problems)...))
end

# A copy with `String` keys, so a YAML package's `Dict{Any,Any}` reads like TOML's, and the merge
# below never writes into the caller's table.
function _tree(source::AbstractDict)::_Tree
    out = _Tree()
    for (k, v) in source
        out[string(k)] = v isa AbstractDict ? _tree(v) :
                         v isa AbstractVector ? Any[x isa AbstractDict ? _tree(x) : x for x in v] : v
    end
    return out
end

function _merge!(base::_Tree, over::_Tree)::_Tree
    for (k, v) in over
        old = get(base, k, nothing)
        base[k] = old isa _Tree && v isa _Tree ? _merge!(old, v) : v
    end
    return base
end

# ── Types ────────────────────────────────────────────────────────────────────────────────────

# The fields a table can set. `record` is the loader's own.
_fields(@nospecialize(T)) = fieldnames(T)
_fields(::Type{<:Settings}) = (:server, :workers, :custom)

_inner(@nospecialize(T)) = T isa Union ? Base.typesplit(T, Nothing) : T
_is_table_map(@nospecialize(T)) = T isa DataType && T <: AbstractDict
_is_list(@nospecialize(T)) = T isa DataType && T <: AbstractVector

# Whether a field of type `T` is a struct a table fills. Anything else a file can hold is a leaf.
function _is_block(@nospecialize(T))::Bool
    T <: Settings && return true
    return T isa DataType && isconcretetype(T) && isstructtype(T) && !(T <: Number) && !(T <: AbstractString) &&
           !(T <: AbstractDict) && !(T <: AbstractArray) && !(T <: Dates.AbstractTime) && !(T <: Tuple) &&
           T !== SecretString && T !== Nothing && T !== Symbol
end
_is_buildable(@nospecialize(T))::Bool = T <: Settings || kw_constructible(T)

_join(path::String, name) = isempty(path) ? String(name) : string(path, '.', name)

_type_name(@nospecialize(T))::String =
    T <: Bool ? "true or false" : T <: Integer ? "an integer" : T <: Real ? "a number" :
    T <: AbstractString ? "a string" : T === SecretString ? "a string" : _is_list(T) ? "an array" :
    _is_table_map(T) || _is_block(T) ? "a table" : string("a value of type ", T)

_kind(@nospecialize(v))::String =
    v isa Bool ? "true or false" : v isa Integer ? "an integer" : v isa Real ? "a number" :
    v isa AbstractString ? "a string" : v isa AbstractVector ? "an array" : v isa AbstractDict ? "a table" :
    v === nothing ? "empty" : string("a ", nameof(typeof(v)))

# ── Checking a table's keys and the types of its values ──────────────────────────────────────

function _check_table(problems::Vector{String}, @nospecialize(T), table::_Tree, path::String, tables)
    if !_is_buildable(T)
        push!(problems, _not_buildable(T, path))
        return nothing
    end
    names = _fields(T)
    for key in sort!(collect(keys(table)))
        i = findfirst(n -> String(n) == key, names)
        if i === nothing
            push!(problems, _unknown_key(key, path, (map(String, names)..., tables...)))
        else
            _check_value(problems, fieldtype(T, names[i]), table[key], _join(path, key))
        end
    end
    return nothing
end

function _check_value(problems::Vector{String}, @nospecialize(FT), @nospecialize(v), path::String)
    T = _inner(FT)
    if v isa _Tree && _is_block(T)
        _check_table(problems, T, v, path, ())
    elseif v isa _Tree && _is_table_map(T)
        for key in sort!(collect(keys(v)))
            _check_value(problems, valtype(T), v[key], _join(path, key))
        end
    elseif v isa AbstractVector && _is_list(T)
        for (i, x) in enumerate(v)
            _check_value(problems, eltype(T), x, "$path[$i]")
        end
    else
        _leaf(problems, FT, v, path)
    end
    return nothing
end

_not_buildable(@nospecialize(T), path::String) = string(
    isempty(path) ? "" : "`$path`: ", "$T has no keyword constructor, so nothing can fill it. Declare it with `Base.@kwdef`")

function _unknown_key(key::String, path::String, known)::String
    full = _join(path, key)
    isempty(known) && return "`$full` is not a setting: nothing is known there"
    d, best = findmin(k -> _edit_distance(lowercase(key), k), known)
    near = known[best]
    return d <= max(2, length(near) ÷ 3) ? "`$full` is not a setting. Did you mean `$(_join(path, near))`?" :
                                          "`$full` is not a setting. Known there: " * join(known, ", ")
end

function _edit_distance(a::String, b::String)::Int
    x, y = collect(a), collect(b)
    row = collect(0:length(y))
    for i in eachindex(x)
        previous, row[1] = row[1], i
        for j in eachindex(y)
            previous, row[j+1] = row[j+1], min(row[j+1] + 1, row[j] + 1, previous + (x[i] != y[j]))
        end
    end
    return row[end]
end

# ── One value ────────────────────────────────────────────────────────────────────────────────

# `v` as a field of type `FT`, or `_BAD` with the problem reported.
function _leaf(problems::Vector{String}, @nospecialize(FT), @nospecialize(v), path::String)
    T = _inner(FT)
    if v isa _FromVariable
        out = _parse(T, v.text)
        out === _BAD || return out
        push!(problems, T === SecretString ? "`$path`: the variable $(v.name) is empty" :
                        "`$path`: the variable $(v.name) does not hold $(_type_name(T))")
        return _BAD
    end
    v === nothing && FT !== T && return nothing
    out = _convert(T, v)
    out === _BAD || return out
    push!(problems, T === SecretString && v isa AbstractString ? "`$path` is empty" :
                    "`$path` must be $(_type_name(T)), and the file has $(_kind(v))")
    return _BAD
end

# A file's value: no conversion but an integer to a wider or floating type.
function _convert(@nospecialize(T), @nospecialize(v))
    T === SecretString && return v isa AbstractString && !isempty(v) ? SecretString(v) :
                                 v isa SecretString ? v : _BAD
    v isa T && return v
    v isa Bool && return _BAD                       # a `Bool` is an `Integer` to Julia, not to a reader
    T <: AbstractString && return v isa AbstractString ? _try(T, v) : _BAD
    T <: Integer && return v isa Integer && T !== Bool ? _try(T, v) : _BAD
    T <: AbstractFloat && return v isa Real ? _try(T, v) : _BAD
    return _BAD
end
_try(@nospecialize(T), @nospecialize(v)) = try T(v) catch e; e isa InterruptException && rethrow(); _BAD end

# A variable's text.
function _parse(@nospecialize(T), text::String)
    T === SecretString && return isempty(text) ? _BAD : SecretString(text)
    (T === Any || T === String || T === AbstractString) && return text
    if _is_list(T)
        isempty(strip(text)) && return eltype(T)[]
        out = eltype(T)[]
        for part in eachsplit(text, ',')
            x = _parse(_inner(eltype(T)), String(strip(part)))
            x === _BAD && return _BAD
            push!(out, x)
        end
        return out
    end
    (T <: Number || T <: Dates.TimeType) && isconcretetype(T) || return _BAD
    out = try tryparse(T, text) catch e; e isa InterruptException && rethrow(); nothing end
    return out === nothing ? _BAD : out
end

# ── Variables ────────────────────────────────────────────────────────────────────────────────

_builtin_names(@nospecialize(_)) = Pair{String, String}[]
_builtin_names(::Type{<:Settings}) = ["server.host" => "HOST", "server.port" => "PORT"]

function _place_variables!(problems::Vector{String}, @nospecialize(T), tree::_Tree, env_names)
    names = _builtin_names(T)
    given = Set{String}()
    # One pair without its tuple's trailing comma iterates as its two halves.
    for (key, name) in (env_names isa Pair ? (env_names,) : env_names)
        path, variable = String(key), String(name)
        if path in given
            push!(problems, "`env_names` names `$path` twice")
            continue
        end
        push!(given, path)
        i = findfirst(p -> first(p) == path, names)
        i === nothing ? push!(names, path => variable) : (names[i] = path => variable)
    end
    for (path, variable) in names
        problem = _path_problem(T, path)
        if problem !== nothing
            push!(problems, "`env_names`: `$path` $problem")
            continue
        end
        text = get(ENV, variable, nothing)
        text === nothing && continue
        parts = split(path, '.')
        table = tree
        for part in parts[1:end-1]
            next = get(table, part, nothing)
            # Something other than a table there is reported already; the variable then has its own.
            next isa _Tree || (next = table[String(part)] = _Tree())
            table = next
        end
        table[String(parts[end])] = _FromVariable(variable, text)
    end
    return nothing
end

# Why `path` cannot take a variable, or `nothing`.
function _path_problem(@nospecialize(T), path::String)::Union{Nothing, String}
    at = T
    for part in eachsplit(path, '.')
        if _is_table_map(at)
            at = _inner(valtype(at))
        elseif _is_block(at)
            i = findfirst(n -> String(n) == part, _fields(at))
            i === nothing && return "is not a setting"
            at = _inner(fieldtype(at, _fields(at)[i]))
        else
            return "is not a setting"
        end
    end
    return _is_block(at) || _is_table_map(at) ? "is a table, and a variable holds one value" : nothing
end

# ── Building ─────────────────────────────────────────────────────────────────────────────────

# A `T` from `table`, over the instance `over`, or from `T`'s own defaults when `over` is `_BAD`.
# `_BAD` when it cannot be built; whatever stopped it is in `problems`. The file's unknown keys and
# wrong types are `_check_table`'s to report, so here they are only skipped.
function _build(problems::Vector{String}, @nospecialize(T), table::_Tree, @nospecialize(over), path::String)
    _is_buildable(T) || (push!(problems, _not_buildable(T, path)); return _BAD)
    names = _fields(T)
    given = Dict{Symbol, Any}()          # fields whose whole value is known
    partial = Symbol[]                   # fields a table changes in part: they need the default first
    bad = false
    for name in names
        haskey(table, String(name)) || continue
        FT = fieldtype(T, name)
        v = table[String(name)]
        if v isa _Tree && (_is_block(_inner(FT)) || _is_table_map(_inner(FT)))
            push!(partial, name)
            continue
        end
        x = _value(problems, FT, v, _BAD, _join(path, name))
        x === _BAD ? (bad = true) : (given[name] = x)
    end
    # Assigned once: the closure below captures it, and a reassigned capture is boxed (#364).
    base = over === _BAD ? _instance(problems, T, given, table, path) : over
    base === _BAD && return _BAD
    isempty(partial) && (over === _BAD || isempty(given)) && return bad ? _BAD : base
    for name in partial
        # Built by `_instance` already when it has no default: built over itself, it is the same.
        x = _value(problems, fieldtype(T, name), table[String(name)], getfield(base, name), _join(path, name))
        x === _BAD ? (bad = true) : (given[name] = x)
    end
    bad && return _BAD
    # Every field passed, so no default expression runs again.
    return _construct(problems, T, Pair{Symbol, Any}[n => get(() -> getfield(base, n), given, n) for n in names], path)
end

# A field's value from what the tree holds for it, over `base`, the value it would have without.
function _value(problems::Vector{String}, @nospecialize(FT), @nospecialize(v), @nospecialize(base), path::String)
    T = _inner(FT)
    if v isa _Tree && _is_block(T)
        return _build(problems, T, v, base isa T ? base : _BAD, path)
    elseif v isa _Tree && _is_table_map(T)
        V = valtype(T)
        out = Dict{String, V}()
        base isa AbstractDict && merge!(out, base)
        for key in sort!(collect(keys(v)))
            x = _value(problems, V, v[key], get(out, key, _BAD), _join(path, key))
            x === _BAD && return _BAD
            out[key] = x
        end
        return out isa T ? out : _try(T, out)
    elseif v isa AbstractVector && _is_list(T)
        out = eltype(T)[]
        for (i, x) in enumerate(v)
            y = _value(problems, eltype(T), x, _BAD, "$path[$i]")
            y === _BAD && return _BAD
            push!(out, y)
        end
        return out
    end
    # The file's own wrong types are reported by `_check_table`; a variable's only here.
    return _leaf(v isa _FromVariable ? problems : String[], FT, v, path)
end

# `T` from its own defaults, with the fields in `given`. What has no default is found by asking: the
# keyword constructor throws `UndefKeywordError` for it. A struct with no default instance is built
# from its own type, so a field missing inside it is reported with its own path.
function _instance(problems::Vector{String}, @nospecialize(T), given::Dict{Symbol, Any}, table::_Tree, path::String)
    T <: Settings && return _settings_instance(problems, T, given, table, path)
    out = _attempt(T, collect(Pair{Symbol, Any}, given))
    out isa _Threw || return out
    required = Symbol[n for n in _fields(T) if !haskey(given, n) && _is_required(T, n)]
    isempty(required) && return _refused(problems, out, path)
    complete = true
    for name in required
        FT = fieldtype(T, name)
        if haskey(table, String(name)) || _is_block(FT)
            sub = get(table, String(name), _Tree())
            x = sub isa _Tree ? _value(problems, FT, sub, _BAD, _join(path, name)) : _BAD
            x === _BAD ? (complete = false) : (given[name] = x)
        else
            push!(problems, "`$(_join(path, name))` is required, and nothing sets it")
            complete = false
        end
    end
    complete || return _BAD
    return _construct(problems, T, collect(Pair{Symbol, Any}, given), path)
end

# `custom` is the only field without a default, so nothing is asked.
function _settings_instance(problems::Vector{String}, @nospecialize(T), given::Dict{Symbol, Any}, table::_Tree, path::String)
    if !haskey(given, :custom)
        sub = get(table, "custom", _Tree())
        custom = sub isa _Tree ? _value(problems, fieldtype(T, :custom), sub, _BAD, _join(path, "custom")) : _BAD
        if custom === _BAD
            # The other blocks' problems are still to be found.
            for name in _BLOCKS
                block = get(table, String(name), nothing)
                block isa _Tree && _build(problems, fieldtype(T, name), block, _BAD, _join(path, name))
            end
            return _BAD
        end
        given[:custom] = custom
    end
    return T(; given...)
end

# What a constructor threw: its type's name, never the exception, whose text can quote a value.
struct _Threw
    name::Symbol
end

function _attempt(@nospecialize(T), fields::Vector{Pair{Symbol, Any}})
    try
        return T(; fields...)
    catch e
        e isa InterruptException && rethrow()
        return _Threw(nameof(typeof(e)))
    end
end

# Whether `name` has no default. Every other field is passed, so the only default that can run is
# `name`'s own. `nothing` stands in for them: an `UndefKeywordError` comes before any conversion.
function _is_required(@nospecialize(T), name::Symbol)::Bool
    try
        T(; (n => nothing for n in _fields(T) if n !== name)...)
        return false
    catch e
        e isa InterruptException && rethrow()
        return e isa UndefKeywordError && e.var === name
    end
end

function _construct(problems::Vector{String}, @nospecialize(T), fields::Vector{Pair{Symbol, Any}}, path::String)
    out = _attempt(T, fields)
    return out isa _Threw ? _refused(problems, out, path) : out
end

function _refused(problems::Vector{String}, threw::_Threw, path::String)
    push!(problems, string(isempty(path) ? "the settings" : "`$path`",
                           " could not be built: its constructor threw $(threw.name) (the message is withheld)"))
    return _BAD
end

# ── Recording and validating ─────────────────────────────────────────────────────────────────

function _record!(entries::Vector{SettingSource}, @nospecialize(T), tree::_Tree, path::String)
    for name in _fields(T)
        haskey(tree, String(name)) || continue
        _record_value!(entries, fieldtype(T, name), tree[String(name)], _join(path, name))
    end
    return entries
end

function _record_value!(entries::Vector{SettingSource}, @nospecialize(FT), @nospecialize(v), path::String)
    T = _inner(FT)
    if v isa _Tree && _is_block(T)
        _record!(entries, T, v, path)
    elseif v isa _Tree && _is_table_map(T)
        for key in sort!(collect(keys(v)))
            _record_value!(entries, valtype(T), v[key], _join(path, key))
        end
    else
        secret = T === SecretString || (_is_list(T) && _inner(eltype(T)) === SecretString)
        push!(entries, SettingSource(path, v isa _FromVariable ? v.name : "", secret))
    end
    return nothing
end

# `Nitro.validate` on every struct of the final value, the inner ones first.
function _validate!(problems::Vector{String}, @nospecialize(x), path::String, entries::Vector{SettingSource})
    if x isa AbstractDict
        for (k, v) in x
            _validate!(problems, v, _join(path, string(k)), entries)
        end
        return nothing
    elseif x isa AbstractVector
        for (i, v) in enumerate(x)
            _validate!(problems, v, "$path[$i]", entries)
        end
        return nothing
    end
    _is_block(typeof(x)) && _is_buildable(typeof(x)) || return nothing
    for name in _fields(typeof(x))
        _validate!(problems, getfield(x, name), _join(path, name), entries)
    end
    answer = try
        validate(x)
    catch e
        e isa InterruptException && rethrow()
        _Threw(nameof(typeof(e)))
    end
    answer === true && return nothing
    subject = isempty(path) ? "the settings are" : "`$path` is"
    if answer === false
        from = ["`$(e.path)` comes from the variable $(e.variable)" for e in entries
                if !isempty(e.variable) && (isempty(path) || startswith(e.path, path * "."))]
        push!(problems, string(subject, " refused by `Nitro.validate`", _requirement(x),
                               isempty(from) ? "" : " (" * join(from, ", ") * ")"))
    else
        what = answer isa _Threw ? "threw $(answer.name) (the message is withheld)" : "did not return true or false"
        push!(problems, string(subject, " not validated: `Nitro.validate` ", what))
    end
    return nothing
end

# ── What `serve` and `worker_startup` read ───────────────────────────────────────────────────

# An explicit keyword, else the block's field, else the default. On the types, so it folds.
@inline _setting(given, _, ::Val, _) = given
@inline _setting(::NotGiven, ::Nothing, ::Val, default) = default
@inline _setting(::NotGiven, block::Union{ServerSettings, WorkerSettings}, ::Val{field}, _) where {field} = getfield(block, field)

# The type is named and the value is not: a whole `Settings` is the likely mistake, secrets and all.
@noinline _wrong_block(call::String, field::String, wanted::String, @nospecialize(got::Type)) = ArgumentError(
    "`$call` takes the `$field` block as `settings`, a `Nitro.$wanted` or `nothing`, and got a $(nameof(got)). " *
    "With a `Nitro.Settings`, pass `settings = config.$field`")

# That this `App` used a block (#162). On the `App`, never in a global, and never removed: the
# middleware built from the block can serve again after a `terminate`. An extension slot rather than
# a field of `App`, which every request's `internalrequest` would pay for.
_used_key(block::Symbol)::Symbol = block === :workers ? :_nitro_settings_workers : :_nitro_settings_server
_mark_used!(app::App, block::Symbol)::Nothing = (set_extension!(app, _used_key(block), true); nothing)

# The names of the databases the PormG extension knows, `nothing` without it. The extension adds the
# method, so a call is static in a trimmed image. Names only: nothing connects.
_loaded_databases(::Val)::Union{Nothing, Vector{String}} = nothing

const _HOW_TO_USE = (server = "serve(app; settings = config.server, …)",
                     workers = "worker_startup(app; settings = config.workers, …)")

# What `serve` says about its `context` before it listens: the summary, unless the banner is off, and
# one warning per block that was set and not used. Nothing for a context that is no `Settings`.
_settings_report(::App, @nospecialize(_), ::Bool) = nothing
function _settings_report(app::App, s::Settings, server_used::Bool)
    used = (server = server_used, workers = has_extension(app, _used_key(:workers)))
    unused = String[]
    for block in _BLOCKS
        entries = _entries(s.record, block)
        (isempty(entries) || used[block]) && continue
        push!(unused, string("[", block, "] is set (", join(map(_described, entries), ", "), ") in ", s.record.file,
                             " and not in use: call ", _HOW_TO_USE[block]))
    end
    return (; summary = _summary(s.record, used), unused)
end

_entries(record::SettingsRecord, block::Symbol)::Vector{SettingSource} =
    filter(e -> startswith(e.path, string(block, '.')), record.entries)

function _described(e::SettingSource)::String
    name = e.path[nextind(e.path, something(findfirst('.', e.path), 0)):end]
    isempty(e.variable) || return string(name, " (from ", e.variable, ")")
    return e.secret ? string(name, " (a secret, from the file)") : name
end

function _summary(record::SettingsRecord, used)::String
    io = IOBuffer()
    println(io, "Settings: ", isempty(record.file) ? "built in code" : string(record.file, " [", record.env, "]"))
    row(name, text, state) = println(io, rstrip(string("  ", rpad(name, 11), rpad(text, 42), "  ", state)))
    for block in _BLOCKS
        entries = _entries(record, block)
        text = isempty(entries) ? "not set, Nitro's defaults" : join(map(_described, entries), ", ")
        row(String(block), text, used[block] ? "in use" : "not in use")
    end
    custom = _entries(record, :custom)
    row("custom", isempty(custom) ? "not set, the application's defaults" : join(map(_described, custom), ", "), "")
    databases = _loaded_databases(Val(:pormg))
    databases === nothing || row("databases", isempty(databases) ? "none loaded" : join(databases, ", "), "")
    return String(take!(io))
end

end # module SettingsLoader
