import Foundation
import XCTest

@testable import LingoSpeak

/// (e) The C status codes map to errors, with the runtime's message.
final class ErrorTests: XCTestCase {
    func testStatusCodesMapToTheirCases() {
        XCTAssertEqual(LingoSpeakError(status: -1, message: "bad"), .invalidArgument("bad"))
        XCTAssertEqual(LingoSpeakError(status: -2, message: "gone"), .notFound("gone"))
        XCTAssertEqual(LingoSpeakError(status: -3, message: "no"), .refused("no"))
        XCTAssertEqual(LingoSpeakError(status: -4, message: "broke"), .internalFailure("broke"))
    }

    func testAnUnknownStatusIsAnInternalFailure() {
        XCTAssertEqual(
            LingoSpeakError(status: -9, message: "odd"), .internalFailure("status -9: odd"))
        XCTAssertEqual(
            LingoSpeakError(status: 7, message: "odd"), .internalFailure("status 7: odd"))
    }

    func testAnEmptyMessageIsReplacedByTheStatusName() {
        XCTAssertEqual(LingoSpeakError(status: -1, message: ""), .invalidArgument("invalid argument"))
        XCTAssertEqual(LingoSpeakError(status: -2, message: ""), .notFound("not found"))
        XCTAssertEqual(LingoSpeakError(status: -3, message: ""), .refused("refused"))
        XCTAssertEqual(LingoSpeakError(status: -4, message: ""), .internalFailure("internal failure"))
    }

    func testAnErrorKnowsItsStatusAndMessage() {
        let errors: [LingoSpeakError] = [
            .invalidArgument("a"), .notFound("b"), .refused("c"), .internalFailure("d"),
        ]
        XCTAssertEqual(errors.map(\.status), [-1, -2, -3, -4])
        XCTAssertEqual(errors.map(\.message), ["a", "b", "c", "d"])
        XCTAssertEqual(errors.map(\.errorDescription), ["a", "b", "c", "d"])
        for error in errors {
            XCTAssertEqual(LingoSpeakError(status: error.status, message: error.message), error)
        }
    }

    /// The runtime's own status and message for a missing package come through the mapping.
    func testAMissingPackageIsNotFound() throws {
        let folder = try Fixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appending(path: "nobody.lsavatar")
        XCTAssertThrowsError(try AvatarPackage(url: missing)) { error in
            guard case LingoSpeakError.notFound(let message) = error else {
                return XCTFail("expected notFound, got \(error)")
            }
            XCTAssertFalse(message.isEmpty)
        }
    }
}
