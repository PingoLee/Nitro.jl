## `serve(write_timeout = …)` also bounds what a WebSocket sends (#1149)

- **Version**: Unreleased
- **Nitro ref**: [#1149](https://github.com/PingoLee/Nitro.jl/issues/1149) ; `src/websockets.jl`, `src/core/h1conn.jl`
- **Recorded**: 2026-12-24
- **Severity**: behavior change, only for an app that sets `write_timeout` and has WebSocket routes

### What changed

A WebSocket had no write deadline, whatever `write_timeout` said, so a client that stopped reading
blocked `Nitro.WebSockets.send` for as long as it stayed connected. Now, with `write_timeout` set, a
client that takes longer than it to accept 64 KiB is disconnected. `send`, `ping` and `pong` then throw
the `WebSocketError` they already threw on a closed socket (code 1006). A large message to a slow client
that keeps reading is not cut. With `write_timeout` off, the default, nothing changes.

### How to find the calls to migrate

```bash
grep -rnE 'write_timeout|"WEBSOCKET"' --include=*.jl .
```

An app with both needs the edit below where it sends to a client from outside that client's own handler.

### Migrate your app

```julia
# ✗ before: one stalled client blocked the loop, and now one ends it
for ws in clients
    Nitro.WebSockets.send(ws, msg)
end

# ✓ after: a client that is gone does not stop the others
for ws in clients
    try
        Nitro.WebSockets.send(ws, msg)
    catch e
        e isa WebSocketError || rethrow()
    end
end
```
