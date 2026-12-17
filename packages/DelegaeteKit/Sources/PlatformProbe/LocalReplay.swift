import AVFoundation
import Domain
import Foundation
import Transcription

enum LocalReplay {
    private struct Input: Sendable {
        let samples: [Float]
        let endpointSample: Int

        init(url: URL) throws {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1,
                  (1...16_000 * 120).contains(file.length),
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))
            else { throw ServiceError("fixture_format", "Use a nonempty mono 16 kHz WAV of up to two minutes.") }
            try file.read(into: buffer)
            guard let channel = buffer.floatChannelData?.pointee, buffer.frameLength > 0 else {
                throw ServiceError("fixture_format", "The WAV contains no readable audio.")
            }
            samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            guard let last = samples.lastIndex(where: { abs($0) >= 0.005 }) else {
                throw ServiceError("fixture_silent", "The WAV contains no signal above the endpoint threshold.")
            }
            endpointSample = last + 1
        }

        func frame(source: AudioSource, epoch: UUID, offset: Int, fixtureOffset: Int? = nil) throws -> AudioFrame {
            let position = fixtureOffset ?? offset
            let length = AudioFrame.sampleCount
            let end = min(position + length, samples.count)
            var chunk = position < end ? Array(samples[position..<end]) : []
            chunk += Array(repeating: 0, count: length - chunk.count)
            guard let frame = AudioFrame(source: source, epoch: epoch, sampleOffset: Int64(offset), samples: chunk) else {
                throw ServiceError("fixture_frame", "The WAV could not be framed for local transcription.")
            }
            return frame
        }
    }

    private struct Sample: Encodable, Sendable {
        let run: Int
        let source: String
        let endpointMs: Double
        let finalizationMs: Double
        let boundaryMs: Int64
        let partialCount: Int
    }

    private struct Report: Encodable {
        let model = "base.en-q5_1"
        let endpointMethod = "Last sample at or above 0.005 absolute amplitude in the fixture WAV"
        let samples: [Sample]
    }

    static func run(library: URL, models: URL, local: URL, remote: URL, runs: Int, soakMinutes: Int?) async throws {
        let inputs: [AudioSource: Input] = [.local: try Input(url: local), .remote: try Input(url: remote)]
        let transcriber = LocalTranscriber(libraryURL: library, modelDirectory: models)
        try await transcriber.prepare(.init(model: "base.en"))
        if let soakMinutes {
            try printReport(await soak(transcriber, inputs: inputs, minutes: soakMinutes))
            return
        }
        var samples: [Sample] = []
        for run in 1...runs {
            samples += try await replay(transcriber, inputs: inputs, run: run)
        }
        try printReport(Report(samples: samples))
    }

    private static func printReport(_ report: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    private struct SoakTrack: Encodable, Sendable {
        var loopsWithFinal = 0
        var finalSegments = 0
        var boundaries = 0
        var partials = 0
        var gaps: [String: Int] = [:]
    }

    private struct SoakReport: Encodable {
        let model = "base.en-q5_1"
        let audioSeconds: Double
        let loopsPerTrack: Int
        let tracks: [String: SoakTrack]
        let queue: LocalTranscriber.QueueMetrics
    }

    private static func soak(_ transcriber: LocalTranscriber, inputs: [AudioSource: Input], minutes: Int) async throws -> SoakReport {
        let epochs = Dictionary(uniqueKeysWithValues: AudioSource.allCases.map { ($0, UUID()) })
        for (source, epoch) in epochs { try await transcriber.start(source: source, epoch: epoch) }
        let rate = AudioFrame.sampleRate
        let step = AudioFrame.sampleCount
        let padded = (inputs.values.map { $0.samples.count }.max() ?? 0) + rate * 2
        let cycle = ((padded + rate - 1) / rate) * rate
        let loops = (minutes * 60 * rate + cycle - 1) / cycle
        let count = loops * cycle
        let clock = ContinuousClock()
        let start = clock.now.advanced(by: .milliseconds(50))
        let tracks = try await withThrowingTaskGroup(of: [String: SoakTrack]?.self) { group in
            group.addTask {
                await collectSoak(transcriber.updates, cycleMs: cycle * 1000 / rate)
            }
            group.addTask {
                for offset in stride(from: 0, to: count, by: step) {
                    try await clock.sleep(until: start.advanced(by: .milliseconds(offset * 1000 / rate)))
                    for source in AudioSource.allCases {
                        guard let input = inputs[source], let epoch = epochs[source] else { continue }
                        try await transcriber.push(input.frame(source: source, epoch: epoch, offset: offset,
                                                               fixtureOffset: offset % cycle))
                    }
                }
                try await clock.sleep(until: start.advanced(by: .seconds(count / rate)))
                await transcriber.finish(closingUpdates: true)
                return nil
            }
            for try await result in group {
                if let result { return result }
            }
            throw ServiceError("fixture_timeout", "No soak measurements were collected.")
        }
        return SoakReport(audioSeconds: Double(count) / Double(rate), loopsPerTrack: loops,
                          tracks: tracks, queue: await transcriber.queueMetrics)
    }

    private static func collectSoak(_ updates: AsyncStream<TranscriptionUpdate>, cycleMs: Int) async -> [String: SoakTrack] {
        var tracks = Dictionary(uniqueKeysWithValues: AudioSource.allCases.map { ($0.rawValue, SoakTrack()) })
        var finalCycles: [AudioSource: Set<Int64>] = [:]
        for await update in updates {
            switch update {
            case .partial(let segment, _): tracks[segment.source.rawValue]?.partials += 1
            case .final(let segment):
                tracks[segment.source.rawValue]?.finalSegments += 1
                finalCycles[segment.source, default: []].insert(segment.endMs / Int64(cycleMs))
            case .boundary(let source, _, _): tracks[source.rawValue]?.boundaries += 1
            case .gap(let source, _, _, let reason): tracks[source.rawValue]?.gaps[reason, default: 0] += 1
            case .health: break
            }
        }
        for (source, cycles) in finalCycles { tracks[source.rawValue]?.loopsWithFinal = cycles.count }
        return tracks
    }

    private static func replay(_ transcriber: LocalTranscriber, inputs: [AudioSource: Input], run: Int) async throws -> [Sample] {
        let epochs = Dictionary(uniqueKeysWithValues: AudioSource.allCases.map { ($0, UUID()) })
        for (source, epoch) in epochs { try await transcriber.start(source: source, epoch: epoch) }
        let clock = ContinuousClock()
        let start = clock.now.advanced(by: .milliseconds(50))
        let length = (inputs.values.map { $0.samples.count }.max() ?? 0) + 16_000
        return try await withThrowingTaskGroup(of: [Sample]?.self) { group in
            group.addTask {
                try await collect(transcriber.updates, inputs: inputs, epochs: epochs, start: start, run: run)
            }
            group.addTask {
                for offset in stride(from: 0, to: length, by: AudioFrame.sampleCount) {
                    try await clock.sleep(until: start.advanced(by: .microseconds(offset * 1_000_000 / 16_000)))
                    for source in AudioSource.allCases {
                        guard let input = inputs[source], let epoch = epochs[source] else { continue }
                        try await transcriber.push(input.frame(source: source, epoch: epoch, offset: offset))
                    }
                }
                await transcriber.finish()
                return nil
            }
            group.addTask {
                try await clock.sleep(until: start.advanced(by: .milliseconds(length / 16 + 3000)))
                throw ServiceError("fixture_timeout", "A track did not emit a final transcript and boundary.")
            }
            var result: [Sample]?
            // Let the writer finish both tracks even when the observer reaches both boundaries first.
            for _ in 0..<2 {
                guard let update = try await group.next() else { break }
                if let update { result = update }
            }
            group.cancelAll()
            guard let result else { throw ServiceError("fixture_timeout", "No replay measurements were collected.") }
            return result
        }
    }

    private static func collect(_ updates: AsyncStream<TranscriptionUpdate>, inputs: [AudioSource: Input],
                                epochs: [AudioSource: UUID], start: ContinuousClock.Instant, run: Int) async throws -> [Sample] {
        var finals: [AudioSource: ContinuousClock.Instant] = [:]
        var partials: [AudioSource: Int] = [:]
        var samples: [AudioSource: Sample] = [:]
        for await update in updates {
            switch update {
            case .partial(let segment, _) where epochs[segment.source] == segment.sourceEpoch:
                partials[segment.source, default: 0] += 1
            case .final(let segment) where epochs[segment.source] == segment.sourceEpoch && !segment.text.isEmpty:
                finals[segment.source] = .now
            case .boundary(let source, let epoch, let offset) where epochs[source] == epoch:
                guard let final = finals[source], let input = inputs[source] else { continue }
                let endpointMs = Double(input.endpointSample) / 16
                let elapsed = start.duration(to: final).components
                let elapsedMs = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                samples[source] = Sample(run: run, source: source.rawValue, endpointMs: endpointMs,
                                         finalizationMs: elapsedMs - endpointMs, boundaryMs: offset,
                                         partialCount: partials[source, default: 0])
                if samples.count == epochs.count { return AudioSource.allCases.compactMap { samples[$0] } }
            case .gap(_, _, _, let reason):
                throw ServiceError("fixture_gap", "Continuous replay emitted a gap (\(reason)).")
            default:
                break
            }
        }
        throw CancellationError()
    }
}
