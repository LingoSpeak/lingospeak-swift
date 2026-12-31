import AVFoundation
import CoreVideo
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
        XCTAssertTrue(plain.onShow == nil)
        let rated = AvatarView(engine: engine, showsFrameRate: true)
        XCTAssertTrue(rated.showsFrameRate)
        XCTAssertTrue(rated.onShow == nil)

        let recorder = Recorder()
        let reporting = AvatarView(
            engine: engine, showsFrameRate: false,
            onShow: { frame, hostTime in recorder.record(frame, hostTime) })
        XCTAssertTrue(reporting.onShow != nil)

        let layerView = AvatarLayerView(frame: .zero)
        let coordinator = AvatarView.Coordinator()
        coordinator.attach(
            layerView, engine: engine, showsFrameRate: false, onShow: reporting.onShow)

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
        coordinator.show(second.withRepeatedPicture(own.pixelBuffer))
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
}
