# ── A streamed body read part by part (#1026) ───────────────────────────────────────────────────
#
# `Nitro.MultipartReader(req)`, Go's `multipart.Reader`: the handler takes each part as an `IO` and
# writes it where it wants, so nothing goes to the spool directory. The bytes come from the same
# `_stream_next!` as `multipart(req)`'s, under the same lock, cap and deadline, and what a read
# leaves behind is the same: a body not read to its end closes the connection.

"""
    Nitro.MultipartReader(req)

Read a `multipart/form-data` body part by part, on a route with `path(…; stream_body = true)` (#1026).
For a handler that hashes, decompresses or stores an upload as it arrives, and wants no file in the
spool directory:

```julia
function store(req)
    digest = ""
    for part in Nitro.MultipartReader(req)
        part.filename === nothing && continue      # a text field
        open(joinpath(INCOMING, "upload.part"), "w") do io
            write(io, part)                        # in pieces, never the whole file in memory
        end
    end
    # Only now is the body known to be complete.
    mv(joinpath(INCOMING, "upload.part"), joinpath(INCOMING, "upload.bin"); force = true)
    return Res.json(Dict("stored" => true))
end
```

Each part has `name`, `filename` (`nothing` for a text field) and `content_type`, as the client sent
them, and is an `IO` to read from: `read(part)`, `read(part, n)`, `readbytes!`, `eof`, `write(io, part)`,
or anything that takes an `IO`.

- **Everything is provisional until the loop ends.** A part is handed over before the bytes that may
  make the body malformed, too large or cut short. The loop ends normally only when the whole body
  arrived and is well formed; otherwise it throws, and what you stored has to go.
- **Going on to the next part discards the rest of the current one.** A part kept from an earlier turn
  throws when it is read. So `collect` is of no use here.
- **`read(part)` holds the whole part in memory**, up to the route's `max_body_bytes`. Read a text field
  with a bound: `read(part, 10_000)`.
- **The body can be read once.** `multipart(req)`, `getfiles`, `getpost`, `Files{…}` and `MultipartForm{T}`
  throw after a reader was made, and a reader cannot be made after them.
- `max_fields`, the caps on a part's headers and `max_body_bytes` apply. `read_timeout` covers the whole
  body, the time the handler takes between reads included.
- Leaving the loop early is allowed: the connection then closes.

A request whose `Content-Type` is not `multipart/form-data` has no parts. On a route without
`stream_body = true` this throws an `ArgumentError`: its body is in memory already, and `multipart(req)`
reads it. Not exported. One task at a time may use it.
"""
mutable struct MultipartReader
    const req    :: Request
    const body   :: StreamedBody
    const parser :: MultipartParser
    # The body's bytes the parser has not read yet, `bytes[lo:hi]`.
    bytes        :: Vector{UInt8}
    lo           :: Int
    hi           :: Int
    # The current part's content not taken yet, `data[at:to]`: in `bytes`, or in the parser's own buffer.
    data         :: Vector{UInt8}
    at           :: Int
    to           :: Int
    number       :: Int      # the current part's
    in_part      :: Bool     # more of the current part's content may follow
    received     :: Bool
    finished     :: Bool     # the closing delimiter was read
    done         :: Bool     # the body was, and it is well formed

    function MultipartReader(req::Request)
        b = _state(req).stream
        boundary = _multipart_boundary(Messages.header(req, "Content-Type", ""))
        if b === nothing
            Types._holds_body(req) && throw(ArgumentError(
                "Nitro.MultipartReader(req) needs a route with `stream_body = true`; use `multipart(req)` on this one"))
            # A request with no body has no streamed one, whatever its route: no parts, not an error.
            b = StreamedBody(nothing, nothing, HTTP1Limits(), false, zero(Int64), zero(Int64), zero(Int64), false)
            boundary = nothing
        end
        parser = MultipartParser(something(boundary, "none"), Constants.field_cap(req))
        lock(b.lock)
        try
            (b.taken || b.begun) && throw(ArgumentError(_STREAM_TAKEN))
            b.taken = true
        finally
            unlock(b.lock)
        end
        return new(req, b, parser, UInt8[], 1, 0, UInt8[], 1, 0, 0, false, false, false, boundary === nothing)
    end
end

Base.show(io::IO, r::MultipartReader) = print(io, "Nitro.MultipartReader(", r.done ? "read" : "part $(r.number)", ")")

"""
One part of a `Nitro.MultipartReader`: `name`, `filename`, `content_type`, and an `IO` to read its
content from.
"""
struct MultipartPartStream <: IO
    reader       :: MultipartReader
    number       :: Int
    name         :: String
    filename     :: Union{Nothing, String}
    content_type :: String
end

# Neither the content nor the client's own names.
Base.show(io::IO, p::MultipartPartStream) = print(io, "Nitro.MultipartReader part ", p.number)

Base.IteratorSize(::Type{MultipartReader}) = Base.SizeUnknown()
Base.eltype(::Type{MultipartReader}) = MultipartPartStream

function Base.iterate(r::MultipartReader, ::Nothing = nothing)
    part = _reader_step!(r, true)
    return part === nothing ? nothing : (part, nothing)
end

# One step under the body's lock, so the request's end cannot come between: to the next part's head
# (`next`), or to the next piece of the current part. A failure is kept, and thrown by every later call.
function _reader_step!(r::MultipartReader, next::Bool)::Union{Nothing, MultipartPartStream}
    b = r.body
    lock(b.lock)
    try
        failure = b.failure
        if failure === nothing
            part, failure = _try_reader_step!(r, next)
            failure === nothing && return part
            b.failure = failure
            r.in_part = false
            r.at, r.to = 1, 0
        end
        throw(failure)
    finally
        unlock(b.lock)
    end
end

function _try_reader_step!(r::MultipartReader,
                           next::Bool)::Tuple{Union{Nothing, MultipartPartStream}, Union{Nothing, Exception}}
    try
        _stream_check(r.body)              # nothing more once the response was chosen
        return (next ? _reader_next_part!(r) : _reader_fill!(r)), nothing
    catch e
        e isa InterruptException && rethrow()
        return nothing, _refusal_of(_stream_failure(e), Constants.field_cap(r.req))
    end
end

# More bytes of the body into `bytes`; `false` once it has ended.
function _reader_receive!(r::MultipartReader)::Bool
    b = r.body
    c = b.conn
    if c === nothing                       # in process: the whole body is one piece
        b.begun && return false
        b.begun = true
        b.ended = true
        r.bytes = Vector{UInt8}(_body_view(r.req.body))
        r.lo, r.hi = 1, length(r.bytes)
    else
        conn = c::H1Conn
        b.begun || _stream_begin!(b, conn)
        r.bytes, r.lo, r.hi = _stream_next!(b, conn, r.req)
        # The connection's own buffer carries the next request later, and a part may outlive this one.
        if r.bytes === conn.buf
            r.bytes = r.bytes[r.lo:r.hi]
            r.lo, r.hi = 1, length(r.bytes)
        end
    end
    r.hi < r.lo && return false
    r.received = true
    return true
end

function _reader_next_part!(r::MultipartReader)::Union{Nothing, MultipartPartStream}
    r.at, r.to = 1, 0
    r.in_part = false
    r.done && return nothing
    while true
        if r.finished || r.lo > r.hi
            if !_reader_receive!(r)
                # An empty body has no parts, as in `multipart`.
                r.finished || !r.received || finish!(r.parser)
                r.done = true
                return nothing
            end
            r.finished && continue         # the epilogue
        end
        event = next_event!(r.parser, r.bytes, r.lo, r.hi)
        r.lo = event.next
        if event.kind == MP_PART_BEGIN
            head = r.parser.part
            r.number += 1
            r.in_part = true
            # An empty filename is a text field, as in `multipart`.
            filename = head.has_filename && !isempty(head.filename) ? head.filename : nothing
            return MultipartPartStream(r, r.number, head.name, filename, head.content_type)
        elseif event.kind == MP_FINISHED
            r.finished = true
        end                                # what is left of the part before: discarded
    end
end

function _reader_fill!(r::MultipartReader)::Nothing
    while r.in_part && r.at > r.to
        if r.lo > r.hi && !_reader_receive!(r)
            finish!(r.parser)              # the body ended inside a part: this throws
            r.in_part = false
            return nothing
        end
        event = next_event!(r.parser, r.bytes, r.lo, r.hi)
        r.lo = event.next
        if event.kind == MP_CONTENT
            r.data = event.held ? r.parser.line : r.bytes
            r.at, r.to = event.lo, event.hi
        elseif event.kind == MP_PART_END
            r.in_part = false
        end
    end
    return nothing
end

# ── The part as an `IO` ─────────────────────────────────────────────────────────────────────────

_part_current(p::MultipartPartStream)::MultipartReader = p.number == p.reader.number && !p.reader.done ? p.reader :
    throw(ArgumentError("this part can no longer be read: its Nitro.MultipartReader has gone on"))

function Base.eof(p::MultipartPartStream)::Bool
    r = _part_current(p)
    r.at > r.to || return false
    # Also when nothing is left, so a failed reader throws again instead of looking finished.
    (r.in_part || r.body.failure !== nothing) && _reader_step!(r, false)
    return r.at > r.to
end

Base.isopen(p::MultipartPartStream)::Bool = p.number == p.reader.number && !p.reader.done
Base.isreadable(p::MultipartPartStream)::Bool = isopen(p)
Base.iswritable(::MultipartPartStream)::Bool = false
Base.close(::MultipartPartStream)::Nothing = nothing     # the reader's next turn discards the rest
Base.bytesavailable(p::MultipartPartStream)::Int = isopen(p) ? p.reader.to - p.reader.at + 1 : 0

function Base.unsafe_read(p::MultipartPartStream, to::Ptr{UInt8}, n::UInt)::Nothing
    got = _part_read!(p, to, Int(n), true)
    got == n || throw(EOFError())
    return nothing
end

function Base.read(p::MultipartPartStream, ::Type{UInt8})::UInt8
    eof(p) && throw(EOFError())
    r = p.reader
    byte = r.data[r.at]
    r.at += 1
    return byte
end

function _part_read!(p::MultipartPartStream, to::Ptr{UInt8}, n::Int, all::Bool)::Int
    got = 0
    while got < n && !eof(p)
        r = p.reader
        take = min(n - got, r.to - r.at + 1)
        data = r.data
        GC.@preserve data unsafe_copyto!(to + got, pointer(data, r.at), take)
        r.at += take
        got += take
        all || break
    end
    return got
end

function Base.readbytes!(p::MultipartPartStream, buf::Vector{UInt8}, nb = length(buf); all::Bool = true)::Int
    want = Int(nb)
    got = 0
    # Grown as bytes arrive: `read(part)` asks for `typemax(Int)`.
    while got < want && !eof(p)
        room = min(want - got, max(length(buf) - got, bytesavailable(p)))
        got + room > length(buf) && resize!(buf, got + room)
        got += GC.@preserve buf _part_read!(p, pointer(buf, got + 1), room, false)
        all || break
    end
    return got
end

function Base.read(p::MultipartPartStream)::Vector{UInt8}
    out = UInt8[]
    while !eof(p)
        append!(out, readavailable(p))
    end
    return out
end

function Base.readavailable(p::MultipartPartStream)::Vector{UInt8}
    eof(p) && return UInt8[]
    r = p.reader
    piece = r.data[r.at:r.to]
    r.at = r.to + 1
    return piece
end

function Base.write(io::IO, p::MultipartPartStream)::Int
    written = 0
    while !eof(p)
        r = p.reader
        piece = view(r.data, r.at:r.to)
        r.at = r.to + 1
        written += write(io, piece)
    end
    return written
end
