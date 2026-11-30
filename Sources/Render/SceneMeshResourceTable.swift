import AegisCore

/// Immutable mesh registration for an explicit street scene. Handles are scoped to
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
            let mesh = entry.mesh
            // Inputs already obey SceneMesh count and RGBA8 dimension limits.
            total += mesh.vertices.count * 64 + mesh.indices.count * 2
            for material in mesh.materials {
                let baseColorBytes: Int = material.baseColor?.rgba.count ?? 0
                let metallicRoughnessBytes: Int = material.metallicRoughnessMap?.rgba.count ?? 0
                let normalBytes: Int = material.normalMap?.rgba.count ?? 0
                let textureBytes = baseColorBytes + metallicRoughnessBytes + normalBytes
                total += 12 + 2 * textureBytes
            }
            guard total <= logicalByteBudget else { return nil }
        }
        self.entries = entries
        self.shareIdenticalTextures = shareIdenticalTextures
        self.shareMaterialPipelines = shareMaterialPipelines
        self.measureUploadTiming = measureUploadTiming
        estimatedLogicalBytes = total
        self.logicalByteBudget = logicalByteBudget
    }
}
