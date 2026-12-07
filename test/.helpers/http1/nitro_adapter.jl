# Nitro's adapter for the conformance verdict (#1021 step 1): `verdict_nitro(bytes)` reduces Nitro's
# HTTP/1.1 parser (src/utilities/http1parser.jl) to the `Outcome` of verdict.jl, as
# `verdict_httpjl` does HTTP.jl's reader.
#
# It drives the parser the way #1021 step 2's connection loop will: the bytes received so far are a
# prefix of the input, the head parser resumes over that growing prefix, then the body is framed
# from what the head reported (a `Content-Length` is copied, a chunked body fed to the decoder),
# and the next request starts where this one ended. `splits` sets how the prefix grows: `nothing`
# hands over the whole input at once, a vector of chunk sizes hands it over that many bytes at a
# time (cycling), so `fill(1, n)` is byte by byte. The verdict must not depend on it.
#
# Needs verdict.jl and a loaded Nitro.

using Nitro

const _U = Nitro.Core.Util

_framing_symbol(f::UInt8) = f == _U.HTTP1_FRAMING_CHUNKED ? :chunked : f == _U.HTTP1_FRAMING_LENGTH ? :length : :none

"""
    verdict_nitro(bytes; splits = nothing, limits = HTTP1Limits()) -> Outcome
"""
function verdict_nitro(bytes::Vector{UInt8}; splits = nothing, limits = _U.HTTP1Limits())::Outcome
    total = length(bytes)
    step = 0
    grow(avail) = splits === nothing ? total : min(total, avail + splits[mod1(step += 1, length(splits))])
    avail = grow(0)
    msgs = Msg[]
    pos = 1
    sc = _U.HTTP1HeadScanner()
    while true
        pos > total && return Outcome(msgs, End())
        local head::_U.HTTP1Head
        while true
            r = _U.parse_request_head!(sc, bytes, pos, avail, limits)
            r isa _U.HTTP1Refused && return Outcome(msgs, Refused(Int(r.status), r.reason))
            if r isa _U.HTTP1Incomplete
                avail == total && return Outcome(msgs, Incomplete())
                avail = grow(avail)
                continue
            end
            head = r
            break
        end
        start = pos + head.consumed
        body = UInt8[]
        trailers = Pair{String,String}[]
        if head.framing == _U.HTTP1_FRAMING_LENGTH
            head.content_length > total - start + 1 && return Outcome(msgs, Incomplete())
            stop = start + Int(head.content_length) - 1
            while avail < stop
                avail = grow(avail)
            end
            append!(body, view(bytes, start:stop))
            next = stop + 1
        elseif head.framing == _U.HTTP1_FRAMING_CHUNKED
            d = _U.HTTP1ChunkedDecoder()
            i = start
            while true
                r = _U.decode_chunked!(d, bytes, i, avail, body, limits)
                r isa _U.HTTP1Refused && return Outcome(msgs, Refused(Int(r.status), r.reason))
                i += r
                _U.chunked_done(d) && break
                avail == total && return Outcome(msgs, Incomplete())
                avail = grow(avail)
            end
            trailers = norm_fields(collect(d.trailers))
            next = i
        else
            next = start
        end
        push!(msgs, Msg(head.method, head.target, head.major, head.minor, norm_fields(collect(head.headers)), head.host,
                        _framing_symbol(head.framing), head.content_length, body, trailers, !head.close, next - 1))
        if head.close
            rest = total - (next - 1)
            return Outcome(msgs, rest == 0 ? End() : Closed(rest))
        end
        pos = next
        avail < pos && pos <= total && (avail = grow(avail))
    end
end
