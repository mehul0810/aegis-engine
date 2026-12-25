import AegisCore

/// Author-owned local diffuse scattering approximation for one fictional
/// character material. Radius and RGB Gaussian lengths use metres; the
/// caller owns calibration and content rights. Not a tissue transport model.
public struct SkinSurfaceRegion: Sendable {
    public let material: SceneMesh.MaterialHandle
    public let curvatureRadiusMetres: Double
    public let diffusionLengthsMetres: SIMD3<Double>
    package let profile: SkinDiffuseProfile

    public init?(material: SceneMesh.MaterialHandle, curvatureRadiusMetres: Double,
                 diffusionLengthsMetres: SIMD3<Double>) {
        guard let profile = SkinDiffuseProfile(material: material, radius: curvatureRadiusMetres,
                                                lengths: diffusionLengthsMetres) else { return nil }
        self.material = material
        self.curvatureRadiusMetres = curvatureRadiusMetres
        self.diffusionLengthsMetres = diffusionLengthsMetres
        self.profile = profile
    }

    public static var logicalBytesPerRegion: Int { 129 * MemoryLayout<SIMD4<Float>>.stride }

    public enum Failure: Error, Equatable {
        case invalidCount
        case duplicateMaterial(UInt16)
        case incompatibleMaterial(UInt16)
    }
}

extension SceneRenderMesh {
    /// Opt in to the existing scalar-textured dielectric direct-light
    /// response for up to eight local material regions. Every other
    /// submesh keeps its ordinary renderer response (eyes, clothing, etc).
    /// The generic path does not support a simultaneous vertexTarget.
    public init(identifier: SceneRenderIdentifier, mesh: SceneMesh,
                skinRegions: [SkinSurfaceRegion]) throws {
        guard (1...8).contains(skinRegions.count) else { throw SkinSurfaceRegion.Failure.invalidCount }
        var seen = Set<SceneMesh.MaterialHandle>()
        for region in skinRegions {
            guard seen.insert(region.material).inserted else {
                throw SkinSurfaceRegion.Failure.duplicateMaterial(region.material.rawValue)
            }
            guard mesh.materials.contains(where: {
                $0.handle == region.material && $0.variantV1 == .metallicRoughnessTextured &&
                    $0.resolvedMetallicRoughness?.metallic == 0
            }) else { throw SkinSurfaceRegion.Failure.incompatibleMaterial(region.material.rawValue) }
        }
        self.init(identifier: identifier, mesh: mesh)
        surface = .skinSet(skinRegions.sorted { $0.material.rawValue < $1.material.rawValue }.map(\.profile))
    }
}

extension StreetMeshSkin {
    /// Opt in to the existing mapped skinned surface response and
    /// per-primitive texture gradients on one selected dielectric region.
    /// StreetRenderer's existing shadow/environment exclusions still apply.
    /// The value is immutable; nil/throw leaves the source binding unchanged.
    public func withSkinRegion(_ region: SkinSurfaceRegion) throws -> Self {
        guard binding.mesh.materials.contains(where: {
            $0.handle == region.material && $0.variantV1 == .mapped &&
                $0.resolvedMetallicRoughness?.metallic == 0
        }) else { throw SkinSurfaceRegion.Failure.incompatibleMaterial(region.material.rawValue) }
        var copy = self
        copy.usesSurfaceGradients = true
        copy.diffusion = region.profile
        return copy
    }
}
