import ContextIndex
import Domain
import Foundation
import GRDB
import Generation
import Persistence
import Testing

@Test func retrievalScopesMatchesAndReconcilesFileRemoval() async throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = try SessionStore(directory: temp.appending(path: "store"))
    let index = WorkspaceIndex(store: store)
    let input = temp.appending(path: "first/context")
    let other = temp.appending(path: "other/context")
    try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    let firstDoc = input.appending(path: "first.md")
    try "# Retries\n\nUse capped backoff for retries of idempotent requests.".write(to: firstDoc, atomically: true, encoding: .utf8)
    try "Private example about retries in the other workspace."
        .write(to: other.appending(path: "other.txt"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: input.appending(path: "linked.md"),
                                                withDestinationURL: other.appending(path: "other.txt"))
    let firstID = UUID()
    let otherID = UUID()
    try await store.database.write { db in
        for id in [firstID, otherID] {
            try db.execute(sql: """
                INSERT INTO profile(id,name,folder_bookmark,config_json,created_at) VALUES (?, 'Fixture', ?, '{}', 0)
                """, arguments: [id.uuidString, Data()])
        }
    }
    let previous = try await index.refresh(profile: firstID, directory: input.deletingLastPathComponent())
    _ = try await index.refresh(profile: otherID, directory: other.deletingLastPathComponent())
    let found = try await index.retrieve(profile: firstID, query: #"retries "OR"*"#, maxChunks: 6, maxTokens: 1800)
    #expect(found.sources.map(\.filename) == ["first.md"])
    #expect(found.sources.first?.locator == "Retries")
    #expect(found.revision == previous.revision)
    try FileManager.default.removeItem(at: firstDoc)
    let next = try await index.refresh(profile: firstID, directory: input.deletingLastPathComponent())
    #expect(next.revision == previous.revision + 1)
    #expect(try await index.retrieve(profile: firstID, query: "retries", maxChunks: 6, maxTokens: 1800).sources.isEmpty)
}

@Test func exampleProfileAndPromptBudget() throws {
    var repository = URL(filePath: #filePath).deletingLastPathComponent()
    for _ in 0..<4 { repository.deleteLastPathComponent() }
    let profile = try WorkspaceFolder.load(repository.appending(path: "examples/workspaces/software-engineer"))
    #expect(profile.configuration.language == "en")
    let prompt = try PromptBuilder.build(id: UUID(), model: "fixture", system: "profile policy",
                                         fragments: ["first fragment", "second fragment"], style: "last setting",
                                         question: "What is a good retry policy?", turns: [], exchanges: [],
                                         sources: [.init(id: "short", text: "Cap retry attempts."),
                                                   .init(id: "large", text: String(repeating: "context ", count: 1000))],
                                         ocr: [], images: [], capabilities: .init(contextLimit: 1200, outputLimit: 200),
                                         maxOutput: 100)
    #expect(prompt.instructions.dropFirst() == ["profile policy", "first fragment", "second fragment", "last setting"])
    #expect(prompt.includedSourceIDs == ["short"])
}
