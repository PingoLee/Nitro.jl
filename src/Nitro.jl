module Nitro

Base.@kwdef struct ReviseHooks
    revise::Function
    has_pending_revisions::Function
    wait_for_revision_event::Function
    # `(task) -> Bool`: wake `task` out of `wait_for_revision_event` by throwing
    # `ReviseWaitCancelled` into it, but only if it is parked there right now; return whether it
    # was. This is what lets `terminate` stop the `revise=:eager` watcher it started, rather than
    # leave it parked until the next save (#427).
    cancel_revision_wait::Function
end

# Thrown into the `revise=:eager` watcher by `cancel_revision_wait` (#427). The watcher's loop
# (`_eager_revise_loop`, src/core/lifecycle.jl) ends quietly on it: it means "the server that
# started you is gone", not that anything failed.
struct ReviseWaitCancelled <: Exception end

const REVISE_HOOKS::Ref{Union{Nothing,ReviseHooks}} = Ref{Union{Nothing,ReviseHooks}}(nothing)

# `cancel_revision_wait` defaults to "never parked", so a caller that cannot cancel its wait keeps
# today's behavior: `terminate` sets the watcher's flag and the watcher exits at its next event.
function register_revise_hooks!(; revise::Function, has_pending_revisions::Function,
                                wait_for_revision_event::Function,
                                cancel_revision_wait::Function = _ -> false)
    REVISE_HOOKS[] = ReviseHooks(; revise, has_pending_revisions, wait_for_revision_event,
                                 cancel_revision_wait)
    return REVISE_HOOKS[]
end

function clear_revise_hooks!()
    REVISE_HOOKS[] = nothing
    return nothing
end

revise_hooks() = REVISE_HOOKS[]
has_revise_hooks() = !isnothing(REVISE_HOOKS[])

include("core.jl")
using .Core
include("Auth.jl")
using .Auth
include("Workers.jl")
using .Workers

# Nitro's own message types since #1049 step 5b, no longer HTTP.jl's: `Request` (src/requeststate.jl),
# `Response` and `Headers` (src/messages.jl). HTTP.jl does not export its types of the same names, so
# `using Nitro, HTTP` does not clash on them.
using .Core: Request, Response, Headers
# `queryparams` is URIs.jl's function (HTTP.jl re-exports the same binding), so `Nitro.queryparams`
# and `HTTP.queryparams` stay one object and `using Nitro, HTTP` does not clash (#1049 step 1).
import URIs: queryparams
# `HTTP.Stream` and its write primitives (`startwrite`/`closewrite` and the read side) are no longer
# re-exported: they were for `method = "STREAM"` handlers, which `Res.stream` replaced (#1021 step 6).
# `SSEEvent` is the value `Res.sse`'s producer writes, so it is exported. Nitro's own type since
# #1049 step 4 (`Res.SSEEvent`), no longer HTTP.jl's. `Res.SSEStream` is not exported: the stream
# arrives as an argument to the producer, and building the response is `Res.sse`'s job.
using .Core.Res: SSEEvent
# `WebSocket` is Nitro's own since #1021 step 5 (`src/websockets.jl`), not HTTP.jl's: a WEBSOCKET
# route's handler takes one on either server. Its functions are `Nitro.WebSockets.send` & co.
using .Core: WebSocket, WebSocketError, WebSockets
using .Core: App, Nullable, HOFRouter
using .Core: GET, POST, PUT, DELETE, PATCH

const CONTEXT::Ref{App} = Ref(App())

include("exts.jl")
include("methods.jl")
include("upgrading.jl")
include("newapp.jl")
include("aiskills.jl")

export  # The application handle
        App,
        # Server lifecycle
        serve, terminate, internalrequest,
        worker_startup,
        resetstate, router,
        register_revise_hooks!, clear_revise_hooks!,
        # File serving
        staticfiles, dynamicfiles, spafiles,
        # Util
        getparams, getquery, getjson, getform, getfiles, getpost,
        getsession, setsession!, getuser, getprincipal, getip, setip!, getpeerip, getcontext, setcontext!, payload, getexternalurl,
        setuser!, getsessionid, keep_session!, getcsrftoken,
        route_missed,
        # Cooperative cancellation (#466): one function, with methods for a request and a worker run;
        # `cancel_token` hands the request's token to another task (#662)
        cancel_requested, cancel_reason, cancel_token,
        formdata, multipart,
        # Environment resolution (#55) -- reports the env, never gates on it
        current_env,
        # Request body parsers (response building lives in `Res`, #28)
        text, json, binary,
        # Extractors
        Path, Query, Header, Json, JsonFragment, Form, Body, Cookie, Session, Files, MultipartForm, Claims, FormFile, extract, validate,
        # Extractor extension surface (for app-layer custom extractors)
        Param, LazyRequest, ValidationError, UnsupportedMediaTypeError, ApiError, Nullable,
        # Cookies & Security
        configcookies, get_cookie, set_cookie!, Cookies, Errors,
        regenerate_session!, rehash_session!, SecretString, reveal,
        # Session stores. `SessionMiddleware` has no default store (#171), so the type a caller
        # needs to satisfy it -- and the abstract type a custom store subtypes -- are public.
        AbstractSessionStore, MemoryStore, is_expired,
        # Middleware
        BearerAuth, CookieAuthMiddleware, Cors, SecurityHeaders, RateLimiter, ExtractIP, extract_ip,
        WebSocketOrigins,
        SessionMiddleware, SessionPruner, GuardMiddleware, login_required, role_required, permission_required,
        claim_required, kid_required, Principal, CSRFMiddleware, csrf_token!, CrossOriginProtection,
        AccessLog, AccessRecord,
        # Optional app extensions
        Workers,
        # Auth module
        Auth,
        # Common HTTP Types
        Request, Response, Headers, WebSocket, WebSocketError, queryparams,
        # `SSEEvent` is what a `Res.sse` producer writes; the builder itself is `Res.sse`.
        SSEEvent,
        # Context Types and methods
        Context,
        # Django-style Routing (THE routing API)
        path, urlpatterns, include_routes, RouteDefinition, url,
        # Response Abstractions
        Res,
        # Version-scoped `upgrading/` change-log emitter (release-train rollout)
        upgrade_guide

# Public, not exported (#1102): generic names, called qualified, `Nitro.describe(app)`.
using .Core.Describe: describe, describe_fields, describe_guard, RouteInfo, ParameterInfo, FieldInfo, AccessRule
public describe, describe_fields, describe_guard, RouteInfo, ParameterInfo, FieldInfo, AccessRule

# Nitro's header verbs (#1049 step 5a): public, not exported, as HTTP.jl's functions of the same
# names are: `header` and `headers` are too generic for every `using Nitro` namespace, where they
# would collide with an application's own names. Call them qualified, `Nitro.header(req, "Accept")`. `Nitro.extensions(req)`, the application's own per-request values,
# is public and not exported for the reason `newapp` is: too generic a name for every namespace.
using .Core.Messages: header, headers, hasheader, setheader!, appendheader!, headercontains
using .Core: extensions
public header, headers, hasheader, setheader!, appendheader!, headercontains, extensions
# A streamed response body's reader and release (#1049 step 5b, in place of HTTP.jl's): what a test
# drains an `internalrequest` response's open body with. Public, not exported, for the same reason.
using .Core.Messages: body_read!, body_close!
public body_read!, body_close!

# Public, not exported (#417): a maximally generic verb for a one-off lifecycle helper does not
# belong in every `using Nitro` namespace. Called qualified, `Nitro.newapp(...)`.
public newapp

# Public, not exported (#1064): a one-off setup helper, like `newapp`. Called qualified,
# `Nitro.install_ai_skills()`.
public install_ai_skills

# Public, not exported (#827): an application's precompile workload calls it once, qualified as
# `Nitro.precompile_server(app; …)`, and the bare name would read as HTTP.jl's own.
public precompile_server

# Public, not exported (#972): beside `precompile_server` in a workload, it compiles every
# registered route's leaf without calling it.
public precompile_routes

# Public, not exported (#921): beside it in a workload, `Nitro.precompile_request(method, target;
# …)` builds a request in the type the transport serves. It takes no `App`, so it lives in Core
# beside `internalrequest`, not in methods.jl.
using .Core: precompile_request
public precompile_request

# Public, not exported (#1095): a handler's unit test builds its request with
# `Nitro.test_request(app, method, target; …)`, the request the app's pipeline would hand the
# handler. Like `precompile_request`, a test-time helper, not a name for every namespace.
using .Core: test_request
public test_request

# Public, not exported (#1026): a body read part by part, for the few handlers that want no spool file.
using .Core: MultipartReader
public MultipartReader

# Public, not exported (#662): the type of `cancel_token(req)`, named so a signature can take one
# (`parent::Union{Nothing, Nitro.CancelToken}`). Opaque: `cancel_requested`/`cancel_reason` read it.
using .Core: CancelToken
public CancelToken

# Public, not exported (#1038): the handle `serve(app; async = true)` returns, named so an app can
# hold it in a typed field or dispatch on it (`server::Nitro.H1Server`). Not exported, since the
# name carries the protocol: if TLS (#1021 step 8) or another server returns a different handle, the
# shared supertype `AbstractH1Server` (src/types.jl) is the name to make public instead.
using .Core: H1Server
public H1Server

# Public, not exported (#1021 step 5): the module of a WebSocket handler's functions, called
# qualified (`Nitro.WebSockets.send(ws, msg)`), since a bare `send`/`receive` would clash with
# `Sockets.send` and with HTTP.jl's client functions.
public WebSockets

# Public, not exported (#752): what an executable's `@main` prints when start-up fails
# (docs/src/tutorial/deployment.md). Called qualified, `Nitro.startup_failure_text(e)`.
using .Core.Errors: startup_failure_text
public startup_failure_text

# Public, not exported (#1049 step 2): what `serve` throws on a port already in use, Nitro's own since
# its server stopped being HTTP.jl's. Caught qualified, `e isa Nitro.AddressInUseError`, like the
# other start-up names above.
using .Core.Errors: AddressInUseError
public AddressInUseError

# Public, not exported (#1096): what `App(error_response = (req, info) -> …)` is handed. An
# application needs the name only to type that argument.
using .Core.Errors: ErrorInfo
public ErrorInfo

include("precompile.jl")
end