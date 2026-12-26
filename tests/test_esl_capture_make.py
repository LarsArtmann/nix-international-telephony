"""The capture maker speaks the framing the captured fixtures prove.

Every frame the scripted peer below sends is copied from
``tests/fixtures/esl-auth-exchange.json`` (FreeSWITCH 1.11.1, captured
2026-12-03); an api body goes out with the blank line that follows it, the
way the replayer adds it back. The peer invents no frame shape.
"""

import contextlib
import io
import json
import re
import socket
import tempfile
import threading
import unittest
from pathlib import Path

from tests import esl_capture, esl_capture_make
from tests.esl_capture import AUTH, EslCapture, load

UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")


class ScriptedEventSocket(threading.Thread):
    """One accepted connection that answers with captured frames.

    Capture: tests/fixtures/esl-auth-exchange.json (FreeSWITCH 1.11.1,
    2026-12-03); ``replies`` maps a received command line to that
    capture's stored reply string.
    """

    def __init__(self, replies):
        super().__init__(daemon=True)
        self.replies = replies
        self.received = []
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.port = self.listener.getsockname()[1]

    def run(self):
        conn, _ = self.listener.accept()
        with conn:
            conn.settimeout(5)
            conn.sendall(load("esl-auth-exchange.json")["greeting"].encode())
            buffer = b""
            while True:
                try:
                    chunk = conn.recv(4096)
                except socket.timeout:
                    return
                if not chunk:
                    return
                buffer += chunk
                while b"\n\n" in buffer:
                    raw, buffer = buffer.split(b"\n\n", 1)
                    self.received.append(raw.decode())
                    frame = self.replies.get(raw.decode())
                    if frame is None:
                        return
                    wire = frame.encode()
                    if wire.startswith(b"Content-Type: api/response"):
                        wire += b"\n\n"
                    conn.sendall(wire)

    def finish(self):
        self.join(timeout=5)
        self.listener.close()


def captured_replies():
    """The auth capture as a command -> stored reply map."""
    capture = load("esl-auth-exchange.json")
    return {item["command"]: item["replies"][0] for item in capture["exchanges"]}


def run_maker(peer, *arguments):
    """Run the maker against ``peer``; return (exit code, stdout, stderr)."""
    out, err = io.StringIO(), io.StringIO()
    argv = [
        "--port",
        str(peer.port),
        "--date",
        "2026-12-19",
        "--capture",
        "FreeSWITCH 1.11.1 test peer",
        "--method",
        "scripted peer",
        *arguments,
    ]
    peer.start()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = esl_capture_make.main(argv)
    peer.finish()
    return code, out.getvalue(), err.getvalue()


BASE = ("--password", "ClueCon", "--replace", "ClueCon=<PASSWORD>")


class CaptureMakerSpec(unittest.TestCase):
    def test_the_document_keeps_the_fixture_shape(self):
        peer = ScriptedEventSocket(captured_replies())
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "capture.json"
            code, out, _ = run_maker(peer, *BASE, "--out", str(out_file), "api status")
            self.assertEqual(code, 0, out)
            document = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(out, out_file.read_text(encoding="utf-8"))
        self.assertEqual(
            list(document), ["capture", "date", "method", "greeting", "exchanges"]
        )
        self.assertEqual(
            document["greeting"], load("esl-auth-exchange.json")["greeting"]
        )
        self.assertEqual(document["exchanges"][0]["command"], "auth <PASSWORD>")
        self.assertEqual(
            document["exchanges"][0]["replies"],
            [captured_replies()["auth ClueCon"]],
        )
        # The blank line after an api body is framing: the stored frame
        # stops after the Content-Length body, byte for byte as captured.
        self.assertEqual(
            document["exchanges"][1],
            {"command": "api status", "replies": [captured_replies()["api status"]]},
        )

    def test_a_refused_password_exits_two_without_naming_it(self):
        peer = ScriptedEventSocket(captured_replies())
        code, _, err = run_maker(peer, "--password", "wrongpass", "api status")
        self.assertEqual(code, 2)
        self.assertNotIn("wrongpass", err)
        self.assertIn("-ERR", err)
        self.assertEqual(peer.received, ["auth wrongpass"])

    def test_a_second_connection_appends_its_exchanges(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "capture.json"
            first = ScriptedEventSocket(captured_replies())
            code, _, _ = run_maker(first, *BASE, "--out", str(out_file), "api status")
            self.assertEqual(code, 0)
            second = ScriptedEventSocket(captured_replies())
            code, _, _ = run_maker(second, *BASE, "--out", str(out_file), "api nonsense_command")
            self.assertEqual(code, 0)
            document = json.loads(out_file.read_text(encoding="utf-8"))
        self.assertEqual(
            [item["command"] for item in document["exchanges"]],
            ["auth <PASSWORD>", "api status", "auth <PASSWORD>", "api nonsense_command"],
        )

    def test_replacements_reach_commands_and_reply_bodies(self):
        peer = ScriptedEventSocket(captured_replies())
        code, out, _ = run_maker(
            peer,
            "--password",
            "ClueCon",
            "--replace",
            "ClueCon=<PASSWORD>",
            "--replace",
            "UP 0 years=<UPTIME>",
            "api status",
        )
        self.assertEqual(code, 0, out)
        document = json.loads(out)
        self.assertNotIn("UP 0 years", out)
        self.assertIn("<UPTIME>", document["exchanges"][1]["replies"][0])
        self.assertIn("is ready", document["exchanges"][1]["replies"][0])

    def test_a_malformed_replacement_is_a_usage_error_before_any_connection(self):
        out, err = io.StringIO(), io.StringIO()
        argv = [
            "--port",
            "1",
            "--password",
            "ClueCon",
            "--date",
            "2026-12-19",
            "--capture",
            "x",
            "--method",
            "x",
            "--replace",
            "secret",
            "api status",
        ]
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            with self.assertRaises(SystemExit) as refused:
                esl_capture_make.main(argv)
        self.assertIn("--replace", str(refused.exception))

    def test_the_replayer_completes_a_made_frame(self):
        peer = ScriptedEventSocket(captured_replies())
        code, out, _ = run_maker(peer, *BASE, "api nonsense_command")
        self.assertEqual(code, 0, out)
        made = json.loads(out)["exchanges"][1]["replies"][0]
        wire = EslCapture.terminated(made, ())
        self.assertEqual(wire, AUTH.frame("api nonsense_command"))
        self.assertTrue(wire.endswith(b"\n\n\n"))


class CaptureMakerFramingSpec(unittest.TestCase):
    def test_a_non_numeric_content_length_is_a_framing_error(self):
        with self.assertRaises(esl_capture_make.FramingError):
            esl_capture_make.content_length(b"Content-Type: api/response\nContent-Length: x\n\n")

    def test_a_header_without_a_length_has_none(self):
        self.assertIsNone(
            esl_capture_make.content_length(b"Content-Type: command/reply\nReply-Text: +OK\n\n")
        )
        self.assertEqual(
            esl_capture_make.content_length(b"Content-Type: api/response\nContent-Length: 41\n\n"),
            41,
        )

    def test_a_replaced_live_uuid_never_survives_in_the_text(self):
        live = "11111111-2222-3333-4444-555555555555"
        text, hits = esl_capture_make.apply_replacements(
            f"api vm_delete 1000@pbx.test {live}\n+OK {live}\n", [(live, "<UUID>")]
        )
        self.assertEqual(hits, 2)
        self.assertEqual(text, "api vm_delete 1000@pbx.test <UUID>\n+OK <UUID>\n")
        self.assertNotRegex(text, UUID_RE.pattern)


if __name__ == "__main__":
    unittest.main()
