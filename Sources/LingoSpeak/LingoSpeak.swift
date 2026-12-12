import Foundation
import LingoSpeakCore

/// The package's version, the credential, and the account it belongs to.
///
/// Set a credential before anything that talks to the LingoSpeak service: the avatar library,
/// downloads, and an engine with metering on.
///
/// ```swift
/// LingoSpeak.setCredential("ls_...")
/// let account = try await LingoSpeak.account()
/// print(account.organization.name, account.balanceCredits)
/// ```
public enum LingoSpeak {
    /// The version of this Swift package.
    public static let version = "0.2.0"

    /// The version of the runtime library the package is linked with, as the runtime reports it.
    public static var runtimeVersion: String {
        guard let version = ls_version() else { return "unknown" }
        return String(cString: version)
    }

    /// Sets the credential that metering, the avatar library and downloads use.
    ///
    /// A shipped app should hold a runtime token that its own server mints, never the API key.
    ///
    /// - Parameter credential: An API key (`ls_...`) or a runtime token (`lst_...`). `nil` or an
    ///   empty string clears it, and then the `LINGOSPEAK_API_KEY` environment variable applies.
    ///   A credential the runtime does not accept is logged, and the calls that need one fail
    ///   with ``LingoSpeakError/refused(_:)``.
    public static func setCredential(_ credential: String?) {
        let status: Int32
        if let credential, !credential.isEmpty {
            status = credential.withCString { ls_set_credential($0) }
        } else {
            status = ls_set_credential(nil)
        }
        if status != Status.ok {
            let error = LingoSpeakError(status: status, message: Runtime.lastError())
            Log.account.error("the credential was not set: \(error.message, privacy: .public)")
        }
    }

    /// The account of the credential: its organization, plan, balance and limits.
    ///
    /// This calls the service (`GET /v1/me`) on a background queue.
    ///
    /// - Throws: ``LingoSpeakError/refused(_:)`` without a valid credential,
    ///   ``LingoSpeakError/internalFailure(_:)`` when the network fails.
    public static func account() async throws -> Account {
        try await Runtime.runBlocking {
            let json = try Runtime.takeString { ls_account($0) }
            return try Runtime.decode(Account.self, from: json)
        }
    }
}

/// The account a credential belongs to, as the LingoSpeak service reports it.
public struct Account: Sendable, Codable, Equatable {
    /// The organization that owns the credential.
    public struct Organization: Sendable, Codable, Equatable {
        /// The organization's id.
        public var id: String
        /// The organization's name.
        public var name: String
    }

    /// The credential itself.
    public struct Key: Sendable, Codable, Equatable {
        /// The key's id.
        public var id: String
        /// `api_key` for an API key, `runtime_token` for a runtime token.
        public var kind: String
    }

    /// The organization's plan.
    public struct Plan: Sendable, Codable, Equatable {
        /// The plan's code, such as `free` or `pro`.
        public var code: String
        /// The plan's name.
        public var name: String
    }

    /// The limits of the plan.
    public struct Limits: Sendable, Codable, Equatable {
        /// The most live avatar sessions the organization may run at once.
        public var concurrentSessions: Int

        enum CodingKeys: String, CodingKey {
            case concurrentSessions = "concurrent_sessions"
        }
    }

    /// The organization that owns the credential.
    public var organization: Organization
    /// The credential.
    public var key: Key
    /// The organization's plan.
    public var plan: Plan
    /// The balance in millicredits: 1000 millicredits are one credit.
    public var balanceMillicredits: Int
    /// `active`, or `suspended` when the account may not start sessions.
    public var status: String
    /// The limits of the plan.
    public var limits: Limits

    /// The balance in credits.
    public var balanceCredits: Double { Double(balanceMillicredits) / 1000 }

    enum CodingKeys: String, CodingKey {
        case organization = "org"
        case key
        case plan
        case balanceMillicredits = "balance_mc"
        case status = "account_status"
        case limits
    }
}
