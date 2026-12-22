"""The captured-ESL fixtures and every stub that replays them.

Issue #5: three features shipped dead while the stubs modelled what the
code expected rather than what FreeSWITCH sends. These specs pin the
capture-replay contract — the fixtures carry provenance, the helper
refuses to invent frames, and each event-socket peer puts the captured
bytes on the wire.
"""

import importlib.util
import json
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

from tests import esl_capture
from tests.esl_capture import AUTH, FIXTURES, RECORD, EslCapture, load
from tests.test_text_agent import StubEslServer
from tests.test_voice_agent import FakeEslServer, ReacceptingEslPeer
from tests.test_voice_agent_e2e import EslHarness

CAPTURE_FILES = (
    "esl-auth-exchange.json",
    "esl-uuid-record-exchange.json",
    "esl-phone-api-exchange.json",
)
PHONE_API = EslCapture("esl-phone-api-exchange.json")


def _recv_until(sock, marker, timeout=5.0):
    data = b""
    sock.settimeout(timeout)
    while marker not in data:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
    return data


class _FakeFreeSwitchHandler(socketserver.StreamRequestHandler):
    """Speaks the inbound ESL protocol just enough for a raw-socket probe.

    Capture: tests/fixtures/esl-auth-exchange.json — FreeSWITCH 1.11.1
    event socket on a dev-box loopback, 2026-12-03 (raw TCP client,
    verbatim bytes). Greeting, the auth answer and the api/response frame
    replay it (LF line endings, Content-Type first); reply bodies and
    the deliberately malformed frames are scripted failure arms.
    """

    def _send_block(self, headers, body=b""):
        payload = "".join(f"{name}: {value}\n" for name, value in headers.items()) + "\n"
        self.wfile.write(payload.encode())
        if body:
            self.wfile.write(body)
        self.wfile.flush()

    def _api_response(self, body):
        self.wfile.write(AUTH.api_response(body))
        self.wfile.flush()

    def _read_block(self):
        headers = {}
        while True:
            line = self.rfile.readline()
            if not line or line in (b"\n", b"\r\n"):
                break
            text = line.decode().strip()
            if ":" in text:
                name, _, value = text.partition(":")
                headers[name.strip()] = value.strip()
            else:
                # command lines ("auth <pw>", "api <cmd>") carry no colon
                headers["command"] = text
        return headers

    def handle(self):
        state = self.server.state
        self.wfile.write(AUTH.greeting.encode())
        self.wfile.flush()
        request = self._read_block()
        auth_line = request.get("command", "")
        if not auth_line.startswith("auth ") or auth_line[5:] != state.password:
            self.wfile.write(AUTH.command_reply("-ERR invalid password"))
            return
        self.wfile.write(AUTH.command_reply(AUTH.reply_text("auth ClueCon")))
        while True:
            request = self._read_block()
            if not request:
                break
            command_line = request.get("command", "")
            state.commands.append(command_line)
            if not command_line.startswith("api "):
                break
            command = command_line[4:]
            if state.omit_content_length:
                state.omit_content_length = False
                self._send_block({"Content-Type": "api/response"})
                continue
            if state.bad_content_length:
                state.bad_content_length = False
                self._send_block({"Content-Type": "api/response", "Content-Length": "not-a-number"})
                continue
            if command.startswith("break-glass"):
                # no Content-Length and an early close: the client must
                # not hang waiting for a body it cannot size
                self._send_block({"Content-Type": "api/response"})
                break
            if command.startswith("usage"):
                body = b"-USAGE <uuid>\n"
            elif command.startswith("boom"):
                body = b"-ERR command refused\n"
            elif command == "sofia status gateway nope":
                body = AUTH.body(command)
            else:
                body = f"output of {command}\n".encode()
            self._api_response(body)


class _FakeFreeSwitch(socketserver.ThreadingTCPServer):
    """Loopback stand-in.

    Capture: see _FakeFreeSwitchHandler (tests/fixtures/esl-auth-exchange.json)."""

    allow_reuse_address = True

    def __init__(self, password):
        self.state = type(
            "State",
            (),
            {"password": password, "commands": [], "omit_content_length": False, "bad_content_length": False},
        )()
        super().__init__(("127.0.0.1", 0), _FakeFreeSwitchHandler)


class CaptureFixtureSpec(unittest.TestCase):
    def test_both_captures_live_in_the_tree_with_provenance(self):
        for name in CAPTURE_FILES:
            capture = load(name)
            self.assertIn("FreeSWITCH 1.11.1", capture["capture"])
            self.assertRegex(capture["date"], r"^\d{4}-\d{2}-\d{2}$")
            self.assertIn("verbatim", capture["method"])
            self.assertTrue(capture["exchanges"])

    def test_captures_carry_no_live_identifiers(self):
        for name in CAPTURE_FILES:
            text = (FIXTURES / name).read_text(encoding="utf-8")
            self.assertNotRegex(text, r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
            self.assertNotIn("/home/", text)
            self.assertNotIn("evo-x2", text)

    def test_a_command_the_capture_never_saw_cannot_be_answered(self):
        with self.assertRaises(KeyError):
            AUTH.frame("api never_captured")
        with self.assertRaises(KeyError):
            AUTH.frame("api uuid_record")

    def test_every_capture_frame_round_trips_through_the_capture_key(self):
        for capture in (AUTH, RECORD):
            for command in capture.replies:
                values = {"uuid": "u-1", "rec_path": "/tmp/r.wav", "host": "h"}
                wire = capture.frame(command, **values)
                self.assertTrue(wire.endswith(b"\n\n"), (command, wire))
                self.assertNotRegex(wire.decode(), esl_capture.PLACEHOLDER_RE.pattern, (command, wire))

    def test_frames_keep_the_shapes_the_stubs_once_got_wrong(self):
        auth_reply = AUTH.frame("auth ClueCon")
        self.assertEqual(auth_reply, b"Content-Type: command/reply\nReply-Text: +OK accepted\n\n")
        subscribe = AUTH.frame("events plain all")
        self.assertIn(b"Reply-Text: +OK event listener enabled plain\n", subscribe)
        self.assertTrue(subscribe.endswith(b"\n\n"))
        api = AUTH.frame("api nonsense_command")
        self.assertTrue(api.startswith(b"Content-Type: api/response\nContent-Length: "), api)
        self.assertIn(b"\n\n-ERR nonsense_command Command not found!", api)

    def test_api_response_reuses_the_captured_header_shape(self):
        frame = AUTH.api_response("-ERR no reply")
        self.assertEqual(frame, b"Content-Type: api/response\nContent-Length: 13\n\n-ERR no reply\n\n")

    def test_verdict_lookup_is_by_verb_so_real_passwords_work(self):
        self.assertEqual(AUTH.reply_text_for("auth s3cret"), "+OK accepted")
        self.assertEqual(AUTH.reply_text_for("events plain all"), "+OK event listener enabled plain")

    def test_a_record_capture_frame_substitutes_the_channel(self):
        frame = RECORD.frame("api uuid_record <UUID> start <REC-PATH>", uuid="abc", rec_path="/tmp/a.wav")
        self.assertEqual(frame, b"Content-Type: api/response\nContent-Length: 12\n\n+OK Success\n\n\n")

    def test_the_capture_answers_the_agents_placeholder_form(self):
        self.assertTrue(
            RECORD.frame("api uuid_record <UUID> stop <REC-PATH>", uuid="a", rec_path="/r").endswith(
                b"+OK Success\n\n\n"
            )
        )
        self.assertEqual(AUTH.body("sofia status gateway nope"), "Invalid Gateway!\n")

    def test_placeholders_are_derived_from_the_capture_wires(self):
        # The prose ``method`` field names <UUID>, <REC-PATH> and <HOST>,
        # but only the wire material decides what a frame must fill.
        self.assertEqual(AUTH.placeholders, ())
        self.assertEqual(RECORD.placeholders, ("<REC-PATH>", "<UUID>"))
        self.assertEqual(esl_capture.PLACEHOLDERS, ("<REC-PATH>", "<UUID>"))

    def test_a_placeholder_nobody_filled_never_reaches_the_wire(self):
        with tempfile.TemporaryDirectory() as tmp:
            planted = Path(tmp) / "planted.json"
            planted.write_text(
                json.dumps(
                    {
                        "capture": "FreeSWITCH 1.11.1 test double (planted, not a capture)",
                        "date": "2026-12-06",
                        "method": "planted fixture",
                        "exchanges": [
                            {
                                "command": "api uuid_exists <UUID>",
                                "replies": ["Content-Type: api/response\nContent-Length: 6\n\n+OK <PEER>\n"],
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            original = esl_capture.FIXTURES
            try:
                esl_capture.FIXTURES = Path(tmp)
                capture = EslCapture("planted.json")
            finally:
                esl_capture.FIXTURES = original
            self.assertEqual(capture.placeholders, ("<PEER>", "<UUID>"))
            with self.assertRaises(KeyError) as unfilled:
                capture.frame("api uuid_exists <UUID>", uuid="u-1")
            self.assertIn("'peer'", str(unfilled.exception))
            filled = capture.frame("api uuid_exists <UUID>", uuid="u-1", peer="p")
            self.assertEqual(filled, b"Content-Type: api/response\nContent-Length: 6\n\n+OK p\n\n\n")

    def test_every_capture_shapes_a_command_reply_from_the_captured_auth_reply(self):
        # The record capture holds no command/reply auth exchange; its
        # ``command_reply`` still answers with the one captured shape.
        self.assertNotIn(esl_capture.COMMAND_REPLY_EXCHANGE, RECORD.replies)
        self.assertEqual(esl_capture.COMMAND_REPLY_TEMPLATE, AUTH.replies[esl_capture.COMMAND_REPLY_EXCHANGE][0])
        for capture in (AUTH, RECORD):
            self.assertEqual(
                capture.command_reply("-ERR invalid password"),
                b"Content-Type: command/reply\nReply-Text: -ERR invalid password\n\n",
            )

    def test_a_command_reply_template_without_a_verdict_header_refuses_to_answer(self):
        # A template that cannot carry the verdict must not fall back to
        # the capture's own ``+OK`` on a failure arm.
        original = esl_capture.COMMAND_REPLY_TEMPLATE
        try:
            esl_capture.COMMAND_REPLY_TEMPLATE = "Content-Type: command/reply\n\n"
            with self.assertRaises(ValueError):
                AUTH.command_reply("-ERR invalid password")
        finally:
            esl_capture.COMMAND_REPLY_TEMPLATE = original

    def test_a_fixture_without_provenance_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "bad.json"
            bad.write_text('{"exchanges": []}', encoding="utf-8")
            original = esl_capture.FIXTURES
            try:
                esl_capture.FIXTURES = Path(tmp)
                with self.assertRaises(ValueError):
                    load("bad.json")
            finally:
                esl_capture.FIXTURES = original
        self.assertEqual(
            EslCapture(CAPTURE_FILES[0]).provenance,
            "FreeSWITCH 1.11.1-release (nixpkgs, store path "
            "anr1zmihjmx5z0h6yh3cb2rb4h5s2ril-freeswitch-1.11.1) event socket, loopback 127.0.0.1:18021, 2026-12-03",
        )


class WireReplaySpec(unittest.TestCase):
    def _connect(self, port):
        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.addCleanup(sock.close)
        return sock

    def test_text_agent_stub_puts_the_captured_auth_bytes_on_the_wire(self):
        server = StubEslServer()
        self.addCleanup(server.close)
        sock = self._connect(server.port)
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.greeting.encode())
        sock.sendall(b"auth unit-esl-pass\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("auth ClueCon"))
        sock.sendall(b"events plain all\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("events plain all"))

    def test_voice_agent_stub_replays_greeting_auth_and_api_frame(self):
        server = FakeEslServer()
        server.start()
        sock = self._connect(server.port)
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.greeting.encode())
        sock.sendall(b"auth secret\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("auth ClueCon"))
        sock.sendall(b"api uuid_exists abc\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.api_response("+OK uuid_exists abc"))

    def test_reaccepting_peer_replays_the_captured_subscribe_verdict(self):
        peer = ReacceptingEslPeer()
        peer.start()
        sock = self._connect(peer.port)
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.greeting.encode())
        sock.sendall(b"auth secret\n\n")
        _recv_until(sock, b"\n\n")
        sock.sendall(b"events plain all\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("events plain all"))
        peer._stop.set()
        peer.sock.close()

    def test_fake_answers_with_the_captured_auth_reply(self):
        server = _FakeFreeSwitch("ClueCon-4242")
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        sock = self._connect(server.server_address[1])
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.greeting.encode())
        sock.sendall(b"auth ClueCon-4242\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("auth ClueCon"))
        sock.sendall(b"api sofia status gateway nope\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("api sofia status gateway nope"))

    def test_e2e_harness_answers_record_start_with_the_captured_frame(self):
        harness = EslHarness()
        harness.start()
        sock = self._connect(harness.port)
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.greeting.encode())
        sock.sendall(b"auth secret\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("auth ClueCon"))
        sock.sendall(b"events plain all\n\n")
        self.assertEqual(_recv_until(sock, b"\n\n"), AUTH.frame("events plain all"))
        sock.sendall(b"api uuid_record abc start /tmp/does-not-exist-rec.wav\n\n")
        reply = _recv_until(sock, b"\n\n")
        self.assertEqual(
            reply,
            RECORD.frame("api uuid_record <UUID> start <REC-PATH>", uuid="abc", rec_path="/tmp/does-not-exist-rec.wav"),
        )
        harness._stop.set()
        harness.sock.close()


class ProvenanceGateSpec(unittest.TestCase):
    def test_markers_gate_goes_red_on_a_stub_without_the_capture_line(self):
        spec = importlib.util.spec_from_file_location(
            "markers_gate_for_stubs", Path(__file__).resolve().parents[1] / "scripts/markers_check.py"
        )
        markers = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = markers
        spec.loader.exec_module(markers)
        with tempfile.TemporaryDirectory() as tmp:
            tests_dir = Path(tmp)
            (tests_dir / "test_bare.py").write_text("class StubThing:\n    pass\n", encoding="utf-8")
            findings = markers.stub_provenance_findings(tests_dir)
            self.assertEqual(len(findings), 1, findings)
            self.assertIn("StubThing", findings[0])
            self.assertIn("Capture:", findings[0])
            (tests_dir / "test_bare.py").write_text(
                'class StubThing:\n    """Peer.\n\n    Capture: tests/fixtures/esl-auth-exchange.json."""\n',
                encoding="utf-8",
            )
            self.assertEqual(markers.stub_provenance_findings(tests_dir), [])

    def test_every_stub_peer_in_the_tree_names_its_capture(self):
        repo = Path(__file__).resolve().parents[1]
        result = subprocess.run(
            [sys.executable, str(repo / "scripts/markers_check.py"), "--no-monotonicity"],
            capture_output=True,
            text=True,
            check=False,
            cwd=repo,
        )  # nosec B603 - fixed argv
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0 finding(s)", result.stdout)
        # "0 finding(s)" is also what a SKIPPED stub arm prints: the
        # sweep this spec claims must have run (a repo without tests/
        # would otherwise pass on the skip notice alone).
        self.assertTrue((repo / "tests").is_dir(), repo)
        self.assertNotIn("stub-provenance arm: skipped", result.stderr)


class PhoneAPICaptureSpec(unittest.TestCase):
    """The phone-API capture, taken by the operator VM suite itself."""

    def test_every_phone_api_command_the_webphone_needs_is_captured(self):
        for command in (
            "api user_data 1000@pbx.test param password",
            "api vm_read 1000@pbx.test unread <UUID>",
            "api vm_read 1000@pbx.test read <NIL-UUID>",
            "api vm_delete 1000@pbx.test <NIL-UUID>",
            "api vm_delete 1000@pbx.test <UUID>",
        ):
            self.assertTrue(PHONE_API.has(command), command)

    def test_the_directory_password_rides_the_body_without_a_newline(self):
        # Content-Length 16 was the length of the real 16-character
        # password: unlike the write replies, this body carries no
        # trailing LF. The length stays as captured; a replayer fills the
        # placeholder with a value of the same length.
        frame = PHONE_API.frame("api user_data 1000@pbx.test param password", password="x" * 16)
        self.assertTrue(frame.startswith(b"Content-Type: api/response\nContent-Length: 16\n\n"), frame)
        self.assertTrue(frame.endswith(b"\n\n" + b"x" * 16 + b"\n\n"), frame)
        self.assertEqual(PHONE_API.body("api user_data 1000@pbx.test param password"), "<PASSWORD>")

    def test_a_missing_uuid_is_no_refusal_on_the_wire(self):
        # FreeSWITCH 1.11.1 answers +OK to a uuid that does not exist, so
        # a caller that skips its mailbox membership check deletes or
        # marks nothing and hears success; without a uuid at all the
        # command would act on the whole mailbox or domain.
        for command in (
            "api vm_read 1000@pbx.test read <NIL-UUID>",
            "api vm_delete 1000@pbx.test <NIL-UUID>",
            "api vm_delete 1000@pbx.test <UUID>",
        ):
            self.assertEqual(PHONE_API.body(command), "+OK\n", command)

    def test_the_capture_holds_neither_a_live_uuid_nor_a_password(self):
        text = (FIXTURES / "esl-phone-api-exchange.json").read_text(encoding="utf-8")
        self.assertNotRegex(text, r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
        self.assertNotIn("test-", text)
