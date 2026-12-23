import AVFoundation
import Foundation
import XCTest

@testable import LingoSpeak

/// The inputs the tests use, and helpers to read streams with a deadline. A test whose inputs are
/// not installed on this machine is skipped, never failed.
enum Fixtures {
    /// `~/Library/Application Support/LingoSpeak`, where the runtime keeps packages and models.
    /// On iOS there is no home-directory API, so the folder is rooted in the process's home
    /// directory (`$HOME`) instead: in the simulator that is the device's data folder, the same
    /// root the runtime resolves its inputs under, so the package these tests open and the
    /// encoder the engine loads come from the same place (rooting in the temporary directory
    /// put them in different places, and the engine tests skipped in the simulator even with
    /// every input installed). On a physical device the home is the test host's sandbox, where
    /// nothing is installed, and the tests that need it skip, as they do for any missing input.
    /// Without `$HOME` the folder falls back to the temporary directory.
    #if os(macOS)
        static let dataFolder = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/LingoSpeak", directoryHint: .isDirectory)
    #else
        static let dataFolder = resolveDataFolder(
            homeDirectory: ProcessInfo.processInfo.environment["HOME"],
            temporaryDirectory: FileManager.default.temporaryDirectory)
    #endif

    /// The data folder under a home directory, or under the temporary directory when there
    /// is no home.
    static func resolveDataFolder(homeDirectory: String?, temporaryDirectory: URL) -> URL {
        let root =
            homeDirectory.flatMap {
                $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
            } ?? temporaryDirectory
        return root.appending(
            path: "Library/Application Support/LingoSpeak", directoryHint: .isDirectory)
    }

    /// Maria's avatar package.
    static let maria = dataFolder.appending(path: "packages/maria.lsavatar")

    /// A recorded English sentence: "I would like a cup of green tea with milk, please."
    static let speech = dataFolder.appending(path: "test-speech.wav")

    /// Whether a file or folder exists.
    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    /// Skips the test when `url` does not exist.
    static func require(_ url: URL, _ what: String) throws {
        guard exists(url) else {
            throw XCTSkip("\(what) is not installed at \(url.path(percentEncoded: false))")
        }
    }

    /// Maria's package, or a skip when it is not installed.
    static func mariaPackage() throws -> AvatarPackage {
        try require(maria, "Maria's package")
        return try AvatarPackage(url: maria)
    }

    /// An engine for Maria without metering, or a skip when an input of the engine (the package or
    /// the shared encoder) is missing. `clock` drives the pump's stall
    /// decisions when given (simulated time in tests); the real clock otherwise.
    static func openMaria(
        pacing: Pacing,
        frameMode: FrameMode = .square,
        clock: (@Sendable () -> ContinuousClock.Instant)? = nil
    ) async throws -> AvatarEngine {
        let package = try mariaPackage()
        do {
            return try await AvatarEngine.open(
                package,
                options: EngineOptions(pacing: pacing, metering: false, frameMode: frameMode),
                clock: clock ?? { ContinuousClock.now })
        } catch LingoSpeakError.notFound(let message) {
            throw XCTSkip("an input of the avatar engine is missing: \(message)")
        }
    }

    /// Speech at `rate`: the recorded sentence when it is installed, otherwise a 3 s test tone that
    /// is written as a WAV file into a temporary folder and read back.
    static func speechSamples(rate: Double) throws -> [Float] {
        if exists(speech) {
            return try AudioFileReader.read(speech, sampleRate: rate).samples
        }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tone = try writeTone(seconds: 3, rate: rate, into: folder)
        return try AudioFileReader.read(tone, sampleRate: rate).samples
    }

    /// A new empty folder for a test's files.
    static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "lingospeak-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes a 16-bit mono WAV file of a voiced, syllable-like tone: a 150 Hz buzz with
    /// harmonics, rising and falling four times a second.
    static func writeTone(seconds: Double, rate: Double, into folder: URL) throws -> URL {
        let url = folder.appending(path: "tone-\(Int(rate)).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let count = Int(seconds * rate)
        do {
            let file = try AVAudioFile(
                forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                interleaved: false)
            let buffer = try XCTUnwrap(
                AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            for index in 0..<count {
                let time = Double(index) / rate
                let envelope = 0.5 - 0.5 * cos(2 * Double.pi * 4 * time)
                var value = 0.0
                for harmonic in 1...5 {
                    value += sin(2 * Double.pi * 150 * Double(harmonic) * time) / Double(harmonic)
                }
                channel[index] = Float(0.25 * envelope * value)
            }
            try file.write(from: buffer)
        }
        return url
    }

    /// The samples of an audio buffer's first channel.
    static func samples(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// Reads `stream` until `stop` returns true for an element, `limit` elements were read, or
    /// `timeout` passes, and returns what was read with the time each element arrived.
    static func collect<Element: Sendable>(
        _ stream: AsyncStream<Element>,
        timeout: Duration,
        limit: Int = .max,
        until stop: @escaping @Sendable (Element) -> Bool = { _ in false }
    ) async -> [(element: Element, at: ContinuousClock.Instant)] {
        typealias Collected = [(element: Element, at: ContinuousClock.Instant)]
        return await withTaskGroup(of: Collected?.self) { group in
            group.addTask {
                var collected: Collected = []
                for await element in stream {
                    collected.append((element, ContinuousClock.now))
                    if stop(element) || collected.count >= limit { break }
                }
                return collected
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            var result: Collected = []
            for await outcome in group {
                // The deadline (nil) cancels the reader, which then returns what it read.
                group.cancelAll()
                if let collected = outcome {
                    result = collected
                    break
                }
            }
            return result
        }
    }

    /// A reply frame as a test saw it.
    struct ShownFrame: Sendable {
        /// The rate of the frame's audio.
        var rate: Double
        /// The number of samples of the frame's audio.
        var samples: Int
        /// The frame's place in the reply, in seconds.
        var audioTime: Double
        /// Where the frame's audio starts on the player's timeline, in samples.
        var playoutSample: Double?
        /// Seconds from the frame's sound starting to the frame arriving: the player's heard time
        /// when the frame arrived, less the time its audio starts.
        var offset: Double?
    }

    /// Records the reply frames of `frames` as they arrive, up to the reply's last frame, with how
    /// far the player is from each frame's sound. Ends after 30 s if the reply does not.
    static func recordReply(
        _ frames: AsyncStream<AvatarFrame>, output: AudioIO
    ) -> Task<[ShownFrame], Never> {
        let recorder = Task {
            var seen: [ShownFrame] = []
            for await frame in frames where !frame.isIdle {
                let heard = output.reading()
                var offset: Double?
                if let time = frame.playoutTime, let heard, heard.rate == time.rate {
                    offset = (heard.heard - time.sample) / time.rate
                }
                seen.append(
                    ShownFrame(
                        rate: frame.audioRate, samples: Int(frame.audio.frameLength),
                        audioTime: frame.audioTime ?? -1, playoutSample: frame.playoutTime?.sample,
                        offset: offset))
                if frame.endsReply { break }
            }
            return seen
        }
        Task {
            try? await Task.sleep(for: .seconds(30))
            recorder.cancel()
        }
        return recorder
    }

    /// Checks that each frame came within 40 ms of its sound, and prints the offsets.
    static func checkSync(_ frames: [ShownFrame], label: String, latency: TimeInterval) {
        let offsets = frames.compactMap(\.offset)
        XCTAssertEqual(offsets.count, frames.count, "frames without a place on the player")
        guard !offsets.isEmpty else { return }
        let sorted = offsets.sorted()
        let mean = offsets.reduce(0, +) / Double(offsets.count)
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let worst = offsets.map(abs).max() ?? 0
        print(
            String(
                format:
                    "SYNC %@: %d frames, picture after sound: mean %.2f ms, p95 %.2f ms, min %.2f ms, max %.2f ms (device latency %.2f ms)",
                label, offsets.count, mean * 1000, p95 * 1000, (sorted.first ?? 0) * 1000,
                (sorted.last ?? 0) * 1000, latency * 1000))
        XCTAssertLessThan(worst, 0.040, "a frame was \(worst * 1000) ms away from its sound")
    }
}
