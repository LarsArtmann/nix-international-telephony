"""Replay helper for the captured FreeSWITCH event-socket exchanges.

A test peer never invents a wire frame: it asks this module for the frame
FreeSWITCH sent in a capture that lives under ``tests/fixtures/``. The
frames keep the captured byte shape (LF line endings, header order, the
verdict's home: the ``Reply-Text`` header for command/reply, the body for
api/response), with every capture placeholder (``<UUID>``, ``<REC-PATH>``,
``<HOST>``: whichever the wire material holds) filled in per reply. A
command the capture does not hold raises ``KeyError``, so a stub cannot
quietly answer a command nobody has ever seen the real peer answer.
"""

import json
import re
from pathlib import Path

FIXTURES = Path(__file__).resolve().parent / "fixtures"
AUTH_CAPTURE = "esl-auth-exchange.json"
RECORD_CAPTURE = "esl-uuid-record-exchange.json"
# The one captured command/reply exchange: every command/reply frame a
# peer sends with a verdict of its own takes this reply's shape.
COMMAND_REPLY_EXCHANGE = "auth ClueCon"

# A placeholder stands in for a live identifier the capture replaced: an
# upper-case angle-bracket token (<UUID>, <REC-PATH>, <HOST>).
PLACEHOLDER_RE = re.compile(r"<[A-Z][A-Z0-9_-]*>")


def load(fixture):
    """Return the parsed capture ``fixture`` (a file name under fixtures/)."""
    with open(FIXTURES / fixture, encoding="utf-8") as handle:
        capture = json.load(handle)
    for key in ("capture", "date", "method"):
        if not capture.get(key):
            raise ValueError(f"{fixture}: capture provenance lacks {key!r}")
    return capture


def wire_placeholders(capture):
    """Return every placeholder in a capture's wire material (greeting,
    commands and reply frames), sorted. The prose fields are not wire and
    are not scanned."""
    wires = [capture.get("greeting") or ""]
    for exchange in capture["exchanges"]:
        wires.append(exchange["command"])
        wires.extend(exchange["replies"])
    found = set()
    for wire in wires:
        found.update(PLACEHOLDER_RE.findall(wire))
    return tuple(sorted(found))


def command_of(text):
    """Normalize a peer-received ``text`` into the capture's command key."""
    return " ".join(text.split()) if "\n" not in text else text.strip()


def render(wire, placeholders, **values):
    """Fill a captured ``wire`` frame and return it as bytes.

    ``values`` is keyed by the placeholder's lower-cased name (``uuid``
    for ``<UUID>``, ``rec_path`` for ``<REC-PATH>``). A placeholder the
    frame holds but ``values`` does not raises ``KeyError``: an unfilled
    placeholder never reaches the wire.
    """
    for placeholder in placeholders:
        if placeholder not in wire:
            continue
        key = placeholder.strip("<>").replace("-", "_").lower()
        if key not in values:
            raise KeyError(f"capture frame needs {key!r} for {placeholder}")
        wire = wire.replace(placeholder, values[key])
    return wire.encode()


class EslCapture:
    """One capture: greeting plus the reply frames per captured command."""

    def __init__(self, fixture):
        self.fixture = fixture
        capture = load(fixture)
        self.provenance = f"{capture['capture']}, {capture['date']}"
        self.greeting = capture.get("greeting")
        self.replies = {exchange["command"]: exchange["replies"] for exchange in capture["exchanges"]}
        self.placeholders = wire_placeholders(capture)

    def has(self, command):
        return command_of(command) in self.replies

    def frame(self, command, **values):
        """Return the captured reply to ``command`` as bytes, placeholders filled.

        ``command`` may stop short of the captured command (the agent's
        ``uuid_record <uuid> start <path>`` against a capture that also
        carried a limit): the first captured command that starts with it
        answers.
        """
        key = command_of(command)
        if key not in self.replies:
            matches = [candidate for candidate in self.replies if candidate.startswith(key)]
            if not matches:
                raise KeyError(f"{self.fixture} holds no capture of {command!r}")
            key = matches[0]
        return self.terminated(self.replies[key][0], self.placeholders, **values)

    @staticmethod
    def terminated(wire, placeholders, **values):
        """Complete a captured frame for the wire: an api/response body of
        Content-Length bytes is followed by the blank-line terminator
        FreeSWITCH writes after it; a command/reply frame is complete."""
        frame = render(wire, placeholders, **values)
        if wire.startswith("Content-Type: api/response"):
            frame += b"\n\n"
        return frame

    def body(self, command):
        """Return the captured api/response BODY (no framing) for ``command``."""
        key = command_of(command)
        wire = self.replies[key if key in self.replies else "api " + key][0]
        return wire[wire.index("\n\n") + 2 :]

    def reply_text_for(self, received):
        """Return the captured verdict for a received auth/events line.

        The capture holds one sample of each verb (its own password,
        ``plain all``); every real ``auth <password>`` and ``events …``
        is answered with that verb's captured verdict.
        """
        verb = received.split()[0]
        command = next(key for key in self.replies if key.split()[0] == verb)
        return self.reply_text(command)

    def reply_text(self, command):
        """Return the captured ``Reply-Text`` value for a command/reply."""
        for line in self.replies[command_of(command)][0].split("\n"):
            if line.startswith("Reply-Text: "):
                return line[len("Reply-Text: ") :].strip()
        raise ValueError(f"{self.fixture}: {command!r} answered with no Reply-Text header")

    def api_response(self, body):
        """Frame a dynamic API body on the captured api/response shape.

        The header line order and line endings come from the captured
        ``api nonsense_command`` answer; only ``Content-Length`` and the
        body vary.
        """
        template = self.replies["api nonsense_command"][0]
        head = template[: template.index("\n\n") + 2]
        body = body.encode() if isinstance(body, str) else body
        lines = []
        for line in head.split("\n"):
            if line.startswith("Content-Length: "):
                line = f"Content-Length: {len(body)}"
            lines.append(line)
        return ("\n".join(lines) + body.decode("utf-8", "replace")).encode() + b"\n\n"

    def command_reply(self, text):
        """Frame a command/reply carrying ``text`` as its verdict (the
        failure arms). The shape is ``COMMAND_REPLY_TEMPLATE`` whichever
        capture the peer replays; a template without a ``Reply-Text``
        header raises ``ValueError`` instead of answering with the
        capture's own verdict."""
        lines = []
        carried = False
        for line in COMMAND_REPLY_TEMPLATE.split("\n"):
            if line.startswith("Reply-Text: "):
                line = f"Reply-Text: {text}"
                carried = True
            lines.append(line)
        if not carried:
            raise ValueError(f"{COMMAND_REPLY_EXCHANGE!r} capture carries no Reply-Text header for {text!r}")
        return "\n".join(lines).encode()

    def command(self, text):
        """Return the request wire for ``text`` as captured."""
        return (command_of(text) + "\n\n").encode()


AUTH = EslCapture(AUTH_CAPTURE)
RECORD = EslCapture(RECORD_CAPTURE)
# Every placeholder any loaded capture's wire holds.
PLACEHOLDERS = tuple(sorted(set(AUTH.placeholders) | set(RECORD.placeholders)))
# The captured ``auth ClueCon`` reply: the command/reply frame shape.
COMMAND_REPLY_TEMPLATE = AUTH.replies[COMMAND_REPLY_EXCHANGE][0]
