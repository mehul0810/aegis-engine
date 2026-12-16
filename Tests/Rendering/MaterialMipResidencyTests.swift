@testable import AegisMetal
import Metal
import XCTest

final class MaterialMipResidencyTests: XCTestCase {
    func testBudgetIncludesTailAndNeverDropsBeyondPolicy() throws {
        let maps: [MaterialMipResidency.Map] = [.init(edge: 8, format: .r8), .init(edge: 4, format: .rgba8)]
        let full = try XCTUnwrap(MaterialMipResidency(maps: maps, maximumBytes: 169, maximumDrop: 1))
        XCTAssertEqual(full.firstLevel, 0)
        XCTAssertEqual(full.logicalByteCount, 169)
        let compact = try XCTUnwrap(MaterialMipResidency(maps: maps, maximumBytes: 168, maximumDrop: 1))
        XCTAssertEqual(compact.logicalByteCount, 41)
        XCTAssertEqual(compact.residentEdge(at: 0), 4)
        XCTAssertEqual(compact.residentEdge(at: 1), 2)
        XCTAssertNil(compact.residentEdge(at: -1))
        XCTAssertNil(MaterialMipResidency(maps: maps, maximumBytes: 40, maximumDrop: 1))
        XCTAssertNil(MaterialMipResidency(maps: maps, maximumBytes: 168, maximumDrop: 0))
        XCTAssertNil(MaterialMipResidency(maps: [.init(edge: 2048, format: .rgba8)],
                                          maximumBytes: Int.max, maximumDrop: 1))
        XCTAssertNotNil(MaterialMipResidency(maps: [.init(edge: 1024, format: .rgba8)],
                                             maximumBytes: Int.max, maximumDrop: 1))
        for edge in [0, 3, 32_768, Int.max] {
            XCTAssertNil(MaterialMipResidency(maps: [.init(edge: edge, format: .r8)],
                                              maximumBytes: .max, maximumDrop: 1))
        }
    }

    func testOpposingSlopesBroadenRoughnessAndConstantSlopeDoesNot() throws {
        let maps: [MaterialMipResidency.Map] = [.init(edge: 2, format: .rgba8)]
        let plan = try XCTUnwrap(MaterialMipResidency(maps: maps, maximumBytes: 20, maximumDrop: 0))
        // ±30 along X, constant Y, roughness 40. Expected sqrt(30²+40²).
        let row: [UInt8] = [98, 144, 20, 40, 158, 144, 80, 40]
        let rgba = Data(row + row)
        XCTAssertNil(plan.slopeLevels(at: 0, rgba: rgba.dropLast(), slopeScale: 1))
        XCTAssertNil(plan.slopeLevels(at: 0, rgba: rgba, slopeScale: .nan))
        let levels = try XCTUnwrap(plan.slopeLevels(at: 0, rgba: rgba, slopeScale: 1))
        XCTAssertEqual(levels.first?.rgba, Array(rgba))
        XCTAssertEqual(levels.last?.rgba, [128, 144, 50, 50])
        let constant = Data(Array(repeating: Array(row.prefix(4)), count: 4).flatMap { $0 })
        XCTAssertEqual(plan.slopeLevels(at: 0, rgba: constant, slopeScale: 1)?.last?.rgba, [98,144,20,40])
    }

    func testTrimmedTextureMatchesReferenceMipsAndRecoversAfterRejection() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory else {
            throw XCTSkip("Requires shared Metal textures")
        }
        let maps: [MaterialMipResidency.Map] = [.init(edge: 4, format: .rgba8)]
        let plan = try XCTUnwrap(MaterialMipResidency(maps: maps, maximumBytes: 20, maximumDrop: 1))
        let row: [UInt8] = [98,128,0,40, 98,128,0,40, 158,128,100,40, 158,128,100,40]
        let source = Data(row + row + row + row)
        XCTAssertNil(plan.uploadSlopeRoughness(at: 1, device: device, rgba: source, slopeScale: 1))
        let map = try XCTUnwrap(plan.uploadSlopeRoughness(at: 0, device: device, rgba: source, slopeScale: 1))
        XCTAssertEqual(map.width, 2)
        XCTAssertEqual(map.mipmapLevelCount, 2)
        var pixel = [UInt8](repeating: 0, count: 4)
        for (lod, expected): (Int, [UInt8]) in [(0, [98,128,0,40]), (1, [128,128,50,50])] {
            pixel.withUnsafeMutableBytes { bytes in
                map.getBytes(bytes.baseAddress!, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: lod)
            }
            XCTAssertEqual(pixel, expected)
        }
    }
}
