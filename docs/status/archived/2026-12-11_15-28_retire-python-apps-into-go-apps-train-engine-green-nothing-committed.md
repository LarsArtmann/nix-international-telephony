# Status report — 2026-12-11 15:28 CET — retire the two Python apps into the Go apps: dialplan engine green, recordings browser written with three red web guards, CLI and six phases not started, nothing committed

Train: `telephony-recordings-view` + `telephony-operator` (Python, stack repo) are
merged into pbx-lens and webphone as Go + templ. Plan:
`docs/planning/2026-12-11_01-40_SUPERB-retire-python-apps-into-go-apps-pareto-plan.md`
(16 tasks, decision table, out-of-scope list). This report covers the whole train
across four repos and lives beside the plan in the daemon-free stack worktree.

**Scope — what this report VERIFIED (every line is a command run in this session; times CET):**

- Session resumed 04:22 (`uptime`: load 75.58 / 74.32 / 73.81 on 32 cores); report time `date` = 2026-12-11 15:28 CET.
- `GOEXPERIMENT=jsonv2 go test -count=1 -v ./internal/dialplan/` (pbx-lens worktree): **RC=0, 37 top-level tests + 25 subtests PASS, 0 FAIL** (`~/.cache/go-apps-merge/dp-test-v.log`, 0.016 s). Run again after the last edit: `ok github.com/larsartmann/pbx-lens/internal/dialplan`.
- `go vet ./internal/dialplan/`: RC=0 after the final restructure. `gofmt -l internal/dialplan`: clean.
- `golangci-lint run ./internal/dialplan/` with the **system** binary 2.15.0 over the repo `.golangci.yml` (NOT the dev-shell pin): pass 1 = 23 issues; pass 2 = **2 issues, both `wsl_v5` whitespace** (`engine_test.go:491`, `time.go:136`). Not zero.
- `go test -count=1 ./internal/web/` (pbx-lens worktree, 15:34): **RC=1, 3 failing tests** — `TestSkipBodyCachingCoversTheRouteTable` (caching_test.go:228: "found 20 literal patterns, want 17"), `TestGoldenPages` (9 page goldens: calls, calls_filtered_empty, search, search_transcript, dashboard, segments, detail, detail_q, ops), `TestTailwindCorpusMatchesPinnedVersion` (corpus stamped v1.27.2 vs go.mod v1.28.0; loginpage v4.18.0 vs v4.19.1). Log: `~/.cache/go-apps-merge/web-test.log`. No recordings-named test and no route-table, templ-sync or trailing-slash test is in the FAIL list.
- `grep -n "—"` over the new sources: one em dash in a comment (`internal/web/recordings_browser.go:195`); `recordings.templ:19` page title `"Recordings — pbx-lens"` (the existing page-title convention) and `recordings.templ:64` a literal `—` dash cell.
- `gofmt -l`: `internal/web/recordings_browser_test.go` is NOT formatted.
- Two library facts probed instead of assumed: `encoding/xml` `,any,attr` captures every attribute when no named attribute field exists and only the unconsumed ones otherwise (scratch program `~/.cache/go-apps-merge/scratch/xmlattr.go`); `go-error-family` v0.12.0 API read from the module cache (constructors, `Classified`, `Error.Message()`, `HandleError` exit mapping: Rejection 1, Corruption 65, Transient 75, Infrastructure 69).
- `grep "<condition"` over `modules/freeswitch.nix` (stack main checkout, `c32e5c4`): the generator emits `wday`/`hour` attributes only, `break="on-true"`/`"never"` only, no anti-actions.
- The Python simulator's instant parser probed (Python 3.14.10, `packages/telephony-operator/dialplan_sim.py` `_when_from_args`): `0000-01-01T00:00` accepted (year 0, wday 7), `2026-03-02T10:00\n` accepted, `2026-03-02T1:00` rejected. The Go engine rejects all three (appendix rows 13 and 14).
- Git state at report time, all work **uncommitted**: worktree HEADs lens `6abf32c` (`go-apps-merge/operator-surfaces`, 13 files: 3,167 insertions / 4 deletions), phone `32d0a659` (`go-apps-merge/native-phone-api`, clean), stack `335594a` (`go-apps-merge/retire-python-apps`, only the plan file untracked), deploy `f5f276ec` (`go-apps-merge/operator-surfaces`, clean). Mains have moved since the bases: pbx-lens `834a125` (+14), webphone `803c6f49` (+28), stack `c32e5c4` (+27), pbx-artmann `c0f6c59f` (+6). Main stack checkout: `git status --short` empty, `git stash list` empty.
- Size of the new Go code (`wc -l`): `internal/dialplan` 2,419 lines (tests 957), recordings browser 717 lines (handler 265, templ 128, tests 324).

**Scope — what this report did NOT verify:**

- The **pinned** linters: the dev-shell `golangci-lint`, `art-dupl` (the local binary reports version `dev`, not the CI pin `93432fd`, so `scripts/check-dedup-gate.sh` refused to give a verdict — RC=1 by design), `cqrs-lint`, `scripts/verify-all.sh`, `buildflow`. None ran.
- pbx-lens docs gates (`check-docs-counts.sh`, `check-doc-links.sh`, `check-doc-test-claims.sh`, `check-agents-budget.sh`, `check-nolint-ledger.sh`), `nix build`, `go test -race`, `go mod tidy -diff`: none ran.
- **The stack's 12 `dialplan-sim` lanes have NOT been run against the Go engine** — the CLI does not exist yet. "The lanes keep passing" rests on reading the generator's condition shapes, not on a run.
- The FreeSWITCH semantics the Go engine added over the Python one (anti-actions, partial collection, case-insensitive `break`) come from my reading of mod_dialplan_xml, not from its source or a live PBX in this session.
- `TestTailwindCorpusMatchesPinnedVersion` was not rerun at the worktree base; "unrelated" follows from file scope only (my diff touches neither go.mod nor the corpus).
- webphone and pbx-artmann: nothing read, built or run this session. Everything the plan says about them is the previous session's research.
- No VM suite, no `nix flake check`, no CI run, no commit, no push, no deploy — in any of the four repos.
- This file was not passed through a markdown formatter (no prettier on PATH); the stack's treefmt covers nix + the operator webroot only.

---

## a) FULLY DONE

Complete relative to their definition, verified by a command above. Nothing here is committed (harness rule: no commit without the word "commit"; the worktrees have no daemon).

1. **Research, decision and plan for the whole train** — one-home-per-capability table (recordings browser → pbx-lens `/recordings`; operator Calls → lens `/`; operator SMS → webphone Admin; operator Health → lens `/ops`; simulator → lens `/simulate` + `pbx-lens simulate`; phone API → webphone native `/phone-api`), 16-task plan, out-of-scope list. Evidence: the plan file in the stack worktree (written 01:40, previous session).
2. **Dialplan simulator engine, ported to Go** — new package `internal/dialplan` (`load.go`, `time.go`, `simulate.go`, `outcome.go`). Loads the generated dialplan directory, flattens conditions, evaluates field/regex and time conditions, follows transfers, interprets `set`, `answer`, `sleep`, `pre_answer`, `ring_ready`, `record_session`, `transfer`, `bridge`, `voicemail`, `rxfax`, `ivr`, `hangup`, `echo`, `conference`, `curl`, `park`. Sealed sum types `Outcome` (10 kinds), `Target` (3), `TraceEntry` (3) with JSON exactly in the Python shapes. Evidence: `go test` RC=0 (37 + 25), `go vet` RC=0, JSON golden test byte-exact (including the unescaped `<dialed>` placeholder and `"box": null`).
3. **All 15 specs of the retired `tests/test_dialplan_sim.py` ported** — same fixture XML, same instants (Monday 10:00 / 20:00), same verdicts, in 13 test functions (three same-verdict specs share one). Plus 24 further top-level tests in `engine_test.go` (anti-actions, partial collection, seven break rules, honest refusals, transfer bound, action readers, entry context and inbound DIDs, JSON contract, time ranges).
4. **No `//nolint` in the dialplan package** — no package-level variables, so no ledger row is needed.

## b) PARTIALLY DONE

1. **Dialplan engine close-out** — works: tests and vet green. Open: 2 `wsl_v5` blank-line findings; the pinned golangci-lint and the art-dupl zero-group gate have not seen the package (16 similar three-line `MarshalJSONTo` methods are the likely duplication candidates); year 0000 is rejected where Python accepts it (appendix row 14) and nobody decided that. Blocker: none. Effort: S. → done at `42acc15` (lint clean); the year-0000 deviation is still undecided → open — f50
2. **Recordings browser (plan task 1)** — code written (previous session), three red web guards today: → done at `9ccb431`
   - `TestSkipBodyCachingCoversTheRouteTable`: my three `/recordings` mounts raised the literal pattern count 17 → 20 and the guard still wants 17. Mine; fix the guard so it counts and checks the new routes. Effort: S. → done at `9ccb431` (23 patterns at `b91f63b`)
   - `TestGoldenPages`: 9 pages differ because the nav gained the Recordings link. Expected; regenerate once, after adding the Simulate link too, and review the diff. Effort: S. → done at `9ccb431`
   - `TestTailwindCorpusMatchesPinnedVersion`: not mine by file scope (see scope block). → passes in the suite run of 2026-12-18; not this train's file
   - Also open: `recordings_browser_test.go` not gofmt-clean; `recordingsContentTypes` needs `//nolint:gochecknoglobals` plus a row in `docs/nolint-ledger.md`, or better a function; em dash in the comment at `recordings_browser.go:195`; the literal `—` dash cells should be `utils/format.StringOrDash` (adoption-map rule); the previous session's summary said "only golden pages fail", which was wrong. Effort: S. → done at `9ccb431` (StringOrDash, no nolint, no em dash)
3. **CLI `pbx-lens simulate` (plan task 3)** — designed, no file written: `flag.NewFlagSet("simulate")`, flags `--dest` (required), `--context`, `--when`, repeatable `--var NAME=VALUE`, `--ivr-input`, `--json`, `--no-default-vars`, default `toll_allow=domestic,local,international`; errors through `fatal()` (What/Why/Fix templates to register for `lens.cli.missing_dest` and the four `lens.dialplan.*` codes). One constraint found: Go's `flag` package stops at the first positional argument, so the stack's lanes must call it flags-first (`pbx-lens simulate --dest 2000 --when … dialplan`). One decision open: Python printed raw JSON for "other" outcomes and the stack pins `'"type": "echo"'` and `'"room": "room"'` on that; I lean to human-readable lines (`=> echo test`, `=> conference room`) and re-pinning. Effort: M. → done at `19e576a`; the report and the input rules moved to `internal/dialplan` at `da9d7ed`; the stack re-pin is f38
4. **Plan progress log** — had only the 01:40 entry until this report; one entry appended now. → superseded — the 04-54 train report is the progress log from here
5. **Phase tracking** — the todo list was not refreshed during the session; refreshed with this report. → done at the 04-54 train report

## c) NOT STARTED

| Task | What is planned | Why not started | Priority |
| --- | --- | --- | --- |
| 4 | Health package: narrow ESL status probe (two fixed command shapes), sofia/gateway parsers, unit states, certificate expiry, `pbxhealth` view model → done at `ede9fd1`, `31ad4a6`, `7c69eec`, `8582924` | Sequential order: simulator first | High |
| 4 | `/ops` health cards, `/frag/pbx-health`, `/api/pbx-health` → done at `b91f63b` | Depends on the package | High |
| 5 | `/simulate` page (templ form → server-rendered result, `/api/simulate` JSON) → done at `b91f63b`; `/api/simulate` → Won't implement — the page renders JSON on `json=on` and the verb answers `-json` | Depends on the CLI-less engine seam in `web.Options` | High |
| 6 | Serve flags `-dialplan-dir`, `-esl-password-file`, `-units`, `-tls-cert-file` → done at `b91f63b` (six flags) | Depends on 4 and 5 | High |
| 6 | pbx-lens docs and gates (FEATURES, DOMAIN_LANGUAGE, CHANGELOG, AGENTS within 219 lines, docs gates, lint, race, nix build) → docs done at `4ec9b7f`; the pinned gates → open — running in this train | Last per repo | High |
| 7–10 | webphone: `phone_api` config block, native `internal/pbx` source (ESL, voicemail DB, CDR CSV, audio), native `/phone-api/*` handlers replacing the proxy, docs, error registry, gates → open — the webphone phase, next in the train | Independent repo; serial single-agent order put it after the lens | High |
| 11–14 | Stack: prove-before-lock, relock, module switch, deletion of both Python apps and six test suites, VM-suite rewrites, doc counts, hosts → open — waits for both Go repos to land | Depends on both Go repos landing first | High |
| 15 | pbx-artmann: drop operator and recordings wiring, obsolete IdP clients, health probes → lens → open — the last repo of the train | Depends on the stack | Medium |
| 16 | Land all four branches, read CI verdicts, annotate + archive the plan → open — commit authority granted 2026-12-18; landing stays with the owner | Blocked on commit authority (question 1) | High |

Not started is 13 of 16 plan tasks. The scope was not unrealistic at planning time, but the pace was: see d3.

## d) TOTALLY FUCKED UP

1. **Everything is uncommitted, in a cache directory, for 14 hours.** 13 files in `~/.cache/go-apps-merge/lens` and the plan file in `~/.cache/go-apps-merge/stack` exist in no commit. Severity: no user impact; one careless `rm -rf ~/.cache/go-apps-merge` loses the session's work. Root cause: harness rule "never commit unless the user says commit" plus my choice to wait for the whole train. Mitigation: none in place. Fix: commit on the feature branches (question 1).
2. **The lens worktree is not green and therefore not committable as is** — three red web tests (b2). Severity: blocks the first commit. Root cause: the skip-list guard was never run after the mounts were added. Mitigation: three small fixes.
3. **Pace.** Zero of 16 plan tasks fully done and two nearly done, 13 h 48 min after the plan was written (01:40 → 15:28), and the previous session died from length mid-package. Root cause: single-agent serial work on a four-repo train under a very strict linter (23 findings on the first lint pass, two rounds), plus heavy reasoning per step. Mitigation: none yet. Real fix in e2.
4. **The mains moved under the train**: webphone +28, stack +27, pbx-lens +14, pbx-artmann +6 commits. The webphone `/phone-api` seam and the stack wiring the plan cites by line number may have changed. Severity: rebase conflicts at landing, stale references in the plan. Mitigation: rebase and re-read the seam before phase 5 and phase 7.
5. **Unvalidated engine semantics.** I changed the simulator's behaviour against the Python one in three observable ways (anti-actions run; actions collected before a failing condition are kept; `break` is case-insensitive). I believe each matches FreeSWITCH, but none was checked against its source or a live PBX. If the partial-collection reading is wrong, hand-written dialplans report a different matched set than before. Severity: low for the stack (the generator never emits those shapes), medium for trust in the tool. Mitigation: run the 12 lanes; state the deviation in the docs; keep the old behaviour only if a live probe disproves mine.
6. **The text contract of the simulator CLI is undecided** while a CI check pins it (`flake/checks.nix:601-641`). Changing it silently would turn the stack check red for the wrong reason. Mitigation: decide before writing the CLI (b3).

## e) WHAT WE SHOULD IMPROVE

1. **Commit per green slice, not per train.** Impact: removes d1 entirely. Fix: get commit authority once, then commit on the feature branch the moment a slice is green; landing into `main` stays a separate, explicit step.
2. **Parallelize with subagents.** Impact: the train has three independent slices (webphone phone API, lens health package, lens CLI) that one agent does serially. Fix: up to four in flight on `zai/glm-5.3-flash` (owner directive 2026-11-28), each in its own worktree, each report diffed against the base before trusting it (the 2026-11-29 slice rule).
3. **Lint the first file before writing the rest.** Impact: two lint rounds over six files. Fix: `golangci-lint run` + `golangci-lint fmt` on the skeleton first; then follow the shapes that passed (`new(expr)` for pointers, `strings.SplitSeq`, no interface returns, state struct instead of `(*T, error)` pairs).
4. **Read each new file once before the first compile.** Impact: junk lines (`var _ = strconv.Quote`, an unreachable `os.Getenv` block) reached the vet output. Fix: one self-review pass per file.
5. **Record port deviations where they are decided.** Impact: fourteen behaviour differences from the Python simulator exist only in this report, and one of them (year 0000) was an unverified assumption until a probe at report time disproved it. Fix: a "Differences from the Python simulator" table in the pbx-lens docs, written with the code, each row backed by a probe or a source line.
6. **Prefer no package-level variables over `//nolint:gochecknoglobals`.** Impact: every nolint needs a ledger row (`scripts/check-nolint-ledger.sh`, matched by file basename). Fix: turn `recordingsContentTypes` into a function, as the dialplan package already does.
7. **Check the templ-components adoption map before writing a templ table.** Impact: a literal `—` cell hand-rolls what `utils/format.StringOrDash` provides. Fix: use it.
8. **Settle the em-dash rule against house style once.** Page titles in pbx-lens are `"Page — pbx-lens"`; my authoring rule bans em dashes in source. Fix: titles follow the product convention, comments use parentheses; write that down.
9. **Write the plan progress entry at every phase boundary.** Impact: the previous session ended without one; only its handoff text carried the state. Fix: one line per phase, plus a short status report per session.
10. **Run the cheap gates the moment a route is added.** Impact: the skip-list guard went unnoticed for a whole session. Fix: `go test ./internal/web/` after every mount, before moving on.
11. **Extract the event-socket client now, not at the third consumer.** Two independent ~120-line clients with the same auth framing are about to be written in one train (lens status probe, webphone phone API). Writing both in one train is the cheapest moment for one small shared module; the plan says "extract when a third appears". Fix: decide before phase 2 and phase 5 start.
12. **Heavy gates need a quiet host.** `poll-gate.sh` waits for a 15-minute load below 40; the host sat at 75. Fix: run `uptime` first, schedule VM-realizing gates for quiet windows, keep to cheap gates otherwise.
13. **Plan format.** The plan is Markdown although the pareto-planning skill prescribes an HTML brief. Fix: upgrade it or record the deviation as deliberate in the plan header.
14. **Map simulator load failures honestly in the web layer.** `Load` answers a missing dialplan directory with a Rejection (an input error for the CLI); on `/simulate` that would blame the operator for a server-side flag. Fix: the page must answer 503 for load failures and 400 only for bad destination and bad instant.

## f) Next tasks (ranked: dependency order first, then impact)

| # | Task | Impact | Effort | Category |
| --- | --- | --- | --- | --- |
| 1 | Fix the two `wsl_v5` findings (`internal/dialplan/engine_test.go:491`, `time.go:136`) → done at `42acc15` | Medium | S | Quality |
| 2 | Fix `TestSkipBodyCachingCoversTheRouteTable` for the three `/recordings` mounts (17 → 20, check the skip list) → done at `9ccb431` | Critical | S | Bug |
| 3 | `golangci-lint fmt` on `recordings_browser_test.go`; replace the em dash in `recordings_browser.go:195` → done at `9ccb431` | Medium | S | Quality |
| 4 | Make `recordingsContentTypes` a function (no nolint, no ledger row); use `utils/format.StringOrDash` for dash cells → done at `9ccb431` | Medium | S | Quality |
| 5 | Add the Simulate nav link in `calls.templ` `navLinks()`; `templ fmt`; `go tool templ generate ./internal/web/` → done at `b91f63b` | High | S | Feature |
| 6 | Regenerate the page goldens once (`go test -update ./internal/web/ -run TestGoldenPages`), review the diff line by line → done at `b91f63b` (nine regenerated, five new) | High | S | Quality |
| 7 | Run the pinned gates in `nix develop`: `golangci-lint run ./...`, `scripts/check-dedup-gate.sh`, `cqrs-lint .` → open — running in this train (`nix run .#lint`, `.#test`) | High | M | Quality |
| 8 | Decide the simulate text contract (human-readable lines + re-pin, or Python's JSON fallback lines) → decided — human-readable lines; the re-pin is row 38 | High | S | Decision |
| 9 | Write `cmd/pbx-lens/simulate.go` (flags, default variables, `ParseWhen`, text + JSON output, `fatal()` on errors) → done at `19e576a` | Critical | M | Feature |
| 10 | Write `cmd/pbx-lens/simulate_test.go` (text lanes, JSON lane, input errors, flag parsing) → done at `19e576a`, `5c18f03` | Critical | S | Feature |
| 11 | Register What/Why/Fix templates for `lens.cli.missing_dest` and the four `lens.dialplan.*` codes in `cli_messages.go`; extend the message test → done at `19e576a`; the messages test `da9d7ed` | Medium | S | Feature |
| 12 | Add `simulate` to the subcommand map and `usage()` in `cmd/pbx-lens/main.go` → done at `19e576a` | Critical | S | Feature |
| 13 | Document the JSON contract and the "Differences from the Python simulator" table in pbx-lens docs → open — the differences table is not written | High | S | Documentation |
| 14 | Write `internal/pbxhealth`: ESL client limited to `sofia status` and `sofia status gateway <name>`, replayed against the stack's captured `esl-auth-exchange.json` → done at `ede9fd1`, `4492728` | Critical | L | Feature |
| 15 | Write the sofia profile and gateway parsers with tests over real `sofia status` text → done at `31ad4a6` | Critical | M | Feature |
| 16 | Write the unit-state probe (`systemctl is-active` with a fixed argv, no shell) and the certificate `NotAfter` reader → done at `7c69eec` | High | M | Feature |
| 17 | Add `web.Options` fields and the serve flags `-dialplan-dir`, `-esl-password-file`, `-units`, `-tls-cert-file`; thread them through `internal/serve/serve.go` → done at `b91f63b` | Critical | M | Feature |
| 18 | Add the `/ops` health cards, `/frag/pbx-health` polled region and `/api/pbx-health` (503 when unwired); route-table rows, goldens → done at `b91f63b` | Critical | L | Feature |
| 19 | Add the `/simulate` page and `/api/simulate` (400 for input errors, 503 for load failures); route-table rows, goldens → done at `b91f63b` (the page, `json=on`); `/api/simulate` → Won't implement | Critical | L | Feature |
| 20 | pbx-lens docs: FEATURES.md, DOMAIN_LANGUAGE.md, CHANGELOG.md, AGENTS.md (≤ 219 lines), `docs/http-stack.md` → done at `4ec9b7f` (http-stack.md untouched) | High | M | Documentation |
| 21 | pbx-lens docs gates: `check-docs-counts.sh`, `check-doc-links.sh`, `check-doc-test-claims.sh`, `check-agents-budget.sh`, `check-nolint-ledger.sh` → open — five docs gates green on 2026-12-18; the rest ride row 7 | High | S | Quality |
| 22 | pbx-lens full gates: `go test -race ./...`, `go mod tidy -diff`, `nix build`, `scripts/verify-all.sh` → open — riding row 7 | High | M | Quality |
| 23 | Commit pbx-lens in narrative commits (recordings; simulator engine + CLI; health; docs) → done at `42acc15` … `4ec9b7f` (fourteen narrative commits) | Critical | S | Cleanup |
| 24 | webphone: rebase onto main (+28) and re-read the `/phone-api` seam (`internal/pbx/client.go`, `platform/proxy.go`) → open — the webphone phase | Critical | M | Cleanup |
| 25 | webphone: `phone_api` config block replacing `phone_api_url` (all-or-nothing, fail-closed at boot) + tests → open — the webphone phase | Critical | M | Feature |
| 26 | webphone: ESL client with three fixed command shapes (`user_data`, `vm_read`, `vm_delete`) → open — the webphone phase | Critical | L | Feature |
| 27 | webphone: voicemail store reader (read-only SQLite) with the operator API's exact query → open — the webphone phase | High | M | Feature |
| 28 | webphone: CDR CSV reader (13- and 18-field templates, newest first, filters before limit/offset, formula-injection neutralization) → open — the webphone phase | High | M | Feature |
| 29 | webphone: recording audio opener with path containment and Range → open — the webphone phase | High | S | Feature |
| 30 | webphone: native `/phone-api/*` handlers (five routes, byte-identical wire shapes), session-gated and owner-scoped, replacing `ProxyPhoneAPI` → open — the webphone phase | Critical | L | Feature |
| 31 | webphone: keep every caller on the seam (login proof, panels, actions, reports, admin, config.js flag, app wiring) and the `voicemail` SSE nudge → open — the webphone phase | Critical | M | Feature |
| 32 | webphone: port `proxy_test.go` and the voicemail wire-contract pins to the native handlers → open — the webphone phase | Critical | L | Feature |
| 33 | webphone: error registry refresh, `TestAppWiresEveryServerDep`, route table, package depth budgets → open — the webphone phase | High | S | Quality |
| 34 | webphone: `nix fmt`, pre-push gates, `buildflow`, `nix build .#webphone`, smoke script → open — the webphone phase | High | M | Quality |
| 35 | webphone: docs (AGENTS, CHANGELOG, error contract, privilege note) and the narrative commit → open — the webphone phase | High | S | Documentation |
| 36 | Stack: rebase onto main (+27) and re-verify every line reference in the plan → open — the stack and pbx-artmann phases, after the Go repos land | High | M | Cleanup |
| 37 | Stack: prove-before-lock both candidate revs, then the hand-authored `relock:` commit (old → new revs) → open — the stack and pbx-artmann phases, after the Go repos land | Critical | M | Feature |
| 38 | Stack: point `dialplan-sim` at the lens package, reorder the 12 lanes flags-first, re-pin the fallback lines → open — the stack and pbx-artmann phases, after the Go repos land | Critical | S | Feature |
| 39 | Stack: webphone `phone_api` settings (read-only bind, `telephony-fs` group, ESL credential) and lens flags in `lens.nix` → open — the stack and pbx-artmann phases, after the Go repos land | Critical | L | Feature |
| 40 | Stack: delete both Python packages, `oidc_session.py`, their units, options, htpasswd, nginx routes and check/devshell/lychee references; clean the assertions → open — the stack and pbx-artmann phases, after the Go repos land | Critical | L | Cleanup |
| 41 | Stack: rewrite `tests/operator.nix` into a phone-API VM suite against webphone; extend `tests/lens.nix` (recordings, health, simulate); retire `tests/native-oidc-recordings.nix` → open — the stack and pbx-artmann phases, after the Go repos land | Critical | L | Feature |
| 42 | Stack: adjust `tests/pbx.nix`, `tests/webphone.nix`, `tests/browser.nix`, `tests/eval.nix` arms; delete the six Python suites (109 tests) and the JS harness → open — the stack and pbx-artmann phases, after the Go repos land | High | L | Cleanup |
| 43 | Stack: doc counts in the same edit batch (AGENTS.md `685` literal, FEATURES.md `57 flake checks`, per-suite claims), `markers_check.py`, `drift_alarm.py`, `nix fmt` → open — the stack and pbx-artmann phases, after the Go repos land | High | M | Documentation |
| 44 | Stack: demo and prod hosts, README, FEATURES, AGENTS, DOMAIN_LANGUAGE, runbooks, deploy and security docs, CHANGELOG → open — the stack and pbx-artmann phases, after the Go repos land | High | L | Documentation |
| 45 | Stack: `nix flake check` in a quiet window and the CI verdict (`gh run view`) → open — the stack and pbx-artmann phases, after the Go repos land | Critical | L | Quality |
| 46 | pbx-artmann: drop operator and recordings blocks, obsolete IdP clients and groups, health probes → lens; relock; `gates-contract.nix` → open — the stack and pbx-artmann phases, after the Go repos land | High | M | Feature |
| 47 | Land all four branches (fast-forward each main), read the CI verdicts, annotate and archive the plan → open — the stack and pbx-artmann phases, after the Go repos land | Critical | M | Cleanup |
| 48 | Harvest this section into the stack `TODO_LIST.md` without citing this snapshot as evidence (`drift_alarm.py`) → open — harvest into the stack TODO_LIST.md when the webphone phase starts | Medium | S | Documentation |
| 49 | Decide on one shared event-socket module before phases 2 and 5 both write a client → decided — two clients in two repos; the plan's extract-at-third-consumer rule stands (lens: `ede9fd1`) | Medium | M | Decision |
| 50 | Add the dialplan deviations to the live-PBX checklist: one A/B probe (Python simulator vs Go engine vs real call) on a hand-written dialplan → open — the live-PBX checklist | Medium | M | Quality |

## g) Questions I cannot answer myself

1. **May I commit and land?** Nothing is committed (d1). The four feature branches live in daemon-free worktrees, so no daemon will pick them up either. Do you want me to commit on the feature branches as each slice turns green and fast-forward the four `main`s when the train is green, or commit on the branches only and leave landing to you? → answered 2026-12-18 — commit and push on the branches granted; landing stays with the owner
2. **What happens to `https://pbx.artmann.tech/recordings/` and the operator window after the cut?** Today they live on the PBX host with their own OIDC clients (`pbx-recordings`, `pbx-operator`). After the train the browser is `https://lens.artmann.tech/recordings` behind the lens login (client `pbx-history`, one local seat). I cannot see who uses these surfaces besides you: keep the old URLs as redirects to the lens, admit the `pbx-recordings` and `pbx-operator` groups in the lens, or accept the move? → answered 2026-12-18 — redirects are fine if needed
3. **Is the operator's SMS tab allowed to disappear from the operator surface?** The plan routes it to webphone Admin (the cross-line inbox) and gives the lens no message reader. If the SMS tab must stay under the operator's own login, the lens needs a message read model, which is explicitly out of scope today. → open — the owner has not answered

---

## Appendix: differences from the Python simulator

Everything the Go engine does differently from `packages/telephony-operator/dialplan_sim.py`.
None of the 15 ported specs and none of the JSON shapes change; the text contract of the CLI is still open (b3).

| # | Case | Python simulator | Go engine | Why |
| --- | --- | --- | --- | --- |
| 1 | A failing condition carries an anti-action | Refuses ("anti-action conditions are not supported") | Collects the anti-action, then the break rule applies | The engine runs anti-actions |
| 2 | Actions collected before a failing on-false condition | Discarded; the extension counts as not matched | Kept; the extension applies with what it collected | The engine applies an extension that holds any action |
| 3 | `break` value | Exact match | Case-insensitive | The engine compares without case |
| 4 | A time attribute the simulator does not read (`year`, `yday`, `week`, `mweek`, `minute-of-day`, `hour12`, `mipm`, `time-of-day`, `tz`) | Silently ignored | Refused when the condition is evaluated | Never a silent wrong answer |
| 5 | Unreadable time range (`hour=">9"`) | Traceback (ValueError) | Refused with a dialplan error | |
| 6 | Invalid regular expression | Traceback (re.error) | Refused when the condition is evaluated | |
| 7 | `transfer` with empty data | Traceback (IndexError) | Reported outcome: a transfer names no destination | |
| 8 | `voicemail` with empty data | Traceback (IndexError) | Refused with a dialplan error | |
| 9 | `unknown` outcome | In the code, unreachable | Removed | Unreachable states are not modelled |
| 10 | `variables` JSON key order | Insertion order | Sorted | encoding/json |
| 11 | CLI exit code on error | 2 | Family mapping (Rejection 1, Corruption 65) | pbx-lens CLI contract; CLI not written yet |
| 12 | Missing dialplan directory or no XML under it | DialplanError | Rejection (an input error) | A wrong path is operator input |
| 13 | A trailing newline after the instant | Accepted | Rejected | The shape is strict |
| 14 | Year 0000 | Accepted (Python 3.14.10, probed) | Rejected | Nobody decided this; settle it in the close-out (accept like Python, or keep rejecting and say so) |

---

Not done after the report: the harvest of section f into `TODO_LIST.md` (item 48) — waiting for instructions.
