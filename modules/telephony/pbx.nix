# FreeSWITCH wiring: generated XML config, the hardened service unit,
# call recordings (shared dir, retention) and the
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
    oneshotHardening
    gatewaysForFs
    fsSecrets
    fsPlaceholder
    useFsSecrets
    renderedExtensions
    faxDir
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
          inherit (cfg.agent)
            extension
            answerDids
            accountcode
            voicemailMember
            ;
          languagesByDid = cfg.agent.languageByDid;
          greetingsByDid = cfg.agent.greetingByDid;
        }
      else
        null;
  };

  # The pbx-lens index reads FreeSWITCH's CDR CSV through a ro-bind +
  # group-ACL path (lens.cdrFile set to the freeswitch-ro path) — without
  # it the lens's own DynamicUser cannot walk /var/lib/private (0700
  # root).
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
  # a deployment that runs without the lens.
  webphoneReadsFs = cfg.webphone.enable && cfg.webphone.phoneApi.enable;
  # The pbx-lens health cards dial the same event socket. The rendered
  # file is read by the webphone PROCESS, so its group is `webphone`
  # only when the webphone does; the lens receives it as a credential,
  # which systemd reads as root.
  lensHealth = cfg.pbx-lens.enable && cfg.pbx-lens.health.enable;
  eslAuthNeeded = webphoneReadsFs || lensHealth;
  eslAuthGroup = if webphoneReadsFs then "webphone" else "root";
  # The render reads the password before writing anything: a missing or
  # empty source fails the unit (`set -e` on the read, the explicit
  # empty check), so no reader ever sees an empty password file.
  eslPasswordSource =
    if cfg.eventSocketPasswordFile != null then
      cfg.eventSocketPasswordFile
    else
      "the inline eventSocketPassword option";
  readEslPassword =
    if cfg.eventSocketPasswordFile != null then
      "password=$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg cfg.eventSocketPasswordFile})"
    else
      "password=${lib.escapeShellArg cfg.eventSocketPassword}";
  # The text agent's SupplementaryGroups carries telephony-fs for the
  # bridge-JSONL ACLs, so its enable flag creates the group too.
  fsAclNeeded = webphoneReadsFs || lensReadsFs || cfg.textagent.enable || lensReadsMessaging;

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

    # Group shared by FreeSWITCH (writes recordings and fax TIFFs), the
    # fax feed, the agents and the pbx-lens (reads the recordings tree).
    users.groups.telephony = { };

    # Group holding the FreeSWITCH-state and messaging-state read ACLs:
    # the webphone's phone API, the pbx-lens and the text agent sit here.
    # nginx deliberately has no seat — it must not read the FS state tree
    # (core.db holds the SIP credential hashes).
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

    # The one event-socket password file the Go apps read
    # (shared.eslPasswordFile): the webphone's native phone API reads it
    # as a plain file from its own process, the pbx-lens receives it as
    # a credential for its health cards. Rendered once at boot (the
    # password is stable) through an atomic rename, so no reader sees a
    # half-written file. The webphone unit is ordered after it and
    # wants it; a configured phone_api block fails closed on an
    # unreadable or empty file. A missing or empty source FAILS the
    # unit: an empty render would read as success here and fail only
    # inside the Go apps.
    systemd.services.telephony-esl-auth = lib.mkIf eslAuthNeeded {
      description = "Render the event-socket password file for the Go apps";
      # The webphone wants (not requires) the render: a render that
      # fails in the boot transaction (its secret not on disk yet) must
      # not cancel the webphone's start for good. The webphone starts,
      # fails closed on its own missing password file and restarts; every
      # restart pulls this unit again, so a provisioner that is merely
      # late is picked up without a reboot. With the file in place the
      # order is unchanged: render, then webphone.
      wantedBy = [ "multi-user.target" ] ++ lib.optionals webphoneReadsFs [ "webphone.service" ];
      after = [ "users-groups.service" ];
      before = [
        "webphone.service"
        "pbx-lens.service"
      ];
      serviceConfig = oneshotHardening // {
        Type = "oneshot";
        ReadWritePaths = [ "/var/lib/telephony" ];
        ExecStart = pkgs.writeShellScript "telephony-esl-auth" ''
          set -eu
          ${pkgs.coreutils}/bin/mkdir -p /var/lib/telephony
          ${readEslPassword}
          if [ -z "$password" ]; then
            echo "telephony-esl-auth: ${eslPasswordSource} is empty; the event-socket password file must hold its line before this unit runs" >&2
            exit 1
          fi
          umask 027
          ${pkgs.coreutils}/bin/printf '%s\n' "$password" > ${eslPasswordFile}.tmp
          ${pkgs.coreutils}/bin/chown root:${eslAuthGroup} ${eslPasswordFile}.tmp
          ${pkgs.coreutils}/bin/chmod 0640 ${eslPasswordFile}.tmp
          ${pkgs.coreutils}/bin/mv ${eslPasswordFile}.tmp ${eslPasswordFile}
        '';
      };
    };

    # Read-only visibility of FreeSWITCH's state tree for the
    # telephony-fs group — whose members are the webphone's phone API
    # (voicemail DB, CDR CSV, message WAVs) and, when it reads the CDR
    # CSV, the pbx-lens index (nginx keeps `telephony` and cannot read
    # the FS tree; core.db holds the SIP credential hashes). FS creates
    # its tree 0750 under an ephemeral identity; default ACLs keep every
    # future file readable for the group without touching ownership.
    # Runs after FS started (the tree may still be mid-population:
    # anything created later inherits the default ACL from its parent,
    # so the race is safe in both orders). Validation: phone-API VM
    # suite — the summary answers 200 exactly when these ACLs are
    # applied; lens VM suite — export.jsonl carries the placed call.
    systemd.services.telephony-fs-state-acl = lib.mkIf fsAclNeeded {
      description = "Grant the telephony-fs group read access to FreeSWITCH state";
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
          # The SIP credential hashes in core.db are no reader's state:
          # the group loses the access the tree-wide grant gave it.
          for db in /var/lib/private/freeswitch/core.db*; do
            if [ -e "$db" ]; then
              ${pkgs.acl}/bin/setfacl -m g:telephony-fs:- "$db"
            fi
          done
        '';
      };
    };

    # Same pattern for the messaging bridge's state dir when the text
    # agent or the pbx-lens reads the bridge's JSONL: the bridge is a
    # DynamicUser, so its 0644 files are only reachable through a
    # reader's ro bind — and any future UMask tightening on the bridge
    # unit would otherwise break the reader SILENTLY (os.path.exists
    # reports False on EACCES). Default ACLs keep every future file
    # group-readable without touching ownership. Runs after the bridge
    # started; races are safe in both orders (later files inherit the
    # default ACL). The text agent's conversation reader and the lens's
    # webhook poller reach the JSONL through the same bind + group pair,
    # so either enable flag keeps the unit alive.
    systemd.services.telephony-sms-store-acl = lib.mkIf (cfg.textagent.enable || lensReadsMessaging) {
      description = "Grant the text agent / pbx-lens group read access to the messaging bridge's state";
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
