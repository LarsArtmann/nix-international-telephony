# services.telephony: a batteries-included open-source PBX stack.
#
# Wires together:
#   * FreeSWITCH (upstream services.freeswitch + generated XML config)
#   * the webphone service (v2 Go binary via the webphone repo's
#     services.webphone module) behind an nginx TLS vhost that proxies
#     wss://<host>/sip to FreeSWITCH's loopback WebSocket listener
#   * coturn (STUN/TURN) for WebRTC media traversal behind NAT
#   * call recording, voicemail, ring groups and an ITSP gateway for
#     international calling, all declared as Nix options
#
# Layout:
#   options.nix     — the option interface (types + services.telephony options)
#   pbx.nix         — FreeSWITCH service wiring, recordings, SIP TLS
#   web.nix         — nginx vhost + webphone service wiring, web TLS, config.js rendering
#   edge.nix        — coturn and firewall exposure
#   resilience.nix  — restic backups + OnFailure webhook alerting
#   monitoring.nix  — health-check timer (sofia profiles, gateway REG)
#   security.nix    — fail2ban SIP jail
#   ops.nix         — operator shell tooling + flake nix CLI
#   messaging.nix   — Telnyx messaging bridge (receiver + webphone bridge + outbound gateway)
#   ring.nix        — ring-while-closed hook shim (dialplan ring facts -> webphone /hooks/ring)
#   textagent.nix   — supervised text-message agent (drafts + review API + autopilot)
#   agent.nix       — Gemini AI voice agent (event-socket call loop)
#   lens.nix        — pbx-lens call-history index (read-only UI, poll/backup/purge timers)
#   shared.nix      — derived values shared across the wiring parts
{
  config,
  lib,
  ...
}:

let
  cfg = config.services.telephony;
  shared = import ./shared.nix { inherit config lib; };
  inherit (shared)
    allNumbers
    allGateways
    exactlyOneSecret
    fsPlaceholder
    gatewaysForFs
    operatorPort
    webphoneAuthPasswordFiles
    webphoneAuthUsers
    webphoneOAuth2
    webphonePasskey
    webphoneIdentityOn
    webphoneRelyingParty
    ;
  # Every configured fax DID (nulls dropped); named here so both the
  # assertion and its message read one value.
  configuredFaxDids = lib.filter (did: did != null) (
    lib.mapAttrsToList (_: gateway: gateway.faxDid) allGateways
  );
  # Every loopback HTTP listener the enabled features bring up. Named
  # here so the port-uniqueness assertion and its message read one value.
  loopbackListeners =
    lib.optional (cfg.operator.enable || cfg.webphone.phoneApi.enable) operatorPort
    ++ lib.optional (cfg.directory.mode == "xml_curl") cfg.directory.bridge.port
    ++ lib.optional cfg.ringhook.enable cfg.ringhook.port
    ++ lib.optional cfg.agent.enable cfg.agent.httpPort
    ++ lib.optional cfg.textagent.enable cfg.textagent.httpPort
    ++ lib.optional (
      cfg.recording.serve.enable && cfg.recording.serve.authMode == "oidc"
    ) cfg.recording.serve.oidc.port
    ++ lib.optional cfg.messaging.enable cfg.messaging.port;
in
{
  imports = [
    ./options.nix
    ./pbx.nix
    ./fax-feed.nix
    ./messaging.nix
    ./ring.nix
    ./textagent.nix
    ./agent.nix
    ./lens.nix
    ./monitoring.nix
    ./security.nix
    ./web.nix
    ./edge.nix
    ./resilience.nix
    ./ops.nix
  ];

  config = lib.mkIf cfg.enable {
    # Derived state knowledge (services.telephony.state.*): the module
    # owns these paths; backup tooling consumes them instead of
    # hardcoding them. Every entry is the PHYSICAL path: the public
    # /var/lib/<name> names of DynamicUser StateDirectories are symlinks
    # into /var/lib/private, and restic archives a symlink as a link.
    # The options are readOnly: append inside this one definition.
    services.telephony.state = {
      # The webphone entry is upstream's ONLINE snapshot dir
      # (/var/lib/webphone-backup, written by the webphone-backup
      # timer: sqlite .backup + blob rsync), not the live state tree —
      # a plain copy of the live webphone.db can tear mid-transaction.
      paths = [
        "/var/lib/telephony/recordings"
        # mod_voicemail's message WAVs and recorded greetings (the
        # voicemail_default.db index is backed up separately below, but
        # the audio payloads it points at live here — without this dir
        # a restored DB would index files that no longer exist).
        "/var/lib/private/freeswitch/storage"
      ]
      ++ lib.optional cfg.cdr.enable "/var/lib/private/freeswitch/cdr-csv"
      # The bridge's inbound JSONL (the only copy of every received
      # SMS/MMS) and the text agent's state live under the units'
      # private StateDirectories.
      ++ lib.optional cfg.messaging.enable "/var/lib/private/telnyx-webhooks"
      ++ lib.optional cfg.textagent.enable "/var/lib/private/telephony-textagent"
      ++ lib.optional cfg.webphone.enable config.services.webphone.backup.destDir
      ++ lib.optional cfg.pbx-lens.enable "${cfg.pbx-lens.stateDir}/backups";
      sqliteDatabases = [
        "/var/lib/private/freeswitch/db/voicemail_default.db"
      ]
      ++ lib.optional cfg.webphone.enable "${config.services.webphone.dataDir}/webphone.db"
      # system.db is the ONE journal world since webphone 2.12.0 (the
      # P7 unification; readmodels.db is retired): enroll tokens, the
      # dedup window, every event-sourced seam. Upstream's
      # webphone-backup timer already stages it into the online
      # snapshot dir registered in state.paths (upstream A07), so the
      # restic lane covers it — this registration keeps the consistent-
      # snapshot INVENTORY complete for host-side sqlite tooling, next
      # to webphone.db and usermgmt.db which ride the same both-lanes
      # posture.
      ++ lib.optional cfg.webphone.enable "${config.services.webphone.dataDir}/system.db"
      # The identity layer's own database — passkey credentials (losing
      # it bricks every enrolled passkey, re-enrollment needed) and the
      # durable auth-audit journal of every passwordless login — rides
      # the same consistent-snapshot backup as webphone.db whenever the
      # layer is on: passkey OR SSO (the shared users map arms it for
      # both, see shared.nix webphoneIdentityOn).
      ++ lib.optional (
        cfg.webphone.enable && webphoneIdentityOn
      ) "${config.services.webphone.dataDir}/usermgmt.db"
      # The pbx-lens index is disposable (re-derivable from the sources),
      # but a consistent snapshot still beats a full re-derive.
      ++ lib.optional cfg.pbx-lens.enable "${cfg.pbx-lens.stateDir}/index.db"
      # The identity DB is the opposite: accounts, passkeys, and sessions
      # are event-sourced state nothing can re-derive — losing it bricks
      # every enrolled passkey and the operator login itself.
      ++ lib.optional (
        cfg.pbx-lens.enable && cfg.pbx-lens.auth.enable
      ) "${cfg.pbx-lens.stateDir}/identity.db";
      messagingMediaDir = "/var/lib/private/telnyx-webhooks/media";
    };

    assertions = [
      # Secret-bearing options come in plain/File pairs; exactly one of
      # each pair must be set so neither "secret in the store" nor
      # "placeholder with nothing behind it" can happen silently.
      {
        assertion = exactlyOneSecret cfg.eventSocketPassword cfg.eventSocketPasswordFile;
        message = "services.telephony: set exactly one of eventSocketPassword or eventSocketPasswordFile.";
      }
      {
        # Fail-closed dynamic directory: xml_curl mode without a secret
        # would boot a bridge whose gate is down (every lookup falls
        # through to static, silently defeating revocation) and a
        # FreeSWITCH binding that can never authenticate.
        assertion = cfg.directory.mode != "xml_curl" || cfg.directory.bridge.secretFile != null;
        message = ''
          services.telephony.directory: mode "xml_curl" requires
          directory.bridge.secretFile — the runtime file carrying the SIP
          credential-derivation secret (the same value webphone runs
          under; the module wires it into
          services.webphone.settings.sip.credential_secret_file).
        '';
      }
      {
        assertion = cfg.extensions != { };
        message = "services.telephony.extensions must define at least one extension.";
      }
      {
        assertion = builtins.all (name: builtins.match "[0-9]{2,7}" name != null) (
          builtins.attrNames cfg.extensions
        );
        message = "services.telephony.extensions: every extension number is 2 to 7 digits; offending names: ${
          builtins.concatStringsSep ", " (
            builtins.filter (name: builtins.match "[0-9]{2,7}" name == null) (
              builtins.attrNames cfg.extensions
            )
          )
        }";
      }
      {
        assertion = lib.all (ext: exactlyOneSecret ext.password ext.passwordFile) (
          builtins.attrValues cfg.extensions
        );
        message = "services.telephony.extensions: each extension must set exactly one of password or passwordFile.";
      }
      {
        assertion = lib.all (gw: exactlyOneSecret gw.password gw.passwordFile) (
          builtins.attrValues allGateways
        );
        message = "services.telephony.gateways: each gateway must set exactly one of password or passwordFile.";
      }
      {
        # One placeholder token per gateway: the runtime splice replaces
        # tokens by name, so two names that normalize to the same token
        # (a-b vs a_b, a vs A) would hand one gateway's password to the
        # other.
        assertion =
          let
            tokens = lib.mapAttrsToList (name: _: fsPlaceholder.gatewayPassword name) gatewaysForFs;
          in
          lib.length (lib.unique tokens) == lib.length tokens;
        message = "services.telephony.gateways: names must stay distinct after placeholder normalization (dash, underscore and letter case collapse); rename the colliding gateways.";
      }
      {
        # Every module-owned HTTP listener binds 127.0.0.1: two of them on
        # one port crash-loop the second to start ("Address already in
        # use"). The ringhook and directory-bridge defaults shared the
        # operator API's port until 2026-11-27.
        assertion = lib.length (lib.unique loopbackListeners) == lib.length loopbackListeners;
        message = "services.telephony: two enabled loopback services share a port (listeners: ${toString loopbackListeners}). Give each its own: operator API ${toString operatorPort}, directory.bridge.port, ringhook.port, agent.httpPort, textagent.httpPort, recording.serve.oidc.port, messaging.port.";
      }
      {
        # The trunk profile must not shadow the module's own SIP ports:
        # a collision would make two sofia profiles fight for one socket
        # (the second profile's start fails and the whole trunk lane
        # never comes up).
        assertion =
          cfg.trunkProfilePort == null
          || !(builtins.elem cfg.trunkProfilePort [
            5060
            5061
            5080
          ]);
        message = "services.telephony.trunkProfilePort must not collide with the module's own SIP ports (5060 internal, 5061 internal TLS, 5080 external).";
      }
      {
        # trusted-itsp is the only acl.conf.xml list the module emits, and
        # it only exists when allowedCidrs is non-empty; anything else left
        # gw-auth-acl pointing at a list that does not exist (every
        # challenge would then be rejected).
        assertion = lib.all (
          gw: gw.gwAuthAcl == null || (gw.gwAuthAcl == "trusted-itsp" && gw.allowedCidrs != [ ])
        ) (builtins.attrValues allGateways);
        message = "services.telephony.gateways: gwAuthAcl must be \"trusted-itsp\" and requires allowedCidrs to populate that list.";
      }
      {
        # inviteIdentityHeader owns X-Telnyx-Username: it derives the value
        # from the gateway's own username so the header can never drift from
        # the digest credentials. A manual entry of the same header would
        # leave the identity ambiguous (two writers, one header).
        assertion = lib.all (
          gw: !(gw.inviteIdentityHeader && gw.extraInviteHeaders ? "X-Telnyx-Username")
        ) (builtins.attrValues allGateways);
        message = "services.telephony.gateways: X-Telnyx-Username is reserved by inviteIdentityHeader — an extraInviteHeaders entry with that name is an ambiguous identity.";
      }
      {
        assertion = !cfg.turn.enable || exactlyOneSecret cfg.turn.authSecret cfg.turn.authSecretFile;
        message = "services.telephony.turn: set exactly one of authSecret or authSecretFile when turn is enabled.";
      }
      {
        # Vhost split-brain guard (web.nix forces this off; the assertion
        # turns any harder override into a legible eval error instead of a
        # second Caddy vhost next to the stack's own).
        assertion = !(cfg.webphone.enable && config.services.webphone.caddy.enable);
        message = ''
          services.telephony.webphone: the stack builds its own nginx vhost
          (modules/telephony/web.nix); enabling the upstream
          services.webphone.caddy generator on top would create a second,
          colliding vhost. Leave services.webphone.caddy.enable off.
        '';
      }
      {
        assertion = !(cfg.operator.streamTokenSecret != "" && cfg.operator.streamTokenSecretFile != null);
        message = ''
          services.telephony.operator: set at most one of
          streamTokenSecret or streamTokenSecretFile (empty/empty is
          valid and means: fresh random secret per boot).
        '';
      }
      {
        assertion =
          !cfg.webphone.crm.enable || (cfg.webphone.crm.url != "" && cfg.webphone.crm.tokenFile != null);
        message = "services.telephony.webphone.crm: set both url and tokenFile when crm is enabled (the webphone needs the machine-API URL and its bearer token together; there is no inline-token option by design — the token is a secret and rides the env file).";
      }
      {
        assertion = cfg.webphone.push.ntfy.tokenFile == null || cfg.webphone.push.ntfy.url != null;
        message = "services.telephony.webphone.push.ntfy: tokenFile requires url (a token without its server is a half-wiring; public topics need no token at all).";
      }
      {
        assertion =
          cfg.webphone.asr.tokenFile == null
          || (cfg.webphone.asr.url != null || cfg.webphone.asr.project != null);
        message = ''
          services.telephony.webphone.asr: tokenFile requires url (or
          project on the google wire) — upstream's asymmetric rule: a
          credential with nowhere to send it fails closed, while a URL
          alone (a loopback whisper.cpp) is a complete configuration.
        '';
      }
      {
        assertion =
          !cfg.recording.serve.enable
          || cfg.recording.serve.authMode == "oidc"
          || cfg.recording.serve.basicAuthPasswordFile != null;
        message = "services.telephony.recording.serve.basicAuthPasswordFile must be set when serving recordings with authMode = \"basic\" (call audio is personal data).";
      }
      {
        assertion =
          cfg.recording.serve.authMode != "oidc"
          || (
            cfg.recording.serve.oidc.issuer != null
            && cfg.recording.serve.oidc.clientSecretFile != null
            && cfg.recording.serve.oidc.sessionSecretFile != null
          );
        message = "services.telephony.recording.serve.oidc: issuer, clientSecretFile and sessionSecretFile are required when authMode = \"oidc\".";
      }
      {
        assertion =
          cfg.recording.serve.authMode == "oidc"
          || (
            cfg.recording.serve.oidc.issuer == null
            && cfg.recording.serve.oidc.clientSecretFile == null
            && cfg.recording.serve.oidc.sessionSecretFile == null
          );
        message = "services.telephony.recording.serve.oidc.* is inert while authMode is not \"oidc\" — remove the dead config.";
      }
      {
        assertion =
          cfg.recording.serve.oidc.issuer == null
          || lib.match "https?://[^/?#]+(/[^?#]*)?" cfg.recording.serve.oidc.issuer != null;
        message = "services.telephony.recording.serve.oidc.issuer must be an absolute http(s) URL without query/fragment (discovery appends the well-known path; plain http only for loopback/test IdPs — production sets https).";
      }
      {
        assertion = !cfg.recording.serve.enable || cfg.webphone.enable;
        message = "services.telephony.recording.serve requires the webphone HTTPS vhost (services.telephony.webphone.enable).";
      }
      {
        assertion = cfg.recording.retentionDays == null || cfg.recording.enable;
        message = "services.telephony.recording.retentionDays requires recording.enable.";
      }
      {
        assertion = cfg.tls.mode != "manual" || (cfg.tls.certificate != null && cfg.tls.key != null);
        message = "services.telephony.tls.certificate and .key are required when mode is manual.";
      }
      {
        assertion = cfg.tls.mode != "acme" || cfg.tls.acmeEmail != "";
        message = "services.telephony.tls.acmeEmail must be set when tls.mode is acme.";
      }
      {
        assertion =
          cfg.web.edge != "external" || !cfg.recording.serve.enable || cfg.recording.serve.authMode == "oidc";
        message = ''
          services.telephony.web.edge = "external" requires
          recording.serve.authMode = "oidc": basic mode's htpasswd +
          directory-alias chains are nginx-native, and no nginx vhost
          renders in external mode (the app owns its login natively).
        '';
      }
      {
        assertion = cfg.web.edge != "external" || !cfg.operator.enable || cfg.operator.authMode == "oidc";
        message = ''
          services.telephony.web.edge = "external" requires
          operator.authMode = "oidc": basic mode's htpasswd +
          webroot-alias chains are nginx-native, and no nginx vhost
          renders in external mode.
        '';
      }
      {
        assertion =
          cfg.web.edge != "external" || !(cfg.fail2ban.enable && cfg.fail2ban.nginxScanner.enable);
        message = ''
          services.telephony.web.edge = "external" requires
          fail2ban.nginxScanner off: the scanner jail reads nginx's
          combined-format access log, and no nginx vhost renders in
          external mode (an external edge logs its own format; see the
          caddy JSON failregex train).
        '';
      }
      {
        assertion =
          cfg.web.edge != "external" || cfg.tls.mode != "acme" || config.security.acme.certs ? ${cfg.domain};
        message = ''
          services.telephony.web.edge = "external" with tls.mode
          "acme" requires the HOST to provision
          security.acme.certs.${cfg.domain} itself: in nginx mode the
          vhost's enableACME integration provisions it, and no vhost
          renders in external mode. The module's telephony-fs-cert +
          renewal wiring keeps reading /var/lib/acme/${cfg.domain}
          unchanged.
        '';
      }
      {
        assertion = cfg.rtp.startPort < cfg.rtp.endPort;
        message = "services.telephony.rtp.startPort must be below endPort.";
      }
      {
        assertion = lib.all (n: lib.match "^[0-9]{2,7}$" n != null) allNumbers;
        message = "extension and ring-group numbers must be 2-7 digits.";
      }
      {
        assertion =
          let
            extensionNumbers = builtins.attrNames cfg.extensions;
            ringGroupNumbers = builtins.attrNames cfg.ringGroups;
            memberRefs = lib.concatLists (
              lib.mapAttrsToList (
                _: g: g.members ++ lib.optional (g.voicemailMember != null) g.voicemailMember
              ) cfg.ringGroups
            );
            didRefs = lib.mapAttrsToList (_: g: g.didDestination) gatewaysForFs;
            missingMembers = builtins.filter (r: !(builtins.elem r extensionNumbers)) (lib.unique memberRefs);
            # didDestination TRANSFERS into the dialplan (public -> default
            # context), so a ring-group number is as valid a target as an
            # extension.
            missingDids = builtins.filter (
              r: !(builtins.elem r extensionNumbers || builtins.elem r ringGroupNumbers)
            ) (lib.unique didRefs);
          in
          missingMembers == [ ] && missingDids == [ ];
        message = "ring group members must reference defined extensions; gateway didDestinations must reference a defined extension or ring group.";
      }
      {
        assertion =
          let
            dids = lib.mapAttrsToList (_: g: g.did) gatewaysForFs;
          in
          lib.unique dids == dids;
        message = "gateways must not share inbound DIDs.";
      }
      {
        assertion = lib.all (
          name:
          !(lib.hasPrefix "/" name)
          && !(lib.any (part: part == "..") (lib.splitString "/" name))
          && lib.match ".*[[:space:]].*" name == null
        ) (builtins.attrNames cfg.extraConfigFiles);
        message = "services.telephony.extraConfigFiles keys must be relative paths without '..' or whitespace components.";
      }
      {
        assertion = (builtins.intersectAttrs cfg.extensions cfg.ringGroups) == { };
        message = "extension and ring-group numbers must not overlap.";
      }
      {
        assertion = lib.all (g: g.timeWindow.startHour <= g.timeWindow.endHour) (
          builtins.attrValues cfg.ringGroups
        );
        message = "services.telephony.ringGroups.<n>.timeWindow: startHour must be <= endHour.";
      }
      {
        # The agent answers by transfer into the default context, so its
        # extension competes for the same destination_number space.
        assertion =
          let
            taken =
              allNumbers
              ++ (lib.mapAttrsToList (_: ivr: ivr.extension) cfg.ivrs)
              ++ (lib.mapAttrsToList (_: conf: conf.extension) cfg.conferences)
              ++ lib.optionals cfg.fax.enable [ cfg.fax.extension ];
          in
          !cfg.agent.enable || !(builtins.elem cfg.agent.extension taken);
        message = "services.telephony.agent.extension must not collide with an extension, ring group, IVR or conference number.";
      }
      {
        assertion = !cfg.operator.enable || cfg.webphone.enable;
        message = "services.telephony.operator requires the webphone HTTPS vhost (services.telephony.webphone.enable).";
      }
      {
        assertion = !cfg.webphone.dashboard.enable || cfg.webphone.enable;
        message = "services.telephony.webphone.dashboard requires the webphone service (services.telephony.webphone.enable): the vhost location would proxy to nothing.";
      }
      {
        assertion =
          !cfg.operator.enable || cfg.operator.authMode == "oidc" || cfg.operator.apiPasswordFile != null;
        message = "services.telephony.operator.apiPasswordFile must be set when the operator window is enabled with authMode = \"basic\" (CDRs and recordings are personal data).";
      }
      {
        assertion =
          cfg.operator.authMode != "oidc"
          || (
            cfg.operator.oidc.issuer != null
            && cfg.operator.oidc.clientSecretFile != null
            && cfg.operator.oidc.sessionSecretFile != null
          );
        message = "services.telephony.operator.oidc: issuer, clientSecretFile and sessionSecretFile are required when authMode = \"oidc\".";
      }
      {
        assertion =
          cfg.operator.authMode == "oidc"
          || (
            cfg.operator.oidc.issuer == null
            && cfg.operator.oidc.clientSecretFile == null
            && cfg.operator.oidc.sessionSecretFile == null
          );
        message = "services.telephony.operator.oidc.* is inert while authMode is not \"oidc\" — remove the dead config.";
      }
      {
        assertion =
          cfg.operator.oidc.issuer == null
          || lib.match "https?://[^/?#]+(/[^?#]*)?" cfg.operator.oidc.issuer != null;
        message = "services.telephony.operator.oidc.issuer must be an absolute http(s) URL without query/fragment (plain http only for loopback/test IdPs).";
      }
      {
        assertion = !cfg.webphone.phoneApi.enable || cfg.webphone.enable;
        message = "services.telephony.webphone.phoneApi requires the webphone HTTPS vhost (services.telephony.webphone.enable).";
      }
      {
        assertion =
          let
            taken =
              allNumbers
              ++ (lib.mapAttrsToList (_: i: i.extension) cfg.ivrs)
              ++ (lib.mapAttrsToList (_: c: c.extension) cfg.conferences);
          in
          !cfg.fax.enable || !(builtins.elem cfg.fax.extension taken);
        message = "services.telephony.fax.extension (${cfg.fax.extension}) must not collide with an extension, ring group, IVR or conference number.";
      }
      {
        assertion = lib.all (gw: gw.faxDid == null || cfg.fax.enable) (builtins.attrValues allGateways);
        message = "services.telephony.gateways.<n>.faxDid requires services.telephony.fax.enable.";
      }
      {
        # The silent-lie shape: a PSTN trunk EXISTS, fax is enabled, but
        # no gateway routes a fax DID — the example host shipped exactly
        # this until 2026-10-30 (it seeded the false belief that this
        # deployment could fax). A gateway-less node is a lab/VM fixture
        # whose fax extension stays SIP-reachable; a TRUNK with no fax
        # DID is the unreachable claim.
        assertion =
          let
            allGatewayValues = builtins.attrValues allGateways;
            hasGateways = builtins.length allGatewayValues > 0;
            routesFax = lib.any (gw: gw.faxDid != null) allGatewayValues;
          in
          !(cfg.fax.enable && hasGateways && !routesFax);
        message = "services.telephony.fax.enable without any gateways.<n>.faxDid renders a fax extension no PSTN number reaches — set gateways.<n>.faxDid (it must differ from the voice DID) or turn fax.enable off.";
      }
      {
        assertion =
          let
            dids = lib.mapAttrsToList (_: g: g.did) gatewaysForFs;
          in
          lib.all (
            faxDid: !(builtins.elem faxDid dids) && lib.count (x: x == faxDid) configuredFaxDids == 1
          ) configuredFaxDids;
        message = "gateway faxDid values must be unique and must not reuse the gateway's voice DID (faxDids: ${toString configuredFaxDids}).";
      }
      {
        # An empty identity map arms a login mode nobody can use; the
        # per-user arms below all pass vacuously on an empty map.
        assertion = !webphoneIdentityOn || webphoneAuthUsers != { };
        message = "services.telephony.webphone.users: declare at least one email -> extension mapping when passkey.enable or oauth2.enable is set.";
      }
      {
        # Passkey fail-closed mirrors (upstream validatePasskey catches
        # these at boot; catching them at EVAL is the point of the
        # wrapper): a half configuration must be a legible eval error,
        # never a half-wired login mode.
        assertion =
          !cfg.webphone.passkey.enable || (webphonePasskey.rpId != "" && webphonePasskey.rpOrigins != [ ]);
        message = "services.telephony.webphone.passkey: rpId (or a resolvable domain) and rpOrigins are required when passkey is enabled.";
      }
      {
        # ONE source of truth for who may sign in: the shared map
        # (webphone.users) and the passkey-era map must be the same map
        # when both are declared. Silent divergence is how a passkey
        # account ends up able to sign in while the same email is refused
        # over SSO.
        assertion =
          cfg.webphone.users == { }
          || cfg.webphone.passkey.users == { }
          || cfg.webphone.users == cfg.webphone.passkey.users;
        message = "services.telephony.webphone: users and passkey.users disagree — declare the email→extension mapping ONCE in services.telephony.webphone.users.";
      }
      {
        assertion =
          let
            anyPasswordless = cfg.webphone.passkey.enable || cfg.webphone.oauth2.enable;
          in
          !anyPasswordless
          || (lib.all (email: lib.match "[^@]+@[^@]+\\.[^@]+" email != null) (
            builtins.attrNames webphoneAuthUsers
          ));
        message = "services.telephony.webphone.users: every mapping key must be an email address (passkey account id / the IdP's verified address).";
      }
      {
        assertion =
          let
            anyPasswordless = cfg.webphone.passkey.enable || cfg.webphone.oauth2.enable;
            extNumbers = builtins.attrNames cfg.extensions;
            mapped = lib.unique (lib.concatLists (lib.mapAttrsToList (_: u: u.extensions) webphoneAuthUsers));
          in
          !anyPasswordless || lib.all (ext: builtins.elem ext extNumbers) mapped;
        message = "services.telephony.webphone.users: every mapped extension must be defined in services.telephony.extensions.";
      }
      {
        assertion =
          let
            anyPasswordless = cfg.webphone.passkey.enable || cfg.webphone.oauth2.enable;
            unresolved = lib.filterAttrs (_: f: f == null) webphoneAuthPasswordFiles;
          in
          !anyPasswordless || unresolved == { };
        message = ''
          services.telephony.webphone: every mapped extension needs a
          password file so passwordless login can source the SIP directory
          password server-side (unresolved: ${
            lib.concatStringsSep ", " (
              builtins.attrNames (lib.filterAttrs (_: f: f == null) webphoneAuthPasswordFiles)
            )
          }). Set webphone.extensionPasswordFiles.<ext> or define the
          extension with extensions.<ext>.passwordFile; the webphone
          service user must be able to read the file.
        '';
      }
      {
        # OIDC fail-closed mirrors (upstream validation rejects these at
        # boot; an eval error is legible and fails the deploy train).
        assertion =
          !cfg.webphone.oauth2.enable
          || (
            cfg.webphone.oauth2.issuer != null
            && cfg.webphone.oauth2.clientSecretFile != null
            && cfg.webphone.oauth2.scopes != [ ]
          );
        message = "services.telephony.webphone.oauth2: issuer, clientSecretFile and a non-empty scopes list are required when oauth2 is enabled.";
      }
      {
        assertion = !cfg.webphone.oauth2.enable || lib.elem "openid" cfg.webphone.oauth2.scopes;
        message = "services.telephony.webphone.oauth2.scopes must include \"openid\" — without it the IdP returns no id_token and no login can complete.";
      }
      {
        assertion =
          !cfg.webphone.oauth2.enable
          || (
            lib.match "https://[^/?#]+(/[^?#]*)?" cfg.webphone.oauth2.issuer != null
            && lib.match "https://[^/?#]+(/[^?#]*)?" webphoneOAuth2.redirectUrl != null
          );
        message = "services.telephony.webphone.oauth2: issuer and the resolved redirectUrl must be absolute https URLs without query/fragment (the issuer claim and the registered callback are matched verbatim).";
      }
      {
        # Keyed on the identity layer (passkey OR SSO): the SSO-only
        # shape renders the same derived relying party, so a pinned
        # mismatch must fail the EVAL there too, never the app's boot.
        assertion =
          !webphoneIdentityOn
          || lib.all (
            origin: builtins.match "https?://${webphoneRelyingParty.rpId}(/.*)?" origin != null
          ) webphoneRelyingParty.rpOrigins;
        message = "services.telephony.webphone.passkey.rpOrigins: entries must be absolute origins (scheme://host) whose host equals rpId (${webphoneRelyingParty.rpId}) — a mismatch binds passkeys the browser then refuses to use.";
      }
    ];

    # Outbound 407 anti-spoof trap (docs/lessons/freeswitch.md, 2026-10-08):
    # sofia_glue_get_host_from_cfg truncates the gateway proxy at the last
    # ":" WITHOUT stripping URI params, so a ";transport=..." suffix with no
    # ":port" before it leaks into proxy_host_cfg, is_legitimate_gateway
    # rejects every challenge, and the call dies 480 cause=96 with zero
    # journal explanation. "host:port;params" and bare "host" are safe.
    warnings =
      # The carrier-port restriction is rendered as nftables rules: on
      # the iptables backend no rule re-admits them, so the ports are
      # closed for every caller, the carrier included.
      lib.optional (cfg.firewall.restrictExternalTo != [ ] && !config.networking.nftables.enable)
        "services.telephony.firewall.restrictExternalTo needs networking.nftables.enable = true: without the nftables backend the carrier ports are closed for everyone."
      ++
        lib.optional (cfg.gateway != null)
          "services.telephony.gateway is the deprecated single-trunk form; set services.telephony.gateways.<name> instead."
      ++
        lib.optional (cfg.directory.mode == "xml_curl" && !(config.services.webphone.enable or false))
          "services.telephony.directory.mode \"xml_curl\" answers directory lookups from the webphone; enable services.webphone or the lookups always fall through to the static binding."
      ++
        lib.optional
          (
            cfg.turn.enable
            && cfg.turn.tls.enable
            && (cfg.turn.tls.certificate == null || cfg.turn.tls.key == null)
          )
          "services.telephony.turn.tls needs both certificate and key; the TLS listener is not rendered for a half-configured pair."
      ++
        map
          (
            gw:
            "services.telephony gateway '${gw.name or "?"}': proxy \"${gw.proxy}\" carries URI params without a \":port\" before them — sofia's gateway-challenge anti-spoof check truncates at the last \":\" and the suffix leaks into the host comparison, so every outbound 407 is silently abandoned (caller 480 cause=96). Use \"host:port;params\" or a bare \"host\"."
          )
          (
            lib.filter (
              gw: lib.hasInfix ";" gw.proxy && !(lib.hasInfix ":" (lib.head (lib.splitString ";" gw.proxy)))
            ) (lib.attrValues cfg.gateways ++ lib.optional (cfg.gateway != null) cfg.gateway)
          );
  };
}
