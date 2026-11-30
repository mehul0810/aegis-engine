import simd

/// Immutable input for explicitly framed box geometry in the street renderer.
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

    /// 64 inline instances fit within the renderer's Metal inline vertex data limit.
    public static let maximumBoxes = 64
    public let eye: SIMD3<Float>
    public let target: SIMD3<Float>
    public let boxes: [Box]

    public init?(eye: SIMD3<Float>, target: SIMD3<Float>, boxes: [Box]) {
        guard boxes.count <= Self.maximumBoxes,
              eye.indices.allSatisfy({ (-2048...2048).contains(eye[$0]) && (-2048...2048).contains(target[$0]) }),
              simd_length(SIMD2(eye.x - target.x, eye.z - target.z)) > 0.001 else { return nil }
        self.eye = eye
        self.target = target
        self.boxes = boxes
    }
}
