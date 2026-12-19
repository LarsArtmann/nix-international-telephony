# FreeSWITCH wiring: generated XML config, the hardened service unit,
# call recordings (shared dir, basic-auth rendering, retention) and the
# SIP TLS certificate provisioning from ACME.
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
    recordingsDir
    recordingsHtpasswd
    oneshotHardening
    gatewaysForFs
    fsSecrets
    fsPlaceholder
    useFsSecrets
    renderedExtensions
    faxDir
    operatorPort
    operatorDir
    eventSocketPasswordShellArg
    pbxWatchedUnits
    tlsCertificatePath
    eslPasswordFile
    wssBindAddress
    wssBindPort
    ;

  # Fill option defaults that depend on their own key (extension number
  # etc.); passwordFile entries become placeholder tokens (shared.nix).
  # renderedExtensions scopes the set: xml_curl mode renders ONLY the
  # operator-declared static fallback (everyone else lives as a webphone
  # session), static mode renders everything — byte-identical to today.
  extensionsForFs = lib.mapAttrs (number: ext: {
    password =
      if ext.passwordFile != null then fsPlaceholder.extensionPassword number else ext.password;
    inherit (ext) allowInternational;
    displayName = if ext.displayName == "" then "Extension ${number}" else ext.displayName;
    vmPassword = if ext.vmPassword == null then number else ext.vmPassword;
    inherit (ext) vmEmail callerIdNumber;
  }) renderedExtensions;

  ringGroupsForFs = lib.mapAttrs (_: group: {
    inherit (group) members timeoutSec;
    voicemailMember =
      if group.voicemailMember == null then builtins.head group.members else group.voicemailMember;
    inherit (group) timeWindow;
  }) cfg.ringGroups;

  # FreeSWITCH TLS cert directory (agent.pem = cert+key, cafile.pem = chain)
  # provisioned from the ACME certificate for the internal profile's 5061.
  fsCertDir = "/var/lib/freeswitch/tls-certs";

  # Event-socket password as seen by the generated XML: a placeholder
  # when the file variant is used (spliced in at service start).
  eventSocketPasswordForXml =
    if cfg.eventSocketPasswordFile != null then
      fsPlaceholder.eventSocketPassword
    else
      cfg.eventSocketPassword;

  freeswitchConfig = import ../freeswitch.nix { inherit lib pkgs; } {
    inherit (cfg) domain;
    soundsDir = if cfg.sounds.package == null then null else "${cfg.sounds.package}/sounds";
    extensions = extensionsForFs;
    ringGroups = ringGroupsForFs;
    directoryBinding =
      if cfg.directory.mode == "xml_curl" then
        {
          url = "http://127.0.0.1:${toString cfg.directory.bridge.port}";
          token = fsPlaceholder.directorySecret;
        }
      else
        null;
    ringHookUrl =
      if cfg.ringhook.enable then "http://127.0.0.1:${toString cfg.ringhook.port}/ring" else null;
    gateways = gatewaysForFs;
    inherit (cfg) trunkProfilePort;
    inherit (cfg) callerIdRoutes;
    inherit (cfg) ivrs conferences;
    inherit recordingsDir;
    eventSocketPassword = eventSocketPasswordForXml;
    natSipAddress = if cfg.natSipAddress != null then cfg.natSipAddress else cfg.natAddress;
    natRtpAddress = if cfg.natRtpAddress != null then cfg.natRtpAddress else cfg.natAddress;
    enableRecording = cfg.recording.enable;
    enableCdr = cfg.cdr.enable;
    faxExtension = if cfg.fax.enable then cfg.fax.extension else null;
    inherit faxDir;
    tlsCertDir = if cfg.tls.mode == "acme" then fsCertDir else null;
    mailerCommand = cfg.voicemail.mailerCommand;
    voicemailDiskQuota = cfg.voicemail.diskQuota;
    rtpStartPort = cfg.rtp.startPort;
    rtpEndPort = cfg.rtp.endPort;
    # The nginx /sip proxy (web.nix) targets this same pair.
    inherit wssBindAddress wssBindPort;
    conferenceTemplate = "${config.services.freeswitch.configTemplate}/autoload_configs/conference.conf.xml";
    agent =
      if cfg.agent.enable then
        {
          inherit (cfg.agent) extension answerDids accountcode;
          languagesByDid = cfg.agent.languageByDid;
          greetingsByDid = cfg.agent.greetingByDid;
        }
      else
        null;
  };

  # The operator read-model API runs when either of its consumers is on.
  operatorApiEnabled = cfg.operator.enable || cfg.webphone.phoneApi.enable;

  # Which surfaces still render an htpasswd line: an "oidc" surface never
  # does (the app owns its own login), so the single-writer rule below
  # then has fewer or no writers and the htpasswd simply does not exist.
  recordingsBasicAuth = cfg.recording.serve.enable && cfg.recording.serve.authMode == "basic";
  operatorBasicAuth = cfg.operator.enable && cfg.operator.authMode == "basic";

  # The pbx-lens index reads FreeSWITCH's CDR CSV through the same
  # ro-bind + group-ACL path as the operator API (lens.cdrFile set to
  # the freeswitch-ro path) — without it the lens's own DynamicUser
  # cannot walk /var/lib/private (0700 root).
  lensReadsFs = cfg.pbx-lens.enable && cfg.pbx-lens.cdrFile != null;
  # Same for the bridge JSONL: lens.webhookLog pointing at the bridge's
  # public path (with the bridge on) rides the messaging bind + the
  # sms-store ACL oneshot below — the module renders the bind itself
  # (lens.nix); this predicate keeps the ACL + group alive for it.
  lensReadsMessaging =
    cfg.pbx-lens.enable && cfg.messaging.enable && cfg.pbx-lens.webhookLog == shared.messagingJsonlPath;
  # The webphone's phone API reads FreeSWITCH's state directly (voicemail
  # database, CDR CSV, the message WAVs) through the same ro-bind +
  # group-ACL path; web.nix renders the bind and the supplementary group
  # itself, this predicate keeps the ACL oneshot and the group alive for
  # a deployment that runs neither the operator API nor the lens.
  webphoneReadsFs = cfg.webphone.enable && cfg.webphone.phoneApi.enable;
  # The pbx-lens health cards dial the same event socket. The rendered
  # file is read by the webphone PROCESS, so its group is `webphone`
  # only when the webphone does; the lens receives it as a credential,
  # which systemd reads as root.
  lensHealth = cfg.pbx-lens.enable && cfg.pbx-lens.health.enable;
  eslAuthNeeded = webphoneReadsFs || lensHealth;
  eslAuthGroup = if webphoneReadsFs then "webphone" else "root";
  # The text agent's SupplementaryGroups carries telephony-fs for the
  # bridge-JSONL ACLs, so its enable flag creates the group too.
  fsAclNeeded =
    operatorApiEnabled || webphoneReadsFs || lensReadsFs || cfg.textagent.enable || lensReadsMessaging;

  # The operator package serves two roles in this file (the API binary
  # and, in oidc mode, the webroot it renders itself).
  operatorPackage = pkgs.callPackage ../../packages/telephony-operator { };

  # The health view's watched units and TLS certificate are the shared
  # folds (shared.nix: pbxWatchedUnits, tlsCertificatePath): the pbx-lens
  # health cards read the same two values.

  # Stream-token HMAC secret file: a user-supplied runtime file, or one
  # rendered by telephony-operator-auth (inline value, or fresh random per
  # boot). Never the ESL password — that fallback only exists in the bare
  # binary for invocations without this module's wiring.
  operatorStreamSecretFile =
    if cfg.operator.streamTokenSecretFile != null then
      cfg.operator.streamTokenSecretFile
    else
      "${operatorDir}/stream-token-secret";

  # The operator's SMS store: the bridge's inbound JSONL when left at
  # the derived default (read through a collision-free read-only bind +
  # telephony-fs group ACL — the bridge's DynamicUser-private parent dir
  # is 0700 root, which the operator's own dynamic user cannot walk
  # into), or the operator's own path passed through untouched (then the
  # deployment owns its readability). Requires messaging.enable: an
  # explicitly-set bridge path with the bridge disabled gets NO bind
  # (the private dir may not even exist).
  smsStoreIsBridgeLog =
    cfg.messaging.enable && cfg.operator.smsMessageStore == shared.messagingJsonlPath;
  smsStoreRoPath = "${shared.messagingRoDir}/inbound.jsonl";

  operatorApiArgs = [
    "--domain ${lib.escapeShellArg cfg.domain}"
    "--esl-password-file ${operatorDir}/esl-password"
    "--stream-token-secret-file ${operatorStreamSecretFile}"
    "--cdr-file /var/lib/telephony/freeswitch-ro/cdr-csv/Master.csv"
    "--fs-root /var/lib/telephony/freeswitch-ro"
    "--voicemail-db /var/lib/telephony/freeswitch-ro/db/voicemail_default.db"
    "--dialplan-dir ${freeswitchConfDir}/dialplan"
    "--port ${toString operatorPort}"
    "--unit ${lib.concatStringsSep "," pbxWatchedUnits}"
  ]
  # Recording links in the CDR table exist only for files that are there
  # (internal, _pstn and _ai_agent name shapes), and only when the
  # recordings surface is served. The oidc surface serves files under
  # /recordings/file/ (the view app's own route), basic mode at the root.
  ++ lib.optionals cfg.recording.serve.enable [
    "--recordings-dir ${recordingsDir}"
  ]
  ++ lib.optionals (cfg.recording.serve.enable && cfg.recording.serve.authMode == "oidc") [
    "--recording-url-prefix /recordings/file/"
  ]
  ++ lib.optionals (cfg.operator.smsMessageStore != null) [
    "--sms-store ${
      lib.escapeShellArg (if smsStoreIsBridgeLog then smsStoreRoPath else cfg.operator.smsMessageStore)
    }"
  ]
  ++ lib.optionals (tlsCertificatePath != null) [
    "--tls-cert-file ${lib.escapeShellArg tlsCertificatePath}"
  ];

  # Concatenate the ACME certificate into FreeSWITCH's tls-cert-dir layout
  # (agent.pem = cert+key, cafile.pem = chain); the unit then enqueues a
  # freeswitch restart so the new material is actually in use.

  renderFsCert = pkgs.writeShellScript "telephony-fs-cert" ''
    set -eu
    ${pkgs.coreutils}/bin/mkdir -p ${fsCertDir}
    # Render to temp files and hash-guard the install: the path unit fires
    # on every cert-file write during issuance/renewal, and a redundant
    # restart drops calls for nothing (2026-09-16: two fires 8 min apart).
    new_agent="$(${pkgs.coreutils}/bin/mktemp ${fsCertDir}/agent.pem.XXXXXX)"
    new_cafile="$(${pkgs.coreutils}/bin/mktemp ${fsCertDir}/cafile.pem.XXXXXX)"
    trap '${pkgs.coreutils}/bin/rm -f "$new_agent" "$new_cafile"' EXIT
    ${pkgs.coreutils}/bin/cat /var/lib/acme/${cfg.domain}/fullchain.pem       /var/lib/acme/${cfg.domain}/key.pem > "$new_agent"
    ${pkgs.coreutils}/bin/cp /var/lib/acme/${cfg.domain}/fullchain.pem "$new_cafile"
    if ${pkgs.diffutils}/bin/cmp -s "$new_agent" ${fsCertDir}/agent.pem \
      && ${pkgs.diffutils}/bin/cmp -s "$new_cafile" ${fsCertDir}/cafile.pem; then
      exit 0
    fi
    # freeswitch runs as a DynamicUser over this StateDirectory: while it is
    # running, files written here by root (0600) are UNREADABLE to it and the
    # internal profile dies with "Error Creating SIP UA" on the next
    # start/restart (2026-09-16 deploy: renewal wrote root-owned agent.pem,
    # profile dead until manual chown). Hand the files to the StateDirectory
    # owner — stat -L: /var/lib/freeswitch is a symlink into /var/lib/private
    # and a non-L stat reports the link (root:root). Pre-first-start the tree
    # is root-owned and systemd chowns it when the unit starts.
    fs_owner="$(${pkgs.coreutils}/bin/stat -L -c %u:%g /var/lib/freeswitch 2>/dev/null || true)"
    if [ -n "$fs_owner" ] && [ "$fs_owner" != "root:root" ]; then
      ${pkgs.coreutils}/bin/chown "$fs_owner" "$new_agent" "$new_cafile"
    fi
    ${pkgs.coreutils}/bin/chmod 600 "$new_agent" "$new_cafile"
    ${pkgs.coreutils}/bin/mv "$new_agent" ${fsCertDir}/agent.pem
    ${pkgs.coreutils}/bin/mv "$new_cafile" ${fsCertDir}/cafile.pem
    # Reload requires tearing down sofia's TLS context. In this FreeSWITCH
    # build (1.11.1) BOTH in-process paths are broken, verified live on the
    # 2026-09-16 deploy: `sofia profile internal restart` races its own
    # port release ("Error Creating SIP UA" x3 leaves the profile DEAD),
    # and a stop+start rebinds the listeners but never re-registers the
    # profile in `sofia status`, breaking every future profile command
    # with "Invalid Profile". A unit restart is the only path verified to
    # bring the profile back RUNNING, registered, and serving the new
    # cert. It drops active calls; certificate renewals are ~60-day
    # events.
    #
    # Enqueue it with --no-block and WITHOUT any sofia/fs_cli probe: this
    # unit is ordered Before=freeswitch.service, so a blocking restart
    # self-deadlocks (its start job waits for this unit to finish while
    # this script blocks inside `systemctl restart`; 2026-09-16: job sat
    # queued >1h, PBX dark), and an fs_cli probe can hang on a wedged
    # event socket, holding this job — and with it the queued restart —
    # hostage (2026-09-16: second deploy, same blackout shape). `restart`
    # also STARTS a stopped unit, so the boot path (FreeSWITCH down) still
    # brings it up, merged into the boot transaction's own start job.
    ${pkgs.systemd}/bin/systemctl restart --no-block freeswitch.service
  '';

  # Assembled FreeSWITCH config directory, mirroring how the upstream
  # services.freeswitch module builds its store configDirectory (vanilla
  # template + configDir overlay). Only assembled when file-based secrets
  # are in play: the freeswitch unit then renders a private copy at
  # /var/lib/freeswitch/conf and runs against that instead of the store.
  # Named distinctly from the upstream module's own "freeswitch-config-d"
  # derivation: ours carries @TELEPHONY_*@ placeholders (meta says so) and
  # the secrets test greps for it by name.
  freeswitchConfDir =
    pkgs.runCommand "telephony-freeswitch-config-d"
      {
        # Self-documenting: anyone grepping the store for their secret finds
        # the placeholder instead.
        meta = {
          description = "Assembled FreeSWITCH config (secrets as placeholders)";
        };
      }
      ''
        mkdir -p $out
        cp -rT ${config.services.freeswitch.configTemplate} $out
        chmod -R +w $out
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (fileName: filePath: ''
            mkdir -p $out/$(dirname ${fileName})
            cp ${filePath} $out/${fileName}
          '') config.services.freeswitch.configDir
        )}
      '';

  # Copy the assembled store config to the runtime dir and splice the
  # real secrets in from the unit's LoadCredential files.
  renderFsConf = pkgs.writeShellScript "telephony-render-fs-conf" ''
    set -eu
    dst=/var/lib/freeswitch/conf
    ${pkgs.coreutils}/bin/rm -rf "$dst"
    ${pkgs.coreutils}/bin/cp -r ${freeswitchConfDir} "$dst"
    # Store files are read-only and world-readable; the runtime copy holds
    # real secrets, so make it private to the unit's (dynamic) user.
    ${pkgs.coreutils}/bin/chmod -R u+rwX,go-rwx "$dst"
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (id: secret: ''
        ${pkgs.replace-secret}/bin/replace-secret '${secret.token}' "$CREDENTIALS_DIRECTORY/${id}" "$dst/${secret.target}"
      '') fsSecrets
    )}
    # replace-secret is a blind text replace: a token rendered into the
    # XML but missing from the splice table would survive as the literal
    # password (sofia then authenticates with "@TELEPHONY_...@"). Fail
    # the unit loudly instead of registering with a placeholder.
    if ${pkgs.gnugrep}/bin/grep -rq '@TELEPHONY_' "$dst"; then
      echo "telephony-render-fs-conf: a @TELEPHONY_*@ placeholder survived the splice (a secret option rendered a token the splice table does not carry):" >&2
      ${pkgs.gnugrep}/bin/grep -rn '@TELEPHONY_' "$dst" >&2 || true
      exit 1
    fi
  '';
in
{
  config = lib.mkIf cfg.enable {
    services.freeswitch = {
      enable = true;
      # gcc-16 + glibc-2.44: glibc's re-includable <assert.h> makes every
      # two-chain TU re-parse the C23 __assert_single_arg declaration and
      # gcc 16 mis-merges it into a hard "conflicting types" error; the
      # C23 assert macro's sizeof (...) expansion also hard-errors on
      # pointer asserts. -std=gnu17 does not help (config.h's _GNU_SOURCE
      # re-enables the ISOC23 machinery). The shim pins one guarded parse
      # with classic assert semantics.
      package = lib.mkDefault (
        (pkgs.freeswitch.override {
          # nixpkgs' default module set ships xml_int.{cdr,rpc,scgi} but NOT
          # xml_int.curl (mod_xml_curl) — the module mod_sofia needs for the
          # dynamic directory bridge (fs-directory.py). The `modules`
          # argument REPLACES the default set wholesale (nixpkgs exposes no
          # "default plus one" accessor), so the v1.8.7-derived default list
          # is mirrored with exactly one addition — ONE home in
          # freeswitch-modules.nix, whose every entry tests/eval.nix
          # resolves against nixpkgs' module universe (an upstream
          # rename/removal fails the eval check, not a VM build).
          modules =
            fsMods:
            import ./freeswitch-modules.nix {
              inherit (pkgs) lib;
              isLinux = pkgs.stdenv.hostPlatform.isLinux;
              mods = fsMods;
            };
        }).overrideAttrs
          (old: {
            # Carrier: CFLAGS in the derivation env. configure reads it and
            # embeds it in every generated Makefile, so the -I rides the
            # compiler command line directly — no wrapper env-var plumbing
            # can drop it. (NIX_CFLAGS_COMPILE proved unreliable here, and
            # configureFlags entries are word-split, so a spaced CFLAGS=...
            # argument dies as an unrecognized option.)
            env = (old.env or { }) // {
              CFLAGS = (old.env.CFLAGS or "") + " -I${./freeswitch-assert-shim}";
            };
          })
      );
      # Generated config first, operator-provided extras win on collision.
      configDir = freeswitchConfig // cfg.extraConfigFiles;
    };

    # Eval-pure handle on the generated public dialplan: configDir coerces
    # every value to a store path (attrsOf path), whose content is only
    # readable after a build — eval-only checks assert against this string.
    services.telephony.generatedPublicDialplan = freeswitchConfig."dialplan/public.xml".text;

    # Group shared by FreeSWITCH (writes recordings) and nginx (serves them).
    users.groups.telephony = { };

    # Operator-API-only group: holds the FreeSWITCH-state read ACLs and the
    # rendered stream-token secret. nginx stays on `telephony` (htpasswd,
    # recordings) and deliberately has no seat here — it must not read the
    # FS state tree (core.db holds the SIP credential hashes).
    users.groups.telephony-fs = lib.mkIf fsAclNeeded { };

    # Parent for all telephony runtime state; created during sysinit so the
    # hardened oneshots can bind-mount it writable without creating parents.
    systemd.tmpfiles.rules = [
      "d /var/lib/telephony 0755 root root -"
    ]
    # Fax TIFFs land next to the recordings (same group story); created
    # by tmpfiles so it exists regardless of recording.enable.
    ++ lib.optionals cfg.fax.enable [
      "d ${faxDir} 0770 root telephony -"
    ]
    # FreeSWITCH's outgoing-email pipeline hardcodes /bin/cat
    # (switch_utils.c: "/bin/cat <msg> | <mailer-app> ..."), which stock
    # NixOS does not provide — without the symlink the mailer silently
    # receives an empty message. Only needed when a mailer is wired.
    ++ lib.optionals (cfg.voicemail.mailerCommand != null) [
      "L+ /bin/cat - - - - ${pkgs.coreutils}/bin/cat"
    ];

    # Shared recordings directory, created before FreeSWITCH starts so the
    # unit's ReadWritePaths bind-mount has an existing path to mount. Every
    # module with a path under the tree needs it to exist when its unit
    # starts (a ReadOnlyPaths entry over a missing directory fails the
    # lens's serve unit in a crash loop): the lens, the voice agent and
    # the text agent read or write below it even when call recording is
    # off.
    systemd.services.telephony-recordings-dir =
      lib.mkIf (cfg.recording.enable || cfg.pbx-lens.enable || cfg.agent.enable || cfg.textagent.enable)
        {
          description = "Create the shared call-recordings directory";
          wantedBy = [ "multi-user.target" ];
          after = [ "users-groups.service" ];
          before = [ "freeswitch.service" ];
          serviceConfig = oneshotHardening // {
            Type = "oneshot";
            ReadWritePaths = [ "/var/lib/telephony" ];
            # setgid keeps files group-owned by telephony regardless of umask.
            ExecStart = pkgs.writeShellScript "telephony-recordings-dir" ''
              ${pkgs.coreutils}/bin/install -d -o root -g telephony -m 2770 ${recordingsDir}
            '';
          };
        };

    systemd.services.freeswitch = {
      # sofia resolves `$${local_ip_v4}` by UDP-connecting toward an
      # external address; without a default route it silently falls back
      # to 127.0.0.1 and the PBX stays unreachable from the network
      # until a manual restart. Wait for the network before binding.
      after = [
        "network-online.target"
        "telephony-tls.service"
      ]
      ++ lib.optionals cfg.recording.enable [ "telephony-recordings-dir.service" ];
      wants = [
        "network-online.target"
        "telephony-tls.service"
      ]
      ++ lib.optionals cfg.recording.enable [ "telephony-recordings-dir.service" ];
      serviceConfig = {
        ExecStartPre = [
          "${pkgs.coreutils}/bin/mkdir -p /var/lib/freeswitch/empty-moh"
        ]
        ++ lib.optionals cfg.cdr.enable [
          "${pkgs.coreutils}/bin/mkdir -p /var/lib/freeswitch/cdr-csv"
        ]
        ++ lib.optionals useFsSecrets [ renderFsConf ];
        # DynamicUser already implies ProtectSystem=strict + PrivateTmp;
        # these close the remaining gaps for a SIP/RTP daemon.
        NoNewPrivileges = true;
        ProtectHome = true;
        # Hardening, not a bug fix: the upstream nixpkgs unit grants
        # FreeSWITCH SCHED_FIFO with no RT time budget, so a runaway
        # realtime task could starve the whole host. This stack needs no
        # realtime guarantees, so run the default CFS policy; operators
        # who need RT can re-enable it knowingly.
        CPUSchedulingPolicy = lib.mkForce "other";
        # AF_NETLINK: getifaddrs for NAT/interface detection (sofia stalls
        # on the first INVITE without it).
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];
      }
      // lib.optionalAttrs (cfg.recording.enable || cfg.fax.enable) {
        # FreeSWITCH runs as a DynamicUser whose only writable state is
        # /var/lib/freeswitch; recordings and fax TIFFs go to the shared
        # directory (written via the telephony group).
        SupplementaryGroups = [ "telephony" ];
        ReadWritePaths = [ recordingsDir ];
      }
      // lib.optionalAttrs useFsSecrets {
        # Secret-file mode: render the private config copy (ExecStartPre
        # above) and run against it. Mirrors the upstream ExecStart with
        # only -conf redirected; systemd hands the LoadCredential files
        # to the DynamicUser via $CREDENTIALS_DIRECTORY.
        LoadCredential = lib.mapAttrsToList (id: secret: "${id}:${secret.file}") fsSecrets;
        ExecStart = lib.mkForce (
          "${config.services.freeswitch.package}/bin/freeswitch -nf"
          + " -mod ${config.services.freeswitch.package}/lib/freeswitch/mod"
          + " -conf /var/lib/freeswitch/conf"
          + " -base /var/lib/freeswitch"
        );
      };
    };

    # Dynamic directory bridge (xml_curl mode only): answers FreeSWITCH's
    # mod_xml_curl directory lookups from webphone's internal directory
    # endpoint (session-derived credentials), loopback + shared secret
    # (Basic wire toward mod_xml_curl, see fs-directory.py), with the
    # static directory (scoped to the operator's fallback extensions) as
    # the fall-through binding.
    systemd.services.fs-directory = lib.mkIf (cfg.directory.mode == "xml_curl") {
      description = "FreeSWITCH directory bridge: xml_curl lookups answered from webphone's derived SIP credentials";
      after = [
        "network.target"
        "webphone.service"
      ];
      wantedBy = [ "multi-user.target" ];
      bindsTo = lib.optionals (config.services.webphone.enable or false) [ "webphone.service" ];
      environment = {
        WEBPHONE_URL = cfg.directory.bridge.webphoneUrl;
        PORT = toString cfg.directory.bridge.port;
      };
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${./fs-directory.py}";
        DynamicUser = true;
        LoadCredential = [
          "webphone_directory_secret:${cfg.directory.bridge.secretFile}"
        ];
        Restart = "on-failure";
        RestartSec = 3;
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

    # The derivation secret is ONE value on both sides of the seam: the
    # same file webphone reads (sip.credential_secret_file) is the
    # bridge's HTTP Basic password (mod_xml_curl 1.11.1 has no bearer
    # scheme; fs-directory.py compares the password half). Default-wire
    # it so an xml_curl deployment cannot half-configure the pair.
    services.webphone.settings.sip.credential_secret_file = lib.mkIf (
      cfg.directory.mode == "xml_curl" && (config.services.webphone.enable or false)
    ) (lib.mkDefault cfg.directory.bridge.secretFile);

    # Render the /recordings/ basic-auth file from the operator-supplied
    # password; nginx reads it at request time via the telephony group.
    # SINGLE-WRITER RULE (2026-10-07 race fix): this unit exists ONLY when
    # the operator API is off entirely — telephony-operator-auth owns the
    # shared htpasswd whenever it runs, because two un-ordered oneshots
    # truncate-writing the same file let boot order decide which
    # basic-auth surface loses its login. An oidc-mode recordings
    # surface renders no line at all, so the unit is absent then too.
    systemd.services.telephony-recordings-auth = lib.mkIf (recordingsBasicAuth && !operatorApiEnabled) {
      description = "Render basic-auth credentials for the recordings endpoint";
      wantedBy = [ "multi-user.target" ];
      after = [ "users-groups.service" ];
      before = [ "nginx.service" ];
      serviceConfig = oneshotHardening // {
        Type = "oneshot";
        ReadWritePaths = [ "/var/lib/telephony" ];
        ExecStart = pkgs.writeShellScript "telephony-recordings-auth" ''
          set -eu
          password=$(cat ${cfg.recording.serve.basicAuthPasswordFile})
          umask 027
          # nginx verifies $apr1$ hashes itself: the file holds no
          # plaintext password (the random salt changes the line per
          # render, the login does not depend on it).
          printf '%s:%s\n' ${lib.escapeShellArg cfg.recording.serve.basicAuthUser} \
            "$(${pkgs.openssl}/bin/openssl passwd -apr1 "$password")" > ${recordingsHtpasswd}
          ${pkgs.coreutils}/bin/chgrp telephony ${recordingsHtpasswd}
        '';
      };
    };

    # The one event-socket password file the Go apps read
    # (shared.eslPasswordFile): the webphone's native phone API reads it
    # as a plain file from its own process, the pbx-lens receives it as
    # a credential for its health cards. Rendered once at boot (the
    # password is stable) through an atomic rename, so no reader sees a
    # half-written file. The webphone unit REQUIRES it: a configured
    # phone_api block fails closed on an unreadable or empty file.
    systemd.services.telephony-esl-auth = lib.mkIf eslAuthNeeded {
      description = "Render the event-socket password file for the Go apps";
      wantedBy = [ "multi-user.target" ];
      after = [ "users-groups.service" ];
      before = [
        "webphone.service"
        "pbx-lens.service"
      ];
      requiredBy = lib.optionals webphoneReadsFs [ "webphone.service" ];
      serviceConfig = oneshotHardening // {
        Type = "oneshot";
        ReadWritePaths = [ "/var/lib/telephony" ];
        ExecStart = pkgs.writeShellScript "telephony-esl-auth" ''
          set -eu
          ${pkgs.coreutils}/bin/mkdir -p /var/lib/telephony
          umask 027
          : > ${eslPasswordFile}.tmp
          ${pkgs.coreutils}/bin/printf '%s\n' ${eventSocketPasswordShellArg} > ${eslPasswordFile}.tmp
          ${pkgs.coreutils}/bin/chown root:${eslAuthGroup} ${eslPasswordFile}.tmp
          ${pkgs.coreutils}/bin/chmod 0640 ${eslPasswordFile}.tmp
          ${pkgs.coreutils}/bin/mv ${eslPasswordFile}.tmp ${eslPasswordFile}
        '';
      };
    };

    # Operator window provisioning: the ESL password (the read-model API
    # drives the event socket for credential checks and health) and the
    # shared basic-auth htpasswd (recordings line when recording.serve is on,
    # operator line when the operator window is on — this unit is the
    # htpasswd's ONLY writer whenever it runs; see the single-writer rule
    # at telephony-recordings-auth).
    systemd.services.telephony-operator-auth = lib.mkIf operatorApiEnabled {
      description = "Render credentials for the telephony operator API";
      wantedBy = [ "multi-user.target" ];
      after = [ "users-groups.service" ];
      before = [ "nginx.service" ];
      serviceConfig = oneshotHardening // {
        Type = "oneshot";
        ReadWritePaths = [ "/var/lib/telephony" ];
        ExecStart = pkgs.writeShellScript "telephony-operator-auth" ''
          set -eu
          ${pkgs.coreutils}/bin/install -d -o root -g telephony -m 0750 ${operatorDir}
          umask 027
          printf '%s\n' ${eventSocketPasswordShellArg} > ${operatorDir}/esl-password
          ${pkgs.coreutils}/bin/chgrp telephony ${operatorDir}/esl-password
          # Shared htpasswd realm (single writer, see the rule at
          # telephony-recordings-auth): the recordings line truncates, the
          # operator line appends when both surfaces are on (append vs
          # truncate is decided HERE at eval time, so unit restarts stay
          # idempotent — no line ever accumulates). oidc-mode surfaces
          # contribute no line: the app owns the login there, and with
          # both surfaces in oidc mode the htpasswd never exists.
          ${lib.optionalString recordingsBasicAuth ''
            rpassword=$(cat ${cfg.recording.serve.basicAuthPasswordFile})
            printf '%s:%s\n' ${lib.escapeShellArg cfg.recording.serve.basicAuthUser} \
              "$(${pkgs.openssl}/bin/openssl passwd -apr1 "$rpassword")" > ${recordingsHtpasswd}
          ''}
          ${lib.optionalString operatorBasicAuth ''
            opassword=$(cat ${cfg.operator.apiPasswordFile})
            printf '%s:%s\n' ${lib.escapeShellArg cfg.operator.apiUser} \
              "$(${pkgs.openssl}/bin/openssl passwd -apr1 "$opassword")" \
              ${if recordingsBasicAuth then ">>" else ">"} ${recordingsHtpasswd}
          ''}
          ${lib.optionalString (recordingsBasicAuth || operatorBasicAuth) ''
            ${pkgs.coreutils}/bin/chgrp telephony ${recordingsHtpasswd}
          ''}
          ${lib.optionalString (cfg.operator.streamTokenSecretFile == null) ''
            # Stream-token HMAC key, group-readable by the operator API only
            # (umask 027 above -> 0640 root:root before the chgrp).
            if [ -n ${lib.escapeShellArg cfg.operator.streamTokenSecret} ]; then
              printf '%s\n' ${lib.escapeShellArg cfg.operator.streamTokenSecret} > ${operatorDir}/stream-token-secret
            else
              ${pkgs.coreutils}/bin/head -c 48 /dev/urandom \
                | ${pkgs.coreutils}/bin/base64 > ${operatorDir}/stream-token-secret
            fi
            ${pkgs.coreutils}/bin/chgrp telephony-fs ${operatorDir}/stream-token-secret
          ''}
        '';
      };
    };

    # The read-model API: a stdlib-only service rendering PBX state for
    # the webphone panels and the operator window. It reads FreeSWITCH's
    # DynamicUser-private state through a read-only bind (the
    # /var/lib/freeswitch symlink targets /var/lib/private, which is
    # 0700 root — the bind is the only non-root path in) and talks to
    # the loopback event socket directly (no fs_cli: the event-socket
    # password never rides a command line). Window, never editor: the
    # only state change it can make is a voicemail delete via
    # mod_voicemail's own vm_delete API.
    systemd.services.telephony-operator = lib.mkIf operatorApiEnabled {
      description = "Telephony read-model API (webphone voicemail/history, operator window)";
      wantedBy = [ "multi-user.target" ];
      after = [
        "freeswitch.service"
        "telephony-operator-auth.service"
      ]
      # Reading the bridge's JSONL needs its StateDirectory to exist;
      # both units start in the boot transaction, After= is enough.
      ++ lib.optionals smsStoreIsBridgeLog [ "telnyx-webhooks.service" ];
      wants = [ "freeswitch.service" ];
      serviceConfig = {
        Type = "simple";
        DynamicUser = true;
        # `telephony` carries the shared credentials (esl-password,
        # htpasswd); `telephony-fs` adds the FS-state ACLs and the
        # stream-token secret below — nginx holds only the former.
        SupplementaryGroups = [
          "telephony"
          "telephony-fs"
        ];
        # The read model needs FreeSWITCH's state tree (CDR CSV, voicemail
        # DB, message WAVs). The files physically live under
        # /var/lib/private/freeswitch (DynamicUser StateDirectory);
        # /var/lib/private is 0700 root:root, so the operator's dynamic
        # user cannot WALK to any mountpoint below it (os.path.exists
        # then reports False on EACCES — paid for twice in the operator
        # suite). Mounting onto /var/lib/freeswitch does not help either:
        # that name is a host SYMLINK into /var/lib/private, and the
        # bind destination follows it straight back into the trap.
        # Mount onto a fresh, collision-free path instead; the API args
        # use it (systemd creates the destination dir if missing).
        # Layer 3 (paid for in the same suite): the bind alone still
        # fails — FS-created subdirs (db/, storage/) are 0750 owned by
        # FreeSWITCH's ephemeral identity, unreadable for a second
        # dynamic user, and a Group= pin on freeswitch does NOT change
        # that (systemd 261 still created the files as nobody:nogroup).
        # telephony-fs-state-acl below grants the telephony-fs group read
        # via POSIX ACLs; this unit's SupplementaryGroups above makes
        # those ACLs effective for the API process.
        BindReadOnlyPaths = [
          "/var/lib/private/freeswitch:/var/lib/telephony/freeswitch-ro"
        ]
        ++ lib.optionals smsStoreIsBridgeLog [
          "${shared.messagingPrivateDir}:${shared.messagingRoDir}"
        ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
        ];
        IPAddressAllow = [ "localhost" ] ++ cfg.operator.oidc.egressCidrs;
        IPAddressDeny = [ "any" ];
        Restart = "on-failure";
        Environment = "PYTHONDONTWRITEBYTECODE=1";
        LoadCredential = lib.mkIf (cfg.operator.authMode == "oidc") [
          "oidc-client-secret:${cfg.operator.oidc.clientSecretFile}"
          "oidc-session-secret:${cfg.operator.oidc.sessionSecretFile}"
        ];
        ExecStart = "${operatorPackage}/bin/telephony-operator-api ${lib.concatStringsSep " " operatorApiArgs}";
      };
      # Native-OAuth mode (authMode "oidc"): the app owns the operator
      # login — it serves the webroot itself and gates /api/* with its
      # session. Secrets ride LoadCredential (the stable
      # /run/credentials/<unit>/ path); discovery inside the app is
      # lazy, so the unit never orders after the IdP.
      environment = lib.mkIf (cfg.operator.authMode == "oidc") {
        OPERATOR_WEBROOT = "${operatorPackage}/share/telephony-operator/webroot";
        OPERATOR_URL_PREFIX = "/operator";
        OIDC_ISSUER = cfg.operator.oidc.issuer;
        OIDC_CLIENT_ID = cfg.operator.oidc.clientId;
        OIDC_CLIENT_SECRET_FILE = "/run/credentials/telephony-operator.service/oidc-client-secret";
        OIDC_REDIRECT_URL =
          if cfg.operator.oidc.redirectUrl != null then
            cfg.operator.oidc.redirectUrl
          else
            "https://${cfg.domain}/operator/oidc/callback";
        OIDC_REQUIRED_GROUP = cfg.operator.oidc.requiredGroup;
        SESSION_SECRET_FILE = "/run/credentials/telephony-operator.service/oidc-session-secret";
      };
      # systemctl (unit states) and openssl (cert expiry) on PATH.
      path = [
        pkgs.systemd
        pkgs.openssl
      ];
    };

    # Read-only visibility of FreeSWITCH's state tree for the
    # telephony-fs group — whose members are the operator API and, when
    # it reads the CDR CSV, the pbx-lens index (nginx keeps `telephony`
    # and cannot read the FS tree; core.db holds the SIP credential
    # hashes). The API reads CDR CSV, voicemail DB and message WAVs
    # through its ro bind. FS creates its tree 0750 under an ephemeral
    # identity; default ACLs keep every future file readable for the
    # group without touching ownership. Runs after FS started (the tree
    # may still be mid-population: anything created later inherits the
    # default ACL from its parent, so the race is safe in both orders).
    # Validation: operator VM suite — summary flips 500→200 exactly when
    # these ACLs are applied; lens VM suite — export.jsonl carries the
    # placed call.
    systemd.services.telephony-fs-state-acl = lib.mkIf fsAclNeeded {
      description = "Grant the operator API group read access to FreeSWITCH state";
      wantedBy = [ "multi-user.target" ];
      after = [ "freeswitch.service" ];
      wants = [ "freeswitch.service" ];
      serviceConfig = oneshotHardening // {
        Type = "oneshot";
        ReadWritePaths = [ "/var/lib/private/freeswitch" ];
        ExecStart = pkgs.writeShellScript "telephony-fs-state-acl" ''
          ${pkgs.acl}/bin/setfacl -R -m g:telephony-fs:rX /var/lib/private/freeswitch
          ${pkgs.findutils}/bin/find /var/lib/private/freeswitch -type d \
            -exec ${pkgs.acl}/bin/setfacl -m d:g:telephony-fs:rX {} +
          # The SIP credential hashes in core.db are not operator state:
          # the group loses the access the tree-wide grant gave it.
          for db in /var/lib/private/freeswitch/core.db*; do
            if [ -e "$db" ]; then
              ${pkgs.acl}/bin/setfacl -m g:telephony-fs:- "$db"
            fi
          done
        '';
      };
    };

    # Same pattern for the messaging bridge's state dir when the operator
    # reads the bridge's JSONL (the derived operator.smsMessageStore
    # default): the bridge is a DynamicUser, so today's 0644 files are
    # only reachable through the operator's ro bind — and any future
    # UMask tightening on the bridge unit would otherwise break the SMS
    # tab SILENTLY (os.path.exists reports False on EACCES). Default
    # ACLs keep every future file group-readable without touching
    # ownership. Runs after the bridge started; races are safe in both
    # orders (later files inherit the default ACL). The text agent's
    # conversation reader reaches the JSONL through the same bind +
    # group pair, so its enable flag keeps the unit alive too.
    systemd.services.telephony-sms-store-acl =
      lib.mkIf ((operatorApiEnabled && smsStoreIsBridgeLog) || cfg.textagent.enable || lensReadsMessaging)
        {
          description = "Grant the operator API / text agent / pbx-lens group read access to the messaging bridge's state";
          wantedBy = [ "multi-user.target" ];
          after = [ "telnyx-webhooks.service" ];
          wants = [ "telnyx-webhooks.service" ];
          serviceConfig = oneshotHardening // {
            Type = "oneshot";
            ReadWritePaths = [ shared.messagingPrivateDir ];
            ExecStart = pkgs.writeShellScript "telephony-sms-store-acl" ''
              ${pkgs.acl}/bin/setfacl -R -m g:telephony-fs:rX ${shared.messagingPrivateDir}
              ${pkgs.findutils}/bin/find ${shared.messagingPrivateDir} -type d \
                -exec ${pkgs.acl}/bin/setfacl -m d:g:telephony-fs:rX {} +
            '';
          };
        };

    # Retention: prune recordings past their window (find -mtime +N means
    # "older than roughly N days"; the timer makes the guarantee "at least").
    systemd.services.telephony-recording-retention = lib.mkIf (cfg.recording.retentionDays != null) {
      description = "Delete call recordings past their retention window";
      serviceConfig = oneshotHardening // {
        Type = "oneshot";
        ReadWritePaths = [ "/var/lib/telephony" ];
        ExecStart = pkgs.writeShellScript "telephony-recording-retention" ''
          exec ${pkgs.findutils}/bin/find ${recordingsDir} -type f -name '*.wav' \
            -mtime +${toString cfg.recording.retentionDays} -delete
        '';
      };
    };

    systemd.timers.telephony-recording-retention = lib.mkIf (cfg.recording.retentionDays != null) {
      description = "Prune old call recordings daily";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
      };
    };

    # Provision the ACME certificate to FreeSWITCH's SIP-over-TLS listener:
    # sofia reads agent.pem (cert+key) and cafile.pem from tls-cert-dir.
    systemd.services.telephony-fs-cert = lib.mkIf (cfg.tls.mode == "acme") {
      description = "Provision ACME certificate to FreeSWITCH SIP TLS";
      wantedBy = [ "multi-user.target" ];
      after = [ "acme-finished-${cfg.domain}.service" ];
      wants = [ "acme-finished-${cfg.domain}.service" ];
      before = [ "freeswitch.service" ];
      serviceConfig = {
        Type = "oneshot";
        # A hung script here holds the ordered freeswitch start job — and
        # through it multi-user.target — hostage; bound the whole thing.
        timeoutStartSec = 120;
        # No ProtectSystem here: the unit creates /var/lib/freeswitch/tls-certs
        # before FreeSWITCH's DynamicUser StateDirectory exists.
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
        ];
        ExecStart = renderFsCert;
      };
    };

    # Renewal: when ACME rotates the certificate, re-provision (the service
    # restarts the freeswitch unit so the TLS listeners pick up the new
    # material; see the script for why in-process profile restarts do not
    # work in this build).
    systemd.paths.telephony-fs-cert = lib.mkIf (cfg.tls.mode == "acme") {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = "/var/lib/acme/${cfg.domain}/cert.pem";
    };
  };
}
