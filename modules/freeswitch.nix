# Pure generator: turns telephony settings into a FreeSWITCH `configDir` overlay
# for the upstream `services.freeswitch` NixOS module
# (see nixpkgs nixos/modules/services/misc/freeswitch.nix).
#
# The overlay replaces the handful of vanilla-template files that define the
# PBX behaviour; every other file from the package's vanilla template
# (voicemail, conference, lang prompts, ...) stays as-is.
{
  lib,
  pkgs,
}:

{
  # SIP domain; also the realm phones register against.
  domain,
  # FreeSWITCH sound prompt package (packages/sounds.nix) or null to disable
  # prompts/music (voicemail becomes unusable without prompts).
  soundsDir ? null,
  # Attrs keyed by extension number:
  #   <number> = { password, displayName, allowInternational, vmPassword }
  extensions,
  # Attrs keyed by ring-group number:
  #   <number> = { members = [ "1000" ... ]; timeoutSec; voicemailMember; }
  ringGroups ? { },
  # ITSP trunks keyed by gateway name:
  #   itsp = { proxy, realm, username, password, register, retrySeconds,
  #            priority, allowedCidrs, callerIdNumber, dialPrefix, did,
  #            didDestination, fromUser, fromDomain, gwAuthAcl,
  #            inviteIdentityHeader, extraInviteHeaders, faxDid }
  # Outbound calls try gateways in ascending priority (least-cost routing).
  gateways ? { },
  # Port of a dedicated outbound sofia profile ("trunk") hosting every
  # gateway; null = the gateways ride the external profile (the classic
  # single-socket shape). See services.telephony.trunkProfilePort — the
  # ITSP-tuple-discrimination class (Telnyx FQDN connection) needs the
  # split so outbound INVITEs egress a port the carrier does not
  # attribute to the inbound connection.
  trunkProfilePort ? null,
  # IVR menus keyed by name: <name> = { extension, greetingSound,
  #   invalidSound, timeoutSec, maxTries, entries.<key>.destination,
  #   fallbackDestination }.
  ivrs ? { },
  # Conference rooms keyed by name: <name> = { extension, profile, pin }.
  conferences ? { },
  # Event socket (fs_cli) password. Listens on 127.0.0.1 only.
  eventSocketPassword,
  recordingsDir ? "/var/lib/freeswitch/recordings",
  enableRecording ? true,
  cdrLogBase ? "/var/lib/freeswitch",
  enableCdr ? false,
  rtpStartPort ? 16384,
  rtpEndPort ? 16584,
  # Public IPs advertised in SDP/SIP when the PBX sits behind NAT; null =
  # use the local address ("$${local_ip_v4}" resolved by FreeSWITCH).
  natSipAddress ? null,
  natRtpAddress ? null,
  # Secure-WS SIP transport consumed by the nginx TLS proxy. MUST be wss,
  # not plain ws: browsers only speak wss:// from https pages, so SIP.js
  # always sends Via/2.0/WSS — and FreeSWITCH silently drops requests whose
  # Via transport token does not match the connection transport. nginx
  # therefore terminates the browser's wss and re-origins TLS to this
  # binding, keeping the transport token consistent end to end.
  wssBindAddress ? "127.0.0.1",
  wssBindPort ? 7443,
  # Certificate directory for SIP-over-TLS when the operator provisions one
  # (e.g. from ACME); sofia reads agent.pem (cert+key) and cafile.pem from
  # here. null = FreeSWITCH self-generates its usual certificates.
  tlsCertDir ? null,
  # Program outgoing voicemail emails are piped through (the core
  # "mailer-app" param in switch.conf.xml; verified against switch_core.c:
  # invoked as `/bin/cat <message> | mailerCommand -f <from> <args> <to>`
  # with the full RFC 5322 message on stdin). null = FreeSWITCH's
  # compiled-in default "sendmail", which stock NixOS lacks.
  mailerCommand ? null,
  # Mailbox cap (mod_voicemail's vm-disk-quota directory param, SECONDS
  # of stored voicemail). Source-verified 2026-11-08: mod_voicemail has
  # NO "max-messages" profile param (zero matches in mod_voicemail.c);
  # the capacity check is voicemail_leave_main's sum(message_len) >=
  # vm-disk-quota, and message_len is a DURATION (measure_file_len /
  # create_file divide by the samplerate) — the param name is upstream's
  # and says "disk quota", but the compared unit is seconds, not bytes.
  # When set: every extension's directory entry carries the param; null
  # keeps the compiled-in default (unlimited storage).
  voicemailDiskQuota ? null,
  # Inbound fax receive (mod_spandsp rxfax). null = no fax dialplan and
  # no spandsp module load. When set, calls to this extension render the
  # caller's fax to a TIFF under faxDir.
  faxExtension ? null,
  faxDir ? null,
  # AI voice agent wiring. null = no agent dialplan. When set:
  #   { extension; answerDids; accountcode; languagesByDid; greetingsByDid; }
  # the extension answers, records and parks for the telephony-agent
  # service, and the listed gateway DIDs transfer here (public context)
  # ahead of their didDestination. A voicemailMember adds the deposit
  # extension the agent hands a call it cannot finish to (see
  # agentVoicemailEntry).
  agent ? null,
  # Path to the vanilla template's conference.conf.xml (the upstream
  # services.freeswitch module's configTemplate). When set, the module
  # ships a patched copy: the default caller-controls group binds
  # action="hangup" to "#", which instantly expels any member who
  # presses # after a max-length pin (the pin collector stops at the
  # 4th digit and never consumes the terminator, so the # lands in the
  # in-conference DTMF handler instead). Paid for 2026-09-17 via the
  # conference PIN suite: the right-pin caller was admitted and kicked
  # ~120 ms later ("Channel leaving conference, cause: NONE").
  conferenceTemplate ? null,
  # Dynamic directory binding (mod_xml_curl). null = static directory
  # only (the historical behavior — config byte-identical). When set:
  #   { url; token; }
  # url is the fs-directory bridge endpoint base (http://127.0.0.1:port),
  # token the HTTP Basic password FreeSWITCH presents on the wire (the
  # same derivation secret webphone derives under; mod_xml_curl ignores
  # auth-scheme=bearer, verified against its source; the derivation
  # secret is the one webphone runs under, spliced from its placeholder
  # at start). xml_curl answers REGISTER-time directory lookups first;
  # a not-found falls through to the static directory (the fallback
  # extensions that remain in `extensions`).
  directoryBinding ? null,
  # Ring-while-closed hook (services.telephony.ringhook). null = no hook
  # (byte-identical dialplan). When set, the loopback shim URL: every
  # extension dialplan entry POSTs {owner,from,call_id,state:ring} to it
  # before bridging and arms an api_hangup_hook POSTing state:end — the
  # shim (ringhook.py, holds the webhook secret via LoadCredential)
  # signs and forwards to the webphone /hooks/ring lane. The dialplan
  # itself carries NO secret: the XML is store-rendered, so the Bearer
  # stays out of it by construction (mod_curl app grammar source-verified
  # 2026-11-08 against mod_curl.c: `content-type <mime> post <data>` with
  # one URL-decoded token — compact JSON, quotes pre-encoded).
  ringHookUrl ? null,
  # Destination-aware caller-id routes (services.telephony.callerIdRoutes):
  # [ { destinationPrefix = "+49"; callerId = "+496920085788"; } ] — a
  # dialled PSTN number starting with the prefix presents callerId instead
  # of the gateway's callerIdNumber on the outbound leg, so callers into
  # that country appear local. [] = byte-identical dialplan.
  callerIdRoutes ? [ ],
}:

let
  inherit (lib)
    concatStrings
    concatStringsSep
    escapeXML
    optionalString
    ;

  externalSipIp = if natSipAddress != null then natSipAddress else "$\${local_ip_v4}";
  externalRtpIp = if natRtpAddress != null then natRtpAddress else "$\${local_ip_v4}";
  soundPrefix = optionalString (soundsDir != null) "${soundsDir}/en/us/callie";
  # mod_conference composes prompts as bare "<sound_prefix>/<relative>"
  # whose relative defaults already carry the "conference/" app subtree
  # ("conference/conf-pin.wav"; conference_file.c:459 +
  # mod_conference.c:2270), but the sounds package ships the files
  # rate-shipped at "conference/8000/". No plain prefix can bridge that
  # (it cannot insert the rate between the relative path's own subtree
  # and the file), so materialize the flattened
  # "<compat>/conference/<file>" view for the conference prefix to point
  # at. Paid for via the 2026-09-17 PIN-suite burn: with the raw rate
  # dir as prefix, every pinned join died with "Cannot ask the user for
  # a pin, ending call" (DESTINATION_OUT_OF_ORDER).
  conferenceSoundsCompat = pkgs.runCommand "freeswitch-conference-sounds-8000-flattened" { } ''
    mkdir -p $out/conference
    for f in ${soundsDir}/en/us/callie/conference/8000/*.wav; do
      ln -s "$f" "$out/conference/$(basename "$f")"
    done
  '';
  holdMusic =
    if soundsDir != null then "local_stream://moh" else "tone_stream://%(2000,4000,440,480)";

  recordingActions =
    destination:
    optionalString enableRecording ''
      <action application="set" data="RECORD_STEREO=true"/>
      <action application="set" data="media_bug_answer_req=true"/>
      <action application="record_session" data="${recordingsDir}/''${uuid}_${destination}.wav"/>
    '';

  userXml = number: user: ''
    <user id="${number}">
      <params>
        <param name="password" value="${escapeXML user.password}"/>
        <param name="vm-password" value="${escapeXML user.vmPassword}"/>${
          optionalString (
            voicemailDiskQuota != null
          ) ''<param name="vm-disk-quota" value="${toString voicemailDiskQuota}"/>''
        }${
          optionalString (user ? vmEmail && user.vmEmail != null)
            # mod_voicemail sends NOTHING on vm-mailto alone (verified in
            # mod_voicemail.c populate_profile_deliver_vars): sending needs
            # vm-email-all-messages, and the useful default is attaching the
            # WAV (vm-attach-file). insert_db defaults to 1, so the local
            # copy for *98 retrieval stays.
            ''
              <param name="vm-mailto" value="${escapeXML user.vmEmail}"/>
              <param name="vm-email-all-messages" value="true"/>
              <param name="vm-attach-file" value="true"/>''
        }
      </params>
      <variables>
        <variable name="toll_allow" value="${
          if user.allowInternational then "domestic,international,local" else "domestic,local"
        }"/>
        <variable name="accountcode" value="${number}"/>
        <variable name="user_context" value="default"/>
        <variable name="effective_caller_id_name" value="${escapeXML user.displayName}"/>
        <variable name="effective_caller_id_number" value="${number}"/>
        ${optionalString (firstGateway != null) ''
          <variable name="outbound_caller_id_name" value="${
            escapeXML (
              if user ? callerIdNumber && user.callerIdNumber != null then
                user.callerIdNumber
              else
                firstGateway.callerIdNumber
            )
          }"/>
          <variable name="outbound_caller_id_number" value="${
            escapeXML (
              if user ? callerIdNumber && user.callerIdNumber != null then
                user.callerIdNumber
              else
                firstGateway.callerIdNumber
            )
          }"/>''}
      </variables>
    </user>
  '';

  extensionActions = number: record: ''
    ${optionalString (ringHookUrl != null) (
      let
        ringJson =
          state:
          "{%22owner%22:%22${number}%22,%22from%22:%22\$\${caller_id_number}%22,%22call_id%22:%22\$\${uuid}%22,%22state%22:%22${state}%22}";
      in
      ''
        <action application="set" data="curl_connect_timeout=1"/>
        <action application="set" data="curl_timeout=2"/>
        <action application="set" data="api_hangup_hook=curl ${ringHookUrl} content-type application/json post ${ringJson "end"}"/>
        <action application="curl" data="${ringHookUrl} content-type application/json post ${ringJson "ring"}"/>
      ''
    )}
    <action application="set" data="hangup_after_bridge=true"/>
    <action application="set" data="continue_on_fail=true"/>
    <action application="set" data="originate_timeout=30"/>
    ${optionalString record (recordingActions number)}
    <action application="bridge" data="user/${number}"/>
    <action application="answer"/>
    <action application="sleep" data="1000"/>
    <action application="voicemail" data="default ''$''${domain} ${number}"/>
  '';

  # *97<number>: place the call with per-call recording SKIPPED (only
  # generated when recording is on by default — see options.nix).
  extensionDialplanEntry =
    number: _:
    ''
      <extension name="extension_${number}">
        <condition field="destination_number" expression="^${number}$">
        ${extensionActions number true}
        </condition>
      </extension>
    ''
    + optionalString enableRecording ''
      <extension name="extension_norecord_${number}">
        <condition field="destination_number" expression="^\*97${number}$">
        ${extensionActions number false}
        </condition>
      </extension>
    '';

  # Ring-group dialplan body, shared by the plain and time-routed forms.
  ringGroupActions = number: group: record: ''
    <action application="set" data="ringback=''$''${us-ring}"/>
    <action application="set" data="hangup_after_bridge=true"/>
    <action application="set" data="continue_on_fail=true"/>
    <action application="set" data="originate_timeout=${toString group.timeoutSec}"/>
    ${optionalString record (recordingActions number)}
    <action application="bridge" data="${
      lib.concatStringsSep "," (map (m: "user/${m}") group.members)
    }"/>
    <action application="answer"/>
    <action application="sleep" data="1000"/>
    <action application="voicemail" data="default ''$''${domain} ${group.voicemailMember}"/>
  '';

  # Time-of-day routing on FreeSWITCH's date-time condition attributes
  # (verified against switch_xml_std_datetime_check: wday is 1=Sun..7=Sat,
  # hour/minute-of-day take switch_number_cmp ranges like "9-17").
  wdayNumbers = {
    sun = 1;
    mon = 2;
    tue = 3;
    wed = 4;
    thu = 5;
    fri = 6;
    sat = 7;
  };
  wdayRange = days: lib.concatStringsSep "," (map (d: toString wdayNumbers.${d}) days);
  hourRange = group: "${toString group.timeWindow.startHour}-${toString group.timeWindow.endHour}";
  # complement of start-end in 0..23 (endHour inclusive -> out after it)

  ringGroupEntry =
    number: group:
    (
      if group.timeWindow.afterHoursDestination != null then
        ''
          <extension name="ring_group_${number}">
            <condition field="destination_number" expression="^${number}$">
              <condition wday="${wdayRange group.timeWindow.days}" hour="${hourRange group}" break="on-true">
          ${ringGroupActions number group true}
              </condition>
              <condition break="never">
                <action application="transfer" data="${escapeXML group.timeWindow.afterHoursDestination} XML default"/>
              </condition>
            </condition>
          </extension>
        ''
      else
        ''
          <extension name="ring_group_${number}">
            <condition field="destination_number" expression="^${number}$">
          ${ringGroupActions number group true}
            </condition>
          </extension>
        ''
    )
    + optionalString enableRecording ''
      <extension name="ring_group_norecord_${number}">
        <condition field="destination_number" expression="^\*97${number}$">
      ${ringGroupActions number group false}
        </condition>
      </extension>
    '';

  # Conference room: bridge the caller straight into mod_conference
  # (vanilla conference.conf.xml provides the profiles; the module is in
  # our load list). With a pin, mod_conference prompts for it on entry.
  conferenceEntry =
    name: conf:
    let
      pinSuffix = if conf.pin != null then "+${conf.pin}" else "";
      # mod_conference resolves its relative prompt paths (pin prompt, bad
      # pin, enter/leave sounds) against the conference object's
      # sound_prefix — captured from the profile param or the CREATING
      # caller's channel variable (source-verified in
      # conference_file.c:459 / mod_conference.c:3455). The vanilla
      # conference.conf.xml profiles carry no sound-prefix param, and the
      # relative defaults already carry the "conference/" subtree while
      # the package ships rate-shipped files — so the variable points at
      # conferenceSoundsCompat (the flattened view), not the raw sounds
      # store. Without it every pinned join dies with "Cannot ask the
      # user for a pin, ending call".
      soundPrefixAction =
        if soundsDir != null then
          ''<action application="set" data="sound_prefix=${conferenceSoundsCompat}"/>''
        else
          "";
    in
    ''
      <extension name="conference_${escapeXML name}">
        <condition field="destination_number" expression="^${conf.extension}$">
          <action application="answer"/>
          ${soundPrefixAction}
          <action application="conference" data="${escapeXML name}@${escapeXML conf.profile}${pinSuffix}"/>
        </condition>
      </extension>
    '';

  # IVR menu: answer, play the greeting, collect a #-terminated key with
  # IVR menu, built on mod_dptools' battle-tested `ivr` application (registered app name "ivr"; the menu definitions live in ivr.conf.xml):
  # the menu definition (greeting, timeouts, digit map) lives in
  # ivr.conf.xml as DATA — immune to mod_dialplan_xml's parse-time
  # semantics, which evaluate conditions and expand action-data ${vars}
  # while PARSING the extension, i.e. before any application runs (a
  # play_and_get_digits + nested-condition routing design cannot work
  # there at all; found the hard way, source-verified in parse_exten).
  # Each entry executes `transfer <destination> XML default` on the
  # channel; when the caller exhausts retries/timeouts the menu app
  # returns and the dialplan falls through to the fallback action.
  ivrEntry =
    name: ivr:
    let
      fallbackAction =
        if ivr.fallbackDestination != null then
          ''<action application="transfer" data="${escapeXML ivr.fallbackDestination} XML default"/>''
        else
          ''<action application="hangup" data="call_rejected"/>'';
    in
    ''
      <extension name="ivr_${escapeXML name}">
        <condition field="destination_number" expression="^${ivr.extension}$">
          <action application="answer"/>
          <action application="sleep" data="500"/>
          <action application="set" data="hangup_after_bridge=true"/>
          <action application="set" data="continue_on_fail=true"/>
          ${recordingActions ivr.extension}
          <action application="ivr" data="${escapeXML name}"/>
          ${fallbackAction}
        </condition>
      </extension>
    '';

  # Menu definitions for the `ivr` application (see ivrEntry). Keys are
  # plain digits (plus `*`); multi-digit keys end on # or the
  # inter-digit timeout, matching the documented option semantics.
  ivrConfXml = concatStrings (
    lib.mapAttrsToList (name: ivr: ''
      <menu name="${escapeXML name}"
            greet-long="${escapeXML ivr.greetingSound}"
            greet-short="${escapeXML ivr.greetingSound}"
            invalid-sound="${escapeXML ivr.invalidSound}"
            timeout="${toString (ivr.timeoutSec * 1000)}"
            max-timeouts="${toString ivr.maxTries}"
            max-failures="${toString ivr.maxTries}"
            digit-len="16"
            inter-digit-timeout="3000">
      ${concatStrings (
        lib.mapAttrsToList (key: entry: ''
          <entry action="menu-exec-app" digits="${escapeXML key}" param="transfer ${escapeXML entry.destination} XML default"/>
        '') ivr.entries
      )}
      </menu>
    '') ivrs
  );

  # AI voice agent: answer, record like every other dialplan path, then
  # park — the telephony-agent service picks the channel up from the
  # event socket (the ai_agent variable marks it) and drives the turn
  # loop. Parked channels sit in silence between turns. The agent's
  # voicemail deposit rides the same block, so a tree without a member
  # renders exactly as before the option existed.
  agentEntry =
    optionalString (agent != null) ''
      <extension name="ai_agent">
        <condition field="destination_number" expression="^${escapeXML agent.extension}$">
          <action application="answer"/>
          <action application="sleep" data="250"/>
          ${optionalString enableRecording (recordingActions "ai_agent")}
          <action application="set" data="ai_agent=1"/>
          <action application="park"/>
        </condition>
      </extension>
    ''
    + agentVoicemailEntry;

  # The agent's voicemail deposit (agent.voicemailMember; not rendered
  # without one): the telephony-agent service transfers a call it cannot
  # finish (time cap, silence, an error, no human destination) here
  # over the event socket instead of hanging the caller up, so the caller
  # keeps the chance to leave a message in the mailbox the ring group's
  # no-answer uses. Scoped like every other voicemail deposit of this
  # module (the default context only, never the public one) and shaped
  # like their fall-through (answer, a beat, voicemail). The destination
  # carries letters, so no phone dials it: only the transfer reaches it.
  agentVoicemailEntry =
    optionalString (agent != null && agent ? voicemailMember && agent.voicemailMember != null)
      ''
        <extension name="ai_agent_voicemail">
          <condition field="destination_number" expression="^voicemail_${escapeXML agent.voicemailMember}$">
            <action application="answer"/>
            <action application="sleep" data="1000"/>
            <action application="voicemail" data="default ''$''${domain} ${agent.voicemailMember}"/>
          </condition>
        </extension>
      '';

  gatewayList = lib.mapAttrsToList (name: g: g // { inherit name; }) gateways;
  # Least-cost routing: ascending priority, then name for determinism.
  gatewaysByPriority = lib.sortOn (g: "${lib.fixedWidthNumber 5 g.priority} ${g.name}") gatewayList;
  firstGateway = if gatewaysByPriority == [ ] then null else builtins.head gatewaysByPriority;
  hasGateways = gateways != { };
  # Dedicated outbound profile shape: gateways render into trunk.xml and
  # external.xml stays inbound-only (see services.telephony.trunkProfilePort).
  splitTrunk = trunkProfilePort != null;

  # CDR attribution for inbound ITSP calls: the per-extension phone API
  # (webphone History panel) scopes rows by accountcode, and only the
  # directory stamps accountcode (per extension) on REGISTER-originated
  # legs — a PSTN call entering through the public context would carry no
  # accountcode and be invisible to every panel. The honest owner of a
  # DID call is its destination: the dialled extension itself, or for a
  # ring group the member whose voicemail answers the group
  # (voicemailMember). Any other destination (IVR, conference, unknown
  # extension) has no single owner and stays unstamped.
  didAccountcode =
    destination:
    if extensions ? ${destination} then
      destination
    else if ringGroups ? ${destination} then
      let
        group = ringGroups.${destination};
      in
      group.voicemailMember or (builtins.head group.members)
    else
      null;

  # Where an inbound DID lands in the public context: DIDs listed in
  # agent.answerDids transfer to the agent extension (ahead of the
  # configured didDestination), everything else keeps its destination.
  didTransferTarget =
    g:
    if agent != null && builtins.elem g.did agent.answerDids then agent.extension else g.didDestination;

  # CDR owner stamp for the inbound DID leg: agent-answered DIDs are
  # owned by agent.accountcode, everyone else by their didDestination
  # owner (didAccountcode above).
  didAccountcodeFor =
    g:
    if agent != null && agent.accountcode != null && builtins.elem g.did agent.answerDids then
      agent.accountcode
    else
      didAccountcode g.didDestination;

  gatewayXml = concatStrings (
    map (g: ''
      <gateway name="${escapeXML g.name}">
        <param name="username" value="${escapeXML g.username}"/>
        <param name="password" value="${escapeXML g.password}"/>
        <param name="proxy" value="${escapeXML g.proxy}"/>
        <param name="realm" value="${escapeXML g.realm}"/>
        ${optionalString (g.gwAuthAcl != null) ''
          <param name="gw-auth-acl" value="${escapeXML g.gwAuthAcl}"/>
        ''}
        <param name="register" value="${lib.boolToString g.register}"/>
        ${optionalString (g.retrySeconds != null) ''
          <param name="retry-seconds" value="${toString g.retrySeconds}"/>
        ''}
        # Independent params: each renders on its own. They used to be
        # coupled (from-domain only rendered under fromUser), which
        # dropped a lone fromDomain and coerced a null fromDomain into
        # an opaque eval crash.
        ${optionalString (g.fromUser != null) ''
          <param name="from-user" value="${escapeXML g.fromUser}"/>
        ''}
        ${optionalString (g.fromDomain != null) ''
          <param name="from-domain" value="${escapeXML g.fromDomain}"/>
        ''}
        ${optionalString (g.inviteIdentityHeader || g.extraInviteHeaders != { }) ''
          <variables>
            ${optionalString g.inviteIdentityHeader ''<variable name="sip_h_X-Telnyx-Username" value="${escapeXML g.username}"/>''}
            ${concatStrings (
              map (
                h: ''<variable name="sip_h_${escapeXML h}" value="${escapeXML g.extraInviteHeaders.${h}}"/>''
              ) (builtins.attrNames g.extraInviteHeaders)
            )}
          </variables>
        ''}
      </gateway>
    '') gatewayList
  );

  # Name of the inbound ACL on the external profile when the operator
  # listed the provider's source addresses.
  inboundAclName = "trusted-itsp";

  # ACL nodes from every gateway's allowedCidrs; omitted entirely when
  # unconfigured (the package's vanilla acl.conf.xml stays in place then).
  gatewayAllowedCidrs = lib.unique (lib.concatLists (map (g: g.allowedCidrs) gatewayList));

  # Sequential failover across gateways in priority order ("|" is serial
  # bridging: the next gateway is only tried when the previous fails).
  lcrBridge = concatStringsSep "|" (
    map (g: "sofia/gateway/${escapeXML g.name}/${escapeXML g.dialPrefix}$1") gatewaysByPriority
  );

  # Destination-aware caller-id overrides, rendered as a continue-chain
  # of extensions BEFORE the outbound bridge extension. Engine-proven
  # semantics (2026-11-16 loopback lab against the built 1.11.1 binary;
  # evidence docs/evidence/2026-11-16-nested-condition-lab in pbx-artmann):
  # the previous nested-condition render was INERT — mod_dialplan_xml
  # queues the parent condition's actions first and the nested
  # recursion's actions AFTER them (the action loop runs before the
  # switch_xml_child(xcond, "condition") recursion in mod_dialplan_xml.c),
  # so a nested `set` lands after the `bridge` in execution order and
  # never applies (a non-matching nested condition IS harmless: goto
  # done + `if (!req_nest) proceed = 1` keeps the parent alive), and
  # `inline="true"` cannot rescue it (`set` lacks SAF_ROUTING_EXEC —
  # "This application cannot be executed inline"). The chain works:
  # pstn_defaults (continue="true") sets the outbound defaults, one
  # continue="true" extension per route overrides the caller id for its
  # prefix, the final bridge extension (no continue) records + bridges.
  # Hunt order = queue order = execution order, so SHORTEST prefix first
  # makes the most specific overlapping match apply LAST and win
  # (lab-proven with +4 before +49). NB the wiki spelling
  # continue="on-true" is NOT accepted by switch_true at 1.11.1; the
  # literal "true" is. The literal "+" is a regex metacharacter — the
  # route renders it as the optional "\+?" mirroring the outer
  # condition's tolerance of dialled numbers without the leading +.
  callerIdRouteXml = concatStringsSep "\n" (
    map (r: ''
      <extension name="caller_id_route_${
        escapeXML (builtins.replaceStrings [ "+" ] [ "" ] r.destinationPrefix)
      }" continue="true">
        <condition field="destination_number" expression="^${
          builtins.replaceStrings [ "+" ] [ "\\+?" ] r.destinationPrefix
        }">
          <action application="set" data="effective_caller_id_number=${r.callerId}"/>
        </condition>
      </extension>'') (lib.sortOn (r: builtins.stringLength r.destinationPrefix) callerIdRoutes)
  );

  pstnEntry =
    if hasGateways then
      (
        if callerIdRoutes == [ ] then
          # Byte-identical to the pre-route-era render apart from the
          # ringback pair (no routes configured: the defaults stay inline
          # and no chain exists). instant_ringback + ringback give the
          # caller an audible ring for carriers that send bare 180
          # Ringing without early media (the German PSTN norm); FS
          # switches to the B-leg's own media the moment it arrives, so
          # carriers that DO send early media never double-ring.
          ''
            <extension name="pstn_international">
              <condition field="''${toll_allow}" expression="international"/>
              <condition field="destination_number" expression="^\+?([1-9]\d{7,14})$">
                <action application="set" data="effective_caller_id_number=''${outbound_caller_id_number}"/>
                <action application="set" data="effective_caller_id_name=''${outbound_caller_id_name}"/>
                <action application="set" data="instant_ringback=true"/>
                <action application="set" data="ringback=''$''${us-ring}"/>
                ${recordingActions "pstn"}
                <action application="bridge" data="${lcrBridge}"/>
              </condition>
            </extension>
            <extension name="pstn_denied">
              <condition field="destination_number" expression="^\+?\d{8,15}$">
                <action application="hangup" data="call_rejected"/>
              </condition>
            </extension>
          ''
        else
          ''
                    <extension name="pstn_defaults" continue="true">
                      <condition field="destination_number" expression="^\+?([1-9]\d{7,14})$">
                        <action application="set" data="effective_caller_id_number=''${outbound_caller_id_number}"/>
                        <action application="set" data="effective_caller_id_name=''${outbound_caller_id_name}"/>
                      </condition>
                    </extension>
            ${callerIdRouteXml}
                    <extension name="pstn_international">
                      <condition field="''${toll_allow}" expression="international"/>
                      <condition field="destination_number" expression="^\+?([1-9]\d{7,14})$">
                        <action application="set" data="instant_ringback=true"/>
                        <action application="set" data="ringback=''$''${us-ring}"/>
                        ${recordingActions "pstn"}
                        <action application="bridge" data="${lcrBridge}"/>
                      </condition>
                    </extension>
                    <extension name="pstn_denied">
                      <condition field="destination_number" expression="^\+?\d{8,15}$">
                        <action application="hangup" data="call_rejected"/>
                      </condition>
                    </extension>
          ''
      )
    else
      ''
        <extension name="pstn_no_gateway">
          <condition field="destination_number" expression="^\+?\d{8,15}$">
            <action application="hangup" data="normal_temporary_failure"/>
          </condition>
        </extension>
      '';

  # Inbound ACL file, emitted into the config set only when the operator
  # listed CIDRs (see the optionalAttrs merge at the attrset root); without
  # it the package's vanilla acl.conf.xml stays in place and nothing
  # references the trusted-itsp list.
  aclConfXml = pkgs.writeText "acl.conf.xml" ''
    <configuration name="acl.conf" description="Network Lists">
      <network-lists>
        <list name="${inboundAclName}" default="deny">
          ${concatStrings (
            map (cidr: ''
              <node type="allow" cidr="${escapeXML cidr}"/>
            '') gatewayAllowedCidrs
          )}
        </list>
      </network-lists>
    </configuration>
  '';

  # CSV call detail records, only when the operator enables them; without
  # this file the package's vanilla cdr_csv.conf.xml stays in place.
  # default-template "default" is the template mod_cdr_csv actually
  # registers (13 quoted fields, incl. answer_stamp and both leg uuids).
  # The previous value "example" matched NO registered template, silently
  # falling back to mod_cdr_csv's compiled-in 18-field unquoted template —
  # the CSV rows parsed against the wrong shape.
  cdrCsvConfXml = pkgs.writeText "cdr_csv.conf.xml" ''
    <configuration name="cdr_csv.conf" description="CDR CSV Format">
      <settings>
        <!-- mod_cdr_csv always appends "cdr-csv" to log-base. -->
        <param name="log-base" value="${cdrLogBase}"/>
        <param name="default-template" value="default"/>
        <param name="legs" value="a"/>
        <param name="rotate-on-hup" value="false"/>
      </settings>
    </configuration>
  '';

  # Inbound fax: answer, render the call to a TIFF (G.711 audio path;
  # T.38 re-invites are NOT requested — see the provider posture notes in
  # docs/decisions), then hang up. uuid-named so retries never collide.
  faxEntry =
    if faxExtension == null then
      ""
    else
      ''
        <extension name="fax_receive">
          <condition field="destination_number" expression="^${faxExtension}$">
            <action application="answer"/>
            <action application="set" data="fax_use_t38=false"/>
            <action application="set" data="fax_enable_t38_request=false"/>
            <action application="set" data="fax_verbose=true"/>
            <!-- rxfax appends page after page: the in-flight name ends in
                 .part, which the fax feed never works; the rename runs
                 once rxfax returns, so only a finished fax is a .tif. -->
            <action application="rxfax" data="${faxDir}/fax_''$''${uuid}.tif.part"/>
            <action application="system" data="mv ''${faxDir}/fax_''${uuid}.tif.part ''${faxDir}/fax_''${uuid}.tif"/>
            <action application="hangup"/>
          </condition>
        </extension>
      '';

in
(lib.optionalAttrs (gatewayAllowedCidrs != [ ]) {
  "autoload_configs/acl.conf.xml" = aclConfXml;
})
// (lib.optionalAttrs (conferenceTemplate != null) {
  # Vanilla copy minus the "#"-hangup binding (see the parameter's
  # comment): every other default caller control stays identical.
  "autoload_configs/conference.conf.xml" = pkgs.runCommand "conference.conf.xml" { } ''
    sed '/<control action="hangup" digits="#"\/>/d' ${conferenceTemplate} > $out
  '';
})
// (lib.optionalAttrs enableCdr {
  "autoload_configs/cdr_csv.conf.xml" = cdrCsvConfXml;
})
// {
  "vars.xml" = pkgs.writeText "vars.xml" ''
    <include>
      <!-- Placeholder: every user in directory/default.xml carries its own password. -->
      <X-PRE-PROCESS cmd="set" data="default_password=disabled-by-nix-telephony"/>
      <X-PRE-PROCESS cmd="set" data="domain=${escapeXML domain}"/>
      <X-PRE-PROCESS cmd="set" data="domain_name=''$''${domain}"/>
      <X-PRE-PROCESS cmd="set" data="hold_music=${holdMusic}"/>
      ${optionalString (soundsDir != null) ''
        <X-PRE-PROCESS cmd="set" data="sound_prefix=${soundPrefix}"/>
      ''}
      <X-PRE-PROCESS cmd="set" data="global_codec_prefs=OPUS,G722,PCMU,PCMA"/>
      <X-PRE-PROCESS cmd="set" data="outbound_codec_prefs=PCMU,PCMA,G722,OPUS"/>
      <X-PRE-PROCESS cmd="set" data="internal_sip_port=5060"/>
      <X-PRE-PROCESS cmd="set" data="internal_tls_port=5061"/>
      <X-PRE-PROCESS cmd="set" data="external_sip_port=5080"/>
      <X-PRE-PROCESS cmd="set" data="internal_ssl_enable=true"/>
      <X-PRE-PROCESS cmd="set" data="internal_auth_calls=true"/>
      <X-PRE-PROCESS cmd="set" data="sip_tls_version=tlsv1.2"/>
      <X-PRE-PROCESS cmd="set" data="us-ring=%(2000, 4000, 440, 480)"/>
      <X-PRE-PROCESS cmd="set" data="recordings_dir=${recordingsDir}"/>
      <X-PRE-PROCESS cmd="set" data="external_rtp_ip=${externalRtpIp}"/>
      <X-PRE-PROCESS cmd="set" data="external_sip_ip=${externalSipIp}"/>
    </include>
  '';

  "autoload_configs/modules.conf.xml" = pkgs.writeText "modules.conf.xml" ''
    <configuration name="modules.conf" description="Modules">
      <modules>
        <!-- Loggers -->
        <load module="mod_console"/>
        <load module="mod_logfile"/>
        <!-- Event handlers -->
        <load module="mod_event_socket"/>
        <load module="mod_cdr_csv"/>
        <!-- Endpoints -->
        <load module="mod_sofia"/>
        <load module="mod_loopback"/>
        <!-- Applications -->
        <load module="mod_commands"/>
        <load module="mod_conference"/>
        <load module="mod_dptools"/>
        <load module="mod_expr"/>
        <load module="mod_voicemail"/>
        ${optionalString (faxExtension != null) ''<load module="mod_spandsp"/>''}
        ${optionalString (directoryBinding != null) ''<load module="mod_xml_curl"/>''}
        ${optionalString (ringHookUrl != null) ''<load module="mod_curl"/>''}
        <!-- Dialplan -->
        <load module="mod_dialplan_xml"/>
        <!-- Codecs -->
        <load module="mod_opus"/>
        <!-- Formats -->
        <load module="mod_sndfile"/>
        <load module="mod_native_file"/>
        <load module="mod_tone_stream"/>
        <load module="mod_local_stream"/>
        <!-- Say -->
        <load module="mod_say_en"/>
      </modules>
    </configuration>
  '';

  "autoload_configs/event_socket.conf.xml" = pkgs.writeText "event_socket.conf.xml" ''
    <configuration name="event_socket.conf" description="Socket Client">
      <settings>
        <param name="nat-map" value="false"/>
        <param name="listen-ip" value="127.0.0.1"/>
        <param name="listen-port" value="8021"/>
        <param name="password" value="${escapeXML eventSocketPassword}"/>
      </settings>
    </configuration>
  '';

  # Dynamic directory (mod_xml_curl): REGISTER-time lookups go to the
  # fs-directory bridge over loopback with the shared secret. The token
  # renders as a placeholder and is spliced at start (fsSecrets). Every
  # lookup re-queries (nothing caches), so a logout revokes at the next
  # REGISTER. WIRE FACT (verified in FS v1.11.1 source, 2026-10-12):
  # mod_xml_curl's auth-scheme parser knows basic/digest/NTLM/GSS/any and
  # SILENTLY IGNORES other values — a "bearer" here would degrade to Basic
  # with no log line. So: Basic it is, credentials "webphone:<secret>"
  # (CURLOPT_USERPWD's user:password shape; the bridge compares the
  # password half). The username is cosmetic.
  "autoload_configs/xml_curl.conf.xml" = pkgs.writeText "xml_curl.conf.xml" (
    if directoryBinding == null then
      "<!-- xml_curl disabled (directory.mode = static) -->"
    else
      ''
        <configuration name="xml_curl.conf" description="cURL XML Gateway">
          <bindings>
            <binding name="webphone-directory">
              <param name="gateway-url" value="${escapeXML directoryBinding.url}/fs-directory" bindings="directory"/>
              <param name="method" value="POST"/>
              <param name="auth-scheme" value="basic"/>
              <param name="gateway-credentials" value="webphone:${escapeXML directoryBinding.token}"/>
              <param name="disable-100-continue" value="true"/>
              <param name="timeout" value="3"/>
            </binding>
          </bindings>
        </configuration>
      ''
  );

  # Menu definitions consumed by the `menu` application (see ivrEntry);
  # replaces the vanilla file so no demo menus exist when ivrs = { }.
  "autoload_configs/ivr.conf.xml" = pkgs.writeText "ivr.conf.xml" ''
    <configuration name="ivr.conf" description="IVR menus">
      <menus>
      ${ivrConfXml}
      </menus>
    </configuration>
  '';

  "autoload_configs/switch.conf.xml" = pkgs.writeText "switch.conf.xml" ''
    <configuration name="switch.conf" description="Core Configuration">
      <settings>
        <param name="colorize-console" value="true"/>
        <param name="max-db-handles" value="50"/>
        <param name="db-handle-timeout" value="10"/>
        <param name="max-sessions" value="1000"/>
        <param name="sessions-per-second" value="30"/>
        <param name="loglevel" value="info"/>
        <param name="rtp-start-port" value="${toString rtpStartPort}"/>
        <param name="rtp-end-port" value="${toString rtpEndPort}"/>
        ${optionalString (
          mailerCommand != null
        ) ''<param name="mailer-app" value="${escapeXML (toString mailerCommand)}"/>''}
      </settings>
    </configuration>
  '';

  "autoload_configs/sofia.conf.xml" = pkgs.writeText "sofia.conf.xml" ''
    <configuration name="sofia.conf" description="sofia Endpoint">
      <global_settings>
        <param name="log-level" value="0"/>
      </global_settings>
      <profiles>
        <!-- Deliberately explicit: no IPv6 profiles, no extra templates. -->
        <X-PRE-PROCESS cmd="include" data="../sip_profiles/internal.xml"/>
        <X-PRE-PROCESS cmd="include" data="../sip_profiles/external.xml"/>
        ${optionalString splitTrunk ''
          <X-PRE-PROCESS cmd="include" data="../sip_profiles/trunk.xml"/>
        ''}
      </profiles>
    </configuration>
  '';

  "autoload_configs/local_stream.conf.xml" = pkgs.writeText "local_stream.conf.xml" ''
    <configuration name="local_stream.conf" description="stream files from local dir">
      <directory name="default" path="${
        if soundsDir != null then "${soundsDir}/music/8000" else "/var/lib/freeswitch/empty-moh"
      }">
        <param name="rate" value="8000"/>
        <param name="shuffle" value="true"/>
        <param name="channels" value="1"/>
        <param name="interval" value="20"/>
        <param name="timer-name" value="soft"/>
      </directory>
      <directory name="moh/8000" path="${
        if soundsDir != null then "${soundsDir}/music/8000" else "/var/lib/freeswitch/empty-moh"
      }">
        <param name="rate" value="8000"/>
        <param name="shuffle" value="true"/>
        <param name="channels" value="1"/>
        <param name="interval" value="20"/>
        <param name="timer-name" value="soft"/>
      </directory>
    </configuration>
  '';

  "sip_profiles/internal.xml" = pkgs.writeText "internal.xml" ''
    <profile name="internal">
      <settings>
        <param name="context" value="default"/>
        <param name="dialplan" value="XML"/>
        <param name="sip-port" value="''$''${internal_sip_port}"/>
        <param name="rtp-ip" value="''$''${local_ip_v4}"/>
        <param name="sip-ip" value="''$''${local_ip_v4}"/>
        <param name="ext-rtp-ip" value="''$''${external_rtp_ip}"/>
        <param name="ext-sip-ip" value="''$''${external_sip_ip}"/>
        <param name="inbound-codec-prefs" value="''$''${global_codec_prefs}"/>
        <param name="outbound-codec-prefs" value="''$''${outbound_codec_prefs}"/>
        <param name="hold-music" value="''$''${hold_music}"/>
        <param name="rtp-timer-name" value="soft"/>
        <param name="rtp-timeout-sec" value="300"/>
        <param name="rtp-hold-timeout-sec" value="1800"/>
        <param name="apply-nat-acl" value="rfc1918"/>
        <param name="aggressive-nat-detection" value="true"/>
        <param name="auth-calls" value="''$''${internal_auth_calls}"/>
        <param name="auth-subscriptions" value="true"/>
        <param name="inbound-reg-force-matching-username" value="true"/>
        <param name="nonce-ttl" value="60"/>
        <param name="manage-presence" value="true"/>
        <param name="multiple-registrations" value="true"/>
        ${optionalString (directoryBinding != null) ''
          <!-- Dynamic directory (xml_curl): an unknown user must be
               DENIED, never blind-accepted — sofia's permissive default
               would let a LOGGED-OUT session's extension keep
               registering (revocation would be a lie) and let any
               unknown caller auth calls. Static mode keeps sofia's
               default so the static rendering stays byte-identical. -->
          <param name="accept-blind-reg" value="false"/>
          <param name="accept-blind-auth" value="false"/>
        ''}
        <!-- Parse application/dtmf-relay INFO bodies (Signal=<d>) AND
             accept them alongside RFC 2833: parsing alone is not enough
             — without liberal-dtmf sofia 200-OKs keypad INFOs, logs
             "IGNORE INFO DTMF", and silently drops the digit (the
             webphone sends exactly this form). -->
        <param name="extended-info-parsing" value="true"/>
        <param name="liberal-dtmf" value="true"/>
        <!-- sofia logs "SIP auth failure (...)" lines ONLY with this
             flag (default off, source-verified in sofia_reg.c); the
             fail2ban jail's failregex matches those lines. -->
        <param name="log-auth-failures" value="true"/>
        <param name="record-path" value="''$''${recordings_dir}"/>
        <!-- Secure WebSocket for the webphone; nginx terminates the browser's
             wss and proxies here over TLS (see modules/telephony/web.nix —
             a plain ws-binding drops the browser's Via/WSS REGISTERs). -->
        <param name="wss-binding" value="${wssBindAddress}:${toString wssBindPort}"/>
        <!-- WebRTC ICE candidate screening: without this sofia screens
             candidates against wan.auto, which DENIES all private ranges —
             every LAN/LAB browser (no srflx candidates) then gets its
             INVITE rejected with 488 INCOMPATIBLE_DESTINATION. -->
        <param name="apply-candidate-acl" value="localnet.auto"/>
        <!-- TLS transport for hard/soft SIP phones (self-signed per host). -->
        <param name="tls" value="''$''${internal_ssl_enable}"/>
        <param name="tls-sip-port" value="''$''${internal_tls_port}"/>
        <param name="tls-bind-params" value="transport=tls"/>
        <param name="tls-version" value="''$''${sip_tls_version}"/>
        <param name="tls-verify-policy" value="none"/>
        ${optionalString (tlsCertDir != null) ''
          <!-- Certificates provisioned from ACME (agent.pem + cafile.pem). -->
          <param name="tls-cert-dir" value="${tlsCertDir}"/>
        ''}
      </settings>
    </profile>
  '';

  "sip_profiles/external.xml" = pkgs.writeText "external.xml" ''
    <profile name="external">
      <!-- Inbound FQDN-delivery profile; hosts the gateways unless
           trunkProfilePort moves them to the dedicated outbound profile. -->
      ${optionalString (!splitTrunk) ''
        <gateways>
          ${gatewayXml}
        </gateways>
      ''}
      <settings>
        <param name="context" value="public"/>
        <param name="dialplan" value="XML"/>
        <param name="sip-port" value="''$''${external_sip_port}"/>
        <param name="rtp-ip" value="''$''${local_ip_v4}"/>
        <param name="sip-ip" value="''$''${local_ip_v4}"/>
        <param name="ext-rtp-ip" value="''$''${external_rtp_ip}"/>
        <param name="ext-sip-ip" value="''$''${external_sip_ip}"/>
        <param name="inbound-codec-prefs" value="''$''${global_codec_prefs}"/>
        <param name="outbound-codec-prefs" value="''$''${outbound_codec_prefs}"/>
        <param name="hold-music" value="''$''${hold_music}"/>
        <param name="rtp-timer-name" value="soft"/>
        <param name="rtp-timeout-sec" value="300"/>
        <param name="aggressive-nat-detection" value="true"/>
        <!-- Inbound ITSP INVITEs are typically unauthenticated (IP-based trust).
             With gateway.allowedCidrs set, trust only the provider's
             addresses via the ACL; otherwise rely on the firewall. -->
        <param name="auth-calls" value="false"/>
        <param name="apply-inbound-acl" value="${
          if gatewayAllowedCidrs == [ ] then "none" else inboundAclName
        }"/>
      </settings>
    </profile>
  '';

  "sip_profiles/trunk.xml" = pkgs.writeText "trunk.xml" (
    if !splitTrunk then
      "<!-- trunk profile disabled (services.telephony.trunkProfilePort = null) -->"
    else
      ''
        <profile name="trunk">
          <!-- Dedicated outbound profile: hosts every gateway so their
               INVITEs egress this socket instead of the external
               profile's inbound port (the ITSP source-tuple
               discrimination class). Carrier in-dialog requests (BYE,
               re-INVITE) arrive HERE, hence the same ACL as external;
               out-of-dialog carrier requests land in the public
               context like external's would. -->
          <gateways>
            ${gatewayXml}
          </gateways>
          <settings>
            <param name="context" value="public"/>
            <param name="dialplan" value="XML"/>
            <param name="sip-port" value="${toString trunkProfilePort}"/>
            <param name="rtp-ip" value="''$''${local_ip_v4}"/>
            <param name="sip-ip" value="''$''${local_ip_v4}"/>
            <param name="ext-rtp-ip" value="''$''${external_rtp_ip}"/>
            <param name="ext-sip-ip" value="''$''${external_sip_ip}"/>
            <param name="inbound-codec-prefs" value="''$''${global_codec_prefs}"/>
            <param name="outbound-codec-prefs" value="''$''${outbound_codec_prefs}"/>
            <param name="hold-music" value="''$''${hold_music}"/>
            <param name="rtp-timer-name" value="soft"/>
            <param name="rtp-timeout-sec" value="300"/>
            <param name="aggressive-nat-detection" value="true"/>
            <param name="auth-calls" value="false"/>
            <param name="apply-inbound-acl" value="${
              if gatewayAllowedCidrs == [ ] then "none" else inboundAclName
            }"/>
          </settings>
        </profile>
      ''
  );

  "directory/default.xml" = pkgs.writeText "directory-default.xml" ''
    <include>
      <domain name="''$''${domain}">
        <params>
          <!-- Dial-time template for user/<ext> bridging. dialed_user/
               dialed_domain are RUNTIME dial variables: single-dollar
               braces like vanilla, NOT doubled pre-processor vars
               (over-escaping them breaks every user/N bridge with
               "No origination URL specified"). The wildcard profile
               searches all profiles for the contact so any transport
               (udp/tcp/ws/wss) resolves. -->
          <param name="dial-string" value="{presence_id=''${dialed_user}@''${dialed_domain}}''${sofia_contact(*/''${dialed_user}@''${dialed_domain})}"/>
        </params>
        <groups>
          <group name="default">
            <users>
              ${concatStrings (lib.mapAttrsToList userXml extensions)}
            </users>
          </group>
        </groups>
      </domain>
    </include>
  '';

  "dialplan/default.xml" = pkgs.writeText "dialplan-default.xml" ''
    <include>
      <context name="default">
        <extension name="loop_guard">
          <condition field="''${sip_looped_call}" expression="^true$">
            <action application="hangup"/>
          </condition>
        </extension>

        <extension name="echo_test">
          <condition field="destination_number" expression="^(9196)$">
            <action application="answer"/>
            <action application="echo"/>
          </condition>
        </extension>

        <extension name="voicemail_check">
          <condition field="destination_number" expression="^\*98$">
            <action application="answer"/>
            <action application="voicemail" data="check default ''$''${domain}"/>
          </condition>
        </extension>

        ${faxEntry}

        ${concatStrings (lib.mapAttrsToList ringGroupEntry ringGroups)}

        ${concatStrings (lib.mapAttrsToList extensionDialplanEntry extensions)}

        ${concatStrings (lib.mapAttrsToList ivrEntry ivrs)}

        ${concatStrings (lib.mapAttrsToList conferenceEntry conferences)}

        ${pstnEntry}

        ${agentEntry}

        <extension name="catch_all">
          <condition field="destination_number" expression="^.*$">
            <action application="hangup" data="unallocated_number"/>
          </condition>
        </extension>
      </context>
    </include>
  '';

  "dialplan/public.xml" = pkgs.writeText "dialplan-public.xml" ''
    <include>
      <context name="public">
        ${concatStrings (
          map (g: ''
            <extension name="public_did_${escapeXML g.name}">
              <condition field="destination_number" expression="^\+?${escapeXML g.did}$">${
                optionalString (
                  didAccountcodeFor g != null
                ) ''<action application="set" data="accountcode=${escapeXML (didAccountcodeFor g)}"/>''
              }${
                optionalString (agent != null && builtins.elem g.did agent.answerDids)
                  ''<action application="set" data="ai_agent_did=${escapeXML g.did}"/>${
                    optionalString (
                      agent ? languagesByDid && agent.languagesByDid ? ${g.did}
                    ) ''<action application="set" data="ai_agent_lang=${escapeXML agent.languagesByDid.${g.did}}"/>''
                  }''
              }
                <action application="transfer" data="${escapeXML (didTransferTarget g)} XML default"/>
              </condition>
            </extension>
          '') gatewayList
        )}
        ${concatStrings (
          map (
            g:
            optionalString (faxExtension != null && g ? faxDid && g.faxDid != null) ''
              <extension name="public_fax_${escapeXML g.name}">
                <condition field="destination_number" expression="^\+?${escapeXML g.faxDid}$">
                  <action application="transfer" data="${faxExtension} XML default"/>
                </condition>
              </extension>
            ''
          ) gatewayList
        )}
        <extension name="public_reject">
          <condition field="destination_number" expression="^.*$">
            <action application="hangup" data="unallocated_number"/>
          </condition>
        </extension>
      </context>
    </include>
  '';
}
