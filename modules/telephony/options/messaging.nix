# Interface of services.telephony: the messaging options. Part of the
# options/ split (types and shared defaults live in types.nix; the
# wiring lives one level up, see default.nix).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  types = import ./types.nix { inherit config lib pkgs; };
  inherit (types)
    cfg
    shared
    digitString
    e164
    ;
in
{
  options.services.telephony = {

    messaging.enable = lib.mkEnableOption "the Telnyx messaging bridge: a loopback stdlib service that receives Telnyx messaging webhooks (POST /telnyx/webhooks, logged as JSONL), forwards inbound SMS/MMS to the webphone /hooks/message endpoints and gates the webphone's outbound webhook gateway into the Telnyx Messages API (MMS media staged under /mms-media/ on this vhost)";

    messaging.did = lib.mkOption {
      # nullOr on purpose: an empty-string default failed this very type
      # the moment anything forced the value, so the curated assertion in
      # messaging.nix never got to speak.
      type = lib.types.nullOr e164;
      default =
        let
          configured = builtins.attrValues cfg.gateways;
        in
        if builtins.length configured == 1 then "+${(builtins.head configured).did}" else null;
      defaultText = lib.literalExpression ''
        "+''${did}" of the single configured gateway, if exactly one
      '';
      description = ''
        E.164 messaging DID used as the outbound CLI (Telnyx Messages API
        From-number). Defaults to the sole configured gateway's did with a
        leading plus; must be set explicitly when zero or multiple
        gateways are configured.
      '';
    };

    messaging.ownerExtension = lib.mkOption {
      type = digitString;
      default = "1000";
      description = ''
        Webphone extension that owns inbound SMS/MMS (the webphone
        Messages tab scopes by extension).
      '';
    };

    messaging.webphoneUrl = lib.mkOption {
      type = lib.types.str;
      default = shared.webphoneUpstream;
      description = "Base URL of the webphone service receiving forwarded messages.";
    };

    messaging.port = lib.mkOption {
      type = lib.types.port;
      default = 8069;
      description = ''
        Loopback port the bridge listens on. Must match the port inside
        services.webphone.settings.gateway.webhook_url — webphone posts
        outbound messages to that URL's /gateway path.
      '';
    };

    messaging.publicBaseUrl = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Public origin Telnyx fetches outbound MMS media from (the bridge
        stages media behind unguessable tokens served at /mms-media/ on
        this vhost). Empty derives https://<domain>.
      '';
    };

    messaging.gatewaySecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/webphone-gateway-secret";
      description = ''
        Runtime file containing the shared webphone gateway webhook secret
        (single line) — the same value as webphone's
        WEBPHONE_GATEWAY__WEBHOOK_SECRET. Required when messaging.enable
        is true; mounted via LoadCredential.
      '';
    };

    messaging.telnyxApiKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/telnyx-api-key";
      description = ''
        Runtime file containing the Telnyx V2 API key (single line). A
        PLACEHOLDER* value counts as absent and outbound fails closed with
        an actionable 503 — but the file must exist. Required when
        messaging.enable is true; mounted via LoadCredential.
      '';
    };

    messaging.webhookTokenFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/telephony-webhook-token";
      description = ''
        Runtime file containing the bearer token gating GET
        /telnyx/webhooks/recent (the no-SSH webhook-log reader behind
        nginx TLS). Required when messaging.enable is true; mounted via
        LoadCredential.
      '';
    };

    messaging.webhookPublicKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/telnyx-public-key";
      description = ''
        Runtime file holding the account's Ed25519 PUBLIC key from the
        Telnyx portal (Keys & Credentials → Public Key), as raw base64 or
        hex, a DER-wrapped base64 blob, or PEM; mounted via
        LoadCredential. Set it and POST /telnyx/webhooks accepts an event
        only when its telnyx-signature-ed25519 header verifies over
        ''${telnyx-timestamp}|''${raw body} with a timestamp inside five
        minutes; anything else answers 403 and is not logged. A file that
        is no usable key fails every delivery closed (503) until it is
        fixed. Unset, the receiver trusts every caller that reaches it
        (the module warns): set it on every deployment that faces the
        internet.
      '';
    };

    messaging.whatsapp.enable = lib.mkEnableOption "the WhatsApp lane of the messaging bridge (requires messaging.enable): whatsapp:+E164 destinations (and inbound WhatsApp messages) ride the Telnyx WhatsApp API (POST /v2/messages/whatsapp) instead of SMS — free-form text and one medium per message inside the 24-hour customer-service window; template sends stay portal-side";

    messaging.whatsapp.dids = lib.mkOption {
      type = lib.types.listOf e164;
      default = [ ];
      example = [
        "+15550100001"
        "+496920085788"
      ];
      description = ''
        E.164 numbers registered for WhatsApp Business — the WhatsApp
        API From-numbers. Every one must have completed Telnyx's
        embedded signup (portal: Messaging → WhatsApp); voice-call
        verification is the reliable path for virtual/DID numbers, Meta
        rates SMS OTP delivery to them "Not Recommended". Required
        non-empty when messaging.whatsapp.enable is true. The FIRST
        entry is the default From (a destination no fromByCountry rule
        matches); SMS and WhatsApp may share a number. An unverified
        number is never defaulted silently: the carrier refuses its
        sends.
      '';
    };

    messaging.whatsapp.fromByCountry = lib.mkOption {
      type = lib.types.attrsOf e164;
      default = { };
      example = {
        "+49" = "+496920085788";
        "+44" = "+443301901388";
      };
      description = ''
        Destination calling-code → WhatsApp From-number, longest prefix
        wins (a +49 destination answers from the German DID). Every
        value must be one of messaging.whatsapp.dids. An inbound
        customer thread always replies from the number the customer
        wrote to, whatever this map says.
      '';
    };

    messaging.fax.enable = lib.mkEnableOption "the outbound fax lane of the messaging bridge (requires messaging.enable): webphone's /gateway/fax posts the fax PDF straight through to the Telnyx Programmable Fax API (POST /v2/faxes, multipart contents — the API accepts the document itself, no media staging), answered with the fax id as provider_ref; the final webhooks fax.delivered/fax.failed forward to webphone /hooks/fax/status as transmitted/failed verdicts (intermediate fax.* events stay log-only, and the per-fax webhook_url override pins status delivery to this stack's receiver regardless of portal-side fax application wiring)";

    messaging.fax.connectionId = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Telnyx connection id the outbound fax lane sends with
        (SendFaxRequest.connection_id). The connection's outbound voice
        profile governs the destination allowlist (D13 country
        restrictions apply to faxes exactly as to calls). Required when
        messaging.fax.enable is true.
      '';
    };

    messaging.fax.from = lib.mkOption {
      type = lib.types.nullOr e164;
      default = null;
      example = "+15550100001";
      description = ''
        E.164 number outbound faxes present as (SendFaxRequest.from).
        A number with the fax feature is the safe choice — pair it with
        the same number's gateway faxDid so inbound and outbound fax
        identity is one number. Required when messaging.fax.enable is
        true; never defaulted silently. This is the DEFAULT identity:
        destinations no fromByCountry rule matches present it.
      '';
    };

    messaging.fax.fromByCountry = lib.mkOption {
      type = lib.types.attrsOf e164;
      default = { };
      example = {
        "+49" = "+496920085788";
        "+48" = "+48223106988";
      };
      description = ''
        Destination calling-code → outbound fax From-number, longest
        prefix wins (a +49 destination faxes from the German DID).
        Every value must be a voice-capable number of this deployment
        (a gateway's did or faxDid, or messaging.fax.from itself) — the
        carrier refuses From-numbers outside the account. Unmatched
        destinations present messaging.fax.from.
      '';
    };
  };
}
