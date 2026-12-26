# OIDC peer-fidelity lessons (long-form)

The test peers around the native OIDC lane, and the class of failure they
hid. AGENTS.md carries the one-line rule; the story lives here. Append new
lessons at the bottom, annotate rather than rewrite.

> **Annotated 2026-12-19.** The two surfaces this lesson is about — the
> Python operator window and the recordings view — were retired into the
> Go apps that day (pbx-lens, webphone), and `OidcSessionManager`
> (`modules/telephony/oidc_session.py`) left with them. The invariant
> stands and now guards the pbx-lens's OIDC login: the lens is the
> stack's OIDC consumer, its login code lives upstream, and the
> stack-side duties that remain are a scope-gating stub IdP in a VM
> suite and an alarm on the lens's `sso_error=group` (TODO_LIST).

## A fake IdP that emits every claim tests nothing

**The 42-day dead login (2026-10-28 → 2026-12-09).** The native-OIDC flip
gave `/operator/` and `/recordings/` a Pocket-ID login with a required
group. `OidcSessionManager` requested `scope="openid profile email"`; Pocket
ID emits the `groups` claim only when the authorize URL asks for it, so both
surfaces bounced every real login with `sso_error=group` while every suite
stayed green — the fake IdP in the tests answered the claims unconditionally,
so a request that could never work in production satisfied every assertion.

The stack's own health probe made it worse: `/operator/healthz` never touches
the OIDC path, so a 42-day total lockout looked exactly like a healthy
surface. Green unit specs, green health probe, dead product.

**The invariant.** A test peer must be **no more permissive than the wire it
replaces**. Concretely, for an OIDC fake:

- emit a claim only when the request asked for its scope (gate on the
  authorize URL's `scope` parameter, never on the client's required groups);
- keep a negative spec that fails when the manager forgets the scope: a
  required group plus a request without `groups` must reproduce the real
  IdP's "no claim" behaviour, and the manager's own spec must assert the
  scope is appended;
- assert at the APP layer too (the authorize `Location` header), because the
  manager-level spec cannot see a caller that builds its own request;
- alarm on the surface's error marker (`sso_error=group`) — an error page
  nobody pages on is not a signal.

**Provenance for claim-shaped fakes.** HTTP peers for keyed cloud APIs (Telnyx,
Gemini) carry documentation-only provenance by agreement; an OIDC peer has no
such excuse once a real exchange exists. Capture one live exchange into
`tests/fixtures/` and replay it, the way the FreeSWITCH event socket is
captured (`tests/fixtures/esl-auth-exchange.json` + `tests/esl_capture.py`,
which refuses a command the capture never held). Until then the fake's
docstring names the divergence it knowingly carries.

**Related class, same root.** Three messaging features shipped dead behind
green stubs (issue #5) and the ESL stubs answered shapes FreeSWITCH never
sends (2026-12-03 capture helper). The pattern is identical: a peer written
from what the code expects, instead of from what the wire does, converts a
production bug into a passing test. `scripts/markers_check.py`'s
stub-provenance arm exists so every `Stub*`/`_Fake*` peer names its source;
extending that arm to OIDC/claim fakes is tracked in TODO_LIST.

_Origin: 2026-12-09 operator/recordings group-scope lockout
(`docs/status/2026-12-09_01-59_operator-oidc-group-scope-lockout.md`)._
