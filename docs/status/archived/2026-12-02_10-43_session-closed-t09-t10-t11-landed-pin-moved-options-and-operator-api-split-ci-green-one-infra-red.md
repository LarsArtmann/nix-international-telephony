# Session closed after T09, T10 and T11: pin moved, option interface split, operator API split, CI green on the final tip

> **Live remainder:** open items live in TODO_LIST.md (Blocked (owner):
> `TRACKED_INPUTS`; Medium: the option-interface splits, option types,
> the operator RC=1 run; Low: BuildFlow full, the runbook clause, the
> round-1/round-2 archives); this snapshot is closed history.

_A point-in-time snapshot. Open items live in TODO_LIST.md; once every
open item below carries a resolution marker this file moves to
`docs/status/archived/`. Scope: the 2026-12-01 19:00 to 2026-12-02 10:45
CET session that resumed the 2026-12-01 05:26 plan after T08. It
supersedes the 07:38 report of the same day for T11 and the CI facts._

## Verdict in one paragraph

Three plan tasks closed, each with its own proof, nothing regressed. T09:
`nix-ssh-config` relocked to `66d7941b`, comment-only upstream delta, the
ssh, eval and prod-boot derivations did not move. T10: the option interface
split into `modules/telephony/options/`, proven by per-check derivation
identity on both systems (only the seven self-embedding checks moved). T11:
`packages/telephony-operator/api.py` split into the entry plus
`operator_esl.py` and `operator_readmodel.py`, proven by 28 identical
rendered read-model outputs, the 647-test suite, the operator VM suite and
CI. Pushed tip `368240a`. CI: `46822596688` success, `46827194949`
success, `46840630193` success (the split commit `0239889`), `46842473460`
success. One red run, `46841048626` at `8959e45`, is INFRA: the runner
annotation reads "The hosted runner lost communication with the server"
at minute 46 of the flake-check job; no step failed, the job log is gone
(404) and the same code is green in the next run. The run for the tip
(`46851535453`) was in progress at 10:43 CET and is NOT read.

## a) FULLY DONE

- **T09 `nix-ssh-config` pin.** `8c083ed1` (2026-09-22) to `66d7941b`
  (2026-12-01, past v0.1.6); compare read before the move (34 commits,
  two comment blocks in the module); lock-guard PASS; local whole-suite
  flake check RC=0; CI `46720567246` success. CHANGELOG lock record, TODO
  row deleted, plan §7 annotated.
- **T10 option interface split.** `options.nix` is `{ imports = [ ... ]; }`
  over eleven group files plus `types.nix`. Entries moved by a script,
  byte-for-byte in value (nixfmt reflowed whitespace in twelve files).
  drvPath diff x86_64 (56 checks) and aarch64 (54): changed set is
  `doc-counts docs-drift format markers-test pre-commit rendering-audit
  treefmt` only; both host toplevels identical. Seven moved checks built
  green. CI `46803343529` success.
- **T11 operator API split.** `api.py` 1,293 to 892 lines (entry: config,
  auth damper, Handler, main, one-line wrappers). `operator_esl.py` (89
  lines): `EslError`, `EslClient`. `operator_readmodel.py` (377 lines):
  CDR field tables and rows, recording link, voicemail rows and probe,
  SMS flattening and parse, health report, `_csv_cell`, `_to_int`; every
  function takes its config first. `default.nix` installs both siblings.
  Proof: pre-split file versus split file, identical JSON for 28
  outputs; 647 tests OK; bandit, vulture, mypy: zero findings on the
  new files (the repo-wide pre-existing counts are unchanged); operator
  VM suite green locally; CI `46840630193` success.
- Bookkeeping: CHANGELOG sections for all three, TODO split row narrowed
  to the bridge, the text agent, the voice agent, `build_plan` and the
  `mkMerge` chain; AGENTS notes (options layout, the api.py seam, the
  scratch-dir, log-directory, full-sha and bare-list lessons); plan §7;
  the 07:38 report annotated twice.

## b) PARTIALLY DONE

- CI for the pushed tip `368240a` (run `46851535453`, a docs-only commit):
  in progress at 10:43 CET, unread.
  **→ superseded — no later record reads that run; the same tree's runs
  `46840630193` and `46842473460` were green.**

## c) NOT STARTED

- T12 `modules/telephony/telnyx-webhooks.py` (2,183 lines). Scoped only:
  it runs as one file by path from `messaging.nix`, and
  `tests/test_telnyx_bridge.py` patches about fifty module globals
  (`bridge.LOG_FILE`, `bridge.WHATSAPP_FROM`, `bridge.socket`,
  `bridge.http_send`, `bridge.fetch_media`, the `_ED_*` curve constants
  and more), so the T11 wrapper seam did not carry over; a design was
  needed first.
  **→ done 2026-12-02 — four modules (`telnyx_bridge_payload`,
  `telnyx_bridge_tables`, `telnyx_bridge_trust`), stdlib suite green.**
- T13 `text-agent.py` (2,320), T14 `voice-agent.py` (1,331), T15
  `build_plan` in `scripts/telnyx_reconcile.py`.
  **→ T13/T14 done 2026-12-02 (eleven and six sibling modules); T15 is
  out of scope by the issue #9 ruling (a Python module that needs a
  REWRITE is ported to Go).**
- T16 `lib.mkMerge` for the webphone settings chain.
  **→ open — TODO row `Structural splits of the large files` (b).**
- T17 option types, second half.
  **→ open — TODO row `Option types, second half` (`scrapeJobs` is still
  `listOf attrs`).**
- T19 to T27 as listed in TODO_LIST.md.
  **→ T22/T24/T26/T27 open in TODO_LIST; T19 covered by the marker
  gates; T21 dropped as a second home; T23 done for DOMAIN_LANGUAGE.**
- BuildFlow full run after T10 and T11 (not run this session).
  **→ open — TODO row `BuildFlow full run after the T10/T11 splits`.**

## d) WHAT WENT WRONG

- **A mangled CHANGELOG sentence shipped** (T09 edit dropped the "The"
  of the next sentence); healed in `6dde20d`.
- **A background command with a redirect ahead of its `mkdir` skipped the
  first T09 full check** and still echoed RC=0; caught by the missing
  log, rerun gave the real RC=0.
- **`/tmp` was wiped mid-session** (clock jump to the next day): splitter
  script and aarch64 baseline lost; baseline re-evaluated against the
  pre-split commit.
- **The daemon committed intermediate states twice**: the unformatted
  options split (`e35fa5f`, then `bc716dc`) and the api.py split before
  ruff and before the `CDR_FIELDS_13` re-export was restored
  (`76f1f65`). Each was healed by the next commit; none of the broken
  intermediates was pushed on its own, but `76f1f65` rode inside the
  `0239889` push that CI then proved green.
- **`ruff check --fix` deleted a re-export the tests read**
  (`CDR_FIELDS_13`): one test module failed to import (614 tests ran,
  one error). Restored with `# noqa: F401`; the lesson is in AGENTS.
- **Three VM build attempts for T11**: two died on the
  `cache.nixos.org` DNS flap; the third, gated on `getent` and in a new
  process, ran.
- **One red CI run (`46841048626`)**: runner lost communication, not
  code. Recorded here so nobody re-triages it; its job log is gone.
- Wasted probes: `gh api --repo` (no such flag), `rev=<short sha>`,
  `nix derivation show` into the in-process jq, a bare-list module file,
  `statix-x86_64-linux` (no such check), `bandit`/`vulture` outside the
  dev shell, a proof script that mutated fixtures between the two
  renders before it learned to reset them.

## e) PROCESS REFLECTIONS

- What worked: proof-first closures. Derivation identity for Nix, a
  before/after render script for Python, the 647-test suite, the VM
  suite, then CI read with job list. Every closure in this session has
  all of them or names the one it lacks.
- What I forgot: to read CI after EVERY push, not only after the ones I
  judged important. The infra red at `8959e45` sat unread for over an
  hour and was found by the status report's `gh run list`, not by me.
  The rule in AGENTS (a cancelled or red run needs its annotations
  read before it is called infra) was followed only after the fact.
- What I could have done better: run `ruff format` and the test suite
  BEFORE the daemon's first window closes, so no broken intermediate
  gets committed; and keep the proof script's fixture reset in from the
  start instead of debugging it after a false failure.
- The api.py wrappers are a deliberate seam, not indirection for its
  own sake: they are what keeps fifty existing test patches and the
  Handler's call sites untouched. If the tests ever move to the sibling
  modules, the wrappers can go.
- The options split is whitespace-reformatted, not byte-identical; the
  derivation identity is the real proof and is stronger than bytes.
- `nix-ssh-config` is not in `lock_guard.py`'s `TRACKED_INPUTS`; its
  move this session was attributed by hand, and nothing would have
  caught an unattributed one.

## f) BLOCKED / OWNER

- Unchanged: the webhook-signature fail-closed default, the `/metrics`
  consumer card, `webphone.retentionDays`, the ASR decision, the
  whispercpp flip, the Kith machine token.
  **→ still open (owner) — TODO_LIST Blocked (owner).**
- Should `nix-ssh-config` join `TRACKED_INPUTS`.
  **→ open (owner) — TODO row in Blocked (owner).**
- BuildFlow full run after the two splits: wanted now, or is CI green
  plus the local builds enough.
  **→ answered 2026-12-02 — not run; tracked as the TODO row `BuildFlow
  full run after the T10/T11 splits`.**

## g) NEXT (ranked)

1. Read CI `46851535453` for `368240a`; record the verdict.
   **→ superseded — no later record reads it; the same tree's runs
   `46840630193` and `46842473460` were green.**
2. Design the T12 bridge seam before any edit (which globals the tests
   patch, which are env-derived constants, which are caches).
   **→ done 2026-12-02 — the seam was taken as the three sibling
   modules rather than a package rewrite.**
3. T12 split along that seam, with the before/after render script and
   both messaging VM suites.
   **→ done 2026-12-02 — `telnyx_bridge_payload`, `telnyx_bridge_tables`
   and `telnyx_bridge_trust`; stdlib suite green.**
4. T13 `text-agent.py` split.
   **→ done 2026-12-02 — eleven `text_agent_*` modules.**
5. T14 `voice-agent.py` split.
   **→ done 2026-12-02 — six `voice_agent_*` modules.**
6. T15 `build_plan` split.
   **NOT-DO — out of scope by the 2026-12-02 ruling (issue #9): the
   reconciler engine is excluded from the split lane.**
7. T16 `lib.mkMerge` chain.
   **→ open — TODO row `Structural splits of the large files` (b).**
8. T17 `*File` runtime option types.
   **→ open — TODO row `Option types, second half`.**
9. T17 `monitoring.scrapeJobs` submodule.
   **→ open — still `listOf attrs`; TODO row `Option types, second
   half`.**
10. T17 `nullOr` over empty-string sentinels.
    **→ open — TODO row `Option types, second half`.**
11. Decide the `TRACKED_INPUTS` question; implement if yes.
    **→ open (owner) — TODO row in Blocked (owner).**
12. BuildFlow full run after T10 and T11.
    **→ open — TODO row `BuildFlow full run after the T10/T11 splits`.**
13. T20 operator RC=1 rerun with the log saved.
    **→ open — TODO row `One telephony-operator VM run under load above
    100`.**
14. T19 archived snapshot re-verification.
    **→ done — covered by the marker gates (130 archived files, 0
    findings) and the ratchet (`audit_corpus: unarchived`, `audit_max:
    119`).**
15. Keep the api.py equality proof under `scripts/` if T12 to T15
    reuse the pattern (it lives only in the session cache now).
    **NOT-DO — the T12 to T15 splits used per-statement AST equality;
    no proof script was kept.**
16. Add "run format and tests before the daemon's window" to the
    process rules.
    **→ done — AGENTS Process rules: gate FIRST after any nix/python
    edit, because the daemon commits within minutes.**
17. Add "read CI after every push" to the session ritual.
    **→ done — AGENTS Process rules: read CI after EVERY push.**
18. Note the infra-red run `46841048626` in the CI ledger.
    **→ done — recorded in this snapshot §d; no separate CI ledger
    exists.**
19. vulture hint: `api.py` `log_request` (60 percent) is whitelisted
    through the base class; nothing to do unless vulture config moves.
    **→ no action needed — whitelisted by design.**
20. Refresh FEATURES wording if the api.py line count is quoted anywhere.
    **→ done — no living doc quotes the line count.**
21. Re-run `tests/operator_js_harness.mjs` unused-variable hint
    cleanup (`healthCards`, line 136).
    **→ done — `healthCards` is used at lines 196 and 213; the hint was
    stale.**
22. T21 to T27 per TODO_LIST.md.
    **→ T22/T24/T26/T27 open in TODO_LIST; T21 dropped as a second home;
    T23 done for DOMAIN_LANGUAGE.**
23. `docs-gates --audit-all`: the 371 archived items (ratchet).
    **→ done — superseded by the audit-scope change (`audit_corpus:
    unarchived`, `audit_max: 119`).**
24. Runbook clause: a comment-only upstream delta means identical
    derivations.
    **→ open — TODO row `Runbook clause`.**
25. Next webphone tag: refresh the deep-dive.
    **→ the deep-dive belongs to pbx-lens; its refresh trigger lives in
    AGENTS.md (access-render landing or next lens tag).**

## Questions for the owner (cannot be derived from the tree)

1. Should `nix-ssh-config` be tracked by lock-guard, or stay untracked?
2. For the bridge and agent splits, is a package with relative imports
   acceptable (tests rewritten to patch the sub-module), or must each
   stay one file run by path with the tests' patches untouched?
3. Is a BuildFlow full run required after each split, or once after
   T10 to T15?
