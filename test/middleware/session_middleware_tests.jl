@testitem "Session middleware" tags=[:middleware] setup=[NitroCommon] begin
using HTTP
using Dates
using Nitro: SessionMiddleware, GET, set_cookie!, CookieConfig
using Nitro.Core.Types: MemoryStore, SessionPayload
using Nitro.Core.Cookies: storesession!, prunesessions!

@testset "SessionMiddleware" begin

    @testset "session creation on first write" begin
        # Create a dedicated store for testing
        store = MemoryStore{String, Dict{String,Any}}()

        # Create the middleware
        mw = SessionMiddleware(
            cookie_name="test_session",
            max_age=3600,
            store=store,
        ).middleware

        # A handler that finds an empty session and writes to it. Writing is what creates the
        # session since #317; the read-only case is the next testset.
        handler = function(req::Request)
            session = getsession(req)
            @test !isnothing(session)       # session should be injected
            @test session isa Dict{String,Any}
            @test isempty(session)           # new session should be empty
            session["visited"] = true
            return Response(200, "OK")
        end

        # Compose middleware with handler
        wrapped = mw(handler)
        
        # Create a request without any session cookie
        req = Request("GET", "/test")
        response = wrapped(req)
        
        @test response.status == 200
        
        # Should have a Set-Cookie header (new session)
        set_cookie_headers = filter(h -> lowercase(h.first) == "set-cookie", response.headers)
        @test length(set_cookie_headers) >= 1
        @test occursin("test_session=", set_cookie_headers[1].second)
        @test occursin("HttpOnly", set_cookie_headers[1].second)
        @test occursin("Secure", set_cookie_headers[1].second)
        @test occursin("SameSite=Lax", set_cookie_headers[1].second)
        @test length(store.data) == 1
    end

    # #317. This used to be the first half of the testset above, asserting the OPPOSITE: a
    # read-only first request got a `Set-Cookie` and a 24 h stored session. That expectation
    # encoded the defect -- every cookieless request (a health check, a static file) stored a
    # session, growing `MemoryStore` without bound and costing a PormG store an INSERT each.
    # Django (`request.session.modified`) and express-session (`saveUninitialized: false`) both
    # save a new session only once it is used; that is the behaviour asserted now.
    @testset "a new session nobody writes is not saved (#317)" begin
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="lazy_session", max_age=3600, store=store).middleware

        seen_id = Ref{Any}(nothing)
        handler = mw(function (req::Request)
            seen_id[] = Nitro.Core._state(req).session_id      # an id exists for the whole request...
            _ = get(getsession(req), "user_id", nothing)
            return Response(200, "OK")
        end)

        for _ in 1:50                                 # a cookieless health-check loop
            response = handler(Request("GET", "/health"))
            @test response.status == 200
            @test isempty(filter(h -> lowercase(h.first) == "set-cookie", response.headers))
        end
        @test seen_id[] isa String
        @test length(store.data) == 0                 # ...but nothing was stored
    end

    @testset "`:session_modified` saves a new session and refreshes an existing one (#317)" begin
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="pinned", max_age=3600, store=store, secure=false).middleware
        pin = mw(function (req::Request)
            Nitro.Core._state(req).session_modified = true
            return Response(200, "OK")
        end)

        # New and still empty, but marked: saved, and the cookie is set.
        response = pin(Request("GET", "/"))
        sid = String(match(r"pinned=([^;]+)", Nitro.header(response, "Set-Cookie")).captures[1])
        @test Base.get(store, sid, nothing).data == Dict{String,Any}()

        # Existing and unchanged, but marked: written back, which moves its expiry forward.
        lock(store.lock) do
            store.data[sid] = SessionPayload(Dict{String,Any}(), Dates.now(Dates.UTC) + Dates.Second(5), Dates.now(Dates.UTC))
        end
        response = pin(Request("GET", "/", ["Cookie" => "pinned=$sid"]))
        @test occursin("pinned=$sid", Nitro.header(response, "Set-Cookie"))
        @test Base.get(store, sid, nothing).expires > Dates.now(Dates.UTC) + Dates.Second(3000)
        # The update path marks its response private too, not only the insert path.
        @test Nitro.header(response, "Cache-Control") == "private"
        @test Nitro.header(response, "Vary") == "Cookie"
    end

    @testset "a response that sets the session cookie is never publicly cacheable (#317)" begin
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="cache_session", max_age=3600, store=store, secure=false).middleware

        headers_of(res, name) = [h.second for h in res.headers if lowercase(h.first) == lowercase(name)]
        writing(headers) = mw(function (req::Request)
            getsession(req)["seen"] = true
            return Response(200, headers, "asset")
        end)

        # The issue's case: an immutable static asset under a global SessionMiddleware.
        immutable = ["Cache-Control" => "public, max-age=31536000, immutable"]
        res = writing(immutable)(Request("GET", "/app.js"))
        @test headers_of(res, "Cache-Control") == ["private, max-age=31536000, immutable"]
        @test headers_of(res, "Vary") == ["Cookie"]

        # No Cache-Control at all: `private` is added, not left to a heuristic freshness guess.
        res = writing(Pair{String,String}[])(Request("GET", "/"))
        @test headers_of(res, "Cache-Control") == ["private"]

        # An existing `Vary` is kept and `Cookie` is added beside it; one naming it already, or
        # `*`, is left alone. Same for a response already `private` or `no-store`.
        res = writing(["Vary" => "Origin"])(Request("GET", "/"))
        @test sort(headers_of(res, "Vary")) == ["Cookie", "Origin"]
        res = writing(["Vary" => "Accept-Encoding, cookie", "Cache-Control" => "no-store"])(Request("GET", "/"))
        @test headers_of(res, "Vary") == ["Accept-Encoding, cookie"]
        @test headers_of(res, "Cache-Control") == ["no-store"]
        res = writing(["Vary" => "*", "Cache-Control" => "private, max-age=60"])(Request("GET", "/"))
        @test headers_of(res, "Vary") == ["*"]
        @test headers_of(res, "Cache-Control") == ["private, max-age=60"]

        # Directive names are case-insensitive, and several `Cache-Control` lines are one list:
        # they collapse into a single private line, with `public` gone from wherever it was.
        # The `X-Other` between them is load-bearing: HTTP.jl merges ADJACENT same-name headers
        # into one entry when it builds a response, so without it the middleware would only
        # ever see one line.
        res = writing(["Cache-Control" => "PUBLIC, max-age=60"])(Request("GET", "/"))
        @test headers_of(res, "Cache-Control") == ["private, max-age=60"]
        two_lines = ["Cache-Control" => "max-age=60", "X-Other" => "1", "Cache-Control" => "public, immutable"]
        @test count(h -> lowercase(h.first) == "cache-control", Response(200, two_lines, "").headers) == 2
        res = writing(two_lines)(Request("GET", "/"))
        @test headers_of(res, "Cache-Control") == ["private, max-age=60, immutable"]

        # A `private` inside a quoted argument is not the directive, and a qualified `private="…"`
        # still lets a shared cache store the cookie (#697).
        res = writing(["Cache-Control" => "public, no-cache=\"a, private, b\""])(Request("GET", "/"))
        @test headers_of(res, "Cache-Control") == ["private, no-cache=\"a, private, b\""]
        res = writing(["Cache-Control" => "public, private=\"X-Debug\", max-age=60"])(Request("GET", "/"))
        @test headers_of(res, "Cache-Control") == ["private, max-age=60"]

        # The rotation path too: a handler-driven `regenerate_session!` on an existing session.
        sid0 = String(match(r"cache_session=([^;]+)",
                            Nitro.header(writing(Pair{String,String}[])(Request("GET", "/")), "Set-Cookie")).captures[1])
        rotating = mw(function (req::Request)
            Nitro.regenerate_session!(req, store; ttl=3600)
            return Response(200, ["Cache-Control" => "public, max-age=60"], "rotated")
        end)
        res = rotating(Request("GET", "/", ["Cookie" => "cache_session=$sid0"]))
        @test occursin("cache_session=", Nitro.header(res, "Set-Cookie"))     # a cookie IS set...
        @test !occursin("cache_session=$sid0", Nitro.header(res, "Set-Cookie"))   # ...for the new id
        @test headers_of(res, "Cache-Control") == ["private, max-age=60"]
        @test headers_of(res, "Vary") == ["Cookie"]

        # A response that sets NO session cookie is not touched: an existing visitor reading a
        # public asset keeps it publicly cacheable.
        sid = String(match(r"cache_session=([^;]+)",
                           Nitro.header(writing(immutable)(Request("GET", "/")), "Set-Cookie")).captures[1])
        reader = mw(req -> Response(200, immutable, "asset"))
        # The visitor's FIRST request back confirms the new anonymous session (#440): one write,
        # whose response carries the session cookie and is therefore private like any other.
        # Every request after that is the "existing visitor" this testset is about.
        res = reader(Request("GET", "/app.js", ["Cookie" => "cache_session=$sid"]))
        @test occursin("cache_session=$sid", Nitro.header(res, "Set-Cookie"))
        @test headers_of(res, "Cache-Control") == ["private, max-age=31536000, immutable"]
        res = reader(Request("GET", "/app.js", ["Cookie" => "cache_session=$sid"]))
        @test isempty(Nitro.header(res, "Set-Cookie"))
        @test headers_of(res, "Cache-Control") == ["public, max-age=31536000, immutable"]
        @test isempty(headers_of(res, "Vary"))

        # And the rewrite happens on the middleware's OWN copy: a shared `const` response the
        # handler returns is not mutated (nitro-core §4).
        shared = Response(200, ["Cache-Control" => "public, max-age=60"], "shared")
        res = mw(function (req::Request)
            getsession(req)["x"] = 1
            return shared
        end)(Request("GET", "/"))
        @test headers_of(res, "Cache-Control") == ["private, max-age=60"]
        @test headers_of(shared, "Cache-Control") == ["public, max-age=60"]
        @test isempty(headers_of(shared, "Vary"))
    end

    @testset "session cookie attributes are configurable" begin
        store = MemoryStore{String, Dict{String,Any}}()

        mw = SessionMiddleware(
            cookie_name="dev_session",
            max_age=3600,
            store=store,
            secure=false,
            httponly=false,
            samesite="Strict"
        ).middleware

        handler = function(req::Request)
            getsession(req)["mode"] = "dev"
            return Response(200, "OK")
        end

        response = mw(handler)(Request("GET", "/test"))

        @test response.status == 200

        set_cookie_headers = filter(h -> lowercase(h.first) == "set-cookie", response.headers)
        @test length(set_cookie_headers) == 1

        cookie_header = set_cookie_headers[1].second
        @test occursin("dev_session=", cookie_header)
        @test !occursin("HttpOnly", cookie_header)
        @test !occursin("Secure", cookie_header)
        @test occursin("SameSite=Strict", cookie_header)
    end

    @testset "session data modification" begin
        store = MemoryStore{String, Dict{String,Any}}()

        mw = SessionMiddleware(
            cookie_name="mod_session",
            max_age=3600,
            store=store,
        ).middleware

        # Handler that sets session data
        set_handler = function(req::Request)
            getsession(req)["user_id"] = 42
            getsession(req)["username"] = "testuser"
            return Response(200, "set")
        end

        wrapped_set = mw(set_handler)
        req1 = Request("GET", "/set")
        response1 = wrapped_set(req1)

        @test response1.status == 200

        # Extract the session ID from Set-Cookie header
        set_cookie_headers = filter(h -> lowercase(h.first) == "set-cookie", response1.headers)
        @test length(set_cookie_headers) >= 1
        
        cookie_str = set_cookie_headers[1].second
        session_id = String(match(r"mod_session=([^;]+)", cookie_str).captures[1])

        # Verify the data was stored in the MemoryStore
        payload = Base.get(store, session_id, nothing)
        @test !isnothing(payload)
        @test payload.data["user_id"] == 42
        @test payload.data["username"] == "testuser"
    end

    @testset "session middleware preserves existing Set-Cookie headers" begin
        store = MemoryStore{String, Dict{String,Any}}()

        mw = SessionMiddleware(
            cookie_name="stacked_session",
            max_age=3600,
            store=store,
            secure=false,
        ).middleware

        handler = function(req::Request)
            response = Response(200, "OK")
            set_cookie!(App(), response, "flash", "saved"; encrypted=false, secure=false)
            getsession(req)["user_id"] = 42
            return response
        end

        response = mw(handler)(Request("GET", "/stacked"))
        set_cookie_headers = [header.second for header in response.headers if lowercase(header.first) == "set-cookie"]

        @test length(set_cookie_headers) == 2
        @test any(occursin("flash=saved", header) for header in set_cookie_headers)
        @test any(occursin("stacked_session=", header) for header in set_cookie_headers)
    end

    @testset "existing authenticated session rotates session id" begin
        store = MemoryStore{String, Dict{String,Any}}()
        original_session_id = "anon-session-id"
        storesession!(store, original_session_id, Dict{String,Any}("cart" => [1, 2]); ttl=3600)

        mw = SessionMiddleware(
            cookie_name="auth_session",
            max_age=3600,
            store=store,
            secure=false,
        ).middleware

        handler = function(req::Request)
            getsession(req)["user_id"] = 99
            return Response(200, "OK")
        end

        response = mw(handler)(Request("GET", "/login", ["Cookie" => "auth_session=$original_session_id"]))
        cookie_header = Nitro.header(response, "Set-Cookie")
        rotated_session_id = String(match(r"auth_session=([^;]+)", cookie_header).captures[1])

        @test rotated_session_id != original_session_id
        @test Base.get(store, original_session_id, nothing) === nothing

        payload = Base.get(store, rotated_session_id, nothing)
        @test !isnothing(payload)
        @test payload.data["user_id"] == 99
        @test payload.data["cart"] == [1, 2]
    end

    @testset "session retrieval on subsequent request" begin
        store = MemoryStore{String, Dict{String,Any}}()

        # Pre-populate the store with a session
        session_id = "test-session-id-12345"
        session_data = Dict{String,Any}("user_id" => 99, "role" => "admin")
        storesession!(store, session_id, session_data; ttl=3600)

        mw = SessionMiddleware(
            cookie_name="retrieve_session",
            max_age=3600,
            store=store,
        ).middleware

        # Handler that reads the session
        read_handler = function(req::Request)
            session = getsession(req)
            @test session["user_id"] == 99
            @test session["role"] == "admin"
            # Note: SessionMiddleware populates the session, not the user (getuser stays nothing)
            return Response(200, "read")
        end

        wrapped_read = mw(read_handler)
        
        # Create a request with the session cookie
        req = Request("GET", "/read", ["Cookie" => "retrieve_session=$session_id"])
        response = wrapped_read(req)
        
        @test response.status == 200
    end

    @testset "expired session creates new session" begin
        store = MemoryStore{String, Dict{String,Any}}()

        # Add an expired session
        expired_id = "expired-session-id"
        expired_data = Dict{String,Any}("old" => true)
        # Store with a past expiry
        lock(store.lock) do
            store.data[expired_id] = SessionPayload(expired_data, Dates.now(Dates.UTC) - Dates.Second(10), Dates.now(Dates.UTC))
        end

        mw = SessionMiddleware(
            cookie_name="exp_session",
            max_age=3600,
            store=store,
        ).middleware

        # Handler checks session is fresh (empty), then writes to it -- a new session is saved
        # only once it is used (#317).
        handler = function(req::Request)
            session = getsession(req)
            @test isempty(session)  # expired session should yield a new empty session
            session["fresh"] = true
            return Response(200, "fresh")
        end

        wrapped = mw(handler)
        req = Request("GET", "/test", ["Cookie" => "exp_session=$expired_id"])
        response = wrapped(req)

        @test response.status == 200

        # Should have a new Set-Cookie (different session ID)
        set_cookie_headers = filter(h -> lowercase(h.first) == "set-cookie", response.headers)
        @test length(set_cookie_headers) >= 1
        @test !occursin(expired_id, set_cookie_headers[1].second)
    end

    @testset "unmodified session not re-saved" begin
        store = MemoryStore{String, Dict{String,Any}}()

        session_id = "unchanged-session-id"
        session_data = Dict{String,Any}("key" => "value")
        storesession!(store, session_id, session_data; ttl=3600)

        mw = SessionMiddleware(
            cookie_name="nomod_session",
            max_age=3600,
            store=store,
        ).middleware

        # Handler that doesn't modify the session
        handler = function(req::Request)
            _ = getsession(req)  # read but don't modify
            return Response(200, "no-change")
        end

        wrapped = mw(handler)
        req = Request("GET", "/test", ["Cookie" => "nomod_session=$session_id"])
        response = wrapped(req)

        @test response.status == 200

        # Should NOT have a Set-Cookie header (session not modified, not new)
        set_cookie_headers = filter(h -> lowercase(h.first) == "set-cookie", response.headers)
        @test length(set_cookie_headers) == 0
    end

    @testset "custom session store backend" begin
        # 1. Define a custom store
        struct MockStore{K,V} <: Nitro.Core.Types.AbstractSessionStore{K,V}
            data::Dict{K, SessionPayload{V}}
            MockStore{K,V}() where {K,V} = new{K,V}(Dict{K, SessionPayload{V}}())
        end

        # 2. Implement the interface
        function Base.get(store::MockStore, key, default)
            return Base.get(store.data, key, default)
        end
        function Nitro.Core.Cookies.storesession!(store::MockStore{K,V}, key::K, val::V; ttl::Int=3600) where {K,V}
            store.data[key] = SessionPayload(val, Dates.now(Dates.UTC) + Dates.Second(ttl), Dates.now(Dates.UTC))
        end
        function Nitro.Core.Cookies.prunesessions!(store::MockStore)
            current_time = Dates.now(Dates.UTC)
            for (k,v) in store.data
                if Nitro.Types.is_expired(v, current_time)
                    delete!(store.data, k)
                end
            end
        end

        store = MockStore{String, Dict{String,Any}}()

        mw = SessionMiddleware(
            cookie_name="custom_session",
            store=store,
        ).middleware

        handler = function(req::Request)
            getsession(req)["custom_backend"] = true
            return Response(200, "custom")
        end

        wrapped = mw(handler)
        req = Request("GET", "/custom")
        response = wrapped(req)

        @test response.status == 200
        
        # Verify it went into our custom store
        @test length(store.data) == 1
        payload = first(values(store.data))
        @test payload.data["custom_backend"] == true
    end

    # ── #339: no `secret_key` ────────────────────────────────────────────────
    #
    # The keyword was accepted and never used: the id cookie was always written and read raw, so a
    # caller passing one believed the session cookie was protected by it when nothing was.
    @testset "SessionMiddleware takes no secret_key (#339)" begin
        key = "k" ^ 32
        @test_throws MethodError SessionMiddleware(store = MemoryStore(), secret_key = key)

        # The same no-op smuggled in through a whole `config` is refused, not ignored -- and the
        # message explains why without echoing the key.
        err = try
            SessionMiddleware(store = MemoryStore(), config = CookieConfig(secret_key = key, secure = false))
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("#339", err.msg) && !occursin(key, err.msg)

        # A config without a key is fine, and the cookie is what it always was: the raw id.
        store = MemoryStore()
        mw = SessionMiddleware(store = store, cookie_name = "plain",
                               config = CookieConfig(secure = false)).middleware
        res = mw(req -> (getsession(req)["x"] = 1; Response(200, "ok")))(Request("GET", "/"))
        sid = String(match(r"plain=([^;]+)", Nitro.header(res, "Set-Cookie")).captures[1])
        @test Base.get(store, sid, nothing) !== nothing
    end

    # ── #318: concurrent requests on one session ─────────────────────────────
    #
    # Both interleavings are replayed DETERMINISTICALLY by running the second request to
    # completion from inside the first one's handler -- that is exactly the order the race
    # produces, without depending on a scheduler to produce it.
    @testset "a write to a session a concurrent logout deleted is dropped (#318)" begin
        store = MemoryStore()
        stolen = "stolen-session-id"
        storesession!(store, stolen, Dict{String,Any}("user_id" => 42); ttl=3600)

        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware

        # B: the documented logout -- clear the payload, then rotate the id.
        logout = mw(function (req::Request)
            empty!(getsession(req))
            Nitro.regenerate_session!(req, store; ttl=3600)
            return Response(200, "bye")
        end)

        logout_response = Ref{Response}()
        # A: a slow request on the same session, still running when B logs out, that then writes
        # to the session (a flash message after an upload, in the issue's words).
        slow = mw(function (req::Request)
            logout_response[] = logout(Request("POST", "/logout", ["Cookie" => "sid=$stolen"]))
            getsession(req)["flash"] = "upload done"
            return Response(200, "uploaded")
        end)

        response = slow(Request("POST", "/upload", ["Cookie" => "sid=$stolen"]))
        @test response.status == 200

        # The logged-out session stays dead: not re-created in the store, and not handed back to
        # the browser. Before #318 both happened -- the upsert re-created `stolen` with
        # `user_id = 42` and the response re-set `sid=stolen`, logging the browser back in.
        @test Base.get(store, stolen, nothing) === nothing
        @test isempty(filter(h -> lowercase(h.first) == "set-cookie", response.headers))

        # B's own outcome is untouched: a fresh, empty session under a new id.
        fresh = String(match(r"sid=([^;]+)", Nitro.header(logout_response[], "Set-Cookie")).captures[1])
        @test fresh != stolen
        @test Base.get(store, fresh, nothing).data == Dict{String,Any}()
    end

    # ── #361: the same race, through the ROTATION path ─────────────────────────
    #
    # #318 closed the plain write-back. A request that ROTATES after the logout -- an explicit
    # `regenerate_session!` (the docs recommend it on any privilege change), or `rotate_on_auth`
    # on a user switch -- used to copy the logged-out session into a fresh id, and the middleware
    # handed the client that new cookie: the browser was logged back in as `user_id = 42`.
    @testset "a rotation after a concurrent logout revives nothing (#361)" begin
        for (label, rotate!) in (
                "explicit regenerate_session!" =>
                    (req, store) -> Nitro.regenerate_session!(req, store; ttl=3600),
                "rotate_on_auth on a user switch" =>
                    (req, store) -> (getsession(req)["user_id"] = 43; nothing))
            @testset "$label" begin
                store = MemoryStore()
                stolen = "stolen-session-id"
                storesession!(store, stolen, Dict{String,Any}("user_id" => 42); ttl=3600)

                mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware

                logout = mw(function (req::Request)
                    empty!(getsession(req))
                    Nitro.regenerate_session!(req, store; ttl=3600)
                    return Response(200, "bye")
                end)

                logout_response = Ref{Response}()
                # A loaded `stolen` (user_id = 42); B logs out before A rotates.
                slow = mw(function (req::Request)
                    logout_response[] = logout(Request("POST", "/logout", ["Cookie" => "sid=$stolen"]))
                    rotate!(req, store)
                    return Response(200, "rotated")
                end)

                response = slow(Request("POST", "/elevate", ["Cookie" => "sid=$stolen"]))
                @test response.status == 200

                # No cookie for any id: neither `stolen` nor a fresh one carrying its data.
                @test isempty(filter(h -> lowercase(h.first) == "set-cookie", response.headers))

                # The only session left is B's fresh, empty one. Nothing carries user 42 (or the
                # user A switched to) -- before #361 a second row did, under the rotated id.
                fresh = String(match(r"sid=([^;]+)", Nitro.header(logout_response[], "Set-Cookie")).captures[1])
                @test collect(keys(store.data)) == [fresh]
                @test Base.get(store, fresh, nothing).data == Dict{String,Any}()
            end
        end
    end

    @testset "a rotation that wins keeps the handler's later writes (#361)" begin
        # The rotated id is written back update-only, so what the handler changed AFTER rotating
        # still lands -- the row exists, because `rotate_session!` just made it.
        store = MemoryStore()
        storesession!(store, "S", Dict{String,Any}("user_id" => 42); ttl=3600)
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware
        res = mw(function (req::Request)
            Nitro.regenerate_session!(req, store; ttl=3600)
            getsession(req)["elevated"] = true
            return Response(200, "ok")
        end)(Request("POST", "/sudo", ["Cookie" => "sid=S"]))
        rotated = String(match(r"sid=([^;]+)", Nitro.header(res, "Set-Cookie")).captures[1])
        @test rotated != "S"
        @test Base.get(store, "S", nothing) === nothing
        @test Base.get(store, rotated, nothing).data == Dict{String,Any}("user_id" => 42, "elevated" => true)
    end

    @testset "same-session requests do not share nested values (#318)" begin
        store = MemoryStore()
        sid = "shared-cart-session"
        storesession!(store, sid, Dict{String,Any}("cart" => [1]); ttl=3600)

        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware
        add_to_cart(item) = mw(function (req::Request)
            push!(getsession(req)["cart"], item)       # the docs' cart pattern, mutating in place
            return Response(200, "added")
        end)

        seen_by_first = Ref{Vector{Int}}()
        first_request = mw(function (req::Request)
            cart = getsession(req)["cart"]
            add_to_cart(2)(Request("GET", "/add", ["Cookie" => "sid=$sid"]))
            # A shallow copy on load made this the SAME vector the other request just pushed to.
            seen_by_first[] = copy(cart)
            return Response(200, "read")
        end)

        first_request(Request("GET", "/cart", ["Cookie" => "sid=$sid"]))
        @test seen_by_first[] == [1]
        @test Base.get(store, sid, nothing).data["cart"] == [1, 2]
    end

    # A smoke test, not the pin: the two testsets above are what fail against the unpatched code.
    # On one thread this cannot race at all; under `-t 2` (CI runs both) the shallow copy it
    # replaced threw `ConcurrencyViolationError`/`UndefRefError` in the audit's reproduction.
    # Lost appends remain possible and correct -- a session is last-writer-wins -- so only
    # integrity is asserted.
    @testset "concurrent cart appends on one session stay well-formed (#318)" begin
        store = MemoryStore()
        sid = "hammered-session"
        storesession!(store, sid, Dict{String,Any}("cart" => Int[]); ttl=3600)

        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware
        handler = mw(function (req::Request)
            cart = get(getsession(req), "cart", Int[])
            push!(cart, parse(Int, Nitro.header(req, "X-Item")))
            getsession(req)["cart"] = cart
            return Response(200, "ok")
        end)

        tasks = [Threads.@spawn handler(Request("GET", "/add",
                     ["Cookie" => "sid=$sid", "X-Item" => string(i)])) for i in 1:500]
        statuses = [fetch(t).status for t in tasks]
        @test all(==(200), statuses)

        cart = Base.get(store, sid, nothing).data["cart"]
        @test cart isa Vector{Int}
        @test allunique(cart)
        @test all(in(1:500), cart)
    end

    # ── #171: no implicit process-global store ────────────────────────────────
    #
    # `const DEFAULT_STORE = MemoryStore{String, Dict{String,Any}}()` used to be the `store`
    # default, so every `SessionMiddleware()` in the process shared one session table.
    #
    # What pins #171 is the `@test_throws` pair: restore the const and the default kwarg and
    # those two fail, because the call succeeds. NOTE: the isolation block at the end passes
    # under the old design too -- it hands both middlewares an explicit store, so its outcome
    # never depended on whether a default existed. It is regression cover for explicit-store
    # isolation, not a demonstration of the defect.
    # ── #362: absolute lifetime ──────────────────────────────────────────────
    #
    # Every write-back slid the expiry, so a session in use never ended and a stolen id stayed
    # valid for as long as the thief kept using it. Sessions are staged with a chosen `created`
    # directly in the store rather than waited out.
    seed!(store, sid, data; created, expires = Dates.now(Dates.UTC) + Dates.Hour(1)) =
        lock(store.lock) do
            store.data[sid] = SessionPayload(data, expires, created)
        end
    cookie_of(res, name) = (m = match(Regex("$name=([^;]+)"), Nitro.header(res, "Set-Cookie"));
                            m === nothing ? nothing : String(m.captures[1]))
    max_age_of(res) = parse(Int, match(r"Max-Age=(\d+)", Nitro.header(res, "Set-Cookie")).captures[1])

    @testset "the default cap is seven days (#362)" begin
        @test Nitro.Core.Middleware.SessionMiddleware_.DEFAULT_ABSOLUTE_MAX_AGE == 7 * 86400
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        reader = mw(req -> Response(200, string(get(getsession(req), "user_id", "none"))))

        # Just inside: served, however long ago it was created.
        seed!(store, "young", Dict{String,Any}("user_id" => 1);
              created = Dates.now(Dates.UTC) - Dates.Day(7) + Dates.Minute(5))
        @test String(reader(Request("GET", "/", ["Cookie" => "sid=young"])).body) == "1"

        # Just past: absent, although its sliding expiry is an hour away.
        seed!(store, "old", Dict{String,Any}("user_id" => 2);
              created = Dates.now(Dates.UTC) - Dates.Day(7) - Dates.Second(1))
        @test String(reader(Request("GET", "/", ["Cookie" => "sid=old"])).body) == "none"
    end

    @testset "a session past its absolute lifetime is refused and removed (#362)" begin
        store = MemoryStore()
        seed!(store, "stolen", Dict{String,Any}("user_id" => 42);
              created = Dates.now(Dates.UTC) - Dates.Day(8))
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware

        res = mw(function (req::Request)
            @test isempty(getsession(req))            # absent, like an expired session
            getsession(req)["fresh"] = true
            return Response(200, "ok")
        end)(Request("GET", "/", ["Cookie" => "sid=stolen"]))

        fresh = cookie_of(res, "sid")
        @test fresh !== nothing && fresh != "stolen"
        # Removed, not merely refused: the readers that bypass the middleware check only
        # `expires`, and this row's expiry was still an hour away.
        @test Base.get(store, "stolen", nothing) === nothing
        @test Nitro.Core.Types.get_session(store, "stolen") === nothing
        @test Base.get(store, fresh, nothing).data == Dict{String,Any}("fresh" => true)
    end

    @testset "writes never let the expiry pass the absolute deadline (#362)" begin
        store = MemoryStore()
        cap = 7 * 86400
        born = Dates.now(Dates.UTC) - Dates.Second(cap - 100)   # 100 s of lifetime left
        seed!(store, "S", Dict{String,Any}("user_id" => 1); created = born)
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware

        res = mw(req -> (getsession(req)["n"] = 1; Response(200, "ok")))(
            Request("GET", "/", ["Cookie" => "sid=S"]))

        payload = Base.get(store, "S", nothing)
        deadline = born + Dates.Second(cap)
        # Clamped to the deadline -- not `max_age` (an hour) from now -- and `created` kept.
        @test deadline - Dates.Second(5) <= payload.expires <= deadline
        @test payload.created == born
        @test 95 <= max_age_of(res) <= 100
        # So a reader that never passes through the middleware -- `get_session`, the `Session{T}`
        # extractor, `session_user_validator` -- refuses it at the deadline through `is_expired`.
        @test Nitro.Types.is_expired(payload, deadline)

        # A new session gets `min(max_age, absolute_max_age)`.
        short = SessionMiddleware(cookie_name="sid", max_age=3600, absolute_max_age=60,
                                  store=store, secure=false).middleware
        res = short(req -> (getsession(req)["n"] = 1; Response(200, "ok")))(Request("GET", "/"))
        @test max_age_of(res) == 60
        @test Base.get(store, cookie_of(res, "sid"), nothing).expires <= Dates.now(Dates.UTC) + Dates.Second(60)
    end

    @testset "rotation carries the creation instant (#362)" begin
        store = MemoryStore()
        born = Dates.now(Dates.UTC) - Dates.Day(3)
        seed!(store, "anon", Dict{String,Any}("cart" => [1]); created = born)
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware

        # `rotate_on_auth` on login, and an explicit `regenerate_session!` on the new id.
        login = mw(req -> (getsession(req)["user_id"] = 7; Response(200, "in")))
        rotated = cookie_of(login(Request("POST", "/login", ["Cookie" => "sid=anon"])), "sid")
        @test rotated != "anon"
        @test Base.get(store, rotated, nothing).created == born

        sudo = mw(req -> (Nitro.regenerate_session!(req, store; ttl=86400); Response(200, "ok")))
        res = sudo(Request("POST", "/sudo", ["Cookie" => "sid=$rotated"]))
        again = cookie_of(res, "sid")
        @test again != rotated
        @test Base.get(store, again, nothing).created == born
        # The handler asked for a day; the middleware's write-back cut it to the deadline's
        # remainder -- here the one-hour `max_age`, which is sooner.
        @test Base.get(store, again, nothing).expires <= Dates.now(Dates.UTC) + Dates.Second(3600)
    end

    @testset "logout starts a fresh clock; logging back in carries it (#362)" begin
        # Rotation carries `created`, and logout is a rotation, so logging out and back in on day 6
        # used to leave a day. An EMPTY session carries no identity, so it starts over instead.
        store = MemoryStore()
        born = Dates.now(Dates.UTC) - Dates.Day(6)
        seed!(store, "S", Dict{String,Any}("user_id" => 7, "cart" => [1]); created = born)
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware

        logout = mw(function (req::Request)
            empty!(getsession(req))
            Nitro.regenerate_session!(req, store; ttl=3600)
            return Response(200, "bye")
        end)
        before = Dates.now(Dates.UTC)
        anon = cookie_of(logout(Request("POST", "/logout", ["Cookie" => "sid=S"])), "sid")
        @test anon != "S" && Base.get(store, "S", nothing) === nothing
        @test Base.get(store, anon, nothing).created >= before

        login = mw(req -> (getsession(req)["user_id"] = 7; Response(200, "in")))
        back = cookie_of(login(Request("POST", "/login", ["Cookie" => "sid=$anon"])), "sid")
        @test back != anon
        @test Base.get(store, back, nothing).created >= before   # the new clock, carried

        # The fresh clock is decided on the session's FINAL contents. A handler that empties,
        # rotates, then puts the identity back -- a "reset but stay signed in" -- keeps the old
        # clock; deciding at rotation time handed such a session a fresh week.
        seed!(store, "T", Dict{String,Any}("user_id" => 7, "theme" => "dark"); created = born)
        reset = mw(function (req::Request)
            uid = getsession(req)["user_id"]
            empty!(getsession(req))
            Nitro.regenerate_session!(req, store; ttl=3600)
            getsession(req)["user_id"] = uid
            return Response(200, "reset")
        end)
        kept = cookie_of(reset(Request("POST", "/reset", ["Cookie" => "sid=T"])), "sid")
        @test kept != "T"
        @test Base.get(store, kept, nothing).created == born

        # "Empty" is not "anonymous" when identity lives outside the dict: an app whose `validator`
        # resolves it by session id keeps an empty dict while signed in, and a rotation there must
        # not reset the clock either. Same question `rotate_on_auth` asks.
        seed!(store, "V", Dict{String,Any}(); created = born)
        by_id = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false,
                                  validator = (sid, data) -> "user-9").middleware
        rotated = cookie_of(by_id(req -> (Nitro.regenerate_session!(req, store; ttl=3600);
                                          Response(200, "ok")))(
            Request("POST", "/sudo", ["Cookie" => "sid=V"])), "sid")
        @test rotated != "V"
        @test Base.get(store, rotated, nothing).created == born
    end

    @testset "absolute_max_age = nothing switches the cap off (#362)" begin
        store = MemoryStore()
        seed!(store, "ancient", Dict{String,Any}("user_id" => 9);
              created = Dates.now(Dates.UTC) - Dates.Day(365))
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, absolute_max_age=nothing,
                               store=store, secure=false).middleware
        res = mw(req -> (getsession(req)["seen"] = true;
                         Response(200, string(getsession(req)["user_id"]))))(
            Request("GET", "/", ["Cookie" => "sid=ancient"]))
        @test String(res.body) == "9"
        @test max_age_of(res) == 3600
    end

    @testset "absolute_max_age must be positive and bounded (#362)" begin
        for bad in (0, -1)
            err = try SessionMiddleware(store=MemoryStore(), absolute_max_age=bad); nothing catch e; e end
            @test err isa ArgumentError && occursin("absolute_max_age", err.msg)
        end
        # A huge value was a plausible way to write "unbounded", and `created + Second(n)` wraps
        # round to the past for it -- every session refused. `nothing` is the way to say it.
        @test Dates.DateTime(2026, 9, 25) + Dates.Second(typemax(Int)) < Dates.DateTime(2026, 9, 25)
        err = try SessionMiddleware(store=MemoryStore(), absolute_max_age=typemax(Int)); nothing catch e; e end
        @test err isa ArgumentError && occursin("100 years", err.msg)
        @test SessionMiddleware(store=MemoryStore(), absolute_max_age=100 * 365 * 86400) isa Nitro.Core.Types.LifecycleMiddleware
    end

    @testset "a session that reaches its deadline mid-request ends with it (#362)" begin
        # Loaded with 1.5 s left; the handler outlives that. Writing it back with a TTL of 0 would
        # store a row expired on arrival -- and the login rotation would report success for a
        # session the next request cannot see. It ends instead: nothing written, no cookie.
        #
        # The load must land inside that 1.5 s, so the exact wrapped handler is warmed first: its
        # first call compiles the whole request path, and on a loaded CI runner that alone could
        # outlast the budget -- the session would then be refused at LOAD, and the assertions
        # would fail as if the fix had regressed.
        slow = Ref(false)
        for (label, write!) in (
                "a plain write" => (s -> (s["n"] = 1)),
                "a login (rotate_on_auth)" => (s -> (s["user_id"] = 7)))
            @testset "$label" begin
                store = MemoryStore()
                cap = 3600
                mw = SessionMiddleware(cookie_name="sid", max_age=600, absolute_max_age=cap,
                                       store=store, secure=false).middleware
                wrapped = mw(req -> (write!(getsession(req)); slow[] && sleep(1.7); Response(200, "ok")))
                slow[] = false
                wrapped(Request("POST", "/", ["Cookie" => "sid=warm"]))   # warm-up, discarded
                empty!(store.data)

                seed!(store, "S", Dict{String,Any}("cart" => [1]);
                      created = Dates.now(Dates.UTC) - Dates.Second(cap) + Dates.Millisecond(1500))
                slow[] = true
                res = wrapped(Request("POST", "/", ["Cookie" => "sid=S"]))
                slow[] = false
                @test res.status == 200
                @test isempty(filter(h -> lowercase(h.first) == "set-cookie", res.headers))
                @test isempty(store.data)   # neither S nor a rotated id survives
            end
        end
    end

    @testset "a store that cannot delete an over-age session does not fail the request (#362)" begin
        # The session is refused whether or not the delete lands, so a store error there is logged
        # -- by type only; its message could quote the key -- and the request goes on without it.
        struct DeleteFailingStore <: Nitro.Core.Types.AbstractSessionStore{String, Dict{String,Any}}
            inner::MemoryStore{String, Dict{String,Any}}
        end
        Base.get(s::DeleteFailingStore, id::String, default) = Base.get(s.inner, id, default)
        Nitro.Core.Types.set_session!(s::DeleteFailingStore, id::String, d::Dict{String,Any}; ttl::Int=3600) =
            Nitro.Core.Types.set_session!(s.inner, id, d; ttl)
        Nitro.Core.Types.delete_session!(::DeleteFailingStore, ::String) = error("store down: sid=S")

        store = DeleteFailingStore(MemoryStore())
        seed!(store.inner, "S", Dict{String,Any}("user_id" => 42); created = Dates.now(Dates.UTC) - Dates.Day(8))
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        reader = mw(req -> Response(200, string(get(getsession(req), "user_id", "none"))))
        logger = Test.TestLogger()
        res = Base.CoreLogging.with_logger(logger) do
            reader(Request("GET", "/", ["Cookie" => "sid=S"]))
        end
        @test res.status == 200
        @test String(res.body) == "none"
        @test length(logger.logs) == 1
        @test logger.logs[1].level == Base.CoreLogging.Warn
        @test occursin("absolute lifetime", logger.logs[1].message)
        @test !occursin("store down", sprint(show, logger.logs[1].kwargs))   # nor the key it quotes

        # An unrecoverable error is not swallowed (#254).
        Nitro.Core.Types.delete_session!(::DeleteFailingStore, ::String) = throw(InterruptException())
        @test_throws InterruptException reader(Request("GET", "/", ["Cookie" => "sid=S"]))
    end

    @testset "a store that cannot say when a session was created fails closed under a cap (#362)" begin
        # `Base.get` must return a `SessionPayload`. One that hands back bare data has no creation
        # instant, and serving it would switch the cap off without a word.
        struct BareDataStore <: Nitro.Core.Types.AbstractSessionStore{String, Dict{String,Any}} end
        Base.get(::BareDataStore, ::String, default) = Dict{String,Any}("user_id" => 5)

        reader(mw) = mw(req -> Response(200, string(get(getsession(req), "user_id", "none"))))
        req() = Request("GET", "/", ["Cookie" => "sid=any"])

        capped = SessionMiddleware(cookie_name="sid", store=BareDataStore(), secure=false).middleware
        res = @test_logs (:warn, r"SessionPayload") reader(capped)(req())
        @test String(res.body) == "none"

        # `unconfirmed_max_age = nothing`: a bare-data store cannot be confirmed either, and the
        # warning that says so (#440) is pinned in its own testset; this one is about #362.
        uncapped = SessionMiddleware(cookie_name="sid", store=BareDataStore(), secure=false,
                                     absolute_max_age=nothing, unconfirmed_max_age=nothing).middleware
        @test String(reader(uncapped)(req()).body) == "5"
    end

    # ── #391: signing out everywhere ─────────────────────────────────────────
    #
    # A per-session logout knows only the id in its own request, so a rotation that commits just
    # before it leaves the rotated session alive -- the second order of the #361 race. The
    # `session_auth_hash` hook ends every session of a user whatever its id. `versions` is the
    # app-side state the hook reads (a per-user counter), and `calls` counts hook calls.
    function auth_hash_fixture(; hook = nothing)
        store = MemoryStore()
        versions = Dict{Int,Int}(42 => 1, 43 => 7)
        calls = Ref(0)
        hook = something(hook, uid -> (calls[] += 1; haskey(versions, uid) ? "v$(versions[uid])" : nothing))
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false,
                               session_auth_hash=hook).middleware
        return store, versions, calls, mw
    end
    send_as(mw, handler, sid) = mw(handler)(Request("POST", "/",
        sid === nothing ? Pair{String,String}[] : ["Cookie" => "sid=$sid"]))
    sign_in(uid) = req -> (getsession(req)["user_id"] = uid; Response(200, "in"))
    whoami = req -> Response(200, string(get(getsession(req), "user_id", "anon")))
    who(mw, sid) = String(send_as(mw, whoami, sid).body)
    stamp_of(store, sid) = get(Base.get(store, sid, nothing).data, "_nitro_auth_hash", nothing)

    @testset "login stamps the session; clearing the identity removes the stamp (#391)" begin
        store, versions, calls, mw = auth_hash_fixture()
        sid = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        @test stamp_of(store, sid) == "v1"
        @test who(mw, sid) == "42"

        # Signing out while keeping the cart: the identity goes, and so does its stamp.
        res = send_as(mw, req -> (delete!(getsession(req), "user_id");
                                  getsession(req)["cart"] = [1]; Response(200, "out")), sid)
        anon = cookie_of(res, "sid")
        @test Base.get(store, anon, nothing).data == Dict{String,Any}("cart" => [1])
    end

    @testset "the logout recipe still starts a fresh clock under the hook (#362, #391)" begin
        store, versions, calls, mw = auth_hash_fixture()
        born = Dates.now(Dates.UTC) - Dates.Day(6)
        seed!(store, "S", Dict{String,Any}("user_id" => 42, "_nitro_auth_hash" => "v1"); created = born)
        before = Dates.now(Dates.UTC)
        anon = cookie_of(send_as(mw, function (req::Request)
            empty!(getsession(req))
            Nitro.regenerate_session!(req, store; ttl=3600)
            return Response(200, "bye")
        end, "S"), "sid")
        @test Base.get(store, anon, nothing).data == Dict{String,Any}()
        @test Base.get(store, anon, nothing).created >= before
    end

    @testset "sign out everywhere ends every session of that user, and only theirs (#391)" begin
        store, versions, calls, mw = auth_hash_fixture()
        laptop = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        phone = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        other = cookie_of(send_as(mw, sign_in(43), nothing), "sid")

        versions[42] += 1                     # what the app's "sign out everywhere" does

        for sid in (laptop, phone)
            res = send_as(mw, whoami, sid)
            @test String(res.body) == "anon"
            @test Base.get(store, sid, nothing) === nothing     # deleted, not merely refused
            @test isempty(filter(h -> lowercase(h.first) == "set-cookie", res.headers))
        end
        @test who(mw, other) == "43"
    end

    @testset "the rotation-before-logout residual is closed (#391)" begin
        # A rotates S → N and commits FIRST. B's logout then targets S, which is gone. The
        # browser holds N. With a per-session logout N stays signed in; the control shows that.
        logout_everywhere(store, versions) = function (req::Request)
            versions[42] += 1
            empty!(getsession(req))
            Nitro.regenerate_session!(req, store; ttl=3600)
            return Response(200, "bye")
        end
        # (label, who S is signed in as, S's stamp, A's handler). The `rotate_on_auth` case is A
        # switching S from user 43 to 42, so N is also a fresh login that the logout must end.
        for (label, uid, stamp, rotate_A!) in (
                ("explicit regenerate_session!", 42, "v1",
                    store -> (req -> (Nitro.regenerate_session!(req, store; ttl=3600); Response(200, "A")))),
                ("rotate_on_auth on a user switch", 43, "v7", store -> sign_in(42)))
            @testset "$label" begin
                # Control: no hook. The residual #391 describes.
                store = MemoryStore()
                storesession!(store, "S", Dict{String,Any}("user_id" => uid); ttl=3600)
                plain = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false).middleware
                N = cookie_of(send_as(plain, rotate_A!(store), "S"), "sid")
                send_as(plain, logout_everywhere(store, Dict(42 => 1)), "S")
                @test who(plain, N) == "42"

                # With the hook, the same sequence ends N.
                store, versions, calls, mw = auth_hash_fixture()
                storesession!(store, "S", Dict{String,Any}("user_id" => uid, "_nitro_auth_hash" => stamp); ttl=3600)
                N = cookie_of(send_as(mw, rotate_A!(store), "S"), "sid")
                @test N !== nothing && N != "S"
                @test who(mw, N) == "42"                   # A's rotation really happened
                send_as(mw, logout_everywhere(store, versions), "S")
                @test who(mw, N) == "anon"
                @test Base.get(store, N, nothing) === nothing
            end
        end
    end

    @testset "a rotation does not re-stamp, so it cannot outlive a logout it raced (#391)" begin
        # The sign-out-everywhere lands while A is still running, before A rotates. Were the stamp
        # refreshed on rotation, N would carry the post-logout value and survive it.
        store, versions, calls, mw = auth_hash_fixture()
        storesession!(store, "S", Dict{String,Any}("user_id" => 42, "_nitro_auth_hash" => "v1"); ttl=3600)
        N = cookie_of(send_as(mw, function (req::Request)
            versions[42] += 1
            Nitro.regenerate_session!(req, store; ttl=3600)
            return Response(200, "A")
        end, "S"), "sid")
        @test N !== nothing && N != "S"
        @test stamp_of(store, N) == "v1"
        @test who(mw, N) == "anon"
    end

    @testset "a session signed in before the hook was switched on is refused (#391)" begin
        store, versions, calls, mw = auth_hash_fixture()
        storesession!(store, "legacy", Dict{String,Any}("user_id" => 42); ttl=3600)
        storesession!(store, "cart", Dict{String,Any}("cart" => [1]); ttl=3600)
        @test who(mw, "legacy") == "anon"
        @test Base.get(store, "legacy", nothing) === nothing
        # Anonymous sessions are untouched, and cost no hook call.
        before = calls[]
        @test String(send_as(mw, req -> Response(200, string(getsession(req)["cart"])), "cart").body) == "[1]"
        @test calls[] == before
    end

    @testset "anonymous sessions never call the hook (#391)" begin
        store, versions, calls, mw = auth_hash_fixture()
        sid = cookie_of(send_as(mw, req -> (getsession(req)["cart"] = [1]; Response(200, "ok")), nothing), "sid")
        for _ in 1:3
            send_as(mw, req -> (push!(getsession(req)["cart"], 2); Response(200, "ok")), sid)
        end
        @test calls[] == 0
        @test !haskey(Base.get(store, sid, nothing).data, "_nitro_auth_hash")
    end

    @testset "a user the hook no longer knows is refused (#391)" begin
        store, versions, calls, mw = auth_hash_fixture()
        sid = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        delete!(versions, 42)                 # the user was deleted
        @test who(mw, sid) == "anon"

        # Signing in as someone the hook does not know leaves no stamp, so it never loads.
        ghost = cookie_of(send_as(mw, sign_in(99), nothing), "sid")
        @test stamp_of(store, ghost) === nothing
        @test who(mw, ghost) == "anon"
    end

    @testset "a user switch stamps the new user's value (#391)" begin
        store, versions, calls, mw = auth_hash_fixture()
        sid = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        switched = cookie_of(send_as(mw, sign_in(43), sid), "sid")
        @test switched != sid
        @test stamp_of(store, switched) == "v7"
        versions[42] += 1                     # signing 42 out everywhere does not touch 43
        @test who(mw, switched) == "43"
    end

    @testset "signing back in over a revoked session is a fresh login (#391)" begin
        # The load check runs BEFORE the pre-handler identity is taken. Were it after, the
        # handler's `user_id = 42` over the revoked `user_id = 42` would read as unchanged: no
        # stamp, and the new login refused on its next request.
        store, versions, calls, mw = auth_hash_fixture()
        storesession!(store, "S", Dict{String,Any}("user_id" => 42, "_nitro_auth_hash" => "v1"); ttl=3600)
        versions[42] = 2
        fresh = cookie_of(send_as(mw, sign_in(42), "S"), "sid")
        @test Base.get(store, "S", nothing) === nothing
        @test fresh !== nothing && fresh != "S"
        @test stamp_of(store, fresh) == "v2"
        @test who(mw, fresh) == "42"
    end

    # A login that clears the session signs the same user in again: the identity is unchanged and the stamp went with
    # the rest, so the session was saved signed in and unstamped, and the next request ended it.
    @testset "clearing the session keeps the stamp of an unchanged identity: $label (#1221)" for (label, clear!) in (
            ("empty!", (req, store) -> empty!(getsession(req))),
            ("empty! and regenerate_session!", (req, store) -> (empty!(getsession(req)); Nitro.regenerate_session!(req, store; ttl=3600))),
            ("setsession!", (req, store) -> Nitro.setsession!(req, Dict{String,Any}())),
            ("another value under the key", (req, store) -> (getsession(req)["_nitro_auth_hash"] = "v2")))
        login(store, uid, during = () -> nothing) = function (req::Request)
            clear!(req, store)
            getsession(req)["user_id"] = uid
            during()
            return Response(200, "in")
        end
        store, versions, calls, mw = auth_hash_fixture()
        sid = cookie_of(send_as(mw, login(store, 42), nothing), "sid")
        for _ in 1:2
            before = calls[]
            sid = something(cookie_of(send_as(mw, login(store, 42), sid), "sid"), sid)
            @test calls[] == before + 1                     # the check at load, and no second question
            @test stamp_of(store, sid) == "v1"
            @test who(mw, sid) == "42"
        end

        # A "sign out everywhere" that lands during such a login still ends the session.
        raced = something(cookie_of(send_as(mw, login(store, 42, () -> versions[42] += 1), sid), "sid"), sid)
        @test stamp_of(store, raced) == "v1"
        @test who(mw, raced) == "anon"

        # Another user gets a stamp of their own, never the one the session was loaded with.
        sid = cookie_of(send_as(mw, login(store, 42), nothing), "sid")
        other = something(cookie_of(send_as(mw, login(store, 43), sid), "sid"), sid)
        @test stamp_of(store, other) == "v7"
        @test who(mw, other) == "43"
    end

    @testset "clearing the session and the identity leaves no stamp (#1221)" begin
        store, versions, calls, mw = auth_hash_fixture()
        sid = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        anon = cookie_of(send_as(mw, req -> (empty!(getsession(req)); getsession(req)["cart"] = [1]; Response(200, "out")), sid), "sid")
        @test Base.get(store, anon, nothing).data == Dict{String,Any}("cart" => [1])
    end

    @testset "an identity found by `validator` is stamped and checked too (#391)" begin
        # Identity under a key other than `auth_key`, resolved by a validator that reads the
        # session data it is handed -- the shape the docstring requires under the hook.
        store = MemoryStore()
        versions = Dict(42 => 1)
        hook = uid -> haskey(versions, uid) ? "v$(versions[uid])" : nothing
        mw = SessionMiddleware(cookie_name="sid", max_age=3600, store=store, secure=false,
                               validator=Nitro.Auth.session_user_validator(store; user_key="uid"),
                               session_auth_hash=hook).middleware
        sid = cookie_of(send_as(mw, req -> (getsession(req)["uid"] = 42; Response(200, "in")), nothing), "sid")
        @test stamp_of(store, sid) == "v1"
        uid_of = req -> Response(200, string(get(getsession(req), "uid", "anon")))
        @test String(send_as(mw, uid_of, sid).body) == "42"
        versions[42] += 1
        @test String(send_as(mw, uid_of, sid).body) == "anon"
        @test Base.get(store, sid, nothing) === nothing
    end

    @testset "a hook may return any string type (#391)" begin
        # `split` hands back `SubString`s; the stamp is stored as a plain `String`.
        store, versions, calls, mw = auth_hash_fixture(hook = uid -> first(split("v1 extra")))
        sid = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        @test stamp_of(store, sid) isa String
        @test stamp_of(store, sid) == "v1"
        @test who(mw, sid) == "42"
    end

    @testset "rehash_session! keeps the session that made the change (#391)" begin
        @test :rehash_session! in names(Nitro)
        store, versions, calls, mw = auth_hash_fixture()
        here = cookie_of(send_as(mw, sign_in(42), nothing), "sid")
        elsewhere = cookie_of(send_as(mw, sign_in(42), nothing), "sid")

        # "Sign out my other devices": bump, and keep this one.
        res = send_as(mw, req -> (versions[42] += 1; Nitro.rehash_session!(req); Response(200, "ok")), here)
        @test stamp_of(store, here) == "v2"
        @test who(mw, here) == "42"
        @test who(mw, elsewhere) == "anon"

        # The same change without it signs this session out too.
        res = send_as(mw, req -> (versions[42] += 1; Response(200, "ok")), here)
        @test who(mw, here) == "anon"

        # A flag, nothing more: without the hook it changes nothing.
        plain_store = MemoryStore()
        plain = SessionMiddleware(cookie_name="sid", store=plain_store, secure=false).middleware
        sid = cookie_of(send_as(plain, sign_in(42), nothing), "sid")
        send_as(plain, req -> (Nitro.rehash_session!(req); Response(200, "ok")), sid)
        @test Base.get(plain_store, sid, nothing).data == Dict{String,Any}("user_id" => 42)
    end

    @testset "a hook returning a non-String is a value-free fault (#391, #602)" begin
        # It was a `TypeError`, which carried the returned value; the fault names only the hook.
        store, versions, calls, mw = auth_hash_fixture(hook = uid -> 1)
        err = try
            send_as(mw, sign_in(42), nothing)
            nothing
        catch e
            e
        end
        @test err isa Nitro.Errors.ValidatorFault
        @test occursin("`session_auth_hash`", sprint(showerror, err))
    end

    @testset "store is required — no shared process-global (#171)" begin
        @test_throws UndefKeywordError SessionMiddleware()
        @test_throws UndefKeywordError SessionMiddleware(cookie_name="no_store", max_age=60)

        # `MemoryStore()` builds exactly the parameters the `store` keyword is pinned to.
        @test MemoryStore() isa MemoryStore{String, Dict{String,Any}}
        @test MemoryStore() !== MemoryStore()      # a fresh table every call, never shared

        # Both types must be EXPORTED, not merely present in `Nitro`'s namespace: they were
        # already reachable as `Nitro.MemoryStore` before #171 (via `using .Core`), so
        # `isdefined` would pass against the unpatched code. `names()` lists exports only,
        # and that is what makes a required `store` satisfiable after a bare `using Nitro`.
        @test :MemoryStore in names(Nitro)
        @test :AbstractSessionStore in names(Nitro)
        @test MemoryStore() isa Nitro.AbstractSessionStore{String, Dict{String,Any}}

        # Two middlewares built the way an app with two `App`s would build them.
        storeA, storeB = MemoryStore(), MemoryStore()
        write_session(mw, marker) = begin
            wrapped = mw.middleware(function (req::Request)
                getsession(req)["marker"] = marker
                return Response(200, "ok")
            end)
            wrapped(Request("GET", "/"))
        end

        write_session(SessionMiddleware(cookie_name="app_a", store=storeA), "A")
        write_session(SessionMiddleware(cookie_name="app_b", store=storeB), "B")

        @test length(storeA.data) == 1
        @test length(storeB.data) == 1
        @test first(values(storeA.data)).data["marker"] == "A"
        @test first(values(storeB.data)).data["marker"] == "B"
        # The session ids are distinct, so neither store can be holding the other's row.
        @test isempty(intersect(keys(storeA.data), keys(storeB.data)))
    end

    # ── #440: unconfirmed anonymous sessions, and a store that bounds itself ──────────
    #
    # A cookieless request to a route that writes the session used to store a row live for the
    # whole `max_age` (24 h), so a flood grew a database store faster than the janitor could
    # reclaim it. A new anonymous session now lives `unconfirmed_max_age` until its cookie comes
    # back, and a store may refuse new anonymous sessions outright through `session_store_full`.

    # Wraps a `MemoryStore` and counts every write the middleware makes, by kind. `full` is what
    # `session_store_full` answers.
    struct CountingStore <: Nitro.Core.Types.AbstractSessionStore{String, Dict{String,Any}}
        inner::MemoryStore{String, Dict{String,Any}}
        writes::Dict{Symbol,Int}
        full::Base.RefValue{Bool}
    end
    CountingStore(; full = false) = CountingStore(MemoryStore(), Dict{Symbol,Int}(), Ref(full))
    _count!(s::CountingStore, k::Symbol) = (s.writes[k] = get(s.writes, k, 0) + 1)
    Base.get(s::CountingStore, id::String, default) = Base.get(s.inner, id, default)
    Nitro.Core.Types.set_session!(s::CountingStore, id::String, d::Dict{String,Any}; ttl::Int = 3600) =
        (_count!(s, :set); Nitro.Core.Types.set_session!(s.inner, id, d; ttl))
    Nitro.Core.Types.update_session!(s::CountingStore, id::String, d::Dict{String,Any}; ttl::Int = 3600) =
        (_count!(s, :update); Nitro.Core.Types.update_session!(s.inner, id, d; ttl))
    Nitro.Core.Types.rotate_session!(s::CountingStore, old::String, new::String, d::Dict{String,Any}; ttl::Int = 3600) =
        (_count!(s, :rotate); Nitro.Core.Types.rotate_session!(s.inner, old, new, d; ttl))
    Nitro.Core.Types.delete_session!(s::CountingStore, id::String) =
        (_count!(s, :delete); Nitro.Core.Types.delete_session!(s.inner, id))
    Nitro.Core.Types.session_store_full(s::CountingStore) = s.full[]
    total_writes(s::CountingStore) = sum(values(s.writes); init = 0)
    lifetime_of(store, sid) = (p = Base.get(store, sid, nothing);
                               Dates.value(p.expires - p.created) ÷ 1000)
    cart_writer(mw) = mw(req -> (push!(get!(getsession(req), "cart", Any[]), 1); Response(200, "ok")))
    session_reader(mw) = mw(req -> Response(200, string(length(getsession(req)))))

    @testset "a new anonymous session is saved unconfirmed (#440)" begin
        @test Nitro.Core.Middleware.SessionMiddleware_.DEFAULT_UNCONFIRMED_MAX_AGE == 3600
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware   # max_age 1 day

        res = cart_writer(mw)(Request("GET", "/add"))
        sid = cookie_of(res, "sid")
        @test sid !== nothing
        # An hour, not the day `max_age` gives: in the store and in the cookie alike.
        @test max_age_of(res) == 3600
        @test lifetime_of(store, sid) == 3600
    end

    @testset "its cookie coming back confirms it, with exactly one write (#440)" begin
        store = CountingStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        sid = cookie_of(cart_writer(mw)(Request("GET", "/add")), "sid")
        born = Base.get(store, sid, nothing).created
        @test store.writes == Dict(:set => 1)

        # The browser's next request -- a read, an asset -- is the confirmation: one update to the
        # full lifetime, the cookie re-set to match, the creation instant kept.
        res = session_reader(mw)(Request("GET", "/page", ["Cookie" => "sid=$sid"]))
        @test String(res.body) == "1"                      # the cart survived
        @test store.writes == Dict(:set => 1, :update => 1)
        @test cookie_of(res, "sid") == sid
        @test max_age_of(res) == 86400
        @test lifetime_of(store, sid) >= 86400
        @test Base.get(store, sid, nothing).created == born

        # Confirmed: a read writes nothing from here on.
        res = session_reader(mw)(Request("GET", "/page", ["Cookie" => "sid=$sid"]))
        @test store.writes == Dict(:set => 1, :update => 1)
        @test isempty(Nitro.header(res, "Set-Cookie"))
    end

    @testset "an unconfirmed session that is never returned lapses at its short lifetime (#440)" begin
        # What bounds the flood: once `expires` passes, the row is dead to every reader and the
        # janitor's prune deletes it. Staged with a past `expires` rather than waited out.
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        sid = cookie_of(cart_writer(mw)(Request("GET", "/add")), "sid")
        p = Base.get(store, sid, nothing)
        @test p.expires <= Dates.now(Dates.UTC) + Dates.Second(3600)
        seed!(store, sid, p.data; created = p.created - Dates.Hour(2), expires = p.expires - Dates.Hour(2))
        prunesessions!(store)
        @test Base.get(store, sid, nothing) === nothing
    end

    @testset "a new session that ends signed in gets the full lifetime (#440)" begin
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        # A login from a cookieless client: the session is new and ends the request with an identity.
        res = mw(req -> (getsession(req)["user_id"] = 7; Response(200, "in")))(
            Request("POST", "/login"))
        @test max_age_of(res) == 86400
        @test lifetime_of(store, cookie_of(res, "sid")) == 86400

        # So does an identity found by `validator`, not `auth_key`.
        vmw = SessionMiddleware(cookie_name="sid", store=store, secure=false,
                                validator = (sid, data) -> get(data, "account", nothing)).middleware
        res = vmw(req -> (getsession(req)["account"] = "a-1"; Response(200, "in")))(
            Request("POST", "/login"))
        @test max_age_of(res) == 86400
    end

    @testset "logout leaves a full-lifetime session, not an unconfirmed one (#440)" begin
        store = MemoryStore()
        seed!(store, "in", Dict{String,Any}("user_id" => 7); created = Dates.now(Dates.UTC) - Dates.Hour(1),
              expires = Dates.now(Dates.UTC) + Dates.Hour(23))
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        res = mw(function (req::Request)
            empty!(getsession(req))
            Nitro.regenerate_session!(req, store)
            return Response(200, "out")
        end)(Request("POST", "/logout", ["Cookie" => "sid=in"]))
        @test max_age_of(res) == 86400
        @test lifetime_of(store, cookie_of(res, "sid")) == 86400
    end

    @testset "`unconfirmed_max_age = nothing` switches it off (#440)" begin
        store = CountingStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false,
                               unconfirmed_max_age=nothing).middleware
        res = cart_writer(mw)(Request("GET", "/add"))
        sid = cookie_of(res, "sid")
        @test max_age_of(res) == 86400
        res = session_reader(mw)(Request("GET", "/page", ["Cookie" => "sid=$sid"]))
        @test store.writes == Dict(:set => 1)                # no confirmation write
        @test isempty(Nitro.header(res, "Set-Cookie"))
    end

    @testset "the default follows the full lifetime, and bad values are refused (#440)" begin
        new_max_age(; kw...) = max_age_of(cart_writer(SessionMiddleware(;
            cookie_name="sid", store=MemoryStore(), secure=false, kw...).middleware)(Request("GET", "/")))
        @test new_max_age() == 3600
        @test new_max_age(max_age = 3600) == 1800                    # half the full lifetime
        @test new_max_age(absolute_max_age = 1000) == 500            # the cap shortens it too
        @test new_max_age(max_age = 100) == 100                      # under two minutes: off
        @test new_max_age(unconfirmed_max_age = 60) == 60

        build(; kw...) = SessionMiddleware(; cookie_name="sid", store=MemoryStore(), secure=false, kw...)
        @test_throws ArgumentError build(unconfirmed_max_age = 0)
        @test_throws ArgumentError build(unconfirmed_max_age = -5)
        @test_throws ArgumentError build(max_age = 3600, unconfirmed_max_age = 1801)
        @test_throws ArgumentError build(absolute_max_age = 1000, unconfirmed_max_age = 501)
        @test build(max_age = 3600, unconfirmed_max_age = 1800) isa Nitro.Types.LifecycleMiddleware
    end

    @testset "a session stored with another short lifetime is not mistaken for unconfirmed (#440)" begin
        # Only a lifetime of exactly `unconfirmed_max_age` reads as unconfirmed, so a session an
        # app stored itself with a short ttl is not stretched to `max_age` by a read.
        store = CountingStore()
        Nitro.Core.Types.set_session!(store.inner, "short", Dict{String,Any}("k" => 1); ttl = 600)
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        res = session_reader(mw)(Request("GET", "/", ["Cookie" => "sid=short"]))
        @test String(res.body) == "1"
        @test total_writes(store) == 0
        @test lifetime_of(store, "short") == 600
    end

    @testset "a full store refuses new anonymous sessions, and nothing else (#440)" begin
        store = CountingStore(full = true)
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware

        # Refused: no row, no cookie, one warning -- and the request still succeeds.
        res = @test_logs (:warn, r"session store is full") cart_writer(mw)(Request("GET", "/add"))
        @test res.status == 200
        @test isempty(Nitro.header(res, "Set-Cookie"))
        @test total_writes(store) == 0
        # Once per middleware, not per refusal: a flood does not become a log flood.
        res = @test_logs min_level=Base.CoreLogging.Warn cart_writer(mw)(Request("GET", "/add"))
        @test isempty(Nitro.header(res, "Set-Cookie"))

        # A cookieless login is never refused: a full store must not lock new users out of signing in.
        res = mw(req -> (getsession(req)["user_id"] = 7; Response(200, "in")))(
            Request("POST", "/login"))
        @test cookie_of(res, "sid") !== nothing
        @test store.writes[:set] == 1

        # An existing session keeps being written, and its rotation on login goes through.
        Nitro.Core.Types.set_session!(store.inner, "anon", Dict{String,Any}("cart" => [1]); ttl = 86400)
        mw(req -> (push!(getsession(req)["cart"], 2); Response(200, "ok")))(
            Request("GET", "/add", ["Cookie" => "sid=anon"]))
        @test store.writes[:update] == 1
        res = mw(req -> (getsession(req)["user_id"] = 8; Response(200, "in")))(
            Request("POST", "/login", ["Cookie" => "sid=anon"]))
        @test store.writes[:rotate] == 1
        @test cookie_of(res, "sid") ∉ (nothing, "anon")

        # A store that does not implement the hook is never full.
        @test Nitro.Core.Types.session_store_full(MemoryStore()) === false
    end

    @testset "the full-store warning repeats at most once per prune_interval (#440)" begin
        # Not once for good: a store full again next week should say so. Not on every slot a
        # flood refills either: under a sustained flood each logout frees a slot the flood takes
        # at once, and re-arming on that accepted save made the warning rate the logout rate.
        store = CountingStore(full = true)
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware   # 10 min
        @test_logs (:warn, r"session store is full") cart_writer(mw)(Request("GET", "/"))
        store.full[] = false                                   # a slot frees...
        cart_writer(mw)(Request("GET", "/"))              # ...and the flood takes it
        store.full[] = true
        @test_logs min_level=Base.CoreLogging.Warn cart_writer(mw)(Request("GET", "/"))

        # The interval itself, driven directly with an explicit clock window rather than slept
        # out: a sleep-based check is a flake on a slow runner.
        warn_full = Nitro.Core.Middleware.SessionMiddleware_._warn_store_full
        # A minute, not an hour: `time_ns()` counts from boot, and a fresh CI runner may have been
        # up for less than an hour, which would wrap the subtraction below.
        last, minute = Threads.Atomic{UInt64}(0), UInt64(60) * UInt64(1_000_000_000)
        @test_logs (:warn, r"session store is full") warn_full(last, minute, store)   # first: warns
        @test_logs min_level=Base.CoreLogging.Warn warn_full(last, minute, store)     # too soon
        last[] = time_ns() - minute - UInt64(1)                                        # a minute ago
        @test_logs (:warn, r"session store is full") warn_full(last, minute, store)
        # A `last` ahead of this call's clock read (a racer warned in between) is too soon, not a
        # wrapped-around eternity.
        last[] = time_ns() + minute
        @test_logs min_level=Base.CoreLogging.Warn warn_full(last, minute, store)
    end

    @testset "a sign-in on an unconfirmed session confirms it through the rotation (#440)" begin
        store = CountingStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware
        sid = cookie_of(cart_writer(mw)(Request("GET", "/add")), "sid")
        born = Base.get(store, sid, nothing).created
        res = mw(req -> (getsession(req)["user_id"] = 7; Response(200, "in")))(
            Request("POST", "/login", ["Cookie" => "sid=$sid"]))
        rotated = cookie_of(res, "sid")
        @test rotated ∉ (nothing, sid)
        @test max_age_of(res) == 86400
        @test lifetime_of(store, rotated) >= 86400
        @test Base.get(store, rotated, nothing).created == born
        @test Base.get(store, rotated, nothing).data["cart"] == [1]
    end

    @testset "confirmation stops at the absolute deadline (#440, #362)" begin
        # Confirming moves a session to `max_age` from now -- clamped, like every write, to the
        # absolute deadline, so a session confirmed late in its life gets only what is left.
        store = MemoryStore()
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false,
                               max_age=86400, absolute_max_age=4 * 3600).middleware   # unconfirmed: 1 h
        sid = cookie_of(cart_writer(mw)(Request("GET", "/")), "sid")
        p = Base.get(store, sid, nothing)
        # Re-dated 30 minutes back, still unconfirmed (a lifetime of exactly 1 h) and still live:
        # 3 h 30 min of absolute lifetime left, far less than the day `max_age` would give.
        born = Dates.now(Dates.UTC) - Dates.Minute(30)
        seed!(store, sid, p.data; created = born, expires = born + Dates.Second(3600))
        res = session_reader(mw)(Request("GET", "/", ["Cookie" => "sid=$sid"]))
        deadline = born + Dates.Hour(4)
        q = Base.get(store, sid, nothing)
        @test deadline - Dates.Second(5) <= q.expires <= deadline   # confirmed up to the deadline
        @test q.created == born
        @test 12_590 <= max_age_of(res) <= 12_600                   # 3 h 30 min, not a day
    end

    @testset "a store returning bare data is warned about, once (#440)" begin
        # Such a store carries no lifetime, so a session in it can never be confirmed; with
        # `unconfirmed_max_age` on, every anonymous session would silently lapse after an hour.
        struct BareStore440 <: Nitro.Core.Types.AbstractSessionStore{String, Dict{String,Any}} end
        Base.get(::BareStore440, ::String, default) = Dict{String,Any}("cart" => [1])
        reader = session_reader(SessionMiddleware(cookie_name="sid", store=BareStore440(), secure=false,
                                                  absolute_max_age=nothing).middleware)
        res = @test_logs (:warn, r"never be confirmed") reader(Request("GET", "/", ["Cookie" => "sid=x"]))
        @test String(res.body) == "1"
        # Once per middleware, by its own flag: the next load does not reach the logger at all.
        @test_logs min_level=Base.CoreLogging.Warn reader(Request("GET", "/", ["Cookie" => "sid=x"]))
        # Off: no warning, nothing to confirm.
        quiet = session_reader(SessionMiddleware(cookie_name="sid", store=BareStore440(), secure=false,
                                                 absolute_max_age=nothing, unconfirmed_max_age=nothing).middleware)
        @test_logs min_level=Base.CoreLogging.Warn quiet(Request("GET", "/", ["Cookie" => "sid=x"]))
    end

    # #452 asked whether every request that touches a session costs a store write -- an UPDATE
    # per page view on a database store. It does not: a loaded session is written back only when
    # it was rotated, marked modified, confirmed (#440), or its data changed. "unmodified session
    # not re-saved" above checks only the missing cookie; this counts the writes themselves,
    # including under `CSRFMiddleware`, which marks the session modified only when it mints.
    @testset "a request that does not change the session writes nothing (#452)" begin
        store = CountingStore()
        Nitro.Core.Types.set_session!(store.inner, "s1", Dict{String,Any}("user_id" => 7); ttl = 86400)
        mw = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware

        # Read-only, repeatedly: no write, no cookie, and so no expiry slide.
        expires = Base.get(store, "s1", nothing).expires
        for _ in 1:3
            res = mw(req -> Response(200, string(getsession(req)["user_id"])))(
                Request("GET", "/", ["Cookie" => "sid=s1"]))
            @test String(res.body) == "7"
            @test isempty(Nitro.header(res, "Set-Cookie"))
        end
        # Writing back the same value is no change either.
        mw(req -> (getsession(req)["user_id"] = 7; Response(200, "ok")))(
            Request("GET", "/", ["Cookie" => "sid=s1"]))
        @test total_writes(store) == 0
        @test Base.get(store, "s1", nothing).expires == expires

        # A real change is one write.
        mw(req -> (getsession(req)["theme"] = "dark"; Response(200, "ok")))(
            Request("GET", "/", ["Cookie" => "sid=s1"]))
        @test store.writes == Dict(:update => 1)
    end

    @testset "a valid CSRF token adds no session write (#452)" begin
        store = CountingStore()
        given = Ref{String}("")
        stack(h) = SessionMiddleware(cookie_name="sid", store=store, secure=false).middleware(
            Nitro.CSRFMiddleware(repeat("k", 64))(h))
        # Every Set-Cookie of a response, as the next request's Cookie header.
        jar = Dict{String,String}()
        remember!(res) = for h in res.headers
            lowercase(h.first) == "set-cookie" || continue
            m = match(r"^([^=]+)=([^;]*)", h.second)
            jar[m[1]] = m[2]
        end
        with_jar(method; headers = Pair{String,String}[]) =
            Request(method, "/", [headers; "Cookie" => join(("$k=$v" for (k, v) in jar), "; ")])

        # A form page: a new session, kept for the token it is handed (one insert).
        remember!(stack(req -> (given[] = Nitro.csrf_token!(req); Response(200, "form")))(
            Request("GET", "/form")))
        @test store.writes == Dict(:set => 1)
        # The next request confirms it (#440): one update.
        remember!(stack(req -> Response(200, "page"))(with_jar("GET")))
        @test store.writes == Dict(:set => 1, :update => 1)

        # From here, safe and unsafe requests carrying a valid token write nothing.
        reader = stack(req -> Response(200, "ok"))
        for _ in 1:2
            @test reader(with_jar("GET")).status == 200
            res = reader(with_jar("POST"; headers = ["X-CSRF-Token" => given[]]))
            @test res.status == 200
            @test isempty(Nitro.header(res, "Set-Cookie"))
        end
        @test store.writes == Dict(:set => 1, :update => 1)
    end

end

end

@testitem "a session callback that throws never logs what it was handed (#602)" tags=[:middleware, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, SessionMiddleware
using Nitro.Core.Types: MemoryStore
using Nitro.Core.Cookies: storesession!

# One sentinel in the session data, one as the session id: a `MethodError` from a buggy callback
# renders whichever of the two it was handed, and the session id is a bearer credential.
sentinel = "S3NT1NEL-data"
sid_sentinel = "S3NT1NEL-sid"

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/read", req -> "ok"),
    path("/who", req -> (getsession(req)["who"] = sentinel; "ok")),
    path("/signin", req -> (getsession(req)["user_id"] = sentinel; "ok")),
)

# A store holding one session, under `sid`.
function seeded(sid, data)
    store = MemoryStore{String, Dict{String,Any}}()
    storesession!(store, sid, Dict{String,Any}(data); ttl = 3600)
    return store
end
mw(store; kw...) = [SessionMiddleware(; cookie_name = "sid", secure = false, store, kw...)]
get_(target, sid) = Request("GET", target, sid === nothing ? Pair{String,String}[] : ["Cookie" => "sid=$sid"])

# Everything a log sink could render: the message, every kwarg as `show` prints it, and an
# `exception=(e, bt)` kwarg the way ConsoleLogger prints it.
function rendered(l)
    out = string(l.message, sprint(show, l.kwargs))
    ex = get(l.kwargs, :exception, nothing)
    ex isa Tuple && (out *= sprint(showerror, ex[1], ex[2]))
    return out
end

# (label, middleware, request, the hook the fault must name)
cases = (
    ("validator(sid, data) on the session data, on the way in",
     mw(seeded("plain", "who" => sentinel); validator = (sid, data) -> get(data, "who", "") > 3),
     get_("/read", "plain"), "`validator`"),
    ("validator(sid, data) on the session id, on the way in",
     mw(MemoryStore{String, Dict{String,Any}}(); validator = (sid, data) -> sid > 3),
     get_("/read", sid_sentinel), "`validator`"),
    ("validator(sid) on the session id",
     mw(MemoryStore{String, Dict{String,Any}}(); validator = sid -> sid > 3),
     get_("/read", sid_sentinel), "`validator`"),
    # Passes on the way in (no "who" yet), throws on the rotate_on_auth comparison after the handler.
    ("validator after the handler, on a loaded session (rotate_on_auth)",
     mw(seeded(sid_sentinel, "cart" => 1);
        validator = (sid, data) -> haskey(data, "who") ? data["who"] > 3 : nothing),
     get_("/who", sid_sentinel), "`validator`"),
    ("validator after the handler, on a new session",
     mw(MemoryStore{String, Dict{String,Any}}();
        validator = (sid, data) -> haskey(data, "who") ? data["who"] > 3 : nothing),
     get_("/who", nothing), "`validator`"),
    ("session_auth_hash on a loaded identity, on the way in",
     mw(seeded(sid_sentinel, "user_id" => sentinel); session_auth_hash = uid -> uid > 3),
     get_("/read", sid_sentinel), "`session_auth_hash`"),
    ("session_auth_hash at sign-in, after the handler",
     mw(seeded(sid_sentinel, "cart" => 1); session_auth_hash = uid -> uid > 3),
     get_("/signin", sid_sentinel), "`session_auth_hash`"),
    # Not a string: the result assert's `TypeError` carried the returned value.
    ("session_auth_hash returning a non-string",
     mw(seeded(sid_sentinel, "user_id" => sentinel); session_auth_hash = uid -> Symbol(uid)),
     get_("/read", sid_sentinel), "`session_auth_hash`"),
)

@testset "$label: a 500 with the fixed body, the value in no log record" for (label, m, req, hook) in cases
    logs, r = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, req; middleware = m)
    end
    @test r.status == 500
    @test Nitro.json(r) == Dict("message" => "500: Internal Server Error")
    @test !occursin(sentinel, Nitro.text(r))
    @test !occursin(sid_sentinel, Nitro.text(r))
    @test !any(l -> occursin(sentinel, rendered(l)) || occursin(sid_sentinel, rendered(l)), logs)
    # Still a server bug, logged at @error -- as a fault naming the hook.
    errors = [rendered(l) for l in logs if l.level >= Base.CoreLogging.Error]
    @test length(errors) == 1
    @test occursin("Validator Fault", only(errors))
    @test occursin(hook, only(errors))
end

@testset "$label: the original is not left on the exception stack" for (label, m, req) in (
        ("validator", mw(MemoryStore{String, Dict{String,Any}}(); validator = (sid, data) -> sid > 3),
         get_("/read", sid_sentinel)),
        ("session_auth_hash", mw(seeded(sid_sentinel, "user_id" => sentinel); session_auth_hash = uid -> uid > 3),
         get_("/read", sid_sentinel)))
    # With no serializer the fault reaches the caller, which sees every exception still live.
    stack = try
        internalrequest(app, req; middleware = m, serialize = false)
        nothing
    catch
        current_exceptions()
    end
    @test stack !== nothing
    @test all(s -> s.exception isa Nitro.Errors.ValidatorFault, stack)
    @test !any(s -> occursin(sentinel, sprint(show, s.exception)) ||
                    occursin(sid_sentinel, sprint(show, s.exception)), stack)
end

@testset "an interrupt from a session callback still propagates" begin
    @test_throws InterruptException internalrequest(app, get_("/read", sid_sentinel);
        middleware = mw(MemoryStore{String, Dict{String,Any}}(); validator = sid -> throw(InterruptException())))
    @test_throws InterruptException internalrequest(app, get_("/read", sid_sentinel);
        middleware = mw(seeded(sid_sentinel, "user_id" => 1); session_auth_hash = uid -> throw(InterruptException())))
end

@testset "healthy hooks still answer: a sign-in is stamped and rotated" begin
    store = seeded(sid_sentinel, "cart" => 1)
    r = internalrequest(app, get_("/signin", sid_sentinel);
        middleware = mw(store; validator = (sid, data) -> get(data, "who", nothing),
                        session_auth_hash = uid -> first(split("v1 extra"))))
    @test r.status == 200
    new_sid = match(r"sid=([^;]+)", Nitro.header(r, "Set-Cookie")).captures[1]
    @test new_sid != sid_sentinel                       # rotate_on_auth moved it
    @test Base.get(store, new_sid, nothing).data["_nitro_auth_hash"] === "v1"
end

end

@testitem "a session store call that throws never logs what it was handed (#612)" tags=[:middleware, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App, SessionMiddleware
using Nitro.Core.Types: MemoryStore, AbstractSessionStore, get_session
using Nitro.Core.Errors: store_contract_error
using Nitro.Core.Cookies: storesession!, regenerate_session!
import Nitro.Core.Types: set_session!, update_session!, rotate_session!, delete_session!,
    session_store_full

# One sentinel in the session data, one as the session id: the session id is a bearer credential.
sentinel = "S3NT1NEL-data"
sid_sentinel = "S3NT1NEL-sid"

# A `MemoryStore` with ONE broken method, `at`, broken in one of three ways:
#   :mismatch -- the `MethodError` `store_contract_error` raises over the call's real arguments,
#                which is what the fallbacks do when the store's own method does not match;
#   :quote    -- a store's own error quoting the key and the data;
#   :nonbool  -- returns the session data where the contract's `Bool` is due.
struct FaultyStore <: AbstractSessionStore{String, Dict{String,Any}}
    inner::MemoryStore{String, Dict{String,Any}}
    at::Function
    how::Symbol
end
FaultyStore(at, how) = FaultyStore(MemoryStore{String, Dict{String,Any}}(), at, how)

function fault(s::FaultyStore, f, args...)
    s.how === :mismatch && store_contract_error(f, AbstractSessionStore, 1, s, args...)
    s.how === :quote && error("store down: key=$(args[1]) args=$(args)")
    return last(args)       # :nonbool -- the data
end

Base.get(s::FaultyStore, id, default) =
    s.at === Base.get ? fault(s, Base.get, id, default) : Base.get(s.inner, id, default)
set_session!(s::FaultyStore, id, data; ttl::Int = 3600) =
    s.at === set_session! ? fault(s, set_session!, id, data) : set_session!(s.inner, id, data; ttl)
update_session!(s::FaultyStore, id, data; ttl::Int = 3600) =
    s.at === update_session! ? fault(s, update_session!, id, data) : update_session!(s.inner, id, data; ttl)
rotate_session!(s::FaultyStore, old, new, data; ttl::Int = 3600) =
    s.at === rotate_session! ? fault(s, rotate_session!, old, new, data) :
                               rotate_session!(s.inner, old, new, data; ttl)
delete_session!(s::FaultyStore, id) = delete_session!(s.inner, id)
session_store_full(s::FaultyStore) = s.at === session_store_full ? :full : false

struct EmptyStore <: AbstractSessionStore{String, Dict{String,Any}} end
struct InterruptingStore <: AbstractSessionStore{String, Dict{String,Any}} end
Base.get(::InterruptingStore, id, default) = throw(InterruptException())

function seeded(at, how, data...)
    store = FaultyStore(at, how)
    storesession!(store.inner, sid_sentinel, Dict{String,Any}(data...); ttl = 3600)
    return store
end

app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/read", req -> "ok"),
    path("/who", req -> (getsession(req)["who"] = sentinel; "ok")),
    path("/signin", req -> (getsession(req)["user_id"] = sentinel; "ok")),
)
mw(store) = [SessionMiddleware(; cookie_name = "sid", secure = false, store)]
get_(target, sid) = Request("GET", target, sid === nothing ? Pair{String,String}[] : ["Cookie" => "sid=$sid"])

# Everything a log sink could render: the message, every kwarg as `show` prints it, and an
# `exception=(e, bt)` kwarg the way ConsoleLogger prints it.
function rendered(l)
    out = string(l.message, sprint(show, l.kwargs))
    ex = get(l.kwargs, :exception, nothing)
    ex isa Tuple && (out *= sprint(showerror, ex[1], ex[2]))
    return out
end
leaks(s) = occursin(sentinel, s) || occursin(sid_sentinel, s)

# (label, the broken method, the request that reaches it, the name the fault must carry)
calls = (
    ("Base.get, loading the session", Base.get, () -> seeded(Base.get, :x), get_("/read", sid_sentinel), "`get`"),
    ("set_session!, saving a new session", set_session!, () -> FaultyStore(set_session!, :x),
     get_("/who", nothing), "`storesession!`"),
    ("update_session!, writing a loaded session back", update_session!,
     () -> seeded(update_session!, :x, "cart" => 1), get_("/who", sid_sentinel), "`update_session!`"),
    ("rotate_session!, rotating on sign-in", rotate_session!,
     () -> seeded(rotate_session!, :x, "cart" => sentinel), get_("/signin", sid_sentinel), "`rotate_session!`"),
)
hows = (:mismatch, :quote)

@testset "$label, $how: a 500 with the fixed body, the value in no log record" for
        (label, at, mk, req, name) in calls, how in hows
    proto = mk()
    store = FaultyStore(proto.inner, at, how)
    logs, r = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, req; middleware = mw(store))
    end
    @test r.status == 500
    @test Nitro.json(r) == Dict("message" => "500: Internal Server Error")
    @test !leaks(Nitro.text(r))
    @test !any(l -> leaks(rendered(l)), logs)
    # Still a server bug, logged at @error -- as a fault naming the method and what it threw.
    errors = [rendered(l) for l in logs if l.level >= Base.CoreLogging.Error]
    @test length(errors) == 1
    @test occursin("Session Store Fault", only(errors))
    @test occursin(name, only(errors))
    @test occursin(how === :mismatch ? "MethodError" : "ErrorException", only(errors))
end

@testset "$label: a non-Bool return is a value-free fault" for (label, at, mk, req) in (
        ("update_session!", update_session!, () -> seeded(update_session!, :nonbool, "cart" => 1),
         get_("/who", sid_sentinel)),
        ("rotate_session!", rotate_session!, () -> seeded(rotate_session!, :nonbool, "cart" => sentinel),
         get_("/signin", sid_sentinel)),
        ("session_store_full", session_store_full, () -> FaultyStore(session_store_full, :x),
         get_("/who", nothing)))
    logs, r = Test.collect_test_logs(; min_level = Base.CoreLogging.Debug) do
        internalrequest(app, req; middleware = mw(mk()))
    end
    @test r.status == 500
    @test !any(l -> leaks(rendered(l)), logs)
    errors = [rendered(l) for l in logs if l.level >= Base.CoreLogging.Error]
    @test length(errors) == 1
    @test occursin("Session Store Fault", only(errors))
    @test occursin("`$label` returned a value of type", only(errors))
    @test occursin("not a Bool", only(errors))
end

@testset "the original is not left on the exception stack" begin
    # With no serializer the fault reaches the caller, which sees every exception still live.
    stack = try
        internalrequest(app, get_("/read", sid_sentinel);
                        middleware = mw(seeded(Base.get, :mismatch)), serialize = false)
        nothing
    catch
        current_exceptions()
    end
    @test stack !== nothing
    @test all(s -> s.exception isa Nitro.Errors.SessionStoreFault, stack)
    @test !any(s -> leaks(sprint(show, s.exception)), stack)
end

@testset "outside the middleware: get_session and a handler's own regenerate_session!" begin
    for how in hows
        err = try get_session(seeded(Base.get, how), sid_sentinel); nothing catch e; e end
        @test err isa Nitro.Errors.SessionStoreFault
        @test !leaks(sprint(show, err)) && !leaks(sprint(showerror, err))

        # No session yet: `regenerate_session!` creates one with `set_session!`.
        req = Request("GET", "/")
        Nitro.Core._state(req).session = Dict{String,Any}("who" => sentinel)
        err = try regenerate_session!(req, FaultyStore(set_session!, how)); nothing catch e; e end
        @test err isa Nitro.Errors.SessionStoreFault
        @test occursin("`set_session!`", sprint(showerror, err))
        @test !leaks(sprint(show, err)) && !leaks(sprint(showerror, err))
    end
end

@testset "a store that implements nothing still says which method is missing" begin
    # `StoreInterfaceError` carries only types, so it is not replaced: it is the store author's
    # pointer to the missing method.
    @test_throws Nitro.Errors.StoreInterfaceError internalrequest(app, get_("/read", sid_sentinel);
                                                                  middleware = mw(EmptyStore()), serialize = false)
end

@testset "an interrupt from a store still propagates" begin
    @test_throws InterruptException internalrequest(app, get_("/read", sid_sentinel);
                                                    middleware = mw(InterruptingStore()))
end

# The guard costs nothing on the request path: `_store_call` once compiled a `Vararg{Any}` method
# that called the store dynamically, which allocated on every load and write.
@testset "a guarded store call allocates exactly what the direct call does" begin
    store = MemoryStore{String, Dict{String,Any}}()
    storesession!(store, "k", Dict{String,Any}("a" => 1); ttl = 60)
    data = Dict{String,Any}("a" => 2)
    _store_call = Nitro.Core.Types._store_call
    @test allocs(() -> _store_call(Base.get, store, "k", nothing)).count ==
          allocs(() -> Base.get(store, "k", nothing)).count
    @test allocs(() -> _store_call(update_session!, store, "k", data; ttl = 60)).count ==
          allocs(() -> update_session!(store, "k", data; ttl = 60)).count
end

@testset "a healthy store is unaffected: load, update, rotate" begin
    store = seeded(delete_session!, :x, "cart" => 1)      # `delete_session!` is never broken
    r = internalrequest(app, get_("/signin", sid_sentinel); middleware = mw(store))
    @test r.status == 200
    new_sid = String(match(r"sid=([^;]+)", Nitro.header(r, "Set-Cookie")).captures[1])
    @test new_sid != sid_sentinel
    @test Base.get(store.inner, new_sid, nothing).data["user_id"] == sentinel
    @test get_session(store, new_sid)["cart"] == 1
end

end

@testitem "SessionMiddleware snapshots a loaded session once, and only when it must (#547)" tags=[:middleware] setup=[NitroCommon] begin
using Test
using HTTP
using Dates
using Nitro
using Nitro: SessionMiddleware
using Nitro.Core.Types: MemoryStore, AbstractSessionStore, SessionPayload
import Nitro.Core.Types: set_session!, update_session!, delete_session!

const SID = "11111111-1111-4111-8111-111111111111"
const TTL = 7200       # neither the full nor the unconfirmed lifetime: a load forces no write

# A store that hands back its LIVE payload and rewrites it in place. The contract allows it, and it
# is why only `MemoryStore` -- which stores a private copy and only ever replaces it -- may skip the
# snapshot: comparing against this store's live dict would let another request's write move the
# baseline under a running request.
struct InPlaceStore <: AbstractSessionStore{String, Dict{String,Any}}
    data::Dict{String, SessionPayload{Dict{String,Any}}}
end
InPlaceStore() = InPlaceStore(Dict{String, SessionPayload{Dict{String,Any}}}())
Base.get(s::InPlaceStore, id::String, default) = get(s.data, id, default)
function set_session!(s::InPlaceStore, id::String, v::Dict{String,Any}; ttl::Int = 3600)
    now = Dates.now(Dates.UTC)
    s.data[id] = SessionPayload(deepcopy(v), now + Dates.Second(ttl), now)
    return v
end
function update_session!(s::InPlaceStore, id::String, v::Dict{String,Any}; ttl::Int = 3600)
    payload = get(s.data, id, nothing)
    payload === nothing && return false
    merge!(empty!(payload.data), deepcopy(v))
    return true
end
delete_session!(s::InPlaceStore, id::String) = (delete!(s.data, id); nothing)

request() = Request("GET", "/", ["Cookie" => "sid=$SID"])

@testset "a request that changed nothing never writes back over a concurrent update ($(nameof(typeof(store))))" for store in
        (MemoryStore{String, Dict{String,Any}}(), InPlaceStore())
    set_session!(store, SID, Dict{String,Any}("cart" => Any[1]); ttl = TTL)
    # The handler reads the session and changes nothing; meanwhile another request of the same
    # session adds to the cart. This request must not write its stale copy back.
    reader(req) = (getsession(req); update_session!(store, SID, Dict{String,Any}("cart" => Any[1, 2]); ttl = TTL);
                   Response(200, "ok"))
    layer = SessionMiddleware(cookie_name = "sid", store = store).middleware(reader)
    @test layer(request()).status == 200
    @test Base.get(store, SID, nothing).data["cart"] == [1, 2]
end

@testset "a nested change is still detected and written (#452)" begin
    store = MemoryStore{String, Dict{String,Any}}()
    set_session!(store, SID, Dict{String,Any}("cart" => Any[1]); ttl = TTL)
    pusher(req) = (push!(getsession(req)["cart"], 2); Response(200, "ok"))
    layer = SessionMiddleware(cookie_name = "sid", store = store).middleware(pusher)
    layer(request())
    @test Base.get(store, SID, nothing).data["cart"] == [1, 2]
end

@testset "one deep copy per loaded MemoryStore session" begin
    # The handler's copy and a second snapshot to compare it against cost ~19 (`-O2`) to ~20
    # (`-O0`) allocations each on this session; the snapshot is now the store's own private
    # payload. Measured 24 at `-O2` and 25 at `-O0` since the request's state became a field of
    # the request (#1049 step 5b: no context `Dict` or state built on first use inside the layer);
    # 35 and 40 before that; 54 and 64 before the snapshot. The positive control prices the copy
    # that went away.
    store = MemoryStore{String, Dict{String,Any}}()
    set_session!(store, SID, Dict{String,Any}("cart" => Any[1, 2, 3], "user_id" => 7); ttl = TTL)
    layer = SessionMiddleware(cookie_name = "sid", store = store).middleware(req -> Response(200, "ok"))
    @test layer(request()).status == 200
    reqs = [request() for _ in 1:11]       # a fresh request per call: `allocs` makes 11
    next = Ref(0)
    @testset let loaded = allocs(() -> layer(reqs[next[] += 1])),
                 copy = let d = Base.get(store, SID, nothing).data
                     allocs(() -> deepcopy(d))
                 end
        @test loaded.count <= 30
        @test loaded.count + copy.count > 30
    end
end
end

# #563: `_mark_private!` built a `lowercase` String per response header and `String[]` lists of
# every Vary and Cache-Control element -- ~40 allocations on every response that sets a session
# or CSRF cookie. It now reads each element in place and allocates only what it writes.
@testitem "_mark_private! reads the headers in place (#563)" tags=[:middleware] setup=[NitroCommon] begin
using Nitro
using HTTP
using Test
using Nitro.Util: _mark_private!

marked(headers...) = [string(k, ": ", v) for (k, v) in _mark_private!(Response(200, collect(Pair{String,String}, headers))).headers]

@testset "the headers it writes are the ones the list-building version wrote" begin
    # Each expected list is what main (23a86dce) produced for the same headers.
    @test marked() == ["Vary: Cookie", "Cache-Control: private"]
    @test marked("vary" => "Accept, cookie") == ["vary: Accept, cookie", "Cache-Control: private"]
    @test marked("VARY" => "*") == ["VARY: *", "Cache-Control: private"]
    @test marked("Vary" => " , Cookie ,") == ["Vary:  , Cookie ,", "Cache-Control: private"]
    @test marked("Cache-Control" => "public, max-age=31536000, immutable") ==
          ["Cache-Control: private, max-age=31536000, immutable", "Vary: Cookie"]
    @test marked("cache-control" => "PRIVATE") == ["cache-control: PRIVATE", "Vary: Cookie"]
    @test marked("Cache-Control" => " , ,") == ["Cache-Control: private", "Vary: Cookie"]
    @test marked("Cache-Control" => "no-cache=\"a, b\", public") == ["Cache-Control: private, no-cache=\"a, b\"", "Vary: Cookie"]
    @test marked("Cache-Control" => "Public=1") == ["Cache-Control: private", "Vary: Cookie"]
    # Not what main wrote: a qualified `private="x"` withholds only the named field from a shared
    # cache (RFC 9111 §5.2.2.7), so it is no longer read as private already (#697).
    @test marked("Cache-Control" => "private=\"x\"") == ["Cache-Control: private", "Vary: Cookie"]
    # Several Cache-Control lines collapse into one `private` line in order (`setheader`).
    response = Response(200, ["Cache-Control" => "max-age=0"])
    push!(response.headers, "X-Other" => "1", "cache-control" => "Public , s-maxage=5")
    _mark_private!(response)
    @test [h for h in response.headers if lowercase(h.first) == "cache-control"] ==
          ["Cache-Control" => "private, max-age=0, s-maxage=5"]
    # Names that merely contain the field names are not them.
    @test marked("X-Vary" => "cookie", "Cache-Controls" => "private") ==
          ["X-Vary: cookie", "Cache-Controls: private", "Vary: Cookie", "Cache-Control: private"]
end

@testset "names fold ASCII only, and a malformed value cannot throw" begin
    # KELVIN SIGN lowercases to 'k': `lowercase` read this token as `cookie`. Adding a second
    # `Vary: Cookie` is the conservative answer.
    @test lowercase("cooKie") == "cookie"
    @test "Vary: Cookie" in marked("Vary" => "cooKie")
    # Invalid UTF-8 in a value: `strip`/`lowercase` threw `InvalidCharError` here.
    bad = String(UInt8[0x70, 0xff, 0x2c, 0x20, 0x70, 0x75, 0x62, 0x6c, 0x69, 0x63])   # "p\xff, public"
    @test marked("Cache-Control" => bad)[1] == "Cache-Control: private, p\xff"
end

@testset "a response that needs both lines costs only those lines" begin
    # The positive control is the old walk: a `lowercase` per header.
    @testset let fresh = allocs(() -> Response(200, ["Content-Type" => "text/plain", "Content-Length" => "5",
                                                         "Date" => "x", "X-Request-Id" => "y"])),
                 mark = allocs(() -> _mark_private!(Response(200, ["Content-Type" => "text/plain", "Content-Length" => "5",
                                                                      "Date" => "x", "X-Request-Id" => "y"]))),
                 control = allocs(() -> count(h -> lowercase(h.first) == "vary",
                                              ["Content-Type" => "text/plain", "Content-Length" => "5", "Date" => "x", "X-Request-Id" => "y"]))
        @test mark.count - fresh.count <= 4
        @test control.count > 4 + 1
    end
end
end

# #697: `_mark_private!` split each `Cache-Control` line on every `,`, quotes or not, so a quoted
# field-name list holding `private` (`no-cache="a, private, b"`) read as the `private` directive:
# the response kept `public` and a shared cache could store one visitor's `Set-Cookie`.
@testitem "_mark_private! reads quoted Cache-Control arguments (#697)" tags=[:middleware] setup=[NitroCommon] begin
using Nitro
using HTTP
using Test
using Nitro.Util: _mark_private!

cache_control(value) = Nitro.header(_mark_private!(Response(200, ["Cache-Control" => value])), "Cache-Control")

@testset "a comma inside a quoted argument does not end the directive" begin
    # The issue's case: `public` goes, `private` comes first, and the argument is kept intact.
    @test cache_control("public, no-cache=\"a, private, b\"") == "private, no-cache=\"a, private, b\""
    # A quoted `public` is a field name, not the directive, so the argument is kept as it came.
    # The split on every `,` dropped it from the middle of the list: `no-cache="a, b"`.
    @test cache_control("no-cache=\"a, public, b\", max-age=5") == "private, no-cache=\"a, public, b\", max-age=5"
    # An escaped quote does not close the string, so `private` is still inside it. A reader that
    # ignored the backslash would close the string there and find a bare `private` after it.
    @test cache_control("public, no-cache=\"a\\\", private, b\"") == "private, no-cache=\"a\\\", private, b\""
end

@testset "only a bare private or no-store is private already" begin
    # A qualified `private` lets a shared cache store everything it does not name (RFC 9111
    # §5.2.2.7), `Set-Cookie` included unless listed; the bare `private` replaces it.
    @test cache_control("private=\"x, y\"") == "private"
    @test cache_control("public, private=\"Set-Cookie\", max-age=60") == "private, max-age=60"
    for value in ("private", "PRIVATE", "no-store", "private, max-age=60", "max-age=0, No-Store")
        @test cache_control(value) == value
    end
end

@testset "a malformed directive is dropped, so it cannot carry a public through" begin
    # Unterminated: everything after the open quote is one element, and it is not written back.
    @test cache_control("max-age=5, foo=\"x, public") == "private, max-age=5"
    @test cache_control("no-cache=\"x\\") == "private"
    # A quote anywhere but right after `=`, or text after the closing quote.
    @test cache_control("x\"y, public, \"z, max-age=5") == "private, max-age=5"
    @test cache_control("no-cache=\"x\"y, public") == "private"
    # Invalid UTF-8 inside the quotes is content: nothing throws, and the `private` stays quoted.
    @test cache_control("public, no-cache=\"\xff, private, b\"") == "private, no-cache=\"\xff, private, b\""
end

@testset "a bare private beside a malformed directive does not count" begin
    # A cache that opens a quote at any `"` reads these `private`s as quoted content.
    @test cache_control("public, x\"y, private, \"z") == "private"
    @test cache_control("public, a = \"x, private, y\"") == "private"
    # Two lines: a cache that joins them (RFC 9110 §5.3) lets the first one's open quote swallow
    # the second. The `X-Other` keeps HTTP.jl from folding the adjacent lines into one.
    response = Response(200, ["Cache-Control" => "public, no-cache=\"x", "X-Other" => "1", "Cache-Control" => "private"])
    _mark_private!(response)
    @test [h.second for h in response.headers if lowercase(h.first) == "cache-control"] == ["private"]
end

@testset "reading a Cache-Control that is already private allocates nothing" begin
    headers() = ["Vary" => "Cookie", "Cache-Control" => "private, no-cache=\"a, b\", max-age=60"]
    @testset let fresh = allocs(() -> Response(200, headers())),
                 mark = allocs(() -> _mark_private!(Response(200, headers())))
        @test mark.count == fresh.count
    end
end
end
