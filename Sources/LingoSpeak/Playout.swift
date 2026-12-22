import AVFoundation
import CoreVideo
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

/// What a pump with no new frame to show hands out while a reply plays: hold
/// the last picture, fade it to idle once the stall outlasts the short-stall
/// wait, then plain idle. `genuineIdle` is the no-reply idle fill.
enum GapAction: Equatable {
    case hold
    case genuineIdle
    case beginFade(alpha: Double)
    case fade(alpha: Double)
    case plainIdle
}

/// The stall watchdog for a playing reply, shared by the paced pumps.
///
/// A reply frame resets it. While no frame arrives the last picture holds;
/// once the gap reaches ``limit`` the pump fades to idle over ``steps``
/// steps one frame apart (`beginFade` first, so the pump raises one stall
/// event per episode), then hands out plain idle frames. A new frame at any
/// point resets the episode.
struct StallFade {
    /// How long a playing reply may deliver no new frame before the fade.
    static let limit: Duration = .seconds(2)
    /// The spacing of fade steps: one frame interval.
    static let stepInterval: Duration = .milliseconds(40)
    /// The fade's steps, at alpha 1/steps...1.
    static let steps = 5

    private var lastFrameAt: ContinuousClock.Instant?
    private var step = 0
    private var lastStepAt: ContinuousClock.Instant?

    /// A reply frame was handed out: the stall episode is over.
    mutating func noteFrame(at now: ContinuousClock.Instant) {
        lastFrameAt = now
        step = 0
        lastStepAt = nil
    }

    /// What to do on a tick with no new frame, at `now`.
    mutating func missing(at now: ContinuousClock.Instant) -> GapAction {
        guard let lastFrameAt else { return .hold }
        if step == 0 {
            guard now - lastFrameAt >= Self.limit else { return .hold }
            step = 1
            lastStepAt = now
            return .beginFade(alpha: Double(step) / Double(Self.steps))
        }
        guard let lastStepAt, now - lastStepAt >= Self.stepInterval else { return .hold }
        self.lastStepAt = now
        if step < Self.steps {
            step += 1
            return .fade(alpha: Double(step) / Double(Self.steps))
        }
        step = Self.steps + 1
        return .plainIdle
    }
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
    /// The player time at which the reply's time 0 plays. Set once when the reply takes its
    /// place on a timeline and never moved afterwards: a frame drawn late keeps its audio
    /// back to back with the previous frame's, and only its picture may be dropped.
    var anchor = 0.0
    /// The rate of the player's timeline for the reply.
    var rate = 0.0
    /// The reply time, in seconds, of the next frame to pull.
    var nextTime = 0.0
    /// The player time at which the scheduled audio ends.
    var scheduledThrough = 0.0
    /// Frames pulled with their audio scheduled, whose pictures wait for their time.
    var pending: [AvatarFrame] = []
    /// Frames pulled while the player could not prepare a timeline, whose pictures
    /// wait behind `pending` so that pictures are handed out in pull order.
    var held: [AvatarFrame] = []
    /// When the last idle frame was handed out.
    var lastIdle: ContinuousClock.Instant?
    /// The stall watchdog for the reply being shown.
    var stall = StallFade()
    /// The picture of the last reply frame handed out: the stall fade blends from it.
    var lastReplyPixelBuffer: CVPixelBuffer?

    /// Whether an idle frame may be handed out now: no reply is playing and no
    /// pulled picture is waiting for its sound or held behind one. While a reply
    /// plays, a frame that is not drawn yet waits (the last picture holds) instead
    /// of an idle picture showing inside the reply.
    var mayIdle: Bool { pending.isEmpty && held.isEmpty && !replyActive }

    /// Takes the held pictures for handing out, once the pending queue has
    /// drained, and ends the reply if one of them ends it. While pictures are
    /// still pending it takes nothing: held pictures never pass them. The pump
    /// drains in this order in both player states, so held pictures never wait
    /// for a player reading to appear.
    mutating func drainHeld() -> [AvatarFrame] {
        guard pending.isEmpty, !held.isEmpty else { return [] }
        let drained = held
        held.removeAll()
        if drained.contains(where: { $0.endsReply }) {
            replyActive = false
        }
        return drained
    }

    /// What to hand out on a tick with no new reply frame. Genuine idle only
    /// with no reply active, nothing pulled waiting, and `genuineIdleDue`;
    /// while a reply plays and the queues have drained, the stall watchdog.
    mutating func gapAction(at now: ContinuousClock.Instant, genuineIdleDue: Bool) -> GapAction {
        if mayIdle {
            return genuineIdleDue ? .genuineIdle : .hold
        }
        guard replyActive, pending.isEmpty, held.isEmpty else { return .hold }
        return stall.missing(at: now)
    }

    /// Forgets the scheduled audio and the pictures waiting for it, after the timeline was reset.
    mutating func reset(for reading: PlayoutReading) {
        generation = reading.generation
        pending.removeAll()
        held.removeAll()
        scheduledThrough = reading.output
        needsAnchor = true
        stall = StallFade()
        lastReplyPixelBuffer = nil
    }
}
