#if os(macOS)
import AVFoundation
import Foundation
import LingoSpeakCore

/// A spoken conversation with the avatar, entirely on the device: the microphone goes in, the
/// avatar answers with its face and voice.
///
/// The agent listens for the user's turn, transcribes it, writes a reply with a local language
/// model, and speaks it. The reply's speech is fed to the ``AvatarEngine``, so it appears on the
/// engine's frames, and the agent's audio player becomes the engine's clock: each frame's audio is
/// scheduled at an exact time on the player's timeline, and the frame is handed out when the
/// player is heard reaching that time, so the face and the voice come from one timeline. When the
/// user speaks over a reply for long enough, the reply stops at once (barge-in).
///
/// ```swift
/// let engine = try await AvatarEngine.open(maria)
/// let agent = VoiceAgent(avatar: engine)
/// Task {
///     for await event in await agent.events() {
///         if case .finalTranscript(_, let text) = event { print("You:", text) }
///         if case .replyTextDelta(_, let text) = event { print("Maria:", text) }
///     }
/// }
/// try await agent.start()          // asks for the microphone, loads the models
/// // ...
/// await agent.stop()
/// ```
///
/// ## Microphone
///
/// ``Input/microphone`` captures with the system's voice processing, which removes the avatar's
/// own voice from the microphone. Barge-in depends on it. The app needs a microphone usage
/// description (`NSMicrophoneUsageDescription`) in its Info.plist, and a sandboxed app the audio
/// input entitlement. ``Input/wavFile(_:)`` reads a file instead and never touches the microphone.
///
/// ## Models
///
/// The voice models must be installed under `~/Library/Application Support/LingoSpeak/models`, or
/// in ``Config/modelsDirectory``. ``start(input:)`` loads them, which takes a few seconds; the
/// avatar keeps idling meanwhile.
public actor VoiceAgent {
    /// Which set of voice models the agent uses.
    public enum Stack: String, Sendable, Equatable {
        /// The default stack: the most accurate transcription and replies.
        case `default`
        /// The light stack: smaller models, for machines with less memory.
        case light
    }

    /// Where the user's voice comes from.
    public enum Input: Sendable, Equatable {
        /// The microphone, with echo cancellation.
        case microphone
        /// An audio file, fed at the pace it would be spoken, then silence. For tests and demos;
        /// the microphone is not used.
        case wavFile(URL)
    }

    /// How a voice agent is built.
    public struct Config: Sendable, Equatable {
        /// The persona that the agent starts from unless another is given.
        public static let defaultPersona =
            "You are LingoSpeak, a friendly English speaking coach. Reply in one or two short sentences, in plain spoken English, with no lists, no markdown and no emojis."

        /// The voice models. Default ``Stack/default``.
        public var stack: Stack
        /// The system prompt: who the agent is and how it answers.
        public var persona: String
        /// The voice's name, or `nil` for the stack's voice.
        public var voice: String?
        /// The folder of the voice models, or `nil` for
        /// `~/Library/Application Support/LingoSpeak/models`.
        public var modelsDirectory: URL?
        /// Silence after speech, in milliseconds, at which the agent starts on a reply early.
        /// `nil` for the runtime's default (200).
        public var pauseMilliseconds: Int?
        /// Silence after speech, in milliseconds, that ends the user's turn. `nil` for the
        /// runtime's default (400).
        public var endpointMilliseconds: Int?
        /// How long, in milliseconds, the user must speak over a reply to interrupt it. `nil` for
        /// the runtime's default (250).
        public var bargeInMilliseconds: Int?
        /// The most tokens in one reply. `nil` for the runtime's default.
        public var maxReplyTokens: Int?
        /// The conversation's language. The local models speak English: `en`.
        public var language: String

        /// A configuration with the defaults, changed where an argument is given.
        public init(
            stack: Stack = .default,
            persona: String = Config.defaultPersona,
            voice: String? = nil,
            modelsDirectory: URL? = nil,
            pauseMilliseconds: Int? = nil,
            endpointMilliseconds: Int? = nil,
            bargeInMilliseconds: Int? = nil,
            maxReplyTokens: Int? = nil,
            language: String = "en"
        ) {
            self.stack = stack
            self.persona = persona
            self.voice = voice
            self.modelsDirectory = modelsDirectory
            self.pauseMilliseconds = pauseMilliseconds
            self.endpointMilliseconds = endpointMilliseconds
            self.bargeInMilliseconds = bargeInMilliseconds
            self.maxReplyTokens = maxReplyTokens
            self.language = language
        }

        /// The configuration as the runtime reads it.
        func json() throws -> String {
            let object = AgentConfigJSON(
                stack: stack.rawValue,
                persona: persona,
                voice: voice,
                modelsRoot: modelsDirectory?.path(percentEncoded: false),
                pauseMs: pauseMilliseconds,
                endpointMs: endpointMilliseconds,
                bargeInMs: bargeInMilliseconds,
                maxReplyTokens: maxReplyTokens,
                language: language)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(object), as: UTF8.self)
        }
    }

    /// How the agent was built.
    public nonisolated let config: Config
    /// The avatar engine that shows the agent's replies.
    public nonisolated let avatar: AvatarEngine

    private let queue: DispatchSerialQueue
    private var owned: OwnedHandle?
    private var handle: OpaquePointer? { owned?.pointer }
    private var subscribers: [UUID: AsyncStream<VoiceEvent>.Continuation] = [:]
    private var audio: AudioIO?
    private var tasks: [Task<Void, Never>] = []
    private var microphone: AsyncStream<MicrophoneChunk>.Continuation?
    private var starting = false
    private var stopRequested = false
    private var loggedFailures: Set<String> = []

    /// The serial executor of the actor: its own dispatch queue, because creating and closing the
    /// runtime's agent block.
    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// An agent that speaks through `avatar`. Nothing runs until ``start(input:)``.
    ///
    /// - Parameters:
    ///   - config: The models, the persona and the timings.
    ///   - avatar: The engine that shows the replies. One agent at a time should use an engine.
    public init(config: Config = Config(), avatar: AvatarEngine) {
        self.queue = DispatchSerialQueue(label: "ai.lingospeak.agent", qos: .userInitiated)
        self.config = config
        self.avatar = avatar
    }

    deinit {
        for task in tasks { task.cancel() }
        microphone?.finish()
        audio?.stop()
        for continuation in subscribers.values { continuation.finish() }
        if let owned {
            DispatchQueue.global(qos: .utility).async { ls_agent_close(owned.pointer) }
        }
    }

    /// Whether the agent is listening.
    public var isRunning: Bool { handle != nil }

    /// Starts the conversation.
    ///
    /// For the microphone, this asks for the microphone permission first. Then the voice models
    /// load (a few seconds), the sound starts, and the agent listens.
    ///
    /// - Parameter input: Where the user's voice comes from. Default ``Input/microphone``.
    /// - Throws: ``LingoSpeakError/refused(_:)`` when the microphone permission is denied,
    ///   ``LingoSpeakError/notFound(_:)`` when the file or a model is missing,
    ///   ``LingoSpeakError/invalidArgument(_:)`` for a bad setting or when the agent is already
    ///   started, ``LingoSpeakError/internalFailure(_:)`` when audio or a model fails, and
    ///   `CancellationError` when ``stop()`` was called before the start finished.
    public func start(input: Input = .microphone) async throws {
        guard handle == nil, !starting else {
            throw LingoSpeakError.invalidArgument("the voice agent is already started")
        }
        starting = true
        stopRequested = false
        defer { starting = false }

        // The input first, so that a missing file or a denied microphone fails before the models
        // load.
        var file: AudioFileReader.Samples?
        switch input {
        case .wavFile(let url):
            file = try AudioFileReader.read(url)
        case .microphone:
            try await Self.requestMicrophoneAccess()
        }
        let audio = try AudioIO(microphone: input == .microphone)
        let configJSON = try config.json()
        // The player becomes the clock of the avatar's frames. Until it plays, the avatar idles.
        await avatar.attachOutput(audio)
        let transfer: OwnedHandle
        do {
            transfer = try await createAgent(configJSON)
        } catch {
            await avatar.detachOutput(audio)
            throw error
        }
        if stopRequested || Task.isCancelled {
            ls_agent_close(transfer.pointer)
            await avatar.detachOutput(audio)
            throw CancellationError()
        }
        // From here to the end there is no suspension point, so a stop() cannot interleave.
        owned = transfer
        self.audio = audio
        tasks.append(eventLoop())
        switch input {
        case .microphone:
            listen(to: audio)
        case .wavFile:
            if let file { tasks.append(feed(file)) }
        }
        do {
            try audio.start()
        } catch {
            await stop()
            throw error
        }
    }

    /// Ends the conversation: the input and the sound stop, the runtime's agent closes, and the
    /// streams from ``events()`` end after the events still waiting.
    public func stop() async {
        if starting { stopRequested = true }
        for task in tasks { task.cancel() }
        tasks.removeAll()
        microphone?.finish()
        microphone = nil
        let audio = self.audio
        self.audio = nil
        audio?.stop()
        if let handle {
            _ = pollEvents()
            ls_agent_close(handle)
            owned = nil
        }
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
        if let audio {
            await avatar.detachOutput(audio)
            // Closing the agent does not end a reply it was speaking, and a reply left open
            // goes on in silence.
            await avatar.interrupt()
        }
    }

    /// Stops the reply that is being spoken, as a barge-in would: the sound stops at once and the
    /// reply is cancelled. The agent keeps listening.
    public func interrupt() async {
        guard let handle else { return }
        let status = ls_agent_interrupt(handle)
        if status != Status.ok {
            logOnce("interrupt", LingoSpeakError(status: status, message: Runtime.lastError()))
        }
        audio?.flush()
    }

    /// A new stream of the conversation's events.
    ///
    /// Every call makes its own subscriber that gets every event from then on, so subscribe before
    /// ``start(input:)`` to see the whole conversation. The streams end when the agent stops.
    public func events() -> AsyncStream<VoiceEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: VoiceEvent.self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        subscribers[id] = continuation
        return stream
    }

    // MARK: - Running

    /// The player that paces the avatar while the agent runs. For tests, which measure how close
    /// the pictures are to their sound.
    var playoutOutput: AudioIO? { audio }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    /// Creates the runtime's agent on the avatar's engine. The engine's handle is lent off the
    /// engine's actor for the call: the runtime only takes a reference to the engine before it
    /// loads the models, so the avatar keeps moving, and the engine stays open until the handle
    /// is handed back.
    private func createAgent(_ configJSON: String) async throws -> OwnedHandle {
        let engine = try await avatar.lendHandle()
        let made: Result<OwnedHandle, any Error>
        do {
            made = .success(
                try await Runtime.runBlocking {
                    var agent: OpaquePointer?
                    try Runtime.check(ls_agent_create(configJSON, engine.pointer, &agent))
                    guard let agent else {
                        throw LingoSpeakError.internalFailure("the runtime made no agent")
                    }
                    return OwnedHandle(pointer: agent)
                })
        } catch {
            made = .failure(error)
        }
        await avatar.returnHandle()
        return try made.get()
    }

    /// Polls the runtime's events every 20 ms while the agent runs.
    private func eventLoop() -> Task<Void, Never> {
        Task.detached(priority: .high) { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.pollEvents() else { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// Hands the waiting events to the subscribers. Returns false once the agent is closed.
    private func pollEvents() -> Bool {
        guard let handle else { return false }
        for _ in 0..<256 {
            switch Runtime.poll({ ls_agent_poll_event(handle, $0) }) {
            case .empty:
                return true
            case .failure(let error):
                logOnce("poll_event", error)
                return true
            case .value(let json):
                guard let event = VoiceEvent(json: json) else {
                    Log.agent.debug("an agent event was not read: \(json, privacy: .private)")
                    continue
                }
                switch event {
                case .interrupted:
                    // The user spoke over the reply: stop its sound now.
                    audio?.flush()
                case .error(let stage, let message):
                    Log.agent.error(
                        "\(stage, privacy: .public) failed: \(message, privacy: .public)")
                    // Every failure but the voice detector's drops the reply without ending it,
                    // and a reply left open goes on in silence.
                    if stage != "vad" {
                        Task { [avatar] in await avatar.flushTail() }
                    }
                default:
                    break
                }
                for (id, continuation) in subscribers {
                    if case .terminated = continuation.yield(event) {
                        subscribers[id] = nil
                    }
                }
            }
        }
        return true
    }

    /// Captures the microphone. Its buffers are copied on the audio thread and handed to the
    /// actor in order, through a stream.
    private func listen(to audio: AudioIO) {
        let (stream, continuation) = AsyncStream.makeStream(of: MicrophoneChunk.self)
        microphone = continuation
        audio.startMicrophone { samples, rate in
            continuation.yield(MicrophoneChunk(samples: samples, rate: rate))
        }
        tasks.append(
            Task.detached(priority: .high) { [weak self] in
                for await chunk in stream {
                    guard let self else { return }
                    await self.pushMicrophone(chunk.samples, rate: chunk.rate)
                }
            })
    }

    /// Feeds a file in 40 ms pieces at the pace it would be spoken, then silence, as a quiet
    /// microphone would, so that the end of the user's turn is heard.
    private func feed(_ file: AudioFileReader.Samples) -> Task<Void, Never> {
        Task.detached(priority: .high) { [weak self] in
            let rate = file.sampleRate
            let piece = max(1, Int((rate / 25).rounded()))
            let silence = [Float](repeating: 0, count: piece)
            let clock = ContinuousClock()
            var deadline = clock.now
            var offset = 0
            while !Task.isCancelled {
                let chunk: [Float]
                if offset < file.samples.count {
                    chunk = Array(file.samples[offset..<min(offset + piece, file.samples.count)])
                    offset += piece
                } else {
                    chunk = silence
                }
                guard let self else { return }
                await self.pushMicrophone(chunk, rate: rate)
                deadline += .milliseconds(40)
                try? await Task.sleep(until: deadline, clock: clock)
            }
        }
    }

    private func pushMicrophone(_ samples: [Float], rate: Double) {
        guard let handle, !samples.isEmpty, rate >= 1 else { return }
        let hertz = UInt32(rate.rounded())
        let status = samples.withUnsafeBufferPointer { buffer in
            ls_agent_push_mic(handle, buffer.baseAddress, buffer.count, hertz)
        }
        if status != Status.ok {
            logOnce("push_mic", LingoSpeakError(status: status, message: Runtime.lastError()))
        }
    }

    private func logOnce(_ call: String, _ error: any Error) {
        let key = "\(call): \(error)"
        guard loggedFailures.insert(key).inserted else { return }
        Log.agent.error(
            "\(call, privacy: .public) failed: \(String(describing: error), privacy: .public)")
    }

    /// Asks for the microphone, or throws when it is denied.
    private static func requestMicrophoneAccess() async throws {
        // The simulator lock comes before any permission is even looked at, so an
        // undetermined or granted permission can never open the Mac's microphone
        // through a simulator build. (`AudioIO` refuses again before its session
        // and input node; this agent surface itself is macOS-only.)
        try MicrophoneLock.refuseCaptureOnSimulator()
        #if os(macOS)
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                return
            case .notDetermined:
                if await AVCaptureDevice.requestAccess(for: .audio) { return }
            default:
                break
            }
        #else
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                return
            case .undetermined:
                if await AVAudioApplication.requestRecordPermission() { return }
            default:
                break
            }
        #endif
        throw LingoSpeakError.refused(
            "the microphone is not allowed; allow it in System Settings, Privacy & Security, Microphone"
        )
    }
}

/// A copy of one microphone buffer.
struct MicrophoneChunk: Sendable {
    var samples: [Float]
    var rate: Double
}

/// The agent's settings as the runtime reads them: snake_case keys, and no key for a setting left
/// to the runtime's default.
private struct AgentConfigJSON: Encodable {
    var stack: String
    var persona: String
    var voice: String?
    var modelsRoot: String?
    var pauseMs: Int?
    var endpointMs: Int?
    var bargeInMs: Int?
    var maxReplyTokens: Int?
    var language: String

    enum CodingKeys: String, CodingKey {
        case stack, persona, voice, language
        case modelsRoot = "models_root"
        case pauseMs = "pause_ms"
        case endpointMs = "endpoint_ms"
        case bargeInMs = "barge_in_ms"
        case maxReplyTokens = "max_reply_tokens"
    }
}
#endif
