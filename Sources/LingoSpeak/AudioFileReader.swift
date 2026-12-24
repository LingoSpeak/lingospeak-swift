import AudioToolbox
import AVFoundation
import Foundation

/// Reads audio files into mono float32 samples, ready for ``AvatarEngine/feed(_:sampleRate:)``.
public enum AudioFileReader {
    /// Mono samples and their rate.
    public struct Samples: Sendable {
        /// Mono float32 samples.
        public var samples: [Float]
        /// Their rate in hertz.
        public var sampleRate: Double

        /// The length in seconds.
        public var duration: Double { sampleRate > 0 ? Double(samples.count) / sampleRate : 0 }
    }

    /// Reads the whole audio file at `url`, mixing its channels down to mono.
    ///
    /// - Parameters:
    ///   - url: A WAV file, or any format Core Audio reads.
    ///   - target: The rate to convert to, in hertz. `nil` keeps the file's own rate.
    /// - Throws: ``LingoSpeakError/notFound(_:)`` when the file cannot be opened as audio,
    ///   ``LingoSpeakError/internalFailure(_:)`` when reading or converting it fails.
    public static func read(_ url: URL, sampleRate target: Double? = nil) throws -> Samples {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw LingoSpeakError.notFound(
                "\(url.path(percentEncoded: false)) could not be read as audio: \(error.localizedDescription)"
            )
        }
        let format = file.processingFormat
        let chunk: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw LingoSpeakError.internalFailure("no buffer for \(chunk) frames of audio")
        }
        var mono: [Float] = []
        // The header's length is only a hint, so it does not size a huge allocation.
        mono.reserveCapacity(Int(min(file.length, 1 << 24)))
        // One read may return fewer frames than asked for, so read until one returns none.
        while true {
            do {
                try file.read(into: buffer)
            } catch {
                // Some decoders report the end of the file as an error, which can come before
                // `length` when that is an estimate.
                let failure = error as NSError
                if file.framePosition >= file.length
                    || (failure.domain == NSOSStatusErrorDomain && failure.code == Int(kAudioFileEndOfFileError))
                {
                    break
                }
                throw LingoSpeakError.internalFailure(
                    "\(url.lastPathComponent) could not be read: \(error.localizedDescription)")
            }
            if buffer.frameLength == 0 { break }
            mono.append(contentsOf: try mixDown(buffer))
        }
        guard let target, target != format.sampleRate else {
            return Samples(samples: mono, sampleRate: format.sampleRate)
        }
        return Samples(
            samples: try resample(mono, from: format.sampleRate, to: target), sampleRate: target)
    }

    /// The average of a buffer's channels. The buffer is float32, as a file's processing format
    /// is; interleaved or not.
    static func mixDown(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        guard let channels = buffer.floatChannelData else {
            throw LingoSpeakError.internalFailure("the audio is not float32")
        }
        let count = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        if channelCount == 1 {
            return Array(UnsafeBufferPointer(start: channels[0], count: count))
        }
        // Interleaved audio has one pointer whose samples are `stride` apart; planar audio has a
        // pointer per channel.
        let interleaved = buffer.format.isInterleaved
        let step = interleaved ? buffer.stride : 1
        var mono = [Float](repeating: 0, count: count)
        let scale = 1 / Float(channelCount)
        for channel in 0..<channelCount {
            let samples = interleaved ? channels[0] + channel : channels[channel]
            for index in 0..<count {
                mono[index] += samples[index * step] * scale
            }
        }
        return mono
    }

    /// Converts mono samples from one rate to another.
    static func resample(_ samples: [Float], from source: Double, to target: Double) throws
        -> [Float]
    {
        guard !samples.isEmpty else { return [] }
        guard
            let inputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: source, channels: 1,
                interleaved: false),
            let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: target, channels: 1,
                interleaved: false),
            let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
            let input = AVAudioPCMBuffer(
                pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let inputChannel = input.floatChannelData?[0]
        else {
            throw LingoSpeakError.internalFailure("audio cannot be converted from \(source) Hz")
        }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { inputChannel.update(from: $0.baseAddress!, count: $0.count) }

        let chunk: AVAudioFrameCount = 16_384
        var output: [Float] = []
        output.reserveCapacity(Int(Double(samples.count) * target / source) + Int(chunk))
        let feed = OneShotInput(input)
        while true {
            guard let piece = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: chunk) else {
                throw LingoSpeakError.internalFailure("no buffer for converted audio")
            }
            var error: NSError?
            let status = converter.convert(to: piece, error: &error) { _, inputStatus in
                feed.next(inputStatus)
            }
            if status == .error {
                throw LingoSpeakError.internalFailure(
                    "audio conversion failed: \(error?.localizedDescription ?? "unknown error")")
            }
            if let channel = piece.floatChannelData?[0], piece.frameLength > 0 {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(piece.frameLength)))
            }
            if status == .endOfStream || status == .inputRanDry || piece.frameLength == 0 {
                break
            }
        }
        return output
    }
}

/// Hands one buffer to a converter, then the end of the stream.
private final class OneShotInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let buffer else {
            status.pointee = .endOfStream
            return nil
        }
        self.buffer = nil
        status.pointee = .haveData
        return buffer
    }
}
