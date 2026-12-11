import AVFoundation
import CoreVideo
import XCTest

@testable import LingoSpeak

/// (b) and (c) An engine's reply frames carry the audio that was fed, 40 ms each, at the rate it
/// was fed. And the real-time pump hands out a reply's frames in order, at most 25 a second.
final class AvatarEngineTests: XCTestCase {
    /// (b) Audio fed at 16 kHz comes back on the frames, 640 samples a frame.
    func testFramesCarryTheirAudioAt16kHz() async throws {
        try await checkReplyFrames(rate: 16_000, samplesPerFrame: 640)
    }

    /// (c) Audio fed at 24 kHz comes back at 24 kHz, 960 samples a frame.
    func testFramesCarryTheirAudioAt24kHz() async throws {
        try await checkReplyFrames(rate: 24_000, samplesPerFrame: 960)
    }

    /// The real-time pump: a reply's frames come in order, none skipped, not faster than real time.
    func testRealtimeFramesComeInOrderAtTheirPace() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let samples = try Fixtures.speechSamples(rate: 16_000)
        let fed = Array(samples.prefix(16_000 * 2))
        let frames = await engine.frames()
        await engine.feed(fed, sampleRate: 16_000)
        await engine.flushTail()
        let collected = await Fixtures.collect(frames, timeout: .seconds(60)) { $0.endsReply }
        let stats = await engine.stats
        await engine.shutdown()

        let reply = collected.filter { !$0.element.isIdle }
        XCTAssertGreaterThan(reply.count, 25, "reply frames: \(reply.count); stats: \(stats)")
        XCTAssertTrue(collected.last?.element.endsReply ?? false, "the reply did not end")
        for (offset, entry) in reply.enumerated() {
            let audioTime = try XCTUnwrap(entry.element.audioTime)
            XCTAssertEqual(audioTime, Double(offset) * 0.04, accuracy: 1e-9)
        }
        XCTAssertEqual(stats.framesSkipped, 0)
        if let first = reply.first, let last = reply.last {
            let span = last.at - first.at
            let expected = Duration.milliseconds(40 * (reply.count - 1))
            XCTAssertGreaterThanOrEqual(
                span, expected * 0.9, "\(reply.count) frames came in \(span), faster than 25 a second")
        }
    }

    /// Idle frames come while no reply plays, at 25 a second, with 40 ms of silence.
    func testIdleFramesComeWithoutAudio() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let frames = await engine.frames()
        let collected = await Fixtures.collect(frames, timeout: .seconds(10), limit: 10)
        await engine.shutdown()
        XCTAssertEqual(collected.count, 10)
        for entry in collected {
            let frame = entry.element
            XCTAssertTrue(frame.isIdle)
            XCTAssertFalse(frame.endsReply)
            XCTAssertEqual(frame.width, 512)
            XCTAssertEqual(frame.height, 512)
            XCTAssertEqual(Int(frame.audio.frameLength), Int(frame.audioRate) / 25)
            XCTAssertTrue(Fixtures.samples(of: frame.audio).allSatisfy { $0 == 0 })
        }
        if let first = collected.first, let last = collected.last {
            XCTAssertGreaterThanOrEqual(last.at - first.at, .milliseconds(9 * 40) * 0.9)
        }
    }

    /// The streams end when the engine shuts down, and the engine does nothing afterwards.
    func testShutdownEndsTheStreams() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let frames = await engine.frames()
        let events = await engine.events()
        await engine.shutdown()
        var frameCount = 0
        for await _ in frames { frameCount += 1 }
        for await _ in events {}
        XCTAssertLessThanOrEqual(frameCount, AvatarEngine.frameBufferLimit)
        await engine.feed([0.1, 0.2], sampleRate: 16_000)
        let stats = await engine.stats
        XCTAssertEqual(stats.framesRendered, 0)
        let late = await engine.frames()
        for await _ in late { XCTFail("a closed engine handed out a frame") }
    }

    private func checkReplyFrames(rate: Double, samplesPerFrame: Int) async throws {
        let engine = try await Fixtures.openMaria(pacing: .unpaced)
        let samples = try Fixtures.speechSamples(rate: rate)
        let frames = await engine.frames()
        let events = await engine.events()
        await engine.feed(samples, sampleRate: Int(rate))
        await engine.flushTail()
        let collected = await Fixtures.collect(frames, timeout: .seconds(60)) { $0.endsReply }
        let stats = await engine.stats
        await engine.shutdown()
        var seen: [EngineEvent] = []
        for await event in events { seen.append(event) }

        let reply = collected.map(\.element).filter { !$0.isIdle }
        XCTAssertFalse(reply.isEmpty, "no reply frames; stats: \(stats)")
        XCTAssertEqual(reply.first?.audioTime, 0)
        XCTAssertTrue(reply.last?.endsReply ?? false, "the reply did not end")
        XCTAssertTrue(seen.contains(.replyStarted), "events: \(seen)")
        XCTAssertTrue(seen.contains(.replyEnded), "events: \(seen)")
        for frame in reply {
            XCTAssertEqual(frame.audioRate, rate)
            XCTAssertEqual(frame.audio.format.sampleRate, rate)
            XCTAssertEqual(frame.audio.format.channelCount, 1)
            XCTAssertEqual(Int(frame.audio.frameLength), samplesPerFrame)
            XCTAssertEqual(frame.width, 512)
            XCTAssertEqual(frame.height, 512)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame.pixelBuffer), kCVPixelFormatType_32BGRA)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer))
        }
        XCTAssertTrue(reply.contains { $0.isSpeech }, "the mouth never moved for speech")
        XCTAssertNotNil(reply.first?.image)

        // The frames carry the audio that was fed, in order: frame k holds samples
        // [k * samplesPerFrame, (k + 1) * samplesPerFrame).
        let carried = reply.flatMap { Fixtures.samples(of: $0.audio) }
        let compared = min(carried.count, samples.count)
        XCTAssertGreaterThan(compared, samplesPerFrame * 10)
        var largest: Float = 0
        for index in 0..<compared {
            largest = max(largest, abs(carried[index] - samples[index]))
        }
        XCTAssertLessThan(largest, 1e-4, "the frames' audio differs from the audio fed")
    }
}
