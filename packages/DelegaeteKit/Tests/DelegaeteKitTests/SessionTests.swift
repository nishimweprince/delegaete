import Darwin
import Domain
import Foundation
import GRDB
import Generation
import os
import Persistence
import Session
import Testing

struct FixtureProvider: GenerationProvider {
    var text = "A fixture response."

    func capabilities(for model: ModelID) -> ModelCapabilities { ModelCapabilities() }
    func listModels() -> [ModelDescriptor] { [] }
    func stream(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.textDelta(text))
            continuation.yield(.completion)
            continuation.finish()
        }
    }
}

@Test func citationsUsePinnedSourcesAcrossReplaySnapshotAndHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let text = "Start here [source:doc:3]. Repeat [source:doc:3]. Ignore [source:unselected:0]."
    let session = try await coordinator.begin(.init(profileName: "Citations", configuration: "{}", consent: true,
                                                    automatic: false, manualOnly: true, provider: "fixture", model: "fixture"),
                                              provider: FixtureProvider(text: text)) { input in
        PreparedGeneration(
            request: GenerationRequest(id: input.generationId, model: "fixture", instructions: [],
                                       input: [.text(input.question)], contextLimit: 8192, maxOutputTokens: 100,
                                       includedSourceIDs: ["doc:3"]),
            provenance: .object(["sources": .array([
                .object(["id": .string("doc:3"), "filename": .string("notes.md"),
                         "locator": .string("Retries"), "digest": .string("fixture-digest")]),
            ])])
        )
    }
    try await coordinator.transition(.active, sessionId: session)
    _ = try await coordinator.ask(.init(text: "What should I read?"), sessionId: session)
    try await waitUntil { try await !coordinator.answers(sessionId: session).isEmpty }
    let replay = try await coordinator.subscribe(sessionId: session, afterSeq: 2)
    let terminal = try #require(replay.initial.last { $0.type == "generation.terminal" }).payload.decode(GenerationResult.self)
    #expect(terminal.text.contains("[source:doc:3]"))
    #expect(!terminal.text.contains("unselected"))
    #expect(terminal.citations?.map(\.id) == ["doc:3"])
    #expect(terminal.citations?.first?.filename == "notes.md")
    #expect(terminal.citations?.first?.locator == "Retries")

    let snapshot = try await coordinator.subscribe(sessionId: session)
    struct Snapshot: Decodable { let answers: [GenerationResult] }
    let visible = try #require(snapshot.initial.first).payload.decode(Snapshot.self)
    #expect(visible.answers.first?.citations == terminal.citations)
    try await coordinator.transition(.ending, sessionId: session)
    try await coordinator.transition(.ended, sessionId: session)
    let reopened = SessionCoordinator(store: try SessionStore(directory: directory))
    #expect(try await reopened.answers(sessionId: session).first?.citations == terminal.citations)
}

@Test func pausedSessionPublishesSourceRecoveryAndAcceptsTypedQuestions() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let coordinator = SessionCoordinator(store: try SessionStore(directory: directory))
    let id = try await coordinator.begin(.init(profileName: "Capture recovery", configuration: "{}", consent: true,
                                               automatic: false, manualOnly: false, provider: "fixture", model: "fixture"),
                                         provider: FixtureProvider()) { input in
        PreparedGeneration(request: GenerationRequest(id: input.generationId, model: "fixture", instructions: [],
                                                       input: [.text(input.question)], contextLimit: 8192, maxOutputTokens: 100))
    }
    try await coordinator.transition(.active, sessionId: id)
    #expect(try await coordinator.pauseCaptureForSystem()?.state == .paused)
    #expect(try await coordinator.pauseCaptureForSystem()?.state == .paused)
    await coordinator.receive(.health(.remote, .unavailable, code: "source_missing"), sessionId: id)
    await coordinator.receive(.health(.local, .ready, code: nil), sessionId: id)
    let stray = TranscriptSegment(id: UUID(), turnId: nil, source: .local, sourceEpoch: UUID(),
                                  startMs: 0, endMs: 20, text: "Audio received while paused")
    await coordinator.receive(.final(stray), sessionId: id)
    let status = try #require(await coordinator.status())
    #expect(status.state == .paused)
    #expect(status.sources == ["remote": .unavailable, "local": .ready])
    #expect(try await coordinator.transcript(sessionId: id, before: nil).segments.isEmpty)
    let replay = try await coordinator.subscribe(sessionId: id, afterSeq: 3).initial
    #expect(replay.map(\.type) == ["source.health", "source.health"])
    #expect(replay.first?.payload == .object(["source": .string("remote"), "health": .string("unavailable"),
                                             "code": .string("source_missing")]))
    await coordinator.receive(.health(.remote, .unavailable, code: "capture_disabled"), sessionId: id)
    #expect(await coordinator.status()?.sources == ["local": .ready])
    let request = try await coordinator.ask(.init(text: "Can I keep using typed questions?"), sessionId: id)
    let generation = try #require(request.generationId)
    try await waitUntil { try await coordinator.answers(sessionId: id).contains { $0.id == generation && $0.state == .completed } }
    #expect(await coordinator.status()?.state == .paused)
    try await coordinator.transition(.active, sessionId: id)
    #expect(await coordinator.status()?.state == .active)
}

@Test func commandReceiptAndHistoryRecovery() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let id = try await coordinator.begin(SessionStart(profileName: "Synthetic", configuration: "{}", consent: true,
                                                      automatic: false, manualOnly: true, provider: "fixture", model: "fixture"),
                                         provider: FixtureProvider()) { input in
        PreparedGeneration(request: GenerationRequest(id: input.generationId, model: "fixture", instructions: [],
                                                       input: [.text(input.question)], contextLimit: 8192, maxOutputTokens: 100))
    }
    try await coordinator.transition(.active, sessionId: id)
    let command = CommandContext(grantId: UUID(), commandId: UUID())
    let question = AskInput(text: "How would you handle retries?")
    let initial = try await coordinator.ask(question, sessionId: id, command: command)
    let replay = try await coordinator.ask(question, sessionId: id, command: command)
    #expect(initial.generationId != nil)
    #expect(initial.generationId == replay.generationId)
    await #expect(throws: ServiceError.self) {
        _ = try await coordinator.ask(AskInput(text: "Different question"), sessionId: id, command: command)
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    var answers = try await coordinator.answers(sessionId: id)
    while answers.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(15))
        answers = try await coordinator.answers(sessionId: id)
    }
    #expect(answers.count == 1)
    #expect(answers.first?.text == "A fixture response.")
    let subscription = try await coordinator.subscribe(sessionId: id, afterSeq: 2)
    #expect(subscription.initial.map(\.type) == ["generation.started", "generation.terminal"])
    try await store.recover()
    #expect(try await store.history().first?.state == .interrupted)
    try await store.deleteSession(id)
    #expect(try await store.history().isEmpty)
}

@Test func attachmentApprovalAndInterruptedDeletion() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let id = try await coordinator.begin(SessionStart(profileName: "Synthetic", configuration: "{}", consent: true,
                                                      automatic: false, manualOnly: true, provider: "", model: ""))
    try await coordinator.transition(.active, sessionId: id)
    let attachments = AttachmentStore(store: store)
    let row = try await attachments.insert(sessionId: id, image: Data([1, 2, 3]), preview: Data([4]), ocr: "Synthetic")
    #expect(row.state == "review")
    try await attachments.approve(row.id, sessionId: id, ocrOnly: true)
    #expect(try await attachments.load(row.id, sessionId: id).record.state == "ready_ocr")
    let folder = store.attachmentDirectory.appending(path: id.uuidString)
    #expect(FileManager.default.fileExists(atPath: folder.path))
    try await coordinator.transition(.ending, sessionId: id)
    try await coordinator.transition(.ended, sessionId: id)
    try await store.database.write { db in
        try db.execute(sql: "UPDATE session SET deletion_pending = 1 WHERE id = ?", arguments: [id.uuidString])
    }
    #expect(try await store.history().isEmpty)
    let reopened = try SessionStore(directory: directory)
    try await reopened.recover()
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(try await AttachmentStore(store: reopened).records(sessionId: id).isEmpty)
    let remaining = try await reopened.database.read { db in
        try Int.fetchOne(db, sql: "SELECT count(*) FROM session WHERE id = ?", arguments: [id.uuidString])
    }
    #expect(remaining == 0)
}

@Test func deletingSavedScreenshotUsesItsOwnSessionWhileAnotherIsLive() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let config = SessionStart(profileName: "Synthetic", configuration: "{}", consent: true,
                              automatic: false, manualOnly: true, provider: "", model: "")
    let attachments = AttachmentStore(store: store)
    let old = try await coordinator.begin(config)
    try await coordinator.transition(.active, sessionId: old)
    let saved = try await attachments.insert(sessionId: old, image: Data([1]), preview: Data([2]), ocr: "History")
    try await coordinator.transition(.ending, sessionId: old)
    try await coordinator.transition(.ended, sessionId: old)
    let live = try await coordinator.begin(config)
    try await coordinator.transition(.active, sessionId: live)
    let current = try await attachments.insert(sessionId: live, image: Data([3]), preview: Data([4]), ocr: "Live")
    let oldFolder = store.attachmentDirectory.appending(path: old.uuidString)
    let liveFolder = store.attachmentDirectory.appending(path: live.uuidString)
    let unrelated = liveFolder.appending(path: "\(saved.id.uuidString).jpg")
    try Data([5]).write(to: unrelated)

    try await attachments.delete(saved.id, sessionId: live)
    #expect(files.fileExists(atPath: unrelated.path))
    #expect(try await attachments.records(sessionId: old).map(\.id) == [saved.id])
    try await attachments.delete(saved.id, sessionId: saved.sessionId)
    #expect(try files.contentsOfDirectory(atPath: oldFolder.path).isEmpty)
    #expect(try await attachments.records(sessionId: old).isEmpty)
    #expect(try await attachments.load(current.id, sessionId: live).preview == Data([4]))
}

@Test func failedAttachmentWritesLeaveNoFilesOrReviewRecord() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let session = try await coordinator.begin(.init(profileName: "Attachments", configuration: "{}", consent: true,
                                                    automatic: false, manualOnly: true, provider: "", model: ""))
    try await coordinator.transition(.active, sessionId: session)
    let attachments = AttachmentStore(store: store)
    let folder = store.attachmentDirectory.appending(path: session.uuidString)
    let image = Data([1, 2, 3])
    let preview = Data([4, 5])

    // Prevent creation of the session folder without relying on host filesystem permissions.
    try Data().write(to: folder)
    await #expect(throws: CocoaError.self) {
        _ = try await attachments.insert(sessionId: session, image: image, preview: preview, ocr: "Synthetic")
    }
    #expect(try await attachments.records(sessionId: session).isEmpty)
    try files.removeItem(at: folder)

    // Reject the insert after both atomic file writes have completed.
    try await store.database.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fixture_reject_attachment BEFORE INSERT ON attachment
            BEGIN SELECT RAISE(ABORT, 'fixture rejected attachment'); END
            """)
    }
    await #expect(throws: DatabaseError.self) {
        _ = try await attachments.insert(sessionId: session, image: image, preview: preview, ocr: "Synthetic")
    }
    #expect(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
    #expect(try await attachments.records(sessionId: session).isEmpty)

    try await store.database.write { db in try db.execute(sql: "DROP TRIGGER fixture_reject_attachment") }
    let saved = try await attachments.insert(sessionId: session, image: image, preview: preview, ocr: "Synthetic")
    let content = try await attachments.load(saved.id, sessionId: session)
    #expect(content.record.state == "review")
    #expect(content.image == image)
    #expect(content.preview == preview)
    #expect(try await attachments.records(sessionId: session).map(\.id) == [saved.id])
}

@Test func startupReconcilesMissingAndOrphanedAttachmentFiles() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let session = try await coordinator.begin(.init(profileName: "Attachments", configuration: "{}", consent: true,
                                                    automatic: false, manualOnly: true, provider: "", model: ""))
    try await coordinator.transition(.active, sessionId: session)
    let attachments = AttachmentStore(store: store)
    let healthy = try await attachments.insert(sessionId: session, image: Data([1]), preview: Data([2]), ocr: "Healthy")
    let incomplete = try await attachments.insert(sessionId: session, image: Data([3]), preview: Data([4]), ocr: "Incomplete")
    let folder = store.attachmentDirectory.appending(path: session.uuidString)
    let orphan = folder.appending(path: "\(UUID().uuidString).jpg")
    try Data([5]).write(to: orphan)
    try files.removeItem(at: folder.appending(path: "\(incomplete.id.uuidString)-preview.jpg"))

    let reopened = try SessionStore(directory: directory)
    try await reopened.recover()
    let restored = AttachmentStore(store: reopened)
    let records = try await restored.records(sessionId: session)
    #expect(records.first(where: { $0.id == incomplete.id })?.state == "missing")
    await #expect(throws: ServiceError.self) {
        _ = try await restored.load(incomplete.id, sessionId: session)
    }
    #expect(!files.fileExists(atPath: orphan.path))
    #expect(try await restored.load(healthy.id, sessionId: session).preview == Data([2]))
}

@Test(.timeLimit(.minutes(1)))
func abruptWriterExitPreservesCommittedCheckpointAndRollsBackOpenTransaction() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let (session, generation) = try await seedInterruptedGeneration(in: directory)

    let writer = Process()
    let input = Pipe()
    writer.executableURL = URL(filePath: "/usr/bin/sqlite3")
    writer.currentDirectoryURL = directory
    writer.arguments = ["-batch", "-bail", "Delegaete.sqlite"]
    writer.standardInput = input
    writer.standardOutput = FileHandle.nullDevice
    let ready = directory.appending(path: "writer-ready")
    try writer.run()
    defer {
        if writer.isRunning { _ = kill(writer.processIdentifier, SIGKILL) }
        writer.waitUntilExit()
    }
    let sql = """
        PRAGMA wal_autocheckpoint = 0;
        BEGIN IMMEDIATE;
        UPDATE generation SET answer_text = 'Committed checkpoint' WHERE id = '\(generation.uuidString)';
        COMMIT;
        BEGIN IMMEDIATE;
        UPDATE generation SET answer_text = 'Uncommitted text' WHERE id = '\(generation.uuidString)';
        .output writer-ready
        SELECT answer_text FROM generation WHERE id = '\(generation.uuidString)';
        .output stdout

        """
    let sink = input.fileHandleForWriting
    try sink.write(contentsOf: Data(sql.utf8))
    try await waitUntil { (try? String(contentsOf: ready, encoding: .utf8)) == "Uncommitted text\n" }
    try #require(writer.isRunning)
    try #require(kill(writer.processIdentifier, SIGKILL) == 0)
    try sink.close()
    writer.waitUntilExit()
    #expect(writer.terminationReason == .uncaughtSignal)
    #expect(writer.terminationStatus == SIGKILL)
    let wal = directory.appending(path: "Delegaete.sqlite-wal")
    let walSize = try #require(wal.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    #expect(walSize > 32)

    let reopened = try SessionStore(directory: directory)
    try await reopened.recover()
    let history = try await reopened.history()
    let recoveredSession = try #require(history.first)
    #expect(history.count == 1)
    #expect(recoveredSession.id == session.uuidString)
    #expect(recoveredSession.state == .interrupted)
    #expect(!recoveredSession.autoEnabled)
    #expect(recoveredSession.endedAt != nil)
    let results = try await SessionCoordinator(store: reopened).answers(sessionId: session)
    let result = try #require(results.first)
    #expect(results.count == 1)
    #expect(result.id == generation)
    #expect(result.state == .interrupted)
    #expect(result.text == "Committed checkpoint")
    try await reopened.recover()
    #expect(try await reopened.history().first?.endedAt == recoveredSession.endedAt)
}

private func seedInterruptedGeneration(in directory: URL) async throws -> (UUID, UUID) {
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let session = try await coordinator.begin(.init(profileName: "Synthetic", configuration: "{}", consent: true,
                                                    automatic: false, manualOnly: true, provider: "fixture", model: "fixture"))
    try await coordinator.transition(.active, sessionId: session)
    let generation = UUID()
    try await store.database.write { db in
        try db.execute(sql: "UPDATE session SET auto_enabled = 1 WHERE id = ?", arguments: [session.uuidString])
        try db.execute(sql: """
            INSERT INTO generation(id,session_id,trigger,question_text,provider,model,state,answer_text,provenance_json,started_at)
            VALUES (?,?,'manual','Fixture question','fixture','fixture','running','','{}',?)
            """, arguments: [generation.uuidString, session.uuidString, SessionStore.timestamp()])
    }
    return (session, generation)
}

@Test func dualTrackReplayDoesNotRepeatAutomaticDispatch() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let captureOffset = OSAllocatedUnfairLock(initialState: Int64(2170))
    let clock = SessionCoordinator.CaptureTiming(mode: .local, originHostMs: 40000) {
        captureOffset.withLock { $0 }
    }
    let id = try await coordinator.begin(SessionStart(profileName: "Replay", configuration: "{}", consent: true,
                                                      automatic: true, manualOnly: false, provider: "fixture", model: "fixture"),
                                         provider: FixtureProvider(), captureTiming: clock) { input in
        PreparedGeneration(request: GenerationRequest(id: input.generationId, model: "fixture", instructions: [],
                                                       input: [.text(input.question)], contextLimit: 8192, maxOutputTokens: 100),
                           retrievalMs: 12)
    }
    try await coordinator.transition(.active, sessionId: id)
    let remoteEpoch = UUID()
    let localEpoch = UUID()
    let local = TranscriptSegment(id: UUID(), turnId: nil, source: .local, sourceEpoch: localEpoch,
                                  startMs: 120, endMs: 810, text: "I am ready.")
    let remote = TranscriptSegment(id: UUID(), turnId: nil, source: .remote, sourceEpoch: remoteEpoch,
                                   startMs: 900, endMs: 1780, text: "How would you handle retries?")
    await coordinator.receive(.final(local), sessionId: id)
    await coordinator.receive(.final(remote), sessionId: id)
    await coordinator.receive(.boundary(.remote, epoch: remoteEpoch, endMs: 1780), sessionId: id)
    let firstTurn = try await coordinator.latestTurn(sessionId: id)
    #expect(firstTurn != nil)
    await coordinator.receive(.final(remote), sessionId: id)
    await coordinator.receive(.boundary(.remote, epoch: remoteEpoch, endMs: 1780), sessionId: id)
    #expect(try await coordinator.latestTurn(sessionId: id) == firstTurn)

    let feed = try await coordinator.transcript(sessionId: id, before: nil)
    #expect(feed.segments.map(\.source) == [.local, .remote])
    #expect(feed.segments.last?.turnId == firstTurn)
    let replay = try await coordinator.subscribe(sessionId: id, afterSeq: 0)
    #expect(replay.initial.filter { $0.type == "generation.started" }.count == 1)
    #expect(replay.initial.filter { $0.type == "transcript.final" }.count == 2)

    try await waitUntil { await coordinator.generationTimings().first?.firstTextMs != nil }
    let sample = try #require(await coordinator.generationTimings().first)
    #expect(sample.provider == "fixture")
    #expect(sample.trigger == "automatic")
    #expect(sample.transcriptionMode == .local)
    #expect(sample.captureOriginHostMs == 40000)
    #expect(sample.turnEndOffsetMs == 1780)
    #expect(sample.generationStartOffsetMs == 2170)
    #expect(sample.retrievalMs == 12)
    #expect(sample.includesImage == false)
    #expect(sample.observedBrowserPaintOffsetMs == nil)
    captureOffset.withLock { $0 = 2510 }
    await coordinator.reportBrowserPaint(generationID: sample.id, sessionID: UUID())
    #expect(await coordinator.generationTimings().first?.observedBrowserPaintOffsetMs == nil)
    await coordinator.reportBrowserPaint(generationID: sample.id, sessionID: id)
    captureOffset.withLock { $0 = 2600 }
    await coordinator.reportBrowserPaint(generationID: sample.id, sessionID: id)
    #expect(await coordinator.generationTimings().first?.observedBrowserPaintOffsetMs == 2510)
}

@Test func gapSurvivesCanonicalResync() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let id = try await coordinator.begin(SessionStart(profileName: "Gap", configuration: "{}", consent: true,
                                                       automatic: false, manualOnly: true, provider: "", model: ""))
    try await coordinator.transition(.active, sessionId: id)
    try await coordinator.recordGap(.remote, startMs: 1000, endMs: 1800, reason: "source_reroute", sessionId: id)
    let replay = try await coordinator.subscribe(sessionId: id, afterSeq: 2)
    let event = try #require(replay.initial.first)
    #expect(event.type == "transcript.gap")
    guard case .object(let gap) = event.payload else {
        Issue.record("Expected an audio gap payload")
        return
    }
    #expect(gap["id"] != nil)
    try await store.database.write { db in
        try db.execute(sql: "DELETE FROM session_event WHERE session_id = ?", arguments: [id.uuidString])
        try db.execute(sql: "UPDATE session SET last_seq = 2004 WHERE id = ?", arguments: [id.uuidString])
    }
    let resync = try await coordinator.subscribe(sessionId: id, afterSeq: 3)
    let snapshot = try #require(resync.initial.first)
    #expect(snapshot.type == "session.snapshot")
    #expect(snapshot.seq == 2004)
    guard case .object(let payload) = snapshot.payload else {
        Issue.record("Expected a snapshot payload")
        return
    }
    #expect(payload["gaps"] == .array([event.payload]))
    let expected = try event.payload.decode(AudioGap.self)
    try await coordinator.transition(.ending, sessionId: id)
    try await coordinator.transition(.ended, sessionId: id)
    let reopened = SessionCoordinator(store: try SessionStore(directory: directory))
    #expect(try await reopened.historicalAudioGaps(sessionId: id) == [expected])
    #expect(try await reopened.historicalAudioGaps(sessionId: UUID()).isEmpty)
}

private actor ControlledProvider: GenerationProvider {
    private var ids: [UUID] = []
    private var streams: [UUID: AsyncThrowingStream<GenerationEvent, Error>.Continuation] = [:]
    private var stopped: Set<UUID> = []

    func capabilities(for model: ModelID) -> ModelCapabilities { ModelCapabilities() }
    func listModels() -> [ModelDescriptor] { [] }
    func stream(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let (events, continuation) = AsyncThrowingStream<GenerationEvent, Error>.makeStream()
        ids.append(request.id)
        streams[request.id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.finish(request.id) } }
        return events
    }

    private func finish(_ id: UUID) { stopped.insert(id) }
    func requests() -> [UUID] { ids }
    func terminated(_ id: UUID) -> Bool { stopped.contains(id) }
    func emit(_ event: GenerationEvent, id: UUID) { streams[id]?.yield(event) }
    func close() {
        for continuation in streams.values { continuation.finish() }
        streams.removeAll()
    }
}

private func waitUntil(_ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw ServiceError("fixture_timeout", "The fixture did not reach its expected state.") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test func screenshotApprovalCommitsOnlyWithAnAcceptedGeneration() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let attachments = AttachmentStore(store: store)
    let coordinator = SessionCoordinator(store: store)
    let provider = ControlledProvider()
    let session = try await coordinator.begin(.init(profileName: "Screenshot review", configuration: "{}", consent: true,
                                                    automatic: false, manualOnly: true, provider: "fixture", model: "fixture"),
                                              provider: provider) { input in
        let content = try #require(input.attachments.first)
        let screenshot = try await attachments.load(content, sessionId: input.sessionId)
        #expect(screenshot.record.state == "ready_ocr")
        let request = GenerationRequest(id: input.generationId, model: "fixture", instructions: [],
                                        input: [.text(screenshot.record.ocr)], contextLimit: 8192, maxOutputTokens: 100)
        return PreparedGeneration(request: request, attachmentIds: input.attachments)
    }
    try await coordinator.transition(.active, sessionId: session)
    let review = try await attachments.insert(sessionId: session, image: Data([1]), preview: Data([2]), ocr: "Synthetic OCR")
    let approved = AttachmentApproval(id: review.id, ocrOnly: true)
    await #expect(throws: ServiceError.self) {
        _ = try await coordinator.ask(.init(text: "Review this."), sessionId: session,
                                      attachments: [approved, .init(id: UUID(), ocrOnly: true)])
    }
    #expect(try await attachments.load(review.id, sessionId: session).record.state == "review")
    #expect(await coordinator.generationTimings().isEmpty)

    let valid = try await coordinator.ask(.init(text: "Review this."), sessionId: session, attachments: [approved])
    let generation = try #require(valid.generationId)
    let busy = try await coordinator.ask(.init(text: "Send as an image."), sessionId: session,
                                         attachments: [.init(id: review.id, ocrOnly: false)])
    #expect(busy.error?.code == "busy")
    #expect(try await attachments.load(review.id, sessionId: session).record.state == "ready_ocr")
    try await waitUntil { await provider.requests() == [generation] }
    _ = try await coordinator.cancel(generation, sessionId: session)
    await provider.close()
}

@Test func manualAskPreemptsAutomaticStreamAndCancelKeepsVisibleText() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let provider = ControlledProvider()
    let session = try await coordinator.begin(SessionStart(profileName: "Priority", configuration: "{}", consent: true,
                                                           automatic: true, manualOnly: false, provider: "fixture", model: "fixture"),
                                              provider: provider) { input in
        PreparedGeneration(request: GenerationRequest(id: input.generationId, model: "fixture", instructions: [],
                                                       input: [.text(input.question)], contextLimit: 8192, maxOutputTokens: 100))
    }
    try await coordinator.transition(.active, sessionId: session)
    let epoch = UUID()
    let turn = TranscriptSegment(id: UUID(), turnId: nil, source: .remote, sourceEpoch: epoch,
                                 startMs: 0, endMs: 1500, text: "How would you handle retries?")
    await coordinator.receive(.final(turn), sessionId: session)
    await coordinator.receive(.boundary(.remote, epoch: epoch, endMs: 1500), sessionId: session)
    try await waitUntil { await provider.requests().count == 1 }
    let automatic = try #require(await provider.requests().first)
    let manualRequest = try await coordinator.ask(.init(text: "Describe how you limit concurrency."), sessionId: session)
    let manual = try #require(manualRequest.generationId)
    #expect(manual != automatic)
    try await waitUntil {
        let requests = await provider.requests()
        let terminated = await provider.terminated(automatic)
        return requests.contains(manual) && terminated
    }

    await provider.emit(.textDelta("Stale automatic text"), id: automatic)
    await provider.emit(.textDelta("Visible manual text"), id: manual)
    try await waitUntil {
        let snapshot = try await coordinator.subscribe(sessionId: session).initial.first
        guard case .object(let payload) = snapshot?.payload, case .object(let answer) = payload["activeAnswer"] else { return false }
        return answer["text"] == .string("Visible manual text")
    }
    let cancelled = try await coordinator.cancel(manual, sessionId: session)
    #expect(cancelled.state == .cancelled)
    let repeatCancel = try await coordinator.cancel(manual, sessionId: session)
    #expect(repeatCancel.state == .cancelled)
    try await waitUntil { await provider.terminated(manual) }
    await provider.emit(.completion, id: manual)
    let answers = try await coordinator.answers(sessionId: session)
    #expect(answers.count == 2)
    #expect(answers.first(where: { $0.id == automatic })?.state == .cancelled)
    #expect(answers.first(where: { $0.id == automatic })?.text == "")
    #expect(answers.first(where: { $0.id == manual })?.text == "Visible manual text")
    await provider.close()
}

@Test(.timeLimit(.minutes(1)))
func diskFullStopsLiveWritesUntilExplicitSessionClose() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let id = try await coordinator.begin(SessionStart(profileName: "Disk limit", configuration: "{}", consent: true,
                                                       automatic: false, manualOnly: true, provider: "", model: ""))
    try await coordinator.transition(.active, sessionId: id)
    let feed = try await coordinator.subscribe(sessionId: id, afterSeq: 2)
    let previousLimit = try await store.database.writeWithoutTransaction { db in
        let used = try #require(try Int.fetchOne(db, sql: "PRAGMA page_count"))
        let limit = try #require(try Int.fetchOne(db, sql: "PRAGMA max_page_count"))
        let actual = try Int.fetchOne(db, sql: "PRAGMA max_page_count = \(used)")
        #expect(actual == used)
        return limit
    }

    let epoch = UUID()
    let segment = TranscriptSegment(id: UUID(), turnId: nil, source: .local, sourceEpoch: epoch,
                                    startMs: 0, endMs: 500, text: String(repeating: "test phrase ", count: 10_000))
    await coordinator.receive(.final(segment), sessionId: id)
    do {
        _ = try await coordinator.ask(.init(text: "Should not run"), sessionId: id)
        Issue.record("Expected the disk-full session to reject new work")
        return
    } catch let error as ServiceError {
        #expect(error.code == "storage_unavailable")
    }
    var reader = feed.updates.makeAsyncIterator()
    let errorEvent = await reader.next()
    #expect(errorEvent?.type == "session.error")
    #expect(errorEvent?.seq == nil)
    #expect(try await coordinator.transcript(sessionId: id, before: nil).segments.isEmpty)

    try await store.database.writeWithoutTransaction { db in
        try db.execute(sql: "PRAGMA max_page_count = \(previousLimit)")
    }
    let late = TranscriptSegment(id: UUID(), turnId: nil, source: .local, sourceEpoch: epoch,
                                 startMs: 600, endMs: 800, text: "Late capture callback")
    await coordinator.receive(.final(late), sessionId: id)
    #expect(try await coordinator.transcript(sessionId: id, before: nil).segments.isEmpty)
    try await coordinator.transition(.ending, sessionId: id)
    try await coordinator.transition(.ended, sessionId: id)
    #expect(try await store.history().first?.state == .ended)
}

@Test func snapshotCursorStartsBeforeTheOldestVisibleSegment() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SessionStore(directory: directory)
    let coordinator = SessionCoordinator(store: store)
    let id = try await coordinator.begin(SessionStart(profileName: "History", configuration: "{}", consent: true,
                                                       automatic: false, manualOnly: true, provider: "", model: ""))
    try await coordinator.transition(.active, sessionId: id)

    let epoch = UUID()
    let ids = (0..<5).map { _ in UUID() }
    for (index, segmentID) in ids.prefix(4).enumerated() {
        let start = Int64(index * 100)
        await coordinator.receive(.final(.init(id: segmentID, turnId: nil, source: .local, sourceEpoch: epoch,
                                              startMs: start, endMs: start + 90, text: String(repeating: "x", count: 80_000))),
                                  sessionId: id)
    }
    let initial = try await coordinator.subscribe(sessionId: id).initial
    let snapshot = try #require(initial.first)
    struct TranscriptSnapshot: Decodable {
        let transcript: [TranscriptSegment]
        let transcriptCursor: String?
        let hasEarlierTranscript: Bool
    }
    let payload = try snapshot.payload.decode(TranscriptSnapshot.self)
    #expect(payload.transcript.map(\.id) == [ids[3]])
    #expect(payload.hasEarlierTranscript)
    let cursor = try #require(payload.transcriptCursor)

    await coordinator.receive(.final(.init(id: ids[4], turnId: nil, source: .local, sourceEpoch: epoch,
                                          startMs: 400, endMs: 490, text: "Arrived after the snapshot")), sessionId: id)
    let page = try await coordinator.transcript(sessionId: id, before: cursor)
    #expect(page.segments.map(\.id) == Array(ids.prefix(3)))
    #expect(!page.hasMore)
}
