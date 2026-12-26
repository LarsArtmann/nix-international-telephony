# Web wiring: the nginx vhost (TLS modes, SIP WebSocket proxy, dashboard,
# messaging bridge) fronting the webphone service — the v2 Go binary from the
# webphone input's services.webphone module. TURN REST credentials are
# derived PER RESPONSE by the app itself (/config.js) from the shared
# secret injected via the runtime-rendered environment file — the old
# daily-renewed config.js shadow (and its timer) is gone.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.telephony;
  shared = import ./shared.nix { inherit config lib; };
  inherit (shared)
    oneshotHardening
    nginxScannerLog
    turnPlainPort
    webphoneOAuth2
    webphonePasskey
    webphoneIdentityOn
    webphoneRelyingParty
    allGateways
    webphoneUpstream
    wssUpstream
    ;

  # The fail2ban nginx scanner jail (security.nix) tails the vhost's
  # access log, so web.nix pins it to a deterministic path when active.
  nginxScannerActive = cfg.fail2ban.enable && cfg.fail2ban.nginxScanner.enable && cfg.webphone.enable;

  tlsDir = "/var/lib/telephony/tls";

  # Only used by the self-signed and manual modes; acme delegates to
  # the nginx vhost's enableACME (challenge location, group, reloads).
  tlsCert = if cfg.tls.mode == "manual" then cfg.tls.certificate else "${tlsDir}/cert.pem";
  tlsKey = if cfg.tls.mode == "manual" then cfg.tls.key else "${tlsDir}/key.pem";

  turnServer = "${cfg.domain}:${toString turnPlainPort}";

  # The go-health dashboard location body (mounted at BOTH "= /health" and
  # "/health/" — the exact match is required because the prefix pattern
  # does not cover the bare path). Unbuffered like /events: the cards ride
  # an SSE stream and a buffering proxy would freeze every live update.
  # Fencing: loopback-only — an unauthenticated health surface names the
  # internal checks and the deployment version to any scanner. (The old
  # forwardAuth-gate fencing died with the gates, 2026-10-29.)
  dashboardLocation = {
    recommendedProxySettings = true;
    proxyPass = webphoneUpstream;
    extraConfig = ''
      proxy_http_version 1.1;
      proxy_buffering off;
      proxy_read_timeout 3600s;
    ''
    + ''
      allow 127.0.0.1;
      allow ::1;
      deny all;
    '';
  };

  # The messaging bridge's loopback port (messaging locations below).
  messagingPort = toString cfg.messaging.port;

  # settings.identities: extension -> presented PSTN number, derived
  # from the stack's own routing data — each gateway's didDestination.
  # The webphone's number-first lines (2026-12-03) REFUSE THE BOOT on
  # one number presented by two extensions (rejection
  # domain.identities.duplicate_did: a login typed as a number must say
  # which line it binds), so one DID is declared on ONE line:
  #   - didDestination an extension: that extension; two DIDs routing
  #     to one extension resolve deterministically, the lexically last
  #     gateway name wins (gateways fold in name order);
  #   - didDestination a ring group: the number is dealt to the FIRST
  #     member that presents no number yet (declared member order), so
  #     every member gets one number while the group's numbers last; a
  #     number every member already has one for is declared on nobody,
  #     and a surplus member presents the bare extension. The group
  #     still rings every member: only the own-number display is
  #     declared here.
  # A number another line already presents (two gateways carrying one
  # DID to two destinations) stays with its first owner and is skipped,
  # so the map satisfies the webphone's rule by construction.
  # The app validates keys as normalized extensions (our option keys
  # are exactly the SIP logins) and rejects DIDs without dialable
  # characters; digitString gateways satisfy both by construction.
  webphoneIdentities =
    let
      # declare <numbers> <ext> <did>: presents did on ext unless
      # another line already presents it (the number keeps its first
      # owner).
      declare =
        numbers: ext: did:
        if lib.any (other: other != ext && numbers.${other} == did) (builtins.attrNames numbers) then
          numbers
        else
          numbers // { ${ext} = did; };
    in
    lib.foldl' (
      numbers: gw:
      let
        members = cfg.ringGroups.${gw.didDestination}.members or null;
        free = lib.findFirst (ext: !(numbers ? ${ext})) null members;
      in
      if members == null then
        declare numbers gw.didDestination gw.did
      else if free == null then
        numbers
      else
        declare numbers free gw.did
    ) { } (builtins.attrValues allGateways);

  # The policy value (edge-agnostic): the route table carries this so
  # an external edge renders the identical CSP the nginx add_header
  # ships. ONE literal: the add_header line below interpolates it.

  # The app-facing crm settings value, built in ONE place so the two
  # facts (url, private-CA trust) merge INSIDE the value: the settings
  # attrset's merges are shallow (//), and two top-level `crm.*` blocks
  # would drop one of them. ca_file (issue #9) is a plain host path — a
  # CA certificate is public material, so unlike the token it does not
  # ride the env file; the app validates the file's content at boot.
  crmSettings = {
    url = cfg.webphone.crm.url;
  }
  // lib.optionalAttrs (cfg.webphone.crm.caFile != null) {
    ca_file = cfg.webphone.crm.caFile;
  };

  # Runtime-rendered webphone SECRETS environment (loaded by the webphone
  # module via services.webphone.environmentFiles): file-sourced secrets
  # must not land in the world-readable store config. The TURN REST
  # secret and the CRM token ride here; both are stable values, so the
  # file renders once at boot — no timer, no rotation (the app derives
  # short-lived TURN credentials per /config.js response itself).
  webphoneEnvFile = "/var/lib/telephony/webphone-env";

  # The ONE predicate of the native phone API: the settings block and
  # the unit grants below hang on it, and pbx.nix renders the password
  # file (telephony-esl-auth) for exactly the same predicate, so none
  # of the three can exist without the others (a block without its
  # password file fails the boot; a grant without the block would be
  # dead surface).
  webphonePhoneApi = cfg.webphone.enable && cfg.webphone.phoneApi.enable;

  # The env file carries content only when at least one file-sourced
  # secret exists — an empty EnvironmentFile is pointless (and would
  # fail the render's umask dance for nothing).
  # Every file-sourced secret as ONE row: the same table decides
  # whether the env file is rendered and what it contains, so a secret
  # added here can never be missing from the render (or the reverse).
  webphoneEnvRows = lib.filter (row: row.condition && row.file != null) [
    {
      condition = cfg.turn.enable;
      variable = "WEBPHONE_TURN_REST__SECRET";
      file = cfg.turn.authSecretFile;
    }
    {
      condition = cfg.webphone.crm.enable;
      variable = "WEBPHONE_CRM__TOKEN";
      file = cfg.webphone.crm.tokenFile;
    }
    {
      condition = true;
      variable = "WEBPHONE_PUSH__NTFY__TOKEN";
      file = cfg.webphone.push.ntfy.tokenFile;
    }
    {
      condition = true;
      variable = "WEBPHONE_ASR__TOKEN";
      file = cfg.webphone.asr.tokenFile;
    }
  ];
  webphoneEnvNeeded = webphoneEnvRows != [ ];

  renderWebphoneEnv = pkgs.writeShellScript "telephony-webphone-env" ''
    set -eu
    ${pkgs.coreutils}/bin/mkdir -p /var/lib/telephony
    umask 077
    : > ${webphoneEnvFile}.tmp
    ${lib.concatMapStrings (row: ''
      printf '${row.variable}=%s\n' \
        "$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg row.file})" \
        >> ${webphoneEnvFile}.tmp
    '') webphoneEnvRows}
    ${pkgs.coreutils}/bin/mv ${webphoneEnvFile}.tmp ${webphoneEnvFile}
  '';
in
{
  config = lib.mkIf cfg.enable {
    security.acme = lib.mkIf (cfg.tls.mode == "acme") {
      acceptTerms = true;
      defaults.email = cfg.tls.acmeEmail;
    };

    systemd.services = {
      # nixpkgs' acme-order-renew-<cert> unit ships RestartSec=15min (chosen
      # against Let's Encrypt's 5-failed-validations-per-hour limit) but no
      # Restart=, so the RestartSec is dead config: a failed order — e.g. a
      # transient network blip in the first minute after first boot — is
      # never retried, and the vhost serves the minica self-signed
      # placeholder until the daily renewal timer happens to fire
      # (RandomizedDelaySec up to a full day later). Retry failed orders on
      # the cadence nixpkgs chose.
      "acme-order-renew-${cfg.domain}" = lib.mkIf (cfg.tls.mode == "acme") {
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig.Restart = "on-failure";
      };

      # restic carries the webphone snapshot dir (state.paths): pull a
      # fresh online snapshot in ahead of every restic run so the
      # archived webphone.db is consistent and never a day stale. Wants
      # (not Requires): a failed snapshot degrades to carrying the
      # previous one instead of skipping the whole backup.
      restic-backups-telephony = lib.mkIf (cfg.webphone.enable && cfg.backups.enable) {
        wants = [ "webphone-backup.service" ];
        after = [ "webphone-backup.service" ];
      };

      telephony-tls = lib.mkIf (cfg.tls.mode == "self-signed") {
        description = "Self-signed TLS certificate for the telephony web endpoints";
        wantedBy = [ "multi-user.target" ];
        after = [ "users-groups.service" ];
        before = [
          "nginx.service"
          "freeswitch.service"
        ];
        serviceConfig = oneshotHardening // {
          Type = "oneshot";
          ReadWritePaths = [ "/var/lib/telephony" ];
          ExecStart = pkgs.writeShellScript "telephony-tls" ''
            set -eu
            ${pkgs.coreutils}/bin/mkdir -p ${tlsDir}
            if [ ! -s ${tlsDir}/cert.pem ]; then
              ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
                -keyout ${tlsDir}/key.pem -out ${tlsDir}/cert.pem \
                -subj "/CN=${cfg.domain}" \
                -addext "subjectAltName=DNS:${cfg.domain}"
            fi
            # nginx runs unprivileged and reads both files; keep the key
            # group-readable only when the nginx group exists.
            ${pkgs.coreutils}/bin/chmod 755 ${tlsDir}
            ${pkgs.coreutils}/bin/chmod 644 ${tlsDir}/cert.pem
            if ${pkgs.coreutils}/bin/chown root:nginx ${tlsDir}/key.pem 2>/dev/null; then
              ${pkgs.coreutils}/bin/chmod 640 ${tlsDir}/key.pem
            else
              ${pkgs.coreutils}/bin/chmod 600 ${tlsDir}/key.pem
            fi
          '';
        };
      };
    };

    # The webphone v2 service. The unit, user, hardening and the JSON
    # config rendering come from the webphone input's services.webphone
    # module (imported by this flake's nixosModules.telephony) so the
    # binary and its deployment shape stay in sync upstream.
    #
    # ICE/TURN rides settings.ice_servers (URL-only entries) plus
    # turn_rest.secret: the app derives short-lived coturn REST
    # credentials into every /config.js response itself, so no timer, no
    # shadowed nginx location and no service restart is involved (the
    # old daily-renewed config.js file and its timer are gone).
    #
    # Outbound SMS/MMS/fax gateway: defaults to loopback; point
    # services.webphone.settings.gateway at a webhook provider (secret via
    # services.webphone.environmentFile) for real delivery.
    services.webphone = lib.mkIf cfg.webphone.enable {
      enable = true;
      package = cfg.webphone.package;
      # Default-on online snapshots (sqlite .backup + blob rsync into
      # /var/lib/webphone-backup, upstream's drill-verified restore
      # path): state.paths carries that dir into backups, so restic
      # archives a CONSISTENT webphone.db instead of tearing a hot
      # copy. mkDefault leaves operators with their own snapshot story
      # a way to turn the timer off.
      backup.enable = lib.mkDefault true;
      # Vhost split-brain guard: the upstream module ships its own
      # optional Caddy vhost generator (services.webphone.caddy.*; the
      # old nginx generator was removed in webphone v2.8.0). The
      # stack owns the vhost below (TLS, /sip WSS proxy, /phone-api
      # session auth); a second generated vhost would collide with or
      # shadow it. Forced off here, and an assertion in default.nix
      # turns any harder override into a legible eval error.
      caddy.enable = lib.mkForce false;
      # The vhost below terminates TLS, so the browser's Origin is
      # https://<domain> while the webphone listener sees plain HTTP
      # from the local nginx. Without these the CSRF middleware reads
      # the truthful Origin as a forged same-origin attestation and
      # 403s every POST (logins included). Declared through upstream's
      # TYPED csrf fronts (mkForce inside the module, the documented
      # API for a non-Caddy TLS proxy) rather than raw settings.csrf.*
      # — identical rendered keys, but option-documented and precedence-
      # enforced against accidental raw writes.
      csrf = {
        trustedProxies = [ "127.0.0.1" ];
        trustedOrigins = [ "https://${cfg.domain}" ];
      };
      settings = {
        addr = lib.mkDefault "127.0.0.1:8080";
        # Wall-clock ownership: webphone renders every timestamp and log
        # line in this IANA zone (a typo fails boot; empty would silently
        # fall back to the process zone). Tracks the host zone by default
        # so operator wall clocks and the ring-group timeWindow stay in
        # the same frame; an explicit settings.timezone still wins.
        timezone = lib.mkDefault (if config.time.timeZone != null then config.time.timeZone else "UTC");
        sip_domain = cfg.domain;
        contacts = map (contact: {
          inherit (contact)
            name
            number
            ;
        }) cfg.webphone.contacts;
        # Fax capability declaration (webphone's fax.receive / fax.send).
        # The STACK knows which fax lanes exist, so the app can stop
        # offering affordances it cannot honour instead of letting the
        # user discover the gap as a failed send:
        #   receive — the fax FEED is the only path into the app's Fax
        #     tab (rxfax writes TIFFs, the feed converts + POSTs them to
        #     /hooks/fax). No feed = the list can only hold what this
        #     server sent, and the tab says so.
        #   send — the messaging bridge's fax lane (messaging.fax.enable)
        #     posts the PDF through to the Telnyx Programmable Fax API
        #     and forwards the delivered/failed webhooks as verdicts.
        #     mkDefault, so a deployment with a different provider path
        #     flips it in its own host.
        fax = {
          receive = lib.mkDefault cfg.fax.feed.enable;
          send = lib.mkDefault cfg.messaging.fax.enable;
        };
      }
      // lib.optionalAttrs cfg.webphone.phoneApi.enable {
        # The native phone API: the app reads FreeSWITCH DIRECTLY (the
        # event socket, the voicemail database, the CDR CSV) through the
        # stack's read-only mirror of its state, the same ro bind +
        # telephony-fs group path the lens reads. The block is
        # all-or-nothing in the binary: with any key set the boot demands
        # esl_password_file, domain, voicemail_db and cdr_file. domain is
        # the directory domain every mailbox and history lookup keys on
        # (the value sip_domain above carries). fs_root is the tree THIS
        # process reads FreeSWITCH's files from: the voicemail DB stores
        # recording paths under FreeSWITCH's own /var/lib/freeswitch
        # prefix, which the app swaps for fs_root. phone_api_url (the
        # proxy hop to the retired Python operator API) fails the
        # binary's boot. Keep this ONE attrs value: a second top-level
        # phone_api.* block in the chain below would REPLACE it, not
        # merge.
        phone_api = {
          esl_password_file = shared.eslPasswordFile;
          inherit (cfg) domain;
          voicemail_db = "/var/lib/telephony/freeswitch-ro/db/voicemail_default.db";
          cdr_file = "/var/lib/telephony/freeswitch-ro/cdr-csv/Master.csv";
          fs_root = "/var/lib/telephony/freeswitch-ro";
        };
      }
      // lib.optionalAttrs cfg.webphone.dashboard.enable {
        # The go-health dashboard mount: the app owns the page and its SSE
        # stream, the vhost below fences and unbuffers it.
        dashboard = {
          enable = true;
          title = cfg.webphone.dashboard.title;
        };
      }
      # URL-only entries: with turn_rest.secret set the app derives
      # short-lived username/credential pairs into every /config.js
      # response (coturn REST API), so no static TURN credential exists
      # in config, browser or cache.
      // lib.optionalAttrs cfg.turn.enable {
        ice_servers = [
          { urls = [ "stun:${turnServer}" ]; }
          { urls = [ "turn:${turnServer}" ]; }
        ];
      }
      # Inline-secret deployments share coturn's store-exposure class
      # (its static-auth-secret already sits in the store);
      # authSecretFile deployments ride WEBPHONE_TURN_REST__SECRET via
      # environmentFiles instead.
      // lib.optionalAttrs (cfg.turn.enable && cfg.turn.authSecretFile == null) {
        turn_rest.secret = cfg.turn.authSecret;
      }
      # CRM name enrichment + call logging: read-only display enrichment,
      # a dead CRM never breaks a page. The bearer token rides the
      # runtime env file (WEBPHONE_CRM__TOKEN), never the store.
      # Private-CA trust rides the SAME crm value (crmSettings): the
      # settings merges are SHALLOW (//), so a second top-level
      # `crm.ca_file = ...` attrs block would silently REPLACE the whole
      # crm value and drop the url — the exact trap the auth merge
      # comment below documents.
      // lib.optionalAttrs cfg.webphone.crm.enable {
        crm = crmSettings;
      }
      # Push transports (webphone audit f12, 2026-11-14): settings carry
      # the non-secret halves (the ntfy server URL, the FCM credentials
      # PATH); the ntfy TOKEN rides the boot-rendered env file
      # (WEBPHONE_PUSH__NTFY__TOKEN). Built as ONE value for the same
      # shallow-merge reason as crmSettings above.
      //
        lib.optionalAttrs
          (cfg.webphone.push.ntfy.url != null || cfg.webphone.push.fcm.credentialsFile != null)
          {
            # The merge happens INSIDE push (ntfy/fcm are disjoint keys): a
            # `push.fcm` block after a `push.ntfy` one would shallow-replace
            # the whole push value — the auth-merge trap, one level down.
            push =
              { }
              // lib.optionalAttrs (cfg.webphone.push.ntfy.url != null) {
                ntfy.url = cfg.webphone.push.ntfy.url;
              }
              // lib.optionalAttrs (cfg.webphone.push.fcm.credentialsFile != null) {
                fcm.credentials_file = cfg.webphone.push.fcm.credentialsFile;
              };
          }
      # Island latency beacon (metrics.island_beacon): off is
      # byte-identical upstream; on folds the island's fire-and-forget
      # beacons into the /metrics histograms.
      // lib.optionalAttrs cfg.webphone.metrics.islandBeacon {
        metrics.island_beacon = true;
      }
      # ASR (live transcription, default OFF - the G1 owner decision
      # "whispercpp local vs none" gates enabling): URL enables the
      # openai/whispercpp wires, project enables google (upstream's
      # asymmetric rule, verified at b09f70c5); the token rides the env
      # file. Built as ONE value - the shallow-merge trap again.
      // lib.optionalAttrs (cfg.webphone.asr.url != null || cfg.webphone.asr.project != null) {
        asr =
          { }
          // lib.optionalAttrs (cfg.webphone.asr.provider != "openai") {
            provider = cfg.webphone.asr.provider;
          }
          // lib.optionalAttrs (cfg.webphone.asr.url != null) {
            url = cfg.webphone.asr.url;
          }
          // lib.optionalAttrs (cfg.webphone.asr.model != null) {
            model = cfg.webphone.asr.model;
          }
          // lib.optionalAttrs (cfg.webphone.asr.project != null) {
            project = cfg.webphone.asr.project;
          }
          // lib.optionalAttrs (cfg.webphone.asr.location != null) {
            location = cfg.webphone.asr.location;
          }
          // lib.optionalAttrs (cfg.webphone.asr.language != null) {
            language = cfg.webphone.asr.language;
          };
      }
      // lib.optionalAttrs (cfg.webphone.lens.url != "") {
        lens.url = cfg.webphone.lens.url;
      }
      # ONE auth attrset for both passwordless modes: the mode branches
      # merge INSIDE `auth`. A top-level `auth.passkey = ...` branch
      # followed by an `auth.oauth2 = ...` branch let the later branch
      # REPLACE the whole `auth` value (`//` is shallow), silently
      # dropping auth.passkey whenever SSO is on — burned 2026-10-25: the
      # SSO-train webphone rejects its config at boot ("rp_id is required
      # when the passkey mode is configured") because the shared identity
      # map (auth.users) triggers passkey mode while rp_id was clobbered.
      # The SAME refusal bit the SSO-only shape until 2026-11-21 (found
      # by the telephony-webphone-sso-only suite): with passkey off this
      # block did not render at all, yet the shared map still switches
      # passkey mode on. The relying party therefore renders whenever
      # the identity layer is on.
      // {
        auth =
          { }
          // lib.optionalAttrs webphoneIdentityOn {
            # Passkey (WebAuthn) login: the resolved shape from shared.nix —
            # rp_id/origins default to the vhost domain, password files
            # default to the extensions' own passwordFile options. The
            # identity layer (usermgmt.db) lives in the app's data dir and
            # joins /healthz + backups through the identity-on branches in
            # default.nix. An SSO-only deployment renders the relying
            # party alone here (its users + password files ride the shared
            # auth.* keys the oauth2 branch writes).
            passkey = {
              rp_id = webphoneRelyingParty.rpId;
              rp_origins = webphoneRelyingParty.rpOrigins;
            }
            // lib.optionalAttrs (webphonePasskey != null) {
              inherit (webphonePasskey) users;
              extension_password_files = webphonePasskey.extensionPasswordFiles;
            }
            // lib.optionalAttrs (webphonePasskey != null && cfg.webphone.passkey.rpDisplayName != null) {
              rp_display_name = cfg.webphone.passkey.rpDisplayName;
            };
          }
          // lib.optionalAttrs (webphoneOAuth2 != null) {
            # OIDC/SSO login (Pocket ID): issuer + confidential client id +
            # the runtime secret file. Discovery is lazy inside the app, so a
            # dead IdP costs a login, never the boot. The identity mapping is
            # the SHARED one (auth.users), written next to the passkey block
            # above so both modes read one source.
            oauth2 = {
              inherit (webphoneOAuth2) issuer scopes;
              client_id = webphoneOAuth2.clientId;
              client_secret_file = webphoneOAuth2.clientSecretFile;
              redirect_url = webphoneOAuth2.redirectUrl;
              # The in-app group allowlist (fail-closed when non-empty;
              # empty = the app skips the check entirely).
              allowed_groups = webphoneOAuth2.allowedGroups;
            };
            inherit (webphoneOAuth2) users;
            extension_password_files = webphoneOAuth2.extensionPasswordFiles;
          };
      }
      # Own-number display: extension -> the DID that routes to it
      # (gateway didDestinations; a ring group's number on its first
      # member, see webphoneIdentities). Absent when no gateway is
      # configured — the app then simply shows no
      # presented number.
      // lib.optionalAttrs (webphoneIdentities != { }) {
        identities = webphoneIdentities;
      };

      # File-sourced secrets (TURN REST, CRM, ntfy and ASR tokens),
      # rendered by the telephony-webphone-env oneshot below.
      environmentFiles = lib.mkIf webphoneEnvNeeded [ webphoneEnvFile ];
    };

    # /metrics scrape target (the lens pattern): the app's loopback
    # listener speaks Prometheus text format; the pass-through list keeps
    # the scraper host-owned. The address follows the resolved
    # settings.addr (default loopback 8080).
    services.telephony.monitoring.scrapeJobs =
      lib.mkIf (cfg.webphone.enable && cfg.webphone.monitoring.scrape.enable)
        [
          {
            job_name = "webphone";
            targets = [ shared.webphoneAddress ];
            metrics_path = "/metrics";
          }
        ];

    # The PBX-domain edge. "nginx" mode renders the full vhost below;
    # "external" renders NOTHING here and the host builds its edge from
    # the route table — both modes emit the table (single source of
    # routing truth; the vhost locations and the entries are kept in
    # deliberate lockstep by the route-table eval twin).
    services.telephony.web.routes = lib.mkMerge [
      (lib.mkIf cfg.webphone.enable (
        {
          "/".upstream = webphoneUpstream;
          "/events" = {
            upstream = webphoneUpstream;
            sse = true;
          };
          "= /metrics" = {
            upstream = webphoneUpstream;
            loopbackOnly = true;
          };
          "= /sip" = {
            upstream = wssUpstream;
            websockets = true;
            # FreeSWITCH's wss listener serves a self-signed cert; the
            # edge MUST NOT verify it (the fence is the loopback bind).
            tlsSkipVerify = true;
            readTimeout = "3600s";
            sendTimeout = "3600s";
          };
        }
        // lib.optionalAttrs cfg.webphone.dashboard.enable {
          "= /health" = {
            upstream = webphoneUpstream;
            sse = true; # the dashboard's events subroute streams
          };
          "/health/" = {
            upstream = webphoneUpstream;
            sse = true;
          };
        }
        // lib.optionalAttrs cfg.messaging.enable {
          "= /telnyx/webhooks" = {
            upstream = "http://127.0.0.1:${messagingPort}";
            readTimeout = "10s";
            # Behind the edge the socket peer is always 127.0.0.1: the
            # edge names the public client in this header (and overwrites
            # whatever the client sent), which the bridge records as the
            # event's remote address.
            clientAddressHeader = "X-Real-IP";
          };
          "= /telnyx/webhooks/health".upstream = "http://127.0.0.1:${messagingPort}";
          "= /telnyx/webhooks/recent".upstream = "http://127.0.0.1:${messagingPort}";
          "/mms-media/" = {
            upstream = "http://127.0.0.1:${messagingPort}";
            readTimeout = "10s";
          };
        }
      ))
    ];

    services.nginx = lib.mkIf (cfg.webphone.enable && cfg.web.edge == "nginx") {
      enable = true;
      virtualHosts.${cfg.domain} = {
        forceSSL = true;
        # acme mode delegates cert wiring to nixpkgs' nginx-ACME
        # integration: it provisions the HTTP-01 challenge location, the
        # nginx group and reloads. A hand-rolled security.acme.certs
        # entry without a challenge provider fails security.acme's
        # assertion (caught by checks.telephony-eval).
        sslCertificate = lib.mkIf (cfg.tls.mode != "acme") tlsCert;
        sslCertificateKey = lib.mkIf (cfg.tls.mode != "acme") tlsKey;
        enableACME = cfg.tls.mode == "acme";
        # The v2 app (pages, assets, session API, SSE, its native
        # /phone-api routes) rides this catch-all; the app sends its own
        # CSP on every response, so the vhost adds none.
        locations."/" = {
          recommendedProxySettings = true;
          proxyPass = webphoneUpstream;
        };
        # SSE feed (session-gated, HTMX): stream unbuffered and without a
        # read timeout worth having — events outlive any default.
        locations."/events" = {
          recommendedProxySettings = true;
          proxyPass = webphoneUpstream;
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_buffering off;
            proxy_read_timeout 3600s;
          '';
        };
        # The go-health dashboard (services.telephony.webphone.dashboard):
        # both patterns point at the same body — the app serves the page at
        # "= /health" and its SSE/asset/export subroutes under "/health/".
        locations."= /health" = lib.mkIf cfg.webphone.dashboard.enable dashboardLocation;
        locations."/health/" = lib.mkIf cfg.webphone.dashboard.enable dashboardLocation;
        # Prometheus scrape surface, fenced loopback-only. Upstream keeps
        # /metrics aggregates-only by design (no per-extension data), but
        # nothing here consumes it externally — an internet-reachable,
        # unconsumed surface is pure exposure. Exact match: the catch-all
        # below would happily proxy it to anyone.
        locations."= /metrics" = {
          proxyPass = webphoneUpstream;
          extraConfig = ''
            allow 127.0.0.1;
            allow ::1;
            deny all;
          '';
        };
        extraConfig = lib.optionalString nginxScannerActive "access_log ${nginxScannerLog};";
        # Exact match: this is also a prefix trap — `location /sip` would
        # capture /sip.min.js (the SIP.js bundle) and proxy it to sofia,
        # which answers 400 to the plain GET and leaves the webphone dead.
        # TLS upstream to sofia's wss-binding: browsers only speak wss from
        # https pages (Via/WSS), and FreeSWITCH drops REGISTERs whose Via
        # transport mismatches the connection — a plain-ws hop would eat
        # every browser REGISTER (nginx does not verify the upstream cert).
        locations."= /sip" = {
          proxyPass = wssUpstream;
          proxyWebsockets = true;
          extraConfig = ''
            proxy_ssl_protocols TLSv1.2 TLSv1.3;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
          '';
        };
        # Telnyx messaging bridge (services.telephony.messaging): the
        # webhook receiver + token-gated log reader on loopback. Exact
        # matches so no other path can shadow them; a short read timeout
        # keeps a stuck bridge from piling up nginx workers.
        locations."= /telnyx/webhooks" = lib.mkIf cfg.messaging.enable {
          proxyPass = "http://127.0.0.1:${messagingPort}";
          # proxy_set_header replaces any client-sent X-Real-IP: only the
          # edge can name the public client (see the route table entry).
          extraConfig = ''
            proxy_read_timeout 10s;
            proxy_set_header X-Real-IP $remote_addr;
          '';
        };
        locations."= /telnyx/webhooks/health" = lib.mkIf cfg.messaging.enable {
          proxyPass = "http://127.0.0.1:${messagingPort}";
        };
        locations."= /telnyx/webhooks/recent" = lib.mkIf cfg.messaging.enable {
          proxyPass = "http://127.0.0.1:${messagingPort}";
        };
        # Outbound MMS media, staged by the bridge behind unguessable
        # tokens (that token + TLS is the access control). Telnyx downloads
        # the media at send time; restricting this location to its
        # documented fetcher IPs was considered and rejected: a fetcher
        # change would break MMS invisibly while the tokens already carry
        # the security.
        locations."/mms-media/" = lib.mkIf cfg.messaging.enable {
          proxyPass = "http://127.0.0.1:${messagingPort}";
          extraConfig = "proxy_read_timeout 10s;";
        };
      };
    };

    # Render the webphone secrets environment (umask 077, atomic rename)
    # once at boot when any file-sourced secret exists. No timer: the
    # carried values (the TURN REST secret and the API tokens) are stable,
    # and the short-lived TURN credentials are derived per /config.js
    # response by the app itself.
    systemd.services.telephony-webphone-env = lib.mkIf (cfg.webphone.enable && webphoneEnvNeeded) {
      description = "Render the webphone secrets environment file";
      wantedBy = [ "multi-user.target" ];
      before = [ "webphone.service" ];
      serviceConfig = oneshotHardening // {
        Type = "oneshot";
        ReadWritePaths = [ "/var/lib/telephony" ];
        ExecStart = renderWebphoneEnv;
      };
    };

    # The webphone unit's user, hardening and the config rendering come
    # from the webphone input's services.webphone module; the stack only
    # adds the read-only view of FreeSWITCH's state the native phone API
    # reads: the ACL group and the bind that escapes /var/lib/private
    # (0700 root), the same two grants the lens gets. Ordered after the
    # ACL oneshot (itself ordered after
    # FreeSWITCH: the bind source exists and carries its group ACLs
    # before the app reads it) and after the event-socket password
    # render, which the unit wants: a failed render must not cancel this
    # start, because the app's own fail-closed check on the password
    # file and its restart loop pick up a render that was merely late.
    systemd.services.webphone = lib.mkIf webphonePhoneApi {
      after = [
        "telephony-esl-auth.service"
        "telephony-fs-state-acl.service"
      ];
      wants = [ "telephony-fs-state-acl.service" ];
      serviceConfig = {
        SupplementaryGroups = [ "telephony-fs" ];
        BindReadOnlyPaths = [ "/var/lib/private/freeswitch:/var/lib/telephony/freeswitch-ro" ];
      };
    };
  };
}
