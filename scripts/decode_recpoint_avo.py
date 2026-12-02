"""Decode fixed 160-byte Opus packets from RECPOINT NOTE recordings to PCM WAV."""

import argparse
import ctypes as c
from ctypes.util import find_library
import os
from pathlib import Path
from tempfile import NamedTemporaryFile
import wave

RATE = 16000
PACKET_BYTES = 160


def decode(source, output):
    library = find_library("opus")
    if not library:
        raise RuntimeError("libopus is required")
    opus = c.CDLL(library)
    opus.opus_decoder_create.argtypes = [c.c_int32, c.c_int, c.POINTER(c.c_int)]
    opus.opus_decoder_create.restype = c.c_void_p
    opus.opus_decoder_destroy.argtypes = [c.c_void_p]
    opus.opus_decoder_destroy.restype = None
    opus.opus_decode.argtypes = [c.c_void_p, c.c_char_p, c.c_int32,
                                 c.POINTER(c.c_int16), c.c_int, c.c_int]
    opus.opus_decode.restype = c.c_int
    # 120 ms is the maximum duration of an Opus packet.
    pcm = (c.c_int16 * (RATE * 120 // 1000))()
    samples = 0
    with source.open("rb") as stream, NamedTemporaryFile(dir=output.parent) as temp:
        error = c.c_int()
        decoder = opus.opus_decoder_create(RATE, 1, c.byref(error))
        if not decoder:
            raise RuntimeError(f"Opus decoder initialization failed ({error.value})")
        try:
            with wave.open(temp, "wb") as wav:
                wav.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
                while packet := stream.read(PACKET_BYTES):
                    if len(packet) != PACKET_BYTES:
                        raise ValueError(f"Incomplete packet at byte {stream.tell() - len(packet)}")
                    count = opus.opus_decode(decoder, packet, len(packet), pcm, len(pcm), 0)
                    if count <= 0:
                        raise ValueError(f"Invalid Opus packet at byte {stream.tell() - len(packet)} ({count})")
                    wav.writeframesraw(memoryview(pcm).cast("B")[:count * 2])
                    samples += count
            if not samples:
                raise ValueError("Empty audio")
            temp.flush()
            os.link(temp.name, output)  # Publish complete output without overwriting a file.
        finally:
            opus.opus_decoder_destroy(decoder)
    return samples


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        samples = decode(args.source, args.output)
    except (OSError, RuntimeError, ValueError, wave.Error) as exc:
        parser.exit(1, f"Decode failed: {exc}\n")
    print(f"{samples} samples, {samples / RATE:.3f} seconds, mono 16-bit PCM at {RATE} Hz")
