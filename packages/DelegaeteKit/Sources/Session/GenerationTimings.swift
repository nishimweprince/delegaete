import Domain
import Foundation

public struct GenerationTimings: Codable, Sendable {
    public let id: UUID
    public let model: String
    public let trigger: String
    public let provider: String
    public let transcriptionMode: TranscriptionMode?
    public let captureOriginHostMs: Int64?
    public let turnEndOffsetMs: Int64?
    public let generationStartOffsetMs: Int64?
    public var preparationMs: Int64?
    public var retrievalMs: Int64?
    public var includesImage: Bool?
    public var firstTextMs: Int64?
    public var terminalMs: Int64?
    public var observedBrowserPaintMs: Int64?
    public var observedBrowserPaintOffsetMs: Int64?

    init(id: UUID, model: String, trigger: String, provider: String, transcriptionMode: TranscriptionMode?,
         captureOriginHostMs: Int64?, turnEndOffsetMs: Int64?, generationStartOffsetMs: Int64?) {
        self.id = id
        self.model = model
        self.trigger = trigger
        self.provider = provider
        self.transcriptionMode = transcriptionMode
        self.captureOriginHostMs = captureOriginHostMs
        self.turnEndOffsetMs = turnEndOffsetMs
        self.generationStartOffsetMs = generationStartOffsetMs
    }
}
