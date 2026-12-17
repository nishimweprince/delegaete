import Domain
import Foundation

public struct SSEParser: Sendable {
    private let adapter: HTTPGenerationProvider.Adapter
    private var fragments: [String] = []
    private var pendingBytes = 0

    public init(adapter: HTTPGenerationProvider.Adapter) {
        self.adapter = adapter
    }

    public mutating func consume(_ line: String) throws -> [GenerationEvent] {
        if line.hasPrefix("data:") {
            var fragment = line.dropFirst(5)
            if fragment.first == " " { fragment = fragment.dropFirst() }
            pendingBytes += fragment.utf8.count + 1
            guard pendingBytes <= 1024 * 1024 else {
                throw ServiceError("provider_frame_limit", "A model stream event was too large.")
            }
            fragments.append(String(fragment))
            return []
        }
        guard line.isEmpty, !fragments.isEmpty else { return [] }
        let frame = fragments.joined(separator: "\n")
        fragments.removeAll(keepingCapacity: true)
        pendingBytes = 0
        if frame == "[DONE]", adapter == .compatible { return [.completion] }
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(frame.utf8))
        guard case .object(let fields) = value else { return [] }
        if adapter == .openAI {
            switch fields["type"] {
            case .string("response.output_text.delta"): return text(fields["delta"]).map { [.textDelta($0)] } ?? []
            case .string("response.refusal.delta"): return text(fields["delta"]).map { [.refusal($0)] } ?? []
            case .string("response.completed"):
                if case .object(let response) = fields["response"], let usage = response["usage"], usage != .null {
                    return [.usage(usage), .completion]
                }
                return [.completion]
            case .string("response.failed"), .string("response.incomplete"), .string("error"):
                throw ServiceError("provider_stream_failure", "The provider could not finish this response.", retryable: true)
            default: return []
            }
        }
        if let error = fields["error"], error != .null {
            throw ServiceError("provider_stream_failure", "The provider could not finish this response.", retryable: true)
        }
        var events: [GenerationEvent] = []
        if case .array(let choices) = fields["choices"], case .object(let first) = choices.first,
           case .object(let delta) = first["delta"] {
            if let content = text(delta["content"]) { events.append(.textDelta(content)) }
            if let refusal = text(delta["refusal"]) { events.append(.refusal(refusal)) }
        }
        if let usage = fields["usage"], usage != .null { events.append(.usage(usage)) }
        return events
    }

    private func text(_ value: JSONValue?) -> String? {
        guard case .string(let text) = value else { return nil }
        return text
    }
}
