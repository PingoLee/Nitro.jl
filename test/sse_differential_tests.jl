# Nitro's own Server-Sent Events (`Res.SSEEvent`, `Res.SSEStream`, src/response.jl), since #1049
# step 4, against HTTP.jl 2.16's `SSEEvent`/`SSEStream` as the oracle: the bytes one
# `write(stream, event)` queues, for an event corpus (CRLF, CR and LF in the data, alone, mixed,
# leading and trailing; empty data; Unicode and invalid UTF-8; every combination of `event`, `id`
# and `retry`, `retry = 0` included), and the constructor's refusals, type and message.

@testsetup module SSECorpus
using HTTP
using Nitro

export DATAS, FIELD_SETS, drain_stream, frame_ours, frame_theirs, refusal

const DATAS = String[
    "", "hello", "a\nb", "a\rb", "a\r\nb", "a\n\rb", "a\r\r\nb", "\n", "\r", "\r\n", "\n\n", "\r\r",
    "\r\n\r\n", "\nleading", "trailing\n", "trailing\r", "trailing\r\n", "mixed\rline\nbreaks\r\nhere",
    "line one\nline two\nline three", "  spaces  ", "data: nested", "event: forged\n\nid: forged",
    "café — \U1F600", "é\ré\né", "x"^1000, "a\0b", "\t\v\f",
    String(UInt8[0x61, 0xff, 0x0a, 0x62]), String(UInt8[0xc3, 0x0a, 0x28]), String(UInt8[0xe2, 0x82, 0x0d, 0x0a]),
    String(UInt8[0x0d]), String(UInt8[0xf0, 0x9f, 0x98]),
]

const EVENTS = Union{Nothing, String}[nothing, "", "tick", "task.progress", "café", "with space"]
const IDS = Union{Nothing, String}[nothing, "", "42", "abc-def", "é", "id with: colon"]
const RETRIES = Union{Nothing, Int}[nothing, 0, 1, 9, 10, 5000, 123456789, typemax(Int)]

const FIELD_SETS = [(e, i, r) for e in EVENTS for i in IDS for r in RETRIES]

function drain_stream(read!, stream)
    out = UInt8[]
    buf = Vector{UInt8}(undef, 4096)
    while (n = read!(stream, buf)) > 0
        append!(out, view(buf, 1:n))
    end
    return out
end

kw(e, i, r) = (; event = e, id = i, retry = r)

function frame_theirs(data, e, i, r)
    s = HTTP.SSEStream()
    n = write(s, HTTP.SSEEvent(data; kw(e, i, r)...))
    close(s)
    return n, drain_stream(HTTP.body_read!, s)
end

function frame_ours(data, e, i, r)
    s = Nitro.Res.SSEStream()
    n = write(s, Nitro.SSEEvent(data; kw(e, i, r)...))
    close(s)
    return n, drain_stream(Nitro.Core.Messages.body_read!, s)
end

# What a constructor call throws: `(type, message)`, or `nothing` if it builds.
function refusal(f)
    try
        f()
        return nothing
    catch err
        err isa InterruptException && rethrow()
        return (typeof(err), err isa ArgumentError ? err.msg : sprint(showerror, err))
    end
end

end

@testitem "SSE: every frame is HTTP.jl's, byte for byte (#1049 step 4)" tags=[:core] setup=[NitroCommon, SSECorpus] begin
using Test
diffs = Any[]
cells = 0
for data in DATAS, (e, i, r) in FIELD_SETS
    cells += 1
    ours, theirs = frame_ours(data, e, i, r), frame_theirs(data, e, i, r)
    ours == theirs || push!(diffs, (data, e, i, r, String(copy(ours[2])), String(copy(theirs[2]))))
end
runner = isdefined(Main, :NitroTestRunner) ? getfield(Main, :NitroTestRunner) : nothing
io = runner isa Module && isdefined(runner, :report_io) ? runner.report_io() : stdout
println(io, "SSE frame corpus: ", cells, " events, ", length(diffs), " differences")
isempty(diffs) || foreach(d -> println(io, "  ", repr(d)), first(diffs, 10))
@test isempty(diffs)
@test cells == length(DATAS) * length(FIELD_SETS)
end

@testitem "SSE: the constructor refuses what HTTP.jl's refuses, with its message (#1049 step 4)" tags=[:core] setup=[NitroCommon, SSECorpus] begin
using Test
using HTTP
using Nitro
bad_lines = ["a\nb", "a\rb", "a\r\nb", "\n", "\r", "a\0b", "\0", "ok"]
retries = Any[nothing, -1, 0, 7, typemin(Int), Int8(-3), UInt8(200), true, big(2)^70, -big(2)^70]
diffs = Any[]
cases = 0
for e in vcat(nothing, bad_lines), i in vcat(nothing, bad_lines), r in retries
    cases += 1
    ours = refusal(() -> Nitro.SSEEvent("d"; event = e, id = i, retry = r))
    theirs = refusal(() -> HTTP.SSEEvent("d"; event = e, id = i, retry = r))
    ours == theirs || push!(diffs, (e, i, r, ours, theirs))
end
@test isempty(diffs)
isempty(diffs) || @show first(diffs, 5)
@test cases == 9 * 9 * length(retries)
# Some cells build and some are refused, on both sides.
@test refusal(() -> Nitro.SSEEvent("d"; event = "a\rb")) !== nothing
@test refusal(() -> Nitro.SSEEvent("d"; id = "ok", retry = 0)) === nothing
# The positional constructor validates too: no event with a line break in `event` or `id` can exist.
@test_throws ArgumentError Nitro.SSEEvent("d", "a\nb", nothing, nothing)
@test_throws ArgumentError Nitro.SSEEvent("d", nothing, "a\0b", nothing)
@test_throws ArgumentError Nitro.SSEEvent("d", nothing, nothing, -1)
# No `fields`: the parsed fields of an event a client received, which a server never reads.
@test fieldnames(Nitro.SSEEvent) == (:data, :event, :id, :retry)
end

@testitem "SSE: max_len and a closed stream answer as HTTP.jl's (#1049 step 4)" tags=[:core] setup=[NitroCommon, SSECorpus] begin
using Test
using HTTP
using Nitro
# An event over `max_len` is refused with HTTP.jl's message, and the stream stays usable.
for (S, E) in ((Nitro.Res.SSEStream, Nitro.SSEEvent), (HTTP.SSEStream, HTTP.SSEEvent))
    s = S(; max_len = 16)
    err = try write(s, E("x"^64)); nothing catch e; e end
    @test err isa ArgumentError && err.msg == "serialized SSE event exceeds max_len"
    @test write(s, E("ok")) == length("data: ok\n\n")
    close(s)
end
@test_throws ArgumentError Nitro.Res.SSEStream(; max_len = 0)
# A write to a closed stream is an `IOError` on both sides, which `_run_sse_producer` reads as the
# client having gone (`_is_closed_stream_error`).
for (S, E) in ((Nitro.Res.SSEStream, Nitro.SSEEvent), (HTTP.SSEStream, HTTP.SSEEvent))
    s = S()
    close(s)
    err = try write(s, E("late")); nothing catch e; e end
    @test err isa Base.IOError
    @test Nitro.Res._is_closed_stream_error(err)
end
# CLOSED and DRAINED are different states (the HTTP.jl contract row this replaces, #160): what was
# written before the close is still read, and only then does the read report the end.
s = Nitro.Res.SSEStream()
write(s, Nitro.SSEEvent("pending"))
close(s)
@test Nitro.Core.Messages.body_closed(s)
buf = Vector{UInt8}(undef, 1024)
n = Nitro.Core.Messages.body_read!(s, buf)
@test String(buf[1:n]) == "data: pending\n\n"
@test Nitro.Core.Messages.body_read!(s, buf) == 0
end

@testitem "SSE: Res.sse's response is HTTP.jl's sse_stream's, with Nitro's header (#1049 step 4)" tags=[:core] setup=[NitroCommon] begin
using Test
using HTTP
using Nitro
req = Nitro.Request("GET", "/events")
ours = Nitro.Res.sse(req)
theirs = HTTP.sse_stream(200)
try
    @test ours.body isa Nitro.Res.SSEStream
    @test ours.status == theirs.status && ours.content_length == theirs.content_length == -1
    @test collect(ours.headers) == vcat(collect(theirs.headers), ["X-Accel-Buffering" => "no"])
    @test (ours.proto_major, ours.proto_minor, ours.reason) == (theirs.proto_major, theirs.proto_minor, theirs.reason)
    # Caller headers apply last and replace a default of the same name.
    custom = Nitro.Res.sse(req; status = 201, headers = ["Cache-Control" => "no-store", "X-A" => "1"])
    @test custom.status == 201
    @test Nitro.header(custom, "Cache-Control") == "no-store" && Nitro.header(custom, "X-A") == "1"
    close(custom.body)
finally
    close(ours.body)
    close(theirs.body)
end
end
