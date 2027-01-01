import CoreVideo
import Foundation
import LingoSpeakCore

/// A live avatar: audio in, frames out at 25 a second, each frame with the 40 ms of audio it shows.
///
/// Open an engine for a package, subscribe to its ``frames()``, and feed it audio. Until audio
/// arrives, and between replies, the frames are idle: the film plays on as filmed, with its mouth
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
/// blocks. The one exception is a voice agent's creation, which takes the handle off the actor for
/// the few seconds its models load (the runtime only takes a reference to the engine there), so
/// that the avatar keeps moving meanwhile; the engine is not closed until it is handed back.
///
/// ## The frame pump
///
/// While a stream from ``frames()`` or ``events()`` is alive, or a voice agent is speaking through
/// the engine, a pump runs.
///
/// With a voice agent, the agent's audio player is the clock. The pump pulls each reply frame a
/// little ahead of the player, schedules the frame's audio at an exact time on the player's
/// timeline, and hands the frame out when the player is heard reaching that time, so the picture
/// and the sound come from one timeline. The reply's place on the timeline is fixed once it
/// starts and never moves: a frame drawn late still has its sound scheduled back to back with
/// the sound before it, and its picture is dropped when the sound has already been heard too
/// long ago, so the mouth catches up instead of the voice stopping.
///
/// Otherwise, with ``Pacing/realtime``, the pump ticks 25 times a second. While a reply plays, each
/// tick pulls the reply's next frame at the playout clock: the seconds since the reply's first frame
/// was shown, counted in frames handed out, so the clock waits when a frame is not drawn yet instead
/// of skipping it and losing its audio. While a reply plays, a tick whose frame is not drawn yet
/// hands out nothing, so the last picture holds instead of an idle (rest) picture showing inside
/// the reply; idle frames are handed out only while no reply plays. The player-driven pump follows
/// the same rule. With ``Pacing/unpaced`` the pump hands out every frame as soon as it is drawn.
///
/// In real time, a reply whose sound runs out before it is ended goes on in silence: after a short
/// wait the runtime draws the gap as silent reply frames, the mouth closed and the avatar still
/// moving, and after two seconds it raises ``EngineEvent/stalled``. The reply stays open until it
/// is ended (``flushTail()``, ``interrupt()``).
public actor AvatarEngine {
    /// The package the engine draws.
    public nonisolated let package: AvatarPackage
    /// The options the engine was opened with.
    public nonisolated let options: EngineOptions

    private let queue: DispatchSerialQueue
    private var owned: OwnedHandle?
    /// The handle for calls on the actor; `nil` once the engine is shut down, even while a lent
    /// handle keeps it from being closed.
    private var handle: OpaquePointer? { closePending ? nil : owned?.pointer }
    private let copier = FrameCopier()
    private var frameSubscribers: [UUID: FrameSubscriber] = [:]
    private var eventSubscribers: [UUID: AsyncStream<EngineEvent>.Continuation] = [:]
    private var pump: Task<Void, Never>?
    private var playout = Playout()
    private var output: (any PlayoutOutput)?
    private var driven = DrivenPlayout()
    private var heardPos = HeardPosition()
    private var leases = 0
    private var closePending = false
    private var finalStats: EngineStats?
    /// Repeated pictures made for subscribers since the engine opened, counted in `publish`
    /// where a dropped picture is replaced with the last kept one. Reported through
    /// ``EngineStats/repeatedPictures``; the runtime reports no such figure.
    private var repeatedPictureCount = 0
    private var loggedFailures: Set<String> = []

    /// Distinct pictures a subscriber's backlog keeps for a reader that falls behind: one
    /// second at 25 fps. Beyond this many, the oldest frames arrive carrying the last kept
    /// picture repeated, their audio intact. See ``frames()``.
    static let frameBufferLimit = 25

    /// One `frames()` subscriber's backlog: the frames handed out faster than its reader took
    /// them, the reader's suspended pull (there is one only while the backlog is empty), and
    /// the picture counts the bound is kept and measured by.
    struct FrameSubscriber: @unchecked Sendable {
        var queue: [AvatarFrame] = []
        /// Index of the oldest undelivered frame in `queue`; the consumed prefix is dropped
        /// in batches, so delivering from a long backlog stays flat instead of shifting
        /// the whole queue per frame.
        var head = 0
        /// Absolute index in `queue` of the oldest undelivered frame still carrying its own
        /// picture, or `nil` when there is none: where the next picture drop starts, kept
        /// current as frames are delivered and dropped so a long pause costs no rescans.
        var firstPicture: Int?
        /// The last picture this subscriber was handed with a frame of its own, repeated on
        /// frames whose own picture is dropped, and that picture's place in the film.
        /// Kept across an empty backlog.
        var lastKeptPicture: CVPixelBuffer?
        var lastKeptFilmIndex = 0
        var waiters: [CheckedContinuation<AvatarFrame?, Never>] = []
        var finished = false
        var bufferedPictures = 0
        var bufferedPictureBytes = 0
        var peakBufferedPictures = 0
        var peakBufferedPictureBytes = 0
        var droppedPictures = 0

        /// Frames handed out but not yet delivered to the reader.
        var backlogCount: Int { queue.count - head }
    }

    /// With a player as the clock: the least time between scheduling audio and the player
    /// reaching it, which covers the device's render-ahead and the pump's own delays.
    static let leadSeconds = 0.06
    /// With a player as the clock: how far ahead of the player the frames' audio is kept
    /// scheduled. The pictures wait for the player, so this adds no offset between them and
    /// no delay to the first word, which still starts at ``leadSeconds``. Keeping a second
    /// of sound scheduled ahead absorbs a drawn-late frame without the player running dry.
    static let aheadSeconds = 1.0
    /// With a player as the clock: a picture whose sound was already heard more than this
    /// long ago when it would be shown is dropped instead, so the mouth is back within
    /// this lag after a stall. The sound still plays, back to back with its neighbours.
    static let latePictureSeconds = 0.08
    /// With a player as the clock: how often the pump looks at it.
    static let drivenTick: Duration = .milliseconds(5)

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
        for subscriber in frameSubscribers.values {
            for waiter in subscriber.waiters { waiter.resume(returning: nil) }
        }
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
                if options.pictureStride != 1 {
                    let status = ls_engine_set_picture_stride(
                        engine, UInt32(clamping: options.pictureStride))
                    do {
                        try Runtime.check(status)
                    } catch {
                        ls_engine_close(engine)
                        throw error
                    }
                }
                return OwnedHandle(pointer: engine)
            }
        }
        return AvatarEngine(handle: handle, package: package, options: options)
    }

    /// Adds audio to the reply being fed, or starts a reply with it. Returns at once.
    ///
    /// A reply ends when ``flushTail()`` is called, or when 0.6 s of its audio is silent; audio
    /// after that starts the next reply. End every reply, with ``flushTail()`` or ``interrupt()``:
    /// one that only stops being fed stays open, and in real time goes on in silence for good.
    ///
    /// A reply's rate is the rate of its first samples, and its frames carry its audio at that
    /// rate. Audio fed to the same reply later at another rate is converted to it.
    ///
    /// Audio fed before the models have loaded is kept and drawn once they are ready, so the
    /// first reply can wait for the load. ``EngineStats/ready`` reports that moment.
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

    /// Changes ``EngineOptions/pictureStride`` during a call, mid-reply too: from the next
    /// picture on, without a jump. A value that is not 1 or 2 is refused, and the refusal is
    /// logged.
    public func setPictureStride(_ stride: Int) {
        guard let handle else { return }
        report(
            ls_engine_set_picture_stride(handle, UInt32(clamping: stride)), "set_picture_stride")
    }

    /// Stops the reply now. Audio and frames not handed out yet are dropped. If the reply had
    /// started, the next frames are a few closing pictures of silence (the film as it is, for a
    /// package whose film runs on), the last with ``AvatarFrame/endsReply`` set, and idle
    /// frames follow.
    public func interrupt() {
        guard let handle else { return }
        report(ls_engine_interrupt(handle), "interrupt")
    }

    /// A new stream of the engine's frames.
    ///
    /// Every call makes its own subscriber, and every subscriber gets every frame, so a view and an
    /// audio player can each have one. The pump runs while any stream is alive; end a stream by
    /// cancelling the task that reads it, or by dropping the stream once reading stops.
    ///
    /// Audio is never dropped for a slow reader, in either pacing: every frame the pump hands out
    /// is delivered, with its 40 ms of audio, in order, however long the reader stood still, so no
    /// part of a reply is lost. Pictures are bounded instead of the frames that carry them: a
    /// subscriber's backlog keeps at most ``frameBufferLimit`` distinct pictures (25 frames, one
    /// second at 25 fps), and when a reader is further behind than that, the oldest pictures are
    /// dropped first and those frames arrive carrying the last kept picture repeated instead
    /// (the same buffer, no copy), with their own audio: the last picture shown simply holds
    /// until a kept picture arrives. Picture memory per subscriber therefore stays at most 25
    /// distinct pictures, about 25 MB at 512 by 512 BGRA (each picture is `width` by `height`
    /// by 4 bytes; a repeated picture retains nothing new), while the unread audio itself
    /// necessarily accumulates at 40 ms a frame, about 2.6 KB a frame at 16 kHz, until the
    /// reader reads it or the stream ends. Cancelling the reading task ends the stream and
    /// frees its backlog. The streams end when the engine shuts down, after the frames already
    /// queued have been delivered. Every replacement of a dropped picture is counted at the
    /// moment it is made, in ``EngineStats/repeatedPictures``.
    public func frames() -> AsyncStream<AvatarFrame> {
        guard handle != nil else {
            return AsyncStream(unfolding: { nil as AvatarFrame? })
        }
        let id = UUID()
        frameSubscribers[id] = FrameSubscriber()
        startPump()
        // The token lives as long as the stream does: dropping the stream (or cancelling the
        // task that reads it to the end) drops the token, and its deinit ends the backlog.
        let token = FrameSubscriberToken { [weak self] in
            Task { await self?.removeFrameSubscriber(id) }
        }
        // Demand-driven: the next frame is pulled only when the reader asks for it, so a reader
        // that stands still leaves its backlog in the subscriber above, where the picture bound
        // is kept, instead of in a stream buffer no bound could reach into.
        return AsyncStream(unfolding: { [weak self] in
            _ = token
            guard let self else { return nil }
            return await withTaskCancellationHandler {
                await self.nextFrame(id)
            } onCancel: {
                Task { await self.cancelFrameWaiter(id) }
            }
        })
    }

    /// A new stream of the engine's events: replies starting and ending, metering refusals,
    /// stalls and failures.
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
        var result: EngineStats
        if let handle, let read = readStats(handle) {
            result = read
        } else {
            result = finalStats ?? EngineStats()
        }
        // The runtime reports no repeated-picture figure: the count made in `publish` stands.
        result.repeatedPictures = repeatedPictureCount
        return result
    }

    /// How much of the played sound the listener has heard, in seconds, across every timeline reset.
    public var heardPosition: Double {
        heardPos.seconds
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
        finishFrameSubscribers()
        for continuation in eventSubscribers.values { continuation.finish() }
        eventSubscribers.removeAll()
        output = nil
        driven = DrivenPlayout()
        heardPos = HeardPosition()
        if leases > 0 {
            // A voice agent is being created with the handle: it is closed when handed back.
            closePending = true
            return
        }
        ls_engine_close(handle)
        owned = nil
        copier.releasePool()
    }

    /// Ends every engine and agent of the process: their metering sessions send their last
    /// reports, and their threads stop. Call it when the app terminates. The engines and agents
    /// that exist do nothing useful afterwards.
    public nonisolated static func quiesceAll() {
        ls_shutdown()
    }

    /// Lends the engine's handle for a voice agent's creation, which runs off the actor while the
    /// agent's models load. The runtime only takes a reference to the engine there, so the pump
    /// keeps going. Until ``returnHandle()``, the engine is not closed: a shutdown meanwhile
    /// closes it when the handle comes back.
    func lendHandle() throws -> OwnedHandle {
        guard let owned, !closePending else {
            throw LingoSpeakError.invalidArgument("the avatar engine is shut down")
        }
        leases += 1
        return owned
    }

    /// Takes back a handle from ``lendHandle()``, and closes the engine if it was shut down
    /// meanwhile.
    func returnHandle() {
        leases = max(0, leases - 1)
        if leases == 0, closePending, let owned {
            ls_engine_close(owned.pointer)
            self.owned = nil
            closePending = false
            copier.releasePool()
        }
    }

    /// Makes a player the clock of the frames: the pump schedules each reply frame's audio on it,
    /// and hands the frame out when the player is heard reaching it.
    func attachOutput(_ output: any PlayoutOutput) {
        guard handle != nil else { return }
        self.output = output
        driven = DrivenPlayout()
        startPump()
    }

    /// Stops using `output` as the clock. Pictures that waited for it are dropped.
    func detachOutput(_ output: any PlayoutOutput) {
        guard let current = self.output, current === output else { return }
        self.output = nil
        driven = DrivenPlayout()
        playout = Playout()
    }

    // MARK: - The pump

    /// Ends a subscriber whose stream was dropped: its backlog is freed at once.
    private func removeFrameSubscriber(_ id: UUID) {
        guard let subscriber = frameSubscribers.removeValue(forKey: id) else { return }
        for waiter in subscriber.waiters { waiter.resume(returning: nil) }
    }

    /// Marks every subscriber finished (engine shutdown): suspended pulls end, and queued
    /// frames are still delivered before the stream ends. Subscribers stay in the table so
    /// a late pull can drain them; dropping the stream removes them.
    private func finishFrameSubscribers() {
        for id in Array(frameSubscribers.keys) {
            guard var subscriber = frameSubscribers[id] else { continue }
            subscriber.finished = true
            let waiters = subscriber.waiters
            subscriber.waiters = []
            frameSubscribers[id] = subscriber
            for waiter in waiters { waiter.resume(returning: nil) }
        }
    }

    /// The reader's pull: the oldest queued frame, or a suspension until the pump hands one
    /// out, when the backlog is empty. `nil` ends the stream: the subscriber is gone or
    /// finished and drained, or the reading task was cancelled (`cancelFrameWaiter`).
    private func nextFrame(_ id: UUID) async -> AvatarFrame? {
        guard var subscriber = frameSubscribers[id] else { return nil }
        if subscriber.head < subscriber.queue.count {
            let frame = subscriber.queue[subscriber.head]
            subscriber.head += 1
            if !frame.isRepeat {
                subscriber.bufferedPictures -= 1
                subscriber.bufferedPictureBytes -= Self.pictureBytes(frame.pixelBuffer)
                subscriber.lastKeptPicture = frame.pixelBuffer
                subscriber.lastKeptFilmIndex = frame.filmIndex
                if subscriber.firstPicture == subscriber.head - 1 {
                    subscriber.firstPicture = Self.firstPicture(
                        in: subscriber.queue, from: subscriber.head)
                }
            }
            if subscriber.head == subscriber.queue.count {
                subscriber.queue.removeAll(keepingCapacity: true)
                subscriber.head = 0
                subscriber.firstPicture = nil
            } else if subscriber.head >= 1024 {
                subscriber.queue.removeFirst(subscriber.head)
                subscriber.firstPicture = subscriber.firstPicture.map { $0 - subscriber.head }
                subscriber.head = 0
            }
            frameSubscribers[id] = subscriber
            return frame
        }
        guard !subscriber.finished else { return nil }
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<AvatarFrame?, Never>) in
            var waiting = frameSubscribers[id] ?? FrameSubscriber()
            waiting.waiters.append(continuation)
            frameSubscribers[id] = waiting
        }
    }

    /// A cancelled reader pull: ends its stream, so nothing more accumulates for it.
    private func cancelFrameWaiter(_ id: UUID) {
        guard var subscriber = frameSubscribers[id], !subscriber.finished else { return }
        subscriber.finished = true
        let waiters = subscriber.waiters
        subscriber.waiters = []
        frameSubscribers[id] = subscriber
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    /// The byte size of a picture buffer: its rows times its height.
    private static func pictureBytes(_ picture: CVPixelBuffer) -> Int {
        CVPixelBufferGetBytesPerRow(picture) * CVPixelBufferGetHeight(picture)
    }

    /// The index of the first frame in `queue` at or after `start` still carrying its own
    /// picture (a repeated picture is not a kept one).
    private static func firstPicture(in queue: [AvatarFrame], from start: Int) -> Int? {
        queue[start...].firstIndex(where: { !$0.isRepeat })
    }

    /// Each subscriber's picture backlog now and at its peak, for tests: the counts the
    /// ``frameBufferLimit`` bound is kept by, measured where the backlog is held.
    func frameBufferStats() -> [FrameBufferStats] {
        frameSubscribers.values.map {
            FrameBufferStats(
                bufferedFrames: $0.backlogCount,
                bufferedPictures: $0.bufferedPictures,
                bufferedPictureBytes: $0.bufferedPictureBytes,
                peakBufferedPictures: $0.peakBufferedPictures,
                peakBufferedPictureBytes: $0.peakBufferedPictureBytes,
                droppedPictures: $0.droppedPictures)
        }
    }

    private func removeEventSubscriber(_ id: UUID) {
        eventSubscribers[id] = nil
    }

    private func startPump() {
        guard pump == nil, handle != nil else { return }
        pump = Task.detached(priority: .high) { [weak self] in
            let clock = ContinuousClock()
            var deadline = clock.now
            while !Task.isCancelled {
                guard let self, let interval = await self.pumpStep() else { return }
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

    /// One tick: hands out the frames that are due and the events. Returns the time until the
    /// next tick, or `nil` when the pump should stop because the engine is closed or nobody listens.
    private func pumpStep() async -> Duration? {
        let listening = !(frameSubscribers.isEmpty && eventSubscribers.isEmpty)
        guard let handle, listening || output != nil else {
            pump = nil
            return nil
        }
        let now = ContinuousClock.now
        let interval: Duration
        if let output {
            drivenStep(handle, output: output, now: now)
            interval = Self.drivenTick
        } else if frameSubscribers.isEmpty {
            interval = .milliseconds(40)
        } else {
            switch options.pacing {
            case .realtime:
                realtimeStep(handle, now: now)
                interval = .milliseconds(40)
            case .unpaced:
                await unpacedStep(handle, now: now)
                interval = .milliseconds(5)
            }
        }
        drainEvents(handle)
        return interval
    }

    /// Reads the player and folds the reading into ``heardPosition``.
    private func pollReading(_ output: any PlayoutOutput) -> PlayoutReading? {
        guard let reading = output.reading() else { return nil }
        heardPos.observe(reading)
        return reading
    }

    /// One tick with a player as the clock.
    ///
    /// Pictures whose audio the player is heard reaching are handed out, except a picture
    /// whose sound was heard more than ``latePictureSeconds`` ago, which is dropped so the
    /// mouth catches up. Then reply frames are pulled while the audio already scheduled
    /// ends within ``aheadSeconds`` of the player, and each frame's audio is scheduled back
    /// to back after the audio already scheduled, at its place on the timeline: the reply's
    /// start plus the frame's audio time, and never before the end of the previous frame's
    /// sound. That start is fixed once the reply starts. A frame drawn late is scheduled at
    /// the end of the previous sound (already due, so the player plays it as soon as it can)
    /// rather than moving the whole reply later and leaving silence inside it, and the
    /// engine is asked for the reply's next frame only, so no frame's sound is skipped.
    private func drivenStep(
        _ handle: OpaquePointer, output: any PlayoutOutput, now: ContinuousClock.Instant
    ) {
        guard var reading = pollReading(output) else {
            // The player is not playing yet. Held pictures still come first, in
            // pull order, and a reply that has stopped delivering is still
            // reported below; only the genuine (no-reply) idle is unconditional
            // here, as the player's heard time is not available to gate it.
            drainHeld(now: now)
            fillDrivenGap(handle, now: now, genuineIdleDue: true)
            return
        }
        if reading.generation != driven.generation {
            driven.reset(for: reading)
        }
        // The pictures whose sound is being heard, from half a tick before, so that they come
        // as close to their sound as the ticks allow.
        let showUntil = reading.heard + Self.drivenTick.seconds / 2 * reading.rate
        while let first = driven.pending.first, let time = first.playoutTime,
            showUntil >= time.sample
        {
            driven.pending.removeFirst()
            if !first.endsReply,
                reading.heard - time.sample > Self.latePictureSeconds * time.rate
            {
                // The sound is already heard well past this picture: drop the picture
                // (the last one holds) and keep only pictures back in step with the sound.
                continue
            }
            publish(first)
            if first.audioTime != nil {
                driven.stall.noteFrame(at: now)
            }
        }
        // Pictures pulled while the player could not prepare a timeline were held
        // behind the pending ones; with the pending queue drained they come now,
        // still ahead of anything pulled this tick.
        drainHeld(now: now)
        // The frames whose sound must be scheduled now.
        var pulled = 0
        while pulled < 16 {
            if driven.replyActive, !driven.needsAnchor,
                driven.scheduledThrough > reading.output + Self.aheadSeconds * reading.rate
            {
                break
            }
            let played = driven.replyActive ? driven.nextTime + 0.02 : 0
            guard case .frame(let frame) = pull(handle, played: played) else { break }
            pulled += 1
            guard let audioTime = frame.audioTime else {
                // The closing frame of an interrupted reply: the reply's sound and the pictures
                // waiting for it are dropped, and the avatar comes to rest now.
                output.flush()
                driven.pending.removeAll()
                driven.held.removeAll()
                driven.replyActive = false
                publish(frame)
                guard let fresh = pollReading(output) else { return }
                reading = fresh
                driven.reset(for: fresh)
                continue
            }
            if !driven.replyActive || driven.needsAnchor || audioTime == 0 {
                guard let fresh = output.prepare(rate: frame.audioRate) else {
                    // No timeline to schedule this frame's sound on. Hold its
                    // picture behind the pending ones instead of showing it
                    // ahead of them.
                    driven.held.append(frame)
                    continue
                }
                heardPos.observe(fresh)
                if fresh.generation != driven.generation {
                    driven.reset(for: fresh)
                }
                reading = fresh
                let start = max(
                    reading.output + Self.leadSeconds * reading.rate, driven.scheduledThrough)
                driven.anchor = start - audioTime * reading.rate
                driven.rate = reading.rate
                driven.replyActive = true
                driven.needsAnchor = false
            }
            // The reply's start never moves once set. This frame's sound goes back to
            // back after the sound already scheduled: at its own place on the timeline
            // when that is still ahead of it, otherwise at the end of the previous sound,
            // which the player plays as soon as it can. No silence is inserted inside the
            // reply for a late frame, and no frame's sound is skipped.
            let start = max(
                driven.anchor + audioTime * driven.rate, driven.scheduledThrough)
            output.schedule(frame.audio, at: start)
            driven.scheduledThrough = start + Double(frame.audio.frameLength)
            driven.nextTime = audioTime + 0.04
            if frame.endsReply
                || reading.heard - start <= Self.latePictureSeconds * driven.rate
            {
                driven.pending.append(frame.playing(at: start, rate: driven.rate))
            }
            // Otherwise the picture is already too late for its sound: it is dropped
            // (the last picture holds) while its sound plays above, so the mouth
            // catches up within ``latePictureSeconds`` instead of lagging for good.
            if frame.endsReply {
                driven.replyActive = false
            }
        }
        fillDrivenGap(handle, now: now, genuineIdleDue: reading.heard >= driven.scheduledThrough)
    }

    /// Hands out the held pictures in pull order once the pending queue has
    /// drained, in both player states, so they never wait for a player reading
    /// to appear. A held frame that ends a reply ends it here too.
    private func drainHeld(now: ContinuousClock.Instant) {
        for frame in driven.drainHeld() {
            publish(frame)
            if frame.audioTime != nil {
                driven.stall.noteFrame(at: now)
            }
        }
    }

    /// Fills a tick with no new reply frame: genuine idle while no reply
    /// plays; while a reply plays the picture holds, and a long stall is
    /// reported once.
    private func fillDrivenGap(
        _ handle: OpaquePointer, now: ContinuousClock.Instant, genuineIdleDue: Bool
    ) {
        switch driven.gapAction(at: now, genuineIdleDue: genuineIdleDue) {
        case .hold:
            break
        case .genuineIdle:
            idleIfDue(handle, now: now)
        case .reportStall:
            publishEvent(.stalled)
        }
    }

    /// Hands out an idle frame when 40 ms have passed since the last one.
    private func idleIfDue(_ handle: OpaquePointer, now: ContinuousClock.Instant) {
        if let last = driven.lastIdle, now - last < .milliseconds(40) {
            return
        }
        driven.lastIdle = now
        publishIdle(handle)
    }

    private func realtimeStep(_ handle: OpaquePointer, now: ContinuousClock.Instant) {
        switch pull(handle, played: playout.played) {
        case .frame(let frame):
            playout.shown(frame, at: now)
            publish(frame)
        case .nothing, .failed:
            // The reply's next frame is not drawn yet. While a reply plays the
            // last picture holds, and a long stall is reported once. Only while
            // no reply plays does idle fill in.
            switch playout.missingAction(at: now) {
            case .hold:
                break
            case .genuineIdle:
                publishIdle(handle)
            case .reportStall:
                publishEvent(.stalled)
            }
        }
    }

    private func unpacedStep(_ handle: OpaquePointer, now: ContinuousClock.Instant) async {
        var handedOut = 0
        while handedOut < 64, case .frame(let frame) = pull(handle, played: playout.played) {
            playout.shown(frame, at: now)
            // A pull was waiting: let its reader take this frame and ask for the next one
            // before handing out more, so a burst does not look like a reader a second
            // behind and lose pictures it is about to show.
            if publish(frame) {
                await Task.yield()
            }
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

    /// Pulls one frame from the engine in the one native call, copying it out of the engine's
    /// memory before the next pull. `nil` when no frame is due yet; throws when the pull fails.
    /// `played` is the reply time to pull at, as the pump passes it.
    private func pullFrame(_ handle: OpaquePointer, played: Double) throws -> AvatarFrame? {
        var raw = ls_frame()
        let status = ls_engine_pull_frame(handle, played, &raw)
        switch status {
        case Status.ok:
            return try copier.copy(raw)
        case Status.notFound:
            return nil
        default:
            throw LingoSpeakError(status: status, message: Runtime.lastError())
        }
    }

    /// Pulls the next reply frame now, without the pump: `nil` when none is drawn yet.
    ///
    /// Used by ``OfflineRender``, which asks again only when its reader is ready, so a reader
    /// that stands still loses no picture and gets none repeated. No pump starts here.
    func pullNextFrame() throws -> AvatarFrame? {
        guard let handle else { return nil }
        return try pullFrame(handle, played: 0)
    }

    private func pull(_ handle: OpaquePointer, played: Double) -> Pulled {
        do {
            if let frame = try pullFrame(handle, played: played) {
                return .frame(frame)
            }
            return .nothing
        } catch {
            logOnce("pull", error)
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

    private func publishEvent(_ event: EngineEvent) {
        for (id, continuation) in eventSubscribers {
            if case .terminated = continuation.yield(event) {
                eventSubscribers[id] = nil
            }
        }
    }

    /// Hands a frame to every subscriber: straight to a waiting pull when there is one,
    /// otherwise onto the subscriber's backlog, its picture dropped (oldest first, the
    /// last kept picture repeated in its place) once the backlog holds more than
    /// ``frameBufferLimit`` distinct pictures. Returns whether a pull was waiting.
    /// Audio is never dropped here: a queued frame keeps its audio whole.
    @discardableResult
    private func publish(_ frame: AvatarFrame) -> Bool {
        var servedWaiter = false
        for id in Array(frameSubscribers.keys) {
            guard var subscriber = frameSubscribers[id], !subscriber.finished else { continue }
            if !subscriber.waiters.isEmpty {
                let waiter = subscriber.waiters.removeFirst()
                subscriber.lastKeptPicture = frame.pixelBuffer
                subscriber.lastKeptFilmIndex = frame.filmIndex
                frameSubscribers[id] = subscriber
                waiter.resume(returning: frame)
                servedWaiter = true
                continue
            }
            if subscriber.head == subscriber.queue.count, !subscriber.queue.isEmpty {
                subscriber.queue.removeAll(keepingCapacity: true)
                subscriber.head = 0
                subscriber.firstPicture = nil
            }
            let appended = subscriber.queue.count
            subscriber.queue.append(frame)
            if !frame.isRepeat {
                subscriber.bufferedPictures += 1
                subscriber.bufferedPictureBytes += Self.pictureBytes(frame.pixelBuffer)
                if subscriber.firstPicture == nil {
                    subscriber.firstPicture = appended
                }
            }
            while subscriber.bufferedPictures > Self.frameBufferLimit,
                let oldest = subscriber.firstPicture
            {
                // The last kept picture stands in for the dropped one: the newest kept
                // picture in the backlog until this subscriber has been handed one of
                // its own, frozen then so every frame dropped in the same pause repeats
                // the one picture. A repeat retains no new buffer and counts nothing.
                let repeated: CVPixelBuffer
                let repeatedFilmIndex: Int
                if let kept = subscriber.lastKeptPicture {
                    repeated = kept
                    repeatedFilmIndex = subscriber.lastKeptFilmIndex
                } else if let newest = subscriber.queue.last(where: { !$0.isRepeat }) {
                    repeated = newest.pixelBuffer
                    repeatedFilmIndex = newest.filmIndex
                    subscriber.lastKeptPicture = repeated
                    subscriber.lastKeptFilmIndex = repeatedFilmIndex
                } else {
                    break
                }
                let dropped = subscriber.queue[oldest]
                subscriber.bufferedPictureBytes -= Self.pictureBytes(dropped.pixelBuffer)
                subscriber.bufferedPictures -= 1
                subscriber.droppedPictures += 1
                repeatedPictureCount += 1
                subscriber.queue[oldest] = dropped.withRepeatedPicture(
                    repeated, filmIndex: repeatedFilmIndex)
                subscriber.firstPicture = Self.firstPicture(
                    in: subscriber.queue, from: oldest + 1)
            }
            subscriber.peakBufferedPictures = max(
                subscriber.peakBufferedPictures, subscriber.bufferedPictures)
            subscriber.peakBufferedPictureBytes = max(
                subscriber.peakBufferedPictureBytes, subscriber.bufferedPictureBytes)
            frameSubscribers[id] = subscriber
        }
        return servedWaiter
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
                publishEvent(event)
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

/// One subscriber's picture backlog, as measured in ``AvatarEngine/frameBufferStats()``:
/// frames and pictures held now, their peaks since the subscriber arrived, and how many
/// pictures were dropped to keep the bound.
struct FrameBufferStats: Equatable {
    var bufferedFrames: Int
    var bufferedPictures: Int
    var bufferedPictureBytes: Int
    var peakBufferedPictures: Int
    var peakBufferedPictureBytes: Int
    var droppedPictures: Int
}

/// Lives as long as a `frames()` stream does: the stream's pull closure retains it, and
/// dropping the stream drops it, so its deinit ends the subscriber's backlog.
private final class FrameSubscriberToken: @unchecked Sendable {
    private let onDrop: @Sendable () -> Void

    init(onDrop: @escaping @Sendable () -> Void) {
        self.onDrop = onDrop
    }

    deinit {
        onDrop()
    }
}

extension Duration {
    /// The duration in seconds.
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// The pump's view of the reply being shown.
struct Playout {
    /// Whether a reply is playing: its first frame was shown and its last was not.
    var replyActive = false
    /// The playout clock to pull the next frame with: the middle of the next frame's 40 ms slot.
    var nextPlayed = 0.0
    /// When the last idle frame was handed out, for unpaced engines.
    var lastIdle: ContinuousClock.Instant?

    /// The seconds of the reply to pull at: 0 while no reply plays, which hands out a reply's first
    /// frame as soon as it is drawn.
    var played: Double { replyActive ? nextPlayed : 0 }

    /// The stall watchdog for the reply being shown.
    var stall = StallWatch()

    /// Whether a frame that is not drawn yet may be filled with an idle frame
    /// at once: only while no reply is playing. While a reply plays, it waits
    /// (the last picture holds).
    var mayIdleOnMissing: Bool { !replyActive }

    /// What to hand out on a tick with no new frame: genuine idle while no
    /// reply plays, otherwise the stall watchdog's answer.
    mutating func missingAction(at now: ContinuousClock.Instant) -> GapAction {
        if !replyActive {
            return .genuineIdle
        }
        return stall.missing(at: now)
    }

    /// Follows the reply clock from a frame that was handed out.
    mutating func shown(_ frame: AvatarFrame, at now: ContinuousClock.Instant = .now) {
        if frame.endsReply {
            replyActive = false
            nextPlayed = 0
            stall = StallWatch()
        } else if let audioTime = frame.audioTime {
            replyActive = true
            nextPlayed = audioTime + 1.5 / 25
            stall.noteFrame(at: now)
        }
    }
}
