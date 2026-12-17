# Implementation

SwiftUI and Vapor call the same session actor. It owns session transitions, the active generation, command receipts, and the replay-to-live handoff. SQLite commits domain records and durable events together. Browser state is rebuilt from a snapshot or replay and uses byte offsets for volatile answer text.

AVAudioEngine captures the selected input. ScreenCaptureKit captures audio for the selected call application. Each source has an independent, bounded PCM path. The transcription pipeline records discontinuities and switches engines at a new epoch. The native Whisper and Silero bridge is built for arm64 and supports Metal speech decoding. Model weights are verified before loading and downloaded separately from the app.

Workspaces use folder bookmarks. FSEvents trigger debounced scans of the context directory. GRDB transactions replace changed chunks and FTS records together. Generation snapshots record the revision and the selected source identifiers and digests.

The companion bundle is built with Vite and embedded as static resources. Vapor binds to an explicitly selected IPv4 interface and requires TLS. Pairing requires a single-use invite, a matching code approved on the Mac, and a session-scoped browser grant.
