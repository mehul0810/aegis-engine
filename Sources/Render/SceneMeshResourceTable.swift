import AegisCore

/// Immutable mesh registration for a street scene. Handles are scoped to
/// this input table, and each renderer uploads its own copy at initialization.
public struct SceneMeshResourceTable: Sendable {
    public struct Handle: RawRepresentable, Hashable, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
    }

    public struct Entry: Sendable {
        public let handle: Handle
        public let mesh: SceneMesh

        public init(handle: Handle, mesh: SceneMesh) {
            self.handle = handle
            self.mesh = mesh
        }
    }

    public static let maximumEntries = 8
    /// Default logical budget for the bounded registration table.
    public static let maximumLogicalBytes = 8 * 1024 * 1024
    public let entries: [Entry]
    public let estimatedLogicalBytes: Int
    public let logicalByteBudget: Int
    public let shareIdenticalTextures: Bool
    public let shareMaterialPipelines: Bool
    public let measureUploadTiming: Bool
    package private(set) var allowsOffscreenReplacement = false
    package private(set) var streetActors: (vehicle: Handle, pedestrian: Handle)?

    /// Opt in to rigid actor replacement on StreetSimulation frames. Both meshes
    /// use metres, ground-centred origins and -Z forward. Explicit snapshots
    /// continue to select their own placements.
    public func bindingStreetActors(vehicle: Handle, pedestrian: Handle) -> Self? {
        guard !allowsOffscreenReplacement,
              entries.contains(where: { $0.handle == vehicle }),
              entries.contains(where: { $0.handle == pedestrian }) else { return nil }
        var copy = self
        copy.streetActors = (vehicle, pedestrian)
        return copy
    }
    private(set) var uploadBudget: ResourceResidencyBudget?

    /// Charge temporary registered mesh upload work, including later per-handle
    /// mutations. Each renderer uses the budget of the table it was created with.
    public func withUploadBudget(_ budget: ResourceResidencyBudget) -> Self {
        var copy = self
        copy.uploadBudget = budget
        return copy
    }

    package static let mipLookupBytes = 256 * MemoryLayout<Double>.stride

    /// Estimate packed geometry, mip payloads and the mip conversion lookup table.
    /// Excludes allocator overhead, driver storage and pipeline compilation.
    public static func estimatedUploadBytes(for mesh: SceneMesh) -> Int {
        logicalBytes(for: mesh) + mipLookupBytes
    }

    /// Counts vertices, indices, tangent storage, textures and a conservative mip allowance.
    /// Driver alignment, pipeline state and the legacy decoration are outside this table's budget.
    /// Sharing is renderer-local. The conservative registration charge remains the same.
    /// Callers replacing tables can pass the bytes left after charging assets still in use.
    public init?(_ entries: [Entry], shareIdenticalTextures: Bool = false, measureUploadTiming: Bool = false,
                 logicalByteBudget: Int = SceneMeshResourceTable.maximumLogicalBytes,
                 shareMaterialPipelines: Bool = false) {
        guard entries.count <= Self.maximumEntries, logicalByteBudget >= 0 else { return nil }
        var seen = Set<Handle>()
        var total = 0
        for entry in entries {
            guard seen.insert(entry.handle).inserted else { return nil }
            total += Self.logicalBytes(for: entry.mesh)
            guard total <= logicalByteBudget else { return nil }
        }
        self.entries = entries
        self.shareIdenticalTextures = shareIdenticalTextures
        self.shareMaterialPipelines = shareMaterialPipelines
        self.measureUploadTiming = measureUploadTiming
        estimatedLogicalBytes = total
        self.logicalByteBudget = logicalByteBudget
    }

    package func enablingOffscreenReplacement() -> Self {
        var copy = self
        copy.allowsOffscreenReplacement = true
        return copy
    }

    // Validated meshes have bounded vertex, index and texture dimensions.
    package static func logicalBytes(for mesh: SceneMesh) -> Int {
        var total = mesh.vertices.count * 64 + mesh.indices.count * 2
        for material in mesh.materials {
            let baseColor = material.baseColor?.rgba.count ?? 0
            let metallicRoughness = material.metallicRoughnessMap?.rgba.count ?? 0
            let normal = material.normalMap?.rgba.count ?? 0
            total += 12 + 2 * (baseColor + metallicRoughness + normal)
        }
        return total
    }
}
