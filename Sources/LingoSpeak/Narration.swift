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
/// let narration = try await Narration.open(folder: voiceFolder, voice: "warm")
/// let speech = try await narration.speak("Fetch the file today.", speed: 0.8)
/// for word in speech.words {
///     print(word.startSample, word.endSample)   // this word's place in speech.samples
/// }
/// await narration.close()
/// ```
///
/// The text is spoken exactly as given: this voice does not rewrite it, so it
/// should be in the form to be spoken — numbers and signs as words,
/// initialisms spelled letter by letter. Word ranges count graphemes of the
/// text given. A word no rule could sound (one with no Latin letters) is left
/// out of `words`; the other words' times still join up around it. The same
/// text at the same speed gives the same lengths and word times; the sound
/// itself carries the voice's breath noise, which varies between runs.
/// A whole line is one run of
/// the voice while it fits; only a longer line is divided, at an end mark,
/// else a comma, else the space nearest the middle.
///
/// One call at a time speaks: a second `speak` waits for the first. Cancelling
/// the calling task terminates the run in flight — it ends at the runtime's
/// next check, and at the very latest when the run ends by itself (well under
/// a second for one line) — and `speak` throws `CancellationError`. `close()`
/// frees the voice and its memory; a narration that is simply let go frees it
/// when it goes.
///
/// Nothing is fetched from the network: the folder is read as it stands, and
/// opening it loads the voice, which takes a moment.
public actor Narration {
    /// One word of the spoken text, with its place in the sound.
    public struct Word: Sendable, Equatable {
        /// The word's range in ``Speech/text``, counted in graphemes.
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
        /// The text as given, whose words `words` range over. It is spoken
        /// exactly as given; this type does not rewrite it.
        public var text: String
        /// The words that have a sound, in order.
        public var words: [Word]
        /// The words given that have no sound (no Latin letters a rule could
        /// sound), as written, in order. They are not in `words`.
        public var unspoken: [String]

        public init(samples: [Float], sampleRate: Int, text: String, words: [Word],
            unspoken: [String] = [])
        {
            self.samples = samples
            self.sampleRate = sampleRate
            self.text = text
            self.words = words
            self.unspoken = unspoken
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
    ///   - threads: The voice's working threads, 0…64. 0 (the default) takes the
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
        guard (0...64).contains(threads) else {
            throw LingoSpeakError.invalidArgument(
                "threads must be between 0 and 64, got \(threads)")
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

    /// Speaks `text` exactly as given at `speed` (1 is normal; below 1 slower).
    /// Give it in spoken form: words, not figures — the voice does not rewrite
    /// it, and figures given as figures have no sound here.
    ///
    /// The sound is the voice's exactly as made, in one run while the line
    /// fits the voice. A longer line is divided at an end mark, else a comma,
    /// else the space nearest the middle, and joined as it came, so a long
    /// line still gives every word's time.
    ///
    /// - Throws: ``LingoSpeakError/invalidArgument(_:)`` for a speed outside
    ///   0.5…2.0, for text with nothing to say, or after ``close()``;
    ///   ``LingoSpeakError/internalFailure(_:)`` when the voice fails; and
    ///   `CancellationError` when the calling task is cancelled — the run in
    ///   flight is terminated, so this throws within the runtime's next check
    ///   or the run's own end, whichever is first.
    public func speak(_ text: String, speed: Double = 1) async throws -> Speech {
        guard !closed else {
            throw LingoSpeakError.invalidArgument("the narration is closed")
        }
        guard (0.5...2).contains(speed) else {
            throw LingoSpeakError.invalidArgument(
                "speed must be between 0.5 and 2.0, got \(speed)")
        }
        guard !text.isEmpty else {
            throw LingoSpeakError.invalidArgument("a narration needs text to say")
        }
        let gate = self.gate
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await Runtime.runBlocking {
                try gate.run(flag) {
                    guard let handle = gate.currentHandle() else {
                        throw LingoSpeakError.invalidArgument("the narration is closed")
                    }
                    var result = ls_narration_result()
                    let status = ls_narration_speak(handle, text, Float(speed), &result)
                    if status != Status.ok {
                        if flag.isSet { throw CancellationError() }
                        try Runtime.check(status)
                    }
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
                                    in: text),
                                startSample: Int(word.start_sample),
                                endSample: Int(word.end_sample))
                        }
                    }
                    var unspoken: [String] = []
                    if result.unspoken_count > 0, let unspokenPointer = result.unspoken {
                        unspoken = String(cString: unspokenPointer)
                            .split(separator: "\n", omittingEmptySubsequences: false)
                            .map(String.init)
                    }
                    return Speech(
                        samples: samples,
                        sampleRate: Int(result.sample_rate),
                        text: text,
                        words: words,
                        unspoken: unspoken)
                }
            }
        } onCancel: {
            flag.set()
            gate.cancel(flag)
        }
    }

    /// Frees the voice: the model session and its tables are dropped and the
    /// memory returns to the process. A speech in flight is cancelled first,
    /// and this waits for it to stop. Closing twice does nothing.
    public func close() async {
        guard !closed else { return }
        closed = true
        let gate = self.gate
        _ = try? await Runtime.runBlocking { gate.closeNow() }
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
/// waits behind it), and a short one for the handle and the speech in flight
/// (so cancelling never waits on either lock for long, and the handle is
/// never used after it is freed: every use of it, cancel and close included,
/// happens under that short lock).
///
/// A cancel belongs to one speech: `run` registers its flag as current only
/// once it holds the speech lock, and `cancel(_:)` reaches the runtime only
/// when the flag it is handed is that current one. A queued speech that is
/// cancelled never starts — `run` refuses it at the lock — and its cancel
/// leaves the speech in flight untouched.
final class Gate: @unchecked Sendable {
    let speechLock = NSLock()
    private let stateLock = NSLock()
    private var handle: OpaquePointer?
    private var current: CancelFlag?

    func setHandle(_ pointer: OpaquePointer) {
        stateLock.lock()
        handle = pointer
        stateLock.unlock()
    }

    func currentHandle() -> OpaquePointer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return handle
    }

    /// Runs `operation` as the one speech: waits for any speech in flight,
    /// registers `flag`, and refuses — without calling `operation` — when
    /// `flag` was already cancelled while waiting.
    func run<T>(_ flag: CancelFlag, _ operation: () throws -> T) throws -> T {
        if flag.isSet { throw CancellationError() }
        speechLock.lock()
        defer { speechLock.unlock() }
        stateLock.lock()
        current = flag
        stateLock.unlock()
        defer {
            stateLock.lock()
            if current === flag { current = nil }
            stateLock.unlock()
        }
        if flag.isSet { throw CancellationError() }
        return try operation()
    }

    /// Asks the speech in flight to stop, but only when `flag` is that
    /// speech's own flag: a queued speech's cancel never reaches it. The
    /// runtime call happens under the state lock, so the handle cannot be
    /// freed underneath it.
    func cancel(_ flag: CancelFlag) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard current === flag, let handle else { return }
        ls_narration_cancel(handle)
    }

    /// Cancels any speech, waits for it to stop, then frees the voice. The
    /// free happens under the state lock, so no cancel can use the handle
    /// after it.
    func closeNow() {
        stateLock.lock()
        let flag = current
        if let handle {
            ls_narration_cancel(handle)
        }
        stateLock.unlock()
        flag?.set()
        speechLock.lock()
        defer { speechLock.unlock() }
        stateLock.lock()
        let pointer = handle
        handle = nil
        current = nil
        if let pointer {
            ls_narration_close(pointer)
        }
        stateLock.unlock()
    }
}

/// A cancellation flag a task's handler sets and a blocking call reads.
final class CancelFlag: @unchecked Sendable {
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
