# Status report — 2026-12-09 01:59 CET — operator OIDC group-scope lockout (found, fixed, not yet deployed)

**Scope — what this report VERIFIED (all commands run this session, in this tree):**

- `scc 4.1.0` full-repo table (Python row reproduced verbatim; per-dir line split derived with `find` + `cat | wc -l`, exact match to 32,200)
- `pbx-artmann` host config read (`hosts/pbx/default.nix`, `facts.nix`, `pocket-id/desired.json`, `surface-health.nix`, `caddy-front.nix`) — operator surface, OIDC client/group wiring, authDomain
- This repo's OIDC code read line-by-line (`modules/telephony/oidc_session.py`, `packages/telephony-operator/api.py`, `packages/telephony-recordings-view/recordings_view.py`) + the fleet fact located in `pbx-artmann/docs/planning/archived/2026-10-12_12-11_SUPERB-pbx-sso-and-permission-system.md` (item 6, twice-corrected 2026-10-12)
- The fix, tests, and doc moves: `py_compile` OK; affected suites 55/55 OK; full discovery **679/679 OK** (130 s); `python3 scripts/doc_counts.py` RC=0 (679 = 679); `nix fmt` 0 changed; `ruff check` + `ruff format --check` clean on both touched Python files
- Git state at report time: HEAD `c1fec1d`; daemon commits `43fe5c4` (fix) and `22667dc` (tests) already **pushed** to origin/main (heuristic messages); `c1fec1d` (AGENTS.md + CHANGELOG.md) unpushed; tree clean, no stashes

**Scope — what this report did NOT verify:**

- The fix was **never proven against the REAL Pocket ID** — no live OIDC dance with the `groups` scope was performed (needs the deployed host or an interactive login). The efficacy proof is suite-green + the twice-corrected fleet fact, NOT an airtight origin verdict. The diagnosis (scope sent, member provisioned) is live-proven; the CURE is unit-proven only.
- No `nix flake check` / VM suite ran — Python-only change, cheap gates covered it; VM-realizing runs were deliberately skipped (~45 min, unrelated to the diff).
- The `pbx-history` / lens OIDC client (separate repo) was NOT audited for the same scope gap — suspicion recorded, unchecked.
- Nothing on pbx-artmann was modified, relocked, or deployed.

---

## a) FULLY DONE

1. **scc row decoded** — the pasted `Python 79 32,200 3,392 4,470 24,338 4,556` is `scc` output in column order Files/Lines/Blanks/Comments/**Code**/Complexity; the big number is code, not blanks (3,392 + 4,470 + 24,338 = 32,200). Per-dir split: `tests/` 37 files 17,633 lines; `modules/telephony/*.py` 23 files 7,009 (shipped services); `scripts/` 14 files 5,293 (CI gates); `packages/telephony-operator/` 5 files 2,265. Conversion verdict delivered: Go incrementally per the 2026-12-02 Python daemon policy; Zig no.
2. **`packages/telephony-operator/` explained** — read-model HTTP service + dashboard: `api.py` (892), `operator_esl.py` (89), `operator_readmodel.py` (377), `dialplan_sim.py` (530), `default.nix` packaging, webroot; two surfaces (`/api/*` operator, `/phone-api/*` per-extension); window-never-editor.
3. **pbx-artmann access map produced** — `https://pbx.artmann.tech/operator/`, native OIDC (authMode `oidc`, issuer `https://auth.larsartmann.cloud`, client `pbx-operator`, required group `pbx-operator`), loopback 8071, no htpasswd lane (retired 2026-10-28), `/phone-api/*` as the separate webphone lane.
4. **Root cause of `sso_error=group` identified and live-proven** — the authorize request carried `scope=openid profile email` (visible in the user's callback URL); Pocket ID emits the `groups` claim ONLY when the `groups` scope is requested (fleet fact, sso-dns lineage); the group gate at `oidc_session.py:248` then compared `pbx-operator` against an empty list. Membership itself was correct (`pbx-artmann/pocket-id/desired.json`: group `pbx-operator`, members `["lars"]`). A stack bug, not an account problem.
5. **Blast radius established before the fix** — both consumers of the shared manager are affected: operator (`api.py:240-248`) and recordings viewer (`recordings_view.py:113-122`); both fixed by the same one-place change.
6. **Test-blindness root cause identified** — the OIDC test peers (`test_operator_oidc.py` `_dance`, `_fake_urlopen`) emit `groups` unconditionally, so the fake IdP never mirrored Pocket ID's scope→claim gating; that is exactly why the 2026-10-28 native-OIDC flip passed every suite while the real surface was dead.
7. **Fix implemented** — `modules/telephony/oidc_session.py` `__init__`: when `required_group` is set and the scope does not already carry `groups`, append it. Explicit scopes are never duplicated. No option surface, no Nix change needed (fix flows through both packaged apps via the shared file).
8. **Two specs pin the real wire shape** (`tests/test_oidc_session.py`): `test_required_group_appends_groups_scope` (authorize URL carries `scope=openid+profile+email+groups`) and `test_explicit_groups_scope_is_not_duplicated` (count of `groups` in the URL is exactly 1).
9. **Same-window bookkeeping kept the gates green** — AGENTS.md test-count literal moved 677 → 679 with a dated history entry, and the CHANGELOG `### Fixed (2026-12-09 …)` entry drafted in the same edit batch as the literal move (the `checks.doc-counts` gate was caught RED mid-batch — 677 vs derived 679 — and healed before any commit of the report).
10. **Verification battery passed**: affected suites 55/55; full discovery 679/679 OK; doc-counts RC=0; `nix fmt` clean; ruff check + format clean; `py_compile` clean.

## b) PARTIALLY DONE

1. **The fix is landed but NOT deployed** — daemon pushed fix (`43fe5c4`) + tests (`22667dc`) to origin/main; `c1fec1d` (docs) unpushed at report time. pbx-artmann still pins `telephony.url = github:LarsArtmann/nix-international-telephony/3507464` — until its relock + deploy, `https://pbx.artmann.tech/operator/` still locks you out. No break-glass exists for native-OIDC surfaces; only unauth `curl http://127.0.0.1:8071/healthz` over ssh works meanwhile.
2. **Cure verification is unit-tier, not origin-tier** — the scope derivation is spec-pinned and the fleet fact is twice-corrected provenance, but no live dance against auth.larsartmann.cloud has happened. Per the proof-tier rule, the claim "login now works" may only be written into durable docs AFTER the deployed host proves it.
3. **`nix flake check` not run** — cheap gates green; the VM-realizing battery (incl. any suite that exercises the operator OIDC path in a VM) is pending and will run in CI on the next push regardless.
4. **Session context snapshot was stale on the test count** — loaded context said 675, the tree said 677; the gate caught the truth. Corrected to 679, but it is a reminder that loaded context must never be cited over a derived gate.

## c) NOT STARTED

1. **pbx-artmann relock + deploy** (input `3507464` → the fix rev; its own relock ritual; `cmd/deploy`).
2. **Live end-to-end OIDC verification** of the fix on the deployed host (the airtight origin verdict for "operator login works").
3. **pbx-lens (`pbx-history` client) groups-scope audit** — if the lens gates a group the same way, it has the same lockout; separate repo, separate owner lane.
4. **Mock-fidelity hardening of the OIDC test peers** — make the fake IdP emit `groups` only when the authorize URL carried the `groups` scope (would have caught this bug at test time in 2026-10).
5. **Go port of `packages/telephony-operator/`** — flagged in-session as the prime Go candidate; policy-gated on "a file that needs a rewrite"; not started.
6. **Interim break-glass design for native-OIDC surfaces** — nothing exists today that lets an operator in when the IdP/app OIDC pair misbehaves; not started.

## d) TOTALLY FUCKED UP

1. **The 2026-10-28 native-OIDC flip shipped a login that NEVER worked for group-gated surfaces — 42 days dead.** Every suite was green because the test IdP handed out `groups` for free; the first real login (today) was the first test. The recordings viewer is in the same boat. This is the issue-#5 class (features shipped dead behind green stubs) recurring at the OIDC layer: the "peer from captures" doctrine exists for wire stubs but the OIDC fake was transcribed from what the code _hoped_ the IdP sent.
2. **The error UX gave the user no chance to self-diagnose**: `sso_error=group` reads like "you are not in the group" while the actual state was "the app never asked for groups". A member, correctly provisioned, stared at a lie. (The typed-error design is fail-closed good; its DIAGNOSTIC content is bad.)
3. **In-session stumbles (small, honest):** two edits failed with "read the file first" because I edited AGENTS.md/CHANGELOG.md from grep output instead of viewing them first (recovered by viewing then editing); the full-suite background job reported "Failed" because the trailing `grep -c` exits 1 on zero matches — the suite itself was OK 679/679 (exit-code discipline caught it); an `xargs` pipeline was blocked under yolo mode and was rewritten without it.

## e) WHAT WE SHOULD IMPROVE

1. **Peer fidelity doctrine for OIDC fakes** (highest leverage): the fake IdP must gate claims on the request exactly like Pocket ID does — `groups` only when the `groups` scope was requested. One spec in the fake would have saved 42 days of a dead surface. This is the stub-provenance doctrine applied to an IdP peer.
2. **Make `sso_error=group` tell the truth**: include the requested scope and/or the group memberships the app actually received (username is safe; raw group lists are probably fine for an operator surface). "required group pbx-operator not in received groups (none — groups scope not requested)" turns a lockout into a five-minute fix.
3. **A real-wire OIDC contract fixture**: like `tests/fixtures/esl-auth-exchange.json`, capture a REAL Pocket ID authorize/callback/userinfo exchange and replay it in the suites (owner lane: requires a live dance to capture).
4. **Doc-literal discipline**: the count literal must move in the same batch as the test change — worked as designed today, but only because the gate is wired; keep it that way.
5. **Loaded-context distrust**: cite gates and trees, never the session snapshot (675-vs-677 near-miss).
6. **Deploy-lane readiness**: the stack fix → pbx-artmann relock → deploy → live verify loop should be one scripted ritual like `scripts/relock-ladder.sh`, so a lockout fix lands in minutes, not a manual dance.

## f) Up to 50 things we should get done next (brainstorm — most are ROADMAP fuel, routed honestly)

**Unblock lane (today):**

1. Relock pbx-artmann `telephony.url` to the fix rev (post-push) and deploy.
2. Live-verify the operator login end-to-end (real Pocket ID dance) — the origin verdict.
3. Live-verify the recordings viewer login on the same deploy (same bug, same fix).
4. ~~Push `c1fec1d` (docs commit) if the daemon has not by report-read time.~~ done at `c1fec1d`
5. Watch the next CI `nix flake check` run for the OIDC suites (`gh run view` with step timestamps; airtight verdict rule).

**Peer/UX fidelity lane:**
6. Harden the OIDC fake IdP: emit `groups` only when the authorize URL carried the `groups` scope.
7. Add a negative spec: required group + no groups scope requested → the fake now behaves like real Pocket ID (test would fail without the fix).
8. Enrich the `sso_error=group` page: requested scope + received groups (or an explicit "none received").
9. Log the received-scope/groups at the group-gate branch (server-side journald, operator-safe detail level).
10. Capture a real Pocket ID OIDC exchange into `tests/fixtures/` (owner lane: live dance) and replay it as the peer.
11. Wire a VM suite that dances the operator OIDC path against a scope-gating stub IdP (end-to-end in `nix flake check`, not just unit).
12. Audit `recordings_view.py`'s group-gate error page for the same diagnostic gap (it shares the manager, its page is separate).

**Sibling-surface suspicion lane:**
13. Audit pbx-lens's `pbx-history` OIDC login for the same groups-scope gap (its own repo).
14. Audit the webphone `oauth2` twin (`services.webphone.oauth2.*`) for scope/claim parity with its group assumptions.
15. Inventory EVERY client in `pbx-artmann/pocket-id/desired.json` that relies on a group claim and verify each one's requested scopes (pbx-operator, pbx-history, pbx-recordings, netbird, pbx-mail-*).
16. ~~Record the "groups scope must be requested" fleet fact in THIS repo's AGENTS.md (currently it lives only in pbx-artmann's archived plan) so the next OIDC consumer starts from truth.~~ done — AGENTS.md carries the fleet fact (2026-12-11)

**Doc/memory lane:**
17. ~~HARVEST this report's (f) list into `TODO_LIST.md` / `ROADMAP.md` (docs-health, on your word).~~ done (docs-health pass 2026-12-10)
18. ~~Add the mock-divergence lesson to `docs/lessons/` (the "green stubs, dead surface" OIDC variant).~~ done — docs/lessons/oidc-peers.md
19. ~~Update `docs/DOMAIN_LANGUAGE.md` if the operator OIDC surfaces get new vocabulary (e.g. "group gate", "scope-gated claim").~~ done — DOMAIN_LANGUAGE.md group gate / scope-gated claim / auth-functional probe

**Deploy/ops hardening lane:**
20. Design a break-glass for native-OIDC surfaces (loopback/allowlist bypass or an app-local operator account, time-boxed) so the next IdP-side bug does not lock the operator out for a deploy cycle.
21. Add a surface-health probe that can DISTINGUISH "app up" from "OIDC login functional" (e.g. a synthetic login against the stub IdP) — today only `/operator/healthz` is probed, which stayed green for 42 dead days.
22. Alarm on `sso_error=group` occurrences in the operator/recordings journals (a lockout signal nobody pages on today).
23. ~~Verify the daemon's pushed fix commit (`43fe5c4`) renders correctly on origin (heuristic message carries no verdict — the CHANGELOG entry must be the attribution; confirm it survived the push).~~ done — verified on origin/main (43fe5c4 is an ancestor; the CHANGELOG entry renders)

**Python→Go lane (policy-gated, from this session's scc discussion):**
24. Decide the Go-port order per the 2026-12-02 ruling: `modules/telephony` services first, operator API second.
25. Sketch the operator-API Go shape against the fleet HTTP stack (cqrs-htmx/httputil) — STACK.md-grade decision record before any code.
26. When the operator API needs its next rewrite-sized change, port that piece to Go INSTEAD of extending Python (the ruling's trigger).
27. Re-run `scc` after the port lands and update the Python-row baseline in docs. **→ routed to ROADMAP "Operator-API → Go port"**
28. ~~Keep `dialplan_sim.py` in Python until the operator API port forces the decision (it is offline tooling, lowest urgency).~~ **NOT-DO — ruling 2026-12-02 (issue #9), dialplan_sim.py stays Python until the operator-API port forces it.**

**Test-infrastructure lane:**
29. Grep the whole tree for other fake IdP/peers that emit claims unconditionally (same divergence class, different surface).
30. Extend the stub-provenance arm of `scripts/markers_check.py` to OIDC fakes (Capture:-style provenance for claim shapes) — proposal, needs your call.
31. Add an app-level scope assert in `test_operator_oidc.py` (the manager-level specs cover it; the app-level Location header could pin the full scope string too).
32. Consider pinning the recordings-view app-level dance against the scope-gating fake once it exists.

**CI/gate lane:**
33. Confirm `checks.doc-counts` stays green after the docs commit lands on CI. **→ routed to TODO_LIST "CI verdict for the OIDC scope fix"**
34. Re-derive the flake-check verdict for the fix rev when CI finishes (workflow-filter verdict rule: event + job list, not just "success").
35. If CI red: reproduce locally with `--no-eval-cache` before blaming the pin (eval-cache doctrine).

**Housekeeping lane (noticed, not acted):**
36. ~~`packages/telephony-operator/__pycache__/` exists in the working tree — ensure it stays gitignored (it is invisible to the flake tree only if ignored; verify).~~ done — git check-ignore confirms **pycache**/ is ignored
37. The `scc` HTML/Markdown totals (43.5k Markdown lines) dwarf code — a docs-census is ROADMAP fuel, not urgent. **→ routed to ROADMAP "Markdown corpus census"**
38. ~~The 2026-10-12 SSO plan is archived and carries the fleet fact — consider surfacing the fact into a live doc so archives stop being the only home for load-bearing truths (duplicates item 16's intent at the fleet level).~~ done — AGENTS.md + DOMAIN_LANGUAGE.md now carry the fact
39. `pbx-artmann` AGENTS.md: record that the operator/recordings lockout of 2026-12-09 was a stack-side scope bug (prevents a future "fix the IdP config" wild goose chase).
40. Verify `surface-health`'s operator probe kept paging correctly through the outage window (if it probed only `/operator/healthz`, it did NOT page — that is item 21's gap made real).

**Bigger arcs (ROADMAP fuel, mentioned in-session):**
41. ~~The Go/Zig question settled in-session (Go incremental, Zig no) — encode the verdict where the next session looks (AGENTS.md already carries the 2026-12-02 ruling; nothing new to write unless you accelerate).~~ **NOT-DO — AGENTS.md already carries the 2026-12-02 ruling.**
42. Operator API Go port architecture (items 24-28) as a ROADMAP row, not a TODO. **→ routed to ROADMAP "Operator-API → Go port"**
43. Evaluate whether `operator_esl.py`'s tiny ESL client should share the captured-ESL fixture contract from `tests/esl_capture.py` (it predates the capture fixtures).
44. Consider a change-log RSS/release note for the stack when consumer-visible fixes land (pbx-artmann's relock ritual would benefit from a diff summary).
45. Time-box: revisit the ASR/oauth2/CRM owner-gated webphone decisions only after the OIDC deploy lane closes (per the adoption audit's refresh rule).
46. When the deploy lands, refresh the webphone/lens adoption audits only if their surfaces changed (they did not this session — no refresh owed).
47. Re-run `nix flake check` locally once, post-deploy, to retire the "cheap gates only" caveat in this report.
48. Schedule the `docs/status/` archive ritual for this report once its items are all resolved (annotate → `git mv` to archived/ + MANIFEST row).
49. Verify nothing else consumed the default-scope manager between 2026-10-28 and today (grep git history for `OidcSessionManager(` introductions) — belt-and-braces that recordings/operator were the only two dead surfaces.
50. ~~Decide whether the scope-append behavior should become an explicit option (`operator.oidc.extraScopes`) or stay implicit in the manager — keep implicit unless a non-Pocket-ID IdP appears (no YAGNI option today).~~ **NOT-DO — keep implicit, no extraScopes option today.**

## g) Three questions I cannot figure out myself

1. **Did you ever sign in successfully to `/operator/` (or `/recordings/`) between the 2026-10-28 native-OIDC flip and today?** If yes, my "42 days dead" claim is wrong and something regressed more recently — only your lived experience can falsify it (host journals could help, but your memory is the primary source).
2. **Deploy now?** The fix is on origin/main; shall I run the pbx-artmann relock → deploy → live-verify loop immediately, or is it scheduled to ride other pending pbx-artmann work?
3. **Mock-fidelity scope**: may I harden the OIDC test peers to scope-gate claims (items 6-7) — and should that change live in this repo only, or does it also extend to pbx-artmann's `cmd/pocket-id-mock` (its lane)?

---

_Report by session 2026-12-09 01:59 CET. Verification-neutral daemon commits `43fe5c4`/`22667dc` carry the fix and tests on origin/main; the hand-authored attribution is the CHANGELOG `### Fixed (2026-12-09 …)` entry. No deploy, no relock, no live IdP dance has happened._
