import AVFoundation
import CoreVideo
import Foundation
import LingoSpeakCore

/// Copies frames out of the engine's memory into pixel buffers and audio buffers.
///
/// The engine's pointers are valid only until its next pull, so every frame is copied before the
/// engine is asked for another. Pixel buffers come from a pool of IOSurface-backed BGRA buffers,
/// which are reused once every holder of a frame has let it go. Owned by one engine actor.
final class FrameCopier {
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var formats: [UInt32: AVAudioFormat] = [:]

    /// Drops the pixel-buffer pool, returning its idle IOSurface buffers at once instead
    /// of holding them until the owning engine deinitialises. Buffers still held by
    /// handed-out frames stay alive until their holders let go; the next copy makes a
    /// fresh pool if the engine is somehow used again.
    func releasePool() {
        pool = nil
        poolWidth = 0
        poolHeight = 0
    }

    /// Copies `frame`. Throws when a buffer cannot be made.
    func copy(_ frame: ls_frame) throws -> AvatarFrame {
        let pixelBuffer = try copyPicture(frame)
        let rate = frame.audio_rate == 0 ? 16_000 : frame.audio_rate
        let audio = try copyAudio(frame, rate: rate)
        return AvatarFrame(
            index: Int(clamping: frame.index),
            pixelBuffer: pixelBuffer,
            audio: audio,
            audioRate: Double(rate),
            isSpeech: frame.is_speech != 0,
            endsReply: frame.ends_reply != 0,
            audioTime: frame.has_audio_time != 0 ? frame.audio_time : nil,
            filmIndex: Int(frame.film_index)
        )
    }

    private func copyPicture(_ frame: ls_frame) throws -> CVPixelBuffer {
        let width = Int(frame.width)
        let height = Int(frame.height)
        guard width > 0, height > 0, let source = frame.bgra else {
            throw LingoSpeakError.internalFailure("the engine returned a frame without a picture")
        }
        let pool = try pool(width: width, height: height)
        var created: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created)
        guard status == kCVReturnSuccess, let buffer = created else {
            throw LingoSpeakError.internalFailure("a pixel buffer could not be made (\(status))")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let destination = CVPixelBufferGetBaseAddress(buffer) else {
            throw LingoSpeakError.internalFailure("a pixel buffer has no memory")
        }
        let sourceRow = width * 4
        let destinationRow = CVPixelBufferGetBytesPerRow(buffer)
        if destinationRow == sourceRow {
            destination.copyMemory(from: source, byteCount: sourceRow * height)
        } else {
            for row in 0..<height {
                (destination + row * destinationRow).copyMemory(
                    from: source + row * sourceRow, byteCount: sourceRow)
            }
        }
        return buffer
    }

    private func pool(width: Int, height: Int) throws -> CVPixelBufferPool {
        if let pool, poolWidth == width, poolHeight == height {
            return pool
        }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var created: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault, nil, attributes as CFDictionary, &created)
        guard status == kCVReturnSuccess, let created else {
            throw LingoSpeakError.internalFailure("a pixel buffer pool could not be made (\(status))")
        }
        pool = created
        poolWidth = width
        poolHeight = height
        return created
    }

    private func copyAudio(_ frame: ls_frame, rate: UInt32) throws -> AVAudioPCMBuffer {
        let format = try format(rate: rate)
        // A frame always shows 40 ms. A frame without samples (none should come) gets silence.
        let hasSamples = frame.audio != nil && frame.audio_samples > 0
        let count = hasSamples ? Int(frame.audio_samples) : Int(rate) / 25
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(max(count, 1))),
            let channel = buffer.floatChannelData?[0]
        else {
            throw LingoSpeakError.internalFailure("an audio buffer could not be made")
        }
        buffer.frameLength = AVAudioFrameCount(count)
        if hasSamples, let samples = frame.audio {
            channel.update(from: samples, count: count)
        } else {
            channel.update(repeating: 0, count: count)
        }
        return buffer
    }

    private func format(rate: UInt32) throws -> AVAudioFormat {
        if let format = formats[rate] {
            return format
        }
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1,
                interleaved: false)
        else {
            throw LingoSpeakError.internalFailure("no audio format for \(rate) Hz")
        }
        formats[rate] = format
        return format
    }
}
