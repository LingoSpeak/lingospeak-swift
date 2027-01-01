#if os(macOS)
import Foundation
import XCTest

@testable import LingoSpeak

/// ``Narration``: word ranges counted in graphemes, and the failures for a voice
/// folder that is not there. These tests open no voice and play no sound; the
/// folder cases fail before anything loads. Speaking a real voice needs a voice
/// folder and the rebuilt runtime library, so it is covered end to end by the
/// app that uses this type.
final class NarrationTests: XCTestCase {
    func testScalarRangesBecomeGraphemeRanges() {
        // Plain ASCII: scalars and graphemes agree.
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 6..<12, in: "Fetch the file today."),
            6..<12)
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 0..<5, in: "Fetch the file today."),
            0..<5)
    }

    func testCombiningMarksStayInsideTheirGrapheme() {
        // "cafe" + combining acute on the e: 5 scalars, 4 graphemes.
        let text = "cafe\u{301} today"
        XCTAssertEqual(text.count, 10)
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 0..<5, in: text),
            0..<4)
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 6..<11, in: text),
            5..<10)
    }

    func testEmojiStayWhole() {
        // A flag is two scalars in one grapheme.
        let text = "Wave \u{1F1FA}\u{1F1F8} done"
        XCTAssertEqual(text.count, 11)
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 5..<7, in: text),
            5..<6)
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 8..<12, in: text),
            7..<11)
    }

    func testRangesClampToTheText() {
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 3..<99, in: "One two."),
            3..<8)
        XCTAssertEqual(
            Narration.graphemeRange(scalarRange: 0..<0, in: "One two."),
            0..<0)
    }

    func testOpeningAMissingFolderIsNotFound() async {
        do {
            _ = try await Narration.open(
                folder: URL(fileURLWithPath: "/nonexistent-narration-folder"),
                voice: "af_heart")
            XCTFail("a missing folder must not open")
        } catch let error as LingoSpeakError {
            guard case .notFound = error else {
                return XCTFail("expected notFound, got \(error)")
            }
        } catch {
            XCTFail("expected a LingoSpeakError, got \(error)")
        }
    }

    func testAnEmptyVoiceNameIsAnInvalidArgument() async {
        do {
            _ = try await Narration.open(
                folder: URL(fileURLWithPath: "/nonexistent-narration-folder"),
                voice: "")
            XCTFail("an empty voice name must not open")
        } catch let error as LingoSpeakError {
            guard case .invalidArgument = error else {
                return XCTFail("expected invalidArgument, got \(error)")
            }
        } catch {
            XCTFail("expected a LingoSpeakError, got \(error)")
        }
    }
}
#endif
