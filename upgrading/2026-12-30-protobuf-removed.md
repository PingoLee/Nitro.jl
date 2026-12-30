## ProtoBuf support is removed

- **Version**: Unreleased
- **Nitro ref**: `ext/ProtoBufExt.jl`, `src/exts.jl`
- **Recorded**: 2026-12-30
- **Severity**: breaking

### What changed

`ProtoBuffer{T}` and `protobuf` are gone, with the extension that loaded beside ProtoBuf.jl. Nitro serves JSON APIs,
and protobuf's main use on the web, gRPC, needs HTTP/2, which Nitro does not speak. Keeping untrusted bodies bounded
meant overriding ProtoBuf.jl's internals, and ProtoBuf.jl 1.3.1 changed them: a deeply nested body was no longer
refused.

**An application that takes `ProtoBuffer{T}` from a client and stays on an earlier Nitro** should hold ProtoBuf.jl at
1.3.0 in its own `[compat]`: `ProtoBuf = "=1.3.0"`.

### How to find the calls to migrate

```bash
grep -rnE 'ProtoBuffer|\bprotobuf\(' --include=*.jl .
```

### Migrate your app

Use `Json{T}` where you own the client. Where the other side speaks only protobuf, decode the bytes in the handler:

```julia
# ✗ before
path("/readings", (req, body::ProtoBuffer{Reading}) -> store(body.payload); method = "POST")

# ✓ after
using ProtoBuf: ProtoDecoder, decode

function readings(req::Request)
    reading = decode(ProtoDecoder(IOBuffer(binary(req))), Reading)
    return store(reading)
end
path("/readings", readings; method = "POST", max_body_bytes = 64 * 1024)
```

**ProtoBuf.jl's own decoder does not bound what a body can ask for.** A few bytes can make it allocate gigabytes, and a
nested body can overflow the stack. Decode only what a client you trust sent, behind authentication. A body it
cannot decode throws in your handler, which is a `500` unless you catch it.
