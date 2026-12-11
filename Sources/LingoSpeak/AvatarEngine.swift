import Foundation
import LingoSpeakCore

/// A live avatar: audio in, frames out at 25 a second, each frame with the 40 ms of audio it shows.
///
/// Open an engine for a package, subscribe to its ``frames()``, and feed it audio. Until audio
/// arrives, and between replies, the frames are idle: the avatar breathes and blinks with its mouth
/// closed. Audio that is fed starts a reply, and the reply's frames carry that audio, so a player
/// that plays each frame's ``AvatarFrame/audio`` as the frame is shown keeps lips and sound
/// together.
///
/// ```swift
/// let engine = try await AvatarEngine.open(maria)
/// Task {
///     for await frame in await engine.frames() {
///         show(frame.pixelBuffer)
///         play(frame.audio)
///     }
/// }
/// await engine.feed(samples, sampleRate: 24_000)
/// await engine.flushTail()
/// ```
///
/// A ``VoiceAgent`` feeds the engine itself, and plays the frames' audio.
///
/// ## Threads
///
/// Every call on the engine's C handle runs on the actor, so no two of them overlap. The actor runs
/// on its own serial dispatch queue rather than Swift's cooperative pool, because closing the engine
/// and creating an agent block.
///
/// ## The frame pump
///
/// While at least one stream from ``frames()`` or ``events()`` is alive, a pump runs. With
/// ``Pacing/realtime`` it ticks 25 times a second. While a reply plays, each tick pulls the reply's
/// next frame at the playout clock: the seconds since the reply's first frame was shown, counted in
/// frames handed out, so the clock waits when a frame is not drawn yet instead of skipping it and
/// losing its audio. When no reply plays, each tick hands out an idle frame. With
/// ``Pacing/unpaced`` the pump hands out every frame as soon as it is drawn.
public actor AvatarEngine {
    /// The package the engine draws.
    public nonisolated let package: AvatarPackage
    /// The options the engine was opened with.
    public nonisolated let options: EngineOptions

    private let queue: DispatchSerialQueue
    private var owned: OwnedHandle?
    private var handle: OpaquePointer? { owned?.pointer }
    private let copier = FrameCopier()
    private var frameSubscribers: [UUID: AsyncStream<AvatarFrame>.Continuation] = [:]
    private var eventSubscribers: [UUID: AsyncStream<EngineEvent>.Continuation] = [:]
    private var pump: Task<Void, Never>?
    private var playout = Playout()
    private var finalStats: EngineStats?
    private var loggedFailures: Set<String> = []

    /// How long a playing reply may wait for its next frame before idle frames fill the gap.
    static let stallLimit: Duration = .milliseconds(500)
    /// Frames a stream keeps for a subscriber that falls behind, in real time: one second.
    static let frameBufferLimit = 25

    /// The serial executor of the actor: its own dispatch queue.
    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    init(handle: OwnedHandle, package: AvatarPackage, options: EngineOptions) {
        self.queue = DispatchSerialQueue(label: "ai.lingospeak.engine", qos: .userInteractive)
        self.owned = handle
        self.package = package
        self.options = options
    }

    deinit {
        pump?.cancel()
        for continuation in frameSubscribers.values { continuation.finish() }
        for continuation in eventSubscribers.values { continuation.finish() }
        if let owned {
            // Closing joins the render thread and ends the metering session, so it is not done on
            // the thread that let the engine go.
            DispatchQueue.global(qos: .utility).async { ls_engine_close(owned.pointer) }
        }
    }

    /// Opens an engine for `package`.
    ///
    /// The package is read and checked, the render thread starts, and with metering on a session
    /// is opened with the LingoSpeak service. This blocks for a moment, so it runs on a background
    /// queue. The models load on the engine's own thread afterwards; idle frames are available at
    /// once, and the first reply waits for the models.
    ///
    /// - Parameters:
    ///   - package: The avatar to draw.
    ///   - options: How to run it.
    /// - Throws: ``LingoSpeakError/refused(_:)`` when metering is on and the service refuses the
    ///   session (no credential, no balance, the plan or the concurrency limit),
    ///   ``LingoSpeakError/notFound(_:)`` when the package or the encoder resource is missing, and
    ///   ``LingoSpeakError/internalFailure(_:)`` for a damaged package or a failed start.
    public static func open(
        _ package: AvatarPackage, options: EngineOptions = EngineOptions()
    ) async throws -> AvatarEngine {
        let path = package.url.path(percentEncoded: false)
        let handle = try await Runtime.runBlocking {
            try options.withCOptions { raw in
                var engine: OpaquePointer?
                try Runtime.check(ls_engine_open(path, raw, &engine))
                guard let engine else {
                    throw LingoSpeakError.internalFailure("the runtime opened no engine")
                }
                return OwnedHandle(pointer: engine)
            }
        }
        return AvatarEngine(handle: handle, package: package, options: options)
    }

    /// Adds audio to the reply being fed, or starts a reply with it. Returns at once.
    ///
    /// A reply ends when ``flushTail()`` is called, or when 0.6 s of its audio is silent; audio
    /// after that starts the next reply.
    ///
    /// A reply's rate is the rate of its first samples, and its frames carry its audio at that
    /// rate. Audio fed to the same reply later at another rate is converted to it.
    ///
    /// - Parameters:
    ///   - samples: Mono float32 samples, in any chunk size.
    ///   - sampleRate: Their rate in hertz: a multiple of 25 (so that 40 ms is a whole number of
    ///     samples) from 8000 to 384000, which every common rate is. Audio at another rate is
    ///     refused, and the refusal is logged.
    public func feed(_ samples: [Float], sampleRate: Int = 16_000) {
        guard let handle, !samples.isEmpty else { return }
        guard let rate = UInt32(exactly: sampleRate), rate > 0 else {
            Log.engine.error("feed: the sample rate \(sampleRate) is not valid")
            return
        }
        let status = samples.withUnsafeBufferPointer { buffer in
            ls_engine_feed(handle, buffer.baseAddress, buffer.count, rate)
        }
        report(status, "feed")
    }

    /// Marks the reply's audio complete: the tail is drawn, and its last frame ends the reply.
    public func flushTail() {
        guard let handle else { return }
        report(ls_engine_flush_tail(handle), "flush_tail")
    }

    /// Stops the reply now. Audio and frames not handed out yet are dropped. If the reply had
    /// started, the next frame is a closing frame (the avatar at rest, with
    /// ``AvatarFrame/endsReply`` set), and idle frames follow.
    public func interrupt() {
        guard let handle else { return }
        report(ls_engine_interrupt(handle), "interrupt")
    }

    /// A new stream of the engine's frames.
    ///
    /// Every call makes its own subscriber, and every subscriber gets every frame, so a view and an
    /// audio player can each have one. The pump runs while any stream is alive; end a stream by
    /// cancelling the task that reads it. In real time a stream keeps up to 25 frames for a reader
    /// that falls behind and then drops the oldest; an unpaced stream keeps them all. The streams
    /// end when the engine shuts down.
    public func frames() -> AsyncStream<AvatarFrame> {
        let policy: AsyncStream<AvatarFrame>.Continuation.BufferingPolicy =
            options.pacing == .unpaced ? .unbounded : .bufferingNewest(Self.frameBufferLimit)
        let (stream, continuation) = AsyncStream.makeStream(
            of: AvatarFrame.self, bufferingPolicy: policy)
        guard handle != nil else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeFrameSubscriber(id) }
        }
        frameSubscribers[id] = continuation
        startPump()
        return stream
    }

    /// A new stream of the engine's events: replies starting and ending, metering refusals and
    /// failures.
    ///
    /// Every call makes its own subscriber that gets every event from then on. Reply events are
    /// made as frames are handed out, so they come while a ``frames()`` stream is read. The streams
    /// end when the engine shuts down.
    public func events() -> AsyncStream<EngineEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: EngineEvent.self)
        guard handle != nil else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeEventSubscriber(id) }
        }
        eventSubscribers[id] = continuation
        startPump()
        return stream
    }

    /// What the engine has done so far, and the timings of its stages.
    ///
    /// After ``shutdown()`` this is the last snapshot taken before the engine closed.
    public var stats: EngineStats {
        guard let handle else { return finalStats ?? EngineStats() }
        return readStats(handle) ?? finalStats ?? EngineStats()
    }

    /// Closes the engine: the pump stops, the streams end, the render thread exits, and the
    /// metering session ends with its last report. Calls after this do nothing.
    ///
    /// Stop a ``VoiceAgent`` that uses the engine before shutting the engine down.
    public func shutdown() {
        guard let handle else { return }
        pump?.cancel()
        pump = nil
        drainEvents(handle)
        finalStats = readStats(handle)
        for continuation in frameSubscribers.values { continuation.finish() }
        for continuation in eventSubscribers.values { continuation.finish() }
        frameSubscribers.removeAll()
        eventSubscribers.removeAll()
        ls_engine_close(handle)
        owned = nil
    }

    /// Ends every engine and agent of the process: their metering sessions send their last
    /// reports, and their threads stop. Call it when the app terminates. The engines and agents
    /// that exist do nothing useful afterwards.
    public nonisolated static func quiesceAll() {
        ls_shutdown()
    }

    /// Creates the runtime's agent on this engine, so that the agent's replies are drawn on its
    /// frames. The engine's handle is used here, on the actor, so the call cannot overlap another
    /// call on the engine; it blocks the actor while the agent loads its models.
    func makeAgent(configJSON: String) throws -> OwnedHandle {
        guard let handle else {
            throw LingoSpeakError.invalidArgument("the avatar engine is shut down")
        }
        var agent: OpaquePointer?
        try Runtime.check(ls_agent_create(configJSON, handle, &agent))
        guard let agent else {
            throw LingoSpeakError.internalFailure("the runtime made no agent")
        }
        return OwnedHandle(pointer: agent)
    }

    // MARK: - The pump

    private func removeFrameSubscriber(_ id: UUID) {
        frameSubscribers[id] = nil
    }

    private func removeEventSubscriber(_ id: UUID) {
        eventSubscribers[id] = nil
    }

    private func startPump() {
        guard pump == nil, handle != nil else { return }
        let interval: Duration =
            options.pacing == .realtime ? .milliseconds(40) : .milliseconds(5)
        pump = Task.detached(priority: .high) { [weak self] in
            let clock = ContinuousClock()
            var deadline = clock.now
            while !Task.isCancelled {
                guard let self, await self.pumpStep() else { return }
                deadline += interval
                let now = clock.now
                if deadline < now - .milliseconds(200) {
                    // Far behind (the machine stalled): start the ticks again from now. No frame is
                    // skipped; the reply simply resumes.
                    deadline = now
                }
                if deadline > now {
                    try? await Task.sleep(until: deadline, clock: clock)
                }
            }
        }
    }

    /// One tick: hands out the frame that is due and the events. Returns false when the pump
    /// should stop, because the engine is closed or nobody listens.
    private func pumpStep() -> Bool {
        guard let handle, !(frameSubscribers.isEmpty && eventSubscribers.isEmpty) else {
            pump = nil
            return false
        }
        let now = ContinuousClock.now
        if !frameSubscribers.isEmpty {
            switch options.pacing {
            case .realtime: realtimeStep(handle, now: now)
            case .unpaced: unpacedStep(handle, now: now)
            }
        }
        drainEvents(handle)
        return true
    }

    private func realtimeStep(_ handle: OpaquePointer, now: ContinuousClock.Instant) {
        switch pull(handle, played: playout.played) {
        case .frame(let frame):
            playout.shown(frame)
            publish(frame)
        case .nothing where playout.replyActive:
            // The reply's next frame is not drawn yet. Wait for it; fill a long wait with idle
            // frames so that the avatar never freezes.
            let since = playout.stalledSince ?? now
            playout.stalledSince = since
            if now - since >= Self.stallLimit {
                publishIdle(handle)
            }
        case .nothing, .failed:
            publishIdle(handle)
        }
    }

    private func unpacedStep(_ handle: OpaquePointer, now: ContinuousClock.Instant) {
        var handedOut = 0
        while handedOut < 64, case .frame(let frame) = pull(handle, played: playout.played) {
            playout.shown(frame)
            publish(frame)
            handedOut += 1
        }
        let idleDue = playout.lastIdle.map { now - $0 >= .milliseconds(40) } ?? true
        if handedOut == 0, !playout.replyActive, idleDue {
            publishIdle(handle)
            playout.lastIdle = now
        }
    }

    private enum Pulled {
        case frame(AvatarFrame)
        case nothing
        case failed
    }

    private func pull(_ handle: OpaquePointer, played: Double) -> Pulled {
        var raw = ls_frame()
        let status = ls_engine_pull_frame(handle, played, &raw)
        switch status {
        case Status.ok:
            do {
                return .frame(try copier.copy(raw))
            } catch {
                logOnce("pull", error)
                return .failed
            }
        case Status.notFound:
            return .nothing
        default:
            logOnce("pull", LingoSpeakError(status: status, message: Runtime.lastError()))
            return .failed
        }
    }

    private func publishIdle(_ handle: OpaquePointer) {
        var raw = ls_frame()
        let status = ls_engine_idle_frame(handle, &raw)
        guard status == Status.ok else {
            logOnce("idle_frame", LingoSpeakError(status: status, message: Runtime.lastError()))
            return
        }
        do {
            publish(try copier.copy(raw))
        } catch {
            logOnce("idle_frame", error)
        }
    }

    private func publish(_ frame: AvatarFrame) {
        for (id, continuation) in frameSubscribers {
            if case .terminated = continuation.yield(frame) {
                frameSubscribers[id] = nil
            }
        }
    }

    private func drainEvents(_ handle: OpaquePointer) {
        // A bounded loop: events are few, and a tick must stay short.
        for _ in 0..<64 {
            switch Runtime.poll({ ls_engine_poll_event(handle, $0) }) {
            case .empty:
                return
            case .failure(let error):
                logOnce("poll_event", error)
                return
            case .value(let json):
                guard let event = EngineEvent(json: json) else {
                    Log.engine.debug("an engine event was not read: \(json, privacy: .public)")
                    continue
                }
                if case .failed(let message) = event {
                    Log.engine.error("the engine failed: \(message, privacy: .public)")
                }
                for (id, continuation) in eventSubscribers {
                    if case .terminated = continuation.yield(event) {
                        eventSubscribers[id] = nil
                    }
                }
            }
        }
    }

    private func readStats(_ handle: OpaquePointer) -> EngineStats? {
        do {
            let json = try Runtime.takeString { ls_engine_stats(handle, $0) }
            return try Runtime.decode(EngineStats.self, from: json)
        } catch {
            logOnce("stats", error)
            return nil
        }
    }

    private func report(_ status: Int32, _ call: String) {
        guard status != Status.ok else { return }
        let error = LingoSpeakError(status: status, message: Runtime.lastError())
        Log.engine.error("\(call, privacy: .public) failed: \(error.message, privacy: .public)")
    }

    /// Logs a failure of a call made on every tick once, not 25 times a second.
    private func logOnce(_ call: String, _ error: any Error) {
        let key = "\(call): \(error)"
        guard loggedFailures.insert(key).inserted else { return }
        Log.engine.error("\(call, privacy: .public) failed: \(String(describing: error), privacy: .public)")
    }
}

/// The pump's view of the reply being shown.
struct Playout {
    /// Whether a reply is playing: its first frame was shown and its last was not.
    var replyActive = false
    /// The playout clock to pull the next frame with: the middle of the next frame's 40 ms slot.
    var nextPlayed = 0.0
    /// Since when the next frame of the playing reply has been missing.
    var stalledSince: ContinuousClock.Instant?
    /// When the last idle frame was handed out, for unpaced engines.
    var lastIdle: ContinuousClock.Instant?

    /// The seconds of the reply to pull at: 0 while no reply plays, which hands out a reply's first
    /// frame as soon as it is drawn.
    var played: Double { replyActive ? nextPlayed : 0 }

    /// Follows the reply clock from a frame that was handed out.
    mutating func shown(_ frame: AvatarFrame) {
        stalledSince = nil
        if frame.endsReply {
            replyActive = false
            nextPlayed = 0
        } else if let audioTime = frame.audioTime {
            replyActive = true
            nextPlayed = audioTime + 1.5 / 25
        }
    }
}
