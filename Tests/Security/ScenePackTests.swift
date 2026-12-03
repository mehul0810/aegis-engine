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

    func testRejectsEveryTruncatedPrefixOfAValidBoundedPack() throws {
        let valid = try pack([:])
        XCTAssertLessThanOrEqual(valid.count, StreetPack.maximumBytes)
        XCTAssertNoThrow(try StreetPack.decode(valid))

        for count in 0..<valid.count {
            XCTAssertThrowsError(try StreetPack.decode(Data(valid.prefix(count))),
                                 "Accepted truncated synthetic input at byte count \(count)")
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
            ["player": [1, 2000]], ["player": [1, 2]],
            ["car": [-10, -30]], ["goal": [3, -32]]
        ]
        for fixture in fixtures {
            let bytes = try pack(fixture)
            XCTAssertThrowsError(try StreetPack.decode(bytes), "\(fixture)") {
                XCTAssertEqual($0 as? ScenePackError, .invalidGeometry)
            }
        }
    }

    func testRejectsExcessiveStreetJSONCollectionsAndNesting() throws {
        let room: [String: Any] = ["building": 0, "doorCenter": -30, "doorWidth": 2]
        var oversizedBuildings: [Any] = Array(repeating: [[-23, -37], [-9, -22]], count: 64)
        oversizedBuildings.append("not a building")
        var oversizedInteriors: [Any] = Array(repeating: room, count: 8)
        oversizedInteriors.append("not an interior")
        let payloads = [
            try pack(["buildings": oversizedBuildings]),
            try pack(["interiors": oversizedInteriors]),
            try pack(["player": [1, 2, "not a coordinate"]]),
        ]

        var nested = String(decoding: try pack([:]), as: UTF8.self)
        nested.removeLast()
        nested += ",\"ignored\":" + String(repeating: "[", count: 17)
            + "0" + String(repeating: "]", count: 17) + "}"

        for payload in payloads {
            XCTAssertLessThanOrEqual(payload.count, StreetPack.maximumBytes)
            XCTAssertThrowsError(try StreetPack.decode(payload)) {
                XCTAssertEqual($0 as? ScenePackError, .invalidGeometry)
            }
        }
        let excessiveNesting = Data(nested.utf8)
        XCTAssertLessThanOrEqual(excessiveNesting.count, StreetPack.maximumBytes)
        XCTAssertThrowsError(try StreetPack.decode(excessiveNesting)) {
            XCTAssertEqual($0 as? ScenePackError, .malformed)
        }
    }

    func testVersionTwoInteriorsRejectInvalidOrObstructedDoors() throws {
        let room: [String: Any] = ["building": 0, "doorCenter": -30, "doorWidth": 2]
        XCTAssertEqual(try StreetPack.decode(pack(["version": 2, "interiors": [room]])).interiors.count, 1)
        let invalid: [[String: Any]] = [
            ["interiors": [room]],
            ["version": 2, "interiors": [room, room]],
            ["version": 2, "interiors": [["building": 1, "doorCenter": -30, "doorWidth": 2]]],
            ["version": 2, "interiors": [["building": 0, "doorCenter": -37, "doorWidth": 2]]],
            ["version": 2, "interiors": [room], "buildings": [[[-23, -37], [-10, -22]], [[-9.9, -31], [-8.75, -29]]]],
        ]
        for fixture in invalid {
            XCTAssertThrowsError(try StreetPack.decode(pack(fixture))) {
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
