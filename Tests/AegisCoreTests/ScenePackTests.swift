import AegisAssets
import AegisCore
import Foundation
import XCTest

final class ScenePackTests: XCTestCase {
    func testBundleMatchesTheExpectedWorld() throws {
        XCTAssertEqual(try StreetPack.bundledLab(), .testStreet)
    }

    func testRejectsExcessBytesAndMalformedInput() throws {
        XCTAssertThrowsError(try StreetPack.decode(Data(repeating: 32, count: StreetPack.maximumBytes + 1))) {
            XCTAssertEqual($0 as? ScenePackError, .tooLarge)
        }
        XCTAssertThrowsError(try StreetPack.decode(Data("{".utf8))) {
            XCTAssertEqual($0 as? ScenePackError, .malformed)
        }
    }

    func testRejectsVersionAndInvalidGeometry() throws {
        let versioned = try pack(["version": 99])
        XCTAssertThrowsError(try StreetPack.decode(versioned)) {
            XCTAssertEqual($0 as? ScenePackError, .unsupportedVersion(99))
        }
        let fixtures: [[String: Any]] = [
            ["bounds": [[25, 44], [-25, -16]]],
            ["bounds": [[-25, -200], [25, 100]]],
            ["buildings": [[[0, -1], [3, 1]]]],
            ["buildings": Array(repeating: [[-23, -37], [-9, -22]], count: 65)],
            ["player": [1, 1, 1]], ["player": [1, 2000]], ["player": [1, 2]],
            ["car": [-10, -30]], ["goal": [3, -32]]
        ]
        for fixture in fixtures {
            let bytes = try pack(fixture)
            XCTAssertThrowsError(try StreetPack.decode(bytes), "\(fixture)") {
                XCTAssertEqual($0 as? ScenePackError, .invalidGeometry)
            }
        }
    }

    private func pack(_ changes: [String: Any]) throws -> Data {
        let base: [String: Any] = ["version": 1, "bounds": [[-25, -44], [25, 16]],
                                   "buildings": [[[-23, -37], [-9, -22]]],
                                   "player": [1, 7], "car": [1, 2], "goal": [1, -32]]
        return try JSONSerialization.data(withJSONObject: base.merging(changes) { _, new in new })
    }
}
