# Green-main-first plan executed through T08: main green in CI, whole-suite flake check green, strict types and the operator.js harness landed

> **Live remainder:** open items live in TODO_LIST.md (Blocked (owner) and
> the Low Impact rows); this snapshot is closed history.

_A point-in-time snapshot. Open items live in TODO_LIST.md; once every
open item below carries a resolution marker this file moves to
`docs/status/archived/`._

## Verdict in one paragraph

The one lane that mattered is closed: main is green in CI (run
46621632819 at `279578c`, success, airtight origin verdict) and the
whole-suite `nix flake check --no-eval-cache` passed locally at 10:05 CET
after the rename, the strict types and the new negative arms were in the
tree. The 1 percent and the 4 percent of the plan (T01 to T08) are done
except T09, which is a lock move and waits for its own window; T20 and
T25 are classified rather than fixed, and that is stated below. Pushed
tip: `7ff4f44` (the harness wiring and the second BuildFlow notes), CI
run 46666662170 success; the docs-only follow-up that carries this
report has its own run.

## a) FULLY DONE

- **T01 the WhatsApp rename** (`messaging.whatsapp.did` to `dids`): the
  two eval fixtures, `tests/messaging.nix`, the bridge test's assertion
  string, the bridge's setup-guidance text, the prod-host comment,
  `docs/deploy.md`, FEATURES, ROADMAP and AGENTS. One more thing was
  hiding under it: the eval gate's negative fixture expected
  "must be set" while the module's assertion says "must name at least
  one number", so that arm had been failing silently on the message
  match even once the option name healed. A stale root copy of
  `options.nix` (a pre-finding-39 snapshot nothing imported) is removed.
- **T02 CI**: run 46621632819 at `279578c` success on main.
- **T03 whole-suite verdict**: `nix flake check --no-eval-cache` RC=0
  (LOCAL, 10:05 CET, 55 checks).
- **T06 strict option types**: `ipv4Cidr` now refuses octets above 255,
  prefixes above 32 and leading zeros; every extension name is asserted
  to be 2 to 7 digits and the assertion lists the offending names. Four
  negative arms in `telephony-eval` (`ipv4Cidr-octet`, `-prefix`,
  `-leading-zero`, `extension-number`). Lesson recorded in the check's
  comment: an option type is checked only when the value is FORCED, and
  an unforced list hands `tryEval` a success whose elements still hold
  the throw, so the probe deep-forces the value.
- **T04 operator.js harness** (`tests/operator_js_harness.mjs`, wired as
  `checks.operator-js-harness`, 56 checks now): the real script runs in
  a vm context over a fake document, a scripted `fetch` and fake timers;
  four specs pin latest-request-wins (loser aborted, never renders), the
  banner whose Retry re-issues and disappears on success, the stale
  render kept dimmed with its callout, and the SMS tab's on-demand load
  plus the health pill's degraded state.
- **T05 finding 46**: all thirteen named cases already exist at method
  level in the 647-test suite; none missing, nothing added.
- **T07 BuildFlow full**: two runs after fmt, dprint and the counts were
  healed. Every step green except the known families (nix-checker's
  cross-suite port literals, `docs-gates --audit-all` on the archived
  corpus, `vulnix`); bandit's B324 left the error class (the test peers
  mark their SIP-digest MD5 `usedforsecurity=False`). The second run's
  `nix-build` step died on `Could not resolve host: cache.nixos.org`
  (DNS flap; the whole-suite flake check had already passed), and its
  `nix-flake-check` step replayed the renamed `whatsapp.did` finding from
  a 0 ms cache hit although the tree is clean of it.
- **T08 dprint**: the five living docs it flagged are formatted; 0
  remaining; no archived snapshot touched.
- **Docs**: CHANGELOG "Changed (2026-12-01)" entries; a `IPv4 CIDR` row
  in DOMAIN_LANGUAGE; AGENTS green-shape paragraph re-derived with the
  cache-replay clause; plan section 7 annotates every task's verdict.

## b) IN PROGRESS

- ~~CI for the pushed tip `7ff4f44` (the harness wiring and the second
  BuildFlow notes): run not yet visible when this was written.~~ → done
  2026-12-01: run 46666662170 success (every job green; Browser E2E is
  on demand by design).

## c) NOT DONE, NEXT (ordered)

1. **T09 `nix-ssh-config` pin** (locked `8c083ed1e8`, 2026-09-22; HEAD
   `56436e3f8b`): a lock move that must not race a running pipeline and
   needs a hand-authored CHANGELOG line; the 90-day gate trips about
   2026-12-22.
   **→ done 2026-12-01 — relocked `8c083ed1` to `66d7941b`; comment-only
   upstream delta, the `telephony-ssh`, `telephony-eval` and
   `telephony-prod-boot` derivations are unchanged.**
2. **T10 to T15 the six structural splits** (one session each), T16
   `lib.mkMerge` for the webphone settings, T17 the rest of the option
   types.
   **→ T10 to T14 done 2026-12-02 (option interface plus four service
   splits); T15 is out of scope by the issue #9 ruling; T16/T17 open in
   TODO_LIST.**
3. **T19 / T25 the archived corpus**: 371 unharvested items, two thirds
   September snapshots, pre-dating the review rounds; it is a ratchet,
   not a new gap, and a multi-hour harvest.
   **→ done — T25 ratchet recorded (`audit_corpus: unarchived`,
   `audit_max: 119`); T19 is covered by the marker gates (130 archived
   files, 0 findings).**
4. **T18 CDR rows for calls cancelled while ringing** (live host).
   **→ open — live-host track, TODO row `CDR rows for calls CANCELLED
   while ringing`.**
5. T21 to T24, T26, T27 as listed in the plan.
   **→ T21 dropped as a second home (the round-2 review report plus
   CHANGELOG carry the record); T22/T24/T26/T27 open in TODO_LIST; T23
   done for DOMAIN_LANGUAGE (`e164` defined, IPv4 CIDR cite fixed).**

## d) WHAT WENT WRONG

- Three edit mistakes in a row on `tests/eval.nix` (a missing semicolon,
  a fixture that collided with the TLS-mode host's `domain` and
  `eventSocketPassword`, and a `tryEval` probe that trusted an unforced
  value); each cost one eval-gate cycle and the last one cost about four.
- A `python3` replace silently skipped three doc edits on a rewrapped
  anchor; I only noticed because the grep for leftovers still printed
  the old name.
- The operator RC=1 under load (T20) cannot be root-caused: the red
  run's log was never retained, only the green reruns. The TODO row now
  says to save `nix log <drv>` before any rerun and names the one
  timing-sensitive spot found (the pagination pad rides on the earlier
  real calls because loopback originates write no CDR rows).
- The machine's clock jumped from about 10:30 to 14:25 mid-session; the
  first BuildFlow run started into a waking network.

## e) PROCESS REFLECTIONS

- Prove the probe before trusting the verdict: a `tryEval` that answers
  "accepted" for a value the type system refuses was the probe's bug,
  not the module's. Forcing the value inside the probe is the fix, and
  it is now a comment at the probe.
- The sibling's half-landed rename was a two-line fix once the directive
  said execute; the hour spent asking was the more expensive choice.
- A step that runs in 0 ms and reports a finding the tree no longer
  contains is a cache replay; grep the tree before believing it.

## f) BLOCKED / OWNER

- Webhook signature fail-closed default now or after the key is set in
  pbx-artmann (unchanged).
- The thirteen owner-blocked rows of the plan's section 6 (unchanged).
