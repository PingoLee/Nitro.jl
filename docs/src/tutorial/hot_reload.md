# Development Hot Reload

This guide explains how to use `Revise.jl` with Nitro during development without loading `Revise` in production.

The intended workflow is:

- development sessions load `Revise`
- production sessions load only `Nitro`

Nitro integrates with `Revise` as an optional package extension, so hot reload is only active when `Revise` is actually loaded.

## When To Use This

Use hot reload when you are actively editing routes, middleware, or app code and want the running server to pick up changes without restarting the whole Julia session.

Use normal startup in production, CI, or any deployment where you want the smallest runtime surface.

## Basic Development Setup

For a simple Nitro app, start Julia and load `Revise` before `Nitro`:

```julia
using Revise
using Nitro

const app = App(mod = @__MODULE__)

function health(req::Request)
    return Res.json(Dict("ok" => true))
end

urlpatterns(app, "",
    path("/health", health, method="GET"),
)

serve(app; revise=:lazy)
```

This does two things:

1. `Revise` becomes available in the Julia session.
2. Nitro's `Revise` extension loads automatically and enables the `revise` option.

An app written by [`Nitro.newapp`](@ref) has this ready: `julia --project dev.jl` loads Revise, then the
app, and calls the same `main` as `main.jl` with `revise = :lazy`. Revise is not a dependency of the
generated app. Add it once to your global environment
(`julia -e 'using Pkg; Pkg.add("Revise")'`), and `dev.jl` finds it there.

Routes are registered once, when `main` runs. An edited handler answers the next request; a new route,
new middleware or a changed struct needs a restart.

## Available Modes

Nitro supports three values for the `revise` keyword.

### `revise=:none`

Disables hot reload.

```julia
serve(app; revise=:none)
```

This is the default behavior.

### `revise=:lazy`

Checks for revisions before handling each request.

```julia
serve(app; revise=:lazy)
```

This is usually the easiest development mode to reason about.

### `revise=:eager`

Waits for revision notifications and applies them in the background.

```julia
serve(app; revise=:eager)
```

Use this if you prefer code changes to be revised as soon as they are detected.

The watcher runs on Julia's `:default` thread pool. With the thread layout plain `julia` and
`julia -t auto` give you (since Julia 1.12), that keeps it off the interactive thread, where
Ctrl-C is delivered, so a Ctrl-C never lands in the watcher. Under `julia -t 1` every task shares one
thread, and the first Ctrl-C after a revision can land in the watcher. It then stops with a warning
saying so, and eager revision stays off until the server restarts. The next Ctrl-C then stops the
server. That relies on the REPL: in a REPL, Julia hands a press that lands nowhere useful to the
task running `serve`. Outside a REPL there is no such handoff, so see the note on Ctrl-C in the
`serve` docstring.

`terminate(app)` also stops the watcher, so after a `serve(app; revise = :eager)` is restarted in
the same session, the next save reaches the new watcher instead of the stopped one.

## Production Setup

Production should not load `Revise`.

```julia
using Nitro

const app = App(mod = @__MODULE__)

serve(app)
```

That keeps the production process simpler and avoids loading any hot-reload machinery.

## Package-Based Apps

Many Nitro applications are packaged as a Julia module instead of a single script.

In that setup, the end user usually does not call `serve(app; ...)` directly. They call a package function such as `start_server(...)`.

For hot reload to be usable there, the package wrapper should expose a `revise` keyword and pass it through to Nitro.

For example:

```julia
module MyApp

using Nitro

const app = App(mod = @__MODULE__)

function start_server(; revise=:none, async=false)
    # app bootstrap here
    serve(app; revise=revise, async=async)
end

end
```

Then the end user runs development mode like this:

```julia
using Revise
using MyApp

MyApp.start_server(revise=:lazy)
```

And production like this:

```julia
using MyApp

MyApp.start_server()
```

## Does This Fit A Package-Based App?

Yes, with one requirement.

If your app module contains:

```julia
using Nitro

const app = App(mod = @__MODULE__)

function start_server(...)
    serve(app; ...)
end
```

then the Revise integration fits well. The only thing you need is to expose the `revise` option in that wrapper.

For example, change:

```julia
function start_server(env::String=current_env(); async=false)
    serve(app; async=async)
end
```

(`current_env()` is Nitro's own — see [Environment](environment.md). The `env` parameter here
is illustrative; this wrapper does not thread it anywhere.)

to:

```julia
function start_server(env::String=current_env(); async=false, revise=:none)
    serve(app; async=async, revise=revise)
end
```

Then the end user can do:

```julia
using Revise
using MyApp

MyApp.start_server("dev"; revise=:lazy)
```

## Important Rule About Load Order

In development, load `Revise` before the application package.

Good:

```julia
using Revise
using MyApp
```

Not recommended:

```julia
using MyApp
using Revise
```

The first pattern is the safe and expected one for a Revise-based development session.

## Troubleshooting

### "Revise support is unavailable"

This means Nitro did not detect active Revise hooks.

Check the following:

1. `Revise` is installed in the active Julia environment.
2. You loaded `Revise` before `Nitro` or your Nitro-based application package.
3. Your app wrapper passes `revise=:lazy` or `revise=:eager` through to `serve(app; ...)`.

### My package starts Nitro, but hot reload never turns on

Your package wrapper probably does not forward the `revise` keyword yet.

### Should I use this in production?

No. Production should just start the app without loading `Revise`.

## Summary

- `Revise` is optional
- development loads `Revise` first
- production does not load `Revise`
- package-based apps should forward `revise` from their own startup function to `Nitro.serve(app; ...)`