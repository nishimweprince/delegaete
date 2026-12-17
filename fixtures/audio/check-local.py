"""Decode the two synthetic fixtures through the built native library."""
import ctypes
import hashlib
from pathlib import Path
import struct
import wave

root = Path(".build")
models = root / "models"
expected = {
    "ggml-base.en-q5_1.bin": "4baf70dd0d7c4247ba2b81fafd9c01005ac77c2f9ef064e00dcf195d0e2fdd2f",
    "ggml-silero-v6.2.0.bin": "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987",
}
for name, digest in expected.items():
    with (models / name).open("rb") as model_file:
        checksum = hashlib.sha256()
        for block in iter(lambda: model_file.read(1024 * 1024), b""):
            checksum.update(block)
    if checksum.hexdigest() != digest:
        raise ValueError(f"Model digest did not match: {name}")

library = ctypes.CDLL(str((root / "whisper/libDelegaeteWhisper.dylib").resolve()))
for name in ("delegaete_whisper_open", "delegaete_vad_open"):
    function = getattr(library, name)
    function.argtypes = [ctypes.c_char_p]
    function.restype = ctypes.c_void_p
for name in ("delegaete_whisper_close", "delegaete_vad_close"):
    function = getattr(library, name)
    function.argtypes = [ctypes.c_void_p]
    function.restype = None
decode = library.delegaete_whisper_decode
decode.argtypes = [
    ctypes.c_void_p, ctypes.POINTER(ctypes.c_float), ctypes.c_int,
    ctypes.c_char_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
]
vad = library.delegaete_vad_probability
vad.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_float), ctypes.c_int]
vad.restype = ctypes.c_float

whisper = library.delegaete_whisper_open(bytes(models / "ggml-base.en-q5_1.bin"))
silero = library.delegaete_vad_open(bytes(models / "ggml-silero-v6.2.0.bin"))
if not whisper or not silero:
    raise RuntimeError("The native library could not load the verified models.")
try:
    for source, word in (("remote", "retries"), ("local", "guarantees")):
        with wave.open(str(root / f"audio-fixture/{source}.wav"), "rb") as source_file:
            if (source_file.getframerate(), source_file.getsampwidth(), source_file.getnchannels()) != (16000, 2, 1):
                raise ValueError(f"Unexpected PCM format for {source}.")
            raw = source_file.readframes(source_file.getnframes())
        audio = [value / 32768 for (value,) in struct.iter_unpack("<h", raw)]
        probabilities = (
            vad(silero, (ctypes.c_float * 4096)(*audio[offset:offset + 4096]), 4096)
            for offset in range(0, len(audio) - 4096, 512)
        )
        if max(probabilities, default=0) <= 0.5:
            raise RuntimeError(f"Silero did not detect speech for {source}.")
        buffer = ctypes.create_string_buffer(16384)
        start, end = ctypes.c_int(), ctypes.c_int()
        count = decode(whisper, (ctypes.c_float * len(audio))(*audio), len(audio), buffer,
                       len(buffer), ctypes.byref(start), ctypes.byref(end))
        text = buffer.value.decode("utf-8")
        if count <= 0 or start.value > end.value or word not in text.lower():
            raise RuntimeError(f"Unexpected Whisper result for {source}: {text!r}.")
        print(f"{source}: Silero detected speech and Whisper decoded {text.strip()!r}")
finally:
    library.delegaete_vad_close(silero)
    library.delegaete_whisper_close(whisper)
