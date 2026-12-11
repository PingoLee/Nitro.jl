using PrecompileTools
# The workload's one log record goes through `loggable`, as every `exception =` in src/ does (#658).
using .Core: loggable

"""
    PrecompileRecord

The record shape the precompile workload binds and serializes. Internal and unexported —
it exists so the workload can exercise `Res.json` over a struct and the typed extractors
(`Query{T}`, `Path{T}`, `Json{T}`, `Form{T}`) over a *concrete* `T`, which is the only way
`struct_builder` and JSON's writer get specialized ahead of time.

It is a type definition, not a runtime side effect, so it is safe at module level: nothing
here runs when the cache is loaded.
"""
Base.@kwdef struct PrecompileRecord
    id::Int = 0
    name::String = ""
end

# A plain (non-`@kwdef`) struct: `Json{T}` hands it to JSON.jl whole rather than field by field,
# which is a different typed-parse path from `PrecompileRecord`'s.
struct PrecompilePlain
    id::Int
    score::Float64
end

# A multipart upload shape for `MultipartForm{T}` (#551): one text field and one file.
Base.@kwdef struct PrecompileUpload
    category::String = ""
    file::FormFile
end

# ── Nitro's own HTTP/1.1 loop, served for real (#1021 step 7) ────────────────────────────────
#
# What `_precompile_h1` compiles by signature, run end to end over loopback, so the package image
# also holds what a signature cannot name: the parser on real bytes, the reads, the keep-alive loop,
# each body's write, the WebSocket takeover and codec, and the drain `terminate` runs. Called by the
# workload below only while Nitro's own package image is built (`incremental == 1`): a JuliaC build
# that loaded a package from source segfaulted on a live-socket workload (#1017,
# bench/spike_server/README.md), and the precompile worker is the sanctioned place for a socket the
# module body must never open.
#
# Every wait is bounded: the client runs under one Reseau deadline (`_H1_WORKLOAD_DEADLINE_NS`), so a
# server that stops answering ends the workload with an error rather than hanging the build, and
# `terminate` bounds the drain by `shutdown_timeout`. The workload's caller catches a failure and
# lets precompilation go on (see there).

const _H1_WORKLOAD_DEADLINE_NS = Int64(30_000_000_000)
const _H1_WORKLOAD_WS_KEY = "dGhlIHNhbXBsZSBub25jZQ=="

_h1_workload_get(req::Request) = Res.send("ok")
_h1_workload_post(req::Request) = Res.send(string(length(req.body)))
_h1_workload_sse(req::Request) = Res.sse(events -> write(events, SSEEvent("tick")))
_h1_workload_stream(req::Request) = Res.stream(body -> write(body, "a,b\n1,2\n"))
function _h1_workload_ws(ws)
    try
        for msg in ws
            WebSockets.send(ws, msg)
        end
    catch err
        err isa WebSocketError || rethrow()
    end
    return nothing
end

# Bytes from `client` until `done(buf)` holds, under the client's deadline. `false` when the
# connection ends first.
function _h1_workload_read_until!(done::F, client, buf::Vector{UInt8})::Bool where {F}
    chunk = Vector{UInt8}(undef, 16 * 1024)
    while !done(buf)
        n = readbytes!(client, chunk, length(chunk); all = false)
        n == 0 && return false
        append!(buf, view(chunk, 1:n))
    end
    return true
end

# The end of a response's head in `buf`, or `nothing` while it has not all arrived.
_h1_workload_head_end(buf::Vector{UInt8}) = findfirst(codeunits("\r\n\r\n"), buf)

# One whole response from `client`, a fixed-length or chunked one, as a `String`; what arrives past
# it stays in `buf` for the next one (none does: each request waits for its answer).
function _h1_workload_response!(client, buf::Vector{UInt8})::String
    _h1_workload_read_until!(b -> _h1_workload_head_end(b) !== nothing, client, buf) ||
        error("Nitro precompile workload: the connection closed inside a head")
    head_end = last(_h1_workload_head_end(buf)::UnitRange{Int})
    head = String(buf[1:head_end])
    m = match(r"\r\nContent-Length: (\d+)\r\n"i, head)
    total = if m !== nothing
        len = parse(Int, m.captures[1])
        _h1_workload_read_until!(b -> length(b) >= head_end + len, client, buf) ||
            error("Nitro precompile workload: the connection closed inside a body")
        head_end + len
    elseif occursin(r"\r\nTransfer-Encoding: chunked\r\n"i, head)
        # The last chunk ends the body; the workload's bodies never contain that byte sequence.
        ended(b) = (s = String(b[head_end+1:end]); s == "0\r\n\r\n" || endswith(s, "\r\n0\r\n\r\n"))
        _h1_workload_read_until!(ended, client, buf) ||
            error("Nitro precompile workload: the connection closed inside a chunked body")
        length(buf)
    else
        head_end
    end
    response = String(buf[1:total])
    deleteat!(buf, 1:total)
    return response
end

function _h1_workload_expect(response::String, status::Int, what::String)::Nothing
    startswith(response, string("HTTP/1.1 ", status, ' ')) ||
        error("Nitro precompile workload: ", what, " was not answered ", status)
    return nothing
end

# A masked client frame: the server refuses an unmasked one.
function _h1_workload_frame(opcode::UInt8, payload::Vector{UInt8})::Vector{UInt8}
    length(payload) < 126 || error("Nitro precompile workload: a frame payload over 125 bytes")
    key = UInt8[0x37, 0xfa, 0x21, 0x3d]
    out = UInt8[0x80 | opcode, 0x80 | UInt8(length(payload))]
    append!(out, key)
    for (i, b) in enumerate(payload)
        push!(out, b ⊻ key[mod1(i, 4)])
    end
    return out
end

"""
    _h1_precompile_workload() -> H1Server

Serve a throwaway `App` on Nitro's own HTTP/1.1 loop over loopback (port 0), with `serve`'s
defaults, and send it what an application's traffic is made of: on one kept-alive connection a GET
with no body, a POST with one, a streamed file, an SSE stream and a `Res.stream` response, then on a
second connection a WebSocket handshake, one echoed message and a close. Then `terminate`, and
return the stopped server. Internal; called by Nitro's precompile workload (#1021 step 7), and by its
test, which reads off that server that everything it started has stopped. Throws when an answer is
not the expected one.
"""
function _h1_precompile_workload()::Core.H1Server
    TCP = Core._H1_TCP
    return mktempdir() do dir
        file = joinpath(dir, "w.bin")
        # Over one 64 KiB chunk, so the streamed file is written in two.
        write(file, rand(UInt8, 70 * 1024))
        app = App()
        Core.Routing.urlpatterns(app, "", RouteDefinition[
            path("/w", _h1_workload_get; method = "GET"),
            path("/w", _h1_workload_post; method = "POST"),
            path("/file", (req::Request) -> Res.file(req, file; stream = true); method = "GET"),
            path("/sse", _h1_workload_sse; method = "GET"),
            path("/stream", _h1_workload_stream; method = "GET"),
            path("/ws", _h1_workload_ws; method = "WEBSOCKET"),
        ])
        server = _serve_h1(app; host = "127.0.0.1", port = 0, async = true, show_banner = false)
        try
            address = string("127.0.0.1:", server.port)
            client = TCP.connect("tcp", address; timeout_ns = _H1_WORKLOAD_DEADLINE_NS)
            try
                TCP.set_deadline!(client, Int64(time_ns()) + _H1_WORKLOAD_DEADLINE_NS)
                buf = UInt8[]
                host = "Host: localhost\r\n"
                write(client, "GET /w HTTP/1.1\r\n", host, "\r\n")
                _h1_workload_expect(_h1_workload_response!(client, buf), 200, "GET /w")
                write(client, "POST /w HTTP/1.1\r\n", host, "Content-Length: 5\r\n\r\nhello")
                _h1_workload_expect(_h1_workload_response!(client, buf), 200, "POST /w")
                write(client, "GET /file HTTP/1.1\r\n", host, "\r\n")
                _h1_workload_expect(_h1_workload_response!(client, buf), 200, "GET /file")
                write(client, "GET /sse HTTP/1.1\r\n", host, "\r\n")
                _h1_workload_expect(_h1_workload_response!(client, buf), 200, "GET /sse")
                write(client, "GET /stream HTTP/1.1\r\n", host, "Connection: close\r\n\r\n")
                _h1_workload_expect(_h1_workload_response!(client, buf), 200, "GET /stream")
            finally
                close(client)
            end
            ws = TCP.connect("tcp", address; timeout_ns = _H1_WORKLOAD_DEADLINE_NS)
            try
                TCP.set_deadline!(ws, Int64(time_ns()) + _H1_WORKLOAD_DEADLINE_NS)
                buf = UInt8[]
                write(ws, "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n",
                      "Connection: Upgrade\r\nSec-WebSocket-Key: ", _H1_WORKLOAD_WS_KEY,
                      "\r\nSec-WebSocket-Version: 13\r\n\r\n")
                _h1_workload_expect(_h1_workload_response!(ws, buf), 101, "the WebSocket handshake")
                write(ws, _h1_workload_frame(0x01, Vector{UInt8}(codeunits("hi"))))
                # The echo: an unmasked text frame of 2 bytes.
                _h1_workload_read_until!(b -> length(b) >= 4, ws, buf) && buf[1:4] == UInt8[0x81, 0x02, 0x68, 0x69] ||
                    error("Nitro precompile workload: the WebSocket message was not echoed")
                empty!(buf)
                write(ws, _h1_workload_frame(0x08, UInt8[0x03, 0xe8]))
                # The server's close frame, then the end of the connection.
                _h1_workload_read_until!(b -> false, ws, buf)
                !isempty(buf) && buf[1] == 0x88 ||
                    error("Nitro precompile workload: the WebSocket close was not answered")
            finally
                close(ws)
            end
        finally
            terminate(app)
        end
        server
    end
end

@compile_workload begin
    ctx = App()

    # ── GET → Res.json (no path params) ─────────────────────────────────
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/ping", (req::Request) -> Res.json(Dict("pong" => true)))
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/ping"); catch_errors=false)

    # ── A handler that polls for cancellation (#466) ────────────────────
    # The accessor and its lazily created state. The socket probe needs a real connection, so
    # an `internalrequest` cannot reach it; a polling handler compiles it on its first probe.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/cancel", (req::Request) -> Res.json(Dict("cancelled" => cancel_requested(req))))
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/cancel"); catch_errors=false)

    # ── GET with Int path param → Res.json ──────────────────────────────
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/items/<int:id>", (req::Request, id::Int) -> Res.json(Dict("id" => id)))
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/items/42"); catch_errors=false)

    # ── GET → Res.html / Res.send (the string-body builders) ────────────
    # `Res.html` and `Res.send` are the markup/text sinks every migrating app reaches
    # for (#28); both land in the same `format_response`/write path as `Res.json`.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/page", (req::Request) -> Res.html("<h1>ok</h1>")),
        path("/precompile/sheet", (req::Request) -> Res.send("a{}"; content_type="text/css")),
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/page"); catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/sheet"); catch_errors=false)

    # ── POST with JSON body → Res.status(201) ───────────────────────────
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/items", (req::Request) -> Res.status(201), method="POST")
    ])
    Core.internalrequest(
        ctx,
        precompile_request("POST", "/precompile/items"; headers = ["Content-Type" => "application/json"],
                           body = "{\"name\":\"test\"}");
        catch_errors=false,
    )

    # ── Route with per-route middleware → the compose / middleware-cache path ───
    # `compose` is installed unconditionally (#71), so the blocks above already exercise its
    # empty-table fast path (`snapshot` + `isempty` + the handler). THIS block is the
    # only one that gets past that check and reaches `_gethandler`, `genkey`,
    # `buildmiddleware`, `cache_chain!`, `cached_chain`, and the `RouteResolution` hand-off
    # (#80) — the blocks above compile only `_dispatch_resolved`'s fall-through branch, since
    # nothing stashes a resolution for them. Each `internalrequest` builds a fresh pipeline and
    # so a cold `ChainCache` (#255): every request here takes the miss + publish path, and the
    # hit path is the same `cached_chain` call returning early. Honest scope: only this generic
    # plumbing carries over — the composed chain itself specializes on the app's own
    # handler/middleware closure types, per the note at the end of this workload.
    precompile_mw = handle -> (req::Request -> handle(req))
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/cached", (req::Request) -> Res.json(Dict("cached" => true)),
             middleware = [precompile_mw])
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/cached"); catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/cached"); catch_errors=false)
    # The auto-HEAD every GET route gets (#277): a `DeclaredMethodHandler` leaf, keyed on `GET`
    # here. `"*"`, STREAM and WEBSOCKET leaves (#282) take the same `compose` branch.
    Core.internalrequest(ctx, Request("HEAD", "/precompile/cached"); catch_errors=false)

    # A request WITH per-call global middleware — the production shape: `serve(middleware=[...])`,
    # and every `revise=:lazy|:eager` session via `ReviseHandler`. Since #255 it takes the same
    # `compose` path as the requests above, so what is new here is only `normalize_middleware`
    # over a non-empty vector and a non-empty `globalmiddleware` fold.
    Core.internalrequest(ctx, Request("GET", "/precompile/cached");
                         middleware=[precompile_mw], catch_errors=false)

    # An unmatched request, with the table non-empty so it gets past the fast path: the only
    # branch #71 added that nothing above reaches. Returns a plain 404 `Response`; with
    # `catch_errors=false` nothing is thrown.
    Core.internalrequest(ctx, Request("GET", "/precompile/missing"); catch_errors=false)
    # A method mismatch: the `405` path, which walks the route tree for `Allow` (#281). The 404
    # above walks it too, to tell a true miss from a mismatch HTTP.jl reported as one.
    Core.internalrequest(ctx, Request("DELETE", "/precompile/cached"); catch_errors=false)

    # ── A static mount, end to end ──────────────────────────────────────────────
    #
    # Nothing above touches the file-serving stack at all (#41): not `mountable_files`, not
    # `mountfolder`, not `_route_encode`, not `mount_remainder`, not `servecontent`, and not the
    # router's `doublestar` branch — a mount is the only thing in Nitro that registers a `**`
    # route. A server whose main job is serving an SPA therefore paid full JIT latency on the very
    # first asset request, which is the *first page load*, after a package that was precompiled.
    #
    # This is cheap to warm because it goes through `internalrequest`, exactly like every block
    # above: no socket (the one live round trip, at the end, is for Nitro's own loop).
    #
    # The temp directory is created and removed INSIDE the workload. `@compile_workload` bodies run
    # in the precompile worker, which is the sanctioned place for this — a top-level `mktempdir`
    # would be a module-body side effect that never runs again when the cache is loaded.
    mktempdir() do dir
        write(joinpath(dir, "index.html"), "<!doctype html><title>precompile</title>")
        write(joinpath(dir, "app.js"), "console.log(1)")
        # A name that needs percent-encoding, so `_route_encode` and the decode side of
        # `mount_remainder` are both compiled rather than only the ASCII-clean fast paths.
        write(joinpath(dir, "café.txt"), "accented")

        staticfiles(ctx, dir, "precompile-static")
        # A hit, the bare mount route, an encoded name, and a miss — the four branches the mount
        # handler has.
        Core.internalrequest(ctx, Request("GET", "/precompile-static/app.js"); catch_errors=false)
        Core.internalrequest(ctx, Request("GET", "/precompile-static"); catch_errors=false)
        Core.internalrequest(ctx, Request("GET", "/precompile-static/caf%C3%A9.txt"); catch_errors=false)
        Core.internalrequest(ctx, Request("GET", "/precompile-static/none.txt"); catch_errors=false)
        # The conditional-GET short circuit (#40): a different `servecontent` exit than the 200s
        # above, and the one a warm client actually takes.
        Core.internalrequest(ctx, Request("GET", "/precompile-static/app.js",
                                          ["If-None-Match" => "W/\"x\""]); catch_errors=false)

        # `spafiles` shares the handler but takes the fallback branch, which is an SPA server's
        # hot path.
        spafiles(ctx, dir, "precompile-spa")
        Core.internalrequest(ctx, Request("GET", "/precompile-spa/deep/link"); catch_errors=false)
    end

    # ── The JSON return shapes handlers actually build (#242) ──────────────────────────
    #
    # Every `Res.json` above builds a CONCRETELY-typed dict: `Dict("pong" => true)` is a
    # `Dict{String,Bool}` and `Dict("id" => id)` a `Dict{String,Int}`. No application returns
    # those. A handler returns a mixed-value record — `Dict{String,Any}` — a vector of them, a
    # struct, or a NamedTuple, and JSON's writer specializes per container type, so none of
    # those were warmed by anything above. Measured on #242 — Julia 1.12, one shape per FRESH
    # process, which is the only honest way to read a time-to-first-request number — a first
    # request returning `Dict{String,Any}` cost 1.50s against 0.09s for the `Dict{String,Int}`
    # already covered. That 16x is the whole cost of the one miss, and closing it is the
    # cheapest win in the file: it now costs 0.18s.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/record/<int:id>", (req::Request, id::Int) ->
             Res.json(Dict{String,Any}("id" => id, "name" => "precompile", "ok" => true))),
        path("/precompile/records", (req::Request) ->
             Res.json([Dict{String,Any}("id" => i, "name" => "precompile") for i in 1:2])),
        path("/precompile/struct", (req::Request) -> Res.json(PrecompileRecord(1, "precompile"))),
        path("/precompile/namedtuple", (req::Request) -> Res.json((id = 1, name = "precompile"))),
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/record/1"); catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/records"); catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/struct"); catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/namedtuple"); catch_errors=false)

    # ── `Dict{Symbol,Any}` rows: what an ORM read returns (#921) ──────────────────────────
    #
    # PormG's `list(:dict)` hands rows back as `Dict{Symbol,Any}`, so an app that sends a read
    # through `Res.json` compiled JSON's writer for that key type on its first request: 145 ms for
    # a vector of rows and 101 ms for one row, in the #744 trace. Nothing in the type is
    # app-specific, so it is warmed here. The values are an `Int`, a `String` and a `nothing`, so
    # the dict is really `Any`-valued, as a row with a NULL column is. No PormG: the type is enough.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/symrecord/<int:id>", (req::Request, id::Int) ->
             Res.json(Dict{Symbol,Any}(:id => id, :name => "precompile", :note => nothing))),
        path("/precompile/symrecords", (req::Request) ->
             Res.json([Dict{Symbol,Any}(:id => i, :name => "precompile", :note => nothing) for i in 1:2])),
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/symrecord/1"); catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/symrecords"); catch_errors=false)

    # ── The typed extractors, which had NO coverage at all (#242) ──────────────────────
    #
    # `Json{T}`, `Query{T}`, `Path{T}` and `Form{T}` are the Spring Boot lineage and a headline
    # feature, and nothing above reached `extract`, `struct_builder`, or `validate`. On the same
    # fresh-process-per-shape basis as the block above, each kind cost 1.5–1.8s on first use and
    # now costs 0.37–0.49s. They are warmed here over one concrete `T`, which is what
    # specializes the generic binding machinery — the per-extractor `extract` methods, the
    # `bind_value` paths, `kw_construct`, and the `Res.json`-of-a-struct return. An application's
    # own `T` still pays its own `struct_builder` specialization, and since #537 that includes
    # running the generated binders for `T`'s fields; the shared plumbing no longer does, which
    # is the same honest split the middleware-cache block above documents.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/extract/query", (req::Request, q::Query{PrecompileRecord}) ->
             Res.json(q.payload)),
        path("/precompile/extract/path/<int:id>/<str:name>",
             (req::Request, p::Path{PrecompileRecord}) -> Res.json(p.payload)),
        path("/precompile/extract/json", (req::Request, j::Json{PrecompileRecord}) ->
             Res.json(j.payload), method="POST"),
        path("/precompile/extract/form", (req::Request, f::Form{PrecompileRecord}) ->
             Res.json(f.payload), method="POST"),
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/extract/query?id=1&name=p");
                         catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/extract/path/1/p"); catch_errors=false)
    Core.internalrequest(
        ctx,
        precompile_request("POST", "/precompile/extract/json";
                           headers = ["Content-Type" => "application/json"], body = "{\"id\":1,\"name\":\"p\"}");
        catch_errors=false,
    )
    Core.internalrequest(
        ctx,
        precompile_request("POST", "/precompile/extract/form";
                           headers = ["Content-Type" => "application/x-www-form-urlencoded"], body = "id=1&name=p");
        catch_errors=false,
    )

    # `Claims{T}` (#527) binds the verified claims `Dict` with `Json{T}`'s binder, over a source
    # type the JSON warm-up never reaches. The principal is put on the request by hand: a token
    # would also warm `jwt_validator`, which is not what this block is for.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/extract/claims", (req::Request, c::Claims{PrecompileRecord}) ->
             Res.json(c.payload)),
    ])
    let claims_req = Request("GET", "/precompile/extract/claims")
        claims_req.context[:auth_claims] = Principal(Dict{String, Any}("id" => 1, "name" => "p"))
        Core.internalrequest(ctx, claims_req; catch_errors=false)
    end

    # ── Second pass: the shapes still compiled on a fresh server's first request (#551) ─────────
    #
    # Measured over a socket, one shape per FRESH process (Julia 1.13.2, `-t 8`), as the excess
    # over a first-request floor of ~1.44 s that was HTTP.jl's own connection loop (the transport
    # block caches it since #827). Before -> after this block: `Cookie{T}` 345 -> 50 ms, `payload(req)`
    # 495 -> 55, `Files{FormFile}` 270 -> 40, `MultipartForm{T}` 400 -> 180, `url()` 175 -> 15.
    #
    # Measured and left out, because a workload cannot hold them: `Header{T}` and a `Query{T}`
    # request that omits a defaulted field (~250 ms each) cost the same with a workload route over
    # `PrecompileRecord`, so that time is the app's own `T`; likewise a `Json{T}` whose `T` nests
    # another `@kwdef` struct, and the `MultipartForm{T}` remainder above.
    #
    # POST bodies are built with `precompile_request`, which holds them as a socket's request does,
    # in a `Vector{UInt8}` (#921); see the typed-JSON block below.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/extract/cookie", (req::Request, sid::Cookie{String}) -> Res.send(sid.value)),
        path("/precompile/extract/files", (req::Request, file::Files{FormFile}) ->
             Res.send(file.payload.filename), method="POST"),
        path("/precompile/extract/upload", (req::Request, up::MultipartForm{PrecompileUpload}) ->
             Res.send(up.payload.category), method="POST"),
        path("/precompile/payload", (req::Request) -> Res.send(string(length(payload(req)))),
             method="POST"),
        path("/precompile/reverse", (req::Request) ->
             Res.send(Core.Routing.url(ctx, "precompile_item"; id = 7))),
        path("/precompile/named/<int:id>", (req::Request, id::Int) -> Res.status(204);
             name = "precompile_item"),
    ])
    Core.internalrequest(ctx, Request("GET", "/precompile/extract/cookie", ["Cookie" => "sid=p"]);
                         catch_errors=false)
    Core.internalrequest(ctx, precompile_request("POST", "/precompile/payload";
                                                 headers = ["Content-Type" => "application/x-www-form-urlencoded"],
                                                 body = "a=1"); catch_errors=false)
    Core.internalrequest(ctx, Request("GET", "/precompile/reverse"); catch_errors=false)
    let boundary = "precompileboundary"
        file_part = string("--", boundary, "\r\n",
                           "Content-Disposition: form-data; name=\"file\"; filename=\"p.txt\"\r\n",
                           "Content-Type: text/plain\r\n\r\ncontents\r\n")
        upload = string("--", boundary, "\r\n",
                        "Content-Disposition: form-data; name=\"category\"\r\n\r\np\r\n",
                        file_part, "--", boundary, "--\r\n")
        for (target, body) in (("/precompile/extract/files", string(file_part, "--", boundary, "--\r\n")),
                               ("/precompile/extract/upload", upload))
            Core.internalrequest(
                ctx,
                precompile_request("POST", target;
                                   headers = ["Content-Type" => "multipart/form-data; boundary=$boundary"], body);
                catch_errors=false,
            )
        end
    end

    # ── Typed JSON under Nitro's read style (#306) ──────────────────────────────────────
    #
    # Every typed parse of client JSON passes `NITRO_READ_STYLE` (it never interns a client
    # string as a `Symbol`), so JSON.jl's own precompiled default-style code no longer applies:
    # the style's specializations of JSON.jl's parser are Nitro's to cache. Without this block
    # the first `Json{Dict{String,Any}}` request in a fresh process took ~13 s, twice what it
    # took under the default style. Warmed over the three shapes typed JSON takes -- a dictionary,
    # a plain struct parsed whole, and one object of the body (`JsonFragment`) -- plus a body past
    # the depth bound, whose rejection path is its own compile.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/extract/jsondict", (req::Request, j::Json{Dict{String,Any}}) ->
             Res.json(j.payload), method="POST"),
        path("/precompile/extract/jsonplain", (req::Request, j::Json{PrecompilePlain}) ->
             Res.json(j.payload), method="POST"),
        path("/precompile/extract/fragment", (req::Request, record::JsonFragment{PrecompileRecord}) ->
             Res.json(record.payload), method="POST"),
    ])
    # The bodies are `Vector{UInt8}`, not `String`: the server's stream reader hands every request
    # over as a byte vector, and the body is parsed in place (#327), so a `String` body -- which
    # reaches the parser as `CodeUnits` -- would warm a specialization production never calls.
    # `precompile_request` makes that conversion, the same way for every block (#921).
    # Measured on `json_bind(Dict{String,Any}, ::Vector{UInt8})` alone: 7 s on the first request.
    for (target, body) in (
            ("/precompile/extract/json", "{\"id\":1,\"name\":\"p\"}"),
            ("/precompile/extract/jsondict", "{\"a\":1,\"b\":[1.5,\"x\"],\"c\":{\"d\":null}}"),
            ("/precompile/extract/jsondict", repeat("[", 600) * repeat("]", 600)),
            ("/precompile/extract/jsonplain", "{\"id\":1,\"score\":2.5}"),
            ("/precompile/extract/fragment", "{\"record\":{\"id\":1,\"name\":\"p\"}}"))
        Core.internalrequest(ctx, precompile_request("POST", target;
                                                     headers = ["Content-Type" => "application/json"], body))
    end

    # ── The error path, at the setting production actually runs (#242) ──────────────────
    #
    # Every block above passes `catch_errors=false`, but `catch_errors=true` is the default for
    # BOTH `internalrequest` and `serve()` — so `DefaultSerializer`'s catch branch, and the
    # 400-building code a failed bind reaches, were never executed and therefore never compiled.
    # A malformed body is the cheapest way in: `Json{PrecompileRecord}` cannot bind `"nope"` to
    # an `Int`, so the bind throws and the request lands on that branch as a 400.
    #
    # `name` is supplied even though it has a `@kwdef` default (which `Json{T}` honours since
    # #294), so the body's only fault is `id`'s type and the sentence above describes the
    # failure actually taken.
    #
    # The kwarg is omitted rather than written out because `catch_errors=true` is the default;
    # spelling it would compile the identical branch, so this is about matching how `serve()`
    # is really called, not about reaching different code.
    Core.internalrequest(
        ctx,
        precompile_request("POST", "/precompile/extract/json";
                           headers = ["Content-Type" => "application/json"], body = "{\"id\":\"nope\",\"name\":\"p\"}"),
    )

    # ── A middleware exception, caught by the pipeline's error boundary (#256) ────────────
    #
    # The block above reaches the SERIALIZER's catch. A throw out of middleware lands one layer
    # further out, in `ErrorBoundary`, whose catch branch calls `handlerequest(rethrow, …)` -- its
    # own method instance, reached by nothing else. Without this the first middleware failure in a
    # fresh process pays inference + codegen for it, on the request that is already failing.
    #
    # Built with `setupmiddleware` rather than `internalrequest` for `show_errors=false`:
    # `internalrequest` has no such kwarg, and the `@error` + backtrace it would otherwise print
    # would land in every precompile log. The branch compiled is identical either way.
    let boom = handler -> (req::Request -> error("precompile: middleware error boundary"))
        Core.setupmiddleware(ctx; middleware = [boom], show_errors = false)(
            Request("GET", "/precompile/ping"))
    end

    # ── The request-body parsers (#242) ────────────────────────────────────────────────
    #
    # `formdata` and `multipart` in `src/utilities/bodyparsers.jl`: an HTML form POST and a file
    # upload are the two shapes every app hits, and neither was reached above — the JSON POST
    # block goes through a different parser entirely. The multipart body is built inline rather
    # than read from disk — unlike the static-mount block above, which needs a real `mktempdir`,
    # nothing here requires one.
    Core.Routing.urlpatterns(ctx, "", RouteDefinition[
        path("/precompile/parse/form", (req::Request) ->
             Res.json(Dict{String,Any}("n" => length(formdata(req)))), method="POST"),
        path("/precompile/parse/multipart", (req::Request) ->
             Res.json(Dict{String,Any}("n" => length(multipart(req)))), method="POST"),
    ])
    # In the served type only (#921). Until then this loop also sent a `String` body, a
    # `Request{BytesBody{CodeUnits{…}}}`, to keep warm the `internalrequest` callers that build one.
    # That type is not what a socket delivers, and `internalrequest` sends it through the inference
    # barrier in `_run_pipeline`, so it is no longer warmed: a workload builds its requests with
    # `precompile_request`, as every block here does.
    Core.internalrequest(
        ctx,
        precompile_request("POST", "/precompile/parse/form";
                           headers = ["Content-Type" => "application/x-www-form-urlencoded"], body = "a=1&b=2");
        catch_errors=false,
    )
    let boundary = "precompileboundary"
        body = string(
            "--", boundary, "\r\n",
            "Content-Disposition: form-data; name=\"field\"\r\n\r\nvalue\r\n",
            "--", boundary, "\r\n",
            "Content-Disposition: form-data; name=\"file\"; filename=\"p.txt\"\r\n",
            "Content-Type: text/plain\r\n\r\ncontents\r\n",
            "--", boundary, "--\r\n")
        Core.internalrequest(
            ctx,
            precompile_request("POST", "/precompile/parse/multipart";
                               headers = ["Content-Type" => "multipart/form-data; boundary=$boundary"], body);
            catch_errors=false,
        )
    end

    # The transport layer (#450): `NitroStreamHandler` → the spawn → `stream_handler` → this
    # pipeline, for the listener a default `serve` builds, compiled by `_precompile_listener`
    # (src/core/lifecycle.jl). `_default_serve_listener` builds the types through the same function
    # `serve` does, so they are the types a default server really has (pinned by
    # test/precompilation_test.jl).
    #
    # Measured over a socket (`ACCESS_LOG=1 bench/socket/first_request.sh`, `-t 8`): without the
    # connection loop, the first `/plaintext` request to a fresh default server dropped from
    # ~2.4 s to ~1.5 s; with it (#827), on `main` at ec5625c9 (Julia 1.13.2, HTTP 2.13.5,
    # `-t 8,1`, `bench/juliac/app.jl`), from 1,462–1,469 ms to 10–12 ms. The loop costs ~0.9 s of
    # Nitro's precompile time and ~0.7 MB of pkgimage. It is named through HTTP's public
    # `precompile_server` since HTTP 2.15 (#868), which also covers the accept loop and the
    # HTTP/2 stream task; #827 named the private `_serve_conn!`.
    #
    # Only the DEFAULT shape benefits here, and `serve`'s flags do not leave it: every framework
    # layer is built whatever they say (#572), so `access_log` does not change the listener type,
    # and neither does a `LifecycleMiddleware` whose `middleware` is `identity`. User middleware
    # that wraps the handler does: that server has another listener type, which the app warms in
    # its own workload with `Nitro.precompile_server(app; …)`.
    let (listener, request_handler) = Core._default_serve_listener(ctx)
        Core._precompile_listener(listener, request_handler)
    end

    # Nitro's own HTTP/1.1 loop (#1021 step 7), for the same default shape: by signature first
    # (`_precompile_h1`, the accept, connection and request tasks and every body's write), then for
    # real over loopback (`_h1_precompile_workload`, above). The pipeline `_pipeline_for` builds is
    # the one `serve` hands the loop; test/precompilation_test.jl asserts the two agree. Before this,
    # a fresh process compiled the loop on its first requests: about 40 MiB of peak memory in #1029.
    Core._precompile_h1(typeof(Core._pipeline_for(ctx)))

    # A live round trip binds a real port, so it is held to two bounds. It runs only while Nitro's
    # own package image is built (`incremental == 1`), never when a JuliaC build loads Nitro from
    # source, where #1017's live-socket workload segfaulted. And every wait in it is bounded (the
    # client's deadline, `terminate`'s drain), so a server that stops answering costs an error, not a
    # hung build: the hang the NOTE here used to cite (a Reseau loopback deadlock, fixed in HTTP 2.3.0 /
    # Reseau 1.3.1) is why the deadline is there.
    #
    # A failure is caught and precompilation goes on: a sandbox without loopback must still install
    # Nitro, and what the round trip adds is warmth, which the signature pass above already gives in
    # part. test/precompile_h1_warmth_tests.jl is what notices the round trip stopping. The interrupt
    # is rethrown, so a Ctrl-C during `Pkg.precompile` still stops it (src/errors.jl's catch table).
    if Base.JLOptions().incremental == 1
        try
            Base.CoreLogging.with_logger(_h1_precompile_workload, Base.CoreLogging.NullLogger())
        catch err
            err isa InterruptException && rethrow()
            @debug "Nitro precompile: the HTTP/1.1 loop's live workload failed; its warmth is lost" exception = loggable(err)
        end
    end

    # The live round trip above is Nitro's own server only. HTTP.jl's listener (the block before
    # it) is still warmed by signature alone: its loop is HTTP.jl's code, compiled through
    # `HTTP.precompile_server` (#827, #868), and #1021 step 9 removes it.
    #
    # (Until #242 the NOTE that stood here also claimed the live path "is specialized on the user's specific
    # handler/middleware closure types ... so the first real network request recompiles them
    # regardless". Measurement did not support it: two structurally identical routes with
    # different anonymous closures cost ~0.43 s and ~0.014 s on their first requests. The
    # per-closure component is 14 ms; the rest is generic machinery a workload can cache.)
end
