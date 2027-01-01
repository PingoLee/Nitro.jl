module Core

# HTTP.jl is not a runtime dependency: Nitro's server, its message types and the helpers ported from
# HTTP.jl are its own, and HTTP.jl is the tests' oracle only. The URI helpers (`queryparams`) are
# URIs.jl's.
import URIs
# Nitro's HTTP/1.1 server runs on Reseau's sockets (src/core/h1*.jl), and the disconnect probe
# behind `cancel_reason(req)` reaches into it (#466).
import Reseau
using Sockets
using JSON
using Base
using Dates
using Reexport
import Base.Threads: lock, nthreads
using Base.ScopedValues: ScopedValue, @with
import ..has_revise_hooks, ..revise_hooks, ..ReviseWaitCancelled

# Nitro's message types and header verbs, first: `Errors` names
# `Response`, and every module after it can import them. `Headers` and `Response` are exported; the
# verbs are public but not exported (`Nitro.header`), and each module calls them qualified
# (`Messages.header`), so a local variable named `header` or `headers` cannot shadow them.
include("messages.jl");     @reexport using .Messages
using .Messages: AbstractBody, EmptyBody, RangeBody, SeekableFileBody, ResponseBody
include("errors.jl");       @reexport using .Errors
using .Errors: @error       # over Base's: it flushes a log that goes to a file (#1199)
# Nitro's WebSocket: before `Constants`, whose method map names its type.
include("websockets.jl");   @reexport using .WebSockets
# `Constants` depends on nothing but `Messages` and `WebSockets`, and loads this early so the body
# parsers (`Util`) and `Res` can read a request's `RequestScope` through `Constants.request_scope`
# (#327, #1073).
include("constants.jl");    @reexport using .Constants
# `Res` loads BEFORE `util.jl`: `Util`'s error formatter builds responses with `Res.json`,
# and `Res` itself depends on nothing in Nitro but `Messages`, `Errors` and `Constants`.
include("response.jl");     @reexport using .Res
include("util.jl");         @reexport using .Util
# `Crypto` loads BEFORE `types.jl`: `CookieConfig` holds its key as a `SecretString` (#307), and
# `Crypto` itself depends on nothing in Nitro but `Errors`.
include("crypto.jl");       @reexport using .Crypto
include("types.jl");        @reexport using .Types
using .Types: snapshot, DeclaredMethodHandler
# The request's state and the types it holds (src/requeststate.jl).
using .Types: RequestState, _state, extensions, CancelToken, _H1Peer, _Admission
include("cookies.jl");      @reexport using .Cookies
include("environment.jl");  @reexport using .Environment
include("context.jl");      @reexport using .AppContext

function getparams end
function getquery end
function getjson end
function getform end
function getfiles end
function getpost end
function getsession end
function setsession! end
function getuser end
function setuser! end
function getsessionid end
function keep_session! end
function getcsrftoken end
function getprincipal end
function getip end
function setip! end
function getpeerip end
function getcontext end
function setcontext! end
function route_missed end
# Not exported: CSRF and the guards read the session through it (docs/design/juliac-trim.md §3),
# and `core/request.jl` holds the body.
function with_session end
# Not exported: the total, typed reads of the request's `ip` / `peer_ip` (#1009). `AccessLog`'s capture reads
# the address through `_peek_ip`, and `core/request.jl` holds both bodies.
function _peek_ip end
function _peek_peer_ip end
# One generic pair for both cooperative-cancellation tokens (#466): `core/request.jl` adds the
# `Request` methods, and Workers imports these and adds the `TaskInfo` ones, so
# `using Nitro, Nitro.Workers` binds one function rather than two that must be qualified.
function cancel_requested end
function cancel_reason end
# The request's token, for a task the handler spawns or a Workers run it submits (#662). Defined
# with the request methods in `core/request.jl`.
function cancel_token end
# Not an accessor, and not exported: the WebSocket branch of `select_handler` (src/handlers.jl)
# calls it, and its body lives in core/transport.jl with the rest of the WebSocket handshake.
function _upgrade_websocket! end

include("handlers.jl");     @reexport using .Handlers
include("routerhof.jl");    @reexport using .RouterHOF
using .RouterHOF: normalize_middleware, register_serve_lifecycle!, lifecycle_snapshot
include("reflection.jl");   @reexport using .Reflection
include("extractors.jl");   @reexport using .Extractors
include("middleware.jl");   @reexport using .Middleware
include("routing.jl");      @reexport using .Routing
# The settings blocks and their loader (#162). After `Extractors`, whose `validate` it runs, and before
# `core/lifecycle.jl`, whose `serve` reads a block. Not reexported: its names are generic.
include("settings.jl")
using .SettingsLoader: SettingsLoader, Settings, ServerSettings, WorkerSettings, load_settings

export serve, terminate,
    internalrequest, staticfiles, dynamicfiles, spafiles,
    getparams, getquery, getjson, getform, getfiles, getpost,
    getsession, setsession!, getuser, getprincipal, getip, setip!, getpeerip, getcontext, setcontext!, payload, route_missed,
    setuser!, getsessionid, keep_session!, getcsrftoken,
    cancel_requested, cancel_reason, cancel_token

# ── Implementation ──────────────────────────────────────────────────────────────
# Split by responsibility (#32): this file is a thin include/export hub, with no implementation of
# its own. Each file below is included INTO `module Core` and defines no module of its own, so every
# name in them is still a `Nitro.Core.<name>` — which is how `src/methods.jl`, `src/precompile.jl`
# and the suite reach `serve`, `internalrequest`, `setupmiddleware`, `_transport_request` and the
# `REQUEST_*_CACHE_KEY` consts. Wrapping any of them in a submodule breaks that.
#
# They must stay BELOW the submodule includes above, and the forward-declaration
# block above must stay where it is: `src/middleware/*.jl` does
# `using ...Core: getip, getjson, getsession, …` at `include("middleware.jl")` time,
# which is before `core/request.jl` defines those bodies. The stubs are what give
# that `using` something to bind to.
include("core/request.jl")
include("core/transport.jl")
# Nitro's own HTTP/1.1 server (#1021), which `serve` runs.
include("core/h1conn.jl")
include("core/h1write.jl")
include("core/streambody.jl")
include("core/partreader.jl")
include("core/h1server.jl")
include("core/filebody.jl")
include("core/framework_middleware.jl")
include("core/pipeline.jl")
include("core/lifecycle.jl")
include("core/parambinding.jl")
include("core/registration.jl")
include("core/staticfiles.jl")
include("describe.jl"); using .Describe
include("rejectedfield.jl")

end # module Core
