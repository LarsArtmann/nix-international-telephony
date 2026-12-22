# Inline traps moved out of AGENTS.md (long-form)

Moved verbatim from AGENTS.md 2026-12-11 to bring that file inside its size
budget (the ritual that produced `vm-testing.md` in 2026-09). AGENTS.md keeps
a distilled sharpest-traps digest plus the lessons index; this file is the
full set, grouped as it grew. Annotate, never rewrite — append new traps at
the bottom.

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
- Auto-commit daemon: it commits untracked files within MINUTES — scrub
  personal data before it does. Gate: `scripts/scrub-check.sh --history
  --strict` (patterns from gitignored `secrets/scrub-patterns.txt`; template
  `secrets/scrub-patterns.example`), before any history surgery and after
  every squash. Its `--history` pickaxe hits count REMOVALS too: check the
  diff direction before calling a hit a leak.
- Worktree/stash protocol: a stash left behind looks like FOREIGN work next
  session and a wrong `git stash pop` clobbers real edits — pop or drop in
  the SAME session that created it, and prove the entry is a subset of
  landed commits first (`git stash show --stat` vs the superseding commit).
  `git stash list` joins the session-start ritual whenever an attribution
  run is planned.
- Sweep forensics: the daemon only stages, commits and PUSHES — the
  `flake.lock` sweeps are unidentified LOCAL `nix flake update` runs (the
  executor appears as ordinary `lars` daemon connections), and they relock
  EVERYTHING, tracked webphone/pbx-lens included, so any of them can import
  a broken rev. `checks.lock-guard` + the commit-msg tripwire are the only
  gates; every sweep still needs its attribution healed. Post-sweep ritual
  is two checks: re-heal the archived snapshots' markers by append AND diff
  the lock against the last gate-proven commit (long-form:
  docs/lessons/operating.md).
- Push discipline: "unpushed, so soft-reset and re-author" is a RACE — the
  daemon can land a heuristic commit seconds after an edit and the remote
  can shard. Re-author immediately after `git reset --soft`, recover via
  rebase, never force-push. A pattern-flagged DID literal remains in PUSHED
  history (owner decision); never write one into new files.
- nix registry pinning needs BOTH halves (ops.nix): `nix.registry.nixpkgs
  .to = pkgs.path` alone is not enough — nix eagerly fetches the global
  flake registry for any indirect ref and a failed fetch ABORTS lookup
  even when the local entry matches; `nix.settings.flake-registry = ""`
  disables it. Never let a VM test hash a path flake (tree walk →
  virtiofsd fd exhaustion); assert via `nix registry list` +
  `test -f <path>/flake.nix`. Long-form: docs/lessons/operating.md,
  docs/lessons/vm-testing.md.
- Pre-commit hooks: git-hooks.nix cannot heal a lost hook and
  `pre-commit install` refuses on a visible global `core.hooksPath`; the
  devShell shellHook wraps the installationScript with
  `GIT_CONFIG_GLOBAL=/dev/null` and re-anchors local `core.hooksPath`
  (root cause: docs/lessons/operating.md, git-hooks.nix#754).
  `scripts/heal-pre-commit-hook.sh` heals hook-file loss outside an entry
  and must install BOTH stages. The auto-commit daemon bypasses every hook
  structurally (go-git runs none): only CLI commits are gate-guarded. The
  commit-msg stage (`lock-move-guard`, `scripts/lock_move_hook.py`) refuses
  a staged flake.lock move of a tracked input (webphone, pbx-lens — keep in
  lockstep with `lock_guard.py`'s `TRACKED_INPUTS`) without a `relock:` /
  `lock-bump` marker; it runs always_run at commit-msg with the message file
  as `$1` (a `files` filter mis-matches the msg path, `pass_filenames=false`
  strips it). The daemon lane's guard belongs inside pma/go-commit (owner
  lane, fleet-wide).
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
- The operator API's split (an entry wrapping two siblings that took
  the config as their first argument) left with the app on 2026-12-19;
  the rule it taught stands for every run-by-path service that remains:
  the tests load the ENTRY by path and patch the entry's names, so
  patch those, never a sibling. A `ruff check --fix` pass strips a
  re-export the tests read: mark re-exports `F401`.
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
- BuildFlow noise is DECIDED, not ambient. Mechanics: bandit `# nosec` goes
  at the ISSUE line (findings attribute to the innermost call; ruff-format
  rewraps); `tests/vulture_whitelist.py` holds the load-bearing references;
  `tests/` is a REGULAR package — the empty `tests/__init__.py` keeps
  unittest/pytest/mypy on one `tests.*` name (deleting it breaks pytest
  collection and silently blocks mypy); the lint binaries are pinned in
  `devShells.default` (unpinned, buildflow uses the moving registry — the
  formatter version-skew class is excluded in `.buildflow.yml`); the
  github-actions pinning checker compares the `# vX.Y.Z` annotation with the
  latest release NAME, not the resolved SHA. Python-lane step names for
  hooks/baselines (`buildflow list steps`): `ruff-check`, `ruff-check-fix`,
  `ruff-format`, `ruff-config-check`, `mypy-check`, `pytest-test`,
  `bandit-check`.
- The findings gate's exit code is decided by three NON-regression families:
  (1) nix-checker `port-collision` for one literal shared by two INDEPENDENT
  VM suites (5060 tcp+udp in tests/nat.nix; 5090 as eval.nix's `kTestPort`
  and the split-trunk suite's `trunkProfilePort`) plus its infos
  (sounds.nix pinned hashes, the hosts/pbx 443 re-declaration);
  (2) `docs-gates --audit-all` over the OPEN corpus (`.docs-gates.json` sets
  `audit_corpus: "unarchived"`; `audit_max` is the measured unharvested count
  — 506 when the corpus was scoped to ALL snapshots, 119 after the 2026-12-11
  pass — and may only fall: a ratchet, never a pass);
  (3) `vulnix` build-closure toolchain advisories (binutils, gcc, bison),
  not the deployed surface, and it can exit 2 under load. Bandit's B324 is
  gone (the test peers mark their SIP-digest MD5
  `usedforsecurity=False`); mypy reports one error per in-flight module. A
  step can also replay a STALE cached finding: grep the tree before
  believing one. The flake-meta mainProgram advisory is accepted noise.
  `scripts/markers_check.py` is the standing marker gate.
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
- Webphone adoption is AUDITED (`docs/research/2026-11-14_webphone-deep-dive.html`,
  index `docs/research/README.md`): the score tracks upstream velocity, not
  regression — re-read the audit before citing a gap, and refresh it on the
  next webphone release tag or when an owner-gated decision lands (open
  decisions live in `TODO_LIST.md` / `FEATURES.md`, not here). Two standing
  contracts: the oauth2 twin is a DELIBERATE documented fork of upstream's
  typed `services.webphone.oauth2.*` (the option description carries the
  why), and the ringhook wire is locked field-for-field by
  `tests/ring-wire-contract.json` (refresh it in relock gate 5).
- The webphone derives ONE passwordless identity layer from the shared
  users map: `auth.users` folds into the app's passkey shape, so ANY
  passwordless mode switches passkey mode on — and passkey mode
  refuses the boot without `rp_id`/`rp_origins`. The stack keys every
  passkey-mode coupling on `shared.nix`'s `webphoneIdentityOn`
  (passkey OR SSO): the rendered relying party (`web.nix`), the
  `usermgmt.db` backup-inventory entry and the rpOrigins assertion
  (`default.nix`). An eval-level pin once blessed an unbootable SSO-only
  shape (`tests/eval.nix`'s `oauth2Check`); `tests/webphone-sso-only.nix`
  is the suite that boots the lane (lesson: docs/lessons/vm-testing.md).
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
  scope (docs/lessons/oidc-peers.md). The operator and recordings apps
  were retired on 2026-12-19; the rule now guards the pbx-lens login.
- The webphone relock ritual is codified in `docs/ops-runbook.md`
  ("Lock-bump runbook") and scriptable: `scripts/relock-ladder.sh` runs
  gates 2–6 with per-gate verdict capture (tee'd logs + `NIX_EXIT`, a
  verdict table for the commit message). Non-negotiables: binary build
  first; a HAND-AUTHORED commit naming old→new revs and the why (daemon
  heuristic messages on lock moves are how unattributed breakages land);
  minimize the relock→commit window; pre-check DOM-contract selectors in
  upstream `.templ` files before the browser E2E; evidence comes from the
  suites' own asserted curls (greppable in `nix log`), never ad-hoc VM
  sessions; `git show <rev>:<path>` for tree inspection; never write
  reconstructed counts into durable docs.
- The runbook's gate-5 clause carries the two load-bearing delta checks —
  flake signature (red-under-load is not attribution; prove the suite at
  the pre-relock base) and the auth surface (seam scan, `/config.js` key
  set, login DOM selectors, `/phone-api` gate). Read both before any
  relock whose delta touches `internal/web` or an auth seam.
- Upstream build CI proves a rev BUILDS; this repo's suites remain the
  integration gate. `nix flake update --dry-run` is not a flag on this
  nix: check freshness per input with
  `gh api repos/<owner>/<name>/commits/HEAD`.
- The GitHub `flake-update` bot refreshes every top-level input EXCEPT
  webphone (ritual-gated; a blind bump fails its own PR's lock-guard). Its
  PR requires the owner toggle "Allow GitHub Actions to create and approve
  pull requests".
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
