module BodyParsers

import URIs
using JSON
using Random: Random
using Dates: Dates
using UUIDs: UUID
using ..Util
import ...Messages
using ...Messages: Response, AbstractRequest, EmptyBody, RangeBody
using ..Util: TypeMemo, memoized, reset!
using ..Util: multipart_parts, MultipartTooManyParts, MultipartMalformed, MultipartHeaderTooLarge
using ...Errors: is_unrecoverable, ValidationError, SpoolFault
using ...Constants: field_cap, json_field_cap, DEFAULT_MAX_JSON_FIELDS, body_mode, BODY_ORDINARY,
    BODY_ON_CONNECTION, BODY_IN_MEMORY, streamed_multipart, claim_streamed_fields!

export text, binary, json, formdata, multipart, FormFile

# ── An uploaded file's bytes on disk (#1026) ─────────────────────────────────────────────────────

const _SPOOL_PRESENT = 0x00   # the request owns the file and removes it when it ends
const _SPOOL_MOVING = 0x01    # an `mv` is running
const _SPOOL_KEPT = 0x02      # the application's, by `mv`
const _SPOOL_REMOVED = 0x03
const _SPOOL_ORPHANED = 0x04  # the request ended during an `mv`, which removes the file if it fails

# One file part held in a spool file. `mv` and the request's cleanup can run on two tasks (a forced
# `terminate` does not wait for a handler), so each claims the file by a compare-and-swap on `state`.
mutable struct SpoolFile
    @atomic path::String
    size::Int64
    @atomic state::UInt8
end
SpoolFile(path::String, size::Int64) = SpoolFile(path, size, _SPOOL_PRESENT)

# The path is the server's business, and an error record would carry it to a log.
Base.show(io::IO, s::SpoolFile) = print(io, "SpoolFile(", s.size, " bytes)")

# Remove the file unless `mv` took it. Never throws: the request is over, and there is no one to
# answer. `false` when a file the request still owned could not be removed.
function _release_spool!(s::SpoolFile)::Bool
    if !(@atomicreplace s.state _SPOOL_PRESENT => _SPOOL_REMOVED).success
        # An `mv` that fails between these two lines puts it back to present: hence the second try.
        (@atomicreplace s.state _SPOOL_MOVING => _SPOOL_ORPHANED).success && return true
        (@atomicreplace s.state _SPOOL_PRESENT => _SPOOL_REMOVED).success || return true
    end
    return _remove_spool!(s)
end

# After an `mv` that failed: the file is the request's again, which removes it when it ends; or, if it
# ended meanwhile, it is removed here.
function _unmove_spool!(s::SpoolFile)::Nothing
    (@atomicreplace s.state _SPOOL_MOVING => _SPOOL_PRESENT).success && return nothing
    @atomic s.state = _SPOOL_REMOVED
    _remove_spool!(s)
    return nothing
end

_spool_owned(s::SpoolFile)::Bool = (@atomic s.state) in (_SPOOL_PRESENT, _SPOOL_MOVING)

function _remove_spool!(s::SpoolFile)::Bool
    try
        rm(@atomic(s.path); force = true)
        return true
    catch e
        is_unrecoverable(e) && rethrow()
        return false
    end
end

# Where one server run puts its spool files (#1026): a directory of its own under
# `serve(spool_dir = …)`, `0700`, made when the first file needs it and removed when the run ends. A
# directory of its own because the one above it is usually shared (`/tmp`).
mutable struct SpoolDir
    const root::String       # "" for `tempdir()`
    const lock::ReentrantLock
    path::String             # "" while there is none
    made::NTuple{4, UInt64}  # what `path` was when this run made it: `_spool_dir_id`
    closed::Bool
end
SpoolDir(root::AbstractString = "") = SpoolDir(String(root), ReentrantLock(), "", (UInt64(0), UInt64(0), UInt64(0), UInt64(0)), false)

_random_name(prefix::String)::String =
    string(prefix, string(rand(Random.RandomDevice(), UInt128); base = 16, pad = 32))

# A new empty file, `0600`, open for writing, and its path. Nothing of the client's is in the name.
function _create_spool!(dir::SpoolDir)::Tuple{Base.Filesystem.File, SpoolFile}
    lock(dir.lock)
    try
        dir.closed && throw(SpoolFault("the server has stopped"))
        # A cleaner of temporary files may have removed the directory, and anyone who can write above it
        # may have made another under its name. That one is not used, or removed.
        isempty(dir.path) || _spool_dir_id(dir.path) == dir.made || (dir.path = "")
        try
            return _create_spool_in!(dir)
        catch e
            (e isa Base.IOError && e.code == Base.UV_ENOENT && !isempty(dir.path)) || rethrow()
        end
        # A cleaner of temporary files removed the directory while the server ran.
        dir.path = ""
        return _create_spool_in!(dir)
    catch e
        e isa Base.IOError || rethrow()
        throw(_spool_fault(e))
    finally
        unlock(dir.lock)
    end
end

# Device, inode, owner and file type, of the name itself and not of what a link there points to. The type
# because a file system gives a freed inode to the next file made.
function _spool_dir_id(path::String)::NTuple{4, UInt64}
    s = lstat(path)
    return UInt64(s.device), UInt64(s.inode), UInt64(s.uid), UInt64(s.mode & 0o170000)
end

function _create_spool_in!(dir::SpoolDir)::Tuple{Base.Filesystem.File, SpoolFile}
    if isempty(dir.path)
        path = joinpath(isempty(dir.root) ? tempdir() : dir.root, _random_name("nitro-spool-"))
        mkdir(path; mode = 0o700)
        dir.made = _spool_dir_id(path)
        dir.path = path
    end
    path = joinpath(dir.path, _random_name("part-"))
    return Base.Filesystem.open(path, _CREATE_NEW, 0o600), SpoolFile(path, Int64(0))
end

# The code only: the message holds the path. Off thread 1 Julia's file write reports every failure as
# `-1`, which reads as EPERM, so a full disk would be logged as a permission problem: no code then.
_spool_fault(e::Base.IOError)::SpoolFault = SpoolFault(
    "an uploaded file could not be written to the spool directory " *
    (e.code == Base.UV_EPERM ? "(is the disk full?)" : "($(Base.uverrorname(e.code)))"))

# The run is over: no more files, and the ones left go with the directory. Never throws.
function _close_spool_dir!(dir::SpoolDir)::Nothing
    lock(dir.lock)
    try
        dir.closed = true
        isempty(dir.path) && return nothing
        # Only the one this run made (`_create_spool!`).
        _spool_dir_id(dir.path) == dir.made && rm(dir.path; recursive = true, force = true)
        dir.path = ""
    catch e
        is_unrecoverable(e) && rethrow()
        @warn "Nitro: the server's spool directory could not be removed" error = nameof(typeof(e))
    finally
        unlock(dir.lock)
    end
    return nothing
end

"""
    FormFile
    FormFile(name, filename, content_type, data)

One file uploaded in a `multipart/form-data` request.

- `name::String`: the form field's name
- `filename::String`: the name the client gave the file. **Never use it as a path**
- `content_type::String`: the MIME type the client declared (e.g. `"application/octet-stream"`)
- `data::Vector{UInt8}`: the bytes, for a file held in memory. Treat them as read-only

A file is held in memory or on disk. These work on both, so prefer them to `data`, which throws an
`ArgumentError` on a file held on disk:

- `filesize(f)`: its size in bytes
- `open(f)`, `open(fn, f)`: a readable stream over its bytes
- `read(f)`, `read(f, String)`: a copy of its bytes
- `mv(f, dest; force = false)`: keep the file, at `dest`

**A file on disk belongs to the request and is removed when the request ends.** `mv` it to keep it,
and do so before handing its path to a background job. `mv` works across file systems, and `dest`
never holds part of a file. It throws when `dest` exists, unless `force = true`, and always when
`dest` is a directory. The file it leaves is readable and writable by its owner only (`0600`).
A file on disk moves once; `open` and `read` then read it where it went.

Displaying a `FormFile` prints neither its content nor where it is.
"""
struct FormFile
    name::String
    filename::String
    content_type::String
    bytes::Vector{UInt8}                 # empty when `spool` holds the file
    spool::Union{Nothing, SpoolFile}
end
FormFile(name, filename, content_type, data) = FormFile(name, filename, content_type, data, nothing)

@inline function Base.getproperty(f::FormFile, field::Symbol)
    field === :data || return getfield(f, field)
    getfield(f, :spool) === nothing || _throw_no_data()
    return getfield(f, :bytes)
end
Base.propertynames(::FormFile, private::Bool = false) =
    private ? (:name, :filename, :content_type, :data, :bytes, :spool) : (:name, :filename, :content_type, :data)

# An empty vector instead would lose the upload without a word.
@noinline _throw_no_data() = throw(ArgumentError(
    "this uploaded file is on disk, so it has no `data`: use `read(f)` for its bytes, `open(f)` to " *
    "stream them, or `mv(f, dest)` to keep the file"))
@noinline _throw_spool_gone() = throw(ArgumentError(
    "this uploaded file is gone: a file on disk is removed when its request ends. `mv(f, dest)` it " *
    "in the handler to keep it"))

function Base.show(io::IO, f::FormFile)
    print(io, "FormFile(", repr(f.name), ", ", repr(f.filename), ", ", repr(f.content_type), ", ",
          filesize(f), " bytes", f.spool === nothing ? ")" : ", on disk)")
end
# Without the path of a file on disk.
JSON.lower(f::FormFile) = f.spool === nothing ?
    (; name = f.name, filename = f.filename, content_type = f.content_type, data = f.bytes) :
    (; name = f.name, filename = f.filename, content_type = f.content_type, size = filesize(f))

function Base.filesize(f::FormFile)::Int64
    spool = f.spool
    return spool === nothing ? Int64(length(f.bytes)) : spool.size
end

function Base.open(f::FormFile)::Union{IOBuffer, IOStream}
    spool = f.spool
    spool === nothing && return IOBuffer(f.bytes)
    path = _spool_path(spool)
    return open(path, "r")
end

function Base.read(f::FormFile)::Vector{UInt8}
    spool = f.spool
    spool === nothing && return copy(f.bytes)
    path = _spool_path(spool)
    return read(path)
end
Base.read(f::FormFile, ::Type{String})::String = String(read(f))

# Checked here, so a missing file is this error and not a `SystemError` with the path in it.
function _spool_path(spool::SpoolFile)::String
    path = @atomic spool.path
    ((@atomic spool.state) == _SPOOL_REMOVED || !isfile(path)) && _throw_spool_gone()
    return path
end

function Base.mv(f::FormFile, dest::AbstractString; force::Bool = false)::String
    target = String(dest)
    isdir(target) && throw(ArgumentError("mv(f, dest): the destination is a directory; name the file to create in it"))
    spool = f.spool
    if spool === nothing
        _place_file(target, force, length(f.bytes)) do io
            write(io, f.bytes)
        end
        return target
    end
    state = (@atomicreplace spool.state _SPOOL_PRESENT => _SPOOL_MOVING).old
    state == _SPOOL_REMOVED && _throw_spool_gone()
    state == _SPOOL_PRESENT || throw(ArgumentError("this uploaded file has already been moved"))
    try
        source = @atomic spool.path
        isfile(source) || _throw_spool_gone()
        _move_file(source, target, force)
        @atomic spool.path = abspath(target)
        @atomic spool.state = _SPOOL_KEPT
    catch e
        _unmove_spool!(spool)
        # The system's own messages name the spool file.
        e isa Base.IOError && throw(Base.IOError("mv(f, dest): $(Base.uverrorname(e.code))", e.code))
        e isa SystemError && throw(SystemError("mv(f, dest)", e.errnum))
        rethrow()
    end
    return target
end

# Windows refuses a rename while anything has either name open, if only for a moment: another `mv` that
# finds the name taken, a virus scanner, an indexer. So it is tried again there, for half a second.
function _rename(source::String, target::String)::Nothing
    tries = Sys.iswindows() ? 50 : 1
    while true
        try
            Base.Filesystem.rename(source, target)
            return nothing
        catch e
            tries -= 1
            tries > 0 && e isa Base.IOError && e.code in (Base.UV_EACCES, Base.UV_EPERM, Base.UV_EBUSY) || rethrow()
        end
        sleep(0.01)
    end
end

# `rename`, or a copy when the two are on different file systems.
function _move_file(source::String, target::String, force::Bool)::Nothing
    force || _reserve_file(target)
    try
        _rename(source, target)
        return nothing
    catch e
        force || rm(target; force = true)
        (e isa Base.IOError && e.code == Base.UV_EXDEV) || rethrow()
    end
    open(source, "r") do from
        _place_file(target, force, filesize(from)) do io
            write(io, from)
        end
    end
    rm(source; force = true)
    return nothing
end

# Create `target` with what `fill(io)` writes. Written beside it under another name and then renamed,
# so a failure or a crash halfway leaves no partial file at `target`. The size is checked because a
# write to an `IOStream` on a full disk returns a short count and does not throw.
function _place_file(fill::F, target::String, force::Bool, size::Integer)::Nothing where {F}
    force || _reserve_file(target)
    part = string(target, ".", string(rand(Random.RandomDevice(), UInt64); base = 16, pad = 16), ".part")
    try
        _create_file(part)
        open(fill, part, "r+")
        filesize(part) == size || error("mv(f, dest): the file could not be written whole; is the disk full?")
        _rename(part, target)
    catch
        rm(part; force = true)
        force || rm(target; force = true)
        rethrow()
    end
    return nothing
end

# Create the empty file, `0600`, failing if anything is there, a dangling link included.
_create_file(path::String)::Nothing =
    close(Base.Filesystem.open(path, _CREATE_NEW, 0o600))
const _CREATE_NEW = Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL | Base.Filesystem.JL_O_WRONLY

# Claim a destination that must not exist: creating it is the check, so two moves to one name
# cannot both pass it.
function _reserve_file(target::String)::Nothing
    try
        _create_file(target)
    catch e
        (e isa Base.IOError && e.code == Base.UV_EEXIST) || rethrow()
        throw(ArgumentError("mv(f, dest): the destination exists; pass `force = true` to replace it"))
    end
    return nothing
end

const EMPTY_FORM_DATA = Dict{String,String}()

# ── Nitro's read style for typed client JSON (#306) ─────────────────────────────
#
# Julia never frees an interned `Symbol`, so building one from a client string is unbounded,
# unauthenticated memory growth. JSON.jl's default style does exactly that for two field types:
# `StructUtils.lift(::Type{Symbol}, x) = Symbol(x)`, and `lift(::Type{<:Enum}, x)` interns the
# string *before* looking it up, so even an invalid enum name stays in memory for good. Every
# typed parse of client input -- `Json{T}`, `json(req, T)`, `parseparam`'s JSON fallback, the
# struct binder behind `Query{T}`/`Form{T}`/`Header{T}`/`Path{T}`/`JsonFragment{T}` -- passes
# this style instead. JSON.jl (>= 1.5.2; the compat floor is 1.9) wraps a caller's style and
# forwards `lift` to it after turning its internal `PtrString` into a `String`, so these methods
# see a plain string and can match an enum by name without interning it.
#
# `Symbol` itself is refused at route registration (`interns_client_strings`); the `lift` method
# below is the backstop for a `Symbol` reached some other way.
const _SU = JSON.StructUtils

"""
    NitroReadStyle

The `StructUtils` style every typed parse of client JSON goes through. It differs from JSON.jl's
default in what it refuses to do with a client string: it never interns one as a `Symbol` (#306).
Not part of the public API.
"""
struct NitroReadStyle <: _SU.StructStyle end
const NITRO_READ_STYLE = NitroReadStyle()

"""
    enum_from_string(E, s) :: E

The member of enum `E` whose name is `s`, found by comparing names rather than by building
`Symbol(s)`, so an unknown name is not interned. `Symbol(inst)` returns the member's own name,
which is interned already. Throws an `ArgumentError` that does not repeat `s`.
"""
function enum_from_string(::Type{E}, s::AbstractString) :: E where {E<:Enum}
    for inst in instances(E)
        String(Symbol(inst)) == s && return inst
    end
    throw(ArgumentError("not a valid $E name"))
end

_SU.lift(st::NitroReadStyle, ::Type{E}, x::AbstractString) where {E<:Enum} =
    (enum_from_string(E, x), _SU.defaultstate(st))
_SU.lift(st::NitroReadStyle, ::Type{E}, x::Integer) where {E<:Enum} =
    (E(x), _SU.defaultstate(st))

const _SYMBOL_REFUSED = "Nitro never builds a Symbol from request input (#306); declare an @enum, or a String checked against an allow-list"
_SU.lift(::NitroReadStyle, ::Type{Symbol}, x) = throw(ArgumentError(_SYMBOL_REFUSED))
_SU.liftkey(::NitroReadStyle, ::Type{Symbol}, x) = throw(ArgumentError(_SYMBOL_REFUSED))

# A float field must receive a finite value (#327). JSON itself has no NaN or Infinity, but it has
# no size limit either: JSON.jl reads `1e999`, or a 400-digit integer, as a `BigFloat`/`BigInt`,
# and converting that to a `Float64` field is `Inf`. Since JSON.jl 1.12 a `Float32`/`Float16`
# field reads the number at its own precision instead, so it arrives here already `Inf` -- the
# same check refuses it. The `Union` bound also covers a
# `Nullable{Float64}` field, which is lifted with its union type, not the float alone.
#
# Base's own float types only, not every `AbstractFloat`: an app's `StructUtils.lift(::StructStyle,
# ::Type{MyFloat}, x)` for its own float type would otherwise be ambiguous with this method, and
# every request binding that field would fail.
function _SU.lift(st::NitroReadStyle, ::Type{T}, x::Real) where {T <: Union{Base.IEEEFloat, BigFloat, Nothing, Missing}}
    value, state = @invoke _SU.lift(st::_SU.StructStyle, T::Type, x::Any)
    value isa AbstractFloat && !isfinite(value) && throw(ArgumentError("not a finite number"))
    return value, state
end

# An array of two or more dimensions has one shape, and nested JSON arrays need not: every row must have the
# length of the first, at each depth, and a row must be an array. StructUtils takes the shape from the first row
# alone, so `[[1,2],[3]]` is refused here, before the array is made. The size of what is made then follows from
# the elements the client sent. A list of lists (`Vector{Vector{T}}`) takes rows of any length.
#
# JSON.jl wraps a caller's style in its own and forwards `lift` to it, not this function, so the wrapped form is named
# too: `Json{T}` arrives as that, and verified claims (`claims_bind`) as `NitroReadStyle` itself. Neither name is
# public in JSON.jl or StructUtils; `test/json_rows_tests.jl` fails if one of them stops being the way in.
const _ClientReadStyle = Union{NitroReadStyle, JSON.JSONReadStyle{<:Any, <:Any, NitroReadStyle}}

function _SU.makearray(st::_ClientReadStyle, ::Type{T}, source) where {T <: AbstractArray}
    _SU.fixedsizearray(st, T) && ndims(T) > 1 && _check_rows(st, T, source)
    return @invoke _SU.makearray(st::Any, T::Type, source::Any)
end

function _check_rows(st, ::Type{T}, source)::Nothing where {T}
    _SU.arraylike(st, source) || _throw_uneven_rows()
    dims = _SU.discover_dims(st, T, source)
    length(dims) == ndims(T) || _throw_uneven_rows()
    _walk_rows(st, source, dims)
    return nothing
end

# `dims` is in Julia's order, the innermost length first. Returns what `applyeach` does, the position after the
# array in a JSON body, which the walk of the array around it goes on from.
function _walk_rows(st, source, dims::NTuple{N, Int}) where {N}
    seen = Ref(0)
    after = _SU.applyeach(st, source) do _, row
        seen[] += 1
        N == 1 && return nothing
        _SU.arraylike(st, row) || _throw_uneven_rows()
        return _walk_rows(st, row, Base.front(dims))
    end
    seen[] == last(dims) || _throw_uneven_rows()
    return after
end

@noinline _throw_uneven_rows() = throw(ArgumentError("expected nested arrays whose rows all have the same length"))

"""
    interns_client_strings(T) :: Bool

Whether binding request input to `T` could build a `Symbol` from a client string (#306): `T` is
`Symbol`, or contains one anywhere a value is read into -- a `Union` member, an element, key or
value type, a tuple slot, a struct field. A dictionary keyed by an enum counts too: JSON.jl lifts
dictionary keys with its own conversion, which interns an enum name before looking it up.

Route registration refuses such a parameter, and `json(req, T)` refuses such a `T`. An enum
*value* is fine: every Nitro path matches it by name without interning.
"""
interns_client_strings(@nospecialize(T)) :: Bool = _interns(T, Base.IdSet{Any}())

# `json(req, T)` asks once per request, and the walk allocates and costs tens of microseconds --
# more than parsing a small body. So it is memoized per type, in a `TypeMemo` whose reads take no
# lock (#498): behind one process-wide lock, every `json(req, T)` request on every thread would
# queue to read an answer that never changes.
#
# The memo's world-counter key is needed here too, not only for `hasmethod`: the walk calls
# `keytype`, `valtype` and `eltype`, which an app's own `AbstractDict` or `AbstractArray` type may
# define as methods, so a method defined later can change the answer. The memo files each answer
# under the newest world, so a miss walks in the newest world too (`invokelatest`): a caller still
# running in an older one would otherwise store that world's answer for every newer caller.
# `hasmethod` needs no such step; it asks about the newest world by default.
const INTERNS_CLIENT_STRINGS = TypeMemo()
__init__() = reset!(INTERNS_CLIENT_STRINGS)
interns_client_strings_cached(::Type{T}) where {T} =
    memoized(_interns_in_latest_world, INTERNS_CLIENT_STRINGS, T)
_interns_in_latest_world(@nospecialize(T)) :: Bool = Base.invokelatest(interns_client_strings, T)

function _interns(@nospecialize(T), seen::Base.IdSet{Any}) :: Bool
    T === Symbol && return true
    T === Any && return false
    T isa TypeVar && return _interns(T.ub, seen)
    T isa UnionAll && return _interns(Base.unwrap_unionall(T), seen)
    T isa Union && return _interns(T.a, seen) || _interns(T.b, seen)
    T isa DataType || return false
    T in seen && return false
    push!(seen, T)
    # An unwrapped `UnionAll` (`Vector` -> `Array{T,1}`) still has free type variables, which
    # `eltype`/`fieldtypes` cannot resolve; its parameters (each a `TypeVar` bound) can be.
    Base.has_free_typevars(T) &&
        return any(p -> (p isa Type || p isa TypeVar) && _interns(p, seen), T.parameters)
    # Values of these types are parsed or matched without ever building a Symbol.
    T <: Union{Number, AbstractString, AbstractChar, Enum, Dates.TimeType, UUID, Regex, Nothing, Missing} &&
        return false
    if T <: AbstractDict
        K, V = keytype(T), valtype(T)
        (K isa Type && K <: Enum) && return true
        return _interns(K, seen) || _interns(V, seen)
    end
    T <: Union{AbstractArray, AbstractSet} && return _interns(eltype(T), seen)
    T <: Tuple && return any(t -> _interns(Base.unwrapva(t), seen), T.parameters)
    isstructtype(T) || return false
    return any(t -> _interns(t, seen), fieldtypes(T))
end

"""
    binds_from_text(T) :: Bool

Whether `Body{T}` can bind `T` from the raw body text (#345): `String`, `Any` (the text itself),
`Char`, `Regex`, an `@enum`, or any concrete type with a `Base.parse(::Type{T}, ::String)` method
-- numbers, `Bool`, `Date`, `UUID`, and an app's own type once it defines one. An abstract type
such as `Integer` or `Real` does not qualify: `parse` cannot build one. A `Union` qualifies
when every member other than `Nothing`/`Missing` does.

A struct or container does not: `parseparam` would bind it by parsing the body as JSON whatever
its `Content-Type`, and `text/plain` is a type a cross-site page can send without a CORS
preflight -- the path #327 closed for `Json{T}`. Route registration refuses such a `Body{T}` and
points to `Json{T}`, which requires the request to declare JSON.
"""
function binds_from_text(@nospecialize(T)) :: Bool
    T === Any && return true
    if T isa Union
        members = filter(t -> t !== Nothing && t !== Missing, Base.uniontypes(T))
        return !isempty(members) && all(binds_from_text, members)
    end
    T isa Type || return false
    (T === String || T <: Union{Char, Regex, Enum}) && return true
    # Concrete only: Base declares `parse` for `Type{<:Integer}` and `Type{<:Real}`, so `hasmethod`
    # answers true for `Integer` or `Real`, whose `parse` then throws on every request.
    return isconcretetype(T) && hasmethod(parse, Tuple{Type{T}, String})
end

# A request's body is its bytes, a `Vector{UInt8}`. A response's is a `ResponseBody`: a `String` or
# bytes as given, `EmptyBody` or a `RangeBody` view, which these read too, so a test can parse a
# response a handler built. A streamed body has no bytes to read here.
#
# A VIEW of the body's bytes, never a copy (#327): the parsers read it in place and copy only what
# they hand out. With a copy per reader, `payload(req)` -- or CSRF reading the form and then the
# JSON -- makes about four transient copies: ~256 MB for one 64 MiB body.
#
# It must never reach `String(::Vector{UInt8})`: that constructor takes over the vector's memory
# and leaves the vector EMPTY, which here would erase the request body for every later reader.
# `_view_string` is the one sanctioned way to a `String`.
_body_view(::EmptyBody) = UInt8[]
_body_view(body::RangeBody) = body.data
_body_view(::Nothing) = UInt8[]
_body_view(body::AbstractVector{UInt8}) = body
_body_view(body::AbstractString) = codeunits(body)
# A streamed response body (a file, `Res.stream`, `Res.sse`) is a cursor: reading it whole here
# would consume it, so the readers refuse it by name rather than with a `MethodError` on this
# internal function (#1097).
@noinline _body_view(body::Messages.AbstractBody) = throw(ArgumentError(
    "a streamed response body ($(nameof(typeof(body)))) cannot be read whole: read it with " *
    "`Nitro.body_read!` until it returns 0, or close it with `Nitro.body_close!`"))

# The body as a `String`: no copy when it already is one (a `String` body is stored as its code
# units), otherwise exactly one. Not `String(Vector{UInt8}(bytes))`: on Julia 1.12 and 1.13 that
# copies twice, because `String(::Vector)` still copies memory not allocated for a string.
_view_string(bytes::Base.CodeUnits{UInt8, String}) = bytes.s
_view_string(bytes::DenseVector{UInt8}) = GC.@preserve bytes unsafe_string(pointer(bytes), length(bytes))
_view_string(bytes::AbstractVector{UInt8}) = String(collect(bytes))

function _request_payload(req::AbstractRequest)
    _refuse_streamed(req)
    payload = _body_view(req.body)
    return isempty(payload) ? nothing : payload
end

function _request_payload(res::Response)
    payload = _body_view(res.body)
    return isempty(payload) ? nothing : payload
end

### Media types

# The media type of a `Content-Type` value is everything before the first `;`, trimmed of SP and
# HTAB and compared case-insensitively (RFC 9110 §8.3.1: type and subtype are case-insensitive;
# parameters follow `;`).
#
# Compared in place, byte by byte, folding ASCII only (#556): building the lowercased media type as
# a `String` costs 3 allocations per check, and a body-bearing request runs several. A header value
# may carry obs-text (bytes >= 0x80) that is not valid UTF-8, and `lowercase(::String)` throws
# `InvalidCharError` on such a string -- a 500 with a logged backtrace from every JSON accessor, for
# one malformed header. Every literal compared against is lowercase ASCII, so such a byte simply
# fails to match.

# The byte range of the media type within `bytes`: empty when the value names none.
@inline function _media_type_span(bytes::AbstractVector{UInt8}) :: UnitRange{Int}
    stop = something(findfirst(==(UInt8(';')), bytes), length(bytes) + 1) - 1
    first_ = 1
    while first_ <= stop && (bytes[first_] == UInt8(' ') || bytes[first_] == UInt8('\t'))
        first_ += 1
    end
    last_ = stop
    while last_ >= first_ && (bytes[last_] == UInt8(' ') || bytes[last_] == UInt8('\t'))
        last_ -= 1
    end
    return first_:last_
end

# Whether `bytes[from:from+ncodeunits(lit)-1]` equals the lowercase ASCII `lit`, folding A-Z only.
# Callers check that the range lies inside the media-type span first. Bounds stay checked anyway:
# on a `SubString`'s code units an unchecked read past the span would read the parent string.
@inline function _ascii_folds_to(bytes::AbstractVector{UInt8}, from::Int, lit::String) :: Bool
    lb = codeunits(lit)
    for k in eachindex(lb)
        b = bytes[from + k - 1]
        (UInt8('A') <= b <= UInt8('Z') ? b + 0x20 : b) == lb[k] || return false
    end
    return true
end

# Whether the media type of `content_type` is exactly `lit` (lowercase ASCII).
function _media_type_is(content_type::AbstractString, lit::String) :: Bool
    bytes = codeunits(content_type)
    span = _media_type_span(bytes)
    return length(span) == ncodeunits(lit) && _ascii_folds_to(bytes, first(span), lit)
end

"""
    is_json_media_type(content_type) :: Bool

Whether a `Content-Type` value names JSON: `application/json`, or any `application/*+json`
(`application/problem+json`, `application/vnd.api+json`), compared case-insensitively with
parameters such as `charset` ignored. An empty value -- no `Content-Type` -- is not JSON (#327).
"""
function is_json_media_type(content_type::AbstractString) :: Bool
    bytes = codeunits(content_type)
    span = _media_type_span(bytes)
    n = length(span)
    n == 16 && return _ascii_folds_to(bytes, first(span), "application/json")
    # `application/*+json`. The prefix ends in `/` and the suffix starts with `+`, so the two can
    # never overlap: a match is at least their 17 bytes long.
    return n >= 17 && _ascii_folds_to(bytes, first(span), "application/") &&
           _ascii_folds_to(bytes, last(span) - 4, "+json")
end

"""
    is_protobuf_media_type(content_type) :: Bool

Whether a `Content-Type` value may carry a protobuf message: `application/protobuf`,
`application/x-protobuf`, `application/vnd.google.protobuf`, `application/octet-stream` (what
`protobuf(content, url)` sends), or any `application/*+proto` or `application/*+protobuf`, compared as
[`is_json_media_type`](@ref) compares. An empty value is not one (#1145).
"""
function is_protobuf_media_type(content_type::AbstractString) :: Bool
    for lit in ("application/octet-stream", "application/protobuf", "application/x-protobuf",
                "application/vnd.google.protobuf")
        _media_type_is(content_type, lit) && return true
    end
    bytes = codeunits(content_type)
    span = _media_type_span(bytes)
    n = length(span)
    # As above: the prefix and the suffix cannot overlap.
    return n >= 18 && _ascii_folds_to(bytes, first(span), "application/") &&
           (_ascii_folds_to(bytes, last(span) - 5, "+proto") ||
            (n >= 21 && _ascii_folds_to(bytes, last(span) - 8, "+protobuf")))
end

"""
    is_multipart_form_media_type(content_type) :: Bool

Whether a `Content-Type` value is `multipart/form-data`, compared case-insensitively with the
`boundary` and other parameters ignored.
"""
is_multipart_form_media_type(content_type::AbstractString) :: Bool =
    _media_type_is(content_type, "multipart/form-data")

"""
    is_form_media_type(content_type) :: Bool

Whether a request with this `Content-Type` may carry an urlencoded form: the type is
`application/x-www-form-urlencoded` (case-insensitive, parameters ignored) or there is no type at
all (#345). The absent case keeps hand-built `Request`s and untyped clients working; any
declared type other than a form -- `text/plain`, XML, HTML, JSON, multipart -- is not a form.
"""
function is_form_media_type(content_type::AbstractString) :: Bool
    bytes = codeunits(content_type)
    span = _media_type_span(bytes)
    lit = "application/x-www-form-urlencoded"
    return isempty(span) || (length(span) == ncodeunits(lit) && _ascii_folds_to(bytes, first(span), lit))
end

"""
    _multipart_boundary(content_type) :: Union{String, Nothing}

The `boundary` parameter of a `multipart/form-data` `Content-Type`, or `nothing` when the type is
not multipart or names no usable boundary (#345). Parameters may come in any order, their names
are case-insensitive, and the value may be a quoted-string (RFC 9110 §5.6.6, RFC 2046 §5.1.1).

So `multipart/form-data;boundary=x`, a `charset` before `boundary`, and `boundary="x"` are all read.
A boundary longer than 70 characters (RFC 2046's limit) is refused.
"""
function _multipart_boundary(content_type::AbstractString) :: Union{String, Nothing}
    is_multipart_form_media_type(content_type) || return nothing
    for param in Iterators.drop(eachsplit(content_type, ';'), 1)
        eq = findfirst('=', param)
        eq === nothing && continue
        name = SubString(param, firstindex(param), prevind(param, eq))
        # `_media_type_is` trims and folds ASCII only, so a name that is not valid UTF-8 cannot
        # throw here; `name` holds no `;`, so it is the whole name.
        _media_type_is(name, "boundary") || continue
        value = strip(SubString(param, nextind(param, eq)))
        if startswith(value, '"')
            # An unterminated quote -- or one cut short by a `;`, which no boundary may contain
            # (RFC 2046 §5.1.1 `bcharsnospace`) -- is not a boundary.
            (ncodeunits(value) >= 2 && endswith(value, '"')) || return nothing
            value = SubString(value, nextind(value, firstindex(value)), prevind(value, lastindex(value)))
        end
        (isempty(value) || ncodeunits(value) > 70) && return nothing
        return String(value)
    end
    return nothing
end

### Bounded JSON parsing (#314)

"""
    MAX_JSON_DEPTH

The deepest nesting of arrays and objects Nitro will hand to `JSON.parse`: **512**. A document
nested any deeper is rejected as malformed JSON before the parser sees it.

JSON.jl parses by recursive descent and has no depth option, so without this bound the depth
of a request's JSON is the depth of the parser's recursion, and a small request exhausts the
stack. Measured on a `Threads.@spawn` task -- the stack every request runs on -- with JSON 1.8.0
and Julia 1.12.7, the first depth that raises `StackOverflowError`:

| input | overflows at depth |
|---|---|
| untyped `[[[…]]]`, or unclosed `[[[…` | ~3,100 |
| untyped objects (`dicttype = Dict{String, Any}`), typed `Dict{String, Any}` | ~3,800 |
| typed `Vector{Any}` | ~3,900 |
| typed `Dict{String, JSON.JSONText}` | ~5,900 |

An unclosed `[[[…` reaches that in ~3.1 KB, which is a ~4.1 KB bearer token once base64url
encoded. Catching the overflow is not a defence: Julia reports program state as possibly
corrupted afterwards, and on some Windows hosts the process dies outright (#301). 512 leaves a
6× margin for larger stack frames (Win64, coverage builds, user types) and for the stack the
middleware chain has already used, and is far deeper than any real payload.

Internal and fixed on purpose. Every `JSON.parse` in Nitro goes through `_parse_json_bounded`,
and `test/bodyparser_tests.jl` fails if one does not. That includes the JSON the PormG
extension stores and reads back itself: session payloads, and a task's `result` and `watchers`
(#344). What the application stored is not attacker input, but reading it back recurses on
whatever task asked, often a request task. The extension also bounds what it writes, so a
value too deep to read back is refused at `set_session!`/`update_session!` or at the task's
completing write, instead of being stored unreadable. It does so twice: `_check_value_depth`
walks the Julia value **before** `JSON.json` runs, because the serializer recurses too and a
deep enough value overflows it first (#367), then `_check_json_depth` scans the text it wrote.
"""
const MAX_JSON_DEPTH = 512

@noinline _throw_json_too_deep() =
    throw(ArgumentError("JSON nesting exceeds the maximum depth of $MAX_JSON_DEPTH"))

# What `pointer` reaches as one contiguous run of bytes, which `_check_json_depth` scans 32 at a
# time. Every caller's input is one of these: a request body is a `Vector{UInt8}`, and the query,
# path, cookie and stored-row inputs are a `String` or `SubString{String}`.
const _ContiguousBytes = Union{Vector{UInt8}, Base.CodeUnits{UInt8, String},
                               Base.CodeUnits{UInt8, SubString{String}}}

"""
    _check_json_depth(bytes) -> nothing

Throw `ArgumentError` if the JSON text `bytes` nests arrays and objects deeper than
`MAX_JSON_DEPTH`. One pass, no allocation, no recursion -- it must not be able to fail
the way the parser it guards does.

It counts `[`/`{` against `]`/`}` outside string literals; inside one, `\\` skips the next byte
and `"` closes it. On any valid prefix of a JSON document that count IS the parser's recursion
depth: JSON has no comments or single-quoted strings, a `\\uXXXX` escape contains neither `"`
nor `\\`, and no byte of a multi-byte UTF-8 sequence matches an ASCII delimiter. It does not
validate anything else -- malformed input that stays shallow is left to `JSON.parse`, which
rejects it at the first bad byte. The count never goes below zero, so leading stray closers
cannot bank depth for a later run of openers. (With `jsonlines = true` the parser adds one
implicit root array, so it recurses one level deeper than the count -- immaterial at this margin.)

`ArgumentError` is what `JSON.parse` itself throws on malformed input, so a too-deep document
lands on every caller's existing "not JSON" path. The message names the limit, never the input.

With `max_keys > 0` the same pass also counts object keys -- every `:` outside a string, which in
JSON separates a key from its value and appears nowhere else -- and throws a `ValidationError`
past `max_keys` (#327). A key cap is not "malformed JSON" but a refused request, so it is a 400
everywhere rather than the "not JSON" answer the depth bound gives.

Bytes in contiguous memory -- a `Vector{UInt8}` body, or a `String`'s code units -- are scanned
32 at a time (#683); see `_json_scan_blocks`. The answer is the byte loop's, block by block, and
`test/bodyparser_tests.jl` pins the two against each other.
"""
function _check_json_depth(bytes::AbstractVector{UInt8}, max_keys::Int = 0)
    _json_scan_bytes(bytes, firstindex(bytes), lastindex(bytes), 0, 0, false, false, max_keys)
    return nothing
end

function _check_json_depth(bytes::_ContiguousBytes, max_keys::Int = 0)
    _json_scan_blocks(bytes, max_keys)
    return nothing
end

_check_json_depth(s::AbstractString, max_keys::Int = 0) = _check_json_depth(codeunits(s), max_keys)

# The scan's reference definition: one byte at a time over `bytes[lo:hi]`, from the state a
# previous stretch left, returning the state it leaves. It is the whole scan for any other
# `AbstractVector{UInt8}`, and the exact path for every block `_json_scan_blocks` cannot settle
# in bulk.
@inline function _json_scan_bytes(bytes::AbstractVector{UInt8}, lo::Int, hi::Int, depth::Int,
                                  keys::Int, instring::Bool, escaped::Bool, max_keys::Int)
    @inbounds for i in lo:hi
        b = bytes[i]
        if instring
            if escaped
                escaped = false
            elseif b == UInt8('\\')
                escaped = true
            elseif b == UInt8('"')
                instring = false
            end
        elseif b == UInt8('"')
            instring = true
        elseif b == UInt8('[') || b == UInt8('{')
            depth += 1
            depth > MAX_JSON_DEPTH && _throw_json_too_deep()
        elseif (b == UInt8(']') || b == UInt8('}')) && depth > 0
            depth -= 1
        elseif b == UInt8(':') && max_keys > 0
            keys += 1
            keys > max_keys && _throw_too_many_json_fields(max_keys)
        end
    end
    return depth, keys, instring, escaped
end

const _Bytes32 = NTuple{32, VecElement{UInt8}}

# Bit `k` set where byte `k` of `v` equals `c`: one vector compare and a movemask. Little-endian
# (every Julia target), so bit 0 is the block's first byte.
@inline function _eqmask32(v::_Bytes32, c::UInt8)
    return Base.llvmcall(("""
        define i32 @entry(<32 x i8> %v, i8 %c) #0 {
          %h = insertelement <32 x i8> poison, i8 %c, i32 0
          %s = shufflevector <32 x i8> %h, <32 x i8> poison, <32 x i32> zeroinitializer
          %m = icmp eq <32 x i8> %v, %s
          %r = bitcast <32 x i1> %m to i32
          ret i32 %r
        }
        attributes #0 = { alwaysinline }""", "entry"), UInt32, Tuple{_Bytes32, UInt8}, v, c)
end

# `v` with every byte OR-ed with `c`: with 0x20, `[`/`{` both read `{` and `]`/`}` both read `}`,
# and no other byte reads either.
@inline function _ormask32(v::_Bytes32, c::UInt8)
    return Base.llvmcall(("""
        define <32 x i8> @entry(<32 x i8> %v, i8 %c) #0 {
          %h = insertelement <32 x i8> poison, i8 %c, i32 0
          %s = shufflevector <32 x i8> %h, <32 x i8> poison, <32 x i32> zeroinitializer
          %r = or <32 x i8> %v, %s
          ret <32 x i8> %r
        }
        attributes #0 = { alwaysinline }""", "entry"), _Bytes32, Tuple{_Bytes32, UInt8}, v, c)
end

# Inclusive prefix XOR: bit `k` is the parity of the set bits at or below `k`.
@inline function _prefix_xor32(x::UInt32)
    x ⊻= x << 1
    x ⊻= x << 2
    x ⊻= x << 4
    x ⊻= x << 8
    x ⊻= x << 16
    return x
end

# The scan, 32 bytes at a time (#683). The byte loop costs about 1 ns a byte, mostly in branches
# that depend on the data; #540 measured it at 18% of an untyped `JSON.parse`.
#
# A block with no `\` and no escape carried into it is settled in bulk. With no escapes, every `"`
# toggles the string state, so the prefix XOR of the quote mask, flipped when the block starts
# inside a string, marks the bytes inside strings. Masking those out leaves the openers `o`, the
# closers `c` and the colons outside strings. Taken in any order, from a depth `d >= c` the count
# never reaches zero, so the clamp at zero never fires, and from `d + o <= MAX_JSON_DEPTH` it never
# passes the bound. Keys only grow. So when both hold and the key count stays within its cap, the
# byte loop would end the block at `d + o - c` without throwing, and that is the answer.
#
# Any other block -- one holding a `\`, one entered mid-escape, one where the count could touch
# zero or either bound -- runs the byte loop. That keeps the exact answer, including which bound a
# block crossing both throws for first. The tail under 32 bytes runs the byte loop too.
#
# The 32 bytes are read with `unsafe_load`, which asks for no alignment (Base passes 1), under
# `GC.@preserve`. Only whole blocks inside `firstindex:lastindex` are loaded.
function _json_scan_blocks(bytes::_ContiguousBytes, max_keys::Int)
    depth = 0
    keys = 0
    instring = false
    escaped = false
    key_cap = max_keys > 0 ? max_keys : typemax(Int)
    i = firstindex(bytes)
    n = lastindex(bytes)
    GC.@preserve bytes begin
        p = Ptr{_Bytes32}(pointer(bytes))
        while i + 31 <= n
            v = unsafe_load(p + (i - 1))
            if !escaped && _eqmask32(v, UInt8('\\')) == 0
                quoted = _prefix_xor32(_eqmask32(v, UInt8('"'))) ⊻ (instring ? typemax(UInt32) : UInt32(0))
                outside = ~quoted
                folded = _ormask32(v, 0x20)
                o = count_ones(_eqmask32(folded, UInt8('{')) & outside)
                c = count_ones(_eqmask32(folded, UInt8('}')) & outside)
                k = max_keys > 0 ? keys + count_ones(_eqmask32(v, UInt8(':')) & outside) : keys
                if depth >= c && depth + o <= MAX_JSON_DEPTH && k <= key_cap
                    depth += o - c
                    keys = k
                    instring = (quoted >> 31) != 0
                    i += 32
                    continue
                end
            end
            depth, keys, instring, escaped =
                _json_scan_bytes(bytes, i, i + 31, depth, keys, instring, escaped, max_keys)
            i += 32
        end
    end
    _json_scan_bytes(bytes, i, n, depth, keys, instring, escaped, max_keys)
    return nothing
end

# The values `JSON.json` writes without recursing, tested in the order its writer (`JSON.json!`)
# tests them, ahead of the container test. `Bool <: Number`. A `JSONText` is written verbatim, so
# its depth is its text's, which only the post-serialization scan can see.
@inline _json_leaf(x) = x isa AbstractString || x isa Number || x === nothing ||
                        x isa JSON.JSONText || x isa JSON.Null || x isa JSON.Omit

@inline _json_container(style, x) = JSON.StructUtils.dictlike(style, x) ||
                                    JSON.StructUtils.arraylike(style, x) ||
                                    JSON.StructUtils.structlike(style, x)

# Containers whose every element lowers to a leaf, so the walk can skip enumerating them: without
# this a million-element `Vector{Float64}` result is a million closure calls that add no depth.
#
# A CLOSED list of concrete types, never an abstract one like `Number`, because the shortcut
# judges the element TYPE without lowering an element. `Number` would be wrong both ways (#367):
# JSON.jl lowers `Complex` to `(re=, im=)` and `Rational` to `(num=, den=)`, and an app's own
# `Number` can lower to anything. `[1+2im]` would measure 1 where the writer writes 2, and a
# `Vector{<:Number}` whose `JSON.lower` returns a deep payload would skip the bound entirely. By
# dispatch on the type parameter rather than an `isa` against a `UnionAll`: that runtime subtype
# query on every node would be the walk's hottest line.
const _JSONLeafType = Union{Bool, Base.BitInteger, Base.IEEEFloat, BigInt, BigFloat,
                            String, SubString{String}, Nothing, Missing, Symbol}
_flat_json_container(x) = false
_flat_json_container(::AbstractArray{T}) where {T} = T <: _JSONLeafType
_flat_json_container(::AbstractSet{T}) where {T} = T <: _JSONLeafType
_flat_json_container(::AbstractDict{K, V}) where {K, V} = V <: _JSONLeafType

"""
    _check_value_depth(value) -> Int

Throw the same `ArgumentError` as `_check_json_depth` if `JSON.json(value)` would nest arrays and
objects deeper than `MAX_JSON_DEPTH`; otherwise return the depth it would write (`0` for a bare
scalar). Decided **before** serializing, by walking the Julia
value, because `JSON.json` recurses once per level and a value deep enough overflows it before
any scan of its output can run (#367). Only the application can build such a value (request JSON
stops at 512, #314), so this is a robustness bound on a store's write path, not an input check.

Non-recursive: an explicit stack, so the walk cannot fail the way the serializer it guards
does. It mirrors the writer rather than approximating it, so the depth it measures is the depth
`JSON.json` writes:

- every value is lowered with `StructUtils.lower(JSONWriteStyle(), ·)` first, exactly as the
  writer does, so an app's own `JSON.lower` method is honoured and nothing is counted twice;
- the leaves are the writer's leaves (`_json_leaf`), tested first, as it tests them;
- a container is what the writer writes as one — `dictlike || arraylike || structlike` — and
  its children are what `StructUtils.applyeach` hands the writer, already lowered;
- a **mutable** child already on the path from the root is a circular reference, which the
  writer writes as `null`, so it is a leaf here too. The root is on that path whether mutable or
  not, as it is in the writer's ancestor stack.

`test/bodyparser_tests.jl` pins the mirror against `JSON.json`'s actual output for a corpus of
shapes — that is what the returned depth is for — so a JSON.jl release that changes the
dispatch fails there rather than here.

The post-serialization `_check_json_depth` stays as the store's final word: a `JSONText` is
written verbatim and only a scan of the text sees its depth. It also covers the one way the
walk can UNDER-measure: every value is lowered twice per write, once here and once by the
serializer, so an app `JSON.lower` that is not deterministic can hand the walk a different
structure than the one written. (The walk can also over-measure, under a style that omits empty
or null members, which only ever errs toward refusing.)
"""
function _check_value_depth(value)
    style = JSON.JSONWriteStyle()
    root = JSON.StructUtils.lower(style, value)
    _json_leaf(root) && return 0
    _json_container(style, root) || return 0

    # A frame is `(value, depth)`. `depth == 0` is an EXIT marker: the mutable container entered
    # above it has had its whole subtree walked, so it leaves the ancestor path.
    ancestors = Any[root]
    stack = Tuple{Any, Int}[(root, 1)]
    children = Any[]
    collect_child = function (_, v)
        (_json_leaf(v) || !_json_container(style, v)) && return nothing
        # The writer's circular-reference rule: `null`, so nothing below it is written.
        ismutable(v) && any(a -> a === v, ancestors) && return nothing
        push!(children, v)
        return nothing
    end

    deepest = 0
    while !isempty(stack)
        x, depth = pop!(stack)
        if depth == 0
            pop!(ancestors)
            continue
        end
        depth > MAX_JSON_DEPTH && _throw_json_too_deep()
        deepest = max(deepest, depth)
        _flat_json_container(x) && continue
        x === root || !ismutable(x) || push!(ancestors, x)
        x === root || !ismutable(x) || push!(stack, (nothing, 0))
        empty!(children)
        JSON.StructUtils.applyeach(style, collect_child, x)
        for child in children
            push!(stack, (child, depth + 1))
        end
    end
    return deepest
end

# Stored JSON -- a session payload, a task's `result`, a named job's arguments (#514) -- is read
# back through the same 512-level bound as request JSON (#344). What the application stored is
# not attacker input, but reading it back recurses once per level on whatever task asked, often a
# request task (`get_task_info` from a handler, the session read in middleware), and #301 showed
# an overflow there can take a Windows process down rather than raise.
#
# Bounding only the read would make a value stored deeper than the bound permanently
# unreadable: the session would silently reset on every request, the task info would error on
# every read. So the WRITE refuses it instead, while the caller can still see why, before any row
# is touched. It lives here rather than in the PormG extension because the Workers named-job
# submit serializes its arguments through it too, whatever the store: one write path, so the
# arguments a consumer process reads were bounded exactly like a stored result.
#
# Twice, and the order is the point. `JSON.json` recurses once per level, so a value deep enough
# to overflow it -- thousands of levels, which only the app can build, since request JSON stops
# at 512 -- would raise `StackOverflowError` from inside the serializer before any check of its
# output could run (#367). `_check_value_depth` walks the VALUE first, non-recursively and
# mirroring the writer, and refuses it with the same `ArgumentError`. The scan of the text stays
# as the final word: a `JSONText` is written verbatim, and only the text shows its depth.
function _json_for_storage(value)::String
    _check_value_depth(value)
    serialized = JSON.json(value)
    _check_json_depth(serialized)
    return serialized
end

# The field cap (#327): one message for every source, naming the source, the cap and the setting
# that raises it -- never a key, which is client input. The client sees only the generic 400; the
# message is for the server's log and for an app that catches the `ValidationError`.
@noinline _throw_too_many_fields(source::String, cap::Int) =
    throw(ValidationError("$source has more than $cap fields; raise the cap with " *
                          "`serve(max_fields = …)` (0 is unlimited)"))
# A JSON document's own cap and setting (#1101).
@noinline _throw_too_many_json_fields(cap::Int) =
    throw(ValidationError("The JSON document has more than $cap fields; raise the cap with " *
                          "`serve(max_json_fields = …)` (0 is unlimited)"))


"""
    _check_field_count(s, source, cap) -> nothing

Throw a `ValidationError` if the `&`-separated string `s` (a query string or an urlencoded form
body) holds more non-empty fields than `cap`, the request's (`field_cap(req)`, #327, #1073). Counted
before the fields are parsed into a `Dict`, whose string hashing a client choosing its own keys
can collide. Stops counting at the first field past the cap.
"""
function _check_field_count(s::AbstractString, source::String, cap::Int64)
    cap > 0 || return nothing
    n = 0
    for field in eachsplit(s, '&')
        isempty(field) && continue
        n += 1
        n > cap && _throw_too_many_fields(source, cap)
    end
    return nothing
end

# How much of a client-supplied field NAME may be echoed into a `ValidationError.msg`, which is
# reachable from the `@debug` line in `handlerequest` (#72).
const MAX_FIELD_NAME_REPORT = 64

"""
    _check_fields_utf8(fields, source) -> nothing

Throw a `ValidationError` naming `source` (`"query parameter"`, `"form field"`) and the field when a
percent-decoded key or value is not valid UTF-8. The value is never in the message, and neither is a key that
is not valid UTF-8 (#1203).
"""
function _check_fields_utf8(fields::Dict{String,String}, source::String)
    for (k, v) in fields
        isvalid(v) && isvalid(k) && continue
        _throw_field_utf8(source, k)
    end
    return nothing
end

# #132: unlike a path parameter, whose name the ROUTE declares, this key is percent-decoded client
# input -- and `.msg` is on a log path (`@debug "Request rejected (400 Bad Request)"
# message=error.msg`). Interpolating it raw would let `?a%0AFAKE=%80` put a literal newline into a
# log field.
#
# A key that is itself not valid UTF-8 is described and never quoted, not even escaped: its bytes are
# client input that names no field of the app.
#
# `repr` for the others: a control character IS valid UTF-8, so the check above leaves the newline.
# `repr` escapes control characters, which makes the escaping a
# property of this boundary rather than of whichever logger the app happened to install --
# `ConsoleLogger` escapes through `show` today, a structured JSON logger interpolating the value need
# not. The cap bounds how much one request can write into one log line; a key that long is not a
# useful diagnostic anyway.
@noinline function _throw_field_utf8(source::String, key::String)
    isvalid(key) || throw(ValidationError("Invalid UTF-8 in the name of a $source"))
    name = ncodeunits(key) > MAX_FIELD_NAME_REPORT ? "(name too long)" : repr(key)
    throw(ValidationError("Invalid UTF-8 in $source $name"))
end

"""
    _check_json_text(buf) -> nothing

Throw an `ArgumentError` if `buf`, JSON text a client sent, would give a `String` or `Char` that is not
valid UTF-8 (#1165): the text itself is not, or a string in it holds a surrogate escape without its
pair. `"\\ud800"` is plain ASCII on the wire, and JSON.jl builds an invalid `String` from it.

Apart from `_parse_json_bounded` on purpose: that one also reads what the application stored and what a
`Response` holds, and a session written before this check must stay readable. Every reader of request
JSON calls both. The error never quotes the text.
"""
function _check_json_text(bytes::_ContiguousBytes)
    _utf8_valid(bytes) || _throw_json_not_utf8()
    n = lastindex(bytes)
    i = findfirst(==(UInt8('\\')), bytes)
    # Most documents with escapes have none for a surrogate, and this pass is many times the walk's speed.
    i === nothing || _may_escape_surrogate(bytes) || return nothing
    while i !== nothing && i < n
        if bytes[i+1] != UInt8('u')
            i += 2                         # `\\` among them, so what follows it is not an escape
        else
            unit = _json_hex4(bytes, i + 2, n)
            i += 6
            if unit & 0xfc00 == 0xd800
                # A high surrogate: the low one has to be the very next escape.
                i + 1 <= n && bytes[i] == UInt8('\\') && bytes[i+1] == UInt8('u') &&
                    _json_hex4(bytes, i + 2, n) & 0xfc00 == 0xdc00 || _throw_json_surrogate()
                i += 6
            elseif unit & 0xfc00 == 0xdc00
                _throw_json_surrogate()
            end
        end
        i > n && break
        bytes[i] == UInt8('\\') || (i = findnext(==(UInt8('\\')), bytes, i))
    end
    return nothing
end
_check_json_text(s::Union{String, SubString{String}}) = _check_json_text(codeunits(s))
_check_json_text(buf::AbstractVector{UInt8}) = _check_json_text(Vector{UInt8}(buf))
_check_json_text(s::AbstractString) = _check_json_text(String(s))

# `isvalid(String, bytes)`, whose table walk over text that is not ASCII would add half the time of
# parsing it. Each loop is byte comparisons with no branch, which the compiler vectorizes: a byte is a
# continuation exactly when one before it calls for one. The first covers one- and two-byte
# characters and says whether there is a longer one, which only the second knows how to check.
# `test/body_utf8_tests.jl` holds the two to `isvalid`.
function _utf8_valid(bytes::_ContiguousBytes)::Bool
    isascii(bytes) && return true
    n = length(bytes)
    # Too short for a window of four, which is what the loops read.
    n < 4 && return isvalid(String, bytes)
    bad = _utf8_continuation(bytes[1]) | (bytes[n] >= 0xc0) | ((bytes[1] & 0xfe) == 0xc0)
    wide = bytes[1] >= 0xe0
    @inbounds @simd for i in 2:n
        c, d = bytes[i-1], bytes[i]
        bad |= (_utf8_continuation(d) != (c >= 0xc0)) | ((d & 0xfe) == 0xc0)
        wide |= d >= 0xe0
    end
    wide || return !bad
    # The first three bytes have no full window; the last three must not start a character they cut off.
    bad = _utf8_bad_byte(0x00, 0x00, 0x00, bytes[1]) | _utf8_bad_byte(0x00, 0x00, bytes[1], bytes[2]) |
          _utf8_bad_byte(0x00, bytes[1], bytes[2], bytes[3]) |
          (bytes[n] >= 0xc0) | (bytes[n-1] >= 0xe0) | (bytes[n-2] >= 0xf0)
    @inbounds @simd for i in 4:n
        bad |= _utf8_bad_byte(bytes[i-3], bytes[i-2], bytes[i-1], bytes[i])
    end
    return !bad
end

@inline _utf8_continuation(b::UInt8) = (b & 0xc0) == 0x80

# Whether `d`, after `a`, `b` and `c`, cannot be there (the table 3-7 of the Unicode standard).
@inline function _utf8_bad_byte(a::UInt8, b::UInt8, c::UInt8, d::UInt8)::Bool
    bad = _utf8_continuation(d) != ((c >= 0xc0) | (b >= 0xe0) | (a >= 0xf0))
    bad |= ((c == 0xe0) & (d < 0xa0)) | ((c == 0xed) & (d >= 0xa0))      # overlong, surrogate
    bad |= ((c == 0xf0) & (d < 0x90)) | ((c == 0xf4) & (d >= 0x90))      # overlong, past U+10FFFF
    return bad | ((d & 0xfe) == 0xc0) | (d > 0xf4)
end

# Whether `\uD8..` to `\uDF..` is anywhere in the text. An escaped backslash before the `u` counts too:
# the walk in `_check_json_text` is what tells the two apart.
function _may_escape_surrogate(bytes::_ContiguousBytes)::Bool
    found = false
    @inbounds @simd for i in 4:length(bytes)
        found |= (bytes[i-3] == UInt8('\\')) & (bytes[i-2] == UInt8('u')) &
                 ((bytes[i-1] | 0x20) == UInt8('d')) & (bytes[i] >= UInt8('8'))
    end
    return found
end

# The code unit spelled by the four hex digits at `bytes[i:i+3]`. Zero when they are not four hex
# digits, which is the parser's error to raise.
@inline function _json_hex4(bytes::_ContiguousBytes, i::Int, n::Int)::UInt32
    i + 3 <= n || return 0x00000000
    unit = 0x00000000
    for k in i:(i + 3)
        b = bytes[k]
        digit = UInt8('0') <= b <= UInt8('9') ? b - UInt8('0') :
                UInt8('a') <= (b | 0x20) <= UInt8('f') ? (b | 0x20) - UInt8('a') + 0x0a : 0xff
        digit == 0xff && return 0x00000000
        unit = (unit << 4) | digit
    end
    return unit
end

@noinline _throw_json_not_utf8() = throw(ArgumentError("the JSON text is not valid UTF-8"))
@noinline _throw_json_surrogate() =
    throw(ArgumentError("the JSON text holds a surrogate escape (\\ud800 to \\udfff) without its pair"))

"""
    _parse_json_bounded(buf, T = Any; max_fields = DEFAULT_MAX_JSON_FIELDS, kwargs...)

`JSON.parse(buf, T; kwargs...)` after `_check_json_depth`. The one way Nitro parses JSON
that came from a request -- body, query string, path segment, cookie, or JWT segment -- so the
parser's recursion is bounded by `MAX_JSON_DEPTH` and never by the input (#314).
Throws `ArgumentError` for a too-deep document, like any other malformed one.

The same pass caps the document's object keys at `max_fields`, `0` for none, throwing a
`ValidationError` past it (#327). A caller that has the request passes its cap, `json_field_cap(req)`
(the request's `serve(max_json_fields = …)`, #1101); the default, `DEFAULT_MAX_JSON_FIELDS`, is for a
document parsed with no request in reach. The `Response` parsers pass `0`: a response is not client input.

It does not check that the strings are valid UTF-8, because stored data comes through here too: a
reader of request JSON calls `_check_json_text` first (#1165).
"""
function _parse_json_bounded(buf::Union{AbstractVector{UInt8}, AbstractString}, ::Type{T} = Any;
                             max_fields::Integer = DEFAULT_MAX_JSON_FIELDS, kwargs...) where {T}
    _check_json_depth(buf, Int(max_fields))
    return JSON.parse(buf, T; kwargs...)
end

# `(max_fields = n, dicttype = Dict{String, Any})` with the second field typed
# `Type{Dict{String, Any}}`. A literal NamedTuple types it `DataType`, as it does any type, so the
# keyword call's own method reads `dicttype::DataType` and cannot pick `JSON.parse`'s keyword body
# for it: a dynamic call, whatever the caller wrote (#747, docs/design/juliac-trim.md §3.11). Typed
# this way, the field keeps its type through `_parse_json_bounded`'s `kwargs...` into `JSON.parse`,
# and the call is static.
const _DICT_STRING_ANY = NamedTuple{(:max_fields, :dicttype), Tuple{Int, Type{Dict{String, Any}}}}

"""
    _parse_json_dict_bounded(buf; max_fields = DEFAULT_MAX_JSON_FIELDS)

`_parse_json_bounded(buf; max_fields, dicttype = Dict{String, Any})` as a static call: the keywords
go through `Core.kwcall` as a typed NamedTuple (`_DICT_STRING_ANY`), because a type keyword written
the ordinary way is not resolvable. Same parse, same result, the same one door to `JSON.parse`.
"""
_parse_json_dict_bounded(buf::Union{AbstractVector{UInt8}, AbstractString};
                         max_fields::Integer = DEFAULT_MAX_JSON_FIELDS) =
    Core.kwcall(_DICT_STRING_ANY((Int(max_fields), Dict{String, Any})), _parse_json_bounded, buf, Any)

### Helper functions used to parse the body of a Request object

const MultipartFields = Dict{String, Union{FormFile, Vector{FormFile}, String, Vector{String}}}

# The whole-body readers on a route that streams its body (#1026): there is no whole body to read.
@inline _refuse_streamed(req::AbstractRequest)::Nothing =
    body_mode(req) == BODY_ORDINARY ? nothing : _throw_streamed()
@noinline _throw_streamed() = throw(ArgumentError(
    "this route is declared `stream_body = true`, so `text`, `json`, `binary`, `formdata` and the " *
    "accessors over them cannot read its body: use `multipart(req)`, `getfiles`, `getpost`, " *
    "`Files{…}` or `MultipartForm{T}`, or drop `stream_body`"))

"""
    text(request::Request)

Read the body of a Request as a String
"""
function text(req::AbstractRequest) :: String
    _refuse_streamed(req)
    return _view_string(_body_view(req.body))
end

function text(res::Response) :: String
    return _view_string(_body_view(res.body))
end


"""
    formdata(request::Request)

Read the html form data from the body of a Request.

Returns an empty `Dict` when there is no form: no body, a body with no `=`, or a `Content-Type` that
is not a form's. Throws a `ValidationError`, which a handler answers with a `400`, for a form that is
broken: malformed percent-encoding (`note=100%`), or a key or value that is not valid UTF-8 (#1164).
The message never holds a value.
"""
function formdata(req::AbstractRequest) :: Dict{String,String}
    _refuse_streamed(req)
    # Only a body that says it is a form, or says nothing, is parsed as one (#345). `payload(req)`
    # reads the form of every request, so any other body that happens to hold `=` -- JSON whose
    # strings carry HTML (#327), `application/xml`, `text/plain`, `text/html` -- would merge its
    # `&`-separated pieces into it as junk "form" keys, and with the field cap would answer 400
    # for a body full of HTML entities. Multipart has its own parser: `getfiles(req)` /
    # `getpost(req)` (or `multipart(req)`).
    is_form_media_type(Messages.header(req, "Content-Type", "")) || return copy(EMPTY_FORM_DATA)
    body = text(req)
    if isnothing(body) || !occursin('=', body)
        return copy(EMPTY_FORM_DATA)
    end
    # Outside the `try`, so its own message arrives (#327).
    _check_field_count(body, "The form body", field_cap(req))
    form = try
        URIs.queryparams(body)
    catch e
        # A broken form is refused, as a broken query string is: read as "no form" it would bind every
        # default, and the handler could not tell (#1164). The decode error quotes the body, so it
        # stays on `.cause`. A corrupted process is not the client's error (#254).
        is_unrecoverable(e) && rethrow()
        throw(ValidationError("Malformed percent-encoding in form body", e))
    end
    _check_fields_utf8(form, "form field")
    return form
end

function formdata(res::Response) :: Dict{String,String}
    body = text(res)
    if isempty(body) || !occursin('=', body)
        return copy(EMPTY_FORM_DATA)
    end
    try
        return URIs.queryparams(body)
    catch e
        # Same narrowing as the `Request` method above (#254).
        is_unrecoverable(e) && rethrow()
        return copy(EMPTY_FORM_DATA)
    end
end


"""
    binary(request::Request)

Read the body of a Request as a Vector{UInt8}
"""
function binary(req::AbstractRequest) :: Vector{UInt8}
    _refuse_streamed(req)
    # A fresh vector the caller owns: mutating it never touches the body other readers see.
    return Vector{UInt8}(_body_view(req.body))
end

function binary(res::Response) :: Vector{UInt8}
    return Vector{UInt8}(_body_view(res.body))
end


"""
    json(request::Request; keyword_arguments...)

Read the body of a Request as JSON with additional arguments for the read/serializer.

Returns `nothing` when the body is empty or is not JSON -- including a document nested deeper
than 512 arrays/objects, which is rejected before parsing (#314), and one with a string that is not
valid UTF-8 (#1165). A document with more object keys
than `serve(max_json_fields = …)` allows is not "not JSON" but a refused request: a `ValidationError`,
answered `400` (#327).
"""
function json(req::AbstractRequest; kwargs...)
    payload = _request_payload(req)
    if isnothing(payload)
        return nothing
    end
    try
        _check_json_text(payload)
        # The request's cap (#1073); a caller's own `max_fields` keyword, later, wins.
        return _parse_json_bounded(payload; max_fields = json_field_cap(req), kwargs...)
    catch e
        # `nothing` means "the body was not JSON", and that is the whole contract here. A
        # document nested past `MAX_JSON_DEPTH` is one of those: `_parse_json_bounded`
        # rejects it with an `ArgumentError` before `JSON.parse` can recurse into it (#314).
        #
        # The rethrow is for what the bound does not cover -- `OutOfMemoryError`, an
        # `InterruptException`, or a regression in the bound itself: a bare catch would serve
        # the handler a normal 200 off a worker Julia calls possibly corrupt (#254).
        is_unrecoverable(e) && rethrow()
        # Too many keys (#327) is a refusal, not malformed input: let it answer 400.
        e isa ValidationError && rethrow()
        return nothing
    end
end

function json(res::Response; kwargs...)
    payload = _request_payload(res)
    if isnothing(payload)
        return nothing
    end
    try
        # No field cap: a response is not client input.
        return _parse_json_bounded(payload; max_fields = 0, kwargs...)
    catch e
        # Same contract and bound as the `Request` method above (#254, #314). This one reads
        # a RESPONSE body, so it is not the attacker-reachable path -- it is here because the
        # contract ("not JSON" -> `nothing`) is the same and the two must not drift.
        is_unrecoverable(e) && rethrow()
        return nothing
    end
end

"""
    json(request::Request, class_type::Type{T}; keyword_arguments...)

Read the body of a Request as JSON with additional arguments for the read/serializer into a custom struct.

Throws a `ValidationError` -- a `400` when raised in a handler -- when the body does not bind as
a `T`: not JSON, nested deeper than 512 arrays/objects (#314), a string that is not valid UTF-8
(#1165), or the wrong shape (#326). Its
message never quotes the body; the parse error is kept on `.cause`. Calling this on a
`Response` rethrows the parse error itself: a response is not client input.

The body is client input, so it is always parsed with Nitro's read style, which never interns a
client string as a `Symbol` (#306): an enum field binds by name or by integer. A float field
must receive a finite value (#327): `1e999`, which overflows the field's float type to `Inf`, is
rejected. A `T` that would bind a `Symbol` anywhere (see
`interns_client_strings`) is refused, and so is passing `style` or `allownan = true`; all three
are an `ArgumentError`.
"""
function json(req::AbstractRequest, class_type::Type{T}; kwargs...) where {T}
    haskey(kwargs, :style) && throw(ArgumentError(
        "json(req, T) parses client input with Nitro's read style (#306); `style` cannot be overridden"))
    # JSON.jl returns a `Float64` field straight from its number reader, without `lift`, so the
    # style's finite check cannot see a NaN that `allownan` let through (#327).
    get(kwargs, :allownan, false) != false && throw(ArgumentError(
        "json(req, T) never binds NaN or Infinity from client input (#327); `allownan` is refused"))
    interns_client_strings_cached(T) && throw(ArgumentError("json(req, $T): " * _SYMBOL_REFUSED))
    payload = _request_payload(req)
    if isnothing(payload)
        return nothing
    end
    try
        _check_json_text(payload)
        return _parse_json_bounded(payload, class_type; style = NITRO_READ_STYLE,
                                   max_fields = json_field_cap(req), kwargs...)
    catch e
        # A body that does not bind is client input: a `ValidationError` (a 400), like the
        # `Json{T}` extractor answers the same body (#326). Rethrown raw it would be a 500, and the
        # log line would quote the payload -- a parse `ArgumentError` echoes the offending bytes, so a
        # submitted password would land in the error log. The message here is value-free; the
        # original is kept on `.cause`, which no Nitro output path renders (#130).
        is_unrecoverable(e) && rethrow()
        e isa ValidationError && rethrow()
        throw(ValidationError("Could not bind the request body as $T", e))
    end
end

function json(res::Response, class_type::Type{T}; kwargs...) where {T}
    payload = _request_payload(res)
    if isnothing(payload)
        return nothing
    end
    return _parse_json_bounded(payload, class_type; max_fields = 0, kwargs...)
end


# Copy one part's bytes out of the body in 1 MiB chunks, reaching a safepoint between them (#588).
# One copy of a 64 MiB part takes ~35 ms with no safepoint, during which a collection, once
# requested, waits with every other thread already stopped (28 ms per GC, measured). Chunked, the
# wait is one chunk's copy (0.3 ms) and the copy itself is no slower -- its cost is faulting in the
# fresh pages, not the loop. One allocation either way.
const _PART_COPY_CHUNK = 1 << 20

function _copy_part(bytes::AbstractVector{UInt8}, range::UnitRange{Int})::Vector{UInt8}
    n = length(range)
    out = Vector{UInt8}(undef, n)
    off = 0
    while off < n
        GC.safepoint()
        want = min(_PART_COPY_CHUNK, n - off)
        copyto!(out, off + 1, bytes, first(range) + off, want)
        off += want
    end
    return out
end

"""
    multipart(request::Request) :: Dict{String, Union{FormFile, Vector{FormFile}, String, Vector{String}}}

Parse a `multipart/form-data` request body and return a `Dict` mapping field names
to their values.

- **File fields** (those with a `filename`) become [`FormFile`](@ref) objects.
- **Text fields** (no `filename`) become `String` values.
- When the same field name appears more than once, the values are collected into a `Vector`.

Returns an empty `Dict` if the request is not `multipart/form-data` or has no body.

Throws a `ValidationError`, which a handler answers with a `400`, for a body that is not
well-formed `multipart/form-data` (a missing closing boundary, a part with no blank line after its
headers, …), for one with more parts than the field cap (`serve(max_fields = …)`), for a part
whose header section is over 32 lines or 16 KiB (#965), and for a text field that is not valid UTF-8 or
declares another `charset` (#1165). A file's bytes are never checked.

# Examples

```julia
# Inside a handler
function upload_handler(req)
    files = multipart(req)
    # Single file field
    file = files["document"]  # => FormFile
    file.filename             # => "report.xlsx"
    filesize(file)            # => its size in bytes
    read(file)                # => Vector{UInt8}

    # Multiple files under the same field name
    attachments = files["attachments"]  # => Vector{FormFile}
    for f in attachments
        println(f.filename, " => ", filesize(f), " bytes")
    end
end
```
"""
function multipart(req::AbstractRequest) :: Dict{String, Union{FormFile, Vector{FormFile}, String, Vector{String}}}
    # Read from the connection, and parsed as it arrives (#1026).
    mode = body_mode(req)
    mode == BODY_ON_CONNECTION && return streamed_multipart(req)::MultipartFields
    mode == BODY_IN_MEMORY && claim_streamed_fields!(req)

    # Every legal spelling of the header (#345) -- see `_multipart_boundary`.
    boundary = _multipart_boundary(Messages.header(req, "Content-Type", ""))
    isnothing(boundary) && return MultipartFields()
    bytes = _body_view(req.body)
    isempty(bytes) && return MultipartFields()

    # Nitro's own parser (#965), at parity with HTTP.jl's for every body HTTP accepts. The field
    # cap (#327) is its part cap too: the delimiter scan stops one part past it, before any part
    # is built, and `0` lifts both. A body HTTP.jl's parser rejects is a 400 here, never "no
    # fields", so a handler cannot read a broken form as an empty one; so is a part over the
    # header cap. The one body HTTP.jl rejects and this parser accepts is a closing delimiter
    # that ends the body with no CRLF after it, which RFC 2046 allows (#981). Any other exception
    # is a bug, and propagates.
    cap = field_cap(req)
    parts = try
        multipart_parts(bytes, boundary, cap)
    catch e
        _throw_multipart_refusal(e, cap)
        rethrow()
    end

    # Collect files and text into separate, homogeneously-typed buckets. This
    # keeps the per-field vectors correctly typed (`Vector{FormFile}` /
    # `Vector{String}`) and, crucially, prevents a field name that anomalously
    # carries both a file part and a text part from collapsing into a
    # `Vector{Any}` — which the typed result Dict cannot hold, so it would
    # throw a `MethodError` (a client-triggerable 500 via `getfiles`/`getpost`).
    files = Dict{String, Vector{FormFile}}()
    texts = Dict{String, Vector{String}}()
    for part in parts
        name = part.name
        if part.has_filename && !isempty(part.filename)
            push!(get!(() -> FormFile[], files, name),
                  FormFile(name, part.filename, part.content_type, _copy_part(bytes, part.range)))
        else
            push!(get!(() -> String[], texts, name), _part_text(_copy_part(bytes, part.range), part.utf8))
        end
    end

    return _merge_fields(files, texts)
end

# A text field's bytes, which it takes over, as the `String` the handler gets (#1165). `utf8` is the
# part's own claim: `false` when it declares a charset that is not UTF-8. The message has neither the
# value nor the name, which is the client's too.
function _part_text(data::Vector{UInt8}, utf8::Bool)::String
    utf8 || throw(ValidationError("A multipart text field declares a charset other than UTF-8"))
    text = String(data)
    isvalid(text) || throw(ValidationError("Invalid UTF-8 in a multipart text field"))
    return text
end

# A refusal of the parser as the `400` its caller answers. Returns for any other exception.
function _throw_multipart_refusal(@nospecialize(e), cap::Int64)::Nothing
    e isa MultipartTooManyParts && _throw_too_many_fields("The multipart body", cap)
    e isa MultipartMalformed && throw(ValidationError("The multipart body is malformed: $(e.reason)"))
    e isa MultipartHeaderTooLarge && throw(ValidationError("The multipart body is refused: $(e.reason)"))
    return nothing
end

function _merge_fields(files::Dict{String, Vector{FormFile}}, texts::Dict{String, Vector{String}})::MultipartFields
    result = MultipartFields()
    # A file field wins its name (a filename is an explicit upload); a text part
    # sent under a name already used by a file is dropped rather than crashing.
    for (name, fs) in files
        result[name] = length(fs) == 1 ? fs[1] : fs
    end
    for (name, ts) in texts
        haskey(result, name) && continue
        result[name] = length(ts) == 1 ? ts[1] : ts
    end

    return result
end

end # module BodyParsers
