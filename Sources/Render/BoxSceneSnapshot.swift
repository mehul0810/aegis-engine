import simd

/// Immutable input for an explicit camera, boxes and placements of the uploaded mesh in the street renderer.
/// Positions are local to the rendered scene. A game can choose its own world origin.
public struct BoxSceneSnapshot: Equatable, Sendable {
    public struct Box: Equatable, Sendable {
        public let center: SIMD3<Float>
        public let size: SIMD3<Float>
        public let linearColor: SIMD3<Float>
        public let headingRadians: Float

        public init?(center: SIMD3<Float>, size: SIMD3<Float>, linearColor: SIMD3<Float>,
                     headingRadians: Float = 0) {
            guard center.indices.allSatisfy({ (-2048...2048).contains(center[$0])
                && (0.001...256).contains(size[$0]) && (0...1).contains(linearColor[$0]) }),
                headingRadians.isFinite else { return nil }
            self.center = center
            self.size = size
            self.linearColor = linearColor
            self.headingRadians = headingRadians
        }
    }

    public struct MeshPlacement: Equatable, Sendable {
        /// Nil selects the renderer's legacy decoration.
        public let resource: SceneMeshResourceTable.Handle?
        public let translation: SIMD3<Float>
        public let uniformScale: Float
        public let headingRadians: Float

        /// Uniform positive scale preserves the uploaded normal and tangent frame.
        public init?(translation: SIMD3<Float>, uniformScale: Float = 1, headingRadians: Float = 0,
                     resource: SceneMeshResourceTable.Handle? = nil) {
            guard translation.indices.allSatisfy({ (-2048...2048).contains(translation[$0]) }),
                  (0.001...64).contains(uniformScale), headingRadians.isFinite else { return nil }
            self.resource = resource
            self.translation = translation
            self.uniformScale = uniformScale
            self.headingRadians = headingRadians
        }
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
        self.eye = eye
        self.target = target
        self.boxes = boxes
        self.meshPlacements = meshPlacements
    }
}
