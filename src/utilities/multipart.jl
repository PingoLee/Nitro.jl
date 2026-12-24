# Included into `Util` before `BodyParsers`: the `multipart/form-data` parser behind
# `multipart(req)`, and through it `getfiles`, `getpost`, `payload`, `Files{…}` and
# `MultipartForm{T}` (#965).
#
# HTTP.jl stays the reference: for every body HTTP 2.16's parser accepts, this one returns the same
# parts (names, filenames, content types, bytes), including HTTP 2.15.3's rule that a part which
# starts with the blank line has no headers, so no name, and is skipped. A body HTTP's parser
# throws on is refused here with `MultipartMalformed`, which `multipart` answers with a `400`,
# with one exception: a closing delimiter that ends the body with no CRLF after it, which RFC 2046
# allows and this parser accepts (#981).
# `test/multipart_parser_tests.jl` holds the differential test that keeps the two in step. The one
# refusal HTTP does not have is the per-part header cap (`MULTIPART_MAX_PART_HEADERS`,
# `MULTIPART_MAX_PART_HEADER_BYTES`).
#
# The delimiter checks, the header split and the part rules are ported from HTTP.jl's
# `src/http_forms.jl` (`find_multipart_boundary`, `find_multipart_boundaries`,
# `find_header_boundary`, `parse_multipart_chunk`, HTTP 2.16.0). The scan for the delimiter and the
# readers of the part headers are this file's own (#981): they answer as HTTP.jl's loop and regexes
# do, in linear time. HTTP.jl is MIT-licensed:
# Copyright (c) 2026: https://github.com/JuliaWeb/HTTP.jl/graphs/contributors. The notice is
# reproduced in LICENSE.md.

using ..Constants: MULTIPART_MAX_PART_HEADERS, MULTIPART_MAX_PART_HEADER_BYTES

"""
    MultipartPart

One named part of a `multipart/form-data` body: its `name`, its `filename` when the part declares
one (`has_filename`; a declared empty name is `""` with `has_filename` set), its `content_type`
(`text/plain` when it declares none), `utf8` (`false` when that header declares a `charset` that is not
UTF-8 or its subset US-ASCII), and the `range` of its content in the body it was parsed
from. The content is not copied: `multipart` copies it into the `FormFile` or `String` it returns.
"""
struct MultipartPart
    name::String
    filename::String
    has_filename::Bool
    content_type::String
    utf8::Bool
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

A part's header section is over `MULTIPART_MAX_PART_HEADERS` headers (a folded header counts
once) or `MULTIPART_MAX_PART_HEADER_BYTES` bytes.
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

# The delimiter `"--" * boundary`, compiled once per body into the automaton that finds it (#981).
# Comparing the boundary at every `--`, as HTTP.jl's scan does, costs a boundary's length of
# comparisons per body byte on a body built to near-match it everywhere (~24 ms of CPU per MiB, 48×
# a benign body). Here the Knuth–Morris–Pratt failure function is folded into a transition table, so
# each body byte costs one lookup whatever the body holds, and no byte is read twice.
# - `class[b + 1]` maps a byte to its column: `0` for a byte the delimiter does not contain, else
#   one of its distinct bytes;
# - with `q` delimiter bytes matched, for `q` in `0:length(pattern) - 1`, reading a byte of class
#   `c` leads to `next[q * width + c + 1]`, which holds the new count times `width`: the scan keeps
#   that row offset rather than the count, so its one dependent load per byte carries no multiply.
# The table is at most 72 states × 73 columns of `UInt16`.
struct MultipartDelimiter
    pattern::Vector{UInt8}
    class::Vector{UInt8}
    width::Int
    next::Vector{UInt16}
end

function MultipartDelimiter(boundary::AbstractString)
    pattern = Vector{UInt8}(codeunits("--" * boundary))
    m = length(pattern)
    m <= 72 || throw(ArgumentError("a multipart boundary is at most 70 bytes"))
    class = zeros(UInt8, 256)
    width = 1
    for b in pattern
        if class[b+1] == 0
            class[b+1] = width
            width += 1
        end
    end
    # The KMP failure function: `fail[q]`, the longest proper prefix of `pattern[1:q]` that is also
    # its suffix.
    fail = zeros(Int, m)
    k = 0
    for q in 2:m
        while k > 0 && pattern[k+1] != pattern[q]
            k = fail[k]
        end
        pattern[k+1] == pattern[q] && (k += 1)
        fail[q] = k
    end
    state = zeros(Int, m * width)                 # the new count, before it becomes an offset
    for q in 0:(m - 1), b in pattern
        c = Int(class[b+1])
        state[q * width + c + 1] = pattern[q+1] == b ? q + 1 : q == 0 ? 0 : state[fail[q] * width + c + 1]
    end
    next = UInt16[s * width for s in state]
    return MultipartDelimiter(pattern, class, width, next)
end

# The next delimiter at or after `start`: whether it is the closing one, the index its line starts
# at (the CR before it, unless it opens the body), and the index of the LF that ends its line (the
# body's last byte, for a closing delimiter that ends the body). The
# first occurrence of `--boundary` is the one HTTP.jl's scan finds too: a match that fails a check
# below throws, rather than scanning on, in both.
function _mp_find_delimiter(bytes::AbstractVector{UInt8}, delimiter::MultipartDelimiter, start::Int)::Tuple{Bool, Int, Int}
    n = length(bytes)
    class = delimiter.class
    next = delimiter.next
    width = delimiter.width
    first_byte = delimiter.pattern[1]
    m = length(delimiter.pattern)
    matched = m * width              # the row offset of a full match
    q = 0                            # the row offset: delimiter bytes matched, times `width`
    idle = 0                         # bytes read in a row with nothing matched
    k = start
    while k <= n
        window_end = min(n, k + _MP_SCAN_WINDOW)
        while k <= window_end
            q = Int(@inbounds next[q + class[bytes[k] + 1] + 1])
            # Branch-free on purpose: on a body of random dashes, a branch on `q == 0` would be
            # mispredicted at every other byte.
            idle = ifelse(q == 0, idle + 1, 0)
            if idle >= 2
                # Two bytes in a row with nothing matched: jump to the next byte that can start a
                # match, with `memchr` where the bytes are contiguous, so a benign body is read at
                # memory speed. (Measured over bodies of random alphanumerics, random bytes, text
                # with dashes and 50% dashes, two keeps every one as fast as HTTP.jl's scan or
                # faster; a longer run leaves sparse dashes on the table, whose lookups chain.)
                idle = 0
                j = k < window_end ? _mp_next_byte(bytes, first_byte, k + 1, window_end) : 0
                k = j == 0 ? window_end + 1 : j
                continue
            end
            q == matched && return _mp_delimiter_line(bytes, k - m + 1, k)
            k += 1
        end
        GC.safepoint()
    end
    throw(MultipartMalformed(start == 1 ? "it has no boundary delimiter" :
                                          "its closing boundary delimiter is missing"))
end

# The first index in `from:to` holding `b`, or `0`.
@inline function _mp_next_byte(bytes::AbstractVector{UInt8}, b::UInt8, from::Int, to::Int)::Int
    j = findnext(isequal(b), view(bytes, from:to), 1)
    return j === nothing ? 0 : from + j - 1
end

# The checks on a delimiter found at `i:end_index`, as HTTP.jl's `find_multipart_boundary` makes
# them, with one loosening: a closing delimiter may end the body, with nothing but transport
# padding after it (RFC 2046 §5.1.1, `close-delimiter transport-padding [CRLF epilogue]`), where
# HTTP.jl requires a CRLF (#981).
function _mp_delimiter_line(bytes::AbstractVector{UInt8}, i::Int, end_index::Int)::Tuple{Bool, Int, Int}
    n = length(bytes)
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
    terminating && end_index == n && return true, i, n
    (end_index < n - 1 && bytes[end_index+1] == _MP_CR && bytes[end_index+2] == _MP_LF) ||
        throw(MultipartMalformed("a boundary delimiter is not followed by CRLF"))
    return terminating, i, end_index + 2
end

# Every delimiter, as `(line start, line end)`, refusing more than `max_parts` parts as soon as the
# scan passes one too many: `n` delimiters enclose `n - 1` parts. `0` means no cap.
function _mp_find_delimiters(bytes::AbstractVector{UInt8}, delimiter::MultipartDelimiter, max_parts::Int)::Vector{Tuple{Int, Int}}
    found = Tuple{Int, Int}[]
    start = 1
    while true
        terminating, line_start, line_end = _mp_find_delimiter(bytes, delimiter, start)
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

# The headers in `first:first+header_end-1`, the blank line excluded (#1008): its CRLF-terminated
# lines, less the continuation lines. A line that starts with SP or HTAB continues the header before
# it (obs-fold, RFC 7230 §3.2.4), so a folded header counts once, and `MULTIPART_MAX_PART_HEADERS`
# means headers, as its name says. What folding costs stays bounded by the byte cap
# `_mp_header_end` already applied. The first line counts whatever it starts with: there is no
# header before it to continue.
function _mp_header_count(bytes::AbstractVector{UInt8}, first::Int, header_end::Int)::Int
    headers = 0
    line = first
    @inbounds for k in first:(first + header_end - 4)
        if bytes[k] == _MP_CR && bytes[k+1] == _MP_LF
            (line == first || !_mp_is_blank(bytes[line])) && (headers += 1)
            line = k + 2
        end
    end
    return headers
end

# ---------------------------------------------------------------------------------------------
# The part headers, read byte by byte (#981). HTTP.jl reads them with four regexes:
#
#     disposition  r"^content-disposition:[ \t]*form-data;[ \t]*(.*)\r\n"imx
#     pair         r"^[ \t]*([!#$%&'*+\-.^_`|~[:alnum:]]+)[ \t]*=[ \t]*"(.*?)";?"x
#     flag         r"^[ \t]*([!#$%&'*+\-.^_`|~[:alnum:]]+);?"x
#     content type r"^content-type:[ \t]*(\S*[^;\s])"im
#
# compiled with Julia's default PCRE options, which include UTF, UCP and MATCH_INVALID_UTF. The
# readers below give the same answers, which is what the differential test in
# `test/multipart_parser_tests.jl` holds them to, and what each rule mirrors:
# - `^` in multiline mode is the header's start or the byte after an LF (PCRE's newline is LF
#   alone, so `.` matches a CR);
# - an invalid UTF-8 sequence matches nothing, so a match cannot run across one;
# - caseless matching folds Unicode, so the `s` of `disposition` also matches `ſ` (U+017F);
# - with UCP, `\s` is Unicode white space plus U+180E, and `[:alnum:]` is a letter or number.
#   Here that is `isletter`/`isnumeric`, whose tables are newer than PCRE's: a letter assigned
#   after PCRE's Unicode version is a token byte here and not there.
# Do not go back to a regex per pair: a run at each offset of the disposition line checks the rest of
# the line's UTF-8 again, so a long parameter list costs quadratic time; these readers make one pass.

# The code point at `k` (no later than `last`) and its length, or `(0, 0)` for an invalid UTF-8
# sequence: overlong, surrogate, past U+10FFFF or cut short.
function _mp_codepoint(bytes::AbstractVector{UInt8}, k::Int, last::Int)::Tuple{UInt32, Int}
    b = bytes[k]
    b < 0x80 && return UInt32(b), 1
    if 0xc2 <= b <= 0xdf
        k + 1 <= last || return UInt32(0), 0
        c = bytes[k+1]
        0x80 <= c <= 0xbf || return UInt32(0), 0
        return (UInt32(b & 0x1f) << 6) | UInt32(c & 0x3f), 2
    elseif 0xe0 <= b <= 0xef
        k + 2 <= last || return UInt32(0), 0
        c, d = bytes[k+1], bytes[k+2]
        lo = b == 0xe0 ? 0xa0 : 0x80
        hi = b == 0xed ? 0x9f : 0xbf
        (lo <= c <= hi && 0x80 <= d <= 0xbf) || return UInt32(0), 0
        return (UInt32(b & 0x0f) << 12) | (UInt32(c & 0x3f) << 6) | UInt32(d & 0x3f), 3
    elseif 0xf0 <= b <= 0xf4
        k + 3 <= last || return UInt32(0), 0
        c, d, e = bytes[k+1], bytes[k+2], bytes[k+3]
        lo = b == 0xf0 ? 0x90 : 0x80
        hi = b == 0xf4 ? 0x8f : 0xbf
        (lo <= c <= hi && 0x80 <= d <= 0xbf && 0x80 <= e <= 0xbf) || return UInt32(0), 0
        return (UInt32(b & 0x07) << 18) | (UInt32(c & 0x3f) << 12) | (UInt32(d & 0x3f) << 6) |
               UInt32(e & 0x3f), 4
    end
    return UInt32(0), 0
end

# `\s` under UCP: Unicode White_Space, and U+180E, which PCRE still counts.
function _mp_is_space(c::UInt32)::Bool
    c < 0x80 && return (0x09 <= c <= 0x0d) || c == 0x20
    return c == 0x85 || c == 0xa0 || c == 0x1680 || c == 0x180e || (0x2000 <= c <= 0x200a) ||
           c == 0x2028 || c == 0x2029 || c == 0x202f || c == 0x205f || c == 0x3000
end

# A code point of the parameter token class `[!#$%&'*+\-.^_`|~[:alnum:]]`.
function _mp_is_token(c::UInt32)::Bool
    if c < 0x80
        b = UInt8(c)
        return (UInt8('a') <= b <= UInt8('z')) || (UInt8('A') <= b <= UInt8('Z')) ||
               (UInt8('0') <= b <= UInt8('9')) || b in b"!#$%&'*+-.^_`|~"
    end
    ch = Char(c)
    return isletter(ch) || isnumeric(ch)
end

_mp_is_blank(b::UInt8) = b == _MP_SPACE || b == _MP_HTAB

# `k` past any `[ \t]`, no further than `last + 1`.
function _mp_skip_blanks(bytes::AbstractVector{UInt8}, k::Int, last::Int)::Int
    while k <= last && _mp_is_blank(bytes[k])
        k += 1
    end
    return k
end

# The index past a caseless match of the lowercase ASCII literal `lit` at `k`, or `0`. A letter
# matches either case, and `s` also matches `ſ` (U+017F, bytes C5 BF), as PCRE's caseless UTF
# matching does; no other code point folds to a letter of the literals this reads.
function _mp_caseless(bytes::AbstractVector{UInt8}, k::Int, last::Int, lit::Base.CodeUnits{UInt8, String})::Int
    for c in lit
        k <= last || return 0
        b = bytes[k]
        if UInt8('a') <= c <= UInt8('z')
            if (b | 0x20) == c
                k += 1
            elseif c == UInt8('s') && b == 0xc5 && k + 1 <= last && bytes[k+1] == 0xbf
                k += 2
            else
                return 0
            end
        else
            b == c || return 0
            k += 1
        end
    end
    return k
end

# The next line start at or after `k` within `first:last`: `k` itself if it is `first` or follows
# an LF, otherwise the byte after the next LF; `0` when there is none.
function _mp_next_line(bytes::AbstractVector{UInt8}, k::Int, first::Int, last::Int)::Int
    k > last && return 0
    (k == first || bytes[k-1] == _MP_LF) && return k
    while k <= last
        bytes[k] == _MP_LF && return k + 1 <= last ? k + 1 : 0
        k += 1
    end
    return 0
end

# The disposition's parameter text: the range after `form-data;[ \t]*` on the first line of
# `first:last` that the disposition regex matches, or `nothing`. `(.*)\r\n` takes the line up to
# the CR before its LF, and fails on a line an invalid sequence breaks before the LF.
function _mp_disposition(bytes::AbstractVector{UInt8}, first::Int, last::Int)::Union{Nothing, UnitRange{Int}}
    line = first
    while line != 0
        k = _mp_caseless(bytes, line, last, codeunits("content-disposition:"))
        k == 0 || (k = _mp_caseless(bytes, _mp_skip_blanks(bytes, k, last), last, codeunits("form-data;")))
        if k != 0
            k = _mp_skip_blanks(bytes, k, last)
            j = k
            while j <= last && bytes[j] != _MP_LF
                c, len = _mp_codepoint(bytes, j, last)
                len == 0 && break
                j += len
            end
            j <= last && bytes[j] == _MP_LF && j - 1 >= k && bytes[j-1] == _MP_CR && return k:(j - 2)
        end
        line = _mp_next_line(bytes, line + 1, first, last)
    end
    return nothing
end

# The end of the token at `k` (exclusive), or `k` itself when no token starts there.
function _mp_token_end(bytes::AbstractVector{UInt8}, k::Int, last::Int)::Int
    while k <= last
        c, len = _mp_codepoint(bytes, k, last)
        (len == 0 || !_mp_is_token(c)) && return k
        k += len
    end
    return k
end

# The declared content type: the first line of `first:last` that the content-type regex matches,
# as a range, or `nothing`. `(\S*[^;\s])` is the run of non-space code points after the colon,
# less any `;` that ends it, and must keep at least one code point.
function _mp_content_type(bytes::AbstractVector{UInt8}, first::Int, last::Int)::Union{Nothing, UnitRange{Int}}
    line = first
    while line != 0
        k = _mp_caseless(bytes, line, last, codeunits("content-type:"))
        if k != 0
            k = _mp_skip_blanks(bytes, k, last)
            j = k
            keep = 0                       # the index past the last code point that is not `;`
            while j <= last
                c, len = _mp_codepoint(bytes, j, last)
                (len == 0 || _mp_is_space(c)) && break
                j += len
                c == UInt32(';') || (keep = j)
            end
            keep > k && return k:(keep - 1)
        end
        line = _mp_next_line(bytes, line + 1, first, last)
    end
    return nothing
end

# One part, or `nothing` for a part HTTP.jl skips: no `Content-Disposition: form-data` header, or
# one without a `name`. Mirrors `parse_multipart_chunk(chunk; require_contentdisposition = true)`.
# The header bytes are read in place; only the name, filename and content type are copied.
function _mp_parse_part(bytes::AbstractVector{UInt8}, first::Int, last::Int)::Union{MultipartPart, Nothing}
    header_end = _mp_header_end(bytes, first, last)
    _mp_header_count(bytes, first, header_end) > MULTIPART_MAX_PART_HEADERS &&
        throw(MultipartHeaderTooLarge("a part has more than $MULTIPART_MAX_PART_HEADERS headers"))
    headers = _mp_part_headers(bytes, first, first + header_end - 1)
    headers === nothing && return nothing
    name, filename, content_type, utf8 = headers
    range = (first + header_end):last
    return MultipartPart(name, something(filename, ""), filename !== nothing, content_type, utf8, range)
end

# The name, filename (`nothing` when none is declared), content type and `utf8` the header section
# `first:hlast` declares, or `nothing` for a part HTTP.jl skips. No cap applies here: the caller
# has checked the section against the header cap.
function _mp_part_headers(bytes::AbstractVector{UInt8}, first::Int, hlast::Int)::Union{Nothing, Tuple{String, Union{Nothing, String}, String, Bool}}
    params = _mp_disposition(bytes, first, hlast)
    params === nothing && return nothing
    name = nothing
    filename = nothing
    k = params.start
    plast = params.stop
    # `params` holds no LF and no invalid sequence, so every byte in it is part of a code point
    # `.` matches.
    while k <= plast
        key = _mp_skip_blanks(bytes, k, plast)
        key_end = _mp_token_end(bytes, key, plast)
        key_end == key && break                              # neither a pair nor a flag
        # A pair: `key[ \t]*=[ \t]*"value"`, the value up to the next quote, then an optional `;`.
        eq = _mp_skip_blanks(bytes, key_end, plast)
        if eq <= plast && bytes[eq] == UInt8('=')
            open = _mp_skip_blanks(bytes, eq + 1, plast)
            if open <= plast && bytes[open] == UInt8('"')
                close = open + 1
                while close <= plast && bytes[close] != UInt8('"')
                    close += 1
                end
                if close <= plast
                    if _mp_bytes_equal(bytes, key, key_end - 1, codeunits("name"))
                        name = String(bytes[(open + 1):(close - 1)])
                    elseif _mp_bytes_equal(bytes, key, key_end - 1, codeunits("filename"))
                        filename = String(bytes[(open + 1):(close - 1)])
                    end
                    k = close + 1
                    k <= plast && bytes[k] == UInt8(';') && (k += 1)
                    continue
                end
            end
        end
        # A flag: the token, then an optional `;`.
        k = key_end
        k <= plast && bytes[k] == UInt8(';') && (k += 1)
    end
    name === nothing && return nothing
    declared = _mp_content_type(bytes, first, hlast)
    declared === nothing && return name, filename, "text/plain", true
    return name, filename, String(bytes[declared]), _mp_charset_is_utf8(bytes, declared.start, hlast)
end

# Whether the content-type value at `k` declares no `charset`, or one whose text is UTF-8: UTF-8 itself
# or US-ASCII. The range `_mp_content_type` returns ends at the first space, so `text/plain;
# charset=x` has its parameter past it: this reads to the end of the header, over folded lines too.
function _mp_charset_is_utf8(bytes::AbstractVector{UInt8}, k::Int, last::Int)::Bool
    quoted = false
    while k <= last
        b = bytes[k]
        k += 1
        if b == UInt8('\n')
            k <= last && _mp_is_blank(bytes[k]) || return true
        elseif b == UInt8('"')
            quoted = !quoted
        elseif b == UInt8(';') && !quoted
            value = _mp_caseless(bytes, _mp_skip_folds(bytes, k, last), last, codeunits("charset"))
            value == 0 && continue
            value = _mp_skip_folds(bytes, value, last)
            (value <= last && bytes[value] == UInt8('=')) || continue
            value = _mp_skip_folds(bytes, value + 1, last)
            value <= last && bytes[value] == UInt8('"') && (value += 1)
            stop = value
            while stop <= last && !(bytes[stop] in b"\"; \t\r\n")
                stop += 1
            end
            stop == value && return true                  # `charset=` names none
            for name in (codeunits("utf-8"), codeunits("utf8"), codeunits("us-ascii"), codeunits("ascii"))
                _mp_caseless(bytes, value, stop - 1, name) == stop && return true
            end
            return false
        end
    end
    return true
end

_mp_skip_folds(bytes::AbstractVector{UInt8}, k::Int, last::Int)::Int =
    something(findnext(b -> !(b in b" \t\r\n"), view(bytes, 1:last), k), last + 1)

@inline function _mp_bytes_equal(bytes::AbstractVector{UInt8}, from::Int, to::Int, lit::Base.CodeUnits{UInt8, String})::Bool
    to - from + 1 == length(lit) || return false
    l = 1
    @inbounds for k in from:to
        bytes[k] == lit[l] || return false
        l += 1
    end
    return true
end


"""
    multipart_parts(bytes, boundary, max_parts) -> Vector{MultipartPart}

The named parts of the `multipart/form-data` body `bytes` (RFC 7578, RFC 2046 §5.1.1), delimited
by `boundary`, in body order. Throws `MultipartTooManyParts` past `max_parts` parts (`0` for no
cap), `MultipartHeaderTooLarge` for a part over the header cap, and `MultipartMalformed` for a
body HTTP.jl's parser rejects, except a closing delimiter that ends the body (RFC 2046 §5.1.1),
which is accepted (#981). A part with no `Content-Disposition: form-data; name="…"` is
skipped, and so is a part with no headers at all.
"""
function multipart_parts(bytes::AbstractVector{UInt8}, boundary::AbstractString, max_parts::Integer)::Vector{MultipartPart}
    Base.require_one_based_indexing(bytes)
    parts = MultipartPart[]
    delimiters = _mp_find_delimiters(bytes, MultipartDelimiter(boundary), Int(max_parts))
    for k in 1:(length(delimiters) - 1)
        part = _mp_parse_part(bytes, delimiters[k][2] + 1, delimiters[k+1][1] - 1)
        part === nothing || push!(parts, part)
    end
    return parts
end

# ── The incremental parser ──────────────────────────────────────────────────────────────────────
#
# The same rules as `multipart_parts`, for a body that arrives in chunks (#1026): the parser behind
# the streamed part reader (`src/core/partreader.jl`). `multipart_parts` is its oracle:
# `test/multipart_parser_tests.jl` holds the two to the same parts, bytes and refusals for every way
# of cutting a body.
#
# What it may have to hold back at the end of a chunk is a delimiter that has only begun: the
# longest suffix of the bytes so far that is a prefix of `line = "\r\n--boundary"`. Those bytes are
# known, so the state is their count, `h`, and a held-back piece of content is a range in `line`.
# `line` starts with its only CR (a boundary holds no CR or LF), so when the next byte does not
# continue it, no shorter suffix does either, and everything held back is content. A body and a
# part both start with `h = 2`: a delimiter right there is at the start of a line. Only a header
# section is buffered, because its readers need it whole.

"What a `MultipartEvent` reports. See `next_event!`."
@enum MultipartEventKind::UInt8 MP_MORE MP_PART_BEGIN MP_CONTENT MP_PART_END MP_FINISHED

"""
    MultipartEvent

One step of a `MultipartParser`: its `kind`; `next`, the index in the chunk to continue from; and,
for `MP_CONTENT`, the piece of content `lo:hi`, a range in the parser's own `line` when `held` is
set and in the chunk otherwise. `multipart_content` returns the bytes either way.
"""
struct MultipartEvent
    kind::MultipartEventKind
    held::Bool
    next::Int
    lo::Int
    hi::Int
end
MultipartEvent(kind::MultipartEventKind, next::Int) = MultipartEvent(kind, false, next, 1, 0)

"What a named part declares: `MultipartPart` without the content."
struct MultipartPartHead
    name::String
    filename::String
    has_filename::Bool
    content_type::String
    utf8::Bool
end

const _MPS_SCAN = 0x01        # the preamble, a part's content, or a skipped part, up to a delimiter
const _MPS_PART_END = 0x02    # a delimiter has matched; the part it ends is not reported yet
const _MPS_AFTER = 0x03       # right after `--boundary`
const _MPS_DASH = 0x04        # one dash after it
const _MPS_PAD = 0x05         # transport padding
const _MPS_CR = 0x06          # the CR that ends the delimiter line
const _MPS_CLOSE_PAD = 0x07   # after `--boundary--`, padding included: the body may end here
const _MPS_CLOSE_CR = 0x08
const _MPS_HEADERS = 0x09     # a part's header section
const _MPS_HEADERS_END = 0x0a # its blank line has arrived; the next bytes may make it a delimiter's
const _MPS_FINISHED = 0x0b
const _MPS_REFUSED = 0x0c

"""
    MultipartParser(boundary, max_parts)

The state of one `multipart/form-data` body fed in chunks: `next_event!` reads it, `finish!` ends
it. `max_parts` caps the parts, skipped ones included (`0` for no cap). `part` is the part last
begun, until the next one begins.

It holds one part's header section at most: `MULTIPART_MAX_PART_HEADER_BYTES` plus the length of a
delimiter line, whatever the size of the body.
"""
mutable struct MultipartParser
    const delimiter::MultipartDelimiter
    const line::Vector{UInt8}           # "\r\n--boundary"
    const max_parts::Int
    const head::Vector{UInt8}           # the header section being read
    phase::UInt8
    q::Int                              # the automaton's row offset, when `h == 0`
    h::Int                              # bytes held back: `line[1:h]`
    skip::Int                           # how many of those belong to the header section
    named::Bool                         # the part being read is reported
    opened::Int                         # parts begun
    head_line::Int                      # where the header line being read starts in `head`
    headers::Int
    part::MultipartPartHead
    refusal::Union{Nothing, MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts}
end

function MultipartParser(boundary::AbstractString, max_parts::Integer)
    any(b -> b == _MP_CR || b == _MP_LF, codeunits(boundary)) &&
        throw(ArgumentError("a multipart boundary holds no CR or LF"))
    delimiter = MultipartDelimiter(boundary)
    return MultipartParser(delimiter, vcat(UInt8[_MP_CR, _MP_LF], delimiter.pattern), Int(max_parts), UInt8[],
                           _MPS_SCAN, 0, 2, 0, false, 0, 1, 0, MultipartPartHead("", "", false, "", true), nothing)
end

@noinline function _mps_refuse!(p::MultipartParser, e::Union{MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts})::Union{}
    p.phase = _MPS_REFUSED
    p.refusal = e
    throw(e)
end

"""
    next_event!(p, chunk, lo, hi) -> MultipartEvent

Read the body bytes `chunk[lo:hi]`, which follow the ones `p` has read, up to the next event:

- `MP_PART_BEGIN`: a named part begins; `p.part` holds its name, filename and content type;
- `MP_CONTENT`: a piece of its content, `multipart_content(p, chunk, event)`;
- `MP_PART_END`: the part has ended;
- `MP_MORE`: every byte given has been read. Call again with the next chunk, or `finish!`;
- `MP_FINISHED`: the closing delimiter has been read. The rest of the chunk, and any later one, is
  the epilogue and is ignored.

Until `MP_MORE` or `MP_FINISHED`, call again with the same chunk and `lo = event.next`. A chunk may
have any size, zero included. A part with no name, or no headers, is skipped: it has no events.

The content is not copied. A piece is a range in `chunk`, so it is valid as long as the caller
leaves those bytes alone, or in `p.line`, bytes an earlier chunk ended with, which stay valid as
long as `p` does.

**Everything reported is provisional until `MP_FINISHED`**: a part is reported before the bytes
after it have been read, and those may still make the body malformed. A caller that is refused must
discard what it received.

Throws what `multipart_parts` throws, for the same bodies: `MultipartMalformed`,
`MultipartHeaderTooLarge` or `MultipartTooManyParts`, the last as soon as a part over the cap
begins. A body with two defects may be refused here for the one that comes first in the body, and
there for the other. After a refusal every call throws the same exception.
"""
function next_event!(p::MultipartParser, chunk::AbstractVector{UInt8}, lo::Int, hi::Int)::MultipartEvent
    Base.require_one_based_indexing(chunk)
    (1 <= lo && hi <= length(chunk)) || throw(BoundsError(chunk, lo:hi))
    k = lo
    while true
        phase = p.phase
        if phase == _MPS_REFUSED
            _mps_rethrow(p)
        elseif phase == _MPS_FINISHED
            return MultipartEvent(MP_FINISHED, max(k, hi + 1))
        elseif phase == _MPS_PART_END
            p.phase = _MPS_AFTER
            if p.named
                p.named = false
                return MultipartEvent(MP_PART_END, k)
            end
        elseif k > hi
            return MultipartEvent(MP_MORE, k)
        elseif phase == _MPS_SCAN
            event = _mps_scan!(p, chunk, k, hi)
            event.kind == MP_CONTENT && return event
            k = event.next
        elseif phase == _MPS_HEADERS
            k = _mps_headers!(p, chunk, k, hi)
        elseif phase == _MPS_HEADERS_END
            k = _mps_headers_end!(p, chunk, k, hi)
            p.phase == _MPS_SCAN && p.named && return MultipartEvent(MP_PART_BEGIN, k)
        else
            k = _mps_delimiter_line!(p, chunk, k, hi)
        end
    end
end

"""
    finish!(p) -> MultipartEvent

The body has ended. Returns `MP_FINISHED` when it is complete, which only this call can tell for a
closing delimiter with no CRLF after it, and throws `MultipartMalformed` otherwise. Call it after
`MP_MORE`.
"""
function finish!(p::MultipartParser)::MultipartEvent
    phase = p.phase
    phase == _MPS_REFUSED && _mps_rethrow(p)
    if phase == _MPS_CLOSE_PAD || phase == _MPS_FINISHED
        p.phase = _MPS_FINISHED
        return MultipartEvent(MP_FINISHED, 1)
    end
    scanning = phase == _MPS_SCAN || phase == _MPS_HEADERS || phase == _MPS_HEADERS_END
    _mps_refuse!(p, MultipartMalformed(!scanning ? "a boundary delimiter is not followed by CRLF" :
                                       p.opened == 0 ? "it has no boundary delimiter" :
                                                       "its closing boundary delimiter is missing"))
end

"The bytes of an `MP_CONTENT` event, as a view: `chunk` is the one its `next_event!` was given."
multipart_content(p::MultipartParser, chunk::AbstractVector{UInt8}, event::MultipartEvent) =
    event.held ? view(p.line, event.lo:event.hi) : view(chunk, event.lo:event.hi)

@noinline function _mps_rethrow(p::MultipartParser)::Union{}
    e = p.refusal
    e === nothing && error("unreachable: refused with no refusal")
    throw(e)
end

# How many of the last bytes of `bytes[first:last]` are a prefix of "\r\n--boundary", when the
# automaton has matched `matched` bytes of `--boundary` at `last`.
@inline function _mps_held(bytes::AbstractVector{UInt8}, first::Int, last::Int, matched::Int)::Int
    if matched > 0
        s = last - matched + 1
        return s - 2 >= first && bytes[s-2] == _MP_CR && bytes[s-1] == _MP_LF ? matched + 2 : 0
    end
    bytes[last] == _MP_CR && return 1
    return last > first && bytes[last] == _MP_LF && bytes[last-1] == _MP_CR ? 2 : 0
end

# `chunk[lo:hi]` up to the next delimiter: an `MP_CONTENT` event, or `MP_MORE` when there is none to
# report before `next`. The loop is `_mp_find_delimiter`'s, resumed from `p.q`.
function _mps_scan!(p::MultipartParser, chunk::AbstractVector{UInt8}, lo::Int, hi::Int)::MultipartEvent
    line = p.line
    k = lo
    while p.h > 0
        k > hi && return MultipartEvent(MP_MORE, k)
        h = p.h
        if chunk[k] == line[h+1]
            k += 1
            p.h = h + 1
            if h + 1 == length(line)
                p.h = 0
                p.skip = 0
                p.phase = _MPS_PART_END
                return MultipartEvent(MP_MORE, k)
            end
        else
            from = p.skip + 1
            p.q = max(0, h - 2) * p.delimiter.width
            p.h = 0
            p.skip = 0
            p.named && from <= h && return MultipartEvent(MP_CONTENT, true, k, from, h)
        end
    end
    k > hi && return MultipartEvent(MP_MORE, k)

    first = k
    class = p.delimiter.class
    next = p.delimiter.next
    width = p.delimiter.width
    first_byte = p.delimiter.pattern[1]
    m = length(p.delimiter.pattern)
    matched = m * width
    q = p.q
    idle = 0
    while k <= hi
        window_end = min(hi, k + _MP_SCAN_WINDOW)
        while k <= window_end
            q = Int(@inbounds next[q + class[chunk[k] + 1] + 1])
            idle = ifelse(q == 0, idle + 1, 0)
            if idle >= 2
                idle = 0
                j = k < window_end ? _mp_next_byte(chunk, first_byte, k + 1, window_end) : 0
                k = j == 0 ? window_end + 1 : j
                continue
            end
            if q == matched
                # A match whose CRLF is not in `first:k` is mid-line: had an earlier chunk ended with
                # that CRLF, it would have been held back, and matched in the loop above.
                s = k - m + 1
                (s - 2 >= first && chunk[s-2] == _MP_CR && chunk[s-1] == _MP_LF) ||
                    _mps_refuse!(p, MultipartMalformed("a boundary delimiter is not at the start of a line"))
                p.q = 0
                p.phase = _MPS_PART_END
                return _mps_piece(p, first, s - 3, k + 1)
            end
            k += 1
        end
        GC.safepoint()
    end
    p.q = q
    p.h = _mps_held(chunk, first, hi, q ÷ width)
    return _mps_piece(p, first, hi - p.h, hi + 1)
end

@inline _mps_piece(p::MultipartParser, first::Int, last::Int, next::Int)::MultipartEvent =
    p.named && first <= last ? MultipartEvent(MP_CONTENT, false, next, first, last) : MultipartEvent(MP_MORE, next)

# The rest of a delimiter line, after `--boundary`: `_mp_delimiter_line`'s checks, a byte at a time.
# Padding has no limit, so none of it is kept. Returns the index after the last byte read.
function _mps_delimiter_line!(p::MultipartParser, chunk::AbstractVector{UInt8}, lo::Int, hi::Int)::Int
    phase = p.phase
    k = lo
    while k <= hi
        b = chunk[k]
        k += 1
        if (phase == _MPS_AFTER || phase == _MPS_PAD) && _mp_is_blank(b)
            phase = _MPS_PAD
        elseif (phase == _MPS_AFTER || phase == _MPS_PAD) && b == _MP_CR
            phase = _MPS_CR
        elseif phase == _MPS_AFTER && b == _MP_DASH
            phase = _MPS_DASH
        elseif phase == _MPS_DASH && b == _MP_DASH
            phase = _MPS_CLOSE_PAD
        elseif phase == _MPS_CLOSE_PAD && _mp_is_blank(b)
        elseif phase == _MPS_CLOSE_PAD && b == _MP_CR
            phase = _MPS_CLOSE_CR
        elseif phase == _MPS_CR && b == _MP_LF
            p.opened += 1
            p.max_parts > 0 && p.opened > p.max_parts && _mps_refuse!(p, MultipartTooManyParts(p.max_parts))
            empty!(p.head)
            p.head_line = 1
            p.headers = 0
            p.q = 0
            p.phase = _MPS_HEADERS
            return k
        elseif phase == _MPS_CLOSE_CR && b == _MP_LF
            p.phase = _MPS_FINISHED
            return k
        else
            _mps_refuse!(p, MultipartMalformed("a boundary delimiter is not followed by CRLF"))
        end
        (k & (_MP_SCAN_WINDOW - 1)) == 0 && GC.safepoint()
    end
    p.phase = phase
    return k
end

# A part's header section, up to the blank line that ends it, with the caps applied as its bytes
# arrive. The bytes are buffered in `p.head`. Returns the index after the last byte read.
function _mps_headers!(p::MultipartParser, chunk::AbstractVector{UInt8}, lo::Int, hi::Int)::Int
    head = p.head
    class = p.delimiter.class
    next = p.delimiter.next
    width = p.delimiter.width
    m = length(p.delimiter.pattern)
    cap = MULTIPART_MAX_PART_HEADER_BYTES
    k = lo
    while k <= hi
        b = chunk[k]
        k += 1
        push!(head, b)
        n = length(head)
        p.q = Int(@inbounds next[p.q + class[b + 1] + 1])
        if p.q == m * width
            s = n - m + 1
            (s == 1 || (s >= 3 && head[s-2] == _MP_CR && head[s-1] == _MP_LF)) ||
                _mps_refuse!(p, MultipartMalformed("a boundary delimiter is not at the start of a line"))
            _mps_refuse!(p, MultipartMalformed("a part has no blank line ending its headers"))
        end
        if b == _MP_LF && n >= 2 && head[n-1] == _MP_CR
            if n - 1 > p.head_line
                # `_mp_header_count`'s rule, a line at a time: a folded line is not a header.
                (p.head_line == 1 || !_mp_is_blank(head[p.head_line])) && (p.headers += 1)
                p.headers > MULTIPART_MAX_PART_HEADERS &&
                    _mps_refuse!(p, MultipartHeaderTooLarge("a part has more than $MULTIPART_MAX_PART_HEADERS headers"))
            elseif n <= cap
                p.h = 2
                p.phase = _MPS_HEADERS_END
                return k
            end
            p.head_line = n + 1
        end
        # Past the cap, the last bytes may still be the CRLF and `--boundary` that end the part.
        n > cap && n - _mps_held(head, 1, n, p.q ÷ width) > cap &&
            _mps_refuse!(p, MultipartHeaderTooLarge("a part's header section is over $cap bytes"))
    end
    return k
end

# After the blank line. Its CRLF may be the one before a delimiter, and then the part has no blank
# line, so the part begins only at the first byte that rules that out, which is left unread.
function _mps_headers_end!(p::MultipartParser, chunk::AbstractVector{UInt8}, lo::Int, hi::Int)::Int
    k = lo
    while k <= hi
        if chunk[k] != p.line[p.h+1]
            declared = _mp_part_headers(p.head, 1, length(p.head))
            if declared === nothing
                p.named = false
            else
                name, filename, content_type, utf8 = declared
                p.named = true
                p.part = MultipartPartHead(name, something(filename, ""), filename !== nothing, content_type, utf8)
            end
            p.skip = 2
            p.phase = _MPS_SCAN
            return k
        end
        k += 1
        p.h += 1
        p.h == length(p.line) && _mps_refuse!(p, MultipartMalformed("a part has no blank line ending its headers"))
    end
    return k
end
