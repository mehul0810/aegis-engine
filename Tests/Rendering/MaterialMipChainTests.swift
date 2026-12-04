@testable import AegisMetal
import Metal
import XCTest

final class MaterialMipChainTests: XCTestCase {
    func testVersionOneSceneSnapshotMipPolicySharesChainAccountingAndSamplerSettings() throws {
        XCTAssertEqual(SceneSnapshotMaterialTexturePolicyV1.version, 1)
        XCTAssertFalse(SceneSnapshotMaterialTexturePolicyV1.usesMipChain(width: 1, height: 1))
        XCTAssertTrue(SceneSnapshotMaterialTexturePolicyV1.usesMipChain(width: 3, height: 1))

        let dimensions = try XCTUnwrap(
            SceneSnapshotMaterialTexturePolicyV1.mipDimensions(width: 3, height: 1)
        )
        XCTAssertEqual(dimensions.map { [$0.width, $0.height] }, [[3, 1], [1, 1]])
        XCTAssertEqual(SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(width: 3, height: 1), 16)
        XCTAssertEqual(SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(width: 1, height: 1), 4)
        XCTAssertNil(SceneSnapshotMaterialTexturePolicyV1.mipDimensions(width: 0, height: 1))
        XCTAssertNil(SceneSnapshotMaterialTexturePolicyV1.mipDimensions(width: Int.max, height: 1))
        XCTAssertEqual(SceneSnapshotMaterialTexturePolicyV1.logicalRGBA8ByteCount(width: 1_024, height: 1_024),
                       5_592_404)

        let sampler = SceneSnapshotMaterialTexturePolicyV1.samplerDescriptor()
        XCTAssertTrue(sampler.normalizedCoordinates)
        XCTAssertEqual(sampler.sAddressMode, .clampToEdge)
        XCTAssertEqual(sampler.tAddressMode, .clampToEdge)
        XCTAssertEqual(sampler.minFilter, .linear)
        XCTAssertEqual(sampler.magFilter, .linear)
        XCTAssertEqual(sampler.mipFilter, .linear)
    }

    func testColorAveragesInLinearLightAndAlphaStaysLinear() throws {
        let pixels: [UInt8] = [0, 0, 0, 0, 255, 255, 255, 255,
                               0, 0, 0, 0, 255, 255, 255, 255]
        let color = try XCTUnwrap(MaterialMipChain.make(width: 2, height: 2, rgba: pixels, encoding: .sRGB))
        XCTAssertEqual(color.count, 2)
        XCTAssertEqual(color[1].rgba, [188, 188, 188, 128])
        let data = try XCTUnwrap(MaterialMipChain.make(width: 2, height: 2, rgba: pixels, encoding: .linear))
        XCTAssertEqual(data[1].rgba, [128, 128, 128, 128])
    }

    func testOddDimensionsRetainAllTexels() throws {
        let pixels: [UInt8] = [0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255]
        let horizontal = try XCTUnwrap(MaterialMipChain.make(width: 3, height: 1, rgba: pixels, encoding: .linear))
        let vertical = try XCTUnwrap(MaterialMipChain.make(width: 1, height: 3, rgba: pixels, encoding: .linear))
        XCTAssertEqual(horizontal.last?.rgba, [85, 85, 85, 255])
        XCTAssertEqual(vertical.last?.rgba, [85, 85, 85, 255])
        let five: [UInt8] = [0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
                             0, 0, 0, 255, 255, 255, 255, 255]
        let fractional = try XCTUnwrap(MaterialMipChain.make(width: 5, height: 1, rgba: five, encoding: .linear))
        XCTAssertEqual(fractional[1].rgba, [0, 0, 0, 255, 102, 102, 102, 255])
        XCTAssertEqual(fractional[2].rgba, [51, 51, 51, 255])
    }

    func testBoundsAndMaximumChain() throws {
        XCTAssertNil(MaterialMipChain.make(width: Int.max, height: 1, rgba: [], encoding: .linear))
        XCTAssertNil(MaterialMipChain.make(width: 0, height: 1, rgba: [], encoding: .linear))
        XCTAssertNil(MaterialMipChain.make(width: 1, height: 1, rgba: [0], encoding: .linear))
        let levels = try XCTUnwrap(MaterialMipChain.make(width: 256, height: 256,
            rgba: [UInt8](repeating: 128, count: 256 * 256 * 4), encoding: .linear))
        XCTAssertEqual(levels.count, 9)
        XCTAssertEqual(levels.reduce(0) { $0 + $1.rgba.count }, 349_524)
        XCTAssertEqual(levels.last?.rgba, [128, 128, 128, 128])

        let large = try XCTUnwrap(MaterialMipChain.make(width: 1_024, height: 1_024,
            rgba: [UInt8](repeating: 128, count: 1_024 * 1_024 * 4), encoding: .linear))
        XCTAssertEqual(large.count, 11)
        XCTAssertEqual(large.reduce(0) { $0 + $1.rgba.count }, 5_592_404)
        XCTAssertEqual(large.last?.rgba, [128, 128, 128, 128])
    }
}
