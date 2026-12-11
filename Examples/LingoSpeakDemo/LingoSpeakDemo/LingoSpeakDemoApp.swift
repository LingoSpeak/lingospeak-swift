import AppKit
import LingoSpeak
import SwiftUI

@main
struct LingoSpeakDemoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = DemoModel(options: .current)

    var body: some Scene {
        Window("LingoSpeak Demo", id: "main") {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 880, height: 860)
        .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Every engine and agent still open ends here, and their metering sessions send their
        // last reports.
        AvatarEngine.quiesceAll()
    }
}
