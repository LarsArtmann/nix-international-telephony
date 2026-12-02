#!/usr/bin/env python3
"""telephony-agent: the Gemini AI voice agent.

A loopback stdlib service that turns inbound FreeSWITCH calls into
conversations with Google's Gemini models:

  1. The dialplan answers the caller, (optionally) starts the full-call
     stereo recording like every other dialplan path, stamps
     ai_agent=1 and parks the channel.
  2. This service sees the CHANNEL_PARK event and drives the call over
     the event socket: it plays a TTS-rendered greeting, then loops
     "record one caller utterance -> transcribe (audio input) ->
     answer (chat) -> speak the answer (Gemini 3.8 text-to-speech)"
     until the caller or the model ends the call ([ACTION: end]) or
     asks for a human ([ACTION: transfer] -> uuid_transfer to
     AGENT_TRANSFER_DESTINATION).
  3. Every turn is appended to a JSONL transcript next to the call
     recording; the per-turn audio files are deleted after
     transcription (the full-call recording is the permanent record).
  4. GET /health (loopback only) reports liveness, call counters and
     the credential state without exposing conversation data.

Honest limits (v1): turn-based, not full duplex. There is no barge-in;
a caller waits for the current record/playback step to finish before a
DTMF-0 transfer or a new utterance is honored. Endpointing is
agent-side energy VAD over the growing uuid_record file (the 2026-10-28
live forensics: the blocking `record` app on a parked channel never
closes on silence and never yields transcribable audio — every caller
sat in dead air; uuid_record is the same media-bug recorder the
dialplan's record_session uses, which provably captures the caller leg).

Credentials ride $CREDENTIALS_DIRECTORY (systemd LoadCredential; see
Config.creds_dir for the resolution order):
  gemini_key     - Gemini API key; a PLACEHOLDER* value fails closed
                   (greeting + honest not-configured message, then
                   transfer to the human destination when configured)
  esl_pass       - FreeSWITCH event-socket password
  system_prompt  - the agent's brain, read at unit start; a prompt edit
                   plus `systemctl restart telephony-agent` reprograms
                   the agent (SIGHUP re-reads the credential copy and
                   re-renders the greeting, but plain LoadCredential
                   copies are start-time snapshots — see reload_config)

Contracts are pinned by tests/test_voice_agent.py (stdlib unittest).
"""

import array
import base64
import http.client
import json
import math
import os
import queue
import signal
import socket
import struct
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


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


# ---------------------------------------------------------------- audio


def wav_header(num_samples, sample_rate, bits_per_sample=16, audio_format=1, channels=1):
    byte_rate = sample_rate * channels * bits_per_sample // 8
    block_align = channels * bits_per_sample // 8
    data_size = num_samples * block_align
    return (
        b"RIFF"
        + struct.pack("<I", 36 + data_size)
        + b"WAVE"
        + b"fmt "
        + struct.pack(
            "<IHHIIHH",
            16,
            audio_format,
            channels,
            sample_rate,
            byte_rate,
            block_align,
            bits_per_sample,
        )
        + b"data"
        + struct.pack("<I", data_size)
    )


def ensure_wav(data, mime, default_rate=24000):
    """Normalize an API audio payload to a WAV file FreeSWITCH can play.

    FreeSWITCH resamples on playback, so the original rate does not need
    converting; only headerless raw payloads (audio/l16, audio/mulaw)
    need a header synthesized.
    """
    if data[:4] == b"RIFF":
        return data
    mime = (mime or "").lower()
    rate = default_rate
    for part in mime.replace(";", " ").split():
        if part.startswith("rate="):
            try:
                rate = int(part.split("=", 1)[1])
            except ValueError:
                pass
    if "mulaw" in mime:
        return wav_header(len(data), 8000, bits_per_sample=8, audio_format=7) + data
    return wav_header(len(data) // 2, rate) + data


# ---------------------------------------------------------------- gemini


def walk_collect(obj, wanted_type):
    """Collect payload fields of one item type from any response shape.

    The documented CreateInteraction response nests model output under
    steps[].content[] with type-tagged blocks, but the walker deliberately
    ignores the envelope: model shapes drift, and a shape-tolerant reader
    turns that drift into a logged warning instead of a failed call.
    """
    found = []

    def visit(node):
        if isinstance(node, dict):
            node_type = node.get("type") or node.get("mimeType") or node.get("mime_type")
            if node_type == wanted_type:
                data = node.get("text") or node.get("data")
                if data:
                    found.append((data, node.get("mime_type") or node.get("mimeType")))
            inline = node.get("inlineData") or node.get("inline_data")
            if isinstance(inline, dict) and inline.get("data"):
                found.append((inline["data"], inline.get("mimeType") or inline.get("mime_type")))
            for value in node.values():
                visit(value)
        elif isinstance(node, list):
            for item in node:
                visit(item)

    visit(obj)
    return found


class GeminiError(RuntimeError):
    pass


class GeminiClient:
    def __init__(self, config):
        self.config = config

    def _request(self, payload, timeout=60):
        request = urllib.request.Request(
            f"{self.config.api_base}/interactions",
            data=json.dumps(payload).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "x-goog-api-key": self.config.api_key,
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read().decode("utf-8")
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")[:500]
            raise GeminiError(f"HTTP {error.code}: {detail}") from error
        except (urllib.error.URLError, TimeoutError, OSError, http.client.HTTPException) as error:
            raise GeminiError(f"request failed: {error}") from error
        try:
            return json.loads(raw)
        except ValueError as error:
            # A provider hiccup (HTML error page, truncated body) must be
            # a GeminiError, not a bare ValueError: the call loop and the
            # greeting render recover from GeminiError, a ValueError
            # becomes a boot crash loop or a silent reload death.
            raise GeminiError(f"non-JSON response: {raw[:200]}") from error

    def _audio_content(self, wav_bytes):
        return {
            "type": "audio",
            "mime_type": "audio/wav",
            "data": base64.b64encode(wav_bytes).decode("ascii"),
            "sample_rate": 8000,
            "channels": 1,
        }

    def transcribe(self, wav_bytes):
        payload = {
            "model": self.config.llm_model,
            "input": [
                {
                    "type": "user_input",
                    "content": [
                        {
                            "type": "text",
                            "text": "Transcribe this phone-audio utterance "
                            "verbatim. Reply with the transcript text only.",
                        },
                        self._audio_content(wav_bytes),
                    ],
                }
            ],
            "store": False,
        }
        texts = walk_collect(self._request(payload), "text")
        if not texts:
            raise GeminiError("transcription response carried no text")
        return texts[0][0].strip()

    def chat(self, system_prompt, turns):
        steps = []
        for role, text in turns:
            step_type = "user_input" if role == "caller" else "model_output"
            # Consecutive same-side turns merge into one step (the API
            # alternates user_input/model_output steps).
            if steps and steps[-1]["type"] == step_type:
                steps[-1]["content"][0]["text"] += f"\n{text}"
            else:
                steps.append(
                    {
                        "type": step_type,
                        "content": [{"type": "text", "text": text}],
                    }
                )
        if not steps or steps[-1]["type"] == "model_output":
            steps.append(
                {
                    "type": "user_input",
                    "content": [{"type": "text", "text": "(continue)"}],
                }
            )
        payload = {
            "model": self.config.llm_model,
            "input": steps,
            "system_instruction": f"{SYSTEM_PREAMBLE}\n\n{system_prompt}",
            "store": False,
        }
        texts = walk_collect(self._request(payload), "text")
        if not texts:
            raise GeminiError("chat response carried no text")
        return self._split_action(texts[-1][0].strip())

    def _split_action(self, text):
        action = None
        for directive in ("[action: transfer]", "[action: end]"):
            position = text.lower().rfind(directive)
            if position >= 0:
                action = directive[len("[action: ") : -1]
                text = (text[:position] + text[position + len(directive) :]).strip()
        return text, action

    def speak(self, text, language=None):
        payload = {
            "model": self.config.tts_model,
            "input": [
                {
                    "type": "user_input",
                    "content": [{"type": "text", "text": text}],
                }
            ],
            "response_format": {
                "type": "audio",
                "mime_type": "audio/wav",
                "sample_rate": 8000,
            },
            "generation_config": {
                "speech_config": [
                    {
                        "voice": self.config.voice,
                        "language": language or self.config.language,
                    }
                ]
            },
            "store": False,
        }
        audios = walk_collect(self._request(payload), "audio")
        if not audios:
            raise GeminiError("speech response carried no audio")
        data, mime = audios[0]
        return ensure_wav(base64.b64decode(data), mime)


# ---------------------------------------------------------------- esl


class ESLCommandError(RuntimeError):
    """The event socket refused a command (-ERR reply) or never answered
    it within the timeout."""


class ExecuteWaiter:
    """One pending sendmsg-execute completion (a named type over the
    bare (matcher, holder-dict, Event) 3-tuple it replaces — the shape
    is load-bearing across register/resolve/clear, so it gets a name).

    The reader thread resolves the FIRST registered matcher that claims
    a CHANNEL_EXECUTE_COMPLETE into `event` and sets `signal`; the
    issuing sendmsg_execute waits on `signal` under a deadline and an
    abort flag (the call's hung-up event)."""

    def __init__(self, matcher):
        self.matcher = matcher
        self.event = None
        self.signal = threading.Event()


class ESLClient:
    """Inbound event-socket client: plain auth, `events plain`, api and
    sendmsg commands, with a reader thread fanning replies and events
    into queues so handlers can wait on execute completions."""

    def __init__(self, host, port, password):
        self.host = host
        self.port = port
        self.password = password
        self.sock = None
        self.file = None
        self.events = queue.Queue()
        self.replies = queue.Queue()
        self._pending_replies = []
        self._reply_lock = threading.Lock()
        self.connected = threading.Event()
        self._send_lock = threading.Lock()
        self._reader = None
        self._execute_waiters = []
        self._execute_lock = threading.Lock()

    def connect(self, timeout=10):
        self.sock = socket.create_connection((self.host, self.port), timeout=timeout)
        self.file = self.sock.makefile("rb")
        # The handshake reads ride the socket timeout so a silent or wrong
        # peer fails within `timeout` seconds instead of blocking forever.
        try:
            content_type, _, _ = self._read_frame()
            if content_type != "auth/request":
                raise ESLCommandError(f"unexpected ESL greeting: {content_type}")
            self._send_raw(f"auth {self.password}\n\n")
            content_type, headers, body = self._read_frame()
            if content_type != "command/reply" or "+ok" not in headers.get("reply-text", body).lower():
                raise ESLCommandError(f"ESL auth refused: {body.strip()}")
            self._send_raw("events plain CHANNEL_PARK CHANNEL_HANGUP CHANNEL_EXECUTE_COMPLETE DTMF\n\n")
            content_type, headers, body = self._read_frame()
            if content_type != "command/reply" or "+ok" not in headers.get("reply-text", body).lower():
                raise ESLCommandError(f"ESL event subscription refused: {body.strip()}")
        except ESLCommandError:
            self.close()
            raise
        except (TimeoutError, ConnectionError, OSError, ValueError) as error:
            self.close()
            raise ESLCommandError(f"ESL handshake failed: {error}") from error
        # Once subscribed the connection sits idle for long stretches;
        # blocking reads again so the reader thread never times out on a
        # quiet period.
        self.sock.settimeout(None)
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()
        self.connected.set()
        log(f"event socket connected {self.host}:{self.port}")

    def _read_frame(self):
        headers = {}
        while True:
            line = self.file.readline()
            if not line:
                raise ConnectionError("ESL closed the connection")
            line = line.decode("utf-8", "replace").strip()
            if not line:
                break
            if ":" in line:
                key, value = line.split(":", 1)
                headers[key.strip().lower()] = value.strip()
        body = b""
        length = int(headers.get("content-length", "0") or 0)
        if length:
            body = self.file.read(length)
        return headers.get("content-type", ""), headers, body.decode("utf-8", "replace")

    def _read_loop(self):
        try:
            while True:
                content_type, headers, body = self._read_frame()
                if content_type == "text/event-plain":
                    event = self._parse_event(body)
                    if not self._resolve_execute(event):
                        self.events.put(event)
                elif content_type in (
                    "command/reply",
                    "api/response",
                    "text/event-json",
                ):
                    # command/reply answers carry their text in Reply-Text
                    # (no body); api/response carries it in the body.
                    text = headers.get("reply-text", body) if content_type == "command/reply" else body
                    with self._reply_lock:
                        if self._pending_replies:
                            # Correlate by order: the oldest sender on the
                            # single connection gets the next answer.
                            self._pending_replies.pop(0).put((content_type, text))
                        else:
                            self.replies.put((content_type, text))
        except (ConnectionError, OSError, ValueError, AttributeError):
            self.connected.clear()
            log("event socket disconnected")

    def _parse_event(self, body):
        event = {}
        for line in body.splitlines():
            if ": " in line:
                key, value = line.split(": ", 1)
                event[key.strip()] = value.strip()
        return event

    def _send_raw(self, payload):
        with self._send_lock:
            self.sock.sendall(payload.encode("utf-8"))

    def command(self, text, timeout=15):
        """Send `api <text>` and return the answer to THIS command.

        The claim (a reply box queued at the head) and the send happen
        under one lock, so on the single connection replies correlate by
        order: the reader thread hands the next command/reply or
        api/response to the oldest pending sender. An `-ERR` answer or a
        reply that never arrives raises ESLCommandError.
        """
        words = text.split()
        verb = words[0] if words else text
        box = queue.Queue()
        with self._send_lock:
            with self._reply_lock:
                self._pending_replies.append(box)
            try:
                self.sock.sendall(f"api {text}\n\n".encode())
            except (OSError, AttributeError) as error:
                self._discard_reply_box(box)
                raise ConnectionError(f"event socket send failed: {error}") from error
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                self._discard_reply_box(box)
                raise ESLCommandError(f"no reply to api {verb} within {timeout}s")
            try:
                _content_type, body = box.get(timeout=remaining)
            except queue.Empty:
                continue
            if body.strip().startswith("-ERR"):
                raise ESLCommandError(body.strip())
            return body

    def _discard_reply_box(self, box):
        with self._reply_lock:
            if box in self._pending_replies:
                self._pending_replies.remove(box)

    # -- execute-completion routing
    #
    # run_forever's dispatch loop and each call's handler thread both used
    # to read this client's single events queue. A CHANNEL_EXECUTE_COMPLETE
    # could therefore be consumed by the dispatch loop (which ignores it)
    # while the handler that issued the sendmsg waited for it forever --
    # "sendmsg execute never completes", the parked-channel failure. The
    # reader thread now routes an execute completion to a registered waiter
    # first, and only queues unmatched events for the dispatch loop, so the
    # two consumers can no longer steal from each other.

    def _register_execute_waiter(self, matcher):
        waiter = ExecuteWaiter(matcher)
        with self._execute_lock:
            self._execute_waiters.append(waiter)
        return waiter

    def _clear_execute_waiter(self, waiter):
        with self._execute_lock:
            self._execute_waiters = [w for w in self._execute_waiters if w is not waiter]

    def _resolve_execute(self, event):
        if event.get("Event-Name") != "CHANNEL_EXECUTE_COMPLETE":
            return False
        with self._execute_lock:
            waiters = list(self._execute_waiters)
        for waiter in waiters:
            if waiter.matcher(event):
                waiter.event = event
                waiter.signal.set()
                return True
        return False

    def sendmsg_execute(self, uuid, app, arg, timeout=120, abort=None):
        """Run one application on a channel and block until
        CHANNEL_EXECUTE_COMPLETE confirms it finished. `abort` (a
        threading.Event, the call's hung-up flag) breaks the wait early
        so a dead call cannot pin its handler until the timeout."""

        def matches(event):
            return (
                event.get("Event-Name") == "CHANNEL_EXECUTE_COMPLETE"
                and event.get("Unique-ID") == uuid
                and event.get("Application", "").lower() == app.lower()
                and (not arg or event.get("Application-Data", "").startswith(arg.split()[0]))
            )

        waiter = self._register_execute_waiter(matches)
        try:
            self._send_raw(
                f"sendmsg {uuid}\n"
                "call-command: execute\n"
                f"execute-app-name: {app}\n"
                f"execute-app-arg: {arg}\n"
                "event-lock: true\n\n"
            )
            deadline = time.monotonic() + timeout
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"{app} never completed on {uuid}")
                if waiter.signal.wait(timeout=min(remaining, 0.25)):
                    return waiter.event
                if abort is not None and abort.is_set():
                    raise ConnectionError(f"call {uuid} hung up during {app}")
        finally:
            self._clear_execute_waiter(waiter)

    def close(self):
        """Close the makefile AND the socket, idempotently, and stop the
        reader thread. Closing only the socket used to strand the
        makefile: even the error path leaked one open file object per
        connection (ResourceWarning under -W error)."""
        # Order matters: a makefile close() blocks while the reader thread
        # holds the file's read lock, so break the socket first (the
        # reader's blocking read then fails), join the reader, and close
        # the file handle last.
        file_handle, self.file = self.file, None
        if self.sock is not None:
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                self.sock.close()
            except OSError:
                pass
        self.connected.clear()
        reader = self._reader
        if reader is not None and reader is not threading.current_thread():
            reader.join(timeout=1)
        if file_handle is not None:
            try:
                file_handle.close()
            except OSError:
                pass


# ---------------------------------------------------------------- turns
# Agent-side endpointing (2026-10-28): the blocking `record` app never
# closed on silence on real parked channels and its file never carried
# transcribable speech — live-proven on the deployed host with per-second
# RMS forensics of the session recording (caller speech clearly present
# on the caller leg inside the record window, yet the turn came back
# empty) and an internal silence probe (records were cap-paced, ~10 s +
# a wasted transcription round trip each, never silence-closed). The
# turn recorder is now the uuid_record media bug — the same mechanism
# the dialplan's record_session uses, which provably captures the caller
# leg — and endpointing is energy VAD over the growing file.

VAD_POLL_SECONDS = 0.2


def _rms(samples):
    if not samples:
        return 0
    return int(math.sqrt(sum(sample * sample for sample in samples) / len(samples)))


class GrowingWav:
    """Incremental reader for a WAV file FreeSWITCH is writing.

    The RIFF/data size fields are placeholders while the recorder holds
    the file open, so the chunk table is walked once and every byte past
    the data header is treated as payload. Only the FIRST channel (the
    caller leg on a stereo session recording; the PBX leg rides channel
    B) feeds the VAD. Non-16-bit encodings are out of scope: the reader
    yields no samples and the turn falls through to the empty path."""

    def __init__(self, path):
        self.path = path
        self.offset = 0
        self.header_len = None
        self.channels = 1
        self.bits = 16

    def _parse_header(self, blob):
        if len(blob) < 12 or blob[0:4] != b"RIFF" or blob[8:12] != b"WAVE":
            return
        position = 12
        while position + 8 <= len(blob):
            chunk_id = blob[position : position + 4]
            size = struct.unpack("<I", blob[position + 4 : position + 8])[0]
            body = position + 8
            if chunk_id == b"fmt " and size >= 16 and body + 16 <= len(blob):
                # fmt layout: +0 format (H), +2 channels (H), +4 rate (I),
                # +8 byte rate (I), +12 block align (H), +14 bits (H).
                self.channels = struct.unpack("<H", blob[body + 2 : body + 4])[0]
                self.bits = struct.unpack("<H", blob[body + 14 : body + 16])[0]
            if chunk_id == b"data":
                self.header_len = body
                return
            position = body + size + (size & 1)

    def new_caller_samples(self):
        """New 16-bit caller-leg samples since the last call."""
        try:
            with open(self.path, "rb") as handle:
                blob = handle.read()
        except OSError:
            return []
        if self.header_len is None:
            self._parse_header(blob)
            if self.header_len is None:
                return []
            self.offset = self.header_len
        if self.bits != 16:
            return []
        usable = len(blob) - ((len(blob) - self.offset) % 2)
        raw = blob[self.offset : usable]
        self.offset = usable
        if not raw:
            return []
        frames = array.array("h")
        frames.frombytes(raw)
        if self.channels > 1:
            return list(frames[0 :: self.channels])
        return list(frames)

    @property
    def started(self):
        """True once the recorder's data chunk is visible. Windows
        before this are the recorder waking up, not caller silence —
        counting them would close turns before audio can arrive."""
        return self.header_len is not None


class TurnVad:
    """Energy endpointing over one turn's growing recording.

    A poll window whose new samples clear `speech_threshold` marks
    speech; once speech has been seen, `trailing_windows` consecutive
    quiet windows (no new bytes count as quiet — energy stopped
    arriving) close the utterance. A turn that never sees speech closes
    after `initial_windows` as an empty turn."""

    def __init__(self, config):
        self.speech_threshold = config.silence_threshold
        window_ms = int(VAD_POLL_SECONDS * 1000)
        self.trailing_windows = max(1, config.silence_hits * 20 // window_ms)
        self.initial_windows = max(1, config.initial_silence_ms // window_ms)
        self.speech_seen = False
        self.quiet_windows = 0
        self.windows = 0

    def append(self, samples):
        self.windows += 1
        if samples and _rms(samples) >= self.speech_threshold:
            self.speech_seen = True
            self.quiet_windows = 0
        else:
            self.quiet_windows += 1

    def turn_complete(self):
        if self.speech_seen:
            return self.quiet_windows >= self.trailing_windows
        return self.windows >= self.initial_windows


# ---------------------------------------------------------------- calls


class CallState:
    def __init__(self, uuid, config, did=None, language=None):
        self.uuid = uuid
        self.config = config
        self.did = did
        # Explicit channel-variable override wins (ai_agent_lang), then
        # the DID mapping, then the global default.
        self.language = language or (config.languages_by_did.get(did) if did else None) or config.language
        self.turns = []
        self.transfer_requested = threading.Event()
        self.hungup = threading.Event()
        self.started = time.monotonic()


class Agent:
    def __init__(self, config, gemini):
        self.config = config
        self.gemini = gemini
        self.esl = None
        self.active = {}
        self.calls_total = 0
        self.last_error = None
        self.greeting_wav = None
        # Per-DID greetings (None key = the default/internal-extension
        # greeting); greeting_wav stays the default entry for back-compat
        # (health + the not-configured check).
        self.greeting_wavs = {}
        self.lock = threading.Lock()
        # Serializes greeting renders (boot vs SIGHUP reload): two
        # concurrent TTS sweeps would double-spend quota and could
        # interleave half-rendered greeting sets.
        self.render_lock = threading.Lock()

    # -- lifecycle

    def render_greeting(self):
        with self.render_lock:
            return self._render_greeting_locked()

    def _render_greeting_locked(self):
        if self.config.api_key_placeholder:
            log("gemini_api_key is missing or PLACEHOLDER: agent runs in fail-closed mode")
            return False
        # One TTS call per distinct greeting (the default entry plus each
        # greetingByDid override), each in its own language. A failure of
        # ANY entry fails the render: a partially-bilingual agent would
        # answer some DIDs in the wrong voice promise.
        targets = sorted(
            set(self.config.greetings_by_did) | {None},
            key=lambda did: (did is not None, did or ""),
        )
        rendered = {}
        for did in targets:
            text = self.config.greetings_by_did.get(did, self.config.greeting)
            language = (self.config.languages_by_did.get(did) if did else None) or self.config.language
            wav = None
            for attempt in (1, 2, 3):
                try:
                    wav = self.gemini.speak(text, language)
                    break
                except GeminiError as error:
                    self.last_error = f"greeting render: {error}"
                    log(f"{self.last_error} (attempt {attempt}/3)")
                    time.sleep(2 * attempt)
            if wav is None:
                return False
            rendered[did] = wav
            log(f"greeting rendered for {did or 'default'} in {language} ({len(wav)} bytes)")
        self.greeting_wavs = rendered
        self.greeting_wav = rendered.get(None)
        return True

    def reload_config(self):
        """The SIGHUP body: refresh the system prompt from its credential
        file and re-attempt the greeting render WITHOUT dropping the
        event socket or active calls. Honest limit: under plain
        LoadCredential the credential copies are start-time snapshots,
        so a NEWLY EDITED prompt text still wants `systemctl restart`;
        what always applies here is the render retry — an agent whose
        greeting died at boot (Gemini edge down) recovers its voice
        with zero call disruption, and a credential the operator DID
        refresh in place goes live."""
        prompt = self.config._credential("system_prompt")
        if prompt:
            self.config.system_prompt = prompt
        rendered = self.render_greeting()
        state = "rendered" if rendered else "render failed (previous greeting kept)"
        log(f"reload: prompt {'refreshed' if prompt else 'unchanged'}, greeting {state}")

    def health(self):
        with self.lock:
            return {
                "agent": "telephony-agent",
                "esl": getattr(self.esl, "connected", None) is not None and self.esl.connected.is_set(),
                "calls_active": len(self.active),
                "calls_total": self.calls_total,
                "key": "placeholder" if self.config.api_key_placeholder else "present",
                "greeting_rendered": self.greeting_wav is not None,
                "last_error": self.last_error,
            }

    # -- esl plumbing

    def run_forever(self):
        backoff = 5
        while True:
            self.esl = ESLClient(self.config.esl_host, self.config.esl_port, self.config.esl_password)
            try:
                self.esl.connect()
                backoff = 5
                while True:
                    self._enforce_call_cap()
                    try:
                        event = self.esl.events.get(timeout=self.config.event_idle_seconds)
                    except queue.Empty:
                        # An idle timeout on the LIVE connection is a
                        # normal tick: fall through and keep using the
                        # same socket, reader thread and subscription.
                        # (This used to escape to the reconnect loop,
                        # which leaked one orphan connection per quiet
                        # period until EMFILE.)
                        continue
                    self._dispatch(event)
            except (ConnectionError, OSError, TimeoutError, GeminiError, ESLCommandError) as error:
                self.last_error = f"event socket: {error}"
                log(f"{self.last_error}; reconnecting in {backoff}s")
                self.esl.close()
                time.sleep(backoff)
                backoff = min(backoff * 2, 60)

    def _enforce_call_cap(self):
        """Watchdog: hang up any call older than CALL_MAX_SECONDS so a
        pinned handler can never park a caller forever."""
        now = time.monotonic()
        with self.lock:
            calls = list(self.active.values())
        for call in calls:
            if now - call.started > CALL_MAX_SECONDS:
                log(f"call {call.uuid}: exceeded the {CALL_MAX_SECONDS}s call cap, hanging up")
                call.hungup.set()
                try:
                    self._hangup(call)
                except Exception as error:  # noqa: BLE001 - the watchdog must survive a dead socket
                    log(f"call {call.uuid}: watchdog hangup failed: {error}")
                with self.lock:
                    self.active.pop(call.uuid, None)

    def _terminate(self, _signum, _frame):
        """SIGTERM body: end every live call so systemd stop never leaves
        callers parked, then exit."""
        with self.lock:
            calls = list(self.active.values())
        for call in calls:
            call.hungup.set()
            try:
                self._hangup(call)
            except Exception as error:  # noqa: BLE001 - exiting anyway
                log(f"call {call.uuid}: SIGTERM hangup failed: {error}")
        log(f"SIGTERM: {len(calls)} live call(s) ended, exiting")
        raise SystemExit(0)

    def _dispatch(self, event):
        name = event.get("Event-Name", "")
        uuid = event.get("Unique-ID", "")
        if name == "CHANNEL_PARK" and event.get("variable_ai_agent") == "1":
            if uuid in self.active:
                return
            # The public context stamps ai_agent_did (+ ai_agent_lang when
            # languageByDid maps the DID) on agent-answerable DIDs before
            # the transfer; internal extension calls carry neither.
            call = CallState(
                uuid,
                self.config,
                did=event.get("variable_ai_agent_did") or None,
                language=event.get("variable_ai_agent_lang") or None,
            )
            with self.lock:
                self.active[uuid] = call
                self.calls_total += 1
            threading.Thread(target=self._handle_call, args=(call,), daemon=True).start()
        elif name in ("DTMF", "DTMF_ADVANCED"):
            # DTMF-Digit is the header switch_channel.c stamps on
            # SWITCH_EVENT_DTMF; DTMF-String stays a defensive fallback.
            digit = event.get("DTMF-Digit") or event.get("DTMF-String") or ""
            if digit.startswith("0"):
                call = self.active.get(uuid)
                if call:
                    call.transfer_requested.set()
        elif name in ("CHANNEL_HANGUP", "CHANNEL_DESTROY") and uuid in self.active:
            call = self.active.get(uuid)
            if call:
                call.hungup.set()
            log(f"caller hung up: {uuid}")

    # -- the conversation

    def _handle_call(self, call):
        config = self.config
        transcript_path = None
        try:
            os.makedirs(config.transcripts_dir, exist_ok=True)
            os.makedirs(config.turns_dir, exist_ok=True)
            transcript_path = os.path.join(config.transcripts_dir, f"{call.uuid}.jsonl")
            self._transcribe_line(
                transcript_path,
                {
                    "type": "start",
                    "ts": int(time.time()),
                    "uuid": call.uuid,
                    "models": [config.llm_model, config.tts_model],
                },
            )
            deadline = call.started + config.max_call_seconds
            if config.api_key_placeholder or not self.greeting_wavs:
                log(f"call {call.uuid}: agent not configured, playing fallback")
                self._finish_call(call, transcript_path, reason="not_configured")
                return
            self._play(call, self.greeting_wavs.get(call.did, self.greeting_wavs[None]))
            empty_turns = 0
            pending_transfer = False
            turns = 0
            while turns < config.max_turns and time.monotonic() < deadline:
                if call.transfer_requested.is_set():
                    break
                turn_path = self._record_turn(call, turns)
                turns += 1
                caller_text = ""
                if turn_path:
                    try:
                        # transcribe() carries the audio inline (base64), so
                        # the recorded file is read to bytes here — passing
                        # the path made the real GeminiClient crash on every
                        # first utterance (the FakeGemini stub masked it).
                        with open(turn_path, "rb") as handle:
                            caller_text = self.gemini.transcribe(handle.read())
                    except (GeminiError, OSError) as error:
                        self.last_error = f"transcribe: {error}"
                        log(f"call {call.uuid}: {self.last_error}")
                if turn_path and os.path.exists(turn_path):
                    try:
                        os.remove(turn_path)
                    except OSError:
                        pass
                if not caller_text.strip():
                    empty_turns += 1
                    if empty_turns >= 3:
                        self._speak_line(call, fallback_line(call.language, "silence"))
                        self._hangup(call)
                        self._transcribe_line(transcript_path, {"type": "end", "reason": "silence"})
                        return
                    continue
                empty_turns = 0
                call.turns.append(("caller", caller_text))
                self._transcribe_line(
                    transcript_path,
                    {"type": "turn", "role": "caller", "text": caller_text},
                )
                try:
                    reply_text, action = self.gemini.chat(self._prompt_for(call), call.turns)
                except GeminiError as error:
                    self.last_error = f"chat: {error}"
                    log(f"call {call.uuid}: {self.last_error}")
                    self._speak_line(
                        call,
                        fallback_line(
                            call.language,
                            "chat_error_transfer" if config.transfer_destination else "chat_error_end",
                        ),
                    )
                    self._route_transfer_or_end(call, transcript_path, forced=True)
                    return
                call.turns.append(("agent", reply_text))
                self._transcribe_line(
                    transcript_path,
                    {"type": "turn", "role": "agent", "text": reply_text},
                )
                if action == "transfer":
                    self._speak_line(call, reply_text or fallback_line(call.language, "connecting"))
                    pending_transfer = True
                    break
                if action == "end":
                    self._speak_line(call, reply_text or fallback_line(call.language, "goodbye"))
                    self._hangup(call)
                    self._transcribe_line(transcript_path, {"type": "end", "reason": "agent_end"})
                    return
                self._speak_line(call, reply_text)
            if call.transfer_requested.is_set() or pending_transfer:
                self._route_transfer_or_end(call, transcript_path)
            else:
                self._speak_line(call, fallback_line(call.language, "time_up"))
                self._hangup(call)
                self._transcribe_line(transcript_path, {"type": "end", "reason": "turn_or_time_limit"})
        except Exception as error:  # noqa: BLE001 - one bad call must not kill the agent
            self.last_error = f"call {call.uuid}: {error}"
            log(f"call {call.uuid}: handler failed ({type(error).__name__}: {error}); hanging up")
            try:
                self._hangup(call)
            except Exception as hangup_error:  # noqa: BLE001 - the cleanup best effort
                log(f"call {call.uuid}: hangup after handler failure failed: {hangup_error}")
            try:
                if transcript_path:
                    self._transcribe_line(transcript_path, {"type": "end", "reason": f"error: {error}"})
            except OSError:
                pass
        finally:
            with self.lock:
                self.active.pop(call.uuid, None)

    def _route_transfer_or_end(self, call, transcript_path, forced=False):
        if self.config.transfer_destination:
            self._transfer(call)
            self._transcribe_line(transcript_path, {"type": "end", "reason": "transferred"})
        elif not forced:
            self._speak_line(call, fallback_line(call.language, "goodbye"))
            self._hangup(call)
            self._transcribe_line(transcript_path, {"type": "end", "reason": "transfer_unavailable"})
        else:
            self._hangup(call)
            self._transcribe_line(transcript_path, {"type": "end", "reason": "error_farewell"})

    def _finish_call(self, call, transcript_path, reason):
        if self.config.transfer_destination:
            self._transfer(call)
            reason = "transferred_unconfigured"
        else:
            # Fail-closed with zero Gemini involvement: a tone, then
            # goodbye. No API key means no speech, not a broken promise.
            self._broadcast(call, None)
            self._hangup(call)
        self._transcribe_line(transcript_path, {"type": "end", "reason": reason})

    def _record_turn(self, call, index):
        """Record one caller utterance via the uuid_record media bug with
        agent-side energy VAD. The blocking `record` app was retired
        2026-10-28: on real parked channels it never closed on silence
        and never produced transcribable audio (see the turns section
        header for the forensics)."""
        path = os.path.join(self.config.turns_dir, f"{call.uuid}_{index}.wav")
        try:
            os.remove(path)
        except OSError:
            pass
        self.esl.command(f"uuid_record {call.uuid} start {path}")
        vad = TurnVad(self.config)
        reader = GrowingWav(path)
        try:
            deadline = time.monotonic() + self.config.turn_max_seconds
            while time.monotonic() < deadline:
                if call.hungup.is_set():
                    raise ConnectionError(f"call {call.uuid} hung up during record")
                samples = reader.new_caller_samples()
                if reader.started:
                    vad.append(samples)
                    if vad.turn_complete():
                        break
                time.sleep(VAD_POLL_SECONDS)
        finally:
            try:
                self.esl.command(f"uuid_record {call.uuid} stop {path}")
            except (ConnectionError, OSError, TimeoutError, ESLCommandError):
                pass
        if not vad.speech_seen:
            try:
                os.remove(path)
            except OSError:
                pass
            return None
        try:
            if os.path.getsize(path) > 1600:
                return path
        except OSError:
            pass
        # Sub-floor file (header-only / sub-second blip): no turn, and —
        # like every other discard branch above — the file goes away, or
        # below-floor recordings leak one orphan per turn into ai-turns.
        try:
            os.remove(path)
        except OSError:
            pass
        return None

    def _play(self, call, wav_bytes):
        self._broadcast(call, wav_bytes)

    def _prompt_for(self, call):
        # A DID-mapped language gets an explicit directive: the owner's
        # system prompt may not mention language at all.
        if call.did and call.did in self.config.languages_by_did:
            return (
                f"{self.config.system_prompt}\n"
                f"Always hold this conversation in {call.language}, "
                "regardless of the language the caller uses."
            )
        return self.config.system_prompt

    def _speak_line(self, call, text):
        if not text:
            return
        try:
            wav = self.gemini.speak(text, call.language)
        except GeminiError as error:
            self.last_error = f"speak: {error}"
            log(f"call {call.uuid}: {self.last_error}")
            self._broadcast(call, None)
            return
        self._broadcast(call, wav)

    def _broadcast(self, call, wav_bytes):
        """Play WAV bytes on the answer leg via playback of a temp file."""
        if wav_bytes is None:
            self.esl.sendmsg_execute(
                call.uuid,
                "playback",
                "tone_stream://%(1000,1000,440,480)",
                timeout=30,
                abort=call.hungup,
            )
            return
        path = os.path.join(self.config.turns_dir, f"{call.uuid}_reply.wav")
        with open(path, "wb") as handle:
            handle.write(wav_bytes)
        try:
            self.esl.sendmsg_execute(call.uuid, "playback", path, timeout=90, abort=call.hungup)
        finally:
            try:
                os.remove(path)
            except OSError:
                pass

    def _transfer(self, call):
        destination = self.config.transfer_destination
        log(f"call {call.uuid}: transferring to {destination}")
        self.esl.command(f"uuid_transfer {call.uuid} {destination} XML default")

    def _hangup(self, call):
        log(f"call {call.uuid}: hanging up")
        self.esl.command(f"uuid_kill {call.uuid} normal_clearing")

    def _transcribe_line(self, path, payload):
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(payload, ensure_ascii=False) + "\n")


# ---------------------------------------------------------------- health


def start_health_server(agent):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.split("?")[0] != "/health":
                self.send_response(404)
                self.end_headers()
                return
            body = json.dumps(agent.health()).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            log("health: " + (fmt % args))

    server = ThreadingHTTPServer(("127.0.0.1", agent.config.http_port), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log(f"health endpoint on 127.0.0.1:{agent.config.http_port}/health")
    return server


def main():
    config = Config()
    if not config.esl_password:
        log("FATAL: esl_pass credential missing")
        return 2
    if not config.system_prompt:
        log("FATAL: system_prompt credential missing")
        return 2
    agent = Agent(config, GeminiClient(config))
    agent.render_greeting()
    start_health_server(agent)

    # SIGHUP (systemctl reload): refresh the prompt credential + retry
    # the greeting render in a background thread — the dispatch loop and
    # active calls never notice (running the render inline would freeze
    # event dispatch for the length of the TTS retries).
    def on_sighup(_signum, _frame):
        log("SIGHUP: reloading prompt + greeting in background")
        threading.Thread(target=agent.reload_config, daemon=True).start()

    signal.signal(signal.SIGHUP, on_sighup)
    # SIGTERM (systemctl stop): end every live call, then exit — a plain
    # SIGTERM used to leave callers parked on a dying process.
    signal.signal(signal.SIGTERM, agent._terminate)

    agent.run_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
