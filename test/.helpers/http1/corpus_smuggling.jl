# Corpus 1 (#1021 step 0): HTTP/1.1 request smuggling and framing, hand-written.
#
# Every case is a raw input written as a Julia string literal with explicit escapes, the verdict a
# correct server gives it, and the RFC 9112/9110 section that verdict rests on. The policy is
# STRICT: a message whose framing is ambiguous is refused, never resolved. Where RFC 9112 lets a
# server choose, `choice` says which way this corpus went. The choices are listed in the PR that
# added this file (#1021 step 0) and recorded in docs nowhere else yet: changing one is a decision,
# made by editing the case and saying why in the commit.
#
# Limits are HTTP.jl 2.16's defaults, the values its server runs with:
#   - 64 KiB per line, CRLF included (`_HTTP1_DEFAULT_MAX_LINE_BYTES`): the request line (over it:
#     414 here, 431 in HTTP.jl), each header line, each chunk-size line and each trailer line (431);
#   - 1 MiB of header lines, the final empty line included, the request line not
#     (`_HTTP1_DEFAULT_MAX_HEADER_BYTES`): over it, 431;
#   - 100 header lines, `Host` included (431), decided on #1021: HTTP.jl has no cap on the count;
#   - no cap on chunk-size digits (only Int64 overflow).
#
# Needs verdict.jl (`Case`, `req`, `accepted`, `refused`, `incomplete`).

const LINE_LIMIT = 64 * 1024
const HEADER_LIMIT = 1024 * 1024

# A well-formed request from parts: `head(…)` is everything up to and including the empty line.
head(reqline::String, fields::Vector{Pair{String,String}}) =
    reqline * "\r\n" * join((k * ": " * v * "\r\n" for (k, v) in fields)) * "\r\n"
get_(target = "/"; fields = ["Host" => "example.com"]) = head("GET $target HTTP/1.1", fields)

# A header section whose lines (the empty line included) add up to exactly `total` bytes, every
# line within the line limit. Starts with `Host: example.com`.
function header_block(total::Int)
    host = "Host: example.com\r\n"
    remaining = total - sizeof(host) - 2
    k = cld(remaining, LINE_LIMIT)              # lines needed, each spread evenly under the limit
    base, extra = divrem(remaining, k)
    lines = String[]
    for i in 1:k
        n = base + (i <= extra ? 1 : 0)         # this line's length, CRLF included
        prefix = "X-Fill-$(lpad(i, 3, '0')): "
        push!(lines, prefix * repeat("a", n - sizeof(prefix) - 2) * "\r\n")
    end
    @assert sum(sizeof, lines) == remaining
    return host * join(lines) * "\r\n"
end

function build_corpus_smuggling()
    C = Case[]
    H = ["Host" => "example.com"]

    ok(id, input, method, target, rfc; choice = "", kw...) =
        push!(C, Case(id, input, accepted(req(method, target; consumed = sizeof(input), kw...)), rfc; choice))
    bad(id, input, status, reason, rfc; choice = "") = push!(C, Case(id, input, refused(status, reason), rfc; choice))

    # ── Sanity: plain requests every parser accepts ─────────────────────────────────────────────
    let s = get_()
        ok("basic/get", s, "GET", "/", "RFC 9112 §3, §5"; headers = H)
    end
    let s = head("POST /submit HTTP/1.1", ["Host" => "example.com", "Content-Length" => "5"]) * "hello"
        ok("basic/post-content-length", s, "POST", "/submit", "RFC 9112 §6.2";
           headers = ["Host" => "example.com", "Content-Length" => "5"], framing = :length, cl = 5, body = "hello")
    end
    let s = "GET / HTTP/1.0\r\n\r\n"
        ok("basic/http10-no-host", s, "GET", "/", "RFC 9112 §3.2 (Host required in 1.1 only), §9.3"; v = (1, 0))
    end
    let s = get_("http://example.com/x?y=1")
        ok("basic/absolute-form-agrees-with-host", s, "GET", "http://example.com/x?y=1", "RFC 9112 §3.2.2"; headers = H)
    end
    let s = get_("http://EXAMPLE.com/x")
        ok("basic/absolute-form-authority-case", s, "GET", "http://EXAMPLE.com/x",
           "RFC 9110 §4.2.3 (host is case-insensitive)"; headers = H)
    end
    let s = head("OPTIONS * HTTP/1.1", H)
        ok("basic/asterisk-form", s, "OPTIONS", "*", "RFC 9112 §3.2.4"; headers = H)
    end
    let s = head("CONNECT example.com:443 HTTP/1.1", ["Host" => "example.com:443"])
        ok("basic/authority-form-connect", s, "CONNECT", "example.com:443", "RFC 9112 §3.2.3";
           headers = ["Host" => "example.com:443"])
    end
    let s = get_("/a/b?c=d&e=%20")
        ok("basic/query", s, "GET", "/a/b?c=d&e=%20", "RFC 9112 §3.2.1"; headers = H)
    end
    let s = head("PURGE /cache HTTP/1.1", H)
        ok("basic/extension-method", s, "PURGE", "/cache", "RFC 9110 §9.1 (any token)"; headers = H)
    end
    let s = head("get / HTTP/1.1", H)
        ok("basic/lowercase-method", s, "get", "/", "RFC 9110 §9.1 (case-sensitive token; routing answers it)"; headers = H,
           choice = "accepted by the parser: the method is a token, and an unknown method is the router's 404/405")
    end
    let s = head("GET / HTTP/1.2", H)
        ok("basic/http12-is-11", s, "GET", "/", "RFC 9110 §2.5, RFC 9112 §2.3"; headers = H, v = (1, 2))
    end
    let f = ["Host" => "example.com", "X-Obs" => "caf\xe9"], s = head("GET / HTTP/1.1", f)
        ok("basic/obs-text-in-value", s, "GET", "/", "RFC 9110 §5.5 (obs-text)"; headers = f)
    end
    let f = ["Host" => "example.com", "X-Empty" => ""], s = head("GET / HTTP/1.1", f)
        ok("basic/empty-value", s, "GET", "/", "RFC 9110 §5.5 (field-value may be empty)"; headers = f)
    end
    let s = "GET / HTTP/1.1\r\nHost: example.com\r\nX-Pad:  \t a b \t \r\n\r\n"
        ok("basic/value-ows-trimmed", s, "GET", "/", "RFC 9112 §5.1 (OWS around the value)";
           headers = ["Host" => "example.com", "X-Pad" => "a b"])
    end
    let s = "GET / HTTP/1.1\r\nHost: example.com\r\nX-Tab: a\tb\r\n\r\n"
        ok("basic/htab-inside-value", s, "GET", "/", "RFC 9110 §5.5"; headers = ["Host" => "example.com", "X-Tab" => "a\tb"])
    end
    let f = ["Host" => "example.com", "Accept" => "text/html", "accept" => "*/*"], s = head("GET / HTTP/1.1", f)
        ok("basic/repeated-field-joined", s, "GET", "/", "RFC 9110 §5.3"; headers = f)
    end
    let f = ["Host" => "example.com", "Cookie" => "a=1", "X-Between" => "x", "Cookie" => "b=2"], s = head("GET / HTTP/1.1", f)
        ok("basic/cookie-lines-joined", s, "GET", "/", "RFC 6265 §5.4"; headers = f)
    end
    let f = ["Host" => "example.com", "Set-Cookie" => "a=1", "Set-Cookie" => "b=2"], s = head("GET / HTTP/1.1", f)
        ok("basic/set-cookie-kept-apart", s, "GET", "/", "RFC 9110 §5.3 (Set-Cookie exception)"; headers = f)
    end

    # ── The request line ────────────────────────────────────────────────────────────────────────
    bad("reqline/double-space", "GET  / HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_request_line, "RFC 9112 §3 (single SP)")
    bad("reqline/space-in-target", "GET /a b HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_version, "RFC 9112 §3, §3.2")
    bad("reqline/no-version", "GET /\r\nHost: example.com\r\n\r\n", 400, :bad_request_line, "RFC 9112 §3 (HTTP/0.9 is not served)")
    bad("reqline/lowercase-version", "GET / http/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_version, "RFC 9112 §2.3 (case-sensitive)")
    bad("reqline/version-two-digit-minor", "GET / HTTP/1.10\r\nHost: example.com\r\n\r\n", 400, :bad_version, "RFC 9112 §2.3 (DIGIT \".\" DIGIT)")
    bad("reqline/version-2", "GET / HTTP/2.0\r\nHost: example.com\r\n\r\n", 505, :version_not_supported, "RFC 9110 §15.6.6")
    bad("reqline/version-09", "GET / HTTP/0.9\r\nHost: example.com\r\n\r\n", 505, :version_not_supported, "RFC 9110 §15.6.6")
    bad("reqline/version-2-no-host", "GET / HTTP/2.0\r\n\r\n", 505, :version_not_supported, "RFC 9110 §15.6.6";
        choice = "the version is refused at the request line, before the header section is judged")
    bad("reqline/bad-method-char", "GE(T / HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_method, "RFC 9110 §9.1 (method = token)")
    bad("reqline/ctl-in-target", "GET /a\x01b HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target, "RFC 9112 §3.2")
    bad("reqline/htab-in-target", "GET /a\tb HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target, "RFC 9112 §3.2")
    bad("reqline/del-in-target", "GET /a\x7fb HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target, "RFC 9112 §3.2")
    bad("reqline/utf8-in-target", "GET /caf\xc3\xa9 HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target,
        "RFC 9112 §3.2, RFC 3986 §2 (non-ASCII must be percent-encoded)";
        choice = "refused: a raw byte >= 0x80 is not in the request-target grammar, and proxies disagree on it")
    bad("reqline/target-no-scheme", "GET example.com/x HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target, "RFC 9112 §3.2")
    bad("reqline/target-ftp-scheme", "GET ftp://example.com/x HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target,
        "RFC 9112 §3.2.2 (http and https only)")
    let s = "GET http://[::1]:8080/x HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n"
        ok("reqline/absolute-form-ipv6", s, "GET", "http://[::1]:8080/x", "RFC 9112 §3.2.2, RFC 3986 §3.2.2 (IP-literal)";
           headers = ["Host" => "[::1]:8080"])
    end
    bad("reqline/absolute-form-bad-ipv6", "GET http://[::1:]:8080/x HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target,
        "RFC 3986 §3.2.2 (IPv6address)")
    bad("reqline/absolute-form-ipv6-two-elisions", "GET http://[1::2::3]/x HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target,
        "RFC 3986 §3.2.2 (one \"::\" at most)")
    bad("reqline/absolute-form-userinfo", "GET http://user:pw@example.com/x HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_target,
        "RFC 9110 §4.2.4 (a recipient SHOULD treat userinfo in an http URI as an error)";
        choice = "refused (HTTP.jl accepts it and drops the userinfo)")
    bad("reqline/empty-line-first", "\r\nGET / HTTP/1.1\r\nHost: example.com\r\n\r\n", 400, :bad_request_line,
        "RFC 9112 §2.2 (SHOULD ignore one empty line)";
        choice = "refused: HTTP.jl does, and no client this server faces sends a leading CRLF")
    bad("reqline/bare-cr-before-crlf", "GET / HTTP/1.1\r\r\nHost: example.com\r\n\r\n", 400, :bad_version, "RFC 9112 §2.2 (bare CR)")
    bad("reqline/bare-lf", "GET / HTTP/1.1\nHost: example.com\r\n\r\n", 400, :bare_lf, "RFC 9112 §2.2";
        choice = "a bare LF is not a line terminator here (RFC 9112 §2.2's MAY is declined)")
    let pre = "GET /", post = " HTTP/1.1\r\n", fill = LINE_LIMIT - sizeof(pre) - sizeof(post)
        s = pre * repeat("a", fill) * post * "Host: example.com\r\n\r\n"
        ok("limits/request-line-at-limit", s, "GET", "/" * repeat("a", fill), "RFC 9112 §3 (limit: HTTP.jl 2.16's 64 KiB, CRLF included)"; headers = H)
        s2 = pre * repeat("a", fill + 1) * post * "Host: example.com\r\n\r\n"
        bad("limits/request-line-over-limit", s2, 414, :uri_too_long, "RFC 9112 §3, RFC 9110 §15.5.15";
            choice = "414 for an over-long request line (HTTP.jl answers 431)")
        bad("limits/request-line-over-limit-unterminated", pre * repeat("a", fill + 100), 414, :uri_too_long,
            "RFC 9112 §3: refused as soon as the line passes the limit, without waiting for its end")
    end

    # ── Header field syntax ─────────────────────────────────────────────────────────────────────
    bad("header/obs-fold-sp", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: one\r\n two\r\n\r\n", 400, :obs_fold,
        "RFC 9112 §5.2"; choice = "obs-fold is refused, not replaced with SP")
    bad("header/obs-fold-htab", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: one\r\n\ttwo\r\n\r\n", 400, :obs_fold,
        "RFC 9112 §5.2"; choice = "obs-fold is refused, not replaced with SP")
    bad("header/obs-fold-with-colon", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: one\r\n X-B: two\r\n\r\n", 400, :obs_fold,
        "RFC 9112 §5.2")
    bad("header/whitespace-before-first-field", "GET / HTTP/1.1\r\n Host: example.com\r\n\r\n", 400, :obs_fold,
        "RFC 9112 §2.2 (MUST reject or ignore a line starting with whitespace after the start-line)";
        choice = "refused, not ignored")
    bad("header/space-before-colon", "GET / HTTP/1.1\r\nHost : example.com\r\n\r\n", 400, :space_before_colon, "RFC 9112 §5.1 (MUST 400)")
    bad("header/htab-before-colon", "GET / HTTP/1.1\r\nHost\t: example.com\r\n\r\n", 400, :space_before_colon, "RFC 9112 §5.1 (MUST 400)")
    bad("header/space-before-colon-framing", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length : 3\r\n\r\nabc", 400,
        :space_before_colon, "RFC 9112 §5.1: the classic smuggling vector")
    bad("header/no-colon", "GET / HTTP/1.1\r\nHost: example.com\r\nX-NoColon\r\n\r\n", 400, :bad_header_line, "RFC 9112 §5")
    bad("header/empty-name", "GET / HTTP/1.1\r\nHost: example.com\r\n: value\r\n\r\n", 400, :bad_header_name, "RFC 9110 §5.1 (field-name = token)")
    bad("header/name-with-paren", "GET / HTTP/1.1\r\nHost: example.com\r\nX(A): 1\r\n\r\n", 400, :bad_header_name, "RFC 9110 §5.1")
    bad("header/name-with-space", "GET / HTTP/1.1\r\nHost: example.com\r\nX A: 1\r\n\r\n", 400, :bad_header_name, "RFC 9110 §5.1")
    bad("header/name-non-ascii", "GET / HTTP/1.1\r\nHost: example.com\r\nX-\xc3\xa9: 1\r\n\r\n", 400, :bad_header_name, "RFC 9110 §5.1")
    bad("header/nul-in-value", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: a\0b\r\n\r\n", 400, :bad_header_value, "RFC 9110 §5.5 (NUL MUST be rejected or replaced)";
        choice = "refused, not replaced")
    bad("header/del-in-value", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: a\x7fb\r\n\r\n", 400, :bad_header_value, "RFC 9110 §5.5")
    bad("header/vtab-in-value", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: a\x0bb\r\n\r\n", 400, :bad_header_value, "RFC 9110 §5.5")
    bad("header/esc-in-value", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: a\x1bb\r\n\r\n", 400, :bad_header_value, "RFC 9110 §5.5")
    bad("header/bare-cr-in-value", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: a\rb\r\n\r\n", 400, :bare_cr,
        "RFC 9112 §2.2 (bare CR: invalid, or replaced with SP)"; choice = "invalid, not replaced (HTTP.jl replaces it with SP)")
    bad("header/bare-cr-ends-value", "GET / HTTP/1.1\r\nHost: example.com\r\nX-A: a\r\r\n\r\n", 400, :bare_cr,
        "RFC 9112 §2.2"; choice = "invalid, not replaced")
    bad("header/bare-cr-as-line-end", "GET / HTTP/1.1\r\nHost: example.com\rX-A: b\r\n\r\n", 400, :bare_cr,
        "RFC 9112 §2.2: a parser that ends lines at CR would see a second field here"; choice = "invalid, not replaced")
    bad("header/bare-lf-line-end", "GET / HTTP/1.1\r\nHost: example.com\nX-A: b\r\n\r\n", 400, :bare_lf, "RFC 9112 §2.2")
    bad("header/bare-lf-end-of-head", "GET / HTTP/1.1\r\nHost: example.com\r\n\n", 400, :bare_lf, "RFC 9112 §2.2")
    bad("header/only-lf", "GET / HTTP/1.1\nHost: example.com\n\n", 400, :bare_lf, "RFC 9112 §2.2")
    bad("header/lf-cr-end", "GET / HTTP/1.1\r\nHost: example.com\n\r\n", 400, :bare_lf, "RFC 9112 §2.2")
    let pre = "X-Long: ", fill = LINE_LIMIT - sizeof(pre) - 2
        s = "GET / HTTP/1.1\r\nHost: example.com\r\n" * pre * repeat("v", fill) * "\r\n\r\n"
        ok("limits/header-line-at-limit", s, "GET", "/", "RFC 9110 §15.5.20 (limit: 64 KiB per line, CRLF included)";
           headers = ["Host" => "example.com", "X-Long" => repeat("v", fill)])
        s2 = "GET / HTTP/1.1\r\nHost: example.com\r\n" * pre * repeat("v", fill + 1) * "\r\n\r\n"
        bad("limits/header-line-over-limit", s2, 431, :header_line_too_long, "RFC 9110 §15.5.20, RFC 6585 §5")
    end
    let block = header_block(HEADER_LIMIT), s = "GET / HTTP/1.1\r\n" * block
        fields = Pair{String,String}[]
        for line in split(block, "\r\n"; keepempty = false)
            k, v = split(line, ": "; limit = 2)
            push!(fields, String(k) => String(v))
        end
        ok("limits/header-section-at-limit", s, "GET", "/", "RFC 6585 §5 (limit: 1 MiB of header lines, empty line included)";
           headers = fields)
        bad("limits/header-section-over-limit", "GET / HTTP/1.1\r\n" * header_block(HEADER_LIMIT + 1), 431, :headers_too_large,
            "RFC 6585 §5")
    end
    # The header count (#1021 step 2): 100 lines, `Host` included, Apache's `LimitRequestFields`.
    let fields = vcat(["Host" => "example.com"], ["X-N$(lpad(i, 3, '0'))" => "v" for i in 1:99])
        ok("limits/header-count-at-limit", head("GET / HTTP/1.1", fields), "GET", "/",
           "RFC 6585 §5 (limit: 100 header lines, decided on #1021)"; headers = fields)
        bad("limits/header-count-over-limit", head("GET / HTTP/1.1", vcat(fields, ["X-N100" => "v"])), 431,
            :too_many_headers, "RFC 6585 §5"; choice = "100 lines, decided on #1021 (HTTP.jl has no cap)")
    end

    # ── Content-Length ──────────────────────────────────────────────────────────────────────────
    cl(v; body = "abc") = "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: $v\r\n\r\n" * body
    bad("cl/duplicate-equal", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 3\r\nContent-Length: 3\r\n\r\nabc", 400,
        :duplicate_content_length, "RFC 9110 §8.6 (MAY accept identical values, or reject)";
        choice = "refused: two framing lines are refused even when they agree (HTTP.jl accepts them)")
    bad("cl/duplicate-different", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\nabcd", 400,
        :duplicate_content_length, "RFC 9112 §6.3 (5)")
    bad("cl/list-equal", cl("3, 3"), 400, :bad_content_length, "RFC 9112 §6.3 (5) (a list MAY be accepted when equal)";
        choice = "refused, as duplicate lines are")
    bad("cl/list-different", cl("3, 4"), 400, :bad_content_length, "RFC 9112 §6.3 (5)")
    bad("cl/plus-sign", cl("+3"), 400, :bad_content_length, "RFC 9110 §8.6 (1*DIGIT)")
    bad("cl/minus-sign", cl("-1"), 400, :bad_content_length, "RFC 9110 §8.6 (1*DIGIT)")
    bad("cl/inner-space", cl("1 2"), 400, :bad_content_length, "RFC 9110 §8.6 (1*DIGIT)")
    bad("cl/hex", cl("0x3"), 400, :bad_content_length, "RFC 9110 §8.6 (1*DIGIT)")
    bad("cl/empty", cl(""), 400, :bad_content_length, "RFC 9110 §8.6 (1*DIGIT)")
    bad("cl/decimal-point", cl("3.0"), 400, :bad_content_length, "RFC 9110 §8.6 (1*DIGIT)")
    bad("cl/overflow", cl("99999999999999999999"), 400, :bad_content_length, "RFC 9110 §8.6 (overflow MUST be treated as invalid)")
    bad("cl/int64-max-plus-one", cl("9223372036854775808"), 400, :bad_content_length, "RFC 9110 §8.6")
    let s = "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length:  3 \t\r\n\r\nabc"
        ok("cl/surrounding-ows", s, "POST", "/", "RFC 9112 §5.1 (OWS is not part of the value)";
           headers = ["Host" => "example.com", "Content-Length" => "3"], framing = :length, cl = 3, body = "abc")
    end
    let s = cl("003")
        ok("cl/leading-zeros", s, "POST", "/", "RFC 9110 §8.6 (1*DIGIT)";
           headers = ["Host" => "example.com", "Content-Length" => "003"], framing = :length, cl = 3, body = "abc")
    end
    let s = cl("0"; body = "")
        ok("cl/zero", s, "POST", "/", "RFC 9112 §6.2"; headers = ["Host" => "example.com", "Content-Length" => "0"], framing = :length, cl = 0)
    end
    let s = "GET / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 3\r\n\r\nabc"
        ok("cl/get-with-body", s, "GET", "/", "RFC 9110 §9.3.1 (a GET body has no defined semantics, but is framed)";
           headers = ["Host" => "example.com", "Content-Length" => "3"], framing = :length, cl = 3, body = "abc")
    end
    push!(C, Case("cl/body-short", cl("10"), incomplete(), "RFC 9112 §6.2 (the body is still arriving)"))
    push!(C, Case("cl/int64-max-no-body", cl("9223372036854775807"; body = ""), incomplete(),
                  "RFC 9110 §8.6 (a valid length; the body cap is the server's, not the parser's)"))

    # ── Transfer-Encoding ───────────────────────────────────────────────────────────────────────
    te(v; body = "3\r\nabc\r\n0\r\n\r\n", ver = "1.1") =
        "POST / HTTP/$ver\r\nHost: example.com\r\nTransfer-Encoding: $v\r\n\r\n" * body
    let s = te("chunked")
        ok("te/chunked", s, "POST", "/", "RFC 9112 §7.1";
           headers = ["Host" => "example.com", "Transfer-Encoding" => "chunked"], framing = :chunked, body = "abc")
    end
    let s = te("Chunked")
        ok("te/chunked-case-insensitive", s, "POST", "/", "RFC 9112 §7 (coding names are case-insensitive)";
           headers = ["Host" => "example.com", "Transfer-Encoding" => "chunked"], framing = :chunked, body = "abc")
    end
    let s = te("chunked\t ")
        ok("te/chunked-trailing-ows", s, "POST", "/", "RFC 9112 §5.1";
           headers = ["Host" => "example.com", "Transfer-Encoding" => "chunked"], framing = :chunked, body = "abc")
    end
    bad("te/cl-then-te", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        400, :te_and_cl, "RFC 9112 §6.1, §6.3 (3) (MAY reject; ought to be handled as an error)"; choice = "refused, never resolved")
    bad("te/te-then-cl", "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        400, :te_and_cl, "RFC 9112 §6.1, §6.3 (3)"; choice = "refused, never resolved")
    bad("te/invalid-cl-with-te", "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\nContent-Length: x\r\n\r\n0\r\n\r\n",
        400, :te_and_cl, "RFC 9112 §6.3 (3)")
    bad("te/http10", te("chunked"; ver = "1.0"), 400, :te_http10, "RFC 9112 §6.1 (MUST treat the framing as faulty)")
    bad("te/http10-with-cl", "POST / HTTP/1.0\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\nabc", 400, :te_http10,
        "RFC 9112 §6.1 (faulty even with Content-Length)")
    bad("te/chunked-then-identity", te("chunked, identity"), 400, :te_unsupported, "RFC 9112 §6.3 (4) (chunked not final: MUST 400)")
    bad("te/chunked-twice", te("chunked, chunked"), 400, :te_unsupported, "RFC 9112 §6.1 (MUST NOT apply chunked twice), §6.3 (4)")
    bad("te/identity", te("identity"), 400, :te_unsupported, "RFC 9112 §6.3 (4) (no final chunked)")
    bad("te/gzip-alone", te("gzip"), 400, :te_unsupported, "RFC 9112 §6.3 (4) (no final chunked: the length is unknowable)")
    bad("te/unknown-alone", te("pigeons"), 400, :te_unsupported, "RFC 9112 §6.3 (4)")
    bad("te/gzip-then-chunked", te("gzip, chunked"), 501, :te_unsupported,
        "RFC 9112 §6.1 (an unimplemented coding: SHOULD 501)"; choice = "501, framed correctly but not decodable here (HTTP.jl answers 400)")
    bad("te/unknown-then-chunked", te("pigeons, chunked"), 501, :te_unsupported, "RFC 9112 §6.1 (SHOULD 501)";
        choice = "501 (HTTP.jl answers 400)")
    bad("te/empty", te(""), 400, :te_unsupported, "RFC 9112 §6.3 (4)")
    bad("te/chunkedchunked", te("chunkedchunked"), 400, :te_unsupported, "RFC 9112 §6.3 (4)")
    bad("te/chunked-with-parameter", te("chunked;q=1"), 400, :te_unsupported, "RFC 9112 §7 (chunked takes no parameters)")
    bad("te/two-lines", "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        400, :te_unsupported, "RFC 9112 §6.1, §6.3 (4)"; choice = "two Transfer-Encoding lines are refused, whatever they hold")
    bad("te/gzip-line-then-chunked-line", "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        400, :te_unsupported, "RFC 9112 §6.1"; choice = "two Transfer-Encoding lines are refused, whatever they hold")

    # ── Chunked bodies ──────────────────────────────────────────────────────────────────────────
    ch(body) = "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n" * body
    TEF = ["Host" => "example.com", "Transfer-Encoding" => "chunked"]
    okc(id, b, rfc; body, trailers = Pair{String,String}[], choice = "") =
        ok(id, ch(b), "POST", "/", rfc; headers = TEF, framing = :chunked, body, trailers, choice)
    okc("chunk/two-chunks", "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n", "RFC 9112 §7.1"; body = "abcde")
    okc("chunk/hex-size", "A\r\n0123456789\r\n0\r\n\r\n", "RFC 9112 §7.1 (HEXDIG)"; body = "0123456789")
    okc("chunk/lowercase-hex", "a\r\n0123456789\r\n0\r\n\r\n", "RFC 9112 §7.1 (HEXDIG is case-insensitive)"; body = "0123456789")
    okc("chunk/leading-zeros", "0003\r\nabc\r\n000\r\n\r\n", "RFC 9112 §7.1 (1*HEXDIG)"; body = "abc")
    okc("chunk/extension-name", "3;name\r\nabc\r\n0\r\n\r\n", "RFC 9112 §7.1.1 (MUST ignore unrecognized extensions)"; body = "abc")
    okc("chunk/extension-token-value", "3;name=value\r\nabc\r\n0;last=1\r\n\r\n", "RFC 9112 §7.1.1"; body = "abc")
    okc("chunk/extension-quoted-value", "3;name=\"a b;c\"\r\nabc\r\n0\r\n\r\n", "RFC 9112 §7.1.1 (quoted-string)"; body = "abc")
    okc("chunk/extensions-several", "3;a=1;b;c=\"x\"\r\nabc\r\n0\r\n\r\n", "RFC 9112 §7.1.1"; body = "abc")
    bad("chunk/extension-empty-name", ch("3;=x\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_ext, "RFC 9112 §7.1.1 (chunk-ext-name = token)";
        choice = "the extension grammar is enforced (HTTP.jl rejects only control bytes in it)")
    bad("chunk/extension-space-inside", ch("3;a b\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_ext, "RFC 9112 §7.1.1";
        choice = "the extension grammar is enforced")
    bad("chunk/extension-unterminated-quote", ch("3;a=\"x\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_ext, "RFC 9112 §7.1.1 (quoted-string)";
        choice = "the extension grammar is enforced")
    bad("chunk/extension-ctl", ch("3;a=\x01\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_ext, "RFC 9112 §7.1.1")
    bad("chunk/extension-bare-cr", ch("3;a\rb\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_ext, "RFC 9112 §2.2, §7.1.1")
    bad("chunk/size-overflow", ch("8000000000000000\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size,
        "RFC 9112 §7.1 (MUST anticipate overflow)")
    bad("chunk/size-many-digits-overflow", ch("10000000000000000\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size, "RFC 9112 §7.1")
    bad("chunk/size-leading-space", ch(" 3\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size, "RFC 9112 §7.1 (1*HEXDIG)")
    bad("chunk/size-trailing-space", ch("3 \r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size, "RFC 9112 §7.1")
    bad("chunk/size-space-before-extension", ch("3 ;a=b\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size,
        "RFC 9112 §7.1.1 (BWS before ';')"; choice = "refused: no whitespace after the size, as HTTP.jl and strict llhttp do")
    bad("chunk/size-0x-prefix", ch("0x3\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size, "RFC 9112 §7.1")
    bad("chunk/size-plus-sign", ch("+3\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size, "RFC 9112 §7.1")
    bad("chunk/size-empty", ch("\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size, "RFC 9112 §7.1")
    bad("chunk/size-bare-cr", ch("3\r\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_size, "RFC 9112 §2.2, §7.1")
    bad("chunk/size-bare-lf", ch("3\nabc\r\n0\r\n\r\n"), 400, :bare_lf, "RFC 9112 §2.2")
    bad("chunk/data-missing-crlf", ch("3\r\nabcX\r\n0\r\n\r\n"), 400, :bad_chunk_crlf, "RFC 9112 §7.1 (chunk-data CRLF)")
    bad("chunk/data-bare-lf", ch("3\r\nabc\n0\r\n\r\n"), 400, :bad_chunk_crlf, "RFC 9112 §7.1")
    bad("chunk/data-longer-than-size", ch("2\r\nabc\r\n0\r\n\r\n"), 400, :bad_chunk_crlf, "RFC 9112 §7.1")
    bad("chunk/last-chunk-bare-lf", ch("3\r\nabc\r\n0\n\r\n"), 400, :bare_lf, "RFC 9112 §2.2")
    bad("chunk/final-crlf-bare-lf", ch("3\r\nabc\r\n0\r\n\n"), 400, :bare_lf, "RFC 9112 §2.2")
    push!(C, Case("chunk/truncated-data", ch("5\r\nab"), incomplete(), "RFC 9112 §7.1"))
    push!(C, Case("chunk/missing-last-chunk", ch("3\r\nabc\r\n"), incomplete(), "RFC 9112 §7.1"))
    push!(C, Case("chunk/missing-final-crlf", ch("3\r\nabc\r\n0\r\n"), incomplete(), "RFC 9112 §7.1"))
    let pre = "3;x=", fill = LINE_LIMIT - sizeof(pre) - 2
        okc("limits/chunk-line-at-limit", pre * repeat("a", fill) * "\r\nabc\r\n0\r\n\r\n", "RFC 9112 §7.1 (64 KiB per chunk line)"; body = "abc")
        bad("limits/chunk-line-over-limit", ch(pre * repeat("a", fill + 1) * "\r\nabc\r\n0\r\n\r\n"), 431, :header_line_too_long,
            "RFC 9112 §7.1 (a recipient MAY limit chunk extensions)")
    end

    # ── Trailers ────────────────────────────────────────────────────────────────────────────────
    okc("trailer/one", "3\r\nabc\r\n0\r\nX-Checksum: 1\r\n\r\n", "RFC 9112 §7.1.2"; body = "abc", trailers = ["X-Checksum" => "1"])
    okc("trailer/two-joined", "3\r\nabc\r\n0\r\nX-T: 1\r\nX-T: 2\r\n\r\n", "RFC 9112 §7.1.2, RFC 9110 §5.3"; body = "abc",
        trailers = ["X-T" => "1", "X-T" => "2"])
    for (name, label) in (("Content-Length", "content-length"), ("Transfer-Encoding", "transfer-encoding"),
                          ("Host", "host"), ("If-Match", "if-match"), ("content-length", "content-length-lowercase"),
                          ("Authorization", "authorization"), ("Trailer", "trailer"))
        bad("trailer/forbidden-$label", ch("3\r\nabc\r\n0\r\n$name: 5\r\n\r\n"), 400, :forbidden_trailer,
            "RFC 9110 §6.5.1, §6.5.2 (framing, routing and authentication fields)";
            choice = "a forbidden trailer refuses the request, it is not silently dropped")
    end
    bad("trailer/no-colon", ch("3\r\nabc\r\n0\r\nX-NoColon\r\n\r\n"), 400, :bad_header_line, "RFC 9112 §7.1.2")
    bad("trailer/obs-fold", ch("3\r\nabc\r\n0\r\nX-T: 1\r\n 2\r\n\r\n"), 400, :obs_fold, "RFC 9112 §5.2")
    bad("trailer/bare-lf", ch("3\r\nabc\r\n0\r\nX-T: 1\n\r\n"), 400, :bare_lf, "RFC 9112 §2.2")
    bad("trailer/space-before-colon", ch("3\r\nabc\r\n0\r\nX-T : 1\r\n\r\n"), 400, :space_before_colon, "RFC 9112 §5.1")
    bad("trailer/nul-in-value", ch("3\r\nabc\r\n0\r\nX-T: a\0\r\n\r\n"), 400, :bad_header_value, "RFC 9110 §5.5")
    push!(C, Case("trailer/unterminated", ch("3\r\nabc\r\n0\r\nX-T: 1\r\n"), incomplete(), "RFC 9112 §7.1.2"))

    # ── Host ────────────────────────────────────────────────────────────────────────────────────
    bad("host/missing", "GET / HTTP/1.1\r\n\r\n", 400, :missing_host, "RFC 9112 §3.2 (MUST 400)")
    bad("host/missing-connect", "CONNECT example.com:443 HTTP/1.1\r\n\r\n", 400, :missing_host, "RFC 9112 §3.2 (MUST 400, no exception for CONNECT)";
        choice = "refused (HTTP.jl exempts CONNECT)")
    bad("host/duplicate-different", "GET / HTTP/1.1\r\nHost: a.example\r\nHost: b.example\r\n\r\n", 400, :duplicate_host, "RFC 9112 §3.2 (MUST 400)")
    bad("host/duplicate-same", "GET / HTTP/1.1\r\nHost: example.com\r\nHost: example.com\r\n\r\n", 400, :duplicate_host, "RFC 9112 §3.2 (MUST 400)")
    bad("host/space-inside", "GET / HTTP/1.1\r\nHost: a b\r\n\r\n", 400, :bad_host, "RFC 9112 §3.2 (MUST 400 an invalid Host)")
    bad("host/slash", "GET / HTTP/1.1\r\nHost: a/b\r\n\r\n", 400, :bad_host, "RFC 9112 §3.2, RFC 3986 §3.2.2")
    bad("host/userinfo", "GET / HTTP/1.1\r\nHost: user@example.com\r\n\r\n", 400, :bad_host, "RFC 9110 §7.2 (no userinfo in Host)")
    bad("host/list", "GET / HTTP/1.1\r\nHost: a.example, b.example\r\n\r\n", 400, :bad_host, "RFC 9112 §3.2")
    let s = "GET / HTTP/1.1\r\nHost:\r\n\r\n"
        ok("host/empty", s, "GET", "/", "RFC 9112 §3.2 (empty when the target has no authority)"; headers = ["Host" => ""])
    end
    let s = "GET / HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n"
        ok("host/ipv6-literal", s, "GET", "/", "RFC 3986 §3.2.2"; headers = ["Host" => "[::1]:8080"])
    end
    bad("host/absolute-form-disagrees", "GET http://a.example/x HTTP/1.1\r\nHost: b.example\r\n\r\n", 400, :host_target_mismatch,
        "RFC 9112 §3.2.2 (MUST ignore Host and use the target)";
        choice = "refused: the two authorities disagreeing is refused, not resolved (HTTP.jl keeps the Host value)")
    let s = "GET http://example.com/x HTTP/1.0\r\n\r\n"
        ok("host/absolute-form-http10-no-host", s, "GET", "http://example.com/x", "RFC 9112 §3.2.2"; v = (1, 0))
    end

    # ── Expect ──────────────────────────────────────────────────────────────────────────────────
    let f = ["Host" => "example.com", "Content-Length" => "3", "Expect" => "100-continue"], s = head("POST / HTTP/1.1", f) * "abc"
        ok("expect/100-continue", s, "POST", "/", "RFC 9110 §10.1.1"; headers = f, framing = :length, cl = 3, body = "abc")
    end
    let f = ["Host" => "example.com", "Content-Length" => "3", "Expect" => "100-Continue"], s = head("POST / HTTP/1.1", f) * "abc"
        ok("expect/100-continue-case", s, "POST", "/", "RFC 9110 §10.1.1 (case-insensitive)"; headers = f, framing = :length, cl = 3, body = "abc")
    end
    let f = ["Content-Length" => "3", "Expect" => "100-continue"], s = head("POST / HTTP/1.0", f) * "abc"
        ok("expect/100-continue-http10", s, "POST", "/", "RFC 9110 §10.1.1 (MUST ignore it from HTTP/1.0)";
           headers = f, framing = :length, cl = 3, body = "abc", v = (1, 0))
    end
    bad("expect/unknown", head("POST / HTTP/1.1", ["Host" => "example.com", "Content-Length" => "3", "Expect" => "something"]) * "abc",
        417, :expectation_failed, "RFC 9110 §10.1.1 (MAY 417)"; choice = "417, as HTTP.jl's server answers")
    bad("expect/empty", head("POST / HTTP/1.1", ["Host" => "example.com", "Content-Length" => "3", "Expect" => ""]) * "abc",
        417, :expectation_failed, "RFC 9110 §10.1.1"; choice = "417, as HTTP.jl's server answers")
    bad("expect/100-continue-and-other", head("GET / HTTP/1.1", ["Host" => "example.com", "Expect" => "100-continue, other"]),
        417, :expectation_failed, "RFC 9110 §10.1.1")

    # ── Keep-alive ──────────────────────────────────────────────────────────────────────────────
    let f = ["Host" => "example.com", "Connection" => "close"], s = head("GET / HTTP/1.1", f)
        ok("keepalive/11-close", s, "GET", "/", "RFC 9112 §9.6"; headers = f)
    end
    let f = ["Host" => "example.com", "Connection" => "Upgrade, Close"], s = head("GET / HTTP/1.1", f)
        ok("keepalive/11-close-in-list", s, "GET", "/", "RFC 9112 §9.6, RFC 9110 §7.6.1 (case-insensitive tokens)"; headers = f)
    end
    let f = ["Connection" => "keep-alive"], s = head("GET / HTTP/1.0", f)
        ok("keepalive/10-keep-alive", s, "GET", "/", "RFC 9112 §9.3, Appendix C.2.2"; headers = f, v = (1, 0))
    end
    let f = ["Host" => "example.com", "Connection" => "keep-alive"], s = head("GET / HTTP/1.1", f)
        ok("keepalive/11-explicit-keep-alive", s, "GET", "/", "RFC 9112 §9.3"; headers = f)
    end

    # ── Pipelining: several requests in one buffer ──────────────────────────────────────────────
    let a = get_("/a"), b = get_("/b")
        push!(C, Case("pipeline/two-gets", a * b,
                      accepted(req("GET", "/a"; headers = H, consumed = sizeof(a)), req("GET", "/b"; headers = H, consumed = sizeof(a * b))),
                      "RFC 9112 §9.3.2"))
    end
    let a = get_("/a"), b = "GET /b HTTP/1.1\r\nHo"
        push!(C, Case("pipeline/second-partial", a * b, incomplete(req("GET", "/a"; headers = H, consumed = sizeof(a))), "RFC 9112 §9.3.2"))
    end
    let a = head("GET /a HTTP/1.1", ["Host" => "example.com", "Connection" => "close"]), b = get_("/b")
        push!(C, Case("pipeline/close-then-more", a * b,
                      accepted(req("GET", "/a"; headers = ["Host" => "example.com", "Connection" => "close"], consumed = sizeof(a));
                               tail = Closed(sizeof(b))),
                      "RFC 9112 §9.6 (MUST NOT process further requests)"))
    end
    let a = "GET /a HTTP/1.0\r\n\r\n", b = get_("/b")
        push!(C, Case("pipeline/http10-then-more", a * b,
                      accepted(req("GET", "/a"; v = (1, 0), consumed = sizeof(a)); tail = Closed(sizeof(b))), "RFC 9112 §9.3"))
    end
    let a = ch("3\r\nabc\r\n0\r\n\r\n"), b = get_("/b")
        push!(C, Case("pipeline/chunked-then-get", a * b,
                      accepted(req("POST", "/"; headers = TEF, framing = :chunked, body = "abc", consumed = sizeof(a)),
                               req("GET", "/b"; headers = H, consumed = sizeof(a * b))),
                      "RFC 9112 §7.1, §9.3.2"))
    end
    let a = cl("3"), b = get_("/b")
        push!(C, Case("pipeline/content-length-then-get", a * b,
                      accepted(req("POST", "/"; headers = ["Host" => "example.com", "Content-Length" => "3"], framing = :length, cl = 3,
                                   body = "abc", consumed = sizeof(a)),
                               req("GET", "/b"; headers = H, consumed = sizeof(a * b))),
                      "RFC 9112 §6.2, §9.3.2"))
    end
    let smuggled = get_("/admin"), lenhead = "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: $(sizeof(smuggled))\r\n\r\n"
        push!(C, Case("pipeline/content-length-swallows-next-head", lenhead * smuggled,
                      accepted(req("POST", "/"; headers = ["Host" => "example.com", "Content-Length" => string(sizeof(smuggled))],
                                   framing = :length, cl = sizeof(smuggled), body = smuggled, consumed = sizeof(lenhead * smuggled))),
                      "RFC 9112 §6.2 (the body is the declared length, whatever it looks like)"))
    end
    let a = get_("/a"), b = "GET /b HTTP/1.1\r\nHost : example.com\r\n\r\n"
        push!(C, Case("pipeline/second-malformed", a * b,
                      refused(400, :space_before_colon; after = [req("GET", "/a"; headers = H, consumed = sizeof(a))]), "RFC 9112 §5.1"))
    end
    smug = get_("/admin")
    bad("pipeline/smuggle-cl-te", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 6\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" * smug,
        400, :te_and_cl, "RFC 9112 §6.1, §6.3 (3): CL.TE desync")
    bad("pipeline/smuggle-te-cl", "POST / HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n2a\r\n" * smug * "\r\n0\r\n\r\n",
        400, :te_and_cl, "RFC 9112 §6.1, §6.3 (3): TE.CL desync")
    bad("pipeline/smuggle-duplicate-cl", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\nContent-Length: $(sizeof(smug))\r\n\r\n" * smug,
        400, :duplicate_content_length, "RFC 9112 §6.3 (5): CL.CL desync")
    bad("pipeline/smuggle-te-obfuscated", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 4\r\nTransfer-Encoding: xchunked\r\n\r\n0\r\n\r\n" * smug,
        400, :te_unsupported, "RFC 9112 §6.3 (4): a coding one parser ignores and another reads")
    bad("pipeline/smuggle-te-space-colon", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 4\r\nTransfer-Encoding : chunked\r\n\r\n0\r\n\r\n" * smug,
        400, :space_before_colon, "RFC 9112 §5.1: TE hidden from a parser that drops the malformed line")
    bad("pipeline/smuggle-te-http10", "POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" * smug,
        400, :te_http10, "RFC 9112 §6.1: leftover chunked bytes on a kept-alive 1.0 connection")
    bad("pipeline/smuggle-te-obs-fold", "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 4\r\nX-A: b\r\n Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n" * smug,
        400, :obs_fold, "RFC 9112 §5.2: TE hidden in a folded line")
    bad("pipeline/smuggle-bare-cr-header", "POST / HTTP/1.1\r\nHost: example.com\r\nX-A: b\rTransfer-Encoding: chunked\r\nContent-Length: 4\r\n\r\n0\r\n\r\n" * smug,
        400, :bare_cr, "RFC 9112 §2.2: a CR-terminating parser sees a TE line here"; choice = "invalid, not replaced")

    return C
end

const CORPUS_SMUGGLING = build_corpus_smuggling()
