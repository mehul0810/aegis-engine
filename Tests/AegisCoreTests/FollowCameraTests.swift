import AegisCore
import XCTest

final class FollowCameraTests: XCTestCase {
    func testUnaffectedByAnAdjacentBlocker() {
        let distance = FollowCamera.clearDistance(from: [0, 0], toward: [0, 5],
                                                  blockers: [Bounds([1, 2], [2, 4])])
        XCTAssertEqual(distance, 5)
    }

    func testClipsAtNearestWallInEitherDirection() {
        let blockers = [Bounds([-1, 4], [1, 5]), Bounds([-1, 2], [1, 3])]
        let forward = FollowCamera.clearDistance(from: [0, 0], toward: [0, 7], blockers: blockers)
        let reverse = FollowCamera.clearDistance(from: [0, 7], toward: [0, 0], blockers: blockers)
        XCTAssertEqual(forward, 1.85, accuracy: 0.0001)
        XCTAssertEqual(reverse, 1.85, accuracy: 0.0001)
    }

    func testDiagonalAndAlreadyObstructed() {
        let box = Bounds([2, 2], [4, 4])
        let distance = FollowCamera.clearDistance(from: [0, 0], toward: [6, 6], blockers: [box], padding: 0)
        XCTAssertEqual(distance, Float(8).squareRoot(), accuracy: 0.0001)
        XCTAssertEqual(FollowCamera.clearDistance(from: [3, 3], toward: [5, 5], blockers: [box]), 0)
    }
}
