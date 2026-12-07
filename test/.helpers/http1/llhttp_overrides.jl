# Corpus 2's policy overrides (#1021 step 0), read by convert_llhttp.jl.
#
# llhttp's verdict is corpus 2's expected verdict, except where the strict policy of
# corpus_smuggling.jl answers otherwise. Each entry names the case, the verdict the policy gives
# (a function of llhttp's `Outcome` and the case's input bytes, so a request llhttp accepted before
# the disputed one is kept),
# and why, with the corpus-1 case or RFC section it rests on.

struct Override
    expected::Function
    why::String
end

"Keep llhttp's first `n` requests, then refuse."
refuse_after(n::Int, status::Int, reason::Symbol) = (o, _) -> Outcome(o.msgs[1:n], Refused(status, reason))

const LLHTTP_OVERRIDES = Dict{String,Override}()

"Every accepted request keeps its connection open (the comma-separated token rule); then `tail`."
function keepalive_then(tail)
    return (o, _) -> Outcome([Msg(m.method, m.target, m.major, m.minor, m.headers, m.host, m.framing, m.content_length,
                                  m.body, m.trailers, true, m.consumed) for m in o.msgs], tail)
end

const _CONNECTION_TOKENS = "Connection is a comma-separated token list (RFC 9110 §7.6.1); `close foo` is not the " *
    "token `close`, so the connection stays open, as HTTP.jl reads it (llhttp closes on the prefix)"

merge!(LLHTTP_OVERRIDES, Dict(
    "connection/close/setting-flag-on-close-followed-by-whitespace-and-another-token" =>
        Override(keepalive_then(End()), _CONNECTION_TOKENS),
    "connection/close/setting-flag-on-close-followed-by-tab-and-another-token" =>
        Override(keepalive_then(End()), _CONNECTION_TOKENS),
    "connection/close/crlf-between-requests-close-followed-by-whitespace-and-another-token" =>
        Override(keepalive_then(Refused(400, :bad_request_line)),
                 _CONNECTION_TOKENS * "; the CRLF after it is then a leading empty line (rule R2)"),
    "invalid//http-protocol-and-announce-method" =>
        Override((_, b) -> accepted(req("ANNOUNCE", "/music/sweet/music"; v = (1, 0), headers = ["Host" => "example.com"],
                                        consumed = length(b))),
                 "a method is any token (RFC 9110 §9.1); ANNOUNCE is RTSP's, but the router answers an unknown method, not the parser (corpus case basic/extension-method)"),
    "sample/no-http-version" =>
        Override(refuse_after(0, 400, :unspecified), "HTTP/0.9 is not served: a request line needs a version (corpus case reqline/no-version)"),
    "transfer-encoding/chunked/trailing-headers" =>
        Override(refuse_after(0, 400, :unspecified),
                 "Content-Type is not allowed in a trailer (RFC 9110 §6.5.1, how to process the content); refused, not dropped (corpus case trailer/forbidden-*)"),
    "transfer-encoding/post-with-chunked-as-last-transfer-encoding" =>
        Override(refuse_after(0, 501, :unspecified),
                 "`deflate, chunked` is framed correctly but deflate is not implemented: 501 (RFC 9112 §6.1; corpus case te/gzip-then-chunked)"),
    "transfer-encoding/post-with-chunked-as-last-transfer-encoding-multiple-headers" =>
        Override(refuse_after(0, 400, :unspecified),
                 "two Transfer-Encoding lines are refused whatever they hold (corpus case te/gzip-line-then-chunked-line)"),
    "uri/host-port-and-basic-auth" =>
        Override(refuse_after(0, 400, :unspecified),
                 "userinfo in an http target is refused (RFC 9110 §4.2.4: a recipient SHOULD treat it as an error; corpus case reqline/absolute-form-userinfo)"),
    "method//connect-with-body" =>
        Override((o, b) -> begin
                     m = o.msgs[1]
                     body = b[m.consumed+1:m.consumed+Int(m.content_length)]
                     Outcome([Msg(m.method, m.target, m.major, m.minor, m.headers, m.host, m.framing, m.content_length,
                                  body, m.trailers, m.keepalive, m.consumed + length(body))], Closed(length(b) - m.consumed - length(body)))
                 end,
                 "the parser frames a CONNECT request like any other (its Content-Length is read); Nitro serves no tunnel, so a CONNECT never reaches one (llhttp hands the bytes to the tunnel)"),
))
