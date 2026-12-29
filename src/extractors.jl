module Extractors
using ..Messages: Response
using ..Types: Request

using JSON
using Dates

import ..Messages
import ..Constants
using ..Constants: DEFAULT_MAX_JSON_FIELDS
using ..Util: text, parseparam, parsebody, FormFile
using ..Util.BodyParsers: NITRO_READ_STYLE, NitroReadStyle, _parse_json_bounded, _check_json_text, _body_view, is_json_media_type,
    is_multipart_form_media_type, is_form_media_type
using ..Reflection: struct_builder, bind_fragment, kw_build, kw_constructible, takes_form_text, has_list_field, RepeatedFields,
    binds_by_keyword, reaches_keyword, non_null
using ..Util: _deny, _refused, CLAIMS_UNAUTHORIZED, _claims_unauthorized, _claims_forbidden
using ..Errors: ValidationError, UnsupportedMediaTypeError, AuthDenial, ValidatorFault, BodyReadError,
    SpoolFault, is_unrecoverable
# The Core stubs `getjson`/`getform`/`getprincipal` bind to (their bodies are in core/request.jl,
# included later).
using ...Core: getjson, getform, getprincipal
using ..Types
using ..Cookies
using ..Crypto: SecretString, CookieKey
# Explicit, so that the unqualified `Cookie` below is the extractor defined in `Types` whatever
# another `using` exports.
using ..Types: Cookie

export extract, validate, extracttype, isextractor, isreqparam, isbodyparam,
    Path, Query, Header, Json, JsonFragment, Form, Body, Cookie, Session, Files, MultipartForm, Claims

"""
Given a classname, build a new Extractor class
"""
macro extractor(class_name)
    quote
        struct $(Symbol(class_name)){T} <: Extractor{T}
            payload::Union{T, Nothing}
            type::Type{T}

            # No payload -- a default that only declares the extractor (#423)
            $(Symbol(class_name)){T}() where T = new{T}(nothing, T)

            # Pass Type for payload
            $(Symbol(class_name))(::Type{T}) where T = new{T}(nothing, T)

            # Pass object directly
            $(Symbol(class_name))(payload::T) where T = new{T}(payload, T)

            # The declared type, whatever the value's runtime type. `extract` builds its result
            # with this: `X(payload)` is an `X{typeof(payload)}`, which a handler declaring
            # `X{Any}` (or any abstract `T`) could not accept -- a 500 (#327, the #293 family).
            $(Symbol(class_name)){T}(payload) where T = new{T}(payload, T)

            # No constructor takes a validator (#992): a check goes on the type,
            # `Nitro.validate(x::T)`, or on a wrapper type with a `validate` of its own.
        end
    end |> esc
end

## RequestParts Extractors

@extractor Path
@extractor Query
@extractor Header

## RequestContent Extractors

@extractor Json
@extractor JsonFragment
@extractor Form
@extractor Body
@extractor Files
@extractor MultipartForm

## Principal Extractors

# The built-in denial factories of `Claims{T}` (`CLAIMS_UNAUTHORIZED`, `_claims_unauthorized`,
# `_claims_forbidden`) are defined in `Util` (src/utilities/misc.jl), because `App` defaults to them
# and loads before this module (#988). The built-in `denied` is a sentinel as much as a factory:
# `_claims_forbidden_response` recognizes it and names the claim that failed.

# Hand-written rather than `@extractor`, because it is bound by `Core.ClaimsStrategy` with the
# route's denial factories (#988) rather than by the generic extractor strategy. Its denial
# factories are not part of the value: they live on the `App` and the route, so a `Claims` default
# that carried them, `Claims(T; denied = …)`, is refused at registration (#984).
struct Claims{T} <: Extractor{T}
    payload::Nullable{T}
    type::Type{T}

    Claims{T}(payload) where {T} = new{T}(payload, T)
end

Claims{T}() where {T} = Claims{T}(nothing)
Claims(::Type{T}) where {T} = Claims{T}(nothing)

# Every extractor is a thin wrapper: declare a handler parameter of the wrapped type, and the
# bound value arrives in `.payload`. Its check is on the type, `Nitro.validate(x::T)`: no extractor
# constructor takes a validator (#992). A parameter default that builds an extractor is never read:
# one that configures it is refused at registration, and so is an untyped one (#984).
# A value that fails to bind, or fails `validate`, is a `ValidationError` → 400.

"""
    Path{T}

Extractor that binds the route's path parameters into a struct `T`, matching each field to the
converter name in the pattern.

```julia
struct ItemRef; id::Int; slug::String; end
path("/items/<int:id>/<str:slug>", (req, ref::Path{ItemRef}) -> Res.json(ref.payload))
```

For one or two parameters, plain typed arguments (`id::Int`) are simpler; `Path{T}` earns its
place when the struct also carries a [`validate`](@ref) method.
"""
Path

"""
    Query{T}

Extractor that binds the query string into a struct `T`. Fields are matched by name and parsed
to their declared type; with a `@kwdef` struct an absent parameter takes the field's default.

```julia
@kwdef struct Page; page::Int = 1; per_page::Int = 20; end
path("/items", (req, p::Query{Page}) -> Res.json(Dict("page" => p.payload.page)))
```

See `getquery` for the untyped accessor.
"""
Query

"""
    Header{T}

Extractor that binds request headers into a struct `T`. Header names are lowercased before
matching, and are matched to field names exactly: `Accept` binds a field `accept`. A hyphenated
header binds only a field spelled the same way, `var"x-api-key"`; `Nitro.header(req, "X-Api-Key")`
is usually simpler.

A header sent on several lines binds as one value, the lines joined with `,` (`; ` for `Cookie`), so a
second value is never hidden. A bound value that is not valid UTF-8 is a `400`.
"""
Header

"""
    Claims{T}

Extractor that binds the **verified token claims** into a struct `T`: the claims of
[`getprincipal`](@ref)`(req)`, the `Principal` that `jwt_validator` verified. It never reads
`getuser`, so an object the application built is never bound as if it were verified claims,
and with a `user_validator` the token's `Principal`, the verified claims `getprincipal` reads,
is bound, not the user `getuser` returns (#517). The one way an application's own object binds is
`getprincipal`'s: a custom validator that returns a `Principal` itself, which is that validator
vouching for it.

```julia
struct ApiClaims
    sub::String
    role::String
    org_id::Int
end

report(req, claims::Claims{ApiClaims}) = Res.json(Dict("org" => claims.payload.org_id))  # an Int
```

The claims are not parsed again: the token was already decoded and validated, and `Claims{T}`
converts that `Dict` with the binder [`Json`](@ref) uses. Fields match claims by name, a claim
that is not a field is ignored, and the field's declared type is enforced: a `String` field does
not take a number, an `Int` field a string, nor a `Vector` field a single value. With a `@kwdef` struct an absent claim takes the
field's default, so optional claims are optional fields; an absent field with no default binds
`nothing` if its type admits one. The registered claims (`exp`, `iat`, `nbf`, `iss`, `aud`) may be
fields too. A `T` that would build a `Symbol` from a claim is refused when the route is declared
(#306): a verified token still carries whatever strings its holder had signed, so claims are
client-signed, not client-free.

A request it cannot bind is refused before the handler runs, through the same denial contract
as the auth middlewares and guards (#515):

| Request | Default | `reason` |
|---|---|---|
| no token principal: unauthenticated, session-only, or a custom validator's identity that is not a `Principal` | `401` | `:missing_credentials`, to `unauthorized` |
| a principal whose claims do not bind to `T` (a claim missing or of the wrong type), or fail `validate` | `403` | `:forbidden`, to `denied` |

Not binding is a `403`, not a `401`: the token is authentic, so authentication succeeded, but
it does not carry what this route requires. That is the guards' "authenticated but not
authorized", and RFC 6750's `insufficient_scope`. A `401` would tell the client to sign in again,
and the token it gets back has the same shape. The default `403` body names the claim, never its
value: `Forbidden: claim 'org_id' is missing`, or `… is not of type Int64`. A failed validator is a
`403` too, not the `400` other extractors answer, since the principal is not client input.

Pass the app's own factories on the [`App`](@ref Nitro.Core.AppContext.App), for every `Claims`
parameter in it, and override either one for a route at registration, as `BearerAuth` and the
guards take theirs:

```julia
app = App(mod = @__MODULE__; claims_unauthorized = UNAUTHORIZED, claims_denied = UNAUTHORIZED)
path("/report", report; claims_denied = REPORT_DENIED)   # this route only
```

Each factory resolves on its own: the route's, then the `App`'s, then the built-in `401`/`403`. A
parameter default that carries them, `claims = Claims(ApiClaims; denied = …)`, is refused when the
route is registered. Each is a `(req, reason) -> Response`, and is told only the reason.
Which claim failed is logged at `@debug`; a factory of the app's own does not receive it.
"""
Claims

"""
    Json{T}

Extractor that parses the whole request body as JSON into `T`. This is the recommended way to
take a JSON body: typed, validated, and a malformed body is a 400 -- including one nested deeper
than 512 arrays/objects, which is rejected before parsing (#314).

```julia
@kwdef struct Search; q::String; limit::Int = 20; end
path("/search", (req, s::Json{Search}) -> Res.json(s.payload); method = "POST")
```

With a `@kwdef` struct, a field the body omits takes its declared default: `{"q":"lamp"}` binds
`limit = 20`, while a body without `q` is a 400. An omitted field with no default binds `nothing`
(or `missing`) if its type admits one. A plain struct needs every field.

Put a check on the type, `Nitro.validate(s::Search) = s.limit <= 100`; a default that builds
the extractor is refused at registration (#984). The *Request Body* guide has the walkthrough; use
[`JsonFragment`](@ref) to bind one top-level key instead of the whole body.

The request must declare a JSON body: `Content-Type: application/json` or an
`application/*+json` type. Anything else, including no `Content-Type`, is a `415` (#327) — those
are the types a cross-site page can send without a CORS preflight.
"""
Json

"""
    JsonFragment{T}

Extractor that binds **one top-level key** of a JSON object body, named after the parameter,
into a struct `T`. Several `JsonFragment` parameters can split one body between them:

```julia
path("/orders", function(req, customer::JsonFragment{Customer}, items::JsonFragment{Vector{Item}})
    # body: {"customer": {...}, "items": [{...}, {...}]}
end; method = "POST")
```

`T` is a struct or a dictionary, bound from a JSON object, or a list, a set or a tuple, bound from a JSON array.
For any other type, such as a number or a `Union`, make it a field of a struct and use [`Json`](@ref). A body that is not a JSON object, or that lacks
the key, is a 400. Like [`Json`](@ref), it needs a JSON `Content-Type`, or it is a 415.
"""
JsonFragment

"""
    Form{T}

Extractor that binds an `application/x-www-form-urlencoded` body into a struct `T`, matching
fields by name and parsing them to their declared types. For `multipart/form-data`, use
[`MultipartForm`](@ref) (text fields and files) or [`Files`](@ref) (files only).

A request that declares any other `Content-Type` -- `text/plain`, JSON, XML, multipart -- is a
`415` (#345). A request with no `Content-Type` is still read as a form.
"""
Form

"""
    Body{T}

Extractor that parses the raw request body as a single value of type `T`, such as a `String`,
a number or a `Bool`, with no JSON or form decoding. `Body{String}` is the body text verbatim.

`T` must be something a body's text parses to on its own: `String`, `Any` (the text), `Char`,
`Regex`, an `@enum`, a concrete type with a `Base.parse(::Type{T}, ::String)` method -- numbers, `Bool`,
`Date`, `UUID` -- or a `Union` of those with `Nothing`/`Missing`. The `Content-Type` is not
checked, because the body is not decoded.

A struct or container `T` is refused when the route is declared (#345): binding it would mean
parsing the body as JSON whatever its type, including the `text/plain` a cross-site page can send
without a CORS preflight. Use [`Json`](@ref) for those, which requires a JSON `Content-Type`.
The check runs when the route is registered, so an app's own `Base.parse` method must be defined
before its `urlpatterns` call.
"""
Body

"""
    Files{FormFile}
    Files{Vector{FormFile}}

Extractor for the file parts of a `multipart/form-data` body, as [`FormFile`](@ref)s.

- `Files{FormFile}` binds the **single** file uploaded under the parameter's name. A missing
  field, or a field that is text rather than a file, is a 400.
- `Files{Vector{FormFile}}` binds **every** file in the body, whatever its field name. The vector
  is empty when there are none.

```julia
path("/upload", (req, document::Files{FormFile}) -> Res.json(Dict("size" => filesize(document.payload)));
     method = "POST")
```

To take text fields and files together into one typed struct, use [`MultipartForm`](@ref).
"""
Files

"""
    MultipartForm{T}

Extractor that binds a `multipart/form-data` body, text fields **and** files, into one struct
`T`. Each field binds by its declared type: `String` and numbers from text parts, `FormFile` and
`Vector{FormFile}` from file parts, `Union{X, Nothing}` as optional.

The field-type table and the missing-field rules are on the `MultipartForm` method of
[`extract`](@ref); the *File Uploads* guide has the walkthrough.
"""
MultipartForm

function extracttype(::Type{U}) where {T, U <: Extractor{T}}
    return T
end

function isextractor(::Param{T}) where {T}
    return T <: Extractor
end

function isreqparam(::Param{U}) where {T, U <: Extractor{T}}
    return U <: Union{Path{T}, Query{T}, Header{T}}
end

function isbodyparam(::Param{U}) where {T, U <: Extractor{T}}
    return U <: Union{Json{T}, JsonFragment{T}, Form{T}, Body{T}, Files{T}, MultipartForm{T}}
end

"""
    validate(value::T) -> Bool

The global validation hook every extractor runs after binding. The fallback accepts everything;
add a method for your own type and every extractor that binds a `T` enforces it:

```julia
Nitro.validate(s::Search) = 1 <= s.limit <= 100
```

Returning `false` is a `ValidationError` (400). It is the only validator: a stricter check for the
same payload on one route is a wrapper type with a `validate` of its own. A validator that
throws anything but a `ValidationError`, or returns a non-`Bool`, is a server bug and a `500`; its
exception is dropped, because it may render the value the validator was handed (#595).
"""
validate(type::T) where {T} = true

"""
Validate an instance through the type-level `validate(::T)`. If it passes, the instance is
returned; if not, a `ValidationError` is thrown.
"""
function try_validate(param::Param{U}, instance) :: T where {T, U <: Extractor{T}}
    # `T` comes from the extractor, never from the instance: dispatching on `instance::T` would bind
    # `T` to the value's RUNTIME type, so `Session{Any}` (or `Body{Any}`, `Json{Any}`) holding a
    # `User` would match no method at all -- a `MethodError`, answered as a 500 (#327). Every caller
    # hands over a value it bound as a `T`; the return type asserts it.

    # The message names the parameter, its type, and the validator that rejected it — never the
    # instance. For a body-bound extractor the instance *is* the client's deserialized payload, so
    # interpolating it would put submitted credentials into `.msg`, which is app-reachable through
    # `showerror` and any `catch ValidationError` (#72). This matches what `parseparam_checked`
    # (src/utilities/misc.jl) does for query and path parameters.

    # The type-level `validate`, the only validator (#984, #992): `true` when the type defines none.
    passed = validator_verdict(validate, instance)
    if passed !== true
        passed === nothing && throw(validator_fault(param, T, global_validate_identity(instance)))
        impl = Base.which(validate, (typeof(instance),))
        throw(ValidationError("Validation failed for parameter '$(param.name)': $T rejected by $(impl.module).validate"))
    end

    return instance
end

# A validator's verdict: `true`/`false`, or `nothing` when it threw or returned a non-`Bool` (#595).
# A validator is application code handed the bound value -- a client's deserialized body, a token's
# claims -- and its most likely accidental throw is a `MethodError`, which renders its arguments.
# Reaching `handlerequest`'s `@error` that would write the value to the log, so the exception is
# dropped here. A non-`Bool` is caught by type, not by `!` throwing: `!x` is a `MethodError` holding
# `x`.
#
# The fault is raised by the CALLER, after this returns, never from inside the `catch`: a throw
# from a `catch` block leaves the original on the task's exception stack (`current_exceptions()`),
# still holding the value. A `ValidationError` is the validator's own message, so it passes.
function validator_verdict(f::F, instance) :: Nullable{Bool} where {F}
    try
        ok = f(instance)
        return ok isa Bool ? ok : nothing
    catch e
        (e isa ValidationError || is_unrecoverable(e)) && rethrow()
        return nothing
    end
end

# Which `validate` method faulted. `which` itself throws when the fault WAS the lookup -- two
# `validate` methods ambiguous for the bound type are a `MethodError` too -- and the fault must
# still be raised, so the identity degrades to the bare name.
function global_validate_identity(instance) :: String
    try
        return "$(Base.which(validate, (typeof(instance),)).module).validate"
    catch e
        is_unrecoverable(e) && rethrow()
        return "validate"
    end
end

validator_fault(param::Param, ::Type{T}, identity::String) where {T} = ValidatorFault(
    "Validator for parameter '$(param.name)' failed on a $T: $identity threw or returned a non-Bool")

"""
A helper utility function to safely extract data from a function. If the function fails, a ValidationError is thrown
which is caught and results with a 400 status code.

`find_field()` names the field at fault, for the debug record of the refusal, or answers `nothing`. It is
called after `f` failed, and only while debug logging is on. `F` is a type parameter so that a call that
succeeds does not box it.
"""
function safe_extract(f::Function, param::Param{U}, find_field::F = Returns(nothing)) :: T where {T, U <: Extractor{T}, F <: Function}
    try 
        return f()
    catch e
        # None of these is client input, so none may become a 400. Without this line a Ctrl-C
        # landing inside a body deserialization is reported as a rejected request, and neither
        # `handlerequest` nor `serve` -- both of which special-case `InterruptException` --
        # ever sees it.
        #
        # Not `InterruptException` alone (#254): if this guard named only that, a
        # `StackOverflowError` or `OutOfMemoryError` raised while binding would be caught here and
        # laundered into a `ValidationError` -- so every extractor-based route, the most idiomatic
        # shape in the framework, would answer 400 for a corrupted worker while a bare `getjson`
        # handler answered 500.
        #
        # A deeply-nested body does not overflow on the way here: every JSON parse behind
        # `Json{T}`/`JsonFragment{T}` is depth-bounded (#314) and answers an
        # ordinary `ArgumentError`, which becomes the 400 below. This line is the backstop
        # for what the bound does not cover.
        #
        # A further wrap site must copy this line too.
        is_unrecoverable(e) && rethrow()
        # A streamed body that broke off, or a spool directory that is full, has a status of its own (#1026).
        if e isa UnsupportedMediaTypeError || e isa BodyReadError || e isa SpoolFault
            throw(e)
        end
        e isa ValidationError && throw(with_field(e, find_field))
        # If the function fails, we throw a ValidationError with the parameter name and type.
        #
        # `e` becomes `.cause`, and it is NOT value-free: for a body-bound extractor it is the
        # deserializer's own error, and those quote their input -- a JSON parse `ArgumentError`
        # echoes the submitted bytes, so this is the highest-severity of the four sites that attach
        # a cause. Keeping it attached is safe because none of `showerror`, `show` or `JSON.lower`
        # renders a cause by default (#130); it is reachable only through an explicit `showerror(io,
        # err; cause=true)` or `Errors.cause_report`. Never log it.
        refusal = ValidationError("Failed to serialize data for | parameter: $(param.name) | extractor: $U | type: $T", e)
        throw(with_field(refusal, find_field))
    end
end

# `refusal` with the field at fault, when the debug record will be written and one field explains it. The
# walk reads the input again and is compiled for each type, so it runs behind both checks and a barrier.
# A trimmed build writes no record (`Types._trimmed_note`), so it does not look.
function with_field(refusal::ValidationError, @nospecialize(find_field::Function))::ValidationError
    (Types._trimmed() || !debug_logging()) && return refusal
    detail = try
        Base.inferencebarrier(find_field)()
    catch e
        is_unrecoverable(e) && rethrow()
        nothing
    end
    return detail isa String ? ValidationError(refusal, detail) : refusal
end

# Whether an `@debug` record may be written: by the logger's level, or by JULIA_DEBUG, which overrides it.
debug_logging() = Base.CoreLogging.min_enabled_level(Base.CoreLogging.current_logger()) <= Base.CoreLogging.Debug ||
                  !isempty(get(ENV, "JULIA_DEBUG", ""))

# In src/rejectedfield.jl, which needs `describe_fields` and so loads after this file.
function rejected_json end
function rejected_fragment end
function rejected_text end

# A form body must say it is a form, or say nothing (#345). The untyped case is kept for
# hand-built requests; a body declared as anything else is not read as a form by `getform` either,
# so without this `Form{T}` would bind an empty form -- a 400, or a silent 200 when every field of a
# `@kwdef` struct has a default. The message names the parameter, never the client's Content-Type.
function require_form_media_type(param::Param, request::LazyRequest)
    is_form_media_type(Messages.header(request.request, "Content-Type", "")) && return nothing
    throw(UnsupportedMediaTypeError(
        "parameter '$(param.name)' needs a form body: Content-Type application/x-www-form-urlencoded"))
end

# A body bound as JSON must say it is JSON (#327). `text/plain`, a urlencoded form, multipart, or
# no Content-Type at all are what a cross-site page can send without a CORS preflight, so reading
# JSON from them regardless accepts a forged request as readily as the app's own client. The
# message names the parameter, never the client's Content-Type.
function require_json_media_type(param::Param, request::LazyRequest)
    is_json_media_type(Messages.header(request.request, "Content-Type", "")) && return nothing
    throw(UnsupportedMediaTypeError(
        "parameter '$(param.name)' needs a JSON body: Content-Type application/json or application/*+json"))
end

"""
Extracts a JSON object from a request and converts it into a custom struct
"""
function extract(param::Param{Json{T}}, request::LazyRequest) :: Json{T} where {T}
    require_json_media_type(param, request)
    instance = safe_extract(param, () -> rejected_json(T, request)) do
        # Straight from the body's bytes: `textbody` would copy the whole body into a `String`
        # first, only for JSON.jl to read it back as bytes (#327). One dynamic call, on purpose (see
        # `json_binder`). The key cap is the request's own (#327, #1101).
        Base.inferencebarrier(json_binder(T))(_body_view(request.request.body),
                                              Constants.json_field_cap(request.request)) :: T
    end
    valid_instance = try_validate(param, instance)
    return Json{T}(valid_instance)
end

"""
    json_bind(T, text) :: T

`JSON.parse(text, T)`, except that a `@kwdef` struct is built through its keyword constructor, so
a field the body omits takes its declared default (#294). JSON.jl 1.x knows only StructUtils-style
defaults, not `Base.@kwdef`'s, and answers a partial body with "field has no default and is absent
from the source" -- while `Query{T}`, `Form{T}` and `JsonFragment{T}` honor the defaults through
`struct_builder`.

A `@kwdef` struct is bound in one `JSON.parse` over the body, through the `KwdefBind{T}` hook: each
present field is parsed against its own declared type, with JSON.jl's own read style, so field
values bind exactly as they do for a plain struct, and the parse rejects a malformed or
trailing-garbage body. Do not parse it twice, once to learn which fields are present and then each
field again: that makes a large `@kwdef` body slower to bind than an untyped `getjson` (#493).

The defaults apply at every depth Nitro walks (`reaches_keyword`): a `@kwdef` struct that is the
target, a field of one, or inside a `Vector`, a `Dict` or a `Union` with `Nothing`/`Missing`, in any
combination of these. A plain struct is built by JSON.jl, and so is everything inside it. A `Union` of
two other types follows JSON.jl's rules too: Nitro never guesses which member a value is.

A struct that already speaks StructUtils -- field tags or defaults, as `StructUtils.@kwarg`,
`@tags` and `@defaults` declare -- is left to `JSON.parse` whole: JSON.jl honors those itself, and
the per-field path would drop the tags, so a renamed key would silently bind the field's default.

The parse goes through `_parse_json_bounded`, so a body nested deeper than 512 is an
`ArgumentError` -- a 400 via `safe_extract` -- before `JSON.parse` recurses into it (#314). And
it uses Nitro's read style, which never interns a client string as a `Symbol` (#306): JSON.jl's
default style does so for every enum field, valid name or not.
"""
function json_bind(::Type{T}, text::Union{AbstractString, AbstractVector{UInt8}}) :: T where {T}
    return Base.inferencebarrier(json_binder(T))(text, DEFAULT_MAX_JSON_FIELDS) :: T
end

# `json_bind` reaches its parse through `inferencebarrier`, and that is what keeps a type's first
# request cheap (#508). Which parse a type takes is answered at run time, so without it the
# compiler, unable to know, compiles BOTH for every `T`: for a `@kwdef` type the branch it never
# takes is JSON.jl's whole plain-struct parse specialized on `T`, which costs more to compile than
# the branch it does take. Behind the barrier only the parse a request takes is compiled, for the
# text it has. The price is one dynamic call per bind, about 25 ns, plus a box for the result when
# `T` is isbits. The call is on an instance rather than on the `Type`, which dispatches about four
# times faster.
#
# The binder takes the field cap as an argument (#1073): `Json{T}` passes its request's
# (`json_field_cap(req)`), and `json_bind`, which has only the text, `DEFAULT_MAX_JSON_FIELDS`.
struct JsonBinder{P} end
function (::JsonBinder{P})(text, max_fields::Int64) where {P}
    _check_json_text(text)                 # a client's text; `StoredJsonBinder` reads the app's own
    return _parse_json_bounded(text, P; style = NITRO_READ_STYLE, max_fields)
end

json_binder(::Type{T}) where {T} = reaches_keyword(T) ? JsonBinder{KwdefBind{T}}() : JsonBinder{T}()

"""
    stored_json_bind(T, text) :: T

`json_bind` for JSON the application stored itself, such as a named job's arguments
([#514](https://github.com/PingoLee/Nitro.jl/issues/514)). It is the same bind: the same
`@kwdef` defaults, Nitro's read style, and the 512-level depth bound. There are two differences:
it applies **no field cap** (`max_fields = 0`), and it does not refuse a string that is not valid UTF-8
(#1165), so arguments stored before that check still run.

The cap (#327) guards request bodies, whose keys a client chooses. Stored data is the app's own,
so every read of it parses with `max_fields = 0`, as the PormG stores do. Through `json_bind` it
would take `DEFAULT_MAX_JSON_FIELDS` whatever the app's `serve(max_json_fields = …)`: `json_bind`
has no request to read a cap from (#1073). A job's arguments are checked at submit, often inside a
request, and bound when the run starts, always on a background task with no request. Stored
arguments past that many keys would fail one side or the other.
"""
function stored_json_bind(::Type{T}, text::Union{AbstractString, AbstractVector{UInt8}}) :: T where {T}
    return Base.inferencebarrier(stored_json_binder(T))(text) :: T
end

# A separate binder type, not a keyword on `JsonBinder`, which would change what `Json{T}`'s request
# path compiles; the barrier reasoning above applies to this one unchanged.
struct StoredJsonBinder{P} end
(::StoredJsonBinder{P})(text) where {P} =
    _parse_json_bounded(text, P; style = NITRO_READ_STYLE, max_fields = 0)

stored_json_binder(::Type{T}) where {T} =
    reaches_keyword(T) ? StoredJsonBinder{KwdefBind{T}}() : StoredJsonBinder{T}()

const _SU = JSON.StructUtils

"""
    KwdefBind{T}

Parse target standing in for a `T` that `reaches_keyword` (see `json_bind`): a keyword-bound struct,
or a `Vector`, `Dict` or nullable `Union` of one. Overloading `StructUtils.make`
for a type Nitro owns is JSON.jl's hook for custom construction, and JSON.jl hands the method its
**own** read style: every field parsed with that style binds exactly as `JSON.parse(·, FT; style)`
would, and returns the position after it, so the body is walked once. No JSON.jl internals are
named.
"""
struct KwdefBind{T} end
(::KwdefBind{T})(style, source) where {T} = _SU.make(style, KwdefBind{T}, source)

# The fields a `KwdefBind{T}` walk has seen, as keyword arguments for `kw_build`.
struct KwdefFields{T, S}
    style::S
    kwargs::Vector{Pair{Symbol, Any}}
end

@noinline _throw_not_an_object() = throw(ArgumentError("expected a JSON object"))
@noinline _throw_scalar_for_collection() = throw(ArgumentError("expected a JSON array or object"))

# StructUtils walks whatever source it is handed, so a decoded claim that is a scalar would read as a
# struct or a collection with nothing in it, and bind every default (#765). These are the scalars a
# claim can be. A JSON body's value is JSON.jl's own lazy one, whose walk refuses a scalar itself.
const DECODED_SCALAR = Union{AbstractString, Number, Nothing}

# `T` is a static parameter, so only the branch it takes is compiled.
function _SU.make(st::_SU.StructStyle, ::Type{KwdefBind{T}}, source) where {T}
    T isa Union && return walk_nullable(st, T, source)
    T <: Vector && return walk_vector(st, T, source)
    T <: Dict && return walk_dict(st, T, source)
    source isa DECODED_SCALAR && _throw_not_an_object()
    fields = KwdefFields{T, typeof(st)}(st, Pair{Symbol, Any}[])
    pos = _SU.applyeach(st, fields, source)
    return kw_build(T, fields.kwargs), pos
end

# `null` binds what StructUtils binds for the same `Union`: `missing` when `T` admits it, else `nothing`.
function walk_nullable(st, ::Type{T}, source) where {T}
    _SU.nulllike(st, source) && return _SU.make(st, Missing <: T ? Missing : Nothing, source)
    return _SU.make(st, KwdefBind{non_null(T)}, source)
end

# The two containers, filled as StructUtils fills them, except that an element is a `KwdefBind` too.
# Its call is static: a container is walked only when its element is one Nitro binds.
struct VectorFill{E, S}
    style::S
    out::Vector{E}
end
function (fill::VectorFill{E})(_, value) where {E}
    element, pos = _SU.make(fill.style, KwdefBind{E}, value)
    push!(fill.out, element)
    return pos
end
function walk_vector(st, ::Type{Vector{E}}, source) where {E}
    source isa DECODED_SCALAR && _throw_scalar_for_collection()
    out = E[]
    return out, _SU.applyeach(st, VectorFill{E, typeof(st)}(st, out), source)
end

struct DictFill{K, V, S}
    style::S
    out::Dict{K, V}
end
function (fill::DictFill{K, V})(key, value) where {K, V}
    element, pos = _SU.make(fill.style, KwdefBind{V}, value)
    fill.out[_SU.liftkey(fill.style, K, key)] = element
    return pos
end
function walk_dict(st, ::Type{Dict{K, V}}, source) where {K, V}
    source isa DECODED_SCALAR && _throw_scalar_for_collection()
    out = Dict{K, V}()
    return out, _SU.applyeach(st, DictFill{K, V, typeof(st)}(st, out), source)
end

# An array hands its elements over with integer keys, an object its field names. JSON.jl would bind
# a struct from an array positionally; the keyword path refuses it. An empty array has no element
# to refuse and binds every default.
#
# The key is materialized once. JSON.jl hands it over undecoded, and comparing an escaped key to a
# `String` decodes it again on every comparison: one long escaped key, matched against every field
# of a wide struct, would allocate its length once per field.
function (fields::KwdefFields)(key, value)
    key isa Integer && _throw_not_an_object()
    return bind_field!(fields, String(key), value)
end

# One literal comparison per field, unrolled so each branch knows its field's type statically. A
# key matching no field returns `nothing`, and JSON.jl skips its value.
@generated function bind_field!(fields::KwdefFields{T}, key, value) where {T}
    body = Expr(:block)
    for name in fieldnames(T)
        push!(body.args, :(key == $(String(name)) &&
            return bind_field!(fields, $(QuoteNode(name)), $(fieldtype(T, name)), value)))
    end
    push!(body.args, :(return nothing))
    return body
end

# A field's type takes one of the same two parses as `json_bind`'s `T`, with the same problem:
# compiled for every field type, an `Int` field's would hold a keyword walk it never takes, and a
# `Vector` field's would recurse into `Vector`'s own fields (#508). Only that branch is behind a
# barrier. It is the one a field rarely takes -- a `@kwdef` struct, or a container of them -- so a
# plain field keeps its static call and only such a field pays the dynamic one.
function bind_field!(fields::KwdefFields, name::Symbol, ::Type{FT}, value) where {FT}
    bound, pos = reaches_keyword(FT) ?
        bind_nested(FT, fields.style, value) :
        _SU.make(fields.style, FT, value)
    # A repeated key replaces the earlier value, so the last one binds. Every occurrence is parsed,
    # though, so an invalid one refuses the body even when a later one is valid -- as JSON.jl's
    # plain-struct path does.
    i = findfirst(p -> p.first === name, fields.kwargs)
    i === nothing ? push!(fields.kwargs, name => bound) : (fields.kwargs[i] = name => bound)
    return pos
end

# The barrier's result is asserted to what its source reports as a position. A JSON body's lazy
# value reports the byte after it, which the walk hands back to JSON.jl. A decoded claim is a Julia
# value and reports StructUtils' default state, `nothing`: asserting `Int` for both would refuse
# every `Claims{T}` with a nested `@kwdef` field (#765).
bind_nested(::Type{FT}, style, value::JSON.LazyValue) where {FT} =
    Base.inferencebarrier(KwdefBind{FT}())(style, value) :: Tuple{FT, Int}
bind_nested(::Type{FT}, style, value) where {FT} =
    Base.inferencebarrier(KwdefBind{FT}())(style, value) :: Tuple{FT, Nothing}

"""
Extracts a part of a json object from the body of a request and converts it into a custom struct
"""
function extract(param::Param{JsonFragment{T}}, request::LazyRequest) :: JsonFragment{T} where {T}
    require_json_media_type(param, request)
    instance = safe_extract(param, () -> rejected_fragment(T, request, string(param.name))) do
        # The fragment lookup belongs INSIDE the guard: a body that is not a JSON object
        # (`MethodError` on `getindex(::Nothing, ::String)`) or one missing this fragment's
        # key (`KeyError`) is client input, so it is a 400 as in every sibling extractor, not a
        # 500 with a backtrace.
        #
        # Through the cached `getjson`, so several fragments of one body parse it once.
        bind_fragment(T, getjson(request.request)[string(param.name)])
    end
    valid_instance = try_validate(param, instance)
    return JsonFragment{T}(valid_instance)
end

"""
Extracts the body from a request and convert it into a custom type
"""
function extract(param::Param{Body{T}}, request::LazyRequest) :: Body{T} where {T}
    instance = safe_extract(param) do
        # Never `parseparam`: its JSON fall-through would bind a struct from any body (#345).
        body = textbody(request)
        # `text(req)` gives what was sent; a bound value is text the handler can rely on (#1165).
        isvalid(body) || throw(ValidationError("Invalid UTF-8 in the request body"))
        parsebody(T, body)
    end
    valid_instance = try_validate(param, instance)
    return Body{T}(valid_instance)
end

"""
Extracts a Form from a request and converts it into a custom struct
"""
function extract(param::Param{Form{T}}, request::LazyRequest) :: Form{T} where {T}
    require_form_media_type(param, request)
    # The cached `getform`, so a handler that also reads `getform`/`payload` -- or CSRFMiddleware,
    # which reads the form for its token -- does not parse the body again (#327).
    form = getform(request.request)::Dict{String,String}   # the cache is untyped; keep `Any` off the hot path
    # No pairs for an empty form: its body may have no `=`, which `getform` neither counts nor decodes.
    source = has_list_field(T) ?
        RepeatedFields(form, isempty(form) ? Pair{String,String}[] : Types.formpairs(request), "form field") : form
    instance = safe_extract(param, () -> rejected_text(T, source, :form)) do
        struct_builder(T, source) 
    end
    valid_instance = try_validate(param, instance)
    return Form{T}(valid_instance)
end

"""
Extracts path parameters from a request and convert it into a custom struct
"""
function extract(param::Param{Path{T}}, request::LazyRequest) :: Path{T} where {T}
    params = Types.pathparams(request)
    instance = safe_extract(param) do 
        struct_builder(T, params) 
    end
    valid_instance = try_validate(param, instance)
    return Path{T}(valid_instance)
end

"""
Extracts query parameters from a request and convert it into a custom struct
"""
function extract(param::Param{Query{T}}, request::LazyRequest) :: Query{T} where {T}
    params = Types.queryvars(request)
    source = has_list_field(T) ? RepeatedFields(params, Types.querypairs(request), "query parameter") : params
    instance = safe_extract(param, () -> rejected_text(T, source, :query)) do
        struct_builder(T, source) 
    end
    valid_instance = try_validate(param, instance)
    return Query{T}(valid_instance)
end

"""
Extracts Headers from a request and convert it into a custom struct
"""
function extract(param::Param{Header{T}}, request::LazyRequest) :: Header{T}  where {T}
    headers = Types._header_map(request)
    instance = safe_extract(param) do 
        _check_header_utf8(T, headers)
        struct_builder(T, headers) 
    end
    valid_instance = try_validate(param, instance)
    return Header{T}(valid_instance)
end

# A header is bytes on the wire, and the handler is promised text (#1144). Only a header `T` binds:
# one nobody reads must not fail the request. The value is never quoted.
function _check_header_utf8(::Type{T}, headers::Dict{String, String}) where {T}
    for (name, value) in headers
        isvalid(value) && continue
        # Unnamed for a dictionary, which binds names the client chose.
        T <: AbstractDict && throw(ValidationError("Invalid UTF-8 in a request header"))
        any(field -> String(field) == name, fieldnames(T)) &&
            throw(ValidationError("Invalid UTF-8 in header $name"))
    end
    return nothing
end

"""
Binds the verified token claims of `getprincipal(req)` into a custom struct (#527).
"""
function extract(param::Param{Claims{T}}, request::LazyRequest) :: Claims{T} where {T}
    return extract(param, request, _claims_unauthorized, _claims_forbidden)
end

# The form a route's binding calls (#988): the factories resolved when the route was registered --
# the route's `path(…; claims_…)`, then the `App`'s (`Core.claims_strategy`).
function extract(param::Param{Claims{T}}, request::LazyRequest, unauthorized::U,
                 denied::D) :: Claims{T} where {T, U, D}
    req = request.request
    principal = getprincipal(req)
    if principal === nothing
        @debug "Claims{T} refused: no token principal" parameter = param.name type = T
        throw(AuthDenial(_deny(unauthorized, req, :missing_credentials)))
    end
    claims = getfield(principal, :claims)
    # The refusals are built after their `catch` has ended: inside it, a factory or the app's
    # `error_response` could read the claim's value through `current_exceptions()` (#1096).
    why = nothing
    local instance::T, valid_instance::T
    try
        instance = claims_bind(T, claims)
    catch e
        is_unrecoverable(e) && rethrow()
        # `e` is dropped on purpose: a `MethodError` from the conversion holds the claim's value,
        # and claims carry identities, so nothing of it is kept or logged. The diagnosis is only a
        # better message, so a failure inside it costs the message, never the 403.
        why = try
            claims_mismatch(T, claims)
        catch d
            is_unrecoverable(d) && rethrow()
            "the claims do not bind to $T"
        end
        @debug "Claims{T} refused: the token's claims do not bind" parameter = param.name type = T why
    end
    why === nothing || throw(AuthDenial(_claims_forbidden_response(denied, req, why)))
    try
        valid_instance = try_validate(param, instance)
    catch e
        e isa ValidationError || rethrow()
        @debug "Claims{T} refused: a validator rejected the claims" message = e.msg
        why = "a validator rejected the claims"
    end
    why === nothing || throw(AuthDenial(_claims_forbidden_response(denied, req, why)))
    return Claims{T}(valid_instance)
end

# The default `denied` names the claim that failed; an app's factory is told only the reason, and so
# is its `error_response`.
function _claims_forbidden_response(denied::D, req::Request, why::String) :: Response where {D}
    denied === _claims_forbidden &&
        return _refused(Response(403, "Forbidden: " * why), req, :forbidden)
    return _deny(denied, req, :forbidden)
end

"""
    claims_bind(T, claims::Dict{String, Any}) :: T

The verified claims converted to `T` with `json_bind`'s binder, which walks a `Dict` exactly as it
walks a JSON body: StructUtils' `make` with Nitro's read style, through `KwdefBind{T}` for a
`@kwdef` struct. There is no JSON parse and no re-serialization: the token was decoded and validated
by `jwt_validator` already. The call goes through `inferencebarrier` for the reason `json_bind`'s
does (#508): only the branch a type takes is compiled.
"""
claims_bind(::Type{T}, claims::Dict{String, Any}) where {T} =
    Base.inferencebarrier(claims_binder(T))(claims) :: T

struct ClaimsBinder{P} end
(::ClaimsBinder{P})(claims) where {P} = first(_SU.make(NITRO_READ_STYLE, P, claims))

# A collection field takes only a collection. StructUtils walks whatever source it is handed, so a
# scalar claim bound to an array, set or dict field would make an EMPTY one -- `"aud" => "api"`
# would bind `aud::Vector{String}` as `String[]`, and a deny-list check on it admit everything --
# where `Json{T}` refuses the same `{"aud":"api"}`. These are the scalars a decoded claim can be. A
# JSON body never reaches this method: JSON.jl hands `make` its own lazy values, not Julia scalars.
_SU.make(::NitroReadStyle, ::Type{T}, ::Union{AbstractString, Number, Nothing}) where
    {T <: Union{AbstractArray, AbstractSet, AbstractDict}} = _throw_scalar_for_collection()
# `KwdefBind` makes the same check itself.

claims_binder(::Type{T}) where {T} = reaches_keyword(T) ? ClaimsBinder{KwdefBind{T}}() : ClaimsBinder{T}()

# Which claim made `claims_bind` fail, for the refusal: the first field whose claim does not bind
# as the field's type, else the first required field with no claim. Runs on the refusal path only,
# and names fields of `T` and their declared types, never a value. The error the bind raised is
# no help: a conversion's `MethodError` names neither the field nor anything safe to repeat.
function claims_mismatch(::Type{T}, claims::Dict{String, Any}) :: String where {T}
    # Only a record's fields are claims. A `Tuple` or a collection has fields of its own that are
    # not claim names, and a StructUtils-tagged field may bind a claim under another name.
    generic = "the claims do not bind to $T"
    (T isa DataType && isstructtype(T)) || return generic
    T <: Union{Tuple, NamedTuple, AbstractArray, AbstractSet, AbstractDict} && return generic
    isempty(_SU.fieldtags(_SU.DefaultStyle(), T)) || return generic
    keyword = binds_by_keyword(T)
    defaults = keyword ? (;) : _SU.fielddefaults(_SU.DefaultStyle(), T)
    kwargs = Pair{Symbol, Any}[]
    for name in fieldnames(T)
        key = String(name)
        FT = fieldtype(T, name)
        if haskey(claims, key)
            bound = try
                claims_field_bind(FT, claims[key])
            catch e
                is_unrecoverable(e) && rethrow()
                return "claim '$key' is not of type $(Base.nonnothingtype(FT))"
            end
            push!(kwargs, name => bound)
        elseif Nothing <: FT || Missing <: FT
            push!(kwargs, name => (Nothing <: FT ? nothing : missing))
        elseif !keyword && !haskey(defaults, name)
            return "claim '$key' is missing"
        end
    end
    # A `@kwdef` struct knows its own defaults: whichever keyword it still needs had no claim.
    if keyword
        try
            T(; kwargs...)
        catch e
            is_unrecoverable(e) && rethrow()
            e isa UndefKeywordError && e.var in fieldnames(T) && return "claim '$(e.var)' is missing"
        end
    end
    return "the claims do not bind to $T"
end

# The same two parses as `bind_field!`, behind the same barrier. Choosing the TYPE with a ternary
# would hand `make` a union, so every claim field would compile the keyword walk too, plain or not
# (#755).
# The value is a decoded claim, not JSON text, so `make` reports no position: assert on the value.
claims_field_bind(::Type{FT}, value) where {FT} =
    reaches_keyword(FT) ?
        first(Base.inferencebarrier(KwdefBind{FT}())(NITRO_READ_STYLE, value)) :: FT :
        first(_SU.make(NITRO_READ_STYLE, FT, value))

"""
Extracts a cookie from a request and converts it into a custom type.
This is a helper used by the cookie strategy in Core.
"""
function extract(param::Param{Cookie{T}}, request::LazyRequest, secret_key::Union{AbstractString, SecretString, CookieKey, Nothing}) :: Cookie{T} where {T}
    return extract(param, request, secret_key, string(param.name))
end

# The form a route's binding calls: `cookie_name` is resolved at registration, the route's
# `cookie_names` entry or the parameter's own name (`Core._cookie_name`, #988).
function extract(param::Param{Cookie{T}}, request::LazyRequest, secret_key::Union{AbstractString, SecretString, CookieKey, Nothing},
                 cookie_name::String) :: Cookie{T} where {T}

    # Use get_cookie to handle parsing, decryption and type conversion
    # We pass T() or a representative value of type T as default to trigger type parsing if needed,
    # but here safe_extract handles parseparam(T, ...) so we just get the raw/decrypted string.
    #
    # That string is NOT percent-decoded, and must not be: `set_cookie!` does not percent-encode
    # on write — `_validate_cookie_value` rejects out-of-range octets instead, and `%` is a legal
    # cookie octet. Decoding here would therefore mangle any cookie carrying a literal `%` on the way
    # back in (#70).
    # From the REQUEST, not `headers(request)`: that is a lowercased Dict keeping only the last
    # `cookie` header, so repeated headers would resolve differently here than in
    # `get_cookie(req)` / `parse_cookies(req)` (#329).
    val = Cookies.get_cookie(request.req, cookie_name; encrypted=!isnothing(secret_key), secret_key=secret_key)
    
    if isnothing(val)
        return Cookie(cookie_name, T)
    end

    instance = safe_extract(param) do 
        parseparam(T, val) 
    end
    
    valid_instance = try_validate(param, instance)
    return Cookie{T}(cookie_name, valid_instance)
end

"""
Extracts a session from a request using the application context as a store.
"""
function extract(param::Param{Session{T}}, request::LazyRequest, secret_key::Union{AbstractString, SecretString, CookieKey, Nothing}, app_context::Any) :: Session{T} where {T}
    return extract(param, request, secret_key, app_context, "session")
end

function extract(param::Param{Session{T}}, request::LazyRequest, secret_key::Union{AbstractString, SecretString, CookieKey, Nothing},
                 app_context::Any, session_cookie_name::String) :: Session{T} where {T}
    # 1. The session cookie name: resolved when the route was registered (the route's
    # `cookie_names` entry, else "session"), and passed in.

    # 2. Extract the session ID from cookies
    val = Cookies.get_cookie(request.req, session_cookie_name; encrypted=!isnothing(secret_key), secret_key=secret_key)
    
    if isnothing(val) || isempty(val)
        return Session(session_cookie_name, T)
    end

    # 3. Lookup in App Context
    if ismissing(app_context)
        return Session(session_cookie_name, T)
    end

    # app_context is expected to be a Context object
    store = app_context.payload

    # Only a session store is read (#327). Any other context, a `Dict` included, is not indexed by
    # the cookie's value: a context that is the app's CONFIGURATION would let `Cookie:
    # session=admin_defaults` bind that config entry as the session, and without a `secret_key` the
    # client picks the cookie value freely.
    if !(store isa AbstractSessionStore{String})
        @warn "Session{T} reads only an AbstractSessionStore{String} app context; this one is not a store, so no Session{T} parameter will ever bind a session" context_type = typeof(store) maxlog = 1
        return Session(session_cookie_name, T)
    end

    instance = try
        get_session(store, val)
    catch e
        # The store is application code, so "it threw" means "no session for this id" and the
        # extractor falls back. The three in `is_unrecoverable` are not that (#254).
        is_unrecoverable(e) && rethrow()
        nothing
    end

    # A stored value of another type is not this parameter's session; reaching `try_validate` with
    # it would be a 500.
    if isnothing(instance) || !(instance isa T)
        return Session(session_cookie_name, T)
    end

    valid_instance = try_validate(param, instance)
    return Session{T}(session_cookie_name, valid_instance)
end

"""
    extract(param::Param{Files{Vector{FormFile}}}, request::LazyRequest) :: Files{Vector{FormFile}}

Extracts **all** uploaded files from a `multipart/form-data` request body.

Returns a `Files` wrapper whose `.payload` is a `Vector{FormFile}`.
If the request is not multipart or contains no files, the vector is empty.
"""
function extract(param::Param{Files{Vector{FormFile}}}, request::LazyRequest) :: Files{Vector{FormFile}}
    instance = safe_extract(param) do
        parsed = multipartbody(request)
        files = FormFile[]
        for (_, value) in parsed
            if value isa FormFile
                push!(files, value)
            elseif value isa Vector{FormFile}
                append!(files, value)
            end
        end
        files
    end
    valid_instance = try_validate(param, instance)
    return Files(valid_instance)
end

"""
    extract(param::Param{Files{FormFile}}, request::LazyRequest) :: Files{FormFile}

Extracts a **single** uploaded file from a `multipart/form-data` request body.
The file is matched by the parameter name (e.g., a handler parameter named `document`
will look for a multipart field called `"document"`).

Throws a `ValidationError` if no file is found with that field name.
"""
function extract(param::Param{Files{FormFile}}, request::LazyRequest) :: Files{FormFile}
    instance = safe_extract(param) do
        parsed = multipartbody(request)
        name = string(param.name)
        value = get(parsed, name, nothing)
        if isnothing(value)
            throw(ValidationError("No file found for field '$(name)' in multipart form data"))
        end
        if value isa FormFile
            value
        elseif value isa Vector{FormFile}
            first(value)
        else
            throw(ValidationError("Field '$(name)' is not a file upload"))
        end
    end
    valid_instance = try_validate(param, instance)
    return Files(valid_instance)
end

# ─── MultipartForm{T} — typed mixed multipart (text fields + files) ──────────

"""
    extract(param::Param{MultipartForm{T}}, request::LazyRequest) :: MultipartForm{T}

Extracts a `multipart/form-data` request body and binds **both** its text fields and
its file parts into a single typed struct `T`.

`T` must be constructible from its fields in declaration order (a plain `struct` or a
`@kwdef struct`). Each field of `T` is bound by its type:

| Field type                  | Source                                            |
|-----------------------------|---------------------------------------------------|
| `String`                    | single text field (by field name)                 |
| `T <: Number`, `Bool`       | single text field, parsed; a float must be finite |
| an `@enum`, `Date`, `DateTime`, `Time`, `UUID`, `Char`, a type with `Base.parse(T, ::String)` | single text field, by the parser `Form{T}` uses |
| a `Vector` of any type above | all text fields under that name, in the order sent, each parsed as a single one is |
| `FormFile`                  | single uploaded file (by field name)              |
| `Vector{FormFile}`          | all uploaded files under that name                |
| `Union{X, Nothing}`         | optional — `nothing` when the field is absent     |

For a `@kwdef struct`, a field absent from the body falls back to its declared default;
an absent `Union{X, Nothing}` field always binds to `nothing` (taking precedence over a
default). A required field (no default, no `Nothing` in its type) that is absent is an error.

**A field of any other type is an `ArgumentError` when the route is registered**, with or without a default: a
struct, a `Dict`, a `Vector` of one of those or of another `Vector`, an abstract number type.

A request whose `Content-Type` is not `multipart/form-data` is an `UnsupportedMediaTypeError`
(→ 415). Throws a `ValidationError` (→ 400) when a required field is missing, a value cannot be
parsed, or `validate(::T)` fails.

```julia
struct ImportUpload
    user_id  :: String
    ibge_id  :: Int
    files    :: Vector{FormFile}
end

function submit_import(req, payload::MultipartForm{ImportUpload})
    data = payload.payload
    data.files     # ::Vector{FormFile}
    data.ibge_id   # ::Int
end
```
"""
function extract(param::Param{MultipartForm{T}}, request::LazyRequest) :: MultipartForm{T} where {T}
    # Reject a genuinely non-multipart request up front. Detect this from the
    # Content-Type rather than from an empty parse result, so that a well-formed
    # (but empty or incomplete) multipart body falls through to the field binder
    # and gets a specific "Missing field 'X'" error instead of a misleading
    # "Content-Type must be multipart/form-data".
    content_type = Messages.header(request.request, "Content-Type", "")
    if !is_multipart_form_media_type(content_type)
        # 415, like a JSON extractor given the wrong type (#327).
        throw(UnsupportedMediaTypeError("parameter '$(param.name)' needs a multipart/form-data body"))
    end

    parsed = multipartbody(request)
    instance = safe_extract(param) do
        multipart_struct_builder(T, parsed)
    end
    valid_instance = try_validate(param, instance)
    return MultipartForm{T}(valid_instance)
end

"""
Builds an instance of `T` by binding each of its fields from a parsed multipart body.

A plain `struct` is constructed positionally in declaration order. A `@kwdef struct`
is constructed by keyword so that **field defaults are honored**: a field absent from
the body falls back to its declared default. An absent `Union{Nothing, _}` field always
binds to `nothing` (the documented optional rule, which takes precedence over a default),
and an absent field with neither a default nor `Nothing` in its type raises a
`ValidationError`.
"""
function multipart_struct_builder(::Type{T}, parsed::AbstractDict) :: T where {T}
    # A `@kwdef` struct exposes a keyword constructor accepting all its fields;
    # a plain struct does not. Building the former by keyword lets us omit absent
    # fields so their declared defaults apply.
    if kw_constructible(T)
        return multipart_kw_build(T, parsed)
    end
    args = Any[multipart_bind(String(name), fieldtype(T, name), parsed) for name in fieldnames(T)]
    # A `NamedTuple` is built from a tuple of its values, as for `Form{T}`.
    T <: NamedTuple && return T(Tuple(args))
    return T(args...)
end

function multipart_kw_build(::Type{T}, parsed::AbstractDict) :: T where {T}
    kwargs = Pair{Symbol, Any}[]
    for name in fieldnames(T)
        field = String(name)
        ftype = fieldtype(T, name)
        if haskey(parsed, field)
            push!(kwargs, name => multipart_bind(field, ftype, parsed))
        elseif ftype isa Union && Nothing in Base.uniontypes(ftype)
            push!(kwargs, name => nothing)   # documented optional → nothing
        end
        # else: absent and non-optional — omit so the struct's own default applies.
    end
    try
        return T(; kwargs...)
    catch e
        e isa UndefKeywordError &&
            throw(ValidationError("Missing required field '$(e.var)'"))
        rethrow()
    end
end

multipart_bind(field::String, ::Type{String}, parsed::AbstractDict) =
    multipart_text_value(field, parsed)

function multipart_bind(field::String, ::Type{N}, parsed::AbstractDict) where {N <: Number}
    # A union of number types is `<: Number` too, and wins dispatch over the `Union` method below;
    # `tryparse` on a union recurses until the stack overflows. Try the members one by one instead.
    N isa Union && return invoke(multipart_bind, Tuple{String, Union, AbstractDict}, field, N, parsed)
    return multipart_parse(field, N, multipart_text_value(field, parsed))
end

multipart_bind(field::String, ::Type{Bool}, parsed::AbstractDict) =
    multipart_parse(field, Bool, multipart_text_value(field, parsed))

# One text of a form as a value of the field's type: a single field's, or one element of a list's. No
# message holds the text.
function multipart_parse(field::String, ::Type{N}, text::String) where {N <: Number}
    # The `Union` method below, for the reason `multipart_bind` gives.
    N isa Union && return invoke(multipart_parse, Tuple{String, Union, String}, field, N, text)
    raw = strip(text)
    result = tryparse(N, raw)
    isnothing(result) && throw(ValidationError("Field '$field' could not be parsed as $N"))
    # `tryparse(Float64, "nan")` and `"1e999"` (→ Inf) succeed (#327).
    result isa AbstractFloat && !isfinite(result) &&
        throw(ValidationError("Field '$field' must be a finite number"))
    return result
end

function multipart_parse(field::String, ::Type{Bool}, text::String)
    raw = strip(text)
    raw in ("true", "1", "yes") && return true
    raw in ("false", "0", "no") && return false
    throw(ValidationError("Field '$field' is not a valid Bool value"))
end

# Each member in turn, as for a single field of a union type.
function multipart_parse(field::String, union_type::Union, text::String)
    for current_type in Base.uniontypes(union_type)
        _tries_text(current_type, union_type) || continue
        try
            return multipart_parse(field, current_type, text)
        catch e
            is_unrecoverable(e) && rethrow()
        end
    end
    throw(ValidationError("Could not bind multipart field '$field' to $union_type"))
end

# Any other type: by the parser `Form{T}` uses (#1185).
function multipart_parse(field::String, ::Type{T}, text::String) where {T}
    String <: T && return text
    value = try
        Some(parseparam(T, text))
    catch e
        is_unrecoverable(e) && rethrow()
        nothing
    end
    # Outside the `catch`, and with no cause: the parser's own error quotes the submitted text.
    value === nothing && throw(ValidationError("Field '$field' could not be parsed as $T"))
    return something(value)
end

# Whether a member of a union is tried on a text. Beside a `String`, which the text already is, only a
# number or a file is (#1185).
function _tries_text(@nospecialize(member), union_type::Union)
    (member === Nothing || member === Missing) && return false
    String in Base.uniontypes(union_type) && member !== String && !(member <: Number) &&
        takes_form_text(member) && return false
    return true
end

multipart_bind(field::String, ::Type{Vector{String}}, parsed::AbstractDict) =
    multipart_text_values(field, parsed)

# A list: every text sent under the name, each parsed as a single field of the element's type is.
function multipart_bind(field::String, ::Type{Vector{E}}, parsed::AbstractDict) where {E}
    binds_multipart_text(E) ||
        throw(ValidationError("Unsupported multipart field type Vector{$E} for field '$field'"))
    return E[multipart_parse(field, E, text) for text in multipart_text_values(field, parsed)]
end

function multipart_bind(field::String, ::Type{FormFile}, parsed::AbstractDict)
    value = get(parsed, field, nothing)
    isnothing(value) && throw(ValidationError("Missing file field '$field'"))
    value isa FormFile && return value
    if value isa Vector{FormFile}
        length(value) == 1 && return first(value)
        throw(ValidationError("Field '$field' expected one file but received $(length(value))"))
    end
    throw(ValidationError("Field '$field' is not a file upload"))
end

function multipart_bind(field::String, ::Type{Vector{FormFile}}, parsed::AbstractDict)
    value = get(parsed, field, nothing)
    isnothing(value) && throw(ValidationError("Missing file field '$field'"))
    value isa FormFile && return FormFile[value]
    # A copy: the parse is the request's shared cache (#539), so handing out its vector would let
    # one handler's `push!` show up in `getfiles(req)` and in every other extractor.
    value isa Vector{FormFile} && return copy(value)
    throw(ValidationError("Field '$field' is not a file upload"))
end

function multipart_bind(field::String, union_type::Union, parsed::AbstractDict)
    member_types = Base.uniontypes(union_type)
    optional = Nothing in member_types
    optional && !haskey(parsed, field) && return nothing

    last_error = nothing
    for current_type in member_types
        _tries_text(current_type, union_type) || continue
        try
            return multipart_bind(field, current_type, parsed)
        catch e
            is_unrecoverable(e) && rethrow()
            last_error = e
        end
    end
    last_error isa ValidationError && throw(last_error)
    throw(ValidationError("Could not bind multipart field '$field' to $union_type"))
end

# Any other type: one text field.
function multipart_bind(field::String, ::Type{T}, parsed::AbstractDict) where {T}
    takes_form_text(T) || throw(ValidationError("Unsupported multipart field type $T for field '$field'"))
    return multipart_parse(field, T, multipart_text_value(field, parsed))
end

"""
    binds_multipart(T) :: Bool

Whether a multipart form can bind a field of type `T` at all: one of the `multipart_bind` methods above can
answer something but an error. What registration asks (`refuse_multipart_field`, #1185). A union needs one
member that can.
"""
function binds_multipart(@nospecialize(T)) :: Bool
    T isa Union && return any(binds_multipart, Base.uniontypes(T))
    (T === Nothing || T === Missing) && return false
    (T === FormFile || T === Vector{FormFile}) && return true
    T isa DataType && T <: Vector && return binds_multipart_text(eltype(T))
    return binds_multipart_text(T)
end

# Whether one text of a form binds a `T`: a single field, or the element of a list. Never a file.
function binds_multipart_text(@nospecialize(T)) :: Bool
    T isa Type && T <: Number && !(T isa Union) &&
        return isconcretetype(T) && hasmethod(tryparse, Tuple{Type{T}, String})
    return takes_form_text(T)
end

# Whether Nitro's own `extract` binds `MultipartForm{T}`: an app can have a method for its `T`.
binds_own_multipart(::Type{X}) where {X <: MultipartForm} =
    parentmodule(which(extract, Tuple{Param{X}, LazyRequest})) === (@__MODULE__)

function multipart_text_value(field::String, parsed::AbstractDict) :: String
    value = get(parsed, field, nothing)
    isnothing(value) && throw(ValidationError("Missing text field '$field'"))
    value isa AbstractString && return String(value)
    if value isa Vector && eltype(value) <: AbstractString
        length(value) == 1 && return String(first(value))
        throw(ValidationError("Field '$field' expected one value but received $(length(value))"))
    end
    (value isa FormFile || value isa Vector{FormFile}) &&
        throw(ValidationError("Field '$field' is a file upload, expected text"))
    throw(ValidationError("Field '$field' has unsupported multipart value type $(typeof(value))"))
end

function multipart_text_values(field::String, parsed::AbstractDict) :: Vector{String}
    value = get(parsed, field, nothing)
    isnothing(value) && throw(ValidationError("Missing text field '$field'"))
    value isa AbstractString && return String[String(value)]
    value isa Vector && eltype(value) <: AbstractString && return String[String(v) for v in value]
    (value isa FormFile || value isa Vector{FormFile}) &&
        throw(ValidationError("Field '$field' is a file upload, expected text"))
    throw(ValidationError("Field '$field' has unsupported multipart value type $(typeof(value))"))
end

end