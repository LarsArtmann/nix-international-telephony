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
     AGENT_TRANSFER_DESTINATION). A call the agent cannot finish (time
     cap, silence, an error, no human destination) is handed to the
     voicemail deposit behind AGENT_VOICEMAIL_DESTINATION when the
     module configured one, and hung up otherwise.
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

import json
import os
import queue
import signal
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# The sections that moved out of this file live as siblings next to it
# (the unit runs one directory holding all of them); their module-level
# names stay re-exported, so callers and the test suite keep one surface.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import urllib.error  # noqa: F401
import urllib.request  # noqa: F401

from voice_agent_audio import ensure_wav, wav_header  # noqa: F401
from voice_agent_config import (  # noqa: F401
    CALL_MAX_SECONDS,
    FALLBACK_LINES,
    LOG_PREFIX,
    SYSTEM_PREAMBLE,
    Config,
    env,
    env_int,
    env_json,
    fallback_line,
    log,
)
from voice_agent_esl import ESLClient, ESLCommandError, ExecuteWaiter  # noqa: F401
from voice_agent_gemini import GeminiClient, GeminiError, walk_collect  # noqa: F401
from voice_agent_turns import VAD_POLL_SECONDS, GrowingWav, TurnVad  # noqa: F401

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
                        self._to_voicemail_or_hangup(call)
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
                self._to_voicemail_or_hangup(call)
                self._transcribe_line(transcript_path, {"type": "end", "reason": "turn_or_time_limit"})
        except Exception as error:  # noqa: BLE001 - one bad call must not kill the agent
            self.last_error = f"call {call.uuid}: {error}"
            log(f"call {call.uuid}: handler failed ({type(error).__name__}: {error}); ending the call")
            try:
                self._to_voicemail_or_hangup(call)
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
            self._to_voicemail_or_hangup(call)
            self._transcribe_line(transcript_path, {"type": "end", "reason": "transfer_unavailable"})
        else:
            self._to_voicemail_or_hangup(call)
            self._transcribe_line(transcript_path, {"type": "end", "reason": "error_farewell"})

    def _finish_call(self, call, transcript_path, reason):
        if self.config.transfer_destination:
            self._transfer(call)
            reason = "transferred_unconfigured"
        else:
            # Fail-closed with zero Gemini involvement: a tone, then
            # goodbye. No API key means no speech, not a broken promise.
            self._broadcast(call, None)
            self._to_voicemail_or_hangup(call)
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

    def _to_voicemail_or_hangup(self, call):
        """How a call the agent cannot finish leaves. With the voicemail
        deposit the module generates for services.telephony.agent.
        voicemailMember the caller is handed there instead of being cut
        off (the mailbox the human ring group's no-answer uses); only a
        refused handover falls back to the hangup, so a caller is never
        left parked. A channel that is already gone is left alone. Without
        a deposit this is the hangup it always was."""
        destination = self.config.voicemail_destination
        if not destination:
            self._hangup(call)
            return
        if call.hungup.is_set():
            log(f"call {call.uuid}: caller already gone, nothing to hand to voicemail")
            return
        log(f"call {call.uuid}: handing the caller to voicemail {destination}")
        try:
            self.esl.command(f"uuid_transfer {call.uuid} {destination} XML default")
            return
        except (ESLCommandError, ConnectionError, OSError, TimeoutError) as error:
            # -ERR No Such Channel is the caller leaving inside this very
            # race; anything else (a dead socket, a refused transfer) must
            # not leave the caller parked on a dead conversation.
            log(f"call {call.uuid}: voicemail handover failed ({error}); hanging up instead")
        try:
            self._hangup(call)
        except (ESLCommandError, ConnectionError, OSError, TimeoutError) as error:
            log(f"call {call.uuid}: hangup after the failed voicemail handover failed too: {error}")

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
