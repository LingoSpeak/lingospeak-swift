import XCTest

@testable import LingoSpeak

/// The simulator microphone lock, proven without booting a simulator.
///
/// A simulator's microphone is the Mac's, so `AudioIO(microphone: true)` must refuse on a
/// simulator build before the audio session is set or the input node is touched — and it
/// must refuse whatever the OS permission state is (granted permission never overrides the
/// lock; the refusal does not even look at it). The `isSimulator` parameters let this run on
/// a Mac host build; `scripts/check-microphone-lock.sh` proves from the sources that the
/// refusal precedes every session, permission and input call in the kit and the demo.
final class MicrophoneLockTests: XCTestCase {
    func testSimulatorRefusesMicrophoneAudioBeforeOpeningAnything() {
        XCTAssertThrowsError(try AudioIO(microphone: true, isSimulator: true)) { error in
            XCTAssertEqual(error as? LingoSpeakError, .refused(MicrophoneLock.simulatorRefusal))
        }
    }

    func testRefusalIsUnconditionalOnASimulatorAndSilentElsewhere() {
        XCTAssertThrowsError(try MicrophoneLock.refuseCaptureOnSimulator(isSimulator: true)) { error in
            XCTAssertEqual(error as? LingoSpeakError, .refused(MicrophoneLock.simulatorRefusal))
        }
        XCTAssertNoThrow(try MicrophoneLock.refuseCaptureOnSimulator(isSimulator: false))
    }

#if targetEnvironment(simulator)
    func testSimulatorBuildDefaultsToRefusal() {
        XCTAssertTrue(MicrophoneLock.isSimulator)
        XCTAssertThrowsError(try AudioIO(microphone: true)) { error in
            XCTAssertEqual(error as? LingoSpeakError, .refused(MicrophoneLock.simulatorRefusal))
        }
    }
#else
    func testHostBuildIsNotASimulator() {
        XCTAssertFalse(MicrophoneLock.isSimulator)
    }
#endif
}
