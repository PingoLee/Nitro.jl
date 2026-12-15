"""
    Res

The response-building namespace for handlers. Every builder an application should reach
for lives here:

| Builder | Content-Type |
|---------|--------------|
| [`Res.json`](@ref) | `application/json`; a `Vector{UInt8}` is sent verbatim as pre-serialized JSON |
| [`Res.html`](@ref) | `text/html` — the framework's markup sink, escape first |
| [`Res.send`](@ref) | `text/plain` by default, or `content_type=`; a `Vector{UInt8}` gives `application/octet-stream` |
| [`Res.status`](@ref) | none — bare status code, empty body |
| [`Res.file`](@ref) | sniffed from the path; serves **inline** unless `disposition=`/`filename=` is given |
| [`Res.redirect`](@ref) | none — sets `Location`; **302** by default, `status=307` preserves method and body |
| [`Res.sse`](@ref) | `text/event-stream` — a long-lived Server-Sent Events stream, chunked and flushed per event |

`Res.sse` is the one builder whose body is **not** materialized when it returns: it hands back a
response whose body is an open [`SSEStream`](@ref) that a producer fills afterwards. That makes
it single-use — never cache or share an SSE response — and it is why it is the only builder with a
background task behind it. See the streaming tutorial for the shape. Its companion is
[`Res.pause`](@ref pause), the wait between two events that `terminate` wakes at once.

The bare names `text`, `json` and `binary` are *request body parsers*
(`Nitro.BodyParsers`), not response builders. One name, one direction.

Two other places build responses, neither of them for handler code. One is
`Nitro.Util.response`, which the Mustache and OteraEngine template extensions render through; it
**content-sniffs** unless the caller's `headers` or the template's `mime_type` set a
`Content-Type`. The other is `protobuf` in the ProtoBuf extension. Middleware and core also
construct fixed error and redirect responses directly.

Caller-supplied `headers` are applied **last** in every builder, so they override the
defaults, `Content-Type` included.
"""
module Res

using HTTP
using Dates: DateTime, unix2datetime
using MIMEs: MIME, mime_from_path, contenttype_from_mime
using SHA: sha256
import JSON
# The SSE producer is application code, so its failure is logged as `loggable(err)`, never the
# live exception (#648, the #613 rule).
using ..Errors: loggable, process_exiting
using ..Constants: FILE_STREAM_THRESHOLD
using ..Constants: REQUEST_SCOPE, NEVER_SHUTTING_DOWN, shutdown_started, _add_waiter!, _drop_waiter!

function apply_headers!(target::Union{HTTP.Response,HTTP.Headers}, headers)
    for header in headers
        HTTP.setheader(target, header)
    end
    return target
end

# HTTP.jl 2.8's keyword `Response` constructor normalizes and then copies both `headers` and
# `trailers` (`copy(mkheaders(...))`), so a builder that hands it nothing still pays for four header
# collections before `setheader` grows a fifth (#446). This calls the struct's field constructor
# with headers the caller already owns, and stores exactly what the keyword form stores for these
# two body types: the body as given, its byte count as `content_length`, HTTP/1.1, no reason. That
# couples it to `HTTP.Response`'s field order; `test/http_internals_contract_tests.jl` pins the
# order and checks every field against the keyword form.
function _new_response(status::Integer, headers::HTTP.Headers, body::Union{String,Vector{UInt8}})
    status < 0 && throw(ArgumentError("status must be >= 0"))
    return HTTP.Response{typeof(body)}(Int(status), "", headers, HTTP.Headers(), body,
                                       Int64(sizeof(body)), 0x01, 0x01, false,
                                       nothing, nothing, nothing, 0)
end

# One sized header collection: the builder's own header first, then the caller's, applied last
# with `setheader` so they replace it on a name collision -- the rule `apply_headers!` has always
# had on a built response.
function _builder_headers(default::Pair{String,String}, headers)
    h = HTTP.Headers(1 + length(headers))
    push!(h, default)
    return apply_headers!(h, headers)
end

# The caller's headers as one collection this response owns, read the way HTTP's constructors read
# them (`mkheaders`: pairs, 2-tuples or a Dict; adjacent duplicates joined, every `Set-Cookie`
# kept). For a builder that used to hand `headers` to `HTTP.Response(status, headers, body)`, which
# runs `copy(mkheaders(...))` on it and on an empty trailer set (#541). `mkheaders` returns an
# `HTTP.Headers` as is, so that one is copied: the caller's value is never the response's.
_owned_headers(headers) = headers isa HTTP.Headers ? copy(headers) : HTTP.mkheaders(headers)

# The `headers` default of every builder. A literal `[]` there is a fresh `Vector{Any}` per call
# (#541). Builders only iterate their `headers`; nothing may push to this one.
const NO_HEADERS = Pair{String,String}[]

"""
    content_disposition(filename, disposition) -> String

The `Content-Disposition` value for `filename`, per RFC 6266 — the same shape Express's
`content-disposition` package emits (#328).

`filename` is often a value the app did not choose — an upload's original name kept as metadata —
so it is treated as untrusted. Control characters are dropped, and `\\` and `"` are escaped inside
the quoted-string. Unescaped, a `"` closed the quote and let the name append parameters of its own:
`report.txt"; filename*=UTF-8''evil.html; x="` injected a `filename*`, which browsers prefer over
`filename`.

The quoted `filename=` is ASCII-only, with `?` standing in for anything else. A name that needed
that substitution also gets an RFC 5987 `filename*=UTF-8''…` carrying the real name, and so does
one containing a `%XX` sequence, which some browsers percent-decode in `filename=`. Any other
ASCII name produces exactly the header it always did.

`disposition` must be an RFC 7230 token (`attachment`, `inline`); anything else throws an
`ArgumentError`, since it is written into the header unquoted.
"""
function content_disposition(filename::AbstractString, disposition::String)
    occursin(DISPOSITION_TYPE, disposition) || throw(ArgumentError(
        "Res.file: `disposition` must be a token such as \"attachment\" or \"inline\""))
    clean = filter(!iscntrl, filename)
    fallback = map(c -> isascii(c) ? c : '?', clean)
    quoted = replace(fallback, '\\' => "\\\\", '"' => "\\\"")
    header = string(disposition, "; filename=\"", quoted, "\"")
    fallback == clean && !occursin(HEX_ESCAPE, clean) && return header
    return string(header, "; filename*=UTF-8''", rfc5987_encode(clean))
end

# `\A…\z`, not `^…$`: PCRE's `$` also matches before a final `\n`, which would let a raw LF
# into the unquoted header value.
const DISPOSITION_TYPE = r"\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z"
const HEX_ESCAPE = r"%[0-9A-Fa-f]{2}"

# RFC 5987 `attr-char`: the bytes an `ext-value` carries literally. Everything else, including
# every byte of a multi-byte UTF-8 sequence, is percent-encoded.
is_attr_char(b::UInt8) = UInt8('a') <= b <= UInt8('z') || UInt8('A') <= b <= UInt8('Z') ||
    UInt8('0') <= b <= UInt8('9') || b in codeunits("!#\$&+-.^_`|~")

function rfc5987_encode(s::AbstractString)
    io = IOBuffer()
    for b in codeunits(s)
        is_attr_char(b) ? write(io, b) : print(io, '%', uppercase(string(b, base = 16, pad = 2)))
    end
    return String(take!(io))
end

"""
    file_content_type(path) -> String

The `Content-Type` a file is served with: its MIME type by extension, or
`application/octet-stream`. Shared with the static mounts so a mounted file and a
`Res.file` of the same path never disagree.

Deliberately `MIMEs.mime_from_path` rather than HTTP.jl's own table, which covers 21
extensions to MIMEs' several hundred.
"""
file_content_type(path::AbstractString)::String =
    mime_from_path(path, MIME"application/octet-stream"()) |> contenttype_from_mime

"""
    file_validators(path; etag = :weak_stat, bytes = nothing) -> (etag, modtime)

The cache validators for a file: an `ETag` string (or `nothing`) and a `Last-Modified`
`DateTime` (or `nothing`).

`etag` selects the strategy:

| Value | Tag | Cost |
|---|---|---|
| `:weak_stat` (default) | `W/"<size>-<mtime>"` | free — reuses the `stat` already taken |
| `:strong` | `"<sha256 of the body>"` | hashes the whole body |
| `nothing` | none emitted | — |
| a `String` | used verbatim | — |

**`:weak_stat` is the default on purpose.** A strong tag means hashing every byte, which for
a mount is paid once per file at startup — fine for a small `dist/`, a visible pause for a
folder of media. Size-plus-mtime is what Go's `net/http` and nginx both use by default, and a
weak tag is *exactly* as good for `If-None-Match`, which compares weakly. Strong tags matter
for `If-Range` and `If-Match`, so `:strong` is there when you want resumable downloads to be
airtight.

A weak tag is correct even when the bytes were captured at mount time and the file has since
changed on disk: the tag describes what is being served, and what is being served is the
snapshot.
"""
function file_validators(path::AbstractString; etag = :weak_stat, bytes = nothing)
    st = stat(path)
    modtime = unix2datetime(st.mtime)
    tag = if etag === nothing
        nothing
    elseif etag === :weak_stat
        # `sizeof(bytes)` when the caller has the body, `st.size` only when it does not. A
        # `loadfile` decides the body, so the file's own size is not the representation's size —
        # the same rule `Res.file` applies to `Content-Length` (#92). Using `st.size` here would
        # emit a validator for a representation that was never sent.
        size = bytes === nothing ? st.size : sizeof(bytes)
        string("W/\"", size, "-", round(Int64, st.mtime), "\"")
    elseif etag === :strong
        body = bytes === nothing ? read(path) : bytes
        string("\"", bytes2hex(sha256(body)), "\"")
    elseif etag isa AbstractString
        String(etag)
    else
        throw(ArgumentError("Res.file: `etag` must be :weak_stat, :strong, a String, or nothing — got $(repr(etag))"))
    end
    return tag, modtime
end

"""
    adopt_stream_io!(response, io) -> response

Hand ownership of `io` to a streaming response body, or close it when there is no body.

`HTTP.servecontent(req, ::IO)` builds its streaming body with `owns_io = false`, because it does
not know whether the caller wants the handle back. HTTP's own `servefile` then claims it through a
private helper; this is that step, done without naming the private body type — the field is set
only if it exists, which is exactly the condition under which a body will be drained.

**The `else` branch is not defensive padding.** A `304`, `412` or `416` carries *no* body, so
nothing will ever drain it and the handle would leak until finalization. Under load that is an
unbounded file-descriptor leak in precisely the common case: a client that already has the file
cached.
"""
function adopt_stream_io!(response::HTTP.Response, io::IO)
    body = response.body
    if body isa HTTP.AbstractBody && hasfield(typeof(body), :owns_io)
        body.owns_io = true
    else
        close(io)
    end
    return response
end

"""
    SeekableFileBody{I<:IO}

A file's bytes, or one range of them, read as the response is written: `remaining` bytes from `io`'s
current position. `owns_io` says whether closing the body closes `io`. Reading it to the end closes
it, as HTTP.jl's `_SeekableResponseBody` does (ported from HTTP 2.16's `src/http_server_files.jl`,
MIT, notice in LICENSE.md).

The body of every streamed file Nitro serves since #1021 step 4 (`Types.StreamedFileBody` is
`SeekableFileBody{IOStream}`): a mount's file over its `stream_threshold` and `Res.file(req, path)`
streamed, through `adopt_file_body`. It replaced HTTP.jl's
private `_SeekableResponseBody`, so Nitro names no private body type of HTTP.jl's for files.
"""
mutable struct SeekableFileBody{I<:IO} <: HTTP.AbstractBody
    io::I
    remaining::Int64
    owns_io::Bool
    @atomic closed::Bool
end

HTTP.body_closed(body::SeekableFileBody)::Bool = @atomic :acquire body.closed

function HTTP.body_read!(body::SeekableFileBody, dst::Vector{UInt8})::Int
    HTTP.body_closed(body) && return 0
    isempty(dst) && return 0
    if body.remaining <= 0
        HTTP.body_close!(body)
        return 0
    end
    n = readbytes!(body.io, dst, Int(min(Int64(length(dst)), body.remaining)))
    body.remaining -= n
    (n == 0 || body.remaining <= 0) && HTTP.body_close!(body)
    return n
end

function HTTP.body_close!(body::SeekableFileBody)::Nothing
    # One closer wins, so two concurrent closes never both close the handle.
    (@atomicswap body.closed = true) && return nothing
    if body.owns_io
        try
            close(body.io)
        catch err
            err isa InterruptException && rethrow()
        end
    end
    return nothing
end

"""
    adopt_file_body(response, io::IOStream) -> response

`HTTP.servecontent(req, io)`'s answer for a file, with the file handle handed over: a `200` or `206`
gets Nitro's own `SeekableFileBody` in place of HTTP.jl's
private body, owning `io`, so the handle is closed once the body is drained or released; a `304`,
`412` or `416` carries no body, and `io` is closed at once (`adopt_stream_io!`'s rule).

`servecontent` still decides everything else: the preconditions, the range, the headers, the status
and the length. Only the body object changes, and it reads the same bytes: the whole file from its
start for a `200`, `content_length` bytes from the start its `Content-Range` names for a `206`. The
response is rebuilt field for field around it (its headers are `servecontent`'s own, freshly built
for this call, so nothing is shared with another response), since `HTTP.Response{B}` cannot change
`B`. test/filebody_tests.jl holds the result to `servecontent`'s, byte for byte, for every
precondition and range.
"""
function adopt_file_body(response::HTTP.Response, io::IOStream)
    body = response.body
    if !(body isa HTTP.AbstractBody) || body isa HTTP.EmptyBody || body isa HTTP.BytesBody
        close(io)
        return response
    end
    remaining = Int64(response.content_length)
    if response.status == 206
        seek(io, _content_range_start(HTTP.header(response, "Content-Range")))
    else
        seekstart(io)
    end
    fb = SeekableFileBody{IOStream}(io, remaining, true, false)
    return HTTP.Response{SeekableFileBody{IOStream}}(response.status, response.reason, response.headers,
        response.trailers, fb, response.content_length, response.proto_major, response.proto_minor,
        response.close, response.request, response.request_url, response.previous, response.redirect_count)
end

# The first byte of a `206`'s `Content-Range: bytes <first>-<last>/<total>`, as `servecontent` writes it.
function _content_range_start(value::AbstractString)::Int64
    startswith(value, "bytes ") || throw(ArgumentError("not a byte Content-Range: $(repr(value))"))
    dash = findfirst(isequal('-'), value)
    dash === nothing && throw(ArgumentError("not a byte Content-Range: $(repr(value))"))
    return parse(Int64, SubString(value, 7, prevind(value, dash)))
end

"""
    json(data; status=200, headers=[])

Return an HTTP.Response with the provided data serialized to JSON and the Content-Type header set to application/json.
"""
function json(data; status::Int=200, headers::Vector=NO_HEADERS)
    return _new_response(status, _builder_headers("Content-Type" => "application/json; charset=utf-8", headers),
                         JSON.json(data))
end

"""
    json(data::Vector{UInt8}; status=200, headers=[])

Return an HTTP.Response for a body that is *already* serialized JSON. The bytes are sent
verbatim — passing them through `JSON.json` would re-encode them as an array of integers.
"""
function json(data::Vector{UInt8}; status::Int=200, headers::Vector=NO_HEADERS)
    return _new_response(status, _builder_headers("Content-Type" => "application/json; charset=utf-8", headers),
                         data)
end

"""
    html(content::String; status=200, headers=[])

Return an HTTP.Response with the Content-Type header set to text/html.

Security: this is the framework's markup sink. Everything else defaults to a non-markup
content type, and a raw `String` returned from a handler is served as text/plain without
content-sniffing. Escape user-influenced data before it reaches here, always.
"""
function html(content::String; status::Int=200, headers::Vector=NO_HEADERS)
    return _new_response(status, _builder_headers("Content-Type" => "text/html; charset=utf-8", headers),
                         content)
end

"""
    status(code::Int; headers=[])

Return an empty HTTP.Response with the specified status code.
"""
function status(code::Int; headers::Vector=NO_HEADERS)
    return _new_response(code, apply_headers!(HTTP.Headers(length(headers)), headers), "")
end

"""
    send(body::String; status=200, headers=[], content_type="text/plain; charset=utf-8")

Return an HTTP.Response with the provided string body. Defaults to text/plain; pass
`content_type` for any other textual type (`"text/css"`, `"application/xml"`, …).

Security: `content_type` makes this an opt-in markup sink — `send(x; content_type="text/html")`
is exactly as dangerous as `html(x)`. Escape user-influenced data first.
"""
function send(body::String; status::Int=200, headers::Vector=NO_HEADERS, content_type::String="text/plain; charset=utf-8")
    return _new_response(status, _builder_headers("Content-Type" => content_type, headers), body)
end

"""
    send(body::Vector{UInt8}; status=200, headers=[], content_type="application/octet-stream")

Return an HTTP.Response for a raw byte body. Defaults to application/octet-stream.
"""
function send(body::Vector{UInt8}; status::Int=200, headers::Vector=NO_HEADERS, content_type::String="application/octet-stream")
    return _new_response(status, _builder_headers("Content-Type" => content_type, headers), body)
end

"""
    file(path; status=200, headers=[], filename=nothing, disposition=nothing, loadfile=nothing)

Return an HTTP.Response for a file, setting Content-Type from the path's MIME type and
Content-Length from the body actually sent.

`Content-Disposition` is **opt-in**: it is emitted only when `disposition` or `filename` is
given, so a plain `file(path)` serves inline — which is what static mounts need. Pass
`disposition="attachment"` to force a download. Supplying `filename` alone implies
`"attachment"`.

`filename` may be untrusted — an upload's original name, say. It is escaped for the header, not
interpolated: control characters are dropped, `"` and `\\` are escaped, and a non-ASCII name is
sent as an ASCII `filename=` fallback plus an RFC 5987 `filename*=UTF-8''…` with the real name.

Custom headers are applied last and may override defaults.
"""
function file(path::String; status::Int=200, headers::Vector=NO_HEADERS, filename=nothing,
              disposition::Union{Nothing,String}=nothing, loadfile=nothing)
    body = isnothing(loadfile) ? read(path) : _loaded_body(loadfile(path))
    content_type = mime_from_path(path, MIME"application/octet-stream"()) |> contenttype_from_mime

    h = HTTP.Headers(3 + length(headers))
    push!(h, "Content-Type" => content_type)
    # `sizeof`, not `length`: a `loadfile` returning a String makes `length` a *character* count.
    push!(h, "Content-Length" => string(sizeof(body)))
    # An empty `disposition` means the same as `nothing`; emitting it would produce a
    # malformed `Content-Disposition: ; filename="..."`.
    wanted = isnothing(disposition) || isempty(disposition) ? nothing : disposition
    if !isnothing(wanted) || !isnothing(filename)
        resolved_filename = isnothing(filename) ? basename(path) : filename
        push!(h, "Content-Disposition" =>
            content_disposition(resolved_filename, something(wanted, "attachment")))
    end
    apply_headers!(h, headers)
    return _file_response(status, h, body)
end

# What a `loadfile` returns, as one of the two bodies `Types.with_response` lists for this builder:
# a `Vector{UInt8}` or a `String` as is, any other byte array or string copied once into one. A
# `codeunits` or a view of a buffer would otherwise make a body type a trimmed image refuses
# (docs/design/juliac-trim.md §3.7). Anything else is passed on, to HTTP's keyword form below.
_loaded_body(body::Union{String,Vector{UInt8}}) = body
_loaded_body(body::AbstractVector{UInt8}) = Vector{UInt8}(body)
_loaded_body(body::AbstractString) = String(body)
_loaded_body(body) = body

# `read` gives bytes and a `loadfile` usually gives bytes or a String: those take the field
# constructor (#541). Any other body keeps HTTP's keyword form, which knows how to wrap it.
_file_response(status, h::HTTP.Headers, body::Union{String,Vector{UInt8}}) = _new_response(status, h, body)
_file_response(status, h::HTTP.Headers, body) = HTTP.Response(status; body = body, headers = h)

"""
    file(req, path; headers=[], filename=nothing, disposition=nothing, loadfile=nothing,
         etag=:weak_stat, cache_control=nothing, allow_ranges=true, stream=nothing)

Serve a file **for a specific request**, with conditional-GET and byte-range handling.

This is the request-aware sibling of [`file(path)`](@ref). Because it can see the request's
headers it can answer `304 Not Modified` instead of resending a body, and `206 Partial
Content` for a `Range` — neither of which a builder without a request can do. It emits
`ETag`, `Last-Modified` and `Accept-Ranges`, and returns `304`, `412` or `416` when the
preconditions call for it.

| Kwarg | Effect |
|---|---|
| `etag` | `:weak_stat` (default), `:strong`, a `String`, or `nothing` — see `Nitro.Res.file_validators` |
| `cache_control` | emitted verbatim when given. **No default**: a `max-age` guessed on your behalf is wrong more often than it is right |
| `allow_ranges` | `false` suppresses `Accept-Ranges` and serves the whole body |
| `loadfile` | as in [`file(path)`](@ref) — decides the body, and therefore the validators |
| `stream` | `nothing` (default) streams a file over 8 MiB; `true` always sends the file in 64 KiB chunks, `false` always reads it whole |

**A large file is streamed by default**, above the same 8 MiB threshold the static mounts use
(`stream_threshold`). A buffered read puts the whole file in memory before the first byte goes
out, so N concurrent downloads of an N-gigabyte file need N× that resident, and the read is one
blocking call that holds its thread and delays every garbage collection until it returns (#588
measured 43–66 ms per collection for a 100 MiB file). A streamed body bounds memory by the chunk
buffer regardless of file size or concurrency, and gives its thread up whenever the client is
slower than the server. The trade is that a streamed response is **single-use** — it is a cursor
over an open file, not a buffer — so it can never be cached or shared.

The default stays buffered when `loadfile` is given (it produces the body in memory) or
`etag = :strong` is (a strong tag hashes the whole body): those are what streaming avoids, so
`stream = true` with either of them is refused. Pass `stream = false` to keep a large file's
response reusable.

`Content-Disposition` is opt-in exactly as in [`file(path)`](@ref), and caller `headers` are
applied last so they override anything computed here.

The protocol work is `HTTP.servecontent`, which is HTTP.jl **public** API. Nitro does not
hand-roll the precondition table: weak-versus-strong tag comparison, the order `If-Match` /
`If-Unmodified-Since` / `If-None-Match` / `If-Modified-Since` must be evaluated in, and which
headers a `304` may carry are all places where a plausible implementation is subtly wrong.

```julia
path("/reports/<int:id>.csv", function (req::HTTP.Request, id::Int)
    Res.file(req, report_path(id); disposition = "attachment")
end)
```
"""
function file(req::HTTP.Request, path::String; headers::Vector=NO_HEADERS, filename=nothing,
              disposition::Union{Nothing,String}=nothing, loadfile=nothing,
              etag = :weak_stat, cache_control::Union{Nothing,AbstractString}=nothing,
              allow_ranges::Bool=true, stream::Union{Bool,Nothing}=nothing)
    if stream === true && !isnothing(loadfile)
        throw(ArgumentError("Res.file: `stream=true` and `loadfile` are mutually exclusive — `loadfile` produces the whole body in memory, which is what streaming avoids"))
    end
    if stream === true && etag === :strong
        throw(ArgumentError("Res.file: `stream=true` and `etag=:strong` are mutually exclusive — a strong tag hashes the whole body, which is what streaming avoids. Use `:weak_stat`, or pass a tag you computed yourself"))
    end
    # The default streams only what it can: `loadfile` and a strong tag both need the whole body,
    # so they keep the buffered read instead of throwing. A missing file has `filesize` 0 and
    # reaches `read`, which reports it as before.
    streamed = stream === nothing ?
        (isnothing(loadfile) && etag !== :strong && filesize(path) > FILE_STREAM_THRESHOLD) :
        stream

    # An `HTTP.Headers`, which `servecontent`'s `mkheaders` takes as is: a `Vector` of pairs would
    # be converted into one first (#549). Built per call, never shared — `servecontent` copies it
    # today, but that is its business, not a contract to lean on.
    extra = HTTP.Headers(2)
    if !isnothing(cache_control)
        push!(extra, "Cache-Control" => String(cache_control))
    end
    # Same opt-in rule as the request-less builder: an empty `disposition` means the same as
    # `nothing`, and emitting it would produce a malformed `Content-Disposition: ; filename=…`.
    wanted = isnothing(disposition) || isempty(disposition) ? nothing : disposition
    if !isnothing(wanted) || !isnothing(filename)
        resolved_filename = isnothing(filename) ? basename(path) : filename
        push!(extra, "Content-Disposition" =>
            content_disposition(resolved_filename, something(wanted, "attachment")))
    end

    # No `name =` below: `servecontent` reads it only when `content_type` is missing, and
    # `file_content_type` always returns one (#549).
    if streamed
        io = open(path, "r")
        try
            tag, modtime = file_validators(path; etag = etag)
            resp = HTTP.servecontent(req, io; modtime = modtime,
                                     content_type = file_content_type(path), etag = tag,
                                     headers = extra, allow_ranges = allow_ranges)
            # Nitro's own file body, owning the handle (#1021 step 4); no body closes it.
            return apply_headers!(adopt_file_body(resp, io), headers)
        catch
            close(io)
            rethrow()
        end
    end

    body = isnothing(loadfile) ? read(path) : loadfile(path)
    # A `Vector{UInt8}` as is; any other byte array, or a string, copied once into one, so the
    # response's body is the `BytesBody{Vector{UInt8}}` `Types.with_response` lists.
    source = body isa Vector{UInt8} ? body :
             Vector{UInt8}(body isa AbstractVector{UInt8} ? body : codeunits(body))
    # When `loadfile` decided the body, the file's own size is not the body's size, so the
    # validators must describe what is being sent (#92's rule, one layer up).
    tag, modtime = file_validators(path; etag = etag, bytes = source)
    resp = HTTP.servecontent(req, source; modtime = modtime,
                             content_type = file_content_type(path), etag = tag,
                             headers = extra, allow_ranges = allow_ranges)
    return apply_headers!(resp, headers)
end

"""
    redirect(url; status=302, headers=[])

Return an HTTP redirect response with the Location header set. Pass `status=307` to
preserve the request method and body.
"""
function redirect(url::String; status::Int=302, headers::Vector=NO_HEADERS)
    return _new_response(status, _builder_headers("Location" => url, headers), "")
end


"""
Default ceiling, in bytes, on **one serialized SSE event**: an [`SSEStream`](@ref)'s `max_len`.

16 MiB, HTTP.jl's own `SSEStream` default, which Nitro's stream kept when it replaced it (#1049
step 4).

This caps a single event, **not** the stream's buffer. See [`sse`](@ref) on pacing.
"""
const SSE_MAX_EVENT_BYTES = 16 * 1024 * 1024

# Is `err` a write that failed because the SSE stream was already closed?
#
# The bare shape is `Base.IOError`, which is what a closed `Base.BufferStream` raises — measured
# both for a stream closed before the write and one closed during a blocked write. But a producer
# that fans its writes out over tasks (`@sync` + `Threads.@spawn`, a perfectly reasonable shape for
# one that multiplexes several sources) gets that wrapped: `CompositeException` →
# `TaskFailedException` → `IOError`. Classifying the wrapper as "not a disconnect" would log an
# error for every departing client, which is the noise this classification exists to prevent.
#
# Bounded depth rather than a `while true`: these wrappers nest at most a couple of levels in
# practice, and a fixed bound cannot be walked into a cycle by an exception type that holds itself.
function _is_closed_stream_error(err, depth::Int = 0)::Bool
    err isa Base.IOError && return true
    depth >= 4 && return false
    if err isa CompositeException
        # `any`, not `first`: a fan-out can fail on several tasks and only one needs to be the
        # disconnect for the rest to be its consequence.
        return any(e -> _is_closed_stream_error(e, depth + 1), err.exceptions)
    end
    err isa TaskFailedException && return _is_closed_stream_error(err.task.result, depth + 1)
    return false
end

"""
    sse(; status=200, headers=[], max_len=SSE_MAX_EVENT_BYTES) -> HTTP.Response
    sse(producer; status=200, headers=[], max_len=SSE_MAX_EVENT_BYTES) -> HTTP.Response

Return a Server-Sent Events response: `Content-Type: text/event-stream`, `Cache-Control: no-cache`,
`X-Accel-Buffering: no`, no `Content-Length`, and `Transfer-Encoding: chunked` — one chunk per
event, flushed as it is written.

The body is an [`SSEStream`](@ref). Write [`SSEEvent`](@ref) values to it (`SSEEvent` is exported,
so `using Nitro` is enough) and **close it to end the response**.

The `producer` form is the usual one: Nitro runs it on its own task, closes the stream when it
returns, and treats a client disconnect as a normal ending rather than an error.

```julia
function ticks(req)
    return Res.sse() do events
        for i in 1:10
            write(events, SSEEvent(string(i); event = "tick", id = string(i)))
            Res.pause(events, 1) || break    # the client hung up, or the server is stopping
        end
    end
end

path("/events", ticks; method = "GET")
```

The argument-less form hands the response back with the stream still open, for a caller that wants
to own the producing task itself. Closing it is then **your** responsibility.

A response that carries no body — a `HEAD` request, or a `status` of 1xx, 204 or 304 — sends the
head only. Nitro closes the stream without reading it, so a producer that checks `isopen(events)`
stops at its next check.

# A real response

`Res.sse` returns an ordinary `HTTP.Response`, so the whole middleware chain applies to an event
stream exactly as it does to JSON: `Cors`, `SecurityHeaders` and a session `Set-Cookie` are all
there. For a byte stream without the event framing, use [`stream`](@ref).

# Pacing, and what `max_len` does not cover

`max_len` caps one serialized event. The events the client has not read yet are bounded only
loosely: past four times `max_len` (64 MiB at the default), and never under 16 MiB, the next
`write` closes the stream and throws `IOError`, as it does once the client has gone (HTTP.jl
2.12). So a producer that writes far faster than the client reads holds that much in memory and
then fails. Pace the producer (as the loop above does) and check `isopen(events)` each iteration;
that check is also how a disconnected client stops the work rather than merely stopping the writes.
[`Res.pause`](@ref pause) makes it for you between events.

# Keeping the connection alive

Nitro sets none of HTTP.jl's read/write/idle timeouts, so nothing here closes an idle stream — but
proxies do. Emit a periodic event (`SSEEvent(""; event = "ping")`) if your stream can be quiet for
longer than the proxy's idle timeout, and see the reverse-proxy guide: nginx buffers proxied
responses by default, which `X-Accel-Buffering: no` asks it not to do for this route.

# Shutdown

A long-lived stream is **always cut at `serve(shutdown_timeout = …)`** — the graceful drain cannot
wait out a handler that holds its connection for its whole lifetime. A producer parked in `write`
unwinds as soon as the socket is torn down; one parked on a `sleep` or a `Channel` does not, and
outlives `terminate` until it next wakes. Wait with [`Res.pause`](@ref pause) instead, which
`terminate` wakes at once:

```julia
function pings(req)
    return Res.sse() do events
        while Res.pause(events, 15)
            write(events, SSEEvent(""; event = "ping"))
        end
    end
end
```

The producer then ends with the server run that served it, not up to fifteen seconds later. Do not
poll `cancel_requested(req)` from the producer instead: it runs on a task of its own, and that
accessor reads `req.context`, which only the handler's task may do.

A producer still parked in `sleep` when the process **exits** is woken by the exit itself: Julia
finalizes every `Timer`, and the `sleep` then throws `EOFError`. Nitro treats that as the end of the stream, not
as a failed producer: it closes the stream and logs nothing. See
[`terminate`](@ref Nitro.terminate).

Caller-supplied `headers` are applied last, so they override the defaults above — a
`Cache-Control` you pass wins.
"""
function sse(; status::Int=200, headers::Vector=NO_HEADERS, max_len::Integer=SSE_MAX_EVENT_BYTES)
    events = SSEStream(; max_len = max_len)
    status < 0 && throw(ArgumentError("status must be >= 0"))
    h = HTTP.Headers(3 + length(headers))
    push!(h, "Content-Type" => "text/event-stream")
    push!(h, "Cache-Control" => "no-cache")
    # Nitro's one addition to HTTP.jl's SSE header set. nginx buffers a proxied response by default,
    # and an event stream that arrives in one lump at the end is indistinguishable from a hung
    # endpoint — so the hint ships with the builder rather than being left to every deployment.
    push!(h, "X-Accel-Buffering" => "no")
    # Caller headers last, so they replace a default of the same name.
    apply_headers!(h, headers)
    # No length (`-1`): the stream is framed chunked, one chunk per event.
    return HTTP.Response{SSEStream}(status, "", h, HTTP.Headers(), events, Int64(-1), 0x01, 0x01,
                                    false, nothing, nothing, nothing, 0)
end

function sse(producer::Function; status::Int=200, headers::Vector=NO_HEADERS,
             max_len::Integer=SSE_MAX_EVENT_BYTES)
    # Built through the method above, so caller headers apply last, as in every `Res` builder, and
    # a client disconnect is the producer's normal ending (`_run_sse_producer`).
    response = sse(; status = status, headers = headers, max_len = max_len)
    events = response.body::SSEStream
    # Spawned, not sticky: the producer runs for the connection's whole life and must not pin the
    # thread that served the request. Same reasoning as the loop's per-request task
    # (`H1RequestTask`, src/core/h1server.jl) and the janitor discipline (src/middleware/janitor.jl).
    errormonitor(Threads.@spawn _run_sse_producer(producer, events))
    return response
end

# ── Res.stream: a response whose body a producer writes (#1021 step 6) ──────────────────────────

"""
    STREAM_MAX_WRITE_BYTES

The default `max_len` of [`stream`](@ref): the most one `write` to its body may carry, 16 MiB.
"""
const STREAM_MAX_WRITE_BYTES = 16 * 1024 * 1024

"""
    Res.ByteStream

The body of a [`stream`](@ref) response: what its producer writes to. `write(body, bytes)` (or a
string) queues bytes for the client, `isopen(body)` says whether the client can still receive them,
and `close(body)` ends the response. Its fields are not API.

Like `Res.sse`'s `SSEStream`, without the event framing. The bytes the client has not read yet are
bounded: past four times `max_len`, and never under 16 MiB, the next `write` closes the body and
throws `IOError`, as it does once the client has gone.
"""
mutable struct ByteStream <: HTTP.AbstractBody
    const buffer::Base.BufferStream
    const lock::ReentrantLock
    const max_len::Int
end

function ByteStream(; max_len::Integer = STREAM_MAX_WRITE_BYTES)
    max_len > 0 || throw(ArgumentError("max_len must be > 0"))
    return ByteStream(Base.BufferStream(), ReentrantLock(), Int(max_len))
end

Base.isopen(body::ByteStream)::Bool = isopen(body.buffer)
Base.close(body::ByteStream) = (close(body.buffer); nothing)
Base.flush(::ByteStream) = nothing
HTTP.body_closed(body::ByteStream)::Bool = !isopen(body)
HTTP.body_close!(body::ByteStream) = (close(body); nothing)

# As `SSEStream`'s: return as soon as any bytes are queued, so a write reaches the client at once,
# and `0` once the body is closed and drained, which ends the response.
function HTTP.body_read!(body::ByteStream, dst::Vector{UInt8})::Int
    isempty(dst) && return 0
    buf = body.buffer
    eof(buf) && return 0
    return readbytes!(buf, dst, min(bytesavailable(buf), length(dst)))
end

function Base.write(body::ByteStream, bytes::AbstractVector{UInt8})::Int
    n = length(bytes)
    n <= body.max_len || throw(ArgumentError("Res.stream: one write of $(n) bytes exceeds max_len"))
    return _queue!(body, bytes, "Res.stream")
end

# Queue `bytes` for the client, whole, under the body's lock: `Res.stream`'s writes and `Res.sse`'s
# events (`SSEStream`, which is built on this body). `who` names the builder in the two refusals.
function _queue!(body::ByteStream, bytes::AbstractVector{UInt8}, who::String)::Int
    n = length(bytes)
    return lock(body.lock) do
        isopen(body.buffer) || throw(Base.IOError(string(who, ": the stream is closed"), 0))
        # A client that stops reading must not make the server keep every write. The floor keeps a
        # burst of small writes from tripping a small `max_len`; a `max_len` too large for
        # `4 * max_len` to fit an `Int` means no cap.
        waiting = bytesavailable(body.buffer)
        cap = body.max_len > typemax(Int) ÷ 4 ? typemax(Int) : 4 * body.max_len
        if waiting + n > max(cap, STREAM_MAX_WRITE_BYTES)
            close(body.buffer)
            throw(Base.IOError(string(who, " client is not reading: ", waiting, " bytes are waiting"), 0))
        end
        write(body.buffer, bytes)
    end
end
Base.write(body::ByteStream, s::Union{String, SubString{String}})::Int = write(body, codeunits(s))
Base.write(body::ByteStream, b::UInt8)::Int = write(body, UInt8[b])

# ── Server-Sent Events: the event and the stream (#1049 step 4) ─────────────────────────────────
#
# Nitro's own since #1049 step 4, in place of HTTP.jl's `SSEEvent` and `SSEStream`. The frame is
# HTTP.jl 2.16's (`src/http_sse.jl`, MIT, notice in LICENSE.md), byte for byte:
# test/sse_differential_tests.jl holds `write(::SSEStream, ::SSEEvent)` to HTTP.jl's on an event
# corpus, and the constructor's refusals to its. The event drops HTTP.jl's `fields`, the parsed
# fields of an event a *client* received, which a server never reads: one `Dict` per event.

"""
    SSEEvent(data; event = nothing, id = nothing, retry = nothing)

One Server-Sent Event, what a [`Res.sse`](@ref sse) producer writes to its stream:
`write(events, SSEEvent("hello"; event = "greeting"))`.

- `data`: the event's data. A line break in it (CRLF, CR or LF) starts a new `data:` line, so the
  client receives the lines joined with `"\\n"`.
- `event`: the event type, or `nothing` for the default `message`.
- `id`: the event ID, which the client sends back as `Last-Event-ID` when it reconnects.
- `retry`: the client's reconnection delay, in milliseconds.

`event` and `id` are single-line fields, so a CR or LF in either is refused (`ArgumentError`), as
is a NUL in `id` and a negative `retry`: a line break there would let one event forge more fields or
more events in every client. The refusals, and the frame `write` sends, are HTTP.jl's.

Exported: `using Nitro` is enough. Nitro's own type since #1049 step 4, not `HTTP.SSEEvent`.
"""
struct SSEEvent
    data::String
    event::Union{Nothing, String}
    id::Union{Nothing, String}
    retry::Union{Nothing, Int}

    function SSEEvent(data::String, event::Union{Nothing, String}, id::Union{Nothing, String},
                      retry::Union{Nothing, Int})
        event === nothing || _refuse_sse_line_break("event", event)
        if id !== nothing
            _refuse_sse_line_break("id", id)
            occursin('\0', id) && throw(ArgumentError("SSE id field must not contain NUL"))
        end
        retry !== nothing && retry < 0 && throw(ArgumentError("SSE retry field must be non-negative"))
        return new(data, event, id, retry)
    end
end

function SSEEvent(data::AbstractString; event::Union{Nothing, AbstractString} = nothing,
                  id::Union{Nothing, AbstractString} = nothing, retry::Union{Nothing, Integer} = nothing)
    ev = event === nothing ? nothing : String(event)
    i = id === nothing ? nothing : String(id)
    # HTTP.jl's order, so the same argument is refused with the same message: `event`, `id`, then
    # `retry`'s sign before it is converted (a `retry` past `typemax(Int)` is an `InexactError`).
    ev === nothing || _refuse_sse_line_break("event", ev)
    i === nothing || _refuse_sse_line_break("id", i)
    i !== nothing && occursin('\0', i) && throw(ArgumentError("SSE id field must not contain NUL"))
    retry !== nothing && retry < 0 && throw(ArgumentError("SSE retry field must be non-negative"))
    return SSEEvent(String(data), ev, i, retry === nothing ? nothing : Int(retry))
end

function _refuse_sse_line_break(name::String, value::String)::Nothing
    (occursin('\n', value) || occursin('\r', value)) &&
        throw(ArgumentError(string("SSE ", name, " field must not contain CR or LF characters")))
    return nothing
end

"""
    Res.SSEStream

The body of an [`sse`](@ref) response: what its producer writes [`SSEEvent`](@ref)s to.
`write(events, event)` queues one event for the client, `isopen(events)` says whether the client
can still receive them, and `close(events)` ends the response. Its fields are not API.

Built on [`ByteStream`](@ref), `Res.stream`'s body, with the event framing on top: `max_len` caps
one serialized event (an `ArgumentError` past it), and the events the client has not read yet are
bounded as a `ByteStream`'s writes are: past four times `max_len`, and never under 16 MiB, the next
`write` closes the stream and throws `IOError`, as it does once the client has gone.
"""
struct SSEStream <: HTTP.AbstractBody
    bytes::ByteStream
end

SSEStream(; max_len::Integer = SSE_MAX_EVENT_BYTES) = SSEStream(ByteStream(; max_len = max_len))

Base.isopen(events::SSEStream)::Bool = isopen(events.bytes)
Base.close(events::SSEStream) = close(events.bytes)
Base.flush(::SSEStream) = nothing
HTTP.body_closed(events::SSEStream)::Bool = HTTP.body_closed(events.bytes)
HTTP.body_close!(events::SSEStream) = HTTP.body_close!(events.bytes)
HTTP.body_read!(events::SSEStream, dst::Vector{UInt8})::Int = HTTP.body_read!(events.bytes, dst)

const _SSE_EVENT = codeunits("event: ")
const _SSE_ID = codeunits("id: ")
const _SSE_RETRY = codeunits("retry: ")
const _SSE_DATA = codeunits("data: ")

# Copy `src` into `dst` from `at`; the index after it.
@inline function _put!(dst::Vector{UInt8}, at::Int, src::AbstractVector{UInt8})::Int
    n = length(src)
    n == 0 || copyto!(dst, at, src, 1, n)
    return at + n
end

# The decimal digits of `n >= 0`, written backwards from `last`.
function _put_digits!(dst::Vector{UInt8}, last::Int, n::Int)::Nothing
    i = last
    while true
        dst[i] = UInt8('0') + UInt8(n % 10)
        n ÷= 10
        n == 0 && return nothing
        i -= 1
    end
end


# The end of the line of `data` that starts at `i`, and where the next one starts: a line ends at
# CRLF, CR or LF, as an EventSource reads it.
@inline function _sse_line(bytes::AbstractVector{UInt8}, i::Int)::Tuple{Int, Int}
    n = length(bytes)
    j = i
    @inbounds while j <= n
        b = bytes[j]
        b == UInt8('\n') && return j - 1, j + 1
        b == UInt8('\r') && return j - 1, (j < n && bytes[j + 1] == UInt8('\n')) ? j + 2 : j + 1
        j += 1
    end
    return n, n + 2       # the last line; `n + 2` says there is no next one
end

"""
    _sse_frame(event::SSEEvent) -> Vector{UInt8}

The bytes of one event, HTTP.jl's frame: `event: `, `id: ` and `retry: ` lines for the fields that
are set, one `data: ` line per line of the data, then a blank line. Sized first and written once.
"""
function _sse_frame(ev::SSEEvent)::Vector{UInt8}
    data = codeunits(ev.data)
    total = 1
    ev.event === nothing || (total += 8 + ncodeunits(ev.event))
    ev.id === nothing || (total += 5 + ncodeunits(ev.id))
    ev.retry === nothing || (total += 8 + ndigits(ev.retry))
    i = 1
    while i <= length(data) + 1
        last, next = _sse_line(data, i)
        total += 7 + (last - i + 1)
        i = next
    end
    out = Vector{UInt8}(undef, total)
    at = 1
    if ev.event !== nothing
        at = _put!(out, at, _SSE_EVENT); at = _put!(out, at, codeunits(ev.event))
        out[at] = UInt8('\n'); at += 1
    end
    if ev.id !== nothing
        at = _put!(out, at, _SSE_ID); at = _put!(out, at, codeunits(ev.id))
        out[at] = UInt8('\n'); at += 1
    end
    if ev.retry !== nothing
        at = _put!(out, at, _SSE_RETRY)
        nd = ndigits(ev.retry)
        _put_digits!(out, at + nd - 1, ev.retry)
        at += nd
        out[at] = UInt8('\n'); at += 1
    end
    i = 1
    while i <= length(data) + 1
        last, next = _sse_line(data, i)
        at = _put!(out, at, _SSE_DATA)
        at = _put!(out, at, view(data, i:last))
        out[at] = UInt8('\n'); at += 1
        i = next
    end
    out[at] = UInt8('\n')
    return out
end

"""
    write(events::SSEStream, event::SSEEvent) -> Int

Queue `event` for the client, framed as HTTP.jl frames it; the number of bytes queued. An event
whose frame is over the stream's `max_len` is refused (`ArgumentError`); a closed stream, or a
client that has stopped reading, throws `IOError`.
"""
function Base.write(events::SSEStream, ev::SSEEvent)::Int
    frame = _sse_frame(ev)
    length(frame) <= events.bytes.max_len || throw(ArgumentError("serialized SSE event exceeds max_len"))
    return _queue!(events.bytes, frame, "SSE")
end

# Run a `Res.sse` producer on its own task and close the stream when it finishes.
#
# Closing in `finally` is not hygiene, it is what ENDS the response: the transport's drain parks in
# `body_read!` → `eof(buffer)` until a byte arrives or the stream closes, so a producer that
# returned (or threw) without closing would hold the connection open forever.
#
# `errormonitor` at the call site, plus `InterruptException` rethrow here, per the one background-task
# discipline in src/middleware/janitor.jl: nothing waits on this task, so a throw that is neither
# caught nor monitored dies mute.
function _run_sse_producer(producer::Function, events::SSEStream)
    try
        producer(events)
    catch err
        err isa InterruptException && rethrow()
        # A producer woken by the process's exit is not a failing producer (#777). Exit runs every
        # finalizer, live `Timer`s included, and a `Timer`'s wakes a producer parked in `sleep`
        # with `EOFError` -- the docstring's own example parks there. Logging that would compile
        # and print an error during teardown, the hazard that crashed CI in #772, and say nothing
        # the operator can act on. Checked FIRST and alone: whatever the producer threw now is the
        # exit's consequence, and nothing else here (`_is_closed_stream_error`, `loggable`) needs to
        # be dispatched for it. Keying on `EOFError` instead would hide a real upstream end of
        # file while the process runs normally. The `finally` still closes the stream.
        process_exiting() && return nothing
        # A write that failed BECAUSE the stream was closed is the expected end, not a fault. The
        # transport closes the body when the client disconnects — and `terminate` force-closes the
        # socket on a long-lived handler by design (src/core/lifecycle.jl) — after which the
        # producer's next `write` throws. Reporting that at error level would make the most common
        # way an SSE connection ends look like a bug, once per connected client.
        #
        # BOTH halves of the predicate are load-bearing, and `!isopen` alone was wrong. The
        # docstring below teaches `try … finally close(events) end`, so a producer that throws for
        # its OWN reasons routinely reaches this `catch` with the stream already closed by its own
        # `finally` — and keying on the state alone silently demoted that to `@debug`, which is
        # compiled out by default. The operator got nothing and the client got a clean short stream.
        #
        # `_is_closed_stream_error` is the second half, and it is what keeps a genuine fault
        # visible: the SSE faults — an oversized event, a CR in `event`/`id` — are
        # `ArgumentError`, so they stay at error level even when the stream is closed, which is
        # exactly the case that used to be swallowed.
        if !isopen(events) && _is_closed_stream_error(err)
            @debug "Nitro.Res.sse: producer stopped because the event stream was closed" exception=loggable(err)
            return nothing
        end
        # Deliberately no event payload in the message — an SSE body carries whatever the
        # application chose to stream, which may be session- or user-scoped.
        @error "Nitro.Res.sse: the event producer failed" exception=(loggable(err), catch_backtrace())
    finally
        HTTP.body_close!(events)
    end
    return nothing
end


# Run a `Res.stream` producer on its own task and close the body when it finishes: closing is what
# ends the response, as for `Res.sse` (`_run_sse_producer`, whose reasoning this follows line for
# line: a producer woken by the process's exit and a write that failed because the stream was
# closed are not failures; anything else is logged once, without the bytes).
function _run_stream_producer(producer::Function, body::ByteStream)
    try
        producer(body)
    catch err
        err isa InterruptException && rethrow()
        process_exiting() && return nothing
        if !isopen(body) && _is_closed_stream_error(err)
            @debug "Nitro.Res.stream: producer stopped because the stream was closed" exception=loggable(err)
            return nothing
        end
        @error "Nitro.Res.stream: the producer failed" exception=(loggable(err), catch_backtrace())
    finally
        HTTP.body_close!(body)
    end
    return nothing
end

"""
    stream(producer; status = 200, headers = [], max_len = STREAM_MAX_WRITE_BYTES) -> HTTP.Response
    stream(; status = 200, headers = [], max_len = STREAM_MAX_WRITE_BYTES) -> HTTP.Response

A response whose body a producer writes as it goes: `Res.sse` without the event framing, for any
byte stream (a large export written row by row, a log tail, a custom framing). The producer runs on
a task of its own with the body, a [`ByteStream`](@ref), and the response ends when it returns:

```julia
function export_rows(req)
    return Res.stream(; headers = ["Content-Type" => "text/csv"]) do body
        write(body, "id,name\n")
        for row in rows()
            isopen(body) || break                 # the client left
            write(body, string(row.id, ',', row.name, '\n'))
        end
    end
end

path("/export.csv", export_rows; method = "GET")
```

**It is an ordinary `HTTP.Response`**, so the whole middleware chain applies to it as to JSON:
`Cors`, `SecurityHeaders`, a session's `Set-Cookie` and the access log all see it. This is what
replaced `method = "STREAM"` routes, whose handlers wrote on the raw connection and lost every
header the chain adds.

- **Headers:** `Content-Type` defaults to `application/octet-stream` and `Cache-Control` to
  `no-cache`, and `X-Accel-Buffering: no` asks nginx not to buffer it. Caller `headers` apply last.
- **Framing:** chunked over HTTP/1.1, one chunk per read of what the producer has written; to an
  HTTP/1.0 client, the bytes as they come, and the connection closes at the end.
- **`write_timeout`:** `serve(write_timeout = …)` bounds each socket write, so a client that stops
  reading is cut, and the producer's next `write` throws `IOError`.
- **A client that leaves** closes the body: `isopen(body)` turns `false`, and the next `write`
  throws `IOError`, which ends the producer quietly. A producer that is idle (parked in `sleep`)
  notices only at its next write or check; wait with [`Res.pause`](@ref pause) instead.
- **Shutdown:** a live stream is cut at `serve(shutdown_timeout = …)`. `Res.pause(body, s)` wakes
  at once when `terminate` begins, so a paced producer ends with the server run.
- **A producer that throws** closes the body, which ends the response where it stands: the head
  and whatever it wrote (as for `Res.sse`). The failure is logged once, without the bytes. To
  answer an error status, decide it in the handler, before returning `Res.stream`.
- **`max_len`** caps one `write`; the bytes the client has not read are bounded at four times
  that, and never under 16 MiB.
- A `HEAD` request, or a `status` of 1xx, 204 or 304, sends the head only, and the body is closed
  without being read.

The argument-less form returns the response with the body open, for a caller that owns the
producing task itself; closing the body is then **your** responsibility.
"""
function stream(; status::Int = 200, headers::Vector = NO_HEADERS, max_len::Integer = STREAM_MAX_WRITE_BYTES)
    h = HTTP.Headers()
    HTTP.setheader(h, "Content-Type" => "application/octet-stream")
    HTTP.setheader(h, "Cache-Control" => "no-cache")
    HTTP.setheader(h, "X-Accel-Buffering" => "no")
    apply_headers!(h, headers)
    response = HTTP.Response(status, ByteStream(; max_len = max_len); headers = h, content_length = Int64(-1))
    return response
end

function stream(producer::Function; status::Int = 200, headers::Vector = NO_HEADERS,
                max_len::Integer = STREAM_MAX_WRITE_BYTES)
    response = stream(; status = status, headers = headers, max_len = max_len)
    body = response.body::ByteStream
    # Spawned, not sticky, as `Res.sse`'s producer is.
    errormonitor(Threads.@spawn _run_stream_producer(producer, body))
    return response
end

"""
    pause(events, seconds::Real) -> Bool

Wait between two writes of an [`sse`](@ref) or a [`stream`](@ref) producer (`events` is its
`SSEStream` or its `ByteStream`). Parks until `seconds` pass or the server run
that served the request starts shutting down, whichever comes first. It returns `true` if the
producer should go on, and `false` if the stream is closed or `terminate` has begun. A producer loop
is therefore one line:

```julia
Res.sse() do events
    while Res.pause(events, 15)
        write(events, SSEEvent(""; event = "ping"))
    end
end
```

**Shutdown wakes it at once.** `terminate(app)` wakes every `pause` parked on that app's run, so the
producer ends with the server instead of up to one interval later, as a `sleep` would. Another
`App` serving in the same process is not affected. A `serve` → `terminate` → `serve` cycle starts
its new producers clean.

**A client disconnect does not wake it.** Nothing signals a closed stream to a task that is not
writing to it, so a producer notices the disconnect when the pause ends, and `pause` returns
`false` then. Keep the interval to what you would accept as the lag for that.

**It finds the run through the request**, so call it from the producer `sse` runs, or from a task
the handler spawns. Outside a request it never stops early: it is a `sleep` that also checks
`isopen(events)`.

A pause parked when the process **exits** stays parked and reports nothing; the process ends
around it.

`seconds` must be finite and non-negative; anything else is an `ArgumentError`. `0` returns at once
with the same answer.
"""
function pause(events::Union{SSEStream, ByteStream}, seconds::Real)::Bool
    s = Float64(seconds)
    (isfinite(s) && s >= 0) ||
        throw(ArgumentError("Res.pause: `seconds` must be finite and non-negative, got $(seconds)"))
    # The scope is the serving run's, inherited by the producer's task (`RequestScope`).
    signal = REQUEST_SCOPE[].shutting_down
    (isopen(events) && !shutdown_started(signal)) || return false
    # One `Event`, woken by whichever comes first: the timer, or `signal_shutdown!`. The shape of
    # `_janitor` and `_backoff_wait`: park once, never poll (concurrency §3). Not autoreset, so a
    # notify that lands before the `wait` is kept. Outside a request the signal is the shared
    # `NEVER_SHUTTING_DOWN`, which never fires; registering there would only contend on its lock.
    woken = Base.Event()
    tracked = signal !== NEVER_SHUTTING_DOWN
    timer = Timer(_ -> notify(woken), s)
    registered = false
    try
        # Inside the `try`, so whatever happens after the registration (an interrupt landing in
        # `wait`) still drops it. `false` means the run began stopping since the check above.
        if tracked
            registered = _add_waiter!(signal, woken)
            registered || return false
        end
        wait(woken)
    finally
        close(timer)
        registered && _drop_waiter!(signal, woken)
    end
    return isopen(events) && !shutdown_started(signal)
end

end
