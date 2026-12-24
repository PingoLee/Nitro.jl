@testitem "Cookies" tags=[:core] setup=[NitroCommon] begin

using Nitro
using Nitro.Types
using HTTP
using Test
using Dates
using SHA

# Access Cookies module from Nitro to avoid ambiguity
const Cookies = Nitro.Cookies
# HTTP.jl v2 also exports `Cookie`; import Nitro's extractor explicitly to disambiguate.
using Nitro: Cookie

# The app the out-of-request `set_cookie!` calls write with: `set_cookie!` takes the app since
# #1073, and this item's own one has the default cookie configuration a reset global app has.
const capp = App(mod = @__MODULE__)

@testset "Cookies with Encrypted Values" begin

    secret = "repro-token-1234567890-1234567890"

    # ============================================================================
    # REQUEST COOKIE TESTS (from incoming HTTP requests)
    # ============================================================================

    @testset "REQUEST: Cookie Retrieval with Quotes in Encrypted Value" begin
        data = "user-123"
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "my_session")
        value_with_quotes = "\"$encrypted_value\""

        req = Request("GET", "/", ["Cookie" => "my_session=$value_with_quotes"])
        result = Cookies.get_cookie(req, "my_session", encrypted=true, secret_key=secret)

        @test result == data
    end

    @testset "REQUEST: Without Quotes in Encrypted Value" begin
        data = "user-456"
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "my_session")

        req = Request("GET", "/", ["Cookie" => "my_session=$encrypted_value"])
        result = Cookies.get_cookie(req, "my_session", encrypted=true, secret_key=secret)

        @test result == data
    end

    @testset "REQUEST: Non-Encrypted Cookie Value" begin
        data = "plain-value"
        req = Request("GET", "/", ["Cookie" => "my_session=$data"])
        result = Cookies.get_cookie(req, "my_session", encrypted=false)

        @test result == data
    end

    @testset "REQUEST: Double Quotes non-Encrypted Cookie Value" begin
        data = "plain-value-quoted"
        double_quoted_data = "\"$data\""

        req = Request("GET", "/", ["Cookie" => "my_session=$double_quoted_data"])
        result = Cookies.get_cookie(req, "my_session", encrypted=false)

        @test result == data
    end

    @testset "REQUEST: Missing Cookie" begin
        req = Request("GET", "/")
        result = Cookies.get_cookie(req, "non_existent_cookie", encrypted=true, secret_key=secret)

        @test result === nothing
    end

    @testset "REQUEST: Empty Cookie Value" begin
        req = Request("GET", "/", ["Cookie" => "empty_cookie="])
        result = Cookies.get_cookie(req, "empty_cookie", encrypted=false)

        @test result == ""
    end

    @testset "REQUEST: Multiple Cookies" begin
        data1 = "value1"
        data2 = "value2"
        encrypted_value2 = Cookies.encrypt_payload(secret, data2; purpose = "cookie2")

        req = Request("GET", "/", ["Cookie" => "cookie1=$data1; cookie2=$encrypted_value2"])
        result1 = Cookies.get_cookie(req, "cookie1", encrypted=false)
        result2 = Cookies.get_cookie(req, "cookie2", encrypted=true, secret_key=secret)

        @test result1 == data1
        @test result2 == data2
    end

    @testset "REQUEST: Cookie Names Are Case-Sensitive (#329)" begin
        # This used to assert the opposite -- `MY_SESSION` read as `my_session` -- and that is
        # the defect: cookie names are case-sensitive (RFC 6265 §4.1.1), and folding case let
        # `__HOST-x` shadow the prefix-protected `__Host-x` ("Cookie Crumbles").
        data = "case-test"
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "MY_SESSION")

        req = Request("GET", "/", ["Cookie" => "MY_SESSION=$encrypted_value"])
        @test Cookies.get_cookie(req, "my_session", encrypted=true, secret_key=secret) === nothing
        @test Cookies.get_cookie(req, "MY_SESSION", encrypted=true, secret_key=secret) == data
    end

    @testset "REQUEST: Cookie Value with Special Characters" begin
        data = "value_with_special_chars_!@#\$%^&*()"
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "special_cookie")

        req = Request("GET", "/", ["Cookie" => "special_cookie=$encrypted_value"])
        result = Cookies.get_cookie(req, "special_cookie", encrypted=true, secret_key=secret)

        @test result == data
    end

    @testset "REQUEST: Whitespace Handling in Cookie Value" begin
        data = "whitespace-test"
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "spaced_cookie")

        req = Request("GET", "/", ["Cookie" => "spaced_cookie = $encrypted_value "])
        result = Cookies.get_cookie(req, "spaced_cookie", encrypted=true, secret_key=secret)

        @test result == data
    end

    @testset "REQUEST: Cookie Value is Just Quotes" begin
        req = Request("GET", "/", ["Cookie" => "empty_quoted=\"\""])
        result = Cookies.get_cookie(req, "empty_quoted", encrypted=false)

        @test result == ""
    end

    @testset "REQUEST: Very Large Cookie Value" begin
        data = "a"^5000  # 5000 characters
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "large_cookie")

        req = Request("GET", "/", ["Cookie" => "large_cookie=$encrypted_value"])
        result = Cookies.get_cookie(req, "large_cookie", encrypted=true, secret_key=secret)

        @test result == data
    end

    @testset "REQUEST: Very Large Cookie Value with Size Limit" begin
        data = "a"^5000
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "large_cookie")

        req = Request("GET", "/", ["Cookie" => "large_cookie=$encrypted_value"])
        result = Cookies.get_cookie(req, "large_cookie", encrypted=true, secret_key=secret, max_cookie_size=4096)

        @test result === nothing
    end

    @testset "REQUEST: Cookie with Symbol Key" begin
        data = "symbol-key-test"
        encrypted_value = Cookies.encrypt_payload(secret, data; purpose = "sym_key")

        req = Request("GET", "/", ["Cookie" => "sym_key=$encrypted_value"])
        result = Cookies.get_cookie(req, :sym_key, encrypted=true, secret_key=secret)

        @test result == data
    end

    # ============================================================================
    # RESPONSE COOKIE TESTS (from outgoing HTTP responses)
    # ============================================================================

    @testset "RESPONSE: Multiple Set-Cookie Headers" begin
        encrypted_val1 = Cookies.encrypt_payload(secret, "resp1"; purpose = "cookie1")
        encrypted_val2 = Cookies.encrypt_payload(secret, "resp2"; purpose = "cookie2")

        res = Response(200, [
            ("Set-Cookie", "cookie1=$encrypted_val1; Path=/"),
            ("Set-Cookie", "cookie2=$encrypted_val2; HttpOnly")
        ])
        
        result1 = Cookies.get_cookie(res, "cookie1", encrypted=true, secret_key=secret)
        result2 = Cookies.get_cookie(res, "cookie2", encrypted=true, secret_key=secret)
        @test result1 == "resp1"
        @test result2 == "resp2"
    end

    @testset "RESPONSE: Mixed Encrypted and Plaintext Cookies" begin
        # Test reading both encrypted and plaintext cookies from same response
        encrypted_data = "secret-session-token"
        plaintext_data = "tracking-id-12345"
        
        encrypted_val = Cookies.encrypt_payload(secret, encrypted_data; purpose = "session")
        
        res = Response(200, [
            ("Set-Cookie", "session=$encrypted_val; Path=/; HttpOnly; Secure"),
            ("Set-Cookie", "tracking=$plaintext_data; Path=/; SameSite=Lax")
        ])
        
        # Retrieve encrypted cookie
        session_result = Cookies.get_cookie(res, "session", encrypted=true, secret_key=secret)
        @test session_result == encrypted_data
        
        # Retrieve plaintext cookie
        tracking_result = Cookies.get_cookie(res, "tracking", encrypted=false)
        @test tracking_result == plaintext_data
        
        # Join all Set-Cookie headers for verification
        all_headers = join([v for (k, v) in res.headers if lowercase(k) == "set-cookie"], " ")
        
        # Verify encrypted value is not visible in plaintext
        @test !occursin(encrypted_data, all_headers)
        @test occursin(plaintext_data, all_headers)
    end

    @testset "RESPONSE: Cookie Attributes Preservation" begin
        # Test that cookie attributes are correctly formatted in Set-Cookie headers
        res = Response(200)
        
        # Set cookie with various attributes
        set_cookie!(capp, res, "attr_test", "test_value", 
            attrs=Dict(
                "path" => "/api/v1",
                "domain" => "example.com",
                "max_age" => 7200,
                "http_only" => true,
                "secure" => true,
                "same_site" => "Strict"
            ),
            encrypted=false
        )
        
        header = lowercase(Nitro.header(res, "Set-Cookie"))
        
        # Verify all attributes are present
        @test occursin("attr_test=test_value", header)
        @test occursin("path=/api/v1", header)
        @test occursin("domain=example.com", header)
        @test occursin("max-age=7200", header)
        @test occursin("httponly", header)
        @test occursin("secure", header)
        @test occursin("samesite=strict", header)
    end

    @testset "RESPONSE: Cookie with Complex Value" begin
        # Test response cookies with complex values (special chars, equals signs, etc.)
        complex_value = "key1=val1; key2=val2; special_chars=!@#\$%"
        encrypted_complex = Cookies.encrypt_payload(secret, complex_value; purpose = "complex")
        
        res = Response(200, [("Set-Cookie", "complex=$encrypted_complex; Path=/")])
        result = Cookies.get_cookie(res, "complex", encrypted=true, secret_key=secret)
        
        @test result == complex_value
    end

    @testset "ROBUSTNESS: Cookie Name is Prefix of Another (Value Check)" begin
        req = Request("GET", "/", ["Cookie" => "user=short; username=long"])
        @test Cookies.get_cookie(req, "user") == "short"
        @test Cookies.get_cookie(req, "username") == "long"
        
        req2 = Request("GET", "/", ["Cookie" => "username=long; user=short"])
        @test Cookies.get_cookie(req2, "user") == "short"
        @test Cookies.get_cookie(req2, "username") == "long"
    end

    # ============================================================================
    # DEFAULT VALUE TESTS
    # ============================================================================

    @testset "DEFAULT: Request with Default Integer" begin
        req = Request("GET", "/", ["Cookie" => "count=42"])
        result = Cookies.get_cookie(req, "count", default=0)

        @test result == 42
        @test isa(result, Int)
    end

    @testset "ROBUSTNESS: Retrieval and Parsing Fallbacks" begin
        # Case A: Typed Retrieval (with 'default') - Behavior: Parse or Fallback
        # ---------------------------------------------------------------------

        # A.1: Successful parsing
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "count=42"]), "count", default=0) == 42
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "temp=36.5"]), "temp", default=0.0) == 36.5
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "count=0042"]), "count", default=0) == 42
        
        # A.2: Safe Fallback to 'default' on parsing failure (e.g. malformed data from client)
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "count=abc"]), "count", default=10) == 10
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "flag=not_a_bool"]), "flag", default=true) == true
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "val=   "]), "val", default=77) == 77
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "val="]), "val", default=42) == 42

        # Case B: Untyped Retrieval (no 'default') - Behavior: Raw String
        # ---------------------------------------------------------------------
        # Retrieval is "untyped" by default and returns the raw string value as-is.
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "count=not_an_int"]), "count") == "not_an_int"
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "flag=invalid_bool"]), "flag") == "invalid_bool"
        @test Cookies.get_cookie(Request("GET", "/", ["Cookie" => "val="]), "val") == ""

        # Case C: Missing Cookies - Behavior: Return default (defaults to nothing)
        # ---------------------------------------------------------------------
        req_missing = Request("GET", "/")
        @test Cookies.get_cookie(req_missing, "nonexistent") === nothing
        @test Cookies.get_cookie(req_missing, "nonexistent", default=99) == 99
        @test Cookies.get_cookie(req_missing, "nonexistent", default=true) == true

        # Case D: Configuration Security - Behavior: Strict Validation
        # ---------------------------------------------------------------------
        # While retrieval is robust to handle untrusted client input, 
        # setting cookies is strictly validated to prevent developer error.
        res = Response(200)
        @test_throws ArgumentError set_cookie!(capp, res, "test", "val", attrs=Dict("httponly" => "not_a_bool"), encrypted=false)
    end

    @testset "TYPE: Case-Insensitive Header Names, Case-Sensitive Cookie Names" begin
        # Request Header Variations -- HTTP header NAMES are case-insensitive...
        req1 = Request("GET", "/", ["cookie" => "my_key=val1"])
        @test Cookies.get_cookie(req1, "my_key") == "val1"

        # ...cookie NAMES are not (#329, RFC 6265 §4.1.1). These used to read `MY_KEY` as
        # `my_key`, which is the prefix-shadowing defect.
        req2 = Request("GET", "/", ["COOKIE" => "MY_KEY=val2"])
        @test Cookies.get_cookie(req2, "my_key") === nothing
        @test Cookies.get_cookie(req2, :my_key) === nothing
        @test Cookies.get_cookie(req2, :MY_KEY) == "val2"
        @test Cookies.get_cookie(req2, "MY_KEY") == "val2"

        # Response Header Variations
        res1 = Response(200, [("set-cookie", "resp_opt=val3; Path=/")])
        @test Cookies.get_cookie(res1, "resp_opt") == "val3"

        res2 = Response(200, [("SET-COOKIE", "resp_opt=val4; Path=/")])
        @test Cookies.get_cookie(res2, "resp_opt") == "val4"
    end


    # ============================================================================
    # EDGE CASE TESTS
    # ============================================================================

    @testset "EDGE: Multiple Equals Signs in Value" begin
        data = "value=with=equals"
        req = Request("GET", "/", ["Cookie" => "multi=$data"])
        result = Cookies.get_cookie(req, "multi")

        @test result == data
    end

    @testset "EDGE: Cookie Name at End of Header" begin
        req = Request("GET", "/", ["Cookie" => "first=val1; last=end-value"])
        result = Cookies.get_cookie(req, "last")
        @test result == "end-value"
    end

    @testset "EDGE: No Equals Sign in Cookie" begin
        # RFC 6265: Treat as name with empty value
        req = Request("GET", "/", ["Cookie" => "no_value; valid=value"])
        @test Cookies.get_cookie(req, "no_value") == ""
        @test Cookies.get_cookie(req, "valid") == "value"
    end


    # ============================================================================
    # SET_COOKIE! FUNCTION TESTS (setting cookies on responses)
    # ============================================================================

    @testset "SET: Basic Encrypted Cookie" begin
        data = "session-123"
        res = Response(200)
        config = CookieConfig(secret_key=secret)
        res = set_cookie!(capp, res, "session_id", data, config=config, encrypted=true)
        
        # Verify the cookie was added
        result = Cookies.get_cookie(res, "session_id", encrypted=true, secret_key=secret)
        @test result == data
    end

    @testset "SET: Cookie with Path Attribute" begin
        res = Response(200)
        attrs = Dict("path" => "/api")
        res = set_cookie!(capp, res, "api_token", "token123", attrs=attrs, encrypted=false)
        
        header = Nitro.header(res, "Set-Cookie")
        @test occursin("Path=/api", header)
    end

    @testset "SET: Cookie with SameSite=none (Auto-Secure)" begin
        res = Response(200)
        attrs = Dict("samesite" => "none")
        res = set_cookie!(capp, res, "samesite_none", "none_value", attrs=attrs, encrypted=false, secure=false)
        
        header = lowercase(Nitro.header(res, "Set-Cookie"))
        @test occursin("samesite=none", header)
        @test occursin("secure", header) # should be auto-enforced
    end

    @testset "SET: Multiple Cookies" begin
        res = Response(200)
        res = set_cookie!(capp, res, "c1", "v1", encrypted=false)
        res = set_cookie!(capp, res, "c2", "v2", encrypted=false)
        
        headers = [v for (k, v) in res.headers if lowercase(k) == "set-cookie"]
        @test length(headers) == 2
        @test any(occursin("c1=v1", h) for h in headers)
        @test any(occursin("c2=v2", h) for h in headers)
    end

    @testset "SET: Numeric Value" begin
        res = Response(200)
        res = set_cookie!(capp, res, "count", 42, encrypted=false)
        @test Cookies.get_cookie(res, "count") == "42"
    end

    @testset "SET: Default Encrypted Parameter" begin
        # Should auto-encrypt if secret_key is in config and encrypted isn't specified
        res = Response(200)
        config = CookieConfig(secret_key=secret)
        res = set_cookie!(capp, res, "auto_enc", "secret_val", config=config)
        
        # Original data should not be visible in header
        header = Nitro.header(res, "Set-Cookie")
        @test !occursin("secret_val", header)
        
        # But should be retrievable
        @test Cookies.get_cookie(res, "auto_enc", encrypted=true, secret_key=secret) == "secret_val"
    end

    @testset "SET: Mixed Case and Underscore Attributes" begin
        res = Response(200)
        attrs = Dict("MAX_AGE" => 1800, "HTTP_ONLY" => true, "same_site" => "Strict")
        res = set_cookie!(capp, res, "mixed_attr", "val", attrs=attrs, encrypted=false)
        header = lowercase(Nitro.header(res, "Set-Cookie"))
        @test occursin("max-age=1800", header)
        @test occursin("httponly", header)
        @test occursin("samesite=strict", header)
    end

    @testset "SET: Cookie with Domain Override" begin
        config = CookieConfig(domain="global.com")
        res = Response(200)
        
        # Override global domain with local one
        res = set_cookie!(capp, res, "local_cookie", "val", attrs=Dict("domain" => "local.com"), config=config, encrypted=false)
        header = lowercase(Nitro.header(res, "Set-Cookie"))
        @test occursin("domain=local.com", header)
        @test !occursin("domain=global.com", header)
    end

    @testset "SET: String Expires Parsing (ISO 8601)" begin
        res = Response(200)
        res = set_cookie!(capp, res, "exp", "val", attrs=Dict("expires" => "2025-06-09T10:18:14Z"), encrypted=false)
        header = Nitro.header(res, "Set-Cookie")
        # Dates.format(dt, RFC1123Format) usually gives "Mon, 09 Jun 2025 10:18:14 GMT"
        @test occursin("Expires=Mon, 09 Jun 2025 10:18:14 GMT", header)
    end

    @testset "SET: String Expires Parsing (RFC 2822)" begin
        res = Response(200)
        res = set_cookie!(capp, res, "exp", "val", attrs=Dict("expires" => "Mon, 09 Jun 2025 10:18:14 GMT"), encrypted=false)
        header = Nitro.header(res, "Set-Cookie")
        @test occursin("Expires=Mon, 09 Jun 2025 10:18:14 GMT", header)
    end

    @testset "SET: String Max-Age Parsing" begin
        res = Response(200)
        res = set_cookie!(capp, res, "ma", "val", attrs=Dict("max_age" => "3600"), encrypted=false)
        header = Nitro.header(res, "Set-Cookie")
        @test occursin("Max-Age=3600", header)
    end

    @testset "SET: Domain Validation" begin
        res = Response(200)
        
        # Valid domain
        res = set_cookie!(capp, res, "d1", "v1", attrs=Dict("domain" => "example.com"), encrypted=false)
        @test occursin("Domain=example.com", Nitro.header(res, "Set-Cookie"))
        
        # Invalid domain should throw
        @test_throws ArgumentError set_cookie!(capp, res, "d2", "v2", attrs=Dict("domain" => "invalid domain"), encrypted=false)
        @test_throws ArgumentError set_cookie!(capp, res, "d3", "v3", attrs=Dict("domain" => "example.com:8080"), encrypted=false)
    end

    @testset "SET: SameSite=None implies Secure=true" begin
        res = Response(200)
        # Should warn and set secure=true
        res = set_cookie!(capp, res, "session", "val", attrs=Dict("same_site" => "None"), secure=false, encrypted=false)
        header = Nitro.header(res, "Set-Cookie")
        @test occursin("SameSite=None", header)
        @test occursin("Secure", header)
    end

    @testset "SET: Max-Age=0 creates logout cookie" begin
        res = Response(200)
        res = set_cookie!(capp, res, "logout", "true", attrs=Dict("max_age" => 0), encrypted=false)
        header = Nitro.header(res, "Set-Cookie")
        @test occursin("Max-Age=0", header)
        @test occursin("Expires=Thu, 01 Jan 1970 00:00:00 GMT", header)
    end

    @testset "CONFIG: load_cookie_settings!" begin
        defaults = Dict(
            "httponly" => "false",
            "secure" => 1,
            "samesite" => "Strict",
            "maxage" => 3600,
            "domain" => "nitrojl.com",
            "secret_key" => "my-secret-key-01234567890123456789",
            "max_cookie_size" => "8192"
        )
        conf = Cookies.load_cookie_settings!(defaults)
        @test conf.httponly == false
        @test conf.secure == true
        @test conf.samesite == "Strict"
        @test conf.maxage == 3600
        @test conf.domain == "nitrojl.com"
        @test conf.secret_key == "my-secret-key-01234567890123456789"
        @test conf.max_cookie_size == 8192
    end

    @testset "CONFIG: Domain Processing" begin
        # Trim and Lowercase
        conf = Cookies.load_cookie_settings!(Dict("domain" => "  EXAMPLE.COM  "))
        @test conf.domain == "example.com"

        # Leading dot preservation
        conf = Cookies.load_cookie_settings!(Dict("domain" => "  .EXAMPLE.COM  "))
        @test conf.domain == ".example.com"

        # Invalid types
        @test_throws ArgumentError Cookies.load_cookie_settings!(Dict("domain" => 123))
        @test_throws ArgumentError Cookies.load_cookie_settings!(Dict("domain" => ""))
    end

    @testset "CONFIG: Expires Normalization" begin
        # RFC 2822
        conf = Cookies.load_cookie_settings!(Dict("expires" => "Wed, 09 Jun 2025 10:18:14 GMT"))
        @test conf.expires isa Dates.DateTime

        # ISO 8601
        conf = Cookies.load_cookie_settings!(Dict("expires" => "2025-06-09T10:18:14Z"))
        @test conf.expires isa Dates.DateTime

        # Unix Timestamp
        conf = Cookies.load_cookie_settings!(Dict("expires" => "1749464294"))
        @test conf.expires isa Dates.DateTime

        # Invalid types
        @test_throws ArgumentError Cookies.load_cookie_settings!(Dict("expires" => 123456789))
        @test_throws ArgumentError Cookies.load_cookie_settings!(Dict("expires" => true))
    end

    @testset "CONFIG: Cumulative Error Collection" begin
        bad_defaults = Dict(
            "samesite" => "invalid_mode",
            "maxage" => "not_a_number",
            "path" => "no_leading_slash",
            "unknown_field" => "value"
        )
        
        try
            Cookies.load_cookie_settings!(bad_defaults)
            @test false # should have thrown
        catch e
            msg = string(e)
            @test occursin("SameSite", msg)
            @test occursin("max_age", msg)
            @test occursin("path", msg)
            @test occursin("Unknown attribute", msg)
        end
    end

    @testset "INTEGRATION: set_cookie! uses Config Defaults" begin
        # 1. Load defaults
        defaults = Dict(
            "httponly" => true,
            "path" => "/app",
            "samesite" => "Strict",
            "secure" => true
        )
        conf = Cookies.load_cookie_settings!(defaults)
        
        # 2. Set cookie without overriding defaults
        res = Response(200)
        res = set_cookie!(capp, res, "default_test", "val", config=conf, encrypted=false)
        
        header = lowercase(Nitro.header(res, "Set-Cookie"))
        @test occursin("httponly", header)
        @test occursin("path=/app", header)
        @test occursin("samesite=strict", header)
        @test occursin("secure", header)
    end

    @testset "SCENARIO: Complex Session Management" begin
        # Simulating a session with user data
        res = Response(200)
        user_data = "user:123,role:admin,timestamp:1234567890"
        config = CookieConfig(secret_key=secret)
        
        set_cookie!(capp, res, "user_session", user_data, 
            attrs=Dict("path" => "/admin", "httponly" => true, "maxage" => 86400),
            config=config, encrypted=true)
        
        # Verify it's encrypted in header
        header = Nitro.header(res, "Set-Cookie")
        @test !occursin(user_data, header)
        
        # Verify retrieval
        result = Cookies.get_cookie(res, "user_session", encrypted=true, secret_key=secret)
        @test result == user_data
    end

    @testset "SCENARIO: Multiple Cookies Integration" begin
        res = Response(200)
        config = CookieConfig(secret_key=secret)
        
        set_cookie!(capp, res, "session_id", "abc123xyz789", config=config, encrypted=true)
        set_cookie!(capp, res, "csrf_token", "csrf_123456", config=config, encrypted=false)
        set_cookie!(capp, res, "tracking", "track_987", encrypted=false)
        
        # Simulate client sending them back
        headers = [
            "Cookie" => "session_id=$(Cookies.encrypt_payload(secret, "abc123xyz789"; purpose = "session_id")); csrf_token=csrf_123456; tracking=track_987"
        ]
        req = Request("GET", "/", headers)
        
        @test Cookies.get_cookie(req, "session_id", encrypted=true, secret_key=secret) == "abc123xyz789"
        @test Cookies.get_cookie(req, "csrf_token", encrypted=false) == "csrf_123456"
        @test Cookies.get_cookie(req, "tracking") == "track_987"
    end

    @testset "SCENARIO: SPA Authentication Lifecycle" begin
        # Simulate a complete SPA auth flow: Login -> Active Session -> Token Refresh -> Logout
        
        # Initial setup
        config = CookieConfig(secret_key=secret)
        
        # ========== PHASE 1: LOGIN ==========
        # Server issues encrypted session + plain CSRF token on successful login
        login_response = Response(200)
        session_data = "user:42,role:admin,permissions:read|write"
        csrf_token = "csrf_abc123xyz789"
        
        set_cookie!(capp, login_response, "session", session_data, config=config, encrypted=true, 
                    attrs=Dict("path" => "/api", "max_age" => 3600, "same_site" => "Strict"))
        set_cookie!(capp, login_response, "csrf_token", csrf_token, encrypted=false, 
                    attrs=Dict("path" => "/api", "max_age" => 3600, "same_site" => "Strict"))
        
        # Verify cookies are set correctly
        @test Cookies.get_cookie(login_response, "session", encrypted=true, secret_key=secret) == session_data
        @test Cookies.get_cookie(login_response, "csrf_token") == csrf_token
        
        # Verify session is encrypted (not visible in plaintext)
        all_headers = join([v for (k, v) in login_response.headers if lowercase(k) == "set-cookie"], " ")
        @test !occursin("user:42", all_headers)
        @test occursin("session=", all_headers)
        
        # ========== PHASE 2: ACTIVE SESSION ==========
        # Client sends both cookies back to server in subsequent request
        active_request = Request("GET", "/api/profile", [
            "Cookie" => "session=$(Cookies.encrypt_payload(secret, session_data; purpose = "session")); csrf_token=$csrf_token"
        ])
        
        # Server validates incoming cookies
        retrieved_session = Cookies.get_cookie(active_request, "session", encrypted=true, secret_key=secret)
        retrieved_csrf = Cookies.get_cookie(active_request, "csrf_token")
        
        @test retrieved_session == session_data
        @test retrieved_csrf == csrf_token
        
        # ========== PHASE 3: TOKEN REFRESH ==========
        # Server updates session with new timestamp while maintaining user identity
        updated_session_data = "user:42,role:admin,permissions:read|write,timestamp:$(floor(Int, time()))"
        refresh_response = Response(200)
        
        set_cookie!(capp, refresh_response, "session", updated_session_data, config=config, encrypted=true, 
                    attrs=Dict("path" => "/api", "max_age" => 3600))
        
        @test Cookies.get_cookie(refresh_response, "session", encrypted=true, secret_key=secret) == updated_session_data
        
        # Verify different data produces different ciphertext (integrity check)
        old_enc = Cookies.encrypt_payload(secret, session_data; purpose = "session")
        new_enc = Cookies.encrypt_payload(secret, updated_session_data; purpose = "session")
        @test old_enc != new_enc
        
        # ========== PHASE 4: LOGOUT ==========
        # Server clears cookies with Max-Age=0
        logout_response = Response(200)
        
        set_cookie!(capp, logout_response, "session", "", encrypted=false, 
                    attrs=Dict("path" => "/api", "max_age" => 0))
        set_cookie!(capp, logout_response, "csrf_token", "", encrypted=false, 
                    attrs=Dict("path" => "/api", "max_age" => 0))
        
        # Verify logout cookies have epoch expiration
        logout_headers = [v for (k, v) in logout_response.headers if lowercase(k) == "set-cookie"]
        @test length(logout_headers) == 2
        @test all(occursin("Expires=Thu, 01 Jan 1970 00:00:00 GMT", h) for h in logout_headers)
        @test all(occursin("Max-Age=0", h) for h in logout_headers)
        
        # Verify client treats them as deleted (empty/invalid state)
        logout_request = Request("GET", "/api/logout", [
            "Cookie" => "session=; csrf_token="
        ])
        @test Cookies.get_cookie(logout_request, "session") == ""
        @test Cookies.get_cookie(logout_request, "csrf_token") == ""
    end

    @testset "SCENARIO: Cookie Expiration and Cleanup" begin
        # Test cookies with various expiration times and cleanup patterns
        
        # ========== Set cookies with different Max-Age values ==========
        res1 = Response(200)
        set_cookie!(capp, res1, "short_lived", "expires_soon", attrs=Dict("max_age" => 60), encrypted=false)
        header1 = Nitro.header(res1, "Set-Cookie")
        @test occursin("Max-Age=60", header1)
        
        res2 = Response(200)
        set_cookie!(capp, res2, "long_lived", "expires_later", attrs=Dict("max_age" => 86400), encrypted=false)
        header2 = Nitro.header(res2, "Set-Cookie")
        @test occursin("Max-Age=86400", header2)
        
        # ========== Cleanup pattern: Max-Age=0 ==========
        cleanup_res = Response(200)
        set_cookie!(capp, cleanup_res, "short_lived", "", attrs=Dict("max_age" => 0), encrypted=false)
        cleanup_header = Nitro.header(cleanup_res, "Set-Cookie")
        @test occursin("Max-Age=0", cleanup_header)
        @test occursin("Expires=Thu, 01 Jan 1970 00:00:00 GMT", cleanup_header)
        
        # ========== Absolute expiration times ==========
        future_date = "2026-12-31T23:59:59Z"
        res3 = Response(200)
        set_cookie!(capp, res3, "future_cookie", "val", attrs=Dict("expires" => future_date), encrypted=false)
        header3 = Nitro.header(res3, "Set-Cookie")
        @test occursin("Expires=", header3)
        
        past_date = "2000-01-01T00:00:00Z"
        res4 = Response(200)
        set_cookie!(capp, res4, "expired_cookie", "", attrs=Dict("expires" => past_date), encrypted=false)
        header4 = Nitro.header(res4, "Set-Cookie")
        @test occursin("Expires=", header4)
        
        # ========== Batch cleanup (multiple cookies) ==========
        batch_cleanup = Response(200)
        for name in ["session", "csrf_token", "tracking", "preferences"]
            set_cookie!(capp, batch_cleanup, name, "", attrs=Dict("max_age" => 0), encrypted=false)
        end
        cleanup_headers = [v for (k, v) in batch_cleanup.headers if lowercase(k) == "set-cookie"]
        @test length(cleanup_headers) == 4
        @test all(occursin("Max-Age=0", h) for h in cleanup_headers)
    end

    @testset "SCENARIO: Path and Domain Matching" begin
        # Test cookie isolation by path and domain (browser-level behavior)
        
        # ========== Set cookies with different paths ==========
        res1 = Response(200)
        set_cookie!(capp, res1, "api_session", "session_token_1", attrs=Dict("path" => "/api"), encrypted=false)
        set_cookie!(capp, res1, "admin_session", "session_token_2", attrs=Dict("path" => "/admin"), encrypted=false)
        set_cookie!(capp, res1, "root_session", "session_token_3", attrs=Dict("path" => "/"), encrypted=false)
        
        headers1 = [v for (k, v) in res1.headers if lowercase(k) == "set-cookie"]
        @test length(headers1) == 3
        @test any(occursin("Path=/api", h) for h in headers1)
        @test any(occursin("Path=/admin", h) for h in headers1)
        @test any(occursin("Path=/", h) for h in headers1)
        
        # ========== Set cookies with different domains ==========
        res2 = Response(200)
        set_cookie!(capp, res2, "global_cookie", "val1", attrs=Dict("domain" => "example.com"), encrypted=false)
        set_cookie!(capp, res2, "subdomain_cookie", "val2", attrs=Dict("domain" => ".sub.example.com"), encrypted=false)
        
        headers2 = [v for (k, v) in res2.headers if lowercase(k) == "set-cookie"]
        @test any(occursin("Domain=example.com", h) for h in headers2)
        @test any(occursin("Domain=.sub.example.com", h) for h in headers2)
        
        # ========== Path isolation: Request only sends matching cookies ==========
        # (Simulating browser behavior: only cookies matching path are sent)
        req_api = Request("GET", "/api/users", [
            "Cookie" => "api_session=session_token_1; root_session=session_token_3"
        ])
        @test Cookies.get_cookie(req_api, "api_session") == "session_token_1"
        @test Cookies.get_cookie(req_api, "root_session") == "session_token_3"
        @test Cookies.get_cookie(req_api, "admin_session") === nothing
        
        req_admin = Request("GET", "/admin/dashboard", [
            "Cookie" => "admin_session=session_token_2; root_session=session_token_3"
        ])
        @test Cookies.get_cookie(req_admin, "admin_session") == "session_token_2"
        @test Cookies.get_cookie(req_admin, "root_session") == "session_token_3"
        @test Cookies.get_cookie(req_admin, "api_session") === nothing
    end

    @testset "SCENARIO: Size Limits Enforcement" begin
        # Test comprehensive cookie size limit scenarios
        
        # ========== Small cookie (well under limit) ==========
        small_req = Request("GET", "/", ["Cookie" => "tiny=x"])
        @test Cookies.get_cookie(small_req, "tiny", max_cookie_size=4096) == "x"
        
        # ========== Medium cookie (approaching limit) ==========
        medium_val = "a"^2000  # 2000 bytes
        medium_req = Request("GET", "/", ["Cookie" => "medium=$medium_val"])
        @test Cookies.get_cookie(medium_req, "medium", max_cookie_size=4096) == medium_val
        @test Cookies.get_cookie(medium_req, "medium", max_cookie_size=1024) === nothing
        
        # ========== Large cookie (exceeds limit) ==========
        large_val = "b"^5000  # 5000 bytes
        large_req = Request("GET", "/", ["Cookie" => "large=$large_val"])
        @test Cookies.get_cookie(large_req, "large", max_cookie_size=4096) === nothing
        @test Cookies.get_cookie(large_req, "large", max_cookie_size=8192) == large_val
        
        # ========== Size limit with encryption ==========
        secret_small = "small-secret-1234567890-0123456789"
        encrypted_small = Cookies.encrypt_payload(secret_small, "secret_data"; purpose = "encrypted")
        enc_req = Request("GET", "/", ["Cookie" => "encrypted=$encrypted_small"])
        result = Cookies.get_cookie(enc_req, "encrypted", encrypted=true, secret_key=secret_small, max_cookie_size=4096)
        @test result == "secret_data"
        
        # ========== Multiple cookies with cumulative size ==========
        multi_req = Request("GET", "/", [
            "Cookie" => "c1=val1; c2=val2; c3=val3; c4=val4; c5=val5"
        ])
        @test Cookies.get_cookie(multi_req, "c1", max_cookie_size=1024) == "val1"
        @test Cookies.get_cookie(multi_req, "c5", max_cookie_size=1024) == "val5"
    end

    @testset "SCENARIO: Secret Key Rotation and Migration" begin
        # Test handling of rotating secret keys (old key -> new key migration)
        
        old_secret = "old-secret-key-12345678901234567890"
        new_secret = "new-secret-key-12345678901234567890"

        # ========== Phase 1: Data encrypted with old key ==========
        data = "sensitive-user-data"
        old_encrypted = Cookies.encrypt_payload(old_secret, data; purpose = "session")
        
        req_old = Request("GET", "/", ["Cookie" => "session=$old_encrypted"])
        result_old = Cookies.get_cookie(req_old, "session", encrypted=true, secret_key=old_secret)
        @test result_old == data
        
        # ========== Phase 2: Cannot decrypt old data with new key ==========
        # #309: a token that does not open under the key reads as absent instead of throwing.
        @test Cookies.get_cookie(req_old, "session", encrypted=true, secret_key=new_secret) === nothing

        # ========== Phase 3: Re-encrypt with new key ==========
        new_encrypted = Cookies.encrypt_payload(new_secret, data; purpose = "session")
        
        req_new = Request("GET", "/", ["Cookie" => "session=$new_encrypted"])
        result_new = Cookies.get_cookie(req_new, "session", encrypted=true, secret_key=new_secret)
        @test result_new == data
        
        # ========== Phase 4: Verify different keys produce different ciphertexts ==========
        @test old_encrypted != new_encrypted
        
        # ========== Phase 5: Migration scenario - accept both until cutoff ==========
        # (Simulating dual-key support during rotation)
        dual_encrypt_test = function(value, secret)
            Cookies.encrypt_payload(secret, value; purpose = "session")
        end
        
        old_ct = dual_encrypt_test(data, old_secret)
        new_ct = dual_encrypt_test(data, new_secret)
        
        # Try decrypting old ciphertext with old key (success)
        req_migration = Request("GET", "/", ["Cookie" => "session=$old_ct"])
        @test Cookies.get_cookie(req_migration, "session", encrypted=true, secret_key=old_secret) == data
        
        # Update same request with new key
        req_migration2 = Request("GET", "/", ["Cookie" => "session=$new_ct"])
        @test Cookies.get_cookie(req_migration2, "session", encrypted=true, secret_key=new_secret) == data
        
        # ========== Phase 6: Verify old key can't decrypt new data ==========
        # #309: a token that does not open under the key reads as absent instead of throwing.
        @test Cookies.get_cookie(req_migration2, "session", encrypted=true, secret_key=old_secret) === nothing
    end


    # ============================================================================
    # EXTRACTOR TESTS
    # ============================================================================

    @testset "EXTRACTOR: Basic Cookie Extraction" begin
        req = Request("GET", "/", ["Cookie" => "user_id=123"])
        lazy_req = Nitro.Types.LazyRequest(request=req)
        
        # Test extraction via parameter
        param = Nitro.Types.Param(name=:user_id, type=Cookie{Int})
        cookie_obj = Nitro.Extractors.extract(param, lazy_req, nothing)
        
        @test cookie_obj.value == 123
        @test cookie_obj.name == "user_id"
    end

    @testset "EXTRACTOR: Cookie values are NOT percent-decoded (#70)" begin
        # `set_cookie!` does not percent-encode on write -- `_validate_cookie_value` rejects
        # out-of-range octets instead, and `%` (0x25) is a legal cookie octet. The extractor
        # used to percent-DECODE on read (`parseparam`'s old `escape=true` default), so a
        # value written verbatim came back mangled. Read now matches write.
        for raw in ("a%2Bb", "100%25", "a%20b", "50%")
            # Write side: accepted verbatim, stored verbatim -- no encoding step.
            res = Response(200)
            Cookies.set_cookie!(res, "pref", raw)
            @test Cookies.get_cookie(res, "pref") == raw

            # Read side, through the extractor.
            req = Request("GET", "/", ["Cookie" => "pref=$raw"])
            lazy_req = Nitro.Types.LazyRequest(request=req)
            param = Nitro.Types.Param(name=:pref, type=Cookie{String})
            cookie_obj = Nitro.Extractors.extract(param, lazy_req, nothing)

            # Byte-identical round trip: "a%2Bb" must NOT come back as "a+b".
            @test cookie_obj.value == raw
        end
    end

    @testset "EXTRACTOR: Encrypted Cookie Extraction" begin
        data = "secure-user-456"
        enc = Cookies.encrypt_payload(secret, data; purpose = "auth_token")
        req = Request("GET", "/", ["Cookie" => "auth_token=$enc"])
        lazy_req = Nitro.Types.LazyRequest(request=req)
        
        param = Nitro.Types.Param(name=:auth_token, type=Cookie{String})
        cookie_obj = Nitro.Extractors.extract(param, lazy_req, secret)
        
        @test cookie_obj.value == data
    end

    @testset "EXTRACTOR: Missing Cookie with Default" begin
        req = Request("GET", "/")
        lazy_req = Nitro.Types.LazyRequest(request=req)
        
        default_cookie = Cookie("pref", "dark")
        param = Nitro.Types.Param(name=:pref, type=Cookie{String}, default=default_cookie, hasdefault=true)
        cookie_obj = Nitro.Extractors.extract(param, lazy_req, nothing)
        
        @test cookie_obj.value === nothing # extractor itself doesn't apply default during extraction, core does
    end

    # ============================================================================
    # HIGH-LEVEL API TESTS (Context-aware)
    # ============================================================================

    @testset "API: configcookies and global state" begin
        # Reset state to ensure clean start
        resetstate()
        
        # 1. Test kwargs configuration
        configcookies(samesite="Strict", httponly=true, secret_key="api-test-secret-1234567890123456")
        
        # The global app, which `configcookies` without an app configures. `set_cookie!` takes the
        # app since #1073, so the global config is reached through it.
        g = Nitro.CONTEXT[]
        conf = g.service.cookies[]
        @test conf.samesite == "Strict"
        @test conf.httponly == true
        @test conf.secret_key == "api-test-secret-1234567890123456"

        # 2. Test set_cookie! using global config
        res = Response(200)
        # Should be encrypted because secret_key is set
        set_cookie!(g, res, "session", "secret-data")
        
        header = Nitro.header(res, "Set-Cookie")
        @test !occursin("secret-data", header)
        @test occursin("SameSite=Strict", header)
        @test occursin("HttpOnly", header)

        # 3. Test get_cookie using global config
        payload = "my-session"
        enc_val = Cookies.encrypt_payload(conf.secret_key, payload; purpose = "session")
        req = Request("GET", "/", ["Cookie" => "session=$enc_val"])
        # Should auto-decrypt
        val = get_cookie(req, "session")
        @test val == payload

        # 4. Test manual override in high-level API
        res2 = Response(200)
        set_cookie!(g, res2, "plain", "visible", encrypted=false)
        @test occursin("plain=visible", Nitro.header(res2, "Set-Cookie"))
        
        # Cleanup
        resetstate()
    end

    @testset "API: Multi-call configcookies overwrites state" begin
        resetstate()
        
        # First call
        configcookies(samesite="Lax", secret_key="first-secret-12345678901234567890")
        conf1 = Nitro.CONTEXT[].service.cookies[]
        @test conf1.samesite == "Lax"
        @test conf1.secret_key == "first-secret-12345678901234567890"

        # Second call should overwrite
        configcookies(samesite="Strict", secret_key="second-secret-12345678901234567890")
        conf2 = Nitro.CONTEXT[].service.cookies[]
        @test conf2.samesite == "Strict"
        @test conf2.secret_key == "second-secret-12345678901234567890"
        
        resetstate()
    end

    @testset "API: serve() initializes cookie config" begin
        resetstate()
        
        # serve() should accept cookie parameters
        # Test indirectly by verifying the context is properly initialized
        # Note: We can't actually call serve() here as it would block,
        # but we can verify the initialization logic
        ctx = Nitro.Core.App()
        
        # Simulate what serve() does
        secret_key = "serve-test-key-12345678901234567890"
        current = ctx.service.cookies[]
        ctx.service.cookies[] = CookieConfig(
            secret_key = secret_key,
            httponly = false,
            secure = false,
            samesite = "None",
            path = current.path,
            domain = current.domain,
            maxage = current.maxage,
            expires = current.expires,
            max_cookie_size = current.max_cookie_size
        )
        
        @test ctx.service.cookies[].secret_key == secret_key
        @test ctx.service.cookies[].httponly == false
        @test ctx.service.cookies[].secure == false
        @test ctx.service.cookies[].samesite == "None"
    end

    @testset "API: Invalid secret key error handling" begin
        # Secret key too short should be caught during encryption
        short_key = "tooshort"
        res = Response(200)

        # #309: a key under 32 bytes is refused outright (it used to pass either way here).
        @test_throws ArgumentError set_cookie!(capp, res, "test", "value", secret_key=short_key, encrypted=true)
    end

    @testset "API: Path normalization" begin
        # Test various edge cases for path normalization
        
        # 1. Path with trailing slash
        res1 = Response(200)
        set_cookie!(capp, res1, "p1", "v1", attrs=Dict("path" => "/api/"), encrypted=false)
        header1 = Nitro.header(res1, "Set-Cookie")
        @test occursin("Path=/api/", header1)

        # 2. Path without leading slash should be fixed
        res2 = Response(200)
        set_cookie!(capp, res2, "p2", "v2", attrs=Dict("path" => "api"), encrypted=false)
        header2 = Nitro.header(res2, "Set-Cookie")
        @test occursin("Path=/", header2) # Should normalize to root

        # 3. Root path
        res3 = Response(200)
        set_cookie!(capp, res3, "p3", "v3", attrs=Dict("path" => "/"), encrypted=false)
        header3 = Nitro.header(res3, "Set-Cookie")
        @test occursin("Path=/", header3)
    end

    @testset "EXTRACTOR: End-to-end with global config" begin
        resetstate()
        
        # Set up global secret key
        configcookies(secret_key="global-secret-12345678901234567890")
        conf = Nitro.CONTEXT[].service.cookies[]

        # Create request with encrypted cookie
        data = "encrypted-user-data"
        enc_val = Cookies.encrypt_payload(conf.secret_key, data; purpose = "user_data")
        req = Request("GET", "/", ["Cookie" => "user_data=$enc_val"])
        lazy_req = Nitro.Types.LazyRequest(request=req)
        
        # Extract using the global config's secret
        param = Nitro.Types.Param(name=:user_data, type=Cookie{String})
        cookie_obj = Nitro.Extractors.extract(param, lazy_req, conf.secret_key)
        
        @test cookie_obj.value == data
        @test cookie_obj.name == "user_data"
        
        resetstate()
    end

    @testset "ROBUSTNESS: Secret key validation and config fallback" begin
        # Invalid or missing secret keys should fail closed for encrypted reads and writes.
        res = Response(200)
        
        # 1. Empty explicit key during write must fail closed. An `ArgumentError` since #307:
        #    every key passes one normalizer, which refuses an empty secret before it is used,
        #    as JWT (#264) and CSRF (#269) secrets are refused.
        @test_throws ArgumentError set_cookie!(capp, res, "test_empty_key", "value", secret_key="", encrypted=true)

        # 2. Empty explicit key during read must fail closed.
        req = Request("GET", "/", ["Cookie" => "test_empty_key=value"])
        @test_throws ArgumentError Cookies.get_cookie(req, "test_empty_key", secret_key="", encrypted=true)

        # 3. Missing key during encrypted read must also fail closed.
        @test_throws Nitro.Core.Errors.CookieError Cookies.get_cookie(req, "test_empty_key", encrypted=true)

        # 4. Core API should accept an explicit config as the key source.
        conf = CookieConfig(secret_key=secret)
        encrypted_value = Cookies.encrypt_payload(secret, "config-backed"; purpose = "test_config_key")
        req_with_config = Request("GET", "/", ["Cookie" => "test_config_key=$encrypted_value"])
        @test Cookies.get_cookie(req_with_config, "test_config_key", encrypted=true, config=conf) == "config-backed"
    end

    @testset "SECURITY: AES-GCM Integrity (Tampering)" begin
        # 1. Encrypt a value
        data = "highly-sensitive-info"
        enc_val = Cookies.encrypt_payload(secret, data; purpose = "secure")

        # 2. Destructive tampering (force invalid base64/corrupt tag)
        tampered_val = enc_val * "!!!"

        # 3. Decryption must not yield the value
        req = Request("GET", "/", ["Cookie" => "secure=$tampered_val"])
        # #309: a token that does not open reads as absent instead of throwing.
        @test Cookies.get_cookie(req, "secure", encrypted=true, secret_key=secret) === nothing
    end

    @testset "SECURITY: AES-GCM Auth Tag Verification (In-Alphabet Tampering)" begin
        # Test that tampering within valid Base64 alphabet is caught by the auth tag
        data = "secret-message"
        enc_val = Cookies.encrypt_payload(secret, data; purpose = "secure")
        
        # Flip a character that is still valid Base64 (e.g., A->B). Start at char 3: chars 1-2
        # carry the leading version byte (#309), so a flip there would hit the version check,
        # not the auth tag this test is about.
        chars = collect(enc_val)
        for i in 3:length(chars)
            if chars[i] in ('A':'Z')
                chars[i] = (chars[i] == 'A') ? 'B' : 'A'
                break
            elseif chars[i] in ('a':'z')
                chars[i] = (chars[i] == 'a') ? 'b' : 'a'
                break
            elseif chars[i] in ('0':'9')
                chars[i] = (chars[i] == '0') ? '1' : '0'
                break
            end
        end
        tampered_val = String(chars)
        
        # Decryption fails the auth tag check
        req = Request("GET", "/", ["Cookie" => "secure=$tampered_val"])
        # #309: a token that does not open reads as absent instead of throwing.
        @test Cookies.get_cookie(req, "secure", encrypted=true, secret_key=secret) === nothing
    end

    @testset "SECURITY: Wrong Secret Key Rejection" begin
        # Encrypt with one key, try to decrypt with a different key
        data = "confidential-data"
        enc_val = Cookies.encrypt_payload(secret, data; purpose = "data")

        wrong_key = "wrong-secret-key-1234567890123456"
        req = Request("GET", "/", ["Cookie" => "data=$enc_val"])

        # Decryption fails with the wrong key
        # #309: a token that does not open under the key reads as absent instead of throwing.
        @test Cookies.get_cookie(req, "data", encrypted=true, secret_key=wrong_key) === nothing
    end

    @testset "SECURITY: IV Tampering Detection" begin
        # The IV is the 12 bytes after the leading version byte -- decoded bytes 2:13 (#309)
        # Modify a character in the IV portion to test if GSM tag validation catches it
        data = "test-payload"
        enc_val = Cookies.encrypt_payload(secret, data; purpose = "iv_test")

        # Tamper with the IV portion: base64 char 5 carries decoded byte 4, inside the IV
        chars = collect(enc_val)
        if length(chars) > 16
            chars[5] = (chars[5] == 'A') ? 'C' : 'A'  # Flip a char in IV region
        end
        tampered_val = String(chars)

        # GCM should fail to verify due to IV mismatch in the auth calculation
        req = Request("GET", "/", ["Cookie" => "iv_test=$tampered_val"])
        # #309: a token that does not open reads as absent instead of throwing.
        @test Cookies.get_cookie(req, "iv_test", encrypted=true, secret_key=secret) === nothing
    end

    @testset "SECURITY: Tag Corruption Detection" begin
        # The tag is the last 16 bytes (last ~21 Base64 chars)
        # Modifying the tag directly should definitely fail
        data = "another-secret"
        enc_val = Cookies.encrypt_payload(secret, data; purpose = "tag_test")
        
        # Tamper with the last portion (tag area)
        chars = collect(enc_val)
        if length(chars) > 5
            chars[end - 3] = (chars[end - 3] == 'A') ? 'Z' : 'A'  # Flip a char in tag region
        end
        tampered_val = String(chars)
        
        # GCM tag verification should fail
        req = Request("GET", "/", ["Cookie" => "tag_test=$tampered_val"])
        # #309: a token that does not open reads as absent instead of throwing.
        @test Cookies.get_cookie(req, "tag_test", encrypted=true, secret_key=secret) === nothing
    end

    @testset "ROBUSTNESS: Malformed Encryption Payloads" begin
        # 1. Invalid Base64
        # #309: a token that does not open reads as absent instead of throwing.
        req1 = Request("GET", "/", ["Cookie" => "bad_enc=!!!not-base64!!!"])
        @test Cookies.get_cookie(req1, "bad_enc", encrypted=true, secret_key=secret) === nothing

        # 2. Valid Base64 but too short for version + IV + header + Tag
        req2 = Request("GET", "/", ["Cookie" => "short_enc=YWFhYQ=="]) # "aaaa"
        @test Cookies.get_cookie(req2, "short_enc", encrypted=true, secret_key=secret) === nothing
    end

    @testset "CONCURRENCY: Multi-threaded Cookie Operations" begin
        # Verify that setting/getting cookies is thread-safe (stateless engine)
        n = 100
        
        # 1. Thread-safe emission
        results = Vector{Response}(undef, n)
        Threads.@threads for i in 1:n
            res = Response(200)
            set_cookie!(capp, res, "id", "$i", encrypted=false)
            results[i] = res
        end
        
        # Consolidate into 1 test pass
        @test all(Cookies.get_cookie(results[i], "id") == "$i" for i in 1:n)
        
        # 2. Thread-safe parsing
        req_headers = ["Cookie" => join(["c$i=v$i" for i in 1:n], "; ")]
        req = Request("GET", "/", req_headers)
        
        parsed_values = Vector{String}(undef, n)
        Threads.@threads for i in 1:n
            parsed_values[i] = Cookies.get_cookie(req, "c$i")
        end
        
        # Consolidate into 1 test pass
        @test all(parsed_values[i] == "v$i" for i in 1:n)
    end

    @testset "EXTRACTOR: Tempered Cookie Error" begin
        # 1. Create a tempered encrypted cookie (invalid base64)
        data = "secret"
        enc = Cookies.encrypt_payload(secret, data; purpose = "auth")
        tampered = enc[1:end-1] * "!"

        req = Request("GET", "/", ["Cookie" => "auth=$tampered"])
        lazy_req = Nitro.Types.LazyRequest(request=req)
        param = Nitro.Types.Param(name=:auth, type=Cookie{String})

        # #309: a token that does not open reads as absent, so the extractor yields no value
        # instead of propagating decrypt_payload's CookieError.
        @test Nitro.Extractors.extract(param, lazy_req, secret).value === nothing
    end

    @testset "EXTRACTOR: In-Alphabet Tampered Cookie (Auth Tag Failure)" begin
        # Test that in-alphabet tampering is caught by auth tag during extraction
        data = "user-session-data"
        enc = Cookies.encrypt_payload(secret, data; purpose = "session")

        # Flip a Base64-valid character. Start at char 3: chars 1-2 carry the leading version
        # byte (#309), so a flip there would hit the version check, not the auth tag.
        chars = collect(enc)
        for i in 3:length(chars)
            if chars[i] in ('A':'Z')
                chars[i] = chars[i] == 'A' ? 'M' : 'A'
                break
            end
        end
        tampered = String(chars)
        
        req = Request("GET", "/", ["Cookie" => "session=$tampered"])
        lazy_req = Nitro.Types.LazyRequest(request=req)
        param = Nitro.Types.Param(name=:session, type=Cookie{String})
        
        # Auth tag verification should fail during extraction
        # #309: a token that does not open reads as absent, so the extractor yields no value.
        @test Nitro.Extractors.extract(param, lazy_req, secret).value === nothing
    end

    @testset "EXTRACTOR: Wrong Key Rejection During Extraction" begin
        # Encrypt with correct key, try to extract with wrong key
        data = "protected-content"
        enc = Cookies.encrypt_payload(secret, data; purpose = "secure")

        wrong_key = "incorrect-key-12345678901234567890"
        req = Request("GET", "/", ["Cookie" => "secure=$enc"])
        lazy_req = Nitro.Types.LazyRequest(request=req)
        param = Nitro.Types.Param(name=:secure, type=Cookie{String})

        # Decryption with wrong key should fail
        # #309: a token that does not open under the key reads as absent, so no value.
        @test Nitro.Extractors.extract(param, lazy_req, wrong_key).value === nothing
    end

    @testset "EXTRACTOR: Truncated Encrypted Cookie" begin
        # Test that truncated payloads fail validation
        data = "important-secret"
        enc = Cookies.encrypt_payload(secret, data; purpose = "incomplete")

        # Truncate the payload (remove last few chars)
        truncated = enc[1:max(1, length(enc)-5)]

        req = Request("GET", "/", ["Cookie" => "incomplete=$truncated"])
        lazy_req = Nitro.Types.LazyRequest(request=req)
        param = Nitro.Types.Param(name=:incomplete, type=Cookie{String})

        # Should fail: the truncated token no longer decodes to a whole, authentic one
        # #309: a token that does not open reads as absent, so the extractor yields no value.
        @test Nitro.Extractors.extract(param, lazy_req, secret).value === nothing
    end

end
end

# #307: a cookie key used to be stored with `string(v)`. `SecretString` is deliberately not an
# `AbstractString`, so that went through its masking `show` and every app passing one -- the
# container the docs recommend -- encrypted under the PUBLIC key `SecretString("****")`.
@testitem "Cookie keys are held as SecretStrings (#307)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro
using Nitro.Types: CookieConfig
using HTTP
using Test
const Cookies = Nitro.Cookies

real_key = "a-real-32-byte-secret-from-env!!"
masked_literal = "SecretString(\"****\")"

cookie_value(res) = split(split(Nitro.header(res, "Set-Cookie"), ';')[1], '='; limit = 2)[2]

@testset "a SecretString key is the key, not its display form" begin
    app = App(mod = @__MODULE__)
    @test configcookies(app; secret_key = SecretString(real_key)) === nothing
    @test app.service.cookies[].secret_key isa SecretString
    @test app.service.cookies[].secret_key == real_key

    token = cookie_value(set_cookie!(app, Response(200), "role", "user"))
    req = Request("GET", "/", ["Cookie" => "role=$token"])
    @test Cookies.get_cookie(req, "role"; encrypted = true, secret_key = real_key) == "user"
    # The pre-fix key must NOT open it: that is the public key every such app shared.
    # #309: that display form is 20 bytes, under the 32-byte minimum, so it is now refused as a
    # key outright -- stronger than the CookieError it used to fail to decrypt with.
    @test_throws ArgumentError Cookies.get_cookie(req, "role"; encrypted = true,
                                                  secret_key = masked_literal)
end

@testset "every entry point normalizes the same way" begin
    @test configcookies(secret_key = SecretString(real_key)) === nothing
    try
        @test Nitro.CONTEXT[].service.cookies[].secret_key == real_key
    finally
        resetstate()
    end
    @test CookieConfig(secret_key = SecretString(real_key)).secret_key == real_key
    @test CookieConfig(secret_key = real_key).secret_key isa SecretString
    @test Cookies.load_cookie_settings!(Dict("secret_key" => SecretString(real_key))).secret_key == real_key

    # The per-call keyword takes a SecretString too, and it is the same key.
    res = Cookies.set_cookie!(Response(200), "k", "v"; secret_key = SecretString(real_key))
    req = Request("GET", "/", ["Cookie" => "k=$(cookie_value(res))"])
    @test Cookies.get_cookie(req, "k"; encrypted = true, secret_key = real_key) == "v"
end

@testset "non-string keys are refused without being read" begin
    bytes = Vector{UInt8}(codeunits(real_key))
    buffer = Base.SecretBuffer(real_key)
    try
        for bad in (bytes, buffer, :a_symbol_key)
            @test_throws ArgumentError CookieConfig(secret_key = bad)
            @test_throws ArgumentError configcookies(App(); secret_key = bad)
        end
    finally
        # An un-shredded SecretBuffer makes its GC finalizer `@warn` at a random later point,
        # which can land inside another test's strict `@test_logs`.
        Base.shred!(buffer)
    end
    # `String(::Vector{UInt8})` empties the buffer; refusing must not have touched it.
    @test bytes == Vector{UInt8}(codeunits(real_key))
    @test_throws ArgumentError CookieConfig(secret_key = "")
end

@testset "a secret VALUE is refused, not written as its display form" begin
    # The ENCRYPTED path is the one that mattered: it sealed `SecretString("****")` without
    # complaint. (Plaintext was already refused, by accident -- the `"` in the display form is
    # not a legal cookie octet -- so a plaintext-only assertion would pass on the unpatched code.)
    # Matched on the message, so that accident cannot satisfy it either.
    buffer = Base.SecretBuffer("tok")
    try
        for secret_value in (SecretString("tok"), buffer)
            for encrypted in (true, false)
                err = try
                    Cookies.set_cookie!(Response(200), "t", secret_value; secret_key = real_key,
                                        encrypted)
                    nothing
                catch e
                    e
                end
                @test err isa ArgumentError && occursin("reveal", err.msg)
            end
        end
    finally
        Base.shred!(buffer)   # see above: no finalizer warning at a random later point
    end
end

@testset "nothing that holds a key prints it" begin
    cfg = CookieConfig(secret_key = real_key)
    @test !occursin(real_key, repr(cfg))
    @test !occursin(real_key, sprint(show, MIME"text/plain"(), cfg))

    # `SessionMiddleware` used to be checked here too. Since #339 it cannot hold a key at all:
    # the keyword is gone, and a `config` carrying one is refused at construction.

    csrf_key = "csrf-" * real_key
    @test !occursin(csrf_key, repr(CSRFMiddleware(csrf_key)))
    @test !occursin(csrf_key, repr(CSRFMiddleware(SecretString(csrf_key))))

    auth = CookieAuthMiddleware(token -> token; secret_key = real_key)
    @test !occursin(real_key, repr(auth))
end
end

# #309: the token was AES-GCM under `sha256(secret)` with no associated data and no timestamp,
# any key length accepted. So a ciphertext moved freely between cookies, a captured cookie
# decrypted forever, and a weak key fell to an offline guess from one captured cookie.
@testitem "Encrypted cookies are name-bound and expiring (#309)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro
using Nitro.Types: CookieConfig, LazyRequest, Param
using HTTP
using Test
using Dates
using SHA
using Base64
const Cookies = Nitro.Cookies
const Crypto = Nitro.Crypto
using Nitro: Cookie

key = "k" * "0123456789abcdef0123456789abcdef"          # 33 bytes
other_key = "o" * "0123456789abcdef0123456789abcdef"    # 33 bytes, different

token_of(res, name) = begin
    for (k, v) in res.headers
        lowercase(k) == "set-cookie" && startswith(v, name * "=") &&
            return split(split(v, ';')[1], '='; limit = 2)[2]
    end
    error("no Set-Cookie for $name")
end
request_with(pairs...) = Request("GET", "/", ["Cookie" => join(["$n=$v" for (n, v) in pairs], "; ")])

@testset "HKDF-SHA256 matches RFC 5869" begin
    ikm = fill(0x0b, 22)
    # A.1 -- salt and info present
    @test bytes2hex(Crypto._hkdf_sha256(ikm, hex2bytes("000102030405060708090a0b0c"),
                                        hex2bytes("f0f1f2f3f4f5f6f7f8f9"), 42)) ==
          "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
    # A.3 -- empty salt and info, the salt shape the cookie key uses
    @test bytes2hex(Crypto._hkdf_sha256(ikm, UInt8[], UInt8[], 42)) ==
          "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"
end

@testset "a ciphertext opens only as the cookie it was set as" begin
    # The issue's transplant: a value the attacker influences, set in one cookie...
    lang = token_of(Cookies.set_cookie!(Response(200), "language", "admin"; secret_key = key), "language")
    req = request_with("language" => lang, "session_user" => lang)
    @test Cookies.get_cookie(req, "language"; encrypted = true, secret_key = key) == "admin"
    # ...pasted into another. It used to read "admin".
    @test Cookies.get_cookie(req, "session_user"; encrypted = true, secret_key = key) === nothing
    # The primitive refuses loudly; the cookie layer reads it as absent.
    @test_throws Nitro.CookieError Crypto.decrypt_payload(key, lang; purpose = "session_user")
    @test Crypto.decrypt_payload(key, lang; purpose = "language") == "admin"
end

@testset "the lifetime the browser is told is enforced by the server" begin
    t0 = DateTime(2030, 1, 1)
    sealed = Crypto.encrypt_payload(key, "v"; purpose = "p", expires = t0 + Second(60), now = t0)
    @test Crypto.decrypt_payload(key, sealed; purpose = "p", now = t0 + Second(59)) == "v"
    err = try
        Crypto.decrypt_payload(key, sealed; purpose = "p", now = t0 + Second(60)); nothing
    catch e
        e
    end
    @test err isa Nitro.CookieError && occursin("expired", err.msg)

    # No expiry sealed: opens however late it is read.
    forever = Crypto.encrypt_payload(key, "v"; purpose = "p", now = t0)
    @test Crypto.decrypt_payload(key, forever; purpose = "p", now = DateTime(2100, 1, 1)) == "v"

    # Through set_cookie!: Max-Age is sealed...
    tok = token_of(Cookies.set_cookie!(Response(200), "s", "v"; secret_key = key, maxage = 60), "s")
    @test Crypto.decrypt_payload(key, tok; purpose = "s") == "v"
    @test_throws Nitro.CookieError Crypto.decrypt_payload(key, tok; purpose = "s",
                                                          now = Dates.now(Dates.UTC) + Minute(2))
    # ...and wins over Expires, as it does in the browser.
    tok = token_of(Cookies.set_cookie!(Response(200), "s", "v"; secret_key = key, maxage = 60,
                                       expires = DateTime(2000, 1, 1)), "s")
    @test Crypto.decrypt_payload(key, tok; purpose = "s") == "v"
    # Expires alone, in the past: already expired.
    tok = token_of(Cookies.set_cookie!(Response(200), "s", "v"; secret_key = key,
                                       expires = DateTime(2000, 1, 1)), "s")
    @test Cookies.get_cookie(request_with("s" => tok), "s"; encrypted = true, secret_key = key) === nothing
    # A config-wide maxage bounds a cookie that sets none.
    cfg = CookieConfig(secret_key = key, maxage = 60)
    tok = token_of(Cookies.set_cookie!(Response(200), "s", "v"; config = cfg), "s")
    @test_throws Nitro.CookieError Crypto.decrypt_payload(key, tok; purpose = "s",
                                                          now = Dates.now(Dates.UTC) + Minute(2))
    # A logout cookie (Max-Age=0) is expired the moment it is sealed.
    tok = token_of(Cookies.set_cookie!(Response(200), "s", ""; secret_key = key, maxage = 0), "s")
    @test Cookies.get_cookie(request_with("s" => tok), "s"; encrypted = true, secret_key = key) === nothing
end

@testset "a cookie that does not open reads as absent" begin
    good = token_of(Cookies.set_cookie!(Response(200), "c", "value"; secret_key = key), "c")
    bytes = Crypto.base64url_decode(String(good))
    wrong_version = copy(bytes); wrong_version[1] = 0x02
    flipped = copy(bytes); flipped[end - 20] ⊻= 0x01

    # The pre-#309 format, built the way the old `encrypt_payload` built it: iv ‖ ct ‖ tag
    # under sha256(secret), no version byte, no associated data. Straight libcrypto calls, so the
    # construction does not go through the code under test (#867). The value is long enough, and
    # the iv's first byte is the version byte, so the token gets past the length and version checks
    # and is refused where it must be: by the tag.
    legacy = let iv = (b = Crypto.secure_random_bytes(12); b[1] = Crypto.TOKEN_VERSION; b),
                 plain = Vector{UInt8}("value" ^ 7), ct = Vector{UInt8}(undef, length(plain)),
                 tag = Vector{UInt8}(undef, 16), scratch = Vector{UInt8}(undef, 16), n = Ref{Cint}(0),
                 cipher = ccall((:EVP_get_cipherbyname, Crypto.libcrypto), Ptr{Cvoid}, (Cstring,), "AES-256-GCM"),
                 ctx = ccall((:EVP_CIPHER_CTX_new, Crypto.libcrypto), Ptr{Cvoid}, ())
        try
            @test ccall((:EVP_EncryptInit_ex, Crypto.libcrypto), Cint, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt8}, Ptr{UInt8}),
                        ctx, cipher, C_NULL, SHA.sha256(key), iv) == 1
            @test ccall((:EVP_EncryptUpdate, Crypto.libcrypto), Cint, (Ptr{Cvoid}, Ptr{UInt8}, Ref{Cint}, Ptr{UInt8}, Cint),
                        ctx, ct, n, plain, length(plain)) == 1 && n[] == length(plain)
            @test ccall((:EVP_EncryptFinal_ex, Crypto.libcrypto), Cint, (Ptr{Cvoid}, Ptr{UInt8}, Ref{Cint}),
                        ctx, scratch, n) == 1 && n[] == 0
            @test ccall((:EVP_CIPHER_CTX_ctrl, Crypto.libcrypto), Cint, (Ptr{Cvoid}, Cint, Cint, Ptr{UInt8}),
                        ctx, 0x10, 16, tag) == 1
        finally
            ccall((:EVP_CIPHER_CTX_free, Crypto.libcrypto), Cvoid, (Ptr{Cvoid},), ctx)
        end
        Crypto.base64url_encode(vcat(iv, ct, tag))
    end
    # It reaches the cipher, rather than being refused as too short.
    legacy_err = try Crypto.decrypt_payload(key, legacy; purpose = "c"); nothing catch e; e end
    @test legacy_err isa Nitro.CookieError && occursin("integrity check failed", legacy_err.msg)

    for (label, token) in ("other key" => token_of(Cookies.set_cookie!(Response(200), "c", "value"; secret_key = other_key), "c"),
                           "version byte" => Crypto.base64url_encode(wrong_version),
                           "tampered" => Crypto.base64url_encode(flipped),
                           "truncated" => good[1:end-10],
                           "not base64" => "!!!not-base64!!!",
                           "pre-#309 format" => legacy)
        req = request_with("c" => token)
        @test Cookies.get_cookie(req, "c"; encrypted = true, secret_key = key) === nothing
        @test Cookies.get_cookie(req, "c", "fallback"; encrypted = true, secret_key = key) == "fallback"
        @test_throws Nitro.CookieError Crypto.decrypt_payload(key, token; purpose = "c")
    end

    # The Cookie{T} extractor used to propagate the CookieError -- a 500 per request.
    param = Param(name = :c, type = Cookie{String})
    @test Nitro.Extractors.extract(param, LazyRequest(request = request_with("c" => legacy)), key).value === nothing

    # End to end: a junk cookie on a typed route is a 200 with the default, not a 500.
    app = App(mod = @__MODULE__)
    configcookies(app; secret_key = key)
    urlpatterns(app, "", path("/pref", (req, c::Cookie{String}) -> Res.json(Dict("c" => something(c.value, "none")))))
    r = internalrequest(app, Request("GET", "/pref", ["Cookie" => "c=$legacy"]); catch_errors = false)
    @test r.status == 200
    @test occursin("none", String(r.body))

    # Logged at @debug with the NAME and a reason, never the value or the token.
    logger = Test.TestLogger(min_level = Base.CoreLogging.Debug)
    Base.CoreLogging.with_logger(logger) do
        Cookies.get_cookie(request_with("c" => legacy), "c"; encrypted = true, secret_key = key)
    end
    rejected = filter(r -> occursin("did not open", r.message), logger.logs)
    @test length(rejected) == 1
    @test rejected[1].kwargs[:cookie] == "c"
    @test !occursin(legacy, sprint(show, rejected[1].kwargs))

    # No key at all is configuration, not a bad cookie: still loud.
    @test_throws Nitro.CookieError Cookies.get_cookie(request_with("c" => good), "c"; encrypted = true)
end

@testset "one sealed cookie, one spelling (#350)" begin
    # The lenient decoder this replaced read the standard `+/` alphabet, `=` padding, and a last
    # character differing only in bits it discards as the SAME bytes, so each of these opened to
    # the same value -- defeating a denylist or replay cache keyed on the raw cookie. Search for
    # a token holding a `-` or `_`, so the standard-alphabet spelling actually differs.
    url = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    good = ""
    for _ in 1:1_000
        good = Crypto.encrypt_payload(key, "value"; purpose = "c")
        any(in("-_"), good) && break
    end
    @test any(in("-_"), good)
    # 1 + 12 + 16 + 16 header + 5 value = 50 bytes: 67 characters, 3 left over, so the last
    # character carries 2 discarded bits and one `=` would pad it.
    @test mod(ncodeunits(good), 4) == 3
    @test Crypto.decrypt_payload(key, good; purpose = "c") == "value"
    @test Cookies.get_cookie(request_with("c" => good), "c"; encrypted = true, secret_key = key) == "value"

    last_index = findfirst(==(last(good)), url)
    discarded_bits = url[((last_index - 1) ⊻ 0x01) + 1]    # flip a bit the decoder drops
    for (label, respelled) in ("padded" => good * "=",
                               "standard alphabet" => replace(good, '-' => '+', '_' => '/'),
                               "discarded bits" => good[1:end-1] * discarded_bits,
                               # A pin, not a regression check: the old decoder also failed
                               # here, by truncating at the `é` and failing GCM.
                               "non-ASCII" => good[1:end-1] * "é")
        @test (label, respelled != good) == (label, true)
        @test_throws Nitro.CookieError Crypto.decrypt_payload(key, respelled; purpose = "c")
        @test Cookies.get_cookie(request_with("c" => respelled), "c"; encrypted = true, secret_key = key) === nothing
    end
end

@testset "a corrupted process is not an absent cookie" begin
    # `get_cookie` reads a CookieError as "absent", so decrypt_payload's rescues must not turn a
    # fatal error into one (#254). A token whose conversion throws stands in for an interrupt
    # or an OOM landing inside the decode.
    struct ExplodingToken <: AbstractString end
    Base.String(::ExplodingToken) = throw(OutOfMemoryError())
    @test_throws OutOfMemoryError Crypto.decrypt_payload(key, ExplodingToken(); purpose = "c")
    struct InterruptedToken <: AbstractString end
    Base.String(::InterruptedToken) = throw(InterruptException())
    @test_throws InterruptException Crypto.decrypt_payload(key, InterruptedToken(); purpose = "c")
end

@testset "a rejected cookie key leaves serve's app untouched" begin
    app = App(mod = @__MODULE__)
    try
        @test_throws ArgumentError serve(app; context = :marker, secret_key = "s" ^ 31,
                                         port = get_free_port(), async = true, show_banner = false)
        @test ismissing(app.app_context[])            # the context was set before the key check
        @test app.service.cookies[].secret_key === nothing
        @test !isopen(app.service)
    finally
        terminate(app)
    end
end

@testset "a cookie key is at least 32 bytes" begin
    short = "s" ^ 31
    @test_throws ArgumentError configcookies(App(); secret_key = short)
    @test_throws ArgumentError CookieConfig(secret_key = short)
    @test_throws ArgumentError Cookies.set_cookie!(Response(200), "c", "v"; secret_key = short)
    @test_throws ArgumentError Cookies.get_cookie(request_with("c" => "x"), "c"; encrypted = true, secret_key = short)
    # ...on EVERY call, not only the ones that carry the cookie: a bad key is configuration.
    @test_throws ArgumentError Cookies.get_cookie(Request("GET", "/"), "c"; encrypted = true, secret_key = short)
    @test_throws ArgumentError Crypto.encrypt_payload(short, "v"; purpose = "c")
    @test_throws ArgumentError Crypto.decrypt_payload(short, "x"; purpose = "c")
    @test_throws ArgumentError CookieAuthMiddleware(t -> t; secret_key = short)
    # `SessionMiddleware` used to be on this list; since #339 it takes no key at all (see
    # "SessionMiddleware takes no secret_key (#339)" in test/middleware/session_middleware_tests.jl).
    # Bytes, not characters: 16 two-byte characters are 32 bytes.
    @test CookieConfig(secret_key = "é" ^ 16).secret_key isa SecretString
    @test CookieConfig(secret_key = "s" ^ 32).secret_key isa SecretString
    # The message says what to do and never echoes the key.
    msg = try CookieConfig(secret_key = short); "" catch e; e.msg end
    @test occursin("at least 32", msg) && occursin("ENV", msg) && !occursin(short, msg)
end
end

# #867: the token format is a contract with every cookie already in a browser. These tokens were
# sealed by the pre-#867 code (AES-256-GCM through OpenSSL.jl's wrapper) under fixed ivs, and
# reproduced independently by another AES-GCM and HKDF implementation, before the cipher was
# rewritten. Whatever seals and opens tokens must reproduce them byte for byte and open them.
# The purposes are the sealed cookie names Nitro defaults to (`auth_token`, `session`) and
# app-named cookies; the payloads cover empty, one block exactly, several blocks unaligned and
# non-ASCII; the expiries cover none (`exp = 0`), a future one, and the logout clamp (`exp = 1`).
@testitem "Sealed-token golden vectors (#867)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro
using Dates
using Test
const Crypto = Nitro.Crypto

secret_a = "k" * "0123456789abcdef0123456789abcdef"
secret_b = "golden-vector-secret-B-0123456789abcdef"
t0 = DateTime(2026, 1, 1)
iv_of(seed) = UInt8[(seed * 17 + 3i) % 256 for i in 0:11]

# (secret, purpose, payload, expires, iv seed, token)
const VECTORS = [
    (secret_a, "auth_token", "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiI3In0.c2ln", nothing, 1,
     "AREUFxodICMmKSwvMh6o6tQE7_mUlwJzVzzRUOqCx72tn2oO89e_BHQdakoBRI7O2p8OfRIU3TfRy1KCq2WbP38hdsEdYEVrxHcleggPkXciVkko3z8"),
    (secret_a, "session", "6f1c2d3e-4a5b-4c6d-8e7f-90a1b2c3d4e5", t0 + Day(14), 2,
     "ASIlKCsuMTQ3Oj1AQ_7y88hbi5Pt-S1BV5yee_wI_bfg7A7lpP-E4Lpz21bAKt4watHs06CM3eEOiSdHuZ6rvVV0fdhLjrst8xCcDWLcN3jt"),
    (secret_a, "language", "", nothing, 3,
     "ATM2OTw_QkVIS05RVNpMwhThasfV4CFoUk4XGrtY0X2WntNntXeW5CUwg6pa"),
    (secret_a, "__Host-session", "0123456789abcdef", t0 + Hour(1), 4,
     "AURHSk1QU1ZZXF9iZfvz3SP0u37-9cnXWwPJ02Ggl0CbTGGYEERkNI9uDWnxlYrAetyigo_kiqgqc3av9Q"),
    (secret_b, "language", repeat("abcdefghij", 10), nothing, 5,
     "AVVYW15hZGdqbXBzdlnLiwqk4297R-7rtSelBsDVr21N6SuMaIZ9g7IMmwfCfJwqCVioYrhEt3Q2WwI6jFBZL44yinICLP4aRRwfNZhm6iVeGM14zmtEp1epO0X3tkqe2k6XJ9eFnBW9hh0baS3BheWeBLi05wgfY-dylWqtsQWfEm0naTqDZZ3c02jNny4IPQ"),
    (secret_b, "session", "olá, 世界 ✓", t0 + Second(60), 6,
     "AWZpbG9ydXh7foGEh5SiJj9TsYAikb8QWBNAUTjBUh-iG8MqWi-hnLjsxAdacvTgJGrG_kJd36ls33Ai-g"),
    (secret_a, "auth_token", "", DateTime(1960, 1, 1), 7,
     "AXd6fYCDhomMj5KVmOaZkULVgP5uYeffYIDbIVozOcFpHSyes4mSdK5ODIs9"),
]

# The plaintext `encrypt_payload` seals: iat ‖ exp ‖ value, big-endian.
plaintext_of(payload, expires) = vcat(Crypto._int64_be(Crypto._unix_seconds(t0)),
    Crypto._int64_be(expires === nothing ? Int64(0) : max(Int64(1), Crypto._unix_seconds(expires))),
    Vector{UInt8}(codeunits(payload)))

@testset "seal reproduces each vector byte for byte" begin
    for (secret, purpose, payload, expires, seed, token) in VECTORS
        key = Crypto._cookie_key(Nitro.SecretString(secret))
        sealed = Crypto._seal_token(key, iv_of(seed), purpose, plaintext_of(payload, expires))
        @test Crypto.base64url_encode(sealed) == token
    end
end

@testset "open accepts each vector, under every key form" begin
    for (secret, purpose, payload, expires, seed, token) in VECTORS,
        key in (secret, Nitro.SecretString(secret), Crypto.CookieKey(Nitro.SecretString(secret)))
        if expires !== nothing && expires < t0
            # The logout clamp: it authenticates, and is then refused as expired, not as forged.
            err = try Crypto.decrypt_payload(key, token; purpose, now = t0); nothing catch e; e end
            @test err isa Nitro.CookieError && occursin("expired", err.msg)
        else
            @test Crypto.decrypt_payload(key, token; purpose, now = t0) == payload
        end
    end
end

@testset "a vector opens for its own key and purpose only" begin
    for (secret, purpose, payload, expires, seed, token) in VECTORS
        other_secret = secret == secret_a ? secret_b : secret_a
        @test_throws Nitro.CookieError Crypto.decrypt_payload(other_secret, token; purpose, now = t0)
        @test_throws Nitro.CookieError Crypto.decrypt_payload(secret, token; purpose = purpose * "x", now = t0)
        # One bit flipped in each region: iv, ciphertext header, tag.
        bytes = Crypto.base64url_decode(token)
        for at in (2, 14, length(bytes))
            flipped = copy(bytes); flipped[at] ⊻= 0x01
            @test_throws Nitro.CookieError Crypto.decrypt_payload(secret, Crypto.base64url_encode(flipped);
                                                                   purpose, now = t0)
        end
    end
end

# The native cipher context holds the AES key schedule, so it is freed when the call that made it
# returns or throws, never by a finalizer. A counting allocator over libcrypto's own pair sees
# every `EVP_CIPHER_CTX_new` and `EVP_CIPHER_CTX_free`.
mutable struct CountingCtx
    news::Int
    frees::Int
end
CountingCtx() = CountingCtx(0, 0)
Crypto._ctx_new(c::CountingCtx) = (c.news += 1; Crypto._ctx_new(Crypto.LibcryptoCipherCtx()))
Crypto._ctx_free(c::CountingCtx, ctx::Ptr{Cvoid}) = (c.frees += 1; Crypto._ctx_free(Crypto.LibcryptoCipherCtx(), ctx))
mutable struct NullCtx
    frees::Int
end
NullCtx() = NullCtx(0)
Crypto._ctx_new(::NullCtx) = Ptr{Cvoid}(C_NULL)
Crypto._ctx_free(c::NullCtx, ::Ptr{Cvoid}) = (c.frees += 1; nothing)

@testset "the cipher context is freed on every path" begin
    # Whatever the body throws -- a token failure, a bug, an interrupt -- it propagates unchanged
    # and the context is freed exactly once.
    for thrown in (Nitro.CookieError("x"), ErrorException("bug"), InterruptException())
        alloc = CountingCtx()
        caught = try
            Crypto._with_cipher_ctx(ctx -> throw(thrown), alloc); nothing
        catch e
            e
        end
        @test caught === thrown
        @test (alloc.news, alloc.frees) == (1, 1)
    end

    # A context libcrypto cannot allocate: a CookieError before the body runs, and nothing freed.
    null_alloc = NullCtx()
    ran = Ref(false)
    @test_throws Nitro.CookieError Crypto._with_cipher_ctx(ctx -> (ran[] = true), null_alloc)
    @test !ran[]
    @test null_alloc.frees == 0

    secret, purpose, payload, expires, seed, token = VECTORS[2]
    key = Crypto._cookie_key(Nitro.SecretString(secret))
    data = Crypto.base64url_decode(token)

    # The real seal and open, through the same allocator: success...
    alloc = CountingCtx()
    @test Crypto.base64url_encode(Crypto._seal_token(key, iv_of(seed), purpose,
                                                     plaintext_of(payload, expires), alloc)) == token
    @test Crypto._open_token(key, data, purpose, alloc) == plaintext_of(payload, expires)
    @test (alloc.news, alloc.frees) == (2, 2)

    # ...and the failures an attacker can trigger, which throw from inside the context's lifetime.
    flipped = copy(data); flipped[end] ⊻= 0x01
    for (bad_data, bad_purpose) in ((flipped, purpose), (data, "auth_token"))
        alloc = CountingCtx()
        @test_throws Nitro.CookieError Crypto._open_token(key, bad_data, bad_purpose, alloc)
        @test (alloc.news, alloc.frees) == (1, 1)
    end
    other_key = Crypto._cookie_key(Nitro.SecretString(secret_b))
    alloc = CountingCtx()
    @test_throws Nitro.CookieError Crypto._open_token(other_key, data, purpose, alloc)
    @test (alloc.news, alloc.frees) == (1, 1)
end

@testset "the token cipher is Nitro's own, over OpenSSL_jll" begin
    source = read(joinpath(pkgdir(Nitro), "src", "crypto.jl"), String)
    # No OpenSSL.jl: no import, and no `OpenSSL.<name>` (its wrapper types and functions; the
    # prose "OpenSSL.jl" is not a reference). Booleans, so a failure does not print the file.
    imports_openssl = occursin(r"^\s*(using|import)\s+OpenSSL\b(?!_jll)"m, source)
    names_openssl = occursin(r"\bOpenSSL\.(?!jl\b)\w", source)
    @test !imports_openssl
    @test !names_openssl
    # No finalizer anywhere in the module: every native context is freed by its caller.
    has_finalizer = occursin("finalizer(", source)
    @test !has_finalizer
    @test nameof(which(Crypto, :libcrypto)) === :OpenSSL_jll
end
end

# #308: the argument-less `get_cookie(req, …)`/`set_cookie!(res, …)` read the process-wide
# `CONTEXT[]`, not the app serving the request. With an explicit `App` -- the recommended handle
# since #31 -- they could not see its key: writes went out in plaintext and reads returned the
# raw client value, and nothing errored. Since #1073 the serving app travels on the request:
# `get_cookie(req, …)` and `set_cookie!(req, res, …)` read it there. `set_cookie!(res, …)`, which
# had no request to read it from, is gone.
@testitem "Cookie helpers use the serving App (#308, #1073)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro
using HTTP
using Test
const Cookies = Nitro.Cookies

key_a = "a" * "0123456789abcdef0123456789abcdef"
key_b = "b" * "0123456789abcdef0123456789abcdef"
key_g = "g" * "0123456789abcdef0123456789abcdef"

token_of(res, name) = begin
    for (k, v) in res.headers
        lowercase(k) == "set-cookie" && startswith(v, name * "=") &&
            return split(split(v, ';')[1], '='; limit = 2)[2]
    end
    error("no Set-Cookie for $name")
end
opens_under(token, name, key) = Cookies.get_cookie(
    Request("GET", "/", ["Cookie" => "$name=$token"]), name; encrypted = true, secret_key = key)

@testset "the issue's reproduction" begin
    app = App(mod = @__MODULE__)
    configcookies(app; secret_key = key_a)
    urlpatterns(app, "",
        path("/whoami", req -> Res.json(Dict("role" => get_cookie(req, "role")))),
        path("/issue",  req -> (r = Res.send("ok"); set_cookie!(req, r, "role", "user"); r)))

    # A forged plaintext cookie is not trusted. It used to read back as "admin".
    forged = internalrequest(app, Request("GET", "/whoami", ["Cookie" => "role=admin"]))
    @test forged.status == 200
    @test json(forged)["role"] === nothing

    # The written cookie is sealed under THIS app's key. It used to be `role=user` in the clear.
    issued = internalrequest(app, Request("GET", "/issue"))
    @test !occursin("role=user", Nitro.header(issued, "Set-Cookie"))
    token = token_of(issued, "role")
    @test opens_under(token, "role", key_a) == "user"

    # And the app reads its own cookie back.
    back = internalrequest(app, Request("GET", "/whoami", ["Cookie" => "role=$token"]))
    @test json(back)["role"] == "user"
end

@testset "a task the handler hands the request to reads the serving app from it" begin
    app = App(mod = @__MODULE__)
    configcookies(app; secret_key = key_a)
    urlpatterns(app, "",
        path("/spawned", req -> Res.json(Dict("s" => fetch(Threads.@spawn get_cookie(req, "s"))))),
        path("/spawned_write", req -> (r = Res.send("ok");
                                       wait(Threads.@spawn set_cookie!(req, r, "s", "w")); r)))
    token = token_of(set_cookie!(app, Response(200), "s", "v"), "s")
    @test json(internalrequest(app, Request("GET", "/spawned", ["Cookie" => "s=$token"])))["s"] == "v"
    # A raw value is not trusted there either.
    @test json(internalrequest(app, Request("GET", "/spawned", ["Cookie" => "s=v"])))["s"] === nothing
    # ...and a cookie the task writes through `req` is sealed under the serving app's key.
    written = internalrequest(app, Request("GET", "/spawned_write"))
    @test !occursin("s=w", Nitro.header(written, "Set-Cookie"))
    @test opens_under(token_of(written, "s"), "s", key_a) == "w"
end

@testset "set_cookie! without an app is gone (#1073)" begin
    @test_throws MethodError set_cookie!(Response(200), "s", "v")
    @test !hasmethod(set_cookie!, Tuple{Response, String, String})
end

@testset "two apps serving concurrently each use their own key" begin
    apps = (App(mod = @__MODULE__), App(mod = @__MODULE__))
    keys = (key_a, key_b)
    for (app, key) in zip(apps, keys)
        configcookies(app; secret_key = key)
        # Each writes with its own key, read from the request...
        urlpatterns(app, "", path("/w", req -> (r = Res.send("ok"); set_cookie!(req, r, "w", "v"); r)))
        # ...and reads with it, from the request.
        urlpatterns(app, "", path("/r", req -> Res.send(something(get_cookie(req, "w"), "none"))))
    end
    n = 64
    tokens = Vector{String}(undef, n)
    @sync for i in 1:n
        Threads.@spawn tokens[i] = token_of(internalrequest(apps[isodd(i) ? 1 : 2], Request("GET", "/w")), "w")
    end
    for i in 1:n
        own, other = isodd(i) ? (keys[1], keys[2]) : (keys[2], keys[1])
        @test opens_under(tokens[i], "w", own) == "v"
        @test opens_under(tokens[i], "w", other) === nothing
    end
    read_back = Vector{String}(undef, n)
    @sync for i in 1:n
        Threads.@spawn read_back[i] = Nitro.text(internalrequest(apps[isodd(i) ? 1 : 2],
                                                 Request("GET", "/r", ["Cookie" => "w=$(tokens[i])"])))
    end
    @test all(==("v"), read_back)
    # A token sealed under the other app's key does not open.
    @test Nitro.text(internalrequest(apps[2], Request("GET", "/r", ["Cookie" => "w=$(tokens[1])"]))) == "none"
end

@testset "serving an App past a GLOBAL cookie key warns" begin
    # The one setup #308 makes worse: the key sits on the global app, an explicit App is served,
    # and the helpers -- which used to find the global key by accident -- now write plaintext.
    resetstate()
    try
        configcookies(secret_key = key_g)
        bare = App(mod = @__MODULE__)
        @test_logs (:warn, r"GLOBAL app.*NOT encrypted") Nitro._warn_shadowed_cookie_key(bare, nothing)
        # ...and `serve(app)` really calls it. An invalid `revise` makes serve refuse right after,
        # before anything binds a port.
        @test_logs (:warn, r"GLOBAL app") match_mode = :any begin
            @test_throws ArgumentError serve(bare; revise = :bogus, show_banner = false)
        end
        # ...and `serve(app; secret_key = …)` reaches it as the key it is (#571 names the keyword).
        @test_logs min_level = Base.CoreLogging.Warn begin
            @test_throws ArgumentError serve(bare; secret_key = key_a, revise = :bogus, show_banner = false)
        end
        # ...and the message never carries the key.
        logger = Test.TestLogger()
        Base.CoreLogging.with_logger(() -> Nitro._warn_shadowed_cookie_key(bare, nothing), logger)
        @test !any(r -> occursin(key_g, r.message), logger.logs)

        # Silent whenever the served app does have a key, or is the global app itself.
        keyed = App(mod = @__MODULE__)
        configcookies(keyed; secret_key = key_a)
        @test_logs min_level = Base.CoreLogging.Warn Nitro._warn_shadowed_cookie_key(keyed, nothing)
        @test_logs min_level = Base.CoreLogging.Warn Nitro._warn_shadowed_cookie_key(bare, key_a)
        @test_logs min_level = Base.CoreLogging.Warn Nitro._warn_shadowed_cookie_key(Nitro.CONTEXT[], nothing)
    finally
        resetstate()
    end
    # No global key: nothing to shadow.
    @test_logs min_level = Base.CoreLogging.Warn Nitro._warn_shadowed_cookie_key(App(mod = @__MODULE__), nothing)
end

@testset "a request no pipeline ran, and the singleton, mean the global app" begin
    resetstate()
    try
        configcookies(secret_key = key_g)
        @test Nitro.Core._state(Request("GET", "/")).scope.app === nothing

        # A request no pipeline has run reads and writes with the global app.
        token = token_of(set_cookie!(Request("GET", "/"), Response(200), "g", "v"), "g")
        @test opens_under(token, "g", key_g) == "v"
        @test get_cookie(Request("GET", "/", ["Cookie" => "g=$token"]), "g") == "v"

        # Inside a request served by the singleton app.
        urlpatterns("", path("/s308", req -> (r = Res.send(something(get_cookie(req, "g"), "none"));
                                              set_cookie!(req, r, "g", "w"); r)))
        first = internalrequest(Request("GET", "/s308"))
        @test String(first.body) == "none"
        token = token_of(first, "g")
        @test opens_under(token, "g", key_g) == "w"
        @test String(internalrequest(Request("GET", "/s308", ["Cookie" => "g=$token"])).body) == "w"
    finally
        resetstate()
    end
end
end

# #329: four parsing and attribute defects on the same surface.
@testitem "Cookie parsing: exact names, request-only Cookie, __Host- sessions, strict Domain (#329)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro
using Nitro.Types: CookieConfig
using HTTP
using Test
const Cookies = Nitro.Cookies

@testset "a case-folded name cannot shadow a prefixed cookie" begin
    # The "Cookie Crumbles" bypass: browsers that check prefixes case-sensitively let anyone plant
    # `__HOST-csrf_token`, and a case-insensitive first match returned it for `__Host-csrf_token`.
    req = Request("GET", "/", ["Cookie" => "__HOST-csrf_token=attacker; __Host-csrf_token=legit"])
    @test Cookies.get_cookie(req, "__Host-csrf_token") == "legit"
    @test Cookies.parse_cookies(req)["__Host-csrf_token"] == "legit"
    @test Cookies.parse_cookies(req)["__HOST-csrf_token"] == "attacker"   # a different cookie
end

@testset "get_cookie and parse_cookies agree: the first occurrence wins" begin
    req = Request("GET", "/", ["Cookie" => "a=1; b=x; a=2"])
    @test Cookies.get_cookie(req, "a") == "1"
    @test Cookies.parse_cookies(req)["a"] == "1"        # used to be "2"
    # Every Cookie header in a header list is read (HTTP/2 may split the list), in order. A raw
    # list, because `Request` itself folds repeated headers into one value.
    split_headers = ["Cookie" => "a=1", "Cookie" => "c=3; a=2"]
    @test Cookies.parse_cookies(split_headers)["c"] == "3"  # used to stop at the first header
    @test Cookies.parse_cookies(split_headers)["a"] == "1"
    @test Cookies.get_cookie(split_headers, "c") == "3"

    # The Cookie{T} extractor agrees with get_cookie on the same request. It used to read a
    # lowercased header Dict, which keeps only the LAST `cookie` header.
    spaced = Request("GET", "/", ["Cookie" => "a=1", "X-Other" => "y", "Cookie" => "a=2"])
    param = Nitro.Types.Param(name = :a, type = Nitro.Cookie{String})
    extracted = Nitro.Extractors.extract(param, Nitro.Types.LazyRequest(request = spaced), nothing).value
    @test extracted == Cookies.get_cookie(spaced, "a")
    @test extracted == "1"
end

@testset "a request's Set-Cookie is not a cookie" begin
    req = Request("GET", "/", ["Set-Cookie" => "role=admin"])
    @test Cookies.get_cookie(req, "role") === nothing
    @test Cookies.get_cookie(req.headers, "role") === nothing
    @test Cookies.get_cookie(["Set-Cookie" => "role=admin"], "role") === nothing
    @test isempty(Cookies.parse_cookies(req))
    # A response is read from Set-Cookie, and only Set-Cookie.
    res = Response(200, ["Set-Cookie" => "role=user; Path=/", "Cookie" => "role=admin"])
    @test Cookies.get_cookie(res, "role") == "user"
    @test Cookies.get_cookie(Response(200, ["Cookie" => "role=admin"]), "role") === nothing
end

@testset "Domain is validated strictly on every path" begin
    for bad in ("evil.com; Secure", "evil.com;HttpOnly", "a b.com", "a.com:8080")
        @test_throws ArgumentError Cookies.format_cookie("a", "b"; domain = bad)
        @test_throws ArgumentError CookieConfig(domain = bad)
        @test_throws ArgumentError Cookies.set_cookie!(Response(200), "a", "b"; domain = bad, encrypted = false)
        @test_throws ArgumentError Cookies.load_cookie_settings!(Dict("domain" => bad))
    end
    # Valid domains are normalized the same way everywhere.
    @test CookieConfig(domain = " Example.COM ").domain == "example.com"
    @test occursin("Domain=example.com", Cookies.format_cookie("a", "b"; domain = "Example.com"))
    cfg = CookieConfig(domain = ".sub.example.com")
    @test occursin("Domain=.sub.example.com",
                   Nitro.header(Cookies.set_cookie!(Response(200), "a", "b"; config = cfg, encrypted = false), "Set-Cookie"))
end

@testset "the session cookie takes the most protected name its attributes allow" begin
    store() = MemoryStore{String, Dict{String, Any}}()
    touch_session(req) = (getsession(req)["n"] = get(getsession(req), "n", 0) + 1; Response(200))
    set_cookie_line(mw, req = Request("GET", "/")) = Nitro.header(mw.middleware(touch_session)(req), "Set-Cookie")
    name_in(line) = split(line, '='; limit = 2)[1]

    @test name_in(set_cookie_line(SessionMiddleware(store = store()))) == "__Host-nitro_session"
    @test name_in(set_cookie_line(SessionMiddleware(store = store(), domain = "example.com"))) == "__Secure-nitro_session"
    @test name_in(set_cookie_line(SessionMiddleware(store = store(), path = "/app"))) == "__Secure-nitro_session"
    @test name_in(set_cookie_line(SessionMiddleware(store = store(), secure = false))) == "nitro_session"
    # A whole `config` decides it too.
    @test name_in(set_cookie_line(SessionMiddleware(store = store(),
        config = CookieConfig(secure = false)))) == "nitro_session"

    # The default name round-trips: the session is found again on the next request.
    mw = SessionMiddleware(store = store())
    first = set_cookie_line(mw)
    @test occursin("Secure", first) && occursin("Path=/", first) && !occursin("Domain=", first)
    pair = split(first, ';')[1]
    second = mw.middleware(req -> Res.json(Dict("n" => getsession(req)["n"])))(Request("GET", "/", ["Cookie" => pair]))
    @test json(second)["n"] == 1

    # An explicit prefixed name the attributes cannot carry would be dropped by browsers.
    @test_throws ArgumentError SessionMiddleware(store = store(), cookie_name = "__Host-s", domain = "example.com")
    @test_throws ArgumentError SessionMiddleware(store = store(), cookie_name = "__Host-s", path = "/app")
    @test_throws ArgumentError SessionMiddleware(store = store(), cookie_name = "__Secure-s", secure = false)
    # The documented opt-out keeps the old name.
    @test name_in(set_cookie_line(SessionMiddleware(store = store(), cookie_name = "nitro_session"))) == "nitro_session"
end
end

# #680: a cookie name is an RFC 9110 `token` (RFC 6265bis §4.1.1), and a token is ASCII. The
# character check was built on Julia's Unicode-aware `isletter`, so a non-ASCII letter
# went out in a `Set-Cookie` that browsers handle inconsistently instead of being refused.
@testitem "Cookie names are ASCII tokens (#680)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro
using HTTP
using Test
const Cookies = Nitro.Cookies

@testset "a non-ASCII name is an ArgumentError, like any other non-tchar" begin
    # Fullwidth A; and an Arabic-Indic digit, which `isdigit` already refused -- kept out.
    for name in ("café", "Ａ", "名前", "a٣")
        @test_throws ArgumentError Cookies.format_cookie(name, "v")
        @test_throws ArgumentError Cookies.set_cookie!(Response(200), name, "v"; encrypted = false)
    end
end

@testset "every ASCII tchar is still a legal name" begin
    name = "aZ09!#\$%&'*+-.^_`|~"
    @test startswith(Cookies.format_cookie(name, "v"), "$name=v")
    res = Response(200)
    Cookies.set_cookie!(res, name, "v"; encrypted = false)
    @test startswith(Nitro.header(res, "Set-Cookie"), "$name=v")
end
end

@testitem "get_cookie walks the headers without allocating per header (#543)" tags=[:core] setup=[NitroCommon] begin
using Nitro
using HTTP
using Test
const Cookies = Nitro.Cookies

# 15 headers, the Cookie one last: every lookup walks past the other 14 names first.
filler = ["Host" => "a.example", "User-Agent" => "probe/1.0", "Accept" => "*/*",
          "Accept-Language" => "en", "Accept-Encoding" => "gzip", "Connection" => "keep-alive",
          "Cache-Control" => "no-cache", "Pragma" => "no-cache", "Referer" => "https://a.example/",
          "Sec-Fetch-Dest" => "empty", "Sec-Fetch-Mode" => "cors", "DNT" => "1",
          "X-One" => "1", "X-Two" => "2"]
req = Request("GET", "/", vcat(filler, ["Cookie" => "theme=dark; sid=abc; csrf=xyz"]))

@testset "the header-name match is ASCII case-insensitive, and nothing looser" begin
    @test Cookies.get_cookie(req, "sid") == "abc"
    @test Cookies.get_cookie(["cOoKiE" => "sid=abc"], "sid") == "abc"
    @test Cookies.parse_cookies(["COOKIE" => "sid=abc"])["sid"] == "abc"
    res = Response(200, ["SET-COOKIE" => "sid=abc; Path=/"])
    @test Cookies.get_cookie(res, "sid") == "abc"
    @test Cookies.parse_cookies(res)["sid"] == "abc"
    # KELVIN SIGN lowercases to 'k', so `lowercase(k) == "cookie"` used to accept this name.
    # A header name is an ASCII token; only A-Z fold.
    @test Cookies.get_cookie(["CooKie" => "sid=abc"], "sid") === nothing
    @test isempty(Cookies.parse_cookies(["CooKie" => "sid=abc"]))
end

@testset "a lookup costs what the value costs, not a String per header" begin
    # `lowercase(k)` per header was 7 allocations each -- ~90 on this request, paid by every
    # cookie-reading middleware on every request. The positive control does exactly that walk
    # and must break the bound.
    # `r`, a local: a closure over the untyped testitem global would allocate on its own.
    @testset let r = req,
                 lookup = allocs(() -> Cookies.get_cookie(r, "csrf")),
                 lowercasing = allocs(() -> count(h -> lowercase(h.first) == "cookie", r.headers))
        @test lookup.count <= 5
        @test lowercasing.count > 5
    end
end
end

# #545: every encrypted cookie re-derived its AES key with HKDF on SHA.jl -- 59 allocations and
# two thirds of the decrypt -- although the key is a pure function of the secret. HKDF now runs
# on libcrypto, and the places that seal a secret once (`CookieConfig`, `CookieAuthMiddleware`)
# derive the key there as a `CookieKey`.
@testitem "Cookie keys are derived once, on libcrypto (#545)" tags=[:core, :security] setup=[NitroCommon] begin
using Nitro
using Nitro.Types: CookieConfig
using HTTP
using Test
using Dates
using SHA
using JSON
using Random
const Cookies = Nitro.Cookies
const Crypto = Nitro.Crypto
const CookieKey = Crypto.CookieKey
using Nitro.Errors: CookieError

secret = SecretString("nitro-test-cookie-secret-0123456789abcdef")
other = SecretString("another-cookie-secret-0123456789abcdef!!")
# Minted by the SHA.jl HKDF this replaced (main at 23a86dce), so the format is pinned against
# the old code and not against itself.
old_key = "a86cd5c50d2ede3338b2d07c0e0f969483fe0e021d182c2d8a7f809d0cea9e6b"
old_token = "AcLABK0IRLsAaUhWn8gSsZA8oqRUQYMglNVYgoTukUs7ai_YZAYnZaFpwXql-hdrl0yW2g"
opened_at = DateTime(2026, 10, 22)

@testset "HKDF on libcrypto matches an SHA.jl HKDF byte for byte" begin
    function reference(ikm, salt, info, len)
        prk = SHA.hmac_sha256(isempty(salt) ? zeros(UInt8, 32) : Vector{UInt8}(salt), Vector{UInt8}(ikm))
        okm, block, i = UInt8[], UInt8[], 0x01
        while length(okm) < len
            block = SHA.hmac_sha256(prk, vcat(block, Vector{UInt8}(info), i))
            append!(okm, block)
            i += 0x01
        end
        return okm[1:len]
    end
    rng = Random.RandomDevice()
    mismatches = Any[]
    for ikm_len in (0, 1, 32, 64, 65, 200), salt_len in (0, 13, 64, 65), info_len in (0, 10, 27, 80),
        len in (1, 31, 32, 33, 64, 100)
        ikm, salt, info = rand(rng, UInt8, ikm_len), rand(rng, UInt8, salt_len), rand(rng, UInt8, info_len)
        Crypto._hkdf_sha256(ikm, salt, info, len) == reference(ikm, salt, info, len) ||
            push!(mismatches, (ikm_len, salt_len, info_len, len))
    end
    @test mismatches == Any[]
    # The longest output, and inputs that are not dense vectors.
    ikm = rand(rng, UInt8, 40)
    @test Crypto._hkdf_sha256(ikm, UInt8[], UInt8[1, 2], 255 * 32) == reference(ikm, UInt8[], UInt8[1, 2], 255 * 32)
    @test Crypto._hkdf_sha256(view(ikm, 1:2:40), view(ikm, 2:2:20), view(ikm, 3:9), 42) ==
          reference(ikm[1:2:40], ikm[2:2:20], ikm[3:9], 42)
    @test Crypto._hkdf_sha256(codeunits("key"), UInt8[], UInt8[], 32) == reference(codeunits("key"), UInt8[], UInt8[], 32)
end

@testset "a key and a token from the old derivation still open" begin
    @test bytes2hex(Crypto._cookie_key(secret)) == old_key
    @test bytes2hex(collect(CookieKey(secret).bytes)) == old_key
    for key in (secret, Crypto.reveal(secret), CookieKey(secret))
        @test Crypto.decrypt_payload(key, old_token; purpose = "auth_token", now = opened_at) == "user-42"
    end
    req = Request("GET", "/", ["Cookie" => "auth_token=$old_token"])
    @test Cookies.get_cookie(req, "auth_token"; encrypted = true, config = CookieConfig(secret_key = secret)) == "user-42"
    @test_throws CookieError Crypto.decrypt_payload(CookieKey(other), old_token; purpose = "auth_token", now = opened_at)
end

@testset "a CookieKey and its secret seal and open each other's tokens" begin
    by_key = Crypto.encrypt_payload(CookieKey(secret), "v"; purpose = "p")
    by_secret = Crypto.encrypt_payload(secret, "v"; purpose = "p")
    @test Crypto.decrypt_payload(secret, by_key; purpose = "p") == "v"
    @test Crypto.decrypt_payload(CookieKey(secret), by_secret; purpose = "p") == "v"
    @test_throws CookieError Crypto.decrypt_payload(CookieKey(secret), by_key; purpose = "q")
end

@testset "CookieConfig derives it at construction, and stays a value" begin
    cfg = CookieConfig(secret_key = secret)
    @test cfg.cookie_key isa CookieKey
    @test cfg.cookie_key.bytes == CookieKey(secret).bytes
    @test CookieConfig().cookie_key === nothing
    # An NTuple, not a Vector: two configs built from one secret are still equal.
    @test CookieConfig(secret_key = secret) == CookieConfig(secret_key = Crypto.reveal(secret))
    @test CookieConfig(secret_key = secret) != CookieConfig(secret_key = other)
    # The positional form keeps its nine arguments; the key is never passed in.
    @test CookieConfig(secret, true, true, "Lax", "/", nothing, nothing, nothing, nothing) == cfg
    @test_throws MethodError CookieConfig(cookie_key = CookieKey(secret))
end

@testset "a per-call secret_key still wins over the config's key" begin
    token = Crypto.encrypt_payload(other, "mine"; purpose = "c")
    req = Request("GET", "/", ["Cookie" => "c=$token"])
    cfg = CookieConfig(secret_key = secret)
    @test Cookies.get_cookie(req, "c"; encrypted = true, config = cfg) === nothing
    @test Cookies.get_cookie(req, "c"; encrypted = true, config = cfg, secret_key = other) == "mine"
    res = Cookies.set_cookie!(Response(200), "c", "mine"; config = cfg, secret_key = other)
    sealed = split(split(Nitro.header(res, "Set-Cookie"), ';')[1], '='; limit = 2)[2]
    @test Crypto.decrypt_payload(other, sealed; purpose = "c") == "mine"
end

@testset "nothing that holds a derived key prints it" begin
    key = CookieKey(secret)
    leaked(s) = occursin(old_key, s) || occursin(repr(key.bytes), s) || occursin(Crypto.reveal(secret), s)
    @test repr(key) == "CookieKey(****)"
    @test sprint(show, MIME"text/plain"(), key) == "CookieKey(****)"
    @test JSON.json(key) == "\"****\""
    cfg = CookieConfig(secret_key = secret)
    @test !leaked(repr(cfg))
    @test !leaked(sprint(show, MIME"text/plain"(), cfg))
    @test !leaked(repr(CookieAuthMiddleware(token -> token; secret_key = secret)))
end

@testset "an encrypted read derives no key per call" begin
    # The keyed bounds sit below the 59 allocations the SHA.jl derivation alone cost; the
    # positive control is the per-call path, which still derives and must cost more.
    @testset let k = CookieKey(secret), s = secret, t = old_token, at = opened_at,
                 cfg = CookieConfig(secret_key = secret),
                 req = Request("GET", "/", ["Cookie" => "auth_token=$old_token"]),
                 derive = allocs(() -> Crypto._cookie_key(s)),
                 keyed = allocs(() -> Crypto.decrypt_payload(k, t; purpose = "auth_token", now = at)),
                 per_call = allocs(() -> Crypto.decrypt_payload(s, t; purpose = "auth_token", now = at)),
                 read = allocs(() -> Cookies.get_cookie(req, "auth_token"; encrypted = true, config = cfg))
        # 11 measured (#837: each of the derivation's two HMACs allocates a 64-byte pad), plus the
        # same 3 of headroom the bound had at 9.
        @test derive.count <= 14
        @test keyed.count <= 32
        @test read.count <= 35
        @test per_call.count >= keyed.count + 5
    end
end
end

# #563: `set_cookie!` built a `Dict{Symbol,Any}` and a closure per write, normalized every
# attribute, then handed them to `format_cookie`, which normalized them again and joined a
# `parts` vector: ~44 allocations per Set-Cookie, paid by every session save, CSRF re-send and
# auth cookie. It now resolves the keywords directly and writes the line once.
@testitem "set_cookie! normalizes once and writes the line once (#563)" tags=[:core] setup=[NitroCommon] begin
using Nitro
using Nitro.Types: CookieConfig
using HTTP
using Test
using Dates
const Cookies = Nitro.Cookies

set(cfg = CookieConfig(); kw...) =
    Nitro.header(Cookies.set_cookie!(Response(200), "sid", "v"; config = cfg, encrypted = false, kw...), "Set-Cookie")

@testset "the bytes are the ones the old two-pass path wrote" begin
    # Each expected line is what main (23a86dce) wrote for the same call.
    app = CookieConfig(httponly = false, secure = false, samesite = "strict", path = "/app",
                       domain = "Example.COM", maxage = 60)
    @test set() == "sid=v; Path=/; HttpOnly; SameSite=Lax; Secure"
    @test set(app) == "sid=v; Path=/app; Domain=example.com; Max-Age=60; SameSite=Strict"
    @test set(app; maxage = 3600) == "sid=v; Path=/app; Domain=example.com; Max-Age=3600; SameSite=Strict"
    @test set(; expires = "2025-06-09T10:18:14Z") == "sid=v; Path=/; Expires=Mon, 09 Jun 2025 10:18:14 GMT; HttpOnly; SameSite=Lax; Secure"
    @test set(CookieConfig(expires = DateTime(2030, 1, 2, 3, 4, 5))) ==
          "sid=v; Path=/; Expires=Wed, 02 Jan 2030 03:04:05 GMT; HttpOnly; SameSite=Lax; Secure"
    @test set(; maxage = 0) == "sid=v; Path=/; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; HttpOnly; SameSite=Lax; Secure"
    @test set(; maxage = -5) == "sid=v; Path=/; Max-Age=-5; HttpOnly; SameSite=Lax; Secure"
    @test set(; path = "rel") == "sid=v; Path=/; HttpOnly; SameSite=Lax; Secure"
    @test set(; samesite = "weird") == "sid=v; Path=/; HttpOnly; SameSite=Lax; Secure"
    # `lowercase` maps 'İ' to 'i', so this spelling has always read as Strict; it still does.
    @test set(CookieConfig(samesite = "strİct")) == "sid=v; Path=/; HttpOnly; SameSite=Strict; Secure"
    @test set(; attrs = Dict("Max-Age" => "30", "SameSite" => "strict", "http_only" => "false")) ==
          "sid=v; Path=/; Max-Age=30; SameSite=Strict; Secure"
    @test set(; attrs = Dict(:path => "/a", :domain => "x.org", :secure => 0), path = "/kw") ==
          "sid=v; Path=/kw; Domain=x.org; HttpOnly; SameSite=Lax"
    @test_logs (:warn, r"SameSite=None cookies must also be Secure") match_mode = :any begin
        @test set(CookieConfig(samesite = "NONE", secure = false)) == "sid=v; Path=/; HttpOnly; SameSite=None; Secure"
    end
    # An `attrs` entry that is `nothing` still overrides the config, as it always has: it is how
    # one cookie drops a configured Max-Age or Expires.
    dated = CookieConfig(maxage = 60, expires = DateTime(2030, 1, 1))
    @test set(dated; attrs = Dict(:maxage => nothing)) ==
          "sid=v; Path=/; Expires=Tue, 01 Jan 2030 00:00:00 GMT; HttpOnly; SameSite=Lax; Secure"
    @test set(CookieConfig(expires = DateTime(2030, 1, 1)); attrs = Dict(:expires => nothing)) ==
          "sid=v; Path=/; HttpOnly; SameSite=Lax; Secure"
    @test set(CookieConfig(samesite = "Strict"); attrs = Dict(:samesite => nothing)) ==
          "sid=v; Path=/; HttpOnly; SameSite=Lax; Secure"
    @test_throws ArgumentError("domain: expected String, got Nothing") set(; attrs = Dict(:domain => nothing))
    @test_throws ArgumentError("path: expected String, got Nothing") set(; attrs = Dict(:path => nothing))
    # With both invalid, the path's error is the one reported, from either branch.
    @test_throws ArgumentError("path: expected String, got Nothing") set(; attrs = Dict(:path => nothing, :domain => nothing))
    @test_throws ArgumentError("path: contains invalid character: ';'") set(; path = "/a;b", domain = "bad;d")
    # A `nothing` keyword defers to an `attrs` entry for the same attribute.
    @test set(; attrs = Dict(:maxage => 3), maxage = nothing) == "sid=v; Path=/; Max-Age=3; HttpOnly; SameSite=Lax; Secure"
    # ... while a keyword left `nothing` means "the config's".
    @test set(dated; maxage = nothing) == "sid=v; Path=/; Max-Age=60; HttpOnly; SameSite=Lax; Secure"
    @test_throws ArgumentError set(; domain = "bad;domain")
    @test_throws ArgumentError set(; path = "/a;b")
    @test_throws ArgumentError Cookies.set_cookie!(Response(200), "bad name", "v"; encrypted = false)
    @test_throws ArgumentError Cookies.set_cookie!(Response(200), "sid", "bad value"; encrypted = false)
end

@testset "format_cookie still validates everything, through the same writer" begin
    @test Cookies.format_cookie("n", "v"; samesite = "  STRICT ") == "n=v; Path=/; HttpOnly; SameSite=Strict; Secure"
    @test Cookies.format_cookie("n", "v"; samesite = "nope") == "n=v; Path=/; HttpOnly; Secure"
    # `uppercasefirst` maps 'ſ' (LONG S) to 'S', so format_cookie has always read this as Strict.
    @test Cookies.format_cookie("n", "v"; samesite = "ſtrict") == "n=v; Path=/; HttpOnly; SameSite=Strict; Secure"
    @test Cookies.format_cookie("n", "v", CookieConfig(maxage = 0)) ==
          "n=v; Path=/; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; HttpOnly; SameSite=Lax; Secure"
    @test Cookies.format_cookie("n", "v"; domain = "A.b", maxage = 5, expires = DateTime(2030, 1, 1)) ==
          "n=v; Path=/; Domain=a.b; Max-Age=5; HttpOnly; SameSite=Lax; Secure"
    @test_throws ArgumentError Cookies.format_cookie("n", "v"; path = "")
    @test_throws ArgumentError Cookies.format_cookie("n", "v"; path = "rel")
    @test_throws ArgumentError Cookies.format_cookie("n", "v"; domain = "a b")
    # Max-Age is written digit by digit now, so hold it to `string` at the edges.
    for n in (7, 10, 86400, -1, -10, typemax(Int), typemin(Int))
        @test Cookies.format_cookie("n", "v"; maxage = n, httponly = false, samesite = "") == "n=v; Path=/; Max-Age=$n; Secure"
    end
end

@testset "a framework cookie write costs a handful of allocations" begin
    # The session middleware's call. The bound sits far below the ~44 the two-pass path cost;
    # the positive control is a copy of the work that path did per write -- the Dict, the
    # SameSite `lowercase`, and the joined `parts` -- and must break it.
    @testset let cfg = CookieConfig(),
                 fresh = allocs(() -> Response(200, ["Content-Type" => "text/plain", "Date" => "x"])),
                 write = allocs(() -> Cookies.set_cookie!(Response(200, ["Content-Type" => "text/plain", "Date" => "x"]),
                                                         "__Host-nitro_session", "0123456789abcdef";
                                                         config = cfg, encrypted = false, maxage = 86400)),
                 old_work = allocs(() -> begin
                     d = Dict{Symbol, Any}(); d[:maxage] = 86400
                     ss = uppercasefirst(lowercase(strip("Lax")))
                     join(["__Host-nitro_session=0123456789abcdef", "Path=/", "Max-Age=$(d[:maxage])",
                           "HttpOnly", "SameSite=$ss", "Secure"], "; ")
                 end)
        @test write.count - fresh.count <= 10
        @test old_work.count > 10
    end
end
end

@testitem "serve builds its cookie config without a keyword call (#856)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Dates
using Nitro
using Nitro.Types: CookieConfig, SecretString

# `serve` builds the config it installs from the App's current one (`_serve_cookies`). Through the
# keyword form, with the current config's five `Nullable` fields, that call was static only when
# the compiler inlined the constructor: Julia 1.13 did and 1.14 does not, so a trimmed `serve`
# died with a `MethodError` there. It goes through `CookieConfig`'s `base` form, whose only
# `Union` argument is the key. Pinned on the shape, not on 1.13's verdict: there the keyword call
# was static too, so only `optimize = false` tells the two apart.
const S = Nitro.Core._serve_cookies
key = "k" ^ 32
for types in ((CookieConfig, Nothing, Nothing, Nothing, Nothing),        # serve's defaults
              (CookieConfig, String, Bool, Bool, String),               # every override passed
              (CookieConfig, SecretString, Nothing, Bool, Nothing))
    @test isempty(kwcalls(S, types; optimize = false))
    @test isempty(kwcalls(S, types))
    @test constructs(S, types, CookieConfig)
end
# ...and `serve` builds its config there, not through a keyword call of its own. Read in its
# keyword body, where its code is; its other keyword calls are not this pin's business.
# `serve`'s body is `_serve_with` (#1021 step 3); `Core.serve` only forwards its keywords there.
# Since #1021 step 9 it takes no listener tag: one server, so `App` is its only positional argument.
body, body_types = keyword_body(Nitro.Core._serve_with, (App,))
@test calls_to(body, body_types, S)
@test isempty(kwcalls(body, body_types; optimize = false, to = CookieConfig))
@test !isempty(kwcalls(body, body_types; optimize = false))   # the reader does see its others

# The same config the keyword form builds, for every combination of overrides.
base = CookieConfig(secret_key = "b" ^ 32, httponly = false, secure = false, samesite = "Strict",
                    path = "/app", domain = "Example.COM", maxage = 60,
                    expires = DateTime(2030, 1, 2), max_cookie_size = 2048)
keyword_form(current, secret_key, httponly, secure, samesite) = CookieConfig(
    secret_key = isnothing(secret_key) ? current.secret_key : secret_key,
    httponly = isnothing(httponly) ? current.httponly : httponly,
    secure = isnothing(secure) ? current.secure : secure,
    samesite = isnothing(samesite) ? current.samesite : samesite,
    path = current.path, domain = current.domain, maxage = current.maxage,
    expires = current.expires, max_cookie_size = current.max_cookie_size)
for current in (base, CookieConfig()), secret_key in (nothing, key, SecretString(key)),
    httponly in (nothing, true), secure in (nothing, false), samesite in (nothing, "None")
    built = S(current, secret_key, httponly, secure, samesite)
    @test built == keyword_form(current, secret_key, httponly, secure, samesite)
    @test built.domain == current.domain && built.path == current.path
    @test (built.cookie_key === nothing) == (built.secret_key === nothing)
end
@test S(base, nothing, nothing, nothing, nothing).domain == "example.com"   # carried, normalized once

# The key is still sealed and checked on this path.
@test S(CookieConfig(), key, nothing, nothing, nothing).secret_key isa SecretString
@test_throws ArgumentError S(CookieConfig(), "s" ^ 31, nothing, nothing, nothing)
@test_throws ArgumentError S(CookieConfig(), Vector{UInt8}(key), nothing, nothing, nothing)
@test_throws ArgumentError S(CookieConfig(), "", nothing, nothing, nothing)
end

@testitem "A cookie that is not valid UTF-8 reads as a missing one (#1144)" tags=[:core, :security, :network] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: Cookie, get_cookie, parse_cookies

const BAD = String(UInt8['x', 0xff])

# A store that fails on an id it cannot encode, as a database driver does.
struct PickyStore <: Nitro.AbstractSessionStore{String, Dict{String, Any}}
    inner::MemoryStore{String, Dict{String, Any}}
end
checked(id) = isvalid(id) ? id : error("invalid byte sequence")
Nitro.get_session(s::PickyStore, id::String) = Nitro.get_session(s.inner, checked(id))
Nitro.set_session!(s::PickyStore, id::String, v::Dict{String, Any}; kw...) = Nitro.set_session!(s.inner, checked(id), v; kw...)
Nitro.delete_session!(s::PickyStore, id::String) = Nitro.delete_session!(s.inner, checked(id))
Nitro.cleanup_expired_sessions!(s::PickyStore) = Nitro.cleanup_expired_sessions!(s.inner)

@testset "the readers agree, and only the bad cookie is lost" begin
    req = Request("GET", "/", ["Cookie" => "a=$BAD; b=2; a=1"])
    @test get_cookie(req, "a") === nothing
    @test get_cookie(req, "a", "default") == "default"
    @test get_cookie(req, "b") == "2"
    # The first `a` is the client's `a` (#329): dropping it does not promote the second.
    @test parse_cookies(req) == Dict("b" => "2")
end

app = App()
urlpatterns(app, "", [
    path("/cookie", (req, a::Cookie{String}) -> Res.json(Dict("a" => a.value)); method = "GET"),
    path("/number", (req, a::Cookie{Int}) -> Res.json(Dict("a" => a.value)); method = "GET"),
    path("/session", req -> Res.send("in"); method = "GET",
         middleware = [SessionMiddleware(store = PickyStore(MemoryStore()), cookie_name = "sid")]),
    path("/auth", req -> Res.send("in"); method = "GET",
         middleware = [CookieAuthMiddleware(t -> isvalid(t) ? Dict("sub" => t) : error("bytes"); cookie_name = "tok")]),
    path("/csrf", req -> Res.send("in"); method = "POST",
         middleware = [SessionMiddleware(store = MemoryStore(), cookie_name = "sid"),
                       CSRFMiddleware("csrf-secret-for-the-invalid-utf8-test-0123456789")]),
])
port = get_free_port()
serve(app; port, host = HOST, async = true, show_banner = false, show_errors = false, access_log = nothing)
function ask(target, cookie; method = "GET")
    reply = raw_exchange(port, [codeunits("$method $target HTTP/1.1\r\nHost: x\r\nConnection: close\r\n" *
                                          "Cookie: $cookie\r\nContent-Length: 0\r\n\r\n")])
    return parse(Int, split(reply, ' ')[2]), last(split(reply, "\r\n\r\n"; limit = 2))
end
try
    @testset "over a socket: a missing cookie, never a 500" begin
        @test ask("/cookie", "a=$BAD") == (200, "{\"a\":null}")
        @test ask("/cookie", "other=$BAD; a=1") == (200, "{\"a\":\"1\"}")
        @test ask("/number", "a=$BAD") == (200, "{\"a\":null}")
        @test ask("/session", "sid=$BAD") == (200, "in")
        @test first(ask("/auth", "tok=$BAD")) == 401
        @test ask("/auth", "other=$BAD; tok=me") == (200, "in")
        @test first(ask("/csrf", "__Host-csrf_token=$BAD"; method = "POST")) == 403
    end
finally
    terminate(app)
end
end
