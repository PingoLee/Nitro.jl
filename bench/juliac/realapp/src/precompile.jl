# Bench only (#744, step 3): the first request of every route that needs no database, compiled
# into RealApp's package image. A throwaway App carries the same handlers and extractors, and
# `internalrequest` runs the request through the same route chain `serve` builds, minus the
# socket. No database, no ENV, no file under db/: the bearer key is random and never leaves the
# precompile worker. The PormG routes (list, by_id, write, session) stay out, because their
# first request needs a connection.
using HTTP
using PrecompileTools: @setup_workload, @compile_workload

@setup_workload begin
    item = """{"name":"widget","category":"tools","quantity":3}"""
    json = ["Content-Type" => "application/json"]
    @compile_workload begin
        key = SecretString(bytes2hex(Nitro.secure_random_bytes(32)))
        token = Auth.encode_jwt(Dict("sub" => "workload"), key; expires_in = 60)
        bearer = BearerAuth(Auth.jwt_validator(key))
        wapp = App(mod = @__MODULE__)
        urlpatterns(wapp, "", RouteDefinition[
            path("/health", HealthHandlers.health, method = "GET"),
            path("/items/validated", ItemHandlers.validated, method = "POST"),
            path("/search/<str:category>", ItemHandlers.search, method = "GET"),
            path("/me", MiscHandlers.me, method = "GET", middleware = [bearer]),
            path("/bad", MiscHandlers.bad, method = "GET"),
        ])
        # The POSTs are built with `Nitro.precompile_request`, so their body is held as a socket's
        # request holds it (#921). `Request(…, ::String)` is a `BytesBody{CodeUnits}`
        # request, and the first served POST compiled the `Json{ItemIn}` binder and the route's
        # leaf again for the served type. The GETs carry no body and are that type already.
        for r in (Request("GET", "/health"),
                  Nitro.precompile_request("POST", "/items/validated"; headers = json, body = item),
                  Nitro.precompile_request("POST", "/items/validated"; headers = json,
                                           body = replace(item, "3" => "-1")),
                  Request("GET", "/search/tools?limit=5&min_qty=1"),
                  Request("GET", "/me", ["Authorization" => "Bearer " * token]),
                  Request("GET", "/bad"))
            Nitro.internalrequest(wapp, r)
        end

        # The listener `main` serves (#827): `Nitro.precompile_server` with `main`'s middleware,
        # so HTTP.jl's connection loop for this app's server type is in the package image. The
        # real worker store is built by `pormg_nitro_worker`, which opens a connection; this one
        # has the same type, `PormGWorkerStore`, and a placeholder model, so nothing connects.
        # `wapp` stands in for `app`: the listener's type does not depend on which `App` it is.
        store = Base.get_extension(Nitro, :NitroPormGExt).PormGWorkerStore(;
            model = :workload, db_key = "db")
        workers = worker_startup(wapp; queues = ["reports"], store)
        Nitro.precompile_server(wapp; middleware = (workers, ready)) ||
            error("Nitro.precompile_server: a signature no longer applies (#827)")
    end
end

# ── Part B (#744, 2026-11-30): what the first requests still compile, as explicit statements ───
#
# Bench only. Each statement below names an item the 2026-11-30 JIT traces (`trace.sh`, timed)
# still compile at a route's first request, after #921/#922 and PingoLee/PormG.jl#1732.
#
# They live in this package's image on purpose. RealApp loads after PormG → YAML →
# StringEncodings, and StringEncodings' `convert(::Type{T}, ::Encoding) where T<:AbstractString`
# invalidates, as it loads, Nitro's cached JSON writer over `Dict{Symbol,Any}` and the JSON read
# path into a `String` field (`StructUtils.lift(::NitroReadStyle, ::Type{String}, ::Any)`). Nitro's
# own warm-up of `Res.json(::Dict{Symbol,Any})` (#922) is therefore gone by the first request in
# any app that loads PormG. This image is checked against a method table that already holds it.
#
# Which names an app author could write is the finding, not only the numbers: the binder and
# the session middleware's closure are Nitro internals; the PormG closures are reached through the
# app's own model, but only by copying the exact keyword shape a caller uses.

_partB(ok, what) = ok || error("#744 Part B: `$what` no longer names a method")

# list, by_id: the writer over PormG's `list(:dict)` rows.
_partB(precompile(Res.json, (Vector{Dict{Symbol,Any}},)), "Res.json(::Vector{Dict{Symbol,Any}})")
_partB(precompile(Res.json, (Dict{Symbol,Any},)), "Res.json(::Dict{Symbol,Any})")

# json_validate, write: the `Json{ItemIn}` binder over the served body. Internal name.
# The binder is a callable struct: the call is on an instance, so the tuple names its type.
# `validated` declares `body::Json{ItemIn}` with no default since #990 refused it (the check is
# `Nitro.validate(::ItemIn)`), so nothing is evaluated at registration and the workload's route is
# the one `serve` registers: its two POSTs answered 200 and 400 while this package precompiled
# (2026-12-03). Before, the `Json{ItemIn}(…)` default could not be evaluated during another
# package's precompilation, the route bound a required query parameter, and both answered 400.
# The served call passes the request's field cap too, since #1073.
_partB(precompile(Tuple{Nitro.Core.Extractors.JsonBinder{ItemHandlers.ItemIn}, Vector{UInt8}, Int64}),
       "JsonBinder{ItemIn}(::Vector{UInt8}, ::Int64)")

# write: the model's `create`, at the handler's argument types, through the model's closure.
_partB(precompile(appM.Item.objects.create, (Pair{String,String}, Pair{String,String}, Pair{String,Int})),
       "objects.create(name, category, quantity)")

# session: the store's upsert, `update_or_create(key; defaults = […])` with the `defaults` the
# store builds (`Vector{Pair{String,Any}}`) and no other keyword. The closure's type depends only
# on PormG's `ObjectHandler`, so the app's model names the one the session model calls.
_partB(precompile(Core.kwcall, (NamedTuple{(:defaults,), Tuple{Vector{Pair{String,Any}}}},
                                typeof(appM.Item.objects.update_or_create), Pair{String,String})),
       "objects.update_or_create(key; defaults)")

# session: `SessionMiddleware`'s closure over `PormGSessionStore`. Its type has no public name, so
# a session route runs through `internalrequest` with a store of the same type and a placeholder
# model: nothing connects, the store call fails, and the closure has been compiled by then.
#
# The failure is the placeholder's (`:workload` is a `Symbol`, so the store's first read of
# `model.objects` is a `FieldError`), and it is expected. It runs under a `NullLogger`: the store's
# value-free `@warn "PormGSessionStore: failed to write session"` and the error boundary's
# `SessionStoreFault` record were printed on every instantiate and read as a bug.
@setup_workload begin
    @compile_workload begin
        ext = Base.get_extension(Nitro, :NitroPormGExt)
        sapp = App(mod = @__MODULE__)
        smw = SessionMiddleware(store = ext.PormGSessionStore(; model = :workload, db_key = "db"),
                                secure = false)
        urlpatterns(sapp, "", RouteDefinition[
            path("/session", MiscHandlers.session_visits, method = "GET", middleware = [smw])])
        Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
            Nitro.internalrequest(sapp, Request("GET", "/session"))
        end
    end
end

# ── #972: every served route's leaf and route chain, compiled without a call ──────────────────
#
# Bench only. The served table (`Routes.urlpatterns`), the database routes included, registered on
# a throwaway App the way `main` registers it, then `Nitro.precompile_routes`: each route's leaf
# (`FormattedLeaf`, the handler with `format_response` folded in) and its route chain are compiled
# for both request types the transport builds, and no handler runs, so nothing connects. The
# session store has the served type with a placeholder model, as above; the bearer key is random.
@setup_workload begin
    @compile_workload begin
        ext = Base.get_extension(Nitro, :NitroPormGExt)
        rkey = SecretString(bytes2hex(Nitro.secure_random_bytes(32)))
        session = SessionMiddleware(store = ext.PormGSessionStore(; model = :workload, db_key = "db"),
                                    secure = false)
        bearer = BearerAuth(Auth.jwt_validator(rkey))
        rapp = App(mod = @__MODULE__)
        urlpatterns(rapp, "", Routes.urlpatterns(; session, bearer))
        Nitro.precompile_routes(rapp) ||
            error("Nitro.precompile_routes: a route's signature no longer applies (#972)")
    end
end
