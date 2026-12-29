import XCTest

@testable import LingoSpeak

/// `EngineOptions.pictureStride`: how many pictures of the film one shown picture stands
/// for, 1 or 2. The option stores any value as given; a value that is not 1 or 2 is
/// refused when the engine opens.
final class PictureStrideTests: XCTestCase {
    /// The default stride draws every picture of the film: 1.
    func testDefaultPictureStrideIsOne() {
        XCTAssertEqual(EngineOptions().pictureStride, 1)
        XCTAssertEqual(EngineOptions(pictureStride: 1), EngineOptions())
    }

    /// A stride given at init is stored as given, and the options compare by it.
    func testPictureStrideIsStoredAsGiven() {
        XCTAssertEqual(EngineOptions(pictureStride: 2).pictureStride, 2)
        XCTAssertEqual(EngineOptions(pictureStride: 0).pictureStride, 0)
        XCTAssertNotEqual(EngineOptions(pictureStride: 2), EngineOptions())

        var options = EngineOptions()
        options.pictureStride = 2
        XCTAssertEqual(options, EngineOptions(pictureStride: 2))
    }

    /// An engine opens at stride 2, and reports the stride it was opened with.
    func testOpenWithPictureStrideTwo() async throws {
        let package = try Fixtures.mariaPackage()
        let engine = try await open(
            package, options: EngineOptions(pacing: .unpaced, metering: false, pictureStride: 2))
        XCTAssertEqual(engine.options.pictureStride, 2)
        await engine.shutdown()
    }

    /// A stride that is not 1 or 2 is refused when the engine opens, including a negative
    /// one (which is clamped to 0 on the way to the runtime).
    func testOpenWithInvalidPictureStrideIsRefused() async throws {
        let package = try Fixtures.mariaPackage()
        for stride in [0, 3, -1] {
            do {
                let engine = try await AvatarEngine.open(
                    package,
                    options: EngineOptions(
                        pacing: .unpaced, metering: false, pictureStride: stride))
                await engine.shutdown()
                XCTFail("an engine opened at picture stride \(stride)")
            } catch LingoSpeakError.invalidArgument {
                // Refused, as documented.
            } catch LingoSpeakError.notFound(let message) {
                throw XCTSkip("an input of the avatar engine is missing: \(message)")
            }
        }
    }

    /// Opens an engine for `package`, or a skip when an input of the engine is missing.
    private func open(
        _ package: AvatarPackage, options: EngineOptions
    ) async throws -> AvatarEngine {
        do {
            return try await AvatarEngine.open(package, options: options)
        } catch LingoSpeakError.notFound(let message) {
            throw XCTSkip("an input of the avatar engine is missing: \(message)")
        }
    }
}
