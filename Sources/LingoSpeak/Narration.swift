#if os(macOS)
import Foundation
import LingoSpeakCore

/// A voice that speaks a text whole, with the time of every word.
///
/// Open a narration on a voice folder — the folder that holds the voice's model,
/// its voices, its symbols and its pronouncing dictionary — with the name of one
/// voice in it. Then `speak` a text: the sound comes back exactly as the voice
/// made it, with nothing trimmed and no silence shortened, and every word that
/// has a sound carries where it begins and ends in that sound, in samples.
///
/// ```swift
/// let narration = try await Narration.open(folder: voiceFolder, voice: "af_heart")
/// let speech = try await narration.speak("Fetch the file today.", speed: 0.8)
/// for word in speech.words {
///     print(word.startSample, word.endSample)   // this word's place in speech.samples
/// }
/// await narration.close()
/// ```
///
/// The text is made speakable first: numbers, dates and signs are read as the
/// words for them, so `spokenText` in the result is the text as spoken, which
/// may differ from the text given. Word ranges count graphemes of `spokenText`.
/// A word no rule could sound (one with no Latin letters) is left out of
/// `words`; the other words' times still join up around it. The same text at
/// the same speed gives the same sound.
///
/// One call at a time speaks: a second `speak` waits for the first. Cancelling
/// the calling task stops the speech at its next piece border — a long text is
/// spoken in pieces, each a short piece of work — and `speak` throws
/// `CancellationError`. `close()` frees the voice and its memory; a narration
/// that is simply let go frees it when it goes.
///
/// Nothing is fetched from the network: the folder is read as it stands, and
/// opening it loads the voice, which takes a moment.
public actor Narration {
    /// One word of the spoken text, with its place in the sound.
    public struct Word: Sendable, Equatable {
        /// The word's range in ``Speech/spokenText``, counted in graphemes.
        /// Following punctuation is not part of the word.
        public var range: Range<Int>
        /// Where the word starts in ``Speech/samples``.
        public var startSample: Int
        /// Where the word ends: after its own sounds, before the pause that
        /// follows it.
        public var endSample: Int

        public init(range: Range<Int>, startSample: Int, endSample: Int) {
            self.range = range
            self.startSample = startSample
            self.endSample = endSample
        }
    }

    /// One text spoken: the sound, the text as spoken, and every word's place
    /// in both.
    public struct Speech: Sendable, Equatable {
        /// Mono samples at ``sampleRate``, exactly as the voice made them.
        public var samples: [Float]
        /// The samples' rate in hertz.
        public var sampleRate: Int
        /// The text as spoken: what was actually pronounced, word by word.
        /// When the text given was already in spoken form this is that text;
        /// figures given as figures appear here as the words said for them.
        public var spokenText: String
        /// The words that have a sound, in order.
        public var words: [Word]

        public init(samples: [Float], sampleRate: Int, spokenText: String, words: [Word]) {
            self.samples = samples
            self.sampleRate = sampleRate
            self.spokenText = spokenText
            self.words = words
        }
    }

    /// The loaded voice and the locks that keep its calls one at a time.
    private let gate = Gate()
    /// Whether ``close()`` has run: a closed narration speaks no more.
    private var closed = false

    private init() {}

    deinit {
        gate.closeNow()
    }

    /// Opens the voice named `voice` from the folder at `folder`.
    ///
    /// - Parameters:
    ///   - folder: The voice folder: model, voices, symbols, dictionary and
    ///     lexicon, as the file names stand in it.
    ///   - voice: The voice's name in the folder's voice table.
    ///   - threads: The voice's working threads. 0 (the default) takes the
    ///     runtime's share — the machine's performance cores minus two, clamped
    ///     to 1…8 — never more than the machine leaves free.
    /// - Throws: ``LingoSpeakError/invalidArgument(_:)`` for an empty voice
    ///   name, ``LingoSpeakError/notFound(_:)`` when a file is missing from
    ///   the folder, and ``LingoSpeakError/internalFailure(_:)`` when the
    ///   voice cannot be loaded.
    public static func open(folder: URL, voice: String, threads: Int = 0) async throws -> Narration {
        guard !voice.isEmpty else {
            throw LingoSpeakError.invalidArgument("a narration needs a voice name")
        }
        let folderPath = folder.path(percentEncoded: false)
        let handle = try await Runtime.runBlocking {
            var pointer: OpaquePointer?
            try Runtime.check(
                ls_narration_open(folderPath, voice, UInt32(clamping: threads), &pointer))
            guard let pointer else {
                throw LingoSpeakError.internalFailure("the runtime opened no narration voice")
            }
            return OwnedHandle(pointer: pointer)
        }
        let narration = Narration()
        narration.gate.setHandle(handle.pointer)
        return narration
    }

    /// Speaks `text` at `speed` (1 is normal; below 1 slower).
    ///
    /// The sound is the voice's exactly as made. Texts longer than one run of
    /// the voice are spoken in pieces at word borders and joined as they came,
    /// so a long line still gives every word's time.
    ///
    /// - Throws: ``LingoSpeakError/invalidArgument(_:)`` for a speed that is
    ///   not positive, for text with nothing to say, or after ``close()``;
    ///   ``LingoSpeakError/internalFailure(_:)`` when the voice fails; and
    ///   `CancellationError` when the calling task is cancelled, within one
    ///   short piece of work.
    public func speak(_ text: String, speed: Double = 1) async throws -> Speech {
        guard !closed else {
            throw LingoSpeakError.invalidArgument("the narration is closed")
        }
        guard speed.isFinite, speed > 0 else {
            throw LingoSpeakError.invalidArgument("speed must be positive, got \(speed)")
        }
        guard !text.isEmpty else {
            throw LingoSpeakError.invalidArgument("a narration needs text to say")
        }
        let gate = self.gate
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await Runtime.runBlocking {
                if flag.isSet { throw CancellationError() }
                gate.speechLock.lock()
                defer { gate.speechLock.unlock() }
                guard let handle = gate.currentHandle() else {
                    throw LingoSpeakError.invalidArgument("the narration is closed")
                }
                var result = ls_narration_result()
                var spokenPointer: UnsafeMutablePointer<CChar>?
                let status = ls_narration_speak(handle, text, Float(speed), &result, &spokenPointer)
                if status != Status.ok {
                    if let spokenPointer { ls_string_free(spokenPointer) }
                    if flag.isSet { throw CancellationError() }
                    try Runtime.check(status)
                }
                guard let spokenPointer else {
                    throw LingoSpeakError.internalFailure("the runtime returned no spoken text")
                }
                defer { ls_string_free(spokenPointer) }
                let spokenText = String(cString: spokenPointer)
                let samples = result.count > 0
                    ? Array(UnsafeBufferPointer(start: result.samples, count: result.count))
                    : []
                var words: [Word] = []
                if result.word_count > 0, let wordPointer = result.words {
                    let raw = UnsafeBufferPointer(start: wordPointer, count: result.word_count)
                    words = raw.map { word in
                        Word(
                            range: Self.graphemeRange(
                                scalarRange: word.range_start..<word.range_end,
                                in: spokenText),
                            startSample: Int(word.start_sample),
                            endSample: Int(word.end_sample))
                    }
                }
                return Speech(
                    samples: samples,
                    sampleRate: Int(result.sample_rate),
                    spokenText: spokenText,
                    words: words)
            }
        } onCancel: {
            flag.set()
            gate.cancel()
        }
    }

    /// Frees the voice: the model session and its tables are dropped and the
    /// memory returns to the process. A speech in flight is cancelled first,
    /// and this waits for it to stop. Closing twice does nothing.
    public func close() async {
        guard !closed else { return }
        closed = true
        let gate = self.gate
        await Runtime.runBlocking { gate.closeNow() }
    }

    /// A range counted in Unicode scalars (the runtime's counting) as a range
    /// counted in graphemes of the same text. A scalar range that begins or
    /// ends inside a grapheme widens to that grapheme; the runtime's word
    /// borders stand at word borders, so this is only a safety net.
    static func graphemeRange(scalarRange: Range<Int>, in text: String) -> Range<Int> {
        var boundaries = [0]
        for character in text {
            boundaries.append(boundaries[boundaries.count - 1] + character.unicodeScalars.count)
        }
        func grapheme(atScalar scalar: Int, roundsUp: Bool) -> Int {
            if scalar <= 0 { return 0 }
            if scalar >= boundaries[boundaries.count - 1] { return boundaries.count - 1 }
            for index in boundaries.indices where boundaries[index] == scalar {
                return index
            }
            // Inside a grapheme: a start takes that grapheme, an end takes the
            // grapheme after it.
            for index in boundaries.indices.dropLast() where boundaries[index] < scalar {
                if boundaries[index + 1] > scalar {
                    return roundsUp ? index + 1 : index
                }
            }
            return boundaries.count - 1
        }
        let start = grapheme(atScalar: scalarRange.lowerBound, roundsUp: false)
        let end = grapheme(atScalar: scalarRange.upperBound, roundsUp: true)
        return start..<end
    }
}

/// The loaded voice behind a pointer, with the locks of a narration: one lock
/// the speech holds while it runs (so close waits for it, and a second speech
/// waits behind it), and a short one for the pointer itself (so cancelling
/// never waits on either lock for long).
private final class Gate: @unchecked Sendable {
    let speechLock = NSLock()
    private let handleLock = NSLock()
    private var handle: OpaquePointer?

    func setHandle(_ pointer: OpaquePointer) {
        handleLock.lock()
        handle = pointer
        handleLock.unlock()
    }

    func currentHandle() -> OpaquePointer? {
        handleLock.lock()
        defer { handleLock.unlock() }
        return handle
    }

    /// Asks the speech in flight to stop at its next piece border. Sets a flag
    /// in the runtime only; never waits.
    func cancel() {
        guard let handle = currentHandle() else { return }
        ls_narration_cancel(handle)
    }

    /// Cancels any speech, waits for it to stop, then frees the voice.
    func closeNow() {
        cancel()
        speechLock.lock()
        defer { speechLock.unlock() }
        handleLock.lock()
        let pointer = handle
        handle = nil
        handleLock.unlock()
        if let pointer {
            ls_narration_close(pointer)
        }
    }
}

/// A cancellation flag a task's handler sets and a blocking call reads.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
#endif
