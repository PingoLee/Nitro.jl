# Contributing to Nitro.jl

**Nitro.jl** is an SPA/API-first web framework for Julia. This page holds what a contributor —
human or agent — needs to find their way around the source, the rules that apply to every change,
and the commands that verify one. User documentation is at
[pingolee.github.io/Nitro.jl](https://pingolee.github.io/Nitro.jl/); writing an application *on*
Nitro is covered by the [`nitro-usage`](.github/skills/nitro-usage/SKILL.md) skill, and three
smaller workflow skills ship beside it: [`add-route`](.github/skills/add-route/SKILL.md) (a new
endpoint end-to-end), [`deploy-checklist`](.github/skills/deploy-checklist/SKILL.md) (a
pre-production audit) and [`nitro-upgrade`](.github/skills/nitro-upgrade/SKILL.md) (moving an app
to a newer Nitro with `upgrade_guide`). Claude Code finds each one through its tracked discovery stub
`.claude/skills/<name>/SKILL.md`; every other agent reads `.github/skills/<name>/SKILL.md`
directly.

## Design lineage — four traditions, deliberately

When you design or review, judge a proposal against the tradition that owns that layer, and say
which one you are appealing to:

| Layer | Inspiration | What that means here |
|-------|-------------|----------------------|
| Routing, sessions, project layout | **Django** | Centralized `urlpatterns`, typed path converters, `include_routes()` composition, handlers/routes separation, session middleware with pluggable stores |
| Concurrency & runtime | **Go** | Every request on `Threads.@spawn` — goroutine-style, *not* a Node event loop and *not* a PM2/cluster multi-process model. `julia -t auto` is the scaling story. No `serveparallel()` |
| Response & middleware ergonomics | **Node.js / Express** | `res.json()`-style response builders, a linear top-down middleware chain, first-class JSON/CORS/SPA-history support |
| Typed binding, authorization, app context | **Spring Boot** | Extractors (`Json{T}`, `Query{T}`, `Path{T}`, `Form{T}`, `MultipartForm{T}`) + `validate` are `@RequestBody`/`@RequestParam`/`@Valid`; `Principal` and the `claim_required`/`role_required`/`kid_required` guards are Spring Security's declarative model; typed app-config structs are `@ConfigurationProperties` |

**Where the lineages disagree, Spring's application-context model is the tiebreaker for lifecycle.**
Django and Express both tolerate a process-wide singleton; Spring does not, because an
`ApplicationContext` is an *object*, so several can coexist and tests get their own. Nitro followed
Spring here in [#31](https://github.com/PingoLee/Nitro.jl/issues/31): **`App` is the public
application handle**, and every routing, serving and cookie function takes one as its first argument
(`app = App(mod = @__MODULE__)`). The `CONTEXT[]` singleton (`src/Nitro.jl`, `src/methods.jl`)
remains only as the argument-less convenience layer over one app — prefer an explicit `App` in new
code and in tests.

Julia adds a constraint none of them have: **precompilation and type stability are part of the API
design**, not an optimization pass. A choice that is idiomatic in Express but forces `Any` through
the request path is the wrong choice here.

**Secondary references — reach for these when designing something new.** These are not in the code
today; they are the best prior art for Nitro's *open* architectural questions. Cite the reference and
the trade-off when you propose a design.

| Open question | Study | Why it is the right reference |
|---------------|-------|-------------------------------|
| Typed app state with no global, type-stable through the request path ([#31](https://github.com/PingoLee/Nitro.jl/issues/31), [#37](https://github.com/PingoLee/Nitro.jl/issues/37)) | Rust **`axum`** — `Router<S>`, `State<S>`, `FromRequestParts` | A statically-typed language solving exactly Nitro's problem: app state is a *type parameter on the router*, and extractors resolve at compile time. Structurally the closest match Julia has — much closer than Express |
| Handing a handler what a guard resolved, instead of only gating it ([#24](https://github.com/PingoLee/Nitro.jl/issues/24)) | **FastAPI** `Depends` | Nitro's guards authorize but cannot *inject* — they throw away the principal, DB handle, or tenant they just resolved. `Depends` is the dependency-injection generalization of a guard, and composes with typed extraction |
| Middleware that cannot corrupt a shared response (nitro-core §4) | **Phoenix / Plug** `Plug.Conn` | Plug threads one `conn` value through the pipeline and every plug returns a *new* one. Nitro enforces the same discipline by rule; Plug enforces it by shape. If the rule keeps getting violated, adopt the shape |
| Worker semantics: uniqueness keys, retry/backoff, dead-letter, ownership ([#19](https://github.com/PingoLee/Nitro.jl/issues/19), [#9](https://github.com/PingoLee/Nitro.jl/issues/9), [#10](https://github.com/PingoLee/Nitro.jl/issues/10)) | **Sidekiq**, Go **River** | Settled vocabulary for problems Nitro's queue is currently rediscovering. Also Elixir supervision trees for restart/ownership semantics |
| Streaming bodies and upload caps without whole-file reads ([#41](https://github.com/PingoLee/Nitro.jl/issues/41), [#17](https://github.com/PingoLee/Nitro.jl/issues/17)) | Go **`net/http`** | `io.Reader`/`io.Copy` streaming and `http.MaxBytesReader` — the same tradition Nitro already took its concurrency model from |
| Work that holds a request thread inside a cooperative scheduler — a bounded pool for it, and yield points the framework owns ([#467](https://github.com/PingoLee/Nitro.jl/issues/467), [#587](https://github.com/PingoLee/Nitro.jl/issues/587), [#588](https://github.com/PingoLee/Nitro.jl/issues/588), [#586](https://github.com/PingoLee/Nitro.jl/issues/586)) | Rust **tokio** — `spawn_blocking` and its cooperative budget; Erlang/BEAM **dirty schedulers** | Both runtimes are cooperative, like Julia, and solved the two problems preemption would have solved without adding it: blocking or CPU work goes to a pool the scheduler does not own, and the runtime's own primitives yield on a budget so a task's author need not. tokio's bounded LIFO slot is also the precedent for the scheduler-fairness question in #586 |

**Fork lineage — Oxygen.jl (anti-inspiration).** Nitro is a fork of
[Oxygen.jl](https://github.com/OxygenFramework/Oxygen.jl) (MIT, Nathan Ortega — see
[`LICENSE.md`](LICENSE.md)); a sibling `../Oxygen.jl` checkout is often present locally.
Capabilities were removed **on purpose**: macro and function route registrars, cron, repeat tasks,
metrics, and autodoc (generated documentation pages served by the app). `Nitro.describe(app)` and
`lib/NitroOpenAPI` (#1102) are not a return of the last one. `describe` returns the registered routes
as data. `NitroOpenAPI` is a separate package that writes an OpenAPI file from that data, in a script
or a test; `using Nitro` does not load it, and neither serves anything. Finding one of them in Oxygen — or in a Stack Overflow answer about Oxygen — is
**not** a reason to reintroduce it; check nitro-core §1–§3 first. `serveparallel()` was the last
survivor, kept for a while as a deprecated shim that forwarded to `serve()`; it was deleted in
[#579](https://github.com/PingoLee/Nitro.jl/issues/579) once `serve()` lost its `parallel` keyword
(#525). Never use, suggest or restore it — under the pre-publish posture below, a shim like that is
a candidate for deletion, not preservation.
`test/original_tests.jl` is the retained upstream integration suite and is why some tests read in an
older style than the rest of `test/`.

## Rules that apply everywhere

These are canonical here — no other file owns them. Area-specific rules live in the files indexed
under *Area rule files* and are canonical **there**.

- **Pre-publish (not on Julia General; single maintainer, no external users):** breaking changes are
  cheap — get the API, naming, and architecture *right* over backward compatibility. Do not add
  deprecation shims or compatibility aliases to preserve a design you believe is wrong; propose the
  clean break. Whether and when to publish is the maintainer's judgment; what blocks registration
  today, and the routes out of it, are recorded in
  [`docs/design/registry-publication.md`](docs/design/registry-publication.md).

- **Upgrade log — a breaking or behavior change is done only with its entry.** It ships code +
  tests + docs **and** one new file under [`upgrading/`](upgrading/) carrying
  `- **Version**: Unreleased`, and it does **not** bump `Project.toml` — the maintainer cuts release
  trains. The entry's shape (one file per entry, the *"How to find the calls to migrate"* grep, the
  `before → after`, what does *not* belong in the log) is the contract in
  [`UPGRADING.md`](UPGRADING.md); the user-facing model is [`docs/src/upgrading.md`](docs/src/upgrading.md),
  and the read side is `upgrade_guide(from = v"<pin>")` in [`src/upgrading.jl`](src/upgrading.jl).
  There is deliberately **no `CHANGELOG.md`**.

- **Bumping the PormG pin — run its upgrade guide first.** Nitro pins PormG twice, and **both pins
  live in `Project.toml`**: `[sources]` names the immutable commit
  (`PormG = {url = "https://github.com/PingoLee/PormG.jl.git", rev = "<40-hex sha>"}`) and
  `[compat]` names the range Pkg may resolve. PormG uses the same release-train model, so **before**
  raising either one run `PormG.upgrade_guide(from = v"<current pin>")` and apply every entry it
  lists — bumping the pin without applying them is the exact failure the model exists to prevent.
  PormG is a weakdep, so run it from PormG's own env, not Nitro's. Nitro's PormG surface is
  confined to `ext/NitroPormGExt.jl`, which keeps most entries inapplicable — but confirm that per
  entry with its grep rather than assuming, and re-run the `test/extensions/pormg_*` tests. Entries
  can be **data** migrations rather than code ones: PormG's UTC canonicalization of `DateTimeField`
  requires a one-time re-normalization of existing **SQLite** rows, which reaches the `expires_at` and
  timestamp columns Nitro's session and worker stores write.

  **The two pins move together, and pass the guide the LOWER BOUND** of the `[compat]` range, not
  the range: if the entry reads `PormG = "^0.6"`, the argument is `v"0.6.0"`. Raising only
  `[compat]` leaves the resolver admitting code nothing fetches; raising only `[sources]` leaves a
  commit `[compat]` does not admit — both make CI say something about a configuration nobody ships.

  **The `rev` is a full 40-character SHA, never a tag or a branch.** A tag is mutable and can be
  re-pointed, which is precisely the immutability the pin exists to provide.

  This used to be split across two files: a `[sources]` **path** dep gives Pkg nothing to pin
  against, so the immutable commit had to be enforced out of band by `PORMG_REV` in `ci.yml` plus a
  hand-rolled sibling checkout ([#21](https://github.com/PingoLee/Nitro.jl/issues/21)). A `url` +
  `rev` source gives Pkg the pin directly — it fetches that commit itself and records its tree hash
  — so `PORMG_REV` and both checkout steps are gone. Do not reintroduce them; a second pin is the
  drift this consolidation removed. The trade is that a local `../PormG.jl` is no longer live: to
  co-develop the two, `Pkg.develop` it into the worktree's manifest (uncommitted) and remember that
  "works locally" then stops being evidence about CI until the `rev` is bumped.

- **No runtime side effects in module bodies.** Cached precompilation runs a module body **only in
  the precompile worker** — loading from cache does not re-run it. Top-level `atexit`, `ENV`
  mutation, global registry writes, and service wiring therefore never run at runtime. Put
  load-time runtime wiring in `__init__()`. This applies to `src/precompile.jl` workloads and to
  every `ext/` extension's registration path.

- **`Project.toml` carries no comments — put the reasoning in this file or `README.md`.**
  CompatHelper rewrites `Project.toml` through a TOML round-trip that silently drops **every**
  comment line; no flag disables it. Rationale parked there survives only until the next dependency
  bump. Keep the file comment-free *on purpose*, and never "fix" a stripped comment by restoring it.
  The standing case: **`julia = "^1.13"` is intentional — do not lower it to 1.12**
  ([#526](https://github.com/PingoLee/Nitro.jl/issues/526): CI tests only the 1.13 series), and
  **`Reseau` is pinned with `~`** (one minor series), never `^`: it is the transport of Nitro's own
  HTTP/1.1 server (`src/core/h1*.jl`), which reaches into internals no SemVer covers — the
  WebSocket Origin rule's `HostResolvers` helpers, the rooted write of a large body, a bind's
  `OpError`, and the fd-reference and `recv` internals of the disconnect probe behind
  `cancel_reason(req)` (#466). Moving it is a deliberate bump that re-runs
  `test/reseau_internals_contract_tests.jl` and writes an `upgrading/` entry, never a CompatHelper
  merge. `HTTP` is a test dependency only since #1049 step 6 (`[extras]`, the oracle of the
  differential tests and the tests' client). It keeps its `~2.16` pin because a differential test
  calls a private HTTP.jl function (`WebSockets._origin_allowed_default`); moving it re-runs the
  differential tests, which is a test-only bump.

- **Never log or serialize secrets.** No session payloads, CSRF tokens, JWTs, cookie values,
  connection strings, or `SecretString` contents in logs, error bodies, or issue text. Use
  structured logging (`@error "Msg" exception=e key=value`). Access logging redacts query strings by
  default (`serve(...; access_log_query=false)`) — keep it that way.

- **Ship tests with behavior changes.** New or changed runtime behavior needs coverage under
  `test/`; changes to `ext/` need coverage under `test/extensions/`. See *Verification* below.

## Hard stops — index only

Each rule below is **canonical in its linked section**. This table exists so a reader who opens
only this file still avoids the architecturally-invalid moves. It carries no rationale and no
exceptions on purpose — read the canonical section before writing code in that area.

| Hard stop | Canonical |
|-----------|-----------|
| Routes are declared with `path()` / `urlpatterns()` / `include_routes()` only — no macro or function registrars | [nitro-core §3](.github/instructions/nitro-core.instructions.md) |
| Never feed unescaped user input into `Res.html()`, `Res.send(...; content_type=...)`, or a template rendered by `mustache()`/`otera()` — those are the markup sinks | [nitro-core §4](.github/instructions/nitro-core.instructions.md) |
| Never mutate a `Response` returned by an inner middleware layer — build a new one | [nitro-core §4](.github/instructions/nitro-core.instructions.md) |
| Never consume or close a buffered response body | [nitro-core §4](.github/instructions/nitro-core.instructions.md) |
| `PormG` may be imported only inside `ext/NitroPormGExt.jl` — never in `src/` | [nitro-core §6](.github/instructions/nitro-core.instructions.md) |
| No `Any` in the request hot path | [nitro-core §7](.github/instructions/nitro-core.instructions.md) |
| No `Nitro.config` global — applications own their typed config structs | [nitro-config §1](.github/instructions/nitro-config.instructions.md) |
| Bootstrap order: load config → resolve secrets → run initializers → `serve(context=...)` | [nitro-config §2](.github/instructions/nitro-config.instructions.md) |
| Task submission requires `user_id`; new backends implement `AbstractWorkerStore` | [workers §2](.github/instructions/workers.instructions.md) |
| Worker DB logic lives only in `ext/NitroPormGExt.jl` | [workers §6](.github/instructions/workers.instructions.md) |
| Docs examples use generic models and current routing only | [nitro-docs §3](.github/instructions/nitro-docs.instructions.md) |

## Area rule files

Nothing attaches these files automatically: open the one for the area you are editing, driven by
this table. Treat *When to read* as a hard prerequisite: the non-consuming response-write path in nitro-core §4 is load-bearing, and editing
`src/core.jl` without reading it risks a silent, suite-wide regression.

| Area | Rule file | When to read |
|------|-----------|--------------|
| Core framework, routing, responses, security | [`nitro-core.instructions.md`](.github/instructions/nitro-core.instructions.md) | Any `src/*.jl` change |
| Config & bootstrap | [`nitro-config.instructions.md`](.github/instructions/nitro-config.instructions.md) | App config or `serve()` design |
| Documentation | [`nitro-docs.instructions.md`](.github/instructions/nitro-docs.instructions.md) | `docs/**/*.md` edits |
| Workers + PormG ext | [`workers.instructions.md`](.github/instructions/workers.instructions.md) | `src/Workers/`, `ext/`, worker tests |
| Concurrency & task model | [`concurrency.instructions.md`](.github/instructions/concurrency.instructions.md) | Spawning, parking or stopping a task; background loops; interrupts; work on the server's connection task |

`.github/scripts/docs_lint.jl` (run in CI) keeps this page, `AGENTS.md`, the area rule files and
the public skills honest: every backtick path and local link must resolve, every `§` pointer must
hit a real heading, and the sets of rule files, skills and discovery stubs are pinned. It also
holds the guard factories' and the auth middleware's documented keyword signatures, in the usage
reference and in each docstring, to the methods in `src/` (`SIGNATURE_CHECKS`).

## Architecture

The map below is also the review **architecture checkpoint**: when a file appears in `src/` that no
row covers, flag it and add a row.

**Layering (enforced by the include chain in `src/Nitro.jl`).** `src/core.jl` defines the `Core`
module and pulls in types, context, routing, middleware, and utilities; `Auth`, `Instances`, and
`Workers` are layered on top of `Core` and may use it, never the reverse. Shared vocabulary — an
abstract type, a constant, an exception type — belongs in `src/types.jl`, `src/constants.jl`, or
`src/errors.jl`, not part-way down the chain, or modules included earlier cannot name it.

**`src/methods.jl` is where the API is coupled to global state.** The top-level convenience methods
bind to the process-wide `CONTEXT[]` singleton declared in `src/Nitro.jl`. Every one of them also
has an `(app::App, …)` method defined **in that same file** — reach for that form in tests and in
any code that must not touch the global. The exceptions are `resetstate` (singleton-shaped by
definition) and `route` (plumbing, not public API).

That placement is load-bearing, not incidental: `methods.jl` defines these names inside `Nitro`, so
they **shadow** the same-named functions `using .Core` brings in. An `(app, …)` method added only in
`Core` is unreachable through `using Nitro`. Add it here.

| Path | Role |
|------|------|
| `src/Nitro.jl` | Package root — include chain, the `CONTEXT[]` singleton, and the public `export` surface |
| `src/core.jl` | `Core` module hub — the submodule include chain, the accessor forward-declaration stubs, the public `export` surface, and the `src/core/` includes. No implementation of its own (#32) |
| `src/core/request.jl` | The exported request accessors over the request's `RequestState` (#1049 step 5a) — `getparams`/`getquery`/`getjson`/`getform`/`getfiles`/`getpost`/`getsession`/`getsessionid`/`getuser`/`getcsrftoken`/`getip`/`getpeerip`/`getcontext`, `payload`, and the writers `setsession!`/`setuser!`/`setip!`/`keep_session!` — the request's cooperative-cancellation token, `cancel_requested`/`cancel_reason` (#466; Workers extends the same functions for `TaskInfo`), its causes including the `serve(handler_timeout = …)` deadline (#661), and `cancel_token`, the same state handed to a spawned task or a Workers `parent` (#662), public as `Nitro.CancelToken` with a secret-safe `show` that never walks the request, and `with_session`, the session read at its concrete type that the CSRF layer and the guards call through |
| `src/core/transport.jl` | The server's shared vocabulary (#1021 step 9 removed HTTP.jl's stream handlers from it): `_transport_request`, the one function that builds a served `Request` from its parts and body bytes (#921; one request type since #1049 step 5b), the peer address helpers (`_socketaddr_ip`, `_UNKNOWN_PEER`, #404), the disconnect probe behind `cancel_reason(req)` on Reseau internals (`_peer_gone`, #466), the request cap's permits (`_Admission`, `_try_acquire_slot!`, `_release_request_slot!`, `_releases_slot_early`), the swallow budgets the loop's 413 reads under, a streamed body's failure record and release (`_streamed_body_failed`, `_release_response_body!`), the handler deadline's arm and disarm (`_arm_deadline!`/`_deadline_returned!`, #661), and the WebSocket handshake (`_upgrade_websocket!`, `_ws_handshake`, the 426/400 of `_not_an_upgrade`, #1021 step 5), with its Origin rule, `_origin_allowed_default`, ported from HTTP.jl with the URL parsing it needs (MIT, notice in `LICENSE.md`) and held to HTTP.jl's rule cell for cell by `test/ws_origin_differential_tests.jl` (#1049 step 2) |
| `src/core/h1conn.jl` | Nitro's own HTTP/1.1 server, the one `serve` runs (#1021; HTTP.jl's until step 9), the connection: `H1Conn`, the one concrete struct around Reseau's `TCP.Conn` the write path takes (read buffer, `HTTP1HeadScanner`, `HTTP1ChunkedDecoder`, keep-alive state), `H1Timeouts`/`H1Options` (with step 3's admission caps, handler deadline and shutdown signal), the connection's state for the drain (`NEW`/`ACTIVE`/`IDLE`/`CLOSED`, claimed by compare-and-swap), the deadlines (#1068: the head and idle ones as an instant in `H1Conn.deadline_ns` that the server's sweeper enforces, `read_timeout` and `write_timeout` as Reseau's exact ones, and with the defaults no deadline call per keep-alive request), the head and body reads (`max_body_bytes`, the server's or the route's own, found by `_h1_route_limit` only when a route has one, #1026; chunked, `100 Continue`), the refusals answered before the middleware chain (`_h1_write_error!`, the 413 with its bounded swallow, the `max_concurrent_requests` 503), and the lingering close on every path where the client may still be sending (`_h1_close_lingering!`, bounded by `Constants.H1_LINGER_BYTES`/`H1_LINGER_NS`, #1027; its socket half is `Messages._linger_drain!`, shared with the WebSocket close since #1079) |
| `src/core/h1write.jl` | Nitro's own HTTP/1.1 server, the non-consuming response write over `H1Conn` (`_h1_send!`, through `with_body`): HTTP.jl 2.16's head for the same response and request (framing, HEAD/1xx/204/304, `Connection: close`, the status texts and header checks, ported) (`_h1_build_head!`), the in-memory bodies under one write deadline in 1 MiB pieces, and since step 4 the streamed ones (`_h1_send_streamed!`, `_h1_stream_fixed!`): a streamed file FIXED with HTTP.jl's 4 KiB hold, an `SSEStream` CHUNKED with its head at the first event, 64 KiB chunks, `write_timeout` armed before every socket write, a bodyless status or HEAD never drained, each failure logged once (`_streamed_body_failed`) |
| `src/core/h1server.jl` | Nitro's own HTTP/1.1 server, the handle: `_listen_h1`/`_h1_start` -> `H1Server` (`<: AbstractH1Server`), its `isopen`/`wait` and HTTP.jl 2.16's graceful and forced close (`_graceful_close`/`_force_close`, which `_shutdown_server` bounds for `terminate`, #1021 step 3), the accept, connection and request tasks as named structs `<: Function`, and the timeout sweeper (`H1SweepTask`, `_h1_sweep!`, #1068), one per server on `:interactive`, which closes the connections past their head or idle deadline once a second, claiming each by the drain's compare-and-swap (the deadline field, zeroed once a head is read, says no request is in progress), started by `_h1_start` when either timeout is set and stopped by both closes, Go's TCP keepalive on each accepted connection, best effort (`_h1_keepalive!`), the keep-alive loop (`_h1_conn_loop`), a request's admission, body and hand-off (`_h1_request!`: the `max_concurrent_requests` permit, `_ADMISSION_KEY`, the `handler_timeout` token, the request's `_H1Peer` under `_H1_CONN_KEY`: the socket for the disconnect probe, the end a token reads, the connection a WebSocket upgrade takes), the request task (`_h1_handle`), the loop's half of a WebSocket upgrade (`_ws_commit!`/`_ws_buffered!` on `H1Conn`, #1021 step 5) and `_precompile_h1`, which Nitro's workload and `precompile_server` call (#1021 step 7). `serve` starts it through `_listener_start` (`src/core/lifecycle.jl`) |
| `src/core/streambody.jl` | The body of a `path(…; stream_body = true)` route (#1026): read from the connection on the request's task, at the first `multipart(req)`. `_stream_next!` hands out the body's bytes, framed (declared or chunked) and capped, with the `100 Continue` and the `read_timeout` at the first one; `PartSink` feeds them to `Util`'s `MultipartParser` and keeps a part in memory or in a `SpoolFile` (`Constants.STREAM_*`); `_stream_seal!`/`_stream_release!`/`_stream_abandon!` end it with the request: no read after the response is chosen, the files removed after it is written, or by a forced close. The state is `Types.StreamedBody` (`src/requeststate.jl`); the spool directory and the refusals of `text`, `json`, `binary` and `formdata` are in `src/utilities/bodyparsers.jl` |
| `src/core/partreader.jl` | `Nitro.MultipartReader` (#1026): the body of a `stream_body` route part by part, each part an `IO` (`MultipartPartStream`), over `streambody.jl`'s `_stream_next!` with its lock, cap and failure; it and `multipart(req)` claim the body, and the second one throws |
| `src/core/filebody.jl` | `Res._servecontent` (#1049 step 3), what `Res.file` and the static mounts answer for a file's content: HTTP.jl's `servecontent`, ported (MIT, notice in `LICENSE.md`): the preconditions in RFC 9110 §13.2.2's order (`_preconditions`), the ETag scan, the HTTP-date parse (`_parse_http_date`), the `304`'s header filter, the `Content-Type` (given, by extension, then `Util.sniff`), the single-range selection (`_select_range`, `_parse_single_range`, `_file_range_body`, #1021 step 2) and the body. Held to `HTTP.servecontent` by `test/servecontent_differential_tests.jl`. Declared in `src/response.jl`, since `Res` loads before `Util`; the body itself, `Res.SeekableFileBody`, lives there too |
| `src/core/framework_middleware.jl` | The Core-owned layers `setupmiddleware` installs: `AccessLogMiddleware`, `PrefixStripMiddleware`, `DefaultSerializer` |
| `src/core/pipeline.jl` | Middleware assembly — `setupmiddleware`, and `_app_context_seed`, the outermost layer, which stores the pipeline's one `RequestScope` (its app, field cap, run's shutdown signal and app-context cell) on every request it runs (`RequestState.scope`, #1073; a `ScopedValue` bound with `@with` until then) — and the in-process entry point `internalrequest`, which hands its pipeline a context cell of its own for `context = …` and puts a re-entered request's outer scope back, with `precompile_request`, which builds a workload's request through the transport's `_transport_request` (#921) |
| `src/core/lifecycle.jl` | Server lifecycle — `serve`/`terminate`/`startserver`, the startup banner, Revise wiring, the pipeline `serve` builds (`_pipeline_for`, which `precompile_server` compiles the loop for), and the listener's start (`_listener_start`), which starts Nitro's own HTTP/1.1 loop (`_listen_h1`) since #1021 step 9. `serve`'s keyword checks live here, the socket allowlist (`_LISTEN_KWARGS`) and the refusal of a removed keyword such as `handler` included |
| `src/core/parambinding.jl` | Per-parameter binding strategies (#37) and `create_param_parser` |
| `src/core/registration.jl` | Route registration and handler introspection: `parse_route`, `parse_func_params`, `register`/`register_internal`, `registerhandler` |
| `src/core/staticfiles.jl` | Static, SPA and dynamic mounts — `staticfiles`, `spafiles`, `dynamicfiles`. A file over the mount's `stream_threshold` is answered by `Res._servecontent` with Nitro's own file body, `SeekableFileBody` (#1021 step 4, #1049 step 3) |
| `src/routing.jl` | Django-style routing: `path`, `urlpatterns`, `include_routes`, `url`, the path-converter registry |
| `src/routetree.jl` | Included into `Types`: Nitro's route tree (#966), which replaced HTTP.jl's `Router` — `NitroRouter`, `RouteNode`/`RouteLeaf`/`RouteVariable`, `register_route!`, `route_lookup`, `_match_route`, and `PathParams`/`EMPTY_PARAMS`. HTTP.jl's matching rules (MIT, notice in `LICENSE.md`), with the exact children sorted at registration (#559) and each node's sorted methods (`allow`) for a `405`'s `Allow` (#281). `test/route_tree_differential_tests.jl` holds it to HTTP.jl's router, which stays the oracle |
| `src/routerhof.jl` | Higher-order router internals (`HOFRouter`) — plumbing, not public API. Also `ResponseBoundary`, which `compose` wraps the global middleware chain in: the one place a middleware's result is checked against the contract (a `Response`, else a logged `500`), so every framework layer outside it reads a response, not `Any` |
| `src/routeendpoint.jl` | `RouteEndpoint` (#718), included into `Types`: the one erasure point per route, for its middleware chain (folded at registration, ending in `RouteNext`) and for its handler, which also carries the handler with `format_response` folded in (`FormattedLeaf`, what the serializer calls). A direct call under the JIT; a `ccall` to a thunk exported with `Base._ccallable` in a `juliac --trim` build (pinned by `test/juliac_internals_contract_tests.jl`), one per route since #1049 step 5b made the request one type. Also `RouteChainRecord`, the chain beside the entry it was folded from; `with_body`, the closed dispatch on a response's body (`Messages.ResponseBody`) that the write path calls through (#1049 step 5b; `with_response` on HTTP.jl's `Response{B}` before); and `LifecycleEntry` (#719), the lifecycle registry's erasure point, through an exported thunk (route-owned) or a static `@cfunction` (serve-owned) in a trimmed build; and `ErrorRenderer` (#1096), the same for `App(error_response = …)`. Also `_trimmed_failure`/`_trimmed_note` (#846): JuliaC compiles every log record out of a `--trim` image, so a site that catches and logs a failure (the lifecycle hooks, the shutdown drain, the listener) also writes one value-free `Core.stderr` line through them; under the JIT they fold away. The request path's error boundary goes through `_request_failure_line` (#883), a process-wide memo over `_trimmed_note` that writes each (exception type, route pattern) pair once, up to 256 pairs, so a client cannot flood the terminal; `handlerequest` reaches it through the `_trimmed_request_failure` stub `Util` declares. `TRIMMED_FAILURE_SITES` in `test/.helpers/trimmed_sites.jl` pins where |
| `src/jsonvalue.jl` | Included into `Types`: `with_json_value`, the closed dispatch over the types JSON.jl parses into, for a JWT's claim values and a session's (#747, #748), and the walks over them a trimmed image takes in place of `==`/`isequal`, `deepcopy` and a `dicttype` parse (`_json_equal`, `_json_copy`, `_json_dicts`). Each walk is one unspecialized, self-recursive method: recursion back through `with_json_value` is a cycle the trim verifier leaves unresolved |
| `src/context.jl` | `AppContext` module — the public **`App`** handle and its secret-safe `show`, plus `Service`, app-context storage, extension slots, lifecycle services |
| `src/methods.jl` | The `(app::App, …)` public surface **and** the argument-less conveniences bound to the global `CONTEXT[]`. Both live here because definitions in `Nitro` shadow `Core`'s. Also `_rethrow_value_free`, which both `serve` forms call, and its gate `_juliac_executable` (#749, #752) |
| `src/messages.jl` | `Messages` (#1049), loaded first of Nitro's modules (`Errors` names `Response`): Nitro's own message types since step 5b, `Headers` (an ordered vector of pairs, lookups folding case, and `mkheaders`), `Response` (one concrete type; its `body` is `ResponseBody`, the closed `Union` of a `String`, bytes and the five body structs defined here: `EmptyBody`, `RangeBody`, `SeekableFileBody`, `ByteStream`, `SSEStream`, whose methods live in `Res`) and `AbstractRequest`, the declaration `Types.Request` subtypes, with `body_read!`/`body_close!` (public as `Nitro.body_read!` & co.); a server run's `ShutdownSignal` with `shutdown_started`/`signal_shutdown!` and `NEVER_SHUTTING_DOWN`, here since #1073 because a `ByteStream` holds the signal of the run whose request built it (`Constants` imports them back); the lingering close's socket half (`_linger_drain!`, with its bounds `H1_LINGER_NS`/`H1_LINGER_BYTES`, which `Constants` imports back, and the `_LINGER_*` end codes), shared by the HTTP/1.1 loop and a WebSocket the server closes (#1079); and the header verbs `header`/`headers`/`hasheader`/`headercontains`/`setheader!`/`appendheader!` (step 5a), public as `Nitro.header` & co. and not exported. HTTP.jl 2.16's functions ported (MIT, notice in `LICENSE.md`), which stay the oracle: `test/header_verbs_tests.jl`, through the test converters (`test/.helpers/http_oracle.jl`). Every module calls the verbs qualified (`Messages.header`), so a local `header` cannot shadow them |
| `src/requeststate.jl` | Included into `Types`: `RequestState` (#1049 step 5a), everything Nitro keeps per request as concrete fields (the router's `params`/`route`/resolution, the pipeline's `RequestScope` (#1073), the per-request caches, the transport's peer, admission and cancellation token, the session's and CSRF's slots, the user and the verified claims), in two halves since #1069: the fields every served request writes, and the identity, in `RequestState` itself, and the rest in a `RequestStateCold` allocated on the first write to one of them, reached only through `RequestState`'s `getproperty`/`setproperty!` and `_cold` (a read of an unwritten cold field answers its default and allocates nothing), a field of the request since step 5b and reached through `_state(req)` (`test/request_state_tests.jl` greps `src/` and `ext/` for any request context), and `Constants.request_scope`'s method for a `Request`; `Request` (#1049 step 5b), Nitro's one concrete request type, defined here because it holds the state, with its constructor and a secret-safe `show`; `Nitro.extensions(req)`, the application's own `Dict{Symbol,Any}`; and the struct definitions of `CancelToken`, `_H1Peer` and `_Admission`, moved here so the fields holding them are concrete (their methods stay in `src/core/`) |
| `src/types.jl`, `src/constants.jl`, `src/errors.jl` | Shared vocabulary: `Nullable`, `Principal`, `AbstractH1Server` (the supertype of Nitro's own HTTP/1.1 server, which `ServerHandle` names, #1021 step 3), HTTP method constants, the pipeline's `RequestScope` with `DEFAULT_REQUEST_SCOPE` and the stubs `request_scope(req)`/`field_cap(req)` that let `Res` and `Util`'s body parsers, which load before `Types`, read a request's scope (#1073), `ValidationError`/`CookieError`/`AuthorizationError`, `ApiError` (an HTTP error a handler throws) and `ErrorInfo` (what `App(error_response = …)` is told about the error it renders, public and not exported, #1096), `RefreshTokenError` (a refused refresh token, a `401`, #231), the `AbstractRefreshTokenStore` contract and its record types (#231), the internal `AuthDenial` an extractor throws to serve a denial factory's response (#527), the internal `ValidatorFault` that replaces a throwing validator's exception (#595), the internal `SessionStoreFault` that replaces a session-store call's (#612), the `LoggedException` (`loggable`) that error log records carry in place of the live exception (#613) and `serve` throws in a juliac executable (#749, #752), public with its two fields, and `startup_failure_text`, the value-free line an executable's `@main` prints |
| `src/websockets.jl` | `WebSockets` module (#1021 step 5): `Nitro.WebSocket`, the server half of RFC 6455 ported from HTTP.jl 2.16 (MIT, notice in `LICENSE.md`) — the frame codec (masking, fragmentation, control frames, the close handshake, UTF-8 validation, the 16 MiB frame and message caps, #1042), the read task (a named struct `<: Function`, on `:default`, not sticky), `send`/`receive`/`ping`/`pong`/`close`/iteration, `WebSocketError`, and `_run_handler!`. A close the server starts lingers before the socket closes (`_close_transport!`, #1079: a half-close and a bounded drain, so unread client bytes cannot turn the close into a reset), and `_run_handler!` hands the connection back only once the socket is closed (`_await_transport!`). No permessage-deflate, no client. Included before `Constants`, whose method map names the type. The handshake and the takeover of each server's connection are `_upgrade_websocket!` (`src/core/transport.jl`, with the loop's half in `src/core/h1server.jl`); `test/websocket_codec_tests.jl` holds it to HTTP.jl's codec |
| `src/environment.jl` | `Environment` module — `current_env()`, the `NITRO_ENV`/`GENIE_ENV` precedence and its closed value set. Reports the environment; deliberately gates nothing (#55) |
| `src/response.jl` | The `Res` module — the response builders handlers use: `json`, `html`, `send`, `status`, `file`, `redirect` — and the methods of Nitro's bodies, whose structs are in `src/messages.jl` since #1049 step 5b: the file body `SeekableFileBody` (#1021 step 4; `Types.StreamedFileBody` is `SeekableFileBody{IOStream}`), which `_servecontent` builds over a file, and `Res.stream`'s and `Res.sse`'s. `_servecontent` is declared here and defined in `src/core/filebody.jl` (#1049 step 3) |
| `src/utilities/typememo.jl` | `TypeMemo` — the lock-free per-type `Bool` memo keyed on the world counter, behind the per-request type checks in `BodyParsers`, `Reflection` and `Extractors`. In `Util`, below all three, so each can import it (#498) |
| `src/utilities/boundedlru.jl` | `BoundedLRU{K, V, F}` (#850) — the typed LRU behind `MemoryStore.data` (a count bound) and the `:lazy` static-mount cache (a byte bound, `MountCache`), with its own recency, oversized-entry and iteration contract and **no lock of its own**: each owner holds one, and `get_locked!` is the read-through protocol for a shared one. In `Util`, not exported. It replaced LRUCache.jl, whose `Any`-typed `by`/`finalizer` a trimmed image could not call |
| `src/utilities/locked.jl` | `_locked(f, l)` (#861): `lock(f, l)` specialized on `f`. On a Julia with the task-cancellation work (the 1.14 alpha nightlies, and 1.15: JuliaLang/julia#64651 reverted it from the 1.14 branch) `lock(f, l)` forwards to a keyword body, and the alpha1 nightly's `lock(f, ::Threads.Condition)` handed `f` on as `::Function` (JuliaLang/julia#64415 fixed that), so that call was dynamic under `juliac --trim`; through `_locked` it stays static on every version. Same return, unlock-on-throw, reentrancy and cancellation as `lock(f, l)`. In `Util`, not exported, and used only where a trimmed build reports a `lock(…) do` site (the route-chain cache, the phase wait), never as a sweep |
| `src/utilities/bodyparsers.jl` | Request body parsing: `text`, `json`, `binary`, `formdata`, `multipart`, `FormFile` |
| `src/utilities/sniff.jl` | `sniff`, the content sniffing `response` falls back to when no type was given, which makes it part of the templating markup sink (#1049 step 1): the WHATWG table in the order Go's `DetectContentType` checks it, then MP4, JSON and plain text. Each signature list holds at most four concrete types, so its calls union-split for `--trim`. Ported from HTTP.jl's `sniff` (MIT, notice in `LICENSE.md`), which stays the oracle: `test/sniff_tests.jl` holds the differential test on a corpus and on generated input. In `Util`, not exported |
| `src/utilities/multipart.jl` | The `multipart/form-data` parser behind `multipart` (#965): `multipart_parts` over the body's bytes, returning `MultipartPart`s (concrete fields, a content range into the body), the part cap checked during the delimiter scan, the per-part header cap (`MULTIPART_MAX_PART_HEADERS`, `MULTIPART_MAX_PART_HEADER_BYTES` in `src/constants.jl`), and typed refusals (`MultipartTooManyParts`, `MultipartMalformed`, `MultipartHeaderTooLarge`). Linear in the body and in each header section (#981): the delimiter is found by an automaton (`MultipartDelimiter`, KMP folded into a table), and the part headers by byte readers that answer as HTTP.jl's regexes did. Its framing rules are ported from HTTP.jl's parser (MIT, notice in `LICENSE.md`), which stays the oracle: `test/multipart_parser_tests.jl` holds the differential test against `HTTP.parse_multipart_body`. Also the incremental parser of the same bodies (#1026), which nothing calls yet: `MultipartParser` is fed chunks of any size, `next_event!` answers one `MultipartEvent` at a time (a part begins, a piece of its content, a part ends, more input is needed, finished) and `finish!` ends the body. A piece is a range, not a copy, and the parser buffers one part's header section at most; `multipart_parts` is its oracle, over every way of cutting a body. In `Util`, not exported |
| `src/utilities/http1parser.jl` | Nitro's HTTP/1.1 request parser (#1021 step 1), pure functions over bytes, not wired into `serve` yet (step 2's connection loop is its first caller). `parse_request_head!` reads a request line and header section incrementally, resuming where its `HTTP1HeadScanner` stopped (each line judged when its LF arrives, so a byte-at-a-time feed costs no more than the whole head), and answers an `HTTP1Head` (method, target, `Headers`, host, version, keep-alive, framing: what `_transport_request` takes), `HTTP1Incomplete` or a typed refusal, `HTTP1Refused` (a status and a reason symbol, never request bytes). `decode_chunked!` is the chunked body's resumable state machine (`HTTP1ChunkedDecoder`, trailers included). Limits are one settings struct, `HTTP1Limits`, defaulting to HTTP.jl 2.16's (`HTTP1_MAX_*` in `src/constants.jl`); the body cap stays the server's. Ported from HTTP.jl's request reader (MIT, notice in `LICENSE.md`), with the departures the strict policy of the conformance corpora asks for, each commented with its corpus case; HTTP.jl stays the oracle: `test/http1_conformance_tests.jl` holds both corpora and the differential test, `test/http1_parser_tests.jl` the incremental, type and allocation checks. In `Util`, not exported |
| `src/utilities/misc.jl` | `parseparam`, `format_response`, `response` (content-sniffing builder used by the templating extensions — a markup sink), `add_response_headers`, `own_response_headers`, request plumbing |
| `src/utilities/fileutil.jl` | `readfile`, `mountable_files`, `mountfolder` — static-mount helpers; `mountable_files` owns which files a mount will expose (dotfiles, symlink confinement, route-pattern names) |
| `src/extractors.jl` | Typed extractors: `Path`, `Query`, `Header`, `Json`, `JsonFragment`, `Form`, `Body`, `Cookie`, `Session`, `Files`, `MultipartForm`, and `Claims` (the verified token claims, #527) |
| `src/reflection.jl` | `struct_builder`, `splitdef`, `extract_struct_info` — the machinery extractors bind through |
| `src/handlers.jl` | Handler dispatch — `select_handler`, first-argument typing |
| `src/middleware.jl`, `src/middleware/` | Middleware: `ExtractIP`, `WebSocketOrigins`, `RateLimiter`, auth (`BearerAuth`/`CookieAuthMiddleware`), `Cors`, `SecurityHeaders`, `CSRFMiddleware`, `CrossOriginProtection` (tokenless Fetch-Metadata CSRF, #437), `SessionMiddleware`, `GuardMiddleware` + guards, `AccessLog` |
| `src/middleware/janitor.jl` | `_janitor` — the **single** periodic-background-janitor discipline: spawn, per-activation stop token, per-tick `try`, `InterruptException` rethrow, and the activation reset that keeps a dead janitor restartable (#190). Internal, not re-exported. Its callers are `SessionMiddleware`/`SessionPruner`, `FixedRateLimiter`, `AccessLog`'s retention pruner and `Auth.RefreshTokenPruner` (#231); `AccessLog`'s writer is event-driven and deliberately stays out |
| `src/Auth.jl`, `src/Auth/` | JWT, claims, password hashing, cookie auth, guard re-exports. `src/Auth/refresh.jl` is the opt-in refresh-token lifecycle (#231): `MemoryRefreshTokenStore` and `RefreshTokenPruner`, and the rotation policy, which is issuance, rotation, and family revocation on a reused token. The store contract it implements, `AbstractRefreshTokenStore`, is data access only and lives in `src/types.jl` |
| `src/Workers.jl`, `src/Workers/` | Background task queue: API, execution, registry. **`AbstractWorkerStore` is data access only**; `src/Workers/runtime.jl`'s `WorkerRuntime` owns the queues, cleanup scheduler and run handles, and is what `shutdown!` takes (#167). `src/Workers/consumer.jl` is `consume!`, the entry point of a separate consumer process for `External(…)` queues: claim loop, lease heartbeat, hand-back and drain (#514). `src/Workers/admin.jl` is `admin_routes` (#1100): the task API as JSON routes the app mounts behind its own guard, each answer built from a list of fields |
| `src/cookies.jl`, `src/crypto.jl` | Signed/encrypted cookies, `SecretString`, AES-GCM, secure randomness. Every libcrypto call goes through **`OpenSSL_jll`** directly (#867): the stdlib JLL that Reseau, Nitro's transport, already loads, a direct dependency with `[compat] "^3"`, which covers what Reseau (`"3"`) and OpenSSL.jl (`["1.1.0 - 1", "3"]`) resolve. **OpenSSL.jl is deliberately not a dependency** — do not re-add it for a wrapper: its `__init__` was a `juliac --trim` row on every Julia version, its `EvpCipherContext` is freed by a finalizer (here, the context holds the key schedule of the cookie key), and its call semantics have moved under us. The sealed-token cipher is Nitro's own AES-256-GCM seal/open (`_seal_token`/`_open_token`), whose `EVP_CIPHER_CTX` is freed in a `finally` by `_with_cipher_ctx`; the golden vectors in `test/cookies_tests.jl` hold its token format byte for byte |
| `src/describe.jl` | `Nitro.describe(app)` (#1102): an app's routes as data, `RouteInfo`, `ParameterInfo` and `AccessRule`, derived when it is called from the `RouteDefinition`s `register_route` keeps in `Service.route_table`, which follows the route tree's replacement rule. Reads what the guards and auth middleware require from their structs (`GuardLayer`, `LoginGuard`, `ClaimGuard`, `KidGuard`, `BearerLayer`, `CookieAuthLayer`), each with a masked `show`; never returns a validator, a key or a denial factory. What a handler binds comes from `parse_func_params`, run again on the kept definition, and `describe_fields` says which fields of a struct a request must send, following each binder's rules; no default's value is returned. Serves nothing. `test/describe_tests.jl` |
| `src/exts.jl` | Partial definitions every package extension fills in (`pormg_nitro_worker`, `protobuf`, `mustache`, …) |
| `src/newapp.jl` | `Nitro.newapp` (#417) — the public, unexported project scaffold: refusals, the template and the generated boot. Its `pormg = true` half is the `_newapp_pormg` stub in `src/exts.jl`, filled by `ext/NitroPormGExt.jl`; `test/extensions/newapp_pormg_tests.jl` pins the boot pasted into `docs/src/tutorial/bigger_applications.md` |
| `src/aiskills.jl` | `Nitro.install_ai_skills` (#1064) — public, unexported: copies the skills under `.github/skills/` into an application (`<target>/.github/skills/<name>/`) with a Claude Code discovery stub for each, never through a symbolic link, never deleting, and reports stale files and the instruction files that reference the skills. Its shape is PormG's `install_ai_skills`; `test/install_ai_skills_tests.jl` |
| `src/precompile.jl` | `PrecompileTools` workload — keep in sync when the hot path changes |
| `ext/` | Weak extensions: `NitroPormGExt`, `NitroReviseExt`, `MustacheExt`, `OteraEngineExt`, `ProtoBufExt`, `TimeZonesExt`. The **only** place a weak dependency may be imported |
| `lib/NitroOpenAPI/` | A separate package (#1102), with its own `Project.toml` whose `[sources]` point Nitro at this checkout: `document`, `write` and `report` build an OpenAPI 3.1 document from `Nitro.describe` and `Nitro.describe_fields`. It uses only Nitro's public names, so a rule it lacks belongs in `src/describe.jl`. Its schemas are tested against the real extractors in `lib/NitroOpenAPI/test/runtests.jl`, which `test/openapi_package_tests.jl` runs in a child process |
| `test/` | `@testitem` suite, run by Nitro's own runner (`test/runner/`, #754) through `test/runtests.jl`: one child process under a per-item timeout watchdog, files in lexical path order. In that child (not under `--in-process`), a task started under `errormonitor` and still running after the last item fails the run, by item and call site (`test/runner/monitored.jl`, #772). `TEST_FILES` in `test/harness_manifest.jl` is the list of files the harness checks for completeness, not the run order |
| `docs/src/` | User documentation (Documenter) |
| `docs/design/` | Design records — accepted rationale and open proposals that are not user docs |
| `examples/` | Standalone example projects, each with its own `Project.toml` whose `[sources]` point Nitro at this checkout. `test/examples_tests.jl` instantiates and tests them in a child process, so an example that drifts from the API fails the suite. A new example owes a test item there |
| `upgrading/` | The change log `upgrade_guide` reads — **one file per breaking/behavior entry**, `YYYY-MM-DD-<slug>.md`. Every `.md` here is an entry; nothing else belongs in it |

## Verification

Run the narrowest relevant slice first; broaden only after green.

Every `test/runtests.jl` invocation below re-dispatches through `Pkg.test` to provision
`[targets].test` (`PormG` included), so the `--project=.` and `Pkg.test()` forms are equivalent —
not a cheap run versus a full one. What neither will do any more is run *short*: a missing declared
test dependency is refused before the first item rather than skipped
([#128](https://github.com/PingoLee/Nitro.jl/issues/128)). The smoke test is the deliberate
exception and does not re-dispatch — that is the whole point of it, see its comment below.

```bash
# Full suite
julia --project -e 'using Pkg; Pkg.test()'

# Single file or directory
julia --project=. test/runtests.jl test/workers_tests.jl
julia --project=. test/runtests.jl test/middleware/

# By tag or name. Tags are AND-combined; --name is an EXACT item name, not a substring.
# A filter matching nothing is an error, not an empty pass.
julia --project=. test/runtests.jl --tags core --name "Session stores"

# By tag EXCLUSION -- `--skip-tags` is repeatable and is the DUAL of `--tags`, not its
# mirror: an item is dropped if it carries ANY listed tag, where `--tags` demands ALL of
# them. The first line is the fast socket-free pass over the whole suite; the second is
# what honest per-item tags buy -- the same tag, minus the items that bind a port.
julia --project=. test/runtests.jl --skip-tags network --skip-tags slow
julia --project=. test/runtests.jl --tags middleware --skip-tags network

# Every run is ONE child process, watched by its parent: an item that runs past
# `--item-timeout` seconds (600 by default) gets the child killed and is named, and coverage
# still works, because the child exits normally otherwise. Items run sequentially, files in
# lexical path order -- a default, not a dependency: `--shuffle` checks any order (#755).
# `julia -t auto` runs the items themselves multithreaded; the child gets the same layout.
julia -t auto --project=. test/runtests.jl

# Without the watchdog, for a debugger or `@show` -- no per-item timeout. (`--workers` is gone.)
julia --project=. test/runtests.jl --in-process test/sessionstores_tests.jl

# Order check: shuffle file order and item order within each file, from a printed seed.
# Every order is meant to pass with the in-order counts (#755), so a red is a test that leans
# on a neighbour -- or a leak in Nitro the shuffle exposed. Give each item its own `App`; the
# bare global-API calls left are held to a shrinking baseline (`GLOBAL_API_BASELINE` in
# `test/harness_manifest.jl`). CI runs one shuffled leg (ubuntu x 2 threads) seeded with the
# run id, which the log prints; pass that seed here to reproduce its order.
julia --project=. test/runtests.jl --shuffle 1234

# Agent-docs reference lint (paths, links, symbols, § anchors, public skill/rule sets, stubs,
# guard/auth keyword signatures)
julia .github/scripts/docs_lint.jl

# Smoke test — loads, routes and serves using NOTHING test-only (Nitro + stdlib).
# Use it when the test environment cannot load on a Julia version (a test-only dependency
# lagging a release): `Pkg.test()` then dies before the first assertion, so the suite says
# nothing about whether `src/` actually works there.
julia --project=. .github/scripts/smoke_test.jl

# PostgreSQL race suite (#407) — the worker store's PostgreSQL-only promises (guarded deletes,
# SKIP LOCKED, renew vs requeue, upgrade boot, a three-consumer drain) against a real, DISPOSABLE
# database with a superuser. Not part of the suite: it builds its own env (Nitro + the pinned
# PormG + both drivers) and is CI's `postgres` job, on LibPQ and Postgres.jl.
NITRO_PG_CONNINFO="host=… port=… user=… dbname=…" PORMG_POSTGRES_DRIVER=LibPQ \
  julia --threads=2 test/postgres/run.jl

# Docs build (the package env has no Documenter — `--project=.` fails)
julia --project=docs -e 'using Pkg; Pkg.develop(PackageSpec(path=pwd())); Pkg.instantiate()'
julia --project=docs docs/make.jl
```

- **CI runs the suite on Julia 1.13 on Linux and Windows at `JULIA_NUM_THREADS` 1 **and** 2.** (1.12 left the matrix and the floor moved to `^1.13`, both by decision on #526. The macOS legs are parked for the pre-release phase: over 40 runs they never failed alone and were the only legs cancelled for runner capacity. The matrix comment in `ci.yml` says what they stop covering and when to restore them.)
  It runs them at **`-O0`** (#667), so reproduce a CI red with `julia -O0`: an allocation probe can
  read differently at the default `-O2`. The ubuntu 2-thread leg runs in **shuffled** order
  (#755), seeded with the run id the log prints; reproduce it with `--shuffle <seed>`.
  A change that only passes single-threaded is not green.
- **`PormG` is a git-pinned source dependency** (`[sources] PormG = {url = …, rev = <sha>}`) and a
  hard test dependency: Pkg fetches that exact commit into the depot, so `Pkg.test()` resolves with
  no sibling checkout and needs network on a cold depot. It used to be a `path` dep, which
  meant a sibling `../PormG.jl` had to exist *and* be on a compatible version — so unrelated work in
  that checkout could stop Nitro resolving at all. It is also
  the one test dependency whose absence used to be **quiet**: everything else errors on import,
  while `PormG` merely made the `PormGWorkerStore` testset skip — 112 assertions gone from a run
  that still exited 0. Both ends of that are closed now. `test/runtests.jl` probes every
  `[targets].test` entry rather than one proxy package, and refuses an incomplete environment;
  `test/harness_tests.jl` fails on any skip not written down in `SKIPS_OK`
  (`test/harness_manifest.jl`) — `@test_skip`, `@test_broken`, and the keyword forms
  `@test ex skip=true` / `@test ex broken=true`, which report as `Broken` just the same.
  **A green suite is again evidence that the suite ran.**
- **Worktrees.** `bash scripts/worktree_setup.sh [<path>]` gives a fresh worktree the main
  checkout's manifest resolution, so a version difference does not later read as a flake.
