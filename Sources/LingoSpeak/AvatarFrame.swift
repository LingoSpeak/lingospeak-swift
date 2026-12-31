import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import VideoToolbox

/// One frame of the avatar: the picture and the 40 ms of audio it shows.
///
/// A frame is a copy. Its pixels and samples were copied out of the engine before the engine was
/// asked for the next frame, so a frame can be kept, passed between tasks and drawn later. Nothing
/// in it changes after it is made, which is what makes it safe to send across actors.
///
/// Reply frames carry the reply's audio, aligned with the picture: show the frame and play its
/// ``audio`` at the same moment. Idle frames (``isIdle``) carry 40 ms of silence.
///
/// A frame from ``AvatarEngine/frames()`` can arrive without a picture: when its reader fell
/// behind by more than the picture bound, the oldest pictures are dropped first and the frame
/// arrives with ``pixelBuffer`` as `nil` and its audio intact (``hasPicture`` is then false), so
/// picture memory stays bounded while no audio is lost. Show the last picture until a frame
/// with a picture arrives, and play every frame's audio either way.
public struct AvatarFrame: @unchecked Sendable {
    /// The frame's position in the engine's output, from 0. Reply frames count from the start of
    /// their reply.
    public let index: Int
    /// The picture: BGRA, 8 bits a channel, IOSurface-backed, so it can be shown in a layer or a
    /// Metal texture without another copy. `nil` when this frame's picture was dropped for a
    /// reader that fell behind (see the type documentation); ``width`` and ``height`` still give
    /// the size the picture would have had.
    public let pixelBuffer: CVPixelBuffer?
    /// The audio this frame shows: mono float32 at ``audioRate``, exactly 40 ms
    /// (`audioRate / 25` samples).
    public let audio: AVAudioPCMBuffer
    /// The sample rate of ``audio`` in hertz: the rate the reply's audio was fed at, such as
    /// 16000, or 24000 for the voice agent's speech.
    public let audioRate: Double
    /// Whether the mouth moves for speech on this frame.
    public let isSpeech: Bool
    /// Whether this is the last frame of a reply.
    public let endsReply: Bool
    /// Seconds into the reply at which this frame's audio starts: 0 on a reply's first frame.
    /// `nil` on idle frames and on the closing frame of an interrupted reply.
    public let audioTime: TimeInterval?
    /// Where this frame's audio plays on the voice agent's player, when the player paces the
    /// frames; `nil` otherwise.
    let playoutTime: PlayoutTime?

    /// The picture's width in pixels, kept even when ``pixelBuffer`` is `nil`.
    let pictureWidth: Int
    /// The picture's height in pixels, kept even when ``pixelBuffer`` is `nil`.
    let pictureHeight: Int

    /// Whether this frame belongs to no reply: the avatar idling, or the closing frame of an
    /// interrupted reply.
    public var isIdle: Bool { audioTime == nil }

    /// Whether this frame carries a picture: false only when the picture was dropped for a
    /// reader that fell behind by more than the picture bound (see ``AvatarEngine/frames()``).
    public var hasPicture: Bool { pixelBuffer != nil }

    /// The picture as an image, made from ``pixelBuffer`` on each call, or `nil` when the frame
    /// has no picture. Prefer the pixel buffer for display; this is for saving or inspecting a
    /// frame.
    public var image: CGImage? {
        guard let pixelBuffer else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &image)
        return image
    }

    /// The width of the picture in pixels.
    public var width: Int { pictureWidth }

    /// The height of the picture in pixels.
    public var height: Int { pictureHeight }

    init(
        index: Int, pixelBuffer: CVPixelBuffer?, audio: AVAudioPCMBuffer, audioRate: Double,
        isSpeech: Bool, endsReply: Bool, audioTime: TimeInterval?, playoutTime: PlayoutTime? = nil,
        pictureWidth: Int? = nil, pictureHeight: Int? = nil
    ) {
        self.index = index
        self.pixelBuffer = pixelBuffer
        self.audio = audio
        self.audioRate = audioRate
        self.isSpeech = isSpeech
        self.endsReply = endsReply
        self.audioTime = audioTime
        self.playoutTime = playoutTime
        self.pictureWidth =
            pictureWidth ?? pixelBuffer.map { CVPixelBufferGetWidth($0) } ?? 0
        self.pictureHeight =
            pictureHeight ?? pixelBuffer.map { CVPixelBufferGetHeight($0) } ?? 0
    }

    /// The same frame, with its audio placed at `sample` on a player's timeline.
    func playing(at sample: Double, rate: Double) -> AvatarFrame {
        AvatarFrame(
            index: index, pixelBuffer: pixelBuffer, audio: audio, audioRate: audioRate,
            isSpeech: isSpeech, endsReply: endsReply, audioTime: audioTime,
            playoutTime: PlayoutTime(sample: sample, rate: rate),
            pictureWidth: pictureWidth, pictureHeight: pictureHeight)
    }

    /// The same frame with its picture dropped: the audio and every other field are kept, and
    /// no picture is retained for it.
    func withoutPicture() -> AvatarFrame {
        AvatarFrame(
            index: index, pixelBuffer: nil, audio: audio, audioRate: audioRate,
            isSpeech: isSpeech, endsReply: endsReply, audioTime: audioTime,
            playoutTime: playoutTime, pictureWidth: pictureWidth, pictureHeight: pictureHeight)
    }
}
