import Foundation
import XCTest

/// The fixture root and the runtime's input root must be the same folder: the package these
/// tests open is found under ``Fixtures/dataFolder``, and the shared encoder the engine loads
/// is resolved by the runtime under the process home. Rooting the fixtures in the temporary
/// directory instead put the two in different places, and the engine tests skipped in the iOS
/// simulator even with every input installed in the simulator's home.
final class FixturesTests: XCTestCase {
    func testDataFolderIsRootedAtTheProcessHome() {
        let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let folder = Fixtures.resolveDataFolder(
            homeDirectory: "/simulator-home", temporaryDirectory: temporary)
        XCTAssertEqual(
            folder.path(percentEncoded: false),
            "/simulator-home/Library/Application Support/LingoSpeak/")
    }

    func testDataFolderFallsBackToTemporaryWithoutAHome() {
        let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true)
        for home in [nil, ""] as [String?] {
            let folder = Fixtures.resolveDataFolder(
                homeDirectory: home, temporaryDirectory: temporary)
            XCTAssertEqual(
                folder.path(percentEncoded: false),
                "/tmp/Library/Application Support/LingoSpeak/")
        }
    }
}
