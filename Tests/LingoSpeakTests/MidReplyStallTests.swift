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
final class MidReplyStallTests: XCTestCase {

    // MARK: - Integration (a real engine, a reply that is never flushed)

    /// Frames of one stream, stamped as they arrive.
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

    /// An engine with one second of audio fed and never flushed: the reply
    /// stays open, its drawn frames are shown, then the pump waits.
    private func feedOpenReply() async throws -> (AvatarEngine, FrameLog, EventLog) {
        let engine = try await Fixtures.openMaria(pacing: .realtime)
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
        return (engine, frameLog, eventLog)
    }

    /// Polls until at least three speech frames were shown (or 20 s pass).
    private func waitForSpeech(
        _ log: FrameLog
    ) async throws -> [(frame: AvatarFrame, at: ContinuousClock.Instant)] {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            let seen = log.snapshot
            if seen.filter({ $0.frame.audioTime != nil }).count >= 3 {
                return seen
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return log.snapshot
    }

    /// Frames after the first speech frame that belong to no reply: the
    /// counted-run-4 glitch when they appear inside a short stall, and the
    /// stall fade (then plain idle) when the producer has stopped for good.
    private func afterSpeech(
        _ seen: [(frame: AvatarFrame, at: ContinuousClock.Instant)]
    ) -> ArraySlice<(frame: AvatarFrame, at: ContinuousClock.Instant)> {
        guard let first = seen.firstIndex(where: { $0.frame.audioTime != nil }) else {
            return []
        }
        return seen[first...]
    }

    /// A short stall holds: no idle frame and no stall event inside the two
    /// second bound, measured from the last speech frame shown.
    func testShortStallHoldsWithoutIdle() async throws {
        let (engine, log, events) = try await feedOpenReply()
        _ = try await waitForSpeech(log)
        // Observe until 1.5 s after the last speech frame shown, well inside
        // the two second watchdog bound.
        while let lastSpeech = log.snapshot.last(where: { $0.frame.audioTime != nil }) {
            let until = lastSpeech.at + .milliseconds(1500)
            if ContinuousClock.now >= until { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let seenEvents = events.snapshot
        let seen = log.snapshot
        await engine.shutdown()

        let inside = afterSpeech(seen)
        XCTAssertGreaterThanOrEqual(
            inside.filter { $0.frame.audioTime != nil }.count, 3,
            "only \(inside.count) frames were shown inside the reply")
        let midReplyIdle = inside.filter { $0.frame.audioTime == nil && !$0.frame.endsReply }
        XCTAssertTrue(
            midReplyIdle.isEmpty,
            "\(midReplyIdle.count) idle frame(s) presented during a short stall")
        XCTAssertFalse(
            inside.contains { $0.frame.endsReply },
            "the reply ended without a flush")
        XCTAssertFalse(
            seenEvents.contains { $0.event == .stalled },
            "a stall event fired inside the short-stall bound")
    }

    /// A producer that stops for good mid-reply: within the two second bound
    /// the pump raises one stall event and fades the last speech picture to
    /// idle — blended steps, never a cut straight to rest — then plain idle.
    func testPermanentStopFadesToIdleWithinBound() async throws {
        let (engine, log, events) = try await feedOpenReply()
        _ = try await waitForSpeech(log)

        // Poll until the fade and plain idle frames accumulate, or six
        // seconds after the last speech frame pass.
        var inside: ArraySlice<(frame: AvatarFrame, at: ContinuousClock.Instant)> = []
        var idleAfterSpeech: [(frame: AvatarFrame, at: ContinuousClock.Instant)] = []
        while true {
            try await Task.sleep(for: .milliseconds(50))
            inside = afterSpeech(log.snapshot)
            idleAfterSpeech = inside.filter { $0.frame.audioTime == nil && !$0.frame.endsReply }
            guard let lastSpeech = inside.last(where: { $0.frame.audioTime != nil }) else {
                XCTFail("no speech frame was shown; shown: \(log.snapshot.map(\.frame.isIdle))")
                break
            }
            if idleAfterSpeech.count >= 8 { break }
            if ContinuousClock.now > lastSpeech.at + .seconds(6) { break }
        }
        let seenEvents = events.snapshot
        await engine.shutdown()

        let lastSpeech = try XCTUnwrap(inside.last { $0.frame.audioTime != nil })
        XCTAssertGreaterThanOrEqual(
            idleAfterSpeech.count, 8,
            "no fade to idle within the bound; idle frames after speech: \(idleAfterSpeech.count)")

        // The fade begins at the bound, not before it.
        let firstIdle = try XCTUnwrap(idleAfterSpeech.first)
        let fadeStart = firstIdle.at - lastSpeech.at
        XCTAssertGreaterThanOrEqual(
            fadeStart, .seconds(2) - .milliseconds(150),
            "idle began \(fadeStart) after the last speech frame, before the bound")
        XCTAssertLessThanOrEqual(
            fadeStart, .seconds(3), "idle began \(fadeStart) after the last speech frame")

        // Exactly one stall event for the episode, at the bound.
        let stalled = seenEvents.filter { $0.event == .stalled }
        XCTAssertEqual(stalled.count, 1, "stall events: \(seenEvents.map(\.event))")
        if let event = stalled.first {
            XCTAssertGreaterThanOrEqual(
                event.at - lastSpeech.at, .seconds(2) - .milliseconds(150))
            XCTAssertLessThanOrEqual(event.at - lastSpeech.at, .seconds(3))
        }

        // The first fade frame blends: nearer both pictures than they are to
        // each other, and equal to neither.
        let plainIdle = try XCTUnwrap(idleAfterSpeech.last)
        let speechToIdle = meanAbsDifference(lastSpeech.frame.pixelBuffer, plainIdle.frame.pixelBuffer)
        let speechToFade = meanAbsDifference(lastSpeech.frame.pixelBuffer, firstIdle.frame.pixelBuffer)
        let fadeToIdle = meanAbsDifference(firstIdle.frame.pixelBuffer, plainIdle.frame.pixelBuffer)
        XCTAssertGreaterThan(speechToIdle, 0, "speech and idle pictures do not differ")
        XCTAssertGreaterThan(speechToFade, 0, "the first fade frame is the last speech picture")
        XCTAssertLessThan(speechToFade, speechToIdle, "the first fade frame cut most of the way to rest")
        XCTAssertLessThan(fadeToIdle, speechToIdle, "the first fade frame is the plain idle picture")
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
                total += abs(
                    Double((baseA + offsetA + index).pointee)
                        - Double((baseB + offsetB + index).pointee))
            }
        }
        return total / Double(rowBytes * height)
    }

    // MARK: - Unit (the playout state machines)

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
    }
}
