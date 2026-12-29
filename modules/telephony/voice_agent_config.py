"""Configuration, credentials and the localized fallback lines."""

import json
import os
import time

# ---------------------------------------------------------------- config


LOG_PREFIX = "telephony-agent"

# The spoken persona always rides the owner's prompt: these two lines are
# the machine protocol (transfer/end directives) and must stay out of the
# owner-editable brain file so reprogramming can never orphan the actions.
SYSTEM_PREAMBLE = (
    "You are a friendly voice assistant speaking on a live phone call. "
    "Keep replies short and natural; this is spoken audio, not chat. "
    "If the caller asks for a human or needs something you cannot do, "
    "end your reply with the exact directive [ACTION: transfer]. "
    "When the conversation is complete, end your reply with [ACTION: end]. "
    "Never say the directives out loud."
)


def log(message):
    print(f"[{LOG_PREFIX}] {time.strftime('%H:%M:%S')} {message}", flush=True)


def env(name, default=None):
    value = os.environ.get(name)
    return value if value not in (None, "") else default


def env_int(name, default):
    try:
        return int(os.environ.get(name, "") or default)
    except ValueError:
        return default


def env_json(name, default):
    """A JSON-object env var (empty/absent -> default; malformed -> the
    default plus a loud log — a broken mapping must degrade to the
    default language, never crash the agent)."""
    raw = os.environ.get(name, "").strip()
    if not raw:
        return dict(default)
    try:
        value = json.loads(raw)
        if isinstance(value, dict) and all(isinstance(k, str) and isinstance(v, str) for k, v in value.items()):
            return value
    except ValueError:
        pass
    log(f"{name}: malformed JSON object, using the default mapping")
    return dict(default)


# Hard per-call ceiling enforced by the dispatch loop's watchdog: a call
# whose handler is pinned (a wedged FreeSWITCH app, a lost socket) still
# gets hung up instead of parking the caller forever. Configurable via
# AGENT_CALL_MAX_SECONDS so tests and deployments can tighten it.
CALL_MAX_SECONDS = env_int("AGENT_CALL_MAX_SECONDS", 1800)


# Localized fallback lines: everything the agent says that is NOT model
# output (silence farewell, error apology, transfer line, time-up
# goodbye). Languages key on the primary subtag of the call's BCP-47 tag;
# unmapped languages fall back to English. German lines are written
# ASCII-safe (no umlauts) so no TTS voice chokes on encoding.
FALLBACK_LINES = {
    "en": {
        "silence": "I did not hear anything. Thank you and goodbye.",
        "chat_error_transfer": "Sorry, I had trouble understanding. Let me transfer you.",
        "chat_error_end": "Sorry, I had trouble understanding. Goodbye.",
        "connecting": "One moment, connecting you.",
        "goodbye": "Thank you and goodbye.",
        "time_up": "That is all the time we have. Goodbye.",
    },
    "de": {
        "silence": "Ich habe nichts gehoert. Vielen Dank und auf Wiederhoeren.",
        "chat_error_transfer": "Entschuldigung, ich hatte Schwierigkeiten. Ich verbinde Sie weiter.",
        "chat_error_end": "Entschuldigung, ich hatte Schwierigkeiten. Auf Wiederhoeren.",
        "connecting": "Einen Moment, ich verbinde Sie.",
        "goodbye": "Vielen Dank und auf Wiederhoeren.",
        "time_up": "Unsere Zeit ist um. Auf Wiederhoeren.",
    },
}


def fallback_line(language, key):
    table = FALLBACK_LINES.get((language or "en").split("-")[0].lower(), FALLBACK_LINES["en"])
    return table.get(key, FALLBACK_LINES["en"][key])


class Config:
    def __init__(self):
        self.esl_host = env("ESL_HOST", "127.0.0.1")
        self.esl_port = env_int("ESL_PORT", 8021)
        self.api_base = env(
            "GEMINI_API_BASE",
            "https://generativelanguage.googleapis.com/v1beta",
        ).rstrip("/")
        self.llm_model = env("GEMINI_LLM_MODEL", "gemini-3.8-flash")
        self.tts_model = env("GEMINI_TTS_MODEL", "gemini-3.8-flash-lite-tts")
        self.voice = env("GEMINI_VOICE", "Kore")
        self.language = env("GEMINI_LANGUAGE", "en-US")
        self.greeting = env("AGENT_GREETING", "Hello, how can I help you?")
        # Per-DID bilingual wiring (services.telephony.agent.languageByDid
        # / greetingByDid render these as JSON objects).
        self.languages_by_did = env_json("AGENT_LANGUAGES_BY_DID", {})
        self.greetings_by_did = env_json("AGENT_GREETINGS_BY_DID", {})
        self.transfer_destination = env("AGENT_TRANSFER_DESTINATION", "")
        # Dialplan destination of the voicemail deposit the module generates
        # for services.telephony.agent.voicemailMember; empty = a call the
        # agent cannot finish is hung up (the behaviour without a member).
        self.voicemail_destination = env("AGENT_VOICEMAIL_DESTINATION", "")
        self.max_turns = env_int("AGENT_MAX_TURNS", 20)
        self.turn_max_seconds = env_int("AGENT_TURN_MAX_SECONDS", 10)
        self.max_call_seconds = env_int("AGENT_MAX_CALL_SECONDS", 600)
        # How long the dispatch loop may sit idle on the LIVE event socket
        # before it ticks the per-call watchdog again. An idle timeout is
        # a normal tick, never a reason to reconnect.
        self.event_idle_seconds = env_int("AGENT_EVENT_IDLE_SECONDS", 30)
        self.silence_threshold = env_int("AGENT_SILENCE_THRESHOLD", 300)
        self.silence_hits = env_int("AGENT_SILENCE_HITS", 70)
        # No-speech cap per turn: closes an empty turn quickly instead of
        # burning turn_max_seconds (a silent caller then hears the retry
        # loop + farewell in seconds, not tens of seconds of dead air).
        self.initial_silence_ms = env_int("AGENT_INITIAL_SILENCE_MS", 3000)
        self.turns_dir = env("AGENT_TURNS_DIR", "/var/lib/telephony/recordings/ai-turns")
        self.transcripts_dir = env(
            "AGENT_TRANSCRIPTS_DIR",
            "/var/lib/telephony/recordings/transcripts",
        )
        self.http_port = env_int("HTTP_PORT", 8070)
        # $CREDENTIALS_DIRECTORY is the variable systemd actually exports
        # (since v244). $CREDENTIALS_DIR was never a systemd variable —
        # reading it alone made every credential silently read as absent
        # and the agent FATAL "esl_pass credential missing" on every start
        # (2026-10-01 outage). The unit-named path is the stable fallback
        # systemd.exec(5) documents for system services.
        creds = (
            os.environ.get("CREDENTIALS_DIRECTORY")
            or os.environ.get("CREDENTIALS_DIR")
            or "/run/credentials/telephony-agent.service"
        )
        self.creds_dir = creds
        self.api_key = self._credential("gemini_key")
        self.esl_password = self._credential("esl_pass") or env("ESL_PASSWORD", "")
        self.system_prompt = self._credential("system_prompt") or ""
        self.api_key_placeholder = self.api_key is None or self.api_key.startswith("PLACEHOLDER")

    def _credential(self, name):
        path = os.path.join(self.creds_dir, name) if self.creds_dir else None
        if not path or not os.path.isfile(path):
            return None
        try:
            with open(path, encoding="utf-8") as handle:
                return handle.read().strip()
        except OSError as error:
            log(f"credential {name} unreadable: {error}")
            return None
