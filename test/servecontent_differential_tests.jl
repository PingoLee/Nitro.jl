# `Res._servecontent` (src/core/filebody.jl), Nitro's own since #1049 step 3, against HTTP.jl 2.16's
# `HTTP.servecontent` as the oracle. It decides cache correctness for every static mount and
# `Res.file`, so a cell that disagrees is a bug in the port. Each cell compares the status, the reason,
# the headers in order (neither side sends `Date`), the length, the version and every byte of the
# body.
#
# The precondition grid crosses the request's method, its conditional headers (each value of each of
# `If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since` and `If-Range` alone, and
# two values of every pair of them together), its `Range`, the validators the response carries
# (strong or weak `ETag`, none; `Last-Modified` or none), the source (bytes or an open file) and the
# file (10 kB or empty). The type grid crosses how the `Content-Type` is decided (given, by the
# name's extension, by sniffing the content), an `IOBuffer` source, `allow_ranges` and the caller's
# own headers.

@testsetup module ServeContentGrid
using HTTP
using Nitro
using Dates

export compare_cell, Cell, precondition_cells, type_cells, MODTIME

const MODTIME = DateTime(2026, 1, 2, 3, 4, 5, 678)     # Last-Modified floors it to whole seconds
const EQUAL = Dates.format(MODTIME, dateformat"e, dd u yyyy HH:MM:SS") * " GMT"
const PAST = "Thu, 01 Jan 2026 00:00:00 GMT"
const FUTURE = "Fri, 01 Jan 2027 00:00:00 GMT"
const STRONG = "\"v1\""
const WEAK = "W/\"v1\""

const DATES = [EQUAL, PAST, FUTURE, "garbage", "Fri, 02 jan 2026 03:04:05 GMT",
               "Friday, 02-Jan-26 03:04:05 GMT", "Fri Jan  2 03:04:05 2026", "Fri, 02 Jan 2026 03:04:05 GMT\n",
               "  Fri, 02 Jan 2026 03:04:05 GMT\t", "Fri, 2 Jan 2026 03:04:05 GMT", "Fri, 32 Jan 2026 03:04:05 GMT",
               "Fri, 02-Jan-2026 03:04:05 GMT", "Fri, 02 Jan 2026 03:04:05 UTC", "Fri,02 Jan 2026 03:04:05 GMT",
               "fri, 02 Jan 2026 03:04:05 GMT", "Fri, 02 Jan 2026 24:00:00 GMT", "Fri, 02 Jan 2026 3:04:05 GMT"]
const TAGS = [STRONG, WEAK, "\"other\"", "*", "\"a\", \"v1\"", "\"a\",W/\"v1\"", "v1", "\"v1", ", ,",
              " \"v1\" ", "\"v1\" junk", "W/\"other\", *", "\"\"", "W/"]

const HEADER_VALUES = Dict(
    "If-Match" => TAGS,
    "If-None-Match" => TAGS,
    "If-Modified-Since" => DATES,
    "If-Unmodified-Since" => DATES,
    "If-Range" => vcat([STRONG, WEAK, "\"other\""], DATES[1:5]),
)

# Two values per header for the pairs: one that holds and one that fails, for a typical response.
const PAIR_VALUES = Dict(
    "If-Match" => [STRONG, "\"other\""],
    "If-None-Match" => [STRONG, "\"other\""],
    "If-Modified-Since" => [EQUAL, PAST],
    "If-Unmodified-Since" => [EQUAL, PAST],
    "If-Range" => [STRONG, PAST],
)

function conditions()
    conds = [Pair{String, String}[]]
    for (name, values) in HEADER_VALUES, v in values
        push!(conds, [name => v])
    end
    names = sort!(collect(keys(PAIR_VALUES)))
    for i in eachindex(names), j in (i + 1):length(names), a in PAIR_VALUES[names[i]], b in PAIR_VALUES[names[j]]
        push!(conds, [names[i] => a, names[j] => b])
    end
    return conds
end

const RANGES = ["", "bytes=0-9", "bytes=10-", "bytes=-5", "bytes=-0", "bytes=-99999999", "bytes=9990-20000",
                "bytes=5-2", "bytes=99999-", "bytes=0-0,5-6", "items=0-5", "bytes=abc", "bytes=", "bytes= 3 - 8 ",
                "bytes=0-", "bytes=-1", "bytes=0-0"]

struct Cell
    method::String
    headers::Vector{Pair{String, String}}
    data::Vector{UInt8}
    source::Symbol                    # :bytes, :file or :buffer
    etag::Union{Nothing, String}
    modtime::Union{Nothing, DateTime}
    content_type::Union{Nothing, String}
    name::String
    allow_ranges::Bool
    extra::Vector{Pair{String, String}}
end

const BIG = UInt8[UInt8(i % 251) for i in 1:10_000]
const HTMLDOC = Vector{UInt8}("  <html><body>hello</body></html>")

function precondition_cells()
    cells = Cell[]
    for data in (BIG, UInt8[]), source in (:bytes, :file), method in ("GET", "HEAD", "POST"),
        (etag, modtime) in ((STRONG, MODTIME), (WEAK, MODTIME), (nothing, MODTIME), (STRONG, nothing)),
        cond in conditions(), range in RANGES
        hdrs = copy(cond)
        isempty(range) || push!(hdrs, "Range" => range)
        push!(cells, Cell(method, hdrs, data, source, etag, modtime, "application/octet-stream", "", true,
                          Pair{String, String}[]))
    end
    return cells
end

function type_cells()
    cells = Cell[]
    types = ((nothing, ""), (nothing, "page.HTML"), (nothing, "dir.v1/app.js"), (nothing, "noext"),
             (nothing, ".hidden"), (nothing, "a/b.unknown"), (nothing, "x.woff2"), (nothing, "dir.d/file"),
             ("text/plain; charset=utf-8", "page.html"))
    for data in (BIG, UInt8[], HTMLDOC), source in (:bytes, :file, :buffer), method in ("GET", "HEAD"),
        (content_type, name) in types, allow_ranges in (true, false),
        range in ("", "bytes=0-9", "bytes=99999-", "bytes=abc"),
        extra in (Pair{String, String}[], ["Cache-Control" => "max-age=60", "Content-Disposition" => "inline"])
        hdrs = isempty(range) ? Pair{String, String}[] : ["Range" => range]
        push!(cells, Cell(method, hdrs, data, source, STRONG, MODTIME, content_type, name, allow_ranges, extra))
    end
    return cells
end

# A response's body bytes, HTTP.jl's (the oracle's) or Nitro's (#1049 step 5b), a streamed one drained.
drain(read!, body) = (out = UInt8[]; buf = Vector{UInt8}(undef, 4096);
                      while (n = read!(body, buf)) > 0; append!(out, view(buf, 1:n)); end; out)
const MS = Nitro.Core.Messages
body_bytes(resp::HTTP.Response) = resp.body isa HTTP.EmptyBody ? UInt8[] : drain(HTTP.body_read!, resp.body)
body_bytes(resp::Nitro.Response) = _bytes(resp.body)
_bytes(b::String) = Vector{UInt8}(codeunits(b))
_bytes(b::Vector{UInt8}) = copy(b)
_bytes(::MS.EmptyBody) = UInt8[]
_bytes(b::MS.RangeBody) = Vector{UInt8}(b.data)
_bytes(b::MS.AbstractBody) = drain(MS.body_read!, b)

function open_source(cell::Cell, path::String)
    cell.source === :bytes && return copy(cell.data)
    cell.source === :buffer && return IOBuffer(copy(cell.data))
    return open(path)
end

cell_summary(resp) = (resp.status, resp.reason, collect(resp.headers), resp.content_length,
                 resp.proto_major, resp.proto_minor, body_bytes(resp))

"""
    compare_cell(cell, path) -> Union{Nothing, Tuple}

`nothing` when both answer the same, else both summaries. `path` holds `cell.data` for a file source.
"""
function compare_cell(cell::Cell, path::String)
    # The same request on each side: Nitro's, and HTTP.jl's for the oracle.
    req = Nitro.Request(cell.method, "/f"; headers = cell.headers)
    hreq = HTTP.Request(cell.method, "/f"; headers = cell.headers)
    theirs_src = open_source(cell, path)
    theirs = try
        r = HTTP.servecontent(hreq, theirs_src; modtime = cell.modtime, etag = cell.etag,
                              content_type = cell.content_type, name = cell.name,
                              headers = HTTP.Headers(copy(cell.extra)), allow_ranges = cell.allow_ranges)
        cell_summary(r)
    finally
        theirs_src isa IO && close(theirs_src)
    end
    ours_src = open_source(cell, path)
    ours = try
        r = Nitro.Res._servecontent(req, ours_src; modtime = cell.modtime, etag = cell.etag,
                                    content_type = cell.content_type, name = cell.name,
                                    headers = Nitro.Headers(copy(cell.extra)), allow_ranges = cell.allow_ranges)
        cell_summary(r)
    finally
        ours_src isa IO && close(ours_src)
    end
    return ours == theirs ? nothing : (ours, theirs)
end

end

@testitem "servecontent: every precondition and range answers as HTTP.servecontent (#1049 step 3)" tags=[:core] setup=[NitroCommon, ServeContentGrid] begin
using Test
dir = mktempdir()
paths = Dict(length(ServeContentGrid.BIG) => joinpath(dir, "big.bin"), 0 => joinpath(dir, "empty.bin"))
write(paths[length(ServeContentGrid.BIG)], ServeContentGrid.BIG)
write(paths[0], UInt8[])
cells = precondition_cells()
diffs = Any[]
for cell in cells
    d = compare_cell(cell, paths[length(cell.data)])
    d === nothing || push!(diffs, (cell.method, cell.headers, length(cell.data), cell.source, cell.etag,
                                   cell.modtime, d))
end
runner = isdefined(Main, :NitroTestRunner) ? getfield(Main, :NitroTestRunner) : nothing
io = runner isa Module && isdefined(runner, :report_io) ? runner.report_io() : stdout
println(io, "servecontent precondition grid: ", length(cells), " cells, ", length(diffs), " differences")
isempty(diffs) || foreach(d -> println(io, "  ", repr(d)), first(diffs, 10))
@test isempty(diffs)
end

@testitem "servecontent: every content type, source and header choice answers as HTTP.servecontent (#1049 step 3)" tags=[:core] setup=[NitroCommon, ServeContentGrid] begin
using Test
dir = mktempdir()
paths = Dict{Vector{UInt8}, String}()
for (i, data) in enumerate((ServeContentGrid.BIG, UInt8[], ServeContentGrid.HTMLDOC))
    p = joinpath(dir, "f$i.bin")
    write(p, data)
    paths[data] = p
end
cells = type_cells()
diffs = Any[]
for cell in cells
    d = compare_cell(cell, paths[cell.data])
    d === nothing || push!(diffs, (cell.method, cell.headers, length(cell.data), cell.source, cell.content_type,
                                   cell.name, cell.allow_ranges, cell.extra, d))
end
runner = isdefined(Main, :NitroTestRunner) ? getfield(Main, :NitroTestRunner) : nothing
io = runner isa Module && isdefined(runner, :report_io) ? runner.report_io() : stdout
println(io, "servecontent type grid: ", length(cells), " cells, ", length(diffs), " differences")
isempty(diffs) || foreach(d -> println(io, "  ", repr(d)), first(diffs, 10))
@test isempty(diffs)
end

@testitem "servecontent: the statuses the precondition grid reaches (#1049 step 3)" tags=[:core] setup=[NitroCommon, ServeContentGrid] begin
using Test
using HTTP
using Nitro
# The grid is not degenerate: every answer `servecontent` can give occurs in it, each many times.
counts = Dict{Int, Int}()
for cell in precondition_cells()
    cell.source === :bytes || continue
    req = Nitro.Request(cell.method, "/f"; headers = cell.headers)
    r = Nitro.Res._servecontent(req, copy(cell.data); modtime = cell.modtime, etag = cell.etag,
                                content_type = cell.content_type)
    counts[r.status] = get(counts, r.status, 0) + 1
end
@test all(s -> get(counts, s, 0) >= 100, (200, 206, 304, 412, 416))
end
