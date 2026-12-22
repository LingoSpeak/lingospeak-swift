import SwiftUI

/// The settings sheet: the voice, the stack, the persona and the runtime token.
///
/// The key goes straight to the keychain. The field is cleared once it is saved, and the key is
/// never shown again.
struct SettingsView: View {
    @Bindable var settings: DemoSettings
    @Environment(\.dismiss) private var dismiss
    @State private var keyDraft = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Voice", selection: $settings.voice) {
                        ForEach(DemoSettings.voices, id: \.self) { voice in
                            Text(voice).tag(voice)
                        }
                    }
                    Picker("Stack", selection: $settings.stack) {
                        ForEach(DemoSettings.Stack.allCases) { stack in
                            Text(stack.title).tag(stack)
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Voice")
                } footer: {
                    Text("The light stack uses smaller models. Changes apply the next time the avatar listens.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    TextField("Persona", text: $settings.persona, prompt: Text("Default: a friendly English speaking coach"), axis: .vertical)
                        .lineLimit(3...6)
                } header: {
                    Text("Persona")
                } footer: {
                    Text("Who the avatar is and how it answers. Leave it empty for the default.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    SecureField("Runtime token", text: $keyDraft, prompt: Text("lst_..."))
                    HStack {
                        Button("Save to Keychain") {
                            let trimmed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            settings.storeKey(keyDraft)
                            if !trimmed.isEmpty, !trimmed.hasPrefix("ls_") {
                                keyDraft = ""
                            }
                        }
                        .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Remove", role: .destructive) {
                            settings.removeKey()
                        }
                        .disabled(!settings.hasStoredKey)
                        Spacer()
                    }
                } header: {
                    Text("Runtime token")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Paste a short-lived runtime token (lst_...). A long-lived API key (ls_...) never belongs in an app and is rejected; for local development pass it through the LINGOSPEAK_API_KEY environment variable instead.")
                        Text(keyStatus)
                        if let message = settings.keyMessage {
                            Text(message)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 500, height: 600)
    }

    private var keyStatus: String {
        switch settings.credentialSource {
        case .environment:
            return "LINGOSPEAK_API_KEY is set in the environment, and it is used instead of the keychain."
        case .keychain:
            return "A runtime token is stored in the keychain. It meters sessions and opens the avatar library."
        case .none:
            return "No runtime token: local avatars work without metering, and the library is closed."
        }
    }
}
