# Nitro's own HTTP/1.1 server (#1021 step 2) stays concrete: no `Any` on the request path
# (nitro-core §7), and every call on it resolved at compile time, which is what `juliac --trim`
# needs (docs/design/juliac-trim.md). No socket is opened here: the pins read the compiled code.

@testitem "HTTP/1.1 server: the connection and the server hold concrete fields (#1021 step 2)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
const NC = Nitro.Core
# A field is concrete, or a union of concrete types (the peer address is `IPv4` or `IPv6`, as
# `setip!` takes it): either way a field read is typed, never `Any`.
typed(T) = isconcretetype(T) || (T isa Union && all(isconcretetype, Base.uniontypes(T)))
for T in (NC.H1Conn, NC.H1Options, NC.H1Timeouts, NC._H1Request, NC._H1Abort)
    @test (T, filter(!typed, collect(fieldtypes(T)))) == (T, [])
end
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/", req -> "ok"; method = "GET"))
P = typeof(NC._pipeline_for(app))
@test (NC.H1Server{P}, filter(!typed, collect(fieldtypes(NC.H1Server{P})))) == (NC.H1Server{P}, [])
@test all(T -> T <: Function, (NC.H1AcceptTask{P}, NC.H1ConnTask{P}, NC.H1RequestTask{P, Request}))
@test (NC.H1RequestTask{P, Request},
       filter(!typed, collect(fieldtypes(NC.H1RequestTask{P, Request})))) ==
      (NC.H1RequestTask{P, Request}, [])
# #1021 steps 3 and 9: the request's cancellation token holds what the disconnect probe asks (the
# request's `_H1Peer`: its socket and its end, or nothing), and the server handle holds the loop
# behind its one concrete type. The `HTTP.Stream` and `HTTP.Server` members went at step 9.
@test fieldtype(NC.CancelToken, :peer) == Union{Nothing, NC._H1Peer}
# The peer's fields are concrete but `conn`, the connection a WebSocket upgrade takes (#1021 step 5),
# typed `AbstractH1Conn` because `H1Conn` is defined after the peer; its one reader asserts it back.
@test (NC._H1Peer, filter(!typed, collect(fieldtypes(NC._H1Peer)))) == (NC._H1Peer, [NC.Types.AbstractH1Conn])
@test fieldtype(NC._H1Peer, :conn) === NC.Types.AbstractH1Conn
@test NC.H1Conn <: NC.Types.AbstractH1Conn && isconcretetype(NC.H1Conn)
@test fieldtype(NC._H1Peer, :tcp) === NC.Reseau.TCP.Conn      # the probe's read stays concrete
@test (NC._H1Lifecycle, filter(!typed, collect(fieldtypes(NC._H1Lifecycle)))) == (NC._H1Lifecycle, [])
@test isconcretetype(NC.AppContext.ServerHandle)
@test fieldtype(NC.AppContext.ServerHandle, :server) == NC.Types.AbstractH1Server
@test NC.H1Server{P} <: NC.Types.AbstractH1Server
end

@testitem "HTTP/1.1 server: the read and write paths make no dynamic call (#1021 steps 2 and 3)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
import HTTP
const NC = Nitro.Core
const T = NC.Types
const U = NC.Util
C, R, O = NC.H1Conn, NC._H1Request, NC.H1Options
# The write, through `Types.with_body` (#1049 step 5b): the response, then each body type the
# dispatch reaches, and a pipeline value that is not a response. A streamed file (Nitro's
# `SeekableFileBody`) and an SSE stream are written over the connection since #1021 step 4
# (`_h1_send_streamed!`), still with no dynamic call.
@test isempty(dynamic_calls(NC._h1_send!, (Response, C, R, O)))
for B in (String, Vector{UInt8}, NC.Messages.EmptyBody, NC.Messages.RangeBody,
          T.StreamedFileBody, T.SSEBody, T.StreamBody)
    @test (B, dynamic_calls(NC._h1_send_body!, (B, Response, C, R, O))) == (B, String[])
end
@test isempty(dynamic_calls(NC._h1_send!, (Nothing, C, R, O)))
for V in (Base.CodeUnits{UInt8, String}, Vector{UInt8}, NC.Messages.RangeBytes)
    @test (V, dynamic_calls(NC._h1_write_response!, (C, Response, V, R))) == (V, String[])
end
# The body `Union` has every type the dispatch lists, and nothing else (`Types.with_body`).
@test Set(Base.uniontypes(NC.Messages.ResponseBody)) ==
      Set((String, Vector{UInt8}, NC.Messages.EmptyBody, NC.Messages.RangeBody, T.StreamedFileBody,
           T.SSEBody, T.StreamBody))
# The streamed bodies' writers (#1021 step 4), and the head they share with the in-memory write,
# each behind the check that a method compiles for the signature (a drifted one fails, not passes).
compiles(f, types) = length(code_typed(f, types)) == 1
@test T.StreamedFileBody === NC.Res.SeekableFileBody{IOStream}
for B in (T.StreamedFileBody, T.SSEBody, T.StreamBody)
    @test compiles(NC._h1_send_streamed!, (C, Response, B, R, O))
    @test (B, dynamic_calls(NC._h1_send_streamed!, (C, Response, B, R, O))) == (B, String[])
    @test compiles(NC._h1_stream_fixed!, (C, B, Vector{UInt8}, Int, NC._H1Framing, R, NC.H1Timeouts))
    @test (B, dynamic_calls(NC._h1_stream_fixed!, (C, B, Vector{UInt8}, Int, NC._H1Framing, R, NC.H1Timeouts))) == (B, String[])
end
# One `Response` type for every body: the head is compiled once (#1049 step 5b).
@test compiles(NC._h1_build_head!, (C, Response, R, Int))
@test isempty(dynamic_calls(NC._h1_build_head!, (C, Response, R, Int)))
@test (NC._H1Framing, filter(!isconcretetype, collect(fieldtypes(NC._H1Framing)))) == (NC._H1Framing, [])
# A body over the write piece, in rooted pieces (#1021 step 2).
for V in (Base.CodeUnits{UInt8, String}, Vector{UInt8}, NC.Messages.RangeBytes)
    @test (V, dynamic_calls(NC._h1_write_body!, (NC.Reseau.TCP.Conn, V))) == (V, String[])
end
# The read side.
@test isempty(dynamic_calls(NC._h1_fill!, (C, Int)))
@test isempty(dynamic_calls(NC._h1_read_head!, (C, U.HTTP1Limits)))
@test isempty(dynamic_calls(NC._h1_read_body!, (C, U.HTTP1Head, O)))
@test isempty(dynamic_calls(NC._h1_read_length_body!, (C, Int64)))
@test isempty(dynamic_calls(NC._h1_read_chunked_body!, (C, O)))
@test isempty(dynamic_calls(NC._h1_write_error!, (C, Int16)))
# Classifying a connection's failure never throws (#1021 step 4): `_h1_peer_gone` named a type
# Reseau does not define, so an error the first four types did not match (a passed write deadline)
# threw `UndefVarError` from the caller's `catch`.
@test NC._h1_peer_gone(ErrorException("not a socket's")) === false
@test NC._h1_peer_gone(SystemError("write", Libc.EPIPE)) === true
@test NC._h1_peer_gone(EOFError()) === true
@test NC._h1_timed_out(ErrorException("not a deadline")) === false
# The lingering close every closing path runs (#1027), behind the method check below.
@test length(code_typed(NC._h1_close_lingering!, (C,))) == 1
@test isempty(dynamic_calls(NC._h1_close_lingering!, (C,)))
@test isempty(kwcalls(NC._h1_close_lingering!, (C,)))
# The request task, the connection loop, the connection task and the accept loop, on an app's
# pipeline type. A caught exception is logged through a `@nospecialize` function of its own
# (`_h1_report_escaped`, `_h1_task_failed`, `_h1_accept_failed`), so none of these dispatches on it.
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/", req -> "ok"; method = "GET"))
P = typeof(NC._pipeline_for(app))
S = NC.H1Server{P}
# `dynamic_calls` of a signature no method takes is empty, so each pin below first asserts that the
# method exists: a signature that drifts fails instead of passing vacuously.
compiled(f, types) = length(code_typed(f, types)) == 1
# With the admission (#298, #376) and the handler's deadline (#661) carried in `_H1Lifecycle`
# (#1021 step 3).
L = NC._H1Lifecycle
# One request type since #1049 step 5b (two until then: an empty body and a byte body).
@test isconcretetype(Request)
@test compiled(NC._h1_handle, (P, C, Request, R, O, L))
@test isempty(dynamic_calls(NC._h1_handle, (P, C, Request, R, O, L)))
@test compiled(NC._h1_run_request!, (S, C, Request, R, L))
@test isempty(dynamic_calls(NC._h1_run_request!, (S, C, Request, R, L)))
@test compiled(NC._h1_send_admitted!, (Response, C, R, O, NC._Admission))
@test isempty(dynamic_calls(NC._h1_send_admitted!, (Response, C, R, O, NC._Admission)))
# The request's admission, body and hand-off, and the two refusals before the middleware chain.
@test compiled(NC._h1_request!, (S, C, U.HTTP1Head))
@test isempty(dynamic_calls(NC._h1_request!, (S, C, U.HTTP1Head)))
@test isempty(kwcalls(NC._h1_request!, (S, C, U.HTTP1Head)))
@test compiled(NC._h1_reject_over_capacity!, (C, U.HTTP1Head, O))
@test isempty(dynamic_calls(NC._h1_reject_over_capacity!, (C, U.HTTP1Head, O)))
# The disconnect probe on the loop's socket, through the token a handler polls (row 9).
@test isempty(dynamic_calls(NC._request_reason, (NC.CancelToken,)))
@test isempty(dynamic_calls(NC._peer_gone, (NC.Reseau.TCP.Conn,)))
@test isempty(dynamic_calls(NC._peer_gone, (NC._H1Peer,)))
# The upgrade's read of the connection out of the peer is an assertion, not a dynamic call.
@test isempty(dynamic_calls(NC._ws_transport, (Request,)))
@test isempty(dynamic_calls(NC._peer_gone, (C,)))
# The shutdown path the handle calls (`_shutdown_server`, through the shims in a trimmed build).
for f in (NC.AppContext._graceful_close, NC.AppContext._force_close, isopen, wait, NC._h1_close_idle!)
    @test compiled(f, (S,))
    @test (f, dynamic_calls(f, (S,))) == (f, String[])
end
@test isempty(dynamic_calls(NC._h1_conn_loop, (S, C)))
@test isempty(dynamic_calls(NC._h1_serve_conn, (S, NC.Reseau.TCP.Conn)))
@test isempty(dynamic_calls(NC._h1_accept_loop, (S,)))
@test isempty(dynamic_calls(NC._h1_reject_oversized!, (C, U.HTTP1Head, O, Bool)))
@test isempty(kwcalls(NC._h1_conn_loop, (S, C)))
# The timeout sweeper (#1068): its task is a `Function`, so a trimmed image compiles what it calls,
# and its tick, its stop and its answer to a Ctrl-C make no dynamic call.
@test NC.H1SweepTask{P} <: Function
@test isempty(dynamic_calls(NC._h1_sweep_interrupted!, (S,)))
@test compiled(NC._h1_sweep!, (S, Int64))
@test isempty(dynamic_calls(NC._h1_sweep!, (S, Int64)))
@test isempty(dynamic_calls(NC._h1_stop_sweeper!, (S,)))
# The task's body, read off its call signature: no instance is needed, and no socket opened.
sweep_body = code_typed(Tuple{NC.H1SweepTask{P}}; optimize = true)
@test length(sweep_body) == 1
sweep_dynamic = String[]
for (ci, _) in sweep_body, st in ci.code
    st isa Expr && st.head === :call || continue
    g = st.args[1]
    callee = g isa GlobalRef ? getglobal(g.mod, g.name) : g isa QuoteNode ? g.value : g
    callee isa Core.Builtin || push!(sweep_dynamic, sprint(show, st))
end
@test sweep_dynamic == String[]
# The entry a trimmed executable calls (bench/juliac/app_spike.jl): reading the bound port off the
# abstract `SocketAddr` was a row of the verifier's.
@test isempty(dynamic_calls(NC._h1_start, (P, String, Int, O, Bool, Int)))
@test NC._precompile_h1(P)
end

@testitem "Nitro.WebSocket: the frame path and the read task make no dynamic call (#1021 step 5)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
const NC = Nitro.Core
const W = NC.WebSockets
typed(T) = isconcretetype(T) || (T isa Union && all(isconcretetype, Base.uniontypes(T)))
for T in (W.WebSocket, W._Codec, W.WsDecoder, W.WsFrame, W._WsMaxLengthGuard)
    @test (T, filter(!typed, collect(fieldtypes(T)))) == (T, [])
end
@test W._ReadTask <: Function
compiled(f, types) = length(code_typed(f, types)) == 1
WS = W.WebSocket
for (f, types) in ((W._ws_decode!, (W._FrameSink, W.WsDecoder, W._WsMaxLengthGuard, Vector{UInt8}, Int)),
                   (W._ws_on_incoming_data!, (W._FrameSink, W._Codec, Vector{UInt8}, Int)),
                   (W._process_incoming_data!, (WS, Vector{UInt8}, Int)),
                   (W._process_incoming_frame!, (WS, W.WsFrame)),
                   (W._read_loop!, (WS, Int)),
                   (W.send, (WS, String)),
                   (W.send, (WS, Vector{UInt8})),
                   (W.receive, (WS,)),
                   (W.ping, (WS, Vector{UInt8})),
                   (close, (WS, W.CloseFrameBody)),
                   (W._ws_mask_into!, (Vector{UInt8}, Int, Vector{UInt8}, Int, Int, NTuple{4, UInt8}, Int)),
                   (W._ws_append_frame!, (Vector{UInt8}, UInt8, Vector{UInt8}, Bool)))
    @test (f, compiled(f, types)) == (f, true)
    @test (f, types, dynamic_calls(f, types)) == (f, types, String[])
end
end
