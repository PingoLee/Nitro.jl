# Included into `Util` before `BodyParsers`: the `multipart/form-data` parser behind
# `multipart(req)`, and through it `getfiles`, `getpost`, `payload`, `Files{…}` and
# `MultipartForm{T}` (#965, stage 1 of #964). It replaced `HTTP.parse_multipart_body`.
#
# HTTP.jl stays the reference: for every body HTTP 2.16's parser accepts, this one returns the same
# parts (names, filenames, content types, bytes), including HTTP 2.15.3's rule that a part which
# starts with the blank line has no headers, so no name, and is skipped. A body HTTP's parser
# throws on is refused here with `MultipartMalformed`, which `multipart` answers with a `400`.
# `test/multipart_parser_tests.jl` holds the differential test that keeps the two in step. The one
# refusal HTTP does not have is the per-part header cap (`MULTIPART_MAX_PART_HEADERS`,
# `MULTIPART_MAX_PART_HEADER_BYTES`).
#
# The delimiter scan, the header split and the three header regexes are ported from HTTP.jl's
# `src/http_forms.jl` (`find_multipart_boundary`, `find_multipart_boundaries`,
# `find_header_boundary`, `parse_multipart_chunk`, HTTP 2.16.0), which is MIT-licensed:
# Copyright (c) 2026: https://github.com/JuliaWeb/HTTP.jl/graphs/contributors. The notice is
# reproduced in LICENSE.md.

using ..Constants: MULTIPART_MAX_PART_HEADERS, MULTIPART_MAX_PART_HEADER_BYTES

"""
    MultipartPart

One named part of a `multipart/form-data` body: its `name`, its `filename` when the part declares
one (`has_filename`; a declared empty name is `""` with `has_filename` set), its `content_type`
(`text/plain` when it declares none), and the `range` of its content in the body it was parsed
from. The content is not copied: `multipart` copies it into the `FormFile` or `String` it returns.
"""
struct MultipartPart
    name::String
    filename::String
    has_filename::Bool
    content_type::String
    range::UnitRange{Int}
end

"""
    MultipartTooManyParts(cap)

The body holds more than `cap` parts. Thrown during the delimiter scan, before any part is built.
"""
struct MultipartTooManyParts <: Exception
    cap::Int
end
Base.showerror(io::IO, e::MultipartTooManyParts) =
    print(io, "MultipartTooManyParts: the multipart body has more than ", e.cap, " parts")

"""
    MultipartMalformed(reason)

The body is not a `multipart/form-data` body HTTP.jl's parser would accept. `reason` is one of a
fixed set of phrases and never holds body bytes.
"""
struct MultipartMalformed <: Exception
    reason::String
end
Base.showerror(io::IO, e::MultipartMalformed) = print(io, "MultipartMalformed: ", e.reason)

"""
    MultipartHeaderTooLarge(reason)

A part's header section is over `MULTIPART_MAX_PART_HEADERS` lines or
`MULTIPART_MAX_PART_HEADER_BYTES` bytes.
"""
struct MultipartHeaderTooLarge <: Exception
    reason::String
end
Base.showerror(io::IO, e::MultipartHeaderTooLarge) = print(io, "MultipartHeaderTooLarge: ", e.reason)

const _MP_CR = 0x0d
const _MP_LF = 0x0a
const _MP_DASH = 0x2d
const _MP_HTAB = 0x09
const _MP_SPACE = 0x20

# Bytes the scans read between GC safepoints. They allocate nothing, so they reach no safepoint on
# their own, and a collection another thread requests would wait for the whole scan of a large body.
const _MP_SCAN_WINDOW = 1 << 16

# HTTP.jl's header regexes, verbatim, so case, multiline and quoting behave the same.
const _MP_DISPOSITION = r"^content-disposition:[ \t]*form-data;[ \t]*(.*)\r\n"imx
const _MP_PAIR = r"""^
        [ \t]*([!#$%&'*+\-.^_`|~[:alnum:]]+)[ \t]*=[ \t]*"(.*?)";?
        """x
const _MP_FLAG = r"""^
        [ \t]*([!#$%&'*+\-.^_`|~[:alnum:]]+);?
        """x
const _MP_CONTENT_TYPE = r"^content-type:[ \t]*(\S*[^;\s])"im

@inline function _mp_equal(bytes::AbstractVector{UInt8}, from::Int, to::Int, lit::Vector{UInt8})::Bool
    l = 1
    @inbounds for k in from:to
        bytes[k] == lit[l] || return false
        l += 1
    end
    return true
end

# The next delimiter at or after `start`: whether it is the closing one, the index its line starts
# at (the CR before it, unless it opens the body), and the index of the LF that ends its line.
function _mp_find_delimiter(bytes::AbstractVector{UInt8}, boundary::Vector{UInt8}, start::Int)::Tuple{Bool, Int, Int}
    n = length(bytes)
    i = start
    end_index = i + length(boundary) + 1
    while end_index <= n
        window_end = min(n, end_index + _MP_SCAN_WINDOW)
        while end_index <= window_end
            if bytes[i] == _MP_DASH && bytes[i+1] == _MP_DASH && _mp_equal(bytes, i + 2, end_index, boundary)
                if i > 1
                    (i == 2 || bytes[i-2] != _MP_CR || bytes[i-1] != _MP_LF) &&
                        throw(MultipartMalformed("a boundary delimiter is not at the start of a line"))
                    i -= 2
                end
                end_index < n - 1 || throw(MultipartMalformed("a boundary delimiter is not followed by CRLF"))
                terminating = bytes[end_index+1] == _MP_DASH && bytes[end_index+2] == _MP_DASH
                terminating && (end_index += 2)
                while end_index < n && (bytes[end_index+1] == _MP_HTAB || bytes[end_index+1] == _MP_SPACE)
                    end_index += 1
                    (end_index & (_MP_SCAN_WINDOW - 1)) == 0 && GC.safepoint()
                end
                (end_index < n - 1 && bytes[end_index+1] == _MP_CR && bytes[end_index+2] == _MP_LF) ||
                    throw(MultipartMalformed("a boundary delimiter is not followed by CRLF"))
                return terminating, i, end_index + 2
            end
            i += 1
            end_index += 1
        end
        GC.safepoint()
    end
    throw(MultipartMalformed(start == 1 ? "it has no boundary delimiter" :
                                          "its closing boundary delimiter is missing"))
end

# Every delimiter, as `(line start, line end)`, refusing more than `max_parts` parts as soon as the
# scan passes one too many: `n` delimiters enclose `n - 1` parts. `0` means no cap.
function _mp_find_delimiters(bytes::AbstractVector{UInt8}, boundary::Vector{UInt8}, max_parts::Int)::Vector{Tuple{Int, Int}}
    found = Tuple{Int, Int}[]
    start = 1
    while true
        terminating, line_start, line_end = _mp_find_delimiter(bytes, boundary, start)
        push!(found, (line_start, line_end))
        max_parts > 0 && length(found) - 1 > max_parts && throw(MultipartTooManyParts(max_parts))
        terminating && break
        start = line_end + 1
    end
    return found
end

# The index, within the part `first:last` of `bytes`, of the last byte of its header section (the
# LF of the blank line that ends it). A part with no headers starts with that blank line. The
# search stops at the header cap, so an abusive part is never scanned whole.
function _mp_header_end(bytes::AbstractVector{UInt8}, first::Int, last::Int)::Int
    len = last - first + 1
    len >= 2 && bytes[first] == _MP_CR && bytes[first+1] == _MP_LF && return 2
    len < 4 && throw(MultipartMalformed("a part has no blank line ending its headers"))
    cap = MULTIPART_MAX_PART_HEADER_BYTES
    l = len - 3
    stop = min(l, cap - 3)
    i = 1
    while i <= stop
        window_end = min(stop, i + _MP_SCAN_WINDOW)
        while i <= window_end
            k = first + i - 1
            (bytes[k] == _MP_CR && bytes[k+1] == _MP_LF && bytes[k+2] == _MP_CR && bytes[k+3] == _MP_LF) &&
                return i + 3
            i += 1
        end
        GC.safepoint()
    end
    l > stop && throw(MultipartHeaderTooLarge("a part's header section is over $cap bytes"))
    throw(MultipartMalformed("a part has no blank line ending its headers"))
end

# The CRLF-terminated header lines in `first:first+header_end-1`, the blank line excluded.
function _mp_header_lines(bytes::AbstractVector{UInt8}, first::Int, header_end::Int)::Int
    lines = 0
    @inbounds for k in first:(first + header_end - 4)
        bytes[k] == _MP_CR && bytes[k+1] == _MP_LF && (lines += 1)
    end
    return lines
end

# One part, or `nothing` for a part HTTP.jl skips: no `Content-Disposition: form-data` header, or
# one without a `name`. Mirrors `parse_multipart_chunk(chunk; require_contentdisposition = true)`.
function _mp_parse_part(bytes::AbstractVector{UInt8}, first::Int, last::Int)::Union{MultipartPart, Nothing}
    header_end = _mp_header_end(bytes, first, last)
    _mp_header_lines(bytes, first, header_end) > MULTIPART_MAX_PART_HEADERS &&
        throw(MultipartHeaderTooLarge("a part has more than $MULTIPART_MAX_PART_HEADERS headers"))
    header = String(bytes[first:(first + header_end - 1)])
    range = (first + header_end):last
    name = nothing
    filename = nothing
    content_type = "text/plain"
    # The regexes run over client bytes, which need not be valid UTF-8; where HTTP.jl's parser
    # would throw on them, so does this one, as a malformed body rather than a crash.
    try
        disposition = match(_MP_DISPOSITION, header)
        disposition === nothing && return nothing
        rest = something(disposition.captures[1])
        while !isempty(rest)
            pair = match(_MP_PAIR, rest)
            if pair !== nothing
                key = pair.captures[1]
                value = pair.captures[2]
                if key == "name"
                    name = String(something(value))
                elseif key == "filename"
                    filename = String(something(value))
                end
                rest = SubString(rest, sizeof(pair.match) + 1)
                continue
            end
            flag = match(_MP_FLAG, rest)
            flag === nothing && break
            rest = SubString(rest, sizeof(flag.match) + 1)
        end
        name === nothing && return nothing
        declared = match(_MP_CONTENT_TYPE, header)
        declared === nothing || (content_type = String(something(declared.captures[1])))
    catch e
        is_unrecoverable(e) && rethrow()
        throw(MultipartMalformed("a part's headers could not be read"))
    end
    return MultipartPart(name, something(filename, ""), filename !== nothing, content_type, range)
end

"""
    multipart_parts(bytes, boundary, max_parts) -> Vector{MultipartPart}

The named parts of the `multipart/form-data` body `bytes` (RFC 7578, RFC 2046 §5.1.1), delimited
by `boundary`, in body order. Throws `MultipartTooManyParts` past `max_parts` parts (`0` for no
cap), `MultipartHeaderTooLarge` for a part over the header cap, and `MultipartMalformed` for a
body HTTP.jl's parser rejects. A part with no `Content-Disposition: form-data; name="…"` is
skipped, and so is a part with no headers at all.
"""
function multipart_parts(bytes::AbstractVector{UInt8}, boundary::AbstractString, max_parts::Integer)::Vector{MultipartPart}
    Base.require_one_based_indexing(bytes)
    parts = MultipartPart[]
    delimiters = _mp_find_delimiters(bytes, Vector{UInt8}(codeunits(boundary)), Int(max_parts))
    for k in 1:(length(delimiters) - 1)
        part = _mp_parse_part(bytes, delimiters[k][2] + 1, delimiters[k+1][1] - 1)
        part === nothing || push!(parts, part)
    end
    return parts
end
