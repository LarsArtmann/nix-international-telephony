# Production deployment host: everything the demo VM (hosts/pbx) is not —
# disk-based (disko layout in disk.nix), file-based secrets only, ACME TLS,
# CDR.
#
# Deploy it (see docs/deploy.md for the full runbook):
#   nix run github:numtide/nixos-anywhere -- --flake .#pbx-prod --target-host root@<ip>
#
# Placeholders you MUST fill before installing (all marked CHANGEME):
#   1. tls.acmeEmail (domain is pbx.example.com here — DNS must point here)
#   2. secrets: render the files referenced below (docs/deploy.md §3;
#      sops-nix recipe in docs/secrets.md) or point secretsDir at your own
#      runtime directory
#   3. the ITSP gateway block (commented out until you have a provider)
# Disk/bootloader for the Hetzner cx22 target live in disk.nix (disko) and
# boot.loader.grub below; UEFI hosts would want systemd-boot instead.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  # Single knob for where runtime secrets live. sops-nix renders to
  # /run/secrets/<name> at activation (docs/secrets.md); for manual
  # provisioning use a persistent directory instead (docs/deploy.md §3,
  # Option B — this host's choice: survives reboots, root-only perms).
  secretsDir = "/var/lib/telephony-secrets";
in
{
  # Hetzner Cloud disks are virtio-scsi: without these in the initrd the
  # first boot on real Hetzner hardware hangs forever waiting for the root
  # device (VM tests pass via QEMU's IDE fallback, so CI cannot catch it).
  boot.initrd.availableKernelModules = [
    "virtio_pci"
    "virtio_blk"
    "virtio_scsi"
  ];

  networking.hostName = "pbx";
  networking.domain = "example.com";

  # Wall clock for webphone timestamps and ring-group timeWindow hours
  # (both evaluate in the server's local time).
  time.timeZone = "Europe/Berlin";

  # Hetzner Cloud (hel1): DHCP serves IPv4 on ens3; IPv6 is static from
  # the assigned /64 with the standard fe80::1 gateway (the console shows
  # your subnet). The example below uses the documentation range — fill
  # in an address from your own /64 to keep the AAAA record honest.
  networking.interfaces.ens3.ipv6.addresses = [
    {
      address = "2001:db8:1::1";
      prefixLength = 64;
    }
  ];
  networking.defaultGateway6 = {
    address = "fe80::1";
    interface = "ens3";
  };

  # Root filesystem AND grub's boot disk come from disk.nix via disko
  # (ext4 on /dev/sda, GPT + BIOS-boot partition; disko derives
  # boot.loader.grub.devices from the EF02 partition, so no manual entry
  # here — a manual one trips the mirroredBoots duplicate assertion).
  # Hetzner Cloud disks are virtio-scsi (/dev/sda, not /dev/vda).

  services.telephony = {
    enable = true;
    domain = "pbx.example.com"; # A/AAAA record must point here

    # Real certificate via Let's Encrypt; also provisions FreeSWITCH's
    # SIP-over-TLS listener (5061). Requires ports 80/443 reachable from the
    # internet. For a LAN-only host use the default self-signed mode instead.
    tls = {
      mode = "acme";
      acmeEmail = "admin@example.com"; # CHANGEME: your address for expiry notices
    };

    # Set when the host sits behind NAT (public IP to advertise in SIP/SDP).
    # Leave unset on a VPS that owns its public address.
    # natAddress = "203.0.113.10";

    # No plaintext secrets in the store: every credential comes from a
    # runtime file (exactly-one-of is asserted at eval time).
    eventSocketPasswordFile = "${secretsDir}/telephony_event_socket";
    turn.authSecretFile = "${secretsDir}/telephony_turn";

    extensions = {
      "1000" = {
        passwordFile = "${secretsDir}/telephony_ext_1000";
        displayName = "Alice";
      };
      "1001" = {
        passwordFile = "${secretsDir}/telephony_ext_1001";
        displayName = "Bob";
      };
    };

    ringGroups."2000" = {
      members = [
        "1000"
        "1001"
      ];
      timeoutSec = 25;
    };

    # CHANGEME: passwordless webphone logins — SSO (OIDC) and/or passkey
    # read ONE email→extension map (services.telephony.webphone.users).
    # Full operator recipes: docs/ops-runbook.md "Passkey surfaces" and
    # "OIDC SSO surfaces". The oauth2 client secret is a runtime file
    # (single line, read per login; stage 640 root:webphone), the issuer
    # must equal the IdP's ID-token iss verbatim, and the redirect URI
    # defaults to https://<domain>/api/auth/oauth2/callback — register
    # exactly that at the IdP (client id defaults to "webphone").
    # webphone = {
    #   users."alice@example.com".extensions = [ "1000" ];
    #   passkey.enable = true;
    #   oauth2 = {
    #     enable = true;
    #     issuer = "https://auth.example.org";
    #     clientSecretFile = "${secretsDir}/webphone_oauth2_client_secret";
    #     # allowedGroups = [ "pbx-phone" ]; # optional second gate (fail-closed)
    #   };
    # };

    # CHANGEME: ITSP trunk (see docs/providers/ for the evaluation that
    # picked ours). Uncomment and fill with your provider's values;
    # dialling PSTN answers 503 while this stays unset. Real deployments
    # live in a private flake that consumes this module — keep secrets
    # and personal values out of this public template.
    # gateways.itsp = {
    #   proxy = "sip.provider.example";
    #   username = "acme-account";
    #   passwordFile = "${secretsDir}/telephony_gw_itsp";
    #   callerIdNumber = "5550100001";
    #   did = "5550100001";
    #   didDestination = "2000";
    #   # Defense in depth against SIP scanners: only the provider may hit
    #   # the external profile (SIP-layer ACL); pair with
    #   # firewall.restrictExternalTo (below) to also drop anyone else at
    #   # the firewall. List your provider's real source networks.
    #   # allowedCidrs = [ "203.0.113.0/24" ];
    # };

    # Firewall counterpart to gateway.allowedCidrs: restrict port 5080 to
    # the provider's networks at the firewall layer (uncomment with the
    # gateway).
    # firewall.restrictExternalTo = [ "203.0.113.0/24" ];

    # Call detail records (one CSV row per leg) for billing/debugging.
    cdr.enable = true;

    # Off-host backups so voicemail/CDR/recordings/webphone data are
    # never single-copy (restic, daily, Persistent timer; delegates to
    # NixOS' restic module). CHANGEME: render the two secret files
    # (docs/deploy.md §3) —
    #   telephony_backup_repo      e.g. sftp:u123456-sub1@u123456.your-storagebox.de:/backup/pbx
    #   telephony_backup_password  openssl rand -hex 24 (losing it loses the backups)
    backups = {
      enable = true;
      repositoryFile = "${secretsDir}/telephony_backup_repo";
      passwordFile = "${secretsDir}/telephony_backup_password";
      # The real DynamicUser state dir, not the /var/lib/freeswitch symlink
      # (restic archives symlinks as links), plus the module-owned
      # state.paths — recordings, CDR, messaging media and upstream's
      # webphone online-snapshot dir (/var/lib/webphone-backup: sqlite
      # .backup consistency, so no hot-copy tear) — and the host
      # essentials: the secrets dir itself so a restored host can
      # re-authenticate its SIP users, and /etc/ssh so the host keeps
      # its SSH identity (regenerated host keys break every client's
      # known_hosts, painful with the keys-only sshd posture). unique:
      # state.paths' cdr-csv entry sits under /var/lib/private/freeswitch,
      # which is already carried wholesale.
      paths = lib.unique (
        [
          "/var/lib/private/freeswitch"
          "${secretsDir}"
          "/etc/ssh"
        ]
        ++ config.services.telephony.state.paths
      );
      pruneOpts = [
        "--keep-daily 7"
        "--keep-weekly 4"
        "--keep-monthly 6"
      ];
    };

    # Webhook POST when a supervised unit fails (telephony-health,
    # fail2ban, the backup itself). CHANGEME: render the file —
    #   telephony_alert_url        e.g. https://hc-ping.com/<uuid>/fail
    # (healthchecks.io dead-man switch, Slack webhook, ntfy.sh — any
    # endpoint that accepts a POST body works).
    alerts.urlFile = "${secretsDir}/telephony_alert_url";

    # Recordings are personal data: keep consent law in mind (recording.enable
    # defaults to true; disable here if in doubt). Serving them over HTTPS is
    # opt-in and password-file-only by design:
    # recording.serve = {
    #   enable = true;
    #   basicAuthPasswordFile = "${secretsDir}/telephony_recordings";
    # };

    # Webphone voicemail/history panels (authenticated per extension with
    # the extension's SIP credentials).
    webphone.phoneApi.enable = true;

    # The operator window at https://<domain>/operator/ — read-only CDR
    # viewer, live health cards and the offline dialplan simulator.
    # CHANGEME: render the file —
    #   telephony_operator_password  openssl rand -hex 12
    # (shares the /recordings/ basic-auth realm; both surfaces answer to
    # this one credential).
    operator = {
      enable = true;
      apiUser = "admin";
      apiPasswordFile = "${secretsDir}/telephony_operator_password";
      # Inbound SMS for the operator SMS tab: point at the JSONL store an
      # SMS webhook receiver keeps (Telnyx delivers SMS via HTTP API, not
      # the SIP trunk). The PBX never writes to this file.
      # smsMessageStore = "/var/lib/telnyx-webhooks/inbound.jsonl";
    };

    # Inbound fax: answers the fax extension with mod_spandsp's rxfax and
    # writes TIFFs next to the recordings. OFF by default (2026-10-30,
    # owner decision: this deployment cannot fax — one voice DID, no
    # outbound provider — and the example host must not demonstrate a
    # config the real host cannot honor; `fax.enable = true` with no
    # `faxDid` is now an eval error, exactly this shape). A REAL
    # enablement looks like:
    #   fax.enable = true;
    #   gateways.<name>.faxDid = "+<dedicated fax DID>";  # ≠ voice DID
    #   fax.feed.enable = true;  # + feed.secretFile + feed.from
    fax.enable = false;
    # fax.extension = "6000";

    # CHANGEME: Telnyx messaging (SMS/MMS) — the messaging bridge is the
    # webhook receiver + webphone Messages bridge + outbound gateway
    # (Telnyx delivers SMS via HTTP API, not the SIP trunk). Uncomment
    # with the gateway above; the DID defaults to the sole gateway's did.
    # Three secret files must exist (same value convention as webphone's
    # gateway webhook secret):
    #   webphone_gateway_secret   shared with WEBPHONE_GATEWAY__WEBHOOK_SECRET
    #   telnyx_api_key            Telnyx V2 API key (PLACEHOLDER* fails closed)
    #   telephony_webhook_token   bearer token for the /recent log reader
    # The webphone's outbound gateway auto-wires from gatewaySecretFile;
    # point
    # operator.smsMessageStore at /var/lib/telnyx-webhooks/inbound.jsonl
    # for the operator SMS tab.
    # messaging = {
    #   enable = true;
    #   gatewaySecretFile = "${secretsDir}/webphone_gateway_secret";
    #   telnyxApiKeyFile = "${secretsDir}/telnyx_api_key";
    #   webhookTokenFile = "${secretsDir}/telephony_webhook_token";
    #   # CHANGEME: WhatsApp lane — ONLY after the number completed the
    #   # portal's embedded signup (Meta Business Manager → WABA) and is
    #   # verified by VOICE OTP (SMS-to-VoIP is Meta "Not Recommended";
    #   # docs/deploy.md §2 step 6). whatsapp.dids is never defaulted and
    #   # enabling it without messaging.enable warns at eval time.
    #   # whatsapp = {
    #   #   enable = true;
    #   #   dids = [ "+15551234567" ];
    #   # };
    # };
  };

  # networking: DHCP on all interfaces by default; set a static address or
  # networkd links for a server whose IP must not move (the domain's DNS
  # record and the ITSP's access lists point at it).

  # Outbound SMS/MMS from the webphone: NO manual seam anymore —
  # uncommenting messaging above auto-wires webphone's webhook gateway
  # (mode, loopback URL and the shared secret file all derive from
  # messaging.gatewaySecretFile; both sides read the same file).
  #
  # Defense in depth on a small VPS (upstream webphone option): a Go
  # leak cannot OOM the host — the kernel kills the unit first and
  # systemd restarts it.
  services.webphone.memoryMax = "512M";

  # Browser-postmortem diagnostics (upstream webphone option): uncomment
  # during a WebRTC/regression window — every request then records into
  # an in-memory trace window and GET /internal/flightrecorder on the
  # loopback app port writes the full window to
  # /var/lib/webphone/traces/<snapshot>.trace.gz (recipe:
  # docs/ops-runbook.md "Flight recorder"). Rate-limited and
  # dir-bounded upstream; leave off in steady state.
  # services.webphone.debug.flightrecorder.enable = true;

  # Restore path: the backup runs as a systemd service, but inspecting or
  # restoring a snapshot needs the restic CLI on an admin shell.
  environment.systemPackages = [ pkgs.restic ];

  system.stateVersion = "26.05"; # set to the release you first install on
}
