"""The FreeSWITCH event-socket client."""

import queue
import socket
import threading
import time

from voice_agent_config import log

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
