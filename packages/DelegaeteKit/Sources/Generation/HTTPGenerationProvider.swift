import CryptoKit
import Domain
import Foundation

public final class HTTPGenerationProvider: GenerationProvider {
    public enum Adapter: String, Codable, Sendable {
        case openAI = "openai"
        case compatible = "openai_compatible"
    }

    private let adapter: Adapter
    private let baseURL: URL
    private let key: String?
    private let limits: ModelCapabilities
    private let session: URLSession
    private let firstTextTimeout: Duration
    private let inactivityTimeout: Duration

    public init(adapter: Adapter, endpoint: URL? = nil, key: String?, capabilities: ModelCapabilities,
                firstTextTimeout: Duration = .seconds(GenerationTimeoutDefaults.firstTextSeconds),
                inactivityTimeout: Duration = .seconds(GenerationTimeoutDefaults.inactivitySeconds)) throws {
        let endpoint = adapter == .openAI ? URL(string: "https://api.openai.com/v1") : endpoint
        guard let endpoint, let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.scheme == "https" || (components.scheme == "http" &&
                 ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)),
              capabilities.auth == .none || (key?.isEmpty == false),
              adapter != .openAI || capabilities.auth == .bearer,
              firstTextTimeout > .zero, inactivityTimeout > .zero else {
            throw ServiceError("provider_configuration", "Set a valid endpoint, model limits and authentication.")
        }
        self.adapter = adapter
        self.baseURL = endpoint
        self.key = key
        self.limits = capabilities
        self.firstTextTimeout = firstTextTimeout
        self.inactivityTimeout = inactivityTimeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: RejectProviderRedirects(), delegateQueue: nil)
    }

    public func capabilities(for model: ModelID) throws -> ModelCapabilities {
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ServiceError("model_required", "Enter a model ID.")
        }
        return limits
    }

    public func listModels() async throws -> [ModelDescriptor] {
        guard adapter == .openAI || limits.discovery else {
            throw ServiceError("discovery_unsupported", "Enter a model ID manually.")
        }
        do {
            let (data, response) = try await session.data(for: signedRequest(path: "models"))
            try Self.validate(response)
            struct ModelList: Decodable { let data: [ModelDescriptor] }
            do {
                return try JSONDecoder().decode(ModelList.self, from: data).data
            } catch {
                throw ServiceError("provider_protocol", "The provider returned an invalid model list.")
            }
        } catch let error as ProviderError {
            throw error
        } catch let error as ServiceError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ServiceError("provider_unavailable", "The model connection failed.", retryable: true)
        }
    }

    public func stream(_ request: GenerationRequest) async throws -> AsyncThrowingStream<GenerationEvent, Error> {
        let prepared = try streamingRequest(for: request)

        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(256)) { continuation in
            let worker = Task {
                let clock = StreamWatchdog(firstText: firstTextTimeout, inactivity: inactivityTimeout)
                do {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            let (bytes, response) = try await self.session.bytes(for: prepared)
                            try Self.validate(response)
                            var parser = SSEParser(adapter: self.adapter)
                            var line: [UInt8] = []
                            for try await byte in bytes {
                                if byte != 10 {
                                    guard line.count < 1024 * 1024 else {
                                        throw ServiceError("provider_frame_limit", "A model stream event was too large.")
                                    }
                                    line.append(byte)
                                    continue
                                }
                                if line.last == 13 { line.removeLast() }
                                let events = try parser.consume(String(decoding: line, as: UTF8.self))
                                line.removeAll(keepingCapacity: true)
                                for event in events {
                                    await clock.received(event)
                                    switch continuation.yield(event) {
                                    case .dropped: throw ServiceError("provider_backpressure", "Response consumer fell behind.")
                                    case .terminated: return
                                    case .enqueued: break
                                    @unknown default: break
                                    }
                                    if event == .completion { return }
                                }
                            }
                            throw ServiceError("provider_stream_incomplete", "The provider stream ended early.", retryable: true)
                        }
                        group.addTask { try await clock.waitForTimeout() }
                        defer { group.cancelAll() }
                        _ = try await group.next()
                    }
                    continuation.finish()
                } catch let error as ProviderError {
                    continuation.finish(throwing: error)
                } catch let error as ServiceError {
                    continuation.finish(throwing: error)
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: ServiceError("provider_unavailable", "The model connection failed.", retryable: true))
                }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    func streamingRequest(for request: GenerationRequest) throws -> URLRequest {
        let capabilities = try capabilities(for: request.model)
        guard capabilities.streaming, request.contextLimit <= capabilities.contextLimit,
              (1...capabilities.outputLimit).contains(request.maxOutputTokens),
              capabilities.images || !request.input.contains(where: { if case .image = $0 { true } else { false } })
        else { throw ServiceError("model_capabilities", "The request exceeds the selected model's capabilities.") }
        var transport = signedRequest(path: adapter == .openAI ? "responses" : "chat/completions")
        // Keep the stream watchdog ahead of the transport timeout so it can report the typed failure.
        let budget = max(firstTextTimeout, inactivityTimeout).components
        transport.timeoutInterval = max(60, Double(budget.seconds) + Double(budget.attoseconds) / 1e18 + 5)
        transport.httpMethod = "POST"
        transport.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        transport.setValue("application/json", forHTTPHeaderField: "Content-Type")
        transport.httpBody = try JSONEncoder().encode(body(for: request))
        return transport
    }

    private func signedRequest(path: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        if limits.auth == .bearer, let key {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func body(for request: GenerationRequest) -> JSONValue {
        let parts: [JSONValue] = request.input.map { part in
            switch part {
            case .text(let text):
                return .object(["type": .string(adapter == .openAI ? "input_text" : "text"), "text": .string(text)])
            case .image(let data, let mime):
                let url = JSONValue.string("data:\(mime);base64,\(data.base64EncodedString())")
                if adapter == .openAI {
                    return .object(["type": .string("input_image"), "image_url": url, "detail": .string("auto")])
                }
                return .object(["type": .string("image_url"), "image_url": .object(["url": url])])
            }
        }
        let user: JSONValue = .object(["role": .string("user"), "content": .array(parts)])
        let instructions = JSONValue.string(request.instructions.joined(separator: "\n\n"))
        let output = JSONValue.integer(Int64(request.maxOutputTokens))
        var body: [String: JSONValue] = ["model": .string(request.model), "stream": .bool(true)]
        if adapter == .openAI {
            body["store"] = .bool(false)
            body["instructions"] = instructions
            body["input"] = .array([user])
            body["max_output_tokens"] = output
        } else {
            body["messages"] = .array([.object(["role": .string("system"), "content": instructions]), user])
            body["max_tokens"] = output
        }
        return .object(body)
    }

    private static func validate(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else {
            throw ServiceError("provider_protocol", "The provider did not return an HTTP response.", retryable: true)
        }
        guard (200..<300).contains(response.statusCode) else {
            let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
                .map { min(max($0, 0), 3600) * 1000 }
            let rawID = response.value(forHTTPHeaderField: "x-request-id")
            let id = rawID.map { SHA256.hash(data: Data($0.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
            let status = response.statusCode
            let code = status == 401 || status == 403 ? "provider_auth" : status == 429 ? "provider_throttled" : "provider_http_error"
            throw ProviderError(ServiceError(code, "The model provider returned HTTP \(status).",
                                             retryable: status == 429 || status >= 500, retryAfterMs: retry), requestId: id)
        }
    }

    deinit { session.invalidateAndCancel() }
}

private final class RejectProviderRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor StreamWatchdog {
    let firstText: Duration
    let inactivity: Duration
    private let started = ContinuousClock.now
    private var lastActivity: ContinuousClock.Instant?

    init(firstText: Duration, inactivity: Duration) {
        self.firstText = firstText
        self.inactivity = inactivity
    }

    func received(_ event: GenerationEvent) {
        if lastActivity != nil { lastActivity = .now }
        switch event {
        case .textDelta(let text), .refusal(let text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lastActivity = .now }
        default: break
        }
    }

    func waitForTimeout() async throws {
        while true {
            let now = ContinuousClock.now
            let deadline = lastActivity?.advanced(by: inactivity) ?? started.advanced(by: firstText)
            guard now < deadline else {
                throw ServiceError("provider_timeout", "The model response timed out.", retryable: true)
            }
            // A first token can switch to a shorter inactivity budget while this sleep is pending.
            let wake = lastActivity == nil ? min(deadline, now.advanced(by: inactivity)) : deadline
            try await ContinuousClock().sleep(until: wake)
        }
    }
}
