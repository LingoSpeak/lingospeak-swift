import AVFoundation
import Foundation

/// A reading of a player's timeline.
struct PlayoutReading: Sendable, Equatable {
    /// The player time leaving the player now, in samples (fractional).
    var output: Double
    /// The player time being heard now: ``output`` less the latency after the player (the
    /// engine's processing and the device).
    var heard: Double
    /// The rate of the player's timeline, in hertz.
    var rate: Double
    /// Changes whenever the timeline is reset (a flush, a change of rate, a restart), which drops
    /// the audio scheduled on it.
    var generation: Int
}

/// A player whose timeline paces an engine's frames: the engine schedules each frame's audio on
/// it at an exact player time, and shows the frame's picture when the player is heard reaching
/// that time.
protocol PlayoutOutput: AnyObject, Sendable {
    /// Where the player is, or `nil` while it is not playing.
    func reading() -> PlayoutReading?
    /// Makes the player take audio at `rate`, and returns a fresh reading. Changing the rate
    /// resets the timeline.
    func prepare(rate: Double) -> PlayoutReading?
    /// Schedules `audio` (mono, at the prepared rate) to play at player time `sample`.
    func schedule(_ audio: AVAudioPCMBuffer, at sample: Double)
    /// Drops the scheduled audio at once and resets the timeline.
    func flush()
}

/// Where a frame's audio plays on the player that paces the frames.
struct PlayoutTime: Sendable, Equatable {
    /// The player time of the frame's first sample.
    var sample: Double
    /// The rate of the player's timeline.
    var rate: Double
}

/// The engine's state while a player paces its frames.
struct DrivenPlayout {
    /// The generation of the player's timeline this state belongs to.
    var generation = -1
    /// Whether a reply's frames are being scheduled: its first frame was pulled and its last was
    /// not.
    var replyActive = false
    /// Whether the next reply frame starts a new place on the timeline (after a reset).
    var needsAnchor = true
    /// The player time at which the reply's time 0 plays. Moves later when a frame is drawn late,
    /// so that the frame keeps its audio instead of being skipped.
    var anchor = 0.0
    /// The rate of the player's timeline for the reply.
    var rate = 0.0
    /// The reply time, in seconds, of the next frame to pull.
    var nextTime = 0.0
    /// The player time at which the scheduled audio ends.
    var scheduledThrough = 0.0
    /// Frames pulled with their audio scheduled, whose pictures wait for their time.
    var pending: [AvatarFrame] = []
    /// Since when a playing reply has had nothing left to show.
    var stalledSince: ContinuousClock.Instant?
    /// When the last idle frame was handed out.
    var lastIdle: ContinuousClock.Instant?

    /// Forgets the scheduled audio and the pictures waiting for it, after the timeline was reset.
    mutating func reset(for reading: PlayoutReading) {
        generation = reading.generation
        pending.removeAll()
        scheduledThrough = reading.output
        needsAnchor = true
        stalledSince = nil
    }
}
