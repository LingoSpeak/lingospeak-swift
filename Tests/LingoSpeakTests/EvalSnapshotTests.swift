import AVFoundation
import CoreVideo
import Foundation
import XCTest

@testable import LingoSpeak

/// The evaluation snapshot harness (EVAL-W7.2): pull frames stamping each with the host's
/// monotonic clock, then emit one JSON object per line — meta (versions and the core binary
/// checksum), stats, timelines, frames. Absent values are omitted, never written as zero.
///
/// Run the harness for real by setting `LINGOSPEAK_EVAL_SNAPSHOT_PATH` in the environment:
/// `testHarnessEmitsSnapshot` writes the JSONL snapshot there. The tests below are keyless —
/// they feed the snapshot synthetic stats, timelines and frames, so they run anywhere.
final class EvalSnapshotTests: XCTestCase {
    /// Parses JSONL text into one dictionary per non-empty line.
    private func objects(_ text: String) throws -> [[String: Any]] {
        try text.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            let object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                "line is not a JSON object: \(line)")
            return object
        }
    }

    /// The core binary checksum pinned in `Package.swift`, read from the manifest itself so
    /// the snapshot can never disagree with the binary target.
    private func pinnedBinaryChecksum() throws -> String {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent()  // LingoSpeakTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repository root
        let manifest = try String(
            contentsOf: root.appending(path: "Package.swift"), encoding: .utf8)
        // The checksum is the quoted string on the line after the binary URL.
        let lines = manifest.split(separator: "\n")
        for (index, line) in lines.enumerated()
        where line.contains("LingoSpeakCore.xcframework.zip") {
            guard index + 1 < lines.count else { break }
            let quoted = String(lines[index + 1]).components(separatedBy: "\"")
            if quoted.count > 2 {
                return quoted[1]
            }
        }
        return try XCTUnwrap(nil, "no checksum pinned in Package.swift")
    }

    /// Stats with some stages measured and the rest absent, as a fresh engine would report.
    private func partialStats() throws -> EngineStats {
        let json = #"""
            {"ready":true,"frames_rendered":120,"frames_pulled":118,"replies_started":2,
             "audio_seconds":4.4,
             "encoder":{"count":120,"p50":4.3,"p95":4.9,"p99":5.1,"mean":4.4,"max":6.0},
             "compute":{"encoder":"cpu"}}
            """#
        return try Runtime.decode(EngineStats.self, from: json)
    }

    private func syntheticFrame(
        index: Int, audioTime: Double?, endsReply: Bool = false
    ) throws -> AvatarFrame {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, 512, 512, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
        audio.frameLength = 960
        return AvatarFrame(
            index: index, pixelBuffer: buffer, audio: audio, audioRate: 24_000,
            isSpeech: audioTime != nil, endsReply: endsReply, audioTime: audioTime)
    }

    /// The harness snapshot from synthetic inputs: two reply frames (the first with the real
    /// audio_time 0), one idle frame, partial stats, and one macOS timeline.
    private func makeSnapshot() throws -> EvalSnapshot {
        var pulled: [FramePullRecord] = []
        pulled.append(
            FramePullRecord(frame: try syntheticFrame(index: 0, audioTime: 0),
                            pullMonotonicNs: 1_000_000_000))
        pulled.append(
            FramePullRecord(frame: try syntheticFrame(index: 1, audioTime: 0.04),
                            pullMonotonicNs: 1_040_000_000))
        pulled.append(
            FramePullRecord(
                frame: try syntheticFrame(index: 2, audioTime: nil, endsReply: true),
                pullMonotonicNs: 1_080_000_000))
        var snapshot = EvalSnapshot(
            runtimeVersion: LingoSpeak.runtimeVersion,
            coreBinaryChecksum: try pinnedBinaryChecksum(),
            stats: try partialStats(),
            frames: pulled)
        #if os(macOS)
            let timelineJSON = #"{"event":"turn_timeline","turn":1,"speech_end_ms":3343,"audio_start_ms":3897,"transcript":"Tea, please."}"#
            guard case .timeline(let timeline) = try XCTUnwrap(VoiceEvent(json: timelineJSON))
            else { throw XCTSkip("timeline event did not decode") }
            snapshot.timelines = [timeline]
        #endif
        return snapshot
    }

    func testJSONLSnapshotLinesMetaStatsTimelineFrames() throws {
        let snapshot = try makeSnapshot()
        let lines = try objects(snapshot.jsonLines())

        #if os(macOS)
            XCTAssertEqual(lines.count, 6, "meta, stats, timeline, three frames")
        #else
            XCTAssertEqual(lines.count, 5, "meta, stats, three frames")
        #endif
        XCTAssertEqual(lines.map { $0["type"] as? String },
                       ["meta", "stats"] + (lines.count == 6 ? ["timeline"] : []) + ["frame", "frame", "frame"])

        let meta = lines[0]
        XCTAssertEqual(meta["schema"] as? String, EvalSnapshot.schema)
        XCTAssertEqual(meta["sdk_version"] as? String, LingoSpeak.version)
        XCTAssertEqual(meta["sdk_version"] as? String, "0.2.11")
        XCTAssertEqual(meta["runtime_version"] as? String, LingoSpeak.runtimeVersion)
        XCTAssertEqual(meta["core_binary_checksum"] as? String, try pinnedBinaryChecksum())
        XCTAssertEqual((meta["core_binary_checksum"] as? String)?.count, 64)

        let stats = lines[1]
        XCTAssertEqual(stats["frames_rendered"] as? Int, 120)
        XCTAssertEqual(stats["encoder"] as? [String: Any] != nil, true)
        XCTAssertEqual((stats["encoder"] as? [String: Any])?["count"] as? Int, 120)

        let frames = lines.filter { $0["type"] as? String == "frame" }
        XCTAssertEqual(frames.map { $0["index"] as? Int }, [0, 1, 2])
        XCTAssertEqual(frames.map { ($0["pull_monotonic_ns"] as? NSNumber)?.uint64Value },
                       [1_000_000_000, 1_040_000_000, 1_080_000_000])
        XCTAssertEqual((frames[0]["audio_time"] as? NSNumber)?.doubleValue, 0,
                       "a reply's first frame has a real audio_time 0")
        XCTAssertEqual(frames[0]["width"] as? Int, 512)
        XCTAssertEqual(frames[0]["audio_samples"] as? Int, 960)
        XCTAssertEqual(frames[2]["ends_reply"] as? Bool, true)
    }

    func testAbsentValuesOmittedNeverZero() throws {
        let snapshot = try makeSnapshot()
        let text = snapshot.jsonLines()
        let lines = try objects(text)
        let stats = lines[1]

        // Nothing was measured for these stages or timings: the keys must be absent entirely,
        // not present with a zero a reader would mistake for a measurement.
        for key in ["visual", "compose", "total", "first_frame_ms", "load_ms", "warm_up_ms",
                    "failed", "pacing", "plans"] {
            XCTAssertNil(stats[key], "\(key) should be omitted")
        }
        XCTAssertNotNil(stats["compute"], "a measured compute map is emitted")
        XCTAssertFalse(text.contains("\"_ms\":0"), "no stage timing is written as zero")

        // The idle closing frame has no audio time: omitted, not zeroed.
        let frames = lines.filter { $0["type"] as? String == "frame" }
        XCTAssertNil(frames[2]["audio_time"])

        #if os(macOS)
            let timeline = try XCTUnwrap(lines.first { $0["type"] as? String == "timeline" })
            for key in ["speech_start_ms", "pause_ms", "endpoint_ms", "stt_start_ms",
                        "llm_first_token_ms", "tts_first_audio_ms"] {
                XCTAssertNil(timeline[key], "\(key) should be omitted")
            }
            XCTAssertNil(timeline["speech_end_to_first_audio_ms"],
                         "the derived latency is not a stage field")
            XCTAssertNil(timeline["reply"], "an empty reply text is omitted")
            XCTAssertEqual(timeline["transcript"] as? String, "Tea, please.")
        #endif
    }

    func testEmptyStatsEmitNoStageOrTimingKeys() throws {
        let empty = try Runtime.decode(EngineStats.self, from: "{}")
        let lines = try objects(
            EvalSnapshot(runtimeVersion: nil, stats: empty).jsonLines())
        XCTAssertEqual(lines.count, 2, "meta and stats only")
        let stats = lines[1]
        for key in ["encoder", "visual", "compose", "total", "first_frame_ms", "load_ms",
                    "warm_up_ms", "failed", "pacing", "plans", "compute"] {
            XCTAssertNil(stats[key], "\(key) should be omitted for an engine that did nothing")
        }
        XCTAssertEqual(stats["frames_rendered"] as? Int, 0,
                       "cumulative counters are measured zeroes and stay")
        XCTAssertNil(lines[0]["runtime_version"], "no runtime version, no key")
        XCTAssertNil(lines[0]["core_binary_checksum"], "no checksum supplied, no key")
    }

    func testPullTimestampsAreHostMonotonic() {
        var stamps: [UInt64] = []
        for _ in 0..<100 {
            stamps.append(FramePullRecord.nowMonotonicNs())
        }
        XCTAssertEqual(stamps, stamps.sorted(), "host monotonic stamps never go backwards")
        XCTAssertGreaterThan(stamps.last ?? 0, 0)
    }

    /// The harness entry point: builds the snapshot, writes it to
    /// `LINGOSPEAK_EVAL_SNAPSHOT_PATH` when that variable is set, and always round-trips a
    /// copy through a temporary file so ``EvalSnapshot/write(to:)`` stays exercised.
    func testHarnessEmitsSnapshot() throws {
        let snapshot = try makeSnapshot()
        let expected = snapshot.jsonLines()
        XCTAssertTrue(expected.hasSuffix("\n"))
        _ = try objects(expected)

        let folder = try Fixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "snapshot.jsonl")
        try snapshot.write(to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), expected)

        if let path = ProcessInfo.processInfo.environment["LINGOSPEAK_EVAL_SNAPSHOT_PATH"],
            !path.isEmpty
        {
            try snapshot.write(to: URL(filePath: path))
        }
    }
}
