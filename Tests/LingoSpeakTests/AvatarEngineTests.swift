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

    /// With a player as the clock, each frame comes when the player is heard reaching its sound,
    /// and the frames' sound is scheduled back to back. This plays two seconds of speech.
    func testThePlayerClockKeepsPicturesWithTheirSound() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let output = try AudioIO(microphone: false)
        try output.start()
        output.measurePlayback()
        await engine.attachOutput(output)
        let samples = try Fixtures.speechSamples(rate: 24_000)
        let recorder = Fixtures.recordReply(await engine.frames(), output: output)
        await engine.feed(Array(samples.prefix(48_000)), sampleRate: 24_000)
        await engine.flushTail()
        let shown = await recorder.value
        let stats = await engine.stats
        // Let the last buffers play out, so that the player reports them.
        try await Task.sleep(for: .milliseconds(300))
        let modelErrors = output.playbackModelErrors()
        await engine.detachOutput(output)
        output.stop()
        await engine.shutdown()

        // Beyond the two seconds of fed speech (50 pictures) the reply carries
        // three closing pictures and a ten-picture tail.
        XCTAssertEqual(shown.count, 63, "reply frames: \(shown.count); stats: \(stats)")
        XCTAssertEqual(stats.framesSkipped, 0)
        for (index, frame) in shown.enumerated() {
            XCTAssertEqual(frame.rate, 24_000)
            XCTAssertEqual(frame.samples, 960)
            XCTAssertEqual(frame.audioTime, Double(index) * 0.04, accuracy: 1e-9)
        }
        // Back to back on the player's timeline: no gap and no overlap between the frames' sound.
        let starts = shown.compactMap(\.playoutSample)
        for (previous, next) in zip(starts, starts.dropFirst()) {
            XCTAssertEqual(next - previous, 960, accuracy: 0.5)
        }
        Fixtures.checkSync(shown, label: "engine, 24 kHz speech", latency: output.presentationLatency)
        // The clock against the player's own report of each buffer played back: the clock may
        // run ahead of the sound by no more than a few milliseconds.
        XCTAssertGreaterThan(modelErrors.count, 40)
        let sorted = modelErrors.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        print(
            String(
                format: "SYNC clock check: %d buffers, heard clock less played-back end: median %.2f ms, min %.2f ms, max %.2f ms",
                sorted.count, median * 1000, (sorted.first ?? 0) * 1000, (sorted.last ?? 0) * 1000))
        XCTAssertLessThan(abs(median), 0.015, "the clock is \(median * 1000) ms off the sound")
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
            XCTAssertEqual(frame.width, engine.package.width)
            XCTAssertEqual(frame.height, engine.package.height)
            XCTAssertEqual(Int(frame.audio.frameLength), Int(frame.audioRate) / 25)
            XCTAssertTrue(Fixtures.samples(of: frame.audio).allSatisfy { $0 == 0 })
        }
        if let first = collected.first, let last = collected.last {
            XCTAssertGreaterThanOrEqual(last.at - first.at, .milliseconds(9 * 40) * 0.9)
        }
    }

    /// With upright explicitly requested, idle frames carry the whole source frame size.
    func testUprightFramesCarrySourceSize() async throws {
        let engine = try await Fixtures.openMaria(pacing: .unpaced, frameMode: .upright)
        let frames = await engine.frames()
        let collected = await Fixtures.collect(frames, timeout: .seconds(10), limit: 3)
        await engine.shutdown()
        XCTAssertEqual(collected.count, 3)
        for entry in collected {
            XCTAssertEqual(entry.element.width, 720)
            XCTAssertEqual(entry.element.height, 1280)
        }
    }

    /// The streams end when the engine shuts down, and the engine does nothing afterwards.
    func testShutdownEndsTheStreams() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let frames = await engine.frames()
        let events = await engine.events()
        await engine.shutdown()
        let peakPictures = await engine.frameBufferStats().map(\.peakBufferedPictures)
        XCTAssertTrue(
            peakPictures.allSatisfy { $0 <= AvatarEngine.frameBufferLimit },
            "peak buffered pictures: \(peakPictures)")
        for await _ in frames {}
        for await _ in events {}
        await engine.feed([0.1, 0.2], sampleRate: 16_000)
        let stats = await engine.stats
        XCTAssertEqual(stats.framesRendered, 0)
        let late = await engine.frames()
        for await _ in late { XCTFail("a closed engine handed out a frame") }
    }

    /// A realtime reader that stands still while more than 25 reply frames are handed out
    /// receives every one of them, in order, with all of their audio: sound is never dropped
    /// for a slow reader. Beyond the picture bound the oldest frames arrive carrying the
    /// last kept picture repeated (the identical buffer) with their own audio, while the
    /// newest 25 keep pictures of their own.
    func testRealtimeReaderThatStandsStillLosesNoReplyFrame() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let frames = await engine.frames()
        let (started, signalStarted) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let (gate, releaseGate) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reader = Task { () -> [AvatarFrame] in
            var received: [AvatarFrame] = []
            var iterator = frames.makeAsyncIterator()
            if let first = await iterator.next() {
                received.append(first)
                signalStarted.yield(())
                for await _ in gate { break }
            }
            while let frame = await iterator.next() {
                received.append(frame)
                if frame.endsReply { break }
            }
            return received
        }
        Task {
            try? await Task.sleep(for: .seconds(60))
            reader.cancel()
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        let samples = try Fixtures.speechSamples(rate: 16_000)
        await engine.feed(Array(samples.prefix(16_000 * 2)), sampleRate: 16_000)
        await engine.flushTail()
        // Wait until well over 25 reply frames have been handed out to the standing-still
        // reader, by the engine's own count, rather than by a fixed sleep.
        let deadline = ContinuousClock.now + .seconds(60)
        while await engine.stats.framesPulled < 40, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let paused = await engine.frameBufferStats()
        let pausedPeakPictures = paused.map(\.peakBufferedPictures).max() ?? 0
        let pausedDroppedPictures = paused.map(\.droppedPictures).reduce(0, +)
        releaseGate.yield(())
        let received = await reader.value
        let stats = await engine.stats
        await engine.shutdown()

        // The wrapper's count, made where each repeat was decided, is the number of repeated
        // pictures this only subscriber was handed: every dropped picture was delivered with
        // its frame before the reply ended.
        XCTAssertEqual(stats.repeatedPictures, received.filter(\.isRepeat).count)

        let reply = received.filter { !$0.isIdle }
        XCTAssertGreaterThan(reply.count, 25, "reply frames: \(reply.count); stats: \(stats)")
        XCTAssertTrue(reply.last?.endsReply ?? false, "the reply did not end")
        for (offset, frame) in reply.enumerated() {
            let audioTime = try XCTUnwrap(frame.audioTime)
            XCTAssertEqual(
                audioTime, Double(offset) * 0.04, accuracy: 1e-9,
                "reply frame \(offset) is out of order or a frame was dropped before it")
        }
        // The pause itself: distinct pictures held at the bound, the oldest already dropped
        // and repeating the last kept picture (the first frame's, taken before the pause).
        let repeated = reply.filter { $0.isRepeat }
        print(
            String(
                format:
                    "STANDSTILL pause: peakBufferedPictures=%d droppedPictures=%d bound=%d replyFrames=%d picturesKept=%d picturesRepeated=%d",
                pausedPeakPictures, pausedDroppedPictures, AvatarEngine.frameBufferLimit,
                reply.count, reply.count - repeated.count, repeated.count))
        XCTAssertLessThanOrEqual(pausedPeakPictures, AvatarEngine.frameBufferLimit)
        XCTAssertGreaterThan(pausedDroppedPictures, 0)
        XCTAssertGreaterThanOrEqual(
            reply.count - repeated.count, AvatarEngine.frameBufferLimit,
            "the newest pictures must be kept")
        XCTAssertFalse(repeated.isEmpty, "the oldest pictures must be dropped")
        for frame in repeated {
            XCTAssertIdentical(
                frame.pixelBuffer, received.first?.pixelBuffer,
                "a dropped picture must repeat the last kept picture, not retain its own")
        }
        XCTAssertEqual(stats.framesSkipped, 0)
    }

    /// Two subscribers of one engine are handed the same audio buffer object for the same
    /// frame, also where the slow subscriber's copy went out with the last kept picture
    /// repeated and the prompt one's kept its own: delivery copies the frame value to
    /// every subscriber, and a repeated picture replaces only the picture, never the audio.
    func testSubscribersShareTheAudioBufferOfEachFrameIncludingRepeats() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let slowFrames = await engine.frames()
        let promptFrames = await engine.frames()
        let (started, signalStarted) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let (gate, releaseGate) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let slowReader = Task { () -> [AvatarFrame] in
            var received: [AvatarFrame] = []
            var iterator = slowFrames.makeAsyncIterator()
            if let first = await iterator.next() {
                received.append(first)
                signalStarted.yield(())
                for await _ in gate { break }
            }
            while let frame = await iterator.next() {
                received.append(frame)
                if frame.endsReply { break }
            }
            return received
        }
        let promptReader = Task { () -> [AvatarFrame] in
            var received: [AvatarFrame] = []
            for await frame in promptFrames {
                received.append(frame)
                if frame.endsReply { break }
            }
            return received
        }
        Task {
            try? await Task.sleep(for: .seconds(60))
            slowReader.cancel()
            promptReader.cancel()
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        let samples = try Fixtures.speechSamples(rate: 16_000)
        await engine.feed(Array(samples.prefix(16_000 * 2)), sampleRate: 16_000)
        await engine.flushTail()
        let deadline = ContinuousClock.now + .seconds(60)
        while await engine.stats.framesPulled < 40, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        releaseGate.yield(())
        let slow = await slowReader.value
        let prompt = await promptReader.value
        await engine.shutdown()

        let slowReply = slow.filter { !$0.isIdle }
        let promptReply = prompt.filter { !$0.isIdle }
        XCTAssertFalse(
            slowReply.filter(\.isRepeat).isEmpty,
            "the slow subscriber must have repeated pictures for this test to cover them")
        XCTAssertEqual(slowReply.count, promptReply.count)
        var promptByAudioTime: [Double: AvatarFrame] = [:]
        for frame in promptReply {
            if let audioTime = frame.audioTime {
                promptByAudioTime[audioTime] = frame
            }
        }
        for frame in slowReply {
            let audioTime = try XCTUnwrap(frame.audioTime)
            let other = try XCTUnwrap(promptByAudioTime[audioTime])
            XCTAssertTrue(
                frame.audio === other.audio,
                "subscribers were handed different audio buffers for the frame at \(audioTime)s")
        }
    }

    /// Ten seconds of arrivals while the reader stands still (real time: at least 250 reply
    /// frames are handed out before it reads again, so this test takes about ten seconds).
    /// After the pause it receives all of the reply's audio in order, while the pictures
    /// retained during the pause never exceed the bound: the peak counts come from the
    /// subscriber backlog itself (`frameBufferStats()`), not from the delivered frames, and
    /// a frame whose picture was dropped repeats the last kept picture (the identical
    /// buffer, retaining nothing new) with its own audio.
    func testReaderStandingStillTenSecondsLosesNoAudioAndBoundsPictures() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let frames = await engine.frames()
        let (started, signalStarted) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let (gate, releaseGate) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reader = Task { () -> [AvatarFrame] in
            var received: [AvatarFrame] = []
            var iterator = frames.makeAsyncIterator()
            if let first = await iterator.next() {
                received.append(first)
                signalStarted.yield(())
                for await _ in gate { break }
            }
            while let frame = await iterator.next() {
                received.append(frame)
                if frame.endsReply { break }
            }
            return received
        }
        Task {
            try? await Task.sleep(for: .seconds(60))
            reader.cancel()
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        let samples = try Fixtures.speechSamples(rate: 16_000)
        let fed = Array((0..<5).flatMap { _ in samples }.prefix(16_000 * 10))
        XCTAssertEqual(fed.count, 16_000 * 10)
        await engine.feed(fed, sampleRate: 16_000)
        await engine.flushTail()
        // The reader does not read until well over 250 reply frames (10 s at 25 fps) have
        // been handed out to it, by the engine's own count, rather than by a fixed sleep.
        let deadline = ContinuousClock.now + .seconds(60)
        while await engine.stats.framesPulled < 250, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let pulledAtRelease = await engine.stats.framesPulled
        XCTAssertGreaterThanOrEqual(pulledAtRelease, 250)
        let paused = await engine.frameBufferStats()
        let peakPictures = paused.map(\.peakBufferedPictures).max() ?? 0
        let peakPictureBytes = paused.map(\.peakBufferedPictureBytes).max() ?? 0
        let bufferedFrames = paused.map(\.bufferedFrames).reduce(0, +)
        let bufferedPictures = paused.map(\.bufferedPictures).reduce(0, +)
        let droppedPictures = paused.map(\.droppedPictures).reduce(0, +)
        releaseGate.yield(())
        let received = await reader.value
        let stats = await engine.stats
        await engine.shutdown()

        let reply = received.filter { !$0.isIdle }
        let repeated = reply.filter { $0.isRepeat }
        let keptPictures = reply.filter { !$0.isRepeat }
        let bytesPerPicture = keptPictures.first.map {
            CVPixelBufferGetBytesPerRow($0.pixelBuffer) * CVPixelBufferGetHeight($0.pixelBuffer)
        } ?? 0
        print(
            String(
                format:
                    "PAUSE10S arrivedPaused: bufferedFrames=%d bufferedPictures=%d peakPictures=%d peakPictureBytes=%d bytesPerPicture=%d boundPictures=%d boundBytes=%d droppedPictures=%d; delivered: replyFrames=%d picturesKept=%d picturesRepeated=%d",
                bufferedFrames, bufferedPictures, peakPictures, peakPictureBytes,
                bytesPerPicture, AvatarEngine.frameBufferLimit,
                AvatarEngine.frameBufferLimit * bytesPerPicture, droppedPictures,
                reply.count, keptPictures.count, repeated.count))
        XCTAssertGreaterThanOrEqual(reply.count, 250, "reply frames: \(reply.count); stats: \(stats)")
        XCTAssertTrue(reply.last?.endsReply ?? false, "the reply did not end")
        // Every frame's audio, in order: contiguous from 0, none dropped in the pause.
        for (offset, frame) in reply.enumerated() {
            let audioTime = try XCTUnwrap(frame.audioTime)
            XCTAssertEqual(
                audioTime, Double(offset) * 0.04, accuracy: 1e-9,
                "reply frame \(offset) is out of order or a frame was dropped before it")
        }
        let carried = reply.flatMap { Fixtures.samples(of: $0.audio) }
        let compared = min(carried.count, fed.count)
        XCTAssertEqual(compared, fed.count, "the reply's audio ends before the fed audio does")
        var largest: Float = 0
        for index in 0..<compared {
            largest = max(largest, abs(carried[index] - fed[index]))
        }
        XCTAssertLessThan(largest, 1e-4, "the frames' audio differs from the audio fed")
        // The bound, as measured in the backlog during the pause.
        XCTAssertLessThanOrEqual(peakPictures, AvatarEngine.frameBufferLimit)
        XCTAssertLessThanOrEqual(bufferedPictures, AvatarEngine.frameBufferLimit)
        if bytesPerPicture > 0 {
            XCTAssertLessThanOrEqual(
                peakPictureBytes, AvatarEngine.frameBufferLimit * bytesPerPicture)
        }
        XCTAssertGreaterThan(droppedPictures, 0)
        XCTAssertGreaterThanOrEqual(keptPictures.count, AvatarEngine.frameBufferLimit)
        XCTAssertFalse(repeated.isEmpty, "the oldest pictures must be dropped")
        for frame in repeated {
            XCTAssertIdentical(
                frame.pixelBuffer, received.first?.pixelBuffer,
                "a dropped picture must repeat the last kept picture, not retain its own")
        }
        XCTAssertEqual(stats.framesSkipped, 0)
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
            XCTAssertEqual(frame.width, engine.package.width)
            XCTAssertEqual(frame.height, engine.package.height)
            // Every frame carries a valid picture, its own or (for a burst this reader had
            // not taken yet) the last kept one repeated: either way the right format, backed.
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
