import AVFoundation
import CoreVideo
import XCTest

@testable import LingoSpeak

/// Regression tests for the counted-run-4 glitch class in the frame pump: when
/// the next reply frame stalls mid-reply, the pump must not present idle (rest)
/// frames inside the reply and then cut back to speech. Mid-reply, a missing
/// frame waits and the last picture holds through short stalls; only once a
/// reply has delivered no new frame for two seconds does the pump raise one
/// stall event and fade the last picture smoothly to idle, so a producer that
/// stops for good does not freeze the avatar on a speech picture.
///
/// The integration tests drive the pump with a fake clock: stall decisions
/// read simulated time, so the bound and the fade's frame sequence are pinned
/// exactly, whatever the machine's load. Real time only bounds how long a
/// test waits for the next expected frame to arrive.
final class MidReplyStallTests: XCTestCase {

    // MARK: - Integration (a real engine, a reply that is never flushed)

    /// A manually advanced clock for the pump's stall decisions.
    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: ContinuousClock.Instant = .now

        func now() -> ContinuousClock.Instant {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(_ duration: Duration) {
            lock.lock()
            current += duration
            lock.unlock()
        }
    }

    /// Frames of one stream, stamped as they arrive (real arrival times, for
    /// diagnostics only; no assertion reads them).
    private final class FrameLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(frame: AvatarFrame, at: ContinuousClock.Instant)] = []

        func append(_ frame: AvatarFrame) {
            lock.lock()
            items.append((frame, .now))
            lock.unlock()
        }

        var snapshot: [(frame: AvatarFrame, at: ContinuousClock.Instant)] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    /// Events of one stream, stamped as they arrive.
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(event: EngineEvent, at: ContinuousClock.Instant)] = []

        func append(_ event: EngineEvent) {
            lock.lock()
            items.append((event, .now))
            lock.unlock()
        }

        var snapshot: [(event: EngineEvent, at: ContinuousClock.Instant)] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    /// An engine with one second of audio fed and never flushed, its pump on
    /// `clock`: the reply stays open, its drawn frames are shown, then the
    /// pump waits on simulated time.
    private func feedOpenReply() async throws -> (AvatarEngine, FrameLog, EventLog, FakeClock) {
        let clock = FakeClock()
        let engine = try await Fixtures.openMaria(pacing: .realtime, clock: { clock.now() })
        let frames = await engine.frames()
        let events = await engine.events()
        let frameLog = FrameLog()
        let eventLog = EventLog()
        Task {
            for await frame in frames {
                frameLog.append(frame)
            }
        }
        Task {
            for await event in events {
                eventLog.append(event)
            }
        }
        let samples = try Fixtures.speechSamples(rate: 16_000)
        await engine.feed(Array(samples.prefix(16_000)), sampleRate: 16_000)
        return (engine, frameLog, eventLog, clock)
    }

    /// Polls until the engine has handed out every speech frame it will draw
    /// for the fed audio: at least three shown, and none new for a real
    /// second. Only then is the stall real — advancing the fake clock while
    /// drawn frames are still arriving would stamp them at the advanced
    /// time and restart the watchdog from there.
    private func waitForSpeechComplete(_ log: FrameLog) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        var shown = 0
        var stableSince = ContinuousClock.now
        while ContinuousClock.now < deadline {
            let count = log.snapshot.filter({ $0.frame.audioTime != nil }).count
            if count != shown {
                shown = count
                stableSince = .now
            } else if count >= 3, ContinuousClock.now - stableSince >= .seconds(1) {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("speech delivery never settled; shown: \(shown)")
    }

    /// The part of `seen` from the first speech frame on.
    private func afterSpeech(
        _ seen: [(frame: AvatarFrame, at: ContinuousClock.Instant)]
    ) -> ArraySlice<(frame: AvatarFrame, at: ContinuousClock.Instant)> {
        guard let first = seen.firstIndex(where: { $0.frame.audioTime != nil }) else {
            return []
        }
        return seen[first...]
    }

    /// Idle-family frames (fade steps and plain idle) after speech.
    private func idleAfterSpeech(
        _ seen: [(frame: AvatarFrame, at: ContinuousClock.Instant)]
    ) -> [(frame: AvatarFrame, at: ContinuousClock.Instant)] {
        afterSpeech(seen).filter { $0.frame.audioTime == nil && !$0.frame.endsReply }
    }

    /// Polls in real time until `count` idle-family frames follow speech.
    private func waitForIdleCount(_ log: FrameLog, _ count: Int) async throws -> Int {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            let arrived = idleAfterSpeech(log.snapshot).count
            if arrived >= count { return arrived }
            try await Task.sleep(for: .milliseconds(50))
        }
        return idleAfterSpeech(log.snapshot).count
    }

    /// Polls in real time until `count` stall events were logged.
    private func waitForStalledCount(_ log: EventLog, _ count: Int) async throws -> Int {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            let arrived = log.snapshot.filter { $0.event == .stalled }.count
            if arrived >= count { return arrived }
            try await Task.sleep(for: .milliseconds(50))
        }
        return log.snapshot.filter { $0.event == .stalled }.count
    }

    /// Lets the pump tick in real time at the current simulated instant.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(600))
    }

    /// A short stall holds: at 1.5 s and at 1.9 s of simulated stall, no idle
    /// frame and no stall event.
    func testShortStallHoldsWithoutIdle() async throws {
        let (engine, log, events, clock) = try await feedOpenReply()
        try await waitForSpeechComplete(log)

        clock.advance(.milliseconds(1500))
        try await settle()
        XCTAssertEqual(idleAfterSpeech(log.snapshot).count, 0, "idle at a 1.5 s stall")
        XCTAssertEqual(events.snapshot.filter { $0.event == .stalled }.count, 0)

        clock.advance(.milliseconds(400))
        try await settle()
        let seen = log.snapshot
        let seenEvents = events.snapshot
        await engine.shutdown()

        let inside = afterSpeech(seen)
        XCTAssertGreaterThanOrEqual(
            inside.filter { $0.frame.audioTime != nil }.count, 3,
            "only \(inside.count) frames were shown inside the reply")
        XCTAssertEqual(idleAfterSpeech(seen).count, 0, "idle inside a 1.9 s stall")
        XCTAssertFalse(
            inside.contains { $0.frame.endsReply },
            "the reply ended without a flush")
        XCTAssertEqual(
            seenEvents.filter { $0.event == .stalled }.count, 0,
            "a stall event fired inside the bound")
    }

    /// A producer that stops for good mid-reply: nothing before two simulated
    /// seconds; at the bound one stall event and the first of five blended
    /// fade steps (exactly one per 40 ms step), then one plain idle frame per
    /// step, and still exactly one stall event.
    func testPermanentStopFadesToIdleWithinBound() async throws {
        let (engine, log, events, clock) = try await feedOpenReply()
        try await waitForSpeechComplete(log)

        clock.advance(.milliseconds(1900))
        try await settle()
        XCTAssertEqual(idleAfterSpeech(log.snapshot).count, 0, "fade began before the bound")
        XCTAssertEqual(events.snapshot.filter { $0.event == .stalled }.count, 0)

        clock.advance(.milliseconds(100))
        let firstStep = try await waitForIdleCount(log, 1)
        XCTAssertEqual(firstStep, 1, "no first fade step at the bound")
        let stallEvents = try await waitForStalledCount(events, 1)
        XCTAssertEqual(stallEvents, 1, "the stall event did not fire at the bound")

        for step in 2...5 {
            clock.advance(.milliseconds(40))
            let arrived = try await waitForIdleCount(log, step)
            XCTAssertEqual(arrived, step, "fade step \(step) did not arrive alone")
        }
        clock.advance(.milliseconds(40))
        let sixth = try await waitForIdleCount(log, 6)
        XCTAssertEqual(sixth, 6, "plain idle did not follow the fade")
        clock.advance(.milliseconds(40))
        let seventh = try await waitForIdleCount(log, 7)
        XCTAssertEqual(seventh, 7, "plain idle did not continue")

        let seen = log.snapshot
        let seenEvents = events.snapshot
        await engine.shutdown()

        XCTAssertEqual(seenEvents.filter { $0.event == .stalled }.count, 1)
        let inside = afterSpeech(seen)
        XCTAssertFalse(inside.contains { $0.frame.endsReply })
        // The fade is anchored at the last speech picture: its first frame is
        // that picture unchanged, then the blend progresses toward idle; the
        // exact blend values are pinned by testBlendInterpolatesExactly below.
        let lastSpeech = try XCTUnwrap(inside.last { $0.frame.audioTime != nil })
        let firstFade = try XCTUnwrap(idleAfterSpeech(seen).first)
        XCTAssertEqual(
            meanAbsDifference(lastSpeech.frame.pixelBuffer, firstFade.frame.pixelBuffer), 0,
            "the first fade frame is not anchored at the last speech picture")
    }

    /// The mean per-byte absolute difference of two same-size pictures.
    private func meanAbsDifference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        XCTAssertEqual(CVPixelBufferGetWidth(a), CVPixelBufferGetWidth(b))
        XCTAssertEqual(CVPixelBufferGetHeight(a), CVPixelBufferGetHeight(b))
        XCTAssertEqual(CVPixelBufferLockBaseAddress(a, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        XCTAssertEqual(CVPixelBufferLockBaseAddress(b, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let baseA = CVPixelBufferGetBaseAddress(a)?.assumingMemoryBound(to: UInt8.self),
            let baseB = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self)
        else { return -1 }
        let rowBytes = CVPixelBufferGetWidth(a) * 4
        let height = CVPixelBufferGetHeight(a)
        var total = 0.0
        for row in 0..<height {
            let offsetA = row * CVPixelBufferGetBytesPerRow(a)
            let offsetB = row * CVPixelBufferGetBytesPerRow(b)
            for index in 0..<rowBytes {
                let diff = Int(baseA[offsetA + index]) - Int(baseB[offsetB + index])
                total += Double(abs(diff))
            }
        }
        return total / Double(rowBytes * height)
    }

    // MARK: - Unit (the blend and the playout state machines)

    /// A picture filled with one byte value in every channel.
    private func filledBuffer(width: Int, height: Int, byte: UInt8) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                nil, width, height, kCVPixelFormatType_32BGRA, nil, &created),
            kCVReturnSuccess)
        let buffer = try XCTUnwrap(created)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(
            CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self))
        let rowBytes = width * 4
        for row in 0..<height {
            let offset = row * CVPixelBufferGetBytesPerRow(buffer)
            for index in 0..<rowBytes {
                base[offset + index] = byte
            }
        }
        return buffer
    }

    /// Every channel byte of the picture's rows is `expected`.
    private func assertUniform(_ buffer: CVPixelBuffer, _ expected: UInt8) {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self)
        else {
            XCTFail("no base address")
            return
        }
        let rowBytes = CVPixelBufferGetWidth(buffer) * 4
        for row in 0..<CVPixelBufferGetHeight(buffer) {
            let offset = row * CVPixelBufferGetBytesPerRow(buffer)
            for index in 0..<rowBytes {
                XCTAssertEqual(base[offset + index], expected, "at row \(row) byte \(index)")
            }
        }
    }

    /// The blend itself, exactly: constant pictures 100 and 200 interpolate
    /// per byte to 120/140/160/180/200 at the five fade steps, to the
    /// endpoints at alpha 0 and 1, and refuse mismatched sizes.
    func testBlendInterpolatesExactly() throws {
        let copier = FrameCopier()
        let from = try filledBuffer(width: 4, height: 2, byte: 100)
        let to = try filledBuffer(width: 4, height: 2, byte: 200)
        for (alpha, expected) in [(0.0, 100), (0.2, 120), (0.4, 140), (0.6, 160), (0.8, 180), (1.0, 200)] {
            let blended = try XCTUnwrap(copier.blend(from, to, alpha: alpha), "alpha \(alpha)")
            assertUniform(blended, UInt8(expected))
        }
        let other = try filledBuffer(width: 8, height: 2, byte: 200)
        XCTAssertNil(copier.blend(from, other, alpha: 0.5), "different sizes do not blend")
    }

    /// Non-BGRA buffers refuse to blend: the byte loop indexes by stride at
    /// 4 bytes per pixel, so a different pixel format returns nil instead of
    /// mixing bytes at the wrong stride.
    func testBlendRefusesNonBGRABuffers() throws {
        let copier = FrameCopier()
        let from = try filledBuffer(width: 4, height: 2, byte: 100)
        var other: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 4, 2, kCVPixelFormatType_32ARGB, nil, &other)
        XCTAssertEqual(status, kCVReturnSuccess)
        let argb = try XCTUnwrap(other)
        XCTAssertNil(copier.blend(from, argb, alpha: 0.5), "a non-BGRA destination does not blend")
        XCTAssertNil(copier.blend(argb, from, alpha: 0.5), "a non-BGRA source does not blend")
    }

    /// A frame for the playout state machines: a small picture and 40 ms of audio.
    private func syntheticFrame(audioTime: Double?, endsReply: Bool = false) throws -> AvatarFrame {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 640))
        audio.frameLength = 640
        return AvatarFrame(
            index: 0, pixelBuffer: buffer, audio: audio, audioRate: 16_000,
            isSpeech: audioTime != nil, endsReply: endsReply, audioTime: audioTime)
    }

    /// The stall watchdog alone: hold inside the bound, one begin-fade at the
    /// bound, five blended steps one frame apart, then plain idle; a new
    /// frame resets the episode (and its single stall event).
    func testStallFadeHoldsFadesThenIdles() {
        var stall = StallFade()
        let t0 = ContinuousClock.now
        XCTAssertEqual(stall.missing(at: t0 + .seconds(3)), .hold, "no frame yet: holds")

        stall.noteFrame(at: t0)
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(1900)), .hold)
        XCTAssertEqual(stall.missing(at: t0 + .seconds(2)), .beginFade(alpha: 0.2))
        XCTAssertEqual(stall.missing(at: t0 + .seconds(2)), .hold, "steps are one frame apart")
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(2040)), .fade(alpha: 0.4))
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(2080)), .fade(alpha: 0.6))
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(2120)), .fade(alpha: 0.8))
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(2160)), .fade(alpha: 1.0))
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(2200)), .plainIdle)
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(2200)), .hold, "idle is one frame apart")
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(2240)), .plainIdle)

        stall.noteFrame(at: t0 + .seconds(3))
        XCTAssertEqual(stall.missing(at: t0 + .milliseconds(4900)), .hold, "a new frame resets")
        XCTAssertEqual(
            stall.missing(at: t0 + .seconds(5)), .beginFade(alpha: 0.2),
            "the next stall raises its own begin-fade")
    }

    /// The realtime playout: a missing frame may be filled with idle only while
    /// no reply is playing. The first speech frame opens the reply, its last
    /// frame (or an interrupted reply's closing frame) closes it. Mid-reply the
    /// watchdog holds, then fades; a shown speech frame retains its picture
    /// for the blend, and the reply's end forgets both.
    func testRealtimePlayoutIdlesOnlyOutsideAReply() throws {
        var playout = Playout()
        XCTAssertTrue(playout.mayIdleOnMissing, "before any reply, idle is the fill")
        XCTAssertEqual(playout.missingAction(at: .now), .genuineIdle)

        playout.shown(try syntheticFrame(audioTime: 0))
        XCTAssertFalse(playout.mayIdleOnMissing, "reply open: a missing frame waits")
        XCTAssertNotNil(playout.lastReplyPixelBuffer, "the blend starts from this picture")
        XCTAssertEqual(
            playout.missingAction(at: .now + .seconds(1)), .hold, "inside the bound: hold")
        XCTAssertEqual(
            playout.missingAction(at: .now + .seconds(3)), .beginFade(alpha: 0.2),
            "past the bound: fade")

        playout.shown(try syntheticFrame(audioTime: 0.04))
        XCTAssertFalse(playout.mayIdleOnMissing, "mid-reply: still waiting")
        XCTAssertEqual(
            playout.missingAction(at: .now + .seconds(1)), .hold,
            "the fresh frame reset the watchdog")

        playout.shown(try syntheticFrame(audioTime: 0.08, endsReply: true))
        XCTAssertTrue(playout.mayIdleOnMissing, "the reply ended: idle may resume")
        XCTAssertNil(playout.lastReplyPixelBuffer)
        XCTAssertEqual(playout.missingAction(at: .now), .genuineIdle)

        playout.shown(try syntheticFrame(audioTime: 0))
        XCTAssertFalse(playout.mayIdleOnMissing, "a new reply opened")
        // The closing frame of an interrupted reply: no audio time, ends the reply.
        playout.shown(try syntheticFrame(audioTime: nil, endsReply: true))
        XCTAssertTrue(playout.mayIdleOnMissing, "closed by interruption: idle may resume")
    }

    /// The player-driven playout: idle only with no reply active and no pulled
    /// picture waiting (pending or held); held pictures drain only behind an
    /// empty pending queue, in pull order, and a held ends-reply frame ends
    /// the reply. The gap action follows the same gates, then the watchdog.
    /// A reset drops both queues, the watchdog and the fade's start picture.
    func testDrivenPlayoutIdlesOnlyWithNothingWaiting() throws {
        var driven = DrivenPlayout()
        let t0 = ContinuousClock.now
        XCTAssertTrue(driven.mayIdle, "nothing pulled, no reply: idle")
        XCTAssertEqual(driven.gapAction(at: t0, genuineIdleDue: true), .genuineIdle)
        XCTAssertEqual(driven.gapAction(at: t0, genuineIdleDue: false), .hold)

        driven.replyActive = true
        XCTAssertFalse(driven.mayIdle, "a reply is playing: a missing frame waits")
        XCTAssertEqual(
            driven.gapAction(at: t0 + .seconds(3), genuineIdleDue: true), .hold,
            "no frame delivered yet: nothing to fade from")

        driven.stall.noteFrame(at: t0)
        driven.replyActive = false
        driven.pending.append(try syntheticFrame(audioTime: 0))
        XCTAssertFalse(driven.mayIdle, "a pulled picture waits for its sound")
        XCTAssertEqual(
            driven.gapAction(at: t0 + .seconds(3), genuineIdleDue: true), .hold,
            "pending pictures come before any fade")

        driven.pending.removeAll()
        let heldSpeech = try syntheticFrame(audioTime: 0.04)
        let heldEnd = try syntheticFrame(audioTime: 0.08, endsReply: true)
        driven.held.append(heldSpeech)
        XCTAssertFalse(driven.mayIdle, "a held picture waits behind the pending ones")
        // Held drain, corner 1: nothing drains while pictures are pending.
        driven.pending.append(try syntheticFrame(audioTime: 0))
        XCTAssertEqual(driven.drainHeld().count, 0, "held pictures never pass pending ones")
        XCTAssertEqual(driven.held.count, 1, "the held picture is still held")
        driven.pending.removeAll()
        // Held drain, corner 2: a drained ends-reply frame ends the reply.
        driven.replyActive = true
        driven.held.append(heldEnd)
        let drained = driven.drainHeld()
        XCTAssertEqual(drained.count, 2)
        XCTAssertEqual(drained[0].audioTime, 0.04, "held pictures drain in pull order")
        XCTAssertFalse(drained[0].endsReply)
        XCTAssertTrue(drained[1].endsReply)
        XCTAssertTrue(driven.held.isEmpty, "the drain empties the held queue")
        XCTAssertFalse(driven.replyActive, "a held ends-reply frame ends the reply on drain")
        XCTAssertTrue(driven.mayIdle, "queues drained, no reply: idle")

        // The gap action past the bound, with the queues drained.
        driven.replyActive = true
        driven.stall.noteFrame(at: t0)
        XCTAssertEqual(driven.gapAction(at: t0 + .seconds(1), genuineIdleDue: true), .hold)
        XCTAssertEqual(
            driven.gapAction(at: t0 + .seconds(2), genuineIdleDue: true),
            .beginFade(alpha: 0.2))
        XCTAssertEqual(
            driven.gapAction(at: t0 + .milliseconds(2040), genuineIdleDue: true),
            .fade(alpha: 0.4))

        driven.pending.append(try syntheticFrame(audioTime: 0))
        driven.held.append(try syntheticFrame(audioTime: 0.04))
        driven.lastReplyPixelBuffer = heldSpeech.pixelBuffer
        driven.reset(
            for: PlayoutReading(output: 0, heard: 0, rate: 16_000, generation: 1))
        XCTAssertTrue(driven.pending.isEmpty, "a reset drops the waiting pictures")
        XCTAssertTrue(driven.held.isEmpty, "a reset drops the held pictures")
        XCTAssertEqual(
            driven.stall.missing(at: t0 + .seconds(9)), .hold, "a reset drops the watchdog")
        XCTAssertNil(driven.lastReplyPixelBuffer, "a reset drops the fade's start picture")
        driven.replyActive = false
        XCTAssertTrue(driven.mayIdle, "after a reset, idle may resume")
    }

    /// The stall event the pump raises is an ordinary event value, and the
    /// runtime's name for it decodes to it.
    func testStalledEventDecodes() {
        XCTAssertEqual(EngineEvent(json: #"{"event":"stalled"}"#), .stalled)
        XCTAssertEqual(EngineEvent(json: #"{"event":"resumed"}"#), .resumed)
    }

    // MARK: - Driven playout never inserts silence for a late frame

    /// A player-paced output whose timeline only moves when the test moves
    /// it, so a slow draw and a stall are exact: advancing the timeline
    /// without scheduling is a frame drawn that much late, whatever the
    /// machine's load. Scheduled intervals are recorded as called.
    private final class FakeDrivenOutput: PlayoutOutput, @unchecked Sendable {
        private let lock = NSLock()
        private var position = 0.0
        private var rate = 16_000.0
        private var generation = 0
        private var intervals: [(start: Double, end: Double)] = []

        func reading() -> PlayoutReading? {
            lock.lock()
            defer { lock.unlock() }
            return PlayoutReading(
                output: position, heard: position, rate: rate, generation: generation)
        }

        func prepare(rate: Double) -> PlayoutReading? {
            lock.lock()
            self.rate = rate
            defer { lock.unlock() }
            return PlayoutReading(
                output: position, heard: position, rate: rate, generation: generation)
        }

        func schedule(_ audio: AVAudioPCMBuffer, at sample: Double) {
            lock.lock()
            intervals.append((sample, sample + Double(audio.frameLength)))
            lock.unlock()
        }

        func flush() {
            lock.lock()
            generation += 1
            lock.unlock()
        }

        func advance(seconds: Double) {
            lock.lock()
            position += seconds * rate
            lock.unlock()
        }

        var heard: Double {
            lock.lock()
            defer { lock.unlock() }
            return position
        }

        var scheduledIntervals: [(start: Double, end: Double)] {
            lock.lock()
            defer { lock.unlock() }
            return intervals
        }

        /// The heard position in seconds.
        var positionSeconds: Double { heard / rate }

        /// The end of the last scheduled sound, in seconds (0 if none).
        var scheduledThroughSeconds: Double {
            lock.lock()
            defer { lock.unlock() }
            return (intervals.last?.end ?? 0) / rate
        }
    }

    /// Shown reply frames with the fake player's heard position when each
    /// arrived, so a picture's lag behind its sound is exact.
    private final class DrivenFrameLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(frame: AvatarFrame, heard: Double)] = []

        func append(_ frame: AvatarFrame, heard: Double) {
            lock.lock()
            items.append((frame, heard))
            lock.unlock()
        }

        var snapshot: [(frame: AvatarFrame, heard: Double)] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    /// Polls in real time until `condition` holds, at most `seconds`.
    private func waitUntil(
        _ seconds: Double, _ what: String, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(Int(seconds))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// Lets the pump tick at the current fake position, so every picture due
    /// at that position has been handed out before the timeline moves again.
    private func settleDriven() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

    /// With a player as the clock, a reply whose frames are drawn slow
    /// (the timeline runs 1.5 times too fast for 2 s of reply) and then
    /// stall outright (one 500 ms jump) never has silence inserted inside
    /// it: every frame's sound is scheduled back to back with the previous
    /// frame's, the reply's start never moves, and a picture that would
    /// show more than 80 ms after its sound is dropped instead of shown,
    /// so the pictures are back within 80 ms of the sound once the stall
    /// is absorbed (drawn ahead) or skipped over.
    func testDrivenPlayoutInsertsNoSilenceWhenFramesRunLate() async throws {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let output = FakeDrivenOutput()
        await engine.attachOutput(output)
        let frames = await engine.frames()
        let log = DrivenFrameLog()
        let collector = Task {
            for await frame in frames where frame.audioTime != nil {
                log.append(frame, heard: output.heard)
            }
        }
        let folder = try Fixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tone = try Fixtures.writeTone(seconds: 6, rate: 16_000, into: folder)
        let fed = try AudioFileReader.read(tone, sampleRate: 16_000).samples
        await engine.feed(fed, sampleRate: 16_000)
        await engine.flushTail()

        // The reply takes its place and the pump draws ahead into its buffer.
        try await waitUntil(15, "the first scheduled frame") {
            !output.scheduledIntervals.isEmpty
        }
        try await settleDriven()

        // Slow draw: the timeline runs 1.5 times the reply's pace (60 ms
        // per 40 ms frame) until about 2 s of the reply has been drawn.
        for _ in 0..<34 {
            let before = output.scheduledIntervals.count
            output.advance(seconds: 0.06)
            try await waitUntil(10, "a frame scheduled in the slow phase") {
                output.scheduledIntervals.count > before
            }
            try await settleDriven()
        }

        // One 500 ms stall: the player's timeline runs on 500 ms past the
        // end of all scheduled sound with no new frame drawn, so the next
        // frames drawn are late by at least that much however full the
        // draw-ahead buffer was.
        let stallTarget = output.scheduledThroughSeconds + 0.5
        output.advance(seconds: stallTarget - output.positionSeconds)
        let stallHeard = output.heard
        try await settleDriven()

        // Back to the reply's pace until the reply's last frame is shown.
        var steps = 0
        while steps < 400 {
            steps += 1
            output.advance(seconds: 0.04)
            try await settleDriven()
            if log.snapshot.contains(where: { $0.frame.endsReply }) { break }
        }
        let intervals = output.scheduledIntervals
        let shown = log.snapshot
        await engine.shutdown()
        collector.cancel()

        XCTAssertGreaterThanOrEqual(intervals.count, 150, "scheduled frames: \(intervals.count)")
        XCTAssertTrue(
            shown.contains { $0.frame.endsReply }, "the reply's last frame was never shown")

        // Zero added silent samples inside the reply, and the reply's start
        // never moved: the first sound starts one lead after the player
        // position at which the reply was anchored, and every later sound
        // starts where the previous one ended.
        XCTAssertEqual(intervals.first?.start ?? -1, 960, accuracy: 0.5)
        for (previous, next) in zip(intervals, intervals.dropFirst()) {
            XCTAssertEqual(
                next.start - previous.end, 0, accuracy: 0.5,
                "silence inserted between scheduled frames at \(previous.end)")
        }

        // No picture is shown more than 80 ms after the player's heard
        // position reached its sound (the closing frame is exempt: it ends
        // the reply), and at least one ordinary picture is back in step
        // after the stall jump.
        let afterStall = shown.filter { $0.heard >= stallHeard }
        for entry in afterStall where !entry.frame.endsReply {
            let time = try XCTUnwrap(entry.frame.playoutTime)
            let lag = (entry.heard - time.sample) / time.rate
            XCTAssertLessThanOrEqual(
                lag, 0.0805, "a picture shown \(lag * 1000) ms after its sound, after the stall")
        }
        XCTAssertTrue(
            afterStall.contains { !$0.frame.endsReply },
            "no ordinary picture was shown after the stall")
        // The stall forced late pictures: some scheduled sounds' pictures
        // were dropped rather than shown late, while every sound scheduled.
        let shownOrdinary = shown.filter { !$0.frame.endsReply }.count
        XCTAssertLessThan(
            shownOrdinary, intervals.count - 1,
            "late pictures were shown instead of dropped (shown \(shownOrdinary), scheduled \(intervals.count))")
    }
}
