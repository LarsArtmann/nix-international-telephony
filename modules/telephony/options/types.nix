# Shared values behind the services.telephony options: the vocabulary
# types (docs/DOMAIN_LANGUAGE.md), the derived defaults and the sounds
# package. A plain function; options/*.nix inherit what they use.
{
  config,
  lib,
  pkgs,
}:

let
  cfg = config.services.telephony;

  # Derived values with one home (the webphone listener follows
  # services.webphone.settings.addr); option defaults read them from here.
  shared = import ../shared.nix { inherit config lib; };

  soundsPkg = pkgs.callPackage ../../../packages/sounds.nix { };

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
  inherit cfg;
  inherit shared;
  inherit soundsPkg;
  inherit digitString;
  inherit octet;
  inherit ipv4Cidr;
  inherit e164;
  inherit conferenceType;
  inherit ivrEntryType;
  inherit ivrType;
  inherit extensionType;
  inherit ringGroupType;
  inherit webphoneAuthUserType;
  inherit contactType;
  inherit gatewayType;
}
