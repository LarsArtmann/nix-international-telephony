"""Capture real FreeSWITCH event-socket exchanges into a fixture document.

The sibling ``esl_capture.py`` REPLAYS captures; this tool takes one. It
opens one TCP connection to the event socket, stores the greeting, sends
``auth <password>`` and then every command given on the command line, and
stores each reply frame the way ``tests/fixtures/README.md`` prescribes:
the header block with its blank line, LF line endings, a ``Content-Length``
body of exactly that many bytes (the trailing LF included), and the blank
line FreeSWITCH writes after an api body kept OUT of the stored string.
The document is printed on stdout; with ``--out`` it is also written there,
and a second run against the same socket appends its exchanges to the file.

Usage (inside a booted NixOS test VM or on a dev box; the recipe is
docs/ops-runbook.md, "Event-socket captures")::

    python3 esl_capture_make.py --host 127.0.0.1 --port 8021 \\
        --password <secret> --date 2026-12-19 \\
        --capture "FreeSWITCH <version> event socket, loopback 127.0.0.1:8021" \\
        --method "how it was taken" --replace <live value>=<PLACEHOLDER> \\
        --out /tmp/capture.json "api status"

Exit codes: 0 captured; 2 the socket refused the password (the message
never names it); 3 a frame broke the framing this tool knows (a missing
or non-numeric Content-Length, a header over the cap, bytes after an api
body that are not its blank line).
"""

import argparse
import json
import re
import socket
import sys
from pathlib import Path

HEADER_CAP = 64 * 1024
READ_TIMEOUT = 10.0
TERMINATOR_TIMEOUT = 0.5
PLACEHOLDER_RE = re.compile(r"<[A-Z][A-Z0-9_-]*>")


class FramingError(Exception):
    """A frame this tool cannot read honestly (exit code 3)."""


def read_header(sock):
    """Read one frame's header block up to and including its blank line."""
    data = bytearray()
    while not (data.endswith(b"\n\n") or data.endswith(b"\r\n\r\n")):
        chunk = sock.recv(1)
        if not chunk:
            raise FramingError("the socket closed inside a header block")
        data += chunk
        if len(data) > HEADER_CAP:
            raise FramingError(f"a header block exceeded {HEADER_CAP} bytes")
    return bytes(data)


def content_length(header):
    """Return the frame's Content-Length, or None for a frame without one."""
    for line in header.decode("utf-8", "replace").splitlines():
        name, separator, value = line.partition(":")
        if separator and name.strip().lower() == "content-length":
            digits = value.strip()
            if not digits.isdigit():
                raise FramingError(f"Content-Length {value.strip()!r} is not a number")
            return int(digits)
    return None


def reply_text(frame):
    """Return the Reply-Text header value of a command/reply frame."""
    for line in frame.splitlines():
        name, separator, value = line.partition(":")
        if separator and name.strip() == "Reply-Text":
            return value.strip()
    return ""


def read_exactly(sock, count):
    """Read exactly ``count`` bytes or fail."""
    data = bytearray()
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise FramingError(f"the socket closed {count - len(data)} bytes short of a body")
        data += chunk
    return bytes(data)


def drain_terminator(sock):
    """Consume the blank line FreeSWITCH writes after an api body.

    The blank line is framing, not content: the stored frame stops after
    the Content-Length body and the replayer adds the terminator back.
    """
    sock.settimeout(TERMINATOR_TIMEOUT)
    try:
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                return
            if chunk.strip(b"\r\n"):
                raise FramingError("bytes other than a blank line followed an api body")
    except socket.timeout:
        return
    finally:
        sock.settimeout(READ_TIMEOUT)


def exchange(sock, command):
    """Send one command line and return the reply frame as text."""
    sock.sendall(command.encode("utf-8") + b"\n\n")
    header = read_header(sock)
    length = content_length(header)
    frame = header
    if length is not None:
        frame += read_exactly(sock, length)
        drain_terminator(sock)
    return frame.decode("utf-8", "replace")


def apply_replacements(text, replacements):
    """Replace every live value by its placeholder; return (text, hits)."""
    hits = 0
    for live, placeholder in replacements:
        hits += text.count(live)
        text = text.replace(live, placeholder)
    return text, hits


def parse_replacements(pairs):
    """Return [(live, placeholder)] from NAME=VALUE style arguments."""
    replacements = []
    for pair in pairs:
        live, separator, placeholder = pair.partition("=")
        if not separator or not live or not PLACEHOLDER_RE.fullmatch(placeholder):
            raise SystemExit(f"--replace {pair!r}: write <live value>=<PLACEHOLDER>")
        replacements.append((live, placeholder))
    return replacements


def capture(arguments):
    """Run one connection and return the list of exchanges."""
    sock = socket.create_connection((arguments.host, arguments.port), timeout=READ_TIMEOUT)
    try:
        greeting = read_header(sock).decode("utf-8", "replace")
        if "auth/request" not in greeting:
            raise FramingError(f"the greeting is not an auth request: {greeting!r}")
        auth = exchange(sock, "auth " + arguments.password)
        if not reply_text(auth).startswith("+OK"):
            sys.stderr.write("the event socket refused the password (Reply-Text: %s)\n" % reply_text(auth))
            return None
        exchanges = [{"command": "auth " + arguments.password, "replies": [auth]}]
        for command in arguments.commands:
            exchanges.append({"command": command, "replies": [exchange(sock, command)]})
    finally:
        sock.close()

    replacements = arguments.replacements
    for item in exchanges:
        item["command"], _ = apply_replacements(item["command"], replacements)
        item["replies"] = [apply_replacements(reply, replacements)[0] for reply in item["replies"]]
    return {"greeting": greeting, "exchanges": exchanges}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8021)
    parser.add_argument("--password", required=True)
    parser.add_argument("--date", required=True, help="the day of the capture, YYYY-MM-DD")
    parser.add_argument("--capture", required=True, help="FreeSWITCH version, store path, bind address")
    parser.add_argument("--method", required=True, help="how the capture was taken")
    parser.add_argument("--replace", action="append", default=[], metavar="LIVE=PLACEHOLDER")
    parser.add_argument("--out", type=Path, help="write (or append exchanges) to this file")
    parser.add_argument("commands", nargs="*", help="commands after the auth, without the trailing blank line")
    arguments = parser.parse_args(argv)
    arguments.replacements = parse_replacements(arguments.replace)

    taken = capture(arguments)
    if taken is None:
        return 2

    if arguments.out and arguments.out.exists():
        document = json.loads(arguments.out.read_text(encoding="utf-8"))
        if document.get("greeting") != taken["greeting"]:
            sys.stderr.write(f"{arguments.out}: its greeting differs from this connection's\n")
            return 3
        document["exchanges"].extend(taken["exchanges"])
    else:
        document = {
            "capture": arguments.capture,
            "date": arguments.date,
            "method": arguments.method,
            "greeting": taken["greeting"],
            "exchanges": taken["exchanges"],
        }
    text = json.dumps(document, indent=2, ensure_ascii=False) + "\n"
    if arguments.out:
        arguments.out.write_text(text, encoding="utf-8")
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except FramingError as error:
        sys.stderr.write(f"framing: {error}\n")
        raise SystemExit(3) from None
