import Domain
import Foundation
import Testing
import Transcription

private actor SpeechFixture: Transcriber {
    nonisolated let updates: AsyncStream<TranscriptionUpdate>
    private let output: AsyncStream<TranscriptionUpdate>.Continuation
    private(set) var frames: [AudioFrame] = []
    private var rejectedSource: AudioSource?

    init() { (updates, output) = AsyncStream.makeStream() }

    func prepare(_ configuration: TranscriberConfiguration) {}
    func start(source: AudioSource, epoch: UUID) {}
    func stop(source: AudioSource) {}
    func finish() { output.finish() }

    func rejectNextFrame(from source: AudioSource) { rejectedSource = source }

    func push(_ frame: AudioFrame) throws {
        if frame.source == rejectedSource {
            rejectedSource = nil
            throw ServiceError("fixture_disconnect", "Synthetic cloud disconnect.")
        }
        frames.append(frame)
    }

    func emitFinal(for frame: AudioFrame, text: String) -> TranscriptSegment {
        let result = TranscriptSegment(id: UUID(), turnId: nil, source: frame.source, sourceEpoch: frame.epoch,
                                       startMs: frame.startMs, endMs: frame.startMs + 20, text: text)
        output.yield(.final(result))
        return result
    }
}

private func speechFrame(_ source: AudioSource, capture: UUID, index: Int = 0) throws -> AudioFrame {
    try #require(AudioFrame(source: source, epoch: capture, sampleOffset: Int64(index * AudioFrame.sampleCount),
                            samples: Array(repeating: 0, count: AudioFrame.sampleCount)))
}

private let localSpeechConfig = TranscriberConfiguration(model: "base.en")
private let cloudSpeechConfig = TranscriberConfiguration(model: "nova-3")

@Test(.timeLimit(.minutes(1))) func hybridStartsLocallyWithoutCloudCredentials() async throws {
    let local = SpeechFixture()
    let speech = LiveTranscription(mode: .cloudWithLocalFallback, local: local, cloud: nil)
    try await speech.prepare(local: localSpeechConfig, cloud: cloudSpeechConfig)
    var events = speech.updates.makeAsyncIterator()

    for track in AudioSource.allCases {
        try await speech.push(speechFrame(track, capture: UUID()))
        guard case .health(let source, .ready, "local_fallback") = await events.next() else {
            Issue.record("Expected the track to start on the local engine.")
            return
        }
        #expect(source == track)
    }
    #expect(await local.frames.map(\.source) == AudioSource.allCases)
    await speech.finish()
}

@Test func cloudOnlyRequiresCloudConfiguration() async throws {
    let speech = LiveTranscription(mode: .cloud, local: nil, cloud: nil)
    await #expect(throws: ServiceError("cloud_stt_unavailable", "Configure the Deepgram key and model.")) {
        try await speech.prepare(local: localSpeechConfig, cloud: cloudSpeechConfig)
    }
}

@Test(.timeLimit(.minutes(1))) func losingOneCaptureSourceLeavesTheOtherTrackRunning() async throws {
    let local = SpeechFixture()
    let speech = LiveTranscription(mode: .local, local: local, cloud: nil)
    try await speech.prepare(local: localSpeechConfig, cloud: cloudSpeechConfig)
    let capture = UUID()
    try await speech.push(speechFrame(.remote, capture: capture))
    try await speech.push(speechFrame(.local, capture: capture))
    await speech.loseSource(.remote, reason: "call_application_closed")
    await speech.loseSource(.remote, reason: "duplicate_capture_callback")
    try await speech.push(speechFrame(.remote, capture: capture, index: 1))
    try await speech.push(speechFrame(.local, capture: capture, index: 1))
    #expect(await local.frames.map(\.source) == [.remote, .local, .local])
    await speech.finish()

    var statuses: [String] = []
    var gapCount = 0
    for await update in speech.updates {
        switch update {
        case .health(.remote, .unavailable, let reason): statuses.append(reason ?? "")
        case .gap(.remote, _, _, _): gapCount += 1
        default: break
        }
    }
    #expect(statuses == ["call_application_closed"])
    #expect(gapCount == 1)
}

@Test(.timeLimit(.minutes(1))) func hybridDisconnectChangesOnlyTheAffectedTrack() async throws {
    let local = SpeechFixture()
    let cloud = SpeechFixture()
    let speech = LiveTranscription(mode: .cloudWithLocalFallback, local: local, cloud: cloud)
    try await speech.prepare(local: localSpeechConfig, cloud: cloudSpeechConfig)
    var events = speech.updates.makeAsyncIterator()
    let remoteCapture = UUID()
    let microphoneCapture = UUID()
    try await speech.push(speechFrame(.remote, capture: remoteCapture))
    try await speech.push(speechFrame(.local, capture: microphoneCapture))
    guard case .health(.remote, .ready, _) = await events.next(),
          case .health(.local, .ready, _) = await events.next() else {
        Issue.record("Expected both tracks to start on the cloud engine.")
        return
    }
    let original = await cloud.frames
    let remote = try #require(original.first)
    let microphone = try #require(original.last)
    let committed = await cloud.emitFinal(for: remote, text: "Committed cloud text")
    guard case .final(let observed) = await events.next() else {
        Issue.record("Expected the cloud final before the disconnect.")
        return
    }
    #expect(observed == committed)

    await cloud.rejectNextFrame(from: .remote)
    try await speech.push(speechFrame(.remote, capture: remoteCapture, index: 1))
    try await speech.push(speechFrame(.local, capture: microphoneCapture, index: 1))
    try await speech.push(speechFrame(.remote, capture: remoteCapture, index: 2))
    guard case .health(.remote, .degraded, "local_fallback") = await events.next(),
          case .gap(.remote, let start, let end, "cloud_to_local") = await events.next(),
          case .health(.remote, .ready, "local_fallback") = await events.next() else {
        Issue.record("Expected a recovery gap on the failing track.")
        return
    }
    #expect(start == 20)
    #expect(end == 40)
    let recovered = try #require(await local.frames.first)
    let unaffected = try #require(await cloud.frames.last)
    #expect(recovered.source == .remote)
    #expect(recovered.epoch != remote.epoch)
    #expect(unaffected.source == .local)
    #expect(unaffected.epoch == microphone.epoch)

    _ = await cloud.emitFinal(for: remote, text: "Late final from the disconnected epoch")
    let otherFinal = await cloud.emitFinal(for: unaffected, text: "Uninterrupted microphone text")
    guard case .final(let next) = await events.next() else {
        Issue.record("Expected the unaffected cloud track to continue.")
        return
    }
    #expect(next == otherFinal)
    await speech.finish()
}
