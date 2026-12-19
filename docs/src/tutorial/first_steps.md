# First Steps

In this tutorial, you'll learn about all the core features of Nitro ia a simple step-by-step approach.
This guide will be aimed at beginner/intermediate users and will gradually build upon each other. 

## Setup your first project

Navigate to your projects folder (If you're using and editor like vscode, just open up your project folder

`cd /path/to/your/project`

Open open a terminal and start the julia repl with this command

```
julia
```

Before we go any further, lets create a new environment for this project.
Press the `]` key inside the repl to use Pkg (julia's jult in package manager) 
you should see something similar to `(v1.7) pkg>` in the repl

Activate your current environment 

```
pkg> activate .
```

Install Nitro.

Nitro is **not in Julia's General registry yet**, so `add Nitro` will not find it — install it by
URL. It brings everything a server needs: an app that also calls an HTTP *client* (`HTTP.get`, a
WebSocket client) adds HTTP.jl itself, `pkg> add HTTP`, and writes `import HTTP` beside
`using Nitro`.

```
pkg> add https://github.com/PingoLee/Nitro.jl
```

That tracks Nitro's default branch. To pin, append a tag or commit to the URL:
`add https://github.com/PingoLee/Nitro.jl#v0.4.0`.

!!! note
    Nitro's PormG (ORM) integration is a **weak** dependency: it is not installed with Nitro and
    you do not need it unless you use that integration. If you do, add PormG yourself — it is
    also unregistered, so also by URL.

!!! note "Reseau is held to one minor series"
    Nitro's server runs on Reseau's sockets and uses Reseau internals that no semantic version
    covers, so Nitro holds it to one minor series: `Reseau = "~1.7"` in Nitro's `Project.toml`. If
    your application, or a package it uses, needs a Reseau outside that series, Pkg cannot resolve
    the environment, and its error names Reseau. Pin the other package to a version that accepts
    Reseau 1.7, or wait for (or ask for) Nitro to move its pin. Nitro moves it on purpose, and the
    move comes with an entry in its upgrade log: run `Nitro.upgrade_guide(from = v"<your pin>")`
    after updating.

Press the backspace button to exit the package manager and return to the julia repl

If everything was done correctly, you should see a `Project.toml` and `Manifest.toml` 
file created in your project folder

Next lets create our `src` folder and our `main.jl` file. Once that's complete, our project 
should ook something like this.

```
project
├── src
│   ├── main.jl
├── Project.toml
├── Manifest.toml

```

For the duration of this guide, we will be working out of the `src/main.jl` file 

## Creating your first web server

Here's an example of what a simple Nitro server could look like

```julia
module Greeter
using Nitro

const app = App(mod = @__MODULE__)

function greet(req::Request)
    return "hello world!"
end

urlpatterns(app, "",
    path("/greet", greet, method="GET"),
)

serve(app)
end
```

Start the webserver with:

```julia
include("src/main.jl")
```

## Line by line

```julia
using Nitro
```

Here we pull in the both libraries our api depends on. The `App` type and the `path()`,
`urlpatterns()` and `serve()` functions come from Nitro, and the `Request` type comes from the
HTTP library.

```julia
const app = App(mod = @__MODULE__)
```

`app` is the application handle: it holds this app's routes, middleware and server, and every
routing and serving call takes it first. `mod = @__MODULE__` tells it which module it belongs to,
which is what hot reloading tracks.

Next we define the handler. It is an ordinary function that takes a request and returns a response —
nothing about it is Nitro-specific, which is what makes it easy to test on its own.

```julia
function greet(req::Request)
    return "hello world!"
end
```

Then we register it. Routes are declared in one central `urlpatterns()` block rather than
being attached to the handler where it is defined, so the whole URL surface of an app is
readable in one place. Each `path()` is made up of several components.
- path => the endpoint that will get added to our api, which is `"/greet"`
- request handler => the function that accepts a request and returns a response
- http method => the `method` keyword (`"GET"` here)

```julia
urlpatterns(app, "",
    path("/greet", greet, method="GET"),
)
```

After the app, the next argument to `urlpatterns()` is a prefix applied to every route in the block. It is `""`
here, so `/greet` is mounted at the root; passing `"/api"` would mount it at `/api/greet` instead.

Finally at the bottom of our `Greeter` module we have this function to start up our brand new webserver.
This function can take a number of keyword arguments such as the `host` & `port`, which can be helpful if you don't want to use the default values.

```julia
serve(app)
```

For example, you can start your server on port `8000` instead of `8080` which is used by default
```julia
serve(app; port=8000)
```

## Try out your endpoints

You should see the server starting up inside the console. 
You should be able to hit `http://127.0.0.1:8080/greet` inside your browser and see the following:
```
"hello world!"
```

## Starting a real project

A single file run with `include` is fine for trying things out. For an application, let Nitro
write the project for you:

```julia
julia> using Nitro

julia> Nitro.newapp("MyApp"; path = "myapp", pormg = false)
```

It writes a package with its routes, handlers and a test, and a `main()` that boots it. Leave out
`pormg = false`, after `using PormG`, to get a database too. Run in a package, the server starts
from `main()` rather than the module body, because a package's module body runs only when it is
precompiled. [Bigger Applications](bigger_applications.md) walks through what it writes.
