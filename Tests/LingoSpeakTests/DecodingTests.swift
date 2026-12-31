import XCTest

@testable import LingoSpeak

/// The runtime's JSON for events, timelines, stats and the agent's settings.
final class DecodingTests: XCTestCase {
    func testEngineEvents() {
        XCTAssertEqual(EngineEvent(json: #"{"event":"reply_started"}"#), .replyStarted)
        XCTAssertEqual(EngineEvent(json: #"{"event":"reply_ended"}"#), .replyEnded)
        XCTAssertEqual(EngineEvent(json: #"{"event":"metering_refused"}"#), .meteringRefused)
        XCTAssertEqual(
            EngineEvent(json: #"{"event":"failed","message":"no model"}"#), .failed("no model"))
        XCTAssertNil(EngineEvent(json: #"{"event":"something_new"}"#))
        XCTAssertNil(EngineEvent(json: "not json"))
    }

    #if os(macOS)
    func testVoiceEvents() {
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"user_speech_started","at_ms":560.5}"#),
            .userSpeechStarted(atMs: 560.5))
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"user_speech_ended","at_ms":3700}"#),
            .userSpeechEnded(atMs: 3700))
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"partial_transcript","turn":1,"text":"I would"}"#),
            .partialTranscript(turn: 1, text: "I would"))
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"final_transcript","turn":1,"text":"Tea, please."}"#),
            .finalTranscript(turn: 1, text: "Tea, please."))
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"reply_text_delta","turn":1,"text":"Sure,"}"#),
            .replyTextDelta(turn: 1, text: "Sure,"))
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"reply_audio_started","turn":1,"at_ms":4100}"#),
            .replyAudioStarted(turn: 1, atMs: 4100))
        XCTAssertEqual(VoiceEvent(json: #"{"event":"reply_ended","turn":1}"#), .replyEnded(turn: 1))
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"interrupted","turn":2,"at_ms":9000}"#),
            .interrupted(turn: 2, atMs: 9000))
        XCTAssertEqual(
            VoiceEvent(json: #"{"event":"error","stage":"tts","message":"no voice"}"#),
            .error(stage: "tts", message: "no voice"))
        XCTAssertNil(VoiceEvent(json: #"{"event":"something_new","turn":1}"#))
    }
    #endif

    #if os(macOS)
    func testTimelineEvent() throws {
        let json = #"""
            {"event":"turn_timeline","turn":3,"speech_start_ms":560,"speech_end_ms":3343,
             "pause_ms":3573,"endpoint_ms":3773,"stt_start_ms":3589,"stt_done_ms":3672,
             "llm_start_ms":3673,"llm_first_token_ms":3713,"first_piece_ms":3734,
             "tts_first_audio_ms":3897,"audio_start_ms":3897,"speech_end_to_first_audio_ms":554,
             "speculated":true,
             "speculation_kept":true,"interrupted":false,
             "transcript":"I would like a cup of green tea with milk, please.",
             "reply":"Green tea with milk sounds lovely."}
            """#
        guard case .timeline(let timeline) = try XCTUnwrap(VoiceEvent(json: json)) else {
            return XCTFail("not a timeline")
        }
        XCTAssertEqual(timeline.turn, 3)
        XCTAssertEqual(timeline.speechStartMs, 560)
        XCTAssertEqual(timeline.speechEndMs, 3343)
        XCTAssertEqual(timeline.pauseMs, 3573)
        XCTAssertEqual(timeline.endpointMs, 3773)
        XCTAssertEqual(timeline.sttStartMs, 3589)
        XCTAssertEqual(timeline.sttDoneMs, 3672)
        XCTAssertEqual(timeline.llmStartMs, 3673)
        XCTAssertEqual(timeline.llmFirstTokenMs, 3713)
        XCTAssertEqual(timeline.firstPieceMs, 3734)
        XCTAssertEqual(timeline.ttsFirstAudioMs, 3897)
        XCTAssertEqual(timeline.audioStartMs, 3897)
        XCTAssertTrue(timeline.speculated)
        XCTAssertTrue(timeline.speculationKept)
        XCTAssertFalse(timeline.interrupted)
        XCTAssertEqual(timeline.reply, "Green tea with milk sounds lovely.")
        XCTAssertEqual(timeline.speechEndToFirstAudioMs, 554)

        // A timeline written back to JSON reads the same.
        let encoded = try JSONEncoder().encode(timeline)
        XCTAssertEqual(try JSONDecoder().decode(TurnTimeline.self, from: encoded), timeline)
    }
    #endif

    #if os(macOS)
    func testTimelineNestedUnderItsEvent() throws {
        let json = #"{"event":"timeline","timeline":{"turn":1,"speech_end_ms":10,"audio_start_ms":15}}"#
        guard case .timeline(let timeline) = try XCTUnwrap(VoiceEvent(json: json)) else {
            return XCTFail("not a timeline")
        }
        XCTAssertEqual(timeline.turn, 1)
        XCTAssertEqual(timeline.speechEndToFirstAudioMs, 5)
        XCTAssertFalse(timeline.speculated)
        XCTAssertEqual(timeline.transcript, "")
    }
    #endif

    func testEngineStats() throws {
        let json = #"""
            {"ready":true,"failed":null,"frames_queued":2,"frames_rendered":120,"frames_pulled":118,
             "idle_frames":40,"frames_skipped":1,"frames_discarded":3,"repeated_pictures":7,"replies_started":2,
             "audio_seconds":4.4,"first_frame_ms":5.2,"load_ms":47.0,"warm_up_ms":220.5,
             "encoder":{"count":120,"p50":4.3,"p95":4.9,"p99":5.1,"mean":4.4,"max":6.0},
             "visual":{"count":120,"p50":1.2,"p95":1.3,"p99":1.4,"mean":1.2,"max":1.5},
             "compose":{"count":120,"p50":1.6,"p95":1.6,"p99":1.7,"mean":1.6,"max":1.9},
             "total":{"count":120,"p50":7.1,"p95":7.5,"p99":7.6,"mean":7.2,"max":8.0},
             "plans":[{"stage":"visual","placements":[
                {"device":"MLNeuralEngineComputeDevice","operations":235}]}],
             "compute":{"encoder":"cpu","visual":"ane"},"pacing":"realtime"}
            """#
        let stats = try Runtime.decode(EngineStats.self, from: json)
        XCTAssertTrue(stats.ready)
        XCTAssertNil(stats.failed)
        XCTAssertEqual(stats.framesQueued, 2)
        XCTAssertEqual(stats.framesRendered, 120)
        XCTAssertEqual(stats.framesPulled, 118)
        XCTAssertEqual(stats.idleFrames, 40)
        XCTAssertEqual(stats.framesSkipped, 1)
        XCTAssertEqual(stats.framesDiscarded, 3)
        XCTAssertEqual(stats.repeatedPictures, 7)
        XCTAssertEqual(stats.repliesStarted, 2)
        XCTAssertEqual(stats.audioSeconds, 4.4)
        XCTAssertEqual(stats.firstFrameMs, 5.2)
        XCTAssertEqual(stats.loadMs, 47)
        XCTAssertEqual(stats.warmUpMs, 220.5)
        XCTAssertEqual(stats.encoder.p50, 4.3)
        XCTAssertEqual(stats.total.max, 8)
        XCTAssertEqual(stats.visual.count, 120)
        XCTAssertEqual(
            stats.plans,
            [
                ComputePlan(
                    stage: "visual",
                    placements: [.init(device: "MLNeuralEngineComputeDevice", operations: 235)])
            ])
        XCTAssertEqual(stats.compute, ["encoder": "cpu", "visual": "ane"])
        XCTAssertEqual(stats.pacing, "realtime")

        let encoded = try JSONEncoder().encode(stats)
        XCTAssertEqual(try JSONDecoder().decode(EngineStats.self, from: encoded), stats)
    }

    /// The runtime reports no repeated-picture figure yet: without the key the count is 0,
    /// and the wrapper fills in its own count on `AvatarEngine.stats`.
    func testEngineStatsWithoutRepeatedPicturesReadsZero() throws {
        let stats = try Runtime.decode(EngineStats.self, from: "{}")
        XCTAssertEqual(stats.repeatedPictures, 0)
        XCTAssertEqual(EngineStats().repeatedPictures, 0)
    }

    #if os(macOS)
    func testAgentConfigJSON() throws {
        let config = VoiceAgent.Config(
            stack: .light, persona: "Be brief.", voice: "voice_1",
            modelsDirectory: URL(fileURLWithPath: "/tmp/models"), pauseMilliseconds: 250,
            endpointMilliseconds: 500, bargeInMilliseconds: 300, maxReplyTokens: 64)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try config.json().utf8)) as? [String: Any])
        XCTAssertEqual(object["stack"] as? String, "light")
        XCTAssertEqual(object["persona"] as? String, "Be brief.")
        XCTAssertEqual(object["voice"] as? String, "voice_1")
        XCTAssertEqual(object["models_root"] as? String, "/tmp/models")
        XCTAssertEqual(object["pause_ms"] as? Int, 250)
        XCTAssertEqual(object["endpoint_ms"] as? Int, 500)
        XCTAssertEqual(object["barge_in_ms"] as? Int, 300)
        XCTAssertEqual(object["max_reply_tokens"] as? Int, 64)
        XCTAssertEqual(object["language"] as? String, "en")

        let defaults = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try VoiceAgent.Config().json().utf8))
                as? [String: Any])
        XCTAssertEqual(defaults["stack"] as? String, "default")
        XCTAssertEqual(defaults["persona"] as? String, VoiceAgent.Config.defaultPersona)
        XCTAssertNil(defaults["voice"])
        XCTAssertNil(defaults["pause_ms"])
    }
    #endif

    func testAvatarBuildResourcesMatchTheLibraryListing() throws {
        // Maria's build as a library listing gives it, encoder included.
        let json = #"""
            [{"id":"maria","name":"Maria","preview_url":null,
              "engines":[{"engine":"lingospeak","platform":"macos","version":"1",
                "size_bytes":1234567,
                "sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "resources":[{"id":"lingospeak-encoder","version":"1",
                  "sha256":"1deab2f5afd5e755a460fea9e4db1013ceb7a25252f16615f36f63ad9ab834c6",
                  "size_bytes":13544599}]}]}]
            """#
        let avatars = try Runtime.decode([AvatarSummary].self, from: json)
        let build = try XCTUnwrap(avatars.first?.engines.first)
        XCTAssertEqual(build.engine, "lingospeak")
        XCTAssertEqual(build.resources.count, 1)
        let resource = try XCTUnwrap(build.resources.first)
        XCTAssertEqual(resource.id, "lingospeak-encoder")
        XCTAssertEqual(resource.version, "1")
        XCTAssertEqual(
            resource.sha256, "1deab2f5afd5e755a460fea9e4db1013ceb7a25252f16615f36f63ad9ab834c6")
        XCTAssertEqual(resource.sizeBytes, 13_544_599)

        // A build the listing gives no resources still reads, with none.
        let bare = #"""
            [{"id":"maria","name":"Maria","preview_url":null,
              "engines":[{"engine":"lingospeak","platform":"macos","version":"1",
                "size_bytes":1234567,
                "sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}]
            """#
        let without = try Runtime.decode([AvatarSummary].self, from: bare)
        XCTAssertEqual(without.first?.engines.first?.resources, [])
    }
}
