@testable import CompanionServer
import Domain
import Foundation
import Generation
import os
import Testing
import Transcription

@Test func sessionTransitionsAndPCM() throws {
    #expect(SessionState.idle.permits(.starting))
    #expect(!SessionState.paused.permits(.ended))
    #expect(!SessionState.ended.permits(.active))
    let samples: [Float] = [-2, -0.5, 0, 0.5, 2, .nan] + Array(repeating: 0, count: 314)
    let frame = try #require(AudioFrame(source: .local, epoch: UUID(), sampleOffset: 320, samples: samples))
    #expect(frame.startMs == 20)
    #expect(frame.pcm16.starts(with: [0, 128, 0, 192, 0, 0, 0, 64, 255, 127, 0, 0]))
}

@Test func replayedFinalAndQuestionClassification() throws {
    var decoder = DeepgramDecoder(source: .remote, epoch: UUID(), originMs: 100)
    let data = Data(#"{"type":"Results","start":0,"duration":1,"is_final":true,"speech_final":true,"channel":{"alternatives":[{"transcript":"Walk me through the design.","confidence":0.9,"words":[{"start":0.25,"end":0.75}]}]}}"#.utf8)
    let events = try decoder.decode(data)
    guard case .final(let final) = events.first else {
        Issue.record("The first update should commit a final segment.")
        return
    }
    #expect(final.startMs == 350)
    #expect(final.endMs == 850)
    #expect(try decoder.decode(data).isEmpty)
    #expect(QuestionClassifier.isEligible(final.text, complete: true, confidence: final.confidence))
    #expect(!QuestionClassifier.isEligible(final.text, complete: false, confidence: final.confidence))
}

@Test func providerStreamEvents() throws {
    var parser = SSEParser(adapter: .openAI)
    #expect(try parser.consume(#"data: {"type":"response.output_text.delta","delta":"first"}"#).isEmpty)
    #expect(try parser.consume("") == [.textDelta("first")])
    _ = try parser.consume(#"data: {"type":"response.completed","response":{"usage":{"input_tokens":25}}}"#)
    #expect(try parser.consume("") == [.usage(.object(["input_tokens": .integer(25)])), .completion])
}

@Test func invitationIsSingleUseAndGrantIsScoped() async throws {
    let pairing = Pairing()
    let invitation = try await pairing.invite()
    let exchange = try await pairing.exchange(token: invitation.token, deviceLabel: "Phone")
    await #expect(throws: ServiceError.self) {
        _ = try await pairing.exchange(token: invitation.token, deviceLabel: "Other device")
    }
    guard case .pending = try await pairing.claim(ticket: exchange.ticket) else {
        Issue.record("Claim must wait for Mac approval.")
        return
    }
    try await pairing.approve(code: exchange.displayCode)
    guard case .approved(let cookie, nil) = try await pairing.claim(ticket: exchange.ticket) else {
        Issue.record("Expected a grant awaiting the next session.")
        return
    }
    let id = UUID()
    await pairing.setSession(id)
    #expect(await pairing.validate(cookie: cookie)?.sessionId == id)
    await pairing.setSession(nil)
    #expect(await pairing.validate(cookie: cookie) == nil)
}

@Test func pairingExpiresInvitationsTicketsAndSocketsAtTheirDeadlines() async throws {
    let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    let closed = OSAllocatedUnfairLock(initialState: 0)
    let pairing = Pairing(now: { clock.withLock { $0 } })

    let expired = try await pairing.invite()
    clock.withLock { $0 += .seconds(120) }
    await #expect(throws: ServiceError.self) {
        _ = try await pairing.exchange(token: expired.token, deviceLabel: "Fixture phone")
    }

    let invitation = try await pairing.invite()
    clock.withLock { $0 += .seconds(119) }
    let ticket = try await pairing.exchange(token: invitation.token, deviceLabel: "Fixture phone")
    try await pairing.approve(code: ticket.displayCode)
    clock.withLock { $0 += .seconds(120) }
    await #expect(throws: ServiceError.self) { _ = try await pairing.claim(ticket: ticket.ticket) }
    #expect(await pairing.requests().isEmpty)

    let session = UUID()
    await pairing.setSession(session)
    let fresh = try await pairing.invite()
    let exchange = try await pairing.exchange(token: fresh.token, deviceLabel: "Fixture phone")
    try await pairing.approve(code: exchange.displayCode)
    guard case .approved(let cookie, let sessionID) = try await pairing.claim(ticket: exchange.ticket) else {
        Issue.record("Expected a grant for the active session.")
        return
    }
    #expect(sessionID == session)
    let grant = try #require(await pairing.validate(cookie: cookie))
    let deadline = clock.withLock { $0.advanced(by: .seconds(8 * 3600)) }
    #expect(await pairing.socketDeadline(grantID: grant.id, sessionID: session) == deadline)
    let socket = UUID()
    let registered = await pairing.registerSocket(grantID: grant.id, socketID: socket) {
        closed.withLock { $0 += 1 }
    }
    #expect(registered)
    clock.withLock { $0 = deadline.advanced(by: .milliseconds(-1)) }
    #expect(await pairing.authorizesSocket(grantID: grant.id, sessionID: session))
    clock.withLock { $0 = deadline }
    #expect(await pairing.validate(cookie: cookie) == nil)
    #expect(await pairing.socketDeadline(grantID: grant.id, sessionID: session) == nil)
    #expect(closed.withLock { $0 } == 1)
}
