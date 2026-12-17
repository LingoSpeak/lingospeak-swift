import SwiftUI

// Minimal host for the app-hosted iOS test run (see Tests/iOSHost/project.yml):
// it exists only so the package tests execute inside an entitled app process
// instead of Xcode's xctest agent. It renders nothing and is test-only.
@main
struct LingoSpeakTestHostApp: App {
    var body: some Scene {
        WindowGroup {
            EmptyView()
        }
    }
}
