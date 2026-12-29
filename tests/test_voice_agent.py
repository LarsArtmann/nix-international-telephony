# Contracts for the Gemini AI voice agent (modules/telephony/
# voice-agent.py): WAV normalization, the shape-tolerant Gemini response
# walker, the request shapes the service sends, the ESL client against a
# fake event socket, and the call loop's decisions (fail-closed without
# a real API key, transfer on [ACTION: transfer] / DTMF 0, hangup on
# [ACTION: end], silence and turn caps) against stub collaborators.
# Stdlib only, like the service itself.
#
# VoicemailHandoverSpec covers the failure paths' exit once the module
# generates a voicemail deposit for agent.voicemailMember.

import base64
import gc
import http.client
import importlib.util
import json
import os
import signal
import socket
import struct
import tempfile
import threading
import time
import unittest
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

from tests.esl_capture import AUTH

AGENT_PATH = Path(__file__).resolve().parents[1] / "modules" / "telephony" / "voice-agent.py"

spec = importlib.util.spec_from_file_location("voice_agent", AGENT_PATH)
assert spec is not None and spec.loader is not None, AGENT_PATH
voice_agent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(voice_agent)


WAV_BYTES = b"RIFF" + struct.pack("<I", 36) + b"WAVE" + b"\x00" * 8


def wav_file(content, sample_rate=8000, audio_format=1, bits=16):
    header = voice_agent.wav_header(len(content) // (bits // 8), sample_rate, bits, audio_format)
    return header + content


class FakeGemini:
    """Scripted stand-in for GeminiClient inside Agent-loop tests.

    Capture: no wire capture exists for the Gemini API (keyed cloud peer) — the response
    envelopes are transcribed from the Interactions API docs and OpenAPI spec,
    request shapes verified against ai.google.dev primary docs 2026-11-14."""

    def __init__(self, replies=None):
        self.replies = list(replies or [])
        self.calls = []

    def transcribe(self, wav_bytes):
        self.calls.append(("transcribe", wav_bytes[:4]))
        return self.replies.pop(0) if self.replies else "hello"

    def chat(self, system_prompt, turns):
        self.calls.append(("chat", system_prompt, tuple(turns)))
        text = self.replies.pop(0) if self.replies else "I can help."
        return voice_agent.GeminiClient._split_action(self, text)

    def speak(self, text, language=None):
        self.calls.append(("speak", text, language))
        return WAV_BYTES


class StubEsl:
    """Records the event-socket commands the agent issues and fakes the
    uuid_record media defect: `start` writes a WAV carrying a speech burst
    (high-amplitude samples) so the agent's energy VAD sees an
    utterance; the trailing silence is simply no further bytes. With
    record_bytes=0 only a header lands: a silent turn. With `hold_open`
    (a threading.Event) loud bytes keep arriving until the event is
    set, which holds the turn open exactly like a caller who never
    stops talking."

    Capture: tests/fixtures/esl-uuid-record-exchange.json — FreeSWITCH 1.11.1 event socket,
    dev-box loopback, 2026-12-03: the real `api uuid_record <uuid> start <path>` answer is
    `+OK Success` on a channel with media. Only the recorded WAV is synthetic."""

    def __init__(self, record_bytes=8192, hold_open=None):
        self.commands = []
        self.executions = []
        self.record_bytes = record_bytes
        self.hold_open = hold_open

    def sendmsg_execute(self, uuid, app, arg, timeout=120, abort=None):
        self.executions.append((uuid, app, arg))

    def command(self, text):
        self.commands.append(text)
        parts = text.split()
        if len(parts) >= 4 and parts[0] == "uuid_record" and parts[2] == "start":
            path = parts[3]
            if self.record_bytes:
                speech = struct.pack("<h", 8000) * (self.record_bytes // 2)
                with open(path, "wb") as handle:
                    handle.write(wav_file(speech[: self.record_bytes]))
            elif not os.path.exists(path):
                with open(path, "wb") as handle:
                    handle.write(wav_file(b""))
            if self.hold_open is not None:

                def _hold():
                    while not self.hold_open.wait(timeout=0.05):
                        try:
                            with open(path, "ab") as handle:
                                handle.write(struct.pack("<h", 7000) * 160)
                        except OSError:
                            return

                threading.Thread(target=_hold, daemon=True).start()
        return "+OK"

    def record_starts(self):
        return [command for command in self.commands if command.startswith("uuid_record") and " start " in command]


def agent_config(tmpdir, **overrides):
    env = {
        "ESL_HOST": "127.0.0.1",
        "ESL_PORT": "8021",
        "GEMINI_API_BASE": "http://gemini.test",
        "AGENT_GREETING": "Hello there",
        "AGENT_TRANSFER_DESTINATION": overrides.pop("transfer_destination", "2000"),
        "AGENT_MAX_TURNS": str(overrides.pop("max_turns", 20)),
        "AGENT_TURN_MAX_SECONDS": "10",
        "AGENT_MAX_CALL_SECONDS": "600",
        "AGENT_SILENCE_HITS": "10",
        "AGENT_INITIAL_SILENCE_MS": "200",
        "AGENT_TURNS_DIR": os.path.join(tmpdir, "ai-turns"),
        "AGENT_TRANSCRIPTS_DIR": os.path.join(tmpdir, "transcripts"),
        "HTTP_PORT": "18070",
        "CREDENTIALS_DIR": str(tmpdir),
    }
    env.update(overrides)
    return env


def write_credential(tmpdir, name, content):
    with open(os.path.join(tmpdir, name), "w", encoding="utf-8") as handle:
        handle.write(content)


class CredentialsDirResolutionTest(unittest.TestCase):
    """systemd exports $CREDENTIALS_DIRECTORY (since v244) — it has never
    exported $CREDENTIALS_DIR. Reading the phantom name alone made every
    credential resolve as absent and the agent FATAL "esl_pass credential
    missing" (exit 2) on every start — the 2026-10-01 evening outage.
    Pin the resolution order: primary variable, legacy override, stable
    unit path."""

    def test_primary_systemd_variable_resolves(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            write_credential(tmpdir, "esl_pass", "sekret\n")
            write_credential(tmpdir, "system_prompt", "brain\n")
            env = agent_config(tmpdir)
            env["CREDENTIALS_DIR"] = ""
            env["CREDENTIALS_DIRECTORY"] = str(tmpdir)
            with mock.patch.dict(os.environ, env):
                config = voice_agent.Config()
        self.assertEqual(config.esl_password, "sekret")
        self.assertEqual(config.system_prompt, "brain")

    def test_primary_variable_wins_over_legacy(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            write_credential(tmpdir, "esl_pass", "sekret\n")
            env = agent_config(tmpdir)
            env["CREDENTIALS_DIRECTORY"] = "/nonexistent-credentials"
            with mock.patch.dict(os.environ, env):
                config = voice_agent.Config()
        self.assertEqual(config.esl_password, "")

    def test_stable_unit_path_fallback(self):
        env = agent_config("/nonexistent-agent-config-tmpdir")
        env["CREDENTIALS_DIR"] = ""
        env["CREDENTIALS_DIRECTORY"] = ""
        with mock.patch.dict(os.environ, env):
            config = voice_agent.Config()
        self.assertEqual(config.creds_dir, "/run/credentials/telephony-agent.service")


def run_call(agent, call):
    thread = threading.Thread(target=agent._handle_call, args=(call,), daemon=True)
    thread.start()
    thread.join(timeout=10)
    return thread


def trace_socket(agent):
    """Record the agent's event-socket traffic in issue order, playback
    executes and api commands alike, so a test can pin which came last."""
    timeline = []
    execute, command = agent.esl.sendmsg_execute, agent.esl.command

    def traced_execute(uuid, app, arg, **kwargs):
        timeline.append(("execute", app))
        return execute(uuid, app, arg, **kwargs)

    def traced_command(text):
        timeline.append(("command", text))
        return command(text)

    agent.esl.sendmsg_execute = traced_execute
    agent.esl.command = traced_command
    return timeline


def channel_commands(agent, uuid):
    """The api commands addressing one channel, in issue order."""
    return [command for command in agent.esl.commands if f" {uuid} " in command]


class WavTest(unittest.TestCase):
    def test_riff_passthrough(self):
        self.assertEqual(voice_agent.ensure_wav(WAV_BYTES, "audio/wav"), WAV_BYTES)

    def test_l16_gets_a_header(self):
        payload = b"\x01\x02" * 50
        wav = voice_agent.ensure_wav(payload, "audio/l16;rate=16000")
        self.assertEqual(wav[:4], b"RIFF")
        self.assertEqual(struct.unpack("<H", wav[24:26])[0], 16000)
        self.assertEqual(wav[44:], payload)

    def test_mulaw_gets_an_eight_k_format7_header(self):
        payload = b"\xd5" * 30
        wav = voice_agent.ensure_wav(payload, "audio/mulaw")
        self.assertEqual(struct.unpack("<H", wav[20:22])[0], 7)
        self.assertEqual(struct.unpack("<I", wav[24:28])[0], 8000)
        self.assertEqual(wav[44:], payload)

    def test_header_sizes(self):
        header = voice_agent.wav_header(100, 8000)
        self.assertEqual(len(header), 44)
        self.assertEqual(struct.unpack("<I", header[40:44])[0], 200)
        self.assertEqual(struct.unpack("<I", header[28:32])[0], 16000)


class GrowingWavTest(unittest.TestCase):
    """The incremental recorder reader: header walk, stereo caller-leg
    split, growing-file semantics. This machinery replaces the record
    app whose real-Channel behavior no stub ever caught (2026-10-28)."""

    def _write(self, path, samples, channels=1):
        with open(path, "wb") as handle:
            handle.write(wav_file(struct.pack(f"<{len(samples)}h", *samples)))
        if channels == 2:
            # rewrite as stereo: caller on channel A, zeroed PBX leg on B
            interleaved = []
            for sample in samples:
                interleaved.extend((sample, 0))
            header = voice_agent.wav_header(len(samples), 8000, bits_per_sample=16, channels=2)
            with open(path, "wb") as handle:
                handle.write(header + struct.pack(f"<{len(interleaved)}h", *interleaved))

    def test_mono_samples_arrive_once(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "turn.wav")
            self._write(path, [100, -100, 200])
            reader = voice_agent.GrowingWav(path)
            self.assertEqual(reader.new_caller_samples(), [100, -100, 200])
            self.assertEqual(reader.new_caller_samples(), [], "bytes arrive once")

    def test_stereo_reads_only_the_caller_leg(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "turn.wav")
            self._write(path, [500, 600], channels=2)
            reader = voice_agent.GrowingWav(path)
            self.assertEqual(reader.new_caller_samples(), [500, 600])

    def test_partial_header_yields_nothing_then_samples(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "turn.wav")
            with open(path, "wb") as handle:
                handle.write(b"RIFF")  # not even a header yet
            reader = voice_agent.GrowingWav(path)
            self.assertEqual(reader.new_caller_samples(), [])
            self._write(path, [7, 8])
            self.assertEqual(reader.new_caller_samples(), [7, 8])

    def test_missing_file_is_silent(self):
        reader = voice_agent.GrowingWav("/nonexistent/turn.wav")
        self.assertEqual(reader.new_caller_samples(), [])


class TurnVadTest(unittest.TestCase):
    def _config(self):
        env = {
            "AGENT_SILENCE_THRESHOLD": "300",
            "AGENT_SILENCE_HITS": "30",
            "AGENT_INITIAL_SILENCE_MS": "600",
        }
        with mock.patch.dict(os.environ, env):
            return voice_agent.Config()

    def test_speech_then_silence_closes_the_utterance(self):
        vad = voice_agent.TurnVad(self._config())
        loud = [8000] * 800
        quiet = [3] * 800
        vad.append(loud)
        self.assertTrue(vad.speech_seen)
        self.assertFalse(vad.turn_complete())
        vad.append(quiet)
        vad.append([])
        self.assertFalse(vad.turn_complete(), "two quiet windows are not enough")
        vad.append([])
        self.assertTrue(vad.turn_complete(), "three quiet windows (600 ms) close the utterance")

    def test_never_speech_closes_as_empty_turn(self):
        vad = voice_agent.TurnVad(self._config())
        for _ in range(2):
            vad.append([])
            self.assertFalse(vad.turn_complete())
        vad.append([])
        self.assertTrue(vad.turn_complete(), "initial-silence cap (600 ms) closes an empty turn")
        self.assertFalse(vad.speech_seen)

    def test_loud_below_threshold_is_not_speech(self):
        vad = voice_agent.TurnVad(self._config())
        vad.append([100] * 800)
        self.assertFalse(vad.speech_seen, "RMS 100 stays under the 300 gate")


class WalkerTest(unittest.TestCase):
    def test_interactions_text_shape(self):
        reply = {
            "output": [
                {"content": [{"type": "text", "text": "Answer one"}]},
                {"content": [{"type": "text", "text": "Answer two"}]},
            ]
        }
        self.assertEqual(voice_agent.walk_collect(reply, "text")[0][0], "Answer one")

    def test_interactions_steps_envelope_shape(self):
        # The documented CreateInteraction response: model output lives in
        # steps[].content[] with type-tagged content blocks.
        reply = {
            "steps": [
                {
                    "type": "model_output",
                    "content": [{"type": "text", "text": "Answer one"}],
                },
                {
                    "type": "model_output",
                    "content": [
                        {
                            "type": "audio",
                            "data": "QUJD",
                            "mime_type": "audio/wav",
                            "sample_rate": 8000,
                        }
                    ],
                },
            ]
        }
        self.assertEqual(voice_agent.walk_collect(reply, "text")[0][0], "Answer one")
        self.assertEqual(voice_agent.walk_collect(reply, "audio")[0], ("QUJD", "audio/wav"))

    def test_generatecontent_inline_audio_shape(self):
        reply = {"candidates": [{"content": {"parts": [{"inlineData": {"mimeType": "audio/wav", "data": "QUJD"}}]}}]}
        found = voice_agent.walk_collect(reply, "audio")
        self.assertEqual(found[0], ("QUJD", "audio/wav"))

    def test_audio_type_shape(self):
        reply = {"output": [{"content": [{"type": "audio", "data": "QUJD", "mime_type": "audio/wav"}]}]}
        self.assertEqual(voice_agent.walk_collect(reply, "audio")[0], ("QUJD", "audio/wav"))

    def test_no_match_is_empty(self):
        self.assertEqual(voice_agent.walk_collect({"output": []}, "text"), [])


class ActionSplitTest(unittest.TestCase):
    def test_transfer_directive_is_stripped_and_detected(self):
        text, action = voice_agent.GeminiClient._split_action(self, "Let me get someone for you. [ACTION: transfer]")
        self.assertEqual(action, "transfer")
        self.assertEqual(text, "Let me get someone for you.")

    def test_end_directive(self):
        text, action = voice_agent.GeminiClient._split_action(self, "Goodbye. [action: end]")
        self.assertEqual(action, "end")
        self.assertEqual(text, "Goodbye.")

    def test_plain_reply_has_no_action(self):
        text, action = voice_agent.GeminiClient._split_action(self, "Sure, one moment.")
        self.assertIsNone(action)
        self.assertEqual(text, "Sure, one moment.")


class GeminiHttpTest(unittest.TestCase):
    """Request shapes against a real loopback HTTP server."""

    def setUp(self):
        self.requests = []
        self.raw_reply = None
        server = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                server.requests.append(
                    {
                        "path": self.path,
                        "key": self.headers.get("x-goog-api-key"),
                        "body": json.loads(self.rfile.read(length)),
                    }
                )
                raw = server.raw_reply if server.raw_reply is not None else json.dumps(server.next_reply).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def log_message(self, fmt, *args):
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def tearDown(self):
        self.httpd.shutdown()

    def client(self):
        with mock.patch.dict(
            os.environ,
            {
                "GEMINI_API_BASE": f"http://127.0.0.1:{self.port}",
                "GEMINI_LLM_MODEL": "gemini-3.8-flash",
                "GEMINI_TTS_MODEL": "gemini-3.8-flash-lite-tts",
                "GEMINI_VOICE": "Kore",
                "GEMINI_LANGUAGE": "en-US",
                "CREDENTIALS_DIR": "",
            },
        ):
            config = voice_agent.Config()
        config.api_key = "test-key"
        return voice_agent.GeminiClient(config)

    def test_transcribe_sends_audio_content_and_reads_text(self):
        self.next_reply = {"output": [{"content": [{"type": "text", "text": "  hello there "}]}]}
        transcript = self.client().transcribe(WAV_BYTES)
        self.assertEqual(transcript, "hello there")
        sent = self.requests[0]
        self.assertEqual(sent["path"], "/interactions")
        self.assertEqual(sent["key"], "test-key")
        self.assertEqual(sent["body"]["model"], "gemini-3.8-flash")
        step = sent["body"]["input"][0]
        self.assertEqual(step["type"], "user_input")
        content = step["content"]
        self.assertEqual(content[1]["type"], "audio")
        self.assertEqual(content[1]["mime_type"], "audio/wav")
        # The live API answers 400 to both fields on a WAV input part (A/B
        # 2026-12-03): `Rate and channels are only supported for TYPE_L16
        # audio.`
        self.assertNotIn("sample_rate", content[1])
        self.assertNotIn("channels", content[1])
        self.assertEqual(
            base64.b64decode(content[1]["data"]),
            WAV_BYTES,
        )
        self.assertNotIn("response_modalities", sent["body"])
        self.assertIs(sent["body"]["store"], False)

    def test_chat_builds_alternating_steps_and_parses_action(self):
        self.next_reply = {"output": [{"content": [{"type": "text", "text": "Connecting you. [ACTION: transfer]"}]}]}
        text, action = self.client().chat(
            "be helpful",
            [("caller", "hi"), ("agent", "hello"), ("caller", "get me a human")],
        )
        self.assertEqual(action, "transfer")
        self.assertEqual(text, "Connecting you.")
        body = self.requests[0]["body"]
        steps = body["input"]
        self.assertIn("be helpful", body["system_instruction"])
        self.assertIn(voice_agent.SYSTEM_PREAMBLE, body["system_instruction"])
        self.assertEqual(
            [s["type"] for s in steps],
            ["user_input", "model_output", "user_input"],
        )
        self.assertIs(body["store"], False)

    def test_speak_requests_wav_and_returns_wav(self):
        self.next_reply = {
            "output": [
                {
                    "content": [
                        {
                            "type": "audio",
                            "data": base64.b64encode(WAV_BYTES).decode(),
                            "mime_type": "audio/wav",
                        }
                    ]
                }
            ]
        }
        wav = self.client().speak("hello")
        self.assertEqual(wav, WAV_BYTES)
        body = self.requests[0]["body"]
        self.assertEqual(body["model"], "gemini-3.8-flash-lite-tts")
        self.assertEqual(body["input"][0]["type"], "user_input")
        self.assertEqual(body["response_format"]["type"], "audio")
        self.assertEqual(body["response_format"]["mime_type"], "audio/wav")
        # The live API answers 400 `Request contains an invalid argument.`
        # to a sample_rate here (A/B 2026-12-03); the WAV comes back at
        # 24 kHz and FreeSWITCH resamples on playback.
        self.assertNotIn("sample_rate", body["response_format"])
        self.assertEqual(
            body["generation_config"]["speech_config"],
            [{"voice": "Kore", "language": "en-US"}],
        )
        self.assertIs(body["store"], False)

    def test_http_error_raises_gemini_error(self):
        self.next_reply = {}
        with mock.patch.object(voice_agent.urllib.request, "urlopen") as fake:
            fake.side_effect = voice_agent.urllib.error.HTTPError("url", 503, "boom", {}, None)
            with self.assertRaises(voice_agent.GeminiError):
                self.client().speak("hi")

    def test_non_json_body_raises_gemini_error(self):
        # A provider hiccup answering HTML/garbage must surface as a
        # GeminiError (which the call loop and the greeting render
        # recover from), never a bare ValueError (a boot crash loop).
        self.raw_reply = b"not json"
        with self.assertRaises(voice_agent.GeminiError):
            self.client().speak("hi")

    def test_http_exception_raises_gemini_error(self):
        # A garbled status line / truncated body raises
        # http.client.HTTPException inside urlopen; it must land in the
        # GeminiError tuple like every other transport failure.
        with mock.patch.object(voice_agent.urllib.request, "urlopen") as fake:
            fake.side_effect = http.client.HTTPException("bad status line")
            with self.assertRaises(voice_agent.GeminiError):
                self.client().speak("hi")

    def test_empty_response_raises(self):
        self.next_reply = {"output": []}
        with self.assertRaises(voice_agent.GeminiError):
            self.client().speak("hi")


class GoldenRequestBodyTest(GeminiHttpTest):
    """F72: the COMPLETE wire bodies as goldens. The field-by-field
    suites above catch wrong values; these catch shape drift — a renamed
    key, a dropped `store: false`, a changed response_format — that
    leaves every individual assertion green. When one of these fails,
    regenerate the golden DELIBERATELY (the API contract changed), never
    by reflex. One contract is settled by wire, not by docs: the live API
    answers 400 to `sample_rate` in an audio/wav response_format and to
    `sample_rate`/`channels` on an audio/wav input part (A/B 2026-12-03),
    so the goldens carry neither and both Gemini stubs refuse them."""

    def test_transcribe_body_is_golden(self):
        self.next_reply = {"output": [{"content": [{"type": "text", "text": "hello"}]}]}
        self.client().transcribe(WAV_BYTES)
        self.assertEqual(
            self.requests[0]["body"],
            {
                "model": "gemini-3.8-flash",
                "input": [
                    {
                        "type": "user_input",
                        "content": [
                            {
                                "type": "text",
                                "text": "Transcribe this phone-audio utterance "
                                "verbatim. Reply with the transcript text only.",
                            },
                            {
                                "type": "audio",
                                "mime_type": "audio/wav",
                                "data": base64.b64encode(WAV_BYTES).decode(),
                            },
                        ],
                    }
                ],
                "store": False,
            },
        )
        audio_part = self.requests[0]["body"]["input"][0]["content"][1]
        self.assertNotIn("sample_rate", audio_part)
        self.assertNotIn("channels", audio_part)

    def test_chat_body_is_golden(self):
        self.next_reply = {"output": [{"content": [{"type": "text", "text": "Hi."}]}]}
        self.client().chat("be helpful", [("caller", "hello")])
        self.assertEqual(
            self.requests[0]["body"],
            {
                "model": "gemini-3.8-flash",
                "input": [
                    {
                        "type": "user_input",
                        "content": [{"type": "text", "text": "hello"}],
                    }
                ],
                "system_instruction": f"{voice_agent.SYSTEM_PREAMBLE}\n\nbe helpful",
                "store": False,
            },
        )

    def test_speak_body_is_golden(self):
        self.next_reply = {
            "output": [
                {
                    "content": [
                        {
                            "type": "audio",
                            "data": base64.b64encode(WAV_BYTES).decode(),
                            "mime_type": "audio/wav",
                        }
                    ]
                }
            ]
        }
        self.client().speak("hello")
        self.assertEqual(
            self.requests[0]["body"],
            {
                "model": "gemini-3.8-flash-lite-tts",
                "input": [
                    {
                        "type": "user_input",
                        "content": [{"type": "text", "text": "hello"}],
                    }
                ],
                "response_format": {
                    "type": "audio",
                    "mime_type": "audio/wav",
                },
                "generation_config": {"speech_config": [{"voice": "Kore", "language": "en-US"}]},
                "store": False,
            },
        )
        body = self.requests[0]["body"]
        self.assertEqual(body["response_format"], {"type": "audio", "mime_type": "audio/wav"})
        self.assertNotIn("sample_rate", body["response_format"])

    def test_speak_body_is_golden_in_the_mapped_language(self):
        self.next_reply = {
            "output": [
                {
                    "content": [
                        {
                            "type": "audio",
                            "data": base64.b64encode(WAV_BYTES).decode(),
                            "mime_type": "audio/wav",
                        }
                    ]
                }
            ]
        }
        self.client().speak("guten tag", "de-DE")
        self.assertEqual(
            self.requests[0]["body"]["generation_config"],
            {"speech_config": [{"voice": "Kore", "language": "de-DE"}]},
        )


class ConfigTest(unittest.TestCase):
    def test_placeholder_key_detection(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            write_credential(tmpdir, "gemini_key", "PLACEHOLDER-OWNER-MUST-REPLACE")
            write_credential(tmpdir, "esl_pass", "pw")
            write_credential(tmpdir, "system_prompt", "be nice")
            with mock.patch.dict(os.environ, agent_config(tmpdir)):
                config = voice_agent.Config()
        self.assertTrue(config.api_key_placeholder)
        self.assertEqual(config.esl_password, "pw")
        self.assertEqual(config.system_prompt, "be nice")

    def test_real_key_and_env_password_fallback(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            write_credential(tmpdir, "gemini_key", "real-key")
            write_credential(tmpdir, "system_prompt", "be nice")
            env = agent_config(tmpdir)
            env.pop("CREDENTIALS_DIR", None)
            os.environ["CREDENTIALS_DIR"] = tmpdir
            env["ESL_PASSWORD"] = "inline-demo-pass"
            with mock.patch.dict(os.environ, env):
                config = voice_agent.Config()
            self.assertFalse(config.api_key_placeholder)
            self.assertEqual(config.esl_password, "inline-demo-pass")


class FakeEslServer(threading.Thread):
    """Minimal event-socket stand-in: auth, subscribe, api replies and
    CHANNEL_EXECUTE_COMPLETE emission for sendmsg executes.

    Capture: tests/fixtures/esl-auth-exchange.json — FreeSWITCH 1.11.1
    event socket on a dev-box loopback, 2026-12-03 (raw TCP client,
    verbatim bytes). Greeting, the auth answer and the api/response frame
    shape replay that capture; the per-command bodies are scripted.
    """

    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(1)
        self.stop = threading.Event()
        # Scripted api failures: command text -> the exact reply body the
        # peer sends (e.g. "-ERR no such channel").
        self.api_error_replies = {}

    def run(self):
        conn, _ = self.sock.accept()
        conn.sendall(AUTH.greeting.encode())
        command = self._read_command(conn)
        if command is None:
            return
        conn.sendall(AUTH.command_reply(AUTH.reply_text_for(command)))
        while not self.stop.is_set():
            command = self._read_command(conn)
            if command is None:
                break
            if command.startswith(("auth ", "events ")):
                conn.sendall(AUTH.command_reply(AUTH.reply_text_for(command)))
            elif command.startswith("api "):
                text = command[4:].strip()
                body = self.api_error_replies.get(text) or ("+OK " + text)
                conn.sendall(AUTH.api_response(body))
            elif command.startswith("sendmsg "):
                uuid = command.split()[1]
                body = (
                    f"Event-Name: CHANNEL_EXECUTE_COMPLETE\nUnique-ID: {uuid}\n"
                    "Application: playback\nApplication-Data: /tmp/x.wav\n"
                )
                conn.sendall(
                    AUTH.command_reply("+OK")
                    + f"Content-Type: text/event-plain\nContent-Length: {len(body)}\n\n".encode()
                    + body.encode()
                )

    def _read_command(self, conn):
        data = b""
        while not data.endswith(b"\n\n"):
            chunk = conn.recv(4096)
            if not chunk:
                return None
            data += chunk
        return data.decode().strip()

    def close(self):
        self.stop.set()
        try:
            socket.create_connection(("127.0.0.1", self.port), timeout=1).close()
        except OSError:
            pass
        self.sock.close()


class EslClientTest(unittest.TestCase):
    def test_auth_subscribe_command_and_execute(self):
        server = FakeEslServer()
        server.start()
        client = voice_agent.ESLClient("127.0.0.1", server.port, "secret")
        client.connect()
        self.assertTrue(client.connected.is_set())
        self.assertEqual(client.command("status"), "+OK status")
        done = client.sendmsg_execute("uuid-1", "playback", "/tmp/x.wav", timeout=5)
        self.assertEqual(done["Unique-ID"], "uuid-1")
        client.close()
        server.close()

        server.join(timeout=2)

    def test_close_releases_socket_and_file_and_stops_the_reader(self):
        # Defect: close() only closed the raw socket, stranding the
        # makefile — even the error path leaked one open file object per
        # connection. After connect + close: fileno -1, reader thread
        # gone, and no ResourceWarning (the whole suite runs under
        # -W error::ResourceWarning, so a leaked file fails this test).
        server = FakeEslServer()
        server.start()
        client = voice_agent.ESLClient("127.0.0.1", server.port, "secret")
        client.connect()
        self.assertGreaterEqual(client.sock.fileno(), 0)
        reader = client._reader
        client.close()
        client.close()  # idempotent
        gc.collect()
        self.assertEqual(client.sock.fileno(), -1, "the socket must be fully closed")
        self.assertFalse(client.connected.is_set())
        self.assertFalse(reader.is_alive(), "the reader thread must stop on close")
        server.close()
        server.join(timeout=2)

    def test_command_returns_its_own_answer_and_raises_on_err(self):
        # Defect: command() consumed whatever reply came next, so a
        # command's answer was the PREVIOUS sendmsg acknowledgement and
        # -ERR failures stayed invisible. The peer answers `api status`
        # with +OK and `api bogus-command` with -ERR; command() must
        # return the former's body and raise ESLCommandError carrying
        # the latter's text.
        server = FakeEslServer()
        server.api_error_replies = {"bogus-command": "-ERR no such channel"}
        server.start()
        client = voice_agent.ESLClient("127.0.0.1", server.port, "secret")
        client.connect()
        try:
            self.assertEqual(client.command("status"), "+OK status")
            with self.assertRaises(voice_agent.ESLCommandError) as raised:
                client.command("bogus-command")
            self.assertIn("no such channel", str(raised.exception))
        finally:
            client.close()
            server.close()
            server.join(timeout=2)

    def test_connect_times_out_on_a_silent_peer(self):
        # Defect: the greeting and auth reads blocked forever without a
        # timeout. A peer that accepts and never speaks must produce an
        # ESLCommandError within the connect timeout.
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)

        def _accept_and_stall():
            try:
                conn, _ = listener.accept()
                time.sleep(5)
                conn.close()
            except OSError:
                return

        staller = threading.Thread(target=_accept_and_stall, daemon=True)
        staller.start()
        client = voice_agent.ESLClient("127.0.0.1", listener.getsockname()[1], "secret")
        started = time.monotonic()
        with self.assertRaises(voice_agent.ESLCommandError):
            client.connect(timeout=0.5)
        self.assertLess(time.monotonic() - started, 5, "the handshake must fail within the timeout")
        client.close()
        listener.close()


class ReacceptingEslPeer(threading.Thread):
    """A real event-socket peer that COUNTS every accepted connection
    while serving auth/events/api frames, so a reconnect loop cannot
    hide behind a fresh socket.

    Capture: tests/fixtures/esl-auth-exchange.json — FreeSWITCH 1.11.1
    event socket on a dev-box loopback, 2026-12-03 (raw TCP client,
    verbatim bytes); greeting and both replies replay it.
    """

    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(5)
        self.accept_count = 0
        self.ready = threading.Event()
        self.api_commands = []
        self._stop = threading.Event()

    def run(self):
        while not self._stop.is_set():
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            self.accept_count += 1
            self._serve(conn)

    def _serve(self, conn):
        try:
            conn.sendall(AUTH.greeting.encode())
            while not self._stop.is_set():
                command = self._read_command(conn)
                if command is None:
                    return
                if command.startswith(("auth ", "events ")):
                    conn.sendall(AUTH.command_reply(AUTH.reply_text_for(command)))
                    self.ready.set()
                elif command.startswith("api "):
                    text = command[4:].strip()
                    self.api_commands.append(text)
                    body = ("+OK " + text).encode()
                    conn.sendall(AUTH.api_response(body))
        except OSError:
            return

    def _read_command(self, conn):
        data = b""
        while not data.endswith(b"\n\n"):
            chunk = conn.recv(4096)
            if not chunk:
                return None
            data += chunk
        return data.decode("utf-8", "replace").strip()

    def await_api(self, predicate, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            match = next((c for c in self.api_commands if predicate(c)), None)
            if match is not None:
                return match
            time.sleep(0.02)
        return None

    def close(self):
        self._stop.set()
        try:
            socket.create_connection(("127.0.0.1", self.port), timeout=1).close()
        except OSError:
            pass
        self.sock.close()


class AgentLifecycleSpec(unittest.TestCase):
    """The dispatch loop's connection and call lifecycle: idle periods
    reuse the SAME event socket (no connection leak), a crashed call
    handler hangs up only its own channel, the per-call cap watchdog
    reclaims stuck calls, and SIGTERM ends every live call."""

    def _boot_agent(self, tmpdir, peer, env_extra=None):
        write_credential(tmpdir, "gemini_key", "real-key")
        write_credential(tmpdir, "esl_pass", "pw")
        write_credential(tmpdir, "system_prompt", "be helpful")
        env = agent_config(tmpdir, ESL_PORT=str(peer.port), **(env_extra or {}))
        with mock.patch.dict(os.environ, env):
            config = voice_agent.Config()
        agent = voice_agent.Agent(config, FakeGemini())
        threading.Thread(target=agent.run_forever, daemon=True).start()
        return agent

    def test_idle_periods_reuse_one_connection(self):
        # Defect: every quiet interval escaped to the reconnect loop and
        # opened a NEW event socket, abandoning the old one (its reader
        # thread, socket and subscription) until EMFILE. Several idle
        # periods against a counting peer must accept exactly ONE
        # connection and leave the SAME reader thread alive.
        with tempfile.TemporaryDirectory() as tmpdir:
            peer = ReacceptingEslPeer()
            peer.start()
            try:
                agent = self._boot_agent(tmpdir, peer, {"AGENT_EVENT_IDLE_SECONDS": "1"})
                self.assertTrue(peer.ready.wait(timeout=5), "agent never subscribed")
                self.assertTrue(agent.esl.connected.wait(timeout=5), "agent never finished its handshake")
                reader = agent.esl._reader
                self.assertIsNotNone(reader)
                time.sleep(2.5)  # more than two full idle periods
                self.assertEqual(
                    peer.accept_count,
                    1,
                    "an idle timeout must tick the SAME connection, not open a new one",
                )
                self.assertIs(agent.esl._reader, reader, "idle periods must not replace the reader thread")
                self.assertTrue(reader.is_alive())
                self.assertTrue(agent.esl.connected.is_set())
            finally:
                peer.close()

    def test_crashed_call_handler_hangs_up_only_that_call(self):
        # Defect: a handler exception left the caller parked in silence
        # forever. The crash must produce exactly one uuid_kill for that
        # channel and the agent must keep serving the next call.
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = AgentLoopTest.make_agent(unittest.TestCase(), tmpdir)

            class ExplodingSpeaker(FakeGemini):
                def speak(self, text, language=None):
                    raise RuntimeError("tts engine exploded")

            agent.gemini = ExplodingSpeaker(["hello"])
            run_call(agent, voice_agent.CallState("uuid-crash", agent.config))
            kills = [c for c in agent.esl.commands if c.startswith("uuid_kill uuid-crash")]
            self.assertEqual(
                kills, ["uuid_kill uuid-crash normal_clearing"], "the crashed call must be hung up exactly once"
            )
            self.assertEqual(agent.active, {})

            # The agent keeps serving: a healthy call after the crash.
            agent.gemini = FakeGemini(["hello", "Goodbye now. [ACTION: end]"])
            run_call(agent, voice_agent.CallState("uuid-after", agent.config))
            self.assertIn("uuid_kill uuid-after normal_clearing", agent.esl.commands)
            self.assertEqual(
                [c for c in agent.esl.commands if c.startswith("uuid_kill uuid-crash")],
                ["uuid_kill uuid-crash normal_clearing"],
                "the recovery call must not touch the crashed channel",
            )

    def test_call_max_seconds_watchdog_hangs_up_a_stuck_call(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            peer = ReacceptingEslPeer()
            peer.start()
            try:
                agent = self._boot_agent(tmpdir, peer, {"AGENT_EVENT_IDLE_SECONDS": "1"})
                self.assertTrue(peer.ready.wait(timeout=5), "agent never subscribed")
                stuck = voice_agent.CallState("uuid-stuck", agent.config)
                stuck.started = time.monotonic() - 60
                with agent.lock:
                    agent.active["uuid-stuck"] = stuck
                with mock.patch.object(voice_agent, "CALL_MAX_SECONDS", 0.5):
                    self.assertIsNotNone(
                        peer.await_api(lambda c: c.startswith("uuid_kill uuid-stuck"), timeout=10),
                        "the per-call watchdog never hung up the over-cap call",
                    )
                self.assertNotIn("uuid-stuck", agent.active)
                self.assertTrue(stuck.hungup.is_set())
            finally:
                peer.close()

    def test_sigterm_ends_every_live_call_and_exits(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = AgentLoopTest.make_agent(unittest.TestCase(), tmpdir)
            calls = [voice_agent.CallState(f"uuid-term-{n}", agent.config) for n in (1, 2)]
            with agent.lock:
                for call in calls:
                    agent.active[call.uuid] = call
            with self.assertRaises(SystemExit):
                agent._terminate(signal.SIGTERM, None)
            for call in calls:
                self.assertIn(f"uuid_kill {call.uuid} normal_clearing", agent.esl.commands)
                self.assertTrue(call.hungup.is_set())


class AgentLoopTest(unittest.TestCase):
    def make_agent(self, tmpdir, env_overrides=None, gemini=None):
        env = agent_config(tmpdir, **(env_overrides or {}))
        write_credential(tmpdir, "gemini_key", "real-key")
        write_credential(tmpdir, "esl_pass", "pw")
        write_credential(tmpdir, "system_prompt", "be helpful")
        with mock.patch.dict(os.environ, env):
            config = voice_agent.Config()
        agent = voice_agent.Agent(config, gemini or FakeGemini())
        agent.esl = StubEsl()
        agent.greeting_wav = WAV_BYTES
        agent.greeting_wavs = {None: WAV_BYTES}
        return agent

    def read_transcript(self, tmpdir, uuid):
        path = os.path.join(tmpdir, "transcripts", f"{uuid}.jsonl")
        with open(path, encoding="utf-8") as handle:
            return [json.loads(line) for line in handle]

    def test_full_conversation_records_transcribes_answers_and_stores(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            gemini = FakeGemini(
                [
                    "what city are you in?",
                    "We ship there. Anything else?",
                    "the airport, please",
                    "Sending you to the front desk. [ACTION: transfer]",
                ]
            )
            agent = self.make_agent(tmpdir, gemini=gemini)
            run_call(agent, voice_agent.CallState("uuid-full", agent.config))
            self.assertEqual(len(agent.esl.record_starts()), 2)
            self.assertEqual(
                len([1 for c in agent.esl.commands if c.startswith("uuid_record") and " stop " in c]),
                2,
                "every started turn recording must be stopped",
            )
            self.assertEqual(
                len([1 for _, app, _ in agent.esl.executions if app == "playback"]), 3
            )  # greeting + two replies
            transfer_commands = [c for c in agent.esl.commands if c.startswith("uuid_transfer")]
            self.assertEqual(transfer_commands, ["uuid_transfer uuid-full 2000 XML default"])
            self.assertEqual(agent.active, {})
            transcript = self.read_transcript(tmpdir, "uuid-full")
            self.assertEqual(transcript[0]["type"], "start")
            roles = [entry.get("role") for entry in transcript if entry["type"] == "turn"]
            self.assertEqual(roles, ["caller", "agent", "caller", "agent"])
            self.assertEqual(transcript[-1]["reason"], "transferred")
            turn_files = os.listdir(os.path.join(tmpdir, "ai-turns"))
            self.assertEqual(turn_files, [], "per-turn WAVs must be deleted after transcription")

    def test_agent_end_directive_hangs_up(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            gemini = FakeGemini(["hello", "Goodbye now. [ACTION: end]"])
            agent = self.make_agent(tmpdir, gemini=gemini)
            run_call(agent, voice_agent.CallState("uuid-end", agent.config))
            self.assertIn("uuid_kill uuid-end normal_clearing", agent.esl.commands)
            transcript = self.read_transcript(tmpdir, "uuid-end")
            self.assertEqual(transcript[-1]["reason"], "agent_end")

    def test_transcript_jsonl_schema_is_pinned(self):
        # The transcript file is a lens ingest SOURCE: pbx-lens maps the
        # start/turn/end events into call history, so a silent field-shape
        # change here is a downstream break, not a format detail. Pin the
        # full per-event field set (the event TYPES were already asserted
        # above; the field SHAPES were not).
        with tempfile.TemporaryDirectory() as tmpdir:
            gemini = FakeGemini(["hello there", "Front desk it is. [ACTION: end]"])
            agent = self.make_agent(tmpdir, gemini=gemini)
            run_call(agent, voice_agent.CallState("uuid-schema", agent.config))
            transcript = self.read_transcript(tmpdir, "uuid-schema")
            start = transcript[0]
            self.assertEqual(set(start.keys()), {"type", "ts", "uuid", "models"}, f"start: {start}")
            self.assertEqual(start["type"], "start")
            self.assertIsInstance(start["ts"], int)
            self.assertEqual(start["uuid"], "uuid-schema")
            self.assertEqual(
                start["models"],
                [agent.config.llm_model, agent.config.tts_model],
            )
            turns = [entry for entry in transcript if entry["type"] == "turn"]
            self.assertEqual([t["role"] for t in turns], ["caller", "agent"], f"turns: {turns}")
            for turn in turns:
                self.assertEqual(set(turn.keys()), {"type", "role", "text"}, f"turn: {turn}")
                self.assertIsInstance(turn["text"], str)
            end = transcript[-1]
            self.assertEqual(set(end.keys()), {"type", "reason"}, f"end: {end}")
            self.assertEqual(end["type"], "end")
            self.assertEqual(end["reason"], "agent_end")

    def test_placeholder_key_fails_closed_with_transfer(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            env = agent_config(tmpdir)
            write_credential(tmpdir, "gemini_key", "PLACEHOLDER-OWNER-MUST-REPLACE")
            write_credential(tmpdir, "esl_pass", "pw")
            write_credential(tmpdir, "system_prompt", "be helpful")
            with mock.patch.dict(os.environ, env):
                config = voice_agent.Config()
            agent = voice_agent.Agent(config, FakeGemini())
            agent.esl = StubEsl()
            agent.greeting_wav = None
            run_call(agent, voice_agent.CallState("uuid-ph", agent.config))
            self.assertEqual(agent.esl.commands[-1], "uuid_transfer uuid-ph 2000 XML default")
            self.assertEqual(agent.gemini.calls, [], "no Gemini call may happen without a key")

    def test_three_silent_turns_end_the_call(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            agent.esl.record_bytes = 0  # the turn recorder stays silent
            run_call(agent, voice_agent.CallState("uuid-silent", agent.config))
            self.assertIn("uuid_kill uuid-silent normal_clearing", agent.esl.commands)
            self.assertEqual(len(agent.esl.record_starts()), 3)

    def test_below_floor_record_file_is_an_empty_turn(self):
        # The turn recorder's floor: a WAV below the ~1600-byte threshold
        # (header-only / sub-second blip) reads as NO speech — the file is
        # discarded and the turn comes back empty, exactly like a silent
        # turn. Covers the size-floor branch (TODO §107 row agent-floor):
        # record_bytes=0 exercises the speech_seen=None branch, this test
        # exercises a real (tiny) file that still fails the floor.
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            agent.esl.record_bytes = 512  # a header-only WAV, under the floor
            run_call(agent, voice_agent.CallState("uuid-floor", agent.config))
            api_calls = [c for c in agent.gemini.calls if c[0] in ("transcribe", "chat")]
            self.assertEqual(
                api_calls,
                [],
                "a below-floor recording must never reach the Gemini API",
            )
            turn_files = os.listdir(os.path.join(tmpdir, "ai-turns"))
            self.assertEqual(turn_files, [], "the sub-floor file must be deleted")
            api_calls = [c for c in agent.gemini.calls if c[0] in ("transcribe", "chat")]
            self.assertEqual(api_calls, [], "silence must never reach the Gemini API")

    def test_turn_cap_stops_the_conversation(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir, env_overrides={"max_turns": 2})
            run_call(agent, voice_agent.CallState("uuid-cap", agent.config))
            self.assertEqual(len(agent.esl.record_starts()), 2)
            self.assertIn("uuid_kill uuid-cap normal_clearing", agent.esl.commands)

    def test_max_call_seconds_deadline_ends_the_call(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir, env_overrides={"AGENT_MAX_CALL_SECONDS": "0"})
            run_call(agent, voice_agent.CallState("uuid-deadline", agent.config))
            # The deadline is already past when the loop is first checked:
            # zero turns, the farewell, the hangup — never a hung channel.
            self.assertEqual(len(agent.esl.record_starts()), 0)
            self.assertIn("uuid_kill uuid-deadline normal_clearing", agent.esl.commands)
            transcript = self.read_transcript(tmpdir, "uuid-deadline")
            self.assertEqual(transcript[-1]["reason"], "turn_or_time_limit")

    def test_two_concurrent_calls_run_independently(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            # Uniform script: ANY pop order ends the call on its first
            # chat — the shared FIFO is consumed nondeterministically
            # under threads, so per-call lines would be flaky.
            gemini = FakeGemini(["turning now. [ACTION: end]"] * 6)
            agent = self.make_agent(tmpdir, gemini=gemini)
            calls = [voice_agent.CallState(f"uuid-parallel-{n}", agent.config) for n in (1, 2)]
            threads = [threading.Thread(target=agent._handle_call, args=(call,), daemon=True) for call in calls]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join(timeout=10)
            self.assertEqual(agent.active, {})
            for call in calls:
                self.assertIn(f"uuid_kill {call.uuid} normal_clearing", agent.esl.commands)
                transcript = self.read_transcript(tmpdir, call.uuid)
                self.assertEqual(transcript[-1]["reason"], "agent_end")

    def test_health_reports_state(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            agent.active["x"] = voice_agent.CallState("x", agent.config)
            agent.calls_total = 7
            health = agent.health()
            self.assertEqual(health["calls_active"], 1)
            self.assertEqual(health["calls_total"], 7)
            self.assertEqual(health["key"], "present")
            self.assertTrue(health["greeting_rendered"])

    def test_health_endpoint_serves_json(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            server = voice_agent.start_health_server(agent)
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{agent.config.http_port}/health", timeout=5) as response:
                    body = json.loads(response.read())
                self.assertEqual(body["agent"], "telephony-agent")
            finally:
                server.shutdown()

    def test_mid_record_hangup_aborts_promptly(self):
        """A caller hangup DURING a turn recording must break the VAD poll
        loop at once (ConnectionError names the record), not ride the
        turn cap: the handler exits immediately, the transcript names the
        hangup, and the call leaves `active`."""

        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            agent.esl = StubEsl(hold_open=threading.Event())  # loud bytes forever: the turn never completes on its own
            call = voice_agent.CallState("uuid-midrec", agent.config)
            threading.Timer(0.5, call.hungup.set).start()
            started = time.monotonic()
            thread = run_call(agent, call)
            elapsed = time.monotonic() - started
            self.assertFalse(thread.is_alive(), "handler must exit on a mid-record hangup")
            self.assertLess(
                elapsed,
                15,
                "the hangup flag, not the turn cap, must end the wait",
            )
            self.assertNotIn("uuid-midrec", agent.active)
            transcript = self.read_transcript(tmpdir, "uuid-midrec")
            self.assertIn("hung up during record", transcript[-1].get("reason", ""))


class VoicemailHandoverSpec(unittest.TestCase):
    """The exit of every failure path once the module generates a voicemail
    deposit (services.telephony.agent.voicemailMember ->
    AGENT_VOICEMAIL_DESTINATION): the caller is handed to that dialplan
    destination instead of being cut off, so a call the agent could not
    finish reaches a mailbox the way a ring group's no-answer does. The
    model's own end directive and the human transfer stay what they were,
    and without a deposit every path hangs up as before."""

    DEPOSIT = "voicemail_1000"

    def make_agent(self, tmpdir, deposit=DEPOSIT, gemini=None, **overrides):
        if deposit is not None:
            overrides["AGENT_VOICEMAIL_DESTINATION"] = deposit
        return AgentLoopTest.make_agent(self, tmpdir, env_overrides=overrides, gemini=gemini)

    def handover(self, uuid):
        return f"uuid_transfer {uuid} {self.DEPOSIT} XML default"

    def read_transcript(self, tmpdir, uuid):
        return AgentLoopTest.read_transcript(self, tmpdir, uuid)

    def test_time_cap_hands_the_caller_to_voicemail_after_the_farewell(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir, AGENT_MAX_CALL_SECONDS="0")
            timeline = trace_socket(agent)
            run_call(agent, voice_agent.CallState("uuid-timeup-vm", agent.config))
            # The farewell plays to its completion first; the transfer is
            # the channel's last command and no kill follows it.
            self.assertEqual(
                timeline[-2:],
                [("execute", "playback"), ("command", self.handover("uuid-timeup-vm"))],
            )
            self.assertEqual(channel_commands(agent, "uuid-timeup-vm"), [self.handover("uuid-timeup-vm")])
            self.assertEqual(agent.active, {})
            transcript = self.read_transcript(tmpdir, "uuid-timeup-vm")
            self.assertEqual(transcript[-1]["reason"], "turn_or_time_limit")

    def test_three_silent_turns_hand_the_caller_to_voicemail(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            agent.esl.record_bytes = 0  # the turn recorder stays silent
            run_call(agent, voice_agent.CallState("uuid-silent-vm", agent.config))
            self.assertEqual(len(agent.esl.record_starts()), 3)
            self.assertEqual(channel_commands(agent, "uuid-silent-vm")[-1], self.handover("uuid-silent-vm"))
            self.assertEqual(agent.active, {})
            transcript = self.read_transcript(tmpdir, "uuid-silent-vm")
            self.assertEqual(transcript[-1]["reason"], "silence")

    def test_handler_exception_hands_the_caller_to_voicemail(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)

            class ExplodingSpeaker(FakeGemini):
                def speak(self, text, language=None):
                    raise RuntimeError("tts engine exploded")

            agent.gemini = ExplodingSpeaker(["hello"])
            run_call(agent, voice_agent.CallState("uuid-crash-vm", agent.config))
            self.assertEqual(channel_commands(agent, "uuid-crash-vm")[-1], self.handover("uuid-crash-vm"))
            self.assertEqual(agent.active, {})
            transcript = self.read_transcript(tmpdir, "uuid-crash-vm")
            self.assertEqual(transcript[-1]["reason"], "error: tts engine exploded")

    def test_chat_error_without_a_human_destination_hands_the_caller_to_voicemail(self):
        with tempfile.TemporaryDirectory() as tmpdir:

            class FailingChat(FakeGemini):
                def chat(self, system_prompt, turns):
                    raise voice_agent.GeminiError("model down")

            agent = self.make_agent(tmpdir, gemini=FailingChat(["hello"]), transfer_destination="")
            run_call(agent, voice_agent.CallState("uuid-chaterr-vm", agent.config))
            self.assertEqual(channel_commands(agent, "uuid-chaterr-vm")[-1], self.handover("uuid-chaterr-vm"))
            spoken = [call[1] for call in agent.gemini.calls if call[0] == "speak"]
            self.assertIn(voice_agent.fallback_line("en-US", "chat_error_end"), spoken)
            transcript = self.read_transcript(tmpdir, "uuid-chaterr-vm")
            self.assertEqual(transcript[-1]["reason"], "error_farewell")

    def test_transfer_request_without_a_human_destination_hands_the_caller_to_voicemail(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            gemini = FakeGemini(["hello", "One moment. [ACTION: transfer]"])
            agent = self.make_agent(tmpdir, gemini=gemini, transfer_destination="")
            run_call(agent, voice_agent.CallState("uuid-notransfer-vm", agent.config))
            self.assertEqual(
                channel_commands(agent, "uuid-notransfer-vm")[-1],
                self.handover("uuid-notransfer-vm"),
            )
            spoken = [call[1] for call in agent.gemini.calls if call[0] == "speak"]
            self.assertIn(voice_agent.fallback_line("en-US", "goodbye"), spoken)
            transcript = self.read_transcript(tmpdir, "uuid-notransfer-vm")
            self.assertEqual(transcript[-1]["reason"], "transfer_unavailable")

    def test_unconfigured_agent_hands_the_caller_to_voicemail(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            write_credential(tmpdir, "gemini_key", "PLACEHOLDER-OWNER-MUST-REPLACE")
            write_credential(tmpdir, "esl_pass", "pw")
            write_credential(tmpdir, "system_prompt", "be helpful")
            # No human destination either: the unconfigured agent has
            # nothing but the mailbox to offer.
            env = agent_config(tmpdir, transfer_destination="", AGENT_VOICEMAIL_DESTINATION=self.DEPOSIT)
            with mock.patch.dict(os.environ, env):
                config = voice_agent.Config()
            agent = voice_agent.Agent(config, FakeGemini())
            agent.esl = StubEsl()
            agent.greeting_wav = None
            run_call(agent, voice_agent.CallState("uuid-ph-vm", agent.config))
            self.assertEqual(agent.esl.commands[-1], self.handover("uuid-ph-vm"))
            self.assertEqual(agent.gemini.calls, [], "no Gemini call may happen without a key")
            transcript = self.read_transcript(tmpdir, "uuid-ph-vm")
            self.assertEqual(transcript[-1]["reason"], "not_configured")

    def test_refused_handover_falls_back_to_the_hangup(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir, AGENT_MAX_CALL_SECONDS="0")
            command = agent.esl.command

            def refusing_command(text):
                # The real client raises ESLCommandError on a -ERR answer
                # (EslClientTest pins it); the kill must still go out.
                if text.startswith("uuid_transfer"):
                    raise voice_agent.ESLCommandError("-ERR refused")
                return command(text)

            agent.esl.command = refusing_command
            run_call(agent, voice_agent.CallState("uuid-refused-vm", agent.config))
            self.assertEqual(
                channel_commands(agent, "uuid-refused-vm"),
                ["uuid_kill uuid-refused-vm normal_clearing"],
                "a caller whose handover was refused must not be left parked",
            )
            self.assertEqual(agent.active, {})
            transcript = self.read_transcript(tmpdir, "uuid-refused-vm")
            self.assertEqual(transcript[-1]["reason"], "turn_or_time_limit")

    def test_a_caller_already_gone_is_not_transferred(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir, AGENT_MAX_CALL_SECONDS="0")
            call = voice_agent.CallState("uuid-gone-vm", agent.config)
            call.hungup.set()  # the CHANNEL_HANGUP event arrived before the exit ran
            run_call(agent, call)
            self.assertEqual(
                channel_commands(agent, "uuid-gone-vm"),
                [],
                "nothing may be sent for a channel that no longer exists",
            )
            self.assertEqual(agent.active, {})
            transcript = self.read_transcript(tmpdir, "uuid-gone-vm")
            self.assertEqual(transcript[-1]["reason"], "turn_or_time_limit")

    def test_without_a_deposit_the_time_cap_hangs_up_as_before(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(
                tmpdir,
                deposit=None,
                AGENT_VOICEMAIL_DESTINATION="",
                AGENT_MAX_CALL_SECONDS="0",
            )
            self.assertEqual(agent.config.voicemail_destination, "")
            run_call(agent, voice_agent.CallState("uuid-plain-vm", agent.config))
            self.assertEqual(
                channel_commands(agent, "uuid-plain-vm"),
                ["uuid_kill uuid-plain-vm normal_clearing"],
            )

    def test_the_model_transfer_still_goes_to_the_human_destination(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            gemini = FakeGemini(["hello", "Connecting you. [ACTION: transfer]"])
            agent = self.make_agent(tmpdir, gemini=gemini)
            run_call(agent, voice_agent.CallState("uuid-human-vm", agent.config))
            self.assertEqual(
                channel_commands(agent, "uuid-human-vm")[-1],
                "uuid_transfer uuid-human-vm 2000 XML default",
            )
            self.assertNotIn(self.DEPOSIT, " ".join(agent.esl.commands))
            transcript = self.read_transcript(tmpdir, "uuid-human-vm")
            self.assertEqual(transcript[-1]["reason"], "transferred")

    def test_the_model_end_directive_still_hangs_up(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            gemini = FakeGemini(["hello", "Goodbye now. [ACTION: end]"])
            agent = self.make_agent(tmpdir, gemini=gemini)
            run_call(agent, voice_agent.CallState("uuid-end-vm", agent.config))
            self.assertEqual(
                channel_commands(agent, "uuid-end-vm")[-1],
                "uuid_kill uuid-end-vm normal_clearing",
            )
            transcript = self.read_transcript(tmpdir, "uuid-end-vm")
            self.assertEqual(transcript[-1]["reason"], "agent_end")


class DispatchTest(unittest.TestCase):
    def test_park_dispatch_starts_handler_and_dtmf_sets_transfer(self):
        # The stub ESL completes turn recordings within a couple of VAD
        # polls, so the call loop can run to its turn cap and hang up
        # BEFORE a DTMF dispatched right after the park event reaches the
        # handler — a real race that made this spec flaky (~1 run in 5).
        # Hold the first turn open until the DTMF has been dispatched:
        # the call is then provably still active when the transfer
        # request lands.
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = AgentLoopTest.make_agent(unittest.TestCase(), tmpdir)
            in_first_record = threading.Event()
            release_record = threading.Event()

            class GatedEsl(StubEsl):
                def command(self, text):
                    if text.startswith("uuid_record") and " start " in text and not in_first_record.is_set():
                        in_first_record.set()
                        super().command(text)

                        def _hold():
                            while not release_record.wait(timeout=0.05):
                                try:
                                    with open(text.split()[3], "ab") as handle:
                                        handle.write(struct.pack("<h", 7000) * 160)
                                except OSError:
                                    return

                        threading.Thread(target=_hold, daemon=True).start()
                        return "+OK"
                    return super().command(text)

            agent.esl = GatedEsl()
            agent._dispatch(
                {
                    "Event-Name": "CHANNEL_PARK",
                    "Unique-ID": "uuid-d",
                    "variable_ai_agent": "1",
                }
            )
            self.assertTrue(in_first_record.wait(timeout=5))
            agent._dispatch({"Event-Name": "DTMF", "Unique-ID": "uuid-d", "DTMF-String": "0"})
            release_record.set()
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and "uuid-d" in agent.active:
                time.sleep(0.05)
            self.assertIn("uuid_transfer uuid-d 2000 XML default", agent.esl.commands)

    def test_non_agent_park_is_ignored(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = AgentLoopTest.make_agent(unittest.TestCase(), tmpdir)
            agent._dispatch(
                {
                    "Event-Name": "CHANNEL_PARK",
                    "Unique-ID": "uuid-other",
                    "variable_ai_agent": "0",
                }
            )
            time.sleep(0.2)
            self.assertEqual(agent.active, {})

    def test_hangup_event_sets_the_call_flag(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = AgentLoopTest.make_agent(unittest.TestCase(), tmpdir)
            call = voice_agent.CallState("uuid-h", agent.config)
            agent.active["uuid-h"] = call
            agent._dispatch({"Event-Name": "CHANNEL_HANGUP", "Unique-ID": "uuid-h"})
            self.assertTrue(call.hungup.is_set())


if __name__ == "__main__":
    unittest.main()


class ReloadSpec(unittest.TestCase):
    """The SIGHUP body (Agent.reload_config): a failed boot render
    recovers without a restart, a refreshed prompt credential goes live,
    and the previous greeting survives a still-failing retry."""

    def _agent(self, tmpdir, flaky):
        write_credential(tmpdir, "gemini_key", "real-key")
        write_credential(tmpdir, "esl_pass", "pw")
        write_credential(tmpdir, "system_prompt", "first prompt")
        with mock.patch.dict(os.environ, agent_config(tmpdir)):
            config = voice_agent.Config()
        return voice_agent.Agent(config, flaky)

    def test_reload_recovers_a_failed_boot_render(self):
        class FlakyGemini(FakeGemini):
            def __init__(self):
                super().__init__()
                self.down = True

            def speak(self, text, language=None):
                if self.down:
                    raise voice_agent.GeminiError("HTTP 503: edge down")
                return super().speak(text, language)

        with tempfile.TemporaryDirectory() as tmpdir:
            flaky = FlakyGemini()
            agent = self._agent(tmpdir, flaky)
            # Retry sleeps make a failed render slow; patch them out.
            with mock.patch.object(voice_agent.time, "sleep"):
                self.assertFalse(agent.render_greeting())
            self.assertIsNone(agent.greeting_wav)

            flaky.down = False
            with mock.patch.object(voice_agent.time, "sleep"):
                agent.reload_config()
            self.assertIsNotNone(agent.greeting_wav, "reload must recover the greeting")
            self.assertTrue(agent.health()["greeting_rendered"])

    def test_transient_error_recovers_inside_one_render(self):
        """The attempt loop (3 tries) absorbs a SINGLE transient
        GeminiError within one render — distinct from the reload
        recovery above, which needs a second render call."""

        class OnceFlaky(FakeGemini):
            def __init__(self):
                super().__init__()
                self.speak_calls = 0

            def speak(self, text, language=None):
                self.speak_calls += 1
                if self.speak_calls == 1:
                    raise voice_agent.GeminiError("HTTP 503: transient")
                return super().speak(text, language)

        with tempfile.TemporaryDirectory() as tmpdir:
            flaky = OnceFlaky()
            agent = self._agent(tmpdir, flaky)
            with mock.patch.object(voice_agent.time, "sleep"):
                self.assertTrue(agent.render_greeting())
            self.assertEqual(flaky.speak_calls, 2)
            self.assertIsNotNone(agent.greeting_wav)

    def test_reload_picks_up_a_refreshed_prompt_and_keeps_the_old_greeting_on_failure(
        self,
    ):
        class AlwaysDown(FakeGemini):
            def speak(self, text, language=None):
                raise voice_agent.GeminiError("HTTP 500: still down")

        with tempfile.TemporaryDirectory() as tmpdir:
            flaky = AlwaysDown()
            agent = self._agent(tmpdir, flaky)
            self.assertEqual(agent.config.system_prompt, "first prompt")

            rendered = {"kept": None}

            class OnceOk(FakeGemini):
                def speak(self, text, language=None):
                    if rendered["kept"] is None:
                        rendered["kept"] = True
                        return super().speak(text, language)
                    raise voice_agent.GeminiError("HTTP 500: down again")

            agent.gemini = OnceOk()
            self.assertTrue(agent.render_greeting())
            write_credential(tmpdir, "system_prompt", "second prompt")
            agent.gemini = flaky
            with mock.patch.object(voice_agent.time, "sleep"):
                agent.reload_config()
            self.assertEqual(
                agent.config.system_prompt,
                "second prompt",
                "a refreshed credential copy must go live on reload",
            )
            self.assertIsNotNone(
                agent.greeting_wav,
                "a failed reload render must keep the previous greeting",
            )


class BilingualByDidTest(unittest.TestCase):
    """agent.languageByDid/greetingByDid: a DID-mapped call speaks, replies
    and falls back in its own language; unmapped calls keep the default."""

    def make_agent(self, tmpdir, env_extra=None):
        env = agent_config(
            tmpdir,
            **{
                "AGENT_LANGUAGES_BY_DID": '{"+17195551234": "de-DE"}',
                "AGENT_GREETINGS_BY_DID": '{"+17195551234": "Guten Tag"}',
                **(env_extra or {}),
            },
        )
        write_credential(tmpdir, "gemini_key", "real-key")
        write_credential(tmpdir, "esl_pass", "pw")
        write_credential(tmpdir, "system_prompt", "be helpful")
        with mock.patch.dict(os.environ, env):
            config = voice_agent.Config()
        agent = voice_agent.Agent(config, FakeGemini())
        agent.esl = StubEsl()
        agent.greeting_wavs = {None: WAV_BYTES, "+17195551234": WAV_BYTES}
        agent.greeting_wav = WAV_BYTES
        return agent

    def test_did_mapped_language_localizes_speak_and_fallbacks(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            # Plain reply, then the turn cap: the farewell must come out
            # German while an unmapped call stays English.
            agent = self.make_agent(tmpdir, env_extra={"AGENT_MAX_TURNS": "1"})
            run_call(
                agent,
                voice_agent.CallState("uuid-de", agent.config, did="+17195551234"),
            )
            spoke = [(c[1], c[2]) for c in agent.gemini.calls if c[0] == "speak"]
            self.assertTrue(spoke, "agent must have spoken")
            for text, lang in spoke:
                self.assertEqual(lang, "de-DE")
            self.assertIn("Auf Wiederhoeren", spoke[-1][0])

            agent_en = self.make_agent(tmpdir, env_extra={"AGENT_MAX_TURNS": "1"})
            run_call(agent_en, voice_agent.CallState("uuid-en", agent_en.config))
            spoke_en = [(c[1], c[2]) for c in agent_en.gemini.calls if c[0] == "speak"]
            self.assertEqual(spoke_en[-1][1], "en-US")
            self.assertIn("Goodbye", spoke_en[-1][0])

    def test_did_mapped_prompt_carries_the_language_directive(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir, env_extra={"AGENT_MAX_TURNS": "1"})
            run_call(
                agent,
                voice_agent.CallState("uuid-de2", agent.config, did="+17195551234"),
            )
            chats = [c for c in agent.gemini.calls if c[0] == "chat"]
            self.assertEqual(len(chats), 1)
            self.assertIn("Always hold this conversation in de-DE", chats[0][1])

            agent_plain = self.make_agent(tmpdir, env_extra={"AGENT_MAX_TURNS": "1"})
            run_call(agent_plain, voice_agent.CallState("uuid-plain", agent_plain.config))
            chats_plain = [c for c in agent_plain.gemini.calls if c[0] == "chat"]
            self.assertEqual(chats_plain[0][1], agent_plain.config.system_prompt)

    def test_render_greeting_renders_each_did_entry_in_its_language(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            self.assertTrue(agent.render_greeting())
            speak_calls = [(c[1], c[2]) for c in agent.gemini.calls if c[0] == "speak"]
            self.assertEqual(
                speak_calls,
                [
                    ("Hello there", "en-US"),
                    ("Guten Tag", "de-DE"),
                ],
            )
            self.assertEqual(agent.greeting_wavs["+17195551234"], WAV_BYTES)
            self.assertEqual(agent.greeting_wav, WAV_BYTES)

    def test_dispatch_reads_the_did_channel_variables(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            agent = self.make_agent(tmpdir)
            agent._dispatch(
                {
                    "Event-Name": "CHANNEL_PARK",
                    "Unique-ID": "uuid-var",
                    "variable_ai_agent": "1",
                    "variable_ai_agent_did": "+17195551234",
                    "variable_ai_agent_lang": "fr-FR",
                }
            )
            call = agent.active["uuid-var"]
            self.assertEqual(call.did, "+17195551234")
            # The explicit channel variable outranks the DID mapping.
            self.assertEqual(call.language, "fr-FR")
            call.hungup.set()
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and "uuid-var" in agent.active:
                time.sleep(0.02)

    def test_malformed_mapping_env_degrades_to_default(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            env = agent_config(tmpdir, AGENT_LANGUAGES_BY_DID="not json at all")
            write_credential(tmpdir, "gemini_key", "real-key")
            write_credential(tmpdir, "esl_pass", "pw")
            write_credential(tmpdir, "system_prompt", "be helpful")
            with mock.patch.dict(os.environ, env):
                config = voice_agent.Config()
            self.assertEqual(config.languages_by_did, {})


class WalkCollectMatrixTest(unittest.TestCase):
    """F87: the shape-tolerant reader over a matrix of envelope shapes —
    steps/content nesting, bare lists, camelCase and snake_case mimeType,
    inlineData blocks, and the degenerate inputs (None, scalars, empty)."""

    def test_text_matrix(self):
        wc = voice_agent.walk_collect
        for obj, want in [
            (None, []),
            (42, []),
            ("text", []),
            ([], []),
            ({}, []),
            ([{"type": "text", "text": "a"}], [("a", None)]),
            (
                {"steps": [{"content": [{"type": "text", "text": "hi"}]}]},
                [("hi", None)],
            ),
            # Empty payloads are skipped, not collected as (None, mime).
            ([{"type": "text", "text": ""}], []),
            ([{"type": "text"}], []),
        ]:
            self.assertEqual(wc(obj, "text"), want, f"input: {obj!r}")

    def test_audio_matrix(self):
        wc = voice_agent.walk_collect
        for obj, want in [
            (
                [{"type": "audio", "data": "QUJD", "mime_type": "audio/wav"}],
                [("QUJD", "audio/wav")],
            ),
            (
                [{"type": "audio", "data": "QUJD", "mimeType": "audio/wav"}],
                [("QUJD", "audio/wav")],
            ),
            (
                {"inlineData": {"data": "REM=", "mimeType": "audio/wav"}},
                [("REM=", "audio/wav")],
            ),
            (
                {"inline_data": {"data": "REM=", "mime_type": "audio/wav"}},
                [("REM=", "audio/wav")],
            ),
        ]:
            self.assertEqual(wc(obj, "audio"), want, f"input: {obj!r}")

    def test_execute_timeout_message_names_app_and_uuid(self):
        """F88: a stuck application must fail LOUDLY — the TimeoutError
        names the app and the channel, so the call handler's log line is
        diagnosable without a journal dive."""
        client = voice_agent.ESLClient.__new__(voice_agent.ESLClient)
        sent = []

        client._register_execute_waiter = lambda matches: voice_agent.ExecuteWaiter(matches)
        client._clear_execute_waiter = lambda entry: None
        client._send_raw = sent.append

        with self.assertRaises(TimeoutError) as raised:
            client.sendmsg_execute("uuid-stuck", "playback", "/tmp/x.wav", timeout=0)

        self.assertIn("playback", str(raised.exception))
        self.assertIn("uuid-stuck", str(raised.exception))
        self.assertTrue(any("sendmsg uuid-stuck" in str(s) for s in sent))
