# Where HTTP.jl 2.16 answers a conformance case differently from the expected verdict (#1021 step 0).
#
# case id => what HTTP.jl does, and why the expected answer is right. The corpus test asserts that
# every case NOT listed here gets HTTP.jl's verdict equal to the expected one, and that every case
# listed here still differs: a new divergence fails the suite, and so does a listed one that stops
# diverging. This is the Security watch's tripwire (#964): an HTTP.jl bump that changes a verdict
# shows up here, to be classified (the bump fixed HTTP.jl, or broke it).

const HTTPJL_DIVERGES = Dict{String,String}(
    # ── corpus 1 (corpus_smuggling.jl) ──
    "reqline/version-2-no-host" =>
        "HTTP.jl judges the whole head before the version, so it answers 400 (missing Host); the version is refused at the request line, 505",
    "reqline/utf8-in-target" =>
        "HTTP.jl accepts a raw byte >= 0x80 in an origin-form target; the request-target grammar has no such byte (RFC 9112 §3.2, RFC 3986 §2)",
    "reqline/absolute-form-userinfo" =>
        "HTTP.jl accepts userinfo in an absolute-form target; a recipient SHOULD treat it as an error (RFC 9110 §4.2.4)",
    "limits/request-line-over-limit" =>
        "HTTP.jl answers 431 for every over-long line; an over-long request line is a 414 (RFC 9110 §15.5.15)",
    "limits/header-count-over-limit" =>
        "HTTP.jl has no cap on the header count, so it accepts 101 lines; Nitro caps them at 100 (431), decided on #1021",
    "limits/request-line-over-limit-unterminated" =>
        "HTTP.jl answers 431 for every over-long line; an over-long request line is a 414 (RFC 9110 §15.5.15)",
    "header/bare-cr-in-value" =>
        "HTTP.jl replaces a bare CR in a value with SP and accepts; the strict policy takes RFC 9112 §2.2's other option, invalid",
    "header/bare-cr-ends-value" =>
        "HTTP.jl replaces a bare CR in a value with SP and accepts; the strict policy takes RFC 9112 §2.2's other option, invalid",
    "header/bare-cr-as-line-end" =>
        "HTTP.jl folds the CR to SP, so the Host value holds a space and it answers 400 bad Host; the refusal is for the bare CR itself",
    "cl/duplicate-equal" =>
        "HTTP.jl accepts two equal Content-Length lines and keeps one; the strict policy refuses a repeated framing field (RFC 9110 §8.6 allows either)",
    "te/gzip-then-chunked" =>
        "HTTP.jl answers 400 for any coding but chunked; a correctly framed body in an unimplemented coding is a 501 (RFC 9112 §6.1)",
    "te/unknown-then-chunked" =>
        "HTTP.jl answers 400 for any coding but chunked; a correctly framed body in an unimplemented coding is a 501 (RFC 9112 §6.1)",
    "chunk/extension-empty-name" =>
        "HTTP.jl rejects only control bytes in a chunk extension; `;=x` is not chunk-ext (RFC 9112 §7.1.1)",
    "chunk/extension-space-inside" =>
        "HTTP.jl rejects only control bytes in a chunk extension; `;a b` is not chunk-ext (RFC 9112 §7.1.1)",
    "chunk/extension-unterminated-quote" =>
        "HTTP.jl rejects only control bytes in a chunk extension; an unterminated quoted-string is not chunk-ext (RFC 9112 §7.1.1)",
    "host/missing-connect" =>
        "HTTP.jl exempts CONNECT from the Host requirement; RFC 9112 §3.2 makes it a MUST 400 for every HTTP/1.1 request",
    "host/absolute-form-disagrees" =>
        "HTTP.jl keeps the Host value and never compares it with the target; two authorities that disagree are refused, not resolved (RFC 9112 §3.2.2)",
    "pipeline/smuggle-bare-cr-header" =>
        "HTTP.jl folds the CR to SP and frames by Content-Length, then refuses the leftover bytes as the next request; the bare CR is refused at once",
    # ── corpus 2 (corpus_llhttp.jl) ──
    "invalid//empty-headers-separated-by-cr" =>
        "HTTP.jl folds the CR in `x:\\rTransfer-Encoding: chunked` to SP and accepts; a bare CR is invalid (RFC 9112 §2.2), as llhttp says too",
    "transfer-encoding/chunked/no-extension-after-semicolon" =>
        "HTTP.jl accepts `2;` with nothing after the semicolon; chunk-ext needs a name (RFC 9112 §7.1.1), as llhttp says too",
    "transfer-encoding/chunked/unbalanced-chunk-extensions-quoting" =>
        "HTTP.jl accepts an unterminated quoted-string in a chunk extension, then waits for more; llhttp and RFC 9112 §7.1.1 refuse it",
    "transfer-encoding/post-with-chunked-as-last-transfer-encoding" =>
        "HTTP.jl answers 400 for `deflate, chunked`; a correctly framed body in an unimplemented coding is a 501 (RFC 9112 §6.1)",
    "uri/host-port-and-basic-auth" =>
        "HTTP.jl accepts userinfo in an absolute-form target; a recipient SHOULD treat it as an error (RFC 9110 §4.2.4)",
    "uri/disallow-utf-8-in-uri-path-in-strict-mode" =>
        "HTTP.jl accepts raw UTF-8 in the target; the request-target grammar has no byte >= 0x80 (RFC 9112 §3.2), as strict llhttp says too",
)
