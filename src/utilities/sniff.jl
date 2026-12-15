# Included into `Util` before `misc.jl`: content sniffing, the third choice of `Util.response`'s
# `Content-Type` (after a caller's header and a template's `mime_type`), and so part of the
# templating markup sink (nitro-core §4). It replaced `HTTP.sniff` (#1049 step 1).
#
# Ported from HTTP.jl's `src/http_sniff.jl` (HTTP 2.16.0): the WHATWG MIME-sniffing table in the
# order Go's `net/http` `DetectContentType` checks it, plus HTTP.jl's JSON detection. HTTP.jl is
# MIT-licensed: Copyright (c) 2026: https://github.com/JuliaWeb/HTTP.jl/graphs/contributors. The
# notice is in `LICENSE.md`.
#
# HTTP.jl stays the reference: `test/sniff_tests.jl` holds the differential test, which requires
# `sniff(x) == HTTP.sniff(x)` on a corpus with one case per signature and on seeded random input.
# The port answers exactly as HTTP.jl's does. Its departures change no answer:
#   - the whitespace `Set{UInt8}` is a predicate over the same five bytes, `_sniff_ws`;
#   - `sniff(::AbstractString)` reads the string's code units in place instead of copying them;
#   - `sniff(::IO)` is not ported: Nitro has no caller for it.
# Kept on purpose: `_sniff_number_buffer` copies the whole tail of the input from the number's
# first byte, not only the 512-byte window, as HTTP.jl does. Bounding it would let a number that
# crosses the window parse differently from the oracle.

const _SNIFF_MAX_LENGTH = 512

# '\t', '\n', '\f', '\r', ' ': HTTP.jl's `_SNIFF_WHITESPACE`, without the `Set`.
@inline _sniff_ws(b::UInt8) = b == 0x09 || b == 0x0a || b == 0x0c || b == 0x0d || b == 0x20

function _sniff_next_byte(bytes::AbstractVector{UInt8}, i::Int, maxlen::Int)
    i += 1
    i >= maxlen && return true, 0x00, i
    return false, @inbounds(bytes[i]), i
end

function _sniff_ignore_whitespace(bytes::AbstractVector{UInt8}, i::Int, maxlen::Int)
    while true
        eof, b, i = _sniff_next_byte(bytes, i, maxlen)
        eof && return true, b, i
        _sniff_ws(b) || return false, b, i
    end
end

function _sniff_rest_of_string(bytes::AbstractVector{UInt8}, i::Int, maxlen::Int)
    while true
        eof, b, i = _sniff_next_byte(bytes, i, maxlen)
        eof && return i
        b == UInt8('"') && return i
        if b == UInt8('\\')
            # The escaped byte is skipped whatever it is, end of input included.
            _, _, i = _sniff_next_byte(bytes, i, maxlen)
        end
    end
end

# A NUL-terminated copy of `bytes[i:end]`, so `strtod` cannot read past the input, and local to
# the call, so concurrent sniffs share nothing.
function _sniff_number_buffer(bytes::AbstractVector{UInt8}, i::Int)::Vector{UInt8}
    n = length(bytes) - i + 1
    buf = Vector{UInt8}(undef, max(n, 0) + 1)
    @inbounds for k in 1:n
        buf[k] = bytes[i + k - 1]
    end
    @inbounds buf[end] = 0x00
    return buf
end

macro _sniff_expect(ch)
    return esc(quote
        eof, b, i = _sniff_ignore_whitespace(bytes, i, maxlen)
        eof && return true, i
        b == $ch || return false, i
    end)
end

# Whether `bytes`, from index `i + 1` and within `maxlen`, starts with a JSON value. Returns the
# answer and the index of the value's last byte. Running out of window counts as a match, as in
# HTTP.jl: a value cut off by the window is still taken for JSON.
function _sniff_isjson(bytes::AbstractVector{UInt8}, i::Int=0,
                       maxlen::Int=min(length(bytes), _SNIFF_MAX_LENGTH))
    isempty(bytes) && return false, 0
    eof, b, i = _sniff_ignore_whitespace(bytes, i, maxlen)
    eof && return true, i
    if b == UInt8('{')
        while true
            @_sniff_expect UInt8('"')
            i = _sniff_rest_of_string(bytes, i, maxlen)
            @_sniff_expect UInt8(':')
            ret, i = _sniff_isjson(bytes, i, maxlen)
            ret || return false, i
            eof, b, i = _sniff_ignore_whitespace(bytes, i, maxlen)
            (eof || b == UInt8('}')) && return true, i
            b == UInt8(',') || return false, i
        end
    elseif b == UInt8('[')
        array_index = i
        eof, b, i = _sniff_next_byte(bytes, i, maxlen)
        if b != UInt8(']')
            i = array_index
            while true
                ret, i = _sniff_isjson(bytes, i, maxlen)
                ret || return false, i
                eof, b, i = _sniff_ignore_whitespace(bytes, i, maxlen)
                (eof || b == UInt8(']')) && return true, i
                b == UInt8(',') || return false, i
            end
        end
    elseif b == UInt8('"')
        i = _sniff_rest_of_string(bytes, i, maxlen)
    elseif (UInt8('0') <= b <= UInt8('9')) || b == UInt8('-')
        numbytes = _sniff_number_buffer(bytes, i)
        endref = Ref{Ptr{UInt8}}(C_NULL)
        GC.@preserve numbytes begin
            startptr = pointer(numbytes)
            ccall(:jl_strtod_c, Float64, (Ptr{UInt8}, Ptr{Ptr{UInt8}}), startptr, endref)
            # The bytes `strtod` consumed (0 when it parsed nothing), so `i` lands on the last one.
            i += Int(endref[] - startptr) - 1
        end
    elseif b == UInt8('n')
        @_sniff_expect UInt8('u')
        @_sniff_expect UInt8('l')
        @_sniff_expect UInt8('l')
    elseif b == UInt8('t')
        @_sniff_expect UInt8('r')
        @_sniff_expect UInt8('u')
        @_sniff_expect UInt8('e')
    elseif b == UInt8('f')
        @_sniff_expect UInt8('a')
        @_sniff_expect UInt8('l')
        @_sniff_expect UInt8('s')
        @_sniff_expect UInt8('e')
    else
        return false, i
    end
    return true, i
end

# The signature kinds. Each list below holds at most four concrete types, so inference
# union-splits the `_sniff_match` and `_sniff_content_type` calls into static dispatch, which a
# `juliac --trim` image needs.

struct _SniffExact
    sig::Vector{UInt8}
    content_type::String
end

struct _SniffMasked
    mask::Vector{UInt8}
    pat::Vector{UInt8}
    skipws::Bool
    content_type::String
end

_SniffMasked(mask::Vector{UInt8}, pat::Vector{UInt8}, content_type::String) =
    _SniffMasked(mask, pat, false, content_type)

struct _SniffHTMLSig
    html::Vector{UInt8}
end

struct _SniffMP4Sig end
struct _SniffTextSig end
struct _SniffJSONSig end

_sniff_content_type(sig::_SniffExact)::String = sig.content_type
_sniff_content_type(sig::_SniffMasked)::String = sig.content_type
_sniff_content_type(::_SniffHTMLSig)::String = "text/html; charset=utf-8"
_sniff_content_type(::_SniffMP4Sig)::String = "video/mp4"
_sniff_content_type(::_SniffTextSig)::String = "text/plain; charset=utf-8"
_sniff_content_type(::_SniffJSONSig)::String = "application/json; charset=utf-8"

function _sniff_match(sig::_SniffExact, data::AbstractVector{UInt8}, ::Int)::Bool
    length(data) < length(sig.sig) && return false
    for i in eachindex(sig.sig)
        @inbounds sig.sig[i] == data[i] || return false
    end
    return true
end

function _sniff_match(sig::_SniffMasked, data::AbstractVector{UInt8}, firstnonws::Int)::Bool
    offset = (sig.skipws ? firstnonws : 1) - 1
    length(sig.pat) == length(sig.mask) || return false
    length(data) < length(sig.mask) + offset && return false
    for (i, mask) in enumerate(sig.mask)
        @inbounds((data[i+offset] & mask) == sig.pat[i]) || return false
    end
    return true
end

function _sniff_match(sig::_SniffHTMLSig, data::AbstractVector{UInt8}, firstnonws::Int)::Bool
    length(data) < length(sig.html) + firstnonws && return false
    for (i, b) in enumerate(sig.html)
        @inbounds db = data[i+firstnonws-1]
        if UInt8('A') <= b <= UInt8('Z')
            db &= 0xDF
        end
        b == db || return false
    end
    @inbounds tag_end = data[length(sig.html)+firstnonws]
    return tag_end == UInt8(' ') || tag_end == UInt8('>')
end

function _sniff_byte_equal(data1::AbstractVector{UInt8}, ind::Int, data2::Vector{UInt8})::Bool
    for i in eachindex(data2)
        @inbounds data1[ind+i-1] == data2[i] || return false
    end
    return true
end

const _SNIFF_MP4_FTYP = collect(codeunits("ftyp"))
const _SNIFF_MP4 = collect(codeunits("mp4"))

_sniff_big_endian_u32(bytes::AbstractVector{UInt8})::UInt32 =
    UInt32(bytes[4]) | UInt32(bytes[3]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[1]) << 24

function _sniff_match(::_SniffMP4Sig, data::AbstractVector{UInt8}, ::Int)::Bool
    length(data) < 12 && return false
    boxsize = _sniff_big_endian_u32(data)
    (boxsize % 4 != 0 || length(data) < boxsize) && return false
    _sniff_byte_equal(data, 5, _SNIFF_MP4_FTYP) || return false
    # `_sniff_byte_equal` reads `data[st:st+2]` under `@inbounds`, so the brand scan stops where
    # a 3-byte window still fits in `data`.
    laststart = min(Int(boxsize) + 1, length(data) - length(_SNIFF_MP4) + 1)
    for st in 9:4:laststart
        st == 13 && continue
        _sniff_byte_equal(data, st, _SNIFF_MP4) && return true
    end
    return false
end

function _sniff_match(::_SniffTextSig, data::AbstractVector{UInt8}, firstnonws::Int)::Bool
    for i in firstnonws:min(length(data), _SNIFF_MAX_LENGTH)
        @inbounds b = data[i]
        ((b <= 0x08) || b == 0x0B || (0x0E <= b <= 0x1A) || (0x1C <= b <= 0x1F)) && return false
    end
    return true
end

function _sniff_match(::_SniffJSONSig, data::AbstractVector{UInt8}, firstnonws::Int)::Bool
    matched, i = _sniff_isjson(data, firstnonws - 1)
    matched || return false
    # A valid JSON *prefix* is not enough: "2A" parses the leading number and leaves bytes
    # behind. The rest of the window must be whitespace.
    stop = min(length(data), _SNIFF_MAX_LENGTH)
    @inbounds for j in (i + 1):stop
        _sniff_ws(data[j]) || return false
    end
    return true
end

# Checked in this order, before `_SNIFF_FALLBACK_SIGNATURES`.
const _SNIFF_SIGNATURES = Union{_SniffHTMLSig,_SniffMasked,_SniffExact}[
    _SniffHTMLSig(collect(codeunits("<!DOCTYPE HTML"))),
    _SniffHTMLSig(collect(codeunits("<HTML"))),
    _SniffHTMLSig(collect(codeunits("<HEAD"))),
    _SniffHTMLSig(collect(codeunits("<SCRIPT"))),
    _SniffHTMLSig(collect(codeunits("<IFRAME"))),
    _SniffHTMLSig(collect(codeunits("<H1"))),
    _SniffHTMLSig(collect(codeunits("<DIV"))),
    _SniffHTMLSig(collect(codeunits("<FONT"))),
    _SniffHTMLSig(collect(codeunits("<TABLE"))),
    _SniffHTMLSig(collect(codeunits("<A"))),
    _SniffHTMLSig(collect(codeunits("<STYLE"))),
    _SniffHTMLSig(collect(codeunits("<TITLE"))),
    _SniffHTMLSig(collect(codeunits("<B"))),
    _SniffHTMLSig(collect(codeunits("<BODY"))),
    _SniffHTMLSig(collect(codeunits("<BR"))),
    _SniffHTMLSig(collect(codeunits("<P"))),
    _SniffHTMLSig(collect(codeunits("<!--"))),
    _SniffMasked(UInt8[0xff, 0xff, 0xff, 0xff, 0xff], collect(codeunits("<?xml")), true, "text/xml; charset=utf-8"),
    _SniffExact(collect(codeunits("%PDF-")), "application/pdf"),
    _SniffExact(collect(codeunits("%!PS-Adobe-")), "application/postscript"),
    _SniffMasked(UInt8[0xFF, 0xFF, 0x00, 0x00], UInt8[0xFE, 0xFF, 0x00, 0x00], "text/plain; charset=utf-16be"),
    _SniffMasked(UInt8[0xFF, 0xFF, 0x00, 0x00], UInt8[0xFF, 0xFE, 0x00, 0x00], "text/plain; charset=utf-16le"),
    _SniffMasked(UInt8[0xFF, 0xFF, 0xFF, 0x00], UInt8[0xEF, 0xBB, 0xBF, 0x00], "text/plain; charset=utf-8"),
    _SniffExact(collect(codeunits("GIF87a")), "image/gif"),
    _SniffExact(collect(codeunits("GIF89a")), "image/gif"),
    _SniffExact(UInt8[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "image/png"),
    _SniffExact(UInt8[0xFF, 0xD8, 0xFF], "image/jpeg"),
    _SniffExact(collect(codeunits("BM")), "image/bmp"),
    _SniffMasked(
        UInt8[0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
        UInt8['R', 'I', 'F', 'F', 0x00, 0x00, 0x00, 0x00, 'W', 'E', 'B', 'P', 'V', 'P'],
        "image/webp",
    ),
    _SniffExact(UInt8[0x00, 0x00, 0x01, 0x00], "image/vnd.microsoft.icon"),
    _SniffMasked(
        UInt8[0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF],
        UInt8['R', 'I', 'F', 'F', 0x00, 0x00, 0x00, 0x00, 'W', 'A', 'V', 'E'],
        "audio/wave",
    ),
    _SniffMasked(
        UInt8[0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF],
        UInt8['F', 'O', 'R', 'M', 0x00, 0x00, 0x00, 0x00, 'A', 'I', 'F', 'F'],
        "audio/aiff",
    ),
    _SniffMasked(UInt8[0xFF, 0xFF, 0xFF, 0xFF], collect(codeunits(".snd")), "audio/basic"),
    _SniffMasked(UInt8['O', 'g', 'g', 'S', 0x00], UInt8[0x4F, 0x67, 0x67, 0x53, 0x00], "application/ogg"),
    _SniffMasked(UInt8[0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], UInt8['M', 'T', 'h', 'd', 0x00, 0x00, 0x00, 0x06], "audio/midi"),
    _SniffMasked(UInt8[0xFF, 0xFF, 0xFF], collect(codeunits("ID3")), "audio/mpeg"),
    _SniffMasked(
        UInt8[0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF],
        UInt8['R', 'I', 'F', 'F', 0x00, 0x00, 0x00, 0x00, 'A', 'V', 'I', ' '],
        "video/avi",
    ),
    _SniffExact(UInt8[0x1A, 0x45, 0xDF, 0xA3], "video/webm"),
    _SniffExact(UInt8[0x52, 0x61, 0x72, 0x20, 0x1A, 0x07, 0x00], "application/x-rar-compressed"),
    _SniffExact(UInt8[0x50, 0x4B, 0x03, 0x04], "application/zip"),
    _SniffExact(UInt8[0x1F, 0x8B, 0x08], "application/x-gzip"),
]

const _SNIFF_FALLBACK_SIGNATURES = (_SniffMP4Sig(), _SniffJSONSig(), _SniffTextSig())

"""
    sniff(content::AbstractString) -> String
    sniff(bytes::AbstractVector{UInt8}) -> String

The `Content-Type` HTTP.jl's `sniff` would detect for `content`: the WHATWG table (HTML, XML,
PDF, images, audio, video, archives), then MP4, JSON and plain text, else
`application/octet-stream`. Only the first 512 bytes decide, except that a number in a JSON
value is read to its end.

Internal to `Util`, and called only by `Util.response` when no type
was given. Ported from HTTP.jl, which `test/sniff_tests.jl` compares it against.
"""
sniff(content::AbstractString)::String = sniff(codeunits(String(content)))

function sniff(bytes::AbstractVector{UInt8})::String
    firstnonws = 1
    while firstnonws < length(bytes) && _sniff_ws(bytes[firstnonws])
        firstnonws += 1
    end
    for sig in _SNIFF_SIGNATURES
        _sniff_match(sig, bytes, firstnonws) && return _sniff_content_type(sig)
    end
    for sig in _SNIFF_FALLBACK_SIGNATURES
        _sniff_match(sig, bytes, firstnonws) && return _sniff_content_type(sig)
    end
    return "application/octet-stream"
end
