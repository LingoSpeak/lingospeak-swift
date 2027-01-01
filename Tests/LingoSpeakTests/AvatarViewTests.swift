import AVFoundation
import CoreVideo
import QuartzCore
import XCTest

@testable import LingoSpeak
@testable import LingoSpeakUI

/// `AvatarView`'s `onShow`: one report per picture shown, with the frame shown and the
/// host time sampled as the picture is assigned to the layer.
final class AvatarViewTests: XCTestCase {
    /// Reports received, in order. Touched only on the main actor, where `onShow` is called.
    @MainActor
    private final class Recorder {
        var shown: [(frame: AvatarFrame, hostTime: TimeInterval)] = []

        func record(_ frame: AvatarFrame, _ hostTime: TimeInterval) {
            shown.append((frame, hostTime))
        }
    }

    /// A frame with a small picture and 40 ms of audio, as the playout tests make one.
    private func syntheticFrame(index: Int) throws -> AvatarFrame {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 640))
        audio.frameLength = 640
        return AvatarFrame(
            index: index, pixelBuffer: buffer, audio: audio, audioRate: 16_000,
            isSpeech: false, endsReply: false, audioTime: 0)
    }

    /// The initializers that need no `onShow` keep working and report nothing. With an
    /// `onShow`, each frame shown from the subscription is reported once, host times never
    /// going backwards; a frame shown directly afterwards is reported as itself, a repeated
    /// picture like any other frame.
    @MainActor
    func testOnShowReportsEachShownFrame() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)

        let plain = AvatarView(engine: engine)
        XCTAssertFalse(plain.showsFrameRate)
        XCTAssertEqual(plain.pictureDelay, 0)
        XCTAssertTrue(plain.onShow == nil)
        let rated = AvatarView(engine: engine, showsFrameRate: true)
        XCTAssertTrue(rated.showsFrameRate)
        XCTAssertEqual(rated.pictureDelay, 0)
        XCTAssertTrue(rated.onShow == nil)
        XCTAssertEqual(AvatarView(engine: engine, pictureDelay: 5).pictureDelay, 1)
        XCTAssertEqual(AvatarView(engine: engine, pictureDelay: -1).pictureDelay, 0)

        let recorder = Recorder()
        let reporting = AvatarView(
            engine: engine, showsFrameRate: false,
            onShow: { frame, hostTime in recorder.record(frame, hostTime) })
        XCTAssertTrue(reporting.onShow != nil)

        let layerView = AvatarLayerView(frame: .zero)
        let coordinator = AvatarView.Coordinator()
        coordinator.attach(
            layerView, engine: engine, showsFrameRate: false,
            pictureDelay: reporting.pictureDelay, onShow: reporting.onShow)

        // Idle pictures are shown from the subscription alone, about one every 40 ms.
        let deadline = ContinuousClock.now + .seconds(15)
        while recorder.shown.count < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = recorder.shown
        XCTAssertGreaterThanOrEqual(shown.count, 3, "shown: \(shown)")
        XCTAssertTrue(
            zip(shown, shown.dropFirst()).allSatisfy { $1.hostTime >= $0.hostTime },
            "host times went backwards: \(shown)")
        if let first = shown.first, let last = shown.last {
            XCTAssertGreaterThan(last.hostTime, first.hostTime)
        }

        coordinator.detach()
        recorder.shown.removeAll()

        // Shown directly, each frame is reported exactly once as itself, a repeated picture
        // included, and the picture reaches the layer.
        let own = try syntheticFrame(index: 41)
        let second = try syntheticFrame(index: 42)
        coordinator.show(own)
        coordinator.show(second.withRepeatedPicture(own.pixelBuffer, filmIndex: own.filmIndex))
        let direct = recorder.shown
        XCTAssertEqual(direct.map { $0.frame.index }, [41, 42])
        if direct.count == 2 {
            XCTAssertLessThanOrEqual(direct[0].hostTime, direct[1].hostTime)
            XCTAssertFalse(direct[0].frame.isRepeat)
            XCTAssertTrue(direct[0].frame.audio === own.audio)
            XCTAssertTrue(direct[1].frame.isRepeat)
            XCTAssertTrue(direct[1].frame.audio === second.audio)
            XCTAssertIdentical(direct[1].frame.pixelBuffer, own.pixelBuffer)
        }
        #if os(macOS)
            XCTAssertNotNil(layerView.layer?.contents)
        #else
            XCTAssertNotNil(layerView.layer.contents)
        #endif

        await engine.shutdown()
    }

    /// With a delay, pictures from the subscription are shown only once due, at their real
    /// showing moment, and detaching empties the queue so nothing more is shown.
    @MainActor
    func testPictureDelayShowsPicturesAfterTheDelay() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let recorder = Recorder()
        let reporting = AvatarView(
            engine: engine, showsFrameRate: false, pictureDelay: 0.3,
            onShow: { frame, hostTime in recorder.record(frame, hostTime) })
        XCTAssertEqual(reporting.pictureDelay, 0.3)

        let layerView = AvatarLayerView(frame: .zero)
        let coordinator = AvatarView.Coordinator()
        let attachedAt = CACurrentMediaTime()
        coordinator.attach(
            layerView, engine: engine, showsFrameRate: false,
            pictureDelay: reporting.pictureDelay, onShow: reporting.onShow)

        let deadline = ContinuousClock.now + .seconds(15)
        while recorder.shown.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = recorder.shown
        XCTAssertGreaterThanOrEqual(shown.count, 2, "shown: \(shown)")
        if let first = shown.first {
            XCTAssertGreaterThanOrEqual(
                first.hostTime, attachedAt + 0.3,
                "a picture was shown before its delay had passed")
        }

        coordinator.detach()
        let atDetach = recorder.shown.count
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(recorder.shown.count, atDetach, "a picture was shown after detach")
        await engine.shutdown()
    }

    /// Shrinking the delay mid-stream applies at once: the showing task sleeping until the
    /// old due time is woken, and the pictures already waiting go by instead of staying
    /// on the old schedule. Proven on the reported host times, not on wall-clock deadlines:
    /// without the wake the waiting pictures would keep their 40 ms spacing (eight of
    /// them spanning at least about 280 ms of host time); with it they go by in one turn
    /// after the change, spanning almost nothing however loaded the machine is — load
    /// can delay that turn, but not stretch the spacing inside it. Real time enters only
    /// as a generous deadline against a hang.
    @MainActor
    func testPictureDelayShrinkAppliesAtOnce() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let recorder = Recorder()
        let delayedView = AvatarView(
            engine: engine, showsFrameRate: false, pictureDelay: 1.0,
            onShow: { frame, hostTime in recorder.record(frame, hostTime) })
        let layerView = AvatarLayerView(frame: .zero)
        let coordinator = AvatarView.Coordinator()
        coordinator.attach(
            layerView, engine: engine, showsFrameRate: false,
            pictureDelay: delayedView.pictureDelay, onShow: delayedView.onShow)

        let deadline = ContinuousClock.now + .seconds(15)
        while recorder.shown.count < 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(recorder.shown.count, 1, "shown: \(recorder.shown)")

        // Shrink 1.0 -> 0 through a new view value for the same engine and view: the
        // showing task is woken and the waiting pictures (about a second of idle film)
        // go by at once, instead of keeping their spacing on the old schedule.
        let before = recorder.shown.count
        let shrunkView = AvatarView(
            engine: engine, showsFrameRate: false, pictureDelay: 0,
            onShow: { frame, hostTime in recorder.record(frame, hostTime) })
        coordinator.attach(
            layerView, engine: engine, showsFrameRate: false,
            pictureDelay: shrunkView.pictureDelay, onShow: shrunkView.onShow)
        let shrinkDeadline = ContinuousClock.now + .seconds(10)
        while recorder.shown.count < before + 8, ContinuousClock.now < shrinkDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(
            recorder.shown.count, before + 8,
            "waiting pictures never went by after the shrink (shown \(recorder.shown.count))")
        if recorder.shown.count >= before + 8,
            let first = recorder.shown[before..<before + 8].first,
            let last = recorder.shown[before..<before + 8].last
        {
            XCTAssertLessThan(
                last.hostTime - first.hostTime, 0.1,
                "pictures after the shrink kept their old spacing instead of going by at once")
        }

        coordinator.detach()
        await engine.shutdown()
    }

    // MARK: - The delayed queue alone, on made-up arrival times

    /// A constant delay shows every picture once, in arrival order, with the distances
    /// between pictures exactly as they arrived.
    func testDelayedQueueConstantDelayKeepsArrivalDistances() throws {
        var queue = DelayedPictureQueue()
        queue.enqueue(try syntheticFrame(index: 0), arrival: 0)
        queue.enqueue(try syntheticFrame(index: 1), arrival: 0.25)
        queue.enqueue(try syntheticFrame(index: 2), arrival: 0.5)

        XCTAssertNil(queue.popDue(now: 0.25, pictureDelay: 0.5))
        XCTAssertEqual(queue.popDue(now: 0.5, pictureDelay: 0.5)?.index, 0)
        XCTAssertNil(queue.popDue(now: 0.5, pictureDelay: 0.5))
        XCTAssertEqual(queue.nextDue(pictureDelay: 0.5), 0.75)
        XCTAssertEqual(queue.popDue(now: 0.75, pictureDelay: 0.5)?.index, 1)
        XCTAssertEqual(queue.popDue(now: 1.0, pictureDelay: 0.5)?.index, 2)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.popDue(now: 10, pictureDelay: 0.5))
    }

    /// Jitter in the arrivals is kept in the show times: dues keep the arrival distances,
    /// a long gap and then a short one alike.
    func testDelayedQueueJitterKeepsArrivalDistances() throws {
        var queue = DelayedPictureQueue()
        queue.enqueue(try syntheticFrame(index: 0), arrival: 0)
        queue.enqueue(try syntheticFrame(index: 1), arrival: 0.75)
        queue.enqueue(try syntheticFrame(index: 2), arrival: 0.875)

        XCTAssertEqual(queue.popDue(now: 0.25, pictureDelay: 0.25)?.index, 0)
        XCTAssertNil(queue.popDue(now: 0.5, pictureDelay: 0.25))
        XCTAssertEqual(queue.popDue(now: 1.0, pictureDelay: 0.25)?.index, 1)
        XCTAssertNil(queue.popDue(now: 1.0, pictureDelay: 0.25))
        XCTAssertEqual(queue.popDue(now: 1.125, pictureDelay: 0.25)?.index, 2)
    }

    /// A growing delay holds the next picture longer, by at most the growth.
    func testDelayedQueueGrowingDelayHoldsNextPicture() throws {
        var queue = DelayedPictureQueue()
        queue.enqueue(try syntheticFrame(index: 0), arrival: 0)
        queue.enqueue(try syntheticFrame(index: 1), arrival: 0.25)

        XCTAssertEqual(queue.popDue(now: 0.5, pictureDelay: 0.5)?.index, 0)
        // Growing from 0.5 to 1.0 at 0.5: the next picture, due at 0.75 under the old
        // delay, is now due at 0.25 + 1.0 — held 0.5 longer, exactly the growth.
        XCTAssertNil(queue.popDue(now: 0.75, pictureDelay: 1.0))
        XCTAssertNil(queue.popDue(now: 1.0, pictureDelay: 1.0))
        XCTAssertEqual(queue.nextDue(pictureDelay: 1.0), 1.25)
        XCTAssertEqual(queue.popDue(now: 1.25, pictureDelay: 1.0)?.index, 1)
    }

    /// A shrinking delay lets the pictures already due go by in order, with no jump
    /// larger than the shrinkage.
    func testDelayedQueueShrinkingDelayLetsDuePicturesGoBy() throws {
        var queue = DelayedPictureQueue()
        for index in 0...3 {
            queue.enqueue(try syntheticFrame(index: index), arrival: Double(index) * 0.25)
        }
        XCTAssertEqual(queue.popDue(now: 1.0, pictureDelay: 1.0)?.index, 0)
        XCTAssertNil(queue.popDue(now: 1.0, pictureDelay: 1.0))

        // Shrinking from 1.0 to 0.25 (by 0.75) at 1.0: dues become 0.5, 0.75 and 1.0,
        // all passed, so the three pictures go by in order at 1.0 — a jump of three
        // pictures spanning 0.75, exactly the shrinkage, and no frame is skipped.
        XCTAssertEqual(queue.popDue(now: 1.0, pictureDelay: 0.25)?.index, 1)
        XCTAssertEqual(queue.popDue(now: 1.0, pictureDelay: 0.25)?.index, 2)
        XCTAssertEqual(queue.popDue(now: 1.0, pictureDelay: 0.25)?.index, 3)
        XCTAssertTrue(queue.isEmpty)
    }

    /// After the stream ends, the pictures still waiting are shown at their due times in
    /// order, and then the queue stays empty.
    func testDelayedQueueDrainsAfterStreamEnds() throws {
        var queue = DelayedPictureQueue()
        queue.enqueue(try syntheticFrame(index: 0), arrival: 0)
        queue.enqueue(try syntheticFrame(index: 1), arrival: 0.25)
        // The stream has ended: nothing more is enqueued.

        XCTAssertEqual(queue.popDue(now: 0.5, pictureDelay: 0.5)?.index, 0)
        XCTAssertNil(queue.popDue(now: 0.5, pictureDelay: 0.5))
        XCTAssertEqual(queue.popDue(now: 0.75, pictureDelay: 0.5)?.index, 1)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.nextDue(pictureDelay: 0.5))
    }

    /// Zero delay is due at arrival, and the bounds hold: negative and non-finite count
    /// as 0, anything over 1 second as 1 second.
    func testPictureDelayZeroAndBounds() throws {
        var queue = DelayedPictureQueue()
        queue.enqueue(try syntheticFrame(index: 0), arrival: 3.0)
        XCTAssertEqual(queue.popDue(now: 3.0, pictureDelay: 0)?.index, 0)

        XCTAssertEqual(AvatarView.sanitizedPictureDelay(0), 0)
        XCTAssertEqual(AvatarView.sanitizedPictureDelay(0.25), 0.25)
        XCTAssertEqual(AvatarView.sanitizedPictureDelay(1), 1)
        XCTAssertEqual(AvatarView.sanitizedPictureDelay(2), 1)
        XCTAssertEqual(AvatarView.sanitizedPictureDelay(-0.5), 0)
        XCTAssertEqual(AvatarView.sanitizedPictureDelay(.nan), 0)
        XCTAssertEqual(AvatarView.sanitizedPictureDelay(.infinity), 0)
    }
}
