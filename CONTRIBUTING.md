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
Django and Express tolerate a process-wide singleton; an `ApplicationContext` is an *object*, so
several can coexist and tests get their own. So **`App` is the public application handle**
([#31](https://github.com/PingoLee/Nitro.jl/issues/31)), and every routing, serving and cookie
function takes one as its first argument (`app = App(mod = @__MODULE__)`). The `CONTEXT[]` singleton
(`src/Nitro.jl`, `src/methods.jl`) is only the argument-less convenience layer over one app: prefer
an explicit `App` in new code and in tests.

Julia adds a constraint none of them have: **precompilation and type stability are part of the API
design**, not an optimization pass. A choice that is idiomatic in Express but forces `Any` through
the request path is the wrong choice here.

**Designing something new?** The best prior art for each open architectural question (axum, FastAPI,
Plug, Sidekiq and River, Go's `net/http`, tokio) is in
[`docs/design/prior-art.md`](docs/design/prior-art.md). Cite the reference and the trade-off when you
propose a design.

**Fork lineage: Oxygen.jl (anti-inspiration).** Nitro is a fork of
[Oxygen.jl](https://github.com/OxygenFramework/Oxygen.jl) (MIT, Nathan Ortega, see
[`LICENSE.md`](LICENSE.md)). Capabilities were removed **on purpose**: macro and function route
registrars, cron, repeat tasks, metrics, `serveparallel()` and autodoc (documentation pages served by
the app). Finding one of them in Oxygen, or in an answer about Oxygen, is **not** a reason to
reintroduce it: check nitro-core §1–§3 first. `Nitro.describe(app)` and `lib/NitroOpenAPI` are not
autodoc: one returns the registered routes as data, the other writes a file from that data in a
script or a test, and neither serves anything. `test/original_tests.jl` is the retained upstream
integration suite, which is why it reads in an older style.

## Rules that apply everywhere

These are canonical here — no other file owns them. Area-specific rules live in the files indexed
under *Area rule files* and are canonical **there**.

- **Pre-publish (not on Julia General; single maintainer, no external users):** breaking changes are
  cheap. Get the API, naming and architecture *right* over backward compatibility. Do not add
  deprecation shims or compatibility aliases to preserve a design you believe is wrong; propose the
  clean break. Whether and when to publish is the maintainer's judgment; what blocks registration is
  recorded in [`docs/design/registry-publication.md`](docs/design/registry-publication.md).

- **Upgrade log: a breaking or behavior change is done only with its entry.** It ships code +
  tests + docs **and** one new file under [`upgrading/`](upgrading/) carrying
  `- **Version**: Unreleased`, and it does **not** bump `Project.toml`: the maintainer cuts release
  trains. The entry's shape is the contract in [`UPGRADING.md`](UPGRADING.md); the user-facing model is
  [`docs/src/upgrading.md`](docs/src/upgrading.md), and the read side is
  `upgrade_guide(from = v"<pin>")` in [`src/upgrading.jl`](src/upgrading.jl). There is deliberately
  **no `CHANGELOG.md`**.

- **Bumping the PormG pin: run its upgrade guide first.** Nitro pins PormG twice (and
  `examples/pormg_app` repeats both pins, which a test holds equal), both in
  `Project.toml`: `[sources]` names the immutable commit
  (`PormG = {url = "https://github.com/PingoLee/PormG.jl.git", rev = "<40-hex sha>"}`) and `[compat]`
  the range Pkg may resolve.
  - **Before** raising either, run `PormG.upgrade_guide(from = v"<current pin>")` from PormG's own env
    (it is a weakdep of Nitro) and apply every entry it lists. Pass the **lower bound** of the
    `[compat]` range: `"^0.6"` is `v"0.6.0"`.
  - Nitro's PormG surface is confined to `ext/NitroPormGExt.jl`, so most entries do not apply; confirm
    that per entry with its grep, and re-run the `test/extensions/pormg_*` tests. An entry can be a
    **data** migration (PormG's UTC canonicalization of `DateTimeField` re-normalizes existing
    **SQLite** rows, which reaches the timestamps the session and worker stores write).
  - **The two pins move together.** Raising one alone makes CI test a configuration nobody ships.
  - **The `rev` is a full 40-character SHA, never a tag or a branch**, which can be re-pointed. Do not
    add a second pin elsewhere (a `PORMG_REV` in `ci.yml`, a sibling checkout).
  - To co-develop the two, `Pkg.develop` a local `../PormG.jl` into the worktree's manifest
    (uncommitted). "Works locally" is then not evidence about CI until the `rev` is bumped.

- **No runtime side effects in module bodies.** Precompilation runs a module body **only in the
  precompile worker**; loading from cache does not re-run it. Top-level `atexit`, `ENV` mutation,
  global registry writes and service wiring therefore never run at runtime. Put load-time wiring in
  `__init__()`. This applies to `src/precompile.jl` workloads and to every `ext/` extension's
  registration path.

- **`Project.toml` carries no comments: put the reasoning in this file or `README.md`.** CompatHelper
  rewrites it through a TOML round-trip that drops **every** comment, and no flag disables that. Never
  "fix" a stripped comment by restoring it. The standing cases:
  - **`julia = "^1.13"` is intentional: do not lower it to 1.12**
    ([#526](https://github.com/PingoLee/Nitro.jl/issues/526): CI tests only the 1.13 series).
  - **`Reseau` is pinned with `~`** (one minor series), never `^`: the HTTP/1.1 server
    (`src/core/h1*.jl`) reaches into internals no SemVer covers. Moving it is a deliberate bump that
    re-runs `test/reseau_internals_contract_tests.jl` and writes an `upgrading/` entry, never a
    CompatHelper merge.
  - **`HTTP` is a test dependency only** (`[extras]`: the oracle of the differential tests and the
    tests' client). It keeps its `~2.16` pin because a differential test calls a private HTTP.jl
    function. Moving it re-runs the differential tests and is a test-only bump.

- **Never log or serialize secrets.** No session payloads, CSRF tokens, JWTs, cookie values,
  connection strings, or `SecretString` contents in logs, error bodies, or issue text. Use
  structured logging (`@error "Msg" exception=e key=value`). Access logging redacts query strings by
  default (`serve(...; access_log_query=false)`): keep it that way.

- **Ship tests with behavior changes.** New or changed runtime behavior needs coverage under
  `test/`; changes to `ext/` need coverage under `test/extensions/`. See *Verification* below.

## Hard stops — index only

Each rule is **canonical in its linked section**, with its rationale and exceptions: read that
section before writing code in the area.

| Hard stop | Canonical |
|-----------|-----------|
| Routes are declared with `path()` / `urlpatterns()` / `include_routes()` only — no macro or function registrars | [nitro-core §3](.github/instructions/nitro-core.instructions.md) |
| Never feed unescaped user input into `Res.html()`, `Res.send(...; content_type=...)`, or a template rendered by `mustache()`/`otera()` — those are the markup sinks | [nitro-core §4](.github/instructions/nitro-core.instructions.md) |
| Never mutate a `Response` returned by an inner middleware layer — build a new one | [nitro-core §4](.github/instructions/nitro-core.instructions.md) |
| Never consume or close a buffered response body | [nitro-core §4](.github/instructions/nitro-core.instructions.md) |
| `PormG` may be imported only inside `ext/NitroPormGExt.jl` — never in `src/` | [nitro-core §6](.github/instructions/nitro-core.instructions.md) |
| No `Any` in the request hot path | [nitro-core §7](.github/instructions/nitro-core.instructions.md) |
| No `Nitro.config` global — `Nitro.Settings{T}` holds the common blocks and the application's struct, and is passed explicitly | [nitro-config §1](.github/instructions/nitro-config.instructions.md) |
| Bootstrap order: load config → resolve secrets → run initializers → `serve(context=...)` | [nitro-config §2](.github/instructions/nitro-config.instructions.md) |
| Task submission requires `user_id`; new backends implement `AbstractWorkerStore` | [workers §2](.github/instructions/workers.instructions.md) |
| Worker DB logic lives only in `ext/NitroPormGExt.jl` | [workers §6](.github/instructions/workers.instructions.md) |
| Docs examples use generic models and current routing only | [nitro-docs §3](.github/instructions/nitro-docs.instructions.md) |

## Area rule files

Nothing attaches these files automatically: open the one for the area you are editing. *When to read*
is a hard prerequisite: editing `src/core.jl` or the response write without nitro-core §4 risks a
silent, suite-wide regression.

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
row covers, flag it and add a row. A row says what the file owns and the one thing not to break; the
details are in the file's own header.

**Layering (enforced by the include chain in `src/Nitro.jl`).** `src/core.jl` defines the `Core`
module and pulls in types, context, routing, middleware, and utilities; `Auth` and
`Workers` are layered on top of `Core` and may use it, never the reverse. Shared vocabulary (an
abstract type, a constant, an exception type) belongs in `src/types.jl`, `src/constants.jl`, or
`src/errors.jl`, not part-way down the chain, or modules included earlier cannot name it.

**`src/methods.jl` is where the API is coupled to global state.** The argument-less methods bind to
the `CONTEXT[]` singleton, and every one also has an `(app::App, …)` method **in that same file**:
use that form in tests and in any code that must not touch the global. The exceptions are
`resetstate` (singleton-shaped by definition) and `route` (plumbing, not public API). The placement
is load-bearing: `methods.jl` defines these names inside `Nitro`, so they **shadow** the same-named
functions `using .Core` brings in, and an `(app, …)` method added only in `Core` is unreachable
through `using Nitro`. Add it here.

| Path | Role |
|------|------|
| `src/Nitro.jl` | Package root: the include chain, the `CONTEXT[]` singleton and the public `export` surface |
| `src/core.jl` | `Core` module hub: submodule includes, the accessor forward declarations, the `src/core/` includes. No implementation of its own |
| `src/messages.jl` | `Messages`, loaded first: `Headers`, `Response`, the closed `ResponseBody` union, `AbstractRequest`, the header verbs, the run's `ShutdownSignal` and the lingering close's socket half. Call the verbs qualified (`Messages.header`): a local named `header` must not shadow them. Oracle test: `test/header_verbs_tests.jl` |
| `src/requeststate.jl` | Included into `Types`: `Request`, and `RequestState`, everything Nitro keeps per request, in a hot half and a `RequestStateCold` allocated on first write. No other file names the cold half (`test/request_state_tests.jl`) |
| `src/types.jl`, `src/constants.jl`, `src/errors.jl` | Shared vocabulary: `Nullable`, `Principal`, the store contracts, `RequestScope`, the limits, the exception types. Error log records carry `loggable(err)`, never the live exception |
| `src/context.jl` | `AppContext`: the public **`App`** handle with its secret-safe `show`, `Service`, app-context storage, extension slots, lifecycle services |
| `src/methods.jl` | The `(app::App, …)` public surface **and** the argument-less conveniences bound to `CONTEXT[]`; both must be here (above) |
| `src/core/request.jl` | The exported request accessors and writers over `RequestState`, `cancel_requested`/`cancel_reason`, and `CancelToken`, whose `show` never walks the request |
| `src/core/transport.jl` | The server's shared vocabulary: `_transport_request` (the one function that builds a served `Request`), the disconnect probe, the request cap's permits, the handler deadline, and the WebSocket handshake with its Origin rule, held to HTTP.jl's by `test/ws_origin_differential_tests.jl` |
| `src/core/h1conn.jl` | The HTTP/1.1 server's connection: `H1Conn`, its timeouts and drain state, the head and body reads, the refusals sent before the middleware chain, and the lingering close, which every path where the client may still be sending must take |
| `src/core/h1write.jl` | The HTTP/1.1 response write over `H1Conn`: head, framing, in-memory and streamed bodies. **Non-consuming**: it never empties or closes a buffered body (nitro-core §4) |
| `src/core/h1server.jl` | The HTTP/1.1 server: `H1Server`, the accept, connection and request tasks (named structs `<: Function`, which `--trim` needs), the timeout sweeper, graceful and forced close, the keep-alive loop, and the loop's half of a WebSocket upgrade |
| `src/core/streambody.jl`, `src/core/partreader.jl` | The body of a `path(…; stream_body = true)` route, read on the request's task: `multipart(req)` with parts spooled to files, and `Nitro.MultipartReader`, part by part. Either one claims the body, and nothing reads it after the response is chosen |
| `src/core/filebody.jl` | `Res._servecontent`, what `Res.file` and the static mounts answer for a file: preconditions, validators, ranges. Oracle test: `test/servecontent_differential_tests.jl` |
| `src/core/framework_middleware.jl` | The Core-owned layers `setupmiddleware` installs: `AccessLogMiddleware`, `PrefixStripMiddleware`, `DefaultSerializer` |
| `src/core/pipeline.jl` | Middleware assembly (`setupmiddleware`), the layer that puts the pipeline's one `RequestScope` on each request, and the in-process entry point `internalrequest` |
| `src/core/lifecycle.jl` | `serve`/`terminate`/`startserver`, the start and unwind order of the lifecycle hooks, `serve`'s keyword checks, the banner and the Revise wiring |
| `src/core/parambinding.jl`, `src/core/registration.jl` | Route registration, handler introspection (`parse_func_params`) and the per-parameter binding strategies |
| `src/core/staticfiles.jl` | The static, SPA and dynamic mounts. Which files a mount exposes is `mountable_files`' decision (`src/utilities/fileutil.jl`), made once, at mount time |
| `src/routing.jl` | Django-style routing: `path`, `urlpatterns`, `include_routes`, `url`, the path-converter registry |
| `src/routetree.jl` | Included into `Types`: the route tree and its matching. Oracle test: `test/route_tree_differential_tests.jl` |
| `src/routerhof.jl` | Higher-order router internals, plumbing: `compose` and `ResponseBoundary`, the one place a middleware's result is checked to be a `Response` |
| `src/routeendpoint.jl` | Included into `Types`: `RouteEndpoint`, the one erasure point per route, `LifecycleEntry` and `ErrorRenderer` beside it, `with_body`, and the value-free failure lines of a trimmed image. Calls are direct under the JIT and a `ccall` to an exported thunk under `juliac --trim` (`docs/design/juliac-trim.md`) |
| `src/jsonvalue.jl` | Included into `Types`: `with_json_value`, the closed dispatch over the types JSON.jl parses into, and the walks a trimmed image needs. Each walk stays one self-recursive method: recursion back through `with_json_value` fails `--trim` |
| `src/describe.jl` | `Nitro.describe(app)`: an app's routes as data. It serves nothing, and never returns a validator, a key, a denial factory or a default's value |
| `src/rejectedfield.jl` | Which field a refused `Json`, `JsonFragment`, `Query` or `Form` got wrong, for the debug record. Runs only after a refusal with debug logging on, and never repeats a value or a key the client sent |
| `src/websockets.jl` | `Nitro.WebSocket`, the server half of RFC 6455: frame codec, read task, close handshake. No permessage-deflate, no client. Oracle test: `test/websocket_codec_tests.jl` |
| `src/settings.jl` | `Nitro.Settings{T}`, its blocks, `load_settings`, and the summary and warning `serve` gives for them. It names paths and variables, never a value, and starts nothing. A block belongs here only if exactly one call reads it. The loader runs under `--trim`: no call in it may be dynamic (`test/settings_static_tests.jl`) |
| `src/environment.jl` | `current_env()` and the `NITRO_ENV`/`GENIE_ENV` precedence. Reports the environment; deliberately gates nothing |
| `src/response.jl` | `Res`, the response builders handlers use (`json`, `html`, `send`, `status`, `file`, `redirect`, `stream`, `sse`), and the methods of the streamed bodies |
| `src/utilities/` | `Util`, included by `src/util.jl`. `bodyparsers.jl` (request bodies), `misc.jl` (`parseparam`, `format_response`, `handlerequest`, and `response`, a markup sink), `fileutil.jl` (static-mount enumeration), `typememo.jl`, `boundedlru.jl` (no lock of its own: the owner holds one), `locked.jl` (only where a trimmed build reports a `lock(…) do` site) |
| `src/utilities/http1parser.jl`, `src/utilities/multipart.jl`, `src/utilities/sniff.jl` | The parsers behind the server, `multipart` and content sniffing: pure functions over bytes, linear in their input, with typed refusals that never carry request bytes. HTTP.jl is their oracle (`test/http1_conformance_tests.jl`, `test/multipart_parser_tests.jl`, `test/sniff_tests.jl`) |
| `src/extractors.jl`, `src/reflection.jl` | The typed extractors (`Path`, `Query`, `Header`, `Json`, `Form`, `Body`, `Cookie`, `Session`, `Files`, `MultipartForm`, `Claims`, …) and the struct building they bind through |
| `src/handlers.jl` | Handler dispatch: `select_handler`, first-argument typing |
| `src/middleware.jl`, `src/middleware/` | The middleware and guards. `janitor.jl` is the **single** discipline for a periodic background loop: use it, do not write another |
| `src/Auth.jl`, `src/Auth/` | JWT, key sets, claims, password hashing, cookie auth, guard re-exports, and the opt-in refresh-token lifecycle (`refresh.jl`), whose store contract is data access only. `refresh_checks.jl` runs that contract against any store, and does not depend on `Test` |
| `src/Workers.jl`, `src/Workers/` | **`AbstractWorkerStore` is data access only**; `WorkerRuntime` (`runtime.jl`) owns everything that runs. `consumer.jl` is the consumer process, `metrics.jl` what `queue_metrics` counts, `admin.jl` the JSON admin routes, `events.jl` one task's status as SSE |
| `src/cookies.jl`, `src/crypto.jl` | Signed and encrypted cookies, `SecretString`, AES-256-GCM, secure randomness. Every libcrypto call goes through **`OpenSSL_jll`** directly: OpenSSL.jl is deliberately not a dependency, do not re-add it. Golden vectors in `test/cookies_tests.jl` hold the token format byte for byte |
| `src/exts.jl` | Partial definitions every package extension fills in (`pormg_nitro_worker`, `mustache`, …) |
| `src/newapp.jl`, `src/aiskills.jl`, `src/upgrading.jl` | Developer tools: `Nitro.newapp` (the project scaffold), `Nitro.install_ai_skills` (never through a symbolic link, never deleting) and `upgrade_guide` |
| `src/precompile.jl` | `PrecompileTools` workload: keep in sync when the hot path changes |
| `lib/NitroOpenAPI/` | A separate package that builds an OpenAPI 3.1 document from `Nitro.describe`. It uses only Nitro's public names: a rule it lacks belongs in `src/describe.jl`. What `Res.json` writes for a type is its own `written.jl`, whose schemas `mismatches.jl` compares a test's response with |
| `ext/` | Weak extensions (PormG, Revise, Mustache, OteraEngine, TimeZones). The **only** place a weak dependency may be imported |
| `test/` | `@testitem` suite, run by Nitro's own runner (`test/runner/`). A new test file is added to `TEST_FILES` in `test/harness_manifest.jl`. A task under `errormonitor` still running after the last item fails the run |
| `docs/src/`, `docs/design/` | User documentation (Documenter), and design records: accepted rationale and open proposals |
| `examples/` | Standalone projects whose `[sources]` point at this checkout. `test/examples_tests.jl` instantiates and tests each; a new one owes a test item there |
| `upgrading/` | The change log `upgrade_guide` reads: **one file per breaking or behavior entry**, `YYYY-MM-DD-<slug>.md`. Every `.md` here is an entry; nothing else belongs in it |

## Verification

Run the narrowest relevant slice first; broaden only after green.

Every `test/runtests.jl` call below re-dispatches through `Pkg.test` to provision `[targets].test`
(`PormG` included), so it is not a cheaper run than `Pkg.test()`. A missing test dependency is refused
before the first item, never skipped. The smoke test does not re-dispatch, on purpose.

```bash
# Full suite
julia --project -e 'using Pkg; Pkg.test()'

# Single file or directory
julia --project=. test/runtests.jl test/workers_tests.jl
julia --project=. test/runtests.jl test/middleware/

# By tag or name. Tags are AND-combined; --name is an EXACT item name, not a substring.
# A filter matching nothing is an error, not an empty pass.
julia --project=. test/runtests.jl --tags core --name "Session stores"

# By tag exclusion: `--skip-tags` is repeatable, and an item is dropped if it carries ANY listed
# tag. The first line is the fast socket-free pass over the whole suite.
julia --project=. test/runtests.jl --skip-tags network --skip-tags slow
julia --project=. test/runtests.jl --tags middleware --skip-tags network

# Every run is ONE child process, watched by its parent: an item that runs past
# `--item-timeout` seconds (600 by default) gets the child killed and is named. Items run
# sequentially, files in lexical path order. The child gets this process's thread layout.
julia -t auto --project=. test/runtests.jl

# Without the watchdog, for a debugger or `@show`: no per-item timeout.
julia --project=. test/runtests.jl --in-process test/sessionstores_tests.jl

# Order check: shuffle file order and item order within each file, from a printed seed. Every
# order must pass (#755), so a red is a test that leans on a neighbour, or a leak in Nitro. Give
# each item its own `App`; the bare global-API calls left are held to a baseline that only shrinks
# (`GLOBAL_API_BASELINE` in `test/harness_manifest.jl`).
julia --project=. test/runtests.jl --shuffle 1234

# Agent-docs reference lint (paths, links, symbols, § anchors, public skill/rule sets, stubs,
# guard/auth keyword signatures)
julia .github/scripts/docs_lint.jl

# Smoke test — loads, routes and serves using NOTHING test-only (Nitro + stdlib).
# Use it when the test environment cannot load on a Julia version.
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

- **CI runs the suite on Julia 1.13 on Linux and Windows at `JULIA_NUM_THREADS` 1 **and** 2**, at
  **`-O0`** (#667), so reproduce a CI red with `julia -O0`: an allocation probe can read differently
  at the default `-O2`. The ubuntu 2-thread leg runs in **shuffled** order, seeded with the run id the
  log prints; reproduce it with `--shuffle <seed>`. A change that only passes single-threaded is not
  green. The matrix comment in `ci.yml` says what the parked macOS legs stop covering.
- **`PormG` is a git-pinned source dependency and a hard test dependency.** Pkg fetches that exact
  commit, so no sibling checkout is needed, and a cold depot needs network.
- **A green suite is evidence that the suite ran.** `test/runtests.jl` refuses an environment missing
  any `[targets].test` entry, and `test/harness_tests.jl` fails on any skip not written down in
  `SKIPS_OK` (`test/harness_manifest.jl`), in every form: `@test_skip`, `@test_broken`,
  `@test ex skip=true` and `@test ex broken=true`.
- **Worktrees.** `bash scripts/worktree_setup.sh [<path>]` gives a fresh worktree the main
  checkout's manifest resolution, so a version difference does not later read as a flake.
