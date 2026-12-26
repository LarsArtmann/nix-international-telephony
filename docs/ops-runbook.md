# Ops Runbook

Operating procedures for a host running the `services.telephony` module.
Option names are stable identifiers — check `README.md` for their meaning
and defaults. All commands assume a root shell on the PBX host.

## Service inventory

| Unit                                  | What it does                                                                                                                                                                                                                                       |
| ------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `freeswitch.service`                  | The PBX (sofia SIP profiles, dialplan, voicemail, recordings)                                                                                                                                                                                      |
| `webphone.service`                    | The webphone app (v2 Go binary: UI shell, sessions, messages/fax/voicemail tabs) on loopback :8080                                                                                                                                                 |
| `nginx.service`                       | TLS vhost reverse-proxying the webphone, `wss` proxy at `/sip`                                                                                                                                                                                     |
| `coturn.service`                      | STUN/TURN relay for WebRTC media                                                                                                                                                                                                                   |
| `telephony-tls.service`               | `tls.mode = "self-signed"` only: renders the throwaway cert at boot                                                                                                                                                                                |
| `telephony-fs-cert.service` + `.path` | `tls.mode = "acme"` only: provisions the cert to FreeSWITCH, re-runs on renewal                                                                                                                                                                    |
| `telephony-webphone-env.service`      | Only when a file-sourced secret exists (`turn.authSecretFile`, `webphone.crm.tokenFile`, `webphone.push.ntfy.tokenFile`, `webphone.asr.tokenFile`): renders the umask-077 webphone env file once at boot                                           |
| `telephony-recordings-dir.service`    | Creates the shared recordings dir (`root:telephony 2770`) before FreeSWITCH                                                                                                                                                                        |
| `telephony-esl-auth.service`          | When the webphone's phone API or the lens health cards read the event socket: renders the one shared password file `/var/lib/telephony/esl-password` (`root:webphone` 0640, or `root:root` when only the lens reads it) before the webphone starts |
| `telephony-recording-retention.timer` | Daily prune of recordings past `recording.retentionDays`                                                                                                                                                                                           |
| `sshd.service`                        | Hardened keys-only SSH (nix-ssh-config input); demo VM: `ssh -p 2222 root@localhost`                                                                                                                                                               |
| `telnyx-webhooks.service`             | Only when `messaging.enable`: the Telnyx messaging bridge on loopback :8069 — webhook receiver, webphone message bridge, outbound SMS/MMS gateway (see the Messaging bridge section)                                                               |
| `pbx-lens.service`                    | Only when `pbx-lens.enable`: the call-history index, PBX health cards, dialplan simulator and recordings browser on loopback `127.0.0.1:8300` (see the pbx-lens section)                                                                           |

Everything is declarative: the recovery action for any broken oneshot is
usually "fix the option, `nixos-rebuild switch`", not manual surgery.

## On-host tooling

The host shell ships an operator baseline
(`services.telephony.opsTools.enable`, on by default), so the procedures
below work without ad-hoc installs. `curl`, `strace` and `ss` come with
the base system; `fs_cli` ships with the freeswitch package.

| Need                             | Tool on the host                                  |
| -------------------------------- | ------------------------------------------------- |
| System monitor                   | `btop` / `htop`                                   |
| DNS (CAA ladder, propagation)    | `dig`                                             |
| On-wire SIP/RTP capture          | `tcpdump` (e.g. `tcpdump -ni ens3 udp port 5060`) |
| JSON (lens JSON APIs, SMS JSONL) | `jq`                                              |
| Port/fd owner                    | `lsof` (plus `ss -ltnp`)                          |
| SQLite (sofia/voicemail DBs)     | `sqlite3`                                         |
| Cert/TLS inspection              | `openssl` (`x509`, `s_client`)                    |
| Scratch editing, long sessions   | `vim`, `tmux`                                     |
| FreeSWITCH control               | `fs_cli` (cheat-sheet below)                      |

For anything else, the flake nix CLI is enabled and the `nixpkgs`
registry entry is pinned to the exact source the running system was
built from (no drift, no network to resolve):

```console
nix run nixpkgs#ngrep -- -d any -W byline port 5060
```

Mind the spelling: it is `nixpkgs` (with the s) — a `nixpkg` ref fails
with "cannot find flake 'flake:nixpkg' in the flake registries".

Two failure shapes to recognize before suspecting the network:

- `cannot find flake 'flake:nixpkgs'` **with the spelling right and the
  host offline** is the global-registry abort: nix eagerly fetches the
  global registry for any indirect ref and a failed download aborts the
  whole lookup even though the local pinned entry matches exactly. The
  baseline prevents it (`nix.registry.nixpkgs` pinned to the system's
  own nixpkgs source + `nix.settings.flake-registry = ""`); if you see
  it, the host predates the baseline — rebuild.
- `experimental Nix feature … disabled` — the flake CLI's
  experimental features are part of the same baseline; same remedy.

## fs_cli cheat-sheet

The event socket listens on `127.0.0.1:8021` only; the password is your
`services.telephony.eventSocketPassword`. On the production template (and
any `eventSocketPasswordFile` deployment) the password lives in a runtime
file — read it with `$(cat …)` so it never lands in your shell history.
On a deployed host the ops-tools wrapper (`services.telephony.opsTools`)
already provides `-H 127.0.0.1` and `-p`, so bare `fs_cli …` just works.
Shell alias for the rest of this page (and for any box WITHOUT the
wrapper — `-H` is REQUIRED: fs_cli's builtin profile has an EMPTY host,
so a bare call dies `Error Connecting []` against a healthy socket):

```console
# eventSocketPasswordFile deployments (path: the host's secretsDir,
# /var/lib/telephony-secrets as the prod template ships it):
fs_cli() { fs_cli -H 127.0.0.1 -p "$(cat /var/lib/telephony-secrets/telephony_event_socket)" -x "$1"; }
# plain eventSocketPassword deployments: inline it instead
# fs_cli() { fs_cli -H 127.0.0.1 -p "<eventSocketPassword>" -x "$1"; }
```

Status and inventory:

```console
fs_cli "sofia status"                          # profiles + gateways overview
fs_cli "sofia status profile internal"         # bindings, TLS, context
fs_cli "sofia status profile internal reg"     # registered SIP devices
fs_cli "sofia status gateway <name>"           # ITSP trunk REG state
fs_cli "show channels"                         # active calls (0 total = idle)
fs_cli "show detailed_calls"                   # calls with codecs/addresses
fs_cli "status"                                # FS version, uptime, CPU
```

Live calls and users:

```console
fs_cli "show channels"
fs_cli "uuid_dump <uuid>"                      # one call, every variable
fs_cli "user_data 1000@<domain> param password"  # directory lookup
fs_cli "hupall"                                # hang up every call
fs_cli "originate loopback/9196 &park()"       # dialplan smoke test (echo)
```

Logging and tracing (all reset by a FreeSWITCH restart):

```console
fs_cli "console loglevel debug"                # verbose dialplan EXECUTE logs
fs_cli "console loglevel info"                 # back to normal
fs_cli "sofia global siptrace on"              # full SIP messages on console
fs_cli "sofia global siptrace off"
journalctl -u freeswitch -f                    # console output lands here
```

Profile and gateway maintenance:

```console
fs_cli "sofia profile internal restart"        # re-reads TLS material on 5061
fs_cli "sofia profile external rescan"         # re-reads gateway config
fs_cli "sofia profile internal flush_inbound_reg"  # drop stale registrations
fs_cli "reloadxml"                             # re-read the (immutable) XML
```

Note: the generated config lives in the Nix store and is read-only at
runtime — never edit it on disk; change the Nix options and rebuild.

## Event-socket captures (test fixtures, 2026-12-03)

The test stubs answer from real captures, `tests/fixtures/esl-*.json`.
To take a new one:

1. Start a throwaway instance on the dev box, not on a deployed PBX:
   `freeswitch -conf <dir> -nc` with a minimal `freeswitch.xml`; the
   loaded modules were logfile, event_socket, sofia, dptools, commands,
   sndfile and tone_stream, and the event socket bound loopback
   `127.0.0.1:18021` (not the production 8021). The minimal config is
   not in the tree yet; write it next to the capture when you take one.
2. One Python client on a raw TCP socket: send commands verbatim, write
   every byte the socket returned, leave LF line endings untouched.
3. Keep `command/reply` and `api/response` frames verbatim with header
   order; drop `text/event-plain` frames.
4. Replace the live channel uuid, the recording path and the hostname
   with `<UUID>`, `<REC-PATH>` and `<HOST>` before committing. Record
   the FreeSWITCH version and store path, the date and the method in the
   fixture's `capture` / `date` / `method` fields.
5. `uuid_record` needs a real sofia leg (a loopback leg answers
   `-ERR Cannot record session!`); every API verb is sent with the
   `api` prefix. Long-form: docs/lessons/vm-testing.md.
6. Extend the capture BEFORE extending a stub: `tests/esl_capture.py`
   refuses a command the capture never held.

## Health checks

One-liners for a monitoring script or a post-deploy gate (all must succeed):

```console
systemctl is-active freeswitch nginx coturn
fs_cli "sofia status profile internal" | grep -q "5060"
ss -ltn | grep -q ':5061'                       # SIP TLS listener
ss -ltn | grep -q ':7443'                       # sofia wss (nginx /sip proxies here)
curl -fsS https://<domain>/config.js >/dev/null # web config served
curl -fsS https://<domain>/ >/dev/null          # webphone served
fs_cli "originate loopback/9196 &park()"        # dialplan executes
fs_cli "hupall"
```

Listening ports — the canonical table (loopback-only listeners marked `lo`;
"module" = opened by `services.telephony.openFirewall`, so also allow it in
any hoster/VPS firewall):

| Port        | Process           | Purpose                                                                             |
| ----------- | ----------------- | ----------------------------------------------------------------------------------- |
| 22          | sshd              | operator SSH (hardened keys-only; not a telephony port — opened by the sshd module) |
| 80          | nginx             | ACME HTTP-01 challenge + redirect to https (module, acme mode only)                 |
| 443         | nginx             | webphone, `config.js`, its `/phone-api`, `wss://<domain>/sip` proxy (module)        |
| 5060        | sofia             | internal SIP UDP/TCP (softphones) (module)                                          |
| 5061        | sofia             | internal SIP TLS (module)                                                           |
| 5080        | sofia             | external profile: ITSP trunk (module; restrict with `allowedCidrs`!)                |
| 7443        | sofia (`lo`)      | internal wss — nginx terminates browser wss and re-origins TLS here                 |
| 8021        | freeswitch (`lo`) | event socket (fs_cli)                                                               |
| 3478        | coturn            | STUN/TURN (module, with `turn.enable`)                                              |
| 49160–49260 | coturn            | TURN relay range (module, with `turn.enable`)                                       |
| 16384–16584 | sofia             | RTP media, `rtp.startPort`–`rtp.endPort` (~2 ports per leg; module)                 |

A dead webphone with working softphones is almost always the wss hop:
check `ss -ltn | grep 7443` and `journalctl -u nginx -u freeswitch | grep -i sip`.
FreeSWITCH silently drops SIP whose Via transport mismatches the connection
transport — the browser path only works end to end over wss.

The webphone itself is the end-to-end check: register extension 1000 and
dial `9196` (echo test) — you should hear yourself within a second.

## Monitoring

`services.telephony.monitoring.enable` runs a `telephony-health.service`
oneshot on a timer (`monitoring.intervalSec`, default 60 s). A failed
unit IS the alert — the journal line names the sick component:

- event socket unresponsive — FreeSWITCH is dead or wedged
- `profile internal/external is not RUNNING` — sofia lost a profile
- `gateway <name> is not REGED` — the ITSP registration is down
  (only gateways with `register = true`; disable the check while
  bringing a trunk up with `monitoring.requireGatewayReg = false`)
- `telephony-health: webphone /healthz probe failed` — webphone itself
  is not ready: its database or blob store, its event journal, or a
  FAILED projection worker (webphone holds `/healthz` at 503 and names
  the worker; check `journalctl -u webphone` for
  `projection dead-lettered an event` and the boot-time depth warning).
  A revoked CRM token also fails this probe (2026-12-03: the check
  holds no memo for a failure, a success is remembered 10 s). So does
  a dead chat receiver loop (2026-12-04: the `chat-loops` check names
  the lane, e.g. `chat receiver loop exited: matrix` — journal line
  `chat receiver loop exited`). That 503 means INTAKE is down (matrix /
  signal messages are not received); calls, SMS and the web UI keep
  working, so page on it as a messaging outage, not a phone outage.

Point your notifier at the unit: `OnFailure=` of `telephony-health.service`,
a systemd unit monitor, or a journal shipper. Manual run:

```console
systemctl start telephony-health.service    # exit 0 = healthy
journalctl -u telephony-health -n 5         # what failed, if it did
```

The check talks to the event socket over loopback only (the unit's
network access is firewall-scoped to localhost); the password comes
from `eventSocketPassword`/`eventSocketPasswordFile` like every other
consumer.

## Clock behavior (date-time routing)

FreeSWITCH's internal clock is monotonic-plus-offset: it never follows a
BACKWARDS system-clock jump, and big corrections are only picked up on a
restart. After an NTP correction or manual `date -s` on the host, run
`systemctl restart freeswitch` or time-window dialplan conditions
(`ringGroups.<n>.timeWindow`) keep evaluating with the stale time.

## SIP scanning and fail2ban

`services.telephony.fail2ban.enable` wires a jail that watches
FreeSWITCH's log file (`/var/lib/private/freeswitch/log/freeswitch.log` (the host-visible path of the DynamicUser state dir)) for
the source-verified auth-failure line
(`SIP auth failure (REGISTER|INVITE) ... from ip X` — emitted only
because the generated profile sets `log-auth-failures=true`) and bans
repeat sources (defaults: 5 failures / 10 min → 10 min ban; tune
`fail2ban.maxretry/findtime/bantime`). Inspect it live:

```console
fail2ban-client status freeswitch-sip    # jail state + banned list
fail2ban-client set freeswitch-sip unbanip <ip>
```

With the webphone served, `fail2ban.nginxScanner` (default on) adds the
`nginx-scanner` jail: repeated scanner probes (wp-login/phpMyAdmin/
.env/...) against the HTTPS vhost earn a 443 ban. Same commands against
`nginx-scanner` inspect or unban it.

Honest posture — what fail2ban does NOT do here:

- **Digest auth is the real gate.** A banned-or-not scanner cannot place
  calls or register without valid credentials; the jail only cuts the
  noise (log volume, CPU per challenge) and slows credential stuffing.
- The filter counts only _failures_; the normal first-REGISTER
  `SIP auth challenge` line is deliberately not matched, so healthy
  phones never accumulate strikes.
- The jail tails the log FILE, not the journal — after startup
  FreeSWITCH's console logger detaches and post-startup lines (like
  the auth failures) never reach the journal. If you rotate or move
  the log, keep the jail's `logpath` in sync.
- Lockout risk is real: an operator mis-typing a password 5× gets
  banned; unban with the command above.

## Probing the wss path with wsprobe.py

When the webphone is dead but ports answer, the decisive tool is
[`tests/wsprobe.py`](../tests/wsprobe.py) in the repository: a stdlib-only
client that performs the full WebSocket handshake and sends hand-rolled
REGISTER frames by hand, printing everything that comes back. It isolates
the exact layer that fails without a browser in the loop.

Copy it to the host, adapt the constants, run with the bare python3:

```console
# on the PBX host, as root
sed 's/pbx\.test/<your-domain>/g' tests/wsprobe.py > /tmp/wsprobe.py
python3 /tmp/wsprobe.py            # probes both targets below
python3 /tmp/wsprobe.py direct     # only sofia's wss listener, 127.0.0.1:7443
python3 /tmp/wsprobe.py proxied    # only the nginx https/wss hop, 127.0.0.1:443
```

Reading the output, per target:

| Line                        | Healthy                                           | Meaning when it is not                                                 |
| --------------------------- | ------------------------------------------------- | ---------------------------------------------------------------------- |
| `handshake: 'HTTP/1.1 101'` | Upgrade accepted                                  | 4xx/5xx: nginx location or upstream wrong; `<os error>`: TLS/port dead |
| `after-register-WSS: …401`  | REGISTER reached sofia (digest challenge follows) | Nothing/timeout: Via-transport drop or the proxy ate the frame         |
| `after-register-WS: …`      | Mirror control: may be dropped silently           | If WS answers like WSS does, transport enforcement is OFF somewhere    |
| `after-ping: …PONG`         | ws read loop alive                                | No PONG: the connection's read loop is dead, not just SIP              |

The decisive pattern: `after-register-WSS` shows a `401` challenge (good —
the REGISTER reached sofia; the browser only needs to answer it with
credentials) while `after-register-WS` stays silent (FreeSWITCH enforcing
the Via/connection transport match, as it must). The reverse — WSS silent —
is the smoking gun for the classic proxy misconfiguration (a plain-ws hop
in front of a wss transport).

## Webphone failure playbook

The browser E2E suite (`legacyPackages.telephony-browser`) built this
decision tree from real failures; work it top to bottom:

1. **Page does not load / blank** — `curl -kI https://<domain>/`:
   502 → `webphone.service` down (`journalctl -u webphone`) or the vhost
   proxy wrong; 404 → vhost routing; certificate error →
   `tls.mode` wiring (self-signed: `telephony-tls.service` ran?).
2. **`/assets/vendor/sip.min.js` 404s or answers something odd** — the
   bundle ships inside the app under `/assets/`; the `= /sip` location
   must stay an EXACT match (`location /sip` would capture the bundle
   path and forward it to sofia, which answers 400 — this ate a whole
   session once).
3. **Login spins, never registers** — run wsprobe (above). If WSS is
   dropped silently, fix the proxy hop (TLS upstream to 7443); if the
   handshake fails, fix nginx; if 401 never arrives at sofia
   (`journalctl -u freeswitch | grep REGISTER` + `sofia global siptrace
   on`), the credentials/splice path is broken: check
   `grep '@TELEPHONY_' /var/lib/freeswitch/conf/directory/default.xml`
   (must be EMPTY — placeholders already substituted).
4. **Registers, call fails instantly** — `fs_cli "show channels"` while
   dialing: no channel → INVITE rejected before the dialplan (candidate
   ACL: `apply-candidate-acl localnet.auto` must be on the internal
   profile); channel appears then dies → dialplan (see gateway table
   above for 603/503/404 meanings).
   ACL diagnosis note (2026-10-06): `fs_cli "reloadacl"` re-reads
   `acl.conf` from the STORE path — the config tree is read-only
   (NixOS), so there is no runtime API to mutate ACLs. To CHECK the live
   ACL set, read the store file the profile loads (`sofia status profile
   <name>` names its config dir); to CHANGE one, edit the flake and
   switch — a `reloadacl` after a switch picks the new store file up
   without a sofia restart.
5. **Call connects, no audio** — one-way media: TURN allocation failing
   (`curl -fsS https://<domain>/config.js` must carry a TURN entry with a
   FUTURE-looking expiry username) or the RTP port range firewalled.
6. **Browser-side evidence** — open the page with devtools: console
   errors (CSP violations point at the vhost header), the Network tab's
   `wss://<domain>/sip` frame list (steady REGISTER re-sends without 401
   = frames eaten upstream), and `window.PBX_CONFIG` in the console
   (must carry the domain and TURN servers — else `/config.js` failed to
   load). The E2E suite's automated dumps replicate exactly these views
   (console, webphone event log, chromedriver log, raw WS probe) — when
   filing an issue, attach what `nix build -L
   .#legacyPackages.x86_64-linux.telephony-browser` printed; it usually
   contains the answer already.

### E2E measurement model (2026-09-23 FOUC harness lessons)

Two facts about chromedriver govern every scenario that asserts on
page load or theme state; both cost a ~6-min VM run to learn, neither
should cost another:

- **The driver is blind mid-navigation.** Chromedriver executes
  nothing while the page is navigating, so any driver-side polling
  loop observes NOTHING during exactly the window a FOUC/theme test
  measures. Recorders must run IN the page:
  `addScriptToEvaluateOnNewDocument` installs a tick counter before
  any document script, and the assertion counts ticks from the DOM
  after load (the THEME-PAIR tick recorders in `browser-e2e.py`).
- **Soft reloads dodge blocks via cache.** `navigate().refresh()` is
  served from cache and never re-hits the URL-level request blocks a
  scenario may rely on to force a fresh load — only
  `Page.reload {ignoreCache: true}` actually re-fetches
  (`theme-preload.js` included).

Debugging posture: INSTRUMENT FIRST. When a scenario fails, the first
follow-up adds the state-timeline + document-truth + server-truth dump
(the PAIR1-DIAG pattern, kept in `browser-e2e.py` as the permanent
failure-path diagnostic) — it turned an unfixable-looking FOUC flake
into a 20-minute fix after two theory-driven fix attempts had each
burned a VM run.

### E2E runner user unit (solo-rule enforcement, 2026-11-07)

The browser E2E runs SOLO — concurrent nix builds reproduced the
load-flake class twice (concurrent red, solo green, both 2026-11-07).
This systemd USER unit runs the suite and refuses to start while any
other nix build holds the machine (the wrapper is the guard, not the
unit):

```ini
# ~/.config/systemd/user/telephony-browser-e2e.service
[Unit]
Description=Browser E2E suite (solo-gated)
ConditionPathExists=%h/projects/nix-international-telephony/flake.nix

[Service]
Type=oneshot
# The wrapper exits 75 (EX_TEMPFAIL) instead of starting when another
# nix build is active — pair with a timer's OnFailure=nothing and retry
# later, or run the unit by hand at a quiet moment.
ExecCondition=/bin/sh -c '! pgrep -f "nix build|nix flake check" >/dev/null'
WorkingDirectory=%h/projects/nix-international-telephony
ExecStart=/bin/sh -c 'nix build -L .#legacyPackages.x86_64-linux.telephony-browser --no-link; echo "exit: $?"'
TimeoutStartSec=2700
```

Enable with `systemctl --user daemon-reload && systemctl --user start
telephony-browser-e2e.service`. The same shape carries the fast lanes:
`.#legacyPackages.x86_64-linux.telephony-theme` (theme-FOUC only,
minutes — for markup/theme relock deltas; its green never substitutes
for the full suite's; FIRST GREEN RUN 2026-11-08, marker
`E2E-THEME-ONLY-DONE`, rc=0) and
`.#legacyPackages.x86_64-linux.telephony-passkey`
(the WebAuthn ceremony E2E, also solo-gated; the enroll leg is
BLOCKED on the upstream WebAuthn options wire contract — go-cqrs-lite
issue #120 — until that lands the suite proves the boot/restart/
projection/mint legs only).

## Dynamic SIP directory (webphone credential brokering, 2026-10-12)

With `telephony.directory.mode = "xml_curl"` the PBX no longer holds
extension SIP passwords for webphone-served extensions: each session
REGISTERs with a credential DERIVED from the webphone session token
(`base64url(HMAC-SHA256(secret, token))`), and FreeSWITCH validates it
by asking, per REGISTER, the `fs-directory.service` bridge, which
proxies webphone's `GET /internal/directory/{extension}` (loopback +
`webphone_directory_secret`, a shared.nix fsSecret, presented as HTTP
Basic `webphone:<secret>` — mod_xml_curl 1.11.1 has no bearer scheme;
the bridge also accepts Bearer for probes) into a
directory XML document. Logout revokes the credential at the next
REGISTER — no PBX-side state.

- **Fall-through is the safety net.** The bridge answers `<not-found/>`
  for ANY failure: unknown extension, no live session, webphone down,
  timeout. FreeSWITCH then consults the NEXT binding, the static
  fallback, which under xml_curl mode carries ONLY
  `telephony.directory.staticFallbackExtensions` (operator-declared).
  Static extensions (operator console, ring groups) therefore keep
  working with their file passwords even while every webphone session
  is dynamic. Under `mode = "static"` the bridge unit is not built and
  the static directory carries ALL extensions — byte-identical to the
  pre-broker behavior (eval-golden pinned).
- **ROLLBACK (the <2 min drill):** set
  `telephony.directory.mode = "static"` and rebuild/switch. FreeSWITCH
  re-reads the full static directory; every extension registers with
  its file password again. The xml_curl load and `xml_curl.conf.xml`
  stay rendered but harmless (the static directory is authoritative
  again). No secret rotation needed — the derived credentials die with
  their sessions.
- **Fail-closed posture:** the bridge answers 503 (and FreeSWITCH
  falls through to the static fallback) when the systemd
  `LoadCredential` secret is missing or a PLACEHOLDER, or
  `directory.webphoneUrl` is unset — a directory that half-works is
  worse than one that is down. Every REGISTER re-queries: no caching
  anywhere between sofia and webphone (revocation latency).
- **The FS package needs mod_xml_curl:** nixpkgs' default FreeSWITCH
  module set omits `xml_int.curl`, so the stack's `pbx.nix` mirrors the
  default list plus exactly that module. If a future nixpkgs changes
  its default set, the mirrored list must be re-diffed — a dropped
  module fails LOUDLY (sofia gone: nothing registers; curl gone: the
  dynamic-directory VM test goes red).

## Webphone error contract (2026-09-22)

What each send-failure surface MEANS, for the operator reading logs or
screenshots — and the rules anyone changing error text must know.

**Probe failures** (2026-12-04; the mirrored home is webphone's
`docs/error-contract.md` and its README troubleshooting section):
`/healthz` answers 503 naming the failing check when the database, the
blob store, the event journal, a projection worker, the CRM seam (token
revoked) or a chat receiver loop fails. A FAILED PROJECTION WORKER pages:
it holds `/healthz` at 503 until `webphone.service` restarts, and the
poison event stays in the dead-letter queue for a deliberate replay
(fix the handler first). Check `journalctl -u webphone` for
`projection dead-lettered an event`.

**Status + copy semantics** (message and fax lanes share one ladder in
webphone's `actions.go`; families drive it since the 2026-09-22 train):

| Surface                                                             | Meaning                                                                                                            | Operator action                                           |
| ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------- |
| 422, service-English reason ("message longer than 1600 characters") | user's input was refused before any provider traffic                                                               | none — the user can fix it themselves                     |
| 422, "The provider refused it: …" (since 2026-09-23, train E)       | the provider ANSWERED with a 4xx reason (content policy, invalid destination) — input feedback, not a system fault | read the reason; it is the provider's own text            |
| 502, "…gateway did not answer. Try again"                           | transport/outage: nothing answered, or the provider answered 5xx (their side failing — same arm)                   | retry; then check the gateway service and provider status |
| 503 with an actionable "not configured / write to …" text           | capability fail-closed (missing secret, unwired lane)                                                              | follow the text (it names the file/unit)                  |

**The string contract**: in webhook-gateway mode the webphone renders the
gateway's `{"error": "…"}` text VERBATIM in its panels and toasts. On the
pbx deployment that gateway is the `telnyx-webhooks` bridge — rewording a
bridge error message is a user-visible contract change, not cosmetics.
The bridge's honest limits (all 422, all naming the fix): request bodies
over 8 MiB, MMS attachments totaling over 1 MB (600 KB carrier-safe),
HEIC photos (iPhone: Settings → Camera → Formats → Most Compatible),
genuinely unsupported types (the allowed list is in the message).

**Log vocabulary**: webphone send failures log
`<lane> send rejected by provider` (Warn, provider answered 4xx) or
`<lane> send gateway failure` (Error — transport, or a provider 5xx
ANSWER, which classifies transient and lands on this arm since
2026-09-23) with a `family=` field — `rejection` (user-fixable),
`transient` (retryable), `infrastructure` (our storage). The bridge logs
`telnyx-webhooks: <event>` boundary lines: `inbound mms media fetch
failed` (attachment LOST — Telnyx media URLs are ephemeral), `staged
outbound mms media` / `served staged mms media` / `staged mms media miss`
(the miss means the TTL sweep won the race and that MMS send died
provider-side). Find them with `journalctl -u webphone` /
`journalctl -u telnyx-webhooks`.

**Provider-failure terminality** (stated 2026-11-08, webphone
`docs/error-contract.md` § "Provider-failure terminality"): once the
provider has ANSWERED, the answer is the truth. Only `transient`
(transport/outage — the 502 arm) offers Retry; a provider 4xx refusal and
the provider's async `failed` webhook verdict are TERMINAL — no retry
affordance, and no later webhook can resurrect the row (the delivery
machine's moves are one-way). Operators: a "failed" bubble with no retry
button is the system working as designed.

**CRM seam surfaces** (cross-documented 2026-12-01 from webphone
`docs/error-contract.md` § "Failure → feedback"): a dead or refusing CRM
never breaks a page. Panels degrade to raw numbers with one debug line;
the conversation strip and the live-call context slot render nothing.
Three surfaces still speak: `POST /api/calls` answers **502** and the
island toasts once per finished call (nothing retries automatically — the
call is already logged server-side by the PBX); `/healthz` answers
**503** with `"crm":{"status":"fail"}` (the strict leg is DELIBERATE — it
is the only alarm for a revoked token when the dashboard is off; the
go-health probe grades the same leg non-critical, so `/health` shows
WARN while `/healthz` is down); and the journal carries the `crm.*`
codes (`crm.health.unauthorized` = the token is revoked, fix the token
file; `crm.http`, `crm.context` split 4xx/5xx at runtime; `crm.ca_file`
= the bundle is missing or certificate-free, a boot refusal). Operator
action in every case: check the token file and the CRM URL, then
`systemctl restart telephony-webphone-env webphone` as in § CRM
integration.

### Proxy 502 on /events — deploy restart window (2026-10-27)

A 502 burst on `/events` right after a stack daemon relock is the webphone
restart window, not a crash: the unit runs `Restart=on-failure, RestartSec=5`,
webphone releases live SSE streams instantly at shutdown (deliberate, since
2026-10-25), and Caddy answers 502 for the ~5s the binary is down. The
browser's EventSource recreate loop re-establishes the feed on its own and
announces the recovery once. Triage bar before calling anything a bug:
`systemctl show webphone -p NRestarts -p ExecMainStartTimestamp` and
`journalctl -u webphone --since today | grep -iE "panic|fatal"`. Full
semantics: webphone `docs/error-contract.md` § "502 from the proxy" (the
island-side ruling "every catch lands or justifies" lives in the same file).

Drain-window measurement (driverInteractive probe, 2026-11-08): during a
deliberate `systemctl restart webphone.service` on the VM suite fixture,
`/startupz` sampled at 10 Hz stayed 200 through all 300 samples — the
read-model reboot at test scale is faster than the sampling gap, so the
503 drain window is not reliably HTTP-observable on an idle box (loaded
production hosts have a wider window; the 502 burst above is that same
window seen through the proxy). The non-200 side of the contract is
proven by the boot-phase suites instead: `startupz` answers 200 only
after the read model has booted, and a broken boot keeps it down
(tests/webphone-empty-secret.nix proves the failed-boot rejection
surface).

### Boot surface (webphone 2026-10-02)

The operator is a user: every webphone boot failure renders the
five-part contract (WHAT / REASSURE / WHY / FIX / ESCAPE) plus the
underlying error to the journal, version-stamped and class-tagged,
English-only. Exit codes: 1 = designed boot failure (config,
data-dir, timezone, paperless, listen, generic), 2 = panic (Go's
default, deliberate). With `Restart=on-failure` + `RestartSec=5`
(the module default) each attempt renders once per 5s until fixed;
`systemctl stop webphone` ends the loop. Classes and their fix hints
live one-home in webphone's `docs/error-contract.md` § "Boot
surface" — read that table before journal triage; the journal lines
to grep are `webphone boot failed (class=…` (or `webphone boot
panicked`) and the five `WHAT:/REASSURE:/WHY:/FIX:/ESCAPE:` markers.

### Passkey surfaces (webphone 2026-10-04)

Passkey mode is config-gated (`auth.passkey.*`; off = every passkey
surface answers the styled 404). Its operator classes: unknown email
and credential-less accounts answer the SAME 401 (anti-enumeration);
throttling answers 429 (the flood bucket is shared with the extension
login); every ceremony rejection answers 503 "passkey authentication
temporarily unavailable" with the honest `userauth.*` code in the
journal — the actionable ones are `userauth.password_file.{missing,
empty,read}` (the secrets pipeline: re-stage `telephony_ext_<n>`,
then retry the login — a stale file must fail CLOSED, never mint a
dead session) and `userauth.unmapped_email` (`auth.passkey.users`
lacks the email→extension mapping). Enrollment tokens are one-time:
unknown, expired and used all answer the same 503 inline on `/enroll`
(ask for a fresh CLI-minted link). `/healthz` probes the identity
layer's own `usermgmt.db` whenever the mode is on — a 503 naming
`userauth` means that database (not `webphone.db`) is the broken leg.

**Enabling passkey (stack-side)** — the wrapper derives everything it
can from the stack (assertions in the module fail the EVAL on half a
config, mirroring upstream's fail-closed boot validation):

1. Map the users (email → extensions; the FIRST extension binds the
   session):

   ```nix
   services.telephony.webphone.passkey = {
     enable = true;
     users."lars@example.com".extensions = [ "1000" ];
   };
   ```

2. Password sourcing: passkey login reads the extension's SIP password
   from a FILE at login (never cached, fails closed on
   missing/empty). By default the wrapper reuses the extension's own
   `extensions.<n>.passwordFile`; entries in
   `passkey.extensionPasswordFiles` override per extension (needed for
   inline-password deployments like the demo host). The webphone
   service user must be able to READ the file — with sops-nix set the
   secret's owner/group accordingly.
3. `rpId`/`rpOrigins` default to the vhost domain
   (`https://<domain>`); override only for exotic fronting. `rpId`
   must equal every origin's host or the browser refuses the passkey.

**Enrollment (operator-minted, one-time)** — the CLI must run under
the SAME config and data dir as the server, as the service user:

```console
CFG=$(tr '\0' '\n' </proc/$(systemctl show -p MainPID --value webphone)/environ | sed -n 's/^WEBPHONE_CONFIG=//p')
BIN=$(systemctl show -p ExecStart --value webphone | grep -o 'path=[^ ;]*' | head -1 | cut -d= -f2)
runuser -u webphone -- env WEBPHONE_CONFIG=$CFG "$BIN" -enroll-passkey lars@example.com
```

(The `path=` extraction matters: `systemctl show -p ExecStart --value`
prints a property OBJECT — `{ path=… ; argv[]=… ; … }` — so a naive
`awk '{print $1}'` or `cut -d' ' -f1` hands `env` a literal `{` to exec
(proven twice by the passkey suite's first runs).)

The printed link (`/enroll?token=…`) works once, for 15 minutes, in
any browser the user carries. Repeat per device's passkey is fine (the
CLI re-registers idempotently); losing `usermgmt.db` bricks ALL
passkeys (it joins the restic sqlite backups whenever the identity
layer is on: passkey OR SSO).

Troubleshooting the enroll page: if begin answers
`user_not_found` right after the mint while the account exists in
`usermgmt.db`, the RUNNING server's users_view projection is stale —
`systemctl restart webphone.service` re-projects every event at boot
(proven by the passkey suite's run 7, 2026-11-08: verify 200 + begin
200 after the restart, where the pre-restart projection wait alone
raced the projector). A browser-side "Network error — try again." on
a green begin is the WebAuthn options wire contract, not your
deployment — see go-cqrs-lite issue #120.

### OIDC SSO surfaces (webphone 2026-10-25)

OIDC mode is config-gated (`services.telephony.webphone.oauth2.*`):
the login card gains an SSO entry running the authorization-code +
PKCE dance in the browser against `oauth2.issuer`; the server
exchanges the code, verifies the ID token, maps the verified email
through the SHARED users map and mints the same session the passkey
and extension logins mint (the SIP password is still sourced
server-side from its runtime file and verified against the PBX). The
extension login stays available — one disclosure away — so a dead IdP
never locks the phone.

**Enabling SSO (stack-side)** — the eval fails closed on a half-config
(`issuer`, `clientSecretFile` and a scopes list containing `openid`
are asserted; the issuer must be a bare https URL):

1. Declare the email→extension map ONCE in
   `services.telephony.webphone.users` — passkey and OIDC read the
   same map, and a `passkey.users` that disagrees with `users` fails
   the eval (see "Passkey surfaces" above for the shape):

   ```nix
   services.telephony.webphone.users."alice@example.com".extensions = [ "1000" ];
   ```

2. Register a confidential OIDC client at the IdP (client id defaults
   to `webphone`) with redirect URI
   `https://<services.telephony.domain>/api/auth/oauth2/callback`
   (the `oauth2.redirectUrl` default) and grant it the mapped users
   (Pocket ID: link the user group to the client). A registration
   mismatch surfaces as `invalid_redirect_uri` at the token exchange —
   every login dies there until the IdP side matches verbatim.

3. Point the stack at it (one runtime secret, no store copy):

   ```nix
   services.telephony.webphone.oauth2 = {
     enable = true;
     issuer = "https://auth.example.org";
     clientSecretFile = "${secretsDir}/webphone_oauth2_client_secret";
   };
   ```

   The secret file is a single trimmed line read PER LOGIN (rotation
   needs no restart); the webphone service user must be able to read
   it — stage it `640 root:webphone` (sops-nix: set the secret's
   owner/group accordingly, docs/secrets.md). `scopes` defaults to
   `[ "openid" "email" "profile" ]` — `email` is what the identity
   mapping consumes. `allowedGroups` (default `[]` = off) is an
   optional SECOND gate on top of the IdP-side client-user link:
   non-empty, every SSO login must carry at least one listed group in
   its token claims, and a token with no groups claim at all is denied
   too (fail-closed).

**Coexistence** — SSO and passkey may run together (one users map
feeds both; the 2026-10-25 auth-merge fix keeps passkey config alive
when `oauth2.enable` is set). An unmapped verified email is denied —
the IdP said yes, the stack says no; fix the users map, not the IdP.

**SSO-only (passkey off) arms the same identity layer** — the app
derives ONE passwordless identity layer from the shared users map
(it folds `auth.users` into its passkey shape), so enabling SSO
switches that layer on even with `passkey.enable` off. The module
therefore also renders the WebAuthn relying party derived from
`services.telephony.domain` (`passkey.rpId`/`passkey.rpOrigins` pins
win) — without it the app refuses the boot with
`auth.passkey: rp_id is required when the passkey mode is configured`
(the shape the `telephony-webphone-sso-only` suite found unbootable
until 2026-11-21) — and `usermgmt.db` joins the backup state (that
database carries the durable auth-audit journal of every SSO login).
The login page then offers the passkey ceremony beside the SSO door.

## TLS certificate rotation

`tls.mode` decides the flow:

**`self-signed` (default, labs):** `telephony-tls.service` renders
`/var/lib/telephony/tls/{cert,key}.pem` at boot. To rotate:

```console
rm /var/lib/telephony/tls/cert.pem /var/lib/telephony/tls/key.pem
systemctl restart telephony-tls.service nginx.service
```

Browsers will re-warn on the new cert — expected.

**`manual`:** you own renewal (e.g. `security.acme` or an external process
writing `tls.certificate`/`tls.key`). Point those options at the renewed
files and `nixos-rebuild switch`; nginx reloads, and FreeSWITCH's 5061
picks the files up on the next `sofia profile internal restart`.

**`acme`:** fully automatic. `security.acme` renews
`/var/lib/acme/<domain>/`; the `telephony-fs-cert.path` unit watches the
cert file and triggers `telephony-fs-cert.service`, which re-renders
`/var/lib/freeswitch/tls-certs/{agent,cafile}.pem` and restarts the
internal profile so SIP TLS serves the new material. Verify a rotation
landed:

```console
systemctl status telephony-fs-cert.service
openssl x509 -noout -dates -in /var/lib/freeswitch/tls-certs/agent.pem
journalctl -u telephony-fs-cert.service --since today
```

If the path unit ever misses a renewal, `systemctl start
telephony-fs-cert.service` re-provisions on demand.

## Gateway (ITSP trunk) debugging

The generated gateways are named after their `services.telephony.gateways`
keys. Live state per gateway:

```console
fs_cli "sofia status gateway <name>"
```

The `State:` line cycles through FreeSWITCH's REG state machine:

| State       | Meaning                                                       | Action                                   |
| ----------- | ------------------------------------------------------------- | ---------------------------------------- |
| `REGED`     | Registered with the provider — trunk is up                    | None                                     |
| `TRYING`    | REGISTER sent, waiting for the answer                         | Wait; check siptrace if it persists      |
| `FAILED`    | REGISTER rejected (usually auth: wrong username/password)     | Check credentials, then `rescan` (below) |
| `FAIL_WAIT` | Backing off after failures                                    | Same as FAILED                           |
| `NOREG`     | Gateway configured without registration (peer-to-peer trunks) | Expected for `register: false` providers |
| `NOAVAIL`   | Proxy not resolving/reachable                                 | Check DNS/routing to the proxy address   |

After changing gateway options and rebuilding:

```console
fs_cli "sofia profile external rescan"          # picks up new gateways
```

For live signalling evidence:

```console
fs_cli "sofia global siptrace on"
journalctl -u freeswitch -f                     # watch REGISTER/INVITE flows
fs_cli "sofia global siptrace off"
```

Outbound calls traverse gateways in ascending `priority` with serial
failover; with **no** gateway configured, E.164 numbers answer `503`
(deliberate). Inbound calls from the provider arrive on the `external`
profile (port 5080) — restrict who may hit it with
`gateways.<name>.allowedCidrs` (SIP ACL) and
`firewall.restrictExternalTo` (firewall); unknown DIDs answer `404`.

Common failure modes:

- **Outbound 603 immediately**: the calling extension lacks
  `allowInternational` (toll_allow) — by design.
- **Outbound 503**: no gateway reachable — check `State:` above.
- **Inbound calls never arrive**: provider's source IPs not in
  `allowedCidrs`, or firewall drops 5080 — check
  `journalctl -u freeswitch | grep -i invite`.
- **One-way/no audio**: RTP ports (`rtp.startPort`–`rtp.endPort`) not
  forwarded on NAT, or a wrong `natRtpAddress` advertisement.

## Recordings

- Files: `/var/lib/telephony/recordings/*.wav`, written by FreeSWITCH;
  browsable and playable in the pbx-lens recordings browser
  (`/recordings` on the lens, behind its own login) when `pbx-lens.enable`
  is on. The stack's nginx vhost serves no recording:
  the basic-auth listing and its htpasswd unit left with the Python
  recordings view on 2026-12-19 (a deployment repo that still routes
  `/recordings/` to the stack vhost gets nginx's 404).
- Retention: `telephony-recording-retention.timer` runs daily (Persistent)
  and deletes files older than `recording.retentionDays`; run it on
  demand with `systemctl start telephony-recording-retention.service`.
- The directory is setgid (`root:telephony`, mode 2770): files stay
  group-readable for the pbx-lens (and the webphone, for message audio)
  through the `telephony` group — never chmod it wider.

### Voicemail messages and greetings (2026-11-08)

- Reach the mailbox from any phone: dial `*98`, enter the extension's
  PIN (`extensions.<n>.vmPassword`, default the extension number) and
  follow the voice prompts (new/saved messages, greeting recording).
- Where files land: mod_voicemail writes messages AND recorded
  greetings under
  `/var/lib/private/freeswitch/storage/voicemail/default/<domain>/<ext>/`
  (host-real path; `/var/lib/freeswitch` is the DynamicUser-namespaced
  view). The mailbox index is
  `/var/lib/private/freeswitch/db/voicemail_default.db`
  (`voicemail_msgs`: `read_epoch = 0` means unread).
- Both surfaces are backed up: `services.telephony.state.paths` carries
  the storage dir (audio payloads) and `state.sqliteDatabases` carries
  the index DB — a restored DB without its WAVs would be an index of
  ghosts, which is why the dir is registered too.
- MWI truth surface: mod_voicemail has NO fsapi count command (the
  `voicemail` api is rss/load/unload/reload only — probed in-VM,
  2026-11-08). Message-waiting state travels as MESSAGE_WAITING events
  (`MWI-Messages-Waiting: yes|no`, `Update-Reason: NEW`) on the event
  socket; mod_sofia consumes them for NOTIFY. To observe live:
  subscribe `event plain MESSAGE_WAITING` over ESL, then leave a
  message. The dialplan suite asserts exactly this chain
  (tests/dialplan.nix).
- Mailbox capacity: `services.telephony.voicemail.diskQuota` renders the
  per-user `vm-disk-quota` directory param — and its unit is SECONDS of
  stored voicemail, NOT bytes (source-verified: mod_voicemail compares
  `sum(message_len)` against it, and `message_len` is a duration; the
  param name and the "Voicemail disk quota is exceeded" journal line are
  upstream's and misleading). null keeps unlimited storage. At the cap
  the caller hears the quota prompt and nothing records.

### Ringhook surfaces (ring-while-closed push, 2026-11-08)

`services.telephony.ringhook.enable` arms the per-extension dialplan
with two mod_curl actions — a ring POST before the bridge and an
`api_hangup_hook` end POST on hangup — targeting the loopback shim
(`127.0.0.1:8073`, `services.telephony.ringhook.port`), which signs the
fact with the shared webhook secret and forwards to webphone's
`/hooks/ring` (upstream's ring-while-closed consumer). Enable it when
operators want browser push on inbound calls; the dialplan never
depends on it (a failed forward answers 202 fire-and-forget by
contract).

- Secret: `services.telephony.ringhook.webhookSecretFile` defaults to
  the messaging bridge's `gatewaySecretFile` when that lane is on (one
  secret, one home — webphone verifies both lanes with the same value);
  ringhook-only deployments must name their own file. Rotate the file,
  then `systemctl restart ringhook`: systemd copies the credential into
  the unit at start (LoadCredential), so the shim keeps the previous
  copy until the unit restarts.
- Verify on host: `systemctl status ringhook` (should be active),
  `curl -s http://127.0.0.1:8073/ringhook/health` (answers
  `{"ok": true}`), then place a call to any extension and watch
  `journalctl -u ringhook -f` — every parsed fact logs
  `forwarded <state> for <ext>: verdict <n>`; `verdict 0` means
  webphone was unreachable (shim stayed 202 — the call never noticed).
- Continuous: with `monitoring.enable`, `telephony-health` probes the
  shim's `/ringhook/health` on every timer tick (2026-11-21) — a dead
  shim is the one stack service whose failure is otherwise silent by
  contract, so the health leg is the standing alarm.
- Off posture: `ringhook.enable = false` renders a byte-identical
  dialplan (no curl arms anywhere — eval-checked in tests/eval.nix) and
  no unit.

## Operator surfaces (the pbx-lens) and phone API

- The operator surfaces are the pbx-lens's (`services.telephony.pbx-lens.*`,
  loopback by default; the deployment repo puts its vhost in front): the
  call-history index, the PBX health cards (`pbx-lens.health.enable`: the
  report behind `/api/pbx-health` lists each sofia profile's state, the
  tracked systemd units and the TLS certificate's expiry), the dialplan
  simulator (`pbx-lens.simulate.enable`, default on;
  `/simulate?dest=<n>` dry-runs the generated dialplan without placing
  a call — the same engine runs on the host as
  `pbx-lens simulate -dest <n> <dialplan-dir>`) and the recordings
  browser (`/recordings`). The Python operator window at `/operator/`
  and its `/operator-api/` left on 2026-12-19: on a vhost that still
  carries those routes they answer nginx's 404 until the deployment
  repo drops them.
- Event-socket access is ONE file: `telephony-esl-auth.service` renders
  `/var/lib/telephony/esl-password` before the webphone starts, the
  webphone reads it, and the lens receives it as a credential. The unit
  fails closed on a missing or empty source (it never renders an empty
  password) and names the source in the journal; the webphone and the
  lens WANT it, so a failed render does not cancel their start: each
  fails its own check and its restart loop pulls the render again once
  the secret exists. A provisioner that writes the secret during boot
  orders itself before `telephony-esl-auth.service` (the stand-in in
  `tests/prod-boot.nix` is the shape). An empty health report or a
  phone API failing on FreeSWITCH state: check
  `systemctl status telephony-esl-auth` first, then the `pbx-lens` /
  `webphone` journal.
- Phone API: `https://<domain>/phone-api/voicemail/<ext>/summary` — the
  webphone's own routes, opened by the signed-in browser session (the
  webphone login; the mutating routes also want the session's CSRF
  token). No SIP-credential basic auth and no stream tokens any more:
  another extension's mailbox answers 401, an unknown message 404;
  DELETE routes to mod_voicemail's `vm_delete` (the API checks the
  message belongs to the session's mailbox first).
- The phone API reads FreeSWITCH's tree through a read-only bind at
  `/var/lib/telephony/freeswitch-ro`; group read access is granted by
  POSIX ACLs from `telephony-fs-state-acl.service`. If voicemail/audio
  404s appear, check that unit first (`systemctl status
  telephony-fs-state-acl`).
- Extension-password rotation does not revoke a signed-in browser
  session (the retired operator API's five-minute SIP-credential auth
  cache is gone with it); ending sessions is the webphone's own
  concern.

## Messaging bridge (telnyx-webhooks)

Secret-perms contract: the shared gateway secret file
(`messaging.gatewaySecretFile`, deployed at
`/var/lib/telephony-secrets/webphone_gateway_secret`) is read AS the
webphone user at config load (`gateway.webhook_secret_file` is
`open()`ed by the webphone binary), so it must carry `640 root:webphone`
and the secrets dir `751` — the deployment's secrets-perms heal unit
owns that grant; a missing grant is a config-load rejection + crash
loop (`load config: [rejection:config.webhook_secret_file] ... permission
denied`), not a 401. Do not regress it to a blanket `600 root:turnserver`
style mode.

One stdlib-Python service, loopback :8069, three hats (`messaging.enable`;
contracts pinned by `tests/test_telnyx_bridge.py`):

- **Receiver**: `POST /telnyx/webhooks` (nginx-exposed on the stack vhost)
  logs every Telnyx messaging event to
  `/var/lib/telnyx-webhooks/inbound.jsonl` — the file the pbx-lens
  reads for its messaging lane (and the text agent when it is on;
  both reach it through a read-only bind +
  `telephony-sms-store-acl.service` group grant, rendered when either
  is enabled). logrotate keeps the
  JSONL bounded (daily, 14 rotations, 50 MB maxsize, copytruncate).
- **Inbound bridge**: `message.received` forwards to the webphone
  (`messaging.ownerExtension`, default 1000); MMS media is fetched,
  capped (5 MiB) and attached base64. Final delivery verdicts forward to
  the webphone status hook; forward failures answer Telnyx 503 so it
  retries.

  **503 retry semantics** (2026-11-08): the 503 the bridge answers on a
  forward failure is a deliberate REQUEST-TO-RETRY — Telnyx redelivers
  the webhook with backoff for up to ~24h, so a transient webphone
  outage self-heals (operator action: restart webphone; the queued
  verdicts land without operator action). The flip side: a PERSISTENT
  failure (a wrong ownerExtension, a deleted thread) retries the whole
  window — fix the cause, not just the symptom, or the JSONL fills with
  redelivery pairs. A 200 answers "handled"; anything else is treated
  as retry-me.
- **Outbound gateway**: webphone webhook-gateway mode posts multipart to
  `POST /gateway/message` (Bearer shared secret =
  `messaging.gatewaySecretFile`, same value as the webphone's
  `WEBPHONE_GATEWAY__WEBHOOK_SECRET`) → Telnyx Messages API. Attachments
  become MMS `media_urls` staged under `/mms-media/<token>` (128-bit
  token + TLS is the access control; a 7-day TTL sweep deletes staged
  media). Oversize/HEIC uploads get honest 422s naming the fix.

Operational surface:

- Liveness: `curl https://<domain>/telnyx/webhooks/health` → `{"ok": true}`.
  A `GET` on the POST-only webhook path answers 404 BY DESIGN (nginx +
  receiver alive).
- No-SSH log reading: `GET /telnyx/webhooks/recent?limit=N` with
  `Authorization: Bearer <telephony_webhook_token>` — the token rides
  the unit's `webhook_token` LoadCredential.
- Secrets: three LoadCredentials (`webphone_secret`, `telnyx_key`,
  `webhook_token`) sourced from `messaging.*File` runtime files; a
  MISSING source file fails the unit start, a `PLACEHOLDER*` API key
  fails outbound closed with an actionable 503 (SMS stays portal-blocked
  until a real key lands + `systemctl restart telnyx-webhooks`).
- The bridge is a DynamicUser: its state lives under
  `/var/lib/private/telnyx-webhooks` (the `/var/lib/telnyx-webhooks`
  symlink is what config references; cp/tar do not follow it — use the
  private path in backup tooling, or the module's
  `services.telephony.state.*`).

### Webhook signatures (`messaging.webhookPublicKeyFile`, 2026-11-28)

- **Why:** unset, `POST /telnyx/webhooks` trusts every caller that
  reaches the vhost: anyone can inject `message.received` events into
  the owner's threads and flip delivery verdicts. The module warns at
  eval until the option is set; set it on every deployment that faces
  the internet.
- **Where the key lives:** Mission Control Portal, Keys & Credentials,
  Public Key (the account's Ed25519 public key). Copy it into a runtime
  file and point `webhookPublicKeyFile` at it. The bridge takes the key
  as raw base64 or hex (32 bytes), a DER-wrapped base64 blob, or PEM. A
  file that is no usable key (the identity encoding included) fails
  EVERY delivery closed with 503 until it is fixed, so a typo cannot
  silently open the receiver.
- **How Telnyx signs** (docs read 2026-11-28): the headers
  `telnyx-timestamp` (unix seconds) and `telnyx-signature-ed25519`
  (base64) over the exact bytes `<timestamp>|<raw JSON body>`. A
  timestamp more than five minutes from the bridge's clock is refused.
  The edge must pass the body through unchanged (the stack's
  `= /telnyx/webhooks` location does).
- **Verdicts:** unsigned, stale or mis-signed answers 403, writes one
  journald line (`webhook signature rejected reason=...`) and nothing
  to `inbound.jsonl`. A signed event is logged and handled as before.
- **Read the state:** `curl http://127.0.0.1:8069/gateway/health`
  carries `"webhook_signature": "required"` (on), `"misconfigured"`
  (the key file is unusable; the journal names why) or `"off"`.
- **Rotate:** replace the file, then `systemctl restart
  telnyx-webhooks` (LoadCredential copies the file at unit start).
- **The public client address:** the vhost location overwrites
  `X-Real-IP` with the address nginx saw, and the bridge records it as
  an event's `remote`. A host that renders its own edge from
  `services.telephony.web.routes` (`web.edge = "external"`) must render
  the entry's `clientAddressHeader` the same way; otherwise a
  client-chosen header names the address.
- **Proof:** `tests/messaging-signature.nix` (the credential is
  mounted; unsigned 403 on loopback and through the edge; signed 200
  with both headers intact; tampered 403; the edge overwrites
  `X-Real-IP`). `tests/test_telnyx_bridge.py` pins the verifier to the
  RFC 8032 vectors and the refusal table;
  `checks.telephony-eval` pins the credential mount and the nginx
  directive.

### WhatsApp lane debugging (`messaging.whatsapp.enable`)

- **40008 ladder** (outbound refused, error 40008 is WhatsApp's
  catch-all): (1) outside the 24 h customer-service window — the peer's
  last inbound message is older than 24 h, free-form text is refused,
  use a pre-approved template from the portal; (2) template not approved
  or mismatched — the error says "Template not found or not approved";
  (3) number not verified on the WABA (embedded signup incomplete) —
  check `GET /v2/whatsapp/phone_numbers` (the reconciler's
  `whatsapp_dids` desired-state list reports this as a `VERIFY whatsapp`
  step). The bridge surfaces all three with window/template guidance in
  the 502 payload — read it before touching config.
- **Window state**: `GET /v2/whatsapp/phone_numbers/{number}/conversation_window`
  answers how long free-form sends remain open per peer (spec-verified
  endpoint). The receiver's JSONL (`/telnyx/webhooks/recent`) shows the
  inbound timestamps that (re)open it.
- **Media-fetch fallback**: inbound media arrives as a Telnyx-hosted
  `url`; if the fetch fails the attachment is a PERMANENT loss (logged
  `inbound mms media fetch failed`, text still forwards) — Telnyx media
  URLs are ephemeral, retrying later does not resurrect them. WhatsApp
  media rides a 16 MiB per-medium cap (MMS stays 5 MiB); a medium over
  the cap is skipped the same way.
- **Thread split symptoms**: a reply landing in a NEW thread instead of
  the existing one means the tag derivation broke — inbound senders must
  key `whatsapp+<number>`; verify the peer sent from the same number and
  check the raw event in `/recent` (`payload.from`).
- **Status events**: delivery verdicts arrive as `message.finalized` /
  `message.delivery_updated`; the WhatsApp/Meta envelope carries `to` as
  a STRING with verdicts in `statuses`/`status` — the forwarder reads
  both shapes and maps Meta's `read` onto delivered (the webphone hook
  accepts only delivered|failed).

## AI voice agent (extension 9100)

- **Fail-closed placeholder contract** (documented 2026-10-06, report
  2026-10-06_15-06 §46): while `/var/lib/telephony-secrets/
  gemini_api_key` holds a `PLACEHOLDER*` value, the agent answers the
  DID with a tone + transfer to the `transferDestination` (2000) and
  makes ZERO Gemini API calls — a placeholder key never reaches the
  network. The same fail-closed shape applies to an EMPTY key file.
  Fix = stage the real key into the file `agent.apiKeyFile` names, then `systemctl restart telephony-agent`.
- **Credential failure signatures** (proven 2026-10-01): a MISSING
  LoadCredential SOURCE fails the unit as `243/CREDENTIALS` with no
  Main PID; an empty/unreadable credential makes the script exit
  `status=2` with `FATAL: esl_pass credential missing` or
  `FATAL: system_prompt credential missing` a few lines ABOVE the
  systemd restart noise (`journalctl -u telephony-agent -n 30`, not
  `-n 3`).
- **Health**: `GET 127.0.0.1:8070/health` — loopback ONLY, so a dead
  agent is invisible to every external probe; always pair the health
  check with `systemctl show telephony-agent -p MainPID,Result`.
- Transcripts land in `recordings/transcripts/` (JSONL) next to the
  call recording; per-turn audio is deleted after STT.
- **Prompt pushes: reload vs restart** (2026-10-08):
  `systemctl reload telephony-agent` (SIGHUP) re-reads the prompt
  credential and re-runs the greeting render in a background thread —
  the event socket and active calls never drop, and an agent whose
  greeting failed at boot (Gemini edge down) recovers its voice this
  way. HONEST LIMIT: the LoadCredential copy is a start-time snapshot,
  so a NEWLY EDITED prompt text still needs
  `systemctl restart telephony-agent`; reload only picks a prompt up
  when the credential content itself changed in place.
- **ESL fd watch** (2026-10-05 outage follow-up, TODO §13): the agent
  holds one long-lived event-socket connection per process lifetime;
  if a per-call fd leak is ever suspected (event socket slow-dies
  again), re-count hourly and compare:
  `ls /proc/$(systemctl show telephony-agent -p MainPID --value)/fd | wc -l`.
  A monotonic climb across hours with zero active calls
  (`/health` `calls_active:0`) is the leak signature. Stopgap while
  investigating: raise the unit's `LimitNOFILE` (default 512 on this
  pin) via `systemctl edit telephony-agent` — a patch, not a fix; the
  health check's esl flag (`telephony-health`) is the detector that
  pages when the socket is already dead.

## Conference rooms

- Join: dial the room `extension`, enter the `pin` + `#`. The vanilla
  `#`-hangs-up caller control is stripped from the generated
  `conference.conf.xml` — `#` inside the room is inert; use the mute/
  deaf/volume keys (vanilla defaults: `0` mute, `*` deaf-mute, `4-6`
  listen volume, `1-3` talk volume).
- Live view: `fs_cli -x "conference <name> list"`.
- Prompts resolve through the flattened
  `freeswitch-conference-sounds-8000-flattened` store path — if prompts
  go silent after a FreeSWITCH or sounds-package bump, check that
  derivation still matches the sounds layout.

## Inbound fax

- `faxExtension` answers with mod_spandsp and renders `rxfax` with
  `fax_use_t38=false` (Telnyx trunk posture: G.711 fax relay only).
- TIFFs land under the fax directory (next to the recordings, group
  `telephony`); grab them via the recordings share or scp.
- Debug a failed receive: `journalctl -u freeswitch | grep -i rxfax`
  and look for the `EXECUTE ... rxfax` marker and phase-B negotiation
  lines; test deployments can replay a fax with the
  `tests/fax.nix` vmclient deposit flow.

### Fax capability declaration (2026-10-30)

The webphone Fax tab is HONEST about what this deployment can do: the
module derives `services.webphone.settings.fax` (`receive` follows
`fax.feed.enable`, `send` is always false here — the messaging bridge
answers `/gateway/fax` with an intentional 503). A deployment with both
lanes off serves the tab with a notice instead of a compose form, and
Settings states the lanes unconditionally. Verify what a host declares:

```console
nix eval --json .#nixosConfigurations.pbx-prod.config.services.webphone.settings.fax
```

A webphone journal line `unknown configuration keys are ignored` means
the pinned webphone predates a config key the module emits — relock the
input (see webphone's release-runbook § "The pin-predates-key trap").

## TURN credentials

`/config.js` is served BY THE APP, which derives REST-style TURN
credentials PER RESPONSE from `turn.authSecret`/`authSecretFile`
(valid 48 h by default; no timer, no nginx shadow — the old
`telephony-web-config` daily re-render is gone). Rotating
`turn.authSecret` revokes every served credential at once; clients pick
up fresh ones on their next page load. Verify the currently served pair
(username = bare unix expiry, credential = base64 HMAC-SHA1):

```console
curl -fsS https://<domain>/config.js
```

## Flight recorder (browser/HTTP postmortems)

`services.webphone.debug.flightrecorder.enable` (upstream option; ON in
the demo host, a commented diagnostic block in the prod template) arms
the opt-in request tracer: every request records into an in-memory
trace window, and a snapshot fetch writes the whole window to disk.
The seam is OFF by default — the endpoint answers 404 like any unknown
path until enabled.

Fetch a snapshot (loopback app port, no browser involved):

```console
path=$(ssh root@<host> curl -fsS http://127.0.0.1:8080/internal/flightrecorder)
ssh root@<host> "cat $path" > snapshot.trace.gz
```

The answer is the WRITTEN PATH (text/plain, machine surface). Snapshots
land under `/var/lib/webphone/traces/`; the endpoint is rate-limited
and the directory retention-bounded upstream — a runaway poller cannot
fill the disk. The window covers the requests up to the fetch: reproduce
the misbehavior, then fetch. This is the tool the 2026-09 four-reason
browser postmortem (docs/lessons/webrtc-browser.md) lacked — a silent
WSS drop becomes a trace line in minutes.

## CRM integration (optional)

`webphone.crm.enable` wires the webphone's read-only Ledger CRM
enrichment: panels resolve contact names from the CRM's machine API and
the island logs finished calls there. Requires BOTH `webphone.crm.url`
(the machine-API base URL) and `webphone.crm.tokenFile` (runtime file
with the bearer token; rides `WEBPHONE_CRM__TOKEN` via
`/var/lib/telephony/webphone-env`, never the store).

Failure mode: a dead CRM degrades to raw numbers in the panels and a
debug log line — pages never break. Call logging answers 502 with a
toast; nothing retries automatically. The env file renders at boot via
`telephony-webphone-env.service`; after changing the token file's
content, `systemctl restart telephony-webphone-env webphone`.

## Push notifications (webphone.push.*)

Missed-call and ring pushes ride server-side transports; the browser
gets no new surface (no `/config.js` key grows — verified upstream at
`b09f70c5`).

- **ntfy** — set `webphone.push.ntfy.url` to the server base URL
  (self-hosted or ntfy.sh); the token is optional and file-sourced:
  `webphone.push.ntfy.tokenFile` rides
  `WEBPHONE_PUSH__NTFY__TOKEN` through the boot-rendered env file
  (`telephony-webphone-env`), never the store. A token without a URL
  is an eval-time error (fail-closed). After changing the token file's
  content: `systemctl restart telephony-webphone-env webphone`.
- **FCM** — set `webphone.push.fcm.credentialsFile` to the
  service-account credentials JSON path; the app reads the file at
  boot (stage it readable by the webphone service user only — the path
  is settings-visible, the file is secret).

## Emergency actions

- **Stop all telephony**: `systemctl stop freeswitch nginx coturn`.
- **Cut PSTN outbound only**: set the gateways' `password` wrong on
  purpose is hacky — better: remove/comment the `gateways` attrset and
  rebuild (E.164 then answers 503), or stop the provider-side trunk.
- **Drop a runaway call**: `fs_cli "show channels"` then
  `fs_cli "uuid_kill <uuid>"`, or `fs_cli "hupall"` for everything.
- **Full reset of runtime state** (voicemail, CDRs, stale registrations):
  stop FreeSWITCH and clear its private state directory
  `/var/lib/freeswitch/` (voicemail boxes and CDRs live there) —
  recordings are NOT under that path and survive.

## Backups

What is worth backing up on a deployed host (everything else — system,
services, dialplan — is declarative in the flake and rebuilds itself):

| Data                            | Host path (as seen by root)                           | Notes                                           |
| ------------------------------- | ----------------------------------------------------- | ----------------------------------------------- |
| Call recordings                 | `/var/lib/telephony/recordings/*.wav`                 | personal data; retention timer may prune it     |
| Voicemail boxes (audio + prefs) | `/var/lib/private/freeswitch/storage/voicemail/`      | DynamicUser StateDirectory namespace — see note |
| Voicemail index DB              | `/var/lib/private/freeswitch/db/voicemail_default.db` | message list/envelopes; restore WITH the wavs   |
| CDRs                            | `/var/lib/private/freeswitch/cdr-csv/Master.csv`      | append-only billing/history log                 |

Note: `freeswitch` runs as a `DynamicUser`, so its state lives under
`/var/lib/private/freeswitch/` on the host filesystem (inside the unit's
namespace it is `/var/lib/freeswitch`; `/var/lib/freeswitch` on the host
is a symlink that `find`/`tar` do not follow — back up the `private`
path or use `tar -h`).

Example nightly restic backup (operator-owned config, deliberately not a
module option — pick your own repository/retention):

```nix
services.restic.backups.telephony = {
  paths = [
    "/var/lib/telephony/recordings"
    "/var/lib/private/freeswitch/storage/voicemail"
    "/var/lib/private/freeswitch/db/voicemail_default.db"
    "/var/lib/private/freeswitch/cdr-csv"
  ];
  repository = "sftp:backup@storage:/srv/backups/pbx";
  # passwordFile / environmentFile per restic.nix docs; prune as desired
  timerConfig = { OnCalendar = "daily"; Persistent = true; };
};
```

`services.restic.backups` comes from the `restic` NixOS module (enabled
implicitly by defining a backup); an rsync timer over SSH works equally
well for small setups.

### Restore drill

1. Restore the directories to a staging area on the PBX host
   (`restic restore latest --target /tmp/restore`).
2. Stop consumers: `systemctl stop freeswitch`.
3. Move the data back WITH ownership intact — the files must stay
   writable by the DynamicUser (copy as root, keep 0600-ish modes):
   `cp -a /tmp/restore/var/lib/private/freeswitch/storage/voicemail/. /var/lib/private/freeswitch/storage/voicemail/`
   (repeat for `db/voicemail_default.db`, `cdr-csv/`, and
   `/var/lib/telephony/recordings` — that one is group `telephony`,
   mode 2770 dir).
4. `systemctl start freeswitch`, then verify: dial `*98`, play a
   restored message; `tail /var/lib/private/freeswitch/cdr-csv/Master.csv`.
5. If the voicemail DB and wavs disagree (restored one without the
   other), messages may not list: restore both from the SAME snapshot.
6. SSH host keys (the pbx-prod template backs up `/etc/ssh`): only
   after a full-host rebuild, copy them back BEFORE the first sshd
   start (`cp -a /tmp/restore/etc/ssh/ssh_host_* /etc/ssh/`) so
   clients' known_hosts keep matching — a host that regenerated its
   keys breaks every client's trust.

## pbx-lens (call-history index) operations

The lens (`services.telephony.pbx-lens.*`, `modules/telephony/lens.nix`)
is a read-only index over the stack's own sources — Telnyx CDR CSV, the
messaging bridge's webhook JSONL, the voice-agent transcripts — so its
index database is DISPOSABLE: re-derivable from the sources at any
time, which is why only `state.*` paths (recordings dirs, index backup
staging) ride the host backup tool and the index itself does not.

- **Polling** — `pollEvery` (systemd time span; null disables the
  poller) sweeps Telnyx conversations with a look-back of `pollSince`
  (Go duration). The Telnyx API key file feeds both the poller and the
  recording proxy; a missing key fails the affected lane with setup
  guidance, not silently.
- **Operator surfaces (2026-12-19)** — the lens also serves what the
  stack's two retired Python apps served: the PBX health cards
  (`health.enable`: sofia profiles read over the event socket with the
  stack's one rendered password file, the watched systemd units —
  `health.extraUnits` extends the stack's own fold — and the TLS
  certificate's expiry, `health.tlsCertificate` defaulting to the
  stack's), the dialplan simulator (`simulate.enable`, default on:
  `/simulate` and the `pbx-lens simulate` verb read the GENERATED
  dialplan from the store, so a rebuild is what updates them) and the
  recordings browser (`/recordings`: the shared tree through the
  `telephony` group). A red card on a healthy host, or a report that
  stays empty: `journalctl -u pbx-lens -n 40 --no-pager -o cat`.
- **Retention** — the ingest-side window (`retention.*`, e.g. "720h"
  with a `retention:age-cutoff` label) is OPT-IN: null (the default,
  owner decision 2026-10-12) keeps everything. When enabled, the
  purge timer runs on `retention.calendar` (OnCalendar);
  `retention.dryRun` runs the purge verb with `-dry-run` — one timer
  pass logging what WOULD retire, the honest way to size a window
  before it deletes history.
- **Snapshots** — `backup.enable` stages one verified index snapshot
  nightly into the index backups directory (timer on
  `backup.calendar`). Staging only: the HOST backup tool owns
  retention and off-host shipping — include that directory in the
  host backup set (it is registered in
  `services.telephony.state.paths`).
- **Freshness + scrape (2026-11-14)** — `monitoring.freshness.enable`
  arms a timer-driven check unit reading `last_pass_age_seconds` from
  the lens's `/api/ops` JSON: it fails (and pages through the
  `telephony-alert@` OnFailure lane when `alerts.*` is wired) when the
  poller never passed (-1) or its last pass exceeds the threshold —
  3x `pollEvery` when that is a simple span ("15m" → 2700s), else set
  `monitoring.freshness.maxAgeSeconds` explicitly (fail-closed
  assertion). The ops API sits behind the identity session gate when
  `auth.enable` is on, so this arm REQUIRES auth off (asserted): run
  the lens unauthenticated on loopback — the perimeter is the bind
  address — and consume `/health/ready` + the scrape target beside an
  authenticated lens. The `stale` key in the same payload drives the
  UI banner at the binary's own 2x threshold.
  `monitoring.scrape.enable` appends the `/metrics` target to the
  shared `services.telephony.monitoring.scrapeJobs` list for a
  host-level Prometheus/Gatus.
- **`refresh` backfill recipe (2026-11-14)** — after a schema bump
  (the ContentHash-v2 re-ingest class) the index must be REBUILT, not
  patched: stop nothing, run `pbx-lens refresh` (classify-only by
  default: it prints what it would re-ingest, exit 0) over the SAME
  source flags `serve` uses (find them in `systemctl cat pbx-lens`),
  eyeball the classification (expected counts per source, no
  surprises), then re-run with `-apply` to write. The index DB is
  disposable — deleting `index.db` and letting the poller re-derive
  is the equally valid zero-flag path when the sources are complete
  on this host (the Telnyx poller only sees its look-back window:
  `refresh -apply` is the path that re-ingests OLDER history).
- **PII-safe export (`?pii=hash`)** — `GET /api/export.jsonl?pii=hash`
  hashes ONLY the structured phone numbers (FromNumber/ToNumber:
  sha256, first 8 hex chars — a correlation key, not an identifier);
  free-text fields (transcript turns, message bodies) stay RAW. Treat
  an exported bundle as PII-bearing anyway: it is for support
  hand-offs where the recipient needs call shape without dialable
  numbers, never for public sharing. The response carries
  `X-Pii-Mode: hash`; unknown values 400.
- **CSP knobs (`csp.*`, 2026-11-14)** — `csp.nonce` serves the UI with
  a nonce-based Content-Security-Policy; `csp.reportOnly` switches
  that policy's header to Report-Only for an observe-only rollout
  (meaningful only WITH `csp.nonce` — asserted; report-only switches
  the nonce policy's header, it does not create one). Rollout recipe:
  enable both, read the browser console / report endpoint for a few
  days, then drop `reportOnly` to enforce.
- **Relock pattern** — the lens input is TRACKED (lock-guard +
  commit-msg marker), and it is the sibling repo's own gate that has
  to be green first: the 2026-11-07 heal landed only after upstream
  pinned `a-h/parse` back to a templ-compatible commit AND repaired
  its `vendorHash` (a go.sum change moves the FOD hash — the 2026-09-24
  stale-vendorHash class, met from the producer side this time).
  Gate 0 for a pbx-lens relock builds the CANDIDATE rev's package:
  `nix build github:LarsArtmann/pbx-lens/<rev>#packages.x86_64-linux.default`.
- **Native login (2026-11-12, the nginx-exit Track A)** —
  `auth.enable` + `auth.publicOrigin` bring up the lens's own identity
  context (SQLite identity DB under the state dir, staged beside the
  index by the backup unit — NOT disposable); `auth.oidc.*` mounts the
  Pocket-ID sign-in beside the passkey panel (issuer, client id, a
  systemd-credential client secret read per login, the library-forced
  redirect `https://<host>/auth/oauth/<provider>/callback`, and a
  NON-EMPTY group allowlist — the group gate is the security boundary
  and empty would disable it in the binary; three eval assertions
  enforce the shape). Bootstrap: the FIRST successful OIDC login (an
  IdP account in an allowed group) provisions the operator account and
  registration closes after (MaxUsers=1); the passkey lane stays as
  break-glass. The unit orders after pocket-id-provision when the OIDC
  lane is on (the credential-source class). Failure triage: login
  401s with issuer mismatch = check issuer byte-equality; group denial
  = the IdP account carries no allowed group; the app answering 200
  for an unauthenticated browser = the identity context never opened
  (check `-auth-db` landed in ExecStart).

## Edge mode and the caddy foundations (web.edge, 2026-11-12)

`services.telephony.web.edge` selects who terminates TLS for the PBX
domain. `"nginx"` (default) renders the module vhost as always.
`"external"` renders NO vhost and forces no nginx — the host renders
its edge from the emitted route table
(`services.telephony.web.routes`, location-keyed with typed routing
semantics: sse, websockets, tlsSkipVerify, loopbackOnly, stripPrefix,
redirectTo, readTimeout/sendTimeout, contentSecurityPolicy). External
mode ASSERTS the fail-closed shape: fail2ban.nginxScanner off,
and — with tls.mode "acme" — the host
provisioning `security.acme.certs.<domain>` itself (the module's
fs-cert + renewal wiring keeps reading /var/lib/acme/<domain>). The
external-edge scanner twin is `fail2ban.caddyScanner` (JSON failregex
proven by the caddy-failregex check; orders after caddy.service and
pre-creates the log file — the missing-logpath class).

## Lock-bump runbook (webphone input)

The `webphone` flake input TRACKS UPSTREAM MAIN (no rev pin in
flake.nix; only flake.lock pins a revision). That is safe because the
stack imports the webphone repo's own `services.webphone` module —
unit, user, hardening and config rendering move in lockstep with the
binary. The price: a relock can import upstream breakage the same day
it lands upstream (it happened 2026-09-24: a stale upstream vendorHash
arrived via relock), so every bump runs the ladder below.

**Cross-release hops are not free** (webphone 2.12.0 changelog): the
one-time data importers lived in 2.10.0/2.11.0, and 2.12.0+ stops opening
`readmodels.db`, so a DEPLOYED host jumping from a pre-2.10 pin straight
to current main skips the import train. The gates below run in a VM and
cannot see that; the staging recipe (hop through a 2.10/2.11 lock, let
the unit boot, then move to HEAD) is in `docs/deploy.md` §6 Day-2.

**Pre-flight** — `python3 scripts/lock-doctor.py` shows what moved
upstream per input and whether the current HEAD has a completed CI
verdict (canceled runs report as "no verdict", never red — runner
shutdowns are infrastructure). `--target-rev <rev>` surveys a
candidate rev instead of HEAD — point it at the upstream rev the
relock will land on, so the staleness report describes the future
tree, not the current one. Confirm the webphone producer commits
you are chasing are actually ON origin/main first (`git -C
<path/to/webphone> fetch origin && git merge-base --is-ancestor <rev>
origin/main`); local-only commits cannot be picked up by a relock.
Prove-before-lock (gate 0): build the exact candidate rev BEFORE the
lock move (`nix build github:LarsArtmann/webphone/<rev>#webphone`) —
a zero-daemon-window proof, per AGENTS.md's broken-sweep incident.

**Gate ladder** (cheap first; stop and forward-pin on any red). Since
2026-11-07 the ladder below is scriptable —
`scripts/relock-ladder.sh [--browser-e2e] [--full-check]` runs gates
2–6 with per-gate verdict capture (its `GATE4_SUITES` list carries every
webphone-config suite, and the suite/check gates build with
`--no-eval-cache`, the post-move rule below) and prints the verdict table
the relock commit message cites. Two ordering rules the ladder encodes:
gate 2-before-gate-1 is allowed and encouraged (prove the candidate
rev at `github:LarsArtmann/webphone/<rev>#webphone` BEFORE moving the
lock — gate 0 doubles as that proof); and the relock may chase a
NEWER tip than the one lock-doctor surveyed (upstream main moves
mid-ritual — it did on 2026-10-05, surveyed 19 → locked 20), so
grep the final lock diff for a rev you did not survey
(`git diff flake.lock | grep -E '^\+.*"rev"'`) before trusting the
ladder result:

| # | Gate                                       | Command                                                                                                                                                                                                                                                                                                | Catches                                   |
| - | ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------- |
| 0 | Prove-before-lock                          | `nix build github:LarsArtmann/webphone/<rev>#webphone` — BEFORE the lock moves (zero daemon window: an unproven rev can be swept into the lock minutes after the survey)                                                                                                                               | broken sweep class (2026-10-28 `edf2c3f`) |
| 1 | Relock                                     | `nix flake update webphone` (the old `nix flake lock --update-input webphone` syntax is deprecated on current nix)                                                                                                                                                                                     | —                                         |
| 2 | Binary proof                               | `nix build -L .#webphone`                                                                                                                                                                                                                                                                              | stale upstream vendorHash, build breakage |
| 3 | Fast gates                                 | `nix fmt`; `nix flake check --no-build`                                                                                                                                                                                                                                                                | formatting, cross-arch eval breakage      |
| 4 | Webphone VM suites                         | `nix build -L .#checks.x86_64-linux.telephony-webphone`, plus `-fax`, `-fax-feed`, `-textagent` (ESL/auth seams), `-webphone-dynamic-directory` (directory bridge), and `-webphone-empty-secret` (config-load rejection contract); the script's `GATE4_SUITES` list is the executable copy of this row | service/config contract, gateway wiring   |
| 5 | Browser E2E (only on markup/bundle deltas) | check the upstream delta first: `git -C <webphone> diff --stat <old> <new> -- internal/web`; if non-test files moved, run the browser suite AND the auth-surface clause below                                                                                                                          | DOM/bundle + auth contract                |
| 6 | Full gate                                  | `nix flake check --no-eval-cache`                                                                                                                                                                                                                                                                      | everything else                           |

**After ANY lock move**, run the moved-surface suites with
`--no-eval-cache` once: the eval cache can serve a check derivation
from the pre-move pin and green-light a stale suite (the documented
AGENTS.md git-tree eval-cache class — this exact shape is also the
2026-10-28 gate-4 anomaly hypothesis).

Gate 5 flake signature (2026-10-05): the theme FOUC check samples
in-page rAF/interval ticks under network throttling and is
host-load-sensitive — under a build storm (load ~91) it stalled twice
at DIFFERENT points (before pair 1 / inside pair 2) on identical check
code. Recurred 2026-11-12 at load 122 (stall past
`THEME-THROTTLE-ARMED`, before the first tick pair) with the retry
GREEN even through a transient load-1017 spike — the stall is
storm-shaped, not load-magnitude-gated; the retry verdict is the one
that counts. A red is not attribution until the suite is proven at the
pre-relock base: red at base + green on retry after load subsides =
environment flake, relock exonerated. Base-attribution mechanics:
`git show <base>:flake.lock > flake.lock`, run the suite, restore the
new lock from a /tmp copy saved BEFORE restoring.
A red on the styled-404 arm (`.wp-notfound` not found) is a different
class: read the webphone journal for `GET /api/session status=401`
followed by `/login` — the island bounces an anonymous browser to the
front door, so that arm's driver runs script-free (2026-12-01); blame
the selector only when the server's own 404 body lacks the panel.

### Gate 5 auth-surface clause (unified-auth wave, added 2026-10-12)

Upstream is mid-wave on "unified auth on cqrs-htmx + server-side SIP
credential brokering" (upstream plan dated 2026-10-12; the db741fd0
delta already carried early auth-seam commits). That wave may move the
auth/config surface THIS repo pins, so any gate-5 delta that touches
an auth seam runs this clause in addition to the browser suite:

1. **Seam scan** — `git -C <webphone> diff <old> <new> -- internal/web
   internal/server | grep -iE 'login|auth|passkey|session|credential|config\.js'`
   (hit list only; non-test files already trigger gate 5).
2. **`/config.js` key set** — the strict-JSON contract (exact key set,
   boolean `phoneApi`/`crm`, LOWERCASE contact keys, per-response TURN
   REST pairs) is asserted by `tests/configjs_check.py` inside the
   webphone VM suite; producer side sits upstream in
   `internal/server/configjs.go` + `configjs_test.go`. If the diff
   touches that file pair, expect a key-set change and update the
   fixture, the island readers, and upstream's test TOGETHER (the
   2026-09-24 capitalized-keys breakage crossed exactly this seam).
3. **Login DOM selectors** — `tests/browser-e2e.py` pins `#login-form`,
   `#ext`, `#pass`, `#reg-status`, `#toasts`, `[data-tab=…]`,
   `#tab-content`, `.wp-panel`, `article.wp-row`, `.wp-danger`,
   `form.wp-compose-new`, and (since the 2026-10-27 ended-card
   contract) `.wp-ended-card` + `.close-ended-btn` — ended call cards
   PERSIST until dismissed via `settle_and_close()`, they never
   auto-dismiss. Grep the upstream `.templ` sources for every
   selector BEFORE running the browser suite (the contacts revert
   6989b99 survived the E2E only because selectors were pre-checked).
4. **`/phone-api` gate** — the listener gate (401 without a session
   while the API is off) is asserted in `tests/webphone.nix`; the native
   API's own behaviour (session + CSRF, another extension 401, range
   seek, delete) in `tests/webphone-phone-api.nix`; credential
   brokering may move WHERE the SIP password comes from — if upstream
   stops serving `authpassword` via the legacy path, the vhost/domain
   derivation of `services.telephony.webphone.passkey.*` and the
   extension `passwordFile` options need re-derivation in this repo.
5. **Passkey-suite selectors** (added 2026-11-14, the 2.14.0 lesson):
   `tests/passkey-e2e.py` pins its own DOM (#enroll-form,
   #enroll-token, #enroll-credential-name, #enroll-status,
   #enroll-error, #lp-email, #lp-login-btn) and the session probe is
   GET /api/session (200 with the cookie; POST is the PBX-verified
   extension login + CSRF-gated since 2.14.0). Grep the upstream
   `.templ` + `internal/server/auth/session_api.go` BEFORE rerunning
   the passkey suite.
6. **Ring wire contract** — the shim's forward is locked field-for-field
   against `tests/ring-wire-contract.json` (vendored from
   `internal/server/hooks/ring.go`); a delta touching that file refreshes
   the vendored contract and re-diffs the dialplan template
   (modules/freeswitch.nix) in the same commit.

A hit in any step that survives the suites unchanged gets one line in
the relock commit message ("auth surface re-verified, no contract
moved"); a moved contract gets the fixture/selector updates in the
SAME commit as the relock, never a follow-up.

**Forward-pin rule**: if gate 2+ breaks on a fresh upstream rev, do NOT
debug it here — forward-pin past it: relock to the first rev after the
breakage that passes the ladder, and name old→new revs plus the reason
in the commit message. The webphone repo has no build CI of its own,
so upstream "main" being green is unproven until our gate 2 says so.

**Commit convention**: relock commits name `old -> new` revs and the
why (feature picked up, delta shape, which gates ran). Pre-draft the
CHANGELOG entry BEFORE starting the ladder and land it in the SAME
commit as the relock — a verdict written after the fact is how the
`5f331e6` overclaim happened. When the daemon sweeps BOTH tracked
inputs in one heuristic commit (the 2026-10-31 `afcd2d5` shape), the
attribution entry must heal ALL the arms the sweep moved — an entry
naming only webphone leaves the pbx-lens move unattributed and
`checks.lock-guard` red on main. Cite revs,
never "webphone >= X.Y" — upstream version literals and tags lag main
(tags stop at v2.6.0 while the binary reports 2.7.0).

**Recursive-update lane** (monthly bot PR review): the flake-update
bot refreshes ROOT-level inputs only. A sub-flake's OWN inputs
(`nix-ssh-config/flake-parts`, `nix-ssh-config/home-manager`, …)
drift forever until refreshed by hand:
`nix flake update <parent>/<child>`. Re-run it whenever lock-doctor
shows a child behind: the 2026-11-07 pass claimed both nix-ssh-config
children, yet the lock still carried `home-manager` on its Sep-18 rev
until the 2026-11-10 refresh (`home-manager` 4ac5a2ae -> 82ce401a,
`flake-parts` 31729ca8 -> ea2630b7 and `treefmt-nix`
27b3b12a -> 0d6d739a, the last two deduped onto the root pins; all 50
check drvPaths proved byte-identical except the 8 self-embedding
ones). `pbx-lens`'s `go-nix-helpers` children stay as upstream pins
them: they belong to a tracked input's build tooling, not to this
stack's evaluation. Reviewing a bot PR, check for nested-input
staleness with lock-doctor before approving.

**Hygiene notes** (2026-11-07 hardening batch):

- After editing `pre-commit.settings.hooks` in flake.nix, REGENERATE
  the battery (`nix develop -c true`) before the next commit — the
  stale `.pre-commit-config.yaml` store symlink runs the OLD hook set
  against the NEW tree shape.
- A hook entry that execs a LONE store file cannot import its script
  siblings: `entry = "python3 ${./scripts/x.py}"` copies ONLY x.py to
  the store, so `from tracked_inputs import …` dies with
  ModuleNotFoundError and the stage rejects EVERY commit (the
  2026-11-07 lock-move-guard breakage — every hand-authored commit
  bounced until the entry became a writeShellScript wrapper exporting
  `PYTHONPATH=${./scripts}`). Both regression nets
  (`scripts/verify-hook-selfheal.sh`, `scripts/lock-move-canary.sh`)
  exercise the installed-hook path; run them after ANY battery edit.
- The browser E2E's restart drill assumes the webphone service's
  graceful-shutdown deadline is honored; under host load the deadline
  expires, the service exits 1, the island reconnect-storms, and the
  phase chain drifts past the 180 s marker deadline — a red under
  load is the FOUC class, not attribution (re-run at the base
  before blaming a relock).

**Daemon race**: the auto-commit daemon can land a heuristic commit
SECONDS after your flake.lock/CHANGELOG edits (it beat a ritual commit
by 7s on 2026-10-03 and the re-author needed a `git reset --soft`).
Minimize the relock→commit window; when the daemon races you and both
commits are yours and unpushed, soft-reset and re-author immediately.
The GitHub `flake-update` bot refreshes every top-level input EXCEPT
the tracked inputs (webphone and pbx-lens) since 2026-10-03 — it is never a sweep source for either, but
its PR requires the owner toggle "Allow GitHub Actions to create and
approve pull requests" (Settings → Actions → General).

Upstream-side owner commands (releasing, tagging, host rebuilds) live
in the webphone repo's owner command sheet:
`docs/planning/2026-09-24_19-25_owner-terminal-command-sheet.md` there
(a point-in-time snapshot — annotate, never rewrite).

## Sweep executor instrumentation (G4 decision packet, 2026-11-14)

The unattributed `nix flake update` sweeps remain the standing incident
class. Containment is COMPLETE (checks.lock-guard + the commit-msg
tripwire catch every CLI-committed move post-hoc; the daemon lane is the
gap — see docs/drafts/2026-11-14_pma-committer-exclude-pathspecs.md,
which also carries the fleet exposure measurement: 218 lock-carrying
repos saw daemon commits within 30 days). Attribution needs ONE of two
mechanisms; both are sketched so the G4 call is five minutes, not a
research task:

- **auditd (recommended)**: rules on execve of the nix binary filtering
  "flake update" — `/etc/audit/rules.d/nix-flake-update.rules` with
  `-a always,exit -F arch=b64 -S execve -F path=/run/current-system/sw/bin/nix -k nix-flake-update`,
  then correlate `ausearch -k nix-flake-update` against lock-move
  timestamps. Cost: auditd on the workstation, rule maintenance, log
  noise on every nix invocation.
- **nix wrapper**: move the real binary aside and interpose a script
  that logs argv when it matches `flake update` then execs the real
  one. Cost: survives nix profile switches only if wired into the
  system package list; a wrapper drift class of its own.

Either way the capture window needs only days: the sweeps fire 1-3x per
week. Decision gate G4: instrument now, or accept containment.

## BuildFlow invariants (full pipeline, operator note)

A full BuildFlow run MUST carry the time cap:
`buildflow --build-mode full --max-time 60m` — 1h is the flag maximum,
there is NO config key for it and `BUILDFLOW_MAX_TIME` is NOT honored
(flag only). Without the cap the 5-minute hard-kill lands mid-`nix
build`, which realizes every VM-test check (20–60 min after any source
change) and leaves half-realized state behind. Fast gates first:
`nix fmt` + `nix build .#checks.x86_64-linux.telephony-eval` precede
any VM-realizing run. The expected green shape of a full run ends at
the findings gate with exactly the accepted remainder (the NAT 5060
port-pair findings + sounds.nix hash infos) — that IS green. Run
doctor inside `nix develop`: missing-tool findings are PATH-dependent.

**Verdict tiers** (rule, 2026-11-14): every verdict written into a
durable doc names its proof tier — `session-proof` (one shell run) <
`suite-green` (a named check/suite passing) < `airtight` (origin
verdict via `gh run view <id> --json headSha,status,conclusion,event,jobs`
with step timestamps read; a canceled run is NO verdict). A local
suite-green on a warm store needs `--no-eval-cache` after any lock
move before it counts (the eval-cache stale-pin class). Verdict
probes themselves run un-piped (`> log 2>&1; RC=$?`) — the pipe-mask
false-green class is documented in AGENTS.md's process rules and
docs/lessons/operating.md.
