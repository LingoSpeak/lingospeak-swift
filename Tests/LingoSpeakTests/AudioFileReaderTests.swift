import AVFoundation
import XCTest

@testable import LingoSpeak

/// Counts the frames read back from files generated here. Nothing is played or recorded.
final class AudioFileReaderTests: XCTestCase {
    func testReadReturnsEveryFrame() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var short: [String] = []
        for (name, settings) in [("int16.wav", pcm(16, false)), ("float.wav", pcm(32, true)),
                                 ("int16.caf", pcm(16, false)), ("aac.m4a", [AVFormatIDKey: kAudioFormatMPEG4AAC])] {
            for rate in [16_000.0, 24_000, 44_100, 48_000] {
                for channels in [1, 2] {
                    for seconds in [0.1, 1.01, 3.0, 10.37] {
                        let count = Int((seconds * rate).rounded())
                        let url = folder.appending(path: "\(Int(rate))-\(channels)-\(count)-\(name)")
                        try write(url, settings, rate, channels, count)
                        let got = try AudioFileReader.read(url).samples.count
                        if got != count { short.append("\(url.lastPathComponent): \(got)/\(count)") }
                        for target in [16_000.0, 24_000] where target != rate {
                            let want = Double(count) * target / rate
                            let converted = try AudioFileReader.read(url, sampleRate: target).samples.count
                            if abs(Double(converted) - want) > 1 {
                                short.append("\(url.lastPathComponent)->\(Int(target)): \(converted)/\(want)")
                            }
                        }
                    }
                }
            }
        }
        // There is no MP3 encoder, so the files are silent frames written here, at constant and
        // changing bit rates. Without a Xing header the decoded length is every frame, whole.
        for rate in [16_000, 24_000, 44_100, 48_000] {
            for channels in [1, 2] {
                for seconds in [0.1, 1.01, 3.0, 10.37] {
                    for (kind, bitrates) in [("cbr", [8]), ("vbr-hi-lo", [12, 4]), ("vbr-lo-hi", [4, 12])] {
                        let perFrame = rate >= 32_000 ? 1152 : 576
                        let frames = Int((seconds * Double(rate) / Double(perFrame)).rounded(.up))
                        let indices = (0..<frames).map {
                            bitrates.count == 1 ? bitrates[0] : bitrates[$0 < frames / 4 ? 0 : 1]
                        }
                        let url = folder.appending(path: "\(rate)-\(channels)-\(frames)-\(kind).mp3")
                        try silentMP3(rate: rate, channels: channels, bitrates: indices).write(to: url)
                        let got = try AudioFileReader.read(url).samples.count
                        let length = try AVAudioFile(forReading: url).length
                        if got != frames * perFrame {
                            short.append("\(url.lastPathComponent): \(got)/\(frames * perFrame) length=\(length)")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(short, [])
    }

    private func pcm(_ bits: Int, _ float: Bool) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: bits, AVLinearPCMIsFloatKey: float]
    }

    private func write(_ url: URL, _ settings: [String: Any], _ rate: Double, _ channels: Int, _ count: Int) throws {
        var settings = settings
        settings[AVSampleRateKey] = rate
        settings[AVNumberOfChannelsKey] = channels
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<channels {
            for index in 0..<count { data[channel][index] = 0.25 * sinf(Float(index) * 0.05) }
        }
        try file.write(from: buffer)
    }

    /// MPEG layer III frames with empty granules, which decode to silence. No Xing header.
    private func silentMP3(rate: Int, channels: Int, bitrates: [Int]) -> Data {
        let mpeg1 = rate >= 32_000
        let table = mpeg1
            ? [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
            : [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
        let rateIndex: UInt8 = [44_100: 0, 48_000: 1, 16_000: 2, 24_000: 1, 22_050: 0][rate]!
        var data = Data()
        for index in bitrates {
            let size = (mpeg1 ? 144 : 72) * table[index] * 1000 / rate
            data.append(contentsOf: [
                0xFF, mpeg1 ? 0xFB : 0xF3, UInt8(index << 4) | rateIndex << 2, channels == 1 ? 0xC0 : 0,
            ])
            data.append(Data(count: size - 4))
        }
        return data
    }
}
