import XCTest

@testable import LingoSpeak

/// (a) Maria's package opens and describes itself.
final class AvatarPackageTests: XCTestCase {
    func testMariaOpens() throws {
        let maria = try Fixtures.mariaPackage()
        XCTAssertEqual(maria.id, "maria")
        XCTAssertEqual(maria.name, "Maria")
        XCTAssertEqual(maria.engine, "feathertalk")
        XCTAssertGreaterThan(maria.width, 0)
        XCTAssertGreaterThan(maria.height, 0)
        XCTAssertEqual(maria.fps, 25)
        XCTAssertGreaterThan(maria.frameCount, 0)
        XCTAssertEqual(maria.url, Fixtures.maria)
    }
}
