import AegisCore
@testable import AegisMetal
import XCTest

final class StreetInstancedMaterialsTests: XCTestCase {
    func testPaletteIsBoundedAndOptionalGroupsRemainDisabled() throws {
        XCTAssertNil(StreetInstancedMaterials().palette)
        let road = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.2, roughness: 0.8))
        let vehicle = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 1, roughness: 0))
        let palette = try XCTUnwrap(StreetInstancedMaterials(road: road, vehicleBody: vehicle).palette)
        XCTAssertEqual(palette.road, [0.2, 0.8, 1, 0])
        XCTAssertEqual(palette.structures, .zero)
        XCTAssertEqual(palette.vehicleBody, [1, 0, 1, 0])
        XCTAssertEqual(MemoryLayout<InstancedMaterialPalette>.stride, 48)
        XCTAssertEqual(MemoryLayout<InstancedMaterialPalette>.offset(of: \.road), 0)
        XCTAssertEqual(MemoryLayout<InstancedMaterialPalette>.offset(of: \.structures), 16)
        XCTAssertEqual(MemoryLayout<InstancedMaterialPalette>.offset(of: \.vehicleBody), 32)
    }

    func testInvalidMaterialFactorsCannotEnterOverrides() {
        for invalid: Float in [.nan, .infinity, -.infinity, -0.01, 1.01] {
            XCTAssertNil(SceneMesh.MetallicRoughness(metallic: invalid, roughness: 0.5))
            XCTAssertNil(SceneMesh.MetallicRoughness(metallic: 0.5, roughness: invalid))
        }
    }
}
