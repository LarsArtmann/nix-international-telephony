# Interface of services.telephony: the core options. Part of the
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
    shared
    soundsPkg
    ipv4Cidr
    conferenceType
    ivrType
    ;
in
{
  options.services.telephony = {
    enable = lib.mkEnableOption "the telephony stack (FreeSWITCH PBX, WebRTC webphone, STUN/TURN)";

    domain = lib.mkOption {
      type = lib.types.str;
      default = "pbx.example.com";
      description = ''
        SIP domain and HTTPS server name. Phones and browsers connect to this
        name; it must resolve to this host.
      '';
    };

    eventSocketPassword = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password for the FreeSWITCH event socket (used by fs_cli). The socket
        only listens on 127.0.0.1. Must be set explicitly (or use
        eventSocketPasswordFile).
      '';
    };

    eventSocketPasswordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/secrets/telephony-event-socket";
      description = ''
        Absolute path to a runtime file (sops-nix/agenix-rendered)
        containing the event-socket password (single line). Replaces
        eventSocketPassword; set exactly one of the two. The password is
        substituted into the FreeSWITCH config at service start and never
        lands in the Nix store.
      '';
    };

    natAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "203.0.113.10";
      description = ''
        Public IP address to advertise in SDP and SIP when running behind NAT.
        Leave null when the host itself has the public address.
      '';
    };

    natSipAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "sip.example.com";
      description = ''
        Public address advertised in SIP (Via/Contact) when it differs from
        the RTP address — e.g. asymmetric NAT or a separate SIP edge proxy.
        Defaults to natAddress (or the local address when that is null).
      '';
    };

    natRtpAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "203.0.113.10";
      description = ''
        Public address advertised in SDP (media) when it differs from the
        SIP address — e.g. a media relay in front of the PBX. Defaults to
        natAddress (or the local address when that is null).
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open firewall ports for SIP, RTP, HTTPS and STUN/TURN.";
    };

    firewall.restrictExternalTo = lib.mkOption {
      type = lib.types.listOf ipv4Cidr;
      default = [ ];
      example = [ "203.0.113.0/24" ];
      description = ''
        Restrict the carrier-facing SIP ports (5080 and, when set,
        trunkProfilePort; TCP and UDP) to these source IPv4 CIDRs — your
        ITSP's addresses. With an empty list 5080 stays open to all
        sources; pair this with gateway.allowedCidrs so non-listed
        sources are also rejected at the SIP layer.

        NFTables-only: a non-empty list DROPS the carrier-facing ports
        from the module's allowed firewall ports and re-admits the CIDRs
        through networking.firewall.extraInputRules, which the iptables
        backend (networking.nftables.enable = false) never evaluates —
        the ports would be black-holed with no error anywhere. On the
        iptables backend keep this empty and restrict them yourself via
        networking.firewall.extraCommands.
      '';
    };

    trunkProfilePort = lib.mkOption {
      type = lib.types.nullOr lib.types.port;
      default = null;
      example = 5090;
      description = ''
        Port of a dedicated outbound sofia profile (named "trunk") that
        hosts every gateway. null keeps the classic shape: the gateways
        ride the external profile, so outbound INVITEs egress the same
        socket inbound calls arrive on.

        Set this when your ITSP matches the source IP:port tuple to a
        connection before honoring credentials — the Telnyx FQDN
        connection class: outbound INVITEs leaving the inbound profile's
        registered tuple are attributed to the inbound connection and
        rejected with a generic 403 CALL_REJECTED, destination- and
        route-independently (proven by the 2026-11-18 source-port
        bisect, pbx-artmann docs/evidence/2026-11-18-trunk-source-port).
        With the split, the gateways' INVITEs egress their own port and
        the digest credential decides the connection; inbound delivery
        keeps targeting external. Reserve a port outside the module's
        own SIP ports (5060/5061/5080) — asserted.
      '';
    };

    conferences = lib.mkOption {
      type = lib.types.attrsOf conferenceType;
      default = { };
      example = {
        sales = {
          extension = "5000";
          pin = "3141";
        };
      };
      description = ''
        Conference rooms (mod_conference): dial the extension to join;
        with a pin set, callers are prompted for it before joining.
      '';
    };

    ivrs = lib.mkOption {
      type = lib.types.attrsOf ivrType;
      default = { };
      example = {
        main = {
          extension = "4000";
          greetingSound = "en/us/callie/ivr/8000/ivr-menu.wav";
          entries = {
            "1".destination = "1000";
            "2".destination = "2000";
          };
          fallbackDestination = "2000";
        };
      };
      description = ''
        Declarative IVR menus: dial the extension, hear the greeting,
        press a key (terminated by #) and land at the mapped
        destination. Implemented with play_and_get_digits + dialplan
        routing — no extra FreeSWITCH modules.
      '';
    };

    directory.mode = lib.mkOption {
      type = lib.types.enum [
        "static"
        "xml_curl"
      ];
      default = "static";
      description = ''
        How FreeSWITCH validates SIP REGISTER credentials. ``static``
        (default) is the historical behavior: the generated
        directory/default.xml carries every extension's password and
        nothing else changes — byte-identical config. ``xml_curl`` loads
        mod_xml_curl and answers REGISTER-time directory lookups through
        the fs-directory bridge (``directory.bridge.*``), which proxies
        webphone's session-derived credentials: the directory password
        never reaches the browser and logout revokes at the next
        REGISTER. Only the extensions named in
        ``directory.staticFallbackExtensions`` stay in the static
        directory under xml_curl mode (operator phones, ring groups) —
        everyone else exists solely as live webphone sessions.
      '';
    };

    directory.bridge.port = lib.mkOption {
      type = lib.types.port;
      # 8074, not 8071: the operator API defaults to 8071 (operator.port)
      # and two loopback listeners on one port crash-loop the second to
      # start.
      default = 8074;
      description = "Loopback port the fs-directory bridge listens on.";
    };

    directory.bridge.webphoneUrl = lib.mkOption {
      type = lib.types.str;
      default = shared.webphoneUpstream;
      defaultText = lib.literalExpression "http://127.0.0.1:<port from services.webphone.settings.addr>";
      example = "http://127.0.0.1:8080";
      description = ''
        Base URL of the webphone instance the bridge queries (its
        ``GET /internal/directory/{extension}``). Must be reachable on
        loopback from the bridge service.
      '';
    };

    directory.bridge.secretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/webphone-directory-secret";
      description = ''
        Runtime file carrying the SIP credential-derivation secret
        (single line) — the SAME value webphone runs under
        (``services.webphone.settings.sip.credential_secret_file``; the
        module wires that file through by default). Required when
        directory.mode is xml_curl; mounted via LoadCredential into the
        bridge, spliced into FreeSWITCH's xml_curl binding as its HTTP
        Basic password (``webphone:<secret>`` — mod_xml_curl 1.11.1 has
        no bearer scheme; the bridge compares the password half).
      '';
    };

    directory.staticFallbackExtensions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "9900"
        "9901"
      ];
      description = ''
        Extension numbers that keep their STATIC directory entry when
        directory.mode is xml_curl — operator phones and ring-group
        members whose credentials must not depend on a webphone session.
        Under xml_curl every other extension exists only as a live
        webphone session (logout = no REGISTER). Ignored in static mode.
      '';
    };

    callerIdRoutes = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            destinationPrefix = lib.mkOption {
              type = lib.types.strMatching "^\\+?[0-9]{2,4}$";
              description = "Destination number prefix that triggers this route (e.g. \"+49\" for Germany).";
            };
            callerId = lib.mkOption {
              type = lib.types.strMatching "^\\+?[0-9]{3,15}$";
              description = "Caller-id number presented on calls to matching destinations (E.164; must be a number the provider authorizes).";
            };
          };
        }
      );
      default = [ ];
      example = [
        {
          destinationPrefix = "+49";
          callerId = "+496920085788";
        }
      ];
      description = ''
        Destination-aware caller-id overrides for outbound PSTN calls: a
        dialled number starting with the prefix presents the listed caller
        id instead of the gateway's callerIdNumber, so callers into that
        country appear local (local presence lifts answer rates; the
        provider must authorize the number — Telnyx allows account-owned
        numbers, foreign ones die with D36). Overlapping prefixes render
        shortest-prefix first as continue="true" extensions: every
        matching route runs, so the most specific match applies last and
        wins.
      '';
    };

    extraConfigFiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      example = {
        "sip_profiles/custom.xml" = ./custom-profile.xml;
      };
      description = ''
        Escape hatch for FreeSWITCH configuration this module does not
        model: extra files merged into the generated config directory.
        Keys are paths relative to the FreeSWITCH conf directory (e.g.
        "autoload_configs/my.conf.xml", "dialplan/extra.xml"); values are
        files. A key that collides with a generated file REPLACES it —
        overriding e.g. "dialplan/default.xml" silently discards the
        generated dialplan, so prefer additive keys. Keys must be relative
        paths without ".." components.
      '';
    };

    generatedPublicDialplan = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      description = ''
        The generated dialplan/public.xml content as a pure string. The
        configDir value for the same file is a store path, so eval-only
        assertions must read this instead (readFile on the store path
        would force a build and break eval-only checks).
      '';
    };

    state.paths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = ''
        Module-owned /var/lib state worth snapshotting for disaster
        recovery; a plain file copy is safe for every entry. Read-only and
        derived — the module owns these paths and updates the list when
        they move, so backup tooling never hardcodes them. FreeSWITCH runs
        as a DynamicUser: its state lives under /var/lib/private/freeswitch
        (the /var/lib/freeswitch symlink is not followed by cp/tar).
      '';
    };

    state.sqliteDatabases = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = ''
        Live SQLite databases under module-owned state — a raw copy can
        tear mid-transaction; snapshot these with sqlite3 ".backup" (or an
        equivalent consistent-snapshot mechanism). Read-only and derived.
      '';
    };

    state.messagingMediaDir = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      description = ''
        Directory the messaging bridge stages outbound MMS media in (TTL
        swept by the bridge). Useful as a size-watch target: unbounded
        growth means the sweep broke. Read-only and derived.
      '';
    };

    rtp = {
      startPort = lib.mkOption {
        type = lib.types.port;
        default = 16384;
        description = "First UDP port used for RTP media.";
      };
      endPort = lib.mkOption {
        type = lib.types.port;
        default = 16584;
        description = "Last UDP port used for RTP media (~2 ports per call leg).";
      };
    };

    sounds.package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = soundsPkg;
      defaultText = lib.literalExpression "pkgs.callPackage ../../packages/sounds.nix { }";
      description = ''
        FreeSWITCH prompt and music-on-hold package. Without it voicemail
        prompts are silent; setting null drops the prompts from the store
        closure (the default ships them).
      '';
    };
  };
}
