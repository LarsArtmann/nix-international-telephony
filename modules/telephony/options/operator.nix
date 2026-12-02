# Interface of services.telephony: the operator options. Part of the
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
    ;
in
{
  options.services.telephony = {

    operator.enable = lib.mkEnableOption "the operator web window: a read-only dashboard (CDR viewer, live health, dialplan simulator) served at /operator/ — it renders runtime state, it never mutates it";

    operator.port = lib.mkOption {
      type = lib.types.port;
      default = 8071;
      description = ''
        Loopback port of the operator API (the read-model behind /operator/
        and the webphone's /phone-api proxy; nginx upstreams and the app's
        phone_api_url follow it). Every other loopback listener of this
        module defaults to its own port; two enabled listeners on one port
        are refused by an assertion.
      '';
    };

    operator.apiUser = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      description = "Username for the /operator/ basic-auth prompt (shared realm with /recordings/).";
    };

    operator.apiPasswordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/secrets/telephony-operator-password";
      description = ''
        Path to a runtime file containing the operator basic-auth password
        (single line). Required when operator.enable is true and authMode
        is "basic"; rendered into the same htpasswd file /recordings/ uses,
        so both surfaces share one operator credential.
      '';
    };

    operator.authMode = lib.mkOption {
      type = lib.types.enum [
        "basic"
        "oidc"
      ];
      default = "basic";
      description = ''
        How the /operator/ and /operator-api/ locations authenticate.
        "basic" (default) is the shared htpasswd realm (apiUser +
        apiPasswordFile). "oidc" moves the login INTO
        the operator app (telephony-operator-api): nginx proxies both
        locations unauthenticated and the app answers unauthenticated
        API calls with 401 JSON and redirects browsers into its own
        OIDC dance (the 2026-10-28 native-OAuth directive). The
        "forwardAuth" delegate-to-an-external-gate mode was RETIRED
        with the oauth2-proxy gates (2026-10-29).
      '';
    };

    operator.oidc.issuer = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://auth.example.com";
      description = ''
        OIDC issuer base URL for the operator app's own login (lazy
        discovery with a bounded timeout — a dead IdP costs a login,
        never the boot). Required when authMode = "oidc"; must be null
        otherwise.
      '';
    };

    operator.oidc.clientId = lib.mkOption {
      type = lib.types.str;
      default = "pbx-operator";
      description = "OIDC client id at the IdP (confidential client).";
    };

    operator.oidc.clientSecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Client secret file (runtime secret, LoadCredential'd; trailing
        newline tolerated — the app strips it). Required when
        authMode = "oidc"; must be null otherwise.
      '';
    };

    operator.oidc.sessionSecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        HMAC key file signing the app's session cookies (runtime
        secret, LoadCredential'd; trailing newline tolerated).
        Required when authMode = "oidc"; must be null otherwise.
      '';
    };

    operator.oidc.requiredGroup = lib.mkOption {
      type = lib.types.str;
      default = "pbx-operator";
      description = "IdP group a login must carry (fail-closed at login time).";
    };

    operator.oidc.redirectUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://pbx.example.com/operator/oidc/callback";
      description = ''
        Public callback URL registered at the IdP. Defaults to
        https://&lt;domain&gt;/operator/oidc/callback.
      '';
    };

    operator.oidc.egressCidrs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = lib.literalExpression ''[ "203.0.113.10/32" ]'';
      description = ''
        Extra IPAddressAllow entries for the operator unit's OIDC
        egress (discovery, token exchange, userinfo). The unit otherwise
        allows loopback ONLY, so an issuer that resolves to anything
        else — e.g. a co-hosted IdP reached via the host's own public
        IP — is DROPPED by the unit firewall and every login fails
        with sso_error=discovery after the bounded timeout (found live
        2026-10-28). List the issuer's address(es) here; re-pin on a
        server recreate that moves the public IP.
      '';
    };

    operator.smsMessageStore = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = if cfg.messaging.enable then "/var/lib/telnyx-webhooks/inbound.jsonl" else null;
      defaultText = lib.literalExpression ''
        "/var/lib/telnyx-webhooks/inbound.jsonl" when messaging.enable
        is true, null otherwise
      '';
      example = "/var/lib/telnyx-webhooks/inbound.jsonl";
      description = ''
        Optional append-only JSONL file of SMS messages (one JSON object
        per line: received_at, from, to, body) shown in the operator
        window's SMS tab. The PBX never writes to it — point this at the
        store your SMS webhook receiver keeps (Telnyx delivers SMS via
        HTTP API, not the SIP trunk; see docs/decisions for the SMS lane
        rationale). The file must be readable by the telephony group.

        DERIVED DEFAULT: with the messaging bridge enabled and this
        option left unset, it defaults to the bridge's inbound JSONL and
        the module wires the operator's read access itself (read-only
        bind + telephony-fs group ACL — the DynamicUser-private parent
        dir is otherwise unwalkable for the operator's dynamic user). An
        explicitly set value is passed through as-is and the deployment
        owns its readability.
      '';
    };

    operator.streamTokenSecret = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Dedicated HMAC secret for the operator API's audio-stream tokens
        (voicemail playback URLs). Set this or streamTokenSecretFile to
        decouple stream tokens from the event-socket password; when both
        are left empty the module generates a fresh random secret on
        every boot (stream tokens are short-lived and the surfaces
        re-authenticate, so boot-time rotation is safe).
      '';
    };

    operator.streamTokenSecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/secrets/telephony-stream-token";
      description = ''
        Path to a runtime file containing the stream-token HMAC secret
        (single line); takes precedence over streamTokenSecret. At most
        one of the two may be set.
      '';
    };

    ringhook.enable = lib.mkEnableOption "the ring-while-closed hook shim: a loopback stdlib service that receives FreeSWITCH's mod_curl ring/end facts (POST /ring, compact JSON the dialplan renders with percent-encoded quotes) and forwards them Bearer-signed to the webphone /hooks/ring lane — the dialplan itself carries NO secret (the XML is store-rendered) and every well-formed fact answers 202 fire-and-forget, because the dialplan must never depend on push health";

    ringhook.port = lib.mkOption {
      type = lib.types.port;
      # 8073, not 8071: the operator API defaults to 8071 (operator.port)
      # and two loopback listeners on one port crash-loop the second to
      # start.
      default = 8073;
      description = ''
        Loopback port the shim listens on. FreeSWITCH's dialplan posts to
        it (the module derives the ringHookUrl from this port); nothing
        external needs to reach it.
      '';
    };

    ringhook.webphoneUrl = lib.mkOption {
      type = lib.types.str;
      default = shared.webphoneUpstream;
      description = "Base URL of the webphone service receiving the forwarded ring facts (/hooks/ring).";
    };

    ringhook.webhookSecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/webphone-gateway-secret";
      description = ''
        Runtime file containing the shared webphone webhook secret (single
        line) — the same value as webphone's
        WEBPHONE_GATEWAY__WEBHOOK_SECRET. Required when ringhook.enable is
        true; mounted via LoadCredential. Defaults to the messaging
        bridge's gatewaySecretFile when that lane is on (one secret, one
        home); set it explicitly when ringhook runs without messaging.
      '';
    };

    opsTools.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Put the operator tooling baseline on the host shell: system
        monitors (btop, htop), network and SIP diagnostics (dig,
        tcpdump, lsof), JSON and database inspection (jq, sqlite), an
        editor (vim), tmux and openssl. Also enables the flake nix CLI
        (nix-command + flakes) and pins the nixpkgs registry entry to
        the exact nixpkgs source this system was built from, so
        `nix run nixpkgs#<tool>` works on the host for ad-hoc tools.
        Disable for a truly minimal appliance image.
      '';
    };

    opsTools.embedNixpkgsRegistry = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Pin the nixpkgs flake-registry entry to the exact store source
        this system was evaluated from, so `nix run nixpkgs#<tool>`
        resolves purely locally on the host (no channels, no drift, no
        network). Cost: the nixpkgs SOURCE tree (~200 MiB) becomes part
        of the system closure via /etc/nix/registry.json. Disable to
        slim the closure — `nixpkgs` flake refs then FAIL on the host
        (the eager global registry download is disabled regardless, so
        nothing floats); the ops-runbook's `nixpkgs#` one-liners assume
        this stays on. Disabling also turns off nixpkgs' own
        nixpkgs.flake.setFlakeRegistry/setNixPath pins — without that
        the built-in default keeps the source in the closure no matter
        what this option says. Guarded by an eval-time assertion in
        both directions.
      '';
    };
  };
}
