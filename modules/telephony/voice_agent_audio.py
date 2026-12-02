"""WAV normalization for the audio FreeSWITCH plays."""

import struct

# ---------------------------------------------------------------- audio


def wav_header(num_samples, sample_rate, bits_per_sample=16, audio_format=1, channels=1):
    byte_rate = sample_rate * channels * bits_per_sample // 8
    block_align = channels * bits_per_sample // 8
    data_size = num_samples * block_align
    return (
        b"RIFF"
        + struct.pack("<I", 36 + data_size)
        + b"WAVE"
        + b"fmt "
        + struct.pack(
            "<IHHIIHH",
            16,
            audio_format,
            channels,
            sample_rate,
            byte_rate,
            block_align,
            bits_per_sample,
        )
        + b"data"
        + struct.pack("<I", data_size)
    )


def ensure_wav(data, mime, default_rate=24000):
    """Normalize an API audio payload to a WAV file FreeSWITCH can play.

    FreeSWITCH resamples on playback, so the original rate does not need
    converting; only headerless raw payloads (audio/l16, audio/mulaw)
    need a header synthesized.
    """
    if data[:4] == b"RIFF":
        return data
    mime = (mime or "").lower()
    rate = default_rate
    for part in mime.replace(";", " ").split():
        if part.startswith("rate="):
            try:
                rate = int(part.split("=", 1)[1])
            except ValueError:
                pass
    if "mulaw" in mime:
        return wav_header(len(data), 8000, bits_per_sample=8, audio_format=7) + data
    return wav_header(len(data) // 2, rate) + data
