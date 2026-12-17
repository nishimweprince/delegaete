# Synthetic audio fixtures

Run fixtures/audio/generate.sh from the checkout to render two synthetic interview tracks. It writes separate 16 kHz mono PCM16 WAV files under .build/audio-fixture. The fixture uses macOS speech synthesis and contains no recorded participant audio. For comparable latency reports, record the synthesizer, generated file checksums, and labeled endpoint offsets.

After building the native bridge, place the two verified model files described in LocalModels.swift under .build/models and run python3 fixtures/audio/check-local.py. This tests the native bridge on both synthetic tracks. It can run without microphone or screen permissions.
