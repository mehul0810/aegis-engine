import AegisCore
@testable import AegisMetal
import XCTest

final class CameraOcclusionTests: XCTestCase {
    func testDrivingIgnoresCameraOnlyOccluders() throws {
        let volume = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 2, -3.5], upper: [1, 4, -2.5]))
        let occluders = try XCTUnwrap(CameraOccluders([volume]))
        let eye: SIMD3<Float> = [0, 3, -4]
        let resolved = StreetRenderer.occlusionAdjustedEye(anchor: [0, 0], target: [0, 1, 6], eye: eye,
                                                            blockers: [], occluders: occluders, driving: true)
        XCTAssertEqual(resolved, eye)
        let walking = StreetRenderer.occlusionAdjustedEye(anchor: [0, 0], target: [0, 1, 6], eye: eye,
                                                           blockers: [], occluders: occluders, driving: false)
        XCTAssertNotEqual(walking, eye)
    }
}
