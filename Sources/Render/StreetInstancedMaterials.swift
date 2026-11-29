import AegisCore
import simd

/// Optional material overrides for three bounded groups of the street lab's instanced geometry.
/// Omitted groups keep their legacy shading; these values do not modify gameplay or collision.
public struct StreetInstancedMaterials: Sendable {
    public let road: SceneMesh.MetallicRoughness?
    public let structures: SceneMesh.MetallicRoughness?
    public let vehicleBody: SceneMesh.MetallicRoughness?

    public init(road: SceneMesh.MetallicRoughness? = nil, structures: SceneMesh.MetallicRoughness? = nil,
                vehicleBody: SceneMesh.MetallicRoughness? = nil) {
        self.road = road
        self.structures = structures
        self.vehicleBody = vehicleBody
    }

    var palette: InstancedMaterialPalette? {
        guard road != nil || structures != nil || vehicleBody != nil else { return nil }
        func entry(_ value: SceneMesh.MetallicRoughness?) -> SIMD4<Float> {
            value.map { SIMD4($0.metallic, $0.roughness, 1, 0) } ?? .zero
        }
        return InstancedMaterialPalette(road: entry(road), structures: entry(structures), vehicleBody: entry(vehicleBody))
    }
}

// Three SIMD4s have the same layout as the matching Metal struct.
struct InstancedMaterialPalette {
    var road: SIMD4<Float>
    var structures: SIMD4<Float>
    var vehicleBody: SIMD4<Float>
}
