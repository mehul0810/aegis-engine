import AegisCore
import XCTest

@testable import AegisMetal

final class NormalDistributionMapTests: XCTestCase {
    func testCoverageMipsRetainAsymmetricPopulationAndIgnoreAlpha() throws {
        let image = try XCTUnwrap(
            SceneMesh.LinearTexture(
                width: 4, height: 1,
                rgba: [
                    128, 128, 255, 255, 128, 128, 255, 7,
                    176, 128, 230, 0, 128, 68, 239, 255,
                ]))
        let map = try XCTUnwrap(NormalDistributionMap(image))
        XCTAssertEqual(
            map.directions, [[128, 128, 255, 0], [176, 128, 230, 0], [128, 68, 239, 0]])
        let levels = try XCTUnwrap(
            MaterialMipChain.make(width: 4, height: 1, rgba: map.weights, encoding: .linear))
        XCTAssertEqual(levels.last?.rgba, [128, 64, 64, 0])
    }

    func testFifthDirectionIsRejected() throws {
        let pixels: [UInt8] = (128...132).flatMap { [UInt8($0), 128, 255, 255] }
        let image = try XCTUnwrap(SceneMesh.LinearTexture(width: 5, height: 1, rgba: pixels))
        XCTAssertNil(NormalDistributionMap(image))
    }

    func testOptInRequiresCompatibleDecorationBeforeGPUAllocation() throws {
        XCTAssertThrowsError(
            try StreetRenderer(
                device: nil, color: .rgba16Float,
                normalDistributionFiltering: true)
        ) { error in
            guard case RenderError.badCommand = error else {
                return XCTFail("Expected configuration rejection before device allocation")
            }
        }
    }
}
