# bench/h1-conn-budget (MEASUREMENT BRANCH ONLY), item 4: the allocations `request_allocs.jl` counts,
# one by one. For each shape, `Profile.Allocs` at sample_rate = 1 over N calls of the same closures
# request_allocs.jl measures ("pipeline+build" and "build only"), grouped by (type, size, site): the
# site is the first frame in Nitro's src/, and the frame that allocated (the first outside Base's
# allocation internals). Then `RequestState`'s layout and which of its fields a served request
# wrote.
#
#   julia --project=bench bench/request_allocs_breakdown.jl

using Nitro
using Profile

const N = 2000
const SECRET = "request-allocs-csrf-secret-not-for-production-0123456789"
const SRC = joinpath(pkgdir(Nitro), "src")

function shapes()
    return [
        ("none", () -> (), Pair{String,String}[]),
        ("session+csrf", () -> (SessionMiddleware(store = MemoryStore()), CSRFMiddleware(SECRET)),
         Pair{String,String}[]),
        ("bearer", () -> (BearerAuth(t -> t == "tok-1049" ? "client" : nothing),),
         ["Authorization" => "Bearer tok-1049"]),
    ]
end

function app_with_route()
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", [path("/plain", req -> "ok", method = "GET")])
    return app
end

shortfile(f) = (s = string(f); startswith(s, SRC) ? "src" * s[length(SRC)+1:end] : basename(s))
frame(sf) = string(sf.func, " @ ", shortfile(sf.file), ":", sf.line)

function site_of(st)
    nitro = "?"
    for sf in st
        s = string(sf.file)
        if startswith(s, SRC)
            nitro = frame(sf)
            break
        end
    end
    alloc = "?"
    for sf in st
        f = string(sf.func)
        (f in ("jl_gc_alloc", "ijl_gc_alloc", "jl_gc_alloc_", "ijl_gc_pool_alloc", "maybe_record_alloc_to_profile",
               "_new_array_", "new_array", "jl_alloc_genericmemory", "ijl_alloc_genericmemory",
               "jl_alloc_string", "ijl_alloc_string", "_jl_alloc_string", "jl_gc_alloc_string")) && continue
        startswith(f, "jl_") && continue
        startswith(f, "ijl_") && continue
        alloc = frame(sf)
        break
    end
    return nitro, alloc
end

function breakdown(label, f)
    f(); f()
    GC.gc()
    Profile.Allocs.clear()
    Profile.Allocs.@profile sample_rate = 1 begin
        for _ in 1:N
            f()
        end
    end
    res = Profile.Allocs.fetch()
    groups = Dict{Tuple{String,Int,String,String},Int}()
    total = 0
    for a in res.allocs
        nitro, alloc = site_of(a.stacktrace)
        k = (string(a.type), a.size, nitro, alloc)
        groups[k] = get(groups, k, 0) + 1
        total += a.size
    end
    rows = sort!(collect(groups); by = x -> -x[1][2] * x[2])
    println("\n## ", label, ": ", round(length(res.allocs) / N; digits = 2), " allocations, ",
            round(total / N; digits = 1), " bytes per call (N = ", N, ")")
    println("| per call | type | bytes | Nitro site | allocating frame |")
    println("|--:|---|--:|---|---|")
    for ((ty, sz, nitro, alloc), cnt) in rows
        per = cnt / N
        per < 0.01 && continue
        println("| ", round(per; digits = 2), " | `", ty, "` | ", sz, " | ", nitro, " | ", alloc, " |")
    end
end

function state_layout()
    RS = Nitro.Core.Types.RequestState
    println("\n## RequestState: sizeof = ", sizeof(RS), " bytes, ", fieldcount(RS), " fields")
    println("| field | type | offset | size |")
    println("|---|---|--:|--:|")
    for i in 1:fieldcount(RS)
        T = fieldtype(RS, i)
        next = i < fieldcount(RS) ? fieldoffset(RS, i + 1) : sizeof(RS)
        println("| ", fieldname(RS, i), " | `", T, "` | ", fieldoffset(RS, i), " | ", Int(next - fieldoffset(RS, i)), " |")
    end
end

# Which fields a served request left set (not `nothing` / `false` / the default), per shape.
function written_fields(name, mw, hdrs)
    app = app_with_route()
    pipeline = Nitro.Core.setupmiddleware(app; middleware = mw())
    req = Nitro.precompile_request("GET", "/plain"; headers = hdrs)
    pipeline(req)
    st = Nitro.Core.Types._state(req)
    fresh = Nitro.Core.Types.RequestState()
    set = Symbol[]
    for f in fieldnames(typeof(st))
        a = getfield(st, f); b = getfield(fresh, f)
        (a === b || (a isa Bool && a == b)) || push!(set, f)
    end
    println("- ", name, ": ", join(set, ", "))
end

function main()
    println("# Nitro at ", pkgdir(Nitro), ", Julia ", VERSION, ", threads ", Threads.nthreads())
    for (name, mw, hdrs) in shapes()
        app = app_with_route()
        pipeline = Nitro.Core.setupmiddleware(app; middleware = mw())
        served = () -> (r = pipeline(Nitro.precompile_request("GET", "/plain"; headers = hdrs));
                        r.status == 200 || error("$name: status $(r.status)"); r)
        build = () -> Nitro.precompile_request("GET", "/plain"; headers = hdrs)
        breakdown("$name, pipeline+build", served)
        breakdown("$name, build only", build)
    end
    state_layout()
    println("\n## Fields a served /plain request wrote")
    for (name, mw, hdrs) in shapes()
        written_fields(name, mw, hdrs)
    end
end

main()
