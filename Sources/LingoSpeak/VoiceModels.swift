#if os(macOS)
import Foundation
import LingoSpeakCore

/// Installation of the default voice models the voice agent needs.
///
/// ```swift
/// let report = try await VoiceModels.install { progress in
///     print(progress.fractionCompleted ?? 0)
/// }
/// // report.root is the models folder used; report.artifacts lists what was installed.
/// ```
public enum VoiceModels {
    /// Installs the default voice models, downloading what is missing and checking every
    /// file's size and SHA-256 against the catalogue. A file that is already right is kept,
    /// so a second call finishes at once. The download runs on a background queue, never on
    /// the calling actor.
    ///
    /// - Parameters:
    ///   - modelsRoot: The models folder to install into, or `nil` for the default folder
    ///     (`$LINGOSPEAK_DATA_DIR/models`, otherwise
    ///     `~/Library/Application Support/LingoSpeak/models`). Pass a models folder, not
    ///     the data folder that holds it.
    ///   - progress: Called as each artifact installs, with the bytes done of that artifact
    ///     (0 total when the size is not known), on the thread that downloads. It must
    ///     return quickly; hop to the main actor before touching the interface.
    /// - Returns: A report of what was installed: the folder used, the artifact ids and
    ///   the total bytes.
    /// - Throws: ``LingoSpeakError/invalidArgument(_:)`` for an empty folder,
    ///   ``LingoSpeakError/internalFailure(_:)`` when the download, the disk or a checksum
    ///   fails.
    public static func install(
        into modelsRoot: URL? = nil,
        progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws -> InstallReport {
        let root = try validatedRoot(modelsRoot?.path(percentEncoded: false))
        let reporter = progress.map(ProgressReporter.init)
        return try await Runtime.runBlocking {
            let json = try Runtime.takeString { output in
                // The closure holds the reporter, so the context stays valid for the whole call.
                var callback: ls_progress_fn?
                var context: UnsafeMutableRawPointer?
                if let reporter {
                    callback = reportProgress
                    context = Unmanaged.passUnretained(reporter).toOpaque()
                }
                return Runtime.withOptionalCString(root) { rootPointer in
                    ls_voice_models_install(rootPointer, callback, context, output)
                }
            }
            return try Runtime.decode(InstallReport.self, from: json)
        }
    }

    /// The folder to hand to the runtime, or `nil` for its default. An empty folder is an
    /// invalid argument, matching the runtime's own check.
    static func validatedRoot(_ root: String?) throws -> String? {
        if root == "" {
            throw LingoSpeakError.invalidArgument("models_root is empty")
        }
        return root
    }

    /// What an install put in place, as the runtime reports it.
    public struct InstallReport: Sendable, Codable, Equatable {
        /// The models folder used.
        public var root: String
        /// The installed artifact ids.
        public var artifacts: [String]
        /// The total bytes of the installed artifacts.
        public var bytesTotal: Int64

        enum CodingKeys: String, CodingKey {
            case root, artifacts
            case bytesTotal = "bytes_total"
        }
    }
}

/// The C callback of an install: forwards to the Swift closure in `context`.
private func reportProgress(context: UnsafeMutableRawPointer?, done: UInt64, total: UInt64) {
    guard let context else { return }
    let reporter = Unmanaged<ProgressReporter>.fromOpaque(context).takeUnretainedValue()
    reporter.report(DownloadProgress(bytesDone: done, bytesTotal: total))
}

/// Holds a progress closure for the length of an install.
private final class ProgressReporter: Sendable {
    let report: @Sendable (DownloadProgress) -> Void

    init(_ report: @escaping @Sendable (DownloadProgress) -> Void) {
        self.report = report
    }
}
#endif
