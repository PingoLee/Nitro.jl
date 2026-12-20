# The request's typed state (`src/requeststate.jl`, #1049 step 5a): everything Nitro keeps per
# request in one `RequestState`, with a concrete field per slot, where it used to keep ~30 keys of
# HTTP.jl's `req.context`. Since step 5b the state is a field of `Nitro.Request`. These items pin
# the state's shape, where it is created, the accessors an application reads and writes it through,
# `Nitro.extensions`, and that no Nitro code reads or writes a request context.

@testitem "RequestState -- every field concrete but the application's own values (#1049)" tags=[:core] setup=[NitroCommon] begin
    T = Nitro.Core.Types
    RS = T.RequestState
    # Since #1069 the state is two structs, the cold half allocated on first write; both hold to
    # the rule. The three `Any` fields hold values whose type is the application's or the client's,
    # each read behind a function barrier: `getuser`, the `isa` checks on the verified claims, and
    # `getjson`'s parsed body. The app context left the state for the pipeline's scope (#1073).
    any_fields = (:json, :user, :auth_claims)
    for S in (RS, T.RequestStateCold), (name, type) in zip(fieldnames(S), fieldtypes(S))
        if name in any_fields
            @test type === Any
        else
            # A concrete type, or a small `Union` of concrete ones (`Nothing` and one or two others).
            @test isconcretetype(type) || all(isconcretetype, Base.uniontypes(type))
        end
    end
    @test fieldtype(T.RequestStateCold, :ext) === Union{Nothing, Dict{Symbol,Any}}
    @test isconcretetype(RS) && isconcretetype(T.RequestStateCold)
    # Never printed: it can hold a session or a token.
    st = RS()
    st.session = Dict{String,Any}("token" => "s3cret-1049")
    @test !occursin("s3cret", sprint(show, st))
    @test !occursin("s3cret", repr(MIME"text/plain"(), st))
end

@testitem "RequestState -- one per request, a field of the request (#1049)" tags=[:core] setup=[NitroCommon] begin
    T = Nitro.Core.Types
    # Since #1049 step 5b the state is the request's `state` field, made with it: a request Nitro
    # builds carries it from the start, and so does one built with the constructor.
    @test fieldtype(Request, :state) === T.RequestState
    served = Nitro.precompile_request("GET", "/x")
    @test served.state isa T.RequestState
    # No request context: HTTP.jl's `RequestContext` is gone with its type.
    @test !hasfield(Request, :context)
    req = Request("GET", "/")
    s = T._state(req)
    @test s === req.state
    @test T._state(req) === s
    # `internalrequest` uses the caller's request's own state.
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", [path("/hi", r -> (Nitro.extensions(r)[:seen] = getip(r); "hi"))])
    own = Request("GET", "/hi")
    @test internalrequest(app, own).status == 200
    @test T._state(own).route == "/hi" && own.state.ext !== nothing
end

@testitem "RequestState -- the accessors read and write their fields (#1049)" tags=[:core] setup=[NitroCommon] begin
    using HTTP
    using Sockets: IPv4
    T = Nitro.Core.Types
    req = Request("GET", "/")
    st = T._state(req)

    @test getuser(req) === nothing
    @test setuser!(req, "alice") == "alice"
    @test getuser(req) == "alice" && st.user == "alice"
    setuser!(req, nothing)
    @test getuser(req) === nothing

    @test getsessionid(req) === nothing
    st.session_id = "sid-1"
    @test getsessionid(req) == "sid-1"

    @test !st.session_modified
    @test keep_session!(req) === nothing
    @test st.session_modified

    @test getcsrftoken(req) === nothing
    st.csrf_token = "masked"
    @test getcsrftoken(req) == "masked"

    session = Dict{String,Any}("k" => 1)
    setsession!(req, session)
    @test getsession(req) === session === st.session
    setip!(req, IPv4("203.0.113.5"))
    @test getip(req) === st.ip === IPv4("203.0.113.5")
    @test getpeerip(req) === IPv4("203.0.113.5")       # no peer recorded: the client address

    # The verified claims are internal; `getprincipal` reads them, first.
    p = Principal(Dict{String,Any}("sub" => "x"))
    st.auth_claims = p
    @test getprincipal(req) === p
end

@testitem "RequestState -- setuser! is what the guards and handlers see (#1049)" tags=[:core] setup=[NitroCommon] begin
    using HTTP
    # The custom-authentication path the docs show: a middleware that verifies the caller and
    # attaches its identity. A value an application keeps under `extensions(req)[:user]` is its own,
    # not the user (`req.context[:user]`, which 5a stopped reading, is gone with HTTP.jl's request in
    # 5b), so the guard denies; `setuser!` is the way.
    app = App(mod = @__MODULE__)
    attach(handler) = req -> (setuser!(req, Dict{String,Any}("user_id" => 7, "role" => "admin")); handler(req))
    legacy(handler) = req -> (Nitro.extensions(req)[:user] = Dict{String,Any}("user_id" => 7); handler(req))
    urlpatterns(app, "", [
        path("/me", req -> string(getuser(req)["user_id"]); middleware = [GuardMiddleware(login_required())]),
        path("/admin", req -> "ok"; middleware = [GuardMiddleware(role_required("admin"))]),
    ])
    r = internalrequest(app, Request("GET", "/me"); middleware = [attach])
    @test r.status == 200 && String(r.body) == "7"
    @test internalrequest(app, Request("GET", "/admin"); middleware = [attach]).status == 200
    # `login_required`'s default denial: a redirect to `/login`, as for no user at all.
    denied = internalrequest(app, Request("GET", "/me"); middleware = [legacy])
    @test denied.status == 302 && Nitro.header(denied, "Location") == "/login"
end

@testitem "Nitro.extensions -- the application's own values, created on first use (#1049)" tags=[:core] setup=[NitroCommon] begin
    using HTTP
    T = Nitro.Core.Types
    @test Base.ispublic(Nitro, :extensions) && !Base.isexported(Nitro, :extensions)
    req = Request("GET", "/")
    @test T._state(req).ext === nothing
    d = Nitro.extensions(req)
    @test d isa Dict{Symbol,Any} && isempty(d)
    @test Nitro.extensions(req) === d === T._state(req).ext
    d[:tenant] = "acme"
    @test Nitro.extensions(req)[:tenant] == "acme"
    # A middleware hands a handler a value down the same request.
    app = App(mod = @__MODULE__)
    tag(handler) = r -> (Nitro.extensions(r)[:tenant] = "acme"; handler(r))
    urlpatterns(app, "", [path("/t", r -> Nitro.extensions(r)[:tenant]::String)])
    res = internalrequest(app, Request("GET", "/t"); middleware = [tag])
    @test String(res.body) == "acme"
end

@testitem "RequestState -- no Nitro code touches another key of req.context (#1049)" tags=[:core] setup=[NitroCommon] begin
    using HTTP
    # Every Nitro read and write of a per-request value goes through the state's fields. A
    # `req.context[:k]`, `get(req.context, …)` or `getfield(req, :context)` anywhere in `src/` or
    # `ext/` fails here (until #1049 step 5b `src/requeststate.jl` was exempt: it stored the state
    # under one key of HTTP.jl's context). Comments and docstrings are skipped: they may name the old
    # keys.
    root = pkgdir(Nitro)
    code_lines(path) = begin
        out = Tuple{Int,String}[]
        in_doc = false
        for (i, line) in enumerate(eachline(path))
            n = count("\"\"\"", line)
            if in_doc
                isodd(n) && (in_doc = false)
                continue
            end
            if isodd(n)
                in_doc = true
                continue
            end
            code = replace(line, r"#.*$" => "")
            push!(out, (i, code))
        end
        out
    end
    patterns = (r"\.context\s*\[", r"\breq\.context\b", r"\brequest\.context\b",
                r"\b(?:get|get!|haskey|delete!|setindex!)\(\s*[\w\.\[\]]+\.context\b",
                r"getfield\(\s*\w+\s*,\s*:context\s*\)")
    offenders = String[]
    for dir in ("src", "ext"), (dirpath, _, files) in walkdir(joinpath(root, dir)), f in files
        endswith(f, ".jl") || continue
        path = joinpath(dirpath, f)
        rel = relpath(path, root)
        for (i, code) in code_lines(path), p in patterns
            occursin(p, code) && push!(offenders, "$rel:$i: $(strip(code))")
        end
    end
    @test isempty(offenders)
    isempty(offenders) || foreach(o -> println(Main.NitroTestRunner.report_io(), o), offenders)
end

@testitem "Nitro.Request has no property sugar: fields only (#151, #1049)" tags=[:core] setup=[NitroCommon] begin
    using Test
    # Nitro once `@eval`ed a same-signature `Base.getproperty(::HTTP.Request, ::Symbol)`, which
    # replaced HTTP.jl's method process-wide; #151 deleted it, and the contract test pinned that
    # HTTP.jl's method was the one left. Since #1049 step 5b the request is Nitro's own type, with no
    # `getproperty` method of its own: a property is a field, and the shorthands stay gone.
    @test only(methods(Base.getproperty, (Request, Symbol))).module === Base
    req = Request("GET", "/")
    @test req.method == "GET"
    @test (req.proto_major, req.proto_minor) == (0x01, 0x01)
    # HTTP.jl's derived `version` and its `context` are not properties of Nitro's request.
    for sym in (:version, :context, :params, :query, :json, :form, :input, :data, :files, :post,
                :session, :user, :ip)
        @test_throws FieldError getproperty(req, sym)
    end
end

@testitem "RequestState -- the cold half is allocated on first write, and a plain request never makes it (#1069)" tags=[:core, :network] setup=[NitroCommon] begin
    using HTTP
    T = Nitro.Core.Types
    cold(req) = getfield(T._state(req), :cold)
    # A plain request through a pipeline built once (as `serve` builds it), and one through a bearer
    # validator, which writes `user` and `auth_claims`: both stay in the state itself.
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", [path("/plain", req -> "ok", method = "GET")])
    for (label, mw, hdrs) in (("plain", (), Pair{String,String}[]),
                              ("bearer", (BearerAuth(t -> t == "tok-1069" ? "client" : nothing),),
                               ["Authorization" => "Bearer tok-1069"]))
        pipeline = Nitro.Core.setupmiddleware(app; middleware = mw)
        req = Nitro.precompile_request("GET", "/plain"; headers = hdrs)
        @test pipeline(req).status == 200
        @test (label, cold(req)) == (label, nothing)
    end
    # A served request, through the HTTP/1.1 loop, which also writes the client's address and its
    # connection: still none.
    seen = Ref{Any}(:unset)
    app2 = App(mod = @__MODULE__)
    urlpatterns(app2, "", [path("/plain", req -> (seen[] = cold(req); "ok"), method = "GET")])
    server = Nitro.serve(app2; host = "127.0.0.1", port = 0, async = true, show_banner = false,
                         access_log = nothing)
    try
        @test HTTP.get("http://127.0.0.1:$(server.port)/plain"; retry = false).status == 200
        @test seen[] === nothing
    finally
        terminate(app2)
    end
    # A session does allocate it.
    pipeline = Nitro.Core.setupmiddleware(app; middleware = (SessionMiddleware(store = MemoryStore()),))
    req = Nitro.precompile_request("GET", "/plain")
    @test pipeline(req).status == 200
    @test cold(req) isa T.RequestStateCold

    # Reads of a cold field answer its default and allocate nothing; a write of the default
    # allocates nothing either; any other write allocates it once.
    st = T.RequestState()
    @test st.session === nothing && st.ws_taken === false && st.json === nothing
    # In a function: at a test item's top level the call itself would allocate. It returns a
    # `Bool`, not the values: a tuple of `Union`s can be boxed under CI's flags (16 bytes on the
    # ubuntu 1-thread leg), which would measure the tuple, not the reads.
    read_cold(s) = s.session === nothing && s.ws_taken === false && s.query === nothing
    function read_cold_allocs(s)
        read_cold(s)
        return @allocated read_cold(s)
    end
    @test read_cold_allocs(st) == 0
    st.cancel = nothing
    st.ws_taken = false
    @test getfield(st, :cold) === nothing
    st.ws_taken = true
    c = getfield(st, :cold)
    @test c isa T.RequestStateCold && st.ws_taken === true
    st.session = Dict{String,Any}("a" => 1)
    @test getfield(st, :cold) === c
    # The shared defaults are never written through.
    @test T._COLD_DEFAULT.ws_taken === false && T._COLD_DEFAULT.session === nothing
    # A parsed JSON `false` is a value, not the field's default (`nothing`): it is stored.
    st2 = T.RequestState()
    st2.json = false
    st2.json_cached = true
    @test st2.json === false && st2.json_cached === true
    # The split is invisible to `propertynames`, and every field's read infers its own type.
    @test :session in propertynames(st) && :route in propertynames(st) && !(:cold in propertynames(st))
    @test Base.return_types(s -> s.session, (T.RequestState,)) == [Union{Nothing, Dict{String,Any}}]
    @test Base.return_types(s -> s.session_new, (T.RequestState,)) == [Bool]
    @test Base.return_types(s -> s.route, (T.RequestState,)) == [Union{Nothing, String}]
end

@testitem "RequestState -- nothing outside src/requeststate.jl names the cold half (#1069)" tags=[:core] setup=[NitroCommon] begin
    # The one way to it is `RequestState`'s `getproperty`/`setproperty!`, through `_cold`.
    root = pkgdir(Nitro)
    hits = String[]
    for dir in ("src", "ext"), (path, _, files) in walkdir(joinpath(root, dir)), f in files
        endswith(f, ".jl") || continue
        file = joinpath(path, f)
        rel = relpath(file, root)
        rel == joinpath("src", "requeststate.jl") && continue
        for (i, line) in enumerate(eachline(file))
            (occursin("RequestStateCold", line) || occursin(r"\b_cold\(", line) || occursin("_COLD_DEFAULT", line)) &&
                push!(hits, "$rel:$i")
        end
    end
    @test hits == String[]
end

@testitem "A plain GET through a built pipeline allocates 3 times, 6 with the request (#1073, #1078)" tags=[:core] setup=[NitroCommon] begin
    using Test
    using Nitro
    # #1073 took the pipeline's scope off a `ScopedValue` (`@with`, 5 allocations a request) and put
    # it on the request: at -O2, 13 allocations became 8, the request's construction (3) included.
    # #1078 took the `Content-Length` header off a raw-value response (`_formatted`): its
    # `string(sizeof(body))` was two allocations (the digits' buffer and the `String`), so 8 became
    # 6. The pipeline's own share is 3 at every optimization level: the response, its header
    # vector and that vector's memory. At -O0, which CI runs, building the request costs more than
    # 3, by an amount that depends on the call site (4 from `bench/request_allocs.jl`, 5 from this
    # closure, the same on `main` before #1073), so there the total is pinned as the build plus
    # those 3.
    app = App(mod = @__MODULE__)
    urlpatterns(app, "", path("/plain", req -> "ok"; method = "GET"))
    pipeline = Nitro.Core.setupmiddleware(app)
    n = 1 + 2 * 5 * 200
    reqs = [Nitro.precompile_request("GET", "/plain") for _ in 1:n]
    next = Ref(0)
    build() = Nitro.precompile_request("GET", "/plain")
    @testset let through = allocs(() -> pipeline(reqs[next[] += 1]); calls = 200),
                 built = allocs(build; calls = 200),
                 total = allocs(() -> pipeline(build()); calls = 200),
                 opt = Base.JLOptions().opt_level
        @test through.count == 3
        @test total.count == built.count + 3
        @test opt == 0 || total.count == 6
    end
end
