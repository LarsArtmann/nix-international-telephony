# services.telephony.agent: the Gemini AI voice agent.
#
# A loopback stdlib-Python service (voice-agent.py and its voice_agent_*
# sibling modules, this directory) that
# drives answered calls over the FreeSWITCH event socket: play a
# TTS-rendered greeting, then loop "record utterance -> transcribe ->
# chat -> speak" against Google's Gemini API until the model asks for a
# transfer ([ACTION: transfer] to agent.transferDestination) or an end
# ([ACTION: end]), the caller dials 0, or a turn/time cap trips.
#
#   * Inbound reach: agent.answerDids (intercepted in the public
#     dialplan before the gateway didDestination) and the internal
#     agent.extension.
#   * Full-call recording is the dialplan's job (the agent extension
#     carries the same recordingActions as every other path) and
#     therefore requires recording.enable; this service only writes
#     per-turn WAVs (deleted after transcription) and the JSONL
#     transcript next to the call recording.
#   * A call the agent cannot finish (time cap, three silent turns, a
#     model or handler error, no transferDestination) is handed to the
#     voicemail deposit the dialplan generates for agent.voicemailMember
#     instead of a hangup; null keeps the hangup those paths always had.
#   * Secrets ride $CREDENTIALS_DIRECTORY (LoadCredential): the Gemini API
#     key, the event-socket password and the system prompt (the
#     agent's brain, read per call so an edit plus a unit restart
#     reprograms it).
#   * GET /health on the loopback httpPort reports liveness and the
#     credential state (a PLACEHOLDER* API key fails closed honestly:
#     callers get a farewell and a transfer to the human destination
#     when one is configured).
#
# Honest limits (v1): turn-based conversation, no barge-in; endpointing
# is the record app's silence detector; DTMF-0 transfers land at the
# next step boundary (worst case one turn later).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.telephony;
  shared = import ./shared.nix { inherit config lib; };
  inherit (shared) recordingsDir gatewaysForFs;
  # The agent's entry plus the five modules it re-exports, in one
  # directory: the entry puts its own directory on sys.path, so the unit
  # and the stdlib suite load the same siblings the same way.
  agentLib = pkgs.runCommand "telephony-agent-lib" { } ''
    mkdir -p $out
    for file in ${./voice-agent.py} ${./voice_agent_config.py} ${./voice_agent_audio.py} ${./voice_agent_gemini.py} ${./voice_agent_esl.py} ${./voice_agent_turns.py}; do
      install -m 0555 $file $out/$(basename $file | cut -d- -f2-)
    done
  '';
in
{
  config = lib.mkIf (cfg.enable && cfg.agent.enable) {
    assertions = [
      {
        assertion = cfg.recording.enable;
        message = "services.telephony.agent requires recording.enable (agent calls are calls; the agent extension records through the same path as every other dialplan destination).";
      }
      {
        assertion = cfg.agent.systemPromptFile != null;
        message = "services.telephony.agent.systemPromptFile is required when agent is enabled (the system prompt is the agent's brain; it is a runtime file, not an inline option, so prompts with personal data stay out of the store).";
      }
      {
        assertion = cfg.agent.apiKeyFile != null;
        message = "services.telephony.agent.apiKeyFile is required when agent is enabled (a PLACEHOLDER value fails closed by design, but the file must exist or the unit cannot start).";
      }
      {
        assertion = cfg.eventSocketPasswordFile != null || cfg.eventSocketPassword != "";
        message = "services.telephony.agent needs the event socket: set eventSocketPasswordFile (or the inline eventSocketPassword in throwaway/demo postures) — the agent authenticates with the same secret.";
      }
      {
        assertion = lib.all (
          did: lib.any (gateway: gateway.did == did) (lib.attrValues gatewaysForFs)
        ) cfg.agent.answerDids;
        message = "services.telephony.agent.answerDids: every DID must be the did of a configured gateway (the interception happens in the public dialplan's DID handling).";
      }
      {
        assertion = cfg.agent.voicemailMember == null || cfg.extensions ? ${cfg.agent.voicemailMember};
        message = "services.telephony.agent.voicemailMember must be a defined extension (the deposit goes into that extension's mailbox, the same rule ring-group members follow).";
      }
    ];

    warnings = lib.mkIf (cfg.agent.transferDestination == null) [
      "services.telephony.agent.transferDestination is null: transfer requests ([ACTION: transfer], caller DTMF 0) end the call with a farewell instead of reaching a human."
    ];

    systemd.services.telephony-agent = {
      description = "Gemini AI voice agent: drives answered calls over the FreeSWITCH event socket";
      after = [
        "network-online.target"
        "freeswitch.service"
      ]
      ++ lib.optionals cfg.recording.enable [ "telephony-recordings-dir.service" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = shared.eslEnv // {
        GEMINI_API_BASE = cfg.agent.geminiApiBase;
        GEMINI_LLM_MODEL = cfg.agent.llmModel;
        GEMINI_TTS_MODEL = cfg.agent.ttsModel;
        GEMINI_VOICE = cfg.agent.voice;
        GEMINI_LANGUAGE = cfg.agent.language;
        AGENT_GREETING = cfg.agent.greeting;
        AGENT_TRANSFER_DESTINATION =
          if cfg.agent.transferDestination != null then cfg.agent.transferDestination else "";
        # The dialplan destination of the voicemail deposit generated for
        # agent.voicemailMember (modules/freeswitch.nix names it the same
        # way); empty = the failure paths hang the caller up.
        AGENT_VOICEMAIL_DESTINATION =
          if cfg.agent.voicemailMember != null then "voicemail_${cfg.agent.voicemailMember}" else "";
        AGENT_MAX_TURNS = toString cfg.agent.maxTurns;
        AGENT_TURN_MAX_SECONDS = toString cfg.agent.turnMaxSeconds;
        AGENT_MAX_CALL_SECONDS = toString cfg.agent.maxCallSeconds;
        AGENT_SILENCE_THRESHOLD = toString cfg.agent.silenceThreshold;
        AGENT_SILENCE_HITS = toString cfg.agent.silenceHits;
        AGENT_INITIAL_SILENCE_MS = toString cfg.agent.initialSilenceMs;
        AGENT_TURNS_DIR = "${recordingsDir}/ai-turns";
        AGENT_TRANSCRIPTS_DIR = "${recordingsDir}/transcripts";
        HTTP_PORT = toString cfg.agent.httpPort;
        # Per-DID bilingual wiring (languageByDid/greetingByDid): one
        # JSON object each (greetings contain commas and quotes — a flat
        # pair encoding would be lossy).
        AGENT_LANGUAGES_BY_DID = builtins.toJSON cfg.agent.languageByDid;
        AGENT_GREETINGS_BY_DID = builtins.toJSON cfg.agent.greetingByDid;
      };
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${agentLib}/voice-agent.py";
        # SIGHUP = `systemctl reload telephony-agent`: re-read the prompt
        # credential and retry the greeting render in the agent's
        # background thread — the event socket and active calls never
        # drop. A NEWLY EDITED prompt text still needs a restart (the
        # LoadCredential copy is a start-time snapshot); the guaranteed
        # reload win is greeting-render recovery after a boot-time
        # Gemini outage.
        ExecReload = "${pkgs.util-linux}/bin/kill -HUP $MAINPID";
        StateDirectory = "telephony-agent";
        DynamicUser = true;
        # The event-socket password, the API key and the system prompt are
        # read once at start (LoadCredential files are start-time copies;
        # a prompt edit plus `systemctl restart telephony-agent`
        # reprograms the agent); systemd sources the files as root, so no
        # supplementary path access is needed. The inline-password demo
        # posture rides the environment instead (that secret is already
        # store-plaintext by demo convention).
        LoadCredential = [
          "gemini_key:${cfg.agent.apiKeyFile}"
          "system_prompt:${cfg.agent.systemPromptFile}"
        ]
        ++ lib.optionals (cfg.eventSocketPasswordFile != null) [
          "esl_pass:${cfg.eventSocketPasswordFile}"
        ];
        # Writes only its two subtrees of the shared recordings dir
        # (turn WAVs and transcripts), never the call recordings next to
        # them; the group is the recordings story shared with FreeSWITCH
        # (writer) and the pbx-lens (serves them in its recordings browser).
        # tmpfiles below creates both directories before the unit starts.
        SupplementaryGroups = [ "telephony" ];
        ReadWritePaths = [
          "${recordingsDir}/ai-turns"
          "${recordingsDir}/transcripts"
        ];
        Restart = "on-failure";
        RestartSec = 5;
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

    # Turn + transcript directories under the shared recordings dir: the
    # setgid bit keeps new files group-owned by telephony (the nginx
    # serving story), tmpfiles creates the parents if needed so the unit
    # does not depend on recording.enable's oneshot having run first.
    systemd.tmpfiles.rules = [
      "d ${recordingsDir}/ai-turns 2770 root telephony - -"
      "d ${recordingsDir}/transcripts 2770 root telephony - -"
    ];
  };
}
