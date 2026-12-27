import Foundation

/// The simulator microphone lock, at compile time.
///
/// A simulator's microphone is the Mac's microphone: opening an input in a simulator build
/// captures the owner's Mac, whatever the simulator's own permission state says. So every
/// capture entry point in the kit refuses under `targetEnvironment(simulator)` before the
/// audio session is set, before any permission is asked, and before the engine's input node
/// is touched. The refusal is unconditional on the OS permission state: granted permission
/// never overrides it. Playback with `microphone: false` opens no input and is untouched.
///
/// `scripts/check-microphone-lock.sh` proves from the sources that each entry point calls
/// ``refuseCaptureOnSimulator()`` before the first session, permission or input call, and
/// `MicrophoneLockTests` proves the refusal without booting a simulator.
enum MicrophoneLock {
    /// Whether this build targets a simulator, decided by the compiler.
    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
            true
        #else
            false
        #endif
    }

    /// The refusal every capture entry point throws on a simulator.
    static let simulatorRefusal =
        "microphone capture is refused on a simulator: a simulator's microphone is the Mac's, "
        + "so no audio session, permission request or input is opened; use a file instead"

    /// Throws ``LingoSpeakError/refused(_:)`` on a simulator, before anything is opened.
    ///
    /// The `isSimulator` parameter exists so tests can prove the refusal on a host build
    /// without booting a simulator; production callers use the compile-time default.
    static func refuseCaptureOnSimulator(isSimulator: Bool = isSimulator) throws {
        if isSimulator {
            throw LingoSpeakError.refused(simulatorRefusal)
        }
    }
}
