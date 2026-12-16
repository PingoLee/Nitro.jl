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
using Nitro.Core.Util: multipart_parts, MultipartMalformed, MultipartHeaderTooLarge, MultipartTooManyParts

export CURL_BOUNDARY, CURL_BODY, CHROMIUM_BOUNDARY, CHROMIUM_BODY, nitro_parts, http_parts,
       mp_request, REFUSED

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

rng2 = Random.Xoshiro(981)
aimed = Tuple{Vector{UInt8}, String}[aimed_body(rng2) for _ in 1:600]
for _ in 1:300
    body, boundary = aimed[rand(rng2, 1:length(aimed))]
    push!(aimed, (mutate(rng2, body, boundary), boundary))
end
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
rng3 = Random.Xoshiro(1008)
folded = Tuple{Vector{UInt8}, String}[folded_body(rng3) for _ in 1:400]
for _ in 1:200
    body, boundary = folded[rand(rng3, 1:length(folded))]
    push!(folded, (mutate(rng3, body, boundary), boundary))
end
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
