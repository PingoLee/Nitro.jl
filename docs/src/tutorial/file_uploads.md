# File Uploads

Nitro.jl supports `multipart/form-data` file uploads, including **multiple files** in a single request. This is useful when users need to upload `.xlsx`, `.dbf`, `.csv`, or any other file types.

Just like Django separates **views** (logic) from **urls** (routing), in Nitro you define your
handler functions in a dedicated file and wire them up in a routes file. This keeps large
applications organized and testable.

## FormFile

Every uploaded file is represented as a [`FormFile`](@ref). Its fields:

| Field          | Type             | Description                                      |
|----------------|------------------|--------------------------------------------------|
| `name`         | `String`         | The form field name                              |
| `filename`     | `String`         | The original filename sent by the client         |
| `content_type` | `String`         | MIME type (e.g. `"application/octet-stream"`)    |
| `data`         | `Vector{UInt8}`  | Raw bytes, for a file held in memory             |

A file can be held in memory or on disk. These work on both:

| Call                          | What it does                                                        |
|-------------------------------|---------------------------------------------------------------------|
| `filesize(f)`                 | Its size in bytes                                                   |
| `open(f)`, `open(fn, f)`      | A readable stream over its bytes                                    |
| `read(f)`, `read(f, String)`  | A copy of its bytes                                                 |
| `mv(f, dest; force = false)`  | Keep the file, at `dest`                                            |

- **`f.data` throws on a file held on disk**, with a message that names `read(f)`. Prefer the calls
  above, which do not depend on where the file is.
- **`mv` never leaves part of a file at `dest`**, and works across file systems. It throws when `dest`
  exists, unless `force = true`, and always when `dest` is a directory.
- **The saved file is readable and writable by its owner only** (`0600`). Use `chmod` when another user,
  such as the web server's, has to read it.
- **A file on disk is removed when its request ends.** `mv` it to keep it.

!!! warning "Never trust `filename` — sanitize before writing to disk"
    `FormFile.filename` is attacker-controlled. Writing it directly —
    `mv(f, joinpath("uploads", f.filename))` — is a **path-traversal**
    vulnerability: a client can send `../../etc/cron.d/evil` or an absolute path
    and escape your upload directory. Always reduce the filename to a bare,
    validated basename first. The examples below use this helper:

    ```julia
    # Strip any directory components and reject empty / dot names.
    function safe_filename(name::AbstractString)
        base = basename(name)                       # drops ".." / "/" path parts
        (isempty(base) || base in (".", "..")) && return string("upload_", rand(UInt32))
        return base
    end
    ```

    For stronger guarantees, generate your own name (e.g. a UUID) and keep the
    original only as metadata, as the worker example near the end does.

## Project structure

For a module that handles file uploads the recommended layout is:

```
src/
├── Handlers/
│   └── UploadHandlers.jl   # handler functions (the "views")
└── Routes.jl               # urlpatterns (the "urls")
```

## Handlers (the "views")

Define your handler functions in `src/Handlers/UploadHandlers.jl`.
Each function receives the request and typed extractor parameters — Nitro injects values automatically.

### Low-level: `multipart(req)`

Use `multipart` when you need to inspect every field before deciding what to do:

```julia
# src/Handlers/UploadHandlers.jl
module UploadHandlers

using Nitro

export upload_mixed

function upload_mixed(req)
    parts = multipart(req)

    # Text field
    description = get(parts, "description", "")  # => String

    # Single file field
    doc = get(parts, "document", nothing)         # => FormFile or nothing
    isnothing(doc) && return Res.json(Dict("error" => "document field is required"); status=400)

    # Multiple files under the same field name
    attachments = get(parts, "attachments", FormFile[])
    attachments = attachments isa FormFile ? [attachments] : attachments

    for f in attachments
        mv(f, joinpath("uploads", safe_filename(f.filename)); force = true)
    end

    return Res.json(Dict(
        "description" => description,
        "document"    => doc.filename,
        "attached"    => length(attachments),
    ))
end

end # module UploadHandlers
```

A body that is not well-formed `multipart/form-data` (a missing closing boundary, a part with no
blank line after its headers, …) is a client error. The `Files`/`MultipartForm` extractors refuse
it with a `400` before your handler runs; `multipart`, `getfiles`, `getpost` and `payload` throw a
`ValidationError` where you call them, which Nitro answers with a `400` unless you catch it. A
broken body never reads as an empty form. An empty result can still mean a request that names
no boundary, or a part whose `Content-Disposition` has no quoted `name="…"` (such a part is skipped,
as HTTP.jl and Go's `mime/multipart` skip it).

### Using the `Files` extractor

For structured handlers, declare `Files{T}` parameters. Nitro parses the multipart body
and injects values automatically — no manual parsing needed.

**Single file** — parameter name must match the form field name:

```julia
# src/Handlers/UploadHandlers.jl
module UploadHandlers

using Nitro

export upload_single, upload_all

function upload_single(req, document::Files{FormFile})
    file = document.payload

    mv(file, joinpath("uploads", safe_filename(file.filename)); force = true)

    return Res.json(Dict(
        "saved"        => file.filename,
        "content_type" => file.content_type,
        "size"         => filesize(file),
    ))
end

function upload_all(req, files::Files{Vector{FormFile}})
    all_files = files.payload

    for f in all_files
        mv(f, joinpath("uploads", safe_filename(f.filename)); force = true)
    end

    return Res.json(Dict(
        "count" => length(all_files),
        "names" => [f.filename for f in all_files],
    ))
end

end # module UploadHandlers
```

### Using the `MultipartForm` extractor (text fields **and** files)

`Files{T}` only extracts files. When a request mixes **typed text fields and files** in the
same `multipart/form-data` body — the common "metadata + upload" case — declare a
`MultipartForm{T}` parameter. Nitro parses the body once and binds every field of `T` by
its type, with validation and automatic `400` responses on bad input.

```julia
struct ImportUpload
    user_id  :: String
    ibge_id  :: Int                       # text field, parsed to Int
    dry_run  :: Union{Nothing, Bool}      # optional — `nothing` when absent
    tags     :: Vector{String}            # repeated text fields
    files    :: Vector{FormFile}          # all files under the "files" field
end

# Optional: a validator runs automatically; returning `false` → 400
Nitro.validate(u::ImportUpload) = u.ibge_id > 0 && !isempty(u.user_id)

function upload_mixed(req, upload::MultipartForm{ImportUpload})
    data = upload.payload                 # fully typed ImportUpload

    for f in data.files
        mv(f, joinpath("uploads", safe_filename(f.filename)); force = true)
    end

    return Res.json(Dict(
        "user_id" => data.user_id,
        "ibge_id" => data.ibge_id,
        "dry_run" => data.dry_run,
        "files"   => [f.filename for f in data.files],
    ))
end
```

Field binding rules:

| Field type in `T`           | Bound from                                        |
|-----------------------------|---------------------------------------------------|
| `String`                    | single text field (matched by field name)         |
| `Int`, `Float64`, `Bool`, … | single text field, parsed (a float must be finite) |
| an `@enum`, `Date`, `DateTime`, `Time`, `UUID`, … | single text field, parsed as in `Form{T}` |
| a `Vector` of any type above | all text fields sent under that name, in order, each parsed as a single one is |
| `FormFile`                  | single uploaded file                              |
| `Vector{FormFile}`          | all uploaded files under that name                |
| `Union{X, Nothing}`         | optional — binds to `nothing` when the field is absent |

An `@enum` is the way to say "one of these": any other text is a `400`, and the list reaches the
[OpenAPI document](openapi.md). A type of your own binds when it has a `Base.parse(::Type{T}, ::String)` method.

A field of any other type, such as a struct, a `Dict` or a `Vector` of either, is an `ArgumentError` when the route is
registered, even when it has a default: no form could fill it.

`T` only needs to be constructible from its fields in declaration order, so a plain `struct`
or a `@kwdef struct` both work. With a `@kwdef struct`, a field's default is used when that
field is absent from the body (a `Union{…, Nothing}` field still binds to `nothing` when
absent, which takes precedence over a default). A missing required field, an unparseable
value, or a failing `validate(::T)` all raise a `ValidationError`, which Nitro turns into a
`400` response. A request that is not `multipart/form-data` at all is a `415` instead.

A text field must be valid UTF-8, and a text part that declares another `charset` is a `400`
([Text is valid UTF-8](@ref body-utf8)). A file's bytes are never checked.

## Routes (the "urls")

Wire everything up in `src/Routes.jl`. Handlers are just regular functions referenced by name:

```julia
# src/Routes.jl
module Routes

using Nitro
using ..UploadHandlers

export urlpatterns

function urlpatterns(config)
    return [
        path("/api/upload",          UploadHandlers.upload_mixed,  method="POST"),
        path("/api/upload/single",   UploadHandlers.upload_single, method="POST"),
        path("/api/upload/multiple", UploadHandlers.upload_all,    method="POST"),
    ]
end

end # module Routes
```

## Best Practices for Large Systems

If your system processes very large files (e.g. 100MB+ `.dbf` or `.xlsx` files) or requires
complex validation/import steps, **never process the file directly in the request handler.**
This blocks the thread and causes client timeouts.

!!! warning "Raise `max_body_bytes` first"
    `serve(app)` refuses a request body over **64 MiB** with a `413` before your handler runs, so
    a 100 MB upload is rejected by default and the pattern below never gets a chance to stage it.
    A client that declares the length, as every browser does, gets that `413` as plain text, before any
    middleware and before your `error_response`: have the page act on the status, not on the body.
    Raise it on the upload route alone, to at least the largest file you accept, and leave every
    other route at the server's ceiling:

    ```julia
    path("/api/upload/single", UploadHandlers.upload_single;
         method = "POST", max_body_bytes = 200 * 1024^2)
    ```

    `serve(app; max_body_bytes = …)` moves the ceiling of every route that sets none, and `nothing`
    there (`0` on a route) removes it, for when a reverse proxy already caps bodies upstream. The
    whole body is still buffered in memory before staging, so the ceiling you choose is also the
    memory a single upload can claim, unless the route sets `stream_body = true`: see
    [An authenticated upload that is never held in memory](@ref).

    **The ceiling applies before your authentication runs.** A client that has not logged in can
    send a route's whole allowance, so set `max_concurrent_requests`
    with it ([Bounding requests in flight](@ref)).

    The number of *parts* is capped separately: more than `serve(app; max_fields = …)` parts
    (default 1000) is a `400`. Raise it for a form that uploads more files than that at once.
    A part whose header section is over 32 headers or 16 KiB is a `400` as well (a header folded
    over several lines counts once); real clients send one or two headers per part, and this cap
    is not configurable.

Instead, follow this **Stage & Work** pattern:

1. **Stage** — move the file to a staging directory with `mv` and get a path.
2. **Submit** — enqueue a background `Nitro.Workers` task with that path.
3. **Notify** — return a `task_id` immediately so the client can poll for status.

**Handler** (`src/Handlers/ImportHandlers.jl`):

```julia
module ImportHandlers

using Nitro
using UUIDs
import ..app   # the handle your app module defines before it includes the handlers

export submit_import

const STAGING_DIR = "data/tmp"

function submit_import(req, upload::Files{FormFile})
    file = upload.payload

    # Scope the task to its owner. `getuser(req)` is `nothing` unless auth middleware
    # ran — the route below carries `login_required()` — and a token with no subject
    # claim still authenticates, with `principal.id === nothing`. REFUSE both rather than
    # falling back to a shared name like "anonymous": every such caller would become ONE
    # worker identity, able to read and cancel each other's imports. An
    # `AuthorizationError` is answered with a 403.
    principal = getuser(req)
    (principal === nothing || principal.id === nothing) &&
        throw(Nitro.AuthorizationError("no user subject on this request"))
    owner = Nitro.Workers.Owner(principal.id)

    # 1. Stage to disk — the UUID task_key is the real identity; the original
    #    filename is sanitized to a bare basename so it can't traverse paths.
    task_key   = "import_$(uuid4())"
    staged_path = joinpath(STAGING_DIR, "$(task_key)_$(safe_filename(file.filename))")
    mkpath(dirname(staged_path))
    mv(file, staged_path)

    # 2. Offload to a background worker
    # The worker reads from disk so the request memory is freed immediately.
    # Returns the STORED id ("<user_id>::import_<uuid>"), not task_key — stage the
    # file under task_key, but hand the client back what the submit returned.
    task_id = Nitro.Workers.submit_queued_task(
        app,
        "import_queue",
        task_key,
        (task) -> MyImportModule.process(staged_path),
        owner,
    )

    # 3. Return immediately
    return Res.json(Dict(
        "status"    => "queued",
        "task_id"   => task_id,
        "check_url" => "/api/worker/status/$task_id",
    ))
end

end # module ImportHandlers
```

**Routes** (`src/Routes.jl`):

```julia
path("/api/import", ImportHandlers.submit_import, method="POST",
     middleware=[GuardMiddleware(login_required())]),
```

**Server** — the submit above names `app`, so the worker runtime must be installed there, with
`import_queue` in its `queues`. `worker_startup(app; …)` does both:

```julia
serve(app; middleware = [worker_startup(app; queues = ["import_queue"])])
```

Without it the submit is refused with `WorkerUnavailableError`, a `503`: a task call never falls
back to a runtime the app did not install.

### An authenticated upload that is never held in memory

With `stream_body = true` the guard runs before the body is read, and a file over 1 MiB is written to
disk as it arrives. The handler above needs no change, because it already moves the file with `mv`:

```julia
auth = BearerAuth(jwt_validator(ENV["JWT_SECRET"]))

path("/api/import", ImportHandlers.submit_import;
     method = "POST",
     stream_body = true,                 # middleware first, then the body, large files on disk
     max_body_bytes = 2 * 1024^3,        # what this route accepts
     middleware = [auth, GuardMiddleware(login_required())])
```

```julia
serve(app; spool_dir = "/var/lib/myapp/spool",
      middleware = [worker_startup(app; queues = ["import_queue"])])
```

**`mv` the file before you submit the task.** A file on disk belongs to its request and is removed when
the request ends, so a task that got the `FormFile` itself would find nothing to read. When
`spool_dir` and the destination are on one file system, `mv` is a rename and copies nothing.

A rejected import leaves the staged file behind, as in any handler that stages: remove it when the
submit throws.

[Reading the body after the middleware](@ref stream-body) has the rules, and
[Deployment](@ref stream-body-disk) what to plan for on disk.

## Sending multipart requests (client side)

Use `HTTP.jl` to build multipart requests from the client. Nitro does not bring HTTP.jl:
add it to the client's own project first (`pkg> add HTTP`), and load it with `import HTTP`, so its
`Form` does not clash with Nitro's.

```julia
import HTTP

body = HTTP.Form(Dict(
    "file1" => open("data.dbf"),
    "file2" => HTTP.Multipart("sheet.xlsx", open("sheet.xlsx"),
                    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"),
    "description" => "My data files",
))

HTTP.post("http://localhost:8080/api/upload", [], body)
```

## API Reference

[`FormFile`](@ref), [`multipart`](@ref), [`Files`](@ref) and [`MultipartForm`](@ref) are
documented in [Requests And Extractors](@ref).
