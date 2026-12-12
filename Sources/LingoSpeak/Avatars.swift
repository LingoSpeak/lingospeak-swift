import Foundation
import LingoSpeakCore

/// The organization's avatar library, and downloads of its packages.
///
/// ```swift
/// let avatars = try await Avatars.list()
/// let url = try await Avatars.fetch(id: "maria") { progress in
///     print(progress.fractionCompleted ?? 0)
/// }
/// let package = try AvatarPackage(url: url)
/// ```
public enum Avatars {
    /// The avatars of the credential's organization (`GET /v1/avatars`).
    ///
    /// - Throws: ``LingoSpeakError/refused(_:)`` without a valid credential,
    ///   ``LingoSpeakError/internalFailure(_:)`` when the network fails.
    public static func list() async throws -> [AvatarSummary] {
        try await Runtime.runBlocking {
            let json = try Runtime.takeString { ls_avatars_list($0) }
            return try Runtime.decode(AvatarList.self, from: json).avatars
        }
    }

    /// Downloads an avatar's package, or finds it in the cache, and returns where it is.
    ///
    /// The package is checked against its sha256 and kept in the cache, so a second call returns at
    /// once. The download runs on a background queue, never on the calling actor.
    ///
    /// - Parameters:
    ///   - id: The avatar's id, such as `maria`.
    ///   - engine: The engine the package is built for.
    ///   - progress: Called as bytes arrive, on the thread that downloads. It must return quickly;
    ///     hop to the main actor before touching the interface.
    /// - Returns: The local `.lsavatar` file, to open with ``AvatarPackage/init(url:)``.
    /// - Throws: ``LingoSpeakError/notFound(_:)`` for an unknown avatar,
    ///   ``LingoSpeakError/refused(_:)`` without a valid credential, and
    ///   ``LingoSpeakError/internalFailure(_:)`` when the network or the disk fails.
    public static func fetch(
        id: String,
        engine: String = "feathertalk",
        progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        let reporter = progress.map(ProgressReporter.init)
        let platform = Self.platform
        let path = try await Runtime.runBlocking {
            try Runtime.takeString { output in
                // The closure holds the reporter, so the context stays valid for the whole call.
                var callback: ls_progress_fn?
                var context: UnsafeMutableRawPointer?
                if let reporter {
                    callback = reportProgress
                    context = Unmanaged.passUnretained(reporter).toOpaque()
                }
                return ls_avatar_fetch(id, engine, platform, callback, context, output)
            }
        }
        return URL(fileURLWithPath: path)
    }

    /// The platform name the service builds packages for.
    static var platform: String {
        #if os(iOS)
            return "ios"
        #else
            return "macos"
        #endif
    }
}

/// The C callback of a download: forwards to the Swift closure in `context`.
private func reportProgress(context: UnsafeMutableRawPointer?, done: UInt64, total: UInt64) {
    guard let context else { return }
    let reporter = Unmanaged<ProgressReporter>.fromOpaque(context).takeUnretainedValue()
    reporter.report(DownloadProgress(bytesDone: done, bytesTotal: total))
}

/// Holds a progress closure for the length of a download.
private final class ProgressReporter: Sendable {
    let report: @Sendable (DownloadProgress) -> Void

    init(_ report: @escaping @Sendable (DownloadProgress) -> Void) {
        self.report = report
    }
}

/// How far a download has come.
public struct DownloadProgress: Sendable, Equatable {
    /// Bytes downloaded so far.
    public var bytesDone: Int64
    /// The size of the download, or `nil` while it is not known.
    public var bytesTotal: Int64?

    /// The share downloaded, from 0 to 1, or `nil` while the size is not known.
    public var fractionCompleted: Double? {
        guard let bytesTotal, bytesTotal > 0 else { return nil }
        return min(1, Double(bytesDone) / Double(bytesTotal))
    }

    /// A progress value. A total of 0 means the size is not known.
    init(bytesDone: UInt64, bytesTotal: UInt64) {
        self.bytesDone = Int64(clamping: bytesDone)
        self.bytesTotal = bytesTotal == 0 ? nil : Int64(clamping: bytesTotal)
    }
}

/// One avatar of the organization's library.
public struct AvatarSummary: Sendable, Codable, Equatable, Identifiable {
    /// One build of the avatar's package.
    public struct Build: Sendable, Codable, Equatable {
        /// One shared engine resource a build requires, downloaded with the package.
        public struct Resource: Sendable, Codable, Equatable {
            /// The resource id, such as `feathertalk-encoder`.
            public var id: String
            /// The resource's version.
            public var version: String
            /// The lowercase hex sha256 of the resource.
            public var sha256: String
            /// The resource's size in bytes.
            public var sizeBytes: Int64

            enum CodingKeys: String, CodingKey {
                case id, version, sha256
                case sizeBytes = "size_bytes"
            }

            /// Reads a resource. The version may be a string or a number.
            public init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decode(String.self, forKey: .id)
                if let text = try? container.decode(String.self, forKey: .version) {
                    version = text
                } else {
                    version = String(try container.decode(Int64.self, forKey: .version))
                }
                sha256 = try container.decode(String.self, forKey: .sha256)
                sizeBytes = try container.decode(Int64.self, forKey: .sizeBytes)
            }
        }

        /// The engine the package is built for, such as `feathertalk`.
        public var engine: String
        /// The platform, such as `macos`.
        public var platform: String
        /// The package's version.
        public var version: String
        /// The package's size in bytes.
        public var sizeBytes: Int64
        /// The lowercase hex sha256 of the package.
        public var sha256: String
        /// The shared engine resources this package requires, such as the FeatherTalk encoder.
        /// Empty when the library lists none for this build.
        public var resources: [Resource]

        enum CodingKeys: String, CodingKey {
            case engine, platform, version, sha256, resources
            case sizeBytes = "size_bytes"
        }

        /// Reads a build. The version may be a string or a number.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            engine = try container.decode(String.self, forKey: .engine)
            platform = try container.decode(String.self, forKey: .platform)
            if let text = try? container.decode(String.self, forKey: .version) {
                version = text
            } else {
                version = String(try container.decode(Int64.self, forKey: .version))
            }
            sizeBytes = try container.decode(Int64.self, forKey: .sizeBytes)
            sha256 = try container.decode(String.self, forKey: .sha256)
            resources = try container.decodeIfPresent([Resource].self, forKey: .resources) ?? []
        }
    }

    /// The avatar's id, such as `maria`.
    public var id: String
    /// The avatar's name, such as `Maria`.
    public var name: String
    /// A picture of the avatar, when the library has one.
    public var previewURL: URL?
    /// The packages that exist for the avatar, one per engine and platform.
    public var engines: [Build]

    enum CodingKeys: String, CodingKey {
        case id, name, engines
        case previewURL = "preview_url"
    }
}

/// The avatar list as the runtime returns it: an array, or an object that holds one.
private struct AvatarList: Decodable {
    var avatars: [AvatarSummary]

    private enum CodingKeys: String, CodingKey {
        case avatars
    }

    init(from decoder: any Decoder) throws {
        if let array = try? decoder.singleValueContainer().decode([AvatarSummary].self) {
            avatars = array
        } else {
            avatars = try decoder.container(keyedBy: CodingKeys.self)
                .decode([AvatarSummary].self, forKey: .avatars)
        }
    }
}
