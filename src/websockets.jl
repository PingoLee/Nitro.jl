"""
    Nitro.WebSockets

Nitro's own WebSocket: the server half of RFC 6455 over a Reseau socket. A handler of a
`method = "WEBSOCKET"` route takes a [`WebSocket`](@ref) and talks to the client with
[`send`](@ref), [`receive`](@ref), [`ping`](@ref), [`pong`](@ref), `close` and iteration.

The handshake answer is written by Nitro (`_upgrade_websocket!`, `src/core/transport.jl`); this
module owns what follows it: the frame codec (masking, fragmentation, control frames, the close
handshake, UTF-8 validation of text, the frame and message caps), the read task with its
optional idle deadline, and the message API.

Ported from HTTP.jl 2.16's `src/http_websocket_codec.jl` and `src/http_websockets.jl` (MIT, notice
in LICENSE.md), server half only. Not ported: permessage-deflate (Nitro never negotiates it, so
RSV1 is always a protocol error here) and the client (`open`, `listen!`, `serve!`, client masking).
HTTP.jl's codec stays the oracle: `test/websocket_codec_tests.jl` feeds both the same frames.

Departures from HTTP.jl, all internal: the read task runs on `:default` and is not sticky (HTTP.jl
pins it with `@async`; Nitro never starts a sticky task on a request's behalf, see
.github/instructions/concurrency.instructions.md §3), the transport is always a plain
`Reseau.TCP.Conn` (Nitro serves no TLS), and the state flags are atomics. One is visible to
clients (#1042): a fragmented message is capped by its total size (`DEFAULT_MAX_MESSAGE_SIZE`), not,
as in HTTP.jl, by its number of fragments (1024), which refuses a small message sent in many small
fragments.
"""
module WebSockets

using Reseau
using ..Messages: _linger_drain!, _LINGER_NONE, H1_LINGER_NS
using SHA: sha1
using Base64: base64encode, base64decode

export WebSocket, WebSocketError, CloseFrameBody
public send, receive, ping, pong, isclosed, isok

const _TCP = Reseau.TCP

# ── Limits ──────────────────────────────────────────────────────────────────────────────────────

# A frame over the frame cap (HTTP.jl 2.16's default) closes with 1009 "frame too large". A message
# whose assembled bytes would pass the message cap closes with 1009 "message too large", checked
# before each fragment is appended, so the assembly buffer never passes it (#1042). HTTP.jl caps the
# number of fragments instead (1024), which lets a fragmented message grow to 1024 frames' worth
# while refusing a small message in many small fragments.
const DEFAULT_MAX_FRAME_SIZE = 16 * 1024 * 1024
const DEFAULT_MAX_MESSAGE_SIZE = 16 * 1024 * 1024
const DEFAULT_READ_BUFFER_BYTES = 16 * 1024

const WS_MAX_PAYLOAD_LENGTH = UInt64(typemax(Int))
const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

# Pre-size a frame's payload buffer to its declared length only below this; past it, grow with the
# arriving bytes, so a forged 8-byte length cannot allocate unbounded memory up front.
const _WS_PAYLOAD_PREALLOC_CAP = 4 * 1024 * 1024

# Opcodes (RFC 6455 §5.2). HTTP.jl names them through EnumX, which Nitro does not depend on.
const OP_CONTINUATION = 0x00
const OP_TEXT = 0x01
const OP_BINARY = 0x02
const OP_CLOSE = 0x08
const OP_PING = 0x09
const OP_PONG = 0x0a

@inline _is_data_frame(opcode::UInt8)::Bool = opcode <= 0x07
@inline _is_control_frame(opcode::UInt8)::Bool = opcode >= 0x08

# ── Errors ──────────────────────────────────────────────────────────────────────────────────────

"""
    CloseFrameBody(code, reason = "")

A close frame's status code and its UTF-8 reason.
"""
struct CloseFrameBody
    code::Int
    reason::String
end
CloseFrameBody(code::Integer) = CloseFrameBody(Int(code), "")

"""
    WebSocketError

Thrown when a [`WebSocket`](@ref) is closed or the peer breaks the protocol. `err.message` is the
[`CloseFrameBody`](@ref); codes 1000, 1001 and 1005 are a normal close ([`isok`](@ref)).
"""
struct WebSocketError <: Exception
    message::CloseFrameBody
end

"""
    isok(err) -> Bool

Whether `err` is a [`WebSocketError`](@ref) for a normal close (1000, 1001 or 1005).
"""
isok(err::WebSocketError)::Bool = err.message.code in (1000, 1001, 1005)
isok(@nospecialize(_))::Bool = false

function Base.showerror(io::IO, err::WebSocketError)
    print(io, "websocket closed with status ", err.message.code)
    isempty(err.message.reason) || print(io, ": ", err.message.reason)
    return nothing
end

# The codec's two failures. The read task maps them to close codes (`_close_body_for`).
struct WebSocketProtocolError <: Exception
    message::String
end
struct WebSocketInvalidPayloadError <: Exception
    message::String
end
Base.showerror(io::IO, err::WebSocketProtocolError) = print(io, err.message)
Base.showerror(io::IO, err::WebSocketInvalidPayloadError) = print(io, err.message)

@noinline _ws_throw_protocol_error(message::String) = throw(WebSocketProtocolError(message))
@noinline _ws_throw_invalid_payload(message::String) = throw(WebSocketInvalidPayloadError(message))

# ── Frames and masking ──────────────────────────────────────────────────────────────────────────

# One decoded frame. A server never sends a masked frame, and the decoder unmasks what it reads, so
# the mask is not kept.
struct WsFrame
    fin::Bool
    rsv::NTuple{3, Bool}
    opcode::UInt8
    payload_length::UInt64
    payload::Vector{UInt8}
end

# XOR `n` bytes of `src` (from `src_from`) with the rotating key into `dst` (from `dst_from`), where
# `key_phase` payload bytes came before this chunk (a frame arrives split across reads). In place
# when `dst === src`. Eight bytes per step with the key broadcast into a `UInt64`, as HTTP.jl does.
function _ws_mask_into!(dst::Vector{UInt8}, dst_from::Int, src::Vector{UInt8}, src_from::Int,
                        n::Int, key::NTuple{4, UInt8}, key_phase::Int)::Nothing
    n <= 0 && return nothing
    phase = key_phase % 4
    k = (key[mod1(phase + 1, 4)], key[mod1(phase + 2, 4)], key[mod1(phase + 3, 4)], key[mod1(phase + 4, 4)])
    i = 0
    if n >= 8
        k32 = UInt32(k[1]) | (UInt32(k[2]) << 8) | (UInt32(k[3]) << 16) | (UInt32(k[4]) << 24)
        k64 = UInt64(k32) | (UInt64(k32) << 32)
        GC.@preserve dst src begin
            pd = pointer(dst, dst_from)
            ps = pointer(src, src_from)
            while i + 8 <= n
                v = unsafe_load(Ptr{UInt64}(ps + i))
                unsafe_store!(Ptr{UInt64}(pd + i), xor(v, k64))
                i += 8
            end
        end
    end
    @inbounds while i < n
        dst[dst_from + i] = xor(src[src_from + i], k[(i % 4) + 1])
        i += 1
    end
    return nothing
end

# Encode a server frame (never masked) onto `out`, header and payload in place.
function _ws_append_frame!(out::Vector{UInt8}, opcode::UInt8, payload::AbstractVector{UInt8}, fin::Bool)::Nothing
    len = UInt64(length(payload))
    header_size = len >= 65536 ? 10 : len >= 126 ? 4 : 2
    old = length(out)
    resize!(out, old + header_size + Int(len))
    pos = old + 1
    b1 = opcode & 0x0f
    fin && (b1 |= 0x80)
    @inbounds out[pos] = b1
    pos += 1
    if len < 126
        @inbounds out[pos] = UInt8(len)
        pos += 1
    elseif len <= 0xffff
        @inbounds out[pos] = UInt8(126)
        @inbounds out[pos + 1] = UInt8((len >> 8) & 0xff)
        @inbounds out[pos + 2] = UInt8(len & 0xff)
        pos += 3
    else
        @inbounds out[pos] = UInt8(127)
        pos += 1
        for i in 7:-1:0
            @inbounds out[pos] = UInt8((len >> (8 * i)) & 0xff)
            pos += 1
        end
    end
    len > 0 && copyto!(out, pos, payload, firstindex(payload), Int(len))
    return nothing
end

# ── Close payloads ──────────────────────────────────────────────────────────────────────────────

function _ws_is_valid_close_status(code::UInt16)::Bool
    code < 1000 && return false
    code in (0x03ec, 0x03ed, 0x03ee) && return false        # 1004, 1005, 1006
    code <= 1011 && return true
    return 3000 <= code <= 4999
end

function _valid_close_status(code::Int)::Bool
    (code < 0 || code > typemax(UInt16)) && return false
    return _ws_is_valid_close_status(UInt16(code))
end

function _ws_validate_close_payload(payload::Vector{UInt8})::Nothing
    len = length(payload)
    len == 0 && return nothing
    len == 1 && _ws_throw_protocol_error("close payload length must be 0 or >= 2")
    code = (UInt16(payload[1]) << 8) | UInt16(payload[2])
    _ws_is_valid_close_status(code) || _ws_throw_protocol_error("invalid websocket close status")
    if len > 2
        isvalid(String, view(payload, 3:len)) || _ws_throw_invalid_payload("invalid websocket close reason")
    end
    return nothing
end

function _ws_decode_close_payload(payload::Vector{UInt8})::Tuple{UInt16, Vector{UInt8}}
    length(payload) < 2 && return UInt16(0), UInt8[]
    code = (UInt16(payload[1]) << 8) | UInt16(payload[2])
    reason = length(payload) > 2 ? payload[3:end] : UInt8[]
    return code, reason
end

function _ws_encode_close_payload(code::UInt16, reason::AbstractVector{UInt8})::Vector{UInt8}
    buf = Vector{UInt8}(undef, 2 + length(reason))
    buf[1] = UInt8((code >> 8) & 0xff)
    buf[2] = UInt8(code & 0xff)
    isempty(reason) || copyto!(buf, 3, reason, firstindex(reason), length(reason))
    return buf
end

# ── The decoder (RFC 6455 §5.2), a resumable state machine ──────────────────────────────────────

const _ST_OPCODE = 0x00
const _ST_LENGTH = 0x01
const _ST_EXT_LENGTH = 0x02
const _ST_MASK = 0x03
const _ST_PAYLOAD = 0x04
const _ST_DONE = 0x05

mutable struct WsDecoder
    state::UInt8
    fin::Bool
    rsv::NTuple{3, Bool}
    opcode::UInt8
    masked::Bool
    masking_key::NTuple{4, UInt8}
    payload_length::UInt64
    extended_length_size::Int
    const length_cache::Vector{UInt8}
    const key_cache::Vector{UInt8}
    payload_buf::Vector{UInt8}
    payload_received::Int
    expecting_continuation::Bool
    fragment_opcode::UInt8
    const text_fragment_payload::Vector{UInt8}
    # Reused per `_ws_decode!` call: valid until the next call.
    const frames_scratch::Vector{WsFrame}
end

WsDecoder() = WsDecoder(_ST_OPCODE, false, (false, false, false), 0x00, false, (0x00, 0x00, 0x00, 0x00),
                        UInt64(0), 0, UInt8[], UInt8[], UInt8[], 0, false, 0x00, UInt8[], WsFrame[])

function _ws_decoder_reset!(dec::WsDecoder)::Nothing
    dec.state = _ST_OPCODE
    dec.fin = false
    dec.rsv = (false, false, false)
    dec.opcode = 0x00
    dec.masked = false
    dec.masking_key = (0x00, 0x00, 0x00, 0x00)
    dec.payload_length = UInt64(0)
    dec.extended_length_size = 0
    empty!(dec.length_cache)
    empty!(dec.key_cache)
    empty!(dec.payload_buf)
    dec.payload_received = 0
    return nothing
end

# The two refusals of a size, told apart by `_close_body_for` ("frame too large" before "message
# too large", since a frame over both caps is reported as the frame).
const _WS_FRAME_TOO_LARGE = "incoming websocket frame exceeds configured maximum"
const _WS_MESSAGE_TOO_LARGE = "incoming websocket message exceeds configured maximum"

# The header guard of the configured maxima (`_WsMaxLengthGuard` in HTTP.jl): each frame is held to
# the frame cap, and a data message's running total to the message cap (#1042; HTTP.jl holds both to
# one maximum), as soon as a frame's length is known, before any of its payload is buffered.
mutable struct _WsMaxLengthGuard
    const max_frame::UInt64
    const max_message::UInt64
    running_total::UInt64
end

function _guard!(g::_WsMaxLengthGuard, opcode::UInt8, fin::Bool, payload_length::UInt64)::Nothing
    payload_length > g.max_frame && _ws_throw_protocol_error(_WS_FRAME_TOO_LARGE)
    if _is_data_frame(opcode)
        running_total = opcode == OP_CONTINUATION ? g.running_total : UInt64(0)
        if running_total > g.max_message || payload_length > (g.max_message - running_total)
            _ws_throw_protocol_error(_WS_MESSAGE_TOO_LARGE)
        end
        g.running_total = fin ? UInt64(0) : running_total + payload_length
    end
    return nothing
end

# A text fragment joins the bytes kept for the message's UTF-8 check only within the message cap,
# checked before the append (#1042). The guard above refuses first in every case but one: it is
# rebuilt per read from the frames completed so far, so a frame whose header came in an earlier
# read is not yet counted when the next header is checked.
@inline function _ws_append_text!(dec::WsDecoder, max_message::UInt64)::Nothing
    UInt64(length(dec.text_fragment_payload)) + UInt64(length(dec.payload_buf)) > max_message &&
        _ws_throw_protocol_error(_WS_MESSAGE_TOO_LARGE)
    append!(dec.text_fragment_payload, dec.payload_buf)
    return nothing
end

# Decode `data[1:datalen]`, calling `sink(frame)` for each frame completed, and return the frames
# (the decoder's scratch vector). A server's decoder demands masked frames (RFC 6455 §5.1).
function _ws_decode!(sink::F, dec::WsDecoder, guard::_WsMaxLengthGuard, data::Vector{UInt8},
                     datalen::Int)::Vector{WsFrame} where {F}
    frames = dec.frames_scratch
    empty!(frames)
    pos = 1
    while pos <= datalen
        if dec.state == _ST_OPCODE
            b = data[pos]
            pos += 1
            dec.fin = (b & 0x80) != 0
            dec.rsv = ((b & 0x40) != 0, (b & 0x20) != 0, (b & 0x10) != 0)
            dec.opcode = b & 0x0f
            dec.opcode in (0x00, 0x01, 0x02, 0x08, 0x09, 0x0a) || _ws_throw_protocol_error("invalid websocket opcode")
            (dec.rsv[2] || dec.rsv[3]) && _ws_throw_protocol_error("unexpected websocket RSV bits without negotiated extensions")
            # RSV1 is permessage-deflate's bit, which Nitro never negotiates.
            dec.rsv[1] && _ws_throw_protocol_error("unexpected websocket RSV1 bit")
            is_control = _is_control_frame(dec.opcode)
            is_control && !dec.fin && _ws_throw_protocol_error("control frames must not be fragmented")
            if !is_control
                if dec.opcode == OP_CONTINUATION
                    (!dec.expecting_continuation || dec.fragment_opcode == 0x00) &&
                        _ws_throw_protocol_error("unexpected continuation frame")
                else
                    dec.expecting_continuation &&
                        _ws_throw_protocol_error("unexpected new data frame while fragmented message is open")
                    empty!(dec.text_fragment_payload)
                    dec.fragment_opcode = dec.fin ? 0x00 : dec.opcode
                end
                dec.expecting_continuation = !dec.fin
            end
            dec.state = _ST_LENGTH
        elseif dec.state == _ST_LENGTH
            b = data[pos]
            pos += 1
            dec.masked = (b & 0x80) != 0
            dec.masked || _ws_throw_protocol_error("client websocket frames must be masked")
            len7 = b & 0x7f
            _is_control_frame(dec.opcode) && len7 >= 126 && _ws_throw_protocol_error("control frame payload length must be <= 125")
            if len7 < 126
                dec.payload_length = UInt64(len7)
                dec.extended_length_size = 0
                _guard!(guard, dec.opcode, dec.fin, dec.payload_length)
                dec.state = _ST_MASK
            else
                dec.extended_length_size = len7 == 126 ? 2 : 8
                empty!(dec.length_cache)
                dec.state = _ST_EXT_LENGTH
            end
        elseif dec.state == _ST_EXT_LENGTH
            needed = dec.extended_length_size - length(dec.length_cache)
            available = min(needed, datalen - pos + 1)
            @inbounds for k in 0:(available - 1)
                push!(dec.length_cache, data[pos + k])
            end
            pos += available
            if length(dec.length_cache) == dec.extended_length_size
                if dec.extended_length_size == 2
                    v = (UInt64(dec.length_cache[1]) << 8) | UInt64(dec.length_cache[2])
                    v < 126 && _ws_throw_protocol_error("non-canonical 16-bit websocket payload length")
                    dec.payload_length = v
                else
                    v = UInt64(0)
                    for i in 1:8
                        v = (v << 8) | UInt64(dec.length_cache[i])
                    end
                    (v < 65536 || v > WS_MAX_PAYLOAD_LENGTH) && _ws_throw_protocol_error("invalid 64-bit websocket payload length")
                    dec.payload_length = v
                end
                _guard!(guard, dec.opcode, dec.fin, dec.payload_length)
                dec.state = _ST_MASK
            end
        elseif dec.state == _ST_MASK
            needed = 4 - length(dec.key_cache)
            available = min(needed, datalen - pos + 1)
            @inbounds for k in 0:(available - 1)
                push!(dec.key_cache, data[pos + k])
            end
            pos += available
            if length(dec.key_cache) == 4
                dec.masking_key = (dec.key_cache[1], dec.key_cache[2], dec.key_cache[3], dec.key_cache[4])
                dec.state = dec.payload_length > 0 ? _ST_PAYLOAD : _ST_DONE
            end
        elseif dec.state == _ST_PAYLOAD
            payload_length_int = Int(dec.payload_length)
            remaining = payload_length_int - dec.payload_received
            available = min(remaining, datalen - pos + 1)
            if length(dec.payload_buf) < payload_length_int
                if payload_length_int <= _WS_PAYLOAD_PREALLOC_CAP
                    resize!(dec.payload_buf, payload_length_int)
                elseif length(dec.payload_buf) < dec.payload_received + available
                    resize!(dec.payload_buf, dec.payload_received + available)
                end
            end
            if available > 0
                _ws_mask_into!(dec.payload_buf, dec.payload_received + 1, data, pos, available,
                               dec.masking_key, dec.payload_received)
                dec.payload_received += available
                pos += available
            end
            dec.payload_received == payload_length_int && (dec.state = _ST_DONE)
        end
        if dec.state == _ST_DONE
            if dec.opcode == OP_CLOSE
                _ws_validate_close_payload(dec.payload_buf)
            elseif dec.opcode == OP_TEXT
                if dec.fin
                    isvalid(String, dec.payload_buf) || _ws_throw_invalid_payload("invalid UTF-8 text frame payload")
                else
                    _ws_append_text!(dec, guard.max_message)
                end
            elseif dec.opcode == OP_CONTINUATION
                if dec.fragment_opcode == OP_TEXT
                    _ws_append_text!(dec, guard.max_message)
                    if dec.fin
                        if !isvalid(String, dec.text_fragment_payload)
                            dec.expecting_continuation = false
                            dec.fragment_opcode = 0x00
                            empty!(dec.text_fragment_payload)
                            _ws_throw_invalid_payload("invalid UTF-8 continuation payload")
                        end
                        dec.fragment_opcode = 0x00
                        empty!(dec.text_fragment_payload)
                    end
                elseif dec.fin
                    dec.fragment_opcode = 0x00
                end
            end
            # The frame takes the buffer, and the decoder starts a fresh one: no payload copy.
            payload = dec.payload_buf
            dec.payload_buf = UInt8[]
            dec.payload_received = 0
            frame = WsFrame(dec.fin, dec.rsv, dec.opcode, dec.payload_length, payload)
            push!(frames, frame)
            sink(frame)
            _ws_decoder_reset!(dec)
        end
    end
    return frames
end

# ── The codec: the decoder, the outgoing buffer and the close state (HTTP.jl's `WSConn`) ────────

mutable struct _Codec
    is_open::Bool
    close_sent::Bool
    close_received::Bool
    const decoder::WsDecoder
    # A leaf lock over `outgoing` only, never held across socket I/O, so the read task can queue a
    # PONG or a close echo while a writer waits in a socket write. Flushing swaps the two buffers;
    # the writes themselves are serialized by the WebSocket's `sendlock`.
    const out_lock::ReentrantLock
    outgoing::Vector{UInt8}
    outgoing_spare::Vector{UInt8}
    const max_frame::UInt64
    const max_message::UInt64
    incoming_message_payload_total::UInt64
end

_Codec(max_frame::UInt64, max_message::UInt64) =
    _Codec(true, false, false, WsDecoder(), ReentrantLock(), UInt8[], UInt8[], max_frame, max_message, UInt64(0))

function _ws_send_frame!(c::_Codec, opcode::UInt8, payload::AbstractVector{UInt8}; fin::Bool = true)::Nothing
    c.is_open || throw(ArgumentError("websocket connection is closed"))
    if _is_control_frame(opcode)
        fin || throw(ArgumentError("control frames must not be fragmented"))
        length(payload) > 125 && throw(ArgumentError("control frame payloads must be <= 125 bytes"))
    end
    @lock c.out_lock _ws_append_frame!(c.outgoing, opcode, payload, fin)
    return nothing
end

function _ws_close!(c::_Codec, code::UInt16, reason::AbstractVector{UInt8})::Nothing
    c.close_sent && return nothing
    _ws_is_valid_close_status(code) || throw(ArgumentError("invalid websocket close status"))
    isempty(reason) || isvalid(String, reason) || throw(ArgumentError("websocket close reason must be valid UTF-8"))
    length(reason) <= 123 || throw(ArgumentError("websocket close reason must be <= 123 bytes"))
    _ws_send_frame!(c, OP_CLOSE, _ws_encode_close_payload(code, reason))
    c.close_sent = true
    return nothing
end

# Decode incoming bytes, then answer what the protocol answers itself: a PONG for each PING, and
# the close echo. As in HTTP.jl, `sink` sees every frame the chunk completes (it runs inside the
# decoder), and the answers are queued after the chunk is decoded.
function _ws_on_incoming_data!(sink::F, c::_Codec, data::Vector{UInt8}, datalen::Int)::Nothing where {F}
    guard = _WsMaxLengthGuard(c.max_frame, c.max_message, c.incoming_message_payload_total)
    frames = _ws_decode!(sink, c.decoder, guard, data, datalen)
    for frame in frames
        frame.payload_length > c.max_frame && _ws_throw_protocol_error(_WS_FRAME_TOO_LARGE)
        if _is_data_frame(frame.opcode)
            running_total = frame.opcode == OP_CONTINUATION ? c.incoming_message_payload_total : UInt64(0)
            if running_total > c.max_message || frame.payload_length > (c.max_message - running_total)
                _ws_throw_protocol_error(_WS_MESSAGE_TOO_LARGE)
            end
            c.incoming_message_payload_total = running_total + frame.payload_length
        end
        frame.opcode == OP_PING && _ws_send_frame!(c, OP_PONG, frame.payload)
        if frame.opcode == OP_CLOSE
            c.close_received = true
            if !c.close_sent
                _ws_send_frame!(c, OP_CLOSE, frame.payload)
                c.close_sent = true
            end
            c.is_open = false
            return nothing
        end
        _is_data_frame(frame.opcode) && frame.fin && (c.incoming_message_payload_total = UInt64(0))
    end
    return nothing
end

# The pending outgoing bytes, by swapping buffers. Valid until the next take; every caller holds the
# WebSocket's `sendlock`.
function _ws_take_outgoing!(c::_Codec)::Vector{UInt8}
    @lock c.out_lock begin
        out = c.outgoing
        spare = c.outgoing_spare
        empty!(spare)
        c.outgoing = spare
        c.outgoing_spare = out
        return out
    end
end

# ── The handshake (RFC 6455 §4.2) ───────────────────────────────────────────────────────────────

"""
    accept_key(key) -> String

`Sec-WebSocket-Accept` for a client's `Sec-WebSocket-Key`. Internal.
"""
accept_key(key::AbstractString)::String = base64encode(sha1(Vector{UInt8}(codeunits(string(key, WS_GUID)))))

# Whether a `Sec-WebSocket-Key` decodes to 16 bytes (RFC 6455 §4.1), after optional whitespace.
function _valid_handshake_key(key::AbstractString)::Bool
    stripped = strip(key, (' ', '\t'))
    isempty(stripped) && return false
    decoded = try
        base64decode(stripped)
    catch
        return false
    end
    return length(decoded) == 16
end

# ── The WebSocket ───────────────────────────────────────────────────────────────────────────────

"""
    WebSocket

One server-side WebSocket connection: what the handler of a `method = "WEBSOCKET"` route receives.
Use [`send`](@ref), [`receive`](@ref), [`ping`](@ref), [`pong`](@ref) and `close(ws)`; iterating
over it yields each message until the client closes.

Its fields are not API.
"""
mutable struct WebSocket
    const tcp::_TCP.Conn
    const codec::_Codec
    const maxframesize::Int
    const maxmessagesize::Int
    const readchannel::Channel{Union{String, Vector{UInt8}}}
    readtask::Union{Nothing, Task}
    @atomic readclosed::Bool
    @atomic writeclosed::Bool
    const closelock::ReentrantLock
    const sendlock::ReentrantLock
    # The open fragmented message, `0x00` for none.
    fragment_opcode::UInt8
    fragment_payload::Vector{UInt8}
    closebody::Union{Nothing, CloseFrameBody}
    const read_idle_timeout_ns::Int64
    const write_timeout_ns::Int64    # `serve(write_timeout = …)`, `0` for none (#1149)
    # Bytes of received messages waiting in `readchannel` (`_enqueue_message!`).
    @atomic queued_bytes::Int
    # Set once a close frame from the client has been read: the client sends nothing after it
    # (RFC 6455 §5.5.1), so closing the socket then needs no lingering close (#1079).
    @atomic peer_closed::Bool
    # Claimed by the one caller that closes the socket (`_close_transport!`), so the read task's
    # own close cannot cut short a lingering close that `close(ws)` is running.
    @atomic transport_claimed::Bool
    # Set once that caller has closed it (`_await_transport!`).
    @atomic transport_closed::Bool
    # How the lingering close ended (`Messages._LINGER_*`) and the bytes it discarded, as
    # `H1Conn.linger_end`/`lingered` record it. Written by the task that claimed the socket.
    linger_end::UInt8
    lingered::Int
end

function WebSocket(tcp::_TCP.Conn; maxframesize::Integer = DEFAULT_MAX_FRAME_SIZE,
                   maxmessagesize::Integer = DEFAULT_MAX_MESSAGE_SIZE, read_idle_timeout_ns::Integer = 0,
                   write_timeout_ns::Integer = 0)
    maxframesize > 0 || throw(ArgumentError("maxframesize must be > 0"))
    maxmessagesize > 0 || throw(ArgumentError("maxmessagesize must be > 0"))
    return WebSocket(tcp, _Codec(UInt64(maxframesize), UInt64(maxmessagesize)), Int(maxframesize),
                     Int(maxmessagesize), Channel{Union{String, Vector{UInt8}}}(Inf), nothing, false, false,
                     ReentrantLock(), ReentrantLock(), 0x00, UInt8[], nothing, Int64(read_idle_timeout_ns), Int64(write_timeout_ns),
                     0, false, false, false, _LINGER_NONE, 0)
end

# Never print the socket or the messages.
function Base.show(io::IO, ws::WebSocket)
    print(io, "WebSocket(", isclosed(ws) ? "closed" : "open", ")")
    return nothing
end

"""
    isclosed(ws) -> Bool

Whether both directions of `ws` are closed.
"""
isclosed(ws::WebSocket)::Bool = (@atomic ws.readclosed) && (@atomic ws.writeclosed)

# Close the socket, once, whichever task gets here first. With `linger`, the server has just sent a
# close frame the client has not answered: the client may still be sending (a frame after a protocol
# error, the rest of a large write), and closing a socket that holds unread bytes sends a reset
# instead of a FIN, which can make the client drop the close frame it had received but not yet read
# (Windows does so at once, #1079). So it lingers first, as the HTTP/1.1 loop does (#1027): a
# half-close, then a drain bounded by `H1_LINGER_BYTES` and `H1_LINGER_NS`
# (`Messages._linger_drain!`), on the task that called it: the read task after a protocol error, the
# handler's task after a `close`. No task is started for it. The read task, when it is not the
# caller, may still be blocked in a read; the drain waits for it within the same deadline, so the
# socket never has two readers.
function _close_transport!(ws::WebSocket; linger::Bool = false)::Nothing
    (@atomicreplace ws.transport_claimed false => true).success || return nothing
    if linger
        drained, ended = _linger_drain!(ws.tcp, Vector{UInt8}(undef, DEFAULT_READ_BUFFER_BYTES), 0,
                                        ws.readtask)
        ws.lingered = drained
        ws.linger_end = ended
    end
    try
        close(ws.tcp)
    catch err
        err isa InterruptException && rethrow()
    end
    @atomic ws.transport_closed = true
    return nothing
end

# The handler's task waits here before it hands the connection back (`_run_handler!`): when the read
# task owns the close (a protocol error it raised), the handler's own `close` returns at once, and
# the HTTP/1.1 loop would then close the socket under the read task's linger, sending the very reset
# the linger avoids (#1079). Bounded: the owner's linger ends within `H1_LINGER_NS`, and the bound
# adds a second for the close itself. Polled, as a short wait during a close may be
# (concurrency §3). The read task never waits here, so the two cannot wait on each other.
function _await_transport!(ws::WebSocket)::Nothing
    (@atomic ws.transport_closed) && return nothing
    # Not `transport_claimed`: the read task may be inside `close(ws)` and not have claimed yet.
    # Every path that closes both directions ends in `_close_transport!`, so the flag comes.
    timedwait(() -> (@atomic ws.transport_closed), H1_LINGER_NS / 1e9 + 1.0; pollint = 0.005)
    return nothing
end

function _queue_close!(ws::WebSocket, body::CloseFrameBody)::Nothing
    ws.closebody = body
    @atomic ws.readclosed = true
    isopen(ws.readchannel) && close(ws.readchannel, WebSocketError(body))
    return nothing
end

_close_channel!(ws::WebSocket)::Nothing = (isopen(ws.readchannel) && close(ws.readchannel); nothing)

# Received messages wait in `readchannel` until `receive` takes them. A client that sends faster
# than the handler receives would grow that queue without bound, so the connection closes with 1008
# once the unread messages pass four times `maxframesize` bytes.
struct _WebSocketQueueFullError <: Exception end

@inline _ws_message_bytes(msg::String)::Int = sizeof(msg)
@inline _ws_message_bytes(msg::Vector{UInt8})::Int = length(msg)

function _enqueue_message!(ws::WebSocket, msg::Union{String, Vector{UInt8}})::Nothing
    if isopen(ws.readchannel)
        queued = (@atomic ws.queued_bytes += _ws_message_bytes(msg))
        cap = ws.maxframesize > typemax(Int) ÷ 4 ? typemax(Int) : 4 * ws.maxframesize
        queued > cap && throw(_WebSocketQueueFullError())
        try
            put!(ws.readchannel, msg)
        catch err
            err isa InterruptException && rethrow()
        end
    end
    return nothing
end

function _flush_locked!(ws::WebSocket)::Nothing
    outgoing = _ws_take_outgoing!(ws.codec)
    isempty(outgoing) && return nothing
    ws.write_timeout_ns > 0 && return _write_bounded!(ws, outgoing)
    write(ws.tcp, outgoing)
    return nothing
end

# `write_timeout` on a WebSocket (#1149): one deadline per 64 KiB, as a streamed file's chunks have, so
# a large message to a slow client that keeps reading is not cut. Past it the client has stopped
# reading. A frame cut short cannot be continued, so the connection is over: closed at once, with no
# close frame and no linger, since the caller holds `sendlock` and the client reads neither.
const _WRITE_PIECE_BYTES = 64 * 1024

@noinline function _write_bounded!(ws::WebSocket, outgoing::Vector{UInt8})::Nothing
    try
        for lo in 1:_WRITE_PIECE_BYTES:length(outgoing)
            hi = min(lo + _WRITE_PIECE_BYTES - 1, length(outgoing))
            _TCP.set_write_deadline!(ws.tcp, Int64(time_ns()) + ws.write_timeout_ns)
            write(ws.tcp, view(outgoing, lo:hi))
        end
    catch err
        err isa Reseau.IOPoll.DeadlineExceededError || rethrow()
        @atomic ws.writeclosed = true
        (@atomic ws.readclosed) || _queue_close!(ws, CloseFrameBody(1006, "websocket write timeout"))
        _close_transport!(ws)
        _closed_error()
    end
    return nothing
end

# What `_ws_decode!` calls for each frame: a named callable, so the read loop builds no closure.
struct _FrameSink
    ws::WebSocket
end
(s::_FrameSink)(frame::WsFrame)::Nothing = _process_incoming_frame!(s.ws, frame)

# The decode and the answers it queues run under `sendlock`, as every application send does: the
# outgoing buffer is a plain `Vector`, and the read task's PONG and close echo would otherwise race
# a handler's `send` from another thread. The socket read itself stays outside the lock.
function _process_incoming_data!(ws::WebSocket, data::Vector{UInt8}, datalen::Int)::Nothing
    @lock ws.sendlock begin
        _ws_on_incoming_data!(_FrameSink(ws), ws.codec, data, datalen)
        _flush_locked!(ws)
    end
    return nothing
end

function _process_incoming_frame!(ws::WebSocket, frame::WsFrame)::Nothing
    # Once a close is queued, the frames after it in the same read are not processed (RFC 6455
    # §5.5.1): a client close behind a refused message would otherwise replace its 1009 (#1042).
    (@atomic ws.readclosed) && return nothing
    if frame.payload_length > ws.maxframesize
        _queue_close!(ws, CloseFrameBody(1009, "frame too large"))
        return nothing
    end
    op = frame.opcode
    payload = frame.payload
    (op == OP_PING || op == OP_PONG) && return nothing
    if op == OP_CLOSE
        # The client's last frame, whatever its code: nothing follows it, so no linger (#1079).
        @atomic ws.peer_closed = true
        body = if length(payload) >= 2
            code, reason = _ws_decode_close_payload(payload)
            if !_valid_close_status(Int(code))
                _queue_close!(ws, CloseFrameBody(1002, "invalid close status code"))
                return nothing
            end
            CloseFrameBody(Int(code), isempty(reason) ? "" : String(reason))
        else
            CloseFrameBody(1005, "")
        end
        @atomic ws.writeclosed = true
        _queue_close!(ws, body)
        return nothing
    end
    if op == OP_CONTINUATION
        if ws.fragment_opcode == 0x00
            _queue_close!(ws, CloseFrameBody(1002, "unexpected continuation"))
            return nothing
        end
        # Before the append, so the assembly buffer never passes the message cap (#1042).
        if length(ws.fragment_payload) + length(payload) > ws.maxmessagesize
            _queue_close!(ws, CloseFrameBody(1009, "message too large"))
            return nothing
        end
        append!(ws.fragment_payload, payload)
        if frame.fin
            msg_opcode = ws.fragment_opcode
            data = copy(ws.fragment_payload)
            ws.fragment_opcode = 0x00
            empty!(ws.fragment_payload)
            _deliver_data_message!(ws, msg_opcode, data)
        end
        return nothing
    end
    if op == OP_TEXT || op == OP_BINARY
        if ws.fragment_opcode != 0x00
            _queue_close!(ws, CloseFrameBody(1002, "unexpected new data frame"))
            return nothing
        end
        if frame.fin
            _deliver_data_message!(ws, op, payload)
        elseif length(payload) > ws.maxmessagesize
            # A first fragment counts toward the message cap too (#1042).
            _queue_close!(ws, CloseFrameBody(1009, "message too large"))
        else
            ws.fragment_opcode = op
            ws.fragment_payload = payload
        end
    end
    return nothing
end

function _deliver_data_message!(ws::WebSocket, opcode::UInt8, data::Vector{UInt8})::Nothing
    if opcode == OP_TEXT
        if !isvalid(String, data)
            _queue_close!(ws, CloseFrameBody(1007, "invalid UTF-8 text payload"))
            return nothing
        end
        _enqueue_message!(ws, String(data))
    else
        _enqueue_message!(ws, data)
    end
    return nothing
end

# The close code a read-task failure maps to, as HTTP.jl's `_ws_read_loop!` maps it.
function _close_body_for(@nospecialize(err))::CloseFrameBody
    err isa Reseau.IOPoll.DeadlineExceededError && return CloseFrameBody(1006, "websocket read idle timeout")
    err isa WebSocketInvalidPayloadError && return CloseFrameBody(1007, "invalid websocket payload")
    if err isa WebSocketProtocolError
        err.message == _WS_FRAME_TOO_LARGE && return CloseFrameBody(1009, "frame too large")
        err.message == _WS_MESSAGE_TOO_LARGE && return CloseFrameBody(1009, "message too large")
        return CloseFrameBody(1002, "websocket protocol error")
    end
    err isa _WebSocketQueueFullError && return CloseFrameBody(1008, "too many unread messages")
    return CloseFrameBody(1006, "")
end

function _read_loop!(ws::WebSocket, buffer_bytes::Int)::Nothing
    buf = Vector{UInt8}(undef, buffer_bytes)
    try
        while true
            # The optional idle deadline, re-armed before each read: it ends a connection that sends
            # nothing for `read_idle_timeout_ns`.
            ws.read_idle_timeout_ns > 0 &&
                _TCP.set_read_deadline!(ws.tcp, Int64(time_ns()) + ws.read_idle_timeout_ns)
            n = readbytes!(ws.tcp, buf, length(buf); all = false)
            n == 0 && break
            _process_incoming_data!(ws, buf, n)
            (@atomic ws.readclosed) && break
        end
        (@atomic ws.readclosed) || _queue_close!(ws, CloseFrameBody(1006, ""))
    catch err
        err isa InterruptException && rethrow()
        body = _close_body_for(err)
        (@atomic ws.readclosed) || _queue_close!(ws, body)
        if !(@atomic ws.writeclosed) && body.code != 1006
            try
                close(ws, body)
            catch err2
                err2 isa InterruptException && rethrow()
            end
        end
    finally
        (@atomic ws.readclosed) && (@atomic ws.writeclosed) && _close_transport!(ws)
    end
    return nothing
end

# The read task's body: a named struct, so a trimmed image keeps it (a `Task` body must be a
# `Function`, and a closure's type is anonymous).
struct _ReadTask <: Function
    ws::WebSocket
    buffer_bytes::Int
end
(t::_ReadTask)()::Nothing = _read_loop!(t.ws, t.buffer_bytes)

"""
    _start!(ws, buffered) -> ws

Feed the bytes the server had already read past the handshake, then start the read task.
Internal: `_upgrade_websocket!` calls it once the 101 is written.
"""
function _start!(ws::WebSocket, buffered::Vector{UInt8}; buffer_bytes::Int = DEFAULT_READ_BUFFER_BYTES)::WebSocket
    ws.readtask === nothing || return ws
    if !isempty(buffered)
        try
            _process_incoming_data!(ws, buffered, length(buffered))
        catch err
            err isa InterruptException && rethrow()
            body = _close_body_for(err)
            _queue_close!(ws, body)
            body.code != 1006 && (try close(ws, body) catch end)
            return ws
        end
    end
    if (@atomic ws.readclosed)
        # The buffered bytes held the client's close frame (both directions are closed, and no read
        # task will run to close the socket), or a refusal the handler's `receive` will answer.
        isclosed(ws) && _close_transport!(ws)
        return ws
    end
    task = Task(_ReadTask(ws, buffer_bytes))
    task.sticky = false
    ws.readtask = task
    schedule(task)
    return ws
end

# ── The message API ─────────────────────────────────────────────────────────────────────────────

@inline _opcode_of(::AbstractVector{UInt8})::UInt8 = OP_BINARY
@inline _opcode_of(::AbstractString)::UInt8 = OP_TEXT
@inline _opcode_of(@nospecialize(_))::UInt8 = OP_TEXT
@inline _to_bytes(x::AbstractVector{UInt8}) = x
@inline _to_bytes(x::AbstractString) = codeunits(String(x))
@inline _to_bytes(x) = codeunits(string(x))

_is_message(x)::Bool = x isa AbstractVector{UInt8} || x isa AbstractString

@noinline _closed_error() = throw(WebSocketError(CloseFrameBody(1006, "websocket is closed")))

"""
    send(ws, message) -> Int

Send one text message (an `AbstractString`) or binary message (an `AbstractVector{UInt8}`). Any
other iterable is sent as one fragmented message, a frame per item. Returns the payload bytes sent.
Throws [`WebSocketError`](@ref) once `ws` is closed for writing.

It returns when the socket has taken the message, so a client that stops reading blocks it, and every
other `send` on `ws`. Under `serve(write_timeout = …)` that ends: a client that takes longer than the
timeout to accept 64 KiB is disconnected, and `send` throws the same `WebSocketError`, with code 1006.
"""
function send(ws::WebSocket, x)::Int
    @lock ws.sendlock begin
        (@atomic ws.writeclosed) && _closed_error()
        if !_is_message(x)
            state = iterate(x)
            if state === nothing
                _ws_send_frame!(ws.codec, OP_TEXT, UInt8[]; fin = true)
                _flush_locked!(ws)
                return 0
            end
            first = true
            total = 0
            item, st = state
            next_state = iterate(x, st)
            while true
                bytes = _to_bytes(item)
                total += length(bytes)
                _ws_send_frame!(ws.codec, first ? _opcode_of(item) : OP_CONTINUATION, bytes;
                                fin = next_state === nothing)
                first = false
                next_state === nothing && break
                item, st = next_state
                next_state = iterate(x, st)
            end
            _flush_locked!(ws)
            return total
        end
        bytes = _to_bytes(x)
        _ws_send_frame!(ws.codec, _opcode_of(x), bytes; fin = true)
        _flush_locked!(ws)
        return length(bytes)
    end
end

"""
    ping(ws, data = UInt8[]) -> nothing

Send a ping control frame (at most 125 bytes of payload).
"""
function ping(ws::WebSocket, data = UInt8[])::Nothing
    @lock ws.sendlock begin
        (@atomic ws.writeclosed) && _closed_error()
        _ws_send_frame!(ws.codec, OP_PING, _to_bytes(data))
        _flush_locked!(ws)
    end
    return nothing
end

"""
    pong(ws, data = UInt8[]) -> nothing

Send an unsolicited pong control frame (at most 125 bytes of payload). A ping from the client is
answered automatically.
"""
function pong(ws::WebSocket, data = UInt8[])::Nothing
    @lock ws.sendlock begin
        (@atomic ws.writeclosed) && _closed_error()
        _ws_send_frame!(ws.codec, OP_PONG, _to_bytes(data))
        _flush_locked!(ws)
    end
    return nothing
end

"""
    receive(ws) -> Union{String, Vector{UInt8}}

The next complete message: a `String` for text, a `Vector{UInt8}` for binary. Messages buffered
before the close are returned first; after them it throws [`WebSocketError`](@ref).
"""
function receive(ws::WebSocket)::Union{String, Vector{UInt8}}
    if (@atomic ws.readclosed) || !isopen(ws.readchannel)
        isready(ws.readchannel) && return _take_message!(ws)
        body = ws.closebody
        throw(WebSocketError(body === nothing ? CloseFrameBody(1006, "") : body))
    end
    return _take_message!(ws)
end

function _take_message!(ws::WebSocket)::Union{String, Vector{UInt8}}
    msg = take!(ws.readchannel)
    @atomic ws.queued_bytes -= _ws_message_bytes(msg)
    return msg
end

"""
    isready(ws) -> Bool

Whether a complete message is buffered, so [`receive`](@ref) returns without waiting.
"""
Base.isready(ws::WebSocket)::Bool = isready(ws.readchannel)

function Base.iterate(ws::WebSocket, st = nothing)
    # Messages can still be buffered after both directions closed.
    isclosed(ws) && !isready(ws.readchannel) && return nothing
    try
        return receive(ws), nothing
    catch err
        err isa WebSocketError && isok(err) && return nothing
        rethrow()
    end
end
Base.IteratorSize(::Type{WebSocket}) = Base.SizeUnknown()
Base.eltype(::Type{WebSocket}) = Union{String, Vector{UInt8}}

"""
    close(ws, body = nothing)

Close `ws`: send a close frame (1000 by default, or `body`'s code and reason), wait up to 5 seconds
for the client's, then close the connection. A 1006 `body` sends nothing (RFC 6455 §7.1.5).

When the client's close frame has not arrived by then (or the server closes after a protocol error,
a frame or message over its cap, or a full queue), the close lingers before it releases the socket
(#1079): a half-close, then the client's bytes are read and discarded until its end of stream, for
at most 1 MiB and 0.5 seconds. Closing a socket with unread bytes sends a reset, and a reset can make
the client drop the close frame it had not read yet.
"""
function Base.close(ws::WebSocket, body::Union{Nothing, CloseFrameBody} = nothing)::Nothing
    abnormal = body !== nothing && body.code == 1006
    @lock ws.closelock begin
        if !(@atomic ws.writeclosed)
            @atomic ws.writeclosed = true
            if !abnormal
                code, reason = if body === nothing
                    UInt16(1000), UInt8[]
                elseif _valid_close_status(body.code)
                    UInt16(body.code), Vector{UInt8}(codeunits(body.reason))
                else
                    UInt16(1002), Vector{UInt8}(codeunits("invalid close status code"))
                end
                try
                    @lock ws.sendlock begin
                        _ws_close!(ws.codec, code, reason)
                        _flush_locked!(ws)
                    end
                catch err
                    err isa InterruptException && rethrow()
                end
            end
        end
    end
    if !(@atomic ws.readclosed)
        if !abnormal
            deadline = time() + 5.0
            while time() < deadline
                (@atomic ws.readclosed) && break
                sleep(0.05)
            end
        end
        @atomic ws.readclosed = true
    end
    # The server sent a close frame and has not read the client's: linger before the socket closes
    # (#1079). After the client's close frame (it closed first, or answered ours) the client sends
    # nothing more, so there is nothing to drain; after a 1006 no close frame went out.
    _close_transport!(ws; linger = !abnormal && !(@atomic ws.peer_closed))
    _close_channel!(ws)
    return nothing
end

"""
    _run_handler!(f, ws) -> nothing

Run the route's handler on `ws`: a handler that throws closes the socket with its `WebSocketError`'s
code, or 1011; a normal close (`isok`) is not an error; and the socket is closed, with 1000 or the
code it received, whatever way the handler ends. Internal.
"""
function _run_handler!(f::F, ws::WebSocket)::Nothing where {F}
    try
        f(ws)
    catch err
        if !isclosed(ws)
            try
                close(ws, err isa WebSocketError ? err.message : CloseFrameBody(1011, "unexpected server websocket error"))
            catch err2
                err2 isa InterruptException && rethrow()
            end
        end
        (err isa WebSocketError && isok(err)) || rethrow()
    finally
        if !isclosed(ws)
            cb = ws.closebody
            try
                close(ws, cb === nothing ? CloseFrameBody(1000, "") : cb)
            catch err2
                err2 isa InterruptException && rethrow()
            end
        end
        # Whoever closes the socket, it is closed before the connection goes back to the loop.
        _await_transport!(ws)
    end
    return nothing
end

end # module WebSockets
