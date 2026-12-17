import Foundation
import Security
import XCTest

@testable import LingoSpeak

/// An in-memory credential store, so the store contract and the `LingoSpeak` helpers are tested
/// without touching the real keychain.
final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private var value: String?
    private let lock = NSLock()

    func read() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func save(_ credential: String) throws {
        lock.lock()
        defer { lock.unlock() }
        value = credential
    }

    func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        value = nil
    }
}

final class CredentialStoreTests: XCTestCase {
    func testSavedCredentialReadsBack() throws {
        let store = InMemoryCredentialStore()
        XCTAssertNil(try store.read())

        try store.save("lst_roundtrip")
        XCTAssertEqual(try store.read(), "lst_roundtrip")
    }

    func testSavingReplacesTheStoredCredential() throws {
        let store = InMemoryCredentialStore()
        try LingoSpeak.saveCredential("lst_first", to: store)
        try LingoSpeak.saveCredential("lst_second", to: store)
        XCTAssertEqual(try store.read(), "lst_second")
    }

    func testDeleteRemovesTheCredentialAndReadsNil() throws {
        let store = InMemoryCredentialStore()
        try store.save("lst_roundtrip")
        try store.delete()
        XCTAssertNil(try store.read())
    }

    func testDeletingWhenNothingIsStoredIsNotAnError() throws {
        let store = InMemoryCredentialStore()
        XCTAssertNoThrow(try store.delete())
        XCTAssertNil(try store.read())
        XCTAssertNoThrow(try LingoSpeak.clearCredential(from: store))
        XCTAssertNil(try store.read())
    }

    func testLoadReturnsTheStoredCredentialAndSetsIt() throws {
        // Loading sets the runtime credential; clear it afterwards so the rest of the suite
        // runs with no credential set, as it started.
        defer { LingoSpeak.setCredential(nil) }
        let store = InMemoryCredentialStore()
        try store.save("lst_loaded")

        XCTAssertEqual(try LingoSpeak.loadCredential(from: store), "lst_loaded")
    }

    func testLoadWithNothingStoredReturnsNil() throws {
        let store = InMemoryCredentialStore()
        XCTAssertNil(try LingoSpeak.loadCredential(from: store))
    }

    #if os(iOS)
        /// On iOS the saved credential is WhenUnlockedThisDeviceOnly, on the add
        /// and on the update that replaces it, so it cannot migrate to another
        /// device inside an encrypted backup. macOS neither returns nor honors
        /// `kSecAttrAccessible` for generic passwords (verified: the attribute
        /// is absent from returned attributes and matches every value), so this
        /// proof runs in the iOS simulator suite only.
        func testSavedCredentialIsThisDeviceOnlyOnIOS() throws {
            let store = KeychainCredentialStore(
                service: "ai.lingospeak.sdk.tests.\(UUID().uuidString)", account: "credential")
            defer { try? store.delete() }

            try store.save("lst_first")
            try store.save("lst_second")
            XCTAssertEqual(try store.read(), "lst_second")

            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: store.service,
                kSecAttrAccount: store.account,
                kSecReturnAttributes: true,
                kSecMatchLimit: kSecMatchLimitOne,
            ]
            var result: CFTypeRef?
            XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
            let attributes = try XCTUnwrap(result as? [CFString: Any])
            XCTAssertEqual(
                attributes[kSecAttrAccessible] as? String,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        }
    #endif

    func testClearRemovesTheStoredCredential() throws {
        let store = InMemoryCredentialStore()
        try store.save("lst_clear")
        try LingoSpeak.clearCredential(from: store)
        XCTAssertNil(try store.read())
    }
}
