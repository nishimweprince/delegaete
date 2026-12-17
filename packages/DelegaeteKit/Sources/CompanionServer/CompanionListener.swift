import Domain
import Foundation
import NIOSSL
import Session
import Vapor

public actor CompanionListener {
    private var app: Application?
    private var changing = false
    private var networkMonitor: Task<Void, Never>?
    public nonisolated let pairing: Pairing
    public nonisolated let authority: CompanionCertificateAuthority

    public init(pairing: Pairing = Pairing(), authority: CompanionCertificateAuthority = CompanionCertificateAuthority()) {
        self.pairing = pairing
        self.authority = authority
    }

    public func start(interface: LANInterface, port: Int = 8443, useHostname: Bool = false,
                      assets: URL, coordinator: SessionCoordinator) async throws -> URL {
        guard app == nil, !changing else { throw ServiceError("listener_running", "Stop the current companion listener first.") }
        guard (1024...65535).contains(port) else { throw ServiceError("listener_port", "Enter a port between 1024 and 65535.") }
        changing = true
        defer { changing = false }
        let config = try await authority.certificate(for: interface, useHostname: useHostname)
        let host = useHostname ? LANInterface.localHostname ?? interface.address : interface.address
        guard let origin = URL(string: "https://\(host):\(port)") else {
            throw ServiceError("listener_origin", "The selected LAN address is unavailable.")
        }
        let routes = try CompanionRoutes(origin: origin, assets: assets, pairing: pairing, coordinator: coordinator)
        let instance = try await Application.make(.production)
        instance.logger = .init(label: "delegaete.companion", factory: { _ in SwiftLogNoOpLogHandler() })
        do {
            instance.http.server.configuration.hostname = interface.address
            instance.http.server.configuration.port = port
            instance.http.server.configuration.tlsConfiguration = config
            instance.http.server.configuration.supportVersions = [.one]
            instance.http.server.configuration.requestDecompression = .disabled
            instance.routes.defaultMaxBodySize = "16kb"
            routes.register(instance)
            await pairing.setSession(await coordinator.status()?.id)
            try await instance.asyncBoot()
            try await instance.server.start(address: nil)
            app = instance
            networkMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { return }
                    guard LANInterface.available().contains(where: { $0.id == interface.id }),
                          !useHostname || LANInterface.localHostname == host else {
                        await self?.stop()
                        return
                    }
                }
            }
            return origin
        } catch {
            try? await instance.asyncShutdown()
            throw error
        }
    }

    public func stop() async {
        networkMonitor?.cancel()
        networkMonitor = nil
        guard let instance = app else { return }
        app = nil
        changing = true
        await pairing.reset()
        await instance.server.shutdown()
        try? await instance.asyncShutdown()
        changing = false
    }

    public var running: Bool { app != nil }
}

final class CompanionRoutes: Sendable {
    private struct Asset: Sendable {
        let data: Data
        let contentType: String
    }

    private struct ExchangeInput: Decodable {
        let token: String
        let deviceLabel: String
    }

    private struct ClaimInput: Decodable { let ticket: String }
    private struct Hello: Decodable { let sessionId: UUID?; let afterSeq: Int64? }
    private struct Cancel: Decodable { let id: UUID }

    private let pairing: Pairing
    private let coordinator: SessionCoordinator
    private let origin: String
    private let host: String
    private let assets: [String: Asset]
    private let limiter = RequestLimiter()
    private static let cookieName = "__Host-delegaete"
    private static let protocols = "Sec-WebSocket-Protocol"

    init(origin: URL, assets: URL, pairing: Pairing, coordinator: SessionCoordinator) throws {
        self.origin = origin.absoluteString
        self.host = "\(origin.host ?? ""):\(origin.port ?? 443)"
        self.pairing = pairing
        self.coordinator = coordinator
        let index = assets.appending(path: "index.html")
        guard FileManager.default.fileExists(atPath: index.path) else {
            throw ServiceError("companion_assets", "Build the companion bundle before enabling LAN sharing.")
        }
        var files = ["index.html": Asset(data: try Data(contentsOf: index), contentType: "text/html; charset=utf-8")]
        let directory = assets.appending(path: "assets")
        let types = ["js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8", "woff2": "font/woff2", "woff": "font/woff"]
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) {
            guard let type = types[file.pathExtension], try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { continue }
            files[file.lastPathComponent] = Asset(data: try Data(contentsOf: file), contentType: type)
        }
        self.assets = files
    }

    func register(_ app: Application) {
        app.get { request in self.staticResponse(request, name: "index.html") }
        app.get("pair") { request in self.staticResponse(request, name: "index.html") }
        app.get("assets", ":name") { request in
            self.staticResponse(request, name: request.parameters.get("name") ?? "")
        }
        let api = app.grouped("api", "v1")
        api.post("pair", "exchange") { request async -> Response in
            await self.respond {
                try await self.validateRequest(request, mutation: true)
                let input: ExchangeInput = try self.decode(request)
                let exchange = try await self.pairing.exchange(token: input.token, deviceLabel: input.deviceLabel)
                return try self.json(exchange, status: .accepted)
            }
        }
        api.post("pair", "claim") { request async -> Response in
            await self.respond {
                try await self.validateRequest(request, mutation: true)
                let input: ClaimInput = try self.decode(request)
                switch try await self.pairing.claim(ticket: input.ticket) {
                case .pending: return try self.json(JSONValue.object([:]), status: .accepted)
                case .approved(let value, let sessionID):
                    let response = try self.json(JSONValue.object(["sessionId": sessionID.map { .string($0.uuidString) } ?? .null]))
                    self.setCookie(response, value: value, age: 8 * 3600)
                    return response
                }
            }
        }
        api.get("session") { request async -> Response in
            await self.respond {
                try await self.validateRequest(request)
                let grant = try await self.grant(request)
                if grant.sessionId == nil { return self.empty() }
                guard let status = await self.coordinator.status(), status.id == grant.sessionId else { throw self.forbidden }
                return try self.json(status)
            }
        }
        api.get("session", "transcript") { request async -> Response in
            await self.respond {
                try await self.validateRequest(request)
                let grant = try await self.grant(request)
                guard let sessionId = grant.sessionId, await self.coordinator.status()?.id == sessionId else { throw self.forbidden }
                let cursor: String? = try? request.query.get(String.self, at: "before")
                let limit: Int? = try? request.query.get(Int.self, at: "limit")
                if let limit, !(1...100).contains(limit) { throw ServiceError("invalid_limit", "Use a limit between 1 and 100.") }
                return try self.json(await self.coordinator.transcript(sessionId: sessionId, before: cursor, limit: limit ?? 100))
            }
        }
        api.post("unpair") { request async -> Response in
            await self.respond {
                try await self.validateRequest(request, mutation: true)
                let grant = try await self.grant(request)
                await self.pairing.revoke(grant.id)
                let response = self.empty()
                self.setCookie(response, value: "", age: 0)
                return response
            }
        }
        api.get("ws") { request async -> Response in
            await self.respond {
                try await self.validateRequest(request, websocket: true)
                let grant = try await self.grant(request)
                guard let sessionId = grant.sessionId, await self.coordinator.status()?.id == sessionId else { throw self.forbidden }
                let protocolHeaders = request.headers[Self.protocols].flatMap { $0.split(separator: ",") }
                guard protocolHeaders.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "delegaete.v1" }) else {
                    throw ServiceError("invalid_websocket_protocol", "The browser protocol version is unsupported.")
                }
                return request.webSocket(maxFrameSize: .init(integerLiteral: 32 * 1024), shouldUpgrade: { request in
                    var headers = HTTPHeaders()
                    headers.add(name: Self.protocols, value: "delegaete.v1")
                    return request.eventLoop.makeSucceededFuture(headers)
                }, onUpgrade: { _, socket in
                    self.attach(socket, grant: grant, sessionId: sessionId)
                })
            }
        }
    }

    private func attach(_ socket: WebSocket, grant: Pairing.Grant, sessionId: UUID) {
        let (messages, input) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingOldest(16))
        socket.onText { _, text in
            guard text.utf8.count <= 32 * 1024 else {
                input.finish()
                return
            }
            if case .dropped = input.yield(text) { input.finish() }
        }
        socket.onBinary { _, _ in input.finish() }
        socket.onClose.whenComplete { _ in input.finish() }
        // WebSocketKit automatically pings and closes sockets that miss a pong.
        socket.pingInterval = .seconds(15)
        Task { await run(socket, grant: grant, sessionId: sessionId, messages: messages, input: input) }
    }

    private func run(_ socket: WebSocket, grant: Pairing.Grant, sessionId: UUID, messages: AsyncStream<String>,
                     input: AsyncStream<String>.Continuation) async {
        let socketID = UUID()
        guard await pairing.registerSocket(grantID: grant.id, socketID: socketID, close: {
            input.finish()
            socket.close(promise: nil)
        }) else {
            try? await socket.close()
            return
        }
        do {
            let first = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    var reader = messages.makeAsyncIterator()
                    guard let first = await reader.next() else { throw self.unauthorized }
                    return first
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw ServiceError("hello_timeout", "The companion handshake timed out.")
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw self.unauthorized }
                return first
            }
            let message = try parse(first)
            guard message.type == "client.hello", message.sessionId == nil, message.commandId == nil,
                  message.seq == nil else { throw forbidden }
            let hello = try message.payload.decode(Hello.self)
            guard hello.sessionId == nil || hello.sessionId == sessionId else { throw forbidden }
            let subscription = try await coordinator.subscribe(sessionId: sessionId,
                                                                afterSeq: hello.sessionId == nil ? nil : hello.afterSeq)
            for event in subscription.initial {
                guard await pairing.authorizesSocket(grantID: grant.id, sessionID: sessionId) else { throw unauthorized }
                try await send(event, socket: socket)
            }
            try await send(SessionMessage(type: "session.ready", sessionId: sessionId, payload: .object([:])), socket: socket)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await update in subscription.updates {
                        guard await self.pairing.authorizesSocket(grantID: grant.id, sessionID: sessionId) else { return }
                        try await self.send(update, socket: socket)
                        await subscription.delivered()
                    }
                }
                group.addTask {
                    for await text in messages {
                        try await self.process(text, socket: socket, grant: grant, sessionId: sessionId)
                    }
                }
                group.addTask {
                    guard let deadline = await self.pairing.socketDeadline(grantID: grant.id, sessionID: sessionId) else { return }
                    try await ContinuousClock().sleep(until: deadline)
                    await self.pairing.revoke(grant.id)
                }
                defer {
                    // Closing the channel also releases pending writes if a child throws.
                    socket.close(promise: nil)
                    input.finish()
                    group.cancelAll()
                }
                _ = try await group.next()
            }
        } catch {
            try? await socket.close(code: .policyViolation)
        }
        input.finish()
        try? await socket.close()
        await pairing.unregisterSocket(grantID: grant.id, socketID: socketID)
    }

    private func process(_ text: String, socket: WebSocket, grant: Pairing.Grant, sessionId: UUID) async throws {
        try await limiter.take(key: "command:" + grant.id.uuidString, limit: 16, seconds: 10)
        guard await pairing.authorizesSocket(grantID: grant.id, sessionID: sessionId) else { throw unauthorized }
        let message = try parse(text)
        guard message.sessionId == sessionId, message.seq == nil else { throw forbidden }
        if message.type == "generation.paint", message.commandId == nil {
            let paint = try message.payload.decode(Cancel.self)
            await coordinator.reportBrowserPaint(generationID: paint.id, sessionID: sessionId)
            return
        }
        guard let id = message.commandId else { throw forbidden }
        let command = CommandContext(grantId: grant.id, commandId: id)
        let payload: JSONValue
        let type: String
        do {
            let result: CommandResult
            switch message.type {
            case "ask.create":
                result = try await coordinator.ask(message.payload.decode(AskInput.self), sessionId: sessionId, command: command)
            case "generation.cancel":
                result = try await coordinator.cancel(message.payload.decode(Cancel.self).id, sessionId: sessionId, command: command)
            case "session.auto.disable":
                guard message.payload == .object([:]) else { throw ServiceError("invalid_command", "Invalid automatic mode command.") }
                result = try await coordinator.setAutomation(false, sessionId: sessionId, command: command)
            default:
                throw ServiceError("unknown_command", "This browser command is unsupported.")
            }
            type = result.error == nil ? "command.ack" : "command.error"
            payload = try .encode(result)
        } catch {
            let failure = error as? ServiceError ?? ServiceError("invalid_command", "The command could not be processed.")
            try await send(SessionMessage(type: "command.error", sessionId: sessionId, commandId: id,
                                          payload: .object(["error": try .encode(failure)])), socket: socket)
            return
        }
        try await send(SessionMessage(type: type, sessionId: sessionId, commandId: id, payload: payload), socket: socket)
    }

    private func parse(_ text: String) throws -> SessionMessage {
        let message = try JSONDecoder().decode(SessionMessage.self, from: Data(text.utf8))
        guard message.v == 1 else { throw forbidden }
        return message
    }

    private func send(_ event: SessionMessage, socket: WebSocket) async throws {
        let data = try JSONEncoder().encode(event)
        guard data.count <= 512 * 1024 else { throw ServiceError("websocket_backpressure", "Refresh the companion state.") }
        try await socket.send(String(decoding: data, as: UTF8.self))
    }

    private func staticResponse(_ request: Request, name: String) -> Response {
        guard request.headers[.host] == [host] else { return error(forbidden, status: .forbidden) }
        guard let asset = assets[name] else { return error(ServiceError("asset_missing", "The companion file is missing."), status: .notFound) }
        var headers = securityHeaders()
        headers.replaceOrAdd(name: .contentType, value: asset.contentType)
        return Response(status: .ok, headers: headers, body: .init(data: asset.data))
    }

    private func validateRequest(_ request: Request, mutation: Bool = false, websocket: Bool = false) async throws {
        guard request.headers[.host] == [host] else { throw forbidden }
        let origins = request.headers[.origin]
        if mutation || websocket || !origins.isEmpty {
            guard origins == [origin] else { throw forbidden }
        }
        if mutation {
            let contentType = request.headers[.contentType]
            guard contentType.count == 1,
                  contentType[0].split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json",
                  request.headers[.contentEncoding].isEmpty,
                  (request.body.data?.readableBytes ?? 0) <= 16 * 1024 else {
                throw ServiceError("invalid_content", "Send a JSON request of at most 16 KiB.")
            }
        }
        try await limiter.take(key: "ip:" + (request.remoteAddress?.ipAddress ?? "unknown"), limit: 80, seconds: 60)
    }

    private func grant(_ request: Request) async throws -> Pairing.Grant {
        guard let cookie = request.cookies[Self.cookieName]?.string, let grant = await pairing.validate(cookie: cookie) else {
            throw unauthorized
        }
        try await limiter.take(key: "http:" + grant.id.uuidString, limit: 100, seconds: 60)
        return grant
    }

    private func decode<T: Decodable>(_ request: Request) throws -> T {
        guard let data = request.body.data else { throw ServiceError("invalid_input", "A JSON request body is required.") }
        return try JSONDecoder().decode(T.self, from: Data(data.readableBytesView))
    }

    private func respond(_ body: () async throws -> Response) async -> Response {
        do { return try await body() }
        catch let error as ServiceError {
            let status: HTTPResponseStatus = switch error.code {
            case "pairing_unavailable": .gone
            case "unauthorized": .unauthorized
            case "forbidden": .forbidden
            case "rate_limited": .tooManyRequests
            case "session_unavailable": .forbidden
            default: .badRequest
            }
            return self.error(error, status: status)
        } catch is DecodingError {
            return self.error(ServiceError("invalid_input", "The request fields are invalid."), status: .badRequest)
        } catch {
            return self.error(ServiceError("server_error", "The Mac could not process the request.", retryable: true),
                              status: .internalServerError)
        }
    }

    private func error(_ failure: ServiceError, status: HTTPResponseStatus) -> Response {
        struct ErrorBody: Encodable { let error: ServiceError }
        return (try? json(ErrorBody(error: failure), status: status)) ?? Response(status: status, headers: securityHeaders())
    }

    private func json<T: Encodable>(_ payload: T, status: HTTPResponseStatus = .ok) throws -> Response {
        var headers = securityHeaders()
        headers.replaceOrAdd(name: .contentType, value: "application/json; charset=utf-8")
        return Response(status: status, headers: headers, body: .init(data: try JSONEncoder().encode(payload)))
    }

    private func empty() -> Response { Response(status: .noContent, headers: securityHeaders()) }

    private func setCookie(_ response: Response, value: String, age: Int) {
        response.headers.add(name: .setCookie, value:
            "\(Self.cookieName)=\(value); Max-Age=\(age); Secure; HttpOnly; SameSite=Strict; Path=/")
    }

    private func securityHeaders() -> HTTPHeaders {
        var headers = HTTPHeaders()
        headers.add(name: .cacheControl, value: "no-store")
        headers.add(name: "Referrer-Policy", value: "no-referrer")
        headers.add(name: "X-Content-Type-Options", value: "nosniff")
        headers.add(name: "Content-Security-Policy", value:
            "default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; connect-src 'self' wss://\(host); frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
        return headers
    }

    private var forbidden: ServiceError { ServiceError("forbidden", "Open the Mac's exact companion address.") }
    private var unauthorized: ServiceError { ServiceError("unauthorized", "Pair this browser on the Mac.") }
}

private actor RequestLimiter {
    private struct Bucket { var count: Int; let expires: ContinuousClock.Instant }
    private var buckets: [String: Bucket] = [:]

    func take(key: String, limit: Int, seconds: Int) throws {
        let now = ContinuousClock.now
        if buckets.count >= 512 { buckets = buckets.filter { $0.value.expires > now } }
        var bucket = buckets[key] ?? Bucket(count: 0, expires: now.advanced(by: .seconds(seconds)))
        if bucket.expires <= now { bucket = Bucket(count: 0, expires: now.advanced(by: .seconds(seconds))) }
        guard bucket.count < limit, buckets[key] != nil || buckets.count < 512 else {
            throw ServiceError("rate_limited", "Too many requests. Try again shortly.",
                               retryable: true, retryAfterMs: Int(max(1, (bucket.expires - now).components.seconds)) * 1000)
        }
        bucket.count += 1
        buckets[key] = bucket
    }
}
