# T09 and T10 landed: nix-ssh-config relocked with unchanged derivations, the option interface split into options/ proven by derivation identity on both systems

> **Live remainder:** open items live in TODO_LIST.md (Blocked (owner):
> `TRACKED_INPUTS`; Medium: the option-interface splits, option types,
> the operator RC=1 run; Low: BuildFlow full, the runbook clause, the
> round-1/round-2 archives); this snapshot is closed history.

_A point-in-time snapshot. Open items live in TODO_LIST.md; once every
open item below carries a resolution marker this file moves to
`docs/status/archived/`. Scope: the 2026-12-01 evening and 2026-12-02
morning session that resumed the 2026-12-01 05:26 plan after T08._

## Verdict in one paragraph

Two plan tasks closed with proofs, nothing regressed. T09: the
`nix-ssh-config` input moved from `8c083ed1` (2026-09-22) to `66d7941b`
(2026-12-01, past v0.1.6). The upstream module delta is comments only,
which the derivation identity confirms: `telephony-ssh`, `telephony-eval`
and `telephony-prod-boot` did not move, so nothing rebuilt. The full
`nix flake check --no-eval-cache` passed locally (RC=0) and CI run
`46720567246` at `4d48047` is success. T10: `modules/telephony/options.nix`
(2,863 lines) became an import list over `modules/telephony/options/`
(eleven group files plus `types.nix`). The options were moved
byte-for-byte by a script; on x86_64 and on aarch64 only the seven
self-embedding checks moved, every other check and both example hosts'
toplevel derivations are unchanged. CI run `46803343529` at `bc716dc` is
success. Pushed tip: `6709641` (bookkeeping only); its CI run
`46822596688` was in progress at 07:38 CET and is NOT read yet.

## a) FULLY DONE

- **T09 the `nix-ssh-config` pin.** `nix flake update nix-ssh-config`
  moved the node (and its private `home-manager` copy, `4ac5a2ae` to
  `84b10ba48`, which only upstream's separate `homeManagerModules.ssh`
  output and its tests consume; this stack imports `nixosModules.ssh`).
  The pin was checked against upstream HEAD before the move: 34 commits,
  the only module change is two comment blocks. `lock_guard.py` PASS,
  the TODO row deleted, a CHANGELOG lock record written, plan §7
  annotated. Local proof: whole-suite flake check RC=0; origin proof:
  CI `46720567246` success.
- **T10 the option interface split.** New `modules/telephony/options/`:
  `core`, `extensions`, `gateways`, `voicemail`, `recording`, `agent`,
  `textagent`, `messaging`, `operator` (with `opsTools`, `ringhook`),
  `monitoring`, `webphone` (with `turn`, `tls`, `web`), plus `types.nix`
  holding the vocabulary types and shared defaults each group inherits
  by name. `options.nix` is `{ imports = [ ... ]; }`. Proof: per-check
  drvPath, before versus after, x86_64 (56 checks) and aarch64 (54):
  changed = `doc-counts docs-drift format markers-test pre-commit
  rendering-audit treefmt`, the self-embedding set and nothing else;
  `pbx` and `pbx-prod` toplevel drvPaths identical. The seven moved
  checks built green; `telephony-eval` green; doc counts (56 / 647) and
  the drift alarm green. CI `46803343529` success at `bc716dc`.
- Bookkeeping for both: CHANGELOG sections, the TODO split row narrowed
  to the five Python files and the `mkMerge` chain, AGENTS layout note,
  the `default.nix` layout comment, plan §7, and a stale cite in
  `docs/upstream.md` (`options.nix:590` now names
  `options/voicemail.nix`).

## b) PARTIALLY DONE

- CI for the pushed tip `6709641` (run `46822596688`): in progress at
  07:38 CET, unread → open (read `gh run view 46822596688 --json
  status,conclusion` before citing it; the commit is comments and docs
  only) → done at 2026-12-02: run `46822596688` success (every job;
  the report's own run `46827194949` success too).

## c) NOT STARTED, NEXT (ordered)

- T11 to T15, the five Python splits (`api.py` 1,293 lines,
  `telnyx-webhooks.py` 2,183, `text-agent.py` 2,320, `voice-agent.py`
  1,331, `build_plan` in `scripts/telnyx_reconcile.py`) → open; each is
  its own session per the TODO row, each needs the rendered-output
  equality proof plus the 647-test suite.
  → T11 done at 2026-12-02: `api.py` into the entry plus
  `operator_esl.py` and `operator_readmodel.py` (commit `0239889`);
  28 identical rendered outputs, 647 tests green, the `telephony-operator`
  VM suite green locally (first two build attempts died on a
  `cache.nixos.org` DNS flap, third ran); CI run `46840630193` in
  progress at 08:40 CET, unread → open → done at 2026-12-02:
  run `46840630193` success, every job. T12 to T15 → open; the bridge
  (`telnyx-webhooks.py`) needs its own seam design first: its tests patch
  about fifty module globals on one file that runs by path.
- T16 `mkMerge` for the webphone settings `//`-chain → open.
- T17 second half of the option types (`*File` runtime types,
  `monitoring.scrapeJobs` submodule, `nullOr` over empty-string
  sentinels) → open.
- T19, T21 to T24, T26, T27 → open in TODO_LIST.md.

## d) WHAT WENT WRONG

- **A mangled CHANGELOG sentence shipped.** The T09 edit replaced two
  lines and dropped the "The" that started the next sentence ("... no
  longer trips. input's private ..."). The daemon committed it before I
  re-read; fixed in the next commit (`6dde20d`). Cause: an edit built
  from memory after a failed exact-match retry instead of a fresh View.
- **A background command with broken redirection skipped the T09 full
  check silently.** `cmd > log || mkdir -p dir && cmd > log` opened the
  log before the directory existed, so the first run never happened and
  the job reported RC=0 from the echo chain. Caught because the log file
  was missing; rerun gave the real RC=0. Lesson: create the log
  directory in its own statement, then redirect.
- **`/tmp` was wiped mid-session** (the clock jumped from 2026-12-01
  19:45 to 2026-12-02 06:44; the scratch dir with the splitter and the
  aarch64 baseline vanished). Recovered by re-evaluating the baseline
  against the pre-split commit through `git+file://...?rev=<full sha>`
  (the short sha is rejected: "wrong length for hash algorithm"). Logs
  now live under
  `~/.cache/nix-telephony-review-backup/session4/gates/T10`.
- **Two wasted probes.** `gh api` has no `--repo` flag (use
  `GH_REPO=`); `nix derivation show` piped into the in-process jq with
  relative paths produced nonsense, and the first "NOT BUILT" verdict
  from that probe was wrong (the checks were built; the dry-run proved
  it). Also the first import-list shape was a bare list, which the
  module system rejects ("does not look like a module"); it needs
  `{ imports = [ ... ]; }`.
- The first drvPath comparison after the split ran against a failed
  eval and listed every check as changed; that output was discarded,
  not interpreted.

## e) PROCESS REFLECTIONS

- What went right: the drvPath identity proof is the strongest cheap
  evidence this repo has for a Nix refactor, and it worked twice (the
  comment-only upstream delta, and the split). The splitter is a
  script, so the move is reproducible and no option text was retyped.
- What could be better: the splitter lived in `/tmp` and is gone; a
  refactor tool that produced thirteen files should be kept until the
  change is proven in CI, in the cache scratch dir, not `/tmp`.
- The split's group files keep the entries in their original order and
  indentation; `nixfmt` reformatted twelve of them on the first `nix
  fmt`. That is expected, but it means "byte-for-byte" holds for the
  option values, not for whitespace.
- Every lock move should start with the compare read (it did here) and
  should state the derivation-identity fact in the CHANGELOG record (it
  does now).
- The daemon's heuristic commits carry both the lock move and the split
  (`008f98c`, `e35fa5f`); the attribution lives in CHANGELOG, which is
  the only place lock-guard looks for webphone and pbx-lens. The
  `nix-ssh-config` input is NOT in `TRACKED_INPUTS`, so no gate would
  have caught an unattributed move of it.

## f) BLOCKED / OWNER

- Unchanged from the 2026-12-01 15:23 report: the webhook-signature
  fail-closed default, the `/metrics` consumer card, the
  `webphone.retentionDays` facade, the ASR decision, the whispercpp
  flip, the Kith machine token → open (owner).
- Open question for the owner: should `nix-ssh-config` join
  `TRACKED_INPUTS` so an unattributed move fails `lock-guard` → open
  (owner).

## g) NEXT (ranked)

1. Read CI `46822596688` for `6709641` and record the verdict.
   **→ done — run `46822596688` success, every job (§b).**
2. Decide the `TRACKED_INPUTS` question above; if yes, extend
   `scripts/tracked_inputs.py`, `lock_guard.py` self-test and the
   commit-msg hook together.
   **→ open (owner) — TODO row in Blocked (owner).**
3. T11 `packages/telephony-operator/api.py` split with the equality
   proof (three test modules load it by path; keep the entry file).
   **→ done 2026-12-02 (`0239889`) — 28 identical rendered read-model
   outputs, 647 tests, operator VM suite, CI green.**
4. T12 `telnyx-webhooks.py` split (bridge core, WhatsApp lane, guidance
   tables).
   **→ done 2026-12-02 — four modules (`telnyx_bridge_payload`,
   `telnyx_bridge_tables`, `telnyx_bridge_trust`), stdlib suite green.**
5. T13 `text-agent.py` split (conversation state, drafting, review API,
   autopilot gates).
   **→ done 2026-12-02 — eleven `text_agent_*` modules, stdlib suite
   green.**
6. T14 `voice-agent.py` split (ESL client, Gemini request shapes, call
   loop).
   **→ done 2026-12-02 — six `voice_agent_*` modules, stdlib suite
   green.**
7. T15 `build_plan` in `scripts/telnyx_reconcile.py`.
   **NOT-DO — out of scope by the 2026-12-02 ruling (issue #9): a Python
   module that needs a REWRITE is ported to Go, and the reconciler engine
   is excluded.**
8. T16 `lib.mkMerge` for the webphone settings chain.
   **→ open — TODO row `Structural splits of the large files` (b).**
9. T17 `*File` option types (runtime existence and readability).
   **→ open — TODO row `Option types, second half`.**
10. T17 `monitoring.scrapeJobs` submodule type.
    **→ open — still `listOf attrs`; TODO row `Option types, second
    half`.**
11. T17 `nullOr` instead of empty-string sentinels, with a deprecation
    path.
    **→ open — TODO row `Option types, second half`.**
12. T20 rerun the operator RC=1 gate with the log saved first.
    **→ open — TODO row `One telephony-operator VM run under load above
    100`.**
13. T19 archived snapshot re-verification.
    **→ done — covered by the marker gates (130 archived files, 0
    findings) and the ratchet (`audit_corpus: unarchived`, `audit_max:
    119`).**
14. T21 to T24, T26, T27 as listed in TODO_LIST.md.
    **→ T22/T24/T26/T27 open in TODO_LIST; T21 dropped as a second home
    (the round-2 review report plus CHANGELOG carry the record); T23 done
    for DOMAIN_LANGUAGE (`e164` defined, IPv4 CIDR cite fixed).**
15. Move session scratch out of `/tmp` for good (AGENTS command note).
    **→ done — AGENTS command note: session scratch under `~/.cache/`,
    never `/tmp`.**
16. Add the "log directory first, then redirect" and the `rev=<full
    sha>` facts to AGENTS.md hard-won knowledge.
    **→ done — recorded in `docs/lessons/inline-traps.md`.**
17. Add "a module file that is a bare list is not a module" to the
    mkForce audit notes.
    **→ done — recorded in `docs/lessons/inline-traps.md` (a module FILE
    that evaluates to a bare list is not a module).**
18. Keep the splitter (rewritten from this report's description) under
    `scripts/` only if another Nix split is planned.
    **NOT-DO — no further Nix split is planned; the splitter was session
    scratch by design.**
19. `docs-gates freshness --audit-all`: drain the 371 archived items
    below the ratchet (owner call per item).
    **→ done — superseded by the audit-scope change (`audit_corpus:
    unarchived`, `audit_max: 119`); the archived corpus is gated by
    `markers_check` instead.**
20. BuildFlow full run after the split (the format and nix-build steps
    re-run on the new files).
    **→ open — TODO row `BuildFlow full run after the T10/T11 splits`.**
21. Rerun `tests/operator_js_harness.mjs` lint hint: unused
    `healthCards` at line 136 (editor hint, harmless).
    **→ done — `healthCards` is used at lines 196 and 213; the hint was
    stale.**
22. Re-derive the FEATURES check count wording if T16/T17 add checks.
    **→ done — no check was added by T16/T17; `doc_counts.py` derives 57
    checks.**
23. Re-read `docs/ops-runbook.md` relock table for a "comment-only
    delta means identical derivations" clause.
    **→ open — TODO row `Runbook clause`.**
24. The oauth2 twin decision stays documented as a fork; refresh on the
    next webphone tag.
    **→ open — folded into the TODO row `Sibling OIDC audits` (the
    webphone `oauth2` twin).**
25. Next webphone tag: refresh the 2026-11-14 deep-dive.
    **→ the deep-dive belongs to pbx-lens; its refresh trigger lives in
    AGENTS.md (access-render landing or next lens tag).**

## Questions for the owner (cannot be derived from the tree)

1. Should `nix-ssh-config` become a tracked input of `lock-guard` (an
   unattributed move then fails CI), or stay untracked because it is a
   comment-stable dependency?
2. For T11 to T15, is a package split (new directory, relative imports,
   tests rewritten to import the package) acceptable, or must each file
   stay a single-file script loaded by path as today?
3. Is the BuildFlow full run after the split wanted now, or is CI green
   plus the local moved-check build enough for this change?
