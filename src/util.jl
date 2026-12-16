module Util

using Reexport
using ..Res
import ..Messages
using ..Messages: Headers, Response, AbstractRequest, EmptyBody, RangeBody, ResponseBody
using ..Errors: is_unrecoverable

# Bring all our utilities under one module

# First: `BodyParsers` memoizes with `TypeMemo` (#498).
include("utilities/typememo.jl");
# `BoundedLRU` (#850): `Types` (`MemoryStore`) and `Core` (the `:lazy` mount cache) both use it.
include("utilities/boundedlru.jl");
# `_locked` (#861): `Types` (the route-chain cache) and `AppContext` (the phase wait) both use it.
include("utilities/locked.jl");
# The multipart parser (#965): `BodyParsers.multipart` is its one caller.
include("utilities/multipart.jl");
# The HTTP/1.1 request parser (#1021 step 1): its caller is `Core`'s own connection loop (#1021 step 2).
include("utilities/http1parser.jl");
include("utilities/bodyparsers.jl"); @reexport using .BodyParsers
# No `import .BodyParsers: ...` here on purpose (#28). That import existed ONLY so the
# deleted `render.jl` could ADD response-building methods to the parser generics rather
# than shadow them. Response building now lives in `Res`; re-adding it would invite that
# shadowing bug back. `@reexport using .BodyParsers` above already publishes the names.
# Content sniffing for `response` in misc.jl (#1049 step 1); not exported.
include("utilities/sniff.jl");
include("utilities/misc.jl");
include("utilities/fileutil.jl");


end