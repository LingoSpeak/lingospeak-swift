import Foundation

#if canImport(Darwin)
    import Darwin
#endif

/// One pulled frame's place in an evaluation snapshot: when the host handed it out, and what
/// the frame carries.
///
/// Build records as frames arrive:
///
/// ```swift
/// var pulled: [FramePullRecord] = []
/// for await frame in await engine.frames() {
///     pulled.append(FramePullRecord(frame: frame))
/// }
/// ```
///
/// ``pullMonotonicNs`` is stamped by the initializer from the host's monotonic clock
/// (`CLOCK_MONOTONIC`, nanoseconds since an unspecified host epoch), so records stay in
/// pull order and inter-frame gaps are meaningful. It is never a wall-clock date.
public struct FramePullRecord: Sendable, Equatable {
    /// The frame's position in the engine's output, from 0.
    public var index: Int
    /// When the host pulled the frame, in nanoseconds on the host's monotonic clock.
    public var pullMonotonicNs: UInt64
    /// Seconds into the reply at which this frame's audio starts. `nil` on idle frames and on
    /// the closing frame of an interrupted reply; omitted from the snapshot, never zeroed.
    /// A reply's first frame has a real `0`, and that zero is emitted.
    public var audioTime: Double?
    /// Whether the mouth moves for speech on this frame.
    public var isSpeech: Bool
    /// Whether this is the last frame of a reply.
    public var endsReply: Bool
    /// The sample rate of the frame's audio in hertz, when known.
    public var audioRate: Double?
    /// The picture's width in pixels, when known.
    public var width: Int?
    /// The picture's height in pixels, when known.
    public var height: Int?
    /// The number of audio samples the frame carries, when known.
    public var audioSamples: Int?
    /// Where the frame's audio starts on the voice agent player's timeline, in samples, when
    /// the player paced the frame.
    public var playoutSample: Double?

    /// A record with the given values.
    ///
    /// Only `index` and `pullMonotonicNs` are required. The other fields default to `nil`,
    /// or to `false` for `isSpeech` and `endsReply`.
    public init(
        index: Int,
        pullMonotonicNs: UInt64,
        audioTime: Double? = nil,
        isSpeech: Bool = false,
        endsReply: Bool = false,
        audioRate: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        audioSamples: Int? = nil,
        playoutSample: Double? = nil
    ) {
        self.index = index
        self.pullMonotonicNs = pullMonotonicNs
        self.audioTime = audioTime
        self.isSpeech = isSpeech
        self.endsReply = endsReply
        self.audioRate = audioRate
        self.width = width
        self.height = height
        self.audioSamples = audioSamples
        self.playoutSample = playoutSample
    }

    /// A record for a frame the engine just handed out, stamped at the moment of the call.
    public init(frame: AvatarFrame, pullMonotonicNs: UInt64 = FramePullRecord.nowMonotonicNs()) {
        self.init(
            index: frame.index,
            pullMonotonicNs: pullMonotonicNs,
            audioTime: frame.audioTime,
            isSpeech: frame.isSpeech,
            endsReply: frame.endsReply,
            audioRate: frame.audioRate,
            width: frame.width,
            height: frame.height,
            audioSamples: Int(frame.audio.frameLength),
            playoutSample: frame.playoutTime?.sample)
    }

    /// Nanoseconds on the host's monotonic clock: never goes backwards, unaffected by
    /// wall-clock changes. Two calls return non-decreasing values.
    public static func nowMonotonicNs() -> UInt64 {
        #if canImport(Darwin)
            var time = timespec()
            clock_gettime(CLOCK_MONOTONIC, &time)
            return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
        #else
            return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        #endif
    }
}

/// A JSON Lines evaluation snapshot: one JSON object per line, in a fixed order.
///
/// Line 1 is `meta` (schema, SDK and runtime versions, and the core binary's checksum when the
/// caller supplies it). Then at most one `stats` line (the engine's ``EngineStats``), one
/// `timeline` line per voice turn (macOS only), and one `frame` line per pulled frame in the
/// order given. Read the lines back by their `type` field.
///
/// Absent values are omitted, never written as zero: an optional that is `nil`, a stage with
/// no recorded timings, an empty plan list or compute map, an empty transcript, and a frame's
/// missing audio time simply do not appear. Measured zeroes do appear: a reply's first frame
/// has `audio_time` 0, and the stats counters are cumulative counts that are truthfully 0
/// before anything happens. Non-finite numbers (which JSON cannot hold) are omitted the same
/// way instead of failing the whole snapshot.
///
/// ```swift
/// let snapshot = EvalSnapshot(stats: await engine.stats, frames: pulled)
/// try snapshot.write(to: url)   // one line per record, each terminated by a newline
/// let text = snapshot.jsonLines()
/// ```
public struct EvalSnapshot: Sendable {
    /// The snapshot schema this version writes.
    public static let schema = "lingospeak.eval-snapshot.v1"

    /// The Swift package version reported in `meta` (`sdk_version`).
    public var sdkVersion: String
    /// The runtime library version reported in `meta` (`runtime_version`); omitted when it is
    /// `nil`, empty, or the `unknown` fallback ``LingoSpeak/runtimeVersion`` uses.
    public var runtimeVersion: String?
    /// The checksum of the core binary the snapshot was taken against (`core_binary_checksum`,
    /// hex SHA-256 as pinned for the binary target in `Package.swift`); omitted when the
    /// caller does not supply it.
    public var coreBinaryChecksum: String?
    /// The engine stats line, when taken.
    public var stats: EngineStats?
    #if os(macOS)
        /// One timeline line per turn, in the order given.
        public var timelines: [TurnTimeline]
    #endif
    /// One frame line per record, in the order given.
    public var frames: [FramePullRecord]

    /// A snapshot with the given parts. Versions default to this package's and the linked
    /// runtime's; the rest default to nothing recorded yet.
    public init(
        sdkVersion: String = LingoSpeak.version,
        runtimeVersion: String? = LingoSpeak.runtimeVersion,
        coreBinaryChecksum: String? = nil,
        stats: EngineStats? = nil,
        frames: [FramePullRecord] = []
    ) {
        self.sdkVersion = sdkVersion
        self.runtimeVersion = runtimeVersion
        self.coreBinaryChecksum = coreBinaryChecksum
        self.stats = stats
        #if os(macOS)
            self.timelines = []
        #endif
        self.frames = frames
    }

    #if os(macOS)
        /// A snapshot with the given parts, including one timeline line per voice turn.
        /// Versions default to this package's and the linked runtime's; the rest default to
        /// nothing recorded yet.
        public init(
            sdkVersion: String = LingoSpeak.version,
            runtimeVersion: String? = LingoSpeak.runtimeVersion,
            coreBinaryChecksum: String? = nil,
            stats: EngineStats? = nil,
            timelines: [TurnTimeline] = [],
            frames: [FramePullRecord] = []
        ) {
            self.sdkVersion = sdkVersion
            self.runtimeVersion = runtimeVersion
            self.coreBinaryChecksum = coreBinaryChecksum
            self.stats = stats
            self.timelines = timelines
            self.frames = frames
        }
    #endif

    /// The snapshot as JSON Lines: `meta`, then `stats`, then timelines, then frames, one
    /// object per line with keys sorted, ending in a newline.
    public func jsonLines() -> String {
        var lines: [String] = [Self.line(metaRecord)]
        if let stats {
            lines.append(Self.line(Self.statsRecord(stats)))
        }
        #if os(macOS)
            for timeline in timelines {
                lines.append(Self.line(Self.timelineRecord(timeline)))
            }
        #endif
        for frame in frames {
            lines.append(Self.line(Self.frameRecord(frame)))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes ``jsonLines()`` to `url`, creating the parent folder when needed.
    public func write(to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        try Data(jsonLines().utf8).write(to: url, options: [.atomic])
    }

    private var metaRecord: [String: Any] {
        var record: [String: Any] = ["type": "meta", "schema": Self.schema]
        if !sdkVersion.isEmpty {
            record["sdk_version"] = sdkVersion
        }
        if let runtimeVersion, !runtimeVersion.isEmpty, runtimeVersion != "unknown" {
            record["runtime_version"] = runtimeVersion
        }
        if let coreBinaryChecksum, !coreBinaryChecksum.isEmpty {
            record["core_binary_checksum"] = coreBinaryChecksum
        }
        return record
    }

    private static func statsRecord(_ stats: EngineStats) -> [String: Any] {
        var record: [String: Any] = [
            "type": "stats",
            "ready": stats.ready,
            "frames_queued": stats.framesQueued,
            "frames_rendered": stats.framesRendered,
            "frames_pulled": stats.framesPulled,
            "idle_frames": stats.idleFrames,
            "frames_skipped": stats.framesSkipped,
            "frames_discarded": stats.framesDiscarded,
            "replies_started": stats.repliesStarted,
        ]
        if let failed = stats.failed, !failed.isEmpty {
            record["failed"] = failed
        }
        putDouble(stats.audioSeconds, "audio_seconds", &record)
        putDouble(stats.firstFrameMs, "first_frame_ms", &record)
        putDouble(stats.loadMs, "load_ms", &record)
        putDouble(stats.warmUpMs, "warm_up_ms", &record)
        // A stage with no recorded timings is absent, not four zeroes.
        for (key, stage) in [
            ("encoder", stats.encoder), ("visual", stats.visual),
            ("compose", stats.compose), ("total", stats.total),
        ] where stage.count > 0 {
            var stageRecord: [String: Any] = ["count": stage.count]
            putDouble(stage.p50, "p50", &stageRecord)
            putDouble(stage.p95, "p95", &stageRecord)
            putDouble(stage.p99, "p99", &stageRecord)
            putDouble(stage.mean, "mean", &stageRecord)
            putDouble(stage.max, "max", &stageRecord)
            record[key] = stageRecord
        }
        if !stats.plans.isEmpty {
            record["plans"] = stats.plans.map { plan in
                [
                    "stage": plan.stage,
                    "placements": plan.placements.map { placement in
                        ["device": placement.device, "operations": placement.operations]
                    },
                ] as [String: Any]
            }
        }
        if !stats.compute.isEmpty {
            record["compute"] = stats.compute
        }
        if let pacing = stats.pacing, !pacing.isEmpty {
            record["pacing"] = pacing
        }
        return record
    }

    #if os(macOS)
        private static func timelineRecord(_ timeline: TurnTimeline) -> [String: Any] {
            var record: [String: Any] = [
                "type": "timeline",
                "turn": timeline.turn,
                "speculated": timeline.speculated,
                "speculation_kept": timeline.speculationKept,
                "interrupted": timeline.interrupted,
            ]
            putDouble(timeline.speechStartMs, "speech_start_ms", &record)
            putDouble(timeline.speechEndMs, "speech_end_ms", &record)
            putDouble(timeline.pauseMs, "pause_ms", &record)
            putDouble(timeline.endpointMs, "endpoint_ms", &record)
            putDouble(timeline.sttStartMs, "stt_start_ms", &record)
            putDouble(timeline.sttDoneMs, "stt_done_ms", &record)
            putDouble(timeline.llmStartMs, "llm_start_ms", &record)
            putDouble(timeline.llmFirstTokenMs, "llm_first_token_ms", &record)
            putDouble(timeline.firstPieceMs, "first_piece_ms", &record)
            putDouble(timeline.ttsFirstAudioMs, "tts_first_audio_ms", &record)
            putDouble(timeline.audioStartMs, "audio_start_ms", &record)
            if !timeline.transcript.isEmpty {
                record["transcript"] = timeline.transcript
            }
            if !timeline.reply.isEmpty {
                record["reply"] = timeline.reply
            }
            return record
        }
    #endif

    private static func frameRecord(_ frame: FramePullRecord) -> [String: Any] {
        var record: [String: Any] = [
            "type": "frame",
            "index": frame.index,
            "pull_monotonic_ns": frame.pullMonotonicNs,
            "is_speech": frame.isSpeech,
            "ends_reply": frame.endsReply,
        ]
        putDouble(frame.audioTime, "audio_time", &record)
        putDouble(frame.audioRate, "audio_rate", &record)
        putDouble(frame.playoutSample, "playout_sample", &record)
        if let width = frame.width {
            record["width"] = width
        }
        if let height = frame.height {
            record["height"] = height
        }
        if let audioSamples = frame.audioSamples {
            record["audio_samples"] = audioSamples
        }
        return record
    }

    /// The value as JSON can hold it, or `nil` when absent or non-finite.
    private static func finite(_ value: Double) -> Double? {
        value.isFinite ? value : nil
    }

    private static func putDouble(_ value: Double?, _ key: String, _ record: inout [String: Any]) {
        if let value, let value = finite(value) {
            record[key] = value
        }
    }

    private static func putDouble(_ value: Double, _ key: String, _ record: inout [String: Any]) {
        if let value = finite(value) {
            record[key] = value
        }
    }

    private static func line(_ record: [String: Any]) -> String {
        // Every value above is a string, number, bool, array or dictionary of those, with
        // doubles already filtered to finite, so serialization cannot fail; the empty object
        // only keeps the line count honest if that ever stops being true.
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: record, options: [.sortedKeys]),
            let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }
}
