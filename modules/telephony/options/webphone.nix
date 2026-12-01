# Interface of services.telephony: the webphone options. Part of the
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
    webphoneAuthUserType
    contactType
    ;
in
{
  options.services.telephony = {

    webphone = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Run the webphone (v2 Go service from github:LarsArtmann/webphone,
          wired through its own services.webphone NixOS module) and serve it
          at https://<domain>/ behind the stack's nginx vhost. When the
          webphone misbehaves in the browser, the failure playbook and the
          raw wss probe live in docs/ops-runbook.md.
        '';
      };
      package = lib.mkOption {
        type = lib.types.package;
        description = ''
          Webphone package (the Go binary). The flake's
          nixosModules.telephony defaults this to its webphone input
          (github:LarsArtmann/webphone, the UI's dedicated repo);
          consumers importing the module directly must set it (and import
          the webphone repo's services.webphone module alongside — the
          stack's vhost proxies to that service).
        '';
      };
      phoneApi.enable = lib.mkEnableOption "the per-extension phone API (/phone-api: voicemail list/play/delete, call-detail history); the webphone service proxies the browser island's /phone-api calls to it with the signed-in extension's SIP credentials as Basic auth";

      dashboard = {
        enable = lib.mkEnableOption ''
          the webphone's go-health dashboard at /health (live check cards over
          SSE, trend, CSV export). The vhost location proxies it UNBUFFERED and
          fences it loopback-only (the old forwardAuth-gate fencing died with
          the gates, 2026-10-29). The app itself stays
          fail-closed: with this off, /health answers the styled 404
        '';
        title = lib.mkOption {
          type = lib.types.str;
          default = "PBX webphone";
          description = "Title rendered on the dashboard page.";
        };
      };

      contacts = lib.mkOption {
        type = lib.types.listOf contactType;
        default = [ ];
        example = [
          {
            name = "Support";
            number = "2000";
          }
        ];
        description = ''
          Shared contacts handed to the webphone (server config plus the
          runtime config.js) with click-to-dial. Personal contacts are
          kept per extension in the webphone's own store alongside these.
        '';
      };

      crm = {
        enable = lib.mkEnableOption "the Ledger CRM integration (panels resolve contact names from the CRM's machine API and the island logs finished calls there); read-only display enrichment — a dead CRM never breaks a page";

        url = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "http://127.0.0.1:8080";
          description = ''
            Base URL of the CRM machine API (absolute http(s) URL; the
            CRM mounts /api/* behind its API token). Required when
            crm.enable is set.
          '';
        };

        tokenFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/run/secrets/telephony-crm-token";
          description = ''
            Absolute path to a runtime file (sops-nix/agenix-rendered)
            containing the CRM bearer token (single line). Injected as
            WEBPHONE_CRM__TOKEN via the runtime-rendered webphone
            environment file, so the token never lands in the Nix store.
            Required when crm.enable is set.
          '';
        };

        caFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/etc/ssl/certs/crm-ca.pem";
          description = ''
            Optional PEM bundle with the CA that vouches for the CRM
            vhost's TLS chain, for a CRM behind a private CA the PBX
            host does not otherwise trust (issue #9: the dnsblockd CA
            on *.larsartmann.cloud). A plain host path, rendered as
            crm.ca_file in the webphone settings: a CA certificate is
            public material, so unlike the token it does not ride the
            env file. The app refuses the boot when the file is
            missing or holds no certificate.
          '';
        };
      };

      lens = {
        url = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "https://lens.example.org";
          description = ''
            Base URL of the pbx-lens deployment, rendered as lens.url in
            the webphone settings: the app arms read-only History-row
            deep links (a CDR row carrying a uuid links
            {url}/calls/freeswitch-cdr/{uuid}, opened in a new tab).
            Empty (the default) keeps the anchors off — the rendered
            config carries no lens key at all, byte-identical to a
            deployment that never heard of the lens. No secret rides
            this option (the lens is read-only and browser-facing), so
            unlike crm/push/asr it writes straight into settings rather
            than the env-file seam. The app validates the value at boot:
            absolute http(s), no embedded credentials, never a loopback
            host.
          '';
        };
      };

      push = {
        ntfy = {
          url = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "https://ntfy.example.com";
            description = ''
              ntfy push transport: the ntfy server base URL. Setting it
              enables the transport (upstream settings key
              push.ntfy.url) — missed-call and ring pushes then ride the
              user's subscribed topic on that server. The
              browser-facing /config.js grows NO key for this (the
              transport is fully server-side).
            '';
          };

          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/run/secrets/telephony-ntfy-token";
            description = ''
              Absolute path to a runtime file (sops-nix/agenix-rendered)
              containing the ntfy access token (single line). Injected as
              WEBPHONE_PUSH__NTFY__TOKEN via the runtime-rendered webphone
              environment file, so the token never lands in the Nix store.
              Optional (public topics need no token); requires
              push.ntfy.url — a token without its server is a half-wiring
              (fail-closed assertion).
            '';
          };
        };

        fcm = {
          credentialsFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/run/secrets/webphone-fcm-credentials.json";
            description = ''
              Firebase Cloud Messaging transport: absolute path to the
              service-account credentials JSON (upstream settings key
              push.fcm.credentials_file; the app reads the file at boot).
              The PATH is public material in the settings; the FILE is
              secret — stage it readable by the webphone service user
              only.
            '';
          };
        };
      };

      asr = {
        provider = lib.mkOption {
          type = lib.types.enum [
            "openai"
            "whispercpp"
            "google"
          ];
          default = "openai";
          description = ''
            Speech-to-text wire for live transcription (upstream
            settings.asr.provider, verified at b09f70c5):
            "openai" = any OpenAI-compatible /v1/audio/transcriptions
            server (Speaches, whisper.cpp's OpenAI facade), "whispercpp"
            = the native /inference endpoint, "google" = Cloud
            Speech-to-Text V2 (project-anchored, EU regional endpoint).
            LOCAL whisper.cpp on loopback is the privacy-preserving
            shape (asrLocality "local" on /config.js); the G1 owner
            decision (local vs none) gates ENABLING, not this option's
            existence.
          '';
        };

        url = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "http://127.0.0.1:9000";
          description = ''
            Provider base URL. ENABLES the openai/whispercpp wires (a
            URL alone is complete — a loopback whisper.cpp usually
            accepts anonymous requests; upstream enables on URL). null
            keeps the seam off on those wires.
          '';
        };

        tokenFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/run/secrets/webphone-asr-token";
          description = ''
            Runtime file with the provider credential (bearer on the
            openai/whispercpp wires, x-goog-api-key on google). Rides
            WEBPHONE_ASR__TOKEN via the boot-rendered env file, never
            the store. Optional by design; requires url or project (a
            credential with nowhere to send it is asserted away).
          '';
        };

        model = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Transcription model id (whisper-style on the openai wire, the V2 variant on google); null keeps the client default.";
        };

        project = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Google Cloud project id — ENABLES the google wire (the
            recognizer resource path anchor). Required to enable
            google; ignored elsewhere.
          '';
        };

        location = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Google region override (null keeps europe-west3, the EU-resident regional endpoint).";
        };

        language = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Google-wire fallback BCP-47 language for untagged requests (V2 has no auto-detect; null keeps de-DE).";
        };
      };

      metrics = {
        islandBeacon = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Enable the island latency beacon intake (upstream settings
            key metrics.island_beacon): the browser island's
            fire-and-forget beacons fold into the
            webphone_island_latency_seconds{interval,leg} histograms on
            /metrics. Pure observability — the intake drops malformed
            beacons silently by design (alerting ON the instrument would
            be the alarm-cries-wolf class), and off is byte-identical.
          '';
        };
      };

      monitoring.scrape.enable = lib.mkEnableOption ''
        the webphone Prometheus scrape target: /metrics on the app's
        loopback listener (request-duration histograms, response totals,
        in-flight and build-info gauges, plus the island latency
        histograms when metrics.islandBeacon is on). Appends a job to
        services.telephony.monitoring.scrapeJobs — the same pass-through
        list pbx-lens uses; a host-level Prometheus/Gatus consumes it.
      '';

      users = lib.mkOption {
        type = lib.types.attrsOf webphoneAuthUserType;
        default = { };
        example = {
          "lars@example.com".extensions = [ "1000" ];
        };
        description = ''
          The email → extension mapping behind EVERY passwordless login
          mode (passkey and OIDC/SSO): one operator edit governs both, so
          the two modes can never disagree about who may sign in as which
          extension. Keys are account emails (usermgmt ids for passkey,
          the IdP's verified address for OIDC).

          webphone.passkey.users remains supported as the historical
          home and defaults to this map; setting BOTH to different values
          is an eval error (one source of truth). Required non-empty when
          passkey.enable or oauth2.enable is set.
        '';
      };

      extensionPasswordFiles = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          "1000" = "/run/secrets/telephony_ext_1000";
        };
        description = ''
          Per-extension override for the SIP-directory password file a
          passwordless login sources server-side (single line, read per
          login, never cached; missing/empty fails CLOSED). Defaults to
          passkey.extensionPasswordFiles.<ext>, then to the extension's
          own services.telephony.extensions.<name>.passwordFile. Every
          mapped extension must resolve a file one way or the other
          (asserted).
        '';
      };

      oauth2 = {
        enable = lib.mkEnableOption ''
          OpenID Connect (SSO) login for the webphone: the login card gains
          a "Continue to Pocket ID" entry that runs the authorization-code
          + PKCE dance in the browser against oauth2.issuer; the server
          exchanges the code, verifies the ID token, maps the verified
          email through the SHARED users map and mints the same webphone
          session the passkey and extension logins mint (the SIP directory
          password is sourced server-side from its runtime file and still
          verified against the PBX). The extension login stays available —
          one disclosure away — so a dead IdP never locks the phone.

          IDENTITY LAYER: the app derives ONE passwordless identity
          layer from the shared users map (it folds auth.users into its
          passkey shape), so enabling SSO switches that layer on even
          with passkey.enable off. This facade therefore also renders
          the WebAuthn relying party derived from
          services.telephony.domain (passkey.rpId / passkey.rpOrigins
          pins win) — the app refuses the boot without it — and adds
          /var/lib/webphone/usermgmt.db to the module's backup state
          (state.sqliteDatabases): that database carries the durable
          auth-audit journal of every SSO login. The login page then
          offers the passkey ceremony beside the SSO door (the app
          wires both login lanes from the one layer).

          DELIBERATE FORK vs upstream's typed `services.webphone.oauth2.*`
          (shipped 2.10.0; parity-diffed 2026-11-14): this facade keeps
          the identity mapping (the SHARED auth.users map + per-extension
          password files, the same source passkey login reads), derives
          redirectUrl from the stack domain when unset, and fail-closes
          on half-configured pairs at eval time — none of which
          upstream's typed options carry. Consolidating onto the upstream
          seam would strand the one-source-of-truth identity map (the
          2026-10-25 auth-merge class), so the fork stands until upstream
          grows the mapping surface.
        '';

        issuer = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "https://auth.example.org";
          description = ''
            The provider's OIDC discovery base URL (bare https URL, no
            query/fragment: the ID token's issuer claim must equal it
            verbatim). Required when oauth2.enable is set.
          '';
        };

        clientId = lib.mkOption {
          type = lib.types.str;
          default = "webphone";
          example = "webphone";
          description = "Registered OIDC client id (the confidential client the provisioner creates).";
        };

        clientSecretFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/var/lib/telephony-secrets/webphone_oauth2_client_secret";
          description = ''
            Runtime file holding the client secret (single line, trimmed,
            read per login so rotation needs no restart). Required when
            oauth2.enable is set. The webphone service user must be able to
            read it (the hosts' secrets-perms heal unit grants
            640 root:webphone).
          '';
        };

        redirectUrl = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "https://pbx.example.org/api/auth/oauth2/callback";
          description = ''
            The registered callback, absolute. Defaults to
            https://<services.telephony.domain>/api/auth/oauth2/callback —
            the path the webphone serves. Must match the IdP registration
            verbatim or every login dies at the token exchange
            (invalid_redirect_uri).
          '';
        };

        scopes = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            "openid"
            "email"
            "profile"
          ];
          description = ''
            OIDC scopes. MUST include "openid" (without it the IdP returns
            no id_token); "email" is what the identity mapping consumes.
          '';
        };

        allowedGroups = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "pbx-phone" ];
          description = ''
            In-app IdP group allowlist for the webphone login. Empty (the
            default) disables the check — admission stays with the users
            mapping and the IdP-side client-group link. Non-empty, every
            SSO login must carry at least one of these groups in its
            token claims or it is denied (fail-closed: a token with no
            groups claim at all is denied too). This is a second gate on
            top of the IdP link, not a replacement.
          '';
        };
      };

      passkey = {
        enable = lib.mkEnableOption ''
          passkey (WebAuthn) login for the webphone: the embedded
          cqrs-htmx/usermgmt identity layer runs in-process (own
          usermgmt.db under /var/lib/webphone), the login card gains
          email + passkey next to the extension form (which stays —
          signing into a phone must never depend on more than FreeSWITCH
          and the webphone process), /healthz gains a userauth leg
          probing the identity store, and enrollment runs via the
          one-time CLI-minted links (see docs/ops-runbook.md "Passkey
          surfaces"). Off by default; zero config keeps the login card
          byte-identical.

          BACKUP COUPLING: enabling passkey here (or SSO — both arm
          the same identity layer, see oauth2.enable) also gates
          /var/lib/webphone/usermgmt.db into the module's backup state
          (state.sqliteDatabases). Wiring auth.passkey raw through
          services.webphone.settings does NOT — the identity store (and
          with it every enrolled passkey) would be in no backup. Use
          this wrapper, not the raw settings subtree.
        '';

        rpId = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "pbx.example.org";
          description = ''
            WebAuthn Relying Party ID: the host passkeys bind to.
            Defaults to the stack's vhost domain (services.telephony.domain);
            upstream validation requires it to equal the host of every
            rpOrigins entry (a mismatch binds passkeys the browser then
            refuses to use). The SSO lane arms the same identity layer,
            so the pin applies with passkey.enable off as well.
          '';
        };

        rpDisplayName = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "Acme PBX";
          description = ''
            Name the browser's passkey prompt shows for this relying
            party. null keeps the upstream default ("webphone").
          '';
        };

        rpOrigins = lib.mkOption {
          type = lib.types.nullOr (lib.types.listOf lib.types.str);
          default = null;
          example = [
            "https://pbx.example.org"
          ];
          description = ''
            Absolute origins (scheme://host) whose WebAuthn ceremonies
            are accepted — the same operator-declared shape as
            csrf.trustedOrigins, because the app behind a TLS proxy
            cannot derive its public origin itself. Defaults to
            [ "https://<domain>" ]. The SSO lane arms the same identity
            layer, so the pin applies with passkey.enable off as well.
          '';
        };

        users = lib.mkOption {
          type = lib.types.attrsOf webphoneAuthUserType;
          default = config.services.telephony.webphone.users;
          example = {
            "lars@example.com".extensions = [ "1000" ];
          };
          description = ''
            Email → extension mapping (the admin surface: changing it is
            a config edit, never a UI flow). Keys are usermgmt account
            emails; accounts register on first enrollment. Required
            non-empty when passkey.enable is set.

            HISTORICAL HOME: this defaults to the shared
            services.telephony.webphone.users map (which the OIDC login
            reads too). Set the mapping in ONE place — declaring both with
            different values is an eval error.
          '';
        };

        extensionPasswordFiles = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          example = {
            "1000" = "/run/secrets/telephony_ext_1000";
          };
          description = ''
            Per-extension override for the SIP-directory password file a
            passkey login sources server-side (single line, read per
            login, never cached; missing/empty fails CLOSED). Defaults
            to the mapped extension's own
            services.telephony.extensions.<name>.passwordFile — set
            entries here only for extensions defined with an inline
            password. Every mapped extension must resolve a file one way
            or the other (asserted), and the webphone service user must
            be able to read it (sops-nix owner/group).
          '';
        };
      };
    };

    turn = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run coturn for STUN/TURN and hand its servers to the webphone via config.js.";
      };
      authSecret = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          Shared secret for TURN REST-style credentials (coturn
          use-auth-secret). The webphone is served short-lived
          username/password pairs derived from this secret instead of a
          static credential; the secret itself never leaves the server.
          Set exactly one of authSecret/authSecretFile.
        '';
      };
      authSecretFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/secrets/telephony-turn";
        description = ''
          Absolute path to a runtime file (sops-nix/agenix-rendered)
          containing the TURN REST shared secret (single line). Replaces
          authSecret and feeds coturn via its native
          static-auth-secret-file, so the secret never lands in the Nix
          store. Required (in one of the two forms) when turn is enabled.
        '';
      };
      tls = {
        enable = lib.mkEnableOption "the TURN-over-TLS/DTLS listener (turns:)";
        port = lib.mkOption {
          type = lib.types.port;
          default = 5349;
          description = "TLS/DTLS listening port (opened in the firewall with openFirewall).";
        };
        certificate = lib.mkOption {
          type = lib.types.str;
          description = ''
            Path to the PEM certificate chain for the turns: listener.
            The file must be readable by the turnserver user (render
            ownership accordingly, like the coturn secret).
          '';
        };
        key = lib.mkOption {
          type = lib.types.str;
          description = "Path to the PEM private key for the turns: listener (turnserver-readable).";
        };
      };
    };

    tls = {
      mode = lib.mkOption {
        type = lib.types.enum [
          "self-signed"
          "manual"
          "acme"
        ];
        default = "self-signed";
        description = ''
          self-signed: generate a per-host throwaway certificate at runtime
          (browsers show a warning; fine for testing and LANs).
          manual: provide certificate and key paths, e.g. from security.acme.
          acme: obtain a real certificate via security.acme for the domain
          (requires tls.acmeEmail and a publicly reachable host); the same
          certificate is also provisioned to FreeSWITCH's SIP-over-TLS
          listener on 5061.
        '';
      };
      acmeEmail = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Account email for Let's Encrypt (required when tls.mode is acme).";
      };
      certificate = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to the TLS certificate when mode is manual.";
      };
      key = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to the TLS key when mode is manual.";
      };
    };

    web = {
      edge = lib.mkOption {
        type = lib.types.enum [
          "nginx"
          "external"
        ];
        default = "nginx";
        description = ''
          Which process terminates TLS and fronts the PBX domain.
          "nginx" (default): this module renders the full nginx vhost
          (the historical shape). "external": the module renders NO
          vhost and forces no nginx — the host owns the edge process
          and renders it from the emitted route table
          (services.telephony.web.routes, e.g. a caddy site).

          Zero auth logic rides either way: every surface owns its
          login natively, and the table is pure TLS+proxy+static
          routing. "external" asserts the fail-closed shape: authMode
          "oidc" on the recordings + operator surfaces (basic mode's
          htpasswd/alias chains are nginx-native), fail2ban.nginxScanner
          off (it reads nginx's combined-format access log), and the
          host provisioning security.acme.certs.&lt;domain&gt; itself —
          the nginx enableACME integration is what provisions the cert
          in "nginx" mode, while the module's telephony-fs-cert +
          renewal wiring keeps reading /var/lib/acme/&lt;domain&gt;
          unchanged either way.
        '';
      };

      routes = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        readOnly = true;
        description = ''
          The PBX-domain route table (read-only; populated when the
          webphone is enabled). Location-keyed — a "= " key prefix
          means exact-match, exactly the nginx convention the table
          mirrors — with typed routing semantics per entry: upstream,
          stripPrefix, redirectTo, sse, websockets, tlsSkipVerify,
          readTimeout, sendTimeout, loopbackOnly, clientAddressHeader,
          and contentSecurityPolicy. "nginx" mode renders the same table
          into its vhost; "external" mode emits ONLY the table and the
          host renders its edge from it (single source of routing
          truth). An entry with clientAddressHeader has the edge
          OVERWRITE that request header with the public client address
          (the bridge records it as an event's remote address); an
          external edge must render that the same way.
        '';
      };
    };
  };
}
