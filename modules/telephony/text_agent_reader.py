"""Tail of the webhook JSONL log the bridge writes."""

import hashlib
import json
import os
import threading

from text_agent_config import log

# ---------------------------------------------------------------- reader


class JsonlTailer:
    """Tail the receiver's inbound.jsonl with offset resume.

    The receiver appends forever and logrotate uses copytruncate, so
    rotation detection needs three guards: size shrink (the plain
    copytruncate case), inode change (logrotate move/create), and the
    mid-line-seek case — a busy night can truncate AND refill the file
    past the old offset, where the first line read at the stale offset
    fails to parse. On any suspicion the tailer re-reads from the top;
    the id dedupe absorbs the overlap. The tiny loss window is the
    accepted copytruncate trade (same contract as the receiver's own
    rotation note)."""

    def __init__(self, path, state, on_event, poll_seconds=2.0):
        self.path = path
        self.state = state
        self.on_event = on_event
        self.poll_seconds = poll_seconds
        self.seen = set(state.tailer_state()["seen"])
        self.stop = threading.Event()

    def _dispatch(self, raw_line):
        try:
            event = json.loads(raw_line)
        except ValueError:
            log(f"skipping unparseable JSONL line: {raw_line.strip()[:120]!r}")
            return False
        if not isinstance(event, dict):
            return False
        identity = (
            event.get("id")
            or event.get("data", {}).get("id")
            or hashlib.sha1(raw_line.encode("utf-8", "replace"), usedforsecurity=False).hexdigest()
        )
        if identity in self.seen:
            return True
        self.seen.add(identity)
        if len(self.seen) > 5000:
            self.seen = set(list(self.seen)[-2500:])
        try:
            self.on_event(event)
        except Exception as error:  # noqa: BLE001 - deliberate reader guard
            # One bad event never kills the reader.
            log(f"event handler error: {error}")
        return True

    def _read_pass(self, offset):
        """Read from offset; returns (new_offset, clean_start)."""
        with open(self.path, encoding="utf-8", errors="replace") as handle:
            handle.seek(offset)
            first = True
            for line in handle:
                if first:
                    first = False
                    if offset > 0:
                        try:
                            json.loads(line)
                        except ValueError:
                            if line.strip():
                                # Seeking into the middle of a line:
                                # rotation hid behind a refill — signal.
                                return offset, False
                self._dispatch(line)
            offset = handle.tell()
        return offset, True

    def poll_once(self):
        bookkeeping = self.state.tailer_state()
        offset = bookkeeping["offset"]
        inode = bookkeeping.get("inode")
        if not os.path.exists(self.path):
            return 0
        try:
            stat = os.stat(self.path)
        except OSError:
            return offset
        if inode is not None and stat.st_ino != inode:
            offset = 0  # logrotate replaced the file
        if stat.st_size < offset:
            offset = 0  # copytruncate shrank it
        try:
            new_offset, clean = self._read_pass(offset)
            if not clean and offset > 0:
                # Mid-line seek: re-read from the top, dedupe absorbs it.
                new_offset, _ = self._read_pass(0)
            offset = new_offset
        except OSError as error:
            log(f"webhook log read failed: {error}")
            return offset
        seen_snapshot = sorted(self.seen)[-500:]
        bookkeeping_seen = sorted(bookkeeping.get("seen", []))
        # A poll that read nothing new must not rewrite the state file
        # every 2 seconds: write only when offset, seen set or inode
        # actually changed.
        if (
            offset != bookkeeping["offset"]
            or seen_snapshot != bookkeeping_seen
            or stat.st_ino != bookkeeping.get("inode")
        ):
            self.state.save_tailer_state(offset, seen_snapshot, stat.st_ino)
        return offset

    def run(self):
        log(f"tailing {self.path}")
        while not self.stop.is_set():
            try:
                self.poll_once()
            except Exception as error:  # noqa: BLE001 - deliberate tailer guard
                # The reader survives anything a malformed log can throw.
                log(f"tailer error: {error}")
            self.stop.wait(self.poll_seconds)
