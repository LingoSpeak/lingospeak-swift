import Foundation
import os

/// One structured line per event on standard output, for the scripts that drive the demo.
///
/// Every line starts with `LINGOSPEAK-DEMO`, then the event name, then `key=value` fields:
///
///     LINGOSPEAK-DEMO transcript turn=1 text="I would like a cup of green tea."
///     LINGOSPEAK-DEMO frames total=412 speech=131 with_audio=131
///     LINGOSPEAK-DEMO timeline {"turn":1,...}
///
/// The writer is never handed the API key. As a second guard it removes anything shaped like a
/// credential or an authorization header before a line is written.
enum DemoLog {
    static let prefix = "LINGOSPEAK-DEMO"

    /// A field value and how it is written.
    enum Value: Sendable {
        /// A quoted string, with quotes, backslashes and line breaks escaped.
        case text(String)
        /// A bare word, such as `on`.
        case word(String)
        /// An integer.
        case int(Int)
        /// A number with a fixed count of decimals.
        case number(Double, decimals: Int)
        /// `true` or `false`.
        case bool(Bool)
    }

    /// Writes `prefix name key=value ...`.
    static func event(_ name: String, _ fields: KeyValuePairs<String, Value> = [:]) {
        var line = "\(prefix) \(name)"
        for (key, value) in fields {
            line += " \(key)=\(format(value))"
        }
        write(line)
    }

    /// Writes `prefix name {json}` on one line, with the keys sorted so that runs compare line by
    /// line.
    static func event(_ name: String, json value: some Encodable) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let json = String(data: data, encoding: .utf8)
        else {
            event("warning", ["message": .text("the \(name) event could not be written as JSON")])
            return
        }
        write("\(prefix) \(name) \(json)")
    }

    private static func format(_ value: Value) -> String {
        switch value {
        case .text(let text):
            return quote(text)
        case .word(let word):
            return word.isEmpty || word.contains(where: { $0.isWhitespace || $0 == "\"" })
                ? quote(word) : word
        case .int(let number):
            return String(number)
        case .number(let number, let decimals):
            guard number.isFinite else { return "null" }
            return String(format: "%.\(max(0, decimals))f", number)
        case .bool(let flag):
            return flag ? "true" : "false"
        }
    }

    private static func quote(_ text: String) -> String {
        var quoted = "\""
        for character in text.unicodeScalars {
            switch character {
            case "\"": quoted += "\\\""
            case "\\": quoted += "\\\\"
            case "\n": quoted += "\\n"
            case "\r": quoted += "\\r"
            case "\t": quoted += "\\t"
            default:
                if character.value < 0x20 {
                    quoted += String(format: "\\u%04x", character.value)
                } else {
                    quoted.unicodeScalars.append(character)
                }
            }
        }
        return quoted + "\""
    }

    private static let lock = OSAllocatedUnfairLock()

    /// Writes one line straight to file descriptor 1, so lines reach a redirected log at once
    /// instead of waiting in a stdio buffer.
    private static func write(_ line: String) {
        let data = Data((Redactor.redact(line) + "\n").utf8)
        lock.withLock {
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }
}

/// Removes credentials from text before it is logged or shown.
enum Redactor {
    private static let rules: [(NSRegularExpression, String)] = [
        // API keys (ls_...) and runtime tokens (lst_...).
        (#"\b(lst?_)[A-Za-z0-9]{16,}"#, "$1[redacted]"),
        // Authorization headers and bearer values, in any case.
        (#"(?i)\bbearer\s+[^\s"',;]+"#, "Bearer [redacted]"),
        (#"(?i)\b(authorization|x-api-key)\s*[:=]\s*[^\s"',;]+"#, "$1: [redacted]"),
    ].compactMap { pattern, template in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
    }

    /// `text` with every credential-shaped piece replaced by `[redacted]`.
    static func redact(_ text: String) -> String {
        var result = text
        for (expression, template) in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = expression.stringByReplacingMatches(
                in: result, range: range, withTemplate: template)
        }
        return result
    }
}
