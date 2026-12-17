import CryptoKit
import Domain
import Foundation
import GRDB
import Generation
import Persistence
import Transcription

public struct SessionStart: Sendable {
    public let profileId: UUID?
    public let profileName: String
    public let configuration: String
    public let consent: Bool
    public let automatic: Bool
    public let manualOnly: Bool
    public let provider: String
    public let model: String

    public init(profileId: UUID? = nil, profileName: String, configuration: String, consent: Bool, automatic: Bool,
                manualOnly: Bool, provider: String, model: String) {
        self.profileId = profileId
        self.profileName = profileName
        self.configuration = configuration
        self.consent = consent
        self.automatic = automatic
        self.manualOnly = manualOnly
        self.provider = provider
        self.model = model
    }
}

public struct SessionStatus: Codable, Sendable {
    public let id: UUID
    public let state: SessionState
    public let autoEnabled: Bool
    public let manualOnly: Bool
    public let sources: [String: SourceHealth]
}

public struct AskInput: Codable, Sendable {
    public let turnId: UUID?
    public let text: String?

    public init(turnId: UUID? = nil, text: String? = nil) {
        self.turnId = turnId
        self.text = text
    }
}

public struct CommandContext: Sendable {
    public let grantId: UUID
    public let commandId: UUID

    public init(grantId: UUID, commandId: UUID) {
        self.grantId = grantId
        self.commandId = commandId
    }
}

public struct GenerationResult: Codable, Sendable {
    public let id: UUID
    public let state: GenerationState
    public let text: String
    public let error: ServiceError?
    public let citations: [GenerationCitation]?
}

public struct GenerationCitation: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let filename: String
    public let locator: String
}

public struct CommandResult: Codable, Sendable {
    public let generationId: UUID?
    public let state: GenerationState?
    public let error: ServiceError?
}

public struct SessionSubscription: Sendable {
    public let initial: [SessionMessage]
    public let updates: AsyncStream<SessionMessage>
    private let onDelivery: @Sendable () async -> Void

    init(initial: [SessionMessage], updates: AsyncStream<SessionMessage>,
         onDelivery: @escaping @Sendable () async -> Void) {
        self.initial = initial
        self.updates = updates
        self.onDelivery = onDelivery
    }

    public func delivered() async { await onDelivery() }
}

public struct TranscriptPage: Codable, Sendable {
    public let segments: [TranscriptSegment]
    public let cursor: String?
    public let hasMore: Bool
}

public struct PreparedGeneration: Sendable {
    public let request: GenerationRequest
    public let provenance: JSONValue
    public let attachmentIds: [UUID]
    public let retrievalMs: Int64?

    public init(request: GenerationRequest, provenance: JSONValue = .object([:]), attachmentIds: [UUID] = [], retrievalMs: Int64? = nil) {
        self.request = request
        self.provenance = provenance
        self.attachmentIds = attachmentIds
        self.retrievalMs = retrievalMs
    }
}

public struct GenerationInput: Sendable {
    public let sessionId: UUID
    public let generationId: UUID
    public let question: String
    public let transcript: [String]
    public let exchanges: [PromptBuilder.Exchange]
    public let attachments: [UUID]
}

public actor SessionCoordinator {
    public struct CaptureTiming: Sendable {
        let mode: TranscriptionMode
        let originHostMs: Int64
        let offsetMs: @Sendable () -> Int64

        public init(mode: TranscriptionMode, originHostMs: Int64, offsetMs: @escaping @Sendable () -> Int64) {
            self.mode = mode
            self.originHostMs = originHostMs
            self.offsetMs = offsetMs
        }
    }
    public typealias PrepareGeneration = @Sendable (GenerationInput) async throws -> PreparedGeneration

    private struct LiveSession {
        let id: UUID
        let config: SessionStart
        let provider: (any GenerationProvider)?
        let prepare: PrepareGeneration?
        let captureTiming: CaptureTiming?
        var state: SessionState = .starting
        var automatic: Bool
        var health: [String: SourceHealth] = [:]
    }

    private struct ActiveGeneration {
        let id: UUID
        let trigger: GenerationTrigger
        var text = ""
        var usage: JSONValue?
        var sourceIDs: Set<String> = []
        var sources: [GenerationCitation] = []
        var task: Task<Void, Never>?
        var lastCheckpoint = ContinuousClock.now
        var broadcastBytes = 0
        var broadcast: Task<Void, Never>?
    }

    private struct PendingTurn {
        let id: UUID
        let deadline: ContinuousClock.Instant
    }

    private struct SegmentCursor: Codable {
        let sessionId: UUID
        let startMs: Int64
        let id: UUID
    }

    private struct Listener {
        let continuation: AsyncStream<SessionMessage>.Continuation
        var pendingSizes: [Int] = []
        var pendingBytes = 0
    }

    private let store: SessionStore
    private var live: LiveSession?
    private var active: ActiveGeneration?
    private var storageUnavailable = false
    private var pending: PendingTurn?
    private var timing: [UUID: (started: ContinuousClock.Instant, sample: GenerationTimings)] = [:]
    private var timingOrder: [UUID] = []
    private var subscribers: [UUID: Listener] = [:]
    private var partials: [UUID: (segment: TranscriptSegment, revision: Int)] = [:]
    private var assembler = TurnAssembler()
    private var boundaryTask: Task<Void, Never>?
    private var expectedBoundary: UUID?
    private let persistenceFailure: @Sendable () -> Void

    public init(store: SessionStore, persistenceFailure: @escaping @Sendable () -> Void = {}) {
        self.store = store
        self.persistenceFailure = persistenceFailure
    }

    public func begin(_ config: SessionStart, provider: (any GenerationProvider)? = nil, captureTiming: CaptureTiming? = nil,
                      prepare: PrepareGeneration? = nil) throws -> UUID {
        guard live == nil else { throw ServiceError("session_active", "End the current session first.") }
        guard config.consent else { throw ServiceError("consent_required", "Confirm participant consent and AI authorization.") }
        let id = UUID()
        let enabled = config.automatic && !config.manualOnly && provider != nil
        let session = LiveSession(id: id, config: config, provider: provider, prepare: prepare,
                                  captureTiming: captureTiming, automatic: enabled)
        let event = try store.database.write { db in
            let now = SessionStore.timestamp()
            try db.execute(sql: """
                INSERT INTO session(id,profile_id,profile_name,config_snapshot,state,started_at,consent_confirmed_at,auto_enabled)
                VALUES(?,?,?,?,'starting',?,?,?)
                """, arguments: [id.uuidString, config.profileId?.uuidString, config.profileName, config.configuration,
                                 now, now, enabled])
            return try SessionStore.appendEvent(db, sessionId: id, type: "session.state",
                                                payload: .encode(Self.status(session)))
        }
        live = session
        storageUnavailable = false
        timing.removeAll(keepingCapacity: true)
        timingOrder.removeAll(keepingCapacity: true)
        publish(event)
        return id
    }

    public func transition(_ next: SessionState, sessionId: UUID) throws {
        guard var session = live, session.id == sessionId, session.state.permits(next) else {
            throw ServiceError("session_transition", "That session transition is unavailable.")
        }
        if storageUnavailable, next != .ending, next != .ended { throw unavailableStorage }
        if [.paused, .ending].contains(next) {
            pending = nil
            if let activeID = active?.id { _ = try finish(activeID, state: .cancelled) }
            if next == .paused { try closeTurn(complete: false, allowAutomatic: false) }
        }
        if next == .ended { try closeTurn(complete: false, allowAutomatic: false) }
        session.state = next
        if next == .ended { session.automatic = false }
        let updated = session
        let event = try store.database.write { db in
            try db.execute(sql: "UPDATE session SET state=?, ended_at=?, auto_enabled=? WHERE id=?",
                           arguments: [next.rawValue, next == .ended ? SessionStore.timestamp() : nil,
                                       updated.automatic, sessionId.uuidString])
            return try SessionStore.appendEvent(db, sessionId: sessionId, type: "session.state",
                                                payload: .encode(Self.status(updated)))
        }
        live = next == .ended ? nil : updated
        publish(event)
        if next == .ended {
            for listener in subscribers.values { listener.continuation.finish() }
            subscribers.removeAll()
            partials.removeAll()
        }
    }

    public func status() -> SessionStatus? { live.map(Self.status) }

    public func pauseCaptureForSystem() throws -> SessionStatus? {
        if let session = live, session.state == .active, !session.config.manualOnly {
            try transition(.paused, sessionId: session.id)
        }
        return status()
    }

    public func generationTimings() -> [GenerationTimings] {
        timingOrder.compactMap { timing[$0]?.sample }
    }

    public func reportBrowserPaint(generationID: UUID, sessionID: UUID) {
        guard let live, live.id == sessionID, var entry = timing[generationID],
              entry.sample.firstTextMs != nil, entry.sample.observedBrowserPaintMs == nil else { return }
        entry.sample.observedBrowserPaintMs = Self.elapsedMs(since: entry.started)
        entry.sample.observedBrowserPaintOffsetMs = live.captureTiming?.offsetMs()
        timing[generationID] = entry
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int64 {
        let duration = (ContinuousClock.now - start).components
        return duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000
    }

    public func setAutomation(_ enabled: Bool, sessionId: UUID, command: CommandContext? = nil) throws -> CommandResult {
        guard var session = live, session.id == sessionId else { throw noSession }
        guard !storageUnavailable else { throw unavailableStorage }
        if enabled, command != nil { throw ServiceError("forbidden", "Automatic mode can only be enabled from the Mac.") }
        if enabled, session.config.manualOnly || session.provider == nil {
            throw ServiceError("automatic_unavailable", "Configure capture and a model before enabling automatic mode.")
        }
        let hash = try digest(.bool(enabled), operation: "session.auto.disable")
        if let previous = try receipt(command, sessionID: sessionId, digest: hash) { return previous }
        session.automatic = enabled
        let updated = session
        let result = CommandResult(generationId: nil, state: nil, error: nil)
        let event = try store.database.write { db in
            try db.execute(sql: "UPDATE session SET auto_enabled=? WHERE id=?", arguments: [enabled, sessionId.uuidString])
            try Self.saveReceipt(db, command: command, sessionID: sessionId, digest: hash, result: result)
            return try SessionStore.appendEvent(db, sessionId: sessionId, type: "session.state",
                                                payload: .encode(Self.status(updated)))
        }
        live = updated
        if !enabled { pending = nil }
        publish(event)
        return result
    }

    public func receive(_ update: TranscriptionUpdate, sessionId: UUID) {
        guard !storageUnavailable, let session = live, session.id == sessionId else { return }
        do {
            if case .health(let source, let health, let code) = update {
                try updateHealth(source, health, code: code, sessionId: sessionId)
                return
            }
            guard [.starting, .active, .ending].contains(session.state) else { return }
            switch update {
            case .partial(let segment, let revision):
                guard (partials[segment.id]?.revision ?? -1) < revision else { return }
                partials[segment.id] = (segment, revision)
                var body = try Self.segmentPayload(segment)
                body["revision"] = .integer(Int64(revision))
                publish(SessionMessage(type: "transcript.partial", sessionId: sessionId, payload: .object(body)))
            case .final(let segment):
                if segment.source == .remote {
                    partials[segment.id] = nil
                    if let earlier = assembler.add(segment) { _ = try commit(earlier, sessionId: sessionId) }
                } else {
                    try commitSegments([segment], sessionId: sessionId)
                }
            case .gap(let source, let start, let end, let reason):
                try recordGap(source, startMs: start, endMs: end, reason: reason, sessionId: sessionId)
            case .boundary(let source, _, _):
                guard source == .remote else { return }
                let unresolved = partials.values.contains { $0.segment.source == .remote }
                if unresolved || (assembler.hasPending && assembler.unfinished) {
                    boundaryTask?.cancel()
                    let boundary = UUID()
                    expectedBoundary = boundary
                    let delay = unresolved ? 500 : 700
                    boundaryTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(delay))
                        guard !Task.isCancelled else { return }
                        await self?.finishBoundary(boundary, sessionId: sessionId)
                    }
                } else {
                    try closeTurn(complete: assembler.hasPending, allowAutomatic: session.state == .active)
                }
            case .health:
                break
            }
        } catch {
            reportPersistenceProblem(sessionID: sessionId)
        }
    }

    public func recordGap(_ source: AudioSource, startMs: Int64, endMs: Int64, reason: String, sessionId: UUID) throws {
        guard live?.id == sessionId else { throw noSession }
        guard !storageUnavailable else { throw unavailableStorage }
        do {
            if source == .remote { try closeTurn(complete: false, allowAutomatic: false) }
            partials = partials.filter { $0.value.segment.source != source }
            let event = try store.database.write { db in
                let gap = AudioGap(id: UUID(), source: source, startMs: startMs, endMs: endMs, reason: reason)
                try db.execute(sql: "INSERT INTO audio_gap VALUES(?,?,?,?,?,?)",
                               arguments: [gap.id.uuidString, sessionId.uuidString, source.rawValue, startMs, endMs, reason])
                return try SessionStore.appendEvent(db, sessionId: sessionId, type: "transcript.gap", payload: .encode(gap))
            }
            publish(event)
        } catch {
            noteStorageFailure(error, sessionId: sessionId)
            throw error
        }
    }

    public func ask(_ input: AskInput, sessionId: UUID, command: CommandContext? = nil,
                    attachments: [AttachmentApproval] = []) throws -> CommandResult {
        do {
            return try request(input, trigger: .manual, sessionId: sessionId, command: command, attachments: attachments)
        } catch {
            noteStorageFailure(error, sessionId: sessionId)
            throw error
        }
    }

    public func noteStorageFailure(_ error: any Error, sessionId: UUID) {
        if let code = (error as? DatabaseError)?.resultCode,
           [ResultCode.SQLITE_FULL, .SQLITE_IOERR, .SQLITE_READONLY, .SQLITE_CANTOPEN, .SQLITE_CORRUPT].contains(code) {
            reportPersistenceProblem(sessionID: sessionId)
        } else if let cocoa = error as? CocoaError,
                  [.fileWriteOutOfSpace, .fileWriteVolumeReadOnly, .fileWriteNoPermission].contains(cocoa.code) {
            reportPersistenceProblem(sessionID: sessionId)
        }
    }

    public func cancel(_ id: UUID, sessionId: UUID, command: CommandContext? = nil) throws -> CommandResult {
        guard live?.id == sessionId else { throw noSession }
        let hash = try digest(.string(id.uuidString), operation: "generation.cancel")
        if let previous = try receipt(command, sessionID: sessionId, digest: hash) { return previous }
        if active?.id == id {
            let result = try finish(id, state: .cancelled, command: command, digest: hash)
            dispatchPending(sessionId: sessionId)
            return result
        }
        let state = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM generation WHERE id=? AND session_id=?",
                                arguments: [id.uuidString, sessionId.uuidString]).flatMap(GenerationState.init(rawValue:))
        }
        let result = CommandResult(generationId: id, state: state, error: state == nil ?
            ServiceError("invalid_generation", "The generation is unavailable.") : nil)
        try remember(result, command: command, sessionID: sessionId, digest: hash)
        return result
    }

    public func latestTurn(sessionId: UUID) throws -> UUID? {
        guard live?.id == sessionId else { throw noSession }
        return try store.database.read { db in
            try String.fetchOne(db, sql: """
                SELECT id FROM turn WHERE session_id=? AND source='remote' ORDER BY end_ms DESC,id DESC LIMIT 1
                """, arguments: [sessionId.uuidString]).flatMap(UUID.init(uuidString:))
        }
    }

    public func subscribe(sessionId: UUID, afterSeq: Int64? = nil) throws -> SessionSubscription {
        guard let live, live.id == sessionId else { throw noSession }
        if let current = active, current.broadcastBytes < current.text.utf8.count {
            current.broadcast?.cancel()
            broadcastDelta(id: current.id, sessionId: sessionId)
        }
        let initial = try store.database.read { db -> [SessionMessage] in
            let key = sessionId.uuidString
            let seq = try Int64.fetchOne(db, sql: "SELECT last_seq FROM session WHERE id=?", arguments: [key]) ?? 0
            if let afterSeq, afterSeq >= 0, afterSeq <= seq, afterSeq >= max(0, seq - 2000) {
                let args: StatementArguments = [key, afterSeq]
                let replayBytes = try Int.fetchOne(db, sql: """
                    SELECT coalesce(sum(length(CAST(body_json AS BLOB))),0)
                    FROM session_event WHERE session_id=? AND seq>?
                    """, arguments: args) ?? 0
                if replayBytes <= 380 * 1024 {
                    let events = try String.fetchAll(db, sql: """
                        SELECT body_json FROM session_event WHERE session_id=? AND seq>? ORDER BY seq
                        """, arguments: args)
                    let decoder = JSONDecoder()
                    var messages = try events.map { try decoder.decode(SessionMessage.self, from: Data($0.utf8)) }
                    if let active {
                        messages.append(SessionMessage(type: "generation.prefix", sessionId: sessionId,
                                                       payload: Self.prefix(active)))
                    }
                    return messages
                }
            }
            let transcript = try Self.segments(db, sessionId: sessionId, cursor: nil, limit: 100)
            let visibleSegments = try Self.boundedTail(transcript.segments.map { .object(try Self.segmentPayload($0)) }, maxBytes: 156 * 1024)
            let earlier = transcript.hasMore || visibleSegments.count < transcript.segments.count
            let oldestVisible = transcript.segments.suffix(visibleSegments.count).first
            let transcriptCursor = try (earlier ? oldestVisible : nil).map { try Self.encodeCursor(sessionId: sessionId, segment: $0) }
            let answers = try Row.fetchAll(db, sql: """
                SELECT id,state,answer_text,failure_code,provenance_json FROM generation WHERE session_id=? AND state<>'running'
                ORDER BY started_at DESC,id DESC LIMIT 8
                """, arguments: [key]).reversed().compactMap { row -> JSONValue? in
                    try Self.savedAnswer(row).map { try JSONValue.encode($0) }
                }
            let gaps = try Self.gaps(db, sessionId: sessionId, recentLimit: 100).map { try JSONValue.encode($0) }
            var payload: [String: JSONValue] = [
                "gaps": .array(Self.boundedTail(gaps, maxBytes: 24 * 1024)),
                "status": try .encode(Self.status(live)), "transcript": .array(visibleSegments),
                "transcriptCursor": transcriptCursor.map(JSONValue.string) ?? .null, "hasEarlierTranscript": .bool(earlier),
                "answers": .array(Self.boundedTail(Array(answers), maxBytes: 156 * 1024)), "activeAnswer": active.map(Self.prefix) ?? .null,
                "cursor": .integer(seq),
            ]
            let interim = try partials.values.map { item -> JSONValue in
                var data = try Self.segmentPayload(item.segment)
                data["revision"] = .integer(Int64(item.revision))
                return .object(data)
            }
            payload["partials"] = .array(Self.boundedTail(interim, maxBytes: 32 * 1024))
            return [SessionMessage(type: "session.snapshot", sessionId: sessionId, seq: seq, payload: .object(payload))]
        }
        let id = UUID()
        let (updates, continuation) = AsyncStream.makeStream(of: SessionMessage.self, bufferingPolicy: .bufferingOldest(256))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        subscribers[id] = Listener(continuation: continuation)
        return SessionSubscription(initial: initial, updates: updates) { [weak self] in
            await self?.acknowledgeDelivery(id)
        }
    }

    public func transcript(sessionId: UUID, before: String?, limit: Int = 100, historical: Bool = false) throws -> TranscriptPage {
        guard historical || live?.id == sessionId else { throw noSession }
        let cursor: SegmentCursor?
        if let before {
            guard before.count <= 256, let data = Data(base64Encoded: before),
                  let input = try? JSONDecoder().decode(SegmentCursor.self, from: data), input.sessionId == sessionId else {
                throw ServiceError("invalid_cursor", "The transcript cursor is invalid.")
            }
            cursor = input
        } else { cursor = nil }
        return try store.database.read { db in
            try Self.segments(db, sessionId: sessionId, cursor: cursor, limit: min(max(1, limit), 100))
        }
    }

    public func historicalAudioGaps(sessionId: UUID) throws -> [AudioGap] {
        try store.database.read { db in
            try Self.gaps(db, sessionId: sessionId)
        }
    }

    private static func gaps(_ db: Database, sessionId: UUID, recentLimit: Int? = nil) throws -> [AudioGap] {
        let sql = """
            SELECT id,source,start_ms,end_ms,reason FROM audio_gap
            WHERE session_id=? ORDER BY start_ms DESC,id DESC
            \(recentLimit == nil ? "" : "LIMIT ?")
            """
        var arguments: StatementArguments = [sessionId.uuidString]
        if let recentLimit { arguments += [recentLimit] }
        return try Row.fetchAll(db, sql: sql, arguments: arguments).reversed().compactMap { row in
            guard let id = UUID(uuidString: row["id"]), let source = AudioSource(rawValue: row["source"]) else { return nil }
            return AudioGap(id: id, source: source, startMs: row["start_ms"], endMs: row["end_ms"], reason: row["reason"])
        }
    }

    public func answers(sessionId: UUID) throws -> [GenerationResult] {
        try store.database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id,state,answer_text,failure_code,provenance_json FROM generation WHERE session_id=? AND state<>'running'
                ORDER BY started_at,id
                """, arguments: [sessionId.uuidString]).compactMap(Self.savedAnswer)
        }
    }

    private static func savedAnswer(_ row: Row) -> GenerationResult? {
        guard let id = UUID(uuidString: row["id"]), let state = GenerationState(rawValue: row["state"]) else { return nil }
        let text: String = row["answer_text"]
        let code: String? = row["failure_code"]
        let provenance: String = row["provenance_json"]
        return GenerationResult(id: id, state: state, text: text,
                                error: code.map { ServiceError($0, "The generation ended with an error.") },
                                citations: citations(in: text, from: storedSources(provenance)))
    }

    private static func storedSources(_ provenance: String) -> [GenerationCitation] {
        struct Provenance: Decodable { let sources: [GenerationCitation]? }
        return (try? JSONDecoder().decode(Provenance.self, from: Data(provenance.utf8)))?.sources ?? []
    }

    private static func citations(in text: String, from sources: [GenerationCitation]) -> [GenerationCitation]? {
        var seen: Set<String> = []
        let references = text.matches(of: /\[source:([A-Za-z0-9:-]{1,100})\]/).compactMap { match -> GenerationCitation? in
            let id = String(match.1)
            guard seen.insert(id).inserted, let source = sources.first(where: { $0.id == id }) else { return nil }
            return GenerationCitation(id: id, filename: String(source.filename.unicodeScalars.prefix(256)),
                                      locator: String(source.locator.unicodeScalars.prefix(128)))
        }
        return references.isEmpty ? nil : Array(references.prefix(6))
    }

    private static func segments(_ db: Database, sessionId: UUID, cursor: SegmentCursor?, limit: Int) throws -> TranscriptPage {
        let sql = """
            SELECT id,turn_id,source,source_epoch,start_ms,end_ms,text,confidence FROM segment
            WHERE session_id=? \(cursor == nil ? "" : "AND (start_ms,id)<(?,?)")
            ORDER BY start_ms DESC,id DESC LIMIT ?
            """
        var arguments: StatementArguments = [sessionId.uuidString]
        if let cursor { arguments += [cursor.startMs, cursor.id.uuidString] }
        arguments += [limit + 1]
        let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        let values: [TranscriptSegment] = rows.prefix(limit).reversed().compactMap { row in
            let key: String = row["id"]
            let epoch: String = row["source_epoch"]
            let source: String = row["source"]
            let turn: String? = row["turn_id"]
            guard let id = UUID(uuidString: key), let sourceID = AudioSource(rawValue: source),
                  let sourceEpoch = UUID(uuidString: epoch) else { return nil }
            return TranscriptSegment(id: id, turnId: turn.flatMap(UUID.init(uuidString:)), source: sourceID,
                                     sourceEpoch: sourceEpoch, startMs: row["start_ms"], endMs: row["end_ms"],
                                     text: row["text"], confidence: row["confidence"])
        }
        let more = rows.count > limit
        let page = try (more ? values.first : nil).map { try encodeCursor(sessionId: sessionId, segment: $0) }
        return TranscriptPage(segments: values, cursor: page, hasMore: more)
    }

    private static func encodeCursor(sessionId: UUID, segment: TranscriptSegment) throws -> String {
        let cursor = SegmentCursor(sessionId: sessionId, startMs: segment.startMs, id: segment.id)
        return try JSONEncoder().encode(cursor).base64EncodedString()
    }

    private func updateHealth(_ source: AudioSource, _ health: SourceHealth, code: String?, sessionId: UUID) throws {
        guard var session = live, session.id == sessionId else { return }
        session.health[source.rawValue] = code == "capture_disabled" ? nil : health
        let event = try store.database.write { db in
            try SessionStore.appendEvent(db, sessionId: sessionId, type: "source.health", payload: .object([
                "source": .string(source.rawValue), "health": .string(health.rawValue), "code": code.map(JSONValue.string) ?? .null,
            ]))
        }
        live = session
        publish(event)
    }

    private func finishBoundary(_ boundary: UUID, sessionId: UUID) {
        guard expectedBoundary == boundary, live?.id == sessionId else { return }
        let unresolved = partials.values.contains { $0.segment.source == .remote }
        do { try closeTurn(complete: assembler.hasPending && !assembler.unfinished && !unresolved,
                           allowAutomatic: live?.state == .active) }
        catch { reportPersistenceProblem(sessionID: sessionId) }
    }

    private func closeTurn(complete: Bool, allowAutomatic: Bool) throws {
        boundaryTask?.cancel()
        boundaryTask = nil
        expectedBoundary = nil
        guard let session = live, let turn = assembler.finish(complete: complete) else { return }
        guard try commit(turn, sessionId: session.id) else { return }
        if allowAutomatic, session.automatic, turn.eligibility == .eligible {
            if active == nil {
                _ = try request(AskInput(turnId: turn.id), trigger: .automatic, sessionId: session.id, command: nil, attachments: [])
            } else {
                pending = PendingTurn(id: turn.id, deadline: .now.advanced(by: .seconds(3)))
            }
        }
    }

    private func commit(_ turn: RemoteTurn, sessionId: UUID) throws -> Bool {
        let events = try store.database.write { db in
            try db.execute(sql: "INSERT INTO turn VALUES(?,?,'remote',?,?,?)",
                           arguments: [turn.id.uuidString, sessionId.uuidString, turn.startMs, turn.endMs, turn.eligibility.rawValue])
            let events = try turn.segments.compactMap { try Self.writeSegment($0, db: db, sessionId: sessionId) }
            if events.isEmpty {
                try db.execute(sql: "DELETE FROM turn WHERE id=? AND session_id=?",
                               arguments: [turn.id.uuidString, sessionId.uuidString])
            }
            return events
        }
        for segment in turn.segments { partials[segment.id] = nil }
        for event in events { publish(event) }
        return !events.isEmpty
    }

    private func commitSegments(_ segments: [TranscriptSegment], sessionId: UUID) throws {
        let events = try store.database.write { db in
            try segments.compactMap { try Self.writeSegment($0, db: db, sessionId: sessionId) }
        }
        for segment in segments { partials[segment.id] = nil }
        for event in events { publish(event) }
    }

    private static func writeSegment(_ segment: TranscriptSegment, db: Database, sessionId: UUID) throws -> SessionMessage? {
        try db.execute(sql: """
            INSERT INTO segment(id,session_id,turn_id,source,source_epoch,start_ms,end_ms,text,confidence)
            VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO NOTHING
            """, arguments: [segment.id.uuidString, sessionId.uuidString, segment.turnId?.uuidString, segment.source.rawValue,
                             segment.sourceEpoch.uuidString, segment.startMs, segment.endMs, segment.text, segment.confidence])
        guard db.changesCount > 0 else { return nil }
        return try SessionStore.appendEvent(db, sessionId: sessionId, type: "transcript.final",
                                            payload: .object(segmentPayload(segment)))
    }

    private static func segmentPayload(_ segment: TranscriptSegment) throws -> [String: JSONValue] {
        guard case .object(var fields) = try JSONValue.encode(segment) else { return [:] }
        fields["turnId"] = segment.turnId.map { .string($0.uuidString) } ?? .null
        return fields
    }

    private static func boundedTail(_ values: [JSONValue], maxBytes: Int) -> [JSONValue] {
        var remaining = maxBytes
        var result: [JSONValue] = []
        let encoder = JSONEncoder()
        for value in values.reversed() {
            guard let size = try? encoder.encode(value).count, size <= remaining else { break }
            remaining -= size
            result.append(value)
        }
        return Array(result.reversed())
    }

    private static func prefix(_ generation: ActiveGeneration) -> JSONValue {
        .object(["id": .string(generation.id.uuidString), "text": .string(generation.text)])
    }

    private static func status(_ session: LiveSession) -> SessionStatus {
        SessionStatus(id: session.id, state: session.state, autoEnabled: session.automatic,
                      manualOnly: session.config.manualOnly, sources: session.health)
    }

    private var noSession: ServiceError {
        ServiceError("session_unavailable", "The live session is unavailable.")
    }

    private func publish(_ event: SessionMessage) {
        guard !subscribers.isEmpty, let bytes = try? JSONEncoder().encode(event).count else { return }
        for (id, var listener) in subscribers {
            guard listener.pendingBytes + bytes <= 512 * 1024 else {
                removeSubscriber(id)
                continue
            }
            switch listener.continuation.yield(event) {
            case .enqueued:
                listener.pendingBytes += bytes
                listener.pendingSizes.append(bytes)
                subscribers[id] = listener
            case .dropped, .terminated:
                removeSubscriber(id)
            @unknown default:
                removeSubscriber(id)
            }
        }
    }

    private func acknowledgeDelivery(_ id: UUID) {
        guard var listener = subscribers[id], !listener.pendingSizes.isEmpty else { return }
        listener.pendingBytes -= listener.pendingSizes.removeFirst()
        subscribers[id] = listener
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)?.continuation.finish()
    }

    private var unavailableStorage: ServiceError {
        ServiceError("storage_unavailable", "Free storage, then use Stop Session.")
    }

    private func reportPersistenceProblem(sessionID: UUID) {
        guard live?.id == sessionID, !storageUnavailable else { return }
        storageUnavailable = true
        active?.task?.cancel()
        active?.broadcast?.cancel()
        pending = nil
        boundaryTask?.cancel()
        boundaryTask = nil
        expectedBoundary = nil
        assembler = TurnAssembler()
        partials.removeAll()
        let error: JSONValue = .object(["code": .string("storage_unavailable")])
        publish(SessionMessage(type: "session.error", sessionId: sessionID, payload: error))
        persistenceFailure()
    }
}

private extension SessionCoordinator {
    func request(_ input: AskInput, trigger: GenerationTrigger, sessionId: UUID, command: CommandContext?,
                 attachments: [AttachmentApproval]) throws -> CommandResult {
        guard let live, live.id == sessionId else { throw noSession }
        guard !storageUnavailable else { throw unavailableStorage }
        let hash = try digest(.encode(input), operation: "ask.create")
        if let previous = try receipt(command, sessionID: sessionId, digest: hash) { return previous }
        let text = input.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var failure: ServiceError?
        var inFlight: UUID?
        if live.state != .active && live.state != .paused {
            failure = noSession
        } else if text.count > 4000 || (text.isEmpty && input.turnId == nil) {
            failure = ServiceError("invalid_question", "Enter a question of up to 4,000 characters or select a finalized turn.")
        } else if attachments.count > 4 || Set(attachments.map(\.id)).count != attachments.count ||
                    (!attachments.isEmpty && (command != nil || trigger == .automatic)) {
            failure = ServiceError("invalid_attachments", "Select up to four approved attachments on the Mac.")
        } else if live.provider == nil || live.prepare == nil {
            failure = ServiceError("provider_unavailable", "Configure a generation provider on the Mac.")
        } else if let active, active.trigger == .manual || trigger == .automatic {
            inFlight = active.id
            failure = ServiceError("busy", "Another answer is streaming.", retryable: true)
        }
        let turn: (text: String, endMs: Int64)?
        if failure == nil, let turnId = input.turnId {
            turn = try store.database.read { db in
                let arguments: StatementArguments = [sessionId.uuidString, turnId.uuidString]
                let segments = try Row.fetchAll(db, sql: """
                    SELECT segment.text,turn.end_ms FROM segment JOIN turn ON turn.id=segment.turn_id AND turn.session_id=segment.session_id
                    WHERE segment.session_id=? AND turn.id=? ORDER BY segment.start_ms,segment.id
                    """, arguments: arguments)
                guard let first = segments.first else { return nil }
                return (segments.map { $0["text"] as String }.joined(separator: " "), first["end_ms"])
            }
            if turn?.text.isEmpty != false { failure = ServiceError("invalid_turn", "Select a finalized turn from this session.") }
        } else { turn = nil }
        if failure == nil, trigger == .automatic, let turnID = input.turnId {
            let exists = try store.database.read { db in
                try String.fetchOne(db, sql: """
                    SELECT id FROM generation WHERE session_id=? AND turn_id=? AND trigger='automatic'
                    """, arguments: [sessionId.uuidString, turnID.uuidString]) != nil
            }
            if exists { failure = ServiceError("duplicate_turn", "An automatic answer already exists for this turn.") }
        }
        if let failure {
            let result = CommandResult(generationId: inFlight, state: inFlight == nil ? nil : .running, error: failure)
            try remember(result, command: command, sessionID: sessionId, digest: hash)
            return result
        }
        guard let provider = live.provider, let prepare = live.prepare else { throw noSession }
        let id = UUID()
        let question = text.isEmpty ? turn?.text ?? "" : text
        let previous = active
        let result = CommandResult(generationId: id, state: .running, error: nil)
        let started = try store.database.write { db -> (GenerationInput, [SessionMessage]) in
            for attachment in attachments {
                try AttachmentStore.approve(attachment, sessionId: sessionId, in: db)
            }
            var events: [SessionMessage] = []
            if let previous {
                events.append(try Self.writeTerminal(db, sessionID: sessionId, generation: previous, state: .cancelled, error: nil))
            }
            let arguments: StatementArguments = [id.uuidString, sessionId.uuidString, input.turnId?.uuidString,
                                                  trigger.rawValue, question, live.config.provider, live.config.model,
                                                  SessionStore.timestamp()]
            try db.execute(sql: """
                INSERT INTO generation(id,session_id,turn_id,trigger,question_text,provider,model,state,answer_text,
                    provenance_json,started_at) VALUES(?,?,?,?,?,?,?,'running','','{}',?)
                """, arguments: arguments)
            try Self.saveReceipt(db, command: command, sessionID: sessionId, digest: hash, result: result)
            events.append(try SessionStore.appendEvent(db, sessionId: sessionId, type: "generation.started", payload: .object([
                "id": .string(id.uuidString), "trigger": .string(trigger.rawValue), "question": .string(question),
            ])))
            let recent = try String.fetchAll(db, sql: """
                SELECT text FROM segment WHERE session_id=? ORDER BY start_ms DESC,id DESC LIMIT 20
                """, arguments: [sessionId.uuidString]).reversed()
            let exchanges = try Row.fetchAll(db, sql: """
                SELECT question_text,answer_text FROM generation WHERE session_id=? AND state='completed'
                ORDER BY started_at DESC,id DESC LIMIT 8
                """, arguments: [sessionId.uuidString]).reversed().map {
                    PromptBuilder.Exchange(question: $0["question_text"], answer: $0["answer_text"])
                }
            let context = (text.isEmpty ? [] : turn.map { [$0.text] } ?? []) + Array(recent)
            return (GenerationInput(sessionId: sessionId, generationId: id, question: question, transcript: context,
                                    exchanges: exchanges, attachments: attachments.map(\.id)), events)
        }
        previous?.task?.cancel()
        previous?.broadcast?.cancel()
        active = ActiveGeneration(id: id, trigger: trigger)
        if let previous, let start = timing[previous.id]?.started {
            timing[previous.id]?.sample.terminalMs = Self.elapsedMs(since: start)
        }
        timing[id] = (.now, GenerationTimings(id: id, model: live.config.model, trigger: trigger.rawValue,
                                             provider: live.config.provider, transcriptionMode: live.captureTiming?.mode,
                                             captureOriginHostMs: live.captureTiming?.originHostMs,
                                             turnEndOffsetMs: turn?.endMs, generationStartOffsetMs: live.captureTiming?.offsetMs()))
        timingOrder.append(id)
        if timingOrder.count > 512 { timing[timingOrder.removeFirst()] = nil }
        for event in started.1 { publish(event) }
        active?.task = Task { [weak self] in
            do {
                let prepared = try await prepare(started.0)
                guard try await self?.pin(prepared, id: id, sessionId: sessionId) == true else { return }
                try Task.checkCancellation()
                let updates = try await provider.stream(prepared.request)
                for try await event in updates {
                    try Task.checkCancellation()
                    if await self?.generationEvent(event, id: id, sessionId: sessionId) != true { return }
                }
                await self?.generationFailed(ServiceError("provider_stream_incomplete", "The response ended early.", retryable: true),
                                             id: id, sessionId: sessionId)
            } catch is CancellationError {
                // The transition that initiated cancellation owns the terminal state.
            } catch let error as ProviderError {
                await self?.generationFailed(error.error, id: id, sessionId: sessionId)
            } catch let error as ServiceError {
                await self?.generationFailed(error, id: id, sessionId: sessionId)
            } catch {
                await self?.generationFailed(ServiceError("generation_failed", "The response could not be generated.", retryable: true),
                                             id: id, sessionId: sessionId)
            }
        }
        return result
    }

    func pin(_ prepared: PreparedGeneration, id: UUID, sessionId: UUID) throws -> Bool {
        guard !storageUnavailable, active?.id == id, live?.id == sessionId, prepared.request.id == id else { return false }
        let provenance = try Self.json(prepared.provenance)
        try store.database.write { db in
            try db.execute(sql: "UPDATE generation SET provenance_json=? WHERE id=? AND session_id=?",
                           arguments: [provenance, id.uuidString, sessionId.uuidString])
            for attachment in prepared.attachmentIds {
                try db.execute(sql: """
                    INSERT INTO generation_attachment SELECT session_id,?,id FROM attachment
                    WHERE id=? AND session_id=? AND state IN ('ready','ready_ocr')
                    """, arguments: [id.uuidString, attachment.uuidString, sessionId.uuidString])
                guard db.changesCount == 1 else {
                    throw ServiceError("attachment_unavailable", "An approved screenshot is no longer available.")
                }
            }
        }
        active?.sourceIDs = Set(prepared.request.includedSourceIDs)
        active?.sources = Self.storedSources(provenance).filter { prepared.request.includedSourceIDs.contains($0.id) }
        if let start = timing[id]?.started { timing[id]?.sample.preparationMs = Self.elapsedMs(since: start) }
        timing[id]?.sample.retrievalMs = prepared.retrievalMs
        timing[id]?.sample.includesImage = prepared.request.input.contains {
            if case .image = $0 { return true }
            return false
        }
        return true
    }

    func generationEvent(_ event: GenerationEvent, id: UUID, sessionId: UUID) -> Bool {
        guard !storageUnavailable, var item = active, item.id == id, live?.id == sessionId else { return false }
        do {
            switch event {
            case .textDelta(let text), .refusal(let text):
                let combined = item.text + text
                guard combined.utf8.count <= 80 * 1024,
                      (try? JSONEncoder().encode(combined).count).map({ $0 <= 120 * 1024 }) == true else {
                    generationFailed(ServiceError("response_too_large", "The answer exceeded the response size limit."),
                                     id: id, sessionId: sessionId)
                    return false
                }
                item.text = combined
                if let entry = timing[id], entry.sample.firstTextMs == nil, text.contains(where: { !$0.isWhitespace }) {
                    timing[id]?.sample.firstTextMs = Self.elapsedMs(since: entry.started)
                }
                if ContinuousClock.now - item.lastCheckpoint >= .seconds(1) {
                    let checkpoint = item.text
                    try store.database.write { db in
                        try db.execute(sql: "UPDATE generation SET answer_text=? WHERE session_id=? AND id=? AND state='running'",
                                       arguments: [checkpoint, sessionId.uuidString, id.uuidString])
                    }
                    item.lastCheckpoint = .now
                }
                if item.broadcast == nil {
                    item.broadcast = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(40))
                        guard !Task.isCancelled else { return }
                        await self?.broadcastDelta(id: id, sessionId: sessionId)
                    }
                }
                active = item
            case .usage(let usage):
                active?.usage = usage
            case .completion:
                _ = try finish(id, state: .completed)
                dispatchPending(sessionId: sessionId)
                return false
            }
        } catch {
            reportPersistenceProblem(sessionID: sessionId)
            return false
        }
        return true
    }

    func broadcastDelta(id: UUID, sessionId: UUID) {
        guard var item = active, item.id == id, live?.id == sessionId else { return }
        let delta = String(decoding: item.text.utf8.dropFirst(item.broadcastBytes), as: UTF8.self)
        let offset = item.broadcastBytes
        item.broadcastBytes = item.text.utf8.count
        item.broadcast = nil
        active = item
        if !delta.isEmpty {
            publish(SessionMessage(type: "generation.delta", sessionId: sessionId, payload: .object([
                "id": .string(id.uuidString), "text": .string(delta), "utf8Offset": .integer(Int64(offset)),
            ])))
        }
    }

    func generationFailed(_ error: ServiceError, id: UUID, sessionId: UUID) {
        guard active?.id == id, live?.id == sessionId else { return }
        do {
            _ = try finish(id, state: .failed, error: error)
            dispatchPending(sessionId: sessionId)
        } catch { reportPersistenceProblem(sessionID: sessionId) }
    }

    func finish(_ id: UUID, state: GenerationState, error: ServiceError? = nil, command: CommandContext? = nil,
                digest: String = "") throws -> CommandResult {
        guard let generation = active, generation.id == id, let live else {
            throw ServiceError("invalid_generation", "The generation is unavailable.")
        }
        let result = CommandResult(generationId: id, state: state, error: nil)
        let event = try store.database.write { db in
            let event = try Self.writeTerminal(db, sessionID: live.id, generation: generation, state: state, error: error)
            try Self.saveReceipt(db, command: command, sessionID: live.id, digest: digest, result: result)
            return event
        }
        generation.task?.cancel()
        generation.broadcast?.cancel()
        active = nil
        if let start = timing[id]?.started { timing[id]?.sample.terminalMs = Self.elapsedMs(since: start) }
        publish(event)
        return result
    }

    private static func writeTerminal(_ db: Database, sessionID: UUID, generation: ActiveGeneration, state: GenerationState,
                              error: ServiceError?) throws -> SessionMessage {
        let usage = try generation.usage.map { try json($0) }
        let text = generation.text.replacing(/\[source:([A-Za-z0-9:-]{1,100})\]/) { citation in
            generation.sourceIDs.contains(String(citation.1)) ? String(citation.0) : ""
        }
        try db.execute(sql: """
            UPDATE generation SET state=?,answer_text=?,failure_code=?,usage_json=?,ended_at=max(started_at,?)
            WHERE id=? AND session_id=? AND state='running'
            """, arguments: [state.rawValue, text, error?.code, usage, SessionStore.timestamp(),
                             generation.id.uuidString, sessionID.uuidString])
        return try SessionStore.appendEvent(db, sessionId: sessionID, type: "generation.terminal",
                                            payload: .encode(GenerationResult(id: generation.id, state: state,
                                                                               text: text, error: error,
                                                                               citations: citations(in: text, from: generation.sources))))
    }

    func dispatchPending(sessionId: UUID) {
        let latest = pending
        pending = nil
        guard let latest, latest.deadline > .now, live?.automatic == true, live?.state == .active else { return }
        do {
            _ = try request(AskInput(turnId: latest.id), trigger: .automatic, sessionId: sessionId, command: nil, attachments: [])
        } catch { reportPersistenceProblem(sessionID: sessionId) }
    }

    func receipt(_ command: CommandContext?, sessionID: UUID, digest: String) throws -> CommandResult? {
        guard let command else { return nil }
        return try store.database.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT payload_digest,result_json FROM command_receipt WHERE session_id=? AND client_grant_id=? AND command_id=?
                """, arguments: [sessionID.uuidString, command.grantId.uuidString, command.commandId.uuidString]) else { return nil }
            let savedHash: String = row["payload_digest"]
            guard savedHash == digest else {
                throw ServiceError("command_conflict", "This command ID was already used for different input.")
            }
            return try JSONDecoder().decode(CommandResult.self, from: Data((row["result_json"] as String).utf8))
        }
    }

    func remember(_ result: CommandResult, command: CommandContext?, sessionID: UUID, digest: String) throws {
        guard let command else { return }
        try store.database.write { db in
            try Self.saveReceipt(db, command: command, sessionID: sessionID, digest: digest, result: result)
        }
    }

    static func saveReceipt(_ db: Database, command: CommandContext?, sessionID: UUID, digest: String,
                            result: CommandResult) throws {
        guard let command else { return }
        try db.execute(sql: "INSERT INTO command_receipt VALUES(?,?,?,?,?)",
                       arguments: [sessionID.uuidString, command.grantId.uuidString, command.commandId.uuidString,
                                   digest, try Self.json(result)])
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    func digest(_ value: JSONValue, operation: String) throws -> String {
        let body = try Self.json(JSONValue(objectForDigest: operation, value: value))
        return SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private extension JSONValue {
    init(objectForDigest operation: String, value: Self) {
        self = .object(["operation": .string(operation), "payload": value])
    }
}
