import SwiftUI

/// The window: the avatar picker, or the session with the avatar.
struct ContentView: View {
    @Environment(DemoModel.self) private var model
    @State private var showsSettings = false

    var body: some View {
        Group {
            switch model.screen {
            case .picker:
                AvatarPickerView()
            case .session:
                SessionView()
            }
        }
        .frame(minWidth: 720, minHeight: 720)
        .navigationTitle("LingoSpeak Demo")
        .navigationSubtitle(model.screen == .session ? model.avatarName : "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Voice, stack, persona and runtime token")
                .disabled(model.isScripted)
            }
        }
        .sheet(isPresented: $showsSettings) {
            SettingsView(settings: model.settings)
        }
        .task {
            await model.start()
        }
    }
}
