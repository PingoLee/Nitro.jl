# Converts llhttp's request test vectors into corpus 2 (#1021 step 0), test/.helpers/http1/corpus_llhttp.jl.
#
#     julia --project=. test/.helpers/http1/convert_llhttp.jl <llhttp checkout>/test/request > test/.helpers/http1/corpus_llhttp.jl
#
# The vectors are nodejs/llhttp's `test/request/*.md` (MIT, notice in LICENSE.md) at the commit in
# `LLHTTP_SHA`; check that commit out before running (`git clone https://github.com/nodejs/llhttp`
# then `git -C llhttp checkout <LLHTTP_SHA>`). Run from the repository root in Nitro's project:
# verdict.jl, which it includes with llhttp_overrides.jl, loads HTTP.
#
# What a case becomes:
#   - the input follows llhttp's own md-test.ts: drop the block's final newline, drop `\`+newline,
#     every newline becomes CRLF, then the escapes `\r \n \t \f \xNN \NNN`, a char each, written as
#     UTF-8 (as md-test.ts hands the string to its parser);
#   - the expected verdict is llhttp's, read from the case's log by OFFSET, never from the quoted
#     span text: method, url, version and header spans give the request; `headers complete …
#     flags=` gives the framing (F_CHUNKED 0x8, F_CONTENT_LENGTH 0x20) and, with the version, the
#     keep-alive rule of `llhttp_should_keep_alive` (F_CONNECTION_CLOSE 0x2, F_CONNECTION_KEEP_ALIVE
#     0x1); body spans give the body; header spans after the last chunk give the trailers; `message
#     complete off=` is where the request ended; a request line without a version (HTTP/0.9, which
#     llhttp accepts) is recorded as version 0.9;
#   - a refusal keeps only its status (`:unspecified` reason): llhttp's error codes do not map onto
#     Nitro's reasons one to one. "Invalid HTTP version" is 505; every other error 400;
#   - then four systematic rules where the strict policy (corpus_smuggling.jl) and llhttp part:
#       R1 an error inside the input's last, unterminated line is `Incomplete`: a line is judged
#          when its LF arrives (or when it passes the line limit), and llhttp judges it per byte;
#       R2 CR/LF bytes after a request that llhttp skips are a leading empty line, refused 400
#          (corpus case reqline/empty-line-first);
#       R3 after a request that closes the connection the rest is never parsed: `Closed(rest)`
#          (llhttp's code 5, "data after Connection: close", is the same verdict);
#       R4 an HTTP/1.1 request whose head llhttp completes with no `Host` field gets
#          `Host: llhttp.test` (for an absolute-form target, the target's own authority) inserted
#          right after its request line, and llhttp's offsets move with it. llhttp does not check Host (a server rule, RFC 9112 §3.2, which corpus 1
#          covers); without the insertion most vectors would test only the missing-Host 400;
#   - finally `LLHTTP_OVERRIDES` (llhttp_overrides.jl) replaces the verdict of named cases where the
#     strict policy refuses what llhttp accepts or the other way round, each with its reason.
#
# Skipped, and counted in the generated header: response cases (not in test/request), cases for a
# lenient flag (`type` other than `request`), cases that test a callback rather than a verdict
# (`pause`, `skipBody`, `request-finish`), CONNECT/Upgrade hand-offs (llhttp pauses there; Nitro's
# upgrade is #1021 step 5), non-HTTP protocols (RTSP, ICE), and logs written as regexes.

const LLHTTP_SHA = "2c4ac104bc4364883eef38c3ce0141be10409e4d"

include(joinpath(@__DIR__, "verdict.jl"))
include(joinpath(@__DIR__, "llhttp_overrides.jl"))

const F_CONNECTION_KEEP_ALIVE = 0x1
const F_CONNECTION_CLOSE = 0x2
const F_CHUNKED = 0x8
const F_CONTENT_LENGTH = 0x20

struct RawCase
    id::String
    file::String
    line::Int
    meta::String
    http::String
    log::Vector{String}
end

slug(s) = strip(replace(lowercase(replace(s, r"[`\"'()]" => "")), r"[^a-z0-9]+" => "-"), '-')

"Split one llhttp .md file into its cases (a heading, a meta comment, an `http` block, a `log` block)."
function read_cases(path::String)
    stem = splitext(basename(path))[1]
    lines = readlines(path)
    cases = RawCase[]
    h2, h3 = "", ""
    meta, meta_line = "", 0
    i = 1
    http = nothing
    while i <= length(lines)
        l = lines[i]
        if startswith(l, "## ")
            h2, h3 = String(slug(l[4:end])), ""
        elseif startswith(l, "### ")
            h3 = String(slug(l[5:end]))
        elseif (m = match(r"^<!-- meta=(.*) -->", l)) !== nothing
            meta, meta_line = String(m[1]), i
        elseif l == "```http" || l == "```log"
            kind = l[4:end]
            j = i + 1
            block = String[]
            while lines[j] != "```"
                push!(block, lines[j]); j += 1
            end
            if kind == "http"
                http = join(block .* "\n")
            else
                id = stem * "/" * h2 * (isempty(h3) ? "" : "/" * h3)
                push!(cases, RawCase(id, stem, meta_line, meta, http, block))
                http = nothing
            end
            i = j
        end
        i += 1
    end
    # Unique ids: a heading repeated under one parent gets a suffix.
    seen = Dict{String,Int}()
    out = RawCase[]
    for c in cases
        n = get(seen, c.id, 0) + 1
        seen[c.id] = n
        push!(out, n == 1 ? c : RawCase(c.id * "-$n", c.file, c.line, c.meta, c.http, c.log))
    end
    return out
end

"md-test.ts's input rules, char by char, written out as UTF-8."
function convert_input(raw::String)::Vector{UInt8}
    # JavaScript's `/\n$/` matches only the very last newline; PCRE's `$` also matches before a
    # final newline, so the regex would drop two.
    s = endswith(raw, "\n") ? chop(raw) : raw
    s = replace(s, r"\\(\r\n|\r|\n)" => "")
    s = replace(s, r"\r\n|\r|\n" => "\r\n")
    s = replace(s, "\\r" => "\r")
    s = replace(s, "\\n" => "\n")
    s = replace(s, "\\t" => "\t")
    s = replace(s, "\\f" => "\f")
    s = replace(s, r"\\x([0-9a-fA-F]+)" => m -> string(Char(parse(UInt32, m[3:end]; base = 16))))
    s = replace(s, r"\\([0-7]{1,3})" => m -> string(Char(parse(UInt32, m[2:end]; base = 8))))
    occursin(r"\$\{.+?\}", s) && error("an inline-JavaScript input: not supported")
    return Vector{UInt8}(codeunits(s))
end

meta_type(meta) = (m = match(r"\"type\"\s*:\s*\"([^\"]+)\"", meta)) === nothing ? "" : String(m[1])
meta_has(meta, key) = occursin("\"$key\"", meta)

mutable struct Building
    method::String; target::String; protocol::String; major::UInt8; minor::UInt8
    fields::Vector{Pair{String,String}}; trailers::Vector{Pair{String,String}}
    field::Vector{UInt8}; value::Vector{UInt8}; in_trailers::Bool; head_done::Bool
    flags::UInt32; content_length::Int64; body::Vector{UInt8}
end
Building() = Building("", "", "", 0, 0, Pair{String,String}[], Pair{String,String}[], UInt8[], UInt8[], false, false, 0, -1, UInt8[])

function parse_log(log::Vector{String})
    evs = Tuple{Int,Int,String}[]
    for l in log
        m = match(r"^off=(\d+) (?:len=(\d+) )?(.*)$", l)
        m === nothing && error("unreadable log line: $l")
        push!(evs, (parse(Int, m[1]), m[2] === nothing ? 0 : parse(Int, m[2]), String(m[3])))
    end
    return evs
end

"""
R4's insertions: for each request whose head llhttp completes as HTTP/1.1 or later with no `Host`
field, the offset just past its request line and the field to insert there: `Host: llhttp.test`,
or for an absolute-form target, its own authority (userinfo dropped), so the two agree.
"""
function host_insertions(bytes::Vector{UInt8}, evs)
    points = Int[]
    fields = String[]
    start, has_host, v11, target = 0, false, false, ""
    for (off, len, ev) in evs
        if ev == "message begin"
            start, has_host, v11, target = off, false, false, ""
        elseif startswith(ev, "span[url]")
            target *= String(bytes[off+1:off+len])
        elseif startswith(ev, "span[version]")
            v = String(bytes[off+1:off+len])
            v11 = (parse(Int, v[1:1]), parse(Int, v[3:3])) >= (1, 1)
        elseif startswith(ev, "span[header_field]")
            ascii_lower(String(bytes[off+1:off+len])) == "host" && (has_host = true)
        elseif startswith(ev, "headers complete")
            if v11 && !has_host
                lf = findnext(==(0x0a), bytes, start + 1)
                push!(points, lf)   # a 1-based LF index is the 0-based offset just past it
                m = match(r"^[A-Za-z]+://(?:[^/?#@]*@)?([^/?#]+)", target)
                push!(fields, "Host: " * (m === nothing ? "llhttp.test" : String(m[1])) * "\r\n")
            end
        end
    end
    return points, fields
end

"""
    llhttp_verdict(bytes, log) -> (bytes', Outcome or a skip reason::String, rules applied)

`bytes'` is the input after R4's insertions, which is what the case holds.
"""
function llhttp_verdict(orig::Vector{UInt8}, log::Vector{String})
    any(startswith(l, "/") for l in log) && return (orig, "a log written as a regex", String[])
    evs = parse_log(log)
    rules = String[]
    points, inserts = host_insertions(orig, evs)
    bytes = copy(orig)
    for j in reverse(eachindex(points))
        splice!(bytes, points[j]+1:points[j], codeunits(inserts[j]))
    end
    isempty(points) || push!(rules, "R4")
    remap(off) = off + sum((sizeof(inserts[j]) for j in eachindex(points) if points[j] <= off); init = 0)
    msgs = Msg[]
    b = nothing
    inserted = ""
    last_end = 0
    span(off, len) = bytes[off+1:off+len]
    flush_field!(b) = if !isempty(b.field) || !isempty(b.value)
        push!(b.in_trailers ? b.trailers : b.fields, String(copy(b.field)) => String(copy(b.value)))
        empty!(b.field); empty!(b.value)
    end
    for (off0, len, ev) in evs
        off = remap(off0)
        if ev == "message begin"
            if off > last_end
                gap = bytes[last_end+1:off]
                all(x -> x == 0x0d || x == 0x0a, gap) || error("bytes llhttp skipped are not CR/LF")
                push!(rules, "R2")
                return (bytes, Outcome(msgs, Refused(400, :bad_request_line)), rules)
            end
            b = Building()
            lf = findnext(==(0x0a), orig, off0 + 1)
            j = lf === nothing ? nothing : findfirst(==(lf), points)
            inserted = j === nothing ? "" : inserts[j]
        elseif startswith(ev, "span[method]")
            b.method = String(span(off, len))
        elseif startswith(ev, "span[url]")
            b.target *= String(span(off, len))
        elseif startswith(ev, "span[protocol]")
            b.protocol = String(span(off, len))
        elseif startswith(ev, "span[version]")
            v = String(span(off, len))
            b.major, b.minor = parse(UInt8, v[1:1]), parse(UInt8, v[3:3])
        elseif startswith(ev, "span[header_field]")
            isempty(b.value) || flush_field!(b)
            append!(b.field, span(off, len))
        elseif startswith(ev, "span[header_value]")
            append!(b.value, span(off, len))
        elseif ev == "header_value complete"
            flush_field!(b)
        elseif startswith(ev, "headers complete")
            flush_field!(b)
            b.head_done = true
            fm = match(r"flags=([0-9a-f]+) content_length=(\d+)", ev)
            b.flags = parse(UInt32, fm[1]; base = 16)
            b.content_length = parse(Int64, fm[2])
            if b.protocol == ""
                b.major, b.minor = 0, 9    # an HTTP/0.9 request line, which llhttp accepts
            elseif b.protocol != "HTTP"
                return (bytes, "a non-HTTP protocol ($(b.protocol))", String[])
            end
        elseif startswith(ev, "span[body]")
            append!(b.body, span(off, len))
        elseif startswith(ev, "chunk header len=0")
            b.in_trailers = true
        elseif ev == "message complete"
            flush_field!(b)
            framing = b.flags & F_CHUNKED != 0 ? :chunked : b.flags & F_CONTENT_LENGTH != 0 ? :length : :none
            cl = framing === :length ? b.content_length : Int64(-1)
            ka = (b.major, b.minor) >= (1, 1) ? b.flags & F_CONNECTION_CLOSE == 0 : b.flags & F_CONNECTION_KEEP_ALIVE != 0
            raw = isempty(inserted) ? b.fields : vcat(["Host" => strip(inserted[7:end])], b.fields)
            fields = fold_fields(norm_fields(raw))
            hv = [last(p) for p in fields if first(p) == "host"]
            push!(msgs, Msg(b.method, b.target, b.major, b.minor, fields, length(hv) == 1 ? hv[1] : nothing,
                            framing, cl, copy(b.body), fold_fields(norm_fields(b.trailers)), ka, off))
            last_end = off
            if !ka
                rest = length(bytes) - off
                rest > 0 && push!(rules, "R3")
                return (bytes, Outcome(msgs, rest == 0 ? End() : Closed(rest)), rules)
            end
            b = nothing
        elseif startswith(ev, "error code=")
            em = match(r"error code=(\d+) reason=\"(.*)\"", ev)
            code = parse(Int, em[1])
            (code == 22 || code == 23) && return (bytes, "a CONNECT/Upgrade hand-off (llhttp pauses)", String[])
            if code == 5
                push!(rules, "R3")
                return (bytes, Outcome(msgs, Closed(length(bytes) - last_end)), rules)
            end
            # R1: an error inside the input's last line, which no LF ends, or a framing error
            # (4 duplicate Content-Length, 11 invalid Content-Length, 15 invalid Transfer-Encoding)
            # in a header section the input never completes: both are judged later than llhttp
            # judges them, so the truncated input is still incomplete.
            unterminated = findnext(==(0x0a), bytes, off + 1) === nothing && !(off == length(bytes) && bytes[end] == 0x0a)
            head_in_input = findnext(codeunits("\r\n\r\n"), bytes, last_end + 1) !== nothing
            framing_early = code in (4, 11, 15) && b !== nothing && !b.head_done && !head_in_input
            if unterminated || framing_early
                push!(rules, "R1")
                return (bytes, Outcome(msgs, Incomplete()), rules)
            end
            status = em[2] == "Invalid HTTP version" ? 505 : 400
            return (bytes, Outcome(msgs, Refused(status, :unspecified)), rules)
        elseif startswith(ev, "pause")
            return (bytes, "a pause callback", String[])
        end
    end
    # The log ended without a verdict for the bytes after the last request.
    if last_end == length(bytes)
        return (bytes, Outcome(msgs, End()), rules)
    elseif b === nothing && all(x -> x == 0x0d || x == 0x0a, bytes[last_end+1:end])
        push!(rules, "R2")
        rest = bytes[last_end+1:end]
        return (bytes, Outcome(msgs, rest == [0x0d] ? Incomplete() : Refused(400, :bad_request_line)), rules)
    end
    return (bytes, Outcome(msgs, Incomplete()), rules)
end

# ── Writing Julia source ────────────────────────────────────────────────────────────────────────

lit(s::AbstractString) = repr(String(s))
lit(v::Vector{UInt8}) = "Vector{UInt8}(" * repr(String(copy(v))) * ")"
lit(p::Vector{Pair{String,String}}) = "Pair{String,String}[" * join((lit(k) * " => " * lit(v) for (k, v) in p), ", ") * "]"
lit(::Nothing) = "nothing"
lit(t::Refused) = "Refused($(t.status), :$(t.reason))"
lit(::Incomplete) = "Incomplete()"
lit(::End) = "End()"
lit(t::Closed) = "Closed($(t.rest))"
lit(m::Msg) = "Msg(" * join((lit(m.method), lit(m.target), repr(m.major), repr(m.minor), lit(m.headers), lit(m.host),
                             repr(m.framing), "Int64($(m.content_length))", lit(m.body), lit(m.trailers), repr(m.keepalive),
                             string(m.consumed)), ", ") * ")"
lit(o::Outcome) = "Outcome(Msg[" * join((lit(m) for m in o.msgs), ", ") * "], " * lit(o.tail) * ")"

function main(dir::String)
    skips = Dict{String,Int}()
    rule_counts = Dict{String,Int}()
    out = IOBuffer()
    n = 0
    nover = 0
    unused = Set(keys(LLHTTP_OVERRIDES))
    for path in sort(filter(f -> endswith(f, ".md"), readdir(dir; join = true)))
        for c in read_cases(path)
            t = meta_type(c.meta)
            reason = if t == "request-finish"
                "request-finish (tests the parser's finish callback)"
            elseif t != "request"
                "a lenient-flag variant ($t)"
            elseif meta_has(c.meta, "pause")
                "a pause callback"
            elseif meta_has(c.meta, "skipBody")
                "skipBody (tests the on_headers_complete return value)"
            else
                nothing
            end
            if reason !== nothing
                skips[reason] = get(skips, reason, 0) + 1
                continue
            end
            bytes, v, rules = llhttp_verdict(convert_input(c.http), c.log)
            if v isa String
                skips[v] = get(skips, v, 0) + 1
                continue
            end
            for r in rules
                rule_counts[r] = get(rule_counts, r, 0) + 1
            end
            note = isempty(rules) ? "" : "rules " * join(rules, ",")
            if haskey(LLHTTP_OVERRIDES, c.id)
                ov = LLHTTP_OVERRIDES[c.id]
                delete!(unused, c.id)
                v = ov.expected(v, bytes)
                note = "OVERRIDE: " * ov.why
                nover += 1
            end
            n += 1
            println(out, "    Case(", lit(c.id), ",\n         ", lit(String(copy(bytes))), ",\n         ", lit(v), ",\n         ",
                    lit("llhttp test/request/$(c.file).md:$(c.line)"), "; choice = ", lit(note), "),")
        end
    end
    isempty(unused) || error("overrides name cases that do not exist: $(collect(unused))")
    println("# GENERATED by test/.helpers/http1/convert_llhttp.jl -- do not edit; edit llhttp_overrides.jl and re-run.")
    println("#")
    println("# Corpus 2 (#1021 step 0): nodejs/llhttp's request test vectors (MIT, notice in LICENSE.md),")
    println("# test/request/*.md at commit $LLHTTP_SHA.")
    println("#")
    println("# $n cases converted ($nover with an override). Systematic rules applied (see the converter): ",
            join(("$r: $(rule_counts[r])" for r in sort(collect(keys(rule_counts)))), ", "), ".")
    println("# Skipped, by reason:")
    for (r, k) in sort(collect(skips); by = first)
        println("#   $k  $r")
    end
    println()
    println("const LLHTTP_CORPUS_SHA = \"$LLHTTP_SHA\"")
    println("const LLHTTP_SKIPPED = Dict{String,Int}(", join((lit(r) * " => $k" for (r, k) in sort(collect(skips); by = first)), ", "), ")")
    println()
    println("const CORPUS_LLHTTP = Case[")
    print(String(take!(out)))
    println("]")
end

abspath(PROGRAM_FILE) == (@__FILE__) && main(ARGS[1])
