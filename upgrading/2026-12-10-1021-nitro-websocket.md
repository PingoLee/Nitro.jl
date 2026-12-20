## A WebSocket handler takes `Nitro.WebSocket`, and its functions are `Nitro.WebSockets.*`

- **Version**: Unreleased
- **Nitro ref**: #1021 step 5; `src/websockets.jl`, `src/core/transport.jl` (`_upgrade_websocket!`),
  `src/core/h1server.jl`; `test/websocket_tests.jl`, `test/websocket_codec_tests.jl`
- **Recorded**: 2026-12-10
- **Severity**: breaking, for every `method = "WEBSOCKET"` route (and every route whose handler's
  first argument is typed as a WebSocket). Nothing changes on the wire: the handshake, the 426/400
  answers, the Origin check, `WebSocketOrigins` and `max_upgraded_connections` behave as before.

### What changed

A WebSocket handler used to receive HTTP.jl's `HTTP.WebSockets.WebSocket`, built by
`HTTP.WebSockets.upgrade` over HTTP.jl's `HTTP.Stream`. That stream exists only inside HTTP.jl's
server, which Nitro is replacing with its own (#1021), so Nitro now ports the server half of
HTTP.jl 2.16's WebSocket and owns the type.

- **Before:** the handler took `ws::HTTP.WebSockets.WebSocket` and called `HTTP.WebSockets.send`,
  `receive`, `ping`, `pong` and `close` on it, and caught `HTTP.WebSockets.WebSocketError`.
- **Now:** the handler takes `ws::Nitro.WebSocket` (exported as `WebSocket`) and calls the same
  functions from `Nitro.WebSockets`: `Nitro.WebSockets.send`, `receive`, `ping`, `pong`,
  `isclosed`, plus `close(ws)` and `for msg in ws`, with the same meanings. A failure is a
  `Nitro.WebSocketError` (exported), whose `message` is a `Nitro.WebSockets.CloseFrameBody` with
  `code` and `reason`, as before.
- **The same on both servers:** `serve`, and Nitro's own HTTP/1.1 loop, which answered a WEBSOCKET
  route `501` until now.
- **Not ported:** permessage-deflate, which Nitro never negotiated, and HTTP.jl's client
  (`HTTP.WebSockets.open`). A client, a test's included, keeps using HTTP.jl's, which the app
  adds to its own dependencies since #1049 (same train; the entry *Nitro no longer brings HTTP.jl*).

`HTTP.WebSockets.send(ws, …)` on a `Nitro.WebSocket` is a `MethodError`: the functions are Nitro's
own, not methods added to HTTP.jl's.

An app that wrote `ws::WebSocket` after `using Nitro` already names the new type, since Nitro
exported HTTP.jl's under that name; only its calls change. An app that imported
`using HTTP.WebSockets: send, receive` for its handlers must import Nitro's instead.

### How to find the calls to migrate

```bash
rg -n 'WebSockets\.(WebSocket|WebSocketError|send|receive|ping|pong)' <app>/src <app>/test
rg -n 'using HTTP\.WebSockets' <app>/src
```

Leave the matches in client code (`HTTP.WebSockets.open` and the calls on its socket) alone.

### Migrate your app

```julia
# ✗ before
using HTTP
function chat(ws::HTTP.WebSockets.WebSocket)
    try
        for msg in ws
            HTTP.WebSockets.send(ws, "echo: $msg")
        end
    catch e
        e isa HTTP.WebSockets.WebSocketError || rethrow()
    end
end

# ✓ after
using Nitro
function chat(ws::WebSocket)
    try
        for msg in ws
            Nitro.WebSockets.send(ws, "echo: $msg")
        end
    catch e
        e isa WebSocketError || rethrow()
    end
end
```
