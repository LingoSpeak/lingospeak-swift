import AVFoundation
import Foundation

/// The voice agent's sound: the player that plays the reply audio the avatar's frames carry, and,
/// for a microphone input, the echo-cancelled microphone on the same audio engine.
///
/// The player and the microphone share one `AVAudioEngine`, because the voice-processing input
/// removes from the microphone what that engine plays. That is what lets the user interrupt the
/// avatar without the avatar's own voice interrupting it.
///
/// The player is the clock of the avatar: as a ``PlayoutOutput``, it tells the engine where its
/// timeline is, and the engine schedules each frame's audio at an exact sample of that timeline
/// and shows the frame when the player is heard reaching it. The player runs at the rate of the
/// reply's audio (24 kHz for the agent's speech) and the mixer converts it for the device, so the
/// frames' buffers are played as they are, back to back.
///
/// Every method may be called from any thread; a lock keeps them in turn.
final class AudioIO: PlayoutOutput, @unchecked Sendable {
    /// The rate the player starts at: the agent's speech.
    static let speechRate = 24_000.0

    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let usesMicrophone: Bool
    private var format: AVAudioFormat
    private var generation = 0
    private var latency: TimeInterval = 0
    private var tapInstalled = false
    private var running = false
    private var observer: (any NSObjectProtocol)?
    private var measuring = false
    private var modelErrors: [Double] = []
    private let measureQueue = DispatchQueue(label: "ai.lingospeak.audio.measure")

    /// Builds the audio graph.
    ///
    /// - Parameter microphone: Whether to capture the microphone. Only then is the engine's input
    ///   node touched, which is what asks for the microphone permission.
    /// - Parameter isSimulator: Whether this build targets a simulator. Defaults to the
    ///   compile-time ``MicrophoneLock/isSimulator``; tests pass it explicitly. On a simulator
    ///   `microphone: true` is refused before the audio session is set or the input node is
    ///   touched, whatever the permission state, because a simulator's microphone is the Mac's.
    init(microphone: Bool, isSimulator: Bool = MicrophoneLock.isSimulator) throws {
        if microphone {
            try MicrophoneLock.refuseCaptureOnSimulator(isSimulator: isSimulator)
        }
        usesMicrophone = microphone
        #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            do {
                if microphone {
                    try session.setCategory(
                        .playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
                } else {
                    try session.setCategory(.playback, mode: .spokenAudio)
                }
                try session.setActive(true)
            } catch {
                throw LingoSpeakError.internalFailure(
                    "the audio session could not be set up: \(error.localizedDescription)")
            }
        #endif
        if microphone {
            let input = engine.inputNode
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                throw LingoSpeakError.internalFailure(
                    "echo cancellation could not be turned on: \(error.localizedDescription)")
            }
            // Keep other apps' sound as loud as the system allows during the conversation.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false, duckingLevel: .min)
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.speechRate, channels: 1)
        else {
            throw LingoSpeakError.internalFailure("the audio output could not be set up")
        }
        self.format = format
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// The latency from the player to the listener, in seconds, once the engine runs: the
    /// processing after the player in the engine and the device's presentation latency.
    var presentationLatency: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return latency
    }

    /// Captures the microphone. `deliver` is called on an audio thread with a copy of each
    /// buffer's samples (the echo-cancelled channel) and their rate.
    func startMicrophone(_ deliver: @escaping @Sendable ([Float], Double) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard usesMicrophone, !tapInstalled, !MicrophoneLock.isSimulator else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            deliver(samples, buffer.format.sampleRate)
        }
        tapInstalled = true
    }

    /// Starts the engine and the player. A change of audio device restarts them.
    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw LingoSpeakError.internalFailure(
                "the audio engine could not start: \(error.localizedDescription)")
        }
        player.play()
        latency = player.outputPresentationLatency
        running = true
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.restart()
        }
    }

    func reading() -> PlayoutReading? {
        lock.lock()
        defer { lock.unlock() }
        return currentReading()
    }

    func prepare(rate: Double) -> PlayoutReading? {
        lock.lock()
        defer { lock.unlock() }
        if rate != format.sampleRate,
            let newFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
        {
            // Buffers must be at the player's rate; between replies of different rates the player
            // is connected again at the new one, and its timeline starts over.
            player.stop()
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: newFormat)
            format = newFormat
            generation += 1
            if running, engine.isRunning {
                player.play()
            }
        }
        return currentReading()
    }

    func schedule(_ audio: AVAudioPCMBuffer, at sample: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard running, audio.frameLength > 0, audio.format.channelCount == 1,
            audio.format.sampleRate == format.sampleRate
        else { return }
        let when = AVAudioTime(
            sampleTime: AVAudioFramePosition(sample.rounded()), atRate: format.sampleRate)
        guard measuring else {
            player.scheduleBuffer(audio, at: when, options: [], completionHandler: nil)
            return
        }
        let end = sample.rounded() + Double(audio.frameLength)
        player.scheduleBuffer(
            audio, at: when, options: [], completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            // Off the player's thread, which must not wait for this object's lock.
            guard let self else { return }
            self.measureQueue.async { [weak self] in self?.notePlayedBack(end: end) }
        }
    }

    /// Starts checking the clock against the player: for every buffer scheduled from now on, the
    /// heard position that ``reading()`` gives when the buffer has finished playing is compared
    /// with the buffer's end. For tests.
    func measurePlayback() {
        lock.lock()
        defer { lock.unlock() }
        measuring = true
        modelErrors.removeAll()
    }

    /// The comparisons since ``measurePlayback()``: the clock's heard position less the buffer's
    /// end, in seconds, when the player reported each buffer played back. Positive means the
    /// clock ran ahead of the sound, by at most this much (the report itself comes a little late).
    func playbackModelErrors() -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        return modelErrors
    }

    private func notePlayedBack(end: Double) {
        guard let reading = reading() else { return }
        lock.lock()
        defer { lock.unlock() }
        modelErrors.append((reading.heard - end) / reading.rate)
    }

    /// Stops the sound at once and drops everything scheduled. Used for interruptions.
    func flush() {
        lock.lock()
        defer { lock.unlock() }
        player.stop()
        generation += 1
        if running, engine.isRunning {
            player.play()
        }
    }

    /// Stops the microphone, the player and the engine.
    func stop() {
        lock.lock()
        defer { lock.unlock() }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        player.stop()
        engine.stop()
        running = false
        generation += 1
        #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(
                false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// Where the player is: the sample of its timeline leaving the player now, from the last
    /// render and the time since, and the sample being heard, which is behind it by the latency
    /// after the player. Called with the lock held.
    private func currentReading() -> PlayoutReading? {
        guard running, player.isPlaying, let nodeTime = player.lastRenderTime,
            nodeTime.isHostTimeValid, nodeTime.isSampleTimeValid,
            let playerTime = player.playerTime(forNodeTime: nodeTime), playerTime.isSampleTimeValid
        else { return nil }
        let rate = playerTime.sampleRate
        let since =
            AVAudioTime.seconds(forHostTime: mach_absolute_time())
            - AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
        let output = Double(playerTime.sampleTime) + since * rate
        return PlayoutReading(
            output: output, heard: output - latency * rate, rate: rate, generation: generation)
    }

    private func restart() {
        lock.lock()
        defer { lock.unlock() }
        guard running, !engine.isRunning else { return }
        engine.prepare()
        do {
            try engine.start()
            player.stop()
            player.play()
            latency = player.outputPresentationLatency
            generation += 1
        } catch {
            Log.audio.error(
                "the audio engine did not restart: \(error.localizedDescription, privacy: .public)")
        }
    }
}
