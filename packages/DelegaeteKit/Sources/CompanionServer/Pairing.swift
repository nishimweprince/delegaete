import CryptoKit
import Domain
import Foundation
import Security

public actor Pairing {
    public struct Invitation: Sendable {
        public let token: String
        public let expiresAt: Int64
    }

    public struct Pending: Codable, Sendable {
        public let displayCode: String
        public let deviceLabel: String
        public let expiresAt: Int64
    }

    public struct Exchange: Codable, Sendable {
        public let ticket: String
        public let displayCode: String
        public let expiresAt: Int64
    }

    public struct Grant: Sendable {
        public let id: UUID
        public let deviceLabel: String
        public let sessionId: UUID?
        public let expiresAt: Int64
    }

    public enum Claim: Sendable {
        case pending
        case approved(cookie: String, sessionId: UUID?)
    }

    private struct Record {
        let info: Pending
        let deadline: ContinuousClock.Instant
        var approved = false
    }

    private struct ActiveGrant {
        var grant: Grant
        let deadline: ContinuousClock.Instant
    }

    private var invitations: [SHA256.Digest: ContinuousClock.Instant] = [:]
    private var pending: [SHA256.Digest: Record] = [:]
    private var grants: [SHA256.Digest: ActiveGrant] = [:]
    private var liveSession: UUID?
    private var revocations: [UUID: [UUID: @Sendable () -> Void]] = [:]
    private let now: @Sendable () -> ContinuousClock.Instant

    public init() { now = { .now } }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) { self.now = now }

    public func invite() throws -> Invitation {
        prune()
        invitations.removeAll()
        let token = try randomToken()
        invitations[digest(token)] = now().advanced(by: .seconds(120))
        return Invitation(token: token, expiresAt: expiry(after: 120))
    }

    public func exchange(token: String, deviceLabel: String) throws -> Exchange {
        prune()
        let label = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 80, !label.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else {
            throw ServiceError("invalid_device_label", "Enter a device label of 1 to 80 characters.")
        }
        guard token.utf8.count == 43, invitations[digest(token)] != nil else { throw unavailable }
        let ticket = try randomToken()
        let code = String(format: "%06d", try randomCode())
        invitations[digest(token)] = nil
        let deadline = now().advanced(by: .seconds(120))
        let info = Pending(displayCode: code, deviceLabel: label, expiresAt: expiry(after: 120))
        pending[digest(ticket)] = Record(info: info, deadline: deadline)
        return Exchange(ticket: ticket, displayCode: code, expiresAt: info.expiresAt)
    }

    public func requests() -> [Pending] {
        prune()
        return pending.values.filter { !$0.approved }.map(\.info).sorted { $0.expiresAt < $1.expiresAt }
    }

    public func approve(code: String) throws {
        prune()
        guard let key = pending.first(where: { $0.value.info.displayCode == code && !$0.value.approved })?.key
        else { throw unavailable }
        let reservations = pending.values.filter(\.approved).count
        guard grants.count + reservations < 2 else {
            throw ServiceError("device_limit", "Up to two browsers can pair at a time.")
        }
        pending[key]?.approved = true
    }

    public func claim(ticket: String) throws -> Claim {
        prune()
        guard ticket.utf8.count == 43, let request = pending[digest(ticket)] else { throw unavailable }
        guard request.approved else { return .pending }
        let cookie = try randomToken()
        pending[digest(ticket)] = nil
        let grant = Grant(id: UUID(), deviceLabel: request.info.deviceLabel,
                          sessionId: liveSession, expiresAt: expiry(after: 8 * 3600))
        grants[digest(cookie)] = ActiveGrant(grant: grant, deadline: now().advanced(by: .seconds(8 * 3600)))
        return .approved(cookie: cookie, sessionId: liveSession)
    }

    public func validate(cookie: String) -> Grant? {
        prune()
        guard cookie.utf8.count == 43 else { return nil }
        return grants[digest(cookie)]?.grant
    }

    public func devices() -> [Grant] {
        prune()
        return grants.values.map(\.grant).sorted { $0.expiresAt < $1.expiresAt }
    }

    public func setSession(_ id: UUID?) {
        prune()
        if let old = liveSession, old != id {
            for grant in grants.values.map(\.grant) where grant.sessionId == old {
                revoke(grant.id)
            }
            invitations.removeAll()
            pending.removeAll()
        }
        liveSession = id
        guard let id else { return }
        for key in Array(grants.keys) {
            guard var active = grants[key], active.grant.sessionId == nil else { continue }
            let old = active.grant
            active.grant = Grant(id: old.id, deviceLabel: old.deviceLabel, sessionId: id, expiresAt: old.expiresAt)
            grants[key] = active
        }
    }

    public func registerSocket(grantID: UUID, socketID: UUID, close: @escaping @Sendable () -> Void) -> Bool {
        prune()
        guard grants.values.contains(where: { $0.grant.id == grantID }) else { return false }
        revocations[grantID, default: [:]][socketID] = close
        return true
    }

    func authorizesSocket(grantID: UUID, sessionID: UUID) -> Bool {
        socketDeadline(grantID: grantID, sessionID: sessionID) != nil
    }

    func socketDeadline(grantID: UUID, sessionID: UUID) -> ContinuousClock.Instant? {
        prune()
        return grants.values.first { $0.grant.id == grantID && $0.grant.sessionId == sessionID }?.deadline
    }

    public func unregisterSocket(grantID: UUID, socketID: UUID) {
        revocations[grantID]?[socketID] = nil
        if revocations[grantID]?.isEmpty == true { revocations[grantID] = nil }
    }

    public func revoke(_ id: UUID) {
        if let key = grants.first(where: { $0.value.grant.id == id })?.key { grants[key] = nil }
        closeSockets(for: id)
    }

    public func reset() {
        invitations.removeAll()
        pending.removeAll()
        for id in grants.values.map({ $0.grant.id }) { revoke(id) }
    }

    private var unavailable: ServiceError {
        ServiceError("pairing_unavailable", "The invitation or request expired. Open a new QR code.")
    }

    private func prune() {
        let now = now()
        invitations = invitations.filter { $0.value > now }
        pending = pending.filter { $0.value.deadline > now }
        for id in grants.values.filter({ $0.deadline <= now }).map({ $0.grant.id }) { revoke(id) }
    }

    private func closeSockets(for id: UUID) {
        guard let sockets = revocations.removeValue(forKey: id) else { return }
        for close in sockets.values { close() }
    }

    private func digest(_ text: String) -> SHA256.Digest { SHA256.hash(data: Data(text.utf8)) }

    private func expiry(after seconds: Int) -> Int64 {
        Int64(Date().addingTimeInterval(TimeInterval(seconds)).timeIntervalSince1970 * 1000)
    }

    private func randomToken() throws -> String {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw entropyUnavailable }
        return data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func randomCode() throws -> UInt32 {
        for _ in 0..<16 {
            var value: UInt32 = 0
            let status = withUnsafeMutableBytes(of: &value) { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            guard status == errSecSuccess else { throw entropyUnavailable }
            let code = value % 1_000_000
            let text = String(format: "%06d", code)
            if value < 4_294_000_000, !pending.values.contains(where: { $0.info.displayCode == text }) {
                return code
            }
        }
        throw entropyUnavailable
    }

    private var entropyUnavailable: ServiceError {
        ServiceError("pairing_entropy", "The Mac could not generate a pairing secret.", retryable: true)
    }
}
