# Run by test/precompiled_routes_tests.jl under `--trace-compile=stderr`: each route's first
# request, whose leaf the trace names only if it was not already compiled.
using Nitro, RoutesApp
r1 = Nitro.internalrequest(RoutesApp.app, Nitro.precompile_request("GET", "/hello/7"))
r2 = Nitro.internalrequest(RoutesApp.app, Nitro.precompile_request("POST", "/greet";
    headers = ["Content-Type" => "application/json"], body = "{\"name\":\"ada\"}"))
r3 = Nitro.internalrequest(RoutesApp.app, Nitro.precompile_request("GET", "/guarded"))
r4 = Nitro.internalrequest(RoutesApp.cold_app, Nitro.precompile_request("GET", "/cold"))
r5 = Nitro.internalrequest(RoutesApp.cold_app, Nitro.precompile_request("GET", "/cold_guarded"))
statuses = (r1.status, r2.status, r3.status, r4.status, r5.status)
statuses == (200, 200, 200, 200, 200) || error("statuses: ", statuses)
