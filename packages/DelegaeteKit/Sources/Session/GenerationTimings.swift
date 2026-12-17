import Foundation

public struct GenerationTimings: Codable, Sendable {
    public let id: UUID
    public let model: String
    public let trigger: String
    public var preparationMs: Int64?
    public var firstTextMs: Int64?
    public var terminalMs: Int64?
    public var observedBrowserPaintMs: Int64?

    init(id: UUID, model: String, trigger: String) {
        self.id = id
        self.model = model
        self.trigger = trigger
    }
}
