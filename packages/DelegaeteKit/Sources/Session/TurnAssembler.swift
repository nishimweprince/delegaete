import Domain
import Foundation
import Transcription

public struct RemoteTurn: Codable, Sendable {
    public enum Eligibility: String, Codable, Sendable {
        case eligible, ineligible, incomplete
    }

    public let id: UUID
    public let startMs: Int64
    public let endMs: Int64
    public let eligibility: Eligibility
    public let segments: [TranscriptSegment]
    public var text: String { segments.map(\.text).joined(separator: " ") }
}

struct TurnAssembler {
    private var segments: [TranscriptSegment] = []
    private var epoch: UUID?

    var hasPending: Bool { !segments.isEmpty }
    var unfinished: Bool { QuestionClassifier.seemsUnfinished(segments.last?.text ?? "") }

    mutating func add(_ segment: TranscriptSegment) -> RemoteTurn? {
        guard segment.source == .remote else { return nil }
        var split: RemoteTurn?
        if let epoch, epoch != segment.sourceEpoch { split = finish(complete: false) }
        self.epoch = segment.sourceEpoch
        if !segments.contains(where: { $0.id == segment.id }) {
            segments.append(segment)
        }
        return split
    }

    mutating func finish(complete: Bool) -> RemoteTurn? {
        guard !segments.isEmpty else { return nil }
        let id = UUID()
        let ordered = segments.sorted { ($0.startMs, $0.id.uuidString) < ($1.startMs, $1.id.uuidString) }
        defer {
            segments.removeAll(keepingCapacity: true)
            epoch = nil
        }
        guard let first = ordered.first, let endMs = ordered.map(\.endMs).max() else { return nil }
        let text = ordered.map(\.text).joined(separator: " ")
        let confidence = ordered.compactMap(\.confidence).min()
        let eligible = QuestionClassifier.isEligible(text, complete: complete, confidence: confidence)
        return RemoteTurn(id: id, startMs: first.startMs, endMs: endMs,
                          eligibility: complete ? (eligible ? .eligible : .ineligible) : .incomplete,
                          segments: ordered.map {
                              TranscriptSegment(id: $0.id, turnId: id, source: $0.source, sourceEpoch: $0.sourceEpoch,
                                                startMs: $0.startMs, endMs: $0.endMs, text: $0.text, confidence: $0.confidence)
                          })
    }
}
