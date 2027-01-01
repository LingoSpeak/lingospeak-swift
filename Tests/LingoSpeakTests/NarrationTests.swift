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

    // MARK: - One cancel belongs to one speech (fake operations, no voice)

    /// An operation that runs until its flag is set, then refuses like a
    /// cancelled speech. Records whether it was ever entered.
    private final class FakeSpeech: @unchecked Sendable {
        private let lock = NSLock()
        private var enteredValue = false
        private var endedValue = false
        var entered: Bool {
            lock.lock(); defer { lock.unlock() }; return enteredValue
        }
        var ended: Bool {
            lock.lock(); defer { lock.unlock() }; return endedValue
        }
        func run(flag: CancelFlag, polls: Int = 5000) throws {
            lock.lock(); enteredValue = true; lock.unlock()
            defer {
                self.lock.lock(); self.endedValue = true; self.lock.unlock()
            }
            for _ in 0..<polls {
                if flag.isSet { throw CancellationError() }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
    }

    func testCancellingAQueuedSpeakNeverStartsItAndLeavesTheRunningOneAlone() async {
        let gate = Gate()
        let queued = FakeSpeech()
        let flagRunning = CancelFlag()
        let flagQueued = CancelFlag()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Task.detached {
            try gate.run(flagRunning) {
                entered.signal()
                release.wait()
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success,
                       "the first speech must start")
        let second = Task.detached {
            try gate.run(flagQueued) {
                try queued.run(flag: flagQueued)
            }
        }
        // Cancel the queued speech (its handler's whole reach), then let the
        // first finish by itself.
        flagQueued.set()
        gate.cancel(flagQueued)
        release.signal()
        let firstResult = await first.result
        let secondResult = await second.result
        XCTAssertNoThrow(try firstResult.get())
        guard case .failure(let error) = secondResult, error is CancellationError else {
            return XCTFail("the queued speech must refuse with CancellationError, got \(secondResult)")
        }
        XCTAssertFalse(queued.entered, "a cancelled queued speech must never start")
    }

    func testCancellingTheRunningSpeakEndsOnlyIt() async {
        let gate = Gate()
        let speech = FakeSpeech()
        let flag = CancelFlag()
        let task = Task.detached {
            try gate.run(flag) { try speech.run(flag: flag) }
        }
        for _ in 0..<5000 where !speech.entered {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(speech.entered)
        flag.set()
        gate.cancel(flag)
        let result = await task.result
        guard case .failure(let error) = result, error is CancellationError else {
            return XCTFail("the cancelled speech must throw CancellationError, got \(result)")
        }
        XCTAssertTrue(speech.ended)
        // The next speech starts uncancelled: a cancel belongs to one speak.
        let nextFlag = CancelFlag()
        let next = FakeSpeech()
        XCTAssertNoThrow(try gate.run(nextFlag) { try next.run(flag: nextFlag, polls: 5) })
        XCTAssertTrue(next.entered)
    }

    func testCloseDuringASpeechEndsItBeforeReturning() async {
        let gate = Gate()
        let speech = FakeSpeech()
        let flag = CancelFlag()
        let task = Task.detached {
            try gate.run(flag) { try speech.run(flag: flag) }
        }
        for _ in 0..<5000 where !speech.entered {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(speech.entered)
        gate.closeNow()
        XCTAssertTrue(speech.ended, "close must not return while the speech still runs")
        let result = await task.result
        guard case .failure(let error) = result, error is CancellationError else {
            return XCTFail("the ended speech must throw CancellationError, got \(result)")
        }
    }

    func testOpeningAMissingFolderIsNotFound() async {
        do {
            _ = try await Narration.open(
                folder: URL(fileURLWithPath: "/nonexistent-narration-folder"),
                voice: "warm")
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
