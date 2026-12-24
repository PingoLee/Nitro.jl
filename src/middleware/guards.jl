module GuardsMiddleware
using ...Messages: Response
using ...Types: Request

using ...Core: getsession, getprincipal, with_session   # `getsession`: the docstrings link it
using JSON
using ...Types: Nullable, Principal, _is_identity, _trimmed, with_json_value, _state
import ...Util
using ...Util: _check_denial_factory, _deny

export GuardMiddleware, login_required, role_required, permission_required,
	claim_required, kid_required

# Shared denial response for authorization guards. Module-level `const` Responses are
# reuse-safe in Nitro (non-consuming write path, see nitro-core §4), so denials are
# allocation-free. Contract: 401 = unauthenticated (auth middleware), 403 = authenticated
# but not authorized (guards), 302 = browser redirect (`login_required`). That contract is the
# default: every guard takes a `denied` factory (#515), and an app whose clients only handle a
# `401` may answer a wrong-`kid` token with one. `_deny` checks what the factory returns, so a
# factory that answers no response is an error at the factory, not a mystery at the guard.
const FORBIDDEN = Response(403, "Forbidden")

# The default `denied` of the claim and kid guards.
_forbidden(::Request, ::Symbol) = FORBIDDEN
Util._nitro_refusal(::typeof(_forbidden)) = true     # `App(error_response = …)` may render it (#1096)

"""
    GuardMiddleware(guards::Function...)

Turn authorization guards into a route or global middleware. Each guard is a
`req -> Union{Nothing, Response}`: `nothing` admits the request, and a response denies it
and is returned as-is. Guards run in order and the first denial short-circuits the rest and the
handler.

**Any other result is an error, never an admission.** A guard that returns `false`, a `Dict`, a
status code or a message throws an `ArgumentError` naming the guard and the result's type. The server
answers that with a `500`, and the handler does not run:

```julia
only_admins = req -> getuser(req)["role"] == "admin"                     # ✗ `false` is a 500
only_admins = req -> getuser(req)["role"] == "admin" ? nothing :
                     Res.json(Dict("error" => "forbidden"); status = 403) # ✓
```

```julia
path("/admin/reports", reports;
     middleware = [BearerAuth(Auth.jwt_validator(secret)), GuardMiddleware(login_required(), role_required("admin"))])
```

The shipped guards are [`login_required`](@ref), [`claim_required`](@ref) and its aliases
[`role_required`](@ref) and [`permission_required`](@ref), and [`kid_required`](@ref). Any
function of the same shape is a guard. Guards authorize, they do not authenticate: put the auth
middleware that sets `getuser(req)` **before** this layer.

The status contract: an auth middleware answers `401` for no or bad credentials, the claim guards
answer `403` for an authenticated caller without the right, and `login_required` answers a `302`
browser redirect. Those are defaults. Each shipped guard takes `denied`, a factory
`(req::Request, reason::Symbol) -> Response` called with `:forbidden` (the claim and
kid guards) or `:login_required` (`login_required`); it follows the same rules as the auth
middleware's `unauthorized` (see
[`BearerAuth`](@ref Nitro.Core.Middleware.AuthMiddleware.BearerAuth)). A factory that returns
anything but a `Response` is an error, not an admission.

Without a `denied`, `App(error_response = …)` builds the claim and kid guards' `403` when the app has
one, with `info.kind` `:forbidden`. It is never called for `login_required`'s redirect, nor for the
response a guard of your own returns: that response is sent as it is.
"""
GuardMiddleware(guards::Function...) = GuardLayer(guards)

# The guards and this layer are named structs, not closures (#1102): `Nitro.describe` reads what each
# one requires from its fields. They stay `<: Function`, which is what `GuardMiddleware`, `path` and
# `serve` accept, and each prints its name only (`_MaskedGuard` below): a field can hold a denial
# factory that closes over a secret.
struct GuardLayer{G<:Tuple} <: Function
	guards::G
end

function (layer::GuardLayer)(handle::Function)
	# The closure captures the layer, not its guards, so that printing it is masked too.
	return function(req::Request)
		# A counter, not `enumerate`: over a tuple of five or more distinct closures,
		# `enumerate` allocates per request where the plain loop does not.
		position = 0
		for guard in layer.guards
			position += 1
			result = guard(req)
			result === nothing && continue
			result isa Response && return result
			_refuse_guard_result(position, guard, result)
		end
		return handle(req)
	end
end

# Fail closed (#519): the same rule `_deny` applies to a denial factory, applied to every guard.
# A guard that "denies" with `false`, a `Dict` it meant to serialize, a status `Int` or a message
# `String` must never ADMIT the request. It is an error, which the server answers with a 500; the
# handler never runs. The message names the guard and the result's type NAME only -- the value is
# whatever the application put in it, and a full type can carry a value as a parameter
# (`Val{secret}`), so `nameof(typeof(result))` rather than `typeof(result)`.
@noinline function _refuse_guard_result(position::Int, guard::Function, result)
	throw(ArgumentError("GuardMiddleware: guard #$position ($(nameof(guard))) returned a " *
	                    "$(nameof(typeof(result))); a guard must return `nothing` to admit the request " *
	                    "or a `Response` to deny it"))
end

# Claims resolution for the claim guards. The same two slots as `_request_kid`, with the
# OPPOSITE precedence (see there for why a kid differs): a
# `user_validator` parks the app's user object at `user` and the verified `Principal` at
# `auth_claims`, so reading only `user` denies a correctly-authenticated request (#24).
#
# The precedence is deliberate and asymmetric. If the app's user object is READABLE as
# claims it is authoritative, and an absent claim means denial — a token's `role=admin` is
# verified but STALE, while an app dict that dropped the key after a demotion is fresh.
# Only when the app user is not a claims source at all do we fall back to the token's
# verified claims. An app that wants token claims honored merges them into the object its
# `user_validator` returns.
function _request_claims(req::Request, session_key::String)::Nullable{AbstractDict}
	st = _state(req)
	user = st.user
	user isa AbstractDict && return user          # incl. `Principal`

	claims = st.auth_claims
	claims isa AbstractDict && return claims

	# `user` is the vouching slot: if an auth middleware put a non-claims identity there,
	# the raw session is not a claims source for that identity, so deny rather than fall
	# back. A non-dict `auth_claims` alone does NOT gate the fallback — nothing vouched.
	user === nothing || return nothing

	# The raw session is app data, not an authentication: it is a claims source only while
	# it carries the login marker `login_required` checks (#337). A logout that deletes or
	# nulls `session_key` but leaves `role` behind must not stay authorized as that role.
	return with_session(_session_claims, req, session_key)
end

# `f(claims, args...)`, with the claims source at its concrete type when it is one Nitro produces:
# the `Principal` an auth middleware stores, or a `Dict{String,Any}` / `JSON.Object{String,Any}`
# (a session, an app's claims dict). `_request_claims` can only say `AbstractDict`, and every read
# of an abstract dict is a dynamic call, which `juliac --trim` rejects (#747,
# docs/design/juliac-trim.md §3.11). An app's own dict type keeps the JIT's dynamic call, and a
# trimmed image refuses it, as `with_json_value` refuses a value of a type it does not list.
#
# `@nospecialize`: the argument arrives as `AbstractDict`, and a method
# specialized per dict type makes the call to it the dynamic dispatch this exists to avoid.
function _with_claims(f::F, @nospecialize(claims::AbstractDict), args::Vararg{Any,N}) where {F,N}
	claims isa Principal && return f(claims, args...)
	claims isa Dict{String, Any} && return f(claims, args...)
	claims isa JSON.Object{String, Any} && return f(claims, args...)
	return _with_foreign_claims(f, claims, args...)
end

@noinline function _with_foreign_claims(f::F, @nospecialize(claims), args::Vararg{Any,N}) where {F,N}
	_trimmed() && throw(ArgumentError(
		"Nitro: a trimmed image reads claims from a Principal or a Dict{String,Any}; got a $(nameof(typeof(claims)))"))
	return f(claims, args...)
end

# `claim_required`'s two kinds. The claim value is `Any`, so it is read through the closed dispatch
# over JSON values; `value` is the guard's own, at its concrete type, so `==` against each JSON type
# is static. Each answers what `get(claims, claim, nothing) == value` and `value in container` do.
_claim_equals(claims, claim::String, value) = with_json_value(_is_equal_to, get(claims, claim, nothing), value)
# Not asserted `Bool`: `missing == value` is `missing`, which reaches the guard's `||` and throws
# there, so a `missing` claim never admits.
#
# `true == 1` in Julia, but a claim that says `true` and one that says `1` are two claims (#1148).
_is_equal_to(actual, value) = actual == value
_is_equal_to(::Bool, ::Number) = false
_is_equal_to(::Number, ::Bool) = false
_is_equal_to(actual::Bool, value::Bool) = actual == value

function _claim_contains(claims, claim::String, value)
	container = get(claims, claim, nothing)
	container isa Vector{Any} && return _vector_contains(container, value)
	container isa AbstractVector || return false
	return _foreign_contains(container, value)
end

# `any(item -> _is_equal_to(item, value), container)`, element by element through the closed
# dispatch. Including `any`'s three-valued answer: a compare that answers `missing` (a
# `missing` element, which only an app's own claims dict can hold) does not stop a later match, and
# with no match it makes the answer `missing`, which the guard refuses by throwing, as above.
function _vector_contains(container::Vector{Any}, value)
	saw_missing = false
	for item in container
		matched = with_json_value(_is_equal_to, item, value)
		if matched === missing
			saw_missing = true
		elseif matched
			return true
		end
	end
	return saw_missing ? missing : false
end

@noinline function _foreign_contains(@nospecialize(container), value)
	_trimmed() && throw(ArgumentError(
		"Nitro: a trimmed image reads a :contains claim as a JSON array; got a $(nameof(typeof(container)))"))
	return any(item -> _is_equal_to(item, value), container)
end

# The session as a claims source, at its concrete type (`with_session`).
_session_claims(session::Dict{String,Any}, session_key::String) =
	_is_identity(_session_marker(session, session_key)) ? session : nothing
_session_claims(::Nothing, ::String) = nothing

# The login marker of a raw session. Shared by `login_required` and the claim guards so they
# cannot disagree about who is logged in. The session is the `Dict{String,Any}` `setsession!`
# takes (#1001), so a `Symbol`-keyed marker cannot be stored, and is not looked for.
_session_marker(session::Dict{String,Any}, session_key::String) = Base.get(session, session_key, nothing)

# `login_required`'s denial factory: the app's `denied`, else the redirect. Resolved in a function
# rather than in branches of the guard factory, so the closure captures a variable assigned once
# (a branch-assigned capture is boxed -- `test/closure_boxing_tests.jl`).
function _login_denial(redirect_url::Nullable{String}, denied)
	if denied === nothing
		location = redirect_url === nothing ? "/login" : redirect_url
		# Built per request: nothing about a redirect needs to be a shared `const`.
		return (::Request, ::Symbol) -> Response(302, ["Location" => location])
	end
	redirect_url === nothing || throw(ArgumentError(
		"login_required: pass `redirect_url` or `denied`, not both — `denied` replaces the redirect"))
	return _check_denial_factory(denied, :denied)
end

"""
    login_required(; redirect_url::Nullable{String} = nothing, session_key::String = "user_id", denied = nothing)

Guard that admits an authenticated request and otherwise answers `302` with
`Location: redirect_url`. With neither `redirect_url` nor `denied` given, it redirects to
`"/login"`. It is a factory, so call it: `GuardMiddleware(login_required())`.

Pass `denied` — a factory `(req, reason) -> Response`, called with `:login_required` — to
answer something other than a redirect, e.g. a JSON `401`. It replaces the redirect, so passing
both `denied` and `redirect_url` is an `ArgumentError`.

A request counts as authenticated in one of two ways, and they are trusted differently:

1. **An auth middleware set the request's user** (`BearerAuth`, `CookieAuthMiddleware`, or your
   own, through `setuser!`). The identity is trusted as-is, whatever its shape, so a JWT principal without a
   `user_id` passes. What is refused is a value that is no identity at all: a `Bool`, `""`,
   `missing`, or an empty dict — the same set the auth middleware answers with a `401`.
2. **Otherwise, the raw [`getsession`](@ref) dict**, which must carry `session_key` with an
   identity as its value. An anonymous visitor accumulates session data too (a cart, a CSRF
   token), so a non-empty session alone is not a login — and neither is a logout that set
   `session["user_id"] = nothing` rather than deleting the key.

`login_required` checks *that* someone is logged in, not *what* they may do. Stack
[`claim_required`](@ref) or [`role_required`](@ref) after it for that. For a JSON API a redirect
is usually the wrong answer; an auth middleware's own `401` already covers the anonymous case.
"""
function login_required(; redirect_url::Nullable{String}=nothing, session_key::String="user_id", denied=nothing)
	return LoginGuard(session_key, _login_denial(redirect_url, denied))
end

struct LoginGuard{D<:Function} <: Function
	session_key::String
	denied::D
end

function (guard::LoginGuard)(req::Request)
	# Two distinct sources of "user", which must be trusted differently:
	#
	#   1. the request's user, set by an auth middleware (BearerAuth /
	#      CookieAuthMiddleware / a SessionAuthMiddleware) — the request has
	#      ALREADY been authenticated, so trust the identity as-is. It need not
	#      contain `session_key` (a JWT-claims identity is keyed by `sub`, not
	#      `user_id`), and it may be a struct rather than a Dict.
	#
	#   2. The raw `getsession(req)` dict, used only as a fallback when no middleware
	#      set the user. This is NOT an authenticated identity — an anonymous
	#      visitor accumulates session data (e.g. a cart) — so it counts as
	#      logged in only when it carries the login marker (`session_key`).
	#
	# Conflating the two (admitting any non-empty dict) is an auth bypass;
	# requiring `session_key` on source 1 would instead lock out legitimate
	# token-authenticated users.
	#
	# Both sources go through `_is_identity` (src/types.jl), the predicate the auth
	# middleware rejects with (#313). A user that is set but is no identity — `false`
	# from a predicate validator, `""`, an empty dict — is a denial, NOT a fall-through to
	# the session: something vouched, and what it vouched for is nobody.
	ctx_user = _state(req).user
	if ctx_user !== nothing
		_is_identity(ctx_user) && return nothing
		return _deny(guard.denied, req, :login_required)
	end

	# Through `with_session`, as `_request_claims` reads it: the session SessionMiddleware
	# stores is read with static calls (docs/design/juliac-trim.md §3).
	with_session(_logged_in, req, guard.session_key) === true && return nothing
	return _deny(guard.denied, req, :login_required)
end

# Does the raw session carry the login marker? At the session's concrete type (`with_session`).
_logged_in(session::Dict{String,Any}, session_key::String) = _is_identity(_session_marker(session, session_key))
_logged_in(::Nothing, ::String) = false

"""
    claim_required(claim, value; kind=:equals, session_key="user_id", denied=<403 Forbidden>)

Declarative authorization guard on a claim of the request principal: 403 unless the
principal's `claim` matches `value`. `denied`, a factory `(req, reason) -> Response` called
with `:forbidden`, replaces that `403` (see [`GuardMiddleware`](@ref)).

- `kind = :equals` — the claim's value must `==` `value` (e.g. a role or action claim).
- `kind = :contains` — the claim must be a list containing `value` (e.g. permissions/scopes).

A `Bool` never matches a number, though Julia says `true == 1`: a claim of `1` is not `true`.

The claims are resolved in three steps: the request's user (`getuser(req)`) when an auth
middleware set something dict-like there (a `Principal`, or your own claims dict); otherwise the
verified `Principal` the auth middleware kept beside it (`getprincipal(req)`), which is where a
`user_validator`'s token claims ride; otherwise the raw `getsession(req)` dict, for session-based apps — but only while it
carries the login marker `session_key` with an identity as its value, the same test
[`login_required`](@ref) applies. A logged-out session that kept its `role` authorizes
nothing. A non-dict user (a plain user struct with no accompanying claims) denies rather
than falling through to the session. `role_required` and `permission_required` are thin
aliases over this guard.

!!! warning "A struct user authorizes off the token, not off your lookup"
    Those first two steps decide how fast a revocation takes effect. A dict-like user is
    authoritative — an absent claim denies, so a demotion applies on the next request. A
    struct user is not a claims source, so the guard reads the token's claims instead:
    verified, but issued in the past and never re-checked against your `user_validator`'s
    result. A demoted user keeps what the token says until it expires. Return a dict merging
    your fresh state if revocation must take effect within the token TTL.
"""
function claim_required(claim::String, value; kind::Symbol=:equals, session_key::String="user_id", denied=_forbidden)
	_check_denial_factory(denied, :denied)
	kind === :equals && return ClaimGuard(_claim_equals, claim, value, session_key, denied)
	kind === :contains && return ClaimGuard(_claim_contains, claim, value, session_key, denied)
	throw(ArgumentError("claim_required kind must be :equals or :contains, got $(repr(kind))"))
end

# `matches` is `_claim_equals` or `_claim_contains`, a type parameter so the call stays static.
struct ClaimGuard{M<:Function,V,D} <: Function
	matches::M
	claim::String
	value::V
	session_key::String
	denied::D
end

function (guard::ClaimGuard)(req::Request)
	claims = _request_claims(req, guard.session_key)
	if claims === nothing || !_with_claims(guard.matches, claims, guard.claim, guard.value)
		return _deny(guard.denied, req, :forbidden)
	end
	return nothing
end

"""
    role_required(role; role_key = "role", session_key = "user_id", denied = <403 Forbidden>)

Guard that answers `403` unless the principal's `role_key` claim equals `role`. Exactly
`claim_required(role_key, role; kind = :equals, session_key, denied)`; see [`claim_required`](@ref) for
where the claims are read from, when the session counts, and how fast a revocation takes effect.
"""
role_required(role::String; role_key::String="role", session_key::String="user_id", denied=_forbidden) =
	claim_required(role_key, role; kind=:equals, session_key, denied)

"""
    permission_required(permission; permissions_key = "permissions", session_key = "user_id", denied = <403 Forbidden>)

Guard that answers `403` unless the principal's `permissions_key` claim is a list containing
`permission`. Exactly `claim_required(permissions_key, permission; kind = :contains, session_key, denied)`;
see [`claim_required`](@ref).
"""
permission_required(permission::String; permissions_key::String="permissions", session_key::String="user_id", denied=_forbidden) =
	claim_required(permissions_key, permission; kind=:contains, session_key, denied)

# The verified key id of the request principal: the kid of the token's own `Principal`, read
# through `getprincipal` so the guard and the handler accessor cannot disagree (#517). That
# means `auth_claims` FIRST. A `user_validator` puts the application's object at `user`, and
# that object may be a `Principal` the app built with a `kid` of its own, which nothing
# verified. The asymmetry with `_request_claims`, which prefers `user`, is deliberate: there a
# fresher app object may revoke a stale claim, but a kid is a property of the token, and the app
# cannot know more about which key signed it than the decode did.
#
# There is deliberately no session fallback -- a kid is meaningless in a session, so absence
# denies.
function _request_kid(req::Request)::Nullable{String}
	principal = getprincipal(req)
	return principal === nothing ? nothing : principal.kid
end

"""
    kid_required(allowed; denied = <403 Forbidden>)

Authorization guard on the *verified* JWT key id: 403 unless the token that authenticated
this request was verified against a keyset and its resolved `kid` is in `allowed` (a
string or collection of strings).

`denied`, a factory `(req, reason) -> Response` called with `:forbidden`, replaces that
`403` — an API whose clients only handle `401` answers a wrong-`kid` token with one:

```julia
const UNAUTHORIZED = (req, reason) -> Res.json(Dict("error" => "Unauthorized"); status = 401)

middleware = [BearerAuth(Auth.jwt_validator(keyset); unauthorized = UNAUTHORIZED),
              GuardMiddleware(kid_required(["importer"]; denied = UNAUTHORIZED))]
```

The guard reads the kid from [`getprincipal`](@ref Nitro.Core.getprincipal)`(req)`, the same
place a handler reads it, so the two always agree.

Use with a keyset-backed `jwt_validator` — the resulting `Principal` carries the verified
`kid` (as does the `(user, principal)` tuple flow, through the verified claims `getprincipal` reads).
Custom validators opt in by returning a `Principal`. Requests authenticated with a single
string secret never carry a trusted kid and are denied. That holds even when a
`user_validator` returns a `Principal` it built with a `kid` of its own: the token's `Principal`
is read first, and an app-built kid is never trusted (#517).
"""
function kid_required(allowed; denied=_forbidden)
	_check_denial_factory(denied, :denied)
	allowed_set = allowed isa AbstractString ? Set{String}((String(allowed),)) :
		Set{String}(String(kid) for kid in allowed)
	isempty(allowed_set) && throw(ArgumentError("kid_required requires at least one allowed key id"))
	return KidGuard(allowed_set, denied)
end

struct KidGuard{D} <: Function
	allowed::Set{String}
	denied::D
end

function (guard::KidGuard)(req::Request)
	kid = _request_kid(req)
	if kid === nothing || !(kid in guard.allowed)
		return _deny(guard.denied, req, :forbidden)
	end
	return nothing
end

# SECURITY: a struct prints its fields by default, and a denial factory or a claim value the app chose
# can hold anything. The names say which guard it is; what it requires is `Nitro.describe`'s to say.
const _MaskedGuard = Union{GuardLayer, LoginGuard, ClaimGuard, KidGuard}
_guard_name(::GuardLayer) = "GuardMiddleware"
_guard_name(::LoginGuard) = "login_required"
_guard_name(::ClaimGuard) = "claim_required"
_guard_name(::KidGuard) = "kid_required"
Base.show(io::IO, g::_MaskedGuard) = print(io, _guard_name(g), "(…)")
Base.show(io::IO, ::MIME"text/plain", g::_MaskedGuard) = show(io, g)

end # module GuardsMiddleware
