# Eval-only checks: cheap regression guards that need no VM boot.
#
#   * every tls.mode variant (self-signed/manual/acme) evaluates to a full
#     NixOS configuration — ACME cannot run inside a VM test and manual
#     needs real certificate paths, so wiring is proven by evaluation
#     (fixture: tests/tls-mode-host.nix)
#   * the generated directory dial-string uses single-dollar RUNTIME dial
#     variables exactly like vanilla FreeSWITCH. The over-escaped
#     pre-processor form ($${dialed_user}) breaks every user/N bridge with
#     "No origination URL specified" and, before this check, was only
#     catchable by the browser E2E suite (status report 2026-08-22 §E.4).
#   * the internal profile keeps the WebRTC lifelines: the wss-binding the
#     nginx /sip proxy targets and apply-candidate-acl (without it LAN
#     browsers get 488 INCOMPATIBLE_DESTINATION).
#   * the firewall opens TCP 80 in acme mode (HTTP-01) and no other mode.
#   * the acme-mode order-renew unit carries Restart=on-failure: nixpkgs
#     ships RestartSec=15min without Restart= (dead config), so a failed
#     first-boot order was never retried and the vhost served the minica
#     placeholder for up to a day (deploy 2026-09-16, pbx.artmann.tech).
#   * every *File option yields exactly one @TELEPHONY_*@ placeholder in the
#     generated XML (fixture: tests/file-secrets-host.nix) — the runtime
#     splice depends on the 1:1 token/credential mapping.
#   * setting both sides of a plain/File secret pair (event socket,
#     extension, gateway, TURN) trips the exactly-one-of assertion and
#     blocks the build — the rejection paths, not just the happy paths.
#   * a gateway didDestination may target a ring group: the public-context
#     transfer lands in the default context, where the group answers (the
#     reference assertion used to reject ring-group targets).
{
  nixpkgs,
  pkgs,
  telephonyModule,
}:
let
  inherit (pkgs.lib) concatMapStringsSep mapAttrsToList hasInfix;

  # The trunk-profile test port, ONE literal for the fixture, the firewall
  # expectation and the nftables assertion (trunkProfilePort + pin).
  trunkTestPort = 5090;

  # tests/tls-mode-host.nix carries the shared host (domain, passwords,
  # acmeEmail); each variant only overrides services.telephony.tls.
  evalWith =
    tlsOverride:
    nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        telephonyModule
        (import ./tls-mode-host.nix)
        tlsOverride
      ];
    };

  tlsEvals = {
    self-signed = evalWith { };
    manual = evalWith {
      services.telephony.tls = {
        mode = "manual";
        certificate = "/var/lib/acme/eval.test/fullchain.pem";
        key = "/var/lib/acme/eval.test/key.pem";
      };
    };
    acme = evalWith { services.telephony.tls.mode = "acme"; };
  };

  directoryXml = eval: eval.config.services.freeswitch.configDir."directory/default.xml";

  # All-*File host (plus one plain password for mixed mode) whose generated
  # XML must carry exactly one placeholder per configured file.
  secretsEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./file-secrets-host.nix)
    ];
  };

  secretsXmls = secretsEval.config.services.freeswitch.configDir;

  # Gateway DID routed to a RING GROUP (the shape real deployments want:
  # inbound trunk call rings every desk phone). Must evaluate to a full
  # toplevel and render the transfer action in the public dialplan.
  ringGroupDidEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          extensions."1001".password = "eval";
          ringGroups."2000".members = [
            "1000"
            "1001"
          ];
          gateways.itsp = {
            proxy = "sip.provider.example";
            username = "acct";
            password = "eval";
            did = "441632960961";
            didDestination = "2000";
          };
        };
      }
    ];
  };

  publicDialplanXml = ringGroupDidEval.config.services.freeswitch.configDir."dialplan/public.xml";
  ringGroupDidToplevel = builtins.unsafeDiscardStringContext ringGroupDidEval.config.system.build.toplevel.drvPath;

  # settings.identities derivation: one DID is declared on ONE line (the
  # webphone's number-first rule) — a gateway DID presents for its
  # destination extension, or for a ring-group destination on the
  # group's FIRST declared member only; with no gateway configured (the
  # plain tls-mode fixtures) the key must be absent entirely.
  identitiesCheck =
    let
      ids = ringGroupDidEval.config.services.webphone.settings.identities or { };
      numbers = pkgs.lib.attrValues ids;
    in
    if
      ids == {
        "1000" = "441632960961";
      }
      && builtins.length numbers == builtins.length (pkgs.lib.unique numbers)
    then
      "PASS: identities derive extension -> gateway DID (one line per number: the ring group's first member)"
    else
      "FAIL: identities derivation wrong: ${builtins.toJSON ids}";

  # The ownership rule's corners, gateways folding in name order a..f:
  # a ring group's number goes to its first UNNUMBERED member by member
  # order (a to 1001, the group's first member; d to 1002, since 1001
  # presents one by then), a DID two gateways carry to two lines stays
  # with its first owner (c is skipped), a direct destination's last
  # gateway wins (e replaces a's number on 1001), and a number every
  # group member already has one for is declared on nobody (f).
  identityOwnerEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          extensions."1001".password = "eval";
          extensions."1002".password = "eval";
          ringGroups."2000".members = [
            "1001"
            "1002"
          ];
          gateways = {
            a = {
              proxy = "sip.provider.example";
              username = "acct";
              password = "eval";
              did = "441632960001";
              didDestination = "2000";
            };
            b = {
              proxy = "sip.provider.example";
              username = "acct";
              password = "eval";
              did = "441632960002";
              didDestination = "1000";
            };
            c = {
              proxy = "sip.provider.example";
              username = "acct";
              password = "eval";
              did = "441632960002";
              didDestination = "1001";
            };
            d = {
              proxy = "sip.provider.example";
              username = "acct";
              password = "eval";
              did = "441632960003";
              didDestination = "2000";
            };
            e = {
              proxy = "sip.provider.example";
              username = "acct";
              password = "eval";
              did = "441632960004";
              didDestination = "1001";
            };
            f = {
              proxy = "sip.provider.example";
              username = "acct";
              password = "eval";
              did = "441632960005";
              didDestination = "2000";
            };
          };
        };
      }
    ];
  };

  identityOwnerCheck =
    let
      ids = identityOwnerEval.config.services.webphone.settings.identities or { };
    in
    if
      ids == {
        "1000" = "441632960002";
        "1001" = "441632960004";
        "1002" = "441632960003";
      }
    then
      "PASS: identities ownership: ring-group numbers deal to unnumbered members in member order, a number keeps its first owner, a direct destination's last gateway wins, surplus numbers are declared on nobody"
    else
      "FAIL: identities ownership wrong: ${builtins.toJSON ids}";

  identitiesAbsentCheck =
    if !(tlsEvals.self-signed.config.services.webphone.settings ? identities) then
      "PASS: no gateway configured — identities key absent, app shows no presented number"
    else
      "FAIL: identities leaked into a gateway-less config";

  # Fax capability declaration (webphone fax.receive / fax.send): the app
  # must never offer a fax affordance this stack cannot honour. Receive
  # follows the fax FEED (the only path into the Fax tab); send is OFF
  # because nothing here transmits faxes yet (the messaging bridge answers
  # /gateway/fax with an honest 503). Both are mkDefault, so a deployment
  # with a real provider path flips them in its own host.
  faxFeedEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.fax = {
          enable = true;
          feed = {
            enable = true;
            secretFile = "/run/secrets/telephony-webphone-hook-secret";
          };
        };
      }
    ];
  };

  faxFeedSettings = faxFeedEval.config.services.webphone.settings.fax;
  faxDefaultSettings = tlsEvals.self-signed.config.services.webphone.settings.fax;

  faxCheck =
    if
      faxFeedSettings == {
        receive = true;
        send = false;
      }
      &&
        faxDefaultSettings == {
          receive = false;
          send = false;
        }
    then
      "PASS: fax capability follows the deployment (feed on => receive only; no feed => nothing)"
    else
      "FAIL: fax capability declaration wrong (feed: ${builtins.toJSON faxFeedSettings}, default: ${builtins.toJSON faxDefaultSettings})";

  # CRM happy path (inline TURN secret): settings.crm.url plus the
  # turn_rest/ice_servers wiring must land in services.webphone, the
  # token must ride the env-file seam, and the legacy config.js render
  # unit/timer must be gone.
  crmEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        # The fixture is file-form (scrutiny-clean); this arm proves the
        # INLINE lane: plain-set the inline secret (no competing
        # definition), mkForce-null the fixture's file path.
        services.telephony.turn = {
          authSecret = "eval";
          authSecretFile = nixpkgs.lib.mkForce null;
        };
        services.telephony.webphone.crm = {
          enable = true;
          url = "http://127.0.0.1:8080";
          tokenFile = "/run/secrets/crm-token";
          caFile = "/etc/ssl/certs/crm-ca.pem";
        };
      }
    ];
  };

  crmSettings = crmEval.config.services.webphone.settings;

  crmCheck =
    if
      (crmSettings.crm.url or null) == "http://127.0.0.1:8080"
      && (crmSettings.crm.ca_file or null) == "/etc/ssl/certs/crm-ca.pem"
      && (crmSettings.turn_rest.secret or null) == "eval"
      && builtins.length (crmSettings.ice_servers or [ ]) == 2
      && crmEval.config.services.webphone.environmentFiles == [ "/var/lib/telephony/webphone-env" ]
      && crmEval.config.systemd.services ? telephony-webphone-env
      && !(crmEval.config.systemd.services ? telephony-web-config)
      && !(crmEval.config.systemd.timers ? telephony-web-config)
    then
      "PASS: crm + inline TURN wiring (settings, env file, render unit; legacy shadow gone)"
    else
      "FAIL: crm/TURN wiring incomplete in services.webphone";

  # Webphone lens front: a set URL renders settings.lens.url verbatim;
  # the default (empty) keeps the key ABSENT (byte-identical off-arm —
  # the app then never renders the History-row anchors).
  webphoneLensEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.webphone.lens.url = "https://lens.example.org";
      }
    ];
  };

  webphoneLensCheck =
    if
      (webphoneLensEval.config.services.webphone.settings.lens.url or null) == "https://lens.example.org"
    then
      "PASS: webphone lens.url typed front renders settings.lens.url"
    else
      "FAIL: webphone lens.url did not land in services.webphone.settings";

  webphoneLensNegativeCheck =
    if (crmSettings.lens or null) == null then
      "PASS: webphone lens off keeps settings.lens absent (byte-identical)"
    else
      "FAIL: webphone lens off-arm leaked a settings.lens key";

  # File-sourced TURN secret: nothing may leak into the store config;
  # the env render unit + environmentFiles carry it instead.
  turnFileEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.turn = {
          authSecret = "";
          authSecretFile = nixpkgs.lib.mkForce "/run/secrets/turn";
        };
      }
    ];
  };

  turnFileCheck =
    if
      !(turnFileEval.config.services.webphone.settings ? turn_rest)
      && turnFileEval.config.services.webphone.environmentFiles == [ "/var/lib/telephony/webphone-env" ]
      && turnFileEval.config.systemd.services ? telephony-webphone-env
    then
      "PASS: file-sourced TURN secret rides the env file, never settings"
    else
      "FAIL: authSecretFile path leaked into settings or lost the env file";

  # Messaging bridge happy path: the module must render the loopback
  # service with all three credentials mounted, the four nginx locations
  # on the stack vhost, and the JSONL logrotate — from options alone.
  messagingEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.messaging = {
          enable = true;
          did = "+15550100000";
          gatewaySecretFile = "/run/secrets/gw-secret";
          telnyxApiKeyFile = "/run/secrets/telnyx-key";
          webhookTokenFile = "/run/secrets/webhook-token";
        };
      }
    ];
  };

  messagingUnit = messagingEval.config.systemd.services.telnyx-webhooks;
  messagingLocations =
    builtins.attrNames
      messagingEval.config.services.nginx.virtualHosts."acme.test".locations;

  messagingCheck =
    if
      messagingUnit.environment.FROM_NUMBER == "+15550100000"
      && messagingUnit.environment.WHATSAPP_FROM == ""
      && messagingUnit.environment.PUBLIC_BASE_URL == "https://acme.test"
      && messagingUnit.environment.PORT == "8069"
      && builtins.length messagingUnit.serviceConfig.LoadCredential == 3
      && messagingEval.config.services.logrotate.settings ? telnyx-webhooks
      && builtins.all (location: builtins.elem location messagingLocations) [
        "= /telnyx/webhooks"
        "= /telnyx/webhooks/health"
        "= /telnyx/webhooks/recent"
        "/mms-media/"
      ]
      # Gateway auto-wire: webhook mode, loopback bridge URL and the
      # shared secret FILE derive from messaging options alone.
      && messagingEval.config.services.webphone.settings.gateway ? webhook_secret_file
      && messagingEval.config.services.webphone.settings.gateway.mode == "webhook"
      &&
        messagingEval.config.services.webphone.settings.gateway.webhook_url
        == "http://127.0.0.1:8069/gateway"
      &&
        messagingEval.config.services.webphone.settings.gateway.webhook_secret_file
        == "/run/secrets/gw-secret"
    then
      "PASS: messaging bridge renders service + credentials + vhost locations + logrotate + gateway auto-wire"
    else
      "FAIL: messaging bridge wiring incomplete";

  # WhatsApp lane happy path: enabling it plants the dedicated WhatsApp
  # from-number in the bridge environment. An unverified number is never
  # defaulted from messaging.did — the operator names it explicitly.
  whatsappEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.messaging = {
          enable = true;
          did = "+15550100000";
          gatewaySecretFile = "/run/secrets/gw-secret";
          telnyxApiKeyFile = "/run/secrets/telnyx-key";
          webhookTokenFile = "/run/secrets/webhook-token";
          whatsapp = {
            enable = true;
            dids = [ "+15550100001" ];
          };
        };
      }
    ];
  };

  whatsappCheck =
    if
      whatsappEval.config.systemd.services.telnyx-webhooks.environment.WHATSAPP_FROM == "+15550100001"
    then
      "PASS: whatsapp lane plants WHATSAPP_FROM from whatsapp.dids (never defaulted)"
    else
      "FAIL: whatsapp.enable did not wire WHATSAPP_FROM";

  # whatsapp.enable without messaging.enable used to be a silent no-op
  # (the whole module sits behind mkIf messaging.enable) — it must warn.
  whatsappNoopEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.messaging.whatsapp = {
          enable = true;
          dids = [ "+15550100001" ];
        };
      }
    ];
  };

  whatsappNoopWarnings = builtins.filter (
    warning: builtins.match ".*whatsapp.enable is true but messaging.enable is false.*" warning != null
  ) whatsappNoopEval.config.warnings;

  whatsappNoopCheck =
    if builtins.length whatsappNoopWarnings == 1 then
      "PASS: whatsapp.enable without messaging.enable warns (no silent no-op)"
    else
      "FAIL: whatsapp-without-messaging warning missing or duplicated";

  # Webhook signature gate. With messaging.webhookPublicKeyFile set, the
  # fourth credential mounts under the name the bridge reads and nothing
  # warns; without it the receiver trusts every caller and the module
  # must say so. Both shapes keep the edge naming the public client in
  # X-Real-IP (a header it overwrites), which the bridge records as an
  # event's remote address.
  messagingSignatureEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.messaging = {
          enable = true;
          did = "+15550100000";
          gatewaySecretFile = "/run/secrets/gw-secret";
          telnyxApiKeyFile = "/run/secrets/telnyx-key";
          webhookTokenFile = "/run/secrets/webhook-token";
          webhookPublicKeyFile = "/run/secrets/telnyx-public-key";
        };
      }
    ];
  };

  messagingSignatureCredentials =
    messagingSignatureEval.config.systemd.services.telnyx-webhooks.serviceConfig.LoadCredential;
  unsetKeyWarnings = builtins.filter (
    warning: builtins.match ".*webhookPublicKeyFile is unset.*" warning != null
  ) messagingEval.config.warnings;
  setKeyWarnings = builtins.filter (
    warning: builtins.match ".*webhookPublicKeyFile is unset.*" warning != null
  ) messagingSignatureEval.config.warnings;
  webhookRoute = messagingEval.config.services.telephony.web.routes."= /telnyx/webhooks";
  webhookLocation =
    messagingEval.config.services.nginx.virtualHosts."acme.test".locations."= /telnyx/webhooks".extraConfig;

  messagingSignatureCheck =
    if
      builtins.length messagingSignatureCredentials == 4
      && builtins.elem "telnyx_public_key:/run/secrets/telnyx-public-key" messagingSignatureCredentials
      && builtins.length setKeyWarnings == 0
      && webhookRoute.clientAddressHeader == "X-Real-IP"
      && hasInfix "proxy_set_header X-Real-IP $remote_addr;" webhookLocation
    then
      "PASS: webhookPublicKeyFile mounts the telnyx_public_key credential and the edge names the client"
    else
      "FAIL: webhook signature credential or client-address header not wired";

  messagingNoKeyCheck =
    if builtins.length unsetKeyWarnings == 1 then
      "PASS: messaging without webhookPublicKeyFile warns that every caller is trusted"
    else
      "FAIL: the webhookPublicKeyFile-unset warning is missing or duplicated";

  # Ring-while-closed hook: ON renders the curl arms in the default
  # dialplan (ring POST before the bridge, api_hangup_hook end POST, both
  # addressed to the module-derived loopback shim URL) and plants the
  # systemd unit with the credential; the secret DERIVES from the
  # messaging bridge's gatewaySecretFile (one secret, one home). OFF must
  # render a dialplan with NO curl hook actions at all — the byte-parity
  # off posture the module promises.
  ringhookEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          extensions."1001".password = "eval";
          gateways.itsp = {
            proxy = "sip.provider.example";
            username = "acct";
            password = "eval";
            did = "441632960961";
            didDestination = "1001";
          };
          messaging = {
            enable = true;
            did = "+15550100000";
            gatewaySecretFile = "/run/secrets/gw-secret";
            telnyxApiKeyFile = "/run/secrets/telnyx-key";
            webhookTokenFile = "/run/secrets/webhook-token";
          };
          ringhook.enable = true;
          # The health leg rides the same fixture: telephony-health must
          # carry the ringhook /ringhook/health probe when the shim is on.
          monitoring.enable = true;
        };
      }
    ];
  };

  ringhookUnit = ringhookEval.config.systemd.services.ringhook;
  ringhookHealthScript =
    ringhookEval.config.systemd.services.telephony-health.serviceConfig.ExecStart.text;
  ringhookDefaultXml = ringhookEval.config.services.freeswitch.configDir."dialplan/default.xml".text;
  ringhookOffDefaultXml =
    ringGroupDidEval.config.services.freeswitch.configDir."dialplan/default.xml".text;
  ringhookToplevel = builtins.unsafeDiscardStringContext ringhookEval.config.system.build.toplevel.drvPath;

  ringhookCheck =
    if
      ringhookUnit.environment.PORT == "8073"
      && ringhookUnit.environment.WEBPHONE_URL == "http://127.0.0.1:8080"
      && ringhookUnit.serviceConfig.LoadCredential == [ "webphone_secret:/run/secrets/gw-secret" ]
      && builtins.elem "webphone.service" ringhookUnit.after
      && ringhookUnit.serviceConfig.DynamicUser == true
      # The dialplan arms: ring POST before the bridge, end POST on the
      # hangup hook — compact JSON with the quotes percent-encoded for
      # mod_curl's one-token grammar, timeouts bounded so a dead shim
      # cannot stall the call.
      && hasInfix "api_hangup_hook=curl http://127.0.0.1:8073/ring content-type application/json post" ringhookDefaultXml
      && hasInfix "%22state%22:%22ring%22" ringhookDefaultXml
      && hasInfix "%22state%22:%22end%22" ringhookDefaultXml
      && hasInfix ''<action application="curl" data="http://127.0.0.1:8073'' ringhookDefaultXml
      && hasInfix "curl_connect_timeout=1" ringhookDefaultXml
      && hasInfix "curl_timeout=2" ringhookDefaultXml
      # The health leg (T18): the shim dying is silent by contract, so
      # telephony-health carries its /ringhook/health probe whenever the
      # shim is enabled.
      && hasInfix "/ringhook/health" ringhookHealthScript
      && hasInfix "ring-while-closed is down" ringhookHealthScript
      # The off posture: no curl hook arms anywhere in a ringhook-off
      # dialplan (the transfer fixture's default.xml).
      && !hasInfix ''application="curl"'' ringhookOffDefaultXml
      && !hasInfix "api_hangup_hook=curl" ringhookOffDefaultXml
    then
      "PASS: ringhook shim renders unit + credential + dialplan curl arms + health leg; off renders none"
    else
      "FAIL: ringhook wiring incomplete (unit, credential derivation, dialplan arms or health leg)";

  # Typed CSRF fronts render facts: the module plants webphone's csrf
  # options (trustedProxies = the nginx loopback hop, trustedOrigins =
  # the https vhost origin) for the TLS-fronting shape — the RENDERED
  # runtime contract is pinned by tests/webphone.nix; this arm pins the
  # EVAL side (the option values exist and track the domain) so a
  # renamed option or a dropped default fails the cheap gate, not a
  # VM boot.
  csrfEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
    ];
  };

  csrfCheck =
    if
      csrfEval.config.services.webphone.csrf.trustedProxies == [ "127.0.0.1" ]
      && csrfEval.config.services.webphone.csrf.trustedOrigins == [ "https://acme.test" ]
    then
      "PASS: typed csrf fronts render trustedProxies/trustedOrigins from the domain"
    else
      "FAIL: typed csrf fronts missing or not tracking the domain";

  # file<TAB>needle<TAB>expectedCount — one line per *File option.
  placeholderExpects = concatMapStringsSep "\n" (e: "${e.file}\t${e.needle}\t${toString e.count}") [
    {
      file = "directory/default.xml";
      needle = "@TELEPHONY_EXT_1000_PASSWORD@";
      count = 1;
    }
    {
      file = "directory/default.xml";
      needle = "@TELEPHONY_EXT_1001_PASSWORD@";
      count = 0;
    }
    {
      file = "autoload_configs/event_socket.conf.xml";
      needle = "@TELEPHONY_EVENT_SOCKET_PASSWORD@";
      count = 1;
    }
    {
      file = "sip_profiles/external.xml";
      needle = "@TELEPHONY_GW_ITSP_PASSWORD@";
      count = 1;
    }
  ];

  # Split trunk profile (services.telephony.trunkProfilePort): the
  # gateways render into a dedicated "trunk" sofia profile and external
  # stays inbound-only. Fixture carries a gateway so the move is real.
  splitTrunkEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          trunkProfilePort = trunkTestPort;
          extensions."1001".password = "eval";
          gateways.itsp = {
            proxy = "sip.provider.example";
            username = "acct";
            password = "eval";
            did = "441632960961";
            didDestination = "1000";
            allowedCidrs = [ "192.0.2.0/24" ];
          };
        };
      }
    ];
  };

  # Same all-File host WITH the split: the gateway token must follow the
  # gateways into trunk.xml (the splice target is derived, not fixed).
  splitSecretsEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./file-secrets-host.nix)
      {
        services.telephony.trunkProfilePort = trunkTestPort;
      }
    ];
  };

  splitTrunkXml = splitTrunkEval.config.services.freeswitch.configDir."sip_profiles/trunk.xml";
  splitExtXml = splitTrunkEval.config.services.freeswitch.configDir."sip_profiles/external.xml";
  splitSofiaConf =
    splitTrunkEval.config.services.freeswitch.configDir."autoload_configs/sofia.conf.xml";
  plainSofiaConf =
    tlsEvals.self-signed.config.services.freeswitch.configDir."autoload_configs/sofia.conf.xml";
  splitSecretsTrunkXml =
    splitSecretsEval.config.services.freeswitch.configDir."sip_profiles/trunk.xml";
  splitSecretsExtXml =
    splitSecretsEval.config.services.freeswitch.configDir."sip_profiles/external.xml";

  # Firewall shape: the trunk port joins the carrier-facing ports (open
  # when restrictExternalTo is empty, CIDR-gated when set).
  splitFirewallCheck =
    let
      fw = splitTrunkEval.config.networking.firewall;
      restrictedEval = nixpkgs.lib.nixosSystem {
        system = pkgs.stdenv.hostPlatform.system;
        modules = [
          telephonyModule
          (import ./tls-mode-host.nix)
          {
            services.telephony = {
              trunkProfilePort = trunkTestPort;
              firewall.restrictExternalTo = [ "203.0.113.0/24" ];
            };
            # The nftables backend the option requires: without it the
            # module warns (correctly) and the warning reads as noise in
            # this check's output.
            networking.nftables.enable = true;
          }
        ];
      };
      restricted = restrictedEval.config.networking.firewall;
      openOk =
        builtins.elem trunkTestPort fw.allowedTCPPorts && builtins.elem trunkTestPort fw.allowedUDPPorts;
      restrictedOk =
        !(builtins.elem trunkTestPort restricted.allowedTCPPorts)
        && !(builtins.elem 5080 restricted.allowedTCPPorts)
        &&
          builtins.match ".*ip saddr 203.0.113.0/24 tcp dport 5090 accept.*" restricted.extraInputRules
          != null
        &&
          builtins.match ".*ip saddr 203.0.113.0/24 tcp dport 5080 accept.*" restricted.extraInputRules
          != null;
    in
    if openOk && restrictedOk then
      "PASS: trunk port joins the carrier-facing firewall ports (open and CIDR-gated shapes)"
    else
      "FAIL: split firewall wrong (open=${toString openOk} restricted=${toString restrictedOk})";

  # WebRTC lifelines of the internal profile (regressions of either were
  # VM/browser-debugging sessions; see AGENTS.md).
  candidateAclNeedle = ''<param name="apply-candidate-acl" value="localnet.auto"/>'';
  wssBindingNeedle = ''<param name="wss-binding" value="127.0.0.1:7443"/>'';
  internalXml = tlsEvals.self-signed.config.services.freeswitch.configDir."sip_profiles/internal.xml";

  # Negative evals: setting BOTH sides of a plain/File secret pair must
  # produce the module's exactly-one-of assertion AND block the toplevel
  # build. `fires` inspects config.assertions directly (so a broken eval
  # cannot masquerade as a fired assertion); `blocks` proves NixOS refuses
  # to build the configuration.
  negativeHost =
    extra:
    nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        telephonyModule
        (import ./tls-mode-host.nix)
        extra
      ];
    };

  bothSet =
    {
      name,
      extra,
      message,
    }:
    let
      ev = negativeHost extra;
      fires = builtins.any (
        a: !a.assertion && builtins.match ".*${message}.*" a.message != null
      ) ev.config.assertions;
      blocks = !(builtins.tryEval ev.config.system.build.toplevel.drvPath).success;
    in
    "${name}: ${
      if fires && blocks then "PASS" else "FAIL (fires=${toString fires} blocks=${toString blocks})"
    }";

  negativeChecks = concatMapStringsSep "\n" bothSet [
    {
      name = "eventSocket";
      extra = {
        services.telephony.eventSocketPasswordFile = "/run/secrets/es";
      };
      message = "set exactly one of eventSocketPassword or eventSocketPasswordFile";
    }
    {
      name = "extension";
      extra = {
        services.telephony.extensions."1000".passwordFile = "/run/secrets/ext";
      };
      message = "each extension must set exactly one of password or passwordFile";
    }
    {
      name = "gateway";
      extra = {
        services.telephony.gateways.itsp = {
          proxy = "sip.provider.example";
          username = "acct";
          password = "plain";
          passwordFile = "/run/secrets/gw";
          did = "441632960961";
          didDestination = "1000";
        };
      };
      message = "each gateway must set exactly one of password or passwordFile";
    }
    {
      name = "turn";
      extra = {
        # The fixture is file-form; setting the inline form back makes
        # BOTH secret forms set, which is the exactly-one-of violation
        # this negative arm exists to prove. Plain assignment, like the
        # other arms — only CLEARING a fixture value needs mkForce.
        services.telephony.turn.authSecret = "eval";
      };
      message = "set exactly one of authSecret or authSecretFile when turn is enabled";
    }
    {
      # Both sides of the alert pair: alertsActive is the XOR, so this
      # shape used to silence alerting with no eval error at all.
      name = "alerts";
      extra = {
        services.telephony.alerts.url = "https://alert.example.test/hook";
        services.telephony.alerts.urlFile = "/run/secrets/alert-url";
      };
      message = "set exactly one of url or urlFile";
    }
    {
      name = "trunkPort";
      extra = {
        services.telephony.trunkProfilePort = 5080;
      };
      message = "must not collide with the module's own SIP ports";
    }
    {
      name = "crm";
      extra = {
        services.telephony.webphone.crm.enable = true;
      };
      message = "set both url and tokenFile when crm is enabled";
    }
    {
      name = "messaging";
      extra = {
        services.telephony.messaging = {
          enable = true;
          did = "+15550100000";
        };
      };
      message = "gatewaySecretFile is required when messaging is enabled";
    }
    {
      # Two gateways and no explicit messaging.did: the derived default is
      # null (there is no sole gateway), and the curated assertion must
      # speak rather than the option type.
      name = "messaging-did";
      extra = {
        services.telephony.messaging.enable = true;
        services.telephony.gateways = {
          first = {
            proxy = "sip.provider.example";
            username = "acct1";
            password = "eval1";
            did = "441632960961";
            didDestination = "1000";
          };
          second = {
            proxy = "sip.provider.example";
            username = "acct2";
            password = "eval2";
            did = "441632960962";
            didDestination = "1000";
          };
        };
      };
      message = "messaging.did must be set when messaging.enable is true";
    }
    {
      # The text agent and the ringhook shim both bind 127.0.0.1: one
      # shared port crash-loops whichever unit starts second.
      name = "loopback-port-clash";
      extra = {
        services.telephony.textagent.enable = true;
        services.telephony.ringhook = {
          enable = true;
          webhookSecretFile = "/run/secrets/ring";
          port = 8072;
        };
      };
      message = "two enabled loopback services share a port";
    }
    {
      # The 2026-10-30 example-host class: a PSTN trunk exists, fax is
      # enabled, but no gateway routes a fax DID — a fax extension no
      # PSTN number ever reaches, silently useless. (A gateway-less lab
      # node does NOT fire: its fax extension stays SIP-reachable.)
      name = "fax-enable-without-faxDid";
      extra = {
        services.telephony.gateways.itsp = {
          proxy = "sip.provider.example";
          username = "acct";
          passwordFile = "/run/secrets/gw";
          did = "441632960961";
          didDestination = "1000";
        };
        services.telephony.fax.enable = true;
      };
      message = "fax.enable without any gateways.<n>.faxDid renders a fax extension no PSTN number reaches";
    }
    {
      # A country rule pointing outside the fleet would present a From
      # the carrier refuses on every faxed page in that country — the
      # whole lane looks broken in exactly the destinations the rule
      # was meant to serve.
      name = "fax-from-by-country-outside-fleet";
      extra = {
        services.telephony.gateways.itsp = {
          proxy = "sip.provider.example";
          username = "acct";
          passwordFile = "/run/secrets/gw";
          did = "441632960961";
          didDestination = "1000";
        };
        services.telephony.messaging = {
          enable = true;
          did = "+15550100000";
          gatewaySecretFile = "/run/secrets/gw-secret";
          telnyxApiKeyFile = "/run/secrets/telnyx-key";
          webhookTokenFile = "/run/secrets/webhook-token";
          fax = {
            enable = true;
            connectionId = "234423";
            from = "+15550100001";
            fromByCountry = {
              "+49" = "+496920085788";
              "+48" = "+48600600700";
            };
          };
        };
      };
      message = "services.telephony.messaging.fax.fromByCountry must map to voice-capable numbers of this deployment";
    }
    {
      name = "messaging-gateway-inline-secret";
      extra = {
        services.telephony.messaging = {
          enable = true;
          did = "+15550100000";
          gatewaySecretFile = "/run/secrets/gw-secret";
          telnyxApiKeyFile = "/run/secrets/telnyx-key";
          webhookTokenFile = "/run/secrets/webhook-token";
        };
        services.webphone.settings.gateway.webhook_secret = "inline-secret";
      };
      message = "the messaging bridge wires webhook_secret_file from services.telephony.messaging.gatewaySecretFile";
    }
    {
      name = "whatsapp";
      extra = {
        services.telephony.messaging = {
          enable = true;
          did = "+15550100000";
          gatewaySecretFile = "/run/secrets/gw-secret";
          telnyxApiKeyFile = "/run/secrets/telnyx-key";
          webhookTokenFile = "/run/secrets/webhook-token";
          whatsapp.enable = true;
        };
      };
      message = "whatsapp.dids must name at least one number when messaging.whatsapp.enable is true";
    }
    {
      name = "extension-number";
      extra = {
        services.telephony.extensions."one".password = "eval-pw";
      };
      message = "every extension number is 2 to 7 digits";
    }
    {
      name = "agent-prompt";
      extra = {
        services.telephony.agent = {
          enable = true;
          apiKeyFile = "/run/secrets/gemini-key";
        };
      };
      message = "systemPromptFile is required when agent is enabled";
    }
    {
      name = "agent-key";
      extra = {
        services.telephony.agent = {
          enable = true;
          systemPromptFile = "/run/secrets/agent-prompt";
        };
      };
      message = "apiKeyFile is required when agent is enabled";
    }
    {
      name = "agent-recording";
      extra = {
        services.telephony.agent = {
          enable = true;
          systemPromptFile = "/run/secrets/agent-prompt";
          apiKeyFile = "/run/secrets/gemini-key";
        };
        services.telephony.recording.enable = false;
      };
      message = "agent requires recording.enable";
    }
    {
      name = "agent-answerdid";
      extra = {
        services.telephony.agent = {
          enable = true;
          systemPromptFile = "/run/secrets/agent-prompt";
          apiKeyFile = "/run/secrets/gemini-key";
          answerDids = [ "440000000000" ];
        };
      };
      message = "every DID must be the did of a configured gateway";
    }
    {
      name = "textagent-without-messaging";
      extra = {
        services.telephony.textagent = {
          enable = true;
          apiKeyFile = "/run/secrets/gemini-key";
          systemPromptFile = "/run/secrets/textagent-prompt";
          sharedSecretFile = "/run/secrets/textagent-secret";
        };
      };
      message = "services.telephony.textagent requires messaging.enable";
    }
    {
      name = "textagent-prompt";
      extra = {
        services.telephony = {
          messaging.enable = true;
          textagent = {
            enable = true;
            apiKeyFile = "/run/secrets/gemini-key";
            sharedSecretFile = "/run/secrets/textagent-secret";
          };
        };
      };
      message = "systemPromptFile is required when textagent is enabled";
    }
    {
      name = "textagent-key";
      extra = {
        services.telephony = {
          messaging.enable = true;
          textagent = {
            enable = true;
            systemPromptFile = "/run/secrets/textagent-prompt";
            sharedSecretFile = "/run/secrets/textagent-secret";
          };
        };
      };
      message = "apiKeyFile is required when textagent is enabled";
    }
    {
      name = "textagent-secret";
      extra = {
        services.telephony = {
          messaging.enable = true;
          textagent = {
            enable = true;
            apiKeyFile = "/run/secrets/gemini-key";
            systemPromptFile = "/run/secrets/textagent-prompt";
          };
        };
      };
      message = "sharedSecretFile is required when textagent is enabled";
    }
    {
      name = "textagent-briefing-mailer";
      extra = {
        services.telephony = {
          messaging.enable = true;
          textagent = {
            enable = true;
            apiKeyFile = "/run/secrets/gemini-key";
            systemPromptFile = "/run/secrets/textagent-prompt";
            sharedSecretFile = "/run/secrets/textagent-secret";
            briefing.mailerCommand = pkgs.msmtp;
          };
        };
      };
      message = "a mailerCommand needs fromAddress and toAddress";
    }
  ];

  # Strict option TYPES (ipv4Cidr: octets 0-255, prefix 0-32): a type
  # error throws at eval, so it never reaches config.assertions, and an
  # option type is checked only when its value is FORCED — the probe
  # deep-forces the option's value (an unforced list hands tryEval a
  # success whose elements still sleep the throw; a toplevel that never
  # reads the value accepts it outright). The tls-mode host is the
  # control; each violation must be refused. The 2-to-7-digit
  # extension-number rule is an assertion and rides the negativeChecks
  # table above.
  typeChecks =
    concatMapStringsSep "\n"
      (
        args:
        let
          cidrsOf =
            host:
            let
              cidrs = host.config.services.telephony.firewall.restrictExternalTo;
            in
            builtins.deepSeq cidrs cidrs;
          control = builtins.tryEval (cidrsOf (negativeHost { }));
          rejected = builtins.tryEval (
            cidrsOf (negativeHost {
              services.telephony.firewall.restrictExternalTo = args.cidr;
            })
          );
        in
        "${args.name}: ${
          if !control.success then
            "FAIL (control host does not evaluate)"
          else if !rejected.success then
            "PASS"
          else
            "FAIL (accepted ${builtins.toString args.cidr})"
        }"
      )
      [
        {
          name = "ipv4Cidr-octet";
          cidr = [ "203.0.113.300/24" ];
        }
        {
          name = "ipv4Cidr-prefix";
          cidr = [ "203.0.113.0/33" ];
        }
        {
          name = "ipv4Cidr-leading-zero";
          cidr = [ "203.0.113.001/24" ];
        }
      ];

  # Gateway INVITE identity (the Telnyx screening fix, ticket 832080):
  # inviteIdentityHeader renders the gateway's own username as the
  # X-Telnyx-Username gateway variable, extraInviteHeaders renders
  # arbitrary custom headers; both unset render NO variables block at
  # all. The reserved-header conflict must fire the module's assertion
  # AND block the toplevel.
  identityHeaderEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          extensions."1001".password = "eval";
          ringGroups."2000".members = [
            "1000"
            "1001"
          ];
          gateways.itsp = {
            proxy = "sip.provider.example";
            username = "acct";
            password = "eval";
            did = "441632960961";
            didDestination = "2000";
            inviteIdentityHeader = true;
            extraInviteHeaders = {
              "X-Carrier-Tag" = "test";
            };
          };
        };
      }
    ];
  };
  identityExtXml =
    identityHeaderEval.config.services.freeswitch.configDir."sip_profiles/external.xml";
  identityVarsNeedle = ''<variable name="sip_h_X-Telnyx-Username" value="acct"/>'';
  identityCustomNeedle = ''<variable name="sip_h_X-Carrier-Tag" value="test"/>'';
  plainExtXml = ringGroupDidEval.config.services.freeswitch.configDir."sip_profiles/external.xml";
  reservedHeaderEv = negativeHost {
    services.telephony.gateways.itsp = {
      proxy = "sip.provider.example";
      username = "acct";
      password = "eval";
      did = "441632960961";
      didDestination = "2000";
      inviteIdentityHeader = true;
      extraInviteHeaders = {
        "X-Telnyx-Username" = "other";
      };
    };
  };
  reservedHeaderFires = builtins.any (
    a: !a.assertion && builtins.match ".*X-Telnyx-Username.*reserved.*" a.message != null
  ) reservedHeaderEv.config.assertions;
  reservedHeaderBlocks =
    !(builtins.tryEval reservedHeaderEv.config.system.build.toplevel.drvPath).success;
  reservedHeaderCheck =
    if reservedHeaderFires && reservedHeaderBlocks then
      "PASS: X-Telnyx-Username conflict fires and blocks"
    else
      "FAIL (fires=${toString reservedHeaderFires} blocks=${toString reservedHeaderBlocks})";

  # Gateway From overrides render independently: a lone fromDomain must
  # land (it used to be dropped) and a lone fromUser must not crash the
  # generator (it used to coerce the null fromDomain). The script greps
  # the two rendered profiles below.
  fromOverrideEval =
    override:
    nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        telephonyModule
        (import ./tls-mode-host.nix)
        {
          services.telephony.gateways.itsp = {
            proxy = "sip.provider.example";
            username = "acct";
            password = "eval";
            did = "441632960961";
            didDestination = "1000";
          }
          // override;
        }
      ];
    };
  fromDomainOnlyXml =
    (fromOverrideEval { fromDomain = "from.example"; })
    .config.services.freeswitch.configDir."sip_profiles/external.xml";
  fromUserOnlyXml =
    (fromOverrideEval { fromUser = "caller"; })
    .config.services.freeswitch.configDir."sip_profiles/external.xml";

  # The gateway placeholder token follows the attrs KEY (the name the
  # runtime splice table uses). It used to derive from the `name` field,
  # whose default is the constant "itsp": a gateway keyed otherwise
  # rendered a token the splice never replaced.
  gatewayTokenXml =
    (negativeHost {
      services.telephony.gateways.acme = {
        proxy = "sip.provider.example";
        username = "acct";
        passwordFile = "/run/secrets/gw-acme";
        did = "441632960961";
        didDestination = "1000";
      };
    }).config.services.freeswitch.configDir."sip_profiles/external.xml".text;
  gatewayTokenCheck =
    if
      hasInfix "@TELEPHONY_GW_ACME_PASSWORD@" gatewayTokenXml
      && !(hasInfix "@TELEPHONY_GW_ITSP_PASSWORD@" gatewayTokenXml)
    then
      "PASS: the gateway placeholder token follows the attrs key"
    else
      "FAIL: the gateway placeholder token does not follow the attrs key";

  # Mailbox cap (voicemail.diskQuota): null renders NO vm-disk-quota
  # param; a value renders it on every extension (the builder splices it
  # into each user's <params>). The unit is SECONDS of stored voicemail
  # (mod_voicemail compares sum(message_len) — a duration — against it).
  quotaEvalNull = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.voicemail.diskQuota = null;
      }
    ];
  };
  quotaEvalSet = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.voicemail.diskQuota = 3600;
      }
    ];
  };
  quotaCheck =
    let
      dirNull = quotaEvalNull.config.services.freeswitch.configDir."directory/default.xml".text;
      dirSet = quotaEvalSet.config.services.freeswitch.configDir."directory/default.xml".text;
      nullHas = !(builtins.match ".*vm-disk-quota.*" dirNull != null);
      setHas = builtins.match ".*<param name=\"vm-disk-quota\" value=\"3600\"/>.*" dirSet != null;
    in
    if nullHas && setHas then
      "PASS: voicemail.diskQuota null emits no vm-disk-quota param, set renders it (seconds)"
    else
      "FAIL: voicemail.diskQuota directory-param shape wrong (null-has=${toString nullHas} set-has=${toString setHas})";

  # Firewall port policy per tls.mode: ACME's HTTP-01 challenge needs
  # TCP 80 open; other modes must not open it (smallest surface).
  tcpPorts = builtins.map (mode: {
    inherit mode;
    ports = tlsEvals.${mode}.config.networking.firewall.allowedTCPPorts;
  }) (builtins.attrNames tlsEvals);

  portCheck =
    if
      (builtins.elem 80 (builtins.head (builtins.filter (p: p.mode == "acme") tcpPorts)).ports)
      && !(builtins.any (p: p.mode != "acme" && builtins.elem 80 p.ports) tcpPorts)
    then
      "PASS: tcp/80 open only in acme mode"
    else
      "FAIL: tcp/80 must be open in acme mode and closed in every other tls.mode";

  # Our Restart=on-failure override must survive module refactors: without
  # it one failed order means a day of self-signed placeholder.
  acmeRestart =
    tlsEvals.acme.config.systemd.services."acme-order-renew-acme.test".serviceConfig.Restart
      or "MISSING";

  # A runtime dial variable as it must appear in the generated XML:
  # single-dollar braces (${dialed_user}), not the doubled pre-processor
  # form. The double-quoted string keeps the escape local and obvious.
  runtimeDialVar = var: "\${${var}}";
  # The domain reference of a voicemail deposit exactly as the module's
  # fall-throughs render it (the pre-processor expands it at load time).
  voicemailDomainRef = "$\${domain}";
  goodNeedle =
    "presence_id=" + runtimeDialVar "dialed_user" + "@" + runtimeDialVar "dialed_domain" + "}";
  badNeedle = "presence_id=$" + runtimeDialVar "dialed_user";

  # fail2ban filter texts, straight from a full module eval (single
  # source of truth: the check fails if the module ever stops emitting
  # the filters or a regex edit stops matching the canned attack lines).
  fail2banEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.fail2ban = {
          enable = true;
          nginxScanner.enable = true;
        };
        services.telephony.webphone.enable = true;
      }
    ];
  };

  sipFilterText = fail2banEval.config.environment.etc."fail2ban/filter.d/freeswitch-sip.conf".text;
  nginxScannerFilterText =
    fail2banEval.config.environment.etc."fail2ban/filter.d/telephony-nginx-scanner.conf".text;

  # AI voice agent happy path: the loopback service must render the
  # Gemini seam (credential mounts, model env, recordings-dir access),
  # the dialplan must answer + record + park the agent extension, and
  # the DID interception must beat the gateway didDestination (with the
  # accountcode stamp so the call stays visible in the webphone History).
  agentEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          extensions."1001".password = "eval";
          ringGroups."2000".members = [ "1001" ];
          gateways.itsp = {
            proxy = "sip.provider.example";
            username = "acct";
            password = "eval";
            did = "441632960961";
            didDestination = "2000";
          };
          agent = {
            enable = true;
            answerDids = [ "441632960961" ];
            extension = "9100";
            accountcode = "1001";
            systemPromptFile = "/run/secrets/agent-prompt";
            apiKeyFile = "/run/secrets/gemini-key";
            transferDestination = "2000";
            # The mailbox the ring group's no-answer defaults to: the
            # agent's failure paths hand a caller to the same box.
            voicemailMember = "1001";
            languageByDid."441632960961" = "de-DE";
            greetingByDid."441632960961" = "Guten Tag";
          };
        };
      }
    ];
  };

  agentUnit = agentEval.config.systemd.services.telephony-agent;
  agentDefaultXml = agentEval.config.services.freeswitch.configDir."dialplan/default.xml";
  agentPublicXml = agentEval.config.services.freeswitch.configDir."dialplan/public.xml";
  # Eval-pure content (the configDir value is a coerced store path whose
  # text is only readable after a build; readFile here broke every
  # --no-build check run with an IFD demand).
  agentPublicText = agentEval.config.services.telephony.generatedPublicDialplan;

  agentCheck =
    if
      agentUnit.environment.GEMINI_LLM_MODEL == "gemini-3.8-flash"
      && agentUnit.environment.GEMINI_TTS_MODEL == "gemini-3.8-flash-lite-tts"
      && agentUnit.environment.GEMINI_VOICE == "Kore"
      && agentUnit.environment.AGENT_TRANSFER_DESTINATION == "2000"
      && agentUnit.environment.AGENT_VOICEMAIL_DESTINATION == "voicemail_1001"
      && agentUnit.environment.AGENT_TURNS_DIR == "/var/lib/telephony/recordings/ai-turns"
      && agentUnit.environment.HTTP_PORT == "8070"
      && agentUnit.environment.AGENT_LANGUAGES_BY_DID == "{\"441632960961\":\"de-DE\"}"
      && agentUnit.environment.AGENT_GREETINGS_BY_DID == "{\"441632960961\":\"Guten Tag\"}"
      && hasInfix "ai_agent_did=441632960961" agentPublicText
      && hasInfix "ai_agent_lang=de-DE" agentPublicText
      && builtins.any (c: builtins.match "gemini_key:.*" c != null) agentUnit.serviceConfig.LoadCredential
      && builtins.any (
        c: builtins.match "system_prompt:.*" c != null
      ) agentUnit.serviceConfig.LoadCredential
      && builtins.elem "telephony" agentUnit.serviceConfig.SupplementaryGroups
      # Write access to the agent's two subtrees ONLY: never the call
      # recordings next to them.
      &&
        agentUnit.serviceConfig.ReadWritePaths == [
          "/var/lib/telephony/recordings/ai-turns"
          "/var/lib/telephony/recordings/transcripts"
        ]
      && builtins.any (
        rule: builtins.match ".*recordings/ai-turns.*" rule != null
      ) agentEval.config.systemd.tmpfiles.rules
      && builtins.any (
        rule: builtins.match ".*recordings/transcripts.*" rule != null
      ) agentEval.config.systemd.tmpfiles.rules
    then
      "PASS: agent service wiring (Gemini credentials + env, recordings access, turn/transcript dirs)"
    else
      "FAIL: agent service wiring incomplete";

  # agent.voicemailMember promises no change for any other user: a tree
  # without the member (null, or an attrset that never heard of the key,
  # what a consumer of flake.lib.telephony.mkFreeSwitchConfig may pass)
  # must render the agent block exactly as before the option existed, and
  # only a set member adds the deposit. Pure generator calls (recording
  # off keeps the needle short): no nixosSystem, no build.
  agentDialplanText =
    agent:
    let
      config =
        (import ../modules/freeswitch.nix {
          inherit (pkgs) lib;
          inherit pkgs;
        })
          {
            domain = "eval.test";
            extensions = { };
            eventSocketPassword = "eval";
            enableRecording = false;
            inherit agent;
          };
    in
    config."dialplan/default.xml".text;
  agentBase = {
    extension = "9100";
    answerDids = [ ];
    accountcode = null;
    languagesByDid = { };
    greetingsByDid = { };
  };
  # The agent extension verbatim, relative indentation included, as it
  # rendered before agent.voicemailMember existed: head and tail of the
  # block (the recording actions between them are the real module's
  # needles below).
  agentBlockNeedles = [
    ''<extension name="ai_agent">''
    ''<condition field="destination_number" expression="^9100$">''
    ''<action application="answer"/>''
    ''<action application="sleep" data="250"/>''
    ''<action application="set" data="ai_agent=1"/>''
    ''<action application="park"/>''
    "</condition>"
    "</extension>"
  ];
  agentDepositCheck =
    if
      agentDialplanText agentBase == agentDialplanText (
        agentBase
        // {
          voicemailMember = null;
        }
      )
      && builtins.all (needle: hasInfix needle (agentDialplanText agentBase)) agentBlockNeedles
      && !(hasInfix "ai_agent_voicemail" (agentDialplanText agentBase))
      && hasInfix ''expression="^voicemail_1001$"'' (
        agentDialplanText (
          agentBase
          // {
            voicemailMember = "1001";
          }
        )
      )
    then
      "PASS: the agent voicemail deposit renders only for a set voicemailMember"
    else
      "FAIL: the agent voicemail deposit changed a tree without a member, or did not render for one";

  # The shared recordings directory is created for every module that
  # has a path under the tree, with or without call recording: the lens
  # with recording off must find the directory its ReadOnlyPaths entry
  # names (a missing source failed its serve unit in a crash loop), and
  # a host with neither must not grow the directory at all.
  recordingsDirCheck =
    let
      offEval =
        { lensOn }:
        nixpkgs.lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            telephonyModule
            (import ./tls-mode-host.nix)
            {
              services.telephony = {
                recording.enable = false;
                pbx-lens.enable = lensOn;
              };
            }
          ];
        };
      unitDefined = eval: eval.config.systemd.services ? "telephony-recordings-dir";
    in
    if
      !(unitDefined (offEval {
        lensOn = false;
      }))
      && unitDefined (offEval {
        lensOn = true;
      })
    then
      "PASS: the recordings directory oneshot follows the tree's consumers, not recording.enable alone"
    else
      "FAIL: the recordings directory oneshot is missing for a consumer or present with none";

  # pbx-lens happy path: CDR ingest rides the three-layer
  # FS-state read path (ro bind + telephony-fs group + ACL ordering),
  # and the module registers its state for the stack backups; with no
  # cdrFile none of the FS access wiring may appear (smallest surface).
  lensEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          cdr.enable = true;
          pbx-lens = {
            enable = true;
            cdrFile = "/var/lib/telephony/freeswitch-ro/cdr-csv/Master.csv";
          };
        };
      }
    ];
  };

  lensUnit = lensEval.config.systemd.services.pbx-lens;
  lensCheck =
    let
      noCdrEval = nixpkgs.lib.nixosSystem {
        system = pkgs.stdenv.hostPlatform.system;
        modules = [
          telephonyModule
          (import ./tls-mode-host.nix)
          { services.telephony.pbx-lens.enable = true; }
        ];
      };
      noCdrSvc = noCdrEval.config.systemd.services.pbx-lens.serviceConfig;
    in
    if
      builtins.elem "telephony-fs" lensUnit.serviceConfig.SupplementaryGroups
      && builtins.elem "/var/lib/private/freeswitch:/var/lib/telephony/freeswitch-ro" (
        lensUnit.serviceConfig.BindReadOnlyPaths or [ ]
      )
      && builtins.elem "telephony-fs-state-acl.service" lensUnit.after
      && lensEval.config.systemd.services ? telephony-fs-state-acl
      && builtins.elem "/var/lib/pbx-lens/backups" lensEval.config.services.telephony.state.paths
      && builtins.elem "/var/lib/pbx-lens/index.db" lensEval.config.services.telephony.state.sqliteDatabases
      # Bare lens (no cdrFile): the FS-specific access wiring must be
      # absent — other groups (webphone's `telephony`) may legitimately
      # remain.
      && !builtins.elem "telephony-fs" (noCdrSvc.SupplementaryGroups or [ ])
      && !builtins.elem "/var/lib/private/freeswitch:/var/lib/telephony/freeswitch-ro" (
        noCdrSvc.BindReadOnlyPaths or [ ]
      )
    then
      "PASS: lens CDR read path (bind+group+ACL ordering) and state.* registration; bare lens stays surface-minimal"
    else
      "FAIL: lens access wiring or state registration incomplete";

  # Native passkey login (pbx-lens -auth-db): auth.enable must produce the
  # identity-DB ExecStart args, stage identity.db beside index.db in the
  # backup unit, and register the identity DB for the stack backups.
  lensAuthEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.pbx-lens = {
          enable = true;
          auth = {
            enable = true;
            publicOrigin = "https://lens.eval.test";
          };
        };
      }
    ];
  };

  # The serve unit renders ExecStart as ONE concatenated string.
  lensAuthExecStart =
    let
      es = lensAuthEval.config.systemd.services.pbx-lens.serviceConfig.ExecStart;
    in
    if builtins.isList es then
      builtins.concatStringsSep " " (
        map (entry: if builtins.isList entry then builtins.concatStringsSep " " entry else entry) es
      )
    else
      es;

  lensAuthCheck =
    if
      hasInfix "-auth-db /var/lib/pbx-lens/identity.db" lensAuthExecStart
      && hasInfix "-auth-origin https://lens.eval.test" lensAuthExecStart
      && builtins.elem "/var/lib/pbx-lens/identity.db" lensAuthEval.config.services.telephony.state.sqliteDatabases
    then
      "PASS: lens auth.enable wires -auth-db/-auth-origin and registers identity.db for the stack backups"
    else
      "FAIL: lens auth.enable wiring incomplete (ExecStart args or state registration)";

  # The eval-time assertion: auth.enable without auth.publicOrigin must
  # BLOCK the build (the WebAuthn origin must byte-match the browser
  # address; a null origin would boot the lens with ceremonies that can
  # never succeed).
  lensAuthNegativeCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              { services.telephony.pbx-lens.enable = true; }
              { services.telephony.pbx-lens.auth.enable = true; }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: auth.enable without auth.publicOrigin is rejected at eval time"
    else
      "FAIL: the auth.enable/publicOrigin assertion no longer fires";

  # Source-access render (the 2026-11-14 audit grow): webhookLog at the
  # bridge's PUBLIC path (with the bridge on) renders the messaging
  # ro-bind + telephony-fs group + ACL-unit ordering and rewrites the arg
  # to the BOUND path; transcripts under the recordings tree render the
  # telephony group; retention.dryRun appends -dry-run to the purge;
  # csp.* render the serve env pair; monitoring.freshness renders the
  # check + timer units with the derived 3x threshold (15m -> 2700s).
  # A CUSTOM webhook path passes through untouched (no bind, arg as-is).
  flattenExec =
    es:
    if builtins.isList es then
      builtins.concatStringsSep " " (
        map (entry: if builtins.isList entry then builtins.concatStringsSep " " entry else entry) es
      )
    else
      es;

  lensGrowEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          messaging = {
            enable = true;
            did = "+15550100000";
            gatewaySecretFile = "/run/secrets/gw-secret";
            telnyxApiKeyFile = "/run/secrets/telnyx-key";
            webhookTokenFile = "/run/secrets/webhook-token";
          };
          pbx-lens = {
            enable = true;
            webhookLog = "/var/lib/telnyx-webhooks/inbound.jsonl";
            transcriptsDir = "/var/lib/telephony/recordings/transcripts";
            retention = {
              maxAge = "2160h";
              dryRun = true;
            };
            csp = {
              nonce = true;
              reportOnly = true;
            };
            pollEvery = "15m";
            monitoring.freshness.enable = true;
          };
        };
      }
    ];
  };

  lensGrowUnit = lensGrowEval.config.systemd.services.pbx-lens;
  lensGrowExec = flattenExec lensGrowUnit.serviceConfig.ExecStart;
  lensGrowEnv = lensGrowUnit.serviceConfig.Environment or [ ];

  lensCustomEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.pbx-lens = {
          enable = true;
          webhookLog = "/srv/other/events.jsonl";
        };
      }
    ];
  };
  lensCustomUnit = lensCustomEval.config.systemd.services.pbx-lens;
  lensCustomExec = flattenExec lensCustomUnit.serviceConfig.ExecStart;

  lensGrowCheck =
    let
      purgeExec = flattenExec lensGrowEval.config.systemd.services.pbx-lens-purge.serviceConfig.ExecStart;
    in
    if
      builtins.elem "/var/lib/private/telnyx-webhooks:/var/lib/telephony/telnyx-webhooks-ro" (
        lensGrowUnit.serviceConfig.BindReadOnlyPaths or [ ]
      )
      && builtins.elem "telephony-fs" lensGrowUnit.serviceConfig.SupplementaryGroups
      && builtins.elem "telephony" lensGrowUnit.serviceConfig.SupplementaryGroups
      && builtins.elem "telnyx-webhooks.service" lensGrowUnit.after
      && builtins.elem "telephony-sms-store-acl.service" lensGrowUnit.after
      && hasInfix "-webhook-log /var/lib/telephony/telnyx-webhooks-ro/inbound.jsonl" lensGrowExec
      && !hasInfix "-webhook-log /var/lib/telnyx-webhooks/inbound.jsonl" lensGrowExec
      && builtins.elem "CSP_NONCE=1" lensGrowEnv
      && builtins.elem "CSP_REPORT_ONLY=1" lensGrowEnv
      && lensGrowEval.config.systemd.services ? pbx-lens-freshness
      && lensGrowEval.config.systemd.timers ? pbx-lens-freshness
      # The derived threshold surfaces in the unit description (the
      # check script itself is a store path, unreadable at eval time):
      # pollEvery "15m" -> 3x -> 2700s.
      && hasInfix "2700s" lensGrowEval.config.systemd.services.pbx-lens-freshness.description
      && hasInfix " -dry-run" purgeExec
      && hasInfix "-webhook-log /srv/other/events.jsonl" lensCustomExec
      && !builtins.elem "/var/lib/private/telnyx-webhooks:/var/lib/telephony/telnyx-webhooks-ro" (
        lensCustomUnit.serviceConfig.BindReadOnlyPaths or [ ]
      )
    then
      "PASS: lens source-access render (bridge bind + groups + arg rewrite + ACL ordering), dry-run purge, CSP env, freshness units with derived threshold; custom webhook paths pass through"
    else
      "FAIL: lens source-access/csp/freshness/retention render incomplete";

  # Fail-closed arms: freshness without a poller, and report-only CSP
  # without the nonce policy it switches, must both BLOCK the build.
  lensFreshnessNoPollerCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              {
                services.telephony.pbx-lens = {
                  enable = true;
                  pollEvery = null;
                  monitoring.freshness.enable = true;
                };
              }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: freshness without pollEvery is rejected at eval time (a poller-less gauge stays -1 forever)"
    else
      "FAIL: the freshness/pollEvery assertion no longer fires";

  lensCspOrphanReportOnlyCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              {
                services.telephony.pbx-lens = {
                  enable = true;
                  csp.reportOnly = true;
                };
              }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: csp.reportOnly without csp.nonce is rejected at eval time (no policy to switch)"
    else
      "FAIL: the csp reportOnly/nonce assertion no longer fires";

  # Push transports (webphone audit f12): ntfy url + fcm credentials
  # path render into settings.push (the token rides the env file), the
  # env renderer flips on for the ntfy token, unset transports render
  # NOTHING, and a token without its server is rejected at eval time.
  pushEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.webphone.push = {
          ntfy = {
            url = "https://ntfy.eval.test";
            tokenFile = "/run/secrets/ntfy-token";
          };
          fcm.credentialsFile = "/run/secrets/fcm-credentials.json";
        };
      }
    ];
  };
  pushSettings = pushEval.config.services.webphone.settings;
  pushBareSettings =
    (nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        telephonyModule
        (import ./tls-mode-host.nix)
        { }
      ];
    }).config.services.webphone.settings;
  pushNegativeCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              { services.telephony.webphone.push.ntfy.tokenFile = "/run/secrets/ntfy-token"; }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: push.ntfy.tokenFile without url is rejected at eval time"
    else
      "FAIL: the push token-without-server assertion no longer fires";
  pushCheck =
    if
      pushSettings ? push
      && pushSettings.push.ntfy.url == "https://ntfy.eval.test"
      && pushSettings.push.fcm.credentials_file == "/run/secrets/fcm-credentials.json"
      && !(pushSettings.push.ntfy ? token)
      && pushEval.config.systemd.services ? telephony-webphone-env
      && !(pushBareSettings ? push)
    then
      "PASS: push transports render (ntfy url + fcm credentials path in settings, token via env renderer, bare host grows no push key)"
    else
      "FAIL: push transport wiring incomplete";

  # Webphone metrics consumption (audit finding 6): the scrape arm
  # appends the webphone /metrics job to the shared pass-through list
  # (lens pattern), islandBeacon renders settings.metrics.island_beacon,
  # and a bare host grows neither.
  metricsEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.webphone = {
          monitoring.scrape.enable = true;
          metrics.islandBeacon = true;
        };
      }
    ];
  };
  metricsBareJobs =
    (nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        telephonyModule
        (import ./tls-mode-host.nix)
        { }
      ];
    }).config.services.telephony.monitoring.scrapeJobs;
  webphoneMetricsCheck =
    let
      jobs = metricsEval.config.services.telephony.monitoring.scrapeJobs;
      wp = builtins.filter (j: j.job_name or "" == "webphone") jobs;
    in
    if
      builtins.length wp == 1
      && (builtins.head wp).metrics_path == "/metrics"
      && builtins.elem "127.0.0.1:8080" (builtins.head wp).targets
      && metricsEval.config.services.webphone.settings.metrics.island_beacon == true
      && !(builtins.any (j: j.job_name or "" == "webphone") metricsBareJobs)
      && !(
        (nixpkgs.lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            telephonyModule
            (import ./tls-mode-host.nix)
            { }
          ];
        }).config.services.webphone.settings
          ? metrics
      )
    then
      "PASS: webphone /metrics scrape arm + island beacon render; bare host grows neither"
    else
      "FAIL: webphone metrics wiring incomplete";

  # ASR facade (audit finding 2, G1-gated enablement): the option
  # surface ships DARK (bare host grows no settings.asr); a local
  # whispercpp shape renders provider/url/model with the token on the
  # env lane; google renders the project anchor; a token without a
  # destination is rejected at eval time.
  asrEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.webphone.asr = {
          provider = "whispercpp";
          url = "http://127.0.0.1:9000";
          model = "Systran/faster-whisper-large-v3-turbo";
          tokenFile = "/run/secrets/webphone-asr-token";
        };
      }
    ];
  };
  asrBareSettings =
    (nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        telephonyModule
        (import ./tls-mode-host.nix)
        { }
      ];
    }).config.services.webphone.settings;
  asrNegativeCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              { services.telephony.webphone.asr.tokenFile = "/run/secrets/webphone-asr-token"; }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: asr.tokenFile without url/project is rejected at eval time"
    else
      "FAIL: the asr token-without-destination assertion no longer fires";
  asrCheck =
    let
      asrSettings = asrEval.config.services.webphone.settings.asr;
    in
    if
      asrSettings.provider == "whispercpp"
      && asrSettings.url == "http://127.0.0.1:9000"
      && asrSettings.model == "Systran/faster-whisper-large-v3-turbo"
      && !(asrSettings ? token)
      && asrEval.config.systemd.services ? telephony-webphone-env
      && !(asrBareSettings ? asr)
    then
      "PASS: asr facade renders (whispercpp url/model in settings, token on the env lane, bare host ships dark)"
    else
      "FAIL: asr facade wiring incomplete";

  # webphone system.db (the ONE journal world since 2.12.0) rides the
  # consistent-snapshot inventory beside webphone.db - upstream's backup
  # timer stages the snapshot dir; this arm pins the inventory side.
  webphoneSystemDbCheck =
    let
      ev =
        (nixpkgs.lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            telephonyModule
            (import ./tls-mode-host.nix)
            { }
          ];
        }).config.services.telephony.state.sqliteDatabases;
    in
    if
      builtins.elem "/var/lib/webphone/webphone.db" ev && builtins.elem "/var/lib/webphone/system.db" ev
    then
      "PASS: webphone system.db rides the sqlite inventory beside webphone.db (journal-world completeness)"
    else
      "FAIL: webphone system.db missing from state.sqliteDatabases";

  # Native phone API (webphone.phoneApi.enable): the webphone reads
  # FreeSWITCH's state itself, and the read path stands on its own. The
  # telephony-fs group, the ACL oneshot, the unit's read-only bind and
  # the password render belong to the phone API (a missing group or bind
  # costs the unit its start, a missing password file costs the app its
  # boot); with the phone API off none of that surface may appear
  # (smallest surface).
  phoneApiEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.webphone.phoneApi.enable = true;
      }
    ];
  };

  phoneApiCheck =
    let
      # The plain tls-mode host leaves webphone.phoneApi.enable at its
      # default (off): the off-arm of the same wiring.
      phoneApiOffSvc = tlsEvals.self-signed.config.systemd.services.webphone.serviceConfig;
      settings = builtins.toJSON phoneApiEval.config.services.webphone.settings;
    in
    if
      phoneApiEval.config.users.groups ? telephony-fs
      && phoneApiEval.config.systemd.services ? telephony-fs-state-acl
      && phoneApiEval.config.systemd.services ? telephony-esl-auth
      # Wants, not Requires: a failed render must leave the webphone's
      # own restart loop as the recovery path.
      && builtins.elem "webphone.service" phoneApiEval.config.systemd.services.telephony-esl-auth.wantedBy
      && phoneApiEval.config.systemd.services.telephony-esl-auth.requiredBy == [ ]
      && builtins.elem "telephony-fs" phoneApiEval.config.systemd.services.webphone.serviceConfig.SupplementaryGroups
      && builtins.elem "/var/lib/private/freeswitch:/var/lib/telephony/freeswitch-ro" phoneApiEval.config.systemd.services.webphone.serviceConfig.BindReadOnlyPaths
      &&
        phoneApiEval.config.services.webphone.settings.phone_api.esl_password_file
        == "/var/lib/telephony/esl-password"
      &&
        phoneApiEval.config.services.webphone.settings.phone_api.domain
        == phoneApiEval.config.services.telephony.domain
      && hasInfix "\"cdr_file\":\"/var/lib/telephony/freeswitch-ro/cdr-csv/Master.csv\"" settings
      && !(hasInfix "phone_api_url" settings)
      # Phone API off (and no lens health): no password render, no
      # phone_api block, and the webphone unit carries no telephony-fs
      # grant.
      && !(tlsEvals.self-signed.config.systemd.services ? telephony-esl-auth)
      && !(tlsEvals.self-signed.config.services.webphone.settings ? phone_api)
      && !builtins.elem "telephony-fs" (phoneApiOffSvc.SupplementaryGroups or [ ])
    then
      "PASS: the native phone API carries its own ACL group, read-only bind, settings and password render"
    else
      "FAIL: the native phone API's ACL group, read-only bind, settings or password render is missing, or leaked while the phone API is off";

  # services.telephony.pbx-lens.health + simulate: the health cards get
  # the stack's one rendered event-socket password as a credential, the
  # watched units (the shared fold plus the host's extras) and the TLS
  # certificate; the simulator gets the generated dialplan by default.
  # The password render exists for the lens ALONE here (the phone API is
  # off), so nothing may require it on the webphone's behalf; with
  # health off (lensEval) no credential and no health flag may appear.
  lensHealthEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          webphone.phoneApi.enable = false;
          pbx-lens = {
            enable = true;
            health.enable = true;
            health.extraUnits = [ "extra.service" ];
          };
        };
      }
    ];
  };

  lensHealthExecStart =
    let
      es = lensHealthEval.config.systemd.services.pbx-lens.serviceConfig.ExecStart;
    in
    if builtins.isList es then
      builtins.concatStringsSep " " (
        map (entry: if builtins.isList entry then builtins.concatStringsSep " " entry else entry) es
      )
    else
      es;
  lensHealthCheck =
    let
      lensSvc = lensHealthEval.config.systemd.services.pbx-lens;
      lensOff = lensEval.config.systemd.services.pbx-lens.serviceConfig;
      lensOffExecStart = builtins.toJSON lensOff.ExecStart;
    in
    if
      hasInfix "-esl-password-file \${CREDENTIALS_DIRECTORY}/esl-password" lensHealthExecStart
      && hasInfix "-units freeswitch.service,nginx.service,turnserver.service,extra.service" lensHealthExecStart
      && hasInfix "-tls-cert-file /var/lib/telephony/tls/cert.pem" lensHealthExecStart
      && hasInfix "-dialplan-dir /nix/store/" lensHealthExecStart
      && builtins.elem "esl-password:/var/lib/telephony/esl-password" lensSvc.serviceConfig.LoadCredential
      && builtins.elem "telephony-esl-auth.service" lensSvc.after
      && (lensSvc.serviceConfig.path or [ ]) != [ ]
      && lensHealthEval.config.systemd.services ? telephony-esl-auth
      && lensHealthEval.config.systemd.services.telephony-esl-auth.requiredBy == [ ]
      # Health only: nothing pulls the render except the default target
      # (the webphone does not read the file with the phone API off).
      && lensHealthEval.config.systemd.services.telephony-esl-auth.wantedBy == [ "multi-user.target" ]
      && !(builtins.any (cred: hasInfix "esl-password:" cred) (lensOff.LoadCredential or [ ]))
      && !(hasInfix "-esl-password-file" lensOffExecStart)
      && !(lensEval.config.systemd.services ? telephony-esl-auth)
    then
      "PASS: pbx-lens.health rides the shared password render, the shared watched units and the stack certificate; simulate is on by default"
    else
      "FAIL: pbx-lens.health or simulate is not wired as documented";

  # Native OIDC sign-in (pbx-lens -auth-oidc-*): a configured issuer must
  # render all five flags, keep the secret behind a systemd credential
  # (never an ExecStart literal), and carry the group gate.
  lensOidcEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.pbx-lens = {
          enable = true;
          auth = {
            enable = true;
            publicOrigin = "https://lens.eval.test";
            oidc = {
              issuer = "https://auth.eval.test";
              clientId = "pbx-history";
              clientSecretFile = builtins.toFile "oidc-client-secret" "eval-secret";
              redirectUrl = "https://lens.eval.test/auth/oauth/pocketid/callback";
              allowedGroups = [ "pbx-history" ];
            };
          };
        };
      }
    ];
  };

  lensOidcExecStart =
    let
      es = lensOidcEval.config.systemd.services.pbx-lens.serviceConfig.ExecStart;
    in
    if builtins.isList es then
      builtins.concatStringsSep " " (
        map (entry: if builtins.isList entry then builtins.concatStringsSep " " entry else entry) es
      )
    else
      es;

  lensOidcLoadCredential =
    let
      lc = lensOidcEval.config.systemd.services.pbx-lens.serviceConfig.LoadCredential;
      flat =
        if builtins.isList lc then
          builtins.concatStringsSep " " (
            map (entry: if builtins.isList entry then builtins.concatStringsSep " " entry else entry) lc
          )
        else
          lc;
    in
    flat;

  lensOidcCheck =
    if
      hasInfix "-auth-oidc-issuer https://auth.eval.test" lensOidcExecStart
      && hasInfix "-auth-oidc-client-id pbx-history" lensOidcExecStart
      && hasInfix "-auth-oidc-secret-file \${CREDENTIALS_DIRECTORY}/oidc-client-secret" lensOidcExecStart
      && hasInfix "-auth-oidc-redirect https://lens.eval.test/auth/oauth/pocketid/callback" lensOidcExecStart
      && hasInfix "-auth-oidc-group pbx-history" lensOidcExecStart
      && hasInfix "oidc-client-secret:" lensOidcLoadCredential
    then
      "PASS: lens auth.oidc wires all five -auth-oidc-* flags with the secret as a credential"
    else
      "FAIL: lens auth.oidc wiring incomplete (flags or credential)";

  # The OIDC lane rides the identity context: issuer without auth.enable
  # must BLOCK at eval (the button would mount against no session store).
  lensOidcNoAuthCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              {
                services.telephony.pbx-lens = {
                  enable = true;
                  auth.oidc.issuer = "https://auth.eval.test";
                };
              }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: auth.oidc.issuer without auth.enable is rejected at eval time"
    else
      "FAIL: the oidc/auth.enable assertion no longer fires";

  # The group gate is the security boundary: a configured issuer with an
  # EMPTY allowedGroups must BLOCK at eval (an empty list would disable
  # the check inside the binary).
  lensOidcEmptyGroupsCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              {
                services.telephony.pbx-lens = {
                  enable = true;
                  auth = {
                    enable = true;
                    publicOrigin = "https://lens.eval.test";
                    oidc = {
                      issuer = "https://auth.eval.test";
                      clientId = "pbx-history";
                      clientSecretFile = builtins.toFile "oidc-client-secret" "eval-secret";
                      redirectUrl = "https://lens.eval.test/auth/oauth/pocketid/callback";
                      allowedGroups = [ ];
                    };
                  };
                };
              }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: auth.oidc with empty allowedGroups is rejected at eval time"
    else
      "FAIL: the oidc allowedGroups assertion no longer fires";

  # Web edge = "external" (the nginx-exit foundations): renders NO nginx
  # vhost, forces no nginx, and emits the route table the host renders
  # its edge from. The minimal webphone host (no dashboard, no
  # messaging) carries the four always-on routes.
  webEdgeExternalEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          webphone.enable = true;
          web.edge = "external";
        };
      }
    ];
  };

  webEdgeExternalRoutes = webEdgeExternalEval.config.services.telephony.web.routes;

  webEdgeExternalCheck =
    if
      !(webEdgeExternalEval.config.services.nginx.virtualHosts ? "acme.test")
      && webEdgeExternalRoutes ? "/"
      && webEdgeExternalRoutes ? "/events"
      && webEdgeExternalRoutes ? "= /metrics"
      && webEdgeExternalRoutes ? "= /sip"
      && webEdgeExternalRoutes."/events".sse or false
      && webEdgeExternalRoutes."= /metrics".loopbackOnly or false
      && webEdgeExternalRoutes."= /sip".websockets or false
      && webEdgeExternalRoutes."= /sip".tlsSkipVerify or false
      && webEdgeExternalRoutes."= /sip".readTimeout or "" == "3600s"
    then
      "PASS: web.edge external renders no vhost and emits the core route table (sse/metrics fence/sip wss semantics intact)"
    else
      "FAIL: web.edge external wiring incomplete (vhost leaked or route table wrong)";

  # Lockstep: in nginx mode the SAME routes exist AND the vhost carries
  # a location per route key — the table and the vhost cannot drift.
  webEdgeNginxEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      { services.telephony.webphone.enable = true; }
    ];
  };

  webEdgeLockstepCheck =
    let
      routes = webEdgeNginxEval.config.services.telephony.web.routes;
      vhostLocs = webEdgeNginxEval.config.services.nginx.virtualHosts."acme.test".locations;
      routeKeys = builtins.attrNames routes;
      # NB: the dynamic hasAttr, never `?` — `vhostLocs ? k` would test
      # for an attribute literally named "k" (attrpath-identifier trap).
      missingLoc = builtins.filter (k: !builtins.hasAttr k vhostLocs) routeKeys;
    in
    if
      webEdgeNginxEval.config.services.nginx.virtualHosts ? "acme.test"
      && builtins.length routeKeys >= 4
      && missingLoc == [ ]
    then
      "PASS: nginx mode renders the vhost with a location for every route-table key (${toString (builtins.length routeKeys)} routes)"
    else
      "FAIL: route table / vhost lockstep broken (missing locations: ${toString missingLoc})";

  # Negative: external + tls acme without the host provisioning
  # security.acme.certs.<domain> must BLOCK at eval — the nginx
  # enableACME integration is what provisions the cert in nginx mode.
  webEdgeAcmeNegativeCheck =
    let
      probe =
        builtins.tryEval
          (nixpkgs.lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              telephonyModule
              (import ./tls-mode-host.nix)
              {
                services.telephony = {
                  webphone.enable = true;
                  web.edge = "external";
                  tls.mode = "acme";
                };
              }
            ];
          }).config.system.build.toplevel.drvPath;
    in
    if !probe.success then
      "PASS: web.edge external + tls acme without a host-provisioned cert is rejected at eval time"
    else
      "FAIL: the external/acme assertion no longer fires";

  # Text agent happy path: the loopback service renders all five
  # credentials (Gemini + prompt + shared secret + the bridge's gateway
  # secret + ESL), reaches the bridge JSONL through the module-owned
  # three-layer path (ro bind + telephony-fs + ACL ordering), keeps the
  # review API loopback-derived for the webphone auto-wire, and
  # registers its state for the stack backups. Bare textagent (without
  # the voice agent) must NOT claim the transcripts group.
  textagentEval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony = {
          messaging = {
            enable = true;
            did = "+15550100000";
            gatewaySecretFile = "/run/secrets/gw-secret";
            telnyxApiKeyFile = "/run/secrets/telnyx-key";
            webhookTokenFile = "/run/secrets/webhook-token";
          };
          textagent = {
            enable = true;
            apiKeyFile = "/run/secrets/gemini-key";
            systemPromptFile = "/run/secrets/textagent-prompt";
            sharedSecretFile = "/run/secrets/textagent-secret";
            ownerName = "Eval Owner";
            llmModel = "gemini-3.5-eval";
            llmFallbackModels = [ "gemini-3-flash-eval" ];
            llmAttemptTimeoutSeconds = 12;
            missedCall.enable = true;
            autopilot = {
              mode = "after-hours";
              confidenceThreshold = 75;
            };
            vipNumbers = [ "+15550109999" ];
          };
        };
      }
    ];
  };

  textagentUnit = textagentEval.config.systemd.services.telephony-textagent;

  textagentCheck =
    let
      creds = textagentUnit.serviceConfig.LoadCredential;
    in
    if
      textagentUnit.environment.HTTP_PORT == "8072"
      && textagentUnit.environment.TEXTAGENT_MODE == "after-hours"
      && textagentUnit.environment.GEMINI_LLM_MODEL == "gemini-3.5-eval"
      # The configured chain renders as one comma-separated env value
      # (the engine parses, dedupes and drops a primary repeat).
      && textagentUnit.environment.GEMINI_LLM_FALLBACKS == "gemini-3-flash-eval"
      && textagentUnit.environment.GEMINI_LLM_ATTEMPT_TIMEOUT == "12"
      && textagentUnit.environment.TEXTAGENT_CONFIDENCE_THRESHOLD == "75"
      && textagentUnit.environment.TEXTAGENT_OWNER_NAME == "Eval Owner"
      && textagentUnit.environment.TEXTAGENT_VIP == "+15550109999"
      && textagentUnit.environment.TEXTAGENT_MISSED_CALL == "1"
      &&
        textagentUnit.environment.TEXTAGENT_WEBHOOK_LOG
        == "/var/lib/telephony/telnyx-webhooks-ro/inbound.jsonl"
      && textagentUnit.environment.TEXTAGENT_BRIDGE_URL == "http://127.0.0.1:8069"
      && textagentUnit.environment.TEXTAGENT_OWN_DID == "+15550100000"
      # The tls-mode-host fixture uses the inline event-socket password,
      # so the ESL secret rides ESL_PASSWORD, not a fifth credential —
      # the four file-backed secrets are the deploy posture.
      && builtins.length creds == 4
      && builtins.any (c: builtins.match "shared_secret:.*" c != null) creds
      && builtins.any (c: builtins.match "gateway_secret:.*" c != null) creds
      && textagentUnit.environment.ESL_PASSWORD == "eval"
      && builtins.elem "telephony-fs" textagentUnit.serviceConfig.SupplementaryGroups
      && builtins.elem "/var/lib/private/telnyx-webhooks:/var/lib/telephony/telnyx-webhooks-ro" (
        textagentUnit.serviceConfig.BindReadOnlyPaths or [ ]
      )
      && builtins.elem "telephony-sms-store-acl.service" textagentUnit.after
      && textagentEval.config.systemd.services ? telephony-sms-store-acl
      && !builtins.elem "telephony" textagentUnit.serviceConfig.SupplementaryGroups
      # The PHYSICAL StateDirectory (DynamicUser state lives under
      # /var/lib/private; the public /var/lib/<name> is a symlink, and
      # restic archives a symlink as a link).
      && builtins.elem "/var/lib/private/telephony-textagent" textagentEval.config.services.telephony.state.paths
      # Webphone review surfaces auto-wire from the module (URL + the
      # SAME secret file the review API authenticates).
      && textagentEval.config.services.webphone.settings.textagent.url == "http://127.0.0.1:8072"
      &&
        textagentEval.config.services.webphone.settings.textagent.secret_file
        == "/run/secrets/textagent-secret"
    then
      "PASS: textagent service wiring (credentials, JSONL read path, webphone auto-wire, state registration)"
    else
      "FAIL: textagent service wiring incomplete";

  # OIDC/SSO login (Pocket ID): an oauth2-only deployment (passkey OFF)
  # must read the SHARED users map, emit the snake_case settings the app
  # consumes, resolve the extension's own passwordFile, and render the
  # DERIVED WebAuthn relying party under auth.passkey — the app folds
  # the shared map into its passkey shape and refuses the boot without
  # it (until 2026-11-21 this check pinned the subtree ABSENT, i.e. an
  # unbootable config as its PASS shape; the telephony-webphone-sso-only
  # suite's first run caught it). The identity DB joins the backup
  # inventory for the same reason: the layer is on.
  oauth2Eval = nixpkgs.lib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    modules = [
      telephonyModule
      (import ./tls-mode-host.nix)
      {
        services.telephony.webphone.oauth2 = {
          enable = true;
          issuer = "https://auth.example.org";
          clientSecretFile = "/run/secrets/webphone-oidc";
        };
        services.telephony.webphone.users = {
          "lars@example.com".extensions = [ "1000" ];
        };
      }
    ];
  };

  oauth2Settings = oauth2Eval.config.services.webphone.settings;

  oauth2Check =
    if
      (oauth2Settings.auth.oauth2 or { }) == {
        issuer = "https://auth.example.org";
        scopes = [
          "openid"
          "email"
          "profile"
        ];
        client_id = "webphone";
        client_secret_file = "/run/secrets/webphone-oidc";
        redirect_url = "https://acme.test/api/auth/oauth2/callback";
        # The in-app group allowlist rides along always; empty = the
        # app skips the check (default-off admission).
        allowed_groups = [ ];
      }
      && (oauth2Settings.auth.users or { }) ? "lars@example.com"
      && (oauth2Settings.auth.extension_password_files or { }) ? "1000"
      # EXACT equality: the SSO-only shape renders the relying party
      # and nothing else under passkey (users + password files ride the
      # shared auth.* keys), derived from the fixture's domain.
      &&
        (oauth2Settings.auth.passkey or { }) == {
          rp_id = "acme.test";
          rp_origins = [ "https://acme.test" ];
        }
      # The identity layer is ON in this shape, so its database must
      # ride the module's backup inventory.
      && builtins.elem "${oauth2Eval.config.services.webphone.dataDir}/usermgmt.db" oauth2Eval.config.services.telephony.state.sqliteDatabases
    then
      "PASS: oauth2 wiring (shared users map, snake_case settings, resolved password file, derived relying party, identity DB in the backup inventory)"
    else
      "FAIL: oauth2 wiring incomplete: ${builtins.toJSON (oauth2Settings.auth or { })}";

  # FreeSWITCH module-mirror drift: forcing this string resolves every
  # entry of modules/telephony/freeswitch-modules.nix (the ONE home
  # pbx.nix's override consumes) against nixpkgs' module universe. The
  # `modules` override replaces nixpkgs' default set wholesale, so an
  # upstream rename/removal would otherwise fail a freeswitch BUILD deep
  # inside a VM suite; here the stale entry fails the whole check at EVAL
  # in seconds as "attribute '<name>' missing at freeswitch-modules.nix:
  # <line>" — precise by construction, because Nix 2.34 routes
  # attribute-missing OUTSIDE tryEval (verified 2026-10-12: tryEval catches
  # throw, not attr-missing), so the error always names the file and line.
  # Forcing stays WHNF-level: map (m: m.path) touches the plain `path`
  # string of each module record and nothing deeper (`.inputs` would pull
  # package derivations and their stdenv bootstrap — a pure-eval stack
  # overflow, not a verdict).
  fsModuleMirrorNeedle =
    let
      # The PRISTINE nixpkgs set, not the flake's overlaid perSystem pkgs:
      # the universe is exactly what nixpkgs' own callPackage sees, and
      # the overlay chain can recurse under these fixed-point lookups.
      pristine = nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system};
      # Supply whatever the pinned modules.nix requires — the same
      # auto-fill callPackage performs inside nixpkgs — instead of
      # hand-listing its argument names (they drift across nixpkgs
      # bumps; an unknown name fails loudly right here).
      modulesExpr = import (pristine.path + "/pkgs/by-name/fr/freeswitch/modules.nix");
      universe = modulesExpr (
        builtins.mapAttrs (name: _: pristine.${name}) (builtins.functionArgs modulesExpr)
      );
    in
    builtins.concatStringsSep "," (
      map (m: m.path) (
        import ../modules/telephony/freeswitch-modules.nix {
          inherit (nixpkgs) lib;
          isLinux = true;
          mods = universe;
        }
      )
    );
in
{
  telephony-eval =
    pkgs.runCommand "telephony-eval"
      {
        meta.description = "Eval-only regressions: TLS modes evaluate; dial-string keeps runtime dial variables";
        # Forcing these derivation paths at flake-evaluation time is the
        # actual TLS-mode check: a module change that breaks any mode fails
        # here. They are plain strings, so nothing builds the full systems;
        # the context is discarded so `nix flake check --no-build` (and
        # --all-systems) does not demand the foreign-arch drvs be valid.
        toplevels = concatMapStringsSep " " (
          mode: builtins.unsafeDiscardStringContext tlsEvals.${mode}.config.system.build.toplevel.drvPath
        ) (builtins.attrNames tlsEvals);
        inherit goodNeedle badNeedle portCheck;
        inherit acmeRestart;
        inherit
          placeholderExpects
          candidateAclNeedle
          wssBindingNeedle
          internalXml
          negativeChecks
          typeChecks
          crmCheck
          webphoneLensCheck
          webphoneLensNegativeCheck
          turnFileCheck
          messagingCheck
          whatsappCheck
          whatsappNoopCheck
          messagingSignatureCheck
          messagingNoKeyCheck
          ringhookCheck
          csrfCheck
          identitiesCheck
          identityOwnerCheck
          identitiesAbsentCheck
          faxCheck
          agentCheck
          agentDepositCheck
          lensCheck
          recordingsDirCheck
          lensAuthCheck
          lensAuthNegativeCheck
          lensGrowCheck
          lensFreshnessNoPollerCheck
          lensCspOrphanReportOnlyCheck
          webphoneSystemDbCheck
          pushCheck
          pushNegativeCheck
          webphoneMetricsCheck
          asrCheck
          asrNegativeCheck
          lensOidcCheck
          phoneApiCheck
          lensHealthCheck
          lensOidcNoAuthCheck
          lensOidcEmptyGroupsCheck
          webEdgeExternalCheck
          webEdgeLockstepCheck
          webEdgeAcmeNegativeCheck
          textagentCheck
          oauth2Check
          fsModuleMirrorNeedle
          identityExtXml
          identityVarsNeedle
          identityCustomNeedle
          plainExtXml
          reservedHeaderCheck
          gatewayTokenCheck
          fromDomainOnlyXml
          fromUserOnlyXml
          quotaCheck
          ;
        xmls = mapAttrsToList (_: directoryXml) tlsEvals;
        inherit publicDialplanXml ringGroupDidToplevel;
        inherit ringhookToplevel;
        inherit agentDefaultXml agentPublicXml voicemailDomainRef;
        secretsDirXml = secretsXmls."directory/default.xml";
        secretsEsXml = secretsXmls."autoload_configs/event_socket.conf.xml";
        secretsExtXml = secretsXmls."sip_profiles/external.xml";
        inherit
          splitTrunkXml
          splitExtXml
          splitSofiaConf
          plainSofiaConf
          splitSecretsTrunkXml
          splitSecretsExtXml
          splitFirewallCheck
          ;
      }
      ''
        for xml in $xmls; do
          grep -F "$goodNeedle" "$xml" > /dev/null || {
            echo "FAIL: $xml: dial-string lost its single-dollar runtime dial variables"
            exit 1
          }
          if grep -F "$badNeedle" "$xml" > /dev/null; then
            echo "FAIL: $xml: dial-string uses the over-escaped pre-processor form"
            exit 1
          fi
        done
        case "$portCheck" in
          PASS*) ;;
          *) echo "$portCheck"; exit 1 ;;
        esac
        if [ "$acmeRestart" != "on-failure" ]; then
          echo "FAIL: acme order-renew unit lost Restart=on-failure (got: $acmeRestart)"
          exit 1
        fi
        # WebRTC lifelines: wss proxy hop + ICE candidate screening.
        for needle in "$wssBindingNeedle" "$candidateAclNeedle"; do
          grep -F "$needle" "$internalXml" > /dev/null || {
            echo "FAIL: internal profile lost: $needle"
            exit 1
          }
        done
        # One placeholder per configured *File option, substituted at start.
        while IFS=$'\t' read -r file needle count; do
          case "$file" in
            directory*) xml="$secretsDirXml" ;;
            *event_socket*) xml="$secretsEsXml" ;;
            *external*) xml="$secretsExtXml" ;;
          esac
          actual=$(grep -c -F "$needle" "$xml" || true)
          if [ "$actual" != "$count" ]; then
            echo "FAIL: $file: expected $count occurrence(s) of $needle, found $actual"
            exit 1
          fi
        done <<< "$placeholderExpects"
        # Split trunk profile: gateways moved to trunk.xml on the dedicated
        # port, external stays inbound-only, the ACL rides BOTH profiles,
        # the sofia include only exists in the split shape, and the gateway
        # password token followed the gateways into trunk.xml.
        grep -F 'gateway name="itsp"' "$splitTrunkXml" > /dev/null || {
          echo "FAIL: split trunk.xml lost the gateway"
          exit 1
        }
        grep -F '<param name="sip-port" value="5090"/>' "$splitTrunkXml" > /dev/null || {
          echo "FAIL: split trunk.xml lost the dedicated port"
          exit 1
        }
        for f in "$splitTrunkXml" "$splitExtXml"; do
          grep -F '<param name="apply-inbound-acl" value="trusted-itsp"/>' "$f" > /dev/null || {
            echo "FAIL: split profile lost the trusted-itsp ACL: $f"
            exit 1
          }
        done
        if grep -q 'gateway name=' "$splitExtXml"; then
          echo "FAIL: split external.xml still carries a gateway block"
          exit 1
        fi
        grep -F '../sip_profiles/trunk.xml' "$splitSofiaConf" > /dev/null || {
          echo "FAIL: split sofia.conf.xml lost the trunk include"
          exit 1
        }
        if grep -q 'trunk.xml' "$plainSofiaConf"; then
          echo "FAIL: default sofia.conf.xml includes trunk.xml it must not have"
          exit 1
        fi
        grep -F '@TELEPHONY_GW_ITSP_PASSWORD@' "$splitSecretsTrunkXml" > /dev/null || {
          echo "FAIL: split trunk.xml lost the gateway password token"
          exit 1
        }
        if grep -q '@TELEPHONY_GW_ITSP_PASSWORD@' "$splitSecretsExtXml"; then
          echo "FAIL: split external.xml still carries the gateway password token"
          exit 1
        fi
        case "$splitFirewallCheck" in
          PASS*) ;;
          *) echo "$splitFirewallCheck"; exit 1 ;;
        esac
        # Gateway INVITE identity (the Telnyx screening fix): the flag
        # renders the username header, extraInviteHeaders renders custom
        # headers, defaults render no variables block, conflicts block.
        grep -F "$identityVarsNeedle" "$identityExtXml" > /dev/null || {
          echo "FAIL: inviteIdentityHeader lost the X-Telnyx-Username gateway variable"
          exit 1
        }
        grep -F "$identityCustomNeedle" "$identityExtXml" > /dev/null || {
          echo "FAIL: extraInviteHeaders lost the custom gateway variable"
          exit 1
        }
        if grep -F "<variables>" "$plainExtXml" > /dev/null; then
          echo "FAIL: default gateway rendered a variables block it must not have"
          exit 1
        fi
        case "$reservedHeaderCheck" in
          PASS*) ;;
          *) echo "$reservedHeaderCheck"; exit 1 ;;
        esac
        # Gateway From overrides render independently (no coupling).
        grep -F '<param name="from-domain" value="from.example"/>' "$fromDomainOnlyXml" > /dev/null || {
          echo "FAIL: a lone gateway fromDomain was dropped from the profile"
          exit 1
        }
        if grep -F 'name="from-user"' "$fromDomainOnlyXml" > /dev/null; then
          echo "FAIL: fromDomain-only gateway rendered a from-user param"
          exit 1
        fi
        grep -F '<param name="from-user" value="caller"/>' "$fromUserOnlyXml" > /dev/null || {
          echo "FAIL: a lone gateway fromUser was dropped from the profile"
          exit 1
        }
        if grep -F 'name="from-domain"' "$fromUserOnlyXml" > /dev/null; then
          echo "FAIL: fromUser-only gateway rendered a from-domain param"
          exit 1
        fi
        case "$gatewayTokenCheck" in
          PASS*) ;;
          *) echo "$gatewayTokenCheck"; exit 1 ;;
        esac
        # Both-set secret pairs must be rejected (assertion fires + build blocks).
        if grep -q 'FAIL' <<< "$negativeChecks"; then
          echo "$negativeChecks"
          exit 1
        fi
        # Strict option types must refuse the invalid shapes.
        if grep -q 'FAIL' <<< "$typeChecks"; then
          echo "$typeChecks"
          exit 1
        fi
        case "$lensAuthNegativeCheck" in
          PASS*) ;;
          *) echo "$lensAuthNegativeCheck"; exit 1 ;;
        esac
        case "$lensOidcNoAuthCheck" in
          PASS*) ;;
          *) echo "$lensOidcNoAuthCheck"; exit 1 ;;
        esac
        case "$lensOidcEmptyGroupsCheck" in
          PASS*) ;;
          *) echo "$lensOidcEmptyGroupsCheck"; exit 1 ;;
        esac
        case "$webEdgeExternalCheck" in
          PASS*) ;;
          *) echo "$webEdgeExternalCheck"; exit 1 ;;
        esac
        case "$webEdgeLockstepCheck" in
          PASS*) ;;
          *) echo "$webEdgeLockstepCheck"; exit 1 ;;
        esac
        case "$webEdgeAcmeNegativeCheck" in
          PASS*) ;;
          *) echo "$webEdgeAcmeNegativeCheck"; exit 1 ;;
        esac
        # CRM + file-sourced TURN + messaging + whatsapp + identities + agent + lens wiring must land in the config.
        for check in "$crmCheck" "$webphoneLensCheck" "$webphoneLensNegativeCheck" "$turnFileCheck" "$messagingCheck" "$whatsappCheck" "$whatsappNoopCheck" "$messagingSignatureCheck" "$messagingNoKeyCheck" "$ringhookCheck" "$csrfCheck" "$identitiesCheck" "$identitiesAbsentCheck" "$faxCheck" "$agentCheck" "$agentDepositCheck" "$lensCheck" "$recordingsDirCheck" "$lensAuthCheck" "$lensOidcCheck" "$phoneApiCheck" "$lensHealthCheck" "$lensGrowCheck" "$lensFreshnessNoPollerCheck" "$lensCspOrphanReportOnlyCheck" "$webphoneSystemDbCheck" "$pushCheck" "$pushNegativeCheck" "$webphoneMetricsCheck" "$asrCheck" "$asrNegativeCheck" "$textagentCheck" "$oauth2Check" "$quotaCheck"; do
          case "$check" in
            PASS*) ;;
            *) echo "$check"; exit 1 ;;
          esac
        done
        # Module-mirror drift: the resolved path list (eval fails entirely
        # on a stale entry) must still carry mod_xml_curl — the module the
        # dynamic directory bridge is FOR.
        case "$fsModuleMirrorNeedle" in
          *xml_int/mod_xml_curl*) ;;
          *)
            echo "FAIL: freeswitch module mirror lost xml_int.curl (mod_xml_curl)"
            exit 1
            ;;
        esac
        # A DID routed to a ring group must render the public-context transfer.
        grep -F '<action application="transfer" data="2000 XML default"/>' "$publicDialplanXml" > /dev/null || {
          echo "FAIL: public dialplan lost the DID-to-ring-group transfer action"
          exit 1
        }
        # Agent dialplan: answer + record + park on the agent extension.
        for needle in 'expression="^9100$"' 'data="ai_agent=1"' 'application="park"' '_ai_agent.wav'; do
          grep -F "$needle" "$agentDefaultXml" > /dev/null || {
            echo "FAIL: default dialplan lost an agent needle: $needle"
            exit 1
          }
        done
        # The agent's voicemail deposit (agent.voicemailMember): ONE
        # internal extension in the default context that deposits into the
        # member's mailbox, shaped like every other fall-through; the
        # service env above carries its destination.
        for needle in 'name="ai_agent_voicemail"' 'expression="^voicemail_1001$"' "<action application=\"voicemail\" data=\"default $voicemailDomainRef 1001\"/>"; do
          grep -F "$needle" "$agentDefaultXml" > /dev/null || {
            echo "FAIL: default dialplan lost the agent voicemail deposit: $needle"
            exit 1
          }
        done
        # DID interception (the agent answers the DID, not the ring
        # group) plus the accountcode stamp that keeps the call visible
        # in the per-extension phone API.
        grep -F '<action application="transfer" data="9100 XML default"/>' "$agentPublicXml" > /dev/null || {
          echo "FAIL: public dialplan did not intercept the agent DID"
          exit 1
        }
        grep -F '<action application="set" data="accountcode=1001"/>' "$agentPublicXml" > /dev/null || {
          echo "FAIL: agent DID lost its accountcode stamp"
          exit 1
        }
        touch $out
      '';

  # Eval-time fail2ban-regex check: runs the REAL fail2ban-regex binary
  # over canned attack/benign log lines against the filters the module
  # ships. Guards the date-strip trap (nginx filter must not span the
  # [timestamp]) and the sofia line shape in seconds instead of a full
  # VM suite (tests/fail2ban.nix stays the end-to-end proof).
  telephony-failregex =
    pkgs.runCommand "telephony-failregex"
      {
        nativeBuildInputs = [ pkgs.fail2ban ];
        meta.description = "fail2ban-regex over canned lines: module filters still match attacks and spare benign lines";
        sipFilter = sipFilterText;
        nginxScannerFilter = nginxScannerFilterText;
      }
      ''
        set -eu
        dir="$(mktemp -d)"
        printf '%s\n' "$sipFilter" > "$dir/sip.conf"
        printf '%s\n' "$nginxScannerFilter" > "$dir/nginx-scanner.conf"

        # FreeSWITCH journal lines (source-verified sofia_reg.c shape):
        # two attacks (REGISTER + INVITE), one benign registration.
        cat > "$dir/sip.log" <<'LOGS'
        2026-09-29T12:00:00.000000 [WARNING] sofia_reg.c:1792 SIP auth failure (REGISTER) on sofia profile 'internal' for [1000@test] from ip 198.51.100.7
        2026-09-29T12:00:00.500000 [WARNING] sofia_reg.c:1792 SIP auth failure (INVITE) on sofia profile 'external' for [1001@test] from ip 198.51.100.7
        2026-09-29T12:00:01.000000 [NOTICE] sofia_reg.c:1757 Registering 1000@test from ip 198.51.100.7
        LOGS

        # nginx combined-format lines: two scanner probes, one 200 on a
        # scanner path (must NOT count), one benign 404 (must NOT count).
        cat > "$dir/nginx.log" <<'LOGS'
        198.51.100.8 - - [29/Sep/2026:12:00:00 +0000] "GET /wp-login.php HTTP/1.1" 404 153 "-" "curl/8.0"
        198.51.100.8 - - [29/Sep/2026:12:00:01 +0000] "POST /xmlrpc.php HTTP/1.1" 405 157 "-" "curl/8.0"
        198.51.100.8 - - [29/Sep/2026:12:00:02 +0000] "GET /wp-login.php HTTP/1.1" 200 153 "-" "curl/8.0"
        198.51.100.9 - - [29/Sep/2026:12:00:03 +0000] "GET /assets/app.js HTTP/1.1" 404 153 "-" "Mozilla/5.0"
        LOGS

        expect_lines() {
          log="$1"; filter="$2"; want="$3"
          got="$(fail2ban-regex "$dir/$log" "$dir/$filter" 2>&1 | grep -E '^Lines:' || true)"
          case "$got" in
            "Lines: $want") ;;
            *)
              echo "FAIL: $filter no longer matches the canned lines exactly."
              echo "  expected summary: Lines: $want"
              echo "  got: $got"
              fail2ban-regex "$dir/$log" "$dir/$filter" 2>&1 | sed 's/^/  /'
              exit 1
              ;;
          esac
        }

        expect_lines sip.log sip.conf "3 lines, 0 ignored, 2 matched, 1 missed"
        expect_lines nginx.log nginx-scanner.conf "4 lines, 0 ignored, 2 matched, 2 missed"
        touch "$out"
      '';
}
