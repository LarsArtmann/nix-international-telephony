# CI posture on main — decision packet for the owner

The branch is unprotected (branch-protection API answers 404,
checked 2026-09-29), the 2026-09-24/25 red streak sat unnoticed ~26 h,
and both post-relock runner-cancels also went unnoticed. This page is
the ready-to-apply fix; everything below needs the OWNER's GitHub admin
call because **protection also blocks the auto-commit daemon's pushes
while red** — a workflow-semantics change, not a config edit.

## Current state (2026-10-12 refresh)

- CI = one workflow (`.github/workflows/ci.yml`) running
  `nix flake check` on `ubuntu-latest` (x86_64, KVM via udev rule) plus
  an `aarch64` runner, and a manual-dispatch browser E2E job.
- The Option B notification lane is WIRED as the `notify-failure` job:
  it fires on `push`-run failure and posts the run URL to the repo
  secret `ALERT_WEBHOOK` (the owner pastes the same URL the host
  `alerts.urlFile` units use, once). Since 2026-12-02 (issue #2) the job
  also `needs` `python-tests`, and an unset secret no longer exits 0 on a
  red run: the job FAILS with a warning plus a step summary naming the
  `gh secret set` command, so a silently-off notify lane cannot read as
  green. Remaining owner steps: set the secret, then run the fire drill
  (one deliberate red, one message received) and record its date here.
- The `green` tag (issue #3, 2026-12-02): the last job,
  `publish-green-tag`, force-moves the mutable tag `green` to the commit
  of a `main` push ONLY when `check`, `python-tests`, `markers-history`
  and `check-aarch64` all succeeded (browser-e2e is manual dispatch and
  deliberately not required). A red `main` push leaves `green` untouched.
  Consumers pin `github:LarsArtmann/nix-international-telephony/green`
  instead of `main`; the `push` trigger is branch-filtered, so the tag
  push does not re-run CI. A lock move onto `green` is a lock move like
  any other for lock-guard.
- Known noise class: x86 infra-kills (run cancelled mid-eval, no failed
  step, aarch64 green — the 2026-09-30 ledger; protocol capped at 3
  reruns, beyond that it is a support lane). A verdict is only airtight
  via `gh run view <id> --json headSha,status,conclusion,event,jobs`.
  The 2026-10-12 pre-attribution lock-guard reds (5 consecutive daemon
  pushes, each failing only `checks.lock-guard` as designed) are the
  gate working, not infra.
- The README CI badge is the only always-on failure surface today.

### 2026-10-12 red-run ledger (attributed; source: `gh run list` at ~13:20 CEST)

- Runs 38206813495 / 38206843950 / 38206928881 / 38207213164
  (05:10–05:16 UTC, `053aabb`…`174efed`): the pre-attribution
  lock-guard reds above (the gate working) plus the round-11 lane's
  `notify-failure` workflow fix iterations — recorded by that lane.
- Run 38211036564 (06:07 UTC, `c3ec2d6`): REAL drift — the SUPERB
  credential-brokering train added `PBX_CONFIG.sipCredential` and
  `tests/configjs_check.py` (the browser E2E's exact-key gate) had not
  been taught it. Fixed same day by adding the key to the checker's
  typed key set; HEAD green at `3b63222` (run 38213939150).
- Local `nix flake check` broken-pipe (~11:00 CEST, telephony-messaging):
  infra flake — ~10 concurrent VM suites saturated one host mid-run;
  green on solo rerun. Mitigation: `nix run .#check-vm` runs the same
  VM suites sequentially (the local flake-check driver); CI is
  unaffected (one runner, one suite at a time by nix's own scheduling
  there).
- Run 43027908794 (2026-11-11 ~13:52 UTC, `5f366ca`): `telephony-lens`
  red — `pbx-lens` go-modules died fetching
  `go-cqrs-lite/metadata/v4@v4.7.3` from proxy.golang.org
  (`stream error: INTERNAL_ERROR; received from peer`); every other
  suite and job green (browser E2E skipped by design). Transient proxy
  class, no code defect; superseded the same day by the webphone
  v2.14.0 relock's own full run.

## Option A — required checks (recommended once infra-kills are resolved)

APPLIED 2026-11-14 (SUPERB M02; enforce_admins=false so the owner can
always push past a red; contexts updated to the CURRENT ci.yml job set
— the packet's two 2026-10-12 names missed the python-tests and
markers-history jobs added since). One command reverts:

```console
gh api -X DELETE repos/LarsArtmann/nix-international-telephony/branches/main/protection
```

The original packet (kept for the record):

```console
gh api -X PUT repos/LarsArtmann/nix-international-telephony/branches/main/protection \
  -H "Accept: application/vnd.github+json" \
  -F 'required_status_checks[strict]=false' \
  -F 'required_status_checks[contexts][]=nix flake check (eval, packages, VM test)' \
  -F 'required_status_checks[contexts][]=aarch64 VM test (telephony-boot, TCG)' \
  -F 'enforce_admins=false' \
  -F 'required_pull_request_reviews=null' -F 'restrictions=null' \
  -F 'allow_force_pushes=false' -F 'allow_deletions=false'
```

- `strict=false`: pushes are checked but not blocked by out-of-date
  branches (this repo pushes straight to main; no PR queue).
- `enforce_admins=false`: the owner keeps an escape hatch; the daemon's
  PAT push still gets blocked while red, which is the point.
- **Do not enable while the x86 infra-kill streak is live** — a killed
  run never completes its checks and would wedge every push for hours.
  The aarch64 job alone as required context is the safe interim:

```console
-F 'required_status_checks[contexts][]=aarch64 VM test (telephony-boot, TCG)'
```

## Option B — minimum: failure notification (no protection)

- Owner GitHub settings → Notifications → Actions → "Send me: Only
  notify for failed workflows" for this repo (personal setting, cannot
  be scripted with the repo token).
- Optional: a `failure()`-conditioned job step in `ci.yml` posting to
  the same webhook the `alerts.urlFile` telephony units use — say the
  word and it lands as a two-line workflow edit.

## What the agent lane already shipped (2026-09-30)

- README CI badge (pre-existing, verified present).
- This decision packet; nothing here is applied — applying is F28
  (owner sign-off first).

### 2026-12-03 to 12-07 ledger (attributed; source: `gh run view --json jobs` and job logs)

- Run 47151050256: the failure notification lane fired (the
  `notify-failure` job ran and reported). That is the first observed
  delivery of the 2026-12-02 lane.
- Runs 8959e45, 19ae416, 9455efa, 9703f3f, 67a05ca: five runner deaths
  at exactly 46 minutes of job lifetime, mid cross-arch eval. Infra,
  not code (step timestamps read).
- Run 47320448948 (push, 2026-12-04 10:55Z, `4522a60`): the eval step
  (7m46s) and the serialized VM phase (56m33s) were green; the step
  `nix flake check (aggregate verdict)` ended `cancelled` after 1m53s
  (`##[error]The operation was canceled.`). Infra; CI holds no verdict
  on `4522a60`. Last green run: 47268485298 at `308c4d7`; the delta to
  `4522a60` is docs-only.
- Real reds in the window, all fixed: `telephony-eval`
  "operator.port is not followed by every consumer" (`7d3fdc7`,
  `33c4a3b`, `bd1bc8e`); duplicate `name` attribute in
  `tests/noreg-gateway-splice.nix` (`52eabc8`); `python-tests` red on
  `7dd67e2`.
- Since 2026-12-04 09:39 nothing was pushed: the daemon's push is
  stalled behind its build gate (issue #4), so main carries no green
  run although the tree is locally green on every gate that was run
  (status report 2026-12-07 03:44).
