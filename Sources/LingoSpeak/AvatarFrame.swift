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
/// A frame from ``AvatarEngine/frames()`` can carry a repeated picture: when its reader fell
/// behind by more than the picture bound, the oldest pictures are dropped first and the frame
/// arrives with the last kept picture again (the same buffer, no copy) and its own audio, so
/// picture memory stays bounded while no audio is lost. Showing the repeat is showing the last
/// picture held, which is what a slow reader's screen does anyway. ``isRepeat`` says which
/// frames carry such a repeated picture.
public struct AvatarFrame: @unchecked Sendable {
    /// The frame's position in the engine's output, from 0. Reply frames count from the start of
    /// their reply.
    public let index: Int
    /// Which picture of the film, counted from 0, this picture was drawn from; it may stay the
    /// same from picture to picture while the avatar is silent, depending on the package.
    public let filmIndex: Int
    /// The picture: BGRA, 8 bits a channel, IOSurface-backed, so it can be shown in a layer or a
    /// Metal texture without another copy. On a frame whose picture was dropped for a reader
    /// that fell behind (see the type documentation) this is the last kept picture repeated,
    /// the same buffer as on the frame that kept it.
    public let pixelBuffer: CVPixelBuffer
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
    /// Whether ``pixelBuffer`` is the last kept picture repeated rather than this frame's own.
    ///
    /// Set only on frames ``AvatarEngine/frames()`` hands a subscriber that fell behind by more
    /// than the picture bound (see the type documentation). It is not set on the pictures the
    /// runtime draws repeated when ``EngineOptions/pictureStride`` is 2: those arrive as frames
    /// carrying the picture the runtime drew for them.
    public let isRepeat: Bool

    /// Whether this frame belongs to no reply: the avatar idling, or the closing frame of an
    /// interrupted reply.
    public var isIdle: Bool { audioTime == nil }

    /// The picture as an image, made from ``pixelBuffer`` on each call. Prefer the pixel buffer
    /// for display; this is for saving or inspecting a frame.
    public var image: CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &image)
        return image
    }

    /// The width of the picture in pixels.
    public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }

    /// The height of the picture in pixels.
    public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }

    init(
        index: Int, pixelBuffer: CVPixelBuffer, audio: AVAudioPCMBuffer, audioRate: Double,
        isSpeech: Bool, endsReply: Bool, audioTime: TimeInterval?, playoutTime: PlayoutTime? = nil,
        isRepeat: Bool = false, filmIndex: Int = 0
    ) {
        self.index = index
        self.filmIndex = filmIndex
        self.pixelBuffer = pixelBuffer
        self.audio = audio
        self.audioRate = audioRate
        self.isSpeech = isSpeech
        self.endsReply = endsReply
        self.audioTime = audioTime
        self.playoutTime = playoutTime
        self.isRepeat = isRepeat
    }

    /// The same frame, with its audio placed at `sample` on a player's timeline.
    func playing(at sample: Double, rate: Double) -> AvatarFrame {
        AvatarFrame(
            index: index, pixelBuffer: pixelBuffer, audio: audio, audioRate: audioRate,
            isSpeech: isSpeech, endsReply: endsReply, audioTime: audioTime,
            playoutTime: PlayoutTime(sample: sample, rate: rate),
            isRepeat: isRepeat, filmIndex: filmIndex)
    }

    /// The same frame with its picture dropped: `picture` (the last kept picture) stands in
    /// for this frame's own, and `filmIndex` is that picture's place in the film, so the frame
    /// names the picture it shows. No new picture is retained for it. The audio and every other
    /// field are this frame's own.
    func withRepeatedPicture(_ picture: CVPixelBuffer, filmIndex: Int) -> AvatarFrame {
        AvatarFrame(
            index: index, pixelBuffer: picture, audio: audio, audioRate: audioRate,
            isSpeech: isSpeech, endsReply: endsReply, audioTime: audioTime,
            playoutTime: playoutTime, isRepeat: true, filmIndex: filmIndex)
    }
}
