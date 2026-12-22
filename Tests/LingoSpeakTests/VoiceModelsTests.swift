#if os(macOS)
import Foundation
import XCTest

@testable import LingoSpeak

/// The voice-model installer's Swift-side checks: they run before any download, so they
/// need no network and no real install, like the runtime's own argument checks.
final class VoiceModelsTests: XCTestCase {
    func testNoFolderMeansTheRuntimeDefault() throws {
        XCTAssertNil(try VoiceModels.validatedRoot(nil))
    }

    func testAFolderPassesThrough() throws {
        let root = "/tmp/lingospeak-swift-test-models"
        XCTAssertEqual(try VoiceModels.validatedRoot(root), root)
    }

    func testAnEmptyFolderIsAnInvalidArgument() {
        XCTAssertThrowsError(try VoiceModels.validatedRoot("")) { error in
            guard case LingoSpeakError.invalidArgument(let message) = error else {
                return XCTFail("expected invalidArgument, got \(error)")
            }
            XCTAssertTrue(message.contains("empty"), "message: \(message)")
        }
    }

    func testTheReportDecodesFromTheRuntimeJSON() throws {
        let json = """
            {"root":"/tmp/lingospeak-swift-test-models",\
            "artifacts":["asr","tts"],"bytes_total":12345}
            """
        let report = try Runtime.decode(VoiceModels.InstallReport.self, from: json)
        XCTAssertEqual(report.root, "/tmp/lingospeak-swift-test-models")
        XCTAssertEqual(report.artifacts, ["asr", "tts"])
        XCTAssertEqual(report.bytesTotal, 12345)
    }
}
#endif
