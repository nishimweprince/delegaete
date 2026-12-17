import Domain
import Foundation
@testable import Generation
import Testing
import Vapor

private func providerFixture(_ file: String) throws -> Data {
    var root = URL(filePath: #filePath).deletingLastPathComponent()
    for _ in 0..<4 { root.deleteLastPathComponent() }
    return try Data(contentsOf: root.appending(path: "fixtures/provider-streams").appending(path: file))
}

private let imageBytes = Data([0xff, 0xd8, 0xff, 0xd9])

private func imageRequest(model: String = "fixture") -> GenerationRequest {
    GenerationRequest(id: UUID(), model: model, instructions: ["app policy", "profile policy"],
                      input: [.text("Synthetic question"), .image(imageBytes, mediaType: "image/jpeg")],
                      contextLimit: 8192, maxOutputTokens: 100)
}

@Test func openAIWireRequestAndResponseFixture() throws {
    let provider = try HTTPGenerationProvider(adapter: .openAI, key: "fixture-key",
                                             capabilities: .init(images: true))
    let request = try provider.streamingRequest(for: imageRequest())
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    #expect(body == .object([
        "model": .string("fixture"), "stream": .bool(true), "store": .bool(false),
        "instructions": .string("app policy\n\nprofile policy"), "max_output_tokens": .integer(100),
        "input": .array([.object(["role": .string("user"), "content": .array([
            .object(["type": .string("input_text"), "text": .string("Synthetic question")]),
            .object(["type": .string("input_image"), "image_url": .string("data:image/jpeg;base64,/9j/2Q=="),
                     "detail": .string("auto")]),
        ])])]),
    ]))
    var parser = SSEParser(adapter: .openAI)
    var events: [GenerationEvent] = []
    for line in try String(decoding: providerFixture("openai-responses.sse"), as: UTF8.self).components(separatedBy: "\n") {
        events.append(contentsOf: try parser.consume(line))
    }
    #expect(events == [.textDelta("Use idempotency keys."),
                       .usage(.object(["input_tokens": .integer(37), "output_tokens": .integer(6)])), .completion])
}

private actor ProviderRequests {
    var payloads: [JSONValue] = []
    var redirectHits = 0
    func accept(_ payload: JSONValue) { payloads.append(payload) }
    func recordRedirect() { redirectHits += 1 }
}

@Test(.timeLimit(.minutes(1)))
func compatibleProviderStreamsImagesAndRejectsRedirects() async throws {
    let streamFixture = try providerFixture("chat-completions.sse")
    let recorder = ProviderRequests()
    let server = try await Application.make(.testing)
    do {
        server.http.server.configuration.hostname = "127.0.0.1"
        server.http.server.configuration.port = 0
        server.get("v1", "models") { request -> Response in
            guard request.headers.first(name: .authorization) == "Bearer fixture-key" else {
                return Response(status: .unauthorized)
            }
            return Response(status: .ok, headers: ["Content-Type": "application/json"],
                            body: .init(string: #"{"data":[{"id":"fixture"}]}"#))
        }
        server.post("v1", "chat", "completions") { request async throws -> Response in
            guard request.headers.first(name: .authorization) == "Bearer fixture-key",
                  let body = request.body.data else { return Response(status: .unauthorized) }
            let payload = try JSONDecoder().decode(JSONValue.self, from: Data(body.readableBytesView))
            guard case .object(let fields) = payload else { return Response(status: .badRequest) }
            switch fields["model"] {
            case .string("throttle"):
                return Response(status: .tooManyRequests,
                                headers: ["Retry-After": "2", "x-request-id": "upstream-private-id"])
            case .string("redirect"):
                return Response(status: .temporaryRedirect, headers: ["Location": "/redirect-target"])
            case .string("stall"):
                try await Task.sleep(for: .seconds(1))
                return Response(status: .ok, headers: ["Content-Type": "text/event-stream"],
                                body: .init(data: streamFixture))
            default:
                await recorder.accept(payload)
                return Response(status: .ok, headers: ["Content-Type": "text/event-stream"],
                                body: .init(data: streamFixture))
            }
        }
        server.post("redirect-target") { _ async -> Response in
            await recorder.recordRedirect()
            return Response(status: .unauthorized)
        }
        try await server.asyncBoot()
        try await server.server.start(address: nil)
        let port = try #require(server.http.server.shared.localAddress?.port)
        let endpoint = try #require(URL(string: "http://127.0.0.1:\(port)/v1"))
        let provider = try HTTPGenerationProvider(adapter: .compatible, endpoint: endpoint, key: "fixture-key",
                                                  capabilities: .init(images: true, discovery: true))
        #expect(try await provider.listModels().map(\.id) == ["fixture"])
        var events: [GenerationEvent] = []
        for try await event in try await provider.stream(imageRequest()) { events.append(event) }
        #expect(events == [.textDelta("Use bounded retries."), .completion])
        let payloads = await recorder.payloads
        #expect(payloads == [.object([
            "model": .string("fixture"), "stream": .bool(true), "max_tokens": .integer(100),
            "messages": .array([
                .object(["role": .string("system"), "content": .string("app policy\n\nprofile policy")]),
                .object(["role": .string("user"), "content": .array([
                    .object(["type": .string("text"), "text": .string("Synthetic question")]),
                    .object(["type": .string("image_url"),
                             "image_url": .object(["url": .string("data:image/jpeg;base64,/9j/2Q==")])]),
                ])]),
            ]),
        ])])
        do {
            for try await _ in try await provider.stream(imageRequest(model: "throttle")) {}
            Issue.record("Expected upstream throttling to fail the stream")
        } catch let failure as ProviderError {
            #expect(failure.error.code == "provider_throttled")
            #expect(failure.error.retryable)
            #expect(failure.error.retryAfterMs == 2000)
            #expect(failure.requestId?.count == 16)
            #expect(failure.requestId != "upstream-private-id")
        }
        await #expect(throws: ProviderError.self) {
            for try await _ in try await provider.stream(imageRequest(model: "redirect")) {}
        }
        #expect(await recorder.redirectHits == 0)

        let tuned = try HTTPGenerationProvider(adapter: .compatible, endpoint: endpoint, key: "fixture-key",
                                               capabilities: .init(images: true), firstTextTimeout: .milliseconds(150),
                                               inactivityTimeout: .seconds(120))
        let stalled = imageRequest(model: "stall")
        #expect(try tuned.streamingRequest(for: stalled).timeoutInterval > 120)
        do {
            for try await _ in try await tuned.stream(stalled) {
                Issue.record("The stalled provider emitted text after the configured deadline.")
            }
            Issue.record("Expected the configured first-text timeout to fail the stream.")
        } catch let failure as ServiceError {
            #expect(failure.code == "provider_timeout")
            #expect(failure.retryable)
        }
        await server.server.shutdown()
        try await server.asyncShutdown()
    } catch {
        await server.server.shutdown()
        try? await server.asyncShutdown()
        throw error
    }
}
