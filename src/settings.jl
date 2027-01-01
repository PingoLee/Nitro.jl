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
# The loader runs in a `juliac --trim` executable too (#1248), so no call in it may depend on a type found
# at run time. It has two halves:
#
# * **The walks** (unknown keys, wrong types, variables, the record) read a `_Node`, a description of
#   the struct as plain values. They are compiled once, for every application.
# * **The typed step** (`_build`, `_validate!`) is compiled for each struct. It is kept small: what one field
#   needs is a function of the field's type, shared by every struct that has such a field.
#
# test/settings_static_tests.jl fails when a call stops being static, and bench/juliac/settings.jl is
# the executable the verifier reads.
module SettingsLoader

import TOML
using Dates: Dates
using ..Crypto: SecretString
using ..Constants: NotGiven, NOT_GIVEN, DEFAULT_HOST, DEFAULT_PORT, DEFAULT_CLEANUP_INTERVAL_HOURS,
    DEFAULT_CLEANUP_RETAIN_DAYS
using ..Environment: current_env, NITRO_ENVS
using ..Extractors: Extractors, validate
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
- Default expressions and inner constructors can run more than once, and an inner constructor that
  validates can see a value in which the file's nested tables are not applied yet. Put a check that
  involves a nested struct in `Nitro.validate`, which runs on the final value only.

Public, not exported: call it as `Nitro.load_settings`.
"""
load_settings(::Type{T}, path::AbstractString; env::AbstractString = current_env(), env_names = ()) where {T} =
    _load(T, _read_file(String(path)), _shown_path(String(path)), String(env), _asked(env_names))
load_settings(::Type{T}, table::AbstractDict; env::AbstractString = current_env(), env_names = ()) where {T} =
    _load(T, _tree(table), "a table", String(env), _asked(env_names))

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
    return _plain!(parsed)
end

# A variable's text, in the tree where a file's value would be.
struct _FromVariable
    name::String
    text::String
end

const _Tree = Dict{String, Any}

# The walks know one table type, `_Tree`, and one array type, `Vector{Any}`. TOML.jl gives its tables as
# `_Tree`, and its arrays as one of these types and no other (`parse_array` in Base's TOML parser).
function _plain!(table::_Tree)::_Tree
    for (k, v) in table
        table[k] = _plain_value(v)
    end
    return table
end
function _plain_value(@nospecialize(v))
    v isa _Tree && return _plain!(v)
    v isa Vector{Any} && return map!(_plain_value, v, v)
    v isa Vector{Int64} && return _untyped(v)
    v isa Vector{Float64} && return _untyped(v)
    v isa Vector{String} && return _untyped(v)
    v isa Vector{Bool} && return _untyped(v)
    v isa Vector{UInt64} && return _untyped(v)
    return v
end
_untyped(v::Vector)::Vector{Any} = copyto!(Vector{Any}(undef, length(v)), v)

# Any format's table, as a copy: a YAML package's `Dict{Any,Any}` reads like TOML's, and the merge below
# never writes into the caller's. Dynamic, and outside what a trimmed executable reads: that is a file.
function _tree(source::AbstractDict)::_Tree
    out = _Tree()
    for (k, v) in source
        out[string(k)] = _tree_value(v)
    end
    return out
end
_tree_value(@nospecialize(v)) = v isa AbstractDict ? _tree(v) : v isa AbstractVector ? Any[_tree_value(x) for x in v] :
                                v isa AbstractString ? String(v) : v

function _merge!(base::_Tree, over::_Tree)::_Tree
    for (k, v) in over
        old = get(base, k, nothing)
        base[k] = old isa _Tree && v isa _Tree ? _merge!(old, v) : v
    end
    return base
end

# One pair without its tuple's trailing comma iterates as its two halves.
_asked(pair::Pair) = [String(first(pair)) => String(last(pair))]
_asked(pairs) = Pair{String, String}[String(first(p)) => String(last(p)) for p in pairs]

@enum _Kind::UInt8 _BLOCK _MAP _LIST _LEAF

# What the walks know of a field's type. `nodes` has one per name for a struct, and the element's alone
# for a `Dict` and a list.
struct _Node
    kind::_Kind
    type::Any                            # for `isa`, which is static on a type held as a value
    name::String
    takes::String                        # what a message says it takes: "an integer"
    nullable::Bool
    buildable::Bool
    names::Vector{String}
    nodes::Vector{_Node}
end
_is_secret(node::_Node)::Bool = node.type === SecretString

function _load(::Type{T}, raw::_Tree, file::String, env::String, asked::Vector{Pair{String, String}})::T where {T}
    problems = String[]
    entries = SettingSource[]
    tree = _prepare!(problems, entries, _describe(T), raw, env, _builtin_names(T), asked)
    value = _build_root(problems, T, tree)
    value isa _Bad || _validate!(problems, value, "", entries)
    # Never an error that lists nothing, if a refusal above forgot to say why.
    value isa _Bad && isempty(problems) && push!(problems, "a value does not fit its field")
    isempty(problems) || throw(_settings_error(unique!(problems), file, env))
    return _with_record(value, SettingsRecord(file, env, entries))
end

_with_record(value, ::SettingsRecord) = value
_with_record(s::Settings{T}, record::SettingsRecord) where {T} = Settings{T}(s.server, s.workers, s.custom, record)

# The one tree the value is built from: the file, the table of its environment, then the variables.
function _prepare!(problems::Vector{String}, entries::Vector{SettingSource}, node::_Node, raw::_Tree, env::String,
                   names::Vector{Pair{String, String}}, asked::Vector{Pair{String, String}})::_Tree
    envs = String[NITRO_ENVS...]
    for name in node.names
        name in envs && throw(ArgumentError(string("settings: ", node.name, " has a top-level field named `", name,
                                                   "`, which is the name of an environment's table. Rename it")))
    end
    layers = Dict{String, _Tree}()
    for name in envs
        haskey(raw, name) || continue
        table = pop!(raw, name)
        table isa _Tree || (push!(problems, "`$name` must be a table: it holds the settings of that environment"); continue)
        layers[name] = table
    end

    # Every table of the file on its own, the other environments' included, before they are merged.
    _check_table(problems, node, raw, "", envs)
    for name in envs
        haskey(layers, name) && _check_table(problems, node, layers[name], name, String[])
    end

    tree = haskey(layers, env) ? _merge!(raw, layers[env]) : raw
    _place_variables!(problems, node, tree, names, asked)
    _record!(entries, node, tree, "")
    return tree
end

function _settings_error(problems::Vector{String}, file::String, env::String)::ArgumentError
    n = length(problems)
    return ArgumentError(string("settings (", file, ", ", env, "): ", n == 1 ? "1 problem" : "$n problems",
                                join(string("\n  - ", p) for p in problems)))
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

_join(path::String, name::String)::String = isempty(path) ? name : string(path, '.', name)

# A type's name without its module, which `string(T)` prints or not by what `Main` can see.
_shown(@nospecialize(T))::String = T isa DataType && isempty(T.parameters) ? String(nameof(T)) : string(T)

_type_name(@nospecialize(T))::String =
    T <: Bool ? "true or false" : T <: Integer ? "an integer" : T <: Real ? "a number" :
    T <: AbstractString ? "a string" : T === SecretString ? "a string" : _is_list(T) ? "an array" :
    _is_table_map(T) || _is_block(T) ? "a table" : string("a value of type ", _shown(T))

_kind(@nospecialize(v))::String =
    v isa Bool ? "true or false" : v isa Integer ? "an integer" : v isa Real ? "a number" :
    v isa AbstractString ? "a string" : v isa Vector{Any} ? "an array" : v isa _Tree ? "a table" :
    v === nothing ? "empty" : string("a ", String(nameof(typeof(v))))

# The fields of `T` that have no default, as a `Val` of their names. A `@generated` body may not ask the
# method table, so the question goes to inference, which folds the answer into the code: does the
# keyword constructor, given every field but this one, always throw? Nothing of the application runs.
# A default that always throws counts as no default. test/settings_static_tests.jl pins the answers.
@generated function _required(::Type{T}) where {T}
    names = _fields(T)
    asked = map(names) do name
        rest = Tuple(n for n in names if n !== name)
        given = NamedTuple{rest, Tuple{(fieldtype(T, n) for n in rest)...}}
        :((Core.Compiler.return_type(Core.kwcall, Tuple{$given, Type{T}}) === Union{} ? ($(QuoteNode(name)),) : ())...)
    end
    # Most structs have a default for every field, and one question says so.
    return :(Core.Compiler.return_type(T, Tuple{}) !== Union{} ? Val{()}() : Val{($(asked...),)}())
end

# Whether `T` has a keyword constructor that takes every field, asked the same way.
@generated function _is_buildable(::Type{T}) where {T}
    (T <: Settings || isempty(fieldnames(T))) && return true
    given = NamedTuple{fieldnames(T), Tuple{fieldtypes(T)...}}
    return :(Core.Compiler.return_type(Core.kwcall, Tuple{$given, Type{T}}) !== Union{})
end

_kind_of(@nospecialize(T))::_Kind = _is_table_map(T) ? _MAP : _is_list(T) ? _LIST : _is_block(T) ? _BLOCK : _LEAF

# The name of `FT`'s node in `_describe`'s body, with the code that makes it and links its fields' nodes to
# it. Defined before that function: a generator sees only what comes before it.
function _describe!(seen::Vector{Any}, make::Vector{Any}, link::Vector{Any}, @nospecialize(FT))::Symbol
    at = findfirst(x -> x === FT, seen)
    at === nothing || return Symbol(:node, at)
    push!(seen, FT)
    me, T = Symbol(:node, length(seen)), _inner(FT)
    kind = _kind_of(T)
    names = kind === _BLOCK ? _fields(T) : ()
    below = kind === _BLOCK ? Any[fieldtype(T, n) for n in names] :
            kind === _MAP ? Any[valtype(T)] : kind === _LIST ? Any[eltype(T)] : Any[]
    push!(make, :($me = _Node($kind, $T, $(_shown(T)), $(_type_name(T)), $(FT !== T),
                              $(kind === _BLOCK ? :(_is_buildable($T)) : true),
                              String[$(map(String, names)...)], _Node[])))
    for B in below
        push!(link, :(push!($me.nodes, $(_describe!(seen, make, link, B)))))
    end
    return me
end

# One flat body for the whole tree of types: a function that called itself for each field would be a cycle
# of method instances, which the trimmer leaves unresolved. A type met twice is one node, so a struct
# may hold a list of itself.
@generated function _describe(::Type{Root}) where {Root}
    seen, make, link = Any[], Any[], Any[]
    root = _describe!(seen, make, link, Root)
    return Expr(:block, make..., link..., root)
end

# ── Checking a table's keys and the types of its values ──────────────────────────────────────

function _check_table(problems::Vector{String}, node::_Node, table::_Tree, path::String, tables::Vector{String})
    if !node.buildable
        push!(problems, _not_buildable(node.name, path))
        return nothing
    end
    for key in sort!(collect(keys(table)))
        i = findfirst(==(key), node.names)
        if i === nothing
            push!(problems, _unknown_key(key, path, vcat(node.names, tables)))
        else
            _check_value(problems, node.nodes[i], table[key], _join(path, key))
        end
    end
    return nothing
end

function _check_value(problems::Vector{String}, node::_Node, @nospecialize(v), path::String)
    if v isa _Tree && node.kind === _BLOCK
        _check_table(problems, node, v, path, String[])
    elseif v isa _Tree && node.kind === _MAP
        for key in sort!(collect(keys(v)))
            _check_value(problems, node.nodes[1], v[key], _join(path, key))
        end
    elseif v isa Vector{Any} && node.kind === _LIST
        for i in eachindex(v)
            _check_value(problems, node.nodes[1], v[i], "$path[$i]")
        end
    elseif !_fits(node, v)
        push!(problems, _is_secret(node) && v isa String ? "`$path` is empty" : _wrong_type(path, node.takes, v))
    end
    return nothing
end

_wrong_type(path::String, takes::String, @nospecialize(v))::String =
    string("`", path, "` must be ", takes, ", and the file has ", _kind(v))

# Whether `_convert` will take `v`, from the description alone. What only the type can answer, it reports.
function _fits(node::_Node, @nospecialize(v))::Bool
    T = node.type::Type
    v === nothing && return node.nullable || v isa T
    T === SecretString && return v isa SecretString || (v isa String && !isempty(v))
    v isa T && return true
    # A `Bool` is an `Integer` to Julia, and not to a reader, in the file or as the field's type.
    (node.kind === _LEAF && !(v isa Bool) && T !== Bool) || return false
    T <: Integer && return v isa Integer && _in_range(T, v)
    T <: AbstractFloat && return v isa Real
    return T <: AbstractString && v isa String
end

# The integers a file, or another format's table, can hold, and the floats.
const _INTS = (Int64, Int128, UInt64, UInt128, BigInt, Int32, Int16, Int8, UInt32, UInt16, UInt8)
const _FLOATS = (Float64, Float32, Float16)
# Their ranges, on a type held as a value. The others' are `_convert`'s to judge.
const _RANGED = (Int64, UInt64, Int32, UInt32, Int16, UInt16, Int8, UInt8)
@eval function _in_range(@nospecialize(T), @nospecialize(v))::Bool
    x = v isa Int64 ? Int128(v) : v isa UInt64 ? Int128(v) : v isa Int128 ? v : nothing
    x === nothing && return !($(Expr(:||, (:(T === $S) for S in _RANGED)...)))     # wider than every one of them
    $((:(T === $S && return typemin($S) <= x <= typemax($S)) for S in _RANGED)...)
    return true
end

_not_buildable(name::String, path::String)::String = string(
    isempty(path) ? "" : "`$path`: ", name, " has no keyword constructor, so nothing can fill it. Declare it with `Base.@kwdef`")

function _unknown_key(key::String, path::String, known::Vector{String})::String
    full = _join(path, key)
    isempty(known) && return "`$full` is not a setting: nothing is known there"
    d, best = findmin([_edit_distance(lowercase(key), k) for k in known])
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

# ── Variables ────────────────────────────────────────────────────────────────────────────────

_builtin_names(::Type) = Pair{String, String}[]
_builtin_names(::Type{<:Settings}) = ["server.host" => "HOST", "server.port" => "PORT"]

function _place_variables!(problems::Vector{String}, node::_Node, tree::_Tree, names::Vector{Pair{String, String}},
                           asked::Vector{Pair{String, String}})
    given = Set{String}()
    for (path, variable) in asked
        if path in given
            push!(problems, "`env_names` names `$path` twice")
            continue
        end
        push!(given, path)
        i = findfirst(p -> first(p) == path, names)
        i === nothing ? push!(names, path => variable) : (names[i] = path => variable)
    end
    for (path, variable) in names
        problem = _path_problem(node, path)
        if problem !== nothing
            push!(problems, "`env_names`: `$path` $problem")
            continue
        end
        text = get(ENV, variable, nothing)
        text === nothing && continue
        parts = map(String, split(path, '.'))
        table = tree
        for part in parts[1:end-1]
            next = get(table, part, nothing)
            # Something other than a table there is reported already; the variable then has its own.
            next isa _Tree || (next = table[part] = _Tree())
            table = next
        end
        table[parts[end]] = _FromVariable(variable, text)
    end
    return nothing
end

# Why `path` cannot take a variable, or `nothing`.
function _path_problem(node::_Node, path::String)::Union{Nothing, String}
    at = node
    for part in eachsplit(path, '.')
        if at.kind === _MAP
            at = at.nodes[1]
        elseif at.kind === _BLOCK
            i = findfirst(==(part), at.names)
            i === nothing && return "is not a setting"
            at = at.nodes[i]
        else
            return "is not a setting"
        end
    end
    return at.kind === _BLOCK || at.kind === _MAP ? "is a table, and a variable holds one value" : nothing
end

# ── One value ────────────────────────────────────────────────────────────────────────────────

struct _Bad end           # a value that did not convert; the problem is already reported

# A value of the tree. A concrete type, because `@nospecialize` does nothing on a `@generated` method: a
# call with an argument inferred `Any` is then dynamic wherever it is not inlined.
struct _Raw
    v::Any
end

# A field on its way. Its state says whether `value` can be read, so a field's type never becomes a `Union`
# with a marker.
@enum _State::UInt8 _UNSET _GIVEN _DEFAULT _REFUSED
mutable struct _Slot{FT}
    state::_State
    value::FT
    _Slot{FT}() where {FT} = new{FT}(_UNSET)
end
_set!(slot::_Slot{FT}, x::FT, state::_State = _GIVEN) where {FT} = (slot.value = x; slot.state = state; true)
_refuse!(slot::_Slot)::Bool = (slot.state = _REFUSED; false)
_holds(slot::_Slot)::Bool = slot.state === _GIVEN || slot.state === _DEFAULT

_try(::Type{T}, v) where {T} = try T(v)::T catch e; e isa InterruptException && rethrow(); _Bad() end

# A file's value: no conversion but an integer to a wider or floating type.
@generated function _convert(::Type{T}, raw::_Raw) where {T}
    T === SecretString && return quote
        v = raw.v
        v isa String && !isempty(v) ? SecretString(v) : v isa SecretString ? v : _Bad()
    end
    from = T === Bool ? () : T <: AbstractString ? (String,) : T <: Integer ? _INTS :
           T <: AbstractFloat ? (_INTS..., _FLOATS...) : ()
    return quote
        v = raw.v
        v isa T && return v
        $((:(v isa $S && return _try(T, v)) for S in from if S !== T)...)
        return _Bad()
    end
end

# A variable's text.
@generated function _parse(::Type{T}, text::String) where {T}
    T === SecretString && return :(isempty(text) ? _Bad() : SecretString(text))
    (T === Any || T === String || T === AbstractString) && return :text
    _is_list(T) && return quote
        out = $(eltype(T))[]
        isempty(strip(text)) && return out
        for part in eachsplit(text, ',')
            x = _parse($(_inner(eltype(T))), String(strip(part)))
            x isa _Bad && return _Bad()
            push!(out, x)
        end
        return out
    end
    (T <: Number || T <: Dates.TimeType) && isconcretetype(T) || return :(_Bad())
    return quote
        out = try tryparse(T, text) catch e; e isa InterruptException && rethrow(); nothing end
        out === nothing ? _Bad() : out
    end
end

# ── Building ─────────────────────────────────────────────────────────────────────────────────
#
# Each of these answers whether the slot, or the struct, was filled. When it was not, what stopped it is in
# `problems`. The file's unknown keys and wrong types are `_check_table`'s to report, so here they are only
# skipped.

# A field's value from what the tree holds for it, over the value the slot has already.
@noinline @generated function _value!(problems::Vector{String}, slot::_Slot{FT}, raw::_Raw, path::String)::Bool where {FT}
    T = _inner(FT)
    kind = _kind_of(T)
    nested = kind === _BLOCK ? :(v isa _Tree && return _block!(problems, slot, $T, v, path)) :
             kind === _MAP ? :(v isa _Tree && return _map!(problems, slot, $T, v, path)) :
             kind === _LIST ? :(v isa Vector{Any} && return _list!(problems, slot, $T, v, path)) : nothing
    # A type `_fits` judges by class alone: an application's own number, an `Int128`. A value of the class that
    # the type refuses is reported here; every other wrong type has been, under its table's path.
    class = T <: Integer ? Integer : T <: AbstractFloat ? Real : T <: AbstractString ? String : Union{}
    by_class = class !== Union{} && !(T in (_RANGED..., _FLOATS..., Bool, String))
    return quote
        v = raw.v
        $nested
        if v isa _FromVariable
            x = _parse($T, v.text)
            x isa _Bad || return _set!(slot, convert(FT, x))
            push!(problems, $(T === SecretString) ? "`$path`: the variable $(v.name) is empty" :
                            string("`", path, "`: the variable ", v.name, " does not hold ", $(_type_name(T))))
            return _refuse!(slot)
        end
        $(FT === T ? nothing : :(v === nothing && return _set!(slot, nothing)))
        y = _convert($T, raw)
        y isa _Bad || return _set!(slot, convert(FT, y))
        $(by_class ? :(v isa $class && !(v isa Bool) && push!(problems, _wrong_type(path, $(_type_name(T)), v))) : nothing)
        return _refuse!(slot)
    end
end

function _block!(problems::Vector{String}, slot::_Slot, ::Type{T}, table::_Tree, path::String)::Bool where {T}
    over = _Slot{T}()
    if _holds(slot)
        x = slot.value
        x isa T && _set!(over, x)
    end
    out = _build(problems, T, table, over, path)
    return out isa _Bad ? _refuse!(slot) : _set!(slot, out)
end

function _map!(problems::Vector{String}, slot::_Slot{FT}, ::Type{T}, table::_Tree, path::String)::Bool where {FT, T}
    if !(String <: keytype(T))
        push!(problems, string("`", path, "` cannot be filled: a table's keys are strings, and its type is ", _name_of(T)))
        return _refuse!(slot)
    end
    V = valtype(T)
    out = Dict{String, V}()
    if _holds(slot)
        x = slot.value
        x isa T && merge!(out, x)
    end
    for key in sort!(collect(keys(table)))
        item = _Slot{V}()
        haskey(out, key) && _set!(item, out[key], _DEFAULT)
        _value!(problems, item, _Raw(table[key]), _join(path, key)) || return _refuse!(slot)
        out[key] = item.value
    end
    y = out isa T ? out : _try(T, out)
    y isa _Bad || return _set!(slot, convert(FT, y))
    push!(problems, string("`", path, "` could not be built from a table as ", _name_of(T)))
    return _refuse!(slot)
end
@generated _name_of(::Type{T}) where {T} = _shown(T)

function _list!(problems::Vector{String}, slot::_Slot{FT}, ::Type{T}, list::Vector{Any}, path::String)::Bool where {FT, T}
    E = eltype(T)
    out = E[]
    for i in eachindex(list)
        item = _Slot{E}()
        _value!(problems, item, _Raw(list[i]), "$path[$i]") || return _refuse!(slot)
        push!(out, item.value)
    end
    return _set!(slot, convert(FT, out))
end

# What a constructor threw: its type's name, never the exception, whose text can quote a value.
struct _Threw
    name::String
end

# `T` from the fields `names`, each from its slot. The slots come in, not their values: a tuple with a few
# `Union{Nothing, …}` values has no concrete type, and the call would be dynamic. The `NamedTuple` made here
# has the fields' declared types, so it always has one.
@generated function _attempt(::Type{T}, ::Val{names}, slots::Tuple)::Union{T, _Threw} where {T, names}
    given = NamedTuple{names, Tuple{(S.parameters[1] for S in slots.parameters)...}}
    values = (:(slots[$i].value) for i in eachindex(names))
    return quote
        try
            return $(isempty(names) ? :(T()) : :(Core.kwcall($(Expr(:new, given, values...)), T)))::T
        catch e
            e isa InterruptException && rethrow()
            return _Threw(String(nameof(typeof(e))))
        end
    end
end

function _refused(problems::Vector{String}, threw::_Threw, path::String)::_Bad
    push!(problems, string(isempty(path) ? "the settings" : "`$path`",
                           " could not be built: its constructor threw ", threw.name, " (the message is withheld)"))
    return _Bad()
end

# The three steps of a field in `_fill`, compiled once for a field's type and never into a struct's own body.

# 1. What the tree gives whole. A table over a struct or a `Dict` waits for the default it changes.
@noinline function _take!(problems::Vector{String}, slot::_Slot, table::_Tree, key::String, partial::Bool, path::String)::Bool
    haskey(table, key) || return true
    v = table[key]
    partial && v isa _Tree && return true
    return _value!(problems, slot, _Raw(v), _join(path, key))
end
# 2. A field without a default. A struct that nothing sets is built from its own type, so a field missing
#    inside it is reported with its own path.
@noinline function _need!(problems::Vector{String}, slot::_Slot, table::_Tree, key::String, block::Bool, path::String)::Bool
    slot.state === _UNSET || return slot.state === _GIVEN
    set = haskey(table, key)
    if !(set || block)
        push!(problems, "`$(_join(path, key))` is required, and nothing sets it")
        return false
    end
    return _value!(problems, slot, _Raw(set ? table[key] : _Tree()), _join(path, key))
end
# 3. A table over the field's default.
@noinline function _overlay!(problems::Vector{String}, slot::_Slot, table::_Tree, key::String, path::String)::Bool
    slot.state === _DEFAULT && haskey(table, key) || return slot.state !== _REFUSED
    v = table[key]
    return v isa _Tree ? _value!(problems, slot, _Raw(v), _join(path, key)) : true
end

# A `T` from `table`, over the instance `over` holds, or from `T`'s own defaults.
function _build(problems::Vector{String}, ::Type{T}, table::_Tree, over::_Slot{T}, path::String) where {T}
    _is_buildable(T) && return _fill(problems, T, table, over, path, _required(T))
    push!(problems, _not_buildable(_name_of(T), path))
    return _Bad()
end

@generated function _fill(problems::Vector{String}, ::Type{T}, table::_Tree, over::_Slot{T}, path::String,
                          ::Val{Required}) where {T, Required}
    names = _fields(T)
    each = eachindex(names)
    slots = [Symbol(:slot, i) for i in each]
    types = [fieldtype(T, n) for n in names]
    keys = map(String, names)
    partial = [_kind_of(_inner(F)) in (_BLOCK, _MAP) for F in types]
    required = [n in Required for n in names]
    # A call of the constructor with the fields `which`, each from its slot.
    attempt(which) = :(_attempt(T, $(Val(Tuple(names[i] for i in which))), ($((slots[i] for i in which)...),)))

    takes = [:(_take!(problems, $(slots[i]), table, $(keys[i]), $(partial[i]), path) || (bad = true)) for i in each]
    from_over = [:($(slots[i]).state === _UNSET && _set!($(slots[i]), getfield(base, $(QuoteNode(names[i]))), _DEFAULT)) for i in each]
    needs = [:(_need!(problems, $(slots[i]), table, $(keys[i]), $(_kind_of(types[i]) === _BLOCK), path) || (complete = false))
             for i in each if required[i]]
    # A default may be computed from the fields before it, so each run of unset fields is read from an
    # instance built with every field before the run, and with the required ones after it.
    defaults = map(filter(i -> !required[i], each)) do i
        before = [j for j in each if j < i || required[j]]
        only_required = [j for j in each if required[j]]
        quote
            if _holds($(slots[i]))
                found.state = _UNSET
            else
                if found.state === _UNSET
                    x = $(attempt(before))
                    # A constructor that checks fields together can refuse some of them without the rest.
                    $(before == only_required ? nothing : :(x isa _Threw && (x = $(attempt(only_required)))))
                    x isa _Threw && return _refused(problems, x, path)
                    _set!(found, x)
                end
                _set!($(slots[i]), getfield(found.value, $(QuoteNode(names[i]))), _DEFAULT)
            end
        end
    end
    overlays = [:(_overlay!(problems, $(slots[i]), table, $(keys[i]), path) || (bad = true)) for i in each if partial[i]]
    return quote
        $((:($(slots[i]) = _Slot{$(types[i])}()) for i in each)...)
        bad = false
        $(takes...)
        if _holds(over)
            base = over.value
            $(from_over...)
        else
            complete = true
            $(needs...)
            complete || return _Bad()
            found = _Slot{T}()
            $(defaults...)
        end
        $(overlays...)
        bad && return _Bad()
        # Every field passed, so no default expression runs again.
        built = $(attempt(each))
        return built isa _Threw ? _refused(problems, built, path) : built
    end
end

# A `Settings` is the root and never a field. Its blocks have defaults, and `custom` is required.
_build_root(problems::Vector{String}, ::Type{T}, tree::_Tree) where {T} = _build(problems, T, tree, _Slot{T}(), "")
function _build_root(problems::Vector{String}, ::Type{Settings{C}}, tree::_Tree) where {C}
    # Each one is built whatever the others did: their problems are still to be found.
    server = _build(problems, ServerSettings, _table(tree, "server"), _over(ServerSettings()), "server")
    workers = _build(problems, WorkerSettings, _table(tree, "workers"), _over(WorkerSettings()), "workers")
    custom = _build(problems, C, _table(tree, "custom"), _Slot{C}(), "custom")
    (server isa _Bad || workers isa _Bad || custom isa _Bad) && return _Bad()
    return Settings{C}(server, workers, custom, SettingsRecord())
end
_over(x::T) where {T} = (slot = _Slot{T}(); _set!(slot, x); slot)
_table(tree::_Tree, key::String)::_Tree = (v = get(tree, key, nothing); v isa _Tree ? v : _Tree())

# ── Recording and validating ─────────────────────────────────────────────────────────────────

function _record!(entries::Vector{SettingSource}, node::_Node, @nospecialize(v), path::String)
    if v isa _Tree && node.kind === _BLOCK
        for i in eachindex(node.names)
            name = node.names[i]
            haskey(v, name) && _record!(entries, node.nodes[i], v[name], _join(path, name))
        end
    elseif v isa _Tree && node.kind === _MAP
        for key in sort!(collect(keys(v)))
            _record!(entries, node.nodes[1], v[key], _join(path, key))
        end
    else
        secret = _is_secret(node) || (node.kind === _LIST && _is_secret(node.nodes[1]))
        push!(entries, SettingSource(path, v isa _FromVariable ? v.name : "", secret))
    end
    return nothing
end

# `Nitro.validate` on every struct of the final value, the inner ones first.
@generated function _validate!(problems::Vector{String}, x::T, path::String, entries::Vector{SettingSource}) where {T}
    kind = _kind_of(T)
    kind === _LEAF && return nothing
    kind === _MAP && return quote
        for (k, v) in x
            _validate!(problems, v, _join(path, string(k)), entries)
        end
    end
    kind === _LIST && return quote
        for (i, v) in enumerate(x)
            _validate!(problems, v, "$path[$i]", entries)
        end
    end
    inner = (:(_validate!(problems, getfield(x, $(QuoteNode(n))), _join(path, $(String(n))), entries)) for n in _fields(T))
    return quote
        _is_buildable(T) || return nothing
        $(inner...)
        _ask_validate!(problems, x, path, entries)
        return nothing
    end
end

function _ask_validate!(problems::Vector{String}, x, path::String, entries::Vector{SettingSource})
    threw = ""
    answer = try
        said = validate(x)
        said === true ? true : said === false ? false : nothing
    catch e
        e isa InterruptException && rethrow()
        threw = String(nameof(typeof(e)))
        nothing
    end
    answer === true || push!(problems, _not_valid(answer, threw, _requirement(x), path, entries))
    return nothing
end

function _not_valid(answer::Union{Nothing, Bool}, threw::String, requirement::String, path::String,
                    entries::Vector{SettingSource})::String
    subject = isempty(path) ? "the settings are" : "`$path` is"
    if answer === nothing
        what = isempty(threw) ? "did not return true or false" : "threw $threw (the message is withheld)"
        return string(subject, " not validated: `Nitro.validate` ", what)
    end
    from = String["`$(e.path)` comes from the variable $(e.variable)" for e in entries
                  if !isempty(e.variable) && (isempty(path) || startswith(e.path, path * "."))]
    return string(subject, " refused by `Nitro.validate`", requirement, isempty(from) ? "" : " (" * join(from, ", ") * ")")
end

# Each of these calls itself for a type inside the one it was given, and that ends with the type. Inference
# does not know it, and would widen the inner call, which a trimmed image cannot then resolve.
for f in (_value!, _block!, _map!, _list!, _take!, _need!, _overlay!, _build, _fill, _parse, _validate!),
    m in methods(f, @__MODULE__)
    m.recursion_relation = Returns(true)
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
