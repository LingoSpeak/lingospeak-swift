import Foundation
import LingoSpeakCore

/// How fast an engine hands out frames.
public enum Pacing: Sendable, Equatable {
    /// At most 25 frames a second, each when the playout clock reaches it. For live use.
    case realtime
    /// Each frame as soon as it is drawn. For renders and benchmarks.
    case unpaced

    var code: UInt32 {
        switch self {
        case .realtime: return 0
        case .unpaced: return 1
        }
    }
}

/// The processors Core ML may use for one of the engine's models.
public enum ComputeUnits: Sendable, Equatable {
    /// The CPU alone.
    case cpuOnly
    /// The CPU and the GPU.
    case cpuAndGPU
    /// The CPU and the Neural Engine. The Neural Engine takes fp16 models only.
    case cpuAndNeuralEngine
    /// Every processor Core ML can use.
    case all

    var code: UInt32 {
        switch self {
        case .cpuOnly: return 0
        case .cpuAndGPU: return 1
        case .cpuAndNeuralEngine: return 2
        case .all: return 3
        }
    }
}

/// How an ``AvatarEngine`` is opened.
///
/// The defaults are right for a live avatar: real-time pacing, the measured compute units, and
/// metering on.
///
/// ```swift
/// var options = EngineOptions()
/// options.pacing = .unpaced   // render as fast as possible
/// options.metering = false    // no session: development only
/// ```
public struct EngineOptions: Sendable, Equatable {
    /// Real-time pacing for live use, or unpaced for renders. Default ``Pacing/realtime``.
    public var pacing: Pacing
    /// Where the audio encoder runs. Default ``ComputeUnits/cpuOnly``, which is the fastest for it.
    public var encoderCompute: ComputeUnits
    /// Where the visual model runs. Default ``ComputeUnits/cpuAndNeuralEngine``.
    public var visualCompute: ComputeUnits
    /// Whether the engine opens a metering session with the LingoSpeak service. Speaking time is
    /// billed through it, and it needs a credential (``LingoSpeak/setCredential(_:)`` or
    /// `LINGOSPEAK_API_KEY`). Default `true`.
    public var metering: Bool
    /// The shared audio encoder resource (`feathertalk-encoder.lsres`). `nil` uses the one in
    /// `~/Library/Application Support/LingoSpeak/packages`.
    public var encoderResource: URL?
    /// The SDK's name, reported to metering. Default `lingospeak-swift`.
    public var sdkName: String
    /// The SDK's version, reported to metering. Default ``LingoSpeak/version``.
    public var sdkVersion: String
    /// The operating system's version, reported to metering, such as `14.5.0`.
    public var osVersion: String
    /// How many frames of a reply are rendered before its first frame is shown: the playout buffer.
    /// Two by default, which is 80 ms of frames. The first frame then waits for them, so the frames
    /// behind it are ready when their slots open. Zero shows each reply's first frame as soon as it
    /// is drawn. At most 16.
    public var playoutBufferFrames: Int

    /// Options with the defaults, changed where an argument is given.
    public init(
        pacing: Pacing = .realtime,
        encoderCompute: ComputeUnits = .cpuOnly,
        visualCompute: ComputeUnits = .cpuAndNeuralEngine,
        metering: Bool = true,
        encoderResource: URL? = nil,
        sdkName: String = "lingospeak-swift",
        sdkVersion: String = LingoSpeak.version,
        osVersion: String = EngineOptions.currentOSVersion,
        playoutBufferFrames: Int = 2
    ) {
        self.pacing = pacing
        self.encoderCompute = encoderCompute
        self.visualCompute = visualCompute
        self.metering = metering
        self.encoderResource = encoderResource
        self.sdkName = sdkName
        self.sdkVersion = sdkVersion
        self.osVersion = osVersion
        self.playoutBufferFrames = playoutBufferFrames
    }

    /// The version of the running operating system, as `major.minor.patch`.
    public static var currentOSVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// Calls `body` with the C options. The strings live until `body` returns.
    func withCOptions<Result>(
        _ body: (UnsafePointer<ls_engine_options>) throws -> Result
    ) rethrows -> Result {
        var options = ls_engine_options()
        ls_engine_options_init(&options)
        options.pacing = pacing.code
        options.encoder_compute = encoderCompute.code
        options.visual_compute = visualCompute.code
        options.metering = metering ? 1 : 0
        // A negative count is sent as an impossible one, so the runtime refuses it as a bad argument.
        options.playout_buffer_frames =
            playoutBufferFrames < 0 ? UInt32.max : UInt32(clamping: playoutBufferFrames)
        return try Runtime.withOptionalCString(encoderResource?.path(percentEncoded: false)) {
            resource in
            try sdkName.withCString { name in
                try sdkVersion.withCString { version in
                    try osVersion.withCString { os in
                        options.encoder_resource = resource
                        options.sdk_name = name
                        options.sdk_version = version
                        options.os_version = os
                        return try withUnsafePointer(to: options) { try body($0) }
                    }
                }
            }
        }
    }
}
