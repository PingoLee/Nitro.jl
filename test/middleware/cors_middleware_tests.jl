@testitem "CORS middleware" tags=[:middleware, :network] setup=[NitroCommon] begin
using HTTP
using Nitro

port = get_free_port()
localhost = "http://$HOST:$port"

# ── Router-level CORS ──

urlpatterns("/cors",
    path("/hello", function() return "ok" end, methods=["GET", "OPTIONS"], middleware=[Cors()]),
)

urlpatterns("/customcors",
    path("/test", function() return "custom" end, methods=["GET", "OPTIONS"],
        middleware=[Cors(allowed_origins=["https://example.com"], allow_credentials=true, max_age=600)]),
)

urlpatterns("/extracors",
    path("/custom", function() return "custom headers" end, methods=["GET", "OPTIONS"],
        middleware=[Cors(extra_headers=["Access-Control-Expose-Headers" => "X-My-Header", "X-Test-Header" => "TestValue"])]),
)

# Multiple allowed origins — the middleware must echo the matching origin
urlpatterns("/multicors",
    path("/data", function() return "multi" end, methods=["GET", "OPTIONS"],
        middleware=[Cors(allowed_origins=["https://app.example.com", "https://admin.example.com"], allow_credentials=true)]),
)

serve(port=port, host=HOST, async=true, show_errors=false, show_banner=false, access_log=nothing)

@testset "CORS Middleware Tests" begin
    # Preflight OPTIONS request
    r = HTTP.request("OPTIONS", "$localhost/cors/hello")
    @test r.status == 200
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "*"
    @test HTTP.header(r, "Access-Control-Allow-Headers") == "*"
    @test occursin("GET", HTTP.header(r, "Access-Control-Allow-Methods"))
    @test occursin("POST", HTTP.header(r, "Access-Control-Allow-Methods"))
    @test occursin("OPTIONS", HTTP.header(r, "Access-Control-Allow-Methods"))

    # GET request includes CORS headers
    r = HTTP.get("$localhost/cors/hello")
    @test r.status == 200
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "*"
    @test HTTP.header(r, "Access-Control-Allow-Headers") == "*"
    @test occursin("GET", HTTP.header(r, "Access-Control-Allow-Methods"))

    # Single origin + credentials — echoes back the one origin, adds Vary
    r = HTTP.request("OPTIONS", "$localhost/customcors/test")
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "https://example.com"
    @test HTTP.header(r, "Access-Control-Allow-Credentials") == "true"
    @test HTTP.header(r, "Access-Control-Max-Age") == "600"
    @test HTTP.header(r, "Vary") == "Origin"

    # Custom CORS headers test
    r = HTTP.request("OPTIONS", "$localhost/extracors/custom")
    @test HTTP.header(r, "Access-Control-Expose-Headers") == "X-My-Header"
    @test HTTP.header(r, "X-Test-Header") == "TestValue"

    r = HTTP.get("$localhost/extracors/custom")
    @test HTTP.header(r, "Access-Control-Expose-Headers") == "X-My-Header"
    @test HTTP.header(r, "X-Test-Header") == "TestValue"
end

@testset "Multi-Origin CORS" begin
    # Matching origin is echoed back
    r = HTTP.request("OPTIONS", "$localhost/multicors/data",
        ["Origin" => "https://app.example.com"])
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "https://app.example.com"
    @test HTTP.header(r, "Access-Control-Allow-Credentials") == "true"
    @test HTTP.header(r, "Vary") == "Origin"

    # Second allowed origin works too
    r = HTTP.request("OPTIONS", "$localhost/multicors/data",
        ["Origin" => "https://admin.example.com"])
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "https://admin.example.com"

    # Non-matching origin — no Allow-Origin header
    r = HTTP.request("OPTIONS", "$localhost/multicors/data",
        ["Origin" => "https://evil.example.com"])
    @test HTTP.header(r, "Access-Control-Allow-Origin") == ""

    # GET with matching origin
    r = HTTP.get("$localhost/multicors/data",
        ["Origin" => "https://app.example.com"])
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "https://app.example.com"
    @test HTTP.header(r, "Vary") == "Origin"
end

@testset "Wildcard + Credentials is rejected at construction" begin
    # Reflecting an arbitrary Origin alongside credentials would let any site
    # make credentialed cross-origin requests, so this combination must throw
    # rather than silently echo the request Origin.
    @test_throws ArgumentError Cors(allowed_origins=["*"], allow_credentials=true)

    # Wildcard without credentials is still fine.
    @test Cors(allowed_origins=["*"], allow_credentials=false) isa Function

    # Credentials with explicit origins is fine.
    @test Cors(allowed_origins=["https://example.com"], allow_credentials=true) isa Function
end

terminate()

# ── Global CORS ──

urlpatterns("",
    path("/hello", function() return "ok" end, method="GET"),
)

serve(middleware=[Cors()], port=port, host=HOST, async=true, show_errors=false, show_banner=false, access_log=nothing)

@testset "Global CORS Tests" begin
    # Preflight OPTIONS request
    r = HTTP.request("OPTIONS", "$localhost/hello")
    @test r.status == 200
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "*"
    @test HTTP.header(r, "Access-Control-Allow-Headers") == "*"
    @test occursin("GET", HTTP.header(r, "Access-Control-Allow-Methods"))
    @test occursin("POST", HTTP.header(r, "Access-Control-Allow-Methods"))
    @test occursin("OPTIONS", HTTP.header(r, "Access-Control-Allow-Methods"))
end

terminate()

# ── Path-scoped global CORS ──

urlpatterns("",
    path("/open/data", function() return "open" end, method="GET"),
    path("/closed/data", function() return "closed" end, method="GET"),
    path("/api/v1/users", function() return "users" end, method="GET"),
)

# Exact-match allow-list + a prefix predicate, installed as a *global* middleware.
serve(middleware=[Cors(paths=["/open/data"])], port=port, host=HOST, async=true,
      show_errors=false, show_banner=false, access_log=nothing)

@testset "Path-scoped CORS (exact allow-list)" begin
    # In-scope path gets CORS headers...
    r = HTTP.get("$localhost/open/data")
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "*"

    r = HTTP.request("OPTIONS", "$localhost/open/data")
    @test r.status == 200
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "*"

    # ...out-of-scope path passes through with NO CORS headers
    r = HTTP.get("$localhost/closed/data")
    @test r.status == 200
    @test HTTP.header(r, "Access-Control-Allow-Origin") == ""

    # Query string is stripped before matching
    r = HTTP.get("$localhost/open/data?foo=bar")
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "*"
end

terminate()

serve(middleware=[Cors(paths = p -> startswith(p, "/api/"))], port=port, host=HOST,
      async=true, show_errors=false, show_banner=false, access_log=nothing)

@testset "Path-scoped CORS (predicate)" begin
    # Matches the /api/ prefix
    r = HTTP.get("$localhost/api/v1/users")
    @test HTTP.header(r, "Access-Control-Allow-Origin") == "*"

    # Does not match
    r = HTTP.get("$localhost/open/data")
    @test HTTP.header(r, "Access-Control-Allow-Origin") == ""
end

terminate()

end

@testitem "Cors matches origins as a browser sends them, and refuses the rest at construction (#1143)" tags=[:middleware, :network, :security] setup=[NitroCommon] begin
using Test
using Nitro

@testset "an origin that can never match, or is unsafe, is refused with what to write" begin
    for (origin, says) in ("https://app.example.com/" => "drop any trailing `/`",
                           "https://app.example.com/path" => "no path",
                           "capacitor://localhost/" => "drop any trailing `/`",
                           "app.example.com" => "no `scheme://`", "localhost:5173" => "no `scheme://`",
                           "" => "no `scheme://`",
                           " https://app.example.com" => "whitespace", "https://app.example.com " => "whitespace",
                           "tauri://local host" => "whitespace",
                           "https://*.example.com" => "a pattern never matches",
                           "wss://app.example.com" => "https", "https://" => "no host", "capacitor://" => "no host",
                           "https://a.example,https://b.example" => "host", "capacitor://a,b" => "host",
                           "://localhost" => "scheme", "1app://localhost" => "scheme")
        message = try Cors(allowed_origins = [origin]); "accepted" catch e; sprint(showerror, e) end
        @test startswith(message, "ArgumentError: Cors") && occursin(says, message)
        # The same entry among others is refused as well.
        @test_throws ArgumentError Cors(allowed_origins = ["https://ok.example", origin])
    end
    @test_throws r"any site can send"i Cors(allowed_origins = ["null"], allow_credentials = true)
    @test Cors(allowed_origins = ["null"]) isa Function
    @test Cors(allowed_origins = String[]) isa Function
end

ok(req) = Res.send("ok")
allowed(cors, lines...) = Nitro.header(cors(ok)(Request("GET", "/", collect(Pair{String, String}, lines))),
                                       "Access-Control-Allow-Origin")

@testset "one canonical form, and the browser's own text in the answer" begin
    for listed in (["HTTPS://App.Example.com:443"], ["HTTPS://App.Example.com:443", "https://b.example"])
        cors = Cors(allowed_origins = listed, allow_credentials = true)
        @test allowed(cors, "Origin" => "https://app.example.com") == "https://app.example.com"
        for other in ("http://app.example.com", "https://app.example.com:8443", "https://app.example.com.evil.example",
                      "https://evil.example", "null", "", "https://app.example.com/", String(UInt8['h', 0xff]),
                      "https://" * String(UInt8[0xff]) * ".example", "tauri://" * String(UInt8[0xff]))
            @test allowed(cors, "Origin" => other) == ""
        end
    end
    @test allowed(Cors(allowed_origins = ["http://localhost:80"]), "Origin" => "http://localhost") == "http://localhost"
    @test allowed(Cors(allowed_origins = ["null"]), "Origin" => "null") == "null"
end

@testset "app shells" begin
    shells = ["capacitor://localhost", "tauri://localhost", "ionic://localhost", "file://",
              "chrome-extension://abcdefghijklmnopabcdefghijklmnop"]
    cors = Cors(allowed_origins = shells, allow_credentials = true)
    for shell in shells
        @test allowed(cors, "Origin" => shell) == shell
    end
    @test allowed(cors, "Origin" => "capacitor://evil") == ""
    @test allowed(cors, "Origin" => "http://localhost") == ""
    @test allowed(Cors(allowed_origins = ["Capacitor://localhost"]), "Origin" => "capacitor://localhost") ==
          "capacitor://localhost"
end

@testset "over a socket: a preflight, and more than one Origin line" begin
    app = App()
    urlpatterns(app, "", path("/data", ok; method = "GET"))
    port = get_free_port()
    good, evil = "Origin: https://app.example.com", "Origin: https://evil.example"
    for origins in (["https://app.example.com"], ["https://app.example.com", "https://b.example"])
        serve(app; port, host = HOST, async = true, show_banner = false, show_errors = false, access_log = nothing,
              middleware = [Cors(allowed_origins = origins, allow_credentials = true)])
        try
            answer(method, lines...) = lowercase(raw_exchange(port, [
                "$method /data HTTP/1.1\r\nHost: x\r\nConnection: close\r\n" * join(l * "\r\n" for l in lines) * "\r\n"]))
            for method in ("OPTIONS", "GET")
                @test occursin("access-control-allow-origin: https://app.example.com\r\n", answer(method, good))
                for lines in ((evil,), (good, "X-Pad: 1", evil), (evil, "X-Pad: 1", good), (good, evil), (good, good))
                    reply = answer(method, lines...)
                    @test startswith(reply, "http/1.1 200") && !occursin("access-control-allow-origin", reply)
                    @test occursin("vary: origin", reply)
                end
            end
        finally
            terminate(app)
        end
    end
end
end
