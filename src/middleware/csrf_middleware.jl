module CSRFMiddleware_
using ...Messages: Headers, Response
using ...Types: Request

import ...Messages
import ...Constants
import JSON

using ...Types: CookieConfig, Nullable, _trimmed, _state
using ...Cookies: get_cookie, set_cookie!, _set_framework_cookie!
import ...Cookies
using ...Crypto: secure_random_bytes, _empty_hmac_key, _hmac_sha256, SecretString, reveal, base64url_encode,
    base64url_decode
using ...Errors: is_unrecoverable
using ...Res: json
using ...Core: own_response_headers, getjson, getform, with_session, header_name_isequal
using ...Util: _refused, _mark_private!, _auth_credential, _ascii_casefold_eq, _rebuild_with_headers,
    _cookie_on_raw_value

export CSRFMiddleware, csrf_token!, issue_csrf_token!, validate_csrf_token

const SAFE_METHODS = Set(("GET", "HEAD", "OPTIONS", "TRACE"))

# Is `method` in `SAFE_METHODS`, case-insensitively? HTTP.jl stores the request-line method as
# sent -- `get` stays `get` -- so the fold is needed, but `uppercase(String(method))` built a
# String on every request to answer it (#562). Only A-Z fold: a method is an ASCII token on the
# wire, and a non-ASCII spelling that Unicode uppercasing would have admitted -- `optıons`, with a
# dotless `ı`, uppercases to `OPTIONS` -- is unsafe.
_is_safe_method(method::AbstractString)::Bool = any(m -> _ascii_casefold_eq(method, m), SAFE_METHODS)

# `__Host-` by default: the cookie is deliberately readable by JS (the SPA has to echo the
# token), so the browser-enforced prefix is what stops a sibling subdomain from writing a
# different origin's CSRF cookie. Signing alone cannot -- a signature proves the server minted
# the token, not that it minted it for *this* client, which is what the binding below adds.
const DEFAULT_COOKIE_NAME = "__Host-csrf_token"

# The cookie's default `Max-Age`: seven days, `SessionMiddleware`'s default `absolute_max_age`, so
# the cookie never expires before a default session can (#441). A longer lifetime protects nothing
# less: the token verifies only under the session it was minted for (#23), so a cookie that
# outlives its session is inert, and the next request on the new session gets a fresh one. It used
# to be one hour, which sent an idle single-page app down the 403-and-retry path every hour.
# This layer cannot read the session middleware's lifetimes; a test pins the two defaults equal.
const DEFAULT_TTL = 7 * 86400

# The HMAC covers the random token AND the caller's binding (the session id), so a token minted
# for one client does not verify for another. `binding` never travels in the cookie -- only its
# HMAC does -- because the cookie is not httponly and the session id must stay off the JS side.
#
# The token is LENGTH-PREFIXED so that a (token, binding) pair has exactly one encoding. A plain
# `token * sep * binding` is ambiguous the moment either half can contain `sep`, and on the
# verification path `token` is the attacker-controlled half of the cookie: given a server-minted
# signature over `T|X|S`, an attacker re-slices it as token=`T|X`, binding=`S` and it verifies for
# session `S` -- the cross-client bypass this whole change exists to close. Nitro's own session
# ids are UUIDs and cannot contain a separator, but `binding` is a public parameter of
# `issue_csrf_token!`/`validate_csrf_token`, so the encoding has to guarantee this, not the caller.
function _csrf_signature(secret::String, token::AbstractString, binding::AbstractString)
    token_string = String(token)
    message = string(ncodeunits(token_string), ':', token_string, String(binding))
    return base64url_encode(_hmac_sha256(secret, message))
end

# Compare two strings without an early-exit, so attackers can't recover the
# expected signature/token byte-by-byte from response timing. The length check
# itself is not secret (token lengths are fixed and public).
function _constant_time_equals(left::AbstractString, right::AbstractString)
    left_bytes = codeunits(left)
    right_bytes = codeunits(right)
    length(left_bytes) == length(right_bytes) || return false
    diff = UInt8(0)
    @inbounds for index in eachindex(left_bytes)
        diff |= xor(left_bytes[index], right_bytes[index])
    end
    return diff == 0
end

const _EMPTY_SECRET_MESSAGE =
    "the CSRF secret is empty, or equivalent to the empty HMAC key, so anyone could sign a " *
    "valid CSRF token with the empty string. An unset environment variable read as " *
    "get(ENV, \"CSRF_SECRET\", \"\") is the usual cause -- read it with a `nothing` default " *
    "and fail at startup instead"

# Refuse the key `_csrf_signature` would sign under before any token is minted or checked
# (#269), by the same HMAC rule `Auth` applies to a JWT secret (#264). Every public entry
# point calls it: the middleware once at construction, and the two primitives on each call,
# since a handler may reach them directly. Deliberately no `repr(secret)` in the message.
function _check_csrf_secret(secret::AbstractString)
    _empty_hmac_key(secret) && throw(ArgumentError(_EMPTY_SECRET_MESSAGE))
    return nothing
end

# Random bytes in a raw token, which is their unpadded base64url: `_RAW_LENGTH` (43) characters.
const _TOKEN_BYTES = 32
const _RAW_LENGTH = cld(8 * _TOKEN_BYTES, 6)

function _generate_raw_token()
    return base64url_encode(secure_random_bytes(_TOKEN_BYTES))
end

# ── masking (#436) ───────────────────────────────────────────────────────────────
# The raw token never goes into a response body. What a handler gets is
# `base64url(mask ‖ (mask ⊕ raw))` with a fresh random `mask` per call, the one-time pad Django
# (`mask_cipher_secret`), Rails (`masked_authenticity_token`) and Spring Security 6
# (`XorCsrfTokenRequestAttributeHandler`) use. A compressed body that carries a fixed secret
# next to reflected input leaks that secret through its length, byte by byte (BREACH); a value
# that changes on every response leaves nothing stable to leak. The cookie is not in the body and
# keeps the raw token.

# `ncodeunits` of a masked token: unpadded base64url of 2 × `_TOKEN_BYTES` bytes. A raw token is
# 43 and a whole signed cookie value 87, so the length alone says which form was presented.
const _MASKED_LENGTH = cld(8 * 2 * _TOKEN_BYTES, 6)

# `raw_token` is one this module minted: freshly generated, or the raw half of a cookie whose
# signature verified under our secret, which `_verify_signed_token` admits only at
# `_RAW_LENGTH`. So it always decodes to `_TOKEN_BYTES` bytes.
#
# One buffer, filled with random bytes; the second half is then overwritten with mask ⊕ raw. It
# runs on every request that carries a valid cookie, so it allocates no mask or XOR temporaries.
function _mask_token(raw_token::AbstractString)::String
    token_bytes = base64url_decode(raw_token)
    n = length(token_bytes)
    masked = secure_random_bytes(2n)
    @inbounds for i in 1:n
        masked[n+i] = masked[i] ⊻ token_bytes[i]
    end
    return base64url_encode(masked)
end

"""
The raw token a masked value carries, or `nothing` when `presented` is not a well-formed masked
token. It does not say the token is *valid* -- the caller still compares the result with the
cookie's verified raw half. Never throws on client input: a malformed value is just not a match.
"""
function _unmask_token(presented::AbstractString)::Nullable{String}
    ncodeunits(presented) == _MASKED_LENGTH || return nothing
    masked = try
        base64url_decode(presented)
    catch e
        e isa ArgumentError || rethrow()
        return nothing
    end
    length(masked) == 2 * _TOKEN_BYTES || return nothing
    mask = view(masked, 1:_TOKEN_BYTES)
    cipher = view(masked, _TOKEN_BYTES+1:2*_TOKEN_BYTES)
    return base64url_encode(mask .⊻ cipher)
end

"""
Does the token the client presented match the cookie's verified `raw_token`? Three forms are
accepted:

- **masked** (`csrf_token!`, `issue_csrf_token!`, `getcsrftoken(req)`) -- unmasked, then
  compared with the raw token;
- **raw** -- the cookie's part before the first `.`, which a single-page app can read from
  `document.cookie`. It never appears in a body Nitro writes, so accepting it reopens no BREACH;
- **the whole signed cookie value**, as before.
"""
function _presented_matches(presented::AbstractString, raw_token::AbstractString,
                            cookie_value::AbstractString)
    unmasked = _unmask_token(presented)
    candidate = unmasked === nothing ? presented : unmasked
    return _constant_time_equals(candidate, raw_token) ||
           _constant_time_equals(presented, cookie_value)
end

function _signed_token(secret::String, raw_token::String, binding::AbstractString)
    return string(raw_token, ".", _csrf_signature(secret, raw_token, binding))
end

function _parse_signed_token(value::AbstractString)
    parts = split(String(value), '.', limit=2)
    length(parts) == 2 || return nothing, nothing
    return parts[1], parts[2]
end

"""
Return the raw token carried by `cookie_value` if its signature verifies under `binding`,
otherwise `nothing`. A cookie signed for a *different* binding is indistinguishable from a
forged one on purpose -- both are simply not this client's token.
"""
function _verify_signed_token(secret::String, cookie_value::AbstractString, binding::AbstractString)
    raw_token, signature = _parse_signed_token(cookie_value)
    raw_token === nothing && return nothing
    # Only the shape this module mints: `_mask_token` decodes the result, and a verified token of
    # any other shape would make it throw -- a 500 on every request carrying the cookie (#436
    # review). The length is public, so checking it first leaks nothing.
    ncodeunits(raw_token) == _RAW_LENGTH || return nothing
    _constant_time_equals(signature, _csrf_signature(secret, raw_token, binding)) || return nothing
    return String(raw_token)
end

"""
The value a token is bound to: the session id `SessionMiddleware` puts on the request (`getsessionid`).

It is the only identifier present on *every* request, anonymous first visits included -- a user
id is not (`Principal.id` is nullable, and a session-only app never populates `getuser(req)`).
`nothing` means the pipeline cannot bind, and every caller here fails closed on that.
"""
# The state's `session_id` is a `String` or `nothing` (#1049 step 5a): what `SessionMiddleware` and
# `regenerate_session!` store. Any other string type an application stored used to be converted
# here, or refused in a trimmed image (`_foreign_binding`); nothing else can write the field now.
_binding(req::Request)::Nullable{String} = _state(req).session_id

function _warn_unbound()
    @warn "CSRFMiddleware has no session to bind tokens to: the request has no session id " *
          "(`getsessionid(req) === nothing`). Put SessionMiddleware OUTSIDE CSRFMiddleware in the pipeline " *
          "(`middleware=[SessionMiddleware(store = MemoryStore()), CSRFMiddleware(secret)]`). Until " *
          "then no token is issued and every unsafe request is rejected." maxlog=1
    return nothing
end

"""
    _bearer_only(req) -> Bool

True when a bearer token in the `Authorization` header is the request's ONLY credential: the
scheme is `Bearer` (any case, RFC 9110 §11.1), the token is non-empty, and there is no `Cookie`
header at all (#438).

CSRF exists because a browser attaches cookies to a cross-site request on its own. It never
attaches an `Authorization` header that way: a cross-site page can set one only through
`fetch` with a CORS preflight this server's `Cors` would have to allow. So a request with no
cookie and a bearer header carries nothing a forger could borrow, and the token check protects
nothing on it.

ANY `Cookie` header, even one this layer has never heard of, keeps the check on. This layer
cannot see the session or auth cookie names (`SessionMiddleware`'s lives in its closure, and
`BearerAuth(cookie_name=...)` can authenticate FROM a cookie), and a mixed request, with a
bearer header and an ambient cookie, is exactly the one a page that won a permissive CORS
policy can send. Failing closed on it costs an API client that also carries, say, a load
balancer's affinity cookie a token; failing open would cost the session.

Header values are bytes, possibly malformed UTF-8, so this trims and case-folds without
consulting the Unicode tables (`_auth_credential`).
"""
function _bearer_only(req::Request)::Bool
    bearer = false
    for (name, value) in req.headers
        header_name_isequal(name, "Cookie") && return false
        if header_name_isequal(name, "Authorization")
            # Every instance must be a bearer credential: two `Authorization` lines, one of
            # them something else, is not a request to guess about.
            _is_bearer_credential(value) || return false
            bearer = true
        end
    end
    return bearer
end

# `Bearer <token68>` (RFC 6750 §2.1): one scheme, one token. The scheme and separator are
# `_auth_credential`'s, the parser `BearerAuth` uses too (#470). A token68 holds no whitespace
# and no comma, which also refuses two ADJACENT `Authorization` lines: HTTP.jl folds those into
# one value joined with `,` (`HTTP.appendheader`). Non-adjacent lines stay separate;
# `_bearer_only` checks each.
function _is_bearer_credential(value::AbstractString)::Bool
    token = _auth_credential(value, "bearer")
    return token !== nothing && !any(c -> c == ' ' || c == '\t' || c == ',', token)
end

_validate_cookie_prefix(cookie_name::AbstractString, config::CookieConfig) =
    Cookies._validate_cookie_prefix(cookie_name, config; label = "CSRF cookie",
                                    plain_name = "csrf_token")

"""
    issue_csrf_token!(res, secret; binding, cookie_name, ttl, config) -> String

Mint a token bound to `binding` and set it on `res`. Returns the token **masked** (#436): the
value the client echoes in the `X-CSRF-Token` header, safe to put in a response body. It is
different on every call, so a compressed body that carries it cannot leak it through its length
(BREACH). The cookie keeps the raw token, and the raw token verifies too.

`binding` is required and has no default on purpose: an unbound token is the defect this
function used to have, so there must be no way to ask for one by omission.

Throws `ArgumentError` when `secret` is empty or equivalent to the empty HMAC key (a run of
up to 64 NUL bytes) -- a token signed under it is one anyone can sign.
"""
function issue_csrf_token!(res::Response, secret::String; binding::AbstractString, cookie_name::String=DEFAULT_COOKIE_NAME, ttl::Int=DEFAULT_TTL, config::CookieConfig=CookieConfig(httponly=false, secure=true, samesite="Lax", path="/", maxage=ttl))
    _check_csrf_secret(secret)
    _validate_cookie_prefix(cookie_name, config)
    raw_token = _generate_raw_token()
    _set_token_cookie!(res, secret, raw_token, binding, cookie_name, ttl, config)
    return _mask_token(raw_token)
end

# Signs `raw_token` under `binding` and sets it on `res`. Split out of `issue_csrf_token!` so the
# middleware can sign a token it did NOT just generate: the one `csrf_token!` already handed the
# handler, which may have gone into the response body (#431).
function _set_token_cookie!(res::Union{Response, Headers}, secret::String, raw_token::String,
                            binding::AbstractString, cookie_name::String, ttl::Int,
                            config::CookieConfig)
    _set_framework_cookie!(res, cookie_name, _signed_token(secret, raw_token, binding), config, false, ttl)
    return nothing
end

# The request state's CSRF fields (#1049 step 5a; they were `req.context` keys). `csrf_token` is
# long-standing and read by handlers (`getcsrftoken`): the client's token, MASKED (#436), or
# `nothing`. The others are the middleware's private handshake with `csrf_token!`.
#   csrf_raw           -- the raw token behind `csrf_token`. Never put it in a body: it is the
#                         fixed secret a BREACH length oracle recovers. Only the cookie carries it.
#   csrf_active        -- set by the middleware before the handler: `csrf_token!` may be called.
#   csrf_binding       -- the session id the client's verified token is bound to (the binding at
#                         entry). A rotation since then makes that token the PRE-rotation one.
#   csrf_requested     -- set by `csrf_token!`: the response must carry the token it returned.
#   csrf_minted_here   -- set by `csrf_token!` when it generated the token in this request, so no
#                         one but this response has seen it.

# Record `raw_token` (or `nothing`) as the client's token, and expose it masked as `csrf_token`.
function _set_context_token!(req::Request, raw_token::Nullable{String})
    st = _state(req)
    st.csrf_raw = raw_token
    st.csrf_token = raw_token === nothing ? nothing : _mask_token(raw_token)
    return nothing
end

"""
    csrf_token!(req::Request) -> String

Return this client's CSRF token, minting one if it has none. Call it from a handler behind
`CSRFMiddleware` wherever the client needs the token: a hidden `_csrf` form field, a JSON body
for a single-page app, a `<meta>` tag.

`CSRFMiddleware` creates a token on its own only when the visitor already has a session, or this
request saves one anyway. A first visit that nothing else gives a session gets no token unless a
handler calls this (#431). That is Django's `get_token`, and it is what keeps health checks,
bearer clients and scanners from creating a session per request.

The returned value is what the client sends back in the `X-CSRF-Token` header, the `_csrf` form
field, or the `_csrf` JSON key. The middleware sets the matching cookie on the response, and
keeps the session the token is bound to. A client that already holds a valid token gets that one
back, and its cookie is re-sent so its `Max-Age` starts again: a token just put in a page does
not expire before the page is used.

The value is **masked** (#436): the same token, under a fresh random mask on every call, so two
calls return different strings and every one of them verifies. That keeps the token safe in a
response body that a proxy compresses: a fixed secret next to reflected input leaks through the
compressed length (BREACH), and a value that changes on every response leaves nothing to leak.
The raw token, the part of the cookie before the first `.`, is accepted too, for a single-page
app that reads it from `document.cookie`. Compare tokens through the middleware, never with `==`.

**Call it after any `regenerate_session!` in the same handler**, as a login does. A rotation
retires the client's existing token, the way Django's `rotate_token` does on login, so a token
taken *before* the rotation is replaced in the cookie and the one the handler embedded stops
working. A token this call minted in the same request is kept across a rotation, since no one
else can have seen it.

```julia
login_form(req) = Res.html(\"\"\"
    <form method="post" action="/login">
      <input type="hidden" name="_csrf" value="\$(csrf_token!(req))">
      ...
    </form>\"\"\")

# A single-page app fetches it at startup, and again after a login, a logout or a 403, and
# echoes it in `X-CSRF-Token`.
path("/api/csrf", req -> Res.json(Dict("token" => csrf_token!(req))); method = "GET")
```

The token is URL-safe base64 (`A-Z a-z 0-9 - _`), so it needs no escaping in HTML.

Throws `ArgumentError` if `CSRFMiddleware` did not run on this request, or if it has no session
to bind the token to (put `SessionMiddleware` outside `CSRFMiddleware`). It never returns an
unbound token.
"""
function csrf_token!(req::Request)::String
    st = _state(req)
    st.csrf_active || throw(ArgumentError(
        "csrf_token! was called on a request CSRFMiddleware did not handle. Add " *
        "CSRFMiddleware(secret) to the pipeline, inside SessionMiddleware (#431)."))
    _binding(req) === nothing && throw(ArgumentError(
        "csrf_token! has no session to bind the token to: the request has no session id. " *
        "Put SessionMiddleware OUTSIDE CSRFMiddleware in the pipeline."))
    token = st.csrf_raw
    # The client's own token is reused only while the session it is bound to is still the
    # session. After a rotation it is the pre-login token, and re-binding it to the new session
    # would let whoever knew it before the login keep using it after (#431 review).
    minted_here = st.csrf_minted_here
    stale = !minted_here && st.csrf_binding != _binding(req)
    if token === nothing || stale
        token = _generate_raw_token()
        st.csrf_minted_here = true
    end
    st.csrf_requested = true
    # A fresh mask per call (#436). `csrf_token` holds the one handed out last.
    st.csrf_raw = token
    masked = _mask_token(token)
    st.csrf_token = masked
    return masked
end

# Will the session outlive this response without CSRF's help? Then a token costs no extra store
# row, and the middleware mints one unasked (#431). Otherwise only `csrf_token!` makes it mint:
# keeping a session just to bind a token to it is what turned every cookieless GET into a store
# write under a global `CSRFMiddleware`, undoing #317.
#
# An unset `session_new` counts as an existing session. Only `SessionMiddleware` sets it; a
# pipeline that supplies the session id some other way saves nothing on CSRF's behalf, so there is
# no growth to avoid, and minting as before keeps it working.
function _session_persists(req::Request, binding_before::Nullable{String},
                           binding_after::String)::Bool
    st = _state(req)
    st.session_new || return true
    st.session_modified && return true
    binding_before == binding_after || return true          # rotated: saved under the new id
    return with_session(_holds_data, req)
end

_holds_data(session::Dict{String,Any}) = !isempty(session)
_holds_data(::Nothing) = false

function _presented_token(req::Request, header_name::String, form_field::String)
    header_token = Messages.header(req, header_name, "")
    if !isempty(header_token)
        return String(strip(header_token))
    end
    # On a route that streams its body (#1026) the header is the only place: reading a field would
    # read the upload, before the guards inside this layer have run.
    Constants.body_mode(req) == Constants.BODY_ORDINARY || return nothing

    form = try
        getform(req)
    catch e
        # A body that will not parse carries no CSRF token, which is a 403 either way. A
        # corrupted process is not a missing token (#254).
        is_unrecoverable(e) && rethrow()
        nothing
    end
    token = _field_token(form, form_field)
    token === nothing || return token

    json = try
        getjson(req)
    catch e
        is_unrecoverable(e) && rethrow()
        nothing
    end
    return _field_token(json, form_field)
end

# The token a parsed body carries under `field`, at the types the body parsers return: a form is a
# `Dict{String,String}`, a JSON object a `JSON.Object{String,Any}`. A closed set of `isa`s, so each
# read is a static call (docs/design/juliac-trim.md §3). A JSON value that is not a string is no
# token: every token Nitro issues is one, so it could never have matched, and the answer is the
# same 403.
function _field_token(@nospecialize(body), field::String)::Nullable{String}
    body === nothing && return nothing
    body isa Dict{String,String} && return Base.get(body, field, nothing)
    if body isa JSON.Object{String,Any}
        value = Base.get(body, field, nothing)
        return value isa String ? value : nothing
    end
    return _foreign_field_token(body, field)
end

# Any other parsed body: read as before under the JIT, a `String` or `Symbol` key and the value as a
# string; a trimmed image, which has no code for it, finds no token there.
@noinline function _foreign_field_token(@nospecialize(body), field::String)::Nullable{String}
    (_trimmed() || !(body isa AbstractDict)) && return nothing
    haskey(body, field) && return string(body[field])
    haskey(body, Symbol(field)) && return string(body[Symbol(field)])
    return nothing
end

"""
Is the presented token the cookie's own -- masked, raw, or the whole signed value
(`_presented_matches`)?

This is `validate_csrf_token` minus the signature check. It says **nothing about authenticity**:
the cookie need not have been minted by us, so a client that plants a self-consistent pair
(`x.y` + `x`) satisfies it. It exists only to tell "this client's own token went stale" apart from
a blind replay, and to keep the re-issue below off the path of a request that never held a token.

What actually makes re-issuing on a rejection safe is *not* this check — it is that the minted
token is bound to **the requester's own session** and delivered only in **their own** response, so
it conveys nothing a `GET` would not have already given them. What stops an attacker using it to
churn a third party's cookie is the cookie's own configuration: `__Host-` means they cannot plant
one, and `SameSite=Lax` means a cross-site unsafe request does not carry one — so the
`cookie_value` the middleware read is `nothing` and this returns `false` at its first line. (Note the binding is *not*
`nothing` in that case: `SessionMiddleware` mints a fresh session id whenever the presented cookie
is absent or unknown, so an unauthenticated stranger still has one. The request is refused because
the token does not verify, not because there is nothing to bind to.) An app that opts out of
**both** — an unprefixed `cookie_name` *and* `samesite="None"` — re-opens a token-churn nuisance
against its own users.
"""
function _client_echoed_own_cookie(req::Request, cookie_value::Nullable{String}, header_name::String, form_field::String)
    cookie_value === nothing && return false
    raw_token, _ = _parse_signed_token(cookie_value)
    raw_token === nothing && return false
    presented = _presented_token(req, header_name, form_field)
    presented === nothing && return false
    return _presented_matches(presented, raw_token, cookie_value)
end

# A token going out in this response is bound to the session id, so that session must outlive the
# response. `SessionMiddleware` saves a NEW session only when something marks it modified (#317).
# Without this, an anonymous visitor's token was bound to an id nobody stored: the next request
# got a fresh id, the token no longer verified, and every POST was a 403. Called only when a token
# actually goes out -- never just because a safe request passed through (#431).
_keep_session!(req::Request) = (_state(req).session_modified = true; nothing)

"""
Is `res` already setting `cookie_name` itself? A handler is allowed to mint its own token (and to
return it, masked, in its body); the middleware must not then append a second, different cookie
that shadows it — `set_cookie!` appends, and the browser takes the last one, so the client would
end up holding a token that does not match what the handler told it to send.
"""
_response_sets_cookie(res::Response, cookie_name::String) =
    _response_sets_cookie(res.headers, cookie_name)

function _response_sets_cookie(headers::Headers, cookie_name::String)
    n = ncodeunits(cookie_name)
    for (name, value) in headers
        header_name_isequal(name, "Set-Cookie") || continue
        # `startswith(value, cookie_name * "=")`, without building the prefix per call (#542)
        startswith(value, cookie_name) && ncodeunits(value) > n && codeunit(value, n + 1) == UInt8('=') &&
            return true
    end
    return false
end

"""
    validate_csrf_token(req, secret; cookie_name, header_name, form_field, binding) -> Bool

`false` unless the cookie's signature verifies **under this request's binding** and the presented
token matches it. With no binding available the answer is `false`, never "unbound but valid".

Throws `ArgumentError` when `secret` is empty or equivalent to the empty HMAC key, on every
call -- not `false`, because that is a misconfiguration rather than a bad request.
"""
function validate_csrf_token(req::Request, secret::String; cookie_name::String=DEFAULT_COOKIE_NAME, header_name::String="X-CSRF-Token", form_field::String="_csrf", binding::Nullable{String}=_binding(req))
    # Before any early `false`: an unusable secret is a configuration error on every call,
    # not only on the ones that happen to carry a cookie.
    _check_csrf_secret(secret)
    binding === nothing && return false
    cookie_value = get_cookie(req, cookie_name, nothing; encrypted=false)
    return _validate_presented(req, _verified_token(secret, cookie_value, binding), cookie_value,
                               header_name, form_field)
end

# The cookie's raw token if its signature verifies under `binding`, else `nothing` -- including
# when there is no cookie or nothing to bind to. The middleware computes it once per request and
# every check reuses it: an HMAC per call, and it used to run twice on every GET (#544).
_verified_token(secret::String, cookie_value::Nullable{String}, binding::Nullable{String}) =
    (binding === nothing || cookie_value === nothing) ? nothing :
        _verify_signed_token(secret, cookie_value, binding)

# `validate_csrf_token` over what the caller already has: the cookie value it read once (#543) and
# the token it verified once (#544). `raw_token === nothing` covers no cookie, no binding and a
# bad signature alike.
function _validate_presented(req::Request, raw_token::Nullable{String},
                             cookie_value::Nullable{String}, header_name::String,
                             form_field::String)::Bool
    (raw_token === nothing || cookie_value === nothing) && return false
    presented = _presented_token(req, header_name, form_field)
    presented === nothing && return false
    return _presented_matches(presented, raw_token, cookie_value)
end

"""
    CSRFMiddleware(secret; cookie_name = "__Host-csrf_token", header_name = "X-CSRF-Token",
                   form_field = "_csrf", ttl = 604800, config = CookieConfig(...),
                   exempt_bearer = true)

CSRF protection with a signed double-submit cookie, bound to the session. `secret` is a
`String` or a `SecretString`; an empty one is an `ArgumentError`.

Every unsafe request (anything but `GET`, `HEAD`, `OPTIONS`, `TRACE`) must send the token back
in the `X-CSRF-Token` header, a `_csrf` form field, or a `_csrf` JSON key, or it gets `403`.

# Bearer-token requests

An unsafe request whose only credential is `Authorization: Bearer <token>`, with **no `Cookie`
header at all**, skips the check (#438). A browser never attaches an `Authorization` header to
a cross-site request on its own, so a forged request cannot carry one, and there is no cookie
for it to borrow. One pipeline can therefore serve a browser UI and a bearer-token API.

Any cookie keeps the check on, including one this middleware does not recognise: a request with
both a bearer header and a cookie still needs a token. Pass `exempt_bearer = false` to check
bearer-only requests too. Putting the session and CSRF layers on the browser routes alone, with
`include_routes(...; middleware = [...])`, is the other way to keep an API out of the check
(#439).

# When a token is issued

The token cookie is set on a response only when the client will need it and keeping it costs
nothing extra (#431):

- a handler called [`csrf_token!`](@ref Nitro.Core.Middleware.CSRFMiddleware_.csrf_token!)
  for it, to put it in a form or hand it to a single-page app;
- or the request's session is saved anyway: the visitor already had one, or this request wrote
  to it or rotated it.

A cookieless request nobody asked a token for, such as a health check, a bearer-token API call or
a scanner, gets no token and no session. So the middleware can sit in the global pipeline
without creating a session per request. That is Django's model. It used to mint on every safe
response and keep a session for each one, which made every cookieless `GET` a store write.

The cookie is re-issued whenever the client's token would not verify on the next request,
including after the handler rotates the session with `regenerate_session!`. A rejected request
from a client that echoed its own stale token gets a fresh one with the `403`, so a login that
rotates the session cannot lock the client out.

`App(error_response = …)` builds that `403` when the app has one, with `info.kind` `:csrf`. The fresh
cookie is added to what it returns, under the same conditions.

# The token in a response body

What `csrf_token!` and `getcsrftoken(req)` hand a handler is the token **masked** under a
fresh random mask (#436), so it differs on every response while the cookie's token stays the
same. A proxy that compresses responses therefore cannot leak it through their length (BREACH).
An unsafe request may echo the masked form, or the raw token from the cookie (the part before
the first `.`), which a single-page app can read from `document.cookie`.

# Placement

```julia
serve(app, middleware = [
    SessionMiddleware(store = MemoryStore()),   # OUTSIDE: the token is bound to its session id
    CSRFMiddleware(ENV["CSRF_SECRET"]),
])
```

With no session id on the request the middleware fails closed: it issues no token, and rejects
every unsafe request.

# Keywords

- `cookie_name`: the `__Host-` prefix stops a sibling subdomain planting a token. Browsers
  accept it only on a `Secure`, `Path=/`, `Domain`-less cookie, so a `config` that cannot carry
  it is an `ArgumentError`. For plain-HTTP development pass `cookie_name = "csrf_token"` and a
  `config` with `secure = false`.
- `header_name`, `form_field`: where the token is read from on unsafe requests.
- `ttl`: the cookie's `Max-Age`, in seconds. Seven days by default, the default `absolute_max_age`
  of `SessionMiddleware`, so the cookie does not expire before its session does (#441). Keep it
  at least as long as your session's `max_age` and `absolute_max_age`: a shorter cookie sends an
  idle single-page app or an open form into a `403` while its session is still alive. A longer
  one costs nothing, because the token stops verifying when its session ends. With no absolute
  cap (`absolute_max_age = nothing`) no `ttl` covers every session; the `403` retry does.
- `config`: the cookie's attributes. It is not `httponly`, so a browser script can read the token.
- `exempt_bearer`: skip the check on bearer-only requests (see above). `true` by default.
"""
function CSRFMiddleware(key::Union{AbstractString, SecretString}; cookie_name::String=DEFAULT_COOKIE_NAME, header_name::String="X-CSRF-Token", form_field::String="_csrf", ttl::Int=DEFAULT_TTL, config::CookieConfig=CookieConfig(httponly=false, secure=true, samesite="Lax", path="/", maxage=ttl), exempt_bearer::Bool=true)
    # The closures below capture `sealed`, never the raw key: `repr` of a closure prints its
    # captures, so a plain `String` here was published by any `@info … middleware = mw` (#307).
    # The unwrap happens per request, into a local the closure does not hold.
    sealed = key isa SecretString ? key : SecretString(key)
    _check_csrf_secret(reveal(sealed))
    _validate_cookie_prefix(cookie_name, config)
    return function(handle::Function)
        return function(req::Request)
            secret = reveal(sealed)
            binding = _binding(req)
            # Read once: every check below and the post-handler re-issue use this value (#543).
            cookie_value = get_cookie(req, cookie_name, nothing; encrypted=false)
            # Verified once, likewise (#544): the HMAC is a function of (secret, cookie, binding),
            # and only the binding can change before the post-handler check, which re-verifies
            # when it did.
            verified = _verified_token(secret, cookie_value, binding)

            # A bearer-only request has no ambient credential to forge (#438): it skips the
            # check, but not the rest -- a handler can still ask it for a token.
            if !_is_safe_method(req.method) && !(exempt_bearer && _bearer_only(req))
                binding === nothing && _warn_unbound()
                if !_validate_presented(req, verified, cookie_value, header_name, form_field)
                    # Decided before any app code runs on this path: whether the client gets a
                    # token back is this middleware's own question (#1096).
                    recover = binding !== nothing &&
                              _client_echoed_own_cookie(req, cookie_value, header_name, form_field)
                    # `App(error_response = …)` may build the body. The request is refused whatever it
                    # returns, and the token cookie goes on afterwards, so it cannot lose it.
                    default = json(Dict("error" => "Invalid CSRF token"); status=403)
                    rejection = _refused(default, req, :csrf)
                    # Read again, also when Nitro's own body is sent: a renderer may have rotated the
                    # session before it failed, and a token bound to the old id would be refused on
                    # every retry.
                    binding = _binding(req)
                    # Hand a stale-but-genuine client a working token back, or a login is a
                    # lockout: `SessionMiddleware`'s `rotate_on_auth` rotates the session id
                    # AFTER this middleware has returned, so the login response cannot carry the
                    # replacement, and an SPA that only ever POSTs would 403 forever.
                    #
                    # The token goes to the REQUESTER, bound to THEIR session, so it hands out
                    # nothing a plain GET would not have. `_client_echoed_own_cookie` keeps a
                    # blind replay off this path but proves no authenticity -- see its docstring
                    # for what actually bounds the churn risk (`__Host-` and `SameSite`).
                    # `own_response_headers` because a module-level `const` error response is an
                    # endorsed Nitro pattern, a renderer may return one, and this one must not
                    # become a shared object we mutate per request.
                    if recover && binding !== nothing
                        rendered = rejection !== default
                        rejection = own_response_headers(rejection)
                        issue_csrf_token!(rejection, secret; binding, cookie_name, ttl, config)
                        # A renderer can have said `Cache-Control: public`; Nitro's own body says
                        # nothing, and `SessionMiddleware` marks it when it writes the session.
                        rendered && _mark_private!(rejection)
                        _keep_session!(req)
                    end
                    return rejection
                end
            end
            # The client's verified token, or `nothing`, for the handler to read -- on an unsafe
            # request too, which has just proved it holds one, so a handler re-rendering a form
            # after a POST hands back the same token (under a new mask, #436).
            #
            # The mask is drawn here, before anyone knows whether the handler reads it: the token is
            # documented as set before the handler runs (#431, #436). `getcsrftoken` could draw it
            # lazily now that it is a field behind an accessor; that change is left for later.
            _set_context_token!(req, verified)
            st = _state(req)
            st.csrf_active = true
            st.csrf_binding = binding
            binding_before = binding

            response = handle(req)

            # Re-read the binding: a handler may have called `regenerate_session!`, which orphans
            # a token bound to the pre-rotation id. Re-issuing whenever the cookie would NOT
            # verify next time -- rather than only when it is absent -- gives Django-style CSRF
            # rotation on session rotation.
            #
            # This catches a HANDLER-driven rotation only. `SessionMiddleware`'s own
            # `rotate_on_auth` runs after this closure returns and is therefore invisible here;
            # the rejection path above is what recovers from that one.
            binding = _binding(req)
            if binding === nothing
                _warn_unbound()
                return response
            end
            # Under an unchanged binding the answer is the one computed before the handler; a
            # rotation (or a binding that first appeared) re-verifies under the new one.
            still_valid = binding == binding_before ? verified :
                          _verified_token(secret, cookie_value, binding)
            needs_token = still_valid === nothing
            # On the headers, one concrete type whatever the body, so the call is static. A raw
            # handler value under `serialize = false` set no cookie.
            handler_minted = response isa Response &&
                             _response_sets_cookie(response.headers, cookie_name)
            if handler_minted
                _keep_session!(req)
                return response
            end

            requested = st.csrf_requested
            given = st.csrf_raw
            if requested && given !== nothing && (!needs_token || st.csrf_minted_here)
                # The handler holds `given` and may have put it in the body, so the cookie
                # carries THAT token. Either the client's own, still valid: re-sent so its
                # Max-Age starts again, as Django does whenever `get_token` runs. Or one
                # `csrf_token!` minted in this request: signed under the final binding, which
                # follows a rotation safely because nobody else has seen it.
                raw_token = given
            elseif needs_token &&
                   (requested || _session_persists(req, binding_before, binding))
                # Lazy (#431): a fresh token only when the handler asked, or the session is
                # saved anyway. A cookieless request nobody asked a token for creates nothing.
                # `requested` lands here only with the client's pre-rotation token, which a
                # rotation retires rather than re-binds.
                raw_token = _generate_raw_token()
            else
                return response
            end
            # A cookie is due. A raw handler value under `serialize = false` cannot carry one,
            # and the handler may have put the token in it, so this fails loudly rather than
            # pass the value through without the cookie that token needs.
            response isa Response || throw(_cookie_on_raw_value("CSRFMiddleware", response))
            # Own the headers before issuing the cookie: `response` may be a shared/`const`
            # object, and setting a cookie mutates the headers in place. The cookie and the
            # `private` marking go on the copy, and the new response is built from it once.
            headers = copy(response.headers)
            _set_token_cookie!(headers, secret, raw_token, binding, cookie_name, ttl, config)
            # One visitor's credential in a Set-Cookie (and, when the handler asked, often in the
            # body): never storable by a shared cache. A refresh sends it with no session write,
            # so `SessionMiddleware` would not mark it (#431 review).
            _mark_private!(headers)
            response = _rebuild_with_headers(response, headers)
            # `given` is already the context's token; `:csrf_token` keeps the mask handed out.
            raw_token === given || _set_context_token!(req, raw_token)
            # A refresh of a still-valid token needs nothing kept: its session already exists.
            needs_token && _keep_session!(req)
            return response
        end
    end
end

end
