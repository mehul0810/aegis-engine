import AegisCore
@testable import AegisMetal
import XCTest

final class StreetFrontageMaterialTests: XCTestCase {
    func testValidationAndIsolatedAtlasCrop() throws {
        let base = try XCTUnwrap(SceneMesh.BaseColor(width: 4, height: 2, rgba: [UInt8](0..<32)))
        let data = try XCTUnwrap(SceneMesh.LinearTexture(width: 4, height: 2, rgba: [UInt8](0..<32)))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.5, roughness: 0.8))
        let tile = try XCTUnwrap(StreetFrontageMaterial.Tile(x: 1, y: 0, width: 2, height: 2))
        let material = try XCTUnwrap(StreetFrontageMaterial(buildingIndex: 0, baseColor: base,
                                      metallicRoughnessMap: data, factors: factors, metersPerTile: 2, tile: tile))
        XCTAssertEqual(material.cropped(base.rgba), Array(4..<12) + Array(20..<28))
        XCTAssertTrue(material.supports(.testStreet))
        let levels = try XCTUnwrap(MaterialMipChain.make(width: 2, height: 2, rgba: material.cropped(base.rgba), encoding: .linear))
        XCTAssertEqual(levels.last?.rgba, [14, 15, 16, 17])
        for distance: Float in [.nan, .infinity, 0, 0.249, 64.01] {
            XCTAssertNil(StreetFrontageMaterial(buildingIndex: 0, baseColor: base, metallicRoughnessMap: data,
                                                factors: factors, metersPerTile: distance))
        }
        for index in [-1, 64, Int.max] {
            XCTAssertNil(StreetFrontageMaterial(buildingIndex: index, baseColor: base, metallicRoughnessMap: data,
                                                factors: factors, metersPerTile: 1))
        }
        XCTAssertNil(StreetFrontageMaterial.Tile(x: Int.max, y: 0, width: 1, height: 1))
        XCTAssertNil(StreetFrontageMaterial.Tile(x: 255, y: 0, width: 2, height: 1))
        let beyond = try XCTUnwrap(StreetFrontageMaterial.Tile(x: 3, y: 1, width: 2, height: 1))
        XCTAssertNil(StreetFrontageMaterial(buildingIndex: 0, baseColor: base, metallicRoughnessMap: data,
                                            factors: factors, metersPerTile: 1, tile: beyond))
        let otherSize = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 0, 0, 0]))
        XCTAssertNil(StreetFrontageMaterial(buildingIndex: 0, baseColor: base, metallicRoughnessMap: otherSize,
                                            factors: factors, metersPerTile: 1))
        let missing = try XCTUnwrap(StreetFrontageMaterial(buildingIndex: 10, baseColor: base,
                                     metallicRoughnessMap: data, factors: factors, metersPerTile: 1))
        XCTAssertFalse(missing.supports(.testStreet))
        XCTAssertThrowsError(try StreetRenderer(device: nil, color: .bgra8Unorm_srgb, frontageMaterial: missing)) {
            XCTAssertTrue($0.localizedDescription.contains("bounded layout"))
        }
        let roomBounds = Bounds([9, -10], [15, 0])
        let room = try XCTUnwrap(StreetInterior(bounds: roomBounds, doorCenter: -5, doorWidth: 2))
        let roomLayout = StreetLayout(footprint: Bounds([-20, -20], [20, 20]), buildings: [roomBounds],
                                      playerStart: [0, 0], carStart: [1, 0], goal: [0, -10], interiors: [0: room])
        XCTAssertFalse(material.supports(roomLayout))
        let straddling = StreetLayout(footprint: Bounds([-20, -20], [20, 20]), buildings: [Bounds([-1, -1], [1, 1])],
                                      playerStart: [0, 0], carStart: [1, 0], goal: [0, -10])
        XCTAssertFalse(material.supports(straddling))
    }
}
