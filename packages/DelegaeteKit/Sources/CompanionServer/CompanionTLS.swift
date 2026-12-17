import CryptoKit
import Darwin
import Domain
import Foundation
import NIOSSL
import Security
import SwiftASN1
import SystemConfiguration
import X509

public struct LANInterface: Identifiable, Sendable {
    public let name: String
    public let address: String
    public var id: String { "\(name):\(address)" }

    public static func available() -> [LANInterface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [LANInterface] = []
        var item = first
        while let current = item {
            let entry = current.pointee
            item = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  entry.ifa_flags & UInt32(IFF_POINTOPOINT) == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            result.append(LANInterface(name: name, address: text))
        }
        return result.sorted { $0.id < $1.id }
    }

    public static var localHostname: String? {
        guard let value = SCDynamicStoreCopyLocalHostName(nil) as String?, !value.isEmpty else { return nil }
        return value.lowercased() + ".local"
    }
}

public struct CompanionTrust: Sendable {
    public let certificate: Data
    public let fingerprint: String
}

public actor CompanionCertificateAuthority {
    private struct Root: Codable {
        let privateKey: Data
        let certificate: Data
    }

    private let account: String

    public init() { self.account = "installation-ca-v1" }

    public func trust() throws -> CompanionTrust {
        let data = try root().certificate
        let fingerprint = SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined(separator: ":")
        return CompanionTrust(certificate: data, fingerprint: fingerprint)
    }

    public func reset() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError }
    }

    func certificate(for interface: LANInterface, useHostname: Bool) throws -> TLSConfiguration {
        guard LANInterface.available().contains(where: { $0.id == interface.id }) else {
            throw ServiceError("lan_address_changed", "Select an active LAN interface on the Mac.")
        }
        return try Self.issue(address: interface.address, hostname: useHostname ? LANInterface.localHostname : nil, root: root())
    }

    static func loopbackIdentity() throws -> (tls: TLSConfiguration, certificate: Data) {
        let root = try makeRoot()
        return (try issue(address: "127.0.0.1", hostname: nil, root: root), root.certificate)
    }

    private static func issue(address: String, hostname: String?, root: Root) throws -> TLSConfiguration {
        var ip = in_addr()
        guard inet_pton(AF_INET, address, &ip) == 1 else {
            throw ServiceError("lan_address_invalid", "Select a peer-reachable IPv4 interface.")
        }
        var names: [GeneralName] = [.ipAddress(ASN1OctetString(contentBytes: withUnsafeBytes(of: ip) { ArraySlice($0) }))]
        if let hostname { names.append(.dnsName(hostname)) }
        let issuer = try Certificate(derEncoded: Array(root.certificate))
        let issuerKey = try P256.Signing.PrivateKey(rawRepresentation: root.privateKey)
        let leaf = P256.Signing.PrivateKey()
        let subject = try DistinguishedName { CommonName("Delegaete Companion") }
        let now = Date()
        let cert = try Certificate(version: .v3, serialNumber: .init(), publicKey: .init(leaf.publicKey),
                                   notValidBefore: now.addingTimeInterval(-300), notValidAfter: now.addingTimeInterval(24 * 3600),
                                   issuer: issuer.subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
                                   extensions: Certificate.Extensions {
                                       Critical(BasicConstraints.notCertificateAuthority)
                                       Critical(KeyUsage(digitalSignature: true))
                                       try ExtendedKeyUsage([.serverAuth])
                                       SubjectAlternativeNames(names)
                                   }, issuerPrivateKey: .init(issuerKey))
        var der = DER.Serializer()
        try cert.serialize(into: &der)
        let sslCertificate = try NIOSSLCertificate(bytes: der.serializedBytes, format: .der)
        let sslKey = try NIOSSLPrivateKey(bytes: Array(leaf.pemRepresentation.utf8), format: .pem)
        var config = TLSConfiguration.makeServerConfiguration(certificateChain: [.certificate(sslCertificate)],
                                                              privateKey: .privateKey(sslKey))
        config.minimumTLSVersion = .tlsv12
        return config
    }

    private func root() throws -> Root {
        var find = query
        find[kSecReturnData] = true
        find[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return try JSONDecoder().decode(Root.self, from: data)
        }
        guard status == errSecItemNotFound else { throw keychainError }
        let root = try Self.makeRoot()
        var item = query
        item[kSecValueData] = try JSONEncoder().encode(root)
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem { return try self.root() }
        guard added == errSecSuccess else { throw keychainError }
        return root
    }

    private static func makeRoot() throws -> Root {
        let key = P256.Signing.PrivateKey()
        let name = try DistinguishedName { CommonName("Delegaete Local Companion CA") }
        let now = Date()
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(key.publicKey),
            notValidBefore: now.addingTimeInterval(-300), notValidAfter: now.addingTimeInterval(365 * 5 * 24 * 3600),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true))
                SubjectKeyIdentifier(keyIdentifier: ArraySlice(Insecure.SHA1.hash(data: key.publicKey.derRepresentation)))
            }, issuerPrivateKey: .init(key)
        )
        var serializer = DER.Serializer()
        try certificate.serialize(into: &serializer)
        return Root(privateKey: key.rawRepresentation, certificate: Data(serializer.serializedBytes))
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "app.delegaete.lan",
         kSecAttrAccount: account, kSecUseDataProtectionKeychain: true]
    }

    private var keychainError: ServiceError {
        ServiceError("companion_keychain", "Unlock the Mac and check Keychain access.", retryable: true)
    }
}
