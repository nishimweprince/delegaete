import Domain
import Foundation
import Testing

@Test func sharedWebSocketFixtureRoundTripsInSwift() throws {
    var repository = URL(filePath: #filePath).deletingLastPathComponent()
    for _ in 0..<4 { repository.deleteLastPathComponent() }
    let data = try Data(contentsOf: repository.appending(path: "contracts/websocket/fixtures/live-flow.json"))
    let decoder = JSONDecoder()
    let original = try decoder.decode([JSONValue].self, from: data)
    let messages = try decoder.decode([SessionMessage].self, from: data)
    let encoded = try decoder.decode([JSONValue].self, from: JSONEncoder().encode(messages))
    #expect(encoded == original)
    #expect(messages.map(\.type) == ["client.hello", "session.snapshot", "transcript.final", "generation.started",
                                       "generation.delta", "generation.delta", "generation.terminal"])
}
