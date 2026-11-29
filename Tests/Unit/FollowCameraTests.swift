import AegisCore
import simd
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

    func testRaisedCameraOccluderClipsOnlyWhenItIntersectsInThreeDimensions() throws {
        let anchor: SIMD2<Float> = [0, 0]
        let target: SIMD3<Float> = [0, 1, 6]
        let eye: SIMD3<Float> = [0, 3, -4]
        let plate = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 2, -3.5], upper: [1, 4, -2.5]))
        let volumes = try XCTUnwrap(CameraOccluders([plate]))
        let clipped = FollowCamera.clearEye(anchor: anchor, target: target, eye: eye, blockers: [], occluders: volumes)
        XCTAssertGreaterThan(clipped.z, eye.z)
        XCTAssertLessThan(clipped.z, 0)
        XCTAssertGreaterThan(simd_distance(clipped, target), 0.25)
        XCTAssertEqual(FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                             blockers: [], occluders: .empty), eye)
        let highPlate = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 5, -3.5], upper: [1, 6, -2.5]))
        let high = try XCTUnwrap(CameraOccluders([highPlate]))
        XCTAssertEqual(FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                             blockers: [], occluders: high), eye)
        let closer = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 1, -2], upper: [1, 4, -1]))
        let forwardOrder = try XCTUnwrap(CameraOccluders([plate, closer]))
        let reverseOrder = try XCTUnwrap(CameraOccluders([closer, plate]))
        let nearest = FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                             blockers: [], occluders: forwardOrder)
        XCTAssertGreaterThan(nearest.z, clipped.z)
        XCTAssertEqual(nearest, FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                                      blockers: [], occluders: reverseOrder))
    }

    func testUnsafeCandidateKeepsTheExistingCamera() throws {
        let anchor: SIMD2<Float> = [0, 0]
        let eye: SIMD3<Float> = [0, 3, -4]
        let target: SIMD3<Float> = [4, 1, 6]
        let plate = try XCTUnwrap(CameraOccluders.Volume(lower: [0.3, 2, -3], upper: [2, 4, -2]))
        let volumes = try XCTUnwrap(CameraOccluders([plate]))
        let wall = Bounds([0.2, -3], [2, -0.5])
        let proposed = FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                              blockers: [], occluders: volumes)
        XCTAssertNotEqual(proposed, eye)
        let proposedPlan = SIMD2<Float>(proposed.x, proposed.z)
        XCTAssertLessThan(FollowCamera.clearDistance(from: anchor, toward: proposedPlan, blockers: [wall]),
                          simd_distance(anchor, proposedPlan))
        XCTAssertEqual(FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                             blockers: [wall], occluders: volumes), eye)
        let transitionWall = Bounds([0.45, -3.3], [0.65, -2.7])
        let eyePlan = SIMD2<Float>(eye.x, eye.z)
        XCTAssertEqual(FollowCamera.clearDistance(from: anchor, toward: proposedPlan, blockers: [transitionWall]),
                       simd_distance(anchor, proposedPlan))
        XCTAssertLessThan(FollowCamera.clearDistance(from: eyePlan, toward: proposedPlan, blockers: [transitionWall]),
                          simd_distance(eyePlan, proposedPlan))
        XCTAssertEqual(FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                             blockers: [transitionWall], occluders: volumes), eye)
        let coveringTarget = try XCTUnwrap(CameraOccluders.Volume(lower: [3, 0, 5], upper: [5, 2, 7]))
        let covering = try XCTUnwrap(CameraOccluders([coveringTarget]))
        XCTAssertEqual(FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                             blockers: [], occluders: covering), eye)
        let forwardPlate = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 1, 2], upper: [3, 3, 4]))
        let forward = try XCTUnwrap(CameraOccluders([forwardPlate]))
        XCTAssertEqual(FollowCamera.clearEye(anchor: anchor, target: target, eye: eye,
                                             blockers: [], occluders: forward), eye)
    }

    func testCameraOccludersRejectInvalidOrExcessiveInput() throws {
        XCTAssertNil(CameraOccluders.Volume(lower: [0, 0, 0], upper: [0, 1, 1]))
        XCTAssertNil(CameraOccluders.Volume(lower: [.nan, 0, 0], upper: [1, 1, 1]))
        XCTAssertNil(CameraOccluders.Volume(lower: [0, 0, 0], upper: [1025, 1, 1]))
        let volume = try XCTUnwrap(CameraOccluders.Volume(lower: [0, 0, 0], upper: [1, 1, 1]))
        XCTAssertNotNil(CameraOccluders(Array(repeating: volume, count: CameraOccluders.limit)))
        XCTAssertNil(CameraOccluders(Array(repeating: volume, count: CameraOccluders.limit + 1)))
        let volumes = try XCTUnwrap(CameraOccluders([volume]))
        let extremeEye: SIMD3<Float> = [Float.greatestFiniteMagnitude, 2, 0]
        XCTAssertEqual(FollowCamera.clearEye(anchor: [0, 0], target: [0, 1, 1], eye: extremeEye,
                                             blockers: [], occluders: volumes), extremeEye)
    }
}
