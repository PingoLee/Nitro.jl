# Where Nitro's parser answers a generated input differently from HTTP.jl 2.16 (#1021 step 1).
#
# Each entry is (description, predicate, why Nitro is right, the HTTPJL_DIVERGES cases it rests
# on). A predicate takes the input and both `Outcome`s and says whether the difference is that one:
# every one of them requires that Nitro accepted the same requests HTTP.jl did up to the request it
# refused, and that the input holds the byte pattern Nitro's refusal names. A generated input whose
# difference no entry classifies fails the differential test. Every entry must classify each corpus
# case it names, and every case in HTTPJL_DIVERGES must be named by an entry: that is how an entry
# too rare for the suite's seeds still shows it is live.

# The bytes from the request Nitro refused to the end of the input.
function _refused_rest(bytes::Vector{UInt8}, n::Outcome)
    start = isempty(n.msgs) ? 1 : last(n.msgs).consumed + 1
    return bytes[start:end]
end

_same_prefix(n::Outcome, h::Outcome) = length(n.msgs) <= length(h.msgs) && n.msgs == h.msgs[1:length(n.msgs)]

_nitro_refused(n::Outcome, h::Outcome, reason::Symbol) =
    n.tail isa Refused && n.tail.reason === reason && _same_prefix(n, h) && n != h

"The request line of `rest`: its bytes up to the first LF."
_request_line(rest::Vector{UInt8}) = (lf = findfirst(==(0x0a), rest); lf === nothing ? rest : rest[1:lf])

function _has_bare_cr(rest::Vector{UInt8})
    for i in eachindex(rest)
        rest[i] == 0x0d && (i == length(rest) || rest[i + 1] != 0x0a) && return true
    end
    return false
end

# Two Content-Length lines in the refused request's head with the same value.
function _equal_cl_lines(rest::Vector{UInt8})
    e = findfirst(codeunits("\r\n\r\n"), rest)
    head = String(rest[1:(e === nothing ? length(rest) : last(e))])
    vals = [strip(m[1], [' ', '\t']) for m in eachmatch(r"\r\n[Cc][Oo][Nn][Tt][Ee][Nn][Tt]-[Ll][Ee][Nn][Gg][Tt][Hh]:([^\r\n]*)", head)]
    return length(vals) >= 2 && allequal(vals)
end

const NITRO_DIFFERS = Tuple{String,Function,String,Vector{String}}[
    ("a version other than 1.x, refused at the request line (505) before HTTP.jl judges the rest of the head",
     (b, n, h) -> _nitro_refused(n, h, :version_not_supported) &&
                  occursin(r"^[!-~]+ [^ ]+ HTTP/[02-9]\.[0-9]\r\n", String(_request_line(_refused_rest(b, n)))),
     "Nitro right: the version answers the request on its own (RFC 9110 §15.6.6); nothing after the request line can make it servable",
     ["reqline/version-2-no-host"]),
    ("a correctly framed body in a coding this server does not implement: 501, not HTTP.jl's 400",
     (b, n, h) -> n.msgs == h.msgs && n.tail == Refused(501, :te_unsupported) && h.tail isa Refused &&
                  h.tail.status == 400 && h.tail.reason === :te_unsupported,
     "Nitro right: RFC 9112 §6.1, a server SHOULD answer 501 to a transfer coding it does not understand",
     ["te/gzip-then-chunked", "te/unknown-then-chunked", "transfer-encoding/post-with-chunked-as-last-transfer-encoding"]),
    ("a bare CR in a field value, refused where HTTP.jl reads it as SP",
     (b, n, h) -> _nitro_refused(n, h, :bare_cr) && _has_bare_cr(_refused_rest(b, n)),
     "Nitro right: RFC 9112 §2.2 lets a recipient treat a bare CR as invalid; the strict policy does, so no parser that ends lines at CR can read another field there",
     ["header/bare-cr-in-value", "header/bare-cr-ends-value", "header/bare-cr-as-line-end", "pipeline/smuggle-bare-cr-header",
      "invalid//empty-headers-separated-by-cr"]),
    ("a byte >= 0x80 in the request target, refused where HTTP.jl accepts it",
     (b, n, h) -> _nitro_refused(n, h, :bad_target) && any(>=(0x80), _request_line(_refused_rest(b, n))),
     "Nitro right: the request-target grammar has no such byte (RFC 9112 §3.2, RFC 3986 §2)",
     ["reqline/utf8-in-target", "uri/disallow-utf-8-in-uri-path-in-strict-mode"]),
    ("two equal Content-Length lines, refused where HTTP.jl keeps one",
     (b, n, h) -> _nitro_refused(n, h, :duplicate_content_length) && _equal_cl_lines(_refused_rest(b, n)),
     "Nitro right by the strict policy: a repeated framing field is refused even when it agrees (RFC 9110 §8.6 allows either)",
     ["cl/duplicate-equal"]),
    ("an absolute-form target whose authority disagrees with Host, refused where HTTP.jl keeps the Host value",
     (b, n, h) -> _nitro_refused(n, h, :host_target_mismatch) && occursin("://", String(_request_line(_refused_rest(b, n)))),
     "Nitro right by the strict policy: two authorities that disagree are refused, not resolved (RFC 9112 §3.2.2 says to use the target's)",
     ["host/absolute-form-disagrees"]),
    ("a chunk extension outside RFC 9112's grammar, refused where HTTP.jl rejects only control bytes",
     (b, n, h) -> _nitro_refused(n, h, :bad_chunk_ext) && UInt8(';') in _refused_rest(b, n),
     "Nitro right: chunk-ext is `*( BWS \";\" BWS name [ BWS \"=\" BWS ( token / quoted-string ) ] )` (RFC 9112 §7.1.1)",
     ["chunk/extension-empty-name", "chunk/extension-space-inside", "chunk/extension-unterminated-quote",
      "transfer-encoding/chunked/no-extension-after-semicolon", "transfer-encoding/chunked/unbalanced-chunk-extensions-quoting"]),
    ("an over-long request line: 414, not HTTP.jl's 431",
     (b, n, h) -> n.msgs == h.msgs && n.tail == Refused(414, :uri_too_long) && h.tail isa Refused && h.tail.status == 431,
     "Nitro right: RFC 9110 §15.5.15 names 414 for a target longer than the server will read",
     ["limits/request-line-over-limit", "limits/request-line-over-limit-unterminated"]),
    ("a CONNECT request with no Host, refused where HTTP.jl exempts CONNECT",
     (b, n, h) -> _nitro_refused(n, h, :missing_host) && startswith(String(_request_line(_refused_rest(b, n))), "CONNECT "),
     "Nitro right: RFC 9112 §3.2 makes Host a MUST for every HTTP/1.1 request, with no exception",
     ["host/missing-connect"]),
    ("userinfo in an absolute-form target, refused where HTTP.jl drops it",
     (b, n, h) -> _nitro_refused(n, h, :bad_target) && occursin(r"^[^ ]+ [A-Za-z]+://[^/?# ]*@", String(_request_line(_refused_rest(b, n)))),
     "Nitro right: RFC 9110 §4.2.4, a recipient SHOULD treat userinfo in an http URI as an error",
     ["reqline/absolute-form-userinfo", "uri/host-port-and-basic-auth"]),
    ("more than 100 header lines, refused (431) where HTTP.jl has no cap on the count",
     (b, n, h) -> _nitro_refused(n, h, :too_many_headers),
     "Nitro right by decision on #1021: a cap bounds what a header flood costs per request (Apache's `LimitRequestFields` is 100)",
     ["limits/header-count-over-limit"]),
]
