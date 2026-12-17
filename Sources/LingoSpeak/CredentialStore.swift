import Foundation
import Security

/// Somewhere to keep the credential: a runtime token a shipped app's server minted, for example.
///
/// A shipped app persists its short-lived runtime token (`lst_...`) through a store like
/// ``KeychainCredentialStore`` and loads it at launch with ``LingoSpeak/loadCredential(from:)``.
/// The API key (`ls_...`) never belongs in an app; `LINGOSPEAK_API_KEY` is for development only.
public protocol CredentialStore {
    /// The stored credential, or `nil` when there is none.
    func read() throws -> String?

    /// Stores `credential`, replacing the one stored before.
    func save(_ credential: String) throws

    /// Removes the stored credential. Removing a credential that is not there is not an error.
    func delete() throws
}

/// A keychain call that failed.
///
/// Carries the keychain's `OSStatus` only, never the credential.
public struct CredentialStoreError: Error, Equatable, Sendable {
    /// The keychain call's status.
    public let status: OSStatus
    /// What the keychain was asked to do: `read`, `save` or `delete`.
    public let action: String

    /// An error for the keychain call named by `action`, which failed with `status`.
    public init(status: OSStatus, action: String) {
        self.status = status
        self.action = action
    }
}

extension CredentialStoreError: LocalizedError {
    /// The keychain's reason for the failure, with the call that failed.
    public var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "The keychain could not \(action) the credential: \(reason)"
    }
}

/// The credential in the keychain, as a generic password.
///
/// The defaults are service `ai.lingospeak.sdk` and account `credential`; pass other values to
/// keep a credential apart, for example per environment or per account. Errors carry the
/// keychain's status and never the credential. Nothing here logs.
public struct KeychainCredentialStore: CredentialStore, Sendable {
    /// The keychain item's service.
    public let service: String
    /// The keychain item's account.
    public let account: String

    /// A store for the keychain item with the given `service` and `account`.
    ///
    /// The defaults are service `ai.lingospeak.sdk` and account `credential`.
    public init(service: String = "ai.lingospeak.sdk", account: String = "credential") {
        self.service = service
        self.account = account
    }

    /// The stored credential, or `nil` when there is none.
    ///
    /// - Throws: ``CredentialStoreError`` when the keychain cannot be read.
    public func read() throws -> String? {
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let credential = String(data: data, encoding: .utf8)
            else {
                throw CredentialStoreError(status: errSecDecode, action: "read")
            }
            return credential
        case errSecItemNotFound:
            return nil
        default:
            throw CredentialStoreError(status: status, action: "read")
        }
    }

    /// Stores `credential`, replacing the one stored before.
    ///
    /// - Throws: ``CredentialStoreError`` when the keychain cannot be written.
    public func save(_ credential: String) throws {
        let data = Data(credential.utf8)
        // ThisDeviceOnly on both the update and the add, so a credential stored
        // by an older build migrates on its next save: the item must not move
        // to another device inside an encrypted backup.
        let accessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        let update = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData: data, kSecAttrAccessible: accessible] as CFDictionary)
        switch update {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = baseQuery
            item[kSecValueData] = data
            item[kSecAttrLabel] = "LingoSpeak credential"
            item[kSecAttrAccessible] = accessible
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw CredentialStoreError(status: status, action: "save")
            }
        default:
            throw CredentialStoreError(status: update, action: "save")
        }
    }

    /// Removes the stored credential. Removing a credential that is not there is not an error.
    ///
    /// - Throws: ``CredentialStoreError`` when the keychain cannot be written.
    public func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError(status: status, action: "delete")
        }
    }

    private var baseQuery: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }
}
