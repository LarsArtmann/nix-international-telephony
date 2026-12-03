# Status 2026-12-02 18:15 — sweep attributed, keypad E2E healed, full check green locally, no CI run yet, sibling mid-flake-split

> Point-in-time snapshot. Session 5 (resumed from the 10:43 report).
> Scope: this session's run only. Proof tiers per AGENTS.md: LOCAL,
> CI, SESSION-PROOF.

## a) Fully done (this session)

| Item                                                                                                                                                                                                                                                                                                                   | Verdict                    | Tier                                  |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------- | ------------------------------------- |
| 10:43 status report committed (rode daemon commit `26defe7`) and pushed                                                                                                                                                                                                                                                | done                       | —                                     |
| Unexplained `flake.lock` modification identified: a full unattributed `nix flake update` sweep (webphone `cefba11fe664` → `e5b9ea163773`, pbx-lens `5496c1d4efed` → `31d1b23ede6e` (net-zero: a go-floor commit and its revert), nixpkgs `e713fda5ec9f` → `c555305170f8`, flake-parts `ea2630b74709` → `63bf28d1422c`) | done                       | SESSION-PROOF (lock diff)             |
| Red CI `46859020040` classified: infra ("The hosted runner lost communication with the server", shutdown at minute 1 of the flake-check step)                                                                                                                                                                          | done                       | CI annotation                         |
| Relock ladder on the swept pins: binary proof, `nix fmt`, `nix flake check --no-build`, six ladder suites with `--no-eval-cache` (`telephony-webphone`, `-dynamic-directory`, `-empty-secret`, `telephony-textagent`, `telephony-fax`, `telephony-fax-feed`)                                                           | all green                  | LOCAL                                 |
| Gate 5 auth clause: seam scan (upstream delta touches `internal/server/auth`: OIDC shell-handoff route + session mint); `configjs.go`, `configjs_test.go`, `hooks/ring.go`, `auth/session_api.go` untouched in the delta; every pinned selector present upstream identically before/after                              | done                       | SESSION-PROOF (git grep at both revs) |
| Browser E2E red root-caused and fixed: since `e5b9ea163773` the keypad is a sheet opened by `.keypad-btn` in the focused call card; `tests/browser-e2e.py` now opens it, waits for `#keypad` displayed, sends the tone, closes it                                                                                      | E2E green, exit 0          | LOCAL                                 |
| CHANGELOG section "lock sweep: webphone, pbx-lens, nixpkgs, flake-parts; the keypad became a sheet" (relock record for lock-guard)                                                                                                                                                                                     | done; `lock_guard.py` PASS | LOCAL                                 |
| AGENTS.md: keypad-sheet contract note in the webphone consumer-contracts paragraph                                                                                                                                                                                                                                     | done                       | —                                     |
| `checks.doc-counts` red healed (sibling's +5 tests in `tests/test_telnyx_reconcile.py`): AGENTS.md 647 → 652, FEATURES.md 62 → 67; `doc_counts.py` zero mismatches                                                                                                                                                     | done                       | LOCAL                                 |
| Full `nix flake check --no-eval-cache -L`                                                                                                                                                                                                                                                                              | exit 0                     | LOCAL                                 |
| stdlib suite                                                                                                                                                                                                                                                                                                           | 652 tests OK (127 s)       | LOCAL                                 |
| Pushed `19ae416..15abce8`                                                                                                                                                                                                                                                                                              | done                       | —                                     |

## b) Partially done

- **Airtight CI verdict for the swept pins.** Pushed tip `15abce8` has NO
  CI run at 18:15 (the newest run listed is `46859020040` for `19ae416`).
  Cause not investigated (told not to research beyond this session). Until
  a run exists and is green, the sweep's proof tier is LOCAL only.
- **pbx-lens binary proof at `31d1b23ede6e`.** Not built separately: this
  flake exposes no `pbx-lens` package attr (gate 2 attempt errored), and the
  lens delta is net-zero against `5496c1d4efed`, which CI `46119176866`
  already built. The `telephony-lens` check was green inside the local full
  check.
- **Passkey suite (`telephony-passkey`) at the new pin** was NOT run
  although the auth seam moved. It is a legacy package outside `checks`
  (`nix build -L .#telephony-passkey`), like the browser E2E. The browser
  E2E covers login/wrong-pass/session/resume/reconnect; the enroll and
  passkey-login DOM (`#enroll-form`, `#enroll-token`, `#lp-email`,
  `#lp-login-btn`) is unproven at `e5b9ea163773`.

## c) Not started

- T12 `modules/telephony/telnyx-webhooks.py` split (seam design first).
- T13–T15 remaining Python splits (per plan TODO row: bridge, text-agent,
  voice-agent, `build_plan`, `mkMerge` chain).
- Plan §7 progress and TODO_LIST updates for this session (nothing from the
  sweep belongs to the plan; no row written).

## d) Totally fucked up / went wrong

- **I did not push the three current local commits** (ahead 4 at 18:15:
  `d91afe8`, `2d183e4`, `f0fabc3`, `f5dd77b`). They are a sibling
  session's in-flight split of `flake.nix` into `flake/{checks,devshell,
  pkgs,nixos}.nix` (1048 lines moved out in one daemon commit, then more
  edits minutes apart). Pushing a half-moved module set could break main's
  CI for everyone; this deviates from the standing "push after the daemon
  commits" rule on purpose. Owner call.
- **Two wasted browser E2E runs** under host load 200 and 65 (stalls at
  `ICE-PANEL-SHOWN` and `THEME-CHECK-DONE`). I knew `uptime` was 206 after
  the ladder and still let the retry fire at load 65. Should have waited
  for < 30 or read the driver traceback first: the traceback named line
  1138 (keypad click) and was available in run 1's log, which would have
  separated the real red from the load reds one run earlier.
- **Diagnosed from the marker, not the traceback, for three runs.** The
  stall message says "before ICE-PANEL-SHOWN", the actual failure was the
  DTMF click two steps earlier. AGENTS.md already says "diagnose from the
  error text, never from a narrative"; I violated it in spirit.
- `nix build .#pbx-lens` was a guessed attr name (rule 10 class, local
  and harmless: one failed command, no tree change).
- The sweep itself remains UNATTRIBUTED (who ran `nix flake update` is
  unknown) — the standing incident class, not caused by me, not solved.

## e) What we should improve

1. **Read the driver traceback before anything else** on an E2E red:
   `grep -n 'File "/etc/browser-e2e.py", line' <log>` gives the exact
   statement; the marker name is a 120 s window, not a location.
2. **Load gate for the browser E2E**: do not start below quiet; the
   documented flake signature is "different stall points under load", so
   one run at load < 30 beats three retries.
3. **The E2E's `wait_marker` diagnostics should print the driver
   traceback at the stall point**, not only island logs and console —
   the traceback only appears when the driver dies.
4. **Relock ladder should take a `--extra-suites` list** so a sweep with an
   auth-seam delta can include `telephony-passkey` and
   `telephony-webphone-sso-only` without hand-assembling the command.
5. **Lock sweep detection at commit time for the daemon lane**: lock-guard
   caught it only after the commit was on main; a pre-push or CI
   "unattributed lock move" job that pings immediately would shorten the
   window from hours to minutes (pma/go-commit guard is the owner lane).
6. **`flake.lock` writes need an executor identity** (nix wrapper logging
   `PPID`/cwd to the journal) — six-plus sweeps now without attribution.
7. **Sibling sessions should push or announce**: local-only daemon commits
   on `main` (ahead 4) are invisible to CI and block a clean "tip is green"
   statement.
8. **Gate 5 selector pre-check should be scripted**: my ad-hoc
   `git grep` loop over 40 selectors took one command; making it a
   `scripts/selector-precheck.sh <old> <new>` would make the runbook's
   "grep the upstream .templ sources BEFORE the browser suite" a one-liner.
9. **doc-counts discipline for every session**: the sibling added tests
   without healing two counts; the gate is correct, the habit is missing.

## f) Next (ranked)

1. Read the CI run for `15abce8` once it exists; if none appears in 30 min, check the Actions tab for a disabled workflow or run limit.
2. Run `nix build --no-eval-cache -L .#telephony-passkey` at `e5b9ea163773` (auth seam moved).
3. Decide on pushing the sibling's flake-split commits (`d91afe8..f5dd77b`).
4. Once the sibling's `flake/*.nix` split lands: per-check drvPath diff against the pre-split base (the T10 proof shape; `scripts/drvpath-baseline.sh` exists now, unread by me).
5. T12 seam design: enumerate `bridge.*` patched globals from `tests/test_telnyx_bridge.py`, classify env constants / caches / functions.
6. T12 splitter + render-equality script modeled on `session4/gates/T11/equality.py`.
7. T12 proof: `telephony-messaging` + `telephony-messaging-signature` VM suites (the file is run by path in `messaging.nix:161` and copied whole in `tests/messaging-signature.nix:53`).
8. T13 text-agent split; T14 voice-agent split; T15 `build_plan` / `mkMerge` chain (order per plan).
9. `scripts/relock-ladder.sh --extra-suites` (e) item 4.
10. `scripts/selector-precheck.sh` (e) item 8.
11. E2E stall diagnostics: print driver traceback (e) item 3.
12. Answer owner question 1 (`nix-ssh-config` in `TRACKED_INPUTS`); if yes, one-line change + self-test arm.
13. Answer owner question 3 (BuildFlow full per split vs once); if once: `buildflow --build-mode full --max-time 60m` after T15.
14. Replace the `LP-*`/`#lp-email` pre-check misses with a real check: `tests/passkey-e2e.py` selectors that are absent upstream at BOTH revs deserve a "why this is fine" comment or removal.
15. TODO_LIST: narrow the split row once T12 lands; plan §7 progress for T12–T15.
16. CHANGELOG: fold the sweep section's "Gates" bullet with the CI verdict once it exists (append, never rewrite).
17. AGENTS.md: add "E2E red → read `/etc/browser-e2e.py` traceback line first" to the hard-won list.
18. AGENTS.md: "gate 2 for pbx-lens: no package attr here; the lens check is the proof" so the next session does not guess.
19. Runbook gate-4 row: add `telephony-passkey` to the auth-seam clause (e) item 4's doc half.
20. Sweep attribution: owner lane; re-raise in the pma repo (already filed per `docs/status/2026-12-02_17-14_*pma*`).
21. `nix flake check` locally after the sibling's flake split stabilizes (the self-embedding checks will move; everything else must be byte-identical).
22. Re-run `python3 scripts/lock_guard.py` after any further sibling lock move.
23. Scrub check before the next history surgery: `scripts/scrub-check.sh --history --strict`.
24. Verify `checks.lock-guard` is green in CI, not only locally (it is the gate that failed for the sweep).
25. Stale `chore/flake-update-2026-09` branch on origin: delete (owner call, runbook mentions it).
26. `flake-update` bot toggle (Settings → Actions → General) still unset per AGENTS.md; one click makes the monthly PR lane alive.
27. After T12: docs/DOMAIN_LANGUAGE row for the bridge's module layout (if a new term appears).
28. FEATURES.md: the bridge row cites test counts by file; consider dropping per-file counts from prose so doc-counts has fewer sites to drift (owner call).
29. Re-verify the `--full-check` flag of the ladder against this session's manual run (I ran the full check by hand; the flag path is untested here).
30. Scratch hygiene: `session5/gates/sweep/` holds ~10 logs; note the path in the next status report (done) and prune `session4` if disk pressure.
31. Check whether the 10:43 report's three open questions are still the complete set before the next session boundary.
32. Pin the host-load lesson numerically in the runbook's gate-5 clause (red at 200, 65; green at 8 with the fix; cause separation needs the traceback).
33. Consider making the browser E2E a `checks` entry on a manual-dispatch workflow filter so a sweep cannot skip it silently (currently `legacyPackages`, run by hand).
34. Ladder gate 5 should auto-trigger when the upstream delta touches `internal/web` OR `internal/server/auth` (today: human reads the diff).
35. `scripts/drvpath-baseline.sh` (sibling): read it and reuse for T12–T15 Python splits if it generalizes to render equality; otherwise leave.
36. After T15: run `docs-gates` on the corpus (BuildFlow full does it; the 371 archived items are a ratchet, not this session's).
37. Lock-guard `TRACKED_INPUTS`: `nix-ssh-config` moved on 12-01 without a guard; fold in if owner says yes (dup of 12, keep for the count).
38. Sibling's `scripts/telnyx_reconcile.py` rewrite (+97/−36) landed without a CHANGELOG line; ask whether one is owed.
39. Re-read plan `docs/planning/2026-12-01_05-26_SUPERB-green-main-first-pareto-plan.md` §7 and strike T12–T15 rows as they land (annotate, never rewrite).
40. `gh run list` showed no run for a pushed tip: add "confirm a run exists for the pushed sha" to the push ritual.

## g) Questions I cannot derive

1. **Push the sibling's flake-split commits (`d91afe8..f5dd77b`, ahead 4)?** I held back because the split landed in pieces minutes apart and may be mid-flight; a broken `flake.nix` on main costs every session a red CI hour.
2. **T12 packaging: relative imports (tests rewritten) or a single file run by path (test patches untouched)?** This decides the seam design and cannot be read from the plan.
3. **Is the absence of a CI run for `15abce8` expected** (Actions quota, workflow disabled, or a sibling's push filter change)? If not, who looks at the Actions tab; I was told not to research beyond this session.

## Verdict lines for durable docs (already landed)

- CHANGELOG sweep section: LOCAL verdicts only; CI line to be appended.
- AGENTS.md keypad-sheet note: LOCAL.
- Nothing in this report claims CI for the swept pins.
