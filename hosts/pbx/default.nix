# Example deployment: a small two-extension PBX with one ring group.
# DEMO HOST — QEMU-shaped (tmpfs root, autologin, demo secrets in the store).
# Run an ephemeral demo VM:
#   nix run .#vm
# For a real server use the production template instead (docs/deploy.md):
#   nixos-rebuild switch --flake .#pbx-prod --target-host root@pbx.example.com

{
  pkgs,
  config,
  modulesPath,
  ...
}:

{
  imports = [
    # Makes `config.system.build.vm` available for local testing.
    (modulesPath + "/virtualisation/qemu-vm.nix")
  ];

  # Demo-only settings; replace for real deployments.
  networking.hostName = "pbx";
  networking.domain = "example.com";

  # Wall clock for webphone timestamps and ring-group timeWindow hours
  # (both evaluate in the server's local time).
  time.timeZone = "Europe/Berlin";

  fileSystems."/" = {
    device = "tmpfs";
    fsType = "tmpfs"; # demo VM: ephemeral root, config baked in from the store
  };

  services.telephony = {
    enable = true;
    domain = "pbx.example.com";

    # CHANGE ALL SECRETS BEFORE EXPOSING PORTS.
    eventSocketPassword = "demo-es-9f1e2c";
    # File form: passkey mode + the upstream inline-secret guard refuse
    # any secret-shaped settings key with an inline value (it would
    # render into the world-readable config JSON). The demo rides the
    # same store-plaintext class as the other demo secrets below.
    turn.authSecretFile = "/etc/telephony/turn-secret";

    extensions = {
      "1000" = {
        password = "demo-1000-a1b2c3";
        displayName = "Alice";
      };
      "1001" = {
        password = "demo-1001-d4e5f6";
        displayName = "Bob";
      };
    };

    ringGroups."2000" = {
      members = [
        "1000"
        "1001"
      ];
      timeoutSec = 25;
      # Exercise the wall-clock lane the example host documents above:
      # the after-hours transfer evaluates in Europe/Berlin (the demo
      # smoke at legacyPackages.telephony-demo-wallclock pins an RTC
      # outside the window and hears the echo test answer).
      timeWindow = {
        startHour = 8;
        endHour = 20;
        afterHoursDestination = "9196"; # echo test: audible proof
      };
    };

    # Example ITSP trunk (fictional values, dialling PSTN answers 503 while null):
    # gateway = {
    #   proxy = "sip.provider.example";
    #   username = "acme-account";
    #   password = "provider-secret";
    #   callerIdNumber = "441632960961";
    #   did = "441632960961";
    #   didDestination = "2000";
    # };

    # Webphone panels (voicemail, server-backed history) at
    # https://localhost:8443/. The operator surfaces (health cards,
    # dialplan simulator, recordings browser) are the pbx-lens's: on the
    # demo VM they answer on its loopback listener, 127.0.0.1:8300.
    webphone.phoneApi.enable = true;
    webphone.contacts = [
      {
        name = "Ring group";
        number = "2000";
      }
      {
        name = "Echo test";
        number = "9196";
      }
    ];
    # Passkey login for Alice (demo-grade: store-plaintext file, same
    # doctrine as every demo secret). Enrollment recipe (CLI-minted
    # one-time link) lives in docs/ops-runbook.md "Passkey surfaces";
    # the extension login stays available as the lifeline.
    webphone.passkey.enable = true;
    webphone.passkey.users."alice@example.com" = {
      extensions = [ "1000" ];
      displayName = "Alice";
    };
    webphone.passkey.extensionPasswordFiles."1000" = "/etc/telephony/passkey-ext-1000";

    # pbx-lens: the call-history index UI on loopback (demo runs it
    # without the native login; auth.enable + auth.publicOrigin bring up
    # the passkey/OIDC lanes when a TLS vhost fronts it — htpasswd is
    # gone upstream since 2026-11-11). Its health cards dial the event
    # socket and its simulator reads the generated dialplan; nightly
    # backup staging + a 90-day retention window exercise the module's
    # timers end to end.
    pbx-lens.enable = true;
    pbx-lens.health.enable = true;
    pbx-lens.retention.maxAge = "2160h";
    # The observability pair: the /metrics scrape target lands in the
    # shared scrapeJobs list, and the freshness check pages (OnFailure
    # alert lane) when the poller stops passing.
    pbx-lens.monitoring.scrape.enable = true;
    pbx-lens.monitoring.freshness.enable = true;

    # Webphone observability (2026-11-14 audit finding 6): the /metrics
    # scrape target + the island latency beacon histograms.
    webphone.monitoring.scrape.enable = true;
    webphone.metrics.islandBeacon = true;
  };

  # Flight recorder (upstream debug option, on in the demo so the fetch
  # recipe stays exercised): every request records into an in-memory
  # trace window; GET /internal/flightrecorder on the loopback app port
  # dumps it to /var/lib/webphone/traces/<snapshot>.trace.gz (recipe:
  # docs/ops-runbook.md "Flight recorder"). Rate-limited and
  # dir-bounded upstream.
  services.webphone.debug.flightrecorder.enable = true;

  # Alice's SIP password as the file passkey login sources (demo-grade:
  # store-plaintext, mode 0600 for the webphone service user).
  environment.etc."telephony/passkey-ext-1000" = {
    text = "demo-1000-a1b2c3\n";
    user = "webphone";
    mode = "0600";
  };

  # TURN REST secret in the file form (see the turn.authSecretFile
  # note above): the boot renderer carries it as WEBPHONE_TURN_REST__SECRET
  # and coturn splices it natively — both consumers run as root preStarts.
  environment.etc."telephony/turn-secret" = {
    text = "demo-turn-secret-7b3a4d-change-me\n";
  };

  # Demo convenience: no need to log in at the VM console.
  services.getty.autologinUser = "root";
  users.users.root.initialPassword = "root";

  # Headless: console goes to stdio, so `nix run .#vm` also works from
  # ssh/tmux sessions; interaction is via the forwarded ports below.
  virtualisation.graphics = false;

  # Reach the webphone from the host browser: https://localhost:8443/.
  # (127.0.0.1 + high port: binds unprivileged and never clashes with
  # services already listening on 443 of a LAN address.)
  # Ops shell over hardened SSH (key-only): ssh -p 2222 root@localhost.
  virtualisation.forwardPorts = [
    {
      from = "host";
      host.address = "127.0.0.1";
      host.port = 8443;
      guest.port = 443;
    }
    {
      from = "host";
      host.address = "127.0.0.1";
      host.port = 2222;
      guest.port = 22;
    }
  ];

  # Printed by every root login shell (the autologin getty shows it).
  environment.etc."profile.d/telephony-demo-banner.sh".text = ''
    cat <<'BANNER'

      Telephony demo VM
      Webphone      https://localhost:8443/
                    (self-signed certificate — accept the browser warning)
      Extensions    1000 Alice / demo-1000-a1b2c3
                    1001 Bob   / demo-1001-d4e5f6
                    2000 ring group (Alice + Bob)
      Echo test     dial 9196 from the webphone
      Recordings    https://localhost:8443/recordings/ (serving disabled by default)
      Operator      https://localhost:8443/operator/ (admin / demo-operator-change-me)
      SSH           ssh -p 2222 root@localhost (hardened, key-only, tracked keys)
      fs_cli        fs_cli -p ${config.services.telephony.eventSocketPassword}
      Ops tools     btop, dig, tcpdump, jq, openssl, … (nix run nixpkgs#<tool>
                    works offline too — the nixpkgs registry is pinned)

      CHANGE ALL SECRETS BEFORE EXPOSING PORTS.

    BANNER
  '';

  system.stateVersion = "26.05";
}
