import Foundation
import Security

/// The API key in the login keychain, as a generic password with service `ai.lingospeak.demo` and
/// account `api-key`.
///
/// Errors carry the keychain's status and never the key. Nothing here logs.
enum KeychainStore {
    static let service = "ai.lingospeak.demo"
    static let account = "api-key"

    /// A keychain call that failed.
    struct Failure: Error, LocalizedError {
        let status: OSStatus
        let action: String

        var errorDescription: String? {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            return "The keychain could not \(action) the API key: \(reason)"
        }
    }

    /// Whether a key is stored. Reads only the item's attributes, not the key.
    static func hasKey() -> Bool {
        var query = baseQuery
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// The stored key, or `nil` when there is none.
    static func readKey() throws -> String? {
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
                throw Failure(status: errSecDecode, action: "read")
            }
            return key
        case errSecItemNotFound:
            return nil
        default:
            throw Failure(status: status, action: "read")
        }
    }

    /// Stores `key`, replacing the one stored before.
    static func saveKey(_ key: String) throws {
        let data = Data(key.utf8)
        let update = SecItemUpdate(
            baseQuery as CFDictionary, [kSecValueData: data] as CFDictionary)
        switch update {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = baseQuery
            item[kSecValueData] = data
            item[kSecAttrLabel] = "LingoSpeak Demo API key"
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw Failure(status: status, action: "save") }
        default:
            throw Failure(status: update, action: "save")
        }
    }

    /// Removes the stored key. Removing a key that is not there is not an error.
    static func deleteKey() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure(status: status, action: "remove")
        }
    }

    private static var baseQuery: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }
}
