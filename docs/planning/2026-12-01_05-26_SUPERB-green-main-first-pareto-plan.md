# SUPERB: green-main-first Pareto plan (2026-12-01 05:26)

> Point-in-time snapshot of `TODO_LIST.md` at commit `62da8b0` plus the
> two open lanes the 2026-12-01 status reports named. The living source
> is `TODO_LIST.md`; when a task here is done, delete it there and here
> by annotation, never rewrite.

## 0. Errata (what was stale or already done)

- Round-1 finding 37 (one-home URL defaults, shared ESL env), 42 (rest)
  and 50 (BuildFlow, comments, mypy, bandit) are DONE (CHANGELOG
  "closing the round", 2026-11-29): no TODO row existed, none added.
- The "Webphone relock gate 5" item is DONE (LOCAL green 2026-12-01).
- Finding 39 is HALF done: `ipv4Cidr`/`e164` named once; strictness open.
- Main's tip is red in CI (run 46566598717): a sibling session's
  `messaging.whatsapp.did` to `dids` rename is half landed
  (`tests/eval.nix` still sets `did`). That is not in TODO_LIST.md; it
  is task T01 here.

## 1. The one lane that is not ours

Thirteen TODO rows are `BLOCKED` on the owner (deployment close-out, DID
re-purchase, key rotation, signature default, ASR/CRM go-live, sops,
branch-protection, history residual, gitconfig landmine, upstream nixpkgs
lane, pma hook gating, fspbx trial, alert fire-drill). They are listed in
section 6 so the plan covers 100 percent; none is scheduled.

## 2. Pareto breakdown

### 1 percent that delivers 51 percent

A green, pushed, CI-proven main. Everything else is unproven while the
tip is red. That is ONE option rename finished, one push, one CI read.

- T01 finish the `whatsapp.did` to `dids` rename (eval fixture + suites)
- T02 push and read the CI run for the closing pass
- T03 whole-suite `nix flake check` verdict

### 4 percent that delivers 64 percent

The 1 percent plus the cheap proofs that stop regressions the review
found: tests that pin behaviour, strict types, a clean full pipeline.

- T04 operator.js node-level harness (race gate, banners, stale data)
- T05 verify and add round-1 finding 46's named test cases
- T06 strict `ipv4Cidr` (octet ≤ 255, prefix ≤ 32) and extension-number type
- T07 clean BuildFlow full run (fmt + counts healed before)
- T08 dprint the twelve markdown files
- T09 `nix-ssh-config` pin: bump before the 90-day gate (about 2026-12-22)

### 20 percent that delivers 80 percent

The 4 percent plus the structural work: each split removes a file size
the review called a defect class.

- T10 to T15 the six structural splits (one session each)
- T16 webphone settings `//`-chain into `lib.mkMerge`
- T17 runtime-file types, `scrapeJobs` submodule, `nullOr` sentinels
- T18 CDR rows for calls cancelled while ringing (live host)
- T19 re-verify the 18 archived snapshots (708 items, 4 h)

### The other 20 percent to 100 percent

- T20 `telephony-operator` RC=1 under load above 100: find the cause
- T21 derive the review scorecard from the 50 findings with commit refs
- T22 sweep executor hunt (instrument `nix flake update`)
- T23 FEATURES and DOMAIN_LANGUAGE rows for the named shapes
- T24 upstream note to webphone: the anonymous redirect hides the styled 404
- T25 `docs-gates --audit-all`: establish whether the 377 predate the round
- T26 vulture, shfmt, shellcheck, jscpd, lychee findings triage
- T27 archive the four round-1/round-2 status reports (after T01 to T03)
- Section 6: the owner-blocked rows.

## 3. Execution graph

```mermaid
flowchart TD
  T01[T01 finish whatsapp rename] --> T02[T02 push, read CI]
  T02 --> T03[T03 full flake check]
  T03 --> T07[T07 clean BuildFlow full]
  T03 --> T27[T27 archive status reports]
  T05[T05 finding-46 tests] --> T03
  T06[T06 strict types] --> T03
  T17[T17 runtime-file, scrapeJobs, nullOr] --> T06
  T04[T04 operator.js harness] --> T18[T18 CDR cancel rows, live host]
  T08[T08 dprint markdown] --> T07
  T09[T09 nix-ssh-config pin] --> T02
  T10[T10 split options.nix] --> T11[T11 split api.py]
  T11 --> T12[T12 split voice-agent.py]
  T12 --> T13[T13 split text-agent.py]
  T13 --> T14[T14 split telnyx-webhooks.py]
  T14 --> T15[T15 split build_plan]
  T10 --> T16[T16 mkMerge settings]
  T03 --> T10
  T19[T19 re-verify snapshots] --> T27
  T20[T20 operator RC=1] --> T07
  T21[T21 derive scorecard] --> T27
  T22[T22 sweep hunt] -. owner .-> T01
  T23[T23 doc rows] --> T08
  T24[T24 upstream note] --> T02
  T25[T25 audit-all ratchet] --> T19
  T26[T26 lint triage] --> T07
```

## 4. Comprehensive plan (30 to 100 minutes each, sorted by impact, effort, customer value)

| #   | Task                                                                                                                                                            | Impact   | Effort  | Customer value                                                          | Depends on        | Proof of done                                  |
| --- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------- | ------- | ----------------------------------------------------------------------- | ----------------- | ---------------------------------------------- |
| T01 | Finish the `whatsapp.did` to `dids` rename: `tests/eval.nix` two fixtures, the messaging VM suites, the bridge test's assertion string, AGENTS/FEATURES wording | Critical | 30 min  | Main's CI turns green; every later proof rides on it                    | owner answer g1   | CI run at the new tip green                    |
| T02 | Push the unpushed commits and read the run: every job, step timestamps on a cancel                                                                              | Critical | 10 min  | The closing pass becomes airtight                                       | T01               | `gh run view` success at the tip               |
| T03 | Whole-suite `nix flake check` on the quiet machine (`--no-eval-cache`), log to a file, RC read after                                                            | Critical | 60 min  | The 50 checks that did not re-run after the closing edits get a verdict | T01               | exit 0                                         |
| T07 | Clean BuildFlow full: `nix fmt`, doc counts, then `--build-mode full --max-time 60m`; record the real green shape in AGENTS                                     | High     | 60 min  | The pipeline verdict has no asterisk                                    | T03, T08          | 53 of 53 or named exceptions                   |
| T05 | Read round-1 finding 46's list; grep each named case in `tests/`; write the missing ones (discovery-compatible)                                                 | High     | 60 min  | Pins CDR order and the rest against regression                          | none              | new tests in the 647+ count, doc counts healed |
| T06 | Strict `ipv4Cidr` (octet 0-255, prefix 0-32) and a 2-to-7-digit extension type; keep the error text naming the option                                           | High     | 45 min  | Consumer configs fail at eval, not at runtime                           | none              | `telephony-eval` PASS, negative fixture        |
| T04 | Node harness for `operator.js`: fake `fetch`, fake timers; three specs (latest request wins, error banner with Retry, stale data kept)                          | High     | 90 min  | The dashboard fixes stop being unpinned                                 | none              | `node --test` green, wired as a check          |
| T18 | CDR rows for calls cancelled while ringing: reproduce on the live host (the loopback harness cannot), then decide the dialplan or module fix                    | High     | 90 min  | Billing truth for missed inbound calls                                  | owner live access | Master.csv row for a cancelled inbound call    |
| T09 | `nix-ssh-config` pin: bump or record the deliberate pin before the 90-day gate                                                                                  | Medium   | 20 min  | CI does not go red on 2026-12-22                                        | none              | lock-doctor clean                              |
| T08 | dprint the twelve markdown files BuildFlow names; one commit                                                                                                    | Medium   | 15 min  | The format step stops reporting                                         | none              | BuildFlow dprint 0 findings                    |
| T16 | Webphone settings `//`-chain into `lib.mkMerge`; rendered settings byte-equal before and after                                                                  | Medium   | 45 min  | The shallow-merge trap class becomes impossible                         | T10               | `webphone.settings` JSON equal                 |
| T17 | Runtime-file types for `*File` options, `scrapeJobs` submodule, `nullOr` over empty-string sentinels with a deprecation path                                    | Medium   | 90 min  | Fewer stringly options                                                  | T06               | eval PASS, FEATURES row                        |
| T10 | Split `options.nix` (2,799 lines) into one file per option group                                                                                                | Medium   | 100 min | Reviewable option interface                                             | T03               | per-check drvPath byte-equality                |
| T11 | Split `packages/telephony-operator/api.py` into seven modules                                                                                                   | Medium   | 100 min | Testable operator API                                                   | T03               | rendered-output equality proof                 |
| T12 | Split `voice-agent.py` into six modules                                                                                                                         | Medium   | 100 min | Testable call loop                                                      | T03               | stdlib suite green, same output                |
| T13 | Split `text-agent.py` into ten modules                                                                                                                          | Medium   | 100 min | Testable draft pipeline                                                 | T03               | stdlib suite green                             |
| T14 | Split `telnyx-webhooks.py` into six modules                                                                                                                     | Medium   | 100 min | Testable bridge                                                         | T03               | stdlib suite + messaging VM suite green        |
| T15 | Split `build_plan` (731 lines) into planners                                                                                                                    | Medium   | 60 min  | Reviewable reconciler                                                   | T03               | reconciler suite green                         |
| T19 | Re-verify the 18 archived snapshots item by item (708 items), append verdicts                                                                                   | Medium   | 240 min | The backlog becomes trustworthy                                         | T25               | markers gate monotone, 0 routed-only items     |
| T20 | `telephony-operator` RC=1 under load above 100: read the O3 gate log, find the cause                                                                            | Medium   | 45 min  | A flake gets a name                                                     | none              | root cause or a documented load clause         |
| T21 | Derive the review scorecard from the 50 findings with commit refs; update the HTML report                                                                       | Medium   | 45 min  | "48 closed" becomes a fact                                              | none              | table in the report, every row has a commit    |
| T22 | Sweep executor hunt: auditd rule or a nix wrapper for `nix flake update`                                                                                        | Medium   | 60 min  | Lock moves get an owner                                                 | owner             | one identified executor                        |
| T23 | FEATURES and DOMAIN_LANGUAGE rows for `ipv4Cidr`, `e164`, the one-home addresses                                                                                | Low      | 20 min  | Docs match the code                                                     | T06, T08          | drift alarm PASS                               |
| T24 | Upstream note to webphone: the anonymous redirect hides the styled 404                                                                                          | Low      | 20 min  | Upstream can decide the contract                                        | none              | issue or PR link in CHANGELOG                  |
| T25 | `docs-gates --audit-all`: is the 377 older than this round; record the ratchet                                                                                  | Low      | 30 min  | The gate's red gets a baseline                                          | none              | AGENTS paragraph                               |
| T26 | Triage vulture (34), shfmt (10), shellcheck (5), jscpd (1), lychee (1): fix or whitelist                                                                        | Low      | 60 min  | Less noise in every full run                                            | none              | counts drop or are explained                   |
| T27 | Archive the four round-1/round-2 status reports once their items are routed                                                                                     | Low      | 30 min  | `docs/status/` holds only live reports                                  | T02, T21          | markers gate 0 findings                        |

## 5. Detailed breakdown (max 12 minutes each, sorted the same way)

| #   | Step                                                                                                        | Of                                                                                          | Min      |
| --- | ----------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- | -------- |
| F01 | `git status`, `ps aux                                                                                       | grep nix`,`gh run list`: lane probe; confirm the sibling is not mid-edit on`tests/eval.nix` | T01      |
| F02 | Replace `did = "+15550100001"` by `dids = [ "+15550100001" ]` in the two `tests/eval.nix` whatsapp fixtures | T01                                                                                         | 5        |
| F03 | Grep `whatsapp.did\b` across `tests/`, `hosts/`, `modules/`; list every remaining old-name site             | T01                                                                                         | 5        |
| F04 | Fix the messaging suites and `tests/test_telnyx_bridge.py` assertion string; run the bridge tests           | T01                                                                                         | 10       |
| F05 | `nix build .#checks.x86_64-linux.telephony-eval`: the `whatsapp` check PASSes                               | T01                                                                                         | 10       |
| F06 | Run the messaging VM suite (`telephony-messaging`) to RC                                                    | T01                                                                                         | 12       |
| F07 | Update AGENTS/FEATURES wording for `dids`; `doc_counts.py` RC 0                                             | T01                                                                                         | 8        |
| F08 | CHANGELOG line for the rename under Unreleased                                                              | T01                                                                                         | 5        |
| F09 | Commit with a hand-authored message naming the rename and the CI red it heals                               | T01                                                                                         | 5        |
| F10 | `git push`; `gh run list -b main --limit 3`                                                                 | T02                                                                                         | 5        |
| F11 | Read the run's jobs; on a cancel read the step timestamps; rerun cap 3                                      | T02                                                                                         | 10       |
| F12 | `git status -sb` shows `main...origin/main` with no ahead                                                   | T02                                                                                         | 2        |
| F13 | `getent hosts cache.nixos.org`; pre-build the check closure with `nix build --dry-run`                      | T03                                                                                         | 5        |
| F14 | `nix flake check --no-eval-cache > log 2>&1; echo RC` in the background                                     | T03                                                                                         | 5        |
| F15 | While it runs: nothing that edits tracked files                                                             | T03                                                                                         | 1        |
| F16 | Read RC; on red, `nix log` the failing drv and classify (code, load, store)                                 | T03                                                                                         | 12       |
| F17 | Record the verdict tier in the status report                                                                | T03                                                                                         | 5        |
| F18 | `nix fmt` in a scratch clone, copy back; `python3 scripts/doc_counts.py` RC 0                               | T07                                                                                         | 8        |
| F19 | `buildflow --build-mode full --max-time 60m > log` in the background                                        | T07                                                                                         | 2        |
| F20 | Read the step table; list every red step with its first finding                                             | T07                                                                                         | 12       |
| F21 | Fix what is ours (one step at a time); leave the vulnix class documented                                    | T07                                                                                         | 12       |
| F22 | Update the AGENTS green-shape paragraph with the real counts                                                | T07                                                                                         | 8        |
| F23 | Read round-1 report §f item 46; list the named cases                                                        | T05                                                                                         | 5        |
| F24 | Grep each case name in `tests/`; mark present or missing                                                    | T05                                                                                         | 8        |
| F25 | Write the first missing test; run its module                                                                | T05                                                                                         | 12       |
| F26 | Write the second missing test; run its module                                                               | T05                                                                                         | 12       |
| F27 | Write the third missing test; run discovery with a timeout                                                  | T05                                                                                         | 12       |
| F28 | Heal the doc counts (AGENTS, FEATURES); `doc_counts.py` RC 0                                                | T05                                                                                         | 5        |
| F29 | Write the strict CIDR regex with a negative fixture in `tests/eval.nix`                                     | T06                                                                                         | 12       |
| F30 | Add the extension-number type; swap the two users; eval PASS                                                | T06                                                                                         | 10       |
| F31 | Read `operator.js`: find the race gate, the banner code, the stale-data keep                                | T04                                                                                         | 12       |
| F32 | `tests/operator_js_harness.mjs` with a fake `fetch` and a fake timer                                        | T04                                                                                         | 12       |
| F33 | Spec 1: latest request wins                                                                                 | T04                                                                                         | 12       |
| F34 | Spec 2: error banner with Retry                                                                             | T04                                                                                         | 12       |
| F35 | Spec 3: stale data kept on error                                                                            | T04                                                                                         | 12       |
| F36 | Wire `node --test` as a flake check; RC 0                                                                   | T04                                                                                         | 10       |
| F37 | On the live host: place an inbound call, cancel mid-ring, read Master.csv                                   | T18                                                                                         | 12       |
| F38 | Decide the fix (dialplan `park` before bridge, or a CDR leg note); write the ADR line                       | T18                                                                                         | 12       |
| F39 | Implement the fix behind an option; VM suite with a real sofia self-INVITE                                  | T18                                                                                         | 12       |
| F40 | Run the suite; CHANGELOG line                                                                               | T18                                                                                         | 12       |
| F41 | `gh api` the nix-ssh-config HEAD; read the diff                                                             | T09                                                                                         | 5        |
| F42 | Move the pin; build the ssh suite; lock-guard CHANGELOG line                                                | T09                                                                                         | 12       |
| F43 | `dprint fmt` the twelve files; `git diff --stat` sane                                                       | T08                                                                                         | 8        |
| F44 | Commit                                                                                                      | T08                                                                                         | 2        |
| F45 | Render `services.webphone.settings` before the change to a file                                             | T16                                                                                         | 5        |
| F46 | Rewrite the `//`-chain as `lib.mkMerge`; render again; `cmp`                                                | T16                                                                                         | 12       |
| F47 | Runtime-file type (`types.either str path` plus a readable check) on the `*File` options                    | T17                                                                                         | 12       |
| F48 | `scrapeJobs` submodule (`job_name`, `targets`, `metrics_path`)                                              | T17                                                                                         | 12       |
| F49 | `nullOr` for one empty-string sentinel with a `mkRemovedOptionValue`-style deprecation                      | T17                                                                                         | 12       |
| F50 | eval PASS; FEATURES row                                                                                     | T17                                                                                         | 10       |
| F51 | Capture `attrNames` + `drvPath` of every check before the split                                             | T10                                                                                         | 8        |
| F52 | `git mv` nothing yet: create `options/` with the first group (`extensions`, `ringGroups`)                   | T10                                                                                         | 12       |
| F53 | Move groups two and three; `nix-instantiate --parse` each file                                              | T10                                                                                         | 12       |
| F54 | Move the rest; `options.nix` becomes an import list                                                         | T10                                                                                         | 12       |
| F55 | drvPath diff: only the self-embedding checks may move                                                       | T10                                                                                         | 12       |
| F56 | CHANGELOG line; commit                                                                                      | T10                                                                                         | 5        |
| F57 | T11 to T15: repeat F51 to F56 per file with the Python equality proof (rendered outputs, test suite green)  | T11-T15                                                                                     | 100 each |
| F58 | List the 18 snapshots; count the routed-only items with `markers_check.py`                                  | T19                                                                                         | 10       |
| F59 | Per snapshot: read the §b/§c items, grep the tree for evidence, append a verdict                            | T19                                                                                         | 12       |
| F60 | Repeat F59 (about 35 passes for 708 items at roughly 20 items per pass)                                     | T19                                                                                         | 12 each  |
| F61 | Read the O3 operator gate log for the RC=1 run                                                              | T20                                                                                         | 10       |
| F62 | Classify; write the clause or the fix                                                                       | T20                                                                                         | 12       |
| F63 | Script: the 50 findings with a landed-commit column                                                         | T21                                                                                         | 12       |
| F64 | Splice the table into the HTML report                                                                       | T21                                                                                         | 12       |
| F65 | Auditd rule or nix wrapper for `nix flake update`                                                           | T22                                                                                         | 12       |
| F66 | FEATURES and DOMAIN_LANGUAGE rows                                                                           | T23                                                                                         | 12       |
| F67 | Draft the upstream note (verify-before-filing: reproduce at the pin)                                        | T24                                                                                         | 12       |
| F68 | `docs-gates freshness --audit-all` per-report counts; date the newest unharvested                           | T25                                                                                         | 12       |
| F69 | vulture: real dead code or whitelist                                                                        | T26                                                                                         | 12       |
| F70 | shfmt and shellcheck on the two scripts                                                                     | T26                                                                                         | 12       |
| F71 | lychee 401 and jscpd duplicate: exclude or dedupe                                                           | T26                                                                                         | 12       |
| F72 | Annotate the four status reports' open items as routed; `git mv` to `archived/`                             | T27                                                                                         | 12       |
| F73 | `markers_check.py` and `rendering_audit.py` RC 0                                                            | T27                                                                                         | 5        |
| F74 | Final status report with `date`; wait                                                                       | all                                                                                         | 10       |

## 6. Owner-blocked rows (the rest of the 20 percent; not scheduled)

First real deployment close-out (Critical, 2 h); Warsaw DID re-purchase
and KYC (High); Telnyx API key rotation; webhook signature fail-closed
default; ASR go-live (whispercpp or none); CRM go-live (Kith machine
token); WhatsApp live verification (portal signup, voice OTP); fspbx
trial verdict; upstream nixpkgs `mkDefault` lane; sops-nix example host;
GitHub history residual; global `core.hooksPath` landmine; branch
protection posture; pma go-commit hook gating; ALERT_WEBHOOK fire-drill;
scrub-pattern placeholders; browser E2E CI promotion; `/metrics` consumer
card; `webphone.retentionDays` policy; sweep executor ownership.

## 7. Progress (appended 2026-12-01, 15:30 CET)

- T01 → done 2026-12-01 (fixtures, suites, guidance, docs; the eval gate's negative fixture also expected the wrong assertion text).
- T02 → done 2026-12-01: CI run 46621632819 at `279578c` success on main.
- T03 → done 2026-12-01: whole-suite `nix flake check --no-eval-cache` RC=0 (LOCAL, 10:05 CET).
- T04 → done 2026-12-01: `tests/operator_js_harness.mjs`, 4 specs, `checks.operator-js-harness`.
- T05 → done 2026-12-01: all thirteen named cases already exist; none missing.
- T06 → done 2026-12-01: strict `ipv4Cidr`, 2-to-7-digit extension assertion, four negative arms in `telephony-eval`.
- T07 → done 2026-12-01 with a store-state clause: two full runs, every step green except the known families; the second run's `nix-build` died on a `cache.nixos.org` DNS flap.
- T08 → done 2026-12-01: dprint formatted the five living docs it flagged (0 remaining).
- T20 → classified: the red run's log was never retained; the TODO row now says what to save next time.
- T25 → established: 371 unharvested items, two thirds September snapshots, pre-dating the review rounds.
- T09 → done 2026-12-01: `nix-ssh-config` relocked 8c083ed1 → 66d7941b (past v0.1.6); the module delta is comments only, so the ssh, eval and prod-boot check derivations are byte-identical at the new pin.
- T10 → done 2026-12-02: `options.nix` split into `options/` (eleven group files plus `types.nix`); on both systems only the seven self-embedding checks moved.
- T11 → done 2026-12-02: `api.py` into the entry plus `operator_esl.py` and `operator_readmodel.py`; the pre-split and split files render 28 identical read-model outputs; 647 tests green.
- T12 to T19, T21 to T24, T26, T27 → open in `TODO_LIST.md`.
