import Domain
import Foundation
import WhisperBridge

public actor LocalTranscriber: Transcriber {
    public struct QueueMetrics: Encodable, Sendable {
        public fileprivate(set) var peakPendingFinals = 0
        public fileprivate(set) var peakPendingPartials = 0
        public fileprivate(set) var rejectedFinals = 0
    }

    private struct DecodeJob: Sendable {
        let source: AudioSource
        let epoch: UUID
        let segmentID: UUID
        let start: Int64
        let end: Int64
        let audio: [Float]
        let revision: Int
        let final: Bool
        let boundary: Bool
    }

    private struct Track {
        let epoch: UUID
        var remaining: [Float] = []
        var vadAudio: [Float] = []
        var preRoll: [Float] = []
        var spoken: [Float] = []
        var start: Int64?
        var expectedOffset: Int64?
        var analyzedOffset: Int64?
        var lastVoice: Int64?
        var segmentID = UUID()
        var lastPartialAt: Int64 = 0
        var revision = 0
    }

    public nonisolated let updates: AsyncStream<TranscriptionUpdate>
    private let output: AsyncStream<TranscriptionUpdate>.Continuation
    private let libraryURL: URL
    private let modelDirectory: URL
    private let silenceSamples: Int64
    private var decoder: WhisperModel?
    private var detectors: [AudioSource: SileroVAD] = [:]
    private var tracks: [AudioSource: Track] = [:]
    private var partials: [AudioSource: DecodeJob] = [:]
    private var finals: [DecodeJob] = []
    private var inference: Task<Void, Never>?
    private var lastPartialSource: AudioSource?
    public private(set) var queueMetrics = QueueMetrics()

    public init(libraryURL: URL, modelDirectory: URL, endpointingMs: Int = 350) {
        self.libraryURL = libraryURL
        self.modelDirectory = modelDirectory
        silenceSamples = Int64(max(100, min(1500, endpointingMs))) * 16
        (updates, output) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(512))
    }

    public func prepare(_ configuration: TranscriberConfiguration) throws {
        guard ["base.en", "base.en-q5_1", LocalModel.whisper.rawValue].contains(configuration.model) else {
            throw ServiceError("local_stt_model", "Select the verified base.en local model.")
        }
        if decoder != nil { return }
        let library = try WhisperLibrary(url: libraryURL)
        let speech = try LocalModel.whisper.verifiedURL(in: modelDirectory)
        let activity = try LocalModel.silero.verifiedURL(in: modelDirectory)
        let decoder = try WhisperModel(library: library, url: speech)
        for source in AudioSource.allCases { detectors[source] = try SileroVAD(library: library, url: activity) }
        self.decoder = decoder
    }

    public func start(source: AudioSource, epoch: UUID) throws {
        guard decoder != nil, detectors[source] != nil else {
            throw ServiceError("local_stt_unprepared", "Prepare local transcription on the Mac.")
        }
        tracks[source] = Track(epoch: epoch)
        partials[source] = nil
        finals.removeAll { $0.source == source }
    }

    public func push(_ frame: AudioFrame) throws {
        guard var track = tracks[frame.source], track.epoch == frame.epoch, let detector = detectors[frame.source] else {
            throw ServiceError("local_stt_disconnected", "The local transcription source needs restarting.", retryable: true)
        }
        if let expected = track.expectedOffset, expected != frame.sampleOffset {
            queueFinal(frame.source, track: &track, boundary: false)
            output.yield(.gap(frame.source, startMs: expected / 16, endMs: max(expected, frame.sampleOffset) / 16,
                              reason: "local_audio_discontinuity"))
            track.remaining.removeAll()
            track.vadAudio.removeAll()
            track.preRoll.removeAll()
            track.analyzedOffset = nil
        }
        track.expectedOffset = frame.sampleOffset + Int64(AudioFrame.sampleCount)
        track.analyzedOffset = track.analyzedOffset ?? frame.sampleOffset
        track.remaining.append(contentsOf: frame.samples)
        while track.remaining.count >= 512, let offset = track.analyzedOffset {
            let window = Array(track.remaining.prefix(512))
            track.remaining.removeFirst(512)
            track.analyzedOffset = offset + 512
            track.vadAudio.append(contentsOf: window)
            if track.vadAudio.count > 4096 { track.vadAudio.removeFirst(track.vadAudio.count - 4096) }
            let voiced = try detector.isVoiced(track.vadAudio)
            if voiced && track.start == nil {
                let start = max(0, offset - Int64(track.preRoll.count))
                track.start = start
                track.spoken = track.preRoll
                track.lastPartialAt = start
            }
            if let start = track.start {
                track.spoken.append(contentsOf: window)
                if voiced { track.lastVoice = offset + 512 }
                let lastVoice = track.lastVoice ?? offset
                if offset + 512 - lastVoice >= silenceSamples {
                    queueFinal(frame.source, track: &track, boundary: true)
                } else if track.spoken.count >= 240_000 {
                    queueFinal(frame.source, track: &track, boundary: false)
                } else if offset + 512 - track.lastPartialAt >= 8000 {
                    track.revision += 1
                    track.lastPartialAt = offset + 512
                    partials[frame.source] = DecodeJob(source: frame.source, epoch: track.epoch, segmentID: track.segmentID,
                                                      start: start, end: offset + 512, audio: track.spoken,
                                                      revision: track.revision, final: false, boundary: false)
                    queueMetrics.peakPendingPartials = max(queueMetrics.peakPendingPartials, partials.count)
                }
            }
            track.preRoll.append(contentsOf: window)
            if track.preRoll.count > 3200 { track.preRoll.removeFirst(track.preRoll.count - 3200) }
        }
        tracks[frame.source] = track
        schedule()
    }

    public func stop(source: AudioSource) {
        tracks[source] = nil
        partials[source] = nil
        finals.removeAll { $0.source == source }
    }

    public func finish() async {
        await finish(closingUpdates: false)
    }

    public func finish(closingUpdates: Bool) async {
        for source in tracks.keys {
            guard var track = tracks[source] else { continue }
            queueFinal(source, track: &track, boundary: false)
            tracks[source] = track
        }
        schedule()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(850))
        while inference != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            if Task.isCancelled { break }
        }
        if inference != nil {
            for (source, track) in tracks {
                let job = finals.first { $0.source == source }
                if let end = track.expectedOffset {
                    output.yield(.gap(source, startMs: (job?.start ?? max(0, end - 16_000)) / 16,
                                      endMs: end / 16, reason: "local_drain_timeout"))
                }
            }
        }
        tracks.removeAll()
        finals.removeAll()
        partials.removeAll()
        if closingUpdates { output.finish() }
    }

    private func queueFinal(_ source: AudioSource, track: inout Track, boundary: Bool) {
        guard let start = track.start else {
            if boundary, let end = track.analyzedOffset {
                output.yield(.boundary(source, epoch: track.epoch, endMs: end / 16))
            }
            return
        }
        let end = max(start, track.lastVoice ?? track.analyzedOffset ?? start)
        if finals.count < 8 {
            let audio = Array(track.spoken.prefix(240_000))
            finals.append(DecodeJob(source: source, epoch: track.epoch, segmentID: track.segmentID, start: start,
                                    end: end, audio: audio, revision: track.revision + 1, final: true, boundary: boundary))
            queueMetrics.peakPendingFinals = max(queueMetrics.peakPendingFinals, finals.count)
        } else {
            queueMetrics.rejectedFinals += 1
            output.yield(.gap(source, startMs: start / 16, endMs: end / 16, reason: "local_inference_backpressure"))
        }
        partials[source] = nil
        track.start = nil
        track.lastVoice = nil
        track.segmentID = UUID()
        track.revision = 0
        track.spoken.removeAll(keepingCapacity: true)
        track.preRoll.removeAll(keepingCapacity: true)
    }

    private func schedule() {
        guard inference == nil, let decoder else { return }
        let next: DecodeJob?
        if !finals.isEmpty {
            next = finals.removeFirst()
        } else if let source = AudioSource.allCases.first(where: { $0 != lastPartialSource && partials[$0] != nil })
            ?? lastPartialSource {
            next = partials.removeValue(forKey: source)
            lastPartialSource = source
        } else { next = nil }
        guard let next else { return }
        inference = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try decoder.decode(next.audio) }
            await self?.complete(next, result: result)
        }
    }

    private func complete(_ job: DecodeJob, result: Result<WhisperModel.Decoded, Error>) {
        inference = nil
        defer { schedule() }
        guard let track = tracks[job.source], track.epoch == job.epoch,
              job.final || (track.segmentID == job.segmentID && partials[job.source] == nil) else { return }
        switch result {
        case .success(let decoded):
            if !decoded.text.isEmpty {
                let start = min(job.end / 16, job.start / 16 + max(0, decoded.startMs))
                let end = min(job.end / 16, job.start / 16 + max(0, decoded.endMs))
                let segment = TranscriptSegment(id: job.segmentID, turnId: nil, source: job.source, sourceEpoch: job.epoch,
                                                startMs: start, endMs: max(start, end), text: decoded.text)
                output.yield(job.final ? .final(segment) : .partial(segment, revision: job.revision))
            }
            if job.boundary { output.yield(.boundary(job.source, epoch: job.epoch, endMs: job.end / 16)) }
        case .failure:
            if job.final {
                output.yield(.gap(job.source, startMs: job.start / 16, endMs: job.end / 16, reason: "local_decode_error"))
            }
            output.yield(.health(job.source, .degraded, code: "local_decode_error"))
        }
    }

    deinit {
        inference?.cancel()
        output.finish()
    }
}
