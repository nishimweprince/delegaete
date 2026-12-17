import Domain
import Foundation
@testable import Generation
import Testing

@Test func mlxStreamsTextFromPrivateWorker() async throws {
    let runtime = try mlxFixture(output: #"printf '%s\n' '{"text":"Local "}' '{"text":"answer\u2713"}' '{"done":true}'"#)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let provider = try MLXGenerationProvider(runtime: runtime)
    let limits = try provider.capabilities(for: MLXGenerationProvider.modelID)
    #expect(limits.auth == .none)
    #expect(!limits.images)
    let stream = try await provider.stream(fixtureRequest)
    var events: [GenerationEvent] = []
    for try await event in stream { events.append(event) }
    #expect(events == [.textDelta("Local "), .textDelta("answer✓"), .completion])
}

@Test(arguments: [false, true]) func mlxStopsStalledWorker(afterText: Bool) async throws {
    let prefix = afterText ? #"printf '%s\n' '{"text":"Partial"}'"# : ""
    let runtime = try mlxFixture(output: prefix + "\nexec /bin/sleep 15")
    defer { try? FileManager.default.removeItem(at: runtime) }
    let provider = try MLXGenerationProvider(runtime: runtime, firstTextTimeout: afterText ? .seconds(10) : .seconds(1),
                                             inactivityTimeout: .seconds(1))
    let start = ContinuousClock.now
    let stream = try await provider.stream(fixtureRequest)
    var events: [GenerationEvent] = []
    do {
        for try await event in stream { events.append(event) }
        Issue.record("Expected the stalled worker to time out")
    } catch let error as ServiceError {
        #expect(error.code == "provider_timeout")
        #expect(error.retryable)
    }
    #expect(events == (afterText ? [.textDelta("Partial")] : []))
    #expect(start.duration(to: .now) < .seconds(8))
}

private var fixtureRequest: GenerationRequest {
    GenerationRequest(id: UUID(), model: MLXGenerationProvider.modelID, instructions: ["Answer briefly."],
                      input: [.text("fixture request")], contextLimit: 8192, maxOutputTokens: 16)
}

private func mlxFixture(output: String) throws -> URL {
    let runtime = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let bin = runtime.appending(path: "venv/bin")
    let model = runtime.appending(path: "model")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    let python = bin.appending(path: "python")
    let fixture = #"""
        #!/bin/sh
        input=$(/bin/cat)
        [ "$HF_HUB_OFFLINE" = 1 ] || exit 1
        case "$input" in
            *"fixture request"*) ;;
            *) exit 1 ;;
        esac
        \#(output)
        """#
    try fixture.write(to: python, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
    try Data().write(to: model.appending(path: "model.safetensors"))
    try Data().write(to: runtime.appending(path: ".ready"))

    return runtime
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DELEGAETE_MLX_SMOKE_RUNTIME"] != nil))
func mlxGeneratesWithInstalledModel() async throws {
    let runtime = try #require(ProcessInfo.processInfo.environment["DELEGAETE_MLX_SMOKE_RUNTIME"])
    let provider = try MLXGenerationProvider(runtime: URL(filePath: runtime))
    let request = GenerationRequest(id: UUID(), model: MLXGenerationProvider.modelID, instructions: ["Answer briefly."],
                                    input: [.text("What is 2 plus 2? Respond with the number.")],
                                    contextLimit: 8192, maxOutputTokens: 16)
    let stream = try await provider.stream(request)
    var answer = ""
    var completed = false
    for try await event in stream {
        if case .textDelta(let token) = event { answer += token }
        if event == .completion { completed = true }
    }
    #expect(completed)
    #expect(answer.contains("4"))
}
