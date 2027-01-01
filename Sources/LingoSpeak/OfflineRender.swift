import Foundation

/// Turns a whole sound into pictures, one at a time, without loss.
///
/// Open a render with a package and the whole mono sound at 48 kHz. The sound is padded with
/// silence to a whole number of pictures (40 ms, 1920 samples, at 25 pictures a second), fed to a
/// fresh engine of its own in one go, and the reply is flushed once. Each call to ``next()`` then
/// asks the engine for exactly one picture and waits for it without holding a thread, so a reader
/// that writes slowly loses and repeats nothing, however long it takes between pictures.
///
/// The engine of a render is separate from every live engine in the same process: opening,
/// pulling and cancelling a render changes no live engine. A render has no pump, no subscriber, no
/// player and no microphone, and it never hands out an idle picture.
///
/// The sound should end with at least 0.6 seconds of silence. A reply ends by itself after 0.6
/// seconds of silence in its sound, and a sound that ends soon after its last audible picture is
/// given a silent tail by the engine when it is flushed: such a render ends with an error at its
/// last expected picture instead of silently changing the count. A sound may contain longer
/// silences in the middle, and at the start: each one ends a reply there, and the render goes on
/// with the next reply.
///
/// Every picture is checked before it is handed out: it carries its place in
/// its reply and the sound time of that place, it was drawn from the same or the next picture
/// of the film after the one before it (the film turning back to its first picture at its end,
/// and standing still in silence for the packages whose film does that), and its
/// samples are exactly the sound, picture by picture, bit for bit. At the last picture the
/// render also checks that the reply ended there and that the engine handed out no idle,
/// skipped or discarded picture. Any break stops
/// the render with an error; nothing is handed out for a picture that failed a check.
///
/// ```swift
/// let render = try await OfflineRender.open(maria, samples: sound)
/// while let frame = try await render.next() {
///     try write(frame)   // however slowly the writing goes
/// }
/// ```
///
/// If no picture comes for ten minutes, ``next()`` throws. ``cancel()`` ends a render at any time,
/// also while a ``next()`` call is waiting: the waiting and every later call return `nil`, and the
/// render's engine is released. Whoever stops a render early should call `cancel()`; a render
/// that is simply let go closes its engine as it goes.
public actor OfflineRender {
    /// The sample rate of the sound a render takes: mono float32 samples at 48 kHz.
    static let sampleRate = 48_000
    /// Samples in one picture: 40 ms at ``sampleRate``, 25 pictures a second.
    static let samplesPerPicture = 1_920
    /// How long one ``next()`` call waits for its picture before it throws.
    static let noPictureLimit: Duration = .seconds(600)
    /// How often a waiting ``next()`` asks again. Asking again is a suspension, not a wait on a
    /// thread, and a picture is pulled only at the top of the loop, when the reader is ready.
    static let pollInterval: Duration = .milliseconds(5)

    /// The fresh engine this render pulls from, and nothing else pulls from it.
    nonisolated let engine: AvatarEngine
    /// The sound, padded with silence to a whole number of pictures.
    private let master: [Float]
    /// How many pictures the package's film has: the count film places wrap at.
    private let filmCount: Int
    private let clock: any OfflineRenderClock
    /// Pictures handed out so far; the next picture is this index into the sound.
    private var delivered = 0
    /// The next picture's place in its reply: 0 at the start of a reply, and counted from there
    /// after every picture that ended one.
    private var slot = 0
    /// Set once the last picture has been handed out and checked.
    private var finished = false
    private var cancelled = false
    private var failure: LingoSpeakError?
    /// The engine shutdown in flight, once closing has begun: every path that closes awaits
    /// this same task, so no caller returns before the engine is really released.
    private var closeTask: Task<Void, Never>?
    /// The engine counts as of the last picture handed out: the next picture is refused when
    /// they moved by more than the one picture it is.
    private var lastStats: EngineStats
    /// The size of the first picture handed out: every later picture must be that size.
    private var firstPictureSize: (width: Int, height: Int)?
    /// The film place of the picture handed out last: the next picture's place is this one
    /// or the next after it.
    private var lastFilmIndex: Int?
    /// Whether a `next()` call is in flight: pictures come one at a time, in the order they are
    /// asked for, so a second call while one waits would only ask out of turn.
    private var nextInFlight = false

    init(
        engine: AvatarEngine, master: [Float], filmCount: Int,
        initialStats: EngineStats, clock: any OfflineRenderClock
    ) {
        self.engine = engine
        self.master = master
        self.filmCount = filmCount
        self.lastStats = initialStats
        self.clock = clock
    }

    /// Opens a render of `package` from the whole mono sound at 48 kHz.
    ///
    /// The engine is unpaced, upright, at picture stride one, with metering off, and with the
    /// encoder resource given here or, when it is `nil`, the one the package names. The padded
    /// sound is fed in one call and flushed once, so the engine can draw the whole sound as fast
    /// as it can: the reader, not the drawing, sets the pace from here on.
    ///
    /// - Parameters:
    ///   - package: The avatar to draw.
    ///   - samples: Mono float32 samples at 48 kHz, at least one picture (1920 samples) once
    ///       padded. See the type documentation for the silence the end of the sound needs.
    ///   - encoderResource: The shared encoder resource to draw with, or `nil` for the one the
    ///       package names.
    /// - Throws: ``LingoSpeakError/invalidArgument(_:)`` for an empty sound,
    ///   ``LingoSpeakError/notFound(_:)`` when the package or the encoder resource is missing, and
    ///   ``LingoSpeakError/internalFailure(_:)`` for a damaged package or a failed start.
    public static func open(
        _ package: AvatarPackage, samples: [Float], encoderResource: URL? = nil
    ) async throws -> OfflineRender {
        try await open(
            package, samples: samples, clock: ContinuousOfflineClock(),
            encoderResource: encoderResource)
    }

    /// Opens a render what ``open(_:samples:)`` opens, reading the waiting clock from `clock`.
    ///
    /// Tests pass a clock whose time they move themselves, so the ten-minute limit can be reached
    /// without waiting ten minutes.
    static func open(
        _ package: AvatarPackage, samples: [Float], clock: any OfflineRenderClock,
        encoderResource: URL? = nil
    ) async throws -> OfflineRender {
        guard !samples.isEmpty else {
            throw LingoSpeakError.invalidArgument(
                "an offline render needs sound: at least one picture of samples")
        }
        var master = samples
        let remainder = master.count % samplesPerPicture
        if remainder != 0 {
            master.append(contentsOf: repeatElement(Float(0), count: samplesPerPicture - remainder))
        }
        let options = EngineOptions(
            pacing: .unpaced, metering: false, encoderResource: encoderResource,
            frameMode: .upright, pictureStride: 1)
        let engine = try await AvatarEngine.open(package, options: options)
        await engine.feed(master, sampleRate: sampleRate)
        await engine.flushTail()
        let initialStats = await engine.stats
        return OfflineRender(
            engine: engine, master: master, filmCount: package.frameCount,
            initialStats: initialStats, clock: clock)
    }

    /// The number of pictures in the padded sound.
    private var totalPictures: Int { master.count / Self.samplesPerPicture }

    /// The next picture of the sound, or `nil` at the end of the render.
    ///
    /// Waits without blocking a thread until the picture is drawn, and gives exactly that one
    /// picture: the caller may take any time it needs before asking for the next. The last picture
    /// is the last of its reply, and the call after it returns `nil`.
    ///
    /// - Throws: ``LingoSpeakError/invalidArgument(_:)`` when an earlier `next()` call is
    ///   still waiting for its picture; that refusal stops nothing, and the waiting call goes
    ///   on. ``LingoSpeakError/internalFailure(_:)`` when a picture breaks a check described
    ///   in the type documentation, when the engine was asked for a picture and failed, or when no
    ///   picture came for ten minutes. A render that throws that way is stopped: every later call
    ///   throws the same error.
    public func next() async throws -> AvatarFrame? {
        guard !nextInFlight else {
            throw LingoSpeakError.invalidArgument(
                "a next() call is already waiting for its picture: "
                + "wait for it to return before calling next() again")
        }
        nextInFlight = true
        defer { nextInFlight = false }
        if let failure { throw failure }
        if finished || cancelled { return nil }
        let waitingSince = clock.now()
        var nilPolls = 0
        while true {
            if cancelled { return nil }
            if Task.isCancelled {
                cancelled = true
                await closeEngine()
                return nil
            }
            if clock.now() >= waitingSince + Self.noPictureLimit {
                let error = LingoSpeakError.internalFailure(
                    "no picture for \(Self.noPictureLimit.components.seconds) seconds "
                    + "at picture \(delivered) of \(totalPictures)")
                failure = error
                await closeEngine()
                throw error
            }
            let pulled: AvatarFrame?
            do {
                pulled = try await engine.pullNextFrame()
            } catch let error as LingoSpeakError {
                failure = error
                await closeEngine()
                throw error
            } catch {
                let error = LingoSpeakError.internalFailure(
                    "pulling a picture failed: \(error)")
                failure = error
                await closeEngine()
                throw error
            }
            if cancelled || Task.isCancelled {
                cancelled = true
                await closeEngine()
                return nil
            }
            guard let frame = pulled else {
                nilPolls += 1
                if nilPolls % 100 == 0 {
                    // A failed engine pulls nothing for good: report its failure at once,
                    // with its reason, instead of waiting out the ten minutes.
                    let stats = await engine.stats
                    if let failed = stats.failed {
                        let error = LingoSpeakError.internalFailure(
                            "the engine failed: \(failed)")
                        failure = error
                        await closeEngine()
                        throw error
                    }
                    if cancelled || Task.isCancelled {
                        cancelled = true
                        await closeEngine()
                        return nil
                    }
                }
                do {
                    try await clock.sleep(for: Self.pollInterval)
                } catch {
                    // The calling task was cancelled while waiting: the render ends as
                    // `cancel()` ends it.
                    cancelled = true
                    await closeEngine()
                    return nil
                }
                continue
            }
            let stats = await engine.stats
            if cancelled || Task.isCancelled {
                cancelled = true
                await closeEngine()
                return nil
            }
            do {
                try Self.checkCounters(previous: lastStats, current: stats)
            } catch let error as LingoSpeakError {
                let wrapped = LingoSpeakError.internalFailure(
                    "picture \(delivered) of \(totalPictures): \(error.message)")
                failure = wrapped
                await closeEngine()
                throw wrapped
            }
            do {
                try check(frame)
            } catch let error as LingoSpeakError {
                failure = error
                await closeEngine()
                throw error
            }
            delivered += 1
            lastStats = stats
            if firstPictureSize == nil {
                firstPictureSize = (frame.width, frame.height)
            }
            lastFilmIndex = frame.filmIndex
            slot = frame.endsReply ? 0 : slot + 1
            if delivered == totalPictures {
                do {
                    try await checkFinalCounts()
                } catch let error as LingoSpeakError {
                    failure = error
                    await closeEngine()
                    throw error
                }
                finished = true
                await closeEngine()
            }
            return frame
        }
    }

    /// Ends the render now and releases its engine.
    ///
    /// A ``next()`` call that is waiting returns `nil`, as does every later call. Pictures already
    /// handed out are unaffected.
    public func cancel() async {
        cancelled = true
        await closeEngine()
    }

    /// Closes this render's engine, once: the first caller starts the shutdown and every
    /// caller, concurrent ones included, waits for that same shutdown to finish.
    private func closeEngine() async {
        if let closeTask {
            await closeTask.value
            return
        }
        let engine = self.engine
        let task = Task { await engine.shutdown() }
        closeTask = task
        await task.value
    }

    /// Checks the engine counts around one picture: pulled must have moved by exactly that
    /// one picture, and skipped, discarded and idle must not have moved at all. A picture
    /// the engine drew again or left out moves skipped, so it is refused here, at the
    /// picture itself, and never handed out.
    static func checkCounters(previous: EngineStats, current: EngineStats) throws {
        if let failed = current.failed {
            throw LingoSpeakError.internalFailure("the engine failed: \(failed)")
        }
        guard current.framesPulled == previous.framesPulled + 1,
            current.framesSkipped == previous.framesSkipped,
            current.framesDiscarded == previous.framesDiscarded,
            current.idleFrames == previous.idleFrames
        else {
            throw LingoSpeakError.internalFailure(
                "the engine counts moved around this picture: pulled "
                + "\(previous.framesPulled) to \(current.framesPulled), skipped "
                + "\(previous.framesSkipped) to \(current.framesSkipped), discarded "
                + "\(previous.framesDiscarded) to \(current.framesDiscarded), idle "
                + "\(previous.idleFrames) to \(current.idleFrames)")
        }
    }

    /// Checks a picture's size: a real picture of the film, and the size the first picture
    /// of the render was. A placeholder picture the engine hands out for a lost one is
    /// 1 by 1 and is refused here as well as by the counts.
    static func checkPictureSize(
        width: Int, height: Int, first: (width: Int, height: Int)?
    ) throws {
        guard width > 1, height > 1 else {
            throw LingoSpeakError.internalFailure(
                "the picture is \(width) by \(height), not a picture of the film")
        }
        if let first, width != first.width || height != first.height {
            throw LingoSpeakError.internalFailure(
                "the picture is \(width) by \(height), expected "
                + "\(first.width) by \(first.height)")
        }
    }

    /// Checks a picture's place in the film against the picture before it: inside the film, and
    /// the same place or exactly the next one (a film may stand still in silence, depending on
    /// the package), turning back to the first place at the end of the film. Steps back, jumps
    /// and wrong turns at the seam are refused. The first picture of a render may be at any
    /// place inside the film.
    static func checkFilmIndex(previous: Int?, filmIndex: Int, filmCount: Int) throws {
        guard filmCount > 0, (0..<filmCount).contains(filmIndex) else {
            throw LingoSpeakError.internalFailure(
                "the picture was drawn from film picture \(filmIndex), outside the film's "
                + "\(filmCount) pictures")
        }
        if let previous {
            let next = (previous + 1) % filmCount
            guard filmIndex == previous || filmIndex == next else {
                throw LingoSpeakError.internalFailure(
                    "the picture was drawn from film picture \(filmIndex), expected "
                    + "\(previous) or \(next) after film picture \(previous)")
            }
        }
    }

    /// Checks one pulled picture against the place it must have in the render.
    ///
    /// `delivered` is the picture's global index and `slot` its place in its reply, counted from
    /// the last picture that ended a reply.
    private func check(_ frame: AvatarFrame) throws {
        let n = delivered
        func fail(_ what: String) -> LingoSpeakError {
            LingoSpeakError.internalFailure("picture \(n) of \(totalPictures): \(what)")
        }
        guard let audioTime = frame.audioTime else {
            throw fail("the picture carries no place in a reply (it is idle or closing)")
        }
        guard frame.audioRate == Double(Self.sampleRate) else {
            throw fail("the picture's sound is at \(frame.audioRate) Hz, not \(Self.sampleRate) Hz")
        }
        do {
            try Self.checkFilmIndex(
                previous: lastFilmIndex, filmIndex: frame.filmIndex, filmCount: filmCount)
            try Self.checkPictureSize(
                width: frame.width, height: frame.height, first: firstPictureSize)
        } catch let error as LingoSpeakError {
            throw fail(error.message)
        }
        guard frame.index == slot else {
            throw fail("the picture is at place \(frame.index) in its reply, expected \(slot)")
        }
        guard abs(audioTime - Double(slot) / 25) < 1e-9 else {
            throw fail(
                "the picture's sound starts at \(audioTime) seconds in its reply, "
                + "expected \(Double(slot) / 25)")
        }
        guard frame.audio.frameLength == UInt32(Self.samplesPerPicture),
            let channel = frame.audio.floatChannelData?[0]
        else {
            throw fail("the picture's sound is not one picture of samples")
        }
        let base = n * Self.samplesPerPicture
        for offset in 0..<Self.samplesPerPicture {
            guard channel[offset].bitPattern == master[base + offset].bitPattern else {
                throw fail(
                    "its samples differ from the sound at sample \(base + offset), "
                    + "bit for bit")
            }
        }
        if n == totalPictures - 1 {
            guard frame.endsReply else {
                throw fail(
                    "the last picture did not end its reply: the sound must end with at "
                    + "least 0.6 seconds of silence for a render to end at its last picture")
            }
        }
    }

    /// Checks, after the last picture, as a backstop to the per-picture counts: the engine
    /// handed out nothing idle, skipped or discarded, exactly the pictures of the sound,
    /// and did not fail.
    private func checkFinalCounts() async throws {
        let stats = await engine.stats
        guard stats.failed == nil, stats.idleFrames == 0, stats.framesSkipped == 0,
            stats.framesDiscarded == 0,
            stats.framesPulled == totalPictures
        else {
            throw LingoSpeakError.internalFailure(
                "picture \(totalPictures) of \(totalPictures): the engine counts at the end "
                + "are pulled \(stats.framesPulled), idle \(stats.idleFrames), skipped "
                + "\(stats.framesSkipped), discarded \(stats.framesDiscarded), "
                + "failed \(stats.failed ?? "no")")
        }
    }
}

/// The clock a waiting `next()` reads, in whatever units of patience a caller
/// (in practice, a test) gives it: `now()` only ever moves forwards.
protocol OfflineRenderClock: Sendable {
    /// Monotonic time from an arbitrary starting point.
    func now() -> Duration
    /// Waits for `duration`, suspending the caller without holding a thread.
    func sleep(for duration: Duration) async throws
}

/// The ``OfflineRenderClock`` of a render in ordinary use: stopped time, slept through.
struct ContinuousOfflineClock: OfflineRenderClock {
    private let start = ContinuousClock.now

    func now() -> Duration {
        start.duration(to: ContinuousClock.now)
    }

    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}
