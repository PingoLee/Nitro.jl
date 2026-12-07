# ── A Nitro-owned seekable file body (#1021 step 2, contract row 10) ────────────────────────────
# Included into `module Core` by src/core.jl, after h1server.jl.
#
# HTTP.jl's `servecontent(req, io)` answers a file with its private `_SeekableResponseBody{IOStream}`
# (`Types.StreamedFileBody`), which `src/core/staticfiles.jl` and `Res.file(…; stream = true)`
# produce for files over the streaming threshold, and which contract row 10 canaries. This is the
# body that replaces it, with the single-range selection it is built from:
# `SeekableFileBody` and `_file_range_body`, ported from HTTP 2.16's `src/http_server_files.jl`
# (`_SeekableResponseBody`, `_parse_single_range`, `_source_size`, `_servecontent_body`, MIT, notice
# in LICENSE.md). test/filebody_tests.jl holds them to `servecontent`'s bodies, byte for byte.
#
# NOT WIRED in step 2, by decision: `staticfiles.jl` and `Res.file` still produce HTTP.jl's body, so
# `serve` is unchanged, and the new connection loop answers a streamed file 500 (h1write.jl). #1021
# step 4 switches the producers and writes the body over the connection.

"""
    SeekableFileBody{I<:IO}

A file's bytes, or one range of them, read as the response is written: `remaining` bytes from `io`'s
current position. `owns_io` says whether closing the body closes `io`. Reading it to the end closes
it, as HTTP.jl's `_SeekableResponseBody` does.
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
