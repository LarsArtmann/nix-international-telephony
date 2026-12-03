# Status 2026-12-03 05:35 — three service splits landed and proven locally, main CI red on a sibling's eval arm, one changelog wording edit uncommitted

> Point-in-time snapshot. Session 5, second half (resumed 19:00 from the
> 18:15 report). Scope: this run only. Proof tiers per AGENTS.md: LOCAL,
> CI, SESSION-PROOF.

## a) Fully done

| Item                                                                                                                                                                                                                 | Verdict     | Tier       |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- | ---------- |
| CI verdict for the sweep commit `15abce8`: run `46927803442`, four jobs green (flake check, marker arms, stdlib suites, aarch64 boot), browser E2E skipped by design; CHANGELOG sweep section appended               | done        | CI         |
| Push question dissolved: the daemon had already pushed the sibling's flake-split commits and the 18:15 report (0 ahead after fetch)                                                                                  | done        | —          |
| `telephony-passkey` at webphone `e5b9ea163773`                                                                                                                                                                       | RC=0, 105 s | LOCAL      |
| T12 `voice-agent.py` split: entry 1,331 → 584 lines + `voice_agent_{config,audio,gemini,esl,turns}.py`; `agent.nix` runs the entry from one store dir (`agentLib`)                                                   | done        | LOCAL + VM |
| T13 `text-agent.py` split: entry 2,320 → 615 lines + nine `text_agent_*.py` siblings (`config, state, reader, gemini, outbound, lens, esl, briefing, review`); `textagent.nix` (`textAgentLib`)                      | done        | LOCAL + VM |
| T14 `telnyx-webhooks.py` split: entry 2,183 → 1,690 lines + `telnyx_bridge_{tables,trust,payload}.py`; `messaging.nix` (`bridgeLib`); `tests/messaging-signature.nix` copies the four files to `/etc` for the signer | done        | LOCAL + VM |
| Proof script landed: `scripts/split_equality.py` (per-statement AST equality + entry surface + suite-reach arms; control run without siblings fails as it must)                                                      | done        | LOCAL      |
| AST proof: voice agent 27/27 statements (22 moved), text agent 56/56 (51 moved), bridge 156/156 (74 moved); every `module.X` the suites name still resolves (17, 21, 66)                                             | pass        | LOCAL      |
| stdlib: `test_voice_agent`+`_e2e` 87, `test_text_agent` 107, `test_telnyx_bridge` 203, full discovery 652                                                                                                            | green       | LOCAL      |
| VM suites at the split: `telephony-agent`, `telephony-textagent`, `telephony-messaging`, `telephony-messaging-signature`                                                                                             | green       | LOCAL      |
| `nix fmt`, `nix flake check --no-build`, `doc-counts`, `docs-drift`, `markers-check` (127 files, 0 findings)                                                                                                         | green       | LOCAL      |
| CHANGELOG section "the three service splits", TODO_LIST splits row rewritten, AGENTS.md split-pattern note (patch-scope rule)                                                                                        | done        | —          |
| Pushed `74ac65d..7d3fdc7`                                                                                                                                                                                            | done        | —          |

## b) Partially done

- **T14 is the patch-constrained split, not the six-module one the plan
  names.** The suite assigns or patches thirty names on the entry module
  (seventeen settings such as `LOG_FILE`, `WHATSAPP_FROMS`; thirteen
  collaborators such as `fetch_media`, `bridge_log`, `HTTP_TIMEOUT`), so
  the HTTP, media-fetch, forward and handler paths stay in the entry.
  Moving them needs the suite's patches retargeted: owner decision.
- **Full `nix flake check --keep-going`**: 63 derivations checked, one
  red: `telephony-eval`, arm `operator.port is not followed by every
  consumer` (the sibling session's new arm in `tests/eval.nix`; it
  compares strings of the operator unit, nginx vhosts and webphone
  settings, none of which this run touches). Not proven at the pre-split
  base, so "not mine" is a reasoning claim, not a run.

## c) Not started

- T15 `build_plan` split: descoped by the 2026-12-02 ruling in the
  TODO_LIST row (`scripts/telnyx_reconcile.py` out of scope; also a
  sibling-owned file).
- T16 webphone settings `//`-chain into `lib.mkMerge`, T17–T19, T21–T24,
  T26, T27 of the plan.

## d) Totally fucked up

- **Main is CI-red at `7d3fdc7`** (run `46962726908`): `nix flake check`
  fails on the sibling's `operator.port` eval arm; the new
  `notify-failure` job fails on purpose because `ALERT_WEBHOOK` is unset;
  the `green` tag did not move. I pushed knowing the arm was red locally
  (the standing rule is "push after the daemon commits"). Three green
  jobs beside it.
- **The first `telephony-agent` VM run failed by my hand**: `install` of
  several store paths keeps the hash prefix, so the entry was not at
  `${agentLib}/voice-agent.py`. Caught by the VM suite, fixed with a
  rename loop, re-run green.
- **About an hour lost to splitter bugs** (placeholder ordering, a
  missing docstring quote, a list key that collapsed two entry sections,
  a regex that dropped underscore names, an 88-column detour). Each was
  caught by a gate before landing, but the tooling was written in a
  hurry.
- **A first T14 spec shipped a `config` sibling and a `log` sibling and
  failed 186 of 203 bridge tests** before I enumerated the names the
  suite REBINDS (my first scan only looked at `patch(...)` forms).
  Both files were removed again.
- **One CHANGELOG wording edit is uncommitted** (the `operator.port`
  attribution sentence): the daemon did not pick up a staged-only change
  for 15+ minutes; unstaged at 05:00, still uncommitted at writing.

## e) What we should improve

- Retarget the bridge suite's thirty rebinds at the module that reads
  each name; then the HTTP, media and forward paths can leave the entry.
- Stop running `ruff` with ad-hoc `--select` flags in scratch dirs; run
  the project config only.
- Make the daemon commit staged-only changes (it appears to commit only
  when the worktree is dirty).
- The plan's "six modules" labels for T12–T14 were never grounded in the
  files; the seams come from the files (section rules for the agents,
  rebind analysis for the bridge).
- `tests/messaging-signature.nix` now copies four files by hand; a
  single `environment.etc."telnyx-bridge-lib".source = bridgeLib` would
  be one line if the lib were reachable from the suite.

## f) Next (ranked)

1. Fix or land the sibling's `operator.port` arm so main is green again.
2. Set `ALERT_WEBHOOK` (owner) or the notify job fails on every red run.
3. Commit + push the open CHANGELOG wording edit; confirm the `green`
   tag moves on the next all-green push.
4. Owner decision: retarget the bridge suite's rebinds (unlocks the real
   bridge split).
5. T16 webphone settings `//`-chain into `lib.mkMerge`.
6. Expose `bridgeLib` to the signature suite (one etc entry).
7. Add `scripts/split_equality.py` self-test arm to `checks`.
8. BuildFlow full run on the split tree (`build_mode: full --max-time 60m`).
9. vulture pass: re-export `# noqa: F401` lines in the three entries.
10. mypy on the eight new sibling modules.
11. T17 runtime-file types, `scrapeJobs` submodule, `nullOr` sentinels.
12. T18 CDR rows for calls cancelled while ringing (live host).
13. T19 re-verify the 18 archived snapshots.
14. T21 review scorecard with commit refs.
15. T22 sweep executor hunt (instrument `nix flake update`).
16. T23 FEATURES and DOMAIN_LANGUAGE rows for the named shapes.
17. T24 upstream note to webphone: anonymous redirect hides the styled 404.
18. T26 vulture, shfmt, shellcheck, jscpd, lychee triage.
19. T27 per the plan.
20. `nix-ssh-config` into `lock_guard.py` `TRACKED_INPUTS` (owner answer pending).
21. Update `docs/DOMAIN_LANGUAGE.md` with "entry" / "sibling module" for the split services.
22. Note in `docs/ops-runbook.md`: a deployed host now carries three lib dirs; restart semantics unchanged.
23. Archive this report once its items are harvested into TODO_LIST.
24. Re-run the browser E2E on the next webphone relock only (not needed for this run: markup untouched).
25. Check whether the sibling's `tests/eval.nix` arm and `options/operator.nix` are finished before touching them.

## g) Questions I cannot answer myself

1. Bridge: may I retarget the suite's thirty rebinds (seventeen
   assignments, thirteen patches) at the module that reads each name, so
   the HTTP, media and forward paths can leave the entry? It edits
   ~60 test lines and is the only way to get the bridge below ~900 lines.
2. Main is red on the sibling's `operator.port` arm: is that work
   finished and broken, or still in flight? Should I fix it or leave it
   to that session?
3. `ALERT_WEBHOOK`: will you set it, or should the notify job go back to
   a no-op while it is unset?
