# Status 2026-12-03 19:04: the eight open issues, session 2 — everything landed locally, main not yet green on origin

Scope: continuation of the session that produced
`2026-12-03_10-28_open-issues-session-red-eval-arm-and-stub-capture-in-progress.md`
(issues #2 to #9 of nix-international-telephony). Window: 2026-12-03
~13:20 to 19:04. Proof tier is LOCAL (checks built and run on this
machine) unless "CI" is named. No hand-authored commit, no push: every
landed change rode the auto-commit daemon.

As found at 19:04:

- `main` is 2 commits ahead of origin (`3a94d05`, `9455efa`); the daemon
  committed at 17:51 and has not pushed since (journal: batch queue full,
  provider `127.0.0.1:52625` refused, two `go build` gates running).
- Last CI run is 47151050256 at `52eabc8`: RED, on the duplicate `name`
  attribute of the new splice suite, fixed in `3a94d05`.
- Working tree carries edits I did NOT make: a formatter pass (AGENTS.md
  wording "`api ` prefix" -> "`api` prefix", FEATURES.md table
  re-alignment, both ESL fixtures re-serialized, one line in the earlier
  status report) and a `flake.lock` move (one input, rev
  `36bb2486` -> `6a8b297e`, untracked input; lock-guard PASS). Left
  untouched.

## a) Fully done

1. **#7 `services.telephony.operator.port`** — option, derived
   `operatorPort`, three healed comments, eval arm, drvPath identity
   proof (`pbx` and `pbx-prod` toplevel byte-identical before/after).
   `checks.telephony-eval` RC 0 locally; the `nix flake check` JOB was
   green on CI at `7dd67e2` (run 47112195115). Issue closed.
2. **#8 flake.nix split** — `flake/{nixos,pkgs,checks,devshell}.nix`,
   1,166 -> 163 lines, 120 SAME / 14 MOVED drvPaths on both systems,
   `scripts/drvpath-baseline.sh`. Issue closed.
3. **#9 Python daemon policy** — ruling B in AGENTS.md and the
   TODO_LIST structural-splits row. Issue closed.
4. **#5 ESL captures** — `tests/fixtures/esl-auth-exchange.json`,
   `tests/fixtures/esl-uuid-record-exchange.json` (FreeSWITCH 1.11.1,
   real sofia leg with media, raw TCP client, bytes verbatim,
   identifiers replaced by `<UUID>`/`<REC-PATH>`/`<HOST>`).
5. **#5 replay** — `tests/esl_capture.py` (frame lookup, `KeyError`
   for an uncaptured command, captured api/response framing); five
   peers replay it: `StubEslServer`, `FakeEslServer`,
   `ReacceptingEslPeer`, the voice-agent E2E peer, the operator's
   fake FreeSWITCH (was CRLF without `Content-Type: command/reply`).
6. **#5 specs** — `tests/test_esl_capture.py` (17 specs: provenance,
   no live identifiers, refusal, framing, byte-level wire replay per
   peer, gate bite).
7. **#5 provenance gate** — `Capture:` line on every `Stub*`/`_Fake*`
   class and `tests/*_stub.py`; `scripts/markers_check.py`
   stub-provenance arm with self-test negatives; live sweep in
   `tests/test_markers_check.py` (so `checks.markers-test` carries it).
8. **#5 runtime splice pin** — `checks.telephony-noreg-gateway-splice`
   (gateway `telnyx-main`, default `name` left at `itsp`, passwordFile;
   store copy carries `@TELEPHONY_GW_TELNYX_MAIN_PASSWORD@`, no
   `@TELEPHONY_` under `/var/lib/freeswitch/conf`, ITSP accepts the
   digest as `splicetest`): RC 0 locally, evals on x86_64 and aarch64.
9. **#5 bite proof** — `gatewaysForFs` reverted to the `name`-field
   token for one probe: rendered password
   `@TELEPHONY_GW_ITSP_PASSWORD@` (eval level, the exact string the
   suite's store grep rejects); tree restored, `git diff` clean.
10. **#2/#3 workflow halves** (from session 1, unchanged):
    `notify-failure` needs `python-tests` and fails on an unset
    `ALERT_WEBHOOK`; `publish-green-tag` job. CI at `52eabc8` ran the
    notification job on the red run (the alert lane itself works).
11. **Docs** — CHANGELOG entry (2026-12-03), AGENTS.md capture rule +
    gate description, FEATURES.md 57 checks + suite row, counts healed
    (57 / 671), status report of session 1 annotated (§d).
12. **Issue trail** — #5 #7 #8 #9 closed with evidence; #2 #3 #4 #6
    commented.
13. **Gates run on the final tree, locally, all RC 0:** 671 stdlib
    tests, `doc_counts`, `markers_check` + `--self-test`,
    `changelog_headings`, `lock_guard`, `docs-drift`, `markers-test`,
    `markers-check`, `driver-typecheck`, `telephony-eval`,
    `telephony-noreg-gateway-splice`; ruff check + format on every
    touched Python file; `nix fmt`.

## b) Partially done

- **#7 on origin:** fixed and green locally and in CI's flake job at
  `7dd67e2`; the final tree has no CI run yet (push pending, see d).
- **#2:** workflow done; owner half open (secret, drill).
- **#3:** workflow done; the `green` tag does not exist on origin
  (`git ls-remote --tags origin green` is empty); no all-green run
  since the job landed. Owner half open (first move, drill).
- **#4:** test landed in pma; the decision (FastFlowLM vs 8850) is
  open, and it is now also what delays every daemon push.
- **#6:** shim written, eval-proven, self-tested; not activated.
- **Full `nix flake check`** on the final tree: NOT run (only the
  affected checks plus `driver-typecheck`).

## c) Not started

- The HTTP-peer captures (Telnyx, Gemini): the stubs carry an honest
  "no wire capture" line; nothing was captured.
- A VM-side ESL capture (the fixtures come from the dev box).
- Fire drills for #2 and #3.
- pma configuration change (#4) and the SystemNix deploy (#6).

## d) Totally fucked up

- **I made `main` red for ~15 hours** (7d3fdc7 through 52eabc8, five
  failed runs). Two separate faults, both mine:
  - the #7 eval arm went into a tracked file ungated (daemon committed
    it), with TWO wrong needles; I had predicted one and was wrong
    about the cause;
  - the #5 splice suite was registered in `flake/checks.nix` with a
    DUPLICATE `name` attribute (my head-replacement kept the old line),
    red on CI at `52eabc8`, although the suite built red locally first
    and I fixed it before that run was even reported.
- **The rule "gate FIRST, immediately" was broken twice in one
  session** — the exact rule AGENTS.md codifies for this failure class.
- **Wasted cycles on the capture:** three bugs in my own script (CRLF
  header split, glued originate reply, missing `api ` prefix) plus a
  loopback leg that cannot be recorded; each cost a round trip.
- **Python edit via a scripted replace silently did nothing**
  (`reply_text_for` not inserted; a dict with duplicate keys dropped
  two entries) and I believed the edit had landed; the test run caught
  it, but only after a confusing failure.
- **No final CI verdict exists for the work I closed issues over.** I
  closed #5 #7 #8 #9 on local proof, which is the weakest tier.

## e) What we should improve

1. **Never leave a tracked file ungated.** Draft new assertions in an
   untracked scratch file, gate, then move in. The daemon's minutes
   cadence makes "I'll gate it next" a publish.
2. **`nix eval` every new check attribute right after registering it**
   (`nix eval .#checks.<system>.<name>.drvPath`): the duplicate `name`
   was an eval error, zero seconds to catch.
3. **Run the test with a deliberately wrong needle once** to prove it
   can fail before trusting a PASS-shaped assertion (the #7 arm would
   have shown both wrong needles).
4. **A scripted replace must assert it changed something** (count
   before/after); and never build a dict literal with duplicate keys.
5. **CI red on `main` should stop all other work** until the fix is
   pushed and green; I kept building on red.
6. **Do not close issues on local proof** when a CI run is pending:
   comment "landed locally, closing on green" and close after.
7. **`checks.markers-check` runs from the store**, so its stub arm
   skips; the live sweep lives only in `markers-test`. Either give the
   check `${self}` or accept the split and document it (I only
   documented it in the skip notice).
8. **Capture inside a VM test**, not on the dev box: a suite that
   boots FreeSWITCH, runs the capture script and diffs against the
   fixture would make the fixtures self-verifying.
9. **The daemon's pre-push build gate plus a dead LLM endpoint (#4)
   stalls every repo's push**; that is the fleet-wide cost of #4 and
   worth saying in that issue.

## f) Next (ordered)

1. Push `main` (daemon or by hand) and read the next CI run to a
   verdict with step timestamps.
2. If green: confirm the `green` tag moved (`git ls-remote --tags
   origin green`); if red: reproduce locally before touching anything.
3. Re-open #5 #7 #8 #9 if that run is red on their surfaces.
4. Commit-or-discard the foreign working-tree edits (formatter pass,
   `flake.lock` move): identify the input that moved, attribute it.
5. Run the full `nix flake check` locally once on the final tree.
6. #2: `gh secret set ALERT_WEBHOOK`, fire one drill, record the date.
7. #3: first observed `green` move, then one drill.
8. #4: choose FastFlowLM re-enable vs pma -> `127.0.0.1:8850`; deploy.
9. #6: `nix run .#deploy` in SystemNix; verify
   `~/.local/state/nix-flake-update.log` grows on a `nix flake lock`.
10. Give `checks.markers-check` the source tree, or document the split
    in AGENTS.md.
11. VM-side capture suite (self-verifying fixtures).
12. Real Telnyx webhook capture (sanitized) for `telnyx_stub.py`.
13. Real Gemini capture for the three Gemini stubs.
14. Make `itsp_stub.py`'s digest answers fixture-driven like the ESL
    peers.
15. Fold `StubEsl` (unit-level, `test_voice_agent.py`) onto
    `esl_capture` frames instead of its hand-written replies.
16. `_FakeResponse` (OIDC) and `FakeSocket` (SIP reauth) still say
    "none" — pin their payloads to fixtures.
17. The `FakeGemini` in-process stubs bypass the HTTP client; one
    contract test against `FakeGeminiHttp` would cover the seam.
18. Add a `uuid_record` reply of `-ERR` (dead channel) to the capture
    and a spec for the agent's error path.
19. Capture `sendmsg` with `event-lock` reply variants (`-ERR no
    channel`) for the hangup race.
20. Capture the second-auth answer with a real socket in a VM
    (`auth wrongpass` after a good auth answered "command not found";
    a wrong FIRST password is not captured).
21. `AUTH.command_reply` falls back to the AUTH template for any
    capture; make the template source explicit.
22. `EslCapture.render` only knows three placeholders; derive them
    from the fixture.
23. Status-report housekeeping: archive the two 2026-12-03 snapshots
    once their open items are resolved (check-rows pass).
24. Update `docs/lessons/vm-testing.md` with the `api ` prefix and the
    "loopback legs cannot be recorded" facts.
25. Update `docs/ops-runbook.md` with the capture recipe (launch
    flags, sofia self-call, codec prefs) so it is repeatable.
26. Keep the capture script in the tree (`scripts/esl_capture.py`)
    instead of `~/.cache`.
27. `docs/ci-posture.md`: record that the notification fired on run
    47151050256.
28. The earlier report's open items 38-50: tick the done ones
    (40, 41, 42, 50 done; 43 no lock move then; 44, 45, 46, 47, 48, 49
    still open).
29. Port `scripts/drvpath-baseline.sh` to the fleet's shared place.
30. Confirm no tag-protection rule blocks the bot's `green` force push.
31. Add a CI step that runs `nix eval` on every new check attr before
    the slow jobs (cheap duplicate-key guard).
32. Make `markers_check` fail (not skip) when `tests/` is missing and
    an env var says a live sweep is expected.
33. `tests/test_esl_capture.py`: drop the inline `import threading`.
34. Byte-compare the two fixtures after the foreign re-serialization
    (content should be identical; verify).
35. Re-run `python3 -m unittest discover` after the formatter pass
    touched the stub files.
36. Check whether the `webphone` pin moved with the `flake.lock` edit
    (relock ritual if so).
37. Add `tests/fixtures/README.md`: what a capture must contain.
38. Consider a `checks.esl-capture-fresh` that greps fixtures for
    `FreeSWITCH <current version>` so a version bump flags stale
    captures.
39. Ask for a pma build-gate bypass while #4 is undecided.
40. Record the push-stall incident in `docs/lessons/operating.md`.

## g) Questions I cannot answer myself

1. **#4:** re-enable FastFlowLM (`services.fastflowlm.enable`) or
   point pma at llama-chat on `127.0.0.1:8850`? It decides when the
   daemon pushes again.
2. **Push:** may I `git push` the two pending commits myself when the
   daemon stalls, or is that strictly its lane?
3. **Provenance:** is a dev-box capture acceptable for the ESL
   fixtures, or do you want them re-taken inside a VM test before the
   closed issues stay closed?
