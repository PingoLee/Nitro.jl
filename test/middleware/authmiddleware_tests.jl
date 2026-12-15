@testitem "Auth middleware" tags=[:middleware, :auth, :network] setup=[NitroCommon] begin
using HTTP
using Nitro

port = get_free_port()
localhost = "http://$HOST:$port"

good_token = "goodtoken"
validate_token(token) = token == good_token ? Dict(:id => 1, :name => "TestUser") : nothing

@testset "BearerAuth unit tests (direct middleware calls)" begin
    # Build middleware around a simple handler that returns 200
    mw = BearerAuth(validate_token)
    handler = mw(req->HTTP.Response(200, "ok"))

    # Case A: header == "Bearer " (exactly the scheme + single space) -> nothing follows the scheme -> invalid
    reqA = HTTP.Request("GET", "/")
    HTTP.setheader(reqA, "Authorization" => "Bearer ")
    resA = handler(reqA)
    @test isa(resA, HTTP.Response)
    @test resA.status == 401

    # Case B: header == "Bearer  " (scheme + two spaces) -> token portion is whitespace, stripped to empty -> invalid
    reqB = HTTP.Request("GET", "/")
    HTTP.setheader(reqB, "Authorization" => "Bearer  ")
    resB = handler(reqB)
    @test isa(resB, HTTP.Response)
    @test resB.status == 401

    # Case C: valid token but invalid (validator returns nothing) -> EXPIRED_TOKEN (401)
    reqC = HTTP.Request("GET", "/")
    HTTP.setheader(reqC, "Authorization" => "Bearer badtoken")
    resC = handler(reqC)
    @test isa(resC, HTTP.Response)
    @test resC.status == 401

    # Case D: valid token -> handler should be invoked and return 200
    reqD = HTTP.Request("GET", "/")
    HTTP.setheader(reqD, "Authorization" => "Bearer $good_token")
    resD = handler(reqD)
    @test isa(resD, HTTP.Response)
    @test resD.status == 200
    @test text(resD) == "ok"
end


# Set up route with AuthMiddleware
urlpatterns("/auth",
    path("/protected", function(req)
        # Return user info from context
        user = getuser(req)
        return HTTP.Response(200, "Hello, $(user[:name])!")
    end, method="GET", middleware=[BearerAuth(validate_token)]),
)

# Start server for tests
serve(port=port, host=HOST, async=true, show_errors=false, show_banner=false, access_log=nothing)

@testset "BearerAuth Middleware Tests" begin

    # No Authorization header
    @test_throws HTTP.StatusError HTTP.get("$localhost/auth/protected")

    # Malformed header (wrong scheme)
    @test_throws HTTP.StatusError HTTP.get("$localhost/auth/protected"; headers=Dict("Authorization" => "Basic abcdef"))

    # Malformed header (empty token)
    @test_throws HTTP.StatusError HTTP.get("$localhost/auth/protected"; headers=Dict("Authorization" => "Bearer "))

    # Malformed header (passes length check but token is whitespace -> stripped to empty)
    @test_throws HTTP.StatusError HTTP.get("$localhost/auth/protected"; headers=Dict("Authorization" => "Bearer  "))

    # Malformed header (no trailing space - wrong format)
    @test_throws HTTP.StatusError HTTP.get("$localhost/auth/protected"; headers=Dict("Authorization" => "Bearer"))

    # Invalid token
    @test_throws HTTP.StatusError HTTP.get("$localhost/auth/protected"; headers=Dict("Authorization" => "Bearer badtoken"))

    r = HTTP.get("$localhost/auth/protected"; headers=Dict("Authorization" => "Bearer $good_token"))
    @test r.status == 200
    @test text(r) == "Hello, TestUser!"
end

@testset "Reused const error Response survives repeated requests (HTTP.jl footgun guard)" begin
    # `BearerAuth` returns the module-level `const EXPIRED_TOKEN` / `INVALID_HEADER`
    # `Response` objects (String bodies) on every rejection. HTTP.jl's own write path would
    # consume the String body's single-use `BytesBody` cursor on first send and serve an
    # empty/truncated body on every reuse afterwards; Nitro's `_write_response_body!`
    # (src/core/transport.jl) writes `BytesBody.data` directly, non-destructively. Hit each shared
    # const several times on a kept-alive connection and assert the body is intact every
    # time — a regression to HTTP's consuming writer would empty or truncate these here.
    for _ in 1:4
        r = HTTP.get("$localhost/auth/protected";
                     headers=Dict("Authorization" => "Bearer badtoken"), status_exception=false)
        @test r.status == 401
        @test text(r) == "Unauthorized: Invalid or expired token"     # const EXPIRED_TOKEN
    end
    for _ in 1:4
        r = HTTP.get("$localhost/auth/protected"; status_exception=false)
        @test r.status == 401
        @test text(r) == "Unauthorized: Missing or invalid Authorization header"  # const INVALID_HEADER
    end
end

@testset "CookieAuthMiddleware unit tests" begin
    # Build middleware
    mw = CookieAuthMiddleware(validate_token, cookie_name="my_auth_cookie")
    handler = mw(req->HTTP.Response(200, "ok"))
    secret = "auth-secret-0123456789abcdefghijklmnop"
    encrypted_mw = CookieAuthMiddleware(validate_token, cookie_name="my_auth_cookie", secret_key=secret)
    encrypted_handler = encrypted_mw(req->HTTP.Response(200, "ok"))

    # Case A: Missing cookie
    reqA = HTTP.Request("GET", "/")
    resA = handler(reqA)
    @test resA.status == 401
    @test contains(text(resA), "Missing or invalid authentication cookie")

    # Case B: Invalid token (validator returns nothing)
    reqB = HTTP.Request("GET", "/")
    HTTP.setheader(reqB, "Cookie" => "my_auth_cookie=badtoken")
    resB = handler(reqB)
    @test resB.status == 401
    @test contains(text(resB), "Invalid or expired token")

    # Case C: Valid token
    reqC = HTTP.Request("GET", "/")
    HTTP.setheader(reqC, "Cookie" => "my_auth_cookie=$good_token")
    resC = handler(reqC)
    @test resC.status == 200
    @test text(resC) == "ok"
    @test Nitro.Core._state(reqC).user[:name] == "TestUser"

    # Case D: Valid encrypted cookie
    login_res = HTTP.Response(200)
    set_cookie!(login_res, "my_auth_cookie", good_token, encrypted=true, secret_key=secret)
    reqD = HTTP.Request("GET", "/")
    HTTP.setheader(reqD, "Cookie" => HTTP.header(login_res, "Set-Cookie"))
    resD = encrypted_handler(reqD)
    @test resD.status == 200
    @test text(resD) == "ok"
    @test Nitro.Core._state(reqD).user[:name] == "TestUser"

    # Case E: Invalid encrypted cookie should be rejected as unauthorized, not raise
    wrong_res = HTTP.Response(200)
    set_cookie!(wrong_res, "my_auth_cookie", good_token, encrypted=true, secret_key="wrong-secret-0123456789abcdefghijklmnop")
    reqE = HTTP.Request("GET", "/")
    HTTP.setheader(reqE, "Cookie" => HTTP.header(wrong_res, "Set-Cookie"))
    resE = encrypted_handler(reqE)
    @test resE.status == 401
    @test contains(text(resE), "Missing or invalid authentication cookie")

    # Case F (error contract regression): a THROWING validator (e.g. jwt_validator on an
    # expired/malformed token) must be a clean 401, never an unhandled exception → 500.
    throwing_mw = CookieAuthMiddleware(_ -> error("boom"), cookie_name="my_auth_cookie")
    throwing_handler = throwing_mw(req->HTTP.Response(200, "ok"))
    reqF = HTTP.Request("GET", "/")
    HTTP.setheader(reqF, "Cookie" => "my_auth_cookie=whatever")
    resF = throwing_handler(reqF)
    @test resF.status == 401
    @test contains(text(resF), "Invalid or expired token")

    # Case G: a (user, claims) tuple return populates both context slots (same contract
    # as BearerAuth).
    tuple_mw = CookieAuthMiddleware(token -> (Dict("uid" => 1), Dict("sub" => "1")), cookie_name="my_auth_cookie")
    tuple_handler = tuple_mw(req->HTTP.Response(200, "ok"))
    reqG = HTTP.Request("GET", "/")
    HTTP.setheader(reqG, "Cookie" => "my_auth_cookie=$good_token")
    @test tuple_handler(reqG).status == 200
    @test Nitro.Core._state(reqG).user == Dict("uid" => 1)
    @test Nitro.Core._state(reqG).auth_claims == Dict("sub" => "1")

    # Case H: a two-argument validator receives the request (arity dispatch, like
    # BearerAuth).
    seen_req = Ref{Any}(nothing)
    twoarg_mw = CookieAuthMiddleware((token, req) -> (seen_req[] = req; Dict("uid" => 2)), cookie_name="my_auth_cookie")
    twoarg_handler = twoarg_mw(req->HTTP.Response(200, "ok"))
    reqH = HTTP.Request("GET", "/")
    HTTP.setheader(reqH, "Cookie" => "my_auth_cookie=$good_token")
    @test twoarg_handler(reqH).status == 200
    @test seen_req[] === reqH

    # Case I (#24): a tuple whose USER half is nothing is unauthenticated, not a request
    # with a nil user. This matches `jwt_validator`, which maps a `user_validator`
    # returning nothing to a 401 rather than to a `(nothing, principal)` tuple.
    nil_user_mw = CookieAuthMiddleware(token -> (nothing, Dict("sub" => "1")), cookie_name="my_auth_cookie")
    nil_user_handler = nil_user_mw(req->HTTP.Response(200, "ok"))
    reqI = HTTP.Request("GET", "/")
    HTTP.setheader(reqI, "Cookie" => "my_auth_cookie=$good_token")
    resI = nil_user_handler(reqI)
    @test resI.status == 401
    @test contains(text(resI), "Invalid or expired token")
    # Neither slot is populated — the handler never ran.
    @test !(Nitro.Core._state(reqI).user !== nothing)
    @test !(Nitro.Core._state(reqI).auth_claims !== nothing)
end

terminate()


end
# ── #254 ────────────────────────────────────────────────────────────────────────────────────
#
# Deliberately a SEPARATE testitem, and deliberately NOT tagged `:network`: every assertion
# calls the middleware closure directly, so it binds no socket and the `--skip-tags network`
# fast pass over the suite covers it.
#
# These all throw the exception SYNTHETICALLY rather than exhausting a real stack. That is not
# a shortcut around a hazard, it is the correct test: the narrowing is `isa` dispatch inside a
# catch block, so `throw(StackOverflowError())` exercises the identical branch, while a real
# stack overflow would leave the test process in the state Julia itself describes as
# "possibly corrupted" — poisoning every item scheduled after it in that process. The
# end-to-end path — a real `[[[[…` bearer token or cookie through `jwt_validator` — runs in
# disposable child processes: the AUTH* steps of the deeply-nested-request testitem in
# test/bodyparser_tests.jl. Since #314 that token is an ordinary 401: `decode_jwt` caps the
# header segment, bounds JSON depth, and decodes the claims only after the signature.
@testitem "Auth middleware — unrecoverable errors are not swallowed (#254)" tags=[:middleware, :auth] setup=[NitroCommon] begin
using HTTP
using Nitro

# The three conditions the runtime raises about ITSELF, not about the token.
const UNRECOVERABLE = (InterruptException(), StackOverflowError(), OutOfMemoryError())

@testset "BearerAuth propagates $(typeof(ex))" for ex in UNRECOVERABLE
    handler = BearerAuth(_ -> throw(ex))(req -> HTTP.Response(200, "ok"))
    req = HTTP.Request("GET", "/")
    HTTP.setheader(req, "Authorization" => "Bearer whatever")
    @test_throws typeof(ex) handler(req)
end

@testset "CookieAuthMiddleware propagates $(typeof(ex))" for ex in UNRECOVERABLE
    handler = CookieAuthMiddleware(_ -> throw(ex), cookie_name="my_auth_cookie")(req -> HTTP.Response(200, "ok"))
    req = HTTP.Request("GET", "/")
    HTTP.setheader(req, "Cookie" => "my_auth_cookie=whatever")
    @test_throws typeof(ex) handler(req)
end

# The contract that must NOT regress. The carve-out is three named types, not "throwing
# validators now 500" — an ordinary failure (a DB lookup, an expired token, a bad secret) is
# still the documented 401, and that is the whole reason this is a deny-list and not the
# allow-list `decode_jwt` uses one layer down.
@testset "ordinary validator failures are still 401" begin
    for thrower in (_ -> error("boom"),
                    _ -> throw(ArgumentError("bad")),
                    _ -> throw(KeyError(:missing)),
                    _ -> throw(Nitro.Auth.AuthError("expired")))
        bearer = BearerAuth(thrower)(req -> HTTP.Response(200, "ok"))
        reqB = HTTP.Request("GET", "/")
        HTTP.setheader(reqB, "Authorization" => "Bearer whatever")
        resB = bearer(reqB)
        @test resB.status == 401
        @test contains(text(resB), "Invalid or expired token")

        cookie = CookieAuthMiddleware(thrower, cookie_name="my_auth_cookie")(req -> HTTP.Response(200, "ok"))
        reqC = HTTP.Request("GET", "/")
        HTTP.setheader(reqC, "Cookie" => "my_auth_cookie=whatever")
        resC = cookie(reqC)
        @test resC.status == 401
        @test contains(text(resC), "Invalid or expired token")
    end
end

# A validator that succeeds is untouched by any of this.
@testset "a working validator is unaffected" begin
    handler = BearerAuth(t -> Dict(:id => 1))(req -> HTTP.Response(200, "ok"))
    req = HTTP.Request("GET", "/")
    HTTP.setheader(req, "Authorization" => "Bearer good")
    @test handler(req).status == 200
    @test Nitro.Core._state(req).user == Dict(:id => 1)
end

end

# ── #314 ────────────────────────────────────────────────────────────────────────────────────
#
# The header cap through both auth middlewares and the stock `jwt_validator`. The oversized
# token is GENUINELY signed and only ~1 KB, far too shallow to overflow anything: what rejects
# it is the cap alone, and the pre-#314 decoder accepted it. Direct closure calls, no socket.
@testitem "Auth middleware — an oversized JWT header is a 401 (#314)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
using HTTP, JSON
using Nitro

key = "k"^32
raw64(str) = Nitro.Crypto.base64url_encode(Vector{UInt8}(codeunits(str)))
sign(input) = string(input, ".", Nitro.Crypto.base64url_encode(Nitro.Auth._hmac_sha256(key, input)))
claims = raw64(JSON.json(Dict("sub" => "1", "iat" => trunc(Int, time()), "exp" => trunc(Int, time()) + 60)))
oversized = sign(string(raw64(JSON.json(Dict("alg" => "HS256", "typ" => "JWT", "x" => "a"^800))), ".", claims))
control = Nitro.Auth.encode_jwt(Dict("sub" => "1"), key; expires_in = 60)
@test ncodeunits(first(split(oversized, '.'))) > 1024

ok(req) = HTTP.Response(200, "ok")
bearer = BearerAuth(Nitro.Auth.jwt_validator(key))(ok)
cookie = CookieAuthMiddleware(Nitro.Auth.jwt_validator(key))(ok)
via_bearer(tok) = bearer(HTTP.Request("GET", "/", ["Authorization" => "Bearer " * tok])).status
via_cookie(tok) = cookie(HTTP.Request("GET", "/", ["Cookie" => "auth_token=" * tok])).status

@test via_bearer(control) == 200
@test via_cookie(control) == 200
@test via_bearer(oversized) == 401
@test via_cookie(oversized) == 401
end

# ── #310 ────────────────────────────────────────────────────────────────────────────────────
#
# `session_user_validator` through the real request path: any anonymous visitor can hold a stored
# session -- one a cart write created, or an empty one `CSRFMiddleware` kept for its token (#317) --
# so the validator's answer for an anonymous one is what decides whether `CookieAuthMiddleware`
# authenticates everybody. In-process (`internalrequest`), no socket.
@testitem "Auth middleware — an anonymous session does not authenticate (#310)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
using HTTP
using Nitro

session_cookie(r) = match(r"nitro_session=([^;]+)", HTTP.header(r, "Set-Cookie"))[1]

app = App(mod = @__MODULE__)
store = MemoryStore()
session_auth = CookieAuthMiddleware(Nitro.Auth.session_user_validator(store); cookie_name = "nitro_session")
urlpatterns(app, "",
    path("/cart/add", req -> (push!(get!(getsession(req), "cart", Int[]), 101); "added")),
    path("/login", req -> (getsession(req)["user_id"] = 42; "in")),
    # Keeps an EMPTY session, the way `CSRFMiddleware` does for an anonymous visitor's token.
    # Since #317 a new session nothing marks or writes is not saved at all -- there would be no
    # empty session to test.
    path("/touch", req -> (Nitro.Core._state(req).session_modified = true; "touched")),
    path("/api/me", req -> repr(getuser(req)); middleware = [session_auth]))
mw = [SessionMiddleware(store = store, secure = false)]
get_with(target, sid) = internalrequest(app, HTTP.Request("GET", target, ["Cookie" => "nitro_session=$sid"]); middleware = mw)

@testset "an anonymous cart session is a 401, not the cart as a user" begin
    sid = session_cookie(internalrequest(app, HTTP.Request("GET", "/cart/add"); middleware = mw))
    r = get_with("/api/me", sid)
    @test r.status == 401
    @test contains(text(r), "Invalid or expired token")
end

@testset "an empty anonymous session is a 401" begin
    sid = session_cookie(internalrequest(app, HTTP.Request("GET", "/touch"); middleware = mw))
    @test get_with("/api/me", sid).status == 401
end

@testset "a logged-in session authenticates as the stored id" begin
    sid = session_cookie(internalrequest(app, HTTP.Request("GET", "/login"); middleware = mw))
    r = get_with("/api/me", sid)
    @test r.status == 200
    @test text(r) == "42"
end

end

# ── #313 ────────────────────────────────────────────────────────────────────────────────────
#
# A validator's return value is an identity or a rejection, never a yes/no. Before #313 only
# `nothing`/`missing` were rejections, so a predicate validator that answered `false` for a
# WRONG key authenticated the request with `getuser(req) == false`. Direct closure calls plus
# one in-process request; no socket.
@testitem "Auth middleware — a non-identity never authenticates (#313)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
using HTTP
using Nitro

const NON_IDENTITIES = (false, true, "", missing, Dict{String,Any}(), Principal(Dict{String,Any}()))

bearer_req() = HTTP.Request("GET", "/", ["Authorization" => "Bearer whatever"])
cookie_req() = HTTP.Request("GET", "/", ["Cookie" => "auth_token=whatever"])

@testset "$(repr(bogus)) is a 401, alone or as the user half of a tuple" for bogus in NON_IDENTITIES
    for (mw, mkreq) in ((BearerAuth, bearer_req), (CookieAuthMiddleware, cookie_req))
        for returned in (bogus, (bogus, Dict("sub" => "1")))
            ran = Ref(false)
            handler = mw(_ -> returned)(req -> (ran[] = true; HTTP.Response(200, "ok")))
            req = mkreq()
            res = handler(req)
            @test res.status == 401
            @test contains(text(res), "Invalid or expired token")
            @test !ran[]
            @test !(Nitro.Core._state(req).user !== nothing)
            @test !(Nitro.Core._state(req).auth_claims !== nothing)
        end
    end
end

@testset "0, a string id, an id-less Principal and a claim-less signer are still identities" begin
    for real in (0, "alice", Principal(Dict{String,Any}("action" => "sync")),
                 Principal(Dict{String,Any}(); id = "service-a", kid = "service-a", source = :kid))
        handler = BearerAuth(_ -> real)(req -> HTTP.Response(200, "ok"))
        req = bearer_req()
        @test handler(req).status == 200
        @test Nitro.Core._state(req).user == real
    end
end

# The issue's reproduction, through `path(...; middleware=...)`.
@testset "a predicate validator with the wrong key is a 401" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/pred", req -> "user = $(repr(getuser(req)))"; middleware = [BearerAuth(t -> t == "s3cr3t")]),
        path("/named", req -> "user = $(repr(getuser(req)))";
             middleware = [BearerAuth(t -> t == "s3cr3t" ? "api-client" : nothing)]))
    wrong = internalrequest(app, HTTP.Request("GET", "/pred", ["Authorization" => "Bearer WRONG"]))
    @test wrong.status == 401
    # The predicate authenticates nobody, the right key included — that is the contract.
    @test internalrequest(app, HTTP.Request("GET", "/pred", ["Authorization" => "Bearer s3cr3t"])).status == 401
    # Naming the caller is the fix the docs give.
    named = internalrequest(app, HTTP.Request("GET", "/named", ["Authorization" => "Bearer s3cr3t"]))
    @test named.status == 200
    @test text(named) == "user = \"api-client\""
    @test internalrequest(app, HTTP.Request("GET", "/named", ["Authorization" => "Bearer WRONG"])).status == 401
end

end

@testitem "Auth middleware — a non-ASCII Authorization header is a 401, not a 500 (#326)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
using HTTP
using Nitro

# `_extract_token` measured the header with `length` (characters) and sliced it by that count
# (bytes): `Bearer éé` ended the slice mid-character -> StringIndexError -> a 500 with a logged
# backtrace, once per request, for anyone.
seen = String[]
validator(token) = (push!(seen, token); token == "ключ" ? Dict("sub" => "u") : nothing)
handler = BearerAuth(validator)(req -> HTTP.Response(200, "ok"))
call(value) = handler(HTTP.Request("GET", "/", ["Authorization" => value]))

@test call("Bearer éé").status == 401
@test call("Bearer abcé").status == 401            # ends in a multibyte character
@test call("Bearer é").status == 401
@test seen == ["éé", "abcé", "é"]                  # the token reached the validator whole
@test call("Bearer ключ").status == 200

# A non-ASCII scheme, configured by the app.
handler2 = BearerAuth(t -> t == "tok" ? Dict("sub" => "u") : nothing; scheme = "Tökén")(
    req -> HTTP.Response(200, "ok"))
@test handler2(HTTP.Request("GET", "/", ["Authorization" => "Tökén tok"])).status == 200
@test handler2(HTTP.Request("GET", "/", ["Authorization" => "Tökén ü"])).status == 401

# `extract_auth_token` had the same character/byte mix-up (latent for an ASCII scheme).
req = HTTP.Request("GET", "/", ["Authorization" => "Tökén ключ"])
@test Nitro.Auth.extract_auth_token(req; scheme = "Tökén", cookie_name = nothing) == "ключ"
end

@testitem "Auth middleware — the auth scheme is case-insensitive (#470)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

# RFC 9110 §11.1: the auth-scheme is a case-insensitive token. Both readers used
# `startswith(header, "Bearer ")`, so `bearer x` was a 401 -- while `CSRFMiddleware` (#438)
# already read it as a bearer credential. All three now share one parser.
seen = String[]
validator(token) = (push!(seen, token); token == "x" ? Dict("sub" => "u") : nothing)
handler = BearerAuth(validator)(req -> HTTP.Response(200, "ok"))
call(value) = handler(HTTP.Request("GET", "/", ["Authorization" => value]))
extract(value) = Nitro.Auth.extract_auth_token(HTTP.Request("GET", "/", ["Authorization" => value]))

@testset "any case, SP or HTAB" begin
    for value in ("bearer x", "BEARER x", "bEaReR x", "Bearer\tx", "BEARER\tx", "bearer \t x",
                  "Bearer   x", "  bearer x  ")
        @test call(value).status == 200
        @test extract(value) == "x"
    end
end

@testset "still refused" begin
    for value in ("Bearerx", "bearerx", "Basic x", "Bearer", "bearer", "Bearer   ", "Bear x",
                  "Bearers x", "Bearer\0 x", "")
        @test call(value).status == 401
        @test extract(value) === nothing
    end
end

@testset "only ASCII letters fold" begin
    # `K` (U+212A KELVIN SIGN) lowercases to `k` under Unicode rules; it must not spell a scheme.
    kh = BearerAuth(t -> t == "x" ? "u" : nothing; scheme = "Key")(req -> HTTP.Response(200, "ok"))
    @test kh(HTTP.Request("GET", "/", ["Authorization" => "Key x"])).status == 401
    @test kh(HTTP.Request("GET", "/", ["Authorization" => "KEY x"])).status == 200
    # A configured non-ASCII scheme matches its own bytes exactly, case-folding only the ASCII.
    th = BearerAuth(t -> t == "x" ? "u" : nothing; scheme = "Tökén")(req -> HTTP.Response(200, "ok"))
    @test th(HTTP.Request("GET", "/", ["Authorization" => "TöKéN x"])).status == 200
    @test th(HTTP.Request("GET", "/", ["Authorization" => "TÖkén x"])).status == 401
end

@testset "malformed UTF-8 is a 401 or the validator's call, never a 500" begin
    empty!(seen)
    @test call("\xffearer x").status == 401          # a malformed scheme byte
    @test call("bearer\xff x").status == 401
    @test extract("\xffearer x") === nothing
    @test call("bearer \xff").status == 401          # a malformed token reaches the validator whole
    @test call("BEARER x\xff").status == 401
    @test seen == ["\xff", "x\xff"]
    @test extract("bearer \xff") == "\xff"
end

# Both layers on one route, through the request path: a lowercase bearer POST skips the CSRF
# check AND authenticates. Before #470 it skipped the check and was then refused.
@testset "CSRFMiddleware and BearerAuth agree" begin
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/api", req -> "user = $(getuser(req)["sub"])"; method = "POST",
             middleware = [CSRFMiddleware(repeat("k", 64)), BearerAuth(validator)]))
    post(value) = internalrequest(app, HTTP.Request("POST", "/api", ["Authorization" => value]))
    for value in ("Bearer x", "bearer x", "BEARER\tx")
        res = post(value)
        @test res.status == 200
        @test text(res) == "user = u"
    end
    @test post("Bearer wrong").status == 401         # CSRF skipped, the token still checked
    @test post("Basic x").status == 403              # not bearer: the CSRF check stays on
end
end

@testitem "extract_auth_token reads a cookie only when told to (#321)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro

# The auth cookie is an AMBIENT credential: a browser attaches it to a cross-site request
# too. The helper used to fall back to `auth_token` by default, so a "bearer-only" API
# built on it quietly accepted the cookie -- and with it, CSRF. It now matches `BearerAuth`.
cookie_only = HTTP.Request("GET", "/", ["Cookie" => "auth_token=from-cookie"])
@test Nitro.Auth.extract_auth_token(cookie_only) === nothing
@test Nitro.Auth.extract_auth_token(cookie_only; cookie_name = "auth_token") == "from-cookie"
@test Nitro.Auth.extract_auth_token(cookie_only; cookie_name = "other") === nothing

# The header still wins when both are present, with or without the opt-in.
both = HTTP.Request("GET", "/", ["Authorization" => "Bearer from-header", "Cookie" => "auth_token=from-cookie"])
@test Nitro.Auth.extract_auth_token(both) == "from-header"
@test Nitro.Auth.extract_auth_token(both; cookie_name = "auth_token") == "from-header"

# A statement of agreement, not a guard: BearerAuth did not change, so these two pass on the
# old code too. The `=== nothing` line above is what fails without the fix. They pin that the
# helper and the middleware agree -- neither reads a cookie unless given its name.
accept_any = BearerAuth(t -> Dict("sub" => t))(req -> HTTP.Response(200, "ok"))
@test accept_any(cookie_only).status == 401
@test accept_any(both).status == 200
end

# ── #515 ────────────────────────────────────────────────────────────────────────────────────
#
# The denial is the app's to shape: `unauthorized = (req, reason) -> HTTP.Response`. What it may
# NOT change is the decision -- a refused request stays refused, whatever the factory returns --
# and it is told only the coarse reason. Direct closure calls; no socket.
@testitem "Auth middleware — configurable denial responses (#515)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
using HTTP
using Nitro

const AM = Nitro.Core.Middleware.AuthMiddleware

struct JsonDenial end
(::JsonDenial)(req::HTTP.Request, reason::Symbol) = HTTP.Response(401, "{}")

# Records every reason it is called with, and answers with it so a test can read it back.
function recorder()
    seen = Symbol[]
    f = (req, reason) -> (push!(seen, reason); HTTP.Response(418, ["X-Reason" => String(reason)], "denied"))
    return f, seen
end
bearer(value) = HTTP.Request("GET", "/", ["Authorization" => value])
cookie(value) = HTTP.Request("GET", "/", ["Cookie" => "auth_token=$value"])

@testset "BearerAuth: each refusal is reported with its coarse reason" begin
    cases = (
        ("no header",           HTTP.Request("GET", "/"),       _ -> "u",                  :missing_credentials),
        ("another scheme",      bearer("Basic dXNlcg=="),       _ -> "u",                  :missing_credentials),
        ("empty credential",    bearer("Bearer "),              _ -> "u",                  :missing_credentials),
        ("validator: nothing",  bearer("Bearer t"),             _ -> nothing,              :invalid_credentials),
        ("validator throws",    bearer("Bearer t"),             _ -> error("expired"),     :invalid_credentials),
        ("validator: false",    bearer("Bearer t"),             _ -> false,                :invalid_credentials),
        ("tuple, no user",      bearer("Bearer t"),             _ -> (nothing, Dict("sub" => "1")), :invalid_credentials),
    )
    for (label, req, validator, reason) in cases
        f, seen = recorder()
        ran = Ref(false)
        res = BearerAuth(validator; unauthorized = f)(_ -> (ran[] = true; HTTP.Response(200)))(req)
        @test (label, res.status, HTTP.header(res, "X-Reason"), seen) == (label, 418, String(reason), [reason])
        @test (label, ran[]) == (label, false)
        @test !(Nitro.Core._state(req).user !== nothing)
    end
end

@testset "CookieAuthMiddleware: missing / undecryptable cookie vs a refused one" begin
    secret = "auth-secret-0123456789abcdefghijklmnop"
    other = HTTP.Response(200)
    set_cookie!(other, "auth_token", "t"; encrypted = true, secret_key = "wrong-secret-0123456789abcdefghijklmnop")
    wrong_key = HTTP.Request("GET", "/", ["Cookie" => HTTP.header(other, "Set-Cookie")])

    for (label, req, mw_kw, validator, reason) in (
            ("no cookie",      HTTP.Request("GET", "/"), (;),                      _ -> "u",     :missing_credentials),
            ("empty cookie",   cookie(""),               (;),                      _ -> "u",     :missing_credentials),
            ("wrong key",      wrong_key,                (; secret_key = secret),  _ -> "u",     :missing_credentials),
            ("validator: nothing", cookie("t"),          (;),                      _ -> nothing, :invalid_credentials))
        f, seen = recorder()
        ran = Ref(false)
        res = CookieAuthMiddleware(validator; unauthorized = f, mw_kw...)(_ -> (ran[] = true; HTTP.Response(200)))(req)
        @test (label, res.status, seen, ran[]) == (label, 418, [reason], false)
    end
end

@testset "an admitted request never calls the factory" begin
    for (mw, req) in ((BearerAuth, bearer("Bearer t")), (CookieAuthMiddleware, cookie("t")))
        f, seen = recorder()
        @test mw(_ -> "alice"; unauthorized = f)(_ -> HTTP.Response(200))(req).status == 200
        @test isempty(seen)
    end
end

@testset "without `unauthorized`, the responses are exactly today's consts" begin
    ok = _ -> HTTP.Response(200)
    @test BearerAuth(_ -> "u")(ok)(HTTP.Request("GET", "/")) === AM.INVALID_HEADER
    @test BearerAuth(_ -> nothing)(ok)(bearer("Bearer t")) === AM.EXPIRED_TOKEN
    @test CookieAuthMiddleware(_ -> "u")(ok)(HTTP.Request("GET", "/")) === AM.MISSING_COOKIE
    @test CookieAuthMiddleware(_ -> nothing)(ok)(cookie("t")) === AM.EXPIRED_TOKEN
end

@testset "a factory that returns no response fails closed" begin
    for bad in ((req, reason) -> nothing, (req, reason) -> Dict("error" => "Unauthorized"), (req, reason) -> 401)
        for (mw, req) in ((BearerAuth, bearer("Bearer t")), (CookieAuthMiddleware, cookie("t")),
                          (BearerAuth, HTTP.Request("GET", "/")))
            ran = Ref(false)
            handler = mw(_ -> nothing; unauthorized = bad)(_ -> (ran[] = true; HTTP.Response(200)))
            @test_throws ArgumentError handler(req)
            @test !ran[]
        end
    end
end

@testset "the factory must take (req, reason) -- checked when the middleware is built" begin
    for mw in (BearerAuth, CookieAuthMiddleware)
        @test_throws ArgumentError mw(_ -> "u"; unauthorized = req -> HTTP.Response(401))
        @test_throws ArgumentError mw(_ -> "u"; unauthorized = HTTP.Response(401))
        # A callable struct is fine; so is an untyped two-argument function.
        @test mw(_ -> nothing; unauthorized = JsonDenial())(_ -> HTTP.Response(200))(cookie("t")).status == 401
        @test mw(_ -> "u"; unauthorized = (req, _) -> HTTP.Response(401)) isa Function
    end
end

@testset "an unrecoverable validator error still propagates, past the factory (#254)" begin
    f, seen = recorder()
    handler = BearerAuth(_ -> throw(InterruptException()); unauthorized = f)(_ -> HTTP.Response(200))
    @test_throws InterruptException handler(bearer("Bearer t"))
    @test isempty(seen)
end

# The issue's shape: one JSON error contract for every auth failure, through `path`.
@testset "a JSON 401 contract end to end" begin
    unauthorized = (req, _) -> Res.json(Dict("error" => "Unauthorized"); status = 401)
    app = App(mod = @__MODULE__)
    urlpatterns(app, "",
        path("/api", req -> "hi $(getuser(req))";
             middleware = [BearerAuth(t -> t == "k" ? "client" : nothing; unauthorized)]))
    for req in (HTTP.Request("GET", "/api"), HTTP.Request("GET", "/api", ["Authorization" => "Bearer nope"]))
        res = internalrequest(app, req)
        @test res.status == 401
        @test text(res) == "{\"error\":\"Unauthorized\"}"
        @test startswith(HTTP.header(res, "Content-Type"), "application/json")
    end
    @test text(internalrequest(app, HTTP.Request("GET", "/api", ["Authorization" => "Bearer k"]))) == "hi client"
end

end

@testitem "Auth middleware — a validator's arity is decided once per type, and sees redefinition (#546)" tags=[:middleware, :auth] setup=[NitroCommon] begin
using HTTP
using Nitro

bearer(t) = HTTP.Request("GET", "/", ["Authorization" => "Bearer $t"])
ok = _ -> HTTP.Response(200)

@testset "one- and two-argument token validators get what they declare" begin
    for mw in (BearerAuth, CookieAuthMiddleware)
        seen = Ref{Any}(nothing)
        one = mw(t -> (seen[] = (t,); "u"); cookie_name = "c")(ok)
        two = mw((t, r) -> (seen[] = (t, r); "u"); cookie_name = "c")(ok)
        for (handler, arity) in ((one, 1), (two, 2))
            req = mw === BearerAuth ? bearer("tok") : HTTP.Request("GET", "/", ["Cookie" => "c=tok"])
            @test handler(req).status == 200
            @test (mw, length(seen[])) == (mw, arity)
            arity == 2 && @test seen[][2] === req
        end
    end
end

# The memo is keyed on the world counter, not stored when the middleware was built: a method
# added to the validator afterwards -- what Revise does -- is used on the very next request.
struct GrowingValidator <: Function end
(::GrowingValidator)(t) = "one:$t"

@testset "a two-argument method added after the first request is seen on the next" begin
    who = Ref{Any}(nothing)
    handler = BearerAuth(GrowingValidator())(req -> (who[] = getuser(req); HTTP.Response(200)))
    @test handler(bearer("a")).status == 200
    @test who[] == "one:a"
    @eval (::GrowingValidator)(t, req) = "two:$t"
    @test handler(bearer("b")).status == 200
    @test who[] == "two:b"
end

@testset "jwt_validator's user_validator: (principal), (principal, req), and no request" begin
    key = jwtkey("arity-secret")
    token = Nitro.Auth.encode_jwt(Dict("sub" => "7"), key; expires_in = 60)
    req = bearer(token)
    one = Nitro.Auth.jwt_validator(key; user_validator = p -> "one:$(p.id)")
    two = Nitro.Auth.jwt_validator(key; user_validator = (p, r) -> (r === req || r === nothing) ? "two:$(p.id):$(r === nothing)" : nothing)
    @test first(one(token, req)) == "one:7"
    @test first(one(token)) == "one:7"
    @test first(two(token, req)) == "two:7:false"
    @test first(two(token)) == "two:7:true"
end

# A `where` clause makes a method's signature a `UnionAll`, which has no `parameters` field. The
# arity check read it anyway and threw a `FieldError` on every request, which the middleware's catch
# turned into a 401: the validator was never called, and nothing was logged (#627).
@testset "a validator with a `where` clause is called, with the arity it declares (#627)" begin
    one_where = ((t::T) where {T<:AbstractString}) -> "one:$t"
    two_where = ((t::T, r::R) where {T<:AbstractString, R}) -> "two:$t:$(r isa HTTP.Request)"
    @test !Nitro.Core.Util._has_two_arg_method(one_where)
    @test Nitro.Core.Util._has_two_arg_method(two_where)
    for mw in (BearerAuth, CookieAuthMiddleware), (validator, expected) in ((one_where, "one:tok"),
                                                                           (two_where, "two:tok:true"))
        who = Ref{Any}(nothing)
        handler = mw(validator; cookie_name = "c")(req -> (who[] = getuser(req); HTTP.Response(200)))
        req = mw === BearerAuth ? bearer("tok") : HTTP.Request("GET", "/", ["Cookie" => "c=tok"])
        @test (mw, handler(req).status) == (mw, 200)
        @test (mw, who[]) == (mw, expected)
    end

    key = jwtkey("where-secret")
    token = Nitro.Auth.encode_jwt(Dict("sub" => "7"), key; expires_in = 60)
    one = Nitro.Auth.jwt_validator(key; user_validator = ((p::P) where {P}) -> "one:$(p.id)")
    two = Nitro.Auth.jwt_validator(key;
        user_validator = ((p::P, r::R) where {P, R}) -> "two:$(p.id):$(r === nothing)")
    @test first(one(token, bearer(token))) == "one:7"
    @test first(one(token)) == "one:7"
    @test first(two(token, bearer(token))) == "two:7:false"
    @test first(two(token)) == "two:7:true"
    # Through the middleware, as an app wires it.
    @test BearerAuth(two)(ok)(bearer(token)).status == 200
end

# Before #546 every credentialed request asked `Base.methods(validator)`, a walk that allocates a
# `MethodList`. Under the suite's flags that request measured 20 allocations, and 11 without the
# walk; the bound sits between the two.
@testset let handler = BearerAuth(t -> "u")(ok), req = bearer("tok"),
             per_request = allocs(() -> handler(req)),
             methods_walk = allocs(() -> any(m -> length(m.sig.parameters) == 2, Base.methods(handler)))
    @test methods_walk.count >= 5          # the positive control: the walk this removed allocates
    @test per_request.count <= 15
end
end

@testitem "Auth middleware — jwt_validator refuses a refresh token on every route (#231)" tags=[:middleware, :auth, :security] setup=[NitroCommon] begin
    using Test
    using HTTP
    using Nitro
    using Nitro.Auth

    # One secret for both kinds of token: the tutorial's "if you share one key" case. A route with
    # no `claim_required("token_use", "access")` guard must still refuse the refresh token.
    secret = jwtkey("shared")
    refresh = issue_refresh_token(MemoryRefreshTokenStore(), "42"; secret)
    handmade = encode_jwt(Dict("sub" => "42", "token_use" => "refresh"), secret; expires_in = 600)
    access = encode_jwt(Dict("sub" => "42", "token_use" => "access"), secret; expires_in = 600)
    plain = encode_jwt(Dict("sub" => "42"), secret; expires_in = 600)   # no token_use: unchanged

    looked_up = Ref(0)
    validator = jwt_validator(secret)
    with_user = jwt_validator(secret; user_validator = p -> (looked_up[] += 1; p.id))
    @test_throws AuthError validator(refresh)

    reached = Ref(0)
    inner = req -> (reached[] += 1; HTTP.Response(200, "ok"))
    function bearer(mw, token)
        req = HTTP.Request("GET", "/drivers")
        HTTP.setheader(req, "Authorization" => "Bearer $token")
        return mw(inner)(req)
    end
    function cookie(mw, token)
        req = HTTP.Request("GET", "/drivers")
        HTTP.setheader(req, "Cookie" => "auth_token=$token")
        return mw(inner)(req)
    end

    for v in (validator, with_user)
        @test bearer(BearerAuth(v), refresh).status == 401
        @test bearer(BearerAuth(v), handmade).status == 401
        @test cookie(CookieAuthMiddleware(v), refresh).status == 401
        @test cookie(CookieAuthMiddleware(v), handmade).status == 401
    end
    # Refused before the app's user lookup runs, and before the handler.
    @test looked_up[] == 0
    @test reached[] == 0

    for v in (validator, with_user)
        @test bearer(BearerAuth(v), access).status == 200
        @test bearer(BearerAuth(v), plain).status == 200
        @test cookie(CookieAuthMiddleware(v), access).status == 200
        @test cookie(CookieAuthMiddleware(v), plain).status == 200
    end
    @test reached[] == 8
    @test looked_up[] == 4
end
