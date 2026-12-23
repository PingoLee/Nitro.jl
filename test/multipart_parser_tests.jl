# Nitro's own multipart/form-data parser (#965, stage 1 of #964), against HTTP.jl's as the oracle.
#
# `multipart(req)` used to hand the body to `HTTP.parse_multipart_body`; it now runs
# `Util.multipart_parts` (`src/utilities/multipart.jl`). The rule is parity with HTTP 2.16: every
# body HTTP's parser accepts parses to the same parts, and every body it throws on is refused --
# a `400` through `multipart`, where it used to be "no fields". The one new refusal is the per-part
# header cap; the one new acceptance is a closing delimiter that ends the body with no CRLF after it
# (#981), classified in the differential item.
#
# The cases in the first item are ported from HTTP.jl's own tests (`test/http_forms_tests.jl`,
# `test/http_multipart_tests.jl`, HTTP 2.16.0), which are MIT-licensed:
# Copyright (c) 2026: https://github.com/JuliaWeb/HTTP.jl/graphs/contributors (see LICENSE.md).

@testsetup module MultipartFixtures
using HTTP
using Nitro
using Random
using Nitro.Core.Util: multipart_parts, MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts,
                       MultipartParser, next_event!, finish!, multipart_content,
                       MP_MORE, MP_PART_BEGIN, MP_CONTENT, MP_PART_END, MP_FINISHED

export CURL_BOUNDARY, CURL_BODY, CHROMIUM_BOUNDARY, CHROMIUM_BODY, nitro_parts, http_parts,
       mp_request, REFUSED, base_corpus, aimed_corpus, folded_corpus, feed, chunks_of, reference,
       disagreement

# Captured on the test machine from curl 8.5.0, with
#   curl -F 'title=Quarterly report' -F $'note=line one\nline two' -F 'report=@report.csv;type=text/csv' \
#        -F 'image=@pixel.png' -F 'empty=' http://127.0.0.1:<port>/upload
# against a raw `nc -l` listener; the request head is stripped.
const CURL_BOUNDARY = "------------------------jKDVE9yGeVFk0dPOh8v6u7"
const CURL_BODY = Vector{UInt8}("--------------------------jKDVE9yGeVFk0dPOh8v6u7\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nQuarterly report\r\n--------------------------jKDVE9yGeVFk0dPOh8v6u7\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nline one\nline two\r\n--------------------------jKDVE9yGeVFk0dPOh8v6u7\r\nContent-Disposition: form-data; name=\"report\"; filename=\"report.csv\"\r\nContent-Type: text/csv\r\n\r\nid,name\n1,widget\r\n2,gadget\n\r\n--------------------------jKDVE9yGeVFk0dPOh8v6u7\r\nContent-Disposition: form-data; name=\"image\"; filename=\"pixel.png\"\r\nContent-Type: image/png\r\n\r\n\x89PNG\r\n\x1a\n\x00\x01\xff\xfe\r\n--------------------------jKDVE9yGeVFk0dPOh8v6u7\r\nContent-Disposition: form-data; name=\"empty\"\r\n\r\n\r\n--------------------------jKDVE9yGeVFk0dPOh8v6u7--\r\n")

# Captured on 2026-12-05 from headless Chromium 158.0.8127.36 (Playwright's build, Linux x86-64), with
# a page that appends the fields below to a `FormData` and sends it with `fetch(url, {method: "POST",
# body: fd})` to a raw Python `http.server` listener that wrote the request body to a file; the
# request head is stripped. The fields, in order: `title` = "Quarterly report", `note` =
# "line one\nline two", `report` = File("id,name\n1,widget\r\n2,gadget\n", "report.csv",
# text/csv), `image` = File(the 12 bytes the tests call `png`, "pixel.png", image/png), `attachments` twice
# (File("a", "a.txt", text/plain), File("b", "b.txt", text/plain)), `say "hi"` = "quoted", and
# `empty` = "". Blink's `FormDataEncoder` shows in it: a `----WebKitFormBoundary` + 16 alphanumerics
# boundary, a string value's line breaks normalized to CRLF (a file's bytes left alone), `"` in a
# name escaped as `%22`, a `Content-Type` only on a file, repeated names kept in order, and a CRLF
# after the closing delimiter. Until #1008 this fixture was built by hand in that shape, because
# Chromium could not start on the machine the other fixtures were made on (no libasound); the
# capture matched it byte for byte, the boundary aside.
const CHROMIUM_BOUNDARY = "----WebKitFormBoundaryopkOTRzuYIxheR0A"
const CHROMIUM_BODY = Vector{UInt8}("------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nQuarterly report\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nline one\r\nline two\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"report\"; filename=\"report.csv\"\r\nContent-Type: text/csv\r\n\r\nid,name\n1,widget\r\n2,gadget\n\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"image\"; filename=\"pixel.png\"\r\nContent-Type: image/png\r\n\r\n\x89PNG\r\n\x1a\n\x00\x01\xff\xfe\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"attachments\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\na\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"attachments\"; filename=\"b.txt\"\r\nContent-Type: text/plain\r\n\r\nb\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"say %22hi%22\"\r\n\r\nquoted\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A\r\nContent-Disposition: form-data; name=\"empty\"\r\n\r\n\r\n------WebKitFormBoundaryopkOTRzuYIxheR0A--\r\n")

const REFUSED = :refused

# Each parser's answer as `(name, filename or nothing, content type, bytes)` per part, or
# `REFUSED` when it throws. Nitro's refusals are its own exception types only: anything else is a
# bug and propagates out of the test.
function nitro_parts(bytes::AbstractVector{UInt8}, boundary::AbstractString; max_parts::Int = 0)
    parts = try
        multipart_parts(bytes, boundary, max_parts)
    catch e
        e isa Union{MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts} || rethrow()
        return REFUSED
    end
    return [(p.name, p.has_filename ? p.filename : nothing, p.content_type, Vector{UInt8}(bytes[p.range]))
            for p in parts]
end

function http_parts(bytes::AbstractVector{UInt8}, boundary::AbstractString; max_parts::Int = 0)
    parts = try
        HTTP.parse_multipart_body(bytes, boundary; max_parts)
    catch e
        e isa ErrorException || e isa ArgumentError || e isa BoundsError || e isa StringIndexError || rethrow()
        return REFUSED
    end
    return [(p.name, p.filename, p.contenttype, read(p.data)) for p in parts]
end

mp_request(body, boundary) = Nitro.Request("POST", "/upload",
    ["Content-Type" => "multipart/form-data; boundary=$boundary"], body)

# The generated bodies: the items below feed the same ones, from fixed seeds, to `multipart_parts` and
# HTTP.jl's parser, and to `multipart_parts` and the incremental parser.
const BCHARS = collect("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ'()+_,-./:=?")
const NAMECHARS = collect("abcdefghijklmnopqrstuvwxyz0123456789_-. []")

randstr(rng, chars, lo, hi) = String(rand(rng, chars, rand(rng, lo:hi)))

function header_case(rng, s)
    r = rand(rng, 1:3)
    return r == 1 ? s : r == 2 ? lowercase(s) : uppercase(s)
end

function random_content(rng, boundary)
    pieces = String[]
    for _ in 1:rand(rng, 0:4)
        k = rand(rng, 1:6)
        push!(pieces, k == 1 ? randstr(rng, BCHARS, 0, 40) :
                      k == 2 ? "\r\n" :
                      k == 3 ? String(rand(rng, UInt8, rand(rng, 0:64))) :
                      k == 4 ? "--" * boundary[1:max(0, length(boundary) - 1)] :   # boundary-like, never the boundary
                      k == 5 ? "\r\n\r\n" : "\n")
    end
    bytes = Vector{UInt8}(join(pieces))
    # Random bytes could spell the delimiter by chance; keep the generated body well-formed.
    delimiter = Vector{UInt8}("\r\n--" * boundary)
    while !isnothing(findfirst(delimiter, bytes))
        bytes = bytes[1:end-1]
    end
    return bytes
end

function random_part(rng, boundary)
    kind = rand(rng, 1:10)
    content = random_content(rng, boundary)
    kind == 1 && return vcat(Vector{UInt8}("\r\n"), content)                  # no headers at all
    lines = String[]
    name = randstr(rng, NAMECHARS, 0, 12)
    disposition = header_case(rng, "Content-Disposition") * ":" * rand(rng, (" ", "", "\t")) * "form-data;" *
                  rand(rng, (" ", "", "  "))
    if kind == 2                                                               # disposition without a name
        disposition *= "filename=\"" * name * ".bin\""
    elseif kind == 3                                                           # no disposition at all
        disposition = ""
    elseif kind == 4                                                           # a flag before the name
        disposition *= "inline; name=\"" * name * "\""
    else
        disposition *= "name=\"" * name * "\""
        rand(rng) < 0.5 && (disposition *= "; filename=\"" * randstr(rng, NAMECHARS, 0, 10) * "\"")
    end
    isempty(disposition) || push!(lines, disposition)
    if rand(rng) < 0.5
        push!(lines, header_case(rng, "Content-Type") * ": " * rand(rng, ("text/plain", "application/octet-stream",
              "image/png", "text/csv; charset=utf-8", "application/json")))
    end
    rand(rng) < 0.2 && push!(lines, "X-Extra: " * randstr(rng, BCHARS, 0, 10))
    rand(rng) < 0.5 && reverse!(lines)
    isempty(lines) && push!(lines, "X-Only: 1")
    return vcat(Vector{UInt8}(join(lines, "\r\n") * "\r\n\r\n"), content)
end

function random_body(rng)
    boundary = randstr(rng, BCHARS, 1, 70)
    d = "--" * boundary
    io = IOBuffer()
    rand(rng) < 0.2 && write(io, randstr(rng, BCHARS, 0, 30) * "\r\n")        # a preamble
    for _ in 1:rand(rng, 0:6)
        write(io, d, rand(rng, ("", "", "", " ", "\t ")), "\r\n")         # transport padding too
        write(io, random_part(rng, boundary))
        write(io, "\r\n")
    end
    write(io, d, "--", rand(rng, ("", " ", "\t ")), "\r\n")
    rand(rng) < 0.2 && write(io, randstr(rng, BCHARS, 0, 30))                  # an epilogue
    return take!(io), boundary
end

function mutate(rng, bytes::Vector{UInt8}, boundary)
    k = rand(rng, 1:7)
    isempty(bytes) && return bytes
    if k == 1                                                                  # truncated
        return bytes[1:rand(rng, 0:length(bytes)-1)]
    elseif k == 2                                                              # one CRLF becomes a bare LF
        crlfs = findall(Vector{UInt8}("\r\n"), bytes)
        isempty(crlfs) && return bytes
        r = rand(rng, crlfs)
        return vcat(bytes[1:first(r)-1], bytes[last(r):end])
    elseif k == 3                                                              # every CRLF a bare LF
        return Vector{UInt8}(replace(String(copy(bytes)), "\r\n" => "\n"))
    elseif k == 4                                                              # the closing CRLF dropped
        return endswith(String(copy(bytes)), "\r\n") ? bytes[1:end-2] : bytes
    elseif k == 5                                                              # a header terminator dropped
        r = findnext(Vector{UInt8}("\r\n\r\n"), bytes, 3)
        return isnothing(r) ? bytes : vcat(bytes[1:first(r)+1], bytes[last(r)+1:end])
    elseif k == 6                                                              # the delimiter mid-line
        at = rand(rng, 1:length(bytes))
        return vcat(bytes[1:at], Vector{UInt8}("x--" * boundary * "\r\n"), bytes[at+1:end])
    else                                                                       # one byte flipped
        out = copy(bytes)
        out[rand(rng, eachindex(out))] = rand(rng, UInt8)
        return out
    end
end

function base_corpus()
    corpus = Tuple{Vector{UInt8}, String}[(CURL_BODY, CURL_BOUNDARY), (CHROMIUM_BODY, CHROMIUM_BOUNDARY)]
    rng = Random.Xoshiro(965)
    for _ in 1:600
        push!(corpus, random_body(rng))
    end
    for i in 1:600
        body, boundary = corpus[rand(rng, 1:length(corpus))]
        push!(corpus, (mutate(rng, body, boundary), boundary))
    end
    # A part cap on some of them, the same for both parsers.
    caps = [rand(rng) < 0.15 ? rand(rng, 1:4) : 0 for _ in corpus]
    return corpus, caps
end

const NEAR_BOUNDARIES = ["-"^69 * "x", "-"^34 * "x", "-", "--", "x", "aaaaaaab", "abababac", "a--b--c",
                         "--x--", "ab-ab-ab-", "-"^70]

function nearmatch_content(rng, boundary)
    delimiter = "--" * boundary
    pieces = String[]
    for _ in 1:rand(rng, 1:8)
        k = rand(rng, 1:6)
        push!(pieces, k == 1 ? "-"^rand(rng, 1:200) :
                      k == 2 ? delimiter[1:rand(rng, 1:length(delimiter)-1)] :            # a near-match
                      k == 3 ? "\r\n" * delimiter[1:rand(rng, 1:length(delimiter)-1)] :
                      k == 4 ? boundary[1:rand(rng, 1:length(boundary))]^rand(rng, 1:5) :
                      k == 5 ? "\r\n" : randstr(rng, BCHARS, 0, 20))
    end
    bytes = Vector{UInt8}(join(pieces))
    # Never the delimiter itself, anywhere: a mid-line one is a refusal, and this corpus wants
    # well-formed bodies to compare parts on (the mutations below break them).
    while !isnothing(findfirst(Vector{UInt8}(delimiter), bytes))
        bytes = bytes[1:end-1]
    end
    return bytes
end

const HEADER_PIECES = ["name=\"n\"", "filename=\"f.bin\"", "name = \"spaced\"", "name=\t\"tab\"",
    "x-flag", "inline", "attachment", ";", "; ", ";\t", " ", "\t", "=", "\"", "\"\"", "name=\"a;b\"",
    "name=\"q\"x\"", "key=\"v\";", "k=v", "é=\"u\"", "١", "\u00a0", "\xff", "\xc3", "\xed\xa0\x80", "ᜀ",
    "name", "filename", "name=\"" * "z"^40 * "\""]

function header_heavy_part(rng)
    params = join(rand(rng, HEADER_PIECES, rand(rng, 0:24)))
    lines = String[]
    kind = rand(rng, 1:4)
    disposition = header_case(rng, "Content-Disposition") * ":" * rand(rng, ("", " ", "\t ")) *
                  header_case(rng, "form-data") * ";" * rand(rng, ("", " ", "\t"))
    if kind == 1
        push!(lines, disposition * params)
    elseif kind == 2
        push!(lines, disposition * "name=\"first\"; " * params)
    elseif kind == 3                                     # two dispositions: the first one wins
        push!(lines, disposition * params, disposition * "name=\"second\"")
    else
        push!(lines, "X-Before: " * params, disposition * params * "; name=\"last\"")
    end
    if rand(rng) < 0.6
        push!(lines, header_case(rng, "Content-Type") * ":" * rand(rng, ("", " ", "\t")) *
              rand(rng, ("text/plain", "a;", ";;", "x;y", "image/png ;", "\u00a0b", "é/ü", "\xffx", "", ";")))
    end
    rand(rng) < 0.3 && reverse!(lines)
    return Vector{UInt8}(join(lines, "\r\n") * "\r\n\r\n")
end

function aimed_body(rng)
    near = rand(rng) < 0.5
    boundary = near ? rand(rng, NEAR_BOUNDARIES) : randstr(rng, BCHARS, 1, 70)
    d = "--" * boundary
    io = IOBuffer()
    for _ in 1:rand(rng, 1:4)
        write(io, d, rand(rng, ("", "", " ")), "\r\n")
        write(io, near ? vcat(Vector{UInt8}("Content-Disposition: form-data; name=\"p\"\r\n\r\n"),
                              nearmatch_content(rng, boundary)) :
                         vcat(header_heavy_part(rng), random_content(rng, boundary)))
        write(io, "\r\n")
    end
    write(io, d, "--", rand(rng, ("", " ")), "\r\n")
    return take!(io), boundary
end

function aimed_corpus()
    rng2 = Random.Xoshiro(981)
    aimed = Tuple{Vector{UInt8}, String}[aimed_body(rng2) for _ in 1:600]
    for _ in 1:300
        body, boundary = aimed[rand(rng2, 1:length(aimed))]
        push!(aimed, (mutate(rng2, body, boundary), boundary))
    end
    return aimed
end

fold(rng) = "\r\n" * rand(rng, (" ", "\t", "  ", " \t"))
function folded_part(rng, boundary)
    name = randstr(rng, NAMECHARS, 1, 12)
    kind = rand(rng, 1:4)
    disposition = header_case(rng, "Content-Disposition") * ":" * rand(rng, (" ", "", "\t")) * "form-data;"
    if kind == 1                                         # folded before the name: no name, skipped
        disposition *= fold(rng) * "name=\"" * name * "\""
    elseif kind == 2                                     # folded after the name: filename lost
        disposition *= " name=\"" * name * "\";" * fold(rng) * "filename=\"f.bin\""
    elseif kind == 3                                     # folded right after the colon: skipped
        disposition = header_case(rng, "Content-Disposition") * ":" * fold(rng) * "form-data; name=\"" * name * "\""
    else
        disposition *= " name=\"" * name * "\""
    end
    lines = [disposition]
    for i in 1:rand(rng, 0:(rand(rng) < 0.4 ? 30 : 4))   # up to 31 more headers, so 32 in all
        push!(lines, "X-F$i: " * randstr(rng, BCHARS, 0, 6) * join(fold(rng) * randstr(rng, BCHARS, 1, 6)
                                                                    for _ in 1:rand(rng, 0:2)))
    end
    rand(rng) < 0.4 && push!(lines, header_case(rng, "Content-Type") * ":" *
                                    rand(rng, (" text/plain", fold(rng) * "text/csv", " a/b;" * fold(rng) * "x=y")))
    rand(rng) < 0.3 && reverse!(lines)
    return vcat(Vector{UInt8}(join(lines, "\r\n") * "\r\n\r\n"), random_content(rng, boundary))
end
function folded_body(rng)
    boundary = randstr(rng, BCHARS, 1, 70)
    d = "--" * boundary
    io = IOBuffer()
    for _ in 1:rand(rng, 1:4)
        write(io, d, "\r\n", folded_part(rng, boundary), "\r\n")
    end
    write(io, d, "--\r\n")
    return take!(io), boundary
end

function folded_corpus()
    rng3 = Random.Xoshiro(1008)
    folded = Tuple{Vector{UInt8}, String}[folded_body(rng3) for _ in 1:400]
    for _ in 1:200
        body, boundary = folded[rand(rng3, 1:length(folded))]
        push!(folded, (mutate(rng3, body, boundary), boundary))
    end
    return folded
end

# ── The incremental parser (#1026) ──────────────────────────────────────────────────────────────

# `bytes` in chunks of `n`.
chunks_of(bytes, n) = [k:min(k + n - 1, length(bytes)) for k in 1:n:length(bytes)]

# Feed `bytes` to a `MultipartParser` one range of `chunks` at a time. Returns the parts, as
# `nitro_parts` does, or the exception it refused with, and how many bytes it had been given by then.
# Each chunk is a copy that is overwritten once it is read, so a piece that outlived it would show.
# `watch(p)` runs after every event.
function feed(bytes::Vector{UInt8}, boundary::AbstractString, chunks; max_parts::Int = 0, watch = Returns(nothing))
    p = MultipartParser(boundary, max_parts)
    parts = Tuple{String, Union{Nothing, String}, String, Vector{UInt8}}[]
    open = false
    given = 0
    try
        for r in chunks
            chunk = bytes[r]
            given = max(given, last(r))
            k = 1
            while true
                event = next_event!(p, chunk, k, length(chunk))
                watch(p)
                event.next >= k || error("the parser went back")
                k = event.next
                if event.kind == MP_PART_BEGIN
                    open && error("a part began inside another")
                    open = true
                    push!(parts, (p.part.name, p.part.has_filename ? p.part.filename : nothing, p.part.content_type, UInt8[]))
                elseif event.kind == MP_CONTENT
                    open || error("content outside a part")
                    piece = multipart_content(p, chunk, event)
                    isempty(piece) && error("an empty piece")
                    append!(parts[end][4], piece)
                elseif event.kind == MP_PART_END
                    open || error("a part ended twice")
                    open = false
                else
                    k == length(chunk) + 1 || error("a chunk was left unread")
                    break
                end
            end
            fill!(chunk, 0xaa)
        end
        finish!(p).kind == MP_FINISHED || error("finish! answered something else")
    catch e
        e isa Union{MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts} || rethrow()
        return e, given
    end
    open && error("a finished body left a part open")
    return parts, given
end

# `multipart_parts`' answer in the same form: the parts, or the exception it refused with.
function reference(bytes::Vector{UInt8}, boundary::AbstractString; max_parts::Int = 0)
    parts = try
        multipart_parts(bytes, boundary, max_parts)
    catch e
        e isa Union{MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts} || rethrow()
        return e
    end
    return Tuple{String, Union{Nothing, String}, String, Vector{UInt8}}[
        (p.name, p.has_filename ? p.filename : nothing, p.content_type, bytes[p.range]) for p in parts]
end

# How the incremental parser, fed a byte at a time, compares with `multipart_parts`: `:same`;
# `:two_defects` when both refuse and name different defects; or `:different`. `multipart_parts` finds
# every delimiter before it reads a header, so of two defects it may name the later one. That is
# checked, not assumed: the body cut where the incremental parser refused it, and closed there, must
# make `multipart_parts` name that defect too. Returns the incremental answer as well.
function disagreement(bytes::Vector{UInt8}, boundary::AbstractString; max_parts::Int = 0)
    ours, given = feed(bytes, boundary, chunks_of(bytes, 1); max_parts)
    theirs = reference(bytes, boundary; max_parts)
    ours == theirs && return :same, ours
    (ours isa Exception && theirs isa Exception) || return :different, ours
    for closing in ("--\r\n", "\r\n\r\n--$boundary--\r\n")
        cut = vcat(bytes[1:given], Vector{UInt8}(closing))
        reference(cut, boundary; max_parts) == ours && return :two_defects, ours
    end
    return :different, ours
end
end # module MultipartFixtures

@testitem "Multipart parser -- HTTP.jl's multipart cases, ported (#965)" tags=[:core] setup=[NitroCommon, MultipartFixtures] begin
using Test
using HTTP
using Nitro

# `_multipart_fixture_body` / `_multipart_extended_fixture_body` (http_forms_tests.jl).
b = "--------------------------918073721150061572809433"
fixture = Vector{UInt8}(join([
    "--$b",
    "Content-Disposition: form-data; name=\"namevalue\"; filename=\"multipart.txt\"",
    "Content-Type: text/plain",
    "",
    "not much to say",
    "--$b",
    "Content-Disposition: form-data; name=\"key1\"",
    "",
    "1",
    "--$b",
    "Content-Disposition: form-data; name=\"json_file\"; filename=\"payload.json\"",
    "Content-Type: application/json",
    "",
    "{\"data\": [\"this is json data\"]}",
    "--$b",
    "content-type: text/plain",
    "content-disposition: form-data; name=\"key3\"",
    "",
    "This file has lower-cased content- keys, and disposition comes second.",
    "--$b--",
    "",
], "\r\n"))
parts = nitro_parts(fixture, b)
@test parts == [
    ("namevalue", "multipart.txt", "text/plain", Vector{UInt8}("not much to say")),
    ("key1", nothing, "text/plain", Vector{UInt8}("1")),
    ("json_file", "payload.json", "application/json", Vector{UInt8}("{\"data\": [\"this is json data\"]}")),
    ("key3", nothing, "text/plain", Vector{UInt8}("This file has lower-cased content- keys, and disposition comes second.")),
]
@test parts == http_parts(fixture, b)
form = multipart(mp_request(fixture, b))
fields(f::FormFile) = (f.name, f.filename, f.content_type, f.data)
@test fields(form["namevalue"]) == ("namevalue", "multipart.txt", "text/plain", Vector{UInt8}("not much to say"))
@test form["key1"] == "1" && form["key3"] == "This file has lower-cased content- keys, and disposition comes second."

# "parse_multipart_chunk: disposition without name" (http_multipart_tests.jl): skipped.
nameless = Vector{UInt8}(join([
    "--skipbnd",
    "Content-Disposition: form-data; filename=\"nameless.txt\"",
    "Content-Type: text/plain",
    "",
    "should be skipped",
    "--skipbnd",
    "Content-Disposition: form-data; name=\"kept\"",
    "Content-Type: text/plain",
    "",
    "kept value",
    "--skipbnd--",
    "",
], "\r\n"))
@test nitro_parts(nameless, "skipbnd") == [("kept", nothing, "text/plain", Vector{UInt8}("kept value"))]
@test nitro_parts(nameless, "skipbnd") == http_parts(nameless, "skipbnd")

# Parts without headers (RFC 2046, HTTP 2.15.3): no `Content-Disposition`, so no name, so skipped
# in a form; the blank line after an empty header section is the first line of the content.
for body in ("--BND\r\n\r\nbare-io\r\n--BND--\r\n", "--BND\r\n\r\n\r\n--BND--\r\n",
             "--BND\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n\r\n--BND--\r\n", "--BND\r\n\r\n\r\nvalue\r\n--BND--\r\n")
    @test nitro_parts(Vector{UInt8}(body), "BND") == []
    @test http_parts(Vector{UInt8}(body), "BND") == []
end

# "multipart part headers quote names and reject CR/LF" (http_forms_tests.jl): HTTP.Form escapes.
form = HTTP.Form([
    "file" => HTTP.Multipart("x\"; name=\"is_admin", IOBuffer("data"), "text/plain"),
    "a\r\nContent-Type: evil/type" => "v",
])
body = read(form)
boundary = last(split(HTTP.content_type(form), "boundary="))
@test nitro_parts(body, boundary) == [
    ("file", "x%22; name=%22is_admin", "text/plain", Vector{UInt8}("data")),
    ("a%0D%0AContent-Type: evil/type", nothing, "text/plain", Vector{UInt8}("v")),
]
@test nitro_parts(body, boundary) == http_parts(body, boundary)

# "multipart byte-vector values are sent as their bytes" (http_forms_tests.jl).
bytes = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x00, 0xff]
form = HTTP.Form(["raw" => bytes, "view" => view(bytes, 2:4), "units" => codeunits("hé"), "n" => 1])
body = read(form)
boundary = last(split(HTTP.content_type(form), "boundary="))
@test [p[4] for p in nitro_parts(body, boundary)] == [bytes, bytes[2:4], Vector{UInt8}("hé"), Vector{UInt8}("1")]
@test nitro_parts(body, boundary) == http_parts(body, boundary)

# A body that is only its closing delimiter has no parts; so has one whose only part is skipped.
@test nitro_parts(Vector{UInt8}("--b--\r\n"), "b") == [] == http_parts(Vector{UInt8}("--b--\r\n"), "b")

# The part cap counts delimiters, nameless parts included, before any part is built (`0` lifts it).
three = Vector{UInt8}("--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b\r\n\r\nskipped\r\n" *
                      "--b\r\nContent-Disposition: form-data; name=\"c\"\r\n\r\n3\r\n--b--\r\n")
@test length(nitro_parts(three, "b"; max_parts = 3)) == 2
@test nitro_parts(three, "b"; max_parts = 2) === REFUSED
@test http_parts(three, "b"; max_parts = 2) === REFUSED
@test length(nitro_parts(three, "b"; max_parts = 0)) == 2
@test_throws Nitro.Core.Util.MultipartTooManyParts Nitro.Core.Util.multipart_parts(three, "b", 2)
end

@testitem "Multipart parser -- real clients parse as HTTP.jl parses them (#965)" tags=[:core] setup=[NitroCommon, MultipartFixtures] begin
using Test
using HTTP
using Nitro

csv = Vector{UInt8}("id,name\n1,widget\r\n2,gadget\n")
png = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x01, 0xff, 0xfe]

# curl -F (captured).
parts = nitro_parts(CURL_BODY, CURL_BOUNDARY)
@test parts == http_parts(CURL_BODY, CURL_BOUNDARY)
@test parts == [
    ("title", nothing, "text/plain", Vector{UInt8}("Quarterly report")),
    ("note", nothing, "text/plain", Vector{UInt8}("line one\nline two")),
    ("report", "report.csv", "text/csv", csv),
    ("image", "pixel.png", "image/png", png),
    ("empty", nothing, "text/plain", UInt8[]),
]
form = multipart(mp_request(CURL_BODY, CURL_BOUNDARY))
@test form["title"] == "Quarterly report" && form["empty"] == ""
@test (form["report"].name, form["report"].filename, form["report"].content_type, form["report"].data) ==
      ("report", "report.csv", "text/csv", csv)
@test form["image"].data == png

# A browser's FormData, captured from headless Chromium (see the fixture).
parts = nitro_parts(CHROMIUM_BODY, CHROMIUM_BOUNDARY)
@test parts == http_parts(CHROMIUM_BODY, CHROMIUM_BOUNDARY)
@test [p[1] for p in parts] == ["title", "note", "report", "image", "attachments", "attachments", "say %22hi%22", "empty"]
@test parts[2][4] == Vector{UInt8}("line one\r\nline two")
form = multipart(mp_request(CHROMIUM_BODY, CHROMIUM_BOUNDARY))
@test [f.filename for f in form["attachments"]] == ["a.txt", "b.txt"]
@test form["image"].data == png

# Julia's own HTTP.Form, built here, with a file, a text field and binary bytes.
form = HTTP.Form(["title" => "Quarterly report",
                  "report" => HTTP.Multipart("report.csv", IOBuffer(csv), "text/csv"),
                  "image" => HTTP.Multipart("pixel.png", IOBuffer(png), "image/png")])
body = read(form)
boundary = last(split(HTTP.content_type(form), "boundary="))
parts = nitro_parts(body, boundary)
@test parts == http_parts(body, boundary)
@test parts == [("title", nothing, "text/plain", Vector{UInt8}("Quarterly report")),
                ("report", "report.csv", "text/csv", csv),
                ("image", "pixel.png", "image/png", png)]
end

@testitem "Multipart parser -- differential against HTTP.parse_multipart_body (#965)" tags=[:core, :security] setup=[NitroCommon, MultipartFixtures] begin
using Test
using HTTP
using Random

# Nitro's parser and HTTP.jl's must agree on every body: the same parts, or both refusing. A
# divergence fails this item until it is classified below, with a reason, as "Nitro right" or fixed
# in Nitro (#964's security watch). The corpus: the fixtures, generated bodies, and mutations of
# them that break the framing. Bodies stay under the per-part header cap, Nitro's one refusal
# HTTP.jl does not have; that cap has its own item.

# Each entry: (description, predicate on (bytes, boundary, cap, nitro answer, http answer), reason).
# `ends_closed` says the body's last bytes are the closing delimiter and transport padding.
function ends_closed(bytes, boundary)
    s = String(copy(bytes))
    t = rstrip(s, [' ', '\t'])
    return endswith(t, "--" * boundary * "--")
end
const CLASSIFIED_DIVERGENCES = Tuple{String, Function, String}[
    ("a closing delimiter that ends the body, with no CRLF after it (#981)",
     # Classified only when Nitro's parts are the ones HTTP.jl gives the same body with the CRLF.
     (bytes, boundary, cap, nitro, http) -> http === REFUSED && nitro !== REFUSED && ends_closed(bytes, boundary) &&
         nitro == http_parts(vcat(bytes, Vector{UInt8}("\r\n")), boundary; max_parts = cap),
     "Nitro right: RFC 2046 §5.1.1 allows `close-delimiter transport-padding [CRLF epilogue]`, so " *
     "the CRLF is optional at the end of the body; HTTP.jl requires it."),
]

corpus, caps = base_corpus()

# Compare both parsers on one body; tally it in `stats` (accepted, refused, with parts, classified).
function compare!(stats, unclassified, body, boundary, cap)
    ours = nitro_parts(body, boundary; max_parts = cap)
    theirs = http_parts(body, boundary; max_parts = cap)
    # The parser takes any `AbstractVector{UInt8}`: an offset view and a string's code units must
    # answer exactly as the `Vector` does.
    padded = vcat(UInt8[0x2d, 0x0d], body)
    @test nitro_parts(view(padded, 3:length(padded)), boundary; max_parts = cap) == ours
    @test nitro_parts(codeunits(String(copy(body))), boundary; max_parts = cap) == ours
    if ours == theirs
        ours === REFUSED ? (stats[2] += 1) : (stats[1] += 1)
        ours !== REFUSED && !isempty(ours) && (stats[3] += 1)
        return
    end
    if any(((_, pred, _),) -> pred(body, boundary, cap, ours, theirs), CLASSIFIED_DIVERGENCES)
        stats[4] += 1
        return
    end
    length(unclassified) < 5 && push!(unclassified,
        "boundary=$(repr(boundary)) cap=$cap body=$(repr(String(copy(body)))) nitro=$(repr(ours)) http=$(repr(theirs))")
    return
end

stats = [0, 0, 0, 0]
unclassified = String[]
for ((body, boundary), cap) in zip(corpus, caps)
    compare!(stats, unclassified, body, boundary, cap)
end
accepted, refused, with_parts, classified = stats
@test isempty(unclassified)
isempty(unclassified) || foreach(println, unclassified)
# The corpus exercises both sides: many bodies accepted (most with parts to compare), many refused.
@test accepted >= 500
@test with_parts >= 300
@test refused >= 250

# A second corpus, aimed at the scan and the header readers that replaced HTTP.jl's loop and
# regexes (#981), from its own seed so the first corpus above stays the same 1,202 bodies:
# boundaries a body can near-match at every position (dashes, a boundary that is a prefix of
# itself, one that holds `--`), and part headers with many parameters, odd blanks, quotes, flags,
# non-ASCII and invalid UTF-8.
aimed = aimed_corpus()
stats2 = [0, 0, 0, 0]
unclassified2 = String[]
for (body, boundary) in aimed
    compare!(stats2, unclassified2, body, boundary, 0)
end
@test isempty(unclassified2)
isempty(unclassified2) || foreach(println, unclassified2)
@test stats2[1] >= 400
@test stats2[3] >= 300
@test stats2[2] >= 100

# A third corpus (#1008): part headers folded with obs-fold (a line that starts with SP or HTAB
# continues the previous header, RFC 7230 §3.2.4). Some parts fold a dozen headers over two or
# three lines each, so they hold more than 32 CRLF lines but at most 32 headers: the cap counts
# headers, not lines, so both parsers must accept them. Its own seed, so the corpora above do not
# move.
folded = folded_corpus()
stats3 = [0, 0, 0, 0]
unclassified3 = String[]
for (body, boundary) in folded
    compare!(stats3, unclassified3, body, boundary, 0)
end
@test isempty(unclassified3)
isempty(unclassified3) || foreach(println, unclassified3)
@test stats3[1] >= 300
@test stats3[3] >= 250
# The corpus reaches the case the count is about: a part over 32 lines and at most 32 headers.
lines_over(body) = any(split(String(copy(body)), "\r\n\r\n")) do section
    count("\r\n", section) >= 32
end
@test count(((body, _),) -> lines_over(body), folded[1:400]) >= 20
# The classified divergence is live: the mutations that drop the closing CRLF reach it.
@test classified + stats2[4] >= 1
end

@testitem "Multipart parser -- the header readers answer as HTTP.jl's regexes (#981)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Random
using Nitro.Core.Util: _mp_parse_part, _mp_header_end

# HTTP.jl reads a part's headers with these four regexes (HTTP 2.16.0, `parse_multipart_chunk`).
# Nitro read them the same way until #981 replaced them with one-pass byte readers; the regexes
# stay here as the oracle. Each generated header section is read both ways: the same name,
# filename and content type, or both skipping the part. The pieces aim at what the regexes do
# that a byte reader can get wrong: caseless matching (`ſ` folds to `s`), the multiline `^`, a CR
# inside a line, `[ \t]` around `;` and `=`, the lazy quoted value, flags, the first disposition
# winning, `(\S*[^;\s])` with Unicode white space, and invalid UTF-8, which the regexes cannot
# match across.
const DISPOSITION = r"^content-disposition:[ \t]*form-data;[ \t]*(.*)\r\n"imx
const PAIR = r"""^
        [ \t]*([!#$%&'*+\-.^_`|~[:alnum:]]+)[ \t]*=[ \t]*"(.*?)";?
        """x
const FLAG = r"""^
        [ \t]*([!#$%&'*+\-.^_`|~[:alnum:]]+);?
        """x
const CONTENT_TYPE = r"^content-type:[ \t]*(\S*[^;\s])"im

function oracle(header::String)
    d = match(DISPOSITION, header)
    d === nothing && return nothing
    rest = something(d.captures[1])
    name = filename = nothing
    while !isempty(rest)
        p = match(PAIR, rest)
        if p !== nothing
            p.captures[1] == "name" && (name = String(something(p.captures[2])))
            p.captures[1] == "filename" && (filename = String(something(p.captures[2])))
            rest = SubString(rest, sizeof(p.match) + 1)
            continue
        end
        f = match(FLAG, rest)
        f === nothing && break
        rest = SubString(rest, sizeof(f.match) + 1)
    end
    name === nothing && return nothing
    c = match(CONTENT_TYPE, header)
    return (name, filename, c === nothing ? "text/plain" : String(something(c.captures[1])))
end

function both(section::String)
    bytes = Vector{UInt8}(section * "content")
    header_end = _mp_header_end(bytes, 1, length(bytes))
    theirs = oracle(String(bytes[1:header_end]))
    part = _mp_parse_part(bytes, 1, length(bytes))
    ours = part === nothing ? nothing :
           (part.name, part.has_filename ? part.filename : nothing, part.content_type)
    return ours, theirs
end

# A few shapes written out, then generated ones.
fixed = ["Content-Disposition: form-data; name=\"a\"\r\n\r\n",
         "content-diſposition: form-data; name=\"long-s\"\r\n\r\n",
         "CONTENT-DISPOSITION:\tFORM-DATA;\tname\t=\t\"t\" ; filename=\"f\"\r\n\r\n",
         "Content-Disposition: form-data; name=\"a\r\"; x\r\n\r\n",
         "Content-Disposition: form-data; inline; name=\"b\";filename=\"\"\r\nContent-Type: a/b;\r\n\r\n",
         "Content-Disposition: form-data; name=\"\xff\"\r\nContent-Disposition: form-data; name=\"ok\"\r\n\r\n",
         "Content-Type: \u00a0x\r\nContent-Disposition: form-data; name=\"c\"\r\ncontent-type: x/y\u2028z\r\n\r\n",
         "Content-Disposition: form-data; name=\"q\"x\"; é=\"1\"; name=\"r\"\r\n\r\n",
         "Content-Disposition: form-data; name=v; name=\"after-bare\"\r\n\r\n"]
# Folded headers (#1008). The disposition regex's `(.*)\r\n` stops at the first line, and `^` never
# matches a continuation line, so a parameter folded onto the next line is not read.
append!(fixed, ["Content-Disposition: form-data;\r\n name=\"folded\"\r\n\r\n",
                "Content-Disposition: form-data; name=\"a\";\r\n\tfilename=\"f\"\r\n\r\n",
                "Content-Disposition:\r\n form-data; name=\"colon\"\r\n\r\n",
                "Content-Type:\r\n text/plain\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\n",
                "X-Long: a\r\n\tb\r\n c\r\nContent-Disposition: form-data; name=\"c\"\r\n\r\n",
                "Content-Disposition: form-data; name=\"d\"\r\n Content-Disposition: form-data; name=\"e\"\r\n\r\n",
                "Content-Disposition: form-data; name=\"f\"\r\nContent-Type: a/b;\r\n charset=x\r\n\r\n"])
for section in fixed
    ours, theirs = both(section)
    @test ours == theirs
end

PIECES = ["content-disposition:", "Content-Disposition:", "CONTENT-DISPOSITION: ", "content-diſposition:",
          "form-data;", "FORM-DATA;", " ", "\t", ";", "=", "\"", "name", "filename", "name=\"x\"",
          "filename=\"f\"", "x", "é", "١", "\u00a0", "\u180e", "\u2028", "\xff", "\xc3", "\xed\xa0\x80",
          "\r", "\n", "\r\n", "content-type:", "Content-Type: ", "text/plain", "a;b", ";;", "inline", "x-y",
          "𝒜", "\u0085", "\u3000", "\u1680", "\u202f", "\xc0\x80", "\xc1\xbf", "\xe0\x80\x80",
          "\xf0\x8f\xbf\xbf", "\xf4\x90\x80\x80", "\xf0\x9f\x98", "\xf4\x8f\xbf\xbf"]
rng = Random.Xoshiro(9810)
mismatches = String[]
for _ in 1:20_000
    section = join(rand(rng, PIECES, rand(rng, 1:14))) * "\r\n\r\n"
    ours, theirs = both(section)
    ours == theirs || length(mismatches) >= 5 ||
        push!(mismatches, "$(repr(section)): nitro=$(repr(ours)) regexes=$(repr(theirs))")
end
@test isempty(mismatches)
isempty(mismatches) || foreach(println, mismatches)

# The same with continuation lines among the pieces (#1008), its own seed.
FOLDS = vcat(PIECES, ["\r\n ", "\r\n\t", "\r\n  ", "\r\n \t", ";\r\n name=\"y\"", ":\r\n "])
rng = Random.Xoshiro(1008)
mismatches = String[]
for _ in 1:20_000
    section = join(rand(rng, FOLDS, rand(rng, 1:14))) * "\r\n\r\n"
    ours, theirs = both(section)
    ours == theirs || length(mismatches) >= 5 ||
        push!(mismatches, "$(repr(section)): nitro=$(repr(ours)) regexes=$(repr(theirs))")
end
@test isempty(mismatches)
isempty(mismatches) || foreach(println, mismatches)
end

@testitem "Multipart parser -- a boundary built to near-match the body costs no more than another (#981)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using Nitro.Core.Util: multipart_parts

# The worst case of HTTP.jl's delimiter scan, which Nitro's used to share: on a body of dashes, a
# boundary of 69 dashes and an `x` near-matches at every position, so each body byte cost a
# boundary's worth of comparisons (#981). The same body under a boundary that does not start with
# a dash costs one comparison per byte. Measured at -O0 on the old scan, the first was 32x the
# second; the scan that replaced it reads each byte once, whatever the boundary, and measured
# 1.02x. The guard is that RATIO, of two timings taken in this item on the same body, in the same
# process: the optimization level and the runner's load scale both sides, and nothing is compared
# with an absolute time. 4x is far from both 32x and 1x.
const SIZE = 4 * 1024 * 1024
function body(boundary)
    head = Vector{UInt8}("--$boundary\r\nContent-Disposition: form-data; name=\"f\"; filename=\"f.bin\"\r\n" *
                         "Content-Type: application/octet-stream\r\n\r\n")
    return vcat(head, fill(UInt8('-'), SIZE), Vector{UInt8}("\r\n--$boundary--\r\n"))
end
near = "-"^69 * "x"
other = "q7Rk2mZ9xW4tL8vN3pB6yH1cF5jD0gS"^2
near_body = body(near)
other_body = body(other)
@test length(multipart_parts(near_body, near, 0)) == 1
@test length(multipart_parts(other_body, other, 0)) == 1
best(f) = minimum(@elapsed(f()) for _ in 1:3)
t_near = best(() -> multipart_parts(near_body, near, 0))
t_other = best(() -> multipart_parts(other_body, other, 0))
@test t_near < 4 * t_other
end

@testitem "Multipart -- a malformed body is a 400 through every reader, not an empty form (#965)" tags=[:core, :security] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
using Nitro: App

# Public API only, so this item also runs against the code before #965, where each malformed
# body below bound as an empty form (200 through `getpost`) instead of a 400.
mp_request(body, boundary) = Nitro.Request("POST", "/upload",
    ["Content-Type" => "multipart/form-data; boundary=$boundary"], body)

b = "XyZb0und"
d = "--$b"
named(n, v) = "$d\r\nContent-Disposition: form-data; name=\"$n\"\r\n\r\n$v\r\n"
good = named("title", "ok") * "$d--\r\n"

# Shapes HTTP 2.16's parser throws on (checked against it below), so Nitro refuses them.
malformed = [
    "no boundary delimiter" => "garbage",
    "a missing closing delimiter" => named("title", "ok"),
    "a delimiter not followed by CRLF" => named("title", "ok") * "$d--x",
    "a part with no blank line after its headers" => "$d\r\nContent-Disposition: form-data; name=\"title\"\r\nok\r\n$d--\r\n",
    "an empty part" => "$d\r\n$d--\r\n",
    "a delimiter inside a line" => named("title", "ok x$d\r\nmore") * "$d--\r\n",
    "bare LF line breaks" => replace(good, "\r\n" => "\n"),
]
for (what, body) in malformed
    # HTTP.jl refuses each one -- parity decides what is malformed.
    @test try
        HTTP.parse_multipart_body(Vector{UInt8}(body), b); false
    catch
        true
    end
end

struct Upload965
    title :: String
end

app = App()
urlpatterns(app, "",
    path("/post", req -> Res.json(getpost(req)); method = "POST"),
    path("/files", (req, f::Files{Vector{FormFile}}) -> string(length(f.payload)); method = "POST"),
    path("/form", (req, u::MultipartForm{Upload965}) -> u.payload.title; method = "POST"))
ask(target, body) = internalrequest(app, mp_request(body, b) |> r -> (r.target = target; r))

@test ask("/post", good).status == 200
@test ask("/form", good).status == 200 && String(ask("/form", good).body) == "ok"

# A closing delimiter may end the body with no CRLF after it, padding or not (RFC 2046 §5.1.1).
# HTTP.jl refuses it; Nitro accepts it since #981, the one classified divergence.
for closed in (named("title", "ok") * "$d--", named("title", "ok") * "$d-- \t")
    @test try
        HTTP.parse_multipart_body(Vector{UInt8}(closed), b); false
    catch
        true
    end
    @test ask("/form", closed).status == 200 && String(ask("/form", closed).body) == "ok"
    @test ask("/files", closed).status == 200
    @test length(multipart(mp_request(closed, b))) == 1
end

for (what, body) in malformed
    # `multipart` itself throws a ValidationError naming what is wrong, and no body bytes.
    err = try
        multipart(mp_request(body, b)); nothing
    catch e
        e
    end
    @test err isa ValidationError
    err isa ValidationError && @test occursin("malformed", err.msg) && !occursin("title", err.msg)
    for target in ("/post", "/files", "/form")
        @test ask(target, body).status == 400
    end
end

# The per-part header cap: 32 headers and 16 KiB of header section, Nitro's own refusal.
many = "$d\r\nContent-Disposition: form-data; name=\"title\"\r\n" * join(("X-H$i: v" for i in 1:31), "\r\n") *
       "\r\n\r\nok\r\n$d--\r\n"
@test length(multipart(mp_request(many, b))) == 1                      # 32 headers: admitted
toomany = replace(many, "X-H1: v" => "X-H0: v\r\nX-H1: v")
for target in ("/post", "/files", "/form")
    @test ask(target, toomany).status == 400
end
err = try multipart(mp_request(toomany, b)); nothing catch e; e end
@test err isa ValidationError && occursin("32 headers", err.msg)
pad(n) = "$d\r\nContent-Disposition: form-data; name=\"title\"\r\nX-Pad: " * "a"^n * "\r\n\r\nok\r\n$d--\r\n"
# The header section is the disposition line, the pad line and the blank line.
fixed = ncodeunits("Content-Disposition: form-data; name=\"title\"\r\nX-Pad: \r\n\r\n")
@test length(multipart(mp_request(pad(16384 - fixed), b))) == 1        # exactly 16 KiB: admitted
err = try multipart(mp_request(pad(16384 - fixed + 1), b)); nothing catch e; e end
@test err isa ValidationError && occursin("16384 bytes", err.msg)
for target in ("/post", "/files", "/form")
    @test ask(target, pad(16384 - fixed + 1)).status == 400
end
# HTTP.jl accepts both of those: the cap is the one refusal it does not have.
@test length(HTTP.parse_multipart_body(Vector{UInt8}(toomany), b)) == 1
@test length(HTTP.parse_multipart_body(Vector{UInt8}(pad(16384 - fixed + 1)), b)) == 1

# The cap counts headers, not lines (#1008): a line that starts with SP or HTAB continues the
# header before it. 32 headers, each folded over three lines, is 96 lines and is admitted; 33 is
# refused; and the byte cap still bounds a header folded over many lines.
folded_headers(n) = "$d\r\nContent-Disposition: form-data; name=\"title\"\r\n" *
    join(("X-H$i: v\r\n\tw\r\n x" for i in 1:(n - 1)), "\r\n") * "\r\n\r\nok\r\n$d--\r\n"
@test count("\r\n", split(folded_headers(32), "\r\n\r\n")[1]) > 32
form = multipart(mp_request(folded_headers(32), b))
@test length(form) == 1 && form["title"] == "ok"
@test length(HTTP.parse_multipart_body(Vector{UInt8}(folded_headers(32)), b)) == 1
err = try multipart(mp_request(folded_headers(33), b)); nothing catch e; e end
@test err isa ValidationError && occursin("32 headers", err.msg)
for target in ("/post", "/form")
    @test ask(target, folded_headers(32)).status == 200
end
for target in ("/post", "/files", "/form")
    @test ask(target, folded_headers(33)).status == 400
end
long_fold = "$d\r\nContent-Disposition: form-data; name=\"title\"\r\nX-Fold: a" *
            join(("\r\n " * "b"^60 for _ in 1:300)) * "\r\n\r\nok\r\n$d--\r\n"
err = try multipart(mp_request(long_fold, b)); nothing catch e; e end
@test err isa ValidationError && occursin("16384 bytes", err.msg)

# A well-formed body over the part cap keeps today's 400 and message.
# (`test/max_fields_tests.jl` holds the cap itself; this is the same 400 through all three readers.)
over = join(named("f$i", "v") for i in 1:3) * "$d--\r\n"
app.service.max_fields[] = 2
for target in ("/post", "/files", "/form")
    @test ask(target, over).status == 400
end
app.service.max_fields[] = 1000
end

@testitem "Incremental multipart parser -- differential against multipart_parts, over random splits (#1026)" tags=[:core, :security] setup=[NitroCommon, MultipartFixtures] begin
using Test
using Random
using Nitro.Core.Util: MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts

# For every body and every way of cutting it, the incremental parser returns the parts and bytes
# `multipart_parts` returns, or refuses when it refuses. The corpora are the ones that hold
# `multipart_parts` to HTTP.jl above. The splits come from a seed of their own, which is printed.
seed = rand(Random.RandomDevice(), UInt32)
rng = Random.Xoshiro(seed)
println("incremental multipart: split seed $seed")

function random_chunks(rng, n)
    chunks = UnitRange{Int}[]
    longest = rand(rng, (3, 20, 200))
    k = 1
    while k <= n
        len = rand(rng, 0:longest)                            # an empty chunk now and then
        push!(chunks, k:min(n, k + len - 1))
        k += len
    end
    return chunks
end

const REASONS = Set(["it has no boundary delimiter", "its closing boundary delimiter is missing",
    "a boundary delimiter is not at the start of a line", "a boundary delimiter is not followed by CRLF",
    "a part has no blank line ending its headers", "a part has more than 32 headers",
    "a part's header section is over 16384 bytes"])

function run_corpus(corpus, caps, rng)
    tally = Dict(:same => 0, :two_defects => 0, :different => 0)
    accepted = splits = 0
    bad = String[]
    for ((body, boundary), cap) in zip(corpus, caps)
        kind, ours = disagreement(body, boundary; max_parts = cap)
        tally[kind] += 1
        ours isa Exception || (accepted += 1)
        # A refusal names one of a fixed set of phrases, never the body.
        named = ours isa Union{MultipartMalformed, MultipartHeaderTooLarge} ? ours.reason in REASONS :
                ours isa MultipartTooManyParts ? ours.cap == cap : true
        # The answer does not depend on the split, a refusal's reason included.
        ways = [[1:length(body)], (random_chunks(rng, length(body)) for _ in 1:10)...]
        splits += 1 + length(ways)
        same = all(chunks -> first(feed(body, boundary, chunks; max_parts = cap)) == ours, ways)
        (kind == :different || !named || !same) && length(bad) < 5 &&
            push!(bad, "$kind named=$named same=$same boundary=$(repr(boundary)) cap=$cap body=$(repr(String(copy(body))))")
    end
    return tally, accepted, splits, bad
end

base, base_caps = base_corpus()
aimed = aimed_corpus()
folded = folded_corpus()
two_defects = 0
for (what, corpus, caps, at_least) in (("base", base, base_caps, 500), ("aimed", aimed, zeros(Int, length(aimed)), 400),
                                      ("folded", folded, zeros(Int, length(folded)), 300))
    tally, accepted, splits, bad = run_corpus(corpus, caps, rng)
    @test isempty(bad)
    isempty(bad) || foreach(println, bad)
    @test accepted >= at_least
    global two_defects += tally[:two_defects]
    println("incremental multipart, $what corpus: $(length(corpus)) bodies, $splits splits, $accepted accepted, ",
            "$(tally[:two_defects]) naming the earlier of two defects")
end
# The one allowed difference is live in the corpora, and pinned by hand below.
@test two_defects >= 1

# Part 1 has no blank line, and the closing delimiter is missing. `multipart_parts` finds the
# delimiters first; the incremental parser meets the part first. Both refuse.
both = Vector{UInt8}("--b\r\nX: 1\r\n--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv")
@test reference(both, "b") == MultipartMalformed("its closing boundary delimiter is missing")
@test disagreement(both, "b") == (:two_defects, MultipartMalformed("a part has no blank line ending its headers"))
end

@testitem "Incremental multipart parser -- every two- and three-chunk cut of small bodies (#1026)" tags=[:core, :security] setup=[NitroCommon, MultipartFixtures] begin
using Test
using Nitro.Core.Util: MultipartMalformed, MultipartTooManyParts

part(name, content) = "--b\r\nContent-Disposition:form-data;name=\"$name\"\r\n\r\n$content"
one(content) = [("a", nothing, "text/plain", Vector{UInt8}(content))]
midline = MultipartMalformed("a boundary delimiter is not at the start of a line")
unfollowed = MultipartMalformed("a boundary delimiter is not followed by CRLF")
unblanked = MultipartMalformed("a part has no blank line ending its headers")
unclosed = MultipartMalformed("its closing boundary delimiter is missing")

# At least one body for each rule of `multipart_parts` that a chunk boundary could break.
bodies = [
    # 1. The CRLF before a delimiter is the delimiter's; one that starts none is content.
    ("the delimiter's CRLF", part("a", "x\r\n--b--\r\n"), 0, one("x")),
    ("content like a delimiter", part("a", "\r\r\n\r\n--\r\n-\r\n--b--\r\n"), 0, one("\r\r\n\r\n--\r\n-")),
    ("no content", part("a", "\r\n--b--\r\n"), 0, one("")),
    # 2. The blank line cannot lend its CRLF to a delimiter.
    ("a shared CRLF", part("a", "--b--\r\n"), 0, unblanked),
    ("content that starts like a delimiter", part("a", "--x\r\n--b--\r\n"), 0, one("--x")),
    ("an empty section sharing its CRLF", "--b\r\n\r\n--b--\r\n", 0, unblanked),
    # 3. A delimiter inside the header section.
    ("a delimiter in the headers", "--b\r\nX: 1\r\n--b--\r\n", 0, unblanked),
    ("two delimiter lines in a row", "--b\r\n--b--\r\n", 0, unblanked),
    # 4. A delimiter that is not at the start of a line.
    ("a delimiter in a line of content", part("a", "x--b\r\n--b--\r\n"), 0, midline),
    ("a delimiter after a bare LF", part("a", "x\n--b--\r\n"), 0, midline),
    ("a delimiter one dash into its line", part("a", "\r\n---b--\r\n"), 0, midline),
    ("a delimiter in a header line", "--b\r\nX--b\r\n\r\n--b--\r\n", 0, midline),
    # 5. Transport padding.
    ("padding", "--b \t \r\n" * part("a", "x\r\n--b-- \t\r\n")[6:end], 0, one("x")),
    ("text after padding", part("a", "x\r\n--b \tx\r\n"), 0, unfollowed),
    ("one closing dash", part("a", "x\r\n--b-\r\n"), 0, unfollowed),
    # 6. The closing delimiter may end the body.
    ("a closing delimiter at the end", part("a", "x\r\n--b--"), 0, one("x")),
    ("a padded one", part("a", "x\r\n--b-- \t"), 0, one("x")),
    ("a closing delimiter and a CR", part("a", "x\r\n--b--\r"), 0, unfollowed),
    ("a delimiter at the end", part("a", "x\r\n--b"), 0, unfollowed),
    ("content at the end", part("a", "x\r\n--"), 0, unclosed),
    # 7. The cap counts skipped parts, which have no events.
    ("a skipped part, at the cap", "--b\r\n\r\ns\r\n" * part("a", "x\r\n--b--\r\n"), 2, one("x")),
    ("a skipped part, over the cap", "--b\r\n\r\ns\r\n" * part("a", "x\r\n--b--\r\n"), 1, MultipartTooManyParts(1)),
    # 9. A preamble, an epilogue, a body with no part.
    ("a preamble and an epilogue", "p\r\n-\r\n" * part("a", "x\r\n--b--\r\ne\r\n--b"), 0, one("x")),
    ("a preamble with no CRLF", "\n--b--\r\n", 0, midline),
    ("only a closing delimiter", "--b--\r\n", 0, one("")[1:0]),
    ("no delimiter", "ab\r\n--", 0, MultipartMalformed("it has no boundary delimiter")),
]
cuts = Ref(0)
for (what, body, cap, expected) in bodies
    bytes = Vector{UInt8}(body)
    n = length(bytes)
    @testset "$what" begin
        @test reference(bytes, "b"; max_parts = cap) == expected
        # `i == 0`, `i == j` and `j == n` are the cuts with an empty chunk, and two-chunk ones.
        wrong = [(i, j) for i in 0:n for j in i:n
                 if first(feed(bytes, "b", (1:i, (i + 1):j, (j + 1):n); max_parts = cap)) != expected]
        cuts[] += (n + 1) * (n + 2) ÷ 2
        @test isempty(wrong)
        @test first(feed(bytes, "b", chunks_of(bytes, 1); max_parts = cap)) == expected
    end
end
println("incremental multipart: $(length(bodies)) small bodies, $(cuts[]) two- and three-chunk cuts")
@test first(feed(UInt8[], "b", ())) == reference(UInt8[], "b") == MultipartMalformed("it has no boundary delimiter")
end

@testitem "Incremental multipart parser -- real clients, around the server's read buffer (#1026)" tags=[:core] setup=[NitroCommon, MultipartFixtures] begin
using Test

# `_H1_READ_BUFFER_BYTES`, and sizes that put a chunk boundary at every distance from a delimiter.
buffer = Nitro.Core._H1_READ_BUFFER_BYTES
@test buffer == 16 * 1024
for (body, boundary) in ((CURL_BODY, CURL_BOUNDARY), (CHROMIUM_BODY, CHROMIUM_BOUNDARY))
    expected = reference(body, boundary)
    @test expected isa Vector && length(expected) >= 5
    for n in vcat(1:80, 128, 512, buffer)
        first(feed(body, boundary, chunks_of(body, n))) == expected || @test (n, boundary) == "a wrong answer"
    end
    # The captures are smaller than the buffer, so a file part before them moves their delimiters
    # across its edge.
    for shift in 0:(length(boundary) + 8)
        filler = "--$boundary\r\nContent-Disposition: form-data; name=\"pad\"; filename=\"p\"\r\n\r\n"
        room = buffer - ncodeunits(filler) - shift
        padded = vcat(Vector{UInt8}(filler), rand(UInt8('a'):UInt8('z'), room), Vector{UInt8}("\r\n"), body)
        answer = first(feed(padded, boundary, chunks_of(padded, buffer)))
        answer == reference(padded, boundary) && answer[2:end] == expected || @test shift == "a wrong answer"
    end
end
end

@testitem "Incremental multipart parser -- the caps, at the edge and one past it (#1026)" tags=[:core, :security] setup=[NitroCommon, MultipartFixtures] begin
using Test
using Nitro.Core.Util: MultipartParser, next_event!, MP_MORE, MP_PART_BEGIN, MultipartHeaderTooLarge, MultipartMalformed, MultipartTooManyParts

cap = 16 * 1024
line = "Content-Disposition: form-data; name=\"a\"\r\n"
section(headers) = Vector{UInt8}("--b\r\n" * headers * "\r\nok\r\n--b--\r\n")
ways(body) = (chunks_of(body, 1), chunks_of(body, 7), chunks_of(body, 1000), chunks_of(body, cap), (1:length(body),))
answers(body; kw...) = [first(feed(body, "b", chunks; kw...)) for chunks in ways(body)]
ok = [("a", nothing, "text/plain", Vector{UInt8}("ok"))]

# 32 headers, folded or not, and 33.
count_refusal = MultipartHeaderTooLarge("a part has more than 32 headers")
for value in ("v", "v\r\n\tw\r\n x")
    admitted = section(line * join("X-$i: $value\r\n" for i in 1:31))
    refused = section(line * join("X-$i: $value\r\n" for i in 1:32))
    @test all(==(ok), answers(admitted)) && reference(admitted, "b") == ok
    @test all(==(count_refusal), answers(refused)) && reference(refused, "b") == count_refusal
end

# A section of exactly 16 KiB, its blank line included, and one byte more.
bytes_refusal = MultipartHeaderTooLarge("a part's header section is over 16384 bytes")
padded(n) = section(line * "X: " * "p"^(n - ncodeunits(line) - 7) * "\r\n")
@test all(==(ok), answers(padded(cap))) && reference(padded(cap), "b") == ok
@test all(==(bytes_refusal), answers(padded(cap + 1))) && reference(padded(cap + 1), "b") == bytes_refusal

# A section with no blank line is over the cap only when the part is: a delimiter's CRLF is not the
# part's, so the byte after the cap decides nothing until it is known not to start one.
bare(n) = Vector{UInt8}("--b\r\n" * "p"^n * "\r\n--b--\r\n")
unblanked = MultipartMalformed("a part has no blank line ending its headers")
for (n, expected) in ((cap - 1, unblanked), (cap, unblanked), (cap + 1, bytes_refusal))
    @test reference(bare(n), "b") == expected
    @test all(==(expected), answers(bare(n)))
end
# The same with a blank line that ends at the cap plus one or two and lends its CRLF to a delimiter.
for n in (cap - 3, cap - 2, cap - 1, cap)
    body = Vector{UInt8}("--b\r\n" * "p"^n * "\r\n\r\n--b--\r\n")
    @test all(==(reference(body, "b")), answers(body))
end

# The part cap, `0` for none; and part `max_parts + 1` is refused as it begins, never reported.
three = Vector{UInt8}(join("--b\r\n$line\r\n$i\r\n" for i in 1:3) * "--b--\r\n")
for max_parts in (0, 3)
    @test all(a -> length(a) == 3, answers(three; max_parts))
end
@test all(==(MultipartTooManyParts(2)), answers(three; max_parts = 2))
begun = 0
p = MultipartParser("b", 2)
@test_throws MultipartTooManyParts(2) let k = 1
    while true
        event = next_event!(p, three, k, length(three))
        event.kind == MP_PART_BEGIN && (global begun += 1)
        event.kind == MP_MORE && break
        k = event.next
    end
end
@test begun == 2
end

@testitem "Incremental multipart parser -- bounded memory, linear reads, no allocation per piece (#1026)" tags=[:core, :security] setup=[NitroCommon, MultipartFixtures] begin
using Test
using Nitro.Core.Util: MultipartParser, MultipartEvent, next_event!, finish!, MP_MORE, MP_FINISHED, MP_CONTENT, multipart_content

# A body that counts how often its bytes are read. A chunk is a range of it, not a copy.
struct CountedBytes <: AbstractVector{UInt8}
    bytes::Vector{UInt8}
    offset::Int
    len::Int
    reads::Base.RefValue{Int}
end
Base.size(c::CountedBytes) = (c.len,)
Base.@propagate_inbounds function Base.getindex(c::CountedBytes, i::Int)
    @boundscheck checkbounds(c, i)
    c.reads[] += 1
    return c.bytes[c.offset + i]
end

# The reads and content bytes of `bytes` fed in chunks of `n`.
function count_reads(bytes, boundary, n)
    reads = Ref(0)
    p = MultipartParser(boundary, 0)
    content = 0
    for offset in 0:n:(length(bytes) - 1)
        chunk = CountedBytes(bytes, offset, min(n, length(bytes) - offset), reads)
        k = 1
        while true
            event = next_event!(p, chunk, k, length(chunk))
            k = event.next
            event.kind == MP_CONTENT && (content += event.hi - event.lo + 1)
            (event.kind == MP_MORE || event.kind == MP_FINISHED) && break
        end
    end
    finish!(p)
    return reads[], content
end

file(boundary, content) = vcat(Vector{UInt8}("--$boundary\r\nContent-Disposition: form-data; name=\"f\"; filename=\"f\"\r\n\r\n"),
                               content, Vector{UInt8}("\r\n--$boundary--\r\n"))
fill_to(piece, n) = Vector{UInt8}(piece)[mod1.(1:n, ncodeunits(piece))]

# The scan is linear for any chunk size, which the client chooses: counted, not timed. Each body
# byte is read at most four times, also when the content nearly matches the delimiter everywhere (its
# prefix again and again, at a line start or not), and doubling the body doubles the reads.
near = "-"^69 * "x"
SIZE = 64 * 1024
for (boundary, piece) in ((near, "-"), (near, "\r\n--" * near[1:69]), ("-"^34 * "x", "-"), ("ab"^35, "\r\n--" * "ab"^34 * "a"),
                          ("ab"^35, "--" * "ab"^34 * "a"), ("b", "\r"), ("b", "\r\n"), ("b", "\r\n--"), ("b", "plain text "))
    for n in (1, 2, 3, 71, 72, 73, 4096, SIZE)
        body = file(boundary, fill_to(piece, SIZE))
        reads, content = count_reads(body, boundary, n)
        @test content == SIZE
        @test reads <= 4 * length(body)
        twice, _ = count_reads(file(boundary, fill_to(piece, 2 * SIZE)), boundary, n)
        @test twice <= 2.1 * reads
    end
end

# The parser holds a header section and a delimiter line at most, whatever the body's size.
cap = 16 * 1024
longest = Ref(0)
watch(p) = (longest[] = max(longest[], length(p.head)); nothing)
big = file(near, fill_to("\r\n--" * near[1:69] * "content", 8 * 1024 * 1024))
parts, _ = feed(big, near, chunks_of(big, 4096); watch)
@test length(parts) == 1 && length(parts[1][4]) == 8 * 1024 * 1024
@test longest[] < 200
# The largest section: 16 KiB of header bytes, then all of a delimiter line but its last byte.
p = MultipartParser(near, 0)
full = Vector{UInt8}("--$near\r\n" * "p"^cap * "\r\n--" * near[1:69])
@test next_event!(p, full, 1, length(full)).kind == MP_MORE
@test length(p.head) == cap + 2 + 2 + 69
@test Base.summarysize(p) < 64 * 1024

# A piece of content allocates nothing: the same body in 1 KiB chunks and in 64 KiB ones.
function drain!(p, chunk, n)
    pieces = 0
    for lo in 1:n:length(chunk)
        hi = min(length(chunk), lo + n - 1)
        k = lo
        while true
            event = next_event!(p, chunk, k, hi)
            k = event.next
            event.kind == MP_MORE && break
            pieces += 1
        end
    end
    return pieces
end
header = Vector{UInt8}("--b\r\nContent-Disposition: form-data; name=\"f\"\r\n\r\nx")
content = fill_to("text\r\n--text\r", 256 * 1024)
function measure(n)
    p = MultipartParser("b", 0)
    drain!(p, header, length(header))
    return (@allocated drain!(p, content, n)), drain!(p, content, n)
end
measure(1024)
for n in (1024, 65536)
    allocated, pieces = measure(n)
    @test pieces >= length(content) ÷ n
    @test allocated == 0
end

# One concrete type out of both steps, whatever the chunk's type.
@test isbitstype(MultipartEvent)
for chunk in (content, view(content, 2:100), codeunits("text"))
    @test (@inferred next_event!(MultipartParser("b", 0), chunk, 1, length(chunk))) isa MultipartEvent
end
p = MultipartParser("b", 0)
next_event!(p, Vector{UInt8}("--b--"), 1, 5)
@test (@inferred finish!(p)) isa MultipartEvent
event = MultipartEvent(MP_CONTENT, false, 3, 1, 2)
@test (@inferred multipart_content(p, content, event)) == b"te"
end

@testitem "Incremental multipart parser -- a refusal and the end are final (#1026)" tags=[:core] setup=[NitroCommon, MultipartFixtures] begin
using Test
using Nitro.Core.Util: MultipartParser, next_event!, finish!, MP_MORE, MP_FINISHED, MP_PART_BEGIN, MultipartMalformed

good = Vector{UInt8}("--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n--b--")
caught(f) = try f(); nothing catch e; e end

# Refused while reading, and refused by `finish!`: the same exception from both, every time.
bad = Vector{UInt8}("--b?")
p = MultipartParser("b", 0)
refusal = caught(() -> next_event!(p, bad, 1, 4))
@test refusal == MultipartMalformed("a boundary delimiter is not followed by CRLF")
@test caught(() -> next_event!(p, good, 1, length(good))) === refusal
@test caught(() -> next_event!(p, UInt8[], 1, 0)) === refusal
@test caught(() -> finish!(p)) === refusal
p = MultipartParser("b", 0)
refusal = caught(() -> finish!(p))
@test refusal == MultipartMalformed("it has no boundary delimiter")
@test caught(() -> next_event!(p, good, 1, length(good))) === refusal

# Finished by its closing line, with the epilogue ignored, or by `finish!`.
p = MultipartParser("b", 0)
closed = Vector{UInt8}("--b--\r\nepilogue\r\n--b?")
event = next_event!(p, closed, 1, length(closed))
@test event.kind == MP_FINISHED && event.next == length(closed) + 1
@test next_event!(p, bad, 1, 4).kind == finish!(p).kind == next_event!(p, UInt8[], 1, 0).kind == MP_FINISHED
p = MultipartParser("b", 0)
@test next_event!(p, closed, 1, 5).kind == MP_MORE
@test finish!(p).kind == MP_FINISHED
@test next_event!(p, bad, 1, 4).kind == MP_FINISHED

# An empty chunk is never the end, and changes nothing; the range is checked.
p = MultipartParser("b", 0)
@test next_event!(p, good, 1, 0).kind == MP_MORE
event = next_event!(p, good, 1, length(good))
@test event.kind == MP_PART_BEGIN && p.part.name == "a" && !p.part.has_filename
@test_throws BoundsError next_event!(p, good, 0, 1)
@test_throws BoundsError next_event!(p, good, 1, length(good) + 1)

# A boundary the state could not be kept for: no HTTP header can carry one.
@test_throws ArgumentError MultipartParser("a\r\nb", 0)
@test_throws ArgumentError MultipartParser("a"^71, 0)
end

@testitem "stream_body: the parser corpora over a socket, against the same route without it (#1026)" tags=[:core, :network] setup=[NitroCommon, StreamBodyFixtures, MultipartFixtures] begin
using Test
using Nitro
using Random
using Sockets

function dump_fields(req)
    m = multipart(req)
    io = IOBuffer()
    show_file(f) = print(io, "F", repr((f.name, f.filename, f.content_type)), bytes2hex(read(f)), ";")
    for name in sort!(collect(keys(m)))
        v = m[name]
        print(io, repr(name), ":")
        v isa FormFile ? show_file(v) : v isa Vector{FormFile} ? foreach(show_file, v) :
            print(io, bytes2hex(codeunits(v isa String ? v : join(v, "\0"))), v isa String)
    end
    return Res.send(String(take!(io)))
end
app = App()
urlpatterns(app, "", path("/s", dump_fields; method = "POST", stream_body = true), path("/w", dump_fields; method = "POST"))

rng = Xoshiro(rand(RandomDevice(), UInt64))
@info "stream_body corpora" rng
bodies = [(what, bytes, boundary) for (what, corpus) in
          (("base", first(base_corpus())), ("aimed", aimed_corpus()), ("folded", folded_corpus()))
          for (bytes, boundary) in corpus]

function send(port, target, boundary, bytes, split)
    sock = Sockets.connect("127.0.0.1", port)
    Sockets.nagle(sock, false)
    try
        type = "multipart/form-data; boundary=\"$boundary\""
        chunky = split && rand(rng, Bool)
        payload = if chunky
            io = IOBuffer()
            k = 1
            while k <= length(bytes)
                n = min(rand(rng, 1:max(1, length(bytes) ÷ 2)), length(bytes) - k + 1)
                print(io, string(n, base = 16), "\r\n"); write(io, view(bytes, k:k+n-1)); print(io, "\r\n")
                k += n
            end
            print(io, "0\r\n\r\n")
            vcat(Vector{UInt8}(head_for(target, "Transfer-Encoding: chunked"; type)), take!(io))
        else
            vcat(Vector{UInt8}(head_for(target, length(bytes); type)), bytes)
        end
        if split
            cuts = sort!(unique!(rand(rng, 1:length(payload), rand(rng, 1:4))))
            at = 1
            for cut in cuts
                write(sock, view(payload, at:cut)); yield()
                at = cut + 1
            end
            write(sock, view(payload, at:length(payload)))
        else
            write(sock, payload)
        end
        return read_response(sock)[1:2]
    finally
        close(sock)
    end
end

with_server(app) do port, dir, server
    different = String[]
    answers = asyncmap(bodies; ntasks = 8) do (what, bytes, boundary)
        whole = send(port, "/w", boundary, bytes, false)
        streamed = send(port, "/s", boundary, bytes, true)
        # `max_fields` and the parser's refusals carry one body text each, so the pair compares whole.
        whole == streamed || push!(different, "$what: $(first(whole)) and $(first(streamed))")
        first(whole)
    end
    @test different == String[]
    @test count(==(200), answers) > 50 && count(==(400), answers) > 50
    @test Set(answers) == Set([200, 400])
end
end
