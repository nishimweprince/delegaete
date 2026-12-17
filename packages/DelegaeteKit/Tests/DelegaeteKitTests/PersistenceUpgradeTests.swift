import Domain
import Foundation
import GRDB
import Persistence
import Session
import Testing

@Test func originalV1DatabasePreservesHistoryOnUpgrade() async throws {
    var repository = URL(filePath: #filePath).deletingLastPathComponent()
    for _ in 0..<4 { repository.deleteLastPathComponent() }
    let fixture = repository.appending(path: "fixtures/persistence/v1-history.sql")
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let session = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
    let path = directory.appending(path: "Delegaete.sqlite").path
    let sql = try String(contentsOf: fixture, encoding: .utf8)
    do {
        let original = try DatabaseQueue(path: path)
        try await original.write { db in try db.execute(sql: sql) }
    }

    let store = try SessionStore(directory: directory)
    try await store.recover()
    let history = try await store.history()
    #expect(history.map(\.id) == [session.uuidString])
    let saved = try #require(history.first)
    #expect(saved.profileName == "Original workspace")
    #expect(saved.state == .ended)
    #expect(saved.endedAt == 4000)

    let coordinator = SessionCoordinator(store: store)
    let transcript = try await coordinator.transcript(sessionId: session, before: nil, historical: true)
    #expect(transcript.segments.map(\.text) == ["How should retries work?"])
    #expect(transcript.segments.first?.turnId?.uuidString == "00000000-0000-4000-8000-000000000002")
    let gaps = try await coordinator.historicalAudioGaps(sessionId: session)
    #expect(gaps.count == 1)
    #expect(gaps.first?.startMs == 300)
    #expect(gaps.first?.endMs == 500)
    let answers = try await coordinator.answers(sessionId: session)
    #expect(answers.count == 1)
    #expect(answers.first?.text == "Use capped backoff [source:fixture:0].")
    #expect(answers.first?.citations?.first?.filename == "notes.md")

    let next = try await coordinator.begin(.init(profileName: "Updated workspace", configuration: "{}", consent: true,
                                                 automatic: false, manualOnly: true, provider: "", model: ""))
    try await coordinator.transition(.ending, sessionId: next)
    try await coordinator.transition(.ended, sessionId: next)
    #expect(Set(try await store.history().map(\.id)) == [session.uuidString, next.uuidString])
    let violations = try await store.database.read { db in
        try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
    }
    #expect(violations == 0)
}
