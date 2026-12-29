import Foundation

/// The demo's command line.
///
/// - `--input-wav <file>`: play a WAV file as the user's voice instead of the microphone. The
///   microphone is never started. The demo is sandboxed, so the file must be one it may read
///   (inside `~/Library/Application Support/LingoSpeak/` or the app's container).
/// - `--avatar <package path>`: the avatar package to open. Default: Maria's local package.
/// - `--hold-seconds <n>`: keep the window and the session open for `n` seconds after the turn
///   ends. Default 0.
/// - `--snapshot <png>`: write the window's content view to a PNG after the turn.
///
/// Each option also takes the `--name=value` form. Other arguments, such as the ones Xcode and
/// AppKit add, are ignored.
struct LaunchOptions: Sendable, Equatable {
    var inputWAV: URL?
    var avatarPackage: URL?
    var holdSeconds: Double = 0
    var snapshot: URL?
    /// Arguments that were given but could not be used.
    var warnings: [String] = []

    /// Whether the demo runs one scripted turn from a WAV file, then quits.
    var isScripted: Bool { inputWAV != nil }

    /// The options of this process.
    static let current = parse(Array(ProcessInfo.processInfo.arguments.dropFirst()))

    static func parse(_ arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            guard argument.hasPrefix("--") else { continue }

            var name = argument
            var value: String?
            if let equals = argument.firstIndex(of: "=") {
                name = String(argument[..<equals])
                value = String(argument[argument.index(after: equals)...])
            }
            guard ["--input-wav", "--avatar", "--hold-seconds", "--snapshot"].contains(name) else {
                continue
            }
            if value == nil, index < arguments.count {
                value = arguments[index]
                index += 1
            }
            guard let value, !value.isEmpty else {
                options.warnings.append("\(name) needs a value")
                continue
            }

            switch name {
            case "--input-wav":
                options.inputWAV = DataLocations.resolve(value)
            case "--avatar":
                options.avatarPackage = DataLocations.resolve(value)
            case "--snapshot":
                options.snapshot = DataLocations.resolve(value)
            case "--hold-seconds":
                if let seconds = Double(value), seconds.isFinite, seconds >= 0 {
                    options.holdSeconds = seconds
                } else {
                    options.warnings.append("--hold-seconds needs a number of seconds, not \(value)")
                }
            default:
                break
            }
        }
        return options
    }
}
