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
@test all(T -> T <: Function, (NC.H1AcceptTask{P}, NC.H1ConnTask{P}, NC.H1RequestTask{P, NC.Types.EmptyRequest}))
end

@testitem "HTTP/1.1 server: the read and write paths make no dynamic call (#1021 step 2)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro
using Nitro: HTTP
const NC = Nitro.Core
const T = NC.Types
const U = NC.Util
C, R, O = NC.H1Conn, NC._H1Request, NC.H1Options
# The write, for every body type `Types.with_response` dispatches over, and for a pipeline value
# that is not a response. A streamed file and an SSE stream are answered 500 (#1021 step 4), still
# statically.
for B in (String, Vector{UInt8}, HTTP.EmptyBody, HTTP.BytesBody{Vector{UInt8}}, HTTP.BytesBody{T.RangeBytes},
          T.StreamedFileBody, HTTP.SSEStream)
    @test (B, dynamic_calls(NC._h1_send!, (HTTP.Response{B}, C, R, O))) == (B, String[])
end
@test isempty(dynamic_calls(NC._h1_send!, (Nothing, C, R, O)))
for (B, V) in ((String, Base.CodeUnits{UInt8, String}), (Vector{UInt8}, Vector{UInt8}),
               (HTTP.EmptyBody, Vector{UInt8}), (HTTP.BytesBody{T.RangeBytes}, T.RangeBytes))
    @test (B, dynamic_calls(NC._h1_write_response!, (C, HTTP.Response{B}, V, R))) == (B, String[])
end
# A body over the write piece, in rooted pieces (#1021 step 2).
for V in (Base.CodeUnits{UInt8, String}, Vector{UInt8}, T.RangeBytes)
    @test (V, dynamic_calls(NC._h1_write_body!, (NC.Reseau.TCP.Conn, V))) == (V, String[])
end
# The read side.
@test isempty(dynamic_calls(NC._h1_fill!, (C, Int)))
@test isempty(dynamic_calls(NC._h1_read_head!, (C, U.HTTP1Limits)))
@test isempty(dynamic_calls(NC._h1_read_body!, (C, U.HTTP1Head, O)))
@test isempty(dynamic_calls(NC._h1_read_length_body!, (C, Int64)))
@test isempty(dynamic_calls(NC._h1_read_chunked_body!, (C, O)))
@test isempty(dynamic_calls(NC._h1_write_error!, (C, Int16)))
# The request task, the connection loop, the connection task and the accept loop, on an app's
# pipeline type. A caught exception is logged through a `@nospecialize` function of its own
# (`_h1_report_escaped`, `_h1_task_failed`, `_h1_accept_failed`), so none of these dispatches on it.
app = Nitro.App()
Nitro.urlpatterns(app, "", Nitro.path("/", req -> "ok"; method = "GET"))
P = typeof(NC._pipeline_for(app))
S = NC.H1Server{P}
for Q in (T.EmptyRequest, T.BytesRequest)
    @test (Q, dynamic_calls(NC._h1_handle, (P, C, Q, R, O))) == (Q, String[])
    @test (Q, dynamic_calls(NC._h1_run_request!, (S, C, Q, R))) == (Q, String[])
end
@test isempty(dynamic_calls(NC._h1_conn_loop, (S, C)))
@test isempty(dynamic_calls(NC._h1_serve_conn, (S, NC.Reseau.TCP.Conn)))
@test isempty(dynamic_calls(NC._h1_accept_loop, (S,)))
@test isempty(dynamic_calls(NC._h1_reject_oversized!, (C, U.HTTP1Head, O, Bool)))
@test isempty(kwcalls(NC._h1_conn_loop, (S, C)))
# The entry a trimmed executable calls (bench/juliac/app_spike.jl): reading the bound port off the
# abstract `SocketAddr` was a row of the verifier's.
@test isempty(dynamic_calls(NC._h1_start, (P, String, Int, O, Bool, Int)))
@test NC._precompile_h1(P)
end
