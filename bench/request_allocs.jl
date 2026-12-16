# Allocations per request through the middleware pipeline (#1049 step 5a), for an A/B between two
# checkouts: run it from each one's `bench/` env, which loads that checkout's `src/`.
#
#   julia -O0 --project=bench bench/request_allocs.jl        # CI's flags; drop -O0 for the default
#
# Three shapes: no middleware, `SessionMiddleware` + `CSRFMiddleware`, and `BearerAuth`. Each is
# measured two ways, because `internalrequest` rebuilds its pipeline on every call (and so pays
# for the `App`'s size): through `internalrequest` on a request built outside the measurement, and
# through a pipeline built once (`Nitro.Core.setupmiddleware`), with the request built inside
# the measurement by `Nitro.precompile_request`, the served request's own constructor, so a cost
# paid where the request is built (the eager `RequestState`) is counted. Allocations only, never
# time: the minimum `@allocated` and `@allocations` over RUNS warm calls.
#
# Public API only, plus `setupmiddleware`, so the same file runs on a checkout before the change.

using Nitro, HTTP

const RUNS = 7
const SECRET = "request-allocs-csrf-secret-not-for-production-0123456789"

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

# The minimum over `RUNS` calls of `f()`, after two warm-up calls: (bytes, count).
function minalloc(f::F) where {F}
    f(); f()
    bytes = typemax(Int); count = typemax(Int)
    for _ in 1:RUNS
        b = @allocated f()
        c = @allocations f()
        bytes = min(bytes, b); count = min(count, c)
    end
    return bytes, count
end

function measure()
    rows = Tuple{String,String,Int,Int}[]
    for (name, mw, hdrs) in shapes()
        app = app_with_route()
        middleware = mw()
        # (a) internalrequest, the request built outside the measurement.
        reqs = [HTTP.Request("GET", "/plain", hdrs) for _ in 1:(4 * RUNS + 4)]
        i = Ref(0)
        ir = () -> (r = internalrequest(app, reqs[i[] += 1]; middleware = middleware);
                    r.status == 200 || error("$name: status $(r.status)"); r)
        b, c = minalloc(ir)
        push!(rows, (name, "internalrequest", b, c))
        # (b) a pipeline built once; the served request's constructor inside the measurement.
        pipeline = Nitro.Core.setupmiddleware(app; middleware = middleware)
        served = () -> (r = pipeline(Nitro.precompile_request("GET", "/plain"; headers = hdrs));
                        r.status == 200 || error("$name: status $(r.status)"); r)
        b, c = minalloc(served)
        push!(rows, (name, "pipeline+build", b, c))
        build = () -> Nitro.precompile_request("GET", "/plain"; headers = hdrs)
        b, c = minalloc(build)
        push!(rows, (name, "build only", b, c))
    end
    return rows
end

function main()
    rows = measure()
    println("# Nitro at ", pkgdir(Nitro), ", Julia ", VERSION, ", -O", Base.JLOptions().opt_level,
            ", threads ", Threads.nthreads())
    println(rpad("shape", 14), rpad("path", 18), lpad("bytes", 8), lpad("allocs", 8))
    for (name, path, b, c) in rows
        println(rpad(name, 14), rpad(path, 18), lpad(b, 8), lpad(c, 8))
    end
end

main()
