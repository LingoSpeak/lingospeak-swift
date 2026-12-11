import AVFoundation
import Foundation

/// The voice agent's sound: a player for the reply audio that the avatar's frames carry, and, for a
/// microphone input, the echo-cancelled microphone on the same audio engine.
///
/// The player and the microphone share one `AVAudioEngine`, because the voice-processing input
/// removes from the microphone what that engine plays. That is what lets the user interrupt the
/// avatar without the avatar's own voice interrupting it.
///
/// Every method may be called from any thread; a lock keeps them in turn.
final class AudioIO: @unchecked Sendable {
    /// Silence played first whenever the player has run dry, so that frames handed out a little
    /// late still find sound playing: one frame, 40 ms.
    static let leadSeconds = 0.04

    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let outputFormat: AVAudioFormat
    private let lead: AVAudioPCMBuffer
    private let usesMicrophone: Bool
    private var converter: AVAudioConverter?
    private var queuedUntil: UInt64 = 0
    private var tapInstalled = false
    private var running = false
    private var observer: (any NSObjectProtocol)?

    /// Builds the audio graph.
    ///
    /// - Parameter microphone: Whether to capture the microphone. Only then is the engine's input
    ///   node touched, which is what asks for the microphone permission.
    init(microphone: Bool) throws {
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
        let mixerRate = engine.mainMixerNode.outputFormat(forBus: 0).sampleRate
        guard
            let format = AVAudioFormat(
                standardFormatWithSampleRate: mixerRate > 0 ? mixerRate : 48_000, channels: 1),
            let lead = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(format.sampleRate * Self.leadSeconds)),
            let leadChannel = lead.floatChannelData?[0]
        else {
            throw LingoSpeakError.internalFailure("the audio output could not be set up")
        }
        lead.frameLength = lead.frameCapacity
        leadChannel.update(repeating: 0, count: Int(lead.frameLength))
        outputFormat = format
        self.lead = lead
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Captures the microphone. `deliver` is called on an audio thread with a copy of each
    /// buffer's samples (the echo-cancelled channel) and their rate.
    func startMicrophone(_ deliver: @escaping @Sendable ([Float], Double) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard usesMicrophone, !tapInstalled else { return }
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
        running = true
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.restart()
        }
    }

    /// Plays a frame's audio after what is already queued.
    ///
    /// When the player has run dry (a reply starts, or the frames paused), ``leadSeconds`` of
    /// silence goes first, so that the next frames find sound still playing. Audio at another rate
    /// than the output's is converted; a buffer that cannot be converted is dropped, never thrown.
    func play(_ audio: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard running, audio.frameLength > 0, let converted = convert(audio) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if queuedUntil <= now {
            player.scheduleBuffer(lead, completionHandler: nil)
            queuedUntil = now + nanoseconds(lead)
        }
        player.scheduleBuffer(converted, completionHandler: nil)
        queuedUntil += nanoseconds(converted)
    }

    /// Stops the sound at once and drops everything queued. Used for interruptions.
    func flush() {
        lock.lock()
        defer { lock.unlock() }
        player.stop()
        converter?.reset()
        queuedUntil = 0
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
        queuedUntil = 0
        #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func restart() {
        lock.lock()
        defer { lock.unlock() }
        guard running, !engine.isRunning else { return }
        engine.prepare()
        do {
            try engine.start()
            player.play()
            queuedUntil = 0
        } catch {
            Log.audio.error(
                "the audio engine did not restart: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func nanoseconds(_ buffer: AVAudioPCMBuffer) -> UInt64 {
        UInt64(Double(buffer.frameLength) / buffer.format.sampleRate * 1_000_000_000)
    }

    /// The buffer in the output format. A converter is kept across buffers of the same rate, so
    /// that consecutive frames join without clicks.
    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == outputFormat {
            return buffer
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
        }
        guard let converter else {
            Log.audio.error(
                "no converter from \(buffer.format.sampleRate) Hz to \(self.outputFormat.sampleRate) Hz"
            )
            return nil
        }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }
        let input = OnceInput(buffer)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            input.next(inputStatus)
        }
        guard status != .error, output.frameLength > 0 else {
            if let error {
                Log.audio.error(
                    "audio conversion failed: \(error.localizedDescription, privacy: .public)")
            }
            return nil
        }
        return output
    }
}

/// Hands one buffer to a converter, then says that no more input is ready yet, which keeps the
/// converter's state for the next buffer of the stream.
private final class OnceInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let buffer else {
            status.pointee = .noDataNow
            return nil
        }
        self.buffer = nil
        status.pointee = .haveData
        return buffer
    }
}
