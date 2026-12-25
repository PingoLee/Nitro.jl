@testitem "SPA History Mode" tags=[:core, :network] setup=[NitroCommon] begin

using Test
using HTTP
using Nitro
using Nitro: spafiles, GET

port = get_free_port()

# Read a response body WITHOUT consuming it. `String(::Vector{UInt8})` takes ownership and leaves
# the source vector empty, and since #221 the SPA fallback closes over ONE cached `Response` --
# every deep link resolves to the same object, so the second `String(...)` would see `""`. The
# fallback used to re-`read` index.html per request, which is precisely the cost #40 flagged and
# this mount no longer pays.
function bodystr(r)
    b = r.body
    b isa AbstractString        && return String(b)
    b isa AbstractVector{UInt8} && return String(copy(b))
    b isa Nitro.Core.Messages.RangeBody && return String(copy(b.data))
    return ""   # `EmptyBody` -- what a bare `Response(404)` carries
end

@testset "SPA History Mode Tests" begin
    # Create a temporary directory structure to simulate an SPA build
    test_dir = mktempdir()
    
    # Create an index.html file
    index_path = joinpath(test_dir, "index.html")
    write(index_path, "<h1>SPA Index</h1>")
    
    # Create some static assets
    assets_dir = joinpath(test_dir, "assets")
    mkdir(assets_dir)
    app_js_path = joinpath(assets_dir, "app.js")
    write(app_js_path, "console.log('App loaded');")
    
    css_js_path = joinpath(assets_dir, "style.css")
    write(css_js_path, "body { color: red; }")

    @testset "spafiles mounts assets and falls back to index" begin
        # Reset any existing state
        resetstate()
        
        # Mount the SPA folder
        spafiles(test_dir, "app")
        
        serve(port=port, async=true, show_banner=false)

        try
            # 1. Existing file request should return the exact file
            r_js = internalrequest(Request("GET", "/app/assets/app.js"))
            @test r_js.status == 200
            @test bodystr(r_js) == "console.log('App loaded');"
            
            # 2. Existing index.html
            r_idx = internalrequest(Request("GET", "/app/index.html"))
            @test r_idx.status == 200
            @test bodystr(r_idx) == "<h1>SPA Index</h1>"
            
            # 3. Requesting a non-existent file inside the SPA mount (e.g., deep linking /app/users/123)
            # This should FALL BACK to index.html
            r_fallback = internalrequest(Request("GET", "/app/users/123"))
            @test r_fallback.status == 200
            @test bodystr(r_fallback) == "<h1>SPA Index</h1>"
            
            # 4. Another random deep link
            r_fallback_2 = internalrequest(Request("GET", "/app/login"))
            @test r_fallback_2.status == 200
            @test bodystr(r_fallback_2) == "<h1>SPA Index</h1>"

            # 5. Check missing file outside of mount (should 404 naturally)
            r_outside = internalrequest(Request("GET", "/other/path"))
            @test r_outside.status == 404
            
        finally
            terminate()
            resetstate()
        end
    end

    @testset "spafiles without index.html issues warning and doesn't fallback" begin
        empty_dir = mktempdir()
        js_path = joinpath(empty_dir, "script.js")
        write(js_path, "alert(1);")
        
        resetstate()
        
        # This should log a warning about missing index.html, but still serve script.js
        spafiles(empty_dir, "empty")
        
        serve(port=port, async=true, show_banner=false)

        try
            # script is served
            r_script = internalrequest(Request("GET", "/empty/script.js"))
            @test r_script.status == 200
            
            # fallback does NOT happen (should 404 because no index.html exists to fallback to)
            r_missing = internalrequest(Request("GET", "/empty/missing"))
            @test r_missing.status == 404
        finally
            terminate()
            resetstate()
        end
    end

    @testset "spafiles returns route => filepath pairs, and the fallback serves that file" begin
        # #102: the mount's return value carries the file identity that `spafiles` used to re-derive
        # by `joinpath` in parallel with a route-name lookup. Pinning the FILE, not just the route
        # name, is the whole point -- a route name does not identify what produced it.
        resetstate()
        try
            mounted = spafiles(test_dir, "app")

            @test eltype(mounted) == Pair{String,String}
            @test ("/app/index.html" => index_path) ∈ mounted
            # An index.html also claims the bare directory route, and it names the SAME file.
            @test ("/app" => index_path) ∈ mounted
            @test ("/app/assets/app.js" => app_js_path) ∈ mounted

            # The history-mode catch-all is registered but is NOT a mounted file, so it has no
            # filepath to pair with and is deliberately absent from the return value.
            @test "/app/**" ∉ first.(mounted)

            # ...and it really is registered: only the fallback can answer this, and it must serve
            # the bytes of the file the mount decided on, not of a path derived alongside it.
            @test String(internalrequest(Request("GET", "/app/deep/link")).body) ==
                  read(index_path, String)
        finally
            resetstate()
        end
    end

    @testset "spafiles mounts at the router root" begin
        # `""` used to throw a BoundsError at the entry point (#93) -- that is what this testset
        # catches on the old code; the `"/"` case is a contract test that passed before too. The
        # deep link is the end-to-end check that `mountfolder` and the fallback still derive the
        # same prefix, which is the property that must not regress now that neither pre-strips.
        for mountdir in ("", "/")
            resetstate()
            try
                spafiles(test_dir, mountdir)

                @test internalrequest(Request("GET", "/assets/app.js")).status == 200
                @test String(internalrequest(Request("GET", "/index.html")).body) == "<h1>SPA Index</h1>"
                @test String(internalrequest(Request("GET", "/")).body) == "<h1>SPA Index</h1>"
                # The deep link can only resolve through the registered fallback.
                @test String(internalrequest(Request("GET", "/users/123")).body) == "<h1>SPA Index</h1>"
            finally
                resetstate()
            end
        end
    end

    @testset "spafiles fallback survives a non-canonical mountdir" begin
        # The root cases above cannot show a prefix disagreement, because both sides collapse to
        # nothing. A non-canonical *non-root* spelling is where `mountfolder` and the fallback
        # derivation would visibly diverge if they ever stopped sharing `mount_segments`.
        for mountdir in ("app", "/app", "app/", "/app/", " /app/ ")
            resetstate()
            try
                spafiles(test_dir, mountdir)

                @test internalrequest(Request("GET", "/app/assets/app.js")).status == 200
                @test String(internalrequest(Request("GET", "/app")).body) == "<h1>SPA Index</h1>"
                # Only the registered fallback can answer this.
                @test String(internalrequest(Request("GET", "/app/users/123")).body) == "<h1>SPA Index</h1>"
                @test internalrequest(Request("GET", "/elsewhere")).status == 404
            finally
                resetstate()
            end
        end
    end
end

end

@testitem "spafiles(…; except) leaves an API prefix to the router (#1169)" tags=[:core] setup=[NitroCommon] begin
using Nitro, Test

function shop(dir, mountdir = "/"; not_found = nothing, kwargs...)
    app = not_found === nothing ? App() : App(; not_found)
    base = strip(mountdir, '/') == "" ? "" : "/" * strip(mountdir, '/')
    urlpatterns(app, base * "/api", path("/things", (req) -> "things"; method = "GET"), path("/make", (req) -> "made"; method = "POST"))
    spafiles(app, dir, mountdir; kwargs...)
    return app
end
answer(app, method, target; kwargs...) = internalrequest(app, Request(method, target); kwargs...)
is_shell(resp) = resp.status == 200 && Nitro.text(resp) == "<h1>shell</h1>"

mktempdir() do dir
    write(joinpath(dir, "index.html"), "<h1>shell</h1>")
    mkdir(joinpath(dir, "api"))
    write(joinpath(dir, "api", "openapi.json"), "{}")
    app = shop(dir; except = ["/api"])

    @testset "a miss under the prefix is the router's: $method $target" for (method, target, status) in (
            ("GET", "/api/nope", 404), ("HEAD", "/api/nope", 404), ("POST", "/api/nope", 404),
            ("GET", "/api", 404), ("GET", "/api/", 404), ("GET", "/api/nope/", 404), ("GET", "/api/nope?x=/home", 404),
            ("GET", "/api/make", 405), ("HEAD", "/api/make", 405),
            # Another spelling of the prefix, and a segment no file can be named by.
            ("GET", "/%61pi/nope", 404), ("GET", "/api/a%2Fb", 404),
            # Refused before routing, with or without a mount.
            ("GET", "/api/%2e%2e/home", 400), ("GET", "/api/../home", 400), ("GET", "//api//nope", 400))
        resp = answer(app, method, target)
        @test resp.status == status
        @test !occursin("shell", Nitro.text(resp))
        status == 405 && @test Nitro.header(resp, "Allow") == "POST"
    end

    @testset "everything else is as without `except`" begin
        for target in ("/", "/home", "/apiary", "/apiary/x", "/api-docs", "/home/api", "/API/x")
            @test is_shell(answer(app, "GET", target))
        end
        @test answer(app, "HEAD", "/home").status == 200
        @test Nitro.text(answer(app, "GET", "/api/things")) == "things"
        @test Nitro.text(answer(app, "POST", "/api/make")) == "made"
        @test Nitro.text(answer(app, "GET", "/api/openapi.json")) == "{}"          # a mounted file
        @test answer(app, "GET", "/api/%zz").status == 400
        @test is_shell(answer(shop(dir), "GET", "/api/nope"))                      # the default
    end

    @testset "the app's own not_found, and route_missed" begin
        custom = shop(dir; except = ["/api"], not_found = Res.json(Dict("error" => "no route"); status = 404))
        @test Nitro.json(answer(custom, "GET", "/api/nope"))["error"] == "no route"
        missed = Bool[]
        spy = handle -> function (req)
            resp = handle(req)
            push!(missed, route_missed(req))
            return resp
        end
        answer(app, "GET", "/api/nope"; middleware = [spy])
        answer(app, "GET", "/home"; middleware = [spy])
        @test missed == [true, false]
    end

    @testset "a mount below the root, and several prefixes" begin
        nested = shop(dir, "/app"; except = ["/app/api/", "app/files/v1"])
        @test answer(nested, "GET", "/app/api/nope").status == 404
        @test answer(nested, "GET", "/app/files/v1/x").status == 404
        @test is_shell(answer(nested, "GET", "/app/files/v2"))
        @test is_shell(answer(nested, "GET", "/app"))
    end

    @testset "a path that cannot apply is refused" begin
        for (mountdir, entry) in (("/", "/"), ("/", ""), ("/app", "/api"), ("/app", "/app"), ("/", "/api/*"), ("/", "/a b"), ("/", "/.."))
            @test_throws ArgumentError spafiles(App(), dir, mountdir; except = [entry])
        end
        @test_throws "from the app's root" spafiles(App(), dir, "/app"; except = ["/api"])
    end
end
end

@testitem "spafiles(…; except) in an app served under a prefix (#1169)" tags=[:core, :network] setup=[NitroCommon] begin
using Nitro, Test, HTTP

mktempdir() do dir
    write(joinpath(dir, "index.html"), "<h1>shell</h1>")
    app = App()
    urlpatterns(app, "/api", path("/things", (req) -> "things"; method = "GET"))
    spafiles(app, dir, "/"; except = ["/api"])
    server = serve(app; prefix = "/shop", host = "127.0.0.1", port = 0, async = true, show_banner = false, access_log = nothing)
    try
        ask(method, target) = HTTP.request(method, "http://127.0.0.1:$(server.port)$target"; status_exception = false)
        @test ask("GET", "/shop/api/nope").status == 404
        @test ask("HEAD", "/shop/api/nope").status == 404
        @test ask("GET", "/shop/api/things").status == 200
        @test String(ask("GET", "/shop/home").body) == "<h1>shell</h1>"
    finally
        terminate(app)
    end
end
end
