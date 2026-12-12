# SUPERB — retire the two Python apps into the Go apps (pareto plan)

> Point-in-time plan, 2026-12-11. Owner directive: `telephony-recordings-view`
> and `telephony-operator` are merged into `webphone` or `pbx-lens` — "do
> what makes the most sense" — as Go + templ on the logic level, not a
> wrapper around Python. Executed in daemon-free worktrees
> (`~/.cache/go-apps-merge/{lens,phone,stack,deploy}`) and landed per repo
> in one fast-forward, so no half-migrated state ever sits on a `main`.

## Facts the decision rests on (read, not assumed)

- The operator API serves two unrelated consumers from one Python process:
  the operator window (`/operator/`, `/operator-api/*`) and the per-extension
  phone API (`/phone-api/*`) that the webphone proxies to with the session's
  SIP credentials (`packages/telephony-operator/api.py`).
- webphone has no event-socket, CDR-CSV or voicemail-store code at all: its
  `internal/pbx` is an HTTP client for the phone API, and `/phone-api/` is a
  proxy (`internal/server/platform/proxy.go`). The island calls the same
  five `/phone-api/*` routes itself.
- pbx-lens already does, in Go + templ behind its own login: the paged call
  list, search, CSV export, per-call local recording streaming with Range
  (`http.ServeFile`), and an ops page. It has no recordings browser, no
  message inbox, no live-PBX health and no simulator.
- webphone's Admin tab already lists every thread across every line
  (`internal/web/views/admin.templ`), which is where the bridge delivers
  every inbound SMS/WhatsApp message. The operator's SMS tab is a strict
  subset of that surface.
- The deployment (`pbx-artmann`) tracks the stack's `main` and configures
  both Python surfaces (OIDC clients `pbx-recordings`, `pbx-operator`), so
  its host config moves in the same train.

## Decision: one home per capability

| Python capability (today)                                      | Home after the train                          | Why                                                                                                                                                                                  |
| -------------------------------------------------------------- | --------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Recordings browser (`telephony-recordings-view`, 377 lines)    | pbx-lens `/recordings`                        | The lens already streams each call's recording and reads the same tree; a second recording server with its own OIDC session layer was the split brain.                             |
| Operator window: Calls tab                                     | pbx-lens `/` (existing)                       | Same data, more features (search, detail, transcripts, Telnyx recordings).                                                                                                           |
| Operator window: SMS tab                                       | webphone Admin (existing)                      | Messaging is the webphone's domain; Admin is the cross-line inbox. A second message reader in the lens would be a second parser of the bridge JSONL.                                |
| Operator window: Health tab                                    | pbx-lens `/ops` + `/api/pbx-health`           | "How is the PBX doing" is an operator question; the ops page is the operator's state surface.                                                                                        |
| Operator window: Simulator tab + `telephony-dialplan-simulate` | pbx-lens `/simulate` + `pbx-lens simulate`    | An offline "what happens to a call" tool is call-insight territory; the CLI keeps the stack's `dialplan-sim` check.                                                                 |
| Phone API: voicemail + own history + credential proof          | webphone `internal/pbx` + native `/phone-api` | Its only consumer is webphone (login proof, voicemail panel, history, reports, admin CDR). The proxy hop and the Basic-auth brute-force damper disappear with the hop they guarded. |

Privilege notes, deliberate: webphone reads FreeSWITCH's state tree through
the same read-only bind + `telephony-fs` ACL group the operator API used, and
holds the event-socket password for three fixed command shapes (`user_data`,
`vm_read`, `vm_delete`). The lens holds it for two read-only status shapes.
Neither Go surface exposes a generic "run any command" method.

## Comprehensive plan (30–100 min tasks, dependency order)

| #   | Repo     | Task                                                                                                                                                                                 | Tier | Verify                                                                                                 |
| --- | --------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---- | ------------------------------------------------------------------------------------------------------ |
| 1   | pbx-lens  | Recordings browser: `GET /recordings` listing (`?d=`), `GET /recordings/file/{path...}` Range stream, traversal-proof resolution, nav link                                          | 1%   | Go tests (listing, traversal, 206/416), route-table pin, goldens                                       |
| 2   | pbx-lens  | Dialplan simulator engine `internal/dialplan` (conditions, break semantics, actions, transfers, IVR, DID detection) + the 15 specs from `tests/test_dialplan_sim.py`                 | 1%   | Ported table tests green; stack `dialplan-sim` lanes keep their grep pins                                                |
| 3   | pbx-lens  | CLI `pbx-lens simulate` (same flags and text/JSON output as `telephony-dialplan-simulate`)                                                                                           | 1%   | CLI test; 12 stack lanes                                                                                             |
| 4   | pbx-lens  | Live PBX health: narrow ESL status probe, sofia/gateway parsers, unit states, certificate expiry, `pbxhealth` view model + `/ops` cards + `/frag/pbx-health` + `/api/pbx-health` | 4%   | Parser tests over real `sofia status` text, ESL tests replayed from the stack's captured fixture, page golden           |
| 5   | pbx-lens  | `/simulate` page (templ form → server-rendered result)                                                                                                                               | 4%   | Golden + handler tests                                                                                                 |
| 6   | pbx-lens  | serve flags (`-dialplan-dir`, `-esl-password-file`, `-units`, `-tls-cert-file`), docs (FEATURES, DOMAIN_LANGUAGE, CHANGELOG, AGENTS), gates (lint, race tests, nix build)            | 4%   | `golangci-lint`, `go test -race`, docs counts, `nix build`                                                            |
| 7   | webphone  | Config `phone_api` block (all-or-nothing, fail-closed at boot), replace `phone_api_url`                                                                                              | 4%   | Config tests                                                                                                           |
| 8   | webphone  | `internal/pbx` native source: ESL client (3 fixed shapes), voicemail store reader (read-only sqlite), CDR CSV reader (both templates), audio opener with containment               | 20%  | ESL replay test over the captured fixture, store/CSV table tests                                                      |
| 9   | webphone  | Native `/phone-api/*` handlers (session-gated, owner-scoped, Range audio) replace the proxy; callers keep the seam (login proof, panels, reports, admin)                             | 20%  | Server tests ported from `proxy_test.go` + wire pins over the voicemail fixture                                       |
| 10  | webphone  | Island/types contract stays byte-identical (no JS change expected); docs, error registry, changelog, gates                                                                             | 20%  | Error registry fresh, smoke script, `buildflow`, `nix build .#webphone`                                               |
| 11  | stack     | Prove-before-lock both candidate revs; relock `webphone` + `pbx-lens`                                                                                                                 | 20%  | `nix build github:LarsArtmann/<repo>/<rev>#<attr>` green                                                            |
| 12  | stack     | Modules: webphone `phone_api` settings + ro-bind/ACL group/ESL credential; lens flags + credential; delete operator/recordings units, options, htpasswd, nginx routes               | 20%  | `telephony-eval`, `nix eval` of the demo + prod hosts                                                                 |
| 13  | stack     | Tests: phone-API VM suite against webphone; lens VM suite gains recordings browser, health, simulate; delete the six Python suites and the JS harness; `dialplan-sim` rides the lens | 20%  | The rewritten VM suites green                                                                                          |
| 14  | stack     | Delete both packages, `oidc_session.py`, checks, devshell/lychee refs; docs (README, FEATURES, AGENTS, DOMAIN_LANGUAGE, runbooks) + test counts                                      | 20%  | `doc_counts.py`, `markers_check.py`, `drift_alarm.py`, `nix fmt`, `nix flake check`                                   |
| 15  | deploy    | pbx-artmann: drop `operator`/`recording.serve`, obsolete IdP clients + groups, health probes → lens; relock                                                                 | 20%  | Deployment eval green; `gates-contract.nix`                                                                             |
| 16  | all       | Land atomically (fast-forward each main), read CI verdicts, annotate + archive this plan                                                                                            | 20%  | `gh run view` airtight verdicts                                                                                       |

## Explicitly out of scope (recorded so they are not re-derived)

- A second lens read model for message observations: messaging UI stays in
  webphone. Reopen only if an operator needs messages the bridge logged while
  webphone was down.
- A stack-owned vhost for the lens on a second domain: pbx-artmann already
  fronts it at `lens.artmann.tech`; the demo VM reaches the lens on its
  loopback.
- Extracting the ~120-line event-socket client into a shared Go module: two
  consumers in two repos; extract when a third appears.
- Deploying: `cmd/deploy` stays an owner action; this train proves the eval.

## Progress log

- 2026-12-11 01:40 — plan written; worktrees created.
- 2026-12-11 15:28 — snapshot: task 2 (dialplan engine in pbx-lens) green, 37
  top-level tests + 25 subtests, two whitespace lint findings left; task 1
  (recordings browser) written with three red web guards (skip-list guard
  17 → 20, nine page goldens, an unrelated tailwind corpus stamp); task 3
  (CLI) designed, not written; tasks 4–16 not started; nothing committed in
  any worktree; mains moved since the bases (+14 pbx-lens, +28 webphone,
  +27 stack, +6 pbx-artmann). Full state:
  [status report](../status/2026-12-11_15-28_retire-python-apps-into-go-apps-train-engine-green-nothing-committed.md).
- 2026-12-11 22:31 — snapshot: task 2 (dialplan engine) lint-clean under the
  system linter; task 1 (recordings browser) green (web package RC=0, nine
  page goldens regenerated, caching guard 17 to 20); five CLI error templates
  written but unreviewed; task 3 (CLI) not written; tasks 4 to 16 not
  started; two subagents killed by the Z.ai five-hour quota (resets
  2026-12-12 03:40:48); nothing committed; all four worktrees were
  fast-forwarded to their mains with the work preserved. Full state:
  [status report](../status/2026-12-11_22-31_retire-python-apps-train-recordings-green-engine-lint-clean-cli-blocked-on-zai-quota.md).
