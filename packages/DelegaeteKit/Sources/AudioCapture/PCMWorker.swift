import AVFoundation
import Domain
import Foundation
import os

struct CapturedPCM: @unchecked Sendable {
    // The buffer is exclusively owned by the worker after it is enqueued.
    let buffer: AVAudioPCMBuffer
    let hostSeconds: Double
}

public enum CaptureEvent: Sendable {
    case frame(AudioFrame)
    case level(AudioSource, Float)
    case gap(AudioSource, startMs: Int64, endMs: Int64, reason: String)
    case health(AudioSource, SourceHealth, code: String?)
}

final class PCMWorker: Sendable {
    private let input: AsyncStream<CapturedPCM>.Continuation
    let events: AsyncStream<CaptureEvent>
    private let output: AsyncStream<CaptureEvent>.Continuation
    private let task: Task<Void, Never>
    private let source: AudioSource

    init(source: AudioSource, sessionHostSeconds: Double) {
        let (samples, input) = AsyncStream.makeStream(of: CapturedPCM.self, bufferingPolicy: .bufferingNewest(24))
        let (events, output) = AsyncStream.makeStream(of: CaptureEvent.self, bufferingPolicy: .bufferingNewest(150))
        self.source = source
        self.input = input
        self.events = events
        self.output = output
        task = Task.detached(priority: .userInitiated) {
            var framer = PCMFramer(source: source, sessionHostSeconds: sessionHostSeconds)
            for await capture in samples {
                for event in framer.process(capture) {
                    output.yield(event)
                }
            }
            output.finish()
        }
    }

    func push(_ buffer: AVAudioPCMBuffer, hostSeconds: Double) {
        input.yield(CapturedPCM(buffer: buffer, hostSeconds: hostSeconds))
    }

    func health(_ health: SourceHealth, code: String?) {
        output.yield(.health(source, health, code: code))
    }

    func stop() { input.finish() }

    deinit {
        input.finish()
        task.cancel()
    }
}

struct PCMFramer {
    let source: AudioSource
    let sessionHostSeconds: Double
    private var converter: AVAudioConverter?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                      channels: 1, interleaved: false)!
    private var expectedHostSeconds: Double?
    private var offset: Int64 = 0
    private var epoch = UUID()
    private var residue: [Float] = []

    init(source: AudioSource, sessionHostSeconds: Double) {
        self.source = source
        self.sessionHostSeconds = sessionHostSeconds
    }

    mutating func process(_ capture: CapturedPCM) -> [CaptureEvent] {
        let buffer = capture.buffer
        let start = capture.hostSeconds
        guard start.isFinite, buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return [] }
        let actualOffset = max(0, Int64(((start - sessionHostSeconds) * 16_000).rounded()))
        let formatChanged = converter?.inputFormat != buffer.format
        let timestampJump = expectedHostSeconds.map { abs(start - $0) > 0.012 } ?? true
        var events: [CaptureEvent] = []
        if formatChanged || timestampJump {
            if expectedHostSeconds != nil {
                events.append(.gap(source, startMs: offset / 16, endMs: max(offset, actualOffset) / 16,
                                   reason: formatChanged ? "format_changed" : "capture_discontinuity"))
            }
            offset = max(offset, actualOffset)
            epoch = UUID()
            residue.removeAll(keepingCapacity: true)
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        expectedHostSeconds = start + Double(buffer.frameLength) / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 32)
        guard let converter, let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return events + [.health(source, .degraded, code: "pcm_conversion_unavailable")]
        }

        let supplied = OSAllocatedUnfairLock(initialState: false)
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            let shouldSupply = supplied.withLock { used in
                defer { used = true }
                return !used
            }
            state.pointee = shouldSupply ? .haveData : .noDataNow
            return shouldSupply ? capture.buffer : nil
        }
        guard status != .error, let channel = converted.floatChannelData?[0] else {
            self.converter = nil
            return events + [.health(source, .degraded, code: "pcm_conversion_failed")]
        }

        let values = UnsafeBufferPointer(start: channel, count: Int(converted.frameLength))
        if !values.isEmpty {
            let power = values.reduce(Float.zero) { $0 + $1 * $1 } / Float(values.count)
            events.append(.level(source, sqrt(power)))
        }
        residue.append(contentsOf: values)
        var consumed = 0
        while residue.count - consumed >= AudioFrame.sampleCount {
            let end = consumed + AudioFrame.sampleCount
            if let frame = AudioFrame(source: source, epoch: epoch, sampleOffset: offset,
                                      samples: Array(residue[consumed..<end])) {
                events.append(.frame(frame))
            }
            offset += Int64(AudioFrame.sampleCount)
            consumed = end
        }
        residue.removeFirst(consumed)
        return events
    }
}
