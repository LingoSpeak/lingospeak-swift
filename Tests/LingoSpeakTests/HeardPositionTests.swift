import XCTest

@testable import LingoSpeak

/// The heard position across timeline resets: a flush or a rate change
/// starts a new generation on the player, and the position the listener
/// has reached carries over it instead of starting from zero.
final class HeardPositionTests: XCTestCase {
    private func reading(heard: Double, rate: Double = 24_000, generation: Int) -> PlayoutReading {
        PlayoutReading(output: heard, heard: heard, rate: rate, generation: generation)
    }

    func testAccumulatesWithinOneGeneration() {
        var position = HeardPosition()
        XCTAssertEqual(position.seconds, 0, accuracy: 1e-9)
        position.observe(reading(heard: 12_000, generation: 0))
        XCTAssertEqual(position.seconds, 0.5, accuracy: 1e-9)
        position.observe(reading(heard: 36_000, generation: 0))
        XCTAssertEqual(position.seconds, 1.5, accuracy: 1e-9)
    }

    func testNewGenerationBanksWhatTheLastReached() {
        var position = HeardPosition()
        position.observe(reading(heard: 48_000, generation: 0))
        position.observe(reading(heard: 0, generation: 1))
        XCTAssertEqual(position.seconds, 2, accuracy: 1e-9)
        position.observe(reading(heard: 12_000, generation: 1))
        XCTAssertEqual(position.seconds, 2.5, accuracy: 1e-9)
        position.observe(reading(heard: 24_000, rate: 48_000, generation: 2))
        XCTAssertEqual(position.seconds, 3, accuracy: 1e-9)
    }

    func testBackwardsReadingNeverLowersThePosition() {
        var position = HeardPosition()
        position.observe(reading(heard: 48_000, generation: 0))
        position.observe(reading(heard: 12_000, generation: 0))
        XCTAssertEqual(position.seconds, 2, accuracy: 1e-9)
    }

    func testZeroRateReadingDoesNotMove() {
        var position = HeardPosition()
        position.observe(reading(heard: 48_000, rate: 0, generation: 0))
        XCTAssertEqual(position.seconds, 0, accuracy: 1e-9)
    }
}
