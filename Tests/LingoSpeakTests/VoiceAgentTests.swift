import XCTest

@testable import LingoSpeak

/// (d) A voice agent hears a spoken file and answers it, with the installed default models. The
/// microphone is never used.
final class VoiceAgentTests: XCTestCase {
    func testTheAgentAnswersASpokenFile() async throws {
        try Fixtures.require(Fixtures.speech, "The recorded sentence")
        let engine = try await Fixtures.openMaria(pacing: .realtime)
        let agent = VoiceAgent(avatar: engine)
        let events = await agent.events()
        let frames = await engine.frames()
        do {
            try await agent.start(input: .wavFile(Fixtures.speech))
        } catch LingoSpeakError.notFound(let message) {
            await engine.shutdown()
            throw XCTSkip("the default voice models are not installed: \(message)")
        }
        let running = await agent.isRunning
        XCTAssertTrue(running)

        // Read until the reply has been spoken and its turn is over, or 90 s.
        let conversation = await Fixtures.collect(events, timeout: .seconds(90)) { event in
            if case .timeline = event { return true }
            return false
        }.map(\.element)
        // The reply was drawn on the avatar's frames, with its audio.
        let replyFrames = await Fixtures.collect(frames, timeout: .seconds(1)).map(\.element)
            .filter { !$0.isIdle }
        let stats = await engine.stats
        await agent.stop()
        await engine.shutdown()

        let transcript = conversation.compactMap { event -> String? in
            if case .finalTranscript(_, let text) = event { return text }
            return nil
        }.joined(separator: " ")
        let reply = conversation.compactMap { event -> String? in
            if case .replyTextDelta(_, let text) = event { return text }
            return nil
        }.joined()
        XCTAssertTrue(
            transcript.lowercased().contains("tea"),
            "transcript: \(transcript); events: \(conversation)")
        XCTAssertFalse(
            reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "no reply text; events: \(conversation)")
        XCTAssertGreaterThan(stats.repliesStarted, 0, "the reply never reached the avatar")
        for frame in replyFrames {
            XCTAssertEqual(Int(frame.audio.frameLength), Int(frame.audioRate) / 25)
        }

        let timelines = conversation.compactMap { event -> TurnTimeline? in
            if case .timeline(let timeline) = event { return timeline }
            return nil
        }
        if let timeline = timelines.first {
            XCTAssertFalse(timeline.transcript.isEmpty)
            XCTAssertNotNil(timeline.speechEndMs)
        }
    }
}
