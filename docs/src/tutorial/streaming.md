# Streaming And Server-Sent Events

Most endpoints compute a body and return it. Some cannot: a long import wants to report progress
while it runs, an LLM proxy wants to forward tokens as they arrive, a dashboard wants to be told
when something changed instead of asking every two seconds.

Nitro has two builders for that, and both return an ordinary `Response`, so the middleware
chain applies to them exactly as it does to JSON.

| | [`Res.sse`](@ref) | [`Res.stream`](@ref) |
|---|---|---|
| What the producer writes | `SSEEvent`s | bytes (or strings) |
| Protocol | Server-Sent Events (`text/event-stream`) | anything; `application/octet-stream` unless you set a type |
| Framing | chunked, one chunk per read of the buffered events | chunked, one chunk per read of the buffered bytes |
| Middleware | **applies normally** | **applies normally** |

**Reach for `Res.sse` when the client is a browser's `EventSource`**, and for `Res.stream` for any
other byte stream: an export written row by row, a log tail, a custom framing.

## Server-Sent Events with `Res.sse`

```julia
using Nitro

function ticks(req)
    return Res.sse(req) do events
        for i in 1:10
            write(events, SSEEvent(string(i); event = "tick", id = string(i)))
            Res.pause(events, 1) || break      # the client hung up, or the server is stopping
        end
    end
end

app = App(mod = @__MODULE__)
urlpatterns(app, "", [path("/events", ticks)])
serve(app)
```

The browser side is `EventSource`, which reconnects on its own:

```javascript
const es = new EventSource("/events");
es.addEventListener("tick", e => console.log(e.lastEventId, e.data));
es.onerror = () => {/* EventSource retries by itself; do not reopen here */};
```

`Res.sse` sets `Content-Type: text/event-stream`, `Cache-Control: no-cache` and
`X-Accel-Buffering: no`, declares no `Content-Length`, and therefore streams `Transfer-Encoding:
chunked` — one chunk per event, flushed as it is written. Headers you pass yourself are applied
last, so a `Cache-Control` of your own wins.

### Events are `SSEEvent` values

`SSEEvent` is exported, so `using Nitro` is enough. It is Nitro's own type, not
`HTTP.SSEEvent`, and has no `fields` (a client's parse result, which a server never reads).

```julia
SSEEvent("hello")                                  # data: hello
SSEEvent("hello"; event = "greeting")              # a named event type
SSEEvent("a\nb")                                   # one event, two `data:` lines
SSEEvent("42"; id = "42")                          # sets Last-Event-ID for reconnects
SSEEvent(""; retry = 5000)                         # tell the client how long to wait
```

`event` and `id` are single-line fields and `SSEEvent` **rejects CR and LF in both** (plus NUL in
`id`, which browser parsers require). That is not a formality: a bare carriage return is a valid SSE line terminator, so a value that carries one
could forge extra fields — or an early event boundary — in every connected client. Put untrusted
text in `data`, where line breaks are re-emitted as additional `data:` lines and cannot escape the
event.

### Closing the stream is what ends the response

The response is open until the stream is closed. With the `do`-block form, Nitro closes it when your
producer returns or throws, so you rarely think about it. The form without a producer,
`Res.sse(req)`, hands you the response with the stream still open, and closing it is then yours:

```julia
function manual(req)
    response = Res.sse(req)
    events = response.body::Res.SSEStream
    Threads.@spawn begin
        try
            write(events, SSEEvent("from my own task"))
        finally
            close(events)                      # without this the connection never finishes
        end
    end
    return response
end
```

A producer that returns without closing holds the connection open for the life of the process.

!!! warning "A replaced response orphans the producer"
    The producer form spawns its task when the handler *builds* the response, not when the response
    is written. If a middleware outside the handler then discards that response and returns a
    different one — an error handler converting a later throw into a 500, or your own middleware
    substituting a response — nothing ever drains or closes the `SSEStream`. The producer keeps
    writing into a buffer no one reads, for the life of the process.

    Nitro's framework middleware does not do this (`Cors`, `SecurityHeaders`, the session, CSRF and
    rate-limiter layers all add headers and keep the body), so you hit this only with a custom
    middleware that replaces a response after the handler has run. If you write one, exempt your
    SSE routes from it, or use the form without a producer and spawn the producer yourself so you
    own its lifetime.

### Pace the producer, and check `isopen`

`max_len` caps one serialized event (16 MiB by default, [`Res.SSE_MAX_EVENT_BYTES`](@ref)). The
events the client has not read yet are bounded only loosely: past four times `max_len` (64 MiB at
the default), and never under 16 MiB, the next `write` closes the stream and throws `IOError`, as
it does once the client has gone. So a producer that writes much faster than the client reads holds
that much in memory and then fails. Two habits avoid it:

- give the producer a natural cadence (a [`Res.pause`](@ref), a poll interval, or waiting on a
  `Channel`);
- check `isopen(events)` each iteration. `Res.pause` checks it for you: it returns `false` once the
  stream is closed.

That check is also how a disconnected client stops the *work* rather than merely stopping the
writes. A disconnect closes the stream from underneath the producer, so a loop that tests
`isopen(events)` simply exits on its next pass — nothing is thrown and nothing is logged. A producer
that does not test it instead throws on its next `write`; Nitro treats that as a normal ending too,
at debug level rather than error, because a disconnect is how most SSE connections end. An exception
your producer raises for its own reasons is still reported at error level.

### Keeping the connection alive

Nitro's default timeouts never close a quiet stream. `read_header_timeout` covers only the request
head, and is cleared once the head has arrived; `read_timeout` and `write_timeout` are off unless
you set them (see [`serve`](@ref)). Proxies are less patient. If your stream can be silent for
longer than the proxy's idle timeout, send a heartbeat:

```julia
write(events, SSEEvent(""; event = "ping"))
```

See [Behind a Reverse Proxy](@ref) for the nginx and Caddy configuration — in particular
`proxy_buffering off`, which is the server-side half of the `X-Accel-Buffering: no` header
`Res.sse` already sends.

### Shutdown cuts long-lived connections

A handler that holds its connection for its whole lifetime is **always cut at**
`serve(shutdown_timeout = …)`: the graceful drain has nothing to wait out, so it reaches its
timeout and force-closes. A producer parked in `write` unwinds the moment the socket is torn down.
One parked on a `sleep`, a `Channel` or an `Event` does not, and outlives `terminate` until it next
wakes. So wait between events with [`Res.pause`](@ref), which `terminate` wakes at once:

```julia
function pings(req)
    return Res.sse(req) do events
        while Res.pause(events, 15)
            write(events, SSEEvent(""; event = "ping"))
        end
    end
end

app = App(mod = @__MODULE__)
urlpatterns(app, "", [path("/pings", pings)])
serve(app)
```

`Res.pause(events, 15)` parks for fifteen seconds. It returns `true` to go on, and `false` once
the stream is closed or the server run that served the request begins to stop. A producer looping
on it ends with the server, not up to one interval later. It belongs to that run only: a second
`App` serving in the same process keeps its streams, and the next `serve` of the same app starts
its producers clean. A client that disconnects mid-pause is noticed when the pause ends, so pick
the interval with that lag in mind.

`Res.pause` finds the run through the stream: `Res.sse(req)` and `Res.stream(req)` take the request
so that the stream they build carries the shutdown signal of the run serving it. That is why both
take `req` first, and why any task that holds the stream can call `Res.pause` on it. The producer's
task inherits nothing from the handler's, as in Go, where a goroutine reaches its request's
context only through `r.Context()`.

A producer that waits on something else — a `Channel` of updates, say — still needs a way out at
shutdown. Close the channel from a `LifecycleMiddleware`'s `on_shutdown`, which runs *before* the
drain begins.

Polling `cancel_requested(req)` from the producer is not a substitute: the producer runs on a task
of its own, and that accessor reads the request's state, which only the handler's task may do.

A producer still parked in `sleep` when the process *exits* is woken by the exit itself. Julia
finalizes every `Timer`, and the `sleep` then throws `EOFError`. Nitro treats that as the end of the stream,
not as a failed producer: it closes the stream and logs nothing. See [`terminate`](@ref).

## A byte stream with `Res.stream`

[`Res.stream`](@ref) is `Res.sse` without the event framing: the producer gets a body to write
bytes to, on a task of its own, and the response ends when the producer returns.

```julia
function export_rows(req)
    return Res.stream(req; headers = ["Content-Type" => "text/csv"]) do body
        write(body, "id,name\n")
        for row in rows()
            isopen(body) || break                    # the client left
            write(body, string(row.id, ',', row.name, '\n'))
        end
    end
end

path("/export.csv", export_rows; method = "GET")
```

It is a real response, so `Cors`, [`SecurityHeaders`](@ref), a session `Set-Cookie` and your own
middleware all apply to it, and a middleware that logs the status sees the status the client got.
The rest works as it does for `Res.sse`: `serve(write_timeout = …)` bounds each socket write, a
client that leaves closes the body (`isopen(body)` turns `false` and the next `write` throws
`IOError`, which ends the producer quietly), [`Res.pause`](@ref) waits between writes and wakes at
once on `terminate`, and a live stream is cut at `shutdown_timeout`. A `HEAD` request sends the
head only.

There is no route kind that hands the handler the raw connection: writing there would skip the
response the middleware chain returns, and every header the chain adds. Registering a
`method = "STREAM"` route throws an `ArgumentError` that names `Res.stream`.

## [WebSockets](@id websockets-tutorial)

A WebSocket is the one raw shape left: `path("/ws", handler, method = "WEBSOCKET")`. SSE is
one-directional and rides plain HTTP; prefer it when the client only needs to *listen*. A request
to a WebSocket route that does not ask to upgrade — a browser tab, a proxy that dropped
`Upgrade`/`Connection` — is answered `426 Upgrade Required` with `Upgrade: websocket`, and a
handshake for another protocol version gets `426` with `Sec-WebSocket-Version: 13`; one that
declares the upgrade but is otherwise malformed gets `400`. Every upgrade passes a same-origin
check on the browser's `Origin`; behind a proxy that terminates TLS that check needs to be told the
client's scheme — see [WebSocket upgrades and the Origin check](@ref).

The handler receives a `WebSocket`, Nitro's own (`Nitro.WebSocket`), on `serve` and on Nitro's own
server alike. Its functions are in `Nitro.WebSockets`, called qualified:

```julia
using Nitro

function chat(ws::WebSocket)
    try
        for msg in ws                                # a String (text) or a Vector{UInt8} (binary)
            Nitro.WebSockets.send(ws, "echo: $msg")
        end
    catch e
        e isa WebSocketError || rethrow()            # the client left without a close frame
    end
end

urlpatterns("", path("/ws", chat, method = "WEBSOCKET"))
```

- `Nitro.WebSockets.send(ws, msg)` sends a text message (an `AbstractString`) or a binary one (an
  `AbstractVector{UInt8}`); `Nitro.WebSockets.receive(ws)` waits for the next message.
- Iterating `for msg in ws` ends when the client closes normally; a connection that ends any other
  way throws a `WebSocketError`, whose `message.code` is the close code (1006: no close frame).
- `Nitro.WebSockets.ping(ws)` and `pong(ws)` send control frames; a client's ping is answered for
  you. `close(ws)` sends a close frame and waits up to 5 seconds for the client's.
- When the handler returns, the connection is closed with 1000; when it throws, with 1011.
- A message larger than 16 MiB closes the connection with 1009, whether it arrives in one frame or
  in fragments: a fragmented message is refused before its assembled bytes pass 16 MiB, however
  many fragments it uses. A client that sends faster than the handler receives is closed with 1008
  once its unread messages pass 64 MiB.
- `send` returns when the socket has taken the message. A client that stops reading fills the socket's
  buffers, and then `send` waits. A broadcast that sends to each client in turn stops at that one, and
  nobody after it gets the message. `serve(write_timeout = 30)` ends the wait: a client that takes
  longer than that to accept 64 KiB is disconnected, and `send` throws a `WebSocketError`, so catch it
  per client and go on. It is off by default.
- permessage-deflate is not negotiated.

A test or a script that needs a *client* uses HTTP.jl's: `HTTP.WebSockets.open(url) do ws … end`.

## Streaming a large file

Unrelated to SSE, but the same neighbourhood: `Res.file(req, path)` sends a file over 8 MiB in
64 KiB chunks, so peak memory is a buffer rather than the file; `stream = true` streams a smaller
one too, and `stream = false` reads any file whole. Static mounts follow the same rule above
`stream_threshold` (8 MiB by default). See [`Res.file`](@ref) and [`staticfiles`](@ref).

## Recipe: worker progress over SSE

This is the case [`Workers`](@ref) exists to be paired with — a background job that reports
progress, and a browser that draws a progress bar without polling.

[`Workers.task_events`](@ref Nitro.Workers.task_events) returns that response. The route, its guard
and who the user is stay in your app:

```julia
using Nitro
using Nitro.Workers

app = App(mod = @__MODULE__)

# Whatever your auth stores, this is where it becomes a worker identity.
function owner_for(req)
    user = getuser(req)
    # `Principal.id` is `nothing` for a token with no subject. Refuse it rather than answer a 500.
    user isa Principal && user.id !== nothing && return Owner(user.id)
    user isa AbstractDict && return Owner(string(user["user_id"]))
    throw(Nitro.AuthorizationError("no user on this request"))
end

function start_import(req::Request)
    task_id = submit_task(app, "import", function (task_info)
        for row in 1:100
            update_progress!(task_info, row)
            sleep(0.1)
        end
        return "imported"
    end, owner_for(req))
    return Res.json(Dict("task_id" => task_id))
end

import_events(req::Request, task_id::String) =
    Workers.task_events(req, app, task_id, owner_for(req))

signed_in = [GuardMiddleware(login_required())]
urlpatterns(app, "/api", [
    path("/imports", start_import; method = "POST", middleware = signed_in),
    path("/tasks/<str:task_id>/events", import_events; middleware = signed_in),
])

serve(app; middleware = [worker_startup(app), SessionMiddleware(store = sessions)])
```

The browser gets a `task` event with the status and the progress, at once and after each change, and
one `end` event with the final status:

```js
const source = new EventSource(`/api/tasks/${encodeURIComponent(taskId)}/events`);
source.addEventListener("task", (e) => {
  const { status, progress } = JSON.parse(e.data);
  bar.value = progress;
});
source.addEventListener("end", (e) => {
  source.close();                       // or the browser reconnects
  show(JSON.parse(e.data).status);      // COMPLETED, FAILED, CANCELLED or NOT_FOUND
});
```

**Close it at `end`.** An `EventSource` reconnects whenever a response ends. One that is not closed
comes back once and gets a `204`, which stops it. After a lost connection or a server restart, the
reconnect is what you want: it goes on from the task's current state.

### Which authentication works

`EventSource` cannot send an `Authorization` header. It does send cookies, so with **cookie sessions**
the code above works as it is. (On another origin, pass `{ withCredentials: true }` and allow
credentials in [`Cors`](@ref).)

With **bearer tokens**, read the stream with `fetch`, which can send the header. Never put the token in
the URL instead: URLs end up in access logs, in the history and in `Referer` headers.

```js
async function watchTask(taskId, token, onEvent) {
  const response = await fetch(`/api/tasks/${encodeURIComponent(taskId)}/events`,
                               { headers: { Authorization: `Bearer ${token}` } });
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
  let text = "";
  for (;;) {
    const { value, done } = await reader.read();
    if (done) return false;                     // cut before the end: call it again
    text += value;
    const frames = text.split("\n\n");
    text = frames.pop();
    for (const frame of frames) {
      const field = (name) => frame.split("\n").find((l) => l.startsWith(name + ": "))?.slice(name.length + 2);
      if (!field("event")) continue;            // a keep-alive comment
      onEvent(field("event"), JSON.parse(field("data")));
      if (field("event") === "end") return true;
    }
  }
}
```

### Limits worth knowing

**About six streams per browser.** Over HTTP/1.1, which is what Nitro speaks, a browser opens some six
connections to one site, over all its tabs. Six open streams leave none for ordinary requests. Show
one stream per page, or put a proxy that speaks HTTP/2 in front.

**Progress is in-process.** `update_progress!` writes the live `TaskInfo` object, not the store. On the
node that runs the task, the stream sees each change within 250 ms. On another node it reads the store
once per second and sees the status, but the progress only at the end. A run of an
[external queue](@ref External-Queues) is the exception: its consumer stores the progress at each
heartbeat.

**A closed page is noticed at the next write**, so a stream of a quiet task can stay open for about
30 seconds after the page is gone. A phone that loses its network closes nothing: its stream stays until
the operating system gives up on the connection, which can take many minutes. A runtime serves 1,000 streams at once (`max_task_streams` on
[`WorkerRuntime`](@ref Nitro.Workers.WorkerRuntime)) and answers `503` past that. One user has at most 100 of them
(`max_task_streams_per_owner`), and gets a `429` past that.

**Task ids are strings, not UUIDs.** `submit_task` returns `"<user_id>::<task_key>"` for a
user-scoped task, so the route converter is `<str:task_id>`. Do not split the id on `:` in the
browser: the user id is part of the key, and a truncated id is another task.

**Only the status and the progress are sent.** The result never is: read it with `get_task_status`
once the task ends. `include_error = true` adds the stored error text to `end`. It is internal text,
so turn it on only if your tasks' errors are fit for the user. A task has no other message to show.

### Authorization is not optional here

`task_events` authorizes against the `Owner` you pass, when the stream opens and at every read after
that: a caller may see a task they own or watch, and nothing else. Passing `System()` bypasses that check entirely, so never build it from
request data. The `GuardMiddleware(login_required())` on the route and the `Owner` derived from the
authenticated identity are two different checks and you want both: the guard decides whether there
is a user, the `Owner` decides which tasks that user can see.
