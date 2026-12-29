# Interface of services.telephony: the agent options. Part of the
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
    digitString
    ;
in
{
  options.services.telephony = {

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

      voicemailMember = lib.mkOption {
        type = lib.types.nullOr digitString;
        default = null;
        example = "1000";
        description = ''
          Mailbox the agent hands a caller to when it cannot finish the
          call (time cap, three silent turns, a model or handler error,
          no transferDestination): the dialplan gains one internal
          extension that deposits into this extension's voicemail —
          the same box a ring group's no-answer uses when its
          voicemailMember names it. null keeps today's behaviour: those
          paths hang the caller up. Must be a defined extension.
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
  };
}
