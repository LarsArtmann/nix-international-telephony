"""The FreeSWITCH event-socket listener."""

import socket
import threading
import time

from text_agent_config import log, normalize_contact

# ---------------------------------------------------------------- esl


class EsIListener:
    """Event-socket listener for presence + missed calls.

    Subscribes to CHANNEL_CREATE / CHANNEL_ANSWER /
    CHANNEL_HANGUP_COMPLETE only — this service never issues commands,
    so the client is a deliberate subset of the voice agent's ESL
    machinery. Reconnects with backoff; presence degrades to
    schedule-only while disconnected."""

    def __init__(self, config, presence, on_missed_call):
        self.config = config
        self.presence = presence
        self.on_missed_call = on_missed_call
        self.stop = threading.Event()
        self.sock = None

    def _read_frame(self, file_handle):
        headers = {}
        while True:
            line = file_handle.readline()
            if not line:
                raise ConnectionError("ESL closed the connection")
            line = line.decode("utf-8", "replace").strip()
            if not line:
                break
            if ":" in line:
                key, value = line.split(":", 1)
                headers[key.strip().lower()] = value.strip()
        length = int(headers.get("content-length", "0") or 0)
        body = file_handle.read(length) if length else b""
        return (
            headers.get("content-type", ""),
            headers,
            body.decode("utf-8", "replace"),
        )

    def _send(self, payload):
        self.sock.sendall(payload.encode("utf-8"))

    def run(self):
        backoff = 5
        while not self.stop.is_set():
            try:
                self._session()
                backoff = 5
            except (ConnectionError, OSError, ValueError) as error:
                self.presence.esl_connected = False
                log(f"event socket down ({error}); retrying in {backoff}s")
                self.stop.wait(backoff)
                backoff = min(backoff * 2, 120)

    def _session(self):
        config = self.config
        self.sock = socket.create_connection((config.esl_host, config.esl_port), timeout=10)
        self.sock.settimeout(None)
        file_handle = self.sock.makefile("rb")
        content_type, _, _ = self._read_frame(file_handle)
        if content_type != "auth/request":
            raise ConnectionError(f"unexpected ESL greeting: {content_type}")
        self._send(f"auth {config.esl_password}\n\n")
        _, headers, body = self._read_frame(file_handle)
        # FreeSWITCH answers `auth` with command/reply whose +OK accepted
        # rides the Reply-Text HEADER — the body is EMPTY. Checking only
        # the body refused every login with an empty message (the lane
        # was dead from birth; found 2026-10-28) — same shape as the
        # voice agent's proven client (headers.get("reply-text", body)).
        reply = headers.get("reply-text", body)
        if "+ok" not in reply.lower():
            raise ConnectionError(f"ESL auth refused: {reply.strip()[:120]}")
        self._send("events plain CHANNEL_CREATE CHANNEL_ANSWER CHANNEL_HANGUP_COMPLETE\n\n")
        _, headers, body = self._read_frame(file_handle)
        reply = headers.get("reply-text", body)
        if "+ok" not in reply.lower():
            raise ConnectionError(f"ESL subscription refused: {reply.strip()[:120]}")
        self.presence.esl_connected = True
        log("event socket connected (presence + missed calls)")
        while not self.stop.is_set():
            self._pump_once(file_handle)

    def _pump_once(self, file_handle):
        """One read-dispatch iteration of the event loop.

        Protocol failures (EOF, socket errors, a garbled frame) MUST
        propagate: run()'s supervisor is the reconnect path with the
        backoff, and swallowing them here turns the session loop into a
        hot spin on the dead socket (2026-12-08: one FreeSWITCH restart
        left the thread burning a full core and logging ~330 lines/s
        into journald for 4 days, with presence stuck connected=True).
        Only an unexpected handler bug stays guarded: catch, count,
        continue with the next frame while /health stays green.
        """
        try:
            content_type, _, body = self._read_frame(file_handle)
            if content_type != "text/event-plain":
                return
            event = {}
            for line in body.splitlines():
                if ": " in line:
                    key, value = line.split(": ", 1)
                    event[key.strip()] = value.strip()
            self._handle(event)
        except (ConnectionError, OSError, ValueError):
            raise
        except Exception as error:  # noqa: BLE001 - deliberate listener guard
            self.presence.listener_errors += 1
            log(f"event listener iteration failed ({type(error).__name__}): {error}")

    def _handle(self, event):
        name = event.get("Event-Name", "")
        uuid = event.get("Unique-ID", "")
        if name == "CHANNEL_CREATE":
            self.presence.channel_up(uuid)
            direction = (event.get("Call-Direction") or "").lower()
            if direction == "inbound":
                self.presence.track_inbound(
                    uuid,
                    normalize_contact(event.get("Caller-Caller-ID-Number", "")),
                )
        elif name == "CHANNEL_ANSWER":
            self.presence.channel_answered(uuid)
        elif name == "CHANNEL_HANGUP_COMPLETE":
            answered = self.presence.channel_down(uuid)
            if answered is False and self.config.missed_call_enabled:
                caller = self.presence.inbound_caller(uuid)
                if caller:
                    self.on_missed_call(caller, uuid)


class Presence:
    """Presence state: busy while any channel is up, DND/vacation
    toggles persisted, owner desk activity from review-API touches."""

    def __init__(self, state):
        self.state = state
        self.esl_connected = False
        self.listener_errors = 0
        self._lock = threading.Lock()
        self._channels = {}
        self._owner_last_seen = 0.0
        self._inbound = {}

    def channel_up(self, uuid):
        with self._lock:
            self._channels[uuid] = {"answered": False}

    def track_inbound(self, uuid, caller):
        with self._lock:
            self._inbound[uuid] = caller

    def inbound_caller(self, uuid):
        with self._lock:
            return self._inbound.pop(uuid, None)

    def channel_answered(self, uuid):
        with self._lock:
            if uuid in self._channels:
                self._channels[uuid]["answered"] = True
            # An answered call will never be a missed call: drop the
            # tracking entry now instead of leaking it forever.
            self._inbound.pop(uuid, None)

    def channel_down(self, uuid):
        """Returns False when an inbound channel ended unanswered."""
        # _inbound is deliberately NOT popped here: the unanswered
        # caller is read right after this by the missed-call path
        # (inbound_caller pops it); only answered calls leak-protect
        # via channel_answered.
        with self._lock:
            entry = self._channels.pop(uuid, None)
            return bool(entry and entry.get("answered"))

    def touch_owner(self):
        with self._lock:
            self._owner_last_seen = time.time()

    def owner_at_desk(self, within=900):
        with self._lock:
            return (time.time() - self._owner_last_seen) < within

    def snapshot(self):
        with self._lock:
            busy = bool(self._channels)
        overrides = self.state.presence_overrides()
        return {
            "busy": busy,
            "dnd": bool(overrides.get("dnd")),
            "vacation": bool(overrides.get("vacation")),
            "owner_at_desk": self.owner_at_desk(),
            "esl_connected": self.esl_connected,
            "listener_errors": self.listener_errors,
        }
