@testitem "examples/reusable_package -- both projects resolve, pass their tests and serve (#6)" tags=[:core, :slow, :network] setup=[NitroCommon, ExampleHarness] begin
using Test

example = copy_example("reusable_package", ("CatalogApp", "HostApp"))

script = """
    using Pkg
    Pkg.instantiate()

    using CatalogApp, HostApp, HTTP, Nitro, Sockets, Test
    include(joinpath(pkgdir(CatalogApp), "test", "runtests.jl"))
    include(joinpath(pkgdir(HostApp), "test", "runtests.jl"))

    # And `main()` boots: it reads the environment, registers and serves on a real port.
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(server)[2])
    close(server)
    ENV["PORT"] = string(port)
    ENV["CATALOG_API_KEY"] = "change-me"
    HostApp.main(; host = "127.0.0.1", async = true, show_banner = false, access_log = nothing)
    try
        base = "http://127.0.0.1:\$port"
        post(headers) = HTTP.post("\$base/api/products",
                                  ["Content-Type" => "application/json", headers...],
                                  "{\\"name\\": \\"lamp\\"}"; retry = false, status_exception = false)
        r = post([])
        r.status == 401 || error("POST without a key answered \$(r.status)")
        r = post(["X-Api-Key" => "change-me"])
        r.status == 201 || error("POST with the key answered \$(r.status)")
        r = HTTP.get("\$base/api/products/1"; retry = false, status_exception = false)
        r.status == 200 || error("GET /api/products/1 answered \$(r.status)")
        Nitro.json(Nitro.Response(r.status, r.body))["name"] == "lamp" || error("unexpected body: \$(String(r.body))")
    finally
        terminate(HostApp.app)
    end
    """

@test run_child(joinpath(example, "HostApp"), script)
end

@testitem "examples/auth_package -- both projects resolve, pass their tests and serve (#674)" tags=[:core, :slow, :network] setup=[NitroCommon, ExampleHarness] begin
using Test

example = copy_example("auth_package", ("AuthKit", "AuthHost"))

script = """
    using Pkg
    Pkg.instantiate()

    using AuthKit, AuthHost, HTTP, Nitro, Sockets, Test
    include(joinpath(pkgdir(AuthKit), "test", "runtests.jl"))
    include(joinpath(pkgdir(AuthHost), "test", "runtests.jl"))

    # And `main()` boots on a real port: sign in, then call the admin-only route with the token.
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(server)[2])
    close(server)
    ENV["PORT"] = string(port)
    ENV["AUTH_JWT_SECRET"] = "s"^32
    ENV["ADMIN_PASSWORD"] = "wonderland"
    ENV["MEMBER_PASSWORD"] = "builder"
    AuthHost.main(; host = "127.0.0.1", async = true, show_banner = false, access_log = nothing)
    try
        base = "http://127.0.0.1:\$port"
        r = HTTP.get("\$base/admin/report"; retry = false, status_exception = false)
        r.status == 401 || error("the report without a token answered \$(r.status)")
        r = HTTP.post("\$base/auth/login", ["Content-Type" => "application/json"],
                      "{\\"username\\": \\"alice\\", \\"password\\": \\"wonderland\\"}";
                      retry = false, status_exception = false)
        r.status == 200 || error("login answered \$(r.status)")
        auth = ["Authorization" => "Bearer " * Nitro.json(Nitro.Response(r.status, r.body))["token"]]
        r = HTTP.get("\$base/admin/report", auth; retry = false, status_exception = false)
        r.status == 200 || error("the report with alice's token answered \$(r.status)")
        Nitro.json(Nitro.Response(r.status, r.body))["requested_by"] == "alice" || error("unexpected body: \$(String(r.body))")
        r = HTTP.post("\$base/auth/logout", auth; retry = false, status_exception = false)
        r.status == 204 || error("logout answered \$(r.status)")
        r = HTTP.get("\$base/admin/report", auth; retry = false, status_exception = false)
        r.status == 401 || error("the report after logout answered \$(r.status)")
    finally
        terminate(AuthHost.app)
    end
    """

@test run_child(joinpath(example, "AuthHost"), script)
end

@testitem "examples/worker_package -- both projects resolve, pass their tests and serve (#675)" tags=[:core, :slow, :network, :workers] setup=[NitroCommon, ExampleHarness] begin
using Test

example = copy_example("worker_package", ("ReportKit", "ReportHost"))

script = """
    using Pkg
    Pkg.instantiate()

    using ReportKit, ReportHost, HTTP, Nitro, Sockets, Test
    include(joinpath(pkgdir(ReportKit), "test", "runtests.jl"))
    include(joinpath(pkgdir(ReportHost), "test", "runtests.jl"))

    # And `main()` boots on a real port: its worker runtime runs a report submitted over HTTP.
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(server)[2])
    close(server)
    ENV["PORT"] = string(port)
    ENV["ALICE_TOKEN"] = "alice-token"
    ENV["BOB_TOKEN"] = "bob-token"
    ReportHost.main(; host = "127.0.0.1", async = true, show_banner = false, access_log = nothing)
    try
        base = "http://127.0.0.1:\$port"
        alice = ["Authorization" => "Bearer alice-token"]
        r = HTTP.post("\$base/api/reports", ["Content-Type" => "application/json", alice...],
                      "{\\"title\\": \\"totals\\", \\"rows\\": 100}"; retry = false, status_exception = false)
        r.status == 202 || error("the submit answered \$(r.status)")
        status_url = base * Nitro.json(Nitro.Response(r.status, r.body))["status_url"]
        deadline = time() + 60
        report = (s = HTTP.get(status_url, alice; retry = false, status_exception = false); Nitro.json(Nitro.Response(s.status, s.body)))
        while report["status"] in ("PENDING", "RUNNING") && time() < deadline
            sleep(0.05)
            report = (s = HTTP.get(status_url, alice; retry = false, status_exception = false); Nitro.json(Nitro.Response(s.status, s.body)))
        end
        report["status"] == "COMPLETED" || error("the report ended \$(report["status"])")
        report["result"]["total"] == 5050 || error("unexpected result: \$(report["result"])")
        r = HTTP.get(status_url, ["Authorization" => "Bearer bob-token"]; retry = false, status_exception = false)
        r.status == 404 || error("bob reading alice's report answered \$(r.status)")
    finally
        terminate(ReportHost.app)
    end
    """

@test run_child(joinpath(example, "ReportHost"), script)
end

@testitem "examples/pormg_app -- both projects resolve, pass their tests and serve on SQLite (#676)" tags=[:core, :slow, :network, :pormg] setup=[NitroCommon, ExampleHarness] begin
using Test
using Pkg: TOML

# The example pins PormG as Nitro does, so a pin bump that misses it fails here.
toml(parts...) = TOML.parsefile(joinpath(pkgdir(Nitro), parts..., "Project.toml"))
nitro = toml()
for path in (("ShopModels",), ("ShopHost",), ("ShopHost", "ShopHostPrecompile"))
    project = toml("examples", "pormg_app", path...)
    @test project["sources"]["PormG"] == nitro["sources"]["PormG"]
    @test project["compat"]["PormG"] == nitro["compat"]["PormG"]
end
# What the precompile package loads, the host loads too, at the same versions (#1217).
host, beside = toml("examples", "pormg_app", "ShopHost"), toml("examples", "pormg_app", "ShopHost", "ShopHostPrecompile")
@test host["deps"]["ShopHostPrecompile"] == beside["uuid"]
@test all(((name, uuid),) -> name == "PrecompileTools" || host["deps"][name] == uuid, beside["deps"])
@test host["compat"]["SQLite"] == beside["compat"]["SQLite"]

# ShopModels has no Nitro source to repoint: it does not depend on Nitro.
example = copy_example("pormg_app", ("ShopHost", joinpath("ShopHost", "ShopHostPrecompile")))

script = """
    using Pkg
    Pkg.instantiate()

    using ShopHost, ShopModels, Nitro, Sockets, Test
    include(joinpath(pkgdir(ShopModels), "test", "runtests.jl"))
    include(joinpath(pkgdir(ShopHost), "test", "runtests.jl"))

    # And `main()` boots on a real port, on the copy's own `db/`.
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(server)[2])
    close(server)
    ENV["PORT"] = string(port)
    ShopHost.main(; host = "127.0.0.1", secure = false, async = true, show_banner = false, access_log = nothing)
    try
        sock = Sockets.connect("127.0.0.1", port)
        write(sock, "GET /api/products HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nConnection: close\\r\\n\\r\\n")
        answer = read(sock, String); close(sock)
        startswith(answer, "HTTP/1.1 200") && endswith(answer, "[]") || error("GET /api/products answered \$answer")
    finally
        terminate(ShopHost.app)
    end
    """

@test run_child(joinpath(example, "ShopHost"), script)
end
