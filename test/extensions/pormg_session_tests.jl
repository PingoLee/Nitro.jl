@testitem "PormG session store" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Dates
using JSON
using TimeZones
using HTTP
using Nitro

# These tests exercise the real `NitroPormGExt.PormGSessionStore`. The mock below replaces
# only the database layer; every store method comes from `ext/NitroPormGExt.jl`.
#
# This file used to define a local `TestPormGSessionStore` REPLICA of the store and test that
# instead, which is why `cleanup_expired_sessions!` shipped with zero coverage and the replica
# drifted from the shipped code on four axes at once (#180): the filter operator, the row key
# style, the error handling, and the datetime parsing. A replica cannot catch a defect in the
# thing it is a replica of -- it can only agree with itself.

using Nitro.Types: AbstractSessionStore, SessionPayload, get_session, set_session!,
                   update_session!, rotate_session!, delete_session!, cleanup_expired_sessions!, is_expired,
                   missing_session_methods, session_store_full

# ── Mock PormG row ───────────────────────────────────────────────────────
#
# PormG hands back a `PormGRow`, not a `Dict`: its storage is `Dict{Symbol,Any}` and it accepts
# `row[:col]`, `row["col"]` and `row.col` alike. `PormGSessionStore` indexes with SYMBOLS
# (`result[:expires_at]`, `ext/NitroPormGExt.jl`), so the string-keyed `Dict` rows this file used
# to hand it could never have driven the shipped store at all. Both INDEXING forms are modelled so
# the mock does not quietly pin one of them; dot access is not, because nothing in the ext uses it
# and a `getproperty` overload here would have to tiptoe around this struct's own field.
struct MockRow
    _data::Dict{Symbol,Any}
end

Base.getindex(r::MockRow, k::Symbol) = getfield(r, :_data)[k]
Base.getindex(r::MockRow, k::String) = getfield(r, :_data)[Symbol(k)]
Base.haskey(r::MockRow, k::Symbol) = haskey(getfield(r, :_data), k)
Base.haskey(r::MockRow, k::String) = haskey(getfield(r, :_data), Symbol(k))
Base.get(r::MockRow, k::Symbol, default) = get(getfield(r, :_data), k, default)
Base.get(r::MockRow, k::String, default) = get(getfield(r, :_data), Symbol(k), default)

# ── Mock PormG query layer ───────────────────────────────────────────────

# Operator names PormG knows (`PormGsuffix`). Spelling one of these WITHOUT the `@` is the
# specific drift #180 is about, so the mock names it rather than lumping it in with any other
# unmodelled key.
const PORMG_OPERATOR_NAMES = Set([
    "gte", "gt", "lte", "lt", "ne", "isnull", "in", "nin",
    "contains", "icontains", "startswith", "endswith", "range",
])

# Every filter key the mock knows how to evaluate. Anything else is a query the mock is not
# actually exercising, and must say so.
const MODELLED_FILTER_KEYS = Set(["session_key", "expires_at__@lte", "expires_at__@gt"])

function _reject_filter_key(k::String)
    parts = split(k, "__")
    suffix = String(parts[end])
    if length(parts) > 1 && !startswith(suffix, "@") && suffix in PORMG_OPERATOR_NAMES
        error("MockSessionQuerySet: filter key '$k' is missing PormG's `@` operator prefix. " *
              "Real PormG throws `FilterError` here (\"requires '@' prefix\"), and " *
              "`cleanup_expired_sessions!` wraps its query in a try/catch that WARNS AND " *
              "SWALLOWS -- so against a real database this spelling makes the prune silently " *
              "never run. Use '$(join(parts[1:end-1], "__"))__@$(suffix)'.")
    end
    error("MockSessionQuerySet: unmodelled filter key '$k' -- teach the mock about it, or the " *
          "query under test is not actually being exercised.")
end

# One database: the state every queryset the owning model mints SHARES, plus the lock that makes
# sharing safe. Same shape, same reasoning and the same statement-level granularity as
# `MockDB` in `pormg_worker_tests.jl` -- read the comment there, it is the canonical one.
#
# PROPHYLACTIC HERE, and worth being honest about: this file contains no `Threads.@spawn`, no
# `@async` and no `timedwait`, so `PormGSessionStore` is only ever driven from the test task and
# the race #226 is about cannot fire. The lock is here so the invariant "the mock serializes,
# because the database it stands in for does" holds for BOTH mocks -- this one is where the
# worker mock was ported from, and the next concurrent session test would otherwise reintroduce
# a bug that has already been fixed once.
struct SessionMockDB
    # One table PER CONNECTION, not one table. A single-table mock cannot express #199 at all --
    # "created the table on `sessions`, then read and wrote every row on `db`" is not a statement
    # about anything unless there are two tables to tell apart, so no assertion written against
    # such a mock could have failed on the shipped code.
    tables::Dict{String, Dict{String, Dict{Symbol,Any}}}   # db key -> session_key -> row
    seen::Vector{Dict{String,Any}}
    lock::ReentrantLock
    # Test-only interleaving points, run OUTSIDE the lock the way another connection's
    # statement would land between two of ours. `:after_first` runs after every `.first()` --
    # which is how a concurrent logout is placed between `rotate_session!`'s read and its
    # guarded DELETE (#361, #362).
    hooks::Dict{Symbol,Any}
end

SessionMockDB(db_keys::String...) = SessionMockDB(
    Dict{String, Dict{String, Dict{Symbol,Any}}}(
        k => Dict{String, Dict{Symbol,Any}}() for k in (isempty(db_keys) ? ("db",) : db_keys)),
    Dict{String,Any}[],
    ReentrantLock(),
    Dict{Symbol,Any}())

mutable struct MockQuerySet
    mdb::SessionMockDB
    db_key::Union{Nothing,String}                          # `nothing` until `.db(key)` runs
    # Per-queryset: `model.objects` mints a fresh one per access, so a chain is confined to the
    # task that built it.
    filters::Dict{String, Any}
end

_mock_lock(qs::MockQuerySet) = getfield(qs, :mdb).lock

# The connection this query runs on. `nothing` means the store reached `m.objects` directly
# instead of routing through `_session_objects(store)`.
#
# Erroring here is STRICTER than PormG today, deliberately. PormG resolves a query's connection
# as `q.connect_key !== nothing ? q.connect_key : q.model.connect_key` and, when both are
# `nothing`, uses the sole loaded connection or throws `InvalidConfigurationError`
# (`PormG/src/querybuilder/build_helpers.jl`). When #199 was written the ext's session model was
# never bound, so that throw was the faithful model: with a `db` and a `sessions` connection both
# loaded, every unrouted session query threw -- into `Base.get`'s and
# `cleanup_expired_sessions!`'s catch blocks, which swallow, and out of
# `set_session!`/`delete_session!`, which rethrow. Since #202 a model the STORE builds is bound
# to `store.db_key` (`_bind_model!`), so real PormG would route an unrouted query there. A
# `model=` the caller supplies need not be bound, though, and that is the case this mock keeps
# refusing. The source guard "every `.objects` in the extension is routed through `.db(`" below
# pins the same rule against the ext itself (#532).
function _selected_table(qs::MockQuerySet)
    key = getfield(qs, :db_key)
    key === nothing && error("MockSessionQuerySet: query ran without selecting a connection -- " *
        "every session query must go through `_session_objects(store)` (`.db(store.db_key)`), " *
        "not `m.objects` directly. See #199.")
    tables = getfield(qs, :mdb).tables
    haskey(tables, key) || error("MockSessionQuerySet: no table registered for db key '$key' -- " *
        "PormG throws `InvalidConfigurationError` for a key that was never loaded. Build the " *
        "model as `MockModel(\"$key\")` if the test means to use that connection.")
    return tables[key]
end

# The keys of every row the accumulated filter selects. Recording the filter here rather than in
# `filter` is deliberate: this is the filter a query actually RAN with, which is what a test
# wants to assert about.
# MUST be called with the database lock held: it reads the shared table and appends to the
# shared `seen` vector. Appends exactly once per call whose filter keys validate (none when one
# is refused), and every terminal op calls it exactly once -- `_filters_seen` carries exact-count
# assertions.
function _matching_keys_locked(qs::MockQuerySet)
    filters = getfield(qs, :filters)

    # Validate EVERY key BEFORE looking at any row. Checking inside the row loop -- which is
    # where this started -- makes the guard vanish on an empty table, and an empty table is
    # precisely the state a prune runs against once it has worked. It also lets an earlier
    # non-matching key `break` out before an unmodelled one is ever reached.
    for k in keys(filters)
        k in MODELLED_FILTER_KEYS || _reject_filter_key(k)
    end

    # Recorded AFTER validation, so `_filters_seen` holds only filters a query could actually
    # run with -- otherwise an assertion written against it alone could be satisfied by a query
    # that threw. The worker mock's `_filtered_rows_locked` records at the same point (#248).
    # Still BEFORE the connection is resolved, as there: an unrouted query records its filter
    # and then throws, which the prune-routing testset below accounts for.
    push!(getfield(qs, :mdb).seen, copy(filters))

    # AFTER the filter-key check: a misspelled filter is the more specific diagnosis, and the two
    # `@test_throws` in "the mock refuses a filter it does not model" drive `m.objects` directly.
    table = _selected_table(qs)

    matched = String[]
    for (key, row) in table
        ok = true
        for (k, v) in filters
            if k == "session_key"
                ok = row[:session_key] == v
            elseif k == "expires_at__@gt"
                # `update_session!`'s liveness condition (#318): the strict complement of the
                # `__@lte` below, so the boundary instant is expired on both sides.
                ok = row[:expires_at] > v
            else  # "expires_at__@lte"
                # PormG's `lte` is `<=`, matching `is_expired`'s inclusive boundary
                # (`src/types.jl`). Comparing instants here rather than PormG's canonical
                # UTC strings is equivalent for `<=` and keeps the mock readable.
                #
                # This also assumes the naive `DateTime` the prune passes as a filter VALUE
                # means UTC. Checked, not assumed: PormG runs a filter value through the
                # field's formatter, and `DateTimeField`'s is `format_timezone_sql`, whose
                # `::DateTime` method comments "a naive DateTime is interpreted as UTC
                # (matches Django USE_TZ default)" before canonicalising. Were it server-local
                # instead, the prune window would be off by the host's UTC offset and no
                # assertion in this file could see it.
                ok = row[:expires_at] <= v
            end
            ok || break
        end
        ok && push!(matched, key)
    end
    return matched
end

# A stored row as PormG would hand it back. `copy` so a read cannot mutate the table, and
# `expires_at` as a UTC `ZonedDateTime` because PormG canonicalises a `DateTimeField` to UTC on
# write and re-parses it on read -- on BOTH backends, not as the naive `DateTime` that went in.
# Handing back the stored value verbatim would leave `_parse_db_datetime`'s production branch
# untouched by every test that reads a session.
_as_db_row(row::Dict{Symbol,Any}) = MockRow(merge(row, Dict{Symbol,Any}(
    :expires_at => ZonedDateTime(row[:expires_at], tz"UTC"),
    :created_at => ZonedDateTime(row[:created_at], tz"UTC"),
)))

# The mock's VALUE refusals are PormG's own (#791): every column a `create`, `update_or_create` or
# `update` writes goes through `PormG.validate_value` (PingoLee/PormG.jl#1239), the write path's
# per-field checks, against the real `nitro_session` model -- an unknown column, NULL in a NOT NULL
# one, a wrong type, a key over `max_length`, a NUL in text. `MOCK_VALUE_MODEL` is bound to an
# offline key below. The query-SHAPE refusals (no connection, an unmodelled filter, an unfiltered
# update...) are the mock's own: `validate_value` checks values, not queries. One gap, where the
# mock is laxer than PormG: `validate_value` applies `create`'s rules, which allow the primary key,
# so the mock's `update` accepts a primary-key write a real `update` refuses.
function _mock_validate_values(pairs)
    for (k, v) in pairs
        PormG.validate_value(MOCK_VALUE_MODEL, k, v)
    end
end

function Base.getproperty(qs::MockQuerySet, name::Symbol)
    if name === :filter
        return function(pairs::Pair{String,<:Any}...)
            # ACCUMULATE onto this object and return it, exactly as PormG's `_filter!` does.
            # Returning a fresh queryset with a copied filter dict -- which this mock used to
            # do -- makes `base.filter(A)` and `base.filter(B)` independent, where real PormG
            # ANDs the second onto the first.
            filters = getfield(qs, :filters)
            for (k, v) in pairs
                filters[k] = v
            end
            return qs
        end
    elseif name === :db
        return function(db_key::String)
            # PormG's `_db!` assigns `q.connect_key` and returns the SAME object -- the
            # mutate-and-return-self shape `filter` above uses, not a fresh queryset.
            setfield!(qs, :db_key, db_key)
            return qs
        end
    elseif name === :first
        return function()
            # `:before_first` runs before every `.first()`, and may throw: a failed connection,
            # its own event before the read (#791's retry tests).
            before = get(getfield(qs, :mdb).hooks, :before_first, nothing)
            before === nothing || before()
            row = lock(_mock_lock(qs)) do
                matched = _matching_keys_locked(qs)
                isempty(matched) ? nothing : _as_db_row(_selected_table(qs)[first(matched)])
            end
            hook = get(getfield(qs, :mdb).hooks, :after_first, nothing)
            hook === nothing || hook()
            return row
        end
    elseif name === :create
        return function(pairs::Pair{String,<:Any}...)
            _mock_validate_values(pairs)
            row = Dict{Symbol,Any}()
            for (k, v) in pairs
                row[Symbol(k)] = v
            end
            return lock(_mock_lock(qs)) do
                _selected_table(qs)[row[:session_key]] = row
                # PormG's `.create` returns a fully-populated row that reads back canonicalised
                # like any other, so go through the same conversion rather than aliasing what
                # was stored. `_as_db_row` merges into a new Dict, so it is already a snapshot.
                _as_db_row(row)
            end
        end
    elseif name === :update_or_create
        # PormG's `update_or_create(lookup...; defaults)`: ONE statement that inserts the lookup
        # plus the defaults, or sets the defaults on the row the lookup matches, and reports which
        # (`(row, created)`). One lock hold, because on a real database it is one `INSERT … ON
        # CONFLICT DO UPDATE` (or one `BEGIN IMMEDIATE` transaction on SQLite). No `:after_first`
        # hook: it reads nothing a concurrent statement could land between (#567).
        upsert_fn = function(lookup::Pair{String,<:Any}...; defaults)
            isempty(defaults) && error("MockSessionQuerySet: update_or_create() needs defaults, as PormG does.")
            _mock_validate_values(lookup)
            _mock_validate_values(defaults)
            return lock(_mock_lock(qs)) do
                table = _selected_table(qs)
                key = Dict{Symbol,Any}(Symbol(k) => v for (k, v) in lookup)[:session_key]
                created = !haskey(table, key)
                row = created ? Dict{Symbol,Any}(Symbol(k) => v for (k, v) in lookup) : table[key]
                for (k, v) in defaults
                    row[Symbol(k)] = v
                end
                table[key] = row
                (_as_db_row(row), created)
            end
        end
        return upsert_fn
    elseif name === :update
        return function(pairs::Pair{String,<:Any}...)
            # PormG refuses an unfiltered update outright (`UnsafeMutationError`), and returns
            # the affected-row count rather than `nothing`.
            isempty(getfield(qs, :filters)) &&
                error("MockSessionQuerySet: update() requires a filter -- refusing to update " *
                      "every row, as PormG does.")
            _mock_validate_values(pairs)
            # The compare and the set in ONE lock hold -- that is what an UPDATE ... WHERE is.
            return lock(_mock_lock(qs)) do
                table = _selected_table(qs)
                touched = 0
                for key in _matching_keys_locked(qs)
                    for (k, v) in pairs
                        table[key][Symbol(k)] = v
                    end
                    touched += 1
                end
                touched
            end
        end
    elseif name === :delete
        # Bound to a local instead of returned directly: Julia 1.13's parser drops the
        # parameter block of a keyword-only `return function(; kw=default)` written inside
        # a `function ... end` body, lowering it to `function kw = default` and erroring
        # with `invalid assignment location`. 1.12 parses it fine. `f = function(; …)` then
        # `return f` parses correctly on both.
        delete_fn = function(; allow_delete_all::Bool=false)
            # PormG's real guard: an unfiltered delete throws unless opted into explicitly.
            (!allow_delete_all && isempty(getfield(qs, :filters))) &&
                error("MockSessionQuerySet: delete() must have a filter -- pass " *
                      "allow_delete_all = true to delete every row, as PormG requires.")
            return lock(_mock_lock(qs)) do
                matched = _matching_keys_locked(qs)
                table = _selected_table(qs)
                for key in matched
                    delete!(table, key)
                end
                # PormG returns `(total, per-table breakdown)`. The mock used to return
                # `nothing`, so a store that started reading the count would have been testing
                # a fiction.
                (length(matched), Dict{String,Integer}("nitro_session" => length(matched)))
            end
        end
        return delete_fn
    elseif name === :count
        # PormG's `count()` is `COUNT(*)` over the filtered rows (`object_manager.jl`); the store's
        # `max_sessions` bound reads it unfiltered, at construction and on every prune (#440).
        return function()
            return lock(_mock_lock(qs)) do
                length(_matching_keys_locked(qs))
            end
        end
    else
        return getfield(qs, name)
    end
end

struct MockModel
    mdb::SessionMockDB
end

# Every connection this model may be queried on. A test that exercises routing names both
# (`MockModel("db", "sessions")`); the no-argument form is the single connection every test that
# does not care about routing uses.
MockModel(db_keys::String...) = MockModel(SessionMockDB(db_keys...))

function Base.getproperty(m::MockModel, name::Symbol)
    if name === :objects
        # No connection selected yet -- exactly what PormG's `model.objects` hands back.
        # `.db(key)` is what picks one.
        return MockQuerySet(getfield(m, :mdb), nothing, Dict{String,Any}())
    elseif name === :_table
        # The DEFAULT connection's table: what every assertion that does not care about routing
        # means, kept as an alias rather than rewritten at twenty-odd call sites. A test that DOES
        # care names its connection (`m._tables["sessions"]`) -- and the routing testsets below
        # assert `_table` stays EMPTY for a store configured elsewhere, which makes this alias an
        # assertion asset rather than a way to read the wrong table by accident.
        return getfield(m, :mdb).tables["db"]
    elseif name === :_tables
        return getfield(m, :mdb).tables
    elseif name === :_filters_seen
        return getfield(m, :mdb).seen
    else
        return getfield(m, name)
    end
end

# A model whose every query throws, for the error paths. `Base.get` and
# `cleanup_expired_sessions!` swallow; `set_session!` and `delete_session!` rethrow.
struct FailingMockModel end

function Base.getproperty(m::FailingMockModel, name::Symbol)
    if name === :objects
        return m
    elseif name === :db
        # Selecting a connection SUCCEEDS; it is the QUERY that fails. Without this branch the
        # throw would come out of `.db(...)` itself, so the four assertions below would stay green
        # even if every query under them were deleted.
        return (_db_key::String) -> m
    end
    return function(args...; kwargs...)
        error("mock persistence failure")
    end
end

# The same shape, throwing a chosen exception -- for the #254 rethrow of the query catch.
struct ThrowingMockModel
    exc::Exception
end

function Base.getproperty(m::ThrowingMockModel, name::Symbol)
    name === :objects && return m
    name === :db && return (_db_key::String) -> m
    return (args...; kwargs...) -> throw(getfield(m, :exc))
end

# A stored `session_data` whose bytes cannot even be read: the synthetic stand-in for an overflow
# or OOM raised while decoding, which cannot safely be produced for real in-process (#254, #301).
# The depth scan reads code units first, so this throws where a real overflow would have.
struct ExplodingText <: AbstractString
    exc::Exception
end
Base.ncodeunits(::ExplodingText) = 2
Base.codeunit(::ExplodingText) = UInt8
Base.codeunit(t::ExplodingText, ::Int) = throw(t.exc)
Base.isvalid(::ExplodingText, ::Int) = true
Base.iterate(t::ExplodingText, ::Int = 1) = throw(t.exc)

# ── Load the SHIPPED store from the extension ────────────────────────────

function _load_pormg_session_store_type()
    try
        @eval using PormG
    catch
        return nothing
    end

    ext = Base.get_extension(Nitro, :NitroPormGExt)
    return isnothing(ext) ? nothing : getproperty(ext, :PormGSessionStore)
end

const RealPormGSessionStore = _load_pormg_session_store_type()

# FAIL, do not skip (#128). `PormG` is a declared `[targets].test` dependency, so it is present
# under every supported way of invoking this suite. Its absence is an environment bug, not a
# configuration this file should accommodate -- and a `@test_skip` here would report as one
# `Broken` line with the run still exiting 0, silently voiding every assertion below. See the
# bootstrap guard in `test/runtests.jl` and `SKIPS_OK` in `test/harness_manifest.jl`.
if RealPormGSessionStore === nothing
    error("PormG is not available, so NitroPormGExt.PormGSessionStore cannot be loaded. " *
          "PormG is a declared `[targets].test` dependency: this is a broken test " *
          "environment, not a valid configuration, and failing here is deliberate (#128). " *
          "Run `bash scripts/worktree_setup.sh` in a worktree, unset a stale " *
          "`NITRO_TEST_REDISPATCH`, or re-provision with `Pkg.test()`.")
end

const PormGExt = Base.get_extension(Nitro, :NitroPormGExt)

# The model the mock's values are validated against (`_mock_validate_values`, #791), bound to an
# offline key for the whole item and removed at its end. Its own key, never "db": the item's
# other fixtures register and remove "db" around single assertions. Held for the whole item
# because `validate_value` reads the key's settings on every call, and not in a `finally` because
# the item defines `const`s and types at top level, which a `try` block refuses. An error that
# escapes a `@testset` therefore leaks it; the key is offline, so a later query that fell back to
# it fails loudly rather than reaching a database.
const MOCK_VALUE_KEY = "nitro-791-mock-values-session"
haskey(PormG.config, MOCK_VALUE_KEY) &&
    error("test-only PormG connection key is already registered: $MOCK_VALUE_KEY")
PormG.Configuration.register_offline(MOCK_VALUE_KEY)
const MOCK_VALUE_MODEL = PormGExt.session_model(MOCK_VALUE_KEY)

# `_bind_model!` goes through `PormG.Models.bind!`, which refuses a key no configuration is loaded
# under (#791). A test that only BUILDS a model or store registers the key offline for the build:
# SQL renders, nothing connects, and the binding outlives the entry. A key something else already
# loaded is left alone, and only the keys registered here are removed -- `PormG.config` is global,
# and a leaked entry would become PormG's sole-connection fallback for every later item.
function with_offline_keys(f, keys::String...)
    added = String[]
    try
        for k in keys
            haskey(PormG.config, k) && continue
            PormG.Configuration.register_offline(k; adapter = :sqlite)
            push!(added, k)
        end
        return f()
    finally
        foreach(PormG.Configuration.unregister_connection, added)
    end
end

# -- A stand-in PormG connection, for the paths that must not touch a database ----
#
# `PormG.connection(key=k)` is just `config[k].connections` (`PormG/src/Configuration.jl`), and
# `Settings.connections` takes any pool, so a real `Settings` around a fake pool, registered under a
# test-only key, stands in for a connection where nothing should reach a driver: a factory call
# refused before its bootstrap, and the transaction-scope guard. Since PormG #1622 `config` holds
# `Configuration.Settings` only, so a settings type of the test's own no longer fits in it. The
# bootstrap itself runs on a real SQLite file (#791): `ensure_table!` opens its own transaction and
# reads the live schema, which this pool cannot answer.
#
# `FakeSessionPool <: PormG.PormGSQLite` so PormG's dispatch treats it as a SQLite pool. Only
# `fetch` is overridden, and on our own concrete type, so it is more specific than PormG's
# method rather than piracy; it records every statement, which is how a test asserts none ran.
struct FakeSessionPool <: PormG.PormGSQLite
    sql::Vector{String}
end

# `db_def_folder = key`: the default folder is "db" for every key, and the test keys stay distinct.
fake_session_settings(conn::FakeSessionPool, key::String) =
    PormG.Configuration.Settings(connections = conn, db_def_folder = key)

PormG.ConnectionPool.fetch(c::FakeSessionPool, sql::String; kwargs...) =
    (push!(c.sql, sql); nothing)

# Seed a row directly, the way a prior process would have left one behind. `expires_at` and
# `created_at` are naive UTC `DateTime`s, which is what `set_session!` writes.
function _seed_row!(model::MockModel, key::String, data::Dict{String,Any}, expires_at::DateTime;
                    db_key::String="db", created_at::DateTime=Dates.now(Dates.UTC))
    model._tables[db_key][key] = Dict{Symbol,Any}(
        :session_key  => key,
        :session_data => JSON.json(data),
        :expires_at   => expires_at,
        :created_at   => created_at,
    )
    return nothing
end

@testset "PormGSessionStore interface" begin
    store = RealPormGSessionStore(model=MockModel())

    # The conformance check used to live in `pormg_worker_tests.jl`, because that was the only
    # file where the extension was actually loaded. It belongs here now. (`store isa
    # AbstractSessionStore` is not asserted beside it: `missing_session_methods` is typed
    # `::Type{<:AbstractSessionStore}`, so it could not dispatch if that were false.)
    @test isempty(missing_session_methods(RealPormGSessionStore))

    # The default connection key, mirroring `pormg_worker_tests.jl`'s `@test store.db_key == "db"`.
    # On its own this proves only that the field exists -- the routing testsets below are what
    # prove it is USED.
    @test store.db_key == "db"

    @testset "create and read" begin
        set_session!(store, "sess-1", Dict{String,Any}("user_id" => 1); ttl=3600)
        @test store.model._table["sess-1"][:expires_at] isa DateTime
        @test get_session(store, "sess-1") == Dict{String,Any}("user_id" => 1)
    end

    @testset "expires_at is one UTC clock read plus the ttl" begin
        # `isa DateTime` above says nothing about the VALUE. Without this, an ext that ignored
        # `ttl` and hardcoded an hour -- pinning every session regardless of what
        # `SessionMiddleware` was configured with -- ships green, and so does one that read the
        # system-local clock instead of UTC (invisible on a UTC CI runner, visible only to
        # deployments running behind UTC).
        s = RealPormGSessionStore(model=MockModel())
        before = Dates.now(Dates.UTC)
        set_session!(s, "ttl-check", Dict{String,Any}(); ttl=90)
        after = Dates.now(Dates.UTC)

        written = s.model._table["ttl-check"][:expires_at]
        @test before + Dates.Second(90) <= written <= after + Dates.Second(90)
    end

    @testset "overwrite" begin
        set_session!(store, "sess-1", Dict{String,Any}("user_id" => 99); ttl=3600)
        @test length(store.model._table) == 1          # updated in place, not duplicated
        @test get_session(store, "sess-1") == Dict{String,Any}("user_id" => 99)
    end

    @testset "a write is one upsert, never a probe read first (#567)" begin
        # The id is almost always fresh, so a SELECT before the write found nothing nearly every
        # time and cost a round trip per new session. Counted through the `.first()` hook, which
        # every read of a row passes.
        m = MockModel()
        s = RealPormGSessionStore(model=m)
        reads = Ref(0)
        getfield(m, :mdb).hooks[:after_first] = () -> (reads[] += 1)
        try
            set_session!(s, "fresh", Dict{String,Any}("v" => 1); ttl=60)
            set_session!(s, "fresh", Dict{String,Any}("v" => 2); ttl=60)   # and an overwrite
        finally
            delete!(getfield(m, :mdb).hooks, :after_first)
        end
        @test reads[] == 0
        @test length(m._table) == 1
        @test get_session(s, "fresh") == Dict{String,Any}("v" => 2)
    end

    @testset "delete" begin
        delete_session!(store, "sess-1")
        @test !haskey(store.model._table, "sess-1")
        @test get_session(store, "sess-1") === nothing
    end

    # #318: `set_session!` re-creates a missing row, so the middleware's write-back of a session a
    # concurrent logout deleted brought it back. `update_session!` must be ONE conditional UPDATE.
    @testset "update_session! updates a live row and never creates one (#318)" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m)

        # Absent -- the logout already deleted it. No row appears.
        @test update_session!(s, "gone", Dict{String,Any}("user_id" => 42); ttl=3600) === false
        @test !haskey(m._table, "gone")

        # Expired -- matched by nothing, and left exactly as it was for the prune.
        stale_expiry = Dates.now(Dates.UTC) - Dates.Second(5)
        _seed_row!(m, "stale", Dict{String,Any}("user_id" => 1), stale_expiry)
        @test update_session!(s, "stale", Dict{String,Any}("user_id" => 2); ttl=3600) === false
        @test m._table["stale"][:expires_at] == stale_expiry
        @test JSON.parse(m._table["stale"][:session_data])["user_id"] == 1

        # Live -- overwritten in place, expiry moved to `ttl` from now.
        set_session!(s, "live", Dict{String,Any}("v" => 1); ttl=10)
        before = Dates.now(Dates.UTC)
        queries_before = length(m._filters_seen)
        @test update_session!(s, "live", Dict{String,Any}("v" => 2); ttl=90) === true
        after = Dates.now(Dates.UTC)

        # The liveness condition is in the SAME query as the write -- exactly one query, carrying
        # both keys -- not a read first and a write after, which would re-open the race.
        @test length(m._filters_seen) == queries_before + 1
        update_filters = m._filters_seen[end]
        @test update_filters["session_key"] == "live"
        @test haskey(update_filters, "expires_at__@gt")

        @test get_session(s, "live") == Dict{String,Any}("v" => 2)
        @test before + Dates.Second(90) <= m._table["live"][:expires_at] <= after + Dates.Second(90)
    end

    # #361: `regenerate_session!` copied a session a concurrent logout had deleted into a fresh id.
    # PormG refuses a primary key in `update()`'s SET, so the move is a guarded DELETE whose row
    # count decides, then an INSERT -- and the INSERT happens only when that DELETE removed a row.
    @testset "rotate_session! moves a live row and never creates one (#361)" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m)

        # Absent -- the logout already deleted it. Nothing moves, and no new row appears.
        @test rotate_session!(s, "gone", "fresh", Dict{String,Any}("user_id" => 42); ttl=3600) === false
        @test isempty(m._table)

        # Expired -- matched by nothing, and left exactly as it was for the prune.
        stale_expiry = Dates.now(Dates.UTC) - Dates.Second(5)
        _seed_row!(m, "stale", Dict{String,Any}("user_id" => 1), stale_expiry)
        @test rotate_session!(s, "stale", "fresh", Dict{String,Any}("user_id" => 1); ttl=3600) === false
        @test !haskey(m._table, "fresh")
        @test m._table["stale"][:expires_at] == stale_expiry

        # Live -- moved: the old key is gone, the new one holds the data under a fresh expiry.
        set_session!(s, "live", Dict{String,Any}("v" => 1); ttl=10)
        queries_before = length(m._filters_seen)
        before = Dates.now(Dates.UTC)
        @test rotate_session!(s, "live", "moved", Dict{String,Any}("v" => 2); ttl=90) === true
        after = Dates.now(Dates.UTC)

        # Two queries: the read of the row's `created_at` (#362), then the guarded DELETE. The
        # liveness condition is in the DELETE's own WHERE, the query whose count decides.
        # (Checked before the reads below, which record filters of their own.)
        @test length(m._filters_seen) == queries_before + 2
        delete_filters = m._filters_seen[end]
        @test delete_filters["session_key"] == "live"
        @test haskey(delete_filters, "expires_at__@gt")

        @test !haskey(m._table, "live")
        @test get_session(s, "moved") == Dict{String,Any}("v" => 2)
        @test before + Dates.Second(90) <= m._table["moved"][:expires_at] <= after + Dates.Second(90)
    end

    # The window the DELETE's row count exists for: the row is live when rotate reads its
    # `created_at`, and a concurrent logout deletes it before rotate's DELETE runs.
    @testset "a logout between rotate's read and its DELETE moves nothing (#361, #362)" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m)
        set_session!(s, "S", Dict{String,Any}("user_id" => 42); ttl=3600)
        getfield(m, :mdb).hooks[:after_first] = () -> delete!(m._table, "S")
        try
            @test rotate_session!(s, "S", "fresh", Dict{String,Any}("user_id" => 42); ttl=3600) === false
        finally
            delete!(getfield(m, :mdb).hooks, :after_first)
        end
        @test isempty(m._table)     # `user_id = 42` was copied nowhere
    end

    # #362: `SessionMiddleware(absolute_max_age = …)` measures from `created_at`, so the store must
    # stamp it once and never move it.
    @testset "created_at is stamped on insert, kept by update, carried by rotate (#362)" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m)

        before = Dates.now(Dates.UTC)
        set_session!(s, "new", Dict{String,Any}("v" => 1); ttl=60)
        after = Dates.now(Dates.UTC)
        @test before <= m._table["new"][:created_at] <= after
        # Read back through `Base.get` as the payload's `created`: UTC-normalized and in whole
        # seconds, exactly like `expires` (`_parse_db_datetime`).
        @test Base.get(s, "new", nothing).created == floor(m._table["new"][:created_at], Dates.Second)

        born = floor(Dates.now(Dates.UTC) - Dates.Day(3), Dates.Second)
        _seed_row!(m, "old", Dict{String,Any}("v" => 1), Dates.now(Dates.UTC) + Dates.Hour(1);
                   created_at = born)
        @test update_session!(s, "old", Dict{String,Any}("v" => 2); ttl=3600)
        @test m._table["old"][:created_at] == born

        @test rotate_session!(s, "old", "renamed", Dict{String,Any}("v" => 3); ttl=3600)
        @test m._table["renamed"][:created_at] == born
        @test Base.get(s, "renamed", nothing).created == born

        # A sub-second `created_at` is carried rounded DOWN: the lifetime can only shrink.
        precise = Dates.now(Dates.UTC) - Dates.Day(1)
        _seed_row!(m, "ms", Dict{String,Any}(), Dates.now(Dates.UTC) + Dates.Hour(1); created_at = precise)
        @test rotate_session!(s, "ms", "ms2", Dict{String,Any}(); ttl=3600)
        @test m._table["ms2"][:created_at] == floor(precise, Dates.Second) <= precise

        # `set_session!` stores a FRESH session, so an overwrite restarts the clock.
        set_session!(s, "renamed", Dict{String,Any}("v" => 4); ttl=3600)
        @test m._table["renamed"][:created_at] > born
    end

    @testset "every query runs on the store's db_key, not the model's default (#199)" begin
        # The regression test for #199 proper. `pormg_nitro_session(db_key="sessions")` created
        # `nitro_session` on `sessions` and then read, wrote, deleted and pruned on whatever
        # connection the model resolved to -- because `PormGSessionStore` had nowhere to put the
        # key and all four sites called `m.objects` directly.
        m = MockModel("db", "sessions")
        store = RealPormGSessionStore(model=m, db_key="sessions")

        # CREATE -- `set_session!`'s insert branch.
        set_session!(store, "routed", Dict{String,Any}("user_id" => 7); ttl=3600)
        @test haskey(m._tables["sessions"], "routed")
        @test isempty(m._tables["db"])

        # READ -- `Base.get`. A DECOY under the SAME session key on the other connection, so a
        # store that reads from the wrong one hands back the decoy and this assertion NAMES the
        # defect instead of merely failing to find a row. It also keeps the read site covered
        # independently: a fix that routed the writes and missed `Base.get` still fails here.
        _seed_row!(m, "routed", Dict{String,Any}("user_id" => 999),
                   Dates.now(Dates.UTC) + Dates.Hour(1); db_key="db")
        @test get_session(store, "routed") == Dict{String,Any}("user_id" => 7)

        # UPDATE -- `set_session!`'s overwrite branch is a SEPARATE query site from its insert.
        set_session!(store, "routed", Dict{String,Any}("user_id" => 8); ttl=3600)
        @test JSON.parse(m._tables["sessions"]["routed"][:session_data])["user_id"] == 8
        @test JSON.parse(m._tables["db"]["routed"][:session_data])["user_id"] == 999
        @test length(m._tables["sessions"]) == 1   # updated in place, on the right connection

        # UPDATE-ONLY -- `update_session!` (#318) is a third write site.
        @test update_session!(store, "routed", Dict{String,Any}("user_id" => 9); ttl=3600)
        @test JSON.parse(m._tables["sessions"]["routed"][:session_data])["user_id"] == 9
        @test JSON.parse(m._tables["db"]["routed"][:session_data])["user_id"] == 999

        # DELETE.
        delete_session!(store, "routed")
        @test !haskey(m._tables["sessions"], "routed")
        @test haskey(m._tables["db"], "routed")    # the decoy survives: a different database

        # ROTATE -- `rotate_session!` (#361): its guarded DELETE and its INSERT, both routed. The
        # decoy under the old key must survive, and the new key must not appear beside it.
        set_session!(store, "rot-old", Dict{String,Any}("user_id" => 10); ttl=3600)
        _seed_row!(m, "rot-old", Dict{String,Any}("user_id" => 999),
                   Dates.now(Dates.UTC) + Dates.Hour(1); db_key="db")
        @test rotate_session!(store, "rot-old", "rot-new", Dict{String,Any}("user_id" => 10); ttl=3600)
        @test haskey(m._tables["sessions"], "rot-new") && !haskey(m._tables["sessions"], "rot-old")
        @test haskey(m._tables["db"], "rot-old") && !haskey(m._tables["db"], "rot-new")
    end

    @testset "an expired payload is refused on the read path" begin
        s = RealPormGSessionStore(model=MockModel())
        _seed_row!(s.model, "stale", Dict{String,Any}("temp" => true),
                   Dates.now(Dates.UTC) - Dates.Second(1))

        # The row is still there -- expiry is enforced on READ, independently of the prune.
        @test haskey(s.model._table, "stale")
        @test get_session(s, "stale") === nothing

        # ... and `Base.get` still hands back the payload, so the two layers stay distinguishable.
        payload = Base.get(s, "stale", nothing)
        @test payload isa SessionPayload
        @test is_expired(payload)
    end

    @testset "cleanup_expired_sessions! deletes the expired ROWS" begin
        s = RealPormGSessionStore(model=MockModel())

        set_session!(s, "active", Dict{String,Any}("a" => 1); ttl=3600)
        _seed_row!(s.model, "expired1", Dict{String,Any}("b" => 2),
                   Dates.now(Dates.UTC) - Dates.Second(10))
        _seed_row!(s.model, "expired2", Dict{String,Any}("c" => 3),
                   Dates.now(Dates.UTC) - Dates.Hour(2))

        @test cleanup_expired_sessions!(s) === nothing

        # Assert on the TABLE, not through `get_session`. `get_session` refuses an expired
        # payload on the read path whether or not the row was deleted, so the old assertions
        # (`@test get_session(store, "expired1") === nothing`) passed identically against a
        # prune that did nothing at all -- which is exactly what the drifted filter made it do.
        @test haskey(s.model._table, "active")
        @test !haskey(s.model._table, "expired1")
        @test !haskey(s.model._table, "expired2")
        @test length(s.model._table) == 1
    end

    @testset "cleanup_expired_sessions! sends PormG's inclusive `__@lte` operator" begin
        s = RealPormGSessionStore(model=MockModel())
        before = Dates.now(Dates.UTC)
        cleanup_expired_sessions!(s)
        after = Dates.now(Dates.UTC)

        @test length(s.model._filters_seen) == 1
        sent = s.model._filters_seen[1]

        # The operator name IS the boundary assertion. PormG maps `lte` to `<=`, which is the
        # inclusive comparison `is_expired` uses (`src/types.jl`); `lt` would exclude a row
        # expiring on exactly the cutoff millisecond, the drift #173 closed on the read paths.
        # Staging that millisecond against the real clock is not possible from out here -- the
        # store reads `now()` internally -- so pin the operator instead.
        @test collect(keys(sent)) == ["expires_at__@lte"]

        # One clock read, in UTC, bound as a naive `DateTime` (PormG treats that as UTC).
        # `get` rather than indexing so a wrong operator fails the assertion above and this
        # one, rather than throwing a `KeyError` out of the testset.
        cutoff = get(sent, "expires_at__@lte", nothing)
        @test cutoff isa DateTime
        @test cutoff isa DateTime && before <= cutoff <= after
    end

    @testset "cleanup_expired_sessions! prunes the store's connection only (#199)" begin
        m = MockModel("db", "sessions")
        store = RealPormGSessionStore(model=m, db_key="sessions")

        _seed_row!(m, "stale", Dict{String,Any}(), Dates.now(Dates.UTC) - Dates.Hour(1);
                   db_key="sessions")
        _seed_row!(m, "stale-elsewhere", Dict{String,Any}(), Dates.now(Dates.UTC) - Dates.Hour(1);
                   db_key="db")

        # The prune CATCHES everything and returns `nothing`, so a mock error raised inside it is
        # invisible from out here -- `=== nothing` passes either way, which is why the sibling
        # testsets above assert on the table rather than on the return. Three nets, in order of
        # what each one distinguishes:
        #   1. nothing was logged at all, i.e. the swallow never fired;
        @test_logs min_level=Base.CoreLogging.Warn cleanup_expired_sessions!(store)
        #   2. the rows on THIS connection are gone and the ones on the other are untouched;
        @test isempty(m._tables["sessions"])
        @test haskey(m._tables["db"], "stale-elsewhere")
        #   3. the filter carried the operator the sibling testset pins. NOT a proof that a query
        #      reached a table: `_matching_keys_locked` records `seen` after validating the keys
        #      but before it resolves the connection, so an unrouted prune records one entry and
        #      then throws. Nets 1 and 2 are what discriminate; this one pins the operator.
        @test length(m._filters_seen) == 1
        @test collect(keys(m._filters_seen[1])) == ["expires_at__@lte"]
    end

    @testset "JSON round-trip preserves data types" begin
        s = RealPormGSessionStore(model=MockModel())
        data = Dict{String,Any}(
            "user_id" => 42,
            "name" => "Alice",
            "roles" => Any["admin", "user"],
            "active" => true,
        )
        set_session!(s, "json-test", data; ttl=3600)
        result = get_session(s, "json-test")

        @test result["user_id"] == 42
        @test result["name"] == "Alice"
        @test result["active"] == true
        @test "admin" in result["roles"]
    end

    @testset "a session stored with a string that is not valid UTF-8 stays readable (#1165)" begin
        # A request can no longer bring one in, but a row written before that check may hold it.
        m = MockModel()
        s = RealPormGSessionStore(model=m)
        for (id, stored) in (("escape", "{\"name\":\"\\ud800\",\"user_id\":42}"), ("raw", "{\"name\":\"\xff\",\"user_id\":42}"))
            set_session!(s, id, Dict{String,Any}("user_id" => 1); ttl=3600)
            m._tables["db"][id][:session_data] = stored
            result = get_session(s, id)
            @test result !== nothing && result["user_id"] == 42
            @test result !== nothing && !isvalid(result["name"])
        end
    end

    @testset "reads swallow persistence failures, writes propagate them" begin
        failing = RealPormGSessionStore(model=FailingMockModel())

        Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
            # Writes rethrow: a caller that thinks it stored a session must not be told it did.
            @test_throws "mock persistence failure" set_session!(failing, "sess-err", Dict{String,Any}("user_id" => 1); ttl=3600)
            # Not `false`: `false` means "the session is gone", and the middleware acts on it by
            # dropping the write. A database outage is not a logout.
            @test_throws "mock persistence failure" update_session!(failing, "sess-err", Dict{String,Any}("user_id" => 1); ttl=3600)
            # Same for a rotation (#361): `false` would drop the rotation as if logged out.
            @test_throws "mock persistence failure" rotate_session!(failing, "sess-err", "sess-new", Dict{String,Any}("user_id" => 1); ttl=3600)
            @test_throws "mock persistence failure" delete_session!(failing, "sess-err")

            # Reads degrade to "no session" rather than throwing out of the request path.
            @test Base.get(failing, "sess-err", :fallback) === :fallback
            @test get_session(failing, "sess-err") === nothing

            # The prune swallows too, and MUST: it runs on the background janitor in
            # `src/middleware/session_middleware.jl`, which would otherwise take a database
            # blip as a reason to stop pruning. Nothing covered this before.
            @test cleanup_expired_sessions!(failing) === nothing
        end
    end

    @testset "a transient read failure is retried, not read as a logout (#791)" begin
        # PormG's transient class, which `with_read_retry` retries. The driver cause carries a
        # sentinel that must never reach a log line: PormG logs the error's type, SQLSTATE and
        # value-free message, never the exception (#1675), and the store adds the id nowhere.
        blip() = PormG.OperationalError("sqlite", ErrorException("leak-sentinel-cause");
                                        message = "database is locked")
        m = MockModel()
        s = RealPormGSessionStore(model = m)
        set_session!(s, "sess-blip-id", Dict{String,Any}("user_id" => 1); ttl = 3600)
        hooks = getfield(m, :mdb).hooks
        calls = Ref(0)
        logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
        try
            # One failure, then success: the visitor stays signed in. Unpatched, this read was
            # swallowed into "no session".
            hooks[:before_first] = () -> (calls[] += 1; calls[] == 1 && throw(blip()); nothing)
            Base.CoreLogging.with_logger(logger) do
                @test get_session(s, "sess-blip-id") == Dict{String,Any}("user_id" => 1)
            end
            @test calls[] == 2
            text = lock(logger.lock) do
                join((string(r.message, " ", r.kwargs) for r in logger.logs), "\n")
            end
            @test occursin("with_read_retry", text)             # the retry did log
            @test !occursin("leak-sentinel-cause", text)
            @test !occursin("sess-blip-id", text)

            # Every attempt fails: one read and two retries, then the swallow still reads it as no
            # session rather than throwing into the request.
            calls[] = 0
            hooks[:before_first] = () -> (calls[] += 1; throw(blip()))
            Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                @test get_session(s, "sess-blip-id") === nothing
            end
            @test calls[] == 1 + getproperty(PormGExt, :_READ_RETRY_ATTEMPTS)

            # Not `OperationalError`: not retried, read once, swallowed as before.
            calls[] = 0
            hooks[:before_first] = () -> (calls[] += 1; error("mock persistence failure"))
            Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                @test get_session(s, "sess-blip-id") === nothing
            end
            @test calls[] == 1

            # Inside an application's open transaction (#209) the read runs once, unretried and
            # without PormG's `TransactionError`: the application retries its block, not this
            # statement. A transient failure there still reads as no session, through the swallow.
            calls[] = 0
            hooks[:before_first] = () -> (calls[] += 1; throw(blip()))
            PormG.with_tx_context(FakeSessionPool(String[]), nothing) do
                Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                    @test get_session(s, "sess-blip-id") === nothing
                end
            end
            @test calls[] == 1
            # And a healthy read inside one simply runs.
            calls[] = 0
            hooks[:before_first] = () -> (calls[] += 1; nothing)
            PormG.with_tx_context(FakeSessionPool(String[]), nothing) do
                @test get_session(s, "sess-blip-id") == Dict{String,Any}("user_id" => 1)
            end
            @test calls[] == 1
        finally
            delete!(hooks, :before_first)
        end
    end

    @testset "an undecodable session is logged without its payload (#267)" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m)
        set_session!(s, "sess-bad-267", Dict{String,Any}("user_id" => 1); ttl=3600)
        # A JSON parse error quotes a window of text from just before the failure position.
        # Session payloads are named secrets, so the secret IS the unparseable token: the window
        # carries all of it. A few bytes further on, only a fragment is quoted and the assertion
        # below passes against the leaking code.
        m._table["sess-bad-267"][:session_data] = "{\"csrf\": tok_SECRET_267}"

        # Rendered through a real logger. `SimpleLogger` prints an `exception=` kwarg with `show`,
        # which includes the exception's message: the leak is what reaches the operator's log,
        # not what the record holds.
        io = IOBuffer()
        got = Base.CoreLogging.with_logger(Base.CoreLogging.SimpleLogger(io, Base.CoreLogging.Debug)) do
            Base.get(s, "sess-bad-267", :fallback)
        end
        logs = String(take!(io))

        @test got === :fallback
        @test occursin("failed to read session", logs)
        @test !occursin("SECRET", logs)
        # The session key is the credential itself, so it stays out of the line too.
        @test !occursin("sess-bad-267", logs)
    end

    @testset "session data is depth-bounded both ways (#344)" begin
        nested(k) = (v = Any[]; for _ in 2:k; v = Any[v]; end; v)   # `k` levels of arrays
        m = MockModel()
        s = RealPormGSessionStore(model=m)

        # `{"deep": [[…]]}`: the object is one level, so 511 arrays inside it is the bound.
        set_session!(s, "sess-deep", Dict{String,Any}("deep" => nested(511)); ttl=3600)
        @test get_session(s, "sess-deep") !== nothing

        # One level over is refused at the write, before a row exists -- not stored where every
        # later read would silently reset the session.
        @test_throws ArgumentError set_session!(s, "sess-deeper", Dict{String,Any}("deep" => nested(512)); ttl=3600)
        @test !haskey(m._table, "sess-deeper")
        # The update-only write a loaded session goes through (#318) is bounded the same way,
        # and leaves the live row as it was.
        before = m._table["sess-deep"][:session_data]
        @test_throws ArgumentError update_session!(s, "sess-deep", Dict{String,Any}("deep" => nested(512)); ttl=3600)
        @test m._table["sess-deep"][:session_data] == before
        # So is a rotation (#361), and it is refused BEFORE the old row is deleted -- a payload
        # too deep to store must not cost the visitor their session.
        @test_throws ArgumentError rotate_session!(s, "sess-deep", "sess-rotated", Dict{String,Any}("deep" => nested(512)); ttl=3600)
        @test m._table["sess-deep"][:session_data] == before
        @test !haskey(m._table, "sess-rotated")

        # A row stored over the bound before it existed reads as no session, through the same
        # payload-free warning as any other undecodable row.
        m._table["sess-deep"][:session_data] = JSON.json(Dict("deep" => nested(512)))
        io = IOBuffer()
        got = Base.CoreLogging.with_logger(Base.CoreLogging.SimpleLogger(io, Base.CoreLogging.Debug)) do
            Base.get(s, "sess-deep", :fallback)
        end
        @test got === :fallback
        @test occursin("does not decode", String(take!(io)))
    end

    @testset "the depth is decided before the payload is serialized (#367)" begin
        # `JSON.json` recurses once per level, so a payload deep enough to overflow it raised
        # `StackOverflowError` from INSIDE the serializer, before the #344 scan of its output ever
        # ran. A real overflow is not safe in-process (#254, #301), so a tripwire stands in for
        # it: the serializer raises the overflow on reaching it, 600 levels down, and the walk has
        # refused the payload at 513 without ever lowering it.
        struct SessionTripwire end
        JSON.lower(::SessionTripwire) = throw(StackOverflowError())
        deep = foldl((v, _) -> Any[v], 2:600; init=Any[SessionTripwire()])
        @test_throws StackOverflowError JSON.json(deep)     # what the write used to raise

        m = MockModel()
        s = RealPormGSessionStore(model=m)
        @test_throws ArgumentError set_session!(s, "sess-tripwire", Dict{String,Any}("deep" => deep); ttl=3600)
        @test !haskey(m._table, "sess-tripwire")

        set_session!(s, "sess-live", Dict{String,Any}("user_id" => 1); ttl=3600)
        before = m._table["sess-live"][:session_data]
        @test_throws ArgumentError update_session!(s, "sess-live", Dict{String,Any}("deep" => deep); ttl=3600)
        @test m._table["sess-live"][:session_data] == before
    end

    @testset "an unrecoverable error reading a session propagates (#254, #344)" begin
        # Read as "no session", an overflow would log the visitor out and keep serving from a
        # process that may be corrupted. Ordinary failures still read as no session -- the
        # FailingMockModel and #267 testsets above pin that half.
        for exc in (InterruptException(), StackOverflowError(), OutOfMemoryError())
            m = MockModel()
            s = RealPormGSessionStore(model=m)
            set_session!(s, "sess-boom", Dict{String,Any}("user_id" => 1); ttl=3600)
            m._table["sess-boom"][:session_data] = ExplodingText(exc)
            @test_throws typeof(exc) Base.get(s, "sess-boom", :fallback)

            throwing = RealPormGSessionStore(model=ThrowingMockModel(exc))
            @test_throws typeof(exc) Base.get(throwing, "sess-boom", :fallback)
        end
    end

    @testset "a Ctrl-C leaves every session-store call bare (#904)" begin
        # `get` read a Ctrl-C as "no session" and the prune swallowed it (#904; PormG then handed it
        # back wrapped, and since PormG 0.12, #1723, it arrives bare). Every store call rethrows it,
        # as the bare `InterruptException` the janitor and the request path match on.
        ctrl_c = InterruptException()
        s = RealPormGSessionStore(model=ThrowingMockModel(ctrl_c))
        payload = Dict{String,Any}("user_id" => 1)
        @test_throws InterruptException Base.get(s, "sess-ctrl-c", :fallback)
        @test_throws InterruptException cleanup_expired_sessions!(s)
        @test_throws InterruptException Nitro.Core.Cookies.prunesessions!(s)
        @test_throws InterruptException set_session!(s, "sess-ctrl-c", payload; ttl=3600)
        @test_throws InterruptException update_session!(s, "sess-ctrl-c", payload; ttl=3600)
        @test_throws InterruptException rotate_session!(s, "sess-ctrl-c", "sess-new", payload; ttl=3600)
        @test_throws InterruptException delete_session!(s, "sess-ctrl-c")
        # A Ctrl-C is not a store failure: none of them logs "failed to …" on the way out.
        logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
        Base.CoreLogging.with_logger(logger) do
            try
                set_session!(s, "sess-ctrl-c", payload; ttl=3600)
            catch
            end
        end
        @test isempty(logger.logs)
    end

    @testset "a Ctrl-C during the session prune stops the janitor (#904, #369)" begin
        # The janitor's per-tick catch rethrows `InterruptException` only, and its outer handler
        # stops the loop with one warning. A prune that swallowed the wrapper instead kept the
        # janitor ticking, so the Ctrl-C was a no-op. The work stops the loop itself after a few
        # calls, so the swallowing version ends too, and fails the assertions instead of hanging.
        ctrl_c = InterruptException()
        s = RealPormGSessionStore(model=ThrowingMockModel(ctrl_c))
        token = Ref(true)
        calls = Ref(0)
        work = () -> begin
            calls[] += 1
            calls[] >= 5 && (token[] = false)
            Nitro.Core.Cookies.prunesessions!(s)
        end
        logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
        result = Base.CoreLogging.with_logger(logger) do
            Nitro.Core.Middleware.JanitorMiddleware._janitor_loop(
                work, token, Dates.Millisecond(1), "SessionPruneTest", "session prune")
        end
        @test result === nothing
        @test calls[] == 1                  # stopped at the first tick, not looping on
        @test token[]                       # the interrupt ended it, not the work's own stop
        @test any(l -> occursin("an interrupt (Ctrl-C) reached the session prune task", string(l.message)),
                  logger.logs)
    end

    @testset "a failed query's warning never quotes the row (#646, #647)" begin
        # On PostgreSQL the driver's error carries the server's DETAIL line, and a constraint
        # violation's DETAIL quotes the row: the session id, which is a bearer credential, and on a
        # failing-row error the payload too. PormG keeps that text only in its error's `.cause`.
        detail = "duplicate key value violates unique constraint \"nitro_sessions_pkey\"\n" *
                 "DETAIL:  Key (session_key)=(S3NT1NEL-sid) already exists.\n" *
                 "DETAIL:  Failing row contains (S3NT1NEL-sid, {\"csrf\":\"S3NT1NEL-payload\"})."
        # Everything a log sink could render: the message, the kwargs as `show` prints them, the
        # exception as ConsoleLogger prints it, and its fields the way a structured sink walks them.
        function rendered(l)
            out = string(l.message, sprint(show, l.kwargs))
            ex = get(l.kwargs, :exception, nothing)
            ex isa Tuple && (ex = ex[1])
            ex isa Exception && (out *= sprint(showerror, ex) * sprint(dump, ex))
            return out
        end
        payload = Dict{String,Any}("csrf" => "S3NT1NEL-payload")
        calls = (
            s -> Base.get(s, "S3NT1NEL-sid", :fallback),
            s -> set_session!(s, "S3NT1NEL-sid", payload; ttl=3600),
            s -> update_session!(s, "S3NT1NEL-sid", payload; ttl=3600),
            s -> rotate_session!(s, "S3NT1NEL-old", "S3NT1NEL-sid", payload; ttl=3600),
            s -> delete_session!(s, "S3NT1NEL-sid"),
            s -> cleanup_expired_sessions!(s),
        )
        # An exception of unknown shape quoting the row, and PormG's own wrapper around one.
        wrapped = PormG.IntegrityError("postgresql", ErrorException(detail); sqlstate = "23505",
                                       constraint = "nitro_sessions_pkey", table = "nitro_sessions",
                                       message = "duplicate key value violates unique constraint")
        for exc in (ErrorException(detail), wrapped), call in calls
            s = RealPormGSessionStore(model=ThrowingMockModel(exc))
            logger = Test.TestLogger(; min_level = Base.CoreLogging.Warn)
            Base.CoreLogging.with_logger(logger) do
                try
                    call(s)
                catch
                end
            end
            record = only(logger.logs)
            @test !occursin("S3NT1NEL", rendered(record))
            if exc isa PormG.DatabaseError
                # PormG's value-free rendering is kept, so an outage can still be diagnosed.
                @test record.kwargs[:sqlstate] == "23505"
                @test occursin("nitro_sessions_pkey", rendered(record))
            else
                @test record.kwargs[:exception_type] === :ErrorException
            end
        end
    end
end

# #440: a database store had no size bound, so anonymous session writes grew the table without
# limit. `max_sessions` is opt-in; the count it compares against is never a query per request.
@testset "PormGSessionStore max_sessions bounds the table (#440)" begin
    @testset "unbounded by default, and it costs nothing" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m)
        @test s.max_sessions === nothing
        for i in 1:5
            set_session!(s, "k$i", Dict{String,Any}(); ttl=3600)
        end
        @test session_store_full(s) === false
        @test s.count[] == 0                                   # never maintained
        @test !any(isempty, m._filters_seen)                  # no unfiltered COUNT ran
    end

    @testset "full once the table holds max_sessions rows" begin
        m = MockModel()
        _seed_row!(m, "old", Dict{String,Any}(), Dates.now(Dates.UTC) + Dates.Hour(1))
        s = RealPormGSessionStore(model=m, max_sessions=3)
        @test s.count[] == 1                                   # read once at construction
        @test session_store_full(s) === false
        set_session!(s, "a", Dict{String,Any}(); ttl=3600)
        @test session_store_full(s) === false
        set_session!(s, "a", Dict{String,Any}("x" => 1); ttl=3600)   # an overwrite adds no row
        @test s.count[] == 2
        set_session!(s, "b", Dict{String,Any}(); ttl=3600)
        @test session_store_full(s) === true

        # Reading it is an atomic load, not a query.
        before = length(m._filters_seen)
        session_store_full(s)
        @test length(m._filters_seen) == before

        # A delete frees a slot; deleting a key that is not there frees none.
        delete_session!(s, "b")
        @test s.count[] == 2
        @test session_store_full(s) === false
        delete_session!(s, "missing")
        @test s.count[] == 2
    end

    @testset "rotation leaves the count unchanged" begin
        s = RealPormGSessionStore(model=MockModel(), max_sessions=10)
        set_session!(s, "r1", Dict{String,Any}(); ttl=3600)
        @test rotate_session!(s, "r1", "r2", Dict{String,Any}(); ttl=3600)
        @test s.count[] == 1
    end

    @testset "every prune re-reads the exact count" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m, max_sessions=10)
        set_session!(s, "live", Dict{String,Any}(); ttl=3600)
        _seed_row!(m, "dead", Dict{String,Any}(), Dates.now(Dates.UTC) - Dates.Minute(1))
        # Rows another process inserted, which this store's own bookkeeping never saw.
        _seed_row!(m, "other-1", Dict{String,Any}(), Dates.now(Dates.UTC) + Dates.Hour(1))
        _seed_row!(m, "other-2", Dict{String,Any}(), Dates.now(Dates.UTC) + Dates.Hour(1))
        @test s.count[] == 1
        cleanup_expired_sessions!(s)
        @test s.count[] == 3                                   # dead pruned, others counted
    end

    @testset "a non-positive bound is refused before the database is touched" begin
        @test_throws ArgumentError RealPormGSessionStore(model=MockModel(), max_sessions=0)
        @test_throws ArgumentError RealPormGSessionStore(model=MockModel(), max_sessions=-1)
        key = "nitro-test-session-cap"
        haskey(PormG.config, key) && error("test-only PormG connection key is already registered: $key")
        conn = FakeSessionPool(String[])
        PormG.config[key] = fake_session_settings(conn, key)
        try
            @test_throws ArgumentError pormg_nitro_session(db_key=key, max_sessions=0)
            @test isempty(conn.sql)
        finally
            delete!(PormG.config, key)
        end
    end

    @testset "an unconfirmed session confirms through the store's whole-second read" begin
        # `Base.get` truncates both instants to whole seconds (`_parse_db_datetime`). They were
        # written from one `now`, an exact number of seconds apart, so the stored lifetime still
        # reads as exactly `unconfirmed_max_age` -- this is the round trip that has to hold.
        m = MockModel()
        s = RealPormGSessionStore(model=m)
        mw = SessionMiddleware(cookie_name="sid", store=s, secure=false).middleware
        res = mw(req -> (getsession(req)["cart"] = [1]; Response(200, "ok")))(Request("GET", "/"))
        sid = String(match(r"sid=([^;]+)", Nitro.header(res, "Set-Cookie")).captures[1])
        @test occursin("Max-Age=3600", Nitro.header(res, "Set-Cookie"))
        row = m._table[sid]
        @test row[:expires_at] - row[:created_at] == Dates.Millisecond(3_600_000)

        res = mw(req -> Response(200, "page"))(Request("GET", "/", ["Cookie" => "sid=$sid"]))
        @test occursin("Max-Age=86400", Nitro.header(res, "Set-Cookie"))
        @test m._table[sid][:expires_at] - m._table[sid][:created_at] >= Dates.Second(86400)
        # Confirmed: the next read writes nothing.
        res = mw(req -> Response(200, "page"))(Request("GET", "/", ["Cookie" => "sid=$sid"]))
        @test isempty(Nitro.header(res, "Set-Cookie"))
    end

    @testset "end to end: a full store refuses anonymous sessions, never signed-in ones" begin
        m = MockModel()
        s = RealPormGSessionStore(model=m, max_sessions=2)
        mw = SessionMiddleware(cookie_name="sid", store=s, secure=false).middleware
        anon = mw(req -> (getsession(req)["cart"] = [1]; Response(200, "ok")))
        login = mw(req -> (getsession(req)["user_id"] = 7; Response(200, "in")))

        @test !isempty(Nitro.header(anon(Request("GET", "/")), "Set-Cookie"))
        @test !isempty(Nitro.header(anon(Request("GET", "/")), "Set-Cookie"))
        @test length(m._table) == 2
        @test session_store_full(s)

        res = @test_logs (:warn, r"session store is full") anon(Request("GET", "/"))
        @test res.status == 200
        @test isempty(Nitro.header(res, "Set-Cookie"))
        @test length(m._table) == 2

        @test !isempty(Nitro.header(login(Request("POST", "/login")), "Set-Cookie"))
        @test length(m._table) == 3                            # a sign-in is never refused
    end
end

@testset "_parse_db_datetime accepts what the drivers return" begin
    parse_dt = getproperty(PormGExt, :_parse_db_datetime)
    expected = DateTime(2026, 9, 15, 2, 42, 1)

    # A `DateTimeField` reads back as a UTC `ZonedDateTime` through PormG; SQLite and
    # PostgreSQL both normalise to that. This is the production input to the parser.
    @test parse_dt(ZonedDateTime(expected, tz"UTC")) == expected
    @test parse_dt(expected) == expected

    # The string shapes the fallback ladder exists for.
    @test parse_dt("2026-09-15T02:42:01Z") == expected
    @test parse_dt("2026-09-15T02:42:01") == expected
    @test parse_dt("2026-09-15 02:42:01") == expected
    @test parse_dt("2026-09-15 02:42:01.123") == DateTime(2026, 9, 15, 2, 42, 1, 123)
    @test parse_dt("2026-09-15T02:42:01.000+00:00") == expected
    @test parse_dt("2026-09-15T02:42:01+00:00") == expected
end

@testset "the mock refuses a query with no connection selected (#199)" begin
    # The guard that makes this file able to detect the next #199, and the reason the routing
    # testsets above are worth anything: without it an ext that dropped `.db(store.db_key)` would
    # keep every assertion in this file green, because one table cannot tell two databases apart.
    # `pormg_worker_tests.jl` models `.db` as a no-op passthrough and has exactly that hole (#203).
    # The mock alone, deliberately: these assertions are about the MOCK's guard, so wrapping a
    # store around it would only add a way for this testset to fail for an unrelated reason.
    m = MockModel("db", "sessions")

    @test_throws "without selecting a connection" m.objects.filter("session_key" => "x").first()
    @test_throws "no table registered for db key" m.objects.db("nope").filter("session_key" => "x").first()

    # ... and the routed spelling works, so this is pinned as a guard rather than as
    # "a query never works".
    @test m.objects.db("sessions").filter("session_key" => "x").first() === nothing
end

@testset "the mock refuses a filter it does not model" begin
    # The guard that makes this file able to detect the next #180. The pre-#180 mock had no
    # `else` branch, so an unrecognised filter deleted nothing and returned quietly.
    s = RealPormGSessionStore(model=MockModel())

    @test_throws "missing PormG's `@` operator prefix" s.model.objects.filter("expires_at__lte" => Dates.now(Dates.UTC)).delete()
    @test_throws "unmodelled filter key" s.model.objects.filter("nonsense" => 1).first()
    # ... and neither refused query left a filter behind: `_filters_seen` holds only filters a
    # query could actually run with, the rule the worker mock already kept (#248).
    @test isempty(s.model._filters_seen)

    # And PormG's unfiltered-mutation guards -- including the one escape hatch, so the guard is
    # pinned as a guard rather than as "delete never works without a filter".
    _seed_row!(s.model, "doomed", Dict{String,Any}(), Dates.now(Dates.UTC) + Dates.Hour(1))
    @test_throws "must have a filter" s.model.objects.delete()
    @test_throws "requires a filter" s.model.objects.update("session_data" => "{}")
    @test haskey(s.model._table, "doomed")
    # `.db("db")` here and not on the two guards above: those fire before any table is touched,
    # while `allow_delete_all` deliberately gets all the way to the rows -- so this one has to be
    # driven the way the store drives it.
    @test s.model.objects.db("db").delete(allow_delete_all=true) == (1, Dict{String,Integer}("nitro_session" => 1))
    @test isempty(s.model._table)
end

@testset "PREMISE: the session model is BOUND to its store's connection (#202)" begin
    # This testset used to pin the opposite: `session_model().connect_key === nothing`, and an
    # unrouted query throwing `InvalidConfigurationError` because PormG refuses to guess between
    # two loaded connections. That was a faithful record of the shipped behaviour and it is what
    # #202 deliberately changes, so the expectation moves with the code rather than the code
    # being bent to keep it. The `.db(key)` routing half it guarded is unaffected and is still
    # covered by the mock testsets above.
    #
    # Why the binding had to exist: before PormG 0.8 the transaction-scope check gated on the
    # MODEL's `connect_key` and never consulted the query's `.db()` override, so while any
    # transaction was open on the calling task an unbound model threw for EVERY query --
    # swallowed by `Base.get` (a live session silently read as absent) and rethrown by
    # `set_session!`/`delete_session!`. PormG#838 moved the check onto the pool the query runs
    # on, and the half below pins that premise. The binding is kept for a different reason,
    # pinned below too: `model.objects` resolves by the model before `.db()` is reached (#532,
    # see `_bind_model!`).
    with_offline_keys("db", "sessions") do
        @test getproperty(PormGExt, :session_model)().connect_key == "db"
        @test getproperty(PormGExt, :session_model)("sessions").connect_key == "sessions"

        # One model per store, never a shared singleton: `connect_key` names exactly one
        # connection, so two stores on different keys sharing an object would overwrite each
        # other's binding.
        @test getproperty(PormGExt, :session_model)() !== getproperty(PormGExt, :session_model)()
    end

    key = "nitro-test-session-tx"
    (haskey(PormG.config, key)) &&
        error("test-only PormG connection key is already registered: $key")
    conn = FakeSessionPool(String[])
    PormG.config[key] = fake_session_settings(conn, key)
    try
        bound = getproperty(PormGExt, :session_model)(key)
        unbound = getproperty(PormGExt, :session_model)(key)
        unbound.connect_key = nothing

        # `with_tx_context` is PormG's own seam onto the `ScopedValue` that `run_in_transaction`
        # sets, so the guard can be driven without a live driver. Outside a transaction the
        # guard returns immediately -- which is exactly why #202 never showed up in the suite.
        # Its second argument is the pool the query EXECUTES on, which for the store is what
        # `.db(store.db_key)` resolves: `conn`.
        check = PormG.Configuration.ensure_transaction_scope
        @test check(unbound, conn) === nothing
        @test check(bound, conn) === nothing

        PormG.with_tx_context(conn, nothing) do
            # A transaction on the store's own pool: both pass, because the check no longer
            # reads the binding. Before PormG 0.8 `unbound` threw here -- that was #202.
            @test check(unbound, conn) === nothing
            @test check(bound, conn) === nothing
        end
        PormG.with_tx_context(FakeSessionPool(String[]), nothing) do
            # A transaction on ANOTHER pool refuses the store's query rather than letting it run
            # in autocommit outside the caller's rollback -- the error the docs promise.
            @test_throws PormG.TransactionError check(bound, conn)
        end

        # What the binding is FOR since PormG 0.8 (#532). Every store query starts with
        # `model.objects`, and PormG's `getproperty` runs `ensure_model_initialized` there,
        # before `.db()` is reached. Only a bound model takes its fast path; an unbound one runs
        # the self-heal scan on every query. The unbound result is not asserted: that path can
        # re-run `set_models` on any loaded package carrying a `__pormg_init_path__` marker,
        # which no test should set off.
        @test PormG.Models.ensure_model_initialized(bound) === true
        @test PormG.Models.ensure_model_initialized(RealPormGSessionStore(db_key=key).model) === true

        # ... and the hook that makes the binding matter is still there, read off PormG's own
        # lowered `getproperty` rather than by running it, so nothing self-heals. If a PormG bump
        # drops it, this goes red, and `_bind_model!`'s docstring must be re-justified or the
        # binding removed -- which is exactly what #532 asked about.
        objects_getproperty = only(code_lowered(Base.getproperty, (typeof(bound), Symbol)))
        @test any(objects_getproperty.code) do stmt
            stmt isa Expr && stmt.head === :call &&
                any(a -> a == QuoteNode(:ensure_model_initialized) || a === :ensure_model_initialized,
                    stmt.args)
        end
    finally
        delete!(PormG.config, key)
    end
    @test !haskey(PormG.config, key)

    # The constructor's OWN model-building branch. Every store elsewhere in this file passes
    # `model=`, and `pormg_nitro_session` builds the model itself and passes it in too, so
    # without this the `isnothing(model)` arm of `PormGSessionStore` has no coverage --
    # regressing it to `session_model()` would leave a store at `db_key="sessions"` carrying a
    # model bound to `"db"` and the suite would stay green. The binding needs the key loaded
    # (#791), and nothing here queries, so an offline entry is enough.
    with_offline_keys("db", "sessions") do
        @test RealPormGSessionStore(db_key="sessions").model.connect_key == "sessions"
        @test RealPormGSessionStore().model.connect_key == "db"
    end

    # A key nothing loaded is refused when the store builds its model, with PormG's own error
    # naming the key, before any SQL runs (#791). It used to be bound blindly, and the factory's
    # connection lookup that followed failed with a bare `KeyError`.
    unloaded = "nitro-791-session-unloaded"
    @test !haskey(PormG.config, unloaded)
    err = try RealPormGSessionStore(db_key=unloaded); nothing catch e; e end
    @test err isa PormG.InvalidConfigurationError
    @test occursin(unloaded, sprint(showerror, err))
end

@testset "every `.objects` in the extension is routed through `.db(` (#532)" begin
    # A source assertion, because the property is "no query in this file escapes `.db(key)`"
    # rather than "this store method behaves thus". `.db()` is what routes a query to
    # `store.db_key` (#199), and since PormG 0.8 it is also the key the transaction-scope check
    # reads. A store method that drops it would still route on the model the store BUILT, which
    # is bound -- but not on a `model=` the caller supplied, which need not be, and the mocks
    # in this file and `pormg_worker_tests.jl` cannot tell the two apart.
    #
    # Walked as SYNTAX, not text: comments and docstrings both describe `model.objects` in prose,
    # and in the parsed tree a comment is gone and a docstring is a plain string, so neither
    # can be mistaken for a call -- and no line-based stripping can hide one either.
    src = read(joinpath(pkgdir(Nitro), "ext", "NitroPormGExt.jl"), String)
    is_objects(x) = x isa Expr && x.head === :. && length(x.args) == 2 &&
                    x.args[2] == QuoteNode(:objects)
    uses = Expr[]     # every `<x>.objects`
    routed = Expr[]   # the ones that are the receiver of a `.db(...)` call
    function walk(x)
        x isa Expr || return
        is_objects(x) && push!(uses, x)
        if x.head === :call && x.args[1] isa Expr && x.args[1].head === :. &&
           x.args[1].args[2] == QuoteNode(:db) && is_objects(x.args[1].args[1])
            push!(routed, x.args[1].args[1])
        end
        foreach(walk, x.args)
    end
    walk(Meta.parseall(src))
    # Not vacuous: at least the two accessors, `_session_objects` and `_task_objects`, are seen.
    @test length(uses) >= 2
    @test all(u -> any(r -> r === u, routed), uses)
end

# `pormg_nitro_session` handing its `db_key` to the store it returns (#199) is asserted on a real
# SQLite file, in "PormG session store: the table bootstrap on a real SQLite file (#199, #791)"
# below: the factory creates its table through `ensure_table!` (#791), which runs its own
# transaction and reads the live schema, and a recording fake pool can do neither.

# A connection whose `nitro_session` has the `created_at` column (#362) or does not, answering the
# way a real driver does: a statement naming a missing column throws, and so does an `ALTER`
# adding one that is already there. The same model as `FakeSchemaPool` in
# `pormg_worker_tests.jl` for `run_id` -- read the comment there. Only the exact qualified
# spelling the ext uses counts as a probe; the unqualified one falls through to "succeeds", as
# SQLite's double-quoted-string fallback really answers it.
mutable struct FakeSessionSchemaPool <: PormG.PormGSQLite
    sql::Vector{String}
    has_created_at::Bool
    alter_error::Union{Nothing, Exception}
    concurrent_add::Bool
end

FakeSessionSchemaPool(has_created_at::Bool; alter_error=nothing, concurrent_add::Bool=false) =
    FakeSessionSchemaPool(String[], has_created_at, alter_error, concurrent_add)

function PormG.ConnectionPool.fetch(c::FakeSessionSchemaPool, sql::String; kwargs...)
    push!(c.sql, sql)
    if startswith(sql, "ALTER TABLE \"nitro_session\" ADD COLUMN \"created_at\"")
        c.concurrent_add && (c.has_created_at = true)
        c.alter_error === nothing || throw(c.alter_error)
        c.has_created_at && error("duplicate column name: created_at")
        c.has_created_at = true
    elseif occursin("\"nitro_session\".\"created_at\"", sql)
        c.has_created_at || error("no such column: nitro_session.created_at")
    end
    return nothing
end

struct FakePostgresPool <: PormG.PormGPostgres end

@testset "the created_at migration probes, then adds the column once (#362)" begin
    ensure! = getproperty(PormGExt, :_ensure_session_created_at_column!)
    is_alter(s) = startswith(s, "ALTER TABLE")

    # A table that already has the column -- every boot after the first, and the first one too
    # for a new database, since CREATE TABLE emits it. Only the probe runs.
    current = FakeSessionSchemaPool(true)
    @test ensure!(current) === nothing
    @test current.sql == ["SELECT \"nitro_session\".\"created_at\" FROM \"nitro_session\" LIMIT 0"]

    # The same through the whole upgrade path an existing table takes (#791): the probe, then the
    # expiry index under its fixed name, and no ALTER. That a NEW table gets the column from the
    # model, so a new database never takes this path, is asserted on a real SQLite file below.
    booted = FakeSessionSchemaPool(true)
    getproperty(PormGExt, :_upgrade_session_table!)(booted)
    @test !any(is_alter, booted.sql)
    @test length(booted.sql) == 2
    @test occursin("\"nitro_session_expires_at_idx\"", last(booted.sql))

    # A pre-#362 table is migrated: probed first, then ONE ALTER whose constant default stamps
    # every existing row with the migration instant, in PormG's canonical UTC form.
    legacy = FakeSessionSchemaPool(false)
    before = floor(Dates.now(Dates.UTC), Dates.Millisecond)
    @test ensure!(legacy) === nothing
    after = Dates.now(Dates.UTC)
    @test legacy.has_created_at
    alters = filter(is_alter, legacy.sql)
    @test length(alters) == 1
    @test findfirst(is_alter, legacy.sql) > 1
    m = match(r"^ALTER TABLE \"nitro_session\" ADD COLUMN \"created_at\" DATETIME NOT NULL DEFAULT '(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3})\+00:00'$",
              only(alters))
    @test m !== nothing
    stamped = DateTime(m.captures[1], dateformat"yyyy-mm-ddTHH:MM:SS.sss")
    @test before <= stamped <= after

    # Losing the race to another process migrating the same table is not a failure.
    raced = FakeSessionSchemaPool(false; concurrent_add = true)
    @test ensure!(raced) === nothing
    @test raced.has_created_at

    # A genuine ALTER failure -- the column is still missing afterwards -- is rethrown.
    broken = FakeSessionSchemaPool(false; alter_error = ErrorException("permission denied"))
    @test_throws "permission denied" ensure!(broken)

    # The column type follows the dialect, matching what CREATE TABLE emits for a DateTimeField.
    @test getproperty(PormGExt, :_datetime_column_type)(FakePostgresPool()) == "TIMESTAMPTZ"
end

# The `PasswordField` hook is latent (PormG, as of 0.7, has no `register_field_hook`), so it is
# tested as the function it is. It used to pass any hash-shaped string through verbatim, which let
# a user pick a stored hash -- cost parameters included -- as their "password" (#311).
@testset "hash_password_field always hashes user input (#311)" begin
    hook = PormGExt.hash_password_field
    hostile = "pbkdf2_sha256\$9223372036854775807\$s\$h"
    stored = hook(hostile)
    @test stored != hostile
    @test startswith(stored, "pbkdf2_sha256\$$(Nitro.Auth.DEFAULT_PBKDF2_ITERATIONS)\$")
    @test Nitro.Auth.check_password(hostile, stored)

    # A genuine hash is hashed too: pre-hashed values take `auto_hash=false`, not this hook.
    genuine = Nitro.Auth.make_password("secret"; iterations = 1000)
    @test hook(genuine) != genuine

    # Blank and non-string values are PormG's to validate.
    @test hook("") == ""
    @test hook("   ") == "   "
    @test hook(nothing) === nothing
    @test hook(42) == 42
end

@testset "the mock refuses a value PormG refuses, by PormG's rule (#791)" begin
    qs() = MockModel().objects.db("db")
    # The type, then PormG's reason: each case has one bad field, and the message pins which rule
    # refused it.
    @test_throws PormG.InvalidValueError qs().create("session_key" => "k", "session_data" => "a\0b")
    @test_throws "contains a NUL character" qs().create("session_key" => "k", "session_data" => "a\0b")
    @test_throws PormG.InvalidValueError qs().create("session_key" => "k"^41, "session_data" => "{}")
    @test_throws "max_length is 40" qs().create("session_key" => "k"^41, "session_data" => "{}")
    @test_throws PormG.UnknownFieldError qs().create("session_key" => "k", "nope" => "1")
    @test_throws PormG.InvalidValueError qs().filter("session_key" => "k").update("expires_at" => nothing)
    @test_throws "null values are not allowed" qs().filter("session_key" => "k").update("expires_at" => nothing)
    @test_throws PormG.InvalidValueError qs().update_or_create("session_key" => "k";
                                                               defaults = ["session_data" => "a\0b"])
    @test_throws "contains a NUL character" qs().update_or_create("session_key" => "k";
                                                                  defaults = ["session_data" => "a\0b"])
end

PormG.Configuration.unregister_connection(MOCK_VALUE_KEY)

end

# The store's write through a REAL PormG connection (#567). Every other session test runs on a
# mock, and the mock carries its own copy of `update_or_create`: its conflict target, its keyword
# shape and its `created` flag are exactly what only a real database can confirm. SQLite is a test
# dependency; PostgreSQL is checked by hand (CI's PostgreSQL job, `test/postgres/run.jl`, covers
# only the worker store).
@testitem "PormG session store on a real SQLite file (#567)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Dates
using Nitro
using PormG
using SQLite
using Nitro.Types: get_session, set_session!, session_store_full

key = "nitro_session_real_567"
PormG.register_connection(key, joinpath(mktempdir(), "sessions.sqlite"); adapter = "SQLite", env = "test",
                          change_data = true, change_db = true)
try
    ext = Base.get_extension(Nitro, :NitroPormGExt)
    store = Nitro.pormg_nitro_session(db_key = key, max_sessions = 3)
    rows() = ext._session_objects(store).count()
    row(id) = ext._session_objects(store).filter("session_key" => id).first()

    @test store.count[] == 0
    set_session!(store, "real-1", Dict{String,Any}("v" => 1); ttl = 60)
    @test rows() == 1
    @test store.count[] == 1                       # created: counted once
    born = row("real-1")[:created_at]

    sleep(1.1)                                     # `created_at` reads in whole seconds
    set_session!(store, "real-1", Dict{String,Any}("v" => 2); ttl = 60)
    @test rows() == 1                              # an overwrite adds no row...
    @test store.count[] == 1                       # ...and no count
    @test get_session(store, "real-1") == Dict{String,Any}("v" => 2)
    # A fresh store resets `created_at` on the overwrite too (#362).
    @test ext._parse_db_datetime(row("real-1")[:created_at]) > ext._parse_db_datetime(born)

    set_session!(store, "real-2", Dict{String,Any}(); ttl = 60)
    set_session!(store, "real-3", Dict{String,Any}(); ttl = 60)
    @test session_store_full(store)
finally
    # PormG falls back to the sole loaded connection for an unbound model, so a leaked entry could
    # be picked up by a later test item -- the reason every other item here removes its key.
    delete!(PormG.config, key)
end

end

# The table bootstrap on a REAL SQLite file (#791): `ensure_table!` runs its own transaction and
# reads the live schema, which no recording fake can stand in for. The schema is read back with
# SQLite itself, never through the code under test. Every key is registered with `change_db` left
# at its default, false, PormG's production posture, on which the factory still creates its table.
@testitem "PormG session store: the table bootstrap on a real SQLite file (#199, #791)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Dates
using Nitro
using PormG
using SQLite
using Nitro.Types: get_session, set_session!

const ext = Base.get_extension(Nitro, :NitroPormGExt)

# The live table's columns and its named indexes (a primary key's automatic index has no `sql`).
function schema(path::String, table::String)
    db = SQLite.DB(path)
    try
        columns = Set{String}(String(r.name) for r in
            SQLite.DBInterface.execute(db, "PRAGMA table_info(\"$table\")"))
        indexes = Set{String}(String(r.name) for r in SQLite.DBInterface.execute(db,
            "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = '$table' AND sql IS NOT NULL"))
        return (; columns, indexes)
    finally
        close(db)
    end
end

function sqlite_exec(path::String, statements::String...)
    db = SQLite.DB(path)
    try
        foreach(s -> SQLite.DBInterface.execute(db, s), statements)
    finally
        close(db)
    end
end

# A fresh SQLite file registered under `key`, `prepare(path)` run on it first (to leave an older
# table behind), and the key removed whatever `f` did: a leaked entry is PormG's sole-connection
# fallback for every later item.
function with_sqlite_key(f, key::String; prepare = nothing)
    haskey(PormG.config, key) && error("test-only PormG connection key is already registered: $key")
    path = joinpath(mktempdir(), "$key.sqlite")
    prepare === nothing || prepare(path)
    PormG.register_connection(key, path; adapter = "SQLite", env = "test", change_data = true)
    try
        return f(path)
    finally
        PormG.Configuration.unregister_connection(key)
    end
end

const CURRENT_COLUMNS = Set(["session_key", "session_data", "expires_at", "created_at"])

@testset "a missing table is created from the model, whatever change_db says" begin
    with_sqlite_key("nitro_session_create_791") do path
        key = "nitro_session_create_791"
        @test !PormG.config[key].change_db
        @test ext._ensure_session_table!(key, ext.session_model(key)) === :created
        s = schema(path, "nitro_session")
        @test s.columns == CURRENT_COLUMNS
        # The index PormG derives for `expires_at`'s `db_index` is the name the table always had.
        @test s.indexes == Set(["nitro_session_expires_at_idx"])
        # The next boot finds the table and takes the upgrade path, which changes nothing.
        @test ext._ensure_session_table!(key, ext.session_model(key)) === :exists
        @test schema(path, "nitro_session") == s
    end
end

@testset "the factory hands its db_key to the store it returns (#199)" begin
    # #199 was two defects sharing one cause. This half: `pormg_nitro_session` used `db_key` to
    # reach a connection, created the table on it, and then built `PormGSessionStore(model=model)`,
    # dropping the argument on the floor, so the store read and wrote another database.
    with_sqlite_key("nitro_session_conn_199") do path
        key = "nitro_session_conn_199"
        store = pormg_nitro_session(db_key = key)
        @test store.db_key == key                      # `"db"` here is the shipped bug
        @test store.model.name == "nitro_session"
        @test store.model.connect_key == key
        @test schema(path, "nitro_session").columns == CURRENT_COLUMNS
        set_session!(store, "conn-1", Dict{String,Any}("v" => 1); ttl = 60)
        @test get_session(store, "conn-1") == Dict{String,Any}("v" => 1)
    end
end

@testset "a table an older Nitro created boots as before" begin
    # The oldest shape the factory ever created: before `created_at` (#362), with the expiry index
    # under its fixed name, and one live session in it. `ensure_table!` reports `:exists` and alters
    # nothing, so the upgrade path is what adds the column and keeps the index.
    live_until = ext._canonical_utc(Dates.now(Dates.UTC) + Dates.Hour(1))
    prepare(path) = sqlite_exec(path,
        """CREATE TABLE "nitro_session" ("session_key" TEXT(40) PRIMARY KEY NOT NULL,
           "session_data" TEXT NOT NULL DEFAULT '{}', "expires_at" DATETIME NOT NULL)""",
        """CREATE INDEX "nitro_session_expires_at_idx" ON "nitro_session" ("expires_at")""",
        """INSERT INTO "nitro_session" VALUES ('legacy-1', '{"v":1}', '$live_until')""")
    with_sqlite_key("nitro_session_legacy_791"; prepare) do path
        key = "nitro_session_legacy_791"
        @test schema(path, "nitro_session").columns == setdiff(CURRENT_COLUMNS, ["created_at"])
        store = pormg_nitro_session(db_key = key)
        s = schema(path, "nitro_session")
        @test s.columns == CURRENT_COLUMNS
        # One index, under the old name: not a second copy under a derived one.
        @test s.indexes == Set(["nitro_session_expires_at_idx"])
        # The session written before the upgrade still reads, stamped by the ALTER's default.
        @test get_session(store, "legacy-1") == Dict{String,Any}("v" => 1)
    end
end

@testset "inside an open transaction on its connection the factory refuses, before any DDL" begin
    with_sqlite_key("nitro_session_tx_791") do path
        key = "nitro_session_tx_791"
        @test_throws PormG.TransactionError PormG.run_in_transaction(key) do
            pormg_nitro_session(db_key = key)
        end
        @test isempty(schema(path, "nitro_session").columns)
    end
end

end

# A key a connection resolver serves boots both stores with no `load` of its own (#791). The
# factories bind the model (`PormG.Models.bind!`, which asks the resolver) before they look the
# connection up, and `PormG.connection(key = …)` does not ask it: with the binding after the
# lookup, or with Nitro's own binding back, the factory raises a `KeyError` here. Real SQLite
# files, because each factory creates its table on the connection it resolved.
@testitem "PormG store factories on a resolver-served key (#791)" tags=[:extension, :pormg] setup=[NitroCommon] begin

using Test
using Nitro
using PormG
using SQLite
using Nitro.Types: get_session, set_session!

session_key, task_key = "nitro_session_resolver_791", "nitro_task_resolver_791"
for k in (session_key, task_key)
    haskey(PormG.config, k) && error("test-only PormG connection key is already registered: $k")
end
folder = mktempdir()
asked = String[]
previous = PormG.Configuration._CONNECTION_RESOLVER[]
PormG.set_connection_resolver(function (k)
    push!(asked, k)
    k in (session_key, task_key) || return nothing
    return Dict("url" => joinpath(folder, "$k.sqlite"), "adapter" => "SQLite", "env" => "test")
end)
try
    store = Nitro.pormg_nitro_session(db_key = session_key)
    @test session_key in asked
    @test haskey(PormG.config, session_key)
    @test store.db_key == session_key
    # The store queries the key it resolved: a write and a read through it round-trip. Each
    # factory ran on a read-only key; only the session key is made writable, and only now.
    PormG.config[session_key].change_data = true
    set_session!(store, "resolved-1", Dict{String,Any}("v" => 1); ttl = 60)
    @test get_session(store, "resolved-1") == Dict{String,Any}("v" => 1)

    workers = Nitro.pormg_nitro_worker(db_key = task_key)
    @test task_key in asked
    @test haskey(PormG.config, task_key)
    @test workers.db_key == task_key
finally
    PormG.Configuration._CONNECTION_RESOLVER[] = previous
    # Both keys, whatever failed: a leaked entry is PormG's sole-connection fallback for later items.
    foreach(PormG.Configuration.unregister_connection, (session_key, task_key))
end

end
