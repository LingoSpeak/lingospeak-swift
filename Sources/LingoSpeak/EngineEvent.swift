import Foundation

/// Something an ``AvatarEngine`` reports, in the order it happened.
public enum EngineEvent: Sendable, Equatable {
    /// A reply's first frame was handed out. Its audio starts on the frame whose
    /// ``AvatarFrame/audioTime`` is 0.
    case replyStarted
    /// A reply's last frame (``AvatarFrame/endsReply``) was handed out.
    case replyEnded
    /// The metering service refused the session: no balance, a suspended account, or the
    /// concurrency limit.
    case meteringRefused
    /// An open reply has had no new sound for two seconds: its source stopped, or the
    /// network did. The avatar keeps moving with its mouth closed. Fires once per stall.
    case stalled
    /// The stall of ``stalled`` is over: sound arrived again, or the reply was flushed or
    /// interrupted.
    case resumed
    /// The engine failed and draws no more reply frames. The message is for logs.
    case failed(String)

    /// Reads an event from the runtime's JSON, or returns `nil` for an event this version does not
    /// know.
    init?(json: String) {
        guard let event = EventJSON(json) else { return nil }
        switch event.name {
        case "replystarted": self = .replyStarted
        case "replyended": self = .replyEnded
        case "meteringrefused": self = .meteringRefused
        case "stalled": self = .stalled
        case "resumed": self = .resumed
        case "failed", "error": self = .failed(event.string("message") ?? "the engine failed")
        default: return nil
        }
    }
}

/// An event as the runtime writes it: an object whose `event` (or `type`) names it, with the
/// event's fields beside it. A bare string, or an object with the name as its only key, is read too.
struct EventJSON {
    /// The event's name in lowercase with the underscores removed: `reply_started` is
    /// `replystarted`.
    let name: String
    /// The event's fields.
    let fields: [String: Any]

    init?(_ json: String) {
        guard
            let value = try? JSONSerialization.jsonObject(
                with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
        if let tag = value as? String {
            name = Self.normalize(tag)
            fields = [:]
            return
        }
        guard let object = value as? [String: Any] else { return nil }
        for key in ["event", "type", "kind"] {
            if let tag = object[key] as? String {
                name = Self.normalize(tag)
                fields = object
                return
            }
        }
        if object.count == 1, let (key, inner) = object.first {
            name = Self.normalize(key)
            fields = inner as? [String: Any] ?? [:]
            return
        }
        return nil
    }

    func string(_ key: String) -> String? {
        fields[key] as? String
    }

    func int(_ key: String) -> Int? {
        (fields[key] as? NSNumber)?.intValue
    }

    func double(_ key: String) -> Double? {
        (fields[key] as? NSNumber)?.doubleValue
    }

    /// Decodes the object under `key`, or the event's own fields when there is none.
    func decode<Value: Decodable>(_ type: Value.Type, nestedUnder key: String) -> Value? {
        let object = fields[key] as? [String: Any] ?? fields
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func normalize(_ name: String) -> String {
        name.lowercased().filter { $0 != "_" && $0 != "-" }
    }
}
