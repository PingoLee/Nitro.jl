# `Messages`: Nitro's HTTP message vocabulary (#1049). Step 5a puts the **header verbs** here: `header`,
# `headers`, `hasheader`, `setheader!`, `appendheader!` and `headercontains`, with methods on
# today's `HTTP.Headers`, `HTTP.Request` and `HTTP.Response`. Step 5b adds Nitro's own `Request`,
# `Response` and `Headers` here, and the verbs gain methods on them, so that step changes method
# definitions, not the call sites.
#
# The verbs are **public but not exported** (`Nitro.header(req, "Accept")`): names this generic
# (`header`, `headers`) do not belong in every `using Nitro` namespace, where they would collide
# with an application's own functions or variables. HTTP.jl makes its functions of the same names
# public without exporting them, so `Nitro.header` reads like `HTTP.header` did.
#
# They answer exactly as HTTP.jl 2.16's functions of the same names do (`src/http_core.jl`, MIT,
# notice in `LICENSE.md`), which stay the oracle: `test/header_verbs_tests.jl` holds the two to the
# same answers over a header corpus. A name matches in any ASCII case, without allocating and
# without lowercasing the caller's key.
#
# Loaded before `Res`, so every module of Nitro can use them; it depends on nothing in Nitro.
module Messages

import HTTP

# A request or a response: the verbs below read and write its `headers`.
const _Message = Union{HTTP.Request, HTTP.Response}

# The vector behind HTTP.jl's `Headers`. The verbs write it directly, as HTTP.jl's own do; Nitro's
# `Headers` (step 5b) keeps the same field.
@inline _entries(h::HTTP.Headers)::Vector{Pair{String,String}} = getfield(h, :entries)

@inline _lower(b::UInt8)::UInt8 = (0x41 <= b <= 0x5a) ? b + 0x20 : b

# ASCII case-insensitive equality, byte by byte: what HTTP.jl's `_ascii_equal_fold` answers.
@inline function _eqfold(a::AbstractString, b::AbstractString)::Bool
    ncodeunits(a) == ncodeunits(b) || return false
    @inbounds for i in 1:ncodeunits(a)
        _lower(codeunit(a, i)) == _lower(codeunit(b, i)) || return false
    end
    return true
end

@inline _pair(key, value)::Pair{String,String} = String(key) => String(value)

# ── Reading ───────────────────────────────────────────────────────────────────────────────────

"""
    Nitro.header(m, key, default = "")

The first value of header `key` on a request, a response or a header list, or `default` when
there is none. `key` matches in any case. An empty value is returned as `""`, not as `default`.
"""
function header(h::HTTP.Headers, key::AbstractString, default = "")
    for (name, value) in _entries(h)
        _eqfold(name, key) && return value
    end
    return default
end
header(m::_Message, key::AbstractString, default = "") = header(m.headers, key, default)

"""
    Nitro.headers(m, key) -> Vector{String}

Every value of header `key`, in order, or an empty vector when there is none.
"""
function headers(h::HTTP.Headers, key::AbstractString)::Vector{String}
    out = String[]
    for (name, value) in _entries(h)
        _eqfold(name, key) && push!(out, value)
    end
    return out
end
headers(m::_Message, key::AbstractString)::Vector{String} = headers(m.headers, key)

"""
    Nitro.hasheader(m, key) -> Bool
    Nitro.hasheader(m, key, value) -> Bool

With two arguments: whether header `key` is present **and its first value is not empty**. With
three: whether any value of header `key` equals `value`, both compared in any case.
"""
hasheader(h::HTTP.Headers, key::AbstractString)::Bool = header(h, key) != ""
function hasheader(h::HTTP.Headers, key::AbstractString, value::AbstractString)::Bool
    for (name, current) in _entries(h)
        _eqfold(name, key) || continue
        _eqfold(current, value) && return true
    end
    return false
end
hasheader(m::_Message, key::AbstractString)::Bool = hasheader(m.headers, key)
hasheader(m::_Message, key::AbstractString, value::AbstractString)::Bool =
    hasheader(m.headers, key, value)

# SP and HTAB, HTTP's optional whitespace (RFC 9110 §5.6.3).
@inline _ows(b::UInt8)::Bool = b == 0x20 || b == 0x09

# Whether the comma-separated list `value` holds `token`, each item and the token trimmed of OWS
# and compared in any case. HTTP.jl's `_header_value_contains_token`.
function _contains_token(value::String, token::AbstractString)::Bool
    t = codeunits(token isa String ? token : String(token))
    tlo, thi = firstindex(t), lastindex(t)
    while tlo <= thi && _ows(t[tlo]); tlo += 1; end
    while thi >= tlo && _ows(t[thi]); thi -= 1; end
    thi >= tlo || return false
    v = codeunits(value)
    i, last = firstindex(v), lastindex(v)
    @inbounds while i <= last
        while i <= last && _ows(v[i]); i += 1; end
        lo = i
        while i <= last && v[i] != UInt8(','); i += 1; end
        hi = i - 1
        while hi >= lo && _ows(v[hi]); hi -= 1; end
        if hi >= lo && hi - lo == thi - tlo
            j = tlo
            same = true
            for k in lo:hi
                if _lower(v[k]) != _lower(t[j])
                    same = false
                    break
                end
                j += 1
            end
            same && return true
        end
        i += 1
    end
    return false
end

"""
    Nitro.headercontains(m, key, token) -> Bool

Whether a value of header `key`, read as a comma-separated list, holds `token`. The name and the
token match in any case. For list-valued headers such as `Connection` and `Transfer-Encoding`.
"""
function headercontains(h::HTTP.Headers, key::AbstractString, token::AbstractString)::Bool
    for (name, value) in _entries(h)
        _eqfold(name, key) || continue
        _contains_token(value, token) && return true
    end
    return false
end
headercontains(m::_Message, key::AbstractString, token::AbstractString)::Bool =
    headercontains(m.headers, key, token)

# ── Writing ───────────────────────────────────────────────────────────────────────────────────

"""
    Nitro.setheader!(m, key => value) -> m
    Nitro.setheader!(m, key, value) -> m

Replaces every value of header `key` with `value`. The header keeps the position of its first
occurrence and takes the spelling of `key`; a new header goes at the end.

Never call it on a response an inner middleware returned: build a new one (nitro-core §4).
"""
function setheader!(h::HTTP.Headers, p::Pair)
    item = _pair(p.first, p.second)
    key = item.first
    entries = _entries(h)
    first_idx = 0
    write_idx = 1
    @inbounds for read_idx in eachindex(entries)
        entry = entries[read_idx]
        if _eqfold(entry.first, key)
            if first_idx == 0
                first_idx = write_idx
                entries[write_idx] = item
                write_idx += 1
            end
            continue
        end
        write_idx != read_idx && (entries[write_idx] = entry)
        write_idx += 1
    end
    first_idx == 0 ? push!(entries, item) : resize!(entries, write_idx - 1)
    return h
end
setheader!(h::HTTP.Headers, key::AbstractString, value::AbstractString) = setheader!(h, key => value)
setheader!(m::_Message, p::Pair) = (setheader!(m.headers, p); m)
setheader!(m::_Message, key::AbstractString, value::AbstractString) = setheader!(m, key => value)

"""
    Nitro.appendheader!(m, key => value) -> m
    Nitro.appendheader!(m, key, value) -> m

Adds a header value. When the last header has the same name, in any case, the value is joined
onto it instead: with `"; "` for `Cookie` (RFC 6265 §5.4) and with `","` for other names
(RFC 9110 §5.3). `Set-Cookie` values always stay separate headers.
"""
function appendheader!(h::HTTP.Headers, p::Pair)
    item = _pair(p.first, p.second)
    entries = _entries(h)
    if !isempty(entries)
        last_header = entries[end]
        if !_eqfold(item.first, "Set-Cookie") && _eqfold(last_header.first, item.first)
            sep = _eqfold(item.first, "Cookie") ? "; " : ","
            entries[end] = last_header.first => string(last_header.second, sep, item.second)
            return h
        end
    end
    push!(entries, item)
    return h
end
appendheader!(h::HTTP.Headers, key::AbstractString, value::AbstractString) = appendheader!(h, key => value)
appendheader!(m::_Message, p::Pair) = (appendheader!(m.headers, p); m)
appendheader!(m::_Message, key::AbstractString, value::AbstractString) = appendheader!(m, key => value)

end # module Messages
