# nix-international-telephony

[![CI](https://github.com/LarsArtmann/nix-international-telephony/actions/workflows/ci.yml/badge.svg)](https://github.com/LarsArtmann/nix-international-telephony/actions/workflows/ci.yml)

A complete open-source telephony stack for NixOS, expressed in one flake:
**FreeSWITCH** PBX with browser-based WebRTC calling, voicemail, call recording,
simultaneous-ring groups, STUN/TURN traversal, and an ITSP gateway for
international numbers — all declared as Nix options and verified by NixOS VM
suites, eval checks and lint gates.

> This flake implements the Nix-native equivalent of the commonly recommended
> "FusionPBX + WebRTC" stack. FusionPBX/FreePBX themselves (PHP applications
> with interactive installers) are not packaged for Nix; here the same
> capabilities are provided by generating FreeSWITCH XML from Nix options.

## Architecture

```mermaid
flowchart LR
    subgraph clients["Clients"]
        phone["Browser webphone<br/>(SIP.js, WebRTC)"]
        soft["SIP softphone<br/>(UDP/TCP 5060, TLS 5061)"]
    end

    subgraph host["NixOS host — services.telephony"]
        nginx["nginx :443<br/>webphone + /recordings/<br/>wss proxy at /sip"]
        sofia["FreeSWITCH<br/>internal :5060/:5061/:7443 (wss)<br/>external :5080<br/>dialplan, voicemail"]
        turn["coturn :3478<br/>STUN/TURN relay"]
        cfg["webphone /config.js<br/>(per-response TURN creds)"]
        agent["AI voice agent<br/>(Gemini, ESL loopback)"]
        lens["pbx-lens call index<br/>(reads CDR + webhook log)"]
        rec["/var/lib/telephony/recordings<br/>(shared dir, basic auth)"]
    end

    itsp["ITSP / PSTN<br/>(E.164 trunk)"]

    phone -- "wss (TLS)" --> nginx
    nginx -- "wss (TLS, loopback :7443)" --> sofia
    soft -- "SIP" --> sofia
    phone -- "STUN/TURN + RTP" --> turn
    cfg -.-> nginx
    sofia -- "record_session" --> rec
    nginx -- "listing" --> rec
    sofia <-- "SIP trunk" --> itsp
    sofia <-. "ESL :8021 (loopback)" .-> agent
    sofia -- "CDR CSV" --> lens
    nginx -- "webhook JSONL" --> lens
```

Everything inside the host box is declared by Nix options and generated
from them; the diagram maps one-to-one onto the units in
[`docs/ops-runbook.md`](docs/ops-runbook.md).

## What you get

| Capability             | Implementation                                                                                                                                                                                                                                                                                                                          |
| ---------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Browser calling        | Self-hosted webphone ([github:LarsArtmann/webphone](https://github.com/LarsArtmann/webphone), Go service) at `https://<domain>/` over WebRTC (`wss` proxied by nginx)                                                                                                                                                                   |
| Passkey login          | Optional WebAuthn/passkey login for the webphone (`services.telephony.webphone.passkey.*`); extension passwords derived from the PBX config                                                                                                                                                                                             |
| Call transfer          | Blind (REFER) and attended transfer from the webphone's in-call panel                                                                                                                                                                                                                                                                   |
| Operator window        | Read-only ops dashboard at `/operator/`: live health cards, CDR viewer, SMS inbox, dialplan dry-run simulator                                                                                                                                                                                                                           |
| Inbound fax            | `rxfax` on a fax extension (mod_spandsp, T.38 disabled — the trunk posture); TIFFs land on disk, and `fax.feed` forwards them to the webphone Fax tab as PDFs                                                                                                                                                                           |
| SIP registrations      | FreeSWITCH `internal` profile: UDP/TCP 5060, TLS 5061, WebSocket via nginx 443                                                                                                                                                                                                                                                          |
| International calls    | E.164 dialling routed through declarative ITSP gateways (`services.telephony.gateways`)                                                                                                                                                                                                                                                 |
| SMS & WhatsApp         | Telnyx messaging bridge: inbound SMS/MMS and WhatsApp land in the webphone Messages tab; outbound rides the Telnyx API, and `whatsapp:+<number>` destinations use the WhatsApp channel (`messaging.whatsapp.enable`)                                                                                                                    |
| Text agent (autopilot) | `services.telephony.textagent`: supervised SMS agent that drafts replies in the contact's language with Gemini (confidence-scored, English gloss) behind a shared-secret review API (approve/edit/discard), plus an after-hours autopilot mode with an honest identity signature, STOP suppression, VIP protection and a daily briefing |
| AI voice agent         | Gemini voice agent (`services.telephony.agent`) answers designated DIDs and drives the call over the event socket — per-DID language, transcript + recording, health watchdog                                                                                                                                                           |
| Call-history index     | [pbx-lens](https://github.com/LarsArtmann/pbx-lens) (`services.telephony.pbx-lens`): searchable call/transcript index over CDRs + messaging, with backups and retention purge                                                                                                                                                           |
| Off-host backups       | `services.telephony.backups.*`: restic snapshots of recordings, voicemail, CDR/JSONL state and the identity DBs; `state.paths` / `state.sqliteDatabases` are the inventory the backup job rides                                                                                                                                         |
| Failure alerting       | `services.telephony.alerts.*`: an `OnFailure` webhook unit that fires when any telephony unit fails (`url` or `urlFile`, exactly-one-of asserted)                                                                                                                                                                                       |
| Inbound numbers (DID)  | Gateway DID routed to an extension or ring group                                                                                                                                                                                                                                                                                        |
| Simultaneous ring      | Ring groups + multi-device registration per extension                                                                                                                                                                                                                                                                                   |
| Ring + push hooks      | `ringhook.*` forwards per-extension ring/end facts from the dialplan to the webphone's `/hooks/ring`; `webphone.push.*` is the ntfy/FCM facade for missed-call and ring pushes (a transport token is owner-gated)                                                                                                                       |
| Dynamic SIP directory  | `directory.mode = "xml_curl"`: mod_xml_curl answers REGISTER-time lookups from the webphone's derived per-session credentials, with a static fallback set for outages                                                                                                                                                                   |
| Trunk profile          | `trunkProfilePort` hosts the gateways on a dedicated outbound sofia profile, so an outbound INVITE egresses a socket the carrier cannot attribute to the inbound connection                                                                                                                                                             |
| Call detail records    | `cdr.enable` appends one CSV row per call leg to `/var/lib/freeswitch/cdr-csv/Master.csv` (read by pbx-lens and the operator window)                                                                                                                                                                                                    |
| Call recording         | `record_session` WAV files under `/var/lib/telephony/recordings` (browsable over HTTPS, see below)                                                                                                                                                                                                                                      |
| Voicemail              | Per-extension boxes, check with `*98` from your phone                                                                                                                                                                                                                                                                                   |
| NAT traversal          | coturn STUN/TURN, credentials handed to the webphone via `config.js`                                                                                                                                                                                                                                                                    |
| Hardened SSH           | key-only sshd from [nix-ssh-config](https://github.com/LarsArtmann/nix-ssh-config), post-quantum ML-KEM hybrid kex first                                                                                                                                                                                                                |
| Echo test              | Dial `9196` to verify audio end to end                                                                                                                                                                                                                                                                                                  |

## Quick start (demo VM)

```console
nix run .#vm
```

Boots an ephemeral QEMU VM (root autologin, throwaway tmpfs root) with:

- domain `pbx.example.com`
- extensions **1000** (Alice, password `demo-1000-a1b2c3`) and **1001** (Bob, `demo-1001-d4e5f6`)
- ring group **2000** (rings both simultaneously)
- the webphone at `https://localhost:8443/` (host port 8443 is forwarded to
  the VM; self-signed cert — accept the warning; the console banner repeats
  these credentials on every root shell)
- an ops shell at `ssh -p 2222 root@localhost` (host port 2222 forwarded to
  the VM's sshd — key-only, the tracked `nix-ssh-config.sshKeys`)
- echo test at extension `9196`

Inside the VM, check health:

```console
fs_cli -p demo-es-9f1e2c -x "sofia status"
```

Two browsers (or a browser + any SIP softphone registered to
`1000@pbx.example.com`) can call each other and `2000`.

## Deploying for real

The demo VM is deliberately throwaway. Real deployments use the production
host template `hosts/pbx-prod` (`nixosConfigurations.pbx-prod`):

- file-based secrets only (`*File` options, nothing in the Nix store)
- Let's Encrypt TLS via `tls.mode = "acme"` (or self-signed for LAN-only)
- CDR on, hardened keys-only SSH, ITSP gateway + ACL posture ready to fill in

```console
nixos-rebuild switch --flake .#pbx-prod --target-host root@<host>
```

The complete runbook — server/DNS/ITSP prerequisites, secrets provisioning
(sops-nix or manual), install paths (nixos-anywhere, installer, existing
host), a post-deploy verification checklist and rollback — lives in
[`docs/deploy.md`](docs/deploy.md). Day-2 operations are covered in
[`docs/ops-runbook.md`](docs/ops-runbook.md).

## Using the module in your own NixOS host

```nix
{
  inputs.telephony.url = "github:LarsArtmann/nix-international-telephony";

  outputs = { self, nixpkgs, telephony }: {
    nixosConfigurations.pbx = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        telephony.nixosModules.telephony
        {
          services.telephony = {
            enable = true;
            domain = "pbx.example.com";
            eventSocketPassword = "change-me";   # fs_cli
            turn.authSecret = "change-me-too";     # coturn REST-style credentials

            extensions."1000" = {
              password = "a-real-secret";
              displayName = "Alice";
            };
            ringGroups."2000".members = [ "1000" ];

            gateways.main = {
              proxy = "sip.provider.example";
              username = "account";
              password = "provider-secret";
              callerIdNumber = "441632960961";
              did = "441632960961";       # your international number
              didDestination = "2000";    # ring group answers inbound calls
            };
          };
        }
      ];
    };
  };
}
```

The example host (`hosts/pbx`, also the demo VM) additionally enables a
hardened SSH server from
[nix-ssh-config](https://github.com/LarsArtmann/nix-ssh-config) — keys-only
auth (password AND keyboard-interactive/PAM prompts off), post-quantum
`mlkem768x25519-sha256` key exchange first, AEAD-only ciphers, connection
limits. To do the same in your host, add it as an input and enable
`services.ssh-server`:

```nix
{
  inputs = {
    telephony.url = "github:LarsArtmann/nix-international-telephony";
    nix-ssh-config = {
      url = "github:LarsArtmann/nix-ssh-config";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, telephony, nix-ssh-config }: {
    nixosConfigurations.pbx = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        telephony.nixosModules.telephony
        nix-ssh-config.nixosModules.ssh
        {
          services.ssh-server = {
            enable = true;
            allowUsers = [ "alice" ];
            authorizedKeys = builtins.attrValues nix-ssh-config.sshKeys;
            # Keys-only for real: NixOS defaults KbdInteractiveAuthentication
            # to yes, and with UsePAM those prompts accept Unix passwords.
            extraSettings.KbdInteractiveAuthentication = false;
          };
        }
        # …your services.telephony config as above…
      ];
    };
  };
}
```

See the
[nix-ssh-config README](https://github.com/LarsArtmann/nix-ssh-config#module-reference)
for the full `services.ssh-server.*` option reference (port, banner,
`extraSettings` overrides, …). The integration is VM-tested here
(`checks.telephony-ssh`): effective sshd config, a real key-based login
negotiating the ML-KEM hybrid kex, and the password/keyboard-interactive/root
denial paths.

## Options tour

All options live under `services.telephony`:

- `domain` — SIP domain and HTTPS server name (must resolve to the host)
- `extensions` — SIP users: `password`, `displayName`, `allowInternational`, `vmPassword`, `vmEmail` (voicemail-to-email, needs a mailer), `callerIdNumber` (per-extension outbound CID)
- `ringGroups` — virtual numbers ringing members simultaneously, with voicemail fallback; `timeWindow` (`days`, `startHour`/`endHour`, `afterHoursDestination`) routes evenings/weekends elsewhere
- Dial `*97<extension>` to place a call with per-call recording skipped
- `ivrs` — declarative menus: dial `extension`, hear `greetingSound`, press a key (multi-digit, `#`-terminated) to reach `entries.<key>.destination`; wrong input re-prompts `maxTries` times, then `fallbackDestination` (or hangup)
- `conferences` — mod_conference rooms keyed by name with optional `pin`; dial `extension` to join (pin + `#`; the room no longer expels on the terminator — vanilla's `#`-hangs-up default is stripped)
- `operator.enable` — basic-auth-gated operator window at `/operator/` (live health cards, CDR viewer, SMS inbox, dialplan dry-run simulator) backed by a hardened loopback read-model API
- `webphone.phoneApi.enable` — per-extension HTTPS API for the webphone panels: voicemail (summary, list, in-browser playback via expiring stream tokens, delete), own-accountcode call history
- `fax.enable` / `fax.extension` (default `6000`) — inbound fax receive
  via mod_spandsp `rxfax` (T.38 disabled — the trunk posture); TIFFs land
  under `/var/lib/telephony/recordings/fax`
- `fax.feed.enable` — feed those TIFFs to the webphone Fax tab: each is
  converted with `tiff2pdf` and POSTed to the webphone `/hooks/fax`
  webhook (Bearer secret). `owner` (default = the fax extension) scopes
  the faxes to a webphone extension, `from` records the sender,
  `secretFile` carries the shared hook secret (the same value as
  `services.webphone.settings.gateway.webhook_secret` — webphone hooks
  fail closed without it). A systemd path unit picks new faxes up within
  seconds; a timer (`sweepInterval`, default 5 min) retries anything
  that failed conversion or posting, so nothing is lost to a transient
  webphone outage
- `textagent.*` — supervised SMS agent: per-contact conversation state from
  the bridge's webhook JSONL, Gemini drafts (confidence threshold + English
  gloss) behind a shared-secret review API, `autopilot.mode` with
  `workingStart`/`workingEnd`, `signature`, `vipNumbers`, `optOutKeywords`,
  `briefing.*` and `missedCall.*` follow-ups
- `messaging.*` — the Telnyx bridge (loopback service): inbound SMS/MMS and
  WhatsApp into the webphone, outbound through the Telnyx API;
  `webhookPublicKeyFile` verifies the Ed25519 webhook signature, `did` and
  `whatsapp.dids` pick the From-numbers, `fax.from`/`fax.fromByCountry` pick
  the fax From, `ownerExtension` scopes SMS to a mailbox
- `backups.*` / `alerts.*` — restic repository + password (plain or `*File`)
  with `calendar`/`pruneOpts`/`paths`, and the `OnFailure` alert webhook
  (`url` or `urlFile`)
- `pbx-lens.*` — call/transcript index: poll cadence and source paths
  (`cdrFile`, `webhookLog`, `transcriptsDir`, `recordingsDir`), backup
  staging, retention purge, native passkey/OIDC login
- `directory.mode` — `static` (default) or `xml_curl` for session-derived
  extension credentials via the webphone's `directory.bridge`, with
  `staticFallbackExtensions` for outages
- `trunkProfilePort` — host the gateways on a dedicated outbound sofia
  profile (the carrier-side source-tuple fix)
- `cdr.enable` — CSV call detail records (also feeds pbx-lens and the
  operator window)
- `ringhook.*` — dialplan ring/end facts to the webphone's `/hooks/ring`
- `webphone.push.*` / `webphone.asr.*` / `webphone.crm.*` — settings facades
  that ship dark until a host is given a transport token, a transcription
  provider or a CRM machine token
- `voicemail.*` — `mailerCommand` (voicemail-to-email) and `diskQuota`
- `state.*` — read-only backup inventory (`state.paths`,
  `state.sqliteDatabases`, `messagingMediaDir`) derived from what the stack
  writes
- `monitoring.enable` — timer-driven health check whose failing unit names the sick component (event socket dead, sofia profile down, gateway not REGED); `requireGatewayReg`, `intervalSec` tune it
- `fail2ban.enable` — ban sources of repeated SIP auth failures (source-verified journal filter; digest auth stays the real gate — see the runbook)
- `opsTools.enable` — operator tooling baseline on the host shell (default
  `true`): btop/htop, dig, tcpdump, jq, lsof, sqlite, tmux, vim, openssl,
  plus the flake nix CLI with `nixpkgs` pinned to the system's own
  nixpkgs source so `nix run nixpkgs#<tool>` works for anything else
- `gateways` — ITSP trunks keyed by name for outbound/inbound PSTN; none configured makes PSTN dialling answer 503. Outbound calls fail over across gateways in ascending `priority` (least-cost routing); each gateway routes its own inbound `did` to `didDestination`, and `allowedCidrs` restricts inbound ITSP calls to the provider's addresses (SIP-layer ACL)
- `gateway` — deprecated single-trunk form of `gateways`
- `firewall.restrictExternalTo` — restrict port 5080 to provider CIDRs at the firewall layer (pair with `gateways.<name>.allowedCidrs`)
- `recording.enable` — record calls to `/var/lib/telephony/recordings/*.wav` (default `true`)
- `recording.serve.enable` — serve recordings at `https://<domain>/recordings/`
  behind HTTP basic auth; set `basicAuthUser` (default `admin`) and
  `basicAuthPasswordFile` (runtime file containing the password, required)
- `recording.retentionDays` — daily timer deletes recordings older than
  this many days (`null` keeps them forever)
- `rtp.startPort` / `rtp.endPort` — UDP media port range (default 16384–16584, opened in the firewall)
- `sounds.package` — prompt/music package (`null` disables prompts; voicemail is unusable without them)
- `webphone.enable` / `webphone.package` — the webphone service (v2 Go
  binary) proxied by nginx behind the TLS vhost; the package and the
  service unit (via the repo's own `services.webphone` NixOS module)
  come from the
  [webphone](https://github.com/LarsArtmann/webphone) flake input and can
  be swapped per host
- `turn.enable` / `turn.authSecret` — coturn STUN/TURN with REST-style
  ephemeral credentials: the webphone derives short-lived
  username/password pairs from the secret into every `/config.js`
  response itself (no timer, no service restart; valid 48 h by default)
- `*File` variants (`eventSocketPasswordFile`, `extensions.<n>.passwordFile`,
  `gateways.<name>.passwordFile`, `turn.authSecretFile`) — keep each secret
  out of the store entirely; see [docs/secrets.md](docs/secrets.md)
- `tls.mode` — `self-signed` (per-host runtime cert, browser warning) or `manual`
  (`tls.certificate`/`tls.key`, e.g. from `security.acme`)
- `natAddress` — public IP to advertise when running behind NAT
- `natSipAddress` / `natRtpAddress` — override just the SIP or the SDP
  (media) advertisement when they differ (asymmetric NAT, SIP edge proxy);
  each defaults to `natAddress`
- `openFirewall` — open SIP/RTP/HTTPS/TURN ports (default `true`)
- `extraConfigFiles` — escape hatch for anything this module does not model:
  extra files merged into the generated FreeSWITCH config, keyed by path
  relative to the conf directory (e.g. `"dialplan/extra.xml"`). A key that
  collides with a generated file replaces it — prefer additive keys so the
  generated dialplan/profiles stay in effect.

## TLS notes

The default `self-signed` mode generates a throwaway certificate at boot for
nginx (HTTPS + the `wss://…/sip` proxy). For production, either point at an
existing certificate:

```nix
services.telephony.tls = {
  mode = "manual";
  certificate = "/var/lib/acme/pbx.example.com/fullchain.pem";
  key = "/var/lib/acme/pbx.example.com/key.pem";
};
```

…or let the module wire `security.acme` end to end (this also provisions the
same certificate to FreeSWITCH's SIP-over-TLS listener on 5061, with a path
unit re-provisioning and restarting the profile on renewal):

```nix
services.telephony.tls = {
  mode = "acme";
  acmeEmail = "you@example.com";
};
```

With `openFirewall = true` (the default) the module opens TCP 80 for ACME's
HTTP-01 challenge; also allow it through any hoster-level firewall, or
first-boot issuance fails.

Without `acme`, SIP-over-TLS (port 5061) uses a FreeSWITCH-generated
self-signed certificate; it is only relevant for SIP softphones that
explicitly enable TLS — browsers always ride the nginx-proxied `wss`
transport.

## Security

- **Secrets: plain options land in the world-readable Nix store; every
  one has a `*File` twin that does not.** `eventSocketPassword`, extension
  `password`s, gateway `password`s and `turn.authSecret` are fine for a
  home/lab PBX — for anything exposed, set the `*File` variant instead:
  the generated config then carries a placeholder and the real value is
  spliced in at service start from a runtime file (systemd
  `LoadCredential`), never touching the store. Exactly-one-of plain/file
  is asserted at eval time, and mixed modes coexist. A complete sops-nix
  recipe lives in [docs/secrets.md](docs/secrets.md); either way, change
  every default password in `hosts/pbx`.
- The event socket (`fs_cli`) listens on `127.0.0.1:8021` only.
- The example host's sshd (nix-ssh-config `services.ssh-server`) is
  keys-only — password authentication AND keyboard-interactive (which on
  NixOS + PAM accepts Unix account passwords) are disabled; root login is
  disabled by default. The demo VM relaxes to `allowRootLogin = true`
  (documented demo convenience — the console autologs in as root anyway).
- Inbound ITSP calls on the `external` profile are not digest-authenticated
  (industry normal). Restrict them to the provider's source addresses with
  `gateways.<name>.allowedCidrs` (SIP-layer ACL, rejects before the dialplan) and
  `firewall.restrictExternalTo` (drops at the firewall) — otherwise port
  5080 is reachable by anyone and unknown DIDs are answered with 404.
- TURN uses REST-style ephemeral credentials (`turn.authSecret`, coturn
  `use-auth-secret`): the app-served `config.js` carries username/password
  pairs derived from the shared secret per response, valid for 48 h.
  Anyone who can load the webphone can use the relay within that window —
  rotate `turn.authSecret` to revoke everyone at once.
- **Emergency services (911/112) are not wired**: real emergency calling needs
  a provider package and verified address handling. Do not rely on this PBX
  for emergency calls.
- Recording consent: `recording.enable` records without an announcement —
  check your jurisdiction's consent law. The same applies before enabling
  `recording.serve`: recorded conversations are personal data; the endpoint
  is password-protected, so keep the password file out of the store and put
  real TLS (`tls.mode = "acme"`) in front before exposing it beyond trusted
  networks.

## Development

```console
nix flake check   # evaluates, builds packages, runs the VM suites, lint and doc gates
nix develop       # treefmt (nixfmt + statix + deadnix + prettier) + nil + the
                  # lint binaries: ruff/bandit/mypy/dprint/prettier/vulnix +
                  # vulture and gh, all pinned to this flake's nixpkgs;
                  # installs pre-commit hooks
nix fmt           # treefmt, wired via flake-parts
```

`checks.telephony-eval` is the no-VM fast lane: it force-evaluates every
`tls.mode` variant and greps the generated FreeSWITCH XML for known
regression signatures (dial-string escaping, TLS wiring) in seconds.
`checks.driver-typecheck` builds every VM suite's test driver (running
the test script's Python type check) without booting anything — the
"helper used when not defined" splice class fails there, not 20 minutes
into a VM run.

This repo is BuildFlow-covered (`.buildflow.yml`, default `fast`): run
the cheap gates first (`nix fmt`, `checks.telephony-eval`,
`checks.driver-typecheck`); a full pipeline is explicit —
`buildflow --build-mode full --max-time 60m` (uncapped runs are
killed mid-`nix-build` once VM checks invalidate).

Bump the pinned sip.js tarball in the webphone repo (recomputes the hash
and rebuilds the bundle to verify). From a checkout of
[LarsArtmann/webphone](https://github.com/LarsArtmann/webphone) — any
location on disk, a sibling directory is only a convention:

```console
./package/update.sh   # or: ./package/update.sh 0.22.0 for a specific version
```

Layout:

```
flake.nix                 inputs, nixosModules, nixosConfigurations
flake/{nixos,pkgs,checks,devshell}.nix
                          the perSystem bodies: packages, checks, devShell,
                          treefmt
tests/                    one NixOS VM suite per feature (agent, backup, boot,
                          browser, cdr-visibility, conference, demo-wallclock,
                          dialplan, eval, fail2ban, fax, fax-feed,
                          file-secrets-host, fs-cert-renewal, ivr, lens,
                          messaging, messaging-signature, metal-boot,
                          monitoring, native-oidc-recordings, nat,
                          noreg-gateway{,-split,-splice,-tcp}, operator,
                          passkey, pbx, prod-boot, secrets, ssh, textagent,
                          theme-e2e, time-routing, tls-mode-host, tls-turn,
                          voicemail, webphone{,-dashboard,-dynamic-directory,
                          -empty-secret,-sso-only}), the browser E2E
                          (legacyPackages.telephony-browser) and the stdlib
                          Python specs run by unittest discovery
modules/telephony/        NixOS module (services.telephony.*): options.nix
                          interface over options/ (one file per group),
                          pbx/web/edge wiring, the run-by-path Python services
                          (voice agent, text agent, messaging bridge, ringhook,
                          fs-directory, OIDC session), shared.nix derived
                          values
modules/freeswitch.nix    pure generator: Nix options -> FreeSWITCH XML config
webphone (flake input)    the UI's dedicated repo: github:LarsArtmann/webphone
                          (v2 Go service + its services.webphone NixOS module;
                          default for webphone.package)
packages/                 sounds.nix (prompts + music on hold),
                          telephony-operator, telephony-recordings-view,
                          initrd-audit
scripts/                  operator + gate scripts: scrub-check, ahead-check,
                          markers_check (archive-marker gate), rendering_audit,
                          doc_counts, lock_guard + lock_move_hook (relock
                          attribution), lock-doctor, relock-ladder (gates 2-6),
                          verify-live (deploy §5 probe), heal-pre-commit-hook,
                          export-catalog, telnyx_reconcile
hosts/pbx/                demo host (QEMU-shaped, throwaway secrets)
hosts/pbx-prod/           production host template (file secrets, ACME, CDR)
docs/deploy.md            zero-to-first-call deployment runbook
docs/ops-runbook.md       operator procedures (fs_cli, certs, gateways)
docs/security.md          security hardening guide (surfaces, firewalls, SSH posture)
docs/providers/           SIP trunk / DID / CPaaS evaluations and the trunk decision
```

Operating a deployed host (fs_cli cheat-sheet, certificate rotation,
gateway REG-state debugging, recordings and TURN rotation, emergency
actions, a raw wss probe and a webphone failure playbook): see
[`docs/ops-runbook.md`](docs/ops-runbook.md).

## License

[MIT](LICENSE) for this repository's code. Bundled third-party assets: SIP.js
(MIT — notice shipped as `sip.min.js.LEGAL.txt` next to the browser bundle),
FreeSWITCH sounds (upstream packages: prompts MPL-style, music CC-BY — see
`packages/sounds.nix` sources).
