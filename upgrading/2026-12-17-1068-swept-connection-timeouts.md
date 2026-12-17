## `read_header_timeout` and `idle_timeout` fire up to 1 s late

- **Version**: Unreleased
- **Nitro ref**: #1068; `src/core/h1conn.jl` (the *Deadlines* section, `H1Conn.deadline_ns`),
  `src/core/h1server.jl` (`H1SweepTask`, `_h1_sweep!`); `test/h1server_tests.jl`
- **Recorded**: 2026-12-17
- **Severity**: behavior. No code stops working, and with the defaults (15 s and 120 s) nothing an
  operator would notice changes. A test or a monitor that times either timeout to the millisecond
  needs a looser bound.

### What changed

`serve`'s `read_header_timeout` and `idle_timeout` used to arm the connection's socket deadline,
exactly, three times per keep-alive request. Now the connection only records the instant, and one
task per server closes, once a second, every connection past it. So each fires **between its
deadline and one second after it, never before**: a 15 s head timeout closes a slow head between 15
and 16 s, a 120 s idle timeout an idle connection between 120 and 121 s.

What each does when it fires is unchanged: a slow or silent head is answered `408` and closed, an
idle keep-alive connection is closed without a word.

Why: each change of the socket deadline took a lock that every socket in the process shares, on
the one interactive thread that reads every connection at `--threads=N,1`. On a route that does no
work, that was about a tenth of the throughput (#947, #1068).

### What does not change

- `read_timeout` and `write_timeout` stay exact, and so do the head and idle waits when their own
  timeout is `0` and `read_timeout` takes their place.
- The defaults, the keywords, their `_ns` spellings, and what `0` means.
- `handler_timeout`, the lingering close, the `413`'s swallow and the drain `terminate` runs.

### Who this affects

Code that asserts how long a connection takes to be closed or answered `408` under these two
timeouts: a test that sets one to a fraction of a second and checks the close within a tight
window, or a monitor that expects a slow client to be cut at an exact instant.

### How to find the calls to migrate

```bash
# Every place an app sets or times either of the two timeouts.
rg -n 'read_header_timeout|idle_timeout' <app>/src <app>/test <app>/config
```

### Migrate your app

| Before | After |
|---|---|
| A test asserting a close within `idle_timeout + 0.1` s | Within `idle_timeout + 1 + slack` s, where `slack` covers your CI's scheduling (Nitro's own tests use 0.75 s) |
| A test asserting a `408` within `read_header_timeout + 0.1` s | Within `read_header_timeout + 1 + slack` s |
| `serve(app; read_header_timeout = 0.5)`, relying on half a second | Size it in whole seconds: a value under about 2 s is dominated by the sweep's one-second granularity. For an exact sub-second bound on the head, `serve(app; read_header_timeout = 0, read_timeout = 0.5)`: the head then falls back to `read_timeout`, which stays exact, and which bounds the body too |
