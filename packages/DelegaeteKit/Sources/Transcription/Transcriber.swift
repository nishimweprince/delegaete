import Domain
import Foundation

public struct TranscriberConfiguration: Sendable {
    public let model: String
    public let vocabulary: [String]

    public init(model: String, vocabulary: [String] = []) {
        self.model = model
        self.vocabulary = vocabulary
    }
}

public enum TranscriptionUpdate: Sendable {
    case partial(TranscriptSegment, revision: Int)
    case final(TranscriptSegment)
    case gap(AudioSource, startMs: Int64, endMs: Int64, reason: String)
    case boundary(AudioSource, epoch: UUID, endMs: Int64)
    case health(AudioSource, SourceHealth, code: String?)
}

public protocol Transcriber: Sendable {
    func prepare(_ configuration: TranscriberConfiguration) async throws
    func start(source: AudioSource, epoch: UUID) async throws
    func push(_ frame: AudioFrame) async throws
    func stop(source: AudioSource) async
    func finish() async
    var updates: AsyncStream<TranscriptionUpdate> { get }
}

public enum QuestionClassifier {
    private static let interrogatives: Set<String> = [
        "who", "what", "when", "where", "why", "how", "which", "whose",
        "can", "could", "would", "will", "should", "do", "does", "did",
        "is", "are", "was", "were", "have", "has",
    ]
    private static let imperatives = [
        "walk me through ", "tell me about ", "give me an example",
        "describe ", "explain ", "compare ", "design ", "implement ",
    ]

    public static func isEligible(_ text: String, complete: Bool, confidence: Double?) -> Bool {
        guard complete, confidence.map({ $0 >= 0.5 }) ?? true else { return false }
        let normalized = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let words = normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard words.count >= 2 else { return false }
        let statement = words.joined(separator: " ")
        return normalized.hasSuffix("?") || interrogatives.contains(String(words[0])) ||
            imperatives.contains(where: { statement.hasPrefix($0) })
    }

    public static func seemsUnfinished(_ text: String) -> Bool {
        guard let word = text.lowercased().split(whereSeparator: { !$0.isLetter }).last else { return true }
        return ["and", "or", "but", "because", "the", "a", "an", "to", "of", "with", "if", "that"].contains(word)
    }
}
