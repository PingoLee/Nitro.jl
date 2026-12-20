## Accepted connections get Go's TCP keepalive: a vanished peer is dropped after about 150 s

- **Version**: Unreleased
- **Nitro ref**: #1050 ; `src/core/h1server.jl` (`_h1_keepalive!`), `src/constants.jl`
  (`H1_KEEPALIVE_IDLE_S`, `H1_KEEPALIVE_INTERVAL_S`, `H1_KEEPALIVE_COUNT`); `test/h1server_tests.jl`
- **Recorded**: 2026-12-13
- **Severity**: behavior change, visible to clients only. No app code changes; recorded so a reader
  of the log knows why a silent peer now goes away sooner.

### What changed

Every connection `serve` accepts had `SO_KEEPALIVE` on, with the kernel's timing: on Linux the
first probe after 7200 s of silence, then one every 75 s, and the connection dropped after 9
unanswered, so a client that vanished without closing (powered off, a NAT that forgot the mapping,
a cable pulled) was noticed after about 2 h 11 min. Nitro now sets Go's timing on each accepted
connection, as Go's `net` package does: 15 s idle, 15 s between probes, 9 probes. Such a peer is
dropped after about 150 s.

Where it shows: a **WebSocket**, which arms no idle deadline of its own, held its task, socket and
unread messages for those two hours, and now holds them for about two and a half minutes. Its
handler sees the socket close as it would for any peer that went away. An HTTP/1.1 keep-alive
connection is unaffected in practice: `idle_timeout` (120 s by default) ends an idle one first.

A live client answers the probes from its kernel, whatever its application does, so an idle but
reachable WebSocket is never dropped by this. The setting is best effort: on a platform that lacks
one of the options, the connection is served on the kernel's timing, and a `@debug` record says so
once.

### How to find the calls to migrate

No grep: no app code changes. The values are not `serve` keywords.

### Migrate your app

```julia
# Nothing to change. The same call now drops a peer that vanished after about 150 s:
serve(app)
```
