import Foundation
import LingoSpeakCore

/// An avatar package on disk: a `.lsavatar` file, or a folder with the same layout.
///
/// Opening a package reads its manifest and checks every member against its checksum, so a
/// damaged or incomplete package is refused here rather than when the engine starts.
///
/// ```swift
/// let url = try await Avatars.fetch(id: "maria")
/// let maria = try AvatarPackage(url: url)
/// print(maria.name, maria.width, maria.height, maria.fps)
/// ```
public struct AvatarPackage: Sendable, Equatable {
    /// Where the package is.
    public let url: URL
    /// The avatar's id, such as `maria`.
    public let id: String
    /// The avatar's name, such as `Maria`.
    public let name: String
    /// The engine that draws the avatar, such as `feathertalk`.
    public let engine: String
    /// The width of the frames, in pixels.
    public let width: Int
    /// The height of the frames, in pixels.
    public let height: Int
    /// Frames per second: 25.
    public let fps: Int
    /// The number of frames of the avatar's own video, which its idle motion loops through.
    public let frameCount: Int

    /// Reads and checks the package at `url`.
    ///
    /// The checksums of every member are verified, which reads the whole package: about a tenth of
    /// a second for Maria. Call it off the main actor when that matters.
    ///
    /// - Parameter url: A `.lsavatar` file or folder.
    /// - Throws: ``LingoSpeakError/notFound(_:)`` when nothing is at `url`,
    ///   ``LingoSpeakError/invalidArgument(_:)`` or ``LingoSpeakError/internalFailure(_:)`` when
    ///   the package is damaged, fails a checksum or is a format this runtime does not read.
    public init(url: URL) throws {
        let path = url.path(percentEncoded: false)
        let json = try Runtime.takeString { ls_package_open(path, $0) }
        let info = try Runtime.decode(PackageInfo.self, from: json)
        self.url = url
        self.id = info.id
        self.name = info.name
        self.engine = info.engine
        self.width = info.width
        self.height = info.height
        self.fps = info.fps
        self.frameCount = info.frameCount
    }
}

/// What `ls_package_open` reports about a package.
private struct PackageInfo: Decodable {
    var id: String
    var name: String
    var engine: String
    var width: Int
    var height: Int
    var fps: Int
    var frameCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name, engine, width, height, fps
        case frameCount = "frame_count"
    }
}
