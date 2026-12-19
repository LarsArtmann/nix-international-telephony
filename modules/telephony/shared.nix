# Derived values shared by the services.telephony wiring parts
# (pbx.nix, web.nix) and the assertions in default.nix.
#
# This file is a plain function, not a NixOS module: it folds the
# option-level config into the shapes the wiring consumes and owns the
# runtime paths shared across concerns (recordings are written by
# FreeSWITCH and served by nginx).
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.telephony;

  # Placeholder-token contract, ONE home: every secret that reaches the
  # generated FreeSWITCH config as a @TELEPHONY_*@ placeholder is named
  # here exactly once. fsSecrets (the systemd-credential splice table
  # below), the gateway password swap in gatewaysForFs and the
  # *ForFs/*ForXml placeholder swaps in pbx.nix all derive their tokens
  # from these functions — a token typo can no longer exist in only one
  # consumer. tests/eval.nix keeps its literal needles deliberately:
  # it is the independent verifier of this contract, not a consumer.
  fsPlaceholder = {
    eventSocketPassword = "@TELEPHONY_EVENT_SOCKET_PASSWORD@";
    extensionPassword = num: "@TELEPHONY_EXT_${num}_PASSWORD@";
    directorySecret = "@TELEPHONY_DIRECTORY_SECRET@";
    gatewayPassword =
      name: "@TELEPHONY_GW_${lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] name)}_PASSWORD@";
  };

  # Exactly-one-of predicate for every plain/*File secret pair: the
  # assertions in default.nix spell their accept/reject semantics through
  # this ONE function, so "exactly one" can never drift between the
  # event-socket, extension, gateway and turn pairs.
  exactlyOneSecret = plain: file: (plain != "") != (file != null);

  # Every configured gateway keyed by its name: the attrsOf form plus
  # the deprecated singular alias (keyed by its own `name`). ONE merge
  # rule for every consumer (the dialplan, the assertions, identities).
  allGateways =
    cfg.gateways // (lib.optionalAttrs (cfg.gateway != null) { ${cfg.gateway.name} = cfg.gateway; });

  # Merge the deprecated singular gateway into the attrsOf form, fill
  # the realm default (proxy host when unset) and swap passwordFile
  # entries for their placeholder token (see fsSecrets).
  gatewaysForFs = lib.mapAttrs (
    # The attrs KEY names the gateway everywhere (sofia, the dialplan
    # and the splice table below), so the placeholder token derives
    # from the key too. It used to derive from the `name` field, whose
    # default is the constant "itsp": a gateway keyed otherwise
    # rendered a token the runtime splice never looked for.
    name: gateway:
    gateway
    // {
      inherit name;
      realm = if gateway.realm == "" then gateway.proxy else gateway.realm;
      password =
        if gateway.passwordFile != null then fsPlaceholder.gatewayPassword name else gateway.password;
    }
  ) allGateways;

  # The extensions the STATIC directory renders. xml_curl mode scopes it
  # to the operator-declared fallback set — everyone else exists only as
  # a live webphone session, so logout revocation cannot be defeated by
  # a stale static password. Static mode renders everything (the
  # historical, byte-identical behavior).
  renderedExtensions =
    if cfg.directory.mode == "xml_curl" then
      lib.filterAttrs (num: _: lib.elem num cfg.directory.staticFallbackExtensions) cfg.extensions
    else
      cfg.extensions;

  # Activation-time secret rendering: options carrying a *File variant
  # emit a @TELEPHONY_*@ placeholder into the (world-readable) generated
  # FreeSWITCH config instead of the secret; the freeswitch unit's
  # ExecStartPre copies the assembled config to a runtime dir and splices
  # the real values in from LoadCredential files (pkgs.replace-secret).
  # Keys are systemd credential ids; each names the file, the placeholder
  # token and the config-relative target file carrying that token.
  fsSecrets =
    (lib.optionalAttrs (cfg.eventSocketPasswordFile != null) {
      event-socket-password = {
        file = cfg.eventSocketPasswordFile;
        token = fsPlaceholder.eventSocketPassword;
        target = "autoload_configs/event_socket.conf.xml";
      };
    })
    // (lib.mapAttrs' (
      num: ext:
      lib.nameValuePair "ext-${num}-password" {
        file = ext.passwordFile;
        token = fsPlaceholder.extensionPassword num;
        target = "directory/default.xml";
      }
    ) (lib.filterAttrs (_: ext: ext.passwordFile != null) renderedExtensions))
    // (lib.optionalAttrs (cfg.directory.mode == "xml_curl" && cfg.directory.bridge.secretFile != null)
      {
        directory-secret = {
          file = cfg.directory.bridge.secretFile;
          token = fsPlaceholder.directorySecret;
          target = "autoload_configs/xml_curl.conf.xml";
        };
      }
    )
    // (lib.mapAttrs' (
      name: gateway:
      lib.nameValuePair "gw-${name}-password" {
        file = gateway.passwordFile;
        token = fsPlaceholder.gatewayPassword name;
        # The gateways render into trunk.xml when trunkProfilePort splits
        # them off the external profile — the token must follow the file.
        target =
          if config.services.telephony.trunkProfilePort != null then
            "sip_profiles/trunk.xml"
          else
            "sip_profiles/external.xml";
      }
    ) (lib.filterAttrs (_: gateway: gateway.passwordFile != null) gatewaysForFs));

  # The ONE email → extension mapping behind every passwordless login
  # mode (passkey and OIDC). services.telephony.webphone.users is the
  # canonical home; passkey.users stays the historical one (its option
  # default points at the shared map), so an oauth2-only deployment
  # declares the map once and both modes read the same identity set.
  webphoneAuthUsers =
    if cfg.webphone.users != { } then cfg.webphone.users else cfg.webphone.passkey.users;

  # The resolved SIP-directory password file of every mapped extension:
  # the shared override wins, then the passkey-era override, then the
  # extension's own passwordFile. null = nothing resolved (asserted).
  webphoneAuthPasswordFiles =
    let
      mappedExts = lib.unique (
        lib.concatLists (lib.mapAttrsToList (_: u: u.extensions) webphoneAuthUsers)
      );
    in
    lib.listToAttrs (
      map (ext: {
        name = ext;
        value =
          cfg.webphone.extensionPasswordFiles.${ext} or cfg.webphone.passkey.extensionPasswordFiles.${ext}
            or (cfg.extensions.${ext}.passwordFile or null);
      }) mappedExts
    );

  # The mapped users in the snake_case wire shape the webphone config
  # consumes (auth.users / auth.passkey.users).
  webphoneAuthUsersWire = lib.mapAttrs (
    _: u:
    {
      inherit (u) extensions;
    }
    // lib.optionalAttrs (u.displayName != null) {
      display_name = u.displayName;
    }
  ) webphoneAuthUsers;

  # Whether the webphone runs its passwordless identity layer. The app
  # derives ONE layer from the shared users map: it folds auth.users
  # into its passkey shape (upstream resolvedAuth), so ANY passwordless
  # mode switches passkey mode ON — and passkey mode refuses the boot
  # without a relying party and a password file per mapped extension.
  # Every stack coupling keyed on "passkey mode" (the rendered
  # auth.passkey rp keys, the usermgmt.db backup inventory, the
  # rpOrigins assertion) reads this predicate, so an SSO-only deployment
  # (oauth2.enable, passkey off) renders what the app actually boots.
  webphoneIdentityOn = cfg.webphone.passkey.enable || cfg.webphone.oauth2.enable;

  # The WebAuthn relying party of the deployment: rp_id defaults to the
  # stack's HTTPS server name (upstream validation requires it to equal
  # every origin's host), rp_origins to the single https origin on that
  # name. passkey.rpId / passkey.rpOrigins pins win in every lane. Lives
  # in the let (not beside webphonePasskey below): sibling bindings in
  # the returned attrset are not in scope for each other.
  webphoneRelyingParty = {
    rpId = if cfg.webphone.passkey.rpId != null then cfg.webphone.passkey.rpId else cfg.domain;
    rpOrigins =
      if cfg.webphone.passkey.rpOrigins != null then
        cfg.webphone.passkey.rpOrigins
      else
        [ "https://${cfg.domain}" ];
  };

  useFsSecrets = fsSecrets != { };

  # Recordings live outside FreeSWITCH's DynamicUser-private
  # /var/lib/freeswitch state so nginx can serve them and root-owned
  # timers can prune them; access is shared through the telephony group.
  recordingsDir = "/var/lib/telephony/recordings";

  # Inbound faxes land next to the recordings (same group story): the
  # recordings root is the ONE literal, the fax dir derives from it (the
  # fax feed reads this value too, so the two can no longer drift).
  faxDir = "${recordingsDir}/fax";

  # coturn's listeners as the service, the firewall and the webphone's
  # ICE config see them: the plain STUN/TURN port and the UDP relay range.
  turnPlainPort = 3478;
  turnRelayMinPort = 49160;
  turnRelayMaxPort = 49260;

  # The event-socket password as ONE shell word for `fs_cli -p`: a
  # runtime file read when the *File variant is set (a rotation then
  # bites on the next call, nothing secret lands in the store), else the
  # inline value. The monitoring unit, the operator API and the opsTools
  # fs_cli wrapper used to spell this ternary three times.
  eventSocketPasswordShellArg =
    if cfg.eventSocketPasswordFile != null then
      ''"$(cat ${lib.escapeShellArg cfg.eventSocketPasswordFile})"''
    else
      lib.escapeShellArg cfg.eventSocketPassword;

  # The event-socket listener as the voice agent and the text agent see
  # it: host, port and the inline password (the *File variant rides the
  # unit's LoadCredential instead). Both units used to spell this trio.
  eslEnv = {
    ESL_HOST = "127.0.0.1";
    ESL_PORT = "8021";
    ESL_PASSWORD = lib.mkIf (cfg.eventSocketPasswordFile == null) cfg.eventSocketPassword;
  };

  # The webphone listener as nginx, the health check and the metrics
  # scrape see it: the port follows services.webphone.settings.addr, so an
  # operator override keeps working everywhere at once.
  webphoneAddress = config.services.webphone.settings.addr;
  webphonePort = lib.last (lib.splitString ":" webphoneAddress);
  webphoneUpstream = "http://127.0.0.1:${webphonePort}";

  # sofia's Secure-WebSocket listener for the browser: the generator
  # renders the binding and the nginx /sip proxy targets the same pair.
  wssBindAddress = "127.0.0.1";
  wssBindPort = 7443;
  wssUpstream = "https://${wssBindAddress}:${toString wssBindPort}";
in
{
  inherit cfg;

  inherit
    fsSecrets
    useFsSecrets
    allGateways
    gatewaysForFs
    renderedExtensions
    recordingsDir
    faxDir
    turnPlainPort
    turnRelayMinPort
    turnRelayMaxPort
    # The placeholder-token contract and the exactly-one-of predicate:
    # exported so pbx.nix's swaps and default.nix's assertions consume
    # the same definitions (one home per fact).
    fsPlaceholder
    exactlyOneSecret
    # The identity map both passwordless modes share (default.nix asserts
    # against these and web.nix renders them into the webphone settings):
    # exporting them here is what keeps one home for the mapping.
    webphoneAuthUsers
    webphoneAuthPasswordFiles
    webphoneIdentityOn
    webphoneRelyingParty
    # One home each for the facts several wiring parts consume: the ESL
    # password shell word, the webphone upstream, the sofia wss pair and
    # the event-socket environment.
    eventSocketPasswordShellArg
    eslEnv
    webphoneAddress
    webphonePort
    webphoneUpstream
    wssBindAddress
    wssBindPort
    wssUpstream
    ;

  allNumbers = (builtins.attrNames cfg.extensions) ++ (builtins.attrNames cfg.ringGroups);

  recordingsHtpasswd = "/var/lib/telephony/recordings.htpasswd";

  # Operator window: loopback port of the read-model API (the
  # operator.port option) and its
  # runtime state (rendered ESL password, shared htpasswd).
  operatorPort = cfg.operator.port;
  operatorDir = "/var/lib/telephony/operator";

  # The one event-socket password file the Go apps share: rendered once
  # at boot by telephony-esl-auth (pbx.nix), read as a plain file by the
  # webphone process (its native phone API) and handed to the pbx-lens
  # as a credential (its PBX health cards).
  eslPasswordFile = "/var/lib/telephony/esl-password";

  # The systemd units the PBX health view watches (the operator API
  # until its retirement, the pbx-lens health cards from now on): the
  # two units the stack always runs plus whatever the enabled options
  # add, so a card never points at a unit that is switched off.
  pbxWatchedUnits = [
    "freeswitch.service"
    "nginx.service"
  ]
  ++ lib.optional cfg.turn.enable "turnserver.service"
  ++ lib.optionals cfg.monitoring.enable [
    "telephony-health.service"
    "telephony-health.timer"
  ]
  ++ lib.optionals cfg.backups.enable [ "restic-backups-telephony.service" ];

  # The TLS certificate the PBX health view reports the expiry of: the
  # self-signed one the stack renders (world-readable), the
  # deployment's own file in manual mode, none under ACME (its
  # directories are root-only; the card then reports the certificate as
  # unavailable).
  tlsCertificatePath =
    if cfg.tls.mode == "self-signed" then
      "/var/lib/telephony/tls/cert.pem"
    else if cfg.tls.mode == "manual" then
      cfg.tls.certificate
    else
      null;

  # Messaging bridge state (StateDirectory=telnyx-webhooks under a
  # DynamicUser): public symlink path of the inbound JSONL, the physical
  # private dir behind it (0700 root — a second dynamic user cannot WALK
  # to anything below it; os.path.exists reports False on EACCES), and
  # the collision-free read-only bind target the operator API reads
  # through (same three-layer pattern as the freeswitch-ro bind + group
  # ACL in pbx.nix).
  messagingJsonlPath = "/var/lib/telnyx-webhooks/inbound.jsonl";
  messagingPrivateDir = "/var/lib/private/telnyx-webhooks";
  messagingRoDir = "/var/lib/telephony/telnyx-webhooks-ro";

  # Access log of the webphone vhost (web.nix points nginx here when the
  # fail2ban nginx scanner jail is active; security.nix's jail tails it).
  nginxScannerLog = "/var/log/nginx/telephony-access.log";

  # Resolved passkey (WebAuthn) login config for the webphone, or null
  # when the passkey lane is off. Derives the operator surface from the
  # stack's own data — the relying party from the vhost domain, the
  # per-extension password files from the extensions' existing
  # passwordFile options — so a consumer lists only users.
  # extensionPasswordFiles entries override the per-extension default
  # (the inline-password demo path). A mapped extension that resolves no
  # file yields null here; the assertions in default.nix mirror
  # upstream's fail-closed validatePasskey against this shape with
  # legible messages.
  webphonePasskey =
    if !cfg.webphone.passkey.enable then
      null
    else
      {
        inherit (webphoneRelyingParty) rpId rpOrigins;
        users = webphoneAuthUsersWire;
        extensionPasswordFiles = webphoneAuthPasswordFiles;
      };

  # The resolved OIDC login shape (null = mode off). Discovery happens
  # lazily inside the app, so an unreachable IdP breaks logins, never the
  # boot — and never this eval.
  webphoneOAuth2 =
    let
      o = cfg.webphone.oauth2;
    in
    if !o.enable then
      null
    else
      {
        inherit (o)
          issuer
          clientId
          clientSecretFile
          scopes
          allowedGroups
          ;
        redirectUrl =
          if o.redirectUrl != null then o.redirectUrl else "https://${cfg.domain}/api/auth/oauth2/callback";
        users = webphoneAuthUsersWire;
        extensionPasswordFiles = webphoneAuthPasswordFiles;
      };

  # Shared sandbox profile for the root oneshot provisioning units. They
  # write only under /var/lib/telephony (pre-created by a tmpfiles rule:
  # ReadWritePaths targets must already exist when the unit starts).
  oneshotHardening = {
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    RestrictAddressFamilies = [ "AF_UNIX" ];
  };
}
