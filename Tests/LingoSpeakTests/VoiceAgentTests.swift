#if os(macOS)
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
        do {
            try await agent.start(input: .wavFile(Fixtures.speech))
        } catch LingoSpeakError.notFound(let message) {
            await engine.shutdown()
            throw XCTSkip("the default voice models are not installed: \(message)")
        }
        let running = await agent.isRunning
        XCTAssertTrue(running)
        let playoutOutput = await agent.playoutOutput
        let output = try XCTUnwrap(playoutOutput)
        // Records the reply's frames as they are shown, up to its last one, and how far the
        // player is from each frame's sound at that moment.
        let recorder = Fixtures.recordReply(await engine.frames(), output: output)

        // Read until the reply has been spoken and its turn is over, or 90 s.
        let conversation = await Fixtures.collect(events, timeout: .seconds(90)) { event in
            if case .timeline = event { return true }
            return false
        }.map(\.element)
        // The turn can be over by the agent's clock before the avatar has shown the whole reply;
        // wait for its last frame, for at most 30 s.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(30))
            recorder.cancel()
        }
        let replyFrames = await recorder.value
        watchdog.cancel()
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
        // The reply was drawn on the avatar's frames, each with its 40 ms of speech, and each
        // shown when the player was heard reaching its sound.
        XCTAssertGreaterThan(stats.repliesStarted, 0, "the reply never reached the avatar")
        XCTAssertGreaterThan(replyFrames.count, 10, "too few reply frames: \(replyFrames.count)")
        for frame in replyFrames {
            XCTAssertEqual(frame.samples, Int(frame.rate) / 25)
        }
        Fixtures.checkSync(replyFrames, label: "voice agent, s01.wav", latency: output.presentationLatency)

        let timelines = conversation.compactMap { event -> TurnTimeline? in
            if case .timeline(let timeline) = event { return timeline }
            return nil
        }
        if let timeline = timelines.first {
            XCTAssertFalse(timeline.transcript.isEmpty)
            XCTAssertNotNil(timeline.speechEndMs)
        }
        let latency = timelines.first?.speechEndToFirstAudioMs.map { String(format: "%.0f ms", $0) }
        print(
            "AGENT heard \"\(transcript)\", replied \"\(reply)\", speech end to first audio: \(latency ?? "n/a")"
        )
    }
}
#endif
