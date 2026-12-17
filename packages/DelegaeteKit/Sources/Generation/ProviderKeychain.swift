import Domain
import Foundation
import Security

public enum ProviderKeychain {
    private static let service = "app.delegaete.provider"

    public static func store(_ key: String, id: UUID) throws {
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard !data.isEmpty else { throw ServiceError("empty_key", "Enter a provider key.") }
        let identity = query(id)
        let state = SecItemUpdate(identity as CFDictionary, [kSecValueData: data] as CFDictionary)
        if state == errSecItemNotFound {
            var item = identity
            item[kSecValueData] = data
            item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(state)
        }
    }

    public static func read(_ id: UUID) throws -> String? {
        var item = query(id)
        item[kSecReturnData] = true
        item[kSecMatchLimit] = kSecMatchLimitOne
        var output: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &output)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = output as? Data, let key = String(data: data, encoding: .utf8) else {
            throw ServiceError("invalid_key", "Re-enter the provider key.")
        }
        return key
    }

    public static func remove(_ id: UUID) throws {
        let state = SecItemDelete(query(id) as CFDictionary)
        if state != errSecItemNotFound { try check(state) }
    }

    private static func query(_ id: UUID) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: id.uuidString,
            kSecUseDataProtectionKeychain: true,
        ]
    }

    private static func check(_ state: OSStatus) throws {
        guard state == errSecSuccess else {
            throw ServiceError("keychain_unavailable", "Unlock the Mac and check Keychain access.", retryable: true)
        }
    }
}
