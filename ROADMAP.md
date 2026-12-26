# Roadmap

> Long-term direction and raw ideas. Items here are NOT actionable tasks.
> When an idea is refined into bounded work, it moves to TODO_LIST.md.

## Themes

### 1. Production hardening & secrets

Make the stack safe to expose to the internet. Direction: no plaintext secret
ever lands in the world-readable Nix store; inbound trust is pinned to the
provider; the stack tells you when it is sick.

Raw ideas:

- Secret-manager integration story (sops-nix / agenix / FreeSWITCH
  DB-backed directory) replacing store-baked credentials — the module
  is manager-agnostic and the sops-nix recipe is shipped
  (`docs/secrets.md`, open question 1); the remainder is wiring it into
  an example host (owner-gated) and the DB-backed directory (theme 2)
- SSH posture live pass on the deployed host: one `ssh-audit` triage
  run and the Hetzner Cloud Firewall apply (the posture itself —
  per-user keys, per-host key selection, rotation procedure, host-key
  persistence — is documented in `docs/security.md`; the remaining work
  needs the real host)
- `nix.gc.automatic` on prod (small disk, growing closures); a
  trusted-users/substituter posture pass; an explicit FS
  `StateDirectoryMode` pin (documented 0750); a FreeSWITCH
  sound-compat drill before each nixpkgs bump (rides the monthly PR)
- OIDC lockout resilience (2026-12-09): a break-glass path for the
  native-OIDC surfaces (a time-boxed loopback/allowlist bypass), a
  surface-health probe that distinguishes "app up" from "login
  functional" (a synthetic login against the stub IdP — `/operator/healthz`,
  a listener probe of the operator app retired 2026-12-19, stayed green
  through 42 dead days), and an alarm on `sso_error=group` occurrences in
  the pbx-lens journal — the lens is the stack's OIDC consumer since the
  two Python apps left

Shipped from this theme: fail2ban SIP + nginx/443 scanner jails, the
security hardening guide (`docs/security.md`), the deeper edge
verification (5061 TLS handshake, loopback-only 8021, wsprobe as suite
assertions, manual-TLS runtime test, RTP port-range enforcement), and
the NAT advertisement runtime suite (`checks.telephony-nat`, 2026-09-24).

### 2. PBX feature depth

Grow from a dialtone-and-bridge PBX to one that replaces commercial offerings
for a small org. Direction: features stay declarative Nix options, never
interactive GUI state.

Raw ideas:

- DISA
- IVR nested sub-menus (menu → menu) when a real deployment asks
- Conference polish: MOH-when-alone profile option, pin-leg suite depth
- Gateway keepalive options (ping/pingMax/expiry) so REGED flaps are
  debuggable/avoidable in any NAT deployment
- Per-destination egress routing (country → gateway) once a second trunk
  exists; `register = false` peer-trunk dialplan leg
- Voicemail depth: transcription/summary (STT) on top of the mailer,
  HTML email template option, S3-compatible archive alternative;
  quota/retention knobs beyond the recordings retention (per-box
  quotas, retention-duty policy); custom greeting upload lane; MWI
  NOTIFY for hardware phones; PSTN remote-access voicemail check; a
  voicemail-DB backup assertion in `tests/backup.nix`; a voicemail PIN
  lockout damper (the operator API's SIP-credential damper left with the
  app on 2026-12-19; the webphone's session login is the door now)
- Announcement option for the shipped `*97` no-record dial
- `force_local_ip_v4` option for deterministic sofia binding (escape the
  auto-detect race outright); `apply-nat-acl` option when `natSipAddress`
  is set (edge-proxy mode)
- Feature ideas worth stealing from the fspbx trial (keep as reference
  only — the verdict is NixOS-first): fax/SMS app structure, ESL-integrated
  profile sync, their iptables + fail2ban default posture
  (`docs/research/2026-09-16_fspbx-trial.md`)
- Operator-surface depth (the pbx-lens since 2026-12-19, upstream repo):
  CDR freshness/vm-db-size/gateway-REG-age cards, hangup-cause decode +
  colors, auto-refresh, auth-cache TTL option, an SMS inbox (the operator
  window's SMS tab left with the app; the bridge's log stays the source);
  bridge-side: `parse_sms` bounded
  memory (`vm_delete` error-shape mapping left this list on 2026-12-19:
  the capture `tests/fixtures/esl-phone-api-exchange.json` shows a
  missing uuid answers `+OK`, so there is no error shape to map)
- Simulator depth: IVR menu modeling, `--when` datetime picker,
  `--tz`/UTC-anchored mode, per-leg recording links, host-side unit
  tests for the pure logic
- Fax depth: a T.38-capable trunk (DIDWW market a fax product, see
  `docs/providers/`) plus a dedicated fax DID routed to the fax extension
  and outbound `txfax` (nixpkgs' FreeSWITCH already ships `mod_spandsp`);
  mailer notification on received TIFF, T.38 posture note in deploy docs,
  TIFF/page-count validation helper. Receive-to-file and the webphone fax
  feed already ship (`fax.enable`, `fax.feed.*`)
- DB-backed directory (mod_pgsql + PostgreSQL) for large extension counts
- CDR to database; sounds at 16 kHz for better prompt quality
- Operator MMS media tab: the MMS lane itself SHIPPED via the Telnyx
  messaging bridge (2026-09-26/29 — media fetched, capped, staged under
  `/mms-media/<token>`, delivered to the webphone hook; posture held:
  HTTP-API-only, PBX blind —
  `docs/decisions/2026-09-17_mms-posture-http-api-only.md`). Remaining
  raw idea: surface the staged media in a pbx-lens tab if a
  human-ops need appears
- WhatsApp depth (the lane ships reply-only within the 24 h window; see
  open question 9 for the product direction): sticker outbound as a
  native kind (webp ≤ 100 KB) instead of document fallback — only if
  real usage appears; interactive outbound (buttons/lists) — not before
  a webphone UI lane exists; mapping inbound reactions to webphone-native
  reactions if such a concept appears there; conversation-window state
  tracking (derive last-inbound per contact so the webphone could WARN
  before the window closes instead of failing 502 after the fact);
  `whatsapp.account.update`/coexistence events (currently log-only —
  decide if any deserve surfacing in the pbx-lens); WhatsApp
  conversation-cost observability (pricing rides the JSONL payloads — a
  pbx-lens column is cheap once rows exist)

### 3. Web client maturity

Direction: the browser is a first-class phone, not a demo.

Raw ideas:

- Verify auto-reconnect live (kill nginx, watch backoff + re-register)
  — ideally folded into the browser E2E; the watchdog's auto path stays
  best-effort (reload recovery is the guaranteed backstop)
- Tree-shaken SIP.js bundle (import only needed modules)
- mod_verto as an alternative webphone transport (compiled into nixpkgs
  FreeSWITCH) — maybe drop the nginx proxy hop
- SIP.js version-bump path: evaluate the reconnect-hang against 0.22/0.23
  changelogs; FsAudioAgent
- Call-history export/clear button; UI languages beyond EN/DE (the
  strings table makes it cheap)
- Webphone-side channel affordances (upstream repo lane; the
  `whatsapp+<digits>` thread-tag contract is cross-repo pinned): a UI
  channel affordance beyond typing the `whatsapp:` prefix, and keeping
  `ParsePhone` letter-tolerant in their ids tests — the thread key
  collapses only while the sanitizer alphabet keeps letters and drops
  the colon
- Demo-VM smoke script for humans (register→call→recording in one
  command)
- Browser-suite ergonomics: wall-time reduction, failure dumps shipped
  as a CI artifact on red; depth candidates: wrong-password login path,
  multi-device (two browsers, one extension) call, call-history/DTMF
  asserts beyond the current media legs, voicemail deposit leg,
  `/events` SSE session-gating + buffering asserts and a CSRF-403 leg
  in `tests/webphone.nix`; tee full `nix flake check` logs to a file
  with a per-suite summary
- Consume upstream `scripts/webphone-smoke.py` as a cheap post-build
  smoke for contexts where full VM suites are overkill
- Three-browser attended-transfer E2E (RFC 5589 heavy leg); a demo
  video of the UI (website-launch pattern) once visual QA lands
- Push go-live (owner): the `webphone.push.*` facade and the
  `ringhook.*` dialplan ring hook ship; only the transport pick
  (ntfy vs FCM) and the token on a live host remain
- ASR go-live (owner): `webphone.asr.*` ships dark; the decision is the
  provider (whisper.cpp loopback vs Google STT v2 EU vs none)
- M12 summarize-button states pin in the browser E2E if `agent=true`
  is ever wired (the contract currently pins only Close)

### 4. Protocol & scale

Direction: correct behaviour at the network edge, then scale.

Raw ideas:

- IPv6 SIP profiles behind an `ipv6.enable` flag
- `freeswitch_exporter` + Grafana observability spike (metrics, not the
  ESL status page — P14 owns that); systemd network-restart linkage for
  freeswitch after address changes (operational nicety; network-online
  covers the boot case)
- Runtime validation for the shipped coturn turns:/DTLS listener
  (`turn.tls` is eval-verified only); QoS/DSCP marking options for RTP
- Kamailio edge proxy spike for large registration counts (time-boxed,
  defer until real load)
- Load-test spike (50 concurrent scripted REGISTERs, sofia reg limits);
  real-network WebRTC validation (webphone over LTE); external coturn
  reachability test; STIR/SHAKEN attestation grade check once the US
  number is live

### 5. Ecosystem & distribution

Direction: this stack should not stay a private flake.

Raw ideas:

- Upstream `services.telephony` to nixpkgs — the upstreamability
  checklist now lives in `docs/upstream.md`; a generated option-reference
  (`man`-style) dump would ride along
- Upstream fixes: the nix-ssh-config `KbdInteractiveAuthentication` issue
  is FIXED upstream (v0.1.3, pinned here); remaining nix-ssh-config
  upstreams: `prohibit-password` tri-state for `allowRootLogin`, a stance
  on agent/stream-local forwarding; the nixpkgs freeswitch
  `network-online.target` ordering PR is prepped in `docs/upstream.md`;
  also worth filing: qemu-vm's `diskInterface = "scsi"` emulates lsi53c895a,
  not virtio-scsi (documentation gap found by the metal-boot test)
- Upstream nix: the eager global-registry fetch aborting offline
  indirect-ref resolution (nix 2.34, worked around by the opsTools pin);
  virtiofsd `--rlimit-nofile` headroom so path-flake hashing becomes
  VM-testable again
- Repo plumbing: split CI into an eval/lint matrix vs the VM job for
  faster bisect; BuildFlow ergonomics (`watch`/`diff` in the dev loop);
  flake-update automation for the `webphone` input;
  a runtime `nix.nixPath` assert; ruff as the single Python formatter
  (treefmt); a pre-commit `*-DEBUG`-print ban under `packages/`;
  ahead-check wired into a timer or shell prompt; an advisory CI check
  when the webphone lock trails upstream main (stale-pin visibility);
  a `nix flake metadata` diff of tracked inputs surfaced in PR checks;
  browser E2E on webphone lock bumps (the eval-only flake-update PR
  cannot catch browser-only regressions); a binary cache
  (cachix/attic) for the VM-test closures — CI runs 20–60 min largely
  rebuilding them; a vulnix replacement (since 2026-09-29 it no longer
  crashes on NVD's retired 2.0 JSON feed but reports ~68 build-closure
  toolchain advisories — the accepted-noise class recorded in AGENTS.md; a
  quieter scanner wired into BuildFlow remains desirable) — or a
  different vulnerability scanner wired into BuildFlow; a tiny
  `scripts/doctor-host.sh` for the known host breakage classes (binfmt
  dir, store-path sandbox pins, buildflow binary staleness)
- nixpkgs lock fencing: `TRACKED_INPUTS` deliberately excludes nixpkgs
  (ride-along moves are expected) — decide whether a softer signal
  (warn-only, or a CHANGELOG-mention nudge for nixpkgs rides) is worth
  wiring beside the hard webphone/pbx-lens guard
- webphone staleness alarm: warn/fail when upstream webphone HEAD
  outruns the pinned rev by N commits (stale-pin visibility, decoupled
  from lock-guard)
- Python → Go ports (ruling 2026-12-02, issue #9): the operator API,
  the dialplan simulator and the recordings view were ported on
  2026-12-19 (pbx-lens and webphone hold the code). A remaining
  `modules/telephony` service ports when it needs a rewrite-sized change
  rather than a split; sketch the Go shape against the fleet stack
  (cqrs-htmx/httputil) in a STACK.md-grade record before any code;
  re-run `scc` after each port and update the Python-row baseline in docs
- Markdown corpus census (the 2026-12-09 `scc` table: 43.5k Markdown
  lines dwarf the code) — derive the per-directory split once, then
  decide whether any doc-class prune follows; not urgent
- Upstream webphone: propose splitting the daemon's bulk heuristic
  commits (the 10-file `27adf4e` mixed three contract moves in one
  commit — attribution archaeology cost a whole session)
- Serialize CI VM checks (the check-vm app pattern) if dialplan-class
  load flakes recur — cost: wall time; trade-off note first
- Round-12 folding of the archived round-10 tails + a post-incident
  provenance note for the markers machinery (docs-gate cluster)
- Machine-readable repo surface: `llms.txt` / generated index of flake
  options, VM suites (name, what it proves, how to run) and the runbook
  for AI sessions and integrators (steal-the-idea from Telnyx Builds;
  could be a flake check like `checks.docs-drift`)
- Docs-gate machinery (harvested 2026-10-12 from the markers-arm
  session): `markers_check --audit-history` verbose flag (per-file
  verdict-count timelines for retro-verification); summarize/cap
  decrease lists in findings for noisy histories; a marker-rendering
  round-trip gate (render archived markdown to HTML, assert strike and
  routed-verdict elements survive — rendering truth as a gate, not an
  audit); `cat-file --batch` for the arm only if it ever outgrows its
  2.3 s sweep; `errors="strict"` read mode with a clear failure for
  non-UTF-8 archived blobs; one archive-time checklist script that
  runs annotate → archive → check-rows as a single gate

### 6. Agent-calling integrations

Direction: the PBX is the telephony backend for a CV/agent pipeline
(`docs/providers/` requirement), not only for humans.

Shipped in this theme (2026-10-07/08): the inbound Gemini voice agent
(`services.telephony.agent` — DID interception, ESL call loop, per-DID
languages, transcript + recording, health watchdog; see FEATURES.md).

Raw ideas:

- Agent-call MVP spike, human-in-the-loop half: event-socket originate
  - human bridge (warm-transfer/whisper patterns) — the inbound-answer
    half shipped with the voice agent
- Telnyx agent tooling evaluation: `@telnyx/agent-cli`, the MCP
  endpoint, no-key demo endpoints — against raw Call Control
- Outbound-agent guardrails: per-trunk cost caps (didlogic
  max-call-cost as the model spec), anti-spam compliance (STIR/SHAKEN,
  in-country CLI rules)

## Non-goals

Things we are deliberately NOT pursuing and why:

- **FusionPBX / FreePBX packaging:** PHP applications with interactive
  installers; not sanely Nix-packageable. The generated-XML approach replaces
  them.
- **Emergency calling (911/112):** needs a provider package and verified
  address handling. The README disclaimer stays until that exists; do not rely
  on this PBX for emergency calls.
- **GUI admin panel:** declarative Nix options are the interface; GUI state
  contradicts the hermetic-config principle.
- **Kamailio scale-out (for now):** YAGNI at v0.1 load levels; revisit when
  registration counts demand it.

## Open questions

Unresolved decisions that gate TODO_LIST work; answers belong in TODO_LIST
items once made.

1. **Secrets tooling (answered 2026-08-22):** the module is manager-agnostic —
   `*File` options render at service start from runtime files; sops-nix is
   the documented recipe direction (soft migration, no hard dependency).
   Remainder closed by default 2026-08-22: standalone recipe doc landed
   (`docs/secrets.md`); wiring sops-nix into the example host stays out
   until the owner asks for it.
2. **Real ITSP (answered by adoption):** Telnyx is the primary trunk —
   paid tier, live US DID, Call Control app + outbound profile (verified
   against the live API 2026-09-14); first calls pending the deploy lane.
   DIDWW (failover + emergency calling) and Zadarma (budget DIDs) remain
   documented options in [`docs/providers/`](docs/providers/README.md).
   Both digest and IP-peer wiring are supported by `gateways`
   (`allowedCidrs` + `firewall.restrictExternalTo` for IP-peering).
3. **Browser E2E appetite (answered 2026-08-22):** added now — two chromium
   instances run a real 1000→1001 WebRTC call. Kept OUT of the default
   `checks` gate (closure cost); a manual `workflow_dispatch` CI job runs it
   on demand (default 2026-08-22). Promoting it to periodic or per-push
   gating remains an owner call.
4. **Primary deployment target (answered 2026-08-29):** public VPS — owner
   picked Hetzner Cloud (EU latency, IP-on-interface so no `natAddress`,
   traffic included) with ACME/Let's Encrypt. The ACME port-80 firewall gap
   this question gated was already fixed (edge.nix opens 80 in acme mode,
   regression-tested in `tests/eval.nix`); LAN/self-signed stays available as
   a mode, not the first target.
5. **Recording-consent posture (answered 2026-09-16):** record ALL calls
   by default, consent risk accepted by the owner — the first real
   traffic is ungated; revisit only if the deployment's jurisdictions
   (PL/DE/US legs) demand notification.
6. **`services.qemuGuest.enable` on prod (open):** panel screenshots /
   graceful shutdown convenience vs minimal unit graph; does not affect
   networking.
7. **Webphone lock governance (answered 2026-09-30 by shipping):** lock
   moves had happened unattributed (the 13:52 daemon commit of
   2026-09-24; the unrecorded 18:41 move) and one imported upstream
   breakage. The answer is ride-main WITH a guard: `scripts/lock_guard.py`
   (wired as `checks.lock-guard` 2026-09-30) fails any eval where the
   webphone rev lacks a CHANGELOG attribution line, and since 2026-10-07 a
   commit-msg hook (`scripts/lock_move_hook.py`) blocks unattributed lock
   moves on hand-authored commits. Tag-pinning stays the considered
   exception only if a guard-proof incident recurs (first caught-live
   case: the 2026-10-12 `db741fd` move went red on origin within the
   hour — the guard working as designed).
8. **aarch64 emulation on evo-x2 (open, 2026-09-25):** keep it (then
   the host config moves to module-managed `boot.binfmt.emulatedSystems`
   — self-healing tmpfiles, no hard store-path pins) or drop it
   (`extra-sandbox-paths` loses `/run/binfmt`; builds get simpler)?
   Either way, the current hand-rolled half-state breaks every sandboxed
   build after a reboot until root fixes it.
9. **WhatsApp product direction (open, 2026-09-30):** adjunct channel
   (reply-only inside the 24 h customer-service window — the shipped
   posture) vs first-class lane (template sends for business-initiated
   conversations). If templates: where does selection live — webphone UI
   (upstream repo work) vs a bridge magic-syntax (false-positive footgun
   on ordinary text) vs portal-only forever? A cross-repo product
   decision; also gates whether a live WABA even exists yet (owner-only
   knowledge — Meta business verification can take days).
10. **WhatsApp number topology (open, 2026-09-30):** should WhatsApp
    ride the SAME number as SMS/voice (one number, three services —
    Telnyx supports it) or a dedicated number? Affects the prod-host
    example, the docs recipe, and whether the WhatsApp numbers (`messaging.whatsapp.dids`)
    ever differ in practice.
