# ── A body its handler reads: `path(…; stream_body = true)` (#1026) ─────────────────────────────
#
# On such a route the loop (`_h1_request!`) reads the head, finds the route, and starts the request
# with its body still on the connection. What asks for the body first reads it here, on the request's
# own task (`:default`): `multipart(req)`, and through it `getfiles`, `getpost`, `Files{…}` and
# `MultipartForm{T}`. The socket is read and the files are written off the interactive thread, while the
# connection's task waits for the request, so exactly one task uses the connection at a time.
#
# - **One reader.** `StreamedBody.lock` is held for the whole read, and the request's end takes it
#   (`_stream_seal!`), so a task the handler spawned cannot read bytes the loop is about to discard.
# - **Every way out goes through `_h1_handle`**: it seals the body before the response is written, and
#   removes the files after it. A read that fails removes them itself, before anyone answers.
# - **What is left unread is never a request.** The response then says `Connection: close`, and the
#   loop ends the connection with its lingering close.

using .Util: MultipartParser, next_event!, finish!, multipart_content, MP_PART_BEGIN, MP_CONTENT,
    MP_PART_END, MP_FINISHED, MultipartPartHead
using .Util.BodyParsers: SpoolFile, SpoolDir, MultipartFields, FormFile, _create_spool!, _spool_fault,
    _release_spool!, _spool_owned, _close_spool_dir!, _merge_fields, _throw_multipart_refusal, _part_text, _multipart_boundary,
    _body_view
using .Errors: BodyReadError, SpoolFault
using .Types: StreamedBody

# ── The bytes ───────────────────────────────────────────────────────────────────────────────────

# Before the first read: the clock of `read_timeout`, and the `100 Continue` the client may be waiting
# for. Both only here, so a client refused by a guard is never told to send its body, and the time a
# guard takes is not counted as the client's.
function _stream_begin!(b::StreamedBody, c::H1Conn)::Nothing
    b.read_ns > 0 && _H1_TCP.set_read_deadline!(c.tcp, _h1_deadline_after(b.read_ns))
    # After arming the deadline: `_stream_seal!` writes `sealed` and then a deadline of its own, so one
    # of the two always stops this read.
    _stream_check(b)
    if !b.begun
        b.begun = true
        b.chunked || resize!(b.out, Int(min(b.left, Int64(Constants.STREAM_READ_BYTES))))
        b.expect && _h1_write_interim!(c, _H1_CONTINUE)
    end
    return nothing
end

_stream_check(b::StreamedBody)::Nothing =
    (@atomic b.sealed) ? throw(BodyReadError(:body_incomplete)) : nothing

"""
    _stream_next!(b, c, req) -> (bytes, lo, hi)

The next piece of the body, `bytes[lo:hi]`, valid until the next call; `hi < lo` once the body has
ended. It never takes a byte past the body from the connection's buffer. Throws `BodyReadError`, or
what the socket threw (`_stream_failure`).
"""
function _stream_next!(b::StreamedBody, c::H1Conn, req::Request)::Tuple{Vector{UInt8}, Int, Int}
    b.ended && return b.out, 1, 0
    _stream_check(b)
    return b.chunked ? _stream_next_chunked!(b, c, req) : _stream_next_length!(b, c)
end

function _stream_next_length!(b::StreamedBody, c::H1Conn)::Tuple{Vector{UInt8}, Int, Int}
    have = c.hi - c.lo + 1
    if have > 0
        lo = c.lo
        n = Int(min(Int64(have), b.left))
        c.lo += n
        bytes = c.buf
    else
        lo = 1
        want = Int(min(Int64(length(b.out)), b.left))
        n = readbytes!(c.tcp, view(b.out, 1:want), want; all = false)
        n == 0 && (c.quiet_close = true; throw(BodyReadError(:body_incomplete)))
        bytes = b.out
    end
    b.left -= n
    b.ended = b.left == 0
    return bytes, lo, lo + n - 1
end

function _stream_next_chunked!(b::StreamedBody, c::H1Conn, req::Request)::Tuple{Vector{UInt8}, Int, Int}
    out = b.out
    empty!(out)
    while true
        if chunked_done(c.decoder)
            req.trailers = _h1_take_trailers!(c)
            b.ended = true
            return out, 1, 0
        end
        if c.lo <= c.hi
            r = decode_chunked!(c.decoder, c.buf, c.lo, c.hi, out, b.limits)
            r isa HTTP1Refused && throw(BodyReadError(:body_incomplete))
            c.lo += r
            b.total += length(out)
            b.limit > 0 && b.total > b.limit && throw(BodyReadError(:body_too_large))
            isempty(out) || return out, 1, length(out)
        else
            _h1_fill!(c, length(c.buf)) == 0 && throw(BodyReadError(:body_incomplete))
        end
    end
end

# What a failed read is to the handler. The socket's own exceptions say the client left or was too
# slow; the file system's never reach here as such (`SpoolFault`).
function _stream_failure(@nospecialize(e))::Exception
    _h1_timed_out(e) && return BodyReadError(:body_timeout)
    _h1_peer_gone(e) && return BodyReadError(:body_incomplete)
    return e
end

# ── The parts ───────────────────────────────────────────────────────────────────────────────────

# What `multipart(req)` returns, being built. `held` counts what the request holds in memory against
# `STREAM_REQUEST_MEMORY_BYTES`: the current part's `data` and every finished part's, with their names.
mutable struct PartSink
    const files :: Dict{String, Vector{FormFile}}
    const texts :: Dict{String, Vector{String}}
    held        :: Int
    data        :: Vector{UInt8}
    is_file     :: Bool
    io          :: Union{Nothing, Base.Filesystem.File}   # the current part's file, once it has one
    spool       :: Union{Nothing, SpoolFile}
    size        :: Int64
end
PartSink() = PartSink(Dict{String, Vector{FormFile}}(), Dict{String, Vector{String}}(), 0, UInt8[], false,
                      nothing, nothing, zero(Int64))

function _sink_hold!(s::PartSink, n::Int)::Nothing
    s.held + n > Constants.STREAM_REQUEST_MEMORY_BYTES && throw(BodyReadError(:body_too_large))
    s.held += n
    return nothing
end

function _sink_begin!(s::PartSink, head::MultipartPartHead)::Nothing
    _sink_hold!(s, Constants.STREAM_PART_OVERHEAD_BYTES + sizeof(head.name) + sizeof(head.filename) +
                   sizeof(head.content_type))
    s.data = UInt8[]
    s.size = 0
    # A part with an empty filename is a text field, as in `multipart`.
    s.is_file = head.has_filename && !isempty(head.filename)
    return nothing
end

function _sink_content!(s::PartSink, b::StreamedBody, bytes::AbstractVector{UInt8})::Nothing
    n = length(bytes)
    if s.is_file && s.io === nothing &&
       (length(s.data) + n > Constants.STREAM_PART_MEMORY_BYTES ||
        s.held + n > Constants.STREAM_FILE_MEMORY_BYTES)
        io, spool = _create_spool!(b.dir::SpoolDir)
        s.io, s.spool = io, spool
        push!(b.spools, spool)
        _spool_write!(io, s.data)
        s.held -= length(s.data)
        s.data = UInt8[]
    end
    io = s.io
    if io === nothing
        _sink_hold!(s, n)
        append!(s.data, bytes)
    else
        _spool_write!(io, bytes)
    end
    s.size += n
    return nothing
end

function _spool_write!(io::Base.Filesystem.File, bytes::AbstractVector{UInt8})::Nothing
    isempty(bytes) && return nothing
    try
        GC.@preserve bytes unsafe_write(io, pointer(bytes), UInt(length(bytes)))
    catch e
        e isa Base.IOError || rethrow()
        throw(_spool_fault(e))
    end
    return nothing
end

# Closes the file and returns its size. An error here is the disk's, never the client's.
function _spool_close!(io::Base.Filesystem.File)::Int64
    try
        return filesize(io)
    catch e
        e isa Base.IOError || rethrow()
        throw(_spool_fault(e))
    finally
        try
            close(io)
        catch e
            e isa Base.IOError || rethrow()
            throw(_spool_fault(e))
        end
    end
end

function _sink_end!(s::PartSink, head::MultipartPartHead)::Nothing
    data = s.data
    s.data = UInt8[]
    if !s.is_file
        push!(get!(() -> String[], s.texts, head.name), _part_text(data, head.utf8))
        return nothing
    end
    io, spool = s.io, s.spool
    file = if io === nothing || spool === nothing
        FormFile(head.name, head.filename, head.content_type, data)
    else
        # A write that a full disk cut short reports no error.
        s.io = nothing
        s.spool = nothing
        written = _spool_close!(io)
        written == s.size || throw(SpoolFault("an uploaded file was not written whole to the spool directory"))
        spool.size = s.size
        FormFile(head.name, head.filename, head.content_type, data, spool)
    end
    push!(get!(() -> FormFile[], s.files, head.name), file)
    return nothing
end

# The whole body into fields. Nothing of it is returned before the body has ended: a part is reported
# before the bytes that may make the body malformed.
function _read_fields!(b::StreamedBody, c::H1Conn, req::Request, boundary::String)::MultipartFields
    parser = MultipartParser(boundary, Constants.field_cap(req))
    sink = PartSink()
    received = false
    finished = false
    try
        _stream_begin!(b, c)
        while true
            bytes, lo, hi = _stream_next!(b, c, req)
            hi < lo && break
            received = true
            # The closing delimiter is not the body's end: an epilogue may follow, and it is read, under
            # the same cap, so the next request starts where this one ends.
            while !finished
                event = next_event!(parser, bytes, lo, hi)
                lo = event.next
                if event.kind == MP_CONTENT
                    _sink_content!(sink, b, multipart_content(parser, bytes, event))
                elseif event.kind == MP_PART_BEGIN
                    _sink_begin!(sink, parser.part)
                elseif event.kind == MP_PART_END
                    _sink_end!(sink, parser.part)
                elseif event.kind == MP_FINISHED
                    finished = true
                else
                    break
                end
            end
        end
        # An empty body has no fields, as in `multipart`.
        received || return MultipartFields()
        finished || finish!(parser)
    finally
        io = sink.io
        io === nothing || close(io)
    end
    return _merge_fields(sink.files, sink.texts)
end

function Constants.streamed_multipart(req::Request)::MultipartFields
    st = _state(req)
    b = st.stream::StreamedBody
    boundary = _multipart_boundary(Messages.header(req, "Content-Type", ""))
    # Not multipart: no fields, as in `multipart`, and nothing is read.
    boundary === nothing && return MultipartFields()
    lock(b.lock)
    try
        cached = st.multipart
        cached === nothing || return _copy_fields(cached)
        failure = b.failure
        if failure === nothing
            (b.taken || b.begun) && throw(ArgumentError(_STREAM_TAKEN))
            fields, failure = _try_read_fields!(b, b.conn::H1Conn, req, boundary)
            if failure === nothing
                st.multipart = fields
                return _copy_fields(fields)
            end
            b.failure = failure
            _stream_release!(b)
        end
        throw(failure)
    finally
        unlock(b.lock)
        # The server gave up on this request while the lock was held (`_stream_abandon!`). Not `sealed`:
        # that is every request whose response is being written, maybe from these files.
        (@atomic b.abandoned) && _stream_release!(b)
    end
end

const _STREAM_TAKEN = "the body of this request has already been read: a Nitro.MultipartReader and " *
                      "`multipart(req)` (or `getfiles`, `getpost`, `Files{…}`, `MultipartForm{T}`) cannot both read it"

# In process the bytes stay, but the rule is the same, so a test finds the mistake a server would.
function Constants.claim_streamed_fields!(req::Request)::Nothing
    b = _state(req).stream::StreamedBody
    lock(b.lock)
    try
        b.taken && throw(ArgumentError(_STREAM_TAKEN))
        b.begun = true
    finally
        unlock(b.lock)
    end
    return nothing
end

# The failure is returned, not thrown from the `catch`, so the socket's own exception is not left on
# the task's exception stack.
function _try_read_fields!(b::StreamedBody, c::H1Conn, req::Request,
                           boundary::String)::Tuple{MultipartFields, Union{Nothing, Exception}}
    try
        return _read_fields!(b, c, req, boundary), nothing
    catch e
        if e isa InterruptException
            _stream_release!(b)
            rethrow()
        end
        return MultipartFields(), _refusal_of(_stream_failure(e), Constants.field_cap(req))
    end
end

# The parser's refusals as the `ValidationError`s `multipart` answers.
function _refusal_of(@nospecialize(e::Exception), cap::Int64)::Exception
    try
        _throw_multipart_refusal(e, cap)
    catch refusal
        return refusal
    end
    return e
end

# The caller's own containers, as `multipart` gives on any other route; the files are shared.
function _copy_fields(fields::MultipartFields)::MultipartFields
    copied = MultipartFields()
    for (name, value) in fields
        # One store per type: through a common variable the call is dynamic under `juliac --trim`.
        if value isa Vector{FormFile}
            copied[name] = copy(value)
        elseif value isa Vector{String}
            copied[name] = copy(value)
        elseif value isa FormFile
            copied[name] = value
        else
            copied[name] = value
        end
    end
    return copied
end

# ── The request's end ───────────────────────────────────────────────────────────────────────────

# No more reads. Returns whether the body was read to its end, so the connection can carry another
# request. A reader still at work, a task the handler left behind, is stopped: its next read finds
# `sealed`, and one that is waiting for bytes finds its deadline passed.
function _stream_seal!(b::StreamedBody)::Bool
    @atomic b.sealed = true
    if !trylock(b.lock)
        try
            _H1_TCP.set_read_deadline!((b.conn::H1Conn).tcp, Int64(1))
        catch err
            err isa InterruptException && rethrow()   # a closed socket fails the read by itself
        end
        lock(b.lock)
        # The lock's holder may only have been copying fields already read. The connection then goes on
        # to its next request, which must not inherit that deadline.
        if b.ended
            try
                _H1_TCP.set_read_deadline!((b.conn::H1Conn).tcp, Int64(0))
            catch err
                err isa InterruptException && rethrow()
            end
        end
    end
    ended = b.ended
    unlock(b.lock)
    return ended
end

# Whether the request still owns files on disk.
_stream_owns_files(b::StreamedBody)::Bool = any(_spool_owned, b.spools)

# Remove the files no `mv` took. Each is claimed by a compare-and-swap, so calling it twice, or from
# two tasks, removes each once.
function _stream_release!(b::StreamedBody)::Nothing
    for spool in b.spools
        _release_spool!(spool) ||
            @warn "Nitro: a spool file could not be removed; the server removes its spool directory when it stops" maxlog = 1
    end
    return nothing
end

# A forced close, which does not wait for the handler (`AppContext._force_close`): the files go now. If
# the body is being read, its reader removes them: the socket is closed, so it ends at once.
function _stream_abandon!(b::StreamedBody)::Nothing
    @atomic b.abandoned = true
    @atomic b.sealed = true
    if trylock(b.lock)
        try
            _stream_release!(b)
        finally
            unlock(b.lock)
        end
    end
    return nothing
end

# ── In-process requests ─────────────────────────────────────────────────────────────────────────

# `internalrequest`: the body is in memory already, and the route's refusals are the same as a served
# request's, found with the same lookup.
function _mark_streamed!(ctx::App, req::Request)::Nothing
    st = _state(req)
    (st.stream === nothing && Types._holds_body(req)) || return nothing
    prefix = ctx.service.prefix[]
    leaf = _h1_route_leaf(ctx.service.router, prefix === nothing ? "" : prefix, req.method, req.target)
    leaf !== nothing && leaf.stream_body || return nothing
    st.stream = StreamedBody(nothing, nothing, HTTP1Limits(), false, zero(Int64), zero(Int64), zero(Int64), false)
    return nothing
end
