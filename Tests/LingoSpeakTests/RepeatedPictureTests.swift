import AVFoundation
import CoreVideo
import XCTest

@testable import LingoSpeak

/// `AvatarFrame.isRepeat`: a frame's own picture by default, and the repeated last kept
/// picture exactly on the frames delivery marked with one.
final class RepeatedPictureTests: XCTestCase {
    /// A frame with a small picture and 40 ms of audio, as the playout tests make one.
    private func syntheticFrame(index: Int, isRepeat: Bool = false, filmIndex: Int = 0) throws -> AvatarFrame {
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
            isSpeech: false, endsReply: false, audioTime: 0, isRepeat: isRepeat,
            filmIndex: filmIndex)
    }

    /// A frame is not a repeat unless delivery made it one: the marking survives the copies
    /// a frame is given on a player's timeline, and a repeated frame keeps its own index and
    /// audio with the repeated picture standing in.
    func testIsRepeatMarksOnlyRepeatedPictures() throws {
        let own = try syntheticFrame(index: 7, filmIndex: 3)
        XCTAssertFalse(own.isRepeat)
        XCTAssertFalse(own.playing(at: 10, rate: 16_000).isRepeat)
        XCTAssertEqual(own.playing(at: 10, rate: 16_000).filmIndex, 3)
        XCTAssertTrue(try syntheticFrame(index: 8, isRepeat: true).isRepeat)

        var keptBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &keptBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let kept = try XCTUnwrap(keptBuffer)
        let repeated = own.withRepeatedPicture(kept, filmIndex: 41)
        XCTAssertTrue(repeated.isRepeat)
        XCTAssertEqual(repeated.filmIndex, 41, "a repeated picture names the picture standing in")
        XCTAssertIdentical(repeated.pixelBuffer, kept)
        XCTAssertEqual(repeated.index, own.index)
        XCTAssertTrue(repeated.audio === own.audio)
        XCTAssertTrue(repeated.playing(at: 10, rate: 16_000).isRepeat)
    }
}
