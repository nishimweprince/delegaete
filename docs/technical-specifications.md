# Product requirements

Delegaete is a native macOS application with a live mobile browser companion for practice interviews, preparation, accessibility and interviews where AI assistance is permitted. The Mac owns capture, consent, transcription, retrieval, generation, pairing and persistence.

## Confirmed V1 requirements

- Apple Silicon only. The open-source project publishes source and a signed macOS download.

- English speech recognition and responses. Users choose cloud or on-device transcription and can enable local fallback.

- Both manual and automatic responses. The Mac operator enables automatic responses for each session.

- Install-free mobile web companion on shared Wi-Fi or a mobile hotspot with peer connectivity. The Mac hosts the entire backend.

- Explicit snapshots of an entire selected display. Users bring their own keys for external AI services.

- Session history and artifacts stay on the Mac until the user deletes them. Raw audio is transient.

## User journeys

- **Prepare.** Select a workspace, check its index, choose audio and AI providers, test the input meters and pair a phone if desired.

- **Run.** Confirm consent and start capture on the Mac. Follow labeled transcript segments on both devices, ask a typed question or generate from a remote turn, and cancel or retry a response. Automatic mode generates for eligible finalized remote turns.

- **Add a screenshot.** Capture a whole display, review it on the Mac, and explicitly attach it to a manual request.

- **Review.** Open completed or interrupted sessions on the Mac and delete them individually. The phone receives only the active session.

V1 supports one active session and up to two paired browsers per host. Additional languages, per-person diarization within calls, remote access, cloud sync, and embeddings are post-V1 candidates. Proposed release defaults are macOS 15.5 minimum, M1/8 GB reference hardware, iOS Safari and Android Chrome, and Apache-2.0 for project code. Dependency and model redistribution review is a release task.

# System architecture

Use Swift 6 and SwiftUI, ScreenCaptureKit and AVAudioEngine, GRDB and SQLite, Vision and PDFKit, and a Vapor 4 server embedded in the Mac application. Build the React and TypeScript companion with Vite, Tailwind and selected shadcn/ui components. Package static assets inside the signed app, with no Node runtime on the host. The SwiftUI view model and Vapor routes call the same session coordinator. [Vapor server documentation](https://docs.vapor.codes/advanced/server/)

```mermaid
flowchart LR
  Phone["Phone browser"] <-->|"LAN HTTPS and WSS"| Web["Vapor and React"]
  subgraph Mac["Apple Silicon Mac"]
    Web <--> Session["Session coordinator"]
    UI["SwiftUI"] <--> Session
    Audio["ScreenCaptureKit and AVAudioEngine"] --> STT["PCM, VAD and transcription"]
    Whisper["whisper.cpp"] <--> STT
    STT --> Session
    Screen["Screen snapshot and Vision OCR"] --> Session
    Folder["Profile files and PDFKit"] --> DB["GRDB, SQLite and FTS5"]
    Session <--> DB
    Session <--> LLM["LLM adapters"]
    Keys["Keychain"] --> LLM
    Keys --> STT
  end
  STT <-->|"Cloud STT"| DG["Deepgram"]
  LLM <--> Provider["Selected model endpoint"]
```

The coordinator serializes session transitions `idle → starting → active ↔ paused → ending → ended`. A persisted but unfinished session becomes `interrupted` after restart. Source health is independently `ready | degraded | unavailable`. A session may run with one healthy source or in Mac-approved manual-only mode. Pause closes capture and disables automatic dispatch. End cancels generation, drains buffered transcription for up to one second, records any discarded interval, and releases resources.

```mermaid
sequenceDiagram
  participant H as Mac host
  participant S as Capture and STT
  participant C as Coordinator
  participant D as SQLite and FTS5
  participant P as Phone
  participant L as LLM endpoint
  H->>C: Confirm consent and start capture
  C->>S: Start authorized sources
  S-->>C: Partial text revisions
  C-->>P: Interim transcript
  S-->>C: Final segments and turn boundary
  C->>D: Commit transcript and turn
  C-->>P: Publish finalized turn
  alt Eligible automatic turn
    C->>D: Commit generation and retrieve context
  else Manual ask from either device
    P->>C: Ask with command ID
    C->>D: Commit request and retrieve context
  end
  C->>L: Start streamed response
  L-->>C: Text deltas
  C-->>P: Stream text
  C->>D: Commit result or cancellation
  C-->>P: Publish terminal state
```

# Audio capture and permissions

**Remote track.** Use ScreenCaptureKit to capture audio from the selected call application using its supported content filter and audio output. Set `capturesAudio` and `excludesCurrentProcessAudio`. Verify application filtering with multi-process browser and native call clients on the target OS. Attribute all voices in the call mix to the remote track. A headset reduces local-mic pickup of the remote mix. Display selected sources and independent level meters. [ScreenCaptureKit reference](https://developer.apple.com/documentation/ScreenCaptureKit) · [Apple capture sample](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)

**Local track.** Use an AVAudioEngine input tap. Request microphone authorization with AVFoundation and describe it in `NSMicrophoneUsageDescription`. Configure the signed app’s hardened-runtime audio input entitlement. Recreate the tap and converter on device or format changes. Audio callbacks only copy fixed-size work into bounded per-track buffers.

**Permissions and consent.** Confirm participant consent and authorization for AI assistance on the Mac before each capture session. Follow macOS screen recording, microphone and local network permission flows, including `NSLocalNetworkUsageDescription`. Keep a visible capture indicator and an immediately accessible Stop action. On denial, revocation or source loss, stop the affected stream, explain how to recover, and offer remaining authorized sources or manual mode. Pause on Mac lock or sleep and require explicit Mac resume. [Apple local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)

**PCM contract.** Downstream workers convert to 16 kHz mono using 20 ms transport frames, signed PCM16 little-endian for cloud and floats for local inference. Map sample timestamps to a common monotonic session timeline. Each track carries source ID, epoch, starting sample offset and frame count. New epochs and explicit gaps represent discontinuities. Persist wall-clock start time and offsets for timeline rendering.

# Transcription and question detection

Expose `Transcriber.prepare(config)`, `start(source, epoch)`, `push(frame)`, `finish()` and an asynchronous stream of partial, final, boundary and health updates. The coordinator assigns stable segment IDs and monotonically increasing revisions. Partials remain mutable and memory-only. Store finalized segments once, ordered by start offset with stable tie-breakers.

- **Cloud.** Deepgram English streaming, one socket per source, with interim results and punctuation. Send continuous audio including silence when capturing, and use the provider’s keepalive policy during idle socket periods. Use finalized transcript spans for committed text and `speech_final` as a boundary signal. Deduplicate by source epoch and provider time range. Pass profile vocabulary only to models with compatible options. [Deepgram endpointing](https://developers.deepgram.com/docs/endpointing)

- **Local.** Silero VAD per source, 32 ms analysis windows, 200 ms pre-roll, and a verified whisper.cpp English model. Begin with quantized `base.en` on Metal. Decode overlapping voiced windows roughly every 500 ms for partials and finalize at the boundary. Limit individual decode windows to 15 seconds, preserve committed boundaries and prioritize finals across tracks. Drop stale partial jobs if inference falls behind. [whisper.cpp project](https://github.com/ggml-org/whisper.cpp)

- **Hybrid.** Persist one profile mode among `local | cloud | cloud_with_local_fallback`. In fallback mode, prewarm local inference and start on-device when the Deepgram key is absent. Switch the affected track on transient cloud loss at a new source epoch. Preserve finals, mark uncovered audio, and return to cloud on an explicit source restart when a key is available. Local STT continues offline. Generation follows its own provider settings.

Assemble contiguous segments on the remote track. Start with 350 ms of silence for endpointing, defer likely unfinished phrases for up to another 700 ms, and cap the extra wait for final text at 500 ms. Incomplete turns remain visible and ineligible for automatic generation. For complete English turns, combine question punctuation, interrogative openings and interview imperatives such as “walk me through.” Filter fillers and known low-confidence results. Deduplicate on turn ID, including on provider replay. Keep manual Ask available for any finalized turn.

Allow one active generation per session. Manual work can preempt automatic work. A second manual request receives `busy`, with the current generation ID for cancellation. While busy, hold at most the newest eligible automatic turn for three seconds. Turning off automatic mode clears that pending turn. An explicit cancel carries a generation ID so a delayed command cannot cancel a later response.

# Workspace context and retrieval

A profile points to a user-selected directory. Persist a Mac bookmark and offer reselection if it becomes stale. Use the following directory contract.

```text
workspaces/software-engineer/
  config.yaml
  system.txt
  prompts/
    behavioral.txt
    technical.txt
    response-style.txt
  context/
    resume.pdf
    job-description.md
    projects.md
  attachments/
```

Validate versioned YAML for English language, STT mode and models, vocabulary and endpointing, LLM adapter, model and response style, maximum output tokens, ordered prompt fragments and retrieval budgets. Report invalid keys, ranges and missing fragments before capture. The attachment directory is for user staging. The app indexes `context/` only and stores screenshots separately. Pin effective configuration and trusted prompt text at session start. Each generation reads one committed index revision and records its source selections.

Use FSEvents with 500 ms debounce and reconcile by relative path and SHA-256 digest. Validate file boundaries, skip symlinks and hidden files, and cap extraction at 25 MB per file and 200 PDF pages. Extract PDF text with PDFKit and parse UTF-8 Markdown and text. Surface image-only PDFs as skipped. Chunk by heading, page and paragraph into roughly 350 tokens with 60-token overlap. Replace document chunks and FTS records in one transaction and reconcile removed paths.

Query FTS5 with escaped terms, bound parameters and BM25. Scope results by profile before selecting the top passages. Deduplicate and cap results at six chunks or 1,800 tokens. Fall back to conversation context if the query finds no results or exceeds 100 ms. Preserve filename, section or page, chunk ID and digest for citation. Validate cited IDs against the request’s source set. [SQLite FTS5 reference](https://www.sqlite.org/fts5.html)

# Generation and provider adapters

Build requests from app policy, profile system prompt, configured prompt fragments and request settings in that order. Bound transcript, documents, question text, OCR and screenshots as input data. Include up to eight recent completed exchanges, the relevant transcript turns, ranked snippets and approved attachments. Reserve output capacity and trim older history and lower-ranked retrieval first. Generation can produce text and code for display. No tool execution is enabled.

```swift
protocol GenerationProvider: Sendable {
    func capabilities(for model: ModelID) async throws -> ModelCapabilities
    func listModels() async throws -> [ModelDescriptor]
    func stream(_ request: GenerationRequest) async throws
        -> AsyncThrowingStream<GenerationEvent, Error>
}
```

`GenerationRequest` carries ID, model, instructions, typed input parts, context limit and output settings. `ModelCapabilities` carries streaming, image inputs, discovery, token limits and auth mode. Unsupported discovery is a typed result and the UI accepts a model ID. Normalize events as text delta, usage, refusal and completion. Normalize errors as code, retryability, optional retry delay and redacted upstream request ID. Cancellation tears down the transport task and drops callbacks for old generation IDs or epochs. Persist a visible partial checkpoint at most once per second. Final states are `completed | cancelled | failed | interrupted`. Retry as a new explicit request because an upstream call can incur charges before a visible answer.

- **OpenAI.** Stream Responses API SSE, send supported image inputs, request `store: false` and construct bounded history locally. Display the provider’s own data handling terms during setup. [OpenAI streaming](https://developers.openai.com/api/docs/guides/streaming-responses) · [OpenAI vision](https://developers.openai.com/api/docs/guides/images-vision)

- **OpenAI-compatible.** Stream Chat Completions and optionally use `/v1/models`. Use explicit model capabilities and conservative limits where discovery lacks metadata. Require HTTPS for non-loopback endpoints and allow explicit local loopback configuration. Scope authorization headers to the configured origin.

- **On-device MLX.** When an answer provider key is absent, use the installed 4-bit Qwen2.5 1.5B Instruct model on Apple Silicon after one-time setup. Stream text from a local worker with screenshot OCR as text input. Keep the worker offline and pass input through a private pipe. Keep transcription settings independent of answer generation.

- **Other providers.** Named Azure OpenAI, Anthropic, Gemini, Groq, OpenRouter, Ollama and LM Studio adapters are later candidates. Compatible servers can qualify through the generic contract.

Users manage provider keys on the Mac. Keychain items are linked by opaque identifiers. Never serialize key material into profiles, session records, diagnostics or the companion.

# Screenshots and keyboard shortcuts

Use `SCScreenshotManager` with the selected display. If the display disappears, request reselection. Capture produces a local review item. The user chooses which previews to attach and confirms that content will be provided to the selected model. Automatic generation never consumes the attachment queue. [ScreenCaptureKit reference](https://developer.apple.com/documentation/ScreenCaptureKit)

Normalize orientation and sRGB, run English Vision OCR locally, and create preview and upload renditions on a bounded worker. Start with a 2,048 px longest edge, a 2 MiB encoded limit per image and four images per request. Show compression or legibility issues during review. Gate image forwarding on model capability. An explicit OCR-only action keeps text use available for text-only models. Image, preview and OCR data are managed with the session and individually deletable. Any existing answer stays in history until its session is deleted.

Provide rebinding and menu equivalents for Ask Latest Remote Turn, Capture Full Display, and Cancel Generation. Default candidates are `⌃⌥⌘A`, `⌃⌥⌘S` and `⌃⌥⌘K`. Use registered global hotkeys, with `RegisterEventHotKey` validated in the signed baseline build. Report collisions, release registrations on quit, and gate capture shortcuts on consent, active capture and display availability.

# Device pairing and security

## Network and browser trust

LAN sharing is opt-in. Bind Vapor to the chosen LAN interface and expose the exact origin in the Mac UI. Use HTTPS/WSS with TLS 1.2 or newer, certificate SANs matching the selected hostname or IP, no port forwarding, and no relay. IPv4 over peer-reachable Wi-Fi and hotspots is the initial supported path. Prefer a stable local hostname where it resolves, with an IP fallback and regenerated leaf certificate when the address changes. If isolation or a phone’s hotspot topology blocks the connection, show the listener address and suggest a peer-reachable hotspot or shared Wi-Fi. Mac-side capture continues independently.

The proposed default is one local CA per Mac installation. Transfer the public CA certificate over a user-controlled channel such as AirDrop or USB, compare its SHA-256 fingerprint shown on the Mac, and guide the user through native certificate trust setup. The Mac keeps the CA signing key in Keychain, issues short-lived leaves only for its current companion names and addresses, and offers trust reset and profile removal instructions. Use signed-in user access to protect keys. Support operator-supplied trusted certificates as a deployment option after the baseline trust flow works. Trust establishment is a one-time phone configuration step. Verify installation and WSS on the actual mobile browsers and hotspot topologies before locking V1 compatibility. [Apple certificate trust guidance](https://support.apple.com/en-us/102390)

## Pairing

```mermaid
sequenceDiagram
  participant M as Mac UI
  participant S as Vapor
  participant P as Phone browser
  M->>S: Issue single-use invitation
  M-->>P: Scan QR after TLS trust setup
  P->>S: Exchange fragment secret via POST
  S-->>P: Pending ticket and confirmation code
  S-->>M: Show pending browser and code
  M->>S: Approve displayed code
  P->>S: Poll with pending ticket
  S-->>P: Secure auth cookie and current session summary
  P->>S: Open WSS and send resume cursor
  S-->>P: Replay or snapshot
```

Generate 32 random bytes for the QR invitation, passing it in the fragment of `https://host:port/pair#...`. Strip the fragment after reading and send it only in a TLS POST body. Expire invitations after 120 seconds and atomically consume each on the first valid exchange. Return a short-lived random pending ticket and a display-only confirmation code. Both devices show the code and the Mac operator approves the matching browser. Issue an opaque 256-bit session cookie with `Secure; HttpOnly; SameSite=Strict; Path=/` and the `__Host-` prefix. Use an eight-hour absolute expiry or host process exit, whichever comes first. Store credential digests in memory. Revoke immediately on operator action by removing the grant and closing sockets. Scope grants to the session selected at pairing or to the next session if paired before Start. Ending that session revokes its grant.

Validate exact Host and request Origin for WS and state-changing HTTP, require expected content types, reject cross-origin requests, rate-limit by IP and grant, limit frames, and use same-origin static assets with strict CSP. Avoid browser storage for transcripts, screenshots and credentials. Set `Cache-Control: no-store` on sensitive responses. Sanitize Markdown with raw HTML and remote images disabled. Render source citations as app-controlled references. Treat the network and all text/model output as untrusted. [RFC 6455](https://datatracker.ietf.org/doc/html/rfc6455)

# HTTP and WebSocket contracts

## HTTPS API

All paths are versioned except the static shell. Responses are JSON except static assets. Pairing is the only unauthenticated API. Protected routes require a valid grant for the current live session.

- `POST /api/v1/pair/exchange` takes `{token, deviceLabel}` and returns `202 {ticket, displayCode, expiresAt}`.

- `POST /api/v1/pair/claim` takes `{ticket}` and returns `202` while pending, `200 {sessionId}` and the auth cookie on approval, or `410` when unavailable. Use bounded two-second polling. Mac approval is an in-process action.

- `GET /api/v1/session` returns authorized session metadata, capabilities and live state, or `204` while a pre-start grant awaits a session.

- `GET /api/v1/session/transcript?before=<cursor>&limit=100` returns older finalized segments, an opaque page cursor and `hasMore`. Authorization and paging are scoped to the same session.

- `POST /api/v1/unpair` revokes the current browser grant and clears the cookie.

- `GET /api/v1/ws` upgrades with subprotocol `delegaete.v1` after validating cookie, Origin and Host.

Use `{error:{code,message,retryable,retryAfterMs?}}` for errors. Apply `400` for invalid input, `401` for missing or expired credentials, `403` for insufficient scope, `410` for expired or consumed invitations or tickets, and `429` for throttling. HTTP mutation bodies are capped at 16 KiB.

## WebSocket schema

```json
{"v":1,"type":"client.hello","payload":{"sessionId":"<uuid>","afterSeq":148}}
{"v":1,"type":"ask.create","sessionId":"<uuid>","commandId":"<uuid>","payload":{"turnId":"<uuid>","text":"Explain the trade-offs"}}
{"v":1,"type":"transcript.final","sessionId":"<uuid>","seq":149,"payload":{"id":"<uuid>","turnId":"<uuid>","source":"remote","startMs":2670,"endMs":3100,"text":"How would you design it?"}}
{"v":1,"type":"generation.delta","sessionId":"<uuid>","payload":{"id":"<uuid>","utf8Offset":0,"text":"I would start"}}
```

| Direction | Event | Payload and behavior |
| - | - | - |
| Client → Mac | client.hello | Session ID and last durable sequence, or null for initial state. First frame within five seconds. |
| Client → Mac | ask.create | Optional finalized turn ID and optional text up to 4,000 characters. At least one required. Attachment use stays on the Mac. |
| Client → Mac | generation.cancel | Target generation ID. Repeated cancellation returns the current terminal status. |
| Client → Mac | session.auto.disable | Disable automatic generation and clear the pending automatic turn. |
| Mac → Client | session.snapshot | Durable cursor, session flags, transcript tail, recent answers and active answer prefix. Replaces the live projection. |
| Mac → Client | session.state / source.health | Session transition or current source health and public error code. |
| Mac → Client | transcript.partial / transcript.final / transcript.gap | Upsert a partial by segment ID and revision, commit its final form, or show an interval with missing audio. |
| Mac → Client | generation.started / generation.delta / generation.terminal | Generation ID, then offset-aligned text, then terminal status, canonical text and optional error. |
| Mac → Client | command.ack / command.error | Command ID, result or typed error such as busy, invalid turn or forbidden. |

Durable state changes receive a monotonically increasing per-session integer sequence in the same write transaction as domain records. Broadcast after commit. Keep the latest 2,000 durable events for replay. Replay and live subscription use one coordinator barrier. When replay is unavailable, send a snapshot at a known sequence and resume above it. Include the active answer prefix at the replay boundary since deltas are volatile. Browser text updates use UTF-8 offsets and request a fresh snapshot on mismatch. Confirm a terminal event by replacing the entire response with canonical text. Send WebSocket pings every 15 seconds and close stale clients after 30 seconds. Bound inbound frames at 32 KiB and outbound queue at 512 KiB per browser. Persistent slow clients reconnect and resync.

# Data model and lifecycle

Use GRDB migrations and `DatabasePool` with WAL, foreign keys and one writer. Persistent IDs are UUID text except integer FTS row IDs. Times are UTC epoch milliseconds, while capture offsets are session-relative. Default fields are non-null unless marked optional. Enforce enum and interval checks at the storage boundary.

```text
profile(id PK, name, folder_bookmark, config_json, index_revision, created_at)
session(id PK, profile_id nullable FK SET NULL, profile_name, config_snapshot,
        state, started_at, ended_at nullable, consent_confirmed_at, auto_enabled,
        last_seq, deletion_pending)
turn(id PK, session_id FK CASCADE, source, start_ms, end_ms, eligibility)
segment(id PK, session_id FK CASCADE, turn_id nullable FK SET NULL, source,
        source_epoch, start_ms, end_ms, text, confidence nullable)
audio_gap(id PK, session_id FK CASCADE, source, start_ms, end_ms, reason)
generation(id PK, session_id FK CASCADE, turn_id nullable FK SET NULL, trigger,
           question_text, provider, model, state, answer_text, failure_code nullable,
           provenance_json, usage_json nullable, started_at, ended_at nullable)
attachment(id PK, session_id FK CASCADE, image_path, preview_path, ocr_text,
           content_hash, state, created_at)
generation_attachment(generation_id FK CASCADE, attachment_id FK CASCADE,
                      PK(generation_id, attachment_id))
document(id PK, profile_id FK CASCADE, relative_path, content_hash,
         index_status, updated_at, UNIQUE(profile_id, relative_path))
chunk(rowid INTEGER PK, document_id FK CASCADE, ordinal, text, locator,
      UNIQUE(document_id, ordinal))
chunk_fts(FTS5 text, external content chunk, rowid synchronized by triggers)
session_event(session_id FK CASCADE, seq, type, body_json, PK(session_id, seq))
command_receipt(session_id FK CASCADE, client_grant_id, command_id,
                payload_digest, result_json, PK(session_id, client_grant_id, command_id))
```

Use composite session-scoped foreign keys for turn links, and enforce shared session IDs on generation attachments in the database. Index timeline reads by `(session_id, start_ms, id)`, generations by `(session_id, started_at, id)`, attachments by `(session_id, created_at, id)`, and foreign key columns. A partial unique index on `(session_id, turn_id)` for automatic generations supplies a durable duplicate guard. Insert a command receipt and its effect together, and reject the same command ID with a different payload. Commit generation start before invoking an upstream model. Record session event changes and trim the replay window transactionally. Keep session provenance after profile changes by preserving source labels and digests with each generation.

Store the DB and attachments in a user-only Application Support directory. Stage attachment files under generated IDs, atomically rename into place, and reconcile orphan files and missing-file states on startup. On user deletion, mark the ended session deletion-pending, hide it, revoke grants, discard buffers and remove its files. Cascade database deletion after file removal. Repeat pending deletions at launch. Disclose that app deletion removes the app’s copy. OS backups and already-transmitted provider data follow their own retention. Keep raw audio out of SQLite, crash logs and telemetry. Diagnostics contain sanitized error classes, durations and counters. Enable SQLite secure delete for ordinary tables and checkpoint the WAL after deletion. Document OS disk encryption and backup behavior without promising forensic erasure. A profile’s independent document index can be removed through profile management.

# Desktop and mobile interfaces

## Mac

Provide a profile picker and index diagnostics, microphone and call-source selectors, input meters, capture permission status, provider and model settings, Keychain key actions, a local-model download and validation screen, and a consent step. The live workspace shows recording state, per-track timestamps and health, transcript, streaming answer, manual input, automation toggle and attachment review. Put the QR and trust instructions in a pairing panel with per-device revoke controls. The History view provides filtering by profile and date, interrupted status, transcript and answers, and a confirmed Delete action.

## Phone

Use a single responsive live screen with connection and session status, remote/local source labels, transcript, streaming Markdown answers, and a fixed composer with Send and Cancel. Include selectable text size, light and dark themes, code highlighting and copy, labeled controls, keyboard access, and reduced-motion support. Maintain scroll position while the reader is above the tail. Keep live announcements at final segments and answer completion to avoid reading each token. Distinguish pairing required, reconnecting, host offline and input errors. A reconnected browser displays canonical state before accepting commands. Provide Mac-side generation alternatives whenever pairing is unavailable.

# Concurrency, performance and recovery

Run consent and UI on the main actor, with a session actor coordinating business state and task lifetimes. Keep capture callbacks short, and use one bounded audio worker per source, one inference scheduler, and independent bounded OCR/index workers. Keep parsing and blocking extraction off Vapor event loops. Use single-writer transactions and async reads. Batch companion deltas every 30–50 ms and coalesce partial transcript revisions. Prioritize transcript finals, state changes and terminal responses. Stop obsolete tasks on cancellation, pause or a source epoch change.

## Initial latency budgets

The **1.15-second favorable-path target** is an engineering budget for a warmed cloud STT and LLM path with short text prompts and a reachable LAN. Define the start at the true end of speech and the end at the phone’s first paint of non-whitespace assistant text.

- Audio framing and buffer 40 ms.

- End-of-turn detection 350 ms.

- Transcript finalization 200 ms.

- Context retrieval 40 ms.

- First useful model text 500 ms.

- Delivery and first paint 20 ms.

Overlapping stages can reduce elapsed time. Collect p50/p95 end-to-end and per-stage metrics with monotonic time, labeled by STT mode, model and warm/cold start. Correlate host events with browser paint acknowledgements and measure clock uncertainty separately in the test harness. Initial release goals are warm cloud-path p50 at or below 1.5 seconds and p95 at or below 3 seconds in a fixed benchmark, and local STT finalization p95 at or below 1.5 seconds after speech ends on M1/8 GB with both sources active. Record configuration, sample size and network conditions. Track incorrect automatic triggers, missed eligible questions, capture gaps, memory pressure and queue occupancy. Measure image requests separately.

## Recovery matrix

- **Phone backgrounding or dropped Wi-Fi.** Reconnect with jittered 0.5–10 second backoff. Use replay above the last committed sequence or a snapshot. Keep one pending command ID for an unacknowledged ask and resend only for the same authorized session. On an origin or network-address change, open a fresh QR.

- **Cloud STT disconnect or throttling.** Respect retry delays, reconnect with capped backoff and open a new epoch. Switch to local when fallback mode is active. Expose any gap. Local and remote sources recover independently.

- **LLM timeout, partial failure or cancellation.** Preserve emitted text, commit a terminal result and offer explicit retry. Use a 10-second first-text timeout and a 60-second inactivity timeout after streaming begins, configurable in developer settings.

- **Disk full or unavailable.** Stop accepting new captures or attachment writes after persistence fails. Make the state visible and let the Mac user recover space. Only publish durable events after successful commit.

- **App crash or Mac sleep.** On launch, close unfinished sessions and generations as interrupted, reconcile attachments and migrations, and invalidate previous pairing grants. On wake, re-evaluate capture permissions, device routes and LAN address. Resume capture from the Mac with an explicit action.

# Monorepo and release

```text
delegaete/
  README.md
  LICENSE
  NOTICE
  CONTRIBUTING.md
  SECURITY.md
  apps/
    macos/
      Delegaete.xcodeproj/
      Delegaete/{App,Features,Resources,Entitlements}/
      DelegaeteUITests/
    companion/
      src/{app,components,session,transport}/
      tests/
      package.json
      pnpm-lock.yaml
  packages/
    DelegaeteKit/
      Package.swift
      Sources/{Domain,AudioCapture,Transcription,WhisperBridge,ContextIndex,
               Screenshots,Generation,Persistence,Session,CompanionServer}/
      Tests/
  contracts/
    http/openapi.yaml
    websocket/{v1.schema.json,fixtures}/
  examples/workspaces/software-engineer/
  fixtures/{audio,documents,provider-streams}/
  scripts/{bootstrap,build,package,verify-release}.sh
  docs/{architecture,privacy,performance,releasing}/
```

Keep dependency pins in SwiftPM, Xcode and pnpm lockfiles. Generate TypeScript contract types from the checked-in schemas and validate Swift encoding against shared fixtures. Run verification locally on demand and build the web bundle before embedding it. The source release includes sample profiles and synthetic fixtures, plus instructions for acquiring and verifying model weights. Track versions and checksums in a release manifest and document each third-party license. Distribute local weights only where redistribution terms permit.

Archive arm64 with a stable bundle ID, hardened runtime and minimum necessary entitlements. Sign app and nested code with Developer ID Application, package as a DMG, submit with `notarytool`, staple the ticket and check Gatekeeper assessment on a clean supported Mac. Keep signing identities and notarization credentials in Keychain on the release Mac. Publish the DMG, checksum, tagged source and release notes. Verify that updating from a prior database preserves history and that the signed release prompts correctly for permissions. [Apple notarization guidance](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

# Test strategy and delivery milestones

## Verification

- **Unit.** Test PCM conversion and timestamp mapping, VAD boundaries, cloud event deduplication, local partial revision rules, question classification, cancellation races, prompt precedence and token budgets, profile validation, FTS escaping and scoping, capability selection, and event codec round trips.

- **Integration.** Use synthetic dual-track audio and replayable SSE/WS provider fixtures. Exercise fallback gaps, duplicate commands, revoked grants, invalid Origin, expired invitations, cursor rollover and snapshot recovery. Test failed attachment writes, history deletion recovery and database migration from the previous release. Simulate disk-full and crash-after-commit cases.

- **End to end.** Run the signed Mac build and real Safari and Chrome phones over shared Wi-Fi and a compatible hotspot. Verify initial trust and QR pairing, consent and permission denial, host and mobile asks, two-track transcript display, automatic question response, cancellation, screenshot preview and explicit submission, reconnect with no duplicate generation, and history cleanup. Include provider smoke tests with separately administered keys. Run accessibility and 60-minute concurrency tests on reference hardware.

## Milestones and exit criteria

1. **Platform spike.** Validate authorized call-app filtering, separate mic and remote tracks, full-display screenshot, signed global hotkeys and clean-device HTTPS/WSS pairing. Resolve physical phone and hotspot compatibility before building the full UI.

2. **Live transcript.** Ship per-source capture, visible consent controls, both STT engines and fallbacks. Replayed dual-track fixtures show stable labels and gaps, including denied permissions and reroutes.

3. **Context and generation.** Ship profile indexing, both adapters, automatic and manual dispatch, streaming and cancellation, and screenshot review. Acceptance requires deterministic duplicate suppression, scoped retrieval and confirmed image transmission.

4. **Companion and persistence.** Ship QR approval, browser controls, replay, session history and manual deletion. Acceptance requires replay of disconnect and revocation cases, clean restart migration and confirmed removal of managed session files.

5. **Release.** Pass the device matrix, accessibility checks and performance benchmarks, publish their measured results and obtain successful signing, notarization and Gatekeeper checks. Close license and source build checks and verify the application installs on a clean reference Mac.

V1 acceptance requires passing each exit criterion and documenting the supported phone, network, model and OS combinations. The compatibility and latency numbers above are targets for implementation validation.
