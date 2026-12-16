# ── Serving a file's content: `servecontent`, ported (#1021 step 2, #1049 step 3) ───────────────
# Included into `module Core` by src/core.jl, after h1server.jl.
#
# What `Res.file` and the static mounts (`src/core/staticfiles.jl`) answer for a file or a byte
# vector: the preconditions (`If-Match`, `If-Unmodified-Since`, `If-None-Match`,
# `If-Modified-Since`, `If-Range`) in RFC 9110 §13.2.2's order, as Go's `checkPreconditions`
# evaluates them, the ETag scan, the HTTP-date parse, the `304`'s header filter, the
# `Content-Type` (the caller's, else the name's extension, else `Util.sniff`), the single byte
# range, and the body. Ported from HTTP 2.16's `src/http_server_files.jl` (`servecontent` and its
# helpers, and `_parse_http_gmt_datetime` from `src/http_cookies.jl`; MIT, notice in LICENSE.md).
# The range half came first (#1021 step 2, test/filebody_tests.jl); the rest replaced
# `HTTP.servecontent` in #1049 step 3. HTTP.jl stays the oracle: test/servecontent_differential_tests.jl
# holds `Res._servecontent` to `HTTP.servecontent` on status, headers, length and body bytes, for
# every precondition and range.
#
# The file body itself, `SeekableFileBody`, is defined in src/messages.jl (#1049 step 5b, so that
# `ResponseBody` can name it) and read in src/response.jl. `_servecontent` is declared there, since `Res`
# loads before `Util`, whose `sniff` it needs.

"One byte range of a file: `length` bytes from offset `start`."
struct _FileRange
    start::Int64
    length::Int64
end

"""
    _parse_single_range(range_header, size) -> nothing | _FileRange | :invalid | :no_overlap

One `bytes=` range over a file of `size` bytes, as `servecontent` reads it: `nothing` for no
`Range`, another unit or several ranges (the whole file is sent); `:invalid` and `:no_overlap` are
answered `416` (`:no_overlap` only for a non-empty file).
"""
function _parse_single_range(range_header::AbstractString, size::Int64)::Union{Nothing, _FileRange, Symbol}
    isempty(range_header) && return nothing
    startswith(range_header, "bytes=") || return nothing
    specs = filter(!isempty, map(_h1_strip_ows, split(String(SubString(String(range_header), 7)), ',')))
    length(specs) > 1 && return nothing
    length(specs) == 1 || return :invalid
    spec = specs[1]
    dash = findfirst(isequal('-'), spec)
    dash === nothing && return :invalid
    start_raw = dash == firstindex(spec) ? "" : String(SubString(spec, firstindex(spec), prevind(spec, dash)))
    end_raw = dash == lastindex(spec) ? "" : String(SubString(spec, nextind(spec, dash), lastindex(spec)))
    if isempty(start_raw)
        isempty(end_raw) && return :invalid
        suffix = tryparse(Int64, end_raw)
        suffix === nothing && return :invalid
        suffix < 0 && return :invalid
        suffix == 0 && return _FileRange(size, 0)
        suffix > size && (suffix = size)
        start = size - suffix
        return _FileRange(start, size - start)
    end
    start = tryparse(Int64, start_raw)
    start === nothing && return :invalid
    start < 0 && return :invalid
    start >= size && return :no_overlap
    isempty(end_raw) && return _FileRange(start, size - start)
    finish = tryparse(Int64, end_raw)
    finish === nothing && return :invalid
    finish < start && return :invalid
    finish >= size && (finish = size - 1)
    return _FileRange(start, (finish - start) + 1)
end

"""
    _select_range(range_header, size) -> nothing | _FileRange | :unsatisfiable

What `servecontent` answers for a file of `size` bytes and the request's `Range`: the whole file
(`nothing`, a `200`), one range (a `206`), or `:unsatisfiable` (a `416`, with `Content-Range:
bytes */size`). An empty range (`bytes=-0`) and an unsatisfiable one over an empty file are the
whole file, as there.
"""
function _select_range(range_header::AbstractString, size::Int64)::Union{Nothing, _FileRange, Symbol}
    r = _parse_single_range(range_header, size)
    (r === :invalid || (r === :no_overlap && size > 0)) && return :unsatisfiable
    return r isa _FileRange && r.length > 0 ? r : nothing
end

# HTTP.jl `_strip_ows`: SP and HTAB off both ends.
function _h1_strip_ows(s::AbstractString)::String
    lo, hi = firstindex(s), lastindex(s)
    while lo <= hi && (s[lo] == ' ' || s[lo] == '\t'); lo = nextind(s, lo); end
    while hi >= lo && (s[hi] == ' ' || s[hi] == '\t'); hi = prevind(s, hi); end
    return lo > hi ? "" : String(SubString(s, lo, hi))
end

# `_source_size` for a seekable `io`: its length, found by seeking, and back at the start.
function _source_size(io::IO)::Int64
    seekend(io)
    total = Int64(position(io))
    seekstart(io)
    return total
end

"""
    _file_range_body(io, range, total; owns_io = false) -> SeekableFileBody

The body `servecontent` builds for `io` and the selected range: the whole file from its start
(`range === nothing`), or `range.length` bytes from `range.start`.
"""
function _file_range_body(io::I, range::Union{Nothing, _FileRange}, total::Int64;
                          owns_io::Bool = false)::SeekableFileBody{I} where {I<:IO}
    if range === nothing
        seekstart(io)
        return SeekableFileBody{I}(io, total, owns_io, false)
    end
    seek(io, range.start)
    return SeekableFileBody{I}(io, range.length, owns_io, false)
end

# ── The rest of `servecontent` (#1049 step 3) ────────────────────────────────────────────────────

# HTTP.jl `_strip_ows`: SP and HTAB off both ends, as a view, read byte by byte (`strip` would
# throw on the overlong UTF-8 a peer can send in a header value).
function _ows_view(s::Union{String, SubString{String}})::SubString{String}
    bytes = codeunits(s)
    lo, hi = 1, length(bytes)
    while lo <= hi && (bytes[lo] == 0x20 || bytes[lo] == 0x09); lo += 1; end
    while hi >= lo && (bytes[hi] == 0x20 || bytes[hi] == 0x09); hi -= 1; end
    hi < lo && return SubString(s, 1, 0)
    return SubString(s, lo, thisind(s, hi))
end

# Split the entity-tag at the start of `value` (RFC 9110 §8.8.3), after any whitespace, from the
# rest of `value`. Both are views, so scanning a list of tags stays linear. An invalid tag gives an
# empty tag.
function _scan_etag(value::Union{String, SubString{String}})::Tuple{SubString{String}, SubString{String}}
    s = _ows_view(value)
    bytes = codeunits(s)
    n = length(bytes)
    start = n >= 2 && bytes[1] == UInt8('W') && bytes[2] == UInt8('/') ? 3 : 1
    if start <= n && bytes[start] == UInt8('"')
        for i in (start + 1):n
            b = bytes[i]
            # `i` is the byte index of an ASCII quote, so both views start on a character.
            b == UInt8('"') && return SubString(s, 1, i), SubString(s, i + 1, lastindex(s))
            # etagc = %x21 / %x23-7E / obs-text
            (b == 0x21 || 0x23 <= b <= 0x7e || b >= 0x80) || break
        end
    end
    return SubString(s, 1, 0), SubString(s, 1, 0)
end

@inline _etag_strong_match(a::AbstractString, b::AbstractString)::Bool =
    !isempty(a) && a == b && !startswith(a, "W/")

@inline _etag_opaque(tag::AbstractString)::SubString{String} =
    startswith(tag, "W/") ? SubString(String(tag), 3) : SubString(String(tag))

@inline _etag_weak_match(a::AbstractString, b::AbstractString)::Bool =
    !isempty(a) && !isempty(b) && _etag_opaque(a) == _etag_opaque(b)

# The response's own `ETag`, if it is one well-formed tag; `""` otherwise.
function _response_etag(headers::Headers)::String
    raw = Messages.header(headers, "ETag", "")
    isempty(raw) && return ""
    etag, remain = _scan_etag(raw)
    isempty(etag) && return ""
    isempty(_ows_view(remain)) || return ""
    return String(etag)
end

# `Mon` … `Sun`, the day names an IMF-fixdate may start with.
const _HTTP_DAY_NAMES = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")

@inline _ascii_digit(b::UInt8)::Bool = UInt8('0') <= b <= UInt8('9')
@inline _ascii_alpha(b::UInt8)::Bool = (UInt8('A') <= b <= UInt8('Z')) || (UInt8('a') <= b <= UInt8('z'))
@inline _ascii_lower_byte(b::UInt8)::UInt8 = UInt8('A') <= b <= UInt8('Z') ? b + 0x20 : b

# HTTP.jl `_http_month_number`: `Jan` … `Dec`, ASCII case folded, or 0.
function _http_month(b1::UInt8, b2::UInt8, b3::UInt8)::Int
    m = (_ascii_lower_byte(b1), _ascii_lower_byte(b2), _ascii_lower_byte(b3))
    m == (0x6a, 0x61, 0x6e) && return 1
    m == (0x66, 0x65, 0x62) && return 2
    m == (0x6d, 0x61, 0x72) && return 3
    m == (0x61, 0x70, 0x72) && return 4
    m == (0x6d, 0x61, 0x79) && return 5
    m == (0x6a, 0x75, 0x6e) && return 6
    m == (0x6a, 0x75, 0x6c) && return 7
    m == (0x61, 0x75, 0x67) && return 8
    m == (0x73, 0x65, 0x70) && return 9
    m == (0x6f, 0x63, 0x74) && return 10
    m == (0x6e, 0x6f, 0x76) && return 11
    m == (0x64, 0x65, 0x63) && return 12
    return 0
end

# The decimal value of `n` ASCII digits at `bytes[i]`, or -1 if any is not one.
function _digits_at(bytes, i::Int, n::Int)::Int
    v = 0
    for k in i:(i + n - 1)
        _ascii_digit(bytes[k]) || return -1
        v = 10v + Int(bytes[k] - UInt8('0'))
    end
    return v
end

"""
    _parse_http_date(value) -> Union{Nothing, DateTime}

An HTTP-date in the IMF-fixdate form, `Sun, 06 Nov 1994 08:49:37 GMT`, as HTTP.jl reads one: its
pattern `^(?:Mon|…|Sun),[ \\t]+(\\d{1,2})[- ]([A-Za-z]{3})[- ](\\d{4})[ \\t]+(\\d{2}):(\\d{2}):(\\d{2})[ \\t]+GMT\$`
over the value with SP and HTAB stripped, a month name in any case, and a date `DateTime` accepts.
The obsolete RFC 850 and asctime forms are not read, as HTTP.jl does not read them. A byte scan in
place of the regex: PCRE's `\\d` would also take a non-ASCII digit, which `tryparse(Int, …)` then
refuses, and its `\$` also matches before one final `\\n`, which is kept.
"""
function _parse_http_date(value::AbstractString)::Union{Nothing, DateTime}
    s = _ows_view(value isa Union{String, SubString{String}} ? value : String(value))
    bytes = codeunits(s)
    n = length(bytes)
    # PCRE's `\$` matches at the end or before a final newline.
    n >= 1 && bytes[n] == UInt8('\n') && (n -= 1)
    n >= 4 || return nothing
    any(d -> bytes[1] == codeunit(d, 1) && bytes[2] == codeunit(d, 2) && bytes[3] == codeunit(d, 3),
        _HTTP_DAY_NAMES) || return nothing
    bytes[4] == UInt8(',') || return nothing
    i = 5
    # `[ \\t]+`
    j = i
    while j <= n && (bytes[j] == 0x20 || bytes[j] == 0x09); j += 1; end
    j == i && return nothing
    i = j
    # `(\\d{1,2})`, then `[- ]`
    j = i
    while j <= n && j < i + 2 && _ascii_digit(bytes[j]); j += 1; end
    j == i && return nothing
    day = _digits_at(bytes, i, j - i)
    (j <= n && (bytes[j] == UInt8('-') || bytes[j] == 0x20)) || return nothing
    i = j + 1
    # `([A-Za-z]{3})[- ]`
    i + 3 <= n || return nothing
    (_ascii_alpha(bytes[i]) && _ascii_alpha(bytes[i + 1]) && _ascii_alpha(bytes[i + 2])) || return nothing
    month = _http_month(bytes[i], bytes[i + 1], bytes[i + 2])
    (bytes[i + 3] == UInt8('-') || bytes[i + 3] == 0x20) || return nothing
    i += 4
    # `(\\d{4})[ \\t]+`
    i + 3 <= n || return nothing
    year = _digits_at(bytes, i, 4)
    year < 0 && return nothing
    i += 4
    j = i
    while j <= n && (bytes[j] == 0x20 || bytes[j] == 0x09); j += 1; end
    j == i && return nothing
    i = j
    # `(\\d{2}):(\\d{2}):(\\d{2})`
    i + 7 <= n || return nothing
    hour = _digits_at(bytes, i, 2)
    minute = _digits_at(bytes, i + 3, 2)
    second = _digits_at(bytes, i + 6, 2)
    (hour >= 0 && minute >= 0 && second >= 0 && bytes[i + 2] == UInt8(':') && bytes[i + 5] == UInt8(':')) ||
        return nothing
    i += 8
    # `[ \\t]+GMT\$`
    j = i
    while j <= n && (bytes[j] == 0x20 || bytes[j] == 0x09); j += 1; end
    j == i && return nothing
    (j + 2 == n && bytes[j] == UInt8('G') && bytes[j + 1] == UInt8('M') && bytes[j + 2] == UInt8('T')) ||
        return nothing
    month == 0 && return nothing
    return try
        DateTime(year, month, day, hour, minute, second)
    catch err
        err isa InterruptException && rethrow()
        nothing
    end
end

# `Last-Modified` and the precondition dates compare at whole seconds, as HTTP-dates carry.
@inline _whole_seconds(t::DateTime)::DateTime = Dates.floor(t, Dates.Second)

const _HTTP_DATE_FORMAT = Dates.DateFormat("e, dd u yyyy HH:MM:SS \\G\\M\\T")

_format_http_date(t::DateTime)::String = Dates.format(_whole_seconds(t), _HTTP_DATE_FORMAT)

function _if_match(req::Request, headers::Headers)::Union{Nothing, Bool}
    raw = Messages.header(req.headers, "If-Match", "")
    isempty(raw) && return nothing
    etag = _response_etag(headers)
    buf = SubString(raw)
    while true
        buf = _ows_view(buf)
        isempty(buf) && break
        if first(buf) == ','
            buf = SubString(buf, 2)
            continue
        end
        first(buf) == '*' && return true
        candidate, remain = _scan_etag(buf)
        isempty(candidate) && break
        _etag_strong_match(candidate, etag) && return true
        buf = remain
    end
    return false
end

function _if_unmodified_since(req::Request, modtime::Union{Nothing, DateTime})::Union{Nothing, Bool}
    raw = Messages.header(req.headers, "If-Unmodified-Since", "")
    (isempty(raw) || modtime === nothing) && return nothing
    parsed = _parse_http_date(raw)
    parsed === nothing && return nothing
    return _whole_seconds(modtime) <= parsed
end

function _if_none_match(req::Request, headers::Headers)::Union{Nothing, Bool}
    raw = Messages.header(req.headers, "If-None-Match", "")
    isempty(raw) && return nothing
    etag = _response_etag(headers)
    buf = SubString(raw)
    while true
        buf = _ows_view(buf)
        isempty(buf) && break
        if first(buf) == ','
            buf = SubString(buf, 2)
            continue
        end
        first(buf) == '*' && return false
        candidate, remain = _scan_etag(buf)
        isempty(candidate) && break
        _etag_weak_match(candidate, etag) && return false
        buf = remain
    end
    return true
end

@inline _get_or_head(req::Request)::Bool = req.method == "GET" || req.method == "HEAD"

function _if_modified_since(req::Request, modtime::Union{Nothing, DateTime})::Union{Nothing, Bool}
    _get_or_head(req) || return nothing
    raw = Messages.header(req.headers, "If-Modified-Since", "")
    (isempty(raw) || modtime === nothing) && return nothing
    parsed = _parse_http_date(raw)
    parsed === nothing && return nothing
    return _whole_seconds(modtime) > parsed
end

function _if_range(req::Request, headers::Headers, modtime::Union{Nothing, DateTime})::Union{Nothing, Bool}
    _get_or_head(req) || return nothing
    raw = Messages.header(req.headers, "If-Range", "")
    isempty(raw) && return nothing
    etag, remain = _scan_etag(raw)
    if !isempty(etag) && isempty(_ows_view(remain))
        return _etag_strong_match(etag, _response_etag(headers))
    end
    modtime === nothing && return false
    parsed = _parse_http_date(raw)
    parsed === nothing && return false
    return _whole_seconds(modtime) == parsed
end

"""
    _preconditions(req, headers, modtime) -> (:ok | :not_modified | :precondition_failed, range)

RFC 9110 §13.2.2's evaluation, as Go's `checkPreconditions` orders it: `If-Match`, else
`If-Unmodified-Since` (`412` when false); `If-None-Match`, else `If-Modified-Since` (`304` for a GET or
HEAD, `412` for any other method); then `If-Range`, which, when false, drops the `Range` so the
whole content is sent. Only GET and HEAD have range semantics (§14.2): another method's `Range` is
ignored.
"""
function _preconditions(req::Request, headers::Headers,
                        modtime::Union{Nothing, DateTime})::Tuple{Symbol, String}
    if_match = _if_match(req, headers)
    if if_match === nothing
        _if_unmodified_since(req, modtime) === false && return :precondition_failed, ""
    elseif if_match === false
        return :precondition_failed, ""
    end
    if_none = _if_none_match(req, headers)
    if if_none === false
        return _get_or_head(req) ? (:not_modified, "") : (:precondition_failed, "")
    elseif if_none === nothing
        _if_modified_since(req, modtime) === false && return :not_modified, ""
    end
    range = _get_or_head(req) ? Messages.header(req.headers, "Range", "") : ""
    if !isempty(range) && _if_range(req, headers, modtime) === false
        range = ""
    end
    return :ok, range
end

# A `304` keeps the validators and the caching headers, not those that describe a body it does not
# carry; with an `ETag`, `Last-Modified` goes too (RFC 9110 §15.4.5).
function _not_modified_headers(headers::Headers)::Headers
    result = copy(headers)
    Messages.removeheader!(result, "Content-Type")
    Messages.removeheader!(result, "Content-Length")
    Messages.removeheader!(result, "Content-Encoding")
    Messages.hasheader(result, "ETag") && Messages.removeheader!(result, "Last-Modified")
    return result
end

# The types HTTP.jl's `servecontent` gives by extension when it is told none (21 of them).
const _EXTENSION_TYPES = Dict{String, String}(
    ".css" => "text/css; charset=utf-8", ".csv" => "text/csv; charset=utf-8", ".gif" => "image/gif",
    ".htm" => "text/html; charset=utf-8", ".html" => "text/html; charset=utf-8",
    ".ico" => "image/x-icon", ".jpeg" => "image/jpeg", ".jpg" => "image/jpeg",
    ".js" => "text/javascript; charset=utf-8", ".json" => "application/json; charset=utf-8",
    ".md" => "text/markdown; charset=utf-8", ".mjs" => "text/javascript; charset=utf-8",
    ".pdf" => "application/pdf", ".png" => "image/png", ".svg" => "image/svg+xml",
    ".txt" => "text/plain; charset=utf-8", ".wasm" => "application/wasm", ".webp" => "image/webp",
    ".woff" => "font/woff", ".woff2" => "font/woff2", ".xml" => "application/xml; charset=utf-8",
)

function _last_byte(s::String, b::UInt8)::Int
    bytes = codeunits(s)
    @inbounds for i in length(bytes):-1:1
        bytes[i] == b && return i
    end
    return 0
end

# The type `name`'s extension gives (ASCII case folded), or `nothing`.
function _extension_type(name::String)::Union{Nothing, String}
    slash = _last_byte(name, UInt8('/'))
    dot = _last_byte(name, UInt8('.'))
    (dot == 0 || dot <= slash) && return nothing
    ext = String(map(_ascii_lower_byte, codeunits(name)[dot:end]))
    return get(_EXTENSION_TYPES, ext, nothing)
end

_sniffed_type(source::Vector{UInt8})::String =
    isempty(source) ? "application/octet-stream" : Util.sniff(view(source, 1:min(length(source), 512)))

function _sniffed_type(source::IO)::String
    seekstart(source)
    bytes = read(source, 512)
    return isempty(bytes) ? "application/octet-stream" : Util.sniff(bytes)
end

function _content_type(source, name::String, provided::Union{Nothing, String})::String
    provided === nothing || return provided
    ext = _extension_type(name)
    ext === nothing || return ext
    return _sniffed_type(source)
end

_content_size(source::Vector{UInt8})::Int64 = Int64(length(source))
_content_size(source::IO)::Int64 = _source_size(source)

# A finished response as HTTP.jl's keyword constructor builds one: no reason phrase, no trailers,
# the request's version.
@inline _file_response(status::Int, body::ResponseBody, headers::Headers, n_bytes::Int64, req::Request) =
    Response(status, "", headers, nothing, body, n_bytes, req.proto_major, req.proto_minor, false)

# The body for the whole content or the selected range: the vector itself or a `RangeBody` view of
# it, or a `SeekableFileBody` that owns `io`.
_content_body(source::Vector{UInt8}, total::Int64, range::Nothing) = source
_content_body(source::Vector{UInt8}, total::Int64, range::_FileRange) =
    RangeBody(view(source, Int(range.start + 1):Int(range.start + range.length)))
_content_body(source::IOStream, total::Int64, range::Union{Nothing, _FileRange}) =
    _file_range_body(source, range, total; owns_io = true)

# An `IO` other than a file's (`IOStream`) is read into bytes, whole, and closed (#1049 step 5b):
# `Messages.Body` holds `SeekableFileBody{IOStream}` and no other, so that a trimmed image can
# dispatch on it. Nitro's own callers (`Res.file`, the static mounts) only ever pass an `IOStream`.
_content_source(source::Union{Vector{UInt8}, IOStream}) = source
function _content_source(source::IO)::Vector{UInt8}
    seekstart(source)
    bytes = read(source)
    close(source)
    return bytes
end

_release_source(::Vector{UInt8}) = nothing
_release_source(io::IO) = close(io)

"""
    Res._servecontent(req, source; modtime, content_type, etag, headers, allow_ranges, name)

The response to `req` for `source`, a `Vector{UInt8}` or a seekable `IO`, as `HTTP.servecontent`
answers it: `412` or `304` when a precondition says so, `416` for an unsatisfiable `bytes=` range,
`206` for one satisfiable range of a GET or HEAD, `200` with the whole content otherwise (several
ranges or another unit included). `headers` is the response's own from here on, and an `IO`
`source` is too: the body closes it once drained or released, and an answer without a body closes it
at once.

`modtime` is sent as `Last-Modified` (whole seconds), `etag` as `ETag`. Without `content_type`, the
type comes from `name`'s extension, then from the content (`Util.sniff`).
"""
function Res._servecontent(req::Request, source::Union{Vector{UInt8}, IO};
                           modtime::Union{Nothing, DateTime} = nothing,
                           content_type::Union{Nothing, String} = nothing,
                           etag::Union{Nothing, String} = nothing,
                           headers::Headers = Headers(),
                           allow_ranges::Bool = true, name::String = "")
    source = _content_source(source)
    modtime = modtime === nothing ? nothing : _whole_seconds(modtime)
    etag === nothing || Messages.setheader!(headers, "ETag" => etag)
    modtime === nothing || Messages.setheader!(headers, "Last-Modified" => _format_http_date(modtime))

    outcome, range_header = _preconditions(req, headers, modtime)
    if outcome === :precondition_failed
        _release_source(source)
        return _file_response(412, EmptyBody(), headers, Int64(0), req)
    elseif outcome === :not_modified
        _release_source(source)
        return _file_response(304, EmptyBody(), _not_modified_headers(headers), Int64(0), req)
    end

    total = _content_size(source)
    Messages.setheader!(headers, "Content-Type" => _content_type(source, name, content_type))
    range = nothing
    if allow_ranges
        Messages.setheader!(headers, "Accept-Ranges" => "bytes")
        selected = isempty(range_header) ? nothing : _select_range(range_header, total)
        if selected === :unsatisfiable
            Messages.setheader!(headers, "Content-Range" => string("bytes */", total))
            _release_source(source)
            return _file_response(416, EmptyBody(), headers, Int64(0), req)
        elseif selected isa _FileRange
            range = selected
            Messages.setheader!(headers, "Content-Range" => string("bytes ", selected.start, "-",
                selected.start + selected.length - 1, "/", total))
        end
    end
    n_bytes = range === nothing ? total : range.length
    Messages.setheader!(headers, "Content-Length" => string(n_bytes))
    return _file_response(range === nothing ? 200 : 206, _content_body(source, total, range),
                          headers, n_bytes, req)
end
