#if os(macOS)
import Foundation

/// Something that happened in a voice conversation, in the order it happened.
///
/// Times (`atMs`) are milliseconds on the agent's clock, which starts when the agent starts.
public enum VoiceEvent: Sendable, Equatable {
    /// The user started to speak. During a reply this is not yet a barge-in.
    case userSpeechStarted(atMs: Double)
    /// The user stopped speaking, and the utterance is over.
    case userSpeechEnded(atMs: Double)
    /// A transcript of what the user said so far. It can still change.
    case partialTranscript(turn: Int, text: String)
    /// The transcript of a finished user turn.
    case finalTranscript(turn: Int, text: String)
    /// A piece of the reply's text, as it is spoken.
    case replyTextDelta(turn: Int, text: String)
    /// The reply's first audio was handed over to be played.
    case replyAudioStarted(turn: Int, atMs: Double)
    /// The reply was spoken to the end.
    case replyEnded(turn: Int)
    /// The user spoke over the reply: the reply was cancelled and its sound stopped.
    case interrupted(turn: Int, atMs: Double)
    /// When each stage of a turn happened, once the turn is over.
    case timeline(TurnTimeline)
    /// A stage failed (`vad`, `stt`, `llm` or `tts`). The turn is dropped and the agent keeps
    /// listening. The message is for logs.
    case error(stage: String, message: String)

    /// Reads an event from the runtime's JSON, or returns `nil` for an event this version does not
    /// know.
    init?(json: String) {
        guard let event = EventJSON(json) else { return nil }
        let turn = event.int("turn") ?? 0
        let text = event.string("text") ?? ""
        let at = event.double("at_ms") ?? 0
        switch event.name {
        case "userspeechstarted": self = .userSpeechStarted(atMs: at)
        case "userspeechended": self = .userSpeechEnded(atMs: at)
        case "partialtranscript": self = .partialTranscript(turn: turn, text: text)
        case "finaltranscript": self = .finalTranscript(turn: turn, text: text)
        case "replytextdelta": self = .replyTextDelta(turn: turn, text: text)
        case "replyaudiostarted": self = .replyAudioStarted(turn: turn, atMs: at)
        case "replyended": self = .replyEnded(turn: turn)
        case "interrupted": self = .interrupted(turn: turn, atMs: at)
        case "timeline", "turntimeline":
            guard let timeline = event.decode(TurnTimeline.self, nestedUnder: "timeline") else {
                return nil
            }
            self = .timeline(timeline)
        case "error":
            self = .error(
                stage: event.string("stage") ?? "agent",
                message: event.string("message") ?? "a stage failed")
        default:
            return nil
        }
    }
}

/// When each stage of one turn happened, in milliseconds on the agent's clock.
///
/// A stage that did not happen in the turn is `nil`. The latency the agent is measured by is
/// ``speechEndToFirstAudioMs``.
public struct TurnTimeline: Sendable, Codable, Equatable {
    /// The turn.
    public var turn: Int
    /// The user's speech started.
    public var speechStartMs: Double?
    /// The user's last voiced sound ended: the speech end that latency is measured from.
    public var speechEndMs: Double?
    /// The silence reached the pause time, and the agent started on a reply early.
    public var pauseMs: Double?
    /// The silence reached the endpoint, and the turn was committed.
    public var endpointMs: Double?
    /// The transcription started.
    public var sttStartMs: Double?
    /// The transcription came back.
    public var sttDoneMs: Double?
    /// The language model started on the transcript.
    public var llmStartMs: Double?
    /// The language model's first token.
    public var llmFirstTokenMs: Double?
    /// The first piece of the reply was handed to the voice.
    public var firstPieceMs: Double?
    /// The voice's first audio came back.
    public var ttsFirstAudioMs: Double?
    /// The reply's first audio was handed over to be played.
    public var audioStartMs: Double?
    /// Whether the reply was started before the endpoint.
    public var speculated: Bool
    /// Whether that early start was kept, because the user did not speak again.
    public var speculationKept: Bool
    /// Whether the user interrupted the reply.
    public var interrupted: Bool
    /// What the user said.
    public var transcript: String
    /// The reply's text.
    public var reply: String

    /// Milliseconds from the end of the user's speech to the reply's first audio, or `nil` when the
    /// turn had no reply audio.
    public var speechEndToFirstAudioMs: Double? {
        guard let audioStartMs, let speechEndMs else { return nil }
        return audioStartMs - speechEndMs
    }

    enum CodingKeys: String, CodingKey {
        case turn, speculated, interrupted, transcript, reply
        case speechStartMs = "speech_start_ms"
        case speechEndMs = "speech_end_ms"
        case pauseMs = "pause_ms"
        case endpointMs = "endpoint_ms"
        case sttStartMs = "stt_start_ms"
        case sttDoneMs = "stt_done_ms"
        case llmStartMs = "llm_start_ms"
        case llmFirstTokenMs = "llm_first_token_ms"
        case firstPieceMs = "first_piece_ms"
        case ttsFirstAudioMs = "tts_first_audio_ms"
        case audioStartMs = "audio_start_ms"
        case speculationKept = "speculation_kept"
    }

    /// Reads a timeline from the runtime's JSON. Missing flags are false and missing texts empty.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        turn = try container.decode(Int.self, forKey: .turn)
        speechStartMs = try container.decodeIfPresent(Double.self, forKey: .speechStartMs)
        speechEndMs = try container.decodeIfPresent(Double.self, forKey: .speechEndMs)
        pauseMs = try container.decodeIfPresent(Double.self, forKey: .pauseMs)
        endpointMs = try container.decodeIfPresent(Double.self, forKey: .endpointMs)
        sttStartMs = try container.decodeIfPresent(Double.self, forKey: .sttStartMs)
        sttDoneMs = try container.decodeIfPresent(Double.self, forKey: .sttDoneMs)
        llmStartMs = try container.decodeIfPresent(Double.self, forKey: .llmStartMs)
        llmFirstTokenMs = try container.decodeIfPresent(Double.self, forKey: .llmFirstTokenMs)
        firstPieceMs = try container.decodeIfPresent(Double.self, forKey: .firstPieceMs)
        ttsFirstAudioMs = try container.decodeIfPresent(Double.self, forKey: .ttsFirstAudioMs)
        audioStartMs = try container.decodeIfPresent(Double.self, forKey: .audioStartMs)
        speculated = try container.decodeIfPresent(Bool.self, forKey: .speculated) ?? false
        speculationKept =
            try container.decodeIfPresent(Bool.self, forKey: .speculationKept) ?? false
        interrupted = try container.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
        transcript = try container.decodeIfPresent(String.self, forKey: .transcript) ?? ""
        reply = try container.decodeIfPresent(String.self, forKey: .reply) ?? ""
    }
}
#endif
