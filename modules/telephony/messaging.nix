# services.telephony.messaging: the Telnyx messaging bridge.
#
# A loopback stdlib-Python service (telnyx-webhooks.py and its
# telnyx_bridge_* sibling modules, this directory)
# with three hats on one port:
#
#   1. Receiver: POST /telnyx/webhooks logs every Telnyx messaging event
#      as JSON lines (point operator.smsMessageStore at the JSONL to light
#      the operator SMS tab); GET /telnyx/webhooks/health and the
#      token-gated GET /telnyx/webhooks/recent expose liveness and a
#      no-SSH log reader.
#   2. Inbound bridge: message.received is normalized and forwarded to
#      the webphone POST /hooks/message (MMS media fetched, capped,
#      base64); the final delivery verdicts become POST
#      /hooks/message/status. A forwarding failure answers Telnyx 503 so
#      it retries; the event is logged either way. With
#      messaging.webhookPublicKeyFile set, only events carrying a valid
#      Telnyx Ed25519 signature are accepted (everything else is 403 and
#      never logged).
#   3. Outbound gateway: webphone's webhook gateway mode (settings.
#      gateway.mode = "webhook") posts multipart to /gateway/message,
#      which rides the Telnyx Messages API. Attachments are MMS: staged
#      under /mms-media/<token> (unguessable token + TLS is the access
#      control; nginx on this vhost serves them to Telnyx at send time)
#      and sent as Telnyx media_urls.
#
#      WhatsApp lane (messaging.whatsapp.enable): destinations typed as
#      whatsapp:+<E164> ride Telnyx's WhatsApp API instead — inbound
#      WhatsApp senders are tagged with the same prefix so webphone
#      threads key identically in both directions. Fails closed (502
#      with setup guidance) until whatsapp.dids names numbers that
#      completed the portal's embedded signup.
#
# Contracts are pinned by tests/test_telnyx_bridge.py (stdlib unittest);
# the signature gate's systemd and edge wiring by
# tests/messaging-signature.nix (VM).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.telephony;
  shared = import ./shared.nix { inherit config lib; };
  port = toString cfg.messaging.port;
  publicBaseUrl =
    if cfg.messaging.publicBaseUrl != "" then cfg.messaging.publicBaseUrl else "https://${cfg.domain}";
  # The voice-capable numbers a country rule may name: every gateway's
  # own DID and faxDid. The carrier refuses From-numbers outside the
  # account, so a rule pointing elsewhere is a send that always fails.
  faxFleetFroms =
    lib.optionals (cfg.messaging.fax.from != null) [ cfg.messaging.fax.from ]
    ++ lib.concatMap (gw: [ "+${gw.did}" ] ++ lib.optionals (gw.faxDid != null) [ "+${gw.faxDid}" ]) (
      builtins.attrValues cfg.gateways
    );
  # The bridge's entry plus the three modules it re-exports, in one
  # directory: the entry puts its own directory on sys.path, so the unit,
  # the stdlib suite and the signer load the same siblings the same way.
  bridgeLib = pkgs.runCommand "telephony-bridge-lib" { } ''
    mkdir -p $out
    for file in ${./telnyx-webhooks.py} ${./telnyx_bridge_tables.py} ${./telnyx_bridge_trust.py} ${./telnyx_bridge_payload.py}; do
      install -m 0555 $file $out/$(basename $file | cut -d- -f2-)
    done
  '';
in
{
  config = lib.mkMerge [
    {
      warnings =
        lib.optionals (cfg.messaging.whatsapp.enable && !cfg.messaging.enable) [
          "services.telephony.messaging.whatsapp.enable is true but messaging.enable is false — the WhatsApp lane is a silent no-op until messaging.enable is true."
        ]
        ++ lib.optionals (cfg.messaging.fax.enable && !cfg.messaging.enable) [
          "services.telephony.messaging.fax.enable is true but messaging.enable is false — the fax lane is a silent no-op until messaging.enable is true."
        ]
        ++
          lib.optionals (cfg.enable && cfg.messaging.enable && cfg.messaging.webhookPublicKeyFile == null)
            [
              "services.telephony.messaging.webhookPublicKeyFile is unset: POST /telnyx/webhooks accepts every caller that reaches it, so anyone can inject messages and statuses. Copy the account's Ed25519 public key from the Telnyx portal (Keys & Credentials → Public Key) into a file and point this option at it; the bridge then answers unsigned events 403."
            ];
    }
    (lib.mkIf (cfg.enable && cfg.messaging.enable) {
      assertions = [
        {
          assertion = cfg.webphone.enable;
          message = "services.telephony.messaging.enable requires webphone.enable (the bridge exists to serve webphone messaging).";
        }
        {
          assertion = cfg.messaging.did != null;
          message = "services.telephony.messaging.did must be set when messaging.enable is true (it is derived only when exactly one gateway is configured).";
        }
        {
          assertion = cfg.messaging.gatewaySecretFile != null;
          message = "services.telephony.messaging.gatewaySecretFile is required when messaging is enabled (webphone hooks fail closed without the secret).";
        }
        {
          assertion = cfg.messaging.telnyxApiKeyFile != null;
          message = "services.telephony.messaging.telnyxApiKeyFile is required when messaging is enabled (a PLACEHOLDER value fails outbound closed by design, but the file must exist or the unit cannot start).";
        }
        {
          assertion = cfg.messaging.webhookTokenFile != null;
          message = "services.telephony.messaging.webhookTokenFile is required when messaging is enabled (the /recent reader is token-gated).";
        }
        {
          assertion = !(cfg.messaging.whatsapp.enable && cfg.messaging.whatsapp.dids == [ ]);
          message = "services.telephony.messaging.whatsapp.dids must name at least one number when messaging.whatsapp.enable is true (numbers that completed Telnyx's WhatsApp embedded signup — portal: Messaging → WhatsApp).";
        }
        {
          assertion = builtins.all (from: builtins.elem from cfg.messaging.whatsapp.dids) (
            builtins.attrValues cfg.messaging.whatsapp.fromByCountry
          );
          message = "services.telephony.messaging.whatsapp.fromByCountry must map to numbers listed in messaging.whatsapp.dids (an unlisted number is not WhatsApp-registered).";
        }
        {
          assertion = !(cfg.messaging.fax.enable && cfg.messaging.fax.connectionId == "");
          message = "services.telephony.messaging.fax.connectionId must be set when messaging.fax.enable is true (the Telnyx connection id the fax API sends with — its outbound voice profile owns the destination allowlist).";
        }
        {
          assertion = !(cfg.messaging.fax.enable && cfg.messaging.fax.from == null);
          message = "services.telephony.messaging.fax.from must be set when messaging.fax.enable is true (an E.164 number, ideally the same number as the gateway's faxDid).";
        }
        {
          assertion = builtins.all (
            from: from == cfg.messaging.fax.from || builtins.elem from faxFleetFroms
          ) (builtins.attrValues cfg.messaging.fax.fromByCountry);
          message = "services.telephony.messaging.fax.fromByCountry must map to voice-capable numbers of this deployment (a gateway's did or faxDid, or messaging.fax.from) — the carrier refuses From-numbers outside the account.";
        }
        {
          # Parity with the app's own exactly-one-of secret-source
          # rejection (config.gateway_secret_sources): the bridge wires
          # webhook_secret_file below, so an inline webhook_secret must
          # fail at EVAL time, not at webphone boot.
          assertion = (config.services.webphone.settings.gateway.webhook_secret or "") == "";
          message = "services.webphone.settings.gateway.webhook_secret: the messaging bridge wires webhook_secret_file from services.telephony.messaging.gatewaySecretFile (one file, one secret — both sides read it). Set that option instead of an inline secret.";
        }
      ];

      # Outbound gateway auto-wire: with the bridge running, webphone's
      # webhook gateway mode needs no operator seam — mode, the loopback
      # URL (the app posts webhook_url + /message and + /fax) and the
      # SHARED secret file (the exact file the bridge authenticates
      # against) all derive from this module. mkDefault keeps explicit
      # operator overrides possible.
      services.webphone.settings.gateway = {
        mode = lib.mkDefault "webhook";
        webhook_url = lib.mkDefault "http://127.0.0.1:${port}/gateway";
        webhook_secret_file = lib.mkDefault cfg.messaging.gatewaySecretFile;
      };

      systemd.services.telnyx-webhooks = {
        description = "Telnyx messaging bridge: webhook receiver, webphone message bridge, outbound gateway";
        after = [
          "network.target"
          "webphone.service"
        ];
        wantedBy = [ "multi-user.target" ];
        # The bridge reads everything secret via $CREDENTIALS_DIRECTORY (systemd
        # reads the source files as root at start), so unlike services that
        # read the secrets directory directly it needs no supplementary
        # group. A missing source file fails the unit start — the placeholder
        # convention (file exists, PLACEHOLDER* content) keeps that honest.
        environment = {
          WEBPHONE_URL = cfg.messaging.webphoneUrl;
          SMS_TO_EXTENSION = cfg.messaging.ownerExtension;
          FROM_NUMBER = if cfg.messaging.did != null then cfg.messaging.did else "";
          WHATSAPP_FROM =
            if cfg.messaging.whatsapp.enable && cfg.messaging.whatsapp.dids != [ ] then
              builtins.head cfg.messaging.whatsapp.dids
            else
              "";
          # The full WhatsApp From set + the per-calling-code selection
          # (longest prefix wins), comma-joined: one env line, no secret.
          WHATSAPP_FROMS = lib.concatStringsSep "," cfg.messaging.whatsapp.dids;
          WHATSAPP_FROM_BY_COUNTRY = lib.concatStringsSep "," (
            lib.mapAttrsToList (code: from: "${code}=${from}") cfg.messaging.whatsapp.fromByCountry
          );
          FAX_CONNECTION_ID = if cfg.messaging.fax.enable then cfg.messaging.fax.connectionId else "";
          FAX_FROM_NUMBER =
            if cfg.messaging.fax.enable && cfg.messaging.fax.from != null then cfg.messaging.fax.from else "";
          # The per-calling-code fax From selection (longest prefix
          # wins), comma-joined: one env line, no secret. The module
          # assertion keeps every value inside the account, so the
          # bridge parses the shape and keeps all well-formed rules.
          FAX_FROM_BY_COUNTRY = lib.concatStringsSep "," (
            lib.mapAttrsToList (code: from: "${code}=${from}") cfg.messaging.fax.fromByCountry
          );
          PUBLIC_BASE_URL = publicBaseUrl;
          PORT = port;
        };
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 ${bridgeLib}/telnyx-webhooks.py";
          StateDirectory = "telnyx-webhooks";
          DynamicUser = true;
          # telnyx_public_key mounts only when the operator set it: absent
          # means signature verification is off (warned above), while a
          # file that is no usable key fails every delivery closed.
          LoadCredential = [
            "webphone_secret:${cfg.messaging.gatewaySecretFile}"
            "telnyx_key:${cfg.messaging.telnyxApiKeyFile}"
            "webhook_token:${cfg.messaging.webhookTokenFile}"
          ]
          ++ lib.optionals (cfg.messaging.webhookPublicKeyFile != null) [
            "telnyx_public_key:${cfg.messaging.webhookPublicKeyFile}"
          ];
          Restart = "on-failure";
          RestartSec = 5;
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
          ];
        };
      };

      # The receiver appends to inbound.jsonl forever (stdlib open, no
      # reopen logic), so rotation must use copytruncate: the writer's fd
      # keeps working across rotation (tiny loss window accepted; the
      # alternative is teaching the receiver inode-reopen). maxsize also
      # rotates early under webhook bursts so the JSONL cannot grow
      # unbounded between daily runs.
      services.logrotate = {
        enable = true;
        settings.telnyx-webhooks = {
          files = [ shared.messagingJsonlPath ];
          frequency = "daily";
          rotate = 14;
          compress = true;
          delaycompress = true;
          extraConfig = ''
            maxsize 50M
            copytruncate
            missingok
            notifempty
          '';
        };
      };
    })
  ];
}
