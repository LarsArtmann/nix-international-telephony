# Deploying for real

From zero server to a verified first call. The demo (`nix run .#vm`,
`hosts/pbx`) is deliberately throwaway: tmpfs root, root autologin,
plaintext demo secrets, QEMU port forwards. A real deployment uses the
production host template **`hosts/pbx-prod`** (`nixosConfigurations.pbx-prod`)
— file-based secrets only, ACME TLS, CDR, real disk/boot fixtures — plus
this runbook. Day-2 operations (fs_cli, cert rotation, gateway debugging)
live in [`ops-runbook.md`](ops-runbook.md).

Every `CHANGEME` marker in `hosts/pbx-prod/default.nix` corresponds to a
step below.

## 1. Prerequisites

| Need             | Notes                                                                                                                                                                                        |
| ---------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Server           | Any NixOS-capable x86_64 or aarch64 box; 1 vCPU / 2 GB is plenty for a small office. A VPS with a public IPv4 keeps the TLS story simple.                                                    |
| DNS              | `A` (and `AAAA`) record for your domain (e.g. `pbx.example.com`) pointing at the server. ACME needs ports 80 and 443 reachable from the internet.                                            |
| Operator SSH key | `hosts/pbx-prod` authorizes the keys tracked in the [nix-ssh-config](https://github.com/LarsArtmann/nix-ssh-config) input (`sshKeys`). Swap in your own `authorizedKeys` if that is not you. |
| ITSP account     | Optional until you want PSTN calls: SIP username/password, proxy, one DID (your inbound number), and the provider's source IP ranges for the ACL.                                            |
| Secrets          | 8 mandatory plus the optional ones (short random strings), generated in step 3.                                                                                                              |

Ports: the module opens everything the stack needs itself (see the
canonical listening-port table in
[`ops-runbook.md`](ops-runbook.md#health-checks)); the two things to double-check
in a hoster/VPS firewall are **TCP 22** (SSH — not a telephony port, but you
firewall yourself out without it) and, in `tls.mode = "acme"`, **TCP 80**
(ACME's HTTP-01 challenge — no 80, no certificate, dead webphone).

## 2. Configure the host

Edit `hosts/pbx-prod/default.nix` (or copy the directory and adjust the
flake wiring):

1. **Domain + email** — `services.telephony.domain`, the parent
   `networking.domain` and `tls.acmeEmail` (all `CHANGEME`).
   LAN-only deployment: drop the whole `tls` block instead —
   the default `self-signed` mode needs no DNS or open ports, at the cost of
   a browser warning.
2. **Timezone** — `time.timeZone` ships hard-set to `Europe/Berlin`; set
   your zone here, not just in your head. Two surfaces read it at runtime:
   ring-group day/hour windows evaluate in the host zone (FreeSWITCH), and
   the webphone renders call timestamps from it (`modules/telephony/web.nix`
   derives the app timezone with a UTC fallback).
3. **Disk + bootloader** — declared, not hand-rolled: `hosts/pbx-prod/disk.nix`
   (disko) describes the Hetzner cx22 shape (ext4 on `/dev/sda`, GPT + BIOS
   boot); UEFI hosts want an ESP + `boot.loader.systemd-boot` instead.
4. **Gateway** — uncomment `gateways.itsp` and fill it with your provider's
   values; set `allowedCidrs` plus `firewall.restrictExternalTo` to the
   provider's source networks so port 5080 is not world-open. Without a
   gateway, PSTN dialling answers 503 and nothing is wrong.
5. **Network** — DHCP is on by default; pin a static address if DNS and the
   ITSP ACLs will point at this host long-term.
6. **Behind NAT?** — set `services.telephony.natAddress` to the public IP.
7. **WhatsApp (optional)** — enable the bridge's WhatsApp lane only AFTER
   the number is registered on a WABA, in this order (a live WABA is a
   portal/Meta lane, not a Nix one):

   1. Portal: Messaging → WhatsApp → run the **embedded signup** (creates
      the Meta Business Manager / WABA on the Telnyx account).
   2. Verify the number by **VOICE OTP**. SMS-to-VoIP DIDs is Meta
      "Not Recommended" — the SMS code routinely never arrives on virtual
      numbers; the voice call does. Retry verification with the
      phone-call option if the SMS stalls.
   3. Host: set `services.telephony.messaging.whatsapp = { enable = true;
      dids = [ "+1…" ]; }` next to the messaging secrets (see the
      commented block in `hosts/pbx-prod`). `whatsapp.dids` is never defaulted — it
      must be a number that COMPLETED signup; enabling without
      `messaging.enable` warns at eval time. `dids` may list several
      registered numbers: the FIRST entry is the default From, an
      inbound thread always answers from the number the customer wrote
      to, and an optional `fromByCountry` picks a From by the
      destination's calling code (every value must be in `dids`):

      ```nix
      whatsapp.dids = [ "+15551230001" "+496912345678" ];
      whatsapp.fromByCountry = { "+49" = "+496912345678"; };
      ```

      An unregistered entry fails only its own sends, so the order of
      work is: signup per number, then add it to `dids`.
   4. Rebuild + restart `telnyx-webhooks`; `GET /telnyx/webhooks/health`
      stays `{"ok": true}` and `/gateway/health` now reports the
      `whatsapp_from` number.
   5. Round trip: in the webphone, send to `whatsapp:+<your-mobile>` (the
      colon form; the sanitizer also accepts `whatsapp+…`); reply from
      the phone and see the reply land in the SAME thread (inbound
      senders are tagged `whatsapp+<number>` — one thread both
      directions). `tests/whatsapp_probe.py` automates the round trip
      with a verdict table.

   Inside the 24-hour customer-service window free-form text works both
   ways; business-initiated conversations outside it need pre-approved
   templates (portal lane — template sends are deliberately NOT wired
   into the bridge). `preview_url` stays deliberately `False` on text
   sends (spec default; no link previews until asked for).

## 3. Secrets

The template uses `*File` options exclusively: no credential lands in the
world-readable Nix store, and exactly-one-of plain/file is asserted at eval
time. The files it expects (all single-line):

| File (`secretsDir = /var/lib/telephony-secrets` as shipped) | Option reading it                                                                                                            |
| ----------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `telephony_event_socket`                                    | `eventSocketPasswordFile` (fs_cli)                                                                                           |
| `telephony_ext_1000` / `_1001`                              | `extensions.<n>.passwordFile`                                                                                                |
| `telephony_turn`                                            | `turn.authSecretFile` (coturn)                                                                                               |
| `telephony_gw_itsp`                                         | `gateways.itsp.passwordFile`                                                                                                 |
| `telephony_backup_repo`                                     | `backups.repositoryFile` (restic URL, e.g. Storage Box)                                                                      |
| `telephony_backup_password`                                 | `backups.passwordFile` (restic repo password)                                                                                |
| `telephony_alert_url`                                       | `alerts.urlFile` (webhook that receives unit failures)                                                                       |
| `webphone_gateway_secret`                                   | `messaging.gatewaySecretFile` (only when messaging.enable: shared secret with the webphone webhook gateway)                  |
| `telnyx_api_key`                                            | `messaging.telnyxApiKeyFile` (only when messaging.enable: Telnyx V2 API key; a `PLACEHOLDER*` content fails outbound closed) |
| `telephony_webhook_token`                                   | `messaging.webhookTokenFile` (only when messaging.enable: bearer token gating GET /telnyx/webhooks/recent)                   |

Generate values, e.g. `openssl rand -hex 24` (on hosts with the default
`opsTools` baseline openssl is already on the shell; otherwise
`nix shell nixpkgs#openssl -c openssl rand -hex 24`).

**Option A — sops-nix (recommended).** Follow the complete recipe in
[`secrets.md`](secrets.md): add `sops-nix` as an input, declare the
`telephony_*` secrets (remember `owner = "turnserver"` for
`telephony_turn`), and SET `secretsDir = "/run/secrets"` in the
template: that is where sops-nix renders them at activation (the
shipped value is the manual-files directory below).

**Option B — manual runtime files.** Keep the shipped
`secretsDir = "/var/lib/telephony-secrets"` (a persistent directory;
`/run` is tmpfs and empties on reboot), then on the target host before
the first switch:

```console
install -d -m 700 /var/lib/telephony-secrets
install -m 600 /dev/null /var/lib/telephony-secrets/telephony_event_socket
printf '%s' "$(openssl rand -hex 24)" > /var/lib/telephony-secrets/telephony_event_socket
# …repeat for every file in the table above…
```

The event-socket password file has a second reader: at boot
`telephony-esl-auth.service` copies it to
`/var/lib/telephony/esl-password` for the webphone's phone API and the
pbx-lens health cards. That unit fails closed on a missing or empty
file, and the webphone and the lens restart until it succeeds, so a
secret provisioner that writes the file during boot (not these manual
files, and not sops-nix, which installs before it) orders itself before
`telephony-esl-auth.service`.

Without these files the telephony units fail fast at start (systemd
`LoadCredential`), which is the intended loud failure — no secret, no PBX.

## 4. Install

All three paths build the same `.#pbx-prod` flake output; pick one:

**Before any install hand-off — initrd driver gate.** The 2026-09-14
first install hung forever at the root-device wait: the initrd shipped
zero virtio drivers while eval, build, and every VM suite were green
(`checks.initrd-audit` now gates this in CI, but run it explicitly when
installing from a private flake whose config may differ):

```console
nix run .#initrd-audit -- --platform cloud \
  "$(nix build --no-link --print-out-paths \
    .#nixosConfigurations.pbx-prod.config.system.build.initialRamdisk)/initrd"
```

`cloud` expects `virtio_pci`/`virtio_blk`/`virtio_scsi` (QEMU/Hetzner
Cloud), `metal` expects `nvme`/`ahci`; `--modules a,b,c` overrides.

**Fresh server, from your workstation (nixos-anywhere):** create the VM
(Hetzner Cloud console or API — the proven pattern is a Debian image with
cloud-init user-data that installs your key, cf. the private flake's
`cloud-init.yaml`), then run

```console
nix run github:numtide/nixos-anywhere -- --flake .#pbx-prod --target-host root@<server-ip>
```

The disk layout is part of the flake (`hosts/pbx-prod/disk.nix`, executed
via disko), so the target only needs SSH. After the install the server's
host key changes — `ssh-keygen -R <server-ip>` before the next login.

**Fresh server, from a NixOS installer:** partition/mount per your
`fileSystems`, then `nixos-install --flake .#pbx-prod`. On first boot the
hardened sshd only accepts the configured keys — make sure you can
authenticate before you leave the console.

**Existing NixOS host:** deploy remotely and roll back the same way:

```console
nixos-rebuild test --flake .#pbx-prod --target-host root@<host>   # no boot entry
nixos-rebuild switch --flake .#pbx-prod --target-host root@<host> # activate + generations
```

## 5. Verify

The off-host half of this section is mechanized:
[`scripts/verify-live.sh <domain>`](../scripts/verify-live.sh) runs the
TLS/cert, webphone, `/healthz`, `/phone-api`-401 and messaging-receiver
probes from any machine and prints a per-check report (nonzero exit on
any failure). The on-host block below covers what only the server
itself can see.

Run the health-check block from
[`ops-runbook.md`](ops-runbook.md#health-checks) — in short, everything in
this list must pass:

```console
systemctl is-active freeswitch nginx coturn
fs_cli "sofia status"                        # internal + external RUNNING
fs_cli "sofia status gateway itsp"           # state REGED (with a gateway)
fs_cli "originate loopback/9196 &park()" && fs_cli "hupall"
curl -fsS https://<domain>/ >/dev/null       # real cert, no warning
```

(The `fs_cli` calls assume the runbook's shell alias; on this template the
password lives in a file — Option B deployments use
`fs_cli -p "$(cat /var/lib/telephony-secrets/telephony_event_socket)" -x …`,
sops-nix deployments use `/run/secrets/…` instead.)

The operator tooling baseline (`opsTools`, on by default) puts `btop`,
`dig`, `tcpdump`, `jq`, `openssl` and the rest of the runbook's tool
table on the host shell — see the runbook's "On-host tooling" section
before reaching for `nix shell nixpkgs#…`.

Then the human checks:

- Webphone: log in as 1000, dial **9196** — echo within a second proves
  signaling, ICE/TURN and RTP end to end.
- Inbound: call your DID from a mobile phone; the ring group should ring.
- Phone API (the template enables `webphone.phoneApi.enable`): the
  webphone's own routes answer through a browser session, not SIP
  credentials — sign in as 1000 and open the Voicemail tab (summary
  badge, message list, playback) and the History tab. Without a session
  the raw routes answer 401:

  ```console
  curl -s -o /dev/null -w '%{http_code}\n' https://<domain>/phone-api/voicemail/1000/summary
  ```

- Operator surfaces (when the deployment enables
  `services.telephony.pbx-lens`): on the lens's loopback listener
  (with `auth.enable` off; behind the lens's login when it is on)
  `curl -s http://127.0.0.1:8300/api/pbx-health` reports both sofia
  profiles `RUNNING`, the tracked units and the certificate's days
  left, `curl -s 'http://127.0.0.1:8300/simulate?dest=9196'` names the
  echo-test route, and `/recordings` lists the day's WAVs once a call
  was recorded. `/operator/` and `/recordings/` on the PBX vhost answer
  404 since 2026-12-19: drop those routes from the edge config.
- Fax (if enabled): the feed units are active and the fax directory is
  in place: `systemctl is-active telephony-fax-feed.service
  telephony-fax-feed.path` and `ls -ld /var/lib/telephony/recordings/fax`
  (group `telephony`) — received TIFFs land there.

If the webphone is dead but softphones work, it is almost always the wss
hop — see the hint under "Health checks" in the runbook.

### 5.1 Post-deploy browser smoke (the full pass)

The checklist above proves the surfaces answer; the browser smoke proves
the app WORKS in a real browser the way the VM E2E does. Order:

1. `scripts/verify-live.sh <domain>` — the 14-check server-side smoke
   (v2-service shape, ports, cert, receiver). Fix reds BEFORE the
   browser pass; its tail prints this section's paste-pack.
2. `scripts/pbx-status.sh <domain>` — one-shot triage dump (units,
   registrations, gateway REG, listeners, recent errors) to attach to
   any support question.
3. Real browser, real user shape (headless E2E cannot do this part):
   log in as an extension → the pill goes green (registered) → dial
   9196 and answer → hang up → open History (a row for the echo call)
   → open Voicemail (the summary answers). If ANY step breaks, capture
   what the VM E2E dumps capture: the browser console, the Network
   tab's `wss://<domain>/sip` frames, and `scripts/pbx-status.sh`
   output — the runbook's "Webphone failure playbook" works the same
   tree top-to-bottom on a live host.
4. Theme quick-check: toggle dark/light once — a FOUC on a live host
   means the vhost serves `/assets/theme-preload.js` wrong (the VM
   suite's theme lane proves the mechanism; this checks YOUR vhost).

### 5.2 Outbound trunk (gateway) diagnosis

Webphone shows "The SMS/call gateway did not answer" or every outbound
call dies instantly with `503 GATEWAY_DOWN` (Q.850 cause 809): sofia has
marked the gateway unusable. Work the ladder top down:

1. **Gateway state.** `fs_cli "sofia status gateway itsp"`:
   - `NOREG`/`UP` is the HEALTHY state for `register = false` gateways
     (sofia's "no registration, permanently usable for outbound" state —
     a state machine like `TRYING`/`FAILED`/`FAIL_WAIT` here means the
     gateway is wrongly configured as registering or its REGISTERs are
     failing).
   - `REGED` is healthy for `register = true`.
2. **Per-call digest death, silent.** Caller gets 480 with Q.850
   cause 96 (`MANDATORY_IE_MISSING`) and the freeswitch journal says
   NOTHING about the gateway: the 407 challenge was judged
   ILLEGITIMATE by sofia's gateway-challenge anti-spoof check. The
   known cause: the gateway `proxy` carries URI params
   (`";transport=tcp"`) WITHOUT a `":port"` before them — sofia
   truncates the proxy at the last `":"` without stripping params, the
   suffix leaks into the host comparison, and every challenge is
   abandoned. The module warns at eval time; fix the shape to
   `"host:port;params"` (e.g. `sip.provider.example:5060;transport=tcp`)
   or a bare host. Full evidence chain:
   [`docs/lessons/freeswitch.md`](lessons/freeswitch.md); the
   `telephony-noreg-gateway-tcp` VM test pins the good shape.
3. **403 on every outbound INVITE (cause 21), from this server only.**
   Some providers fraud-screen datacenter IP ranges: identical digest
   INVITEs ring through from a residential IP and 403 instantly from a
   VPS. Compare from another network (the repo's `tests/sip.py` against
   the provider), then raise a support ticket with both captures — no
   local change fixes this class.
4. **REGISTER-cycle backoff (register = true gateways).** A provider
   load-balancer that re-challenges REGISTERs with fresh nonces within
   one connection can push sofia's linear retry backoff into
   `FAIL_WAIT` for minutes (set `retrySeconds` low to recover tighter);
   if the provider only misbehaves on REGISTER, `register = false`
   with per-call digest auth avoids the state machine entirely.
5. **Read the CDRs.** `Master.csv` rows carry the hangup cause — a
   burst of 403-terminated rows (inbound or outbound) is a
   provider-side rejection, not local audio/media. Inbound dead with
   zero CDR rows means the INVITEs never arrived (firewall/ACL/
   `allowedCidrs`/portal routing) — check those before FreeSWITCH.

## 6. Day-2

- Updates: `nixos-rebuild switch --flake .#pbx-prod --target-host root@<host>`;
  `test` before `switch` when nervous, `--rollback` when sorry. Old
  generations stay bootable.
- Certificates rotate themselves (ACME renewal re-provisions FreeSWITCH via
  `telephony-fs-cert.path`); manual modes are covered in the runbook.
- Everything is declarative: the fix for a broken unit is an option change
  and a rebuild, never editing files under the store.
- **Webphone upgrades are staged, not free.** Upstream's one-time data
  importers lived in webphone 2.10.0/2.11.0; 2.12.0+ opens `system.db`
  directly and no longer imports pre-SUPERB data ("v2.12.0 requires
  passing through v2.10.0/v2.11.0 first on deployments with pre-SUPERB
  data" — webphone CHANGELOG 2.12.0). This flake's pin has been at or past
  2.10.0 since 2026-11-09, so a host last deployed before that date must
  hop: rebuild once at a commit of this repo whose `flake.lock` pins
  2.10.x or 2.11.x (`git log -p -- flake.lock` finds the boundary; `nix
  flake metadata <rev>` confirms the webphone rev), let the unit boot
  once, then rebuild at current HEAD. Fresh installs need nothing — there
  is no old data to import.

## 7. Known gaps (honest list)

- **No emergency calling (911/112).** Keep a mobile phone around.
- SIP-scanner exposure: enable `services.telephony.fail2ban` (shipped in
  v0.2.0; digest auth stays the real gate — rotate secrets, keep
  `allowedCidrs` set). Rotate `turn.authSecret` to evict all TURN users at
  once.
- Backups and failure alerting are wired options (`services.telephony.backups.*`,
  `services.telephony.alerts.*`); this template ships them enabled against
  `CHANGEME`-marked secret files. A restore rehearsal and the target
  inventory live in [`ops-runbook.md`](ops-runbook.md#backups).
- Recording consent is a legal question, not a technical one
  (`recording.enable` defaults to true).
- **Clock jumps:** FreeSWITCH's internal clock never follows a backwards
  system-clock correction — after an NTP adjustment, restart `freeswitch`
  if date-time routing (`timeWindow`) matters (see the runbook's "Clock
  behavior" section).
