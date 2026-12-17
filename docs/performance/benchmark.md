# Latency and soak benchmark

Use an M1 Mac with 8 GB RAM, two active audio sources, synthetic English speech with a labeled true endpoint, a fixed model, and a peer-reachable phone. Record sample count, software versions, configuration, network conditions and host-to-phone clock uncertainty.

Measure from the true end of speech to the browser’s first paint of non-whitespace answer text. Record capture framing, endpointing, finalization, retrieval, model first text, and delivery. Report warm and cold runs and image requests separately. During the 60-minute soak, count false triggers, missed questions, gaps, and queue pressure.

The targets are warmed cloud p50 ≤ 1.5 s and p95 ≤ 3 s, and local finalization p95 ≤ 1.5 s on reference hardware. These targets need measured evidence.

Use Session › Export Generation Timings after the run to export monotonic preparation, first-text, completion, and host-observed browser-paint acknowledgment durations. These are relative to generation start and contain no transcript or answer text. Use separately labeled audio and endpoint observations to measure the earlier stages. The paint acknowledgment includes the browser-to-Mac return trip.
