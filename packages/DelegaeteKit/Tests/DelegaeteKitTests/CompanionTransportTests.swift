@testable import CompanionServer
import Domain
import Foundation
import Generation
import Persistence
import Security
import Session
import Testing
import Vapor

private final class LoopbackTrust: NSObject, URLSessionDelegate {
    private let certificateData: Data

    init(_ certificateData: Data) { self.certificateData = certificateData }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust,
              let ca = SecCertificateCreateWithData(nil, certificateData as CFData),
              SecTrustSetAnchorCertificates(trust, [ca] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil)
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

@Test(.timeLimit(.minutes(1)))
func loopbackHTTPSPairingAndWebSocketResync() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let assets = directory.appending(path: "web")
    try FileManager.default.createDirectory(at: assets.appending(path: "assets"), withIntermediateDirectories: true)
    try Data("test shell".utf8).write(to: assets.appending(path: "index.html"))
    let store = try SessionStore(directory: directory.appending(path: "db"))
    let coordinator = SessionCoordinator(store: store)
    let id = try await coordinator.begin(SessionStart(profileName: "Loopback", configuration: "{}", consent: true,
                                                      automatic: false, manualOnly: true, provider: "fixture", model: "fixture"),
                                         provider: FixtureProvider()) { input in
        PreparedGeneration(request: GenerationRequest(id: input.generationId, model: "fixture", instructions: [],
                                                       input: [.text(input.question)], contextLimit: 8192, maxOutputTokens: 100))
    }
    try await coordinator.transition(.active, sessionId: id)
    let pairing = Pairing()
    await pairing.setSession(id)
    let identity = try CompanionCertificateAuthority.loopbackIdentity()
    let port = Int.random(in: 49152...65535)
    let origin = try #require(URL(string: "https://127.0.0.1:\(port)"))
    let server = try await Application.make(.testing)
    do {
        server.http.server.configuration.hostname = "127.0.0.1"
        server.http.server.configuration.port = port
        server.http.server.configuration.tlsConfiguration = identity.tls
        server.http.server.configuration.supportVersions = [.one]
        try CompanionRoutes(origin: origin, assets: assets, pairing: pairing, coordinator: coordinator).register(server)
        try await server.asyncBoot()
        try await server.server.start(address: nil)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        let client = URLSession(configuration: configuration, delegate: LoopbackTrust(identity.certificate), delegateQueue: nil)
        defer { client.invalidateAndCancel() }

        func request(_ path: String, body: [String: String]? = nil, allowed: Bool = true) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: origin.appending(path: path))
            if let body {
                request.httpMethod = "POST"
                request.setValue(allowed ? origin.absoluteString : "https://localhost", forHTTPHeaderField: "Origin")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(body)
            }
            let (data, response) = try await client.data(for: request)
            return (data, try #require(response as? HTTPURLResponse))
        }

        let sessionPath = "api/v1/session"
        let exchangePath = "api/v1/pair/exchange"
        let claimPath = "api/v1/pair/claim"
        #expect(try await request(sessionPath).1.statusCode == 401)
        let invite = try await pairing.invite()
        let body = ["token": invite.token, "deviceLabel": "Fixture client"]
        #expect(try await request(exchangePath, body: body, allowed: false).1.statusCode == 403)
        let exchange = try await request(exchangePath, body: body)
        #expect(exchange.1.statusCode == 202)
        let ticket = try JSONDecoder().decode(Pairing.Exchange.self, from: exchange.0)
        #expect(try await request(claimPath, body: ["ticket": ticket.ticket]).1.statusCode == 202)
        try await pairing.approve(code: ticket.displayCode)
        let claim = try await request(claimPath, body: ["ticket": ticket.ticket])
        #expect(claim.1.statusCode == 200)
        let cookie = try #require(claim.1.value(forHTTPHeaderField: "Set-Cookie"))
        #expect(cookie.contains("Secure"))
        #expect(cookie.contains("HttpOnly"))
        #expect(try await request(sessionPath).1.statusCode == 200)

        var socketURL = try #require(URLComponents(url: origin.appending(path: "api/v1/ws"), resolvingAgainstBaseURL: false))
        socketURL.scheme = "wss"
        var socketRequest = URLRequest(url: try #require(socketURL.url))
        socketRequest.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        socketRequest.setValue("delegaete.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let socket = client.webSocketTask(with: socketRequest)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        try await socket.send(.string(#"{"v":1,"type":"client.hello","payload":{"sessionId":null,"afterSeq":null}}"#))
        func next(on connection: URLSessionWebSocketTask? = nil) async throws -> SessionMessage {
            let message = try await (connection ?? socket).receive()
            guard case .string(let text) = message else { throw ServiceError("fixture", "Expected a text frame.") }
            return try JSONDecoder().decode(SessionMessage.self, from: Data(text.utf8))
        }
        #expect(try await next().type == "session.snapshot")
        #expect(try await next().type == "session.ready")
        try await coordinator.recordGap(.remote, startMs: 250, endMs: 750, reason: "source_reroute", sessionId: id)
        #expect(try await next().type == "transcript.gap")

        let ask = try await coordinator.ask(.init(text: "How would you handle retries?"), sessionId: id)
        let answerID = try #require(ask.generationId)
        #expect(try await next().type == "generation.started")
        var event = try await next()
        if event.type == "generation.delta" { event = try await next() }
        #expect(event.type == "generation.terminal")
        let generation = try #require(await coordinator.generationTimings().first)
        #expect(generation.id == answerID)
        #expect(generation.observedBrowserPaintMs == nil)

        let paint = SessionMessage(type: "generation.paint", sessionId: id, payload: .object(["id": .string(answerID.uuidString)]))
        try await socket.send(.string(String(decoding: try JSONEncoder().encode(paint), as: UTF8.self)))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var observed = await coordinator.generationTimings().first?.observedBrowserPaintMs
        while observed == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            observed = await coordinator.generationTimings().first?.observedBrowserPaintMs
        }
        let elapsed = try #require(observed)
        let firstText = try #require(generation.firstTextMs)
        #expect(elapsed >= firstText)

        let cursor = try #require(event.seq)
        let commandID = UUID()
        let askMessage = SessionMessage(type: "ask.create", sessionId: id, commandId: commandID,
                                        payload: .object(["text": .string("A companion request with a lost acknowledgment.")]))
        let command = String(decoding: try JSONEncoder().encode(askMessage), as: UTF8.self)
        try await socket.send(.string(command))
        // Wait for the durable effect without reading the acknowledgment from the first socket.
        let answerDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        var answers = try await coordinator.answers(sessionId: id)
        while answers.count < 2, ContinuousClock.now < answerDeadline {
            try await Task.sleep(for: .milliseconds(10))
            answers = try await coordinator.answers(sessionId: id)
        }
        let recovered = try #require(answers.first(where: { $0.id != answerID }))
        #expect(recovered.state == .completed)
        socket.cancel(with: .goingAway, reason: nil)

        let reconnected = client.webSocketTask(with: socketRequest)
        reconnected.resume()
        defer { reconnected.cancel(with: .goingAway, reason: nil) }
        let hello = SessionMessage(type: "client.hello", payload: .object([
            "sessionId": .string(id.uuidString), "afterSeq": .integer(cursor),
        ]))
        try await reconnected.send(.string(String(decoding: try JSONEncoder().encode(hello), as: UTF8.self)))
        #expect(try await next(on: reconnected).type == "generation.started")
        let terminal = try await next(on: reconnected)
        #expect(terminal.type == "generation.terminal")
        #expect(try terminal.payload.decode(GenerationResult.self).id == recovered.id)
        #expect(try await next(on: reconnected).type == "session.ready")
        try await reconnected.send(.string(command))
        let acknowledgment = try await next(on: reconnected)
        #expect(acknowledgment.type == "command.ack")
        #expect(acknowledgment.commandId == commandID)
        #expect(try acknowledgment.payload.decode(CommandResult.self).generationId == recovered.id)
        #expect(await coordinator.generationTimings().count == 2)

        let grant = try #require(await pairing.devices().first)
        await pairing.revoke(grant.id)
        await #expect(throws: (any Error).self) { _ = try await reconnected.receive() }
        #expect(try await request(sessionPath).1.statusCode == 401)
        await server.server.shutdown()
        try await server.asyncShutdown()
    } catch {
        await pairing.reset()
        await server.server.shutdown()
        try? await server.asyncShutdown()
        throw error
    }
}
