import Foundation

public enum SessionState: String, Codable, Sendable {
    case idle, starting, active, paused, ending, ended, interrupted

    public func permits(_ next: Self) -> Bool {
        switch (self, next) {
        case (.idle, .starting), (.starting, .active), (.starting, .ending),
             (.active, .paused), (.paused, .active), (.active, .ending),
             (.paused, .ending), (.ending, .ended):
            return true
        default:
            return false
        }
    }
}

public enum AudioSource: String, Codable, CaseIterable, Sendable {
    case local, remote
}

public enum SourceHealth: String, Codable, Sendable {
    case ready, degraded, unavailable
}

public enum TranscriptionMode: String, Codable, Sendable {
    case local, cloud
    case cloudWithLocalFallback = "cloud_with_local_fallback"
}

public struct AudioFrame: Sendable {
    public static let sampleRate = 16_000
    public static let sampleCount = 320

    public let source: AudioSource
    public let epoch: UUID
    public let sampleOffset: Int64
    public let samples: [Float]

    public init?(source: AudioSource, epoch: UUID, sampleOffset: Int64, samples: [Float]) {
        guard sampleOffset >= 0, samples.count == Self.sampleCount else { return nil }
        self.source = source
        self.epoch = epoch
        self.sampleOffset = sampleOffset
        self.samples = samples
    }

    public var startMs: Int64 { sampleOffset / 16 }

    public var pcm16: Data {
        var values = samples.map { sample -> Int16 in
            guard sample.isFinite else { return 0 }
            let bounded = max(-1, min(1, sample))
            let scaled = bounded * (bounded < 0 ? 32_768 : 32_767)
            return Int16(scaled.rounded()).littleEndian
        }
        return values.withUnsafeMutableBytes { Data($0) }
    }
}

public struct TranscriptSegment: Codable, Equatable, Sendable {
    public let id: UUID
    public let turnId: UUID?
    public let source: AudioSource
    public let sourceEpoch: UUID
    public let startMs: Int64
    public let endMs: Int64
    public let text: String
    public let confidence: Double?

    public init(id: UUID, turnId: UUID?, source: AudioSource, sourceEpoch: UUID, startMs: Int64,
                endMs: Int64, text: String, confidence: Double? = nil) {
        self.id = id
        self.turnId = turnId
        self.source = source
        self.sourceEpoch = sourceEpoch
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
        self.confidence = confidence
    }
}

public struct AudioGap: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let source: AudioSource
    public let startMs: Int64
    public let endMs: Int64
    public let reason: String

    public init(id: UUID, source: AudioSource, startMs: Int64, endMs: Int64, reason: String) {
        self.id = id
        self.source = source
        self.startMs = startMs
        self.endMs = endMs
        self.reason = reason
    }
}

public enum GenerationTrigger: String, Codable, Sendable {
    case manual, automatic
}

public enum GenerationState: String, Codable, Sendable {
    case running, completed, cancelled, failed, interrupted
}

public struct ServiceError: Error, Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let retryable: Bool
    public let retryAfterMs: Int?

    public init(_ code: String, _ message: String, retryable: Bool = false, retryAfterMs: Int? = nil) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.retryAfterMs = retryAfterMs
    }
}
