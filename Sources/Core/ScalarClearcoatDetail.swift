/// Opt-in quality/reference variants for the existing scalar glTF clearcoat
/// layer. No new texture slots, BRDF or shader family. The consumer decides
/// which authored materials may change detail and when to replace a mesh.
public struct ScalarClearcoatDetail: Equatable, Sendable {
    public let coatWeight: Float
    public let minimumCoatRoughness: Float

    /// A coat weight of zero permits the existing shader's no-coat early
    /// path. A roughness floor broadens a very sharp lobe while the layer
    /// remains enabled; it is not an equivalent-appearance or cost claim.
    public init?(coatWeight: Float, minimumCoatRoughness: Float = 0) {
        guard (0...1).contains(coatWeight), (0...1).contains(minimumCoatRoughness) else { return nil }
        self.coatWeight = coatWeight
        self.minimumCoatRoughness = minimumCoatRoughness
    }

    public static let authored = ScalarClearcoatDetail(coatWeight: 1)!
    public static let substrateOnly = ScalarClearcoatDetail(coatWeight: 0)!

    /// Derive a material from the ORIGINAL authored material, not from an
    /// already reduced variant. Retain the base substrate and UV bindings.
    /// Crucially, preserve the resolved implicit matte dielectric if the
    /// authored coat was the only reason the renderer chose PBR shading.
    /// This prevents disabling the coat from accidentally selecting legacy
    /// shading and makes bare/coated comparisons use the same substrate.
    public func material(from original: SceneMesh.Material) -> SceneMesh.Material? {
        guard original.clearcoatFactor > 0 else { return original }
        let factor = original.clearcoatFactor * coatWeight
        let roughness = factor == 0 ? original.clearcoatRoughnessFactor
            : max(original.clearcoatRoughnessFactor, minimumCoatRoughness)
        if factor == original.clearcoatFactor, roughness == original.clearcoatRoughnessFactor { return original }
        return SceneMesh.Material(handle: original.handle, linearColor: original.linearColor,
            baseColor: original.baseColor, metallicRoughness: original.resolvedMetallicRoughness,
            metallicRoughnessMap: original.metallicRoughnessMap, normalMap: original.normalMap,
            normalScale: original.normalScale, emissiveFactor: original.emissiveFactor,
            clearcoatFactor: factor, clearcoatRoughnessFactor: roughness)
    }

    public struct Selection: Sendable {
        public let material: SceneMesh.MaterialHandle
        public let detail: ScalarClearcoatDetail

        public init(material: SceneMesh.MaterialHandle, detail: ScalarClearcoatDetail) {
            self.material = material
            self.detail = detail
        }
    }

    /// Build a validated alternate mesh at cook/load time. Keep geometry,
    /// submesh handles, normals, tangents and material images unchanged.
    /// Select only known handles exactly once. A rejected replacement
    /// returns nil without changing the original. Use the renderer's
    /// existing resource generation/retirement contract for publication.
    public static func mesh(from original: SceneMesh, selections: [Selection]) -> SceneMesh? {
        guard selections.count <= SceneMesh.materialLimit else { return nil }
        var byHandle: [SceneMesh.MaterialHandle: ScalarClearcoatDetail] = [:]
        for selection in selections {
            guard byHandle.updateValue(selection.detail, forKey: selection.material) == nil,
                  original.materials.contains(where: { $0.handle == selection.material }) else { return nil }
        }
        if byHandle.isEmpty { return original }
        var materials = [SceneMesh.Material]()
        materials.reserveCapacity(original.materials.count)
        for authored in original.materials {
            if let detail = byHandle[authored.handle] {
                guard let variant = detail.material(from: authored) else { return nil }
                materials.append(variant)
            } else {
                materials.append(authored)
            }
        }
        if materials == original.materials { return original }
        return SceneMesh(vertices: original.vertices, indices: original.indices,
                         materials: materials, submeshes: original.submeshes)
    }
}
