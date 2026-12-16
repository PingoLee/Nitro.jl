# Nitro's own content sniffing (`src/utilities/sniff.jl`, #1049 step 1), against HTTP.jl's as the
# oracle. `Util.response` used to call `HTTP.sniff`; it now calls `Util.sniff`, a port that must
# answer exactly as `HTTP.sniff` does, for every input, in both of its forms (bytes and string).
#
# The corpus holds one case per signature of the table, each with the inputs that sit on either
# side of its rule (a tag followed by ' ', '>' or neither; a box size that fits or not; a JSON
# value that ends inside the 512-byte window, at it or past it). The generated inputs reach the
# branches no fixture names.

@testsetup module SniffFixtures
using HTTP
using Nitro
using Random
using Nitro.Core.Util: sniff

export sniff, same_as_http, fixture_corpus, generated_corpus

"""
The inputs on which `sniff` and `HTTP.sniff` disagree, as `(input, ours, theirs)` tuples, checking
the byte form and the string form of each input.
"""
function same_as_http(inputs)
    diffs = Tuple{Vector{UInt8}, String, String}[]
    for bytes in inputs
        for x in (bytes, String(copy(bytes)))
            ours, theirs = sniff(x), HTTP.sniff(x)
            ours == theirs || push!(diffs, (bytes, ours, theirs))
        end
    end
    return diffs
end

b(s::AbstractString) = Vector{UInt8}(codeunits(s))
b(v::AbstractVector) = UInt8[v...]

const HTML_TAGS = ("<!DOCTYPE HTML", "<HTML", "<HEAD", "<SCRIPT", "<IFRAME", "<H1", "<DIV", "<FONT",
                   "<TABLE", "<A", "<STYLE", "<TITLE", "<B", "<BODY", "<BR", "<P", "<!--")

function fixture_corpus()
    c = Vector{UInt8}[]
    # HTML: every tag, upper- and lower-case, followed by ' ', '>' and by neither, with and
    # without leading whitespace, and cut right after the tag.
    for tag in HTML_TAGS, t in (tag, lowercase(tag)), lead in ("", "  \t\r\n\f"), tail in (" x", ">x", "x", "")
        push!(c, b(lead * t * tail))
    end
    # XML skips leading whitespace; the binary signatures do not.
    append!(c, b.(["<?xml version=\"1.0\"?>", "  <?xml?>", "<?XML", "<?xm"]))
    append!(c, b.(["%PDF-1.7", " %PDF-1.7", "%PDF", "%!PS-Adobe-3.0", "%!PS-Adob"]))
    # The three byte-order marks, and each one cut short.
    append!(c, b.([[0xFE, 0xFF, 0x00, 0x41], [0xFF, 0xFE, 0x41, 0x00], [0xEF, 0xBB, 0xBF, 0x41],
                   [0xFE, 0xFF], [0xFF, 0xFE, 0x41], [0xEF, 0xBB, 0xBF]]))
    # Images.
    append!(c, b.(["GIF87a....", "GIF89a....", "GIF88a", "BM....", "B"]))
    append!(c, b.([[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00], [0x89, 0x50, 0x4E, 0x47],
                   [0xFF, 0xD8, 0xFF, 0xE0], [0xFF, 0xD8], [0x00, 0x00, 0x01, 0x00, 0x01],
                   [0x00, 0x00, 0x02, 0x00]]))
    riff(kind) = vcat(b("RIFF"), UInt8[0x10, 0x20, 0x30, 0x40], b(kind))
    append!(c, [riff("WEBPVP8 "), riff("WEBPXX"), riff("WAVEfmt "), riff("AVI LIST"), riff("WAV")])
    # Audio, video and archives.
    append!(c, [vcat(b("FORM"), UInt8[1, 2, 3, 4], b("AIFF")), vcat(b("FORM"), UInt8[1, 2, 3, 4], b("AIFC"))])
    append!(c, b.([".snd....", "OggS\0...", "OggS\x01..", "MThd\0\0\0\x06..", "MThd\0\0\0\x07",
                   "ID3\x03", "ID"]))
    append!(c, b.([[0x1A, 0x45, 0xDF, 0xA3, 0x01], [0x52, 0x61, 0x72, 0x20, 0x1A, 0x07, 0x00, 0x01],
                   [0x52, 0x61, 0x72, 0x20, 0x1A, 0x07, 0x01], [0x50, 0x4B, 0x03, 0x04, 0x14],
                   [0x50, 0x4B, 0x05, 0x06], [0x1F, 0x8B, 0x08, 0x00], [0x1F, 0x8B, 0x07]]))
    # MP4: a box size that is a multiple of 4 and fits, one that is not, one larger than the
    # input, the brand at offset 13 (which the scan skips), and the brand at the last start.
    mp4(size, brands) = vcat(reinterpret(UInt8, [hton(UInt32(size))]), b("ftyp"), b(brands))
    append!(c, [mp4(24, "isom\0\0\0\0mp41mp42"), mp4(24, "mp42\0\0\0\0isomiso2"), mp4(22, "mp42\0\0\0\0isomxx"),
                mp4(64, "mp42\0\0\0\0isomiso2"), mp4(20, "abcdmp4\0zzzz"), mp4(16, "abcdefghmp4"),
                mp4(12, "mp4"), mp4(24, "isom\0\0\0\0isomisom"), mp4(8, "")])
    # JSON: every kind of value, nested, cut short, and with something after it.
    append!(c, b.(["{}", "[]", "[ ]", "  {\"a\": 1}", "{\"a\": [1, 2, {\"b\": null}], \"c\": \"d\\\"e\"}",
                   "[true, false, null]", "null", "true", "false", "nul", "tru", "fals", "nulx",
                   "\"str\"", "\"unterminated", "\"esc\\", "-1e5", "-", "1.5e", "0x1F", "2A", "12 ", "12 x",
                   "[1,]", "[,1]", "{\"a\" 1}", "{\"a\":}", "{a:1}", "[1 2]", "{\"a\":1,}", "[[[[[1]]]]]",
                   "{\"a\":1} {", "[\"x\"]\n\n", "1e400", "-0", "NaN", "Infinity", "inf"]))
    # Plain text, control bytes, and the edges of the input.
    append!(c, b.(["hello", "line\nline\r\n", "tab\tform\f", "esc\x1b", "nul\0", "\x7f\x80\xff",
                   "\x0b", "\x0e", "\x1c", "\x1f", " ", "   ", "\n"]))
    append!(c, [UInt8[], UInt8[0x00], UInt8[0x20], UInt8[0x41], UInt8[0x7b]])
    # The 512-byte window: text with a control byte just inside it and just past it, and JSON
    # whose number or array crosses it.
    for n in (510, 511, 512, 513)
        push!(c, vcat(fill(UInt8('a'), n - 1), UInt8[0x01]))
        push!(c, vcat(b("["), repeat(b("1,"), n ÷ 2)))
        push!(c, vcat(fill(UInt8(' '), n - 4), b("1234567890")))
        push!(c, vcat(fill(UInt8(' '), n - 2), b("\"ab\" x")))
    end
    push!(c, b(" "^600))
    push!(c, vcat(b("{\"k\": \""), fill(UInt8('v'), 600), b("\"}")))
    return c
end

# Leads that steer a generated input into one branch, then a tail drawn from bytes that matter to
# the scanners (whitespace, JSON punctuation, digits, letters, controls) or from all 256.
const LEADS = vcat(collect.(codeunits.(collect(HTML_TAGS))), collect.(codeunits.(lowercase.(collect(HTML_TAGS)))),
                   [b("<?xml"), b("%PDF-"), b("RIFF"), b("OggS"), b("{"), b("["), b("\""), b("-"), b("0"),
                    b("1"), b("t"), b("n"), b("f"), b(" "), b("\t\n"), UInt8[0xEF, 0xBB, 0xBF],
                    UInt8[0x00, 0x00, 0x00, 0x18], UInt8[]])
const TAIL_BYTES = b(" \t\n\r\f{}[]\",:\\-+.eE0123456789truefalsn>/<ABCxyz\x00\x01\x0b\x1b\x7f\x80\xff")

function generated_corpus(rng::AbstractRNG, n::Int)
    out = Vector{UInt8}[]
    for _ in 1:n
        lead = copy(rand(rng, LEADS))
        len = rand(rng, (0:16, 0:80, 0:600))
        tail = rand(rng, Bool) ? rand(rng, TAIL_BYTES, rand(rng, len)) : rand(rng, UInt8, rand(rng, len))
        push!(out, vcat(lead, tail))
    end
    return out
end

end

@testitem "sniff -- the fixture corpus answers as HTTP.sniff does (#1049)" tags=[:core] setup=[NitroCommon, SniffFixtures] begin
using Test
corpus = fixture_corpus()
@test length(corpus) > 400
diffs = same_as_http(corpus)
isempty(diffs) || foreach(d -> @info("sniff differs from HTTP.sniff", input = d[1], ours = d[2], theirs = d[3]), first(diffs, 10))
@test isempty(diffs)

# The corpus reaches every content type the table can answer, so no signature is untested.
answers = Set(sniff(x) for x in corpus)
for t in ("text/html; charset=utf-8", "text/xml; charset=utf-8", "application/pdf", "application/postscript",
          "text/plain; charset=utf-16be", "text/plain; charset=utf-16le", "text/plain; charset=utf-8",
          "image/gif", "image/png", "image/jpeg", "image/bmp", "image/webp", "image/vnd.microsoft.icon",
          "audio/wave", "audio/aiff", "audio/basic", "application/ogg", "audio/midi", "audio/mpeg",
          "video/avi", "video/webm", "application/x-rar-compressed", "application/zip",
          "application/x-gzip", "video/mp4", "application/json; charset=utf-8", "application/octet-stream")
    @test t in answers
end
end

@testitem "sniff -- generated inputs answer as HTTP.sniff does (#1049)" tags=[:core] setup=[NitroCommon, SniffFixtures] begin
using Test
using Random
for seed in (1049, 1050)
    diffs = same_as_http(generated_corpus(Random.Xoshiro(seed), 3000))
    isempty(diffs) || foreach(d -> @info("sniff differs from HTTP.sniff", seed, input = d[1], ours = d[2], theirs = d[3]), first(diffs, 10))
    @test isempty(diffs)
end
end

@testitem "sniff -- static calls only, and the response it types (#1049)" tags=[:core] setup=[NitroCommon, SniffFixtures] begin
using Test
using HTTP
using Nitro.Core.Util: response

# Every call static: the signature lists union-split, which a `juliac --trim` image needs. (An
# `@inferred` check could not show this: the methods' `::String` return annotation makes the
# result inferred whatever the loop dispatches.) The JSON scanner is checked on its own because
# it recurses, so it is not inlined into `sniff`.
using Nitro.Core.Util: _sniff_isjson, _sniff_match, _SniffJSONSig
for T in (Vector{UInt8}, Base.CodeUnits{UInt8, String}, String, SubString{String})
    @test (T, dynamic_calls(sniff, (T,))) == (T, String[])
end
@test isempty(dynamic_calls(_sniff_isjson, (Vector{UInt8}, Int, Int)))
@test isempty(dynamic_calls(_sniff_match, (_SniffJSONSig, Vector{UInt8}, Int)))
@test sniff(UInt8[0x7b, 0x7d]) == "application/json; charset=utf-8"
@test sniff(SubString("  <?xml?>", 1)) == "text/xml; charset=utf-8"

# `response` sniffs only when no type was given, and the type it sends is this one.
for content in ("<html><body>x</body></html>", "{\"a\": 1}", "plain words", "%PDF-1.4")
    r = response(content)
    @test Nitro.header(r, "Content-Type") == sniff(content) == HTTP.sniff(content)
end
@test Nitro.header(response("<html>x</html>"; content_type = "text/plain"), "Content-Type") == "text/plain"
@test !Nitro.hasheader(response("<html>x</html>"; detect = false), "Content-Type")
end
