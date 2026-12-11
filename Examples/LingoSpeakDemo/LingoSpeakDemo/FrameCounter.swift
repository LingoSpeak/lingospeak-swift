import Accelerate
import LingoSpeak
import os

/// Counts the frames an engine hands out, on the task that reads them, never on the main actor.
///
/// The avatar view draws the frames itself; this only keeps numbers, which the model reads once a
/// second for the performance overlay and once at the end of a turn for the log.
final class FrameCounter: Sendable {
    struct Counts: Sendable, Equatable {
        /// Every frame handed out, idle frames included.
        var total = 0
        /// Frames whose mouth moves for speech.
        var speech = 0
        /// Speech frames whose audio is not empty and not silent (RMS above zero).
        var speechWithAudio = 0
        /// Frames that belong to a reply.
        var reply = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: Counts())

    /// The counts so far.
    var counts: Counts {
        state.withLock { $0 }
    }

    /// Counts one frame.
    func record(_ frame: AvatarFrame) {
        let audible = frame.isSpeech && Self.rms(of: frame) > 0
        state.withLock { counts in
            counts.total += 1
            if !frame.isIdle { counts.reply += 1 }
            if frame.isSpeech { counts.speech += 1 }
            if audible { counts.speechWithAudio += 1 }
        }
    }

    /// The root mean square of a frame's audio, 0 when it has none.
    static func rms(of frame: AvatarFrame) -> Float {
        let length = Int(frame.audio.frameLength)
        guard length > 0, let channel = frame.audio.floatChannelData?[0] else { return 0 }
        var value: Float = 0
        vDSP_rmsqv(channel, 1, &value, vDSP_Length(length))
        return value.isFinite ? value : 0
    }
}

/// The numbers of the performance overlay.
struct PerformanceFigures: Equatable, Sendable {
    /// Frames handed out per second, measured over the last second.
    var framesPerSecond: Double?
    /// The median time to make a frame, in milliseconds.
    var frameTimeP50: Double?
    /// The 95th percentile of the time to make a frame, in milliseconds.
    var frameTimeP95: Double?
    /// Frames skipped because they were late by a whole frame.
    var framesSkipped: Int?
    /// Whether the engine's models are loaded.
    var engineReady = false

    init() {}

    init(stats: EngineStats, framesPerSecond: Double?) {
        self.framesPerSecond = framesPerSecond
        if stats.total.count > 0 {
            frameTimeP50 = stats.total.p50
            frameTimeP95 = stats.total.p95
        }
        framesSkipped = stats.framesSkipped
        engineReady = stats.ready
    }
}

/// One stage of a turn's latency, from its timeline.
struct LatencyStage: Identifiable, Equatable, Sendable {
    let name: String
    let milliseconds: Double?

    var id: String { name }

    /// The stages of a turn, each measured from the event that starts it.
    static func stages(of timeline: TurnTimeline) -> [LatencyStage] {
        func span(_ start: Double?, _ end: Double?) -> Double? {
            guard let start, let end else { return nil }
            return end - start
        }
        return [
            LatencyStage(name: "endpoint", milliseconds: span(timeline.speechEndMs, timeline.endpointMs)),
            LatencyStage(name: "transcribe", milliseconds: span(timeline.sttStartMs, timeline.sttDoneMs)),
            LatencyStage(name: "first token", milliseconds: span(timeline.llmStartMs, timeline.llmFirstTokenMs)),
            LatencyStage(name: "first audio", milliseconds: span(timeline.firstPieceMs, timeline.ttsFirstAudioMs)),
            LatencyStage(name: "end to audio", milliseconds: timeline.speechEndToFirstAudioMs),
        ]
    }
}
