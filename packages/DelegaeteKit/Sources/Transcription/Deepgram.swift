import Domain
import Foundation

public struct DeepgramDecoder: Sendable {
    private struct Result: Decodable {
        struct Channel: Decodable {
            struct Alternative: Decodable {
                struct Word: Decodable { let start: Double; let end: Double }
                let transcript: String
                let confidence: Double
                let words: [Word]?
            }
            let alternatives: [Alternative]
        }
        let type: String
        let start: Double?
        let duration: Double?
        let isFinal: Bool?
        let speechFinal: Bool?
        let channel: Channel?

        enum CodingKeys: String, CodingKey {
            case type, start, duration, channel
            case isFinal = "is_final"
            case speechFinal = "speech_final"
        }
    }

    private struct TimeRange: Hashable {
        let start: Int64
        let end: Int64
    }

    private let source: AudioSource
    private let epoch: UUID
    private let originMs: Int64
    private var partials: [Int64: (id: UUID, revision: Int)] = [:]
    private var committed: Set<TimeRange> = []
    private var lastBoundary: Int64 = -1
    private var lastWordEnd: Int64?

    public init(source: AudioSource, epoch: UUID, originMs: Int64) {
        self.source = source
        self.epoch = epoch
        self.originMs = originMs
    }

    public mutating func decode(_ data: Data) throws -> [TranscriptionUpdate] {
        let message = try JSONDecoder().decode(Result.self, from: data)
        guard message.type == "Results", let start = message.start, let duration = message.duration,
              start >= 0, duration >= 0, start + duration < 10_000_000
        else { return [] }
        let providerStart = originMs + Int64((start * 1000).rounded())
        let providerEnd = originMs + Int64(((start + duration) * 1000).rounded())
        let span = TimeRange(start: providerStart, end: providerEnd)
        var events: [TranscriptionUpdate] = []
        if let alternative = message.channel?.alternatives.first,
           !alternative.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !committed.contains(span) {
            let previous = partials[providerStart]
            let id = previous?.id ?? UUID()
            let words = alternative.words ?? []
            let wordStart = words.first?.start ?? start
            let wordEnd = words.last?.end ?? start + duration
            let valid = wordStart >= 0 && wordEnd >= wordStart && wordEnd < 10_000_000
            let startMs = valid ? originMs + Int64((wordStart * 1000).rounded()) : providerStart
            let endMs = valid ? originMs + Int64((wordEnd * 1000).rounded()) : providerEnd
            let confidence = alternative.confidence.isFinite ? max(0, min(alternative.confidence, 1)) : nil
            let segment = TranscriptSegment(id: id, turnId: nil, source: source, sourceEpoch: epoch,
                                            startMs: startMs, endMs: endMs, text: alternative.transcript,
                                            confidence: confidence)
            if message.isFinal == true {
                partials[providerStart] = nil
                committed.insert(span)
                lastWordEnd = max(lastWordEnd ?? 0, endMs)
                events.append(.final(segment))
            } else {
                let revision = (previous?.revision ?? 0) + 1
                partials[providerStart] = (id, revision)
                events.append(.partial(segment, revision: revision))
            }
        }
        if message.speechFinal == true, providerEnd > lastBoundary {
            lastBoundary = providerEnd
            events.append(.boundary(source, epoch: epoch, endMs: lastWordEnd ?? providerEnd))
        }
        return events
    }
}

public actor DeepgramTranscriber: Transcriber {
    private struct Track {
        let socket: URLSessionWebSocketTask
        let epoch: UUID
        var decoder: DeepgramDecoder?
        var lastAudio = ContinuousClock.now
        var receive: Task<Void, Never>?
        var keepAlive: Task<Void, Never>?
        var closing = false
    }

    public nonisolated let updates: AsyncStream<TranscriptionUpdate>
    private let output: AsyncStream<TranscriptionUpdate>.Continuation
    private let key: String
    private let endpointingMs: Int
    private let session: URLSession
    private var options: TranscriberConfiguration?
    private var tracks: [AudioSource: Track] = [:]

    public init(key: String, endpointingMs: Int = 350) {
        self.key = key
        self.endpointingMs = endpointingMs
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        (updates, output) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(512))
    }

    public func prepare(_ configuration: TranscriberConfiguration) throws {
        guard !key.isEmpty else { throw ServiceError("stt_key_missing", "Set the Deepgram key on the Mac.") }
        guard configuration.model.hasPrefix("nova-"), (100...1500).contains(endpointingMs) else {
            throw ServiceError("stt_model", "Select a Deepgram Nova streaming model and a valid endpointing interval.")
        }
        options = configuration
    }

    public func start(source: AudioSource, epoch: UUID) throws {
        guard let options else { throw ServiceError("stt_unprepared", "Prepare cloud transcription before starting.") }
        close(source: source)
        var url = URLComponents()
        url.scheme = "wss"
        url.host = "api.deepgram.com"
        url.path = "/v1/listen"
        url.queryItems = [
            URLQueryItem(name: "model", value: options.model),
            URLQueryItem(name: "language", value: "en-US"),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "endpointing", value: String(endpointingMs)),
        ]
        if options.model.hasPrefix("nova-3") {
            url.queryItems?.append(contentsOf: options.vocabulary.map { URLQueryItem(name: "keyterm", value: $0) })
        }
        guard let endpoint = url.url else { throw ServiceError("stt_endpoint", "Invalid transcription configuration.") }
        var request = URLRequest(url: endpoint)
        request.setValue("Token " + key, forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 256 * 1024
        var track = Track(socket: socket, epoch: epoch)
        track.receive = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    await self?.receive(message, source: source, epoch: epoch)
                }
            } catch {
                await self?.failed(source: source, epoch: epoch)
            }
        }
        track.keepAlive = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(3))
                    if await self?.isIdle(source: source, epoch: epoch) == true {
                        try await socket.send(.string(#"{"type":"KeepAlive"}"#))
                    }
                }
            } catch {
                if !Task.isCancelled { await self?.failed(source: source, epoch: epoch) }
            }
        }
        tracks[source] = track
        socket.resume()
    }

    public func push(_ frame: AudioFrame) async throws {
        guard var track = tracks[frame.source], track.epoch == frame.epoch, !track.closing else {
            throw ServiceError("stt_disconnected", "Cloud transcription is disconnected.", retryable: true)
        }
        if track.decoder == nil {
            track.decoder = DeepgramDecoder(source: frame.source, epoch: frame.epoch, originMs: frame.startMs)
        }
        track.lastAudio = .now
        tracks[frame.source] = track
        do {
            try await track.socket.send(.data(frame.pcm16))
        } catch {
            failed(source: frame.source, epoch: frame.epoch)
            throw ServiceError("stt_disconnected", "Cloud transcription is disconnected.", retryable: true)
        }
    }

    public func stop(source: AudioSource) { close(source: source) }

    public func finish() async {
        let active = tracks.mapValues { ($0.epoch, $0.socket) }
        for source in active.keys {
            tracks[source]?.closing = true
            tracks[source]?.keepAlive?.cancel()
        }
        let closeRequests = active.values.map { _, socket in
            Task { try? await socket.send(.string(#"{"type":"CloseStream"}"#)) }
        }
        if !active.isEmpty { try? await Task.sleep(for: .milliseconds(900)) }
        for (source, item) in active where tracks[source]?.epoch == item.0 {
            close(source: source)
        }
        for request in closeRequests { request.cancel() }
    }

    private func receive(_ message: URLSessionWebSocketTask.Message, source: AudioSource, epoch: UUID) {
        guard var track = tracks[source], track.epoch == epoch else { return }
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return
        }
        if let events = try? track.decoder?.decode(data) {
            for event in events { output.yield(event) }
        }
        tracks[source] = track
    }

    private func isIdle(source: AudioSource, epoch: UUID) -> Bool {
        guard let track = tracks[source], track.epoch == epoch, !track.closing else { return false }
        return ContinuousClock.now - track.lastAudio >= .seconds(3)
    }

    private func failed(source: AudioSource, epoch: UUID) {
        guard let track = tracks[source], track.epoch == epoch else { return }
        if !track.closing { output.yield(.health(source, .degraded, code: "stt_disconnected")) }
        close(source: source)
    }

    private func close(source: AudioSource) {
        guard let track = tracks.removeValue(forKey: source) else { return }
        track.socket.cancel(with: .goingAway, reason: nil)
        track.keepAlive?.cancel()
        track.receive?.cancel()
    }

    deinit {
        session.invalidateAndCancel()
        output.finish()
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
