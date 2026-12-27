# AGENTS.md

Enduring context for AI sessions working in this repo.

## What this is

A NixOS telephony stack flake: FreeSWITCH PBX (via upstream
`services.freeswitch`) with a generated XML config, the webphone v2
service (a single Go binary from the `github:LarsArtmann/webphone` input,
wired through that repo's own `services.webphone` NixOS module) behind an
nginx TLS vhost (`wss://<host>/sip` -> TLS to sofia's `wss` transport on
loopback 7443), coturn for NAT, an ITSP gateway option, and optional
passkey (WebAuthn) login for the webphone
(`services.telephony.webphone.passkey.*` — defaults derived from the
vhost domain + the extensions' `passwordFile` options, fail-closed eval
assertions, VM-proven wiring in `tests/webphone.nix`; operator recipe in
the runbook's "Passkey surfaces"). The Gemini voice agent
(`services.telephony.agent`, `modules/telephony/agent.nix`) answers
designated DIDs and drives the call over the event socket: system prompt and
API key as runtime files (a PLACEHOLDER fails closed), per-DID language
selection, health watchdog, VM-proven (`tests/agent.nix`, check
`telephony-agent`). **No FusionPBX/FreePBX** — not Nix-packageable sanely; we
generate FreeSWITCH XML from Nix instead. The example host also enables a
hardened keys-only sshd from the `nix-ssh-config` flake input
(`services.ssh-server`, tracked `sshKeys`).

The webphone UI lives in its own repo (v2 Go service since 2026-09-18):
the input's package defaults `services.telephony.webphone.package` AND
its `nixosModules.default` is imported by the `nixosModules.telephony`
wrapper — consumers importing the raw `modules/telephony` set must
import BOTH themselves; every VM suite imports the wrapper via
`tests/common.nix`. The UI's DOM/bundle contract (what
`tests/webphone.nix`, `tests/configjs_check.py` and
`tests/browser-e2e.py` assert) is documented in that repo's AGENTS.md;
changing markup or bundle flags requires re-running those suites here.

The operator surfaces are Go code in the two apps above since 2026-12-19:
the pbx-lens serves the PBX health cards (`pbx-lens.health.enable`), the
dialplan simulator (`pbx-lens.simulate.enable`, default on) and the
recordings browser, and the webphone answers `/phone-api` itself
(`webphone.phoneApi.enable`: voicemail, history, reading FreeSWITCH's
state through the stack's read-only mirror). The two Python apps that
served them — `telephony-operator` (window, API, dialplan simulator) and
`telephony-recordings-view`, with `modules/telephony/oidc_session.py`,
the nginx basic-auth htpasswd and the `/operator/` and `/recordings/`
vhost routes — are deleted; `packages/` holds no Python app. Both Go
apps authenticate to the event socket with ONE rendered file
(`/var/lib/telephony/esl-password`, oneshot `telephony-esl-auth`: the
webphone process reads it, the lens receives it as a credential).
`tests/webphone-phone-api.nix` proves the phone API, `tests/lens.nix` the
three lens surfaces, and the hermetic `dialplan-sim` check rides the
lens input's `simulate` verb.

The call-history index (pbx-lens, extracted 2026-10-11) rides the same
pattern: a flake input's Go binary plus THIS repo's module
(`modules/telephony/lens.nix`, `services.telephony.pbx-lens.*` — service,
credentials, poll cadence, backup staging, retention purge). Unlike the
webphone it ships NO NixOS module of its own; the wrapper only defaults the
package. Read-only over the stack's sources (CDR CSV, webhook JSONL,
transcripts); the index DB is disposable and re-derivable, so the module
registers only `state.*` paths and staged snapshots for the backup tool.
The package is honestly `licenses.unfree` (proprietary repo) and stays
consumable only because UPSTREAM re-instantiates its locked nixpkgs with
`allowUnfree` for its own package output (A/B-proven 2026-10-28: without
that instance, THIS flake's eval of `inputs.pbx-lens.packages.*.default`
refuses on the unfree license) — an unfree-license eval error at a future
pin is an upstream bug, not a gap here. The lens input FLOATS with the
lock, and its sandboxed package tests (checkPhase) are part of any
consumer build that instantiates the package — after moving the lens pin,
build the package before shipping (a failing upstream lens package test
breaks the consumer build while every eval gate stays green).
Utilization is AUDITED (`docs/research/2026-11-14_pbx-lens-deep-dive.html`,
first audit; index `docs/research/README.md`): the deploy surface (identity
lanes, backup staging, retention, sandboxing) is superb; the open lanes
(hosts-side source-access wiring, no `/api/ops` freshness arm, no `refresh`
backfill recipe) live in `FEATURES.md` / `TODO_LIST.md`. Refresh on the
access-render landing or the next lens tag.

Public repository: https://github.com/LarsArtmann/nix-international-telephony
(the local directory name predates it and keeps the historical `internatial`
typo — do not "fix" the directory, the GitHub name is the correct one).

Two example hosts: `hosts/pbx` is the throwaway demo VM (QEMU-shaped,
store-plaintext demo secrets by design); `hosts/pbx-prod`
(`nixosConfigurations.pbx-prod`) is the production template (`*File`
secrets only, ACME TLS, CDR, CHANGEME markers; toplevel eval forced by
`nix flake check`, `checks.telephony-prod-boot` boot-proves the shape
with stubbed secrets). Deployment runbook: `docs/deploy.md` — real
deployments point at `.#pbx-prod`, never `.#pbx`. sops-nix stays a
docs-only recipe (owner decision: no flake input).

Operator procedures for a deployed host (fs_cli cheat-sheet, cert
rotation, gateway REG-state debugging) live in `docs/ops-runbook.md`.
Provider evaluations (SIP-trunk/DID/CPaaS) live in `docs/providers/` —
re-verify before purchasing; prices and KYC rules drift. Security
hardening guide: `docs/security.md`.

## Commands

```console
nix flake check            # eval + build + lint + NixOS VM test (the CI gate)
nix fmt                    # treefmt: nixfmt (nix) + statix + deadnix
nix build .#webphone       # webphone v2 Go binary (from the webphone input)
nix build .#freeswitch-sounds
nix run .#vm               # ephemeral demo VM (root autologin)
nix build -L .#telephony-demo-wallclock   # extra-arg suites are PACKAGES, not checks (also the browser E2E: .#legacyPackages.x86_64-linux.telephony-browser); the pbx VM suite is the check named `telephony` (tests/pbx.nix)
nix run .#initrd-audit -- --platform cloud <initrd-or-toplevel>  # driver gate
gh run view <id> --json headSha,status,conclusion,event,jobs && gh run list -b main --limit 3  # airtight CI verdict (event + job list; a cancel is not a verdict)
python3 scripts/markers_check.py          # per-item marker gate over archived snapshots + git-history verdict-count monotonicity arm + the stub-provenance arm (every Stub*/_Fake* test peer and tests/*_stub.py needs a `Capture:` docstring line, 2026-12-03) (--self-test covers all); ALSO wired as checks.markers-check
python3 scripts/lock_guard.py             # tracked-input lock-move attribution gate (flake.lock webphone + pbx-lens revs must appear in CHANGELOG.md; --self-test seven arms, incl. per-input independence); ALSO wired as checks.lock-guard — a webphone/pbx-lens relock without a CHANGELOG rev mention fails CI
python3 scripts/live_reports.py docs/status  # live-report cadence tripwire: more than 15 unarchived reports fails (deterministic; `--max-age-days N --today YYYY-MM-DD` adds the age arm for a manual run); ALSO wired as checks.docs-cadence — the one docs-health gate no native check covered before 2026-12-11
python3 -m unittest discover -s tests -t .  # the whole suite: 589 stdlib tests (scripts/doc_counts.py re-derives the number, checks.doc-counts fails on drift). Discovery is the SAME walk doc_counts.py counts, so the documented command can never run fewer suites than the gate counts — the explicit module list it replaced skipped 5 modules. Covers the messaging bridge (SMS/MMS + WhatsApp), the Telnyx reconciler, the Gemini voice agent and its socket/HTTP E2E, the marker/rendering/doc gates, the ringhook shim (incl. the wire-contract lock) and the captured-ESL fixtures
PW=$(cat <trunk-password-file>) TELNYX_TRUNK_USER=<user> python3 tests/vantage_probe.py --did <e164-did>  # trunk vantage probe from this IP (exit 0 SUCCESS / 2 BLOCKED_403 / 3 UNEXPECTED / 4 AUTH_LOOP; run from several machines to map the source-tuple discrimination — SUPERSEDED 2026-11-18: the 403 class is the (IP, source-port) tuple, NOT IP screening; pbx-artmann docs/evidence/2026-11-18-trunk-source-port; the fix is services.telephony.trunkProfilePort, machine-proven by tests/noreg-gateway-split.nix)
TELNYX_API_KEY=$(cat <key>) TELNYX_WEBHOOK_TOKEN=$(cat <token>) python3 tests/whatsapp_probe.py --from <wa-did> --to <mobile> --bridge https://<host>  # WhatsApp round-trip smoke probe (exit 0 ROUND_TRIP / 2 SEND_FAILED / 3 NO_ECHO / 4 UNREACHABLE; replies on the phone close the loop)
```

No Makefile, no justfile — everything through flake.nix. First command of
any session here: `git status` + `ps aux | grep -E "nix|statix"` — the
auto-commit daemon and sibling agent sessions share this tree; detect
lanes before editing.

BuildFlow's local default is `build_mode: fast` (.buildflow.yml); a full
pipeline must be explicit: `buildflow --build-mode full --max-time 60m`
(1h is the flag maximum — no config key, and `BUILDFLOW_MAX_TIME` is NOT
honored; flag only). Without the cap the 5-minute hard-kill lands
mid-`nix-build`, which realizes all VM-test checks (20-60 min after any
source change). Fast gates before slow: `nix fmt` + cheap checks
(treefmt/statix/deadnix/`telephony-eval`) precede any VM-realizing run.
Full mode SKIPS markdown-lint, gitleaks, codespell (pytest-test RUNS) —
the pre-commit battery is their home. `buildflow doctor` findings are
PATH-dependent: missing-tool advisories fire or clear depending on the
calling shell's PATH, so run doctor inside `nix develop` (where the
pinned lint binaries live) before trusting either polarity of a
missing-tool finding.

Pre-commit hooks (nixfmt, gitleaks, changelog-headings, scrub-check,
lock-move-guard at commit-msg) are wired through git-hooks.nix: `nix
develop` installs them into `.git/hooks/pre-commit` and
`.git/hooks/commit-msg` and regenerates `.pre-commit-config.yaml` as
a store symlink (gitignored — never commit it). Run without a shell:
`nix develop -c pre-commit run --all-files`.

CI: GitHub Actions (`.github/workflows/ci.yml`) runs the same
`nix flake check` on `ubuntu-latest` (a udev rule opens `/dev/kvm` for the
NixOS VM test). Releases: update CHANGELOG.md, tag `vX.Y.Z`, then
`gh release create vX.Y.Z`.

## Catalog export (EventCatalog)

`scripts/export-catalog.py` renders THIS repo's share of the architecture
catalog that `eventcatalog-hub` federates (catalog.home.lan): a `telephony`
domain fragment, its services, call events with JSON Schemas, the routing
flows (including the deliberately-documented unrecorded-loss edge) and one
proposed ADR for the routing layering. The rendered tree IS the inventory —
do not enumerate it here.

```bash
python3 scripts/export-catalog.py --selftest         # golden test, no repo needed (checks.catalog-export)
python3 scripts/export-catalog.py -o /tmp/ec         # render the tree
python3 scripts/export-catalog.py -o /tmp/ec --check # exit 1 if stale
```

Rules that are easy to break and expensive to debug:

- **Never hand-write catalog content into the hub.** Its content dirs are
  generated and wiped by `build.sh`; a source repo's exporter is the only
  durable path.
- **The hub lints each source IN ISOLATION** (`owner-required`,
  `summary-required`, `refs/file-exists`, `structure/duplicate-resource-ids`
  are errors; `refs/resource-exists` is a warn): every resource carries an
  owner and a summary, every `schemaPath` file is emitted, and every ref
  points at a resource this tree also emits.
- **`version` is 1.0.0 by contract** (lockstep with the hub's
  `render-inventory.py`); `services/pbx` reuses the platform inventory's id,
  so the authored body wins while its deployment badge unions through.
- **Shared ids mean agreed identity**: the `telephony` domain's summary must
  match pbx-lens's text.
- The hub consumes the tree only after the exporter is PUSHED (its CI clones
  the Forgejo mirror); a local commit is invisible to it.

## Stack conventions (mirrors SystemNix)

- **flake-parts** (`mkFlake { inherit inputs; }`): `flake = { nixosModules,
  nixosConfigurations }` at the top; `packages`/`checks`/`devShells`/`treefmt`
  in `perSystem` — since 2026-12-02 those bodies live in `flake/{nixos,pkgs,checks,devshell}.nix`,
  each a plain function of exactly the args it needs, spliced by flake.nix
  (drvPath-proven 2026-12-02: 120 SAME / only the `${self}`-embedding checks moved).
  Use `self'` inside perSystem, `self` only outside.
- **treefmt-nix** flakeModule provides `formatter` + `checks.format`.
- **statix + deadnix** as treefmt programs (since 2026-10-07 — the
  standalone `checks.statix`/`checks.deadnix` are gone; treefmt's
  `checks.format` runs them): `repeated_keys` stays disabled because
  `services` is deliberately split across mkIf blocks. `statix.toml`
  returned 2026-10-12 as a single `disabled = ["repeated_keys"]` line:
  direct `statix check` (and buildflow's statix step) default `--config .`
  and read it from cwd — without it they ignore treefmt's disabled-lints
  and exit 1 on ~20 mkIf-split findings; only `disabled` is load-bearing
  (ignore/nix_version proven inert before the retirement).
- **Lock dedup via follows (2026-11-15):** every sibling input follows OUR
  `flake-parts` / `treefmt-nix` pins (`inputs.<sibling>.inputs.flake-parts.follows = "flake-parts"`, same for treefmt-nix; `pbx-lens`'s `git-hooks` follows `git-hooks-nix`, and its `go-nix-helpers` nesting carries the two-level follows). When adding a sibling input, wire its flake-parts/treefmt-nix follows in the same commit or the lock regrows private copies (it once held 5x flake-parts / 4x treefmt-nix; one `nix flake update` now moves a single node per family). Note: ANY nix command that evaluates the flake auto-relocks when input declarations change — `nix fmt` alone rewrote the lock after the follows edit, no explicit `nix flake lock` needed. `docs-gates` (webphone's transitive dep) stays rev-pinned upstream BY DESIGN (`flake = false` + rev URL: its flake pulls a private ssh erraudit input, and the pin keeps webphone's docs-rule battery deterministic) — `lock-doctor` reporting it "pinned (no branch comparison)" is the correct state, not a gap; a deliberate bump is a webphone-repo decision.
- After adding files, `git add` them: with a git repo, the flake source is the
  git tree — untracked files are invisible to `nix build/check` (this bit us:
  a stale cached source copy made statix.toml appear missing).

## Git-tree flake visibility

- **Untracked files are INVISIBLE to flake evals** (`git add -N` suffices);
  **dirty TRACKED content is visible immediately** — no commit needed for
  content, only for new files.
- A clean-tree `path 'X.drv' is not valid` is the EVAL CACHE serving a GC'd
  derivation, not a source problem: rerun `--no-eval-cache` before suspecting
  the tree. Any suite verdict that predates a lock move needs that rerun
  before it counts (CI's cold-store parallel-eval race: serial pre-force).
- **Per-check drvPath equality is the strongest refactor proof**; only
  derivations embedding `${self}` (format, doc-counts, docs-drift,
  markers-test, rendering-audit, pre-commit) move on a tree edit.
- **mkForce/priority:** at each option node the LOWEST-priority group wins and
  higher defs are discarded (`mkVMOverride` 10 beats `mkForce` 50); attrsOf
  `mkForce {}` erases sibling leaves; list options CONCAT same-priority defs;
  a `mkForce` with no competing definition is decorative.
- Evidence, probes and the full precedence inventory:
  `docs/lessons/nix-flake-visibility.md` and
  `docs/research/2026-11-08_mkforce-audit.md`.

## Hard-won knowledge

Long-form lessons live in `docs/lessons/` — **freeswitch.md** (XML
escaping, dialplan anti-action, DTMF, mod_voicemail, sofia bind race),
**vm-testing.md** (clock jumps, initrd gaps, TCG, interactive driver,
eval-check patterns), **webrtc-browser.md** (SIP.js bundling, the
four-reason browser postmortem, Selenium traps), **oidc-peers.md** (a
test peer must be no more permissive than the wire; the 42-day
groups-scope lockout), **nix-flake-visibility.md** (eval-cache traps,
drvPath A/B proofs, mkForce precedence), **inline-traps.md** (the full trap
set this digest is cut from — Nix builds/caches, Python service splits, gate
mechanics, fax feed, webphone consumer contracts), **operating.md** (systemd
hardening, SSH, ACME CAA, history surgery). Read the relevant one before
touching that area. The sharpest traps, inline:

- FreeSWITCH XML from Nix: `''$''${var}` for a literal `$${var}`,
  `''${var}` for a literal `${var}`; `nix eval` prints `\$` — do not "fix"
  doubled dollars.
- Dialplan `anti-action` fires on CONDITION failure, never on bridge
  failure: fallbacks are plain `<action>`s after `bridge` with
  `continue_on_fail=true`.
- sofia binds `$${local_ip_v4}` and silently falls back to 127.0.0.1
  without a default route; VM tests derive listener IPs from `ss -ltn`.
- `PasswordAuthentication no` is NOT keys-only on NixOS (PAM answers
  keyboard-interactive); the ssh module closes that door explicitly.
- WebRTC via nginx needs an exact-match `location = /sip`, TLS to sofia's
  wss binding (a Via/transport mismatch is dropped SILENTLY) and runtime
  `${}` in the directory dial-string.
- LOOPBACK channels never reach mod_cdr_csv; CDR suites must drive real
  sofia legs (`tests/cdr-visibility.nix` is the green shape).
- The WhatsApp thread contract is cross-repo: `whatsapp+<digits>` on both
  sides, or one conversation splits into two webphone threads.
- Dynamic SIP directory: ANY bridge failure answers `<not-found/>` and sofia
  falls back to `staticFallbackExtensions` — keep that set populated.
- The auto-commit daemon commits within MINUTES and bypasses every hook:
  scrub personal data first, and treat "unpushed" as a race, not a license.
- Verdict probes: `cmd > log 2>&1; RC=$?`, never `cmd | tail` (that reports
  TAIL's status and has produced false greens).
- Edit mechanics: match structurally (row prefixes, ID grammar), never
  re-type full-line anchors; `git mv` needs a tracked file (`git add` first).
- Test peers come from CAPTURES, never from what the code expects; a peer
  must be no more permissive than the wire (`Capture:` line required).
- `unittest`'s `loadTestsFromName` answers an unloadable module with ONE
  `_FailedTest` case — check the class name, never the count.
- The webphone input TRACKS upstream main: relock via the runbook ladder
  (`scripts/relock-ladder.sh`) with a hand-authored commit naming the revs.
- The webphone identity layer: ANY passwordless mode switches passkey mode
  on, which then refuses the boot without `rp_id`/`rp_origins`.
- A Pocket ID client must request the `groups` scope: a required group with
  a scope list that omits it bounces every login with `sso_error=group`
  (operator + recordings were dead 42 days this way).
- BuildFlow's accepted finding families, the Python-lane step names, the
  findings-gate triage and the webphone consumer contracts live in
  `docs/lessons/inline-traps.md` — read the relevant section before calling a
  red a regression or touching a webphone DOM contract.

## Process rules

**Gates and verdicts:**

- Gate FIRST after any nix/python edit (format + eval immediately —
  the daemon commits within minutes; batching gates after other
  verifications is how two of the 2026-10-26 commit races happened).
  Three shapes of that gate (2026-12-07, all three broken in one
  session): a multiedit into a Python file gets a `py_compile` before
  anything else runs (a junk line rode one daemon commit); a test
  change moves its `671`-style count literal in `AGENTS.md` and its
  CHANGELOG entry in the SAME edit batch (`checks.doc-counts` is red
  for as long as the literal lags the tests); and `uptime` before any
  gate that realizes VM suites (load 77 to 276 turned a one-hour gate
  into 4h17m and burned three suites on the 45-minute
  `CHECK_VM_TIMEOUT`).
- Exit codes are a MUST, not a style: run verdict probes as
  `cmd > /tmp/x.log 2>&1; RC=$?` and read the log after;
  `PIPESTATUS[0]` only when a pipe is truly unavoidable. `cmd | tail`
  and `cmd | tail; echo $?` report TAIL's status and produced false
  greens twice (2026-10-07 battery; 2026-11-14 markers+drift verdicts,
  caught only by the final flake check — never again).
- Same-window changelog bookkeeping: the CHANGELOG entry is drafted
  BEFORE the verification that proves it, and lands in the same
  commit — a verdict written after the fact is the `5f331e6`
  overclaim class.
- A clock time or a count in a durable text comes from the command that
  wrote the line, never from memory: `date` in the same command that
  appends a time to a report (2026-12-26: a correction dated 21:55 CET
  was written at 01:45 CET, and the repair cost a second CI hour), and
  a number in a commit message cites the log it was counted from (the
  same day, in the deploy repo: a message claims "two pushes in a row"
  where the kept tails prove one).
- Write verdicts into durable docs only after they exist (the
  2026-10-07 stash ritual held only because the commit was delayed).
- Read-only probe discipline: CI logs are for TRIAGE, local
  reproduction is for VERDICTS — prefer reproducing the failing
  artifact locally whenever it is reproducible. A red VM run's log is
  saved (`nix log <drv>`) BEFORE any rerun: a 2026-11-29 red under load
  had no failing assertion, and only the green reruns were kept, so its
  cause was lost.
- Archive snapshots through `scripts/archive_snapshot.py` (annotate →
  content gate → row gate → `git mv` → post-move gates, in one
  command), never by hand-ordering the gates: the 2026-12-02 revert
  and the 2026-12-11 hand run both re-derived the order from memory.
  `git add` the annotated file BEFORE the script: its `git mv` stages
  the index blob, so an unstaged annotation stays out of the commit
  (2026-12-18; the status line `RM` is the tell). A `| Plan task |`
  header is not a header to the marker gate (its first-cell list is
  fixed: `#`, `ID`, `Task`, ...); name the first cell `Task`.
- A NEW gate must be proven RED once — a crafted corpus or an
  `--expect-fail` fixture, recorded in the check comment. A gate whose
  failing polarity was never exercised is a build that never reached
  its assertion (`checks.docs-cadence` shipped green-only on
  2026-12-11; the script self-test is the only red proof so far).

**Lanes and probes:**

- Lane-probe before editing, and GREP for twins before minting a row or a
  fix: agent-reported routes are verified against the tree first (the
  vulture-whitelist near-miss: the file existed, the route was false), and
  the grep scope widens before absence is concluded (the dialplan_sim
  near-miss: modules/tests only, `packages/` missed).
- Proof tiers: session-proof < suite-green < airtight origin verdict
  (`gh run view` with step timestamps; a cancel is not a verdict) —
  claims in durable docs must name the tier they ride.
- Read CI after EVERY push, not only the ones judged important: the
  2026-12-02 infra-red run (`46841048626`, runner lost communication)
  sat unread for over an hour and surfaced through `gh run list`, not
  through the session that pushed it.

**Fleet and store hygiene:**

- Subagent concurrency: start ≤3 concurrent, stagger resumes, never
  re-burst into a draining fleet (six-at-once killed four on
  rate limits, 2026-11-07 round 11).
- Verification-neutral commit messages: heuristic daemon messages
  never carry verdicts or relock markers — every lock move and every
  CI-verdict claim rides a HAND-AUTHORED commit (lock-move-guard
  enforces the relock marker at commit-msg for CLI commits).
- `gh` default-repo context can drift mid-session (a sibling
  session's side effect was the 2026-10-01 suspect): pass `--repo`
  habitually, or `gh repo set-default` once per session when
  verdicts matter.
- Workflow-filter verdict rule: a run listing "success" for a
  commit can still be a phantom — check the run's EVENT and JOB LIST
  (the 2026-11-06 Dependabot-only phantom green; event `dynamic`,
  zero CI jobs).
- Treefmt race caution: `nix fmt` and a parallel nix build can
  interleave; run fmt BEFORE build gates, never concurrently.
- Status mtime scan: when hunting stale claims, `ls -dt` the
  snapshot dirs and READ the newest report before re-deriving facts
  from code (the as-found accuracy gap in round 11 came from
  three-week-old claims).
- `checks.lock-guard` FAIL shape: the gate's error names the input,
  both revs and the fix path — when it fails, the CHANGELOG is
  missing an attribution for a CURRENT locked rev; heal by appending
  to the existing entry, never by rewriting sections.
- Fresh-boot calibration: a suite green on a warm local store and
  red on a cold CI store is a STORE-STATE delta, not a code delta —
  reach for `--no-eval-cache` and the pre-force pattern before
  touching the check (the 2026-11-07 lens-eval race).
- The common `.git/hooks` shims (`pre-commit`, `commit-msg`) are `prek`
  shims that pin their runner's store path. A linked worktree on a
  branch that predates `prek` has none on `PATH`, and once a store GC
  removes the pinned path every hand commit fails with `exec: prek: not
  found` (2026-12-25). Commit with a store runner on `PATH`
  (`PATH=/nix/store/<hash>-prek-0.6.N/bin:$PATH git commit ...`) and
  read that the battery lists its hooks; `nix develop -c git commit`
  does not help on such a branch.

## Conventions

- **One home per fact**: README sells, FEATURES inventories status,
  TODO_LIST holds open work, CHANGELOG logs history, DOMAIN_LANGUAGE
  defines vocabulary, this file keeps session-durable knowledge with
  long-form lessons in docs/lessons/. When a fact moves, delete it from its
  old home in the same commit — never maintain two copies. Done work is
  deleted from TODO_LIST, never struck through; `checks.docs-drift`
  (`tests/drift_alarm.py`) fails when a TODO row duplicates a
  FULLY_FUNCTIONAL FEATURES row, cites a `docs/status`/`docs/planning`
  snapshot as evidence, or cites a repo-relative path missing from the tree.
- Snapshots under `docs/` are point-in-time: annotate, never rewrite. Once
  every item carries an inline marker (`~~…~~ done at`, `Won't implement`,
  a `→ routed` arrow; `<del>` in the HTML-era files), `git mv` the file to
  `docs/status/archived/` (or `docs/planning/archived/`) in the SAME session
  that passed THREE gates on it: `docs-gates rows --strict` and `rows --bare`
  (tables) AND `scripts/markers_check.py` over the file (prose items — the
  row gates never see them; archiving on the row gates alone re-dirtied two
  2026-12-02 snapshots on 2026-12-11 and had to be reverted). Verdicts scope to the
  open-work sections (§b/§c/§f/§g; planning `## Step 2` M-tables); §a/§d/§e
  stay bare. An unstruck row carrying a routed verdict beats the
  row-uniformity heuristic; a stale marker gets a `→ corrected` append,
  never a rewrite. A table in a scoped section needs a header the marker
  gate reads as one (first cell `#`, `ID`, `Item`, `What`, `Task`, `Nr`,
  `Aspect`, `Area`, `Layer`, `Name`, `Phase`, `Step`, `Cat`); any other
  first cell is an unmarked item (2026-12-27: the train report's `Task
  group` header was its sixty-first finding and became `Task`). Bare for
  §a/§d/§e is prose only: `rows --strict` flags a wholly unstruck §a
  table, whose rows strike as done (`session-proofed by the producing
  session; hashes in-row`, the 2026-10-28 report).
- The marker gates (`scripts/markers_check.py` + `checks.markers-check`)
  sweep content and run two git-history monotonicity arms (file-level, and
  per-item post-archive): a verdict count that drops and is never repaired
  back to its peak is a finding, and the remedy is restore-by-append.
  `scripts/rendering_audit.py` nets fence/strike/emphasis damage the marker
  gates cannot see (keep strike content fence-immune). Incident history,
  CommonMark mechanics and the append grammar:
  `docs/lessons/markdown-normalization.md`.
- Cite stable names (option names, package/file names), not `file:line` —
  line numbers rot on every edit.
- Markdown tables: dprint's markdown plugin reformats a table to the HEADER's
  column count and SILENTLY DROPS overflow cells, so a row appended without
  its leading newline (or carrying extra cells) loses text at the next
  `dprint fmt`. Insert rows as whole lines, then format the touched living
  docs and RE-READ the section (the 2026-12-11 docs pass lost three TODO
  rows this way). Never run `dprint fmt` over `docs/status/` snapshots — it
  re-wraps verdict markers. `checks.docs-drift` now fails both damage
  shapes in `TODO_LIST.md`/`FEATURES.md` (an orphaned row split off by a
  blank line, and a row whose cell count differs from its header), so the
  class is a gate error rather than a silent loss.
- Test peers are written from CAPTURES, never from what the code expects
  the peer to send (issue #5: three features shipped dead behind green
  stubs). The FreeSWITCH event-socket wire lives in
  `tests/fixtures/esl-auth-exchange.json` and
  `tests/fixtures/esl-uuid-record-exchange.json` (FreeSWITCH 1.11.1, dev-box
  loopback, 2026-12-03); `tests/esl_capture.py` replays it and REFUSES a
  command the capture never held (`KeyError`), so extend the capture
  before extending a stub. Captured shapes the old stubs got wrong: the
  auth verdict rides the `Reply-Text` HEADER of an empty-bodied
  command/reply; `api ...` answers arrive as `Content-Type:
  api/response` frames whose BODY carries the verdict (never a
  `Reply-Text`), Content-Length COUNTS a trailing LF and a blank line
  follows; `events plain all` answers `+OK event listener enabled
  plain`; `api uuid_record <uuid> start <path>` answers `+OK Success`
  and needs a channel WITH media (a loopback leg answers `-ERR Cannot
  record session!`); non-API verbs (`auth`, `events`, `sendmsg`) go
  bare, every API command (`uuid_record`, `originate`, `uuid_kill`)
  needs the `api` prefix or the socket says `-ERR command not found`.
  Every `Stub*`/`_Fake*` peer class and `tests/*_stub.py` module
  carries a `Capture:` docstring line naming its source (a fixture, or
  an honest "no wire capture" plus the document it was transcribed
  from); `scripts/markers_check.py`'s stub-provenance arm fails the
  flake check without it. HTTP peers for keyed cloud APIs (Telnyx,
  Gemini) have no wire capture — provenance there is documentation,
  and a real capture is an owner lane.
- Synthetic DIDs in tests/fixtures come from the reserved fictional
  ranges (+1-555-01xx, e.g. `+15550001111`; +44-1632-960xxx for UK
  shapes) — NEVER a real DID (the pattern-flagged-literal class; see
  scrub-patterns).
- Options: every `mkOption` has `type` + `description`; secret options come
  in plain/`*File` pairs with exactly-one-of assertions.
- Python daemon policy (ruling 2026-12-02, issue #9): no NEW Python
  daemons; existing ones may be split for navigability, but a file that
  needs a rewrite is ported to Go at that moment instead of rewritten in
  Python; the telephony-operator and telephony-recordings-view apps were
  the first such port (2026-12-19, into pbx-lens and webphone) (out of
  scope either way: `scripts/telnyx_reconcile.py`, the
  engine).
- Generated XML lives in `modules/freeswitch.nix` (pure function, no module
  system); `modules/telephony/` owns options and service wiring
  (`options.nix`, an import list over `options/`: one file per option
  group plus `types.nix`; `pbx.nix` FreeSWITCH + secrets splice,
  `agent.nix` Gemini voice agent, `lens.nix` pbx-lens index module,
  `messaging.nix` Telnyx messaging bridge, `ring.nix` ring-while-closed
  hook shim (dialplan ring facts -> webphone /hooks/ring),
  `monitoring.nix` health checks,
  `resilience.nix` backups + failure alerts, `security.nix` fail2ban jails,
  `fax-feed.nix` fax-to-webphone feed, `ops.nix` opsTools + nixpkgs
  registry pin, `web.nix` nginx + webphone service wiring + config.js,
  `edge.nix` coturn - firewall, `shared.nix`
  derived values as a plain function — sibling bindings inside its returned
  attrset are NOT in scope for each other; define cross-referencing values
  in the `let`. shared.nix owns the placeholder-token contract
  (`fsPlaceholder`) and the exactly-one-of secret predicate
  (`exactlyOneSecret`): every @TELEPHONY_*@ token and every plain/*File
  assertion derives from there; tests/eval.nix's literal needles are the
  INDEPENDENT verifier — do not "DRY" them onto the registry).
- `flake.lib.telephony.mkFreeSwitchConfig` exposes the pure XML
  generator without a nixosSystem; `checks.dialplan-sim` rides it to
  dry-run routing semantics in build-seconds (adding a routing lane =
  one fixture-aware row there, not a VM suite). VM suites ride the
  `plainSuites` table in `flake/checks.nix` (one row: tester + file; the
  tester choice per row is load-bearing) — extra-arg suites stay explicit,
  and `apps.check-vm` runs the table (all, or a name subset).
- Domain vocabulary lives in `docs/DOMAIN_LANGUAGE.md`; feature status in
  `FEATURES.md`; next work in `TODO_LIST.md`.
- Tests assert real behaviour (`fs_cli` queries, an `originate loopback/9196`
  call through the dialplan, nginx/coturn ports), not just unit states.
  KVM-less TCG variants need `pkgs.testers.runNixOSTest` + `requiredFeatures`
  (legacy `nixosTest` rejects the argument); template scripts with
  `pkgs.replaceVars` (`substituteAll` is gone). The browser E2E lives in
  `legacyPackages.telephony-browser`, deliberately outside `checks`.
