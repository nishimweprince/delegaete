# Latency and soak benchmark

Use an M1 Mac with 8 GB RAM, two active audio sources, synthetic English speech with a labeled true endpoint, a fixed model, and a peer-reachable phone. Record sample count, software versions, configuration, network conditions and host-to-phone clock uncertainty.

Measure from the true end of speech to the browser’s first paint of non-whitespace answer text. Record capture framing, endpointing, finalization, retrieval, model first text, and delivery. Report warm and cold runs and image requests separately. During the 60-minute soak, count false triggers, missed questions, gaps, and queue pressure.

The targets are warmed cloud p50 ≤ 1.5 s and p95 ≤ 3 s, and local finalization p95 ≤ 1.5 s on reference hardware. These targets need measured evidence.

Use Session › Export Generation Timings after the run to export monotonic preparation, first-text, completion, and host-observed browser-paint acknowledgment durations relative to generation start. The export also includes retrieval time, provider, model, trigger, configured transcription mode, and whether the request included an image. The samples contain no transcript or answer text.

For captured sessions, `generationStartOffsetMs` and `observedBrowserPaintOffsetMs` use the same session origin as the audio frames. Turn-based asks also include `turnEndOffsetMs` from the finalized transcript. Treat that value as a transcription estimate. Convert an independently labeled speech endpoint from the Mac’s monotonic host clock by subtracting `captureOriginHostMs`, then subtract the resulting offset from `observedBrowserPaintOffsetMs`. The acknowledgment includes the return trip from the browser to the Mac, so measure clock uncertainty and network delay separately. Record warm or cold conditions alongside the exported samples.

Keep the companion in the foreground on the Answers tab and follow the latest response during timing runs. The companion reports an answer after non-whitespace content enters the visible answer pane and the browser has had a rendering opportunity. The local Chrome fixture verifies that whitespace and offscreen content leave the sample unset, then scrolls the answer into view and checks for one acknowledgment. The HTTPS loopback test verifies that the Mac records the acknowledgment after first text.

## Synthetic local baseline

Generate the two WAV fixtures and build the native bridge before running the probe. The model directory must contain the verified Whisper and Silero weights, as described in [the fixture instructions](../../fixtures/audio/README.md).

```sh
fixtures/audio/generate.sh
scripts/prepare-resources.sh
swift run --package-path packages/DelegaeteKit delegaete-platform-probe local-replay \
  .build/whisper/libDelegaeteWhisper.dylib .build/models \
  .build/audio-fixture/local.wav .build/audio-fixture/remote.wav 5
```

Use a single synthetic utterance per track. The probe feeds both streams at 20 ms intervals through the app’s local VAD, inference scheduler, and boundary logic. Its JSON report measures final transcript delivery against each fixture’s last sample above the amplitude threshold. Run 1 follows model loading. Later runs reuse the model. The endpoint is an acoustic proxy, and this path bypasses live capture, provider networking, and phone rendering.

Development baseline on an M3 Pro with 18 GB RAM and macOS 27.0.1, using five paired replays and the verified local weights:

| Track | Samples | Median | Range | Partial updates per run |
| --- | ---: | ---: | ---: | ---: |
| Local | 5 | 491 ms | 490–493 ms | 6 |
| Remote | 5 | 507 ms | 501–510 ms | 5 |

All ten tracks emitted a final transcript and a boundary without a reported gap. The local WAV SHA-256 was `d35a6ba66042a12fbc23744cd3a79511935d01b489fa0b4e4a4a7ec922004a59`. The remote WAV SHA-256 was `a0502a6c343a316e399cb45876e12bc785a5853ccf112e837ff81b13dd3ec546`. The M1 reference benchmark and cloud-to-phone latency targets remain pending.

## Continuous synthetic transcription

Run the same two WAV fixtures through one pair of transcription tracks for at least 60 minutes. The probe repeats each utterance with a silence tail, preserves monotonically increasing frame offsets and keeps both source epochs open throughout.

```sh
swift run --package-path packages/DelegaeteKit delegaete-platform-probe local-soak \
  .build/whisper/libDelegaeteWhisper.dylib .build/models \
  .build/audio-fixture/local.wav .build/audio-fixture/remote.wav 60
```

The JSON report gives the number of loops sent, loops with a final, total finals and boundaries, gap counts by reason, peak pending decode jobs, and rejected final jobs. Compare each track's loops with a final against the report's loops per track. Peak queue counts exclude the in-flight decode. Use `1` for a smoke run. This isolates the native transcription pipeline. The reference-device soak also requires live capture, question classification, generation, phone rendering, and memory observations.

A 60-second smoke run on an M3 Pro with 18 GB RAM and macOS 27.0.1 completed all 10 loops on each track. Each track emitted 10 finals and 10 boundaries with zero gaps. Peak pending final and partial queues were one job each, and no finals were rejected.
