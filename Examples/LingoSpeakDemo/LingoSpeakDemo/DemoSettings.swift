import Foundation
import LingoSpeak
import Observation

/// The choices of the settings sheet.
///
/// The voice, the stack and the persona are kept in the app's defaults. The runtime token is
/// kept only in the keychain, and this model never holds it: it reads the token when a session
/// or a download needs it and hands it straight to the SDK. A long-lived API key (`ls_...`)
/// is never stored here; it belongs in the development environment only.
@MainActor
@Observable
final class DemoSettings {
    /// The voice stacks of the SDK.
    enum Stack: String, CaseIterable, Identifiable, Sendable {
        /// The default stack: the larger recognizer and language model.
        case standard = "default"
        /// The light stack: smaller and faster models.
        case light

        var id: String { rawValue }

        var title: String {
            switch self {
            case .standard: return "Default"
            case .light: return "Light"
            }
        }
    }

    /// Where the credential of a session comes from.
    enum CredentialSource: Equatable, Sendable {
        /// The `LINGOSPEAK_API_KEY` environment variable, which the runtime reads itself.
        case environment
        /// The key stored in the keychain.
        case keychain
        /// No credential: local packages work, metering and the library do not.
        case none
    }

    static let defaultVoice = "af_heart"

    /// The SDK keychain store for the demo's runtime token. The service and account are the ones
    /// the demo's earlier private keychain store used, so tokens already stored on this Mac
    /// carry over.
    static let credentialStore = KeychainCredentialStore(
        service: "ai.lingospeak.demo", account: "api-key")

    /// The English voices of the speech model.
    static let voices: [String] = [
        "af_heart", "af_alloy", "af_aoede", "af_bella", "af_jessica", "af_kore", "af_nicole",
        "af_nova", "af_river", "af_sarah", "af_sky", "am_adam", "am_echo", "am_eric", "am_fenrir",
        "am_liam", "am_michael", "am_onyx", "am_puck", "am_santa", "bf_alice", "bf_emma",
        "bf_isabella", "bf_lily", "bm_daniel", "bm_fable", "bm_george", "bm_lewis",
    ]

    var voice: String {
        didSet { defaults.set(voice, forKey: Keys.voice) }
    }

    var stack: Stack {
        didSet { defaults.set(stack.rawValue, forKey: Keys.stack) }
    }

    /// The persona the avatar plays. Empty means the SDK's default persona.
    var persona: String {
        didSet { defaults.set(persona, forKey: Keys.persona) }
    }

    /// Whether the keychain holds a key.
    private(set) var hasStoredKey = false

    /// The outcome of the last keychain change, for the settings sheet.
    private(set) var keyMessage: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let usesKeychain: Bool

    /// - Parameter usesKeychain: `false` for scripted runs, which take the credential only from the
    ///   environment and never touch the keychain.
    init(defaults: UserDefaults = .standard, usesKeychain: Bool = true) {
        self.defaults = defaults
        self.usesKeychain = usesKeychain
        let storedVoice = defaults.string(forKey: Keys.voice) ?? Self.defaultVoice
        voice = Self.voices.contains(storedVoice) ? storedVoice : Self.defaultVoice
        stack = defaults.string(forKey: Keys.stack).flatMap(Stack.init(rawValue:)) ?? .standard
        persona = defaults.string(forKey: Keys.persona) ?? ""
        if usesKeychain {
            // The SDK has no attributes-only has-key check, so loading decides it; this also
            // sets the stored credential with the runtime at launch. When the environment
            // wins, `applyCredential` clears it again before anything talks to the service.
            do {
                hasStoredKey = try LingoSpeak.loadCredential(from: Self.credentialStore) != nil
            } catch {
                hasStoredKey = false
            }
        }
    }

    /// The persona to pass to the SDK, or `nil` for its default.
    var personaOrNil: String? {
        let trimmed = persona.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Where a session's credential comes from. The environment wins over the keychain.
    var credentialSource: CredentialSource {
        let environment = ProcessInfo.processInfo.environment["LINGOSPEAK_API_KEY"] ?? ""
        if !environment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .environment
        }
        return hasStoredKey ? .keychain : .none
    }

    /// The token stored in the keychain, read when it is needed. `nil` when there is none, when
    /// the keychain is not used, when what is stored is a long-lived API key from before this
    /// rejection existed, or when it cannot be read (the reason is in ``keyMessage`` where one
    /// is known).
    func storedKey() -> String? {
        guard usesKeychain else { return nil }
        do {
            let stored = try LingoSpeak.loadCredential(from: Self.credentialStore)
            guard let stored, !stored.hasPrefix("ls_") else { return nil }
            return stored
        } catch {
            keyMessage = error.localizedDescription
            return nil
        }
    }

    /// Stores a runtime token in the keychain. Surrounding spaces and line breaks are removed.
    /// A long-lived API key (`ls_...`) is rejected: it never belongs in an app, so only a
    /// short-lived runtime token (`lst_...`) may be persisted here.
    func storeKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            keyMessage = "Enter a runtime token first."
            return
        }
        guard !trimmed.hasPrefix("ls_") else {
            keyMessage = "That is a long-lived API key (ls_...), which never belongs in an app and is not stored. Paste a short-lived runtime token (lst_...) instead, or pass the API key through the LINGOSPEAK_API_KEY environment variable for local development."
            return
        }
        guard usesKeychain else {
            keyMessage = "Scripted runs do not use the keychain."
            return
        }
        do {
            try LingoSpeak.saveCredential(trimmed, to: Self.credentialStore)
            hasStoredKey = true
            keyMessage = "The runtime token is stored in the keychain."
        } catch {
            keyMessage = error.localizedDescription
        }
    }

    /// Removes the key from the keychain.
    func removeKey() {
        guard usesKeychain else { return }
        do {
            try LingoSpeak.clearCredential(from: Self.credentialStore)
            hasStoredKey = false
            keyMessage = "The key was removed from the keychain."
        } catch {
            keyMessage = error.localizedDescription
        }
    }

    private enum Keys {
        static let voice = "voice"
        static let stack = "stack"
        static let persona = "persona"
    }
}
