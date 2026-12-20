## `multipart`, `getfiles`, `getpost`, `payload`, `Files{…}`, `MultipartForm{T}`: a malformed multipart body is a `400`, and a part's headers are capped

- **Version**: Unreleased
- **Nitro ref**: #965 ; `src/utilities/multipart.jl`, `src/utilities/bodyparsers.jl` (`multipart`),
  `src/constants.jl` (`MULTIPART_MAX_PART_HEADERS`, `MULTIPART_MAX_PART_HEADER_BYTES`);
  `test/multipart_parser_tests.jl`
- **Recorded**: 2026-12-02
- **Severity**: behavior change. A request that bound as an empty form now answers `400`: before
  the handler runs for the `Files{…}`/`MultipartForm{T}` extractors, and at the call for
  `multipart`, `getfiles`, `getpost` and `payload`, which throw a `ValidationError`.

### What changed

Nitro now parses `multipart/form-data` with a parser of its own, instead of
`HTTP.parse_multipart_body`. Every well-formed body parses as before: the same fields, filenames,
content types and bytes. Two kinds of body are now refused with a `ValidationError`, which Nitro
answers with a `400`:

- **A malformed body**, one HTTP.jl's parser rejects: a missing closing boundary, a boundary line
  not followed by CRLF, a part with no blank line after its headers, an empty part, the boundary in
  the middle of a line, bare-LF line breaks, and so on. Until now `multipart` swallowed the parse
  error and returned **an empty `Dict`**, so `getpost` read as no fields, `getfiles` as no files,
  and a handler could not tell a broken upload from an empty form. `payload(req)` merged it in as
  nothing. That includes a JSON or urlencoded body sent under a `multipart/form-data; boundary=…`
  type, which now throws from `payload` and `getpost` too. The message names what was
  wrong, never the body's bytes: `The multipart body is malformed: its closing boundary delimiter
  is missing`.
- **A part whose header section is over 32 lines or 16 KiB** (the blank line that ends it
  included). Nothing capped this before. Real clients send one or two headers per part, so no
  browser, `curl` or `HTTP.Form` upload comes near it. The message:
  `The multipart body is refused: a part has more than 32 headers`. The cap also bounds the CPU a
  part can cost: HTTP.jl's header parsing grows faster than linearly with a header's length (a
  256 KB `Content-Disposition` took about half a second), and the scan for the end of a part's
  headers now stops at 16 KiB.

Nothing changes for a request that is not `multipart/form-data`, names no usable boundary, or has
no body (still an empty `Dict`), for a part with no quoted `name="…"` (still skipped), for a body
over the part cap (still the `400` *The multipart body has more than N fields*), or for any
well-formed body.

### How to find the calls to migrate

Look for the multipart readers, then for handler code that treats an empty result as "nothing was
uploaded":

```bash
rg -n 'multipart\(|getfiles|getpost|payload\(|MultipartForm|Files\{' <app>/src <app>/test
```

A handler that binds the form through `Files{…}` or `MultipartForm{T}` needs no edit: a malformed
body never reaches it. One that calls `multipart`, `getfiles`, `getpost` or `payload` gets the
`ValidationError` at that call, which becomes a `400` unless the handler catches it, so check any
broad `try`/`catch` around those calls, and any work the handler does before them. Also edit the
handlers that branch on an empty form, and any test that posts a deliberately broken body and
expects a `200` or an empty result.

### Migrate your app

```julia
# ✗ before: a malformed body read as an empty form, so it took the "no upload" branch
function upload(req)
    files = getfiles(req)
    isempty(files) && return Res.json(Dict("error" => "attach a file"); status = 422)
    store!(files)
    return Res.status(204)
end

# ✓ after: the same handler is correct as written: `getfiles` throws on a malformed body, which is
# answered with a 400, so an empty `files` means the client attached no file. To answer in your own
# shape, catch the error where you read the form:
form = try
    multipart(req)
catch e
    e isa ValidationError || rethrow()
    return Res.json(Dict("error" => "the upload could not be read"); status = 400)
end
```

A test that sent a broken body and asserted an empty result now asserts the refusal (with Nitro's
own `Request` since #1049, same train):

```julia
# ✗ before
@test isempty(multipart(Request("POST", "/", ["Content-Type" => "multipart/form-data; boundary=x"], "garbage")))
# ✓ after
@test_throws ValidationError multipart(Request("POST", "/", ["Content-Type" => "multipart/form-data; boundary=x"], "garbage"))
```
