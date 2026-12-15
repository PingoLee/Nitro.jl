# Responses

`Res` is the response-building namespace for handlers: `Res.json`, `Res.html`, `Res.send`, `Res.status`,
`Res.file`, `Res.redirect`, `Res.sse` and `Res.stream`. The bare names `text`, `json` and `binary` are *request body
parsers* (see [Request Body Parsers](@ref)), not response builders.

`Res.sse` is the one builder whose body is not materialized when it returns — it opens a
Server-Sent Events stream that a producer fills afterwards. `Res.pause` is the wait between two of
its events, and it returns early when the server shuts down. See
[Streaming And Server-Sent Events](@ref) for the shape and its limits.

```@docs
Res
Res.json
Res.html
Res.send
Res.status
Res.file
Res.redirect
Res.sse
Res.SSEEvent
Res.SSEStream
Res.stream
Res.ByteStream
Res.pause
Res.SSE_MAX_EVENT_BYTES
Res.STREAM_MAX_WRITE_BYTES
```

## WebSockets

A `method = "WEBSOCKET"` route's handler takes a [`WebSocket`](@ref Nitro.Core.WebSockets.WebSocket),
on `serve` and on Nitro's own server alike. Its functions live in `Nitro.WebSockets` and are called
qualified (`Nitro.WebSockets.send(ws, msg)`), since a bare `send` would clash with `Sockets.send`. See
[WebSockets](@ref websockets-tutorial) for a handler.

```@docs
Nitro.Core.WebSockets
Nitro.Core.WebSockets.WebSocket
Nitro.Core.WebSockets.WebSocketError
Nitro.Core.WebSockets.CloseFrameBody
Nitro.Core.WebSockets.send
Nitro.Core.WebSockets.receive
Nitro.Core.WebSockets.ping
Nitro.Core.WebSockets.pong
Nitro.Core.WebSockets.isclosed
Nitro.Core.WebSockets.isok
```
