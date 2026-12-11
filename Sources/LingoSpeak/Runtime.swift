import Foundation
import LingoSpeakCore
import os

/// The status codes of the C library. The values are fixed by the C contract.
enum Status {
    static let ok: Int32 = 0
    static let badArgument: Int32 = -1
    static let notFound: Int32 = -2
    static let refused: Int32 = -3
    static let internalError: Int32 = -4
}

/// Loggers of the package.
enum Log {
    static let engine = Logger(subsystem: "ai.lingospeak.sdk", category: "engine")
    static let agent = Logger(subsystem: "ai.lingospeak.sdk", category: "agent")
    static let audio = Logger(subsystem: "ai.lingospeak.sdk", category: "audio")
    static let account = Logger(subsystem: "ai.lingospeak.sdk", category: "account")
}

/// Small helpers around the C calls.
enum Runtime {
    /// The message of this thread's last failed call, copied into Swift. Read it right after the
    /// call that failed, on the same thread, before any other `ls_` call.
    static func lastError() -> String {
        guard let message = ls_last_error() else { return "" }
        return String(cString: message)
    }

    /// Throws the error of a failed status, with this thread's last error message.
    static func check(_ status: Int32) throws {
        guard status != Status.ok else { return }
        throw LingoSpeakError(status: status, message: lastError())
    }

    /// Calls a function that hands back a string through `char **`, and takes ownership of it.
    ///
    /// The error message is copied before the string is freed, because every call clears it.
    static func takeString(
        _ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    ) throws -> String {
        var output: UnsafeMutablePointer<CChar>?
        let status = call(&output)
        if status != Status.ok {
            let error = LingoSpeakError(status: status, message: lastError())
            if let output { ls_string_free(output) }
            throw error
        }
        guard let output else {
            throw LingoSpeakError.internalFailure("the runtime returned no data")
        }
        defer { ls_string_free(output) }
        return String(cString: output)
    }

    /// What a poll for an event found.
    enum Polled {
        /// An event's JSON.
        case value(String)
        /// Nothing is waiting (`LS_NOT_FOUND`).
        case empty
        /// The call failed.
        case failure(LingoSpeakError)
    }

    /// Calls a poll function that hands back a string through `char **`, or `LS_NOT_FOUND` when
    /// nothing is waiting. Reads nothing more on the empty path, which is the common one.
    static func poll(
        _ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    ) -> Polled {
        var output: UnsafeMutablePointer<CChar>?
        let status = call(&output)
        switch status {
        case Status.ok:
            guard let output else { return .empty }
            defer { ls_string_free(output) }
            return .value(String(cString: output))
        case Status.notFound:
            if let output { ls_string_free(output) }
            return .empty
        default:
            let error = LingoSpeakError(status: status, message: lastError())
            if let output { ls_string_free(output) }
            return .failure(error)
        }
    }

    /// Calls `body` with a C string for `string`, or with `nil` when `string` is `nil`.
    static func withOptionalCString<Result>(
        _ string: String?, _ body: (UnsafePointer<CChar>?) throws -> Result
    ) rethrows -> Result {
        guard let string else { return try body(nil) }
        return try string.withCString { try body($0) }
    }

    /// Decodes the runtime's JSON.
    static func decode<Value: Decodable>(_ type: Value.Type, from json: String) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: Data(json.utf8))
        } catch {
            throw LingoSpeakError.internalFailure(
                "the runtime's JSON for \(type) could not be read: \(error)")
        }
    }

    /// Runs a call that blocks (network, disk, model loading) on a dispatch queue, so that it does
    /// not hold a thread of Swift's cooperative pool or the calling actor.
    static func runBlocking<Value: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ body: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: qos).async {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}

/// A C handle (`ls_engine *` or `ls_agent *`) with one owner at a time: the thread that made it,
/// then the actor that keeps it, then the queue that closes it. Only the owner calls the C library
/// with it, which is what makes moving it between threads safe.
struct OwnedHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}
