import Foundation

/// What an engine has done, and how long its stages take.
///
/// Read it with ``AvatarEngine/stats``. The keys of its JSON are the runtime's snake_case names,
/// except ``repeatedPictures``, which the runtime does not report and the Swift wrapper counts
/// itself (see that property).
public struct EngineStats: Sendable, Codable, Equatable {
    /// Whether the models are loaded and warmed up.
    public var ready: Bool
    /// Why the engine failed, when it did.
    public var failed: String?
    /// Frames drawn and waiting to be pulled.
    public var framesQueued: Int
    /// Frames the renderer drew.
    public var framesRendered: Int
    /// Reply frames handed out, closing frames included.
    public var framesPulled: Int
    /// Idle frames handed out.
    public var idleFrames: Int
    /// Frames skipped because they were late by a whole frame.
    public var framesSkipped: Int
    /// Frames dropped by an interrupt before they were pulled.
    public var framesDiscarded: Int
    /// Repeated pictures made for `frames()` subscribers since the engine opened.
    ///
    /// Counted where delivery decides the repeat: one for each subscriber and frame whose own
    /// picture was dropped to keep that subscriber's picture bound and replaced with the last
    /// kept picture repeated (see ``AvatarFrame/isRepeat``), at the moment the replacement is
    /// made. With several subscribers behind, the same engine frame counts once per subscriber,
    /// and a frame counts even if its subscriber later stops reading before receiving it. The
    /// runtime reports no such figure, so a stats value decoded from JSON alone carries the
    /// decoded value, or 0 when the key is absent; ``AvatarEngine/stats`` fills in the count
    /// made by the wrapper. Pictures the runtime draws repeated at a ``EngineOptions/pictureStride``
    /// of 2 are not counted, and neither are pictures dropped without being handed to a
    /// subscriber.
    public var repeatedPictures: Int
    /// Replies whose first frame was handed out.
    public var repliesStarted: Int
    /// Seconds of audio fed.
    public var audioSeconds: Double
    /// Milliseconds from a reply having the audio its first frame needs to that frame being drawn.
    public var firstFrameMs: Double?
    /// Milliseconds to load and compile the models.
    public var loadMs: Double?
    /// Milliseconds to warm the models up.
    public var warmUpMs: Double?
    /// The audio encoder's time per frame.
    public var encoder: StageStats
    /// The visual model's time per frame.
    public var visual: StageStats
    /// The time to compose the picture, per frame.
    public var compose: StageStats
    /// The whole frame's time.
    public var total: StageStats
    /// For each model, how many of its operations Core ML planned on each processor. Empty until
    /// the models are loaded.
    public var plans: [ComputePlan]
    /// The compute units the engine was asked to use: `encoder` and `visual`, each `cpu`, `gpu`,
    /// `ane` or `all`.
    public var compute: [String: String]
    /// The pacing the engine was opened with: `realtime` or `unpaced`.
    public var pacing: String?

    enum CodingKeys: String, CodingKey {
        case ready, failed, encoder, visual, compose, total, plans, compute, pacing
        case framesQueued = "frames_queued"
        case framesRendered = "frames_rendered"
        case framesPulled = "frames_pulled"
        case idleFrames = "idle_frames"
        case framesSkipped = "frames_skipped"
        case framesDiscarded = "frames_discarded"
        case repeatedPictures = "repeated_pictures"
        case repliesStarted = "replies_started"
        case audioSeconds = "audio_seconds"
        case firstFrameMs = "first_frame_ms"
        case loadMs = "load_ms"
        case warmUpMs = "warm_up_ms"
    }

    /// Stats of an engine that has done nothing.
    init() {
        ready = false
        failed = nil
        framesQueued = 0
        framesRendered = 0
        framesPulled = 0
        idleFrames = 0
        framesSkipped = 0
        framesDiscarded = 0
        repeatedPictures = 0
        repliesStarted = 0
        audioSeconds = 0
        firstFrameMs = nil
        loadMs = nil
        warmUpMs = nil
        encoder = StageStats()
        visual = StageStats()
        compose = StageStats()
        total = StageStats()
        plans = []
        compute = [:]
        pacing = nil
    }

    /// Reads stats from the runtime's JSON. Keys that are missing keep their empty values, so a
    /// newer or older runtime can still be read.
    public init(from decoder: any Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ready = try container.decodeIfPresent(Bool.self, forKey: .ready) ?? false
        failed = try container.decodeIfPresent(String.self, forKey: .failed)
        framesQueued = try container.decodeIfPresent(Int.self, forKey: .framesQueued) ?? 0
        framesRendered = try container.decodeIfPresent(Int.self, forKey: .framesRendered) ?? 0
        framesPulled = try container.decodeIfPresent(Int.self, forKey: .framesPulled) ?? 0
        idleFrames = try container.decodeIfPresent(Int.self, forKey: .idleFrames) ?? 0
        framesSkipped = try container.decodeIfPresent(Int.self, forKey: .framesSkipped) ?? 0
        framesDiscarded = try container.decodeIfPresent(Int.self, forKey: .framesDiscarded) ?? 0
        repeatedPictures = try container.decodeIfPresent(Int.self, forKey: .repeatedPictures) ?? 0
        repliesStarted = try container.decodeIfPresent(Int.self, forKey: .repliesStarted) ?? 0
        audioSeconds = try container.decodeIfPresent(Double.self, forKey: .audioSeconds) ?? 0
        firstFrameMs = try container.decodeIfPresent(Double.self, forKey: .firstFrameMs)
        loadMs = try container.decodeIfPresent(Double.self, forKey: .loadMs)
        warmUpMs = try container.decodeIfPresent(Double.self, forKey: .warmUpMs)
        encoder = try container.decodeIfPresent(StageStats.self, forKey: .encoder) ?? StageStats()
        visual = try container.decodeIfPresent(StageStats.self, forKey: .visual) ?? StageStats()
        compose = try container.decodeIfPresent(StageStats.self, forKey: .compose) ?? StageStats()
        total = try container.decodeIfPresent(StageStats.self, forKey: .total) ?? StageStats()
        plans = (try? container.decodeIfPresent([ComputePlan].self, forKey: .plans)) ?? []
        compute = (try? container.decodeIfPresent([String: String].self, forKey: .compute)) ?? [:]
        pacing = try? container.decodeIfPresent(String.self, forKey: .pacing)
    }
}

/// Percentiles of one stage's recent timings, in milliseconds.
public struct StageStats: Sendable, Codable, Equatable {
    /// Timings recorded in all, not only the recent ones.
    public var count: Int
    /// The median of the recent timings.
    public var p50: Double
    /// The 95th percentile of the recent timings.
    public var p95: Double
    /// The 99th percentile of the recent timings.
    public var p99: Double
    /// The mean of the recent timings.
    public var mean: Double
    /// The slowest of the recent timings.
    public var max: Double

    /// Empty stats: no timings yet.
    init() {
        count = 0
        p50 = 0
        p95 = 0
        p99 = 0
        mean = 0
        max = 0
    }
}

/// Where Core ML planned the operations of one of the engine's models.
public struct ComputePlan: Sendable, Codable, Equatable {
    /// The operations planned on one processor.
    public struct Placement: Sendable, Codable, Equatable {
        /// The processor, as Core ML names it, such as `MLNeuralEngineComputeDevice`.
        public var device: String
        /// How many of the model's operations were planned on it.
        public var operations: Int
    }

    /// The model's stage in the engine: `encoder` or `visual`.
    public var stage: String
    /// The processors the model's operations were planned on.
    public var placements: [Placement]
}
