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
designated DIDs and drives the call over the event socket — system prompt

- API key as runtime files, per-DID language selection, health watchdog,
  VM-proven (`tests/agent.nix`, check `telephony-agent`). **No
  FusionPBX/FreePBX** — not Nix-packageable sanely; we generate FreeSWITCH
  XML from Nix instead. The example host also enables a hardened keys-only
  sshd from the `nix-ssh-config` flake input (`services.ssh-server`,
  tracked `sshKeys`).

The webphone UI lives in its own repo (v2 Go service since 2026-09-18):
the input's package defaults `services.telephony.webphone.package` AND
its `nixosModules.default` is imported by the `nixosModules.telephony`
wrapper — consumers importing the raw `modules/telephony` set must
import BOTH themselves; every VM suite imports the wrapper via
`tests/common.nix`. The UI's DOM/bundle contract (what
`tests/webphone.nix`, `tests/configjs_check.py` and
`tests/browser-e2e.py` assert) is documented in that repo's AGENTS.md;
changing markup or bundle flags requires re-running those suites here.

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
consumer build that instantiates the package (the 2026-10-23 pbx-artmann
burn: an upstream go-cqrs-lite sweep landed a rev whose lens package
tests failed, breaking the consumer's build while every eval gate stayed
green) — after moving the lens pin, build the package before shipping.
Utilization audited 2026-11-14
(docs/research/2026-11-14_pbx-lens-deep-dive.html, first audit): 78/100
(high), 20/29 applicable rows fully leveraged, 0 anti-patterns; the
module's deploy surface (identity lanes, backup staging, retention,
sandboxing) is superb. Open: the source-access render stops at cdrFile —
webhookLog/transcriptsDir/recordingsDir are hand-wired HOSTS-side in the
live deployment repo (pbx-artmann hosts/pbx/default.nix, the "strike
each entry upstream-side when the sibling grows it" note); no
freshness/alert arm consumes /api/ops last_pass_age_seconds or /metrics
(monitoring.scrape.enable is enabled nowhere); the `refresh` backfill
verb (ContentHash-v2 re-ingest) has no option or runbook recipe.
Upstream removed htpasswd 2026-11-11 (native passkey/OIDC replaced it;
stale htpasswd mentions here healed the same day). Refresh on the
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
nix fmt                    # treefmt: nixfmt (nix) + prettier (operator webroot)
nix build .#webphone       # webphone v2 Go binary (from the webphone input)
nix build .#freeswitch-sounds
nix run .#vm               # ephemeral demo VM (root autologin)
nix build -L .#telephony-demo-wallclock   # extra-arg suites are PACKAGES, not checks (also the browser E2E: .#legacyPackages.x86_64-linux.telephony-browser); the pbx VM suite is the check named `telephony` (tests/pbx.nix)
nix run .#initrd-audit -- --platform cloud <initrd-or-toplevel>  # driver gate
gh run view <id> --json headSha,status,conclusion,event,jobs && gh run list -b main --limit 3  # airtight CI verdict: a canceled run is GitHub infra, not code (2026-09-26/29 reds were that). Infra-kill variants: "The operation was canceled" mid-eval AND step exit 143/SIGTERM (2026-09-30 ledger: 10 consecutive x86 kills, aarch64 green throughout, protocol capped at 3 reruns — beyond that it is an owner/support lane). RECLASSIFIED 2026-10-06: the Oct-1→5 22-run cancelled stretch was NOT infra — the cross-arch `--all-systems --no-build` step outgrew the 60-min job timeout (one nix process evaling ~140 derivations across both arches degrades from ~0.2s to ~7min/check; 63/70 checks done at the last kill); fixed by the per-system eval split + 120-min budget in ci.yml. A cancelled run now needs the job-log step timestamps read before calling it infra
python3 scripts/markers_check.py          # per-item marker gate over archived snapshots + git-history verdict-count monotonicity arm + the stub-provenance arm (every Stub*/_Fake* test peer and tests/*_stub.py needs a `Capture:` docstring line, 2026-12-03) (--self-test covers all); ALSO wired as checks.markers-check
python3 scripts/lock_guard.py             # tracked-input lock-move attribution gate (flake.lock webphone + pbx-lens revs must appear in CHANGELOG.md; --self-test seven arms, incl. per-input independence); ALSO wired as checks.lock-guard — a webphone/pbx-lens relock without a CHANGELOG rev mention fails CI
python3 -m unittest discover -s tests -t .  # 685 stdlib tests (2026-12-09: +6 fax from-selection specs — the outbound fax From follows the destination's calling code (longest prefix wins), an unmatched destination keeps the default messaging.fax.from, /gateway/health reports the rules; same day: +2 groups-scope specs — a required group appends the groups scope to the authorize request and an explicit groups scope is never duplicated; 2026-12-08: +2 ESL supervisor-propagation specs — protocol failures propagate from the pump to run()'s backoff reconnect and a peer close flips presence disconnected; 2026-12-07: +4 capture-helper specs — placeholders derived from the capture wires, an unfilled placeholder never reaching the wire, the one command/reply shape; 2026-12-03: +19 captured-ESL fixture, stub-replay and stub-provenance-gate specs; 2026-12-02: +5 Telnyx reconciler specs; 2026-12-01: +8 WhatsApp bridge specs; 2026-11-29: +15 recordings-view Range/containment and recording-link specs, 2026-11-28: +74 dialplan-sim, text-agent, reconciler, voice-agent lifecycle and operator-script specs, +71 operator API, OIDC session and directory bridge specs, +113 bridge rewrite specs; 2026-11-14: +1 ring wire-contract lock) — discovery is the SAME walk scripts/doc_counts.py counts, so the documented command can never run fewer suites than the gate counts (the explicit module list it replaced skipped 5 modules / 12 tests — test_oidc_session, test_operator_oidc, test_recordings_view, test_sip_reauth, test_text_agent — fixed 2026-11-10; count re-derived 2026-11-09 from the fax lane's 14 new specs, and `python3 scripts/doc_counts.py` and the wired `checks.doc-counts` gate re-derive — count drift fails the flake check now): messaging-bridge contracts (SMS/MMS + WhatsApp lane incl. string-`to` statuses + 16 MiB cap) + Telnyx reconciler engine (incl. the WABA report lane and the number-level inbound-recording lane) + operator SMS-store flattening + the Gemini voice agent (Interactions-API request shapes verified against ai.google.dev primary docs + OpenAPI spec, ESL client, call loop) + the agent's behavior/E2E specs (tests/test_voice_agent_e2e.py: real-socket ESL peer + real Gemini HTTP stub through Agent.run_forever, and the main() FATAL credential branches in a subprocess) + the marker-gate regression suite (tests/test_markers_check.py: markers_check + rendering_audit arms, ID-header regression, per-item evasion class, incident triangle) + the ringhook shim specs (tests/test_ringhook.py: secret read per request, 202 fire-and-forget forward, malformed-fact 400s, credential-missing 503, and the field-for-field forward lock against tests/ring-wire-contract.json since 2026-11-14)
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

## Catalog export (EventCatalog, added 2026-11-06)

`scripts/export-catalog.py` renders THIS repo's share of the architecture
catalog that `eventcatalog-hub` federates (catalog.home.lan): the inbound
call routing model, as one domain fragment (`telephony` — it joins the
pbx-lens domain by membership union, so the union keeps one body while the
`services:` list grows), three services (`pbx`, `pbx-voice-agent`,
`pbx-voicemail`), six call events each with a JSON Schema, two flows
(`inbound-call-routing` and `inbound-call-unrecorded-loss` — the second
documents the missing agent→voicemail edge, deliberately), and one proposed
ADR (`call-routing-layering`: mailbox floor, agent ceiling).

```bash
python3 scripts/export-catalog.py --selftest        # golden test, no repo needed (wired as checks.catalog-export since 2026-11-08)
python3 scripts/export-catalog.py -o /tmp/ec        # render the tree
python3 scripts/export-catalog.py -o /tmp/ec --check # exit 1 if stale
```

Rules that are easy to break and expensive to debug:

- **Never hand-write catalog content into the hub.** Its content dirs are
  generated and wiped by `build.sh`; a source repo's exporter is the only
  durable path.
- **The hub lints each source IN ISOLATION** (`owner-required`,
  `summary-required`, `refs/file-exists`, `structure/duplicate-resource-ids`
  are errors; `refs/resource-exists` is a warn). That is why every resource
  carries an owner and a summary, every `schemaPath` file is emitted, and
  every ref in this tree points at a resource this tree also emits.
- **`version` is 1.0.0 by contract** (lockstep with the hub's
  `render-inventory.py`). `services/pbx` deliberately reuses the platform
  inventory's id: an authored body wins over the derived inventory stub,
  while its deployment badge unions through.
- **Shared ids mean agreed identity.** The `telephony` domain's summary must
  match pbx-lens's text; a third distinct summary deepens a finding the
  hub's collision baseline already carries.
- The hub consumes this tree only after the exporter is pushed: the Forgejo
  mirror `lars/nix-international-telephony` is what CI clones, so a local
  commit that is not pushed is invisible to the catalog.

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

## Git-tree flake visibility (proven 2026-10-08, experiment-driven)

- **Untracked files are INVISIBLE to flake evals** — an import of an
  untracked file fails, and nix itself prints the fix
  (`git add <file>`). `git add -N` (intent-to-add, nothing staged) is
  enough to make it visible.
- **Dirty TRACKED content IS visible immediately**: an uncommitted edit
  to a tracked file moves the evaluated drvPath on the next eval (no
  commit needed for CONTENT, only for NEW files). Proven by the
  telephony-eval drvPath A/B/A probe (czyz3r23 -> w0599i1 -> czyz3r23).
- **A clean-tree `nix flake check` failing `path 'X.drv' is not valid`
  is the EVAL CACHE serving a GC'd input derivation**, not a source
  problem: rerun with `--no-eval-cache` (it re-instantiates the missing
  .drvs) before suspecting the tree. Same class as pbx-artmann's
  `nix-fresh-cache*` incidents — the historical "dirty-tree behaves
  inconsistently" observations were almost certainly this cache, not
  the fetcher.
- **The eval cache can green-light a SUITE against the WRONG pin —
  proven both directions (2026-11-07).** Gate-4 anomaly RESOLVED: the
  2026-10-28 webphone suite green at `5f331e6` (while the binary
  demonstrably served the new `agent` key the suite's exact-key-set
  assert rejects) was the cached 814fdb5-era check derivation;
  rerunning the suite at the `be53c99` base with `--no-eval-cache` is
  RED at the `configjs_check.py` key-set assert, exactly as the pin
  honestly should be. No ordering bug exists. Corollary: any suite
  verdict that predates a lock move needs the `--no-eval-cache`
  rerun before it counts (the runbook's post-move note encodes this);
  and an intermittent "path ... is not valid" during CI's parallel
  check eval on a cold store is the same family — raw addToStore'd
  sources from a non-flake nixpkgs re-import losing the race (fixed
  in ci.yml 2026-11-07: serial pre-force + --no-eval-cache).
- **drvPath A/B across flake.nix edits: the plan-era "impossible" claim
  was WRONG, proven 2026-11-08.** vm-test-run derivations (and every
  value-level check) are STABLE under flake.nix edits — the derivation
  inputs are evaluated values (store paths, strings), not the flake
  source. Only derivations embedding `${self}` move on any tree edit
  (format/treefmt, doc-counts `src = self`, docs-drift, markers-test,
  rendering-audit, pre-commit). So the strongest possible refactor
  proof is per-check drvPath byte-equality (covers tester, args, nodes,
  testScript at once) — capture attrNames + drvPaths before, diff
  after, expect only the self-embedding set to move. (Gotchas learned
  the same day: `nix eval .#checks...<suite>.testScript` does NOT work
  — the testers passthru hides testScript behind a self-recursive
  `.test`; eval the suite module import directly instead. And forcing
  `config.assertions` messages can crash on lazily-null interpolations
  — some passing assertions' messages interpolate null values NixOS
  never forces; fingerprint assertion PREDICATE booleans instead.
  Working probe route (2026-11-08 mkForce audit):
  `import (nixpkgs.outPath + "/nixos/lib/testing-python.nix") { system;
  pkgs; }` → `evalTest { imports = [ suite ]; }` → `.config.nodes.machine`
  — machine IS the config, no trailing `.config`; `pkgs.path` is absent
  from this flake's legacyPackages, use `inputs.nixpkgs.outPath`;
  getFlake needs `--impure` and exposes no `self`. Precedence rule that
  audit settled: at each option node the lowest-priority group wins and
  higher defs are DISCARDED — `mkVMOverride` (10) beats `mkForce` (50)
  (the framework's fileSystems made prod-boot's root mkForces inert;
  deleted), attrsOf `mkForce {}` DOES erase sibling leaves (the NIC
  neutralization), list options CONCAT same-priority defs (grub's
  device→devices mirror makes prod-boot's grub.devices force REQUIRED;
  qemu.drives likewise), and a `mkForce` with no competing definition is
  decorative — write a plain assignment instead. Full inventory + probe
  recipe: docs/research/2026-11-08_mkforce-audit.md.)

## Hard-won knowledge

Long-form lessons live in `docs/lessons/` — **freeswitch.md** (XML
escaping, dialplan anti-action, DTMF, mod_voicemail, sofia bind race),
**vm-testing.md** (clock jumps, initrd gaps, TCG, interactive driver,
eval-check patterns), **webrtc-browser.md** (SIP.js bundling, the
four-reason browser postmortem, Selenium traps), **oidc-peers.md** (a
test peer must be no more permissive than the wire; the 42-day
groups-scope lockout), **operating.md** (systemd hardening, SSH, ACME
CAA, history surgery). Read the relevant one before touching that area.
The sharpest traps, inline:

- In-VM stub upstreams for the messaging bridge: the bridge's Telnyx API
  base is env-overridable (`TELNYX_API_BASE`, default the real host) —
  the messaging VM suite points it at `tests/telnyx_stub.py` on loopback
  and asserts the REAL unit→bridge→HTTP wiring (never mock that path
  again in suites). The CDR cancelled-leg reproduction (2026-09-30, ten
  VM runs) could NOT get a registered-but-never-answering endpoint:
  FreeSWITCH silently never places the B-leg INVITE toward a scripted
  TCP listener (host-IP contact AND 127.0.0.2 alike) — `tests/sip.py
  missed-call` documents the fight; reproduce on a live host instead.
  mod_cdr_csv source verdict: no hangup-cause filter, no suppression
  vars set by this stack — cancelled A-legs SHOULD write Master.csv rows
  (TODO row carries the live-host next step). LOOPBACK channels never
  reach mod_cdr_csv at all (2026-10-03 probe: a loopback originate
  writes zero rows, the same call via a real sofia self-INVITE writes
  rows instantly) — CDR suites must drive real sofia legs;
  `tests/cdr-visibility.nix` (ex-cdr-cancel, never green as a loopback
  harness) is the green shape: unregistered ring groups fail the bridge
  INSTANTLY (USER_NOT_REGISTERED) and continue_on_fail hands the caller
  to answer+voicemail, so `originate ...loopback/2000` lands `+OK` in
  ~0.2s, never `-ERR` after 5s of ring.

- Nix-to-FreeSWITCH XML escaping: `''$''${var}` for a literal `$${var}`,
  `''${var}` for a literal `${var}`; `nix eval` prints `\$` — do not
  "fix" doubled dollars. Shell-level `''` inside Python testScript
  blocks TERMINATES the Nix indented string (use `""`/`'''`).
- Dialplan `anti-action` fires on CONDITION failure, never on bridge
  failure — bridge fallbacks are plain `<action>`s listed after `bridge`
  with `continue_on_fail=true` (SIP cause mappings in the lessons file).
- sofia binds `$${local_ip_v4}` and silently falls back to 127.0.0.1
  without a default route — our unit orders after network-online.target;
  VM tests derive listener IPs from `ss -ltn`, never assume localhost.
- The metal boot path IS CI-proven (`checks.telephony-metal-boot`):
  kexec into the real pbx-prod kernel+initrd against a GPT
  `disk-main-root` behind a `virtio-scsi-pci` HBA (framework
  `diskInterface = "scsi"` is lsi53c895a — wrong bus). Mechanism
  lessons in the lessons file; `checks.initrd-audit` is the cheap
  eval-time gate.
- `PasswordAuthentication no` is NOT keys-only on NixOS (PAM answers
  keyboard-interactive); the nix-ssh-config module defaults close that
  door, tests/ssh.nix asserts it. `sshd -T` prints mixed-case directive
  names — compare case-insensitively.
- WebRTC via nginx→sofia needs exact-match `location = /sip`, TLS to
  sofia's wss-binding (a Via/transport mismatch is dropped SILENTLY),
  `apply-candidate-acl localnet.auto`, and runtime `${}` (not `$${}`) in
  the directory dial-string — four-reason postmortem in the lessons file.
- Browser E2E's styled-404 arm (`styled_404_arm`) runs a SCRIPT-FREE
  driver on purpose: with scripts on, the island's boot probe redirects
  an anonymous browser to `/login` (webphone `d85d5af2`, 2026-11-11) and
  the server-rendered `.wp-notfound` panel is gone before a poll sees
  it under load — gate 5 went red on that race at pin `cefba11fe664`
  (2026-11-29) while the selector was still valid upstream. A red gate-5
  arm needs the webphone journal read for `/api/session 401` → `/login`
  BEFORE the selector is blamed; the theme arm's "Timed out receiving
  message from renderer" is the load class (runbook gate-5 clause).
- Gate mechanics that bit on 2026-12-01: `nix-store -r <drv>` BUILDS
  the derivation (it is not a prefetch — the browser E2E ran inside the
  "prefetch" and the follow-up `nix build` was an empty cached success);
  a host reboot kills every background gate and can leave a closure
  (chromedriver, selenium) missing from the store; a DNS flap inside one
  nix process disables the substituter for that whole process ("no
  substituter that can build it"), so the retry is a NEW process after
  `getent hosts cache.nixos.org` answers; BuildFlow started while a
  tracked file was unformatted reports `checks.format` red, so `nix fmt`
  before every full run.
- ACME failure ladder: `dig CAA <registered-domain>` FIRST (RFC 8659 —
  lego's error names the ZONE, not the host), then crt.sh (zero CT
  entries = issuance never succeeded anywhere), then the unit journal.
- Auto-commit daemon: it commits untracked files within minutes — scrub
  personal data BEFORE it does. `scripts/scrub-check.sh --history
  --strict` (patterns from gitignored `secrets/scrub-patterns.txt`,
  template: `secrets/scrub-patterns.example`) is the gate; run it before
  any history surgery and after every squash. Its `--history` pickaxe
  hits count REMOVALS too — check the diff direction before treating a
  hit as a leak.
- Worktree/stash protocol (2026-11-08): a stash left behind after an
  attribution or clean-tree run looks like FOREIGN work next session
  and a wrong `git stash pop` clobbers real edits — pop or drop the
  stash in the SAME session that created it. Before dropping, prove the
  entry is a subset of landed commits (`git stash show --stat` vs the
  superseding commit's stat; the session-2026-11-08 entry WIP-on-41ec5c5
  was d66fc3b's pre-authored WIP, byte-count identical on eval.nix, so
  the drop is safe — owner call if in doubt). `git stash list` joins the
  session-start ritual (`git status` + process lanes) whenever an
  attribution run is planned. Sweep forensics (2026-10-03): the daemon
  (`projects-management-automation`) only stages, commits and PUSHES —
  it never runs nix; the flake.lock UPDATE sweeps are unidentified
  LOCAL `nix flake update` executions (lock-guard remains the only
  gate). Sweep forensics ROUND 2 (2026-11-07): the 11-05 sweeps
  (abbe2de 02:00, 71ed5eb 21:19) moved the TRACKED inputs too
  (webphone, pbx-lens, plus git-hooks-nix and nixpkgs in one commit) —
  the sweeps are not leaf-input-only, they relock everything, so any
  of them can import a broken webphone/pbx-lens rev (the 10-28
  `edf2c3f` class); the nix-daemon journal at the 21:19 window shows
  the executor runs as user `lars` through ordinary daemon connections
  during active-session minutes — consistent with a concurrent session
  (human or agent) running a bare `nix flake update`, with the daemon
  lane only COMMITTING the result; identifying WHICH lars process needs
  per-process audit instrumentation (auditd or a nix wrapper) = owner
  lane; until then lock-guard + the commit-msg tripwire remain the
  only gates and every sweep still needs its attribution healed. The
  sweep class ESCALATED 2026-11-10 (268c091): one heuristic commit
  carried symmetric formatter churn (66/66 lines, re-scrambling the
  archived snapshots' marker attribution) AND a flake.lock move —
  child inputs REVERTED to pre-refresh pins while the tracked webphone
  input jumped FORWARD to an ungated upstream heuristic tip. Post-sweep
  ritual is therefore two checks: re-heal snapshots by append AND diff
  the lock against the last gate-proven commit (long-form:
  docs/lessons/operating.md, the 2026-11-10 lesson). Push
  evidence (2026-10-05): "unpushed, so soft-reset and
  re-author" is a RACE, not a guarantee — after a reset, re-author
  immediately, expect remote shards to appear, recover via rebase,
  never force-push. The daemon can land a heuristic commit SECONDS
  after an edit: when both commits are yours and unpushed,
  `git reset --soft` and re-author (race mechanics:
  docs/lessons/operating.md). A pattern-flagged DID literal remains in
  PUSHED history (a0c78ca, landed through the 2026-10-02 hook gap) —
  history surgery is an owner decision; never write the literal into
  new files.
- nix registry pinning needs BOTH halves (ops.nix): `nix.registry.nixpkgs
  .to = pkgs.path` alone is not enough — nix eagerly fetches the global
  flake registry for any indirect ref and a failed fetch ABORTS lookup
  even when the local entry matches; `nix.settings.flake-registry = ""`
  disables it. Never let a VM test hash a path flake (tree walk →
  virtiofsd fd exhaustion); assert via `nix registry list` +
  `test -f <path>/flake.nix`. Long-form: docs/lessons/operating.md,
  docs/lessons/vm-testing.md.
- Pre-commit hook fragility: git-hooks.nix cannot heal a lost hook and
  `pre-commit install` refuses on the visible global `core.hooksPath`;
  the updater's update branch (fires after ANY tracked-file edit)
  used to strip ALL hooks and leave the repo ungated — the devShell
  shellHook now wraps the installationScript with
  `GIT_CONFIG_GLOBAL=/dev/null` and re-anchors local `core.hooksPath`
  (narrative + root cause: docs/lessons/operating.md, git-hooks.nix#754
  filed). `scripts/heal-pre-commit-hook.sh` heals hook-file loss
  outside an entry — a heal must install BOTH stages. The auto-commit
  daemon bypasses every hook structurally (go-git executes no hooks);
  only CLI commits are gate-guarded. The commit-msg stage
  (`lock-move-guard`, scripts/lock_move_hook.py) refuses any commit
  whose staged flake.lock moves a tracked input's rev (webphone,
  pbx-lens — keep in lockstep with lock_guard.py's TRACKED_INPUTS)
  without a `relock:` / `lock-bump` marker; runs always_run at
  commit-msg with the message file as $1 (a `files` filter would
  mis-match the msg path; pass_filenames=false would strip it) —
  CLI commits only; the daemon lane needs its guard inside pma/go-commit
  (owner lane, fleet-wide).
- Edit mechanics (5 recurrences 2026-08→09): match structurally (row-start
  prefixes, the annotator scripts' ID grammar) — never re-type full-line
  anchors. `git mv` fails deterministically on UNTRACKED files (write →
  `git add` → then `git mv`). Diagnose from the error text, never from a
  narrative — the 2026-09-29 "race" misdiagnosis shipped a false root
  cause into a commit message.
- Subagent-slice review rule (2026-11-29): diff EVERY returned file
  against the base before trusting the report. Two slices reported
  "behaviour preserved" while dropping load-bearing lines (the
  text-agent confidence veto, which made autopilot MORE permissive; a
  DOM append in the dashboard), a third miscounted a JSON fixture and
  a fourth wrote a test whose fixture was invalid. Give test runs a
  `timeout` (a hung `close()` sat three hours in a blocking wait) and
  keep the invariant "never more permissive than before" in the prompt
  AND in your own diff read.
- unittest's `loadTestsFromName` answers an unloadable module with ONE
  `_FailedTest` case: `countTestCases()` returns 1, not 0 and not an
  error. A count that must detect a missing module checks the class
  name (`_FailedTest`), never the count (`scripts/doc_counts.py`).
- The three run-by-path services are split the same way (2026-12-02):
  `voice-agent.py`, `text-agent.py` and `telnyx-webhooks.py` are entries
  that put their own directory on `sys.path` and re-export every public
  name of their `<stem>_*` siblings (`voice_agent_esl.py`,
  `text_agent_state.py`, `telnyx_bridge_trust.py`, ...), so the suites
  keep one module surface and load the entry by path as before. The
  units run the entry from ONE store directory holding its siblings
  (`agentLib`, `textAgentLib`, `bridgeLib`; a multi-source `install`
  keeps the store hash prefix, so the loop installs under
  `basename | cut -d- -f2-`). SPLIT RULE: a name the suite ASSIGNS or
  PATCHES on the entry module, and every function that reads it, must
  stay in the entry; a sibling's function reads its own module's
  binding, so a move silently unhooks the patch. That rule is why the
  bridge entry keeps its HTTP, media and forward paths (thirty rebound
  names) and why `Autopilot` stays in the text-agent entry
  (`minutes_now`). The proof shape is per-statement AST equality
  between the pre-split file and the split files plus the suite-reach
  check (every `module.X` the tests name still resolves).
- `packages/telephony-operator/api.py` is the entry (config, auth,
  Handler, main) and wraps two siblings, `operator_esl.py` and
  `operator_readmodel.py`, which take the config as their first
  argument; the tests load it by path and patch `api.CONFIG` and the
  api-level wrapper names, so patch those, never the sibling. A
  `ruff check --fix` pass strips a re-export the tests read
  (`CDR_FIELDS_13`): mark re-exports `F401`.
- A socket makefile's `close()` blocks while a reader thread holds the
  file's read lock: close the socket first (the reader's blocking read
  fails), join the reader, close the file handle last
  (`ESLClient.close` in `voice-agent.py`).
- Fax feed at-rest contract: rxfax writes `.tif.part`, the dialplan
  renames after rxfax returns, the sweep ignores `.part`, skips TIFFs
  younger than ten seconds and stages through `pending/`. A path unit
  fires on every write, so a name alone never means "finished".
- VM probe mechanics (long-form: docs/lessons/vm-testing.md): pipes
  mask exit codes — run verdict probes with output to a file and read
  the rc after (`> /tmp/x.log 2>&1; RC=$?`), never `| tail` a probe.
  Create the log DIRECTORY in its own statement before any redirect
  (a `cmd > d/log || mkdir -p d && cmd > d/log` chain opens the missing
  file first, runs nothing, and still echoes RC=0 — 2026-12-01). Keep
  session scratch under `~/.cache/`, never `/tmp` (it was wiped
  mid-session on 2026-12-01/02, taking the splitter script and a
  baseline with it); recover a lost baseline with
  `nix eval "git+file://<repo>?rev=<FULL 40-char sha>#attr"` (a short
  sha is rejected). A module FILE that evaluates to a bare list is not
  a module ("does not look like a module"): the import-list shape is
  `{ imports = [ ... ]; }`. `gh api` takes no `--repo`; set `GH_REPO=`.
  `systemctl show -p ExecStart --value` prints a property OBJECT on
  current systemd — extract the binary with `grep -o 'path=[^ ;]*' |
  head -1 | cut -d= -f2` (passkey suite pattern) or read
  `/proc/<MainPID>/exe`. VM guests read the QEMU `-rtc base=` as UTC:
  pinning `21:30Z` boots the guest at 21:30 UTC, which is 22:30 Berlin
  (demo-wallclock suite's one-assert lesson).
- BuildFlow noise is DECIDED (2026-09-16), not ambient. Load-bearing
  mechanics: bandit `# nosec` goes at the ISSUE line (findings
  attribute to the innermost call line; ruff-format rewraps);
  `tests/vulture_whitelist.py` holds the load-bearing references;
  `tests/` is a REGULAR package — the empty `tests/__init__.py` keeps
  unittest/pytest/mypy on the same `tests.*` names (deleting it
  reintroduces the pytest collection error and silently blocks mypy);
  the lint binaries are pinned in `devShells.default` (unpinned,
  buildflow falls back to the moving registry — the formatter
  version-skew class is excluded in `.buildflow.yml`); the
  github-actions pinning checker compares the `# vX.Y.Z` annotation
  against the latest release NAME, not the resolved SHA — keep the
  annotation current when bumping; the Python lane's BuildFlow step
  names for hooks/baselines/`buildflow explain` (resolved 2026-11-08
  via `buildflow list steps`): `ruff-check`, `ruff-check-fix`,
  `ruff-format`, `ruff-config-check`, `mypy-check`, `pytest-test`,
  `bandit-check`. The
  findings gate's green shape (re-derived 2026-12-01 twice on a quiet
  machine with `nix fmt`, dprint and the doc counts healed BEFORE the
  run; the budget/kill mechanics stay in the archived 2026-10-07 triage
  report): every step succeeds (`nix-build` 47/47 inner targets, pytest
  647), and the exit code is decided by three finding families that
  are NOT regressions: (1) nix-checker `port-collision` errors for one
  literal used by two INDEPENDENT VM suites (5060 tcp+udp in
  tests/nat.nix; 5090 as eval.nix's `kTestPort` and the split-trunk
  suite's `trunkProfilePort`) plus its infos (sounds.nix pinned hashes,
  the hosts/pbx 443 re-declaration); (2) `docs-gates --audit-all`
  measured over the OPEN corpus only (`.docs-gates.json` sets
  `audit_corpus: "unarchived"`: archived snapshots are closed history,
  and scoping to them inflated the count to 506 on 2026-12-11), with the
  pin `audit_max: 122` = the measured unharvested count at that pass —
  a ratchet that may only fall as the "Pre-review status snapshots" TODO
  row drains; (3) `vulnix`, ~15 advisories on BUILD-closure toolchain
  derivations (binutils, gcc, bison), not the deployed surface, and it
  can exit 2 under load. Bandit's B324 is gone from the error class
  since the test peers mark their SIP-digest MD5 `usedforsecurity=False`
  (the rest is info-level `assert_used`); mypy is one error per
  in-flight module. A step can also replay a STALE cached finding
  (`nix-flake-check` once reported the already-renamed `whatsapp.did`
  from a result-cache hit): grep the tree before believing a finding.
  The flake-meta mainProgram advisory is accepted noise. `scripts/markers_check.py` is the standing marker
  gate (zero unmarked across all archived snapshots; negative
  self-test).
- Webphone consumer contracts moved by the 2026-10-27/28 sweeps
  (upstream 27adf4e et al.): `/config.js` gained the `agent` key (the
  M12 summarize-affordance flag — type-checked in
  `tests/configjs_check.py`; this stack wires no webphone-internal
  textagent, so it serves `false`), and ended call cards now PERSIST as
  `.wp-ended-card` with an explicit `.close-ended-btn` — they never
  auto-dismiss — so `tests/browser-e2e.py` drives `settle_and_close()`
  instead of waiting for cards to vanish. The 2026-12-02 sweep (upstream
  `e5b9ea163773`) made the keypad a SHEET inside the focused call card,
  opened by `.keypad-btn` and closed by the transfer row (one tool per
  card); it no longer shows on its own once media flows, so the E2E's
  DTMF step toggles it open first (the red was a stall before
  `ICE-PANEL-SHOWN` at load 8 after two load-class reds — the third run
  at a quiet host is what separated them). The textagent suite waits for
  webphone's HTTP port 8080 before bridge POSTs (the listener binds
  only after the read-model boot work; a unit-wait alone raced the
  first webhook into a bridge 503 under a loaded full check). The
  daemon can sweep the lock onto a BROKEN upstream rev (`edf2c3f`,
  2026-10-28: `review_api.go` agentAudit undefined, upstream CI mixed
  green/red) — the forward-pin rule applies with OUR gate-2 binary
  build as the decider, provable at the exact rev via
  `nix build github:LarsArtmann/webphone/<rev>#webphone` BEFORE the
  lock moves (zero daemon window on an unproven rev).
- WhatsApp lane (2026-09-30): the bridge (`modules/telephony/telnyx-webhooks.py`)
  routes `whatsapp:+E164` destinations via Telnyx's SEPARATE endpoint
  `POST /v2/messages/whatsapp` (a `whatsapp_message` object; NOT /v2/messages).
  The channel selector is the destination prefix, and the THREAD CONTRACT is
  cross-repo: webphone's `ParsePhone` sanitizer keeps letters and strips the
  colon, so `whatsapp:+49…` becomes `whatsapp+49…` — the bridge tags inbound
  WhatsApp senders with the SAME `whatsapp+<digits>` key
  (`whatsapp_thread_address`) or one conversation splits into two webphone
  threads. Changing either the sanitizer alphabet or the tag breaks thread
  coherence — tests pin the bridge side (`tests/test_telnyx_bridge.py`).
  Templates stay portal-side by design; free-form sends outside the 24h
  window fail with humanized 40008 guidance. The from-number is `WHATSAPP_FROM`
  (option `messaging.whatsapp.dids`, a list whose FIRST entry is the default
  From — never defaulted from `messaging.did`; empty = lane fails closed
  with setup guidance; `whatsapp.fromByCountry` picks per calling code).
- The webphone input TRACKS UPSTREAM MAIN (no rev in flake.nix; only
  flake.lock pins revisions — owner decision 2026-09-18). Safe since
  the v2 switchover: the stack imports upstream's `services.webphone`
  module (unit, user, hardening, JSON config rendering stay in sync
  with the binary); `web.nix` owns only the
  nginx integration. Switchover invariants: the app serves
  `/config.js` itself and derives TURN REST credentials PER RESPONSE
  from `settings.turn_rest.secret` or `WEBPHONE_TURN_REST__SECRET`
  (file-sourced via `services.webphone.environmentFiles` + the
  `telephony-webphone-env` boot renderer); the app's `/phone-api`
  proxy (session-injected Basic auth) fronts the read-model API;
  `= /sip` still proxies WSS straight to sofia. NEVER resurrect the
  dead patterns: the nginx config.js shadow + daily timer (a
  restart-to-rotate anti-pattern), or the static-site `share/webphone`
  webRoot copy of the 2026-09-18 pin era (vanished upstream; deploy
  died on `cp: cannot stat`). A lock update can import upstream
  breakage the same day (2026-09-24: stale vendorHash) — forward-pin
  to the first green rev and say so in the commit
  (docs/lessons/operating.md). The webphone binary has no `--version`
  flag; its version is the store path name (e.g. webphone-2.7.0) —
  upstream tags trail the version literal (they trailed at v2.6.0 once;
  v2.8.0 was tagged 2026-09-30 — run `git tag` in the webphone checkout
  before citing tag state), so
  cite revs, never "webphone >= X.Y".
- Webphone adoption is AUDITED (docs/research/2026-11-14_webphone-deep-dive.html,
  supersedes 2026-10-25; index: docs/research/README.md): 73/100 (high) at
  2.14.0 @ b09f70c5, 22/31 applicable capabilities fully leveraged, 0
  anti-patterns — the drop from 80 is upstream velocity (five minors grew
  the inventory 32→38 rows), NOT regression; every prior Fully row held
  (timezone landed 2026-10-26, ring producer/ringhook 2026-11-08,
  state.paths healing, Range/206 vhost gate; the same 2026-11-08
  session closed the owed ssoerror-delta browser E2E — green, with the
  runner's chromedriver session-creation hang watchdog+retry hardened
  — and landed the "OIDC SSO surfaces" runbook recipe in
  docs/ops-runbook.md). Open, mostly owner-gated:
  ASR transcription (whispercpp is now a LOCAL provider option — the
  question is "local or none", no longer "which cloud"; the configjs
  `agent` key stays value-pinned false until a textagent seam is wired),
  the oauth2 TWIN decision (upstream ships its own typed
  `services.webphone.oauth2.*` since 2.10.0 overlapping this stack's
  facade — parity-diff, consolidate or document the fork), push
  transports nty/FCM — FACADE LANDED 2026-11-14 (`webphone.push.*`:
  settings render + env-lane token + fail-closed assertion), as is the
  metrics pair (scrape arm + `webphone.metrics.islandBeacon`, on in the
  demo), the flight recorder (demo on + prod comment + runbook recipe),
  the ringhook wire-contract lock (tests/ring-wire-contract.json + the
  field-for-field test, refreshed in relock gate 5), and the ASR option
  surface SHIPPED DARK (`webphone.asr.*`, G1 only gates flipping it
  on). The oauth2 twin question is SETTLED as a documented deliberate
  fork (the option description carries the why). Remaining,
  owner-gated: the Kith machine token (route compatibility PROVEN
  2026-11-14 — the by-phone API answers 401, not 404) and the G1
  whispercpp flip.
  Refresh the audit when the ASR/oauth2/CRM decisions land, or on the
  next webphone release tag.
- The webphone derives ONE passwordless identity layer from the shared
  users map: `auth.users` folds into the app's passkey shape, so ANY
  passwordless mode switches passkey mode on — and passkey mode
  refuses the boot without `rp_id`/`rp_origins`. The stack keys every
  passkey-mode coupling on `shared.nix`'s `webphoneIdentityOn`
  (passkey OR SSO): the rendered relying party (`web.nix`), the
  `usermgmt.db` backup-inventory entry and the rpOrigins assertion
  (`default.nix`). Found 2026-11-21: an SSO-only deployment
  (`oauth2.enable`, passkey off) never booted, and `tests/eval.nix`'s
  `oauth2Check` had pinned the unbootable shape as its PASS condition
  — lesson in docs/lessons/vm-testing.md ("An eval-level pin can
  bless an unbootable config"); `tests/webphone-sso-only.nix` is the
  suite that boots the lane.
- **A Pocket ID client must request the `groups` scope.** Pocket ID
  emits the `groups` claim only when the authorize URL asks for it, so a
  client with a required group whose scope list omits `groups` gets a
  valid token with no claim and every login bounces with
  `sso_error=group` — while unit suites stay green behind an IdP fake
  that answers claims unconditionally. `/operator/` and `/recordings/`
  were dead that way for 42 days (2026-10-28 → 2026-12-09;
  `/operator/healthz` never touches the login path, so it stayed green
  throughout). `OidcSessionManager` now appends the scope when a group is
  required: a new OIDC surface must do the same, assert the authorize
  `Location` at the app layer, and gate its test fake on the request's
  scope (docs/lessons/oidc-peers.md).
- The webphone RELOCK RITUAL is codified in docs/ops-runbook.md
  ("Lock-bump runbook" — read it there): binary build first, fast
  gates, webphone suites, browser E2E on markup/bundle deltas, then a
  HAND-AUTHORED commit naming old→new revs and the why (daemon
  heuristic messages on lock moves are how the 2026-09-24/25 breakages
  landed unattributed). Since 2026-11-07 the ladder itself is
  scriptable: `scripts/relock-ladder.sh` runs gates 2–6 with per-gate
  verdict capture (tee'd logs + `NIX_EXIT`, verdict table for the
  commit message) — the manual bookkeeping is what produced the
  `5f331e6` CHANGELOG overclaim. Upstream build CI landed 2026-09-29 (build +
  go tests on push, first run green) — it proves a rev builds, but
  this repo's suites remain the integration gate. `nix flake update
  --dry-run` is not a flag on this nix; check freshness per-input with
  `gh api repos/<owner>/<name>/commits/HEAD`. Proven at scale
  2026-10-01 (67-commit jump, f706575, first try green — commit
  d8bd34c): minimize the relock→commit window, the daemon swept the
  lock mid-ritual twice; pre-check the DOM-contract selectors in
  upstream .templ files BEFORE the browser E2E (the contacts revert
  6989b99 kept the scratchpad — the E2E survived only because the
  selectors were verified first); probe evidence for reports comes
  from the suites' own asserted curls (greppable in `nix log`), never
  from ad-hoc VM sessions; `git show <rev>:<path>` (not worktree
  reads) is the first-choice tree inspection; never write reconstructed
  counts into durable docs — label reconstructions as reconstructions.
  The runbook's gate-5 clause carries the two load-bearing delta
  checks: the flake-signature paragraph (red-under-load is not
  attribution; prove the suite at the pre-relock base) and the
  auth-surface clause (seam scan, `/config.js` key set, login DOM
  selectors, `/phone-api` gate) — read both before ANY relock whose
  upstream delta touches `internal/web` or an auth seam.
  The GitHub `flake-update` bot refreshes every top-level input EXCEPT
  webphone since 2026-10-03 (ritual-gated; a blind bump would fail its
  own PR's lock-guard) — it is never a webphone sweep source, and its
  PR needs the owner toggle "Allow GitHub Actions to create and approve
  pull requests" (Settings → Actions → General; the Sep/Oct 2026 runs
  died on the missing toggle and an infra kill; a stale
  `chore/flake-update-2026-09` branch lingers on origin).
- Dynamic SIP directory (2026-10-12, SUPERB train): under
  `telephony.directory.mode = "xml_curl"` the `fs-directory.service`
  bridge answers sofia's directory lookups from webphone's derived
  per-session credentials (`GET /internal/directory/<ext>`, loopback +
  shared secret on an HTTP Basic wire — mod_xml_curl 1.11.1 SILENTLY
  IGNORES `auth-scheme=bearer`, verified in source; the bridge also
  accepts Bearer for probes); ANY bridge failure answers
  `<not-found/>` and sofia falls
  through to the static binding, which then carries ONLY
  `staticFallbackExtensions` — keep that set populated with everything
  that must survive a webphone outage (operator, ring groups). The
  bridge NEVER caches (revocation latency) and NEVER invents a
  credential. nixpkgs' FreeSWITCH omits `mod_xml_curl`; `pbx.nix`
  mirrors the default module list + `xml_int.curl` — re-diff that list
  when nixpkgs' set moves. Rollback = flip mode to `static` + switch
  (runbook § Dynamic SIP directory).

## Process rules (codified 2026-11-07 from the sweep-era postmortems)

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
- Write verdicts into durable docs only after they exist (the
  2026-10-07 stash ritual held only because the commit was delayed).
- Read-only probe discipline: CI logs are for TRIAGE, local
  reproduction is for VERDICTS — prefer reproducing the failing
  artifact locally whenever it is reproducible.

**Lanes and probes:**

- Lane-probe before editing: `git status` + `ps aux | grep nix` at
  session start, and GREP the tree for twin implementations before
  minting a row or a fix — agent-reported routes are verified
  against the tree first (the vulture-whitelist near-miss: the file
  existed; the route was false).
- Grep-twins: diagnose from the error text, widen the grep scope
  before concluding absence (the dialplan_sim near-miss: the first
  grep covered only modules/tests and missed `packages/`).
- Proof tiers: session-proof < suite-green < airtight origin verdict
  (`gh run view` with step timestamps; a cancel is not a verdict) —
  claims in durable docs must name the tier they ride.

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
- Sweep-source instrumentation: unattributed `nix flake update`
  runs are an open incident class (six sweeps by 2026-10-07); any
  new lock move without a hand-authored commit gets attributed AND
  reported, not just repaired.
- `checks.lock-guard` FAIL shape: the gate's error names the input,
  both revs and the fix path — when it fails, the CHANGELOG is
  missing an attribution for a CURRENT locked rev; heal by appending
  to the existing entry, never by rewriting sections.
- Fresh-boot calibration: a suite green on a warm local store and
  red on a cold CI store is a STORE-STATE delta, not a code delta —
  reach for `--no-eval-cache` and the pre-force pattern before
  touching the check (the 2026-11-07 lens-eval race).

## Conventions

- **One home per fact**: README sells, FEATURES inventories status,
  TODO_LIST holds open work, CHANGELOG logs history, DOMAIN_LANGUAGE
  defines vocabulary, this file keeps session-durable knowledge with
  long-form lessons in docs/lessons/. When a fact moves, delete it from
  its old home in the same commit — never maintain two copies. Done work
  is deleted from TODO_LIST, never struck through; `checks.docs-drift`
  (tests/drift_alarm.py) enforces this by failing when a TODO row
  duplicates a FULLY_FUNCTIONAL FEATURES row, cites ANY docs/status/ or
  docs/planning/ snapshot (archived or not) as evidence, or cites a
  repo-relative path missing from the tree (`--self-test` runs the
  negative tests for every arm). Status reports and plans under `docs/` are
  point-in-time snapshots: annotate, never rewrite — once every item
  in one carries an inline resolution marker (`~~…~~ done at` /
  `Won't implement` strikes or `→ done/open/…` routed arrows in markdown;
  `<del>` tags in the HTML-era snapshots), `git mv` it to
  `docs/status/archived/` or `docs/planning/archived/`. Marker
  convention: per-item verdicts scope to the open-work sections
  (§b/§c/§f/§g); §a/§d/§e stay bare (achievements/process reflections);
  planning `## Step 2` M-tables are scoped like open-work sections,
  `## Step 3` fine rows stay bare by the inheritance-note convention.
  An UNSTRUCK row with a routed `→ open`/`→ routed` verdict beats the
  row-uniformity heuristic (check-rows "CLEAN row"/PARTIAL warnings on
  such rows are accepted house style); a stale marker gets a
  `→ corrected` append, never a rewrite. The marker gates
  (`scripts/markers_check.py`, `checks.markers-check`) run the content
  sweep plus TWO git-history monotonicity arms — file-level (whole
  history) and per-item (post-archive revisions only) — where a
  verdict count that drops and is never repaired back to its peak is a
  finding; the remedy is restore-by-append (count recovery clears it);
  outside a git repo the arms auto-skip and the synthetic-repo
  self-test carries the proof. Rendering damage the marker gates
  cannot see is netted by `scripts/rendering_audit.py` (fence/strike/
  emphasis classes; keep strike content fence-immune). Full incident
  history, CommonMark mechanics, the pickaxe→follow mechanism
  deviation and the recovery-by-append grammar live in
  `docs/lessons/markdown-normalization.md` — read it before touching
  archived snapshots or the gates. Every newly archived snapshot also
  gets a `check-rows` uniformity pass in the session that archives it.
- Cite stable names (option names, package/file names), not `file:line`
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
  — line numbers rot on every edit.
- Synthetic DIDs in tests/fixtures come from the reserved fictional
  ranges (+1-555-01xx, e.g. `+15550001111`; +44-1632-960xxx for UK
  shapes) — NEVER a real DID (the pattern-flagged-literal class; see
  scrub-patterns).
- Options: every `mkOption` has `type` + `description`; secret options come
  in plain/`*File` pairs with exactly-one-of assertions.
- Python daemon policy (ruling 2026-12-02, issue #9): no NEW Python
  daemons; existing ones may be split for navigability, but a file that
  needs a rewrite is ported to Go at that moment instead of rewritten in
  Python (out of scope either way: `scripts/telnyx_reconcile.py`, the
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
  `plainSuites` table in flake.nix (one row: tester + file; the tester
  choice per row is load-bearing) — extra-arg suites stay explicit.
- Domain vocabulary lives in `docs/DOMAIN_LANGUAGE.md`; feature status in
  `FEATURES.md`; next work in `TODO_LIST.md`.
- Tests assert real behaviour (`fs_cli` queries, an `originate loopback/9196`
  call through the dialplan, nginx/coturn ports), not just unit states.
  KVM-less TCG variants need `pkgs.testers.runNixOSTest` + `requiredFeatures`
  (legacy `nixosTest` rejects the argument); template scripts with
  `pkgs.replaceVars` (`substituteAll` is gone). The browser E2E lives in
  `legacyPackages.telephony-browser`, deliberately outside `checks`.
