import AVFoundation
import CoreVideo
import Foundation
import XCTest

@testable import LingoSpeak

/// ``OfflineRender``: a whole sound becomes exactly its pictures, one pull at a time, with every
/// picture checked. These tests open no audio output and no microphone: pictures are pulled and
/// let go, and only their records are kept.
final class OfflineRenderTests: XCTestCase {
    /// What one delivered picture looked like, without keeping its picture.
    private struct Seen: Equatable, Sendable {
        var index: Int
        var filmIndex: Int
        var audioTime: Double?
        var endsReply: Bool
        var isRepeat: Bool
        var isIdle: Bool
        var audioRate: Double
        var width: Int
        var height: Int
        /// A hash of every 251st byte of the picture, row by row: two identical pictures hash
        /// alike, and moving pictures in practice never collide on the sampled bytes.
        var hash: UInt64
    }

    /// A clock whose time moves only when waited on, by the step it was given. The render under
    /// test waits through it; the test decides how much waiting time passes.
    private final class FakeClock: OfflineRenderClock, @unchecked Sendable {
        private let lock = NSLock()
        private var elapsed: Duration = .zero
        private var sleeps = 0
        private let step: Duration

        init(step: Duration) {
            self.step = step
        }

        func now() -> Duration {
            lock.lock()
            defer { lock.unlock() }
            return elapsed
        }

        func sleepCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return sleeps
        }

        func sleep(for duration: Duration) async throws {
            if Task.isCancelled { throw CancellationError() }
            advance()
            try await Task.sleep(for: duration)
        }

        private func advance() {
            lock.lock()
            elapsed += step
            sleeps += 1
            lock.unlock()
        }
    }

    // MARK: - Sounds

    private enum Part {
        case tone(samples: Int)
        case silence(samples: Int)
    }

    /// Builds a sound from its parts. Tone samples come from a fixed generator that never
    /// repeats, so a picture shifted by even one sample cannot pass for the picture it stands
    /// in; every tone chunk is far above the silence the engine listens for.
    private func sound(_ parts: [Part]) -> [Float] {
        var out: [Float] = []
        var state: UInt32 = 2_466_531_357
        for part in parts {
            switch part {
            case .tone(let count):
                for _ in 0..<count {
                    state = state &* 1_664_525 &+ 1_013_904_223
                    out.append(Float(state >> 8) / Float(1 << 24) * 0.6 - 0.3)
                }
            case .silence(let count):
                out.append(contentsOf: repeatElement(Float(0), count: count))
            }
        }
        return out
    }

    /// The sound padded with silence to a whole number of pictures, as a render pads it.
    private func padded(_ samples: [Float]) -> [Float] {
        var out = samples
        while out.count % 1920 != 0 { out.append(0) }
        return out
    }

    /// Records a picture and hashes sampled bytes of it, while holding nothing of it back.
    private func record(of frame: AvatarFrame) -> Seen {
        Seen(
            index: frame.index, filmIndex: frame.filmIndex, audioTime: frame.audioTime,
            endsReply: frame.endsReply,
            isRepeat: frame.isRepeat, isIdle: frame.isIdle, audioRate: frame.audioRate,
            width: frame.width, height: frame.height, hash: hash(of: frame))
    }

    private func hash(of frame: AvatarFrame) -> UInt64 {
        let picture = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(picture) else { return 0 }
        let width = CVPixelBufferGetWidth(picture) * 4
        let height = CVPixelBufferGetHeight(picture)
        let row = CVPixelBufferGetBytesPerRow(picture)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var hash: UInt64 = 14_695_981_039_346_656
        hash ^= UInt64(width) &+ UInt64(height) &<< 32
        for y in 0..<height {
            var x = 0
            while x < width {
                hash ^= UInt64(bytes[y * row + x])
                hash &*= 1_099_511_628_211
                x += 251
            }
        }
        return hash
    }

    /// Opens a render, or skips when an input of the engine is missing.
    private func openRender(
        _ samples: [Float], clock: (any OfflineRenderClock)? = nil
    ) async throws -> OfflineRender {
        let package = try Fixtures.mariaPackage()
        do {
            if let clock {
                return try await OfflineRender.open(package, samples: samples, clock: clock)
            }
            return try await OfflineRender.open(package, samples: samples)
        } catch LingoSpeakError.notFound(let message) {
            throw XCTSkip("an input of the avatar engine is missing: \(message)")
        }
    }

    /// Pulls a render to its end, checking each picture's samples bit for bit against `expected`
    /// (the padded sound) when one is given, and keeping only each picture's record.
    private func collectAll(
        _ render: OfflineRender, expected: [Float]? = nil
    ) async throws -> [Seen] {
        var seen: [Seen] = []
        while let frame = try await render.next() {
            if let expected {
                let n = seen.count
                let samples = Fixtures.samples(of: frame.audio)
                XCTAssertEqual(samples.count, 1920, "picture \(n) sound count")
                for offset in 0..<min(samples.count, 1920) {
                    XCTAssertEqual(
                        samples[offset].bitPattern, expected[n * 1920 + offset].bitPattern,
                        "picture \(n) sample \(offset) differs from the sound")
                }
            }
            seen.append(record(of: frame))
        }
        return seen
    }

    /// The places pictures must have in their replies, recomputed from where replies ended.
    private func XCTAssertLocalPlaces(_ seen: [Seen]) {
        var slot = 0
        for (n, picture) in seen.enumerated() {
            XCTAssertEqual(picture.index, slot, "picture \(n) place in its reply")
            XCTAssertEqual(
                picture.audioTime ?? -1, Double(slot) / 25, accuracy: 1e-9,
                "picture \(n) sound time")
            slot = picture.endsReply ? 0 : slot + 1
        }
    }

    // MARK: - Tests

    /// A reader that stands still for four seconds after its first picture — far longer than any
    /// queue of pictures holds — then reads to the end: every picture arrives once, in order,
    /// with its own picture. A delivery that repeated pictures for a slow reader fails here on
    /// the repeated flags and on the repeated buffers.
    func testDelayedReaderLosesAndRepeatsNothing() async throws {
        let sound = sound([.tone(samples: 96_000), .silence(samples: 76_800)])
        let render = try await openRender(sound)

        let firstPulled = try await render.next()
        let first = try XCTUnwrap(firstPulled)
        let firstSeen = record(of: first)
        try await Task.sleep(for: .seconds(4))

        // The pictures are kept in this one test so their buffers cannot be reused by the
        // pool: a repeated picture would arrive as the identical buffer, and distinct
        // pictures from one engine pool never share one while it is held.
        var held = [first]
        var seen = [firstSeen]
        while let frame = try await render.next() {
            held.append(frame)
            seen.append(record(of: frame))
        }
        let afterEnd = try await render.next()
        XCTAssertNil(afterEnd, "a finished render must keep returning nil")

        XCTAssertEqual(seen.count, 90)
        XCTAssertEqual(
            Set(held.map { ObjectIdentifier($0.pixelBuffer) }).count, held.count,
            "a picture was repeated")
        XCTAssertTrue(seen.allSatisfy { !$0.isRepeat && !$0.isIdle })
        XCTAssertTrue(seen.allSatisfy { $0.audioRate == 48_000 && $0.width == 720 && $0.height == 1280 })
        XCTAssertTrue(seen.last?.endsReply ?? false)
        XCTAssertGreaterThan(seen.filter(\.endsReply).count, 1)
        XCTAssertLocalPlaces(seen)
    }

    /// Silences of 0.6 s at the start, 0.65 s and 1.2 s inside: every one ends a reply there, the
    /// render goes on with the next reply, and no picture, sample or place is lost across an end.
    /// The ends are at the pictures that complete the silences: the 15th silent picture of the
    /// opening, of the 0.65 s pause and of the 1.2 s pause, then the last picture of the
    /// remaining silent tail.
    func testPausesInsideSoundEndRepliesAndLoseNothing() async throws {
        let sound = sound([
            .silence(samples: 28_800),
            .tone(samples: 48_000),
            .silence(samples: 31_200),
            .tone(samples: 48_000),
            .silence(samples: 57_600),
            .tone(samples: 48_000),
            .silence(samples: 48_000),
        ])
        let expected = padded(sound)
        let render = try await openRender(sound)
        let seen = try await collectAll(render, expected: expected)

        XCTAssertEqual(seen.count, expected.count / 1920)
        let ends = seen.enumerated().compactMap { $0.element.endsReply ? $0.offset : nil }
        print("PAUSES ends at pictures \(ends) of \(seen.count)")
        XCTAssertEqual(ends, [14, 54, 96, 151, seen.count - 1])
        XCTAssertTrue(seen.allSatisfy { !$0.isRepeat && !$0.isIdle })
        XCTAssertLocalPlaces(seen)
    }

    /// Every picture carries exactly its 1920 samples of the sound, bit for bit: the generator
    /// never repeats a value pattern, so a shifted, padded or resampled picture fails here.
    func testPicturesCarryExactSamples() async throws {
        let sound = sound([.tone(samples: 48_000), .silence(samples: 9_600), .tone(samples: 48_000), .silence(samples: 48_000)])
        let expected = padded(sound)
        let render = try await openRender(sound)
        let seen = try await collectAll(render, expected: expected)

        XCTAssertEqual(seen.count, expected.count / 1920)
        XCTAssertTrue(seen.allSatisfy { !$0.isRepeat && !$0.isIdle && $0.audioRate == 48_000 })
        XCTAssertTrue(seen.last?.endsReply ?? false)
        XCTAssertLocalPlaces(seen)
    }

    /// A sound whose length is not a multiple of 1920 samples is padded with silence to the
    /// next whole picture, and the render has exactly that many pictures.
    func testLengthNotMultipleOf1920IsPaddedToWholePictures() async throws {
        let sound = sound([.tone(samples: 48_000), .silence(samples: 49_000)])
        XCTAssertNotEqual(sound.count % 1920, 0)
        let expected = padded(sound)
        let render = try await openRender(sound)
        let seen = try await collectAll(render, expected: expected)

        XCTAssertEqual(seen.count, 51)
        XCTAssertEqual(seen.count, expected.count / 1920)
        XCTAssertTrue(seen.last?.endsReply ?? false)
        XCTAssertLocalPlaces(seen)
    }

    /// Cancelling while a `next()` call waits for a picture that has not been drawn yet ends
    /// that call with `nil`, ends the render, and releases its engine.
    func testCancelWhileNextIsWaiting() async throws {
        let clock = FakeClock(step: .milliseconds(5))
        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 48_000)]), clock: clock)

        let waiting = Task { try await render.next() }
        let deadline = ContinuousClock.now + .seconds(15)
        while clock.sleepCount() == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThan(clock.sleepCount(), 0, "next() never waited")

        await render.cancel()
        let waited = try await waiting.value
        XCTAssertNil(waited)
        let afterCancel = try await render.next()
        XCTAssertNil(afterCancel)
    }

    /// Two `next()` calls at the same time would ask out of turn, two pictures for one place:
    /// the second call is refused at once with an invalid-argument error, the waiting call goes
    /// on and hands out its picture, and the render reads on as before.
    func testSecondNextWhileOneWaitsIsRefusedAndRenderGoesOn() async throws {
        let clock = FakeClock(step: .milliseconds(5))
        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 48_000)]), clock: clock)

        let waiting = Task { try await render.next() }
        let deadline = ContinuousClock.now + .seconds(15)
        while clock.sleepCount() == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThan(clock.sleepCount(), 0, "next() never waited")

        do {
            _ = try await render.next()
            XCTFail("a second next() while one waited was not refused")
        } catch LingoSpeakError.invalidArgument(let message) {
            XCTAssertTrue(message.contains("already waiting"), message)
        }

        let waited = try await waiting.value
        XCTAssertNotNil(waited, "the waiting call must still hand out its picture")
        let following = try await render.next()
        XCTAssertNotNil(following, "the render must read on after the refusal")
        await render.cancel()
    }

    /// Cancelling in the middle of a render ends it: pictures already handed out stand, and
    /// every later call returns `nil` without pulling another picture.
    func testCancelInTheMiddleEndsTheRender() async throws {
        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 48_000)]))
        for _ in 0..<5 {
            let frame = try await render.next()
            XCTAssertNotNil(frame)
        }

        await render.cancel()
        let firstAfterCancel = try await render.next()
        XCTAssertNil(firstAfterCancel)
        let secondAfterCancel = try await render.next()
        XCTAssertNil(secondAfterCancel)

        let stats = await render.engine.stats
        XCTAssertEqual(stats.framesPulled, 5)
    }

    /// With no picture for ten minutes the waiting call throws, and the render stays stopped:
    /// the fake clock jumps past the limit on the first wait, so the error comes from the limit
    /// and not from how fast pictures happen to be drawn.
    func testNoPictureForTenMinutesThrows() async throws {
        let clock = FakeClock(step: OfflineRender.noPictureLimit + .seconds(1))
        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 48_000)]), clock: clock)

        do {
            _ = try await render.next()
            XCTFail("a picture came where the ten-minute limit should have thrown")
        } catch LingoSpeakError.internalFailure(let message) {
            XCTAssertTrue(
                message.contains(
                    "no picture for \(OfflineRender.noPictureLimit.components.seconds) seconds"),
                message)
        }
        XCTAssertGreaterThanOrEqual(clock.now(), OfflineRender.noPictureLimit)

        do {
            _ = try await render.next()
            XCTFail("a stopped render handed out a picture")
        } catch LingoSpeakError.internalFailure(let message) {
            XCTAssertTrue(
                message.contains(
                    "no picture for \(OfflineRender.noPictureLimit.components.seconds) seconds"),
                message)
        }
    }

    /// Two renders of the same sound give the same pictures: the same places, ends and picture
    /// bytes, picture by picture.
    func testTwoRendersOfSameSoundGiveSamePictures() async throws {
        let sound = sound([.tone(samples: 48_000), .silence(samples: 48_000)])
        let expected = padded(sound)

        let first = try await collectAll(try await openRender(sound), expected: expected)
        let second = try await collectAll(try await openRender(sound), expected: expected)

        XCTAssertEqual(first.count, 50)
        XCTAssertEqual(first, second)
    }

    /// A live engine beside a render is changed by the render in no way: its counters stay at
    /// nothing while the render pulls, and afterwards it still takes sound and hands out its
    /// reply in order. No output is opened for the live engine either.
    func testLiveEngineBesideRenderStaysAsItWas() async throws {
        let live = try await Fixtures.openMaria(pacing: .realtime)
        let before = await live.stats
        XCTAssertEqual(before.framesPulled, 0)
        XCTAssertEqual(before.idleFrames, 0)
        XCTAssertEqual(before.framesRendered, 0)
        XCTAssertEqual(before.framesSkipped, 0)
        XCTAssertEqual(before.framesDiscarded, 0)
        XCTAssertEqual(before.repeatedPictures, 0)

        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 48_000)]))
        for _ in 0..<10 {
            let frame = try await render.next()
            XCTAssertNotNil(frame)
        }
        await render.cancel()

        let during = await live.stats
        XCTAssertEqual(during.framesPulled, before.framesPulled)
        XCTAssertEqual(during.idleFrames, before.idleFrames)
        XCTAssertEqual(during.framesRendered, before.framesRendered)
        XCTAssertEqual(during.framesSkipped, before.framesSkipped)
        XCTAssertEqual(during.framesDiscarded, before.framesDiscarded)
        XCTAssertEqual(during.repeatedPictures, before.repeatedPictures)

        let frames = await live.frames()
        let samples = try Fixtures.speechSamples(rate: 16_000)
        await live.feed(Array(samples.prefix(32_000)), sampleRate: 16_000)
        await live.flushTail()
        let collected = await Fixtures.collect(frames, timeout: .seconds(60)) { $0.endsReply }
        let reply = collected.map(\.element).filter { !$0.isIdle }
        let liveStats = await live.stats
        await live.shutdown()

        XCTAssertGreaterThan(reply.count, 25, "live reply frames: \(reply.count); stats: \(liveStats)")
        XCTAssertTrue(reply.last?.endsReply ?? false)
        for (offset, frame) in reply.enumerated() {
            XCTAssertEqual(frame.audioTime ?? -1, Double(offset) * 0.04, accuracy: 1e-9)
        }
        XCTAssertEqual(liveStats.framesSkipped, 0)
    }

    /// A sound longer than the film: the film places run up by one each picture while the
    /// sound speaks, turn back to the first place at the end of the film, and may stand still
    /// in the silent tail — over more than one whole turn of this package's film. The render
    /// itself refuses any other order; this test also reads the places back independently.
    func testFilmOrderRunsOverMoreThanOneTurnOfTheFilm() async throws {
        let filmCount = try Fixtures.mariaPackage().frameCount
        let render = try await openRender(
            sound([.tone(samples: 1_420_800), .silence(samples: 115_200)]))
        let seen = try await collectAll(render)

        XCTAssertEqual(seen.count, 800)
        XCTAssertGreaterThan(seen.count, filmCount)
        for (previous, picture) in zip(seen, seen.dropFirst()) {
            let next = (previous.filmIndex + 1) % filmCount
            XCTAssertTrue(
                picture.filmIndex == previous.filmIndex || picture.filmIndex == next,
                "film place stepped from \(previous.filmIndex) to \(picture.filmIndex)")
        }
        XCTAssertTrue(
            zip(seen, seen.dropFirst()).contains {
                $0.filmIndex == filmCount - 1 && $1.filmIndex == 0
            },
            "the film seam was never crossed")
        XCTAssertTrue(seen.last?.endsReply ?? false)
    }

    /// Standing still in silence is accepted, as is running up by one and turning at the seam
    /// from the last place to the first. A step back, a jump by two, a wrong turn at the seam
    /// and a place outside the film are the render's broken-order error.
    func testFilmPlaceStepsAreRefusedAndStandingIsAccepted() {
        XCTAssertNoThrow(
            try OfflineRender.checkFilmIndex(previous: nil, filmIndex: 118, filmCount: 768))
        XCTAssertNoThrow(
            try OfflineRender.checkFilmIndex(previous: 41, filmIndex: 42, filmCount: 768))
        XCTAssertNoThrow(
            try OfflineRender.checkFilmIndex(previous: 41, filmIndex: 41, filmCount: 768))
        XCTAssertNoThrow(
            try OfflineRender.checkFilmIndex(previous: 767, filmIndex: 0, filmCount: 768))
        XCTAssertNoThrow(
            try OfflineRender.checkFilmIndex(previous: 767, filmIndex: 767, filmCount: 768))
        // Step back, jump by two, wrong seam (over the first place), step back over the seam.
        for (previous, filmIndex) in [(41, 40), (41, 43), (767, 1), (0, 767)] {
            XCTAssertThrowsError(
                try OfflineRender.checkFilmIndex(
                    previous: previous, filmIndex: filmIndex, filmCount: 768)
            ) { error in
                guard case LingoSpeakError.internalFailure = error else {
                    XCTFail("refused with the wrong error: \(error)")
                    return
                }
            }
        }
        XCTAssertThrowsError(
            try OfflineRender.checkFilmIndex(previous: nil, filmIndex: 768, filmCount: 768)
        ) { error in
            guard case LingoSpeakError.internalFailure = error else {
                XCTFail("refused with the wrong error: \(error)")
                return
            }
        }
    }

    /// Live frames carry their film place too: picture to picture of a reply it stands still
    /// or runs up by one, modulo the film's length, and while the reply speaks it runs up.
    func testLiveFramesCarryFilmPlaceWithoutSkipping() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let filmCount = engine.package.frameCount
        let frames = await engine.frames()
        let samples = try Fixtures.speechSamples(rate: 16_000)
        await engine.feed(Array(samples.prefix(16_000)), sampleRate: 16_000)
        await engine.flushTail()
        let collected = await Fixtures.collect(frames, timeout: .seconds(60)) { $0.endsReply }
        let reply = collected.map(\.element).filter { !$0.isIdle }
        await engine.shutdown()

        XCTAssertGreaterThan(reply.count, 10, "live reply frames: \(reply.count)")
        var advances = 0
        for frame in reply {
            XCTAssertTrue((0..<filmCount).contains(frame.filmIndex))
        }
        for (offset, pair) in zip(reply, reply.dropFirst()).enumerated() {
            let next = (pair.0.filmIndex + 1) % filmCount
            XCTAssertTrue(
                pair.1.filmIndex == pair.0.filmIndex || pair.1.filmIndex == next,
                "live reply picture \(offset + 1) film place stepped "
                + "from \(pair.0.filmIndex) to \(pair.1.filmIndex)")
            if pair.1.filmIndex == next { advances += 1 }
        }
        XCTAssertGreaterThanOrEqual(advances, 20, "the film place barely rose: \(advances)")
    }

    /// Engine counts moving around a picture are refused at that picture: pulled must move
    /// by exactly one, skipped/discarded/idle must not move, and a failed engine is refused
    /// with its reason. A picture drawn again or left out moves skipped, so this is the
    /// check that stops it being handed out.
    func testEngineCountersMovingAreRefusedAtThatPicture() {
        var previous = EngineStats()
        previous.framesPulled = 41
        var current = EngineStats()
        current.framesPulled = 42
        XCTAssertNoThrow(
            try OfflineRender.checkCounters(previous: previous, current: current))

        var skipped = current
        skipped.framesSkipped = 1
        var discarded = current
        discarded.framesDiscarded = 1
        var idle = current
        idle.idleFrames = 1
        var jumped = current
        jumped.framesPulled = 44
        var stuck = current
        stuck.framesPulled = 41
        for (name, moved) in [
            ("skipped", skipped), ("discarded", discarded), ("idle", idle),
            ("pulled jumped", jumped), ("pulled stuck", stuck),
        ] {
            XCTAssertThrowsError(
                try OfflineRender.checkCounters(previous: previous, current: moved)
            ) { error in
                guard case LingoSpeakError.internalFailure = error else {
                    XCTFail("\(name) refused with the wrong error: \(error)")
                    return
                }
            }
        }

        var failed = current
        failed.failed = "drawing stopped"
        XCTAssertThrowsError(
            try OfflineRender.checkCounters(previous: previous, current: failed)
        ) { error in
            guard case LingoSpeakError.internalFailure(let message) = error else {
                XCTFail("a failed engine refused with the wrong error: \(error)")
                return
            }
            XCTAssertTrue(message.contains("drawing stopped"), message)
        }
    }

    /// A picture that is not a real picture of the film, or not the size the first picture
    /// was, is refused.
    func testWrongPictureSizeIsRefused() {
        XCTAssertNoThrow(
            try OfflineRender.checkPictureSize(width: 720, height: 1280, first: nil))
        XCTAssertNoThrow(
            try OfflineRender.checkPictureSize(
                width: 720, height: 1280, first: (width: 720, height: 1280)))
        XCTAssertThrowsError(
            try OfflineRender.checkPictureSize(width: 1, height: 1, first: nil)
        ) { error in
            guard case LingoSpeakError.internalFailure = error else {
                XCTFail("refused with the wrong error: \(error)")
                return
            }
        }
        XCTAssertThrowsError(
            try OfflineRender.checkPictureSize(
                width: 512, height: 512, first: (width: 720, height: 1280))
        ) { error in
            guard case LingoSpeakError.internalFailure = error else {
                XCTFail("refused with the wrong error: \(error)")
                return
            }
        }
        XCTAssertThrowsError(
            try OfflineRender.checkPictureSize(
                width: 720, height: 720, first: (width: 720, height: 1280))
        ) { error in
            guard case LingoSpeakError.internalFailure = error else {
                XCTFail("refused with the wrong error: \(error)")
                return
            }
        }
    }

    /// Cancelling the consuming task while its `next()` waits ends the render like
    /// `cancel()`: the waiting call returns `nil`, later calls return `nil`, and no picture
    /// is pulled after it.
    func testTaskCancellationWhileNextIsWaitingEndsTheRender() async throws {
        let clock = FakeClock(step: .milliseconds(5))
        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 48_000)]), clock: clock)

        let waiting = Task { try await render.next() }
        let deadline = ContinuousClock.now + .seconds(15)
        while clock.sleepCount() == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThan(clock.sleepCount(), 0, "next() never waited")

        waiting.cancel()
        let waited = try await waiting.value
        XCTAssertNil(waited)
        let after = try await render.next()
        XCTAssertNil(after)
        let stats = await render.engine.stats
        XCTAssertEqual(stats.framesPulled, 0)
    }

    /// A second `cancel()` waits for the same engine release as the first: when both have
    /// returned, the engine is shut down and hands out nothing more.
    func testSecondCancelWaitsForTheEngineToBeReleased() async throws {
        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 48_000)]))
        let first = try await render.next()
        XCTAssertNotNil(first)
        let second = try await render.next()
        XCTAssertNotNil(second)

        let firstCancel = Task { await render.cancel() }
        let secondCancel = Task { await render.cancel() }
        await firstCancel.value
        await secondCancel.value

        let after = try await render.next()
        XCTAssertNil(after)
        let stats = await render.engine.stats
        XCTAssertEqual(stats.framesPulled, 2)
        let pulled = try await render.engine.pullNextFrame()
        XCTAssertNil(pulled, "a released engine handed out a picture")
    }

    /// Boundary sounds: one sample pads to one picture, but a single loud sample is a
    /// sound with no silence tail behind it: the render stops at that picture with the
    /// short-tail error instead of handing it out, as for any sound that ends soon
    /// after its last audible picture. (With a tail after it, the sample is carried
    /// bit for bit like any other picture's; see testPicturesCarryExactSamples.)
    func testOneSampleSoundIsOnePicture() async throws {
        let render = try await openRender([0.5])
        var received = 0
        do {
            while try await render.next() != nil {
                received += 1
            }
            XCTFail("a one-sample sound ended cleanly at its only picture")
        } catch LingoSpeakError.internalFailure(let message) {
            XCTAssertTrue(message.contains("did not end its reply"), message)
            XCTAssertEqual(received, 0)
        }
    }

    /// Boundary sounds: one picture of silence is one picture, ending its reply.
    func testOnePictureSilence() async throws {
        let silent = [Float](repeating: 0, count: 1920)
        let render = try await openRender(silent)
        let seen = try await collectAll(render, expected: silent)
        XCTAssertEqual(seen.count, 1)
        XCTAssertTrue(seen.first?.endsReply ?? false)
    }

    /// Boundary sounds: 0.6 seconds of all silence is fifteen pictures, the last ending
    /// its reply.
    func testAllSilencePointSixSeconds() async throws {
        let silent = sound([.silence(samples: 28_800)])
        let render = try await openRender(silent)
        let seen = try await collectAll(render, expected: silent)
        XCTAssertEqual(seen.count, 15)
        XCTAssertTrue(seen.last?.endsReply ?? false)
    }

    /// Boundary sounds: a tone with only 0.3 seconds of silence after it stops at its last
    /// expected picture with the short-tail error, after exactly the pictures before it.
    func testShortSilenceTailStopsAtLastExpectedPicture() async throws {
        let render = try await openRender(
            sound([.tone(samples: 48_000), .silence(samples: 14_400)]))
        var received = 0
        do {
            while try await render.next() != nil {
                received += 1
            }
            XCTFail("a short silence tail ended cleanly at its last picture")
        } catch LingoSpeakError.internalFailure(let message) {
            XCTAssertTrue(message.contains("did not end its reply"), message)
            XCTAssertEqual(received, 32)
        }
    }

    /// An encoder resource that is not there is refused when the render opens.
    func testMissingEncoderResourceIsNotFound() async throws {
        let package = try Fixtures.mariaPackage()
        let missing = FileManager.default.temporaryDirectory
            .appending(path: "no-such-encoder-\(UUID().uuidString).lsres")
        do {
            _ = try await OfflineRender.open(
                package, samples: sound([.tone(samples: 48_000), .silence(samples: 48_000)]),
                encoderResource: missing)
            XCTFail("a missing encoder resource opened a render")
        } catch LingoSpeakError.notFound {
            // Refused, as documented.
        }
    }

    /// An empty sound is refused before any engine is opened for it.
    func testEmptySoundIsRefused() async throws {
        let package = try Fixtures.mariaPackage()
        do {
            _ = try await OfflineRender.open(package, samples: [])
            XCTFail("an empty sound opened a render")
        } catch LingoSpeakError.invalidArgument {
            // Refused, as documented.
        }
    }

    /// A sound that ends on its last audible picture does not end its last expected picture:
    /// the render stops there with an error instead of handing out the engine's silent tail
    /// as if it were the sound's.
    func testSoundEndingOnSoundStopsAtItsLastPicture() async throws {
        let render = try await openRender(sound([.tone(samples: 48_000)]))
        var received = 0
        do {
            while try await render.next() != nil {
                received += 1
            }
            XCTFail("a sound ending on sound ended cleanly at its last picture")
        } catch LingoSpeakError.internalFailure(let message) {
            XCTAssertTrue(message.contains("did not end its reply"), message)
            XCTAssertEqual(received, 24)
        }
    }
}
