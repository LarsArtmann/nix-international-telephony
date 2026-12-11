# Status report — 2026-12-11 05:38 CET — docs-health pass: living docs truthful, AGENTS pruned 33%, doc battery green

**Scope — what this report VERIFIED (commands run in this tree, this session):**

- `docs-gates run .` → **rc 0, 10/10 PASS** (freshness, audit-all, annotate, routing, cadence, stub, citations, stamps, vocabulary, agents), run at `be3d4a1`.
- `docs-gates freshness . --audit-all` → `13 report(s) replayed, 119 unharvested open item(s)` (open corpus only).
- `python3 tests/drift_alarm.py TODO_LIST.md FEATURES.md .` → rc 0 (`TODO_LIST rows agree with FEATURES.md, cite live paths only`).
- `python3 scripts/doc_counts.py` → rc 0 (`57 checks on x86_64-linux; 685 stdlib tests`; both literals match).
- `python3 scripts/markers_check.py docs/status/archived docs/planning/archived` → `130 files checked, 0 finding(s)`.
- `python3 scripts/rendering_audit.py --repo-root . <archived dirs>` → `130 files audited, 0 finding(s)`.
- `python3 scripts/lock_guard.py` → `PASS` (webphone + pbx-lens attributed); `python3 tests/changelog_headings.py CHANGELOG.md` → rc 0.
- `nix fmt` → `formatted 0 files (0 changed)`.
- `nix build --no-link` of `checks.x86_64-linux.{docs-drift,doc-counts,markers-check,rendering-audit,changelog-headings,archive-checklist}` → rc 0 (twice, before and after the AGENTS pass).
- `dprint fmt` on every touched living doc (`README.md`, `ROADMAP.md`, `TODO_LIST.md`, `FEATURES.md`, `AGENTS.md`, `docs/DOMAIN_LANGUAGE.md`, the two new lessons).
- Row gates on every archived file moved this session: `docs-gates rows --strict` and `rows --bare` rc 0 each.

**Scope — what this report did NOT verify:**

- **No VM suite ran** (`nix flake check` not executed). The change is markdown + `.docs-gates.json` only; VM-check derivations do not embed the flake source, so their drvPaths are unchanged, but that is an argument, not a run.
- **No CI run** was triggered or read. The working tree at `be3d4a1` plus this report's edits is what the gate runs describe; the daemon commits them (heuristic messages, so the report cites paths and exit codes instead of hashes).
- **Nothing was deployed**; the pbx-artmann `telephony.url` relock and the live Pocket ID verification remain owner work.
- **The OIDC fix's efficacy is still unit-proven only** (inherited caveat from the 2026-12-09 report — this session did not touch that lane's code).
- No `buildflow --build-mode full` run (docs-only change; its accepted-red families are recorded in `docs/lessons/inline-traps.md`).

---

## a) FULLY DONE

1. **README now sells what the stack ships.** Seven capability rows added (text agent, off-host backups, failure alerting, ring/push hooks, dynamic SIP directory, trunk profile, call detail records) and twelve option groups added to the tour (`textagent.*`, `messaging.*`, `backups.*`/`alerts.*`, `pbx-lens.*`, `directory.mode`, `trunkProfilePort`, `cdr.enable`, `ringhook.*`, `webphone.push/asr/crm`, `voicemail.*`, `state.*`). Evidence: `README.md` (26 table rows, verified against `nix eval .#nixosConfigurations.pbx.config.services.telephony --apply builtins.attrNames`, 40 option groups).
2. **README's stale inventories refreshed:** `tests/` now lists the real suite set (50+ files incl. agent, lens, messaging-signature, passkey, noreg-gateway*, webphone-sso-only, theme-e2e), the `flake/` split is documented, `scripts/` names the real gate scripts, and `treefmt (nixfmt + statix + deadnix + prettier)` replaces the wrong two-program claim.
3. **`FEATURES.md` gained the text agent** (previously absent from BOTH living docs) + a `DISABLED` legend entry with three honest shipped-dark rows (push, ASR, CRM facades) + a stdlib-suite row naming what the 685 tests cover. Wrong pre-commit row healed (statix/deadnix are treefmt programs, not hooks).
4. **`ROADMAP.md` pruned of shipped work:** fax raw idea (receive + webphone feed ship), push seam (facade + ringhook ship), ASR "facade pending" (ships dark), the lock-drift check (shipped as `checks.lock-guard` + commit-msg hook), and two struck "done" bullets. Three new bullets: operator-API Go port order (with the `scc`/baseline follow-up), OIDC lockout resilience, Markdown corpus census.
5. **The 2026-12-09 report harvested:** 12 new TODO rows (Blocked/High/Medium/Low) and 15 inline verdicts applied with `docs-health/assets/annotate.go prose` (push commit, fleet fact, docs pass, lesson, DOMAIN_LANGUAGE, origin render, routed items, decisions).
6. **The doc battery was driven green across all ten gates** at 13 live reports — audit-all was being measured over ALL 128 snapshots (506 phantom "unharvested" items from closed history); it now runs `audit_corpus: "unarchived"` with a measured ratchet pin (117 → 122 → **119**). Creating THIS report takes the live count to 16, so `cadence` is RED again until two more snapshots pass the archive gates (see d7).
   → corrected later the same session: three snapshots were annotated and archived
   (2026-12-01 15:23, 2026-12-02 07:38, 2026-12-02 10:43), so `cadence` is GREEN at
   13 live reports and `docs-gates run .` passes 10/10; `audit_max` stays 119 (the
   measured count) and the count arm is now a native check (`checks.docs-cadence`).
7. **Three snapshots archived for real** (2026-11-29 07-10, 2026-12-01 05-10, 2026-12-01 05-23): each had every item struck or routed, a `> **Live remainder:**` banner, and the `rows --strict`/`--bare` gates passed BEFORE `git mv`. Live reports: 18 → 15 before this report. **Two further archives (2026-12-02 07-38 and 10-43) were attempted on the row gates alone and REVERTED — see d7.**
8. **New memory landed:** `docs/lessons/oidc-peers.md` (a test peer must be no more permissive than the wire), `docs/lessons/nix-flake-visibility.md` (eval-cache traps, drvPath proofs, mkForce precedence), `docs/lessons/inline-traps.md` (the full trap set), the Pocket ID `groups`-scope fact in AGENTS.md, and three DOMAIN_LANGUAGE terms (group gate, scope-gated claim, auth-functional probe).
9. **A malformed DOMAIN_LANGUAGE row repaired** (an unescaped `|` inside `<timestamp> | <raw body>` had split the webhook-signature cell and dropped its "Where used" column).
10. **AGENTS.md cut 62 KB → 29 KB (901 → 444 lines) with no knowledge loss:** experiment narrative moved verbatim to the new lessons files, the trap wall replaced by a 17-bullet digest, adoption-audit status/BuildFlow history/sweep forensics/relock story distilled to enduring rules. Stale claims fixed: the formatter-mangled intro sentence, an orphaned clause 26 lines from its bullet, `plainSuites` (lives in `flake/checks.nix`, not `flake.nix`), the pre-commit hook list, and stale in-bullet counts (`pytest 647`, `47/47`).
11. **The dprint table trap recorded** in AGENTS.md Conventions (its markdown formatter rewrites a table to the header's column count and silently drops overflow cells).
12. **CHANGELOG updated** in the same window: one `### Changed (2026-12-11 …)` section covering the README/FEATURES/ROADMAP/AGENTS work, the harvest, the archive ritual, the pin change and the new lessons.

## b) PARTIALLY DONE

1. **AGENTS.md is 29 KB — inside the "acceptable" band (15-30 KB), not the 5-15 KB sweet spot.** The remaining 15 KB is the sharpest-traps digest itself. Pushing further means making the digest on-demand too; done (rule distillation) but a taste call is open.
2. **The audit-all ratchet is pinned at the measured 119, not drained.** The items are the twelve older live reports' §f lists; the drain job exists as the "Pre-review status snapshots" TODO row (4h, re-verify each item then `→ done`). Pin = debt acknowledgement, not a pass.
3. **README is 32 KB** and its options tour restates `options/*.nix` descriptions by hand; three of the tour bullets were already stale this session. Nothing derives it.
4. **`FEATURES.md` is 173 KB of single-line table rows** (102 rows). It is accurate now, but the monolith is expensive to load and the diff noise is enormous; a per-concern split is unstarted.
5. **The OIDC lane's harvest is documentation-deep only.** The 12 rows are actionable, but no code/test work from that lane shipped this session (items 5-11 of that report remain open), and the 2026-12-09 report itself is still a live file with 35 open §f items (`freshness` passes only because the actionable ones now token-match TODO rows).
6. **The archive ritual this repo actually has is now provable but undocumented as such:** five files moved with banner + row gates; the global memory (crush-config AGENTS.md) still describes a `docs/status/README.md` "Live reports" table, an `archived/MANIFEST.md` and a `status-archive-consistent` flake check — **none of the three exist in this repo** (verified: `find docs -iname '*manifest*'` empty, no such check attr, and no status README ever existed in git history). That memory is read-only (nix store install), so the correction must land in the crush-config repo.
7. **`docs/DOMAIN_LANGUAGE.md` stamps gate scans one file and one file only** — the other living docs carry no verification stamps; adding them was not attempted.
8. **`.gitignore`'d `packages/telephony-operator/__pycache__/`** verified ignored (item 36 of the source report) but the sibling `modules/telephony/__pycache__/` was not checked.

## c) NOT STARTED

1. **Wire the docs battery into CI.** `ci.yml` runs `nix flake check`; the ten doc gates run only ad hoc/BuildFlow. A `checks.docs-gates` (or a CI step) is not written — so a future session can re-rot the living docs with a green CI.
2. **A rendering/table-integrity gate for LIVING docs.** `rendering_audit.py` and `markers_check.py` only scan `docs/status/archived` and `docs/planning/archived`; the AGENTS mangled sentence and the DOMAIN_LANGUAGE broken row both lived in always-loaded files and no gate saw them.
3. **Derive the README options tour** from the module (a generated option-reference dump is already a ROADMAP raw idea).
4. **Split `FEATURES.md`** per concern (module / web client / packaging / hosts / operations).
5. **Annotate + archive the twelve remaining older live reports** (2026-11-27 round-1/round-2 and the 12-03 sessions; mostly 0 markers today).
6. **Verify the OIDC fix against the real Pocket ID** (owner lane: deploy).
7. **The `refresh` backfill recipe for pbx-lens** and its `/api/ops` freshness arm (moved to FEATURES/TODO pointers this session; no work started).
8. **The Go port of the operator API** (ROADMAP bullet only; policy ruling exists).

## d) TOTALLY FUCKED UP!

1. **A formatter silently corrupted AGENTS.md's intro sentence, and nothing noticed.** "system prompt + API key as runtime files" had become "system prompt" + a bullet list starting "- API key …", so the sentence read as a truncated list. It sat in the always-loaded context for an unknown number of sessions. No gate covers living-doc markdown integrity — this is the real defect, not the typo.
2. **dprint destroyed three TODO rows mid-session and I only caught it because a gate went red.** Rows appended without their leading newline merged into the previous row; dprint reformatted each table to the header's column count and dropped the overflow cells (the CI-verdict row, the pbx-artmann relock row, the OIDC-diagnostics row). Restored and re-verified, but the mechanism is unfixed: the next table edit repeats it.
3. **audit-all was scoped wrong and produced a 506-item phantom backlog.** The pin had been ratcheting (111 → 117) against a number that mostly counted closed history the docs-health skill forbids opening. Any session reading that red would have "harvested" archived snapshots — the opposite of the ritual.
4. **The docs-gates pin was a paper trail, not a signal.** `.docs-gates.json` carried `annotate_max: 43` and `audit_max: 117` with no recorded derivation; when the corpus moved, the gate's own remedy ("harvest or annotate, then re-pin") had no owner. It now records the measured count (119) in the lesson; a future sweep can still inflate it unnoticed.
5. **Routed verdicts do NOT exempt an item from the freshness gate** — the gate matched an item's own appended `→ routed …` text as fresh tokens and still reported it unharvested until a TODO row carried two rare tokens on one line. That mechanism (token quorum, generic-token drop at DF≥8) is documented in the docs-health skill, but the _routed-arrow non-exemption_ cost three rounds of re-pinning here and is nowhere written down.
6. **I archived two snapshots that were not archive-ready, and the row gates said they were.** `docs-gates rows --strict` and `rows --bare` passed on the 2026-12-02 07-38 and 10-43 reports, so both were `git mv`'d with banners — then `scripts/markers_check.py` reported **25 unmarked scoped §f items in EACH** (prose plan items: "Read CI run and record the verdict", "T11 operator split", "Next webphone tag: refresh the deep-dive", …). The row gates only classify TABLES; prose items are the marker gate's domain. Both files were `git mv`'d back and are byte-identical to HEAD again (verified with `git diff`), and the three-gate rule is now written into AGENTS.md — but the session shipped a wrong archive decision because it trusted two of the three gates.
7. **Cross-repo memory lies about this repo's archive ritual** (crush-config AGENTS.md: manifest file, status README table, `status-archive-consistent` check — none exist). An agent following that memory will "verify" files that are absent, and the fix is outside this repo.

## e) WHAT WE SHOULD IMPROVE!

1. **Gate living-doc markdown, not just archived markdown.** Extend `rendering_audit.py` (or add a table-sanity arm to `tests/drift_alarm.py`) to the living docs: pipe-count consistency per table block, no truncated sentences (a paragraph line ending in a preposition followed by a blank line + bullet), no orphaned clauses. Cost: ~1h; it would have caught both defects above.
2. **Make dprint run in pre-commit with a post-format table check** (or run `dprint check` in the doc gate). The formatter is a cooperating rewriter; the completeness gate must run on BOTH sides of it (house rule already written for archived files — extend it to living docs).
3. **Wire the ten-gate battery into `checks`.** One `runCommand` wrapping `docs-gates run .` would make CI the gate; today the ritual depends on a session remembering to run it.
4. **Derive counts and lists instead of hand-maintaining them.** The README tour, the FEATURES suite list and the AGENTS command block each restate code; the two that have a standing gate (`doc-counts`, `docs-drift`) stayed true, the ones that did not (tour, suite list) drifted.
5. **Script the status-report → HARVEST loop.** This report's (f) list must reach TODO/ROADMAP or it is entombed; a `scripts/harvest.py` that pre-flights the freshness gate against a candidate row set would remove the manual guessing about rare tokens.
6. **Record the docs-gates semantics where the next session looks.** `audit_corpus`, the ratchet rule, the DF≥8 generic-token drop, and the "routed arrow does not exempt" fact now live in `docs/lessons/inline-traps.md`; keep them there and stop re-deriving.
7. **Treat the daemon as a collaborator, not a nuisance:** commit hashes cited in reports are heuristic and unpinnable; cite `git rev-parse --short HEAD` at report time (done here) and prefer file paths + gate exit codes as evidence.
8. **Split big living docs once they pass ~30 KB.** FEATURES at 173 KB is next; a per-concern split with an index keeps the inventory greppable and the diffs readable.

## f) Up to 50 things we should get done next

**Docs gates in CI (highest leverage):**

1. Wire `docs-gates run .` into the flake `checks` (or a CI step) so the battery cannot rot — M, Quality/Cleanup. **→ open (owner dependency decision) — TODO row `docs-gates adoption`; the count arm is native today as `checks.docs-cadence`**
2. ~~Add a living-doc rendering/table-integrity arm to `scripts/rendering_audit.py` or `tests/drift_alarm.py` — M, Quality.~~ done — landed in `tests/drift_alarm.py` (orphaned row, header-width mismatch) and wired through `checks.docs-drift`
3. ~~Run `dprint check` over the living docs inside the same gate, after formatting — S, Quality.~~ **NOT-DO — dprint fetches its WASM plugins over the network, so it cannot run inside a hermetic flake check; the new table-integrity arm covers the damage class.**
4. ~~Add a table pipe-count self-test to `scripts/rendering_audit.py --self-test` (the dprint drop class) — S, Quality.~~ done — four self-test cases in `tests/drift_alarm.py` (well-formed, escaped pipe, blank-line split, overflow cell) — in drift_alarm, not rendering_audit

**The existing TODO queue (already rowed; do not re-mint):**

5. (repo: pbx-artmann) Relock `telephony.url` at the fix rev post-push and deploy, then live-verify both native-OIDC logins — S, Deploy.
6. CI verdict for the OIDC scope fix: read the next `nix flake check` run's OIDC suites with step timestamps and confirm `checks.doc-counts` — M, Verification.
7. Peer fidelity: gate the OIDC fake IdP on the authorize scope + the negative spec + sweep other claim-emitting fakes — S, Bug/Quality.
8. VM suite: a scope-gating stub IdP dances the operator OIDC path end-to-end — M, Test.
9. App-level scope assert in `test_operator_oidc.py` — S, Test.
10. OIDC diagnostic surfaces: log the received scope/groups at the group-gate branch (journald, operator-safe) and enrich the `sso_error=group` page — S, Feature.
11. (repo: webphone) Capture a real Pocket ID exchange into `tests/fixtures/` and replay it — M, Test (owner lane).
12. Sibling OIDC audits: pbx-history, the webphone `oauth2` twin, every group-claim client — M, Audit.
13. Alarm on `sso_error=group` in the operator/recordings journals — S, Ops.
14. Verify the surface-health operator probe paged through the 2026-12-09 window — S, Ops.
15. Pre-review status snapshots: re-verify and close the older live reports — L (4h), Documentation.

**Drain + ratchet:**

16. Annotate the twelve remaining older live reports (2026-11-27 round-1/2, 2026-12-03 sessions) item by item, then archive with the banner + row gates — L, Documentation. **→ open — TODO row `Archive the twelve older live snapshots`; three landed 2026-12-11, nine remain**
17. After the drain, ratchet `audit_max` down to the new measured count (never up) — S, Cleanup. **→ open — TODO row `Re-measure the docs-gates pins`; the count rose to 121 as living-doc growth demoted tokens below the quorum, so the ratchet waits for the drain**
18. Re-measure `annotate_max` and record its derivation in `.docs-gates.json` (or delete the key) — S, Cleanup. **→ open — same TODO row (`annotate_max` 43, derivation unrecorded)**

**Living-doc shape:**

19. Split `FEATURES.md` (173 KB) per concern with an index — L, Documentation.
20. Derive the README options tour from the module (generated option dump) — M, Documentation.
21. Keep the docs-gates semantics (`audit_corpus`, the ratchet rule, the token quorum, the routed-arrow non-exemption) in `docs/lessons/inline-traps.md` — S, Documentation.
22. Add verification stamps to `README.md`/`FEATURES.md` external-claim clusters (Telnyx, Gemini, SIP.js prices/versions) — S, Documentation.

**AGENTS / memory:**

23. Decide whether the 17-bullet digest stays inline or moves on-demand (owner taste) — S, Documentation.
24. Add a lesson-file index row for each new trap file to `docs/lessons`-aware tooling (or `docs/research/README.md`-style index) — S, Documentation.
25. Land the archive-ritual correction in the crush-config repo (manifest/README/check do not exist here) — S, cross-repo (memory).

**Test/infra (from the same session's observations):**

26. `checks.docs-gates` derivations will embed `${self}`; document the drvPath expectation in the check comment — S, Cleanup.
27. `markers_check`/`rendering_audit` stub-provenance: extend to OIDC fakes (`Capture:` lines) — proposal already in the source report; needs an owner call — M, Test.
28. Add a `scripts/harvest.py` pre-flight that reports which candidate rows would satisfy the freshness token quorum — M, Tooling.
29. Re-run `scc` after any Python port lands and update the Python-row baseline — M, Documentation.
30. Keep `dialplan_sim.py` in Python until the operator-API port forces the decision — decided (issue #9).

**ROADMAP fuel (brainstorm; not rowed):**

31. Operator-API Go port architecture and order (ruling 2026-12-02) <!-- fresh:skip: ROADMAP fuel -->
32. OIDC lockout resilience: break-glass, auth-functional probe, error-page alarm <!-- fresh:skip: ROADMAP fuel -->
33. Markdown corpus census (43.5k lines) and a doc-class prune decision <!-- fresh:skip: ROADMAP fuel -->
34. Machine-readable repo surface (`llms.txt` / option + suite index) <!-- fresh:skip: ROADMAP fuel -->
35. Docs-gate machinery: per-file verdict-count timelines, decrease-list caps <!-- fresh:skip: ROADMAP fuel -->

## g) Three questions I cannot figure out myself

1. **Deploy the OIDC fix now?** The pbx-artmann relock → deploy → live Pocket ID verification is the only thing that turns the 2026-12-09 cure from "unit-proven" into an origin verdict. I have no host/Pocket-ID access, and the deployment repo is a different lane — is now the window, or does it ride other pending pbx-artmann work?
2. **How much of the remaining archive debt do you want paid?** Twelve older live reports need item-by-item re-verification before they can be archived (~4h), which would let `audit_max` ratchet from 119 toward zero. Alternatively the pin stays as the accepted steady state and the freshness gate keeps guarding only the newest report. Which is it?
3. **Is the 29 KB AGENTS with a sharpest-traps digest the taste you want,** or should the full trap set live inline again (62 KB) now that it is distilled and deduplicated? The guide scores the split higher; the repo's culture has historically valued the inline wall.
