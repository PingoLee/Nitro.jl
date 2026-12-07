# A raw-socket client for the HTTP/1.1 server tests (#1021 step 2): bytes in, bytes out, no
# parsing on the way, so two servers can be compared on exactly what they send.
#
# `NitroCommon.raw_exchange` (test/setup_tests.jl) is the same idea, and the model for this one:
# reading starts before the first write, so a reset that follows the server's bytes cannot discard
# them. This one adds a half-close: after the last part the client shuts its write side, so a
# server waiting for more of a request, or for the next one, reads end-of-stream at once instead of
# waiting for its own timeout. A setup module cannot use another's helpers, hence the copy.

using Sockets

"""
    h1_exchange(port, parts; gap = 0.0, halfclose = true, limit = 15.0) -> String

Write `parts` (strings or byte vectors) to a fresh connection, `gap` seconds apart, half-close it
when `halfclose`, and return every byte the server sent until it closed the connection. A failed
read (a reset) returns what arrived first followed by `"(read failed)"`, and no close within
`limit` seconds returns `"(no close within …)"` alone.
"""
function h1_exchange(port::Integer, parts; gap::Real = 0.0, halfclose::Bool = true, limit::Real = 15.0)::String
    sock = Sockets.connect(Sockets.localhost, port)
    try
        seen = IOBuffer()
        reader = @async try
            while true
                chunk = readavailable(sock)
                isempty(chunk) && break
                write(seen, chunk)
            end
            String(take!(seen))
        catch
            String(take!(seen)) * "(read failed)"
        end
        yield()
        for (i, part) in enumerate(parts)
            i > 1 && gap > 0 && sleep(gap)
            try
                write(sock, part)
                flush(sock)
            catch
                break
            end
        end
        if halfclose
            try
                closewrite(sock)
            catch
            end
        end
        timedwait(() -> istaskdone(reader), limit; pollint = 0.01) === :ok && return fetch(reader)
        close(sock)
        timedwait(() -> istaskdone(reader), 5.0; pollint = 0.05)
        return "(no close within $(limit)s)"
    finally
        close(sock)
    end
end

"The status codes of every response in `transcript`, interim ones included, in order."
function h1_statuses(transcript::AbstractString)::Vector{Int}
    return [parse(Int, m.captures[1]) for m in eachmatch(r"HTTP/1\.[01] (\d{3}) ", transcript)]
end
