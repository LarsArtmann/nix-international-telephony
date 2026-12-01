# Interface of services.telephony: every option plus the submodule types
# they are built from. Wiring lives in the sibling files (see default.nix).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.telephony;

  # Derived values with one home (the webphone listener follows
  # services.webphone.settings.addr); option defaults read them from here.
  shared = import ./shared.nix { inherit config lib; };

  soundsPkg = pkgs.callPackage ../../packages/sounds.nix { };

  digitString = lib.types.strMatching "^[0-9]+$";

  # ONE type per vocabulary shape (docs/DOMAIN_LANGUAGE.md): an IPv4
  # host address or CIDR (each octet 0-255, prefix 0-32), and an E.164
  # number with the leading plus. Strict at eval: a consumer typo fails
  # here, never at the socket bind.
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
  ipv4Cidr = lib.types.strMatching "^${octet}(\\.${octet}){3}(/([1-9]|[12][0-9]|3[0-2]))?$";
  e164 = lib.types.strMatching "^\\+[0-9]{6,15}$";

  conferenceType = lib.types.submodule {
    options = {
      extension = lib.mkOption {
        type = digitString;
        description = "Number callers dial to join this room.";
      };
      profile = lib.mkOption {
        type = lib.types.str;
        default = "default";
        description = ''
          mod_conference profile from conference.conf.xml (the vanilla
          "default" ships music-on-hold while alone and a sane mix).
        '';
      };
      pin = lib.mkOption {
        type = lib.types.nullOr digitString;
        default = null;
        description = "PIN callers must enter to join (null = open room).";
      };
    };
  };

  ivrEntryType = lib.types.submodule {
    options = {
      destination = lib.mkOption {
        type = lib.types.str;
        description = ''
          Where this key routes: an extension number, a ring group, the
          echo test (9196), or any PSTN number the dialplan can handle.
        '';
      };
    };
  };

  ivrType = lib.types.submodule {
    options = {
      extension = lib.mkOption {
        type = digitString;
        description = "Number callers dial to reach this menu.";
      };
      greetingSound = lib.mkOption {
        type = lib.types.str;
        default = "tone_stream://%(1000,0,640)";
        description = ''
          Sound played before digit collection: a tone_stream pattern
          (default beep) or a sound file path under the configured
          sounds package, e.g. "en/us/callie/ivr/8000/ivr-menu.wav"
          (see services.telephony.sounds.package).
        '';
      };
      invalidSound = lib.mkOption {
        type = lib.types.str;
        default = "tone_stream://%(400,0,480)";
        description = "Sound played for an unmatched key before re-collecting.";
      };
      timeoutSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 6;
        description = "Seconds to wait for each keypress before re-prompting.";
      };
      maxTries = lib.mkOption {
        type = lib.types.ints.between 1 9;
        default = 3;
        description = "Collection attempts (initial + re-prompts) before the fallback.";
      };
      entries = lib.mkOption {
        type = lib.types.attrsOf ivrEntryType;
        description = ''
          Key-to-destination mapping. Keys are digit strings, optionally
          with `*` (e.g. "1", "42", "*1"); callers finish multi-digit
          keys with # or the collect timeout. `#` itself terminates
          input and cannot be a menu key.
        '';
      };
      fallbackDestination = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Destination for wrong/absent input after maxTries. null hangs
          up (operator-friendly menus usually point this at a ring
          group).
        '';
      };
    };
  };

  extensionType = lib.types.submodule {
    options = {
      password = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "SIP secret for this extension. Set exactly one of password/passwordFile.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/secrets/telephony-ext-1000";
        description = ''
          Absolute path to a runtime file (e.g. rendered by sops-nix or
          agenix at activation) containing this extension's SIP secret
          (single line). When set it replaces password and the secret
          never lands in the world-readable Nix store: the generated
          directory XML carries a placeholder that the freeswitch unit
          substitutes from the file at service start.
        '';
      };
      displayName = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Caller-id name presented by this extension. Defaults to \"Extension <number>\“.";
      };
      allowInternational = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether this extension may dial international/PSTN numbers via the gateway.";
      };
      vmPassword = lib.mkOption {
        type = lib.types.nullOr digitString;
        default = null;
        description = "Voicemail PIN. Defaults to the extension number.";
      };
      vmEmail = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "alice@example.com";
        description = ''
          Email address new voicemails are sent to (mod_voicemail's
          vm-mailto). Requires a working mailer: set
          voicemail.mailerCommand (e.g. msmtp) or wire mailer-app in
          switch.conf.xml yourself.
        '';
      };
      callerIdNumber = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "+441632960961";
        description = ''
          Outbound caller-id number for PSTN calls from this extension,
          overriding the gateway's DID (some providers allow per-account
          numbers; check yours).
        '';
      };
    };
  };

  ringGroupType = lib.types.submodule {
    options = {
      members = lib.mkOption {
        type = lib.types.nonEmptyListOf digitString;
        description = "Extensions rung simultaneously when this group is dialled.";
      };
      timeoutSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = "Seconds to ring before falling through to voicemail.";
      };
      voicemailMember = lib.mkOption {
        type = lib.types.nullOr digitString;
        default = null;
        description = "Member whose voicemail answers unanswered group calls. Defaults to the first member.";
      };
      timeWindow = {
        days = lib.mkOption {
          type = lib.types.listOf (
            lib.types.enum [
              "sun"
              "mon"
              "tue"
              "wed"
              "thu"
              "fri"
              "sat"
            ]
          );
          default = [
            "mon"
            "tue"
            "wed"
            "thu"
            "fri"
          ];
          description = "Days of the week the group rings (server local time, i.e. time.timeZone — FreeSWITCH evaluates the hour window in the host zone).";
        };
        startHour = lib.mkOption {
          type = lib.types.ints.between 0 23;
          default = 9;
          description = "First hour (inclusive) of the ringing window.";
        };
        endHour = lib.mkOption {
          type = lib.types.ints.between 0 23;
          default = 17;
          description = "Last hour (inclusive) of the ringing window.";
        };
        afterHoursDestination = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Where calls go outside the window (evenings/weekends): an
            extension, ring group, or any dialplan destination (e.g. an
            IVR announcing "we are closed"). null (default) disables
            time routing — the group rings around the clock.
          '';
        };
      };
    };
  };

  # One email's extension mapping for the passwordless login modes
  # (passkey + OIDC). Shared by services.telephony.webphone.users and the
  # historical passkey.users so both modes read ONE shape.
  webphoneAuthUserType = lib.types.submodule {
    options = {
      extensions = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.str;
        example = [
          "1000"
          "2000"
        ];
        description = ''
          Extensions this email may sign in as. The FIRST one binds the
          session (all stores are extension-scoped); every listed
          extension's DID renders in the whoami line. Each must be defined
          in services.telephony.extensions and resolve a password file
          (asserted).
        '';
      };
      displayName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Human name the whoami line leads with for this user.";
      };
    };
  };

  contactType = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Display name shown in the webphone contacts list.";
      };
      number = lib.mkOption {
        type = lib.types.str;
        description = "Dialable number: an extension, ring group, or full PSTN number (E.164 with +).";
      };
    };
  };

  gatewayType = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.strMatching "^[A-Za-z0-9_-]+$";
        default = "itsp";
        description = "FreeSWITCH gateway name used in the dialplan.";
      };
      proxy = lib.mkOption {
        type = lib.types.str;
        description = "ITSP SIP proxy, e.g. sip.provider.example or sip.provider.example:5060.";
      };
      realm = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Authentication realm. Defaults to the proxy host.";
      };
      username = lib.mkOption {
        type = lib.types.str;
        description = "SIP username assigned by the provider.";
      };
      password = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "SIP secret assigned by the provider. Set exactly one of password/passwordFile.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/secrets/telephony-gateway-itsp";
        description = ''
          Absolute path to a runtime file (sops-nix/agenix-rendered)
          containing the provider SIP secret (single line). When set it
          replaces password and the secret never lands in the store; the
          generated gateway XML carries a placeholder substituted at
          service start.
        '';
      };
      register = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Register with the provider (most ITSPs require this).";
      };
      retrySeconds = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 3600);
        default = null;
        example = 15;
        description = ''
          Base seconds between REGISTER retries, wired as the gateway
          param retry-seconds. FreeSWITCH's default is 30 and it grows
          linearly per consecutive failure (retry-seconds x failures):
          a provider whose load-balancer intermittently re-challenges
          REGISTERs (Telnyx observed doing so 2026-09-18) then stays
          "down" for minutes between attempts. A low value keeps the
          retry cadence tight through bad streaks. Null omits the param
          (FreeSWITCH default).
        '';
      };
      priority = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 100;
        description = ''
          Outbound routing priority: lower numbers are tried first
          (least-cost routing across gateways).
        '';
      };
      allowedCidrs = lib.mkOption {
        type = lib.types.listOf ipv4Cidr;
        default = [ ];
        example = [ "203.0.113.0/24" ];
        description = ''
          Source addresses of the provider, as IPv4 CIDRs (host addresses
          allowed). When non-empty, inbound calls on the external profile
          are checked against an ACL restricted to these addresses:
          INVITEs from anywhere else are rejected before the dialplan.
          Empty disables the ACL; restrict reachability with the firewall
          (services.telephony.firewall.restrictExternalTo) instead.
        '';
      };
      callerIdNumber = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Outbound caller-id number (usually your DID).";
      };
      dialPrefix = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Prefix added to dialled PSTN numbers, e.g. \"+\" or \"00\" depending on the provider.";
      };
      did = lib.mkOption {
        type = digitString;
        description = "Inbound number (DID) the provider sends.";
      };
      didDestination = lib.mkOption {
        type = digitString;
        description = ''
          Extension or ring group that answers calls to the DID.
          Also attributes the CDR row: inbound calls are stamped with the
          destination's accountcode (the extension itself, or a ring
          group's voicemail member) so they appear in that extension's
          phone-API History; any other destination is left unstamped.
        '';
      };
      fromUser = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional From-user override for outbound calls.";
      };
      fromDomain = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional From-domain override for outbound calls.";
      };
      gwAuthAcl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "trusted-itsp";
        description = ''
          Network-list name (acl.conf.xml) that digest-challenge sources
          for this gateway must match, wired as the gateway param
          gw-auth-acl. FreeSWITCH gates a gateway's challenge credentials
          on the challenge arriving from an address the proxy hostname
          resolves to AT CHALLENGE TIME (is_legitimate_gateway); providers
          whose proxy DNS rotates between edges (Telnyx round-robins
          sip.telnyx.com between at least two anycast edges) fail that
          comparison and every outbound call dies with "Cannot locate any
          authentication credentials" -> MANDATORY_IE_MISSING. Setting
          gw-auth-acl replaces the DNS comparison with an ACL match.
          Currently the only emitted list is trusted-itsp, built from
          allowedCidrs, so set those too.
        '';
      };
      inviteIdentityHeader = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Send this gateway's own username as the X-Telnyx-Username header
          on every outbound INVITE. Telnyx's screening (thread 2026-11-05/06,
          ticket 832080) is NOT source-IP based: INVITEs that
          digest-authenticate without identifying the connection answer 403
          CALL_REJECTED because no call record is created. The username is
          already in the digest; carrying it in this header attributes the
          call to the connection. Rendered as a gateway variables entry
          (sip_h_X-Telnyx-Username), so the header value can never drift
          from the credentials — set the flag, never copy the username.
        '';
      };
      extraInviteHeaders = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          "X-Carrier-Tag" = "least-cost";
        };
        description = ''
          Custom headers added to every outbound INVITE through this
          gateway, rendered as FreeSWITCH gateway variables
          (sip_h_<Header>). Composes with inviteIdentityHeader, which
          reserves X-Telnyx-Username — a same-named entry here is an
          eval error (ambiguous identity).
        '';
      };
      faxDid = lib.mkOption {
        type = lib.types.nullOr digitString;
        default = null;
        description = ''
          DID dedicated to inbound fax for this trunk (requires
          services.telephony.fax.enable). The provider must route this
          number to the PBX; inbound calls to it run mod_spandsp's rxfax
          and land as TIFF files under the recordings fax directory.
        '';
      };
    };
  };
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

    extensions = lib.mkOption {
      type = lib.types.attrsOf extensionType;
      default = { };
      example = {
        "1000" = {
          password = "s3cret";
          displayName = "Alice";
        };
      };
      description = "SIP extensions (directory users), keyed by number.";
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
      # 8074, not 8071: the operator API owns 8071 (shared.nix) and two
      # loopback listeners on one port crash-loop the second to start.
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

    ringGroups = lib.mkOption {
      type = lib.types.attrsOf ringGroupType;
      default = { };
      example = {
        "2000" = {
          members = [
            "1000"
            "1001"
          ];
          timeoutSec = 25;
        };
      };
      description = "Virtual numbers that ring several extensions simultaneously.";
    };

    gateways = lib.mkOption {
      type = lib.types.attrsOf gatewayType;
      default = { };
      description = ''
        SIP trunks to ITSPs for inbound and outbound international/PSTN
        calls, keyed by gateway name. Outbound calls fail over across
        gateways in ascending priority; inbound calls route per-gateway
        DID. With no gateways, dialling PSTN numbers answers 503.
      '';
    };

    gateway = lib.mkOption {
      type = lib.types.nullOr gatewayType;
      default = null;
      description = ''
        Deprecated single-trunk form; equivalent to
        gateways.''${name}. Prefer services.telephony.gateways.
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

    voicemail = {
      mailerCommand = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = lib.literalExpression "pkgs.msmtp";
        description = ''
          Program FreeSWITCH pipes outgoing voicemail emails (per-extension
          vmEmail) through — the core "mailer-app" setting. It receives the
          full RFC 5322 message on stdin, invoked sendmail-style as
          "mailerCommand -f <from> -t <to>"; msmtp works out of the box.
          null keeps the compiled-in default ("sendmail"), which stock
          NixOS hosts do not have — without a mailer, vmEmail messages
          silently go nowhere.
        '';
      };
      diskQuota = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 3600;
        description = ''
          Per-mailbox capacity cap, rendered as the vm-disk-quota
          directory param on every extension. This is mod_voicemail's REAL
          capacity mechanism (source-verified 2026-11-08 in
          mod_voicemail.c voicemail_leave_main: sum(message_len) over the
          mailbox's voicemail_msgs is compared against this value before
          recording — a box at cap plays the voicemail_disk_quota_exceeded
          prompt and skips the recording). The unit is SECONDS of stored
          voicemail, not bytes: message_len is a duration
          (measure_file_len divides the file position by the samplerate,
          create_file divides samples_out by the rate; the generated email
          bodies read "%u second Voicemail") — the param name and the
          "Voicemail disk quota is exceeded" log line are upstream's and
          misleading. A count-based "max messages" limit does NOT exist
          in mod_voicemail; the earlier maxMessages option rode a
          fictional profile param and was replaced by this one the same
          day, before any release. null keeps the compiled-in default
          (unlimited storage).
        '';
      };
    };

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

    agent = {
      enable = lib.mkEnableOption "the Gemini AI voice agent: inbound calls to agent.answerDids (or the internal agent.extension) are answered by a loopback stdlib service that drives the parked FreeSWITCH channel over the event socket — it records the caller, transcribes and answers with Google's Gemini models (stt/llm via gemini-3.8-flash, speech via the Gemini 3.8 text-to-speech model), and speaks the reply. Turn-based (the caller speaks, then the agent replies); transfer to a human (DTMF 0 or a spoken request) is wired via agent.transferDestination";

      extension = lib.mkOption {
        type = digitString;
        default = "9100";
        description = ''
          Internal extension number that reaches the agent (dial it from
          any registered phone, or route any dialplan target here). Must
          not collide with an extension, ring group or conference number.
        '';
      };

      answerDids = lib.mkOption {
        type = lib.types.listOf digitString;
        default = [ ];
        example = [ "15550001000" ];
        description = ''
          Gateway DIDs the agent answers directly (intercepted in the
          public dialplan before the gateway's didDestination applies).
          Every entry must be the did of a configured gateway. Empty
          keeps the agent reachable only via the internal extension.
        '';
      };

      accountcode = lib.mkOption {
        type = lib.types.nullOr digitString;
        default = null;
        example = "1000";
        description = ''
          CDR accountcode stamped on calls the agent answers, so they
          appear in the per-extension phone API (webphone History).
          Should name the extension that owns the DID; null leaves the
          call unattributed (invisible to the panels).
        '';
      };

      systemPromptFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = "/var/lib/telephony-secrets/agent_system_prompt";
        description = ''
          The agent's brain: a runtime file whose contents are the system
          prompt (persona, tasks, tone, when to transfer or hang up).
          Read at each call start, so an edit plus
          `systemctl restart telephony-agent` reprograms the agent.
          Required when agent.enable is true.
        '';
      };

      apiKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = "/var/lib/telephony-secrets/gemini_api_key";
        description = ''
          Gemini API key (Google AI Studio) for both the chat and the
          text-to-speech model. A PLACEHOLDER* value fails closed
          honestly: the agent answers, explains it is not configured and
          transfers to agent.transferDestination (or plays a farewell
          tone). The file must exist or the unit cannot start. Required
          when agent.enable is true.
        '';
      };

      greeting = lib.mkOption {
        type = lib.types.str;
        default = "Hello, this is the automated assistant. How can I help you?";
        description = "Spoken once when the agent answers (rendered with the TTS model at service start).";
      };

      voice = lib.mkOption {
        type = lib.types.str;
        default = "Kore";
        example = "Puck";
        description = "Prebuilt Gemini text-to-speech voice name (Kore, Puck, Charon, Zephyr, ...).";
      };

      language = lib.mkOption {
        type = lib.types.str;
        default = "en-US";
        description = "BCP-47 language hint for the speech models.";
      };

      languageByDid = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          "+17195551234" = "en-US";
          "+493055512345" = "de-DE";
        };
        description = ''
          Per-DID BCP-47 language overrides: an inbound call to a listed
          agent DID is answered, spoken to and replied in that DID's
          language (TTS voice language, prompt language directive and the
          localized fallback lines). DIDs not listed (and internal
          extension calls) use agent.language.
        '';
      };

      greetingByDid = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          "+493055512345" = "Hallo, hier ist der automatische Assistent.";
        };
        description = ''
          Per-DID greeting overrides, rendered at service start like the
          default greeting (each distinct DID greeting is one TTS call).
          DIDs not listed use agent.greeting.
        '';
      };

      llmModel = lib.mkOption {
        type = lib.types.str;
        default = "gemini-3.8-flash";
        description = ''
          Gemini model doing transcription (audio input) and the
          conversational answering (text output) — one model for both
          keeps the turn simple; any chat model with audio input works.
        '';
      };

      ttsModel = lib.mkOption {
        type = lib.types.str;
        default = "gemini-3.8-flash-lite-tts";
        description = ''
          Gemini 3.8 text-to-speech model that speaks every reply
          (flash-lite is the cost-efficient voice-agent tier).
        '';
      };

      transferDestination = lib.mkOption {
        type = lib.types.nullOr digitString;
        default = null;
        example = "2000";
        description = ''
          Where a transfer-to-human lands (dialplan destination in the
          default context — typically a ring group). Triggered by the
          caller dialling 0 mid-call or by an agent action. null makes
          the agent the whole call: a transfer request ends the call
          with a farewell instead.
        '';
      };

      maxTurns = lib.mkOption {
        type = lib.types.ints.positive;
        default = 20;
        description = "Conversation turns before the agent politely ends the call.";
      };

      turnMaxSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 10;
        description = "Longest caller utterance recorded per turn (silence ends it earlier).";
      };

      maxCallSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "Hard call-length cap; the agent hangs up (politely) after this.";
      };

      silenceThreshold = lib.mkOption {
        type = lib.types.ints.positive;
        default = 300;
        description = "Energy threshold (16-bit PCM RMS) for the agent-side end-of-utterance VAD.";
      };

      silenceHits = lib.mkOption {
        type = lib.types.ints.positive;
        default = 70;
        description = "Quiet 20 ms windows that close an utterance after speech (agent-side VAD).";
      };

      initialSilenceMs = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3000;
        description = "No-speech cap per turn: closes an empty turn quickly so a silent caller hears the retry loop in seconds, not turn-max dead air.";
      };

      httpPort = lib.mkOption {
        type = lib.types.port;
        default = 8070;
        description = "Loopback health endpoint port (GET /health; no PII, no auth — loopback only).";
      };

      geminiApiBase = lib.mkOption {
        type = lib.types.str;
        default = "https://generativelanguage.googleapis.com/v1beta";
        description = "Gemini API base URL (override only for testing).";
      };
    };

    textagent = {
      enable = lib.mkEnableOption "the supervised text-message agent: a loopback stdlib service that reads the messaging bridge's webhook JSONL into per-contact conversation state, drafts replies in the contact's language with Gemini (confidence-scored, with an English gloss), exposes a shared-secret review API for the webphone (approve / edit / discard / on-demand draft), and — per the autopilot mode — sends autonomously after hours with an honest identity signature. The opt-out (STOP) suppression gate, the loop kill-switch and VIP protection ship with the autonomy, never after it";

      httpPort = lib.mkOption {
        type = lib.types.port;
        # NOT 8071: shared.nix fixes the operator API to 8071, and every
        # deploy with both units crash-looped the textagent on the bind
        # (the 2026-10-14 port-clash burn; hosts now pin 8072 explicitly —
        # this default makes the module safe standalone too).
        default = 8072;
        description = ''
          Loopback review-API port (list/approve/edit/discard drafts,
          on-demand draft, translate, suppression and presence
          surfaces, GET /health). Defaults to 8072 because the operator
          API owns 8071 (deploying both units on the module defaults
          crash-looped the textagent on the bind). No PII beyond message
          drafts; the shared secret gates everything except /health.
        '';
      };

      apiKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = "/var/lib/telephony-secrets/gemini_api_key";
        description = ''
          Gemini API key file (the same credential the voice agent
          uses). A PLACEHOLDER value fails closed by design: inbound
          traffic is still recorded and the review API answers an
          honest 503 on draft requests, but zero API calls happen.
          Required when textagent.enable is true.
        '';
      };

      systemPromptFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = "/var/lib/telephony-secrets/textagent_system_prompt";
        description = ''
          The agent's brain for text: persona, tone, what it may
          decide alone vs. what needs the human, how to sign
          autonomous replies. Read per draft, so an edit plus a unit
          restart reprograms it. Required when textagent.enable is
          true.
        '';
      };

      sharedSecretFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = "/var/lib/telephony-secrets/textagent_shared_secret";
        description = ''
          Runtime file with the bearer secret for the review API.
          The webphone reads the SAME file (auto-wired into
          services.webphone.settings.textagent.secret_file) — one
          secret, two consumers, like the gateway secret. The file
          must be readable by the webphone user (production shape:
          0640 root:webphone via the host's secrets-perms heal);
          webphone opens it as its own user at config load, and an
          unreadable file crash-loops the unit. Required when
          textagent.enable is true.
        '';
      };

      ownerName = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          Name the agent writes for (e.g. "Lars"). Empty keeps the
          prompt generic ("the account owner"). Appears in the draft
          prompt context and the default briefing greeting.
        '';
      };

      languages = lib.mkOption {
        type = lib.types.nonEmptyListOf (
          lib.types.enum [
            "en"
            "de"
            "pl"
          ]
        );
        default = [
          "en"
          "de"
          "pl"
        ];
        description = ''
          Languages the household corresponds in; informs language
          detection and the draft instruction to answer in the
          contact's language.
        '';
      };

      historyMessages = lib.mkOption {
        type = lib.types.ints.positive;
        default = 20;
        description = "Recent conversation messages fed to the draft prompt.";
      };

      draftTtlSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 86400;
        description = "Unapproved drafts expire (status flips to expired) after this long.";
      };

      autopilot.mode = lib.mkOption {
        type = lib.types.enum [
          "off"
          "drafts"
          "after-hours"
          "full"
        ];
        default = "drafts";
        description = ''
          off: record conversations only — no drafts, no sends.
          drafts: draft every inbound, human approves (the keystone
          loop). after-hours: drafts while the owner is at the desk,
          auto-sends outside the working window (or when presence is
          busy/DND/vacation) if confidence clears the threshold.
          full: auto-send whenever confidence clears the threshold.
          The suppression gate, kill-switch and VIP list apply to
          every autonomous path in every mode.
        '';
      };

      autopilot.workingStart = lib.mkOption {
        type = lib.types.strMatching "[0-9]{2}:[0-9]{2}";
        default = "09:00";
        description = "Working-window start (local time, HH:MM); after-hours is outside [workingStart, workingEnd).";
      };

      autopilot.workingEnd = lib.mkOption {
        type = lib.types.strMatching "[0-9]{2}:[0-9]{2}";
        default = "18:00";
        description = "Working-window end (local time, HH:MM).";
      };

      autopilot.confidenceThreshold = lib.mkOption {
        type = lib.types.ints.between 0 100;
        default = 80;
        description = ''
          Minimum self-scored confidence (0-100) for an autonomous
          send; below it the draft stays pending for the human.
        '';
      };

      autopilot.signature = lib.mkOption {
        type = lib.types.str;
        default = "(automated reply for {owner} — reply STOP to opt out)";
        description = ''
          Appended to every AUTONOMOUS send (never to approved
          drafts — a human-approved message is the human's words).
          {owner} substitutes ownerName. Empty disables the
          signature (not recommended: honest identity is the trust
          story).
        '';
      };

      autopilot.maxAutoPerConversation = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3;
        description = ''
          Kill-switch arm level: after this many consecutive
          autonomous sends without a human outbound to the contact,
          the conversation freezes (needs-human) until a human acts.
        '';
      };

      vipNumbers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "+491700000000" ];
        description = ''
          Contacts that are NEVER auto-answered — always drafted for
          human approval regardless of mode/confidence.
        '';
      };

      vacation.enable = lib.mkEnableOption "vacation mode: every inbound becomes auto-eligible (as if after-hours) while on; surfaced in the briefing and toggleable through the review API";

      optOutKeywords = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.nonEmptyStr;
        default = [
          "STOP"
          "STOPALL"
          "UNSUBSCRIBE"
          "CANCEL"
          "END"
          "QUIT"
          "STOPP"
          "REZYGNUJĘ"
          "REZYGNUJE"
        ];
        description = ''
          Inbound texts whose first line is exactly one of these
          (case-insensitive, whitespace-trimmed) suppress the contact:
          no drafts, no autonomous sends, loudly surfaced in the
          review list until a human resets it.
        '';
      };

      briefing.enable = lib.mkEnableOption "the daily digest (overnight traffic, AI answers, needs-you items, missed calls, opt-outs) — served at GET /briefing/latest and, when mailerCommand is set, mailed sendmail-style";

      briefing.hour = lib.mkOption {
        type = lib.types.ints.between 0 23;
        default = 8;
        description = "Local hour the digest assembles (and mails, when configured).";
      };

      briefing.mailerCommand = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        example = lib.literalExpression "pkgs.msmtp";
        description = ''
          Optional sendmail-style mailer for the digest: invoked as
          "mailerCommand -f <from> -t" with a complete RFC 5322
          message on stdin (the same contract as
          voicemail.mailerCommand; msmtp works out of the box). null
          keeps the digest on the loopback API only.
        '';
      };

      briefing.fromAddress = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Envelope From for the mailed digest (required iff mailerCommand is set).";
      };

      briefing.toAddress = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Recipient for the mailed digest (required iff mailerCommand is set).";
      };

      missedCall.enable = lib.mkEnableOption "missed-call follow-up: an inbound call that rings out unanswered (tracked live over the event socket, no CDR poll) produces a follow-up draft — or an autonomous send per the autopilot mode";

      missedCall.transcriptGraceSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 300;
        description = ''
          How long after ring-out to wait for an agent transcript
          (JSONL under the recordings transcripts dir, named by call
          uuid) before drafting without enrichment.
        '';
      };

      lensUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "http://${cfg.pbx-lens.address}";
        description = ''
          Loopback pbx-lens base URL for call-history context in the
          draft prompt (the contact's recent calls). null disables
          the lens leg; a down lens degrades to no context, never a
          failed draft.
        '';
      };

      lensContextDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 90;
        description = "Look-back window for the lens call-history excerpt.";
      };

      geminiApiBase = lib.mkOption {
        type = lib.types.str;
        default = "https://generativelanguage.googleapis.com/v1beta";
        description = "Gemini API base URL (override only for testing).";
      };

      llmModel = lib.mkOption {
        type = lib.types.str;
        default = "gemini-3.8-flash";
        description = ''
          Gemini model used for drafts and translations. Model
          availability moves: gemini-3.8-flash answered 503 and then
          hung on every Interactions call on 2026-10-23 while
          gemini-3.5-flash answered in seconds, and a broken model
          silently kills every draft (the journal's "draft ... failed"
          line is the only signal). Pin a proven model here and keep
          llmFallbackModels populated.
        '';
      };

      llmFallbackModels = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [
          "gemini-3.5-flash"
          "gemini-3-flash-preview"
        ];
        description = ''
          Standby models tried in order when the primary fails (HTTP
          5xx/429, a timeout, or an empty answer). The failure chain is
          logged and its text surfaces through the review API.
        '';
      };

      llmAttemptTimeoutSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 25;
        description = ''
          Per-model attempt timeout while a standby remains; the last
          model in the chain gets the full 60 s window. Short enough
          that a HUNG primary still leaves the standby a chance.
        '';
      };
    };

    cdr.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Write CSV call detail records (one row per call leg, appended to
        Master.csv) under /var/lib/freeswitch/cdr-csv.
      '';
    };

    fax.enable = lib.mkEnableOption "inbound fax receive (mod_spandsp rxfax): calls to fax.extension render the caller's fax to a TIFF file under the recordings fax directory";

    fax.extension = lib.mkOption {
      type = digitString;
      default = "6000";
      description = ''
        Number that answers with rxfax when fax is enabled. Route calls
        here from a DID (gateway.<name>.faxDid) or any dialplan target.
      '';
    };

    fax.feed.enable = lib.mkEnableOption "inbound fax feed to webphone: convert rxfax TIFFs to PDF and POST them to the webphone /hooks/fax webhook so they appear in the Fax tab";

    fax.feed.owner = lib.mkOption {
      type = digitString;
      default = cfg.fax.extension;
      defaultText = lib.literalExpression "config.services.telephony.fax.extension";
      description = ''
        Webphone extension that owns the fed faxes (the Fax tab scopes by
        extension). Defaults to the fax extension itself.
      '';
    };

    fax.feed.from = lib.mkOption {
      type = digitString;
      default = "0000";
      description = ''
        Sender identity recorded for fed faxes (webphone validates it as
        a dialable number). Set it to the trunk's faxDid so the Fax tab
        shows the real sender instead of the 0000 placeholder.
      '';
    };

    fax.feed.webphoneUrl = lib.mkOption {
      type = lib.types.str;
      default = shared.webphoneUpstream;
      description = "Base URL of the webphone service receiving the hooks.";
    };

    fax.feed.secretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/telephony-webphone-hook-secret";
      description = ''
        Runtime file containing the webphone gateway webhook secret
        (single line) — the same value as
        services.webphone.settings.gateway.webhook_secret. Required when
        feed.enable is true; mounted via LoadCredential.
      '';
    };

    fax.feed.sweepInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Minutes between retry sweeps of unconverted fax TIFFs.";
    };

    operator.enable = lib.mkEnableOption "the operator web window: a read-only dashboard (CDR viewer, live health, dialplan simulator) served at /operator/ — it renders runtime state, it never mutates it";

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
        true; never defaulted silently.
      '';
    };

    ringhook.enable = lib.mkEnableOption "the ring-while-closed hook shim: a loopback stdlib service that receives FreeSWITCH's mod_curl ring/end facts (POST /ring, compact JSON the dialplan renders with percent-encoded quotes) and forwards them Bearer-signed to the webphone /hooks/ring lane — the dialplan itself carries NO secret (the XML is store-rendered) and every well-formed fact answers 202 fire-and-forget, because the dialplan must never depend on push health";

    ringhook.port = lib.mkOption {
      type = lib.types.port;
      # 8073, not 8071: the operator API owns 8071 (shared.nix) and two
      # loopback listeners on one port crash-loop the second to start.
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

    fail2ban = {
      enable = lib.mkEnableOption "a fail2ban jail that bans sources of repeated SIP auth failures (scanner resistance for 5060/5080; digest auth stays the real gate — see the runbook's security notes)";

      maxretry = lib.mkOption {
        type = lib.types.ints.positive;
        default = 5;
        description = "SIP auth failures within findtime before the source IP is banned.";
      };

      findtime = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "Seconds within which maxretry failures must occur.";
      };

      bantime = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "Seconds a banned source IP is blocked.";
      };

      nginxScanner = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Also guard the HTTPS surface: an nginx jail bans source IPs
            that repeatedly probe scanner paths (wp-login/phpMyAdmin/.env/
            .git/...) against the webphone vhost. Effective only while
            fail2ban.enable and webphone.enable are both set; shares
            maxretry/findtime/bantime with the SIP jail. Like the SIP
            jail this cuts noise, it is not an access gate — TLS plus
            (where configured) basic auth remain the real doors.
            Mutually exclusive with web.edge = "external" (no nginx
            vhost renders there — use caddyScanner on the external
            edge's JSON access log).
          '';
        };
      };

      caddyScanner = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            The external-edge twin of nginxScanner (decision D4: rewrite,
            not retire): a fail2ban jail bans source IPs that repeatedly
            probe scanner paths (wp-login/phpMyAdmin/.env/.git/...)
            against the caddy edge, reading its JSON access log. The
            edge config must log with format json to the configured
            path (the web.edge = "external" render does). Shares
            maxretry/findtime/bantime with the SIP jail; cuts noise,
            never an access gate.
          '';
        };

        logPath = lib.mkOption {
          type = lib.types.str;
          default = "/var/log/caddy/access.log";
          description = "The caddy JSON access log path the scanner jail tails.";
        };
      };
    };

    monitoring = {
      enable = lib.mkEnableOption "the telephony health-check timer (a failing unit means the PBX is sick: sofia profiles down or gateway registrations lost)";

      intervalSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = ''
          Seconds between health-check runs (OnUnitActiveSec of the
          telephony-health timer).
        '';
      };

      requireGatewayReg = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Fail the health check when a gateway with register = true is not
          in state REGED. Disable while bringing a new ITSP trunk up.
        '';
      };

      scrapeJobs = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = ''
          Prometheus scrape jobs the stack's services expose, for a
          host-level scraper to consume. Pass-through list: the telephony
          modules append entries (pbx-lens adds one when its
          monitoring.scrape.enable is on); a host with services.prometheus
          (or Gatus) wires them into its own config, e.g.:

            services.prometheus.scrapeConfigs = map (job: {
              job_name = job.job_name;
              static_configs = [ { targets = job.targets; } ];
              metrics_path = job.metrics_path;
            }) config.services.telephony.monitoring.scrapeJobs;

          Kept as a plain attrs list so no host is forced to import the
          prometheus module to evaluate the telephony stack.
        '';
      };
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

    backups = {
      enable = lib.mkEnableOption "restic backups of PBX state (voicemail, CDR, recordings) so it is not single-copy on-host";

      repository = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "sftp:u123456@u123456.your-storagebox.de:/backups/pbx";
        description = ''
          restic repository URL (sftp:, rest:, s3:, or a local path for
          tests). Exactly one of repository or repositoryFile when
          backups are enabled. Hetzner Storage Box via sftp is the
          reference off-host target.
        '';
      };

      repositoryFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = ''
          File containing the repository URL (the *File pair of
          repository, for when even the endpoint should stay out of the
          store).
        '';
      };

      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "File containing the restic repository password (required when backups are enabled).";
      };

      paths = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "/var/lib/private/freeswitch" ];
        description = ''
          Paths to back up. The default is the real DynamicUser state
          directory — /var/lib/freeswitch is only a symlink there and
          restic archives symlinks as links, not their contents (the
          VM test caught exactly that). Compose with the module-owned
          services.telephony.state.paths (recordings, CDR, messaging
          media, the webphone online-snapshot dir) so host configs
          never hardcode module paths; add your secrets directory
          (e.g. /var/lib/telephony-secrets) in the host config —
          hosts/pbx-prod shows the shape. Hot-copy caveat: FreeSWITCH
          keeps running during the snapshot, so a mid-write voicemail
          DB row is possible; messages are inserted atomically
          (insert_db), so a restore loses at most the last moments of
          one message. The webphone does not share this caveat: its
          state.paths entry is upstream's sqlite .backup snapshot
          (consistent by construction), and the restic unit pulls a
          fresh one in ahead of every run.
        '';
      };

      calendar = lib.mkOption {
        type = lib.types.str;
        default = "daily";
        description = "systemd calendar expression for the backup timer (OnCalendar).";
      };

      pruneOpts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [
          "--keep-daily 7"
          "--keep-weekly 4"
        ];
        description = "restic forget options applied after each backup (empty = keep everything).";
      };
    };

    alerts = {
      url = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "https://hc-ping.com/<uuid>/fail";
        description = ''
          Webhook URL that receives an HTTP POST whenever a supervised
          unit fails (telephony-health, fail2ban, restic-backup-*).
          Any endpoint that accepts a POST body works (healthchecks.io,
          a Slack webhook, ntfy.sh). Set exactly one of url or urlFile.
        '';
      };

      urlFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "File containing the webhook URL (the *File pair of url, for tokens that must stay out of the store).";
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
