import Foundation

/// An error from the LingoSpeak runtime.
///
/// Each case carries the runtime's message for the failed call, which explains what went wrong in
/// words meant for logs. Match on the case, not on the message.
public enum LingoSpeakError: Error, Sendable, Equatable {
    /// An argument was invalid: an empty or malformed value, an unknown option, or bad JSON.
    case invalidArgument(String)
    /// Something was not found: a missing file or folder, or an unknown avatar.
    case notFound(String)
    /// The service refused: no credential, a bad key, no balance, a plan that does not allow the
    /// call, a suspended account, or the concurrency limit.
    case refused(String)
    /// The network, the disk, a model or the engine failed.
    case internalFailure(String)

    /// The runtime's message for the failed call.
    public var message: String {
        switch self {
        case .invalidArgument(let message), .notFound(let message), .refused(let message),
            .internalFailure(let message):
            return message
        }
    }

    /// The C status code of this error: -1, -2, -3 or -4.
    public var status: Int32 {
        switch self {
        case .invalidArgument: return Status.badArgument
        case .notFound: return Status.notFound
        case .refused: return Status.refused
        case .internalFailure: return Status.internalError
        }
    }

    /// Maps a failed status from the C library to an error.
    ///
    /// - Parameters:
    ///   - status: The status a call returned. `-1` is an invalid argument, `-2` not found, `-3`
    ///     refused and `-4` an internal failure. Any other nonzero value is an internal failure too.
    ///   - message: The message of `ls_last_error()` for that call. When it is empty, a short
    ///     description of the status is used.
    init(status: Int32, message: String) {
        let text = message.isEmpty ? Self.describe(status) : message
        switch status {
        case Status.badArgument: self = .invalidArgument(text)
        case Status.notFound: self = .notFound(text)
        case Status.refused: self = .refused(text)
        case Status.internalError: self = .internalFailure(text)
        default: self = .internalFailure("status \(status): \(text)")
        }
    }

    private static func describe(_ status: Int32) -> String {
        switch status {
        case Status.badArgument: return "invalid argument"
        case Status.notFound: return "not found"
        case Status.refused: return "refused"
        default: return "internal failure"
        }
    }
}

extension LingoSpeakError: LocalizedError {
    /// The runtime's message for the failed call.
    public var errorDescription: String? { message }
}
