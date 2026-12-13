@testitem "HTTP internals contract" tags=[:core] setup=[NitroCommon] begin
using Test
import HTTP
import Nitro
import Sockets

# ── Canary for Nitro's coupling to HTTP.jl v2 private/undocumented surface ──────
#
# Nitro reaches into the HTTP internals asserted below from:
#   • src/core/ — `getfield(req, :context)` on the raw `HTTP.RequestContext`
#       (`request_input`, `Types.request_cache!`), and `_request_nocopy`, the typed positional
#       constructor `_transport_request` builds every served request through (#856, #921).
#   • `_request_context_metadata!` — reached TRANSITIVELY, which is why it is still canaried
#       below. Nitro no longer calls it directly (the wrapper that did died with #151), but
#       every `req.context[…]` read and write in `src/` now goes through HTTP's own
#       `getproperty`, which calls it. Rename it upstream and the session, CSRF, auth and
#       app-context paths all break at once.
#   • src/utilities/bodyparsers.jl — the `EmptyBody` / `BytesBody` body hierarchy. (It also
#       called `parse_multipart_body` and read its `max_parts` refusal by message, until #965 gave
#       Nitro its own multipart parser.)
#   • src/core/transport.jl — `_upgrade_websocket!` (#374) runs the private
#       `WebSockets._origin_allowed_default` with a proxy-reported scheme; and the disconnect
#       probe (`_peer_gone`, #466) reads Reseau internals on the loop's own socket.
#   • src/core/h1write.jl — the loop's write of a large body in rooted pieces through Reseau's
#       `TCP._write_rooted!` (#1021 step 2), and its bodyless-status rule, ported from HTTP.jl.
#   • src/core/h1server.jl — `_h1_address_in_use` reads Reseau's `HostResolvers.OpError` around a
#       bind's EADDRINUSE, so a taken port is HTTP.jl's public `AddressInUseError` (#1021 step 9).
#   • test/h1server_tests.jl (test-only) — reads `SO_REUSEADDR` back from the loop's listening
#       socket through Reseau's `TCP.Listener` fields and `SocketOps.get_sockopt_int` (#1040), and
#       the TCP keepalive options back from an accepted connection's socket the same way.
#   • src/response.jl — `Res._new_response` (#446) builds every `Res` and `format_response`
#       response through `HTTP.Response`'s positional FIELD constructor, skipping the keyword
#       form's header normalize-and-copy. It depends on the field order and on storing what
#       the keyword form stores for a `String`/`Vector{UInt8}` body. `_rebuild_with_headers`
#       in src/utilities/misc.jl (#447) uses the same constructor for every header-adding
#       middleware layer, carrying each field over by position.
#   • src/routeendpoint.jl — `Types.with_response`'s closed body dispatch names
#       `BytesBody{RangeBytes}`, the body `servecontent` builds for a range over bytes. It no
#       longer names HTTP.jl's private file body: since #1021 step 4 a streamed file is Nitro's own
#       `Res.SeekableFileBody` (`Res.adopt_file_body`), and row 10 went with it.
#
# #1021 step 9 deleted the server rows with the code that reached them, since `serve` no longer runs
# HTTP.jl's server: the `Stream` head/body split and `startread` (row 6), the swallow deadline
# (row 7), the WebSocket takeover of the stream (row 8's rest), the bounded-shutdown surface of
# `close`/`forceclose` (row 12), the listener's parts of row 13 (`reuseaddr`, `allow_h2c`,
# `HTTP.precompile_server`), the `_call_handler` method (#1016), `_write_fixed_body!`'s stream
# fields, `stream.io_error` (HTTP 2.11) and `write_closed` (#662). The type rows stay until the
# types stage (#964): the request and response types and their constructors, and `SSEStream`.

# None of these are part of HTTP's public, SemVer-guaranteed API, so a 2.x bump
# can rename or remove them WITHOUT a breaking-version signal. The compat pin
# (`HTTP = "~2.16"`) caps that exposure to 2.16 patch releases; this testset is the
# canary — if an upgrade moves the ground, it fails HERE, loud and naming the
# missing symbol, instead of deep inside request handling.
#
# What USED to live at the bottom of this file: a source-level diff of Nitro's
# `getproperty` symbol set against HTTP's (#32/#150). It existed because Nitro
# `@eval`ed a same-signature `Base.getproperty(::HTTP.Request, ::Symbol)` that REPLACED
# HTTP's method process-wide, which obliged Nitro's version to stay a strict superset of
# HTTP's forever. #151 deleted the override, so that obligation — and the ~300 lines of
# detector that policed it — no longer exist. `Base.get(req.context, …)` now goes through
# HTTP's own method, which is what the last testset pins.

@testset "private functions still exist" begin
    @test isdefined(HTTP, :_request_context_metadata!)
    # `parse_multipart_body` and its `max_parts` refusal message deliberately are NOT asserted here
    # any more: `multipart` parses with Nitro's own parser since #965, and HTTP.jl's parser is now
    # only the oracle of the differential test in test/multipart_parser_tests.jl, which calls it
    # through its public name.
    # `_buffered_stream_request` deliberately is NOT asserted here any more. Until #17 Nitro
    # delegated its whole request build to it; the body cap replaced that call with a
    # reimplementation over supported API, so the reach is gone and canarying it would pin a
    # symbol nothing uses. That is a net REDUCTION in private surface, which is the part worth
    # remembering if the delegation is ever tempting again.
end

@testset "_request_nocopy: the typed constructor the rebuilt request goes through (#856)" begin
    # Private: `_transport_request` builds every request through it instead of the keyword
    # `Request(method, target; …)`, whose call a trimmed build on Julia 1.14 cannot resolve. The
    # exact positional signature is the contract: a renamed, reordered or retyped argument must
    # fail here, not as a `MethodError` on the first request.
    for B in (HTTP.EmptyBody, HTTP.BytesBody{Vector{UInt8}})
        @test hasmethod(HTTP._request_nocopy,
                        Tuple{String, String, HTTP.Headers, HTTP.Headers, B, Union{Nothing, String},
                              Int64, UInt8, UInt8, Bool, HTTP.RequestContext})
    end
    # It stores what it is given, in field order, and copies nothing.
    h, t, ctx = HTTP.Headers(["A" => "1"]), HTTP.Headers(), HTTP.RequestContext()
    body = HTTP.BytesBody(UInt8[0x68, 0x69])
    r = HTTP._request_nocopy("POST", "/x", h, t, body, "host.example", Int64(2), 0x01, 0x01, true, ctx)
    @test r isa HTTP.Request{HTTP.BytesBody{Vector{UInt8}}}
    @test (r.method, r.target, r.host, r.content_length, r.proto_major, r.proto_minor, r.close) ==
          ("POST", "/x", "host.example", 2, 0x01, 0x01, true)
    @test r.headers === h && r.trailers === t && r.body === body
    @test HTTP.get_request_context(r) === ctx
end

@testset "Request struct still exposes the fields we read" begin
    flds = fieldnames(HTTP.Request)
    @test :proto_major    in flds
    @test :proto_minor    in flds
    @test :context        in flds
    # Set by `_transport_request` as the body length: -1 chunked, 0 none, >0 fixed.
    @test :content_length in flds
end

@testset "HTTP.queryparams decodes, so `Types.queryvars` must not" begin
    # The query half of the single-decode invariant (#70): `HTTP.queryparams` DOES decode, which
    # is why `Types.queryvars` must not. (The path half, that the router hands parameters over
    # still encoded, is Nitro's own since #966: test/route_tree_differential_tests.jl.)
    @test HTTP.queryparams(HTTP.URI("/s?q=100%25%20off").query)["q"] == "100% off"
end


@testset "body type hierarchy still present" begin
    @test isdefined(HTTP, :EmptyBody)
    @test isdefined(HTTP, :BytesBody)
    @test :data in fieldnames(HTTP.BytesBody)
    # `next_index` and `closed` are what `_check_response_body_unsent` reads to decide a body
    # is spent (below). `_write_response_body!` must leave both alone.
    @test :next_index in fieldnames(HTTP.BytesBody)
    @test :closed     in fieldnames(HTTP.BytesBody)
end

@testset "Res._new_response matches HTTP's keyword constructor field for field (#446)" begin
    # The field constructor is positional, so a reordered, added or retyped field would either
    # fail to construct or -- worse -- land a value in the wrong slot. Pin the layout exactly.
    @test fieldnames(HTTP.Response) == (:status, :reason, :headers, :trailers, :body,
        :content_length, :proto_major, :proto_minor, :close, :request, :request_url,
        :previous, :redirect_count)
    @test fieldtypes(HTTP.Response{String})[[1, 2, 3, 4, 6, 7, 8, 9, 13]] ==
        (Int, String, HTTP.Headers, HTTP.Headers, Int64, UInt8, UInt8, Bool, Int)

    # The keyword form is the oracle: whatever HTTP stores for these bodies, the helper must too.
    # A field HTTP starts defaulting differently (say, `content_length` for a String) fails here.
    for body in ("héllo", Vector{UInt8}("bytes"), "")
        h = HTTP.Headers(1)
        push!(h, "Content-Type" => "text/plain")
        ours = Nitro.Core.Res._new_response(201, h, body)
        theirs = HTTP.Response(201; headers = copy(h), body = body)
        @test typeof(ours) == typeof(theirs)
        for f in fieldnames(HTTP.Response)
            a, b = getfield(ours, f), getfield(theirs, f)
            if a isa HTTP.Headers
                @test a.entries == b.entries
            else
                @test isequal(a, b)
            end
        end
        # The response owns its trailers: never a collection shared with anything else.
        @test ours.trailers !== Nitro.Core.Res._new_response(201, HTTP.Headers(), body).trailers
    end
    @test_throws ArgumentError Nitro.Core.Res._new_response(-1, HTTP.Headers(), "")
end

@testset "a header name is stored, and so sent, as spelled (HTTP 2.8)" begin
    # 2.0 through 2.7 rewrote every name into `Content-Type` form on insertion, so the rate
    # limiter's `setheader(resp, "X-RateLimit-Limit" => …)` (src/middleware/rate_limiter.jl) went
    # out as `X-Ratelimit-Limit`. HTTP.jl #1377 (2.8.0) stores the name as given and HTTP/1
    # serializes it that way, which is the wire change the ~2.8 upgrade entry documents. Nitro
    # never depended on either spelling -- every header walk in src/ compares case-insensitively --
    # so this pins the observable half: a release that re-canonicalized would fail here instead of
    # silently changing what clients receive.
    resp = HTTP.Response(200)
    HTTP.setheader(resp, "X-RateLimit-Limit" => "10")
    @test first(only(resp.headers)) == "X-RateLimit-Limit"
    # Lookup stays case-insensitive in every spelling (as it was before 2.8 for any name that went
    # through HTTP's insertion API, which canonicalized it).
    @test HTTP.header(resp, "x-ratelimit-limit") == "10"
    @test HTTP.header(resp, "X-RATELIMIT-LIMIT") == "10"
    # A second set in another spelling replaces the entry rather than adding a twin -- and the
    # LATEST writer's spelling wins. That is load-bearing: `Res` applies caller headers through
    # `setheader`, so a caller's `"content-type"` rewrites Nitro's `Content-Type` on the wire.
    HTTP.setheader(resp, "x-ratelimit-limit" => "20")
    @test length(resp.headers) == 1 && HTTP.header(resp, "X-RateLimit-Limit") == "20"
    @test first(only(resp.headers)) == "x-ratelimit-limit"
end

@testset "reading BytesBody.data does not spend the body (HTTP 2.7 pre-send check)" begin
    # HTTP 2.7.0 (#1364) added `_check_response_body_unsent`, called from `write_response!`
    # before the response head goes out. It answers **500** for a `BytesBody`/`CallbackBody`
    # already sent or closed. Nitro's whole non-consuming write path
    # (`src/core/transport.jl::_write_response_body!`) depends on `BytesBody.data` being
    # readable without tripping that check, because a shared `BytesBody` response — every
    # `HTTP.servecontent` response behind `staticfiles` and `Res.file` is one — hands the SAME
    # object to the writer repeatedly.
    #
    # Since HTTP 2.8.0 the `BytesBody` docstring documents this: `data` is "the public `data`
    # field", which a read-only consumer "may borrow … without advancing the cursor". (Before
    # 2.8, #1364 said only that it "isn't explicitly restricted".) But `BytesBody` is not
    # declared `public`, so a docstring is all the guarantee there is — pin the mechanism rather
    # than trusting the prose.
    @test isdefined(HTTP, :_check_response_body_unsent)

    # Since #1364 a String or Vector{UInt8} body is stored AS-IS — `HTTP.Response(200, "x")`
    # no longer wraps it in a `BytesBody` at all, which is why `_write_response_body!` carries
    # an `AbstractString`/`AbstractVector{UInt8}` method alongside the `BytesBody` one. Pin
    # that, then build the `BytesBody` explicitly: `HTTP.servecontent` returns one for a byte
    # source, so it is still the cursor-bearing shape the static mounts hand to the writer.
    @test HTTP.Response(200, "abc").body isa AbstractString
    @test HTTP.Response(200, Vector{UInt8}("abc")).body isa AbstractVector{UInt8}

    body = HTTP.BytesBody(Vector{UInt8}("shared-body"))
    resp = HTTP.Response(200, body)
    @test resp.body isa HTTP.BytesBody
    before_index, before_closed = body.next_index, body.closed

    # Exactly what the loop's write does with a `BytesBody` (`.data`, never the cursor).
    buf = IOBuffer()
    for _ in 1:3
        isempty(body.data) || write(buf, body.data)
    end

    @test body.next_index == before_index   # cursor untouched
    @test body.closed     == before_closed  # never closed
    @test String(take!(buf)) == "shared-body"^3
    @test HTTP._check_response_body_unsent(resp) === nothing  # still sendable after 3 writes
end

@testset "public static-serving API (src/core/staticfiles.jl, src/response.jl)" begin
    # `servecontent` builds Nitro's file responses: it owns ETag/Last-Modified, the whole
    # precondition table (If-None-Match/-Modified-Since/-Match/-Unmodified-Since/-Range),
    # 304/412/416, and byte ranges. `body_read!`/`body_closed` drive the streaming write path.
    #
    # These are DECLARED PUBLIC by HTTP.jl (`Expr(:public, …)` in HTTP.jl), unlike everything
    # above — so they carry a SemVer promise and this testset is a smoke check, not a canary.
    # It is here so a bump that moves them fails in the same place as the internals.
    for sym in (:servecontent, :servefile, :fileserver, :AbstractBody, :CallbackBody,
                :body_read!, :body_close!, :body_closed)
        @test isdefined(HTTP, sym)
    end

    # `Res.adopt_stream_io!` sets `owns_io` so a streamed body releases the file handle when it is
    # drained -- the job HTTP's own `servefile` does through a private `_finalize_servefile_source!`.
    # It is written with `hasfield` so it does not name the private body type, which means a rename
    # upstream would make it degrade SILENTLY into an unbounded descriptor leak rather than fail.
    # This is the assertion that makes that loud instead.
    let io = IOBuffer(Vector{UInt8}("streamed"))
        streamed = HTTP.servecontent(HTTP.Request("GET", "/x"), io; name = "x.bin")
        @test streamed.body isa HTTP.AbstractBody
        @test !(streamed.body isa HTTP.BytesBody)          # a cursor, not a buffer
        @test hasfield(typeof(streamed.body), :owns_io)
        @test streamed.body.owns_io === false              # servecontent does NOT claim it
        Nitro.Res.adopt_stream_io!(streamed, io)
        @test streamed.body.owns_io === true               # ... and we do
    end

    # `Types.with_response` (src/routeendpoint.jl) names the body `servecontent` builds for a range
    # over bytes, a `BytesBody` over a view, so its type is a branch of its closed dispatch. Renamed
    # or reparameterized upstream, that response would take the dispatch's fallback: one dynamic call
    # under the JIT, a refusal in a trimmed image. Fail here instead.
    #
    # A streamed file is no longer HTTP.jl's private `_SeekableResponseBody` (row 10, deleted in
    # #1021 step 4): `Res.adopt_file_body` replaces it with Nitro's own `SeekableFileBody`, relying
    # only on what `servecontent` (public) answers: a body that is neither an `EmptyBody` nor a
    # `BytesBody` for a `200`/`206` over an `IO`, its `content_length`, and a `206`'s
    # `Content-Range`. Those are pinned here.
    let path = joinpath(mktempdir(), "x.bin")
        write(path, "some streamable bytes")
        for (hdrs, status, bytes) in ((Pair{String,String}[], 200, "some streamable bytes"),
                                      (["Range" => "bytes=5-14"], 206, "streamable"))
            io = open(path)
            resp = HTTP.servecontent(HTTP.Request("GET", "/x", hdrs), io)
            @test resp.status == status
            @test !(resp.body isa Union{HTTP.EmptyBody, HTTP.BytesBody})
            @test resp.content_length == sizeof(bytes)
            status == 206 && @test HTTP.header(resp, "Content-Range") == "bytes 5-14/21"
            adopted = Nitro.Res.adopt_file_body(resp, io)
            @test typeof(adopted.body) === Nitro.Core.Types.StreamedFileBody
            @test adopted.headers === resp.headers && adopted.status == status
            buf = Vector{UInt8}(undef, 64)
            n = HTTP.body_read!(adopted.body, buf)
            @test String(buf[1:n]) == bytes
            @test HTTP.body_read!(adopted.body, buf) == 0 && !isopen(io)   # drained: the handle closed
        end
        ranged = HTTP.servecontent(HTTP.Request("GET", "/x", ["Range" => "bytes=0-3"]), read(path))
        @test ranged.status == 206
        @test typeof(ranged.body) === HTTP.BytesBody{Nitro.Core.Types.RangeBytes}
    end

    # The OTHER branch, which is the one that leaks if it is wrong. A 304/412/416 carries no body
    # at all, so nothing will ever drain it and the handle has to be closed directly -- on the
    # cheapest request a client can make, and the one a warm client makes constantly.
    #
    # This asserts `!isopen(io)`, which is the only thing that fails if `else close(io)` is
    # deleted. Asserting `status == 304` (as the mount-level tests do) passes either way.
    let path = joinpath(mktempdir(), "x.bin")
        write(path, "some streamable bytes")
        tag = "\"pinned\""
        io  = open(path, "r")
        resp = HTTP.servecontent(HTTP.Request("GET", "/x", ["If-None-Match" => tag]), io;
                                 name = "x.bin", etag = tag)
        @test resp.status == 304
        @test isopen(io)                                   # servecontent leaves it to the caller
        Nitro.Res.adopt_stream_io!(resp, io)
        @test !isopen(io)                                  # <-- the branch under test

        # And the streamed counterpart: the handle stays open until the body is drained, then
        # `body_close!` releases it because `owns_io` was adopted.
        io2 = open(path, "r")
        full = HTTP.servecontent(HTTP.Request("GET", "/x"), io2; name = "x.bin", etag = tag)
        Nitro.Res.adopt_stream_io!(full, io2)
        @test isopen(io2)
        buf = Vector{UInt8}(undef, 4096)
        while !HTTP.body_closed(full.body)
            HTTP.body_read!(full.body, buf) == 0 && break
        end
        HTTP.body_close!(full.body)
        @test !isopen(io2)

        # `Res.adopt_file_body`, what both producers call since #1021 step 4: the same two
        # branches. A body-less answer closes the handle at once; a file body owns it.
        io3 = open(path, "r")
        nm = HTTP.servecontent(HTTP.Request("GET", "/x", ["If-None-Match" => tag]), io3;
                               name = "x.bin", etag = tag)
        @test Nitro.Res.adopt_file_body(nm, io3) === nm && !isopen(io3)
        io4 = open(path, "r")
        owned = Nitro.Res.adopt_file_body(HTTP.servecontent(HTTP.Request("GET", "/x"), io4; name = "x.bin"), io4)
        @test owned.body.owns_io && isopen(io4)
        HTTP.body_close!(owned.body)
        @test !isopen(io4)
    end

    # The two outcomes the mount handler relies on, end to end.
    src = Vector{UInt8}("hello")
    etag = "\"v1\""
    plain = HTTP.servecontent(HTTP.Request("GET", "/x"), src; name="x.txt", etag=etag)
    @test plain.status == 200
    @test HTTP.header(plain, "ETag") == etag
    # `servecontent` writes the name as `ETag`, and since HTTP 2.8 that is what every static, SPA
    # and `Res.file` response sends (2.7 canonicalized it to `Etag`). Pinned by raw name, since the
    # lookup above cannot tell the two apart.
    @test "ETag" in first.(collect(plain.headers))

    cond = HTTP.servecontent(HTTP.Request("GET", "/x", ["If-None-Match" => etag]), src;
                             name="x.txt", etag=etag)
    @test cond.status == 304
    @test isempty(HTTP.header(cond, "Content-Length"))  # `_not_modified_headers` strips it
end

@testset "Nitro's bodyless-status rule is HTTP's (src/core/h1write.jl `_h1_body_allowed`, #671)" begin
    # The loop never writes or drains a body for a status RFC 9110 gives no content (1xx, 204, 304):
    # draining one of those, an open-ended body would pin the request, connection and producer tasks
    # (#160). The rule is ported from HTTP.jl, the differential's oracle, and held to it here (until
    # #1021 step 9 the same check pinned `_status_allows_body`, the HTTP.jl-era transport's copy).
    @test isdefined(HTTP, :_body_allowed_for_status)
    # Past 100..599 too: `Res.sse(; status::Int)` takes any `Int`, and both rules answer there.
    @test all(s -> Nitro.Core._h1_body_allowed(s) == HTTP._body_allowed_for_status(s), 0:999)
end

@testset "WebSocket Origin policy surface (src/core/transport.jl `_upgrade_websocket!`)" begin
    # #374: the handshake runs HTTP's own same-origin rule with the scheme a trusted proxy reported,
    # instead of the transport's. It calls the PRIVATE default rule (through
    # `_http_origin_allowed_default`). A
    # rename here would 500 every upgrade; a change in the rule's meaning would silently re-open or
    # re-close the #374 case — which is what the truth table pins. The rest of what this row pinned
    # (`upgrade`'s `check_origin`, `WebSocketError`'s fields) went with #1021 step 5, which answers
    # the handshake itself; the rule stays HTTP's until the types stage ports its URL parsing.
    WS = HTTP.WebSockets
    @test isdefined(WS, :_origin_allowed_default)
    @test hasmethod(WS._origin_allowed_default, Tuple{HTTP.Request, Bool})

    req(origin) = HTTP.Request("GET", "/ws",
        origin === nothing ? ["Host" => "app.example.com"] :
                             ["Host" => "app.example.com", "Origin" => origin])
    allowed(origin, secure) = Nitro.Core._http_origin_allowed_default(req(origin), secure)
    @test allowed("https://app.example.com", true)        # behind TLS, told the scheme: allowed
    @test !allowed("https://app.example.com", false)      # the #374 refusal itself
    @test allowed("http://app.example.com", false)
    @test !allowed("http://app.example.com", true)        # scheme still matters once known
    @test !allowed("https://evil.example", true)          # cross-site: never
    @test !allowed("https://app.example.com:8443", true)  # port is part of the origin
    @test allowed(nothing, false)                         # no Origin: not a browser, allowed
    @test !allowed("null", true)
end

@testset "H1 body write surface (src/core/h1write.jl `_h1_write_pieces!`, #1021 step 2)" begin
    # The loop writes a large body in rooted pieces through the function Reseau's own `write(conn,
    # buf)` calls with the whole buffer; under the `~1.7` pin, a rename fails here, not only on a
    # body over 1 MiB.
    R = Nitro.Core.Reseau
    @test hasmethod(R.TCP._write_rooted!, Tuple{R.TCP.Conn, Ptr{UInt8}, Int, Any})
end

@testset "a taken port's error (src/core/h1server.jl `_h1_address_in_use`, #1021 step 9)" begin
    # `serve` on a port in use raises HTTP.jl's public `AddressInUseError`, as HTTP.jl's server did.
    # The loop recognizes the bind failure by Reseau's shape for it: a `HostResolvers.OpError` whose
    # `err` is the bind's `SystemError` with EADDRINUSE. A rename or a new wrapper fails here.
    R = Nitro.Core.Reseau
    @test hasfield(R.HostResolvers.OpError, :err)
    held = Sockets.listen(Sockets.IPv4("127.0.0.1"), 0)
    try
        port = Int(Sockets.getsockname(held)[2])
        err = try
            close(R.TCP.listen("tcp", "127.0.0.1:$port"; backlog = 16, reuseaddr = false))
            nothing
        catch e
            e
        end
        @test err isa R.HostResolvers.OpError
        @test err isa R.HostResolvers.OpError && err.err isa Base.SystemError &&
              Int(err.err.errnum) == Int(Base.Libc.EADDRINUSE)
        @test Nitro.Core._h1_address_in_use(err)
        @test !Nitro.Core._h1_address_in_use(ErrorException("not a bind"))
    finally
        close(held)
    end
end

@testset "disconnect probe surface (src/core/transport.jl `_peer_gone`, #466)" begin
    # `cancel_reason(req)` asks the kernel whether the client left, through Reseau internals that
    # no HTTP.jl release covers: hence the direct `Reseau = "~1.7"` pin. A rename here would not
    # fail loudly at every request, only when a handler polls, so each link is pinned by name.
    # test/request_cancellation_tests.jl is the behavioral net (FIN, RST, still connected).
    R = Nitro.Core.Reseau
    # The connection holds Reseau's socket itself (#1021 step 3), and hands it to the request's token
    # in the request's `_H1Peer`, so the probe reaches it with no HTTP.jl in between. (Until #1021
    # step 9 `serve`'s half reached it through HTTP.jl's `Stream.tracked.conn`.)
    @test fieldtype(Nitro.Core.H1Conn, :tcp) === R.TCP.Conn
    @test fieldtype(Nitro.Core._H1Peer, :tcp) === R.TCP.Conn
    # Since #1021 step 5 the peer also carries the connection for a WebSocket upgrade; the probe
    # still reads only the socket.
    @test fieldtype(Nitro.Core._H1Peer, :conn) === Nitro.Core.Types.AbstractH1Conn
    @test Nitro.Core._H1Peer <: fieldtype(Nitro.Core.CancelToken, :peer)
    @test hasmethod(Nitro.Core._peer_gone, Tuple{R.TCP.Conn})
    @test hasmethod(Nitro.Core._peer_gone, Tuple{Nitro.Core._H1Peer})
    @test hasmethod(Nitro.Core._peer_gone, Tuple{Nitro.Core.H1Conn})
    fd = fieldtype(R.TCP.Conn, :fd)
    @test fieldtype(fd, :pfd) === R.IOPoll.FD
    @test hasmethod(R.IOPoll._with_fd_ref, Tuple{Function, R.IOPoll.FD})
    @test R.IOPoll.NetClosingError <: Exception
    @test R.SocketOps.MSG_PEEK isa Cint
    @test hasmethod(R.SocketOps.recv_from!,
                    Tuple{fieldtype(R.IOPoll.FD, :sysfd), Ptr{UInt8}, Csize_t, Cint})
    @test hasmethod(R.SocketOps.last_error, Tuple{})
end

@testset "the listening socket's options, read back (test/h1server_tests.jl, #1040)" begin
    # Test-only: `src/` does not read a socket option. test/h1server_tests.jl reads `SO_REUSEADDR`
    # back from the socket `serve` listens on, to show `serve(reuseaddr = …)` reaches it, through
    # Reseau internals no release covers: the handle's listener, its poll FD's socket, and Reseau's
    # `getsockopt` wrapper. A rename fails here, naming the link, rather than as a wrong reading.
    R = Nitro.Core.Reseau
    @test fieldtype(Nitro.Core.H1Server{Nothing}, :listener) === R.TCP.Listener
    @test fieldtype(fieldtype(R.TCP.Listener, :fd), :pfd) === R.IOPoll.FD
    @test hasmethod(R.SocketOps.get_sockopt_int, Tuple{fieldtype(R.IOPoll.FD, :sysfd), Cint, Cint})
    @test R.SocketOps.SOL_SOCKET isa Cint
    @test R.SocketOps.SO_REUSEADDR isa Cint
    # The keepalive item reads an accepted connection's options: `H1Conn.tcp` (pinned above),
    # `TCP.Conn.fd.pfd`, and the option names, at the levels `TCP.set_keepalive!` sets them.
    @test fieldtype(fieldtype(R.TCP.Conn, :fd), :pfd) === R.IOPoll.FD
    @test R.SocketOps.SO_KEEPALIVE isa Cint
    @test R.SocketOps.IPPROTO_TCP isa Cint
    @test R.SocketOps.TCP_KEEPIDLE isa Cint
    @test R.SocketOps.TCP_KEEPINTVL isa Cint
    @test R.SocketOps.TCP_KEEPCNT isa Cint
end

# Stand-ins for what `HTTP.peeraddr` returns — Reseau's `SocketAddrV4`/`SocketAddrV6`, whose
# `ip` field is an octet tuple. Defined at test-item top level because `struct` is illegal
# inside a `@testset` local scope.
struct _FakeAddr4;   ip::NTuple{4, UInt8};  port::UInt16; end
struct _FakeAddr6;   ip::NTuple{16, UInt8}; port::UInt16; end
struct _FakeAddrOdd; ip::String;            port::UInt16; end

@testset "_socketaddr_ip converts what Reseau reports, and the fallback fails closed" begin
    # Since #1021 step 9 the loop reads the peer off Reseau's accepted connection (`H1Conn`) through
    # `_socketaddr_ip`, and falls back to `_UNKNOWN_PEER` when it has none; `_peer_ip`, which read
    # it through HTTP.jl's `peeraddr` and caught its failures, went with HTTP.jl's server.
    peer(lookup) = try
        addr = lookup(nothing)
        addr === nothing ? Nitro.Core._UNKNOWN_PEER : Nitro.Core._socketaddr_ip(addr)
    catch
        Nitro.Core._UNKNOWN_PEER
    end
    mapped = (0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00, 0x00,0x00, 0xff,0xff, 203,0,113,7)
    real6  = (0x20,0x01, 0x0d,0xb8, 0,0,0,0, 0,0,0,0, 0,0,0,0x01)

    @test peer(_ -> _FakeAddr4((203, 0, 113, 7), 0x1234)) === Sockets.IPv4("203.0.113.7")
    # `peeraddr` keeps a dual-stack listener's `::ffff:` form; `_ipaddr_from_bytes` still
    # demotes it, so #66's one-spelling-per-host holds through the new source.
    @test peer(_ -> _FakeAddr6(mapped, 0x1234)) === Sockets.IPv4("203.0.113.7")
    @test peer(_ -> _FakeAddr6(UInt8.(real6), 0x1234)) === Sockets.IPv6("2001:db8::1")

    # The three ways to come back without an address must never fail the request — and must
    # FAIL CLOSED (#404). The fallback was loopback, which `trusted_proxies = [ip"127.0.0.1"]`
    # trusts; the unspecified address is something no connection has and no policy trusts.
    fallback = Nitro.Core._UNKNOWN_PEER
    @test fallback === Sockets.IPv4("0.0.0.0")
    @test peer(_ -> nothing) === fallback                         # no live connection
    @test peer(_ -> throw(ArgumentError("client stream"))) === fallback  # API changed under us
    @test peer(_ -> _FakeAddrOdd("x", 0x1234)) === fallback        # an address shape we don't know
end

@testset "_ipaddr_from_bytes gives one canonical spelling per host (#66)" begin
    # The socket peer reaches Nitro as raw bytes, and ONE IPv4 host can arrive in two
    # shapes: four bytes from an AF_INET socket, or sixteen in the `::ffff:0:0/96` block
    # when a dual-stack AF_INET6 listener reports an IPv4 client. #66 decided that the
    # demotion happens HERE, at the transport boundary, rather than in `ExtractIP` — which
    # is what makes it apply to a pipeline with no `ExtractIP` installed at all, and what
    # keeps `getip == getpeerip` holding when no forwarding header was read.
    v4       = UInt8[203, 0, 113, 7]
    mapped   = UInt8[0,0,0,0, 0,0,0,0, 0,0, 0xff,0xff, 203, 0, 113, 7]   # ::ffff:203.0.113.7
    loopback = UInt8[0,0,0,0, 0,0,0,0, 0,0, 0xff,0xff, 127, 0,   0, 1]   # ::ffff:127.0.0.1
    real_v6  = UInt8[0x20,0x01, 0x0d,0xb8, 0,0,0,0, 0,0,0,0, 0,0,0,0x01] # 2001:db8::1
    compat   = UInt8[0,0,0,0, 0,0,0,0, 0,0,0,0, 203, 0, 113, 7]          # ::203.0.113.7

    # Four bytes: unchanged, and still the common case.
    @test Nitro.Core._ipaddr_from_bytes(v4) === Sockets.IPv4("203.0.113.7")

    # Sixteen mapped bytes: demoted. This is the assertion #66 turns on — against the
    # unpatched code it returns IPv6("::ffff:203.0.113.7") and fails.
    got = Nitro.Core._ipaddr_from_bytes(mapped)
    @test got isa Sockets.IPv4
    @test got === Sockets.IPv4("203.0.113.7")

    # The loopback spelling matters on its own: `trusted_proxies=[ip"127.0.0.1"]` is the
    # single most common proxy configuration there is.
    @test Nitro.Core._ipaddr_from_bytes(loopback) === Sockets.IPv4("127.0.0.1")

    # A genuine IPv6 address is untouched.
    v6 = Nitro.Core._ipaddr_from_bytes(real_v6)
    @test v6 isa Sockets.IPv6
    @test v6 === Sockets.IPv6("2001:db8::1")

    # The deprecated IPv4-COMPATIBLE form (`::a.b.c.d`, no `ffff`) is deliberately NOT
    # demoted — it is not a reliable indicator of an IPv4 peer. `_norm` in
    # src/middleware/extract_ip.jl refuses it for the same reason; the two must stay in step.
    compat_addr = Nitro.Core._ipaddr_from_bytes(compat)
    @test compat_addr isa Sockets.IPv6
    @test compat_addr === Sockets.IPv6("::203.0.113.7")

    # DRIFT GUARD. #66 deliberately did NOT share one helper between this function and
    # `_canonical`/`_norm` in src/middleware/extract_ip.jl: Core must not depend upward on a
    # middleware module for a one-line predicate. The price of that decision is two copies of
    # the `::ffff:0:0/96` rule, and the only thing keeping them honest is this assertion.
    # Without it, widening one copy leaves the whole suite green while a direct dual-stack
    # client and the same host via X-Forwarded-For diverge again — #66, silently reopened.
    canonical = Nitro.Middleware.ExtractIPMiddleware._canonical
    for b in (v4, mapped, loopback, real_v6, compat)
        acc = foldl((a, x) -> (a << 8) | UInt128(x), b; init = UInt128(0))
        parsed = length(b) == 4 ? Sockets.IPv4(b...) : Sockets.IPv6(acc)
        @test Nitro.Core._ipaddr_from_bytes(b) === canonical(parsed)
    end
end

@testset "HTTP owns getproperty(::Request, ::Symbol), and Nitro does not (#151)" begin
    # Nitro used to `@eval` a SAME-SIGNATURE `Base.getproperty(::HTTP.Request, ::Symbol)`
    # from `Core.__init__`, which REPLACED HTTP's own method for the whole process. #151
    # deleted it. This testset is the regression guard for that deletion: it pins that the
    # surviving method is HTTP's, and that the DX sugar it used to add is really gone.
    gp = only(methods(Base.getproperty, (HTTP.Request, Symbol)))
    @test gp.module !== Nitro.Core
    @test parentmodule(gp.module) === HTTP || gp.module === HTTP

    req = HTTP.Request("GET", "/")
    # `:version` is HTTP's own derivation from the proto fields …
    @test req.version == VersionNumber(Int(getfield(req, :proto_major)), Int(getfield(req, :proto_minor)))
    @test req.version isa VersionNumber
    # … `:context` is dict-like (core/request.jl does `Base.get(req.context, :session, nothing)`) …
    @test Base.get(req.context, :__contract_probe__, :sentinel) === :sentinel
    # … and an unknown symbol falls through to the real field.
    @test req.method == "GET"

    # The shorthands are gone: every one now raises rather than silently resolving.
    for sym in (:params, :query, :json, :form, :input, :data, :files, :post, :session, :user, :ip)
        @test_throws FieldError getproperty(req, sym)
    end
end

@testset "HTTP's SSE body contract, which Res.sse is built on (#160)" begin
    # `Res.sse` hands the transport an `HTTP.SSEStream` and nothing else. Three properties of that
    # type are load-bearing for Nitro, and `HTTP = "~2.16"` is a deliberately tight pin, so they are
    # pinned here next to the rest of the HTTP contract.

    # 1. It is an `AbstractBody`, so it dispatches to the STREAMING method of
    #    `_write_response_body!` (src/core/transport.jl) rather than a buffered one.
    @test HTTP.SSEStream <: HTTP.AbstractBody

    events = HTTP.SSEStream()
    try
        @test applicable(HTTP.body_read!, events, UInt8[])
        @test applicable(HTTP.body_closed, events)
        @test applicable(HTTP.body_close!, events)

        # 2. CLOSED and DRAINED are different states, and that is exactly why the write path
        #    terminates on the short read instead of pre-checking `body_closed`. If this ever
        #    became "closed implies empty", the comment in `_write_response_body!` would be
        #    describing a hazard that no longer exists -- and the fast-producer testset in
        #    test/sse_tests.jl is the behavioral half of this guard.
        write(events, HTTP.SSEEvent("pending"))
        close(events)
        @test HTTP.body_closed(events)
        buffer = Vector{UInt8}(undef, 1024)
        n = HTTP.body_read!(events, buffer)
        @test n > 0
        @test String(@view buffer[1:n]) == "data: pending\n\n"
        # ... and only now does it report EOF, which is the loop's terminator.
        @test HTTP.body_read!(events, buffer) == 0
    finally
        HTTP.body_close!(events)
    end

    # 3. `sse_stream` declares an unknown length, which is what makes HTTP choose chunked framing.
    resp = HTTP.sse_stream(200)
    try
        @test resp.body isa HTTP.SSEStream
        @test resp.content_length == -1
        @test !HTTP.hasheader(resp, "Content-Length")
        @test HTTP.header(resp, "Content-Type") == "text/event-stream"
    finally
        HTTP.body_close!(resp.body)
    end

    # The injection rejections Nitro relies on instead of its own deleted framer. A bare CR is a
    # valid SSE line terminator, so accepting one in a single-line field lets one event forge
    # additional fields -- the hole `format_sse_message` had.
    @test_throws ArgumentError HTTP.SSEEvent("d"; event = "a\rb")
    @test_throws ArgumentError HTTP.SSEEvent("d"; event = "a\nb")
    @test_throws ArgumentError HTTP.SSEEvent("d"; id = "a\rb")
    @test_throws ArgumentError HTTP.SSEEvent("d"; id = "a\nb")
    @test_throws ArgumentError HTTP.SSEEvent("d"; id = "a\0b")
    # `data` may legitimately span lines; every break becomes its own `data:` line rather than a
    # smuggled field.
    @test HTTP.SSEEvent("a\rb").data == "a\rb"
end

end

@testitem "A served request's peer is the real socket peer (#410)" tags=[:core, :network] setup=[NitroCommon] begin
    using Test
    using HTTP
    using Nitro
    import Sockets

    # The unit tests above drive `_socketaddr_ip` with stand-ins. This one goes through a real
    # socket, so it pins that the loop reads an address off Reseau's accepted connection: the
    # case where an unreadable peer would send every client down the `0.0.0.0` fallback without
    # any unit test noticing. (Until #1021 step 9 it pinned HTTP.jl's `peeraddr` on the stream.)
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/peer", req -> string("some ", getpeerip(req))))
    port = get_free_port()
    serve(app; host = HOST, port = port, async = true, show_errors = false, show_banner = false)
    try
        r = HTTP.get("http://$HOST:$port/peer")
        @test r.status == 200
        @test String(r.body) == "some 127.0.0.1"
    finally
        terminate(app)
    end
end
