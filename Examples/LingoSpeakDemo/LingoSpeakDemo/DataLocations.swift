import Foundation

/// Where the demo finds the LingoSpeak data folder.
///
/// The app is sandboxed, so its home folder is its container, and the runtime's default paths point
/// there. The real `~/Library/Application Support/LingoSpeak` is readable through the read-only
/// exception in the entitlements, so the demo passes every path to the SDK explicitly: the avatar
/// package, the encoder resource and the models folder.
enum DataLocations {
    /// The user's real home folder, also inside the sandbox (where `NSHomeDirectory()` is the
    /// container).
    static let realHome: URL = {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }()

    /// `~/Library/Application Support/LingoSpeak` in the real home folder.
    static var dataFolder: URL {
        realHome.appending(path: "Library/Application Support/LingoSpeak", directoryHint: .isDirectory)
    }

    /// The local avatar packages and the encoder resource.
    static var packagesFolder: URL {
        dataFolder.appending(path: "packages", directoryHint: .isDirectory)
    }

    /// Maria's local package.
    static var mariaPackage: URL {
        packagesFolder.appending(path: "maria.lsavatar", directoryHint: .notDirectory)
    }

    /// The audio encoder that the avatar engine reads.
    static var encoderResource: URL {
        let files = (try? FileManager.default.contentsOfDirectory(at: packagesFolder, includingPropertiesForKeys: nil)) ?? []
        // The first by name of the Core ML resources.
        return files.filter { $0.pathExtension == "lsres" && !$0.lastPathComponent.contains("onnx") }
            .min { $0.lastPathComponent < $1.lastPathComponent }
            ?? packagesFolder.appending(path: "lingospeak-encoder.lsres", directoryHint: .notDirectory)
    }

    /// The voice models: voice activity, speech to text, the language model and speech.
    static var modelsFolder: URL {
        dataFolder.appending(path: "models", directoryHint: .isDirectory)
    }

    /// Whether the app runs in its sandbox.
    static var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    /// A path from the command line as a file URL: `~` is the real home folder, and a relative path
    /// is taken from the current folder.
    static func resolve(_ path: String) -> URL {
        if path == "~" {
            return realHome
        }
        if path.hasPrefix("~/") {
            return realHome.appending(path: String(path.dropFirst(2)))
        }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        let current = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return current.appending(path: path).standardizedFileURL
    }

    /// A path for logs: the real home folder written as `~`.
    static func display(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        let home = realHome.path(percentEncoded: false)
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
    }
}
