# Generated HTTP/1.1 inputs (#1021 step 0): valid requests and their mutations, from a seed.
#
# `generated_inputs(rng, n)` returns `n` raw inputs: about half are well-formed pipelines of one to
# three requests, the rest are one of those after a mutation (a byte changed, a header line
# duplicated, a CRLF turned into a bare LF, a framing header added, a byte inserted or dropped, the
# input cut short). Step 0 runs them through HTTP.jl only, to show its adapter never throws past
# its mapping; step 1 compares Nitro's verdict on them with HTTP.jl's.
#
# Uses Base and Random only. The generator's output for a seed is pinned by the suite's floors, not
# by exact bytes: Random's streams are not promised stable across Julia versions.

using Random

const GEN_METHODS = ["GET", "GET", "GET", "POST", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "PURGE"]
const GEN_NAMES = ["Accept", "accept-encoding", "User-Agent", "X-Request-Id", "Cookie", "Cache-Control",
                   "Content-Type", "X-Forwarded-For", "Authorization", "If-None-Match", "Referer", "X-Custom",
                   "sec-fetch-mode", "Accept-Language", "Origin", "X-A", "X-B", "Set-Cookie", "Via", "Pragma"]
const GEN_TCHAR = Vector{UInt8}("!#\$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
const GEN_PATH_CHARS = Vector{UInt8}("abcxyz0123456789-._~%!\$&'()*+,;=:@/")
const GEN_HOSTS = ["example.com", "example.com:8080", "127.0.0.1:8080", "[::1]:8080", "a-b.example.org", "EXAMPLE.com"]

gen_token(rng, n = rand(rng, 1:12)) = String(rand(rng, GEN_TCHAR, n))

function gen_value(rng)
    r = rand(rng)
    r < 0.10 && return ""
    bytes = UInt8[]
    for _ in 1:rand(rng, 1:40)
        c = rand(rng)
        push!(bytes, c < 0.85 ? rand(rng, 0x21:0x7e) : c < 0.93 ? 0x20 : c < 0.97 ? 0x09 : rand(rng, 0x80:0xff))
    end
    # Field values do not start or end with whitespace once trimmed; leave some to be trimmed.
    pre = rand(rng) < 0.2 ? rand(rng, [" ", "\t", "  "]) : ""
    post = rand(rng) < 0.2 ? rand(rng, [" ", "\t"]) : ""
    return pre * String(bytes) * post
end

function gen_target(rng, method, host)
    method == "OPTIONS" && rand(rng) < 0.3 && return "*"
    path = "/" * String(rand(rng, GEN_PATH_CHARS, rand(rng, 0:20)))
    rand(rng) < 0.3 && (path *= "?" * gen_token(rng) * "=" * gen_token(rng))
    rand(rng) < 0.08 && return "http://" * host * path
    return path
end

function gen_chunked_body(rng)
    body = UInt8[]
    wire = IOBuffer()
    for _ in 1:rand(rng, 0:4)
        n = rand(rng, 1:40)
        data = rand(rng, 0x20:0x7e, n)
        append!(body, data)
        size = string(n; base = 16)
        rand(rng) < 0.2 && (size = uppercase(size))
        rand(rng) < 0.1 && (size = "0" * size)
        ext = rand(rng) < 0.2 ? ";" * gen_token(rng) * (rand(rng) < 0.5 ? "=" * gen_token(rng) : "") : ""
        write(wire, size, ext, "\r\n", data, "\r\n")
    end
    write(wire, "0\r\n")
    for _ in 1:(rand(rng) < 0.2 ? rand(rng, 1:2) : 0)
        write(wire, "X-Trailer-", gen_token(rng, 3), ": ", gen_token(rng), "\r\n")
    end
    write(wire, "\r\n")
    return take!(wire), body
end

"One well-formed request, as bytes. `last` makes it the last request of its pipeline."
function gen_request(rng; last::Bool)
    method = rand(rng, GEN_METHODS)
    v10 = rand(rng) < 0.12
    host = rand(rng, GEN_HOSTS)
    target = gen_target(rng, method, host)
    io = IOBuffer()
    write(io, method, " ", target, v10 ? " HTTP/1.0" : " HTTP/1.1", "\r\n")
    fields = Pair{String,String}[]
    (!v10 || rand(rng) < 0.5) && push!(fields, (rand(rng) < 0.8 ? "Host" : "host") => host)
    for _ in 1:rand(rng, 0:8)
        name = rand(rng) < 0.8 ? rand(rng, GEN_NAMES) : "X-" * gen_token(rng)
        name in ("Host", "host") && continue
        push!(fields, name => gen_value(rng))
    end
    shuffle!(rng, fields)
    framing = rand(rng)
    body_wire = UInt8[]
    if framing < 0.25
        n = rand(rng, 0:60)
        push!(fields, (rand(rng) < 0.8 ? "Content-Length" : "content-length") => string(n))
        body_wire = rand(rng, 0x00:0xff, n)
    elseif framing < 0.40 && !v10
        push!(fields, "Transfer-Encoding" => rand(rng, ["chunked", "Chunked", "chunked "]))
        body_wire, _ = gen_chunked_body(rng)
    end
    if v10
        # A 1.0 request closes unless it asks to stay open; most that are not last do.
        rand(rng) < (last ? 0.2 : 0.8) && push!(fields, "Connection" => "keep-alive")
    elseif last && rand(rng) < 0.3
        push!(fields, "Connection" => rand(rng, ["close", "Close", "keep-alive, close"]))
    end
    rand(rng) < 0.05 && push!(fields, "Expect" => "100-continue")
    for (k, val) in fields
        sep = rand(rng) < 0.85 ? ": " : rand(rng, [":", ":\t", ":  "])
        write(io, k, sep, val, "\r\n")
    end
    write(io, "\r\n", body_wire)
    return take!(io)
end

function gen_pipeline(rng)
    n = rand(rng) < 0.7 ? 1 : rand(rng, 2:3)
    out = UInt8[]
    for i in 1:n
        append!(out, gen_request(rng; last = i == n))
    end
    return out
end

const GEN_FRAMING_LINES = ["Content-Length: 5\r\n", "Transfer-Encoding: chunked\r\n", "Content-Length: 0\r\n",
                           "Transfer-Encoding: gzip, chunked\r\n", "Content-Length: 5, 5\r\n", "Transfer-Encoding: identity\r\n",
                           "Host: other.example\r\n", "Content-Length: +5\r\n", "Transfer-Encoding : chunked\r\n"]
const GEN_FLIP_BYTES = UInt8[0x0d, 0x0a, 0x00, 0x20, 0x09, UInt8(':'), UInt8(';'), UInt8('0'), UInt8('f'), 0x7f, 0xff, UInt8('"')]

"One of the mutations, applied to `bytes` (which it may change in place)."
function mutate(rng, bytes::Vector{UInt8})
    isempty(bytes) && return bytes
    lfs = findall(==(0x0a), bytes)
    k = rand(rng, 1:8)
    if k == 1                                   # a byte changed
        i = rand(rng, eachindex(bytes))
        bytes[i] = rand(rng) < 0.7 ? rand(rng, GEN_FLIP_BYTES) : rand(rng, 0x00:0xff)
    elseif k == 2 && length(lfs) >= 2           # a header line duplicated
        j = rand(rng, 1:length(lfs)-1)
        line = bytes[lfs[j]+1:lfs[j+1]]
        splice!(bytes, lfs[j+1]+1:lfs[j+1], line)
    elseif k == 3 && !isempty(lfs)              # a CRLF turned into a bare LF
        i = rand(rng, lfs)
        i > 1 && bytes[i-1] == 0x0d && deleteat!(bytes, i - 1)
    elseif k == 4 && !isempty(lfs)              # a framing header added after the request line
        splice!(bytes, lfs[1]+1:lfs[1], codeunits(rand(rng, GEN_FRAMING_LINES)))
    elseif k == 5                               # a byte inserted
        i = rand(rng, 1:length(bytes)+1)
        insert!(bytes, i, rand(rng, GEN_FLIP_BYTES))
    elseif k == 6                               # a byte dropped
        deleteat!(bytes, rand(rng, eachindex(bytes)))
    elseif k == 7                               # cut short
        resize!(bytes, rand(rng, 0:length(bytes)-1))
    elseif k == 8 && length(lfs) >= 2           # a line folded into the one before (obs-fold)
        j = rand(rng, 1:length(lfs)-1)
        insert!(bytes, lfs[j] + 1, rand(rng, [0x20, 0x09]))
    end
    return bytes
end

"""
    generated_inputs(rng, n) -> Vector{Vector{UInt8}}

`n` inputs, about half well-formed and half mutated (one to three mutations each).
"""
function generated_inputs(rng::AbstractRNG, n::Int)
    out = Vector{UInt8}[]
    for i in 1:n
        b = gen_pipeline(rng)
        if isodd(i)
            for _ in 1:rand(rng, 1:3)
                mutate(rng, b)
            end
        end
        push!(out, b)
    end
    return out
end
