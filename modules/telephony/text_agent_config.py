"""Configuration, the mode table and the text, phone and clock helpers."""

import os
import re
import time

# ---------------------------------------------------------------- config


LOG_PREFIX = "telephony-textagent"

MAX_API_BODY = 1 << 20  # review-API request cap (drafts/edits are text)
MAX_GATEWAY_BODY = 1 << 20  # outbound text is tiny; keep the honest cap

# The autopilot ladder. The env value is the DEFAULT; the review API can
# pin a runtime override (state/mode.json) so the owner can switch
# behaviour from the webphone without a redeploy.
MODES = ("off", "drafts", "after-hours", "full")

# The machine protocol rides the fixed preamble, the persona rides the
# owner-editable brain file — same split as the voice agent, so
# reprogramming the prompt can never orphan the output contract.
DRAFT_PREAMBLE = (
    "You draft SMS replies on behalf of an account owner. You answer "
    "in the contact's language. You reply ONLY with a single JSON "
    'object: {"reply": string, "en_gloss": string, "language": string, '
    '"confidence": number} — reply is the SMS to send (concise, plain '
    "text, no emojis unless the contact uses them), en_gloss is a "
    "one-line English translation of reply (identical text when the "
    "conversation is English), language is the BCP-47 primary subtag "
    "of reply, confidence is your 0-100 self-score for how confident "
    "you are this reply is appropriate and safe to send. When unsure, "
    "say so honestly inside the reply or lower confidence below 50 — "
    "never invent facts."
)

TRANSLATE_PREAMBLE = (
    "You translate and re-tone SMS drafts. Reply ONLY with a single "
    'JSON object: {"text": string} — text is the transformed message. '
    "Preserve meaning, keep SMS length, no commentary."
)

# Heuristic language seeds: the model decides, this only feeds the
# prompt when the heuristic is confident enough to help.
POLISH_MARKERS = re.compile(r"[ąćęłńóśźż]", re.IGNORECASE)
GERMAN_MARKERS = re.compile(
    r"\b(nicht|danke|guten|hallo|bitte|termin|heute|morgen|schon|noch|sehr)\b",
    re.IGNORECASE,
)

# Counterparty-escalation patterns (the kill-switch's second arm): a
# contact repeatedly asking for a human is a frozen conversation, not
# a prompt variation.
HUMAN_REQUEST_PATTERNS = [
    re.compile(
        r"\b(real|human|person|owner|operator)\b.*\b(talk|speak|please|human)\b",
        re.IGNORECASE,
    ),
    re.compile(r"\b(human|echte[nr]?|mensch|inhaber)\b", re.IGNORECASE),
    re.compile(r"\b(cz\w*owiek|cz\w*owieka|w\w?a[śs]ciciela)\b", re.IGNORECASE),
]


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


def env_list(name, default):
    raw = os.environ.get(name, "")
    if not raw.strip():
        return list(default)
    return [item.strip() for item in raw.split(",") if item.strip()]


DEFAULT_STOP_KEYWORDS = ("STOP", "CANCEL", "UNSUBSCRIBE", "QUIT")


def is_stop_request(text, keywords=DEFAULT_STOP_KEYWORDS):
    """True when the message is an opt-out.

    Carrier conventions treat any message that OPENS with the keyword
    as a stop: "STOP PLEASE", "stop", "Unsubscribe", "STOP+help" and
    the Telnyx-style "STOP:word" all count. The keyword must still be
    its own word ("stopping by tomorrow" is a normal message), so the
    match is anchored at the start with a word boundary.
    """
    first_line = (text or "").strip().splitlines()[0].strip() if text else ""
    if not first_line:
        return False
    for keyword in keywords:
        if re.match(rf"\s*{re.escape(keyword)}\b", first_line, re.IGNORECASE):
            return True
    return False


def normalize_contact(number):
    """Canonical contact key: digits only, E.161 without the plus is
    ambiguous across sources (Telnyx sends +E164, FreeSWITCH events
    vary), so the plus is stripped everywhere and re-added on send."""
    return re.sub(r"[^\d]", "", number or "")


def with_plus(contact):
    return f"+{contact}" if contact and not contact.startswith("+") else contact


# --- envelope shapes shared with the bridge (telnyx-webhooks.py) ---
# The two services are separate files that cannot import each other;
# these are copied verbatim (same names, same semantics) so the tailer
# parses exactly the shapes the bridge accepts.

WHATSAPP_TAG = "whatsapp+"


def phone_number(value):
    if isinstance(value, str):
        return value
    if isinstance(value, dict):
        number = value.get("phone_number")
        if isinstance(number, str):
            return number
    return ""


def dict_list(value):
    """The list-of-objects shape Telnyx uses for media, to, statuses and errors.

    Anything else (a string, a number, an object, a list of scalars) is
    an empty list: a malformed field must never crash the handler.
    """
    if not isinstance(value, list):
        return []
    return [entry for entry in value if isinstance(entry, dict)]


def text_of(value):
    """The value when it is a string, else the empty string."""
    return value if isinstance(value, str) else ""


def address_entry_text(entry):
    """phone_number (Telnyx) or address (Meta echo) from one object."""
    if not isinstance(entry, dict):
        return ""
    for key in ("phone_number", "address"):
        if isinstance(entry.get(key), str):
            return entry[key]
    return ""


def first_address(value):
    """from/to in ANY accepted shape: a plain string, an object, or a
    list of objects (Telnyx) — the first address found, else ''."""
    if isinstance(value, str):
        return value
    if isinstance(value, dict):
        return address_entry_text(value)
    for entry in dict_list(value):
        found = address_entry_text(entry)
        if found:
            return found
    return ""


def is_whatsapp_payload(payload):
    return str(payload.get("type") or "").upper() == "WHATSAPP"


def whatsapp_thread_address(number):
    """The Remote key webphone stores for WhatsApp threads.

    Outbound, the owner types 'whatsapp:+49…' and webphone's dialable
    sanitizer stores 'whatsapp+49…' (letters kept, colon dropped); the
    inbound sender must tag to the SAME key or one conversation splits
    into two threads.
    """
    return WHATSAPP_TAG + number.lstrip("+")


def whatsapp_inbound_text(payload):
    """Inbound WhatsApp text (Telnyx messaging envelope or Meta-style
    body object); media is ignored here, the text agent drafts on text
    and honest markers only."""
    parts = []
    envelope_text = payload.get("text")
    if isinstance(envelope_text, str) and envelope_text:
        parts.append(envelope_text)
    body = payload.get("body")
    if isinstance(body, dict):
        kind = body.get("type")
        content = body.get(kind) if isinstance(kind, str) else None
        content = content if isinstance(content, dict) else {}
        if kind == "text":
            inner = content.get("body")
            if isinstance(inner, str) and inner:
                parts.append(inner)
        elif kind in ("image", "video", "audio", "document", "sticker"):
            caption = content.get("caption")
            if isinstance(caption, str) and caption:
                parts.append(caption)
        elif kind == "location":
            parts.append("[location]")
        elif kind == "contacts":
            parts.append("[contact card]")
        elif kind == "reaction":
            parts.append(f"[reaction] {content.get('emoji', '')}".rstrip())
        elif kind:
            parts.append(f"[WhatsApp {kind} message]")
    return "\n".join(parts)


def meta_message_body(payload):
    """Meta cloud API relay shape: payload.messages[0].text.body."""
    for message in dict_list(payload.get("messages")):
        text = message.get("text")
        if isinstance(text, dict) and isinstance(text.get("body"), str):
            return text["body"]
    return ""


def whatsapp_destination(contact):
    """An SMS is never sent down a WhatsApp thread: a contact keyed as
    whatsapp+<digits> goes out on the WhatsApp lane as whatsapp:+<digits>."""
    if contact.startswith(WHATSAPP_TAG):
        return f"whatsapp:+{contact[len(WHATSAPP_TAG) :]}"
    return with_plus(contact)


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + "Z"


def parse_hhmm(value, fallback_minutes):
    match = re.match(r"^(\d{1,2}):(\d{2})$", value or "")
    if not match:
        return fallback_minutes
    hours, minutes = int(match.group(1)), int(match.group(2))
    if hours > 23 or minutes > 59:
        return fallback_minutes
    return hours * 60 + minutes


def minutes_now():
    local = time.localtime()
    return local.tm_hour * 60 + local.tm_min


class Config:
    def __init__(self):
        self.http_port = env_int("HTTP_PORT", 8072)
        self.api_base = env(
            "GEMINI_API_BASE",
            "https://generativelanguage.googleapis.com/v1beta",
        ).rstrip("/")
        self.llm_model = env("GEMINI_LLM_MODEL", "gemini-3.8-flash")
        self.llm_fallbacks = []
        seen_models = {self.llm_model}
        for model in env_list("GEMINI_LLM_FALLBACKS", []):
            if model and model not in seen_models:
                seen_models.add(model)
                self.llm_fallbacks.append(model)
        # Non-final fallback attempts get a shorter leash: a hung model
        # (the 2026-10-23 3.8-flash class) must not eat the whole draft
        # window before the standby is tried.
        self.llm_attempt_timeout = env_int("GEMINI_LLM_ATTEMPT_TIMEOUT", 25)
        self.owner_name = env("TEXTAGENT_OWNER_NAME", "")
        self.languages = env_list("TEXTAGENT_LANGUAGES", ["en", "de", "pl"])
        self.history_messages = env_int("TEXTAGENT_HISTORY_MESSAGES", 20)
        self.draft_ttl = env_int("TEXTAGENT_DRAFT_TTL", 86400)
        raw_mode = env("TEXTAGENT_MODE", "drafts")
        if raw_mode not in MODES:
            # A typo in a drop-in file must fail toward safety: an
            # unknown value can never mean MORE autonomy, so the unit
            # runs with automation off until the operator fixes it.
            log(
                f"TEXTAGENT_MODE {raw_mode!r} is not one of {', '.join(MODES)} "
                "- running with automation OFF; fix the drop-in and restart"
            )
            raw_mode = "off"
        self.mode = raw_mode
        self.working_start = parse_hhmm(env("TEXTAGENT_WORKING_START", "09:00"), 540)
        self.working_end = parse_hhmm(env("TEXTAGENT_WORKING_END", "18:00"), 1080)
        self.confidence_threshold = env_int("TEXTAGENT_CONFIDENCE_THRESHOLD", 80)
        self.signature_template = env(
            "TEXTAGENT_SIGNATURE",
            "(automated reply for {owner} — reply STOP to opt out)",
        )
        self.max_auto_per_conversation = env_int("TEXTAGENT_MAX_AUTO", 3)
        self.vip_numbers = [normalize_contact(number) for number in env_list("TEXTAGENT_VIP", [])]
        self.opt_out_keywords = env_list(
            "TEXTAGENT_OPT_OUT_KEYWORDS",
            [
                "STOP",
                "STOPALL",
                "UNSUBSCRIBE",
                "CANCEL",
                "END",
                "QUIT",
                "STOPP",
                "REZYGNUJĘ",
                "REZYGNUJE",
            ],
        )
        self.briefing_hour = env_int("TEXTAGENT_BRIEFING_HOUR", 8)
        self.missed_call_enabled = env("TEXTAGENT_MISSED_CALL", "1") == "1"
        self.missed_call_grace = env_int("TEXTAGENT_MISSED_CALL_GRACE", 300)
        self.lens_url = env("TEXTAGENT_LENS_URL", "")
        self.lens_context_days = env_int("TEXTAGENT_LENS_CONTEXT_DAYS", 90)
        self.webhook_log = env("TEXTAGENT_WEBHOOK_LOG", "")
        self.transcripts_dir = env("TEXTAGENT_TRANSCRIPTS_DIR", "")
        self.bridge_url = env("TEXTAGENT_BRIDGE_URL", "")
        self.esl_host = env("ESL_HOST", "127.0.0.1")
        self.esl_port = env_int("ESL_PORT", 8021)
        self.esl_password = env("ESL_PASSWORD", "")
        self.state_dir = env("TEXTAGENT_STATE_DIR", "/var/lib/telephony-textagent")
        self.mailer_command = env("TEXTAGENT_MAILER_COMMAND", "")
        self.briefing_from = env("TEXTAGENT_BRIEFING_FROM", "")
        self.briefing_to = env("TEXTAGENT_BRIEFING_TO", "")
        creds = (
            os.environ.get("CREDENTIALS_DIRECTORY")
            or os.environ.get("CREDENTIALS_DIR")
            or "/run/credentials/telephony-textagent.service"
        )
        self.creds_dir = creds
        self.api_key = self._credential("gemini_key")
        self.system_prompt = self._credential("system_prompt")
        self.shared_secret = self._credential("shared_secret")
        self.gateway_secret = self._credential("gateway_secret")
        self.esl_password = self._credential("esl_pass") or self.esl_password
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

    def signature(self):
        owner = self.owner_name or "the owner"
        return self.signature_template.replace("{owner}", owner)

    def system_prompt_text(self):
        # Re-read per draft: an edit plus a restart reprograms the agent
        # (same contract as the voice agent's brain file).
        if self.system_prompt is None:
            return ""
        try:
            with open(os.path.join(self.creds_dir, "system_prompt"), encoding="utf-8") as handle:
                return handle.read().strip()
        except OSError:
            return self.system_prompt
