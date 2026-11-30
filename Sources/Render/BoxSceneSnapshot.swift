import simd

/// Immutable input for an explicit camera, boxes and placements of the uploaded mesh in the street renderer.
/// Positions are local to the rendered scene. A game can choose its own world origin.
public struct BoxSceneSnapshot: Equatable, Sendable {
    /// A game-owned actor instance ID. Keep it for the actor's lifetime and assign
    /// a fresh value on respawn or replacement. IDs are scoped to one scene stream.
    public struct ActorID: RawRepresentable, Hashable, Sendable {
        public let rawValue: UInt64

        public init(rawValue: UInt64) { self.rawValue = rawValue }
    }

    public struct Box: Equatable, Sendable {
        public let actorID: ActorID?
        public let center: SIMD3<Float>
        public let size: SIMD3<Float>
        public let linearColor: SIMD3<Float>
        public let headingRadians: Float

        public init?(center: SIMD3<Float>, size: SIMD3<Float>, linearColor: SIMD3<Float>,
                     headingRadians: Float = 0, actorID: ActorID? = nil) {
            guard center.indices.allSatisfy({ (-2048...2048).contains(center[$0])
                && (0.001...256).contains(size[$0]) && (0...1).contains(linearColor[$0]) }),
                headingRadians.isFinite else { return nil }
            self.actorID = actorID
            self.center = center
            self.size = size
            self.linearColor = linearColor
            self.headingRadians = headingRadians
        }
    }

    public struct MeshPlacement: Equatable, Sendable {
        /// Nil selects the renderer's legacy decoration.
        public let resource: SceneMeshResourceTable.Handle?
        public let actorID: ActorID?
        public let translation: SIMD3<Float>
        public let uniformScale: Float
        public let headingRadians: Float

        /// Uniform positive scale preserves the uploaded normal and tangent frame.
        public init?(translation: SIMD3<Float>, uniformScale: Float = 1, headingRadians: Float = 0,
                     resource: SceneMeshResourceTable.Handle? = nil, actorID: ActorID? = nil) {
            guard translation.indices.allSatisfy({ (-2048...2048).contains(translation[$0]) }),
                  (0.001...64).contains(uniformScale), headingRadians.isFinite else { return nil }
            self.resource = resource
            self.actorID = actorID
            self.translation = translation
            self.uniformScale = uniformScale
            self.headingRadians = headingRadians
        }
    }

    public struct RigidBoxPair: Equatable, Sendable {
        public let actorID: ActorID
        public let current: Box
        public let previous: Box
    }

    /// 64 inline instances fit within the renderer's Metal inline vertex data limit.
    public static let maximumBoxes = 64
    public static let maximumMeshPlacements = 32
    public let eye: SIMD3<Float>
    public let target: SIMD3<Float>
    public let boxes: [Box]
    /// Nil keeps the renderer's existing identity placement. An empty list hides the mesh.
    public let meshPlacements: [MeshPlacement]?

    public init?(eye: SIMD3<Float>, target: SIMD3<Float>, boxes: [Box],
                 meshPlacements: [MeshPlacement]? = nil) {
        guard boxes.count <= Self.maximumBoxes,
              (meshPlacements?.count ?? 0) <= Self.maximumMeshPlacements,
              eye.indices.allSatisfy({ (-2048...2048).contains(eye[$0]) && (-2048...2048).contains(target[$0]) }),
              simd_length(SIMD2(eye.x - target.x, eye.z - target.z)) > 0.001 else { return nil }
        var identities = Set<ActorID>()
        for box in boxes {
            if let id = box.actorID, !identities.insert(id).inserted { return nil }
        }
        for placement in meshPlacements ?? [] {
            if let id = placement.actorID, !identities.insert(id).inserted { return nil }
        }
        self.eye = eye
        self.target = target
        self.boxes = boxes
        self.meshPlacements = meshPlacements
    }

    /// Pairs same-size boxes in current submission order using caller-supplied identity.
    /// Supply only the immediately previous successful snapshot from the same stream.
    /// Pass nil after a reset, a view discontinuity, or a skipped or failed submission.
    /// These pairs describe poses; visibility and pixel history require separate validation.
    public func rigidBoxPairs(previous: BoxSceneSnapshot?) -> [RigidBoxPair] {
        guard let previous else { return [] }
        var previousByID: [ActorID: Box] = [:]
        for box in previous.boxes {
            if let id = box.actorID { previousByID[id] = box }
        }
        return boxes.compactMap { current in
            guard let id = current.actorID, let prior = previousByID[id], prior.size == current.size else { return nil }
            return RigidBoxPair(actorID: id, current: current, previous: prior)
        }
    }

    /// Poses recorded while encoding an explicit scene with registered rigid meshes.
    /// Entries retain version markers only, leaving GPU resource lifetime with the renderer.
    public struct RegisteredMeshFrame: Sendable {
        struct Entry: Sendable {
            let placement: MeshPlacement
            let actorID: ActorID
            let version: RegisteredMeshVersion
        }

        let entries: [Entry]

        public struct Pair: Equatable, Sendable {
            public let actorID: ActorID
            public let current: MeshPlacement
            public let previous: MeshPlacement
        }

        /// Use only consecutive successful commands from one scene stream.
        /// Pass nil across a cut, reset, or skipped or failed frame.
        /// Matching poses do not establish pixel visibility or history validity.
        public func rigidPairs(previous: RegisteredMeshFrame?) -> [Pair] {
            guard let previous else { return [] }
            let priorByID = Dictionary(uniqueKeysWithValues: previous.entries.map { ($0.actorID, $0) })
            return entries.compactMap { current in
                guard let prior = priorByID[current.actorID], prior.version === current.version,
                      prior.placement.uniformScale == current.placement.uniformScale else { return nil }
                return Pair(actorID: current.actorID, current: current.placement, previous: prior.placement)
            }
        }
    }
}

// Each uploaded registration owns a marker. A pose receipt can keep it alive
// independently of the buffers, textures and command that used the resource.
final class RegisteredMeshVersion: Sendable {}
