# Full code review round 2 closed: gate 5 green, closing pass landed, main's CI red is a sibling's in-flight WhatsApp rename

> **Live remainder:** open items live in TODO_LIST.md (Blocked (owner),
> High/Medium Impact and the Low Impact rows) and ROADMAP.md (Operator-API
> Go port, OIDC lockout resilience); this snapshot is closed history.

_A point-in-time snapshot. Open items live in TODO_LIST.md; once every
open item below carries a resolution marker this file moves to
`docs/status/archived/`._

## Verdict in one paragraph

The round-2 review is closed on the review's own lane. Every landed batch
is airtight (CI run 46234619818 at `32b5d28`, pushed by the daemon with
batches M, O and P in one push). The closing pass landed on 2026-12-01:
one home for the loopback addresses and the event-socket environment
(round-1 finding 37), the last comment and header fixes (finding 42), the
named `ipv4Cidr` and `e164` types (half of finding 39), four test-hygiene
fixes, the mypy and bandit findings in the review's files, and the
browser E2E's styled-404 arm made deterministic. Gate 5 ran green at webphone
pin `cefba11fe664` on the quiet machine (LOCAL). Main's tip is RED in CI
(run 46566598717) for a reason outside this review: a sibling session is
mid-way through renaming `messaging.whatsapp.did` to `dids` and
`tests/eval.nix` still sets the old name; every other check in the same
run is green.

## a) Fully done (work state)

- **CI verdicts for batches M, O, P** (CI): run 46234619818 at `32b5d28`,
  all jobs green; run 46268713976 green at the next pushed commit.
- **Round-1 finding 37**: `shared.nix` owns `webphoneAddress`,
  `webphonePort`, `webphoneUpstream` and `eslEnv`; the four `*webphoneUrl`
  defaults, the scrape target, `textagent.agent.lensUrl` (from
  `pbx-lens.address`) and both agents' `ESL_*` read them (LOCAL:
  `telephony-eval` 42 PASS, agent and textagent VM suites green).
- **Round-1 finding 42, rest**: gateway header lists 18 fields, IVR menu
  comment names the `ivr` application.
- **Round-1 finding 39, first half**: `ipv4Cidr` and `e164` named once in
  `options.nix` (same regular expressions).
- **Round-1 finding 50**: the two `bug:` comments reworded; mypy over the
  whole tree is one warning (the sibling's `WHATSAPP_THREAD_FROMS`);
  bandit zero high (three `usedforsecurity=False`, the SIP digest's MD5
  documented); the trunk test port is one literal; AGENTS.md's green-shape
  paragraph re-derived from a real full run (51 of 53 steps green, 121
  findings, all info or warning).
- **Relock gate 5** (LOCAL, quiet machine, 2026-12-01 04:45 CET): green in
  455 s with every marker. The first run was red on the styled-404 arm:
  with scripts on, the island's boot probe redirects an anonymous browser
  to `/login` (webphone `d85d5af2`) and the panel is gone before a poll
  sees it; the arm's driver now runs script-free. The second run's theme
  arm timed out at load 172 (the runbook's load class).
- **Test hygiene**: ephemeral health port + `server_close` in the voice
  agent E2E; the empty-secret suite judges the listener table in Python;
  the cert-renewal suite asserts the redundant oneshot's `Result`; the
  `restrictExternalTo` eval fixture enables nftables (the warning no
  longer prints as noise).
- **Docs**: the HTML review report's four placeholders filled, scorecard
  recounted (48 closed, 2 open, 3 owner), a closing-pass section added;
  the previous status report's 17 closed items carry `→ done 2026-12-01`,
  docs-gates freshness FRESH; CHANGELOG entry "closing the round" with the
  gate-5 result appended to the lock record; runbook gate-5 clause names
  the 404-redirect class; AGENTS.md carries four new lessons and the
  extra-arg suite names.

## b) Partially done

- **BuildFlow full mode**: 51 of 53 steps green (2026-12-01 04:47 to
  05:03). The two red steps were `nix-build` (the `doc-counts` and
  `format` checks saw the tree before the counts were healed and
  `options.nix`/`messaging.nix` formatted; both re-ran green afterwards:
  `doc-counts`, `format`, `pre-commit`, `lock-guard`, `markers-check`,
  `docs-drift`, `catalog-export`, `dialplan-sim` all RC=0 on the final
  tree) and `vulnix` (tool exit 2, infrastructure). → open — one more
  full run once main is green again, so the verdict has no asterisk.
- **Round-1 finding 39**: the named types still accept octets above 255
  and prefixes above 32; runtime-file types, `scrapeJobs` submodule,
  `nullOr` over empty-string sentinels and the extension-number type are
  untouched (TODO row "Option types, second half"). → open
- **Round-1 finding 45** (structural splits of six files, about 9,000
  lines): ticketed, one session each with an equivalence proof; not
  started, by the owner's earlier ruling that these are dedicated
  sessions. → open

## c) Not started

- Re-verification of the 18 archived snapshots item by item (708 items).
  → open — TODO row "Pre-review status snapshots: re-verify, then close".
- A node-level harness for `operator.js` and the cause of the one
  `telephony-operator` RC=1 under load above 100. → open — two TODO rows
  added 2026-12-01.

## d) What went wrong in this session

- I started the first full BuildFlow run while `textagent.nix` was
  unformatted and the test counts stale: `checks.format` and
  `checks.doc-counts` went red on my own tree state, not on code.
- `nix-store -r <drv>` is not a prefetch: it BUILT the browser E2E inside
  the "prefetch" step and the follow-up `nix build` returned an empty
  cached success, which I briefly read as a missing log.
- Three browser E2E attempts were lost to the environment (host reboot
  with a load of 172 before it, DNS flaps that disable the substituter
  for the rest of a nix process, a store closure gone after the reboot).
  The retry that counts is the one after `getent hosts cache.nixos.org`
  answered.
- My first `eslEnv` edit dropped the three `ESL_*` lines from the text
  agent without adding the shared attrset; `tests/eval.nix` caught it
  (42 PASS became one FAIL before the fix). My first nftables fixture
  edit nested `networking` under `services.telephony`; the eval check
  caught that too.

## e) What to improve

- Format and heal the doc counts BEFORE every full BuildFlow run; the
  self-embedding checks snapshot the tree at eval time.
- Read a CI red's job log before treating it as "my tip is red": the
  2026-12-01 red is a sibling's in-flight rename, visible in one
  `--log-failed` read.
- Give every "prefetch" the real command: `nix build --dry-run` for the
  closure question, `nix-store -r` only when a build is wanted.

## f) Next (ranked)

1. Owner flip of the webhook signature default once the live host sets the key (TODO_LIST row "[OWNER-GATED] Make `messaging.webhookPublicKeyFile` required"). → owner
2. Lock ownership and the `nix flake update` sweeps (owner lane). → owner
3. Whether subagents may write safety-relevant code at all. → owner <!-- fresh:skip: owner question, not a task -->
4. Structural splits of the six large files, one session each with a byte-equivalence proof. → open
5. Option types, second half (strict CIDR, runtime-file, extension number, `scrapeJobs` submodule, `nullOr` sentinels). → open
6. Re-verify the 18 archived snapshots item by item (708 items). → open
7. `operator.js` node-level harness and the `telephony-operator` RC=1 under load above 100. → open
8. One more BuildFlow full run on a green main (TODO row "verdict 51 of 53 steps has no asterisk"). → open

## g) Questions for the owner

1. May the sibling's `whatsapp.did` to `dids` rename be finished by
   whoever reaches it first, or does that session own `tests/eval.nix`,
   `tests/messaging*.nix` and the bridge until its gates are green?
   Main is red in CI until then. → owner
2. Same three questions as the 2026-11-29 report (push authority, the
   signature default, lock attribution); the daemon now pushes on its
   own, so only the last two remain open. → owner
