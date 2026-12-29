module Util

using Reexport
using ..Res
import ..Messages
using ..Messages: Headers, Response, AbstractRequest, _contains_token
using ..Errors: is_unrecoverable, @error

# Bring all our utilities under one module

# First: `BodyParsers` memoizes with `TypeMemo` (#498).
include("utilities/typememo.jl");
# `BoundedLRU` (#850): `Types` (`MemoryStore`) and `Core` (the `:lazy` mount cache) both use it.
include("utilities/boundedlru.jl");
# `_locked` (#861): `Types` (the route-chain cache) and `AppContext` (the phase wait) both use it.
include("utilities/locked.jl");
# The multipart parser (#965): `BodyParsers.multipart` is its one caller.
include("utilities/multipart.jl");
# The HTTP/1.1 request parser: its caller is `Core`'s connection loop (src/core/h1conn.jl).
include("utilities/http1parser.jl");
include("utilities/bodyparsers.jl"); @reexport using .BodyParsers
# No `import .BodyParsers: ...` here on purpose (#28): do not add response-building methods to the
# parser generics (`text`, `json`, …). Response building lives in `Res`.
# `@reexport using .BodyParsers` above already publishes the names.
# Content sniffing for `response` in misc.jl; not exported.
include("utilities/sniff.jl");
include("utilities/misc.jl");
include("utilities/fileutil.jl");


end