"""Per-turn caller-audio capture with energy endpointing."""

import array
import math
import struct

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
