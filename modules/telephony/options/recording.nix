# Interface of services.telephony: the recording options. Part of the
# options/ split (types and shared defaults live in types.nix; the
# wiring lives one level up, see default.nix).
{
  config,
  lib,
  pkgs,
  ...
}:

{
  options.services.telephony = {

    recording = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Record dialled calls (extensions and PSTN) as WAV under
          /var/lib/telephony/recordings. Both parties hear no announcement;
          check your local recording-consent law before enabling.
        '';
      };
      retentionDays = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 90;
        description = ''
          Days to keep recorded calls; a daily timer deletes WAV files
          older than this. null (default) keeps recordings forever.
          Requires recording.enable.
        '';
      };
      serve = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Serve recorded calls over HTTPS at https://<domain>/recordings/
            with an nginx directory listing, protected by HTTP basic auth.
            Recordings are personal data — basicAuthPasswordFile is
            required, and you should put TLS (see tls.mode = "acme") in
            front before exposing this beyond trusted networks.
          '';
        };
        basicAuthUser = lib.mkOption {
          type = lib.types.str;
          default = "admin";
          description = "Username for the /recordings/ basic-auth prompt.";
        };
        basicAuthPasswordFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/run/keys/recordings-password";
          description = ''
            Path to a file containing the basic-auth password (single
            line, no colon or newline). Read at boot by a oneshot unit
            that renders an htpasswd file nginx checks; point this at a
            runtime secret (e.g. sops/agenix-rendered), not a store path,
            to keep the password out of the world-readable store.
            Required when serve.enable is true and authMode is "basic".
          '';
        };
        authMode = lib.mkOption {
          type = lib.types.enum [
            "basic"
            "oidc"
          ];
          default = "basic";
          description = ''
            How the /recordings/ location authenticates. "basic"
            (default) is the shared htpasswd realm (basicAuthUser +
            basicAuthPasswordFile). "oidc" replaces the
            nginx directory listing with the telephony-recordings-view
            app, which owns its own OIDC login (PKCE + signed session
            cookies) and is proxied through nginx unauthenticated at
            the edge — no auth chain lives in nginx at all (the
            2026-10-28 native-OAuth directive). The "forwardAuth"
            delegate-to-an-external-gate mode was RETIRED with the
            oauth2-proxy gates (2026-10-29): its consumers all moved to
            "oidc".
          '';
        };
        oidc = {
          issuer = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "https://auth.example.com";
            description = ''
              OIDC issuer base URL (discovery rides
              &lt;issuer&gt;/.well-known/openid-configuration, lazily with
              a bounded timeout — a dead IdP costs a login, never the
              boot). Required when authMode = "oidc"; must be null
              otherwise.
            '';
          };
          port = lib.mkOption {
            type = lib.types.port;
            default = 8076;
            description = "Loopback port the recordings viewer binds; nginx proxies /recordings/ there.";
          };
          clientId = lib.mkOption {
            type = lib.types.str;
            default = "pbx-recordings";
            description = "OIDC client id at the IdP (confidential client).";
          };
          clientSecretFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Client secret file (runtime secret, LoadCredential'd;
              trailing newline tolerated — the app strips it). Required
              when authMode = "oidc"; must be null otherwise.
            '';
          };
          sessionSecretFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              HMAC key file signing the app's session cookies (runtime
              secret, LoadCredential'd; trailing newline tolerated).
              Required when authMode = "oidc"; must be null otherwise.
            '';
          };
          requiredGroup = lib.mkOption {
            type = lib.types.str;
            default = "pbx-recordings";
            description = "IdP group a login must carry (fail-closed at login time).";
          };
          redirectUrl = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "https://pbx.example.com/recordings/oidc/callback";
            description = ''
              Public callback URL registered at the IdP. Defaults to
              https://&lt;domain&gt;/recordings/oidc/callback.
            '';
          };
          egressCidrs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = lib.literalExpression ''[ "203.0.113.10/32" ]'';
            description = ''
              Extra IPAddressAllow entries for the viewer unit's OIDC
              egress (discovery, token exchange, userinfo). The unit
              otherwise allows loopback ONLY, so an issuer that resolves
              to anything else — e.g. a co-hosted IdP reached via the
              host's own public IP — is DROPPED by the unit firewall and
              every login fails with sso_error=discovery after the
              bounded timeout (found live 2026-10-28). List the issuer's
              address(es) here; re-pin on a server recreate that moves
              the public IP.
            '';
          };
        };
      };
    };
  };
}
