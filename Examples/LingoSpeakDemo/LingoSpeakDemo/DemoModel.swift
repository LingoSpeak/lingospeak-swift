import AppKit
import LingoSpeak
import Observation
import os

/// The demo's state: the avatar picker, the session, the transcript and the performance numbers.
///
/// Frames never pass through this model or any SwiftUI state. The avatar view reads them from the
/// engine and draws them into its layer, and a ``FrameCounter`` counts them on its own task. The
/// model reads the counts and the engine's stats once a second.
@MainActor
@Observable
final class DemoModel {
    enum Screen: Equatable {
        case picker
        case session
    }

    enum Phase: Equatable {
        /// No session.
        case idle
        /// Reading the package and opening the engine.
        case opening
        /// The engine runs and the avatar idles; nobody is listening.
        case ready
        /// The voice models are loading.
        case startingAgent
        /// The agent listens and answers.
        case listening
        /// The session is closing.
        case closing
        /// Something failed; the message says what.
        case failed(String)
    }

    struct TranscriptLine: Identifiable, Equatable {
        enum Speaker: Equatable {
            case user
            case avatar
        }

        let id = UUID()
        let speaker: Speaker
        let turn: Int
        var text: String
        var isFinal: Bool
    }

    struct LibraryItem: Identifiable, Equatable {
        let summary: AvatarSummary
        /// The download's progress from 0 to 1 while it runs, `-1` while its size is unknown.
        var progress: Double?
        /// Where the downloaded package is.
        var localURL: URL?

        var id: String { summary.id }

        /// The size of the macOS package, when the library lists one.
        var sizeBytes: Int64? {
            summary.engines.first { $0.platform == "macos" }?.sizeBytes
        }
    }

    let options: LaunchOptions
    let settings: DemoSettings

    private(set) var screen: Screen = .picker
    private(set) var phase: Phase = .idle
    private(set) var statusText = ""

    // The picker.
    private(set) var localAvatar: AvatarPackage?
    private(set) var localAvatarProblem: String?
    private(set) var library: [LibraryItem] = []
    private(set) var libraryProblem: String?
    private(set) var isLoadingLibrary = false

    // The session.
    private(set) var engine: AvatarEngine?
    private(set) var avatarName = "Avatar"
    private(set) var meteringOn = false
    private(set) var transcript: [TranscriptLine] = []
    private(set) var performance = PerformanceFigures()
    private(set) var lastTimeline: TurnTimeline?

    @ObservationIgnored private var agent: VoiceAgent?
    @ObservationIgnored private var counter = FrameCounter()
    @ObservationIgnored private var sessionTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var agentTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var replies: [Int: String] = [:]
    @ObservationIgnored private var loggedReplies: Set<Int> = []
    @ObservationIgnored private var tracker = TurnTracker()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var finishing = false
    @ObservationIgnored private var signalSources: [any DispatchSourceSignal] = []

    init(options: LaunchOptions) {
        self.options = options
        // A scripted run takes its credential from the environment only and never touches the
        // keychain, so that it cannot raise a keychain prompt.
        self.settings = DemoSettings(usesKeychain: !options.isScripted)
    }

    var isListening: Bool { phase == .listening }

    var isScripted: Bool { options.isScripted }

    /// The window the demo runs in: the visible one when there is one. A window on a locked or
    /// sleeping display may not report itself visible yet.
    var mainWindow: NSWindow? {
        let windows = NSApp.windows.filter { !($0 is NSPanel) && $0.contentView != nil }
        return windows.first(where: \.isVisible) ?? windows.first
    }

    // MARK: - Start

    /// Runs once, when the window appears: a scripted turn with `--input-wav`, else the picker.
    func start() async {
        guard !started else { return }
        started = true
        DemoLog.event(
            "launch",
            [
                "sdk": .text(LingoSpeak.version),
                "runtime": .text(LingoSpeak.runtimeVersion),
                "sandboxed": .bool(DataLocations.isSandboxed),
                "scripted": .bool(options.isScripted),
            ])
        for warning in options.warnings {
            DemoLog.event("warning", ["message": .text(warning)])
        }
        if options.isScripted {
            await runScripted()
        } else {
            await loadLocalAvatar()
        }
    }

    // MARK: - The picker

    /// Reads Maria's local package.
    func loadLocalAvatar() async {
        let url = DataLocations.mariaPackage
        do {
            localAvatar = try await Task.detached(priority: .userInitiated) {
                try AvatarPackage(url: url)
            }.value
            localAvatarProblem = nil
        } catch {
            localAvatar = nil
            localAvatarProblem = Self.describe(error).message
        }
    }

    /// Lists the organization's avatars. Needs a credential.
    func loadLibrary() async {
        guard applyCredential() != .none else {
            libraryProblem = "Add a runtime token in Settings to see your organization's avatars."
            return
        }
        isLoadingLibrary = true
        defer { isLoadingLibrary = false }
        do {
            let avatars = try await Avatars.list()
            library = avatars.map { LibraryItem(summary: $0) }
            libraryProblem = avatars.isEmpty ? "The library has no avatars yet." : nil
        } catch {
            libraryProblem = Self.describe(error).message
        }
    }

    /// Downloads an avatar of the library, or finds it in the cache, then opens it.
    func download(_ id: String) async {
        guard let index = library.firstIndex(where: { $0.id == id }), library[index].progress == nil
        else { return }
        guard applyCredential() != .none else {
            libraryProblem = "Add a runtime token in Settings to download avatars."
            return
        }
        library[index].progress = -1
        let throttle = ProgressThrottle()
        do {
            let url = try await Avatars.fetch(id: id) { [weak self] progress in
                let fraction = progress.fractionCompleted ?? -1
                guard throttle.shouldReport(fraction) else { return }
                Task { @MainActor in
                    self?.setProgress(fraction, for: id)
                }
            }
            if let index = library.firstIndex(where: { $0.id == id }) {
                library[index].progress = nil
                library[index].localURL = url
            }
            await openSession(packageURL: url)
        } catch {
            if let index = library.firstIndex(where: { $0.id == id }) {
                library[index].progress = nil
            }
            libraryProblem = Self.describe(error).message
        }
    }

    private func setProgress(_ fraction: Double, for id: String) {
        guard let index = library.firstIndex(where: { $0.id == id }),
            library[index].progress != nil
        else { return }
        library[index].progress = fraction
    }

    /// Opens Maria's local package.
    func openLocalAvatar() async {
        await openSession(packageURL: localAvatar?.url ?? DataLocations.mariaPackage)
    }

    // MARK: - The session

    /// Opens a session: the package is read and checked, and the engine starts. The avatar idles
    /// until the agent starts.
    @discardableResult
    func openSession(packageURL: URL) async -> Bool {
        guard engine == nil, phase != .opening else { return false }
        phase = .opening
        statusText = "Opening the avatar"
        screen = .session
        transcript = []
        replies = [:]
        loggedReplies = []
        lastTimeline = nil
        performance = PerformanceFigures()
        counter = FrameCounter()
        tracker = TurnTracker()

        let package: AvatarPackage
        do {
            package = try await Task.detached(priority: .userInitiated) {
                try AvatarPackage(url: packageURL)
            }.value
        } catch {
            let problem = Self.describe(error)
            DemoLog.event(
                "session",
                [
                    "engine_opened": .bool(false), "error_type": .word(problem.type),
                    "message": .text(problem.message),
                ])
            phase = .failed(problem.message)
            statusText = problem.message
            return false
        }
        avatarName = package.name
        DemoLog.event(
            "avatar",
            [
                "id": .text(package.id), "name": .text(package.name), "width": .int(package.width),
                "height": .int(package.height), "fps": .int(package.fps),
                "path": .text(DataLocations.display(package.url)),
            ])

        let metering = applyCredential() != .none
        meteringOn = metering
        var engineOptions = EngineOptions(metering: metering)
        let encoder = DataLocations.encoderResource
        if FileManager.default.isReadableFile(atPath: encoder.path(percentEncoded: false)) {
            engineOptions.encoderResource = encoder
        }

        do {
            let engine = try await AvatarEngine.open(package, options: engineOptions)
            self.engine = engine
            DemoLog.event(
                "session",
                [
                    "engine_opened": .bool(true), "metering": .word(metering ? "on" : "off"),
                    "avatar": .text(package.id),
                ])
            await observe(engine)
            phase = .ready
            statusText = isScripted ? "Starting" : "Press the microphone to talk to \(package.name)"
            return true
        } catch {
            let problem = Self.describe(error)
            DemoLog.event(
                "session",
                [
                    "engine_opened": .bool(false), "metering": .word(metering ? "on" : "off"),
                    "error_type": .word(problem.type), "message": .text(problem.message),
                ])
            phase = .failed(problem.message)
            statusText = problem.message
            return false
        }
    }

    /// Starts the voice agent on the open engine.
    @discardableResult
    func startAgent(input: VoiceAgent.Input) async -> Bool {
        guard let engine, agent == nil else { return false }
#if targetEnvironment(simulator)
        // Never open a simulator's microphone (it is the Mac's), whatever the
        // permission state. The WAV-file input opens no device and stays allowed.
        // The kit refuses again in AudioIO/VoiceAgent; this demo is macOS-only
        // today, so the lock also holds if the demo is ever built for a simulator.
        if input == .microphone {
            let message =
                "Microphone capture is refused on a simulator: its microphone is the Mac's. "
                + "Use a WAV file instead (`--input-wav <file>`)."
            phase = .failed(message)
            statusText = message
            return false
        }
#endif
        let config = VoiceAgent.Config(
            stack: settings.stack == .light ? .light : .default,
            persona: settings.personaOrNil ?? VoiceAgent.Config.defaultPersona,
            voice: settings.voice,
            modelsDirectory: DataLocations.modelsFolder)
        let agent = VoiceAgent(config: config, avatar: engine)
        self.agent = agent
        let events = await agent.events()
        agentTasks.append(
            Task { [weak self] in
                for await event in events {
                    self?.handle(event)
                }
            })

        let source: String
        switch input {
        case .microphone: source = "microphone"
        case .wavFile(let url): source = url.lastPathComponent
        }
        phase = .startingAgent
        statusText = "Loading the voice models"
        DemoLog.event(
            "agent_starting",
            [
                "stack": .word(config.stack.rawValue), "voice": .word(settings.voice),
                "input": .text(source),
            ])
        do {
            try await agent.start(input: input)
            phase = .listening
            statusText = input == .microphone ? "Listening" : "Playing \(source)"
            DemoLog.event("agent_started", ["input": .text(source)])
            return true
        } catch {
            let problem = Self.describe(error)
            DemoLog.event(
                "agent_error",
                [
                    "stage": .word("start"), "error_type": .word(problem.type),
                    "message": .text(problem.message),
                ])
            await stopAgent()
            phase = .failed(problem.message)
            statusText = problem.message
            return false
        }
    }

    /// Stops the agent. Its last events are handled first.
    func stopAgent() async {
        guard let agent else { return }
        self.agent = nil
        await agent.stop()
        let tasks = agentTasks
        agentTasks = []
        for task in tasks {
            await task.value
        }
        if engine != nil, phase == .listening || phase == .startingAgent {
            phase = .ready
        }
    }

    /// The microphone button: starts listening, or stops.
    func toggleMicrophone() async {
        guard !isScripted, engine != nil else { return }
        if agent != nil {
            await stopAgent()
            statusText = "Stopped listening"
        } else {
            await startAgent(input: .microphone)
        }
    }

    /// Ends the session: the agent stops, the engine closes and its metering session ends.
    func closeSession() async {
        guard phase != .closing else { return }
        phase = .closing
        statusText = "Closing"
        await stopAgent()
        if let engine {
            let stats = await engine.stats
            logStats(stats)
            await engine.shutdown()
            DemoLog.event("session_closed", ["metering": .word(meteringOn ? "on" : "off")])
        }
        engine = nil
        for task in sessionTasks {
            task.cancel()
        }
        sessionTasks = []
        phase = .idle
        statusText = ""
        screen = .picker
    }

    /// Reads the engine's frames for the counter, its events, and its stats once a second.
    private func observe(_ engine: AvatarEngine) async {
        let frames = await engine.frames()
        let events = await engine.events()
        let counter = self.counter
        sessionTasks.append(
            Task.detached(priority: .high) {
                for await frame in frames {
                    counter.record(frame)
                }
            })
        sessionTasks.append(
            Task { [weak self] in
                for await event in events {
                    self?.handle(event)
                }
            })
        sessionTasks.append(
            Task { [weak self] in
                await self?.pollStats(of: engine, counter: counter)
            })
    }

    private func pollStats(of engine: AvatarEngine, counter: FrameCounter) async {
        var lastTotal = counter.counts.total
        var lastTime = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard self.engine === engine else { return }
            let stats = await engine.stats
            let now = ContinuousClock.now
            let total = counter.counts.total
            let seconds = (now - lastTime).seconds
            let rate = seconds > 0 ? Double(total - lastTotal) / seconds : nil
            lastTotal = total
            lastTime = now
            performance = PerformanceFigures(stats: stats, framesPerSecond: rate)
        }
    }

    /// Hands the session's credential to the SDK and says where it came from. The key itself is
    /// read from the keychain only here, passed on, and never kept or logged.
    private func applyCredential() -> DemoSettings.CredentialSource {
        switch settings.credentialSource {
        case .environment:
            // The runtime reads LINGOSPEAK_API_KEY itself once no other credential is set.
            LingoSpeak.setCredential(nil)
            return .environment
        case .keychain:
            guard let key = settings.storedKey() else {
                LingoSpeak.setCredential(nil)
                return .none
            }
            LingoSpeak.setCredential(key)
            return .keychain
        case .none:
            return .none
        }
    }

    // MARK: - Events

    private func handle(_ event: VoiceEvent) {
        switch event {
        case .userSpeechStarted(let at):
            DemoLog.event("speech_started", ["at_ms": .number(at, decimals: 0)])
            if !isScripted { statusText = "Hearing you" }
        case .userSpeechEnded(let at):
            DemoLog.event("speech_ended", ["at_ms": .number(at, decimals: 0)])
        case .partialTranscript(let turn, let text):
            DemoLog.event("partial_transcript", ["turn": .int(turn), "text": .text(text)])
            updateUserLine(turn: turn, text: text, isFinal: false)
        case .finalTranscript(let turn, let text):
            DemoLog.event("transcript", ["turn": .int(turn), "text": .text(text)])
            updateUserLine(turn: turn, text: text, isFinal: true)
            statusText = "Thinking"
        case .replyTextDelta(let turn, let text):
            DemoLog.event("reply_delta", ["turn": .int(turn), "text": .text(text)])
            appendReply(turn: turn, piece: text)
        case .replyAudioStarted(let turn, let at):
            DemoLog.event("reply_audio_started", ["turn": .int(turn), "at_ms": .number(at, decimals: 0)])
            statusText = "\(avatarName) is speaking"
        case .replyEnded(let turn):
            tracker.agentReplyEndedAt = tracker.agentReplyEndedAt ?? .now
            statusText = isScripted ? "Turn \(turn) done" : "Listening"
            // The turn's timeline follows with the whole reply. Log the reply from its pieces only
            // when no timeline comes.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.logReply(turn: turn, text: nil)
            }
        case .interrupted(let turn, let at):
            DemoLog.event("interrupted", ["turn": .int(turn), "at_ms": .number(at, decimals: 0)])
            tracker.interrupted = true
        case .timeline(let timeline):
            DemoLog.event("timeline", json: timeline)
            logReply(turn: timeline.turn, text: timeline.reply)
            lastTimeline = timeline
            tracker.timeline = timeline
        case .error(let stage, let message):
            DemoLog.event("agent_error", ["stage": .word(stage), "message": .text(message)])
            statusText = "The \(stage) stage failed: \(Redactor.redact(message))"
            tracker.failure = tracker.failure ?? "the \(stage) stage failed: \(message)"
        }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .replyStarted:
            DemoLog.event("engine_reply_started")
        case .replyEnded:
            DemoLog.event("engine_reply_ended")
            tracker.engineReplyEndedAt = tracker.engineReplyEndedAt ?? .now
        case .meteringRefused:
            DemoLog.event("metering", ["status": .word("refused")])
            statusText = "The service refused the metering session"
        case .stalled:
            DemoLog.event("engine_stalled")
        case .resumed:
            DemoLog.event("engine_resumed")
        case .failed(let message):
            DemoLog.event("engine_error", ["message": .text(message)])
            statusText = "The engine failed: \(Redactor.redact(message))"
            tracker.failure = tracker.failure ?? "the engine failed: \(message)"
        }
    }

    private func updateUserLine(turn: Int, text: String, isFinal: Bool) {
        if let index = transcript.lastIndex(where: { $0.speaker == .user && $0.turn == turn }) {
            transcript[index].text = text
            transcript[index].isFinal = isFinal
        } else {
            transcript.append(TranscriptLine(speaker: .user, turn: turn, text: text, isFinal: isFinal))
        }
    }

    private func appendReply(turn: Int, piece: String) {
        let text = Self.join(replies[turn] ?? "", piece)
        replies[turn] = text
        if let index = transcript.lastIndex(where: { $0.speaker == .avatar && $0.turn == turn }) {
            transcript[index].text = text
        } else {
            transcript.append(TranscriptLine(speaker: .avatar, turn: turn, text: text, isFinal: false))
        }
    }

    /// Shows and logs a turn's whole reply, once. The timeline's text is the whole reply; the
    /// pieces can miss words that were written before the turn was committed, so they are used
    /// only without it.
    private func logReply(turn: Int, text whole: String?) {
        let pieces = replies[turn] ?? ""
        let text = whole.flatMap { $0.isEmpty ? nil : $0 } ?? pieces
        if let index = transcript.lastIndex(where: { $0.speaker == .avatar && $0.turn == turn }) {
            if !text.isEmpty {
                transcript[index].text = text
            }
            transcript[index].isFinal = true
        } else if !text.isEmpty {
            transcript.append(TranscriptLine(speaker: .avatar, turn: turn, text: text, isFinal: true))
        }
        guard !text.isEmpty, loggedReplies.insert(turn).inserted else { return }
        DemoLog.event("reply", ["turn": .int(turn), "text": .text(text)])
    }

    /// Joins reply pieces: a space goes between two pieces unless one already has it.
    static func join(_ text: String, _ piece: String) -> String {
        guard let last = text.last, let first = piece.first else { return text + piece }
        if last.isWhitespace || first.isWhitespace || ",.;:!?)'\"".contains(first) {
            return text + piece
        }
        return text + " " + piece
    }

    private func logStats(_ stats: EngineStats) {
        let performance = PerformanceFigures(stats: stats, framesPerSecond: self.performance.framesPerSecond)
        DemoLog.event(
            "stats",
            [
                "ready": .bool(stats.ready),
                "fps": .number(performance.framesPerSecond ?? 0, decimals: 1),
                "frame_p50_ms": .number(performance.frameTimeP50 ?? 0, decimals: 1),
                "frame_p95_ms": .number(performance.frameTimeP95 ?? 0, decimals: 1),
                "frames_rendered": .int(stats.framesRendered),
                "frames_pulled": .int(stats.framesPulled),
                "idle_frames": .int(stats.idleFrames),
                "frames_skipped": .int(stats.framesSkipped),
                "first_frame_ms": .number(stats.firstFrameMs ?? 0, decimals: 1),
                "load_ms": .number(stats.loadMs ?? 0, decimals: 0),
            ])
    }

    // MARK: - The scripted run

    /// One turn from `--input-wav`, then the frame counts, the snapshot, the hold, and the end.
    /// The microphone is never started.
    private func runScripted() async {
        guard let wav = options.inputWAV else { return }
        installSignalHandlers()
        if let window = mainWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        logWindow()
        let packageURL = options.avatarPackage ?? DataLocations.mariaPackage
        DemoLog.event(
            "input",
            [
                "wav": .text(DataLocations.display(wav)),
                "avatar": .text(DataLocations.display(packageURL)),
                "hold_seconds": .number(options.holdSeconds, decimals: 1),
            ])
        guard FileManager.default.isReadableFile(atPath: wav.path(percentEncoded: false)) else {
            DemoLog.event("error", ["message": .text("the WAV file cannot be read")])
            await finishScripted(ok: false)
            return
        }
        guard await openSession(packageURL: packageURL),
            await startAgent(input: .wavFile(wav))
        else {
            await finishScripted(ok: false)
            return
        }

        let completed = await waitForTurn(limit: .seconds(300))
        let counts = counter.counts
        DemoLog.event(
            "frames",
            [
                "total": .int(counts.total), "speech": .int(counts.speech),
                "with_audio": .int(counts.speechWithAudio),
            ])
        if !completed {
            DemoLog.event(
                "error", ["message": .text(tracker.failure ?? "no turn finished within 300 seconds")])
        }
        logWindow()
        if let snapshot = options.snapshot {
            // Let the last frame and the transcript reach the screen first.
            try? await Task.sleep(for: .milliseconds(500))
            writeSnapshot(to: snapshot)
        }
        if options.holdSeconds > 0 {
            DemoLog.event("hold", ["seconds": .number(options.holdSeconds, decimals: 1)])
            try? await Task.sleep(for: .seconds(options.holdSeconds))
        }
        await finishScripted(ok: completed)
    }

    /// Waits until the turn's reply has been shown to its last frame, a stage fails, or the limit
    /// passes. Returns whether the turn finished.
    private func waitForTurn(limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if tracker.failure != nil { return false }
            if tracker.isComplete(now: .now) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Ends a scripted run: the agent stops, the engine closes (its metering session sends its
    /// last report and ends), `done` is logged, and the app quits.
    private func finishScripted(ok: Bool) async {
        guard !finishing else { return }
        finishing = true
        if engine != nil {
            await closeSession()
        }
        let counts = counter.counts
        DemoLog.event(
            "frames_final",
            [
                "total": .int(counts.total), "speech": .int(counts.speech),
                "with_audio": .int(counts.speechWithAudio),
            ])
        DemoLog.event("done", ["ok": .bool(ok)])
        exit(ok ? 0 : 1)
    }

    /// Logs the window's id, which `screencapture -l` takes, and its size in points.
    private func logWindow() {
        guard let window = mainWindow else { return }
        DemoLog.event(
            "window",
            [
                "id": .int(window.windowNumber), "visible": .bool(window.isVisible),
                "width": .int(Int(window.frame.width)), "height": .int(Int(window.frame.height)),
            ])
    }

    private func writeSnapshot(to url: URL) {
        guard let window = mainWindow else {
            DemoLog.event("snapshot", ["ok": .bool(false), "message": .text("no window")])
            return
        }
        do {
            let size = try WindowSnapshot.write(window, to: url)
            DemoLog.event(
                "snapshot",
                [
                    "ok": .bool(true), "path": .text(DataLocations.display(url)),
                    "width": .int(Int(size.width)), "height": .int(Int(size.height)),
                ])
        } catch {
            // A sandboxed app creates files only inside its container: fall back to its temporary
            // folder.
            let name = url.pathExtension.lowercased() == "png" ? url.lastPathComponent : "snapshot.png"
            let fallback = FileManager.default.temporaryDirectory.appending(path: name)
            do {
                let size = try WindowSnapshot.write(window, to: fallback)
                DemoLog.event(
                    "snapshot",
                    [
                        "ok": .bool(true), "path": .text(fallback.path(percentEncoded: false)),
                        "requested": .text(DataLocations.display(url)),
                        "width": .int(Int(size.width)), "height": .int(Int(size.height)),
                    ])
            } catch {
                DemoLog.event(
                    "snapshot", ["ok": .bool(false), "message": .text(error.localizedDescription)])
            }
        }
    }

    /// Ends a scripted run cleanly on Control-C or `kill`, so that the metering session ends.
    private func installSignalHandlers() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in
                    DemoLog.event("signal", ["number": .int(Int(number))])
                    await self?.finishScripted(ok: false)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: - Errors

    /// An error's kind and message, for the log and the interface. The message is redacted.
    static func describe(_ error: any Error) -> (type: String, message: String) {
        let type: String
        let message: String
        switch error {
        case let error as LingoSpeakError:
            switch error {
            case .invalidArgument: type = "invalid_argument"
            case .notFound: type = "not_found"
            case .refused: type = "refused"
            case .internalFailure: type = "internal"
            }
            message = error.message
        case is CancellationError:
            type = "cancelled"
            message = "cancelled"
        default:
            type = "error"
            message = error.localizedDescription
        }
        return (type, Redactor.redact(message))
    }
}

/// What a scripted run knows about its turn.
struct TurnTracker {
    var engineReplyEndedAt: ContinuousClock.Instant?
    var agentReplyEndedAt: ContinuousClock.Instant?
    var timeline: TurnTimeline?
    var interrupted = false
    var failure: String?

    /// The turn is over when the engine has handed out the reply's last frame and the agent has
    /// reported the turn. Either one alone is enough after a grace period, in case the other
    /// report never comes.
    func isComplete(now: ContinuousClock.Instant) -> Bool {
        if interrupted { return true }
        if let engineEnd = engineReplyEndedAt {
            if timeline != nil { return true }
            if agentReplyEndedAt != nil, now - engineEnd > .seconds(3) { return true }
            if now - engineEnd > .seconds(15) { return true }
        }
        if let agentEnd = agentReplyEndedAt, now - agentEnd > .seconds(15) { return true }
        return false
    }
}

/// Lets a download report its progress about once per percent.
final class ProgressThrottle: Sendable {
    private let last = OSAllocatedUnfairLock(initialState: Int.min)

    func shouldReport(_ fraction: Double) -> Bool {
        let percent = fraction < 0 ? -1 : Int(fraction * 100)
        return last.withLock { last in
            guard percent != last else { return false }
            last = percent
            return true
        }
    }
}

extension Duration {
    /// The duration in seconds.
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
